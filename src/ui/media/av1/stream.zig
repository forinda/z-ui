// SPDX-License-Identifier: MIT

//! An AV1 video stream's decoder (#987): its frames in turn, key, intra
//! and inter, with the eight reference slots of §7.20 (each frame's
//! picture as filtered, its motion field, segment ids and CDFs, kept
//! shared by every slot it refreshes), frames shown again
//! (show_existing_frame, §7.21) and the film grain shown frames are given
//! (grain.zig). `decode` takes a temporal unit (a container's sample: its
//! OBUs, with size fields) and gives the frame it shows.
//!
//! Untrusted input: a frame naming a slot that holds nothing, a
//! reference of a size it can't be predicted from (§7.11.3.3's limits),
//! or a frame cut short is dropped, the slots as they were; frames past
//! `max_pixels` refused before anything is made.
// ponytail: operating point 0 only; large scale tiles `Unsupported`;
// the whole frame held at once.

const std = @import("std");
const t = @import("tables.zig");
const obu = @import("obu.zig");
const dec = @import("decode.zig");
const filter = @import("filter.zig");
const mvpred = @import("mvpred.zig");
const grain = @import("grain.zig");

pub const Picture = filter.Picture;
pub const Error = dec.Error;

/// A reference slot's frame: the picture and what later frames read of
/// it, counted by the slots that hold it.
const Slot = struct {
    count: u32 = 1,
    pic: Picture,
    frame_type: u2,
    saved: mvpred.Saved,
    refs: []i8,
    mvs: []dec.Mv,
    seg_ids: []u8,
    cdf: dec.Cdfs,
    /// RefRenderWidth/Height, kept for a frame size taken from it.
    render_width: u32,
    render_height: u32,
};

pub const Decoder = struct {
    gpa: std.mem.Allocator,
    max_pixels: u64,
    st: ?*State = null,

    const State = struct {
        seq: obu.Sequence = undefined,
        have_seq: bool = false,
        refs: obu.Refs = .empty,
        slots: [t.NUM_REF_FRAMES]?*Slot = @splat(null),
        header: obu.Frame = undefined,
        frame: ?dec.Frame = null,
        ctx: dec.Context = undefined,
        mf: [t.REFS_PER_FRAME][]dec.Mv = @splat(&.{}),
        /// The frame shown last, with its grain (when there is any).
        shown: ?Picture = null,
        shown_slot: ?*Slot = null,
    };

    pub fn init(gpa: std.mem.Allocator, max_pixels: u64) Decoder {
        return .{ .gpa = gpa, .max_pixels = max_pixels };
    }

    pub fn deinit(d: *Decoder) void {
        if (d.st) |st| {
            d.dropFrame(st);
            d.dropShown(st);
            for (&st.slots) |*s| d.release(s);
            d.gpa.destroy(st);
        }
        d.st = null;
    }

    /// Forgets the stream: a seek's next frame is a key frame.
    pub fn reset(d: *Decoder) void {
        const keep_seq = if (d.st) |st| (if (st.have_seq) st.seq else null) else null;
        d.deinit();
        if (keep_seq) |s| {
            const st = d.gpa.create(State) catch return;
            st.* = .{ .seq = s, .have_seq = true };
            d.st = st;
        }
    }

    fn release(d: *Decoder, s: *?*Slot) void {
        const slot = s.* orelse return;
        s.* = null;
        slot.count -= 1;
        if (slot.count == 0) d.freeSlot(slot);
    }

    fn freeSlot(d: *Decoder, slot: *Slot) void {
        slot.pic.deinit();
        d.gpa.free(slot.refs);
        d.gpa.free(slot.mvs);
        d.gpa.free(slot.seg_ids);
        d.gpa.destroy(slot);
    }

    fn dropFrame(d: *Decoder, st: *State) void {
        if (st.frame) |*f| f.deinit();
        st.frame = null;
        for (&st.mf) |*m| {
            d.gpa.free(m.*);
            m.* = &.{};
        }
    }

    fn dropShown(d: *Decoder, st: *State) void {
        if (st.shown) |*p| p.deinit();
        st.shown = null;
        d.release(&st.shown_slot);
    }

    /// The sequence header an `av1C` (a container's codec configuration)
    /// carries, before the stream's first temporal unit.
    pub fn configure(d: *Decoder, config_obus: []const u8) Error!void {
        const st = try d.state();
        var it: obu.Iterator = .{ .bytes = config_obus };
        while (try it.next()) |o| if (o.kind == t.OBU_SEQUENCE_HEADER) try setSequence(st, o.data);
    }

    fn state(d: *Decoder) !*State {
        if (d.st) |st| return st;
        const st = try d.gpa.create(State);
        st.* = .{};
        d.st = st;
        return st;
    }

    /// Decodes a temporal unit; the frame it shows (valid until the next
    /// call), or null when it shows none.
    pub fn decode(d: *Decoder, bytes: []const u8) Error!?*const Picture {
        const st = try d.state();
        d.dropShown(st);
        var it: obu.Iterator = .{ .bytes = bytes };
        var shown: ?*const Picture = null;
        errdefer d.dropFrame(st);
        while (try it.next()) |o| {
            if (st.have_seq and o.kind != t.OBU_SEQUENCE_HEADER and o.kind != t.OBU_TEMPORAL_DELIMITER) {
                const idc = st.seq.op_idc[0];
                if (idc != 0) {
                    const in_t = (idc >> o.temporal_id) & 1;
                    const in_s = (idc >> (@as(u4, o.spatial_id) + 8)) & 1;
                    if (in_t == 0 or in_s == 0) continue;
                }
            }
            switch (o.kind) {
                t.OBU_SEQUENCE_HEADER => try setSequence(st, o.data),
                t.OBU_FRAME, t.OBU_FRAME_HEADER => {
                    // A header repeated while its frame's tiles come: the same frame's.
                    if (st.frame != null) continue;
                    if (!st.have_seq) return error.Malformed;
                    st.header = try obu.frameHeaderWith(&st.seq, o.data, o.temporal_id, o.spatial_id, &st.refs);
                    if (st.header.show_existing_frame) {
                        shown = try d.showExisting(st);
                        continue;
                    }
                    try d.begin(st);
                    if (o.kind == t.OBU_FRAME) try dec.tileGroup(&st.frame.?, o.data[st.header.header_bytes..]);
                },
                t.OBU_TILE_GROUP => if (st.frame) |*f| try dec.tileGroup(f, o.data),
                else => {},
            }
            if (st.frame) |*f| if (f.next_tile == f.h.tile.cols * f.h.tile.rows) {
                if (try d.finish(st)) |p| shown = p;
            };
        }
        // Tiles missing at the unit's end: the frame was cut short.
        if (st.frame != null) {
            d.dropFrame(st);
            return error.Truncated;
        }
        return shown;
    }

    fn slotAt(st: *State, i: usize) !*Slot {
        if (!st.refs.valid[i]) return error.Malformed;
        return st.slots[i] orelse error.Malformed;
    }

    /// A frame shown again (§7.21); a key frame's state loaded into every slot.
    fn showExisting(d: *Decoder, st: *State) !?*const Picture {
        const h = &st.header;
        const i = h.frame_to_show_map_idx;
        const slot = try slotAt(st, i);
        if (h.frame_type == t.KEY_FRAME) {
            const r = st.refs;
            for (0..t.NUM_REF_FRAMES) |j| {
                if (j != i) {
                    d.release(&st.slots[j]);
                    slot.count += 1;
                    st.slots[j] = slot;
                }
                st.refs.valid[j] = true;
                st.refs.frame_id[j] = r.frame_id[i];
                st.refs.frame_type[j] = r.frame_type[i];
                st.refs.order_hint[j] = r.order_hint[i];
                st.refs.upscaled_width[j] = r.upscaled_width[i];
                st.refs.frame_width[j] = r.frame_width[i];
                st.refs.frame_height[j] = r.frame_height[i];
                st.refs.render_width[j] = r.render_width[i];
                st.refs.render_height[j] = r.render_height[i];
                st.refs.gm_params[j] = r.gm_params[i];
                st.refs.lf_ref_deltas[j] = r.lf_ref_deltas[i];
                st.refs.lf_mode_deltas[j] = r.lf_mode_deltas[i];
                st.refs.seg_enabled[j] = r.seg_enabled[i];
                st.refs.seg_data[j] = r.seg_data[i];
                st.refs.grain[j] = r.grain[i];
            }
        }
        return try d.output(st, slot, h.grain);
    }

    /// The frame shown: the slot's picture, with film grain when asked.
    /// A sequence header (§7.5): never changed while a frame's tile groups are being read (the frame points
    /// at it); one of another colour format empties the slots (security review of #987).
    fn setSequence(st: *State, data: []const u8) Error!void {
        const seq = try obu.sequenceHeader(data);
        if (st.have_seq and std.meta.eql(seq, st.seq)) return;
        if (st.frame != null) return error.Malformed;
        if (st.have_seq and !std.meta.eql(seq.color, st.seq.color)) st.refs.valid = @splat(false);
        st.seq = seq;
        st.have_seq = true;
    }

    fn output(d: *Decoder, st: *State, slot: *Slot, g: obu.Grain) !*const Picture {
        // The slot held first, then a unit's earlier shown frame let go (one unit may show several): never a
        // copy left behind (security review of #987).
        // The grain made first: a failure leaves nothing published (the caller still owns an unheld slot).
        const grained: ?Picture = if (st.seq.film_grain_params_present and g.apply) try grain.apply(d.gpa, &slot.pic, &g) else null;
        slot.count += 1;
        d.dropShown(st);
        st.shown = grained;
        st.shown_slot = slot;
        return if (st.shown) |*p| p else &slot.pic;
    }

    /// A frame's start: its buffers, references, motion field and CDFs.
    fn begin(d: *Decoder, st: *State) !void {
        const h = &st.header;
        // Slots a frame id or an order hint marked stale; a shown key
        // frame empties them all (every one it refreshes).
        for (0..t.NUM_REF_FRAMES) |i| if (h.invalidated & (@as(u8, 1) << @intCast(i)) != 0) {
            st.refs.valid[i] = false;
        };
        if (h.frame_type == t.KEY_FRAME and h.show_frame) {
            st.refs.valid = @splat(false);
            st.refs.order_hint = @splat(0);
        }
        st.frame = try dec.initFrame(d.gpa, &st.seq, h, d.max_pixels);
        const f = &st.frame.?;
        if (h.frame_is_intra) return;
        var ctx: dec.Context = .{ .refs = undefined };
        for (0..t.REFS_PER_FRAME) |j| {
            const idx = h.ref_frame_idx[j];
            const slot = try slotAt(st, idx);
            const uw = st.refs.upscaled_width[idx];
            const fh = st.refs.frame_height[idx];
            // §7.11.3.3's limits, so a reference is read at most twice its size.
            if (2 * @as(u64, h.frame_width) < uw or 2 * @as(u64, h.frame_height) < fh or
                h.frame_width > 16 * @as(u64, uw) or h.frame_height > 16 * @as(u64, fh)) return error.Malformed;
            if (slot.pic.width[0] < uw or slot.pic.height[0] < fh) return error.Malformed;
            // Security review of #987: a reference of another format (planes, subsampling, depth) never read
            // as this frame's.
            const c = st.seq.color;
            if (slot.pic.num_planes != c.num_planes or slot.pic.sub_x != c.subsampling_x or
                slot.pic.sub_y != c.subsampling_y or slot.pic.bit_depth != c.bit_depth) return error.Malformed;
            ctx.refs[j] = .{ .planes = undefined, .stride = slot.pic.stride, .upscaled_width = uw, .frame_width = st.refs.frame_width[idx], .frame_height = fh };
            for (0..3) |p| ctx.refs[j].planes[p] = slot.pic.planes[p];
        }
        if (h.use_ref_frame_mvs) {
            const n = (@as(usize, h.mi_rows) >> 1) * (h.mi_cols >> 1);
            for (&st.mf) |*m| m.* = try d.gpa.alloc(dec.Mv, n);
            var saved: [t.NUM_REF_FRAMES]?*const mvpred.Saved = @splat(null);
            for (0..t.NUM_REF_FRAMES) |i| {
                if (st.refs.valid[i]) if (st.slots[i]) |s| {
                    saved[i] = &s.saved;
                };
            }
            mvpred.estimate(&st.seq, h, &saved, &st.mf);
            for (0..t.REFS_PER_FRAME) |j| ctx.motion_field[j] = st.mf[j];
        }
        if (h.primary_ref_frame != t.PRIMARY_REF_NONE) {
            const p = try slotAt(st, h.ref_frame_idx[h.primary_ref_frame]);
            f.cdf.* = p.cdf;
            f.cdf.zeroCounters();
            if (h.seg.enabled and p.saved.mi_rows == h.mi_rows and p.saved.mi_cols == h.mi_cols) ctx.prev_segment_ids = p.seg_ids;
        }
        st.ctx = ctx;
        f.ctx = &st.ctx;
    }

    /// A frame's end (§7.4): filtered, its state kept in the slots it
    /// refreshes, shown when it's shown.
    fn finish(d: *Decoder, st: *State) !?*const Picture {
        const f = &st.frame.?;
        const h = &st.header;
        const gpa = d.gpa;
        const w8 = @as(usize, h.mi_cols) >> 1;
        const h8 = @as(usize, h.mi_rows) >> 1;
        const slot = try gpa.create(Slot);
        var done = false;
        errdefer if (!done) gpa.destroy(slot);
        const refs = try gpa.alloc(i8, w8 * h8);
        errdefer if (!done) gpa.free(refs);
        const mvs = try gpa.alloc(dec.Mv, w8 * h8);
        errdefer if (!done) gpa.free(mvs);
        const seg = try gpa.alloc(u8, @as(usize, h.mi_rows) * h.mi_cols);
        errdefer if (!done) gpa.free(seg);
        mvpred.store(f, refs, mvs);
        const prev = if (f.ctx) |c| c.prev_segment_ids else &.{};
        for (0..h.mi_rows) |r| for (0..h.mi_cols) |c| {
            const i = r * h.mi_cols + c;
            seg[i] = if (h.seg.enabled and !h.seg.update_map) (if (prev.len > 0) prev[i] else 0) else f.miAt(r, c).seg;
        };
        var pic = try filter.apply(gpa, f);
        errdefer if (!done) pic.deinit();
        var hints: [t.TOTAL_REFS_PER_FRAME]u32 = @splat(0);
        for (t.LAST_FRAME..t.TOTAL_REFS_PER_FRAME) |j| hints[j] = h.order_hints[j];
        slot.* = .{
            .count = 0,
            .pic = pic,
            .frame_type = h.frame_type,
            .saved = .{ .mi_rows = h.mi_rows, .mi_cols = h.mi_cols, .frame_type = h.frame_type, .order_hints = hints, .refs = refs, .mvs = mvs },
            .refs = refs,
            .mvs = mvs,
            .seg_ids = seg,
            .cdf = if (!h.disable_frame_end_update_cdf and f.saved) f.saved_cdf.* else f.cdf.*,
            .render_width = h.render_width,
            .render_height = h.render_height,
        };
        done = true;
        for (0..t.NUM_REF_FRAMES) |i| if (h.refresh_frame_flags & (@as(u8, 1) << @intCast(i)) != 0) {
            d.release(&st.slots[i]);
            slot.count += 1;
            st.slots[i] = slot;
            const r = &st.refs;
            r.valid[i] = true;
            r.frame_id[i] = h.current_frame_id;
            r.frame_type[i] = h.frame_type;
            r.order_hint[i] = h.order_hint;
            r.upscaled_width[i] = h.upscaled_width;
            r.frame_width[i] = h.frame_width;
            r.frame_height[i] = h.frame_height;
            r.render_width[i] = h.render_width;
            r.render_height[i] = h.render_height;
            r.gm_params[i] = h.gm_params;
            r.lf_ref_deltas[i] = h.lf.ref_deltas;
            r.lf_mode_deltas[i] = h.lf.mode_deltas;
            r.seg_enabled[i] = h.seg.feature_enabled;
            r.seg_data[i] = h.seg.feature_data;
            r.grain[i] = h.grain;
        };
        d.dropFrame(st);
        if (slot.count == 0) {
            if (!h.show_frame) {
                d.freeSlot(slot);
                return null;
            }
            // Shown, kept by no slot: the shown frame holds it alone.
            slot.count = 0;
            const p = try d.outputOwned(st, slot, h.grain);
            return p;
        }
        if (!h.show_frame) return null;
        return try d.output(st, slot, h.grain);
    }

    fn outputOwned(d: *Decoder, st: *State, slot: *Slot, g: obu.Grain) !*const Picture {
        errdefer d.freeSlot(slot);
        return d.output(st, slot, g);
    }
};

// --- Tests ---

/// Test-only: a low-overhead OBU stream's temporal units (each from a
/// temporal delimiter to the next).
fn nextUnit(bytes: []const u8, at: *usize) !?[]const u8 {
    if (at.* >= bytes.len) return null;
    const start = at.*;
    var it: obu.Iterator = .{ .bytes = bytes, .at = start };
    var first = true;
    while (true) {
        const here = it.at;
        const o = try it.next() orelse break;
        if (o.kind == t.OBU_TEMPORAL_DELIMITER and !first) {
            at.* = here;
            return bytes[start..here];
        }
        first = false;
    }
    at.* = bytes.len;
    return bytes[start..];
}

/// Test-only: a picture's MD5 as ffmpeg's framemd5 takes it (planes in
/// turn, 8-bit samples as bytes, deeper ones little-endian).
pub fn md5Of(pic: *const Picture) [32]u8 {
    var md: std.crypto.hash.Md5 = .init(.{});
    for (0..pic.num_planes) |p| for (0..pic.height[p]) |y| for (0..pic.width[p]) |x| {
        const v = pic.at(p, x, y);
        if (pic.bit_depth == 8) {
            md.update(&.{@intCast(v)});
        } else {
            md.update(&.{ @truncate(v), @intCast(v >> 8) });
        }
    };
    var out: [16]u8 = undefined;
    md.final(&out);
    return std.fmt.bytesToHex(out, .lower);
}

fn expectMd5s(comptime name: []const u8) !void {
    const gpa = std.testing.allocator;
    const bytes = @embedFile("../testdata/av1/" ++ name ++ ".obu");
    const sums = @embedFile("../testdata/av1/" ++ name ++ ".md5");
    var lines = std.mem.tokenizeScalar(u8, sums, '\n');
    var d: Decoder = .init(gpa, 1 << 22);
    defer d.deinit();
    var at: usize = 0;
    var n: usize = 0;
    while (try nextUnit(bytes, &at)) |unit| {
        const pic = (try d.decode(unit)) orelse continue;
        const line = lines.next() orelse return error.TestUnexpectedResult;
        const want = std.mem.trim(u8, line[std.mem.lastIndexOfScalar(u8, line, ',').? + 1 ..], " \r");
        const got = md5Of(pic);
        if (!std.mem.eql(u8, want, &got)) {
            std.debug.print("{s}: frame {d} differs\n", .{ name, n });
            return error.TestExpectedEqual;
        }
        n += 1;
    }
    try std.testing.expect(lines.next() == null);
}

test "#987: libaom's inter frames decode to dav1d's (one reference, no hidden frames)" {
    try expectMd5s("inter_basic");
}

test "#987: hidden alt-refs, compound prediction and frames shown again decode to dav1d's" {
    try expectMd5s("inter_good");
}

test "#987: warped and overlapped motion (libaom's slowest tools) decode to dav1d's" {
    try expectMd5s("inter_mandel");
}

test "#987: 10-bit inter frames decode to dav1d's" {
    try expectMd5s("inter_10bit");
}

test "#987: four tiles of inter frames decode to dav1d's" {
    try expectMd5s("inter_tiles");
}

test "#987: SVT-AV1's inter frames decode to dav1d's" {
    try expectMd5s("inter_svt");
}

test "#987: references of other sizes (scaled prediction) and intra block copy decode to dav1d's" {
    try expectMd5s("inter_resize");
}

test "#987: superres frames predicted from upscaled references decode to dav1d's" {
    try expectMd5s("inter_superres");
}

test "#987: film grain laid over the shown frames is dav1d's" {
    try expectMd5s("inter_grain");
}

/// Test-only: every unit of a stream fed in turn, errors and all.
fn feedAll(gpa: std.mem.Allocator, bytes: []const u8) !void {
    var d: Decoder = .init(gpa, 1 << 22);
    defer d.deinit();
    var at: usize = 0;
    while (true) {
        const unit = (nextUnit(bytes, &at) catch return) orelse return;
        _ = d.decode(unit) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => {},
        };
    }
}

test "#987: a stream cut anywhere or with bytes flipped decodes or is refused, never past its bounds" {
    const gpa = std.testing.allocator;
    const bytes = @embedFile("../testdata/av1/inter_good.obu");
    var buf: [bytes.len]u8 = undefined;
    var n: usize = 0;
    while (n < bytes.len) : (n += 97) try feedAll(gpa, bytes[0..n]);
    var i: usize = 40;
    while (i < bytes.len) : (i += 53) {
        @memcpy(&buf, bytes);
        buf[i] ^= 0x5a;
        try feedAll(gpa, &buf);
    }
}

test "#987: out of memory anywhere leaks nothing" {
    const bytes = @embedFile("../testdata/av1/inter_basic.obu");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn f(gpa: std.mem.Allocator, b: []const u8) !void {
            var d: Decoder = .init(gpa, 1 << 22);
            defer d.deinit();
            var at: usize = 0;
            var units: usize = 0;
            while (try nextUnit(b, &at)) |unit| : (units += 1) {
                if (units == 3) break;
                _ = try d.decode(unit);
            }
        }
    }.f, .{bytes});
}

test "security review of #987: two frames shown in one unit leave nothing behind; a sequence of another format empties the slots" {
    const gpa = std.testing.allocator;
    const bytes = @embedFile("../testdata/av1/inter_basic.obu");
    var at: usize = 0;
    const unit0 = (try nextUnit(bytes, &at)).?;
    const unit1 = (try nextUnit(bytes, &at)).?;
    const unit2 = (try nextUnit(bytes, &at)).?;
    {
        var d: Decoder = .init(gpa, 1 << 22);
        defer d.deinit();
        _ = (try d.decode(unit0)).?;
        const both = try std.mem.concat(gpa, u8, &.{ unit1, unit2 });
        defer gpa.free(both);
        _ = (try d.decode(both)).?;
    }
    // The 10-bit stream's sequence header before an 8-bit inter frame: its references are of another depth.
    const ten = @embedFile("../testdata/av1/inter_10bit.obu");
    var it: obu.Iterator = .{ .bytes = ten };
    const seq = while (try it.next()) |o| {
        if (o.kind == t.OBU_SEQUENCE_HEADER) break o.data;
    } else return error.TestUnexpectedResult;
    var obu_bytes: std.ArrayList(u8) = .empty;
    defer obu_bytes.deinit(gpa);
    try obu_bytes.appendSlice(gpa, &.{ (t.OBU_SEQUENCE_HEADER << 3) | 2, @intCast(seq.len) });
    try obu_bytes.appendSlice(gpa, seq);
    try obu_bytes.appendSlice(gpa, unit1);
    var d: Decoder = .init(gpa, 1 << 22);
    defer d.deinit();
    _ = (try d.decode(unit0)).?;
    try std.testing.expectError(error.Malformed, d.decode(obu_bytes.items));
}

test "security review of #987: out of memory anywhere in a film-grain stream leaks and frees nothing twice" {
    const bytes = @embedFile("../testdata/av1/inter_grain.obu");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn f(gpa: std.mem.Allocator, b: []const u8) !void {
            var d: Decoder = .init(gpa, 1 << 22);
            defer d.deinit();
            var at: usize = 0;
            var units: usize = 0;
            while (try nextUnit(b, &at)) |unit| : (units += 1) {
                if (units == 2) break;
                _ = try d.decode(unit);
            }
        }
    }.f, .{bytes});
}

test "#987: a frame naming an empty slot is refused, the stream going on from its next key frame" {
    const gpa = std.testing.allocator;
    const bytes = @embedFile("../testdata/av1/inter_basic.obu");
    var d: Decoder = .init(gpa, 1 << 22);
    defer d.deinit();
    var at: usize = 0;
    const first = (try nextUnit(bytes, &at)).?;
    try std.testing.expect(try d.decode(first) != null);
    // A seek: the sequence kept, the slots emptied.
    d.reset();
    const second = (try nextUnit(bytes, &at)).?;
    try std.testing.expectError(error.Malformed, d.decode(second));
    try std.testing.expect(try d.decode(first) != null);
    try std.testing.expect(try d.decode(second) != null);
}
