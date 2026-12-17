// SPDX-License-Identifier: MIT

//! ICO and CUR decoding: Windows icons and cursors, one image of several
//! sizes picked and decoded.
//!
//! Spec: Microsoft's icon format
//! (https://learn.microsoft.com/en-us/previous-versions/ms997538(v=msdn.10)),
//! the PNG entries Windows Vista added; browsers' choice of entry.
//!
//! A file is a 6-byte header (0, type 1 for an icon or 2 for a cursor,
//! the entry count) and 16-byte entries: width and height (0 is 256),
//! palette size, planes and bit count (a cursor's hotspot instead), the
//! image's size and offset. Each image is a PNG or a DIB without its file
//! header (`bmp.decodeIcon`: twice as tall, an AND mask after the
//! pixels). `decode` picks the entry nearest the size asked for: the
//! smallest at least that big, else the largest, the deeper one on a
//! tie, as browsers pick for a favicon.
//!
//! Untrusted input: every entry and image is checked; a malformed file is
//! an error, never a crash. An entry that doesn't decode isn't tried
//! again with another.

const std = @import("std");
const png = @import("png.zig");
const bmp = @import("bmp.zig");

/// Why an icon couldn't be decoded.
pub const Error = error{
    /// Not an ICO or CUR, or its picked image is broken.
    Malformed,
    /// Valid, but its picked image uses what the decoders don't read.
    Unsupported,
    /// Bigger than the caller allows (`Options.max_pixels`).
    TooLarge,
} || std.mem.Allocator.Error;

/// A decoded image: premultiplied 0xAARRGGBB pixels, rows top first.
pub const Image = png.Image;

/// How much `decode` takes on, and which entry it picks.
pub const Options = struct {
    /// The size wanted, in pixels; 0 picks the largest.
    size: u32 = 0,
    /// The most pixels the picked image may have.
    max_pixels: u64 = 1 << 26,
};

/// The picked image and, for a cursor, where it points.
pub const Icon = struct {
    image: Image,
    /// A cursor's hotspot, in the image's pixels; null for an icon.
    hotspot: ?[2]u16,

    /// Frees the pixels.
    pub fn deinit(icon: Icon, gpa: std.mem.Allocator) void {
        icon.image.deinit(gpa);
    }
};

/// At most this many entries are looked at.
pub const max_entries = 256;

const Entry = struct {
    size: u32,
    depth: u16,
    hotspot: [2]u16,
    bytes: []const u8,
};

/// Decodes the entry of an ICO or CUR file nearest `opts.size`. The
/// caller frees the result with `Icon.deinit`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Icon {
    if (bytes.len < 6 or std.mem.readInt(u16, bytes[0..2], .little) != 0) return error.Malformed;
    const kind = std.mem.readInt(u16, bytes[2..4], .little);
    if (kind != 1 and kind != 2) return error.Malformed;
    const count = std.mem.readInt(u16, bytes[4..6], .little);
    if (6 + @as(usize, count) * 16 > bytes.len) return error.Malformed;

    var best: ?Entry = null;
    for (0..@min(count, max_entries)) |i| {
        const e = bytes[6 + 16 * i ..][0..16];
        const size = std.mem.readInt(u32, e[8..12], .little);
        const off = std.mem.readInt(u32, e[12..16], .little);
        if (size == 0 or @as(u64, off) + size > bytes.len) continue;
        const side = @max(@as(u32, if (e[0] == 0) 256 else e[0]), @as(u32, if (e[1] == 0) 256 else e[1]));
        const entry: Entry = .{
            .size = side,
            .depth = if (kind == 1) std.mem.readInt(u16, e[6..8], .little) else 0,
            .hotspot = .{ std.mem.readInt(u16, e[4..6], .little), std.mem.readInt(u16, e[6..8], .little) },
            .bytes = bytes[off..][0..size],
        };
        if (best == null or better(entry, best.?, opts.size)) best = entry;
    }
    const e = best orelse return error.Malformed;
    const image = if (e.bytes.len >= 8 and std.mem.eql(u8, e.bytes[0..8], "\x89PNG\r\n\x1a\n"))
        png.decode(gpa, e.bytes, .{ .max_pixels = opts.max_pixels }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.TooLarge,
            error.Unsupported => error.Unsupported,
            else => error.Malformed,
        }
    else
        try bmp.decodeIcon(gpa, e.bytes, .{ .max_pixels = opts.max_pixels });
    return .{ .image = image, .hotspot = if (kind == 2) e.hotspot else null };
}

/// Whether `a` fits `want` better than `b`: at least `want` and smaller,
/// else larger; the same size, deeper.
fn better(a: Entry, b: Entry, want: u32) bool {
    if (a.size == b.size) return a.depth > b.depth;
    if (want == 0) return a.size > b.size;
    const a_fits = a.size >= want;
    const b_fits = b.size >= want;
    if (a_fits != b_fits) return a_fits;
    return if (a_fits) a.size < b.size else a.size > b.size;
}

const testing = std.testing;

fn checkPick(comptime name: []const u8, size: u32, comptime ref: []const u8) !void {
    const icon = try decode(testing.allocator, @embedFile("testdata/ico/" ++ name), .{ .size = size });
    defer icon.deinit(testing.allocator);
    const want = try png.decode(testing.allocator, @embedFile("testdata/ico/" ++ ref), .{});
    defer want.deinit(testing.allocator);
    try testing.expectEqual(want.width, icon.image.width);
    try testing.expectEqual(want.height, icon.image.height);
    try testing.expectEqualSlices(u32, want.pixels, icon.image.pixels);
    try testing.expectEqual(null, icon.hotspot);
}

test "Pillow's icons: BMP and PNG entries, the one nearest the size picked, as Pillow decodes them" {
    try checkPick("bmp.ico", 0, "bmp48.png");
    try checkPick("bmp.ico", 16, "bmp16.png");
    try checkPick("bmp.ico", 20, "bmp32.png");
    try checkPick("bmp.ico", 32, "bmp32.png");
    try checkPick("bmp.ico", 64, "bmp48.png");
    try checkPick("png.ico", 0, "png48.png");
}

/// An icon or cursor file of the given entries' images (`side` 0 is 256;
/// `a`, `b`: planes and bit count, or a hotspot).
fn file(gpa: std.mem.Allocator, kind: u16, entries: []const struct { side: u8, a: u16, b: u16, image: []const u8 }) ![]u8 {
    var len: usize = 6 + 16 * entries.len;
    for (entries) |e| len += e.image.len;
    const out = try gpa.alloc(u8, len);
    std.mem.writeInt(u16, out[0..2], 0, .little);
    std.mem.writeInt(u16, out[2..4], kind, .little);
    std.mem.writeInt(u16, out[4..6], @intCast(entries.len), .little);
    var at: usize = 6 + 16 * entries.len;
    for (entries, 0..) |e, i| {
        const d = out[6 + 16 * i ..][0..16];
        d[0] = e.side;
        d[1] = e.side;
        d[2] = 0;
        d[3] = 0;
        std.mem.writeInt(u16, d[4..6], e.a, .little);
        std.mem.writeInt(u16, d[6..8], e.b, .little);
        std.mem.writeInt(u32, d[8..12], @intCast(e.image.len), .little);
        std.mem.writeInt(u32, d[12..16], @intCast(at), .little);
        @memcpy(out[at..][0..e.image.len], e.image);
        at += e.image.len;
    }
    return out;
}

/// A 2×2 1-bit DIB: white over black on the left, its AND mask making
/// the top right pixel transparent.
const mono_dib = blk: {
    var h: [40]u8 = @splat(0);
    std.mem.writeInt(u32, h[0..4], 40, .little);
    std.mem.writeInt(i32, h[4..8], 2, .little);
    std.mem.writeInt(i32, h[8..12], 4, .little);
    std.mem.writeInt(u16, h[12..14], 1, .little);
    std.mem.writeInt(u16, h[14..16], 1, .little);
    break :blk h ++ "\x00\x00\x00\x00\xff\xff\xff\x00" ++
        // XOR rows, bottom first: 0 0, then 1 1.
        "\x00\x00\x00\x00" ++ "\xc0\x00\x00\x00" ++
        // AND rows, bottom first: none, then the right one.
        "\x00\x00\x00\x00" ++ "\x40\x00\x00\x00";
};

test "a cursor's hotspot; a 1-bit DIB entry's AND mask" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cur = try decode(a, try file(a, 2, &.{.{ .side = 2, .a = 1, .b = 0, .image = mono_dib }}), .{});
    try testing.expectEqual([2]u16{ 1, 0 }, cur.hotspot.?);
    const W: u32 = 0xffffffff;
    const B: u32 = 0xff000000;
    try testing.expectEqualSlices(u32, &.{ W, 0, B, B }, cur.image.pixels);
}

test "the deeper of two entries the same size; 0 is 256" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var deep = mono_dib.*;
    @memset(deep[44..47], 0x80); // white made gray, so the deeper pick shows
    const ico = try decode(a, try file(a, 1, &.{
        .{ .side = 2, .a = 1, .b = 1, .image = mono_dib },
        .{ .side = 2, .a = 1, .b = 8, .image = &deep },
    }), .{});
    try testing.expectEqual(0xff808080, ico.image.pixels[0]);
    // A side of 0 is 256: picked for 100 over a 32.
    const two = try file(a, 1, &.{
        .{ .side = 32, .a = 1, .b = 1, .image = mono_dib },
        .{ .side = 0, .a = 1, .b = 1, .image = &deep },
    });
    try testing.expectEqual(0xff808080, (try decode(a, two, .{ .size = 100 })).image.pixels[0]);
    try testing.expectEqual(0xffffffff, (try decode(a, two, .{ .size = 20 })).image.pixels[0]);
}

test "malformed and hostile files: never a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Malformed, decode(a, "\x00\x00\x03\x00\x01\x00", .{}));
    try testing.expectError(error.Malformed, decode(a, "\x00\x00\x01\x00\x00\x00", .{}));
    try testing.expectError(error.Malformed, decode(a, "\x00\x00\x01\x00\x01\x00", .{}));
    // An entry past the file's end is skipped; none left: malformed.
    const f = try file(a, 1, &.{.{ .side = 2, .a = 1, .b = 1, .image = mono_dib }});
    std.mem.writeInt(u32, f[14..18], 1 << 30, .little);
    try testing.expectError(error.Malformed, decode(a, f, .{}));
    const seeds = [_][]const u8{ @embedFile("testdata/ico/png.ico"), @embedFile("testdata/ico/bmp.ico")[0..1200] };
    var buf: [1200]u8 = undefined;
    for (seeds) |seed| {
        for (0..seed.len) |n| {
            if (decode(testing.allocator, seed[0..n], .{ .size = 16 })) |i| i.deinit(testing.allocator) else |_| {}
        }
        for (0..@min(seed.len, 120)) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
            @memcpy(buf[0..seed.len], seed);
            buf[i] ^= x;
            if (decode(testing.allocator, buf[0..seed.len], .{ .size = 16, .max_pixels = 1 << 16 })) |img| img.deinit(testing.allocator) else |_| {}
        };
    }
}

test "entries listed larger first; a width of 0 alone is 256; empty entries skipped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var deep = mono_dib.*;
    @memset(deep[44..47], 0x80);
    // 48 then 32, 32 asked: the 32, not the larger one listed first.
    const order = try file(a, 1, &.{
        .{ .side = 48, .a = 1, .b = 1, .image = mono_dib },
        .{ .side = 32, .a = 1, .b = 1, .image = &deep },
    });
    try testing.expectEqual(0xff808080, (try decode(a, order, .{ .size = 32 })).image.pixels[0]);
    // 256 wide, 32 high: 256 by its larger side, picked for 100 over a 48.
    const wide = try file(a, 1, &.{
        .{ .side = 48, .a = 1, .b = 1, .image = mono_dib },
        .{ .side = 0, .a = 1, .b = 1, .image = &deep },
    });
    wide[6 + 16 + 1] = 32;
    try testing.expectEqual(0xff808080, (try decode(a, wide, .{ .size = 100 })).image.pixels[0]);
    // The best fit is empty: the next one is used.
    const empty = try file(a, 1, &.{
        .{ .side = 48, .a = 1, .b = 1, .image = mono_dib },
        .{ .side = 32, .a = 1, .b = 1, .image = "" },
    });
    try testing.expectEqual(0xffffffff, (try decode(a, empty, .{ .size = 32 })).image.pixels[0]);
}

test "a reserved field or kind that isn't an icon's or a cursor's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try file(a, 1, &.{.{ .side = 2, .a = 1, .b = 1, .image = mono_dib }});
    _ = try decode(a, f, .{});
    f[0] = 1;
    try testing.expectError(error.Malformed, decode(a, f, .{}));
    f[0] = 0;
    f[2] = 3;
    try testing.expectError(error.Malformed, decode(a, f, .{}));
}
