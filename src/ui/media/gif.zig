// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! GIF decoding: still and animated GIFs to whole frames.
//!
//! Spec: GIF89a, https://www.w3.org/Graphics/GIF/spec-gif89a.txt; the
//! NETSCAPE2.0 loop extension; browsers' behavior where the spec says
//! nothing (the canvas starts transparent, short delays).
//!
//! A GIF is a logical screen (its size and a global color table) and
//! blocks: images, each a rectangle of palette indices LZW-compressed
//! in sub-blocks of up to 255 bytes, maybe interlaced (rows in four
//! passes); and extensions: a Graphic Control Extension before an image
//! gives its delay, its transparent index and what happens to its
//! rectangle after it's shown (disposal: left, cleared, or put back as
//! it was). Each image is drawn over what the ones before left, and the
//! result is the frame `Animation` keeps.
//!
//! Untrusted input: every length is checked; a malformed file is an
//! error, never a crash; the canvas and all frames together are capped
//! before memory is taken. Data cut short ends the image there, and a
//! file cut short keeps the frames it has, as browsers do.
// ponytail: the background color and the pixel aspect ratio are ignored
// (browsers ignore them too); plain-text extensions aren't drawn.

const std = @import("std");
const animation = @import("animation.zig");
const testing = std.testing;
const enc = @import("test_gif.zig");

/// Why a GIF couldn't be decoded.
pub const Error = error{
    /// Not a GIF, or one broken before its first frame was read: a bad
    /// header, table or code size, no frames, or a first frame with no
    /// palette. (A frame broken later ends the animation there.)
    Malformed,
    /// Bigger than the caller allows (`Options`).
    TooLarge,
} || std.mem.Allocator.Error;

/// The frames, as shown; the same type every animated format gives.
pub const Animation = animation.Animation;

/// How much `decode` takes on.
pub const Options = struct {
    /// The most pixels the canvas may have (64 Mi: 8192 × 8192).
    max_pixels: u64 = 1 << 26,
    /// The most pixels all frames, the canvas and its saved copy may have
    /// together (each is the whole canvas): 4 bytes each, so 512 MiB by
    /// default. Also the most indices all frames may decode together
    /// (each frame's own rectangle, on the canvas or not).
    max_total_pixels: u64 = 1 << 27,
};

/// What the Graphic Control Extension says of the image after it.
const Control = struct {
    delay_ms: u32 = 0,
    disposal: u3 = 0,
    transparent: ?u8 = null,
};

/// Decodes a GIF file: every frame composited over the ones before.
/// The caller frees the result with `Animation.deinit`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Animation {
    if (bytes.len < 13 or !(std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return error.Malformed;
    const w: usize = std.mem.readInt(u16, bytes[6..8], .little);
    const h: usize = std.mem.readInt(u16, bytes[8..10], .little);
    if (w == 0 or h == 0) return error.Malformed;
    // The canvas and at least one frame, checked before either is made.
    if (@as(u64, w) * h > opts.max_pixels or 2 * @as(u64, w) * h > opts.max_total_pixels) return error.TooLarge;
    var pos: usize = 13;
    var global: ?[]const u8 = null;
    if (bytes[10] & 0x80 != 0) {
        const size = 3 * (@as(usize, 2) << @intCast(bytes[10] & 7));
        if (bytes.len - pos < size) return error.Malformed;
        global = bytes[pos..][0..size];
        pos += size;
    }
    const canvas = try gpa.alloc(u32, w * h);
    defer gpa.free(canvas);
    @memset(canvas, 0);
    var saved: ?[]u32 = null;
    defer if (saved) |s| gpa.free(s);
    var frames: std.ArrayList(animation.Frame) = .empty;
    defer frames.deinit(gpa);
    errdefer for (frames.items) |f| gpa.free(f.pixels);
    var control: Control = .{};
    var plays: ?u32 = 1;
    // Indices decoded, all frames told: LZW expands each frame to its own
    // rectangle however much of it is off the canvas, so the work is
    // capped like the memory.
    var work: u64 = 0;
    blocks: while (pos < bytes.len) {
        switch (bytes[pos]) {
            0x3b => break,
            0x21 => {
                if (bytes.len - pos < 2) break;
                const label = bytes[pos + 1];
                pos += 2;
                const first = subBlock(bytes, pos) orelse break;
                if (label == 0xf9 and first.len >= 4) {
                    const cs = std.mem.readInt(u16, first[1..3], .little);
                    control = .{
                        // Browsers show 0 and 1/100 s as 1/10 s.
                        .delay_ms = if (cs <= 1) 100 else @as(u32, cs) * 10,
                        .disposal = @intCast(first[0] >> 2 & 7),
                        .transparent = if (first[0] & 1 != 0) first[3] else null,
                    };
                } else if (label == 0xff and first.len == 11 and (std.mem.eql(u8, first, "NETSCAPE2.0") or std.mem.eql(u8, first, "ANIMEXTS1.0"))) {
                    if (subBlock(bytes, pos + 1 + first.len)) |loop| if (loop.len >= 3 and loop[0] == 1) {
                        const n = std.mem.readInt(u16, loop[1..3], .little);
                        plays = if (n == 0) null else @as(u32, n) + 1;
                    };
                }
                pos = skipBlocks(bytes, pos) orelse break;
                // A Plain Text Extension is drawn (here, skipped) in place
                // of an image: the control before it was its own.
                if (label == 0x01) control = .{};
            },
            0x2c => {
                if (bytes.len - pos < 11) break;
                const d = bytes[pos + 1 ..][0..9];
                const fx: usize = std.mem.readInt(u16, d[0..2], .little);
                const fy: usize = std.mem.readInt(u16, d[2..4], .little);
                const fw: usize = std.mem.readInt(u16, d[4..6], .little);
                const fh: usize = std.mem.readInt(u16, d[6..8], .little);
                pos += 10;
                var palette = global;
                if (d[8] & 0x80 != 0) {
                    const size = 3 * (@as(usize, 2) << @intCast(d[8] & 7));
                    if (bytes.len - pos < size) break;
                    palette = bytes[pos..][0..size];
                    pos += size;
                }
                // A broken frame ends the animation; with none before it,
                // the file is broken.
                if (pos >= bytes.len) break;
                const min = bytes[pos];
                if (palette == null or min < 1 or min > 11) {
                    if (frames.items.len > 0) break;
                    return error.Malformed;
                }
                const pal = palette.?;
                pos += 1;
                // The frames, the canvas, and its saved copy for disposal 3.
                const copies = frames.items.len + 2 + @intFromBool(saved != null or control.disposal == 3);
                if (@as(u64, copies) * w * h > opts.max_total_pixels) return error.TooLarge;
                work += @as(u64, fw) * fh;
                if (work > opts.max_total_pixels) return error.TooLarge;
                if (control.disposal == 3) {
                    if (saved == null) saved = try gpa.alloc(u32, w * h);
                    @memcpy(saved.?, canvas);
                }
                var draw: Draw = .{ .canvas = canvas, .w = w, .h = h, .fx = fx, .fy = fy, .fw = fw, .fh = fh, .palette = pal, .transparent = control.transparent, .interlaced = d[8] & 0x40 != 0 };
                const end = lzw(bytes, pos, @intCast(min), &draw);
                const shown = try gpa.dupe(u32, canvas);
                frames.append(gpa, .{ .pixels = shown, .delay_ms = if (control.delay_ms == 0) 100 else control.delay_ms }) catch |err| {
                    gpa.free(shown);
                    return err;
                };
                switch (control.disposal) {
                    // Its rectangle cleared, as far as it's on the canvas.
                    2 => if (fx < w and fy < h) for (fy..@min(h, fy + fh)) |y| @memset(canvas[y * w + fx .. y * w + @min(w, fx + fw)], 0),
                    3 => @memcpy(canvas, saved.?),
                    else => {},
                }
                control = .{};
                pos = end orelse break :blocks;
            },
            else => break,
        }
    }
    if (frames.items.len == 0) return error.Malformed;
    return .{ .width = @intCast(w), .height = @intCast(h), .frames = try frames.toOwnedSlice(gpa), .plays = plays };
}

/// The data sub-block at `pos` (its length byte, then that many bytes),
/// or null if the file ends first.
fn subBlock(bytes: []const u8, pos: usize) ?[]const u8 {
    if (pos >= bytes.len) return null;
    const n = bytes[pos];
    if (bytes.len - pos - 1 < n) return null;
    return bytes[pos + 1 ..][0..n];
}

/// Past the sub-blocks from `pos` and their terminator; null at the end.
fn skipBlocks(bytes: []const u8, from: usize) ?usize {
    var pos = from;
    while (true) {
        const b = subBlock(bytes, pos) orelse return null;
        pos += 1 + b.len;
        if (b.len == 0) return pos;
    }
}

/// Puts an image's indices on the canvas as LZW gives them.
const Draw = struct {
    canvas: []u32,
    w: usize,
    h: usize,
    fx: usize,
    fy: usize,
    fw: usize,
    fh: usize,
    palette: []const u8,
    transparent: ?u8,
    interlaced: bool,
    /// Indices put so far.
    n: usize = 0,

    /// Puts the next index; false once the image is full.
    fn put(d: *Draw, index: u16) bool {
        if (d.n >= d.fw * d.fh) return false;
        const col = d.n % d.fw;
        const row = d.rowOf(d.n / d.fw);
        d.n += 1;
        const x = d.fx + col;
        const y = d.fy + row;
        if (x < d.w and y < d.h and !(d.transparent != null and d.transparent.? == index)) {
            const c = @as(usize, index) * 3;
            d.canvas[y * d.w + x] = if (c + 3 <= d.palette.len)
                0xff000000 | @as(u32, d.palette[c]) << 16 | @as(u32, d.palette[c + 1]) << 8 | d.palette[c + 2]
            else
                0xff000000;
        }
        return d.n < d.fw * d.fh;
    }

    /// The row the `r`th row of the file goes to: interlaced images send
    /// every 8th row from 0, every 8th from 4, every 4th from 2, then
    /// every 2nd from 1.
    fn rowOf(d: *const Draw, r: usize) usize {
        if (!d.interlaced) return r;
        var i = r;
        const p1 = (d.fh + 7) / 8;
        if (i < p1) return 8 * i;
        i -= p1;
        const p2 = (d.fh + 3) / 8;
        if (i < p2) return 4 + 8 * i;
        i -= p2;
        const p3 = (d.fh + 1) / 4;
        if (i < p3) return 2 + 4 * i;
        return 1 + 2 * (i - p3);
    }
};

/// Decodes an image's LZW data (sub-blocks from `start`) into `draw`.
/// Returns where the blocks end, or null if the file ends first. A bad
/// code ends the image there, as browsers do.
fn lzw(bytes: []const u8, start: usize, min: u4, draw: *Draw) ?usize {
    var prefix: [4096]u16 = undefined;
    // Literals reach 2047 at code size 11: indices past the palette.
    var suffix: [4096]u16 = undefined;
    var first: [4096]u16 = undefined;
    var len: [4096]u16 = undefined;
    const clear: u16 = @as(u16, 1) << min;
    for (0..clear) |i| {
        suffix[i] = @intCast(i);
        first[i] = @intCast(i);
        len[i] = 1;
    }
    var size: u4 = min + 1;
    var avail: u16 = clear + 2;
    var old: ?u16 = null;
    var acc: u32 = 0;
    var n: u5 = 0;
    var pos = start;
    var block: []const u8 = &.{};
    var done = false;
    var buf: [4096]u16 = undefined;
    while (true) {
        while (n < size) {
            while (block.len == 0) {
                const b = subBlock(bytes, pos) orelse return null;
                pos += 1 + b.len;
                if (b.len == 0) return pos;
                if (!done) block = b;
            }
            acc |= @as(u32, block[0]) << n;
            n += 8;
            block = block[1..];
        }
        const code: u16 = @intCast(acc & ((@as(u32, 1) << size) - 1));
        acc >>= size;
        n -= size;
        if (done) continue;
        if (code == clear) {
            size = min + 1;
            avail = clear + 2;
            old = null;
            continue;
        }
        if (code == clear + 1) {
            done = true;
            block = &.{};
            n = 0;
            continue;
        }
        const prev = old orelse {
            if (code > clear) {
                done = true;
                continue;
            }
            old = code;
            if (!draw.put(code)) done = true;
            if (avail >= @as(u16, 1) << size and size < 12) size += 1;
            continue;
        };
        if (code < avail) {
            if (avail < 4096) add(&prefix, &suffix, &first, &len, &avail, prev, first[code]);
        } else if (code == avail and avail < 4096) {
            add(&prefix, &suffix, &first, &len, &avail, prev, first[prev]);
        } else {
            done = true;
            continue;
        }
        old = code;
        // The string, last byte first.
        const l = len[code];
        var c = code;
        var i: usize = l;
        while (i > 0) {
            i -= 1;
            buf[i] = suffix[c];
            c = prefix[c];
        }
        for (buf[0..l]) |b| if (!draw.put(b)) {
            done = true;
            break;
        };
        // As giflib: grown once the next entry needs another bit (at code
        // size 1, right after the first code).
        if (avail >= @as(u16, 1) << size and size < 12) size += 1;
    }
}

fn add(prefix: *[4096]u16, suffix: *[4096]u16, first: *[4096]u16, len: *[4096]u16, avail: *u16, prev: u16, ch: u16) void {
    const a = avail.*;
    prefix[a] = prev;
    suffix[a] = ch;
    first[a] = first[prev];
    len[a] = len[prev] + 1;
    avail.* += 1;
}

const red = [3]u8{ 255, 0, 0 };
const green = [3]u8{ 0, 255, 0 };
const blue = [3]u8{ 0, 0, 255 };
const white = [3]u8{ 255, 255, 255 };

fn argb(c: [3]u8) u32 {
    return 0xff000000 | @as(u32, c[0]) << 16 | @as(u32, c[1]) << 8 | c[2];
}

fn build(o: enc.Options) ![]u8 {
    return enc.encode(testing.allocator, o);
}

test "a still image: its palette's colors where its indices say" {
    const bytes = try build(.{ .width = 3, .height = 2, .palette = &.{ red, green, blue, white }, .frames = &.{.{ .w = 3, .h = 2, .indices = &.{ 0, 1, 2, 3, 2, 1 } }} });
    defer testing.allocator.free(bytes);
    const a = try decode(testing.allocator, bytes, .{});
    defer a.deinit(testing.allocator);
    try testing.expectEqual(3, a.width);
    try testing.expectEqual(2, a.height);
    try testing.expectEqual(1, a.frames.len);
    try testing.expectEqual(1, a.plays.?);
    try testing.expectEqualSlices(u32, &.{ argb(red), argb(green), argb(blue), argb(white), argb(blue), argb(green) }, a.frames[0].pixels);
}

test "LZW: any data, every code size, the dictionary full with and without a clear" {
    var prng: std.Random.DefaultPrng = .init(236);
    const r = prng.random();
    var palette: [256][3]u8 = undefined;
    for (&palette, 0..) |*p, i| p.* = .{ @intCast(i), @intCast(255 - i), @intCast(i / 2) };
    for ([_]usize{ 2, 4, 16, 256 }) |colors| for ([_]bool{ false, true }) |deferred| for ([_][2]u16{ .{ 1, 1 }, .{ 7, 3 }, .{ 300, 120 } }) |size| {
        const n = @as(usize, size[0]) * size[1];
        const idx = try testing.allocator.alloc(u8, n);
        defer testing.allocator.free(idx);
        // Runs and noise: long runs make long strings (KwKwK), noise
        // fills the dictionary.
        var i: usize = 0;
        while (i < n) {
            const run = if (r.boolean()) r.uintAtMost(usize, 40) else 1;
            const v = r.uintLessThan(u8, @intCast(@min(colors, 255)));
            for (0..run) |_| if (i < n) {
                idx[i] = v;
                i += 1;
            };
        }
        const bytes = try build(.{ .width = size[0], .height = size[1], .palette = palette[0..colors], .frames = &.{.{ .w = size[0], .h = size[1], .indices = idx, .deferred_clear = deferred }} });
        defer testing.allocator.free(bytes);
        const a = try decode(testing.allocator, bytes, .{});
        defer a.deinit(testing.allocator);
        for (a.frames[0].pixels, idx) |p, k| try testing.expectEqual(argb(palette[k]), p);
    };
}

test "interlaced rows come out in order" {
    var idx: [5 * 11]u8 = undefined;
    for (&idx, 0..) |*v, i| v.* = @intCast(i / 5 % 4);
    const plain = try build(.{ .width = 5, .height = 11, .palette = &.{ red, green, blue, white }, .frames = &.{.{ .w = 5, .h = 11, .indices = &idx }} });
    defer testing.allocator.free(plain);
    const laced = try build(.{ .width = 5, .height = 11, .palette = &.{ red, green, blue, white }, .frames = &.{.{ .w = 5, .h = 11, .indices = &idx, .interlaced = true }} });
    defer testing.allocator.free(laced);
    const a = try decode(testing.allocator, plain, .{});
    defer a.deinit(testing.allocator);
    const b = try decode(testing.allocator, laced, .{});
    defer b.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, a.frames[0].pixels, b.frames[0].pixels);
}

test "frames drawn over each other: transparency, local palettes, disposal" {
    const t: u32 = 0; // transparent
    const R = argb(red);
    const G = argb(green);
    const B = argb(blue);
    const W = argb(white);
    const bytes = try build(.{
        .width = 3,
        .height = 3,
        .palette = &.{ red, green },
        .loops = 0,
        .frames = &.{
            // 1: red all over, left there.
            .{ .w = 3, .h = 3, .indices = &@as([9]u8, @splat(0)), .control = .{ .delay = 5 } },
            // 2: blue in the middle 2×2 (a local palette), cleared after.
            .{ .x = 1, .y = 1, .w = 2, .h = 2, .indices = &.{ 0, 0, 0, 0 }, .palette = &.{ blue, white }, .control = .{ .delay = 5, .disposal = 2 } },
            // 3: green at the top left, the rest transparent; put back after.
            .{ .w = 2, .h = 1, .indices = &.{ 1, 0 }, .control = .{ .delay = 5, .disposal = 3, .transparent = 0 } },
            // 4: white at the bottom right, over what 3 found.
            .{ .x = 2, .y = 2, .w = 1, .h = 1, .indices = &.{1}, .palette = &.{ blue, white }, .control = .{ .delay = 1 } },
        },
    });
    defer testing.allocator.free(bytes);
    const a = try decode(testing.allocator, bytes, .{});
    defer a.deinit(testing.allocator);
    try testing.expectEqual(4, a.frames.len);
    try testing.expectEqual(null, a.plays);
    try testing.expectEqualSlices(u32, &.{ R, R, R, R, R, R, R, R, R }, a.frames[0].pixels);
    try testing.expectEqualSlices(u32, &.{ R, R, R, R, B, B, R, B, B }, a.frames[1].pixels);
    try testing.expectEqualSlices(u32, &.{ G, R, R, R, t, t, R, t, t }, a.frames[2].pixels);
    try testing.expectEqualSlices(u32, &.{ R, R, R, R, t, t, R, t, W }, a.frames[3].pixels);
    try testing.expectEqual(50, a.frames[0].delay_ms);
    try testing.expectEqual(100, a.frames[3].delay_ms); // 1/100 s: shown as browsers do
}

test "loop counts: none plays once, 0 forever, n plays n + 1 times" {
    for ([_]?u16{ null, 0, 3 }, [_]?u32{ 1, null, 4 }) |loops, plays| {
        const bytes = try build(.{ .width = 1, .height = 1, .palette = &.{ red, green }, .loops = loops, .frames = &.{ .{ .w = 1, .h = 1, .indices = &.{0} }, .{ .w = 1, .h = 1, .indices = &.{1} } } });
        defer testing.allocator.free(bytes);
        const a = try decode(testing.allocator, bytes, .{});
        defer a.deinit(testing.allocator);
        try testing.expectEqual(plays, a.plays);
    }
}

test "a frame partly off the canvas is cut to it; an index past the palette is black" {
    const bytes = try build(.{ .width = 2, .height = 2, .palette = &.{ red, green }, .frames = &.{.{ .x = 1, .y = 1, .w = 2, .h = 2, .indices = &.{ 1, 1, 1, 7 }, .min_size = 3 }} });
    defer testing.allocator.free(bytes);
    const a = try decode(testing.allocator, bytes, .{});
    defer a.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0, 0, 0, argb(green) }, a.frames[0].pixels);
    const black = try build(.{ .width = 1, .height = 1, .palette = &.{ red, green }, .frames = &.{.{ .w = 1, .h = 1, .indices = &.{7}, .min_size = 3 }} });
    defer testing.allocator.free(black);
    const b = try decode(testing.allocator, black, .{});
    defer b.deinit(testing.allocator);
    try testing.expectEqual(0xff000000, b.frames[0].pixels[0]);
}

test "a frame wholly off the canvas, cleared after it's shown, changes nothing" {
    const bytes = try build(.{ .width = 2, .height = 2, .palette = &.{ red, green }, .frames = &.{
        .{ .w = 2, .h = 2, .indices = &.{ 0, 0, 0, 0 } },
        .{ .x = 5, .y = 9, .w = 2, .h = 2, .indices = &.{ 1, 1, 1, 1 }, .control = .{ .disposal = 2 } },
        .{ .w = 1, .h = 1, .indices = &.{1} },
    } });
    defer testing.allocator.free(bytes);
    const a = try decode(testing.allocator, bytes, .{});
    defer a.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, a.frames[0].pixels, a.frames[1].pixels);
    try testing.expectEqualSlices(u32, &.{ argb(green), argb(red), argb(red), argb(red) }, a.frames[2].pixels);
}

test "an animation from another encoder composites as its decoder shows it" {
    const a = try decode(testing.allocator, @embedFile("testdata/gif/anim.gif"), .{});
    defer a.deinit(testing.allocator);
    const want: []const u8 = @embedFile("testdata/gif/anim.rgba");
    try testing.expectEqual(4, a.frames.len);
    const n = @as(usize, a.width) * a.height;
    for (a.frames, 0..) |f, i| for (f.pixels, 0..) |p, k| {
        const w = want[(i * n + k) * 4 ..][0..4];
        try testing.expectEqual(@as(u32, w[3]) << 24 | @as(u32, w[0]) << 16 | @as(u32, w[1]) << 8 | w[2], p);
    };
    try testing.expectEqual(100, a.frames[0].delay_ms);
}

test "malformed files are errors; cut short, the frames read so far" {
    const al = testing.allocator;
    try testing.expectError(error.Malformed, decode(al, "", .{}));
    try testing.expectError(error.Malformed, decode(al, "GIF87a", .{}));
    try testing.expectError(error.Malformed, decode(al, "\x89PNG\r\n\x1a\n", .{}));
    const two = try build(.{ .width = 4, .height = 4, .palette = &.{ red, green }, .frames = &.{ .{ .w = 4, .h = 4, .indices = &@as([16]u8, @splat(0)) }, .{ .w = 4, .h = 4, .indices = &@as([16]u8, @splat(1)) } } });
    defer al.free(two);
    // No frames at all.
    try testing.expectError(error.Malformed, decode(al, two[0 .. 13 + 12], .{}));
    // A frame with no palette anywhere.
    const none = try build(.{ .width = 1, .height = 1, .frames = &.{.{ .w = 1, .h = 1, .indices = &.{0}, .min_size = 2 }} });
    defer al.free(none);
    try testing.expectError(error.Malformed, decode(al, none, .{}));
    // A code size past 11, or 0.
    const at = std.mem.indexOfScalar(u8, two, 0x2c).? + 10;
    const bad = try al.dupe(u8, two);
    defer al.free(bad);
    bad[at] = 12;
    try testing.expectError(error.Malformed, decode(al, bad, .{}));
    bad[at] = 0;
    try testing.expectError(error.Malformed, decode(al, bad, .{}));
    // Cut in the second frame: the first is kept.
    const cut = try decode(al, two[0 .. two.len - 6], .{});
    defer cut.deinit(al);
    try testing.expect(cut.frames.len >= 1);
    // Too large: the canvas, or all the frames together.
    try testing.expectError(error.TooLarge, decode(al, two, .{ .max_pixels = 15 }));
    try testing.expectError(error.TooLarge, decode(al, two, .{ .max_total_pixels = 31 }));
}

test "every prefix and thousands of mutations: frames or an error, never a crash" {
    const al = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(2360);
    const r = prng.random();
    var idx: [9 * 7]u8 = undefined;
    for (&idx) |*v| v.* = r.uintLessThan(u8, 4);
    const made = try build(.{ .width = 9, .height = 7, .palette = &.{ red, green, blue, white }, .loops = 2, .frames = &.{
        .{ .w = 9, .h = 7, .indices = &idx, .control = .{ .delay = 3, .transparent = 2 } },
        .{ .x = 2, .y = 1, .w = 5, .h = 5, .indices = idx[0..25], .interlaced = true, .palette = &.{ blue, red }, .control = .{ .disposal = 3 }, .min_size = 2 },
        .{ .x = 1, .y = 1, .w = 3, .h = 3, .indices = idx[0..9], .control = .{ .disposal = 2 } },
    } });
    defer al.free(made);
    const seeds = [_][]const u8{ made, @embedFile("testdata/gif/anim.gif") };
    for (seeds) |s| for (0..s.len) |n| {
        if (decode(al, s[0..n], .{})) |a| a.deinit(al) else |_| {}
    };
    var work: [2048]u8 = undefined;
    for (0..3000) |_| {
        const seed = seeds[r.uintLessThan(usize, seeds.len)];
        @memcpy(work[0..seed.len], seed);
        for (0..1 + r.uintLessThan(usize, 4)) |_| {
            const at = r.uintLessThan(usize, seed.len);
            if (r.boolean()) {
                work[at] ^= @as(u8, 1) << r.int(u3);
            } else work[at] = r.int(u8);
        }
        if (decode(al, work[0..seed.len], .{ .max_pixels = 1 << 16, .max_total_pixels = 1 << 18 })) |a| a.deinit(al) else |_| {}
    }
}

test "out of memory anywhere is an error, nothing leaked" {
    const bytes = try build(.{ .width = 3, .height = 3, .palette = &.{ red, green }, .frames = &.{
        .{ .w = 3, .h = 3, .indices = &@as([9]u8, @splat(0)) },
        .{ .x = 1, .y = 1, .w = 2, .h = 2, .indices = &.{ 1, 1, 1, 1 }, .control = .{ .disposal = 3 } },
        .{ .w = 1, .h = 1, .indices = &.{1} },
    } });
    defer testing.allocator.free(bytes);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn one(al: std.mem.Allocator, b: []const u8) !void {
            (try decode(al, b, .{})).deinit(al);
        }
    }.one, .{bytes});
}

test "fuzz: any bytes decode or fail" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) anyerror!void {
            var in: [4096]u8 = undefined;
            const n = smith.slice(&in);
            if (decode(testing.allocator, in[0..n], .{ .max_pixels = 1 << 16, .max_total_pixels = 1 << 18 })) |a| a.deinit(testing.allocator) else |_| {}
        }
    }.one, .{});
}

test "LZW at code size 1 grows its codes as giflib does" {
    var prng: std.Random.DefaultPrng = .init(2361);
    const r = prng.random();
    var idx: [211]u8 = undefined;
    var i: usize = 0;
    while (i < idx.len) {
        const v = r.uintLessThan(u8, 2);
        for (0..1 + r.uintLessThan(usize, 6)) |_| if (i < idx.len) {
            idx[i] = v;
            i += 1;
        };
    }
    const bytes = try build(.{ .width = 211, .height = 1, .palette = &.{ red, green }, .frames = &.{.{ .w = 211, .h = 1, .indices = &idx, .min_size = 1 }} });
    defer testing.allocator.free(bytes);
    const a = try decode(testing.allocator, bytes, .{});
    defer a.deinit(testing.allocator);
    for (a.frames[0].pixels, idx) |p, k| try testing.expectEqual(argb(if (k == 0) red else green), p);
}

test "a literal past 255 (code sizes 9 to 11) is black, not a palette color cut down" {
    // Code size 9: codes 10 bits wide; clear (512), literal 257, end (513).
    var data: [4]u8 = undefined;
    const codes = [_]u32{ 512, 257, 513 };
    var acc: u32 = 0;
    for (codes, 0..) |c, k| acc |= c << @intCast(10 * k);
    std.mem.writeInt(u32, &data, acc, .little);
    var canvas: [1]u32 = .{0};
    const pal = [_]u8{ 255, 0, 0, 0, 255, 0 };
    var d: Draw = .{ .canvas = &canvas, .w = 1, .h = 1, .fx = 0, .fy = 0, .fw = 1, .fh = 1, .palette = &pal, .transparent = null, .interlaced = false };
    const blocks = [_]u8{4} ++ data ++ [_]u8{0};
    _ = lzw(&blocks, 0, 9, &d);
    try testing.expectEqual(0xff000000, canvas[0]);
}

test "a broken frame after good ones keeps the good ones" {
    const al = testing.allocator;
    const two = try build(.{ .width = 2, .height = 1, .palette = &.{ red, green }, .frames = &.{ .{ .w = 2, .h = 1, .indices = &.{ 0, 1 } }, .{ .w = 2, .h = 1, .indices = &.{ 1, 1 } } } });
    defer al.free(two);
    const bad = try al.dupe(u8, two);
    defer al.free(bad);
    const second = std.mem.lastIndexOfScalar(u8, bad, 0x2c).?;
    bad[second + 10] = 0; // code size 0
    const a = try decode(al, bad, .{});
    defer a.deinit(al);
    try testing.expectEqual(1, a.frames.len);
}

test "the canvas and its saved copy count toward the memory cap" {
    // 4×4: one frame, the canvas, and a copy for disposal 3: 48 pixels.
    const bytes = try build(.{ .width = 4, .height = 4, .palette = &.{ red, green }, .frames = &.{.{ .w = 4, .h = 4, .indices = &@as([16]u8, @splat(0)), .control = .{ .disposal = 3 } }} });
    defer testing.allocator.free(bytes);
    try testing.expectError(error.TooLarge, decode(testing.allocator, bytes, .{ .max_total_pixels = 47 }));
    (try decode(testing.allocator, bytes, .{ .max_total_pixels = 48 })).deinit(testing.allocator);
}

test "review of #369: the canvas is held to the cap before it's allocated, even with no image" {
    const bytes = try build(.{ .width = 4, .height = 4, .palette = &.{ red, green }, .frames = &.{} });
    defer testing.allocator.free(bytes);
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    try testing.expectError(error.TooLarge, decode(counting.allocator(), bytes, .{ .max_total_pixels = 15 }));
    try testing.expectEqual(0, counting.allocated_bytes);
}

test "review of #369: a frame far bigger than the canvas is held to the cap before it's decoded" {
    const big = try testing.allocator.alloc(u8, 100 * 100);
    defer testing.allocator.free(big);
    @memset(big, 1);
    const bytes = try build(.{ .width = 4, .height = 4, .palette = &.{ red, green }, .frames = &.{.{ .w = 100, .h = 100, .indices = big }} });
    defer testing.allocator.free(bytes);
    try testing.expectError(error.TooLarge, decode(testing.allocator, bytes, .{ .max_total_pixels = 1000 }));
    // Within the cap, it's still cut to the canvas.
    const a = try decode(testing.allocator, bytes, .{});
    defer a.deinit(testing.allocator);
    try testing.expectEqual(argb(green), a.frames[0].pixels[15]);
}

test "review of #369: a Plain Text Extension takes the Graphic Control Extension before it" {
    const bytes = try build(.{ .width = 1, .height = 1, .palette = &.{ red, green }, .frames = &.{.{ .w = 1, .h = 1, .indices = &.{0} }} });
    defer testing.allocator.free(bytes);
    // After the header and the global palette: a GCE (transparent 0,
    // 50 ms), then a Plain Text Extension it belongs to.
    const ext = [_]u8{ 0x21, 0xf9, 4, 1, 5, 0, 0, 0 } ++ [_]u8{ 0x21, 0x01, 12 } ++ @as([12]u8, @splat(0)) ++ [_]u8{0};
    const with = try std.mem.concat(testing.allocator, u8, &.{ bytes[0..19], &ext, bytes[19..] });
    defer testing.allocator.free(with);
    const a = try decode(testing.allocator, with, .{});
    defer a.deinit(testing.allocator);
    try testing.expectEqual(100, a.frames[0].delay_ms);
    try testing.expectEqual(argb(red), a.frames[0].pixels[0]);
}
