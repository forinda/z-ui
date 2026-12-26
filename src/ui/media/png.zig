// SPDX-License-Identifier: MIT

//! PNG decoding: any PNG file to premultiplied pixels.
//!
//! Spec: PNG (Third Edition), https://www.w3.org/TR/png-3/
//!
//! A PNG is an 8-byte signature and chunks (length, type, data, CRC-32).
//! IHDR says the size and how pixels are stored: grayscale, RGB, a
//! palette index (PLTE holds the colors, tRNS their alpha), gray or RGB
//! with alpha, at 1 to 16 bits a sample. IDAT chunks together are one
//! zlib stream (`inflate`) of rows, each led by a filter byte saying how
//! it was predicted from the pixels left of and above it. Interlaced
//! images (Adam7) store seven smaller images, a coarse one first. tRNS
//! can also name one gray or RGB color as transparent. iCCP holds an ICC
//! profile (zlib-compressed) the colors are in; without one, gAMA gives
//! the samples' gamma when they aren't sRGB.
//!
//! Untrusted input: every length and value is checked; a malformed file
//! is an error, never a crash, and the image size is capped before any
//! pixel memory is taken.
// ponytail: colors are taken as sRGB unless an iCCP profile `icc` reads
// or gAMA says otherwise; cHRM and cICP are not applied (sRGB output
// only). 16-bit samples are rounded to 8 (through 12 bits for a gamma or
// a profile). APNG (#964): `decodeAnimation` composites its frames;
// `decode` gives the default image.

const std = @import("std");
const inflate = @import("inflate.zig");
const icc = @import("icc.zig");
const srgb = @import("../render/color.zig");
const Bitmap = @import("../render/Bitmap.zig");
const Animation = @import("animation.zig").Animation;
const Frame = @import("animation.zig").Frame;

/// Why a PNG couldn't be decoded.
pub const Error = error{
    /// Not a PNG, or one broken: a bad chunk, CRC, header, palette,
    /// filter or stream.
    Malformed,
    /// Valid, but uses what this decoder doesn't (an unknown critical
    /// chunk, a zlib dictionary).
    Unsupported,
    /// Bigger than the caller allows (`Options.max_pixels`).
    TooLarge,
} || std.mem.Allocator.Error;

/// A decoded image, pixels in Bitmap layout: premultiplied 0xAARRGGBB,
/// rows `width` apart.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []u32,

    /// Frees the pixels.
    pub fn deinit(img: Image, gpa: std.mem.Allocator) void {
        gpa.free(img.pixels);
    }

    /// The pixels as a Bitmap sharing the same memory.
    pub fn bitmap(img: Image) Bitmap {
        return .{ .pixels = img.pixels, .width = @intCast(img.width), .height = @intCast(img.height), .stride = img.width };
    }
};

/// How much `decode` takes on.
pub const Options = struct {
    /// The most pixels an image may have (64 Mi: 8192 × 8192).
    max_pixels: u64 = 1 << 26,
};

/// The bytes every PNG starts with.
pub const signature = "\x89PNG\r\n\x1a\n";

/// How samples are stored (IHDR's color type).
const Kind = enum(u8) { gray = 0, rgb = 2, indexed = 3, gray_alpha = 4, rgba = 6 };

const Header = struct {
    width: u32,
    height: u32,
    depth: u5,
    kind: Kind,
    interlaced: bool,

    fn channels(h: Header) u3 {
        return switch (h.kind) {
            .gray, .indexed => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }

    /// Bytes of one row `w` pixels wide, its filter byte left out (one
    /// that fits: the whole image's were checked, `fits`).
    fn rowBytes(h: Header, w: usize) usize {
        return h.fits(w).?;
    }

    /// Bytes of one row `w` pixels wide, if `usize` holds them (no bit
    /// count past it on the way: a 32-bit target holds less).
    fn fits(h: Header, w: usize) ?usize {
        if (h.depth >= 8) return std.math.mul(usize, w, @as(usize, h.channels()) * (h.depth / 8)) catch null;
        const per = 8 / @as(usize, h.depth); // one channel below 8 bits
        return w / per + @intFromBool(w % per != 0);
    }

    /// The bits a sample has.
    fn sampleMask(h: Header) u16 {
        return @intCast((@as(u32, 1) << h.depth) - 1);
    }

    /// Bytes to the pixel to the left, for the filters (at least 1).
    fn pixelBytes(h: Header) usize {
        return @max(1, @as(usize, h.channels()) * h.depth / 8);
    }
};

/// The seven Adam7 passes: where each starts and its steps.
const passes = [7][4]u8{ .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 }, .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 } };

/// A pass's size: how many columns and rows of the image it holds.
fn passSize(p: [4]u8, w: usize, h: usize) [2]usize {
    const pw = if (w > p[0]) (w - p[0] + p[2] - 1) / p[2] else 0;
    const ph = if (h > p[1]) (h - p[1] + p[3] - 1) / p[3] else 0;
    return .{ pw, ph };
}

/// An APNG frame's control (fcTL): its place on the canvas, delay and
/// what happens around it.
const Control = struct {
    width: u32,
    height: u32,
    x: u32,
    y: u32,
    delay_ms: u32,
    /// After it shows: 0 left, 1 cleared, 2 put back as it was.
    dispose: u8,
    /// 0 replaces the region, 1 goes over it.
    blend: u8,
};

/// A frame of an APNG: its control and its zlib stream (IDAT's for the
/// default image when that is the first frame, else its fdATs').
const FrameData = struct { control: Control, stream: std.ArrayList(u8) = .empty };

/// What the chunks say, before any pixels.
const Parsed = struct {
    header: Header,
    palette: [256][4]u8 = undefined,
    palette_len: usize = 0,
    // tRNS for gray and RGB: the one color that is transparent.
    key: ?[3]u16 = null,
    gamma: ?u32 = null,
    is_srgb: bool = false,
    // iCCP's profile, inflated: the first chunk's, if it reads.
    profile: ?[]u8 = null,
    idat: std.ArrayList(u8) = .empty,
    /// acTL's frame count and plays (0 forever), when it came before
    /// IDAT; later, the file is a still image.
    animation: ?struct { frames: u32, plays: u32 } = null,
    frames: std.ArrayList(FrameData) = .empty,
    /// Whether the default image (IDAT) is the animation's first frame.
    default_is_frame: bool = false,

    fn deinit(p: *Parsed, gpa: std.mem.Allocator) void {
        if (p.profile) |b| gpa.free(b);
        p.idat.deinit(gpa);
        for (p.frames.items) |*f| f.stream.deinit(gpa);
        p.frames.deinit(gpa);
    }
};

/// Reads every chunk, checking each, up to IEND.
/// `animated` off: APNG's chunks passed over unread, so a broken
/// animation never stands in the default image's way.
fn parse(gpa: std.mem.Allocator, bytes: []const u8, opts: Options, animated: bool) Error!Parsed {
    if (bytes.len < signature.len or !std.mem.eql(u8, bytes[0..signature.len], signature)) return error.Malformed;
    var p: Parsed = .{ .header = undefined };
    var have_header = false;
    errdefer p.deinit(gpa);
    // PNG allows one iCCP; later ones aren't inflated again (each could
    // inflate a megabyte only to fail its checksum).
    var iccp_seen = false;
    var seen_idat = false;
    var actl_seen = false;
    // APNG's sequence numbers: fcTL and fdAT, 0, 1, 2... in order.
    var seq: u32 = 0;

    var pos: usize = signature.len;
    while (true) {
        if (bytes.len - pos < 12) return error.Malformed;
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        if (len > bytes.len - pos - 12) return error.Malformed;
        const kind = bytes[pos + 4 ..][0..4];
        const data = bytes[pos + 8 ..][0..len];
        const crc = std.mem.readInt(u32, bytes[pos + 8 + len ..][0..4], .big);
        if (crc != std.hash.Crc32.hash(bytes[pos + 4 .. pos + 8 + len])) return error.Malformed;
        pos += 12 + len;

        const is = struct {
            fn f(k: *const [4]u8, name: *const [4]u8) bool {
                return std.mem.eql(u8, k, name);
            }
        }.f;
        if (!have_header) {
            if (!is(kind, "IHDR")) return error.Malformed;
            p.header = try readHeader(data, opts);
            have_header = true;
            continue;
        }
        const h = p.header;
        if (is(kind, "IHDR")) return error.Malformed;
        if (is(kind, "IEND")) break;
        if (is(kind, "IDAT")) {
            if (!seen_idat and p.animation != null and p.frames.items.len == 1) p.default_is_frame = true;
            seen_idat = true;
            try p.idat.appendSlice(gpa, data);
        } else if (is(kind, "PLTE")) {
            if (seen_idat or p.palette_len != 0 or len % 3 != 0 or len == 0 or len / 3 > 256) return error.Malformed;
            if (h.kind == .gray or h.kind == .gray_alpha) return error.Malformed;
            p.palette_len = len / 3;
            for (0..p.palette_len) |k| p.palette[k] = .{ data[3 * k], data[3 * k + 1], data[3 * k + 2], 255 };
        } else if (is(kind, "tRNS")) {
            switch (h.kind) {
                .indexed => {
                    if (p.palette_len == 0 or len > p.palette_len) return error.Malformed;
                    for (data, 0..) |a, k| p.palette[k][3] = a;
                },
                // Below 16 bits only the low bits count (PNG §11.3.2.1).
                .gray => {
                    if (len != 2) return error.Malformed;
                    const g = std.mem.readInt(u16, data[0..2], .big) & h.sampleMask();
                    p.key = .{ g, g, g };
                },
                .rgb => {
                    if (len != 6) return error.Malformed;
                    const m = h.sampleMask();
                    p.key = .{ std.mem.readInt(u16, data[0..2], .big) & m, std.mem.readInt(u16, data[2..4], .big) & m, std.mem.readInt(u16, data[4..6], .big) & m };
                },
                // Alpha already: tRNS isn't allowed.
                else => return error.Malformed,
            }
        } else if (is(kind, "gAMA")) {
            if (len != 4) return error.Malformed;
            p.gamma = std.mem.readInt(u32, data[0..4], .big);
        } else if (is(kind, "sRGB")) {
            p.is_srgb = true;
        } else if (is(kind, "iCCP")) {
            // A name of 1 to 79 bytes, NUL, method 0, a zlib stream; one
            // that doesn't read is ignored (gAMA and sRGB then apply).
            if (!iccp_seen) p.profile = try iccProfile(gpa, data);
            iccp_seen = true;
        } else if (!animated and (is(kind, "acTL") or is(kind, "fcTL") or is(kind, "fdAT"))) {
            // A still decode: the animation isn't read.
        } else if (is(kind, "acTL")) {
            if (actl_seen) return error.Malformed;
            actl_seen = true;
            if (len != 8) return error.Malformed;
            const frames = std.mem.readInt(u32, data[0..4], .big);
            if (frames == 0) return error.Malformed;
            // After IDAT the file is a still image (APNG §4.1).
            if (!seen_idat) p.animation = .{ .frames = frames, .plays = std.mem.readInt(u32, data[4..8], .big) };
        } else if (is(kind, "fcTL") and p.animation != null) {
            if (len != 26 or std.mem.readInt(u32, data[0..4], .big) != seq) return error.Malformed;
            seq +%= 1;
            const c = try control(data, h);
            // The default image as the first frame covers the canvas.
            if (!seen_idat and (c.x != 0 or c.y != 0 or c.width != h.width or c.height != h.height)) return error.Malformed;
            try p.frames.append(gpa, .{ .control = c });
        } else if (is(kind, "fdAT") and p.animation != null) {
            if (len < 4 or std.mem.readInt(u32, data[0..4], .big) != seq) return error.Malformed;
            seq +%= 1;
            if (!seen_idat or p.frames.items.len == 0 or (p.frames.items.len == 1 and p.default_is_frame)) return error.Malformed;
            try p.frames.items[p.frames.items.len - 1].stream.appendSlice(gpa, data[4..]);
        } else if (kind[0] & 0x20 == 0) {
            return error.Unsupported; // an unknown critical chunk
        }
    }
    if (!have_header) return error.Malformed;
    if (p.header.kind == .indexed and p.palette_len == 0) return error.Malformed;
    if (p.animation) |a| {
        if (p.frames.items.len != a.frames) return error.Malformed; // a count lying against the chunks
        for (p.frames.items, 0..) |f, k| if (f.stream.items.len == 0 and !(k == 0 and p.default_is_frame)) return error.Malformed;
    }
    return p;
}

/// An fcTL chunk's data, checked against the canvas.
fn control(data: []const u8, h: Header) Error!Control {
    const r = struct {
        fn u(d: []const u8, at: usize) u32 {
            return std.mem.readInt(u32, d[at..][0..4], .big);
        }
    }.u;
    const c: Control = .{
        .width = r(data, 4),
        .height = r(data, 8),
        .x = r(data, 12),
        .y = r(data, 16),
        .delay_ms = delayOf(std.mem.readInt(u16, data[20..22], .big), std.mem.readInt(u16, data[22..24], .big)),
        .dispose = data[24],
        .blend = data[25],
    };
    if (c.width == 0 or c.height == 0 or c.dispose > 2 or c.blend > 1) return error.Malformed;
    if (@as(u64, c.x) + c.width > h.width or @as(u64, c.y) + c.height > h.height) return error.Malformed;
    return c;
}

/// A delay of `num`/`den` seconds (a denominator of 0 is 100) in ms;
/// 10 ms or less shown as 100 ms, as browsers do.
fn delayOf(num: u16, den: u16) u32 {
    const d: u32 = if (den == 0) 100 else den;
    const ms: u32 = (@as(u32, num) * 1000 + d / 2) / d;
    return if (ms <= 10) 100 else ms;
}

/// Decodes a PNG file: its default image (an APNG's too). The caller
/// frees the result with `Image.deinit`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    var p = try parse(gpa, bytes, opts, false);
    defer p.deinit(gpa);
    const h = p.header;
    var col: Colour = undefined;
    col.init(&p);
    return .{ .width = h.width, .height = h.height, .pixels = try pixelsOf(gpa, &p, &col, h.width, h.height, p.idat.items) };
}

/// How much `decodeAnimation` takes on.
pub const AnimationOptions = struct {
    /// The most pixels the canvas may have (64 Mi: 8192 × 8192).
    max_pixels: u64 = 1 << 26,
    /// The most pixels all frames and the working canvases together may
    /// have.
    max_total_pixels: u64 = 1 << 27,
};

/// Decodes an APNG's animation (#964): each frame composited over the
/// canvas (blend source or over, then disposed: left, cleared or put
/// back), the default image left out when it isn't a frame. A PNG
/// that isn't animated gives its image as the one frame.
pub fn decodeAnimation(gpa: std.mem.Allocator, bytes: []const u8, opts: AnimationOptions) Error!Animation {
    var p = try parse(gpa, bytes, .{ .max_pixels = opts.max_pixels }, true);
    defer p.deinit(gpa);
    const h = p.header;
    // Checked: the caps may allow sizes memory can't count.
    const area = std.math.mul(usize, h.width, h.height) catch return error.TooLarge;
    var col: Colour = undefined;
    col.init(&p);
    const anim = p.animation orelse {
        // A still image's one frame counts against all of it too.
        if (area > opts.max_total_pixels) return error.TooLarge;
        const frames = try gpa.alloc(Frame, 1);
        errdefer gpa.free(frames);
        frames[0] = .{ .pixels = try pixelsOf(gpa, &p, &col, h.width, h.height, p.idat.items), .delay_ms = 0 };
        return .{ .width = h.width, .height = h.height, .frames = frames };
    };
    // Every frame a canvas, and the canvas and what one disposal puts
    // back; a frame at least `min_frame_cost`, so tiny ones count too.
    const cost = std.math.mul(u64, @as(u64, p.frames.items.len) + 2, @max(area, min_frame_cost)) catch return error.TooLarge;
    if (cost > opts.max_total_pixels) return error.TooLarge;
    const canvas = try gpa.alloc(u32, area);
    defer gpa.free(canvas);
    @memset(canvas, 0);
    const saved = try gpa.alloc(u32, area);
    defer gpa.free(saved);
    var out: std.ArrayList(Frame) = try .initCapacity(gpa, p.frames.items.len);
    errdefer {
        for (out.items) |f| gpa.free(f.pixels);
        out.deinit(gpa);
    }
    for (p.frames.items, 0..) |f, k| {
        const c = f.control;
        const stream = if (k == 0 and p.default_is_frame) p.idat.items else f.stream.items;
        // A first frame's "previous" is the empty canvas (APNG §4.2):
        // putting it back clears.
        const dispose = c.dispose;
        {
            // The frame's own pixels freed before the canvas is copied:
            // the budget counts the canvas, what's saved and the frames.
            const pix = try pixelsOf(gpa, &p, &col, c.width, c.height, stream);
            defer gpa.free(pix);
            if (dispose == 2) for (0..c.height) |y| {
                const at = (c.y + y) * h.width + c.x;
                @memcpy(saved[at..][0..c.width], canvas[at..][0..c.width]);
            };
            for (0..c.height) |y| {
                const row = canvas[(c.y + y) * h.width + c.x ..][0..c.width];
                const src = pix[y * c.width ..][0..c.width];
                if (c.blend == 0) {
                    @memcpy(row, src);
                } else for (row, src) |*d, s| {
                    d.* = over(s, d.*);
                }
            }
        }
        out.appendAssumeCapacity(.{ .pixels = try gpa.dupe(u32, canvas), .delay_ms = c.delay_ms });
        for (0..c.height) |y| {
            const at = (c.y + y) * h.width + c.x;
            switch (dispose) {
                1 => @memset(canvas[at..][0..c.width], 0),
                2 => @memcpy(canvas[at..][0..c.width], saved[at..][0..c.width]),
                else => {},
            }
        }
    }
    return .{ .width = h.width, .height = h.height, .frames = try out.toOwnedSlice(gpa), .plays = if (anim.plays == 0) null else anim.plays };
}

/// What a frame costs at least against `max_total_pixels`: its work
/// (an inflate, a copy) beside its pixels.
const min_frame_cost = 4096;

/// Premultiplied `s` over `d`.
fn over(s: u32, d: u32) u32 {
    const ia: u32 = 255 - (s >> 24);
    var o: u32 = 0;
    inline for ([_]u5{ 0, 8, 16, 24 }) |k| {
        const c = (s >> k & 0xff) + ((d >> k & 0xff) * ia + 127) / 255;
        o |= @as(u32, @min(c, 255)) << k;
    }
    return o;
}

/// What the colour chunks make of samples: worked out once a file, its
/// frames sharing it.
const Colour = struct {
    xf: ?icc.Transform,
    profiled: bool,
    palette: [256][4]u8,
    levels: [256]u8,
    levels16: ?[4096]u8,

    fn init(c: *Colour, p: *const Parsed) void {
        const h = p.header;
        // A profile for the image's color space wins over sRGB and gAMA
        // (PNG §4.3's order: cICP, iCCP, sRGB, gAMA).
        c.xf = xf: {
            const pr = icc.parse(p.profile orelse break :xf null) catch break :xf null;
            const gray = h.kind == .gray or h.kind == .gray_alpha;
            if (pr.gray != gray) break :xf null;
            break :xf icc.Transform.init(pr);
        };
        c.profiled = if (c.xf) |*t| !t.identity else false;
        c.palette = p.palette;
        if (c.profiled) for (c.palette[0..p.palette_len]) |*e| {
            const o = c.xf.?.map8(e[0..3].*);
            e.* = .{ o[0], o[1], o[2], e[3] };
        };
        const gamma_used = if (p.is_srgb or c.xf != null) null else p.gamma;
        c.levels = gammaTable(gamma_used);
        // 16-bit samples get their gamma before they're cut to 8 bits
        // (dark linear ones would all be 0).
        c.levels16 = if (h.depth == 16) gammaTable16(gamma_used) else null;
    }
};

/// The pixels of a `w` × `h` image in zlib stream `stream`, as the
/// header, palette and colour chunks say.
fn pixelsOf(gpa: std.mem.Allocator, p: *const Parsed, col: *const Colour, width: u32, height: u32, stream: []const u8) Error![]u32 {
    const h = p.header;
    // The rows, filter bytes and all: exactly this long.
    const w: usize = width;
    const ht: usize = height;
    // Checked: a caller may allow sizes memory can't count.
    const total = struct {
        fn f(hd: Header, cols: usize, rows: usize) ?usize {
            const row = hd.fits(cols) orelse return null;
            return std.math.mul(usize, rows, std.math.add(usize, row, 1) catch return null) catch null;
        }
    }.f;
    var raw_len: usize = 0;
    if (h.interlaced) {
        for (passes) |ps| {
            const sz = passSize(ps, w, ht);
            if (sz[0] > 0) raw_len = std.math.add(usize, raw_len, total(h, sz[0], sz[1]) orelse return error.TooLarge) catch return error.TooLarge;
        }
    } else raw_len = total(h, w, ht) orelse return error.TooLarge;
    const raw = inflate.zlib(gpa, stream, raw_len) catch |e| return switch (e) {
        error.TooLarge, error.Truncated => error.Malformed,
        error.Malformed => error.Malformed,
        error.Unsupported => error.Unsupported,
        error.OutOfMemory => error.OutOfMemory,
    };
    defer gpa.free(raw);
    if (raw.len != raw_len) return error.Malformed;

    const pixels = try gpa.alloc(u32, std.math.mul(usize, w, ht) catch return error.TooLarge);
    errdefer gpa.free(pixels);
    const ctx: Convert = .{
        .h = h,
        .palette = col.palette[0..p.palette_len],
        .key = p.key,
        .levels = &col.levels,
        .levels16 = if (col.levels16) |*t| t else null,
        .icc = if (col.profiled) &col.xf.? else null,
    };
    var at: usize = 0;
    if (h.interlaced) {
        for (passes) |ps| {
            const sz = passSize(ps, w, ht);
            if (sz[0] == 0 or sz[1] == 0) continue;
            const n = sz[1] * (1 + h.rowBytes(sz[0]));
            try unfilter(h, raw[at..][0..n], sz[0], sz[1]);
            for (0..sz[1]) |py| {
                const row = raw[at + py * (1 + h.rowBytes(sz[0])) + 1 ..][0..h.rowBytes(sz[0])];
                for (0..sz[0]) |px| {
                    const x = ps[0] + px * ps[2];
                    const y = ps[1] + py * ps[3];
                    pixels[y * w + x] = try ctx.pixel(row, px);
                }
            }
            at += n;
        }
    } else {
        try unfilter(h, raw, w, ht);
        for (0..ht) |y| {
            const row = raw[y * (1 + h.rowBytes(w)) + 1 ..][0..h.rowBytes(w)];
            for (0..w) |x| pixels[y * w + x] = try ctx.pixel(row, x);
        }
    }
    return pixels;
}

/// The profile in iCCP chunk `data`, inflated (at most
/// `icc.max_profile`), or null when it doesn't read.
fn iccProfile(gpa: std.mem.Allocator, data: []const u8) error{OutOfMemory}!?[]u8 {
    const name = std.mem.indexOfScalar(u8, data[0..@min(data.len, 80)], 0) orelse return null;
    if (name == 0 or data.len < name + 2 or data[name + 1] != 0) return null;
    return inflate.zlib(gpa, data[name + 2 ..], icc.max_profile) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn readHeader(data: []const u8, opts: Options) Error!Header {
    if (data.len != 13) return error.Malformed;
    const width = std.mem.readInt(u32, data[0..4], .big);
    const height = std.mem.readInt(u32, data[4..8], .big);
    if (width == 0 or height == 0 or width >= 1 << 31 or height >= 1 << 31) return error.Malformed;
    if (@as(u64, width) * height > opts.max_pixels) return error.TooLarge;
    const depth = data[8];
    const kind = std.enums.fromInt(Kind, data[9]) orelse return error.Malformed;
    const ok = switch (kind) {
        .gray => depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16,
        .indexed => depth == 1 or depth == 2 or depth == 4 or depth == 8,
        .rgb, .gray_alpha, .rgba => depth == 8 or depth == 16,
    };
    if (!ok) return error.Malformed;
    if (data[10] != 0 or data[11] != 0 or data[12] > 1) return error.Malformed; // compression, filter, interlace methods
    return .{ .width = width, .height = height, .depth = @intCast(depth), .kind = kind, .interlaced = data[12] == 1 };
}

/// Undoes each row's filter in place (PNG §7.3, §9): `rows` is `height`
/// rows of a filter byte and `rowBytes(width)` bytes.
fn unfilter(h: Header, rows: []u8, width: usize, height: usize) Error!void {
    const n = h.rowBytes(width);
    const bpp = h.pixelBytes();
    for (0..height) |y| {
        const line = rows[y * (1 + n) ..][0 .. 1 + n];
        const cur = line[1..];
        const prev: ?[]const u8 = if (y > 0) rows[(y - 1) * (1 + n) + 1 ..][0..n] else null;
        switch (line[0]) {
            0 => {},
            1 => for (bpp..n) |i| {
                cur[i] +%= cur[i - bpp];
            },
            2 => if (prev) |p| for (cur, p) |*c, u| {
                c.* +%= u;
            },
            3 => for (0..n) |i| {
                const left: u16 = if (i >= bpp) cur[i - bpp] else 0;
                const up: u16 = if (prev) |p| p[i] else 0;
                cur[i] +%= @intCast((left + up) / 2);
            },
            4 => for (0..n) |i| {
                const left: u8 = if (i >= bpp) cur[i - bpp] else 0;
                const up: u8 = if (prev) |p| p[i] else 0;
                const corner: u8 = if (i >= bpp) if (prev) |p| p[i - bpp] else 0 else 0;
                cur[i] +%= paeth(left, up, corner);
            },
            else => return error.Malformed,
        }
    }
}

/// The neighbor nearest left + up - corner (PNG §9.4).
fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// 8-bit samples to sRGB: as they are (null: sRGB already, or no gAMA),
/// or from the file's gamma (gAMA, 1/100000ths: 45455 is sRGB's ~1/2.2).
fn gammaTable(gamma: ?u32) [256]u8 {
    var t: [256]u8 = undefined;
    for (&t, 0..) |*v, k| v.* = @intCast(k);
    const exp = exponent(gamma) orelse return t;
    for (&t, 0..) |*v, k| v.* = encoded(@as(f64, @floatFromInt(k)) / 255, exp);
    return t;
}

/// The same for 16-bit samples, by their top 12 bits; null when no
/// gamma applies.
fn gammaTable16(gamma: ?u32) ?[4096]u8 {
    const exp = exponent(gamma) orelse return null;
    var t: [4096]u8 = undefined;
    for (&t, 0..) |*v, k| v.* = encoded(@as(f64, @floatFromInt(k)) / 4095, exp);
    return t;
}

/// The exponent taking a sample to light under gAMA `gamma`; null when
/// there's none to apply: no gAMA, or close to sRGB's own (left alone,
/// as viewers do).
fn exponent(gamma: ?u32) ?f64 {
    const g = gamma orelse return null;
    if (g == 0 or (g > 45000 and g < 46000)) return null;
    return 100000.0 / @as(f64, @floatFromInt(g));
}

/// A sample (0..1) under `exp`, encoded as sRGB.
fn encoded(v: f64, exp: f64) u8 {
    return srgb.encode(@intFromFloat(@round(std.math.pow(f64, v, exp) * srgb.linear_max)));
}

/// Turns stored samples into pixels.
const Convert = struct {
    h: Header,
    palette: []const [4]u8,
    key: ?[3]u16,
    levels: *const [256]u8,
    /// 16-bit samples with a gamma: by their top 12 bits.
    levels16: ?*const [4096]u8 = null,
    /// The image's profile (the palette is converted already).
    icc: ?*const icc.Transform = null,

    /// Sample `k` of a row (bit-packed below 8 bits, big-endian at 16).
    fn sample(c: *const Convert, row: []const u8, k: usize) u16 {
        return switch (c.h.depth) {
            16 => std.mem.readInt(u16, row[2 * k ..][0..2], .big),
            8 => row[k],
            else => blk: {
                const d: u4 = @intCast(c.h.depth);
                const bit = k * d;
                const shift: u3 = @intCast(8 - d - bit % 8);
                break :blk (row[bit / 8] >> shift) & ((@as(u8, 1) << @intCast(d)) - 1);
            },
        };
    }

    /// A color sample as an 8-bit sRGB level (gamma applied).
    fn color(c: *const Convert, v: u16) u8 {
        if (c.levels16) |t| return t[v >> 4];
        return c.levels[c.to8(v)];
    }

    /// A color sample at 12 bits, for a profile.
    fn level12(c: *const Convert, v: u16) u12 {
        return if (c.h.depth == 16) @intCast(v >> 4) else icc.widen(c.to8(v));
    }

    /// Color samples through the profile, when there is one.
    fn profiled(c: *const Convert, v: [3]u16) ?[3]u8 {
        const t = c.icc orelse return null;
        return t.map12(.{ c.level12(v[0]), c.level12(v[1]), c.level12(v[2]) });
    }

    /// A sample scaled to 8 bits.
    fn to8(c: *const Convert, v: u16) u8 {
        return switch (c.h.depth) {
            16 => @intCast((@as(u32, v) * 255 + 32767) / 65535),
            8 => @intCast(v),
            else => @intCast(v * 255 / ((@as(u16, 1) << @intCast(c.h.depth)) - 1)),
        };
    }

    fn pixel(c: *const Convert, row: []const u8, x: usize) Error!u32 {
        const n = c.h.channels();
        const s = struct {
            fn at(cv: *const Convert, r: []const u8, xx: usize, nn: usize, ch: usize) u16 {
                return cv.sample(r, xx * nn + ch);
            }
        }.at;
        var rgba: [4]u8 = undefined;
        switch (c.h.kind) {
            .indexed => {
                const i = s(c, row, x, n, 0);
                if (i >= c.palette.len) return error.Malformed;
                const p = c.palette[i];
                rgba = .{ c.levels[p[0]], c.levels[p[1]], c.levels[p[2]], p[3] };
            },
            .gray => {
                const v = s(c, row, x, n, 0);
                const g = if (c.profiled(.{ v, v, v })) |o| o[0] else c.color(v);
                const clear = if (c.key) |k| k[0] == v else false;
                rgba = .{ g, g, g, if (clear) 0 else 255 };
            },
            .gray_alpha => {
                const v = s(c, row, x, n, 0);
                const g = if (c.profiled(.{ v, v, v })) |o| o[0] else c.color(v);
                rgba = .{ g, g, g, c.to8(s(c, row, x, n, 1)) };
            },
            .rgb => {
                const v = [3]u16{ s(c, row, x, n, 0), s(c, row, x, n, 1), s(c, row, x, n, 2) };
                const clear = if (c.key) |k| std.mem.eql(u16, &k, &v) else false;
                const o = c.profiled(v) orelse .{ c.color(v[0]), c.color(v[1]), c.color(v[2]) };
                rgba = .{ o[0], o[1], o[2], if (clear) 0 else 255 };
            },
            .rgba => {
                const v = [3]u16{ s(c, row, x, n, 0), s(c, row, x, n, 1), s(c, row, x, n, 2) };
                const o = c.profiled(v) orelse .{ c.color(v[0]), c.color(v[1]), c.color(v[2]) };
                rgba = .{ o[0], o[1], o[2], c.to8(s(c, row, x, n, 3)) };
            },
        }
        return Bitmap.pack(.{ .r = rgba[0], .g = rgba[1], .b = rgba[2], .a = rgba[3] });
    }
};

const testing = std.testing;
const flate = std.compress.flate;
const test_icc = @import("test_icc.zig");

/// A PNG to build for a test: its samples (`channels` per pixel, in the
/// stored depth's range), and the chunks around them.
const Spec = struct {
    kind: Kind,
    depth: u5,
    interlaced: bool = false,
    w: usize,
    h: usize,
    samples: []const u16,
    plte: []const [3]u8 = &.{},
    trns: []const u8 = &.{},
    gama: ?u32 = null,
    srgb_chunk: bool = false,
    /// An iCCP chunk with an empty, broken profile.
    iccp_chunk: bool = false,
    /// An iCCP chunk whose zlib stream fails its Adler-32.
    iccp_bad_sum: bool = false,
    /// An iCCP chunk with this profile.
    profile: ?[]const u8 = null,
};

fn chunk(out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(testing.allocator, &len);
    const start = out.items.len;
    try out.appendSlice(testing.allocator, kind);
    try out.appendSlice(testing.allocator, data);
    var crc: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc, std.hash.Crc32.hash(out.items[start..]), .big);
    try out.appendSlice(testing.allocator, &crc);
}

/// Adam7 as PNG §8.2 tabulates it, kept apart from the decoder's.
const adam7 = [7]struct { x: usize, y: usize, dx: usize, dy: usize }{
    .{ .x = 0, .y = 0, .dx = 8, .dy = 8 }, .{ .x = 4, .y = 0, .dx = 8, .dy = 8 },
    .{ .x = 0, .y = 4, .dx = 4, .dy = 8 }, .{ .x = 2, .y = 0, .dx = 4, .dy = 4 },
    .{ .x = 0, .y = 2, .dx = 2, .dy = 4 }, .{ .x = 1, .y = 0, .dx = 2, .dy = 2 },
    .{ .x = 0, .y = 1, .dx = 1, .dy = 2 },
};

/// Encodes `s` as a PNG: rows packed, each with the next of the five
/// filters in turn, compressed by the standard library, the stream in
/// two IDATs. Written from the spec, apart from the decoder: its own
/// Adam7 table, row sizes and pixel strides.
fn build(s: Spec) ![]u8 {
    const al = testing.allocator;
    const n: usize = switch (s.kind) {
        .gray, .indexed => 1,
        .gray_alpha => 2,
        .rgb => 3,
        .rgba => 4,
    };
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(al);
    var row_no: usize = 0;
    const all = [1]@TypeOf(adam7[0]){.{ .x = 0, .y = 0, .dx = 1, .dy = 1 }};
    const ps: []const @TypeOf(adam7[0]) = if (s.interlaced) &adam7 else &all;
    for (ps) |p| {
        // The pass's pixels: those at x ≡ p.x (mod p.dx), y likewise.
        var cols: usize = 0;
        var x_: usize = p.x;
        while (x_ < s.w) : (x_ += p.dx) cols += 1;
        var rows_: usize = 0;
        var y_: usize = p.y;
        while (y_ < s.h) : (y_ += p.dy) rows_ += 1;
        const size = [2]usize{ cols, rows_ };
        if (size[0] == 0 or size[1] == 0) continue;
        const bits = size[0] * n * s.depth;
        const nb = bits / 8 + @intFromBool(bits % 8 != 0);
        const prev = try al.alloc(u8, nb);
        defer al.free(prev);
        @memset(prev, 0);
        const cur = try al.alloc(u8, nb);
        defer al.free(cur);
        for (0..size[1]) |py| {
            @memset(cur, 0);
            for (0..size[0]) |px| for (0..n) |ch| {
                const x = p.x + px * p.dx;
                const y = p.y + py * p.dy;
                const v = s.samples[(y * s.w + x) * n + ch];
                const k = px * n + ch;
                switch (s.depth) {
                    16 => std.mem.writeInt(u16, cur[2 * k ..][0..2], v, .big),
                    8 => cur[k] = @intCast(v),
                    else => cur[k * s.depth / 8] |= @as(u8, @intCast(v)) << @intCast(8 - s.depth - (k * s.depth) % 8),
                }
            };
            const f: u8 = @intCast(row_no % 5);
            row_no += 1;
            try raw.append(al, f);
            const bpp = if (s.depth >= 8) n * s.depth / 8 else 1;
            for (0..nb) |i| {
                const a: i16 = if (i >= bpp) cur[i - bpp] else 0;
                const b: i16 = if (py > 0) prev[i] else 0;
                const c: i16 = if (i >= bpp and py > 0) prev[i - bpp] else 0;
                const pred: i16 = switch (f) {
                    0 => 0,
                    1 => a,
                    2 => b,
                    3 => @divFloor(a + b, 2),
                    else => blk: {
                        const pp = a + b - c;
                        const pa = @abs(pp - a);
                        const pb = @abs(pp - b);
                        const pc = @abs(pp - c);
                        break :blk if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
                    },
                };
                try raw.append(al, cur[i] -% @as(u8, @intCast(pred & 0xff)));
            }
            @memcpy(prev, cur);
        }
    }
    var z: std.Io.Writer.Allocating = try .initCapacity(al, 64);
    defer z.deinit();
    var window: [flate.max_window_len]u8 = undefined;
    var c = try flate.Compress.init(&z.writer, &window, .zlib, .default);
    try c.writer.writeAll(raw.items);
    try c.finish();
    const zs = z.written();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(al);
    try out.appendSlice(al, signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(s.w), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(s.h), .big);
    ihdr[8] = s.depth;
    ihdr[9] = @backingInt(s.kind);
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = @intFromBool(s.interlaced);
    try chunk(&out, "IHDR", &ihdr);
    if (s.gama) |g| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, g, .big);
        try chunk(&out, "gAMA", &b);
    }
    if (s.srgb_chunk) try chunk(&out, "sRGB", &.{0});
    if (s.iccp_chunk) try chunk(&out, "iCCP", "p\x00\x00\x78\x9c\x03\x00\x00\x00\x00\x01");
    if (s.iccp_bad_sum) try chunk(&out, "iCCP", "p\x00\x00\x78\x9c\x03\x00\x00\x00\x00\x02");
    if (s.profile) |prof| {
        var pz: std.Io.Writer.Allocating = try .initCapacity(al, 64);
        defer pz.deinit();
        try pz.writer.writeAll("Adobe RGB\x00\x00");
        var pw: [flate.max_window_len]u8 = undefined;
        var pc = try flate.Compress.init(&pz.writer, &pw, .zlib, .default);
        try pc.writer.writeAll(prof);
        try pc.finish();
        try chunk(&out, "iCCP", pz.written());
    }
    try chunk(&out, "teXt", "Comment\x00skipped"); // ancillary: skipped
    if (s.plte.len > 0) try chunk(&out, "PLTE", std.mem.sliceAsBytes(s.plte));
    if (s.trns.len > 0) try chunk(&out, "tRNS", s.trns);
    try chunk(&out, "IDAT", zs[0 .. zs.len / 2]);
    try chunk(&out, "IDAT", zs[zs.len / 2 ..]);
    try chunk(&out, "IEND", "");
    return out.toOwnedSlice(al);
}

/// Pixel (x, y) of `s` as it should decode, worked out plainly.
fn expected(s: Spec, x: usize, y: usize) u32 {
    const n: usize = switch (s.kind) {
        .gray, .indexed => 1,
        .gray_alpha => 2,
        .rgb => 3,
        .rgba => 4,
    };
    const v = s.samples[(y * s.w + x) * n ..][0..n];
    const max: u32 = (@as(u32, 1) << s.depth) - 1;
    const to8 = struct {
        fn f(m: u32, sample: u16) u8 {
            return @intCast((@as(u32, sample) * 255 + m / 2) / m);
        }
    }.f;
    var c: [4]u8 = .{ 0, 0, 0, 255 };
    switch (s.kind) {
        .indexed => {
            c = .{ s.plte[v[0]][0], s.plte[v[0]][1], s.plte[v[0]][2], if (v[0] < s.trns.len) s.trns[v[0]] else 255 };
        },
        .gray => {
            const g = to8(max, v[0]);
            const keyed = s.trns.len == 2 and std.mem.readInt(u16, s.trns[0..2], .big) & max == v[0];
            c = .{ g, g, g, if (keyed) 0 else 255 };
        },
        .gray_alpha => c = .{ to8(max, v[0]), to8(max, v[0]), to8(max, v[0]), to8(max, v[1]) },
        .rgb => {
            const keyed = s.trns.len == 6 and std.mem.readInt(u16, s.trns[0..2], .big) & max == v[0] and std.mem.readInt(u16, s.trns[2..4], .big) & max == v[1] and std.mem.readInt(u16, s.trns[4..6], .big) & max == v[2];
            c = .{ to8(max, v[0]), to8(max, v[1]), to8(max, v[2]), if (keyed) 0 else 255 };
        },
        .rgba => c = .{ to8(max, v[0]), to8(max, v[1]), to8(max, v[2]), to8(max, v[3]) },
    }
    return Bitmap.pack(.{ .r = c[0], .g = c[1], .b = c[2], .a = c[3] });
}

fn expectDecodes(s: Spec) !void {
    const file = try build(s);
    defer testing.allocator.free(file);
    const img = try decode(testing.allocator, file, .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(s.w, img.width);
    try testing.expectEqual(s.h, img.height);
    for (0..s.h) |y| for (0..s.w) |x| {
        if (expected(s, x, y) != img.pixels[y * s.w + x]) {
            std.debug.print("{t} depth {d} interlaced {}: pixel ({d}, {d})\n", .{ s.kind, s.depth, s.interlaced, x, y });
            return error.TestExpectedEqual;
        }
    };
}

test "every color type and bit depth, plain and interlaced, every filter" {
    var prng: std.Random.DefaultPrng = .init(234);
    const r = prng.random();
    var samples: [13 * 11 * 4]u16 = undefined;
    var plte: [256][3]u8 = undefined;
    for (&plte) |*p| p.* = .{ r.int(u8), r.int(u8), r.int(u8) };
    const cases = [_]struct { Kind, u5 }{
        .{ .gray, 1 },    .{ .gray, 2 },       .{ .gray, 4 },        .{ .gray, 8 },    .{ .gray, 16 },
        .{ .indexed, 1 }, .{ .indexed, 2 },    .{ .indexed, 4 },     .{ .indexed, 8 }, .{ .rgb, 8 },
        .{ .rgb, 16 },    .{ .gray_alpha, 8 }, .{ .gray_alpha, 16 }, .{ .rgba, 8 },    .{ .rgba, 16 },
    };
    for (cases) |cs| for ([_]bool{ false, true }) |interlaced| for ([_][2]usize{ .{ 13, 11 }, .{ 1, 1 }, .{ 3, 9 } }) |size| {
        const max: u32 = (@as(u32, 1) << cs[1]) - 1;
        for (&samples) |*v| v.* = @intCast(r.uintAtMost(u32, max));
        try expectDecodes(.{ .kind = cs[0], .depth = cs[1], .interlaced = interlaced, .w = size[0], .h = size[1], .samples = &samples, .plte = if (cs[0] == .indexed) plte[0..@min(256, max + 1)] else &.{} });
    };
}

test "transparency: palette alpha, a gray key, an RGB key at 16 bits" {
    const plte = [_][3]u8{ .{ 255, 0, 0 }, .{ 0, 255, 0 }, .{ 0, 0, 255 } };
    try expectDecodes(.{ .kind = .indexed, .depth = 8, .w = 3, .h = 1, .samples = &.{ 0, 1, 2 }, .plte = &plte, .trns = &.{ 0, 128 } });
    try expectDecodes(.{ .kind = .gray, .depth = 4, .w = 3, .h = 1, .samples = &.{ 5, 7, 15 }, .trns = &.{ 0, 7 } });
    try expectDecodes(.{ .kind = .rgb, .depth = 16, .w = 2, .h = 1, .samples = &.{ 1, 2, 3, 1, 2, 4 }, .trns = &.{ 0, 1, 0, 2, 0, 3 } });
}

test "a transparent key's unused high bits are masked off (PNG §11.3.2.1)" {
    const gray = try build(.{ .kind = .gray, .depth = 8, .w = 1, .h = 1, .samples = &.{7}, .trns = &.{ 1, 7 } });
    defer testing.allocator.free(gray);
    const a = try decode(testing.allocator, gray, .{});
    defer a.deinit(testing.allocator);
    try testing.expectEqual(0, a.pixels[0]);
    const rgb = try build(.{ .kind = .rgb, .depth = 8, .w = 1, .h = 1, .samples = &.{ 1, 2, 3 }, .trns = &.{ 0xff, 1, 0x80, 2, 0x01, 3 } });
    defer testing.allocator.free(rgb);
    const b = try decode(testing.allocator, rgb, .{});
    defer b.deinit(testing.allocator);
    try testing.expectEqual(0, b.pixels[0]);
}

test "gAMA: linear samples brought to sRGB; an sRGB chunk wins" {
    const linear = try build(.{ .kind = .gray, .depth = 8, .w = 1, .h = 1, .samples = &.{128}, .gama = 100000 });
    defer testing.allocator.free(linear);
    const a = try decode(testing.allocator, linear, .{});
    defer a.deinit(testing.allocator);
    const want = srgb.encode(@intFromFloat(@round(128.0 / 255.0 * @as(f64, srgb.linear_max))));
    try testing.expectEqual(Bitmap.pack(.{ .r = want, .g = want, .b = want, .a = 255 }), a.pixels[0]);
    const tagged = try build(.{ .kind = .gray, .depth = 8, .w = 1, .h = 1, .samples = &.{128}, .gama = 100000, .srgb_chunk = true });
    defer testing.allocator.free(tagged);
    const b = try decode(testing.allocator, tagged, .{});
    defer b.deinit(testing.allocator);
    try testing.expectEqual(0xff808080, b.pixels[0]);
}

test "malformed files are errors: signature, CRC, header, palette, filter, size, chunks" {
    const al = testing.allocator;
    const good = try build(.{ .kind = .indexed, .depth = 8, .w = 2, .h = 2, .samples = &.{ 0, 1, 1, 0 }, .plte = &.{ .{ 1, 2, 3 }, .{ 4, 5, 6 } } });
    defer al.free(good);
    const img = try decode(al, good, .{});
    img.deinit(al);
    var bad = try al.dupe(u8, good);
    defer al.free(bad);
    bad[0] = 0;
    try testing.expectError(error.Malformed, decode(al, bad, .{})); // signature
    @memcpy(bad, good);
    bad[20] ^= 1; // inside IHDR: its CRC fails
    try testing.expectError(error.Malformed, decode(al, bad, .{}));
    try testing.expectError(error.TooLarge, decode(al, good, .{ .max_pixels = 3 }));
    // An index past the palette.
    const past = try build(.{ .kind = .indexed, .depth = 8, .w = 1, .h = 1, .samples = &.{5}, .plte = &.{.{ 1, 2, 3 }} });
    defer al.free(past);
    try testing.expectError(error.Malformed, decode(al, past, .{}));
    // No IEND: the file ends early.
    try testing.expectError(error.Malformed, decode(al, good[0 .. good.len - 12], .{}));
    // Bad depth for the color type, an unknown critical chunk.
    var hdr: std.ArrayList(u8) = .empty;
    defer hdr.deinit(al);
    try hdr.appendSlice(al, signature);
    try chunk(&hdr, "IHDR", &.{ 0, 0, 0, 1, 0, 0, 0, 1, 4, 2, 0, 0, 0 });
    try chunk(&hdr, "IEND", "");
    try testing.expectError(error.Malformed, decode(al, hdr.items, .{}));
    hdr.clearRetainingCapacity();
    try hdr.appendSlice(al, signature);
    try chunk(&hdr, "IHDR", &.{ 0, 0, 0, 1, 0, 0, 0, 1, 8, 0, 0, 0, 0 });
    try chunk(&hdr, "ABCD", "x");
    try chunk(&hdr, "IEND", "");
    try testing.expectError(error.Unsupported, decode(al, hdr.items, .{}));
}

test "a filter byte past 4 is an error" {
    const al = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(al);
    try out.appendSlice(al, signature);
    try chunk(&out, "IHDR", &.{ 0, 0, 0, 1, 0, 0, 0, 1, 8, 0, 0, 0, 0 });
    // zlib of the row {5, 0}: stored block.
    const row = [_]u8{ 5, 0 };
    var z: [2 + 5 + 2 + 4]u8 = .{ 0x78, 0x01, 0x01, 2, 0, 0xfd, 0xff, 5, 0, 0, 0, 0, 0 };
    var a: u32 = 1;
    var b: u32 = 0;
    for (row) |c| {
        a = (a + c) % 65521;
        b = (b + a) % 65521;
    }
    std.mem.writeInt(u32, z[9..13], b << 16 | a, .big);
    try chunk(&out, "IDAT", &z);
    try chunk(&out, "IEND", "");
    try testing.expectError(error.Malformed, decode(al, out.items, .{}));
}

test "every prefix and thousands of mutations: an image or an error, never a crash" {
    const al = testing.allocator;
    var samples: [9 * 7 * 4]u16 = undefined;
    for (&samples, 0..) |*v, k| v.* = @intCast(k * 37 % 256);
    var quads: [64]u16 = undefined;
    for (&quads, 0..) |*v, k| v.* = @intCast(k % 4);
    const seeds = [_][]u8{
        try build(.{ .kind = .rgba, .depth = 8, .w = 9, .h = 7, .samples = &samples }),
        try build(.{ .kind = .indexed, .depth = 2, .interlaced = true, .w = 9, .h = 7, .samples = &quads, .plte = &.{ .{ 1, 1, 1 }, .{ 2, 2, 2 }, .{ 3, 3, 3 }, .{ 4, 4, 4 } }, .trns = &.{ 0, 9 } }),
    };
    defer for (seeds) |s| al.free(s);
    for (seeds) |s| for (0..s.len) |n| {
        if (decode(al, s[0..n], .{})) |img| {
            img.deinit(al);
            return error.TestUnexpectedResult;
        } else |_| {}
    };
    var prng: std.Random.DefaultPrng = .init(2340);
    const r = prng.random();
    var work: [4096]u8 = undefined;
    for (0..3000) |_| {
        const seed = seeds[r.uintLessThan(usize, seeds.len)];
        @memcpy(work[0..seed.len], seed);
        for (0..1 + r.uintLessThan(usize, 3)) |_| work[r.uintLessThan(usize, seed.len)] ^= @as(u8, 1) << r.int(u3);
        // Fix the CRCs up now and then, so the mutation reaches the
        // decoder past them.
        if (r.boolean()) fixCrcs(work[0..seed.len]);
        if (decode(al, work[0..seed.len], .{})) |img| img.deinit(al) else |_| {}
    }
}

/// Rewrites every chunk's CRC to match (where the chunk fits).
fn fixCrcs(file: []u8) void {
    var pos: usize = signature.len;
    while (file.len - pos >= 12) {
        const len = std.mem.readInt(u32, file[pos..][0..4], .big);
        if (len > file.len - pos - 12) return;
        std.mem.writeInt(u32, file[pos + 8 + len ..][0..4], std.hash.Crc32.hash(file[pos + 4 .. pos + 8 + len]), .big);
        pos += 12 + len;
    }
}

test "fuzz: any bytes decode or fail" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) anyerror!void {
            var in: [4096]u8 = undefined;
            const n = smith.slice(&in);
            if (decode(testing.allocator, in[0..n], .{ .max_pixels = 1 << 16 })) |img| img.deinit(testing.allocator) else |_| {}
        }
    }.one, .{});
}

/// The pixel lcms makes of Adobe RGB `rgb` (test_icc's table), within 1.
fn expectAdobe(rgb: [3]u8, alpha: u8, got: u32) !void {
    const want = for (test_icc.adobe_rgb_expected) |e| {
        if (std.mem.eql(u8, &e[0], &rgb)) break e[1];
    } else unreachable;
    try testing.expectEqual(alpha, @as(u8, @truncate(got >> 24)));
    // Opaque: premultiplied is straight.
    const c = [3]u8{ @truncate(got >> 16), @truncate(got >> 8), @truncate(got) };
    for (want, c) |w, g| try testing.expect(@abs(@as(i16, w) - g) <= 1);
}

test "an iCCP profile is applied, over gAMA and sRGB: Adobe RGB made sRGB" {
    var buf: [1024]u8 = undefined;
    const prof = test_icc.adobeRgb(&buf);
    const bytes = try build(.{ .kind = .rgb, .depth = 8, .w = 2, .h = 1, .samples = &.{ 200, 100, 30, 30, 200, 60 }, .gama = 100000, .srgb_chunk = true, .profile = prof });
    defer testing.allocator.free(bytes);
    const img = try decode(testing.allocator, bytes, .{});
    defer img.deinit(testing.allocator);
    try expectAdobe(.{ 200, 100, 30 }, 255, img.pixels[0]);
    try expectAdobe(.{ 30, 200, 60 }, 255, img.pixels[1]);
}

test "an iCCP profile at 16 bits, with alpha, and on a palette" {
    var buf: [1024]u8 = undefined;
    const prof = test_icc.adobeRgb(&buf);
    {
        const bytes = try build(.{ .kind = .rgba, .depth = 16, .w = 1, .h = 1, .samples = &.{ 200 * 257, 100 * 257, 30 * 257, 65535 }, .profile = prof });
        defer testing.allocator.free(bytes);
        const img = try decode(testing.allocator, bytes, .{});
        defer img.deinit(testing.allocator);
        try expectAdobe(.{ 200, 100, 30 }, 255, img.pixels[0]);
    }
    {
        const bytes = try build(.{ .kind = .indexed, .depth = 8, .w = 1, .h = 1, .samples = &.{0}, .plte = &.{.{ 10, 20, 200 }}, .profile = prof });
        defer testing.allocator.free(bytes);
        const img = try decode(testing.allocator, bytes, .{});
        defer img.deinit(testing.allocator);
        try expectAdobe(.{ 10, 20, 200 }, 255, img.pixels[0]);
    }
}

test "only the first iCCP chunk is read: a second after a broken one is ignored, not inflated again" {
    var buf: [1024]u8 = undefined;
    const prof = test_icc.adobeRgb(&buf);
    const bytes = try build(.{ .kind = .rgb, .depth = 8, .w = 1, .h = 1, .samples = &.{ 200, 100, 30 }, .iccp_bad_sum = true, .profile = prof });
    defer testing.allocator.free(bytes);
    const img = try decode(testing.allocator, bytes, .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(Bitmap.pack(.{ .r = 200, .g = 100, .b = 30, .a = 255 }), img.pixels[0]);
}

test "an iCCP profile for another color space is ignored" {
    var buf: [1024]u8 = undefined;
    const prof = test_icc.gray(&buf, 1.0);
    const bytes = try build(.{ .kind = .rgb, .depth = 8, .w = 1, .h = 1, .samples = &.{ 200, 100, 30 }, .profile = prof });
    defer testing.allocator.free(bytes);
    const img = try decode(testing.allocator, bytes, .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(Bitmap.pack(.{ .r = 200, .g = 100, .b = 30, .a = 255 }), img.pixels[0]);
}

test "a gray image's iCCP profile: linear gray made sRGB" {
    var buf: [1024]u8 = undefined;
    const prof = test_icc.gray(&buf, 1.0);
    const bytes = try build(.{ .kind = .gray_alpha, .depth = 8, .w = 1, .h = 1, .samples = &.{ 128, 255 }, .profile = prof });
    defer testing.allocator.free(bytes);
    const img = try decode(testing.allocator, bytes, .{});
    defer img.deinit(testing.allocator);
    const want = srgb.encode(@intFromFloat(@round(128.0 / 255.0 * @as(f64, srgb.linear_max))));
    const r: u8 = @truncate(img.pixels[0] >> 16);
    try testing.expect(@abs(@as(i16, want) - r) <= 1);
    try testing.expectEqual(r, @as(u8, @truncate(img.pixels[0])));
}

test "a broken iCCP profile is ignored: gAMA still applies" {
    const bytes = try build(.{ .kind = .gray, .depth = 8, .w = 1, .h = 1, .samples = &.{128}, .gama = 100000, .iccp_chunk = true });
    defer testing.allocator.free(bytes);
    const img = try decode(testing.allocator, bytes, .{});
    defer img.deinit(testing.allocator);
    const want = srgb.encode(@intFromFloat(@round(128.0 / 255.0 * @as(f64, srgb.linear_max))));
    try testing.expectEqual(Bitmap.pack(.{ .r = want, .g = want, .b = want, .a = 255 }), img.pixels[0]);
}

test "16-bit samples get their gamma before they're cut to 8 bits" {
    const bytes = try build(.{ .kind = .gray, .depth = 16, .w = 1, .h = 1, .samples = &.{128}, .gama = 100000 });
    defer testing.allocator.free(bytes);
    const img = try decode(testing.allocator, bytes, .{});
    defer img.deinit(testing.allocator);
    const want = srgb.encode(@intFromFloat(@round(128.0 / 65535.0 * @as(f64, srgb.linear_max))));
    try testing.expect(want > 0);
    try testing.expectEqual(Bitmap.pack(.{ .r = want, .g = want, .b = want, .a = 255 }), img.pixels[0]);
}

test "sizes past what memory can count are too large, never an overflow" {
    const bytes = try build(.{ .kind = .rgba, .depth = 16, .w = 1, .h = 1, .samples = &.{ 1, 2, 3, 4 } });
    defer testing.allocator.free(bytes);
    // The header said the largest image PNG allows.
    std.mem.writeInt(u32, bytes[16..20], (1 << 31) - 1, .big);
    std.mem.writeInt(u32, bytes[20..24], (1 << 31) - 1, .big);
    std.mem.writeInt(u32, bytes[29..33], std.hash.Crc32.hash(bytes[12..29]), .big);
    try testing.expectError(error.TooLarge, decode(testing.allocator, bytes, .{ .max_pixels = std.math.maxInt(u64) }));
}

/// Pillow's APNG `name`.png and its frames `name`_<n>.png (`first` the
/// first of them in the animation: Pillow counts a default image that
/// isn't a frame); each frame within 1 of Pillow's in every channel
/// (Pillow blends in straight alpha, zui premultiplied).
fn checkAnimation(comptime name: []const u8, comptime first: usize, comptime count: usize, delays: []const u32, plays: ?u32) !void {
    const gpa = testing.allocator;
    const a = try decodeAnimation(gpa, @embedFile("testdata/apng/" ++ name ++ ".png"), .{});
    defer a.deinit(gpa);
    try testing.expectEqual(count, a.frames.len);
    try testing.expectEqual(plays, a.plays);
    inline for (0..count) |k| {
        const want = try decode(gpa, @embedFile(std.fmt.comptimePrint("testdata/apng/{s}_{d}.png", .{ name, first + k })), .{});
        defer want.deinit(gpa);
        try testing.expectEqual(delays[k], a.frames[k].delay_ms);
        for (want.pixels, a.frames[k].pixels) |wp, gp| inline for ([_]u5{ 0, 8, 16, 24 }) |sh| {
            const x: i32 = @intCast(wp >> sh & 0xff);
            const y: i32 = @intCast(gp >> sh & 0xff);
            if (@abs(x - y) > 1) {
                std.debug.print("{s} frame {d}: want {x} got {x}\n", .{ name, k, wp, gp });
                return error.TestExpectedEqual;
            }
        };
    }
}

test "#964: Pillow's APNGs: dispose none, background and previous, blend source and over, translucent frames, a default image left out" {
    try checkAnimation("dispose", 0, 4, &.{ 100, 50, 100, 200 }, 3);
    try checkAnimation("over", 0, 3, &.{ 40, 40, 40 }, null);
    try checkAnimation("hidden", 1, 2, &.{ 100, 100 }, null);
    // decode gives the default image, a frame or not.
    const img = try decode(testing.allocator, @embedFile("testdata/apng/hidden.png"), .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(Bitmap.pack(.{ .r = 9, .g = 9, .b = 9, .a = 255 }), img.pixels[0]);
}

/// The pieces of a hand-built APNG of 8-bit RGBA.
const Part = union(enum) {
    actl: [2]u32,
    /// sequence, width, height, x, y, delay num, den, dispose, blend
    fctl: struct { seq: u32, w: u32, h: u32, x: u32 = 0, y: u32 = 0, num: u16 = 1, den: u16 = 10, dispose: u8 = 0, blend: u8 = 0 },
    /// An image of one straight RGBA colour.
    idat: struct { w: u32, h: u32, rgba: [4]u8 },
    fdat: struct { seq: u32, w: u32, h: u32, rgba: [4]u8 },
};

fn solidStream(al: std.mem.Allocator, w: u32, h: u32, rgba: [4]u8) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(al);
    for (0..h) |_| {
        try raw.append(al, 0);
        for (0..w) |_| try raw.appendSlice(al, &rgba);
    }
    var z: std.Io.Writer.Allocating = try .initCapacity(al, 64);
    errdefer z.deinit();
    var window: [flate.max_window_len]u8 = undefined;
    var c = try flate.Compress.init(&z.writer, &window, .zlib, .default);
    try c.writer.writeAll(raw.items);
    try c.finish();
    return z.toOwnedSlice();
}

fn apng(w: u32, h: u32, parts: []const Part) ![]u8 {
    const al = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(al);
    try out.appendSlice(al, signature);
    var ihdr: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 8, 6, 0, 0, 0 };
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    try chunk(&out, "IHDR", &ihdr);
    for (parts) |part| switch (part) {
        .actl => |a| {
            var d: [8]u8 = undefined;
            std.mem.writeInt(u32, d[0..4], a[0], .big);
            std.mem.writeInt(u32, d[4..8], a[1], .big);
            try chunk(&out, "acTL", &d);
        },
        .fctl => |f| {
            var d: [26]u8 = undefined;
            for ([_]u32{ f.seq, f.w, f.h, f.x, f.y }, 0..) |v, k| std.mem.writeInt(u32, d[k * 4 ..][0..4], v, .big);
            std.mem.writeInt(u16, d[20..22], f.num, .big);
            std.mem.writeInt(u16, d[22..24], f.den, .big);
            d[24] = f.dispose;
            d[25] = f.blend;
            try chunk(&out, "fcTL", &d);
        },
        .idat => |i| {
            const z = try solidStream(al, i.w, i.h, i.rgba);
            defer al.free(z);
            try chunk(&out, "IDAT", z);
        },
        .fdat => |f| {
            const z = try solidStream(al, f.w, f.h, f.rgba);
            defer al.free(z);
            const d = try al.alloc(u8, 4 + z.len);
            defer al.free(d);
            std.mem.writeInt(u32, d[0..4], f.seq, .big);
            @memcpy(d[4..], z);
            try chunk(&out, "fdAT", d);
        },
    };
    try chunk(&out, "IEND", "");
    return out.toOwnedSlice(al);
}

fn expectAnimationError(e: Error, w: u32, h: u32, parts: []const Part) !void {
    const f = try apng(w, h, parts);
    defer testing.allocator.free(f);
    try testing.expectError(e, decodeAnimation(testing.allocator, f, .{}));
}

test "#964: hostile APNGs: sequence numbers out of order or repeated, frames outside the canvas, a count lying, data out of place" {
    const red = [4]u8{ 255, 0, 0, 255 };
    const E = error.Malformed;
    // A count of 2 and one frame; a count of 1 and two.
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 2, 0 } }, .{ .fctl = .{ .seq = 0, .w = 2, .h = 2 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } } });
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 1, 0 } }, .{ .fctl = .{ .seq = 0, .w = 2, .h = 2 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } }, .{ .fctl = .{ .seq = 1, .w = 1, .h = 1 } }, .{ .fdat = .{ .seq = 2, .w = 1, .h = 1, .rgba = red } } });
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 0, 0 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } } });
    // Out of order, repeated.
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 1, 0 } }, .{ .fctl = .{ .seq = 1, .w = 2, .h = 2 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } } });
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 2, 0 } }, .{ .fctl = .{ .seq = 0, .w = 2, .h = 2 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } }, .{ .fctl = .{ .seq = 0, .w = 1, .h = 1 } }, .{ .fdat = .{ .seq = 1, .w = 1, .h = 1, .rgba = red } } });
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 2, 0 } }, .{ .fctl = .{ .seq = 0, .w = 2, .h = 2 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } }, .{ .fctl = .{ .seq = 1, .w = 1, .h = 1 } }, .{ .fdat = .{ .seq = 1, .w = 1, .h = 1, .rgba = red } } });
    // Outside the canvas; the default image's frame not the canvas.
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 2, 0 } }, .{ .fctl = .{ .seq = 0, .w = 2, .h = 2 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } }, .{ .fctl = .{ .seq = 1, .w = 2, .h = 1, .x = 1 } }, .{ .fdat = .{ .seq = 2, .w = 2, .h = 1, .rgba = red } } });
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 1, 0 } }, .{ .fctl = .{ .seq = 0, .w = 1, .h = 1 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } } });
    try expectAnimationError(E, 2, 1, &.{ .{ .actl = .{ 1, 0 } }, .{ .fctl = .{ .seq = 0, .w = 1, .h = 1, .x = 1 } }, .{ .idat = .{ .w = 1, .h = 1, .rgba = red } } });
    // acTL twice.
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 1, 0 } }, .{ .actl = .{ 1, 0 } }, .{ .fctl = .{ .seq = 0, .w = 2, .h = 2 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } } });
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 1, 0 } }, .{ .fctl = .{ .seq = 0, .w = 2, .h = 2, .dispose = 3 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } } });
    // fdAT before IDAT, or for the default image's frame; a frame of no data.
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 1, 0 } }, .{ .fctl = .{ .seq = 0, .w = 2, .h = 2 } }, .{ .fdat = .{ .seq = 1, .w = 2, .h = 2, .rgba = red } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } } });
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 1, 0 } }, .{ .fctl = .{ .seq = 0, .w = 2, .h = 2 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } }, .{ .fdat = .{ .seq = 1, .w = 2, .h = 2, .rgba = red } } });
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 2, 0 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } }, .{ .fctl = .{ .seq = 0, .w = 1, .h = 1 } }, .{ .fctl = .{ .seq = 1, .w = 1, .h = 1 } }, .{ .fdat = .{ .seq = 2, .w = 1, .h = 1, .rgba = red } } });
    // A frame's data of another size than its control says.
    try expectAnimationError(E, 2, 2, &.{ .{ .actl = .{ 1, 0 } }, .{ .idat = .{ .w = 2, .h = 2, .rgba = red } }, .{ .fctl = .{ .seq = 0, .w = 1, .h = 1 } }, .{ .fdat = .{ .seq = 1, .w = 2, .h = 2, .rgba = red } } });
    // Canvas × frames over the budget.
    const f = try apng(4, 4, &.{ .{ .actl = .{ 1, 0 } }, .{ .fctl = .{ .seq = 0, .w = 4, .h = 4 } }, .{ .idat = .{ .w = 4, .h = 4, .rgba = red } } });
    defer testing.allocator.free(f);
    try testing.expectError(error.TooLarge, decodeAnimation(testing.allocator, f, .{ .max_total_pixels = 3 * 16 - 1 }));
    const ok = try decodeAnimation(testing.allocator, f, .{ .max_total_pixels = 3 * min_frame_cost });
    ok.deinit(testing.allocator);
    // Tiny frames count as `min_frame_cost` each.
    try testing.expectError(error.TooLarge, decodeAnimation(testing.allocator, f, .{ .max_total_pixels = 3 * min_frame_cost - 1 }));
}

test "#964: APNG rules: acTL after IDAT a still image, fcTL without acTL ignored, a first frame's dispose previous clears, a denominator of 0 is 100" {
    const gpa = testing.allocator;
    const red = [4]u8{ 255, 0, 0, 255 };
    const blue = [4]u8{ 0, 0, 255, 255 };
    const r = Bitmap.pack(.{ .r = 255, .g = 0, .b = 0, .a = 255 });
    const b = Bitmap.pack(.{ .r = 0, .g = 0, .b = 255, .a = 255 });
    {
        const f = try apng(1, 1, &.{ .{ .idat = .{ .w = 1, .h = 1, .rgba = red } }, .{ .actl = .{ 2, 0 } }, .{ .fctl = .{ .seq = 0, .w = 1, .h = 1 } }, .{ .fdat = .{ .seq = 1, .w = 1, .h = 1, .rgba = blue } } });
        defer gpa.free(f);
        const a = try decodeAnimation(gpa, f, .{});
        defer a.deinit(gpa);
        try testing.expectEqual(1, a.frames.len);
        try testing.expectEqual(r, a.frames[0].pixels[0]);
    }
    {
        const f = try apng(1, 1, &.{ .{ .fctl = .{ .seq = 7, .w = 9, .h = 9 } }, .{ .idat = .{ .w = 1, .h = 1, .rgba = red } } });
        defer gpa.free(f);
        const a = try decodeAnimation(gpa, f, .{});
        defer a.deinit(gpa);
        try testing.expectEqual(1, a.frames.len);
    }
    {
        // Frame 1 over the left pixel disposed "previous": as the first
        // frame it's cleared; frame 2 over the right one sees it gone.
        const f = try apng(2, 1, &.{
            .{ .actl = .{ 3, 1 } },
            .{ .idat = .{ .w = 2, .h = 1, .rgba = blue } },
            .{ .fctl = .{ .seq = 0, .w = 1, .h = 1, .dispose = 2, .num = 3, .den = 0 } },
            .{ .fdat = .{ .seq = 1, .w = 1, .h = 1, .rgba = red } },
            .{ .fctl = .{ .seq = 2, .w = 1, .h = 1, .x = 1, .dispose = 2 } },
            .{ .fdat = .{ .seq = 3, .w = 1, .h = 1, .rgba = blue } },
            .{ .fctl = .{ .seq = 4, .w = 1, .h = 1, .blend = 1 } },
            .{ .fdat = .{ .seq = 5, .w = 1, .h = 1, .rgba = .{ 0, 0, 0, 0 } } },
        });
        defer gpa.free(f);
        const a = try decodeAnimation(gpa, f, .{});
        defer a.deinit(gpa);
        try testing.expectEqual(@as(?u32, 1), a.plays);
        try testing.expectEqualSlices(u32, &.{ r, 0 }, a.frames[0].pixels);
        try testing.expectEqualSlices(u32, &.{ 0, b }, a.frames[1].pixels);
        // Over a transparent pixel nothing changes: dispose previous put
        // the right pixel back to empty.
        try testing.expectEqualSlices(u32, &.{ 0, 0 }, a.frames[2].pixels);
        try testing.expectEqual(30, a.frames[0].delay_ms);
    }
}

test "#964: budgets: a still PNG counted against max_total_pixels; areas and costs past 64 bits refused; a frame's pixels freed before the canvas is copied" {
    // A plain 2 × 2: four pixels, within four, past three.
    const still = try apng(2, 2, &.{.{ .idat = .{ .w = 2, .h = 2, .rgba = .{ 1, 2, 3, 255 } } }});
    defer testing.allocator.free(still);
    const a = try decodeAnimation(testing.allocator, still, .{ .max_pixels = 4, .max_total_pixels = 4 });
    a.deinit(testing.allocator);
    try testing.expectError(error.TooLarge, decodeAnimation(testing.allocator, still, .{ .max_pixels = 4, .max_total_pixels = 3 }));
    // 2^31 - 1 a side, three frames, no caps: the cost overflows u64.
    const big = 2147483647;
    const huge = try apng(big, big, &.{
        .{ .actl = .{ 3, 0 } },
        .{ .fctl = .{ .seq = 0, .w = big, .h = big, .x = 0, .y = 0, .num = 1, .den = 10, .dispose = 0, .blend = 0 } },
        .{ .idat = .{ .w = 1, .h = 1, .rgba = .{ 0, 0, 0, 0 } } },
        .{ .fctl = .{ .seq = 1, .w = big, .h = big, .x = 0, .y = 0, .num = 1, .den = 10, .dispose = 0, .blend = 0 } },
        .{ .fdat = .{ .seq = 2, .w = 1, .h = 1, .rgba = .{ 0, 0, 0, 0 } } },
        .{ .fctl = .{ .seq = 3, .w = big, .h = big, .x = 0, .y = 0, .num = 1, .den = 10, .dispose = 0, .blend = 0 } },
        .{ .fdat = .{ .seq = 4, .w = 1, .h = 1, .rgba = .{ 0, 0, 0, 0 } } },
    });
    defer testing.allocator.free(huge);
    const max = std.math.maxInt(u64);
    try testing.expectError(error.TooLarge, decodeAnimation(testing.allocator, huge, .{ .max_pixels = max, .max_total_pixels = max }));
    // One 64 × 64 frame: at most three canvases' worth alive at once
    // (canvas, saved, the frame given back), as its budget counts.
    const one = try apng(64, 64, &.{
        .{ .actl = .{ 1, 0 } },
        .{ .fctl = .{ .seq = 0, .w = 64, .h = 64, .x = 0, .y = 0, .num = 1, .den = 10, .dispose = 0, .blend = 0 } },
        .{ .idat = .{ .w = 64, .h = 64, .rgba = .{ 9, 9, 9, 255 } } },
    });
    defer testing.allocator.free(one);
    var w: Watch = .{ .child = testing.allocator, .size = 64 * 64 * 4 };
    const b = try decodeAnimation(w.allocator(), one, .{ .max_total_pixels = 3 * 4096 });
    b.deinit(w.allocator());
    try testing.expect(w.peak <= 3);
}

/// Test helper: an allocator counting how many blocks of `size` bytes are
/// alive at once (`peak`).
const Watch = struct {
    child: std.mem.Allocator,
    size: usize,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(w: *Watch) std.mem.Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        const p = w.child.rawAlloc(len, a, ra) orelse return null;
        if (len == w.size) {
            w.live += 1;
            w.peak = @max(w.peak, w.live);
        }
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        return w.child.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        return w.child.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        if (m.len == w.size) w.live -= 1;
        w.child.rawFree(m, a, ra);
    }
};

test "#964: a still decode never reads the animation: a broken one leaves the default image" {
    // acTL then a frame control out of sequence: the animation fails,
    // the default image is there.
    const f = try apng(2, 2, &.{
        .{ .actl = .{ 1, 0 } },
        .{ .fctl = .{ .seq = 5, .w = 2, .h = 2 } },
        .{ .idat = .{ .w = 2, .h = 2, .rgba = .{ 1, 2, 3, 255 } } },
    });
    defer testing.allocator.free(f);
    try testing.expectError(error.Malformed, decodeAnimation(testing.allocator, f, .{}));
    const img = try decode(testing.allocator, f, .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), img.width);
    try testing.expect(img.pixels[0] != 0);
}

test "#964: every prefix and byte flips of an APNG never crash; out of memory cleanly" {
    const seed = @embedFile("testdata/apng/dispose.png");
    var buf: [1024]u8 = undefined;
    for (0..seed.len) |n| {
        if (decodeAnimation(testing.allocator, seed[0..n], .{})) |a| a.deinit(testing.allocator) else |_| {}
    }
    for (0..seed.len) |i| for ([_]u8{ 0x01, 0x80 }) |x| {
        @memcpy(buf[0..seed.len], seed);
        buf[i] ^= x;
        fixCrcs(buf[0..seed.len]);
        if (decodeAnimation(testing.allocator, buf[0..seed.len], .{ .max_pixels = 1 << 16, .max_total_pixels = 1 << 18 })) |a| a.deinit(testing.allocator) else |_| {}
    };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const a = try decodeAnimation(gpa, @embedFile("testdata/apng/dispose.png"), .{});
            a.deinit(gpa);
        }
    }.run, .{});
}
