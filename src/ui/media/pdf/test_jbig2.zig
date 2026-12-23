// SPDX-License-Identifier: MIT

//! Test-only: writes JBIG2 embedded streams (T.88's segments, as PDF
//! holds them): generic regions arithmetic coded (the MQ encoder is
//! `media/test_mq.zig`) with any template, adaptive pixels and typical
//! prediction, or MMR coded (`test_ccitt.zig`), and the page and end
//! segments around them, so the decoder's tests can build any case.
//!
//! Spec: ITU-T T.88 (06/2015) 6.2, 7, Annex E.

const std = @import("std");
const jbig2 = @import("jbig2.zig");
const test_ccitt = @import("test_ccitt.zig");
const MqEncoder = @import("../test_mq.zig").MqEncoder;

/// A generic region and how it's coded.
pub const Region = struct {
    /// Rows drawn as text, '#' black.
    rows: []const []const u8,
    x: u32 = 0,
    y: u32 = 0,
    /// 0 OR, 1 AND, 2 XOR, 3 XNOR, 4 REPLACE.
    op: u8 = 0,
    mmr: bool = false,
    template: u2 = 0,
    tpgdon: bool = false,
    /// Adaptive pixels A1 to A4 (template 0), A1 (the others).
    at: [4][2]i8 = .{ .{ 3, -1 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } },
    /// The segment's length written as unknown (0xFFFFFFFF), its data
    /// ending with the marker and its row count.
    unknown_length: bool = false,
};

/// Arithmetic-codes `reg`'s pixels. Caller frees the bytes.
pub fn generic(gpa: std.mem.Allocator, reg: Region) ![]u8 {
    const w: u32 = @intCast(reg.rows[0].len);
    const h: u32 = @intCast(reg.rows.len);
    const stride = (@as(usize, w) + 7) / 8;
    const data = try gpa.alloc(u8, stride * h);
    defer gpa.free(data);
    @memset(data, 0);
    var b: jbig2.Bitmap = .{ .w = w, .h = h, .stride = stride, .data = data };
    for (reg.rows, 0..) |row, y| for (row, 0..) |c, x| if (c == '#') b.set(x, y, 1);
    var e: MqEncoder = try .init(gpa);
    errdefer e.out.deinit(gpa);
    const cx = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(cx);
    @memset(cx, 0);
    const sltp = [4]u16{ 0x9b25, 0x0795, 0x00e5, 0x0195 };
    var ltp: u1 = 0;
    for (0..h) |y| {
        if (reg.tpgdon) {
            const same: u1 = @intFromBool(if (y == 0) std.mem.allEqual(u8, data[0..stride], 0) else std.mem.eql(u8, data[y * stride ..][0..stride], data[(y - 1) * stride ..][0..stride]));
            try e.bit(&cx[sltp[reg.template]], same ^ ltp);
            ltp = same;
            if (same == 1) continue;
        }
        for (0..w) |x| try e.bit(&cx[context(&b, @intCast(x), @intCast(y), reg.template, reg.at)], b.get(@intCast(x), @intCast(y)));
    }
    return e.finish();
}

/// The context of (x, y), bit by bit as T.88's Figures 3 to 6 number
/// them: written apart from the decoder's table so the two check each
/// other.
fn context(b: *const jbig2.Bitmap, x: i64, y: i64, template: u2, at: [4][2]i8) u16 {
    const Pixels = struct {
        b: *const jbig2.Bitmap,
        x: i64,
        y: i64,
        fn px(p: @This(), dx: i64, dy: i64, bit: u4) u16 {
            return @as(u16, p.b.get(p.x + dx, p.y + dy)) << bit;
        }
    };
    const p: Pixels = .{ .b = b, .x = x, .y = y };
    return switch (template) {
        0 => p.px(-1, 0, 0) | p.px(-2, 0, 1) | p.px(-3, 0, 2) | p.px(-4, 0, 3) | p.px(at[0][0], at[0][1], 4) |
            p.px(2, -1, 5) | p.px(1, -1, 6) | p.px(0, -1, 7) | p.px(-1, -1, 8) | p.px(-2, -1, 9) |
            p.px(at[1][0], at[1][1], 10) | p.px(at[2][0], at[2][1], 11) |
            p.px(1, -2, 12) | p.px(0, -2, 13) | p.px(-1, -2, 14) | p.px(at[3][0], at[3][1], 15),
        1 => p.px(-1, 0, 0) | p.px(-2, 0, 1) | p.px(-3, 0, 2) | p.px(at[0][0], at[0][1], 3) |
            p.px(2, -1, 4) | p.px(1, -1, 5) | p.px(0, -1, 6) | p.px(-1, -1, 7) | p.px(-2, -1, 8) |
            p.px(2, -2, 9) | p.px(1, -2, 10) | p.px(0, -2, 11) | p.px(-1, -2, 12),
        2 => p.px(-1, 0, 0) | p.px(-2, 0, 1) | p.px(at[0][0], at[0][1], 2) |
            p.px(1, -1, 3) | p.px(0, -1, 4) | p.px(-1, -1, 5) | p.px(-2, -1, 6) |
            p.px(1, -2, 7) | p.px(0, -2, 8) | p.px(-1, -2, 9),
        3 => p.px(-1, 0, 0) | p.px(-2, 0, 1) | p.px(-3, 0, 2) | p.px(-4, 0, 3) | p.px(at[0][0], at[0][1], 4) |
            p.px(1, -1, 5) | p.px(0, -1, 6) | p.px(-1, -1, 7) | p.px(-2, -1, 8) | p.px(-3, -1, 9),
    };
}

/// Writes segments into a stream.
pub const Stream = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    number: u32 = 0,

    /// A segment of `kind` with `data`; `length` as written (null: the
    /// data's).
    pub fn segment(s: *Stream, kind: u8, data: []const u8, length: ?u32) !void {
        var hdr: [11]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], s.number, .big);
        hdr[4] = kind;
        hdr[5] = 0; // refers to nothing
        hdr[6] = 1; // page 1
        std.mem.writeInt(u32, hdr[7..11], length orelse @intCast(data.len), .big);
        s.number += 1;
        try s.out.appendSlice(s.gpa, &hdr);
        try s.out.appendSlice(s.gpa, data);
    }

    /// A page information segment; `height` 0xFFFFFFFF for a striped
    /// page; `default_pixel` the page's colour before its regions.
    /// Regions' own operators override the page's (its flags' bit 6).
    pub fn page(s: *Stream, width: u32, height: u32, default_pixel: u1) !void {
        return s.pageWith(width, height, @as(u8, default_pixel) << 2 | 0x40);
    }

    /// A page information segment with its flags as given (7.4.8.5).
    pub fn pageWith(s: *Stream, width: u32, height: u32, flags: u8) !void {
        var d: [19]u8 = @splat(0);
        std.mem.writeInt(u32, d[0..4], width, .big);
        std.mem.writeInt(u32, d[4..8], height, .big);
        d[16] = flags;
        if (height == 0xffffffff) d[17] = 0x80; // striped
        try s.segment(48, &d, null);
    }

    /// An immediate generic region segment.
    pub fn region(s: *Stream, reg: Region) !void {
        const w: u32 = @intCast(reg.rows[0].len);
        const h: u32 = @intCast(reg.rows.len);
        var d: std.ArrayList(u8) = .empty;
        defer d.deinit(s.gpa);
        var info: [17]u8 = undefined;
        std.mem.writeInt(u32, info[0..4], w, .big);
        std.mem.writeInt(u32, info[4..8], h, .big);
        std.mem.writeInt(u32, info[8..12], reg.x, .big);
        std.mem.writeInt(u32, info[12..16], reg.y, .big);
        info[16] = reg.op;
        try d.appendSlice(s.gpa, &info);
        try d.append(s.gpa, @as(u8, @intFromBool(reg.mmr)) | @as(u8, reg.template) << 1 | @as(u8, @intFromBool(reg.tpgdon)) << 3);
        if (!reg.mmr) for (0..if (reg.template == 0) 4 else 1) |i| {
            try d.appendSlice(s.gpa, &.{ @bitCast(reg.at[i][0]), @bitCast(reg.at[i][1]) });
        };
        const coded = if (reg.mmr) try test_ccitt.encode(s.gpa, reg.rows, .{ .k = -1 }) else try generic(s.gpa, reg);
        defer s.gpa.free(coded);
        try d.appendSlice(s.gpa, coded);
        if (reg.unknown_length) {
            // Arithmetic data already ends with FF AC; MMR's EOFB is
            // followed by 00 00.
            if (reg.mmr) try d.appendSlice(s.gpa, "\x00\x00");
            var rows: [4]u8 = undefined;
            std.mem.writeInt(u32, &rows, h, .big);
            try d.appendSlice(s.gpa, &rows);
        }
        try s.segment(38, d.items, if (reg.unknown_length) 0xffffffff else null);
    }

    /// End of stripe at `row`.
    pub fn endOfStripe(s: *Stream, row: u32) !void {
        var d: [4]u8 = undefined;
        std.mem.writeInt(u32, &d, row, .big);
        try s.segment(50, &d, null);
    }

    pub fn deinit(s: *Stream) void {
        s.out.deinit(s.gpa);
    }
};
