// SPDX-License-Identifier: MIT

//! JPEG XL's entropy coding (ISO/IEC 18181-1 §C): hybrid integers, prefix
//! codes as Brotli writes them (RFC 7932 §3), rANS with its alias table,
//! clustered contexts (a cluster map, itself coded, with move-to-front)
//! and LZ77 over the decoded values. Untrusted: every count checked,
//! codes refused unless complete.
//!
//! Written from J40 (Kang Seonghoon's public-domain decoder,
//! https://github.com/lifthrasiir/j40), read as a reference to the spec.
// ponytail: prefix codes decode a bit at a time (canonical, as puff.c);
// a lookup table if they show in profiles (ANS is libjxl's default).

const std = @import("std");
const bits = @import("bits.zig");

pub const Error = bits.Error || std.mem.Allocator.Error;
const Reader = bits.Reader;

const dist_bits = 12;
const dist_sum = 1 << dist_bits;
pub const ans_init_state: u32 = 0x130000;
/// LZ77's window, in values.
const window_len = 1 << 20;
/// A `dist_mult` past this is clamped by the callers (J40's).
pub const max_dist_mult = 1 << 21;

pub const Hybrid = struct {
    split_exp: u5 = 0,
    msb: u5 = 0,
    lsb: u5 = 0,
    /// The largest token whose value stays under 2^30.
    max_token: u32 = 0,
};

fn readHybrid(r: *Reader, log_alpha: u5) Error!Hybrid {
    var h: Hybrid = .{};
    h.split_exp = @intCast(try r.atMost(log_alpha));
    if (h.split_exp != log_alpha) {
        h.msb = @intCast(try r.atMost(h.split_exp));
        h.lsb = @intCast(try r.atMost(h.split_exp - h.msb));
    }
    h.max_token = (@as(u32, 1) << h.split_exp) + ((@as(u32, 30) - h.split_exp) << (h.lsb + h.msb)) - 1;
    return h;
}

fn hybridValue(r: *Reader, token: u32, h: Hybrid) Error!u32 {
    const split = @as(u32, 1) << h.split_exp;
    if (token < split) return token;
    if (token > h.max_token) return error.Malformed;
    const in_token: u32 = @as(u32, h.msb) + h.lsb;
    const midbits: u32 = h.split_exp - in_token + ((token - split) >> @intCast(in_token));
    if (midbits > 30) return error.Malformed;
    const mid = try r.u(@intCast(midbits));
    const top = @as(u32, 1) << h.msb;
    const lo = token & ((@as(u32, 1) << h.lsb) - 1);
    const hi = (token >> h.lsb) & (top - 1);
    const v: u64 = (@as(u64, top | hi) << @intCast(midbits + h.lsb)) | (@as(u64, mid) << h.lsb) | lo;
    if (v >= 1 << 31) return error.Malformed;
    return @intCast(v);
}

/// A canonical prefix code: its lengths' counts and its symbols in
/// code order (lengths, then symbols).
const Prefix = struct {
    counts: [16]u16 = @splat(0),
    symbols: []const u16 = &.{},
    /// The one symbol of a code of no bits.
    only: ?u16 = null,

    fn build(arena: std.mem.Allocator, lengths: []const u8) Error!Prefix {
        var p: Prefix = .{};
        for (lengths) |l| p.counts[l] += 1;
        p.counts[0] = 0;
        var offs: [16]u16 = undefined;
        offs[1] = 0;
        for (1..15) |l| offs[l + 1] = offs[l] + p.counts[l];
        const n: usize = offs[15] + p.counts[15];
        const syms = try arena.alloc(u16, n);
        for (lengths, 0..) |l, s| if (l != 0) {
            syms[offs[l]] = @intCast(s);
            offs[l] += 1;
        };
        p.symbols = syms;
        return p;
    }

    fn decode(p: *const Prefix, r: *Reader) Error!u16 {
        if (p.only) |s| return s;
        var code: i32 = 0;
        var first: i32 = 0;
        var index: i32 = 0;
        for (1..16) |l| {
            code |= @intCast(try r.u(1));
            const count: i32 = p.counts[l];
            if (code - count < first) return p.symbols[@intCast(index + (code - first))];
            index += count;
            first += count;
            first <<= 1;
            code <<= 1;
        }
        return error.Malformed;
    }
};

/// The fixed code for code length codes (RFC 7932 §3.5), by four bits.
const l0_table = [16]struct { u8, u3 }{
    .{ 0, 2 }, .{ 4, 2 }, .{ 3, 2 }, .{ 2, 3 }, .{ 0, 2 }, .{ 4, 2 }, .{ 3, 2 }, .{ 1, 4 },
    .{ 0, 2 }, .{ 4, 2 }, .{ 3, 2 }, .{ 2, 3 }, .{ 0, 2 }, .{ 4, 2 }, .{ 3, 2 }, .{ 5, 4 },
};

fn peekFixed(r: *Reader) Error!u8 {
    // Up to four bits, the last ones possibly past the end (zeros).
    const avail: u6 = @intCast(@min(4, r.left()));
    const save = r.pos;
    const v = try r.u(avail);
    r.pos = save;
    const e = l0_table[v];
    if (e[1] > avail) return error.Truncated;
    r.pos += e[1];
    return e[0];
}

/// A prefix code over `alphabet` symbols (RFC 7932 §3.4, §3.5).
fn readPrefix(arena: std.mem.Allocator, r: *Reader, alphabet: u32) Error!Prefix {
    if (alphabet == 1) return .{ .only = 0 };
    const hskip = try r.u(2);
    const lengths = try arena.alloc(u8, alphabet);
    @memset(lengths, 0);
    if (hskip == 1) { // simple
        const nsym = try r.u(2) + 1;
        var syms: [4]u16 = undefined;
        for (0..nsym) |i| {
            syms[i] = @intCast(try r.atMost(alphabet - 1));
            for (syms[0..i]) |s| if (s == syms[i]) return error.Malformed;
        }
        switch (nsym) {
            1 => return .{ .only = syms[0] },
            2 => {
                lengths[syms[0]] = 1;
                lengths[syms[1]] = 1;
            },
            3 => {
                lengths[syms[0]] = 1;
                lengths[syms[1]] = 2;
                lengths[syms[2]] = 2;
            },
            else => if (try r.flag()) {
                lengths[syms[0]] = 1;
                lengths[syms[1]] = 2;
                lengths[syms[2]] = 3;
                lengths[syms[3]] = 3;
            } else for (syms) |s| {
                lengths[s] = 2;
            },
        }
        return Prefix.build(arena, lengths);
    }
    // Complex: code length code lengths in their order.
    const order = [18]u8{ 1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    var l1: [18]u8 = @splat(0);
    var total: u32 = 0;
    var nonzero: u32 = 0;
    var i: usize = hskip;
    while (i < 18 and total < 32) : (i += 1) {
        const c = try peekFixed(r);
        l1[order[i]] = c;
        if (c != 0) {
            total += @as(u32, 32) >> @intCast(c);
            nonzero += 1;
        }
    }
    // One code length symbol needs no full code space (Brotli, libjxl's
    // ReadHuffmanCode); more must fill it.
    if (nonzero == 0 or (nonzero > 1 and total != 32)) return error.Malformed;
    var l1code: Prefix = undefined;
    if (nonzero == 1) {
        for (l1, 0..) |c, s| if (c != 0) {
            l1code = .{ .only = @intCast(s) };
        };
    } else l1code = try Prefix.build(arena, &l1);

    var prev: u8 = 8;
    var prev_rep: i32 = 0;
    var n: usize = 0;
    var sum: u32 = 0;
    while (n < alphabet and sum < 1 << 15) {
        const code = try l1code.decode(r);
        if (code < 16) {
            lengths[n] = @intCast(code);
            n += 1;
            if (code != 0) {
                sum += @as(u32, 1 << 15) >> @intCast(code);
                prev = @intCast(code);
            }
            prev_rep = 0;
        } else if (code == 16) {
            if (prev_rep < 0) prev_rep = 0;
            const rep: i32 = (if (prev_rep > 0) 4 * prev_rep - 5 else 3) + @as(i32, @intCast(try r.u(2)));
            const add: usize = @intCast(rep - prev_rep);
            if (n + add > alphabet) return error.Malformed;
            sum += @intCast(((@as(u64, 1 << 15) * add) >> @intCast(prev)));
            @memset(lengths[n..][0..add], prev);
            n += add;
            prev_rep = rep;
        } else {
            if (prev_rep > 0) prev_rep = 0;
            const rep: i32 = (if (prev_rep < 0) 8 * prev_rep + 13 else -3) - @as(i32, @intCast(try r.u(3)));
            const add: usize = @intCast(prev_rep - rep);
            if (n + add > alphabet) return error.Malformed;
            @memset(lengths[n..][0..add], 0);
            n += add;
            prev_rep = rep;
        }
        if (sum > 1 << 15) return error.Malformed;
    }
    if (sum != 1 << 15) return error.Malformed;
    return Prefix.build(arena, lengths);
}

const Bucket = struct { cutoff: i16, offset: i16, symbol: i16 };

/// An ANS cluster: its distribution and alias table.
const Ans = struct { d: []const i16, aliases: []const Bucket };

fn readAnsTable(arena: std.mem.Allocator, r: *Reader, log_alpha: u5) Error![]i16 {
    const size = @as(usize, 1) << log_alpha;
    const d = try arena.alloc(i16, size);
    @memset(d, 0);
    switch (try r.u(2)) {
        1 => {
            const v = try r.u8v();
            if (v >= size) return error.Malformed;
            d[v] = dist_sum;
        },
        3 => {
            const v1 = try r.u8v();
            const v2 = try r.u8v();
            if (v1 == v2 or v1 >= size or v2 >= size) return error.Malformed;
            d[v1] = @intCast(try r.u(dist_bits));
            d[v2] = dist_sum - d[v1];
        },
        2 => {
            const alpha = try r.u8v() + 1;
            if (alpha > size) return error.Malformed;
            const each: i16 = @intCast(dist_sum / alpha);
            const extra = dist_sum % alpha;
            for (d[0..alpha], 0..) |*v, k| v.* = each + @as(i16, @intFromBool(k < extra));
        },
        else => {
            var len: u6 = 0;
            if (try r.flag()) {
                len = 1;
                if (try r.flag()) {
                    len = 2;
                    if (try r.flag()) len = 3;
                }
            }
            const shift = try r.u(len) + (@as(u32, 1) << @intCast(len)) - 1;
            if (shift > 13) return error.Malformed;
            const alpha = try r.u8v() + 3;
            var codes: [259]i32 = undefined;
            var ncodes: usize = 0;
            var omit_log: i32 = -1;
            var k: u32 = 0;
            while (k < alpha) {
                const code = try logCount(r);
                if (code < 13) {
                    k += 1;
                    codes[ncodes] = code;
                    ncodes += 1;
                    omit_log = @max(omit_log, code);
                } else {
                    const rep = try r.u8v() + 4;
                    k += rep;
                    codes[ncodes] = -@as(i32, @intCast(rep));
                    ncodes += 1;
                }
                if (ncodes >= codes.len) return error.Malformed;
            }
            if (k != alpha or omit_log < 0) return error.Malformed;
            var omit_pos: ?usize = null;
            var n: usize = 0;
            var total: i32 = 0;
            for (codes[0..ncodes]) |c0| {
                if (n >= size) break;
                var code = c0;
                if (code < 0) {
                    const prevv: i16 = if (n > 0) d[n - 1] else 0;
                    if (prevv < 0) return error.Malformed;
                    const reps: usize = @min(@as(usize, @intCast(-code)), size - n);
                    total += @as(i32, prevv) * @as(i32, @intCast(reps));
                    @memset(d[n..][0..reps], prevv);
                    n += reps;
                } else if (code == omit_log) {
                    omit_pos = n;
                    omit_log = -1;
                    d[n] = -1;
                    n += 1;
                } else if (code < 2) {
                    total += code;
                    d[n] = @intCast(code);
                    n += 1;
                } else {
                    code -= 1;
                    const bc: i32 = @min(@max(0, @as(i32, @intCast(shift)) - ((dist_bits - code) >> 1)), code);
                    const v: i32 = (@as(i32, 1) << @intCast(code)) + (@as(i32, @intCast(try r.u(@intCast(bc)))) << @intCast(code - bc));
                    total += v;
                    d[n] = @intCast(v);
                    n += 1;
                }
                if (total > dist_sum) return error.Malformed;
            }
            const op = omit_pos orelse return error.Malformed;
            if (total > dist_sum) return error.Malformed;
            d[op] = @intCast(dist_sum - total);
        },
    }
    return d;
}

/// kLogCountLut: four bits, and up to three more after `0001`.
fn logCount(r: *Reader) Error!i32 {
    const direct = [16]struct { i32, u3 }{
        .{ 10, 3 }, .{ -1, 4 }, .{ 7, 3 }, .{ 3, 4 }, .{ 6, 3 }, .{ 8, 3 }, .{ 9, 3 }, .{ 5, 4 },
        .{ 10, 3 }, .{ 4, 4 },  .{ 7, 3 }, .{ 1, 4 }, .{ 6, 3 }, .{ 8, 3 }, .{ 9, 3 }, .{ 2, 4 },
    };
    const avail: u6 = @intCast(@min(4, r.left()));
    const save = r.pos;
    const v = try r.u(avail);
    r.pos = save;
    const e = direct[v];
    if (e[1] > avail) return error.Truncated;
    r.pos += e[1];
    if (e[0] >= 0) return e[0];
    if (try r.u(1) == 1) return 0;
    if (try r.u(1) == 1) return 11;
    return if (try r.u(1) == 0) 12 else 13;
}

fn aliasTable(arena: std.mem.Allocator, d: []const i16, log_alpha: u5) Error![]Bucket {
    const log_bucket: u4 = @intCast(dist_bits - @as(u5, log_alpha));
    const bucket: i16 = @as(i16, 1) << log_bucket;
    const n = d.len;
    const b = try arena.alloc(Bucket, n);
    // One symbol takes it all.
    var first: ?usize = null;
    var count: usize = 0;
    for (d, 0..) |v, i| if (v != 0) {
        if (first == null) first = i;
        count += 1;
    };
    if (count == 1) {
        for (b, 0..) |*e, j| e.* = .{ .cutoff = 0, .offset = @intCast(j << log_bucket), .symbol = @intCast(first.?) };
        return b;
    }
    // Underfull and overfull stacks as linked lists through `offset`.
    var under: i16 = -1;
    var over: i16 = -1;
    for (b, 0..) |*e, i| {
        e.cutoff = d[i];
        e.symbol = @intCast(i);
        if (d[i] > bucket) {
            e.offset = over;
            over = @intCast(i);
        } else if (d[i] < bucket) {
            e.offset = under;
            under = @intCast(i);
        } else e.offset = 0;
    }
    while (over >= 0) {
        if (under < 0) return error.Malformed;
        const o: usize = @intCast(over);
        const u: usize = @intCast(under);
        const by = bucket - b[u].cutoff;
        const next_u = b[u].offset;
        b[o].cutoff -= by;
        b[u].symbol = over;
        b[u].offset = b[o].cutoff - b[u].cutoff;
        under = next_u;
        if (b[o].cutoff < bucket) {
            const next_o = b[o].offset;
            b[o].offset = under;
            under = over;
            over = next_o;
        } else if (b[o].cutoff == bucket) {
            const next_o = b[o].offset;
            b[o].offset = 0;
            over = next_o;
        }
    }
    if (under >= 0) return error.Malformed;
    return b;
}

const Cluster = struct {
    config: Hybrid = .{},
    prefix: Prefix = .{},
    ans: Ans = .{ .d = &.{}, .aliases = &.{} },
};

/// How a stream's contexts are coded.
pub const Spec = struct {
    num_dist: u32,
    lz77: bool,
    use_prefix: bool,
    min_symbol: u32 = std.math.maxInt(u32),
    min_length: u32 = 0,
    log_alpha: u5 = 0,
    lz_len: Hybrid = .{},
    map: []const u8,
    clusters: []Cluster,

    /// Reads a spec for `num_dist` contexts; `allow_lz77` false refuses
    /// LZ77 (a cluster map's own, as libjxl).
    pub fn read(arena: std.mem.Allocator, r: *Reader, num_dist_in: u32, allow_lz77: bool) Error!Spec {
        var s: Spec = .{ .num_dist = num_dist_in, .lz77 = try r.flag(), .use_prefix = false, .map = &.{}, .clusters = &.{} };
        if (s.lz77) {
            if (!allow_lz77) return error.Malformed;
            s.min_symbol = try r.u32of(224, 0, 512, 0, 4096, 0, 8, 15);
            s.min_length = try r.u32of(3, 0, 4, 0, 5, 2, 9, 8);
            s.lz_len = try readHybrid(r, 8);
            s.num_dist += 1;
        }
        const cm = try clusterMap(arena, r, s.num_dist, 256);
        s.map = cm.map;
        s.clusters = try arena.alloc(Cluster, cm.count);
        for (s.clusters) |*c| c.* = .{};
        s.use_prefix = try r.flag();
        if (s.use_prefix) {
            for (s.clusters) |*c| c.config = try readHybrid(r, 15);
            const sizes = try arena.alloc(u32, s.clusters.len);
            for (sizes) |*z| {
                z.* = 1;
                if (try r.flag()) {
                    const n: u6 = @intCast(try r.u(4));
                    z.* = 1 + (@as(u32, 1) << @intCast(n)) + try r.u(n);
                    if (z.* > 1 << 15) return error.Malformed;
                }
            }
            for (s.clusters, sizes) |*c, z| c.prefix = try readPrefix(arena, r, z);
        } else {
            s.log_alpha = @intCast(5 + try r.u(2));
            for (s.clusters) |*c| c.config = try readHybrid(r, s.log_alpha);
            for (s.clusters) |*c| {
                const d = try readAnsTable(arena, r, s.log_alpha);
                c.ans = .{ .d = d, .aliases = try aliasTable(arena, d, s.log_alpha) };
            }
        }
        return s;
    }
};

/// A cluster map of `num_dist` contexts into at most `max_clusters`
/// (256 for an entropy code's, 16 for VarDCT's block contexts).
pub fn clusterMap(arena: std.mem.Allocator, r: *Reader, num_dist: u32, max_clusters: u32) Error!struct { map: []u8, count: usize } {
    const map = try arena.alloc(u8, num_dist);
    @memset(map, 0);
    if (num_dist == 1) return .{ .map = map, .count = 1 };
    const max_allowed = @min(num_dist, max_clusters);
    if (try r.flag()) {
        const nbits: u6 = @intCast(try r.u(2));
        for (map) |*m| {
            const v = try r.u(nbits);
            if (v >= max_allowed) return error.Malformed;
            m.* = @intCast(v);
        }
    } else {
        const mtf = try r.flag();
        const spec = try Spec.read(arena, r, 1, num_dist > 2);
        var code: Code = .init(&spec);
        for (map) |*m| {
            const v = try code.read(arena, r, 0, 0);
            if (v >= max_allowed) return error.Malformed;
            m.* = @intCast(v);
        }
        try code.finish(r);
        if (mtf) {
            var order: [256]u8 = undefined;
            for (&order, 0..) |*o, i| o.* = @intCast(i);
            for (map) |*m| {
                const j = m.*;
                const moved = order[j];
                m.* = moved;
                var k: usize = j;
                while (k > 0) : (k -= 1) order[k] = order[k - 1];
                order[0] = moved;
            }
        }
    }
    var seen: [256]bool = @splat(false);
    for (map) |m| seen[m] = true;
    var count: usize = 0;
    while (count < 256 and seen[count]) count += 1;
    for (seen[count..]) |s| if (s) return error.Malformed;
    return .{ .map = map, .count = count };
}

const special_distances = [120]u8{
    0x71, 0x80, 0x81, 0x61, 0x72, 0x90, 0x82, 0x62, 0x91, 0x51, 0x92, 0x52,
    0x73, 0xa0, 0x83, 0x63, 0xa1, 0x41, 0x93, 0x53, 0xa2, 0x42, 0x74, 0xb0,
    0x84, 0x64, 0xb1, 0x31, 0xa3, 0x43, 0x94, 0x54, 0xb2, 0x32, 0x75, 0xa4,
    0x44, 0xb3, 0x33, 0xc0, 0x85, 0x65, 0xc1, 0x21, 0x95, 0x55, 0xc2, 0x22,
    0xb4, 0x34, 0xa5, 0x45, 0xc3, 0x23, 0x76, 0xd0, 0x86, 0x66, 0xd1, 0x11,
    0x96, 0x56, 0xd2, 0x12, 0xb5, 0x35, 0xc4, 0x24, 0xa6, 0x46, 0xd3, 0x13,
    0x77, 0xe0, 0x87, 0x67, 0xc5, 0x25, 0xe1, 0x01, 0xb6, 0x36, 0xd4, 0x14,
    0x97, 0x57, 0xe2, 0x02, 0xa7, 0x47, 0xe3, 0x03, 0xc6, 0x26, 0xd5, 0x15,
    0xf0, 0xb7, 0x37, 0xe4, 0x04, 0xf1, 0xf2, 0xd6, 0x16, 0xf3, 0xc7, 0x27,
    0xe5, 0x05, 0xf4, 0xd7, 0x17, 0xe6, 0x06, 0xf5, 0xe7, 0x07, 0xf6, 0xf7,
};

/// A stream decoded through a spec: its ANS state and LZ77 window.
pub const Code = struct {
    spec: *const Spec,
    ans_state: u32 = 0,
    window: []u32 = &.{},
    to_copy: u32 = 0,
    copy_pos: u32 = 0,
    decoded: u32 = 0,

    pub fn init(spec: *const Spec) Code {
        return .{ .spec = spec };
    }

    fn token(c: *Code, r: *Reader, cl: *const Cluster) Error!u32 {
        const s = c.spec;
        if (s.use_prefix) return try cl.prefix.decode(r);
        if (c.ans_state == 0) {
            c.ans_state = try r.u(16);
            c.ans_state |= try r.u(16) << 16;
        }
        const log_bucket: u4 = @intCast(dist_bits - @as(u5, s.log_alpha));
        const index = c.ans_state & 0xfff;
        const i = index >> log_bucket;
        const pos: i32 = @intCast(index & ((@as(u32, 1) << log_bucket) - 1));
        const b = cl.ans.aliases[i];
        const sym: usize = if (pos < b.cutoff) i else @intCast(b.symbol);
        const off: i32 = if (pos < b.cutoff) 0 else b.offset;
        const d = cl.ans.d[sym];
        if (d <= 0) return error.Malformed;
        const next: i64 = @as(i64, d) * (c.ans_state >> 12) + off + pos;
        c.ans_state = @intCast(next & 0xffff_ffff);
        if (c.ans_state < 1 << 16) c.ans_state = (c.ans_state << 16) | try r.u(16);
        return @intCast(sym);
    }

    fn ensureWindow(c: *Code, arena: std.mem.Allocator) Error!void {
        if (c.window.len != 0) return;
        c.window = try arena.alloc(u32, window_len);
        @memset(c.window, 0);
    }

    fn remember(c: *Code, arena: std.mem.Allocator, v: u32) Error!void {
        try c.ensureWindow(arena);
        c.window[c.decoded & (window_len - 1)] = v;
        c.decoded +%= 1;
    }

    /// The next value in context `ctx` (`DecodeHybridVarLenUint`).
    /// `dist_mult` is the image width for Modular's LZ77 (0 elsewhere),
    /// already clamped to `max_dist_mult`.
    pub fn read(c: *Code, arena: std.mem.Allocator, r: *Reader, ctx: u32, dist_mult: u32) Error!u32 {
        const s = c.spec;
        if (c.to_copy > 0) {
            c.to_copy -= 1;
            const v = c.window[c.copy_pos & (window_len - 1)];
            c.copy_pos +%= 1;
            try c.remember(arena, v);
            return v;
        }
        if (ctx >= s.num_dist) return error.Malformed;
        const cl = &s.clusters[s.map[ctx]];
        var t = try c.token(r, cl);
        if (s.lz77 and t >= s.min_symbol) {
            const lz = &s.clusters[s.map[s.num_dist - 1]];
            const len = try hybridValue(r, t - s.min_symbol, s.lz_len) + s.min_length;
            t = try c.token(r, lz);
            var dist: u32 = try hybridValue(r, t, lz.config);
            if (dist_mult == 0) {
                dist += 1;
            } else if (dist >= 120) {
                dist -= 119;
            } else {
                const sp: i32 = special_distances[dist];
                dist = @intCast(@max(1, ((sp >> 4) - 7) + @as(i32, @intCast(dist_mult)) * (sp & 7)));
            }
            // A copy before anything was decoded copies zeros (J40's).
            dist = @min(dist, c.decoded, window_len);
            if (len == 0) return error.Malformed;
            try c.ensureWindow(arena);
            c.copy_pos = c.decoded - dist;
            c.to_copy = len - 1;
            const v = c.window[c.copy_pos & (window_len - 1)];
            c.copy_pos +%= 1;
            try c.remember(arena, v);
            return v;
        }
        const v = try hybridValue(r, t, cl.config);
        if (s.lz77) try c.remember(arena, v);
        return v;
    }

    /// The stream's end: ANS's state back at its start.
    pub fn finish(c: *Code, r: *Reader) Error!void {
        if (c.spec.use_prefix) return;
        if (c.ans_state == 0) {
            if (try r.u(16) != ans_init_state & 0xffff) return error.Malformed;
            if (try r.u(16) != ans_init_state >> 16) return error.Malformed;
        } else if (c.ans_state != ans_init_state) return error.Malformed;
    }
};

const testing = std.testing;
const TestWriter = @import("headers.zig").TestWriter;

test "jxl entropy: hybrid integers split as the config says" {
    var w: TestWriter = .{};
    w.put(4, 3); // split_exp 4 of log 4? atMost(4) reads 3 bits
    var r: Reader = .init(w.bytes());
    const h = try readHybrid(&r, 4);
    try testing.expectEqual(@as(u5, 4), h.split_exp);
    var q: Reader = .init(&.{0});
    try testing.expectEqual(@as(u32, 9), try hybridValue(&q, 9, h));
    // token 16 = split: midbits 4, value 1MMMM = 16 + mid.
    var m: TestWriter = .{};
    m.put(5, 4);
    var mr: Reader = .init(m.bytes());
    try testing.expectEqual(@as(u32, 21), try hybridValue(&mr, 16, h));
    try testing.expectError(error.Malformed, hybridValue(&mr, h.max_token + 1, h));
}

test "jxl entropy: simple prefix codes and canonical order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var w: TestWriter = .{};
    w.put(1, 2); // simple
    w.put(2, 2); // three symbols
    w.put(5, 3); // atMost(7): 3 bits
    w.put(2, 3);
    w.put(7, 3);
    // lengths: 5 → 1, 2 → 2, 7 → 2: canonical codes 5=0, 2=10, 7=11 (MSB first).
    w.put(0, 1);
    w.put(1, 1);
    w.put(0, 1);
    w.put(1, 1);
    w.put(1, 1);
    var r: Reader = .init(w.bytes());
    const p = try readPrefix(arena, &r, 8);
    try testing.expectEqual(@as(u16, 5), try p.decode(&r));
    try testing.expectEqual(@as(u16, 2), try p.decode(&r));
    try testing.expectEqual(@as(u16, 7), try p.decode(&r));
}

test "jxl entropy: an alias table maps every state to a symbol with its share" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var d: [32]i16 = @splat(0);
    d[0] = 2048;
    d[1] = 1024;
    d[2] = 1000;
    d[3] = 24;
    const b = try aliasTable(arena, &d, 5);
    // Each symbol's states, counted over the 4096 indexes, equal its share.
    var got: [32]u32 = @splat(0);
    for (0..4096) |index| {
        const i = index >> 7;
        const pos: i32 = @intCast(index & 127);
        const sym: usize = if (pos < b[i].cutoff) i else @intCast(b[i].symbol);
        got[sym] += 1;
    }
    for (d, got) |want, g| try testing.expectEqual(@as(u32, @intCast(want)), g);
}

test "jxl entropy: review of #974: a complex prefix code whose code lengths use one symbol" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The fixed code length code (l0_table) for a symbol: its bits.
    const put = struct {
        fn f(w: *TestWriter, sym: u8) void {
            for (l0_table, 0..) |e, v| if (e[0] == sym and v < (@as(usize, 1) << @intCast(e[1]))) {
                w.put(v, @intCast(e[1]));
                return;
            };
            unreachable;
        }
    }.f;
    var w: TestWriter = .{};
    w.put(0, 2); // complex, no skip
    // Code length symbols in order 1, 2, 3, ...: only 3 has a length.
    put(&w, 0);
    put(&w, 0);
    put(&w, 1);
    for (0..15) |_| put(&w, 0);
    // Every symbol's length is then 3 with no bits read: eight of 3.
    w.put(0b101, 3);
    var r: Reader = .init(w.bytes());
    const p = try readPrefix(arena, &r, 8);
    _ = try p.decode(&r);
}
