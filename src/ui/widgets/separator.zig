// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Separator: a line between groups of widgets. Spacer: an empty
//! layout node that takes the room its siblings leave, pushing what
//! comes after it to the far end.
//!
//!     try zui.widgets.separator(f, rect, .{});
//!     _ = try zui.widgets.spacer(&l, row);

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Color = @import("../render/color.zig").Color;
const layout = @import("../core/layout.zig");

/// Which way the line runs.
pub const Axis = enum { horizontal, vertical };

/// How a separator is drawn.
pub const Options = struct {
    axis: Axis = .horizontal,
    /// Logical pixels; drawn at least one whole pixel thick.
    thickness: f32 = 1,
    /// Null for the theme's border color.
    color: ?Color = null,
};

/// Draws a line along `rect` (pixels), through its middle, snapped to
/// whole pixels so it stays sharp.
pub fn separator(f: *Ui.Frame, rect: Rect, opts: Options) error{OutOfMemory}!void {
    try f.describe(.{ .role = .separator, .bounds = rect });
    const t = @max(1, @round(opts.thickness * f.scale));
    const line: Rect = switch (opts.axis) {
        .horizontal => .{ .x = rect.x, .y = @round(rect.y + (rect.h - t) / 2), .w = rect.w, .h = t },
        .vertical => .{ .x = @round(rect.x + (rect.w - t) / 2), .y = rect.y, .w = t, .h = rect.h },
    };
    try f.add(.{ .rect = .{ .rect = line, .color = opts.color orelse f.theme.colors.border } });
}

/// An empty node under `parent` that grows into the room left.
pub fn spacer(l: *layout.Layout, parent: layout.Node) error{OutOfMemory}!layout.Node {
    return l.node(parent, .{ .width = .grow, .height = .grow });
}

const testing = std.testing;

test "a separator is a line through the middle of its rect, whole pixels thick" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(100, 100, 1.5);
    try separator(&f, .{ .x = 0, .y = 10, .w = 50, .h = 9 }, .{});
    const r = f.list.commands.items[0].rect;
    try testing.expectEqual(Rect{ .x = 0, .y = 14, .w = 50, .h = 2 }, r.rect); // 1.5 px rounds to 2
    try testing.expectEqual(f.theme.colors.border, r.color);
    try testing.expectEqual(.separator, f.semantics.nodes.items[0].role);
    f = try ui.begin(100, 100, 1);
    try separator(&f, .{ .x = 10, .y = 0, .w = 8, .h = 30 }, .{ .axis = .vertical });
    try testing.expectEqual(Rect{ .x = 14, .y = 0, .w = 1, .h = 30 }, f.list.commands.items[0].rect.rect);
}

test "a spacer takes the room its siblings leave" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var l: layout.Layout = .init(arena.allocator());
    const row = try l.node(.none, .{ .width = .grow, .height = .grow });
    const a = try l.node(row, .{ .width = .fixed(10), .height = .fixed(10) });
    const gap = try spacer(&l, row);
    const b = try l.node(row, .{ .width = .fixed(10), .height = .fixed(10) });
    l.solve(.{ .x = 0, .y = 0, .w = 100, .h = 10 });
    try testing.expectEqual(0, l.rect(a).x);
    try testing.expectEqual(80, l.rect(gap).w);
    try testing.expectEqual(90, l.rect(b).x);
}
