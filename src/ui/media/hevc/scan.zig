// SPDX-License-Identifier: MIT

//! HEVC's scan orders (Rec. ITU-T H.265 §6.5.3 to §6.5.5): up-right
//! diagonal, horizontal and vertical, of 2×2, 4×4 and 8×8 blocks, as
//! (x, y) pairs: a transform block's sub-blocks, a sub-block's
//! coefficients, a scaling list's entries.

pub const Pos = struct { x: u8, y: u8 };

/// `Scan.diag`, `.horizontal`, `.vertical`: scanIdx 0, 1, 2.
pub const Kind = enum(u2) { diag = 0, horizontal = 1, vertical = 2 };

fn diagonal(comptime n: usize) [n * n]Pos {
    var out: [n * n]Pos = undefined;
    var i: usize = 0;
    var x: isize = 0;
    var y: isize = 0;
    while (i < n * n) {
        while (y >= 0) {
            if (x < n and y < n) {
                out[i] = .{ .x = @intCast(x), .y = @intCast(y) };
                i += 1;
            }
            y -= 1;
            x += 1;
        }
        y = x;
        x = 0;
    }
    return out;
}

fn rows(comptime n: usize, comptime across: bool) [n * n]Pos {
    var out: [n * n]Pos = undefined;
    for (0..n * n) |i| out[i] = if (across) .{ .x = i % n, .y = i / n } else .{ .x = i / n, .y = i % n };
    return out;
}

fn orders(comptime n: usize) [3][n * n]Pos {
    @setEvalBranchQuota(100_000);
    return .{ diagonal(n), rows(n, true), rows(n, false) };
}

/// ScanOrder[1] (2×2: an 8×8 block's sub-blocks), [2] (4×4), [3] (8×8), by `Kind`.
pub const s2 = orders(2);
pub const s4 = orders(4);
pub const s8 = orders(8);

/// A transform block's sub-block scan, by its log2 size (2 to 5) less 2.
pub fn subBlocks(log2_size: u3, kind: Kind) []const Pos {
    return switch (log2_size) {
        2 => &[_]Pos{.{ .x = 0, .y = 0 }},
        3 => &s2[@backingInt(kind)],
        4 => &s4[@backingInt(kind)],
        else => &s8[@backingInt(kind)],
    };
}

test "#977: the up-right diagonal scan goes up each anti-diagonal from its bottom left" {
    const std = @import("std");
    try std.testing.expectEqual(Pos{ .x = 0, .y = 1 }, s4[0][1]);
    try std.testing.expectEqual(Pos{ .x = 1, .y = 0 }, s4[0][2]);
    try std.testing.expectEqual(Pos{ .x = 0, .y = 2 }, s4[0][3]);
    try std.testing.expectEqual(Pos{ .x = 3, .y = 3 }, s4[0][15]);
    try std.testing.expectEqual(Pos{ .x = 1, .y = 0 }, s4[1][1]);
    try std.testing.expectEqual(Pos{ .x = 0, .y = 1 }, s4[2][1]);
}
