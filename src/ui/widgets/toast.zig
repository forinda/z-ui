// SPDX-License-Identifier: MIT

//! Toasts: short messages over the window's bottom right corner,
//! stacked, the newest lowest. Each goes after its time, or on Escape
//! (the newest first), or when its action button is pressed. The app
//! keeps them in a `Toasts` and draws them once a frame, last. A toast
//! is a `status` node: a screen reader announces it without moving
//! the focus. The wait for the next one to go asks the frame loop for a
//! frame then (`Frame.redrawIn`).
//!
//! WAI-ARIA status role: https://www.w3.org/TR/wai-aria-1.2/#status

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const measure = @import("../text/measure.zig");
const common = @import("common.zig");
const animate = @import("../core/animate.zig");
const label = @import("label.zig");
const button = @import("button.zig");

/// Most toasts held at once: showing another drops the oldest.
pub const max_toasts = 4;

/// How a toast is shown.
pub const ShowOptions = struct {
    /// A button on the toast ("Undo"); `toasts` returns the toast's id
    /// when it's pressed. Empty for none.
    action: []const u8 = "",
    /// How long it stays, in ms, from the frame that first draws it.
    ms: u32 = 4000,
};

/// One toast, its text kept in its own buffers.
pub const Entry = struct {
    id: u32,
    text_buf: [160]u8 = undefined,
    text_len: u8 = 0,
    action_buf: [32]u8 = undefined,
    action_len: u8 = 0,
    ms: u32,
    /// When it goes (`Frame.time_ms`); null until first drawn.
    until: ?i64 = null,

    /// Its message.
    pub fn text(e: *const Entry) []const u8 {
        return e.text_buf[0..e.text_len];
    }

    /// Its action button's label; empty for none.
    pub fn action(e: *const Entry) []const u8 {
        return e.action_buf[0..e.action_len];
    }
};

/// The toasts an app has up, oldest first. Plain data: no allocation,
/// texts copied in (cut between characters when too long).
pub const Toasts = struct {
    entries: [max_toasts]Entry = undefined,
    len: usize = 0,
    next_id: u32 = 1,

    /// Shows `message` (and an action button) from the next `toasts`
    /// call; returns its id. The oldest goes when all are taken.
    pub fn show(t: *Toasts, message: []const u8, opts: ShowOptions) u32 {
        const id = t.next_id;
        t.next_id +%= 1;
        if (t.next_id == 0) t.next_id = 1;
        // Copied before the oldest goes: the texts may be one of ours.
        var e: Entry = .{ .id = id, .ms = opts.ms };
        const m = cut(message, e.text_buf.len);
        @memcpy(e.text_buf[0..m.len], m);
        e.text_len = @intCast(m.len);
        const a = cut(opts.action, e.action_buf.len);
        @memcpy(e.action_buf[0..a.len], a);
        e.action_len = @intCast(a.len);
        if (t.len == max_toasts) t.remove(0);
        t.entries[t.len] = e;
        t.len += 1;
        return id;
    }

    /// Takes toast `id` down now, if it's up.
    pub fn dismiss(t: *Toasts, id: u32) void {
        for (t.entries[0..t.len], 0..) |e, k| if (e.id == id) return t.remove(k);
    }

    fn remove(t: *Toasts, k: usize) void {
        std.mem.copyForwards(Entry, t.entries[k .. t.len - 1], t.entries[k + 1 .. t.len]);
        t.len -= 1;
    }
};

/// `s` cut to at most `max` bytes, between UTF-8 characters.
fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

/// How a toast fades in: libadwaita's toasts' 300 ms of ease-out-cubic
/// (`SHOW_DURATION` in adw-toast-overlay.c).
const show_curve: animate.Curve = .eased(300, .ease_out_cubic);

/// Draws `list`'s toasts over the window's bottom right corner, in a
/// popup layer; call it once a frame, after the rest of the window.
/// Takes down the ones whose time is up and, on Escape, the newest.
/// Returns the id of a toast whose action was pressed (taken down too).
pub fn toasts(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, list: *Toasts) !?u32 {
    return toastsIn(f, src, list, f.client);
}

/// `toasts` in the bottom right corner of `area` (window pixels): clear
/// of a drawer or a panel beside it.
pub fn toastsIn(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, list: *Toasts, area: Rect) !?u32 {
    const id = f.id(src, 0);
    // Time up: gone; the soonest left asks for its frame.
    var k: usize = 0;
    while (k < list.len) {
        const e = &list.entries[k];
        const until = e.until orelse f.time_ms +| e.ms;
        e.until = until;
        if (until <= f.time_ms) {
            list.remove(k);
            continue;
        }
        const left: u32 = @intCast(@min(until - f.time_ms, std.math.maxInt(u32)));
        f.redrawIn(left);
        k += 1;
    }
    if (list.len > 0 and !f.escape_taken) for (f.events) |e| if (e == .key and e.key.pressed and e.key.sym == .escape) {
        list.remove(list.len - 1);
        f.escape_taken = true;
        break;
    };
    if (list.len == 0) return null;

    const s = f.scale;
    const pad = @round(f.theme.spacing.lg * s);
    const gap = @round(f.theme.spacing.sm * s);
    const size = f.theme.text_sizes.body * s;
    const ctl_h = common.controlHeight(f);
    const h = ctl_h + 2 * gap;
    const margin = @round(f.theme.spacing.xl * s);
    const most_w = @min(@round(360 * s), @max(0, area.w - 2 * margin));
    const c = f.theme.colors;
    const radius = f.theme.radii.lg * s;

    var acted: ?u32 = null;
    try f.pushId(id);
    try f.pushLayer(.popup);
    // Top to bottom, oldest first: the order they're read in.
    const bottom = area.y + area.h - margin;
    for (list.entries[0..list.len], 0..) |e, n| {
        const below: f32 = @floatFromInt(list.len - 1 - n);
        const text_w = @ceil(measure.width(f.faces, e.text(), size));
        // The button takes at most half the toast (its label cut short),
        // the message the rest.
        const act_full = if (e.action_len > 0) @ceil(measure.width(f.faces, e.action(), size)) + 2 * pad else 0;
        const act_w = @min(act_full, @max(0, (most_w - gap) / 2 - gap));
        const w = @min(most_w, text_w + 2 * pad + (if (act_w > 0) act_w + gap else 0));
        const box: Rect = .{ .x = area.x + area.w - margin - w, .y = bottom - h - below * (h + gap), .w = w, .h = h };
        // Nothing beneath takes a press on it, from its first frame.
        const toast_id = f.id(@src(), e.id);
        _ = try f.interact(toast_id, box, .{ .block = true });
        // Each fades in as it comes, shadow and all.
        const blur = 12 * s;
        const shown = f.animateFrom(.of(toast_id, @src(), 0), 0, 1, show_curve) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StateTypeMismatch => unreachable, // a key of its own
        };
        const fading = try common.beginFade(f, common.grow(box, 1.5 * blur + 1), shown);
        try f.draw(.{ .shadow = .{ .bounds = box, .color = .hexa(0x00000060), .blur = blur, .radius = .all(radius) } });
        try f.draw(.{ .rect = .{ .bounds = box, .color = c.surface, .radius = .all(radius) } });
        try f.draw(.{ .border = .{ .bounds = box, .color = c.border, .width = @max(1, @round(s)), .radius = .all(radius) } });
        try f.describe(.{ .role = .status, .label = e.text(), .bounds = box });
        const text_box: Rect = .{ .x = box.x + pad, .y = box.y, .w = @max(0, box.w - 2 * pad - (if (act_w > 0) act_w + gap else 0)), .h = box.h };
        try label.draw(f, text_box, e.text(), .{});
        if (act_w > 0) {
            const b: Rect = .{ .x = box.x + box.w - gap - act_w, .y = box.y + gap, .w = act_w, .h = ctl_h };
            if (try button.button(f, @src(), b, e.action(), .{ .key = e.id })) acted = e.id;
        }
        try fading.end();
    }
    try f.popLayer();
    f.popId();
    if (acted) |a| list.dismiss(a);
    return acted;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

fn tray(t: *t_ui.TestUi, list: *Toasts, now: i64) !struct { Ui.Frame, ?u32 } {
    t.ui.clock_ms = now;
    var f = try t.frame(400, 300, 1);
    const r = try toasts(&f, @src(), list);
    try f.end();
    return .{ f, r };
}

fn statuses(f: *const Ui.Frame, out: []Rect) usize {
    var n: usize = 0;
    for (f.semantics.nodes.items) |node| if (node.role == .status) {
        out[n] = node.bounds;
        n += 1;
    };
    return n;
}

fn statusLabel(f: *const Ui.Frame, k: usize) []const u8 {
    var n: usize = 0;
    for (f.semantics.nodes.items) |node| if (node.role == .status) {
        if (n == k) return node.label;
        n += 1;
    };
    return "";
}

test "toasts show in the bottom right corner, the newest lowest; each goes after its time, which asks for a frame" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var list: Toasts = .{};
    _ = list.show("Saved", .{ .ms = 1000 });
    var f, _ = try tray(&t, &list, 0);
    _ = list.show("Copied 3 lines", .{ .ms = 3000 });
    f, _ = try tray(&t, &list, 100);
    var r: [4]Rect = undefined;
    try testing.expectEqual(2, statuses(&f, &r));
    try testing.expectEqualStrings("Saved", statusLabel(&f, 0));
    try testing.expect(r[0].y < r[1].y); // newest lowest
    try testing.expect(r[1].y + r[1].h <= 300 and r[1].y + r[1].h > 250);
    try testing.expect(r[1].x + r[1].w <= 400 and r[1].x + r[1].w > 350);
    try testing.expectEqual(900, f.redraw_in.?); // "Saved" goes at 1000
    f, _ = try tray(&t, &list, 1000);
    try testing.expectEqual(1, statuses(&f, &r));
    try testing.expectEqualStrings("Copied 3 lines", statusLabel(&f, 0));
    try testing.expectEqual(2100, f.redraw_in.?);
    f, _ = try tray(&t, &list, 3100);
    try testing.expectEqual(0, statuses(&f, &r));
    try testing.expectEqual(null, f.redraw_in);
    try testing.expectEqual(0, list.len);
}

test "#840 review: toastsIn puts them in an area's corner, clear of what's beside it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var list: Toasts = .{};
    _ = list.show("Saved", .{});
    var f = try t.frame(400, 300, 1);
    _ = try toastsIn(&f, @src(), &list, .{ .x = 0, .y = 0, .w = 250, .h = 300 });
    try f.end();
    var boxes: [4]Rect = undefined;
    try testing.expectEqual(1, statuses(&f, &boxes));
    try testing.expect(boxes[0].x + boxes[0].w <= 250);
}

test "#413: each toast fades in on its own when it comes, over libadwaita's 300 ms, then they idle" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var list: Toasts = .{};
    _ = list.show("Saved", .{ .ms = 5000 });
    var f, _ = try tray(&t, &list, 0);
    try testing.expectEqual(0, t_ui.first(&f, .push_group).?.opacity);
    try testing.expect(f.redraw);
    f, _ = try tray(&t, &list, 150);
    const half = animate.Bezier.ease_out_cubic.at(0.5);
    try testing.expectEqual(@as(u8, @intFromFloat(@round(255 * half))), t_ui.first(&f, .push_group).?.opacity);
    f, _ = try tray(&t, &list, 300);
    try testing.expectEqual(null, t_ui.first(&f, .push_group));
    try testing.expect(!f.redraw);
    _ = list.show("Copied", .{ .ms = 5000 });
    f, _ = try tray(&t, &list, 400);
    // The first stays as it is; only the new one is faded.
    var groups: usize = 0;
    for (f.list.commands.items) |c| if (c == .push_group) {
        groups += 1;
        try testing.expectEqual(0, c.push_group.opacity);
    };
    try testing.expectEqual(1, groups);
}

test "Escape dismisses the newest" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var list: Toasts = .{};
    _ = list.show("One", .{});
    _ = list.show("Two", .{});
    _ = try tray(&t, &list, 0);
    t_ui.key(&t.ui, .escape);
    const f, _ = try tray(&t, &list, 10);
    var r: [4]Rect = undefined;
    try testing.expectEqual(1, statuses(&f, &r));
    try testing.expectEqualStrings("One", statusLabel(&f, 0));
    try testing.expect(f.escape_taken);
}

test "the action button gives the toast's id and dismisses it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var list: Toasts = .{};
    const id = list.show("File deleted", .{ .action = "Undo" });
    var f, var r = try tray(&t, &list, 0);
    try testing.expectEqual(null, r);
    var undo: ?Rect = null;
    for (f.semantics.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Undo")) {
        undo = n.bounds;
    };
    t_ui.click(&t.ui, undo.?.x + 2, undo.?.y + 2);
    f, r = try tray(&t, &list, 10);
    try testing.expectEqual(id, r.?);
    try testing.expectEqual(0, list.len);
}

test "more toasts than it holds drop the oldest; long text is cut between characters" {
    var list: Toasts = .{};
    for (0..max_toasts + 2) |k| _ = list.show(if (k == 0) "first" else "later", .{});
    try testing.expectEqual(max_toasts, list.len);
    for (list.entries[0..list.len]) |*e| try testing.expectEqualStrings("later", e.text());
    const long = comptime blk: {
        var b: [400]u8 = undefined;
        for (0..200) |k| b[2 * k ..][0..2].* = "é".*;
        break :blk b;
    };
    _ = list.show(&long, .{});
    const kept = list.entries[list.len - 1].text();
    try testing.expect(kept.len < long.len and kept.len > 0);
    try testing.expect(std.unicode.utf8ValidateSlice(kept));
}

test "showing an entry's own text when full adds that text, not the next one's" {
    var list: Toasts = .{};
    for ([_][]const u8{ "A", "B", "C", "D" }) |m| _ = list.show(m, .{});
    _ = list.show(list.entries[0].text(), .{ .action = list.entries[0].text() });
    try testing.expectEqualStrings("A", list.entries[3].text());
    try testing.expectEqualStrings("A", list.entries[3].action());
}

test "a long action label stays within the toast, leaving room for the message" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var list: Toasts = .{};
    _ = list.show("Saved the document to a folder far away from here", .{ .action = "WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW" });
    const f, _ = try tray(&t, &list, 0);
    var boxes: [1]Rect = undefined;
    _ = statuses(&f, &boxes);
    const box = boxes[0];
    try testing.expect(box.x >= 0 and box.x + box.w <= 400);
    for (f.semantics.nodes.items) |n| if (n.role == .button) {
        try testing.expect(n.bounds.x >= box.x and n.bounds.x + n.bounds.w <= box.x + box.w);
        try testing.expect(n.bounds.x - box.x >= box.w / 3); // the message keeps a share
    };
}
