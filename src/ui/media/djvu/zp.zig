// SPDX-License-Identifier: MIT

//! The Z′-Coder, DjVu's binary arithmetic decoder (DjVu3 Specification,
//! Appendix 3): `decode` with a context (a probability state index, its
//! Figure 1) and `passThrough` without one (Figure 2). A and C are 16-bit
//! registers; bits past the data read as 1s, as the specification says. A
//! tie (C equal to Z) decodes the MPS, as DjVuLibre's decoder does.

const std = @import("std");
const tab = @import("zp_table.zig");

pub const Decoder = struct {
    b: []const u8,
    at: usize = 0,
    a: u32 = 0,
    c: u32 = 0,
    /// The next code bits, most significant first, and how many are left in `byte`.
    byte: u32 = 0,
    left: u4 = 0,

    pub fn init(b: []const u8) Decoder {
        var d: Decoder = .{ .b = b };
        d.c = d.nextByte() << 8;
        d.c |= d.nextByte();
        return d;
    }

    fn nextByte(d: *Decoder) u32 {
        if (d.at >= d.b.len) {
            d.at += 1;
            return 0xff;
        }
        defer d.at += 1;
        return d.b[d.at];
    }

    fn bit(d: *Decoder) u32 {
        if (d.left == 0) {
            d.byte = d.nextByte();
            d.left = 8;
        }
        d.left -= 1;
        return (d.byte >> d.left) & 1;
    }

    /// Whether the decoder has read well past its data (a hostile stream's end): its callers stop.
    pub fn exhausted(d: *const Decoder) bool {
        return d.at > d.b.len + 64;
    }

    fn renorm(d: *Decoder) void {
        while (d.a >= 0x8000) {
            d.a = (d.a + d.a - 0x10000) & 0xffff;
            d.c = (d.c + d.c + d.bit()) & 0xffff;
        }
    }

    /// One decision with context `k` (a probability state index, updated), its Figure 1.
    pub fn decode(d: *Decoder, k: *u8) u1 {
        const s = tab.table[k.*];
        var z = d.a + s.delta;
        const dd = 0x6000 + ((z + d.a) >> 2);
        if (z > dd) z = dd;
        var b: u1 = undefined;
        if (d.c >= z) {
            b = @intCast(k.* & 1);
            // An MPS moves the state only when the interval renormalizes (z ≥ 0x8000): DjVuLibre's coder,
            // which every DjVu file is written by; the specification's Figure 1 moves it whenever A ≥ θ.
            if (z >= 0x8000 and d.a >= s.theta) k.* = s.up;
            d.a = z;
        } else {
            b = @intCast(1 - (k.* & 1));
            d.a = (d.a + 0x10000 - z) & 0xffff;
            d.c = (d.c + 0x10000 - z) & 0xffff;
            k.* = s.down;
        }
        d.renorm();
        return b;
    }

    /// One decision in IW44's pass-through mode, its Figure 2: the split at 0x8000 + 3A/8.
    pub fn passThroughIw(d: *Decoder) u1 {
        return d.raw(0x8000 + ((d.a + d.a + d.a) >> 3));
    }

    /// One decision without a context elsewhere (BZZ's raw bits): the split at 0x8000 + A/2, as DjVuLibre
    /// codes them (the specification gives only IW44's).
    pub fn passThrough(d: *Decoder) u1 {
        return d.raw(0x8000 + (d.a >> 1));
    }

    fn raw(d: *Decoder, z: u32) u1 {
        var b: u1 = undefined;
        if (d.c >= z) {
            b = 0;
            d.a = z;
        } else {
            b = 1;
            d.a = (d.a + 0x10000 - z) & 0xffff;
            d.c = (d.c + 0x10000 - z) & 0xffff;
        }
        d.renorm();
        return b;
    }
};

test "the state table: steady states' MPS thresholds, the adaptation states' none, every next state in it" {
    for (tab.table, 0..) |s, k| {
        if (k >= 83) try std.testing.expectEqual(@as(u16, 0), s.theta);
        try std.testing.expect(s.up < 251 and s.down < 251 and s.delta <= 0x8000);
    }
}
