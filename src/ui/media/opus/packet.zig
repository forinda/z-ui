// SPDX-License-Identifier: MIT

//! An Opus packet's framing (RFC 6716 §3): the TOC byte's configuration, stereo flag and frame count code, and
//! the frames it holds, each a slice of the packet. Every rule of §3.4 (R1 to R7) is checked: a packet that
//! breaks one is `Malformed`, as the RFC asks, never read past its end.
//!
//! Specification: RFC 6716, https://www.rfc-editor.org/rfc/rfc6716 §3.

const std = @import("std");

pub const Error = error{Malformed};

/// §3.1's operating modes.
pub const Mode = enum { silk, hybrid, celt };

/// §2's audio bandwidths, by the highest frequency kept: narrowband 4 kHz, medium 6, wide 8, super-wide 12,
/// full 20.
pub const Bandwidth = enum(u3) {
    narrow,
    medium,
    wide,
    super_wide,
    full,

    /// The rate SILK decodes this bandwidth at, at most wideband's 16 kHz.
    pub fn silkRate(b: Bandwidth) u32 {
        return switch (b) {
            .narrow => 8000,
            .medium => 12000,
            else => 16000,
        };
    }
};

/// The most frames a packet holds: 120 ms of 2.5 ms frames (R5).
pub const max_frames = 48;
/// The longest frame (R2).
pub const max_frame_bytes = 1275;

/// A TOC byte read (§3.1, table 2).
pub const Toc = struct {
    config: u5,
    stereo: bool,
    code: u2,

    pub fn of(byte: u8) Toc {
        return .{ .config = @intCast(byte >> 3), .stereo = byte & 4 != 0, .code = @intCast(byte & 3) };
    }

    pub fn mode(t: Toc) Mode {
        return if (t.config < 12) .silk else if (t.config < 16) .hybrid else .celt;
    }

    pub fn bandwidth(t: Toc) Bandwidth {
        return switch (t.config) {
            0...3 => .narrow,
            4...7 => .medium,
            8...11 => .wide,
            12, 13 => .super_wide,
            14, 15 => .full,
            16...19 => .narrow,
            20...23 => .wide,
            24...27 => .super_wide,
            else => .full,
        };
    }

    /// A frame's length in samples at 48 kHz: 120 (2.5 ms) to 2880 (60 ms).
    pub fn frameSamples(t: Toc) u32 {
        const silk = [4]u32{ 480, 960, 1920, 2880 };
        const celt = [4]u32{ 120, 240, 480, 960 };
        const i: u2 = @intCast(t.config & 3);
        return switch (t.mode()) {
            .silk => silk[i],
            .hybrid => silk[i & 1],
            .celt => celt[i],
        };
    }
};

/// A packet's frames, each a slice of it; a frame of length 0 is one lost or left out (DTX).
pub const Packet = struct {
    toc: Toc,
    count: usize,
    frames: [max_frames][]const u8,

    pub fn slice(p: *const Packet) []const []const u8 {
        return p.frames[0..p.count];
    }

    /// The packet's length in samples at 48 kHz.
    pub fn samples(p: *const Packet) u32 {
        return @intCast(p.count * p.toc.frameSamples());
    }
};

/// §3.2.1: a frame length of one or two bytes from `data[at..]`; `at` moved past it.
fn frameLength(data: []const u8, at: *usize) Error!usize {
    if (at.* >= data.len) return error.Malformed;
    const first = data[at.*];
    at.* += 1;
    if (first < 252) return first;
    if (at.* >= data.len) return error.Malformed;
    const second = data[at.*];
    at.* += 1;
    return @as(usize, second) * 4 + first;
}

/// The frames of `data` (§3.2), every rule of §3.4 checked.
pub fn parse(data: []const u8) Error!Packet {
    return (try parseFramed(data, false)).packet;
}

/// A packet and the bytes it took of `data`: all of them, or with `self_delimited` (RFC 6716 Appendix B,
/// every stream but the last of a multistream packet) the last frame's length read too, and the rest left.
pub fn parseFramed(data: []const u8, self_delimited: bool) Error!struct { packet: Packet, len: usize } {
    if (data.len < 1) return error.Malformed; // R1
    var p: Packet = .{ .toc = .of(data[0]), .count = 0, .frames = undefined };
    var at: usize = 1;
    var used: usize = data.len;
    switch (p.toc.code) {
        0 => {
            p.count = 1;
            if (self_delimited) {
                const n = try frameLength(data, &at);
                if (n > data.len - at) return error.Malformed;
                p.frames[0] = data[at..][0..n];
                used = at + n;
            } else p.frames[0] = data[1..];
        },
        1 => {
            p.count = 2;
            if (self_delimited) {
                const n = try frameLength(data, &at);
                if (n > (data.len - at) / 2) return error.Malformed;
                p.frames[0] = data[at..][0..n];
                p.frames[1] = data[at + n ..][0..n];
                used = at + 2 * n;
            } else {
                const rest = data.len - 1;
                if (rest % 2 != 0) return error.Malformed; // R3
                p.frames[0] = data[1..][0 .. rest / 2];
                p.frames[1] = data[1 + rest / 2 ..];
            }
        },
        2 => {
            const n1 = try frameLength(data, &at); // R4
            p.count = 2;
            if (self_delimited) {
                const n2 = try frameLength(data, &at);
                if (n1 > data.len - at or n2 > data.len - at - n1) return error.Malformed;
                p.frames[0] = data[at..][0..n1];
                p.frames[1] = data[at + n1 ..][0..n2];
                used = at + n1 + n2;
            } else {
                if (n1 > data.len - at) return error.Malformed;
                p.frames[0] = data[at..][0..n1];
                p.frames[1] = data[at + n1 ..];
            }
        },
        3 => {
            if (data.len < 2) return error.Malformed; // R6, R7
            const fc = data[1];
            at = 2;
            const m: usize = fc & 0x3f;
            if (m == 0 or m * p.toc.frameSamples() > 5760) return error.Malformed; // R5
            const vbr = fc & 0x80 != 0;
            var end = data.len;
            var pad: usize = 0;
            if (fc & 0x40 != 0) {
                // Opus padding: 255 means 254 more and another length byte.
                while (true) {
                    if (at >= data.len) return error.Malformed;
                    const b = data[at];
                    at += 1;
                    pad += if (b == 255) 254 else b;
                    if (pad > data.len) return error.Malformed; // never past the bytes: no overflow on 32 bits
                    if (b != 255) break;
                }
                if (pad > end - at) return error.Malformed; // R6, R7: P at most N - 2
                end -= pad;
            }
            p.count = m;
            var lens: [max_frames]usize = undefined;
            var sum: usize = 0;
            if (vbr) for (lens[0 .. m - 1]) |*l| {
                if (at >= end) return error.Malformed;
                l.* = try frameLength(data[0..end], &at);
                sum += l.*;
            };
            if (self_delimited) {
                const last = try frameLength(data[0..end], &at);
                if (vbr) {
                    if (sum > end - at or last > end - at - sum) return error.Malformed;
                    lens[m - 1] = last;
                } else {
                    if (last * m > end - at) return error.Malformed;
                    @memset(lens[0..m], last);
                }
                var off = at;
                for (lens[0..m], 0..) |l, i| {
                    p.frames[i] = data[off..][0..l];
                    off += l;
                }
                used = off + pad;
            } else if (vbr) {
                if (sum > end - at) return error.Malformed; // R7
                var off = at;
                for (lens[0 .. m - 1], 0..) |l, i| {
                    p.frames[i] = data[off..][0..l];
                    off += l;
                }
                p.frames[m - 1] = data[off..end];
            } else {
                const r = end - at;
                if (r % m != 0) return error.Malformed; // R6
                const each = r / m;
                for (0..m) |i| p.frames[i] = data[at + i * each ..][0..each];
            }
        },
    }
    for (p.slice()) |f| if (f.len > max_frame_bytes) return error.Malformed; // R2
    return .{ .packet = p, .len = used };
}

const testing = std.testing;

test "#990: the TOC byte: modes, bandwidths and frame sizes as table 2 lists them" {
    try testing.expectEqual(Mode.silk, Toc.of(1 << 3).mode());
    try testing.expectEqual(@as(u32, 960), Toc.of(1 << 3).frameSamples());
    try testing.expectEqual(@as(u32, 2880), Toc.of(11 << 3).frameSamples());
    try testing.expectEqual(Bandwidth.wide, Toc.of(11 << 3).bandwidth());
    try testing.expectEqual(Mode.hybrid, Toc.of(15 << 3).mode());
    try testing.expectEqual(Bandwidth.full, Toc.of(15 << 3).bandwidth());
    try testing.expectEqual(@as(u32, 960), Toc.of(15 << 3).frameSamples());
    try testing.expectEqual(@as(u32, 120), Toc.of(28 << 3).frameSamples());
    try testing.expectEqual(Bandwidth.narrow, Toc.of(16 << 3).bandwidth());
    try testing.expect(Toc.of(31 << 3 | 4).stereo);
}

test "#990: codes 0 to 3 split as §3.2 says; every rule of §3.4 refused" {
    // Code 0: the rest one frame.
    var p = try parse(&.{ 1 << 3, 7, 8, 9 });
    try testing.expectEqual(@as(usize, 1), p.count);
    try testing.expectEqualSlices(u8, &.{ 7, 8, 9 }, p.frames[0]);
    // Code 1: two halves; an odd payload is R3.
    p = try parse(&.{ 29 << 3 | 1, 1, 2, 3, 4 });
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, p.frames[0]);
    try testing.expectEqualSlices(u8, &.{ 3, 4 }, p.frames[1]);
    try testing.expectError(error.Malformed, parse(&.{ 29 << 3 | 1, 1, 2, 3 }));
    // Code 2: N1, then two frames; a length past the packet is R4; 252..255 need a second byte.
    p = try parse(&.{ 15 << 3 | 2, 2, 1, 2, 3 });
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, p.frames[0]);
    try testing.expectEqualSlices(u8, &.{3}, p.frames[1]);
    try testing.expectError(error.Malformed, parse(&.{15 << 3 | 2}));
    try testing.expectError(error.Malformed, parse(&.{ 15 << 3 | 2, 252 }));
    try testing.expectError(error.Malformed, parse(&.{ 15 << 3 | 2, 5, 1 }));
    p = try parse(&.{ 15 << 3 | 2, 0 });
    try testing.expectEqual(@as(usize, 0), p.frames[0].len + p.frames[1].len);
    // Code 3 CBR with padding: M = 2, 2 bytes of padding, R = 4.
    p = try parse(&.{ 31 << 3 | 3, 0x40 | 2, 2, 1, 2, 3, 4, 0, 0 });
    try testing.expectEqual(@as(usize, 2), p.count);
    try testing.expectEqualSlices(u8, &.{ 3, 4 }, p.frames[1]);
    // R not a multiple of M, M of 0, past 120 ms, padding past the packet: refused.
    try testing.expectError(error.Malformed, parse(&.{ 31 << 3 | 3, 2, 1, 2, 3 }));
    try testing.expectError(error.Malformed, parse(&.{ 31 << 3 | 3, 0 }));
    try testing.expectError(error.Malformed, parse(&.{ 31 << 3 | 3, 7 })); // 7 × 20 ms
    try testing.expectError(error.Malformed, parse(&.{ 31 << 3 | 3, 0x40 | 1, 9 }));
    try testing.expectError(error.Malformed, parse(&.{ 31 << 3 | 3, 0x40 | 1, 255 }));
    // Code 3 VBR: M = 3, lengths 1 and 2, the last what remains.
    p = try parse(&.{ 28 << 3 | 3, 0x80 | 3, 1, 2, 9, 8, 7, 6 });
    try testing.expectEqualSlices(u8, &.{9}, p.frames[0]);
    try testing.expectEqualSlices(u8, &.{ 8, 7 }, p.frames[1]);
    try testing.expectEqualSlices(u8, &.{6}, p.frames[2]);
    try testing.expectError(error.Malformed, parse(&.{ 28 << 3 | 3, 0x80 | 3, 5, 2, 9 }));
    // 48 frames of 2.5 ms is 120 ms, allowed; 49 isn't representable past it.
    p = try parse(&.{ 28 << 3 | 3, 48 });
    try testing.expectEqual(@as(usize, 48), p.count);
    // An empty packet is R1.
    try testing.expectError(error.Malformed, parse(&.{}));
    // Code 2: a first length one past what's left is R4.
    try testing.expectError(error.Malformed, parse(&.{ 15 << 3 | 2, 3, 1, 2 }));
}

test "#990: a padding byte of 255 adds 254 and reads another; a frame length of 252 takes two bytes" {
    // Padding 255 then 1: 255 bytes, at the end; one CBR frame of 2 bytes before it.
    var pkt: [3 + 2 + 2 + 255]u8 = @splat(0);
    pkt[0] = 31 << 3 | 3;
    pkt[1] = 0x40 | 1;
    pkt[2] = 255;
    pkt[3] = 1;
    pkt[4] = 0xaa;
    pkt[5] = 0xbb;
    const p = try parse(pkt[0 .. 4 + 2 + 255]);
    try testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb }, p.frames[0]);
    // Code 2 with N1 = 252 = 252 + 4 × 0: two length bytes.
    var two: [3 + 252 + 1]u8 = @splat(7);
    two[0] = 15 << 3 | 2;
    two[1] = 252;
    two[2] = 0;
    const q = try parse(&two);
    try testing.expectEqual(@as(usize, 252), q.frames[0].len);
    try testing.expectEqual(@as(usize, 1), q.frames[1].len);
}

test "#990: frames over 1275 bytes refused (R2); every prefix and byte flips of packets never panic" {
    var big: [1 + 1276]u8 = @splat(0);
    big[0] = 1 << 3;
    try testing.expectError(error.Malformed, parse(&big));
    const seeds = [_][]const u8{
        &.{ 31 << 3 | 3, 0x40 | 2, 2, 1, 2, 3, 4, 0, 0 },
        &.{ 28 << 3 | 3, 0x80 | 3, 1, 2, 9, 8, 7, 6 },
        &.{ 15 << 3 | 2, 252, 1, 2, 3 },
    };
    for (seeds) |s| {
        for (0..s.len + 1) |n| _ = parse(s[0..n]) catch {};
        var buf: [16]u8 = undefined;
        for (0..s.len) |i| for (0..8) |b| {
            @memcpy(buf[0..s.len], s);
            buf[i] ^= @as(u8, 1) << @intCast(b);
            const q = parse(buf[0..s.len]) catch continue;
            var total: usize = 0;
            for (q.slice()) |f| total += f.len;
            try testing.expect(total <= s.len);
        };
    }
}

test "#990: self-delimited packets (Appendix B): the last frame's length read, the rest of the bytes left" {
    // Code 0: a frame of 3, then two more bytes another stream's.
    const c0 = [_]u8{ 0x00, 3, 'a', 'b', 'c', 'x', 'y' };
    const r0 = try parseFramed(&c0, true);
    try testing.expectEqual(@as(usize, 5), r0.len);
    try testing.expectEqualStrings("abc", r0.packet.frames[0]);
    // Code 1: two frames of 2 by one length.
    const c1 = [_]u8{ 0x01, 2, 'a', 'b', 'c', 'd', 'x' };
    const r1 = try parseFramed(&c1, true);
    try testing.expectEqual(@as(usize, 6), r1.len);
    try testing.expectEqualStrings("cd", r1.packet.frames[1]);
    // Code 2: 1 then 2.
    const c2 = [_]u8{ 0x02, 1, 2, 'a', 'b', 'c', 'x' };
    const r2 = try parseFramed(&c2, true);
    try testing.expectEqual(@as(usize, 6), r2.len);
    try testing.expectEqualStrings("bc", r2.packet.frames[1]);
    // Code 3, CBR, 3 frames of 1 with a byte of padding after them.
    const c3 = [_]u8{ 0x03, 0x43, 1, 1, 'a', 'b', 'c', 0, 'x' };
    const r3 = try parseFramed(&c3, true);
    try testing.expectEqual(@as(usize, 8), r3.len);
    try testing.expectEqualStrings("c", r3.packet.frames[2]);
    // Code 3, VBR: 1, 2, then 1 by the extra length.
    const c4 = [_]u8{ 0x03, 0x83, 1, 2, 1, 'a', 'b', 'c', 'd', 'x' };
    const r4 = try parseFramed(&c4, true);
    try testing.expectEqual(@as(usize, 9), r4.len);
    try testing.expectEqualStrings("d", r4.packet.frames[2]);
    // Lengths past the bytes refused; every prefix of each fails or holds.
    try testing.expectError(error.Malformed, parseFramed(&[_]u8{ 0x00, 9, 'a' }, true));
    for ([_][]const u8{ &c0, &c1, &c2, &c3, &c4 }) |c| for (0..c.len) |n| {
        if (parseFramed(c[0..n], true)) |r| try testing.expect(r.len <= n) else |_| {}
    };
}
