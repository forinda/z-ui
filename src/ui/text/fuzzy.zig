// SPDX-License-Identifier: MIT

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

/// Whether `query`'s code points are a subsequence of `candidate`'s, case
/// aside (simple lowercase mapping, as `score` compares them): bytes below
/// 0x80 lowered as ASCII in place, only the rest decoded.
pub fn hasMatch(query: []const u8, candidate: []const u8) bool {
    var qi: usize = 0;
    var ci: usize = 0;
    while (qi < query.len) {
        const want = lowerAt(query, &qi);
        while (true) {
            if (ci >= candidate.len) return false;
            if (lowerAt(candidate, &ci) == want) break;
        }
    }
    return true;
}

/// The code point at `i.*` in `text`, lowered; `i.*` moved past it.
fn lowerAt(text: []const u8, i: *usize) u21 {
    const b = text[i.*];
    if (b < 0x80) {
        i.* += 1;
        return std.ascii.toLower(b);
    }
    const u = utf8.decode(text[i.*..]);
    i.* += u.len;
    return case.lower(u.cp);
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
    // Most candidates fail this for a query past a few letters: no
    // decoding, bonuses or program for them (fzy's has_match).
    if (!hasMatch(query, candidate)) return null;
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
    if (!hasMatch(query, candidate)) return null;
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

/// Rankings kept across frames, one per owner (a widget's id in a
/// window; each window's frames sweep only its own): `get`
/// ranks again only when the query or the candidates' labels changed
/// (a hash of them all, which is far cheaper than scoring), so an open
/// palette's idle frames rank nothing. `Ui.ranks`, `Frame.rank`.
// ponytail: the labels are told apart by a 64-bit hash of them all; a
// collision would keep a stale ranking until the next change. Compare
// the labels themselves if that ever matters.
pub const Ranks = struct {
    gpa: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    /// Rankings replaced, freed by their window's next `beginFrame`.
    retired: std.ArrayList(Retired) = .empty,
    /// Rankings found kept: for tests.
    hits: u64 = 0,
    /// Rankings made (none kept, or the query or a label changed): for
    /// tests.
    misses: u64 = 0,
    /// Dropped since the table was last rebuilt (`hash_map.compact`).
    removed: usize = 0,

    const Entry = struct { key: u64, indices: []usize, used: bool, window: u32 };
    const Retired = struct { window: u32, indices: []usize };

    /// An empty cache.
    pub fn init(gpa: std.mem.Allocator) Ranks {
        return .{ .gpa = gpa };
    }

    /// Frees what it keeps.
    pub fn deinit(r: *Ranks) void {
        var it = r.map.valueIterator();
        while (it.next()) |e| r.gpa.free(e.indices);
        r.map.deinit(r.gpa);
        for (r.retired.items) |old| r.gpa.free(old.indices);
        r.retired.deinit(r.gpa);
    }

    /// How many owners have a ranking kept.
    pub fn count(r: *const Ranks) usize {
        return r.map.count();
    }

    /// `rank(query, count_, ctx)` for `widget` in `window`, kept: the
    /// last one when neither the query nor any label changed. Valid until
    /// `window`'s next `beginFrame`.
    pub fn get(r: *Ranks, window: u32, widget: u64, query: []const u8, count_: usize, ctx: anytype) error{OutOfMemory}![]const usize {
        const owner = std.hash.Wyhash.hash(window, std.mem.asBytes(&widget));
        const key = keyOf(query, count_, ctx);
        const slot = r.map.getPtr(owner);
        if (slot) |e| {
            e.used = true;
            if (e.key == key) {
                r.hits += 1;
                return e.indices;
            }
        }
        try r.retired.ensureUnusedCapacity(r.gpa, 1);
        const fresh = try rank(r.gpa, query, count_, ctx);
        if (slot) |e| {
            r.retired.appendAssumeCapacity(.{ .window = e.window, .indices = e.indices });
            e.* = .{ .key = key, .indices = fresh, .used = true, .window = window };
        } else {
            errdefer r.gpa.free(fresh);
            try r.map.put(r.gpa, owner, .{ .key = key, .indices = fresh, .used = true, .window = window });
        }
        r.misses += 1;
        return fresh;
    }

    /// Starts a frame of `window`: drops that window's rankings its last
    /// frame didn't use, and those replaced in it. Other windows' stay,
    /// however long theirs wait (a window minimized).
    pub fn beginFrame(r: *Ranks, window: u32) void {
        var k: usize = 0;
        while (k < r.retired.items.len) {
            if (r.retired.items[k].window != window) {
                k += 1;
                continue;
            }
            r.gpa.free(r.retired.swapRemove(k).indices);
        }
        var it = r.map.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.window != window) continue;
            if (kv.value_ptr.used) {
                kv.value_ptr.used = false;
                continue;
            }
            r.gpa.free(kv.value_ptr.indices);
            r.map.removeByPtr(kv.key_ptr);
            r.removed += 1;
        }
        @import("../hash_map.zig").compact(&r.map, r.gpa, &r.removed);
    }

    /// Drops everything `window` keeps: it closed, so its `beginFrame`
    /// never comes again (ids aren't reused).
    pub fn dropWindow(r: *Ranks, window: u32) void {
        var k: usize = 0;
        while (k < r.retired.items.len) {
            if (r.retired.items[k].window != window) {
                k += 1;
                continue;
            }
            r.gpa.free(r.retired.swapRemove(k).indices);
        }
        var it = r.map.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.window != window) continue;
            r.gpa.free(kv.value_ptr.indices);
            r.map.removeByPtr(kv.key_ptr);
            r.removed += 1;
        }
        @import("../hash_map.zig").compact(&r.map, r.gpa, &r.removed);
    }

    /// A hash of what a ranking is made from: the query, the count and
    /// every label (left out ones told apart from empty ones).
    fn keyOf(query: []const u8, count_: usize, ctx: anytype) u64 {
        var h: std.hash.Wyhash = .init(0);
        h.update(std.mem.asBytes(&query.len));
        h.update(query);
        h.update(std.mem.asBytes(&count_));
        for (0..count_) |k| {
            const text = ctx.label(k);
            const len: u64 = if (text) |t| t.len else std.math.maxInt(u64);
            h.update(std.mem.asBytes(&len));
            if (text) |t| h.update(t);
        }
        return h.final();
    }
};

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

test "#649: hasMatch is the subsequence test score makes, any case, ASCII or not" {
    const cases = [_]struct { q: []const u8, c: []const u8, want: bool }{
        .{ .q = "sf", .c = "save_file", .want = true },
        .{ .q = "SF", .c = "save_file", .want = true },
        .{ .q = "sf", .c = "SAVE_FILE", .want = true },
        .{ .q = "fs", .c = "save_file", .want = false },
        .{ .q = "comp", .c = "src/app/component.ts", .want = true },
        .{ .q = "compz", .c = "src/app/component.ts", .want = false },
        .{ .q = "éa", .c = "ÉCOLE/Anna", .want = true }, // É lowered to é
        .{ .q = "éa", .c = "ÉCOLE/Ännchen", .want = false }, // Ä lowers to ä, not a
        .{ .q = "ÉÄ", .c = "école/ännchen", .want = true },
        .{ .q = "äé", .c = "école/ännchen", .want = false },
        .{ .q = "k", .c = "\u{212A}elvin", .want = true }, // the Kelvin sign lowers to k
        .{ .q = "\u{212A}", .c = "kelvin", .want = true },
        .{ .q = "σς", .c = "ΣΣ", .want = false }, // simple mappings only: Σ lowers to σ, never ς
        .{ .q = "a\xffb", .c = "xa\xff\xffb", .want = true },
        .{ .q = "abc", .c = "ab", .want = false },
        .{ .q = "x", .c = "", .want = false },
    };
    for (cases) |k| {
        try testing.expectEqual(k.want, hasMatch(k.q, k.c));
        // score agrees: null exactly when there's no subsequence.
        try testing.expectEqual(k.want, score(k.q, k.c) != null);
    }
}

test "#649: Ranks ranks again only when the query or the labels change, and drops what a frame didn't use" {
    const Labels = struct {
        labels: []const ?[]const u8,
        pub fn label(c: @This(), k: usize) ?[]const u8 {
            return c.labels[k];
        }
    };
    var r: Ranks = .init(testing.allocator);
    defer r.deinit();
    var labels = [_]?[]const u8{ "proof", "open_file", "of" };
    const ctx: Labels = .{ .labels = &labels };
    const a = try r.get(0, 1, "of", labels.len, ctx);
    try testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, a);
    try testing.expectEqual(1, r.misses);
    // The same query and labels: the same ranking, not made again.
    const b = try r.get(0, 1, "of", labels.len, ctx);
    try testing.expectEqual(a.ptr, b.ptr);
    try testing.expectEqual(1, r.hits);
    // Another owner ranks for itself.
    _ = try r.get(0, 2, "of", labels.len, ctx);
    try testing.expectEqual(2, r.misses);
    // A query typed, a label changed or left out: ranked again. The
    // earlier ranking stays readable until the next frame begins.
    const c = try r.get(0, 1, "o", labels.len, ctx);
    try testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, c); // "of" whole first
    try testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, a);
    labels[2] = null;
    try testing.expectEqualSlices(usize, &.{ 1, 0 }, try r.get(0, 1, "o", labels.len, ctx));
    try testing.expectEqual(4, r.misses);
    // A frame that doesn't use owner 2 drops it.
    r.beginFrame(0);
    _ = try r.get(0, 1, "o", labels.len, ctx);
    r.beginFrame(0);
    try testing.expectEqual(1, r.count());
    try testing.expectEqual(2, r.hits);
    // Out of memory: an error, nothing kept or leaked.
    var tiny: Ranks = .init(testing.failing_allocator);
    defer tiny.deinit();
    try testing.expectError(error.OutOfMemory, tiny.get(0, 1, "o", labels.len, ctx));
}

test "#650: a window's frames sweep only its own rankings, and free only its replaced ones" {
    const Labels = struct {
        labels: []const ?[]const u8,
        pub fn label(c: @This(), k: usize) ?[]const u8 {
            return c.labels[k];
        }
    };
    var r: Ranks = .init(testing.allocator);
    defer r.deinit();
    const labels = [_]?[]const u8{ "open", "save" };
    const ctx: Labels = .{ .labels = &labels };
    // The same widget in windows 0 and 1.
    _ = try r.get(0, 7, "o", labels.len, ctx);
    _ = try r.get(1, 7, "s", labels.len, ctx);
    try testing.expectEqual(2, r.count());
    // Window 0's frames alone: window 1's ranking stays.
    r.beginFrame(0);
    r.beginFrame(0);
    try testing.expectEqual(1, r.count());
    _ = try r.get(1, 7, "s", labels.len, ctx);
    try testing.expectEqual(1, r.hits);
    // Window 1 typing while window 0 builds nothing: what it replaces
    // is freed by its own next frame.
    for (0..10) |k| {
        r.beginFrame(1);
        _ = try r.get(1, 7, if (k % 2 == 0) "" else "s", labels.len, ctx);
        try testing.expect(r.retired.items.len <= 1);
    }
}
