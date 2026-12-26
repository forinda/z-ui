// SPDX-License-Identifier: MIT

//! AV1's symbol decoder (§8.2): a multi-symbol arithmetic decoder over a
//! tile's bytes, its CDFs adapting as symbols are read (unless the frame
//! turns that off). Past the tile's last byte it reads zeros, as the spec
//! says; a stream that runs out is noticed by the caller (`exhausted`).

const std = @import("std");
const t = @import("tables.zig");

pub const Decoder = struct {
    data: []const u8,
    /// The next bit's position in `data`.
    pos: usize = 0,
    value: u32,
    range: u32,
    /// Bits left to read; negative once padding zeros have been used.
    max_bits: i64,
    update: bool,

    /// init_symbol( sz ) over all of `data`.
    pub fn init(data: []const u8, disable_cdf_update: bool) Decoder {
        var d: Decoder = .{ .data = data, .value = 0, .range = 1 << 15, .max_bits = @as(i64, @intCast(data.len)) * 8 - 15, .update = !disable_cdf_update };
        const n: u5 = @intCast(@min(data.len * 8, 15));
        const buf = d.bits(n);
        const padded = buf << (15 - n);
        d.value = ((1 << 15) - 1) ^ padded;
        return d;
    }

    fn bits(d: *Decoder, n: u5) u32 {
        var v: u32 = 0;
        for (0..n) |_| {
            const bit: u32 = if (d.pos < d.data.len * 8) (d.data[d.pos >> 3] >> @intCast(7 - (d.pos & 7))) & 1 else 0;
            v = (v << 1) | bit;
            d.pos += 1;
        }
        return v;
    }

    /// read_symbol( cdf ): `cdf` has N + 1 entries, the last its count.
    pub fn symbol(d: *Decoder, cdf: []u16) u32 {
        const n: u32 = @intCast(cdf.len - 1);
        std.debug.assert(n > 1);
        var cur = d.range;
        var sym: u32 = 0;
        var prev: u32 = undefined;
        while (true) : (sym += 1) {
            prev = cur;
            // A CDF that isn't one (a broken table) still ends: the last
            // entry stands for 1 << 15.
            const c: u32 = if (sym + 1 >= n) 1 << 15 else @min(cdf[sym], 1 << 15);
            const f = (1 << 15) - c;
            cur = ((d.range >> 8) * (f >> t.EC_PROB_SHIFT)) >> (7 - t.EC_PROB_SHIFT);
            cur += t.EC_MIN_PROB * (n - sym - 1);
            if (d.value >= cur) break;
        }
        d.range = prev - cur;
        d.value -= cur;
        d.renormalize();
        if (d.update) {
            const count = cdf[n];
            const rate: u4 = @intCast(3 + @as(u32, @intFromBool(count > 15)) + @intFromBool(count > 31) + @min(std.math.log2_int(u32, n), 2));
            var tmp: u32 = 0;
            for (0..n - 1) |i| {
                if (i == sym) tmp = 1 << 15;
                const c: u32 = cdf[i];
                if (tmp < c) {
                    cdf[i] = @intCast(c - ((c - tmp) >> rate));
                } else {
                    cdf[i] = @intCast(c + ((tmp - c) >> rate));
                }
            }
            if (count < 32) cdf[n] = count + 1;
        }
        return sym;
    }

    fn renormalize(d: *Decoder) void {
        const shift: u5 = @intCast(15 - std.math.log2_int(u32, d.range));
        d.range <<= shift;
        const num: u5 = @intCast(@min(shift, @max(0, d.max_bits)));
        const new = d.bits(num);
        const padded = new << (shift - num);
        d.value = padded ^ (((d.value + 1) << shift) - 1);
        d.max_bits -= shift;
    }

    /// read_bool( ): an even chance, no CDF kept.
    pub fn boolean(d: *Decoder) bool {
        var cdf = [3]u16{ 1 << 14, 1 << 15, 0 };
        const keep = d.update;
        d.update = false;
        defer d.update = keep;
        return d.symbol(&cdf) == 1;
    }

    /// read_literal( n ).
    pub fn literal(d: *Decoder, n: u5) u32 {
        var x: u32 = 0;
        for (0..n) |_| x = 2 * x + @intFromBool(d.boolean());
        return x;
    }

    /// Whether more than the tile's bytes have been read: the spec allows
    /// 14 padding bits (exit_symbol); past that the tile lied about its
    /// size, or the data is broken.
    pub fn exhausted(d: *const Decoder) bool {
        return d.max_bits < -14;
    }
};

test "a tile cut short reads zeros past its end and says it ran out; a CDF that lies still ends" {
    var d: Decoder = .init(&.{0x55}, false);
    var cdf = [_]u16{ 10923, 21845, 32768, 0 };
    for (0..64) |_| {
        const s = d.symbol(&cdf);
        try std.testing.expect(s < 3);
    }
    try std.testing.expect(d.exhausted());
    // Not increasing, never reaching 1 << 15: the last symbol stands.
    var bad = [_]u16{ 40000, 2, 0, 0 };
    d = .init(&.{ 0xff, 0x00, 0xaa }, false);
    for (0..16) |_| try std.testing.expect(d.symbol(&bad) < 3);
    try std.testing.expect(d.literal(5) < 32);
}
