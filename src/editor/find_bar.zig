// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The find bar (#243): above the text, a query field with its options
//! (case, whole word, regex) and the match count, and with Ctrl+H a
//! replacement field. Everything it does is an editor command (`find`,
//! `find_next`, `replace`, ...), run as the local user.
//!
//! Keys in its fields: Enter finds the next match, Shift+Enter the
//! previous; in the replacement field Enter replaces; Ctrl+Alt+Enter
//! replaces all; Alt+Enter selects every match and goes back to the
//! text; Escape closes the bar; F3 and Shift+F3 step from either field.

const std = @import("std");
const zui = @import("zui");
const Editor = @import("Editor.zig");
const Buffer = Editor.Buffer;
const View = @import("view.zig").View;
const Action = @import("keymap.zig").Action;

const w = zui.widgets;

pub const FindBar = struct {
    open: bool = false,
    /// The replacement field shows too.
    replace: bool = false,
    query: std.ArrayList(u8) = .empty,
    with: std.ArrayList(u8) = .empty,
    regex: bool = false,
    case_sensitive: bool = false,
    whole_word: bool = false,
    /// The query doesn't compile.
    invalid: bool = false,
    /// Focus the query field in the next frame built.
    focus_query: bool = false,
    /// Search again in the next frame built (the query was set by `show`).
    refind: bool = false,

    pub fn deinit(bar: *FindBar, gpa: std.mem.Allocator) void {
        bar.query.deinit(gpa);
        bar.with.deinit(gpa);
    }

    /// Opens the bar (with the replacement field when `replace`), its
    /// query the selected text when that is one line.
    pub fn show(bar: *FindBar, gpa: std.mem.Allocator, editor: *Editor, replace: bool) !void {
        bar.open = true;
        bar.replace = replace;
        bar.focus_query = true;
        bar.refind = true;
        const s = try editor.selectionsOf(Buffer.local);
        const from, const to = s.range(&editor.buffer, 0);
        if (to > from and to - from <= 1000) {
            const text = try editor.buffer.text.dupe(gpa, from, to);
            defer gpa.free(text);
            if (std.mem.indexOfScalar(u8, text, '\n') == null) {
                bar.query.clearRetainingCapacity();
                try bar.query.appendSlice(gpa, text);
            }
        }
    }

    /// Its height when open, at the frame's scale.
    pub fn height(bar: *const FindBar, f: *const zui.Ui.Frame) f32 {
        if (!bar.open) return 0;
        const rows: f32 = if (bar.replace) 2 else 1;
        const gap = @round(4 * f.scale);
        return rows * w.controlHeight(f) + (rows + 1) * gap;
    }

    /// Whether a key bound to `a` runs while a bar field has the keys: not
    /// those about editing text, which are the field's own.
    pub fn passes(a: Action) bool {
        return switch (a) {
            .save, .option, .open_find, .open_replace, .open_palette, .open_project_search => true,
            .copy, .cut, .paste => false,
            .command => |c| switch (c) {
                .find, .find_next, .find_previous, .select_all_matches, .replace, .replace_all => true,
                else => false,
            },
        };
    }

    /// The query field's widget id.
    /// Whether `id` is one of the bar's fields.
    pub fn owns(f: *zui.Ui.Frame, id: zui.Id) bool {
        return id == queryId(f) or id == f.id(with_src, 0);
    }

    pub fn queryId(f: *zui.Ui.Frame) zui.Id {
        return f.id(query_src, 0);
    }

    /// Whether event `k` was sent to one of the bar's widgets (not the text).
    pub fn took(f: *const zui.Ui.Frame, k: usize, text_id: zui.Id) bool {
        if (f.targets.len != f.events.len) return false;
        const t = f.targets[k];
        return t != .none and t != text_id;
    }

    /// Draws the bar over `rect` and runs what it's asked to; true when
    /// the selection moved (the view scrolls to it). `text_id`: the
    /// text's region, which Escape gives the keys back to.
    pub fn build(bar: *FindBar, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, v: *View, text_id: zui.Id) !bool {
        const s = f.scale;
        const gap = @round(4 * s);
        const ch = w.controlHeight(f);
        try f.add(.{ .rect = .{ .rect = rect, .color = f.theme.colors.surface } });
        try f.beginNode(.{ .role = .group, .label = "find", .bounds = rect });
        defer f.endNode();

        const close_w = ch;
        const toggle_w = @round(ch * 1.3);
        const count_w = @round(150 * s);
        // Everything stays inside the bar: × pinned at the right, the
        // field at least 60 px (less only in a tinier window); what
        // doesn't fit after the field is left out, the count first.
        const close_x = rect.x + rect.w - gap - close_w;
        const right = close_x - gap; // what the first row's other controls must end before
        const room = @max(0, right - (rect.x + gap));
        const field_w = @min(room, @max(@round(60 * s), room - 3 * (toggle_w + gap) - count_w));
        // Too narrow for even the field (a window a few pixels wide): the
        // surface only, no controls outside it.
        if (field_w < 1) return false;
        const row1 = rect.y + gap;
        const row2 = row1 + ch + gap;
        const query_rect: zui.DrawList.Rect = .{ .x = rect.x + gap, .y = row1, .w = field_w, .h = ch };
        const query_id = queryId(f);
        const with_id = f.id(with_src, 0);
        if (bar.focus_query) {
            f.focus(query_id);
            bar.focus_query = false;
        }

        var moved = false;
        const gpa = v.editor.gpa;
        const q = try w.textInput(f, query_src, query_rect, gpa, &bar.query, .{ .placeholder = "Find", .label = "find" });
        // Registered after the query, so Tab goes from one field to the other.
        if (bar.replace) _ = try w.textInput(f, with_src, .{ .x = rect.x + gap, .y = row2, .w = field_w, .h = ch }, gpa, &bar.with, .{ .placeholder = "Replace", .label = "replace with" });

        var x = query_rect.x + query_rect.w + gap;
        var refind = q.changed or bar.refind;
        bar.refind = false;
        inline for (.{ .{ "Aa", "case_sensitive" }, .{ "ab", "whole_word" }, .{ ".*", "regex" } }, 0..) |t, i| fits: {
            if (x + toggle_w > right) break :fits;
            const on = &@field(bar, t[1]);
            if (try w.button(f, @src(), .{ .x = x, .y = row1, .w = toggle_w, .h = ch }, t[0], .{ .key = i, .kind = if (on.*) .primary else .normal })) {
                on.* = !on.*;
                refind = true;
                f.focus(query_id);
            }
            x += toggle_w + gap;
        }
        if (refind) moved = try bar.find(v) or moved;

        // Keys sent to the fields.
        // ponytail: the fields took this frame's text before these keys
        // run, so Enter followed by more typing in the same frame replaces
        // with the text typed after it too (a frame is a few ms of input);
        // running the bar's keys between the field's events would fix it.
        for (f.events, 0..) |e, k| {
            if (e != .key or !e.key.pressed) continue;
            const key = e.key;
            const in_query = sentTo(f, k, query_id);
            const in_with = bar.replace and sentTo(f, k, with_id);
            if (!in_query and !in_with) continue;
            const m = key.mods;
            switch (key.key) {
                // Escape: the view closes the bar (it routes what follows).
                .enter => if (m.ctrl and m.alt) {
                    if (!bar.replace) continue; // no replacement shown
                    try v.runLocal(.{ .replace_all = .{ .with = bar.with.items } });
                    moved = true;
                } else if (m.alt) {
                    try v.runLocal(.{ .select_all_matches = .{} });
                    // None: the bar stays, its field keeps the keys.
                    if (v.editor.finder.matches.items.len == 0) continue;
                    bar.open = false;
                    f.focus(text_id);
                    return true;
                } else if (in_with and !m.shift) {
                    try v.runLocal(.{ .replace = .{ .with = bar.with.items } });
                    moved = true;
                } else {
                    try v.runLocal(if (m.shift) .{ .find_previous = .{} } else .{ .find_next = .{} });
                    moved = true;
                },
                else => {},
            }
        }

        // The count, after whatever ran.
        var buf: [96]u8 = undefined;
        const count = bar.status(v, &buf);
        const count_rect: zui.DrawList.Rect = .{ .x = x, .y = row1, .w = @min(count_w, right - x), .h = ch };
        if (count_rect.w >= @round(40 * s)) {
            try w.label(f, count_rect, count, .{ .color = if (bar.invalid) f.theme.colors.accent else f.theme.colors.text_muted });
            try f.describe(.{ .role = .label, .label = "matches", .value = count, .bounds = count_rect });
        }
        if (close_x >= rect.x) if (try w.button(f, @src(), .{ .x = close_x, .y = row1, .w = close_w, .h = ch }, "×", .{})) {
            bar.open = false;
            f.focus(text_id);
        };
        if (bar.replace) {
            const bx = rect.x + gap + field_w + gap;
            const bw = @round(80 * s);
            const end = rect.x + rect.w - gap;
            if (bx + bw <= end) if (try w.button(f, @src(), .{ .x = bx, .y = row2, .w = bw, .h = ch }, "Replace", .{})) {
                try v.runLocal(.{ .replace = .{ .with = bar.with.items } });
                moved = true;
            };
            if (bx + 2 * bw + gap <= end) if (try w.button(f, @src(), .{ .x = bx + bw + gap, .y = row2, .w = bw, .h = ch }, "All", .{})) {
                try v.runLocal(.{ .replace_all = .{ .with = bar.with.items } });
                moved = true;
            };
        }
        return moved;
    }

    /// Runs `find` with the query and options; an empty query finds
    /// nothing, a bad regex says so.
    fn find(bar: *FindBar, v: *View) !bool {
        bar.invalid = false;
        if (bar.query.items.len == 0) {
            v.editor.finder.clear();
            return false;
        }
        v.runLocal(.{ .find = .{ .query = bar.query.items, .regex = bar.regex, .case_sensitive = bar.case_sensitive, .whole_word = bar.whole_word } }) catch |e| switch (e) {
            error.InvalidPattern => {
                bar.invalid = true;
                v.editor.finder.clear();
                return false;
            },
            else => |x| return x,
        };
        return true;
    }

    /// "3 of 12", "3 of at least 1,204" while searching, "12 matches",
    /// "no matches", "invalid pattern".
    fn status(bar: *const FindBar, v: *View, buf: []u8) []const u8 {
        if (bar.invalid) return "invalid pattern";
        const fd = &v.editor.finder;
        if (fd.query == null) return "";
        const n = fd.matches.items.len;
        if (n == 0) return if (fd.done) "no matches" else "searching";
        const s = v.editor.selectionsOf(Buffer.local) catch return "";
        const from, const to = s.range(&v.editor.buffer, 0);
        var nb: [32]u8 = undefined;
        const total = grouped(&nb, n);
        const at_least = if (fd.done) "" else "at least ";
        if (fd.at(from, to)) |i| {
            var ib: [32]u8 = undefined;
            return std.fmt.bufPrint(buf, "{s} of {s}{s}", .{ grouped(&ib, i + 1), at_least, total }) catch "";
        }
        return std.fmt.bufPrint(buf, "{s}{s} matches", .{ at_least, total }) catch "";
    }
};

const query_src = struct {
    fn src() std.builtin.SourceLocation {
        return @src();
    }
}.src();
const with_src = struct {
    fn src() std.builtin.SourceLocation {
        return @src();
    }
}.src();

fn sentTo(f: *const zui.Ui.Frame, k: usize, id: zui.Id) bool {
    return f.targets.len == f.events.len and f.targets[k] == id;
}

/// `n` with commas between thousands: 1,204.
fn grouped(buf: []u8, n: usize) []const u8 {
    var digits: [24]u8 = undefined;
    const d = std.fmt.bufPrint(&digits, "{d}", .{n}) catch unreachable;
    var len: usize = 0;
    for (d, 0..) |c, i| {
        if (i > 0 and (d.len - i) % 3 == 0) {
            buf[len] = ',';
            len += 1;
        }
        buf[len] = c;
        len += 1;
    }
    return buf[0..len];
}

test "counts are grouped by thousands" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("7", grouped(&buf, 7));
    try std.testing.expectEqualStrings("1,204", grouped(&buf, 1204));
    try std.testing.expectEqualStrings("50,000", grouped(&buf, 50000));
    try std.testing.expectEqualStrings("1,000,000", grouped(&buf, 1_000_000));
}
