// SPDX-License-Identifier: MIT

//! Focus groups: several focusable widgets that are one Tab stop, with
//! the arrow keys moving between them (WAI-ARIA's roving tabindex):
//! radios, a toolbar's controls, a segmented control's segments.
//!
//!     try f.beginFocusGroup(f.id(@src(), 0), .{ .role = .radio_group, .label = "Size" });
//!     _ = try zui.widgets.radio(f, @src(), a, "Small", &size, .small, .{});
//!     _ = try zui.widgets.radio(f, @src(), b, "Large", &size, .large, .{});
//!     f.endFocusGroup();
//!
//! Every focusable widget built between `beginFocusGroup` and
//! `endFocusGroup` is a member. Of those, Tab lands only on one: the
//! focused member, else the one a widget said is current
//! (`Frame.focusGroupCurrent`: the checked radio), else the one focused
//! last, else the first. Focused, the arrow keys move to the next and
//! previous member, Home and End to the first and last; a radio takes
//! the arrow as a choice (`Frame.focusMovedTo`), a toolbar button
//! doesn't. Arrows wrap from the last member to the first by default
//! (APG requires it for radios and allows it for toolbars), unless
//! `Options.wrap` is off.
//!
//! The arrows move between last frame's members (input is routed to
//! where widgets were a frame ago, as everywhere in zui): a widget not
//! built (a disabled radio) is passed over. The group is a semantic node (`Options.role`) holding its
//! members' nodes, as big as all of them.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/practices/keyboard-interface/#kbd_roving_tabindex,
//! https://www.w3.org/WAI/ARIA/apg/patterns/radio/,
//! https://www.w3.org/WAI/ARIA/apg/patterns/toolbar/
// ponytail: one group open at a time (no toolbar holding a radio
// group); a stack of open groups would lift it.
// ponytail: the arrows are read before the frame's Tabs are undone: an
// arrow and a Tab in one frame move focus as if the Tab came first.

const std = @import("std");
const Ui = @import("Ui.zig");
const Id = @import("id.zig").Id;
const Role = @import("semantics.zig").Role;
const Key = @import("../platform/key.zig").Key;
const Input = @import("input.zig").Input;

/// Which arrow keys move between members.
pub const Orientation = enum {
    /// Left and Right (a toolbar).
    horizontal,
    /// Up and Down.
    vertical,
    /// All four: Right and Down to the next, Left and Up to the
    /// previous (a radio group).
    both,
};

/// How a focus group is built.
pub const Options = struct {
    /// What the group is, for the semantic tree: `radio_group`,
    /// `toolbar`, or a plain `group`.
    role: Role = .group,
    /// What the group is about ("Size"), for the semantic tree.
    label: []const u8 = "",
    orientation: Orientation = .both,
    /// From the last member the next arrow goes to the first, and back.
    wrap: bool = true,
};

/// The group being built (`Frame.focus_group`).
pub const Open = struct {
    id: Id,
    opts: Options,
    /// Where its members start among the regions being registered.
    regions_from: usize,
    /// Its node, in the frame's semantic tree.
    node: usize,
    /// The member a widget said is current (`Frame.focusGroupCurrent`).
    current: Id = .none,
    /// The member the arrows moved focus to this frame, or none.
    moved: Id = .none,
};

/// Starts group `id` (`Frame.beginFocusGroup`): moves focus for the
/// arrow keys sent to its members, then opens its node.
pub fn begin(f: *Ui.Frame, id: Id, opts: Options) error{OutOfMemory}!void {
    std.debug.assert(f.focus_group == null); // groups don't nest
    var g: Open = .{ .id = id, .opts = opts, .regions_from = 0, .node = f.semantics.nodes.items.len };
    if (f.input) |in| {
        g.regions_from = in.next.items.len;
        for (f.events, 0..) |e, k| {
            if (e != .key or !e.key.pressed) continue;
            const m = e.key.mods;
            if (m.ctrl or m.alt or m.super) continue;
            // Sent to a member: a frame built by hand has no targets.
            const from = if (f.targets.len == f.events.len) f.targets[k] else in.focused;
            if (from == .none or from != in.focused) continue;
            const to = step(in.neighbours(id), e.key.sym, opts) orelse continue;
            if (to == from) continue;
            f.focusAfter(to, k);
            in.focus_by_key = true;
            g.moved = to;
        }
    }
    try f.beginNode(.{ .id = id, .role = opts.role, .label = opts.label, .bounds = .{ .x = 0, .y = 0, .w = 0, .h = 0 } });
    f.focus_group = g;
}

/// Where `key` moves focus from the focused member (`n`); null for a
/// key that doesn't move it, or focus outside the group. Members laid
/// out from the right (`Neighbours.reversed`: a right-to-left frame's
/// mirrored layout, #379) make Left forward and Right back; a group a
/// right-to-left frame still lays out from the left keeps Right forward.
fn step(n: Input.Neighbours, key: Key, opts: Options) ?Id {
    const rtl = n.reversed;
    if (!n.seen) return null;
    const across = opts.orientation != .vertical;
    const down = opts.orientation != .horizontal;
    const forward = switch (key) {
        .home => return n.first,
        .end => return n.last,
        .right => if (across) !rtl else return null,
        .left => if (across) rtl else return null,
        .down => if (down) true else return null,
        .up => if (down) false else return null,
        else => return null,
    };
    if (forward) return if (n.after != .none) n.after else if (opts.wrap) n.first else n.last;
    return if (n.before != .none) n.before else if (opts.wrap) n.last else n.first;
}

/// Ends the group `begin` started (`Frame.endFocusGroup`): marks its
/// members and which one Tab lands on.
pub fn end(f: *Ui.Frame) void {
    const g = f.focus_group orelse unreachable; // an endFocusGroup without beginFocusGroup
    f.focus_group = null;
    f.endNode();
    const nodes = f.semantics.nodes.items;
    if (nodes.len > g.node + 1) {
        var b = nodes[g.node + 1].bounds;
        for (nodes[g.node + 2 ..]) |c| {
            const x1 = @max(b.x + b.w, c.bounds.x + c.bounds.w);
            const y1 = @max(b.y + b.h, c.bounds.y + c.bounds.h);
            b.x = @min(b.x, c.bounds.x);
            b.y = @min(b.y, c.bounds.y);
            b.w = x1 - b.x;
            b.h = y1 - b.y;
        }
        nodes[g.node].bounds = b;
    }
    const in = f.input orelse return;
    const members = in.next.items[g.regions_from..];
    // The Tab stop: the focused member, the current one, last frame's
    // stop (the member focused last), the first.
    var focused: Id = .none;
    var current: Id = .none;
    var was: Id = .none;
    var first: Id = .none;
    const last_stop = lastStop(in, g.id);
    for (members) |r| if (r.sense.focus) {
        if (first == .none) first = r.id;
        if (r.id == in.focused) focused = r.id;
        if (r.id == g.current) current = r.id;
        if (r.id != .none and r.id == last_stop) was = r.id;
    };
    const stop = if (focused != .none) focused else if (current != .none) current else if (was != .none) was else first;
    for (members) |*r| if (r.sense.focus) {
        r.group = g.id;
        r.tab_stop = r.id == stop;
    };
}

/// Group `group`'s Tab stop last frame, or none.
fn lastStop(in: *const Input, group: Id) Id {
    for (in.regions.items) |r| if (r.group == group and r.tab_stop) return r.id;
    return .none;
}

const testing = std.testing;
const t_ui = @import("../widgets/test_ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;

/// A focusable widget at x = 30 × `k`.
/// Tests' layout: members from the right in a right-to-left frame,
/// unless `ltr_anyway` (a widget that doesn't mirror).
var ltr_anyway = false;

fn item(f: *Ui.Frame, k: usize) !Id {
    const id = f.id(@src(), k);
    const x: f32 = @floatFromInt(30 * k);
    const r: Rect = .{ .x = if (f.direction == .rtl and !ltr_anyway) 180 - x else x, .y = 0, .w = 20, .h = 20 };
    _ = try f.interact(id, r, .{ .click = true, .focus = true });
    try f.describe(.{ .id = id, .role = .button, .bounds = r });
    return id;
}

/// One call site: `@src()` is part of the id.
fn groupId(f: *Ui.Frame) Id {
    return f.id(@src(), 0);
}

const Built = struct { before: Id, members: [3]Id, after: Id, group: Id };

/// A widget, a group of three, a widget; `current`: the member said
/// current.
fn build(f: *Ui.Frame, opts: Options, current: ?usize) !Built {
    var b: Built = undefined;
    b.before = try item(f, 0);
    b.group = groupId(f);
    try f.beginFocusGroup(b.group, opts);
    for (&b.members, 1..) |*m, k| {
        m.* = try item(f, k);
        if (current == k - 1) f.focusGroupCurrent(m.*);
    }
    f.endFocusGroup();
    b.after = try item(f, 4);
    return b;
}

/// Presses `keys` (one frame), builds, and says where focus is.
fn press(t: *t_ui.TestUi, keys: []const Key, opts: Options, current: ?usize) !struct { Built, Id } {
    for (keys) |k| t_ui.key(&t.ui, k);
    var f = try t.frame(200, 100, 1);
    const b = try build(&f, opts, current);
    return .{ b, f.input.?.focused };
}

fn pressShift(t: *t_ui.TestUi, opts: Options) !struct { Built, Id } {
    t_ui.keyWith(&t.ui, .tab, .{ .shift = true });
    return press(t, &.{}, opts, null);
}

test "a group is one Tab stop: its first member, from either side" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try press(&t, &.{}, .{}, null);
    var r = try press(&t, &.{.tab}, .{}, null);
    try testing.expectEqual(r[0].before, r[1]);
    r = try press(&t, &.{.tab}, .{}, null);
    try testing.expectEqual(r[0].members[0], r[1]);
    r = try press(&t, &.{.tab}, .{}, null);
    try testing.expectEqual(r[0].after, r[1]); // past the other two
    r = try pressShift(&t, .{});
    try testing.expectEqual(r[0].members[0], r[1]);
    r = try pressShift(&t, .{});
    try testing.expectEqual(r[0].before, r[1]);
}

test "Tab lands on the current member (the checked radio)" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try press(&t, &.{}, .{}, 2);
    var r = try press(&t, &.{ .tab, .tab }, .{}, 2);
    try testing.expectEqual(r[0].members[2], r[1]);
    r = try press(&t, &.{.tab}, .{}, 2);
    try testing.expectEqual(r[0].after, r[1]);
    r = try pressShift(&t, .{});
    try testing.expectEqual(r[0].members[2], r[1]);
}

test "arrows move within the group, wrapping; Home and End go to its ends" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try press(&t, &.{}, .{}, null);
    _ = try press(&t, &.{ .tab, .tab }, .{}, null);
    for ([_]struct { Key, usize }{
        .{ .right, 1 }, .{ .down, 2 }, .{ .right, 0 }, // wrapped
        .{ .left, 2 },  .{ .up, 1 },   .{ .home, 0 },
        .{ .end, 2 },
    }) |c| {
        const r = try press(&t, &.{c[0]}, .{}, null);
        try testing.expectEqual(r[0].members[c[1]], r[1]);
    }
}

test "#379: right to left, Left moves to the next member and Right to the one before" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.direction = .rtl;
    _ = try press(&t, &.{}, .{}, null);
    _ = try press(&t, &.{ .tab, .tab }, .{}, null);
    for ([_]struct { Key, usize }{ .{ .left, 1 }, .{ .left, 2 }, .{ .right, 1 }, .{ .down, 2 }, .{ .up, 1 } }) |c| {
        const r = try press(&t, &.{c[0]}, .{}, null);
        try testing.expectEqual(r[0].members[c[1]], r[1]);
    }
}

test "#379 review: a group a right-to-left frame lays out from the left keeps Right forward" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.direction = .rtl;
    ltr_anyway = true;
    defer ltr_anyway = false;
    _ = try press(&t, &.{}, .{}, null);
    _ = try press(&t, &.{ .tab, .tab }, .{}, null);
    for ([_]struct { Key, usize }{ .{ .right, 1 }, .{ .right, 2 }, .{ .left, 1 } }) |c| {
        const r = try press(&t, &.{c[0]}, .{}, null);
        try testing.expectEqual(r[0].members[c[1]], r[1]);
    }
}

test "a horizontal group leaves Up and Down alone; without wrap the ends stay" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const bar: Options = .{ .role = .toolbar, .orientation = .horizontal, .wrap = false };
    _ = try press(&t, &.{}, bar, null);
    _ = try press(&t, &.{ .tab, .tab }, bar, null);
    for ([_]struct { Key, usize }{ .{ .down, 0 }, .{ .left, 0 }, .{ .right, 1 }, .{ .up, 1 }, .{ .right, 2 }, .{ .right, 2 } }) |c| {
        const r = try press(&t, &.{c[0]}, bar, null);
        try testing.expectEqual(r[0].members[c[1]], r[1]);
    }
    const col: Options = .{ .orientation = .vertical };
    const r = try press(&t, &.{ .right, .down }, col, null);
    try testing.expectEqual(r[0].members[0], r[1]); // wrapped from the last
}

test "Tab comes back to the member focused last" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try press(&t, &.{}, .{}, null);
    _ = try press(&t, &.{ .tab, .tab, .right }, .{}, null);
    var r = try press(&t, &.{.tab}, .{}, null);
    try testing.expectEqual(r[0].after, r[1]);
    r = try pressShift(&t, .{});
    try testing.expectEqual(r[0].members[1], r[1]);
}

test "arrows with Ctrl or Alt, or sent to a widget outside, move nothing" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try press(&t, &.{}, .{}, null);
    var r = try press(&t, &.{ .tab, .right }, .{}, null);
    try testing.expectEqual(r[0].before, r[1]);
    _ = try press(&t, &.{.tab}, .{}, null);
    t_ui.keyWith(&t.ui, .right, .{ .ctrl = true });
    t_ui.keyWith(&t.ui, .right, .{ .alt = true });
    r = try press(&t, &.{}, .{}, null);
    try testing.expectEqual(r[0].members[0], r[1]);
}

test "an arrow says where it moved focus, and the keys after it go there" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try press(&t, &.{}, .{}, null);
    _ = try press(&t, &.{ .tab, .tab }, .{}, null);
    t_ui.key(&t.ui, .right);
    t_ui.key(&t.ui, .space);
    var f = try t.frame(200, 100, 1);
    const before = try item(&f, 0);
    try f.beginFocusGroup(groupId(&f), .{});
    const a = try item(&f, 1);
    const b = try item(&f, 2);
    try testing.expect(!f.focusMovedTo(a) and f.focusMovedTo(b));
    try testing.expect(!f.focusMovedTo(.none) and !f.focusMovedTo(before));
    try testing.expectEqual(b, f.targets[1]); // the Space
    try testing.expect(f.input.?.focus_by_key); // as by Tab: tooltips show
    _ = try item(&f, 3);
    f.endFocusGroup();
    try testing.expect(!f.focusMovedTo(b)); // only while the group is open
}

test "the group is a node holding its members, as big as they are" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try build(&f, .{ .role = .radio_group, .label = "Size" }, null);
    const n = f.semantics.nodes.items;
    try testing.expectEqual(6, n.len);
    try testing.expectEqual(.radio_group, n[1].role);
    try testing.expectEqualStrings("Size", n[1].label);
    try testing.expectEqual(Rect{ .x = 30, .y = 0, .w = 80, .h = 20 }, n[1].bounds);
    for (n[2..5]) |m| try testing.expectEqual(1, m.depth);
    try testing.expectEqual(0, n[5].depth);
}

test "a member not built (disabled) is passed over; an empty group is fine" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for (0..3) |frame| {
        if (frame == 1) t_ui.key(&t.ui, .tab);
        if (frame == 2) t_ui.key(&t.ui, .right);
        var f = try t.frame(200, 100, 1);
        try f.beginFocusGroup(f.id(@src(), 0), .{});
        const a = try item(&f, 1);
        const c = try item(&f, 3);
        f.endFocusGroup();
        if (frame == 1) try testing.expectEqual(a, f.input.?.focused);
        if (frame == 2) try testing.expectEqual(c, f.input.?.focused);
    }
    var f = try t.frame(200, 100, 1);
    try f.beginFocusGroup(f.id(@src(), 0), .{});
    f.endFocusGroup();
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 0, .h = 0 }, f.semantics.nodes.items[0].bounds);
}

test "out of memory opening the group's node leaves no group open" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var failing: std.testing.FailingAllocator = .init(arena.allocator(), .{ .fail_index = 0 });
    var f: Ui.Frame = .{ .arena = failing.allocator(), .width = 100, .height = 100, .scale = 1 };
    try testing.expectError(error.OutOfMemory, f.beginFocusGroup(.none, .{}));
    try testing.expect(f.focus_group == null);
    // A frame built by hand (no input routing) still gets the node.
    var g: Ui.Frame = .{ .arena = arena.allocator(), .width = 100, .height = 100, .scale = 1 };
    try g.beginFocusGroup(.none, .{ .role = .toolbar });
    g.focusGroupCurrent(.none);
    g.endFocusGroup();
    try testing.expectEqual(.toolbar, g.semantics.nodes.items[0].role);
}
