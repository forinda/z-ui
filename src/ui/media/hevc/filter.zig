// SPDX-License-Identifier: MIT

//! HEVC's in-loop filters (Rec. ITU-T H.265 §8.7): the deblocking filter
//! (8.7.2: transform and prediction block edges on the 8×8 grid, boundary
//! strengths 8.7.2.4, luma's strong and normal filters with their
//! decisions 8.7.2.5.3 to 8.7.2.5.7, chroma's on its own 8×8 grid where bS
//! is 2; all vertical edges of the picture, then all horizontal ones), then
//! sample adaptive offset (8.7.3: band and edge offsets per CTB, on a copy
//! of the deblocked picture).

const std = @import("std");
const pic_ = @import("pic.zig");
const params = @import("params.zig");
const ctu = @import("ctu.zig");

const Picture = pic_.Picture;

const beta_tab = [52]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 20, 22, 24, 26, 28, 30, 32, 34, 36, 38, 40, 42, 44, 46, 48, 50, 52, 54, 56, 58, 60, 62, 64 };
const tc_tab = [54]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 5, 5, 6, 6, 7, 8, 9, 10, 11, 13, 14, 16, 18, 20, 22, 24 };

/// What the filters need of the picture's decoding.
pub const Info = struct {
    sps: *const params.Sps,
    pps: *const params.Pps,
    ctbs: []const pic_.Ctb,
    slices: []const pic_.SliceFilter,
    rs_to_ts: []const u32,
    tile_id: []const u16,
    /// The motion test of a PU edge's bS (8.7.2.4's last cases): 1 when it differs. Null: an intra picture.
    motion: ?*const fn (p: *const Picture, a: *const pic_.Blk, b: *const pic_.Blk) bool = null,
};

fn ctbOf(info: *const Info, x: usize, y: usize) usize {
    const l = info.sps.log2_ctb;
    return (y >> l) * info.sps.widthCtbs() + (x >> l);
}

fn sliceOf(info: *const Info, x: usize, y: usize) *const pic_.SliceFilter {
    return &info.slices[info.ctbs[ctbOf(info, x, y)].slice];
}

/// Whether the edge between p (x−1, y or x, y−1) and q (x, y) is filtered at all: not across a slice or tile
/// boundary its flags forbid, not in a slice whose deblocking is off.
fn edgeOn(info: *const Info, px: usize, py: usize, qx: usize, qy: usize) bool {
    const sq = sliceOf(info, qx, qy);
    if (sq.deblocking_disabled) return false;
    const sp = sliceOf(info, px, py);
    if (sp.addr != sq.addr and !sq.across_slices) return false;
    const cp = ctbOf(info, px, py);
    const cq = ctbOf(info, qx, qy);
    if (cp != cq and !info.pps.loop_filter_across_tiles and info.tile_id[info.rs_to_ts[cp]] != info.tile_id[info.rs_to_ts[cq]]) return false;
    return true;
}

/// bS (8.7.2.4) of the edge between blocks `a` (p) and `b` (q); `tu` and `pu`: whether it's such an edge.
fn strength(info: *const Info, p: *const Picture, a: *const pic_.Blk, b: *const pic_.Blk, tu: bool) u2 {
    if (a.mode == .intra or b.mode == .intra) return 2;
    if (tu and (a.coded or b.coded)) return 1;
    if (info.motion) |m| return @intFromBool(m(p, a, b));
    return 0;
}

fn clip(v: i32, max: i32) u16 {
    return @intCast(std.math.clamp(v, 0, max));
}

/// One luma edge segment of 4 lines: sample i of line k at `at + k * line ± i * step`.
fn lumaSegment(s: []u16, at: usize, step: usize, line: usize, beta: i32, tc: i32, max: i32, no_p: bool, no_q: bool) void {
    const P = struct {
        fn g(buf: []u16, base: usize, st: usize, i: usize, q: bool) i32 {
            return buf[if (q) base + i * st else base - (i + 1) * st];
        }
    };
    var dpq: [2]i32 = undefined;
    var dp: i32 = 0;
    var dq: i32 = 0;
    for ([_]usize{ 0, 3 }, 0..) |k, j| {
        const b = at + k * line;
        const dpk = @abs(P.g(s, b, step, 2, false) - 2 * P.g(s, b, step, 1, false) + P.g(s, b, step, 0, false));
        const dqk = @abs(P.g(s, b, step, 2, true) - 2 * P.g(s, b, step, 1, true) + P.g(s, b, step, 0, true));
        dpq[j] = @intCast(dpk + dqk);
        dp += @intCast(dpk);
        dq += @intCast(dqk);
    }
    if (dpq[0] + dpq[1] >= beta) return;
    var strong = true;
    for ([_]usize{ 0, 3 }, 0..) |k, j| {
        const b = at + k * line;
        const p0 = P.g(s, b, step, 0, false);
        const p3 = P.g(s, b, step, 3, false);
        const q0 = P.g(s, b, step, 0, true);
        const q3 = P.g(s, b, step, 3, true);
        const ok = 2 * dpq[j] < (beta >> 2) and @abs(p3 - p0) + @abs(q0 - q3) < (beta >> 3) and @abs(p0 - q0) < ((5 * tc + 1) >> 1);
        strong = strong and ok;
    }
    const dep = dp < ((beta + (beta >> 1)) >> 3);
    const deq = dq < ((beta + (beta >> 1)) >> 3);
    for (0..4) |k| {
        const b = at + k * line;
        var v: [8]i32 = undefined; // p3 p2 p1 p0 q0 q1 q2 q3
        for (0..4) |i| {
            v[3 - i] = P.g(s, b, step, i, false);
            v[4 + i] = P.g(s, b, step, i, true);
        }
        const p0 = v[3];
        const p1 = v[2];
        const p2 = v[1];
        const p3 = v[0];
        const q0 = v[4];
        const q1 = v[5];
        const q2 = v[6];
        const q3 = v[7];
        if (strong) {
            if (!no_p) {
                s[b - step] = clip(std.math.clamp((p2 + 2 * p1 + 2 * p0 + 2 * q0 + q1 + 4) >> 3, p0 - 2 * tc, p0 + 2 * tc), max);
                s[b - 2 * step] = clip(std.math.clamp((p2 + p1 + p0 + q0 + 2) >> 2, p1 - 2 * tc, p1 + 2 * tc), max);
                s[b - 3 * step] = clip(std.math.clamp((2 * p3 + 3 * p2 + p1 + p0 + q0 + 4) >> 3, p2 - 2 * tc, p2 + 2 * tc), max);
            }
            if (!no_q) {
                s[b] = clip(std.math.clamp((p1 + 2 * p0 + 2 * q0 + 2 * q1 + q2 + 4) >> 3, q0 - 2 * tc, q0 + 2 * tc), max);
                s[b + step] = clip(std.math.clamp((p0 + q0 + q1 + q2 + 2) >> 2, q1 - 2 * tc, q1 + 2 * tc), max);
                s[b + 2 * step] = clip(std.math.clamp((p0 + q0 + q1 + 3 * q2 + 2 * q3 + 4) >> 3, q2 - 2 * tc, q2 + 2 * tc), max);
            }
        } else {
            var d = (9 * (q0 - p0) - 3 * (q1 - p1) + 8) >> 4;
            if (@abs(d) >= tc * 10) continue;
            d = std.math.clamp(d, -tc, tc);
            if (!no_p) {
                s[b - step] = clip(p0 + d, max);
                if (dep) s[b - 2 * step] = clip(p1 + std.math.clamp((((p2 + p0 + 1) >> 1) - p1 + d) >> 1, -(tc >> 1), tc >> 1), max);
            }
            if (!no_q) {
                s[b] = clip(q0 - d, max);
                if (deq) s[b + step] = clip(q1 + std.math.clamp((((q2 + q0 + 1) >> 1) - q1 - d) >> 1, -(tc >> 1), tc >> 1), max);
            }
        }
    }
}

fn chromaSegment(s: []u16, at: usize, step: usize, line: usize, lines: usize, tc: i32, max: i32, no_p: bool, no_q: bool) void {
    for (0..lines) |k| {
        const b = at + k * line;
        const p0: i32 = s[b - step];
        const p1: i32 = s[b - 2 * step];
        const q0: i32 = s[b];
        const q1: i32 = s[b + step];
        const d = std.math.clamp((((q0 - p0) << 2) + p1 - q1 + 4) >> 3, -tc, tc);
        if (!no_p) s[b - step] = clip(p0 + d, max);
        if (!no_q) s[b] = clip(q0 - d, max);
    }
}

/// The deblocking filter over the whole picture (8.7.2).
pub fn deblock(info: *const Info, p: *Picture) void {
    const sps = info.sps;
    const w: usize = sps.width;
    const h: usize = sps.height;
    const bd = sps.bit_depth;
    const max: i32 = (@as(i32, 1) << bd) - 1;
    const scale: i32 = @as(i32, 1) << (bd - 8);
    for (0..2) |dir| {
        // 0: vertical edges (x on the 8 grid), 1: horizontal.
        var y: usize = 0;
        while (y < h) : (y += 4) {
            var x: usize = 0;
            while (x < w) : (x += 4) {
                const on_grid = if (dir == 0) x % 8 == 0 and x > 0 else y % 8 == 0 and y > 0;
                if (!on_grid) continue;
                const q = p.blk(x, y);
                const px = if (dir == 0) x - 1 else x;
                const py = if (dir == 0) y else y - 1;
                const a = p.blk(px, py);
                const tu = if (dir == 0) q.tu_left else q.tu_top;
                const pu = if (dir == 0) q.pu_left else q.pu_top;
                if (!tu and !pu) continue;
                if (!edgeOn(info, px, py, x, y)) continue;
                const bs = strength(info, p, a, q, tu);
                if (bs == 0) continue;
                const sq = sliceOf(info, x, y);
                const qpl = (@as(i32, a.qp) + q.qp + 1) >> 1;
                const beta = @as(i32, beta_tab[@intCast(std.math.clamp(qpl + sq.beta_offset, 0, 51))]) * scale;
                const tc = @as(i32, tc_tab[@intCast(std.math.clamp(qpl + 2 * (@as(i32, bs) - 1) + sq.tc_offset, 0, 53))]) * scale;
                const stride = p.width;
                const at = y * stride + x;
                if (dir == 0) lumaSegment(p.y, at, 1, stride, beta, tc, max, a.no_filter, q.no_filter) else lumaSegment(p.y, at, stride, 1, beta, tc, max, a.no_filter, q.no_filter);
                // Chroma: its own 8×8 grid (16 luma), bS 2 only.
                const chroma_grid = if (dir == 0) x % 16 == 0 else y % 16 == 0;
                if (bs == 2 and chroma_grid) {
                    const cs = p.width / 2;
                    for (1..3) |ci| {
                        const off: i32 = if (ci == 1) info.pps.cb_qp_offset else info.pps.cr_qp_offset;
                        const qpc = ctu.chromaQp(qpl + off);
                        const ctc = @as(i32, tc_tab[@intCast(std.math.clamp(qpc + 2 + sq.tc_offset, 0, 53))]) * scale;
                        const cat = (y / 2) * cs + x / 2;
                        const pl = p.plane(ci);
                        if (dir == 0) chromaSegment(pl, cat, 1, cs, 2, ctc, max, a.no_filter, q.no_filter) else chromaSegment(pl, cat, cs, 1, 2, ctc, max, a.no_filter, q.no_filter);
                    }
                }
            }
        }
    }
}

/// SAO (8.7.3) of every CTB, reading `src` (the deblocked picture's copy) and writing `p`.
pub fn sao(info: *const Info, p: *Picture, src: *const Picture) void {
    const sps = info.sps;
    const l = sps.log2_ctb;
    const wc = sps.widthCtbs();
    for (0..@as(usize, wc) * sps.heightCtbs()) |rs| {
        const ctb = &info.ctbs[rs];
        const sf = &info.slices[ctb.slice];
        for (0..3) |ci| {
            if ((ci == 0 and !sf.sao_luma) or (ci > 0 and !sf.sao_chroma)) continue;
            if (ctb.sao.type[ci] == 0) continue;
            const sh: u5 = if (ci == 0) 0 else 1;
            const size = (@as(usize, 1) << l) >> sh;
            const x0 = (rs % wc) * size;
            const y0 = (rs / wc) * size;
            const pw: usize = sps.width >> sh;
            const ph: usize = sps.height >> sh;
            saoBlock(info, p, src, ci, x0, y0, @min(size, pw - x0), @min(size, ph - y0), &ctb.sao, rs);
        }
    }
}

fn saoBlock(info: *const Info, p: *Picture, src: *const Picture, ci: usize, x0: usize, y0: usize, w: usize, h: usize, s: *const pic_.Sao, rs: usize) void {
    const sps = info.sps;
    const sh: u5 = if (ci == 0) 0 else 1;
    const stride = p.stride(ci);
    const out = p.plane(ci);
    const in = src.plane(ci);
    const bd = sps.bit_depth;
    const max: i32 = (@as(i32, 1) << bd) - 1;
    const pw: usize = sps.width >> sh;
    const ph: usize = sps.height >> sh;
    const offs = s.offset[ci];
    if (s.type[ci] == 1) {
        var table: [32]u8 = @splat(0);
        for (0..4) |k| table[(k + s.band[ci]) & 31] = @intCast(k + 1);
        const shift: u4 = bd - 5;
        for (0..h) |j| for (0..w) |i| {
            const x = x0 + i;
            const y = y0 + j;
            if (p.blk(x << sh, y << sh).no_filter) continue;
            const v = in[y * stride + x];
            const band = table[v >> shift];
            if (band != 0) out[y * stride + x] = clip(@as(i32, v) + offs[band - 1], max);
        };
        return;
    }
    const hv = [4][2][2]i32{ .{ .{ -1, 0 }, .{ 1, 0 } }, .{ .{ 0, -1 }, .{ 0, 1 } }, .{ .{ -1, -1 }, .{ 1, 1 } }, .{ .{ 1, -1 }, .{ -1, 1 } } };
    const d = hv[s.class[ci]];
    const here_slice = info.slices[info.ctbs[rs].slice];
    for (0..h) |j| row: for (0..w) |i| {
        const x = x0 + i;
        const y = y0 + j;
        if (p.blk(x << sh, y << sh).no_filter) continue;
        var nb: [2]i32 = undefined;
        for (0..2) |k| {
            const nx = @as(i64, @intCast(x)) + d[k][0];
            const ny = @as(i64, @intCast(y)) + d[k][1];
            if (nx < 0 or ny < 0 or nx >= pw or ny >= ph) continue :row;
            const lx: usize = @intCast(nx << sh);
            const ly: usize = @intCast(ny << sh);
            const nctb = ctbOf(info, lx, ly);
            if (nctb != rs) {
                // Across a slice or tile boundary its flags forbid (8.7.3.2).
                const ns = info.slices[info.ctbs[nctb].slice];
                if (ns.addr != here_slice.addr) {
                    const later = ns.addr > here_slice.addr;
                    if ((!later and !here_slice.across_slices) or (later and !ns.across_slices)) continue :row;
                }
                if (!info.pps.loop_filter_across_tiles and info.tile_id[info.rs_to_ts[nctb]] != info.tile_id[info.rs_to_ts[rs]]) continue :row;
            }
            nb[k] = in[@as(usize, @intCast(ny)) * stride + @as(usize, @intCast(nx))];
        }
        const v: i32 = in[y * stride + x];
        const sign = struct {
            fn f(a: i32) i32 {
                return if (a > 0) 1 else if (a < 0) -1 else 0;
            }
        }.f;
        var edge = 2 + sign(v - nb[0]) + sign(v - nb[1]);
        if (edge == 2) continue;
        // 8-?: edgeIdx 0, 1, 2 become 1, 2, 0; 3, 4 stay.
        edge = if (edge < 2) edge + 1 else edge;
        out[y * stride + x] = clip(v + offs[@intCast(edge - 1)], max);
    };
}
