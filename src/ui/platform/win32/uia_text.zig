// SPDX-License-Identifier: MIT

//! #1080: UI Automation's text units over a node's text, the parts that build everywhere (tested on any system):
//! the text as UTF-16 (UI Automation's offsets are UTF-16 code units), each unit's boundaries (character, word,
//! line, paragraph, page and document), moving a range's endpoints by units and expanding one to its unit, finding
//! text, and a field's caret and selection from zui's byte offsets. `uia_provider.zig` hands ranges over them out as
//! `ITextRangeProvider`s.
//!
//! Lines are paragraphs: a node carries no layout, so a wrapped line isn't one (ponytail: the text area's rows if
//! screen readers read wrapped text by line). Words start after white space; characters are code points, a surrogate
//! pair one (ponytail: grapheme clusters through `text.grapheme` if a cluster must be one).
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-textpattern-and-embedded-objects-overview,
//! https://learn.microsoft.com/en-us/windows/win32/api/uiautomationcore/nn-uiautomationcore-itextrangeprovider

const std = @import("std");
const utf8 = @import("../../text/utf8.zig");

/// UI Automation's `TextUnit`.
pub const Unit = enum(i32) { character = 0, format = 1, word = 2, line = 3, paragraph = 4, page = 5, document = 6, _ };

/// `text` (UTF-8, bad bytes U+FFFD) as UTF-16 into `out`'s memory.
pub fn wide(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u16 {
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, text.len);
    var i: usize = 0;
    while (i < text.len) {
        const d = utf8.decode(text[i..]);
        i += d.len;
        try appendCode(gpa, &out, d.cp);
    }
    return out.toOwnedSlice(gpa);
}

fn appendCode(gpa: std.mem.Allocator, out: *std.ArrayList(u16), cp: u21) !void {
    if (cp >= 0x10000) {
        const v = cp - 0x10000;
        try out.append(gpa, @intCast(0xD800 + (v >> 10)));
        try out.append(gpa, @intCast(0xDC00 + (v & 0x3FF)));
    } else try out.append(gpa, @intCast(cp));
}

/// The UTF-16 offset of byte `at` of `text` (past its end: its length); a byte inside a character counts from
/// that character's start.
pub fn unitsTo(text: []const u8, at: usize) u32 {
    var i: usize = 0;
    var n: u32 = 0;
    while (i < text.len) {
        const d = utf8.decode(text[i..]);
        if (i + d.len > at) break;
        i += d.len;
        n += if (d.cp >= 0x10000) 2 else 1;
    }
    return n;
}

fn isSpace(c: u16) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x00A0 or c == 0x3000;
}

fn isLow(c: u16) bool {
    return c >= 0xDC00 and c <= 0xDFFF;
}

/// Whether `i` (0 to `t.len`) is a boundary of `unit` in `t`.
pub fn isBoundary(t: []const u16, i: usize, unit: Unit) bool {
    if (i == 0 or i >= t.len) return true;
    return switch (unit) {
        .character => !isLow(t[i]),
        .word => !isSpace(t[i]) and isSpace(t[i - 1]),
        .line, .paragraph => t[i - 1] == '\n',
        else => false,
    };
}

/// The next boundary after `i` (at most `t.len`).
pub fn next(t: []const u16, i: usize, unit: Unit) usize {
    var j = i + 1;
    while (j < t.len and !isBoundary(t, j, unit)) j += 1;
    return @min(j, t.len);
}

/// The boundary before `i` (at least 0).
pub fn prev(t: []const u16, i: usize, unit: Unit) usize {
    if (i == 0) return 0;
    var j = @min(i, t.len) - 1;
    while (j > 0 and !isBoundary(t, j, unit)) j -= 1;
    return j;
}

/// The unit holding `at`: its start (the boundary at or before it) and end (the next).
pub fn expand(t: []const u16, at: usize, unit: Unit) struct { start: usize, end: usize } {
    const p = @min(at, t.len);
    const s = if (isBoundary(t, p, unit) and p < t.len) p else prev(t, p, unit);
    // At the text's end: the last unit (an empty text: nothing).
    if (s == t.len) return .{ .start = if (t.len == 0) 0 else prev(t, t.len, unit), .end = t.len };
    return .{ .start = s, .end = next(t, s, unit) };
}

/// `at` moved `count` units (negative back), to unit boundaries; how many it moved.
pub fn moveBy(t: []const u16, at: usize, unit: Unit, count: i32) struct { at: usize, moved: i32 } {
    var p = @min(at, t.len);
    var moved: i32 = 0;
    if (count > 0) {
        while (moved < count and p < t.len) : (moved += 1) p = next(t, p, unit);
    } else if (count < 0) {
        while (moved > count and p > 0) : (moved -= 1) p = prev(t, p, unit);
    }
    return .{ .at = p, .moved = moved };
}

/// The first `needle` in `t[from..to]` (the last with `backward`), ASCII case aside with `ignore_case`.
pub fn find(t: []const u16, from: usize, to: usize, needle: []const u16, backward: bool, ignore_case: bool) ?usize {
    const lo = @min(from, t.len);
    const hi = @min(to, t.len);
    if (needle.len == 0 or hi < lo or hi - lo < needle.len) return null;
    const last = hi - needle.len;
    var k: usize = 0;
    while (k <= last - lo) : (k += 1) {
        const i = if (backward) last - k else lo + k;
        if (same(t[i..][0..needle.len], needle, ignore_case)) return i;
    }
    return null;
}

fn lower(c: u16) u16 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

fn same(a: []const u16, b: []const u16, ignore_case: bool) bool {
    for (a, b) |x, y| if (if (ignore_case) lower(x) != lower(y) else x != y) return false;
    return true;
}

const testing = std.testing;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

test "#1080: text as UTF-16 and zui's byte offsets in its units; bad bytes one unit" {
    const gpa = testing.allocator;
    const w = try wide(gpa, "a\u{e9}\u{1F600}b\xff");
    defer gpa.free(w);
    try testing.expectEqual(@as(usize, 6), w.len);
    try testing.expectEqual(@as(u16, 0xFFFD), w[5]);
    try testing.expectEqual(@as(u32, 0), unitsTo("a\u{e9}\u{1F600}b", 0));
    try testing.expectEqual(@as(u32, 2), unitsTo("a\u{e9}\u{1F600}b", 3));
    try testing.expectEqual(@as(u32, 4), unitsTo("a\u{e9}\u{1F600}b", 7));
    try testing.expectEqual(@as(u32, 2), unitsTo("a\u{e9}\u{1F600}b", 4)); // inside the emoji: its start
    try testing.expectEqual(@as(u32, 5), unitsTo("a\u{e9}\u{1F600}b", 99));
}

test "#1080: boundaries and moves by character, word and line; a surrogate pair one character" {
    const t = L("one two\nthree \u{1F600}x");
    try testing.expectEqual(@as(usize, 4), next(t, 0, .word));
    try testing.expectEqual(@as(usize, 8), next(t, 4, .word));
    try testing.expectEqual(@as(usize, 4), prev(t, 6, .word));
    try testing.expectEqual(@as(usize, 8), next(t, 2, .line));
    try testing.expectEqual(@as(usize, 16), next(t, 14, .character)); // past both halves
    const e = expand(t, 5, .word);
    try testing.expectEqual(@as(usize, 4), e.start);
    try testing.expectEqual(@as(usize, 8), e.end);
    const l = expand(t, 10, .line);
    try testing.expectEqual(@as(usize, 8), l.start);
    try testing.expectEqual(t.len, l.end);
    const d = expand(t, 3, .document);
    try testing.expectEqual(@as(usize, 0), d.start);
    try testing.expectEqual(t.len, d.end);
    const m = moveBy(t, 0, .word, 2);
    try testing.expectEqual(@as(usize, 8), m.at);
    try testing.expectEqual(@as(i32, 2), m.moved);
    const back = moveBy(t, 8, .word, -5);
    try testing.expectEqual(@as(usize, 0), back.at);
    try testing.expectEqual(@as(i32, -2), back.moved);
    const at_end = expand(t, t.len, .word);
    try testing.expectEqual(t.len, at_end.end);
    const empty = expand(&.{}, 0, .word);
    try testing.expectEqual(@as(usize, 0), empty.end);
}

test "#1080: find forward and back, case aside, within the range only" {
    const t = L("Find the find word");
    try testing.expectEqual(@as(?usize, 9), find(t, 0, t.len, L("find"), false, false));
    try testing.expectEqual(@as(?usize, 0), find(t, 0, t.len, L("find"), false, true));
    try testing.expectEqual(@as(?usize, 9), find(t, 0, t.len, L("FIND"), true, true));
    try testing.expectEqual(@as(?usize, null), find(t, 0, 8, L("word"), false, false));
    try testing.expectEqual(@as(?usize, null), find(t, 5, 2, L("e"), false, false));
    try testing.expectEqual(@as(?usize, null), find(t, 0, t.len, L(""), false, false));
}
