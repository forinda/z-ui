// SPDX-License-Identifier: MIT

//! ICNS decoding (#969): Apple icon images, one entry of several sizes
//! picked and decoded.
//!
//! Spec: the Apple Icon Image format as libicns documents it, and the
//! table of OSTypes and their sizes (Wikipedia's "Apple Icon Image
//! format"); Pillow's reader for what's in the wild.
//!
//! A file is `icns` and its length (big-endian, the header's 8 bytes
//! counted), then entries, each an OSType, its length (its 8 bytes
//! counted) and its data. `decode` picks, as ICO's choice, the entry
//! nearest the size asked for: the smallest at least that big, else the
//! largest; on a tie a PNG or JPEG 2000 one before an ARGB one before
//! the old RLE ones.
//! - `icp4` 16, `icp5` 32, `icp6` 64, `ic07` 128, `ic08` 256, `ic09`
//!   512, `ic10` 1024, `ic11` 32, `ic12` 64, `ic13` 256, `ic14` 512
//!   (those are 16 to 512 at twice the scale): a PNG or a JPEG 2000 file
//!   or codestream, through `png` and `jpeg2000`.
//! - `ic04` 16, `ic05` 32: `ARGB` then the four channels run-length
//!   coded, alpha first (or a PNG or JPEG 2000).
//! - `is32` 16, `il32` 32, `ih32` 48, `it32` 128 (after 4 zero bytes):
//!   red, then green, then blue, each run-length coded (a byte under
//!   128 is a literal of it plus one bytes, one past that a run of it
//!   less 125 of the byte after), or all three interleaved when the data
//!   is exactly three bytes a pixel; the mask `s8mk`, `l8mk`, `h8mk`,
//!   `t8mk` its alpha, a byte a pixel, opaque when there's none.
//! `TOC `, `icnV`, `name`, `info` and the 1, 4 and 8-bit icons of
//! before Mac OS 8.5 are passed over.
//!
//! Untrusted input: every length is checked against the file; a picked
//! entry that doesn't decode is an error, never another entry tried.

const std = @import("std");
const png = @import("png.zig");
const jpeg2000 = @import("jpeg2000/jpeg2000.zig");

/// Why an icon couldn't be decoded.
pub const Error = error{
    /// Not an ICNS, or its picked entry is broken.
    Malformed,
    /// Valid, but its picked entry is what the decoders don't read.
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

/// At most this many entries are looked at.
pub const max_entries = 256;

/// Whether `bytes` start as an ICNS: `icns` and a length of a header at
/// least.
pub fn isIcns(bytes: []const u8) bool {
    return bytes.len >= 8 and std.mem.eql(u8, bytes[0..4], "icns") and std.mem.readInt(u32, bytes[4..8], .big) >= 8;
}

/// How an entry's data is stored.
const Form = enum {
    /// A PNG or JPEG 2000.
    encoded,
    /// `ARGB` and four run-length coded channels, or encoded.
    argb,
    /// Three run-length coded (or interleaved) channels and a mask.
    rgb,
};

const Type = struct { tag: *const [4]u8, side: u32, form: Form, mask: ?*const [4]u8 = null, zeros: bool = false };

/// The entries read, and their sides in pixels.
const types = [_]Type{
    .{ .tag = "icp4", .side = 16, .form = .encoded },
    .{ .tag = "icp5", .side = 32, .form = .encoded },
    .{ .tag = "icp6", .side = 64, .form = .encoded },
    .{ .tag = "ic07", .side = 128, .form = .encoded },
    .{ .tag = "ic08", .side = 256, .form = .encoded },
    .{ .tag = "ic09", .side = 512, .form = .encoded },
    .{ .tag = "ic10", .side = 1024, .form = .encoded },
    .{ .tag = "ic11", .side = 32, .form = .encoded },
    .{ .tag = "ic12", .side = 64, .form = .encoded },
    .{ .tag = "ic13", .side = 256, .form = .encoded },
    .{ .tag = "ic14", .side = 512, .form = .encoded },
    .{ .tag = "ic04", .side = 16, .form = .argb },
    .{ .tag = "ic05", .side = 32, .form = .argb },
    .{ .tag = "is32", .side = 16, .form = .rgb, .mask = "s8mk" },
    .{ .tag = "il32", .side = 32, .form = .rgb, .mask = "l8mk" },
    .{ .tag = "ih32", .side = 48, .form = .rgb, .mask = "h8mk" },
    .{ .tag = "it32", .side = 128, .form = .rgb, .mask = "t8mk", .zeros = true },
};

const Entry = struct { type: *const Type, data: []const u8 };

/// Decodes the entry of an ICNS file nearest `opts.size`. The caller
/// frees the result with `Image.deinit`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    if (!isIcns(bytes)) return error.Malformed;
    // A file cut short: the entries that are there.
    const end = @min(std.mem.readInt(u32, bytes[4..8], .big), bytes.len);
    var best: ?Entry = null;
    var at: usize = 8;
    var n: usize = 0;
    while (end - at >= 8 and n < max_entries) : (n += 1) {
        const len = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .big);
        if (len < 8) return error.Malformed;
        if (len > end - at) break; // past the file: cut short
        const tag = bytes[at..][0..4];
        const data = bytes[at + 8 .. at + len];
        at += len;
        for (&types) |*t| if (std.mem.eql(u8, t.tag, tag)) {
            const e: Entry = .{ .type = t, .data = data };
            if (best == null or better(e, best.?, opts.size)) best = e;
        };
    }
    const e = best orelse return error.Malformed;
    return switch (e.type.form) {
        .encoded => encoded(gpa, e.data, opts) orelse error.Unsupported,
        .argb => if (e.data.len >= 4 and std.mem.eql(u8, e.data[0..4], "ARGB"))
            runs(gpa, e.data[4..], e.type.side, 4, null, opts)
        else
            encoded(gpa, e.data, opts) orelse error.Unsupported,
        .rgb => blk: {
            var data = e.data;
            if (e.type.zeros) {
                if (data.len < 4 or !std.mem.eql(u8, data[0..4], "\x00\x00\x00\x00")) return error.Malformed;
                data = data[4..];
            }
            break :blk runs(gpa, data, e.type.side, 3, findMask(bytes[0..end], e.type.mask.?), opts);
        },
    };
}

/// A PNG's or JPEG 2000's image; null when the data is neither.
fn encoded(gpa: std.mem.Allocator, data: []const u8, opts: Options) ?Error!Image {
    const result = if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n"))
        png.decode(gpa, data, .{ .max_pixels = opts.max_pixels })
    else if (std.mem.startsWith(u8, data, jpeg2000.jp2_signature) or std.mem.startsWith(u8, data, jpeg2000.codestream_signature))
        jpeg2000.decode(gpa, data, .{ .max_pixels = opts.max_pixels, .max_bytes = @intCast(@min(opts.max_pixels *| 40 +| (1 << 20), std.math.maxInt(usize))) })
    else
        return null;
    return result catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        error.Unsupported => error.Unsupported,
        else => error.Malformed,
    };
}

/// The mask entry `tag`'s data, the first; null when there's none.
fn findMask(bytes: []const u8, tag: *const [4]u8) ?[]const u8 {
    var at: usize = 8;
    var n: usize = 0;
    while (bytes.len - at >= 8 and n < max_entries) : (n += 1) {
        const len = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .big);
        if (len < 8 or len > bytes.len - at) return null;
        if (std.mem.eql(u8, bytes[at..][0..4], tag)) return bytes[at + 8 .. at + len];
        at += len;
    }
    return null;
}

/// A `side` square of `channels` planes (alpha first when four) from
/// `data`, run-length coded or (three planes) interleaved, and `mask`'s
/// alpha.
fn runs(gpa: std.mem.Allocator, data: []const u8, side: u32, comptime channels: usize, mask: ?[]const u8, opts: Options) Error!Image {
    const count: usize = @as(usize, side) * side;
    if (count > opts.max_pixels) return error.TooLarge;
    if (mask) |m| if (m.len != count) return error.Malformed;
    const planes = try gpa.alloc(u8, count * channels);
    defer gpa.free(planes);
    if (channels == 3 and data.len == count * 3) {
        for (0..count) |i| for (0..3) |c| {
            planes[c * count + i] = data[i * 3 + c];
        };
    } else {
        var at: usize = 0;
        for (0..channels) |c| try unrle(data, &at, planes[c * count ..][0..count]);
    }
    const pixels = try gpa.alloc(u32, count);
    errdefer comptime unreachable;
    const first: usize = if (channels == 4) 1 else 0;
    for (pixels, 0..) |*p, i| {
        const a: u8 = if (channels == 4) planes[i] else if (mask) |m| m[i] else 255;
        p.* = premultiply(.{ planes[first * count + i], planes[(first + 1) * count + i], planes[(first + 2) * count + i], a });
    }
    return .{ .width = side, .height = side, .pixels = pixels };
}

/// One channel's run-length code from `src` at `at.*` into `out`, all of
/// it; a run or literal past `out`, or the code ending first, malformed.
fn unrle(src: []const u8, at: *usize, out: []u8) Error!void {
    var i: usize = 0;
    while (i < out.len) {
        if (at.* >= src.len) return error.Malformed;
        const b = src[at.*];
        at.* += 1;
        if (b < 0x80) {
            const len: usize = @as(usize, b) + 1;
            if (len > out.len - i or len > src.len - at.*) return error.Malformed;
            @memcpy(out[i..][0..len], src[at.*..][0..len]);
            at.* += len;
            i += len;
        } else {
            const len: usize = @as(usize, b) - 125;
            if (len > out.len - i or at.* >= src.len) return error.Malformed;
            @memset(out[i..][0..len], src[at.*]);
            at.* += 1;
            i += len;
        }
    }
}

fn premultiply(p: [4]u8) u32 {
    const a: u32 = p[3];
    const m = struct {
        fn of(c: u8, al: u32) u32 {
            return (@as(u32, c) * al + 127) / 255;
        }
    }.of;
    return a << 24 | m(p[0], a) << 16 | m(p[1], a) << 8 | m(p[2], a);
}

/// The order entries are preferred in on a tie of sizes.
fn rank(f: Form) u8 {
    return switch (f) {
        .encoded => 2,
        .argb => 1,
        .rgb => 0,
    };
}

/// Whether `a` fits `want` better than `b`: at least `want` and smaller,
/// else larger; the same size, the better kept form.
fn better(a: Entry, b: Entry, want: u32) bool {
    const as = a.type.side;
    const bs = b.type.side;
    if (as == bs) return rank(a.type.form) > rank(b.type.form);
    if (want == 0) return as > bs;
    const a_fits = as >= want;
    const b_fits = bs >= want;
    if (a_fits != b_fits) return a_fits;
    return if (a_fits) as < bs else as > bs;
}

const testing = std.testing;

/// Premultiplies straight RGBA bytes (Pillow's), rounded as the decoders do.
fn premultiplied(gpa: std.mem.Allocator, rgba: []const u8) ![]u32 {
    const out = try gpa.alloc(u32, rgba.len / 4);
    for (out, 0..) |*o, i| {
        const p = rgba[i * 4 ..][0..4];
        const a: u32 = p[3];
        o.* = a << 24 | ((@as(u32, p[0]) * a + 127) / 255) << 16 | ((@as(u32, p[1]) * a + 127) / 255) << 8 | ((@as(u32, p[2]) * a + 127) / 255);
    }
    return out;
}

fn expectPick(comptime file: []const u8, size: u32, comptime ref: []const u8, side: u32) !void {
    const gpa = testing.allocator;
    const img = try decode(gpa, @embedFile("testdata/icns/" ++ file), .{ .size = size });
    defer img.deinit(gpa);
    try testing.expectEqual(side, img.width);
    try testing.expectEqual(side, img.height);
    const want = try premultiplied(gpa, @embedFile("testdata/icns/" ++ ref));
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, img.pixels);
}

test "icns (#969): PNG, JPEG 2000 and RLE entries, the one nearest the size picked, as Pillow decodes them" {
    try expectPick("png.icns", 16, "png-16.rgba", 16);
    try expectPick("png.icns", 20, "png-16x2.rgba", 32); // ic11: 16 at twice the scale
    try expectPick("png.icns", 64, "png-64.rgba", 64);
    try expectPick("png.icns", 0, "png-128.rgba", 128);
    try expectPick("png.icns", 1000, "png-128.rgba", 128);
    try expectPick("jp2.icns", 0, "jp2-64.rgba", 64);
    try expectPick("rle.icns", 16, "rle-16.rgba", 16);
    try expectPick("rle.icns", 32, "rle-32.rgba", 32);
    try expectPick("rle.icns", 40, "rle-48.rgba", 48); // stored raw
    try expectPick("rle.icns", 0, "rle-128.rgba", 128);
}

/// An ICNS file of `entries` (each a tag and its data), in `buf`.
fn build(buf: []u8, entries: []const struct { []const u8, []const u8 }) []u8 {
    var w: std.Io.Writer = .fixed(buf);
    var total: u32 = 8;
    for (entries) |e| total += @intCast(8 + e[1].len);
    w.writeAll("icns") catch unreachable;
    w.writeInt(u32, total, .big) catch unreachable;
    for (entries) |e| {
        w.writeAll(e[0]) catch unreachable;
        w.writeInt(u32, @intCast(8 + e[1].len), .big) catch unreachable;
        w.writeAll(e[1]) catch unreachable;
    }
    return w.buffered();
}

test "icns (#969): ARGB entries, run-length coded alpha first; an RLE icon without a mask opaque" {
    const gpa = testing.allocator;
    var buf: [2048]u8 = undefined;
    // 16 × 16 (runs of 130 and 126): alpha 128 all, red 200, green 0, blue
    // a literal of two then a run of 254.
    const argb = "ARGB" ++ "\xff\x80\xfb\x80" ++ "\xff\xc8\xfb\xc8" ++ "\xff\x00\xfb\x00" ++ "\x01\x10\x20" ++ "\xff\x30\xf9\x30";
    const img = try decode(gpa, build(&buf, &.{.{ "ic04", argb }}), .{});
    defer img.deinit(gpa);
    try testing.expectEqual(@as(u32, 16), img.width);
    try testing.expectEqual(premultiply(.{ 200, 0, 0x10, 128 }), img.pixels[0]);
    try testing.expectEqual(premultiply(.{ 200, 0, 0x20, 128 }), img.pixels[1]);
    try testing.expectEqual(premultiply(.{ 200, 0, 0x30, 128 }), img.pixels[255]);
    // is32 alone: its alpha 255.
    const rgb = "\xff\x05\xfb\x05" ++ "\xff\x05\xfb\x05" ++ "\xff\x05\xfb\x05";
    const opaque_img = try decode(gpa, build(&buf, &.{.{ "is32", rgb }}), .{});
    defer opaque_img.deinit(gpa);
    for (opaque_img.pixels) |p| try testing.expectEqual(@as(u32, 0xff050505), p);
}

test "icns (#969): hostile files: lying lengths, a mask of another size, runs past the icon, no entry it reads" {
    const gpa = testing.allocator;
    var buf: [2048]u8 = undefined;
    const rgb = "\xff\x05\xfb\x05" ++ "\xff\x05\xfb\x05" ++ "\xff\x05\xfb\x05";
    // A mask of 255 bytes for a 256-pixel icon.
    try testing.expectError(error.Malformed, decode(gpa, build(&buf, &.{ .{ "is32", rgb }, .{ "s8mk", &@as([255]u8, @splat(0)) } }), .{}));
    // A run past the channel's end (131 more than the last 128).
    try testing.expectError(error.Malformed, decode(gpa, build(&buf, &.{.{ "is32", "\xff\x05\xff\x05\xff\x05" ++ "\xff\x05\xff\x05\xff\x05" ++ "\xff\x05\xff\x05\xff\x05" }}), .{}));
    // The code ending before the icon's pixels.
    try testing.expectError(error.Malformed, decode(gpa, build(&buf, &.{.{ "is32", "\xff\x05" }}), .{}));
    // it32 without its four zero bytes.
    try testing.expectError(error.Malformed, decode(gpa, build(&buf, &.{.{ "it32", "\x01\x00\x00\x00" }}), .{}));
    // Only entries it doesn't read: no icon.
    try testing.expectError(error.Malformed, decode(gpa, build(&buf, &.{ .{ "TOC ", "" }, .{ "icl8", "x" } }), .{}));
    // An encoded entry that's neither PNG nor JPEG 2000.
    try testing.expectError(error.Unsupported, decode(gpa, build(&buf, &.{.{ "icp4", "GIF89a" }}), .{}));
    // An entry's length under its header.
    {
        const f = build(&buf, &.{.{ "is32", rgb }});
        std.mem.writeInt(u32, f[12..16], 7, .big);
        try testing.expectError(error.Malformed, decode(gpa, f, .{}));
    }
    // An entry's length past the file's: cut short, so not there; the
    // file's length past the bytes: what's there read.
    {
        const f = build(&buf, &.{ .{ "is32", rgb }, .{ "il32", "x" } });
        std.mem.writeInt(u32, f[f.len - 9 ..][4..8], 1 << 30, .big);
        const img = try decode(gpa, f, .{});
        defer img.deinit(gpa);
        try testing.expectEqual(@as(u32, 16), img.width);
        std.mem.writeInt(u32, f[4..8], 1 << 30, .big);
        const again = try decode(gpa, f, .{});
        defer again.deinit(gpa);
    }
    try testing.expectError(error.TooLarge, decode(gpa, build(&buf, &.{.{ "is32", rgb }}), .{ .max_pixels = 255 }));
    try testing.expect(!isIcns("icns\x00\x00\x00\x07") and !isIcns("icns") and isIcns("icns\x00\x00\x00\x08"));
}

test "icns (#969): every prefix and byte flips decode or fail, never panic; out of memory leaks nothing" {
    const gpa = testing.allocator;
    inline for (.{ "png", "jp2", "rle" }) |name| {
        const file = @embedFile("testdata/icns/" ++ name ++ ".icns");
        for (0..file.len) |n| {
            if (decode(gpa, file[0..n], .{})) |img| img.deinit(gpa) else |_| {}
            if (n > 4096 and n % 97 != 0) continue; // the rest of a long file: a sample
        }
        var copy: [file.len]u8 = file.*;
        var rnd: std.Random.DefaultPrng = .init(969);
        for (0..400) |_| {
            const at = rnd.random().uintLessThan(usize, copy.len);
            const was = copy[at];
            copy[at] ^= rnd.random().int(u8) | 1;
            if (decode(gpa, &copy, .{})) |img| img.deinit(gpa) else |_| {}
            copy[at] = was;
        }
        // Refusing every resize: whether a block grows in place varies.
        var no_resize: std.testing.FailingAllocator = .init(gpa, .{ .resize_fail_index = 0 });
        try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
            fn f(a: std.mem.Allocator, b: []const u8) !void {
                const img = decode(a, b, .{ .size = 16 }) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return,
                };
                img.deinit(a);
            }
        }.f, .{file});
    }
}

/// The data of `file`'s first entry of `tag`.
fn entryOf(file: []const u8, tag: *const [4]u8) []const u8 {
    var at: usize = 8;
    while (true) {
        const len = std.mem.readInt(u32, file[at + 4 ..][0..4], .big);
        if (std.mem.eql(u8, file[at..][0..4], tag)) return file[at + 8 .. at + len];
        at += len;
    }
}

test "icns (#969): ties go to PNG, then ARGB, then RLE, whatever the order; the exact size after a larger one" {
    const gpa = testing.allocator;
    var buf: [16384]u8 = undefined;
    const rgb = "\xff\x05\xfb\x05" ++ "\xff\x05\xfb\x05" ++ "\xff\x05\xfb\x05";
    const argb = "ARGB" ++ "\xff\xff\xfb\xff" ++ "\xff\x09\xfb\x09" ++ "\xff\x09\xfb\x09" ++ "\xff\x09\xfb\x09";
    const png16 = entryOf(@embedFile("testdata/icns/png.icns"), "icp4");
    const want_png = try premultiplied(gpa, @embedFile("testdata/icns/png-16.rgba"));
    defer gpa.free(want_png);
    for ([_][2][]const u8{ .{ "is32", "ic04" }, .{ "ic04", "is32" } }) |order| {
        const data = [2][]const u8{ if (order[0][1] == 's') rgb else argb, if (order[1][1] == 's') rgb else argb };
        const img = try decode(gpa, build(&buf, &.{ .{ order[0], data[0] }, .{ order[1], data[1] } }), .{});
        defer img.deinit(gpa);
        try testing.expectEqual(@as(u32, 0xff090909), img.pixels[0]);
    }
    for ([_]bool{ false, true }) |png_first| {
        const f = if (png_first) build(&buf, &.{ .{ "icp4", png16 }, .{ "ic04", argb } }) else build(&buf, &.{ .{ "ic04", argb }, .{ "icp4", png16 } });
        const img = try decode(gpa, f, .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, want_png, img.pixels);
    }
    // ih32 (48, raw) before il32 (32): 32 asked for, 32 given.
    const raw48 = try gpa.alloc(u8, 48 * 48 * 3);
    defer gpa.free(raw48);
    @memset(raw48, 1);
    const big = try gpa.alloc(u8, raw48.len + 256);
    defer gpa.free(big);
    // 7 runs of 130 and one of 114: 1024 pixels a channel.
    const run32 = "\xff\x07\xff\x07\xff\x07\xff\x07\xff\x07\xff\x07\xff\x07\xef\x07";
    const il32 = run32 ++ run32 ++ run32;
    const img = try decode(gpa, build(big, &.{ .{ "ih32", raw48 }, .{ "il32", il32 } }), .{ .size = 32 });
    defer img.deinit(gpa);
    try testing.expectEqual(@as(u32, 32), img.width);
    try testing.expectEqual(@as(u32, 0xff070707), img.pixels[1023]);
}

test "icns (#969): the file's length bounds its entries; a mask too long, a literal past its channel, it32's prefix not zeros" {
    const gpa = testing.allocator;
    var buf: [2048]u8 = undefined;
    const rgb = "\xff\x05\xfb\x05" ++ "\xff\x05\xfb\x05" ++ "\xff\x05\xfb\x05";
    {
        // il32 after the length the header says: not read.
        const f = build(&buf, &.{ .{ "is32", rgb }, .{ "ic05", "x" } });
        std.mem.writeInt(u32, f[4..8], @intCast(f.len - 9), .big);
        const img = try decode(gpa, f, .{});
        defer img.deinit(gpa);
        try testing.expectEqual(@as(u32, 16), img.width);
    }
    try testing.expectError(error.Malformed, decode(gpa, build(&buf, &.{ .{ "is32", rgb }, .{ "s8mk", &@as([257]u8, @splat(0)) } }), .{}));
    // 130 + 125 pixels, then a literal of two: one past the channel.
    try testing.expectError(error.Malformed, decode(gpa, build(&buf, &.{.{ "is32", "\xff\x05\xfa\x05\x01\x07\x07" ++ rgb ++ rgb }}), .{}));
    // it32: a 128 square, its prefix not zeros.
    var it32: [4 + 3 * 254]u8 = undefined;
    @memcpy(it32[0..4], "\x00\x00\x00\x01");
    for (0..3 * 127) |i| @memcpy(it32[4 + 2 * i ..][0..2], "\xff\x07");
    for (0..3) |c| it32[4 + c * 254 + 252] = 0x81; // 126 × 130 + 4 = 16384
    try testing.expectError(error.Malformed, decode(gpa, build(&buf, &.{.{ "it32", &it32 }}), .{}));
    @memcpy(it32[0..4], "\x00\x00\x00\x00");
    const img = try decode(gpa, build(&buf, &.{.{ "it32", &it32 }}), .{});
    defer img.deinit(gpa);
    try testing.expectEqual(@as(u32, 128), img.width);
}
