// SPDX-License-Identifier: MIT

//! Expander and accordion: a header row that shows or hides the content
//! under it, and several of them stacked, optionally one open at a time.
//!
//!     const e = try zui.widgets.beginExpander(f, @src(), header, "Advanced", &app.advanced, .{ .content_height = 80 });
//!     if (e.content) |r| try buildAdvanced(f, r); // only while open
//!     try e.end();
//!     // what follows goes e.height below the header's top
//!
//!     var a = try zui.widgets.beginAccordion(f, @src(), rect, &app.sections, .{ .single = true });
//!     if (try a.section("General", 120)) |r| try general(f, r);
//!     if (try a.section("Fonts", 60)) |r| try fonts(f, r);
//!     const height = try a.end();
//!
//! The header is a button (WAI-ARIA's accordion pattern): a click, or
//! Space or Enter while it has focus, opens or closes it. It is
//! `expandable`, `expanded` while open, and `controls` its content's
//! node, a group labelled by the header. Content that is closed isn't
//! built: it takes no input and has no nodes. Opening, it is revealed
//! over the kit's transition (`animate.transition`, GNOME's 200 ms),
//! clipped to the growing height, the part not yet shown taking no
//! input (nor Tab: a control wholly in it isn't a stop); the chevron turns a quarter, both ways. Under reduced motion
//! both snap.
//!
//! In an accordion, Down and Up move focus to the next and previous
//! header (wrapping), Home and End to the first and last: the optional
//! keys of the APG pattern. Tab goes through headers and open content
//! in order.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/accordion/
// ponytail: closing snaps the content away (as popups close at once):
// sliding it shut would mean building content that is closed. Add a
// closing state, built without input, if it's asked for.
// ponytail: the content's height is the caller's (`content_height`);
// a layout pass sizing it from what it holds comes with layout II.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const label = @import("label.zig");
const common = @import("common.zig");

/// How an expander is built.
pub const Options = struct {
    /// Tells apart expanders built by the same call (in a loop).
    key: u64 = 0,
    /// The content's height when shown, logical pixels.
    content_height: f32 = 0,
};

/// An expander being built (`beginExpander`); give it to `endExpander`.
pub const Expander = struct {
    /// Ends the expander: its content's clip, and the part not shown yet
    /// kept from input.
    pub fn end(v: Expander) error{OutOfMemory}!void {
        return endExpander(v.f, v);
    }

    /// The frame it was begun in, for `end`.
    f: *Ui.Frame,
    /// Where to build the content, at its full height (pixels); null
    /// while closed: build nothing.
    content: ?Rect,
    /// The header and as much of the content as shows (pixels): what
    /// follows goes this far below the header's top.
    height: f32,
    /// Opened or closed this frame.
    toggled: bool,
    /// The header's id.
    id: Id,
    /// The part of the content not yet shown while it reveals: clipped,
    /// and kept from input (`endExpander`).
    hidden: ?Rect = null,
    /// Where the content's input regions start among those registered.
    regions_from: usize = 0,
};

/// An expander whose header is `rect` (pixels), showing `title`, its
/// content below it while `open.*` (flipped by a click, Space or Enter).
/// Build the content in `content` when it isn't null, then call
/// `endExpander`.
pub fn beginExpander(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, title: []const u8, open: *bool, opts: Options) error{OutOfMemory}!Expander {
    return build(f, f.id(src, opts.key), rect, title, open, opts.content_height, true);
}

/// Ends what `beginExpander` started (whether or not it's open).
fn endExpander(f: *Ui.Frame, e: Expander) error{OutOfMemory}!void {
    if (e.content == null) return;
    try endReveal(f, .{ .f = f, .id = e.id, .hidden = e.hidden, .regions_from = e.regions_from });
    f.endNode();
}

/// Content being revealed (`beginReveal`); give it to `endReveal`.
pub const Reveal = struct {
    /// Ends the reveal: the part not shown yet takes no input, nor Tab.
    pub fn end(v: Reveal) error{OutOfMemory}!void {
        return endReveal(v.f, v);
    }

    /// The frame it was begun in, for `end`.
    f: *Ui.Frame,
    /// Whose reveal: its blocking region's id derives from it.
    id: Id,
    /// The part not shown yet (pixels); null once all shows.
    hidden: ?Rect = null,
    /// Where the content's input regions start among those registered.
    regions_from: usize = 0,
};

/// Starts revealing `content` (pixels, at its full height) down to its
/// fraction `t` (0..1, the caller's `glide`): clips to the part shown.
/// What's built until `endReveal` is the content. `id` is the owner's
/// (an expander's header, an expander row). Returns the height shown.
pub fn beginReveal(f: *Ui.Frame, id: Id, content: Rect, t: f32) error{OutOfMemory}!struct { Reveal, f32 } {
    const shown = @round(content.h * t);
    var r: Reveal = .{ .f = f, .id = id };
    if (f.input) |in| r.regions_from = in.next.items.len;
    if (shown < content.h) {
        try f.add(.{ .push_clip = .{ .x = content.x, .y = content.y, .w = content.w, .h = shown } });
        r.hidden = .{ .x = content.x, .y = content.y + shown, .w = content.w, .h = content.h - shown };
    }
    return .{ r, shown };
}

/// Ends what `beginReveal` started: the part not shown yet takes no
/// input, nor Tab.
fn endReveal(f: *Ui.Frame, r: Reveal) error{OutOfMemory}!void {
    const h = r.hidden orelse return;
    try f.add(.pop_clip);
    // Nor does Tab land on a control wholly in it; one shown again
    // is a stop again next frame.
    if (f.input) |in| for (in.next.items[@min(r.regions_from, in.next.items.len)..]) |*reg| {
        if (reg.rect.y >= h.y) reg.tab_stop = false;
    };
    // Built after the content, so over it: what isn't shown yet
    // takes nothing (input isn't clipped with drawing).
    _ = try f.interact(.of(r.id, @src(), 0), h, .{ .block = true });
}

/// The header, and the content's node and clip when open. `toggles`:
/// whether a click or key here flips `open` (an accordion does that
/// for all its sections first).
fn build(f: *Ui.Frame, id: Id, rect: Rect, title: []const u8, open: *bool, content_height: f32, toggles: bool) error{OutOfMemory}!Expander {
    const i = try f.interact(id, rect, .{ .click = true, .focus = true });
    const toggled = toggles and common.activated(f, id, i);
    if (toggled) open.* = !open.*;
    const region = Id.of(id, @src(), 0);
    try f.describe(.{
        .id = id,
        .role = .button,
        .label = title,
        .bounds = rect,
        .expandable = true,
        .expanded = open.*,
        .controls = if (open.*) region else .none,
    });
    // How far open: the content's reveal and the chevron's turn. The
    // first frame snaps (`animate`), so what starts open shows at once.
    const t = try common.glide(f, .of(id, @src(), 1), if (open.*) 1 else 0);
    const c = f.theme.colors;
    const radius = f.theme.radii.sm * f.scale;
    const hover = try common.transition(f, .of(id, @src(), 2), i.hovered or i.active);
    if (hover > 0) {
        var fill = c.control_hover;
        fill.a = @intFromFloat(@round(@as(f32, @floatFromInt(fill.a)) * hover));
        try f.add(.{ .rect = .{ .bounds = rect, .color = fill, .radius = .all(radius) } });
    }
    if (i.focused) try common.focusRing(f, rect, radius);
    const pad = @round(f.theme.spacing.sm * f.scale);
    const box = @round(16 * f.scale);
    try common.chevron(f, rect.x + pad + box / 2, rect.y + rect.h / 2, t, c.text_muted);
    const tx = rect.x + 2 * pad + box;
    try label.draw(f, .{ .x = tx, .y = rect.y, .w = @max(0, rect.x + rect.w - pad - tx), .h = rect.h }, title, .{});

    var e: Expander = .{ .f = f, .content = null, .height = rect.h, .toggled = toggled, .id = id };
    if (!open.*) return e;
    const full = @max(0, @round(content_height * f.scale)); // NaN is 0
    const content: Rect = .{ .x = rect.x, .y = rect.y + rect.h, .w = rect.w, .h = full };
    try f.beginNode(.{ .id = region, .role = .group, .label = title, .bounds = content, .labelled_by = id });
    const r, const shown = try beginReveal(f, id, content, t);
    e.content = content;
    e.height = rect.h + shown;
    e.hidden = r.hidden;
    e.regions_from = r.regions_from;
    return e;
}

/// How an accordion is built.
pub const AccordionOptions = struct {
    /// Tells apart accordions built by the same call (in a loop).
    key: u64 = 0,
    /// Opening a section closes the others; given several open, only
    /// the first stays.
    single: bool = false,
};

/// An accordion being built: `section` for each, then `end`.
pub const Accordion = struct {
    f: *Ui.Frame,
    id: Id,
    rect: Rect,
    open: []bool,
    /// Where the next section goes (pixels).
    y: f32,
    index: usize = 0,
    current: ?Expander = null,
    /// The section opened or closed this frame, if one was.
    toggled: ?usize = null,

    /// The next section, titled `title`, its content `content_height`
    /// logical pixels high; returns where to build its content, null
    /// while it's closed. Ends the section before.
    pub fn section(a: *Accordion, title: []const u8, content_height: f32) error{OutOfMemory}!?Rect {
        try a.close();
        const k = a.index;
        a.index += 1;
        const f = a.f;
        if (k > 0) try f.add(.{ .rect = .{ .bounds = .{ .x = a.rect.x, .y = a.y, .w = a.rect.w, .h = @max(1, @round(f.scale)) }, .color = f.theme.colors.border } });
        var closed = false;
        const open = if (k < a.open.len) &a.open[k] else &closed;
        const header: Rect = .{ .x = a.rect.x, .y = a.y, .w = a.rect.w, .h = common.controlHeight(f) };
        const e = try build(f, headerId(a.id, k), header, title, open, content_height, false);
        a.current = e;
        a.y += e.height;
        return e.content;
    }

    /// Ends the last section; returns the accordion's height (pixels).
    pub fn end(a: *Accordion) error{OutOfMemory}!f32 {
        try a.close();
        return a.y - a.rect.y;
    }

    fn close(a: *Accordion) error{OutOfMemory}!void {
        if (a.current) |e| try e.end();
        a.current = null;
    }
};

/// Whether last frame registered `header`.
fn wasBuilt(f: *const Ui.Frame, header: Id) bool {
    const in = f.input orelse return false;
    for (in.regions.items) |r| if (r.id == header) return true;
    return false;
}

fn headerId(accordion: Id, k: usize) Id {
    return .of(accordion, @src(), k);
}

/// An accordion stacking its sections down from `rect`'s top, as wide
/// as it (its height is what `end` returns). `open` says which sections
/// are open, one per section; a section past its end stays closed.
pub fn beginAccordion(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, open: []bool, opts: AccordionOptions) error{OutOfMemory}!Accordion {
    const id = f.id(src, opts.key);
    var a: Accordion = .{ .f = f, .id = id, .rect = rect, .open = open, .y = rect.y };
    // Every header has its say before any section is built: opening
    // the last closes the first, which then isn't built open. The arrows
    // go through every header built last frame, past `open` too.
    var n = open.len;
    while (wasBuilt(f, headerId(id, n))) n += 1;
    for (0..n) |k| {
        const hid = headerId(id, k);
        const i = f.interaction(hid);
        if (k < open.len and common.activated(f, hid, i)) {
            const now = !open[k];
            if (now and opts.single) @memset(open, false);
            open[k] = now;
            a.toggled = k;
        }
        // The APG's optional keys: Down, Up (wrapping), Home and End.
        const to: ?usize = if (common.keyPressed(f, hid, i, &.{.down}, true))
            (k + 1) % n
        else if (common.keyPressed(f, hid, i, &.{.up}, true))
            (k + n - 1) % n
        else if (common.keyPressed(f, hid, i, &.{.home}, false))
            0
        else if (common.keyPressed(f, hid, i, &.{.end}, false))
            n - 1
        else
            null;
        if (to) |j| f.focus(headerId(id, j));
    }
    // One open at most: the one just opened, else the first.
    if (opts.single) {
        var kept: ?usize = if (a.toggled) |k| (if (open[k]) k else null) else null;
        for (open, 0..) |*o, k| if (o.*) {
            if (kept == null) kept = k;
            if (kept.? != k) o.* = false;
        };
    }
    return a;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const button = @import("button.zig");
const transition = @import("../core/animate.zig").transition;

const head: Rect = .{ .x = 10, .y = 10, .w = 180, .h = 30 };

/// An expander over a button in its content; what was built.
const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    open: bool = false,
    e: Expander = undefined,
    pressed: bool = false,

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(200, 200, 1);
        s.e = try beginExpander(&s.f, @src(), head, "Advanced", &s.open, .{ .content_height = 100 });
        s.pressed = false;
        if (s.e.content) |r| s.pressed = try button.button(&s.f, @src(), .{ .x = r.x, .y = r.y + 70, .w = 80, .h = 24 }, "Reset", .{});
        try s.e.end();
    }
};

test "#423: a click on the header opens the content under it, another closes it" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try testing.expectEqual(null, s.e.content);
    try testing.expectEqual(30, s.e.height);
    t_ui.click(&s.t.ui, 50, 20);
    try s.frame();
    try testing.expect(s.open and s.e.toggled);
    try testing.expectEqual(Rect{ .x = 10, .y = 40, .w = 180, .h = 100 }, s.e.content.?);
    s.t.ui.clock_ms += 200;
    try s.frame();
    try testing.expect(!s.e.toggled);
    try testing.expectEqual(130, s.e.height);
    t_ui.click(&s.t.ui, 50, 20);
    try s.frame();
    try testing.expect(!s.open and s.e.toggled);
    try testing.expectEqual(null, s.e.content);
    try testing.expectEqual(30, s.e.height); // closing snaps
}

test "#423: Space and Enter on the focused header toggle it; Tab reaches it" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try testing.expect(s.f.semantics.nodes.items[0].state.focused);
    try testing.expect(t_ui.first(&s.f, .border) != null); // the focus ring
    t_ui.key(&s.t.ui, .space);
    try s.frame();
    try testing.expect(s.open);
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try testing.expect(!s.open);
    t_ui.key(&s.t.ui, .a);
    try s.frame();
    try testing.expect(!s.open);
}

test "#423: the header is an expandable button controlling its content, a group it labels; closed, no content nodes" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    var n = s.f.semantics.nodes.items;
    try testing.expectEqual(1, n.len);
    try testing.expectEqual(.button, n[0].role);
    try testing.expectEqualStrings("Advanced", n[0].label);
    try testing.expect(n[0].state.expandable and !n[0].state.expanded);
    try testing.expectEqual(Id.none, n[0].controls);
    s.open = true;
    try s.frame();
    n = s.f.semantics.nodes.items;
    try testing.expectEqual(3, n.len);
    try testing.expect(n[0].state.expanded);
    try testing.expectEqual(.group, n[1].role);
    try testing.expect(n[1].id != .none);
    try testing.expectEqual(n[1].id, n[0].controls);
    try testing.expectEqual(n[0].id, n[1].labelled_by);
    try testing.expectEqual(.button, n[2].role);
    try testing.expectEqual(1, n[2].parent.?);
}

test "#423: opening reveals the content over GNOME's 200 ms, clipped and blocked below the edge; then no clip and no frames" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 50, 20);
    try s.frame();
    // Its first frame: nothing shown yet.
    try testing.expectEqual(Rect{ .x = 10, .y = 40, .w = 180, .h = 0 }, t_ui.first(&s.f, .push_clip).?);
    try testing.expectEqual(30, s.e.height);
    try testing.expect(s.f.redraw);
    s.t.ui.clock_ms = 60;
    try s.frame();
    const shown = @round(100 * transition.tween.ease.at(0.3));
    try testing.expectEqual(shown, t_ui.first(&s.f, .push_clip).?.h);
    try testing.expectEqual(30 + shown, s.e.height);
    // The button (70 px down) isn't shown yet: a click on it is lost.
    try testing.expect(shown < 70);
    t_ui.click(&s.t.ui, 20, 120);
    try s.frame();
    try testing.expect(!s.pressed);
    s.t.ui.clock_ms = 300;
    try s.frame();
    try s.frame();
    s.t.ui.clock_ms = 600; // the button under the pointer done fading too
    try s.frame();
    try testing.expectEqual(null, t_ui.first(&s.f, .push_clip));
    try testing.expect(!s.f.redraw);
    t_ui.click(&s.t.ui, 20, 120);
    try s.frame();
    try testing.expect(s.pressed);
}

test "#423: under reduced motion it opens at once" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    t_ui.click(&s.t.ui, 50, 20);
    try s.frame();
    try testing.expectEqual(130, s.e.height);
    try testing.expectEqual(null, t_ui.first(&s.f, .push_clip));
    try testing.expect(!s.f.redraw);
}

test "#423: open from its first frame, it shows at once" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    s.open = true;
    try s.frame();
    try testing.expectEqual(130, s.e.height);
    try testing.expect(!s.f.redraw);
}

/// The chevron's two lines: the first's start, the shared point, the
/// second's end.
fn chevronOf(f: *const Ui.Frame) [3][2]f32 {
    var pts: [3][2]f32 = undefined;
    var k: usize = 0;
    for (f.list.commands.items) |c| if (c == .line) {
        if (k == 0) pts[0] = .{ c.line.from.x, c.line.from.y };
        if (k < 2) pts[k + 1] = .{ c.line.to.x, c.line.to.y };
        k += 1;
    };
    return pts;
}

test "#423: the chevron points right while closed, turns a quarter to point down as it opens, and back" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    var p = chevronOf(&s.f);
    // Its tip (the shared point) right of its ends.
    try testing.expect(p[1][0] > p[0][0] and p[0][0] == p[2][0]);
    s.open = true;
    s.t.ui.clock_ms = 1000;
    try s.frame();
    s.t.ui.clock_ms = 1100;
    try s.frame();
    p = chevronOf(&s.f);
    // Half way in time: turned more than 45°, less than 90°.
    const tip = .{ p[1][0] - (p[0][0] + p[2][0]) / 2, p[1][1] - (p[0][1] + p[2][1]) / 2 };
    try testing.expect(tip[0] > 0 and tip[1] > tip[0]);
    s.t.ui.clock_ms = 1200;
    try s.frame();
    p = chevronOf(&s.f);
    try testing.expect(p[1][1] > p[0][1] and p[0][1] == p[2][1]); // pointing down
    s.open = false;
    try s.frame();
    try testing.expect(s.f.redraw); // turning back
    s.t.ui.clock_ms = 1400;
    try s.frame();
    p = chevronOf(&s.f);
    try testing.expect(p[1][0] > p[0][0] and p[0][0] == p[2][0]);
}

/// Three sections in an accordion; what each returned.
const Stack = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    open: [3]bool = .{ false, false, false },
    shown: [3]?Rect = .{ null, null, null },
    height: f32 = 0,
    toggled: ?usize = null,

    fn frame(s: *Stack, opts: AccordionOptions) !void {
        s.f = try s.t.frame(200, 300, 1);
        var a = try beginAccordion(&s.f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 300 }, &s.open, opts);
        for ([_][]const u8{ "General", "Fonts", "Keys" }, 0..) |title, k| s.shown[k] = try a.section(title, 40);
        s.height = try a.end();
        s.toggled = a.toggled;
    }

    fn headerY(s: *const Stack, k: usize) f32 {
        var n: usize = 0;
        for (s.f.semantics.nodes.items) |node| if (node.role == .button) {
            if (n == k) return node.bounds.y + node.bounds.h / 2;
            n += 1;
        };
        unreachable;
    }
};

test "#423: an accordion stacks its sections; each opens on its own" {
    var s: Stack = .{};
    try s.t.init();
    defer s.t.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame(.{});
    const h = common.controlHeight(&s.f);
    try testing.expectEqual(3 * h, s.height);
    for (s.shown) |r| try testing.expectEqual(null, r);
    t_ui.click(&s.t.ui, 50, s.headerY(0));
    try s.frame(.{});
    t_ui.click(&s.t.ui, 50, s.headerY(2));
    try s.frame(.{});
    try testing.expectEqual(2, s.toggled.?);
    try testing.expectEqual([3]bool{ true, false, true }, s.open);
    try testing.expectEqual(3 * h + 80, s.height);
    try testing.expectEqual(h, s.shown[0].?.y);
    try testing.expectEqual(3 * h + 40, s.shown[2].?.y);
}

test "#423: a single accordion closes the open section when another opens" {
    var s: Stack = .{};
    try s.t.init();
    defer s.t.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame(.{ .single = true });
    t_ui.click(&s.t.ui, 50, s.headerY(0));
    try s.frame(.{ .single = true });
    try testing.expectEqual([3]bool{ true, false, false }, s.open);
    t_ui.click(&s.t.ui, 50, s.headerY(1));
    try s.frame(.{ .single = true });
    try testing.expectEqual([3]bool{ false, true, false }, s.open);
    // The first was never built closed-but-shown: only the second is.
    try testing.expectEqual(null, s.shown[0]);
    try testing.expect(s.shown[1] != null);
    var groups: usize = 0;
    for (s.f.semantics.nodes.items) |n| groups += @intFromBool(n.role == .group);
    try testing.expectEqual(1, groups);
    // Closing the open one leaves all closed.
    t_ui.click(&s.t.ui, 50, s.headerY(1));
    try s.frame(.{ .single = true });
    try testing.expectEqual([3]bool{ false, false, false }, s.open);
}

test "#423: Down and Up move focus between an accordion's headers, wrapping; Home and End to the ends" {
    var s: Stack = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame(.{});
    t_ui.key(&s.t.ui, .tab);
    try s.frame(.{});
    const focused = struct {
        fn at(st: *const Stack) ?usize {
            var n: usize = 0;
            for (st.f.semantics.nodes.items) |node| if (node.role == .button) {
                if (node.state.focused) return n;
                n += 1;
            };
            return null;
        }
    }.at;
    try testing.expectEqual(0, focused(&s).?);
    for ([_]struct { @import("../platform/key.zig").Key, usize }{
        .{ .down, 1 }, .{ .down, 2 }, .{ .down, 0 }, .{ .up, 2 }, .{ .home, 0 }, .{ .end, 2 },
    }) |step| {
        t_ui.key(&s.t.ui, step[0]);
        try s.frame(.{});
        try s.frame(.{});
        try testing.expectEqual(step[1], focused(&s).?);
    }
    try testing.expectEqual([3]bool{ false, false, false }, s.open);
}

test "#423: sections past the open slice stay closed; an empty accordion is no height" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var open = [1]bool{true};
    for (0..2) |_| {
        var f = try t.frame(200, 300, 1);
        var a = try beginAccordion(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 300 }, &open, .{});
        try testing.expect(try a.section("One", 20) != null);
        try testing.expectEqual(null, try a.section("Two", 20));
        _ = try a.end();
    }
    var f = try t.frame(200, 300, 1);
    var a = try beginAccordion(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 300 }, &.{}, .{});
    try testing.expectEqual(0, try a.end());
}

test "#423: out of memory building an accordion as it reveals comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var open = [2]bool{ false, true };
            for (0..3) |k| {
                ui.clock_ms = @intCast(k * 60);
                if (k == 1) open[0] = true;
                var f = try ui.begin(200, 200, 1);
                var a = try beginAccordion(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 200 }, &open, .{});
                if (try a.section("One", 40)) |r| _ = try button.button(&f, @src(), r, "In", .{});
                _ = try a.section("Two", 40);
                _ = try a.end();
                try f.end();
            }
        }
    }.run, .{});
}

test "golden: an expander and an accordion, dark and light" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    inline for (.{ "expander_dark", "expander_light" }, 0..) |name, k| {
        t.ui.theme = if (k == 0) Theme.dark else Theme.light;
        var open = true;
        var sections = [3]bool{ false, true, false };
        for (0..2) |frame| {
            if (k == 0 and frame == 1) t_ui.key(&t.ui, .tab); // the expander's header focused
            var f = try t.frame(240, 220, 1);
            const e = try beginExpander(&f, @src(), .{ .x = 8, .y = 8, .w = 224, .h = 28 }, "Advanced", &open, .{ .content_height = 28 });
            if (e.content) |r| try label.label(&f, .{ .x = r.x + 28, .y = r.y, .w = r.w - 28, .h = r.h }, "Shown while open", .{ .color = f.theme.colors.text_muted });
            try e.end();
            var a = try beginAccordion(&f, @src(), .{ .x = 8, .y = 8 + e.height + 8, .w = 224, .h = 0 }, &sections, .{ .single = true });
            _ = try a.section("General", 28);
            if (try a.section("Fonts", 28)) |r| try label.label(&f, .{ .x = r.x + 28, .y = r.y, .w = r.w - 28, .h = r.h }, "Inter, 14 px", .{ .color = f.theme.colors.text_muted });
            _ = try a.section("Keys", 28);
            _ = try a.end();
            if (frame == 0) continue;
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
    }
}

test "#499: while it reveals, Tab passes over a control not shown yet, and Space can't press it" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 50, 20); // opened, the header focused
    try s.frame();
    s.t.ui.clock_ms = 60;
    try s.frame();
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try testing.expect(s.f.semantics.nodes.items[0].state.focused); // back on the header
    t_ui.key(&s.t.ui, .space); // closes it, not Reset
    try s.frame();
    try testing.expect(!s.pressed and !s.open);
    // Shown, Reset is a Tab stop again.
    s.open = true;
    try s.frame();
    s.t.ui.clock_ms = 1000;
    try s.frame();
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try testing.expect(s.f.semantics.nodes.items[2].state.focused);
}

test "#499: the arrows go through every header built, past the open slice" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var open = [1]bool{false};
    var f: Ui.Frame = undefined;
    const build2 = struct {
        fn run(tt: *t_ui.TestUi, o: []bool) !Ui.Frame {
            var fr = try tt.frame(200, 300, 1);
            var a = try beginAccordion(&fr, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 300 }, o, .{});
            _ = try a.section("One", 20);
            _ = try a.section("Two", 20);
            _ = try a.end();
            return fr;
        }
    }.run;
    f = try build2(&t, &open);
    t_ui.key(&t.ui, .tab);
    f = try build2(&t, &open);
    try testing.expect(f.semantics.nodes.items[0].state.focused);
    t_ui.key(&t.ui, .end);
    f = try build2(&t, &open);
    f = try build2(&t, &open);
    try testing.expect(f.semantics.nodes.items[1].state.focused);
    t_ui.key(&t.ui, .up);
    f = try build2(&t, &open);
    f = try build2(&t, &open);
    try testing.expect(f.semantics.nodes.items[0].state.focused);
    try testing.expectEqual([1]bool{false}, open);
}

test "#499: a single accordion given several open keeps only the first, before any click" {
    var s: Stack = .{};
    try s.t.init();
    defer s.t.deinit();
    s.t.ui.reduced_motion = true;
    s.open = .{ false, true, true };
    try s.frame(.{ .single = true });
    try testing.expectEqual([3]bool{ false, true, false }, s.open);
    try testing.expectEqual(null, s.shown[2]);
    // A click opening another still wins.
    s.open = .{ true, false, true };
    t_ui.click(&s.t.ui, 50, s.headerY(1));
    try s.frame(.{ .single = true });
    try testing.expectEqual([3]bool{ false, true, false }, s.open);
}
