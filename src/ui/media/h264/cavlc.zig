// SPDX-License-Identifier: MIT

//! H.264's CAVLC residual blocks (Rec. ITU-T H.264 §7.3.5.3.2, §9.2):
//! coeff_token by nC (Table 9-5), trailing ones' signs, levels with their
//! adaptive suffix length (§9.2.2.1), total_zeros (Tables 9-7 to 9-9) and
//! run_before (Table 9-10), into a block's coefficients in scan order.
//! The tables are the Recommendation's codes as written.
//!
//! Untrusted input: a code not in a table, more coefficients or zeros than
//! the block holds, or a level prefix past 32 is `Malformed`.

const std = @import("std");
const bits = @import("bits.zig");

const Error = bits.Error;
const Reader = bits.Reader;

pub const Code = struct { bits: []const u8, t1: u8 = 0, tc: u8 = 0 };

/// coeff_token (Table 9-5): per nC column (0 ≤ nC < 2, 2 ≤ nC < 4, 4 ≤ nC < 8, 8 ≤ nC, nC = −1), each code and its TrailingOnes, TotalCoeff.
pub const coeff_token = [5][]const Code{
    &.{ .{ .bits = "1", .t1 = 0, .tc = 0 }, .{ .bits = "01", .t1 = 1, .tc = 1 }, .{ .bits = "001", .t1 = 2, .tc = 2 }, .{ .bits = "00011", .t1 = 3, .tc = 3 }, .{ .bits = "000011", .t1 = 3, .tc = 4 }, .{ .bits = "000100", .t1 = 1, .tc = 2 }, .{ .bits = "000101", .t1 = 0, .tc = 1 }, .{ .bits = "0000100", .t1 = 3, .tc = 5 }, .{ .bits = "0000101", .t1 = 2, .tc = 3 }, .{ .bits = "00000100", .t1 = 3, .tc = 6 }, .{ .bits = "00000101", .t1 = 2, .tc = 4 }, .{ .bits = "00000110", .t1 = 1, .tc = 3 }, .{ .bits = "00000111", .t1 = 0, .tc = 2 }, .{ .bits = "000000100", .t1 = 3, .tc = 7 }, .{ .bits = "000000101", .t1 = 2, .tc = 5 }, .{ .bits = "000000110", .t1 = 1, .tc = 4 }, .{ .bits = "000000111", .t1 = 0, .tc = 3 }, .{ .bits = "0000000100", .t1 = 3, .tc = 8 }, .{ .bits = "0000000101", .t1 = 2, .tc = 6 }, .{ .bits = "0000000110", .t1 = 1, .tc = 5 }, .{ .bits = "0000000111", .t1 = 0, .tc = 4 }, .{ .bits = "00000000100", .t1 = 3, .tc = 9 }, .{ .bits = "00000000101", .t1 = 2, .tc = 7 }, .{ .bits = "00000000110", .t1 = 1, .tc = 6 }, .{ .bits = "00000000111", .t1 = 0, .tc = 5 }, .{ .bits = "0000000001000", .t1 = 0, .tc = 8 }, .{ .bits = "0000000001001", .t1 = 2, .tc = 9 }, .{ .bits = "0000000001010", .t1 = 1, .tc = 8 }, .{ .bits = "0000000001011", .t1 = 0, .tc = 7 }, .{ .bits = "0000000001100", .t1 = 3, .tc = 10 }, .{ .bits = "0000000001101", .t1 = 2, .tc = 8 }, .{ .bits = "0000000001110", .t1 = 1, .tc = 7 }, .{ .bits = "0000000001111", .t1 = 0, .tc = 6 }, .{ .bits = "00000000001000", .t1 = 3, .tc = 12 }, .{ .bits = "00000000001001", .t1 = 2, .tc = 11 }, .{ .bits = "00000000001010", .t1 = 1, .tc = 10 }, .{ .bits = "00000000001011", .t1 = 0, .tc = 10 }, .{ .bits = "00000000001100", .t1 = 3, .tc = 11 }, .{ .bits = "00000000001101", .t1 = 2, .tc = 10 }, .{ .bits = "00000000001110", .t1 = 1, .tc = 9 }, .{ .bits = "00000000001111", .t1 = 0, .tc = 9 }, .{ .bits = "000000000000001", .t1 = 1, .tc = 13 }, .{ .bits = "000000000001000", .t1 = 3, .tc = 14 }, .{ .bits = "000000000001001", .t1 = 2, .tc = 13 }, .{ .bits = "000000000001010", .t1 = 1, .tc = 12 }, .{ .bits = "000000000001011", .t1 = 0, .tc = 12 }, .{ .bits = "000000000001100", .t1 = 3, .tc = 13 }, .{ .bits = "000000000001101", .t1 = 2, .tc = 12 }, .{ .bits = "000000000001110", .t1 = 1, .tc = 11 }, .{ .bits = "000000000001111", .t1 = 0, .tc = 11 }, .{ .bits = "0000000000000100", .t1 = 0, .tc = 16 }, .{ .bits = "0000000000000101", .t1 = 2, .tc = 16 }, .{ .bits = "0000000000000110", .t1 = 1, .tc = 16 }, .{ .bits = "0000000000000111", .t1 = 0, .tc = 15 }, .{ .bits = "0000000000001000", .t1 = 3, .tc = 16 }, .{ .bits = "0000000000001001", .t1 = 2, .tc = 15 }, .{ .bits = "0000000000001010", .t1 = 1, .tc = 15 }, .{ .bits = "0000000000001011", .t1 = 0, .tc = 14 }, .{ .bits = "0000000000001100", .t1 = 3, .tc = 15 }, .{ .bits = "0000000000001101", .t1 = 2, .tc = 14 }, .{ .bits = "0000000000001110", .t1 = 1, .tc = 14 }, .{ .bits = "0000000000001111", .t1 = 0, .tc = 13 } },
    &.{ .{ .bits = "10", .t1 = 1, .tc = 1 }, .{ .bits = "11", .t1 = 0, .tc = 0 }, .{ .bits = "011", .t1 = 2, .tc = 2 }, .{ .bits = "0100", .t1 = 3, .tc = 4 }, .{ .bits = "0101", .t1 = 3, .tc = 3 }, .{ .bits = "00110", .t1 = 3, .tc = 5 }, .{ .bits = "00111", .t1 = 1, .tc = 2 }, .{ .bits = "000100", .t1 = 3, .tc = 7 }, .{ .bits = "000101", .t1 = 2, .tc = 4 }, .{ .bits = "000110", .t1 = 1, .tc = 4 }, .{ .bits = "000111", .t1 = 0, .tc = 2 }, .{ .bits = "001000", .t1 = 3, .tc = 6 }, .{ .bits = "001001", .t1 = 2, .tc = 3 }, .{ .bits = "001010", .t1 = 1, .tc = 3 }, .{ .bits = "001011", .t1 = 0, .tc = 1 }, .{ .bits = "0000100", .t1 = 3, .tc = 8 }, .{ .bits = "0000101", .t1 = 2, .tc = 5 }, .{ .bits = "0000110", .t1 = 1, .tc = 5 }, .{ .bits = "0000111", .t1 = 0, .tc = 3 }, .{ .bits = "00000100", .t1 = 0, .tc = 5 }, .{ .bits = "00000101", .t1 = 2, .tc = 6 }, .{ .bits = "00000110", .t1 = 1, .tc = 6 }, .{ .bits = "00000111", .t1 = 0, .tc = 4 }, .{ .bits = "000000100", .t1 = 3, .tc = 9 }, .{ .bits = "000000101", .t1 = 2, .tc = 7 }, .{ .bits = "000000110", .t1 = 1, .tc = 7 }, .{ .bits = "000000111", .t1 = 0, .tc = 6 }, .{ .bits = "00000001000", .t1 = 3, .tc = 11 }, .{ .bits = "00000001001", .t1 = 2, .tc = 9 }, .{ .bits = "00000001010", .t1 = 1, .tc = 9 }, .{ .bits = "00000001011", .t1 = 0, .tc = 8 }, .{ .bits = "00000001100", .t1 = 3, .tc = 10 }, .{ .bits = "00000001101", .t1 = 2, .tc = 8 }, .{ .bits = "00000001110", .t1 = 1, .tc = 8 }, .{ .bits = "00000001111", .t1 = 0, .tc = 7 }, .{ .bits = "000000001000", .t1 = 0, .tc = 11 }, .{ .bits = "000000001001", .t1 = 2, .tc = 11 }, .{ .bits = "000000001010", .t1 = 1, .tc = 11 }, .{ .bits = "000000001011", .t1 = 0, .tc = 10 }, .{ .bits = "000000001100", .t1 = 3, .tc = 12 }, .{ .bits = "000000001101", .t1 = 2, .tc = 10 }, .{ .bits = "000000001110", .t1 = 1, .tc = 10 }, .{ .bits = "000000001111", .t1 = 0, .tc = 9 }, .{ .bits = "0000000000001", .t1 = 3, .tc = 15 }, .{ .bits = "0000000000110", .t1 = 2, .tc = 14 }, .{ .bits = "0000000000111", .t1 = 0, .tc = 14 }, .{ .bits = "0000000001000", .t1 = 3, .tc = 14 }, .{ .bits = "0000000001001", .t1 = 2, .tc = 13 }, .{ .bits = "0000000001010", .t1 = 1, .tc = 13 }, .{ .bits = "0000000001011", .t1 = 0, .tc = 13 }, .{ .bits = "0000000001100", .t1 = 3, .tc = 13 }, .{ .bits = "0000000001101", .t1 = 2, .tc = 12 }, .{ .bits = "0000000001110", .t1 = 1, .tc = 12 }, .{ .bits = "0000000001111", .t1 = 0, .tc = 12 }, .{ .bits = "00000000000100", .t1 = 3, .tc = 16 }, .{ .bits = "00000000000101", .t1 = 2, .tc = 16 }, .{ .bits = "00000000000110", .t1 = 1, .tc = 16 }, .{ .bits = "00000000000111", .t1 = 0, .tc = 16 }, .{ .bits = "00000000001000", .t1 = 1, .tc = 15 }, .{ .bits = "00000000001001", .t1 = 0, .tc = 15 }, .{ .bits = "00000000001010", .t1 = 2, .tc = 15 }, .{ .bits = "00000000001011", .t1 = 1, .tc = 14 } },
    &.{ .{ .bits = "1000", .t1 = 3, .tc = 7 }, .{ .bits = "1001", .t1 = 3, .tc = 6 }, .{ .bits = "1010", .t1 = 3, .tc = 5 }, .{ .bits = "1011", .t1 = 3, .tc = 4 }, .{ .bits = "1100", .t1 = 3, .tc = 3 }, .{ .bits = "1101", .t1 = 2, .tc = 2 }, .{ .bits = "1110", .t1 = 1, .tc = 1 }, .{ .bits = "1111", .t1 = 0, .tc = 0 }, .{ .bits = "01000", .t1 = 1, .tc = 5 }, .{ .bits = "01001", .t1 = 2, .tc = 5 }, .{ .bits = "01010", .t1 = 1, .tc = 4 }, .{ .bits = "01011", .t1 = 2, .tc = 4 }, .{ .bits = "01100", .t1 = 1, .tc = 3 }, .{ .bits = "01101", .t1 = 3, .tc = 8 }, .{ .bits = "01110", .t1 = 2, .tc = 3 }, .{ .bits = "01111", .t1 = 1, .tc = 2 }, .{ .bits = "001000", .t1 = 0, .tc = 3 }, .{ .bits = "001001", .t1 = 2, .tc = 7 }, .{ .bits = "001010", .t1 = 1, .tc = 7 }, .{ .bits = "001011", .t1 = 0, .tc = 2 }, .{ .bits = "001100", .t1 = 3, .tc = 9 }, .{ .bits = "001101", .t1 = 2, .tc = 6 }, .{ .bits = "001110", .t1 = 1, .tc = 6 }, .{ .bits = "001111", .t1 = 0, .tc = 1 }, .{ .bits = "0001000", .t1 = 0, .tc = 7 }, .{ .bits = "0001001", .t1 = 0, .tc = 6 }, .{ .bits = "0001010", .t1 = 2, .tc = 9 }, .{ .bits = "0001011", .t1 = 0, .tc = 5 }, .{ .bits = "0001100", .t1 = 3, .tc = 10 }, .{ .bits = "0001101", .t1 = 2, .tc = 8 }, .{ .bits = "0001110", .t1 = 1, .tc = 8 }, .{ .bits = "0001111", .t1 = 0, .tc = 4 }, .{ .bits = "00001000", .t1 = 3, .tc = 12 }, .{ .bits = "00001001", .t1 = 2, .tc = 11 }, .{ .bits = "00001010", .t1 = 1, .tc = 10 }, .{ .bits = "00001011", .t1 = 0, .tc = 9 }, .{ .bits = "00001100", .t1 = 3, .tc = 11 }, .{ .bits = "00001101", .t1 = 2, .tc = 10 }, .{ .bits = "00001110", .t1 = 1, .tc = 9 }, .{ .bits = "00001111", .t1 = 0, .tc = 8 }, .{ .bits = "000000111", .t1 = 1, .tc = 13 }, .{ .bits = "000001000", .t1 = 0, .tc = 12 }, .{ .bits = "000001001", .t1 = 2, .tc = 13 }, .{ .bits = "000001010", .t1 = 1, .tc = 12 }, .{ .bits = "000001011", .t1 = 0, .tc = 11 }, .{ .bits = "000001100", .t1 = 3, .tc = 13 }, .{ .bits = "000001101", .t1 = 2, .tc = 12 }, .{ .bits = "000001110", .t1 = 1, .tc = 11 }, .{ .bits = "000001111", .t1 = 0, .tc = 10 }, .{ .bits = "0000000001", .t1 = 0, .tc = 16 }, .{ .bits = "0000000010", .t1 = 3, .tc = 16 }, .{ .bits = "0000000011", .t1 = 2, .tc = 16 }, .{ .bits = "0000000100", .t1 = 1, .tc = 16 }, .{ .bits = "0000000101", .t1 = 0, .tc = 15 }, .{ .bits = "0000000110", .t1 = 3, .tc = 15 }, .{ .bits = "0000000111", .t1 = 2, .tc = 15 }, .{ .bits = "0000001000", .t1 = 1, .tc = 15 }, .{ .bits = "0000001001", .t1 = 0, .tc = 14 }, .{ .bits = "0000001010", .t1 = 3, .tc = 14 }, .{ .bits = "0000001011", .t1 = 2, .tc = 14 }, .{ .bits = "0000001100", .t1 = 1, .tc = 14 }, .{ .bits = "0000001101", .t1 = 0, .tc = 13 } },
    &.{ .{ .bits = "000000", .t1 = 0, .tc = 1 }, .{ .bits = "000001", .t1 = 1, .tc = 1 }, .{ .bits = "000011", .t1 = 0, .tc = 0 }, .{ .bits = "000100", .t1 = 0, .tc = 2 }, .{ .bits = "000101", .t1 = 1, .tc = 2 }, .{ .bits = "000110", .t1 = 2, .tc = 2 }, .{ .bits = "001000", .t1 = 0, .tc = 3 }, .{ .bits = "001001", .t1 = 1, .tc = 3 }, .{ .bits = "001010", .t1 = 2, .tc = 3 }, .{ .bits = "001011", .t1 = 3, .tc = 3 }, .{ .bits = "001100", .t1 = 0, .tc = 4 }, .{ .bits = "001101", .t1 = 1, .tc = 4 }, .{ .bits = "001110", .t1 = 2, .tc = 4 }, .{ .bits = "001111", .t1 = 3, .tc = 4 }, .{ .bits = "010000", .t1 = 0, .tc = 5 }, .{ .bits = "010001", .t1 = 1, .tc = 5 }, .{ .bits = "010010", .t1 = 2, .tc = 5 }, .{ .bits = "010011", .t1 = 3, .tc = 5 }, .{ .bits = "010100", .t1 = 0, .tc = 6 }, .{ .bits = "010101", .t1 = 1, .tc = 6 }, .{ .bits = "010110", .t1 = 2, .tc = 6 }, .{ .bits = "010111", .t1 = 3, .tc = 6 }, .{ .bits = "011000", .t1 = 0, .tc = 7 }, .{ .bits = "011001", .t1 = 1, .tc = 7 }, .{ .bits = "011010", .t1 = 2, .tc = 7 }, .{ .bits = "011011", .t1 = 3, .tc = 7 }, .{ .bits = "011100", .t1 = 0, .tc = 8 }, .{ .bits = "011101", .t1 = 1, .tc = 8 }, .{ .bits = "011110", .t1 = 2, .tc = 8 }, .{ .bits = "011111", .t1 = 3, .tc = 8 }, .{ .bits = "100000", .t1 = 0, .tc = 9 }, .{ .bits = "100001", .t1 = 1, .tc = 9 }, .{ .bits = "100010", .t1 = 2, .tc = 9 }, .{ .bits = "100011", .t1 = 3, .tc = 9 }, .{ .bits = "100100", .t1 = 0, .tc = 10 }, .{ .bits = "100101", .t1 = 1, .tc = 10 }, .{ .bits = "100110", .t1 = 2, .tc = 10 }, .{ .bits = "100111", .t1 = 3, .tc = 10 }, .{ .bits = "101000", .t1 = 0, .tc = 11 }, .{ .bits = "101001", .t1 = 1, .tc = 11 }, .{ .bits = "101010", .t1 = 2, .tc = 11 }, .{ .bits = "101011", .t1 = 3, .tc = 11 }, .{ .bits = "101100", .t1 = 0, .tc = 12 }, .{ .bits = "101101", .t1 = 1, .tc = 12 }, .{ .bits = "101110", .t1 = 2, .tc = 12 }, .{ .bits = "101111", .t1 = 3, .tc = 12 }, .{ .bits = "110000", .t1 = 0, .tc = 13 }, .{ .bits = "110001", .t1 = 1, .tc = 13 }, .{ .bits = "110010", .t1 = 2, .tc = 13 }, .{ .bits = "110011", .t1 = 3, .tc = 13 }, .{ .bits = "110100", .t1 = 0, .tc = 14 }, .{ .bits = "110101", .t1 = 1, .tc = 14 }, .{ .bits = "110110", .t1 = 2, .tc = 14 }, .{ .bits = "110111", .t1 = 3, .tc = 14 }, .{ .bits = "111000", .t1 = 0, .tc = 15 }, .{ .bits = "111001", .t1 = 1, .tc = 15 }, .{ .bits = "111010", .t1 = 2, .tc = 15 }, .{ .bits = "111011", .t1 = 3, .tc = 15 }, .{ .bits = "111100", .t1 = 0, .tc = 16 }, .{ .bits = "111101", .t1 = 1, .tc = 16 }, .{ .bits = "111110", .t1 = 2, .tc = 16 }, .{ .bits = "111111", .t1 = 3, .tc = 16 } },
    &.{ .{ .bits = "1", .t1 = 1, .tc = 1 }, .{ .bits = "01", .t1 = 0, .tc = 0 }, .{ .bits = "001", .t1 = 2, .tc = 2 }, .{ .bits = "000010", .t1 = 0, .tc = 4 }, .{ .bits = "000011", .t1 = 0, .tc = 3 }, .{ .bits = "000100", .t1 = 0, .tc = 2 }, .{ .bits = "000101", .t1 = 3, .tc = 3 }, .{ .bits = "000110", .t1 = 1, .tc = 2 }, .{ .bits = "000111", .t1 = 0, .tc = 1 }, .{ .bits = "0000000", .t1 = 3, .tc = 4 }, .{ .bits = "0000010", .t1 = 2, .tc = 3 }, .{ .bits = "0000011", .t1 = 1, .tc = 3 }, .{ .bits = "00000010", .t1 = 2, .tc = 4 }, .{ .bits = "00000011", .t1 = 1, .tc = 4 } },
};

/// total_zeros for 4×4 blocks (Tables 9-7, 9-8): [tzVlcIndex − 1][total_zeros].
const total_zeros_4x4 = [15][]const []const u8{
    &.{ "1", "011", "010", "0011", "0010", "00011", "00010", "000011", "000010", "0000011", "0000010", "00000011", "00000010", "000000011", "000000010", "000000001" },
    &.{ "111", "110", "101", "100", "011", "0101", "0100", "0011", "0010", "00011", "00010", "000011", "000010", "000001", "000000" },
    &.{ "0101", "111", "110", "101", "0100", "0011", "100", "011", "0010", "00011", "00010", "000001", "00001", "000000" },
    &.{ "00011", "111", "0101", "0100", "110", "101", "100", "0011", "011", "0010", "00010", "00001", "00000" },
    &.{ "0101", "0100", "0011", "111", "110", "101", "100", "011", "0010", "00001", "0001", "00000" },
    &.{ "000001", "00001", "111", "110", "101", "100", "011", "010", "0001", "001", "000000" },
    &.{ "000001", "00001", "101", "100", "011", "11", "010", "0001", "001", "000000" },
    &.{ "000001", "0001", "00001", "011", "11", "10", "010", "001", "000000" },
    &.{ "000001", "000000", "0001", "11", "10", "001", "01", "00001" },
    &.{ "00001", "00000", "001", "11", "10", "01", "0001" },
    &.{ "0000", "0001", "001", "010", "1", "011" },
    &.{ "0000", "0001", "01", "1", "001" },
    &.{ "000", "001", "1", "01" },
    &.{ "00", "01", "1" },
    &.{ "0", "1" },
};

/// total_zeros for 4:2:0 chroma DC (Table 9-9 (a)): [tzVlcIndex − 1][total_zeros].
const total_zeros_dc = [3][]const []const u8{
    &.{ "1", "01", "001", "000" },
    &.{ "1", "01", "00" },
    &.{ "1", "0" },
};

/// run_before (Table 9-10): [min(zerosLeft, 7) − 1][run_before].
const run_before = [7][]const []const u8{
    &.{ "1", "0" },
    &.{ "1", "01", "00" },
    &.{ "11", "10", "01", "00" },
    &.{ "11", "10", "01", "001", "000" },
    &.{ "11", "10", "011", "010", "001", "000" },
    &.{ "11", "000", "001", "011", "010", "101", "100" },
    &.{ "111", "110", "101", "100", "011", "010", "001", "0001", "00001", "000001", "0000001", "00000001", "000000001", "0000000001", "00000000001" },
};

fn matches(r: *const Reader, code: []const u8) bool {
    if (code.len > r.left()) return false;
    for (code, 0..) |c, i| {
        const at = r.at + i;
        const b = (r.b[at >> 3] >> @intCast(7 - (at & 7))) & 1;
        if (b != c - '0') return false;
    }
    return true;
}

/// The index of the code in `codes` the bits begin with.
fn lookup(r: *Reader, codes: []const []const u8) Error!usize {
    for (codes, 0..) |c, i| if (matches(r, c)) {
        r.at += c.len;
        return i;
    };
    return error.Malformed;
}

/// coeff_token for nC (§9.2.1): TrailingOnes and TotalCoeff.
pub fn coeffToken(r: *Reader, nc: i32) Error!struct { t1: u8, tc: u8 } {
    const col: usize = if (nc == -1) 4 else if (nc < 2) 0 else if (nc < 4) 1 else if (nc < 8) 2 else 3;
    for (coeff_token[col]) |c| if (matches(r, c.bits)) {
        r.at += c.bits.len;
        return .{ .t1 = c.t1, .tc = c.tc };
    };
    return error.Malformed;
}

/// residual_block_cavlc (§7.3.5.3.2): `out[start..end]` (scan order) filled, the rest left zero; the number of
/// non-zero coefficients (TotalCoeff) returned. `nc` as §9.2.1 derives it (−1: chroma DC).
pub fn residualBlock(r: *Reader, out: []i32, start: usize, end: usize, max_coeff: usize, nc: i32) Error!u8 {
    @memset(out[start .. end + 1], 0);
    const tok = try coeffToken(r, nc);
    const total: usize = tok.tc;
    if (total == 0) return 0;
    if (total > max_coeff) return error.Malformed;
    var level: [16]i32 = undefined;
    var suffix_len: u5 = if (total > 10 and tok.t1 < 3) 1 else 0;
    for (0..total) |i| {
        if (i < tok.t1) {
            level[i] = if (try r.bit() == 1) -1 else 1;
            continue;
        }
        var prefix: u32 = 0;
        while (try r.bit() == 0) {
            prefix += 1;
            if (prefix > 32) return error.Malformed;
        }
        var code: i64 = @as(i64, @min(15, prefix)) << suffix_len;
        if (suffix_len > 0 or prefix >= 14) {
            const size: u32 = if (prefix == 14 and suffix_len == 0) 4 else if (prefix >= 15) prefix - 3 else suffix_len;
            if (size > 0) code += try r.u(@intCast(size));
        }
        if (prefix >= 15 and suffix_len == 0) code += 15;
        if (prefix >= 16) code += (@as(i64, 1) << @intCast(prefix - 3)) - 4096;
        if (i == tok.t1 and tok.t1 < 3) code += 2;
        const lv: i64 = if (code & 1 == 0) (code + 2) >> 1 else (-code - 1) >> 1;
        if (lv > std.math.maxInt(i32) or lv < std.math.minInt(i32)) return error.Malformed;
        level[i] = @intCast(lv);
        if (suffix_len == 0) suffix_len = 1;
        if (@abs(lv) > (@as(i64, 3) << (suffix_len - 1)) and suffix_len < 6) suffix_len += 1;
    }
    var zeros: usize = 0;
    if (total < end - start + 1) {
        zeros = if (max_coeff == 4) try lookup(r, total_zeros_dc[total - 1]) else try lookup(r, total_zeros_4x4[total - 1]);
    }
    if (zeros + total > end - start + 1) return error.Malformed;
    var run: [16]usize = undefined;
    var left = zeros;
    for (0..total - 1) |i| {
        run[i] = 0;
        if (left > 0) {
            run[i] = try lookup(r, run_before[@min(left, 7) - 1]);
            if (run[i] > left) return error.Malformed;
            left -= run[i];
        }
    }
    run[total - 1] = left;
    var pos: usize = start;
    var i = total;
    while (i > 0) {
        i -= 1;
        pos += run[i];
        out[pos] = level[i];
        pos += 1;
    }
    return @intCast(total);
}

test "#988: every CAVLC table is a prefix code" {
    inline for (.{ total_zeros_4x4, total_zeros_dc, run_before }) |tab| for (tab) |col| {
        var kraft: f64 = 0;
        for (col, 0..) |a, i| {
            kraft += std.math.pow(f64, 2, -@as(f64, @floatFromInt(a.len)));
            for (col, 0..) |b, j| if (i != j) try std.testing.expect(!std.mem.startsWith(u8, b, a));
        }
        try std.testing.expect(kraft <= 1.0);
    };
}

test "#988: a block of one trailing one at its first coefficient" {
    // nC 0: coeff_token "01" (TrailingOnes 1, TotalCoeff 1), sign 0, total_zeros "1" (0 zeros).
    var r: Reader = .{ .b = &.{0b0101_0000} };
    var c: [16]i32 = undefined;
    try std.testing.expectEqual(@as(u8, 1), try residualBlock(&r, &c, 0, 15, 16, 0));
    try std.testing.expectEqual(@as(i32, 1), c[0]);
    for (c[1..]) |v| try std.testing.expectEqual(@as(i32, 0), v);
}
