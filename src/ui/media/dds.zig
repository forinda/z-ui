// SPDX-License-Identifier: MIT

//! DDS decoding (#970): DirectDraw Surface textures to premultiplied
//! pixels: the top mip of the first surface (a cube map's first face).
//!
//! Spec: Microsoft's DDS programming guide
//! (https://learn.microsoft.com/windows/win32/direct3ddds/dx-graphics-dds-pguide)
//! for the header (`DDS `, a 124-byte DDS_HEADER, a DDS_PIXELFORMAT,
//! then a DDS_HEADER_DXT10 when the FourCC is `DX10`), and the block
//! formats as the Khronos Data Format Specification 1.3 §19 (BC1–BC7)
//! and Direct3D 11's functional spec write them:
//!
//! - uncompressed pixels of 8, 16, 24 or 32 bits by their masks (RGB,
//!   luminance, alpha), each field scaled to 8 bits;
//! - BC1 (DXT1: two RGB565 colours and two between, or one between and
//!   transparent black), BC2 (DXT3: 4-bit alpha), BC3 (DXT5: alpha
//!   endpoints with six or four between), DXT2 and DXT4 the same with
//!   colours already premultiplied;
//! - BC4 (one channel, gray) and BC5 (two: red and green, blue 0), each
//!   unsigned or signed (−128..127 shown as 0..255);
//! - BC6H, unsigned and signed half floats in 14 modes of endpoints and
//!   deltas, tone-mapped by `tonemap.zig` (`decodeLinear` gives the
//!   floats);
//! - BC7, its eight modes, partitions, p-bits, rotations and index
//!   selection.
//!
//! A block format's image whose sides aren't a multiple of 4 is whole
//! blocks, cut to its size. Untrusted input: the header's pitch and mip
//! count are never trusted (the top mip's size comes from its width and
//! height), its size is capped before memory is taken, and a file cut
//! short keeps the blocks or rows it gave, the rest transparent. Volume
//! textures, arrays and other formats are `Unsupported`.
//!
//! ponytail: palette (P8), YUV, floating-point and 16-bit-per-channel
//! uncompressed formats `Unsupported`; arrays and volumes `Unsupported`
//! rather than their first slice.

const std = @import("std");
const png = @import("png.zig");
const tonemap = @import("tonemap.zig");
const hdr = @import("hdr.zig");

/// Why a DDS couldn't be decoded.
pub const Error = error{
    /// Not a DDS, or one whose header doesn't hold together.
    Malformed,
    /// A DDS of a kind not read: a volume, an array, another format.
    Unsupported,
    /// Bigger than the caller allows (`Options.max_pixels`).
    TooLarge,
} || std.mem.Allocator.Error;

/// A decoded image: premultiplied 0xAARRGGBB pixels, rows top first.
pub const Image = png.Image;

/// How much `decode` takes on.
pub const Options = struct {
    /// The most pixels an image may have (64 Mi: 8192 × 8192).
    max_pixels: u64 = 1 << 26,
};

/// Whether `bytes` start as a DDS: `DDS ` and a header of 124 bytes.
pub fn isDds(bytes: []const u8) bool {
    return bytes.len >= 8 and std.mem.eql(u8, bytes[0..4], "DDS ") and std.mem.readInt(u32, bytes[4..8], .little) == 124;
}

const Format = union(enum) {
    masks: Masks,
    bc1,
    bc2,
    bc3,
    bc4: bool, // signed
    bc5: bool,
    bc6h: bool,
    bc7,
};

const Masks = struct { bits: u32, r: u32, g: u32, b: u32, a: u32, gray: bool };

const Header = struct { width: u32, height: u32, format: Format, premultiplied: bool, data: []const u8 };

fn parse(bytes: []const u8) Error!Header {
    if (!isDds(bytes) or bytes.len < 128) return error.Malformed;
    const int = struct {
        fn at(b: []const u8, o: usize) u32 {
            return std.mem.readInt(u32, b[o..][0..4], .little);
        }
    }.at;
    const height = int(bytes, 12);
    const width = int(bytes, 16);
    const depth = int(bytes, 24);
    const pf_flags = int(bytes, 80);
    const fourcc = bytes[84..88];
    const caps2 = int(bytes, 112);
    if (width == 0 or height == 0) return error.Malformed;
    // DDSCAPS2_VOLUME, with more than one slice.
    if (caps2 & 0x200000 != 0 and depth > 1) return error.Unsupported;
    var data = bytes[128..];
    var premultiplied = false;
    const format: Format = if (pf_flags & 0x4 != 0) blk: { // DDPF_FOURCC
        if (std.mem.eql(u8, fourcc, "DX10")) {
            if (bytes.len < 148) return error.Malformed;
            const dxgi = int(bytes, 128);
            const dimension = int(bytes, 132);
            const array = int(bytes, 140);
            // miscFlags2's alpha mode: 2, DDS_ALPHA_MODE_PREMULTIPLIED.
            premultiplied = int(bytes, 144) & 7 == 2;
            data = bytes[148..];
            if (dimension == 4) return error.Unsupported; // 3D
            if (dimension != 2 and dimension != 3) return error.Malformed;
            // An array size of 0 is one texture (Pillow writes 0).
            if (array > 1) return error.Unsupported;
            break :blk switch (dxgi) {
                70, 71, 72 => .bc1,
                73, 74, 75 => .bc2,
                76, 77, 78 => .bc3,
                79, 80 => .{ .bc4 = false },
                81 => .{ .bc4 = true },
                82, 83 => .{ .bc5 = false },
                84 => .{ .bc5 = true },
                94, 95 => .{ .bc6h = false },
                96 => .{ .bc6h = true },
                97, 98, 99 => .bc7,
                27, 28, 29 => .{ .masks = .{ .bits = 32, .r = 0xff, .g = 0xff00, .b = 0xff0000, .a = 0xff000000, .gray = false } },
                87, 90, 91 => .{ .masks = .{ .bits = 32, .r = 0xff0000, .g = 0xff00, .b = 0xff, .a = 0xff000000, .gray = false } },
                88, 92, 93 => .{ .masks = .{ .bits = 32, .r = 0xff0000, .g = 0xff00, .b = 0xff, .a = 0, .gray = false } },
                else => return error.Unsupported,
            };
        }
        const four = [_]struct { []const u8, Format, bool }{
            .{ "DXT1", .bc1, false },
            .{ "DXT2", .bc2, true },
            .{ "DXT3", .bc2, false },
            .{ "DXT4", .bc3, true },
            .{ "DXT5", .bc3, false },
            .{ "ATI1", .{ .bc4 = false }, false },
            .{ "BC4U", .{ .bc4 = false }, false },
            .{ "BC4S", .{ .bc4 = true }, false },
            .{ "ATI2", .{ .bc5 = false }, false },
            .{ "BC5U", .{ .bc5 = false }, false },
            .{ "BC5S", .{ .bc5 = true }, false },
        };
        for (four) |f| if (std.mem.eql(u8, fourcc, f[0])) {
            premultiplied = f[2];
            break :blk f[1];
        };
        return error.Unsupported;
    } else blk: {
        // DDPF_PALETTEINDEXED8, DDPF_YUV: not read.
        if (pf_flags & (0x20 | 0x200) != 0) return error.Unsupported;
        const bits = int(bytes, 88);
        if (bits != 8 and bits != 16 and bits != 24 and bits != 32) return error.Unsupported;
        const rgb = pf_flags & 0x40 != 0;
        const gray = pf_flags & 0x20000 != 0;
        const alpha = pf_flags & (0x1 | 0x2) != 0;
        if (!rgb and !gray and !alpha) return error.Unsupported;
        var m: Masks = .{ .bits = bits, .r = 0, .g = 0, .b = 0, .a = 0, .gray = gray and !rgb };
        if (rgb or gray) m.r = fit(int(bytes, 92), bits);
        if (rgb) {
            m.g = fit(int(bytes, 96), bits);
            m.b = fit(int(bytes, 100), bits);
        }
        if (alpha) m.a = fit(int(bytes, 104), bits);
        break :blk .{ .masks = m };
    };
    return .{ .width = width, .height = height, .format = format, .premultiplied = premultiplied, .data = data };
}

/// A mask within a pixel of `bits`. One wholly past the pixel is taken
/// as written at the top of 32 bits (Pillow writes luminance masks so).
fn fit(mask: u32, bits: u32) u32 {
    const within: u32 = if (bits >= 32) 0xffffffff else (@as(u32, 1) << @intCast(bits)) - 1;
    if (mask & within == 0 and mask != 0) return (mask >> @intCast(32 - bits)) & within;
    return mask & within;
}

/// Decodes a DDS's top mip.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    const h = try parse(bytes);
    const count = @as(u64, h.width) * h.height;
    if (count > opts.max_pixels) return error.TooLarge;
    const pixels = try gpa.alloc(u32, @intCast(count));
    @memset(pixels, 0);
    const img: Image = .{ .width = h.width, .height = h.height, .pixels = pixels };
    switch (h.format) {
        .masks => |m| uncompressed(img, h.data, m, h.premultiplied),
        .bc6h => |signed| {
            var px: [16][3]f32 = undefined;
            blocks(img, h.data, 16, struct {
                fn f(s: bool, p: *[16][3]f32, b: *const [16]u8, out: *[16]u32) void {
                    bc6h(b, s, p);
                    for (out, p) |*o, c| o.* = tonemap.pixel(c[0], c[1], c[2], 1);
                }
            }.f, .{ signed, &px });
        },
        else => blocks(img, h.data, if (h.format == .bc1 or h.format == .bc4) 8 else 16, struct {
            fn f(fmt: Format, premul: bool, b: *const [16]u8, out: *[16]u32) void {
                var c: [16][4]u8 = undefined;
                switch (fmt) {
                    .bc1 => bc1(b[0..8], false, &c),
                    .bc2 => {
                        bc1(b[8..16], true, &c);
                        for (&c, 0..) |*p, i| p[3] = @as(u8, @truncate(b[i / 2] >> @intCast(4 * (i % 2)))) & 0xf;
                        for (&c) |*p| p[3] *= 17;
                    },
                    .bc3 => {
                        bc1(b[8..16], true, &c);
                        var a: [16]u8 = undefined;
                        bc4(b[0..8], false, &a);
                        for (&c, a) |*p, v| p[3] = v;
                    },
                    .bc4 => |s| {
                        var a: [16]u8 = undefined;
                        bc4(b[0..8], s, &a);
                        for (&c, a) |*p, v| p.* = .{ v, v, v, 255 };
                    },
                    .bc5 => |s| {
                        var r: [16]u8 = undefined;
                        var g: [16]u8 = undefined;
                        bc4(b[0..8], s, &r);
                        bc4(b[8..16], s, &g);
                        for (&c, r, g) |*p, x, y| p.* = .{ x, y, if (s) 128 else 0, 255 };
                    },
                    .bc7 => bc7(b, &c),
                    .masks, .bc6h => unreachable,
                }
                for (out, c) |*o, p| o.* = if (premul) pack(p) else premultiply(p);
            }
        }.f, .{ h.format, h.premultiplied }),
    }
    return img;
}

/// Decodes a BC6H DDS's top mip to linear light; other kinds are
/// `Unsupported` (their values aren't light).
pub fn decodeLinear(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!hdr.Linear {
    const h = try parse(bytes);
    if (h.format != .bc6h) return error.Unsupported;
    const count = @as(u64, h.width) * h.height;
    if (count > opts.max_pixels) return error.TooLarge;
    const rgb = try gpa.alloc(f32, @intCast(count * 3));
    @memset(rgb, 0);
    const bw = (h.width + 3) / 4;
    const bh = (h.height + 3) / 4;
    var px: [16][3]f32 = undefined;
    for (0..bh) |by| for (0..bw) |bx| {
        const at = (by * bw + bx) * 16;
        if (at + 16 > h.data.len) return .{ .width = h.width, .height = h.height, .rgb = rgb };
        bc6h(h.data[at..][0..16], h.format.bc6h, &px);
        for (0..16) |i| {
            const x = bx * 4 + i % 4;
            const y = by * 4 + i / 4;
            if (x >= h.width or y >= h.height) continue;
            @memcpy(rgb[(y * h.width + x) * 3 ..][0..3], &px[i]);
        }
    };
    return .{ .width = h.width, .height = h.height, .rgb = rgb };
}

/// Each whole block of the data through `f` into the image, cut to its
/// size; blocks the data lacks left transparent.
fn blocks(img: Image, data: []const u8, size: usize, comptime f: anytype, args: anytype) void {
    const bw = (img.width + 3) / 4;
    const bh = (img.height + 3) / 4;
    var block: [16]u8 = undefined;
    var out: [16]u32 = undefined;
    for (0..bh) |by| for (0..bw) |bx| {
        const at = (by * bw + bx) * size;
        if (at + size > data.len) return;
        @memcpy(block[0..size], data[at..][0..size]);
        @call(.auto, f, args ++ .{ &block, &out });
        for (0..16) |i| {
            const x = bx * 4 + i % 4;
            const y = by * 4 + i / 4;
            if (x < img.width and y < img.height) img.pixels[y * img.width + x] = out[i];
        }
    };
}

fn uncompressed(img: Image, data: []const u8, m: Masks, premultiplied: bool) void {
    const bpp = m.bits / 8;
    const pitch = @as(usize, img.width) * bpp;
    for (0..img.height) |y| {
        if ((y + 1) * pitch > data.len) return;
        for (0..img.width) |x| {
            var v: u32 = 0;
            for (0..bpp) |k| v |= @as(u32, data[y * pitch + x * bpp + k]) << @intCast(8 * k);
            const r = field(v, m.r);
            const p: [4]u8 = if (m.gray) .{ r, r, r, 255 } else .{ r, field(v, m.g), field(v, m.b), 255 };
            const px: [4]u8 = .{ p[0], p[1], p[2], if (m.a != 0) field(v, m.a) else 255 };
            img.pixels[y * img.width + x] = if (premultiplied) pack(px) else premultiply(px);
        }
    }
}

/// A mask's field of `v`, scaled to 8 bits (rounded).
fn field(v: u32, mask: u32) u8 {
    if (mask == 0) return 0;
    const shift: u5 = @intCast(@ctz(mask));
    const top = mask >> shift;
    const n = (v & mask) >> shift;
    if (top == 0xff) return @intCast(n);
    return @intCast((@as(u64, n) * 255 + top / 2) / top);
}

/// Colours stored premultiplied, each held to its alpha (a file may not).
fn pack(p: [4]u8) u32 {
    const a = p[3];
    return @as(u32, a) << 24 | @as(u32, @min(p[0], a)) << 16 | @as(u32, @min(p[1], a)) << 8 | @min(p[2], a);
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

// --- BC1 to BC5 -------------------------------------------------------

/// A BC1 colour block; `four` (BC2, BC3) always four colours.
fn bc1(b: *const [8]u8, four: bool, out: *[16][4]u8) void {
    const c0 = std.mem.readInt(u16, b[0..2], .little);
    const c1 = std.mem.readInt(u16, b[2..4], .little);
    var p: [4][4]u16 = undefined;
    p[0] = rgb565(c0);
    p[1] = rgb565(c1);
    if (c0 > c1 or four) {
        for (0..3) |c| {
            p[2][c] = (2 * p[0][c] + p[1][c]) / 3;
            p[3][c] = (p[0][c] + 2 * p[1][c]) / 3;
        }
        p[2][3] = 255;
        p[3][3] = 255;
    } else {
        for (0..3) |c| p[2][c] = (p[0][c] + p[1][c]) / 2;
        p[2][3] = 255;
        p[3] = .{ 0, 0, 0, 0 };
    }
    const idx = std.mem.readInt(u32, b[4..8], .little);
    for (out, 0..) |*o, i| {
        const q = p[(idx >> @intCast(2 * i)) & 3];
        o.* = .{ @intCast(q[0]), @intCast(q[1]), @intCast(q[2]), @intCast(q[3]) };
    }
}

fn rgb565(v: u16) [4]u16 {
    const r = (v >> 11) & 31;
    const g = (v >> 5) & 63;
    const b = v & 31;
    return .{ r << 3 | r >> 2, g << 2 | g >> 4, b << 3 | b >> 2, 255 };
}

/// A BC4 channel block (BC3's alpha, BC5's halves); signed values shown
/// 128 up, those between rounded down (as Pillow; −128 and −127 both
/// −1 to D3D, 0 and 1 here).
fn bc4(b: *const [8]u8, signed: bool, out: *[16]u8) void {
    var a: [8]i32 = undefined;
    a[0] = if (signed) @as(i8, @bitCast(b[0])) else b[0];
    a[1] = if (signed) @as(i8, @bitCast(b[1])) else b[1];
    if (a[0] > a[1]) {
        for (1..7) |k| a[k + 1] = @divFloor(@as(i32, @intCast(7 - k)) * a[0] + @as(i32, @intCast(k)) * a[1], 7);
    } else {
        for (1..5) |k| a[k + 1] = @divFloor(@as(i32, @intCast(5 - k)) * a[0] + @as(i32, @intCast(k)) * a[1], 5);
        a[6] = if (signed) -128 else 0;
        a[7] = if (signed) 127 else 255;
    }
    var idx: u64 = 0;
    for (0..6) |k| idx |= @as(u64, b[2 + k]) << @intCast(8 * k);
    for (out, 0..) |*o, i| {
        const v = a[@intCast((idx >> @intCast(3 * i)) & 7)];
        o.* = @intCast(if (signed) v + 128 else v);
    }
}

// --- BC7 --------------------------------------------------------------

const Bits = struct {
    v: u128,
    fn take(r: *Bits, n: u32) u32 {
        if (n == 0) return 0;
        const x: u32 = @intCast(r.v & ((@as(u128, 1) << @intCast(n)) - 1));
        r.v >>= @intCast(n);
        return x;
    }
};

/// The 2-subset partitions, a bit a pixel: set is subset 1.
const partitions2 = [64]u16{
    0xcccc, 0x8888, 0xeeee, 0xecc8, 0xc880, 0xfeec, 0xfec8, 0xec80,
    0xc800, 0xffec, 0xfe80, 0xe800, 0xffe8, 0xff00, 0xfff0, 0xf000,
    0xf710, 0x008e, 0x7100, 0x08ce, 0x008c, 0x7310, 0x3100, 0x8cce,
    0x088c, 0x3110, 0x6666, 0x366c, 0x17e8, 0x0ff0, 0x718e, 0x399c,
    0xaaaa, 0xf0f0, 0x5a5a, 0x33cc, 0x3c3c, 0x55aa, 0x9696, 0xa55a,
    0x73ce, 0x13c8, 0x324c, 0x3bdc, 0x6996, 0xc33c, 0x9966, 0x0660,
    0x0272, 0x04e4, 0x4e40, 0x2720, 0xc936, 0x936c, 0x39c6, 0x639c,
    0x9336, 0x9cc6, 0x817e, 0xe718, 0xccf0, 0x0fcc, 0x7744, 0xee22,
};

/// The 3-subset partitions, two bits a pixel.
const partitions3 = [64]u32{
    0xaa685050, 0x6a5a5040, 0x5a5a4200, 0x5450a0a8, 0xa5a50000, 0xa0a05050, 0x5555a0a0, 0x5a5a5050,
    0xaa550000, 0xaa555500, 0xaaaa5500, 0x90909090, 0x94949494, 0xa4a4a4a4, 0xa9a59450, 0x2a0a4250,
    0xa5945040, 0x0a425054, 0xa5a5a500, 0x55a0a0a0, 0xa8a85454, 0x6a6a4040, 0xa4a45000, 0x1a1a0500,
    0x0050a4a4, 0xaaa59090, 0x14696914, 0x69691400, 0xa08585a0, 0xaa821414, 0x50a4a450, 0x6a5a0200,
    0xa9a58000, 0x5090a0a8, 0xa8a09050, 0x24242424, 0x00aa5500, 0x24924924, 0x24499224, 0x50a50a50,
    0x500aa550, 0xaaaa4444, 0x66660000, 0xa5a0a5a0, 0x50a050a0, 0x69286928, 0x44aaaa44, 0x66666600,
    0xaa444444, 0x54a854a8, 0x95809580, 0x96969600, 0xa85454a8, 0x80959580, 0xaa141414, 0x96960000,
    0xaaaa1414, 0xa05050a0, 0xa0a5a5a0, 0x96000000, 0x40804080, 0xa9a8a9a8, 0xaaaaaa44, 0x2a4a5254,
};

const anchor2 = [64]u8{
    15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15,
    15, 2,  8,  2,  2,  8,  8,  15, 2,  8,  2,  2,  8,  8,  2,  2,
    15, 15, 6,  8,  2,  8,  15, 15, 2,  8,  2,  2,  2,  15, 15, 6,
    6,  2,  6,  8,  15, 15, 2,  2,  15, 15, 15, 15, 15, 2,  2,  15,
};

const anchor3a = [64]u8{
    3, 3,  15, 15, 8, 3,  15, 15, 8,  8,  6,  6,  6,  5,  3,  3,
    3, 3,  8,  15, 3, 3,  6,  10, 5,  8,  8,  6,  8,  5,  15, 15,
    8, 15, 3,  5,  6, 10, 8,  15, 15, 3,  15, 5,  15, 15, 15, 15,
    3, 15, 5,  5,  5, 8,  5,  10, 5,  10, 8,  13, 15, 12, 3,  3,
};

const anchor3b = [64]u8{
    15, 8, 8,  3,  15, 15, 3,  8,  15, 15, 15, 15, 15, 15, 15, 8,
    15, 8, 15, 3,  15, 8,  15, 8,  3,  15, 6,  10, 15, 15, 10, 8,
    15, 3, 15, 10, 10, 8,  9,  10, 6,  15, 8,  15, 3,  6,  6,  8,
    15, 3, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 3,  15, 15, 8,
};

const weights = [3][]const u8{
    &.{ 0, 21, 43, 64 },
    &.{ 0, 9, 18, 27, 37, 46, 55, 64 },
    &.{ 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 },
};

fn weight(bits: u32, i: u32) u32 {
    return weights[bits - 2][i];
}

fn mix(a: u32, b: u32, w: u32) u8 {
    return @intCast(((64 - w) * a + w * b + 32) >> 6);
}

const Mode7 = struct { ns: u32, pb: u32, rb: u32, isb: u32, cb: u32, ab: u32, epb: bool, spb: bool, ib: u32, ib2: u32 };

const bc7_modes = [8]Mode7{
    .{ .ns = 3, .pb = 4, .rb = 0, .isb = 0, .cb = 4, .ab = 0, .epb = true, .spb = false, .ib = 3, .ib2 = 0 },
    .{ .ns = 2, .pb = 6, .rb = 0, .isb = 0, .cb = 6, .ab = 0, .epb = false, .spb = true, .ib = 3, .ib2 = 0 },
    .{ .ns = 3, .pb = 6, .rb = 0, .isb = 0, .cb = 5, .ab = 0, .epb = false, .spb = false, .ib = 2, .ib2 = 0 },
    .{ .ns = 2, .pb = 6, .rb = 0, .isb = 0, .cb = 7, .ab = 0, .epb = true, .spb = false, .ib = 2, .ib2 = 0 },
    .{ .ns = 1, .pb = 0, .rb = 2, .isb = 1, .cb = 5, .ab = 6, .epb = false, .spb = false, .ib = 2, .ib2 = 3 },
    .{ .ns = 1, .pb = 0, .rb = 2, .isb = 0, .cb = 7, .ab = 8, .epb = false, .spb = false, .ib = 2, .ib2 = 2 },
    .{ .ns = 1, .pb = 0, .rb = 0, .isb = 0, .cb = 7, .ab = 7, .epb = true, .spb = false, .ib = 4, .ib2 = 0 },
    .{ .ns = 2, .pb = 6, .rb = 0, .isb = 0, .cb = 5, .ab = 5, .epb = true, .spb = false, .ib = 2, .ib2 = 0 },
};

/// Which subset pixel `i` is in, and the subsets' anchor pixels.
fn subsetOf(ns: u32, part: u32, i: u32) u32 {
    return switch (ns) {
        1 => 0,
        2 => (partitions2[part] >> @intCast(i)) & 1,
        else => (partitions3[part] >> @intCast(2 * i)) & 3,
    };
}

fn isAnchor(ns: u32, part: u32, i: u32) bool {
    if (i == 0) return true;
    if (ns == 2) return i == anchor2[part];
    if (ns == 3) return i == anchor3a[part] or i == anchor3b[part];
    return false;
}

fn bc7(b: *const [16]u8, out: *[16][4]u8) void {
    if (b[0] == 0) { // no mode: reserved, transparent black
        out.* = @splat(.{ 0, 0, 0, 0 });
        return;
    }
    const mode: u32 = @ctz(b[0]);
    const m = bc7_modes[mode];
    var r: Bits = .{ .v = std.mem.readInt(u128, b, .little) };
    _ = r.take(mode + 1);
    const part = r.take(m.pb);
    const rot = r.take(m.rb);
    const isel = r.take(m.isb);
    var ep: [6][4]u32 = undefined;
    const n = 2 * m.ns;
    for (0..3) |c| for (0..n) |e| {
        ep[e][c] = r.take(m.cb);
    };
    for (0..n) |e| ep[e][3] = r.take(m.ab);
    var p: [6]u32 = @splat(0);
    if (m.epb) {
        for (0..n) |e| p[e] = r.take(1);
    } else if (m.spb) {
        for (0..m.ns) |s| {
            const v = r.take(1);
            p[2 * s] = v;
            p[2 * s + 1] = v;
        }
    }
    const has_p = m.epb or m.spb;
    for (0..n) |e| for (0..4) |c| {
        var bits = if (c < 3) m.cb else m.ab;
        if (bits == 0) {
            ep[e][c] = 255;
            continue;
        }
        var v = ep[e][c];
        if (has_p) {
            v = v << 1 | p[e];
            bits += 1;
        }
        ep[e][c] = (v << @intCast(8 - bits)) | (v >> @intCast(2 * bits - 8));
    };
    var idx: [16]u32 = undefined;
    var idx2: [16]u32 = undefined;
    for (0..16) |i| idx[i] = r.take(m.ib - @intFromBool(isAnchor(m.ns, part, @intCast(i))));
    if (m.ib2 > 0) for (0..16) |i| {
        idx2[i] = r.take(m.ib2 - @intFromBool(i == 0));
    };
    for (out, 0..) |*o, i| {
        const s = subsetOf(m.ns, part, @intCast(i));
        const e0 = ep[2 * s];
        const e1 = ep[2 * s + 1];
        var cw: u32 = undefined;
        var aw: u32 = undefined;
        if (m.ib2 == 0) {
            cw = weight(m.ib, idx[i]);
            aw = cw;
        } else if (isel == 0) {
            cw = weight(m.ib, idx[i]);
            aw = weight(m.ib2, idx2[i]);
        } else {
            cw = weight(m.ib2, idx2[i]);
            aw = weight(m.ib, idx[i]);
        }
        var px: [4]u8 = .{ mix(e0[0], e1[0], cw), mix(e0[1], e1[1], cw), mix(e0[2], e1[2], cw), mix(e0[3], e1[3], aw) };
        if (rot > 0) std.mem.swap(u8, &px[3], &px[rot - 1]);
        o.* = px;
    }
}

// --- BC6H -------------------------------------------------------------

/// A BC6H field: the endpoints w, x, y, z of red, green, blue, and the
/// partition `d`.
const Field = enum(u4) { rw, gw, bw, rx, gx, bx, ry, gy, by, rz, gz, bz, d };

const Mode6 = struct {
    code: u5,
    code_bits: u3,
    prec: u5,
    delta: [3]u5,
    transformed: bool,
    two: bool,
    layout: []const u8,
};

/// The modes in Direct3D's order: their mode bits, precision, deltas,
/// and their fields in the order stored after the mode bits ("rw9:0"
/// bits 0 to 9, "rw10:11" bit 11 then bit 10).
const bc6_modes = [14]Mode6{
    .{ .code = 0, .code_bits = 2, .prec = 10, .delta = .{ 5, 5, 5 }, .transformed = true, .two = true, .layout = "gy4 by4 bz4 rw9:0 gw9:0 bw9:0 rx4:0 gz4 gy3:0 gx4:0 bz0 gz3:0 bx4:0 bz1 by3:0 ry4:0 bz2 rz4:0 bz3 d4:0" },
    .{ .code = 1, .code_bits = 2, .prec = 7, .delta = .{ 6, 6, 6 }, .transformed = true, .two = true, .layout = "gy5 gz4 gz5 rw6:0 bz0 bz1 by4 gw6:0 by5 bz2 gy4 bw6:0 bz3 bz5 bz4 rx5:0 gy3:0 gx5:0 gz3:0 bx5:0 by3:0 ry5:0 rz5:0 d4:0" },
    .{ .code = 2, .code_bits = 5, .prec = 11, .delta = .{ 5, 4, 4 }, .transformed = true, .two = true, .layout = "rw9:0 gw9:0 bw9:0 rx4:0 rw10 gy3:0 gx3:0 gw10 bz0 gz3:0 bx3:0 bw10 bz1 by3:0 ry4:0 bz2 rz4:0 bz3 d4:0" },
    .{ .code = 6, .code_bits = 5, .prec = 11, .delta = .{ 4, 5, 4 }, .transformed = true, .two = true, .layout = "rw9:0 gw9:0 bw9:0 rx3:0 rw10 gz4 gy3:0 gx4:0 gw10 gz3:0 bx3:0 bw10 bz1 by3:0 ry3:0 bz0 bz2 rz3:0 gy4 bz3 d4:0" },
    .{ .code = 10, .code_bits = 5, .prec = 11, .delta = .{ 4, 4, 5 }, .transformed = true, .two = true, .layout = "rw9:0 gw9:0 bw9:0 rx3:0 rw10 by4 gy3:0 gx3:0 gw10 bz0 gz3:0 bx4:0 bw10 by3:0 ry3:0 bz1 bz2 rz3:0 bz4 bz3 d4:0" },
    .{ .code = 14, .code_bits = 5, .prec = 9, .delta = .{ 5, 5, 5 }, .transformed = true, .two = true, .layout = "rw8:0 by4 gw8:0 gy4 bw8:0 bz4 rx4:0 gz4 gy3:0 gx4:0 bz0 gz3:0 bx4:0 bz1 by3:0 ry4:0 bz2 rz4:0 bz3 d4:0" },
    .{ .code = 18, .code_bits = 5, .prec = 8, .delta = .{ 6, 5, 5 }, .transformed = true, .two = true, .layout = "rw7:0 gz4 by4 gw7:0 bz2 gy4 bw7:0 bz3 bz4 rx5:0 gy3:0 gx4:0 bz0 gz3:0 bx4:0 bz1 by3:0 ry5:0 rz5:0 d4:0" },
    .{ .code = 22, .code_bits = 5, .prec = 8, .delta = .{ 5, 6, 5 }, .transformed = true, .two = true, .layout = "rw7:0 bz0 by4 gw7:0 gy5 gy4 bw7:0 gz5 bz4 rx4:0 gz4 gy3:0 gx5:0 gz3:0 bx4:0 bz1 by3:0 ry4:0 bz2 rz4:0 bz3 d4:0" },
    .{ .code = 26, .code_bits = 5, .prec = 8, .delta = .{ 5, 5, 6 }, .transformed = true, .two = true, .layout = "rw7:0 bz1 by4 gw7:0 by5 gy4 bw7:0 bz5 bz4 rx4:0 gz4 gy3:0 gx4:0 bz0 gz3:0 bx5:0 by3:0 ry4:0 bz2 rz4:0 bz3 d4:0" },
    .{ .code = 30, .code_bits = 5, .prec = 6, .delta = .{ 6, 6, 6 }, .transformed = false, .two = true, .layout = "rw5:0 gz4 bz0 bz1 by4 gw5:0 gy5 by5 bz2 gy4 bw5:0 gz5 bz3 bz5 bz4 rx5:0 gy3:0 gx5:0 gz3:0 bx5:0 by3:0 ry5:0 rz5:0 d4:0" },
    .{ .code = 3, .code_bits = 5, .prec = 10, .delta = .{ 10, 10, 10 }, .transformed = false, .two = false, .layout = "rw9:0 gw9:0 bw9:0 rx9:0 gx9:0 bx9:0" },
    .{ .code = 7, .code_bits = 5, .prec = 11, .delta = .{ 9, 9, 9 }, .transformed = true, .two = false, .layout = "rw9:0 gw9:0 bw9:0 rx8:0 rw10 gx8:0 gw10 bx8:0 bw10" },
    .{ .code = 11, .code_bits = 5, .prec = 12, .delta = .{ 8, 8, 8 }, .transformed = true, .two = false, .layout = "rw9:0 gw9:0 bw9:0 rx7:0 rw10:11 gx7:0 gw10:11 bx7:0 bw10:11" },
    .{ .code = 15, .code_bits = 5, .prec = 16, .delta = .{ 4, 4, 4 }, .transformed = true, .two = false, .layout = "rw9:0 gw9:0 bw9:0 rx3:0 rw10:15 gx3:0 gw10:15 bx3:0 bw10:15" },
};

const Step = struct { field: Field, bit: u4 };

/// A mode's layout as one step a bit, checked at compile time: every
/// field's bits each once, and the header 82 bits (65 for one region).
fn steps(comptime m: Mode6) []const Step {
    comptime {
        @setEvalBranchQuota(20000);
        var out: []const Step = &.{};
        var it = std.mem.tokenizeScalar(u8, m.layout, ' ');
        while (it.next()) |tok| {
            const name = tok[0..2];
            const f: Field = if (name[0] == 'd') .d else @field(Field, name);
            const nums = if (name[0] == 'd') tok[1..] else tok[2..];
            if (std.mem.indexOfScalar(u8, nums, ':')) |colon| {
                const a = std.fmt.parseInt(u4, nums[0..colon], 10) catch unreachable;
                const b = std.fmt.parseInt(u4, nums[colon + 1 ..], 10) catch unreachable;
                var k: i32 = b;
                while (true) {
                    out = out ++ [_]Step{.{ .field = f, .bit = @intCast(k) }};
                    if (k == a) break;
                    k += if (a > b) 1 else -1;
                }
            } else out = out ++ [_]Step{.{ .field = f, .bit = std.fmt.parseInt(u4, nums, 10) catch unreachable }};
        }
        const header: usize = if (m.two) 82 else 65;
        if (out.len + m.code_bits != header) @compileError("BC6H layout length");
        // Each field's bits once, as many as its precision.
        for (std.enums.values(Field)) |f| {
            const want: u32 = switch (f) {
                .rw, .gw, .bw => m.prec,
                .rx, .ry, .rz => if (f != .rx and !m.two) 0 else m.delta[0],
                .gx, .gy, .gz => if (f != .gx and !m.two) 0 else m.delta[1],
                .bx, .by, .bz => if (f != .bx and !m.two) 0 else m.delta[2],
                .d => if (m.two) 5 else 0,
            };
            var seen: u32 = 0;
            for (out) |s| if (s.field == f) {
                if (seen & (1 << s.bit) != 0) @compileError("BC6H bit twice");
                seen |= 1 << s.bit;
            };
            if (seen != (1 << want) - 1) @compileError("BC6H field bits");
        }
        const final = out[0..].*;
        return &final;
    }
}

fn signExtend(v: i32, bits: u5) i32 {
    const shift: u5 = @intCast(32 - @as(u32, bits));
    return (v << shift) >> shift;
}

fn unquantize(v: i32, prec: u5, signed: bool) i32 {
    if (!signed) {
        if (prec >= 15) return v;
        if (v == 0) return 0;
        if (v == (@as(i32, 1) << prec) - 1) return 0xffff;
        return ((v << 16) + 0x8000) >> prec;
    }
    if (prec >= 16) return v;
    const neg = v < 0;
    const a = if (neg) -v else v;
    const u: i32 = if (a == 0) 0 else if (a >= (@as(i32, 1) << (prec - 1)) - 1) 0x7fff else ((a << 15) + 0x4000) >> (prec - 1);
    return if (neg) -u else u;
}

/// A half float's bits from an interpolated value (D3D's finish).
fn finish(v: i32, signed: bool) f32 {
    const bits: u16 = if (!signed)
        @intCast((v * 31) >> 6)
    else if (v < 0)
        0x8000 | @as(u16, @intCast(((-v) * 31) >> 5))
    else
        @intCast((v * 31) >> 5);
    return @floatCast(@as(f16, @bitCast(bits)));
}

fn bc6h(b: *const [16]u8, signed: bool, out: *[16][3]f32) void {
    const low2 = b[0] & 3;
    const code: u5 = if (low2 < 2) @intCast(low2) else @intCast(b[0] & 31);
    inline for (bc6_modes) |m| {
        if (m.code == code) return bc6hMode(m, b, signed, out);
    }
    out.* = @splat(.{ 0, 0, 0 }); // reserved modes
}

fn bc6hMode(comptime m: Mode6, b: *const [16]u8, signed: bool, out: *[16][3]f32) void {
    const layout = comptime steps(m);
    var r: Bits = .{ .v = std.mem.readInt(u128, b, .little) };
    _ = r.take(m.code_bits);
    var f: [13]i32 = @splat(0);
    inline for (layout) |s| f[@backingInt(s.field)] |= @as(i32, @intCast(r.take(1))) << s.bit;
    // Endpoints: w, x, y, z; rgb.
    var e: [4][3]i32 = .{
        .{ f[@backingInt(Field.rw)], f[@backingInt(Field.gw)], f[@backingInt(Field.bw)] },
        .{ f[@backingInt(Field.rx)], f[@backingInt(Field.gx)], f[@backingInt(Field.bx)] },
        .{ f[@backingInt(Field.ry)], f[@backingInt(Field.gy)], f[@backingInt(Field.by)] },
        .{ f[@backingInt(Field.rz)], f[@backingInt(Field.gz)], f[@backingInt(Field.bz)] },
    };
    const n: usize = if (m.two) 4 else 2;
    const mask: i32 = (@as(i32, 1) << m.prec) - 1;
    for (0..3) |c| {
        if (signed) e[0][c] = signExtend(e[0][c], m.prec);
        for (1..n) |k| {
            if (m.transformed) {
                e[k][c] = (e[0][c] + signExtend(e[k][c], m.delta[c])) & mask;
                if (signed) e[k][c] = signExtend(e[k][c], m.prec);
            } else if (signed) e[k][c] = signExtend(e[k][c], m.prec);
        }
        for (0..n) |k| e[k][c] = unquantize(e[k][c], m.prec, signed);
    }
    const part: u32 = @intCast(f[@backingInt(Field.d)]);
    const ib: u32 = if (m.two) 3 else 4;
    for (out, 0..) |*o, i| {
        const s: usize = if (m.two) (partitions2[part] >> @intCast(i)) & 1 else 0;
        const anchor = i == 0 or (m.two and i == anchor2[part]);
        const w: i32 = @intCast(weight(ib, r.take(ib - @intFromBool(anchor))));
        for (0..3) |c| o[c] = finish((e[2 * s][c] * (64 - w) + e[2 * s + 1][c] * w + 32) >> 6, signed);
    }
}

// --- Tests --------------------------------------------------------------

const testing = std.testing;

fn expectPillow(comptime name: []const u8) !void {
    const file = @embedFile("testdata/dds/" ++ name ++ ".dds");
    const want = @embedFile("testdata/dds/" ++ name ++ ".rgba");
    const img = try decode(testing.allocator, file, .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(want.len / 4, img.pixels.len);
    for (img.pixels, 0..) |p, i| {
        const w = want[4 * i ..][0..4];
        const got = premultiply(.{ w[0], w[1], w[2], w[3] });
        if (got != p) {
            std.debug.print("{s}: pixel {d} ({d}, {d}) want {x} got {x}\n", .{ name, i, i % img.width, i / img.width, got, p });
            return error.TestExpectedEqual;
        }
    }
}

test "dds (#970): uncompressed, BC1, BC2, BC3, BC4, BC5 and BC7 decode as Pillow decodes them, a cube map its first face" {
    try expectPillow("rgba");
    try expectPillow("rgb");
    try expectPillow("l");
    try expectPillow("la");
    try expectPillow("dxt1");
    try expectPillow("dxt3");
    try expectPillow("dxt5");
    try expectPillow("bc4");
    try expectPillow("bc5");
    try expectPillow("bc5s");
    try expectPillow("bc7");
    try expectPillow("bc7odd");
    try expectPillow("cube");
}

test "dds (#970): BC6H's floats clamped to 0..1 are Pillow's 8-bit values; signed, where Pillow keeps to the spec" {
    inline for (.{ "bc6h", "bc6hs" }) |name| {
        const file = @embedFile("testdata/dds/" ++ name ++ ".dds");
        const want = @embedFile("testdata/dds/" ++ name ++ ".rgba");
        const signed = comptime std.mem.endsWith(u8, name, "s");
        const l = try decodeLinear(testing.allocator, file, .{});
        defer l.deinit(testing.allocator);
        var checked: usize = 0;
        for (0..l.rgb.len / 3) |i| {
            const blk = file[148 + ((i / 64 / 4) * 16 + i % 64 / 4) * 16 ..][0..16];
            // Pillow leaves a signed mode's transformed endpoints
            // unextended; D3D and DirectXTex extend them (the test
            // below). Its untransformed and 16-bit modes are compared.
            if (signed) {
                const low2 = blk[0] & 3;
                const code = if (low2 < 2) low2 else blk[0] & 31;
                if (code != 3 and code != 15 and code != 30) continue;
            }
            checked += 1;
            for (0..3) |c| {
                const v = l.rgb[3 * i + c];
                const clamped: f32 = if (v > 1) 255 else if (v > 0) v * 255 else 0;
                const w: f32 = @floatFromInt(want[4 * i + c]);
                if (@abs(clamped - w) > 1) {
                    std.debug.print("{s}: pixel {d} channel {d} want {d} got {d}\n", .{ name, i, c, w, v });
                    return error.TestExpectedEqual;
                }
            }
        }
        try testing.expect(checked >= 100);
        const img = try decode(testing.allocator, file, .{});
        img.deinit(testing.allocator);
    }
}

test "dds (#970): a signed BC6H delta below its endpoint is negative, sign-extended after the add as D3D says" {
    // Mode 12 (code 7: 11-bit endpoints, 9-bit deltas): w 0, red's delta
    // all ones (−1); pixel 0 index 0, pixel 1 index 15 (all of x).
    const v: u128 = 7 | (@as(u128, 0x1ff) << 35) | (@as(u128, 15) << 68);
    var b: [16]u8 = undefined;
    std.mem.writeInt(u128, &b, v, .little);
    var px: [16][3]f32 = undefined;
    bc6h(&b, true, &px);
    try testing.expectEqual(@as(f32, 0), px[0][0]);
    try testing.expect(px[1][0] < 0 and px[1][0] > -1e-4);
    // Unsigned, the same bits are a bright red.
    bc6h(&b, false, &px);
    try testing.expect(px[1][0] > 1);
}

test "dds (#970): a lying pitch and mip count change nothing; volumes, arrays and other formats Unsupported; a cut file keeps its blocks" {
    const gpa = testing.allocator;
    const dxt1 = @embedFile("testdata/dds/dxt1.dds");
    {
        var f = dxt1.*;
        std.mem.writeInt(u32, f[20..24], 0xffffffff, .little); // pitch
        std.mem.writeInt(u32, f[28..32], 99, .little); // mips
        const a = try decode(gpa, &f, .{});
        defer a.deinit(gpa);
        const b = try decode(gpa, dxt1, .{});
        defer b.deinit(gpa);
        try testing.expectEqualSlices(u32, b.pixels, a.pixels);
    }
    {
        var f = dxt1.*;
        std.mem.writeInt(u32, f[112..116], 0x200000, .little); // volume
        std.mem.writeInt(u32, f[24..28], 4, .little);
        try testing.expectError(error.Unsupported, decode(gpa, &f, .{}));
    }
    const odd = @embedFile("testdata/dds/bc7odd.dds");
    {
        var f = odd.*;
        std.mem.writeInt(u32, f[140..144], 2, .little); // an array
        try testing.expectError(error.Unsupported, decode(gpa, &f, .{}));
        std.mem.writeInt(u32, f[140..144], 1, .little);
        std.mem.writeInt(u32, f[132..136], 4, .little); // 3D
        try testing.expectError(error.Unsupported, decode(gpa, &f, .{}));
        std.mem.writeInt(u32, f[132..136], 3, .little);
        std.mem.writeInt(u32, f[128..132], 10, .little); // R16G16B16A16_FLOAT
        try testing.expectError(error.Unsupported, decode(gpa, &f, .{}));
    }
    {
        var f = dxt1.*;
        @memcpy(f[84..88], "ABCD");
        try testing.expectError(error.Unsupported, decode(gpa, &f, .{}));
        std.mem.writeInt(u32, f[12..16], 0, .little);
        try testing.expectError(error.Malformed, decode(gpa, &f, .{}));
    }
    try testing.expectError(error.TooLarge, decode(gpa, dxt1, .{ .max_pixels = 90 }));
    {
        // The first row of blocks only: the rest transparent.
        const full = try decode(gpa, dxt1, .{});
        defer full.deinit(gpa);
        const cut = try decode(gpa, dxt1[0 .. 128 + 4 * 8], .{});
        defer cut.deinit(gpa);
        try testing.expectEqualSlices(u32, full.pixels[0 .. 13 * 4], cut.pixels[0 .. 13 * 4]);
        for (cut.pixels[13 * 4 ..]) |p| try testing.expectEqual(@as(u32, 0), p);
    }
    try testing.expect(isDds(dxt1) and !isDds("DDS \x7c\x00\x00\x01") and !isDds("DDS"));
}

test "dds (#970): every prefix and byte flips decode or fail, never panic; out of memory leaks nothing" {
    const gpa = testing.allocator;
    inline for (.{ "dxt5", "bc6h", "bc7odd", "la", "bc5s" }) |name| {
        const file = @embedFile("testdata/dds/" ++ name ++ ".dds");
        for (0..file.len) |n| {
            if (decode(gpa, file[0..n], .{})) |img| img.deinit(gpa) else |_| {}
        }
        var copy = file.*;
        var prng: std.Random.DefaultPrng = .init(970);
        for (0..1500) |_| {
            const i = prng.random().uintLessThan(usize, copy.len);
            const old = copy[i];
            copy[i] ^= @as(u8, 1) << prng.random().int(u3);
            if (decode(gpa, &copy, .{ .max_pixels = 1 << 16 })) |img| img.deinit(gpa) else |_| {}
            if (decodeLinear(gpa, &copy, .{ .max_pixels = 1 << 16 })) |l| l.deinit(gpa) else |_| {}
            copy[i] = old;
        }
        try testing.checkAllAllocationFailures(gpa, struct {
            fn f(a: std.mem.Allocator, b: []const u8) !void {
                const img = try decode(a, b, .{});
                img.deinit(a);
            }
        }.f, .{file});
    }
}

test "dds (#970): equal endpoints: BC1's third mode (index 3 transparent), BC4's six-value mode (indices 6 and 7 the ends)" {
    var c: [16][4]u8 = undefined;
    // c0 = c1 = pure red; every index 3.
    bc1(&.{ 0x00, 0xf8, 0x00, 0xf8, 0xff, 0xff, 0xff, 0xff }, false, &c);
    for (c) |p| try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, p);
    // In BC2 and BC3 the same block is four opaque colours.
    bc1(&.{ 0x00, 0xf8, 0x00, 0xf8, 0xff, 0xff, 0xff, 0xff }, true, &c);
    for (c) |p| try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, p);
    var a: [16]u8 = undefined;
    // a0 = a1 = 100; pixel 0 index 7, pixel 1 index 6.
    bc4(&.{ 100, 100, 0b00110111, 0, 0, 0, 0, 0 }, false, &a);
    try testing.expectEqual(@as(u8, 255), a[0]);
    try testing.expectEqual(@as(u8, 0), a[1]);
    bc4(&.{ 100, 100, 0b00110111, 0, 0, 0, 0, 0 }, true, &a);
    try testing.expectEqual(@as(u8, 255), a[0]);
    try testing.expectEqual(@as(u8, 0), a[1]);
}

test "dds (#970 review): a DX10 file's premultiplied alpha mode is kept as stored, a straight one multiplied" {
    const gpa = testing.allocator;
    var f: [152]u8 = @splat(0);
    @memcpy(f[0..4], "DDS ");
    std.mem.writeInt(u32, f[4..8], 124, .little);
    std.mem.writeInt(u32, f[12..16], 1, .little); // height
    std.mem.writeInt(u32, f[16..20], 1, .little); // width
    std.mem.writeInt(u32, f[76..80], 32, .little);
    std.mem.writeInt(u32, f[80..84], 4, .little); // DDPF_FOURCC
    @memcpy(f[84..88], "DX10");
    std.mem.writeInt(u32, f[128..132], 28, .little); // R8G8B8A8_UNORM
    std.mem.writeInt(u32, f[132..136], 3, .little); // 2D
    std.mem.writeInt(u32, f[140..144], 1, .little);
    @memcpy(f[148..152], &[_]u8{ 64, 0, 0, 128 });
    {
        const img = try decode(gpa, &f, .{});
        defer img.deinit(gpa);
        try testing.expectEqual(@as(u32, 0x80200000), img.pixels[0]);
    }
    std.mem.writeInt(u32, f[144..148], 2, .little); // DDS_ALPHA_MODE_PREMULTIPLIED
    const img = try decode(gpa, &f, .{});
    defer img.deinit(gpa);
    try testing.expectEqual(@as(u32, 0x80400000), img.pixels[0]);
    // A colour past its alpha held to it.
    @memcpy(f[148..152], &[_]u8{ 200, 0, 0, 128 });
    const held = try decode(gpa, &f, .{});
    defer held.deinit(gpa);
    try testing.expectEqual(@as(u32, 0x80800000), held.pixels[0]);
}
