// SPDX-License-Identifier: MIT

//! `zui.media.h264` (#988): an H.264 (AVC) decoder (Rec. ITU-T H.264):
//! progressive 8-bit 4:2:0 video of the Constrained Baseline, Main and
//! High profiles. NAL units (Annex B start codes or an avcC's
//! length-prefixed ones, §7.3.1), parameter sets (params.zig), slice
//! headers (slice.zig), the slice data and macroblocks by CAVLC or CABAC
//! (mb.zig, cavlc.zig, cabac.zig), intra and inter prediction (pred.zig,
//! mc.zig), the transforms (transform.zig), the deblocking filter
//! (deblock.zig); here the pictures' order counts (§8.2.1), the reference
//! lists and their modifications (§8.2.4), reference marking (§8.2.5)
//! and the decoded picture buffer's output order (Annex C.4.5.3's
//! bumping).
//!
//! Untrusted input: every NAL unit's size within its packet, the
//! parameter sets' ranges, frames past `max_pixels` refused before
//! anything is allocated; a slice that doesn't decode drops its picture
//! (the pictures after it that reference it fail until an IDR picture).
// ponytail: frames only (no fields or MBAFF), no slice groups, no SP/SI,
// 8-bit 4:2:0 only; gaps in frame_num not filled with inferred frames;
// redundant pictures refused; one thread.

const std = @import("std");
const bits = @import("bits.zig");
pub const params = @import("params.zig");
pub const slice = @import("slice.zig");
pub const pic = @import("pic.zig");
const mb = @import("mb.zig");
const deblock = @import("deblock.zig");
const transform = @import("transform.zig");
const av1 = @import("../av1/av1.zig");

pub const Error = bits.Error;
pub const Picture = pic.Picture;

pub const max_pictures = 18;

/// A frame given out: the decoded picture and its cropping (in luma samples).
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

    /// The view `av1.toPixelsInto` reads.
    const View = struct {
        f: *const Frame,
        width: [3]usize,
        height: [3]usize,
        num_planes: usize = 3,
        bit_depth: u5 = 8,
        sub_x: u1 = 1,
        sub_y: u1 = 1,
        pub fn at(v: *const View, plane: usize, x: usize, y: usize) u16 {
            return v.f.at(plane, x, y);
        }
    };

    /// The frame as opaque 8-bit ARGB pixels in a `w` × `h` image (cut or black around it), by its VUI's matrix
    /// and range (unspecified: BT.601), chroma brought up bilinearly as AV1's.
    pub fn toRgbInto(f: *const Frame, out: []u32, w: usize, h: usize) void {
        const v: View = .{ .f = f, .width = .{ f.width, (f.width + 1) / 2, (f.width + 1) / 2 }, .height = .{ f.height, (f.height + 1) / 2, (f.height + 1) / 2 } };
        av1.toPixelsInto(&v, .{ .matrix = if (f.matrix == 2) 6 else f.matrix, .full_range = f.full_range }, out, w, h);
    }
};

pub const Decoder = struct {
    gpa: std.mem.Allocator,
    max_pixels: u64,
    /// avcC's NAL unit length size (1, 2 or 4); 0: Annex B start codes.
    length_size: u3 = 0,
    spss: [32]?params.Sps = @splat(null),
    ppss: [256]?params.Pps = @splat(null),
    pictures: [max_pictures]?*Picture = @splat(null),
    rbsp: std.ArrayList(u8) = .empty,
    mbs: []pic.Mb = &.{},
    slices: std.ArrayList(deblock.SliceParams) = .empty,
    /// The picture being decoded, its sets and first slice's header.
    cur: ?*Picture = null,
    cur_sps: u8 = 0,
    cur_pps: u8 = 0,
    first: slice.Header = undefined,
    failed: bool = false,
    scales: *transform.Scales,
    scales_for: ?u8 = null,
    implicit: *[32][32][2]i16,
    // Picture order count state (§8.2.1).
    prev_poc_msb: i32 = 0,
    prev_poc_lsb: i32 = 0,
    prev_frame_num: u32 = 0,
    prev_frame_num_offset: i64 = 0,
    max_long_term_idx: ?u32 = null,
    next_id: i32 = 1,
    /// Frames ready to give out, oldest first, and the one given last (held until the next call).
    ready: std.ArrayList(*Picture) = .empty,
    held: ?*Picture = null,
    pts: i64 = 0,
    shown: Frame = undefined,
    /// Test-only: the loop filter skipped.
    no_deblock: bool = false,

    pub fn init(gpa: std.mem.Allocator, max_pixels: u64) Error!Decoder {
        const sc = try gpa.create(transform.Scales);
        errdefer gpa.destroy(sc);
        const im = try gpa.create([32][32][2]i16);
        return .{ .gpa = gpa, .max_pixels = max_pixels, .scales = sc, .implicit = im };
    }

    pub fn deinit(d: *Decoder) void {
        for (&d.pictures) |*p| if (p.*) |x| {
            x.deinit();
            d.gpa.destroy(x);
            p.* = null;
        };
        d.rbsp.deinit(d.gpa);
        d.gpa.free(d.mbs);
        d.slices.deinit(d.gpa);
        d.ready.deinit(d.gpa);
        d.gpa.destroy(d.scales);
        d.gpa.destroy(d.implicit);
    }

    /// Forgets every picture (a seek): the next must be an IDR picture.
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
        d.max_long_term_idx = null;
    }

    /// An avcC (ISO/IEC 14496-15 §5.3.3.1): its length size, then its parameter sets.
    pub fn configure(d: *Decoder, avcc: []const u8) Error!void {
        if (avcc.len < 7 or avcc[0] != 1) return error.Malformed;
        d.length_size = @intCast((avcc[4] & 3) + 1);
        if (d.length_size == 3) return error.Malformed;
        var at: usize = 5;
        for (0..2) |kind| {
            if (at >= avcc.len) return error.Malformed;
            const n: usize = if (kind == 0) avcc[at] & 31 else avcc[at];
            at += 1;
            for (0..n) |_| {
                if (at + 2 > avcc.len) return error.Malformed;
                const len = std.mem.readInt(u16, avcc[at..][0..2], .big);
                at += 2;
                if (at + len > avcc.len or len == 0) return error.Malformed;
                try d.nal(avcc[at..][0..len]);
                at += len;
            }
        }
    }

    /// A packet's NAL units decoded (an access unit's, or any run of them: a picture ends when the next
    /// begins, or at `endPicture`). `pts` goes with the pictures it starts.
    pub fn decode(d: *Decoder, bytes: []const u8, pts: i64) Error!void {
        d.pts = pts;
        var first_err: ?Error = null;
        if (d.length_size == 0) {
            var start = nextStart(bytes, 0);
            while (start) |st| {
                const nx = nextStart(bytes, st);
                var e = if (nx) |n| n - 3 else bytes.len;
                // The next start code's leading zeros (and trailing_zero_8bits) aren't this unit's.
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

    /// The picture being decoded finished (an access unit's end).
    pub fn endPicture(d: *Decoder) Error!void {
        try d.finish();
    }

    /// Every picture waiting given out (the stream's end).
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

    /// Whether a picture at or before `pts` waits to be given out (in the buffer or ready).
    pub fn holds(d: *const Decoder, pts: i64) bool {
        for (d.pictures) |pp| if (pp) |x| {
            if ((x.waiting or x.output) and x.pts <= pts) return true;
        };
        return false;
    }

    fn nal(d: *Decoder, unit: []const u8) Error!void {
        if (unit.len < 1 or unit[0] & 0x80 != 0) return error.Malformed;
        const ref_idc: u2 = @intCast((unit[0] >> 5) & 3);
        const ty: u5 = @intCast(unit[0] & 31);
        try d.rbsp.resize(d.gpa, unit.len);
        var rb = bits.unescape(unit[1..], d.rbsp.items);
        // Review of #1109: trailing zeros (a length-prefixed unit's cabac_zero_words or padding) cut, as
        // the Annex B path does: the stop bit is in the last nonzero byte, and CAVLC's more_rbsp_data,
        // asked after every macroblock, never walks a zero tail.
        while (rb.len > 0 and rb[rb.len - 1] == 0) rb = rb[0 .. rb.len - 1];
        switch (ty) {
            7 => {
                const s = try params.parseSps(rb, d.max_pixels / 256);
                if (d.cur != null and s.id == d.cur_sps) try d.finish();
                d.spss[s.id] = s;
            },
            8 => {
                const p = try params.parsePps(rb, &d.spss);
                if (d.cur != null and p.id == d.cur_pps) try d.finish();
                d.ppss[p.id] = p;
                if (d.scales_for == p.id) d.scales_for = null;
            },
            1, 5 => try d.sliceNal(rb, ty, ref_idc),
            2, 3, 4 => return error.Unsupported, // data partitioning (Extended)
            9, 10, 11 => try d.finish(), // access unit delimiter, end of sequence or stream
            else => {}, // SEI, filler, extensions
        }
    }

    fn sliceNal(d: *Decoder, rb: []const u8, ty: u5, ref_idc: u2) Error!void {
        const pps_id = try slice.ppsId(rb);
        if (d.ppss[pps_id] == null) return error.Malformed;
        const pps = &d.ppss[pps_id].?;
        if (d.spss[pps.sps_id] == null) return error.Malformed;
        const sps = &d.spss[pps.sps_id].?;
        const h = try slice.parse(rb, ty, ref_idc, sps, pps);
        if (h.first_mb == 0) try d.finish();
        if (d.cur == null) {
            if (h.first_mb != 0) return error.Malformed; // a picture's slices before its first lost
            try d.begin(&h, pps.sps_id, pps_id);
        } else if (pps.sps_id != d.cur_sps or h.frame_num != d.first.frame_num or h.idr != d.first.idr) return error.Malformed;
        if (d.failed) return;
        d.decodeSlice(rb, &h, sps, pps) catch |e| {
            if (e == error.OutOfMemory) return e;
            d.failed = true;
            return e;
        };
    }

    fn freePicture(d: *Decoder) Error!*Picture {
        const sps = &d.spss[d.cur_sps].?;
        for (&d.pictures) |*slot| if (slot.*) |p| {
            if (!p.used and p.width == sps.width() and p.height == sps.height()) return p;
        };
        // None free of this size: one that's of another size goes, else a new slot.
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
            p.* = try Picture.init(d.gpa, sps.width_mbs, sps.height_mbs);
            slot.* = p;
            return p;
        };
        return error.TooLarge; // every slot referenced or waiting: a stream past its DPB
    }

    fn begin(d: *Decoder, h: *const slice.Header, sps_id: u8, pps_id: u8) Error!void {
        const sps = &d.spss[sps_id].?;
        if (h.idr) {
            // A new size: the old pictures can't be referenced or reused.
            for (d.pictures) |p| if (p) |x| {
                x.reference = .none;
            };
        }
        d.cur_sps = sps_id;
        d.cur_pps = pps_id;
        // Security review of #988: references of another size (a new SPS without an IDR picture) are never
        // used: their motion and macroblock state are another grid's.
        for (d.pictures) |pp| if (pp) |x| if (x.width != sps.width() or x.height != sps.height()) d.unref(x);
        const p = try d.freePicture();
        const n = sps.width_mbs * sps.height_mbs;
        if (d.mbs.len != n) {
            d.gpa.free(d.mbs);
            d.mbs = &.{};
            d.mbs = try d.gpa.alloc(pic.Mb, n);
        }
        for (d.mbs) |*m| m.* = .{};
        d.slices.clearRetainingCapacity();
        p.used = true;
        p.waiting = false;
        p.reference = .none;
        p.id = d.next_id;
        d.next_id +%= 1;
        p.frame_num = h.frame_num;
        p.pts = d.pts;
        p.crop = .{ sps.crop_left, sps.crop_right, sps.crop_top, sps.crop_bottom };
        p.full_range = sps.full_range;
        p.matrix = sps.matrix;
        d.cur = p;
        d.first = h.*;
        d.failed = false;
        try d.computePoc(sps, h);
        // The first macroblocks' grey for those no slice reaches (a stream cut short).
        @memset(p.y, 128);
        @memset(p.cb, 128);
        @memset(p.cr, 128);
    }

    fn computePoc(d: *Decoder, sps: *const params.Sps, h: *const slice.Header) Error!void {
        const p = d.cur.?;
        const max_frame_num: i64 = @as(i64, 1) << sps.log2_max_frame_num;
        if (h.idr) {
            d.prev_poc_msb = 0;
            d.prev_poc_lsb = 0;
            d.prev_frame_num_offset = 0;
        }
        switch (sps.poc_type) {
            0 => {
                const max_lsb: i32 = @as(i32, 1) << sps.log2_max_poc_lsb;
                const lsb: i32 = @intCast(h.poc_lsb);
                var msb = d.prev_poc_msb;
                if (lsb < d.prev_poc_lsb and d.prev_poc_lsb - lsb >= @divTrunc(max_lsb, 2)) {
                    msb +%= max_lsb;
                } else if (lsb > d.prev_poc_lsb and lsb - d.prev_poc_lsb > @divTrunc(max_lsb, 2)) msb -%= max_lsb;
                const top = msb +% lsb;
                const bottom = top +% h.delta_poc_bottom;
                p.poc = @min(top, bottom);
                if (h.nal_ref_idc != 0) {
                    d.prev_poc_msb = msb;
                    d.prev_poc_lsb = lsb;
                }
            },
            else => {
                var offset: i64 = 0;
                // Review of #1109: wrapping arithmetic throughout, as the order counts are 32 bits taken:
                // a crafted stream's offsets and cycles never panic.
                if (!h.idr) offset = d.prev_frame_num_offset +% (if (d.prev_frame_num > h.frame_num) max_frame_num else 0);
                if (sps.poc_type == 2) {
                    const t: i64 = if (h.idr) 0 else if (h.nal_ref_idc == 0) 2 *% (offset +% h.frame_num) -% 1 else 2 *% (offset +% h.frame_num);
                    p.poc = @truncate(t);
                } else {
                    const n: i64 = sps.num_ref_frames_in_poc_cycle;
                    var abs: i64 = if (n != 0) offset +% h.frame_num else 0;
                    if (h.nal_ref_idc == 0 and abs > 0) abs -= 1;
                    var expected: i64 = 0;
                    if (abs > 0) {
                        var delta: i64 = 0;
                        for (sps.offsets_for_ref_frame[0..@intCast(n)]) |o| delta +%= o;
                        const cycle = @divTrunc(abs - 1, n);
                        const in_cycle: usize = @intCast(@mod(abs - 1, n));
                        expected = cycle *% delta;
                        for (sps.offsets_for_ref_frame[0 .. in_cycle + 1]) |o| expected +%= o;
                    }
                    if (h.nal_ref_idc == 0) expected +%= sps.offset_for_non_ref_pic;
                    const top = expected +% h.delta_poc[0];
                    const bottom = top +% sps.offset_for_top_to_bottom_field +% h.delta_poc[1];
                    p.poc = @truncate(@min(top, bottom));
                }
                d.prev_frame_num_offset = offset;
            },
        }
        d.prev_frame_num = h.frame_num;
    }

    /// The reference list `list` of a slice (§8.2.4.2, frames), then modified (§8.2.4.3).
    fn refList(d: *Decoder, sps: *const params.Sps, h: *const slice.Header, list: usize, out: *[33]mb.Ref) Error!usize {
        const cur = d.cur.?;
        const max_fn: i64 = @as(i64, 1) << sps.log2_max_frame_num;
        var short: [max_pictures]*Picture = undefined;
        var ns: usize = 0;
        var long: [max_pictures]*Picture = undefined;
        var nl: usize = 0;
        for (d.pictures) |pp| if (pp) |p| {
            if (p == cur) continue;
            switch (p.reference) {
                .short => {
                    p.frame_num_wrap = if (p.frame_num > h.frame_num) @intCast(@as(i64, p.frame_num) - max_fn) else @intCast(p.frame_num);
                    short[ns] = p;
                    ns += 1;
                },
                .long => {
                    long[nl] = p;
                    nl += 1;
                },
                .none => {},
            }
        };
        const S = struct {
            fn byNumDesc(_: void, a: *Picture, b: *Picture) bool {
                return a.frame_num_wrap > b.frame_num_wrap;
            }
            fn byPocDesc(_: void, a: *Picture, b: *Picture) bool {
                return a.poc > b.poc;
            }
            fn byPocAsc(_: void, a: *Picture, b: *Picture) bool {
                return a.poc < b.poc;
            }
            fn byLong(_: void, a: *Picture, b: *Picture) bool {
                return a.long_term_idx < b.long_term_idx;
            }
        };
        std.mem.sort(*Picture, long[0..nl], {}, S.byLong);
        var initial: [max_pictures * 2]*Picture = undefined;
        var n: usize = 0;
        if (h.type == .p) {
            std.mem.sort(*Picture, short[0..ns], {}, S.byNumDesc);
            for (short[0..ns]) |p| {
                initial[n] = p;
                n += 1;
            }
            for (long[0..nl]) |p| {
                initial[n] = p;
                n += 1;
            }
        } else {
            var before: [max_pictures]*Picture = undefined;
            var nb: usize = 0;
            var after: [max_pictures]*Picture = undefined;
            var na: usize = 0;
            for (short[0..ns]) |p| {
                if (p.poc < cur.poc) {
                    before[nb] = p;
                    nb += 1;
                } else {
                    after[na] = p;
                    na += 1;
                }
            }
            std.mem.sort(*Picture, before[0..nb], {}, S.byPocDesc);
            std.mem.sort(*Picture, after[0..na], {}, S.byPocAsc);
            const firsts = if (list == 0) before[0..nb] else after[0..na];
            const seconds = if (list == 0) after[0..na] else before[0..nb];
            for (firsts) |p| {
                initial[n] = p;
                n += 1;
            }
            for (seconds) |p| {
                initial[n] = p;
                n += 1;
            }
            for (long[0..nl]) |p| {
                initial[n] = p;
                n += 1;
            }
            // List 1 the same as list 0 (it holds pictures on one side only) and longer than one entry: its first
            // two swapped (§8.2.4.2.3).
            if (list == 1 and n > 1 and (nb == 0 or na == 0)) std.mem.swap(*Picture, &initial[0], &initial[1]);
        }
        const count: usize = h.num_ref_idx[list];
        var lst: [33]?*Picture = @splat(null);
        for (0..@min(n, count)) |i| lst[i] = initial[i];
        // Modification (§8.2.4.3).
        const max_pic: i64 = max_fn;
        var pred: i64 = h.frame_num;
        var idx: usize = 0;
        for (h.mods[list][0..h.mod_count[list]]) |m| {
            if (idx >= count) return error.Malformed;
            var target: ?*Picture = null;
            if (m.idc < 2) {
                const diff: i64 = @as(i64, m.value) + 1;
                if (diff > max_pic) return error.Malformed;
                var no_wrap = if (m.idc == 0) pred - diff else pred + diff;
                if (no_wrap < 0) no_wrap += max_pic;
                if (no_wrap >= max_pic) no_wrap -= max_pic;
                pred = no_wrap;
                const num = if (no_wrap > h.frame_num) no_wrap - max_pic else no_wrap;
                for (short[0..ns]) |p| if (p.frame_num_wrap == num) {
                    target = p;
                };
            } else {
                for (long[0..nl]) |p| if (p.long_term_idx == m.value) {
                    target = p;
                };
            }
            const t = target orelse return error.Malformed;
            var c = count;
            while (c > idx) : (c -= 1) lst[c] = lst[c - 1];
            lst[idx] = t;
            idx += 1;
            var k = idx;
            for (idx..count + 1) |ci| {
                if (lst[ci] != t) {
                    lst[k] = lst[ci];
                    k += 1;
                }
            }
        }
        for (0..count) |i| {
            const p = lst[i] orelse return error.Malformed;
            out[i] = .{ .pic = p, .poc = p.poc, .long = p.reference == .long };
        }
        return count;
    }

    fn decodeSlice(d: *Decoder, rb: []const u8, h: *const slice.Header, sps: *const params.Sps, pps: *const params.Pps) Error!void {
        if (d.scales_for != h.pps_id) {
            d.scales.* = transform.Scales.init(&pps.scaling);
            d.scales_for = h.pps_id;
        }
        var l0: [33]mb.Ref = undefined;
        var l1: [33]mb.Ref = undefined;
        var n0: usize = 0;
        var n1: usize = 0;
        if (h.type != .i) n0 = try d.refList(sps, h, 0, &l0);
        if (h.type == .b) n1 = try d.refList(sps, h, 1, &l1);
        if (h.type == .b and pps.weighted_bipred_idc == 2) {
            for (0..n0) |i| for (0..n1) |j| {
                d.implicit[i][j] = implicitWeights(d.cur.?.poc, l0[i], l1[j]);
            };
        }
        const num: u32 = @intCast(d.slices.items.len);
        try d.slices.append(d.gpa, .{ .disable = h.disable_deblocking, .alpha = h.alpha_offset, .beta = h.beta_offset });
        var c: mb.Ctx = .{
            .sps = sps,
            .pps = pps,
            .h = h,
            .cur = d.cur.?,
            .mbs = d.mbs,
            .wm = sps.width_mbs,
            .hm = sps.height_mbs,
            .slice_num = num,
            .scales = d.scales,
            .refs = .{ l0[0..n0], l1[0..n1] },
            .rbsp = rb,
            .implicit = d.implicit,
        };
        try mb.decodeSlice(&c);
    }

    fn dropCurrent(d: *Decoder) void {
        if (d.cur) |p| {
            p.used = false;
            d.cur = null;
        }
    }

    /// The current picture's end (§8.2.5 and C.4): deblocked, its motion kept, marked, put in the buffer.
    fn finish(d: *Decoder) Error!void {
        const p = d.cur orelse return;
        if (d.failed) {
            d.dropCurrent();
            return;
        }
        if (!d.no_deblock) deblock.frame(p, d.mbs, d.slices.items);
        for (d.mbs, p.col) |*m, *col| col.* = .{ .mv = m.mv, .ref = m.ref, .ref_id = m.ref_pic, .intra = m.intra() };
        const h = &d.first;
        const sps = &d.spss[d.cur_sps].?;
        var mmco5 = false;
        if (h.idr) {
            // No output of prior pictures: those waiting go now (C.4.4), unless told not to.
            if (!h.no_output_of_prior_pics) {
                while (try d.bump()) {}
            } else for (d.pictures) |pp| if (pp) |x| {
                x.waiting = false;
                if (x != p and x != d.held and !x.output) x.used = false;
            };
        }
        if (h.nal_ref_idc != 0) mmco5 = try d.mark(sps, h, p);
        if (mmco5) {
            // §8.2.1: after an MMCO 5 the picture's order count starts over.
            const t = p.poc;
            p.poc = 0;
            d.prev_poc_msb = 0;
            d.prev_poc_lsb = 0;
            d.prev_frame_num = 0;
            d.prev_frame_num_offset = 0;
            _ = t;
            while (try d.bump()) {}
        }
        p.waiting = true;
        d.cur = null;
        // Bumping (C.4.5.3): while the buffer is full, or more wait than may be reordered.
        const reorder: usize = sps.max_num_reorder_frames orelse sps.dpbFrames();
        while (true) {
            var waiting: usize = 0;
            var stored: usize = 0;
            for (d.pictures) |pp| if (pp) |x| {
                if (x.waiting) waiting += 1;
                if (x.waiting or x.reference != .none) stored += 1;
            };
            if (waiting == 0) break;
            if (waiting > reorder or stored > sps.dpbFrames()) {
                if (!try d.bump()) break;
            } else break;
        }
    }

    /// The waiting picture of the least order count given out; false when none waits.
    fn bump(d: *Decoder) Error!bool {
        var best: ?*Picture = null;
        for (d.pictures) |pp| if (pp) |x| {
            if (x.waiting and (best == null or x.poc < best.?.poc)) best = x;
        };
        const b = best orelse return false;
        try d.ready.append(d.gpa, b);
        b.waiting = false;
        b.output = true;
        return true;
    }

    /// Reference marking (§8.2.5); true for an MMCO 5.
    fn mark(d: *Decoder, sps: *const params.Sps, h: *const slice.Header, p: *Picture) Error!bool {
        const max_fn: i64 = @as(i64, 1) << sps.log2_max_frame_num;
        if (h.idr) {
            for (d.pictures) |pp| if (pp) |x| if (x != p) {
                x.reference = .none;
                if (!x.waiting and !x.output and x != d.held) x.used = false;
            };
            if (h.long_term_reference) {
                p.reference = .long;
                p.long_term_idx = 0;
                d.max_long_term_idx = 0;
            } else {
                p.reference = .short;
                d.max_long_term_idx = null;
            }
            return false;
        }
        var mmco5 = false;
        var long_cur = false;
        if (h.adaptive_marking) {
            for (h.mmcos[0..h.mmco_count]) |m| {
                switch (m.op) {
                    1, 3 => {
                        const num = @as(i64, h.frame_num) - (@as(i64, m.a) + 1);
                        for (d.pictures) |pp| if (pp) |x| if (x != p and x.reference == .short) {
                            const wrap: i64 = if (x.frame_num > h.frame_num) @as(i64, x.frame_num) - max_fn else x.frame_num;
                            if (wrap == num) {
                                if (m.op == 1) {
                                    d.unref(x);
                                } else {
                                    for (d.pictures) |qq| if (qq) |y| if (y.reference == .long and y.long_term_idx == m.b) d.unref(y);
                                    x.reference = .long;
                                    x.long_term_idx = m.b;
                                }
                            }
                        };
                    },
                    2 => for (d.pictures) |pp| if (pp) |x| if (x.reference == .long and x.long_term_idx == m.a) d.unref(x),
                    4 => {
                        d.max_long_term_idx = if (m.a == 0) null else m.a - 1;
                        for (d.pictures) |pp| if (pp) |x| if (x.reference == .long and (d.max_long_term_idx == null or x.long_term_idx > d.max_long_term_idx.?)) d.unref(x);
                    },
                    5 => {
                        for (d.pictures) |pp| if (pp) |x| if (x != p) d.unref(x);
                        d.max_long_term_idx = null;
                        mmco5 = true;
                    },
                    6 => {
                        for (d.pictures) |pp| if (pp) |x| if (x != p and x.reference == .long and x.long_term_idx == m.b) d.unref(x);
                        p.reference = .long;
                        p.long_term_idx = m.b;
                        long_cur = true;
                    },
                    else => return error.Malformed,
                }
            }
        } else {
            // The sliding window (§8.2.5.3).
            var ns: usize = 0;
            var nl: usize = 0;
            var oldest: ?*Picture = null;
            for (d.pictures) |pp| if (pp) |x| if (x != p) {
                if (x.reference == .short) {
                    ns += 1;
                    const wrap: i64 = if (x.frame_num > h.frame_num) @as(i64, x.frame_num) - max_fn else x.frame_num;
                    x.frame_num_wrap = @intCast(wrap);
                    if (oldest == null or x.frame_num_wrap < oldest.?.frame_num_wrap) oldest = x;
                }
                if (x.reference == .long) nl += 1;
            };
            if (ns + nl >= @max(sps.max_num_ref_frames, 1) and ns > 0) d.unref(oldest.?);
        }
        if (!long_cur) p.reference = .short;
        if (mmco5) p.frame_num = 0;
        return mmco5;
    }

    fn unref(d: *Decoder, x: *Picture) void {
        x.reference = .none;
        if (!x.waiting and !x.output and x != d.held and x != d.cur) x.used = false;
    }
};

fn implicitWeights(cur_poc: i32, r0: mb.Ref, r1: mb.Ref) [2]i16 {
    const tb = mb.pocDiff(cur_poc, r0.poc);
    const td = mb.pocDiff(r1.poc, r0.poc);
    if (td == 0 or r0.long or r1.long) return .{ 32, 32 };
    const tx = @divTrunc(16384 + @as(i32, @intCast(@abs(@divTrunc(td, 2)))), td);
    const dsf = std.math.clamp((tb * tx + 32) >> 6, -1024, 1023);
    if ((dsf >> 2) < -64 or (dsf >> 2) > 128) return .{ 32, 32 };
    return .{ @intCast(64 - (dsf >> 2)), @intCast(dsf >> 2) };
}

/// The start of the next NAL unit after a start code (0, 0, 1) at or after `at`.
fn nextStart(b: []const u8, at: usize) ?usize {
    var i = at;
    while (i + 3 <= b.len) : (i += 1) {
        if (b[i] == 0 and b[i + 1] == 0 and b[i + 2] == 1) return i + 3;
    }
    return null;
}

test {
    _ = bits;
    _ = params;
    _ = slice;
    _ = @import("cabac.zig");
    _ = @import("cavlc.zig");
    _ = @import("pred.zig");
    _ = transform;
    _ = @import("mc.zig");
    _ = deblock;
    _ = mb;
}

/// The YUV MD5 of a frame as ffmpeg's framemd5 hashes it (yuv420p, cropped): tests'.
pub fn md5Of(f: *const Frame) [32]u8 {
    var md: std.crypto.hash.Md5 = .init(.{});
    for (0..3) |pl| {
        const w = if (pl == 0) f.width else (f.width + 1) / 2;
        const h = if (pl == 0) f.height else (f.height + 1) / 2;
        for (0..h) |y| for (0..w) |x| md.update(&.{@intCast(f.at(pl, x, y))});
    }
    var out: [16]u8 = undefined;
    md.final(&out);
    return std.fmt.bytesToHex(out, .lower);
}

fn expectMd5s(comptime name: []const u8) !void {
    const gpa = std.testing.allocator;
    const bytes = @embedFile("../testdata/h264/" ++ name ++ ".264");
    const sums = @embedFile("../testdata/h264/" ++ name ++ ".md5");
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

test "#988: Constrained Baseline (CAVLC, I and P) decodes to ffmpeg's frames" {
    try expectMd5s("baseline");
}

test "#988: Main (CABAC, B frames, spatial direct, several references) decodes to ffmpeg's frames" {
    try expectMd5s("main");
}

test "#988: High (8×8 transforms, weighted P, B-pyramid, temporal direct) decodes to ffmpeg's frames" {
    try expectMd5s("high");
}

test "#988: High with CAVLC, JVT's scaling matrices and weighted B decodes to ffmpeg's frames" {
    try expectMd5s("cqm");
}

test "#988: a cropped size in three slices decodes to ffmpeg's frames" {
    try expectMd5s("crop");
}

test "#988: intra-only High decodes to ffmpeg's frames" {
    try expectMd5s("intra");
}

fn decodeAll(gpa: std.mem.Allocator, bytes: []const u8, max_pixels: u64) !usize {
    var d = try Decoder.init(gpa, max_pixels);
    defer d.deinit();
    d.decode(bytes, 0) catch |e| if (e == error.OutOfMemory) return e;
    d.flush() catch |e| if (e == error.OutOfMemory) return e;
    var n: usize = 0;
    while (d.next()) |f| : (n += 1) {
        // Every frame given out reads within its picture.
        _ = md5Of(f);
    }
    return n;
}

test "#988: every prefix and byte flips of CAVLC, CABAC and B-frame streams decode or fail, never past their bytes" {
    const gpa = std.testing.allocator;
    inline for (.{ "baseline", "main", "high", "crop" }) |name| {
        const bytes = @embedFile("../testdata/h264/" ++ name ++ ".264");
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

test "#988: a frame past max_pixels refused before anything is allocated; out of memory anywhere frees all" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 0), try decodeAll(gpa, @embedFile("../testdata/h264/main.264"), 64 * 32));
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator) !void {
            _ = try decodeAll(a, @embedFile("../testdata/h264/main.264"), 1 << 16);
        }
    }.run, .{});
}

test "#988: an avcC's sets and lengths; a broken one refused" {
    const gpa = std.testing.allocator;
    var d = try Decoder.init(gpa, 1 << 16);
    defer d.deinit();
    try std.testing.expectError(error.Malformed, d.configure(&.{ 1, 0x42, 0, 0x1e, 0xfe }));
    try std.testing.expectError(error.Malformed, d.configure(&.{ 1, 0x42, 0, 0x1e, 0xff, 0xe1, 0, 9, 0x67 }));
    try std.testing.expectError(error.Malformed, d.configure(&.{ 2, 0x42, 0, 0x1e, 0xff, 0xe0, 0 }));
    try d.configure(&.{ 1, 0x42, 0, 0x1e, 0xff, 0xe0, 0 });
    try std.testing.expectEqual(@as(u3, 4), d.length_size);
    // A length past the packet.
    try std.testing.expectError(error.Malformed, d.decode(&.{ 0, 0, 0, 9, 0x65 }, 0));
}

test "#988: reference lists: P by frame number, B by order count, list 1 the same as list 0 swapped, a modification first" {
    const gpa = std.testing.allocator;
    var d = try Decoder.init(gpa, 1 << 16);
    defer d.deinit();
    d.spss[0] = .{ .width_mbs = 1, .height_mbs = 1, .log2_max_frame_num = 4 };
    const sps = &d.spss[0].?;
    // Three short-term references, numbered 1, 2, 3, at order counts 2, 4, 6.
    for (0..4) |i| {
        const p = try gpa.create(Picture);
        p.* = try Picture.init(gpa, 1, 1);
        d.pictures[i] = p;
        p.poc = @intCast(2 * i + 2);
        p.frame_num = @intCast(i + 1);
        p.reference = if (i < 3) .short else .none;
        p.used = true;
    }
    d.cur = d.pictures[3];
    d.cur.?.poc = 8;
    var out: [33]mb.Ref = undefined;
    var h: slice.Header = .{ .first_mb = 0, .type = .p, .pps_id = 0, .frame_num = 4, .idr = false, .nal_ref_idc = 1, .num_ref_idx = .{ 3, 3 } };
    _ = try d.refList(sps, &h, 0, &out);
    for ([_]i32{ 6, 4, 2 }, out[0..3]) |want, r| try std.testing.expectEqual(want, r.poc);
    // B after them all: list 0 by order count down, list 1 the same, so its first two swapped.
    h.type = .b;
    _ = try d.refList(sps, &h, 0, &out);
    for ([_]i32{ 6, 4, 2 }, out[0..3]) |want, r| try std.testing.expectEqual(want, r.poc);
    _ = try d.refList(sps, &h, 1, &out);
    for ([_]i32{ 4, 6, 2 }, out[0..3]) |want, r| try std.testing.expectEqual(want, r.poc);
    // B between them: no swap.
    d.cur.?.poc = 5;
    _ = try d.refList(sps, &h, 1, &out);
    for ([_]i32{ 6, 4, 2 }, out[0..3]) |want, r| try std.testing.expectEqual(want, r.poc);
    // P with a modification: frame number 4 - (2 + 1) = 1 first.
    h.type = .p;
    h.mods[0][0] = .{ .idc = 0, .value = 2 };
    h.mod_count[0] = 1;
    _ = try d.refList(sps, &h, 0, &out);
    for ([_]i32{ 2, 6, 4 }, out[0..3]) |want, r| try std.testing.expectEqual(want, r.poc);
    // One naming no picture refused.
    h.mods[0][0] = .{ .idc = 0, .value = 6 };
    try std.testing.expectError(error.Malformed, d.refList(sps, &h, 0, &out));
}

/// Test-only: the NAL units of an Annex B stream.
fn nalUnits(bytes: []const u8, out: [][]const u8) [][]const u8 {
    var n: usize = 0;
    var start = nextStart(bytes, 0);
    while (start) |st| : (start = nextStart(bytes, st)) {
        const nx = nextStart(bytes, st);
        var e = if (nx) |x| x - 3 else bytes.len;
        while (e > st and bytes[e - 1] == 0) e -= 1;
        if (n < out.len) {
            out[n] = bytes[st..e];
            n += 1;
        }
    }
    return out[0..n];
}

test "security review of #988: order counts far apart weigh without overflowing" {
    const a: mb.Ref = .{ .pic = undefined, .poc = std.math.minInt(i32), .long = false };
    const b: mb.Ref = .{ .pic = undefined, .poc = std.math.maxInt(i32), .long = false };
    _ = implicitWeights(std.math.maxInt(i32), a, b);
    _ = implicitWeights(std.math.minInt(i32), b, a);
    try std.testing.expectEqual(@as(i32, 127), mb.pocDiff(std.math.maxInt(i32), std.math.minInt(i32)));
    try std.testing.expectEqual(@as(i32, -128), mb.pocDiff(std.math.minInt(i32), std.math.maxInt(i32)));
}

test "security review of #988: a frame keeps its own cropping; references of another size never used" {
    const gpa = std.testing.allocator;
    var d = try Decoder.init(gpa, 1 << 16);
    defer d.deinit();
    // main.264's pictures (64×48, references and B-frames), then crop.264's sets (80×48 coded, 70×46 shown) and
    // its slices that aren't IDR: their references would be main's.
    try d.decode(@embedFile("../testdata/h264/main.264"), 0);
    try d.endPicture();
    var buf: [64][]const u8 = undefined;
    for (nalUnits(@embedFile("../testdata/h264/crop.264"), &buf)) |u| {
        const ty = u[0] & 31;
        if (ty == 7 or ty == 8 or ty == 1) {
            var annexb: [4096]u8 = undefined;
            @memcpy(annexb[0..3], &[_]u8{ 0, 0, 1 });
            @memcpy(annexb[3..][0..u.len], u);
            d.decode(annexb[0 .. 3 + u.len], 1) catch {};
        }
    }
    d.flush() catch {};
    var n: usize = 0;
    while (d.next()) |f| : (n += 1) {
        if (f.pts == 0) {
            try std.testing.expectEqual(@as(usize, 64), f.width);
            try std.testing.expectEqual(@as(usize, 48), f.height);
        }
    }
    try std.testing.expect(n >= 8);
}

test "review of #1109: a slice repeating a picture's macroblocks is refused, not decoded again" {
    const gpa = std.testing.allocator;
    const bytes = @embedFile("../testdata/h264/crop.264");
    // The units of the first picture: its sets and three slices; the second slice given twice.
    var units: std.ArrayList([]const u8) = .empty;
    defer units.deinit(gpa);
    var start = nextStart(bytes, 0);
    var slices: usize = 0;
    while (start) |st| : (start = nextStart(bytes, st)) {
        const nx = nextStart(bytes, st);
        const e = if (nx) |n| n - 3 else bytes.len;
        const ty = bytes[st] & 31;
        if (ty == 1 or ty == 5) {
            slices += 1;
            if (slices > 3) break;
        }
        try units.append(gpa, bytes[st..e]);
        if (slices == 2 and (ty == 1 or ty == 5)) try units.append(gpa, bytes[st..e]);
    }
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(gpa);
    for (units.items) |u| {
        try joined.appendSlice(gpa, &.{ 0, 0, 0, 1 });
        try joined.appendSlice(gpa, u);
    }
    var d = try Decoder.init(gpa, 1 << 22);
    defer d.deinit();
    try std.testing.expectError(error.Malformed, d.decode(joined.items, 0));
}

test "review of #1109: a length-prefixed unit's zero tail is cut before its slice is read" {
    const gpa = std.testing.allocator;
    const bytes = @embedFile("../testdata/h264/baseline.264");
    // The stream's units as length-prefixed ones, each padded with zeros: the same frames.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var start = nextStart(bytes, 0);
    while (start) |st| : (start = nextStart(bytes, st)) {
        const nx = nextStart(bytes, st);
        var e = if (nx) |n| n - 3 else bytes.len;
        while (e > st and bytes[e - 1] == 0) e -= 1;
        const pad = 64;
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(e - st + pad), .big);
        try out.appendSlice(gpa, &len);
        try out.appendSlice(gpa, bytes[st..e]);
        try out.appendNTimes(gpa, 0, pad);
    }
    var a = try Decoder.init(gpa, 1 << 22);
    defer a.deinit();
    a.length_size = 4;
    try a.decode(out.items, 0);
    try a.flush();
    var b = try Decoder.init(gpa, 1 << 22);
    defer b.deinit();
    try b.decode(bytes, 0);
    try b.flush();
    var n: usize = 0;
    while (a.next()) |fa| : (n += 1) {
        const fb = b.next() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(&md5Of(fb), &md5Of(fa));
    }
    try std.testing.expect(n > 0 and b.next() == null);
}

test "review of #1109: type 1 order counts of a crafted cycle wrap, never overflow" {
    const gpa = std.testing.allocator;
    var d = try Decoder.init(gpa, 1 << 22);
    defer d.deinit();
    var sps: params.Sps = .{ .poc_type = 1, .log2_max_frame_num = 16, .num_ref_frames_in_poc_cycle = 1 };
    sps.offsets_for_ref_frame[0] = std.math.maxInt(i32);
    sps.offset_for_non_ref_pic = std.math.minInt(i32) + 1;
    sps.offset_for_top_to_bottom_field = std.math.maxInt(i32);
    var p: Picture = undefined;
    d.cur = &p;
    // frame_num jumping round its range again and again: the offset grows by 2^16 each time.
    d.prev_frame_num_offset = std.math.maxInt(i64) - 70000;
    d.prev_frame_num = 65535;
    const h: slice.Header = .{ .first_mb = 0, .type = .p, .pps_id = 0, .frame_num = 0, .idr = false, .nal_ref_idc = 0, .delta_poc = .{ std.math.maxInt(i32), std.math.maxInt(i32) } };
    for (0..3) |_| {
        try d.computePoc(&sps, &h);
        d.prev_frame_num = 65535;
    }
    d.cur = null;
}
