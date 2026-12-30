// SPDX-License-Identifier: MIT

//! VP9's frame level (VP9 Bitstream & Decoding Process Specification v0.6, Google 2016): superframes (Annex B)
//! and the uncompressed header (§6.2, §7.2), over untrusted bytes. `State` keeps what the spec carries from frame
//! to frame: the reference slots' sizes and formats, the loop filter's deltas, the segmentation features and the
//! last frame's size, so a header is read as the decoder that saw the frames before it would read it. Anything
//! the spec says a conforming stream doesn't do is `error.Malformed`; profiles 1 and 3 (4:4:4, 4:2:2, 4:4:0)
//! `error.Unsupported` (ponytail: #986's follow-up).

const std = @import("std");
const bits = @import("../av1/bits.zig");

/// What a header's read refuses: data that breaks the syntax, or a profile or colour space not decoded.
pub const Error = error{ Malformed, Unsupported };

/// At most a superframe holds (its index's three bits).
pub const max_frames = 8;

/// A chunk's frames: its superframe index's (Annex B), else the chunk whole. Sizes past the chunk `Malformed`.
pub fn frames(chunk: []const u8, out: *[max_frames][]const u8) Error![]const []const u8 {
    if (chunk.len == 0) return error.Malformed;
    const last = chunk[chunk.len - 1];
    if (last & 0xe0 == 0xc0) {
        const n: usize = (last & 7) + 1;
        const sz: usize = ((last >> 3) & 3) + 1;
        const index = 2 + n * sz;
        if (chunk.len >= index and chunk[chunk.len - index] == last) {
            // The sizes little-endian, as libvpx writes them (the spec's f(SzBytes) reads as bytes).
            var at: usize = 0;
            const data_end = chunk.len - index;
            for (0..n) |i| {
                var size: usize = 0;
                for (0..sz) |b| size |= @as(usize, chunk[chunk.len - index + 1 + i * sz + b]) << @intCast(8 * b);
                if (size > data_end - at) return error.Malformed;
                out[i] = chunk[at..][0..size];
                at += size;
            }
            return out[0..n];
        }
    }
    out[0] = chunk;
    return out[0..1];
}

/// §7.2's frame_type: a key frame resets the references, a non-key frame predicts from them.
pub const FrameType = enum(u1) { key = 0, non_key = 1 };

/// §7.2.2's color spaces.
pub const ColorSpace = enum(u3) { unknown, bt601, bt709, smpte170, smpte240, bt2020, reserved, rgb };

/// §7.2.7: the filter a frame's inter blocks use, or `switchable` (each block says).
pub const Filter = enum(u3) { eighttap, eighttap_smooth, eighttap_sharp, bilinear, switchable };

/// §6.2.7's literal_to_type.
const literal_to_type = [4]Filter{ .eighttap_smooth, .eighttap, .eighttap_sharp, .bilinear };

pub const max_segments = 8;
/// §7.2.10: quantizer, loop filter, reference frame, skip.
pub const seg_lvl_max = 4;

/// Segmentation as a frame has it (§6.2.11): the features carry over between frames.
pub const Segmentation = struct {
    enabled: bool = false,
    update_map: bool = false,
    temporal_update: bool = false,
    tree_probs: [7]u8 = @splat(255),
    pred_probs: [3]u8 = @splat(255),
    abs_or_delta: bool = false,
    feature_enabled: [max_segments][seg_lvl_max]bool = @splat(@splat(false)),
    feature_data: [max_segments][seg_lvl_max]i16 = @splat(@splat(0)),
};

/// A reference slot as the frame put there left it.
pub const Slot = struct {
    width: u16,
    height: u16,
    bit_depth: u8,
    subsampling_x: u1,
    subsampling_y: u1,
};

/// What the spec keeps from one frame's header to the next.
pub const State = struct {
    slots: [8]?Slot = @splat(null),
    /// The last frame's size and whether it was shown (§7.2.6), null before the first.
    last_size: ?[2]u16 = null,
    last_show: bool = false,
    last_frame_type: FrameType = .key,
    /// The format the last key or intra-only frame set (an inter frame's is its references').
    bit_depth: u8 = 8,
    subsampling_x: u1 = 1,
    subsampling_y: u1 = 1,
    color_space: ColorSpace = .bt601,
    color_range: u1 = 0,
    loop_filter_ref_deltas: [4]i8 = .{ 1, 0, -1, -1 },
    loop_filter_mode_deltas: [2]i8 = .{ 0, 0 },
    loop_filter_delta_enabled: bool = true,
    segmentation: Segmentation = .{},
};

/// The uncompressed header of one frame, read through `parse`.
pub const Header = struct {
    profile: u2,
    show_existing_frame: bool = false,
    frame_to_show: u3 = 0,
    frame_type: FrameType = .key,
    show_frame: bool = true,
    error_resilient: bool = false,
    intra_only: bool = false,
    reset_frame_context: u2 = 0,
    bit_depth: u8 = 8,
    color_space: ColorSpace = .bt601,
    color_range: u1 = 0,
    subsampling_x: u1 = 1,
    subsampling_y: u1 = 1,
    refresh_frame_flags: u8 = 0,
    ref_frame_idx: [3]u3 = .{ 0, 0, 0 },
    /// By reference frame: intra, last, golden, altref.
    ref_frame_sign_bias: [4]bool = @splat(false),
    width: u16 = 0,
    height: u16 = 0,
    render_width: u16 = 0,
    render_height: u16 = 0,
    allow_high_precision_mv: bool = false,
    interp_filter: Filter = .eighttap,
    refresh_frame_context: bool = false,
    frame_parallel: bool = true,
    frame_context_idx: u2 = 0,
    /// `setup_past_independence` ran: probabilities and the previous segment ids go back to their defaults.
    past_independence: bool = false,
    /// Which frame contexts the defaults are saved into (§6.2): all, one, none.
    reset_contexts: enum { none, one, all } = .none,
    /// The context `.one` resets.
    reset_context_idx: u2 = 0,
    /// The frame's size changed: the segmentation map is cleared (§7.2.6).
    size_changed: bool = false,
    use_prev_frame_mvs: bool = false,
    loop_filter_level: u6 = 0,
    loop_filter_sharpness: u3 = 0,
    loop_filter_delta_enabled: bool = false,
    loop_filter_ref_deltas: [4]i8 = .{ 1, 0, -1, -1 },
    loop_filter_mode_deltas: [2]i8 = .{ 0, 0 },
    base_q_idx: u8 = 0,
    delta_q_y_dc: i8 = 0,
    delta_q_uv_dc: i8 = 0,
    delta_q_uv_ac: i8 = 0,
    lossless: bool = false,
    segmentation: Segmentation = .{},
    tile_cols_log2: u3 = 0,
    tile_rows_log2: u2 = 0,
    /// The compressed header's bytes, after the uncompressed one.
    header_size: u16 = 0,
    /// The uncompressed header's bytes.
    uncompressed_size: usize = 0,
    /// The type of the frame decoded before this one (§8.4.3's LastFrameType; libvpx's, a shown existing frame
    /// not counted).
    last_frame_type: FrameType = .key,

    pub fn isIntra(h: *const Header) bool {
        return h.frame_type == .key or h.intra_only;
    }

    /// §6.2.6: the frame in 8×8 blocks and 64×64 superblocks.
    pub fn miCols(h: *const Header) u32 {
        return (@as(u32, h.width) + 7) >> 3;
    }
    pub fn miRows(h: *const Header) u32 {
        return (@as(u32, h.height) + 7) >> 3;
    }
    pub fn sb64Cols(h: *const Header) u32 {
        return (h.miCols() + 7) >> 3;
    }
    pub fn sb64Rows(h: *const Header) u32 {
        return (h.miRows() + 7) >> 3;
    }
};

/// One frame's uncompressed header, `st` updated as the spec carries it on (only once the whole header reads:
/// a frame that fails leaves `st` as it was).
pub fn parse(st: *State, frame: []const u8) Error!Header {
    var next = st.*;
    var r = bits.Reader.init(frame);
    const h = try read(&next, &r);
    st.* = next;
    return h;
}

fn read(st: *State, r: *bits.Reader) Error!Header {
    if (try f(r, 2) != 2) return error.Malformed; // frame_marker
    const low = try f(r, 1);
    const high = try f(r, 1);
    var h: Header = .{ .profile = @intCast(high << 1 | low) };
    if (h.profile == 3 and try f(r, 1) != 0) return error.Malformed;
    if (h.profile == 1 or h.profile == 3) return error.Unsupported;
    h.show_existing_frame = try f(r, 1) == 1;
    if (h.show_existing_frame) {
        h.frame_to_show = @intCast(try f(r, 3));
        if (st.slots[h.frame_to_show] == null) return error.Malformed;
        h.uncompressed_size = (r.pos + 7) / 8;
        return h;
    }
    h.frame_type = @fromBackingInt(@intCast(try f(r, 1)));
    h.show_frame = try f(r, 1) == 1;
    h.error_resilient = try f(r, 1) == 1;
    if (h.frame_type == .key) {
        try syncCode(r);
        try colorConfig(&h, r);
        try frameSize(&h, r);
        try renderSize(&h, r);
        h.refresh_frame_flags = 0xff;
    } else {
        h.intra_only = if (h.show_frame) false else try f(r, 1) == 1;
        h.reset_frame_context = if (h.error_resilient) 0 else @intCast(try f(r, 2));
        if (h.intra_only) {
            try syncCode(r);
            if (h.profile > 0) try colorConfig(&h, r) else {
                h.color_space = .bt601;
                h.subsampling_x = 1;
                h.subsampling_y = 1;
                h.bit_depth = 8;
            }
            h.refresh_frame_flags = @intCast(try f(r, 8));
            try frameSize(&h, r);
            try renderSize(&h, r);
        } else {
            h.refresh_frame_flags = @intCast(try f(r, 8));
            for (0..3) |i| {
                h.ref_frame_idx[i] = @intCast(try f(r, 3));
                h.ref_frame_sign_bias[1 + i] = try f(r, 1) == 1;
            }
            // Every reference must be there, of this frame's format (§7.2): its format is theirs.
            const first = st.slots[h.ref_frame_idx[0]] orelse return error.Malformed;
            for (h.ref_frame_idx) |k| {
                const ref = st.slots[k] orelse return error.Malformed;
                if (ref.bit_depth != first.bit_depth or ref.subsampling_x != first.subsampling_x or ref.subsampling_y != first.subsampling_y) return error.Malformed;
            }
            h.bit_depth = first.bit_depth;
            h.subsampling_x = first.subsampling_x;
            h.subsampling_y = first.subsampling_y;
            h.color_space = st.color_space;
            h.color_range = st.color_range;
            try frameSizeWithRefs(st, &h, r);
            h.allow_high_precision_mv = try f(r, 1) == 1;
            h.interp_filter = if (try f(r, 1) == 1) .switchable else literal_to_type[try f(r, 2)];
        }
    }
    if (h.profile == 0 and h.bit_depth != 8) return error.Malformed;
    if (!h.error_resilient) {
        h.refresh_frame_context = try f(r, 1) == 1;
        h.frame_parallel = try f(r, 1) == 1;
    }
    h.frame_context_idx = @intCast(try f(r, 2));
    computeImageSize(st, &h);
    if (h.isIntra() or h.error_resilient) {
        // setup_past_independence (§7.2).
        h.past_independence = true;
        st.segmentation.feature_enabled = @splat(@splat(false));
        st.segmentation.feature_data = @splat(@splat(0));
        st.segmentation.abs_or_delta = false;
        st.loop_filter_delta_enabled = true;
        st.loop_filter_ref_deltas = .{ 1, 0, -1, -1 };
        st.loop_filter_mode_deltas = .{ 0, 0 };
        h.ref_frame_sign_bias = @splat(false);
        h.reset_contexts = if (h.frame_type == .key or h.error_resilient or h.reset_frame_context == 3) .all else if (h.reset_frame_context == 2) .one else .none;
        // The defaults saved into the context the header named (`.one`), then context 0 used (§6.2).
        h.reset_context_idx = h.frame_context_idx;
        h.frame_context_idx = 0;
    }
    try loopFilterParams(st, &h, r);
    try quantizationParams(&h, r);
    try segmentationParams(st, &h, r);
    try tileInfo(&h, r);
    h.header_size = @intCast(try f(r, 16));
    if (h.header_size == 0) return error.Malformed; // §9.2.1: the bool decoder needs a byte
    h.uncompressed_size = (r.pos + 7) / 8;
    // trailing_bits: the header ends on a byte.
    while (r.pos & 7 != 0) if (try f(r, 1) != 0) return error.Malformed;
    if (h.header_size > r.bytes.len - h.uncompressed_size) return error.Malformed;
    h.last_frame_type = st.last_frame_type;
    st.last_frame_type = h.frame_type;
    if (h.isIntra()) {
        st.bit_depth = h.bit_depth;
        st.subsampling_x = h.subsampling_x;
        st.subsampling_y = h.subsampling_y;
        st.color_space = h.color_space;
        st.color_range = h.color_range;
    }
    return h;
}

fn f(r: *bits.Reader, n: u6) Error!u32 {
    return r.f(n) catch error.Malformed;
}

/// §4.9.2: a magnitude then its sign.
fn s(r: *bits.Reader, n: u6) Error!i32 {
    const v: i32 = @intCast(try f(r, n));
    return if (try f(r, 1) == 1) -v else v;
}

fn syncCode(r: *bits.Reader) Error!void {
    if (try f(r, 24) != 0x498342) return error.Malformed;
}

fn colorConfig(h: *Header, r: *bits.Reader) Error!void {
    h.bit_depth = if (h.profile >= 2) (if (try f(r, 1) == 1) 12 else 10) else 8;
    h.color_space = @fromBackingInt(@intCast(try f(r, 3)));
    if (h.color_space == .rgb) return error.Unsupported; // 4:4:4 only (profiles 1 and 3); refused in 0 and 2
    h.color_range = @intCast(try f(r, 1));
    h.subsampling_x = 1;
    h.subsampling_y = 1;
}

fn frameSize(h: *Header, r: *bits.Reader) Error!void {
    h.width = @intCast(try f(r, 16) + 1 & 0xffff);
    h.height = @intCast(try f(r, 16) + 1 & 0xffff);
    // 65536 wraps to 0 in a u16: refused.
    if (h.width == 0 or h.height == 0) return error.Unsupported;
}

fn renderSize(h: *Header, r: *bits.Reader) Error!void {
    if (try f(r, 1) == 1) {
        h.render_width = @intCast(try f(r, 16) + 1 & 0xffff);
        h.render_height = @intCast(try f(r, 16) + 1 & 0xffff);
    } else {
        h.render_width = h.width;
        h.render_height = h.height;
    }
}

fn frameSizeWithRefs(st: *const State, h: *Header, r: *bits.Reader) Error!void {
    var found = false;
    for (h.ref_frame_idx) |k| {
        if (try f(r, 1) == 1) {
            const sl = st.slots[k].?;
            h.width = sl.width;
            h.height = sl.height;
            found = true;
            break;
        }
    }
    if (!found) try frameSize(h, r);
    try renderSize(h, r);
    // §7.2.5: at least one reference within 2× smaller and 16× larger.
    for (h.ref_frame_idx) |k| {
        const sl = st.slots[k].?;
        const w: u32 = h.width;
        const ht: u32 = h.height;
        if (2 * w >= sl.width and 2 * ht >= sl.height and w <= 16 * @as(u32, sl.width) and ht <= 16 * @as(u32, sl.height)) return;
    }
    return error.Malformed;
}

fn computeImageSize(st: *State, h: *Header) void {
    const size: [2]u16 = .{ h.width, h.height };
    const same = if (st.last_size) |l| l[0] == size[0] and l[1] == size[1] else false;
    h.size_changed = !same;
    h.use_prev_frame_mvs = same and st.last_show and !h.error_resilient and !h.isIntra();
    st.last_size = size;
    st.last_show = h.show_frame;
}

fn loopFilterParams(st: *State, h: *Header, r: *bits.Reader) Error!void {
    h.loop_filter_level = @intCast(try f(r, 6));
    h.loop_filter_sharpness = @intCast(try f(r, 3));
    st.loop_filter_delta_enabled = try f(r, 1) == 1;
    if (st.loop_filter_delta_enabled and try f(r, 1) == 1) {
        for (&st.loop_filter_ref_deltas) |*d| if (try f(r, 1) == 1) {
            d.* = @intCast(try s(r, 6));
        };
        for (&st.loop_filter_mode_deltas) |*d| if (try f(r, 1) == 1) {
            d.* = @intCast(try s(r, 6));
        };
    }
    h.loop_filter_delta_enabled = st.loop_filter_delta_enabled;
    h.loop_filter_ref_deltas = st.loop_filter_ref_deltas;
    h.loop_filter_mode_deltas = st.loop_filter_mode_deltas;
}

fn deltaQ(r: *bits.Reader) Error!i8 {
    return if (try f(r, 1) == 1) @intCast(try s(r, 4)) else 0;
}

fn quantizationParams(h: *Header, r: *bits.Reader) Error!void {
    h.base_q_idx = @intCast(try f(r, 8));
    h.delta_q_y_dc = try deltaQ(r);
    h.delta_q_uv_dc = try deltaQ(r);
    h.delta_q_uv_ac = try deltaQ(r);
    h.lossless = h.base_q_idx == 0 and h.delta_q_y_dc == 0 and h.delta_q_uv_dc == 0 and h.delta_q_uv_ac == 0;
}

fn readProb(r: *bits.Reader) Error!u8 {
    return if (try f(r, 1) == 1) @intCast(try f(r, 8)) else 255;
}

const feature_bits = [seg_lvl_max]u6{ 8, 6, 2, 0 };
const feature_signed = [seg_lvl_max]bool{ true, true, false, false };

fn segmentationParams(st: *State, h: *Header, r: *bits.Reader) Error!void {
    const sg = &st.segmentation;
    sg.enabled = try f(r, 1) == 1;
    sg.update_map = false;
    sg.temporal_update = false;
    if (sg.enabled) {
        sg.update_map = try f(r, 1) == 1;
        if (sg.update_map) {
            for (&sg.tree_probs) |*p| p.* = try readProb(r);
            sg.temporal_update = try f(r, 1) == 1;
            for (&sg.pred_probs) |*p| p.* = if (sg.temporal_update) try readProb(r) else 255;
        }
        if (try f(r, 1) == 1) {
            sg.abs_or_delta = try f(r, 1) == 1;
            for (0..max_segments) |i| for (0..seg_lvl_max) |j| {
                var v: i16 = 0;
                const on = try f(r, 1) == 1;
                sg.feature_enabled[i][j] = on;
                if (on) {
                    v = @intCast(try f(r, feature_bits[j]));
                    if (feature_signed[j] and try f(r, 1) == 1) {
                        if (sg.abs_or_delta) return error.Malformed; // §7.2.10
                        v = -v;
                    }
                }
                sg.feature_data[i][j] = v;
            };
        }
    }
    h.segmentation = sg.*;
}

const min_tile_width_b64 = 4;
const max_tile_width_b64 = 64;

fn tileInfo(h: *Header, r: *bits.Reader) Error!void {
    const sb_cols = h.sb64Cols();
    var min_log2: u32 = 0;
    while ((@as(u32, max_tile_width_b64) << @intCast(min_log2)) < sb_cols) min_log2 += 1;
    var max_log2: u32 = 1;
    while ((sb_cols >> @intCast(max_log2)) >= min_tile_width_b64) max_log2 += 1;
    max_log2 -= 1;
    var cols = min_log2;
    while (cols < max_log2) {
        if (try f(r, 1) == 1) cols += 1 else break;
    }
    if (cols > 6) return error.Malformed; // §7.2.11
    h.tile_cols_log2 = @intCast(cols);
    var rows: u32 = try f(r, 1);
    if (rows == 1) rows += try f(r, 1);
    h.tile_rows_log2 = @intCast(rows);
}

/// After a frame is decoded: the slots its refresh flags name take its size and format (§8.10).
pub fn refresh(st: *State, h: *const Header) void {
    if (h.show_existing_frame) return;
    const sl: Slot = .{ .width = h.width, .height = h.height, .bit_depth = h.bit_depth, .subsampling_x = h.subsampling_x, .subsampling_y = h.subsampling_y };
    for (0..8) |k| if (h.refresh_frame_flags >> @intCast(k) & 1 == 1) {
        st.slots[k] = sl;
    };
}

const testing = std.testing;
const mkv = @import("../mkv.zig");

/// Test-only: a fixture's video packets in order.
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

test "#986: every fixture's headers read as libvpx wrote them, the state carried frame to frame" {
    const Want = struct { name: []const u8, w: u16, h: u16, depth: u8, tiles: u3 = 0, lossless: bool = false, hidden: bool = false, resilient: bool = false, segments: bool = false };
    const wants = [_]Want{
        .{ .name = "intra", .w = 64, .h = 48, .depth = 8 },
        .{ .name = "motion", .w = 64, .h = 48, .depth = 8 },
        .{ .name = "odd", .w = 70, .h = 46, .depth = 8 },
        .{ .name = "altref", .w = 80, .h = 64, .depth = 8, .hidden = true },
        .{ .name = "tiles", .w = 528, .h = 64, .depth = 8, .tiles = 1 },
        .{ .name = "lossless", .w = 64, .h = 48, .depth = 8, .lossless = true },
        .{ .name = "resilient", .w = 64, .h = 48, .depth = 8, .resilient = true },
        .{ .name = "segments", .w = 64, .h = 48, .depth = 8, .segments = true },
        .{ .name = "deep", .w = 64, .h = 48, .depth = 10 },
    };
    for (wants) |w| {
        var d = try fixture(w.name);
        defer d.deinit(testing.allocator);
        var st: State = .{};
        var shown: usize = 0;
        var hidden = false;
        var segments = false;
        for (d.packets, 0..) |pk, n| {
            var buf: [max_frames][]const u8 = undefined;
            for (try frames(pk.data, &buf)) |fr| {
                const h = try parse(&st, fr);
                if (n == 0) try testing.expectEqual(FrameType.key, h.frame_type);
                if (h.show_existing_frame) {
                    shown += 1;
                    continue;
                }
                try testing.expectEqual(w.w, h.width);
                try testing.expectEqual(w.h, h.height);
                try testing.expectEqual(w.depth, h.bit_depth);
                try testing.expectEqual(w.tiles, h.tile_cols_log2);
                try testing.expectEqual(w.lossless, h.lossless);
                try testing.expectEqual(w.resilient, h.error_resilient);
                if (!h.show_frame) hidden = true;
                if (h.segmentation.enabled) segments = true;
                if (h.show_frame) shown += 1;
                refresh(&st, &h);
            }
        }
        try testing.expectEqual(w.hidden, hidden);
        try testing.expectEqual(w.segments, segments);
        // Every frame ffmpeg shows is one this shows.
        var lines = std.mem.tokenizeScalar(u8, @embedFile("../testdata/vp9/frames.txt"), '\n');
        var listed: usize = 0;
        while (lines.next()) |l| if (std.mem.startsWith(u8, l, w.name) and l[w.name.len] == ' ') {
            listed += 1;
        };
        try testing.expectEqual(listed, shown);
    }
}

test "#986: superframes split by their index; one that lies about its sizes refused; a chunk without one whole" {
    var buf: [max_frames][]const u8 = undefined;
    // Two frames of 3 and 2 bytes, one byte a size: marker 0b110, size bytes 1 (00), frames 2 (001).
    const sf = [_]u8{ 1, 2, 3, 4, 5, 0xc1, 3, 2, 0xc1 };
    const got = try frames(&sf, &buf);
    try testing.expectEqual(2, got.len);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, got[0]);
    try testing.expectEqualSlices(u8, &.{ 4, 5 }, got[1]);
    const lies = [_]u8{ 1, 2, 3, 4, 5, 0xc1, 3, 9, 0xc1 };
    try testing.expectError(error.Malformed, frames(&lies, &buf));
    // A last byte like a marker whose index's first byte isn't it: the chunk whole.
    const plain = [_]u8{ 1, 2, 3, 0xc1 };
    try testing.expectEqual(4, (try frames(&plain, &buf))[0].len);
    try testing.expectError(error.Malformed, frames("", &buf));
}

test "#986: hostile headers: a bad marker, sync code, reserved bit, an empty slot, references 32 times smaller" {
    var d = try fixture("motion");
    defer d.deinit(testing.allocator);
    var buf: [max_frames][]const u8 = undefined;
    const key = (try frames(d.packets[0].data, &buf))[0];
    const inter = (try frames(d.packets[1].data, &buf))[0];
    var st: State = .{};
    // An inter frame first: its references aren't there.
    try testing.expectError(error.Malformed, parse(&st, inter));
    var k = try testing.allocator.dupe(u8, key);
    defer testing.allocator.free(k);
    k[0] ^= 0x80; // frame_marker
    try testing.expectError(error.Malformed, parse(&st, k));
    k[0] ^= 0x80;
    k[1] ^= 0x01; // a sync byte
    try testing.expectError(error.Malformed, parse(&st, k));
    k[1] ^= 0x01;
    // A failed header leaves the state as it was.
    try testing.expectEqual(@as(?[2]u16, null), st.last_size);
    const h = try parse(&st, k);
    refresh(&st, &h);
    _ = try parse(&st, inter);
    // References 32 times the frame's size: no reference within 16×.
    for (&st.slots) |*sl| sl.*.?.width = 64 * 32;
    try testing.expectError(error.Malformed, parse(&st, inter));
}

test "#986: every prefix and byte flips of headers fail cleanly or read" {
    var d = try fixture("altref");
    defer d.deinit(testing.allocator);
    var buf: [max_frames][]const u8 = undefined;
    var st: State = .{};
    for (d.packets) |pk| {
        const got = frames(pk.data, &buf) catch continue;
        for (got) |fr| {
            for (0..@min(fr.len, 64)) |n| {
                var c = st;
                _ = parse(&c, fr[0..n]) catch {};
            }
            var copy: [64]u8 = undefined;
            const m: usize = @min(fr.len, copy.len);
            for (0..m * 8) |bit| {
                @memcpy(copy[0..m], fr[0..m]);
                copy[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
                var c = st;
                _ = parse(&c, copy[0..m]) catch {};
            }
            const h = parse(&st, fr) catch continue;
            refresh(&st, &h);
        }
    }
}
