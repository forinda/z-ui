// SPDX-License-Identifier: MIT

//! Opus's range decoder (RFC 6716 §4.1): the entropy decoder SILK and CELT share. Symbols are read from the
//! front of a frame, raw bits from its back (§4.1.4), and both together never past its end: a frame that runs
//! out reads zeros, as the reference decoder does, and `tell` still counts the bits it would have used. A
//! test-only encoder (the reference's `entenc.c`) is below for round trips.
//!
//! Specification: RFC 6716, https://www.rfc-editor.org/rfc/rfc6716 §4.1, its reference decoder's `entdec.c`.

const std = @import("std");

const sym_bits = 8;
const code_bits = 32;
const sym_max: u32 = (1 << sym_bits) - 1;
const code_shift = code_bits - sym_bits - 1;
const code_top: u32 = 1 << (code_bits - 1);
const code_bot: u32 = code_top >> sym_bits;
const code_extra = (code_bits - 2) % sym_bits + 1;
const uint_bits = 8;
/// `tell_frac`'s resolution: eighths of a bit.
pub const bitres = 3;

/// The number of bits `x` takes, 0 for 0 (the reference's EC_ILOG).
pub fn ilog(x: u32) u6 {
    return @intCast(32 - @clz(x));
}

/// A frame's range decoder (§4.1.1).
pub const Decoder = struct {
    buf: []const u8,
    /// Bytes read from the front.
    offs: u32 = 0,
    /// Bytes read from the back, for raw bits.
    end_offs: u32 = 0,
    end_window: u32 = 0,
    nend_bits: u6 = 0,
    nbits_total: i32,
    rng: u32,
    val: u32,
    ext: u32 = 0,
    rem: u32,
    /// Set when a value past its range was read (`uint`): the frame is damaged.
    err: bool = false,

    /// A decoder over a frame's bytes (§4.1.1); frames are at most 1275 bytes, so the counts fit.
    pub fn init(buf: []const u8) Decoder {
        var d: Decoder = .{
            .buf = buf,
            .nbits_total = code_bits + 1 - ((code_bits - code_extra) / sym_bits) * sym_bits,
            .rng = 1 << code_extra,
            .val = 0,
            .rem = 0,
        };
        d.rem = d.readByte();
        d.val = d.rng - 1 - (d.rem >> (sym_bits - code_extra));
        d.normalize();
        return d;
    }

    fn storage(d: *const Decoder) u32 {
        return @intCast(d.buf.len);
    }

    fn readByte(d: *Decoder) u32 {
        if (d.offs >= d.storage()) return 0;
        defer d.offs += 1;
        return d.buf[d.offs];
    }

    fn readByteFromEnd(d: *Decoder) u32 {
        if (d.end_offs >= d.storage()) return 0;
        d.end_offs += 1;
        return d.buf[d.storage() - d.end_offs];
    }

    /// §4.1.2.1.
    fn normalize(d: *Decoder) void {
        while (d.rng <= code_bot) {
            d.nbits_total += sym_bits;
            d.rng <<= sym_bits;
            var sym = d.rem;
            d.rem = d.readByte();
            sym = (sym << sym_bits | d.rem) >> (sym_bits - code_extra);
            d.val = ((d.val << sym_bits) +% (sym_max & ~sym)) & (code_top - 1);
        }
    }

    /// The symbol's cumulative frequency within `ft` (§4.1.2); `update` then removes it.
    pub fn decode(d: *Decoder, ft: u32) u32 {
        d.ext = d.rng / ft;
        const s = d.val / d.ext;
        return ft - @min(s + 1, ft);
    }

    /// `decode` with `ft` a power of two, 2^`bits` (§4.1.3.1).
    pub fn decodeBin(d: *Decoder, nbits: u5) u32 {
        d.ext = d.rng >> nbits;
        const s = d.val / d.ext;
        const ft = @as(u32, 1) << nbits;
        return ft - @min(s + 1, ft);
    }

    /// Removes the symbol [`fl`, `fh`) of `ft` that `decode` found (§4.1.2).
    pub fn update(d: *Decoder, fl: u32, fh: u32, ft: u32) void {
        const s = d.ext *% (ft - fh);
        d.val -%= s;
        d.rng = if (fl > 0) d.ext *% (fh - fl) else d.rng -% s;
        d.normalize();
    }

    /// A bit that is 1 with probability 1/2^`logp` (§4.1.3.2).
    pub fn bitLogp(d: *Decoder, logp: u5) bool {
        const r = d.rng;
        const v = d.val;
        const s = r >> logp;
        const ret = v < s;
        if (!ret) d.val = v - s;
        d.rng = if (ret) s else r - s;
        d.normalize();
        return ret;
    }

    /// A symbol by an inverse cumulative table over 2^`ftb` (§4.1.3.3); its last entry must be 0.
    pub fn icdf(d: *Decoder, table: []const u8, ftb: u5) usize {
        var s = d.rng;
        const v = d.val;
        const r = s >> ftb;
        var ret: usize = 0;
        var t: u32 = undefined;
        while (true) : (ret += 1) {
            t = s;
            s = r *% table[ret];
            if (v >= s) break;
        }
        d.val = v - s;
        d.rng = t - s;
        d.normalize();
        return ret;
    }

    /// A value uniform in [0, `ft`) (§4.1.5); `ft` at least 2. One past the range is the largest, `err` set.
    pub fn uint(d: *Decoder, ft_in: u32) u32 {
        std.debug.assert(ft_in > 1);
        const ftm = ft_in - 1;
        var ftb: u6 = ilog(ftm);
        if (ftb > uint_bits) {
            ftb -= uint_bits;
            const ft = (ftm >> @intCast(ftb)) + 1;
            const s = d.decode(ft);
            d.update(s, s + 1, ft);
            const t = s << @intCast(ftb) | d.bits(@intCast(ftb));
            if (t <= ftm) return t;
            d.err = true;
            return ftm;
        }
        const s = d.decode(ft_in);
        d.update(s, s + 1, ft_in);
        return s;
    }

    /// `n` raw bits from the frame's back (§4.1.4), least significant first; at most 25.
    pub fn bits(d: *Decoder, n: u5) u32 {
        var window = d.end_window;
        var available: u32 = d.nend_bits;
        if (available < n) {
            while (available <= 32 - sym_bits) {
                window |= d.readByteFromEnd() << @intCast(available);
                available += sym_bits;
            }
        }
        const ret = window & ((@as(u32, 1) << n) - 1);
        window = if (n == 32) 0 else window >> n;
        available -= n;
        d.end_window = window;
        d.nend_bits = @intCast(available);
        d.nbits_total += n;
        return ret;
    }

    /// Whole bits used so far (§4.1.6).
    pub fn tell(d: *const Decoder) i32 {
        return d.nbits_total - @as(i32, ilog(d.rng));
    }

    /// Bits used so far in eighths, rounded up (§4.1.6.2).
    pub fn tellFrac(d: *const Decoder) u32 {
        const nbits: u32 = @as(u32, @intCast(d.nbits_total)) << bitres;
        var l: u32 = ilog(d.rng);
        var r = d.rng >> @intCast(l - 16);
        var i: usize = bitres;
        while (i > 0) : (i -= 1) {
            r = r * r >> 15;
            const b = r >> 16;
            l = l << 1 | b;
            r >>= @intCast(b);
        }
        return nbits - l;
    }
};

/// Test-only: the reference's range encoder (`entenc.c`), to write streams the decoder reads back.
pub const TestEncoder = struct {
    buf: []u8,
    offs: u32 = 0,
    end_offs: u32 = 0,
    end_window: u32 = 0,
    nend_bits: u32 = 0,
    nbits_total: i32 = code_bits + 1,
    rng: u32 = code_top,
    val: u32 = 0,
    ext: u32 = 0,
    rem: i32 = -1,
    err: bool = false,

    pub fn init(buf: []u8) TestEncoder {
        return .{ .buf = buf };
    }

    fn storage(e: *const TestEncoder) u32 {
        return @intCast(e.buf.len);
    }

    fn writeByte(e: *TestEncoder, v: u32) void {
        if (e.offs + e.end_offs >= e.storage()) {
            e.err = true;
            return;
        }
        e.buf[e.offs] = @truncate(v);
        e.offs += 1;
    }

    fn writeByteAtEnd(e: *TestEncoder, v: u32) void {
        if (e.offs + e.end_offs >= e.storage()) {
            e.err = true;
            return;
        }
        e.end_offs += 1;
        e.buf[e.storage() - e.end_offs] = @truncate(v);
    }

    fn carryOut(e: *TestEncoder, c: u32) void {
        if (c != sym_max) {
            const carry = c >> sym_bits;
            if (e.rem >= 0) e.writeByte(@as(u32, @intCast(e.rem)) + carry);
            if (e.ext > 0) {
                const sym = (sym_max + carry) & sym_max;
                while (e.ext > 0) : (e.ext -= 1) e.writeByte(sym);
            }
            e.rem = @intCast(c & sym_max);
        } else e.ext += 1;
    }

    fn normalize(e: *TestEncoder) void {
        while (e.rng <= code_bot) {
            e.carryOut(e.val >> code_shift);
            e.val = (e.val << sym_bits) & (code_top - 1);
            e.rng <<= sym_bits;
            e.nbits_total += sym_bits;
        }
    }

    pub fn encode(e: *TestEncoder, fl: u32, fh: u32, ft: u32) void {
        const r = e.rng / ft;
        if (fl > 0) {
            e.val += e.rng - r * (ft - fl);
            e.rng = r * (fh - fl);
        } else e.rng -= r * (ft - fh);
        e.normalize();
    }

    pub fn encodeBin(e: *TestEncoder, fl: u32, fh: u32, bits_: u5) void {
        e.encode(fl, fh, @as(u32, 1) << bits_);
    }

    pub fn bitLogp(e: *TestEncoder, val: bool, logp: u5) void {
        var r = e.rng;
        const l = e.val;
        const s = r >> logp;
        r -= s;
        if (val) e.val = l + r;
        e.rng = if (val) s else r;
        e.normalize();
    }

    pub fn icdf(e: *TestEncoder, s: usize, table: []const u8, ftb: u5) void {
        const r = e.rng >> ftb;
        if (s > 0) {
            e.val += e.rng - r * table[s - 1];
            e.rng = r * (table[s - 1] - table[s]);
        } else e.rng -= r * table[s];
        e.normalize();
    }

    pub fn uint(e: *TestEncoder, fl: u32, ft_in: u32) void {
        const ftm = ft_in - 1;
        var ftb: u6 = ilog(ftm);
        if (ftb > uint_bits) {
            ftb -= uint_bits;
            const ft = (ftm >> @intCast(ftb)) + 1;
            const f = fl >> @intCast(ftb);
            e.encode(f, f + 1, ft);
            e.bits(fl & ((@as(u32, 1) << @intCast(ftb)) - 1), @intCast(ftb));
        } else e.encode(fl, fl + 1, ft_in);
    }

    pub fn bits(e: *TestEncoder, fl: u32, n: u5) void {
        var window = e.end_window;
        var used = e.nend_bits;
        if (used + n > 32) {
            while (true) {
                e.writeByteAtEnd(window & sym_max);
                window >>= sym_bits;
                used -= sym_bits;
                if (used < sym_bits) break;
            }
        }
        window |= fl << @intCast(used);
        used += n;
        e.end_window = window;
        e.nend_bits = used;
        e.nbits_total += n;
    }

    pub fn tell(e: *const TestEncoder) i32 {
        return e.nbits_total - @as(i32, ilog(e.rng));
    }

    /// Flushes what's buffered; the bytes are then `buf` (unused ones in the middle zero).
    pub fn done(e: *TestEncoder) void {
        var l: i32 = code_bits - @as(i32, ilog(e.rng));
        var msk: u32 = (code_top - 1) >> @intCast(l);
        var end: u32 = (e.val +% msk) & ~msk;
        if ((end | msk) >= e.val +% e.rng) {
            l += 1;
            msk >>= 1;
            end = (e.val +% msk) & ~msk;
        }
        while (l > 0) {
            e.carryOut(end >> code_shift);
            end = (end << sym_bits) & (code_top - 1);
            l -= sym_bits;
        }
        if (e.rem >= 0 or e.ext > 0) e.carryOut(0);
        var window = e.end_window;
        var used = e.nend_bits;
        while (used >= sym_bits) {
            e.writeByteAtEnd(window & sym_max);
            window >>= sym_bits;
            used -= sym_bits;
        }
        if (!e.err) {
            @memset(e.buf[e.offs .. e.storage() - e.end_offs], 0);
            if (used > 0) {
                if (e.end_offs >= e.storage()) {
                    e.err = true;
                } else {
                    e.buf[e.storage() - e.end_offs - 1] |= @truncate(window);
                }
            }
        }
    }
};

const testing = std.testing;

test "#990: symbols, bits, icdf tables and uniform values read back as they were written, tell agreeing" {
    var prng: std.Random.DefaultPrng = .init(0x0905);
    const rand = prng.random();
    const table = [_]u8{ 200, 150, 90, 30, 0 };
    const Op = union(enum) { sym: [3]u32, bin: [3]u32, logp: struct { bool, u5 }, icdf: usize, uint: [2]u32, bits: struct { u32, u5 } };
    for (0..200) |_| {
        var ops: [64]Op = undefined;
        for (&ops) |*op| op.* = switch (rand.uintLessThan(u8, 6)) {
            0 => blk: {
                const ft = rand.intRangeAtMost(u32, 2, 1000);
                const fl = rand.uintLessThan(u32, ft);
                break :blk .{ .sym = .{ fl, rand.intRangeAtMost(u32, fl + 1, ft), ft } };
            },
            1 => blk: {
                const b = rand.intRangeAtMost(u5, 1, 15);
                const ft = @as(u32, 1) << b;
                const fl = rand.uintLessThan(u32, ft);
                break :blk .{ .bin = .{ fl, fl + 1, b } };
            },
            2 => .{ .logp = .{ rand.boolean(), rand.intRangeAtMost(u5, 1, 15) } },
            3 => .{ .icdf = rand.uintLessThan(usize, table.len) },
            4 => blk: {
                const ft = rand.intRangeAtMost(u32, 2, 1 << 30);
                break :blk .{ .uint = .{ rand.uintLessThan(u32, ft), ft } };
            },
            else => blk: {
                const n = rand.intRangeAtMost(u5, 1, 24);
                break :blk .{ .bits = .{ rand.uintLessThan(u32, @as(u32, 1) << n), n } };
            },
        };
        var buf: [1275]u8 = undefined;
        var e: TestEncoder = .init(&buf);
        var tells: [64]i32 = undefined;
        for (ops, 0..) |op, i| {
            switch (op) {
                .sym => |s| e.encode(s[0], s[1], s[2]),
                .bin => |s| e.encodeBin(s[0], s[1], @intCast(s[2])),
                .logp => |s| e.bitLogp(s[0], s[1]),
                .icdf => |s| e.icdf(s, &table, 8),
                .uint => |s| e.uint(s[0], s[1]),
                .bits => |s| e.bits(s[0], s[1]),
            }
            tells[i] = e.tell();
        }
        e.done();
        try testing.expect(!e.err);
        var d: Decoder = .init(&buf);
        for (ops, 0..) |op, i| {
            switch (op) {
                .sym => |s| {
                    const f = d.decode(s[2]);
                    try testing.expect(f >= s[0] and f < s[1]);
                    d.update(s[0], s[1], s[2]);
                },
                .bin => |s| {
                    const f = d.decodeBin(@intCast(s[2]));
                    try testing.expectEqual(s[0], f);
                    d.update(s[0], s[1], @as(u32, 1) << @intCast(s[2]));
                },
                .logp => |s| try testing.expectEqual(s[0], d.bitLogp(s[1])),
                .icdf => |s| try testing.expectEqual(s, d.icdf(&table, 8)),
                .uint => |s| try testing.expectEqual(s[0], d.uint(s[1])),
                .bits => |s| try testing.expectEqual(s[0], d.bits(s[1])),
            }
            try testing.expectEqual(tells[i], d.tell());
        }
        try testing.expect(!d.err);
    }
}

test "#990: a frame that runs out reads zeros, never past its end; tell keeps counting" {
    var d: Decoder = .init(&.{});
    var last: i32 = d.tell();
    for (0..400) |_| {
        _ = d.bitLogp(1);
        _ = d.bits(13);
        _ = d.uint(1000);
        try testing.expect(d.tell() >= last);
        last = d.tell();
    }
    try testing.expect(d.tell() >= 400 * 13);
    // tell_frac is tell in eighths, never under it.
    const one = [_]u8{ 0x5a, 0xc3, 0x11 };
    var f: Decoder = .init(&one);
    try testing.expectEqual(@as(i32, 1), f.tell());
    try testing.expect(f.tellFrac() >= @as(u32, @intCast(f.tell())) * 8 - 7);
}

test "#990: a uniform value at either end of a wide range, 25 raw bits at once, tell_frac within an eighth" {
    var buf: [64]u8 = undefined;
    var e: TestEncoder = .init(&buf);
    const ft: u32 = (1 << 30) + 12345;
    e.uint(ft - 1, ft);
    e.uint(0, ft);
    e.bits(0x1abcdef, 25);
    e.done();
    var d: Decoder = .init(&buf);
    try testing.expectEqual(ft - 1, d.uint(ft));
    try testing.expect(!d.err);
    try testing.expectEqual(@as(u32, 0), d.uint(ft));
    try testing.expectEqual(@as(u32, 0x1abcdef), d.bits(25));
    // 25 raw bits as the first read, nothing buffered: four bytes from the end.
    var only: [8]u8 = undefined;
    var e2: TestEncoder = .init(&only);
    e2.bits(0x1234567, 25);
    e2.done();
    var d2: Decoder = .init(&only);
    try testing.expectEqual(@as(u32, 0x1234567), d2.bits(25));
    // tell_frac: 8 × (bits read − log2 of the range left − 1), as tell counts it, rounded up to an eighth.
    var prng: std.Random.DefaultPrng = .init(7);
    var f: Decoder = .init(&buf);
    for (0..40) |_| {
        _ = f.bitLogp(prng.random().intRangeAtMost(u5, 1, 6));
        const exact = 8 * (@as(f64, @floatFromInt(f.nbits_total)) - std.math.log2(@as(f64, @floatFromInt(f.rng))) - 1);
        const frac: f64 = @floatFromInt(f.tellFrac());
        try testing.expect(frac >= exact - 1e-9 and frac < exact + 1);
    }
}
