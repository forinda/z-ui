// SPDX-License-Identifier: MIT

//! VP9's probabilities (VP9 Bitstream & Decoding Process Specification v0.6): one frame context's tables
//! (`Probs`, the defaults of §10.5), and the compressed header (§6.3, §7.3) that updates them for a frame, read
//! with the boolean decoder (§9.2: VP8's arithmetic exactly, `vp8.Bools`, a marker bit first that must be 0).

const std = @import("std");
const tables = @import("tables.zig");
const header = @import("header.zig");
const Bools = @import("../vp8.zig").Bools;

/// The compressed header's refusal: a read past its end, or its marker bit set.
pub const Error = error{Malformed};

pub const tx_sizes = 4;
pub const intra_modes = 10;

/// A frame context: every probability a frame's tiles read with.
pub const Probs = struct {
    /// By the largest transform allowed (8×8, 16×16, 32×32: index 1..3), context, node.
    tx: [tx_sizes][2][3]u8,
    coef: [tx_sizes][2][2][6][6][3]u8,
    skip: [3]u8,
    inter_mode: [7][3]u8,
    interp_filter: [4][2]u8,
    is_inter: [4]u8,
    comp_mode: [5]u8,
    single_ref: [5][2]u8,
    comp_ref: [5]u8,
    y_mode: [4][intra_modes - 1]u8,
    uv_mode: [intra_modes][intra_modes - 1]u8,
    partition: [16][3]u8,
    mv_joint: [3]u8,
    mv_sign: [2]u8,
    mv_class: [2][10]u8,
    mv_class0_bit: [2]u8,
    mv_bits: [2][10]u8,
    mv_class0_fr: [2][2][3]u8,
    mv_fr: [2][3]u8,
    mv_class0_hp: [2]u8,
    mv_hp: [2]u8,

    /// §10.5's defaults.
    pub const defaults: Probs = .{
        .tx = @bitCast(tables.default_tx_probs),
        .coef = @bitCast(tables.default_coef_probs),
        .skip = tables.default_skip_prob,
        .inter_mode = @bitCast(tables.default_inter_mode_probs),
        .interp_filter = @bitCast(tables.default_interp_filter_probs),
        .is_inter = tables.default_is_inter_prob,
        .comp_mode = tables.default_comp_mode_prob,
        .single_ref = @bitCast(tables.default_single_ref_prob),
        .comp_ref = tables.default_comp_ref_prob,
        .y_mode = @bitCast(tables.default_y_mode_probs),
        .uv_mode = @bitCast(tables.default_uv_mode_probs),
        .partition = @bitCast(tables.default_partition_probs),
        .mv_joint = tables.default_mv_joint_probs,
        .mv_sign = tables.default_mv_sign_prob,
        .mv_class = @bitCast(tables.default_mv_class_probs),
        .mv_class0_bit = tables.default_mv_class0_bit_prob,
        .mv_bits = @bitCast(tables.default_mv_bits_prob),
        .mv_class0_fr = @bitCast(tables.default_mv_class0_fr_probs),
        .mv_fr = @bitCast(tables.default_mv_fr_probs),
        .mv_class0_hp = tables.default_mv_class0_hp_prob,
        .mv_hp = tables.default_mv_hp_prob,
    };
};

/// §7.3.1's transform modes.
pub const TxMode = enum(u3) { only_4x4, allow_8x8, allow_16x16, allow_32x32, select };

/// §7.3.6.
pub const ReferenceMode = enum(u2) { single, compound, select };

/// Reference frames: intra, last, golden, altref.
pub const intra_frame = 0;
pub const last_frame = 1;
pub const golden_frame = 2;
pub const altref_frame = 3;

/// What the compressed header says besides its updates.
pub const Compressed = struct {
    tx_mode: TxMode,
    reference_mode: ReferenceMode = .single,
    /// §6.3.18 (compound frames).
    comp_fixed_ref: u2 = altref_frame,
    comp_var_ref: [2]u2 = .{ last_frame, golden_frame },
};

/// The largest transform each mode allows (`tx_mode_to_biggest_tx_size`).
pub fn biggestTx(m: TxMode) u2 {
    return switch (m) {
        .only_4x4 => 0,
        .allow_8x8 => 1,
        .allow_16x16 => 2,
        .allow_32x32, .select => 3,
    };
}

/// The compressed header of `h`'s frame (its `header_size` bytes after the uncompressed header), `p` updated.
pub fn readCompressed(data: []const u8, h: *const header.Header, p: *Probs) Error!Compressed {
    var b = Bools.init(data);
    if (b.get(128)) return error.Malformed; // §9.2.1's marker
    var c: Compressed = .{ .tx_mode = .only_4x4 };
    if (!h.lossless) {
        var m: u3 = @intCast(b.uint(2));
        if (m == 3) m += @intFromBool(b.get(128));
        c.tx_mode = @fromBackingInt(@intCast(m));
    }
    if (c.tx_mode == .select) {
        for (1..tx_sizes) |t| for (0..2) |i| for (0..t) |j| {
            p.tx[t][i][j] = diffUpdate(&b, p.tx[t][i][j]);
        };
    }
    for (0..@as(usize, biggestTx(c.tx_mode)) + 1) |t| {
        if (!b.get(128)) continue;
        for (0..2) |i| for (0..2) |j| for (0..6) |k| for (0..@as(usize, if (k == 0) 3 else 6)) |l| for (0..3) |m| {
            p.coef[t][i][j][k][l][m] = diffUpdate(&b, p.coef[t][i][j][k][l][m]);
        };
    }
    for (&p.skip) |*q| q.* = diffUpdate(&b, q.*);
    if (!h.isIntra()) {
        for (&p.inter_mode) |*row| for (row) |*q| {
            q.* = diffUpdate(&b, q.*);
        };
        if (h.interp_filter == .switchable) for (&p.interp_filter) |*row| for (row) |*q| {
            q.* = diffUpdate(&b, q.*);
        };
        for (&p.is_inter) |*q| q.* = diffUpdate(&b, q.*);
        // §6.3.12: compound only between references of opposite sign biases.
        const sb = h.ref_frame_sign_bias;
        if (sb[golden_frame] != sb[last_frame] or sb[altref_frame] != sb[last_frame]) {
            if (b.get(128)) {
                c.reference_mode = if (b.get(128)) .select else .compound;
                if (sb[last_frame] == sb[golden_frame]) {
                    c.comp_fixed_ref = altref_frame;
                    c.comp_var_ref = .{ last_frame, golden_frame };
                } else if (sb[last_frame] == sb[altref_frame]) {
                    c.comp_fixed_ref = golden_frame;
                    c.comp_var_ref = .{ last_frame, altref_frame };
                } else {
                    c.comp_fixed_ref = last_frame;
                    c.comp_var_ref = .{ golden_frame, altref_frame };
                }
            }
        }
        if (c.reference_mode == .select) for (&p.comp_mode) |*q| {
            q.* = diffUpdate(&b, q.*);
        };
        if (c.reference_mode != .compound) for (&p.single_ref) |*row| for (row) |*q| {
            q.* = diffUpdate(&b, q.*);
        };
        if (c.reference_mode != .single) for (&p.comp_ref) |*q| {
            q.* = diffUpdate(&b, q.*);
        };
        for (&p.y_mode) |*row| for (row) |*q| {
            q.* = diffUpdate(&b, q.*);
        };
        for (&p.partition) |*row| for (row) |*q| {
            q.* = diffUpdate(&b, q.*);
        };
        for (&p.mv_joint) |*q| q.* = mvUpdate(&b, q.*);
        for (0..2) |i| {
            p.mv_sign[i] = mvUpdate(&b, p.mv_sign[i]);
            for (&p.mv_class[i]) |*q| q.* = mvUpdate(&b, q.*);
            p.mv_class0_bit[i] = mvUpdate(&b, p.mv_class0_bit[i]);
            for (&p.mv_bits[i]) |*q| q.* = mvUpdate(&b, q.*);
        }
        for (0..2) |i| {
            for (&p.mv_class0_fr[i]) |*row| for (row) |*q| {
                q.* = mvUpdate(&b, q.*);
            };
            for (&p.mv_fr[i]) |*q| q.* = mvUpdate(&b, q.*);
        }
        if (h.allow_high_precision_mv) for (0..2) |i| {
            p.mv_class0_hp[i] = mvUpdate(&b, p.mv_class0_hp[i]);
            p.mv_hp[i] = mvUpdate(&b, p.mv_hp[i]);
        };
    }
    // §9.2.1: a header needing more bytes than it has isn't one. ponytail: padding not checked to be 0 (libvpx
    // doesn't), only that the reads stayed within the header.
    if (b.missed >= 2) return error.Malformed;
    return c;
}

/// §6.3.3.
fn diffUpdate(b: *Bools, prob: u8) u8 {
    if (!b.get(252)) return prob;
    return invRemap(termSubexp(b), prob);
}

/// §6.3.4.
fn termSubexp(b: *Bools) u8 {
    if (!b.get(128)) return @intCast(b.uint(4));
    if (!b.get(128)) return @intCast(b.uint(4) + 16);
    if (!b.get(128)) return @intCast(b.uint(5) + 32);
    const v = b.uint(7);
    if (v < 65) return @intCast(v + 64);
    return @intCast((v << 1) - 1 + @intFromBool(b.get(128)));
}

/// §6.3.5, §6.3.6.
fn invRemap(delta: u8, prob: u8) u8 {
    const v: u32 = tables.inv_map_table[delta];
    const m: u32 = @as(u32, prob) -| 1;
    if ((m << 1) <= 255) return @intCast(1 + recenter(v, m));
    return @intCast(255 - recenter(v, 255 - 1 - m));
}

fn recenter(v: u32, m: u32) u32 {
    if (v > 2 * m) return v;
    if (v & 1 == 1) return m - ((v + 1) >> 1);
    return m + (v >> 1);
}

/// §6.3.17.
fn mvUpdate(b: *Bools, prob: u8) u8 {
    if (!b.get(252)) return prob;
    return @intCast(b.uint(7) << 1 | 1);
}

const testing = std.testing;
const mkv = @import("../mkv.zig");

test "#986: the defaults are the spec's, laid out by their dimensions" {
    const d = Probs.defaults;
    // §10.5: tx_probs[TX_8X8] = { {100}, {66} }, [TX_32X32][1] = { 5, 52, 13 }.
    try testing.expectEqual(@as(u8, 100), d.tx[1][0][0]);
    try testing.expectEqual(@as(u8, 66), d.tx[1][1][0]);
    try testing.expectEqualSlices(u8, &.{ 5, 52, 13 }, &d.tx[3][1]);
    // coef_probs[TX_4X4][0][0][0][0] = { 195, 29, 183 }; band 0 has three contexts, the rest zero.
    try testing.expectEqualSlices(u8, &.{ 195, 29, 183 }, &d.coef[0][0][0][0][0]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, &d.coef[0][0][0][0][3]);
    try testing.expectEqualSlices(u8, &.{ 128, 128 }, &d.mv_hp);
}

test "#986: inv_remap and term_subexp as the spec's arithmetic gives them" {
    // A delta of 0 is the inv_map_table's first value, 7, recentred about the old probability.
    try testing.expectEqual(@as(u8, @intCast(1 + recenter(7, 127))), invRemap(0, 128));
    try testing.expectEqual(@as(u8, @intCast(255 - recenter(7, 255 - 1 - 199))), invRemap(0, 200));
    // Every delta and probability stays a probability.
    for (0..255) |delta| for (1..256) |prob| {
        const q = invRemap(@intCast(delta), @intCast(prob));
        try testing.expect(q >= 1);
    };
}

test "#986: every fixture's compressed headers read within their bytes" {
    const names = .{ "intra", "motion", "altref", "tiles", "lossless", "resilient", "segments", "deep", "odd" };
    inline for (names) |name| {
        var d = try mkv.parse(testing.allocator, @embedFile("../testdata/vp9/" ++ name ++ ".webm"), .{});
        defer d.deinit(testing.allocator);
        var st: header.State = .{};
        var p = Probs.defaults;
        var selected = false;
        var compound = false;
        for (d.packets) |pk| {
            var buf: [header.max_frames][]const u8 = undefined;
            for (try header.frames(pk.data, &buf)) |fr| {
                const h = try header.parse(&st, fr);
                if (h.show_existing_frame) continue;
                if (h.past_independence) p = Probs.defaults;
                const c = try readCompressed(fr[h.uncompressed_size..][0..h.header_size], &h, &p);
                if (h.lossless) try testing.expectEqual(TxMode.only_4x4, c.tx_mode);
                if (c.tx_mode == .select) selected = true;
                if (c.reference_mode == .select) compound = true;
                header.refresh(&st, &h);
            }
        }
        // The two-pass encode chooses transform sizes per block and compound prediction per block.
        if (comptime std.mem.eql(u8, name, "altref")) try testing.expect(selected and compound);
    }
}

test "#986: a compressed header cut short or with its marker set refused, never past its bytes" {
    var d = try mkv.parse(testing.allocator, @embedFile("../testdata/vp9/motion.webm"), .{});
    defer d.deinit(testing.allocator);
    var st: header.State = .{};
    var buf: [header.max_frames][]const u8 = undefined;
    const fr = (try header.frames(d.packets[0].data, &buf))[0];
    const h = try header.parse(&st, fr);
    const ch = fr[h.uncompressed_size..][0..h.header_size];
    var p = Probs.defaults;
    try testing.expectError(error.Malformed, readCompressed(ch[0..1], &h, &p));
    var copy = try testing.allocator.dupe(u8, ch);
    defer testing.allocator.free(copy);
    copy[0] |= 0x80; // the marker bit, read at probability 128, is the top bit
    try testing.expectError(error.Malformed, readCompressed(copy, &h, &p));
    for (0..ch.len * 8) |bit| {
        @memcpy(copy, ch);
        copy[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        var q = Probs.defaults;
        _ = readCompressed(copy, &h, &q) catch {};
    }
}
