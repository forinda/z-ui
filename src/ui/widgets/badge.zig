// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Badge: a small pill with a count or a word, or a dot, set on another
//! widget (unread mail on a tab, updates on a button).
//!
//!     _ = try zui.widgets.button(f, @src(), r, "Inbox", .{});
//!     _ = try zui.widgets.badge(f, r, .{ .count = unread }, .{ .label = "unread" });
//!
//! The pill sits at the right end of the rect given, centered in its
//! height, in the accent with its text in `on_accent`; over the accent
//! (a primary button, a chosen segment) `Options.on_accent` draws it the
//! other way round. A count past `Options.max` shows as "99+".
//!
//! Screen readers hear a badge with the widget it is on: built straight
//! after it, its text joins that widget's node's description ("Inbox",
//! then "3 unread"), as ARIA's guidance for counts on controls says
//! (the count in the control's accessible description). Built alone
//! (`Options.attach` off), it is a `label` node of its own.
//!
//! Spec: https://www.w3.org/TR/WCAG22/#non-text-contrast (the dot is the
//! only sign: held to 3:1 by `Theme.pairs`),
//! https://www.w3.org/WAI/ARIA/apg/practices/providing-accessible-names-and-descriptions/
// ponytail: the badge attaches to the node described just before it;
// tabs, segments and list rows don't take badges of their own yet
// (only their group's node is last). A badge per tab or segment would
// come as an option of those widgets. A tooltip built after the badge
// replaces the description it added (`Frame.describeBy` sets, not
// joins): build the badge last.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const measure = @import("../text/measure.zig");
const label = @import("label.zig");

/// What a badge shows.
pub const Badge = union(enum) {
    /// A number, cut to "99+" past `Options.max`.
    count: u32,
    /// A short word ("New", "Beta").
    text: []const u8,
    /// A dot: something is there, no number. Silent unless
    /// `Options.label` says what it means.
    dot,
};

/// How a badge is built.
pub const Options = struct {
    /// Counts above this show as it and a plus ("99+").
    max: u32 = 99,
    /// Drawn over the accent: the pill in `on_accent`, its text in the
    /// accent.
    on_accent: bool = false,
    /// Read with the widget described just before it (its node's
    /// description); off, a `label` node of its own.
    attach: bool = true,
    /// What it means, read after the count ("unread": "3 unread"), or
    /// alone for a dot ("New").
    label: []const u8 = "",
};

/// Draws badge `what` at the right end of `rect` (pixels), centered in
/// its height, and describes it (see the file's doc). Returns where the
/// pill went.
pub fn badge(f: *Ui.Frame, rect: Rect, what: Badge, opts: Options) error{OutOfMemory}!Rect {
    const text: []const u8 = switch (what) {
        .count => |n| if (n > opts.max)
            try std.fmt.allocPrint(f.arena, "{d}+", .{opts.max})
        else
            try std.fmt.allocPrint(f.arena, "{d}", .{n}),
        .text => |s| s,
        .dot => "",
    };
    const c = f.theme.colors;
    const size = f.theme.text.small * f.scale;
    const pill: Rect = if (what == .dot) blk: {
        const d = @round(f.theme.spacing.md * f.scale);
        break :blk .{ .x = rect.x + rect.w - d, .y = @round(rect.y + (rect.h - d) / 2), .w = d, .h = d };
    } else blk: {
        const h = if (f.faces.len > 0) @ceil(measure.lineMetricsFor(f.faces, text, size).height) else @ceil(size * 1.25);
        const tw = if (f.faces.len > 0) measure.width(f.faces, text, size) else 0;
        const w = @max(h, @ceil(tw + 2 * f.theme.spacing.sm * f.scale));
        break :blk .{ .x = rect.x + rect.w - w, .y = @round(rect.y + (rect.h - h) / 2), .w = w, .h = h };
    };
    try f.add(.{ .rect = .{ .rect = pill, .color = if (opts.on_accent) c.on_accent else c.accent, .radius = .all(pill.h / 2) } });
    if (text.len > 0) try label.draw(f, pill, text, .{ .size = f.theme.text.small, .@"align" = .center, .color = if (opts.on_accent) c.accent else c.on_accent });
    // What is read: the text, then what it means.
    const spoken = if (text.len == 0) opts.label else if (opts.label.len == 0) text else try std.fmt.allocPrint(f.arena, "{s} {s}", .{ text, opts.label });
    if (!opts.attach) {
        try f.describe(.{ .role = .label, .label = spoken, .bounds = pill });
    } else if (spoken.len > 0 and f.semantics.nodes.items.len > 0) {
        const n = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
        n.description = if (n.description.len == 0) try f.arena.dupe(u8, spoken) else try std.fmt.allocPrint(f.arena, "{s}, {s}", .{ n.description, spoken });
    }
    return pill;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const at: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 30 };

fn inbox(f: *Ui.Frame) !void {
    _ = try @import("button.zig").button(f, @src(), at, "Inbox", .{});
}

test "#426: a count badge is an accent pill at the rect's right end, its number in on_accent" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    const pill = try badge(&f, at, .{ .count = 3 }, .{});
    try testing.expectEqual(at.x + at.w, pill.x + pill.w);
    try testing.expectApproxEqAbs(at.y + at.h / 2, pill.y + pill.h / 2, 0.5);
    try testing.expect(pill.w >= pill.h and pill.h > 0); // at least round
    const bg = t_ui.first(&f, .rect).?;
    try testing.expectEqual(pill, bg.rect);
    try testing.expectEqual(f.theme.colors.accent, bg.color);
    try testing.expectEqual(pill.h / 2, bg.radius.top_left);
    const g = t_ui.first(&f, .glyph).?;
    try testing.expectEqual(f.theme.colors.on_accent, g.color);
    try testing.expectEqual(t.sans.glyphIndex('3'), g.glyph);
    try testing.expect(g.x > pill.x and g.x < pill.x + pill.w);
}

test "#426: over the accent the badge is drawn the other way round" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try badge(&f, at, .{ .text = "New" }, .{ .on_accent = true });
    try testing.expectEqual(f.theme.colors.on_accent, t_ui.first(&f, .rect).?.color);
    try testing.expectEqual(f.theme.colors.accent, t_ui.first(&f, .glyph).?.color);
}

test "#426: a badge is read with the widget it is on, after its description" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    try inbox(&f);
    _ = try badge(&f, at, .{ .count = 3 }, .{ .label = "unread" });
    var n = f.semantics.nodes.items;
    try testing.expectEqual(1, n.len); // no node of its own
    try testing.expectEqualStrings("Inbox", n[0].label);
    try testing.expectEqualStrings("3 unread", n[0].description);
    // A description already there (a tooltip's) comes first.
    f = try t.frame(200, 100, 1);
    try inbox(&f);
    n = f.semantics.nodes.items;
    n[0].description = "Mail from today";
    _ = try badge(&f, at, .{ .count = 250 }, .{});
    try testing.expectEqualStrings("Mail from today, 99+", f.semantics.nodes.items[0].description);
}

test "#426: a badge on its own is a label; a dot says nothing unless labelled" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try badge(&f, at, .{ .count = 100 }, .{ .attach = false, .max = 999 });
    const n = f.semantics.nodes.items;
    try testing.expectEqual(1, n.len);
    try testing.expectEqual(.label, n[0].role);
    try testing.expectEqualStrings("100", n[0].label);
    // A dot: round, no text, silent with its widget.
    f = try t.frame(200, 100, 1);
    try inbox(&f);
    const dot = try badge(&f, at, .dot, .{});
    try testing.expectEqual(dot.w, dot.h);
    try testing.expect(dot.w > 0 and dot.w < at.h);
    try testing.expectEqual(5, t_ui.glyphs(&f)); // only "Inbox"'s letters
    try testing.expectEqualStrings("", f.semantics.nodes.items[0].description);
    // Labelled, it is read.
    f = try t.frame(200, 100, 1);
    try inbox(&f);
    _ = try badge(&f, at, .dot, .{ .label = "New" });
    try testing.expectEqualStrings("New", f.semantics.nodes.items[0].description);
}

test "#426: a badge with nothing before it, attached, describes nothing and draws" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try badge(&f, at, .{ .count = 1 }, .{});
    try testing.expectEqual(0, f.semantics.nodes.items.len);
    try testing.expect(t_ui.first(&f, .rect) != null);
}
