// SPDX-License-Identifier: MIT

//! A VP9 decoder (VP9 Bitstream & Decoding Process Specification v0.6), profiles 0 and 2: frame by frame
//! (`Decoder.decode`, one frame of a superframe at a time, `header.frames`), each through its uncompressed
//! header, the frame context it loads and its compressed header's updates, its tiles, the loop filter, the
//! probability adaptation saved for later frames (§6.1.2), the eight reference slots (§8.10) and the frame it
//! shows (§8.9). Frames are kept in a pool of buffers shared by the slots that hold them; a frame that fails
//! after its header drops every reference, so the next decodes only from a key frame.

const std = @import("std");
const header = @import("header.zig");
const probs = @import("probs.zig");
const tile = @import("tile.zig");
const intra = @import("intra.zig");
const loopfilter = @import("loopfilter.zig");
const adapt = @import("adapt.zig");
const av1 = @import("../av1/av1.zig");

/// What a frame's decode refuses: malformed data, a profile or colour space not decoded, a frame past
/// `max_pixels`, no memory.
pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

/// A decoded frame: its visible size and its planes (decoded to whole superblocks; the visible part is the
/// first `width` × `height`, the chroma planes' that subsampled, rounded up).
pub const Picture = struct {
    width: u16 = 0,
    height: u16 = 0,
    bit_depth: u8 = 8,
    subsampling_x: u1 = 1,
    subsampling_y: u1 = 1,
    color_space: header.ColorSpace = .bt601,
    /// 1: full range (§7.2.2's color_range).
    color_range: u1 = 0,
    planes: [3]intra.Plane = undefined,
    data: []u16 = &.{},

    /// A plane's visible width and height.
    pub fn planeSize(p: *const Picture, plane: usize) [2]usize {
        if (plane == 0) return .{ p.width, p.height };
        return .{ (@as(usize, p.width) + p.subsampling_x) >> p.subsampling_x, (@as(usize, p.height) + p.subsampling_y) >> p.subsampling_y };
    }
};

const pool_size = 10;

const Buffer = struct {
    pic: Picture = .{},
    /// Reference slots holding it.
    refs: u8 = 0,
};

pub const Decoder = struct {
    gpa: std.mem.Allocator,
    /// The most pixels a frame may have (`media.Video`: its track's), larger ones `TooLarge` before anything is
    /// allocated; its planes are decoded to whole superblocks, at most 63 rows and columns more.
    max_pixels: u64,
    st: header.State = .{},
    contexts: [4]probs.Probs = @splat(probs.Probs.defaults),
    pool: [pool_size]Buffer = @splat(.{}),
    slots: [8]?u8 = @splat(null),
    /// The buffer last shown: kept until the next call.
    shown: ?u8 = null,
    mi: []tile.ModeInfo = &.{},
    prev_mi: []tile.ModeInfo = &.{},
    prev_segment_ids: []u3 = &.{},
    mi_size: [2]u32 = .{ 0, 0 },
    above: []u8 = &.{},
    counts: tile.Counts = .{},

    pub fn init(gpa: std.mem.Allocator, max_pixels: u64) Decoder {
        return .{ .gpa = gpa, .max_pixels = max_pixels };
    }

    pub fn deinit(d: *Decoder) void {
        for (&d.pool) |*b| d.gpa.free(b.pic.data);
        d.gpa.free(d.mi);
        d.gpa.free(d.prev_mi);
        d.gpa.free(d.prev_segment_ids);
        d.gpa.free(d.above);
        d.* = undefined;
    }

    /// Decodes one frame (of a superframe, `header.frames`); the frame to show, valid until the next call, or
    /// null for a hidden one.
    pub fn decode(d: *Decoder, frame: []const u8) Error!?*const Picture {
        d.shown = null;
        const h = try header.parse(&d.st, frame);
        if (h.show_existing_frame) {
            const k = d.slots[h.frame_to_show] orelse return error.Malformed;
            d.shown = k;
            return &d.pool[k].pic;
        }
        errdefer d.dropReferences();
        if (@as(u64, h.width) * h.height > d.max_pixels) return error.TooLarge;
        const cur = try d.decodeFrame(&h, frame);
        header.refresh(&d.st, &h);
        for (0..8) |k| if (h.refresh_frame_flags >> @intCast(k) & 1 == 1) {
            if (d.slots[k]) |old| d.pool[old].refs -= 1;
            d.slots[k] = cur;
            d.pool[cur].refs += 1;
        };
        if (!h.show_frame) return null;
        d.shown = cur;
        return &d.pool[cur].pic;
    }

    /// Forgets every reference and the header state: the next frame decodes only if it's a key frame (a seek).
    pub fn reset(d: *Decoder) void {
        d.dropReferences();
        d.st = .{};
        d.shown = null;
    }

    fn dropReferences(d: *Decoder) void {
        for (&d.slots) |*s| if (s.*) |k| {
            d.pool[k].refs -= 1;
            s.* = null;
        };
        d.st.slots = @splat(null);
    }

    fn freeBuffer(d: *const Decoder) u8 {
        for (d.pool, 0..) |b, k| if (b.refs == 0) return @intCast(k);
        unreachable; // eight slots hold at most eight of the ten
    }

    /// The frame's planes, zeroed, in a free buffer: superblocks whole.
    fn picture(d: *Decoder, h: *const header.Header) Error!u8 {
        const k = d.freeBuffer();
        const b = &d.pool[k];
        const w: usize = @as(usize, h.sb64Cols()) * 64;
        const hh: usize = @as(usize, h.sb64Rows()) * 64;
        const cw = w >> h.subsampling_x;
        const ch = hh >> h.subsampling_y;
        const total = w * hh + 2 * cw * ch;
        if (b.pic.data.len != total) {
            d.gpa.free(b.pic.data);
            b.pic.data = &.{};
            b.pic.data = try d.gpa.alloc(u16, total);
        }
        @memset(b.pic.data, 0);
        const mi_w = h.miCols() * 8;
        const mi_h = h.miRows() * 8;
        b.pic = .{
            .width = h.width,
            .height = h.height,
            .bit_depth = h.bit_depth,
            .subsampling_x = h.subsampling_x,
            .subsampling_y = h.subsampling_y,
            .color_space = h.color_space,
            .color_range = h.color_range,
            .data = b.pic.data,
            .planes = .{
                .{ .data = b.pic.data[0 .. w * hh], .stride = w, .max_x = mi_w - 1, .max_y = mi_h - 1 },
                .{ .data = b.pic.data[w * hh ..][0 .. cw * ch], .stride = cw, .max_x = (mi_w >> h.subsampling_x) - 1, .max_y = (mi_h >> h.subsampling_y) - 1 },
                .{ .data = b.pic.data[w * hh + cw * ch ..][0 .. cw * ch], .stride = cw, .max_x = (mi_w >> h.subsampling_x) - 1, .max_y = (mi_h >> h.subsampling_y) - 1 },
            },
        };
        return k;
    }

    /// The per-8×8 arrays, made again (zeroed) when the frame's size in 8×8s changes.
    fn sizeArrays(d: *Decoder, h: *const header.Header) Error!void {
        const size = [2]u32{ h.miCols(), h.miRows() };
        if (size[0] == d.mi_size[0] and size[1] == d.mi_size[1]) return;
        const n: usize = @as(usize, size[0]) * size[1];
        const mi = try d.gpa.alloc(tile.ModeInfo, n);
        errdefer d.gpa.free(mi);
        const prev = try d.gpa.alloc(tile.ModeInfo, n);
        errdefer d.gpa.free(prev);
        const seg = try d.gpa.alloc(u3, n);
        errdefer d.gpa.free(seg);
        // Above contexts: three planes of Sb64Cols × 16, Sb64Cols × 8 partitions, MiCols segment predictions.
        const sb: usize = h.sb64Cols();
        const above = try d.gpa.alloc(u8, 3 * sb * 16 + sb * 8 + size[0]);
        d.gpa.free(d.mi);
        d.gpa.free(d.prev_mi);
        d.gpa.free(d.prev_segment_ids);
        d.gpa.free(d.above);
        @memset(mi, .{});
        @memset(prev, .{});
        @memset(seg, 0);
        d.mi = mi;
        d.prev_mi = prev;
        d.prev_segment_ids = seg;
        d.above = above;
        d.mi_size = size;
    }

    fn decodeFrame(d: *Decoder, h: *const header.Header, frame: []const u8) Error!u8 {
        try d.sizeArrays(h);
        if (h.past_independence) @memset(d.prev_segment_ids, 0);
        // §7.2: setup_past_independence's defaults saved into the contexts the header names.
        switch (h.reset_contexts) {
            .none => {},
            .one => d.contexts[h.reset_context_idx] = probs.Probs.defaults,
            .all => d.contexts = @splat(probs.Probs.defaults),
        }
        var p = d.contexts[h.frame_context_idx];
        const rest = frame[h.uncompressed_size..];
        const c = try probs.readCompressed(rest[0..h.header_size], h, &p);
        const k = try d.picture(h);
        d.counts = .{};
        const sb: usize = h.sb64Cols();
        var f: tile.Frame = .{
            .h = h,
            .c = &c,
            .p = &p,
            .counts = &d.counts,
            .mi_cols = d.mi_size[0],
            .mi_rows = d.mi_size[1],
            .mi = d.mi,
            .prev_segment_ids = d.prev_segment_ids,
            .planes = d.pool[k].pic.planes,
            .above_nonzero = .{ d.above[0 .. sb * 16], d.above[sb * 16 ..][0 .. sb * 16], d.above[2 * sb * 16 ..][0 .. sb * 16] },
            .above_partition = d.above[3 * sb * 16 ..][0 .. sb * 8],
            .above_seg_pred = d.above[3 * sb * 16 + sb * 8 ..],
            .prev_mi = if (h.use_prev_frame_mvs) d.prev_mi else null,
        };
        if (!h.isIntra()) for (h.ref_frame_idx, 1..) |slot, i| {
            const r = &d.pool[d.slots[slot] orelse return error.Malformed].pic;
            f.refs[i] = .{ .planes = r.planes, .width = r.width, .height = r.height };
        };
        try tile.decodeTiles(&f, rest[h.header_size..]);
        loopfilter.apply(d.pool[k].pic.planes, d.mi, d.mi_size[0], d.mi_size[1], h);
        // §6.1.2.
        if (!h.error_resilient and !h.frame_parallel) {
            const saved = &d.contexts[h.frame_context_idx];
            var next = saved.*;
            next.tx = p.tx;
            next.skip = p.skip;
            adapt.coefs(&next, &d.counts, h.isIntra(), h.last_frame_type == .key);
            if (!h.isIntra()) {
                next.tx = saved.tx;
                next.skip = saved.skip;
                adapt.nonCoefs(&next, &d.counts, h.interp_filter == .switchable, c.tx_mode == .select, h.allow_high_precision_mv);
            }
            p = next;
        }
        if (h.refresh_frame_context) d.contexts[h.frame_context_idx] = p;
        // §8.1 step 3; §8.10 step 2's previous motion vectors.
        if (h.segmentation.enabled and h.segmentation.update_map) {
            for (d.prev_segment_ids, d.mi) |*s, m| s.* = m.segment_id;
        }
        std.mem.swap([]tile.ModeInfo, &d.mi, &d.prev_mi);
        return k;
    }
};

/// `pic` as opaque 8-bit ARGB pixels in a `w` × `h` image (cut or black around it), by its colour space's
/// matrix (H.273's: unknown and BT.601 as SMPTE 170M) and range, chroma brought up bilinearly as AV1's are
/// (`av1.toPixelsInto`).
pub fn toRgbInto(pic: *const Picture, out: []u32, w: usize, h: usize) void {
    var view: av1.Picture = .{
        .gpa = undefined,
        .planes = undefined,
        .stride = undefined,
        .width = undefined,
        .height = undefined,
        .num_planes = 3,
        .bit_depth = @intCast(pic.bit_depth),
        .sub_x = pic.subsampling_x,
        .sub_y = pic.subsampling_y,
        .matrix = switch (pic.color_space) {
            .bt709 => 1,
            .smpte240 => 7,
            .bt2020 => 9,
            else => 6,
        },
        .full_range = pic.color_range == 1,
    };
    for (0..3) |p| {
        const sz = pic.planeSize(p);
        view.planes[p] = pic.planes[p].data;
        view.stride[p] = pic.planes[p].stride;
        view.width[p] = sz[0];
        view.height[p] = sz[1];
    }
    av1.toPixelsInto(&view, av1.Colour.of(&view), out, w, h);
}

const testing = std.testing;
const mkv = @import("../mkv.zig");

/// Test-only: a fixture's video packets.
fn fixture(name: []const u8) !mkv.Demuxed {
    const all = .{
        .{ "intra", @embedFile("../testdata/vp9/intra.webm") },
        .{ "motion", @embedFile("../testdata/vp9/motion.webm") },
        .{ "altref", @embedFile("../testdata/vp9/altref.webm") },
        .{ "tiles", @embedFile("../testdata/vp9/tiles.webm") },
        .{ "lossless", @embedFile("../testdata/vp9/lossless.webm") },
        .{ "resilient", @embedFile("../testdata/vp9/resilient.webm") },
        .{ "segments", @embedFile("../testdata/vp9/segments.webm") },
        .{ "deep", @embedFile("../testdata/vp9/deep.webm") },
        .{ "odd", @embedFile("../testdata/vp9/odd.webm") },
    };
    inline for (all) |e| if (std.mem.eql(u8, e[0], name)) return mkv.parse(testing.allocator, e[1], .{});
    return error.TestUnexpectedResult;
}

/// Test-only: a picture's MD5 as ffmpeg's framemd5 sums it: each plane's visible samples, a byte each at 8
/// bits, else two little-endian.
fn md5Hex(pic: *const Picture) [32]u8 {
    var md: std.crypto.hash.Md5 = .init(.{});
    for (0..3) |plane| {
        const sz = pic.planeSize(plane);
        const pl = pic.planes[plane];
        for (0..sz[1]) |y| for (0..sz[0]) |x| {
            const v = pl.at(x, y);
            if (pic.bit_depth == 8) md.update(&.{@intCast(v)}) else md.update(&.{ @truncate(v), @intCast(v >> 8) });
        };
    }
    var sum: [16]u8 = undefined;
    md.final(&sum);
    return std.fmt.bytesToHex(sum, .lower);
}

/// Test-only: the MD5 ffmpeg lists for a fixture's shown frame `n`.
fn wantMd5(name: []const u8, n: usize) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("../testdata/vp9/frames.txt"), '\n');
    while (lines.next()) |l| {
        var it = std.mem.tokenizeScalar(u8, l, ' ');
        if (!std.mem.eql(u8, it.next().?, name)) continue;
        if (std.fmt.parseInt(usize, it.next().?, 10) catch continue != n) continue;
        return it.next();
    }
    return null;
}

/// Test-only: decodes a fixture's first `limit` shown frames, each checked against ffmpeg's MD5.
fn expectFixture(name: []const u8, limit: usize) !void {
    var dm = try fixture(name);
    defer dm.deinit(testing.allocator);
    var d: Decoder = .init(testing.allocator, 1 << 20);
    defer d.deinit();
    var shown: usize = 0;
    for (dm.packets) |pk| {
        var buf: [header.max_frames][]const u8 = undefined;
        for (try header.frames(pk.data, &buf)) |fr| {
            const pic = try d.decode(fr) orelse continue;
            const want = wantMd5(name, shown) orelse return error.TestUnexpectedResult;
            const got = md5Hex(pic);
            testing.expectEqualStrings(want, &got) catch |e| {
                std.debug.print("{s} frame {d}\n", .{ name, shown });
                return e;
            };
            shown += 1;
            if (shown == limit) return;
        }
    }
    // Every frame ffmpeg lists came out: one never returned fails here, not by its checksum going unchecked.
    var listed: usize = 0;
    while (wantMd5(name, listed) != null) listed += 1;
    try testing.expectEqual(@min(limit, listed), shown);
}

test "#986: key frames decode as ffmpeg decodes them: intra prediction, transforms, the loop filter" {
    try expectFixture("intra", 4);
}

test "#986: every fixture's first frame: odd sizes, two tile columns, lossless, segments, 10 bits" {
    for ([_][]const u8{ "odd", "tiles", "lossless", "segments", "deep", "motion", "altref", "resilient" }) |name| {
        expectFixture(name, 1) catch |e| {
            std.debug.print("fixture {s}\n", .{name});
            return e;
        };
    }
}

test "#986: a frame past max_pixels is refused before anything is allocated" {
    var dm = try fixture("intra");
    defer dm.deinit(testing.allocator);
    var buf: [header.max_frames][]const u8 = undefined;
    const fr = (try header.frames(dm.packets[0].data, &buf))[0];
    var small: Decoder = .init(testing.allocator, 64 * 48 - 1);
    defer small.deinit();
    try testing.expectError(error.TooLarge, small.decode(fr));
    var fits: Decoder = .init(testing.allocator, 64 * 48);
    defer fits.deinit();
    _ = try fits.decode(fr);
}

test "#986: inter frames decode as ffmpeg decodes them: motion vectors, eight-tap filters, adaptation" {
    try expectFixture("motion", std.math.maxInt(usize));
    try expectFixture("odd", std.math.maxInt(usize));
}

test "#986: hidden alt-refs in superframes, compound prediction, error resilience, segments, tiles, 10 bits" {
    for ([_][]const u8{ "altref", "resilient", "segments", "tiles", "lossless", "deep" }) |name| {
        expectFixture(name, std.math.maxInt(usize)) catch |e| {
            std.debug.print("fixture {s}\n", .{name});
            return e;
        };
    }
}

test "#986: every prefix of a key and an inter frame, and bytes flipped through a stream: errors, never a trap" {
    var dm = try fixture("motion");
    defer dm.deinit(testing.allocator);
    var d: Decoder = .init(testing.allocator, 1 << 20);
    defer d.deinit();
    var buf: [header.max_frames][]const u8 = undefined;
    const key = (try header.frames(dm.packets[0].data, &buf))[0];
    var copy: [1 << 16]u8 = undefined;
    for (0..key.len) |n| {
        d.reset();
        _ = d.decode(key[0..n]) catch {};
    }
    // An inter frame's prefixes, after its key frame.
    const next = (try header.frames(dm.packets[1].data, &buf))[0];
    for (0..next.len) |n| {
        d.reset();
        _ = try d.decode(key);
        _ = d.decode(next[0..n]) catch {};
    }
    // Every byte of the stream's first frames flipped in turn, the frames after it decoded too.
    for (0..3) |k| {
        const fr = (try header.frames(dm.packets[k].data, &buf))[0];
        var i: usize = 0;
        while (i < fr.len) : (i += 3) {
            d.reset();
            for (0..k) |j| _ = try d.decode((try header.frames(dm.packets[j].data, &buf))[0]);
            @memcpy(copy[0..fr.len], fr);
            copy[i] ^= @as(u8, 1) << @intCast(i % 8);
            _ = d.decode(copy[0..fr.len]) catch {};
            for (dm.packets[k + 1 .. k + 3]) |pk| for (header.frames(pk.data, &buf) catch continue) |f2| {
                _ = d.decode(f2) catch {};
            };
        }
    }
    // Two tile columns: a prefix ending inside the first tile's size field or its data.
    var dt = try fixture("tiles");
    defer dt.deinit(testing.allocator);
    const tiled = (try header.frames(dt.packets[0].data, &buf))[0];
    for (0..tiled.len) |n| {
        d.reset();
        _ = d.decode(tiled[0..n]) catch {};
    }
    // A failed frame leaves no references: the next key frame decodes as ever.
    d.reset();
    try testing.expectError(error.Malformed, d.decode(key[0 .. key.len / 2]));
    try testing.expectEqualStrings(wantMd5("motion", 0).?, &md5Hex((try d.decode(key)).?));
}

fn decodeAll(gpa: std.mem.Allocator, packets: []const mkv.Packet) !void {
    var d: Decoder = .init(gpa, 1 << 20);
    defer d.deinit();
    var buf: [header.max_frames][]const u8 = undefined;
    for (packets) |pk| for (try header.frames(pk.data, &buf)) |fr| {
        _ = try d.decode(fr);
    };
}

test "#986: out of memory at every allocation: an error, nothing leaked" {
    var dm = try fixture("odd");
    defer dm.deinit(testing.allocator);
    try testing.checkAllAllocationFailures(testing.allocator, decodeAll, .{dm.packets[0..3]});
}
