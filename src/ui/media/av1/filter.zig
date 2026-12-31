// SPDX-License-Identifier: MIT

//! AV1's in-loop filters over a decoded frame (§7.14 to §7.17): the
//! deblocking loop filter, CDEF, superres's horizontal upscaling and loop
//! restoration (Wiener and self-guided filters), in the order
//! decode_frame_wrapup runs them; the result is the frame shown.

const std = @import("std");
const t = @import("tables.zig");
const decode = @import("decode.zig");

const Frame = decode.Frame;

/// A frame's planes as shown: each `width[p]` × `height[p]` samples, a row
/// `stride[p]` apart.
pub const Picture = struct {
    gpa: std.mem.Allocator,
    planes: [3][]u16,
    stride: [3]usize,
    width: [3]usize,
    height: [3]usize,
    num_planes: usize,
    bit_depth: u5,
    /// The chroma planes' subsampling, across and down.
    sub_x: u1 = 0,
    sub_y: u1 = 0,
    /// The sequence header's matrix coefficients and range (a container's
    /// own, such as AVIF's `nclx`, may replace them).
    matrix: u8 = 2,
    full_range: bool = false,

    pub fn deinit(p: *Picture) void {
        for (p.planes) |x| p.gpa.free(x);
        p.* = undefined;
    }

    pub fn at(p: *const Picture, plane: usize, x: usize, y: usize) u16 {
        return p.planes[plane][y * p.stride[plane] + x];
    }
};

const Buf = struct {
    data: []u16,
    stride: usize,
    fn at(b: Buf, x: usize, y: usize) i32 {
        return b.data[y * b.stride + x];
    }
    fn put(b: Buf, x: usize, y: usize, v: i32) void {
        b.data[y * b.stride + x] = @intCast(v);
    }
};

fn clip1(v: i64, bd: u5) i32 {
    return @intCast(std.math.clamp(v, 0, (@as(i64, 1) << bd) - 1));
}

fn round2(x: i64, n: u6) i64 {
    if (n == 0) return x;
    return (x + (@as(i64, 1) << (n - 1))) >> n;
}

fn floorLog2(x: u64) u6 {
    return std.math.log2_int(u64, x);
}

fn sub(f: *const Frame, plane: usize) [2]u1 {
    if (plane == 0) return .{ 0, 0 };
    return .{ f.seq.color.subsampling_x, f.seq.color.subsampling_y };
}

// --- Loop filter (§7.14) ---

fn filterLevel(f: *const Frame, m: *const decode.Mi, plane: usize, pass: usize) i32 {
    const h = f.h;
    const i: usize = if (plane == 0) pass else plane + 1;
    const delta: i32 = if (!h.delta_lf_multi) m.delta_lf[0] else m.delta_lf[i];
    var lvl = std.math.clamp(delta + @as(i32, h.lf.level[i]), 0, t.MAX_LOOP_FILTER);
    const feature = t.SEG_LVL_ALT_LF_Y_V + i;
    if (h.seg.enabled and h.seg.feature_enabled[m.seg][feature])
        lvl = std.math.clamp(lvl + h.seg.feature_data[m.seg][feature], 0, t.MAX_LOOP_FILTER);
    if (h.lf.delta_enabled) {
        const n_shift: u5 = @intCast(lvl >> 5);
        const ref = m.ref_frame[0];
        if (ref <= t.INTRA_FRAME) {
            lvl = lvl + (h.lf.ref_deltas[t.INTRA_FRAME] << n_shift);
        } else {
            const mode_type: usize = @intFromBool(m.y_mode >= t.NEARESTMV and m.y_mode != t.GLOBALMV and m.y_mode != t.GLOBAL_GLOBALMV);
            lvl = lvl + (h.lf.ref_deltas[@intCast(ref)] << n_shift) + (h.lf.mode_deltas[mode_type] << n_shift);
        }
        lvl = std.math.clamp(lvl, 0, t.MAX_LOOP_FILTER);
    }
    return lvl;
}

const Strength = struct { lvl: i32, limit: i32, blimit: i32, thresh: i32 };

fn strength(f: *const Frame, m: *const decode.Mi, plane: usize, pass: usize) Strength {
    return limits(filterLevel(f, m, plane, pass), f.h.lf.sharpness);
}

/// The adaptive filter strength's limits (§ 7.14.4) of a level at a
/// sharpness.
fn limits(lvl: i32, sharp: i32) Strength {
    const shift: u5 = if (sharp > 4) 2 else if (sharp > 0) 1 else 0;
    const limit = if (sharp > 0) std.math.clamp(lvl >> shift, 1, 9 - sharp) else @max(1, lvl >> shift);
    return .{ .lvl = lvl, .limit = limit, .blimit = 2 * (lvl + 2) + limit, .thresh = lvl >> 4 };
}

fn loopFilter(f: *Frame) void {
    const h = f.h;
    const stride4 = f.width[0] / 4;
    for (0..f.seq.color.num_planes) |plane| {
        if (plane > 0 and h.lf.level[1 + plane] == 0) continue;
        const s = sub(f, plane);
        const buf: Buf = .{ .data = f.planes[plane].data, .stride = f.planes[plane].stride };
        for (0..2) |pass| {
            var row: usize = 0;
            while (row < h.mi_rows) : (row += @as(usize, 1) << s[1]) {
                var col: usize = 0;
                while (col < h.mi_cols) : (col += @as(usize, 1) << s[0]) {
                    const x = col * 4;
                    const y = row * 4;
                    if (x >= h.frame_width or y >= h.frame_height) continue;
                    if ((pass == 0 and x == 0) or (pass == 1 and y == 0)) continue;
                    const r = row | s[1];
                    const c = col | s[0];
                    const xp = x >> s[0];
                    const yp = y >> s[1];
                    const dx: usize = if (pass == 0) 1 else 0;
                    const dy: usize = 1 - dx;
                    const prev_r = r - (dy << s[1]);
                    const prev_c = c - (dx << s[0]);
                    const m = f.miAt(@min(r, h.mi_rows - 1), @min(c, h.mi_cols - 1));
                    const tx: usize = f.lf_tx[plane][(r >> s[1]) * stride4 + (c >> s[0])];
                    const prev_tx: usize = f.lf_tx[plane][(prev_r >> s[1]) * stride4 + (prev_c >> s[0])];
                    const tx_edge = if (pass == 0) xp % t.Tx_Width[tx] == 0 else yp % t.Tx_Height[tx] == 0;
                    if (!tx_edge) continue;
                    const psz = decode.planeSize(m.size, s[0], s[1]);
                    const block_edge = psz >= t.Num_4x4_Blocks_Wide.len or if (pass == 0) xp % (@as(usize, t.Num_4x4_Blocks_Wide[psz]) * 4) == 0 else yp % (@as(usize, t.Num_4x4_Blocks_High[psz]) * 4) == 0;
                    if (!block_edge and m.skip and m.ref_frame[0] > t.INTRA_FRAME) continue;
                    const base: usize = if (pass == 0) @min(t.Tx_Width[prev_tx], t.Tx_Width[tx]) else @min(t.Tx_Height[prev_tx], t.Tx_Height[tx]);
                    const size: usize = if (plane == 0) @min(16, base) else @min(8, base);
                    var st = strength(f, m, plane, pass);
                    if (st.lvl == 0) st = strength(f, f.miAt(prev_r, prev_c), plane, pass);
                    if (st.lvl == 0) continue;
                    for (0..4) |i| sampleFilter(buf, xp + dy * i, yp + dx * i, plane, st, dx, dy, size, @intCast(f.seq.color.bit_depth));
                }
            }
        }
    }
}

fn sampleFilter(b: Buf, x: usize, y: usize, plane: usize, st: Strength, dx: usize, dy: usize, size: usize, bd: u5) void {
    const S = struct {
        b: Buf,
        x: usize,
        y: usize,
        dx: usize,
        dy: usize,
        fn q(s: @This(), k: usize) i32 {
            return s.b.at(s.x + s.dx * k, s.y + s.dy * k);
        }
        fn p(s: @This(), k: usize) i32 {
            return s.b.at(s.x - s.dx * (k + 1), s.y - s.dy * (k + 1));
        }
    };
    const s: S = .{ .b = b, .x = x, .y = y, .dx = dx, .dy = dy };
    const sh: u5 = bd - 8;
    const q0 = s.q(0);
    const q1 = s.q(1);
    const p0 = s.p(0);
    const p1 = s.p(1);
    const hev = @abs(p1 - p0) > (st.thresh << sh) or @abs(q1 - q0) > (st.thresh << sh);
    const len: usize = if (size == 4) 4 else if (plane != 0) 6 else if (size == 8) 8 else 16;
    const limit = st.limit << sh;
    const blimit = st.blimit << sh;
    var mask = @abs(p1 - p0) > limit or @abs(q1 - q0) > limit or @abs(p0 - q0) * 2 + @abs(p1 - q1) / 2 > blimit;
    if (len >= 6) mask = mask or @abs(s.p(2) - p1) > limit or @abs(s.q(2) - q1) > limit;
    if (len >= 8) mask = mask or @abs(s.p(3) - s.p(2)) > limit or @abs(s.q(3) - s.q(2)) > limit;
    if (mask) return;
    const one = @as(i32, 1) << sh;
    var flat = false;
    if (size >= 8) {
        flat = !(@abs(p1 - p0) > one or @abs(q1 - q0) > one or @abs(s.p(2) - p0) > one or @abs(s.q(2) - q0) > one);
        if (len >= 8) flat = flat and !(@abs(s.p(3) - p0) > one or @abs(s.q(3) - q0) > one);
    }
    var flat2 = false;
    if (size >= 16) {
        flat2 = true;
        for (4..7) |k| flat2 = flat2 and @abs(s.p(k) - p0) <= one and @abs(s.q(k) - q0) <= one;
    }
    if (size == 4 or !flat) {
        narrow(s, hev, bd);
    } else if (size == 8 or !flat2) {
        wide(b, x, y, dx, dy, plane, 3);
    } else {
        wide(b, x, y, dx, dy, plane, 4);
    }
}

fn narrow(s: anytype, hev: bool, bd: u5) void {
    const lo = -(@as(i32, 1) << (bd - 1));
    const hi = (@as(i32, 1) << (bd - 1)) - 1;
    const off = @as(i32, 0x80) << (bd - 8);
    const ps1 = s.p(1) - off;
    const ps0 = s.p(0) - off;
    const qs0 = s.q(0) - off;
    const qs1 = s.q(1) - off;
    var fl: i32 = if (hev) std.math.clamp(ps1 - qs1, lo, hi) else 0;
    fl = std.math.clamp(fl + 3 * (qs0 - ps0), lo, hi);
    const f1 = std.math.clamp(fl + 4, lo, hi) >> 3;
    const f2 = std.math.clamp(fl + 3, lo, hi) >> 3;
    s.b.put(s.x, s.y, std.math.clamp(qs0 - f1, lo, hi) + off);
    s.b.put(s.x - s.dx, s.y - s.dy, std.math.clamp(ps0 + f2, lo, hi) + off);
    if (!hev) {
        const f3: i32 = @intCast(round2(f1, 1));
        s.b.put(s.x + s.dx, s.y + s.dy, std.math.clamp(qs1 - f3, lo, hi) + off);
        s.b.put(s.x - 2 * s.dx, s.y - 2 * s.dy, std.math.clamp(ps1 + f3, lo, hi) + off);
    }
}

fn wide(b: Buf, x: usize, y: usize, dx: usize, dy: usize, plane: usize, log2: u6) void {
    const n: isize = if (log2 == 4) 6 else if (plane == 0) 3 else 2;
    const n2: isize = if (log2 == 3 and plane == 0) 0 else 1;
    const xi: isize = @intCast(x);
    const yi: isize = @intCast(y);
    const dxi: isize = @intCast(dx);
    const dyi: isize = @intCast(dy);
    var out: [12]i32 = undefined;
    var i: isize = -n;
    while (i < n) : (i += 1) {
        var sum: i64 = 0;
        var j: isize = -n;
        while (j <= n) : (j += 1) {
            const p = std.math.clamp(i + j, -(n + 1), n);
            const tap: i64 = if (@abs(j) <= n2) 2 else 1;
            sum += @as(i64, b.at(@intCast(xi + p * dxi), @intCast(yi + p * dyi))) * tap;
        }
        out[@intCast(i + n)] = @intCast(round2(sum, log2));
    }
    i = -n;
    while (i < n) : (i += 1) b.put(@intCast(xi + i * dxi), @intCast(yi + i * dyi), out[@intCast(i + n)]);
}

// --- CDEF (§7.15) ---

fn cdefDirection(cur: Buf, x0: usize, y0: usize, bd: u5) struct { dir: usize, variance: i64 } {
    var cost: [8]i64 = @splat(0);
    var partial: [8][15]i64 = @splat(@splat(0));
    for (0..8) |i| for (0..8) |j| {
        const x: i64 = (cur.at(x0 + j, y0 + i) >> (bd - 8)) - 128;
        partial[0][i + j] += x;
        partial[1][i + j / 2] += x;
        partial[2][i] += x;
        partial[3][3 + i - j / 2] += x;
        partial[4][7 + i - j] += x;
        partial[5][3 - i / 2 + j] += x;
        partial[6][j] += x;
        partial[7][i / 2 + j] += x;
    };
    for (0..8) |i| {
        cost[2] += partial[2][i] * partial[2][i];
        cost[6] += partial[6][i] * partial[6][i];
    }
    cost[2] *= t.Div_Table[8];
    cost[6] *= t.Div_Table[8];
    for (0..7) |i| {
        cost[0] += (partial[0][i] * partial[0][i] + partial[0][14 - i] * partial[0][14 - i]) * t.Div_Table[i + 1];
        cost[4] += (partial[4][i] * partial[4][i] + partial[4][14 - i] * partial[4][14 - i]) * t.Div_Table[i + 1];
    }
    cost[0] += partial[0][7] * partial[0][7] * t.Div_Table[8];
    cost[4] += partial[4][7] * partial[4][7] * t.Div_Table[8];
    var i: usize = 1;
    while (i < 8) : (i += 2) {
        for (0..5) |j| cost[i] += partial[i][3 + j] * partial[i][3 + j];
        cost[i] *= t.Div_Table[8];
        for (0..3) |j| cost[i] += (partial[i][j] * partial[i][j] + partial[i][10 - j] * partial[i][10 - j]) * t.Div_Table[2 * j + 2];
    }
    var best: i64 = 0;
    var dir: usize = 0;
    for (0..8) |k| if (cost[k] > best) {
        best = cost[k];
        dir = k;
    };
    return .{ .dir = dir, .variance = (best - cost[(dir + 4) & 7]) >> 10 };
}

fn constrain(diff: i32, threshold: i32, damping: i32) i32 {
    if (threshold == 0) return 0;
    const adj: u5 = @intCast(std.math.clamp(damping - floorLog2(@intCast(threshold)), 0, 31));
    const a: i32 = @intCast(@abs(diff));
    const v = std.math.clamp(threshold - (a >> adj), 0, a);
    return if (diff < 0) -v else v;
}

fn cdefFilter(f: *const Frame, cur: Buf, out: Buf, plane: usize, r: usize, c: usize, pri: i32, sec: i32, damping: i32, dir: usize) void {
    const s = sub(f, plane);
    const bd: u5 = @intCast(f.seq.color.bit_depth);
    const shift: u5 = bd - 8;
    const x0 = (c * 4) >> s[0];
    const y0 = (r * 4) >> s[1];
    const w = @as(usize, 8) >> s[0];
    const hh = @as(usize, 8) >> s[1];
    const mi_cols: isize = @intCast(f.h.mi_cols);
    const mi_rows: isize = @intCast(f.h.mi_rows);
    const pt = @as(usize, @intCast((pri >> shift) & 1));
    for (0..hh) |i| for (0..w) |j| {
        var sum: i32 = 0;
        const x = cur.at(x0 + j, y0 + i);
        var max = x;
        var min = x;
        for (0..2) |k| {
            for ([_]isize{ -1, 1 }) |sign| {
                for ([_]isize{ 0, -2, 2 }) |off| {
                    const d: usize = @intCast(@mod(@as(isize, @intCast(dir)) + off, 8));
                    const yy = @as(isize, @intCast(y0 + i)) + sign * t.Cdef_Directions[d][k][0];
                    const xx = @as(isize, @intCast(x0 + j)) + sign * t.Cdef_Directions[d][k][1];
                    const cr = (yy << s[1]) >> 2;
                    const cc = (xx << s[0]) >> 2;
                    if (cc < 0 or cc >= mi_cols or cr < 0 or cr >= mi_rows) continue;
                    const p = cur.at(@intCast(xx), @intCast(yy));
                    if (off == 0) {
                        sum += @as(i32, t.Cdef_Pri_Taps[pt][k]) * constrain(p - x, pri, damping);
                    } else {
                        sum += @as(i32, t.Cdef_Sec_Taps[pt][k]) * constrain(p - x, sec, damping);
                    }
                    max = @max(p, max);
                    min = @min(p, min);
                }
            }
        }
        out.put(x0 + j, y0 + i, std.math.clamp(x + ((8 + sum - @as(i32, @intFromBool(sum < 0))) >> 4), min, max));
    };
}

fn cdef(f: *const Frame, cur: [3]Buf, out: [3]Buf) void {
    const h = f.h;
    const bd: u5 = @intCast(f.seq.color.bit_depth);
    const shift: u5 = bd - 8;
    var r: usize = 0;
    while (r < h.mi_rows) : (r += 2) {
        var c: usize = 0;
        while (c < h.mi_cols) : (c += 2) {
            const idx = f.cdef_idx[(r >> 4) * f.cdef_stride + (c >> 4)];
            if (idx < 0) continue;
            const ii: usize = @intCast(idx);
            const skip = f.miAt(r, c).skip and f.miAt(r + 1, c).skip and f.miAt(r, c + 1).skip and f.miAt(r + 1, c + 1).skip;
            if (skip) continue;
            const d = cdefDirection(cur[0], c * 4, r * 4, bd);
            var pri: i32 = @intCast(h.cdef.y_pri[ii] << shift);
            var sec: i32 = @intCast(h.cdef.y_sec[ii] << shift);
            const dir = if (pri == 0) 0 else d.dir;
            const var_str: i64 = if ((d.variance >> 6) != 0) @min(floorLog2(@intCast(d.variance >> 6)), 12) else 0;
            pri = if (d.variance != 0) @intCast((pri * (4 + var_str) + 8) >> 4) else 0;
            const damping: i32 = @as(i32, @intCast(h.cdef.damping)) + shift;
            cdefFilter(f, cur[0], out[0], 0, r, c, pri, sec, damping, dir);
            if (f.seq.color.num_planes == 1) continue;
            pri = @intCast(h.cdef.uv_pri[ii] << shift);
            sec = @intCast(h.cdef.uv_sec[ii] << shift);
            const uv_dir: usize = if (pri == 0) 0 else t.Cdef_Uv_Dir[f.seq.color.subsampling_x][f.seq.color.subsampling_y][d.dir];
            cdefFilter(f, cur[1], out[1], 1, r, c, pri, sec, damping - 1, uv_dir);
            cdefFilter(f, cur[2], out[2], 2, r, c, pri, sec, damping - 1, uv_dir);
        }
    }
}

// --- Superres (§7.16) ---
// ponytail: written from the spec, not yet checked against a reference
// decode (no encoder at hand makes superres stills); a fixture when one is.

fn upscale(gpa: std.mem.Allocator, f: *const Frame, in: [3]Buf, widths: [3]usize, heights: [3]usize) ![3][]u16 {
    const h = f.h;
    var out: [3][]u16 = .{ &.{}, &.{}, &.{} };
    errdefer for (out) |o| gpa.free(o);
    const bd: u5 = @intCast(f.seq.color.bit_depth);
    for (0..f.seq.color.num_planes) |p| {
        const s = sub(f, p);
        const down: i64 = (h.frame_width + s[0]) >> s[0];
        const up: i64 = @intCast(widths[p]);
        const ph = heights[p];
        out[p] = try gpa.alloc(u16, widths[p] * ph);
        const step = @divTrunc((down << t.SUPERRES_SCALE_BITS) + @divTrunc(up, 2), up);
        const err = up * step - (down << t.SUPERRES_SCALE_BITS);
        var initial = @divTrunc(-((up - down) << (t.SUPERRES_SCALE_BITS - 1)) + @divTrunc(up, 2), up) + (1 << (t.SUPERRES_EXTRA_BITS - 1)) - @divTrunc(err, 2);
        initial &= t.SUPERRES_SCALE_MASK;
        const max_x: i64 = @as(i64, @intCast((h.mi_cols >> s[0]) * 4)) - 1;
        for (0..ph) |y| for (0..widths[p]) |x| {
            const src = -(@as(i64, 1) << t.SUPERRES_SCALE_BITS) + initial + @as(i64, @intCast(x)) * step;
            const px = src >> t.SUPERRES_SCALE_BITS;
            const subpel: usize = @intCast((src & t.SUPERRES_SCALE_MASK) >> t.SUPERRES_EXTRA_BITS);
            var sum: i64 = 0;
            for (0..t.SUPERRES_FILTER_TAPS) |k| {
                const sx = std.math.clamp(px + @as(i64, @intCast(k)) - t.SUPERRES_FILTER_OFFSET, 0, max_x);
                sum += @as(i64, in[p].at(@intCast(sx), y)) * t.Upscale_Filter[subpel][k];
            }
            out[p][y * widths[p] + x] = @intCast(clip1(round2(sum, t.FILTER_BITS), bd));
        };
    }
    return out;
}

// --- Loop restoration (§7.17) ---

const Lr = struct {
    f: *const Frame,
    cur: Buf,
    cdef: Buf,
    plane: usize,
    stripe_start: isize,
    stripe_end: isize,
    end_x: isize,
    end_y: isize,
    bd: u5,

    fn source(l: *const Lr, x: isize, y: isize) i32 {
        const cx: usize = @intCast(std.math.clamp(x, 0, l.end_x));
        var cy = std.math.clamp(y, 0, l.end_y);
        if (cy < l.stripe_start) {
            cy = @max(l.stripe_start - 2, cy);
            return l.cur.at(cx, @intCast(@max(cy, 0)));
        } else if (cy > l.stripe_end) {
            cy = @min(l.stripe_end + 2, cy);
            return l.cur.at(cx, @intCast(@min(cy, l.end_y)));
        }
        return l.cdef.at(cx, @intCast(cy));
    }
};

fn wiener(l: *const Lr, out: Buf, u: *const decode.LrUnit, x: usize, y: usize, w: usize, h: usize) void {
    const r0: u6 = if (l.bd == 12) 5 else 3;
    const r1: u6 = if (l.bd == 12) 9 else 11;
    var vf: [7]i32 = undefined;
    var hf: [7]i32 = undefined;
    for ([_]*[7]i32{ &vf, &hf }, 0..) |fl, pass| {
        fl[3] = 128;
        for (0..3) |i| {
            const c: i32 = u.wiener[pass][i];
            fl[i] = c;
            fl[6 - i] = c;
            fl[3] -= 2 * c;
        }
    }
    const offset = @as(i64, 1) << @intCast(@as(u6, l.bd) + t.FILTER_BITS - r0 - 1);
    const limit = (@as(i64, 1) << @intCast(@as(u6, l.bd) + 1 + t.FILTER_BITS - r0)) - 1;
    var inter: [10][4]i64 = undefined;
    const xi: isize = @intCast(x);
    const yi: isize = @intCast(y);
    for (0..h + 6) |r| for (0..w) |c| {
        var s: i64 = 0;
        for (0..7) |k| s += @as(i64, hf[k]) * l.source(xi + @as(isize, @intCast(c + k)) - 3, yi + @as(isize, @intCast(r)) - 3);
        inter[r][c] = std.math.clamp(round2(s, r0), -offset, limit - offset);
    };
    for (0..h) |r| for (0..w) |c| {
        var s: i64 = 0;
        for (0..7) |k| s += @as(i64, vf[k]) * inter[r + k][c];
        out.put(x + c, y + r, clip1(round2(s, r1), l.bd));
    };
}

fn boxFilter(l: *const Lr, f_out: *[4][4]i64, x: usize, y: usize, w: usize, h: usize, set: usize, pass: usize) bool {
    const r: isize = t.Sgr_Params[set][pass * 2];
    if (r == 0) return false;
    const eps: i64 = t.Sgr_Params[set][pass * 2 + 1];
    const n: i64 = (2 * r + 1) * (2 * r + 1);
    const n2e = n * n * eps;
    const s = @divTrunc((@as(i64, 1) << t.SGRPROJ_MTABLE_BITS) + @divTrunc(n2e, 2), n2e);
    var a_: [6][6]i64 = undefined;
    var b_: [6][6]i64 = undefined;
    const xi: isize = @intCast(x);
    const yi: isize = @intCast(y);
    const sh: u6 = @intCast(l.bd - 8);
    var i: isize = -1;
    while (i < @as(isize, @intCast(h)) + 1) : (i += 1) {
        var j: isize = -1;
        while (j < @as(isize, @intCast(w)) + 1) : (j += 1) {
            var a: i64 = 0;
            var b: i64 = 0;
            var dy = -r;
            while (dy <= r) : (dy += 1) {
                var dx = -r;
                while (dx <= r) : (dx += 1) {
                    const c: i64 = l.source(xi + j + dx, yi + i + dy);
                    a += c * c;
                    b += c;
                }
            }
            a = round2(a, 2 * sh);
            const d = round2(b, sh);
            const p = @max(0, a * n - d * d);
            const z = round2(p * s, t.SGRPROJ_MTABLE_BITS);
            const a2: i64 = if (z >= 255) 256 else if (z == 0) 1 else @divTrunc((z << t.SGRPROJ_SGR_BITS) + @divTrunc(z, 2), z + 1);
            const one_over_n = @divTrunc((@as(i64, 1) << t.SGRPROJ_RECIP_BITS) + @divTrunc(n, 2), n);
            const b2 = ((@as(i64, 1) << t.SGRPROJ_SGR_BITS) - a2) * b * one_over_n;
            a_[@intCast(i + 1)][@intCast(j + 1)] = a2;
            b_[@intCast(i + 1)][@intCast(j + 1)] = round2(b2, t.SGRPROJ_RECIP_BITS);
        }
    }
    for (0..h) |ii| {
        const shift: u6 = if (pass == 0 and ii & 1 == 1) 4 else 5;
        for (0..w) |jj| {
            var a: i64 = 0;
            var b: i64 = 0;
            for (0..3) |dyu| for (0..3) |dxu| {
                const dy = @as(isize, @intCast(dyu)) - 1;
                const dx = @as(isize, @intCast(dxu)) - 1;
                const weight: i64 = if (pass == 0)
                    (if ((@as(isize, @intCast(ii)) + dy) & 1 != 0) (if (dx == 0) @as(i64, 6) else 5) else 0)
                else if (dx == 0 or dy == 0) 4 else 3;
                a += weight * a_[ii + dyu][jj + dxu];
                b += weight * b_[ii + dyu][jj + dxu];
            };
            const v = a * l.cdef.at(x + jj, y + ii) + b;
            f_out[ii][jj] = round2(v, t.SGRPROJ_SGR_BITS + shift - t.SGRPROJ_RST_BITS);
        }
    }
    return true;
}

fn selfGuided(l: *const Lr, out: Buf, u: *const decode.LrUnit, x: usize, y: usize, w: usize, h: usize) void {
    var flt0: [4][4]i64 = undefined;
    var flt1: [4][4]i64 = undefined;
    const set = u.sgr_set;
    const has0 = boxFilter(l, &flt0, x, y, w, h, set, 0);
    const has1 = boxFilter(l, &flt1, x, y, w, h, set, 1);
    const w0: i64 = u.sgr_xqd[0];
    const w1: i64 = u.sgr_xqd[1];
    const w2: i64 = (1 << t.SGRPROJ_PRJ_BITS) - w0 - w1;
    for (0..h) |i| for (0..w) |j| {
        const uu: i64 = @as(i64, l.cdef.at(x + j, y + i)) << t.SGRPROJ_RST_BITS;
        var v = w1 * uu;
        v += if (has0) w0 * flt0[i][j] else w0 * uu;
        v += if (has1) w2 * flt1[i][j] else w2 * uu;
        out.put(x + j, y + i, clip1(round2(v, t.SGRPROJ_RST_BITS + t.SGRPROJ_PRJ_BITS), l.bd));
    };
}

fn restore(f: *const Frame, cur: [3]Buf, cdef_: [3]Buf, out: [3]Buf, widths: [3]usize, heights: [3]usize) void {
    const h = f.h;
    const bd: u5 = @intCast(f.seq.color.bit_depth);
    var y: usize = 0;
    while (y < h.frame_height) : (y += 4) {
        var x: usize = 0;
        while (x < h.upscaled_width) : (x += 4) {
            for (0..f.seq.color.num_planes) |p| {
                if (h.lr.types[p] == t.RESTORE_NONE) continue;
                const s = sub(f, p);
                const row = y >> 2;
                const col = x >> 2;
                const stripe: isize = @intCast((y + 8) / 64);
                const ss = (-8 + stripe * 64) >> s[1];
                const unit: usize = h.lr.unit_size[p];
                const ur = @min(f.lr_rows[p] - 1, ((row * 4 + 8) >> s[1]) / unit);
                const uc = @min(f.lr_cols[p] - 1, ((col * 4) >> s[0]) / unit);
                const px = (col * 4) >> s[0];
                const py = (row * 4) >> s[1];
                const end_x = widths[p] - 1;
                const end_y = heights[p] - 1;
                if (px > end_x or py > end_y) continue;
                const w = @min(@as(usize, 4) >> s[0], end_x - px + 1);
                const hh = @min(@as(usize, 4) >> s[1], end_y - py + 1);
                const l: Lr = .{
                    .f = f,
                    .cur = cur[p],
                    .cdef = cdef_[p],
                    .plane = p,
                    .stripe_start = ss,
                    .stripe_end = ss + (@as(isize, 64) >> s[1]) - 1,
                    .end_x = @intCast(end_x),
                    .end_y = @intCast(end_y),
                    .bd = bd,
                };
                const u = &f.lr[p][ur * f.lr_cols[p] + uc];
                switch (u.kind) {
                    t.RESTORE_WIENER => wiener(&l, out[p], u, px, py, w, hh),
                    t.RESTORE_SGRPROJ => selfGuided(&l, out[p], u, px, py, w, hh),
                    else => {},
                }
            }
        }
    }
}

/// Runs the filters over `f`'s planes (changed in place by the loop
/// filter) and gives the frame as shown, at its upscaled width.
pub fn apply(gpa: std.mem.Allocator, f: *Frame) !Picture {
    const h = f.h;
    const np: usize = f.seq.color.num_planes;
    if (h.lf.level[0] != 0 or h.lf.level[1] != 0) loopFilter(f);
    var cur: [3]Buf = undefined;
    for (0..3) |p| cur[p] = .{ .data = f.planes[p].data, .stride = f.planes[p].stride };
    // CdefFrame: a copy of the deblocked frame, filtered where asked.
    var cdef_bufs: [3][]u16 = .{ &.{}, &.{}, &.{} };
    defer for (cdef_bufs) |b| gpa.free(b);
    var cd: [3]Buf = cur;
    var any_cdef = false;
    for (f.cdef_idx) |i| any_cdef = any_cdef or i >= 0;
    if (any_cdef) {
        for (0..np) |p| {
            cdef_bufs[p] = try gpa.dupe(u16, f.planes[p].data);
            cd[p] = .{ .data = cdef_bufs[p], .stride = f.planes[p].stride };
        }
        cdef(f, cur, cd);
    }
    var widths: [3]usize = .{ 0, 0, 0 };
    var heights: [3]usize = .{ 0, 0, 0 };
    for (0..np) |p| {
        const s = sub(f, p);
        widths[p] = (h.upscaled_width + s[0]) >> s[0];
        heights[p] = (h.frame_height + s[1]) >> s[1];
    }
    var up_cur: [3][]u16 = .{ &.{}, &.{}, &.{} };
    var up_cdef: [3][]u16 = .{ &.{}, &.{}, &.{} };
    defer for (up_cur) |b| gpa.free(b);
    defer for (up_cdef) |b| gpa.free(b);
    if (h.use_superres) {
        up_cur = try upscale(gpa, f, cur, widths, heights);
        up_cdef = if (any_cdef) try upscale(gpa, f, cd, widths, heights) else .{ &.{}, &.{}, &.{} };
        for (0..np) |p| {
            cur[p] = .{ .data = up_cur[p], .stride = widths[p] };
            cd[p] = if (any_cdef) .{ .data = up_cdef[p], .stride = widths[p] } else cur[p];
        }
    }
    var pic: Picture = .{
        .gpa = gpa,
        .planes = .{ &.{}, &.{}, &.{} },
        .stride = widths,
        .width = widths,
        .height = heights,
        .num_planes = np,
        .bit_depth = @intCast(f.seq.color.bit_depth),
        .sub_x = f.seq.color.subsampling_x,
        .sub_y = f.seq.color.subsampling_y,
        .matrix = f.seq.color.matrix_coefficients,
        .full_range = f.seq.color.color_range,
    };
    errdefer pic.deinit();
    for (0..np) |p| {
        pic.planes[p] = try gpa.alloc(u16, widths[p] * heights[p]);
        for (0..heights[p]) |y| @memcpy(pic.planes[p][y * widths[p] ..][0..widths[p]], cd[p].data[y * cd[p].stride ..][0..widths[p]]);
    }
    if (h.lr.uses_lr) {
        var out: [3]Buf = undefined;
        for (0..3) |p| out[p] = .{ .data = pic.planes[p], .stride = widths[p] };
        restore(f, cur, cd, out, widths, heights);
    }
    return pic;
}

test "the deblocking limits follow the sharpness (7.14.4)" {
    // Worked by hand from the spec: shift 0, 1 (sharpness 1–4), 2 (5–7);
    // the limit then held to 1..9 − sharpness.
    try std.testing.expectEqual(Strength{ .lvl = 40, .limit = 40, .blimit = 124, .thresh = 2 }, limits(40, 0));
    try std.testing.expectEqual(Strength{ .lvl = 40, .limit = 6, .blimit = 90, .thresh = 2 }, limits(40, 3));
    try std.testing.expectEqual(Strength{ .lvl = 10, .limit = 5, .blimit = 29, .thresh = 0 }, limits(10, 4));
    try std.testing.expectEqual(Strength{ .lvl = 40, .limit = 3, .blimit = 87, .thresh = 2 }, limits(40, 6));
    try std.testing.expectEqual(Strength{ .lvl = 2, .limit = 1, .blimit = 9, .thresh = 0 }, limits(2, 7));
    try std.testing.expectEqual(Strength{ .lvl = 1, .limit = 1, .blimit = 7, .thresh = 0 }, limits(1, 0));
}
