// SPDX-License-Identifier: MIT

//! JPEG XL's transforms (ISO/IEC 18181-1 Annex I): the DCT in its scaling
//! (out[n] = in[0] + √2 Σ in[k]·cos(πk(2n+1)/2N), its unscaled forward
//! the same sums without the 1/N), every varblock's inverse (the DCTs of
//! 8 to 256 a side with their coefficients transposed to the wider side,
//! DCT 2×2, 4×4, 4×8, 8×4, the identity "Hornuss" and AFV), and the LLF
//! coefficients made from LF samples. The arrangements of the small
//! transforms follow J40 (public domain), read as a reference.
// ponytail: each 1-D transform is the plain O(N²) sum over a cosine
// table (a sample of a DCT256 costs 512 multiplies); a fast recursive
// DCT (Perera and Liu, J40's) when large varblocks show in profiles.

const std = @import("std");

/// Cosine tables by log size: `[k * N + n]` = 1 for k = 0, else
/// √2·cos(πk(2n+1)/2N). Built as first asked, kept for a decode.
pub const Tables = struct {
    by_log: [9][]f32 = @splat(&.{}),

    pub fn get(t: *Tables, arena: std.mem.Allocator, log: u4) std.mem.Allocator.Error![]const f32 {
        if (t.by_log[log].len != 0) return t.by_log[log];
        const n = @as(usize, 1) << log;
        const tab = try arena.alloc(f32, n * n);
        for (0..n) |k| for (0..n) |i| {
            tab[k * n + i] = if (k == 0) 1 else @floatCast(std.math.sqrt2 * @cos(std.math.pi * @as(f64, @floatFromInt(k * (2 * i + 1))) / @as(f64, @floatFromInt(2 * n))));
        };
        t.by_log[log] = tab;
        return tab;
    }
};

/// Inverse DCTs of the `rep` columns of `in` (2^t rows of `rep`) into
/// `out`, the same shape.
pub fn idctCols(out: []f32, in: []const f32, tab: []const f32, t: u4, rep: usize) void {
    const n = @as(usize, 1) << t;
    @memset(out[0 .. n * rep], 0);
    for (0..n) |k| {
        const src = in[k * rep ..][0..rep];
        for (0..n) |i| {
            const c = tab[k * n + i];
            const dst = out[i * rep ..][0..rep];
            for (dst, src) |*d, s| d.* += s * c;
        }
    }
}

/// Forward DCTs, unscaled (N times the inverse's inverse), of the `rep`
/// columns of `in` into `out`.
pub fn fdctCols(out: []f32, in: []const f32, tab: []const f32, t: u4, rep: usize) void {
    const n = @as(usize, 1) << t;
    @memset(out[0 .. n * rep], 0);
    for (0..n) |k| {
        const dst = out[k * rep ..][0..rep];
        for (0..n) |i| {
            const c = tab[k * n + i];
            const src = in[i * rep ..][0..rep];
            for (dst, src) |*d, s| d.* += s * c;
        }
    }
}

fn transpose(out: []f32, in: []const f32, logw: u4, logh: u4) void {
    const w = @as(usize, 1) << logw;
    const h = @as(usize, 1) << logh;
    for (0..h) |y| for (0..w) |x| {
        out[x * h + y] = in[y * w + x];
    };
}

/// The inverse DCT of a block of 2^log_rows × 2^log_cols samples, its
/// coefficients in `buf` as stored (the wider side across), the samples
/// back in `buf` row by row. `scratch` holds as many floats.
pub fn idct2d(tables: *Tables, arena: std.mem.Allocator, buf: []f32, scratch: []f32, log_rows: u4, log_cols: u4) std.mem.Allocator.Error!void {
    const n = @as(usize, 1) << (@as(u5, log_rows) + log_cols);
    const tr = try tables.get(arena, log_rows);
    const tc = try tables.get(arena, log_cols);
    // Coefficients across: the wider side's frequencies. Bring the
    // column frequencies (horizontal) down the rows of `scratch`.
    if (log_cols > log_rows) {
        transpose(scratch, buf[0..n], log_cols, log_rows); // cols tall, rows wide
    } else {
        @memcpy(scratch[0..n], buf[0..n]); // log_cols high, log_rows wide
    }
    // scratch: 2^log_cols rows (horizontal frequency) × 2^log_rows.
    idctCols(buf, scratch, tc, log_cols, @as(usize, 1) << log_rows);
    transpose(scratch, buf[0..n], log_rows, log_cols); // rows × cols, vertical frequency down
    idctCols(buf, scratch, tr, log_rows, @as(usize, 1) << log_cols);
}

/// LF2LLF's factor: 1/(cos(kπ/16n)·cos(kπ/8n)·cos(kπ/4n)·n).
fn llfScale(n: usize, k: usize) f32 {
    const nf: f64 = @floatFromInt(n);
    const kf: f64 = @floatFromInt(k);
    const p = std.math.pi * kf;
    return @floatCast(1.0 / (@cos(p / (16 * nf)) * @cos(p / (8 * nf)) * @cos(p / (4 * nf)) * nf));
}

/// A varblock's LLF coefficients from its LF samples (`buf`, 2^lr ×
/// 2^lc of them, row by row, lr and lc its sides less 3), in the
/// coefficients' layout: the wider side across.
pub fn llfFromLf(tables: *Tables, arena: std.mem.Allocator, buf: []f32, scratch: []f32, lr: u4, lc: u4) std.mem.Allocator.Error!void {
    const n = @as(usize, 1) << (@as(u5, lr) + lc);
    const rows = @as(usize, 1) << lr;
    const cols = @as(usize, 1) << lc;
    fdctCols(scratch, buf, try tables.get(arena, lr), lr, cols); // vertical frequency down
    transpose(buf[0..n], scratch[0..n], lc, lr); // cols tall: horizontal position down
    fdctCols(scratch, buf, try tables.get(arena, lc), lc, rows); // [hfreq][vfreq]
    for (0..cols) |hy| for (0..rows) |vx| {
        scratch[hy * rows + vx] *= llfScale(rows, vx) * llfScale(cols, hy);
    };
    if (lc > lr) {
        transpose(buf[0..n], scratch[0..n], lr, lc); // [vfreq][hfreq], cols across
    } else @memcpy(buf[0..n], scratch[0..n]);
}

fn aux11(out: []f32, in: []const f32, x: usize, y: usize, s2: usize) void {
    const p = y * 8 + x;
    const q = (y * 2) * 8 + x * 2;
    const c00 = in[p];
    const c01 = in[p + s2];
    const c10 = in[p + s2 * 8];
    const c11 = in[p + s2 * 9];
    out[q] = c00 + c01 + c10 + c11;
    out[q + 1] = c00 + c01 - c10 - c11;
    out[q + 8] = c00 - c01 + c10 - c11;
    out[q + 9] = c00 - c01 - c10 + c11;
}

/// DCT 2×2 (DctSelect 2).
pub fn idct11(buf: *[64]f32) void {
    var scratch: [64]f32 = undefined;
    aux11(buf, buf, 0, 0, 1);
    scratch = buf.*;
    for (0..2) |y| for (0..2) |x| aux11(&scratch, buf, x, y, 2);
    for (0..4) |y| for (0..4) |x| aux11(buf, &scratch, x, y, 4);
}

/// DCT 4×4 (DctSelect 3).
pub fn idct22(buf: *[64]f32, t4: []const f32) void {
    var scratch: [64]f32 = undefined;
    aux11(buf, buf, 0, 0, 1);
    idctCols(&scratch, buf, t4, 2, 16);
    for (0..8) |y| for (0..8) |x| {
        buf[x * 8 + y] = scratch[y * 8 + x];
    };
    idctCols(&scratch, buf, t4, 2, 16);
    for (0..4) |y| for (0..4) |x| {
        buf[y * 8 + x] = scratch[(y * 2) * 8 + x * 2];
        buf[y * 8 + x + 4] = scratch[(y * 2 + 1) * 8 + x * 2];
        buf[(y + 4) * 8 + x] = scratch[(y * 2) * 8 + x * 2 + 1];
        buf[(y + 4) * 8 + x + 4] = scratch[(y * 2 + 1) * 8 + x * 2 + 1];
    };
}

/// The identity transform, "Hornuss" (DctSelect 1).
pub fn hornuss(buf: *[64]f32) void {
    var scratch: [64]f32 = buf.*;
    aux11(&scratch, buf, 0, 0, 1);
    for (0..2) |y| for (0..2) |x| {
        const pos00 = y * 8 + x;
        const pos11 = (y + 2) * 8 + x + 2;
        var rsum: [4]f32 = @splat(0);
        for (0..4) |iy| for (0..4) |ix| {
            rsum[ix] += scratch[(y + iy * 2) * 8 + x + ix * 2];
        };
        const sample11 = scratch[pos00] - (rsum[0] + rsum[1] + rsum[2] + rsum[3] - scratch[pos00]) * 0.0625;
        scratch[pos00] = scratch[pos11];
        scratch[pos11] = 0;
        for (0..4) |iy| for (0..4) |ix| {
            buf[(4 * y + iy) * 8 + 4 * x + ix] = scratch[(y + iy * 2) * 8 + x + ix * 2] + sample11;
        };
    };
}

/// Columns 01234567 to 02461357 (`w` = 2^logw across).
fn oddEvenColumns(out: []f32, in: []const f32, logw: u4, logh: u4) void {
    const w = @as(usize, 1) << logw;
    for (0..@as(usize, 1) << logh) |y| for (0..w) |x| {
        const ox = ((x & 1) << (logw - 1)) | (x >> 1);
        out[y * w + ox] = in[y * w + x];
    };
}

fn oddEvenRows(out: []f32, in: []const f32, logw: u4, logh: u4) void {
    const w = @as(usize, 1) << logw;
    for (0..@as(usize, 1) << logh) |y| {
        const oy = ((y & 1) << (logh - 1)) | (y >> 1);
        @memcpy(out[oy * w ..][0..w], in[y * w ..][0..w]);
    }
}

/// DCT 8×4 (DctSelect 13).
pub fn idct32(buf: *[64]f32, t2: []const f32, t3: []const f32) void {
    var scratch: [64]f32 = undefined;
    const tmp = buf[0] + buf[8];
    buf[8] = buf[0] - buf[8];
    buf[0] = tmp;
    idctCols(&scratch, buf, t2, 2, 16); // as 16 wide, 4 high
    transpose(buf, &scratch, 3, 3);
    idctCols(&scratch, buf, t3, 3, 8);
    oddEvenColumns(buf, &scratch, 3, 3);
}

/// DCT 4×8 (DctSelect 12).
pub fn idct23(buf: *[64]f32, t2: []const f32, t3: []const f32) void {
    var scratch: [64]f32 = buf.*;
    scratch[0] = buf[0] + buf[8];
    scratch[8] = buf[0] - buf[8];
    transpose(buf, &scratch, 3, 3);
    idctCols(&scratch, buf, t3, 3, 8);
    transpose(buf, &scratch, 3, 3);
    idctCols(&scratch, buf, t2, 2, 16); // as 16 wide, 4 high
    oddEvenRows(buf, &scratch, 3, 3);
}

const afv_basis = [256]f32{
    0.25000000,  0.87690293,  0.00000000,  0.00000000,  0.00000000,  -0.41053776, 0.00000000,  0.00000000,
    0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,
    0.25000000,  0.22065181,  0.00000000,  0.00000000,  -0.70710678, 0.62354854,  0.00000000,  0.00000000,
    0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,
    0.25000000,  -0.10140050, 0.40670076,  -0.21255748, 0.00000000,  -0.06435072, -0.45175566, -0.30468475,
    0.30179295,  0.40824829,  0.17478670,  -0.21105601, -0.14266085, -0.13813540, -0.17437603, 0.11354987,
    0.25000000,  -0.10140050, 0.44444817,  0.30854971,  0.00000000,  -0.06435072, 0.15854504,  0.51126161,
    0.25792363,  0.00000000,  0.08126112,  0.18567181,  -0.34164468, 0.33022826,  0.07027907,  -0.07417505,
    0.25000000,  0.22065181,  0.00000000,  0.00000000,  0.70710678,  0.62354854,  0.00000000,  0.00000000,
    0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,  0.00000000,
    0.25000000,  -0.10140050, 0.00000000,  0.47067023,  0.00000000,  -0.06435072, -0.04038515, 0.00000000,
    0.16272340,  0.00000000,  0.00000000,  0.00000000,  0.73674975,  0.08755115,  -0.29210266, 0.19402893,
    0.25000000,  -0.10140050, 0.19574399,  -0.16212052, 0.00000000,  -0.06435072, 0.00741823,  -0.29048013,
    0.09520023,  0.00000000,  -0.36753980, 0.49215859,  0.24627108,  -0.07946707, 0.36238173,  -0.43519050,
    0.25000000,  -0.10140050, 0.29291001,  0.00000000,  0.00000000,  -0.06435072, 0.39351034,  -0.06578702,
    0.00000000,  -0.40824829, -0.30788221, -0.38525014, -0.08574019, -0.46133749, 0.00000000,  0.21918685,
    0.25000000,  -0.10140050, -0.40670076, -0.21255748, 0.00000000,  -0.06435072, -0.45175566, 0.30468475,
    0.30179295,  -0.40824829, -0.17478670, 0.21105601,  -0.14266085, -0.13813540, -0.17437603, 0.11354987,
    0.25000000,  -0.10140050, -0.19574399, -0.16212052, 0.00000000,  -0.06435072, 0.00741823,  0.29048013,
    0.09520023,  0.00000000,  0.36753980,  -0.49215859, 0.24627108,  -0.07946707, 0.36238173,  -0.43519050,
    0.25000000,  -0.10140050, 0.00000000,  -0.47067023, 0.00000000,  -0.06435072, 0.11074166,  0.00000000,
    -0.16272340, 0.00000000,  0.00000000,  0.00000000,  0.14883399,  0.49724647,  0.29210266,  0.55504438,
    0.25000000,  -0.10140050, 0.11379074,  -0.14642919, 0.00000000,  -0.06435072, 0.08298163,  -0.23889774,
    -0.35312385, -0.40824829, 0.48266891,  0.17419413,  -0.04768680, 0.12538059,  -0.43266080, -0.25468277,
    0.25000000,  -0.10140050, -0.44444817, 0.30854971,  0.00000000,  -0.06435072, 0.15854504,  -0.51126161,
    0.25792363,  0.00000000,  -0.08126112, -0.18567181, -0.34164468, 0.33022826,  0.07027907,  -0.07417505,
    0.25000000,  -0.10140050, -0.29291001, 0.00000000,  0.00000000,  -0.06435072, 0.39351034,  0.06578702,
    0.00000000,  0.40824829,  0.30788221,  0.38525014,  -0.08574019, -0.46133749, 0.00000000,  0.21918685,
    0.25000000,  -0.10140050, -0.11379074, -0.14642919, 0.00000000,  -0.06435072, 0.08298163,  0.23889774,
    -0.35312385, 0.40824829,  -0.48266891, -0.17419413, -0.04768680, 0.12538059,  -0.43266080, -0.25468277,
    0.25000000,  -0.10140050, 0.00000000,  0.42511496,  0.00000000,  -0.06435072, -0.45175566, 0.00000000,
    -0.60358590, 0.00000000,  0.00000000,  0.00000000,  -0.14266085, -0.13813540, 0.34875205,  0.11354987,
};

/// AFV, its corner flipped by `flipx` and `flipy` (DctSelect 14 to 17).
pub fn afv(buf: *[64]f32, t2: []const f32, t3: []const f32, flipx: bool, flipy: bool) void {
    var scratch: [64]f32 = undefined;
    var y: usize = 0;
    while (y < 8) : (y += 2) for (0..8) |x| {
        scratch[(x % 2) * 16 + (y / 2) * 4 + x / 2] = buf[y * 8 + x];
    };
    y = 1;
    while (y < 8) : (y += 2) for (0..8) |x| {
        scratch[32 + x * 4 + y / 2] = buf[y * 8 + x];
    };
    scratch[0] = (buf[0] + buf[1] + buf[8]) * 4;
    scratch[16] = buf[0] - buf[1] + buf[8];
    scratch[32] = buf[0] - buf[8];
    // AFV 4×4 through its basis.
    for (0..16) |i| {
        var sum: f32 = 0;
        for (0..16) |j| sum += scratch[j] * afv_basis[i * 16 + j];
        buf[i] = sum;
    }
    idctCols(buf[16..32], scratch[16..32], t2, 2, 4);
    idctCols(buf[32..64], scratch[32..64], t3, 3, 4);
    for (0..4) |yy| {
        for (0..4) |x| scratch[yy * 4 + x] = buf[yy * 4 + x];
        for (0..4) |x| scratch[16 + x * 4 + yy] = buf[16 + yy * 4 + x];
    }
    for (0..8) |yy| for (0..4) |x| {
        scratch[32 + x * 8 + yy] = buf[32 + yy * 4 + x];
    };
    idctCols(buf[16..32], scratch[16..32], t2, 2, 4);
    idctCols(buf[32..64], scratch[32..64], t2, 2, 8);
    @memcpy(scratch[16..64], buf[16..64]);
    const flip = [2][4]usize{ .{ 0, 1, 2, 3 }, .{ 7, 6, 5, 4 } };
    const fx: usize = @intFromBool(flipx);
    const fy: usize = @intFromBool(flipy);
    for (0..4) |yy| {
        const afv_pos = flip[fy][yy] * 8;
        const d22 = (fy * 4 + yy) * 8 + (1 - fx) * 4;
        const d23 = ((1 - fy) * 4 + yy) * 8;
        for (0..4) |x| buf[afv_pos + flip[fx][x]] = scratch[yy * 4 + x];
        for (0..4) |x| buf[d22 + x] = scratch[16 + yy * 4 + x];
        for (0..8) |x| buf[d23 + x] = scratch[32 + yy * 8 + x];
    }
}

const testing = std.testing;

test "jxl dct: a DC alone inverts to a flat block; forward unscaled is N times inverse's inverse" {
    var tables: Tables = .{};
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [128]f32 = @splat(0);
    var scratch: [128]f32 = undefined;
    buf[0] = 3;
    try idct2d(&tables, a, &buf, &scratch, 3, 4);
    for (buf) |v| try testing.expectApproxEqAbs(@as(f32, 3), v, 1e-5);
    // Round trip of one row of 8: forward / 8 undoes inverse.
    var x: [8]f32 = .{ 1, -2, 3, 0.5, 7, -1, 0, 2 };
    var f: [8]f32 = undefined;
    var back: [8]f32 = undefined;
    const t3 = try tables.get(a, 3);
    fdctCols(&f, &x, t3, 3, 1);
    for (&f) |*v| v.* /= 8;
    idctCols(&back, &f, t3, 3, 1);
    for (x, back) |w, g| try testing.expectApproxEqAbs(w, g, 1e-4);
    _ = &x;
}

test "jxl dct: a flat LF block's LLF is its DC alone" {
    var tables: Tables = .{};
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var buf: [8]f32 = @splat(5);
    var scratch: [8]f32 = undefined;
    try llfFromLf(&tables, arena_state.allocator(), &buf, &scratch, 1, 2);
    try testing.expectApproxEqAbs(@as(f32, 5), buf[0], 1e-5);
    for (buf[1..]) |v| try testing.expectApproxEqAbs(@as(f32, 0), v, 1e-5);
}

test "jxl dct: the 8×8 small transforms keep a DC flat" {
    var tables: Tables = .{};
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const t2 = try tables.get(a, 2);
    const t3 = try tables.get(a, 3);
    inline for (0..7) |which| {
        var b: [64]f32 = @splat(0);
        b[0] = 2;
        switch (which) {
            0 => idct11(&b),
            1 => idct22(&b, t2),
            2 => hornuss(&b),
            3 => idct32(&b, t2, t3),
            4 => idct23(&b, t2, t3),
            5 => afv(&b, t2, t3, false, false),
            else => afv(&b, t2, t3, true, true),
        }
        for (b) |v| try testing.expectApproxEqAbs(@as(f32, 2), v, 1e-4);
    }
}

test "jxl dct: the 2-D inverse is the direct sum, the wider side across" {
    var tables: Tables = .{};
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_][2]u4{ .{ 3, 4 }, .{ 4, 3 }, .{ 5, 6 }, .{ 6, 5 }, .{ 3, 5 } };
    for (cases) |cs| {
        const lr = cs[0];
        const lc = cs[1];
        const rows = @as(usize, 1) << lr;
        const cols = @as(usize, 1) << lc;
        const n = rows * cols;
        const W = @max(rows, cols);
        const buf = try a.alloc(f32, n);
        const orig = try a.alloc(f32, n);
        const scratch = try a.alloc(f32, n);
        var rng = std.Random.DefaultPrng.init(7);
        for (orig) |*v| v.* = rng.random().float(f32) - 0.5;
        @memcpy(buf, orig);
        try idct2d(&tables, a, buf, scratch, lr, lc);
        var worst: f64 = 0;
        for (0..rows) |y| for (0..cols) |x| {
            var sum: f64 = 0;
            for (0..rows) |ky| for (0..cols) |kx| {
                // stored with the wider side across
                const idx = if (cols >= rows) ky * W + kx else kx * W + ky;
                const by: f64 = if (ky == 0) 1 else std.math.sqrt2 * @cos(std.math.pi * @as(f64, @floatFromInt(ky * (2 * y + 1))) / @as(f64, @floatFromInt(2 * rows)));
                const bx: f64 = if (kx == 0) 1 else std.math.sqrt2 * @cos(std.math.pi * @as(f64, @floatFromInt(kx * (2 * x + 1))) / @as(f64, @floatFromInt(2 * cols)));
                sum += orig[idx] * by * bx;
            };
            worst = @max(worst, @abs(sum - buf[y * cols + x]));
        };
        try testing.expect(worst < 1e-4);
    }
}

test "jxl dct: an LF block's lowest frequencies give its samples back as means" {
    var tables: Tables = .{};
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_][2]u4{ .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 2, 3 }, .{ 3, 2 }, .{ 3, 3 }, .{ 2, 2 } };
    for (cases) |cs| {
        const lr = cs[0];
        const lc = cs[1];
        const r8 = @as(usize, 1) << lr;
        const c8 = @as(usize, 1) << lc;
        var lf: [64]f32 = undefined;
        var scratch: [64]f32 = undefined;
        var rng = std.Random.DefaultPrng.init(3);
        for (lf[0 .. r8 * c8]) |*v| v.* = rng.random().float(f32);
        const orig = lf;
        try llfFromLf(&tables, a, &lf, &scratch, lr, lc);
        const rows = r8 * 8;
        const cols = c8 * 8;
        const W = @max(rows, cols);
        const buf = try a.alloc(f32, rows * cols);
        const sc = try a.alloc(f32, rows * cols);
        @memset(buf, 0);
        const vh = @min(r8, c8);
        const vw = @max(r8, c8);
        for (0..vh) |y| for (0..vw) |x| {
            buf[y * W + x] = lf[y * vw + x];
        };
        try idct2d(&tables, a, buf, sc, lr + 3, lc + 3);
        var worst: f32 = 0;
        for (0..r8) |by| for (0..c8) |bx| {
            var sum: f32 = 0;
            for (0..8) |y| for (0..8) |x| {
                sum += buf[(by * 8 + y) * cols + bx * 8 + x];
            };
            worst = @max(worst, @abs(sum / 64 - orig[by * c8 + bx]));
        };
        try testing.expect(worst < 1e-5);
    }
}
