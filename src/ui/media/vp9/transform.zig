// SPDX-License-Identifier: MIT

//! VP9's inverse transforms (VP9 Bitstream & Decoding Process Specification v0.6 §8.7): the DCT of 4 to 32
//! points as the specification writes it (bit-reversed input, butterflies B and Hadamards H), the ADST of 4,
//! 8 and 16 points, the Walsh-Hadamard of lossless frames, and the 2D transform of a block's dequantized
//! coefficients (§8.7.2), rows then columns. Values are kept in i64 and added wrapping: a conformant stream
//! stays within 8 + BitDepth bits (§8.7.1.1), a hostile one gives wrong pixels, never a trap.

const std = @import("std");
const tables = @import("tables.zig");

/// The transform types of §6.4.25: which of rows and columns are ADSTs.
pub const TxType = enum(u2) { dct_dct = 0, adst_dct = 1, dct_adst = 2, adst_adst = 3 };

fn cos64(angle: i32) i64 {
    const a: usize = @intCast(angle & 127);
    if (a <= 32) return tables.cos64_lookup[a];
    if (a <= 64) return -@as(i64, tables.cos64_lookup[64 - a]);
    if (a <= 96) return -@as(i64, tables.cos64_lookup[a - 64]);
    return tables.cos64_lookup[128 - a];
}

fn sin64(angle: i32) i64 {
    return cos64(angle - 32);
}

/// Round2 of §2: half up, arithmetic shift.
fn round2(x: i64, n: u6) i64 {
    if (n == 0) return x;
    return (x +% (@as(i64, 1) << (n - 1))) >> n;
}

fn brev(bits: u3, x: usize) usize {
    var t: usize = 0;
    for (0..bits) |i| t |= (x >> @intCast(i) & 1) << @intCast(bits - 1 - i);
    return t;
}

const Arrays = struct {
    t: [32]i64 = undefined,
    s: [32]i64 = undefined,

    fn b(z: *Arrays, a: usize, c: usize, angle: i32, flip: bool) void {
        const x = z.t[a] *% cos64(angle) -% z.t[c] *% sin64(angle);
        const y = z.t[a] *% sin64(angle) +% z.t[c] *% cos64(angle);
        z.t[a] = round2(x, 14);
        z.t[c] = round2(y, 14);
        if (flip) std.mem.swap(i64, &z.t[a], &z.t[c]);
    }

    fn h(z: *Arrays, a0: usize, c0: usize, flip: bool) void {
        const a = if (flip) c0 else a0;
        const c = if (flip) a0 else c0;
        const x = z.t[a];
        const y = z.t[c];
        z.t[a] = x +% y;
        z.t[c] = x -% y;
    }

    fn sb(z: *Arrays, a: usize, c: usize, angle: i32, flip: bool) void {
        z.s[a] = z.t[a] *% cos64(angle) -% z.t[c] *% sin64(angle);
        z.s[c] = z.t[a] *% sin64(angle) +% z.t[c] *% cos64(angle);
        if (flip) std.mem.swap(i64, &z.s[a], &z.s[c]);
    }

    fn sh(z: *Arrays, a: usize, c: usize) void {
        const x = z.s[a];
        const y = z.s[c];
        z.t[a] = round2(x +% y, 14);
        z.t[c] = round2(x -% y, 14);
    }

    /// §8.7.1.2 and §8.7.1.3: the inverse DCT of 2^n points.
    fn dct(z: *Arrays, n: u3) void {
        const copy = z.t;
        for (0..@as(usize, 1) << n) |i| z.t[i] = copy[brev(n, i)];
        z.dctPermuted(n);
    }

    fn dctPermuted(z: *Arrays, n: u3) void {
        const n0: usize = @as(usize, 1) << n;
        const n1 = n0 >> 1;
        const n2 = n0 >> 2;
        const n3 = n0 >> 3;
        const ni: usize = n;
        if (n == 2) z.b(0, 1, 16, true) else z.dctPermuted(n - 1);
        for (0..n2) |i| z.b(n1 + i, n0 - 1 - i, 32 - @as(i32, @intCast(brev(5, n1 + i))), false);
        if (n >= 3) for (0..n3) |i| for (0..2) |j| z.h(n1 + 4 * i + 2 * j, n1 + 1 + 4 * i + 2 * j, j == 1);
        if (n == 5) {
            for (0..2) |i| for (0..2) |j| {
                const ii: i32 = @intCast(i);
                const jj: i32 = @intCast(j);
                z.b(n0 - ni + 3 - n2 * j - 4 * i, n1 + ni - 4 + n2 * j + 4 * i, 28 - 16 * ii + 56 * jj, true);
            };
            for (0..2) |i| for (0..4) |j| z.h(n1 + n3 * j + i, n1 + n2 - 5 + n3 * j - i, j & 1 == 1);
        }
        if (n >= 4) {
            for (0..@as(usize, @intFromBool(n == 5)) + 1) |i| for (0..2) |j| {
                const jj: i32 = @intCast(j);
                z.b(n0 - ni + 2 - i - n2 * j, n1 + ni - 3 + i + n2 * j, 24 + 48 * jj, true);
            };
            for (0..2 * ni - 6) |i| for (0..2) |j| z.h(n1 + n2 * j + i, n1 + n2 - 1 + n2 * j - i, j & 1 == 1);
        }
        if (n >= 3) for (0..n3) |i| z.b(n0 - n3 - 1 - i, n1 + n3 + i, 16, true);
        for (0..n1) |i| z.h(i, n0 - 1 - i, false);
    }

    /// §8.7.1.4: the ADST's input permutation.
    fn adstIn(z: *Arrays, n: u3) void {
        const n0: usize = @as(usize, 1) << n;
        const copy = z.t;
        for (0..n0 >> 1) |i| {
            z.t[2 * i] = copy[n0 - 1 - 2 * i];
            z.t[2 * i + 1] = copy[2 * i];
        }
    }

    /// §8.7.1.5: the ADST's output permutation.
    fn adstOut(z: *Arrays, n: u3) void {
        const copy = z.t;
        if (n == 4) {
            for (0..2) |a| for (0..2) |b_| for (0..2) |c| for (0..2) |d| {
                z.t[8 * a + 4 * b_ + 2 * c + d] = copy[8 * (d ^ c) + 4 * (c ^ b_) + 2 * (b_ ^ a) + a];
            };
        } else {
            for (0..2) |a| for (0..2) |b_| for (0..2) |c| {
                z.t[4 * a + 2 * b_ + c] = copy[4 * (c ^ b_) + 2 * (b_ ^ a) + a];
            };
        }
    }

    /// §8.7.1.6.
    fn adst4(z: *Arrays) void {
        const s1_9 = 5283;
        const s2_9 = 9929;
        const s3_9 = 13377;
        const s4_9 = 15212;
        const t = &z.t;
        var s0 = s1_9 *% t[0];
        var s1 = s2_9 *% t[0];
        var s2 = s3_9 *% t[1];
        var s3 = s4_9 *% t[2];
        const s4 = s1_9 *% t[2];
        const s5 = s2_9 *% t[3];
        const s6 = s4_9 *% t[3];
        const v = t[0] -% t[2] +% t[3];
        const s7 = s3_9 *% v;
        const x0 = s0 +% s3 +% s5;
        const x1 = s1 -% s4 -% s6;
        const x2 = s7;
        const x3 = s2;
        s0 = x0 +% x3;
        s1 = x1 +% x3;
        s2 = x2;
        s3 = x0 +% x1 -% x3;
        t[0] = round2(s0, 14);
        t[1] = round2(s1, 14);
        t[2] = round2(s2, 14);
        t[3] = round2(s3, 14);
    }

    /// §8.7.1.7.
    fn adst8(z: *Arrays) void {
        z.adstIn(3);
        for (0..4) |i| z.sb(2 * i, 1 + 2 * i, 30 - 8 * @as(i32, @intCast(i)), true);
        for (0..4) |i| z.sh(i, 4 + i);
        for (0..2) |i| z.sb(4 + 3 * i, 5 + i, 24 - 16 * @as(i32, @intCast(i)), true);
        for (0..2) |i| z.sh(4 + i, 6 + i);
        for (0..2) |i| z.h(i, 2 + i, false);
        for (0..2) |i| z.b(2 + 4 * i, 3 + 4 * i, 16, true);
        z.adstOut(3);
        for (0..4) |i| z.t[1 + 2 * i] = 0 -% z.t[1 + 2 * i];
    }

    /// §8.7.1.8.
    fn adst16(z: *Arrays) void {
        z.adstIn(4);
        for (0..8) |i| z.sb(2 * i, 1 + 2 * i, 31 - 4 * @as(i32, @intCast(i)), true);
        for (0..8) |i| z.sh(i, 8 + i);
        for (0..4) |i| z.sb(8 + 2 * i, 9 + 2 * i, 28 - 16 * @as(i32, @intCast(i)), true);
        for (0..4) |i| z.sh(8 + i, 12 + i);
        for (0..4) |i| z.h(i, 4 + i, false);
        for (0..2) |i| for (0..2) |j| z.sb(4 + 8 * i + 3 * j, 5 + 8 * i + j, 24 - 16 * @as(i32, @intCast(j)), true);
        for (0..2) |i| for (0..2) |j| z.sh(4 + 8 * j + i, 6 + 8 * j + i);
        for (0..2) |i| for (0..2) |j| z.h(8 * j + i, 2 + 8 * j + i, false);
        for (0..2) |i| for (0..2) |j| z.b(2 + 4 * j + 8 * i, 3 + 4 * j + 8 * i, 48 + 64 * @as(i32, @intCast(i ^ j)), false);
        z.adstOut(4);
        for (0..2) |i| for (0..2) |j| {
            z.t[1 + 12 * j + 2 * i] = 0 -% z.t[1 + 12 * j + 2 * i];
        };
    }

    fn adst(z: *Arrays, n: u3) void {
        switch (n) {
            2 => z.adst4(),
            3 => z.adst8(),
            else => z.adst16(),
        }
    }

    /// §8.7.1.10.
    fn wht(z: *Arrays, shift: u6) void {
        const t = &z.t;
        var a = t[0] >> shift;
        var c = t[1] >> shift;
        var d = t[2] >> shift;
        var b_ = t[3] >> shift;
        a +%= c;
        d -%= b_;
        const e = (a -% d) >> 1;
        b_ = e -% b_;
        c = e -% c;
        a -%= b_;
        d +%= c;
        t[0] = a;
        t[1] = b_;
        t[2] = c;
        t[3] = d;
    }
};

/// §8.7.2: the 2D inverse transform of a 2^n × 2^n block (`n` 2 to 5) of dequantized coefficients, rows
/// first, in place, `block` row by row 2^n wide. The ADST is only for 4 to 16 points (§6.4.25 gives 32×32
/// blocks DCT_DCT); `lossless` blocks are 4×4 Walsh-Hadamard.
pub fn inverse2d(block: []i64, n: u3, tx_type: TxType, lossless: bool) void {
    const n0: usize = @as(usize, 1) << n;
    std.debug.assert(block.len >= n0 * n0 and n >= 2 and n <= 5);
    const row_adst = !lossless and n < 5 and (tx_type == .dct_adst or tx_type == .adst_adst);
    const col_adst = !lossless and n < 5 and (tx_type == .adst_dct or tx_type == .adst_adst);
    var z: Arrays = .{};
    for (0..n0) |i| {
        const row = block[i * n0 ..][0..n0];
        @memcpy(z.t[0..n0], row);
        if (lossless) z.wht(2) else if (row_adst) z.adst(n) else z.dct(n);
        @memcpy(row, z.t[0..n0]);
    }
    const shift: u6 = @min(6, @as(u6, n) + 2);
    for (0..n0) |j| {
        for (0..n0) |i| z.t[i] = block[i * n0 + j];
        if (lossless) z.wht(0) else if (col_adst) z.adst(n) else z.dct(n);
        for (0..n0) |i| block[i * n0 + j] = if (lossless) z.t[i] else round2(z.t[i], shift);
    }
}

const testing = std.testing;

test "#986: a DC-only block is flat, as libvpx's DC shortcut gives it" {
    // vpx_idct4x4_1_add: out = round14(round14(dc * cospi_16_64) * cospi_16_64), then Round2(out, 4).
    for ([_]u3{ 2, 3, 4, 5 }) |n| {
        const n0: usize = @as(usize, 1) << n;
        var block: [1024]i64 = @splat(0);
        block[0] = 640;
        inverse2d(block[0 .. n0 * n0], n, .dct_dct, false);
        const once = round2(640 * 11585, 14);
        const twice = round2(once * 11585, 14);
        const want = round2(twice, @min(6, @as(u6, n) + 2));
        for (block[0 .. n0 * n0]) |v| try testing.expectEqual(want, v);
    }
}

test "#986: lossless: the Walsh-Hadamard of a DC-only block spreads it as the 4×4 WHT does" {
    // vpx_iwht4x4_1_add: a1 = in[0] >> 2 (UNIT_QUANT_SHIFT), e1 = a1 >> 1, a1 -= e1; row 0 is a1, e1, e1, e1;
    // then each column of a1 or e1 the same way.
    var block: [16]i64 = @splat(0);
    block[0] = 400;
    inverse2d(&block, 2, .dct_dct, true);
    const a1: i64 = 400 >> 2;
    const e1 = a1 >> 1;
    const r0 = [4]i64{ a1 - e1, e1, e1, e1 };
    for (0..4) |j| {
        const e = r0[j] >> 1;
        const col = [4]i64{ r0[j] - e, e, e, e };
        for (0..4) |i| try testing.expectEqual(col[i], block[i * 4 + j]);
    }
}

test "#986: hostile coefficients wrap, never trap; zeros stay zeros" {
    inline for (.{ TxType.dct_dct, .adst_dct, .dct_adst, .adst_adst }) |tt| {
        for ([_]u3{ 2, 3, 4, 5 }) |n| {
            const n0: usize = @as(usize, 1) << n;
            var block: [1024]i64 = @splat(std.math.maxInt(i64));
            inverse2d(block[0 .. n0 * n0], n, tt, false);
            var zeros: [1024]i64 = @splat(0);
            inverse2d(zeros[0 .. n0 * n0], n, tt, n == 2);
            for (zeros[0 .. n0 * n0]) |v| try testing.expectEqual(0, v);
        }
    }
}

test "#986: an ADST of one coefficient differs from the DCT's flat result (rows and columns chosen apart)" {
    var a: [64]i64 = @splat(0);
    a[0] = 1000;
    var d = a;
    inverse2d(&a, 3, .adst_adst, false);
    inverse2d(&d, 3, .dct_dct, false);
    try testing.expect(!std.mem.eql(i64, &a, &d));
    // ADST rows only: each row the same, columns flat (DCT).
    var r: [64]i64 = @splat(0);
    r[0] = 1000;
    inverse2d(&r, 3, .dct_adst, false);
    for (1..8) |i| try testing.expectEqualSlices(i64, r[0..8], r[i * 8 ..][0..8]);
}
