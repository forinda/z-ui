// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Fuzzy matching: does a query's every character appear in a candidate,
//! in order (a subsequence), and how good is the best such match? What a
//! command palette or a file finder filters and sorts by: "sf" finds
//! "save_file" and "Save File" ahead of "asfx".
//!
//! Scored after fzy (https://github.com/jhawthorn/fzy, ALGORITHM.md): a
//! dynamic program over query × candidate finds the placement with the
//! best score, where matches right after the previous one, at the start
//! of a word (after a space, `_`, `-`, `/`, `.`, or a lower-to-upper case
//! change) or at the very start score high, and gaps cost a little.
//! Characters compare case-insensitively (simple case mapping, `case.zig`).
//!
//!     if (fuzzy.score("sf", "save_file")) |s| keep(s);
//!     const at = try fuzzy.positions(gpa, "sf", "save_file"); // { 0, 5 }: bytes to highlight

const std = @import("std");
const utf8 = @import("utf8.zig");
const case = @import("case.zig");

// fzy's weights.
const gap_leading: f32 = -0.005;
const gap_trailing: f32 = -0.005;
const gap_inner: f32 = -0.01;
const consecutive: f32 = 1.0;
const after_slash: f32 = 0.9;
const after_word: f32 = 0.8;
const after_capital: f32 = 0.7;
const after_dot: f32 = 0.6;
const none = -std.math.inf(f32);

/// Code points in the dynamic program; past these a candidate or query
/// is matched greedily (each query code point at its first place).
// ponytail: greedy past 512 code points (or a 64 code point query) can
// miss the best placement (scored with the same bonuses and gaps, so on
// the same scale); a banded dynamic program would find it in bounded
// memory.
const max_candidate = 512;
const max_query = 64;

/// A text decoded for matching: lowered code points, each one's byte
/// offset and the bonus for a match there.
fn Decoded(comptime max: usize) type {
    return struct {
        cps: [max]u21 = undefined,
        at: [max]usize = undefined,
        bonus: [max]f32 = undefined,
        len: usize = 0,
        /// Didn't fit: more than `max` code points.
        over: bool = false,

        fn init(d: *@This(), text: []const u8) void {
            d.len = 0;
            d.over = false;
            var prev: u21 = '/'; // the start counts as after a slash
            var i: usize = 0;
            while (i < text.len) {
                const u = utf8.decode(text[i..]);
                if (d.len == max) {
                    d.over = true;
                    return;
                }
                d.cps[d.len] = case.lower(u.cp);
                d.at[d.len] = i;
                d.bonus[d.len] = bonusAfter(prev, u.cp);
                d.len += 1;
                prev = u.cp;
                i += u.len;
            }
        }
    };
}

/// The bonus for a match at `cp`, after `prev`.
fn bonusAfter(prev: u21, cp: u21) f32 {
    return switch (prev) {
        '/' => after_slash,
        '-', '_', ' ' => after_word,
        '.' => after_dot,
        else => if (case.isSmall(prev) and case.isCapital(cp)) after_capital else 0,
    };
}

/// The code points of `text`, lowered, how many.
fn count(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) i += utf8.decode(text[i..]).len;
    return n;
}

/// How well `query` matches `candidate`: null when it doesn't (its code
/// points aren't a subsequence of the candidate's), higher is better.
/// An empty query matches everything with 0.
pub fn score(query: []const u8, candidate: []const u8) ?f32 {
    if (query.len == 0) return 0;
    var q: Decoded(max_query) = .{};
    q.init(query);
    var c: Decoded(max_candidate) = .{};
    c.init(candidate);
    if (q.over or c.over) return greedy(query, candidate, null);
    if (q.len > c.len) return null;
    // Two rows of the program: the previous query code point's, this one's.
    var d_prev: [max_candidate]f32 = undefined;
    var m_prev: [max_candidate]f32 = undefined;
    var d_row: [max_candidate]f32 = undefined;
    var m_row: [max_candidate]f32 = undefined;
    for (0..q.len) |i| {
        row(&q, &c, i, d_prev[0..c.len], m_prev[0..c.len], d_row[0..c.len], m_row[0..c.len]);
        @memcpy(d_prev[0..c.len], d_row[0..c.len]);
        @memcpy(m_prev[0..c.len], m_row[0..c.len]);
    }
    const s = m_prev[c.len - 1];
    return if (s == none) null else s;
}

/// Row `i` of the program: `d[j]` the best score with query code point
/// `i` matched at `j`, `m[j]` the best with it matched at or before `j`;
/// from row `i - 1` (`d_up`, `m_up`).
fn row(q: anytype, c: anytype, i: usize, d_up: []const f32, m_up: []const f32, d: []f32, m: []f32) void {
    const gap = if (i == q.len - 1) gap_trailing else gap_inner;
    var best: f32 = none;
    for (0..c.len) |j| {
        if (q.cps[i] == c.cps[j]) {
            var s: f32 = none;
            if (i == 0) {
                s = @as(f32, @floatFromInt(j)) * gap_leading + c.bonus[j];
            } else if (j > 0) {
                s = @max(m_up[j - 1] + c.bonus[j], d_up[j - 1] + consecutive);
            }
            d[j] = s;
            best = @max(s, best + gap);
        } else {
            d[j] = none;
            best = best + gap;
        }
        m[j] = best;
    }
}

/// The byte offsets in `candidate` where the best match places `query`'s
/// code points, one per code point, ascending; owned by `gpa`. Null when
/// it doesn't match.
pub fn positions(gpa: std.mem.Allocator, query: []const u8, candidate: []const u8) error{OutOfMemory}!?[]usize {
    if (query.len == 0) return try gpa.alloc(usize, 0);
    const q = try gpa.create(Decoded(max_query));
    defer gpa.destroy(q);
    q.init(query);
    const c = try gpa.create(Decoded(max_candidate));
    defer gpa.destroy(c);
    c.init(candidate);
    if (q.over or c.over) {
        const out = try gpa.alloc(usize, count(query));
        if (greedy(query, candidate, out) == null) {
            gpa.free(out);
            return null;
        }
        return out;
    }
    if (q.len > c.len) return null;
    // The whole program, row by row, to trace the best placement back.
    const d = try gpa.alloc(f32, q.len * c.len);
    defer gpa.free(d);
    const m = try gpa.alloc(f32, q.len * c.len);
    defer gpa.free(m);
    const n = c.len;
    for (0..q.len) |i| {
        const up = if (i == 0) 0 else (i - 1) * n;
        row(q, c, i, d[up..][0..n], m[up..][0..n], d[i * n ..][0..n], m[i * n ..][0..n]);
    }
    if (m[(q.len - 1) * n + n - 1] == none) return null;
    const out = try gpa.alloc(usize, q.len);
    // Back from the end: each code point where its match gave the best
    // score, or where the next one's run continued from.
    var required = false;
    var j: usize = n;
    var i: usize = q.len;
    while (i > 0) {
        i -= 1;
        while (j > 0) {
            j -= 1;
            const dij = d[i * n + j];
            if (dij != none and (required or dij == m[i * n + j])) {
                // The match taken continues a run: the one before must be
                // right before it.
                required = i > 0 and j > 0 and dij == d[(i - 1) * n + j - 1] + consecutive;
                out[i] = c.at[j];
                break;
            }
        }
    }
    return out;
}

/// The indices of the `count` candidates `query` matches, best first
/// (ties in their order), in `gpa`: `ctx.label(k)` is candidate `k`'s
/// text, null to leave it out (a disabled command). What a palette or a
/// combobox lists.
pub fn rank(gpa: std.mem.Allocator, query: []const u8, count_: usize, ctx: anytype) error{OutOfMemory}![]usize {
    const Scored = struct { index: usize, score: f32 };
    var scored: std.ArrayList(Scored) = .empty;
    defer scored.deinit(gpa);
    for (0..count_) |k| if (ctx.label(k)) |text| if (score(query, text)) |sc| {
        try scored.append(gpa, .{ .index = k, .score = sc });
    };
    std.sort.pdq(Scored, scored.items, {}, struct {
        fn better(_: void, a: Scored, b: Scored) bool {
            return if (a.score != b.score) a.score > b.score else a.index < b.index;
        }
    }.better);
    const out = try gpa.alloc(usize, scored.items.len);
    for (scored.items, out) |sc, *o| o.* = sc.index;
    return out;
}

/// Matches each query code point at its first place after the last; the
/// score adds the same bonuses and gaps. Fills `out` (bytes) when given.
fn greedy(query: []const u8, candidate: []const u8, out: ?[]usize) ?f32 {
    var s: f32 = 0;
    var k: usize = 0; // query code points matched
    var qi: usize = 0;
    var ci: usize = 0;
    var prev: u21 = '/';
    var last: ?usize = null; // code point index of the last match
    var n: usize = 0; // candidate code points read
    while (qi < query.len) {
        const want = utf8.decode(query[qi..]);
        while (true) {
            if (ci >= candidate.len) return null;
            const u = utf8.decode(candidate[ci..]);
            const at = ci;
            ci += u.len;
            defer {
                prev = u.cp;
                n += 1;
            }
            if (case.lower(u.cp) != case.lower(want.cp)) continue;
            s += if (last != null and last.? + 1 == n) consecutive else bonusAfter(prev, u.cp);
            if (last) |l| s += @as(f32, @floatFromInt(n - l - 1)) * gap_inner else s += @as(f32, @floatFromInt(n)) * gap_leading;
            if (out) |o| o[k] = at;
            last = n;
            break;
        }
        k += 1;
        qi += want.len;
    }
    // The gap after the last match, as the program charges it.
    while (ci < candidate.len) : (n += 1) ci += utf8.decode(candidate[ci..]).len;
    s += @as(f32, @floatFromInt(n - last.? - 1)) * gap_trailing;
    return s;
}

const testing = std.testing;

test "a match is a subsequence, any case; an empty query matches all" {
    try testing.expect(score("sf", "save_file") != null);
    try testing.expect(score("SF", "save file") != null);
    try testing.expect(score("sf", "Save File") != null);
    try testing.expectEqual(null, score("fs", "sfx"));
    try testing.expectEqual(null, score("xyz", "xy"));
    try testing.expectEqual(@as(?f32, 0), score("", "anything"));
    try testing.expectEqual(null, score("a", ""));
}

test "word starts and runs beat scattered letters; shorter wins a tie" {
    try testing.expect(score("sf", "save_file").? > score("sf", "asfx").?);
    try testing.expect(score("of", "open_file").? > score("of", "proof").?);
    try testing.expect(score("gd", "goToDefinition").? > score("gd", "agreed").?);
    try testing.expect(score("ab", "ab").? > score("ab", "abc").?);
    try testing.expect(score("find", "find_next").? > score("find", "f_i_n_d").?);
}

test "positions: the best placement, not the first, in bytes" {
    const cases = [_]struct { []const u8, []const u8, []const usize }{
        .{ "sf", "save_file", &.{ 0, 5 } },
        .{ "ab", "xa_ab", &.{ 3, 4 } },
        .{ "é", "Café", &.{3} },
        .{ "cé", "CAFÉ", &.{ 0, 3 } },
        .{ "", "abc", &.{} },
        .{ "bba", "bBBABABA. b", &.{ 1, 2, 3 } }, // the run, as score finds it
    };
    for (cases) |c| {
        const got = (try positions(testing.allocator, c[0], c[1])).?;
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(usize, c[2], got);
    }
    try testing.expectEqual(null, try positions(testing.allocator, "zz", "z"));
}

test "long candidates and queries, and bad UTF-8, still match without failing" {
    var long: [5000]u8 = undefined;
    @memset(&long, 'x');
    long[100] = 'a';
    long[4900] = 'b';
    try testing.expect(score("ab", &long) != null);
    const at = (try positions(testing.allocator, "ab", &long)).?;
    defer testing.allocator.free(at);
    try testing.expectEqualSlices(usize, &.{ 100, 4900 }, at);
    try testing.expect(score("a\xffb", "a\xffb") != null);
    // Past the program, scores stay on its scale: a longer candidate
    // with the same match scores lower.
    var save: [600]u8 = undefined;
    @memset(&save, 'x');
    @memcpy(save[0..4], "save");
    try testing.expect(score("save", &save).? < score("save", save[0..100]).?);
    // A query longer than the candidate can't match.
    try testing.expectEqual(null, score(long[0..300], long[0..200]));
}

test "#427: rank lists the matches best first, ties in their order, leaving out what labelOf skips" {
    const Labels = struct {
        labels: []const ?[]const u8,
        pub fn label(c: @This(), k: usize) ?[]const u8 {
            return c.labels[k];
        }
    };
    const ctx: Labels = .{ .labels = &.{ "proof", "open_file", null, "zzz", "of" } };
    const got = try rank(testing.allocator, "of", ctx.labels.len, ctx);
    defer testing.allocator.free(got);
    // "of" whole first, then open_file's word starts, then proof's run.
    try testing.expectEqualSlices(usize, &.{ 4, 1, 0 }, got);
    const all = try rank(testing.allocator, "", ctx.labels.len, ctx);
    defer testing.allocator.free(all);
    try testing.expectEqualSlices(usize, &.{ 0, 1, 3, 4 }, all);
    try testing.expectError(error.OutOfMemory, rank(testing.failing_allocator, "of", ctx.labels.len, ctx));
}
