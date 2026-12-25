// SPDX-License-Identifier: MIT

//! JBIG2's symbol coding: symbol dictionaries (6.5, segment type 0) and
//! the text regions placing their symbols (6.4, types 4, 6 and 7), with
//! generic refinement (6.3), which also codes refinement regions (types
//! 40, 42 and 43, `jbig2.zig`).
//!
//! A dictionary codes its symbols in height classes, each symbol's width
//! a step from the last; a symbol is a generic region, or (with
//! SDREFAGG) a refinement of an earlier symbol or an aggregate of earlier
//! ones placed as a text region. With SDHUFF the values are Huffman
//! coded (`jbig2_huffman.zig`) and a height class's symbols are one
//! collective bitmap, plain or MMR. Then runs say which symbols, the ones
//! it was given and the new, it exports for later segments.
//!
//! A text region places symbols in strips: each strip's T (its rows) a
//! step from the last, each symbol's S (along the strip) a step from the
//! one before, at the corner REFCORNER names; TRANSPOSED swaps S and T.
//! A symbol may be refined as it's placed.
//!
//! Refinement codes each pixel in a context of the pixels decoded so far
//! and of the reference bitmap's pixels around the same place, templates
//! 0 (13 pixels, two adaptive) and 1 (10).
//!
//! The arithmetic integers (Annex A.2) and symbol IDs (A.3) are read
//! with the MQ coder (`media/mq.zig`), each kind of value in contexts of
//! its own that a whole dictionary or region shares.
//!
//! Spec: ITU-T T.88 (06/2015) 6.3, 6.4, 6.5, 7.4.2, 7.4.3, Annex A.
//!
//! Untrusted input: symbols are capped (`jbig2.max_symbols`), every
//! bitmap charged before it's allocated, every symbol decoded and placed
//! and every strip and export run counted as work (`jbig2.Ctx`), rows
//! too (a symbol 0 wide still costs its height); widths and heights
//! outside 0 to `jbig2.max_side` refused, a refined instance's
//! `Malformed`;
//! positions are saturating `i64`s, placed clipped. A dictionary whose
//! data runs out, or that says nonsense, is `Malformed`; a text region
//! keeps what it placed.

const std = @import("std");
const jbig2 = @import("jbig2.zig");
const huffman = @import("jbig2_huffman.zig");
const Mq = @import("../mq.zig").Mq;
const Bitmap = jbig2.Bitmap;
const Ctx = jbig2.Ctx;
const Error = jbig2.Error;
const Table = huffman.Table;
const Bits = huffman.Bits;
const std_table = &huffman.standard;

/// The arithmetic integer decoders (A.2): IADH, IADW, IAEX, IAAI, IADT,
/// IAFS, IADS, IAIT, IARI, IARDW, IARDH, IARDX, IARDY.
pub const Int = enum { dh, dw, ex, ai, dt, fs, ds, it, ri, rdw, rdh, rdx, rdy };

/// Each integer decoder's 512 contexts.
pub const Ints = std.EnumArray(Int, [512]u8);

/// A.2's value ranges: after `i` one bits (and a zero, below 5), a value
/// of `ranges[i][0]` bits added to `ranges[i][1]`.
const ranges = [6]struct { u6, i64 }{ .{ 2, 0 }, .{ 4, 4 }, .{ 6, 20 }, .{ 8, 84 }, .{ 12, 340 }, .{ 32, 4436 } };

/// An integer (A.2) in contexts `cx`; null for the out-of-band value
/// (a negative zero).
pub fn decodeInt(mq: *Mq, cx: *[512]u8) ?i64 {
    var prev: u16 = 1;
    const sign = intBits(mq, cx, &prev, 1);
    var i: usize = 0;
    while (i < 5 and intBits(mq, cx, &prev, 1) == 1) i += 1;
    const v = ranges[i][1] + @as(i64, @intCast(intBits(mq, cx, &prev, ranges[i][0])));
    if (sign == 1) return if (v == 0) null else -v;
    return v;
}

/// `n` bits, each in the context of the bits before it (PREV).
fn intBits(mq: *Mq, cx: *[512]u8, prev: *u16, n: u6) u64 {
    var v: u64 = 0;
    for (0..n) |_| {
        const b = mq.bit(&cx[prev.*]);
        prev.* = if (prev.* < 256) prev.* << 1 | b else ((prev.* << 1 | b) & 511) | 256;
        v = v << 1 | b;
    }
    return v;
}

/// A symbol ID of `len` bits (A.3) in contexts `cx`, 2^(len + 1) of them.
pub fn decodeId(mq: *Mq, cx: []u8, len: u5) u32 {
    var prev: u32 = 1;
    for (0..len) |_| prev = prev << 1 | mq.bit(&cx[prev]);
    return prev - (@as(u32, 1) << len);
}

/// Bits a symbol ID takes among `n` symbols: ceil(log2(n)).
pub fn idBits(n: u64) u5 {
    return if (n <= 1) 0 else @intCast(64 - @clz(n - 1));
}

/// How many contexts each refinement template's pixels make.
pub const refine_contexts = [2]u32{ 1 << 13, 1 << 10 };

/// A generic refinement (6.3.5).
pub const Refinement = struct {
    w: u32,
    h: u32,
    template: u1,
    reference: *const Bitmap,
    /// Where the reference sits: pixel (x, y) is refined from the
    /// reference's (x - dx, y - dy).
    dx: i64 = 0,
    dy: i64 = 0,
    /// Template 0's adaptive pixels: in the region, in the reference.
    at: [2][2]i32 = .{ .{ -1, -1 }, .{ -1, -1 } },
};

/// Decodes a refinement from `mq` with contexts `cx` (its template's
/// `refine_contexts`). Rows after the data ran out stay white.
pub fn refine(ctx: *Ctx, mq: *Mq, cx: []u8, p: Refinement) Error!Bitmap {
    var b = try ctx.bitmap(p.w, p.h);
    // Rows cost too: a refinement 0 wide still steps through them.
    try ctx.spend((@as(u64, p.w) + 1) * p.h + 1);
    for (0..b.h) |yu| {
        if (mq.ranOut()) break;
        for (0..b.w) |xu| {
            if (mq.bit(&cx[refineContext(&b, p, @intCast(xu), @intCast(yu))]) == 1) b.set(xu, yu, 1);
        }
    }
    return b;
}

/// A refinement pixel's context (Figures 12 and 13): the region's
/// pixels, then the reference's around (x - dx, y - dy), bit 0 first.
fn refineContext(b: *const Bitmap, p: Refinement, x: i64, y: i64) u16 {
    const P = struct { bool, i32, i32 };
    // `true`: the reference's; template 0's last of each its adaptive
    // pixel.
    const t0 = [_]P{ .{ false, -1, 0 }, .{ false, 1, -1 }, .{ false, 0, -1 }, .{ false, p.at[0][0], p.at[0][1] }, .{ true, 1, 1 }, .{ true, 0, 1 }, .{ true, -1, 1 }, .{ true, 1, 0 }, .{ true, 0, 0 }, .{ true, -1, 0 }, .{ true, 1, -1 }, .{ true, 0, -1 }, .{ true, p.at[1][0], p.at[1][1] } };
    const t1 = [_]P{ .{ false, -1, 0 }, .{ false, 1, -1 }, .{ false, 0, -1 }, .{ false, -1, -1 }, .{ true, 1, 1 }, .{ true, 0, 1 }, .{ true, 1, 0 }, .{ true, 0, 0 }, .{ true, -1, 0 }, .{ true, 0, -1 } };
    const pixels: []const P = if (p.template == 0) &t0 else &t1;
    var cx: u16 = 0;
    for (pixels, 0..) |px, i| {
        const v = if (px[0]) p.reference.get(x - p.dx + px[1], y - p.dy + px[2]) else b.get(x + px[1], y + px[2]);
        cx |= @as(u16, v) << @intCast(i);
    }
    return cx;
}

/// What a dictionary's or region's values are read with: the MQ coder
/// and contexts, or Huffman tables over bits.
const Coder = struct {
    ctx: *Ctx,
    huff: bool,
    mq: Mq = undefined,
    bits: Bits = undefined,
    ints: *Ints = undefined,
    /// IAID's contexts.
    ids: []u8 = &.{},
    /// Refinement's contexts.
    gr: []u8 = &.{},

    fn init(ctx: *Ctx, huff: bool, data: []const u8) Error!Coder {
        var c: Coder = .{ .ctx = ctx, .huff = huff };
        if (huff) {
            c.bits = .{ .data = data };
        } else {
            c.mq = .init(data);
            c.ints = &(try ctx.alloc(Ints, 1))[0];
            c.ints.* = .initFill(@splat(0));
            try ctx.spend(@sizeOf(Ints));
        }
        return c;
    }

    /// A value: integer decoder `which`, or table `t`.
    fn int(c: *Coder, which: Int, t: *const Table) Error!?i64 {
        if (c.huff) return t.decode(&c.bits);
        return decodeInt(&c.mq, c.ints.getPtr(which));
    }

    /// A value that can't be out of band.
    fn value(c: *Coder, which: Int, t: *const Table) Error!i64 {
        return try c.int(which, t) orelse error.Malformed;
    }

    fn ranOut(c: *const Coder) bool {
        return !c.huff and c.mq.ranOut();
    }

    fn contexts(c: *Coder, field: enum { ids, gr }, n: u64) Error!void {
        const cx = try c.ctx.zeroed(n);
        try c.ctx.spend(n);
        switch (field) {
            .ids => c.ids = cx,
            .gr => c.gr = cx,
        }
    }
};

/// A text region's Huffman tables (7.4.3.1.6).
const Tables = struct {
    fs: *const Table = &std_table[5],
    ds: *const Table = &std_table[7],
    dt: *const Table = &std_table[10],
    rdw: *const Table = &std_table[14],
    rdh: *const Table = &std_table[14],
    rdx: *const Table = &std_table[14],
    rdy: *const Table = &std_table[14],
    rsize: *const Table = &std_table[0],
};

/// A text region's parameters (6.4.2).
const Text = struct {
    w: u32,
    h: u32,
    refine: bool,
    strips_log: u2 = 0,
    /// REFCORNER: bit 0 the top, bit 1 the right.
    corner: u2 = 1,
    transposed: bool = false,
    op: u8 = 0,
    ds_offset: i64 = 0,
    rtemplate: u1 = 0,
    rat: [2][2]i32 = undefined,
    instances: u32,
    symbols: []const Bitmap,
    id_bits: u5,
    /// Huffman symbol ID codes; null: `id_bits` bits each.
    ids: ?*const Table = null,
    tables: Tables = .{},
};

/// The next of the referred-to tables, for a "custom" choice.
fn nextTable(custom: *[]const *const Table) Error!*const Table {
    if (custom.len == 0) return error.Malformed;
    defer custom.* = custom.*[1..];
    return custom.*[0];
}

/// A text region segment's data after its region information (7.4.3):
/// its bitmap, the symbols placed before the data ran out or turned to
/// nonsense.
pub fn region(ctx: *Ctx, body: []const u8, info: jbig2.Info, symbols: []const Bitmap, tables: []const *const Table) Error!Bitmap {
    var r: jbig2.Reader = .{ .bytes = body };
    const flags = try r.int(u16);
    const huff = flags & 1 != 0;
    var p: Text = .{
        .w = info.w,
        .h = info.h,
        .refine = flags & 2 != 0,
        .strips_log = @intCast(flags >> 2 & 3),
        .corner = @intCast(flags >> 4 & 3),
        .transposed = flags & 0x40 != 0,
        .op = @intCast(flags >> 7 & 3),
        .ds_offset = @as(i64, flags >> 10 & 31) - if (flags & 0x4000 != 0) @as(i64, 32) else 0,
        .rtemplate = @intCast(flags >> 15),
        .instances = undefined,
        .symbols = symbols,
        .id_bits = idBits(symbols.len),
    };
    if (huff) {
        const hf = try r.int(u16);
        var custom = tables;
        const t = &p.tables;
        t.fs = switch (hf & 3) {
            0 => &std_table[5],
            1 => &std_table[6],
            3 => try nextTable(&custom),
            else => return error.Malformed,
        };
        t.ds = switch (hf >> 2 & 3) {
            3 => try nextTable(&custom),
            else => |i| &std_table[7 + i],
        };
        t.dt = switch (hf >> 4 & 3) {
            3 => try nextTable(&custom),
            else => |i| &std_table[10 + i],
        };
        inline for (.{ "rdw", "rdh", "rdx", "rdy" }, 0..) |name, k| @field(t, name) = switch (hf >> 6 + 2 * k & 3) {
            0 => &std_table[13],
            1 => &std_table[14],
            3 => try nextTable(&custom),
            else => return error.Malformed,
        };
        t.rsize = if (hf & 0x4000 != 0) try nextTable(&custom) else &std_table[0];
    }
    if (p.refine and p.rtemplate == 0) for (&p.rat) |*a| {
        a.* = .{ try r.int(i8), try r.int(i8) };
    };
    p.instances = try r.int(u32);
    var c: Coder = try .init(ctx, huff, body[r.at..]);
    var ids: Table = undefined;
    if (huff) {
        ids = try symbolIds(ctx, &c.bits, symbols.len);
        c.bits.alignByte();
        p.ids = &ids;
    } else try c.contexts(.ids, @as(u64, 2) << p.id_bits);
    if (p.refine) try c.contexts(.gr, refine_contexts[p.rtemplate]);
    var out = try ctx.bitmap(info.w, info.h);
    if (flags & 0x200 != 0) @memset(out.data, 0xff);
    decodeText(&c, p, &out) catch |e| switch (e) {
        error.Malformed => {},
        else => return e,
    };
    return out;
}

/// A Huffman text region's symbol ID codes (7.4.3.1.7): 35 run codes'
/// prefix lengths, then each symbol's code length through them.
fn symbolIds(ctx: *Ctx, b: *Bits, n: usize) Error!Table {
    var run_lines: [35]huffman.Line = undefined;
    for (&run_lines, 0..) |*l, i| l.* = .{ .preflen = @intCast(try b.read(4)), .low = @intCast(i) };
    var run_order: [35]u32 = undefined;
    const runs = huffman.table(&run_lines, &run_order);
    const lines = try ctx.alloc(huffman.Line, n);
    const order = try ctx.alloc(u32, n);
    var i: usize = 0;
    while (i < n) {
        try ctx.spend(1);
        const rc = try runs.decode(b) orelse return error.Malformed;
        const len: u8, const times: u64 = switch (rc) {
            0...31 => .{ @intCast(rc), 1 },
            32 => .{ if (i == 0) return error.Malformed else lines[i - 1].preflen, 3 + try b.read(2) },
            33 => .{ 0, 3 + try b.read(3) },
            else => .{ 0, 11 + try b.read(7) },
        };
        if (times > n - i) return error.Malformed;
        for (lines[i..][0..@intCast(times)], i..) |*l, k| l.* = .{ .preflen = len, .low = @intCast(k) };
        i += @intCast(times);
    }
    return huffman.table(lines, order);
}

/// 6.4.5: the strips and their symbols into `out`.
fn decodeText(c: *Coder, p: Text, out: *Bitmap) Error!void {
    const ctx = c.ctx;
    const strips: i64 = @as(i64, 1) << p.strips_log;
    var stript: i64 = -(try c.value(.dt, p.tables.dt)) *| strips;
    var firsts: i64 = 0;
    var n: u64 = 0;
    while (n < p.instances) {
        try ctx.spend(1);
        if (c.ranOut()) return error.Malformed;
        stript +|= (try c.value(.dt, p.tables.dt)) *| strips;
        firsts +|= try c.value(.fs, p.tables.fs);
        var curs = firsts;
        while (true) {
            if (c.ranOut()) return error.Malformed;
            const curt: i64 = if (p.strips_log == 0)
                0
            else if (c.huff)
                @intCast(try c.bits.read(p.strips_log))
            else
                try c.value(.it, p.tables.dt);
            const t = stript +| curt;
            const id: u64 = if (!c.huff)
                decodeId(&c.mq, c.ids, p.id_bits)
            else if (p.ids) |ids|
                @intCast(try ids.decode(&c.bits) orelse return error.Malformed)
            else
                try c.bits.read(p.id_bits);
            if (id >= p.symbols.len) return error.Malformed;
            var sym = &p.symbols[@intCast(id)];
            var refined: Bitmap = undefined;
            if (p.refine and (if (c.huff) try c.bits.read(1) == 1 else try c.value(.ri, p.tables.dt) != 0)) {
                refined = try refineInstance(c, sym, p);
                sym = &refined;
            }
            const wi: i64 = sym.w;
            const hi: i64 = sym.h;
            if (!p.transposed and p.corner & 2 != 0) {
                curs +|= wi - 1;
            } else if (p.transposed and p.corner & 1 == 0) curs +|= hi - 1;
            var x = if (p.transposed) t else curs;
            var y = if (p.transposed) curs else t;
            if (p.corner & 2 != 0) x -|= wi - 1;
            if (p.corner & 1 == 0) y -|= hi - 1;
            try ctx.spend(@as(u64, sym.w) * sym.h + 1);
            jbig2.combine(out.*, sym.*, x, y, p.op);
            if (!p.transposed and p.corner & 2 == 0) {
                curs +|= wi - 1;
            } else if (p.transposed and p.corner & 1 != 0) curs +|= hi - 1;
            n += 1;
            // Every strip ends with an out-of-band step.
            const ds = try c.int(.ds, p.tables.ds) orelse break;
            if (n == p.instances) return;
            curs +|= ds +| p.ds_offset;
        }
    }
}

/// A placed symbol's refinement (6.4.11): its size and place from the
/// symbol's, with Huffman its coded data's size first.
fn refineInstance(c: *Coder, sym: *const Bitmap, p: Text) Error!Bitmap {
    const rdw = try c.value(.rdw, p.tables.rdw);
    const rdh = try c.value(.rdh, p.tables.rdh);
    const rdx = try c.value(.rdx, p.tables.rdx);
    const rdy = try c.value(.rdy, p.tables.rdy);
    const w = @as(i64, sym.w) + rdw;
    const h = @as(i64, sym.h) + rdh;
    // Past `max_side` nonsense, as a negative size: the region keeps
    // what it placed.
    if (w < 0 or h < 0 or w > jbig2.max_side or h > jbig2.max_side) return error.Malformed;
    const params: Refinement = .{
        .w = @intCast(w),
        .h = @intCast(h),
        .template = p.rtemplate,
        .reference = sym,
        .dx = (rdw >> 1) + rdx,
        .dy = (rdh >> 1) + rdy,
        .at = p.rat,
    };
    if (c.huff) {
        const size = try p.tables.rsize.decode(&c.bits) orelse return error.Malformed;
        if (size < 0) return error.Malformed;
        var mq: Mq = .init(try c.bits.bytes(@intCast(size)));
        return refine(c.ctx, &mq, c.gr, params);
    }
    return refine(c.ctx, &c.mq, c.gr, params);
}

/// A symbol dictionary segment's data (7.4.2, 6.5): the symbols it
/// exports, of `input` (the referred-to dictionaries') and its own.
pub fn dictionary(ctx: *Ctx, body: []const u8, input: []const Bitmap, tables: []const *const Table) Error![]const Bitmap {
    var r: jbig2.Reader = .{ .bytes = body };
    const flags = try r.int(u16);
    const huff = flags & 1 != 0;
    const refagg = flags & 2 != 0;
    // Bit 8: an earlier dictionary's contexts carried on (bit 9, keeping
    // these for a later one, needs nothing here).
    if (flags & 0x100 != 0) return error.Unsupported;
    const template: u2 = @intCast(flags >> 10 & 3);
    const rtemplate: u1 = @intCast(flags >> 12 & 1);
    var at: [4][2]i32 = undefined;
    if (!huff) for (0..if (template == 0) 4 else 1) |i| {
        at[i] = .{ try r.int(i8), try r.int(i8) };
    };
    var rat: [2][2]i32 = undefined;
    if (refagg and rtemplate == 0) for (&rat) |*a| {
        a.* = .{ try r.int(i8), try r.int(i8) };
    };
    const n_ex = try r.int(u32);
    const n_new = try r.int(u32);
    const total = @as(u64, input.len) + n_new;
    if (total > jbig2.max_symbols) return error.TooLarge;
    if (n_ex > total) return error.Malformed;

    var dh: *const Table = &std_table[3];
    var dw: *const Table = &std_table[1];
    var bmsize: *const Table = &std_table[0];
    var agginst: *const Table = &std_table[0];
    if (huff) {
        var custom = tables;
        dh = switch (flags >> 2 & 3) {
            0 => &std_table[3],
            1 => &std_table[4],
            3 => try nextTable(&custom),
            else => return error.Malformed,
        };
        dw = switch (flags >> 4 & 3) {
            0 => &std_table[1],
            1 => &std_table[2],
            3 => try nextTable(&custom),
            else => return error.Malformed,
        };
        if (flags & 0x40 != 0) bmsize = try nextTable(&custom);
        if (flags & 0x80 != 0) agginst = try nextTable(&custom);
    }

    const all = try ctx.alloc(Bitmap, total);
    @memcpy(all[0..input.len], input);
    var c: Coder = try .init(ctx, huff, body[r.at..]);
    const id_bits = if (huff) @max(1, idBits(total)) else idBits(total);
    if (!huff and refagg) try c.contexts(.ids, @as(u64, 2) << id_bits);
    if (refagg) try c.contexts(.gr, refine_contexts[rtemplate]);
    const gb = try ctx.zeroed(if (!huff and !refagg) jbig2.contexts[template] else 0);
    try ctx.spend(gb.len);
    const widths = try ctx.alloc(u32, if (huff and !refagg) n_new else 0);

    var decoded: u32 = 0;
    var height: i64 = 0;
    while (decoded < n_new) {
        try ctx.spend(1);
        if (c.ranOut()) return error.Malformed;
        height += try c.value(.dh, dh);
        if (height < 0) return error.Malformed;
        if (height > jbig2.max_side) return error.TooLarge;
        var width: i64 = 0;
        var total_width: i64 = 0;
        const first = decoded;
        while (true) {
            if (c.ranOut()) return error.Malformed;
            width += try c.int(.dw, dw) orelse break;
            if (decoded == n_new or width < 0) return error.Malformed;
            total_width += width;
            // Only a collective bitmap is as wide as its class.
            if (width > jbig2.max_side or (huff and !refagg and total_width > jbig2.max_side)) return error.TooLarge;
            try ctx.spend(1);
            const sym = &all[input.len + decoded];
            if (refagg) {
                sym.* = try aggregate(&c, .{
                    .w = @intCast(width),
                    .h = @intCast(height),
                    .refine = true,
                    .rtemplate = rtemplate,
                    .rat = rat,
                    .instances = undefined,
                    .symbols = all[0 .. input.len + decoded],
                    .id_bits = id_bits,
                }, agginst);
            } else if (huff) {
                widths[decoded] = @intCast(width);
            } else {
                sym.* = try ctx.bitmap(width, height);
                try ctx.spend((@as(u64, @intCast(width)) + 1) * @as(u64, @intCast(height)));
                jbig2.decodeGeneric(sym, &c.mq, gb, template, false, at, null);
            }
            decoded += 1;
        }
        if (huff and !refagg) try collective(&c, all[input.len..], widths, first, decoded, @intCast(total_width), @intCast(height), bmsize);
    }

    // Which symbols go out: runs, the first of those that don't.
    const exported = try ctx.alloc(Bitmap, n_ex);
    var k: usize = 0;
    var i: u64 = 0;
    var flag = false;
    var runs: u64 = 0;
    while (i < total) : (flag = !flag) {
        runs += 1;
        if (runs > 2 * total + 2) return error.Malformed;
        try ctx.spend(1);
        if (c.ranOut()) return error.Malformed;
        const run = try c.value(.ex, &std_table[0]);
        if (run < 0 or run > total - i) return error.Malformed;
        const len: usize = @intCast(run);
        if (flag) {
            if (len > n_ex - k) return error.Malformed;
            @memcpy(exported[k..][0..len], all[@intCast(i)..][0..len]);
            k += len;
        }
        i += len;
    }
    // 6.5.10: exactly SDNUMEXSYMS go out.
    if (k != n_ex) return error.Malformed;
    return exported;
}

/// A refinement and aggregate coded symbol (6.5.8.2): one earlier symbol
/// refined, or several placed as a text region.
fn aggregate(c: *Coder, p: Text, agginst: *const Table) Error!Bitmap {
    const n = try c.value(.ai, agginst);
    // 0 read as 1, as jbig2dec does.
    if (n > std.math.maxInt(u32)) return error.Malformed;
    if (n > 1) {
        var out = try c.ctx.bitmap(p.w, p.h);
        var q = p;
        q.instances = @intCast(n);
        // Huffman: Table 17's tables, the IDs `id_bits` bits each.
        try decodeText(c, q, &out);
        return out;
    }
    const id: u64 = if (c.huff) try c.bits.read(p.id_bits) else decodeId(&c.mq, c.ids, p.id_bits);
    const rdx = try c.value(.rdx, &std_table[14]);
    const rdy = try c.value(.rdy, &std_table[14]);
    if (id >= p.symbols.len) return error.Malformed;
    const params: Refinement = .{ .w = p.w, .h = p.h, .template = p.rtemplate, .reference = &p.symbols[@intCast(id)], .dx = rdx, .dy = rdy, .at = p.rat };
    if (c.huff) {
        const size = try std_table[0].decode(&c.bits) orelse return error.Malformed;
        var mq: Mq = .init(try c.bits.bytes(@intCast(size)));
        return refine(c.ctx, &mq, c.gr, params);
    }
    return refine(c.ctx, &c.mq, c.gr, params);
}

/// A Huffman height class's collective bitmap (6.5.9): plain rows or
/// MMR, cut into its symbols by their widths.
fn collective(c: *Coder, new: []Bitmap, widths: []const u32, first: u32, end: u32, total_width: u32, height: u32, bmsize: *const Table) Error!void {
    const size = try bmsize.decode(&c.bits) orelse return error.Malformed;
    if (size < 0) return error.Malformed;
    try c.ctx.spend(@as(u64, total_width) * height);
    const bitmap = if (size == 0) blk: {
        const b = try c.ctx.bitmap(total_width, height);
        @memcpy(b.data, try c.bits.bytes(b.data.len));
        break :blk b;
    } else blk: {
        const got = try jbig2.mmrBitmapEnd(c.ctx, try c.bits.bytes(@intCast(size)), total_width, height);
        if (!got[2]) return error.Malformed;
        break :blk got[0];
    };
    var x: i64 = 0;
    for (new[first..end], widths[first..end]) |*sym, w| {
        sym.* = try c.ctx.bitmap(w, height);
        try c.ctx.spend((@as(u64, w) + 1) * height);
        for (0..height) |y| for (0..w) |dx| {
            if (bitmap.get(x + @as(i64, @intCast(dx)), @intCast(y)) == 1) sym.set(dx, y, 1);
        };
        x += w;
    }
}

const testing = std.testing;
const test_jbig2 = @import("test_jbig2.zig");
const Model = test_jbig2.Model;

test "#911: integers (A.2) and symbol IDs (A.3) read back as the encoder wrote them, out of band too" {
    const gpa = testing.allocator;
    const e = try test_jbig2.Arith.create(gpa);
    defer gpa.destroy(e);
    const big = 4436 + (1 << 32) - 1;
    const values = [_]?i64{ 0, 1, -1, 3, 4, -4, 19, 20, 83, 84, 339, 340, 4435, 4436, -4436, big, -big, null, 7, null, -100000 };
    for (values, 0..) |v, i| try e.int(@fromBackingInt(@intCast(i % 13)), v);
    for (0..60) |i| try e.id(@intCast(i % 13), i * 37 % (@as(u64, 1) << @intCast(i % 13)));
    const coded = try e.e.finish();
    defer gpa.free(coded);
    var mq: Mq = .init(coded);
    var ints: Ints = .initFill(@splat(0));
    for (values, 0..) |v, i| try testing.expectEqual(v, decodeInt(&mq, ints.getPtr(@fromBackingInt(@intCast(i % 13)))));
    var ids: [1 << 14]u8 = @splat(0);
    for (0..60) |i| try testing.expectEqual(i * 37 % (@as(u64, 1) << @intCast(i % 13)), decodeId(&mq, &ids, @intCast(i % 13)));
    try testing.expect(!mq.ranOut());
    try testing.expectEqual(0, idBits(1));
    try testing.expectEqual(1, idBits(2));
    try testing.expectEqual(2, idBits(3));
    try testing.expectEqual(16, idBits(1 << 16));
}

fn rowsOf(a: std.mem.Allocator, b: Bitmap) ![]const []const u8 {
    const rows = try a.alloc([]u8, b.h);
    for (rows, 0..) |*row, y| {
        row.* = try a.alloc(u8, b.w);
        for (row.*, 0..) |*c, x| c.* = if (b.get(@intCast(x), @intCast(y)) == 1) '#' else '.';
    }
    return rows;
}

/// `rows` with about one pixel in `n` flipped.
fn noisy(a: std.mem.Allocator, r: std.Random, rows: []const []const u8, n: u32) ![]const []const u8 {
    const out = try a.alloc([]u8, rows.len);
    for (out, rows) |*o, row| {
        o.* = try a.dupe(u8, row);
        for (o.*) |*c| if (r.uintLessThan(u32, n) == 0) {
            c.* = if (c.* == '#') '.' else '#';
        };
    }
    return out;
}

fn crop(a: std.mem.Allocator, rows: []const []const u8, x: usize, y: usize, w: usize, h: usize) ![]const []const u8 {
    const out = try a.alloc([]const u8, h);
    for (out, 0..) |*o, j| o.* = rows[y + j][x..][0..w];
    return out;
}

test "#911: refinement regions refine the page under them or an intermediate region: both templates, adaptive pixels; TPGRON Unsupported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(9111);
    const r = prng.random();
    const page = try test_jbig2.randomRows(a, r, 24, 16, 100);
    // Blank and black stretches, so TPGRON has typical rows.
    for (page[5..9]) |row| @memset(@constCast(row), '.');
    for (page[10..13]) |row| @memset(@constCast(row), '#');
    const under = try crop(a, page, 3, 2, 12, 12);
    const target = try noisy(a, r, under, 9);
    const Case = struct { template: u1, at: [2][2]i8 = .{ .{ -1, -1 }, .{ -1, -1 } } };
    const cases = [_]Case{ .{ .template = 0 }, .{ .template = 1 }, .{ .template = 0, .at = .{ .{ 1, -1 }, .{ -2, 1 } } } };
    for (cases) |c| {
        // Refining the page's pixels, replacing them.
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(24, 16, 0);
        try s.region(.{ .rows = page });
        try s.refinement(.{ .rows = target, .x = 3, .y = 2, .template = c.template, .at = c.at, .reference = try test_jbig2.bitmapOf(a, under) }, &.{});
        try s.segment(49, "", null);
        var want: Model = try .init(a, 24, 16);
        want.put(try test_jbig2.bitmapOf(a, page), 0, 0);
        for (0..12) |y| for (0..12) |x| want.b.set(3 + x, 2 + y, @intFromBool(target[y][x] == '#'));
        try testing.expectEqualSlices(u8, try want.pdf(a), try test_jbig2.decodeAll(a, "", s.out.items, 24, 16));

        // An intermediate region (not drawn), refined into an
        // intermediate refinement, refined again onto the page.
        var t: test_jbig2.Stream = .{ .gpa = a };
        try t.page(24, 16, 0);
        try t.region(.{ .rows = under, .intermediate = true, .template = 2 });
        const second = try noisy(a, r, target, 20);
        try t.refinement(.{ .rows = target, .template = c.template, .at = c.at, .reference = try test_jbig2.bitmapOf(a, under), .intermediate = true }, &.{1});
        try t.refinement(.{ .rows = second, .x = 5, .y = 1, .op = 0, .template = c.template, .at = c.at, .reference = try test_jbig2.bitmapOf(a, target) }, &.{2});
        var w2: Model = try .init(a, 24, 16);
        w2.put(try test_jbig2.bitmapOf(a, second), 5, 1);
        try testing.expectEqualSlices(u8, try w2.pdf(a), try test_jbig2.decodeAll(a, "", t.out.items, 24, 16));
    }
    var tp: test_jbig2.Stream = .{ .gpa = a };
    try tp.page(24, 16, 0);
    try tp.refinement(.{ .rows = target, .tpgron = true, .reference = try test_jbig2.bitmapOf(a, under) }, &.{});
    try testing.expectError(error.Unsupported, test_jbig2.decodeAll(a, "", tp.out.items, 24, 16));
}

/// Symbols for the tests: two height classes, widths stepping both ways.
fn testSymbols(a: std.mem.Allocator, r: std.Random) ![2][]const test_jbig2.Symbol {
    var classes: [2][]test_jbig2.Symbol = undefined;
    const shapes = [2][]const u32{ &.{ 3, 6, 4 }, &.{ 7, 2 } };
    for (&classes, shapes, [_]u32{ 5, 8 }) |*c, widths, h| {
        c.* = try a.alloc(test_jbig2.Symbol, widths.len);
        for (c.*, widths) |*sym, w| sym.* = .{ .rows = try test_jbig2.randomRows(a, r, w, h, 128) };
    }
    return .{ classes[0], classes[1] };
}

/// The symbols a dictionary of `classes` exports, in order.
fn bitmaps(a: std.mem.Allocator, classes: []const test_jbig2.Class) ![]Bitmap {
    var out: std.ArrayList(Bitmap) = .empty;
    for (classes) |c| for (c.symbols) |sym| try out.append(a, try test_jbig2.bitmapOf(a, sym.rows));
    return out.items;
}

/// Where a text region of `p`'s settings puts each symbol (6.4.5 read
/// as where a symbol lands), into `m`.
fn placeAll(a: std.mem.Allocator, m: *Model, p: test_jbig2.Text) !void {
    if (p.default == 1) @memset(m.b.data, 0xff);
    for (p.strips) |st| for (st.items) |it| {
        const sym = if (it.refine) |rf| try test_jbig2.bitmapOf(a, rf.rows) else p.symbols[it.id];
        const t = st.t + it.curt;
        const w: i64 = sym.w;
        const h: i64 = sym.h;
        const x = if (!p.transposed) it.s else if (p.corner & 2 != 0) t - w + 1 else t;
        const y = if (p.transposed) it.s else if (p.corner & 1 != 0) t else t - h + 1;
        m.xor(sym, x, y, p.combop == 2);
    };
    // The region's bits beyond its width were never page pixels.
    for (0..m.b.h) |y| for (m.b.w..m.b.stride * 8) |x| {
        m.b.data[y * m.b.stride + x / 8] &= ~(@as(u8, 0x80) >> @intCast(x % 8));
    };
}

fn testStrips(a: std.mem.Allocator, strips_log: u2) ![]const test_jbig2.Strip {
    const k: i64 = (@as(i64, 1) << strips_log) - 1;
    const one = try a.dupe(test_jbig2.Item, &.{ .{ .id = 0, .s = 1 }, .{ .id = 3, .s = 6, .curt = @min(1, k) }, .{ .id = 2, .s = 20, .curt = @min(3, k) }, .{ .id = 4, .s = 17 } });
    const two = try a.dupe(test_jbig2.Item, &.{ .{ .id = 4, .s = 0 }, .{ .id = 1, .s = 10, .curt = @min(2, k) } });
    return a.dupe(test_jbig2.Strip, &.{ .{ .t = 8, .items = one }, .{ .t = 20, .items = two } });
}

test "#911: text regions place a dictionary's symbols: every corner, transposed, strips, S offsets, XOR over black" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(9112);
    const r = prng.random();
    const sy = try testSymbols(a, r);
    const classes = [_]test_jbig2.Class{ .{ .height = 5, .symbols = sy[0] }, .{ .height = 8, .symbols = sy[1] } };
    const syms = try bitmaps(a, &classes);
    for (0..4) |corner| for ([_]bool{ false, true }) |transposed| for ([_]u2{ 0, 1, 2 }) |strips_log| {
        const p: test_jbig2.Text = .{
            .w = 40,
            .h = 34,
            .strips_log = strips_log,
            .corner = @intCast(corner),
            .transposed = transposed,
            .ds_offset = if (strips_log == 1) -3 else if (strips_log == 2) 5 else 0,
            .combop = if (corner == 3) 2 else 0,
            .default = @intFromBool(corner == 3),
            .first_dt = 2,
            .strips = try testStrips(a, strips_log),
            .symbols = syms,
        };
        for ([_]bool{ false, true }) |global| {
            var g: test_jbig2.Stream = .{ .gpa = a };
            var s: test_jbig2.Stream = .{ .gpa = a };
            // A dictionary in the globals is numbered there, the page's
            // segments after it.
            s.number = if (global) 1 else 0;
            try s.page(40, 34, 0);
            try (if (global) &g else &s).dictionary(.{ .classes = &classes, .template = @intCast(corner) }, &.{});
            try s.textRegion(p, &.{if (global) 0 else 1});
            var want: Model = try .init(a, 40, 34);
            try placeAll(a, &want, p);
            try testing.expectEqualSlices(u8, try want.pdf(a), try test_jbig2.decodeAll(a, g.out.items, s.out.items, 40, 34));
        }
    };
}

test "#911: Huffman dictionaries and text regions: plain and MMR collective bitmaps, symbol ID codes, custom tables, refined instances" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(9113);
    const r = prng.random();
    const sy = try testSymbols(a, r);
    const classes = [_]test_jbig2.Class{ .{ .height = 5, .symbols = sy[0] }, .{ .height = 8, .symbols = sy[1] } };
    const syms = try bitmaps(a, &classes);
    // A table for DS (B.2): -8 to 23 in four ranges, the lower and upper
    // lines and out of band.
    const ds: test_jbig2.TableSpec = .{ .oob = true, .ps = 3, .rs = 2, .low = -8, .high = 24, .prefs = &.{ 2, 2, 3, 3 }, .ranges = &.{ 3, 3, 3, 3 }, .lower = 3, .upper = 4, .oob_pref = 4 };
    const ds_lines = try ds.lines(a);
    var strips = try a.dupe(test_jbig2.Strip, try testStrips(a, 1));
    // A refined instance: larger, moved.
    var items = try a.dupe(test_jbig2.Item, strips[1].items);
    items[1].refine = .{ .rows = try noisy(a, r, try test_jbig2.randomRows(a, r, 8, 7, 120), 5), .rdx = 1, .rdy = -1 };
    strips[1].items = items;
    for ([_]bool{ false, true }) |mmr| for ([_]bool{ false, true }) |custom| for ([_]bool{ false, true }) |refined| {
        var p: test_jbig2.Text = .{
            .w = 40,
            .h = 34,
            .huff = true,
            .refine = refined,
            .strips_log = 1,
            .corner = 2,
            .first_dt = 2,
            .strips = if (refined) strips else try testStrips(a, 1),
            .symbols = syms,
            .code_lengths = &.{ 2, 3, 2, 3, 2 },
            .rtemplate = 1,
        };
        p.sel[0] = 1; // FS B.7
        p.sel[2] = 2; // DT B.13
        p.sel[3] = 1; // RDW B.15
        if (custom) {
            p.sel[1] = 3;
            p.custom[1] = ds_lines;
        }
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(40, 34, 0);
        try s.dictionary(.{ .classes = &classes, .huff = true, .mmr = mmr, .sel = .{ 1, 1, 0, 0 } }, &.{});
        try s.table(ds);
        try s.textRegion(p, if (custom) &.{ 1, 2 } else &.{1});
        var want: Model = try .init(a, 40, 34);
        try placeAll(a, &want, p);
        try testing.expectEqualSlices(u8, try want.pdf(a), try test_jbig2.decodeAll(a, "", s.out.items, 40, 34));
    };
}

test "#911: refinement and aggregate symbols, exporting some of the symbols a dictionary was given, arithmetic and Huffman" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(9114);
    const r = prng.random();
    const base = [_]test_jbig2.Symbol{
        .{ .rows = try test_jbig2.randomRows(a, r, 4, 6, 128) },
        .{ .rows = try test_jbig2.randomRows(a, r, 5, 6, 128) },
        .{ .rows = try test_jbig2.randomRows(a, r, 3, 6, 128) },
    };
    const first = [_]test_jbig2.Class{.{ .height = 6, .symbols = &base }};
    const input = try bitmaps(a, &first);
    // A: input 0 refined, a column wider, moved down a row. B: input 1
    // and 2 side by side, the second refined.
    const a_rows = try noisy(a, r, try crop(a, try padded(a, base[0].rows, 5, 7, 0, 1), 0, 0, 5, 7), 6);
    const agg_items = [_]test_jbig2.Item{ .{ .id = 1, .s = 0 }, .{ .id = 2, .s = 6, .refine = .{ .rows = try noisy(a, r, base[2].rows, 5) } } };
    const agg_strips = [_]test_jbig2.Strip{.{ .t = 0, .items = &agg_items }};
    var agg: Model = try .init(a, 9, 7);
    try placeAll(a, &agg, .{ .w = 9, .h = 7, .refine = true, .strips = &agg_strips, .symbols = input });
    const new = [_]test_jbig2.Symbol{
        .{ .rows = a_rows, .ref = .{ .id = 0, .dx = 0, .dy = 1 } },
        .{ .rows = try rowsOf(a, agg.b), .strips = &agg_strips },
    };
    const second = [_]test_jbig2.Class{.{ .height = 7, .symbols = &new }};
    const exports = [_]bool{ true, false, true, true, true };
    const out = [_]Bitmap{ input[0], input[2], try test_jbig2.bitmapOf(a, a_rows), agg.b };
    for ([_]bool{ false, true }) |huff| for ([_]u1{ 0, 1 }) |rtemplate| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(30, 20, 0);
        try s.dictionary(.{ .classes = &first, .huff = huff, .sel = .{ 1, 1, 0, 0 } }, &.{});
        try s.dictionary(.{ .classes = &second, .huff = huff, .refagg = true, .rtemplate = rtemplate, .rat = .{ .{ -1, -1 }, .{ 1, 1 } }, .input = input, .exports = &exports }, &.{1});
        const items = [_]test_jbig2.Item{ .{ .id = 0, .s = 0 }, .{ .id = 1, .s = 5 }, .{ .id = 2, .s = 9 }, .{ .id = 3, .s = 15 } };
        const p: test_jbig2.Text = .{ .w = 30, .h = 20, .huff = huff, .first_dt = 1, .strips = &.{.{ .t = 3, .items = &items }}, .symbols = &out, .code_lengths = &.{ 2, 2, 2, 2 } };
        try s.textRegion(p, &.{2});
        var want: Model = try .init(a, 30, 20);
        try placeAll(a, &want, p);
        try testing.expectEqualSlices(u8, try want.pdf(a), try test_jbig2.decodeAll(a, "", s.out.items, 30, 20));
    };
}

/// `rows` in a `w` × `h` frame, moved by (dx, dy).
fn padded(a: std.mem.Allocator, rows: []const []const u8, w: usize, h: usize, dx: usize, dy: usize) ![]const []const u8 {
    const out = try a.alloc([]u8, h);
    for (out, 0..) |*o, y| {
        o.* = try a.alloc(u8, w);
        @memset(o.*, '.');
        if (y >= dy and y - dy < rows.len) for (rows[y - dy], 0..) |c, x| if (x + dx < w) {
            o.*[x + dx] = c;
        };
    }
    return out;
}

/// A stream of every kind of segment #911 reads, small.
fn everything(a: std.mem.Allocator, seed: u64) ![]const u8 {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const sy = try testSymbols(a, r);
    const classes = [_]test_jbig2.Class{ .{ .height = 5, .symbols = sy[0] }, .{ .height = 8, .symbols = sy[1] } };
    const syms = try bitmaps(a, &classes);
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(32, 0xffffffff, 0);
    try s.dictionary(.{ .classes = &classes }, &.{});
    try s.dictionary(.{ .classes = &classes, .huff = true, .mmr = true, .sel = .{ 1, 1, 0, 0 } }, &.{});
    const ds: test_jbig2.TableSpec = .{ .oob = true, .ps = 3, .rs = 2, .low = -8, .high = 24, .prefs = &.{ 2, 2, 3, 3 }, .ranges = &.{ 3, 3, 3, 3 }, .lower = 3, .upper = 4, .oob_pref = 4 };
    try s.table(ds);
    var strips = try a.dupe(test_jbig2.Strip, try testStrips(a, 1));
    var items = try a.dupe(test_jbig2.Item, strips[1].items);
    items[1].refine = .{ .rows = try test_jbig2.randomRows(a, r, 6, 7, 120), .rdx = 1 };
    strips[1].items = items;
    try s.textRegion(.{ .w = 32, .h = 30, .refine = true, .strips_log = 1, .first_dt = 2, .strips = strips, .symbols = syms }, &.{1});
    var huff: test_jbig2.Text = .{ .w = 32, .h = 30, .huff = true, .strips_log = 1, .corner = 3, .transposed = true, .first_dt = 2, .strips = try testStrips(a, 1), .symbols = syms, .code_lengths = &.{ 2, 3, 2, 3, 2 }, .op = 2 };
    huff.sel[1] = 3;
    huff.custom[1] = try ds.lines(a);
    try s.textRegion(huff, &.{ 2, 3 });
    const page_rows = try test_jbig2.randomRows(a, r, 10, 6, 128);
    try s.refinement(.{ .rows = page_rows, .x = 2, .y = 3, .reference = try test_jbig2.bitmapOf(a, page_rows) }, &.{});
    const pats = try a.alloc([]const []const u8, 3);
    for (pats) |*p| p.* = try test_jbig2.randomRows(a, r, 3, 3, 128);
    try s.patternDictionary(.{ .w = 3, .h = 3, .patterns = pats });
    const gray = [_][]const u32{ &.{ 0, 1, 2, 1 }, &.{ 2, 2, 0, 1 }, &.{ 1, 0, 0, 2 } };
    try s.halftone(.{ .w = 14, .h = 12, .x = 4, .y = 20, .gw = 4, .gh = 3, .rx = 3 * 256, .ry = 256, .skip = true, .gray = &gray, .patterns = 3, .pw = 3, .ph = 3 }, &.{7});
    try s.endOfStripe(33);
    try s.segment(49, "", null);
    return s.out.items;
}

test "#911: every prefix and byte flips of a stream of every kind: an error or an image, never a crash; out of memory leaks nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try everything(a, 9116);
    // The whole decodes.
    _ = try test_jbig2.decodeAll(a, "", data, 32, 34);
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    for (0..data.len) |n| {
        _ = scratch.reset(.retain_capacity);
        _ = test_jbig2.decodeAll(scratch.allocator(), "", data[0..n], 32, 34) catch {};
    }
    const flipped = try a.dupe(u8, data);
    for (0..flipped.len) |i| for ([_]u8{ 0x01, 0x10, 0x80, 0xff }) |x| {
        _ = scratch.reset(.retain_capacity);
        flipped[i] ^= x;
        _ = test_jbig2.decodeAll(scratch.allocator(), "", flipped, 32, 34) catch {};
        flipped[i] ^= x;
    };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, bytes: []const u8) !void {
            var ar: std.heap.ArenaAllocator = .init(gpa);
            defer ar.deinit();
            _ = try test_jbig2.decodeAll(ar.allocator(), "", bytes, 32, 34);
        }
    }.run, .{data});
}

test "#911: bombs: symbol, instance, pattern and grid counts, sizes and refinements held to the budget and the work, before memory" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = [_]test_jbig2.Class{.{ .height = 1, .symbols = &.{.{ .rows = &.{"#"} }} }};
    // More symbols than `max_symbols`, and a few bytes claiming 60,000.
    for ([_]u32{ jbig2.max_symbols + 1, 60000 }) |n| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(8, 8, 0);
        try s.dictionary(.{ .classes = &one, .n_new = n, .n_ex = 1 }, &.{});
        try testing.expectError(if (n > jbig2.max_symbols) error.TooLarge else error.Malformed, test_jbig2.decodeAll(a, "", s.out.items, 8, 8));
    }
    // More exported than there are.
    var ex: test_jbig2.Stream = .{ .gpa = a };
    try ex.page(8, 8, 0);
    try ex.dictionary(.{ .classes = &one, .n_ex = 2 }, &.{});
    try testing.expectError(error.Malformed, test_jbig2.decodeAll(a, "", ex.out.items, 8, 8));
    // A text region claiming 2^32 - 1 instances of a big symbol over a
    // few bytes: what it placed, quickly; its size past the budget.
    var prng: std.Random.DefaultPrng = .init(9117);
    const big = try test_jbig2.randomRows(a, prng.random(), 200, 200, 255);
    const bigc = [_]test_jbig2.Class{.{ .height = 200, .symbols = &.{.{ .rows = big }} }};
    const bigs = [_]Bitmap{try test_jbig2.bitmapOf(a, big)};
    var items: [200]test_jbig2.Item = undefined;
    for (&items, 0..) |*it, i| it.* = .{ .id = 0, .s = @intCast(i % 3) };
    for ([_]u8{ 64, 200 }) |n| {
        var many: test_jbig2.Stream = .{ .gpa = a };
        try many.page(256, 256, 0);
        try many.dictionary(.{ .classes = &bigc }, &.{});
        try many.textRegion(.{ .w = 256, .h = 256, .strips = &.{.{ .t = 0, .items = items[0..n] }}, .symbols = &bigs }, &.{1});
        if (n == 64) {
            // 64 placed, then 2^32 - 1 claimed: what was placed.
            const count_at = std.mem.lastIndexOf(u8, many.out.items, &.{ 0, 0, 0, 64 }).?;
            @memcpy(many.out.items[count_at..][0..4], &[4]u8{ 0xff, 0xff, 0xff, 0xff });
            var want: Model = try .init(a, 256, 256);
            for (0..3) |x| want.put(bigs[0], @intCast(x), 0);
            try testing.expectEqualSlices(u8, try want.pdf(a), try test_jbig2.decodeAll(a, "", many.out.items, 256, 256));
        } else {
            // 200 × 40,000 pixels: past 4 × 2^20 of work.
            try testing.expectError(error.TooLarge, test_jbig2.decodeAll(a, "", many.out.items, 256, 256));
        }
    }
    var budget: usize = undefined;
    var huge: test_jbig2.Stream = .{ .gpa = a };
    try huge.page(8, 8, 0);
    try huge.dictionary(.{ .classes = &one }, &.{});
    try huge.textRegion(.{ .w = 1 << 20, .h = 1 << 20, .strips = &.{}, .symbols = &.{} }, &.{1});
    budget = 1 << 20;
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", huge.out.items, 8, 8, &budget));
    // Patterns: 2^32 of them; a grid of 2^20 × 2^20 cells.
    var pd: test_jbig2.Stream = .{ .gpa = a };
    try pd.page(8, 8, 0);
    const pd_at = pd.out.items.len + 11 + 3; // past the header, flags and sizes
    try pd.patternDictionary(.{ .w = 1, .h = 1, .patterns = &.{&.{"#"}} });
    std.mem.writeInt(u32, pd.out.items[pd_at..][0..4], 0xffffffff, .big);
    try testing.expectError(error.TooLarge, test_jbig2.decodeAll(a, "", pd.out.items, 8, 8));
    var grid: test_jbig2.Stream = .{ .gpa = a };
    try grid.page(8, 8, 0);
    try grid.patternDictionary(.{ .w = 1, .h = 1, .patterns = &.{ &.{"#"}, &.{"."} } });
    const at = grid.out.items.len + 12 + 17 + 1; // past the header, region info and flags
    try grid.halftone(.{ .w = 8, .h = 8, .gw = 1, .gh = 1, .gray = &.{&.{0}}, .patterns = 2, .pw = 1, .ph = 1 }, &.{1});
    std.mem.writeInt(u32, grid.out.items[at..][0..4], 1 << 20, .big);
    std.mem.writeInt(u32, grid.out.items[at + 4 ..][0..4], 1 << 20, .big);
    try testing.expectError(error.TooLarge, test_jbig2.decodeAll(a, "", grid.out.items, 8, 8));
}

test "#911: a refined instance's size past max_side or negative is Malformed, near 2^32 too, arithmetic and Huffman" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sym = try test_jbig2.bitmapOf(a, &.{"#"});
    for ([_]struct { i64, ?Error }{ .{ jbig2.max_side, error.Malformed }, .{ -2, error.Malformed }, .{ 1, null } }) |c| {
        var w: test_jbig2.BitWriter = .{ .gpa = a };
        for ([_]i64{ c[0], 0, 0, 0 }) |v| try test_jbig2.huffPut(&w, huffman.standard[14].lines, v);
        try test_jbig2.huffPut(&w, huffman.standard[0].lines, 0);
        var budget: usize = 1 << 26;
        var cx: Ctx = .{ .a = a, .budget = &budget, .max_work = 1 << 30 };
        var coder: Coder = try .init(&cx, true, w.out.items);
        try coder.contexts(.gr, refine_contexts[0]);
        const got = refineInstance(&coder, &sym, .{ .w = 8, .h = 8, .refine = true, .instances = 1, .symbols = &.{sym}, .id_bits = 0 });
        if (c[1]) |e| try testing.expectError(e, got) else _ = try got;
    }
    // A custom RSIZE table's negative size.
    const spec: test_jbig2.TableSpec = .{ .ps = 2, .rs = 2, .low = -4, .high = 4, .prefs = &.{ 2, 2 }, .ranges = &.{ 2, 2 }, .lower = 2, .upper = 2 };
    const lines = try spec.lines(a);
    var w: test_jbig2.BitWriter = .{ .gpa = a };
    for (0..4) |_| try test_jbig2.huffPut(&w, huffman.standard[14].lines, 0);
    try test_jbig2.huffPut(&w, lines, -3);
    var budget: usize = 1 << 26;
    var cx: Ctx = .{ .a = a, .budget = &budget, .max_work = 1 << 30 };
    var coder: Coder = try .init(&cx, true, w.out.items);
    try coder.contexts(.gr, refine_contexts[0]);
    var order: [4]u32 = undefined;
    const rsize = huffman.table(lines, &order);
    try testing.expectError(error.Malformed, refineInstance(&coder, &sym, .{ .w = 8, .h = 8, .refine = true, .instances = 1, .symbols = &.{sym}, .id_bits = 0, .tables = .{ .rsize = &rsize } }));
    // A width or height change near 2^32: arithmetic (A.2 reaches
    // 2^32 + 4435), and Huffman through a custom table's upper range.
    for ([_]bool{ false, true }) |tall| {
        const e = try test_jbig2.Arith.create(a);
        for ([_]i64{ if (tall) 0 else 1 << 32, if (tall) 1 << 32 else 0, 0, 0 }, [_]Int{ .rdw, .rdh, .rdx, .rdy }) |v, which| try e.int(which, v);
        var ab: usize = 1 << 26;
        var acx: Ctx = .{ .a = a, .budget = &ab, .max_work = 1 << 30 };
        var ac: Coder = try .init(&acx, false, try e.e.finish());
        try ac.contexts(.gr, refine_contexts[0]);
        try testing.expectError(error.Malformed, refineInstance(&ac, &sym, .{ .w = 8, .h = 8, .refine = true, .instances = 1, .symbols = &.{sym}, .id_bits = 0 }));
        var hw: test_jbig2.BitWriter = .{ .gpa = a };
        try test_jbig2.huffPut(&hw, lines, if (tall) 0 else 1 << 32);
        try test_jbig2.huffPut(&hw, lines, if (tall) 1 << 32 else 0);
        for (0..2) |_| try test_jbig2.huffPut(&hw, huffman.standard[14].lines, 0);
        var hb: usize = 1 << 26;
        var hcx: Ctx = .{ .a = a, .budget = &hb, .max_work = 1 << 30 };
        var hc: Coder = try .init(&hcx, true, hw.out.items);
        try hc.contexts(.gr, refine_contexts[0]);
        const big = huffman.table(lines, &order);
        try testing.expectError(error.Malformed, refineInstance(&hc, &sym, .{ .w = 8, .h = 8, .refine = true, .instances = 1, .symbols = &.{sym}, .id_bits = 0, .tables = .{ .rdw = &big, .rdh = &big } }));
    }
}

test "#911 review: a text region keeps what it placed before a refined instance past max_side" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sym = try test_jbig2.bitmapOf(a, &.{"#"});
    const wide_row = try a.alloc(u8, jbig2.max_side + 1);
    @memset(wide_row, '.');
    const items = [_]test_jbig2.Item{ .{ .id = 0, .s = 0 }, .{ .id = 0, .s = 2, .refine = .{ .rows = &.{wide_row} } } };
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(8, 8, 0);
    try s.dictionary(.{ .classes = &.{.{ .height = 1, .symbols = &.{.{ .rows = &.{"#"} }} }} }, &.{});
    try s.textRegion(.{ .w = 8, .h = 8, .refine = true, .strips = &.{.{ .t = 0, .items = &items }}, .symbols = &.{sym} }, &.{1});
    var want: Model = try .init(a, 8, 8);
    want.put(sym, 0, 0);
    try testing.expectEqualSlices(u8, try want.pdf(a), try test_jbig2.decodeAll(a, "", s.out.items, 8, 8));
}

test "#911 review: zero-width symbols of a tall height class cost their rows: generic, collective and refined" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash = try test_jbig2.bitmapOf(a, &.{"#"});
    const flat: [5]test_jbig2.Symbol = @splat(.{ .width = 0 });
    const refs: [5]test_jbig2.Symbol = @splat(.{ .width = 0, .ref = .{ .id = 0 } });
    for ([_]test_jbig2.Dictionary{
        .{ .classes = &.{.{ .height = jbig2.max_side, .symbols = &flat }} },
        .{ .huff = true, .classes = &.{.{ .height = jbig2.max_side, .symbols = &flat }} },
        .{ .refagg = true, .input = &.{hash}, .exports = &.{ false, true, true, true, true, true }, .classes = &.{.{ .height = jbig2.max_side, .symbols = &refs }} },
    }) |d| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(8, 8, 0);
        try s.dictionary(.{ .classes = &.{.{ .height = 1, .symbols = &.{.{ .rows = &.{"#"} }} }} }, &.{});
        try s.dictionary(d, if (d.refagg) &.{1} else &.{});
        try testing.expectError(error.TooLarge, test_jbig2.decodeAll(a, "", s.out.items, 8, 8));
    }
}

test "#911 review: only a Huffman collective bitmap's height class is held to max_side across" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const half = try a.alloc(u8, jbig2.max_side / 2 + 1);
    @memset(half, '.');
    const syms = [_]test_jbig2.Symbol{ .{ .rows = &.{half} }, .{ .rows = &.{half} } };
    const refs = [_]test_jbig2.Symbol{ .{ .rows = &.{half}, .ref = .{ .id = 0 } }, .{ .rows = &.{half}, .ref = .{ .id = 0 } } };
    const hash = try test_jbig2.bitmapOf(a, &.{"#"});
    for ([_]bool{ false, true }) |huff| for ([_]bool{ false, true }) |refagg| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(8, 8, 0);
        try s.dictionary(.{ .classes = &.{.{ .height = 1, .symbols = &.{.{ .rows = &.{"#"} }} }} }, &.{});
        try s.dictionary(if (refagg) .{ .huff = huff, .refagg = true, .input = &.{hash}, .classes = &.{.{ .height = 1, .symbols = &refs }} } else .{ .huff = huff, .classes = &.{.{ .height = 1, .symbols = &syms }} }, if (refagg) &.{1} else &.{});
        const got = test_jbig2.decodeAll(a, "", s.out.items, 8, 8);
        if (huff and !refagg) try testing.expectError(error.TooLarge, got) else _ = try got;
    };
}

test "#911 review: a dictionary exporting fewer symbols than it says is Malformed (6.5.10)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(8, 8, 0);
    try s.dictionary(.{ .classes = &.{.{ .height = 1, .symbols = &.{ .{ .rows = &.{"#"} }, .{ .rows = &.{"##"} } } }}, .exports = &.{ true, false }, .n_ex = 2 }, &.{});
    try testing.expectError(error.Malformed, test_jbig2.decodeAll(a, "", s.out.items, 8, 8));
}

test "#996 review: a Huffman dictionary's MMR collective bitmap ending before its rows is Malformed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // #997 review: 0 rows, the EOFB alone.
    for ([_]?usize{ null, 1, 0 }) |rows| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(8, 8, 0);
        try s.dictionary(.{ .classes = &.{.{ .height = 2, .symbols = &.{ .{ .rows = &.{ "#.", ".#" } }, .{ .rows = &.{ "##.", "..#" } } } }}, .huff = true, .mmr = true, .mmr_rows = rows }, &.{});
        const got = test_jbig2.decodeAll(a, "", s.out.items, 8, 8);
        if (rows == null) _ = try got else try testing.expectError(error.Malformed, got);
    }
}

test "#996 review: an immediate refinement of the page replaces its pixels when regions may not override the page's operator (7.4.8.5)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const black = [_][]const u8{ "##", "##" };
    const target = [_][]const u8{ ".#", "#." };
    // A black page, OR its operator, refinements in it, not overridden.
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.pageWith(2, 2, 0x06);
    try s.refinement(.{ .rows = &target, .op = 4, .reference = try test_jbig2.bitmapOf(a, &black) }, &.{});
    try s.segment(49, "", null);
    var want: Model = try .init(a, 2, 2);
    want.put(try test_jbig2.bitmapOf(a, &target), 0, 0);
    try testing.expectEqualSlices(u8, try want.pdf(a), try test_jbig2.decodeAll(a, "", s.out.items, 2, 2));
    // A generic region on it still takes the page's OR, so does a
    // refinement of an intermediate region.
    var all: Model = try .init(a, 2, 2);
    all.put(try test_jbig2.bitmapOf(a, &black), 0, 0);
    var t: test_jbig2.Stream = .{ .gpa = a };
    try t.pageWith(2, 2, 0x06);
    try t.region(.{ .rows = &target, .op = 4 });
    try testing.expectEqualSlices(u8, try all.pdf(a), try test_jbig2.decodeAll(a, "", t.out.items, 2, 2));
    var u: test_jbig2.Stream = .{ .gpa = a };
    try u.pageWith(2, 2, 0x06);
    try u.region(.{ .rows = &target, .intermediate = true });
    try u.refinement(.{ .rows = &target, .op = 4, .reference = try test_jbig2.bitmapOf(a, &target) }, &.{1});
    try testing.expectEqualSlices(u8, try all.pdf(a), try test_jbig2.decodeAll(a, "", u.out.items, 2, 2));
}

test "#911 review: a dictionary's generic contexts count as work" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 60 dictionaries of template 0: 60 × 2^16 contexts, past 4 × 2^20.
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(8, 8, 0);
    for (0..60) |_| try s.dictionary(.{ .classes = &.{.{ .height = 1, .symbols = &.{.{ .rows = &.{"#"} }} }} }, &.{});
    try testing.expectError(error.TooLarge, test_jbig2.decodeAll(a, "", s.out.items, 8, 8));
}

/// A fixture: its globals and embedded stream, its size.
const Fixture = struct { name: []const u8, globals: []const u8, data: []const u8, w: u32, h: u32 };

/// The fixtures `testdata/jbig2/` holds, written by the test encoder.
fn fixtures(a: std.mem.Allocator) ![]const Fixture {
    var out: std.ArrayList(Fixture) = .empty;
    var prng: std.Random.DefaultPrng = .init(9118);
    const r = prng.random();
    const sy = try testSymbols(a, r);
    const classes = [_]test_jbig2.Class{ .{ .height = 5, .symbols = sy[0] }, .{ .height = 8, .symbols = sy[1] } };
    const syms = try bitmaps(a, &classes);
    var strips = try a.dupe(test_jbig2.Strip, try testStrips(a, 1));
    var items = try a.dupe(test_jbig2.Item, strips[1].items);
    items[1].refine = .{ .rows = try noisy(a, r, try test_jbig2.randomRows(a, r, 8, 7, 120), 5), .rdx = 1, .rdy = -1 };
    items[0].refine = .{ .rows = try noisy(a, r, try test_jbig2.bitmapRows(a, syms[4]), 6) };
    strips[1].items = items;
    {
        // Arithmetic: refined instances, two strips a strip, the bottom
        // left corner, an S offset.
        var g: test_jbig2.Stream = .{ .gpa = a };
        try g.dictionary(.{ .classes = &classes }, &.{});
        var s: test_jbig2.Stream = .{ .gpa = a, .number = 1 };
        try s.page(40, 34, 0);
        for ([_]u1{ 0, 1 }) |rt| try s.textRegion(.{ .w = 40, .h = 34, .refine = true, .rtemplate = rt, .rat = .{ .{ -1, -1 }, .{ -1, 1 } }, .strips_log = 1, .corner = 0, .ds_offset = -2, .first_dt = 2, .strips = strips, .symbols = syms, .y = 0, .combop = @as(u2, rt) * 2, .x = @as(u32, rt) * 3 }, &.{0});
        try out.append(a, .{ .name = "text", .globals = g.out.items, .data = s.out.items, .w = 40, .h = 34 });
    }
    {
        // Transposed, the top right corner, four strips a strip, XOR.
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(40, 34, 0);
        try s.dictionary(.{ .classes = &classes, .template = 1, .at = .{ .{ 2, -1 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } } }, &.{});
        try s.textRegion(.{ .w = 40, .h = 34, .strips_log = 2, .corner = 3, .transposed = true, .combop = 2, .first_dt = 1, .strips = try testStrips(a, 2), .symbols = syms }, &.{1});
        try out.append(a, .{ .name = "transposed", .globals = "", .data = s.out.items, .w = 40, .h = 34 });
    }
    {
        // Huffman: an MMR collective bitmap, symbol ID codes, a custom
        // DS table, refined instances.
        const ds: test_jbig2.TableSpec = .{ .oob = true, .ps = 3, .rs = 2, .low = -8, .high = 24, .prefs = &.{ 2, 2, 3, 3 }, .ranges = &.{ 3, 3, 3, 3 }, .lower = 3, .upper = 4, .oob_pref = 4 };
        var p: test_jbig2.Text = .{ .w = 40, .h = 34, .huff = true, .refine = true, .rtemplate = 1, .strips_log = 1, .corner = 2, .first_dt = 2, .strips = strips, .symbols = syms, .code_lengths = &.{ 2, 3, 2, 3, 2 } };
        p.sel = .{ 1, 3, 2, 1, 0, 0, 1, 0 };
        p.custom[1] = try ds.lines(a);
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(40, 34, 0);
        try s.dictionary(.{ .classes = &classes, .huff = true, .mmr = true, .sel = .{ 1, 1, 0, 0 } }, &.{});
        try s.table(ds);
        try s.textRegion(p, &.{ 1, 2 });
        try out.append(a, .{ .name = "huffman", .globals = "", .data = s.out.items, .w = 40, .h = 34 });
    }
    for ([_]bool{ false, true }) |huff| {
        // Refinement and aggregate symbols.
        const base = [_]test_jbig2.Symbol{
            .{ .rows = try test_jbig2.randomRows(a, r, 4, 6, 128) },
            .{ .rows = try test_jbig2.randomRows(a, r, 5, 6, 128) },
            .{ .rows = try test_jbig2.randomRows(a, r, 3, 6, 128) },
        };
        const first = try a.dupe(test_jbig2.Class, &.{.{ .height = 6, .symbols = try a.dupe(test_jbig2.Symbol, &base) }});
        const input = try bitmaps(a, first);
        const a_rows = try noisy(a, r, try padded(a, base[0].rows, 5, 7, 0, 1), 6);
        const agg_items = try a.dupe(test_jbig2.Item, &.{ .{ .id = 1, .s = 0 }, .{ .id = 2, .s = 6, .refine = .{ .rows = try noisy(a, r, base[2].rows, 5) } } });
        const agg_strips = try a.dupe(test_jbig2.Strip, &.{.{ .t = 0, .items = agg_items }});
        var agg: Model = try .init(a, 9, 7);
        try placeAll(a, &agg, .{ .w = 9, .h = 7, .refine = true, .strips = agg_strips, .symbols = input });
        const new = try a.dupe(test_jbig2.Symbol, &.{
            .{ .rows = a_rows, .ref = .{ .id = 0, .dx = 0, .dy = 1 } },
            .{ .rows = try rowsOf(a, agg.b), .strips = agg_strips },
        });
        const second = try a.dupe(test_jbig2.Class, &.{.{ .height = 7, .symbols = new }});
        const exports = try a.dupe(bool, &.{ true, false, true, true, true });
        const outs = try a.dupe(Bitmap, &.{ input[0], input[2], try test_jbig2.bitmapOf(a, a_rows), agg.b });
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(30, 20, 0);
        try s.dictionary(.{ .classes = first, .huff = huff, .sel = .{ 1, 1, 0, 0 } }, &.{});
        try s.dictionary(.{ .classes = second, .huff = huff, .refagg = true, .rtemplate = @intFromBool(huff), .rat = .{ .{ -1, -1 }, .{ -1, -1 } }, .input = input, .exports = exports }, &.{1});
        const its = try a.dupe(test_jbig2.Item, &.{ .{ .id = 0, .s = 0 }, .{ .id = 1, .s = 5 }, .{ .id = 2, .s = 9 }, .{ .id = 3, .s = 15 } });
        try s.textRegion(.{ .w = 30, .h = 20, .huff = huff, .first_dt = 1, .strips = try a.dupe(test_jbig2.Strip, &.{.{ .t = 3, .items = its }}), .symbols = outs, .code_lengths = &.{ 2, 2, 2, 2 } }, &.{2});
        try out.append(a, .{ .name = if (huff) "refagg_huffman" else "refagg", .globals = "", .data = s.out.items, .w = 30, .h = 20 });
    }
    {
        // Refinement regions over the page, both templates.
        const page = try test_jbig2.randomRows(a, r, 32, 24, 100);
        for (page[8..12]) |row| @memset(@constCast(row), '.');
        for (page[14..17]) |row| @memset(@constCast(row), '#');
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(32, 24, 0);
        try s.region(.{ .rows = page });
        const one = try crop(a, page, 2, 2, 12, 18);
        try s.refinement(.{ .rows = try noisy(a, r, one, 9), .x = 2, .y = 2, .at = .{ .{ 1, -1 }, .{ -1, 1 } }, .reference = try test_jbig2.bitmapOf(a, one) }, &.{});
        const two = try crop(a, page, 17, 3, 13, 18);
        try s.refinement(.{ .rows = try noisy(a, r, two, 9), .x = 17, .y = 3, .template = 1, .reference = try test_jbig2.bitmapOf(a, two) }, &.{});
        try out.append(a, .{ .name = "refine", .globals = "", .data = s.out.items, .w = 32, .h = 24 });
    }
    for ([_]bool{ false, true }) |mmr| {
        // Halftones: a turned grid, skipped cells; MMR planes.
        const pats = try a.alloc([]const []const u8, 5);
        for (pats) |*p| p.* = try test_jbig2.randomRows(a, r, 4, 3, 128);
        const gray = try a.alloc([]const u32, 6);
        for (gray) |*row| {
            const g = try a.alloc(u32, 8);
            for (g) |*v| v.* = r.uintLessThan(u32, 5);
            row.* = g;
        }
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(36, 28, 0);
        try s.patternDictionary(.{ .w = 4, .h = 3, .patterns = pats, .mmr = mmr });
        try s.halftone(.{ .w = 36, .h = 28, .mmr = mmr, .template = if (mmr) 0 else 1, .skip = !mmr, .gw = 8, .gh = 6, .gx = if (mmr) 0 else 8 * 256, .gy = if (mmr) 0 else -2 * 256, .rx = if (mmr) 4 * 256 else 3 * 256 + 128, .ry = if (mmr) 0 else 2 * 256, .gray = gray, .patterns = 5, .pw = 4, .ph = 3 }, &.{1});
        try out.append(a, .{ .name = if (mmr) "halftone_mmr" else "halftone", .globals = "", .data = s.out.items, .w = 36, .h = 28 });
    }
    return out.items;
}

/// A PDF of one page showing `f` at its size, 72 to the inch.
fn fixturePdf(a: std.mem.Allocator, f: Fixture) ![]u8 {
    const test_pdf = @import("test_pdf.zig");
    const content = try std.fmt.allocPrint(a, "q {d} 0 0 {d} 0 0 cm /Im Do Q", .{ f.w, f.h });
    return test_pdf.build(a, .{ .objects = &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        try std.fmt.allocPrint(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {d} {d}] /Resources << /XObject << /Im 4 0 R >> >> /Contents 5 0 R >>", .{ f.w, f.h }),
        try std.fmt.allocPrint(a, "<< /Type /XObject /Subtype /Image /Width {d} /Height {d} /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /JBIG2Decode /DecodeParms << /JBIG2Globals 6 0 R >> /Length {d} >>\nstream\n{s}\nendstream", .{ f.w, f.h, f.data.len, f.data }),
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ content.len, content }),
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ f.globals.len, f.globals }),
    } });
}

test "#911: the fixtures: written by the test encoder, decoded as poppler and Ghostscript decode them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try fixtures(a);
    // ZUI_JBIG2_FIXTURES=<dir>: write them there (SOURCE.txt says how
    // they were checked).
    if (std.process.Environ.getAlloc(testing.environ, a, "ZUI_JBIG2_FIXTURES") catch null) |dir_path| {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(testing.io, dir_path, .{});
        defer dir.close(testing.io);
        for (all) |f| {
            try dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.pdf", .{f.name}), .data = try fixturePdf(a, f) });
            try dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.jb2", .{f.name}), .data = f.data });
            if (f.globals.len > 0) try dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.glob", .{f.name}), .data = f.globals });
            // zui's decode, as a PBM (1 black).
            const got = try test_jbig2.decodeAll(a, f.globals, f.data, f.w, f.h);
            for (got) |*b| b.* = ~b.*;
            try dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.zui.pbm", .{f.name}), .data = try std.mem.concat(a, u8, &.{ try std.fmt.allocPrint(a, "P4\n{d} {d}\n", .{ f.w, f.h }), got }) });
        }
    }
    const committed = .{ "text", "transposed", "huffman", "refagg", "refagg_huffman", "refine", "halftone", "halftone_mmr" };
    inline for (committed, 0..) |name, i| {
        const f = all[i];
        try testing.expectEqualStrings(name, f.name);
        // The committed stream is what the encoder writes still.
        const data = @embedFile("../testdata/jbig2/" ++ name ++ ".jb2");
        try testing.expectEqualSlices(u8, data, f.data);
        const globals = if (comptime std.mem.eql(u8, name, "text")) @embedFile("../testdata/jbig2/text.glob") else "";
        try testing.expectEqualSlices(u8, globals, f.globals);
        // The decoders' picture (PBM, 1 black) after its two header lines.
        const pbm = @embedFile("../testdata/jbig2/" ++ name ++ ".pbm");
        const header = std.mem.indexOfPos(u8, pbm, std.mem.indexOfScalar(u8, pbm, '\n').? + 1, "\n").? + 1;
        const want = try a.dupe(u8, pbm[header..]);
        for (want) |*b| b.* = ~b.*;
        try testing.expectEqualSlices(u8, want, try test_jbig2.decodeAll(a, globals, data, f.w, f.h));
    }
}

test "#911: Huffman symbol ID codes: runs of zeros short and long, repeats; runs past the symbols Malformed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(9119);
    const r = prng.random();
    // 30 symbols, codes for 0, 1, 2, 6, 7, 8, 9 and 29 only: runs of 3
    // (repeated lengths), 4 and 19 zeros.
    var lens: [30]u8 = @splat(0);
    for ([_]usize{ 0, 1, 2, 6, 7, 8, 9, 29 }) |i| lens[i] = 3;
    var syms: [30]Bitmap = undefined;
    for (&syms) |*b| b.* = try test_jbig2.bitmapOf(a, try test_jbig2.randomRows(a, r, 3, 4, 128));
    const items = [_]test_jbig2.Item{ .{ .id = 29, .s = 0 }, .{ .id = 7, .s = 4 }, .{ .id = 0, .s = 9 } };
    const p: test_jbig2.Text = .{ .w = 16, .h = 8, .huff = true, .first_dt = 1, .strips = &.{.{ .t = 1, .items = &items }}, .symbols = &syms, .code_lengths = &lens };
    var classes: [30]test_jbig2.Symbol = undefined;
    for (&classes, &syms) |*c, b| c.* = .{ .rows = try rowsOf(a, b) };
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(16, 8, 0);
    try s.dictionary(.{ .classes = &.{.{ .height = 4, .symbols = &classes }}, .huff = true, .sel = .{ 0, 1, 0, 0 } }, &.{});
    try s.textRegion(p, &.{1});
    var want: Model = try .init(a, 16, 8);
    try placeAll(a, &want, p);
    try testing.expectEqualSlices(u8, try want.pdf(a), try test_jbig2.decodeAll(a, "", s.out.items, 16, 8));

    // Four symbols: two lengths of 1, then a run of 3 zeros (run code
    // 33), past them.
    var w: test_jbig2.BitWriter = .{ .gpa = a };
    for (0..35) |i| try w.put(if (i == 1 or i == 33) 1 else 0, 4);
    try w.put(0b001, 3); // 1, 1, run code 33 (codes 0 and 1)
    try w.put(0, 3);
    var budget: usize = 1 << 20;
    var ctx: Ctx = .{ .a = a, .budget = &budget, .max_work = 1 << 20 };
    var bits: Bits = .{ .data = w.out.items };
    try testing.expectError(error.Malformed, symbolIds(&ctx, &bits, 4));
    // A repeat with nothing before it (run code 32 first).
    var w2: test_jbig2.BitWriter = .{ .gpa = a };
    for (0..35) |i| try w2.put(if (i == 32) 1 else 0, 4);
    try w2.put(0, 3);
    var bits2: Bits = .{ .data = w2.out.items };
    try testing.expectError(error.Malformed, symbolIds(&ctx, &bits2, 8));
}
