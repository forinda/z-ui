// SPDX-License-Identifier: MIT

//! Test-only: the MQ arithmetic encoder (T.88 Annex E.2, T.800 Annex
//! C.2), so JBIG2's and JPEG 2000's decoder tests can write any coded
//! data. `finish` is FLUSH (C.2.9), which ends a terminated segment.
//!
//! Spec: ITU-T T.88 (06/2015) Annex E.2; ITU-T T.800 (11/2015) Annex C.2.

const std = @import("std");
const mq = @import("mq.zig");

/// The MQ encoder (E.2), software conventions.
pub const MqEncoder = struct {
    gpa: std.mem.Allocator,
    /// The bytes out, the one at BP last; the first is the byte before
    /// the data, dropped by `finish`.
    out: std.ArrayList(u8) = .empty,
    a: u32 = 0x8000,
    c: u32 = 0,
    ct: u32 = 12,

    pub fn init(gpa: std.mem.Allocator) !MqEncoder {
        var e: MqEncoder = .{ .gpa = gpa };
        try e.out.append(gpa, 0);
        return e;
    }

    /// ENCODE: bit `d` in context `cx` (as `mq.Mq.bit`'s).
    pub fn bit(e: *MqEncoder, cx: *u8, d: u1) !void {
        var index = cx.* >> 1;
        var mps: u1 = @intCast(cx.* & 1);
        const s = mq.states[index];
        const qe: u32 = s[0];
        e.a -= qe;
        if (d == mps) {
            if (e.a & 0x8000 != 0) {
                e.c += qe;
                return;
            }
            if (e.a < qe) e.a = qe else e.c += qe;
            index = s[1];
        } else {
            if (e.a < qe) e.c += qe else e.a = qe;
            if (s[3] == 1) mps ^= 1;
            index = s[2];
        }
        cx.* = index << 1 | @as(u8, mps);
        while (true) {
            e.a <<= 1;
            e.c <<= 1;
            e.ct -= 1;
            if (e.ct == 0) try e.byteOut();
            if (e.a & 0x8000 != 0) break;
        }
    }

    fn byteOut(e: *MqEncoder) !void {
        const b = &e.out.items[e.out.items.len - 1];
        if (b.* == 0xff) return e.stuffed();
        if (e.c < 0x8000000) return e.plain();
        b.* += 1;
        if (b.* == 0xff) {
            e.c &= 0x7ffffff;
            return e.stuffed();
        }
        return e.plain();
    }

    fn stuffed(e: *MqEncoder) !void {
        try e.out.append(e.gpa, @truncate(e.c >> 20));
        e.c &= 0xfffff;
        e.ct = 7;
    }

    fn plain(e: *MqEncoder) !void {
        try e.out.append(e.gpa, @truncate(e.c >> 19)); // a carry already went into B
        e.c &= 0x7ffff;
        e.ct = 8;
    }

    /// FLUSH, ending with the FF AC marker. Caller frees the bytes.
    pub fn finish(e: *MqEncoder) ![]u8 {
        const tempc = e.c + e.a;
        e.c |= 0xffff;
        if (e.c >= tempc) e.c -= 0x8000;
        e.c <<= @intCast(e.ct);
        try e.byteOut();
        e.c <<= @intCast(e.ct);
        try e.byteOut();
        if (e.out.items[e.out.items.len - 1] != 0xff) try e.out.append(e.gpa, 0xff);
        try e.out.append(e.gpa, 0xac);
        const bytes = try e.gpa.dupe(u8, e.out.items[1..]);
        e.out.deinit(e.gpa);
        return bytes;
    }

    /// FLUSH as JPEG 2000 ends a codeword segment (T.800 C.2.9): no
    /// marker after it, and a last 0xFF left out. Caller frees.
    pub fn finishSegment(e: *MqEncoder) ![]u8 {
        const tempc = e.c + e.a;
        e.c |= 0xffff;
        if (e.c >= tempc) e.c -= 0x8000;
        e.c <<= @intCast(e.ct);
        try e.byteOut();
        e.c <<= @intCast(e.ct);
        try e.byteOut();
        var end = e.out.items.len;
        if (e.out.items[end - 1] == 0xff) end -= 1;
        const bytes = try e.gpa.dupe(u8, e.out.items[1..@max(end, 1)]);
        e.out.deinit(e.gpa);
        return bytes;
    }
};
