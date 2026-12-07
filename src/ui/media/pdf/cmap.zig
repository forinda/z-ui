// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! CMaps: how a composite font's strings split into codes (codespace
//! ranges), each code's CID (`cidchar`, `cidrange`), and in a ToUnicode
//! CMap each code's text (`bfchar`, `bfrange`, UTF-16BE).
//!
//! Spec: ISO 32000-1 (PDF 1.7), 9.7.5 CMaps and 9.10.3 ToUnicode CMaps;
//! Adobe TN 5014 (CMap and CIDFont files) and TN 5411 (ToUnicode).
//!
//! Untrusted input: entries are capped (`max_entries`), codes are at most
//! four bytes, and anything malformed is skipped.
//! ponytail: `usecmap` (one CMap built on another) is ignored, and a
//! string matching no codespace range takes the shortest range's length
//! rather than the spec's partial-match rules.

const std = @import("std");
const syntax = @import("syntax.zig");
const testing = std.testing;

/// Most characters one code's text may have.
pub const max_text = 8;
/// Most codespace ranges, and most mappings (cid and text together).
pub const max_entries = 1 << 16;

/// A code read from a string: its value and how many bytes it took.
pub const Code = struct { value: u32, len: u8 };

const Space = struct { len: u8, lo: [4]u8, hi: [4]u8 };

/// Codes `lo` to `hi` of `len` bytes: CIDs from `base`, or text from
/// `pool[base..][0..n]` with its last character counting up, both
/// counted from `from` (the entry's first code: a later entry may have
/// cut off its start).
const Range = struct { len: u8, lo: u32, hi: u32, base: u32, n: u8 = 0, from: u32 = 0 };

/// A parsed CMap. Owns its memory: `deinit` with the parse allocator.
pub const CMap = struct {
    spaces: std.ArrayList(Space) = .empty,
    cids: std.ArrayList(Range) = .empty,
    texts: std.ArrayList(Range) = .empty,
    pool: std.ArrayList(u21) = .empty,
    /// How long a code is when there are no codespace ranges.
    default_len: u8 = 1,

    /// Frees the CMap.
    pub fn deinit(cm: *CMap, a: std.mem.Allocator) void {
        cm.spaces.deinit(a);
        cm.cids.deinit(a);
        cm.texts.deinit(a);
        cm.pool.deinit(a);
    }

    /// The code at `i.*` in `s`, moving `i` past it; null at the end.
    pub fn next(cm: *const CMap, s: []const u8, i: *usize) ?Code {
        if (i.* >= s.len) return null;
        const rest = s[i.*..];
        var len: usize = cm.default_len;
        if (cm.spaces.items.len > 0) {
            len = 4;
            for (cm.spaces.items) |sp| len = @min(len, sp.len);
            find: for (1..5) |l| {
                if (l > rest.len) break;
                for (cm.spaces.items) |sp| {
                    if (sp.len != l) continue;
                    for (0..l) |k| if (rest[k] < sp.lo[k] or rest[k] > sp.hi[k]) break else {
                        len = l;
                        break :find;
                    };
                }
            }
        }
        len = @max(1, @min(len, rest.len));
        var v: u32 = 0;
        for (rest[0..len]) |b| v = v << 8 | b;
        i.* += len;
        return .{ .value = v, .len = @intCast(len) };
    }

    /// The CID code `code` (of `len` bytes) maps to.
    pub fn cid(cm: *const CMap, code: u32, len: u8) ?u32 {
        const r = find(cm.cids.items, code, len) orelse return null;
        return r.base +% (code - r.from);
    }

    /// The text code `code` (of `len` bytes) maps to, in `out`; empty if
    /// none.
    pub fn text(cm: *const CMap, code: u32, len: u8, out: *[max_text]u21) []const u21 {
        const r = find(cm.texts.items, code, len) orelse return out[0..0];
        const t = cm.pool.items[r.base..][0..r.n];
        @memcpy(out[0..t.len], t);
        if (t.len > 0) {
            const last = @as(u64, t[t.len - 1]) + (code - r.from);
            out[t.len - 1] = if (last <= 0x10ffff and (last < 0xd800 or last > 0xdfff)) @intCast(last) else 0xfffd;
        }
        return out[0..t.len];
    }

    fn find(ranges: []const Range, code: u32, len: u8) ?Range {
        // The last range at or before (len, code); sorted by both.
        var lo: usize = 0;
        var hi: usize = ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const r = ranges[mid];
            if (r.len < len or (r.len == len and r.lo <= code)) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const r = ranges[lo - 1];
        return if (r.len == len and code >= r.lo and code <= r.hi) r else null;
    }
};

fn lessThan(_: void, x: Range, y: Range) bool {
    return x.len < y.len or (x.len == y.len and x.lo < y.lo);
}

/// A range's codes as one key space: its length, then its code.
fn keyOf(len: u8, code: u32) u64 {
    return @as(u64, len) << 32 | code;
}

/// `rs` (in the order the CMap gave them) sorted and apart: where
/// mappings overlap, the later one wins for the codes it covers and the
/// earlier keeps the rest (Adobe TN 5014). A sweep over the ranges'
/// edges with the latest range covering each piece on top of a heap.
fn disjoint(a: std.mem.Allocator, rs: *std.ArrayList(Range)) error{OutOfMemory}!void {
    for (rs.items) |*r| r.from = r.lo;
    const order = try a.alloc(u32, rs.items.len);
    defer a.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    const By = struct {
        rs: []const Range,
        fn lo(c: @This(), x: u32, y: u32) bool {
            return lessThan({}, c.rs[x], c.rs[y]);
        }
        fn latest(_: void, x: u32, y: u32) std.math.Order {
            return std.math.order(y, x);
        }
    };
    std.sort.pdq(u32, order, By{ .rs = rs.items }, By.lo);
    // Apart already (every real CMap): sorted, done.
    var apart = true;
    for (1..@max(order.len, 1)) |k| {
        const x = rs.items[order[k - 1]];
        const y = rs.items[order[k]];
        if (keyOf(y.len, y.lo) <= keyOf(x.len, x.hi)) apart = false;
    }
    if (apart) {
        std.sort.pdq(Range, rs.items, {}, lessThan);
        return;
    }
    // Every edge: a range's first code and the one past its last.
    var edges = try a.alloc(u64, 2 * rs.items.len);
    defer a.free(edges);
    for (rs.items, 0..) |r, i| {
        edges[2 * i] = keyOf(r.len, r.lo);
        edges[2 * i + 1] = keyOf(r.len, r.hi) + 1;
    }
    std.sort.pdq(u64, edges, {}, std.sort.asc(u64));
    var heap: std.PriorityQueue(u32, void, By.latest) = .empty;
    defer heap.deinit(a);
    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(a);
    var next: usize = 0;
    for (edges[0 .. edges.len - 1], edges[1..]) |at, end| {
        if (at == end) continue;
        while (next < order.len and keyOf(rs.items[order[next]].len, rs.items[order[next]].lo) <= at) : (next += 1) try heap.push(a, order[next]);
        while (heap.peek()) |top| {
            if (keyOf(rs.items[top].len, rs.items[top].hi) >= at) break;
            _ = heap.pop();
        }
        const top = heap.peek() orelse continue;
        var piece = rs.items[top];
        piece.lo = @truncate(at);
        piece.hi = @truncate(end - 1);
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (last.len == piece.len and last.from == piece.from and last.base == piece.base and last.n == piece.n and @as(u64, last.hi) + 1 == piece.lo) {
                last.hi = piece.hi;
                continue;
            }
        }
        try out.append(a, piece);
    }
    rs.deinit(a);
    rs.* = out;
}

/// Reads a CMap's text (an embedded CMap or ToUnicode stream's data).
/// Entries it can't read are skipped.
pub fn parse(a: std.mem.Allocator, data: []const u8) error{OutOfMemory}!CMap {
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    var cm: CMap = .{};
    errdefer cm.deinit(a);
    var p: syntax.Parser = .{ .s = data, .a = scratch.allocator() };
    var entries: usize = 0;
    while (true) {
        const t = (try tok(&p)) orelse break;
        if (t != .keyword) continue;
        const kw = t.keyword;
        const Section = enum { codespace, bfchar, bfrange, cidchar, cidrange };
        const section: Section = if (std.mem.eql(u8, kw, "begincodespacerange")) .codespace else if (std.mem.eql(u8, kw, "beginbfchar")) .bfchar else if (std.mem.eql(u8, kw, "beginbfrange")) .bfrange else if (std.mem.eql(u8, kw, "begincidchar")) .cidchar else if (std.mem.eql(u8, kw, "begincidrange")) .cidrange else continue;
        // Entries up to the section's end keyword (or any keyword).
        while (entries < max_entries) {
            const first = (try tok(&p)) orelse break;
            if (first == .keyword) break;
            const lo = codeOf(first) orelse continue;
            if (section == .bfchar or section == .cidchar) {
                const dst = (try tok(&p)) orelse break;
                if (section == .cidchar) {
                    if (dst == .integer and dst.integer >= 0 and dst.integer <= std.math.maxInt(u32)) {
                        try cm.cids.append(a, .{ .len = lo.len, .lo = lo.value, .hi = lo.value, .base = @intCast(dst.integer) });
                        entries += 1;
                    }
                } else if (dst == .string) {
                    try addText(a, &cm, lo.len, lo.value, lo.value, dst.string);
                    entries += 1;
                }
                continue;
            }
            const second = (try tok(&p)) orelse break;
            if (section == .codespace) {
                const hi = second;
                if (hi != .string or first.string.len != hi.string.len) continue;
                var sp: Space = .{ .len = lo.len, .lo = @splat(0), .hi = @splat(0) };
                @memcpy(sp.lo[0..lo.len], first.string);
                @memcpy(sp.hi[0..lo.len], hi.string);
                try cm.spaces.append(a, sp);
                entries += 1;
                continue;
            }
            const hi = codeOf(second) orelse continue;
            const dst = (try tok(&p)) orelse break;
            if (hi.len != lo.len or hi.value < lo.value) continue;
            switch (section) {
                .cidrange => if (dst == .integer and dst.integer >= 0 and dst.integer <= std.math.maxInt(u32)) {
                    try cm.cids.append(a, .{ .len = lo.len, .lo = lo.value, .hi = hi.value, .base = @intCast(dst.integer) });
                    entries += 1;
                },
                .bfrange => switch (dst) {
                    .string => |s| {
                        try addText(a, &cm, lo.len, lo.value, hi.value, s);
                        entries += 1;
                    },
                    // An array: a destination per code, in order.
                    .array_open => {
                        var code = lo.value;
                        while (try tok(&p)) |e| {
                            if (e == .array_close or e == .keyword) break;
                            if (e != .string or code > hi.value or entries >= max_entries) continue;
                            try addText(a, &cm, lo.len, code, code, e.string);
                            entries += 1;
                            code = std.math.add(u32, code, 1) catch break;
                        }
                    },
                    else => {},
                },
                else => unreachable,
            }
        }
    }
    try disjoint(a, &cm.cids);
    try disjoint(a, &cm.texts);
    return cm;
}

/// The next token; skips what isn't one. Null at the end; out of memory
/// is an error, not something to skip.
fn tok(p: *syntax.Parser) error{OutOfMemory}!?syntax.Token {
    while (p.i < p.s.len) {
        return p.token() catch |e| switch (e) {
            error.End => return null,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                p.i += 1;
                continue;
            },
        };
    }
    return null;
}

fn codeOf(t: syntax.Token) ?Code {
    if (t != .string or t.string.len == 0 or t.string.len > 4) return null;
    var v: u32 = 0;
    for (t.string) |b| v = v << 8 | b;
    return .{ .value = v, .len = @intCast(t.string.len) };
}

/// Adds text for codes `lo`..`hi`: `utf16` (UTF-16BE) decoded.
fn addText(a: std.mem.Allocator, cm: *CMap, len: u8, lo: u32, hi: u32, utf16: []const u8) !void {
    const start = cm.pool.items.len;
    var n: u8 = 0;
    if (utf16.len == 1) {
        try cm.pool.append(a, utf16[0]);
        n = 1;
    } else {
        var k: usize = 0;
        while (k + 1 < utf16.len and n < max_text) : (n += 1) {
            const u: u21 = @as(u21, utf16[k]) << 8 | utf16[k + 1];
            k += 2;
            var c: u21 = u;
            if (u >= 0xd800 and u <= 0xdbff and k + 1 < utf16.len) {
                const l: u21 = @as(u21, utf16[k]) << 8 | utf16[k + 1];
                if (l >= 0xdc00 and l <= 0xdfff) {
                    c = 0x10000 + ((u - 0xd800) << 10) + (l - 0xdc00);
                    k += 2;
                } else c = 0xfffd;
            } else if (u >= 0xd800 and u <= 0xdfff) c = 0xfffd;
            try cm.pool.append(a, c);
        }
    }
    try cm.texts.append(a, .{ .len = len, .lo = lo, .hi = hi, .base = @intCast(start), .n = n });
}

fn parseText(text: []const u8) !CMap {
    return parse(testing.allocator, text);
}

test "a ToUnicode CMap: single codes, ranges, arrays, several characters, surrogates" {
    var cm = try parseText(
        \\/CIDInit /ProcSet findresource begin 12 dict begin begincmap
        \\1 begincodespacerange <00> <FF> endcodespacerange
        \\2 beginbfchar <01> <0041> <02> <00660069> endbfchar
        \\2 beginbfrange <10> <12> <0061>
        \\<20> <21> [<0058> <D83DDE00>] endbfrange
        \\endcmap CMapName currentdict /CMap defineresource pop end end
    );
    defer cm.deinit(testing.allocator);
    var buf: [max_text]u21 = undefined;
    try testing.expectEqualSlices(u21, &.{'A'}, cm.text(0x01, 1, &buf));
    try testing.expectEqualSlices(u21, &.{ 'f', 'i' }, cm.text(0x02, 1, &buf));
    try testing.expectEqualSlices(u21, &.{'b'}, cm.text(0x11, 1, &buf));
    try testing.expectEqualSlices(u21, &.{'X'}, cm.text(0x20, 1, &buf));
    try testing.expectEqualSlices(u21, &.{0x1f600}, cm.text(0x21, 1, &buf));
    try testing.expectEqualSlices(u21, &.{}, cm.text(0x13, 1, &buf));
    try testing.expectEqual(null, cm.cid(0x01, 1));
}

test "a CID CMap: ranges and single codes, two-byte codes" {
    var cm = try parseText(
        \\begincmap 1 begincodespacerange <0000> <FFFF> endcodespacerange
        \\1 begincidrange <0000> <00ff> 100 endcidrange
        \\1 begincidchar <1234> 7 endcidchar endcmap
    );
    defer cm.deinit(testing.allocator);
    try testing.expectEqual(105, cm.cid(0x0005, 2));
    try testing.expectEqual(7, cm.cid(0x1234, 2));
    try testing.expectEqual(null, cm.cid(0x1235, 2));
    try testing.expectEqual(null, cm.cid(0x05, 1)); // a one-byte code is another code
}

test "codespaces of mixed lengths split a string" {
    var cm = try parseText("2 begincodespacerange <00> <80> <8140> <9FFC> endcodespacerange");
    defer cm.deinit(testing.allocator);
    const s = "\x41\x81\x40\x7f";
    var i: usize = 0;
    var got: [3]Code = undefined;
    var n: usize = 0;
    while (cm.next(s, &i)) |c| : (n += 1) got[n] = c;
    try testing.expectEqual(3, n);
    try testing.expectEqual(Code{ .value = 0x41, .len = 1 }, got[0]);
    try testing.expectEqual(Code{ .value = 0x8140, .len = 2 }, got[1]);
    try testing.expectEqual(Code{ .value = 0x7f, .len = 1 }, got[2]);
    // A string cut short: what is there, as a shorter code.
    i = 0;
    _ = cm.next("\x81", &i);
    try testing.expectEqual(1, i);
}

test "no codespace: codes are `default_len` bytes" {
    var cm = try parseText("1 beginbfchar <0003> <0020> endbfchar");
    defer cm.deinit(testing.allocator);
    cm.default_len = 2;
    var i: usize = 0;
    try testing.expectEqual(Code{ .value = 3, .len = 2 }, cm.next("\x00\x03", &i).?);
    var buf: [max_text]u21 = undefined;
    try testing.expectEqualSlices(u21, &.{' '}, cm.text(3, 2, &buf));
}

test "garbage and mutations: a CMap or an error, never a crash" {
    const seed =
        \\1 begincodespacerange <0000> <FFFF> endcodespacerange
        \\2 beginbfrange <0010> <0020> <0041> <0030> <0031> [<0042> <0043>] endbfrange
        \\1 begincidrange <0000> <ffff> 0 endcidrange
    ;
    var work: [seed.len]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(2393);
    const r = prng.random();
    var buf: [max_text]u21 = undefined;
    for (0..4000) |k| {
        @memcpy(&work, seed);
        for (0..1 + k % 4) |_| work[r.uintLessThan(usize, work.len)] = "<>[]0f 9ebgindhrcmap"[r.uintLessThan(usize, 20)];
        var cm = parseText(work[0..r.uintLessThan(usize, work.len + 1)]) catch continue;
        defer cm.deinit(testing.allocator);
        var i: usize = 0;
        while (cm.next("\x00\x10\x00\x30\xff", &i)) |c| {
            _ = cm.text(c.value, c.len, &buf);
            _ = cm.cid(c.value, c.len);
        }
    }
}

test "ranges at the top of the code space don't overflow" {
    var buf: [max_text]u21 = undefined;
    var a = try parseText("1 beginbfrange <FFFFFFFF> <FFFFFFFF> [<0041> <0042>] endbfrange");
    defer a.deinit(testing.allocator);
    try testing.expectEqualSlices(u21, &.{'A'}, a.text(0xFFFFFFFF, 4, &buf));
    var b = try parseText("1 beginbfrange <00000000> <FFFFFFFF> <0041> endbfrange");
    defer b.deinit(testing.allocator);
    try testing.expectEqualSlices(u21, &.{'B'}, b.text(1, 4, &buf));
    _ = b.text(0xFFFFFFFF, 4, &buf); // past Unicode
}

test "review of #369: out of memory anywhere is an error, never a map cut short" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            var cm = try parse(a,
                \\1 begincodespacerange <00> <FF> endcodespacerange
                \\2 beginbfchar <01> <0041> <02> <00660069> endbfchar
                \\1 beginbfrange <20> <21> [<0058> <D83DDE00>] endbfrange
            );
            cm.deinit(a);
        }
    }.run, .{});
}

test "review of #369: a later mapping overrides only the codes it covers" {
    var cm = try parseText(
        \\1 begincodespacerange <00> <FF> endcodespacerange
        \\1 begincidrange <10> <1f> 100 endcidrange
        \\1 begincidchar <14> 7 endcidchar
        \\1 beginbfrange <40> <4f> <0061> endbfrange
        \\1 beginbfrange <44> <45> <0058> endbfrange
    );
    defer cm.deinit(testing.allocator);
    try testing.expectEqual(103, cm.cid(0x13, 1));
    try testing.expectEqual(7, cm.cid(0x14, 1));
    try testing.expectEqual(105, cm.cid(0x15, 1));
    try testing.expectEqual(115, cm.cid(0x1f, 1));
    var buf: [max_text]u21 = undefined;
    try testing.expectEqualSlices(u21, &.{'d'}, cm.text(0x43, 1, &buf));
    try testing.expectEqualSlices(u21, &.{'Y'}, cm.text(0x45, 1, &buf));
    try testing.expectEqualSlices(u21, &.{'g'}, cm.text(0x46, 1, &buf));
}
