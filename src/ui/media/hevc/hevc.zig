// SPDX-License-Identifier: MIT

//! `zui.media.hevc` (#977, #989): an HEVC (H.265) decoder (Rec. ITU-T
//! H.265 (01/2026)) of the Main, Main 10 and Main Still Picture profiles:
//! NAL units (Annex B start codes, or an hvcC's length-prefixed ones,
//! ISO/IEC 14496-15 §8.3.3), parameter sets (params.zig), slice segment
//! headers (slice.zig), CTUs through CABAC (ctu.zig, cabac.zig), intra
//! (intra.zig) and inter prediction (inter.zig), transforms (transform.zig),
//! the deblocking filter and SAO (filter.zig); here picture order counts
//! (8.3.1), reference picture sets and marking (8.3.2), reference lists
//! (8.3.4) and the decoded picture buffer's output order (C.5.2).
//!
//! Untrusted input: frames past `max_pixels` refused before anything is
//! allocated; a NAL unit that fails drops its picture, the rest go on;
//! pictures a slice references that aren't there fail it.
// ponytail: 4:2:0 at 8 to 10 bits only; one layer, the highest temporal
// sub-layer; missing references not generated (8.3.3); one thread (tiles
// and wavefronts decoded in order).

const std = @import("std");
const bits = @import("../h264/bits.zig");
pub const params = @import("params.zig");
pub const slice = @import("slice.zig");
pub const pic = @import("pic.zig");
const ctu = @import("ctu.zig");
const filter = @import("filter.zig");
const cabac = @import("cabac.zig");
const av1 = @import("../av1/av1.zig");
pub const inter = @import("inter.zig");

pub const Error = params.Error;
pub const Picture = pic.Picture;

pub const max_pictures = params.max_dpb + 2;

/// A frame given out: the decoded picture and its conformance window.
pub const Frame = struct {
    picture: *const Picture,
    left: usize,
    top: usize,
    width: usize,
    height: usize,
    full_range: bool,
    matrix: u8,
    pts: i64,

    pub fn at(f: *const Frame, plane: usize, x: usize, y: usize) u16 {
        const p = f.picture;
        const sh: u1 = @intFromBool(plane != 0);
        return p.plane(plane)[((f.top >> sh) + y) * p.stride(plane) + (f.left >> sh) + x];
    }

    const View = struct {
        f: *const Frame,
        width: [3]usize,
        height: [3]usize,
        num_planes: usize = 3,
        bit_depth: u5,
        sub_x: u1 = 1,
        sub_y: u1 = 1,
        pub fn at(v: *const View, plane: usize, x: usize, y: usize) u16 {
            return v.f.at(plane, x, y);
        }
    };

    /// The frame as opaque 8-bit ARGB pixels in a `w` × `h` image, by its VUI's matrix and range
    /// (unspecified: BT.601), chroma brought up bilinearly as AV1's.
    pub fn toRgbInto(f: *const Frame, out: []u32, w: usize, h: usize) void {
        const cw = (f.width + 1) / 2;
        const ch = (f.height + 1) / 2;
        const v: View = .{ .f = f, .width = .{ f.width, cw, cw }, .height = .{ f.height, ch, ch }, .bit_depth = f.picture.bit_depth };
        av1.toPixelsInto(&v, .{ .matrix = if (f.matrix == 2) 6 else f.matrix, .full_range = f.full_range }, out, w, h);
    }
};

const Ctxs = [cabac.total]cabac.State;

pub const Decoder = struct {
    gpa: std.mem.Allocator,
    max_pixels: u64,
    length_size: u3 = 0,
    /// Review of #1110: the parameter sets (most of a megabyte with their scaling lists) on the heap, so a
    /// decoder, and every video player holding one, fits a thread's stack.
    sets: *Sets,
    pictures: [max_pictures]?*Picture = @splat(null),
    rbsp: std.ArrayList(u8) = .empty,
    // The picture being decoded.
    cur: ?*Picture = null,
    cur_sps: u8 = 0,
    cur_pps: u8 = 0,
    failed: bool = false,
    ctbs: []pic.Ctb = &.{},
    rs_to_ts: []u32 = &.{},
    ts_to_rs: []u32 = &.{},
    tile_id: []u16 = &.{},
    slices: std.ArrayList(pic.SliceFilter) = .empty,
    /// The last independent slice segment's header (a dependent one takes it), its index, and the contexts
    /// it and wavefronts left.
    last: ?slice.Header = null,
    ds_ctx: Ctxs = undefined,
    ds_ok: bool = false,
    /// The QP the last segment ended at (`ctu.decodeSlice`'s `ds_qp`).
    ds_qp: i32 = 0,
    wpp_ctx: Ctxs = undefined,
    wpp_ok: bool = false,
    // Picture order count (8.3.1).
    prev_tid0_poc: i32 = 0,
    first: bool = true,
    no_rasl_output: bool = false,
    skip_rasl: bool = false,
    // Reference lists of the current slice (inter.zig's).
    refs: [2][slice.max_refs]?*Picture = @splat(@splat(null)),
    ref_long: [2][slice.max_refs]bool = @splat(@splat(false)),
    st_before: [16]*Picture = undefined,
    st_after: [16]*Picture = undefined,
    lt_curr: [32]*Picture = undefined,
    n_before: usize = 0,
    n_after: usize = 0,
    n_lt: usize = 0,
    next_id: u32 = 1,
    ready: std.ArrayList(*Picture) = .empty,
    held: ?*Picture = null,
    pts: i64 = 0,
    shown: Frame = undefined,
    latency: [max_pictures]u32 = @splat(0),
    inter_state: inter.State = .{},

    pub const Sets = struct {
        spss: [16]?params.Sps = @splat(null),
        sps_hash: [16]u64 = @splat(0),
        ppss: [64]?params.Pps = @splat(null),
    };

    pub fn init(gpa: std.mem.Allocator, max_pixels: u64) error{OutOfMemory}!Decoder {
        const sets = try gpa.create(Sets);
        sets.* = .{};
        return .{ .gpa = gpa, .max_pixels = max_pixels, .sets = sets };
    }

    pub fn deinit(d: *Decoder) void {
        for (&d.pictures) |*p| if (p.*) |x| {
            x.deinit();
            d.gpa.destroy(x);
            p.* = null;
        };
        d.rbsp.deinit(d.gpa);
        d.gpa.free(d.ctbs);
        d.gpa.free(d.rs_to_ts);
        d.gpa.free(d.ts_to_rs);
        d.gpa.free(d.tile_id);
        d.slices.deinit(d.gpa);
        d.ready.deinit(d.gpa);
        d.inter_state.deinit(d.gpa);
        d.gpa.destroy(d.sets);
    }

    /// Forgets every picture (a seek): decoding starts again at the next IRAP picture.
    pub fn reset(d: *Decoder) void {
        d.dropCurrent();
        for (d.pictures) |p| if (p) |x| {
            x.reference = .none;
            x.waiting = false;
            x.output = false;
            x.used = false;
        };
        d.ready.clearRetainingCapacity();
        d.held = null;
        d.first = true;
        d.last = null;
    }

    /// An hvcC (ISO/IEC 14496-15 §8.3.3.1): its length size, then its arrays' parameter sets.
    pub fn configure(d: *Decoder, hvcc: []const u8) Error!void {
        if (hvcc.len < 23 or hvcc[0] != 1) return error.Malformed;
        d.length_size = @intCast((hvcc[21] & 3) + 1);
        if (d.length_size == 3) return error.Malformed;
        var at: usize = 23;
        for (0..hvcc[22]) |_| {
            if (at + 3 > hvcc.len) return error.Malformed;
            const n = std.mem.readInt(u16, hvcc[at + 1 ..][0..2], .big);
            at += 3;
            for (0..n) |_| {
                if (at + 2 > hvcc.len) return error.Malformed;
                const len = std.mem.readInt(u16, hvcc[at..][0..2], .big);
                at += 2;
                if (at + len > hvcc.len or len < 2) return error.Malformed;
                try d.nal(hvcc[at..][0..len]);
                at += len;
            }
        }
    }

    /// A packet's NAL units (an access unit's, or any run of them). `pts` goes with the pictures it starts.
    pub fn decode(d: *Decoder, bytes: []const u8, pts: i64) Error!void {
        d.pts = pts;
        var first_err: ?Error = null;
        if (d.length_size == 0) {
            var start = nextStart(bytes, 0);
            while (start) |st| {
                const nx = nextStart(bytes, st);
                var e = if (nx) |n| n - 3 else bytes.len;
                while (e > st and bytes[e - 1] == 0) e -= 1;
                if (e > st) d.nal(bytes[st..e]) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    if (first_err == null) first_err = err;
                };
                start = nx;
            }
        } else {
            var at: usize = 0;
            const ls: usize = d.length_size;
            while (at + ls <= bytes.len) {
                var len: usize = 0;
                for (bytes[at..][0..ls]) |b| len = len << 8 | b;
                at += ls;
                if (len > bytes.len - at) return error.Malformed;
                d.nal(bytes[at..][0..len]) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    if (first_err == null) first_err = err;
                };
                at += len;
            }
        }
        if (first_err) |e| return e;
    }

    pub fn endPicture(d: *Decoder) Error!void {
        try d.finish();
    }

    pub fn flush(d: *Decoder) Error!void {
        try d.finish();
        while (try d.bump()) {}
    }

    /// The next frame in output order, valid until the next call of any of the decoder's.
    pub fn next(d: *Decoder) ?*const Frame {
        if (d.held) |h| {
            h.used = h.reference != .none or h.waiting or h.output;
            d.held = null;
        }
        if (d.ready.items.len == 0) return null;
        const p = d.ready.orderedRemove(0);
        p.output = false;
        d.held = p;
        d.shown = .{
            .picture = p,
            .left = p.crop[0],
            .top = p.crop[2],
            .width = p.width - p.crop[0] - p.crop[1],
            .height = p.height - p.crop[2] - p.crop[3],
            .full_range = p.full_range,
            .matrix = p.matrix,
            .pts = p.pts,
        };
        return &d.shown;
    }

    /// Whether a picture at or before `pts` waits to be given out.
    pub fn holds(d: *const Decoder, pts: i64) bool {
        for (d.pictures) |pp| if (pp) |x| {
            if ((x.waiting or x.output) and x.pts <= pts) return true;
        };
        return false;
    }

    fn nal(d: *Decoder, unit: []const u8) Error!void {
        if (unit.len < 2 or unit[0] & 0x80 != 0) return error.Malformed;
        const ty: slice.Nal = @fromBackingInt(@intCast(@as(u6, @intCast((unit[0] >> 1) & 63))));
        const layer = (@as(u8, unit[0] & 1) << 5) | (unit[1] >> 3);
        const tid_plus1 = unit[1] & 7;
        if (tid_plus1 == 0) return error.Malformed;
        if (layer != 0) return; // other layers' (multilayer extensions)
        try d.rbsp.resize(d.gpa, unit.len);
        const rb = bits.unescape(unit[2..], d.rbsp.items);
        switch (ty) {
            .sps => {
                const s = try params.parseSps(rb, d.max_pixels);
                if (d.cur != null and s.id == d.cur_sps) try d.finish();
                // A different SPS of this id: the PPSs read against the last (their tiles, depths) go.
                const hash = std.hash.Wyhash.hash(0, rb);
                if (d.sets.spss[s.id] != null and d.sets.sps_hash[s.id] != hash) {
                    for (&d.sets.ppss) |*pp| if (pp.*) |x| if (x.sps_id == s.id) {
                        pp.* = null;
                    };
                }
                d.sets.spss[s.id] = s;
                d.sets.sps_hash[s.id] = hash;
            },
            .pps => {
                const p = try params.parsePps(rb, &d.sets.spss);
                if (d.cur != null and p.id == d.cur_pps) try d.finish();
                d.sets.ppss[p.id] = p;
            },
            .eos => {
                try d.finish();
                d.first = true;
            },
            .aud, .eob => try d.finish(),
            .vps => {},
            else => {
                const v = @backingInt(ty);
                if (v <= 9 or (v >= 16 and v <= 21)) try d.sliceNal(rb, ty, @intCast(tid_plus1 - 1));
            },
        }
    }

    fn sliceNal(d: *Decoder, rb: []const u8, ty: slice.Nal, tid: u3) Error!void {
        const pps_id = try slice.ppsId(rb, ty);
        if (d.sets.ppss[pps_id] == null) return error.Malformed;
        const pps = &d.sets.ppss[pps_id].?;
        if (d.sets.spss[pps.sps_id] == null) return error.Malformed;
        const sps = &d.sets.spss[pps.sps_id].?;
        // A picture's first slice ends the one before.
        var r: params.Reader = .{ .b = rb };
        const first_in_pic = try r.flag();
        if (first_in_pic) try d.finish();
        // RASL pictures of a CRA that starts decoding aren't decodable (8.1.3): left out.
        if (first_in_pic) {
            if (ty.isIrap()) d.skip_rasl = ty.isIdr() or ty.isBla() or d.first;
            if (ty.isRasl() and d.skip_rasl) {
                d.failed = true;
                return;
            }
            if (!ty.isIrap() and d.first) return; // nothing decodable before the first IRAP picture
        }
        if (d.cur == null) {
            if (!first_in_pic) return error.Malformed; // a picture's first slice lost
            const h = try slice.parse(rb, ty, sps, pps, null);
            try d.begin(&h, ty, tid, pps.sps_id, pps_id);
        } else if (pps.sps_id != d.cur_sps) return error.Malformed;
        if (d.failed) return;
        const h = slice.parse(rb, ty, sps, pps, if (d.last) |*l| l else null) catch |e| {
            d.failed = true;
            return e;
        };
        d.decodeSlice(rb, &h, sps, pps) catch |e| {
            if (e == error.OutOfMemory) return e;
            d.failed = true;
            return e;
        };
    }

    fn freePicture(d: *Decoder, sps: *const params.Sps) Error!*Picture {
        for (d.pictures) |pp| if (pp) |p| {
            if (!p.used and p.width == sps.width and p.height == sps.height and p.bit_depth == sps.bit_depth) return p;
        };
        for (&d.pictures) |*slot| if (slot.*) |p| {
            if (!p.used) {
                p.deinit();
                d.gpa.destroy(p);
                slot.* = null;
            }
        };
        for (&d.pictures) |*slot| if (slot.* == null) {
            const p = try d.gpa.create(Picture);
            errdefer d.gpa.destroy(p);
            p.* = try Picture.init(d.gpa, sps.width, sps.height, sps.bit_depth);
            slot.* = p;
            return p;
        };
        return error.TooLarge;
    }

    fn begin(d: *Decoder, h: *const slice.Header, ty: slice.Nal, tid: u3, sps_id: u8, pps_id: u8) Error!void {
        const sps = &d.sets.spss[sps_id].?;
        const pps = &d.sets.ppss[pps_id].?;
        d.cur_sps = sps_id;
        d.cur_pps = pps_id;
        // POC (8.3.1).
        const irap_reset = ty.isIrap() and (ty.isIdr() or ty.isBla() or d.first);
        const max_lsb: i32 = @as(i32, 1) << sps.log2_max_poc_lsb;
        const poc: i32 = if (irap_reset) @intCast(h.poc_lsb) else pocOf(d.prev_tid0_poc, h.poc_lsb, max_lsb);
        if (tid == 0 and !ty.isSubLayerNonRef() and !(@backingInt(ty) >= 6 and @backingInt(ty) <= 9)) d.prev_tid0_poc = poc;
        // References (8.3.2), then the DPB's bumping before the picture (C.5.2.2).
        try d.applyRps(h, sps, poc, irap_reset);
        if (irap_reset and !d.first) {
            if (h.no_output_of_prior_pics or ty == .cra) {
                // CRA with NoRaslOutputFlag infers no_output_of_prior_pics as 1 (C.5.2.2).
                for (d.pictures) |pp| if (pp) |x| {
                    x.waiting = false;
                    if (!x.output and x != d.held) x.used = false;
                };
            } else while (try d.bump()) {}
        }
        try d.bumpBefore(sps);
        d.first = false;
        // The picture.
        const p = try d.freePicture(sps);
        const nctb = @as(usize, sps.widthCtbs()) * sps.heightCtbs();
        try d.fitTables(nctb);
        @memset(d.ctbs, .{});
        ctu.Frame.tileScan(sps, pps, d.rs_to_ts, d.ts_to_rs, d.tile_id);
        d.slices.clearRetainingCapacity();
        @memset(p.blks, .{});
        // Grey where no slice reaches (a stream cut short).
        const mid: u16 = @as(u16, 1) << (sps.bit_depth - 1);
        @memset(p.y, mid);
        @memset(p.cb, mid);
        @memset(p.cr, mid);
        p.used = true;
        p.waiting = false;
        p.output = false;
        p.reference = .none;
        p.poc = poc;
        p.id = d.next_id;
        d.next_id +%= 1;
        p.pts = d.pts;
        p.crop = sps.crop;
        p.full_range = sps.full_range;
        p.matrix = sps.matrix;
        p.pic_output = h.pic_output and !(ty.isRasl() and d.skip_rasl);
        d.cur = p;
        d.failed = false;
        d.last = null;
        d.ds_ok = false;
        d.wpp_ok = false;
    }

    /// The per-CTB tables at `nctb` CTBs: all made before any is kept, so a failure leaves none half made.
    fn fitTables(d: *Decoder, nctb: usize) Error!void {
        if (d.ctbs.len == nctb and d.rs_to_ts.len == nctb) return;
        const ctbs = try d.gpa.alloc(pic.Ctb, nctb);
        errdefer d.gpa.free(ctbs);
        const rs_to_ts = try d.gpa.alloc(u32, nctb);
        errdefer d.gpa.free(rs_to_ts);
        const ts_to_rs = try d.gpa.alloc(u32, nctb);
        errdefer d.gpa.free(ts_to_rs);
        const tile_id = try d.gpa.alloc(u16, nctb);
        d.gpa.free(d.ctbs);
        d.gpa.free(d.rs_to_ts);
        d.gpa.free(d.ts_to_rs);
        d.gpa.free(d.tile_id);
        d.ctbs = ctbs;
        d.rs_to_ts = rs_to_ts;
        d.ts_to_rs = ts_to_rs;
        d.tile_id = tile_id;
    }

    /// The reference picture set (8.3.2): what the picture keeps, its lists' pictures.
    fn applyRps(d: *Decoder, h: *const slice.Header, sps: *const params.Sps, poc: i32, idr_like: bool) Error!void {
        d.n_before = 0;
        d.n_after = 0;
        d.n_lt = 0;
        if (idr_like and h.rps.count() == 0 and h.lt_count == 0) {
            for (d.pictures) |pp| if (pp) |x| d.unref(x);
            return;
        }
        var keep: [max_pictures]bool = @splat(false);
        const max_lsb: i32 = @as(i32, 1) << sps.log2_max_poc_lsb;
        const fits = struct {
            fn f(x: *const Picture, s: *const params.Sps) bool {
                return x.width == s.width and x.height == s.height and x.bit_depth == s.bit_depth;
            }
        }.f;
        for (0..h.rps.count()) |i| {
            const want = poc +% h.rps.delta[i];
            for (d.pictures, 0..) |pp, k| if (pp) |x| {
                // The first of its order count only, of the picture's own size (a hostile stream's pictures
                // may share one, or come from another sequence).
                if (x.reference != .none and x.poc == want and fits(x, sps)) {
                    keep[k] = true;
                    if (h.rps.used[i]) {
                        if (i < h.rps.neg) {
                            d.st_before[d.n_before] = x;
                            d.n_before += 1;
                        } else {
                            d.st_after[d.n_after] = x;
                            d.n_after += 1;
                        }
                    }
                    break;
                }
            };
        }
        for (0..h.lt_count) |i| {
            var want: i32 = @intCast(h.lt_poc[i]);
            if (h.lt_msb_present[i]) want = poc -% @as(i32, @intCast(h.lt_msb_cycle[i])) *% max_lsb -% (@as(i32, @intCast(h.poc_lsb)) - @as(i32, @intCast(h.lt_poc[i])));
            for (d.pictures, 0..) |pp, k| if (pp) |x| {
                if (x.reference == .none or !fits(x, sps)) continue;
                const match = if (h.lt_msb_present[i]) x.poc == want else @mod(x.poc, max_lsb) == want;
                if (match) {
                    keep[k] = true;
                    x.reference = .long;
                    if (h.lt_used[i]) {
                        d.lt_curr[d.n_lt] = x;
                        d.n_lt += 1;
                    }
                    break;
                }
            };
        }
        for (d.pictures, 0..) |pp, k| if (pp) |x| {
            if (!keep[k]) d.unref(x);
        };
    }

    fn unref(d: *Decoder, x: *Picture) void {
        x.reference = .none;
        if (!x.waiting and !x.output and x != d.held and x != d.cur) x.used = false;
    }

    /// C.5.2.2: before a picture, bumping while more wait than may be reordered, a picture's latency is past
    /// its limit, or the buffer is full.
    fn bumpBefore(d: *Decoder, sps: *const params.Sps) Error!void {
        while (true) {
            var waiting: usize = 0;
            var stored: usize = 0;
            var late = false;
            const lim: u64 = (@as(u64, sps.max_num_reorder) + sps.max_latency_increase) -| 1;
            for (d.pictures, 0..) |pp, k| if (pp) |x| {
                if (x.waiting) {
                    waiting += 1;
                    if (sps.max_latency_increase != 0 and d.latency[k] >= lim) late = true;
                }
                if (x.waiting or x.reference != .none) stored += 1;
            };
            if (waiting == 0) return;
            if (waiting > sps.max_num_reorder or late or stored >= sps.max_dec_pic_buffering) {
                if (!try d.bump()) return;
            } else return;
        }
    }

    fn bump(d: *Decoder) Error!bool {
        var best: ?*Picture = null;
        for (d.pictures) |pp| if (pp) |x| {
            if (x.waiting and (best == null or x.poc < best.?.poc)) best = x;
        };
        const b = best orelse return false;
        try d.ready.append(d.gpa, b);
        b.waiting = false;
        b.output = true;
        if (b.reference == .none and b != d.held and b != d.cur) {} // freed once given out (next)
        return true;
    }

    fn dropCurrent(d: *Decoder) void {
        if (d.cur) |p| {
            p.used = false;
            d.cur = null;
        }
    }

    fn decodeSlice(d: *Decoder, rb: []const u8, h: *const slice.Header, sps: *const params.Sps, pps: *const params.Pps) Error!void {
        const p = d.cur.?;
        if (h.first_in_pic != (d.slices.items.len == 0)) return error.Malformed;
        // The reference lists (8.3.4).
        if (h.type != .i) try d.refLists(h);
        if (!h.dependent) {
            try d.slices.append(d.gpa, .{
                .deblocking_disabled = h.deblocking_disabled,
                .beta_offset = h.beta_offset,
                .tc_offset = h.tc_offset,
                .across_slices = h.loop_filter_across_slices,
                .cb_qp_offset = h.cb_qp_offset,
                .cr_qp_offset = h.cr_qp_offset,
                .addr = h.address,
                .sao_luma = h.sao_luma,
                .sao_chroma = h.sao_chroma,
            });
        } else if (d.slices.items.len == 0) return error.Malformed;
        var f: ctu.Frame = .{
            .sps = sps,
            .pps = pps,
            .pic = p,
            .ctbs = d.ctbs,
            .rs_to_ts = d.rs_to_ts,
            .ts_to_rs = d.ts_to_rs,
            .tile_id = d.tile_id,
            .slices = &d.slices,
            .gpa = d.gpa,
        };
        var c: ctu.Slice = .{
            .f = &f,
            .h = h,
            .eng = undefined,
            .slice_idx = @intCast(d.slices.items.len - 1),
            .slice_addr = d.slices.items[d.slices.items.len - 1].addr,
        };
        var hooks: ctu.InterHooks = undefined;
        if (h.type != .i) {
            d.inter_state.prepare(d, h);
            hooks = inter.hooks(&d.inter_state);
            c.hooks = &hooks;
        }
        try ctu.decodeSlice(&c, rb, if (d.wpp_ok) &d.wpp_ctx else null, if (h.dependent and d.ds_ok) &d.ds_ctx else null, if (h.dependent and d.ds_ok) d.ds_qp else null);
        d.ds_ctx = c.eng.ctx;
        d.ds_qp = c.last_qp;
        d.ds_ok = true;
        if (c.wpp_saved) {
            d.wpp_ctx = c.wpp;
            d.wpp_ok = true;
        }
        if (!h.dependent) d.last = h.*;
    }

    fn refLists(d: *Decoder, h: *const slice.Header) Error!void {
        const total = d.n_before + d.n_after + d.n_lt;
        // References missing, or more than a list can hold (NumPicTotalCurr is at most 15, A.4.1's DPB less one).
        if (total == 0 or total != h.picsTotalCurr() or total > slice.max_refs) return error.Malformed;
        for (0..2) |l| {
            if (l == 1 and h.type != .b) break;
            const n = h.num_ref_idx[l];
            const len = @max(n, total);
            var temp: [32]*Picture = undefined;
            var long: [32]bool = undefined;
            var k: usize = 0;
            while (k < len) {
                const first = if (l == 0) d.st_before[0..d.n_before] else d.st_after[0..d.n_after];
                const second = if (l == 0) d.st_after[0..d.n_after] else d.st_before[0..d.n_before];
                for (first) |x| if (k < len) {
                    temp[k] = x;
                    long[k] = false;
                    k += 1;
                };
                for (second) |x| if (k < len) {
                    temp[k] = x;
                    long[k] = false;
                    k += 1;
                };
                for (d.lt_curr[0..d.n_lt]) |x| if (k < len) {
                    temp[k] = x;
                    long[k] = true;
                    k += 1;
                };
            }
            for (0..n) |i| {
                const e = if (h.list_modified[l]) h.list_entry[l][i] else i;
                if (e >= len) return error.Malformed;
                d.refs[l][i] = temp[e];
                d.ref_long[l][i] = long[e];
            }
            for (n..slice.max_refs) |i| d.refs[l][i] = null;
        }
    }

    /// The picture's end: the loop filters, its marking as a short-term reference, its place in the buffer.
    fn finish(d: *Decoder) Error!void {
        const p = d.cur orelse return;
        if (d.failed or d.slices.items.len == 0) {
            d.dropCurrent();
            return;
        }
        // Review of #1110: a picture some CTB of which no slice reached is dropped, not shown grey (no concealment).
        for (d.ctbs) |c| if (!c.decoded) {
            d.dropCurrent();
            return;
        };
        const sps = &d.sets.spss[d.cur_sps].?;
        const pps = &d.sets.ppss[d.cur_pps].?;
        // SAO reads the deblocked picture: room for a copy of its samples made first, so running out of memory
        // leaves the picture unfiltered for the next try, never deblocked twice.
        var sao_any = false;
        if (sps.sao) for (d.slices.items) |sl| {
            sao_any = sao_any or sl.sao_luma or sl.sao_chroma;
        };
        var src: ?Picture = if (sao_any) try Picture.init(d.gpa, p.width, p.height, p.bit_depth) else null;
        defer if (src) |*x| x.deinit();
        const info: filter.Info = .{
            .sps = sps,
            .pps = pps,
            .ctbs = d.ctbs,
            .slices = d.slices.items,
            .rs_to_ts = d.rs_to_ts,
            .tile_id = d.tile_id,
            .motion = inter.motionDiffers,
        };
        filter.deblock(&info, p);
        if (src) |*x| {
            @memcpy(x.y, p.y);
            @memcpy(x.cb, p.cb);
            @memcpy(x.cr, p.cr);
            filter.sao(&info, p, x);
        }
        p.reference = .short;
        d.cur = null;
        // C.5.2.3: latency counts, then the picture waits for output when it's to be shown.
        for (d.pictures, 0..) |pp, k| if (pp) |x| {
            if (x.waiting) d.latency[k] +|= 1;
        };
        if (p.pic_output) {
            p.waiting = true;
            for (d.pictures, 0..) |pp, k| if (pp == p) {
                d.latency[k] = 0;
            };
        }
        while (true) {
            var waiting: usize = 0;
            var late = false;
            const lim: u64 = (@as(u64, sps.max_num_reorder) + sps.max_latency_increase) -| 1;
            for (d.pictures, 0..) |pp, k| if (pp) |x| if (x.waiting) {
                waiting += 1;
                if (sps.max_latency_increase != 0 and d.latency[k] >= lim) late = true;
            };
            if (waiting > sps.max_num_reorder or late) {
                if (!try d.bump()) break;
            } else break;
        }
    }
};

/// PicOrderCntVal from the lsb a slice sends and the last TemporalId 0 picture's (8-1, 8-2).
fn pocOf(prev: i32, lsb_u: u32, max_lsb: i32) i32 {
    const prev_lsb = @mod(prev, max_lsb);
    var msb = prev -% prev_lsb;
    const lsb: i32 = @intCast(lsb_u);
    if (lsb < prev_lsb and prev_lsb - lsb >= @divTrunc(max_lsb, 2)) {
        msb +%= max_lsb;
    } else if (lsb > prev_lsb and lsb - prev_lsb > @divTrunc(max_lsb, 2)) msb -%= max_lsb;
    return msb +% lsb;
}

test "#977: order counts wrap forward at half the lsb range back, and back past half forward (8-1)" {
    // max 16: from 14, lsb 6 is 22 (8 back, half the range: forward), lsb 7 stays 7, 13 is 13.
    try std.testing.expectEqual(@as(i32, 22), pocOf(14, 6, 16));
    try std.testing.expectEqual(@as(i32, 7), pocOf(14, 7, 16));
    try std.testing.expectEqual(@as(i32, 13), pocOf(14, 13, 16));
    // From 17 (lsb 1): lsb 9 is 9 (8 ahead stays), 10 is −6.
    try std.testing.expectEqual(@as(i32, 25), pocOf(17, 9, 16));
    try std.testing.expectEqual(@as(i32, 10), pocOf(17, 10, 16));
    try std.testing.expectEqual(@as(i32, -6), pocOf(1, 10, 16));
}

/// The start of the next NAL unit after a start code (0, 0, 1) at or after `at`.
fn nextStart(b: []const u8, at: usize) ?usize {
    var i = at;
    while (i + 3 <= b.len) : (i += 1) {
        if (b[i] == 0 and b[i + 1] == 0 and b[i + 2] == 1) return i + 3;
    }
    return null;
}

/// The YUV MD5 of a frame as ffmpeg's framemd5 hashes it (yuv420p, or yuv420p10le past 8 bits): tests'.
pub fn md5Of(f: *const Frame) [32]u8 {
    var md: std.crypto.hash.Md5 = .init(.{});
    const wide = f.picture.bit_depth > 8;
    for (0..3) |pl| {
        const w = if (pl == 0) f.width else (f.width + 1) / 2;
        const h = if (pl == 0) f.height else (f.height + 1) / 2;
        for (0..h) |y| for (0..w) |x| {
            const v = f.at(pl, x, y);
            if (wide) md.update(&.{ @truncate(v), @truncate(v >> 8) }) else md.update(&.{@intCast(v)});
        };
    }
    var out: [16]u8 = undefined;
    md.final(&out);
    return std.fmt.bytesToHex(out, .lower);
}

test {
    _ = params;
    _ = slice;
    _ = cabac;
    _ = @import("scan.zig");
    _ = @import("intra.zig");
    _ = @import("transform.zig");
    _ = ctu;
    _ = filter;
    _ = inter;
}

fn expectMd5s(comptime name: []const u8) !void {
    const gpa = std.testing.allocator;
    const bytes = @embedFile("../testdata/hevc/" ++ name ++ ".265");
    const sums = @embedFile("../testdata/hevc/" ++ name ++ ".md5");
    var lines = std.mem.tokenizeScalar(u8, sums, '\n');
    var d = try Decoder.init(gpa, 1 << 22);
    defer d.deinit();
    try d.decode(bytes, 0);
    try d.flush();
    var n: usize = 0;
    while (d.next()) |f| : (n += 1) {
        var line = lines.next() orelse return error.TestUnexpectedResult;
        while (line[0] == '#') line = lines.next() orelse return error.TestUnexpectedResult;
        const want = std.mem.trim(u8, line[std.mem.lastIndexOfScalar(u8, line, ',').? + 1 ..], " \r");
        std.testing.expectEqualStrings(want, &md5Of(f)) catch |e| {
            std.debug.print("{s}: frame {d} differs\n", .{ name, n });
            return e;
        };
    }
    while (lines.next()) |l| if (l[0] != '#') {
        std.debug.print("{s}: {d} frames decoded, more expected\n", .{ name, n });
        return error.TestUnexpectedResult;
    };
}

test "#977: intra-only Main (CTUs of 64, every intra mode, SAO, deblocking) decodes to ffmpeg's frames" {
    try expectMd5s("intra");
}

test "#977: a conformance window (70×46 coded as 72×48) decodes to ffmpeg's frames" {
    try expectMd5s("intra_odd");
}

test "#977: scaling lists and transform skip decode to ffmpeg's frames" {
    try expectMd5s("intra_sl");
}

test "#989: P and B pictures (merge, AMVP, temporal candidates, three references, B pyramids) decode to ffmpeg's frames" {
    try expectMd5s("inter");
}

test "#989: weighted prediction, asymmetric partitions and four references decode to ffmpeg's frames" {
    try expectMd5s("inter_m");
}

test "#989: Main 10 decodes to ffmpeg's frames" {
    try expectMd5s("main10");
}

fn testDecoder(gpa: std.mem.Allocator, n: usize, poc: i32, w: u32) !Decoder {
    var d = try Decoder.init(gpa, 1 << 22);
    errdefer d.deinit();
    for (0..n) |i| {
        const p = try gpa.create(Picture);
        p.* = try Picture.init(gpa, w, 16, 8);
        p.used = true;
        p.reference = .short;
        p.poc = poc;
        d.pictures[i] = p;
    }
    return d;
}

test "security review of #977: pictures sharing an order count, and long-term entries past 16, never overrun the lists" {
    const gpa = std.testing.allocator;
    var d = try testDecoder(gpa, max_pictures, -1, 16);
    defer d.deinit();
    var sps: params.Sps = .{ .width = 16, .height = 16 };
    sps.log2_max_poc_lsb = 4;
    var h: slice.Header = .{ .first_in_pic = true, .pps_id = 0 };
    h.rps.neg = 1;
    h.rps.delta[0] = -1;
    h.rps.used[0] = true;
    try d.applyRps(&h, &sps, 0, false);
    try std.testing.expectEqual(@as(usize, 1), d.n_before);
    // 32 long-term entries, each naming one of the pictures.
    for (d.pictures) |p| p.?.reference = .short;
    h.rps.neg = 0;
    h.lt_count = 32;
    for (0..32) |i| {
        h.lt_poc[i] = 15; // −1 mod 16
        h.lt_used[i] = true;
        h.lt_msb_present[i] = false;
        h.lt_msb_cycle[i] = 0;
    }
    try d.applyRps(&h, &sps, 0, false);
    try std.testing.expect(d.n_lt <= d.lt_curr.len);
    // A list whose references total past 16 is refused, not built.
    h.type = .p;
    h.num_ref_idx = .{ 1, 0 };
    d.n_before = 16;
    d.n_after = 16;
    for (0..16) |i| {
        d.st_before[i] = d.pictures[0].?;
        d.st_after[i] = d.pictures[0].?;
    }
    try std.testing.expectError(error.Malformed, d.refLists(&h));
}

test "security review of #977: a reference of another size is never used" {
    const gpa = std.testing.allocator;
    var d = try testDecoder(gpa, 1, -1, 32);
    defer d.deinit();
    const sps: params.Sps = .{ .width = 16, .height = 16 };
    var h: slice.Header = .{ .first_in_pic = true, .pps_id = 0 };
    h.rps.neg = 1;
    h.rps.delta[0] = -1;
    h.rps.used[0] = true;
    try d.applyRps(&h, &sps, 0, false);
    try std.testing.expectEqual(@as(usize, 0), d.n_before);
}

test "security review of #977: a different SPS drops the PPSs built on it; the same one again keeps them" {
    const gpa = std.testing.allocator;
    var d = try Decoder.init(gpa, 1 << 22);
    defer d.deinit();
    const a = @embedFile("../testdata/hevc/intra.265");
    const b = @embedFile("../testdata/hevc/intra_odd.265");
    // Each file's VPS, SPS and PPS come first: its first three NAL units.
    const Heads = struct {
        fn of(bytes: []const u8) []const u8 {
            var at: usize = 0;
            var n: usize = 0;
            while (nextStart(bytes, at)) |st| : (at = st) {
                if ((bytes[st] >> 1) & 63 >= 32 and (bytes[st] >> 1) & 63 <= 34) continue;
                n = st - 3;
                break;
            }
            return bytes[0..n];
        }
    };
    try d.decode(Heads.of(a), 0);
    try std.testing.expect(d.sets.ppss[0] != null);
    try d.decode(Heads.of(a)[0 .. std.mem.indexOf(u8, Heads.of(a)[4..], &.{ 0, 0, 0, 1, 0x44 }).? + 4], 0);
    try std.testing.expect(d.sets.ppss[0] != null);
    const sps_b = Heads.of(b)[0 .. std.mem.indexOf(u8, Heads.of(b)[4..], &.{ 0, 0, 0, 1, 0x44 }).? + 4];
    try d.decode(sps_b, 0);
    try std.testing.expect(d.sets.ppss[0] == null);
}

fn decodeAll(gpa: std.mem.Allocator, bytes: []const u8, max_pixels: u64) !usize {
    var d = try Decoder.init(gpa, max_pixels);
    defer d.deinit();
    d.decode(bytes, 0) catch |e| if (e == error.OutOfMemory) return e;
    d.flush() catch |e| if (e == error.OutOfMemory) return e;
    var n: usize = 0;
    while (d.next()) |f| : (n += 1) _ = md5Of(f);
    return n;
}

test "#977, #989: every prefix and byte flips of intra, inter and weighted streams decode or fail, never past their bytes" {
    const gpa = std.testing.allocator;
    inline for (.{ "intra_odd", "intra_sl", "inter", "inter_m", "main10" }) |name| {
        const bytes = @embedFile("../testdata/hevc/" ++ name ++ ".265");
        var i: usize = 0;
        while (i < bytes.len) : (i += 7) _ = try decodeAll(gpa, bytes[0..i], 1 << 16);
        const copy = try gpa.dupe(u8, bytes);
        defer gpa.free(copy);
        var k: usize = 0;
        while (k < copy.len) : (k += 3) {
            copy[k] ^= @as(u8, 1) << @intCast(k % 8);
            _ = try decodeAll(gpa, copy, 1 << 16);
            copy[k] = bytes[k];
        }
    }
}

test "#977: a frame past max_pixels refused before anything is allocated; out of memory anywhere frees all" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 0), try decodeAll(gpa, @embedFile("../testdata/hevc/inter.265"), 32 * 32));
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator) !void {
            _ = try decodeAll(a, @embedFile("../testdata/hevc/inter.265"), 1 << 16);
        }
    }.run, .{});
}

test "#977: an hvcC's sets and lengths; a broken one refused" {
    const gpa = std.testing.allocator;
    var d = try Decoder.init(gpa, 1 << 16);
    defer d.deinit();
    var head: [23]u8 = @splat(0);
    head[0] = 1;
    head[21] = 3;
    try std.testing.expectError(error.Malformed, d.configure(head[0..22]));
    head[0] = 2;
    try std.testing.expectError(error.Malformed, d.configure(&head));
    head[0] = 1;
    head[21] = 2; // a length size of 3
    try std.testing.expectError(error.Malformed, d.configure(&head));
    head[21] = 3;
    try d.configure(&head);
    try std.testing.expectEqual(@as(u3, 4), d.length_size);
    // An array whose set runs past the box.
    var one = head ++ [_]u8{ 0x20, 0, 1, 0, 9, 0x40 };
    one[22] = 1;
    try std.testing.expectError(error.Malformed, d.configure(&one));
    // A length past the packet.
    try std.testing.expectError(error.Malformed, d.decode(&.{ 0, 0, 0, 9, 0x26 }, 0));
}

test "security review of #977: tables made halfway when memory runs out are never taken for whole" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
    var d = try Decoder.init(failing.allocator(), 1 << 22);
    defer d.deinit();
    try std.testing.expectError(error.OutOfMemory, d.fitTables(12));
    failing.fail_index = std.math.maxInt(usize);
    try d.fitTables(12);
    for ([_]usize{ d.ctbs.len, d.rs_to_ts.len, d.ts_to_rs.len, d.tile_id.len }) |n| try std.testing.expectEqual(@as(usize, 12), n);
}

test "security review of #977: a latency limit near the type's end never overflows" {
    var d = try testDecoder(std.testing.allocator, 2, 0, 16);
    defer d.deinit();
    for (d.pictures[0..2]) |p| p.?.waiting = true;
    const sps: params.Sps = .{ .width = 16, .height = 16, .max_num_reorder = 255, .max_latency_increase = std.math.maxInt(u32), .max_dec_pic_buffering = 16 };
    try d.bumpBefore(&sps);
}

test "review of #1110: a decoder fits a thread's stack: its parameter sets on the heap" {
    try std.testing.expect(@sizeOf(Decoder) < 64 << 10);
}

test "review of #1110: a picture some CTB of which no slice reached is dropped, not filtered and shown" {
    const gpa = std.testing.allocator;
    var d = try Decoder.init(gpa, 1 << 22);
    defer d.deinit();
    const p = try gpa.create(Picture);
    p.* = try Picture.init(gpa, 16, 16, 8);
    p.used = true;
    d.pictures[0] = p;
    d.cur = p;
    try d.slices.append(gpa, .{ .deblocking_disabled = false, .beta_offset = 0, .tc_offset = 0, .across_slices = true, .cb_qp_offset = 0, .cr_qp_offset = 0, .addr = 0, .sao_luma = false, .sao_chroma = false });
    try d.fitTables(2);
    for (d.ctbs) |*c| c.* = .{};
    d.ctbs[0].decoded = true;
    try d.finish();
    try std.testing.expectEqual(@as(?*Picture, null), d.cur);
    try std.testing.expect(!p.used and !p.waiting);
}
