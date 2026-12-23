// SPDX-License-Identifier: MIT

//! The MQ arithmetic decoder: a binary adaptive coder, each decision in a
//! context whose probability state moves after every decision. JBIG2
//! (T.88 Annex E) and JPEG 2000 (T.800 Annex C) use the same coder, the
//! same 47 states (Qe and the next states) and the same byte stuffing: a
//! 0xFF byte is followed by one under 0x90, else it's a marker and the
//! coder reads 0xFF from there on.
//!
//! A context is one byte, its state index times 2 plus its MPS, so a
//! codec's initial states are plain numbers (JPEG 2000's UNIFORM context
//! starts at state 46: 92; its run-length context at state 3: 6).
//!
//! Spec: ITU-T T.88 (06/2015) Annex E.3; ITU-T T.800 (11/2015) Annex C.3.

const std = @import("std");

/// The MQ coder's probability states (T.88 Table E.1): Qe, the next
/// state after an MPS and an LPS, and whether an LPS swaps the MPS.
pub const states = [47]struct { u16, u8, u8, u1 }{
    .{ 0x5601, 1, 1, 1 },   .{ 0x3401, 2, 6, 0 },   .{ 0x1801, 3, 9, 0 },   .{ 0x0ac1, 4, 12, 0 },
    .{ 0x0521, 5, 29, 0 },  .{ 0x0221, 38, 33, 0 }, .{ 0x5601, 7, 6, 1 },   .{ 0x5401, 8, 14, 0 },
    .{ 0x4801, 9, 14, 0 },  .{ 0x3801, 10, 14, 0 }, .{ 0x3001, 11, 17, 0 }, .{ 0x2401, 12, 18, 0 },
    .{ 0x1c01, 13, 20, 0 }, .{ 0x1601, 29, 21, 0 }, .{ 0x5601, 15, 14, 1 }, .{ 0x5401, 16, 14, 0 },
    .{ 0x5101, 17, 15, 0 }, .{ 0x4801, 18, 16, 0 }, .{ 0x3801, 19, 17, 0 }, .{ 0x3401, 20, 18, 0 },
    .{ 0x3001, 21, 19, 0 }, .{ 0x2801, 22, 19, 0 }, .{ 0x2401, 23, 20, 0 }, .{ 0x2201, 24, 21, 0 },
    .{ 0x1c01, 25, 22, 0 }, .{ 0x1801, 26, 23, 0 }, .{ 0x1601, 27, 24, 0 }, .{ 0x1401, 28, 25, 0 },
    .{ 0x1201, 29, 26, 0 }, .{ 0x1101, 30, 27, 0 }, .{ 0x0ac1, 31, 28, 0 }, .{ 0x09c1, 32, 29, 0 },
    .{ 0x08a1, 33, 30, 0 }, .{ 0x0521, 34, 31, 0 }, .{ 0x0441, 35, 32, 0 }, .{ 0x02a1, 36, 33, 0 },
    .{ 0x0221, 37, 34, 0 }, .{ 0x0141, 38, 35, 0 }, .{ 0x0111, 39, 36, 0 }, .{ 0x0085, 40, 37, 0 },
    .{ 0x0049, 41, 38, 0 }, .{ 0x0025, 42, 39, 0 }, .{ 0x0015, 43, 40, 0 }, .{ 0x0009, 44, 41, 0 },
    .{ 0x0005, 45, 42, 0 }, .{ 0x0001, 45, 43, 0 }, .{ 0x5601, 46, 46, 0 },
};

/// The MQ arithmetic decoder (Annex E.3), with C split into its high
/// and low halves. Past the data it reads 0xFF, as at a marker.
pub const Mq = struct {
    data: []const u8,
    bp: usize = 0,
    chigh: u32,
    clow: u32 = 0,
    a: u32 = 0x8000,
    ct: u32 = 0,
    /// Bytes fed from past the data's end (or its end marker).
    past: u32 = 0,

    /// How many bytes past the end a stream's last decisions may need:
    /// past them, the data has run out.
    const max_past = 8;

    /// INITDEC.
    pub fn init(data: []const u8) Mq {
        var m: Mq = .{ .data = data, .chigh = byteAt(data, 0) };
        m.byteIn();
        m.chigh = (m.chigh << 7 & 0xffff) | (m.clow >> 9 & 0x7f);
        m.clow = m.clow << 7 & 0xffff;
        m.ct -= 7;
        return m;
    }

    /// Whether more bytes were fed from past the data's end than its
    /// last decisions need.
    pub fn ranOut(m: *const Mq) bool {
        return m.past > max_past;
    }

    fn byteAt(data: []const u8, i: usize) u32 {
        return if (i < data.len) data[i] else 0xff;
    }

    fn byteIn(m: *Mq) void {
        if (byteAt(m.data, m.bp) == 0xff) {
            if (byteAt(m.data, m.bp + 1) > 0x8f) {
                m.past +|= 1;
                m.clow += 0xff00;
                m.ct = 8;
            } else {
                m.bp += 1;
                m.clow += byteAt(m.data, m.bp) << 9;
                m.ct = 7;
            }
        } else {
            m.bp += 1;
            m.clow += byteAt(m.data, m.bp) << 8;
            m.ct = 8;
        }
        if (m.clow > 0xffff) {
            m.chigh += m.clow >> 16;
            m.clow &= 0xffff;
        }
    }

    /// DECODE: a bit in context `cx` (its state index times 2, plus its
    /// MPS), which it updates.
    pub fn bit(m: *Mq, cx: *u8) u1 {
        var index = cx.* >> 1;
        var mps: u1 = @intCast(cx.* & 1);
        const s = states[@min(index, states.len - 1)];
        const qe: u32 = s[0];
        var d: u1 = undefined;
        var a = m.a - qe;
        if (m.chigh < qe) {
            // The LPS interval, exchanged when it's the larger.
            if (a < qe) {
                d = mps;
                index = s[1];
            } else {
                d = mps ^ 1;
                if (s[3] == 1) mps = d;
                index = s[2];
            }
            a = qe;
        } else {
            m.chigh -= qe;
            if (a & 0x8000 != 0) {
                m.a = a;
                return mps;
            }
            if (a < qe) {
                d = mps ^ 1;
                if (s[3] == 1) mps = d;
                index = s[2];
            } else {
                d = mps;
                index = s[1];
            }
        }
        // RENORMD.
        while (true) {
            if (m.ct == 0) m.byteIn();
            a <<= 1;
            m.chigh = (m.chigh << 1 & 0xffff) | (m.clow >> 15 & 1);
            m.clow = m.clow << 1 & 0xffff;
            m.ct -= 1;
            if (a & 0x8000 != 0) break;
        }
        m.a = a;
        cx.* = index << 1 | @as(u8, mps);
        return d;
    }
};

const testing = std.testing;
const test_mq = @import("test_mq.zig");

test "the MQ coder's test sequence (T.88 H.2) encodes and decodes as the spec lists it" {
    const input = [_]u8{ 0x00, 0x02, 0x00, 0x51, 0x00, 0x00, 0x00, 0xc0, 0x03, 0x52, 0x87, 0x2a, 0xaa, 0xaa, 0xaa, 0xaa, 0x82, 0xc0, 0x20, 0x00, 0xfc, 0xd7, 0x9e, 0xf6, 0xbf, 0x7f, 0xed, 0x90, 0x4f, 0x46, 0xa3, 0xbf };
    const coded = [_]u8{ 0x84, 0xc7, 0x3b, 0xfc, 0xe1, 0xa1, 0x43, 0x04, 0x02, 0x20, 0x00, 0x00, 0x41, 0x0d, 0xbb, 0x86, 0xf4, 0x31, 0x7f, 0xff, 0x88, 0xff, 0x37, 0x47, 0x1a, 0xdb, 0x6a, 0xdf, 0xff, 0xac };
    var e: test_mq.MqEncoder = try .init(testing.allocator);
    var cx: u8 = 0;
    for (0..input.len * 8) |i| try e.bit(&cx, @intCast(input[i / 8] >> @intCast(7 - i % 8) & 1));
    const got = try e.finish();
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, &coded, got);
    var m: Mq = .init(&coded);
    var dx: u8 = 0;
    var out: [input.len]u8 = @splat(0);
    for (0..input.len * 8) |i| out[i / 8] |= @as(u8, m.bit(&dx)) << @intCast(7 - i % 8);
    try testing.expectEqualSlices(u8, &input, &out);
}
