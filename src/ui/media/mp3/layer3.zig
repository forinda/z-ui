// SPDX-License-Identifier: MIT

//! MPEG-1, 2 and 2.5 Audio Layer III frames decoded to samples (#1096), after minimp3 (Lieff, CC0 1.0: public
//! domain), whose scalar decoder this follows step by step: the frame header, side information, the bit
//! reservoir, scalefactors (MPEG-1's and MPEG-2's), Huffman decoding of the big-values and count1 regions,
//! requantization, mid/side and intensity stereo, short-block reordering, alias reduction, the IMDCT with window
//! switching, and the polyphase synthesis filterbank. Every read is checked against the frame: a hostile frame
//! decodes to something or nothing, never out of bounds.
//!
//! Specification: ISO/IEC 11172-3 § 2.4 and ISO/IEC 13818-3 § 2.4 (the LSF extensions); minimp3:
//! https://github.com/lieff/minimp3.

const std = @import("std");
const t = @import("tables.zig");

/// A frame header's four bytes (ISO/IEC 11172-3 § 2.4.1.3).
pub const Header = struct {
    b: [4]u8,

    /// Layer III only, MPEG-1, 2 or 2.5, not free format nor a reserved bit rate or sample rate.
    pub fn valid(h: Header) bool {
        return h.b[0] == 0xff and ((h.b[1] & 0xf0) == 0xf0 or (h.b[1] & 0xfe) == 0xe2) and
            h.layerBits() == 1 and h.b[2] >> 4 != 15 and h.b[2] >> 4 != 0 and (h.b[2] >> 2) & 3 != 3;
    }
    fn layerBits(h: Header) u8 {
        return (h.b[1] >> 1) & 3;
    }
    /// Whether `o` is a frame of the same stream: version, layer and sample rate alike (minimp3's
    /// `hdr_compare`).
    pub fn sameStream(h: Header, o: Header) bool {
        return o.valid() and (h.b[1] ^ o.b[1]) & 0xfe == 0 and (h.b[2] ^ o.b[2]) & 0x0c == 0;
    }
    pub fn mpeg1(h: Header) bool {
        return h.b[1] & 0x8 != 0;
    }
    fn notMpeg25(h: Header) bool {
        return h.b[1] & 0x10 != 0;
    }
    pub fn mono(h: Header) bool {
        return h.b[3] & 0xc0 == 0xc0;
    }
    pub fn channels(h: Header) u8 {
        return if (h.mono()) 1 else 2;
    }
    fn msStereo(h: Header) bool {
        return h.b[3] & 0xe0 == 0x60;
    }
    /// Intensity stereo: joint stereo with its mode extension's bit; a mono frame's extension bits mean nothing.
    fn iStereo(h: Header) bool {
        return h.b[3] & 0xd0 == 0x50;
    }
    fn testMs(h: Header) bool {
        return h.b[3] & 0x20 != 0;
    }
    fn crc(h: Header) bool {
        return h.b[1] & 1 == 0;
    }
    /// The sample rate index across versions: 0..2 MPEG-2.5, 3..5 MPEG-2, 6..8 MPEG-1.
    fn myRate(h: Header) u8 {
        return ((h.b[2] >> 2) & 3) + (((h.b[1] >> 3) & 1) + ((h.b[1] >> 4) & 1)) * 3;
    }
    pub fn bitrateKbps(h: Header) u32 {
        const half = [2][15]u8{
            .{ 0, 4, 8, 12, 16, 20, 24, 28, 32, 40, 48, 56, 64, 72, 80 },
            .{ 0, 16, 20, 24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160 },
        };
        return 2 * @as(u32, half[@intFromBool(h.mpeg1())][h.b[2] >> 4]);
    }
    pub fn sampleRate(h: Header) u32 {
        const hz = [3]u32{ 44100, 48000, 32000 };
        return hz[(h.b[2] >> 2) & 3] >> @intFromBool(!h.mpeg1()) >> @intFromBool(!h.notMpeg25());
    }
    /// Samples a channel: 1152 for MPEG-1, 576 for MPEG-2 and 2.5.
    pub fn samples(h: Header) u32 {
        return if (h.mpeg1()) 1152 else 576;
    }
    /// The frame's bytes, the header and the padding slot included.
    pub fn frameBytes(h: Header) u32 {
        return h.samples() * h.bitrateKbps() * 125 / h.sampleRate() + @as(u32, (h.b[2] >> 1) & 1);
    }
};

const short_block = 2;
const stop_block = 3;
const max_reservoir = 511;
/// The largest Layer III frame: 1152 samples at 320 kbit/s and 32 kHz, padded.
pub const max_frame = 1441;
/// Samples a frame makes, all channels.
pub const max_frame_samples = 1152 * 2;

const GrInfo = struct {
    sfb: []const u8 = &.{},
    part_23_length: u16 = 0,
    big_values: u16 = 0,
    scalefac_compress: u16 = 0,
    global_gain: u8 = 0,
    block_type: u8 = 0,
    mixed: bool = false,
    n_long_sfb: u8 = 0,
    n_short_sfb: u8 = 0,
    table_select: [3]u8 = .{ 0, 0, 0 },
    region_count: [3]u8 = .{ 0, 0, 0 },
    subblock_gain: [3]u8 = .{ 0, 0, 0 },
    preflag: bool = false,
    scalefac_scale: u8 = 0,
    count1_table: bool = false,
    scfsi: u8 = 0,
};

/// Bits most significant first; a read past `limit` gives 0 (and the position past it, which callers check).
const Bits = struct {
    buf: []const u8,
    pos: usize = 0,
    limit: usize,

    fn init(buf: []const u8) Bits {
        return .{ .buf = buf, .limit = buf.len * 8 };
    }
    fn get(bs: *Bits, n: u5) u32 {
        if (n == 0) return 0;
        const start = bs.pos;
        bs.pos += n;
        if (bs.pos > bs.limit) return 0;
        var v: u32 = 0;
        var i = start;
        while (i < bs.pos) : (i += 1) v = (v << 1) | ((bs.buf[i >> 3] >> @intCast(7 - (i & 7))) & 1);
        return v;
    }
};

/// One stream's state between frames: the overlap of the IMDCT, the synthesis filterbank's history, the bit
/// reservoir.
pub const Decoder = struct {
    overlap: [2][9 * 32]f32 = @splat(@splat(0)),
    qmf: [15 * 2 * 32]f32 = @splat(0),
    reserv: usize = 0,
    reserv_buf: [max_reservoir]u8 = undefined,
    /// The scratch of a frame, kept here so a frame decodes without a large stack.
    s: Scratch = undefined,

    const Scratch = struct {
        maindata: [max_reservoir + max_frame]u8,
        gr: [4]GrInfo,
        grbuf: [2][576]f32,
        scf: [40]f32,
        syn: [(18 + 15) * 64]f32,
        ist_pos: [2][39]u8,
    };

    /// Forgets the reservoir and the filters' history: after a seek, or a frame lost.
    pub fn reset(d: *Decoder) void {
        d.overlap = @splat(@splat(0));
        d.qmf = @splat(0);
        d.reserv = 0;
    }

    /// The frame `frame` (its header first, `Header.frameBytes` long) decoded into `out` (interleaved, -1..1 a
    /// sample but for overshoot, which the caller holds): the samples a channel it made, 0 when its side
    /// information doesn't read or its reservoir isn't there (the reservoir kept either way, as minimp3).
    pub fn decode(d: *Decoder, frame: []const u8, out: []f32) usize {
        const h: Header = .{ .b = frame[0..4].* };
        const nch: usize = h.channels();
        std.debug.assert(out.len >= h.samples() * nch);
        var bs = Bits.init(frame[4..]);
        if (h.crc()) _ = bs.get(16);
        const s = &d.s;
        s.ist_pos = @splat(@splat(0));
        const main_data_begin = sideInfo(&bs, &s.gr, h) orelse {
            d.reset();
            return 0;
        };
        if (bs.pos > bs.limit) {
            d.reset();
            return 0;
        }
        // The reservoir before this frame's main data (§ 2.4.3.1).
        const frame_bytes = (bs.limit - bs.pos) / 8;
        const have = @min(d.reserv, main_data_begin);
        @memcpy(s.maindata[0..have], d.reserv_buf[d.reserv - have .. d.reserv]);
        @memcpy(s.maindata[have..][0..frame_bytes], bs.buf[bs.pos / 8 ..][0..frame_bytes]);
        var main = Bits.init(s.maindata[0 .. have + frame_bytes]);
        const ok = d.reserv >= main_data_begin;
        var made: usize = 0;
        if (ok) {
            const grs: usize = if (h.mpeg1()) 2 else 1;
            for (0..grs) |igr| {
                s.grbuf = @splat(@splat(0));
                d.granule(h, &main, s.gr[igr * nch ..][0..nch], nch);
                synthGranule(&d.qmf, &s.grbuf, nch, out[igr * 576 * nch ..][0 .. 576 * nch], &s.syn);
            }
            made = h.samples();
        }
        // What's left of this frame's main data, the next frames' reservoir.
        var pos = (main.pos + 7) / 8;
        var remains: usize = if (main.limit / 8 > pos) main.limit / 8 - pos else 0;
        if (remains > max_reservoir) {
            pos += remains - max_reservoir;
            remains = max_reservoir;
        }
        std.mem.copyForwards(u8, d.reserv_buf[0..remains], s.maindata[pos..][0..remains]);
        d.reserv = remains;
        return made;
    }

    fn granule(d: *Decoder, h: Header, bs: *Bits, gr: []const GrInfo, nch: usize) void {
        const s = &d.s;
        for (0..nch) |ch| {
            const limit = bs.pos + gr[ch].part_23_length;
            decodeScalefactors(h, &s.ist_pos[ch], bs, &gr[ch], &s.scf, ch);
            huffman(&s.grbuf[ch], bs, &gr[ch], &s.scf, limit);
        }
        if (h.iStereo()) {
            intensityStereo(&s.grbuf, &s.ist_pos[1], gr, h);
        } else if (h.msStereo()) {
            midSide(&s.grbuf, 0, 576);
        }
        for (0..nch) |ch| {
            const g = &gr[ch];
            var aa_bands: usize = 31;
            const n_long: usize = (if (g.mixed) @as(usize, 2) else 0) << @intFromBool(h.myRate() == 2);
            if (g.n_short_sfb != 0) {
                aa_bands = n_long -| 1;
                reorder(s.grbuf[ch][n_long * 18 ..], &s.syn, g.sfb[g.n_long_sfb..]);
            }
            antialias(&s.grbuf[ch], aa_bands);
            imdctGranule(&s.grbuf[ch], &d.overlap[ch], g.block_type, n_long);
            changeSign(&s.grbuf[ch]);
        }
    }
};

/// The side information (§ 2.4.1.7): main_data_begin, or null when it can't be right.
fn sideInfo(bs: *Bits, grs: *[4]GrInfo, h: Header) ?usize {
    var gr_count: usize = if (h.mono()) 1 else 2;
    var sr = h.myRate();
    sr -= @intFromBool(sr != 0);
    var main_data_begin: usize = undefined;
    var scfsi: u32 = 0;
    if (h.mpeg1()) {
        gr_count *= 2;
        main_data_begin = bs.get(9);
        scfsi = bs.get(@intCast(7 + gr_count));
    } else {
        main_data_begin = bs.get(@intCast(8 + gr_count)) >> @intCast(gr_count);
    }
    var part_23_sum: usize = 0;
    for (grs[0..gr_count]) |*gr| {
        if (h.mono()) scfsi <<= 4;
        gr.* = .{};
        gr.part_23_length = @intCast(bs.get(12));
        part_23_sum += gr.part_23_length;
        gr.big_values = @intCast(bs.get(9));
        if (gr.big_values > 288) return null;
        gr.global_gain = @intCast(bs.get(8));
        gr.scalefac_compress = @intCast(bs.get(if (h.mpeg1()) 4 else 9));
        gr.sfb = &t.sfb_long[sr];
        gr.n_long_sfb = 22;
        gr.n_short_sfb = 0;
        var tables: u32 = undefined;
        if (bs.get(1) != 0) {
            gr.block_type = @intCast(bs.get(2));
            if (gr.block_type == 0) return null;
            gr.mixed = bs.get(1) != 0;
            gr.region_count = .{ 7, 255, 0 };
            if (gr.block_type == short_block) {
                scfsi &= 0x0f0f;
                if (!gr.mixed) {
                    gr.region_count[0] = 8;
                    gr.sfb = &t.sfb_short[sr];
                    gr.n_long_sfb = 0;
                    gr.n_short_sfb = 39;
                } else {
                    gr.sfb = &t.sfb_mixed[sr];
                    gr.n_long_sfb = if (h.mpeg1()) 8 else 6;
                    gr.n_short_sfb = 30;
                }
            }
            tables = bs.get(10) << 5;
            for (&gr.subblock_gain) |*g| g.* = @intCast(bs.get(3));
        } else {
            tables = bs.get(15);
            gr.region_count = .{ @intCast(bs.get(4)), @intCast(bs.get(3)), 255 };
        }
        gr.table_select = .{ @intCast(tables >> 10), @intCast((tables >> 5) & 31), @intCast(tables & 31) };
        gr.preflag = if (h.mpeg1()) bs.get(1) != 0 else gr.scalefac_compress >= 500;
        gr.scalefac_scale = @intCast(bs.get(1));
        gr.count1_table = bs.get(1) != 0;
        gr.scfsi = @intCast((scfsi >> 12) & 15);
        scfsi <<= 4;
    }
    if (part_23_sum + bs.pos > bs.limit + main_data_begin * 8) return null;
    return main_data_begin;
}

fn readScalefactors(scf: []u8, ist_pos: []u8, scf_size: [4]u8, scf_count: []const u8, bs: *Bits, scfsi_in: i32) void {
    var scfsi = scfsi_in;
    var at: usize = 0;
    var i: usize = 0;
    while (i < 4 and scf_count[i] != 0) : ({
        i += 1;
        scfsi *%= 2;
    }) {
        const cnt = scf_count[i];
        if (scfsi & 8 != 0) {
            @memcpy(scf[at..][0..cnt], ist_pos[at..][0..cnt]);
        } else {
            const bits = scf_size[i];
            if (bits == 0) {
                @memset(scf[at..][0..cnt], 0);
                @memset(ist_pos[at..][0..cnt], 0);
            } else {
                const top: i32 = if (scfsi < 0) (@as(i32, 1) << @intCast(bits)) - 1 else -1;
                for (0..cnt) |k| {
                    const v: i32 = @intCast(bs.get(@intCast(bits)));
                    ist_pos[at + k] = if (v == top) 0xff else @intCast(v);
                    scf[at + k] = @intCast(v);
                }
            }
        }
        at += cnt;
    }
    scf[at] = 0;
    scf[at + 1] = 0;
    scf[at + 2] = 0;
}

/// y times 2^(-exp_q2/4), in steps the float holds.
fn ldexpQ2(y_in: f32, exp_in: i32) f32 {
    var y = y_in;
    var exp_q2 = exp_in;
    while (true) {
        const e = @min(30 * 4, exp_q2);
        y *= t.expfrac[@intCast(e & 3)] * @as(f32, @floatFromInt(@as(u32, 1) << 30 >> @intCast(e >> 2)));
        exp_q2 -= e;
        if (exp_q2 <= 0) break;
    }
    return y;
}

const bits_dequantizer_out = -1;
const max_scf = 255 + bits_dequantizer_out * 4 - 210;
const max_scfi = (max_scf + 3) & ~@as(i32, 3);

fn decodeScalefactors(h: Header, ist_pos: *[39]u8, bs: *Bits, gr: *const GrInfo, scf: *[40]f32, ch: usize) void {
    var part: []const u8 = &t.scf_partitions[@as(usize, @intFromBool(gr.n_short_sfb != 0)) + @intFromBool(gr.n_long_sfb == 0)];
    var scf_size: [4]u8 = undefined;
    var iscf: [40]u8 = undefined;
    const shift: u3 = @intCast(gr.scalefac_scale + 1);
    var scfsi: i32 = gr.scfsi;
    if (h.mpeg1()) {
        const p = t.scfc_decode[gr.scalefac_compress];
        scf_size = .{ p >> 2, p >> 2, p & 3, p & 3 };
    } else {
        const ist: usize = @intFromBool(h.iStereo() and ch != 0);
        var sfc: i32 = gr.scalefac_compress >> @intCast(ist);
        var k: usize = ist * 3 * 4;
        while (sfc >= 0) : (k += 4) {
            var modprod: i32 = 1;
            var i: usize = 4;
            while (i > 0) {
                i -= 1;
                scf_size[i] = @intCast(@mod(@divTrunc(sfc, modprod), t.mpeg2_mod[k + i]));
                modprod *= t.mpeg2_mod[k + i];
            }
            sfc -= modprod;
        }
        part = part[k..];
        scfsi = -16;
    }
    readScalefactors(&iscf, ist_pos, scf_size, part, bs, scfsi);
    if (gr.n_short_sfb != 0) {
        const sh: u3 = 3 - shift;
        var i: usize = 0;
        while (i < gr.n_short_sfb) : (i += 3) {
            for (0..3) |w| iscf[gr.n_long_sfb + i + w] +%= gr.subblock_gain[w] << sh;
        }
    } else if (gr.preflag) {
        for (t.preamp, 0..) |p, i| iscf[11 + i] +%= p;
    }
    const gain_exp: i32 = @as(i32, gr.global_gain) + bits_dequantizer_out * 4 - 210 - (if (h.msStereo()) @as(i32, 2) else 0);
    const gain = ldexpQ2(@floatFromInt(@as(u32, 1) << (max_scfi / 4)), max_scfi - gain_exp);
    for (0..@as(usize, gr.n_long_sfb) + gr.n_short_sfb) |i| scf[i] = ldexpQ2(gain, @as(i32, iscf[i]) << shift);
}

fn pow43(x_in: i32) f32 {
    var x = x_in;
    if (x < 129) return t.pow43[@intCast(16 + x)];
    var mult: f32 = 256;
    if (x < 1024) {
        mult = 16;
        x <<= 3;
    }
    const sign = 2 * x & 64;
    const frac = @as(f32, @floatFromInt((x & 63) - sign)) / @as(f32, @floatFromInt((x & ~@as(i32, 63)) + sign));
    return t.pow43[@intCast(16 + ((x + sign) >> 6))] * (1.0 + frac * ((4.0 / 3.0) + frac * (2.0 / 9.0))) * mult;
}

/// The Huffman-coded spectrum (§ 2.4.2.7), requantized by the scalefactors: big values, then count1, to
/// `limit` (the granule's last bit). minimp3's bit cache, read past the data as zeros.
fn huffman(dst: *[576]f32, bs: *Bits, gr: *const GrInfo, scf: *const [40]f32, limit: usize) void {
    const buf = bs.buf;
    const end = bs.limit / 8;
    var next: usize = bs.pos / 8;
    var cache: u32 = 0;
    var sh: i32 = @as(i32, @intCast(bs.pos & 7)) - 8;
    for (0..4) |k| cache = (cache << 8) | (if (next + k < end) buf[next + k] else 0);
    cache <<= @intCast(bs.pos & 7);
    next += 4;
    const Cache = struct {
        fn pos(nx: usize, s: i32) isize {
            return @as(isize, @intCast(nx * 8)) - 24 + s;
        }
    };
    const lim: isize = @intCast(limit);
    var at: usize = 0; // into dst
    var sfb_i: usize = 0;
    var scf_i: usize = 0;
    var one: f32 = 0;
    var ireg: usize = 0;
    var big: i32 = gr.big_values;

    big: while (big > 0 and Cache.pos(next, sh) <= lim and ireg < 3) {
        const tab = gr.table_select[ireg];
        var sfb_cnt: i32 = gr.region_count[ireg];
        ireg += 1;
        const base: usize = @intCast(t.table_index[tab]);
        const linbits: u5 = @intCast(t.linbits[tab]);
        while (true) {
            if (sfb_i >= gr.sfb.len or gr.sfb[sfb_i] == 0) break :big;
            const np: i32 = gr.sfb[sfb_i] / 2;
            sfb_i += 1;
            var pairs = @min(big, np);
            one = scf[scf_i];
            scf_i += 1;
            while (pairs > 0) : (pairs -= 1) {
                var w: u5 = 5;
                var idx: usize = base + (cache >> 27);
                if (idx >= t.huffman.len) break :big;
                var leaf: i32 = t.huffman[idx];
                if (Cache.pos(next, sh) > lim) break;
                while (leaf < 0) {
                    cache <<= w;
                    sh += w;
                    w = @intCast(leaf & 7);
                    if (w == 0) break :big;
                    const off: isize = @as(isize, @intCast(cache >> @intCast(32 - @as(u6, w)))) - (leaf >> 3);
                    idx = @intCast(@as(isize, @intCast(base)) + off);
                    if (idx >= t.huffman.len) break :big;
                    leaf = t.huffman[idx];
                }
                if (leaf >> 8 >= 32) break :big;
                const len: u5 = @intCast(leaf >> 8);
                cache = if (len == 0) cache else cache << len;
                sh += len;
                for (0..2) |_| {
                    if (at >= 576) break :big;
                    var lsb: i32 = leaf & 0x0f;
                    if (lsb == 15 and linbits != 0) {
                        lsb += @intCast(cache >> @intCast(32 - @as(u6, linbits)));
                        cache <<= linbits;
                        sh += linbits;
                        refill(&cache, &sh, &next, buf, end);
                        dst[at] = one * pow43(lsb) * (if (@as(i32, @bitCast(cache)) < 0) @as(f32, -1) else 1);
                    } else {
                        dst[at] = t.pow43[@intCast(16 + lsb - 16 * @as(i32, @intCast(cache >> 31)))] * one;
                    }
                    if (lsb != 0) {
                        cache <<= 1;
                        sh += 1;
                    }
                    at += 1;
                    leaf >>= 4;
                }
                refill(&cache, &sh, &next, buf, end);
            }
            big -= np;
            sfb_cnt -= 1;
            if (big <= 0 or sfb_cnt < 0) break;
        }
    }

    // Count1: quadruples of -1, 0, 1 to the granule's last bit or the last band.
    var np: i32 = 1 - big;
    const count1: []const u8 = if (gr.count1_table) &t.count1_b else &t.count1_a;
    c1: while (at < 576) : (at += 4) {
        var leaf: u32 = count1[cache >> 28];
        if (leaf & 8 == 0) {
            const width: u5 = @intCast(leaf & 3);
            if (width == 0) break;
            const idx = (leaf >> 3) + (cache << 4 >> @intCast(32 - @as(u6, width)));
            if (idx >= count1.len) break;
            leaf = count1[idx];
        }
        const len: u5 = @intCast(leaf & 7);
        if (len != 0) cache <<= len;
        sh += len;
        if (Cache.pos(next, sh) > lim) break;
        inline for (0..2) |half| {
            np -= 1;
            if (np == 0) {
                if (sfb_i >= gr.sfb.len) break :c1;
                np = gr.sfb[sfb_i] / 2;
                sfb_i += 1;
                if (np == 0) break :c1;
                if (scf_i >= scf.len) break :c1;
                one = scf[scf_i];
                scf_i += 1;
            }
            inline for (0..2) |q| {
                const s = half * 2 + q;
                if (leaf & (128 >> s) != 0 and at + s < 576) {
                    dst[at + s] = if (@as(i32, @bitCast(cache)) < 0) -one else one;
                    cache <<= 1;
                    sh += 1;
                }
            }
        }
        refill(&cache, &sh, &next, buf, end);
    }
    bs.pos = limit;
}

/// minimp3's CHECK_BITS: whole bytes into the cache while it has room; past the data, zeros.
fn refill(cache: *u32, sh: *i32, next: *usize, buf: []const u8, end: usize) void {
    while (sh.* >= 0 and next.* < end) {
        cache.* |= @as(u32, buf[next.*]) << @intCast(sh.*);
        next.* += 1;
        sh.* -= 8;
    }
}

fn midSide(grbuf: *[2][576]f32, from: usize, n: usize) void {
    for (from..from + n) |i| {
        const a = grbuf[0][i];
        const b = grbuf[1][i];
        grbuf[0][i] = a + b;
        grbuf[1][i] = a - b;
    }
}

fn intensityBand(grbuf: *[2][576]f32, from: usize, n: usize, kl: f32, kr: f32) void {
    for (from..from + n) |i| {
        grbuf[1][i] = grbuf[0][i] * kr;
        grbuf[0][i] = grbuf[0][i] * kl;
    }
}

fn stereoTopBand(right: *const [576]f32, sfb: []const u8, nbands: usize, max_band: *[3]i32) void {
    max_band.* = .{ -1, -1, -1 };
    var at: usize = 0;
    for (0..nbands) |i| {
        var k: usize = 0;
        while (k < sfb[i]) : (k += 2) {
            if (right[at + k] != 0 or right[at + k + 1] != 0) {
                max_band[i % 3] = @intCast(i);
                break;
            }
        }
        at += sfb[i];
    }
}

fn stereoProcess(grbuf: *[2][576]f32, ist_pos: *const [39]u8, sfb: []const u8, h: Header, max_band: [3]i32, mpeg2_sh: u1) void {
    const max_pos: u32 = if (h.mpeg1()) 7 else 64;
    var at: usize = 0;
    var i: usize = 0;
    while (i < sfb.len and sfb[i] != 0) : (i += 1) {
        const ipos: u32 = ist_pos[i];
        if (@as(i32, @intCast(i)) > max_band[i % 3] and ipos < max_pos) {
            const s: f32 = if (h.testMs()) 1.41421356 else 1;
            var kl: f32 = undefined;
            var kr: f32 = undefined;
            if (h.mpeg1()) {
                kl = t.pan[2 * ipos];
                kr = t.pan[2 * ipos + 1];
            } else {
                kl = 1;
                kr = ldexpQ2(1, @intCast(((ipos + 1) >> 1) << mpeg2_sh));
                if (ipos & 1 != 0) {
                    kl = kr;
                    kr = 1;
                }
            }
            intensityBand(grbuf, at, sfb[i], kl * s, kr * s);
        } else if (h.testMs()) {
            midSide(grbuf, at, sfb[i]);
        }
        at += sfb[i];
    }
}

fn intensityStereo(grbuf: *[2][576]f32, ist_pos: *[39]u8, gr: []const GrInfo, h: Header) void {
    var max_band: [3]i32 = undefined;
    const n_sfb: usize = @as(usize, gr[0].n_long_sfb) + gr[0].n_short_sfb;
    const max_blocks: usize = if (gr[0].n_short_sfb != 0) 3 else 1;
    stereoTopBand(&grbuf[1], gr[0].sfb, n_sfb, &max_band);
    if (gr[0].n_long_sfb != 0) {
        const m = @max(@max(max_band[0], max_band[1]), max_band[2]);
        max_band = .{ m, m, m };
    }
    for (0..max_blocks) |i| {
        const default_pos: u8 = if (h.mpeg1()) 3 else 0;
        const itop = n_sfb - max_blocks + i;
        const prev = itop - max_blocks;
        ist_pos[itop] = if (max_band[i] >= @as(i32, @intCast(prev))) default_pos else ist_pos[prev];
    }
    // The right channel's scalefac_compress picks MPEG-2's intensity step (13818-3 § 2.4.3.2).
    const sh: u1 = if (gr.len > 1) @intCast(gr[1].scalefac_compress & 1) else 0;
    stereoProcess(grbuf, ist_pos, gr[0].sfb, h, max_band, sh);
}

/// Short blocks' three windows interleaved per band (§ 2.4.3.4.8).
fn reorder(grbuf: []f32, scratch: *[(18 + 15) * 64]f32, sfb: []const u8) void {
    var src: usize = 0;
    var dst: usize = 0;
    var i: usize = 0;
    while (i < sfb.len and sfb[i] != 0) : (i += 3) {
        const len = sfb[i];
        for (0..len) |k| {
            scratch[dst] = grbuf[src + k];
            scratch[dst + 1] = grbuf[src + k + len];
            scratch[dst + 2] = grbuf[src + k + 2 * len];
            dst += 3;
        }
        src += 3 * @as(usize, len);
    }
    @memcpy(grbuf[0..dst], scratch[0..dst]);
}

fn antialias(grbuf: *[576]f32, nbands: usize) void {
    for (0..nbands) |b| {
        const g = grbuf[b * 18 ..];
        for (0..8) |i| {
            const u = g[18 + i];
            const d = g[17 - i];
            g[18 + i] = u * t.alias[0][i] - d * t.alias[1][i];
            g[17 - i] = u * t.alias[1][i] + d * t.alias[0][i];
        }
    }
}

fn dct3_9(y: *[9]f32) void {
    var s0 = y[0];
    var s2 = y[2];
    var s4 = y[4];
    var s6 = y[6];
    var s8 = y[8];
    var t0 = s0 + s6 * 0.5;
    s0 -= s6;
    var t4 = (s4 + s2) * 0.93969262;
    var t2 = (s8 + s2) * 0.76604444;
    s6 = (s4 - s8) * 0.17364818;
    s4 += s8 - s2;

    s2 = s0 - s4 * 0.5;
    y[4] = s4 + s0;
    s8 = t0 - t2 + s6;
    s0 = t0 - t4 + t2;
    s4 = t0 + t4 - s6;

    var s1 = y[1];
    var s3 = y[3];
    var s5 = y[5];
    var s7 = y[7];

    s3 *= 0.86602540;
    t0 = (s5 + s1) * 0.98480775;
    t4 = (s5 - s7) * 0.34202014;
    t2 = (s1 + s7) * 0.64278761;
    s1 = (s1 - s5 - s7) * 0.86602540;

    s5 = t0 - s3 - t2;
    s7 = t4 - s3 - t0;
    s3 = t4 + s3 - t2;

    y[0] = s4 - s7;
    y[1] = s2 + s1;
    y[2] = s0 - s3;
    y[3] = s8 + s5;
    y[5] = s8 - s5;
    y[6] = s0 + s3;
    y[7] = s2 - s1;
    y[8] = s4 + s7;
}

fn imdct36(grbuf: []f32, overlap: []f32, window: *const [18]f32, nbands: usize) void {
    for (0..nbands) |j| {
        const g = grbuf[j * 18 ..][0..18];
        const ov = overlap[j * 9 ..][0..9];
        var co: [9]f32 = undefined;
        var si: [9]f32 = undefined;
        co[0] = -g[0];
        si[0] = g[17];
        for (0..4) |i| {
            si[8 - 2 * i] = g[4 * i + 1] - g[4 * i + 2];
            co[1 + 2 * i] = g[4 * i + 1] + g[4 * i + 2];
            si[7 - 2 * i] = g[4 * i + 4] - g[4 * i + 3];
            co[2 + 2 * i] = -(g[4 * i + 3] + g[4 * i + 4]);
        }
        dct3_9(&co);
        dct3_9(&si);
        si[1] = -si[1];
        si[3] = -si[3];
        si[5] = -si[5];
        si[7] = -si[7];
        for (0..9) |i| {
            const o = ov[i];
            const sum = co[i] * t.twid9[9 + i] + si[i] * t.twid9[i];
            ov[i] = co[i] * t.twid9[i] - si[i] * t.twid9[9 + i];
            g[i] = o * window[i] - sum * window[9 + i];
            g[17 - i] = o * window[9 + i] + sum * window[i];
        }
    }
}

fn idct3(x0: f32, x1: f32, x2: f32, dst: *[3]f32) void {
    const m1 = x1 * 0.86602540;
    const a1 = x0 - x2 * 0.5;
    dst[1] = x0 + x2;
    dst[0] = a1 + m1;
    dst[2] = a1 - m1;
}

fn imdct12(x: []const f32, dst: []f32, overlap: []f32) void {
    var co: [3]f32 = undefined;
    var si: [3]f32 = undefined;
    idct3(-x[0], x[6] + x[3], x[12] + x[9], &co);
    idct3(x[15], x[12] - x[9], x[6] - x[3], &si);
    si[1] = -si[1];
    for (0..3) |i| {
        const o = overlap[i];
        const sum = co[i] * t.twid3[3 + i] + si[i] * t.twid3[i];
        overlap[i] = co[i] * t.twid3[i] - si[i] * t.twid3[3 + i];
        dst[i] = o * t.twid3[2 - i] - sum * t.twid3[5 - i];
        dst[5 - i] = o * t.twid3[5 - i] + sum * t.twid3[2 - i];
    }
}

fn imdctShort(grbuf: []f32, overlap: []f32, nbands: usize) void {
    for (0..nbands) |b| {
        const g = grbuf[b * 18 ..][0..18];
        const ov = overlap[b * 9 ..][0..9];
        var tmp: [18]f32 = g.*;
        @memcpy(g[0..6], ov[0..6]);
        imdct12(tmp[0..], g[6..12], ov[6..9]);
        imdct12(tmp[1..], g[12..18], ov[6..9]);
        imdct12(tmp[2..], ov[0..6], ov[6..9]);
    }
}

fn changeSign(grbuf: *[576]f32) void {
    var b: usize = 0;
    while (b < 32) : (b += 2) {
        const g = grbuf[18 + b * 18 ..][0..18];
        var i: usize = 1;
        while (i < 18) : (i += 2) g[i] = -g[i];
    }
}

fn imdctGranule(grbuf: *[576]f32, overlap: *[288]f32, block_type: u8, n_long: usize) void {
    if (n_long != 0) imdct36(grbuf, overlap, &t.mdct_window[0], n_long);
    const g = grbuf[18 * n_long ..];
    const o = overlap[9 * n_long ..];
    if (block_type == short_block) {
        imdctShort(g, o, 32 - n_long);
    } else {
        imdct36(g, o, &t.mdct_window[@intFromBool(block_type == stop_block)], 32 - n_long);
    }
}

/// The 32-point DCT-II of the polyphase filterbank, over `n` of each subband's samples.
fn dctII(grbuf: []f32, n: usize) void {
    for (0..n) |k| {
        var tt: [4][8]f32 = undefined;
        for (0..8) |i| {
            const x0 = grbuf[k + i * 18];
            const x1 = grbuf[k + (15 - i) * 18];
            const x2 = grbuf[k + (16 + i) * 18];
            const x3 = grbuf[k + (31 - i) * 18];
            const t0 = x0 + x3;
            const t1 = x1 + x2;
            const t2 = (x1 - x2) * t.sec[3 * i];
            const t3 = (x0 - x3) * t.sec[3 * i + 1];
            tt[0][i] = t0 + t1;
            tt[1][i] = (t0 - t1) * t.sec[3 * i + 2];
            tt[2][i] = t3 + t2;
            tt[3][i] = (t3 - t2) * t.sec[3 * i + 2];
        }
        for (&tt) |*x| {
            var x0 = x[0];
            var x1 = x[1];
            var x2 = x[2];
            var x3 = x[3];
            var x4 = x[4];
            var x5 = x[5];
            var x6 = x[6];
            var x7 = x[7];
            var xt = x0 - x7;
            x0 += x7;
            x7 = x1 - x6;
            x1 += x6;
            x6 = x2 - x5;
            x2 += x5;
            x5 = x3 - x4;
            x3 += x4;
            x4 = x0 - x3;
            x0 += x3;
            x3 = x1 - x2;
            x1 += x2;
            x[0] = x0 + x1;
            x[4] = (x0 - x1) * 0.70710677;
            x5 = x5 + x6;
            x6 = (x6 + x7) * 0.70710677;
            x7 = x7 + xt;
            x3 = (x3 + x4) * 0.70710677;
            x5 -= x7 * 0.198912367;
            x7 += x5 * 0.382683432;
            x5 -= x7 * 0.198912367;
            x0 = xt - x6;
            xt += x6;
            x[1] = (xt + x7) * 0.50979561;
            x[2] = (x4 + x3) * 0.54119611;
            x[3] = (x0 - x5) * 0.60134488;
            x[5] = (x0 + x5) * 0.89997619;
            x[6] = (x4 - x3) * 1.30656302;
            x[7] = (xt - x7) * 2.56291556;
        }
        var y = k;
        for (0..7) |i| {
            grbuf[y] = tt[0][i];
            grbuf[y + 18] = tt[2][i] + tt[3][i] + tt[3][i + 1];
            grbuf[y + 36] = tt[1][i] + tt[1][i + 1];
            grbuf[y + 54] = tt[2][i + 1] + tt[3][i] + tt[3][i + 1];
            y += 72;
        }
        grbuf[y] = tt[0][7];
        grbuf[y + 18] = tt[2][7] + tt[3][7];
        grbuf[y + 36] = tt[1][7];
        grbuf[y + 54] = tt[3][7];
    }
}

const scale = 1.0 / 32768.0;

fn synthPair(pcm: []f32, at: usize, nch: usize, lins: []const f32, z: usize) void {
    var a: f32 = (lins[z + 14 * 64] - lins[z]) * 29;
    a += (lins[z + 64] + lins[z + 13 * 64]) * 213;
    a += (lins[z + 12 * 64] - lins[z + 2 * 64]) * 459;
    a += (lins[z + 3 * 64] + lins[z + 11 * 64]) * 2037;
    a += (lins[z + 10 * 64] - lins[z + 4 * 64]) * 5153;
    a += (lins[z + 5 * 64] + lins[z + 9 * 64]) * 6574;
    a += (lins[z + 8 * 64] - lins[z + 6 * 64]) * 37489;
    a += lins[z + 7 * 64] * 75038;
    pcm[at] = a * scale;

    const z2 = z + 2;
    a = lins[z2 + 14 * 64] * 104;
    a += lins[z2 + 12 * 64] * 1567;
    a += lins[z2 + 10 * 64] * 9727;
    a += lins[z2 + 8 * 64] * 64019;
    a += lins[z2 + 6 * 64] * -9975;
    a += lins[z2 + 4 * 64] * -45;
    a += lins[z2 + 2 * 64] * 146;
    a += lins[z2] * -5;
    pcm[at + 16 * nch] = a * scale;
}

/// 64 samples of each channel: subbands' pairs `xl` (and the right channel 576 on) through the window into
/// `pcm` from `at`, the history in `lins` from `base`.
fn synth(gr: []const f32, xl: usize, pcm: []f32, at: usize, nch: usize, lins: []f32, base: usize) void {
    const xr = xl + 576 * (nch - 1);
    const dl = at;
    const dr = at + (nch - 1);
    const zlin = base + 15 * 64;

    lins[zlin + 4 * 15] = gr[xl + 18 * 16];
    lins[zlin + 4 * 15 + 1] = gr[xr + 18 * 16];
    lins[zlin + 4 * 15 + 2] = gr[xl];
    lins[zlin + 4 * 15 + 3] = gr[xr];

    lins[zlin + 4 * 31] = gr[xl + 1 + 18 * 16];
    lins[zlin + 4 * 31 + 1] = gr[xr + 1 + 18 * 16];
    lins[zlin + 4 * 31 + 2] = gr[xl + 1];
    lins[zlin + 4 * 31 + 3] = gr[xr + 1];

    synthPair(pcm, dr, nch, lins, base + 4 * 15 + 1);
    synthPair(pcm, dr + 32 * nch, nch, lins, base + 4 * 15 + 64 + 1);
    synthPair(pcm, dl, nch, lins, base + 4 * 15);
    synthPair(pcm, dl + 32 * nch, nch, lins, base + 4 * 15 + 64);

    var w: usize = 0;
    var ii: usize = 15;
    while (ii > 0) {
        ii -= 1;
        const i = ii;
        var a: [4]f32 = undefined;
        var b: [4]f32 = undefined;

        lins[zlin + 4 * i] = gr[xl + 18 * (31 - i)];
        lins[zlin + 4 * i + 1] = gr[xr + 18 * (31 - i)];
        lins[zlin + 4 * i + 2] = gr[xl + 1 + 18 * (31 - i)];
        lins[zlin + 4 * i + 3] = gr[xr + 1 + 18 * (31 - i)];
        lins[zlin + 4 * (i + 16)] = gr[xl + 1 + 18 * (1 + i)];
        lins[zlin + 4 * (i + 16) + 1] = gr[xr + 1 + 18 * (1 + i)];
        lins[zlin + 4 * i - 64 + 2] = gr[xl + 18 * (1 + i)];
        lins[zlin + 4 * i - 64 + 3] = gr[xr + 18 * (1 + i)];

        inline for (0..8) |k| {
            const w0 = t.synth_window[w];
            const w1 = t.synth_window[w + 1];
            w += 2;
            const vz = zlin + 4 * i - k * 64;
            const vy = zlin + 4 * i - (15 - k) * 64;
            for (0..4) |j| {
                const z = lins[vz + j];
                const y = lins[vy + j];
                if (k == 0) {
                    b[j] = z * w1 + y * w0;
                    a[j] = z * w0 - y * w1;
                } else if (k % 2 == 1) {
                    b[j] += z * w1 + y * w0;
                    a[j] += y * w1 - z * w0;
                } else {
                    b[j] += z * w1 + y * w0;
                    a[j] += z * w0 - y * w1;
                }
            }
        }
        pcm[dr + (15 - i) * nch] = a[1] * scale;
        pcm[dr + (17 + i) * nch] = b[1] * scale;
        pcm[dl + (15 - i) * nch] = a[0] * scale;
        pcm[dl + (17 + i) * nch] = b[0] * scale;
        pcm[dr + (47 - i) * nch] = a[3] * scale;
        pcm[dr + (49 + i) * nch] = b[3] * scale;
        pcm[dl + (47 - i) * nch] = a[2] * scale;
        pcm[dl + (49 + i) * nch] = b[2] * scale;
    }
}

fn synthGranule(qmf: *[960]f32, grbuf: *[2][576]f32, nch: usize, pcm: []f32, lins: *[(18 + 15) * 64]f32) void {
    const flat: *[1152]f32 = @ptrCast(grbuf);
    for (0..nch) |i| dctII(flat[576 * i ..][0..576], 18);
    @memcpy(lins[0 .. 15 * 64], qmf);
    @memset(lins[15 * 64 ..][0 .. 64 * 18], 0);
    var i: usize = 0;
    while (i < 18) : (i += 2) synth(flat, i, pcm, 32 * nch * i, nch, lins, i * 64);
    if (nch == 1) {
        var k: usize = 0;
        while (k < 15 * 64) : (k += 2) qmf[k] = lins[18 * 64 + k];
    } else {
        @memcpy(qmf, lins[18 * 64 ..][0 .. 15 * 64]);
    }
}
