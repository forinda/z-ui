// SPDX-License-Identifier: MIT

//! VP9's backward probability adaptation (VP9 Bitstream & Decoding Process Specification v0.6 §8.4): at a
//! frame's end each probability is moved from the frame context it started from toward what the frame's
//! counts (§8.3) say, by at most a factor that grows with how often it was read (`merge_prob`), tree by tree
//! (`merge_probs`). Coefficients by §8.4.3, the rest by §8.4.4 (inter frames only).

const std = @import("std");
const probs = @import("probs.zig");
const tile = @import("tile.zig");

const count_sat = 20;
const max_update_factor = 128;

/// §8.4.1.
fn mergeProb(pre: u8, ct0: u64, ct1: u64, sat: u64, max_update: u64) u8 {
    const den = ct0 + ct1;
    const prob: u64 = if (den == 0) 128 else std.math.clamp((ct0 * 256 + (den >> 1)) / den, 1, 255);
    const count = @min(den, sat);
    const factor = max_update * count / sat;
    return @intCast((@as(u64, pre) * (256 - factor) + prob * factor + 128) >> 8);
}

/// §8.4.2: returns how many times the subtree at `i` was decoded.
fn mergeProbs(tree: []const i8, i: usize, p: []u8, counts: []const u32, sat: u64, max_update: u64) u64 {
    const s = tree[i];
    const left: u64 = if (s <= 0) counts[@intCast(-s)] else mergeProbs(tree, @intCast(s), p, counts, sat, max_update);
    const r = tree[i + 1];
    const right: u64 = if (r <= 0) counts[@intCast(-r)] else mergeProbs(tree, @intCast(r), p, counts, sat, max_update);
    p[i >> 1] = mergeProb(p[i >> 1], left, right, sat, max_update);
    return left + right;
}

fn adaptProbs(tree: []const i8, p: []u8, counts: []const u32) void {
    _ = mergeProbs(tree, 0, p, counts, count_sat, max_update_factor);
}

fn adaptProb(prob: *u8, counts: [2]u32) void {
    prob.* = mergeProb(prob.*, counts[0], counts[1], count_sat, max_update_factor);
}

const small_token_tree = [6]i8{ 0, 0, 0, 4, -1, -2 };
const binary_tree = [2]i8{ 0, -1 };

/// §8.4.3: `p`'s coefficient probabilities (loaded from the frame's context) moved by `c`.
pub fn coefs(p: *probs.Probs, c: *const tile.Counts, frame_intra: bool, last_was_key: bool) void {
    const factor: u64 = if (frame_intra) 112 else if (last_was_key) 128 else 112;
    for (0..4) |t| for (0..2) |i| for (0..2) |j| for (0..6) |k| for (0..@as(usize, if (k == 0) 3 else 6)) |l| {
        const q = &p.coef[t][i][j][k][l];
        _ = mergeProbs(&small_token_tree, 2, q, &c.token[t][i][j][k][l], 24, factor);
        _ = mergeProbs(&binary_tree, 0, q, &c.more_coefs[t][i][j][k][l], 24, factor);
    };
}

/// §8.4.4: the rest of `p` (its transform and skip probabilities loaded from the frame's context too).
pub fn nonCoefs(p: *probs.Probs, c: *const tile.Counts, switchable: bool, tx_select: bool, allow_hp: bool) void {
    for (&p.is_inter, c.is_inter) |*q, n| adaptProb(q, n);
    for (&p.comp_mode, c.comp_mode) |*q, n| adaptProb(q, n);
    for (&p.comp_ref, c.comp_ref) |*q, n| adaptProb(q, n);
    for (&p.single_ref, c.single_ref) |*row, n| for (row, n) |*q, m| adaptProb(q, m);
    for (&p.inter_mode, &c.inter_mode) |*q, *n| adaptProbs(&tile.inter_mode_tree, q, n);
    for (&p.y_mode, &c.intra_mode) |*q, *n| adaptProbs(&tile.intra_mode_tree, q, n);
    for (&p.uv_mode, &c.uv_mode) |*q, *n| adaptProbs(&tile.intra_mode_tree, q, n);
    for (&p.partition, &c.partition) |*q, *n| adaptProbs(&tile.partition_tree, q, n);
    for (&p.skip, c.skip) |*q, n| adaptProb(q, n);
    if (switchable) for (&p.interp_filter, &c.interp_filter) |*q, *n| adaptProbs(&tile.interp_filter_tree, q, n);
    if (tx_select) for (0..2) |i| {
        adaptProbs(&tile.tx_size_8_tree, &p.tx[1][i], &c.tx[1][i]);
        adaptProbs(&tile.tx_size_16_tree, &p.tx[2][i], &c.tx[2][i]);
        adaptProbs(&tile.tx_size_32_tree, &p.tx[3][i], &c.tx[3][i]);
    };
    adaptProbs(&tile.mv_joint_tree, &p.mv_joint, &c.mv_joint);
    for (0..2) |i| {
        adaptProb(&p.mv_sign[i], c.mv_sign[i]);
        adaptProbs(&tile.mv_class_tree, &p.mv_class[i], &c.mv_class[i]);
        adaptProb(&p.mv_class0_bit[i], c.mv_class0_bit[i]);
        for (0..10) |j| adaptProb(&p.mv_bits[i][j], c.mv_bits[i][j]);
        for (0..2) |j| adaptProbs(&tile.mv_fr_tree, &p.mv_class0_fr[i][j], &c.mv_class0_fr[i][j]);
        adaptProbs(&tile.mv_fr_tree, &p.mv_fr[i], &c.mv_fr[i]);
        if (allow_hp) {
            adaptProb(&p.mv_class0_hp[i], c.mv_class0_hp[i]);
            adaptProb(&p.mv_hp[i], c.mv_hp[i]);
        }
    }
}

const testing = std.testing;

test "#986: merge_prob: unread keeps the old; read often moves at most the factor, toward the counts" {
    try testing.expectEqual(200, mergeProb(200, 0, 0, 20, 128));
    // Saturated: halfway (factor 128) between 200 and 256·10/20 = 128.
    try testing.expectEqual(164, mergeProb(200, 10, 10, 20, 128));
    // libvpx's count_to_update_factor[3] is 19: (200·237 + 255·19 + 128) >> 8.
    try testing.expectEqual(@as(u8, @intCast((200 * 237 + 255 * 19 + 128) >> 8)), mergeProb(200, 3, 0, 20, 128));
    // Never 0 or 256.
    try testing.expect(mergeProb(1, 0, 1000, 20, 128) >= 1);
    try testing.expect(mergeProb(255, 1000, 0, 20, 128) <= 255);
}

test "#986: merge_probs walks a tree: each node from its subtrees' counts" {
    // tx_size_32_tree: node 0 is 4×4 against the rest, node 1 8×8 against 16 and 32, node 2 16 against 32.
    var p = [3]u8{ 128, 128, 128 };
    const counts = [4]u32{ 0, 0, 30, 0 };
    try testing.expectEqual(30, mergeProbs(&tile.tx_size_32_tree, 0, &p, &counts, 20, 128));
    try testing.expect(p[0] < 128 and p[1] < 128 and p[2] > 128);
}
