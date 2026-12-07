// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Test-only: writes GIF files from palette indices, frame by frame,
//! LZW-compressed as real encoders do, so the decoder's tests can build
//! any case: palettes, transparency, disposal, interlacing, a dictionary
//! that fills up.
//!
//! Spec: GIF89a, https://www.w3.org/Graphics/GIF/spec-gif89a.txt

const std = @import("std");

/// One image of the file.
pub const Frame = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16,
    h: u16,
    /// Palette indices, row by row (in display order; written interlaced
    /// when `interlaced`).
    indices: []const u8,
    /// A local color table (RGB triples), or the global one.
    palette: ?[]const [3]u8 = null,
    interlaced: bool = false,
    /// A Graphic Control Extension before the image: delay in hundredths
    /// of a second, disposal method (0–3), transparent index.
    control: ?struct { delay: u16 = 0, disposal: u3 = 0, transparent: ?u8 = null } = null,
    /// The LZW minimum code size; null picks one from the palette size.
    min_size: ?u8 = null,
    /// When the dictionary fills: keep coding with it as it is (as many
    /// encoders do) instead of sending a clear code.
    deferred_clear: bool = false,
};

/// What to write.
pub const Options = struct {
    width: u16,
    height: u16,
    palette: ?[]const [3]u8 = null,
    /// The NETSCAPE2.0 loop count, if any.
    loops: ?u16 = null,
    frames: []const Frame,
    /// Leave off the trailer.
    no_trailer: bool = false,
};

/// Writes the file; the caller frees it.
pub fn encode(gpa: std.mem.Allocator, o: Options) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "GIF89a");
    try le16(gpa, &out, o.width);
    try le16(gpa, &out, o.height);
    try out.appendSlice(gpa, &.{ if (o.palette) |p| 0x80 | tableBits(p.len) else 0, 0, 0 });
    if (o.palette) |p| try table(gpa, &out, p);
    if (o.loops) |n| {
        try out.appendSlice(gpa, "\x21\xff\x0bNETSCAPE2.0\x03\x01");
        try le16(gpa, &out, n);
        try out.append(gpa, 0);
    }
    for (o.frames) |f| {
        if (f.control) |c| {
            try out.appendSlice(gpa, &.{ 0x21, 0xf9, 4, @as(u8, c.disposal) << 2 | @intFromBool(c.transparent != null) });
            try le16(gpa, &out, c.delay);
            try out.appendSlice(gpa, &.{ c.transparent orelse 0, 0 });
        }
        try out.append(gpa, 0x2c);
        for ([_]u16{ f.x, f.y, f.w, f.h }) |v| try le16(gpa, &out, v);
        var flags: u8 = if (f.interlaced) 0x40 else 0;
        if (f.palette) |p| flags |= 0x80 | tableBits(p.len);
        try out.append(gpa, flags);
        if (f.palette) |p| try table(gpa, &out, p);
        const colors = if (f.palette) |p| p.len else if (o.palette) |p| p.len else 0;
        const min = f.min_size orelse @max(2, tableBits(colors) + 1);
        try out.append(gpa, min);
        // In file order: interlaced rows by pass.
        const rows = try gpa.alloc(u8, f.indices.len);
        defer gpa.free(rows);
        if (f.interlaced) {
            var n: usize = 0;
            for ([_][2]usize{ .{ 0, 8 }, .{ 4, 8 }, .{ 2, 4 }, .{ 1, 2 } }) |pass| {
                var y = pass[0];
                while (y < f.h) : (y += pass[1]) {
                    @memcpy(rows[n * f.w ..][0..f.w], f.indices[y * f.w ..][0..f.w]);
                    n += 1;
                }
            }
        } else @memcpy(rows, f.indices);
        const data = try lzw(gpa, rows, min, f.deferred_clear);
        defer gpa.free(data);
        var p: usize = 0;
        while (p < data.len) {
            const n = @min(255, data.len - p);
            try out.append(gpa, @intCast(n));
            try out.appendSlice(gpa, data[p..][0..n]);
            p += n;
        }
        try out.append(gpa, 0);
    }
    if (!o.no_trailer) try out.append(gpa, 0x3b);
    return out.toOwnedSlice(gpa);
}

fn le16(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u16) !void {
    try out.appendSlice(gpa, &.{ @truncate(v), @intCast(v >> 8) });
}

/// The table size field for `n` colors: 2^(field+1) entries.
fn tableBits(n: usize) u8 {
    var b: u8 = 0;
    while ((@as(usize, 2) << @intCast(b)) < n) b += 1;
    return b;
}

fn table(gpa: std.mem.Allocator, out: *std.ArrayList(u8), p: []const [3]u8) !void {
    const n = @as(usize, 2) << @intCast(tableBits(p.len));
    for (0..n) |i| try out.appendSlice(gpa, if (i < p.len) &p[i] else &.{ 0, 0, 0 });
}

/// LZW as GIF codes it: codes least significant bit first, growing a bit
/// whenever the next code needs it, up to 12.
pub fn lzw(gpa: std.mem.Allocator, in: []const u8, min: u8, deferred_clear: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var dict: std.AutoHashMapUnmanaged(u32, u16) = .empty;
    defer dict.deinit(gpa);
    const clear: u16 = @as(u16, 1) << @intCast(min);
    var next: u16 = clear + 2;
    var width: u4 = @intCast(min + 1);
    var acc: u32 = 0;
    var n: u5 = 0;
    const W = struct {
        fn put(g: std.mem.Allocator, o: *std.ArrayList(u8), a: *u32, nb: *u5, code: u16, wd: u4) !void {
            a.* |= @as(u32, code) << nb.*;
            nb.* += wd;
            while (nb.* >= 8) {
                try o.append(g, @truncate(a.*));
                a.* >>= 8;
                nb.* -= 8;
            }
        }
    };
    try W.put(gpa, &out, &acc, &n, clear, width);
    if (in.len > 0) {
        var cur: u16 = in[0];
        for (in[1..]) |c| {
            const k = @as(u32, cur) << 8 | c;
            if (dict.get(k)) |code| {
                cur = code;
                continue;
            }
            try W.put(gpa, &out, &acc, &n, cur, width);
            if (next < 4096) {
                try dict.put(gpa, k, next);
                next += 1;
                // The decoder adds its entry one code later, so it widens
                // once `next` passes what `width` bits hold.
                if (next > (@as(u16, 1) << width) and width < 12) width += 1;
            } else if (!deferred_clear) {
                try W.put(gpa, &out, &acc, &n, clear, width);
                dict.clearRetainingCapacity();
                next = clear + 2;
                width = @intCast(min + 1);
            }
            cur = c;
        }
        try W.put(gpa, &out, &acc, &n, cur, width);
    }
    try W.put(gpa, &out, &acc, &n, clear + 1, width);
    if (n > 0) try out.append(gpa, @truncate(acc));
    return out.toOwnedSlice(gpa);
}
