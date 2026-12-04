// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Widgets: plain functions that draw into a frame. Each takes the frame,
//! the rectangle it goes in (pixels, from `Layout` or computed), what it
//! shows and its options, then draws, routes its input and describes
//! itself in the semantic tree. Sizes in options are logical pixels (the
//! frame's scale makes them pixels); colors and sizes left null come from
//! the theme. Text is drawn with the frame's faces (`Ui.faces`).
//!
//!     var l: zui.layout.Layout = .init(f.arena);
//!     const row = try l.node(.none, .{ .width = .grow, .height = .grow, .padding = .all(8) });
//!     const name = try l.node(row, .{ .content = try zui.widgets.labelContent(f, "Name", .{}) });
//!     _ = try zui.widgets.spacer(&l, row);
//!     l.solve(.{ .x = 0, .y = 0, .w = f.width, .h = f.height });
//!     try zui.widgets.label(f, l.rect(name), "Name", .{});
//!
//! Design: https://forinda.github.io/z-ui-website/design (a widget is a
//! plain function; bigger widgets call smaller ones).

const label_mod = @import("label.zig");
const icon_mod = @import("icon.zig");
const image_mod = @import("image.zig");
const separator_mod = @import("separator.zig");

pub const label = label_mod.label;
pub const labelContent = label_mod.content;
pub const LabelOptions = label_mod.Options;
pub const Align = label_mod.Align;

pub const icon = icon_mod.icon;
pub const IconOptions = icon_mod.Options;

pub const image = image_mod.image;
pub const ImageOptions = image_mod.Options;
pub const Pixels = image_mod.Pixels;
pub const Fit = image_mod.Fit;

pub const separator = separator_mod.separator;
pub const SeparatorOptions = separator_mod.Options;
pub const Axis = separator_mod.Axis;
pub const spacer = separator_mod.spacer;

test "golden: the basic widgets laid out together, dark and light" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    const layout = @import("../core/layout.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]@import("../core/theme.zig").Theme{ .dark, .light }, 0..) |theme, k| {
        t.ui.theme = theme;
        var f = try t.frame(240, 120, 1);
        var l: layout.Layout = .init(f.arena);
        const col = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .padding = .all(8), .gap = 4 });
        const row = try l.node(col, .{ .width = .grow, .height = .fixed(20), .gap = 4 });
        const star = try l.node(row, .{ .width = .fixed(20), .height = .grow });
        const title = try l.node(row, .{ .height = .grow, .content = try labelContent(&f, "Widgets", .{}) });
        _ = try spacer(&l, row);
        const pic = try l.node(row, .{ .width = .fixed(30), .height = .grow });
        const line = try l.node(col, .{ .width = .grow, .height = .fixed(5) });
        const body = try l.node(col, .{ .width = .grow, .height = .grow, .content = try labelContent(&f, "A label that wraps onto a second line.", .{ .wrap = true }) });
        const cut = try l.node(col, .{ .width = .fixed(120), .height = .fixed(18) });
        l.solve(.{ .x = 0, .y = 0, .w = f.width, .h = f.height });
        try icon(&f, l.rect(star), 0x2605, .{ .label = "Star", .color = f.theme.colors.accent });
        try label(&f, l.rect(title), "Widgets", .{});
        const px = [_]u32{ 0xffff0000, 0xff00ff00, 0xff0000ff, 0xffffffff };
        try image(&f, l.rect(pic), .{ .pixels = &px, .width = 2, .height = 2 }, .{ .filter = .nearest, .label = "Swatch" });
        try separator(&f, l.rect(line), .{});
        try label(&f, l.rect(body), "A label that wraps onto a second line.", .{ .wrap = true, .color = f.theme.colors.text_muted });
        try label(&f, l.rect(cut), "Cut short with an ellipsis", .{});
        const b = try t.render(&f);
        defer std.testing.allocator.free(b.pixels);
        if (k == 0) try golden.expectMatches(b, "widgets_basic_dark") else try golden.expectMatches(b, "widgets_basic_light");
    }
}
