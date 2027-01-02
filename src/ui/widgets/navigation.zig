// SPDX-License-Identifier: MIT

//! Navigation view: pages pushed on a stack and popped off it, with a
//! back button (libadwaita's `AdwNavigationView`): a list item's
//! details, a settings subpage, a file's properties.
//!
//!     // app.nav: zui.widgets.Navigation = .root("list", "Files")
//!     var nv = try zui.widgets.beginNavigationView(f, @src(), rect, &app.nav, .{});
//!     while (try nv.next()) |p| {
//!         if (eql(u8, p.name, "list")) try list(f, p.rect, &app.nav); // a row: try app.nav.push(f, "details", "Details")
//!         if (eql(u8, p.name, "details")) try details(f, p.rect);
//!     }
//!     try nv.end();
//!
//! The app keeps the stack (`Navigation`, plain data) and builds the
//! pages `next` gives, by name: the top one, and while the view changes
//! page the one going away (a `view_stack` underneath). Over them a
//! header holds the top page's title and, below the root, a back
//! button. Back is the button, Alt+Left, the mouse's back button over
//! the view, and Escape while the focus is in the view and nothing else
//! took it (a popup, a dialog in the page). A pushed page slides in from
//! the right, a popped one out to the right, on the kit's transition; at
//! once under reduced motion. Pushed, the new page's first focusable
//! widget takes the focus when the widget that pushed it had it; popped,
//! the focus goes back on the widget that pushed it.
//!
//! See: https://gnome.pages.gitlab.gnome.org/libadwaita/doc/1-latest/class.NavigationView.html

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const common = @import("common.zig");
const button = @import("button.zig");
const label = @import("label.zig");
const view_stack = @import("view_stack.zig");
const lucide = @import("../icons/lucide.zig");

/// Most pages on a navigation stack.
pub const max_depth = 16;
/// Longest page name and title, bytes.
pub const max_name = 64;
pub const max_title = 128;

/// A page on the stack.
pub const Entry = struct {
    name_buf: [max_name]u8 = undefined,
    name_len: u8 = 0,
    title_buf: [max_title]u8 = undefined,
    title_len: u8 = 0,
    /// The widget that had the focus when it was pushed: the focus goes
    /// back to it when it's popped.
    from: Id = .none,

    pub fn name(e: *const Entry) []const u8 {
        return e.name_buf[0..e.name_len];
    }

    pub fn title(e: *const Entry) []const u8 {
        return e.title_buf[0..e.title_len];
    }

    /// #1135: its title, cut at `max_title` on a character.
    pub fn setTitle(e: *Entry, heading: []const u8) void {
        var n = @min(heading.len, max_title);
        while (n > 0 and n < heading.len and heading[n] & 0xC0 == 0x80) n -= 1;
        @memcpy(e.title_buf[0..n], heading[0..n]);
        e.title_len = @intCast(n);
    }

    fn of(page: []const u8, heading: []const u8, from: Id) error{TooLong}!Entry {
        if (page.len > max_name or heading.len > max_title) return error.TooLong;
        var e: Entry = .{ .name_len = @intCast(page.len), .title_len = @intCast(heading.len), .from = from };
        @memcpy(e.name_buf[0..page.len], page);
        @memcpy(e.title_buf[0..heading.len], heading);
        return e;
    }
};

/// A navigation stack, the app's: its root page at the bottom, the page
/// shown on top. Names and titles are copied; names tell pages apart,
/// so keep each unique on the stack.
pub const Navigation = struct {
    entries: [max_depth]Entry = undefined,
    len: u8 = 0,
    /// The page popped last, while it slides away.
    popped: ?Entry = null,
    /// Which way the last change went.
    back: bool = false,
    /// A pop's focus, given back by the view once it built the page
    /// under.
    refocus: Id = .none,
    /// Counts pushes and pops: a change while the view is built asks
    /// for a frame to show it (`NavigationView.end`).
    changes: u32 = 0,
    /// #1135: the page shown won't be left (a `zui.Router` route's
    /// `canLeave`): `pop` does nothing, the back button is disabled.
    locked: bool = false,
    /// #1135: `locked` is a router's guard, worked out for the page
    /// shown: after a pop it holds until the router's `sync` asks the
    /// new top (two Backs in one frame never pass a guard unasked).
    guarded: bool = false,

    /// A stack holding the page `page` titled `heading`. Panics on a
    /// name or title past `max_name`/`max_title` (comptime-known, as a
    /// rule).
    pub fn root(page: []const u8, heading: []const u8) Navigation {
        var n: Navigation = .{ .len = 1 };
        n.entries[0] = Entry.of(page, heading, .none) catch @panic("navigation root's name or title too long");
        return n;
    }

    /// Pushes the page `page` titled `heading` (copied) over the one
    /// shown, remembering the widget focused in `f`.
    pub fn push(n: *Navigation, f: *const Ui.Frame, page: []const u8, heading: []const u8) error{ TooDeep, TooLong }!void {
        if (n.len == max_depth) return error.TooDeep;
        n.entries[n.len] = try .of(page, heading, if (f.input) |in| in.focused else .none);
        n.len += 1;
        n.back = false;
        n.popped = null;
        n.refocus = .none;
        n.changes +%= 1;
    }

    /// Pops the page shown, back to the one under it; the root stays.
    pub fn pop(n: *Navigation) void {
        if (n.len <= 1 or n.locked) return;
        n.len -= 1;
        n.popped = n.entries[n.len];
        n.back = true;
        n.refocus = n.entries[n.len].from;
        n.changes +%= 1;
        if (n.guarded) n.locked = true;
    }

    /// The page shown, or null for an empty stack.
    pub fn top(n: *const Navigation) ?*const Entry {
        return if (n.len > 0) &n.entries[n.len - 1] else null;
    }
};

pub const Options = struct {
    /// Tells apart views built by the same call.
    key: u64 = 0,
    /// Pages slide; off, they change at once.
    animate: bool = true,
};

/// A navigation view being built: `next` gives its pages.
pub const NavigationView = struct {
    /// Ends the view, after its pages: back by the keys and the mouse.
    pub fn end(v: *NavigationView) error{OutOfMemory}!void {
        return endNavigationView(v.stack.f, v);
    }

    stack: view_stack.ViewStack,
    nav: *Navigation,
    rect: Rect,
    /// The focus was in the view as the frame began: Escape and Alt+Left
    /// are its.
    focused_in: bool,
    /// `Navigation.changes` once the header was built.
    changes: u32,
    /// A pop's focus, given back once this frame built its page (a
    /// widget not built last frame can't be focused before).
    refocus: Id,
    /// The back button: the focus when a pushed page has nothing
    /// focusable.
    back: Id,

    /// The next page to build, or null once every page is built: the
    /// top page, and while the view changes page the one going away
    /// first.
    pub fn next(v: *NavigationView) error{OutOfMemory}!?view_stack.Built {
        return v.stack.next();
    }
};

/// Whether `id` had a region last frame within `rect` (overlapping it:
/// a page still sliding in is partly out).
pub fn within(f: *const Ui.Frame, id: Id, rect: Rect) bool {
    return withinBelow(f, id, rect, .none);
}

/// `within`, and not in a modal opened over the view: no trap (a
/// dialog's backdrop) lies between `anchor`'s region (the view's own
/// Back, as of last frame) and `id`'s. A view inside a dialog has its
/// Back above that dialog's trap, so its pages still count.
pub fn withinBelow(f: *const Ui.Frame, id: Id, rect: Rect, anchor: Id) bool {
    const in = f.input orelse return false;
    if (id == .none) return false;
    var from: usize = 0;
    if (anchor != .none) for (in.regions.items, 0..) |reg, i| if (reg.id == anchor) {
        from = i + 1;
        break;
    };
    for (in.regions.items, 0..) |reg, i| if (reg.id == id) {
        if (anchor != .none and from > 0) {
            const lo = @min(from, i);
            for (in.regions.items[lo..i]) |t| if (t.sense.trap) return false;
        }
        return reg.rect.x < rect.x + rect.w and rect.x < reg.rect.x + reg.rect.w and reg.rect.y < rect.y + rect.h and rect.y < reg.rect.y + reg.rect.h;
    };
    return false;
}

/// Starts the navigation view over `nav` in `rect`: its header, then
/// the pages `NavigationView.next` gives under it.
pub fn beginNavigationView(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, nav: *Navigation, opts: Options) error{OutOfMemory}!NavigationView {
    const id = f.id(src, opts.key);
    // The header: back below the root, the top page's title.
    const bar_h = common.controlHeight(f);
    const head: Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = @min(bar_h, rect.h) };
    const back_src = @src();
    const back = f.id(back_src, @intFromPtr(nav));
    // A dialog over the view (a page's) keeps its keys: not the view's.
    const focused_in = withinBelow(f, if (f.input) |in| in.focused else .none, rect, back);
    if (nav.len > 1) {
        // At the header's start: its right, right to left.
        const bx = if (f.direction == .rtl) head.x + head.w - bar_h else head.x;
        if (try button.iconButton(f, back_src, .{ .x = bx, .y = head.y, .w = bar_h, .h = head.h }, lucide.chevron_left, "Back", .{ .key = @intFromPtr(nav), .directional = true, .disabled = nav.locked })) nav.pop();
    }
    // The mouse's back button over the view.
    for (f.events) |e| switch (e) {
        .pointer_button => |b| if (b.button == .back and b.pressed and b.x >= rect.x and b.y >= rect.y and b.x < rect.x + rect.w and b.y < rect.y + rect.h) nav.pop(),
        .key => |k| if (focused_in and k.pressed and k.sym == .left and k.mods.alt and !k.mods.ctrl and !k.mods.shift) nav.pop(),
        else => {},
    };
    if (nav.top()) |t| try label.label(f, .{ .x = head.x + bar_h, .y = head.y, .w = @max(0, head.w - 2 * bar_h), .h = head.h }, t.title(), .{ .@"align" = .center });

    // The pages under it: the stack's, and the one popped while it goes.
    const body: Rect = .{ .x = rect.x, .y = head.y + head.h, .w = rect.w, .h = @max(0, rect.h - head.h) };
    const pages = try f.arena.alloc(view_stack.Page, nav.len + 1);
    var n: usize = 0;
    for (nav.entries[0..nav.len]) |*e| {
        pages[n] = .{ .name = e.name(), .title = e.title() };
        n += 1;
    }
    if (nav.popped) |*p| {
        pages[n] = .{ .name = p.name(), .title = p.title() };
        n += 1;
    }
    const shown = if (nav.top()) |t| t.name() else "";
    const refocus = nav.refocus;
    nav.refocus = .none;
    const how: view_stack.Transition = if (!opts.animate) .none else if (nav.back) .slide_right else .slide_left;
    return .{ .stack = try view_stack.beginViewStack(f, id, body, pages[0..n], shown, .{ .transition = how }), .nav = nav, .rect = rect, .focused_in = focused_in, .refocus = refocus, .back = back, .changes = nav.changes };
}

/// Ends the view `beginNavigationView` started. Escape pops, when the
/// focus was in the view and nothing in it took it.
fn endNavigationView(f: *Ui.Frame, v: *NavigationView) error{OutOfMemory}!void {
    try v.stack.end();
    const nav = v.nav;
    // Pushed or popped by a page as it was built: the page shown is the
    // old one, so another frame shows the new.
    if (nav.changes != v.changes) f.redraw = true;
    if (v.focused_in and !f.escape_taken and nav.len > 1) for (f.events) |e| {
        if (e == .key and e.key.pressed and e.key.sym == .escape and !e.key.repeat) {
            nav.pop();
            f.escape_taken = true;
            f.redraw = true;
            break;
        }
    };
    // Gone by: the popped page stays only while it slides away, once the
    // stack shows the page under it (a pop by Escape shows next frame).
    if (v.stack.from == null) if (v.stack.shown) |at| if (nav.top()) |t| {
        if (std.mem.eql(u8, v.stack.pages[at].name, t.name())) nav.popped = null;
    };
    if (v.refocus != .none) f.focus(v.refocus);
    // A pushed page with nothing to focus: the back button has it.
    if (v.stack.hand_focus and !v.stack.handed and nav.len > 1) f.focus(v.back);
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const transition = @import("../core/animate.zig").transition;
const Role = @import("../core/semantics.zig").Role;
const Node = @import("../core/semantics.zig").Node;
const Event = @import("../platform/event.zig").Event;

const view: Rect = .{ .x = 0, .y = 0, .w = 300, .h = 200 };

/// A list page whose "Open" button pushes the details page, which holds
/// two buttons.
const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    nav: Navigation = .root("list", "Files"),
    built: [4][]const u8 = undefined,
    count: usize = 0,
    pressed: ?[]const u8 = null,
    /// Something in the page (a popup) takes Escape.
    taken: bool = false,

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(300, 200, 1);
        var nv = try beginNavigationView(&s.f, @src(), view, &s.nav, .{});
        s.count = 0;
        s.pressed = null;
        while (try nv.next()) |p| {
            s.built[s.count] = p.name;
            s.count += 1;
            const at: Rect = .{ .x = p.rect.x + 20, .y = p.rect.y + 20, .w = 80, .h = 24 };
            if (std.mem.eql(u8, p.name, "list")) {
                if (try button.button(&s.f, @src(), at, "Open", .{})) {
                    s.pressed = "Open";
                    try s.nav.push(&s.f, "details", "Details");
                }
            } else {
                if (try button.button(&s.f, @src(), at, "Edit", .{})) s.pressed = "Edit";
                _ = try button.button(&s.f, @src(), .{ .x = at.x, .y = at.y + 40, .w = 80, .h = 24 }, "Share", .{});
            }
        }
        if (s.taken) s.f.escape_taken = true;
        try nv.end();
    }

    fn node(s: *Scene, role: Role, text: []const u8) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, text)) return n;
        return null;
    }

    fn clickOn(s: *Scene, role: Role, text: []const u8) void {
        const b = s.node(role, text).?.bounds;
        t_ui.click(&s.t.ui, b.x + b.w / 2, b.y + b.h / 2);
    }

    /// Opens the details page with a click, and lets it settle.
    fn open(s: *Scene) !void {
        try s.frame();
        s.clickOn(.button, "Open");
        try s.frame(); // pushed while built: it slides from the next
        try s.frame();
        s.t.ui.clock_ms += 1000;
        try s.frame();
        try s.frame();
    }

    fn top(s: *Scene) []const u8 {
        return s.nav.top().?.name();
    }
};

test "#678: a push shows the new page under a header with its title and a back button; the old one slides away" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try testing.expectEqual(1, s.count);
    try testing.expectEqualStrings("list", s.built[0]);
    try testing.expect(s.node(.label, "Files") != null);
    try testing.expectEqual(null, s.node(.button, "Back"));
    s.clickOn(.button, "Open");
    try s.frame();
    try testing.expectEqualStrings("details", s.top());
    try s.frame();
    try testing.expectEqual(2, s.count);
    try testing.expectEqualStrings("list", s.built[0]);
    try testing.expectEqualStrings("details", s.built[1]);
    try testing.expect(s.f.redraw);
    s.t.ui.clock_ms += 1000;
    try s.frame();
    try s.frame();
    try testing.expectEqual(1, s.count);
    try testing.expectEqualStrings("details", s.built[0]);
    try testing.expect(s.node(.label, "Details") != null);
    try testing.expect(s.node(.button, "Back") != null);
}

test "#440: right to left, the back button is at the header's right" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    s.t.ui.direction = .rtl;
    try s.open();
    const b = s.node(.button, "Back").?.bounds;
    try testing.expectEqual(view.x + view.w, b.x + b.w);
}

test "review of #705: a push while the view is built asks for a frame, under reduced motion too; a rejected one doesn't" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    try testing.expect(!s.f.redraw);
    s.clickOn(.button, "Open");
    try s.frame();
    try testing.expectEqualStrings("details", s.top());
    try testing.expect(s.f.redraw); // else the list stays shown until some input
    try s.frame();
    try testing.expectEqualStrings("details", s.built[0]);
    try testing.expect(!s.f.redraw);
    // A push refused (the stack full) changes nothing: no frame.
    while (s.nav.len < max_depth) try s.nav.push(&s.f, "more", "More");
    for (0..3) |_| try s.frame();
    s.f = try s.t.frame(300, 200, 1);
    var nv = try beginNavigationView(&s.f, @src(), view, &s.nav, .{});
    while (try nv.next()) |_| {}
    try testing.expectError(error.TooDeep, s.nav.push(&s.f, "x", "X"));
    try nv.end();
    try testing.expect(!s.f.redraw);
}

test "#678: Back pops: the button, Alt+Left, the mouse's back button and Escape" {
    inline for (0..4) |how| {
        var s: Scene = .{};
        try s.t.init();
        defer s.t.deinit();
        try s.open();
        switch (how) {
            0 => s.clickOn(.button, "Back"),
            1 => t_ui.keyWith(&s.t.ui, .left, .{ .alt = true }),
            2 => {
                s.t.ui.addEvent(.{ .pointer_button = .{ .button = .back, .pressed = true, .x = 150, .y = 150 } });
                s.t.ui.addEvent(.{ .pointer_button = .{ .button = .back, .pressed = false, .x = 150, .y = 150 } });
            },
            else => t_ui.key(&s.t.ui, .escape), // the focus on Edit, in the page
        }
        try s.frame();
        try s.frame();
        try testing.expectEqualStrings("list", s.top());
        // The popped page slides away over the list.
        try testing.expectEqual(2, s.count);
        try testing.expectEqualStrings("details", s.built[0]);
        try testing.expectEqualStrings("list", s.built[1]);
        s.t.ui.clock_ms += 1000;
        try s.frame();
        try s.frame();
        try testing.expectEqual(1, s.count);
        try testing.expectEqualStrings("list", s.built[0]);
    }
}

test "#678: an Escape something in the page took doesn't pop" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.open();
    s.taken = true;
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("details", s.top());
}

test "#678: at the root nothing pops, and Escape is left to others" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    s.clickOn(.button, "Open"); // the focus in the view, the stack pushed
    try s.frame();
    s.nav.pop();
    try s.frame();
    try testing.expectEqualStrings("list", s.top());
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(!s.f.escape_taken);
    s.nav.pop();
    try testing.expectEqual(1, s.nav.len);
}

test "#678: pushed, the new page's first control has the focus; popped, the one that pushed it" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.open();
    try testing.expect(s.node(.button, "Edit").?.state.focused);
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.button, "Open").?.state.focused);
    // Back by the button: the focus on Open too, not the gone Back.
    try s.open();
    s.clickOn(.button, "Back");
    try s.frame();
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.button, "Open").?.state.focused);
}

test "#678: while it slides, the page going away takes no click" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    s.clickOn(.button, "Open");
    try s.frame();
    try s.frame();
    try testing.expectEqual(2, s.count);
    // Where Open was, under the sliding pages: not Open again.
    t_ui.click(&s.t.ui, 2, 190);
    try s.frame();
    try testing.expect(s.pressed == null or !std.mem.eql(u8, s.pressed.?, "Open"));
    try testing.expectEqual(2, s.nav.len);
}

test "#678: under reduced motion a push shows the page at once" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    s.clickOn(.button, "Open");
    try s.frame();
    try s.frame();
    try testing.expectEqual(1, s.count);
    try testing.expectEqualStrings("details", s.built[0]);
}

test "#678: the stack refuses a page past max_depth and a name or title too long" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    var n: Navigation = .root("a", "A");
    for (1..max_depth) |_| try n.push(&f, "b", "B");
    try testing.expectError(error.TooDeep, n.push(&f, "c", "C"));
    try testing.expectEqual(max_depth, n.len);
    n.pop();
    const long: [max_title + 1]u8 = @splat('x');
    try testing.expectError(error.TooLong, n.push(&f, long[0 .. max_name + 1], "C"));
    try testing.expectError(error.TooLong, n.push(&f, "c", &long));
    try testing.expectEqual(max_depth - 1, n.len);
}

test "golden: a navigation view on a pushed page, dark and light" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    inline for (.{ "navigation_dark", "navigation_light" }, 0..) |name, k| {
        t.ui.theme = if (k == 0) Theme.dark else Theme.light;
        var nav: Navigation = .root("list", "Files");
        var f0 = try t.frame(240, 120, 1);
        try nav.push(&f0, "details", "Details");
        var f = try t.frame(240, 120, 1);
        var nv = try beginNavigationView(&f, @src(), .{ .x = 0, .y = 0, .w = 240, .h = 120 }, &nav, .{ .animate = false });
        while (try nv.next()) |p| try label.label(&f, .{ .x = p.rect.x + 12, .y = p.rect.y + 8, .w = p.rect.w - 24, .h = 24 }, "report.pdf, 2 MB", .{});
        try nv.end();
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "golden: left to right and right to left: a header, a laid-out row, a chevron and a popup" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const layout = @import("../core/layout.zig");
    const popup = @import("popup.zig");
    inline for (.{ "direction_ltr", "direction_rtl" }, 0..) |name, k| {
        t.ui.direction = if (k == 0) .ltr else .rtl;
        var nav: Navigation = .root("list", "Files");
        var f0 = try t.frame(240, 140, 1);
        try nav.push(&f0, "details", "Details");
        var open = true;
        var f = try t.frame(240, 140, 1);
        var nv = try beginNavigationView(&f, @src(), .{ .x = 0, .y = 0, .w = 240, .h = 140 }, &nav, .{ .animate = false });
        var anchor: Rect = undefined;
        while (try nv.next()) |p| {
            var l: layout.Layout = .{ .arena = f.arena, .direction = f.direction };
            const row = try l.node(.none, .{ .width = .grow, .padding = .all(8), .gap = 8, .cross_align = .center });
            const name_n = try l.node(row, .{ .content = try label.content(&f, "Name", .{}) });
            const open_n = try l.node(row, .{ .content = try button.content(&f, "Open") });
            const chev = try l.node(row, .{ .width = .fixed(12), .height = .fixed(12) });
            l.solve(p.rect);
            try label.label(&f, l.rect(name_n), "Name", .{});
            anchor = l.rect(open_n);
            _ = try button.button(&f, @src(), anchor, "Open", .{});
            const c = l.rect(chev);
            try common.chevron(&f, c.x + c.w / 2, c.y + c.h / 2, 0, f.theme.colors.text);
        }
        try nv.end();
        if (try popup.beginPopup(&f, @src(), &open, anchor, 90, 30, .{})) |pop| {
            const in = pop.rect;
            try label.label(&f, in, "Item", .{});
            try pop.end();
        }
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}
