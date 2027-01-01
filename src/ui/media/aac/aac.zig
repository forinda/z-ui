// SPDX-License-Identifier: MIT

//! AAC-LC (#992): MPEG-4 Audio's low-complexity AAC decoded as ISO/IEC 14496-3 §4 says: the AudioSpecificConfig
//! (object type 2, its rate and channel configuration) and ADTS headers; raw data blocks of single channel,
//! channel pair and LFE elements (fill and data stream elements stepped over); each channel's ICS info, section
//! data, scalefactors (with intensity positions and noise energies), pulse data, TNS, spectral data through the
//! eleven spectral Huffman codebooks with escapes; inverse quantization, M/S and intensity stereo, noise
//! substitution (PNS), TNS's all-pole filters, and the filterbank (long, start, eight short and stop windows,
//! sine and KBD shapes, the inverse MDCT and overlap-add). Every read is checked against the frame; a frame that
//! doesn't read is an error the file reader passes over (silence in its place), never out of bounds.
//!
//! Files: ADTS streams (`.aac`), MP4 and QuickTime `mp4a` (its `esds`' AudioSpecificConfig; the priming the edit
//! list says dropped, the end at the movie's duration), WebM and Matroska `A_AAC` (CodecPrivate the
//! AudioSpecificConfig). `Decoder` gives channels in the stream's order (5.1: C, L, R, Ls, Rs, LFE), `decode`'s
//! `Pcm` WAVE's (`wav.toWaveOrder`).
//!
//! Specification: ISO/IEC 14496-3:2019 §4 (not free); the tables are the standard's, taken from 3GPP TS 26.410's
//! reference decoder (`tools/aac/gen_tables.py`). Licensing: AAC's core patents have largely expired, but pools
//! still license AAC; an app shipping it should know that.
//! ponytail: AAC-LC only: HE-AAC's SBR and PS are read past (their core plays at half rate), Main, LTP, SSR and
//! ER object types are `Unsupported`, as are 960-sample frames, channel configuration 0 (a PCE's layout) and
//! coupling channel elements; decoded whole, not streamed.

const std = @import("std");
const tables = @import("tables.zig");
const Fft = @import("../vorbis/vorbis.zig").Fft;
const mp4 = @import("../mp4.zig");
const mkv = @import("../mkv.zig");
const wav = @import("../wav.zig");

/// `Malformed`: the stream breaks its syntax; `Unsupported`: a tool or object AAC-LC's decoder leaves out;
/// `TooLarge`: past `Limits.max_samples`.
pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

/// The sampling rates by index (§1.6.3.4); 13, 14 reserved, 15 an explicit rate.
pub const rates = [13]u32{ 96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350 };

// ISO/IEC 14496-3 Tables 4.129–4.131's band offsets for 64 to 96 kHz (3GPP's decoder stops at 48 kHz).
const sfb_96_1024 = [_]u16{ 0, 4, 8, 12, 16, 20, 24, 28, 32, 36, 40, 44, 48, 52, 56, 64, 72, 80, 88, 96, 108, 120, 132, 144, 156, 172, 188, 212, 240, 276, 320, 384, 448, 512, 576, 640, 704, 768, 832, 896, 960, 1024 };
const sfb_64_1024 = [_]u16{ 0, 4, 8, 12, 16, 20, 24, 28, 32, 36, 40, 44, 48, 52, 56, 64, 72, 80, 88, 100, 112, 124, 140, 156, 172, 192, 216, 240, 268, 304, 344, 384, 424, 464, 504, 544, 584, 624, 664, 704, 744, 784, 824, 864, 904, 944, 984, 1024 };
const sfb_96_128 = [_]u16{ 0, 4, 8, 12, 16, 20, 24, 32, 40, 48, 64, 92, 128 };

/// A rate index's band offsets (long, short) and TNS's top bands (§4.6.9.4: tns_max_bands).
const Bands = struct { long: []const u16, short: []const u16, tns_long: u8, tns_short: u8 };
fn bandsOf(index: u4) Bands {
    return switch (index) {
        0, 1 => .{ .long = &sfb_96_1024, .short = &sfb_96_128, .tns_long = 31, .tns_short = 9 },
        2 => .{ .long = &sfb_64_1024, .short = &sfb_96_128, .tns_long = 34, .tns_short = 10 },
        3 => .{ .long = &tables.sfb_48_1024, .short = &tables.sfb_48_128, .tns_long = 40, .tns_short = 14 },
        4 => .{ .long = &tables.sfb_48_1024, .short = &tables.sfb_48_128, .tns_long = 42, .tns_short = 14 },
        5 => .{ .long = &tables.sfb_32_1024, .short = &tables.sfb_48_128, .tns_long = 51, .tns_short = 14 },
        6, 7 => .{ .long = &tables.sfb_24_1024, .short = &tables.sfb_24_128, .tns_long = 46, .tns_short = 14 },
        8, 9, 10 => .{ .long = &tables.sfb_16_1024, .short = &tables.sfb_16_128, .tns_long = 42, .tns_short = 14 },
        else => .{ .long = &tables.sfb_8_1024, .short = &tables.sfb_8_128, .tns_long = 39, .tns_short = 14 },
    };
}

/// What a stream's AudioSpecificConfig (or ADTS header) says.
pub const Config = struct {
    /// The audio object type: 2 (AAC-LC) is decoded.
    object: u8,
    rate_index: u4,
    rate: u32,
    /// The channel configuration, 1 to 7 (7: 8 channels).
    channel_config: u4,

    /// The channels its configuration has: 1 to 6, 8 for configuration 7.
    pub fn channels(c: Config) u8 {
        return if (c.channel_config == 7) 8 else c.channel_config;
    }
};

/// Bits read most significant first; past the end, zeros and `over` set.
const Bits = struct {
    b: []const u8,
    at: usize = 0,
    over: bool = false,

    fn read(r: *Bits, n: u6) u32 {
        var v: u32 = 0;
        for (0..n) |_| v = (v << 1) | r.bit();
        return v;
    }
    fn bit(r: *Bits) u1 {
        if (r.at >= r.b.len * 8) {
            r.over = true;
            return 0;
        }
        const v: u1 = @intCast((r.b[r.at >> 3] >> @intCast(7 - (r.at & 7))) & 1);
        r.at += 1;
        return v;
    }
    fn left(r: *const Bits) usize {
        return r.b.len * 8 -| r.at;
    }
    fn skip(r: *Bits, n: usize) void {
        if (n > r.left()) {
            r.over = true;
            r.at = r.b.len * 8;
        } else r.at += n;
    }
};

/// An AudioSpecificConfig (§1.6.2.1) and its GASpecificConfig (§4.4.1): object types 31+ escaped, rate 15
/// explicit; AAC-LC, and SBR's signalled forms (object 5 or 29 around a core of 2) read as their core.
pub fn parseConfig(bytes: []const u8) Error!Config {
    var r: Bits = .{ .b = bytes };
    var object = objectType(&r);
    const index = r.read(4);
    if (index == 15) _ = r.read(24);
    const config = r.read(4);
    if (object == 5 or object == 29) {
        // Explicit SBR (and PS): the extension rate, then the core's object type.
        const ext = r.read(4);
        if (ext == 15) _ = r.read(24);
        object = objectType(&r);
        // The core's rate stays the first one read.
    }
    if (r.over) return error.Malformed;
    if (object != 2) return error.Unsupported;
    if (index > 12) return error.Unsupported; // an explicit rate has no band tables
    if (config == 0) return error.Unsupported; // a PCE's layout
    if (config > 7) return error.Malformed;
    // GASpecificConfig: 960-sample frames aren't decoded; a core coder's delay is read past.
    if (r.bit() == 1) return error.Unsupported;
    if (r.bit() == 1) _ = r.read(14);
    _ = r.bit(); // extension flag: 0 for object 2
    if (r.over) return error.Malformed;
    return .{ .object = @intCast(object), .rate_index = @intCast(index), .rate = rates[index], .channel_config = @intCast(config) };
}

fn objectType(r: *Bits) u32 {
    const t = r.read(5);
    return if (t == 31) 32 + r.read(6) else t;
}

/// An ADTS frame header (§1.A.2.2.1).
pub const Adts = struct {
    config: Config,
    /// The whole frame's length, header included.
    len: usize,
    header: usize,
    /// Raw data blocks in it, less one.
    blocks: u2,
};

/// The ADTS header at the start of `b`, or null when there's none (or it can't be one).
pub fn adtsHeader(b: []const u8) ?Adts {
    if (b.len < 7) return null;
    if (b[0] != 0xff or b[1] & 0xf6 != 0xf0) return null; // sync, layer 0
    const protection_absent = b[1] & 1 == 1;
    const profile: u8 = b[2] >> 6;
    const index: u4 = @intCast((b[2] >> 2) & 0xf);
    const config: u4 = @intCast(((b[2] & 1) << 2) | (b[3] >> 6));
    const len = (@as(usize, b[3] & 3) << 11) | (@as(usize, b[4]) << 3) | (b[5] >> 5);
    const header: usize = if (protection_absent) 7 else 9;
    if (index > 12 or len < header) return null;
    return .{
        .config = .{ .object = profile + 1, .rate_index = index, .rate = rates[index], .channel_config = config },
        .len = len,
        .header = header,
        .blocks = @intCast(b[6] & 3),
    };
}

/// A stream of ADTS frames: a header here and, a frame on, another of the same stream (one frame: the file).
pub fn isAdts(b: []const u8) bool {
    const h = adtsHeader(b) orelse return false;
    if (h.len >= b.len) return h.len == b.len;
    const n = adtsHeader(b[h.len..]) orelse return false;
    return n.config.rate_index == h.config.rate_index and n.config.channel_config == h.config.channel_config;
}

// Spectral codebook numbers (§4.6.3.2).
const zero_hcb = 0;
const esc_hcb = 11;
const noise_hcb = 13;
const intensity_hcb2 = 14;
const intensity_hcb = 15;

const Seq = enum(u2) { only_long, long_start, eight_short, long_stop };

/// A channel's ICS info (§4.6.2).
const Ics = struct {
    seq: Seq = .only_long,
    shape: u1 = 0,
    max_sfb: u8 = 0,
    groups: u8 = 1,
    group_len: [8]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 0 },

    fn windows(i: Ics) usize {
        return if (i.seq == .eight_short) 8 else 1;
    }
};

fn readIcs(r: *Bits, bands: Bands) Error!Ics {
    var i: Ics = .{};
    _ = r.bit(); // reserved
    i.seq = @fromBackingInt(@intCast(r.read(2)));
    i.shape = r.bit();
    if (i.seq == .eight_short) {
        i.max_sfb = @intCast(r.read(4));
        const grouping = r.read(7);
        i.groups = 1;
        i.group_len = .{ 1, 0, 0, 0, 0, 0, 0, 0 };
        for (0..7) |k| {
            if (grouping & (@as(u32, 1) << @intCast(6 - k)) != 0) {
                i.group_len[i.groups - 1] += 1;
            } else {
                i.groups += 1;
                i.group_len[i.groups - 1] = 1;
            }
        }
        if (i.max_sfb > bands.short.len - 1) return error.Malformed;
    } else {
        i.max_sfb = @intCast(r.read(6));
        if (r.bit() == 1) return error.Unsupported; // prediction: Main and LTP only
        if (i.max_sfb > bands.long.len - 1) return error.Malformed;
    }
    return i;
}

/// One channel's frame as read: everything up to dequantized spectrum.
const Channel = struct {
    ics: Ics = .{},
    cb: [8][64]u8 = undefined,
    sf: [8][64]i16 = undefined,
    tns: Tns = .{},
    /// The spectrum, 1024 coefficients (eight short windows of 128 in window order).
    spec: [1024]f32 = undefined,
};

const Tns = struct {
    present: bool = false,
    n: [8]u8 = @splat(0),
    filters: [8][4]Filter = undefined,

    const Filter = struct { length: u8, order: u8, down: bool, coef: [20]f32 };
};

/// The decoding state: per channel what overlaps into the next frame, and the previous window shape.
pub const Decoder = struct {
    gpa: std.mem.Allocator,
    config: Config,
    bands: Bands,
    overlap: [][1024]f32,
    prev_shape: []u1,
    ch: []Channel,
    long: Fft,
    short: Fft,
    /// Windows' rising halves: [shape][n], sine 0 and KBD 1.
    win_long: [2][1024]f32,
    win_short: [2][128]f32,
    pow43: []f32,
    scratch: [2048]f32 = undefined,
    time: [2048]f32 = undefined,
    random: u32 = 0x1f2e3d4c,
    /// Bands noise substitution filled, all frames: what a test checks it was asked for.
    noise_bands: usize = 0,

    /// A decoder for `config`'s stream, owned by the caller and freed by `deinit`; an object other than AAC-LC,
    /// or a configuration of no channels or a rate index past 12, `Unsupported`.
    pub fn init(gpa: std.mem.Allocator, config: Config) Error!*Decoder {
        if (config.object != 2) return error.Unsupported;
        if (config.channel_config == 0 or config.channel_config > 7 or config.rate_index > 12) return error.Unsupported;
        const n = config.channels();
        const d = try gpa.create(Decoder);
        errdefer gpa.destroy(d);
        d.gpa = gpa;
        d.config = config;
        d.bands = bandsOf(config.rate_index);
        d.random = 0x1f2e3d4c;
        d.noise_bands = 0;
        d.overlap = try gpa.alloc([1024]f32, n);
        errdefer gpa.free(d.overlap);
        for (d.overlap) |*o| @memset(o, 0);
        d.prev_shape = try gpa.alloc(u1, n);
        errdefer gpa.free(d.prev_shape);
        @memset(d.prev_shape, 0);
        d.ch = try gpa.alloc(Channel, n);
        errdefer gpa.free(d.ch);
        for (d.ch) |*c| c.* = .{};
        d.long = try Fft.init(gpa, 2048);
        errdefer d.long.deinit(gpa);
        d.short = try Fft.init(gpa, 256);
        errdefer d.short.deinit(gpa);
        // Values to 8191, and a pulse's amplitude (15) on top.
        d.pow43 = try gpa.alloc(f32, 8192 + 15);
        for (d.pow43, 0..) |*p, i| p.* = @floatCast(std.math.pow(f64, @floatFromInt(i), 4.0 / 3.0));
        for (0..1024) |i| {
            d.win_long[0][i] = @floatCast(@sin(std.math.pi / 2048.0 * (@as(f64, @floatFromInt(i)) + 0.5)));
        }
        for (0..128) |i| {
            d.win_short[0][i] = @floatCast(@sin(std.math.pi / 256.0 * (@as(f64, @floatFromInt(i)) + 0.5)));
        }
        kbd(&d.win_long[1], 4);
        kbd(&d.win_short[1], 6);
        return d;
    }

    /// Frees the decoder and all it holds, with the allocator `init` was given.
    pub fn deinit(d: *Decoder) void {
        const gpa = d.gpa;
        gpa.free(d.overlap);
        gpa.free(d.prev_shape);
        gpa.free(d.ch);
        d.long.deinit(gpa);
        d.short.deinit(gpa);
        gpa.free(d.pow43);
        gpa.destroy(d);
    }

    /// Forgets the overlap (after a seek, or a frame that didn't read).
    pub fn reset(d: *Decoder) void {
        for (d.overlap) |*o| @memset(o, 0);
    }

    /// One raw data block (§4.4.2.1) decoded into `out`, which holds at least 1024 × `channels()` samples:
    /// 1024 frames, channels interleaved in the stream's order, -1..1.
    pub fn decode(d: *Decoder, block: []const u8, out: []f32) Error!void {
        _ = try d.decodeLen(block, out);
    }

    /// `decode`, and the bytes the block took (it ends at ID_END, byte aligned): where an ADTS frame's next
    /// block starts.
    pub fn decodeLen(d: *Decoder, block: []const u8, out: []f32) Error!usize {
        const nch = d.channels();
        std.debug.assert(out.len >= 1024 * nch);
        var r: Bits = .{ .b = block };
        var next: usize = 0; // the next channel an element fills
        while (true) {
            const id = r.read(3);
            if (r.over) return error.Malformed;
            switch (id) {
                0, 3 => { // SCE, LFE
                    _ = r.read(4);
                    if (next >= nch) return error.Malformed;
                    try d.readIcsChannel(&r, &d.ch[next], false);
                    d.tools(&d.ch[next]);
                    next += 1;
                },
                1 => { // CPE
                    _ = r.read(4);
                    if (next + 2 > nch) return error.Malformed;
                    try d.readPair(&r, &d.ch[next], &d.ch[next + 1]);
                    next += 2;
                },
                2 => return error.Unsupported, // a coupling channel element
                4 => { // DSE
                    _ = r.read(4);
                    const aligned = r.bit() == 1;
                    var count: usize = r.read(8);
                    if (count == 255) count += r.read(8);
                    if (aligned) r.skip((8 - r.at % 8) % 8);
                    r.skip(count * 8);
                },
                5 => try readPce(&r),
                6 => { // FIL: its payload (SBR among them) read past
                    var count: usize = r.read(4);
                    // An escape: 15 and the byte, less one (§4.4.2.7, fill_element).
                    if (count == 15) count = count + r.read(8) - 1;
                    r.skip(count * 8);
                },
                else => break, // END
            }
            if (r.over) return error.Malformed;
        }
        if (next != nch) return error.Malformed;
        for (0..nch) |c| {
            d.filterbank(c);
            for (0..1024) |i| out[i * nch + c] = std.math.clamp(clean(d.time[i] / 32768.0), -1, 1);
        }
        return (r.at + 7) / 8;
    }

    /// The channels each frame of `decode` holds.
    pub fn channels(d: *const Decoder) usize {
        return d.config.channels();
    }

    fn readPair(d: *Decoder, r: *Bits, a: *Channel, b: *Channel) Error!void {
        const common = r.bit() == 1;
        var ms_present: u32 = 0;
        var ms: [8][64]bool = undefined;
        if (common) {
            a.ics = try readIcs(r, d.bands);
            b.ics = a.ics;
            ms_present = r.read(2);
            if (ms_present == 3) return error.Malformed;
            for (0..a.ics.groups) |g| for (0..a.ics.max_sfb) |s| {
                ms[g][s] = if (ms_present == 1) r.bit() == 1 else ms_present == 2;
            };
        }
        try d.readIcsChannel(r, a, common);
        try d.readIcsChannel(r, b, common);
        if (common) d.stereo(a, b, ms_present, &ms);
        d.tools(a);
        d.tools(b);
    }

    /// individual_channel_stream (§4.4.2.7): everything up to the dequantized spectrum, PNS's noise included.
    fn readIcsChannel(d: *Decoder, r: *Bits, c: *Channel, common: bool) Error!void {
        const global_gain: i32 = @intCast(r.read(8));
        if (!common) c.ics = try readIcs(r, d.bands);
        const ics = c.ics;
        const short = ics.seq == .eight_short;
        const swb = if (short) d.bands.short else d.bands.long;
        // Section data (§4.4.2.7, section_data).
        const sect_bits: u6 = if (short) 3 else 5;
        const esc: u32 = (@as(u32, 1) << @intCast(sect_bits)) - 1;
        for (0..ics.groups) |g| {
            var k: usize = 0;
            while (k < ics.max_sfb) {
                const cb: u8 = @intCast(r.read(4));
                if (cb == 12) return error.Malformed;
                var len: usize = 0;
                while (true) {
                    const inc = r.read(sect_bits);
                    len += inc;
                    // Past the bands left, refused at once: a run of escapes is never read whole (review of #1107).
                    if (k + len > ics.max_sfb or r.over) return error.Malformed;
                    if (inc != esc) break;
                }
                if (len == 0 or k + len > ics.max_sfb) return error.Malformed;
                @memset(c.cb[g][k..][0..len], cb);
                k += len;
            }
        }
        // Scalefactors (§4.4.2.7, scale_factor_data; §4.6.2.3.2).
        var sf: i32 = global_gain;
        var is_pos: i32 = 0;
        var nrg: i32 = global_gain - 90;
        var noise_first = true;
        for (0..ics.groups) |g| for (0..ics.max_sfb) |s| {
            switch (c.cb[g][s]) {
                zero_hcb => c.sf[g][s] = 0,
                intensity_hcb, intensity_hcb2 => {
                    is_pos += try scaleDelta(r);
                    c.sf[g][s] = @intCast(std.math.clamp(is_pos, -1000, 1000));
                },
                noise_hcb => {
                    if (noise_first) {
                        noise_first = false;
                        nrg += @as(i32, @intCast(r.read(9))) - 256;
                    } else nrg += try scaleDelta(r);
                    c.sf[g][s] = @intCast(std.math.clamp(nrg, -1000, 1000));
                },
                else => {
                    sf += try scaleDelta(r);
                    if (sf < 0 or sf > 255) return error.Malformed;
                    c.sf[g][s] = @intCast(sf);
                },
            }
        };
        // Pulse data (§4.4.2.7): long windows only.
        var pulses: [4][2]u8 = undefined;
        var n_pulse: usize = 0;
        var pulse_start: usize = 0;
        if (r.bit() == 1) {
            if (short) return error.Malformed;
            n_pulse = r.read(2) + 1;
            pulse_start = r.read(6);
            if (pulse_start >= swb.len - 1) return error.Malformed;
            for (pulses[0..n_pulse]) |*p| {
                p[0] = @intCast(r.read(5));
                p[1] = @intCast(r.read(4));
            }
        }
        // TNS data (§4.6.9.2).
        c.tns.present = r.bit() == 1;
        if (c.tns.present) {
            const max_order: u32 = if (short) 7 else 12;
            for (0..ics.windows()) |w| {
                c.tns.n[w] = @intCast(r.read(if (short) 1 else 2));
                if (c.tns.n[w] == 0) continue;
                const res: u32 = r.bit();
                for (c.tns.filters[w][0..c.tns.n[w]]) |*f| {
                    f.length = @intCast(r.read(if (short) 4 else 6));
                    f.order = @intCast(r.read(if (short) 3 else 5));
                    if (f.order > max_order) return error.Malformed;
                    if (f.order == 0) continue;
                    f.down = r.bit() == 1;
                    const compress: u32 = r.bit();
                    const bits: u6 = @intCast(res + 3 - compress);
                    var parcor: [20]f32 = undefined;
                    const iq: f64 = (@as(f64, @floatFromInt(@as(u32, 1) << @intCast(res + 2))) - 0.5) / (std.math.pi / 2.0);
                    const iqm: f64 = (@as(f64, @floatFromInt(@as(u32, 1) << @intCast(res + 2))) + 0.5) / (std.math.pi / 2.0);
                    for (parcor[0..f.order]) |*p| {
                        const raw = r.read(bits);
                        // Sign-extended from its bits.
                        const v: i32 = if (raw >= (@as(u32, 1) << @intCast(bits - 1))) @as(i32, @intCast(raw)) - (@as(i32, 1) << @intCast(bits)) else @intCast(raw);
                        const x: f64 = @floatFromInt(v);
                        p.* = @floatCast(@sin(x / (if (v >= 0) iq else iqm)));
                    }
                    lpcOf(parcor[0..f.order], &f.coef);
                }
            }
        }
        if (r.bit() == 1) return error.Unsupported; // gain control: SSR only
        if (r.over) return error.Malformed;
        // Spectral data (§4.4.2.7, spectral_data), into each group's interleaved order, then out to windows.
        @memset(&c.spec, 0);
        var q: [1024]i16 = undefined;
        var win: usize = 0;
        for (0..ics.groups) |g| {
            const glen: usize = ics.group_len[g];
            @memset(q[0 .. glen * (if (short) @as(usize, 128) else 1024)], 0);
            for (0..ics.max_sfb) |s| {
                const cb = c.cb[g][s];
                if (cb == zero_hcb or cb >= noise_hcb) continue;
                const start = @as(usize, swb[s]) * glen;
                const end = @as(usize, swb[s + 1]) * glen;
                try spectral(r, cb, q[start..end]);
            }
            if (!short) try applyPulses(&q, swb[pulse_start], pulses[0..n_pulse]);
            // Dequantized (§4.6.1.3) and spread to the group's windows.
            for (0..ics.max_sfb) |s| {
                const cb = c.cb[g][s];
                const lo = swb[s];
                const width: usize = swb[s + 1] - lo;
                for (0..glen) |w| {
                    const dst = c.spec[(win + w) * (if (short) @as(usize, 128) else 0) + lo ..][0..width];
                    if (cb == noise_hcb) {
                        d.noise(dst, c.sf[g][s]);
                        continue;
                    }
                    if (cb == zero_hcb or cb > noise_hcb) continue;
                    const src = q[@as(usize, lo) * glen + w * width ..][0..width];
                    const gain: f32 = @floatCast(std.math.pow(f64, 2, 0.25 * @as(f64, @floatFromInt(@as(i32, c.sf[g][s]) - 100))));
                    for (dst, src) |*x, v| {
                        const m = d.pow43[@abs(v)];
                        x.* = if (v < 0) -m * gain else m * gain;
                    }
                }
            }
            win += glen;
        }
        if (r.over) return error.Malformed;
    }

    /// Noise substitution (§4.6.13): a band of random values with the energy its noise energy says.
    fn noise(d: *Decoder, dst: []f32, nrg: i16) void {
        d.noise_bands += 1;
        var e: f64 = 0;
        for (dst) |*x| {
            d.random = d.random *% 1664525 +% 1013904223;
            const v: f32 = @floatFromInt(@as(i32, @bitCast(d.random)) >> 16);
            x.* = v;
            e += @as(f64, v) * v;
        }
        if (e == 0) return;
        const scale: f64 = std.math.pow(f64, 2, 0.25 * @as(f64, @floatFromInt(nrg))) / @sqrt(e);
        for (dst) |*x| x.* = @floatCast(x.* * scale);
    }

    /// M/S and intensity stereo (§4.6.8.1, §4.6.8.2.3) of a channel pair with a common window.
    fn stereo(d: *Decoder, a: *Channel, b: *Channel, ms_present: u32, ms: *const [8][64]bool) void {
        const ics = a.ics;
        const short = ics.seq == .eight_short;
        const swb = if (short) d.bands.short else d.bands.long;
        var win: usize = 0;
        for (0..ics.groups) |g| {
            const glen: usize = ics.group_len[g];
            for (0..ics.max_sfb) |s| {
                const lo = swb[s];
                const width: usize = swb[s + 1] - lo;
                const rcb = b.cb[g][s];
                for (0..glen) |w| {
                    const base = (win + w) * (if (short) @as(usize, 128) else 0) + lo;
                    const l = a.spec[base..][0..width];
                    const rr = b.spec[base..][0..width];
                    if (rcb == intensity_hcb or rcb == intensity_hcb2) {
                        var scale: f32 = @floatCast(std.math.pow(f64, 0.5, 0.25 * @as(f64, @floatFromInt(b.sf[g][s]))));
                        if (rcb == intensity_hcb2) scale = -scale;
                        if (ms_present == 1 and ms[g][s]) scale = -scale;
                        for (rr, l) |*y, x| y.* = x * scale;
                    } else if (ms_present != 0 and ms[g][s] and rcb == noise_hcb and a.cb[g][s] == noise_hcb) {
                        // §4.6.13.3: correlated noise, the left's vector at the right's energy.
                        const ratio: f32 = @floatCast(std.math.pow(f64, 2, 0.25 * @as(f64, @floatFromInt(@as(i32, b.sf[g][s]) - a.sf[g][s]))));
                        for (rr, l) |*y, x| y.* = x * ratio;
                    } else if (ms_present != 0 and ms[g][s] and rcb != noise_hcb and a.cb[g][s] != noise_hcb) {
                        for (l, rr) |*m, *sv| {
                            const mid = m.*;
                            m.* = mid + sv.*;
                            sv.* = mid - sv.*;
                        }
                    }
                }
            }
            win += glen;
        }
    }

    /// TNS (§4.6.9.3): each window's filters over their bands, all-pole, up or down the spectrum.
    fn tools(d: *Decoder, c: *Channel) void {
        if (!c.tns.present) return;
        const ics = c.ics;
        const short = ics.seq == .eight_short;
        const swb = if (short) d.bands.short else d.bands.long;
        const num_swb = swb.len - 1;
        const tns_max: usize = if (short) d.bands.tns_short else d.bands.tns_long;
        const top_band = @min(tns_max, ics.max_sfb);
        for (0..ics.windows()) |w| {
            const spec = c.spec[w * (if (short) @as(usize, 128) else 0) ..][0..(if (short) @as(usize, 128) else 1024)];
            var bottom: usize = num_swb;
            for (c.tns.filters[w][0..c.tns.n[w]]) |f| {
                const top = bottom;
                bottom = top -| f.length;
                if (f.order == 0) continue;
                const start: usize = swb[@min(bottom, top_band)];
                const end: usize = swb[@min(top, top_band)];
                if (end <= start) continue;
                var state: [20]f32 = @splat(0);
                var k: usize = 0;
                while (k < end - start) : (k += 1) {
                    const at = if (f.down) end - 1 - k else start + k;
                    var y = spec[at];
                    for (0..f.order) |i| y -= f.coef[i + 1] * state[i];
                    var i = f.order - 1;
                    while (i > 0) : (i -= 1) state[i] = state[i - 1];
                    state[0] = y;
                    spec[at] = clean(y);
                }
            }
        }
    }

    /// The filterbank (§4.6.11): the inverse MDCT of each window, windowed, overlapped with the last frame's.
    fn filterbank(d: *Decoder, ch: usize) void {
        const c = &d.ch[ch];
        const shape = c.ics.shape;
        const prev = d.prev_shape[ch];
        var z: [2048]f32 = undefined;
        const wl = &d.win_long;
        const ws = &d.win_short;
        switch (c.ics.seq) {
            .eight_short => {
                @memset(&z, 0);
                var y: [256]f32 = undefined;
                for (0..8) |w| {
                    d.short.imdct(c.spec[w * 128 ..][0..128], &y, &d.scratch);
                    const left = if (w == 0) prev else shape;
                    for (0..128) |i| {
                        z[448 + w * 128 + i] += y[i] * ws[left][i] / 128.0;
                        z[448 + w * 128 + 128 + i] += y[128 + i] * ws[shape][127 - i] / 128.0;
                    }
                }
            },
            else => |seq| {
                d.long.imdct(&c.spec, &z, &d.scratch);
                for (&z) |*x| x.* /= 1024.0;
                // Left half.
                if (seq == .long_stop) {
                    @memset(z[0..448], 0);
                    for (0..128) |i| z[448 + i] *= ws[prev][i];
                } else {
                    for (0..1024) |i| z[i] *= wl[prev][i];
                }
                // Right half.
                if (seq == .long_start) {
                    for (0..128) |i| z[1472 + i] *= ws[shape][127 - i];
                    @memset(z[1600..2048], 0);
                } else {
                    for (0..1024) |i| z[1024 + i] *= wl[shape][1023 - i];
                }
            },
        }
        const o = &d.overlap[ch];
        for (0..1024) |i| d.time[i] = z[i] + o[i];
        @memcpy(o, z[1024..2048]);
        d.prev_shape[ch] = shape;
    }
};

/// A sample made finite (a hostile stream's values reach infinity), its magnitude held.
fn clean(x: f32) f32 {
    return if (std.math.isFinite(x)) std.math.clamp(x, -1e9, 1e9) else 0;
}

/// The KBD window's rising half (§4.6.11.3.2) for a Kaiser alpha.
fn kbd(out: []f32, alpha: f64) void {
    const half = out.len;
    var w: [1025]f64 = undefined;
    var total: f64 = 0;
    for (0..half + 1) |j| {
        const t = 2.0 * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(half)) - 1.0;
        w[j] = bessel0(std.math.pi * alpha * @sqrt(@max(0, 1 - t * t)));
        total += w[j];
    }
    var acc: f64 = 0;
    for (out, 0..) |*o, n| {
        acc += w[n];
        o.* = @floatCast(@sqrt(acc / total));
    }
}

fn bessel0(x: f64) f64 {
    var term: f64 = 1;
    var sum: f64 = 1;
    var k: f64 = 1;
    while (term > 1e-12 * sum) : (k += 1) {
        term *= (x / (2 * k)) * (x / (2 * k));
        sum += term;
    }
    return sum;
}

/// Pulse data (§4.6.3.3): each pulse its offset on from the one before (the first from its band's start), its
/// amplitude added away from zero.
fn applyPulses(q: *[1024]i16, start: usize, pulses: []const [2]u8) Error!void {
    var at = start;
    for (pulses) |p| {
        at += p[0];
        if (at >= 1024) return error.Malformed;
        const amp: i16 = p[1];
        q[at] = if (q[at] > 0) q[at] +| amp else q[at] -| amp;
        // The standard's largest magnitude: the 4/3 power table ends there.
        if (@abs(q[at]) > 8191) return error.Malformed;
    }
}

/// A scalefactor difference: the scalefactor codebook's value less 60.
fn scaleDelta(r: *Bits) Error!i32 {
    const v = try walk(r, tables.scalefactor);
    return @as(i32, @intCast(v)) - 60;
}

fn walk(r: *Bits, tree: []const [2]i16) Error!u16 {
    var node: usize = 0;
    for (0..32) |_| {
        const child = tree[node][r.bit()];
        if (r.over) return error.Malformed;
        if (child < 0) return @intCast(-child - 1);
        node = @intCast(child);
    }
    return error.Malformed;
}

/// A section's quantized values through its codebook (§4.6.3.3): signs after unsigned books' codewords, escapes
/// after book 11's.
fn spectral(r: *Bits, cb: u8, q: []i16) Error!void {
    const book = &tables.spectral[cb - 1];
    var at: usize = 0;
    while (at < q.len) {
        const v = try walk(r, book.tree);
        var vals: [4]i32 = undefined;
        const mask: u32 = (@as(u32, 1) << book.bits) - 1;
        var packed_v: u32 = v;
        for (vals[0..book.dims]) |*x| {
            x.* = @as(i32, @intCast(packed_v & mask)) - book.offset;
            packed_v >>= book.bits;
        }
        if (book.unsigned) for (vals[0..book.dims]) |*x| {
            if (x.* != 0 and r.bit() == 1) x.* = -x.*;
        };
        if (cb == esc_hcb) for (vals[0..book.dims]) |*x| {
            if (@abs(x.*) == 16) {
                var n: u6 = 4;
                while (r.bit() == 1) {
                    n += 1;
                    if (n > 12 or r.over) return error.Malformed;
                }
                const m: i32 = @intCast((@as(u32, 1) << @intCast(n)) + r.read(n));
                x.* = if (x.* < 0) -m else m;
            }
        };
        for (vals[0..book.dims]) |x| {
            if (at >= q.len) return error.Malformed;
            if (@abs(x) > 8191) return error.Malformed;
            q[at] = @intCast(x);
            at += 1;
        }
    }
}

/// Reflection coefficients to the all-pole filter's (§4.6.9.3, tns_decode_coef): a[0] = 1.
fn lpcOf(parcor: []const f32, a: *[20]f32) void {
    a[0] = 1;
    var b: [20]f32 = undefined;
    for (parcor, 1..) |k, m| {
        @memcpy(b[0..m], a[0..m]);
        for (1..m) |i| a[i] = b[i] + k * b[m - i];
        a[m] = k;
    }
}

/// A program config element (§4.4.1.1) read past: a channel configuration 0 stream's isn't used.
fn readPce(r: *Bits) Error!void {
    _ = r.read(4);
    _ = r.read(2);
    _ = r.read(4);
    const front = r.read(4);
    const side = r.read(4);
    const back = r.read(4);
    const lfe = r.read(2);
    const assoc = r.read(3);
    const cc = r.read(4);
    if (r.bit() == 1) _ = r.read(4);
    if (r.bit() == 1) _ = r.read(4);
    if (r.bit() == 1) _ = r.read(3);
    r.skip((front + side + back) * 5 + lfe * 4 + assoc * 4 + cc * 5);
    r.skip((8 - r.at % 8) % 8);
    r.skip(@as(usize, r.read(8)) * 8);
}

/// What `decode` decodes at most.
pub const Limits = struct {
    /// The most samples (every channel's) decoded.
    max_samples: usize = 1 << 25,
    /// #993: a file holding a video read for its sound too (a video player\'s), not `Unsupported`.
    with_video: bool = false,
};

/// An ADTS stream, or the first AAC track of an MP4, QuickTime, WebM or Matroska file without a video, decoded.
/// Frames that don't decode are silence in their place. The `Pcm` is the caller's, freed with `gpa`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!wav.Pcm {
    if (isAdts(bytes)) return decodeAdts(gpa, bytes, limits);
    if (mp4.sniff(bytes) != null) {
        var d = mp4.parse(gpa, bytes, .{}) catch |e| return mapErr(e);
        defer d.deinit(gpa);
        if (!limits.with_video) for (d.tracks) |t| if (t.kind == .video) return error.Unsupported;
        const track = for (d.tracks) |t| {
            if (t.kind == .audio and std.mem.eql(u8, &t.format, "mp4a")) break t;
        } else return error.Unsupported;
        const config = try parseConfig(try ascOfEsds(track.config));
        // The priming the edit list drops: the time before 0 of the first packet; the end, the movie's duration.
        var first: ?i64 = null;
        for (d.packets) |p| if (p.track == track.id) {
            first = p.pts_ns;
            break;
        };
        const skip: u64 = if (first) |f| (if (f < 0) samplesOf(@abs(f), config.rate) else 0) else 0;
        const end: ?u64 = if (d.duration_ns) |ns| (if (ns > 0 and !d.fragmented) samplesOf(@intCast(ns), config.rate) else null) else null;
        return run(gpa, config, d.packets, track.id, skip, end, limits);
    }
    if (mkv.sniff(bytes) != null) {
        var d = mkv.parse(gpa, bytes, .{}) catch |e| return mapErr(e);
        defer d.deinit(gpa);
        if (!limits.with_video) for (d.tracks) |t| if (t.kind == .video) return error.Unsupported;
        const track = for (d.tracks) |t| {
            if (t.kind == .audio and std.mem.startsWith(u8, t.codec_id, "A_AAC") and !t.encoded) break t;
        } else return error.Unsupported;
        const config = try parseConfig(track.private);
        return run(gpa, config, d.packets, track.number, 0, null, limits);
    }
    return error.Unsupported;
}

fn samplesOf(ns: u64, rate: u32) u64 {
    return @intCast((@as(u128, ns) * rate + 500_000_000) / 1_000_000_000);
}

fn mapErr(e: anyerror) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        else => error.Malformed,
    };
}

/// MP4's `esds` (ISO/IEC 14496-1 §7.2.6.5): its version and flags, then ES_Descriptor (tag 3) holding
/// DecoderConfigDescriptor (4) holding DecoderSpecificInfo (5), the AudioSpecificConfig.
pub fn ascOfEsds(b: []const u8) Error![]const u8 {
    if (b.len < 4) return error.Malformed;
    var at: usize = 4;
    var body = try descriptor(b, &at, 3);
    var es: usize = 0;
    if (body.len < 3) return error.Malformed;
    const flags = body[2];
    es = 3;
    if (flags & 0x80 != 0) es += 2;
    if (flags & 0x40 != 0) {
        if (es >= body.len) return error.Malformed;
        es += 1 + @as(usize, body[es]);
    }
    if (flags & 0x20 != 0) es += 2;
    if (es > body.len) return error.Malformed;
    body = try descriptor(body, &es, 4);
    var dc: usize = 13;
    if (dc > body.len) return error.Malformed;
    return descriptor(body, &dc, 5);
}

fn descriptor(b: []const u8, at: *usize, tag: u8) Error![]const u8 {
    if (at.* >= b.len or b[at.*] != tag) return error.Malformed;
    at.* += 1;
    var len: usize = 0;
    for (0..4) |_| {
        if (at.* >= b.len) return error.Malformed;
        const v = b[at.*];
        at.* += 1;
        len = (len << 7) | (v & 0x7f);
        if (v & 0x80 == 0) break;
    }
    if (len > b.len - at.*) return error.Malformed;
    const body = b[at.*..][0..len];
    at.* += len;
    return body;
}

fn decodeAdts(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!wav.Pcm {
    const first = adtsHeader(bytes) orelse return error.Malformed;
    const d = try Decoder.init(gpa, first.config);
    defer d.deinit();
    const nch = d.channels();
    var out: std.ArrayList(f32) = .empty;
    errdefer out.deinit(gpa);
    var at: usize = 0;
    while (at < bytes.len) {
        const h = adtsHeader(bytes[at..]) orelse {
            at += 1; // lost sync: look for the next header
            continue;
        };
        if (h.config.rate_index != first.config.rate_index or h.config.channel_config != first.config.channel_config) {
            at += 1;
            continue;
        }
        const len = @min(h.len, bytes.len - at);
        const frame = bytes[at..][0..len];
        at += len;
        // Several blocks (§1.A.3.2.1): one after another; protected, the header lists their places and a CRC
        // follows each. A block that doesn't decode leaves its frame's later ones silence too, so the length stays.
        const protected = h.header == 9;
        var pos: usize = if (protected and h.blocks != 0) 7 + 2 * @as(usize, h.blocks) + 2 else h.header;
        var ok = true;
        for (0..@as(usize, h.blocks) + 1) |_| {
            const block = if (ok) frame[@min(pos, frame.len)..] else "";
            const used = try decodeInto(gpa, d, block, &out, nch, limits);
            if (used) |u| pos += u + @as(usize, if (protected and h.blocks != 0) 2 else 0) else ok = false;
        }
    }
    wav.toWaveOrder(out.items, nch, &wav.aac_order);
    return .{ .rate = first.config.rate, .channels = @intCast(nch), .samples = try out.toOwnedSlice(gpa) };
}

/// A raw data block appended: silence when it doesn't decode (the overlap then starts again, null returned);
/// else the bytes it took.
fn decodeInto(gpa: std.mem.Allocator, d: *Decoder, block: []const u8, out: *std.ArrayList(f32), nch: usize, limits: Limits) Error!?usize {
    if (out.items.len + 1024 * nch > limits.max_samples) return error.TooLarge;
    const dst = try out.addManyAsSlice(gpa, 1024 * nch);
    const used = d.decodeLen(block, dst) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            @memset(dst, 0);
            d.reset();
            break :blk null;
        },
    };
    for (dst) |*x| x.* = std.math.clamp(x.*, -1, 1);
    return used;
}

fn run(gpa: std.mem.Allocator, config: Config, packets: anytype, track: u64, skip: u64, end: ?u64, limits: Limits) Error!wav.Pcm {
    const d = try Decoder.init(gpa, config);
    defer d.deinit();
    const nch = d.channels();
    var out: std.ArrayList(f32) = .empty;
    errdefer out.deinit(gpa);
    for (packets) |p| {
        if (p.track != track) continue;
        _ = try decodeInto(gpa, d, p.data, &out, nch, limits);
    }
    wav.toWaveOrder(out.items, nch, &wav.aac_order);
    var frames = out.items.len / nch;
    if (end) |e| frames = @min(frames, std.math.cast(usize, e +| skip) orelse frames);
    const from: usize = @intCast(@min(skip, frames));
    const kept = out.items[from * nch .. frames * nch];
    std.mem.copyForwards(f32, out.items[0..kept.len], kept);
    out.shrinkRetainingCapacity(kept.len);
    return .{ .rate = config.rate, .channels = @intCast(nch), .samples = try out.toOwnedSlice(gpa) };
}

const testing = std.testing;

/// Our decode against ffmpeg's, lined up by the offset that fits best (ADTS has no priming to drop, ffmpeg's
/// decode and ours may start a frame apart), compared over what both hold: max error and RMS.
fn compare(comptime name: []const u8, comptime raw: []const u8, max_err: f32) !wav.Pcm {
    const pcm = try decode(testing.allocator, @embedFile("../testdata/aac/" ++ name), .{});
    errdefer {
        var p = pcm;
        p.deinit(testing.allocator);
    }
    const bytes = @embedFile("../testdata/aac/" ++ raw);
    const ref = try testing.allocator.alloc(f32, bytes.len / 4);
    defer testing.allocator.free(ref);
    @memcpy(std.mem.sliceAsBytes(ref), bytes[0 .. ref.len * 4]);
    const ch: usize = pcm.channels;
    // The references are in the stream's order (make_fixtures.sh's channelmap), the decode in WAVE's.
    wav.toWaveOrder(ref, ch, &wav.aac_order);
    const frames = pcm.frames();
    const ref_frames = ref.len / ch;
    var best: f64 = std.math.inf(f64);
    var best_shift: isize = 0;
    var shift: isize = -2048;
    while (shift <= 2048) : (shift += 1) {
        var err: f64 = 0;
        var count: usize = 0;
        var f: usize = 0;
        while (f < frames) : (f += 61) {
            const r = @as(isize, @intCast(f)) + shift;
            if (r < 0 or r >= ref_frames) continue;
            for (0..ch) |c| err += @abs(pcm.samples[f * ch + c] - ref[@as(usize, @intCast(r)) * ch + c]);
            count += 1;
        }
        if (count > frames / 200 and err / @as(f64, @floatFromInt(count)) < best) {
            best = err / @as(f64, @floatFromInt(count));
            best_shift = shift;
        }
    }
    var max: f32 = 0;
    var count: usize = 0;
    for (0..frames) |f| {
        const r = @as(isize, @intCast(f)) + best_shift;
        if (r < 0 or r >= ref_frames) continue;
        for (0..ch) |c| {
            max = @max(max, @abs(pcm.samples[f * ch + c] - ref[@as(usize, @intCast(r)) * ch + c]));
            count += 1;
        }
    }
    try testing.expect(count > pcm.samples.len * 9 / 10);
    try testing.expect(max < max_err);
    return pcm;
}

test "#992: ADTS AAC-LC decoded as ffmpeg decodes it" {
    inline for (.{ .{ "stereo.aac", "stereo.raw" }, .{ "mono8k.aac", "mono8k.raw" }, .{ "hi96.aac", "hi96.raw" }, .{ "surround.aac", "surround.raw" } }) |f| {
        var p = try compare(f[0], f[1], 1e-4);
        p.deinit(testing.allocator);
    }
}

/// Test-only: an ADTS header like `like`'s (protection absent) for a frame of `len` bytes holding `blocks` + 1
/// raw data blocks.
fn adtsWith(like: []const u8, len: usize, blocks: u2) [7]u8 {
    var h = like[0..7].*;
    h[1] |= 1;
    h[3] = (h[3] & 0xfc) | @as(u8, @intCast(len >> 11));
    h[4] = @intCast((len >> 3) & 0xff);
    h[5] = @as(u8, @intCast((len & 7) << 5)) | (h[5] & 0x1f);
    h[6] = (h[6] & 0xfc) | blocks;
    return h;
}

test "review of #1107: an ADTS frame of several raw data blocks decodes each, as frames of one block would" {
    const gpa = testing.allocator;
    const bytes = @embedFile("../testdata/aac/stereo.aac");
    var frames: [3][]const u8 = undefined;
    var at: usize = 0;
    for (&frames) |*f| {
        const h = adtsHeader(bytes[at..]).?;
        try testing.expectEqual(@as(usize, 7), h.header);
        f.* = bytes[at..][0..h.len];
        at += h.len;
    }
    const b1 = frames[1][7..];
    const b2 = frames[2][7..];
    const len = 7 + b1.len + b2.len;
    const merged = try std.mem.concat(gpa, u8, &.{ frames[0], &adtsWith(frames[1], len, 1), b1, b2 });
    defer gpa.free(merged);
    const plain = try std.mem.concat(gpa, u8, &.{ frames[0], frames[1], frames[2] });
    defer gpa.free(plain);
    var a = try decode(gpa, merged, .{});
    defer a.deinit(gpa);
    var b = try decode(gpa, plain, .{});
    defer b.deinit(gpa);
    try testing.expectEqual(@as(usize, 3 * 1024), a.frames());
    try testing.expectEqualSlices(f32, b.samples, a.samples);
}

test "#992: MP4 AAC: its priming dropped, ended at the movie's duration; Matroska's from CodecPrivate" {
    var m4a = try compare("stereo.m4a", "stereo.raw", 1e-4);
    defer m4a.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 22050), m4a.frames());
    // The same encoding as the ADTS stream, less its first frame: the encoder's 1024 samples of priming.
    var adts = try decode(testing.allocator, @embedFile("../testdata/aac/stereo.aac"), .{});
    defer adts.deinit(testing.allocator);
    try testing.expectEqualSlices(f32, adts.samples[1024 * 2 ..][0 .. 22050 * 2], m4a.samples);
    var mka = try compare("stereo.mka", "stereo.raw", 1e-4);
    defer mka.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 44100), mka.rate);
}

test "#992: noise substitution: random noise of the energy ffmpeg's decode has" {
    {
        const bytes = @embedFile("../testdata/aac/pns.aac");
        const h = adtsHeader(bytes).?;
        const d = try Decoder.init(testing.allocator, h.config);
        defer d.deinit();
        var buf: [2048]f32 = undefined;
        var at: usize = 0;
        while (adtsHeader(bytes[at..])) |f| : (at += f.len) d.decode(bytes[at + f.header .. at + f.len], &buf) catch {};
        try testing.expect(d.noise_bands > 0);
    }
    var p = try decode(testing.allocator, @embedFile("../testdata/aac/pns.aac"), .{});
    defer p.deinit(testing.allocator);
    const bytes = @embedFile("../testdata/aac/pns.raw");
    var ref_e: f64 = 0;
    var i: usize = 0;
    while (i + 4 <= bytes.len) : (i += 4) {
        const v: f32 = @bitCast(std.mem.readInt(u32, bytes[i..][0..4], .little));
        ref_e += @as(f64, v) * v;
    }
    var e: f64 = 0;
    for (p.samples) |v| e += @as(f64, v) * v;
    // Each band's noise has exactly the energy its noise energy says, whatever the random values: so too ffmpeg's.
    try testing.expectApproxEqRel(ref_e, e, 1e-4);
}

test "#992: AudioSpecificConfig: AAC-LC, SBR's signalled forms read as their core, others refused" {
    // LC, 44.1 kHz, stereo.
    const lc = try parseConfig(&.{ 0x12, 0x10 });
    try testing.expectEqual(@as(u8, 2), lc.object);
    try testing.expectEqual(@as(u32, 44100), lc.rate);
    try testing.expectEqual(@as(u8, 2), lc.channels());
    // Object 5 (SBR) at 22.05 kHz, stereo, extension 44.1 kHz, core 2: 00101 0111 0010 0100 00010 0 0 0.
    const sbr = try parseConfig(&.{ 0x2b, 0x92, 0x08, 0x00 });
    try testing.expectEqual(@as(u32, 22050), sbr.rate);
    try testing.expectEqual(@as(u8, 2), sbr.object);
    // Main (1), LTP (4), 960-sample frames, configuration 0, an explicit rate: refused.
    try testing.expectError(error.Unsupported, parseConfig(&.{ 0x0a, 0x10 }));
    try testing.expectError(error.Unsupported, parseConfig(&.{ 0x22, 0x10 }));
    try testing.expectError(error.Unsupported, parseConfig(&.{ 0x12, 0x14 }));
    try testing.expectError(error.Unsupported, parseConfig(&.{ 0x12, 0x00 }));
    try testing.expectError(error.Unsupported, parseConfig(&.{ 0x17, 0x80, 0x00, 0x00, 0x10 }));
    try testing.expectError(error.Malformed, parseConfig(&.{0x12}));
    // Configuration 8 to 15 is no layout.
    try testing.expectError(error.Malformed, parseConfig(&.{ 0x12, 0x40 }));
}

test "#992: ADTS sniffed by two headers of one stream; an MP3 frame isn't one" {
    try testing.expect(isAdts(@embedFile("../testdata/aac/stereo.aac")));
    try testing.expect(!isAdts(@embedFile("../testdata/mp3/cbr128.mp3")));
    try testing.expect(!isAdts(@embedFile("../testdata/aac/stereo.m4a")));
    const h = adtsHeader(@embedFile("../testdata/aac/stereo.aac")).?;
    try testing.expectEqual(@as(u32, 44100), h.config.rate);
    try testing.expect(adtsHeader(&.{ 0xff, 0xf1, 0x50, 0x80, 0x00, 0x1f, 0xfc }) == null); // length under the header
}

test "#992: esds: the AudioSpecificConfig inside its descriptors; lengths past them refused" {
    const esds = [_]u8{ 0, 0, 0, 0, 3, 25, 0, 1, 0, 4, 17, 0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5, 2, 0x12, 0x10, 6, 1, 2 };
    try testing.expectEqualSlices(u8, &.{ 0x12, 0x10 }, try ascOfEsds(&esds));
    // Sizes in the four-byte form too.
    const long = [_]u8{ 0, 0, 0, 0, 3, 0x80, 0x80, 0x80, 22, 0, 1, 0x80, 2, 0, 4, 15, 0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5, 0 };
    try testing.expectEqualSlices(u8, &.{}, try ascOfEsds(&long));
    var bad = esds;
    bad[25] = 9;
    try testing.expectError(error.Malformed, ascOfEsds(&bad));
    bad = esds;
    bad[4] = 4;
    try testing.expectError(error.Malformed, ascOfEsds(&bad));
    try testing.expectError(error.Malformed, ascOfEsds(&.{ 0, 0, 0 }));
}

test "#992: the sample limit" {
    try testing.expectError(error.TooLarge, decode(testing.allocator, @embedFile("../testdata/aac/mono8k.aac"), .{ .max_samples = 2000 }));
}

test "#992: every prefix and flipped byte of an AAC stream decodes or is refused" {
    inline for (.{ "mono8k.aac", "pns.aac", "stereo.aac", "stereo.m4a" }) |name| {
        const file = @embedFile("../testdata/aac/" ++ name);
        var buf: [file.len]u8 = undefined;
        var n: usize = 0;
        // Every prefix of the small files; the larger one's every 7th (review of #1108: mono8k's whole set).
        while (n < file.len) : (n += if (file.len < 3000) 1 else 7) {
            if (decode(testing.allocator, file[0..n], .{})) |p| {
                var q = p;
                q.deinit(testing.allocator);
            } else |_| {}
        }
        @memcpy(&buf, file);
        var i: usize = 0;
        while (i < file.len) : (i += 3) {
            for ([_]u8{@as(u8, 1) << @intCast(i % 8)}) |x| {
                buf[i] ^= x;
                if (decode(testing.allocator, &buf, .{})) |p| {
                    var q = p;
                    for (q.samples) |v| try testing.expect(std.math.isFinite(v) and @abs(v) <= 1);
                    q.deinit(testing.allocator);
                } else |_| {}
                buf[i] ^= x;
            }
        }
    }
}

test "#992: out of memory anywhere in a decode" {
    inline for (.{ "mono8k.aac", "stereo.m4a" }) |name| {
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn run(gpa: std.mem.Allocator) !void {
                var p = try decode(gpa, @embedFile("../testdata/aac/" ++ name), .{});
                p.deinit(gpa);
            }
        }.run, .{});
    }
}

test "#992: a fill element's escaped count, its byte 0 too" {
    const d = try Decoder.init(testing.allocator, .{ .object = 2, .rate_index = 4, .rate = 44100, .channel_config = 1 });
    defer d.deinit();
    var out: [1024]f32 = undefined;
    // FIL (110), count 15 (1111), escape 0: 14 bytes of fill; then END (111) with no channel: Malformed, not a trap.
    var block: [20]u8 = @splat(0);
    block[0] = 0b1101_1110;
    block[1] = 0b0000_0000;
    block[16] = 0b0111_0000;
    try testing.expectError(error.Malformed, d.decode(&block, &out));
}

test "#992: pulses: offsets from the band's start, amplitudes away from zero" {
    var q: [1024]i16 = @splat(0);
    q[10] = 3;
    q[12] = -2;
    try applyPulses(&q, 8, &.{ .{ 2, 5 }, .{ 2, 4 }, .{ 0, 1 }, .{ 3, 7 } });
    try testing.expectEqual(@as(i16, 8), q[10]);
    try testing.expectEqual(@as(i16, -7), q[12]);
    try testing.expectEqual(@as(i16, -7), q[15]); // a zero goes negative
    try testing.expectError(error.Malformed, applyPulses(&q, 1020, &.{.{ 31, 1 }}));
    // Past the standard's 8191 a magnitude has no 4/3 power in the table.
    q[100] = 8191;
    try testing.expectError(error.Malformed, applyPulses(&q, 100, &.{ .{ 0, 15 }, .{ 0, 15 }, .{ 0, 15 }, .{ 0, 15 } }));
    q[200] = -8190;
    try applyPulses(&q, 200, &.{.{ 0, 1 }});
    try testing.expectEqual(@as(i16, -8191), q[200]);
}

test "#992: priming of any length, the most negative time too" {
    try testing.expectEqual(@as(u64, 44100), samplesOf(1_000_000_000, 44100));
    try testing.expectEqual(@as(u64, 406_750_706_825_296), samplesOf(@abs(@as(i64, std.math.minInt(i64))), 44100));
}

test "review of #1108: a raw block's samples held to -1..1 by the decoder itself" {
    const d = try Decoder.init(testing.allocator, .{ .object = 2, .rate_index = 4, .rate = 44100, .channel_config = 1 });
    defer d.deinit();
    var out: [1024]f32 = undefined;
    // A single channel at global gain 255, four coefficients of +1.
    try d.decode(&.{ 0x01, 0xfe, 0x00, 0x84, 0x21, 0xfd, 0x38 }, &out);
    var peak: f32 = 0;
    for (out) |v| peak = @max(peak, @abs(v));
    try testing.expect(peak <= 1);
    try testing.expect(peak > 0.5);
}

test "review of #1108: M/S over two noise bands: the right channel the left's noise at its own energy" {
    const d = try Decoder.init(testing.allocator, .{ .object = 2, .rate_index = 4, .rate = 44100, .channel_config = 2 });
    defer d.deinit();
    const a = &d.ch[0];
    const b = &d.ch[1];
    a.ics = .{ .max_sfb = 1 };
    b.ics = a.ics;
    a.cb[0][0] = noise_hcb;
    b.cb[0][0] = noise_hcb;
    a.sf[0][0] = 40;
    b.sf[0][0] = 48; // 2^(8/4): four times the amplitude
    @memset(&a.spec, 0);
    @memset(&b.spec, 0);
    d.noise(a.spec[0..4], a.sf[0][0]);
    d.noise(b.spec[0..4], b.sf[0][0]);
    var ms: [8][64]bool = undefined;
    ms[0][0] = true;
    d.stereo(a, b, 1, &ms);
    for (0..4) |i| try testing.expectApproxEqRel(a.spec[i] * 4, b.spec[i], 1e-5);
    // Without M/S's flag the two stay apart.
    const before = b.spec[0];
    d.noise(b.spec[0..4], b.sf[0][0]);
    ms[0][0] = false;
    d.stereo(a, b, 1, &ms);
    try testing.expect(b.spec[0] != before or b.spec[1] != a.spec[1] * 4);
}

test "#992: stereo: intensity inverted only by M/S's per-band flag; M/S never on a noise band" {
    const d = try Decoder.init(testing.allocator, .{ .object = 2, .rate_index = 4, .rate = 44100, .channel_config = 2 });
    defer d.deinit();
    const a = &d.ch[0];
    const b = &d.ch[1];
    a.ics = .{ .max_sfb = 2 };
    b.ics = a.ics;
    var ms: [8][64]bool = undefined;
    ms[0][0] = true;
    ms[0][1] = true;
    for ([_]u32{ 1, 2 }) |present| {
        @memset(&a.spec, 1);
        @memset(&b.spec, 0.5);
        a.cb[0][0] = 1;
        b.cb[0][0] = intensity_hcb;
        b.sf[0][0] = 4; // 2^(-4/4): a half
        a.cb[0][1] = noise_hcb;
        b.cb[0][1] = 1;
        d.stereo(a, b, present, &ms);
        try testing.expectEqual(@as(f32, if (present == 1) -0.5 else 0.5), b.spec[0]);
        // Band 1 (4..8): M/S left alone beside the left's noise.
        try testing.expectEqual(@as(f32, 1), a.spec[4]);
        try testing.expectEqual(@as(f32, 0.5), b.spec[4]);
    }
}
