// SPDX-License-Identifier: MIT

//! Icon: a vector icon or a glyph, centered in a rectangle.
//!
//!     try zui.widgets.icon(f, rect, zui.icons.lucide.folder, .{ .label = "Open" });
//!     try zui.widgets.icon(f, rect, 0xe145, .{ .label = "Add" });
//!
//! A vector icon (`zui.icons.Icon`: Lucide, bundled; any Iconify set
//! or SVG folder an app generates with build.zig's `iconSet`; or one
//! loaded at run time, `icons.fromSvg`/`fromIconify`) is drawn
//! as paths: its grid scaled to the size, whole pixels at its top left,
//! its `currentColor` shapes in the theme's text color (or the caller's),
//! its own colors kept; strokes scale with it, `weight` makes them
//! thinner or bolder. A code point is drawn from the frame's faces: an
//! icon font (Material Symbols, a Nerd Font) or any symbol a text font
//! has (★, ✓, →).
//!
//! An icon with a label says what it is (role `image`); one without is
//! decoration, beside text that says it, and isn't in the semantic tree.
// ponytail: a vector icon's outline is decoded once and kept
// (`Frame.iconPath`), but rasterized on every render that redraws it,
// not cached as a mask keyed by icon and size the way glyphs are; a
// mask cache in the renderer if icon-heavy frames show it.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Color = @import("../render/color.zig").Color;
const measure = @import("../text/measure.zig");
const text_run = @import("../text/run.zig");
const icons = @import("../icons/icons.zig");
const path = @import("../render/path.zig");

/// How an icon is drawn.
pub const Options = struct {
    /// Size in logical pixels; null for the rectangle's height.
    size: ?f32 = null,
    /// Null for the theme's text color.
    color: ?Color = null,
    /// What it means, for the semantic tree; empty for decoration.
    label: []const u8 = "",
    /// A vector icon's stroke widths times this: below 1 thinner, above
    /// bolder (Lucide's 2 on its 24 grid is 1).
    weight: f32 = 1,
    /// It points a way (an arrow, a chevron, a back button's): mirrored in
    /// a right-to-left frame (`Frame.direction`), as GTK's `-rtl` icons.
    directional: bool = false,
};

/// Draws `what` centered in `rect` (pixels): a vector icon
/// (`zui.icons.Icon`) or a code point (any integer, as `u21`).
pub fn icon(f: *Ui.Frame, rect: Rect, what: anytype, opts: Options) error{OutOfMemory}!void {
    if (opts.label.len > 0) try f.describe(.{ .role = .image, .label = opts.label, .bounds = rect });
    if (@TypeOf(what) == icons.Icon) return vector(f, rect, what, opts);
    try glyph(f, rect, what, opts);
}

/// Draws the paths of `ic`.
fn vector(f: *Ui.Frame, rect: Rect, ic: icons.Icon, opts: Options) error{OutOfMemory}!void {
    const size = if (opts.size) |s| s * f.scale else rect.h;
    if (!(ic.width > 0 and ic.height > 0 and size > 0)) return;
    const s = size / ic.height;
    // The grid's corner on a whole pixel, so lines on whole grid units
    // (Lucide's, at 24 px) are crisp.
    const x = @round(rect.x + (rect.w - ic.width * s) / 2);
    const y = @round(rect.y + (rect.h - size) / 2);
    // A directional icon in a right-to-left frame: mirrored across its box.
    const grid: path.Transform = if (opts.directional and f.direction == .rtl)
        .{ .a = -s, .d = s, .e = x + (ic.x + ic.width) * s, .f = y - ic.y * s }
    else
        .{ .a = s, .d = s, .e = x - ic.x * s, .f = y - ic.y * s };
    const tint = opts.color orelse f.theme.colors.text;
    for (ic.shapes) |sh| {
        const segments = f.iconPath(sh.d) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => continue, // an app's hand-written icon: the rest still drawn
        };
        var color = sh.color orelse tint;
        if (sh.color == null) color.a = @intCast(@as(u16, tint.a) * sh.tint_alpha / 255);
        var stroke = sh.stroke;
        if (stroke) |*st| st.width *= opts.weight;
        try f.add(.{ .path = .{ .segments = segments, .paint = .{ .solid = color }, .rule = sh.rule, .stroke = stroke, .transform = sh.transform.then(grid) } });
    }
}

/// Draws code point `cp`.
fn glyph(f: *Ui.Frame, rect: Rect, cp: u21, opts: Options) error{OutOfMemory}!void {
    if (f.faces.len == 0) return;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return; // not a scalar value: nothing to draw
    const size = if (opts.size) |s| s * f.scale else rect.h;
    const r = try f.textRun(f.faces, buf[0..n], size, null);
    const m = measure.lineMetricsFor(f.faces, buf[0..n], size);
    const baseline = rect.y + (rect.h - m.ascent - m.descent) / 2 + m.ascent;
    try text_run.draw(&f.list, f.arena, r, rect.x + (rect.w - r.width) / 2, @round(baseline), opts.color orelse f.theme.colors.text);
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

test "an icon is its glyph centered in the rect, at the rect's height unless told" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    const rect: Rect = .{ .x = 10, .y = 10, .w = 40, .h = 20 };
    try icon(&f, rect, '+', .{ .label = "Add" });
    const g = t_ui.first(&f, .glyph).?;
    try testing.expectEqual(t.sans.glyphIndex('+'), g.glyph);
    try testing.expectEqual(20, g.size);
    const w = measure.width(&t.faces, "+", 20);
    try testing.expectApproxEqAbs(rect.x + (rect.w - w) / 2, g.x, 0.01);
    try testing.expectEqual(f.theme.colors.text, g.color);
    const n = f.semantics.nodes.items;
    try testing.expectEqual(.image, n[0].role);
    try testing.expectEqualStrings("Add", n[0].label);
    var g2 = try t.frame(100, 100, 2);
    try icon(&g2, rect, '+', .{ .size = 8 });
    try testing.expectEqual(16, t_ui.first(&g2, .glyph).?.size);
}

test "an icon without a label is decoration: not in the semantic tree" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    try icon(&f, .{ .x = 0, .y = 0, .w = 20, .h = 20 }, '+', .{});
    try testing.expectEqual(1, t_ui.glyphs(&f));
    try testing.expectEqual(0, f.semantics.nodes.items.len);
}

const golden = @import("../render/golden.zig");

/// A 10 × 10 icon: a tinted diagonal stroke and a red half-opaque dot.
const test_icon: icons.Icon = .{ .width = 10, .height = 10, .shapes = &.{
    .{ .d = "M0 0L10 10", .stroke = .{ .width = 1, .cap = .round }, .tint_alpha = 128 },
    .{ .d = "M4 4L6 4L6 6Z", .color = .hexa(0xff000080) },
} };

test "#440: a directional icon is mirrored in a right-to-left frame, about its middle; others aren't" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.direction = .rtl;
    var f = try t.frame(100, 100, 1);
    const rect: Rect = .{ .x = 10, .y = 10, .w = 40, .h = 20 };
    try icon(&f, rect, test_icon, .{ .directional = true });
    try icon(&f, rect, test_icon, .{});
    const flipped = f.list.commands.items[0].path.transform;
    const plain = f.list.commands.items[2].path.transform;
    try testing.expectEqual(path.Transform{ .a = 2, .d = 2, .e = 20, .f = 10 }, plain);
    // Grid x 0 lands on the right edge of the 20 px icon (40), x 10 on its left (20).
    try testing.expectEqual(40, flipped.apply(.{ .x = 0, .y = 0 }).x);
    try testing.expectEqual(20, flipped.apply(.{ .x = 10, .y = 0 }).x);
    try testing.expectEqual(10, flipped.apply(.{ .x = 0, .y = 0 }).y);
    try f.end();
}

test "a vector icon is its shapes as paths, its grid scaled into the rect's middle, tinted" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    try icon(&f, .{ .x = 10, .y = 10, .w = 40, .h = 20 }, test_icon, .{ .label = "Diagonal" });
    var paths: [2]path.Path = undefined;
    var n: usize = 0;
    for (f.list.commands.items) |c| if (c == .path) {
        paths[n] = c.path;
        n += 1;
    };
    try testing.expectEqual(2, n);
    // 20 px high: twice the grid, at x 10 + (40 - 20) / 2.
    try testing.expectEqual(path.Transform{ .a = 2, .d = 2, .e = 20, .f = 10 }, paths[0].transform);
    try testing.expectEqual(2, paths[0].segments.len);
    try testing.expectEqual(path.Segment{ .line = .{ .x = 10, .y = 10 } }, paths[0].segments[1]);
    try testing.expectEqual(1, paths[0].stroke.?.width);
    try testing.expectEqual(path.Cap.round, paths[0].stroke.?.cap);
    var tint = f.theme.colors.text;
    tint.a = 128;
    try testing.expectEqual(tint, paths[0].paint.solid);
    try testing.expectEqual(@import("../render/color.zig").Color.hexa(0xff000080), paths[1].paint.solid);
    try testing.expectEqual(null, paths[1].stroke);
    const nodes = f.semantics.nodes.items;
    try testing.expectEqual(.image, nodes[0].role);
    try testing.expectEqualStrings("Diagonal", nodes[0].label);
}

test "a vector icon takes the caller's color, size and weight, and lands on whole pixels" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1.5);
    const red = @import("../render/color.zig").Color.hex(0xff0000);
    try icon(&f, .{ .x = 0.5, .y = 0.25, .w = 31, .h = 31 }, test_icon, .{ .size = 16, .color = red, .weight = 1.5 });
    const p = t_ui.first(&f, .path).?;
    // 16 logical px at 1.5 is 24 px: 2.4 a grid unit, its corner rounded.
    try testing.expectApproxEqAbs(2.4, p.transform.a, 1e-6);
    try testing.expectEqual(@round(0.5 + (31.0 - 24.0) / 2.0), p.transform.e);
    try testing.expectEqual(@round(0.25 + (31.0 - 24.0) / 2.0), p.transform.f);
    try testing.expectEqual(1.5, p.stroke.?.width);
    try testing.expectEqual(@as(u8, 128), p.paint.solid.a);
    try testing.expectEqual(red.r, p.paint.solid.r);
    try testing.expectEqual(0, f.semantics.nodes.items.len);
}

test "a shape whose path data is malformed is left out; an empty grid draws nothing" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    try icon(&f, .{ .x = 0, .y = 0, .w = 20, .h = 20 }, icons.Icon{ .width = 10, .height = 10, .shapes = &.{ .{ .d = "M0 0L1" }, .{ .d = "M0 0L1 1" } } }, .{});
    var n: usize = 0;
    for (f.list.commands.items) |c| n += @intFromBool(c == .path);
    try testing.expectEqual(1, n);
    try icon(&f, .{ .x = 0, .y = 0, .w = 20, .h = 20 }, icons.Icon{ .width = 0, .height = 10, .shapes = &.{.{ .d = "M0 0L1 1" }} }, .{});
    try icon(&f, .{ .x = 0, .y = 0, .w = 20, .h = 0 }, test_icon, .{});
    n = 0;
    for (f.list.commands.items) |c| n += @intFromBool(c == .path);
    try testing.expectEqual(1, n);
}

/// Lucide icons at 16, 20 and 24 logical px, a row each.
fn lucideRows(f: *Ui.Frame) !void {
    const l = icons.lucide;
    const set = [_]icons.Icon{ l.house, l.folder_open, l.search, l.settings, l.check, l.x, l.chevron_right, l.circle_alert, l.trash_2, l.copy };
    var y: f32 = 4;
    for ([_]f32{ 16, 20, 24 }) |size| {
        const px = size * f.scale;
        for (set, 0..) |ic, i| {
            const x = 4 * f.scale + @as(f32, @floatFromInt(i)) * (px + 8 * f.scale);
            try icon(f, .{ .x = x, .y = y * f.scale, .w = px, .h = px }, ic, .{});
        }
        y += size + 8;
    }
}

test "golden: Lucide icons at 16, 20 and 24 px, at scale 1 and 1.5, dark and light" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    const names = .{ "icons_lucide_dark", "icons_lucide_light", "icons_lucide_dark_1.5x", "icons_lucide_light_1.5x" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        const scale: f32 = if (k < 2) 1 else 1.5;
        var f = try t.frame(@ceil(330 * scale), @ceil(84 * scale), scale);
        try lucideRows(&f);
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "an icon loaded at run time draws as a generated one: own colors kept, currentColor tinted, decoded once" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    // A file-type icon, as a theme a user installed would hold it.
    var l = try icons.fromSvg(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect width="16" height="16" rx="2" fill="#3178c6"/><path d="M4 8h8" stroke="currentColor" fill="none"/></svg>
    , .{});
    defer l.deinit();
    for (0..2) |_| {
        var f = try t.frame(40, 40, 1);
        try icon(&f, .{ .x = 0, .y = 0, .w = 16, .h = 16 }, l.icon, .{ .label = "TypeScript" });
        var colors: [2]@import("../render/color.zig").Color = undefined;
        var n: usize = 0;
        for (f.list.commands.items) |c| if (c == .path) {
            colors[n] = c.path.paint.solid;
            n += 1;
        };
        try testing.expectEqual(2, n);
        try testing.expectEqual(@import("../render/color.zig").Color.hex(0x3178c6), colors[0]);
        try testing.expectEqual(f.theme.colors.text, colors[1]);
        try f.end();
    }
    // The second frame found both shapes' outlines kept.
    try testing.expectEqual(2, t.ui.icon_paths.misses);
    try testing.expectEqual(2, t.ui.icon_paths.hits);
}

test "out of memory while drawing a vector icon is an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var f = try ui.begin(40, 40, 1);
            try icon(&f, .{ .x = 0, .y = 0, .w = 24, .h = 24 }, icons.lucide.house, .{ .label = "Home" });
            try f.end();
        }
    }.run, .{});
}
