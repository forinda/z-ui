// SPDX-License-Identifier: MIT

//! H.264's CABAC (Rec. ITU-T H.264 §9.3): the context variables'
//! initialization (§9.3.1.1), the arithmetic decoder (DecodeDecision,
//! DecodeBypass, DecodeTerminate, §9.3.3.2), and the binarizations of the
//! syntax elements whose contexts don't depend on the neighbours (those
//! that do take their ctxIdxInc from the caller, mb.zig): macroblock and
//! sub-macroblock types (Tables 9-36, 9-37), unary and Exp-Golomb values,
//! motion vector differences (UEG3) and residual blocks (§7.3.5.3.3) with
//! their significance maps and levels (UEG0).
//!
//! Untrusted input: the decoder reads zeros past its bytes (the slice's
//! end), as an encoder's padding would; a value's Exp-Golomb suffix longer
//! than its type holds is `Malformed`.

const std = @import("std");
const bits = @import("bits.zig");
const tab = @import("cabac_tables.zig");

const Error = bits.Error;

pub const Ctx = struct { state: u8, mps: u1 };

pub const Engine = struct {
    b: []const u8,
    at: usize,
    range: u32,
    offset: u32,
    ctx: [1024]Ctx,

    /// The engine started at byte `start` of the slice data (§9.3.1.2), its contexts for a slice of `qp`;
    /// `init_set` 0 for I slices, 1 + cabac_init_idc for P and B.
    pub fn init(b: []const u8, start: usize, qp: i32, init_set: usize) Engine {
        var e: Engine = .{ .b = b, .at = start * 8, .range = 510, .offset = 0, .ctx = undefined };
        const q = std.math.clamp(qp, 0, 51);
        for (&e.ctx, 0..) |*c, i| {
            const mn = tab.init[i][init_set];
            const pre = std.math.clamp(((@as(i32, mn[0]) * q) >> 4) + mn[1], 1, 126);
            c.* = if (pre <= 63) .{ .state = @intCast(63 - pre), .mps = 0 } else .{ .state = @intCast(pre - 64), .mps = 1 };
        }
        for (0..9) |_| e.offset = (e.offset << 1) | e.bit();
        return e;
    }

    fn bit(e: *Engine) u32 {
        const at = e.at;
        e.at += 1;
        if (at >= e.b.len * 8) return 0;
        return (e.b[at >> 3] >> @intCast(7 - (at & 7))) & 1;
    }

    /// Whether the engine has read past the slice's bytes by more than its 9-bit window: data cut short.
    pub fn overrun(e: *const Engine) bool {
        return e.at > e.b.len * 8 + 16;
    }

    /// DecodeDecision (§9.3.3.2.1).
    pub fn decision(e: *Engine, i: usize) u1 {
        const c = &e.ctx[i];
        const q = (e.range >> 6) & 3;
        const lps: u32 = tab.range_lps[c.state][q];
        e.range -= lps;
        var b: u1 = undefined;
        if (e.offset >= e.range) {
            b = 1 - c.mps;
            e.offset -= e.range;
            e.range = lps;
            if (c.state == 0) c.mps = 1 - c.mps;
            c.state = tab.trans_lps[c.state];
        } else {
            b = c.mps;
            c.state = tab.trans_mps[c.state];
        }
        while (e.range < 256) {
            e.range <<= 1;
            e.offset = (e.offset << 1) | e.bit();
        }
        return b;
    }

    /// DecodeBypass (§9.3.3.2.3).
    pub fn bypass(e: *Engine) u1 {
        e.offset = (e.offset << 1) | e.bit();
        if (e.offset >= e.range) {
            e.offset -= e.range;
            return 1;
        }
        return 0;
    }

    /// DecodeTerminate (§9.3.3.2.4): end_of_slice_flag, I_PCM's bin.
    pub fn terminate(e: *Engine) u1 {
        e.range -= 2;
        if (e.offset >= e.range) return 1;
        while (e.range < 256) {
            e.range <<= 1;
            e.offset = (e.offset << 1) | e.bit();
        }
        return 0;
    }

    /// The byte the I_PCM samples start at after its terminating bin (§9.3.1.2, §9.3.4.5): the encoder's
    /// flush (§9.3.4.6) ends where the decoder's 9-bit window does, then pcm_alignment_zero_bits pad to a
    /// byte; a window ending on a byte boundary starts the samples at that byte (review of #1109: an
    /// encoder replay ending both at bit 32 puts PCM at byte 4).
    // ponytail: no encoder at hand writes I_PCM in CABAC; checked against that replay, not a stream.
    pub fn pcmStart(e: *const Engine) usize {
        return (e.at + 7) / 8;
    }

    /// k-th order Exp-Golomb, bypass coded (§9.3.2.3).
    fn expGolomb(e: *Engine, k_in: u5) Error!u32 {
        var k = k_in;
        var v: u64 = 0;
        // Security review of #988: no level or vector difference needs more than 2^25 (8-bit levels stay
        // under 2^16, vector differences under 2^15), so a suffix past it is refused, the sums it's added to
        // never past an i32.
        while (e.bypass() == 1) {
            v += @as(u64, 1) << k;
            k += 1;
            if (k > 24) return error.Malformed;
        }
        while (k > 0) {
            k -= 1;
            v += @as(u64, e.bypass()) << k;
        }
        if (v > max_suffix) return error.Malformed;
        return @intCast(v);
    }

    const max_suffix = 1 << 25;

    /// A motion vector difference component (UEG3, signed, uCoff 9): `base` ctxIdxOffset (40 or 47) and the
    /// first bin's ctxIdxInc from the neighbours' sum.
    pub fn mvd(e: *Engine, base: usize, inc0: usize) Error!i32 {
        if (e.decision(base + inc0) == 0) return 0;
        var v: u32 = 1;
        const incs = [_]usize{ 3, 4, 5, 6, 6, 6, 6, 6 };
        while (v < 9 and e.decision(base + incs[v - 1]) == 1) v += 1;
        if (v >= 9) v += try e.expGolomb(3);
        const s: i32 = @intCast(v);
        return if (e.bypass() == 1) -s else s;
    }

    /// Unary to `max` (TU) with the first bin at `first`, then `rest` for every other: ref_idx and the like.
    pub fn unary(e: *Engine, first: usize, second: usize, rest: usize, max: u32) u32 {
        if (e.decision(first) == 0) return 0;
        var v: u32 = 1;
        while (v < max) {
            if (e.decision(if (v == 1) second else rest) == 0) break;
            v += 1;
        }
        return v;
    }
};

/// The context offsets of a block category (Table 9-40): coded_block_flag, significant_coeff_flag,
/// last_significant_coeff_flag, coeff_abs_level_minus1 (frame coded).
const cat_cbf = [5]usize{ 0, 4, 8, 12, 16 };
const cat_sig = [6]usize{ 0, 15, 29, 44, 47, 0 };
const cat_abs = [6]usize{ 0, 10, 20, 30, 39, 0 };

/// Table 9-43 (frame coded): an 8×8 block's significant_coeff_flag and last_significant_coeff_flag
/// ctxIdxInc by scan position.
const sig8 = [63]u8{ 0, 1, 2, 3, 4, 5, 5, 4, 4, 3, 3, 4, 4, 4, 5, 5, 4, 4, 4, 4, 3, 3, 6, 7, 7, 7, 8, 9, 10, 9, 8, 7, 7, 6, 11, 12, 13, 11, 6, 7, 8, 9, 14, 10, 9, 8, 6, 11, 12, 13, 11, 6, 9, 14, 10, 9, 11, 12, 13, 11, 14, 10, 12 };
const last8 = [63]u8{ 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 3, 3, 3, 3, 3, 3, 3, 4, 4, 4, 4, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 6, 6, 7, 7, 7, 7, 8, 8, 8 };

/// coded_block_flag of a block category (0 to 4) with its neighbours' ctxIdxInc (condTermFlagA + 2 B).
pub fn codedBlockFlag(e: *Engine, cat: usize, inc: usize) u1 {
    return e.decision(85 + cat_cbf[cat] + inc);
}

/// residual_block_cabac's coefficients (§7.3.5.3.3) after its coded_block_flag: `out[0..max]` (scan order
/// from the block's first coefficient) filled; the count of non-zero ones returned. `cat` 0 to 5 (Table 9-42).
pub fn residual(e: *Engine, cat: usize, out: []i32, max: usize) Error!u8 {
    @memset(out[0..max], 0);
    const sig_base: usize = if (cat == 5) 402 else 105 + cat_sig[cat];
    const last_base: usize = if (cat == 5) 417 else 166 + cat_sig[cat];
    const abs_base: usize = if (cat == 5) 426 else 227 + cat_abs[cat];
    var sig: [64]bool = @splat(false);
    var n: usize = 0;
    var i: usize = 0;
    var last_found = false;
    while (i + 1 < max) : (i += 1) {
        const si: usize = if (cat == 5) sig8[i] else if (cat == 3) @min(i, 2) else i;
        if (e.decision(sig_base + si) == 1) {
            sig[i] = true;
            n += 1;
            const li: usize = if (cat == 5) last8[i] else if (cat == 3) @min(i, 2) else i;
            if (e.decision(last_base + li) == 1) {
                last_found = true;
                break;
            }
        }
    }
    if (!last_found) {
        sig[max - 1] = true;
        n += 1;
        i = max - 1;
    }
    var eq1: usize = 0;
    var gt1: usize = 0;
    var k: usize = i + 1;
    while (k > 0) {
        k -= 1;
        if (!sig[k]) continue;
        const inc0: usize = if (gt1 != 0) 0 else @min(4, 1 + eq1);
        var abs: u32 = 1;
        if (e.decision(abs_base + inc0) == 1) {
            const inc: usize = 5 + @min(4 - @as(usize, @intFromBool(cat == 3)), gt1);
            abs = 2;
            while (abs < 15 and e.decision(abs_base + inc) == 1) abs += 1;
            if (abs == 15) abs += try e.expGolomb(0);
            gt1 += 1;
        } else eq1 += 1;
        const v: i32 = @intCast(abs);
        out[k] = if (e.bypass() == 1) -v else v;
    }
    return @intCast(n);
}

test "#988: a context initialized as §9.3.1.1 says, both ways round" {
    // ctxIdx 0 (m 20, n -15) at qp 26: pre = ((20 * 26) >> 4) - 15 = 17: state 46, MPS 0.
    const e = Engine.init(&.{ 0, 0 }, 0, 26, 0);
    try std.testing.expectEqual(Ctx{ .state = 46, .mps = 0 }, e.ctx[0]);
    // ctxIdx 6 (m -28, n 127) at 26: pre = (-728 >> 4) + 127 = 81: state 17, MPS 1.
    try std.testing.expectEqual(Ctx{ .state = 17, .mps = 1 }, e.ctx[6]);
}

/// Test-only: bytes whose bypass bins, read from a fresh engine, are `bins` (most significant first). With
/// the range at 510 throughout, the bins are the binary digits of the stream's value × 512 / 510 (§9.3.3.2.3).
fn bypassStream(buf: []u8, bins: u64, n: u7) []const u8 {
    const x: u256 = (@as(u256, bins) << 1) | 1; // the middle of the bins' interval
    const t: u256 = x * 510; // n + 10 bits
    const total: usize = @as(usize, n) + 10;
    @memset(buf, 0);
    for (0..total) |i| {
        if ((t >> @intCast(total - 1 - i)) & 1 == 1) buf[i / 8] |= @as(u8, 0x80) >> @intCast(i % 8);
    }
    return buf[0 .. (total + 7) / 8 + 1];
}

test "security review of #988: an Exp-Golomb suffix past a level's range refused, never past an i32" {
    var buf: [16]u8 = undefined;
    // 30 ones, a zero, then 30 ones: 2^31 - 2, which 15 more would carry past an i32.
    const bins: u64 = ((@as(u64, 1) << 30) - 1) << 31 | ((@as(u64, 1) << 30) - 1);
    var e = Engine.init(bypassStream(&buf, bins, 61), 0, 26, 0);
    try std.testing.expectError(error.Malformed, e.expGolomb(0));
    // A small one still reads: 1, 1, 0, then 2 bits 10: 3 + 2 = 5.
    var f = Engine.init(bypassStream(&buf, 0b11010, 5), 0, 26, 0);
    try std.testing.expectEqual(@as(u32, 5), try f.expGolomb(0));
}

test "review of #1109: I_PCM's samples start at the byte the decoder's window ends on, or the next" {
    var e: Engine = .{ .b = &.{}, .at = 32, .range = 510, .offset = 0, .ctx = undefined };
    try std.testing.expectEqual(@as(usize, 4), e.pcmStart());
    e.at = 35;
    try std.testing.expectEqual(@as(usize, 5), e.pcmStart());
}
