// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Tabs: a strip of labels, one of them chosen.
//!
//!     if (try zui.widgets.tabs(f, @src(), strip, names, &app.tab, .{})) app.show(app.tab);
//!
//! A click chooses a tab. The strip is one Tab stop: focused, Left and
//! Right choose the previous and next tab (wrapping around), Home and
//! End the first and last; the choice follows at once (WAI-ARIA's tabs
//! with automatic activation). The chosen tab is underlined in the accent.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/tabs/
// ponytail: tabs wider than the strip are clipped, not scrolled, and
// have no close buttons or drag to reorder; swala's editor tabs (M5)
// bring those.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const measure = @import("../text/measure.zig");
const label = @import("label.zig");
const common = @import("common.zig");
const Id = @import("../core/id.zig").Id;

/// How a tab strip is built.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`).
    style: Ui.Style = .{},
    /// Tells apart strips built by the same call (in a loop).
    key: u64 = 0,
    /// What the tabs choose between, for the semantic tree.
    label: []const u8 = "",
    /// The panel the chosen tab shows, by its id (`beginPanel`'s
    /// `PanelOptions.id`): the chosen tab controls it. `.none`: none
    /// described.
    panel: Id = .none,
};

/// A strip of tabs across `rect`, one per label, each as wide as its
/// label and the theme's large spacing either side. `selected` is the
/// chosen tab's index (pulled back inside the list); true when it
/// changed.
pub fn tabs(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, labels: []const []const u8, selected: *usize, opts: Options) error{OutOfMemory}!bool {
    try f.pushStyle(opts.style);
    defer f.popTheme();
    const old = selected.*;
    selected.* = @min(selected.*, labels.len -| 1);
    const id = f.id(src, opts.key);
    // The strip takes focus; the tabs on it, clicks.
    const i = try f.interact(id, rect, .{ .focus = true });
    for (f.events, 0..) |e, n| if (labels.len > 0 and e == .key and e.key.pressed and common.sentTo(f, n, id, i)) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        selected.* = switch (e.key.key) {
            .right => (selected.* + 1) % labels.len,
            .left => (selected.* + labels.len - 1) % labels.len,
            .home => 0,
            .end => labels.len - 1,
            else => continue,
        };
    };

    try f.beginNode(.{ .id = id, .role = .tab_list, .label = opts.label, .bounds = rect });
    defer f.endNode();
    try f.pushId(id);
    defer f.popId();
    const c = f.theme.colors;
    const size = f.theme.text.body * f.scale;
    const pad = f.theme.spacing.lg * f.scale;
    // Clicks first, so the tab drawn chosen is the one chosen this frame.
    const rects = try f.arena.alloc(Rect, labels.len);
    var x = rect.x;
    for (labels, rects, 0..) |text, *r, k| {
        const w = @ceil((if (f.faces.len > 0) measure.width(f.faces, text, size) else 0) + 2 * pad);
        // What shows of it: tabs past the strip's end are cut off.
        const x0 = @min(x, rect.x + rect.w);
        const x1 = @min(x + w, rect.x + rect.w);
        r.* = .{ .x = x0, .y = rect.y, .w = @max(0, x1 - x0), .h = rect.h };
        x += w;
        if (r.w <= 0) continue;
        const tab = try f.interact(f.id(src, k), r.*, .{ .click = true });
        if (tab.clicked) selected.* = k;
    }
    try f.add(.{ .push_clip = rect });
    for (labels, rects, 0..) |text, r, k| {
        const chosen = k == selected.*;
        const hovered = f.interaction(f.id(src, k)).hovered;
        try f.describe(.{ .id = f.id(src, k), .role = .tab, .label = text, .bounds = r, .selected = chosen, .controls = if (chosen) opts.panel else .none });
        if (hovered and !chosen) try f.add(.{ .rect = .{ .rect = r, .color = c.control } });
        try label.draw(f, r, text, .{ .@"align" = .center, .color = if (chosen) c.text else c.text_muted });
        if (chosen) {
            // The underline slides from the tab chosen before: its place
            // in tabs glides (`common.glide`), so a strip that moves or
            // resizes takes it along at once.
            const h = @max(2, @round(2 * f.scale));
            const u = between(rects, try common.glide(f, .of(id, @src(), 0), @floatFromInt(k)));
            try f.add(.{ .rect = .{ .rect = .{ .x = u.x, .y = r.y + r.h - h, .w = u.w, .h = h }, .color = c.accent } });
            if (i.focused) {
                const in = @round(3 * f.scale);
                try common.focusRing(f, .{ .x = r.x + in, .y = r.y + in, .w = @max(0, r.w - 2 * in), .h = @max(0, r.h - 2 * in) }, f.theme.radii.sm * f.scale);
            }
        }
    }
    try f.add(.pop_clip);
    return selected.* != old and labels.len > 0;
}

/// The rect at place `p` among `rects` (`rects[1]` at 1, half way from
/// it to `rects[2]` at 1.5), clamped to the ends.
fn between(rects: []const Rect, p: f32) Rect {
    const last: f32 = @floatFromInt(rects.len - 1);
    const at = if (p > 0) @min(p, last) else 0; // NaN is 0
    const k0: usize = @intFromFloat(@floor(at));
    const k1 = @min(k0 + 1, rects.len - 1);
    const t = at - @floor(at);
    const a = rects[k0];
    const b = rects[k1];
    return .{ .x = a.x + (b.x - a.x) * t, .y = a.y, .w = a.w + (b.w - a.w) * t, .h = a.h };
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const strip: Rect = .{ .x = 0, .y = 0, .w = 300, .h = 32 };
const names = [_][]const u8{ "main.zig", "Ui.zig", "README" };

fn files(f: *Ui.Frame, sel: *usize) !bool {
    return tabs(f, @src(), strip, &names, sel, .{ .label = "Open files" });
}

/// Where tab `k` starts: each is its text and the large spacing either side.
fn tabX(t: *t_ui.TestUi, k: usize) f32 {
    var x: f32 = 0;
    for (names[0..k]) |n| x += @ceil(measure.width(&t.faces, n, 14) + 24);
    return x;
}

test "a click on a tab selects it and says it changed" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(300, 100, 1);
    try testing.expect(!try files(&f, &sel));
    t_ui.click(&t.ui, tabX(&t, 2) + 5, 10);
    f = try t.frame(300, 100, 1);
    try testing.expect(try files(&f, &sel));
    try testing.expectEqual(2, sel);
    // The chosen one again: nothing changes.
    t_ui.click(&t.ui, tabX(&t, 2) + 5, 10);
    f = try t.frame(300, 100, 1);
    try testing.expect(!try files(&f, &sel));
}

test "focused, the arrows choose the next and previous tab, wrapping; Home and End the ends" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    t_ui.key(&t.ui, .tab);
    f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    const Key = @import("../platform/key.zig").Key;
    for ([_]struct { Key, usize }{ .{ .right, 1 }, .{ .right, 2 }, .{ .right, 0 }, .{ .left, 2 }, .{ .home, 0 }, .{ .end, 2 } }) |c| {
        t_ui.key(&t.ui, c[0]);
        f = try t.frame(300, 100, 1);
        try testing.expect(try files(&f, &sel));
        try testing.expectEqual(c[1], sel);
    }
}

test "the chosen tab is underlined in the accent, in the text color; the others muted" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 1;
    var f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    var underline: ?Rect = null;
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.accent)) {
        underline = c.rect.rect;
    };
    try testing.expectEqual(tabX(&t, 1), underline.?.x);
    try testing.expectEqual(tabX(&t, 2) - tabX(&t, 1), underline.?.w);
    try testing.expectEqual(strip.y + strip.h, underline.?.y + underline.?.h);
    var muted: usize = 0;
    var bright: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph) {
        if (std.meta.eql(c.glyph.color, f.theme.colors.text)) bright += 1;
        if (std.meta.eql(c.glyph.color, f.theme.colors.text_muted)) muted += 1;
    };
    try testing.expectEqual(6, bright); // "Ui.zig"
    try testing.expectEqual(8 + 6, muted);
}

fn underlineOf(f: *const Ui.Frame) ?Rect {
    var u: ?Rect = null;
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.accent)) {
        u = c.rect.rect;
    };
    return u;
}

test "#413: the underline slides to the new tab over GNOME's 200 ms, then the strip idles" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    t_ui.click(&t.ui, tabX(&t, 2) + 5, 10);
    f = try t.frame(300, 100, 1);
    try testing.expect(try files(&f, &sel));
    try testing.expectEqual(tabX(&t, 0), underlineOf(&f).?.x); // still where it was
    try testing.expect(f.redraw);
    t.ui.clock_ms = 100;
    f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    const half = @import("../core/animate.zig").transition.tween.ease.at(0.5);
    // Two tabs on, half way along in time: past the middle tab.
    const mid = underlineOf(&f).?;
    const p = 2 * half - 1;
    try testing.expectApproxEqAbs(tabX(&t, 1) + (tabX(&t, 2) - tabX(&t, 1)) * p, mid.x, 0.01);
    try testing.expect(f.redraw);
    t.ui.clock_ms = 200;
    f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    try testing.expectEqual(tabX(&t, 2), underlineOf(&f).?.x);
    try testing.expectEqual(tabX(&t, 3) - tabX(&t, 2), underlineOf(&f).?.w);
    try testing.expect(!f.redraw);
    // Reduced motion: it jumps.
    t.ui.reduced_motion = true;
    t_ui.click(&t.ui, tabX(&t, 0) + 5, 10);
    f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    try testing.expectEqual(tabX(&t, 0), underlineOf(&f).?.x);
    try testing.expect(!f.redraw);
}

test "tabs say what they are: a tab list of tabs, the chosen one selected" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 2;
    var f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    const n = f.semantics.nodes.items;
    try testing.expectEqual(4, n.len);
    try testing.expectEqual(.tab_list, n[0].role);
    try testing.expectEqualStrings("Open files", n[0].label);
    for (n[1..], 0..) |tab, k| {
        try testing.expectEqual(.tab, tab.role);
        try testing.expectEqual(1, tab.depth);
        try testing.expectEqualStrings(names[k], tab.label);
        try testing.expectEqual(k == 2, tab.state.selected);
        try testing.expect(!tab.state.checked);
    }
}

test "#465: the chosen tab controls the panel it shows" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 1;
    var f = try t.frame(300, 100, 1);
    const shows = f.id(@src(), 0);
    _ = try tabs(&f, @src(), strip, &names, &sel, .{ .panel = shows });
    for (f.semantics.nodes.items[1..], 0..) |tab, k| try testing.expectEqual(if (k == 1) shows else Id.none, tab.controls);
}

test "tabs wider than their strip are clipped to it; a choice past the end is pulled back; none is fine" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 7;
    var f = try t.frame(300, 100, 1);
    _ = try tabs(&f, @src(), .{ .x = 0, .y = 0, .w = 60, .h = 30 }, &names, &sel, .{});
    try testing.expectEqual(2, sel);
    try testing.expect(t_ui.first(&f, .push_clip) != null);
    f = try t.frame(300, 100, 1);
    _ = try tabs(&f, @src(), strip, &.{}, &sel, .{});
    try testing.expectEqual(0, sel);
}

test "tabs cut off by a narrow strip take no clicks past its end" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    const narrow: Rect = .{ .x = 0, .y = 0, .w = 90, .h = 30 };
    for (0..2) |frame| {
        if (frame == 1) t_ui.click(&t.ui, 150, 10); // where tab 2 would be
        var f = try t.frame(300, 100, 1);
        _ = try tabs(&f, @src(), narrow, &names, &sel, .{});
        // Nodes say only what shows.
        for (f.semantics.nodes.items[1..]) |n| try testing.expect(n.bounds.x + n.bounds.w <= narrow.w);
    }
    try testing.expectEqual(0, sel);
}
