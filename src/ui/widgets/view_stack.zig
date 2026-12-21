// SPDX-License-Identifier: MIT

//! View stack: pages that take turns in one place (GTK's `GtkStack`,
//! libadwaita's `AdwViewStack`), and a switcher for them
//! (`AdwViewSwitcher`): settings pages, a wizard's screens, a sidebar's
//! sections.
//!
//!     const stack = f.id(@src(), 0);
//!     try zui.widgets.viewSwitcher(f, @src(), bar, &test_pages, &app.page, .{ .stack = stack });
//!     var vs = try zui.widgets.beginViewStack(f, stack, rect, &test_pages, app.page, .{});
//!     while (try vs.next()) |p| {
//!         if (eql(u8, p.name, "general")) try general(f, p.rect);
//!         if (eql(u8, p.name, "fonts")) try fonts(f, p.rect);
//!     }
//!     try vs.end();
//!
//! The app keeps which page is shown (a name) and builds only the pages
//! `next` gives: the shown one, and while the stack changes page the one
//! going away. A change of page plays a transition on the kit's curve
//! (`animate.transition`): a crossfade, a slide left or right, or none;
//! at once under reduced motion. The page going away is drawn under the
//! new one but takes no input, no Tab, and has no nodes: a screen reader
//! sees the shown page only, a `tab_panel` named by its title that the
//! switcher's tab for it controls. When the page that went away had the
//! keyboard focus, the new page's first focusable widget takes it, so
//! the keys a shortcut sent there aren't lost with it.
//!
//! The switcher is the pages' titles as tabs (`tabs`, WAI-ARIA's tab
//! pattern) or as a segmented control (`segmented`); it sets the shown
//! page's name.
//!
//! See: https://gnome.pages.gitlab.gnome.org/libadwaita/doc/1-latest/class.ViewStack.html,
//! https://www.w3.org/WAI/ARIA/apg/patterns/tabs/

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const common = @import("common.zig");
const tabs_mod = @import("tabs.zig");
const segmented_mod = @import("segmented.zig");

/// A page of the stack: `name`, what the app keys it by, and `title`,
/// what the switcher shows and screen readers call it.
pub const Page = struct {
    name: []const u8,
    title: []const u8 = "",
};

/// How the stack goes from one page to the next.
pub const Transition = enum {
    /// At once.
    none,
    /// The old page fades out as the new one fades in.
    crossfade,
    /// The new page comes in from the right, pushing the old one left.
    slide_left,
    /// The new page comes in from the left, pushing the old one right.
    slide_right,
};

pub const Options = struct {
    transition: Transition = .crossfade,
};

/// A page `ViewStack.next` asks the app to build.
pub const Built = struct {
    /// Which page (a `Page.name` of the stack's).
    name: []const u8,
    /// Where: the stack's rect, moved while it slides.
    rect: Rect,
    /// The page going away: drawn, but it takes nothing.
    leaving: bool = false,
};

/// A stack being built: `next` gives its pages, `endViewStack` ends it.
pub const ViewStack = struct {
    /// Ends the stack, after its pages.
    pub fn end(v: *ViewStack) error{OutOfMemory}!void {
        return endViewStack(v.f, v);
    }

    f: *Ui.Frame,
    id: Id,
    rect: Rect,
    pages: []const Page,
    opts: Options,
    /// The shown page and the one going away, by index in `pages`.
    shown: ?usize,
    from: ?usize = null,
    /// How far the change of page has gone, 0..1.
    t: f32 = 1,
    /// The focus was on the page going away: the new page takes it.
    hand_focus: bool = false,
    /// The new page had a focusable widget to take it.
    handed: bool = false,
    step: u8 = 0,
    /// The page built last, closed by the next `next` or the end.
    open: ?Open = null,

    const Open = struct {
        leaving: bool,
        /// The leaving page's input, off while it is built.
        inert: ?Ui.Frame.Inert = null,
        faded: bool,
        nodes_from: usize,
        regions_from: usize,
    };

    /// The next page to build, or null once every page is built: the
    /// page going away (while the stack changes page), then the shown
    /// one.
    pub fn next(s: *ViewStack) error{OutOfMemory}!?Built {
        try s.close();
        const f = s.f;
        while (s.step < 2) {
            defer s.step += 1;
            const leaving = s.step == 0;
            const at = (if (leaving) s.from else s.shown) orelse continue;
            var r = s.rect;
            const d = @round(r.w * s.t);
            var faded = false;
            switch (s.opts.transition) {
                .crossfade => if (s.from != null) {
                    const in: u8 = @intFromFloat(@round(255 * std.math.clamp(s.t, 0, 1)));
                    try f.add(.{ .push_group = .{ .bounds = s.rect, .opacity = if (leaving) 255 - in else in } });
                    faded = true;
                },
                .slide_left => if (s.from != null) {
                    r.x = if (leaving) s.rect.x - d else s.rect.x + s.rect.w - d;
                },
                .slide_right => if (s.from != null) {
                    r.x = if (leaving) s.rect.x + d else s.rect.x - s.rect.w + d;
                },
                .none => {},
            }
            s.open = .{
                .leaving = leaving,
                .inert = if (leaving) try f.beginInert() else null,
                .faded = faded,
                .nodes_from = f.semantics.nodes.items.len,
                .regions_from = if (f.input) |in| in.next.items.len else 0,
            };
            if (!leaving) {
                const p = s.pages[at];
                try f.beginNode(.{ .id = pageId(s.id, p.name), .role = .tab_panel, .label = if (p.title.len > 0) p.title else p.name, .bounds = s.rect });
            }
            return .{ .name = s.pages[at].name, .rect = r, .leaving = leaving };
        }
        return null;
    }

    /// Ends the page built last.
    fn close(s: *ViewStack) error{OutOfMemory}!void {
        const o = s.open orelse return;
        s.open = null;
        const f = s.f;
        if (o.inert) |was| f.endInert(was);
        if (o.faded) try f.add(.pop_group);
        if (o.leaving) {
            // Drawn, and nothing more: no nodes, no Tab, and a block
            // over it (the new page, built next, goes over the block).
            f.semantics.nodes.items.len = @min(o.nodes_from, f.semantics.nodes.items.len);
            if (f.input) |in| for (in.next.items[@min(o.regions_from, in.next.items.len)..]) |*reg| {
                reg.tab_stop = false;
            };
            _ = try f.interact(.of(s.id, @src(), 0), s.rect, .{ .block = true });
            return;
        }
        f.endNode();
        if (s.hand_focus) if (f.input) |in| for (in.next.items[@min(o.regions_from, in.next.items.len)..]) |reg| {
            if (reg.sense.focus and reg.tab_stop) {
                f.focus(reg.id);
                s.handed = true;
                break;
            }
        };
    }
};

/// The id of the node of the page `name` in the stack `stack`: what a
/// switcher's tab controls.
pub fn pageId(stack: Id, name: []const u8) Id {
    return .of(stack, @src(), std.hash.Wyhash.hash(0, name));
}

/// What a stack keeps across frames.
const State = struct {
    /// The shown page's and the one going away's names, hashed (0 for
    /// none).
    shown: u64 = 0,
    from: u64 = 0,
    /// Changes of page so far: each one's transition has a key of its own.
    switches: u32 = 0,
    seen: bool = false,
};

fn find(pages: []const Page, hash: u64) ?usize {
    if (hash == 0) return null;
    for (pages, 0..) |p, i| if (std.hash.Wyhash.hash(0, p.name) == hash) return i;
    return null;
}

/// Starts the stack `id` (the app's: `f.id(@src(), 0)`, the switcher's
/// `stack` too) in `rect`, showing the page named `shown` of `pages`
/// (none when no page has that name).
pub fn beginViewStack(f: *Ui.Frame, id: Id, rect: Rect, pages: []const Page, shown: []const u8, opts: Options) error{OutOfMemory}!ViewStack {
    const st = f.state(State, .of(id, @src(), 0)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable, // an id of its own
    };
    var s: ViewStack = .{ .f = f, .id = id, .rect = rect, .pages = pages, .opts = opts, .shown = null };
    for (pages, 0..) |p, i| if (std.mem.eql(u8, p.name, shown)) {
        s.shown = i;
        break;
    };
    const now: u64 = if (s.shown) |i| std.hash.Wyhash.hash(0, pages[i].name) else 0;
    if (st.seen and now != st.shown) {
        // The page that had the focus goes: the new one takes it.
        if (f.input) |in| if (in.focused != .none) for (in.regions.items) |reg| {
            // Overlapping it: a page sliding is partly out.
            if (reg.id == in.focused and reg.rect.x < rect.x + rect.w and rect.x < reg.rect.x + reg.rect.w and reg.rect.y < rect.y + rect.h and rect.y < reg.rect.y + reg.rect.h) {
                s.hand_focus = true;
                break;
            }
        };
        st.from = if (opts.transition == .none) 0 else st.shown;
        st.switches +%= 1;
    }
    st.shown = now;
    st.seen = true;
    if (st.from != 0) {
        s.t = try common.appear(f, .of(id, @src(), st.switches));
        if (s.t >= 1) st.from = 0;
    }
    s.from = find(pages, st.from);
    if (s.from == null) s.t = 1;
    if (s.from != null and s.opts.transition != .crossfade) try f.add(.{ .push_clip = rect });
    return s;
}

/// Ends the stack `beginViewStack` started, after its pages.
fn endViewStack(f: *Ui.Frame, s: *ViewStack) error{OutOfMemory}!void {
    try s.close();
    if (s.from != null and s.opts.transition != .crossfade) try f.add(.pop_clip);
}

/// How a switcher shows the pages.
pub const SwitcherKind = enum { tabs, segmented };

pub const SwitcherOptions = struct {
    kind: SwitcherKind = .tabs,
    /// The stack it switches (`beginViewStack`'s id): its tabs control
    /// the stack's page nodes.
    stack: Id = .none,
};

/// The pages' titles in `rect`, the shown one chosen; a choice sets
/// `shown` to its page's name. Returns whether it changed.
pub fn viewSwitcher(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, pages: []const Page, shown: *[]const u8, opts: SwitcherOptions) error{OutOfMemory}!bool {
    if (pages.len == 0) return false;
    const titles = try f.arena.alloc([]const u8, pages.len);
    var at: usize = 0;
    for (pages, titles, 0..) |p, *t, i| {
        t.* = if (p.title.len > 0) p.title else p.name;
        if (std.mem.eql(u8, p.name, shown.*)) at = i;
    }
    const changed = switch (opts.kind) {
        .tabs => try tabs_mod.tabs(f, src, rect, titles, &at, .{ .panel = if (opts.stack != .none) pageId(opts.stack, pages[at].name) else .none }),
        .segmented => try segmented_mod.segmented(f, src, rect, titles, &at, .{}),
    };
    if (changed) shown.* = pages[at].name;
    return changed;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const button = @import("button.zig");
const label = @import("label.zig");
const transition = @import("../core/animate.zig").transition;

const test_pages = [_]Page{
    .{ .name = "general", .title = "General" },
    .{ .name = "fonts", .title = "Fonts" },
    .{ .name = "keys", .title = "Keys" },
};
const bar: Rect = .{ .x = 0, .y = 0, .w = 300, .h = 30 };
const area: Rect = .{ .x = 0, .y = 40, .w = 300, .h = 160 };

/// A switcher over a stack whose pages hold a button 20 px in, at the
/// same place; all but "keys", which holds none.
const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    shown: []const u8 = "general",
    opts: Options = .{},
    kind: SwitcherKind = .tabs,
    /// What `next` gave, in order.
    built: [4]Built = undefined,
    count: usize = 0,
    /// The page whose button was pressed this frame.
    pressed: ?[]const u8 = null,
    switched: bool = false,
    stack: Id = .none,

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(300, 200, 1);
        const stack = s.f.id(@src(), 0);
        s.stack = stack;
        s.switched = try viewSwitcher(&s.f, @src(), bar, &test_pages, &s.shown, .{ .stack = stack, .kind = s.kind });
        var vs = try beginViewStack(&s.f, stack, area, &test_pages, s.shown, s.opts);
        s.count = 0;
        s.pressed = null;
        while (try vs.next()) |p| {
            s.built[s.count] = p;
            s.count += 1;
            if (std.mem.eql(u8, p.name, "keys")) continue;
            const r: Rect = .{ .x = p.rect.x + 20, .y = p.rect.y + 20, .w = 80, .h = 24 };
            if (try button.button(&s.f, @src(), r, p.name, .{ .key = std.hash.Wyhash.hash(0, p.name) })) s.pressed = p.name;
        }
        try vs.end();
    }

    /// Clicks the middle of the `which`th node of `role`.
    fn clickOn(s: *Scene, role: @import("../core/semantics.zig").Role, which: usize) void {
        const b = s.node(role, which).?.bounds;
        t_ui.click(&s.t.ui, b.x + b.w / 2, b.y + b.h / 2);
    }

    fn node(s: *Scene, role: @import("../core/semantics.zig").Role, which: usize) ?@import("../core/semantics.zig").Node {
        var k: usize = 0;
        for (s.f.semantics.nodes.items) |n| if (n.role == role) {
            if (k == which) return n;
            k += 1;
        };
        return null;
    }
};

test "#677: only the shown page is built; a change of page builds the old one under the new while it crossfades" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try testing.expectEqual(1, s.count);
    try testing.expectEqualStrings("general", s.built[0].name);
    try testing.expectEqual(area, s.built[0].rect);
    try testing.expect(!s.f.redraw);
    s.shown = "fonts";
    try s.frame();
    try testing.expectEqual(2, s.count);
    try testing.expectEqualStrings("general", s.built[0].name);
    try testing.expect(s.built[0].leaving);
    try testing.expectEqualStrings("fonts", s.built[1].name);
    try testing.expect(!s.built[1].leaving);
    try testing.expect(s.f.redraw);
    // Each in a group: the old going out, the new coming in.
    s.t.ui.clock_ms = 60;
    try s.frame();
    const in: u8 = @intFromFloat(@round(255 * transition.tween.ease.at(0.3)));
    var groups: [2]u8 = undefined;
    var g: usize = 0;
    for (s.f.list.commands.items) |c| if (c == .push_group) {
        groups[g] = c.push_group.opacity;
        g += 1;
    };
    try testing.expectEqual(2, g);
    try testing.expectEqual(255 - in, groups[0]);
    try testing.expectEqual(in, groups[1]);
    // Done: the new page alone, no group, no more frames.
    s.t.ui.clock_ms = 1000;
    try s.frame();
    try s.frame();
    try testing.expectEqual(1, s.count);
    try testing.expectEqualStrings("fonts", s.built[0].name);
    try testing.expectEqual(null, t_ui.first(&s.f, .push_group));
    try testing.expect(!s.f.redraw);
}

test "#677: a slide moves the old page out and the new one in, clipped to the stack" {
    var s: Scene = .{ .opts = .{ .transition = .slide_left } };
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    s.shown = "fonts";
    try s.frame();
    s.t.ui.clock_ms = 60;
    try s.frame();
    const d = @round(area.w * transition.tween.ease.at(0.3));
    try testing.expectEqual(area.x - d, s.built[0].rect.x);
    try testing.expectEqual(area.x + area.w - d, s.built[1].rect.x);
    try testing.expectEqual(area.y, s.built[1].rect.y);
    var clipped = false;
    for (s.f.list.commands.items) |c| clipped = clipped or (c == .push_clip and std.meta.eql(c.push_clip, area));
    try testing.expect(clipped);
    try testing.expectEqual(null, t_ui.first(&s.f, .push_group));
    // Right: the other way.
    s.opts.transition = .slide_right;
    s.shown = "keys";
    s.t.ui.clock_ms = 1000;
    try s.frame();
    s.t.ui.clock_ms = 1060;
    try s.frame();
    try testing.expectEqual(area.x + d, s.built[0].rect.x);
    try testing.expectEqual(area.x - area.w + d, s.built[1].rect.x);
}

test "#677: under reduced motion, or with no transition, the new page shows at once" {
    inline for (.{ true, false }) |reduced| {
        var s: Scene = .{};
        try s.t.init();
        defer s.t.deinit();
        s.t.ui.reduced_motion = reduced;
        if (!reduced) s.opts.transition = .none;
        try s.frame();
        s.shown = "fonts";
        try s.frame();
        try testing.expectEqual(1, s.count);
        try testing.expectEqualStrings("fonts", s.built[0].name);
        if (reduced) try testing.expect(!s.f.redraw); // the tabs' underline glides without
    }
}

test "#677: the page going away takes no click, no Tab, and has no nodes" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    s.shown = "fonts";
    try s.frame();
    // The two buttons are in the same place: the click is the new one's.
    t_ui.click(&s.t.ui, 40, 70);
    try s.frame();
    try testing.expectEqual(2, s.count);
    try testing.expectEqualStrings("fonts", s.pressed.?);
    // One page in the tree: the shown one, holding its button.
    try testing.expectEqual(1, countRole(&s.f, .tab_panel));
    const panel = s.node(.tab_panel, 0).?;
    try testing.expectEqualStrings("Fonts", panel.label);
    try testing.expectEqual(pageId(s.stack, "fonts"), panel.id);
    var buttons: usize = 0;
    for (s.f.semantics.nodes.items) |n| if (n.role == .button) {
        buttons += 1;
        try testing.expectEqualStrings("fonts", n.label);
    };
    try testing.expectEqual(1, buttons);
    // No Tab stop on the old page's button.
    var stops: usize = 0;
    for (s.f.input.?.next.items) |r| if (r.sense.focus and r.tab_stop and r.rect.y >= area.y) {
        stops += 1;
    };
    try testing.expectEqual(1, stops);
    // Nothing on the new page there: the old button still takes nothing.
    s.t.ui.clock_ms = 1000;
    try s.frame();
    s.shown = "keys";
    try s.frame();
    t_ui.click(&s.t.ui, 40, 70);
    try s.frame();
    try testing.expectEqual(2, s.count);
    try testing.expectEqual(null, s.pressed);
}

test "review of #705: the page going away takes the frame's input neither, in the frame that changes page (a frame built again after a click)" {
    for ([_]bool{ false, true }) |by_key| {
        var s: Scene = .{};
        try s.t.init();
        defer s.t.deinit();
        try s.frame();
        if (by_key) {
            s.t.ui.input.focused = s.node(.button, 0).?.id; // the general page's button
            try s.frame();
            t_ui.key(&s.t.ui, .enter);
        } else t_ui.click(&s.t.ui, 40, 70);
        // The click or Enter went to the general page's button; the page
        // changes in this same frame, as a frame built again after the
        // click that switched it would.
        s.shown = "fonts";
        try s.frame();
        try testing.expectEqual(2, s.count);
        try testing.expect(s.built[0].leaving);
        try testing.expectEqual(null, s.pressed);
    }
}

fn countRole(f: *Ui.Frame, role: @import("../core/semantics.zig").Role) usize {
    var k: usize = 0;
    for (f.semantics.nodes.items) |n| k += @intFromBool(n.role == role);
    return k;
}

test "#677: the tabs switcher: a tab per page, the shown one selected and controlling its page; arrows switch" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try testing.expectEqual(3, countRole(&s.f, .tab));
    const first = s.node(.tab, 0).?;
    try testing.expectEqualStrings("General", first.label);
    try testing.expect(first.state.selected);
    try testing.expectEqual(s.node(.tab_panel, 0).?.id, first.controls);
    s.clickOn(.tab, 1);
    try s.frame();
    try testing.expect(s.switched);
    try testing.expectEqualStrings("fonts", s.shown);
    t_ui.key(&s.t.ui, .right);
    try s.frame();
    try testing.expectEqualStrings("keys", s.shown);
}

test "#677: the segmented switcher: a radio group of the pages' titles" {
    var s: Scene = .{ .kind = .segmented };
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try testing.expectEqual(1, countRole(&s.f, .radio_group));
    try testing.expectEqual(3, countRole(&s.f, .radio));
    try testing.expectEqualStrings("Keys", s.node(.radio, 2).?.label);
    s.clickOn(.radio, 2);
    try s.frame();
    try testing.expectEqualStrings("keys", s.shown);
}

test "#677: the page that had the focus going away hands it to the new page's first focusable widget" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 40, 70); // the general page's button focused
    try s.frame();
    s.shown = "fonts"; // a shortcut of the app's
    try s.frame();
    try s.frame();
    const b = for (s.f.semantics.nodes.items) |n| {
        if (n.role == .button) break n;
    } else unreachable;
    try testing.expectEqualStrings("fonts", b.label);
    try testing.expect(b.state.focused);
    // Focus elsewhere (the switcher, a click on a tab) stays there.
    s.clickOn(.tab, 0);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("general", s.shown);
    try testing.expect(!s.node(.button, 0).?.state.focused);
}

test "#677: a shown name that isn't a page builds nothing" {
    var s: Scene = .{ .shown = "nope" };
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try testing.expectEqual(0, s.count);
    try testing.expectEqual(0, countRole(&s.f, .tab_panel));
}

test "golden: a view stack with its switcher, dark and light" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    inline for (.{ "view_stack_dark", "view_stack_light" }, 0..) |name, k| {
        t.ui.theme = if (k == 0) Theme.dark else Theme.light;
        var shown: []const u8 = "fonts";
        var f = try t.frame(240, 120, 1);
        const stack = f.id(@src(), 0);
        _ = try viewSwitcher(&f, @src(), .{ .x = 8, .y = 8, .w = 224, .h = 28 }, &test_pages, &shown, .{ .stack = stack, .kind = if (k == 0) .tabs else .segmented });
        var vs = try beginViewStack(&f, stack, .{ .x = 8, .y = 44, .w = 224, .h = 68 }, &test_pages, shown, .{});
        while (try vs.next()) |p| try label.label(&f, .{ .x = p.rect.x, .y = p.rect.y, .w = p.rect.w, .h = 24 }, "Inter, 14 px", .{});
        try vs.end();
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}
