// SPDX-License-Identifier: MIT

//! `zui.media.flac` (#1095): FLAC, the Free Lossless Audio Codec, decoded to the samples `zui.audio` plays: the
//! native stream (`fLaC`, its metadata blocks, then frames), and FLAC frames in Ogg, Matroska (`A_FLAC`) and MP4
//! (`fLaC`, its `dfLa` box) through `decodeContainer`. Frames are checked by their header's CRC-8 and their whole
//! CRC-16; subframes constant, verbatim, fixed (orders 0 to 4) and linear predictive (orders 1 to 32), with wasted
//! bits, Rice-coded residuals in partitions (4- or 5-bit parameters, escaped partitions), and the three stereo
//! decorrelations; 4 to 32 bits a sample, 1 to 8 channels, any rate. A frame that doesn't check out is passed over
//! to the next sync code, as the RFC suggests; a frame whose rate, channels or depth differ from the stream's is
//! refused (RFC 9639 §9: a decoder may stop there). The seek table is read (`Info.seek_points`) and `seekOffset`
//! finds the frame holding a sample, for a player.
//!
//! Specification: RFC 9639, https://www.rfc-editor.org/rfc/rfc9639 (FLAC-in-Ogg: §10.1; Matroska and MP4: §10).
//! ponytail: the MD5 of the decoded audio isn't checked; a file decodes whole (streaming: #1100).

const std = @import("std");
const wav = @import("wav.zig");
const ogg = @import("ogg.zig");
const mkv = @import("mkv.zig");
const mp4 = @import("mp4.zig");

pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

/// The most channels a frame carries (RFC 9639 Table 16: 8).
pub const max_channels = 8;
/// The most samples a block holds (16 bits less one, plus one).
pub const max_block = 65535;
/// The most seek points read; past them the rest are left out.
pub const max_seek_points = 65536;
/// The most metadata blocks walked before the frames.
pub const max_blocks = 1024;

/// A seek point (§8.5.1): the first sample of a frame, its offset from the first frame's start, its samples.
pub const SeekPoint = struct { sample: u64, offset: u64, samples: u16 };

/// The stream's STREAMINFO (§8.2), and its seek table when there is one.
pub const Info = struct {
    min_block: u16,
    max_block: u16,
    min_frame: u32,
    max_frame: u32,
    rate: u32,
    channels: u8,
    bits: u8,
    /// Interchannel samples in all; 0: unknown.
    total: u64,
    /// The seek table's points (placeholders left out), in the arena or the bytes given: borrowed.
    seek_points: []const SeekPoint = &.{},

    /// STREAMINFO's 34 bytes. A rate of 0, a block size under 16 or a minimum past the maximum: `Malformed`.
    pub fn parse(b: []const u8) Error!Info {
        if (b.len < 34) return error.Malformed;
        const rate: u32 = (@as(u32, b[10]) << 12) | (@as(u32, b[11]) << 4) | (b[12] >> 4);
        const info: Info = .{
            .min_block = std.mem.readInt(u16, b[0..2], .big),
            .max_block = std.mem.readInt(u16, b[2..4], .big),
            .min_frame = std.mem.readInt(u24, b[4..7], .big),
            .max_frame = std.mem.readInt(u24, b[7..10], .big),
            .rate = rate,
            .channels = ((b[12] >> 1) & 7) + 1,
            .bits = (((b[12] & 1) << 4) | (b[13] >> 4)) + 1,
            .total = (@as(u64, b[13] & 0xf) << 32) | std.mem.readInt(u32, b[14..18], .big),
        };
        if (info.rate == 0 or info.min_block < 16 or info.min_block > info.max_block or info.bits < 4) return error.Malformed;
        return info;
    }
};

/// Whether `bytes` begin a native FLAC stream (`fLaC`, after an ID3v2 tag some files carry).
pub fn isFlac(bytes: []const u8) bool {
    const at = id3Length(bytes) orelse return false;
    return bytes.len >= at + 4 and std.mem.eql(u8, bytes[at..][0..4], "fLaC");
}

/// An ID3v2 tag's length at the start (its syncsafe size, the footer's 10 more), 0 none; null: one cut short.
fn id3Length(bytes: []const u8) ?usize {
    if (bytes.len < 10 or !std.mem.eql(u8, bytes[0..3], "ID3")) return 0;
    var size: usize = 0;
    for (bytes[6..10]) |c| {
        if (c & 0x80 != 0) return null;
        size = (size << 7) | c;
    }
    const total = 10 + size + (if (bytes[5] & 0x10 != 0) @as(usize, 10) else 0);
    return if (total <= bytes.len) total else null;
}

pub const Limits = struct {
    /// The most samples (all channels) decoded: 2^25, about 6 minutes of stereo at 44.1 kHz.
    max_samples: usize = 1 << 25,
    /// #993: a file holding a video read for its sound too (a video player\'s), not `Unsupported`.
    with_video: bool = false,
};

/// A native FLAC stream decoded whole into samples (-1..1). No frame decoded: `Malformed`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!wav.Pcm {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const start = id3Length(bytes) orelse return error.Malformed;
    if (bytes.len < start + 4 or !std.mem.eql(u8, bytes[start..][0..4], "fLaC")) return error.Unsupported;
    const meta = try readMetadata(arena.allocator(), bytes[start + 4 ..]);
    var out: Output = .init(meta.info, limits);
    errdefer out.deinit(gpa);
    var frames = bytes[start + 4 + meta.len ..];
    const d = try gpa.create(Decoder);
    defer gpa.destroy(d);
    d.* = .{ .info = meta.info };
    while (frames.len >= 2 and d.withinBudget()) {
        if (d.frame(gpa, frames, &out)) |used| {
            frames = frames[used..];
        } else |e| switch (e) {
            error.TooLarge, error.OutOfMemory => |x| return x,
            // Past a frame that doesn't check out: the next sync code (0xFFF8 or 0xFFF9) after its start.
            else => frames = frames[nextSync(frames, 1)..],
        }
    }
    return out.finish(gpa);
}

/// The metadata blocks after `fLaC`: STREAMINFO first, the seek table read, the others stepped over by size.
fn readMetadata(arena: std.mem.Allocator, b: []const u8) Error!struct { info: Info, len: usize } {
    var at: usize = 0;
    var info: ?Info = null;
    var points: []const SeekPoint = &.{};
    var n: usize = 0;
    while (true) : (n += 1) {
        if (n == max_blocks or b.len - at < 4) return error.Malformed;
        const last = b[at] & 0x80 != 0;
        const kind = b[at] & 0x7f;
        const len: usize = std.mem.readInt(u24, b[at + 1 ..][0..3], .big);
        at += 4;
        if (len > b.len - at or kind == 127) return error.Malformed;
        const body = b[at..][0..len];
        if (n == 0) {
            if (kind != 0) return error.Malformed; // STREAMINFO MUST be first (§8)
            info = try Info.parse(body);
        } else if (kind == 0) return error.Malformed // only one
        else if (kind == 3) points = try seekTable(arena, body);
        at += len;
        if (last) break;
    }
    var i = info.?;
    i.seek_points = points;
    return .{ .info = i, .len = at };
}

/// A SEEKTABLE block's points (§8.5): 18 bytes each, placeholders (sample 2^64-1) left out, at most
/// `max_seek_points`.
fn seekTable(arena: std.mem.Allocator, body: []const u8) Error![]const SeekPoint {
    if (body.len % 18 != 0) return error.Malformed;
    const n = @min(body.len / 18, max_seek_points);
    var out = try arena.alloc(SeekPoint, n);
    var kept: usize = 0;
    for (0..n) |k| {
        const p = body[k * 18 ..][0..18];
        const sample = std.mem.readInt(u64, p[0..8], .big);
        if (sample == std.math.maxInt(u64)) continue;
        out[kept] = .{ .sample = sample, .offset = std.mem.readInt(u64, p[8..16], .big), .samples = std.mem.readInt(u16, p[16..18], .big) };
        kept += 1;
    }
    return out[0..kept];
}

/// The offset, from the first frame's start, of the frame at or before interchannel sample `sample`: by the
/// seek table (its last point at or before), else 0; a player reads frames on from there. Null: no frame.
pub fn seekOffset(info: Info, sample: u64) u64 {
    var best: u64 = 0;
    for (info.seek_points) |p| {
        if (p.sample <= sample) best = p.offset else break;
    }
    return best;
}

/// The index of the next possible frame start at or after `from` (0xFFF8 or 0xFFF9 on a byte boundary), else the
/// end.
fn nextSync(b: []const u8, from: usize) usize {
    var i = from;
    while (i + 1 < b.len) : (i += 1) {
        if (b[i] == 0xff and b[i + 1] & 0xfe == 0xf8) return i;
    }
    return b.len;
}

/// Decoded samples gathered as f32, within the budget.
const Output = struct {
    info: Info,
    samples: std.ArrayList(f32) = .empty,
    max: usize,
    frames: usize = 0,

    // STREAMINFO's total isn't trusted for room: the list grows as frames decode.
    fn init(info: Info, limits: Limits) Output {
        return .{ .info = info, .max = limits.max_samples };
    }
    fn deinit(o: *Output, gpa: std.mem.Allocator) void {
        o.samples.deinit(gpa);
    }
    fn finish(o: *Output, gpa: std.mem.Allocator) Error!wav.Pcm {
        if (o.frames == 0) return error.Malformed;
        return .{ .rate = o.info.rate, .channels = o.info.channels, .samples = try o.samples.toOwnedSlice(gpa) };
    }
};

/// Bits read most significant first (§9: every field big-endian), every read checked against the bytes.
const Bits = struct {
    b: []const u8,
    at: usize = 0,

    fn uint(r: *Bits, n: u7) Error!u64 {
        if (n == 0) return 0;
        if (n > 64 or r.at + n > r.b.len * 8) return error.Malformed;
        var v: u64 = 0;
        var left: u7 = n;
        while (left > 0) {
            const used: u4 = @intCast(r.at & 7);
            const avail: u7 = 8 - @as(u7, used);
            const take = @min(avail, left);
            const byte: u64 = r.b[r.at >> 3];
            const chunk = (byte >> @intCast(avail - take)) & ((@as(u64, 1) << @intCast(take)) - 1);
            v = (v << @intCast(take)) | chunk;
            r.at += take;
            left -= take;
        }
        return v;
    }
    fn sint(r: *Bits, n: u7) Error!i64 {
        if (n == 0) return 0;
        const v = try r.uint(n);
        if (n == 64) return @bitCast(v);
        const sign = @as(u64, 1) << @intCast(n - 1);
        return @as(i64, @intCast(v ^ sign)) - @as(i64, @intCast(sign));
    }
    fn bit(r: *Bits) Error!bool {
        return (try r.uint(1)) == 1;
    }
    /// Zeros up to a one, counted (the one read); at most `max` of them.
    fn unary(r: *Bits, max: u64) Error!u64 {
        var n: u64 = 0;
        while (true) {
            if (r.at >= r.b.len * 8) return error.Malformed;
            // A whole byte of zeros from a byte boundary at a time.
            if (r.at & 7 == 0 and r.b[r.at >> 3] == 0) {
                n += 8;
                r.at += 8;
            } else if (try r.bit()) return n else n += 1;
            if (n > max) return error.Malformed;
        }
    }
    fn alignByte(r: *Bits) void {
        r.at = (r.at + 7) & ~@as(usize, 7);
    }
};

/// CRC-8, polynomial x^8 + x^2 + x + 1, initialised to 0 (§9.1.8).
fn crc8(b: []const u8) u8 {
    var c: u8 = 0;
    for (b) |x| {
        c ^= x;
        for (0..8) |_| c = if (c & 0x80 != 0) (c << 1) ^ 0x07 else c << 1;
    }
    return c;
}

/// CRC-16, polynomial x^16 + x^15 + x^2 + 1, initialised to 0 (§9.3).
fn crc16(b: []const u8) u16 {
    var c: u16 = 0;
    for (b) |x| {
        c ^= @as(u16, x) << 8;
        for (0..8) |_| c = if (c & 0x8000 != 0) (c << 1) ^ 0x8005 else c << 1;
    }
    return c;
}

/// A frame decoder for one stream: what STREAMINFO says, and a block's samples a channel.
pub const Decoder = struct {
    info: Info,
    block: [max_channels][max_block]i64 = undefined,
    /// Work done (bits read, and samples times their predictor's order plus one) by frames that decoded, and by
    /// those that didn't: a stream of frames that don't check out is held to `withinBudget`.
    good: u64 = 0,
    bad: u64 = 0,

    /// What a frame can cost at worst: every sample of the largest block, each channel, through order 32.
    const worst_frame: u64 = @as(u64, max_block) * max_channels * 33;

    /// Failed frames may cost what the good ones did, and four worst frames more.
    fn withinBudget(d: *const Decoder) bool {
        return d.bad <= d.good +| 4 * worst_frame;
    }

    /// A frame at the start of `b` decoded and its samples appended to `out`: how many bytes it took.
    fn frame(d: *Decoder, gpa: std.mem.Allocator, b: []const u8, out: *Output) Error!usize {
        var r: Bits = .{ .b = b };
        var work: u64 = 0;
        errdefer d.bad +|= work +| r.at;
        // Sync code 0b111111111111100 and the blocking bit (§9.1).
        if (try r.uint(15) != 0x7ffc) return error.Malformed;
        _ = try r.bit();
        const bs_code = try r.uint(4);
        const rate_code = try r.uint(4);
        const ch_code = try r.uint(4);
        const bits_code = try r.uint(3);
        if (try r.bit()) return error.Malformed; // reserved
        // The coded number: UTF-8's shape, up to 7 bytes (§9.1.5); its value unused here.
        const first = try r.uint(8);
        const extra: u8 = if (first & 0x80 == 0) 0 else switch (@clz(@as(u8, @intCast(~first & 0xff)))) {
            2 => 1,
            3 => 2,
            4 => 3,
            5 => 4,
            6 => 5,
            7 => 6,
            else => return error.Malformed,
        };
        for (0..extra) |_| if (try r.uint(8) & 0xc0 != 0x80) return error.Malformed;
        const block: usize = switch (bs_code) {
            0 => return error.Malformed,
            1 => 192,
            2...5 => @as(usize, 576) << @intCast(bs_code - 2),
            6 => @as(usize, @intCast(try r.uint(8))) + 1,
            7 => @as(usize, @intCast(try r.uint(16))) + 1,
            else => @as(usize, 256) << @intCast(bs_code - 8),
        };
        const rate: u32 = switch (rate_code) {
            0 => d.info.rate,
            1 => 88200,
            2 => 176400,
            3 => 192000,
            4 => 8000,
            5 => 16000,
            6 => 22050,
            7 => 24000,
            8 => 32000,
            9 => 44100,
            10 => 48000,
            11 => 96000,
            12 => @as(u32, @intCast(try r.uint(8))) * 1000,
            13 => @intCast(try r.uint(16)),
            14 => @as(u32, @intCast(try r.uint(16))) * 10,
            else => return error.Malformed,
        };
        const bits: u8 = switch (bits_code) {
            0 => d.info.bits,
            1 => 8,
            2 => 12,
            3 => return error.Malformed,
            4 => 16,
            5 => 20,
            6 => 24,
            else => 32,
        };
        const channels: usize = if (ch_code < 8) ch_code + 1 else if (ch_code <= 10) 2 else return error.Malformed;
        // The header's CRC-8 over every byte before it.
        const head_len = r.at / 8;
        if (try r.uint(8) != crc8(b[0..head_len])) return error.Malformed;
        // RFC 9639 §9: a stream whose properties change may be refused; buffers are sized by STREAMINFO.
        if (rate != d.info.rate or channels != d.info.channels or bits != d.info.bits or block > d.info.max_block) return error.Malformed;
        if (out.samples.items.len + block * channels > out.max) return error.TooLarge;

        for (0..channels) |c| {
            // The side channel takes one more bit (§4.2).
            const side = (ch_code == 8 and c == 1) or (ch_code == 9 and c == 0) or (ch_code == 10 and c == 1);
            try subframe(&r, d.block[c][0..block], @as(u8, bits) + @intFromBool(side), &work);
        }
        r.alignByte();
        const end = r.at / 8;
        if (end + 2 > b.len) return error.Malformed;
        if (std.mem.readInt(u16, b[end..][0..2], .big) != crc16(b[0..end])) return error.Malformed;

        // Decorrelated back to left and right (§4.2).
        const l = d.block[0][0..block];
        const s = d.block[1][0..block];
        switch (ch_code) {
            8 => for (l, s) |a, *x| {
                x.* = a - x.*; // left, side: right = left - side
            },
            9 => for (l, s) |*a, x| {
                a.* = a.* + x; // side, right: left = side + right
            },
            10 => for (l, s) |*a, *x| {
                const mid = (a.* << 1) | (x.* & 1);
                a.* = (mid + x.*) >> 1;
                x.* = (mid - x.*) >> 1;
            },
            else => {},
        }
        // The samples within the stream's depth, scaled to -1..1, interleaved.
        const lim = @as(i64, 1) << @intCast(bits - 1);
        const add = block * channels;
        const scale: f32 = 1.0 / @as(f32, @floatFromInt(lim));
        const at = out.samples.items.len;
        for (0..block) |i| for (0..channels) |c| {
            const v = d.block[c][i];
            if (v < -lim or v >= lim) return error.Malformed;
        };
        try out.samples.ensureUnusedCapacity(gpa, add);
        out.samples.items.len = at + add;
        const dst = out.samples.items[at..];
        for (0..block) |i| for (0..channels) |c| {
            dst[i * channels + c] = @as(f32, @floatFromInt(d.block[c][i])) * scale;
        };
        out.frames += 1;
        d.good +|= work +| r.at;
        return end + 2;
    }
};

/// A subframe's `out.len` samples at `bits` a sample (§9.2).
fn subframe(r: *Bits, out: []i64, bits_in: u8, work: *u64) Error!void {
    if (try r.bit()) return error.Malformed; // a zero bit first
    const kind = try r.uint(6);
    var wasted: u8 = 0;
    if (try r.bit()) {
        const k = try r.unary(32) + 1;
        if (k >= bits_in) return error.Malformed; // at least one bit left (§9.2.2)
        wasted = @intCast(k);
    }
    const bits: u7 = @intCast(bits_in - wasted);
    // Charged before the work is done: samples times the predictor's order plus one.
    const order: u64 = switch (kind) {
        8...12 => kind - 8,
        32...63 => kind - 31,
        else => 0,
    };
    work.* +|= out.len * (order + 1);
    switch (kind) {
        0 => {
            const v = try r.sint(bits);
            @memset(out, v);
        },
        1 => for (out) |*x| {
            x.* = try r.sint(bits);
        },
        8...12 => try fixed(r, out, @intCast(kind - 8), bits),
        32...63 => try lpc(r, out, @intCast(kind - 31), bits),
        else => return error.Malformed,
    }
    if (wasted > 0) for (out) |*x| {
        x.* <<= @intCast(wasted);
    };
}

/// The fixed predictors' coefficients (§9.2.5), past samples newest first.
const fixed_coefs = [5][]const i64{ &.{}, &.{1}, &.{ 2, -1 }, &.{ 3, -3, 1 }, &.{ 4, -6, 4, -1 } };

fn fixed(r: *Bits, out: []i64, order: usize, bits: u7) Error!void {
    if (order > out.len) return error.Malformed;
    for (out[0..order]) |*x| x.* = try r.sint(bits);
    try residual(r, out, order);
    try predict(out, order, fixed_coefs[order], 0, bits);
}

fn lpc(r: *Bits, out: []i64, order: usize, bits: u7) Error!void {
    if (order > out.len) return error.Malformed;
    for (out[0..order]) |*x| x.* = try r.sint(bits);
    const precision = try r.uint(4) + 1;
    if (precision == 16) return error.Malformed; // 0b1111 is forbidden
    const shift = try r.sint(5);
    if (shift < 0) return error.Malformed; // MUST NOT be negative (§9.2.6)
    var coefs: [32]i64 = undefined;
    for (coefs[0..order]) |*c| c.* = try r.sint(@intCast(precision));
    try residual(r, out, order);
    try predict(out, order, coefs[0..order], @intCast(shift), bits);
}

/// The residuals in `out[order..]` turned into samples: each the prediction from the samples before it, shifted,
/// plus its residual; every sample held to the subframe's depth (a hostile stream's can't grow without bound).
fn predict(out: []i64, order: usize, coefs: []const i64, shift: u6, bits: u7) Error!void {
    const lim = @as(i64, 1) << @intCast(bits - 1);
    for (out[0..order]) |x| if (x < -lim or x >= lim) return error.Malformed;
    for (order..out.len) |i| {
        var sum: i64 = 0;
        for (coefs, 1..) |c, k| sum += c * out[i - k];
        const v = (sum >> shift) + out[i];
        if (v < -lim or v >= lim) return error.Malformed;
        out[i] = v;
    }
}

/// The coded residual (§9.2.7) into `out[order..]`.
fn residual(r: *Bits, out: []i64, order: usize) Error!void {
    const method = try r.uint(2);
    if (method > 1) return error.Malformed;
    const param_bits: u7 = if (method == 0) 4 else 5;
    const escape: u64 = if (method == 0) 15 else 31;
    const porder: u6 = @intCast(try r.uint(4));
    const parts = @as(usize, 1) << porder;
    if (out.len % parts != 0) return error.Malformed;
    const each = out.len >> porder;
    if (each <= order and !(porder == 0 and each >= order)) return error.Malformed;
    var at = order;
    for (0..parts) |p| {
        const n = if (p == 0) each - order else each;
        const k = try r.uint(param_bits);
        if (k == escape) {
            const width: u7 = @intCast(try r.uint(5));
            for (out[at..][0..n]) |*x| x.* = try r.sint(width);
        } else {
            for (out[at..][0..n]) |*x| {
                // A folded value past 32 bits can't be a residual (§9.2.7.3).
                const q = try r.unary(@as(u64, 1) << 32 >> @intCast(k));
                const folded = (q << @intCast(k)) | try r.uint(@intCast(k));
                if (folded >> 32 != 0) return error.Malformed;
                const v: i64 = @intCast(folded >> 1);
                x.* = if (folded & 1 == 0) v else -v - 1;
            }
        }
        at += n;
    }
}

/// FLAC frames in Ogg, Matroska or MP4 (the first FLAC track; with a video `Unsupported`), decoded whole.
pub fn decodeContainer(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!wav.Pcm {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (ogg.sniff(bytes)) {
        var d = ogg.parse(gpa, bytes, .{}) catch |e| return mapErr(e);
        defer d.deinit();
        if (!limits.with_video) for (d.tracks) |t| if (t.kind == .video) return error.Unsupported;
        const track = for (d.tracks, 0..) |t, i| {
            if (t.codec == .flac) break i;
        } else return error.Unsupported;
        // The first packet (§10.1): 0x7F "FLAC", the mapping's version (1: `ogg` names no other FLAC), a count,
        // "fLaC", STREAMINFO's header.
        const info = try Info.parse(d.tracks[track].head[17..]);
        return run(gpa, info, d.packets, track, limits);
    }
    if (mkv.sniff(bytes) != null) {
        var d = mkv.parse(gpa, bytes, .{}) catch |e| return mapErr(e);
        defer d.deinit(gpa);
        if (!limits.with_video) for (d.tracks) |t| if (t.kind == .video) return error.Unsupported;
        const track = for (d.tracks) |t| {
            if (t.kind == .audio and std.mem.eql(u8, t.codec_id, "A_FLAC") and !t.encoded) break t;
        } else return error.Unsupported;
        // CodecPrivate: "fLaC" and the metadata blocks.
        if (track.private.len < 4 or !std.mem.eql(u8, track.private[0..4], "fLaC")) return error.Malformed;
        const meta = try readMetadata(a, track.private[4..]);
        return run(gpa, meta.info, d.packets, track.number, limits);
    }
    if (mp4.sniff(bytes) != null) {
        var d = mp4.parse(gpa, bytes, .{}) catch |e| return mapErr(e);
        defer d.deinit(gpa);
        if (!limits.with_video) for (d.tracks) |t| if (t.kind == .video) return error.Unsupported;
        const track = for (d.tracks) |t| {
            if (t.kind == .audio and std.mem.eql(u8, &t.format, "fLaC")) break t;
        } else return error.Unsupported;
        // `dfLa`: a version and flags, then the metadata blocks (FLAC in ISOBMFF §3.3.2).
        if (track.config.len < 4 or track.config[0] != 0) return error.Malformed;
        const meta = try readMetadata(a, track.config[4..]);
        return run(gpa, meta.info, d.packets, track.id, limits);
    }
    return error.Unsupported;
}

fn mapErr(e: anyerror) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        else => error.Malformed,
    };
}

/// A track's packets, each a frame (Ogg's header packets, which don't start with a sync code, passed over).
fn run(gpa: std.mem.Allocator, info: Info, packets: anytype, track: anytype, limits: Limits) Error!wav.Pcm {
    var out: Output = .init(info, limits);
    errdefer out.deinit(gpa);
    const d = try gpa.create(Decoder);
    defer gpa.destroy(d);
    d.* = .{ .info = info };
    for (packets) |p| {
        if (!d.withinBudget()) break;
        if (p.track != track) continue;
        if (p.data.len < 2 or p.data[0] != 0xff) continue;
        _ = d.frame(gpa, p.data, &out) catch |e| switch (e) {
            error.TooLarge, error.OutOfMemory => |x| return x,
            else => continue,
        };
    }
    return out.finish(gpa);
}

const testing = std.testing;

/// The decode of a fixture against its PCM: s16 (`.raw`) or, for 24 bits, s32 with the low byte 0.
fn expectFixture(comptime name: []const u8, comptime file: []const u8) !void {
    const gpa = testing.allocator;
    var pcm = try decodeAny(gpa, @embedFile("testdata/flac/" ++ file), .{});
    defer pcm.deinit(gpa);
    const raw = @embedFile("testdata/flac/" ++ name ++ ".raw");
    const wide = comptime std.mem.eql(u8, name, "st24") or std.mem.eql(u8, name, "wasted");
    const n = if (wide) raw.len / 4 else raw.len / 2;
    try testing.expectEqual(n, pcm.samples.len);
    for (0..n) |i| {
        const want: f32 = if (wide)
            @as(f32, @floatFromInt(std.mem.readInt(i32, raw[i * 4 ..][0..4], .little) >> 8)) / (1 << 23)
        else
            @as(f32, @floatFromInt(std.mem.readInt(i16, raw[i * 2 ..][0..2], .little))) / (1 << 15);
        try testing.expectEqual(want, pcm.samples[i]);
    }
}

fn decodeAny(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!wav.Pcm {
    return if (isFlac(bytes)) decode(gpa, bytes, limits) else decodeContainer(gpa, bytes, limits);
}

test "#1095: FLAC decoded sample for sample: every stereo mode, fixed and LPC predictors, verbatim, constant, 24 bits, 5.1" {
    inline for (.{ "st_auto", "st_indep", "st_left_side", "st_right_side", "st_mid_side", "mono_fixed", "mono_fixed4", "wasted", "mono_levinson", "mono_cholesky", "mono_verbatim", "mono_rice5", "st24", "surround", "silence" }) |name| {
        try expectFixture(name, name ++ ".flac");
    }
}

test "#1095: FLAC in Ogg, Matroska and MP4: the same samples" {
    inline for (.{ "st_auto.oga", "st_auto.mka", "st_auto.mp4" }) |file| try expectFixture("st_auto", file);
}

test "#1095: STREAMINFO and the stream's facts" {
    const gpa = testing.allocator;
    const bytes = @embedFile("testdata/flac/st24.flac");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const meta = try readMetadata(arena.allocator(), bytes[4..]);
    try testing.expectEqual(@as(u32, 44100), meta.info.rate);
    try testing.expectEqual(@as(u8, 2), meta.info.channels);
    try testing.expectEqual(@as(u8, 24), meta.info.bits);
    try testing.expectEqual(@as(u64, 8820), meta.info.total);
    try testing.expect(isFlac(bytes));
    try testing.expect(!isFlac("fLa"));
    // An ID3v2 tag before it.
    var tagged: std.ArrayList(u8) = .empty;
    defer tagged.deinit(gpa);
    try tagged.appendSlice(gpa, "ID3\x04\x00\x00\x00\x00\x00\x05hello");
    try tagged.appendSlice(gpa, bytes);
    try testing.expect(isFlac(tagged.items));
    var pcm = try decodeAny(gpa, tagged.items, .{});
    defer pcm.deinit(gpa);
    try testing.expectEqual(@as(usize, 8820 * 2), pcm.samples.len);
}

test "review of #1108: STREAMINFO's minimum block under 16 refused; 16 taken" {
    var b = @embedFile("testdata/flac/st24.flac")[8..][0..34].*;
    std.mem.writeInt(u16, b[0..2], 15, .big);
    try testing.expectError(error.Malformed, Info.parse(&b));
    std.mem.writeInt(u16, b[0..2], 16, .big);
    _ = try Info.parse(&b);
}

test "review of #1108: an Ogg file with a video beside FLAC isn't a sound" {
    const f = @embedFile("testdata/flac/theora_flac.ogg");
    try testing.expectError(error.Unsupported, decodeContainer(testing.allocator, f, .{}));
    var pcm = try decodeContainer(testing.allocator, f, .{ .with_video = true });
    pcm.deinit(testing.allocator);
}

test "review of #1108: every prefix of a small FLAC stream, a byte at a time" {
    const f = @embedFile("testdata/flac/silence.flac");
    for (0..f.len) |n| {
        if (decodeAny(testing.allocator, f[0..n], .{})) |p| {
            var pcm = p;
            pcm.deinit(testing.allocator);
        } else |_| {}
    }
}

test "#1095: CRCs as the RFC's polynomials give them" {
    // CRC-8 (x^8+x^2+x+1) and CRC-16 (x^16+x^15+x^2+1, the "CRC-16/BUYPASS" check value) of "123456789".
    try testing.expectEqual(@as(u8, 0xf4), crc8("123456789"));
    try testing.expectEqual(@as(u16, 0xfee8), crc16("123456789"));
}

test "#1095: hostile FLAC: every prefix, byte flips and out of memory, never a panic; the budget held" {
    const gpa = testing.allocator;
    const files = [_][]const u8{ @embedFile("testdata/flac/st_auto.flac"), @embedFile("testdata/flac/mono_levinson.flac"), @embedFile("testdata/flac/st_auto.oga"), @embedFile("testdata/flac/st_auto.mp4") };
    var buf: [64 << 10]u8 = undefined;
    for (files) |f| {
        var n: usize = 0;
        while (n < f.len) : (n += @max(1, f.len / 131)) {
            if (decodeAny(gpa, f[0..n], .{})) |p| {
                var pcm = p;
                pcm.deinit(gpa);
            } else |_| {}
        }
        var prng: std.Random.DefaultPrng = .init(f.len);
        const r = prng.random();
        for (0..80) |_| {
            @memcpy(buf[0..f.len], f);
            for (0..1 + r.uintLessThan(usize, 6)) |_| buf[r.uintLessThan(usize, f.len)] ^= @as(u8, 1) << r.int(u3);
            if (decodeAny(gpa, buf[0..f.len], .{})) |p| {
                var pcm = p;
                for (pcm.samples) |v| try testing.expect(v >= -1 and v < 1);
                pcm.deinit(gpa);
            } else |_| {}
        }
    }
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = i });
        if (decodeAny(fa.allocator(), files[0], .{})) |p| {
            var pcm = p;
            pcm.deinit(fa.allocator());
            break;
        } else |e| try testing.expectEqual(error.OutOfMemory, e);
    }
    try testing.expectError(error.TooLarge, decodeAny(gpa, files[0], .{ .max_samples = 1000 }));
}

/// Bits written most significant first, for frames built by hand.
const TestBits = struct {
    buf: [64 << 10]u8 = @splat(0),
    at: usize = 0,

    fn put(w: *TestBits, v: u64, n: u7) void {
        var i: u7 = n;
        while (i > 0) {
            i -= 1;
            if ((v >> @intCast(i)) & 1 == 1) w.buf[w.at >> 3] |= @as(u8, 0x80) >> @intCast(w.at & 7);
            w.at += 1;
        }
    }
    fn bytes(w: *TestBits) []const u8 {
        return w.buf[0 .. (w.at + 7) / 8];
    }
    /// The header's CRC-8 after the `len` bytes so far.
    fn crc8Here(w: *TestBits) void {
        w.put(crc8(w.bytes()), 8);
    }
    fn end(w: *TestBits) []const u8 {
        w.at = (w.at + 7) & ~@as(usize, 7);
        w.put(crc16(w.bytes()), 16);
        return w.bytes();
    }
};

const test_info: Info = .{ .min_block = 16, .max_block = 4096, .min_frame = 0, .max_frame = 0, .rate = 44100, .channels = 1, .bits = 16, .total = 0 };

/// A mono 16-bit 44.1 kHz frame header: `bs_code`, its extra bits, the coded number's bytes.
fn testHeader(w: *TestBits, bs_code: u4, bs_extra: []const u8, number: []const u8) void {
    w.put(0x7ffc, 15);
    w.put(0, 1);
    w.put(bs_code, 4);
    w.put(9, 4); // 44.1 kHz
    w.put(0, 4); // mono
    w.put(4, 3); // 16 bits
    w.put(0, 1);
    for (number) |c| w.put(c, 8);
    for (bs_extra) |c| w.put(c, 8);
    w.crc8Here();
}

fn testFrame(frame_bytes: []const u8) ![]f32 {
    const gpa = testing.allocator;
    const d = try gpa.create(Decoder);
    defer gpa.destroy(d);
    d.* = .{ .info = test_info };
    var out: Output = .init(test_info, .{});
    errdefer out.deinit(gpa);
    try testing.expectEqual(frame_bytes.len, try d.frame(gpa, frame_bytes, &out));
    return out.samples.toOwnedSlice(gpa);
}

test "#1095: frames built by hand: an 8-bit block size, a two-byte frame number, an escaped partition" {
    var w: TestBits = .{};
    testHeader(&w, 6, &.{7}, &.{ 0xc2, 0x80 }); // block 8; frame 128
    w.put(0, 1);
    w.put(8, 6); // fixed, order 0
    w.put(0, 1);
    w.put(0, 2); // 4-bit Rice parameters
    w.put(0, 4); // one partition
    w.put(15, 4); // escaped
    w.put(4, 5); // 4 bits a residual
    const want = [_]i64{ 1, -1, 7, -8, 0, 3, -3, 2 };
    for (want) |v| w.put(@as(u4, @truncate(@as(u64, @bitCast(v)))), 4);
    const got = try testFrame(w.end());
    defer testing.allocator.free(got);
    for (want, got) |v, g| try testing.expectEqual(@as(f32, @floatFromInt(v)) / 32768, g);

    // A continuation byte that isn't one: refused.
    var bad: TestBits = .{};
    testHeader(&bad, 6, &.{7}, &.{ 0xc2, 0x00 });
    bad.put(0, 1);
    bad.put(0, 6); // constant 0: a frame whole but for that byte
    bad.put(0, 1);
    bad.put(0, 16);
    _ = bad.end();
    var out: Output = .init(test_info, .{});
    defer out.deinit(testing.allocator);
    const d = try testing.allocator.create(Decoder);
    defer testing.allocator.destroy(d);
    d.* = .{ .info = test_info };
    try testing.expectError(error.Malformed, d.frame(testing.allocator, bad.bytes(), &out));
}

test "#1095: frames built by hand: a 256-sample block of zeros, a constant with wasted bits" {
    var w: TestBits = .{};
    testHeader(&w, 8, &.{}, &.{0}); // block 256
    w.put(0, 1);
    w.put(8, 6);
    w.put(0, 1);
    w.put(0, 2);
    w.put(0, 4);
    w.put(15, 4);
    w.put(0, 5); // residuals of no bits: all zero
    const zeros = try testFrame(w.end());
    defer testing.allocator.free(zeros);
    try testing.expectEqual(@as(usize, 256), zeros.len);
    for (zeros) |z| try testing.expectEqual(@as(f32, 0), z);

    var c: TestBits = .{};
    testHeader(&c, 6, &.{15}, &.{1}); // block 16
    c.put(0, 1);
    c.put(0, 6); // constant
    c.put(1, 1);
    c.put(0b001, 3); // 3 wasted bits
    c.put(5, 13);
    const k = try testFrame(c.end());
    defer testing.allocator.free(k);
    try testing.expectEqual(@as(usize, 16), k.len);
    for (k) |x| try testing.expectEqual(@as(f32, 40) / 32768, x);
}

test "#1095: the seek table: placeholders left out, the point at or before a sample" {
    var body: [54]u8 = undefined;
    const pts = [_][3]u64{ .{ 0, 0, 4608 }, .{ std.math.maxInt(u64), 0, 0 }, .{ 9216, 7000, 4608 } };
    for (pts, 0..) |p, i| {
        std.mem.writeInt(u64, body[i * 18 ..][0..8], p[0], .big);
        std.mem.writeInt(u64, body[i * 18 + 8 ..][0..8], p[1], .big);
        std.mem.writeInt(u16, body[i * 18 + 16 ..][0..2], @intCast(p[2]), .big);
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var info = test_info;
    info.seek_points = try seekTable(arena.allocator(), &body);
    try testing.expectEqual(@as(usize, 2), info.seek_points.len);
    try testing.expectEqual(@as(u64, 0), seekOffset(info, 9215));
    try testing.expectEqual(@as(u64, 7000), seekOffset(info, 9216));
    try testing.expectEqual(@as(u64, 7000), seekOffset(info, 20000));
    try testing.expectError(error.Malformed, seekTable(arena.allocator(), body[0..17]));
}

test "#1095: an ID3v2 tag with a footer before the stream" {
    const gpa = testing.allocator;
    const bytes = @embedFile("testdata/flac/silence.flac");
    var tagged: std.ArrayList(u8) = .empty;
    defer tagged.deinit(gpa);
    try tagged.appendSlice(gpa, "ID3\x04\x00\x10\x00\x00\x00\x00" ++ "3DI\x04\x00\x10\x00\x00\x00\x00");
    try tagged.appendSlice(gpa, bytes);
    try testing.expect(isFlac(tagged.items));
    try testing.expect(!isFlac(tagged.items[0..15]));
}

/// Ogg's CRC-32 (polynomial 0x04C11DB7, not reflected) of a page with its CRC field zeroed, written in.
fn testOggCrc(page: []u8) void {
    @memset(page[22..26], 0);
    var c: u32 = 0;
    for (page) |x| {
        c ^= @as(u32, x) << 24;
        for (0..8) |_| c = if (c & 0x80000000 != 0) (c << 1) ^ 0x04c11db7 else c << 1;
    }
    std.mem.writeInt(u32, page[22..26], c, .little);
}

test "#1095: FLAC in Ogg: a mapping of another version isn't FLAC" {
    const gpa = testing.allocator;
    const oga = @embedFile("testdata/flac/st_auto.oga");
    const copy = try gpa.dupe(u8, oga);
    defer gpa.free(copy);
    const at = std.mem.indexOf(u8, copy, "\x7fFLAC").?;
    copy[at + 5] = 2;
    // The first page is 79 bytes (RFC 9639 §10.1) and holds the first packet alone.
    testOggCrc(copy[0..79]);
    try testing.expectError(error.Unsupported, decodeContainer(gpa, copy, .{}));
    testOggCrc(copy[0..79]); // the CRC put right is what made it reach the mapping
    copy[at + 5] = 1;
    testOggCrc(copy[0..79]);
    var pcm = try decodeContainer(gpa, copy, .{});
    pcm.deinit(gpa);
}

test "#1095: a frame whose CRC-16 fails passed over, the frame after it decoded" {
    const gpa = testing.allocator;
    const bytes = @embedFile("testdata/flac/st_left_side.flac");
    const raw = @embedFile("testdata/flac/st_left_side.raw");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const start = 4 + (try readMetadata(arena.allocator(), bytes[4..])).len;
    const d = try gpa.create(Decoder);
    defer gpa.destroy(d);
    d.* = .{ .info = (try readMetadata(arena.allocator(), bytes[4..])).info };
    var out: Output = .init(d.info, .{});
    defer out.deinit(gpa);
    const one = try d.frame(gpa, bytes[start..], &out);
    const first = out.samples.items.len;
    const copy = try gpa.dupe(u8, bytes);
    defer gpa.free(copy);
    copy[start + one - 1] ^= 1; // the first frame's CRC-16
    var pcm = try decode(gpa, copy, .{});
    defer pcm.deinit(gpa);
    try testing.expectEqual(raw.len / 2 - first, pcm.samples.len);
    for (pcm.samples, 0..) |v, i| {
        const j = i + first;
        try testing.expectEqual(@as(f32, @floatFromInt(std.mem.readInt(i16, raw[j * 2 ..][0..2], .little))) / 32768, v);
    }
}

test "#1095: frames that fail cost no more than four worst frames past the good ones" {
    // An order-32 predictor over 4096 samples whose CRC-16 fails, again and again: each costs 33 a sample.
    var w: TestBits = .{};
    testHeader(&w, 7, &.{ 0x0f, 0xff }, &.{0}); // block 4096
    w.put(0, 1);
    w.put(63, 6); // LPC, order 32
    w.put(0, 1);
    for (0..32) |_| w.put(0, 16); // warm-up samples
    w.put(0, 4); // precision 1
    w.put(0, 5); // shift 0
    w.put(0, 32); // coefficients
    w.put(0, 2);
    w.put(0, 4);
    w.put(15, 4);
    w.put(0, 5); // residuals of no bits
    const one = w.end();
    const gpa = testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try bytes.appendSlice(gpa, "fLaC\x80\x00\x00\x22\x10\x00\x10\x00\x00\x00\x00\x00\x00\x00\x0a\xc4\x40\xf0\x00\x00\x00\x00");
    try bytes.appendNTimes(gpa, 0, 16); // the MD5
    for (0..4000) |_| {
        try bytes.appendSlice(gpa, one[0 .. one.len - 1]);
        try bytes.append(gpa, one[one.len - 1] ^ 1);
    }
    const d = try gpa.create(Decoder);
    defer gpa.destroy(d);
    try testing.expectError(error.Malformed, decode(gpa, bytes.items, .{}));
    // What `decode` tried, counted: stopped once past the allowance, not after all 4000.
    d.* = .{ .info = test_info };
    var out: Output = .init(test_info, .{});
    defer out.deinit(gpa);
    var tried: usize = 0;
    var at: usize = 42;
    while (at < bytes.items.len and d.withinBudget()) : (at += one.len) {
        _ = d.frame(gpa, bytes.items[at..], &out) catch {};
        tried += 1;
    }
    try testing.expect(tried < 4000);
    try testing.expect(tried > 100);
}
