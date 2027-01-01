// SPDX-License-Identifier: MIT

//! HEVC's slice segment data (Rec. ITU-T H.265 §7.3.8, semantics §7.4.9,
//! decoding §8.4, §8.6): coding tree units in tile scan (6.5.1), SAO's
//! syntax, the coding quadtree, coding units (intra modes and their most
//! probable modes 8.4.2, PCM, transquant bypass), transform trees and
//! units, QP prediction (8.6.1), residual coding with its contexts (9.3.4.2)
//! and binarizations (9.3.3), and each block's reconstruction: intra
//! prediction (intra.zig) or inter (inter.zig), the scaled and inverse
//! transformed residual (transform.zig). Tiles and wavefronts read in
//! order, their substreams ended by end_of_subset_one_bit (9.3.2.4's
//! contexts saved and taken for each row).
//!
//! Untrusted input: every syntax element's value checked against its
//! range, every coefficient within 16 bits, the work a CTU bounded by its
//! size; a slice that runs past its data `Malformed`.

const std = @import("std");
const params = @import("params.zig");
const slice = @import("slice.zig");
const cabac = @import("cabac.zig");
const scan = @import("scan.zig");
const intra = @import("intra.zig");
const transform = @import("transform.zig");
const pic_ = @import("pic.zig");

pub const Error = params.Error;
const Ctx = cabac.Ctx;
const Picture = pic_.Picture;

/// A picture's decoding: its sets, samples, CTBs and the tile scan (6.5.1).
pub const Frame = struct {
    sps: *const params.Sps,
    pps: *const params.Pps,
    pic: *Picture,
    ctbs: []pic_.Ctb,
    /// CtbAddrRsToTs, CtbAddrTsToRs, TileId (by tile scan address).
    rs_to_ts: []u32,
    ts_to_rs: []u32,
    tile_id: []u16,
    slices: *std.ArrayList(pic_.SliceFilter),
    gpa: std.mem.Allocator,
    /// Inter prediction's hook (inter.zig), null for an intra-only decoder.
    inter: ?*anyopaque = null,

    pub fn widthCtbs(f: *const Frame) u32 {
        return f.sps.widthCtbs();
    }

    /// The tile scan's tables for the PPS (6-10 to 6-12) into `rs_to_ts`, `ts_to_rs`, `tile_id`.
    pub fn tileScan(sps: *const params.Sps, pps: *const params.Pps, rs_to_ts: []u32, ts_to_rs: []u32, tile_id: []u16) void {
        const w = sps.widthCtbs();
        const h = sps.heightCtbs();
        for (0..@as(usize, w) * h) |rs| {
            const tbx = rs % w;
            const tby = rs / w;
            var tx: usize = 0;
            while (tx + 1 < pps.tile_cols and tbx >= pps.col_bd[tx + 1]) tx += 1;
            var ty: usize = 0;
            while (ty + 1 < pps.tile_rows and tby >= pps.row_bd[ty + 1]) ty += 1;
            var v: usize = 0;
            for (0..tx) |i| v += @as(usize, pps.row_bd[ty + 1] - pps.row_bd[ty]) * (pps.col_bd[i + 1] - pps.col_bd[i]);
            for (0..ty) |j| v += @as(usize, w) * (pps.row_bd[j + 1] - pps.row_bd[j]);
            v += (tby - pps.row_bd[ty]) * (pps.col_bd[tx + 1] - pps.col_bd[tx]) + tbx - pps.col_bd[tx];
            rs_to_ts[rs] = @intCast(v);
            ts_to_rs[v] = @intCast(rs);
        }
        var t: u16 = 0;
        for (0..pps.tile_rows) |j| for (0..pps.tile_cols) |i| {
            for (pps.row_bd[j]..pps.row_bd[j + 1]) |y| for (pps.col_bd[i]..pps.col_bd[i + 1]) |x| {
                tile_id[rs_to_ts[y * w + x]] = t;
            };
            t += 1;
        };
    }
};

/// Hooks inter.zig fills for P and B slices: a prediction unit's syntax and motion, and a CU's prediction.
pub const InterHooks = struct {
    ctx: *anyopaque,
    /// A prediction unit's syntax (7.3.8.6), its motion (8.5.3.2) stored in its blocks, and its prediction
    /// (8.5.3.3) written into the picture; whether it was merged.
    prediction_unit: *const fn (ctx: *anyopaque, c: *Slice, x0: u32, y0: u32, w: u32, h: u32, part_idx: u2, skip: bool) Error!bool,
};

/// A slice segment's decoding.
pub const Slice = struct {
    f: *Frame,
    h: *const slice.Header,
    eng: cabac.Engine,
    slice_idx: u32,
    slice_addr: u32,
    ctb_ts: u32 = 0,
    ctb_rs: u32 = 0,
    qp_y: i32 = 0,
    last_qp: i32 = 0,
    qg_prev: i32 = 0,
    qg_x: u32 = 0,
    qg_y: u32 = 0,
    cu_qp_delta_coded: bool = false,
    cu_qp_delta: i32 = 0,
    bypass: bool = false,
    wpp: [cabac.total]cabac.State = undefined,
    wpp_saved: bool = false,
    hooks: ?*const InterHooks = null,
    coefs: [32 * 32]i32 = undefined,
    /// A CU's state while it's decoded.
    cu: Cu = .{},
};

const Cu = struct {
    x: u32 = 0,
    y: u32 = 0,
    log2: u3 = 3,
    mode: pic_.Mode = .intra,
    part: Part = .p2Nx2N,
    luma_modes: [4]u6 = .{ 1, 1, 1, 1 },
    chroma_mode: u6 = 1,
    merge_2Nx2N: bool = false,
};

pub const Part = enum(u3) { p2Nx2N, p2NxN, pNx2N, pNxN, p2NxnU, p2NxnD, pnLx2N, pnRx2N };

fn bitDepth(c: *const Slice) u4 {
    return c.f.sps.bit_depth;
}

/// 6.4.1: whether luma (xn, yn) is available from (xc, yc): in the picture, decoded before it (an earlier CTB
/// of the same slice and tile, or earlier in z-scan within the same CTB).
pub fn available(c: *const Slice, xc: u32, yc: u32, xn: i64, yn: i64) bool {
    const sps = c.f.sps;
    if (xn < 0 or yn < 0 or xn >= sps.width or yn >= sps.height) return false;
    const x: u32 = @intCast(xn);
    const y: u32 = @intCast(yn);
    const l = sps.log2_ctb;
    const w = sps.widthCtbs();
    const ctb_n = (y >> l) * w + (x >> l);
    const ctb_c = (yc >> l) * w + (xc >> l);
    if (ctb_n != ctb_c) {
        const cn = &c.f.ctbs[ctb_n];
        if (!cn.decoded) return false;
        if (c.f.slices.items[cn.slice].addr != c.slice_addr) return false;
        return c.f.tile_id[c.f.rs_to_ts[ctb_n]] == c.f.tile_id[c.f.rs_to_ts[ctb_c]];
    }
    const mask = (@as(u32, 1) << l) - 1;
    return zOrder((x & mask) >> 2, (y & mask) >> 2) < zOrder((xc & mask) >> 2, (yc & mask) >> 2);
}

fn zOrder(x: u32, y: u32) u32 {
    var z: u32 = 0;
    for (0..5) |b| {
        z |= ((x >> @intCast(b)) & 1) << @intCast(2 * b);
        z |= ((y >> @intCast(b)) & 1) << @intCast(2 * b + 1);
    }
    return z;
}

/// The slice segment's data from its CTB (§7.3.8.1).
/// `ds_qp`: the QP the segment before a dependent one ended at, which its first quantization group predicts from
/// (8.6.1: qPY_PREV is SliceQpY only at a slice's, a tile's or a wavefront row's first group; review of #1110).
pub fn decodeSlice(c: *Slice, rbsp: []const u8, wpp_prev: ?*const [cabac.total]cabac.State, ds_prev: ?*const [cabac.total]cabac.State, ds_qp: ?i32) Error!void {
    const f = c.f;
    const sps = f.sps;
    const pps = f.pps;
    const h = c.h;
    const w = sps.widthCtbs();
    const total = w * sps.heightCtbs();
    c.eng = .{ .b = rbsp, .at = 0 };
    const init_type = cabac.Engine.initType(@backingInt(h.type), h.cabac_init);
    c.ctb_rs = h.address;
    c.ctb_ts = f.rs_to_ts[c.ctb_rs];
    // 9.3.1: contexts at the slice segment's start: a dependent segment's are its predecessor's (9.3.2.4),
    // unless it starts a tile or a wavefront row.
    const starts_tile = c.ctb_ts == 0 or f.tile_id[c.ctb_ts] != f.tile_id[c.ctb_ts - 1];
    c.eng.initContexts(h.qp, init_type);
    if (h.dependent and !starts_tile) if (ds_prev) |d| {
        c.eng.ctx = d.*;
    };
    if (pps.wavefronts and c.ctb_rs % w == 0 and !starts_tile) {
        // A row's first CTB: the CTB above right's saved contexts.
        if (wpp_prev) |wp| if (available(c, (c.ctb_rs % w) << sps.log2_ctb, (c.ctb_rs / w) << sps.log2_ctb, @as(i64, (c.ctb_rs % w + 1) << sps.log2_ctb), @as(i64, (c.ctb_rs / w) << sps.log2_ctb) - 1)) {
            c.eng.ctx = wp.*;
        } else c.eng.initContexts(h.qp, init_type);
    }
    c.eng.start(h.data_at / 8);
    c.last_qp = h.qp;
    c.qp_y = h.qp;
    if (h.dependent and !starts_tile and !(pps.wavefronts and c.ctb_rs % w == 0)) if (ds_qp) |q| {
        c.last_qp = q;
        c.qp_y = q;
    };
    if (wpp_prev) |wp| {
        c.wpp = wp.*;
        c.wpp_saved = true;
    }
    while (true) {
        if (c.ctb_ts >= total) return error.Malformed;
        c.ctb_rs = f.ts_to_rs[c.ctb_ts];
        const ctb = &f.ctbs[c.ctb_rs];
        if (ctb.decoded) return error.Malformed; // a CTB decoded twice
        ctb.slice = c.slice_idx;
        const x0 = (c.ctb_rs % w) << sps.log2_ctb;
        const y0 = (c.ctb_rs / w) << sps.log2_ctb;
        if (h.sao_luma or h.sao_chroma) try sao(c, x0 >> sps.log2_ctb, y0 >> sps.log2_ctb);
        try quadtree(c, x0, y0, sps.log2_ctb, 0);
        ctb.decoded = true;
        if (c.eng.overrun()) return error.Malformed;
        const end = c.eng.terminate() == 1;
        // 9.3.2.4 storage for wavefronts: after a row's second CTB (or a tile's).
        if (pps.wavefronts and (c.ctb_rs % w == 1 or (c.ctb_rs > 1 and c.ctb_ts >= 2 and f.tile_id[c.ctb_ts] != f.tile_id[f.rs_to_ts[c.ctb_rs - 2]]))) {
            c.wpp = c.eng.ctx;
            c.wpp_saved = true;
        }
        c.ctb_ts += 1;
        if (end) return;
        if (c.ctb_ts >= total) return error.Malformed;
        const rs = f.ts_to_rs[c.ctb_ts];
        const new_tile = pps.tiles and f.tile_id[c.ctb_ts] != f.tile_id[c.ctb_ts - 1];
        const new_row = pps.wavefronts and (rs % w == 0 or f.tile_id[c.ctb_ts] != f.tile_id[f.rs_to_ts[rs - 1]]);
        if (new_tile or new_row) {
            if (c.eng.terminate() != 1) return error.Malformed; // end_of_subset_one_bit
            c.eng.start(c.eng.nextByte());
            c.last_qp = h.qp;
            if (new_tile) {
                c.eng.initContexts(h.qp, init_type);
            } else {
                const xr = (rs % w) << sps.log2_ctb;
                const yr = (rs / w) << sps.log2_ctb;
                c.ctb_rs = rs;
                if (c.wpp_saved and available(c, xr, yr, @as(i64, xr) + (@as(i64, 1) << sps.log2_ctb), @as(i64, yr) - 1)) {
                    c.eng.ctx = c.wpp;
                } else c.eng.initContexts(h.qp, init_type);
            }
        }
    }
}

/// sao( rx, ry ) (§7.3.8.3, semantics 7.4.9.3).
fn sao(c: *Slice, rx: u32, ry: u32) Error!void {
    const f = c.f;
    const w = f.widthCtbs();
    const rs = c.ctb_rs;
    const ts = c.ctb_ts;
    var merge_left = false;
    var merge_up = false;
    if (rx > 0) {
        const left_in_slice = rs > c.slice_addr;
        const left_in_tile = f.tile_id[ts] == f.tile_id[f.rs_to_ts[rs - 1]];
        if (left_in_slice and left_in_tile) merge_left = c.eng.dec(.sao_merge, 0) == 1;
    }
    if (ry > 0 and !merge_left) {
        const up = rs - w;
        const up_in_slice = up >= c.slice_addr;
        const up_in_tile = f.tile_id[ts] == f.tile_id[f.rs_to_ts[up]];
        if (up_in_slice and up_in_tile) merge_up = c.eng.dec(.sao_merge, 0) == 1;
    }
    const out = &f.ctbs[rs].sao;
    if (merge_left) {
        out.* = f.ctbs[rs - 1].sao;
        return;
    }
    if (merge_up) {
        out.* = f.ctbs[rs - w].sao;
        return;
    }
    out.* = .{};
    const bd = bitDepth(c);
    const shift: u4 = @intCast(@as(u5, bd) - @min(bd, 10));
    const cmax: u32 = (@as(u32, 1) << (@as(u5, @min(bd, 10)) - 5)) - 1;
    for (0..3) |ci| {
        if ((ci == 0 and !c.h.sao_luma) or (ci > 0 and !c.h.sao_chroma)) continue;
        if (ci == 2) {
            out.type[2] = out.type[1];
            out.class[2] = out.class[1];
        } else {
            // sao_type_idx: TR cMax 2, its first bin a context's, the second bypass.
            out.type[ci] = if (c.eng.dec(.sao_type, 0) == 0) 0 else if (c.eng.bypass() == 0) 1 else 2;
        }
        if (out.type[ci] == 0) continue;
        var abs: [4]u32 = undefined;
        for (&abs) |*a| {
            var v: u32 = 0;
            while (v < cmax and c.eng.bypass() == 1) v += 1;
            a.* = v;
        }
        if (out.type[ci] == 1) {
            for (0..4) |i| {
                var v: i32 = @intCast(abs[i]);
                if (v != 0 and c.eng.bypass() == 1) v = -v;
                out.offset[ci][i] = @intCast(v << shift);
            }
            out.band[ci] = @intCast(c.eng.bypassBits(5));
        } else {
            // Edge offsets: the first two positive, the last two negative (7-72).
            for (0..4) |i| {
                const v: i32 = @intCast(abs[i]);
                out.offset[ci][i] = @intCast((if (i < 2) v else -v) << shift);
            }
            if (ci == 0) out.class[0] = @intCast(c.eng.bypassBits(2));
            if (ci == 1) out.class[1] = @intCast(c.eng.bypassBits(2));
        }
    }
}

fn depthAt(c: *const Slice, x: u32, y: u32) u3 {
    return c.f.pic.blk(x, y).depth;
}

/// coding_quadtree (§7.3.8.4).
fn quadtree(c: *Slice, x0: u32, y0: u32, log2: u3, depth: u3) Error!void {
    const sps = c.f.sps;
    const pps = c.f.pps;
    const size = @as(u32, 1) << log2;
    var split = log2 > sps.log2_min_cb;
    if (x0 + size <= sps.width and y0 + size <= sps.height and log2 > sps.log2_min_cb) {
        var inc: usize = 0;
        if (available(c, x0, y0, @as(i64, x0) - 1, y0) and depthAt(c, x0 - 1, y0) > depth) inc += 1;
        if (available(c, x0, y0, x0, @as(i64, y0) - 1) and depthAt(c, x0, y0 - 1) > depth) inc += 1;
        split = c.eng.dec(.split_cu, inc) == 1;
    }
    if (pps.cu_qp_delta and log2 >= sps.log2_ctb - pps.diff_cu_qp_delta_depth) {
        c.cu_qp_delta_coded = false;
        c.cu_qp_delta = 0;
        // A new quantization group: its prediction from the QP of the last CU before it (8.6.1).
        c.qg_x = x0;
        c.qg_y = y0;
        c.qg_prev = c.last_qp;
    } else if (!pps.cu_qp_delta and log2 == sps.log2_ctb) {
        c.qg_x = x0;
        c.qg_y = y0;
        c.qg_prev = c.last_qp;
    }
    if (split) {
        const half = size >> 1;
        try quadtree(c, x0, y0, log2 - 1, depth + 1);
        if (x0 + half < sps.width) try quadtree(c, x0 + half, y0, log2 - 1, depth + 1);
        if (y0 + half < sps.height) try quadtree(c, x0, y0 + half, log2 - 1, depth + 1);
        if (x0 + half < sps.width and y0 + half < sps.height) try quadtree(c, x0 + half, y0 + half, log2 - 1, depth + 1);
        return;
    }
    try codingUnit(c, x0, y0, log2, depth);
}

/// qPY_PRED (8.6.1): the left and above quantization groups' QPs within the CTB, else the previous group's.
fn qpPred(c: *const Slice) i32 {
    const l = c.f.sps.log2_ctb;
    const same_ctb = struct {
        fn f(a: u32, b: u32, x: u32, y: u32, log2: u3) bool {
            return (a >> log2) == (x >> log2) and (b >> log2) == (y >> log2);
        }
    }.f;
    var qa = c.qg_prev;
    var qb = c.qg_prev;
    if (c.qg_x > 0 and same_ctb(c.qg_x - 1, c.qg_y, c.qg_x, c.qg_y, l) and available(c, c.qg_x, c.qg_y, @as(i64, c.qg_x) - 1, c.qg_y)) qa = c.f.pic.blk(c.qg_x - 1, c.qg_y).qp;
    if (c.qg_y > 0 and same_ctb(c.qg_x, c.qg_y - 1, c.qg_x, c.qg_y, l) and available(c, c.qg_x, c.qg_y, c.qg_x, @as(i64, c.qg_y) - 1)) qb = c.f.pic.blk(c.qg_x, c.qg_y - 1).qp;
    return (qa + qb + 1) >> 1;
}

fn setQp(c: *Slice) void {
    const bd_off: i32 = 6 * @as(i32, bitDepth(c) - 8);
    c.qp_y = @mod(qpPred(c) + c.cu_qp_delta + 52 + 2 * bd_off, 52 + bd_off) - bd_off;
}

/// coding_unit (§7.3.8.5).
fn codingUnit(c: *Slice, x0: u32, y0: u32, log2: u3, depth: u3) Error!void {
    const sps = c.f.sps;
    const pps = c.f.pps;
    const p = c.f.pic;
    const size = @as(u32, 1) << log2;
    c.cu = .{ .x = x0, .y = y0, .log2 = log2 };
    c.bypass = pps.transquant_bypass and c.eng.dec(.transquant_bypass, 0) == 1;
    var skip = false;
    if (c.h.type != .i) {
        var inc: usize = 0;
        if (available(c, x0, y0, @as(i64, x0) - 1, y0) and p.blk(x0 - 1, y0).mode == .skip) inc += 1;
        if (available(c, x0, y0, x0, @as(i64, y0) - 1) and p.blk(x0, y0 - 1).mode == .skip) inc += 1;
        skip = c.eng.dec(.cu_skip, inc) == 1;
    }
    setQp(c);
    // Every 4×4 of the CU: its depth and mode first (contexts of later CUs read them).
    const mode: pic_.Mode = if (skip) .skip else if (c.h.type == .i) .intra else if (c.eng.dec(.pred_mode, 0) == 1) .intra else .inter;
    c.cu.mode = mode;
    // The CU's blocks first: its later parts' contexts and candidates read its earlier ones (8.4.2).
    markCu(c, x0, y0, size, mode, depth);
    var pcm = false;
    var rqt_root = true;
    var intra_split = false;
    if (skip) {
        const hk = c.hooks orelse return error.Unsupported;
        _ = try hk.prediction_unit(hk.ctx, c, x0, y0, size, size, 0, true);
        rqt_root = false;
    } else {
        var part: Part = .p2Nx2N;
        if (mode != .intra or log2 == sps.log2_min_cb) part = try partMode(c, log2, mode == .intra);
        c.cu.part = part;
        intra_split = mode == .intra and part == .pNxN;
        if (mode == .intra) {
            if (part == .p2Nx2N and sps.pcm and log2 >= sps.log2_min_pcm and log2 <= sps.log2_max_pcm) pcm = c.eng.terminate() == 1;
            if (pcm) {
                try pcmSample(c, x0, y0, log2);
            } else try intraModes(c, x0, y0, log2, part == .pNxN);
        } else {
            const hk = c.hooks orelse return error.Unsupported;
            const half = size / 2;
            const q = size / 4;
            const parts: []const [4]u32 = switch (part) {
                .p2Nx2N => &.{.{ 0, 0, size, size }},
                .p2NxN => &.{ .{ 0, 0, size, half }, .{ 0, half, size, half } },
                .pNx2N => &.{ .{ 0, 0, half, size }, .{ half, 0, half, size } },
                .p2NxnU => &.{ .{ 0, 0, size, q }, .{ 0, q, size, size - q } },
                .p2NxnD => &.{ .{ 0, 0, size, size - q }, .{ 0, size - q, size, q } },
                .pnLx2N => &.{ .{ 0, 0, q, size }, .{ q, 0, size - q, size } },
                .pnRx2N => &.{ .{ 0, 0, size - q, size }, .{ size - q, 0, q, size } },
                .pNxN => &.{ .{ 0, 0, half, half }, .{ half, 0, half, half }, .{ 0, half, half, half }, .{ half, half, half, half } },
            };
            for (parts, 0..) |pu, i| {
                const merged = try hk.prediction_unit(hk.ctx, c, x0 + pu[0], y0 + pu[1], pu[2], pu[3], @intCast(i), false);
                if (part == .p2Nx2N) c.cu.merge_2Nx2N = merged;
            }
        }
        if (!pcm) {
            if (mode != .intra and !(part == .p2Nx2N and c.cu.merge_2Nx2N)) rqt_root = c.eng.dec(.rqt_root_cbf, 0) == 1;
        }
    }
    if (pcm and sps.pcm_loop_filter_disabled) markNoFilter(c, x0, y0, size);
    if (!pcm and rqt_root) {
        const max_depth: u3 = if (mode == .intra) sps.max_th_depth_intra + @intFromBool(intra_split) else sps.max_th_depth_inter;
        try transformTree(c, x0, y0, x0, y0, log2, 0, 0, max_depth, intra_split, [2]bool{ true, true });
    }
    // The CU's QP, now its delta is known, for the loop filters and later predictions.
    setQp(c);
    c.last_qp = c.qp_y;
    const bw = @max(1, size >> 2);
    for (0..bw) |j| for (0..bw) |i| {
        const bx = x0 + @as(u32, @intCast(i)) * 4;
        const by = y0 + @as(u32, @intCast(j)) * 4;
        if (bx < sps.width and by < sps.height) p.blk(bx, by).qp = @intCast(c.qp_y);
    };
}

/// A CU's blocks: its mode, depth and the edges around it (a CU's edge is a TU's and a PU's).
fn markCu(c: *Slice, x0: u32, y0: u32, size: u32, mode: pic_.Mode, depth: u3) void {
    const sps = c.f.sps;
    const p = c.f.pic;
    const n = size >> 2;
    for (0..n) |j| for (0..n) |i| {
        const bx = x0 + @as(u32, @intCast(i)) * 4;
        const by = y0 + @as(u32, @intCast(j)) * 4;
        if (bx >= sps.width or by >= sps.height) continue;
        const b = p.blk(bx, by);
        b.mode = mode;
        b.depth = depth;
        b.coded = false;
        b.no_filter = c.bypass;
        // Edges only set: the picture's blocks start cleared, and PUs inside set theirs.
        if (i == 0) {
            b.tu_left = true;
            b.pu_left = true;
        }
        if (j == 0) {
            b.tu_top = true;
            b.pu_top = true;
        }
        if (mode == .intra) b.ref = .{ -1, -1 };
    };
}

fn markNoFilter(c: *Slice, x0: u32, y0: u32, size: u32) void {
    const n = size >> 2;
    for (0..n) |j| for (0..n) |i| {
        const bx = x0 + @as(u32, @intCast(i)) * 4;
        const by = y0 + @as(u32, @intCast(j)) * 4;
        if (bx < c.f.sps.width and by < c.f.sps.height) c.f.pic.blk(bx, by).no_filter = true;
    };
}

/// part_mode (9.3.3.7, Table 9-45; contexts Table 9-48).
fn partMode(c: *Slice, log2: u3, is_intra: bool) Error!Part {
    const sps = c.f.sps;
    const e = &c.eng;
    if (e.dec(.part_mode, 0) == 1) return .p2Nx2N;
    if (is_intra) return .pNxN;
    if (log2 == sps.log2_min_cb) {
        if (e.dec(.part_mode, 1) == 1) return .p2NxN;
        if (log2 == 3) return .pNx2N;
        if (e.dec(.part_mode, 2) == 1) return .pNx2N;
        return .pNxN;
    }
    if (!sps.amp) return if (e.dec(.part_mode, 1) == 1) .p2NxN else .pNx2N;
    if (e.dec(.part_mode, 1) == 1) {
        if (e.dec(.part_mode, 3) == 1) return .p2NxN;
        return if (e.bypass() == 1) .p2NxnD else .p2NxnU;
    }
    if (e.dec(.part_mode, 3) == 1) return .pNx2N;
    return if (e.bypass() == 1) .pnRx2N else .pnLx2N;
}

/// pcm_sample (§7.3.8.7): raw samples at PCM's bit depths, then the engine started again (9.3.2.6).
fn pcmSample(c: *Slice, x0: u32, y0: u32, log2: u3) Error!void {
    const sps = c.f.sps;
    const p = c.f.pic;
    var r: params.Reader = .{ .b = c.eng.b, .at = c.eng.nextByte() * 8 };
    const n = @as(usize, 1) << log2;
    const bd = sps.bit_depth;
    for (0..n) |y| for (0..n) |x| {
        p.y[(y0 + y) * p.width + x0 + x] = @intCast(try r.u(sps.pcm_bits[0]) << @intCast(bd - sps.pcm_bits[0]));
    };
    for (1..3) |ci| for (0..n / 2) |y| for (0..n / 2) |x| {
        p.plane(ci)[(y0 / 2 + y) * (p.width / 2) + x0 / 2 + x] = @intCast(try r.u(sps.pcm_bits[1]) << @intCast(bd - sps.pcm_bits[1]));
    };
    c.eng.start(r.at / 8);
    // A PCM CU's blocks are intra of DC to the MPM derivation (8.4.2): it reads its pcm_flag as DC.
    const nb = n >> 2;
    for (0..nb) |j| for (0..nb) |i| {
        p.blk(x0 + @as(u32, @intCast(i)) * 4, y0 + @as(u32, @intCast(j)) * 4).intra_mode = 1;
    };
}

/// The luma intra modes (8.4.2) and the chroma mode of an intra CU.
fn intraModes(c: *Slice, x0: u32, y0: u32, log2: u3, nxn: bool) Error!void {
    const e = &c.eng;
    const p = c.f.pic;
    const parts: usize = if (nxn) 4 else 1;
    const pb: u32 = if (nxn) (@as(u32, 1) << log2) / 2 else @as(u32, 1) << log2;
    var prev: [4]bool = undefined;
    for (0..parts) |i| prev[i] = e.dec(.prev_intra_luma_pred, 0) == 1;
    for (0..parts) |i| {
        const px = x0 + @as(u32, @intCast(i % 2)) * pb;
        const py = y0 + @as(u32, @intCast(i / 2)) * pb;
        var cand: [3]u6 = undefined;
        mpmList(c, px, py, &cand);
        var m: u6 = undefined;
        if (prev[i]) {
            var idx: usize = 0;
            if (e.bypass() == 1) idx = if (e.bypass() == 1) 2 else 1;
            m = cand[idx];
        } else {
            m = @intCast(e.bypassBits(5));
            std.mem.sort(u6, &cand, {}, std.sort.asc(u6));
            for (cand) |v| {
                if (m >= v) m += 1;
            }
        }
        c.cu.luma_modes[i] = m;
        const nb = pb >> 2;
        for (0..nb) |j| for (0..nb) |k| {
            const bx = px + @as(u32, @intCast(k)) * 4;
            const by = py + @as(u32, @intCast(j)) * 4;
            if (bx < c.f.sps.width and by < c.f.sps.height) p.blk(bx, by).intra_mode = m;
        };
    }
    if (!nxn) for (1..4) |i| {
        c.cu.luma_modes[i] = c.cu.luma_modes[0];
    };
    // intra_chroma_pred_mode (9.3.3.8, Table 9-46) to IntraPredModeC (Table 8-2, 4:2:0).
    var cm: u6 = 4;
    if (e.dec(.intra_chroma_pred_mode, 0) == 1) cm = @intCast(e.bypassBits(2));
    const luma = c.cu.luma_modes[0];
    c.cu.chroma_mode = if (cm == 4) luma else blk: {
        const m: u6 = switch (cm) {
            0 => 0,
            1 => 26,
            2 => 10,
            else => 1,
        };
        break :blk if (m == luma) 34 else m;
    };
}

/// candModeList (8.4.2, 8-21 to 8-26).
fn mpmList(c: *const Slice, x: u32, y: u32, out: *[3]u6) void {
    const p = c.f.pic;
    const l = c.f.sps.log2_ctb;
    var a: u6 = 1;
    var b: u6 = 1;
    if (available(c, x, y, @as(i64, x) - 1, y)) {
        const blk = p.blk(x - 1, y);
        if (blk.mode == .intra) a = blk.intra_mode;
    }
    // Above: not across the CTB's top.
    if (y > 0 and ((y - 1) >> l) == (y >> l) and available(c, x, y, x, @as(i64, y) - 1)) {
        const blk = p.blk(x, y - 1);
        if (blk.mode == .intra) b = blk.intra_mode;
    }
    if (a == b) {
        if (a < 2) {
            out.* = .{ 0, 1, 26 };
        } else out.* = .{ a, 2 + ((a + 29) % 32), 2 + ((a - 2 + 1) % 32) };
    } else {
        const third: u6 = if (a != 0 and b != 0) 0 else if (a != 1 and b != 1) 1 else 26;
        out.* = .{ a, b, third };
    }
}

/// transform_tree (§7.3.8.8): `cbf_c` the parent's chroma cbfs.
fn transformTree(c: *Slice, x0: u32, y0: u32, xb: u32, yb: u32, log2: u3, depth: u3, blk_idx: u2, max_depth: u3, intra_split: bool, parent_cbf: [2]bool) Error!void {
    const sps = c.f.sps;
    var split: bool = undefined;
    if (log2 <= sps.log2_max_tb and log2 > sps.log2_min_tb and depth < max_depth and !(intra_split and depth == 0)) {
        split = c.eng.dec(.split_transform, 5 - @as(usize, log2)) == 1;
    } else {
        const inter_split = sps.max_th_depth_inter == 0 and c.cu.mode == .inter and c.cu.part != .p2Nx2N and depth == 0;
        split = log2 > sps.log2_max_tb or (intra_split and depth == 0) or inter_split;
    }
    var cbf: [2]bool = .{ false, false };
    if (log2 > 2) {
        for (0..2) |ci| {
            if (depth == 0 or parent_cbf[ci]) cbf[ci] = c.eng.dec(.cbf_chroma, depth) == 1;
        }
    } else cbf = parent_cbf; // 4×4 luma: chroma at the parent's 8×8 (blkIdx 3)
    if (split) {
        const half = @as(u32, 1) << (log2 - 1);
        try transformTree(c, x0, y0, x0, y0, log2 - 1, depth + 1, 0, max_depth, intra_split, cbf);
        try transformTree(c, x0 + half, y0, x0, y0, log2 - 1, depth + 1, 1, max_depth, intra_split, cbf);
        try transformTree(c, x0, y0 + half, x0, y0, log2 - 1, depth + 1, 2, max_depth, intra_split, cbf);
        try transformTree(c, x0 + half, y0 + half, x0, y0, log2 - 1, depth + 1, 3, max_depth, intra_split, cbf);
        return;
    }
    var cbf_luma = true;
    if (c.cu.mode == .intra or depth != 0 or cbf[0] or cbf[1]) cbf_luma = c.eng.dec(.cbf_luma, if (depth == 0) 1 else 0) == 1;
    try transformUnit(c, x0, y0, xb, yb, log2, blk_idx, cbf_luma, cbf);
}

/// transform_unit (§7.3.8.10) and its reconstruction: intra prediction where the CU is intra, then each
/// coded block's residual added.
fn transformUnit(c: *Slice, x0: u32, y0: u32, xb: u32, yb: u32, log2: u3, blk_idx: u2, cbf_luma: bool, cbf: [2]bool) Error!void {
    const sps = c.f.sps;
    const pps = c.f.pps;
    const p = c.f.pic;
    const chroma_here = log2 > 2;
    const chroma_now = chroma_here or blk_idx == 3;
    const cbf_chroma = cbf[0] or cbf[1];
    // The TU's edges.
    const n = @as(u32, 1) << log2;
    for (0..n >> 2) |j| for (0..n >> 2) |i| {
        const bx = x0 + @as(u32, @intCast(i)) * 4;
        const by = y0 + @as(u32, @intCast(j)) * 4;
        if (bx >= sps.width or by >= sps.height) continue;
        const b = p.blk(bx, by);
        if (i == 0) b.tu_left = true;
        if (j == 0) b.tu_top = true;
        b.coded = cbf_luma;
    };
    if (cbf_luma or cbf_chroma) {
        if (pps.cu_qp_delta and !c.cu_qp_delta_coded) {
            // cu_qp_delta_abs: a TU prefix of 5 (its first bin one context, the rest another), then EG0.
            var v: u32 = 0;
            while (v < 5 and c.eng.dec(.cu_qp_delta_abs, @intFromBool(v > 0)) == 1) v += 1;
            if (v == 5) {
                var k: u5 = 0;
                while (c.eng.bypass() == 1) {
                    v += @as(u32, 1) << k;
                    k += 1;
                    if (k > 16) return error.Malformed;
                }
                v += c.eng.bypassBits(k);
            }
            const bd_off: i32 = 6 * @as(i32, sps.bit_depth - 8);
            var d: i32 = @intCast(@min(v, 1000));
            if (v != 0 and c.eng.bypass() == 1) d = -d;
            if (d < -(26 + @divTrunc(bd_off, 2)) or d > 25 + @divTrunc(bd_off, 2)) return error.Malformed;
            c.cu_qp_delta = d;
            c.cu_qp_delta_coded = true;
            setQp(c);
        }
    }
    const is_intra = c.cu.mode == .intra;
    const part_idx: usize = if (c.cu.part == .pNxN) @as(usize, @intFromBool(x0 >= c.cu.x + (@as(u32, 1) << (c.cu.log2 - 1)))) + 2 * @as(usize, @intFromBool(y0 >= c.cu.y + (@as(u32, 1) << (c.cu.log2 - 1)))) else 0;
    // Luma.
    if (is_intra) predictIntra(c, x0, y0, log2, 0, c.cu.luma_modes[part_idx]);
    if (cbf_luma) try residual(c, x0, y0, log2, 0, if (is_intra) c.cu.luma_modes[part_idx] else null);
    if (!chroma_now) return;
    const cx = if (chroma_here) x0 / 2 else xb / 2;
    const cy = if (chroma_here) y0 / 2 else yb / 2;
    const clog2: u3 = if (chroma_here) log2 - 1 else 2;
    for (1..3) |ci| {
        if (is_intra) predictIntra(c, cx, cy, clog2, ci, c.cu.chroma_mode);
        if (cbf[ci - 1]) try residual(c, cx, cy, clog2, ci, if (is_intra) c.cu.chroma_mode else null);
    }
}

/// Intra prediction (8.4.4.2) of a block at (x, y) of component `ci` (its own samples), log2 size `log2`.
fn predictIntra(c: *Slice, x: u32, y: u32, log2: u3, ci: usize, mode: u6) void {
    const p = c.f.pic;
    const sps = c.f.sps;
    const n = @as(usize, 1) << log2;
    const sh: u5 = if (ci == 0) 0 else 1;
    const stride = p.stride(ci);
    const pl = p.plane(ci);
    const pw: i64 = @intCast(sps.width >> sh);
    const ph: i64 = @intCast(sps.height >> sh);
    var r: intra.Refs = .{};
    const xc = x << sh;
    const yc = y << sh;
    const constrained = c.f.pps.constrained_intra_pred;
    // left[i] = p[−1][i − 1], top[i] = p[i − 1][−1].
    for (0..2 * n + 1) |i| {
        const yy: i64 = @as(i64, y) + @as(i64, @intCast(i)) - 1;
        const xx: i64 = @as(i64, x) - 1;
        if (xx >= 0 and yy >= 0 and yy < ph and xx < pw and available(c, xc, yc, xx << sh, yy << sh) and (!constrained or p.blk(@intCast(xx << sh), @intCast(yy << sh)).mode == .intra)) {
            r.left[i] = pl[@as(usize, @intCast(yy)) * stride + @as(usize, @intCast(xx))];
            r.left_ok[i] = true;
        }
    }
    for (1..2 * n + 1) |i| {
        const xx: i64 = @as(i64, x) + @as(i64, @intCast(i)) - 1;
        const yy: i64 = @as(i64, y) - 1;
        if (xx >= 0 and yy >= 0 and xx < pw and yy < ph and available(c, xc, yc, xx << sh, yy << sh) and (!constrained or p.blk(@intCast(xx << sh), @intCast(yy << sh)).mode == .intra)) {
            r.top[i] = pl[@as(usize, @intCast(yy)) * stride + @as(usize, @intCast(xx))];
            r.top_ok[i] = true;
        }
    }
    r.top[0] = r.left[0];
    r.top_ok[0] = r.left_ok[0];
    intra.substitute(&r, n, sps.bit_depth);
    if (ci == 0) intra.filter(&r, n, mode, sps.strong_intra_smoothing, sps.bit_depth);
    intra.predict(&r, n, mode, ci == 0, sps.bit_depth, pl[@as(usize, y) * stride + x ..], stride);
}

const ctx_idx_map = [16]u8{ 0, 1, 4, 5, 2, 3, 4, 5, 6, 6, 8, 8, 7, 7, 8, 8 };

/// residual_coding (§7.3.8.11) of a block at (x, y) of component `ci` (its own samples), then its scaling,
/// transform and addition to the prediction there. `intra_mode`: the prediction's mode (an intra block's
/// scan order).
fn residual(c: *Slice, x: u32, y: u32, log2: u3, ci: usize, intra_mode: ?u6) Error!void {
    const pps = c.f.pps;
    const e = &c.eng;
    const n = @as(usize, 1) << log2;
    const coefs = c.coefs[0 .. n * n];
    @memset(coefs, 0);
    var ts = false;
    if (pps.transform_skip and !c.bypass and log2 == 2) ts = e.dec(.transform_skip, @intFromBool(ci > 0)) == 1;
    // last_sig_coeff prefixes (TR, cMax 2·log2 − 1) and suffixes.
    const off: usize = if (ci == 0) 3 * (@as(usize, log2) - 2) + ((@as(usize, log2) - 1) >> 2) else 15;
    const shift: u3 = if (ci == 0) @intCast((@as(usize, log2) + 1) >> 2) else log2 - 2;
    const cmax: usize = (@as(usize, log2) << 1) - 1;
    var px: usize = 0;
    while (px < cmax and e.dec(.last_x_prefix, off + (px >> shift)) == 1) px += 1;
    var py: usize = 0;
    while (py < cmax and e.dec(.last_y_prefix, off + (py >> shift)) == 1) py += 1;
    var lx = px;
    var ly = py;
    if (px > 3) {
        const b: u5 = @intCast((px >> 1) - 1);
        lx = (@as(usize, 1) << b) * (2 + (px & 1)) + e.bypassBits(b);
    }
    if (py > 3) {
        const b: u5 = @intCast((py >> 1) - 1);
        ly = (@as(usize, 1) << b) * (2 + (py & 1)) + e.bypassBits(b);
    }
    // scanIdx (7.4.9.11): intra 4×4 and 8×8 luma, 4×4 chroma, by the mode.
    var kind: scan.Kind = .diag;
    if (intra_mode) |m| if (log2 == 2 or (log2 == 3 and ci == 0)) {
        if (m >= 6 and m <= 14) kind = .vertical else if (m >= 22 and m <= 30) kind = .horizontal;
    };
    if (kind == .vertical) std.mem.swap(usize, &lx, &ly);
    if (lx >= n or ly >= n) return error.Malformed;
    const sub = scan.subBlocks(log2, kind);
    const inner = &scan.s4[@backingInt(kind)];
    const sbw = n >> 2;
    // Find the last position's sub-block and place in it.
    var last_sb: usize = sub.len - 1;
    var last_pos: usize = 16;
    while (true) {
        if (last_pos == 0) {
            if (last_sb == 0) return error.Malformed;
            last_sb -= 1;
            last_pos = 16;
        }
        last_pos -= 1;
        const xc = @as(usize, sub[last_sb].x) * 4 + inner[last_pos].x;
        const yc = @as(usize, sub[last_sb].y) * 4 + inner[last_pos].y;
        if (xc == lx and yc == ly) break;
    }
    var csbf: [64]bool = @splat(false);
    var greater1_ctx: usize = 1;
    var first_g1_subblock = true;
    const sign_hide_ok = pps.sign_hiding and !c.bypass;
    var i: usize = last_sb + 1;
    while (i > 0) {
        i -= 1;
        const xs = sub[i].x;
        const ys = sub[i].y;
        var infer_dc = false;
        if (i < last_sb and i > 0) {
            var ctx: usize = 0;
            if (xs + 1 < sbw) ctx += @intFromBool(csbf[@as(usize, ys) * sbw + xs + 1]);
            if (ys + 1 < sbw) ctx += @intFromBool(csbf[(@as(usize, ys) + 1) * sbw + xs]);
            csbf[@as(usize, ys) * sbw + xs] = e.dec(.coded_sub_block, @min(ctx, 1) + @as(usize, if (ci > 0) 2 else 0)) == 1;
            infer_dc = true;
        } else csbf[@as(usize, ys) * sbw + xs] = true;
        var sig: [16]bool = @splat(false);
        var nsig: usize = 0;
        var pos: [16]u8 = undefined; // scan positions of the significant ones, highest first
        if (i == last_sb) {
            sig[last_pos] = true;
            pos[0] = @intCast(last_pos);
            nsig = 1;
        }
        if (csbf[@as(usize, ys) * sbw + xs]) {
            var prev_csbf: usize = 0;
            if (xs + 1 < sbw) prev_csbf += @intFromBool(csbf[@as(usize, ys) * sbw + xs + 1]);
            if (ys + 1 < sbw) prev_csbf += @as(usize, @intFromBool(csbf[(@as(usize, ys) + 1) * sbw + xs])) << 1;
            var nn: usize = if (i == last_sb) last_pos else 16;
            while (nn > 0) {
                nn -= 1;
                if (nn == 0 and infer_dc) {
                    sig[0] = true;
                    pos[nsig] = 0;
                    nsig += 1;
                    break;
                }
                const xc = @as(usize, xs) * 4 + inner[nn].x;
                const yc = @as(usize, ys) * 4 + inner[nn].y;
                var sctx: usize = undefined;
                if (log2 == 2) {
                    sctx = ctx_idx_map[(yc << 2) + xc];
                } else if (xc + yc == 0) {
                    sctx = 0;
                } else {
                    const xp = xc & 3;
                    const yp = yc & 3;
                    sctx = switch (prev_csbf) {
                        0 => if (xp + yp == 0) 2 else if (xp + yp < 3) 1 else 0,
                        1 => if (yp == 0) 2 else if (yp == 1) 1 else 0,
                        2 => if (xp == 0) 2 else if (xp == 1) 1 else 0,
                        else => 2,
                    };
                    if (ci == 0) {
                        if (xs + ys > 0) sctx += 3;
                        sctx += if (log2 == 3) (if (kind == .diag) @as(usize, 9) else 15) else 21;
                    } else sctx += if (log2 == 3) @as(usize, 9) else 12;
                }
                if (e.dec(.sig_coeff, if (ci == 0) sctx else 27 + sctx) == 1) {
                    sig[nn] = true;
                    pos[nsig] = @intCast(nn);
                    nsig += 1;
                    infer_dc = false;
                }
            }
        }
        if (nsig == 0) continue;
        // coeff_abs_level_greater1_flag (at most 8) and greater2_flag (the first greater1's), 9.3.4.2.6.
        var ctx_set: usize = if (i == 0 or ci > 0) 0 else 2;
        const last_g1: usize = if (first_g1_subblock) 1 else greater1_ctx;
        if (last_g1 == 0) ctx_set += 1;
        first_g1_subblock = false;
        greater1_ctx = 1;
        var g1: [16]bool = @splat(false);
        var first_g1: ?usize = null;
        for (0..@min(nsig, 8)) |k| {
            const inc = ctx_set * 4 + @min(3, greater1_ctx) + @as(usize, if (ci > 0) 16 else 0);
            g1[k] = e.dec(.gt1, inc) == 1;
            if (greater1_ctx > 0) greater1_ctx = if (g1[k]) 0 else greater1_ctx + 1;
            if (g1[k] and first_g1 == null) first_g1 = k;
        }
        var g2 = false;
        if (first_g1 != null) g2 = e.dec(.gt2, ctx_set + @as(usize, if (ci > 0) 4 else 0)) == 1;
        const hidden = sign_hide_ok and @as(usize, pos[0]) - pos[nsig - 1] > 3;
        const nsigns: u5 = @intCast(if (hidden) nsig - 1 else nsig);
        var signs: u32 = if (nsigns == 0) 0 else e.bypassBits(nsigns) << @intCast(32 - @as(u6, nsigns));
        // coeff_abs_level_remaining and the levels.
        var rice: u5 = 0;
        var sum: u32 = 0;
        for (0..nsig) |k| {
            var base: u32 = 1 + @as(u32, @intFromBool(g1[k])) + @as(u32, @intFromBool(first_g1 == k and g2));
            const thresh: u32 = if (k < 8) (if (first_g1 == k) @as(u32, 3) else 2) else 1;
            if (base == thresh) {
                const rem = try remaining(e, rice);
                base += rem;
                if (base > 3 * (@as(u32, 1) << rice)) rice = @min(rice + 1, 4);
            }
            if (base > 32768) return error.Malformed;
            sum += base;
            var v: i32 = @intCast(base);
            const last = k == nsig - 1;
            if (!(hidden and last)) {
                if (signs & 0x8000_0000 != 0) v = -v;
                signs <<= 1;
            } else if (sum & 1 == 1) v = -v;
            const xc = @as(usize, xs) * 4 + inner[pos[k]].x;
            const yc = @as(usize, ys) * 4 + inner[pos[k]].y;
            coefs[yc * n + xc] = v;
        }
    }
    try addResidual(c, x, y, log2, ci, ts, intra_mode);
}

/// coeff_abs_level_remaining (9.3.3.11): a TR prefix of `rice`, then EG(rice + 1) past 4 ones.
fn remaining(e: *cabac.Engine, rice: u5) Error!u32 {
    var q: u32 = 0;
    while (e.bypass() == 1) {
        q += 1;
        if (q > 30) return error.Malformed;
    }
    if (q < 4) return (q << rice) + e.bypassBits(rice);
    const extra: u5 = @intCast(q - 3);
    if (@as(u32, extra) + rice > 24) return error.Malformed;
    return (((@as(u32, 1) << extra) + 2) << rice) + e.bypassBits(extra + rice);
}

/// QpC from qPi (Table 8-10, ChromaArrayType 1).
pub fn chromaQp(qpi: i32) i32 {
    if (qpi < 30) return qpi;
    if (qpi >= 43) return qpi - 6;
    const t = [13]i32{ 29, 30, 31, 32, 33, 33, 34, 34, 35, 35, 36, 36, 37 };
    return t[@intCast(qpi - 30)];
}

/// The coefficients scaled, transformed and added to the prediction at (x, y) of component `ci`.
fn addResidual(c: *Slice, x: u32, y: u32, log2: u3, ci: usize, ts: bool, intra_mode: ?u6) Error!void {
    const sps = c.f.sps;
    const pps = c.f.pps;
    const p = c.f.pic;
    const n = @as(usize, 1) << log2;
    const coefs = c.coefs[0 .. n * n];
    const bd = sps.bit_depth;
    const bd_off: i32 = 6 * @as(i32, bd - 8);
    if (!c.bypass) {
        var qp: i32 = c.qp_y + bd_off;
        if (ci > 0) {
            const off: i32 = if (ci == 1) @as(i32, pps.cb_qp_offset) + c.h.cb_qp_offset else @as(i32, pps.cr_qp_offset) + c.h.cr_qp_offset;
            const qpi = std.math.clamp(c.qp_y + off, -bd_off, 57);
            qp = chromaQp(qpi) + bd_off;
        }
        // The scaling factor m: 16 when lists are off or the block is skipped (7.4.5).
        var factors: ?[]const u8 = null;
        if (sps.scaling_enabled and !(ts and n > 4)) {
            const s = if (pps.scaling) |*ps| ps else &sps.scaling;
            const matrix = ci + @as(usize, if (intra_mode == null) 3 else 0);
            factors = switch (log2) {
                2 => &s.f4[matrix],
                3 => &s.f8[matrix],
                4 => &s.f16[matrix],
                else => &s.f32[if (matrix < 3) 0 else 3],
            };
        }
        transform.scale(coefs, log2, bd, qp, factors);
        if (ts) {
            transform.skip(coefs, log2, bd);
        } else transform.inverse(coefs, log2, intra_mode != null and ci == 0 and log2 == 2, bd);
    }
    const stride = p.stride(ci);
    const pl = p.plane(ci);
    const max: i32 = (@as(i32, 1) << bd) - 1;
    for (0..n) |j| for (0..n) |i| {
        const at = (@as(usize, y) + j) * stride + x + i;
        pl[at] = @intCast(std.math.clamp(@as(i32, pl[at]) + coefs[j * n + i], 0, max));
    };
}
