// SPDX-License-Identifier: MIT

//! WebP decoding: still and animated WebP files, lossy and lossless.
//!
//! Spec: RFC 9649 §2, "WebP Container Specification"; the bitstreams in
//! `vp8.zig` (lossy, RFC 6386) and `vp8l.zig` (lossless, RFC 9649 §3).
//! https://www.rfc-editor.org/rfc/rfc9649#section-2
//!
//! A WebP file is a RIFF file of chunks. A simple one holds a 'VP8 ' or
//! 'VP8L' chunk. An extended one starts with 'VP8X' (the canvas size and
//! what's used), then an ICC profile ('ICCP', applied through `icc`), and
//! either an image (an 'ALPH' chunk for a lossy image's alpha, raw or
//! itself lossless, filtered; then the bitstream) or an animation
//! ('ANIM': loops; 'ANMF' frames, each a rectangle of the canvas with
//! its own alpha and bitstream, a duration, drawn over the canvas or
//! replacing it, and cleared after it shows or not). Frames are put
//! together into whole pictures, as `media.Animation` keeps them.
//!
//! Untrusted input: every chunk and frame is checked against the file
//! and the canvas; a malformed file is an error, never a crash; the
//! canvas and all frames together are capped before memory is taken.
// ponytail: the ANIM background color is ignored (as browsers do: the
// canvas starts and clears transparent); frames are blended in sRGB, as
// libwebp does, not in linear light.

const std = @import("std");
const png = @import("png.zig");
const icc = @import("icc.zig");
const vp8 = @import("vp8.zig");
const vp8l = @import("vp8l.zig");
const animation = @import("animation.zig");
const Bitmap = @import("../render/Bitmap.zig");

/// Why a WebP file couldn't be decoded.
pub const Error = error{
    /// Not a WebP file, or a broken one.
    Malformed,
    /// Valid, but uses what this decoder doesn't read.
    Unsupported,
    /// Bigger than the caller allows (`Options`).
    TooLarge,
} || std.mem.Allocator.Error;

/// A decoded image: premultiplied 0xAARRGGBB pixels, rows top first.
pub const Image = png.Image;

/// The frames, as shown; the same type every animated format gives.
pub const Animation = animation.Animation;

/// How much `decode` takes on.
pub const Options = struct {
    /// The most pixels the canvas may have (64 Mi: 8192 × 8192).
    max_pixels: u64 = 1 << 26,
    /// The most pixels all frames together may have (an animation's).
    max_total_pixels: u64 = 1 << 27,
};

/// Decodes a WebP file; an animation's first frame. The caller frees the
/// result with `Image.deinit`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    const a = try decodeFrames(gpa, bytes, opts, 1);
    defer gpa.free(a.frames);
    return .{ .width = a.width, .height = a.height, .pixels = a.frames[0].pixels };
}

/// Decodes a WebP file's frames, put together as shown (a still image:
/// one frame). The caller frees the result with `Animation.deinit`.
pub fn decodeAnimation(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Animation {
    return decodeFrames(gpa, bytes, opts, std.math.maxInt(usize));
}

const Chunk = struct { tag: [4]u8, data: []const u8 };

/// Chunks in order, each checked against the bytes it's in.
const Chunks = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn next(c: *Chunks) Error!?Chunk {
        if (c.pos >= c.bytes.len) return null;
        // Fewer bytes than a chunk header: trailing padding, not a chunk.
        if (c.bytes.len - c.pos < 8) return null;
        const size = std.mem.readInt(u32, c.bytes[c.pos + 4 ..][0..4], .little);
        const start = c.pos + 8;
        if (size > c.bytes.len - start) return error.Malformed;
        const chunk: Chunk = .{ .tag = c.bytes[c.pos..][0..4].*, .data = c.bytes[start..][0..size] };
        // Chunks are padded to an even size; a last pad may be missing.
        c.pos = @min(c.bytes.len, start + size + (size & 1));
        return chunk;
    }
};

fn is(c: Chunk, tag: []const u8) bool {
    return std.mem.eql(u8, &c.tag, tag);
}

fn le24(b: []const u8) u32 {
    return @as(u32, b[0]) | @as(u32, b[1]) << 8 | @as(u32, b[2]) << 16;
}

fn decodeFrames(gpa: std.mem.Allocator, bytes: []const u8, opts: Options, most: usize) Error!Animation {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WEBP")) return error.Malformed;
    const riff = std.mem.readInt(u32, bytes[4..8], .little);
    // The RIFF size counts "WEBP"; less is no file, a file cut short of it
    // is refused (its last frames lost), bytes past it are ignored.
    if (riff < 4 or 8 + @as(u64, riff) > bytes.len) return error.Malformed;
    var chunks: Chunks = .{ .bytes = bytes[12..@intCast(8 + @as(u64, riff))] };
    const first = try chunks.next() orelse return error.Malformed;

    if (!is(first, "VP8X")) {
        // A simple file: one bitstream.
        const img = try frame(gpa, null, first, null, opts.max_pixels, null);
        return still(gpa, img);
    }
    if (first.data.len < 10) return error.Malformed;
    const flags = first.data[0];
    const cw = le24(first.data[4..7]) + 1;
    const ch = le24(first.data[7..10]) + 1;
    if (@as(u64, cw) * ch > opts.max_pixels) return error.TooLarge;

    var profile: ?icc.Transform = null;
    // Only the first ICCP is read (RFC 9649 lets later ones be ignored):
    // each would sample its curves again.
    var iccp_seen = false;
    var alpha: ?Chunk = null;
    var animated: ?Animated = null;
    errdefer if (animated) |*an| an.deinit(gpa);
    while (try chunks.next()) |c| {
        if (is(c, "ICCP")) {
            defer iccp_seen = true;
            if (!iccp_seen and c.data.len <= icc.max_profile) {
                if (icc.parse(c.data)) |p| {
                    if (!p.gray) {
                        const t = icc.Transform.init(p);
                        if (!t.identity) profile = t;
                    }
                } else |_| {}
            }
        } else if (flags & 0x02 != 0 and is(c, "ANIM")) {
            // One ANIM: a second would drop the frames so far and their count.
            if (c.data.len < 6 or animated != null) return error.Malformed;
            const loops = std.mem.readInt(u16, c.data[4..6], .little);
            animated = .{ .width = cw, .height = ch, .plays = if (loops == 0) null else loops };
        } else if (is(c, "ANMF")) {
            const an = if (animated) |*an| an else return error.Malformed;
            if (an.frames.items.len == most) break;
            try an.add(gpa, c.data, if (profile) |*p| p else null, opts);
        } else if (is(c, "ALPH")) {
            alpha = c;
        } else if (is(c, "VP8 ") or is(c, "VP8L")) {
            if (animated != null) return error.Malformed;
            const img = try frame(gpa, alpha, c, if (profile) |*p| p else null, opts.max_pixels, .{ cw, ch });
            if (img.width != cw or img.height != ch) {
                img.deinit(gpa);
                return error.Malformed;
            }
            // `still` owns it now, freeing it if it fails.
            return still(gpa, img);
        }
    }
    var an = animated orelse return error.Malformed;
    if (an.frames.items.len == 0) return error.Malformed;
    return .{ .width = cw, .height = ch, .frames = try an.frames.toOwnedSlice(gpa), .plays = an.plays };
}

fn still(gpa: std.mem.Allocator, img: Image) Error!Animation {
    errdefer img.deinit(gpa);
    const frames = try gpa.alloc(animation.Frame, 1);
    frames[0] = .{ .pixels = img.pixels, .delay_ms = 0 };
    return .{ .width = img.width, .height = img.height, .frames = frames, .plays = 1 };
}

/// A bitstream chunk (and a lossy one's alpha) to premultiplied pixels,
/// through the profile. With `want`, a bitstream of another size is
/// refused before it's decoded.
fn frame(gpa: std.mem.Allocator, alpha: ?Chunk, bits: Chunk, profile: ?*const icc.Transform, max_pixels: u64, want: ?[2]u32) Error!Image {
    if (want) |size| {
        const got: [2]u32 = if (is(bits, "VP8L")) got: {
            const hd = try vp8l.header(bits.data);
            break :got .{ hd.width, hd.height };
        } else if (is(bits, "VP8 ")) try vp8.size(bits.data) else return error.Malformed;
        if (got[0] != size[0] or got[1] != size[1]) return error.Malformed;
    }
    var w: u32 = undefined;
    var h: u32 = undefined;
    var px: []u32 = undefined;
    if (is(bits, "VP8L")) {
        const h_px = vp8l.decode(gpa, bits.data, max_pixels) catch |err| return err;
        w = h_px[0].width;
        h = h_px[0].height;
        px = h_px[1];
    } else if (is(bits, "VP8 ")) {
        const f = try vp8.decode(gpa, bits.data, max_pixels);
        w = f.width;
        h = f.height;
        px = f.pixels;
        errdefer gpa.free(px);
        if (alpha) |a| try applyAlpha(gpa, a.data, w, h, px);
    } else return error.Malformed;
    errdefer gpa.free(px);
    if (profile) |t| t.mapPixels(px);
    for (px) |*p| p.* = Bitmap.pack(.{ .r = @truncate(p.* >> 16), .g = @truncate(p.* >> 8), .b = @truncate(p.*), .a = @truncate(p.* >> 24) });
    return .{ .width = w, .height = h, .pixels = px };
}

/// An 'ALPH' chunk's alpha into the straight pixels' top bytes.
fn applyAlpha(gpa: std.mem.Allocator, data: []const u8, w: u32, h: u32, px: []u32) Error!void {
    if (data.len < 1) return error.Malformed;
    const method = data[0] & 3;
    const filter = data[0] >> 2 & 3;
    const n = px.len;
    const values = try gpa.alloc(u8, n);
    defer gpa.free(values);
    switch (method) {
        0 => {
            if (data.len - 1 < n) return error.Malformed;
            @memcpy(values, data[1..][0..n]);
        },
        1 => {
            const argb = vp8l.decodeStream(gpa, data[1..], w, h) catch |err| return switch (err) {
                error.TooLarge => error.TooLarge,
                error.OutOfMemory => error.OutOfMemory,
                error.Malformed => error.Malformed,
            };
            defer gpa.free(argb);
            for (values, argb) |*v, p| v.* = @truncate(p >> 8);
        },
        else => return error.Malformed,
    }
    // Filters undone (RFC 9649 §2.7.1.2): the first row from the left,
    // the first column from above.
    if (filter != 0) for (0..h) |y| for (0..w) |x| {
        const i = y * w + x;
        const pred: u8 = if (x == 0 and y == 0) 0 else if (y == 0) values[i - 1] else if (x == 0) values[i - w] else switch (filter) {
            1 => values[i - 1],
            2 => values[i - w],
            else => @intCast(std.math.clamp(@as(i16, values[i - 1]) + values[i - w] - values[i - w - 1], 0, 255)),
        };
        values[i] +%= pred;
    };
    for (px, values) |*p, a| p.* = (p.* & 0x00ffffff) | @as(u32, a) << 24;
}

/// An animation being put together.
const Animated = struct {
    width: u32,
    height: u32,
    plays: ?u32,
    frames: std.ArrayList(animation.Frame) = .empty,
    /// Pixels decoded so far, all frames' and the canvas's.
    total: u64 = 0,
    /// The last frame's rectangle, cleared before the next if it said so.
    dispose: ?[4]u32 = null,

    fn deinit(an: *Animated, gpa: std.mem.Allocator) void {
        for (an.frames.items) |f| gpa.free(f.pixels);
        an.frames.deinit(gpa);
    }

    fn add(an: *Animated, gpa: std.mem.Allocator, data: []const u8, profile: ?*const icc.Transform, opts: Options) Error!void {
        if (data.len < 16) return error.Malformed;
        const x = le24(data[0..3]) * 2;
        const y = le24(data[3..6]) * 2;
        const fw = le24(data[6..9]) + 1;
        const fh = le24(data[9..12]) + 1;
        const dur = le24(data[12..15]);
        const blend = data[15] & 2 == 0;
        const dispose = data[15] & 1 != 0;
        if (@as(u64, x) + fw > an.width or @as(u64, y) + fh > an.height) return error.Malformed;
        const canvas_px = @as(u64, an.width) * an.height;
        an.total += canvas_px + @as(u64, fw) * fh;
        if (an.total > opts.max_total_pixels) return error.TooLarge;

        var sub: Chunks = .{ .bytes = data[16..] };
        var alpha: ?Chunk = null;
        const img = while (try sub.next()) |c| {
            if (is(c, "ALPH")) alpha = c else if (is(c, "VP8 ") or is(c, "VP8L")) break try frame(gpa, alpha, c, profile, opts.max_pixels, .{ fw, fh });
        } else return error.Malformed;
        defer img.deinit(gpa);
        if (img.width != fw or img.height != fh) return error.Malformed;

        const canvas = try gpa.alloc(u32, @intCast(canvas_px));
        errdefer gpa.free(canvas);
        if (an.frames.items.len == 0) @memset(canvas, 0) else @memcpy(canvas, an.frames.items[an.frames.items.len - 1].pixels);
        if (an.dispose) |r| for (r[1]..r[1] + r[3]) |row| @memset(canvas[row * an.width + r[0] ..][0..r[2]], 0);
        for (0..fh) |row| {
            const dst = canvas[(y + row) * an.width + x ..][0..fw];
            const src = img.pixels[row * fw ..][0..fw];
            if (!blend) {
                @memcpy(dst, src);
                continue;
            }
            for (dst, src) |*d, s| d.* = over(s, d.*);
        }
        an.dispose = if (dispose) .{ x, y, fw, fh } else null;
        // Browsers show 10 ms or less as 100 ms.
        try an.frames.append(gpa, .{ .pixels = canvas, .delay_ms = if (dur <= 10) 100 else dur });
    }
};

/// Premultiplied `s` over `d`: RFC 9649's blending formula, premultiplied.
fn over(s: u32, d: u32) u32 {
    const ia: u32 = 255 - (s >> 24);
    var out: u32 = 0;
    inline for ([_]u5{ 0, 8, 16, 24 }) |k| {
        const c = (s >> k & 0xff) + ((d >> k & 0xff) * ia + 127) / 255;
        out |= @as(u32, @min(c, 255)) << k;
    }
    return out;
}

const testing = std.testing;
const test_icc = @import("test_icc.zig");

/// A RIFF WebP file of `chunks` (tag and data each), padded as the
/// container says.
fn riffFile(a: std.mem.Allocator, chunks: []const struct { []const u8, []const u8 }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "RIFF\x00\x00\x00\x00WEBP");
    for (chunks) |c| {
        try out.appendSlice(a, c[0]);
        var n: [4]u8 = undefined;
        std.mem.writeInt(u32, &n, @intCast(c[1].len), .little);
        try out.appendSlice(a, &n);
        try out.appendSlice(a, c[1]);
        if (c[1].len & 1 == 1) try out.append(a, 0);
    }
    std.mem.writeInt(u32, out.items[4..8], @intCast(out.items.len - 8), .little);
    return out.items;
}

/// A VP8X chunk's data: flags and the canvas size.
fn vp8x(flags: u8, w: u32, h: u32) [10]u8 {
    var d: [10]u8 = @splat(0);
    d[0] = flags;
    std.mem.writeInt(u24, d[4..7], @intCast(w - 1), .little);
    std.mem.writeInt(u24, d[7..10], @intCast(h - 1), .little);
    return d;
}

/// The 'VP8 ' chunk of a file holding just one.
fn lossyChunk(bytes: []const u8) []const u8 {
    return bytes[20..][0..std.mem.readInt(u32, bytes[16..20], .little)];
}

fn checkStill(comptime name: []const u8) !void {
    const img = try decode(testing.allocator, @embedFile("testdata/webp/" ++ name ++ ".webp"), .{});
    defer img.deinit(testing.allocator);
    const ref = try png.decode(testing.allocator, @embedFile("testdata/webp/" ++ name ++ ".png"), .{});
    defer ref.deinit(testing.allocator);
    try testing.expectEqual(ref.width, img.width);
    try testing.expectEqual(ref.height, img.height);
    try testing.expectEqualSlices(u32, ref.pixels, img.pixels);
}

test "lossless files from ffmpeg's libwebp, as ffmpeg decodes them: transforms, palettes, prefix code groups" {
    inline for (.{ "grad", "mandel", "pal2", "pal4", "pal12", "pal100" }) |name| try checkStill(name);
}

test "lossy files from libwebp, as libwebp decodes them: prediction, tokens, loop filter, fancy upsampling" {
    inline for (.{ "lossy", "lossy_odd", "lossy_text" }) |name| try checkStill(name);
    // Made by hand: a skipped 4×4 macroblock keeps the Y2 context it
    // didn't use, so the 16×16 one after it reads with its left's.
    try checkStill("skip");
}

test "a lossy file with alpha from libwebp: its ALPH chunk, filtered and compressed" {
    try checkStill("alpha");
}

fn checkAnimation(comptime name: []const u8, delays: []const u32, plays: ?u32) !void {
    var an = try decodeAnimation(testing.allocator, @embedFile("testdata/webp/" ++ name ++ ".webp"), .{});
    defer an.deinit(testing.allocator);
    try testing.expectEqual(delays.len, an.frames.len);
    try testing.expectEqual(plays, an.plays);
    inline for (0..3) |k| {
        const ref = try png.decode(testing.allocator, @embedFile(std.fmt.comptimePrint("testdata/webp/{s}_{d}.png", .{ name, k })), .{});
        defer ref.deinit(testing.allocator);
        try testing.expectEqual(ref.width, an.width);
        try testing.expectEqual(ref.height, an.height);
        try testing.expectEqual(delays[k], an.frames[k].delay_ms);
        try testing.expectEqualSlices(u32, ref.pixels, an.frames[k].pixels);
    }
}

test "animations from libwebp, frame by frame as libwebp composites them: offsets, disposal, delays, plays" {
    // 5 ms is shown as 100, as browsers do.
    try checkAnimation("anim", &.{ 80, 100, 120 }, 2);
    try checkAnimation("anim_lossless", &.{ 50, 50, 50 }, null);
    // Frames after the first blended over the one before.
    try checkAnimation("blend", &.{ 70, 70, 70 }, null);
}

test "blending: premultiplied source over, opaque replacing, transparent keeping" {
    try testing.expectEqual(@as(u32, 0xff102030), over(0xff102030, 0xffa0b0c0));
    try testing.expectEqual(@as(u32, 0x80a0b0c0), over(0, 0x80a0b0c0));
    // Half red over opaque blue: 128 + 255 * 127 / 255 alpha, blue kept at
    // 127 / 255 of itself.
    try testing.expectEqual(@as(u32, 0xff80007f), over(0x80800000, 0xff0000ff));
    // Rounded: 200 × 127 / 255 is 99.6.
    try testing.expectEqual(@as(u32, 0xff800064), over(0x80800000, 0xff0000c8));
}

test "an ALPH chunk's filters undone: raw values, each filter, first row and column predicted as the spec says" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bits = lossyChunk(@embedFile("testdata/webp/lossy_text.webp"));
    const w = 64;
    const h = 48;
    var want: [w * h]u8 = undefined;
    for (&want, 0..) |*v, i| v.* = @truncate((i % w) * 5 + (i / w) * 3 + (i * 7919 >> 6));
    for (0..4) |filter| {
        // The filter applied forward, as an encoder does.
        const alph = try a.alloc(u8, 1 + w * h);
        alph[0] = @intCast(filter << 2);
        for (0..h) |y| for (0..w) |x| {
            const i = y * w + x;
            const pred: u8 = if (filter == 0 or (x == 0 and y == 0)) 0 else if (y == 0) want[i - 1] else if (x == 0) want[i - w] else switch (filter) {
                1 => want[i - 1],
                2 => want[i - w],
                else => @intCast(std.math.clamp(@as(i16, want[i - 1]) + want[i - w] - want[i - w - 1], 0, 255)),
            };
            alph[1 + i] = want[i] -% pred;
        };
        const x = vp8x(0x10, w, h);
        const img = try decode(a, try riffFile(a, &.{ .{ "VP8X", &x }, .{ "ALPH", alph }, .{ "VP8 ", bits } }), .{});
        for (img.pixels, want) |p, v| try testing.expectEqual(v, @as(u8, @truncate(p >> 24)));
    }
}

test "an ICCP chunk's profile is applied to a lossy image" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = @embedFile("testdata/webp/lossy_text.webp");
    var pbuf: [1024]u8 = undefined;
    const prof = test_icc.adobeRgb(&pbuf);
    const x = vp8x(0x20, 64, 48);
    const img = try decode(a, try riffFile(a, &.{ .{ "VP8X", &x }, .{ "ICCP", prof }, .{ "VP8 ", lossyChunk(file) } }), .{});
    const plain = try decode(a, file, .{});
    const t = icc.Transform.init(try icc.parse(prof));
    var moved = false;
    for (img.pixels, plain.pixels) |got, p| {
        // Opaque: straight and premultiplied are the same.
        var want = [1]u32{p};
        t.mapPixels(&want);
        try testing.expectEqual(want[0], got);
        moved = moved or got != p;
    }
    try testing.expect(moved);
}

test "only the first ICCP chunk is read: a second after a broken one is ignored" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = @embedFile("testdata/webp/lossy_text.webp");
    var pbuf: [1024]u8 = undefined;
    const prof = test_icc.adobeRgb(&pbuf);
    const x = vp8x(0x20, 64, 48);
    const img = try decode(a, try riffFile(a, &.{ .{ "VP8X", &x }, .{ "ICCP", "broken" }, .{ "ICCP", prof }, .{ "VP8 ", lossyChunk(file) } }), .{});
    const plain = try decode(a, file, .{});
    try testing.expectEqualSlices(u32, plain.pixels, img.pixels);
}

test "a bitstream of another size than its canvas or frame is refused before it's decoded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = @embedFile("testdata/webp/lossy_text.webp"); // 64×48
    // The same area, other sides.
    const x = vp8x(0x00, 48, 64);
    const bytes = try riffFile(a, &.{ .{ "VP8X", &x }, .{ "VP8 ", lossyChunk(file) } });
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.Malformed, decode(failing.allocator(), bytes, .{}));
    // An animation frame whose box disagrees with its bitstream.
    var anim = try a.dupe(u8, @embedFile("testdata/webp/anim.webp"));
    const frame_w = 12 + 18 + 14 + 8 + 6; // VP8X, ANIM, the ANMF header, x and y
    anim[frame_w] -%= 1;
    var failing2: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.Malformed, decodeAnimation(failing2.allocator(), anim, .{}));
}

test "a file cut short of the RIFF size it declares is refused; bytes past it are ignored" {
    const src = @embedFile("testdata/webp/anim.webp");
    const frames_at = 12 + 18 + 14; // after VP8X and ANIM
    const first = frames_at + 8 + std.mem.readInt(u32, src[frames_at + 4 ..][0..4], .little);
    const end = first + (first - frames_at) % 2;
    try testing.expectError(error.Malformed, decodeAnimation(testing.allocator, src[0..end], .{}));
    // Past the declared end: ignored.
    const longer = try std.mem.concat(testing.allocator, u8, &.{ src, "trailing" });
    defer testing.allocator.free(longer);
    const an = try decodeAnimation(testing.allocator, longer, .{});
    an.deinit(testing.allocator);
}

test "malformed containers, frames outside the canvas, caps, truncation and byte flips" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lossy = @embedFile("testdata/webp/lossy_text.webp");
    try testing.expectError(error.Malformed, decode(a, "RIFF\x04\x00\x00\x00WEBP", .{}));
    try testing.expectError(error.Malformed, decode(a, "RIFX\x04\x00\x00\x00WEBP", .{}));
    // A RIFF size too small to hold "WEBP": not a slice ending before it starts.
    for (0..4) |n| {
        var short = try a.dupe(u8, @embedFile("testdata/webp/lossy_text.webp"));
        std.mem.writeInt(u32, short[4..8], @intCast(n), .little);
        try testing.expectError(error.Malformed, decode(a, short, .{}));
    }
    try testing.expectError(error.TooLarge, decode(a, lossy, .{ .max_pixels = 64 * 48 - 1 }));
    try testing.expectError(error.TooLarge, decode(a, @embedFile("testdata/webp/mandel.webp"), .{ .max_pixels = 100 }));
    // A canvas bigger than the cap, before anything is decoded.
    const big = vp8x(0, 1 << 24, 1 << 24);
    try testing.expectError(error.TooLarge, decode(a, try riffFile(a, &.{.{ "VP8X", &big }}), .{}));
    // A still image the size of neither its canvas.
    const off = vp8x(0, 63, 48);
    try testing.expectError(error.Malformed, decode(a, try riffFile(a, &.{ .{ "VP8X", &off }, .{ "VP8 ", lossyChunk(lossy) } }), .{}));
    // An animation frame past the canvas's right edge.
    var anim = try a.dupe(u8, @embedFile("testdata/webp/anim.webp"));
    const frame_x = 12 + 18 + 14 + 8; // VP8X, ANIM, the ANMF header
    anim[frame_x] = 10;
    try testing.expectError(error.Malformed, decodeAnimation(a, anim, .{}));
    // A second ANIM chunk after frames: malformed, not a fresh start.
    {
        const src = @embedFile("testdata/webp/anim.webp");
        const anim_at = 12 + 18; // after VP8X
        const frames_at = anim_at + 14; // after ANIM
        const first = frames_at + 8 + std.mem.readInt(u32, src[frames_at + 4 ..][0..4], .little);
        const end = first + (first - frames_at) % 2;
        const twice = try std.mem.concat(a, u8, &.{ src[0..end], src[anim_at..frames_at], src[end..] });
        std.mem.writeInt(u32, twice[4..8], @intCast(twice.len - 8), .little);
        try testing.expectError(error.Malformed, decodeAnimation(testing.allocator, twice, .{}));
    }
    // Frames together past their cap.
    try testing.expectError(error.TooLarge, decodeAnimation(a, @embedFile("testdata/webp/anim.webp"), .{ .max_total_pixels = 2000 }));
    // A lossy frame the key-frame bit says isn't one.
    var inter = try a.dupe(u8, lossy);
    inter[20] |= 1;
    try testing.expectError(error.Malformed, decode(a, inter, .{}));

    inline for (.{ "lossy_text", "alpha", "anim", "grad" }) |name| {
        const bytes = @embedFile("testdata/webp/" ++ name ++ ".webp");
        for (0..bytes.len) |n| if (decodeAnimation(testing.allocator, bytes[0..n], .{})) |an| an.deinit(testing.allocator) else |_| {};
        var prng: std.Random.DefaultPrng = .init(0x5eb9);
        const r = prng.random();
        const buf = try a.dupe(u8, bytes);
        for (0..400) |_| {
            @memcpy(buf, bytes);
            for (0..1 + r.uintLessThan(usize, 4)) |_| buf[r.uintLessThan(usize, buf.len)] ^= @as(u8, 1) << r.int(u3);
            if (decodeAnimation(testing.allocator, buf, .{ .max_pixels = 1 << 16, .max_total_pixels = 1 << 18 })) |an| an.deinit(testing.allocator) else |_| {}
        }
    }
}

/// The `n`th ANMF chunk's data in a file (a slice of it).
fn anmf(bytes: []const u8, n: usize) ![]const u8 {
    var chunks: Chunks = .{ .bytes = bytes[12..] };
    var k: usize = 0;
    while (try chunks.next()) |c| if (is(c, "ANMF")) {
        if (k == n) return c.data;
        k += 1;
    };
    return error.Malformed;
}

test "a frame that doesn't blend replaces its rectangle, transparent pixels too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try a.dupe(u8, @embedFile("testdata/webp/blend.webp"));
    const data = try anmf(bytes, 1);
    // Blending off, disposal still off.
    const flags = @constCast(&data[15]);
    try testing.expectEqual(0, flags.*);
    flags.* = 2;
    const an = try decodeAnimation(a, bytes, .{});
    const x = le24(data[0..3]) * 2;
    const y = le24(data[3..6]) * 2;
    const fw = le24(data[6..9]) + 1;
    const fh = le24(data[9..12]) + 1;
    var sub: Chunks = .{ .bytes = data[16..] };
    const img = try frame(a, null, (try sub.next()).?, null, 1 << 20, null);
    var transparent = false;
    for (0..fh) |r| {
        try testing.expectEqualSlices(u32, img.pixels[r * fw ..][0..fw], an.frames[1].pixels[(y + r) * an.width + x ..][0..fw]);
        for (img.pixels[r * fw ..][0..fw]) |p| transparent = transparent or p == 0;
    }
    try testing.expect(transparent);
}

test "delays of 10 ms or less shown as 100 ms, 11 as it is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try a.dupe(u8, @embedFile("testdata/webp/anim.webp"));
    std.mem.writeInt(u24, @constCast((try anmf(bytes, 0))[12..15]), 10, .little);
    std.mem.writeInt(u24, @constCast((try anmf(bytes, 1))[12..15]), 11, .little);
    const an = try decodeAnimation(a, bytes, .{});
    try testing.expectEqual(100, an.frames[0].delay_ms);
    try testing.expectEqual(11, an.frames[1].delay_ms);
}

test "the container: its signature, a short VP8X, an animation without frames, short alpha, bytes past the RIFF size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lossy = @embedFile("testdata/webp/lossy_text.webp");
    const rifx = try a.dupe(u8, lossy);
    rifx[3] = 'X';
    try testing.expectError(error.Malformed, decode(a, rifx, .{}));
    const x = vp8x(0, 64, 48);
    try testing.expectError(error.Malformed, decode(a, try riffFile(a, &.{ .{ "VP8X", x[0..9] }, .{ "VP8 ", lossyChunk(lossy) } }), .{}));
    const ax = vp8x(0x02, 64, 48);
    try testing.expectError(error.Malformed, decodeAnimation(a, try riffFile(a, &.{ .{ "VP8X", &ax }, .{ "ANIM", "\x00\x00\x00\x00\x00\x00" } }), .{}));
    // Raw alpha one value short.
    const fx = vp8x(0x10, 64, 48);
    const alph = try a.alloc(u8, 64 * 48);
    @memset(alph, 0);
    try testing.expectError(error.Malformed, decode(a, try riffFile(a, &.{ .{ "VP8X", &fx }, .{ "ALPH", alph }, .{ "VP8 ", lossyChunk(lossy) } }), .{}));
    // Three bytes inside the RIFF size after the frames: not a chunk, ignored.
    const anim = @embedFile("testdata/webp/anim.webp");
    const tail = try std.mem.concat(a, u8, &.{ anim, "abc" });
    std.mem.writeInt(u32, tail[4..8], @intCast(tail.len - 8), .little);
    try testing.expectEqual(3, (try decodeAnimation(a, tail, .{})).frames.len);
    // A whole chunk header whose data isn't there: malformed.
    const nine = try std.mem.concat(a, u8, &.{ anim, "ANMF\x01\x00\x00\x00" });
    std.mem.writeInt(u32, nine[4..8], @intCast(nine.len - 8), .little);
    try testing.expectError(error.Malformed, decodeAnimation(a, nine, .{}));
    // A chunk header past the RIFF size isn't the file's: ignored.
    const outside = try std.mem.concat(a, u8, &.{ anim, "ANMF\x01\x00\x00\x00" });
    try testing.expectEqual(3, (try decodeAnimation(a, outside, .{})).frames.len);
    // Bytes past the RIFF size aren't the file's: ignored.
    const past = try std.mem.concat(a, u8, &.{ lossy, "VP8Lgarbage" });
    const img = try decode(a, past, .{});
    try testing.expectEqualSlices(u32, (try decode(a, lossy, .{})).pixels, img.pixels);
}

test "out of memory at every allocation: nothing leaked or freed twice" {
    const Run = struct {
        fn f(gpa: std.mem.Allocator, bytes: []const u8) !void {
            const an = try decodeAnimation(gpa, bytes, .{});
            an.deinit(gpa);
        }
    };
    inline for (.{ "alpha", "lossy_text", "anim" }) |name| {
        try testing.checkAllAllocationFailures(testing.allocator, Run.f, .{@embedFile("testdata/webp/" ++ name ++ ".webp")});
    }
}
