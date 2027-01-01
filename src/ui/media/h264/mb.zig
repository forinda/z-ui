// SPDX-License-Identifier: MIT

//! H.264's slice data and macroblock layer (Rec. ITU-T H.264 §7.3.4,
//! §7.3.5): each macroblock's types, prediction (intra modes, references,
//! motion vector differences, sub-macroblocks), coded block pattern,
//! quantizer and residual, read by CAVLC (§9.2) or CABAC (§9.3, the
//! neighbours' contexts of §9.3.3.1.1 here), then reconstructed: intra
//! prediction (§8.3), motion vectors predicted (§8.4.1.3) or derived for
//! skipped and direct macroblocks (§8.4.1.1, §8.4.1.2), inter prediction
//! with its weights (§8.4.2), and the residual scaled and transformed in
//! (§8.5).
//!
//! Untrusted input: every syntax element held to its range (a reference
//! index past its list, a quantizer delta past ±26, a motion vector past
//! the levels' ±2048 samples, an intra mode needing a neighbour that isn't
//! there) is `Malformed`; a slice ends at its last macroblock or the
//! picture's.

const std = @import("std");
const bits = @import("bits.zig");
const params = @import("params.zig");
const slice = @import("slice.zig");
const cabac = @import("cabac.zig");
const cavlc = @import("cavlc.zig");
const pic = @import("pic.zig");
const pred = @import("pred.zig");
const transform = @import("transform.zig");
const mc = @import("mc.zig");
const deblock = @import("deblock.zig");

const Error = bits.Error;
const Mv = pic.Mv;
const Mb = pic.Mb;

/// A reference list entry.
pub const Ref = struct { pic: *const pic.Picture, poc: i32, long: bool };

/// A slice being decoded.
pub const Ctx = struct {
    sps: *const params.Sps,
    pps: *const params.Pps,
    h: *const slice.Header,
    cur: *pic.Picture,
    mbs: []Mb,
    wm: usize,
    hm: usize,
    slice_num: u32,
    scales: *const transform.Scales,
    refs: [2][]const Ref,
    rbsp: []const u8,
    eng: cabac.Engine = undefined,
    rd: bits.Reader = undefined,
    qp: i32 = 0,
    /// The previous macroblock in decoding order had a non-zero mb_qp_delta (CABAC's context).
    last_dqp: bool = false,
    /// Implicit bi-prediction weights by reference pair (§8.4.2.3.1), w0 then w1.
    implicit: *[32][32][2]i16,
};

// --- Neighbours (§6.4.11) ---

fn mbA(c: *const Ctx, a: usize) ?usize {
    if (a % c.wm == 0) return null;
    return availMb(c, a - 1);
}
fn mbB(c: *const Ctx, a: usize) ?usize {
    if (a < c.wm) return null;
    return availMb(c, a - c.wm);
}
fn mbC(c: *const Ctx, a: usize) ?usize {
    if (a < c.wm or (a + 1) % c.wm == 0) return null;
    return availMb(c, a - c.wm + 1);
}
fn mbD(c: *const Ctx, a: usize) ?usize {
    if (a < c.wm or a % c.wm == 0) return null;
    return availMb(c, a - c.wm - 1);
}
fn availMb(c: *const Ctx, n: usize) ?usize {
    return if (c.mbs[n].slice == c.slice_num) n else null;
}

const Nb = struct { mb: usize, blk: usize };

/// The 4×4 luma block at (x, y) in 4×4 units relative to the current macroblock (−1..4, −1..3), when it is
/// in another macroblock that is available; inside the current one `inside` is set and the caller decides.
fn nb4(c: *const Ctx, a: usize, x: i32, y: i32, inside: *bool) ?Nb {
    inside.* = false;
    if (y < 0) {
        if (x < 0) return if (mbD(c, a)) |m| .{ .mb = m, .blk = 15 } else null;
        if (x < 4) return if (mbB(c, a)) |m| .{ .mb = m, .blk = 12 + @as(usize, @intCast(x)) } else null;
        return if (mbC(c, a)) |m| .{ .mb = m, .blk = 12 } else null;
    }
    if (x < 0) return if (mbA(c, a)) |m| .{ .mb = m, .blk = @as(usize, @intCast(y)) * 4 + 3 } else null;
    if (x >= 4) return null;
    inside.* = true;
    return .{ .mb = a, .blk = @as(usize, @intCast(y)) * 4 + @as(usize, @intCast(x)) };
}

// --- The macroblock being decoded ---

const PredFlags = u2; // bit 0: list 0, bit 1: list 1

const Part = struct {
    x: u8,
    y: u8,
    w: u8,
    h: u8,
    flags: PredFlags,
    ref: [2]i8 = .{ -1, -1 },
    mvd: [2][2]i32 = @splat(.{ 0, 0 }),
    direct: bool = false,
};

const Cur = struct {
    addr: usize,
    /// The macroblock type in its slice's numbering, intra types as I slices number them (0..25).
    intra: bool = false,
    i_type: u8 = 0,
    /// Inter: P (0..4) or B (0..22) mb_type.
    p_type: u8 = 0,
    sub: [4]u8 = @splat(0),
    parts: [16]Part = undefined,
    nparts: usize = 0,
    t8x8: bool = false,
    cbp: u8 = 0,
    rem_modes: [16]?u3 = @splat(null),
    chroma_mode: u2 = 0,
    dqp: i32 = 0,
    luma: [16][16]i32 = undefined, // per 4×4 block (raster), scan order
    luma8: [4][64]i32 = undefined, // per 8×8 block, scan order
    luma_dc: [16]i32 = undefined,
    cdc: [2][4]i32 = undefined,
    cac: [2][4][16]i32 = undefined, // scan order, [0] unused (DC)
    /// 4×4 blocks of the current macroblock whose motion is final (motion vector prediction's "decoded").
    done: u16 = 0,
};

fn isB(c: *const Ctx) bool {
    return c.h.type == .b;
}

/// Partition shapes of a P or B mb_type: count, width and height in 4×4 units.
fn shapeOf(c: *const Ctx, t: u8) struct { n: u8, w: u8, h: u8 } {
    if (!isB(c)) return switch (t) {
        0 => .{ .n = 1, .w = 4, .h = 4 },
        1 => .{ .n = 2, .w = 4, .h = 2 },
        2 => .{ .n = 2, .w = 2, .h = 4 },
        else => .{ .n = 4, .w = 2, .h = 2 },
    };
    return switch (t) {
        0 => .{ .n = 4, .w = 2, .h = 2 }, // direct: by 8×8
        1, 2, 3 => .{ .n = 1, .w = 4, .h = 4 },
        22 => .{ .n = 4, .w = 2, .h = 2 },
        else => if (t % 2 == 0) .{ .n = 2, .w = 4, .h = 2 } else .{ .n = 2, .w = 2, .h = 4 },
    };
}

/// Table 7-14's prediction lists of a B mb_type's partitions.
fn bFlags(t: u8) [2]PredFlags {
    if (t >= 1 and t <= 3) return .{ @intCast(t), @intCast(t) };
    const pairs = [9][2]PredFlags{ .{ 1, 1 }, .{ 2, 2 }, .{ 1, 2 }, .{ 2, 1 }, .{ 1, 3 }, .{ 2, 3 }, .{ 3, 1 }, .{ 3, 2 }, .{ 3, 3 } };
    return pairs[(t - 4) / 2];
}

const SubShape = struct { n: u8, w: u8, h: u8, flags: PredFlags };

fn subShape(c: *const Ctx, s: u8) SubShape {
    if (!isB(c)) return switch (s) {
        0 => .{ .n = 1, .w = 2, .h = 2, .flags = 1 },
        1 => .{ .n = 2, .w = 2, .h = 1, .flags = 1 },
        2 => .{ .n = 2, .w = 1, .h = 2, .flags = 1 },
        else => .{ .n = 4, .w = 1, .h = 1, .flags = 1 },
    };
    return switch (s) {
        0 => .{ .n = 4, .w = 1, .h = 1, .flags = 0 }, // direct
        1, 2, 3 => .{ .n = 1, .w = 2, .h = 2, .flags = @intCast(s) },
        4 => .{ .n = 2, .w = 2, .h = 1, .flags = 1 },
        5 => .{ .n = 2, .w = 1, .h = 2, .flags = 1 },
        6 => .{ .n = 2, .w = 2, .h = 1, .flags = 2 },
        7 => .{ .n = 2, .w = 1, .h = 2, .flags = 2 },
        8 => .{ .n = 2, .w = 2, .h = 1, .flags = 3 },
        9 => .{ .n = 2, .w = 1, .h = 2, .flags = 3 },
        10 => .{ .n = 4, .w = 1, .h = 1, .flags = 1 },
        11 => .{ .n = 4, .w = 1, .h = 1, .flags = 2 },
        else => .{ .n = 4, .w = 1, .h = 1, .flags = 3 },
    };
}

/// Table 9-4's coded_block_pattern for codeNum (4:2:0): intra then inter.
const cbp_intra = [48]u8{ 47, 31, 15, 0, 23, 27, 29, 30, 7, 11, 13, 14, 39, 43, 45, 46, 16, 3, 5, 10, 12, 19, 21, 26, 28, 35, 37, 42, 44, 1, 2, 4, 8, 17, 18, 20, 24, 6, 9, 22, 25, 32, 33, 34, 36, 40, 38, 41 };
const cbp_inter = [48]u8{ 0, 16, 1, 2, 4, 8, 32, 3, 5, 10, 12, 15, 47, 7, 11, 13, 14, 6, 9, 31, 35, 37, 42, 44, 33, 34, 36, 40, 39, 43, 45, 46, 17, 18, 20, 24, 19, 21, 26, 28, 23, 27, 29, 30, 22, 25, 38, 41 };

// --- Slice data (§7.3.4) ---

/// Decodes a slice's macroblocks into `c.cur` and `c.mbs`.
pub fn decodeSlice(c: *Ctx) Error!void {
    const h = c.h;
    c.qp = h.qp;
    const total = c.wm * c.hm;
    var addr: usize = h.first_mb;
    if (c.pps.cabac) {
        const set: usize = if (h.type == .i) 0 else 1 + @as(usize, h.cabac_init_idc);
        c.eng = cabac.Engine.init(c.rbsp, (h.data_at + 7) / 8, h.qp, set);
        while (true) {
            if (addr >= total) return error.Malformed;
            const skipped = h.type != .i and c.eng.decision(skipCtx(c, addr)) == 1;
            try claim(c, addr);
            if (skipped) {
                try skipMb(c, addr);
                c.last_dqp = false;
            } else try macroblock(c, addr);
            addr += 1;
            if (c.eng.terminate() == 1) return;
            if (c.eng.overrun()) return error.Malformed;
        }
    }
    c.rd = .{ .b = c.rbsp, .at = h.data_at };
    while (true) {
        if (h.type != .i) {
            const run = try c.rd.ue();
            if (run > total - addr) return error.Malformed;
            for (0..run) |_| {
                try claim(c, addr);
                try skipMb(c, addr);
                addr += 1;
            }
            if (run > 0 and !c.rd.moreRbspData()) return;
        }
        if (addr >= total) return error.Malformed;
        try claim(c, addr);
        try macroblock(c, addr);
        addr += 1;
        if (!c.rd.moreRbspData()) return;
    }
}

/// Macroblock `addr` given to this slice: one another slice of the picture decoded already refused
/// (review of #1109: a small slice repeating a picture's macroblocks would decode them again and again).
fn claim(c: *Ctx, addr: usize) Error!void {
    if (c.mbs[addr].slice != pic.Mb.none) return error.Malformed;
    c.mbs[addr] = .{ .slice = c.slice_num };
}

// --- CABAC contexts that read the neighbours (§9.3.3.1.1) ---

fn skipCtx(c: *const Ctx, a: usize) usize {
    var inc: usize = 0;
    if (mbA(c, a)) |n| inc += @intFromBool(!c.mbs[n].skip);
    if (mbB(c, a)) |n| inc += @intFromBool(!c.mbs[n].skip);
    return (if (isB(c)) @as(usize, 24) else 11) + inc;
}

fn mbTypeI(c: *Ctx, a: usize, offset: usize, prefix: bool) Error!u8 {
    const e = &c.eng;
    // §9.3.3.1.1.3 for I slices; inside a P or B slice's suffix no neighbours.
    var inc0: usize = 0;
    if (!prefix) {
        if (mbA(c, a)) |n| inc0 += @intFromBool(!(c.mbs[n].kind == .i4x4 or c.mbs[n].kind == .i8x8));
        if (mbB(c, a)) |n| inc0 += @intFromBool(!(c.mbs[n].kind == .i4x4 or c.mbs[n].kind == .i8x8));
    }
    if (e.decision(offset + inc0) == 0) return 0;
    if (e.terminate() == 1) return 25;
    // Table 9-39: a suffix's bins at +1, +2, +2, +3, +3; an I slice's at +3, +4, +5, +6, +7.
    const l = e.decision(offset + if (prefix) @as(usize, 1) else 3);
    var ch: u8 = e.decision(offset + if (prefix) @as(usize, 2) else 4);
    if (ch != 0) ch += e.decision(offset + if (prefix) @as(usize, 2) else 5);
    const p0 = e.decision(offset + if (prefix) @as(usize, 3) else 6);
    const p1 = e.decision(offset + if (prefix) @as(usize, 3) else 7);
    return 1 + (@as(u8, p0) << 1 | p1) + 4 * ch + 12 * @as(u8, l);
}

fn mbTypeCabac(c: *Ctx, a: usize) Error!struct { intra: bool, t: u8 } {
    const e = &c.eng;
    switch (c.h.type) {
        .i => return .{ .intra = true, .t = try mbTypeI(c, a, 3, false) },
        .p => {
            if (e.decision(14) == 1) return .{ .intra = true, .t = try mbTypeI(c, a, 17, true) };
            if (e.decision(15) == 0) return .{ .intra = false, .t = if (e.decision(16) == 0) 0 else 3 };
            return .{ .intra = false, .t = if (e.decision(17) == 1) 1 else 2 };
        },
        .b => {
            var inc: usize = 0;
            if (mbA(c, a)) |n| inc += @intFromBool(!c.mbs[n].direct16);
            if (mbB(c, a)) |n| inc += @intFromBool(!c.mbs[n].direct16);
            if (e.decision(27 + inc) == 0) return .{ .intra = false, .t = 0 };
            // Table 9-39: bin 2's context (b1 != 0) ? 4 : 5, the rest 5.
            if (e.decision(27 + 3) == 0) return .{ .intra = false, .t = 1 + @as(u8, e.decision(27 + 5)) };
            var v: u8 = 0;
            v = @as(u8, e.decision(27 + 4)) << 3;
            v |= @as(u8, e.decision(27 + 5)) << 2;
            v |= @as(u8, e.decision(27 + 5)) << 1;
            v |= e.decision(27 + 5);
            if (v < 8) return .{ .intra = false, .t = v + 3 };
            if (v == 13) return .{ .intra = true, .t = try mbTypeI(c, a, 32, true) };
            if (v == 14) return .{ .intra = false, .t = 11 };
            if (v == 15) return .{ .intra = false, .t = 22 };
            return .{ .intra = false, .t = ((v << 1) | e.decision(27 + 5)) - 4 };
        },
    }
}

fn subTypeCabac(c: *Ctx) u8 {
    const e = &c.eng;
    if (!isB(c)) {
        if (e.decision(21) == 1) return 0;
        if (e.decision(22) == 0) return 1;
        return if (e.decision(23) == 1) 2 else 3;
    }
    if (e.decision(36) == 0) return 0;
    if (e.decision(37) == 0) return 1 + @as(u8, e.decision(39));
    if (e.decision(38) == 1) {
        if (e.decision(39) == 1) return 11 + @as(u8, e.decision(39));
        var v: u8 = @as(u8, e.decision(39)) << 1;
        v |= e.decision(39);
        return 7 + v;
    }
    var v: u8 = @as(u8, e.decision(39)) << 1;
    v |= e.decision(39);
    return 3 + v;
}

// --- The macroblock layer (§7.3.5) ---

fn macroblock(c: *Ctx, a: usize) Error!void {
    var cur: Cur = .{ .addr = a };
    const m = &c.mbs[a];
    const cab = c.pps.cabac;
    if (cab) {
        const r = try mbTypeCabac(c, a);
        cur.intra = r.intra;
        if (r.intra) cur.i_type = r.t else cur.p_type = r.t;
    } else {
        const t = try c.rd.ue();
        switch (c.h.type) {
            .i => {
                if (t > 25) return error.Malformed;
                cur.intra = true;
                cur.i_type = @intCast(t);
            },
            .p => {
                if (t > 30) return error.Malformed;
                if (t >= 5) {
                    cur.intra = true;
                    cur.i_type = @intCast(t - 5);
                } else cur.p_type = @intCast(t);
            },
            .b => {
                if (t > 48) return error.Malformed;
                if (t >= 23) {
                    cur.intra = true;
                    cur.i_type = @intCast(t - 23);
                } else cur.p_type = @intCast(t);
            },
        }
    }
    if (cur.intra and cur.i_type == 25) return pcm(c, a);
    m.kind = if (!cur.intra) .inter else if (cur.i_type == 0) .i4x4 else .i16x16;
    m.direct16 = !cur.intra and isB(c) and cur.p_type == 0;
    const is_8x8_parts = !cur.intra and ((!isB(c) and cur.p_type >= 3) or (isB(c) and cur.p_type == 22));
    var no_small = true;
    if (is_8x8_parts) {
        for (0..4) |i| {
            if (cab) cur.sub[i] = subTypeCabac(c) else {
                const s = try c.rd.ue();
                if (s > (if (isB(c)) @as(u32, 12) else 3)) return error.Malformed;
                cur.sub[i] = @intCast(s);
            }
            const ss = subShape(c, cur.sub[i]);
            if (isB(c) and cur.sub[i] == 0) {
                if (!c.sps.direct_8x8_inference) no_small = false;
            } else if (ss.n > 1) no_small = false;
            m.direct8[i] = isB(c) and cur.sub[i] == 0;
        }
        try subMbPred(c, &cur);
    } else {
        if (cur.intra and cur.i_type == 0 and c.pps.transform_8x8_mode) {
            cur.t8x8 = try t8x8Flag(c, a);
            if (cur.t8x8) m.kind = .i8x8;
        }
        if (cur.intra) try intraPred(c, &cur) else if (!m.direct16) try mbPred(c, &cur);
    }
    if (cur.intra and cur.i_type != 0) {
        const t = cur.i_type - 1;
        cur.cbp = @intCast(((t / 4) % 3) << 4 | @as(u8, if (t >= 12) 15 else 0));
    } else {
        cur.cbp = try readCbp(c, &cur);
        if (cur.cbp & 15 != 0 and c.pps.transform_8x8_mode and !cur.intra and no_small and
            (!m.direct16 or c.sps.direct_8x8_inference)) cur.t8x8 = try t8x8Flag(c, a);
    }
    m.cbp = cur.cbp;
    m.t8x8 = cur.t8x8;
    m.chroma_mode = cur.chroma_mode;
    // Motion first: the residual's CABAC contexts don't need it, but neighbours after this one do.
    if (!cur.intra) try interMotion(c, &cur);
    const is16 = cur.intra and cur.i_type != 0;
    if (cur.cbp != 0 or is16) {
        cur.dqp = try readDqp(c);
        c.qp = @mod(c.qp + cur.dqp + 52, 52);
        c.last_dqp = cur.dqp != 0;
    } else c.last_dqp = false;
    m.qp = @intCast(c.qp);
    m.qpc = .{ deblock.chromaQp(c.qp, c.pps.chroma_qp_index_offset[0]), deblock.chromaQp(c.qp, c.pps.chroma_qp_index_offset[1]) };
    try residual(c, &cur);
    try reconstruct(c, &cur);
}

fn t8x8Flag(c: *Ctx, a: usize) Error!bool {
    if (!c.pps.cabac) return c.rd.flag();
    var inc: usize = 0;
    if (mbA(c, a)) |n| inc += @intFromBool(c.mbs[n].t8x8);
    if (mbB(c, a)) |n| inc += @intFromBool(c.mbs[n].t8x8);
    return c.eng.decision(399 + inc) == 1;
}

fn readCbp(c: *Ctx, cur: *Cur) Error!u8 {
    if (!c.pps.cabac) {
        const k = try c.rd.ueMax(47);
        return if (cur.intra) cbp_intra[k] else cbp_inter[k];
    }
    const a = cur.addr;
    var luma: u8 = 0;
    for (0..4) |q| {
        const qx: i32 = @intCast(q & 1);
        const qy: i32 = @intCast(q >> 1);
        // condTermFlagN (§9.3.3.1.1.4): 0 when N's 8×8 has its bit set (or N unavailable or I_PCM).
        var cond: [2]usize = .{ 0, 0 };
        for (0..2) |k| {
            const nx = if (k == 0) qx - 1 else qx;
            const ny = if (k == 0) qy else qy - 1;
            if (nx >= 0 and ny >= 0) {
                const nq: usize = @intCast(ny * 2 + nx);
                cond[k] = @intFromBool((luma >> @intCast(nq)) & 1 == 0);
            } else {
                const n = if (k == 0) mbA(c, a) else mbB(c, a);
                if (n) |nn| {
                    const nm = &c.mbs[nn];
                    const nq: usize = if (k == 0) @as(usize, @intCast(qy)) * 2 + 1 else 2 + @as(usize, @intCast(qx));
                    cond[k] = if (nm.kind == .pcm) 0 else if (nm.skip) 1 else @intFromBool((nm.cbp >> @intCast(nq)) & 1 == 0);
                }
            }
        }
        luma |= @as(u8, c.eng.decision(73 + cond[0] + 2 * cond[1])) << @intCast(q);
    }
    var cnd: [2][2]usize = @splat(@splat(0));
    for (0..2) |k| {
        const n = if (k == 0) mbA(c, a) else mbB(c, a);
        if (n) |nn| {
            const nm = &c.mbs[nn];
            if (nm.kind == .pcm) {
                cnd[k] = .{ 1, 1 };
            } else if (!nm.skip) {
                const ch = nm.cbp >> 4;
                cnd[k] = .{ @intFromBool(ch != 0), @intFromBool(ch == 2) };
            }
        }
    }
    var chroma: u8 = 0;
    if (c.eng.decision(77 + cnd[0][0] + 2 * cnd[1][0]) == 1) {
        chroma = 1 + @as(u8, c.eng.decision(77 + 4 + cnd[0][1] + 2 * cnd[1][1]));
    }
    return luma | chroma << 4;
}

fn readDqp(c: *Ctx) Error!i32 {
    var k: u32 = 0;
    if (c.pps.cabac) {
        const e = &c.eng;
        if (e.decision(60 + @as(usize, @intFromBool(c.last_dqp))) == 1) {
            k = 1;
            while (e.decision(if (k == 1) @as(usize, 62) else 63) == 1) {
                k += 1;
                if (k > 52) return error.Malformed;
            }
        }
        const v: i32 = @intCast((k + 1) / 2);
        return if (k & 1 == 1) v else -v;
    }
    return c.rd.seRange(-26, 25);
}

fn intraPred(c: *Ctx, cur: *Cur) Error!void {
    const cab = c.pps.cabac;
    if (cur.i_type == 0) {
        const n: usize = if (cur.t8x8) 4 else 16;
        for (0..n) |i| {
            const prev = if (cab) c.eng.decision(68) == 1 else try c.rd.flag();
            if (!prev) {
                var r: u3 = 0;
                if (cab) {
                    r = c.eng.decision(69);
                    r |= @as(u3, c.eng.decision(69)) << 1;
                    r |= @as(u3, c.eng.decision(69)) << 2;
                } else r = @intCast(try c.rd.u(3));
                cur.rem_modes[i] = r;
            }
        }
    }
    // intra_chroma_pred_mode
    if (cab) {
        var inc: usize = 0;
        inline for (.{ mbA, mbB }) |f| if (f(c, cur.addr)) |nn| {
            const nm = &c.mbs[nn];
            inc += @intFromBool(nm.intra() and nm.kind != .pcm and nm.chroma_mode != 0);
        };
        var v: u2 = 0;
        if (c.eng.decision(64 + inc) == 1) {
            v = 1;
            while (v < 3 and c.eng.decision(64 + 3) == 1) v += 1;
        }
        cur.chroma_mode = v;
    } else cur.chroma_mode = @intCast(try c.rd.ueMax(3));
}

fn refIdx(c: *Ctx, cur: *Cur, p: *const Part, list: usize) Error!i8 {
    const n = c.h.num_ref_idx[list];
    if (n <= 1) return 0;
    if (!c.pps.cabac) return @intCast(try c.rd.te(n - 1));
    // condTermFlagN (§9.3.3.1.1.6): N's reference index > 0 in this list, not skipped, direct or intra.
    var inc: usize = 0;
    for (0..2) |k| {
        const nx: i32 = if (k == 0) @as(i32, p.x) - 1 else p.x;
        const ny: i32 = if (k == 0) p.y else @as(i32, p.y) - 1;
        var inside = false;
        const nb = nb4(c, cur.addr, nx, ny, &inside) orelse continue;
        var r: i8 = -1;
        var dir = false;
        if (inside) {
            const q = pic.quad(nb.blk);
            r = c.mbs[cur.addr].ref[list][q];
            dir = c.mbs[cur.addr].direct8[q];
        } else {
            const nm = &c.mbs[nb.mb];
            if (nm.skip or nm.intra() or nm.direct16) continue;
            r = nm.ref[list][pic.quad(nb.blk)];
            dir = nm.direct8[pic.quad(nb.blk)];
        }
        if (!dir and r > 0) inc += if (k == 0) 1 else 2;
    }
    const v = c.eng.unary(54 + inc, 54 + 4, 54 + 5, 32);
    if (v >= n) return error.Malformed;
    return @intCast(v);
}

fn mvdComp(c: *Ctx, cur: *Cur, p: *const Part, list: usize, comp: usize) Error!i32 {
    if (!c.pps.cabac) return c.rd.seRange(-(1 << 15), (1 << 15) - 1);
    var sum: u32 = 0;
    for (0..2) |k| {
        const nx: i32 = if (k == 0) @as(i32, p.x) - 1 else p.x;
        const ny: i32 = if (k == 0) p.y else @as(i32, p.y) - 1;
        var inside = false;
        const nb = nb4(c, cur.addr, nx, ny, &inside) orelse continue;
        const nm = &c.mbs[nb.mb];
        if (!inside and (nm.skip or nm.intra())) continue;
        sum += nm.mvd[list][nb.blk][comp];
    }
    const inc: usize = if (sum < 3) 0 else if (sum > 32) 2 else 1;
    return c.eng.mvd(if (comp == 0) 40 else 47, inc);
}

fn setMvd(c: *Ctx, a: usize, p: *const Part, list: usize) void {
    const m = &c.mbs[a];
    for (p.y..p.y + p.h) |y| for (p.x..p.x + p.w) |x| {
        m.mvd[list][y * 4 + x] = .{ @intCast(@min(@abs(p.mvd[list][0]), 255)), @intCast(@min(@abs(p.mvd[list][1]), 255)) };
    };
}

fn setRefs(c: *Ctx, a: usize, p: *const Part) void {
    const m = &c.mbs[a];
    for (p.y..p.y + p.h) |y| for (p.x..p.x + p.w) |x| {
        const q = pic.quad(y * 4 + x);
        m.ref[0][q] = p.ref[0];
        m.ref[1][q] = p.ref[1];
    };
}

fn mbPred(c: *Ctx, cur: *Cur) Error!void {
    const s = shapeOf(c, cur.p_type);
    const flags: [2]PredFlags = if (isB(c)) bFlags(cur.p_type) else .{ 1, 1 };
    cur.nparts = s.n;
    for (0..s.n) |i| {
        const x: u8 = if (s.w == 2) @intCast(i * 2) else 0;
        const y: u8 = if (s.h == 2) @intCast(i * 2) else 0;
        cur.parts[i] = .{ .x = x, .y = y, .w = s.w, .h = s.h, .flags = flags[i] };
    }
    for (0..2) |l| for (cur.parts[0..s.n]) |*p| {
        if (p.flags & (@as(u2, 1) << @intCast(l)) == 0) continue;
        p.ref[l] = try refIdx(c, cur, p, l);
        setRefs(c, cur.addr, p);
    };
    for (0..2) |l| for (cur.parts[0..s.n]) |*p| {
        if (p.flags & (@as(u2, 1) << @intCast(l)) == 0) continue;
        p.mvd[l][0] = try mvdComp(c, cur, p, l, 0);
        p.mvd[l][1] = try mvdComp(c, cur, p, l, 1);
        setMvd(c, cur.addr, p, l);
    };
}

fn subMbPred(c: *Ctx, cur: *Cur) Error!void {
    const ref0 = !isB(c) and cur.p_type == 4; // P_8x8ref0
    var n: usize = 0;
    var first: [4]usize = undefined;
    for (0..4) |q| {
        const ss = subShape(c, cur.sub[q]);
        first[q] = n;
        const qx: u8 = @intCast((q & 1) * 2);
        const qy: u8 = @intCast((q >> 1) * 2);
        if (isB(c) and cur.sub[q] == 0) {
            cur.parts[n] = .{ .x = qx, .y = qy, .w = 2, .h = 2, .flags = 0, .direct = true };
            n += 1;
            continue;
        }
        for (0..ss.n) |k| {
            const sx: u8 = if (ss.w == 1) @intCast(k % 2) else 0;
            const sy: u8 = if (ss.w == 1 and ss.h == 1) @intCast(k / 2) else if (ss.h == 1) @intCast(k) else 0;
            cur.parts[n] = .{ .x = qx + sx, .y = qy + sy, .w = ss.w, .h = ss.h, .flags = ss.flags };
            n += 1;
        }
    }
    cur.nparts = n;
    for (0..2) |l| for (0..4) |q| {
        const p0 = &cur.parts[first[q]];
        if (p0.direct or p0.flags & (@as(u2, 1) << @intCast(l)) == 0) continue;
        const r: i8 = if (ref0) 0 else try refIdx(c, cur, &.{ .x = @intCast((q & 1) * 2), .y = @intCast((q >> 1) * 2), .w = 2, .h = 2, .flags = p0.flags }, l);
        const end = if (q == 3) n else first[q + 1];
        for (cur.parts[first[q]..end]) |*p| p.ref[l] = r;
        c.mbs[cur.addr].ref[l][q] = r;
    };
    for (0..2) |l| for (cur.parts[0..n]) |*p| {
        if (p.direct or p.flags & (@as(u2, 1) << @intCast(l)) == 0) continue;
        p.mvd[l][0] = try mvdComp(c, cur, p, l, 0);
        p.mvd[l][1] = try mvdComp(c, cur, p, l, 1);
        setMvd(c, cur.addr, p, l);
    };
}

// --- Residual (§7.3.5.3) ---

fn ctxCbf(c: *Ctx, cur: *const Cur, cat: usize, idx: usize, comp: usize) usize {
    const a = cur.addr;
    const cur_intra = cur.intra;
    var inc: usize = 0;
    for (0..2) |k| {
        var cond: u1 = 0;
        var nmb: ?usize = null;
        var bit: u5 = 0;
        var inside = false;
        switch (cat) {
            0, 3 => {
                nmb = if (k == 0) mbA(c, a) else mbB(c, a);
                bit = if (cat == 0) 24 else @intCast(25 + comp);
            },
            1, 2 => {
                const x: i32 = @intCast(idx % 4);
                const y: i32 = @intCast(idx / 4);
                const nb = nb4(c, a, if (k == 0) x - 1 else x, if (k == 0) y else y - 1, &inside);
                if (nb) |n| {
                    nmb = n.mb;
                    bit = @intCast(n.blk);
                }
            },
            4 => {
                const x: i32 = @intCast(idx % 2);
                const y: i32 = @intCast(idx / 2);
                const nx = if (k == 0) x - 1 else x;
                const ny = if (k == 0) y else y - 1;
                if (nx >= 0 and ny >= 0) {
                    inside = true;
                    nmb = a;
                    bit = @intCast(16 + comp * 4 + @as(usize, @intCast(ny * 2 + nx)));
                } else {
                    nmb = if (nx < 0) mbA(c, a) else mbB(c, a);
                    const bx: usize = if (nx < 0) 1 else @intCast(nx);
                    const by: usize = if (ny < 0) 1 else @intCast(ny);
                    bit = @intCast(16 + comp * 4 + by * 2 + bx);
                }
            },
            else => {},
        }
        if (nmb) |n| {
            const nm = &c.mbs[n];
            if (inside) {
                cond = @intCast((nm.cbf >> bit) & 1);
            } else if (nm.kind == .pcm) {
                cond = 1;
            } else if (nm.skip) {
                cond = 0;
            } else {
                // The block exists only where the coded block pattern says (else it has no flag: 0).
                const exists = switch (cat) {
                    0 => nm.kind == .i16x16,
                    1, 2 => (nm.cbp >> @intCast(pic.quad(bit))) & 1 != 0,
                    3 => nm.cbp >> 4 != 0,
                    else => nm.cbp >> 4 == 2,
                };
                cond = if (exists) @intCast((nm.cbf >> bit) & 1) else 0;
            }
        } else cond = @intFromBool(cur_intra);
        inc += @as(usize, cond) << @intCast(k);
    }
    return inc;
}

/// Total coefficients' nC (§9.2.1) for luma block `blk` (raster) or chroma block `idx` of `comp`.
fn nC(c: *Ctx, a: usize, chroma: bool, blk: usize, comp: usize) i32 {
    var n: [2]?i32 = .{ null, null };
    for (0..2) |k| {
        if (!chroma) {
            const x: i32 = @intCast(blk % 4);
            const y: i32 = @intCast(blk / 4);
            var inside = false;
            const nb = nb4(c, a, if (k == 0) x - 1 else x, if (k == 0) y else y - 1, &inside) orelse continue;
            const nm = &c.mbs[nb.mb];
            n[k] = if (nm.kind == .pcm) 16 else if (nm.skip and !inside) 0 else nm.nnz[nb.blk];
        } else {
            const x: i32 = @intCast(blk % 2);
            const y: i32 = @intCast(blk / 2);
            const nx = if (k == 0) x - 1 else x;
            const ny = if (k == 0) y else y - 1;
            if (nx >= 0 and ny >= 0) {
                n[k] = c.mbs[a].cnnz[comp][@intCast(ny * 2 + nx)];
            } else {
                const nmb = (if (nx < 0) mbA(c, a) else mbB(c, a)) orelse continue;
                const nm = &c.mbs[nmb];
                const bx: usize = if (nx < 0) 1 else @intCast(nx);
                const by: usize = if (ny < 0) 1 else @intCast(ny);
                n[k] = if (nm.kind == .pcm) 16 else if (nm.skip) 0 else nm.cnnz[comp][by * 2 + bx];
            }
        }
    }
    if (n[0] != null and n[1] != null) return (n[0].? + n[1].? + 1) >> 1;
    return n[0] orelse n[1] orelse 0;
}

fn residual(c: *Ctx, cur: *Cur) Error!void {
    const m = &c.mbs[cur.addr];
    const cab = c.pps.cabac;
    const is16 = cur.intra and cur.i_type != 0;
    const a = cur.addr;
    if (is16) {
        if (cab) {
            if (cabac.codedBlockFlag(&c.eng, 0, ctxCbf(c, cur, 0, 0, 0)) == 1) {
                m.cbf |= 1 << 24;
                _ = try cabac.residual(&c.eng, 0, &cur.luma_dc, 16);
            } else @memset(&cur.luma_dc, 0);
        } else _ = try cavlc.residualBlock(&c.rd, &cur.luma_dc, 0, 15, 16, nC(c, a, false, 0, 0));
    }
    for (0..4) |q| {
        const zero = (cur.cbp >> @intCast(q)) & 1 == 0;
        if (cur.t8x8) {
            @memset(&cur.luma8[q], 0);
            if (zero) continue;
            const r0 = ((q >> 1) * 8) + (q & 1) * 2;
            if (cab) {
                const nz = try cabac.residual(&c.eng, 5, &cur.luma8[q], 64);
                for ([_]usize{ 0, 1, 4, 5 }) |o| {
                    m.nnz[r0 + o] = nz;
                    m.cbf |= @as(u32, 1) << @intCast(r0 + o);
                }
            } else {
                // Four interleaved 4×4 blocks (§7.3.5.3.2): the k-th's i-th coefficient is the 8×8's 4i + k.
                var tmp: [16]i32 = undefined;
                for (0..4) |k| {
                    const blk = r0 + (k & 1) + (k >> 1) * 4;
                    const nz = try cavlc.residualBlock(&c.rd, &tmp, 0, 15, 16, nC(c, a, false, blk, 0));
                    m.nnz[blk] = nz;
                    for (0..16) |i| cur.luma8[q][4 * i + k] = tmp[i];
                }
            }
            continue;
        }
        for (0..4) |k| {
            const blk = ((q >> 1) * 8) + (q & 1) * 2 + (k & 1) + (k >> 1) * 4;
            const blkp = &cur.luma[blk];
            @memset(blkp, 0);
            if (zero) continue;
            const start: usize = @intFromBool(is16);
            const max: usize = if (is16) 15 else 16;
            if (cab) {
                const cat: usize = if (is16) 1 else 2;
                if (cabac.codedBlockFlag(&c.eng, cat, ctxCbf(c, cur, cat, blk, 0)) == 1) {
                    m.cbf |= @as(u32, 1) << @intCast(blk);
                    m.nnz[blk] = try cabac.residual(&c.eng, cat, blkp[start..], max);
                }
            } else {
                m.nnz[blk] = try cavlc.residualBlock(&c.rd, blkp, start, 15, max, nC(c, a, false, blk, 0));
            }
        }
    }
    // Chroma.
    const ch = cur.cbp >> 4;
    for (0..2) |comp| {
        @memset(&cur.cdc[comp], 0);
        if (ch == 0) continue;
        if (cab) {
            if (cabac.codedBlockFlag(&c.eng, 3, ctxCbf(c, cur, 3, 0, comp)) == 1) {
                m.cbf |= @as(u32, 1) << @intCast(25 + comp);
                _ = try cabac.residual(&c.eng, 3, &cur.cdc[comp], 4);
            }
        } else _ = try cavlc.residualBlock(&c.rd, &cur.cdc[comp], 0, 3, 4, -1);
    }
    for (0..2) |comp| for (0..4) |k| {
        const b = &cur.cac[comp][k];
        @memset(b, 0);
        if (ch != 2) continue;
        if (cab) {
            if (cabac.codedBlockFlag(&c.eng, 4, ctxCbf(c, cur, 4, k, comp)) == 1) {
                m.cbf |= @as(u32, 1) << @intCast(16 + comp * 4 + k);
                m.cnnz[comp][k] = try cabac.residual(&c.eng, 4, b[1..], 15);
            }
        } else m.cnnz[comp][k] = try cavlc.residualBlock(&c.rd, b, 1, 15, 15, nC(c, a, true, k, comp));
    };
    // Deblocking's coded blocks.
    for (0..16) |blk| {
        const coded = if (cur.t8x8) blk8Coded(cur, blk) else m.nnz[blk] != 0;
        if (coded) m.coded |= @as(u16, 1) << @intCast(blk);
    }
}

fn blk8Coded(cur: *const Cur, blk: usize) bool {
    for (cur.luma8[pic.quad(blk)]) |v| if (v != 0) return true;
    return false;
}

fn pcm(c: *Ctx, a: usize) Error!void {
    const m = &c.mbs[a];
    m.kind = .pcm;
    m.qp = 0;
    m.qpc = .{ deblock.chromaQp(0, c.pps.chroma_qp_index_offset[0]), deblock.chromaQp(0, c.pps.chroma_qp_index_offset[1]) };
    m.nnz = @splat(16);
    m.cnnz = @splat(@splat(16));
    m.cbf = (1 << 27) - 1;
    m.coded = 0xffff;
    m.cbp = 0x2f;
    var at: usize = if (c.pps.cabac) c.eng.pcmStart() else (c.rd.at + 7) / 8;
    if (at + 384 > c.rbsp.len) return error.Malformed;
    const p = c.cur;
    const mx = a % c.wm;
    const my = a / c.wm;
    for (0..16) |y| {
        @memcpy(p.y[(my * 16 + y) * p.width + mx * 16 ..][0..16], c.rbsp[at..][0..16]);
        at += 16;
    }
    for (1..3) |comp| for (0..8) |y| {
        @memcpy(p.plane(comp)[(my * 8 + y) * (p.width / 2) + mx * 8 ..][0..8], c.rbsp[at..][0..8]);
        at += 8;
    };
    if (c.pps.cabac) {
        const set: usize = if (c.h.type == .i) 0 else 1 + @as(usize, c.h.cabac_init_idc);
        // §9.3.1.2: only the decoding engine starts again; the contexts stay.
        const ctx = c.eng.ctx;
        c.eng = cabac.Engine.init(c.rbsp, at, c.qp, set);
        c.eng.ctx = ctx;
    } else c.rd.at = at * 8;
    c.last_dqp = false;
}

// --- Motion (§8.4.1) ---

const NbMv = struct { avail: bool, ref: i8 = -1, mv: Mv = .{ 0, 0 } };

fn nbMv(c: *const Ctx, cur: *const Cur, x: i32, y: i32, list: usize) NbMv {
    var inside = false;
    const nb = nb4(c, cur.addr, x, y, &inside) orelse return .{ .avail = false };
    const m = &c.mbs[nb.mb];
    if (inside and (cur.done >> @intCast(nb.blk)) & 1 == 0) return .{ .avail = false };
    if (!inside and m.intra()) return .{ .avail = true };
    const r = m.ref[list][pic.quad(nb.blk)];
    if (r < 0) return .{ .avail = true };
    return .{ .avail = true, .ref = r, .mv = m.mv[list][nb.blk] };
}

fn median(a: i16, b: i16, cc: i16) i16 {
    return @max(@min(a, b), @min(@max(a, b), cc));
}

/// mvpLX (§8.4.1.3) for a partition at (x, y), w×h (4×4 units), in `list` with `ref`.
fn mvPred(c: *const Ctx, cur: *const Cur, x: u8, y: u8, w: u8, h: u8, list: usize, ref: i8) Mv {
    const xi: i32 = x;
    const yi: i32 = y;
    const a = nbMv(c, cur, xi - 1, yi, list);
    var b = nbMv(c, cur, xi, yi - 1, list);
    var cc = nbMv(c, cur, xi + w, yi - 1, list);
    if (!cc.avail) cc = nbMv(c, cur, xi - 1, yi - 1, list);
    // Directional (8.4.1.3 step 2): 16×8 and 8×16 partitions.
    if (w == 4 and h == 2) {
        if (y == 0 and b.ref == ref) return b.mv;
        if (y == 2 and a.ref == ref) return a.mv;
    } else if (w == 2 and h == 4) {
        if (x == 0 and a.ref == ref) return a.mv;
        if (x == 2 and cc.ref == ref) return cc.mv;
    }
    if (!b.avail and !cc.avail and a.avail) {
        b = a;
        cc = a;
    }
    const ma = a.ref == ref;
    const mb_ = b.ref == ref;
    const mc_ = cc.ref == ref;
    const count = @as(u8, @intFromBool(ma)) + @intFromBool(mb_) + @intFromBool(mc_);
    if (count == 1) return if (ma) a.mv else if (mb_) b.mv else cc.mv;
    return .{ median(a.mv[0], b.mv[0], cc.mv[0]), median(a.mv[1], b.mv[1], cc.mv[1]) };
}

fn setMotion(c: *Ctx, cur: *Cur, x: usize, y: usize, w: usize, h: usize, refs: [2]i8, mvs: [2]Mv) void {
    const m = &c.mbs[cur.addr];
    for (y..y + h) |yy| for (x..x + w) |xx| {
        const b = yy * 4 + xx;
        const q = pic.quad(b);
        for (0..2) |l| {
            m.ref[l][q] = refs[l];
            m.mv[l][b] = if (refs[l] >= 0) mvs[l] else .{ 0, 0 };
            m.ref_pic[l][q] = if (refs[l] >= 0) c.refs[l][@intCast(refs[l])].pic.id else -1;
        }
        cur.done |= @as(u16, 1) << @intCast(b);
    };
}

fn addMv(p: Mv, d: [2]i32) Error!Mv {
    const x = @as(i32, p[0]) + d[0];
    const y = @as(i32, p[1]) + d[1];
    // Annex A's limits: ±2048 samples across, ±512 down at the levels we take.
    if (x < -8192 or x > 8191 or y < -2048 or y > 2047) return error.Malformed;
    return .{ @intCast(x), @intCast(y) };
}

fn skipMb(c: *Ctx, a: usize) Error!void {
    var cur: Cur = .{ .addr = a };
    const m = &c.mbs[a];
    m.skip = true;
    m.kind = .inter;
    m.qp = @intCast(c.qp);
    m.qpc = .{ deblock.chromaQp(c.qp, c.pps.chroma_qp_index_offset[0]), deblock.chromaQp(c.qp, c.pps.chroma_qp_index_offset[1]) };
    if (isB(c)) {
        m.direct16 = true;
        try direct(c, &cur, 0, 4);
    } else {
        if (c.refs[0].len == 0) return error.Malformed;
        // P_Skip (§8.4.1.1).
        const na = nbMv(c, &cur, -1, 0, 0);
        const nbb = nbMv(c, &cur, 0, -1, 0);
        var mv: Mv = .{ 0, 0 };
        if (na.avail and nbb.avail and !(na.ref == 0 and na.mv[0] == 0 and na.mv[1] == 0) and !(nbb.ref == 0 and nbb.mv[0] == 0 and nbb.mv[1] == 0)) {
            mv = mvPred(c, &cur, 0, 0, 4, 4, 0, 0);
        }
        setMotion(c, &cur, 0, 0, 4, 4, .{ 0, -1 }, .{ mv, .{ 0, 0 } });
    }
    try predictInter(c, &cur);
}

/// The difference of two order counts held to −128..127 (tb and td, 8-198 to 8-202).
pub fn pocDiff(a: i32, b: i32) i32 {
    return @intCast(std.math.clamp(@as(i64, a) - b, -128, 127));
}

fn minPositive(x: i8, y: i8) i8 {
    return if (x >= 0 and y >= 0) @min(x, y) else @max(x, y);
}

/// The co-located 4×4 block's motion (§8.4.1.2.1, frames): `blk` raster in the macroblock.
fn colocated(c: *const Ctx, a: usize, blk: usize) struct { mv: Mv, ref: i8, id: i32 } {
    const col = &c.refs[1][0].pic.col[a];
    const corners = [4]usize{ 0, 3, 12, 15 };
    const b = if (c.sps.direct_8x8_inference) corners[pic.quad(blk)] else blk;
    const q = pic.quad(b);
    if (col.intra) return .{ .mv = .{ 0, 0 }, .ref = -1, .id = -1 };
    const l: usize = if (col.ref[0][q] >= 0) 0 else 1;
    return .{ .mv = col.mv[l][b], .ref = col.ref[l][q], .id = col.ref_id[l][q] };
}

/// B_Skip, B_Direct_16x16 (`quads` 0..4) or one B_Direct_8x8 (`q0`, 1): direct motion (§8.4.1.2).
fn direct(c: *Ctx, cur: *Cur, q0: usize, nq: usize) Error!void {
    if (c.refs[0].len == 0 or c.refs[1].len == 0) return error.Malformed;
    const a = cur.addr;
    if (c.h.direct_spatial) {
        // The whole macroblock's neighbours, whatever the sub-macroblock (6.4.11.7: predPartWidth 16).
        var refs: [2]i8 = undefined;
        var mvs: [2]Mv = undefined;
        for (0..2) |l| {
            const na = nbMv(c, cur, -1, 0, l);
            const nbb = nbMv(c, cur, 0, -1, l);
            var nc = nbMv(c, cur, 4, -1, l);
            if (!nc.avail) nc = nbMv(c, cur, -1, -1, l);
            refs[l] = minPositive(na.ref, minPositive(nbb.ref, nc.ref));
        }
        const zero = refs[0] < 0 and refs[1] < 0;
        if (zero) refs = .{ 0, 0 };
        for (0..2) |l| mvs[l] = if (zero or refs[l] < 0) .{ 0, 0 } else mvPred(c, cur, 0, 0, 4, 4, l, refs[l]);
        const short = c.refs[1][0].long == false;
        for (q0..q0 + nq) |q| for (0..4) |k| {
            const blk = ((q >> 1) * 8) + (q & 1) * 2 + (k & 1) + (k >> 1) * 4;
            var mv = mvs;
            const col = colocated(c, a, blk);
            const col_zero = short and col.ref == 0 and col.mv[0] >= -1 and col.mv[0] <= 1 and col.mv[1] >= -1 and col.mv[1] <= 1;
            for (0..2) |l| if (refs[l] == 0 and col_zero) {
                mv[l] = .{ 0, 0 };
            };
            setMotion(c, cur, blk % 4, blk / 4, 1, 1, refs, mv);
        };
        return;
    }
    // Temporal (§8.4.1.2.3).
    for (q0..q0 + nq) |q| for (0..4) |k| {
        const blk = ((q >> 1) * 8) + (q & 1) * 2 + (k & 1) + (k >> 1) * 4;
        const col = colocated(c, a, blk);
        var r0: i8 = 0;
        if (col.ref >= 0) {
            r0 = -1;
            for (c.refs[0], 0..) |r, i| if (r.pic.id == col.id) {
                r0 = @intCast(i);
                break;
            };
            if (r0 < 0) return error.Malformed;
        }
        const p0 = c.refs[0][@intCast(r0)];
        const p1 = c.refs[1][0];
        const tb = pocDiff(c.cur.poc, p0.poc);
        const td = pocDiff(p1.poc, p0.poc);
        var mv0 = col.mv;
        var mv1: Mv = .{ 0, 0 };
        if (!(p0.long or td == 0)) {
            const tx = @divTrunc(16384 + @as(i32, @intCast(@abs(@divTrunc(td, 2)))), td);
            const dsf = std.math.clamp((tb * tx + 32) >> 6, -1024, 1023);
            for (0..2) |i| {
                const v = (dsf * col.mv[i] + 128) >> 8;
                mv0[i] = @intCast(std.math.clamp(v, -32768, 32767));
                mv1[i] = @intCast(std.math.clamp(v - col.mv[i], -32768, 32767));
            }
        }
        setMotion(c, cur, blk % 4, blk / 4, 1, 1, .{ r0, 0 }, .{ mv0, mv1 });
    };
}

fn interMotion(c: *Ctx, cur: *Cur) Error!void {
    const m = &c.mbs[cur.addr];
    if (m.direct16) {
        try direct(c, cur, 0, 4);
        return;
    }
    for (cur.parts[0..cur.nparts]) |*p| {
        if (p.direct) {
            try direct(c, cur, (p.y / 2) * 2 + p.x / 2, 1);
            continue;
        }
        var mvs: [2]Mv = .{ .{ 0, 0 }, .{ 0, 0 } };
        for (0..2) |l| {
            if (p.ref[l] < 0) continue;
            if (p.ref[l] >= c.refs[l].len) return error.Malformed;
            mvs[l] = try addMv(mvPred(c, cur, p.x, p.y, p.w, p.h, l, p.ref[l]), p.mvd[l]);
        }
        setMotion(c, cur, p.x, p.y, p.w, p.h, p.ref, mvs);
    }
}

// --- Inter prediction (§8.4.2) ---

fn weighted(c: *const Ctx, comp: usize, refs: [2]i8, p0: []const u8, p1: []const u8, out: []u8) void {
    const h = c.h;
    const bi = refs[0] >= 0 and refs[1] >= 0;
    const explicit = (h.type == .p and c.pps.weighted_pred) or (h.type == .b and c.pps.weighted_bipred_idc == 1);
    const implicit = h.type == .b and c.pps.weighted_bipred_idc == 2 and bi;
    if (!explicit and !implicit) {
        if (bi) {
            for (out, p0, p1) |*o, a, b| o.* = @intCast((@as(u16, a) + b + 1) >> 1);
        } else @memcpy(out, if (refs[0] >= 0) p0 else p1);
        return;
    }
    var log_wd: u5 = if (comp == 0) h.luma_log2_denom else h.chroma_log2_denom;
    var w0: i32 = 1;
    var w1: i32 = 1;
    var o0: i32 = 0;
    var o1: i32 = 0;
    if (implicit) {
        log_wd = 5;
        const ww = c.implicit[@intCast(refs[0])][@intCast(refs[1])];
        w0 = ww[0];
        w1 = ww[1];
    } else {
        if (refs[0] >= 0) {
            const wt = h.weights[0][@intCast(refs[0])];
            w0 = wt.w[comp];
            o0 = wt.o[comp];
        }
        if (refs[1] >= 0) {
            const wt = h.weights[1][@intCast(refs[1])];
            w1 = wt.w[comp];
            o1 = wt.o[comp];
        }
    }
    if (bi) {
        for (out, p0, p1) |*o, a, b| {
            const v = ((@as(i32, a) * w0 + @as(i32, b) * w1 + (@as(i32, 1) << log_wd)) >> (log_wd + 1)) + ((o0 + o1 + 1) >> 1);
            o.* = @intCast(std.math.clamp(v, 0, 255));
        }
        return;
    }
    const src = if (refs[0] >= 0) p0 else p1;
    const w = if (refs[0] >= 0) w0 else w1;
    const off = if (refs[0] >= 0) o0 else o1;
    for (out, src) |*o, s| {
        const v = if (log_wd >= 1) ((@as(i32, s) * w + (@as(i32, 1) << (log_wd - 1))) >> log_wd) + off else @as(i32, s) * w + off;
        o.* = @intCast(std.math.clamp(v, 0, 255));
    }
}

/// Every 4×4 block's inter prediction written into the picture (blocks of one motion predicted together
/// only as 4×4s: the samples are the same either way, §8.4.2.2's filters reading the reference alone).
// ponytail: predicted a 4×4 block at a time, not by partition: simpler, a little slower.
fn predictInter(c: *Ctx, cur: *const Cur) Error!void {
    const m = &c.mbs[cur.addr];
    const p = c.cur;
    const mx = cur.addr % c.wm;
    const my = cur.addr / c.wm;
    for (0..16) |blk| {
        const q = pic.quad(blk);
        const refs: [2]i8 = .{ m.ref[0][q], m.ref[1][q] };
        const bx = mx * 16 + (blk % 4) * 4;
        const by = my * 16 + (blk / 4) * 4;
        var pl: [2][16]u8 = undefined;
        var pc: [2][2][4]u8 = undefined;
        for (0..2) |l| {
            if (refs[l] < 0) continue;
            const rp = c.refs[l][@intCast(refs[l])].pic;
            const mv = m.mv[l][blk];
            mc.luma(.{ .s = rp.y, .stride = rp.width, .w = rp.width, .h = rp.height }, @as(i64, @intCast(bx * 4)) + mv[0], @as(i64, @intCast(by * 4)) + mv[1], 4, 4, &pl[l], 4);
            for (0..2) |comp| {
                const cs = rp.plane(comp + 1);
                mc.chroma(.{ .s = cs, .stride = rp.width / 2, .w = rp.width / 2, .h = rp.height / 2 }, @as(i64, @intCast(bx / 2 * 8)) + mv[0], @as(i64, @intCast(by / 2 * 8)) + mv[1], 2, 2, &pc[l][comp], 2);
            }
        }
        var out: [16]u8 = undefined;
        weighted(c, 0, refs, &pl[0], &pl[1], &out);
        for (0..4) |y| @memcpy(p.y[(by + y) * p.width + bx ..][0..4], out[y * 4 ..][0..4]);
        for (0..2) |comp| {
            var oc: [4]u8 = undefined;
            weighted(c, comp + 1, refs, &pc[0][comp], &pc[1][comp], &oc);
            const cs = p.plane(comp + 1);
            for (0..2) |y| @memcpy(cs[(by / 2 + y) * (p.width / 2) + bx / 2 ..][0..2], oc[y * 2 ..][0..2]);
        }
    }
}

// --- Reconstruction ---

fn edgeLuma(c: *const Ctx, a: usize, bx: usize, by: usize, n: usize, cur: *const Cur) pred.Edge {
    // (bx, by): the block's top left in samples within the macroblock; n its size.
    const p = c.cur;
    const mx = a % c.wm;
    const my = a / c.wm;
    const x0 = mx * 16 + bx;
    const y0 = my * 16 + by;
    var e: pred.Edge = .{};
    const ok = struct {
        fn f(cc: *const Ctx, nn: ?usize) bool {
            const v = nn orelse return false;
            return !(cc.pps.constrained_intra_pred and !cc.mbs[v].intra());
        }
    }.f;
    e.has_left = if (bx > 0) true else ok(c, mbA(c, a));
    e.has_top = if (by > 0) true else ok(c, mbB(c, a));
    e.has_corner = if (bx > 0 and by > 0) true else if (bx > 0) ok(c, mbB(c, a)) else if (by > 0) ok(c, mbA(c, a)) else ok(c, mbD(c, a));
    // Top right: the block to the right of the one above.
    if (by == 0) {
        e.has_top_right = if (bx + n < 16) ok(c, mbB(c, a)) else ok(c, mbC(c, a));
    } else if (bx + n >= 16) {
        e.has_top_right = false;
    } else {
        // Inside the macroblock: decoded already when its z order is earlier.
        if (n == 4) {
            const here = pic.raster_to_z[(by / 4) * 4 + bx / 4];
            const tr = pic.raster_to_z[(by / 4 - 1) * 4 + bx / 4 + 1];
            e.has_top_right = tr < here;
        } else e.has_top_right = bx == 0; // 8×8: quadrant 2's top right is quadrant 1
    }
    _ = cur;
    if (e.has_top) for (0..n) |i| {
        e.top[1 + i] = p.y[(y0 - 1) * p.width + x0 + i];
    };
    if (e.has_top_right) for (n..2 * n) |i| {
        e.top[1 + i] = p.y[(y0 - 1) * p.width + x0 + i];
    };
    if (e.has_left) for (0..n) |i| {
        e.left[1 + i] = p.y[(y0 + i) * p.width + x0 - 1];
    };
    if (e.has_corner) {
        e.top[0] = p.y[(y0 - 1) * p.width + x0 - 1];
        e.left[0] = e.top[0];
    }
    return e;
}

fn edgeChroma(c: *const Ctx, a: usize, comp: usize) pred.Edge {
    const p = c.cur;
    const s = p.plane(comp);
    const st = p.width / 2;
    const x0 = (a % c.wm) * 8;
    const y0 = (a / c.wm) * 8;
    const ok = struct {
        fn f(cc: *const Ctx, nn: ?usize) bool {
            const v = nn orelse return false;
            return !(cc.pps.constrained_intra_pred and !cc.mbs[v].intra());
        }
    }.f;
    var e: pred.Edge = .{ .has_left = ok(c, mbA(c, a)), .has_top = ok(c, mbB(c, a)), .has_corner = ok(c, mbD(c, a)) };
    if (e.has_top) for (0..8) |i| {
        e.top[1 + i] = s[(y0 - 1) * st + x0 + i];
    };
    if (e.has_left) for (0..8) |i| {
        e.left[1 + i] = s[(y0 + i) * st + x0 - 1];
    };
    if (e.has_corner) {
        e.top[0] = s[(y0 - 1) * st + x0 - 1];
        e.left[0] = e.top[0];
    }
    return e;
}

/// predIntraNxNPredMode (§8.3.1.1, §8.3.2.1) for the block at (x, y) in 4×4 units.
fn predMode(c: *const Ctx, a: usize, x: i32, y: i32, eight: bool) u4 {
    var modes: [2]u4 = undefined;
    for (0..2) |k| {
        var inside = false;
        // 8×8: the neighbouring 8×8's 4×4 that §8.3.2.1 names (n 1 for A: its top right; n 2 for B: its
        // bottom left).
        const nx = if (k == 0) x - 1 else x;
        const ny = if (k == 0) y else y - 1;
        const nb = nb4(c, a, nx, ny, &inside) orelse return 2;
        const m = &c.mbs[nb.mb];
        if (!inside and (!m.intra() or m.kind == .pcm)) {
            if (!m.intra() and c.pps.constrained_intra_pred) return 2;
            modes[k] = 2;
            continue;
        }
        if (!inside and m.kind != .i4x4 and m.kind != .i8x8) {
            modes[k] = 2;
            continue;
        }
        var blk = nb.blk;
        if (eight and m.kind == .i4x4) {
            // Intra4x4PredMode[luma8x8BlkIdxN * 4 + n]: raster of that 4×4.
            const q = pic.quad(blk);
            const qx = (q & 1) * 2;
            const qy = (q >> 1) * 2;
            blk = if (k == 0) qy * 4 + qx + 1 else (qy + 1) * 4 + qx;
        }
        modes[k] = m.i_modes[blk];
    }
    return @min(modes[0], modes[1]);
}

fn addLuma4(c: *Ctx, cur: *Cur, blk: usize, list: usize, dst: []u8, stride: usize) void {
    var co: [16]i32 = undefined;
    const sc = &cur.luma[blk];
    for (0..16) |k| co[params.zigzag4[k]] = sc[k];
    const is16 = cur.intra and cur.i_type != 0;
    if (is16) co[0] = cur.luma_dc[blk];
    var any = is16 and co[0] != 0;
    for (co[@intFromBool(is16)..]) |v| any = any or v != 0;
    if (!any) return;
    transform.scale4(&co, &c.scales.s4[list][@intCast(@mod(c.qp, 6))], c.qp, is16);
    transform.idct4Add(&co, dst, stride);
}

fn reconstruct(c: *Ctx, cur: *Cur) Error!void {
    const m = &c.mbs[cur.addr];
    const p = c.cur;
    const a = cur.addr;
    const mx = a % c.wm;
    const my = a / c.wm;
    const ys = p.width;
    const ybase = my * 16 * ys + mx * 16;
    const inter_list: usize = if (cur.intra) 0 else 3;
    if (!cur.intra) try predictInter(c, cur);
    const qp6: usize = @intCast(@mod(c.qp, 6));
    if (cur.intra and cur.i_type != 0) {
        // Intra_16x16: its DC transformed first (8.5.10).
        var dc: [16]i32 = undefined;
        for (0..16) |k| dc[params.zigzag4[k]] = cur.luma_dc[k];
        transform.lumaDc(&dc, c.scales.s4[0][qp6][0], c.qp);
        cur.luma_dc = dc;
        const mode: u2 = @intCast((cur.i_type - 1) % 4);
        const e = edgeLuma(c, a, 0, 0, 16, cur);
        if ((mode == 0 and !e.has_top) or (mode == 1 and !e.has_left) or (mode == 3 and !(e.has_top and e.has_left and e.has_corner))) return error.Malformed;
        pred.luma16(mode, &e, p.y[ybase..], ys);
        for (0..16) |blk| addLuma4(c, cur, blk, 0, p.y[ybase + (blk / 4) * 4 * ys + (blk % 4) * 4 ..], ys);
        m.i_modes = @splat(2);
    } else if (cur.intra and cur.t8x8) {
        for (0..4) |q| {
            const x: i32 = @intCast((q & 1) * 2);
            const y: i32 = @intCast((q >> 1) * 2);
            const pm = predMode(c, a, x, y, true);
            const mode: u4 = if (cur.rem_modes[q]) |r| (if (r < pm) r else @as(u4, r) + 1) else pm;
            for (0..2) |dy| for (0..2) |dx| {
                m.i_modes[@as(usize, @intCast(y)) * 4 + @as(usize, @intCast(x)) + dy * 4 + dx] = mode;
            };
            const bx: usize = (q & 1) * 8;
            const by: usize = (q >> 1) * 8;
            var e = edgeLuma(c, a, bx, by, 8, cur);
            try checkMode(mode, &e);
            pred.fillTopRight(8, &e);
            pred.filter8(&e);
            const dst = p.y[ybase + by * ys + bx ..];
            pred.angular(8, mode, &e, dst, ys);
            try add8(c, cur, q, 0, dst, ys);
        }
    } else if (cur.intra) {
        for (0..16) |z| {
            const blk = pic.z_to_raster[z];
            const x: i32 = @intCast(blk % 4);
            const y: i32 = @intCast(blk / 4);
            const pm = predMode(c, a, x, y, false);
            const mode: u4 = if (cur.rem_modes[z]) |r| (if (r < pm) r else @as(u4, r) + 1) else pm;
            m.i_modes[blk] = mode;
            const bx: usize = @as(usize, @intCast(x)) * 4;
            const by: usize = @as(usize, @intCast(y)) * 4;
            var e = edgeLuma(c, a, bx, by, 4, cur);
            try checkMode(mode, &e);
            pred.fillTopRight(4, &e);
            const dst = p.y[ybase + by * ys + bx ..];
            pred.angular(4, mode, &e, dst, ys);
            addLuma4(c, cur, blk, 0, dst, ys);
        }
    } else if (cur.t8x8) {
        for (0..4) |q| try add8(c, cur, q, 1, p.y[ybase + (q >> 1) * 8 * ys + (q & 1) * 8 ..], ys);
    } else {
        for (0..16) |blk| addLuma4(c, cur, blk, inter_list, p.y[ybase + (blk / 4) * 4 * ys + (blk % 4) * 4 ..], ys);
    }
    // Chroma.
    const cst = p.width / 2;
    const cbase = my * 8 * cst + mx * 8;
    for (0..2) |comp| {
        const cs = p.plane(comp + 1);
        if (cur.intra) {
            const e = edgeChroma(c, a, comp + 1);
            const cm = cur.chroma_mode;
            if ((cm == 1 and !e.has_left) or (cm == 2 and !e.has_top) or (cm == 3 and !(e.has_left and e.has_top and e.has_corner))) return error.Malformed;
            pred.chroma(cm, &e, cs[cbase..], cst);
        }
        if (cur.cbp >> 4 == 0) continue;
        const qpc: i32 = m.qpc[comp];
        const list: usize = (if (cur.intra) @as(usize, 1) else 4) + comp;
        const qc6: usize = @intCast(@mod(qpc, 6));
        var dc = cur.cdc[comp];
        transform.chromaDc(&dc, c.scales.s4[list][qc6][0], qpc);
        for (0..4) |k| {
            var co: [16]i32 = undefined;
            for (0..16) |i| co[params.zigzag4[i]] = cur.cac[comp][k][i];
            co[0] = dc[k];
            var any = false;
            for (co) |v| any = any or v != 0;
            if (!any) continue;
            transform.scale4(&co, &c.scales.s4[list][qc6], qpc, true);
            transform.idct4Add(&co, cs[cbase + (k / 2) * 4 * cst + (k % 2) * 4 ..], cst);
        }
    }
}

fn checkMode(mode: u4, e: *const pred.Edge) Error!void {
    const ok = switch (mode) {
        0, 3, 7 => e.has_top,
        1, 8 => e.has_left,
        2 => true,
        else => e.has_top and e.has_left and e.has_corner,
    };
    if (!ok) return error.Malformed;
}

fn add8(c: *Ctx, cur: *Cur, q: usize, list: usize, dst: []u8, stride: usize) Error!void {
    var co: [64]i32 = undefined;
    var any = false;
    for (0..64) |k| {
        co[params.zigzag8[k]] = cur.luma8[q][k];
        any = any or cur.luma8[q][k] != 0;
    }
    if (!any) return;
    transform.scale8(&co, &c.scales.s8[list][@intCast(@mod(c.qp, 6))], c.qp);
    transform.idct8Add(&co, dst, stride);
}
