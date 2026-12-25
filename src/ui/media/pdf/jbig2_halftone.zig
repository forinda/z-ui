// SPDX-License-Identifier: MIT

//! JBIG2's halftones: pattern dictionaries (6.7, segment type 16), a row
//! of equal patterns coded as one generic region, and halftone regions
//! (6.6, types 20, 22 and 23), a grid of gray values each drawing its
//! pattern. The grid's values come as bit planes, most significant
//! first, each a generic region (C.5) in Gray code (a plane is coded
//! XORed with the one above it); the grid's rows and columns step by
//! (HRX, HRY) from (HGX, HGY) in 1/256 pixels, so the grid may be turned.
//!
//! Spec: ITU-T T.88 (06/2015) 6.6, 6.7, 7.4.4, 7.4.5, Annex C.5.
//!
//! Untrusted input: a dictionary's row of patterns is no wider than
//! `jbig2.max_side`, nor are the grid's sides; the grid's cells (a row
//! one more) and planes are charged as work
//! before they're decoded, and each pattern drawn too; every bitmap is
//! charged before it's allocated. A pattern dictionary
//! whose data runs out is `Malformed`; a halftone region keeps what its
//! data gave.

const std = @import("std");
const jbig2 = @import("jbig2.zig");
const Mq = @import("../mq.zig").Mq;
const Bitmap = jbig2.Bitmap;
const Ctx = jbig2.Ctx;
const Error = jbig2.Error;

/// A pattern dictionary segment's data (7.4.4): its patterns.
pub fn dictionary(ctx: *Ctx, body: []const u8) Error![]const Bitmap {
    var r: jbig2.Reader = .{ .bytes = body };
    const flags = try r.int(u8);
    const mmr = flags & 1 != 0;
    const template: u2 = @intCast(flags >> 1 & 3);
    const pw = try r.int(u8);
    const ph = try r.int(u8);
    const n = @as(u64, try r.int(u32)) + 1;
    if (pw == 0 or ph == 0) return error.Malformed;
    if (n * pw > jbig2.max_side) return error.TooLarge;
    const w: u32 = @intCast(n * pw);
    try ctx.spend(@as(u64, w) * ph + if (mmr) 0 else jbig2.contexts[template]);
    // 6.7.5: the collective bitmap, A1 a pattern to the left.
    const whole = if (mmr) blk: {
        const got = try jbig2.mmrBitmapEnd(ctx, body[r.at..], w, ph);
        if (!got[2]) return error.Malformed;
        break :blk got[0];
    } else blk: {
        var b = try ctx.bitmap(w, ph);
        var mq: Mq = .init(body[r.at..]);
        const at = [4][2]i32{ .{ -@as(i32, pw), 0 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } };
        jbig2.decodeGeneric(&b, &mq, try ctx.zeroed(jbig2.contexts[template]), template, false, at, null);
        if (mq.ranOut()) return error.Malformed;
        break :blk b;
    };
    const patterns = try ctx.alloc(Bitmap, n);
    for (patterns, 0..) |*p, i| {
        p.* = try ctx.bitmap(pw, ph);
        for (0..ph) |y| for (0..pw) |x| {
            if (whole.get(@intCast(i * pw + x), @intCast(y)) == 1) p.set(x, y, 1);
        };
    }
    return patterns;
}

/// A halftone region segment's data after its region information
/// (7.4.5, 6.6.5): its bitmap.
pub fn region(ctx: *Ctx, body: []const u8, info: jbig2.Info, patterns: []const Bitmap) Error!Bitmap {
    var r: jbig2.Reader = .{ .bytes = body };
    const flags = try r.int(u8);
    const mmr = flags & 1 != 0;
    const template: u2 = @intCast(flags >> 1 & 3);
    const skipping = flags & 8 != 0 and !mmr;
    const op = flags >> 4 & 7;
    const gw = try r.int(u32);
    const gh = try r.int(u32);
    const gx: i64 = try r.int(i32);
    const gy: i64 = try r.int(i32);
    const rx: i64 = try r.int(u16);
    const ry: i64 = try r.int(u16);
    if (op > 4 or patterns.len == 0) return error.Malformed;
    // The loops below step through rows and columns: neither past
    // `max_side`.
    if (gw > jbig2.max_side or gh > jbig2.max_side) return error.TooLarge;
    const pw: i64 = patterns[0].w;
    const ph: i64 = patterns[0].h;
    const out = try ctx.bitmap(info.w, info.h);
    if (flags & 0x80 != 0) @memset(out.data, 0xff);
    const bpp = idBits(patterns.len);
    // Rows cost too: a grid 0 wide still steps through them.
    const cells = (@as(u64, gw) + 1) * gh;
    try ctx.spend(cells *| (@as(u64, bpp) + 1) +| if (mmr) 0 else jbig2.contexts[template]);

    // 6.6.5.1: cells whose pattern lands wholly outside the region.
    const grid = struct {
        fn at(x0: i64, y0: i64, dx: i64, dy: i64, m: i64, n: i64) [2]i64 {
            return .{ (x0 + m * dy + n * dx) >> 8, (y0 + m * dx - n * dy) >> 8 };
        }
    };
    var skip: ?Bitmap = null;
    if (skipping) {
        skip = try ctx.bitmap(gw, gh);
        for (0..gh) |m| for (0..gw) |n| {
            const p = grid.at(gx, gy, rx, ry, @intCast(m), @intCast(n));
            if (p[0] + pw <= 0 or p[0] >= info.w or p[1] + ph <= 0 or p[1] >= info.h) skip.?.set(n, m, 1);
        };
    }

    // C.5: the planes, the top one first, each after it XORed with the
    // one above.
    const planes = try ctx.alloc(Bitmap, bpp);
    var mq: Mq = .init(body[r.at..]);
    const cx = try ctx.zeroed(if (mmr) 0 else jbig2.contexts[template]);
    const at = [4][2]i32{ .{ if (template <= 1) 3 else 2, -1 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } };
    var off: usize = r.at;
    var j = bpp;
    while (j > 0) {
        j -= 1;
        if (mmr) {
            const got = try jbig2.mmrBitmapEnd(ctx, body[@min(off, body.len)..], gw, gh);
            planes[j] = got[0];
            off += got[1];
        } else {
            planes[j] = try ctx.bitmap(gw, gh);
            jbig2.decodeGeneric(&planes[j], &mq, cx, template, false, at, if (skip) |*s| s else null);
        }
        if (j + 1 < bpp) for (planes[j].data, planes[j + 1].data) |*a, b| {
            a.* ^= b;
        };
    }

    // 6.6.5.2: each cell's pattern at its place.
    for (0..gh) |m| for (0..gw) |n| {
        if (skip) |*s| if (s.get(@intCast(n), @intCast(m)) == 1) continue;
        var g: usize = 0;
        for (planes, 0..) |*p, k| g |= @as(usize, p.get(@intCast(n), @intCast(m))) << @intCast(k);
        const pat = &patterns[@min(g, patterns.len - 1)];
        const p = grid.at(gx, gy, rx, ry, @intCast(m), @intCast(n));
        try ctx.spend(@as(u64, pat.w) * pat.h + 1);
        jbig2.combine(out, pat.*, p[0], p[1], op);
    };
    return out;
}

/// Bits a gray value takes among `n` patterns: ceil(log2(n)).
fn idBits(n: u64) u6 {
    return if (n <= 1) 0 else @intCast(64 - @clz(n - 1));
}

const testing = std.testing;
const test_jbig2 = @import("test_jbig2.zig");

test "#911: halftones: pattern dictionaries and gray-coded planes, every template, MMR, skipped cells, a turned grid, XOR" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(9115);
    const r = prng.random();
    const pats = try a.alloc([]const []const u8, 5);
    for (pats) |*p| p.* = try test_jbig2.randomRows(a, r, 4, 3, 128);
    const gray = try a.alloc([]u32, 5);
    for (gray) |*row| {
        row.* = try a.alloc(u32, 7);
        // 5 and 6 are past the patterns: drawn as the last.
        for (row.*) |*g| g.* = r.uintLessThan(u32, 7);
    }
    const Case = struct { mmr: bool = false, template: u2 = 0, skip: bool = false, gx: i32 = 0, gy: i32 = 0, rx: u16 = 4 * 256, ry: u16 = 0, combop: u3 = 0 };
    const cases = [_]Case{
        .{},                               .{ .template = 1 },                               .{ .template = 2 },                                                   .{ .template = 3 },
        .{ .mmr = true },                  .{ .skip = true, .gx = -9 * 256, .gy = 3 * 256 }, .{ .rx = 3 * 256 + 100, .ry = 2 * 256, .gx = 6 * 256, .skip = true }, .{ .combop = 2, .rx = 3 * 256 },
        // The first column's patterns just left of the region: skipped.
        .{ .skip = true, .gx = -4 * 256 },
    };
    for (cases) |c| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(30, 22, 0);
        try s.patternDictionary(.{ .w = 4, .h = 3, .patterns = pats, .mmr = c.mmr, .template = c.template });
        const h: test_jbig2.Halftone = .{ .w = 30, .h = 22, .mmr = c.mmr, .template = c.template, .skip = c.skip, .combop = c.combop, .gw = 7, .gh = 5, .gx = c.gx, .gy = c.gy, .rx = c.rx, .ry = c.ry, .gray = gray, .patterns = pats.len, .pw = 4, .ph = 3 };
        try s.halftone(h, &.{1});
        var want: test_jbig2.Model = try .init(a, 30, 22);
        for (0..5) |m| for (0..7) |n| {
            const mi: i64 = @intCast(m);
            const ni: i64 = @intCast(n);
            const x = (@as(i64, c.gx) + mi * c.ry + ni * c.rx) >> 8;
            const y = (@as(i64, c.gy) + mi * c.rx - ni * c.ry) >> 8;
            want.xor(try test_jbig2.bitmapOf(a, pats[@min(gray[m][n], 4)]), x, y, c.combop == 2);
        };
        try testing.expectEqualSlices(u8, try want.pdf(a), try test_jbig2.decodeAll(a, "", s.out.items, 30, 22));
    }
    // One pattern: no planes at all, every cell it.
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(8, 6, 0);
    try s.patternDictionary(.{ .w = 4, .h = 3, .patterns = pats[0..1] });
    const zeros = [_][]const u32{ &.{ 0, 0 }, &.{ 0, 0 } };
    try s.halftone(.{ .w = 8, .h = 6, .gw = 2, .gh = 2, .gray = &zeros, .patterns = 1, .pw = 4, .ph = 3, .ry = 3 * 256, .rx = 4 * 256 }, &.{1});
    var want: test_jbig2.Model = try .init(a, 8, 6);
    const one = try test_jbig2.bitmapOf(a, pats[0]);
    for ([_][2]i64{ .{ 0, 0 }, .{ 4, -3 }, .{ 3, 4 }, .{ 7, 1 } }) |p| want.put(one, p[0], p[1]);
    try testing.expectEqualSlices(u8, try want.pdf(a), try test_jbig2.decodeAll(a, "", s.out.items, 8, 6));
}

test "#996 review: an MMR pattern dictionary whose data ends before its rows is Malformed; a halftone region's planes keep what came" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One 1 x 1 pattern, no data; two 4 x 3 patterns, one row coded.
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(8, 8, 0);
    try s.segment(16, "\x01\x01\x01\x00\x00\x00\x00", null);
    try testing.expectError(error.Malformed, test_jbig2.decodeAll(a, "", s.out.items, 8, 8));
    const pats = [_][]const []const u8{ &.{ "#..#", ".##.", "####" }, &.{ "....", "#..#", ".##." } };
    var t: test_jbig2.Stream = .{ .gpa = a };
    try t.page(8, 8, 0);
    try t.patternDictionary(.{ .w = 4, .h = 3, .patterns = &pats, .mmr = true, .rows_coded = 1 });
    try testing.expectError(error.Malformed, test_jbig2.decodeAll(a, "", t.out.items, 8, 8));
    // #997 review: no rows coded, the EOFB alone.
    var z: test_jbig2.Stream = .{ .gpa = a };
    try z.page(8, 8, 0);
    try z.patternDictionary(.{ .w = 4, .h = 3, .patterns = &pats, .mmr = true, .rows_coded = 0 });
    try testing.expectError(error.Malformed, test_jbig2.decodeAll(a, "", z.out.items, 8, 8));
    // A halftone's MMR plane with no data: every cell gray 0.
    var u: test_jbig2.Stream = .{ .gpa = a };
    try u.page(8, 3, 0);
    try u.patternDictionary(.{ .w = 4, .h = 3, .patterns = &pats, .mmr = true });
    // Region information 8 x 3 at (0, 0) OR, MMR, a grid of 2 x 1 from
    // (0, 0) stepping (4, 0).
    try u.segmentRefs(22, &.{1}, "\x00\x00\x00\x08\x00\x00\x00\x03\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
        "\x01\x00\x00\x00\x02\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x04\x00\x00\x00", null);
    var want: test_jbig2.Model = try .init(a, 8, 3);
    for ([_]i64{ 0, 4 }) |x| want.put(try test_jbig2.bitmapOf(a, pats[0]), x, 0);
    try testing.expectEqualSlices(u8, try want.pdf(a), try test_jbig2.decodeAll(a, "", u.out.items, 8, 3));
}

test "#911 review: a grid of no columns and many rows is refused past max_side, else decodes to nothing, its rows counted as work" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { u32, u32 }{ .{ 0, jbig2.max_side + 1 }, .{ jbig2.max_side + 1, 0 }, .{ 0, jbig2.max_side } }) |g| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(8, 8, 0);
        try s.patternDictionary(.{ .w = 1, .h = 1, .patterns = &.{&.{"#"}} });
        try s.halftone(.{ .w = 8, .h = 8, .gw = g[0], .gh = g[1], .gray = &.{}, .patterns = 1, .pw = 1, .ph = 1 }, &.{1});
        const got = test_jbig2.decodeAll(a, "", s.out.items, 8, 8);
        if (g[0] > jbig2.max_side or g[1] > jbig2.max_side) try testing.expectError(error.TooLarge, got) else try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0xff))), try got);
    }
    // Five of 2^20 rows: past 4 × 2^20 of work.
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(8, 8, 0);
    try s.patternDictionary(.{ .w = 1, .h = 1, .patterns = &.{&.{"#"}} });
    for (0..5) |_| try s.halftone(.{ .w = 8, .h = 8, .gw = 0, .gh = jbig2.max_side, .gray = &.{}, .patterns = 1, .pw = 1, .ph = 1 }, &.{1});
    try testing.expectError(error.TooLarge, test_jbig2.decodeAll(a, "", s.out.items, 8, 8));
}
