// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Icon: one glyph, centered in a rectangle. Icons come from fonts: an
//! icon font (Material Symbols, a Nerd Font) in the frame's faces, or any
//! symbol a text font has (★, ✓, →).
//!
//!     try zui.widgets.icon(f, rect, 0xe145, .{ .label = "Add" });
//!
//! An icon with a label says what it is (role `image`); one without is
//! decoration, beside text that says it, and isn't in the semantic tree.
// ponytail: icons are glyphs only; vector icons (Lucide, any Iconify set)
// generated into Zig at build time come with #418.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Color = @import("../render/color.zig").Color;
const measure = @import("../text/measure.zig");
const text_run = @import("../text/run.zig");

/// How an icon is drawn.
pub const Options = struct {
    /// Size in logical pixels; null for the rectangle's height.
    size: ?f32 = null,
    /// Null for the theme's text color.
    color: ?Color = null,
    /// What it means, for the semantic tree; empty for decoration.
    label: []const u8 = "",
};

/// Draws code point `cp` centered in `rect` (pixels).
pub fn icon(f: *Ui.Frame, rect: Rect, cp: u21, opts: Options) error{OutOfMemory}!void {
    if (opts.label.len > 0) try f.describe(.{ .role = .image, .label = opts.label, .bounds = rect });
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
