// SPDX-License-Identifier: MIT

//! Ellipses (#1021): a fill and a border inside a rect, drawn as vector
//! paths (`path.ellipseIn`), so the software renderer, the PDF writer and
//! damage tracking take them as any path; not square, still an ellipse
//! (a fully rounded rect is a pill).

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const DrawList = @import("../render/DrawList.zig");
const path = @import("../render/path.zig");
const Color = @import("../render/color.zig").Color;

const Rect = DrawList.Rect;

pub const Options = struct {
    /// What fills it; null: no fill.
    fill: ?path.Paint = null,
    /// Its border, inside the rect; null: none.
    border: ?Border = null,

    pub const Border = struct {
        /// Logical pixels (times the frame's scale).
        width: f32 = 1,
        color: Color,
    };
};

/// Draws the ellipse filling `rect` (pixels): its fill, then its border
/// within the rect. Decoration only: no semantic node (an app's canvas
/// describes its shapes as it sees fit).
pub fn ellipse(f: *Ui.Frame, rect: Rect, opts: Options) error{OutOfMemory}!void {
    if (opts.fill) |paint| {
        const buf = try f.arena.create([6]path.Segment);
        const segs = path.ellipseIn(buf, rect);
        if (segs.len > 0) try f.draw(.{ .path = .{ .segments = segs, .paint = paint } });
    }
    if (opts.border) |b| {
        const w = b.width * f.scale;
        // NaN, none or past the rect's middle: no border.
        if (!(w > 0) or w * 2 > @min(rect.w, rect.h)) return;
        const buf = try f.arena.create([6]path.Segment);
        // Stroked along a line half its width in: all of it inside.
        const inner: Rect = .{ .x = rect.x + w / 2, .y = rect.y + w / 2, .w = rect.w - w, .h = rect.h - w };
        const segs = path.ellipseIn(buf, inner);
        if (segs.len > 0) try f.draw(.{ .path = .{ .segments = segs, .paint = .{ .solid = b.color }, .stroke = .{ .width = w } } });
    }
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

test "#1021: an ellipse's fill and border are paths inside its rect, at the frame's scale" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 2);
    const r: Rect = .{ .x = 10, .y = 10, .w = 120, .h = 40 };
    try ellipse(&f, r, .{ .fill = .{ .solid = .hex(0x89b4fa) }, .border = .{ .width = 2, .color = .hex(0xcdd6f4) } });
    var paths: usize = 0;
    for (f.list.commands.items) |c| if (c == .path) {
        paths += 1;
        const p = c.path;
        if (p.stroke) |s| {
            try testing.expectEqual(@as(f32, 4), s.width);
            // Its middle half a width in from the rect: the border stays inside.
            try testing.expectEqual(@as(f32, 10 + 120 - 2), p.segments[0].move.x);
        } else try testing.expectEqual(@as(f32, 10 + 120), p.segments[0].move.x);
    };
    try testing.expectEqual(2, paths);
    try f.end();
    // An empty rect draws nothing.
    var g = try t.frame(200, 100, 1);
    try ellipse(&g, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .{ .fill = .{ .solid = .hex(0xffffff) } });
    try testing.expectEqual(0, g.list.commands.items.len);
    try g.end();
}

test "golden: ellipses wide, tall and round, filled and bordered, at 1x and 2x" {
    const golden = @import("../render/golden.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    inline for (.{ 1, 2 }, .{ "ellipses_1x", "ellipses_2x" }) |si, name| {
        const s: f32 = si;
        var f = try t.frame(160 * s, 60 * s, s);
        const c = f.theme.colors;
        const shapes = [_]Rect{ .{ .x = 8, .y = 10, .w = 70, .h = 40 }, .{ .x = 88, .y = 6, .w = 24, .h = 48 }, .{ .x = 118, .y = 14, .w = 32, .h = 32 } };
        for (shapes, 0..) |r0, i| {
            const r: Rect = .{ .x = r0.x * s, .y = r0.y * s, .w = r0.w * s, .h = r0.h * s };
            try ellipse(&f, r, .{
                .fill = if (i == 1) null else .{ .solid = c.accent },
                .border = if (i == 0) null else .{ .width = 2, .color = c.text },
            });
        }
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}
