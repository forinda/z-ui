// SPDX-License-Identifier: MIT

//! Test-only: writes JBIG2 embedded streams (T.88's segments, as PDF
//! holds them), so the decoder's tests can build any case: generic
//! regions arithmetic coded (the MQ encoder is `media/test_mq.zig`) with
//! any template, adaptive pixels and typical prediction, or MMR coded
//! (`test_ccitt.zig`); refinement regions; symbol dictionaries (generic,
//! refinement and aggregate coded, arithmetic or Huffman, collective
//! bitmaps plain or MMR) and text regions over them; pattern
//! dictionaries and halftone regions; table segments; the page and end
//! segments around them, and segments referring to others.
//!
//! The coding is written from the spec apart from the decoder's: the
//! integer encoder runs A.2 backwards, Huffman codes are assigned from
//! B.3 here, the refinement contexts are numbered as Figures 12 and 13
//! read from the top, and the text placement is described by where each
//! symbol's S lands, not by the decoder's steps.
//!
//! Spec: ITU-T T.88 (06/2015) 6, 7, Annexes A, B, C and E.

const std = @import("std");
const jbig2 = @import("jbig2.zig");
const huffman = @import("jbig2_huffman.zig");
const text = @import("jbig2_text.zig");
const test_ccitt = @import("test_ccitt.zig");
const MqEncoder = @import("../test_mq.zig").MqEncoder;
const Line = huffman.Line;
const Bitmap = jbig2.Bitmap;

/// A generic region and how it's coded.
pub const Region = struct {
    /// Rows drawn as text, '#' black.
    rows: []const []const u8,
    x: u32 = 0,
    y: u32 = 0,
    /// 0 OR, 1 AND, 2 XOR, 3 XNOR, 4 REPLACE.
    op: u8 = 0,
    mmr: bool = false,
    template: u2 = 0,
    tpgdon: bool = false,
    /// Adaptive pixels A1 to A4 (template 0), A1 (the others).
    at: [4][2]i8 = .{ .{ 3, -1 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } },
    /// The segment's length written as unknown (0xFFFFFFFF), its data
    /// ending with the marker and its row count.
    unknown_length: bool = false,
    /// An intermediate region (type 36), kept for a refinement.
    intermediate: bool = false,
};

/// `rows` ('#' black) as a bitmap. Caller frees `data`.
pub fn bitmapOf(gpa: std.mem.Allocator, rows: []const []const u8) !Bitmap {
    const w: u32 = if (rows.len == 0) 0 else @intCast(rows[0].len);
    const h: u32 = @intCast(rows.len);
    const stride = (@as(usize, w) + 7) / 8;
    const data = try gpa.alloc(u8, stride * h);
    @memset(data, 0);
    var b: Bitmap = .{ .w = w, .h = h, .stride = stride, .data = data };
    for (rows, 0..) |row, y| for (row, 0..) |c, x| if (c == '#') b.set(x, y, 1);
    return b;
}

fn wide(at: anytype) [at.len][2]i32 {
    var out: [at.len][2]i32 = undefined;
    for (at, &out) |a, *o| o.* = .{ a[0], a[1] };
    return out;
}

/// Arithmetic-codes `reg`'s pixels. Caller frees the bytes.
pub fn generic(gpa: std.mem.Allocator, reg: Region) ![]u8 {
    const b = try bitmapOf(gpa, reg.rows);
    defer gpa.free(b.data);
    var e: MqEncoder = try .init(gpa);
    errdefer e.out.deinit(gpa);
    const cx = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(cx);
    @memset(cx, 0);
    try genericInto(&e, cx, &b, reg.template, reg.tpgdon, wide(reg.at), null);
    return e.finish();
}

/// Codes `b`'s pixels with `e` in contexts `cx` (generic region, 6.2);
/// pixels `skip` marks are left out.
pub fn genericInto(e: *MqEncoder, cx: []u8, b: *const Bitmap, template: u2, tpgdon: bool, at: [4][2]i32, skip: ?*const Bitmap) !void {
    const sltp = [4]u16{ 0x9b25, 0x0795, 0x00e5, 0x0195 };
    var ltp: u1 = 0;
    for (0..b.h) |y| {
        if (tpgdon) {
            const row = b.data[y * b.stride ..][0..b.stride];
            const same: u1 = @intFromBool(if (y == 0) std.mem.allEqual(u8, row, 0) else std.mem.eql(u8, row, b.data[(y - 1) * b.stride ..][0..b.stride]));
            try e.bit(&cx[sltp[template]], same ^ ltp);
            ltp = same;
            if (same == 1) continue;
        }
        for (0..b.w) |x| {
            if (skip) |s| if (s.get(@intCast(x), @intCast(y)) == 1) continue;
            try e.bit(&cx[context(b, @intCast(x), @intCast(y), template, at)], b.get(@intCast(x), @intCast(y)));
        }
    }
}

/// The context of (x, y), bit by bit as T.88's Figures 3 to 6 number
/// them: written apart from the decoder's table so the two check each
/// other.
fn context(b: *const Bitmap, x: i64, y: i64, template: u2, at: [4][2]i32) u16 {
    const Pixels = struct {
        b: *const Bitmap,
        x: i64,
        y: i64,
        fn px(p: @This(), dx: i64, dy: i64, bit: u4) u16 {
            return @as(u16, p.b.get(p.x + dx, p.y + dy)) << bit;
        }
    };
    const p: Pixels = .{ .b = b, .x = x, .y = y };
    return switch (template) {
        0 => p.px(-1, 0, 0) | p.px(-2, 0, 1) | p.px(-3, 0, 2) | p.px(-4, 0, 3) | p.px(at[0][0], at[0][1], 4) |
            p.px(2, -1, 5) | p.px(1, -1, 6) | p.px(0, -1, 7) | p.px(-1, -1, 8) | p.px(-2, -1, 9) |
            p.px(at[1][0], at[1][1], 10) | p.px(at[2][0], at[2][1], 11) |
            p.px(1, -2, 12) | p.px(0, -2, 13) | p.px(-1, -2, 14) | p.px(at[3][0], at[3][1], 15),
        1 => p.px(-1, 0, 0) | p.px(-2, 0, 1) | p.px(-3, 0, 2) | p.px(at[0][0], at[0][1], 3) |
            p.px(2, -1, 4) | p.px(1, -1, 5) | p.px(0, -1, 6) | p.px(-1, -1, 7) | p.px(-2, -1, 8) |
            p.px(2, -2, 9) | p.px(1, -2, 10) | p.px(0, -2, 11) | p.px(-1, -2, 12),
        2 => p.px(-1, 0, 0) | p.px(-2, 0, 1) | p.px(at[0][0], at[0][1], 2) |
            p.px(1, -1, 3) | p.px(0, -1, 4) | p.px(-1, -1, 5) | p.px(-2, -1, 6) |
            p.px(1, -2, 7) | p.px(0, -2, 8) | p.px(-1, -2, 9),
        3 => p.px(-1, 0, 0) | p.px(-2, 0, 1) | p.px(-3, 0, 2) | p.px(-4, 0, 3) | p.px(at[0][0], at[0][1], 4) |
            p.px(1, -1, 5) | p.px(0, -1, 6) | p.px(-1, -1, 7) | p.px(-2, -1, 8) | p.px(-3, -1, 9),
    };
}

/// A refinement pixel's context, the pixels read from the top of
/// Figures 12 and 13 (the region's, then the reference's), most
/// significant first: another numbering than the decoder's.
fn refineContext(b: *const Bitmap, r: *const Bitmap, x: i64, y: i64, dx: i64, dy: i64, template: u1, at: [2][2]i32) u16 {
    const P = struct { bool, i64, i64 };
    const t0 = [_]P{ .{ false, 0, -1 }, .{ false, 1, -1 }, .{ false, -1, 0 }, .{ false, at[0][0], at[0][1] }, .{ true, 0, -1 }, .{ true, 1, -1 }, .{ true, -1, 0 }, .{ true, 0, 0 }, .{ true, 1, 0 }, .{ true, -1, 1 }, .{ true, 0, 1 }, .{ true, 1, 1 }, .{ true, at[1][0], at[1][1] } };
    const t1 = [_]P{ .{ false, -1, -1 }, .{ false, 0, -1 }, .{ false, 1, -1 }, .{ false, -1, 0 }, .{ true, 0, -1 }, .{ true, -1, 0 }, .{ true, 0, 0 }, .{ true, 1, 0 }, .{ true, 0, 1 }, .{ true, 1, 1 } };
    const pixels: []const P = if (template == 0) &t0 else &t1;
    var cx: u16 = 0;
    for (pixels) |p| cx = cx << 1 | if (p[0]) r.get(x - dx + p[1], y - dy + p[2]) else b.get(x + p[1], y + p[2]);
    return cx;
}

/// Codes `target` as a refinement of `ref` placed at (dx, dy) (6.3).
pub fn refineInto(e: *MqEncoder, cx: []u8, target: *const Bitmap, ref: *const Bitmap, dx: i64, dy: i64, template: u1, at: [2][2]i32) !void {
    for (0..target.h) |yu| for (0..target.w) |xu| {
        const x: i64 = @intCast(xu);
        const y: i64 = @intCast(yu);
        try e.bit(&cx[refineContext(target, ref, x, y, dx, dy, template, at)], target.get(x, y));
    };
}

/// Bits most significant first.
pub const BitWriter = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    n: u64 = 0,

    pub fn put(w: *BitWriter, v: u64, bits: u6) !void {
        var i = bits;
        while (i > 0) {
            i -= 1;
            if (w.n % 8 == 0) try w.out.append(w.gpa, 0);
            if (v >> i & 1 == 1) w.out.items[w.out.items.len - 1] |= @as(u8, 0x80) >> @intCast(w.n % 8);
            w.n += 1;
        }
    }

    pub fn alignByte(w: *BitWriter) void {
        w.n = (w.n + 7) / 8 * 8;
    }

    pub fn bytes(w: *BitWriter, b: []const u8) !void {
        w.alignByte();
        try w.out.appendSlice(w.gpa, b);
        w.n += b.len * 8;
    }
};

/// Each line's code as B.3 assigns them.
fn codesOf(lines: []const Line, out: []u32) void {
    var count: [33]u32 = @splat(0);
    for (lines) |l| if (l.preflen > 0) {
        count[l.preflen] += 1;
    };
    var next: [33]u32 = @splat(0);
    var first: u32 = 0;
    for (1..33) |len| {
        first = (first + count[len - 1]) << 1;
        next[len] = first;
    }
    for (lines, out) |l, *c| if (l.preflen > 0) {
        c.* = next[l.preflen];
        next[l.preflen] += 1;
    };
}

/// `v` (null: out of band) by the table of `lines`.
pub fn huffPut(w: *BitWriter, lines: []const Line, v: ?i64) !void {
    var codes: [1100]u32 = undefined;
    codesOf(lines, codes[0..lines.len]);
    for (lines, 0..) |l, i| {
        if (l.preflen == 0) continue;
        const r: ?u64 = if (v) |x|
            (if (l.oob) null else if (l.lower) (if (x <= l.low) @intCast(l.low - x) else null) else if (x >= l.low and x - l.low < @as(i64, 1) << @intCast(l.rangelen)) @intCast(x - l.low) else null)
        else if (l.oob) 0 else null;
        if (r) |val| {
            try w.put(codes[i], @intCast(l.preflen));
            return w.put(val, @intCast(l.rangelen));
        }
    }
    return error.NoLine;
}

/// The arithmetic coder and its contexts, as a dictionary or region
/// shares them.
pub const Arith = struct {
    e: MqEncoder,
    ints: [13][512]u8 = @splat(@splat(0)),
    ids: [1 << 18]u8 = @splat(0),
    gb: [1 << 16]u8 = @splat(0),

    pub fn create(gpa: std.mem.Allocator) !*Arith {
        const a = try gpa.create(Arith);
        a.* = .{ .e = try .init(gpa) };
        return a;
    }

    /// A.2's ranges: from `[0]`, `[1]` bits.
    const ranges = [_]struct { u64, u6 }{ .{ 0, 2 }, .{ 4, 4 }, .{ 20, 6 }, .{ 84, 8 }, .{ 340, 12 }, .{ 4436, 32 } };

    /// An integer (A.2); null the out-of-band value.
    pub fn int(a: *Arith, which: text.Int, v: ?i64) !void {
        const cx = &a.ints[@backingInt(which)];
        var prev: u16 = 1;
        const mag: u64 = if (v) |x| @abs(x) else 0;
        try a.intBit(cx, &prev, if (v) |x| @intFromBool(x < 0) else 1);
        var i: usize = 5;
        while (mag < ranges[i][0]) i -= 1;
        for (0..i) |_| try a.intBit(cx, &prev, 1);
        if (i < 5) try a.intBit(cx, &prev, 0);
        var k = ranges[i][1];
        while (k > 0) {
            k -= 1;
            try a.intBit(cx, &prev, @intCast((mag - ranges[i][0]) >> k & 1));
        }
    }

    fn intBit(a: *Arith, cx: *[512]u8, prev: *u16, b: u1) !void {
        try a.e.bit(&cx[prev.*], b);
        prev.* = if (prev.* < 256) prev.* << 1 | b else ((prev.* << 1 | b) & 511) | 256;
    }

    /// A symbol ID of `len` bits (A.3).
    pub fn id(a: *Arith, len: u5, v: u64) !void {
        var prev: u32 = 1;
        var k: u6 = len;
        while (k > 0) {
            k -= 1;
            const b: u1 = @intCast(v >> k & 1);
            try a.e.bit(&a.ids[prev], b);
            prev = prev << 1 | b;
        }
    }
};

/// One symbol placed by a text region: `s` where its S lands (its left
/// edge, or its top when transposed), in strip `t` plus `curt`.
pub const Item = struct {
    id: u32,
    s: i64,
    curt: i64 = 0,
    /// Refined into `rows` as it's placed, the reference moved by
    /// (rdx, rdy) on top of half the size change.
    refine: ?struct { rows: []const []const u8, rdx: i64 = 0, rdy: i64 = 0 } = null,
};

/// A strip at T `t` (a multiple of the strip size) and its symbols.
pub const Strip = struct { t: i64, items: []const Item };

/// A text region (type 6, or 4 intermediate).
pub const Text = struct {
    w: u32,
    h: u32,
    x: u32 = 0,
    y: u32 = 0,
    op: u8 = 0,
    intermediate: bool = false,
    huff: bool = false,
    refine: bool = false,
    strips_log: u2 = 0,
    corner: u2 = 1,
    transposed: bool = false,
    combop: u2 = 0,
    default: u1 = 0,
    ds_offset: i8 = 0,
    rtemplate: u1 = 0,
    rat: [2][2]i8 = .{ .{ -1, -1 }, .{ -1, -1 } },
    /// The value the first DT is written as (STRIPT starts at minus it).
    first_dt: i64 = 0,
    strips: []const Strip,
    /// The symbols the decoder will have, in order.
    symbols: []const Bitmap,
    /// Huffman: each symbol's ID code length (B.3 codes).
    code_lengths: []const u8 = &.{},
    /// Huffman: each value's table (FS, DS, DT, RDW, RDH, RDX, RDY,
    /// RSIZE) by its flags' choice, 3 the next of `custom`.
    sel: [8]u2 = @splat(0),
    custom: [8][]const Line = @splat(&.{}),
};

/// The coder a text region or dictionary writes with.
const Enc = struct {
    gpa: std.mem.Allocator,
    huff: bool,
    a: *Arith,
    w: BitWriter,
    /// Refinement contexts.
    gr: [1 << 13]u8 = @splat(0),

    fn create(gpa: std.mem.Allocator, huff: bool) !*Enc {
        const e = try gpa.create(Enc);
        e.* = .{ .gpa = gpa, .huff = huff, .a = try .create(gpa), .w = .{ .gpa = gpa } };
        return e;
    }

    fn val(e: *Enc, which: text.Int, lines: []const Line, v: ?i64) !void {
        if (e.huff) try huffPut(&e.w, lines, v) else try e.a.int(which, v);
    }

    /// A refinement: into the arithmetic data, or (Huffman) its own
    /// data, its size first by `rsize`.
    fn refinement(e: *Enc, target: *const Bitmap, ref: *const Bitmap, dx: i64, dy: i64, template: u1, at: [2][2]i32, rsize: []const Line) !void {
        if (!e.huff) return refineInto(&e.a.e, &e.gr, target, ref, dx, dy, template, at);
        var m: MqEncoder = try .init(e.gpa);
        try refineInto(&m, &e.gr, target, ref, dx, dy, template, at);
        const coded = try m.finish();
        try huffPut(&e.w, rsize, @intCast(coded.len));
        try e.w.bytes(coded);
    }

    fn finish(e: *Enc) ![]u8 {
        if (e.huff) return e.w.out.items;
        return e.a.e.finish();
    }
};

fn std_lines(i: usize) []const Line {
    return huffman.standard[i].lines;
}

/// The tables a text region's choices name.
fn textLines(p: Text) [8][]const Line {
    var out: [8][]const Line = undefined;
    const base = [8]usize{ 5, 7, 10, 13, 13, 13, 13, 0 };
    for (&out, p.sel, p.custom, base) |*o, s, c, b| o.* = if (s == 3) c else std_lines(b + s);
    return out;
}

/// The strips of a text region (6.4.5 backwards).
fn writeText(e: *Enc, p: Text, lines: [8][]const Line, id_bits: u5, id_lines: ?[]const Line) !void {
    const strips: i64 = @as(i64, 1) << p.strips_log;
    try e.val(.dt, lines[2], p.first_dt);
    var stript = -p.first_dt * strips;
    var firsts: i64 = 0;
    for (p.strips) |st| {
        try e.val(.dt, lines[2], @divExact(st.t - stript, strips));
        stript = st.t;
        var curs: i64 = 0;
        for (st.items, 0..) |it, i| {
            if (i == 0) {
                try e.val(.fs, lines[0], it.s - firsts);
                firsts = it.s;
            } else try e.val(.ds, lines[1], it.s - curs - p.ds_offset);
            if (p.strips_log != 0) {
                if (e.huff) try e.w.put(@intCast(it.curt), p.strips_log) else try e.a.int(.it, it.curt);
            }
            if (!e.huff) try e.a.id(id_bits, it.id) else if (id_lines) |l| try huffPut(&e.w, l, it.id) else try e.w.put(it.id, id_bits);
            var placed = p.symbols[it.id];
            if (p.refine) {
                if (e.huff) try e.w.put(@intFromBool(it.refine != null), 1) else try e.a.int(.ri, @intFromBool(it.refine != null));
                if (it.refine) |rf| {
                    const target = try bitmapOf(e.gpa, rf.rows);
                    const rdw = @as(i64, target.w) - placed.w;
                    const rdh = @as(i64, target.h) - placed.h;
                    try e.val(.rdw, lines[3], rdw);
                    try e.val(.rdh, lines[4], rdh);
                    try e.val(.rdx, lines[5], rf.rdx);
                    try e.val(.rdy, lines[6], rf.rdy);
                    try e.refinement(&target, &placed, @divFloor(rdw, 2) + rf.rdx, @divFloor(rdh, 2) + rf.rdy, p.rtemplate, wide(p.rat), lines[7]);
                    placed = target;
                }
            }
            curs = it.s + @as(i64, if (p.transposed) placed.h else placed.w) - 1;
        }
        try e.val(.ds, lines[1], null);
    }
}

/// The run codes' prefix lengths a Huffman text region writes: 6 for
/// lengths 0 to 31, 3 for the runs.
const run_lengths = [35]u8{ 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 3, 3, 3 };

/// Each symbol's code length through the run codes (7.4.3.1.7).
fn writeCodeLengths(w: *BitWriter, lens: []const u8) !void {
    var run_lines: [35]Line = undefined;
    for (&run_lines, run_lengths, 0..) |*l, len, i| l.* = .{ .preflen = len, .low = @intCast(i) };
    for (run_lengths) |len| try w.put(len, 4);
    var i: usize = 0;
    while (i < lens.len) {
        var run: usize = 1;
        while (i + run < lens.len and lens[i + run] == lens[i]) run += 1;
        if (lens[i] == 0 and run >= 11) {
            const k = @min(run, 138);
            try huffPut(w, &run_lines, 34);
            try w.put(k - 11, 7);
            i += k;
        } else if (lens[i] == 0 and run >= 3) {
            const k = @min(run, 10);
            try huffPut(w, &run_lines, 33);
            try w.put(k - 3, 3);
            i += k;
        } else if (i > 0 and lens[i] != 0 and lens[i] == lens[i - 1] and run >= 3) {
            const k = @min(run, 6);
            try huffPut(w, &run_lines, 32);
            try w.put(k - 3, 2);
            i += k;
        } else {
            try huffPut(w, &run_lines, lens[i]);
            i += 1;
        }
    }
    w.alignByte();
}

/// Writes segments into a stream.
pub const Stream = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    number: u32 = 0,

    /// A segment of `kind` with `data`; `length` as written (null: the
    /// data's).
    pub fn segment(s: *Stream, kind: u8, data: []const u8, length: ?u32) !void {
        return s.segmentRefs(kind, &.{}, data, length);
    }

    /// A segment referring to the segments `refs`.
    pub fn segmentRefs(s: *Stream, kind: u8, refs: []const u32, data: []const u8, length: ?u32) !void {
        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u32, &hdr, s.number, .big);
        try s.out.appendSlice(s.gpa, &hdr);
        try s.out.append(s.gpa, kind);
        if (refs.len <= 4) {
            try s.out.append(s.gpa, @as(u8, @intCast(refs.len)) << 5);
        } else {
            std.mem.writeInt(u32, &hdr, 7 << 29 | @as(u32, @intCast(refs.len)), .big);
            try s.out.appendSlice(s.gpa, &hdr);
            try s.out.appendNTimes(s.gpa, 0, (refs.len + 8) / 8);
        }
        for (refs) |r| {
            if (s.number <= 256) {
                try s.out.append(s.gpa, @intCast(r));
            } else if (s.number <= 65536) {
                var b: [2]u8 = undefined;
                std.mem.writeInt(u16, &b, @intCast(r), .big);
                try s.out.appendSlice(s.gpa, &b);
            } else {
                std.mem.writeInt(u32, &hdr, r, .big);
                try s.out.appendSlice(s.gpa, &hdr);
            }
        }
        try s.out.append(s.gpa, 1); // page 1
        std.mem.writeInt(u32, &hdr, length orelse @intCast(data.len), .big);
        try s.out.appendSlice(s.gpa, &hdr);
        s.number += 1;
        try s.out.appendSlice(s.gpa, data);
    }

    /// A page information segment; `height` 0xFFFFFFFF for a striped
    /// page; `default_pixel` the page's colour before its regions.
    /// Regions' own operators override the page's (its flags' bit 6).
    pub fn page(s: *Stream, width: u32, height: u32, default_pixel: u1) !void {
        return s.pageWith(width, height, @as(u8, default_pixel) << 2 | 0x40);
    }

    /// A page information segment with its flags as given (7.4.8.5).
    pub fn pageWith(s: *Stream, width: u32, height: u32, flags: u8) !void {
        var d: [19]u8 = @splat(0);
        std.mem.writeInt(u32, d[0..4], width, .big);
        std.mem.writeInt(u32, d[4..8], height, .big);
        d[16] = flags;
        if (height == 0xffffffff) d[17] = 0x80; // striped
        try s.segment(48, &d, null);
    }

    fn info(s: *Stream, d: *std.ArrayList(u8), w: u32, h: u32, x: u32, y: u32, op: u8) !void {
        var b: [17]u8 = undefined;
        std.mem.writeInt(u32, b[0..4], w, .big);
        std.mem.writeInt(u32, b[4..8], h, .big);
        std.mem.writeInt(u32, b[8..12], x, .big);
        std.mem.writeInt(u32, b[12..16], y, .big);
        b[16] = op;
        try d.appendSlice(s.gpa, &b);
    }

    fn int(s: *Stream, d: *std.ArrayList(u8), T: type, v: T) !void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .big);
        try d.appendSlice(s.gpa, &b);
    }

    fn pairs(s: *Stream, d: *std.ArrayList(u8), at: []const [2]i8) !void {
        for (at) |a| try d.appendSlice(s.gpa, &.{ @bitCast(a[0]), @bitCast(a[1]) });
    }

    /// A generic region segment.
    pub fn region(s: *Stream, reg: Region) !void {
        const w: u32 = @intCast(reg.rows[0].len);
        const h: u32 = @intCast(reg.rows.len);
        var d: std.ArrayList(u8) = .empty;
        defer d.deinit(s.gpa);
        try s.info(&d, w, h, reg.x, reg.y, reg.op);
        try d.append(s.gpa, @as(u8, @intFromBool(reg.mmr)) | @as(u8, reg.template) << 1 | @as(u8, @intFromBool(reg.tpgdon)) << 3);
        if (!reg.mmr) try s.pairs(&d, reg.at[0..if (reg.template == 0) 4 else 1]);
        const coded = if (reg.mmr) try test_ccitt.encode(s.gpa, reg.rows, .{ .k = -1 }) else try generic(s.gpa, reg);
        defer s.gpa.free(coded);
        try d.appendSlice(s.gpa, coded);
        if (reg.unknown_length) {
            // Arithmetic data already ends with FF AC; MMR's EOFB is
            // followed by 00 00.
            if (reg.mmr) try d.appendSlice(s.gpa, "\x00\x00");
            try s.int(&d, u32, h);
        }
        try s.segment(if (reg.intermediate) 36 else 38, d.items, if (reg.unknown_length) 0xffffffff else null);
    }

    /// End of stripe at `row`.
    pub fn endOfStripe(s: *Stream, row: u32) !void {
        var d: [4]u8 = undefined;
        std.mem.writeInt(u32, &d, row, .big);
        try s.segment(50, &d, null);
    }

    /// A refinement region segment (type 42, or 40 intermediate) coding
    /// `rows` against `reference`: the intermediate region in `refs`,
    /// else the page under it.
    pub fn refinement(s: *Stream, p: Refinement, refs: []const u32) !void {
        const target = try bitmapOf(s.gpa, p.rows);
        var d: std.ArrayList(u8) = .empty;
        try s.info(&d, target.w, target.h, p.x, p.y, p.op);
        try d.append(s.gpa, @as(u8, p.template) | @as(u8, @intFromBool(p.tpgron)) << 1);
        if (p.template == 0) try s.pairs(&d, &p.at);
        var e: MqEncoder = try .init(s.gpa);
        var cx: [1 << 13]u8 = @splat(0);
        try refineInto(&e, &cx, &target, &p.reference, 0, 0, p.template, wide(p.at));
        try d.appendSlice(s.gpa, try e.finish());
        try s.segmentRefs(if (p.intermediate) 40 else 42, refs, d.items, null);
    }

    /// A text region segment.
    pub fn textRegion(s: *Stream, p: Text, refs: []const u32) !void {
        var d: std.ArrayList(u8) = .empty;
        try s.info(&d, p.w, p.h, p.x, p.y, p.op);
        const flags: u16 = @as(u16, @intFromBool(p.huff)) | @as(u16, @intFromBool(p.refine)) << 1 | @as(u16, p.strips_log) << 2 |
            @as(u16, p.corner) << 4 | @as(u16, @intFromBool(p.transposed)) << 6 | @as(u16, p.combop) << 7 | @as(u16, p.default) << 9 |
            @as(u16, @as(u5, @bitCast(@as(i5, @intCast(p.ds_offset))))) << 10 | @as(u16, p.rtemplate) << 15;
        try s.int(&d, u16, flags);
        if (p.huff) {
            var hf: u16 = 0;
            for (p.sel, 0..) |v, i| hf |= @as(u16, if (i == 7) v & 1 else v) << @intCast(2 * i);
            try s.int(&d, u16, hf);
        }
        if (p.refine and p.rtemplate == 0) try s.pairs(&d, &p.rat);
        var n: u32 = 0;
        for (p.strips) |st| n += @intCast(st.items.len);
        try s.int(&d, u32, n);
        const e = try Enc.create(s.gpa, p.huff);
        var id_lines: ?[]Line = null;
        if (p.huff) {
            try writeCodeLengths(&e.w, p.code_lengths);
            id_lines = try s.gpa.alloc(Line, p.code_lengths.len);
            for (id_lines.?, p.code_lengths, 0..) |*l, len, i| l.* = .{ .preflen = len, .low = @intCast(i) };
        }
        try writeText(e, p, textLines(p), text.idBits(p.symbols.len), id_lines);
        try d.appendSlice(s.gpa, try e.finish());
        try s.segmentRefs(if (p.intermediate) 4 else 6, refs, d.items, null);
    }

    /// A symbol dictionary segment.
    pub fn dictionary(s: *Stream, p: Dictionary, refs: []const u32) !void {
        var d: std.ArrayList(u8) = .empty;
        var all: std.ArrayList(Bitmap) = .empty;
        try all.appendSlice(s.gpa, p.input);
        var n_new: u32 = 0;
        for (p.classes) |c| n_new += @intCast(c.symbols.len);
        const total = p.input.len + n_new;
        var exports: std.ArrayList(bool) = .empty;
        if (p.exports.len > 0) try exports.appendSlice(s.gpa, p.exports) else {
            try exports.appendNTimes(s.gpa, false, p.input.len);
            try exports.appendNTimes(s.gpa, true, n_new);
        }
        var n_ex: u32 = 0;
        for (exports.items) |x| n_ex += @intFromBool(x);
        // The table choices only with Huffman coding (7.4.2.1.1).
        const huff_flags: u16 = if (!p.huff) 0 else @as(u16, p.sel[0]) << 2 | @as(u16, p.sel[1]) << 4 |
            @as(u16, @intFromBool(p.sel[2] == 3)) << 6 | @as(u16, @intFromBool(p.sel[3] == 3)) << 7;
        const flags: u16 = @as(u16, @intFromBool(p.huff)) | @as(u16, @intFromBool(p.refagg)) << 1 | huff_flags | @as(u16, p.template) << 10 | @as(u16, p.rtemplate) << 12 | p.extra_flags;
        try s.int(&d, u16, flags);
        if (!p.huff) try s.pairs(&d, p.at[0..if (p.template == 0) 4 else 1]);
        if (p.refagg and p.rtemplate == 0) try s.pairs(&d, &p.rat);
        try s.int(&d, u32, p.n_ex orelse n_ex);
        try s.int(&d, u32, p.n_new orelse n_new);
        const dh = if (p.sel[0] == 3) p.custom[0] else std_lines(3 + @as(usize, p.sel[0]));
        const dw = if (p.sel[1] == 3) p.custom[1] else std_lines(1 + @as(usize, p.sel[1]));
        const bmsize = if (p.sel[2] == 3) p.custom[2] else std_lines(0);
        const agginst = if (p.sel[3] == 3) p.custom[3] else std_lines(0);
        const e = try Enc.create(s.gpa, p.huff);
        const id_bits = if (p.huff) @max(1, text.idBits(total)) else text.idBits(total);
        var height: i64 = 0;
        for (p.classes) |c| {
            try e.val(.dh, dh, @as(i64, c.height) - height);
            height = c.height;
            var width: i64 = 0;
            var row_bits: std.ArrayList([]const u8) = .empty;
            for (0..c.height) |_| try row_bits.append(s.gpa, "");
            for (c.symbols) |sym| {
                const b = try bitmapOf(s.gpa, sym.rows);
                const w: i64 = if (sym.rows.len == 0) sym.width else b.w;
                try e.val(.dw, dw, w - width);
                width = w;
                if (p.refagg) {
                    if (sym.ref) |rf| {
                        try e.val(.ai, agginst, 1);
                        if (p.huff) try e.w.put(rf.id, id_bits) else try e.a.id(id_bits, rf.id);
                        try e.val(.rdx, std_lines(14), rf.dx);
                        try e.val(.rdy, std_lines(14), rf.dy);
                        try e.refinement(&b, &all.items[rf.id], rf.dx, rf.dy, p.rtemplate, wide(p.rat), std_lines(0));
                    } else {
                        // B.11 has no 0: the strips start from -1.
                        var n: i64 = 0;
                        for (sym.strips) |st| n += @intCast(st.items.len);
                        try e.val(.ai, agginst, n);
                        const t: Text = .{ .w = b.w, .h = b.h, .refine = true, .rtemplate = p.rtemplate, .rat = p.rat, .first_dt = 1, .strips = sym.strips, .symbols = all.items };
                        try writeText(e, t, .{ std_lines(5), std_lines(7), std_lines(10), std_lines(14), std_lines(14), std_lines(14), std_lines(14), std_lines(0) }, id_bits, null);
                    }
                } else if (!p.huff) {
                    try genericInto(&e.a.e, &e.a.gb, &b, p.template, false, wide(p.at), null);
                } else {
                    // A symbol of no rows (no width) adds nothing.
                    if (sym.rows.len > 0) for (row_bits.items, sym.rows) |*r, row| {
                        r.* = try std.mem.concat(s.gpa, u8, &.{ r.*, row });
                    };
                }
                try all.append(s.gpa, b);
            }
            try e.val(.dw, dw, null);
            if (p.huff and !p.refagg) {
                if (p.mmr and row_bits.items.len > 0 and row_bits.items[0].len > 0) {
                    const coded = try test_ccitt.encode(s.gpa, row_bits.items[0 .. p.mmr_rows orelse row_bits.items.len], .{ .k = -1 });
                    try huffPut(&e.w, bmsize, @intCast(coded.len));
                    try e.w.bytes(coded);
                } else {
                    try huffPut(&e.w, bmsize, 0);
                    const whole = try bitmapOf(s.gpa, row_bits.items);
                    try e.w.bytes(whole.data);
                }
            }
        }
        // Export runs, the first of symbols not exported.
        var i: usize = 0;
        var flag = false;
        while (i < total) : (flag = !flag) {
            var run: usize = 0;
            while (i + run < total and exports.items[i + run] == flag) run += 1;
            try e.val(.ex, std_lines(0), @intCast(run));
            i += run;
        }
        try d.appendSlice(s.gpa, try e.finish());
        try s.segmentRefs(0, refs, d.items, null);
    }

    /// A table segment (B.2).
    pub fn table(s: *Stream, t: TableSpec) !void {
        var d: std.ArrayList(u8) = .empty;
        try d.append(s.gpa, @as(u8, @intFromBool(t.oob)) | @as(u8, t.ps - 1) << 1 | @as(u8, t.rs - 1) << 4);
        try s.int(&d, i32, t.low);
        try s.int(&d, i32, t.high);
        var w: BitWriter = .{ .gpa = s.gpa };
        for (t.prefs, t.ranges) |pf, r| {
            try w.put(pf, t.ps);
            try w.put(r, t.rs);
        }
        try w.put(t.lower, t.ps);
        try w.put(t.upper, t.ps);
        if (t.oob) try w.put(t.oob_pref, t.ps);
        try d.appendSlice(s.gpa, w.out.items);
        try s.segment(53, d.items, null);
    }

    /// A pattern dictionary segment.
    pub fn patternDictionary(s: *Stream, p: Patterns) !void {
        var d: std.ArrayList(u8) = .empty;
        try d.appendSlice(s.gpa, &.{ @as(u8, @intFromBool(p.mmr)) | @as(u8, p.template) << 1, p.w, p.h });
        try s.int(&d, u32, @intCast(p.patterns.len - 1));
        var rows: std.ArrayList([]const u8) = .empty;
        for (0..p.h) |y| {
            var row: std.ArrayList(u8) = .empty;
            for (p.patterns) |pat| try row.appendSlice(s.gpa, pat[y]);
            try rows.append(s.gpa, row.items);
        }
        if (p.mmr) {
            try d.appendSlice(s.gpa, try test_ccitt.encode(s.gpa, rows.items[0 .. p.rows_coded orelse rows.items.len], .{ .k = -1 }));
        } else {
            const b = try bitmapOf(s.gpa, rows.items);
            const a = try Arith.create(s.gpa);
            try genericInto(&a.e, &a.gb, &b, p.template, false, .{ .{ -@as(i32, p.w), 0 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } }, null);
            try d.appendSlice(s.gpa, try a.e.finish());
        }
        try s.segment(16, d.items, null);
    }

    /// A halftone region segment (type 22, or 20 intermediate).
    pub fn halftone(s: *Stream, p: Halftone, refs: []const u32) !void {
        var d: std.ArrayList(u8) = .empty;
        try s.info(&d, p.w, p.h, p.x, p.y, p.op);
        try d.append(s.gpa, @as(u8, @intFromBool(p.mmr)) | @as(u8, p.template) << 1 | @as(u8, @intFromBool(p.skip)) << 3 | @as(u8, p.combop) << 4 | @as(u8, p.default) << 7);
        try s.int(&d, u32, p.gw);
        try s.int(&d, u32, p.gh);
        try s.int(&d, i32, p.gx);
        try s.int(&d, i32, p.gy);
        try s.int(&d, u16, p.rx);
        try s.int(&d, u16, p.ry);
        // Cells whose pattern lands outside the region (6.6.5.1).
        const stride = (@as(usize, p.gw) + 7) / 8;
        var skip: Bitmap = .{ .w = p.gw, .h = p.gh, .stride = stride, .data = try s.gpa.alloc(u8, stride * p.gh) };
        @memset(skip.data, 0);
        if (p.skip) for (0..p.gh) |m| for (0..p.gw) |n| {
            const mi: i64 = @intCast(m);
            const ni: i64 = @intCast(n);
            const x = (@as(i64, p.gx) + mi * p.ry + ni * p.rx) >> 8;
            const y = (@as(i64, p.gy) + mi * p.rx - ni * p.ry) >> 8;
            if (x + p.pw <= 0 or x >= p.w or y + p.ph <= 0 or y >= p.h) skip.set(n, m, 1);
        };
        const bpp = text.idBits(p.patterns);
        const a = try Arith.create(s.gpa);
        var j: usize = bpp;
        while (j > 0) {
            j -= 1;
            // Plane j in Gray code: bit j XOR bit j + 1, skipped cells 0.
            var plane: Bitmap = .{ .w = p.gw, .h = p.gh, .stride = stride, .data = try s.gpa.alloc(u8, stride * p.gh) };
            @memset(plane.data, 0);
            var rows: std.ArrayList([]const u8) = .empty;
            for (0..p.gh) |m| {
                const row = try s.gpa.alloc(u8, p.gw);
                for (0..p.gw) |n| {
                    const g = p.gray[m][n];
                    const bit = (g >> @intCast(j) & 1) ^ if (j + 1 < bpp) g >> @intCast(j + 1) & 1 else 0;
                    const v = bit == 1 and skip.get(@intCast(n), @intCast(m)) == 0;
                    if (v) plane.set(n, m, 1);
                    row[n] = if (v) '#' else '.';
                }
                try rows.append(s.gpa, row);
            }
            if (p.mmr) try d.appendSlice(s.gpa, try test_ccitt.encode(s.gpa, rows.items, .{ .k = -1 })) else {
                const at = [4][2]i32{ .{ if (p.template <= 1) 3 else 2, -1 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } };
                try genericInto(&a.e, &a.gb, &plane, p.template, false, at, if (p.skip) &skip else null);
            }
        }
        if (!p.mmr) try d.appendSlice(s.gpa, try a.e.finish());
        try s.segmentRefs(if (p.intermediate) 20 else 22, refs, d.items, null);
    }

    pub fn deinit(s: *Stream) void {
        s.out.deinit(s.gpa);
    }
};

/// A refinement region.
pub const Refinement = struct {
    /// What it decodes to.
    rows: []const []const u8,
    x: u32 = 0,
    y: u32 = 0,
    op: u8 = 4,
    template: u1 = 0,
    /// TPGRON's flag alone: the data is coded without it (the decoder
    /// refuses it).
    tpgron: bool = false,
    at: [2][2]i8 = .{ .{ -1, -1 }, .{ -1, -1 } },
    /// What the decoder refines from: the intermediate region, or the
    /// page's pixels there.
    reference: Bitmap,
    intermediate: bool = false,
};

/// A symbol dictionary: its height classes of symbols.
pub const Dictionary = struct {
    huff: bool = false,
    refagg: bool = false,
    template: u2 = 0,
    at: [4][2]i8 = .{ .{ 3, -1 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } },
    rtemplate: u1 = 0,
    rat: [2][2]i8 = .{ .{ -1, -1 }, .{ -1, -1 } },
    /// The referred-to dictionaries' symbols, in order.
    input: []const Bitmap = &.{},
    classes: []const Class,
    /// Per symbol (input then new) whether exported; empty: the new ones.
    exports: []const bool = &.{},
    /// Huffman collective bitmaps MMR coded (else plain).
    mmr: bool = false,
    /// MMR coding only this many of a collective bitmap's rows.
    mmr_rows: ?usize = null,
    /// Huffman: DH 0, 1 or 3 (custom), DW 0, 1 or 3, BMSIZE and AGGINST
    /// 3 for custom: the tables of `custom`.
    sel: [4]u2 = @splat(0),
    custom: [4][]const Line = @splat(&.{}),
    /// Written in place of the counts, when set.
    n_ex: ?u32 = null,
    n_new: ?u32 = null,
    extra_flags: u16 = 0,
};

/// A height class and its symbols, by width as written.
pub const Class = struct { height: u32, symbols: []const Symbol };

/// A dictionary's symbol: `rows` generic (or collective) coded; with
/// refinement and aggregate coding, `ref` refined to `rows`, or `strips`
/// of earlier symbols placed (their result `rows`).
pub const Symbol = struct {
    rows: []const []const u8 = &.{},
    /// The width when `rows` is empty (a symbol of no rows).
    width: u32 = 0,
    ref: ?struct { id: u32, dx: i32 = 0, dy: i32 = 0 } = null,
    strips: []const Strip = &.{},
};

/// A table segment: HTPS and HTRS bits, the range [low, high), each
/// line's prefix and range length, then the range lines' prefixes.
pub const TableSpec = struct {
    oob: bool = false,
    ps: u6,
    rs: u6,
    low: i32,
    high: i32,
    prefs: []const u8,
    ranges: []const u8,
    lower: u8,
    upper: u8,
    oob_pref: u8 = 0,

    /// The table's lines as B.2 reads them.
    pub fn lines(t: TableSpec, gpa: std.mem.Allocator) ![]Line {
        var out: std.ArrayList(Line) = .empty;
        var cur: i64 = t.low;
        for (t.prefs, t.ranges) |pf, r| {
            try out.append(gpa, .{ .preflen = pf, .rangelen = r, .low = cur });
            cur += @as(i64, 1) << @intCast(r);
        }
        try out.append(gpa, .{ .preflen = t.lower, .rangelen = 32, .low = @as(i64, t.low) - 1, .lower = true });
        try out.append(gpa, .{ .preflen = t.upper, .rangelen = 32, .low = t.high });
        if (t.oob) try out.append(gpa, .{ .preflen = t.oob_pref, .oob = true });
        return out.items;
    }
};

/// A pattern dictionary: patterns of `w` × `h` rows.
pub const Patterns = struct {
    w: u8,
    h: u8,
    patterns: []const []const []const u8,
    mmr: bool = false,
    template: u2 = 0,
    rows_coded: ?usize = null,
};

/// A halftone region: a grid of gray values over `patterns` patterns of
/// `pw` × `ph`.
pub const Halftone = struct {
    w: u32,
    h: u32,
    x: u32 = 0,
    y: u32 = 0,
    op: u8 = 0,
    intermediate: bool = false,
    mmr: bool = false,
    template: u2 = 0,
    skip: bool = false,
    combop: u3 = 0,
    default: u1 = 0,
    gw: u32,
    gh: u32,
    gx: i32 = 0,
    gy: i32 = 0,
    rx: u16 = 256,
    ry: u16 = 0,
    /// `gh` rows of `gw` values.
    gray: []const []const u32,
    patterns: usize,
    pw: u32,
    ph: u32,
};

/// A page as the tests expect it: a bitmap, 1 black.
pub const Model = struct {
    b: Bitmap,

    pub fn init(a: std.mem.Allocator, w: u32, h: u32) !Model {
        const stride = (@as(usize, w) + 7) / 8;
        const data = try a.alloc(u8, stride * h);
        @memset(data, 0);
        return .{ .b = .{ .w = w, .h = h, .stride = stride, .data = data } };
    }

    /// `sym` ORed in with its top left at (x, y), clipped.
    pub fn put(m: *Model, sym: Bitmap, x: i64, y: i64) void {
        m.xor(sym, x, y, false);
    }

    /// `sym` combined in, XOR or OR, clipped.
    pub fn xor(m: *Model, sym: Bitmap, x: i64, y: i64, exclusive: bool) void {
        for (0..sym.h) |j| for (0..sym.w) |i| {
            const px = x + @as(i64, @intCast(i));
            const py = y + @as(i64, @intCast(j));
            if (px < 0 or py < 0 or px >= m.b.w or py >= m.b.h) continue;
            const v = sym.get(@intCast(i), @intCast(j));
            const old = m.b.get(px, py);
            m.b.set(@intCast(px), @intCast(py), if (exclusive) old ^ v else old | v);
        };
    }

    /// In PDF's bits, 0 black.
    pub fn pdf(m: Model, a: std.mem.Allocator) ![]u8 {
        const out = try a.dupe(u8, m.b.data);
        for (out) |*o| o.* = ~o.*;
        return out;
    }
};

/// `decode` with a large budget.
pub fn decodeAll(a: std.mem.Allocator, globals: []const u8, data: []const u8, w: u32, h: u32) jbig2.Error![]u8 {
    var budget: usize = 1 << 26;
    return jbig2.decode(a, globals, data, w, h, &budget);
}

/// Random rows of `w` × `h`, `density` of 256 black.
pub fn randomRows(a: std.mem.Allocator, r: std.Random, w: usize, h: usize, density: u8) ![]const []const u8 {
    const rows = try a.alloc([]u8, h);
    for (rows) |*row| {
        row.* = try a.alloc(u8, w);
        for (row.*) |*c| c.* = if (r.int(u8) < density) '#' else '.';
    }
    return rows;
}

/// `b` as rows, '#' black.
pub fn bitmapRows(a: std.mem.Allocator, b: Bitmap) ![]const []const u8 {
    const rows = try a.alloc([]u8, b.h);
    for (rows, 0..) |*row, y| {
        row.* = try a.alloc(u8, b.w);
        for (row.*, 0..) |*c, x| c.* = if (b.get(@intCast(x), @intCast(y)) == 1) '#' else '.';
    }
    return rows;
}
