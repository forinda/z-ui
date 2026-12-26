// SPDX-License-Identifier: MIT

//! OpenEXR decoding (#971): single-part scanline and tiled files of
//! half, float (and uint) channels, to linear light and, through
//! `tonemap.zig`, premultiplied sRGB pixels.
//!
//! Spec: OpenEXR's file layout (https://openexr.com/en/latest/OpenEXRFileLayout.html)
//! and its compression notes; PIZ and PXR24 as OpenEXR's ImfPizCompressor,
//! ImfWav, ImfHuf and ImfPxr24Compressor write them. The magic
//! 0x762f3101, a version (2) with flags (tiled; long names; deep and
//! multipart `Unsupported`), the header's attributes (`channels`,
//! `compression`, `dataWindow`, `displayWindow`, `tiles`), then the
//! offset table and the chunks: scanline blocks (1, 16 or 32 lines by
//! compression) or level-0 tiles, each its lines' channels in the
//! channel list's (alphabetical) order. A chunk as long as its pixels
//! is stored raw whatever the compression.
//!
//! Compressions: none; RLE and ZIPS/ZIP (zlib through `inflate.zig`),
//! both then a byte predictor and the two halves interleaved; PIZ (a
//! bitmap of the 16-bit values used, a table onto 0..n, OpenEXR's
//! Haar-like wavelet per channel, and its canonical Huffman code with
//! runs); PXR24 (floats cut to 24 bits, each channel's line differenced
//! into byte planes, zlib).
//!
//! The data window is placed in the display window (what the image is):
//! pixels it doesn't cover are transparent. R, G and B (or Y) and A are
//! read; other channels skipped. Colour is stored premultiplied by A
//! (OpenEXR's convention); for display it's divided out and tone-mapped.
//!
//! Untrusted input: the data and display windows capped by
//! `Options.max_pixels` before memory is taken, every attribute, the
//! offset table and each chunk checked against the file; a chunk that's
//! missing, lies about its place or doesn't decode is left transparent
//! (OpenEXR's readers throw), so a file cut short keeps the chunks it
//! gave. PIZ's Huffman work is bounded by its bits and output.
//!
//! ponytail: B44, B44A, DWAA and DWAB, subsampled channels (YC) and
//! multipart and deep files `Unsupported`; mipmapped and ripmapped files
//! read at level 0 only; Huffman codes decoded a bit at a time (no
//! table); a channel's layer prefix ("diffuse.R") not read.

const std = @import("std");
const png = @import("png.zig");
const tonemap = @import("tonemap.zig");
const inflate = @import("inflate.zig");

/// Why an OpenEXR file couldn't be decoded.
pub const Error = error{
    /// Not one: a bad magic, version or header.
    Malformed,
    /// Deep, multipart, subsampled, B44 or DWA files, or no colour.
    Unsupported,
    /// Bigger than the caller allows (`Options.max_pixels`).
    TooLarge,
} || std.mem.Allocator.Error;

/// A decoded image: premultiplied 0xAARRGGBB pixels, rows top first.
pub const Image = png.Image;

/// How much `decode` takes on.
pub const Options = struct {
    /// The most pixels the display window, and the data window, may
    /// have (64 Mi: 8192 × 8192).
    max_pixels: u64 = 1 << 26,
};

/// Linear light as stored: red, green, blue premultiplied by alpha,
/// four floats a pixel, rows top first.
pub const Linear = struct {
    width: u32,
    height: u32,
    rgba: []f32,

    pub fn deinit(l: Linear, gpa: std.mem.Allocator) void {
        gpa.free(l.rgba);
    }
};

/// Whether `bytes` start as OpenEXR: its magic number.
pub fn isExr(bytes: []const u8) bool {
    return bytes.len >= 4 and std.mem.readInt(u32, bytes[0..4], .little) == 20000630;
}

/// The most channels read.
pub const max_channels = 64;

const PixelType = enum(u32) { uint = 0, half = 1, float = 2 };

fn typeSize(t: PixelType) u32 {
    return if (t == .half) 2 else 4;
}

const Channel = struct { name: []const u8, kind: PixelType };

const Box = struct {
    x0: i64,
    y0: i64,
    x1: i64,
    y1: i64,
    fn width(b: Box) u64 {
        return @intCast(b.x1 - b.x0 + 1);
    }
    fn height(b: Box) u64 {
        return @intCast(b.y1 - b.y0 + 1);
    }
};

const Header = struct {
    channels: [max_channels]Channel = undefined,
    count: usize = 0,
    compression: u8 = 255,
    data: ?Box = null,
    display: ?Box = null,
    tiles: ?[2]u64 = null,
    /// Where the offset table starts.
    table: usize = 0,
};

const Reader = struct {
    b: []const u8,
    at: usize,
    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.b.len - r.at) return error.Malformed;
        defer r.at += n;
        return r.b[r.at..][0..n];
    }
    fn int(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
    /// A NUL-ended string of at most `max` bytes.
    fn name(r: *Reader, max: usize) Error![]const u8 {
        const end = std.mem.indexOfScalarPos(u8, r.b, r.at, 0) orelse return error.Malformed;
        if (end - r.at > max) return error.Malformed;
        defer r.at = end + 1;
        return r.b[r.at..end];
    }
};

fn parseHeader(bytes: []const u8) Error!Header {
    if (!isExr(bytes) or bytes.len < 8) return error.Malformed;
    const version = std.mem.readInt(u32, bytes[4..8], .little);
    if (version & 0xff != 2) return error.Malformed;
    if (version & (0x800 | 0x1000) != 0) return error.Unsupported; // deep, multipart
    const tiled = version & 0x200 != 0;
    const max_name: usize = if (version & 0x400 != 0) 255 else 31;
    var r: Reader = .{ .b = bytes, .at = 8 };
    var h: Header = .{};
    while (true) {
        const name = try r.name(max_name);
        if (name.len == 0) break;
        const typ = try r.name(max_name);
        const size = try r.int(i32);
        if (size < 0) return error.Malformed;
        var v: Reader = .{ .b = try r.take(@intCast(size)), .at = 0 };
        _ = typ;
        if (std.mem.eql(u8, name, "channels")) {
            h.count = 0;
            while (true) {
                const cn = try v.name(max_name);
                if (cn.len == 0) break;
                const kind = try v.int(u32);
                _ = try v.take(4); // pLinear, reserved
                const xs = try v.int(i32);
                const ys = try v.int(i32);
                if (kind > 2) return error.Malformed;
                if (xs != 1 or ys != 1) return error.Unsupported;
                if (h.count == max_channels) return error.Unsupported;
                h.channels[h.count] = .{ .name = cn, .kind = @fromBackingInt(@intCast(kind)) };
                h.count += 1;
            }
        } else if (std.mem.eql(u8, name, "compression")) {
            h.compression = (try v.take(1))[0];
        } else if (std.mem.eql(u8, name, "dataWindow") or std.mem.eql(u8, name, "displayWindow")) {
            const b: Box = .{ .x0 = try v.int(i32), .y0 = try v.int(i32), .x1 = try v.int(i32), .y1 = try v.int(i32) };
            if (b.x1 < b.x0 or b.y1 < b.y0) return error.Malformed;
            if (name[1] == 'a') h.data = b else h.display = b;
        } else if (std.mem.eql(u8, name, "tiles")) {
            const tx = try v.int(u32);
            const ty = try v.int(u32);
            const mode = (try v.take(1))[0] & 0xf;
            if (tx == 0 or ty == 0 or mode > 2) return error.Malformed;
            h.tiles = .{ tx, ty };
        }
    }
    if (h.count == 0 or h.data == null or h.display == null or h.compression == 255) return error.Malformed;
    if (tiled != (h.tiles != null)) return error.Malformed;
    if (h.compression > 9) return error.Malformed;
    if (h.compression > 5) return error.Unsupported; // B44, B44A, DWAA, DWAB
    h.table = r.at;
    return h;
}

/// Lines in a scanline chunk, by compression.
fn linesOf(compression: u8) u64 {
    return switch (compression) {
        3, 5 => 16,
        4 => 32,
        else => 1,
    };
}

const Picks = struct { r: ?usize = null, g: ?usize = null, b: ?usize = null, a: ?usize = null, y: ?usize = null };

fn picks(h: *const Header) Error!Picks {
    var p: Picks = .{};
    for (h.channels[0..h.count], 0..) |c, i| {
        if (c.name.len != 1) continue;
        switch (c.name[0]) {
            'R' => p.r = i,
            'G' => p.g = i,
            'B' => p.b = i,
            'A' => p.a = i,
            'Y' => p.y = i,
            else => {},
        }
    }
    const rgb = p.r != null and p.g != null and p.b != null;
    if (!rgb and p.y == null) return error.Unsupported;
    if (rgb) p.y = null;
    return p;
}

/// Decodes an OpenEXR file, tone-mapped for display.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    var img: Image = undefined;
    try decodeInto(gpa, bytes, opts, .{ .image = &img });
    return img;
}

/// Decodes an OpenEXR file to linear light, as stored.
pub fn decodeLinear(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Linear {
    var l: Linear = undefined;
    try decodeInto(gpa, bytes, opts, .{ .linear = &l });
    return l;
}

const Out = union(enum) { image: *Image, linear: *Linear };

fn decodeInto(gpa: std.mem.Allocator, bytes: []const u8, opts: Options, out: Out) Error!void {
    const h = try parseHeader(bytes);
    const p = try picks(&h);
    const dw = h.data.?;
    const disp = h.display.?;
    // Sides up to 2^32 each: within u32 and their products saturated.
    for ([_]Box{ disp, dw }) |b| {
        if (b.width() > std.math.maxInt(u32) or b.height() > std.math.maxInt(u32)) return error.TooLarge;
        if (b.width() *| b.height() > opts.max_pixels) return error.TooLarge;
    }
    const width: u32 = @intCast(disp.width());
    const height: u32 = @intCast(disp.height());
    const n: usize = @intCast(@as(u64, width) * height);
    var pixels: []u32 = &.{};
    var rgba: []f32 = &.{};
    switch (out) {
        .image => pixels = try gpa.alloc(u32, n),
        .linear => rgba = try gpa.alloc(f32, n * 4),
    }
    errdefer {
        gpa.free(pixels);
        gpa.free(rgba);
    }
    @memset(pixels, 0);
    @memset(rgba, 0);
    var scratch: Scratch = .{ .gpa = gpa };
    defer scratch.deinit();

    var pixel_bytes: u64 = 0;
    for (h.channels[0..h.count]) |c| pixel_bytes += typeSize(c.kind);
    const dww = dw.width();
    const dwh = dw.height();
    // The chunks: scanline blocks or level-0 tiles, by the offset table.
    const tw, const th = h.tiles orelse .{ dww, linesOf(h.compression) };
    const nx_tiles = (dww + tw - 1) / tw;
    const ny_tiles = (dwh + th - 1) / th;
    const chunks = nx_tiles * ny_tiles;
    var k: u64 = 0;
    while (k < chunks) : (k += 1) {
        const entry = h.table + k * 8;
        if (entry + 8 > bytes.len) break; // the table cut short
        const at = std.mem.readInt(u64, bytes[entry..][0..8], .little);
        const ti = k % nx_tiles;
        const tj = k / nx_tiles;
        const x0 = ti * tw;
        const y0 = tj * th;
        const nx = @min(tw, dww - x0);
        const ny = @min(th, dwh - y0);
        const raw = try chunk(&scratch, bytes, at, &h, ti, tj, x0, y0, nx, ny, pixel_bytes) orelse continue;
        // Place the block's lines.
        const line = nx * pixel_bytes;
        for (0..@intCast(ny)) |ly| {
            const fy = dw.y0 + @as(i64, @intCast(y0 + ly));
            if (fy < disp.y0 or fy > disp.y1) continue;
            const row = raw[ly * line ..][0..@intCast(line)];
            for (0..@intCast(nx)) |lx| {
                const fx = dw.x0 + @as(i64, @intCast(x0 + lx));
                if (fx < disp.x0 or fx > disp.x1) continue;
                var v: [4]f32 = .{ 0, 0, 0, 1 };
                if (p.y) |c| {
                    v[0] = sampleOf(&h, row, nx, c, lx);
                    v[1] = v[0];
                    v[2] = v[0];
                } else {
                    v[0] = sampleOf(&h, row, nx, p.r.?, lx);
                    v[1] = sampleOf(&h, row, nx, p.g.?, lx);
                    v[2] = sampleOf(&h, row, nx, p.b.?, lx);
                }
                if (p.a) |c| v[3] = sampleOf(&h, row, nx, c, lx);
                const o: usize = @intCast((fy - disp.y0) * @as(i64, width) + (fx - disp.x0));
                switch (out) {
                    .linear => @memcpy(rgba[4 * o ..][0..4], &v),
                    .image => pixels[o] = display(v),
                }
            }
        }
    }
    switch (out) {
        .image => |img| img.* = .{ .width = width, .height = height, .pixels = pixels },
        .linear => |l| l.* = .{ .width = width, .height = height, .rgba = rgba },
    }
}

/// A premultiplied linear pixel for display: alpha divided out, tone-
/// mapped, premultiplied again.
fn display(v: [4]f32) u32 {
    const a = v[3];
    if (!(a > 0)) return 0;
    // By the alpha as stored, past one too; `tonemap` holds the result's.
    const inv = 1 / a;
    return tonemap.pixel(v[0] * inv, v[1] * inv, v[2] * inv, a);
}

/// Channel `c`'s sample at `x` of a block line (channels one after
/// another, each `nx` samples).
fn sampleOf(h: *const Header, row: []const u8, nx: u64, c: usize, x: usize) f32 {
    var off: u64 = 0;
    for (h.channels[0..c]) |ch| off += nx * typeSize(ch.kind);
    const ch = h.channels[c];
    const at: usize = @intCast(off + x * typeSize(ch.kind));
    return switch (ch.kind) {
        .half => @floatCast(@as(f16, @bitCast(std.mem.readInt(u16, row[at..][0..2], .little)))),
        .float => @bitCast(std.mem.readInt(u32, row[at..][0..4], .little)),
        .uint => @floatFromInt(std.mem.readInt(u32, row[at..][0..4], .little)),
    };
}

/// The most a chunk's pixels may outnumber its bytes (RLE's 64 aside).
const max_ratio = 2048;

/// The most bytes of pixels a chunk may hold (256 MiB: a 32-line block
/// of 2 million float RGBA pixels).
pub const max_chunk = 256 << 20;

/// What decoding a chunk reuses.
const Scratch = struct {
    gpa: std.mem.Allocator,
    raw: []u8 = &.{},
    /// PIZ's tables, made the first time.
    piz: ?*Piz = null,

    fn deinit(s: *Scratch) void {
        s.gpa.free(s.raw);
        if (s.piz) |p| s.gpa.destroy(p);
    }
};

const Piz = struct {
    lut: [65536]u16,
    bitmap: [8192]u8,
    lengths: [65537]u8,
    symbols: [65537]u32,
};

/// A chunk's pixels, raw; null when it's missing, misplaced or doesn't
/// decode.
fn chunk(s: *Scratch, bytes: []const u8, at: u64, h: *const Header, ti: u64, tj: u64, x0: u64, y0: u64, nx: u64, ny: u64, pixel_bytes: u64) std.mem.Allocator.Error!?[]const u8 {
    if (at < h.table or at >= bytes.len) return null;
    var r: Reader = .{ .b = bytes, .at = @intCast(at) };
    if (h.tiles != null) {
        const tx = r.int(i32) catch return null;
        const ty = r.int(i32) catch return null;
        const lx = r.int(i32) catch return null;
        const ly = r.int(i32) catch return null;
        if (tx != ti or ty != tj or lx != 0 or ly != 0) return null;
    } else {
        const y = r.int(i32) catch return null;
        if (y != h.data.?.y0 + @as(i64, @intCast(y0))) return null;
    }
    _ = x0;
    const size = r.int(i32) catch return null;
    if (size < 0) return null;
    const data = r.take(@intCast(size)) catch return null;
    // At most `max_chunk` bytes of pixels, and no more than its codec
    // could make of its bytes: RLE 64 to 1, the others about 1400
    // (zlib's 1032, PIZ's runs about 410), so a block claiming more is
    // refused before its room is taken.
    const raw64 = nx *| ny *| pixel_bytes;
    if (raw64 > max_chunk) return null;
    const raw_size: usize = @intCast(raw64);
    if (data.len == raw_size) return data;
    const ratio: usize = if (h.compression == 1) 64 else max_ratio;
    if (h.compression == 0 or raw_size > data.len *| ratio +| 65536) return null;
    if (s.raw.len < raw_size) {
        s.gpa.free(s.raw);
        s.raw = &.{};
        s.raw = try s.gpa.alloc(u8, raw_size);
    }
    const raw = s.raw[0..raw_size];
    const ok = switch (h.compression) {
        0 => false,
        1 => try rle(s.gpa, data, raw),
        2, 3 => try zip(s.gpa, data, raw),
        4 => try piz(s, data, raw, h, nx, ny),
        5 => try pxr24(s.gpa, data, raw, h, nx, ny),
        else => false,
    };
    return if (ok) raw else null;
}

/// The byte predictor and the interleave that RLE and ZIP leave.
fn unpredict(t: []u8, out: []u8) void {
    for (1..t.len) |i| t[i] = t[i - 1] +% t[i] -% 128;
    const half = (t.len + 1) / 2;
    for (out, 0..) |*o, i| o.* = if (i % 2 == 0) t[i / 2] else t[half + i / 2];
}

/// OpenEXR's RLE: a negative count −n is n bytes as they are, else the
/// next byte n + 1 times; exactly `raw`'s length.
fn rle(gpa: std.mem.Allocator, src: []const u8, raw: []u8) std.mem.Allocator.Error!bool {
    const t = try gpa.alloc(u8, raw.len);
    defer gpa.free(t);
    var i: usize = 0;
    var o: usize = 0;
    while (i < src.len) {
        const c: i8 = @bitCast(src[i]);
        i += 1;
        if (c < 0) {
            const k: usize = @intCast(-@as(i16, c));
            if (k > src.len - i or k > t.len - o) return false;
            @memcpy(t[o..][0..k], src[i..][0..k]);
            i += k;
            o += k;
        } else {
            const k: usize = @as(usize, @intCast(c)) + 1;
            if (i >= src.len or k > t.len - o) return false;
            @memset(t[o..][0..k], src[i]);
            i += 1;
            o += k;
        }
    }
    if (o != t.len) return false;
    unpredict(t, raw);
    return true;
}

fn zip(gpa: std.mem.Allocator, src: []const u8, raw: []u8) std.mem.Allocator.Error!bool {
    const t = inflate.zlib(gpa, src, raw.len) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
    defer gpa.free(t);
    if (t.len != raw.len) return false;
    unpredict(t, raw);
    return true;
}

fn pxr24(gpa: std.mem.Allocator, src: []const u8, raw: []u8, h: *const Header, nx: u64, ny: u64) std.mem.Allocator.Error!bool {
    var planes: u64 = 0;
    for (h.channels[0..h.count]) |c| planes += switch (c.kind) {
        .half => 2,
        .float => 3,
        .uint => 4,
    };
    const want: usize = @intCast(planes * nx * ny);
    const t = inflate.zlib(gpa, src, want) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
    defer gpa.free(t);
    if (t.len != want) return false;
    var in: usize = 0;
    var o: usize = 0;
    const w: usize = @intCast(nx);
    for (0..@intCast(ny)) |_| for (h.channels[0..h.count]) |c| {
        const np: usize = switch (c.kind) {
            .half => 2,
            .float => 3,
            .uint => 4,
        };
        var acc: u32 = 0;
        for (0..w) |x| {
            var d: u32 = 0;
            for (0..np) |k| d = d << 8 | t[in + k * w + x];
            acc +%= d;
            switch (c.kind) {
                .half => {
                    std.mem.writeInt(u16, raw[o..][0..2], @truncate(acc), .little);
                    o += 2;
                },
                .float => {
                    std.mem.writeInt(u32, raw[o..][0..4], acc << 8, .little);
                    o += 4;
                },
                .uint => {
                    std.mem.writeInt(u32, raw[o..][0..4], acc, .little);
                    o += 4;
                },
            }
        }
        in += np * w;
    };
    return true;
}

// --- PIZ ----------------------------------------------------------------

fn piz(s: *Scratch, src: []const u8, raw: []u8, h: *const Header, nx: u64, ny: u64) std.mem.Allocator.Error!bool {
    if (s.piz == null) s.piz = try s.gpa.create(Piz);
    const t = s.piz.?;
    var r: Reader = .{ .b = src, .at = 0 };
    const lo = r.int(u16) catch return false;
    const hi = r.int(u16) catch return false;
    if (lo >= 8192 or hi >= 8192) return false;
    @memset(&t.bitmap, 0);
    if (lo <= hi) @memcpy(t.bitmap[lo .. @as(usize, hi) + 1], r.take(@as(usize, hi) - lo + 1) catch return false);
    // The reverse table: n values onto those the bitmap has (0 always).
    var k: usize = 0;
    for (0..65536) |i| {
        if (i == 0 or t.bitmap[i >> 3] & (@as(u8, 1) << @intCast(i & 7)) != 0) {
            t.lut[k] = @intCast(i);
            k += 1;
        }
    }
    @memset(t.lut[k..], 0);
    const max_value: u16 = @intCast(k - 1);
    const len = r.int(i32) catch return false;
    if (len < 0) return false;
    const huf = r.take(@intCast(len)) catch return false;
    const n = raw.len / 2;
    const buf = try s.gpa.alloc(u16, n);
    defer s.gpa.free(buf);
    hufDecode(t, huf, buf) catch return false;
    // Each channel's plane, each of its 16-bit parts.
    var start: usize = 0;
    const w: usize = @intCast(nx);
    const hgt: usize = @intCast(ny);
    for (h.channels[0..h.count]) |c| {
        const size: usize = typeSize(c.kind) / 2;
        for (0..size) |j| wav2Decode(buf[start + j ..], w, size, hgt, w * size, max_value);
        start += w * hgt * size;
    }
    for (buf) |*v| v.* = t.lut[v.*];
    // Back into lines: each line, each channel's part of it.
    var o: usize = 0;
    var plane: usize = 0;
    for (0..hgt) |y| {
        plane = 0;
        for (h.channels[0..h.count]) |c| {
            const run_len = w * typeSize(c.kind) / 2;
            for (buf[plane + y * run_len ..][0..run_len]) |v| {
                std.mem.writeInt(u16, raw[o..][0..2], v, .little);
                o += 2;
            }
            plane += run_len * hgt;
        }
    }
    return true;
}

fn wdec14(l: u16, h: u16) [2]u16 {
    const ls: i32 = @as(i16, @bitCast(l));
    const hi: i32 = @as(i16, @bitCast(h));
    const ai = ls + (hi & 1) + (hi >> 1);
    const a: i16 = @truncate(ai);
    const b: i16 = @truncate(ai - hi);
    return .{ @bitCast(a), @bitCast(b) };
}

fn wdec16(l: u16, h: u16) [2]u16 {
    const m: i32 = l;
    const d: i32 = h;
    const bb = (m - (d >> 1)) & 0xffff;
    const aa = (d + bb - 32768) & 0xffff;
    return .{ @intCast(aa), @intCast(bb) };
}

/// OpenEXR's 2D wavelet undone over `nx` × `ny` values `ox` and `oy`
/// apart (ImfWav.cpp's wav2Decode).
fn wav2Decode(in: []u16, nx: usize, ox: usize, ny: usize, oy: usize, mx: u16) void {
    const dec = if (mx < (1 << 14)) &wdec14 else &wdec16;
    const n = @min(nx, ny);
    var p: usize = 1;
    while (p <= n) p <<= 1;
    p >>= 1;
    var p2 = p;
    p >>= 1;
    while (p >= 1) {
        const oy1 = oy * p;
        const oy2 = oy * p2;
        const ox1 = ox * p;
        const ox2 = ox * p2;
        var py: usize = 0;
        const ey = oy * (ny - p2);
        while (py <= ey) : (py += oy2) {
            var px = py;
            const ex = py + ox * (nx - p2);
            while (px <= ex) : (px += ox2) {
                const p01 = px + ox1;
                const p10 = px + oy1;
                const p11 = p10 + ox1;
                const a = dec(in[px], in[p10]);
                const b = dec(in[p01], in[p11]);
                const c = dec(a[0], b[0]);
                const d = dec(a[1], b[1]);
                in[px] = c[0];
                in[p01] = c[1];
                in[p10] = d[0];
                in[p11] = d[1];
            }
            if (nx & p != 0) {
                const p10 = px + oy1;
                const a = dec(in[px], in[p10]);
                in[px] = a[0];
                in[p10] = a[1];
            }
        }
        if (ny & p != 0) {
            var px = py;
            const ex = py + ox * (nx - p2);
            while (px <= ex) : (px += ox2) {
                const p01 = px + ox1;
                const a = dec(in[px], in[p01]);
                in[px] = a[0];
                in[p01] = a[1];
            }
        }
        p2 = p;
        p >>= 1;
    }
}

const max_code = 58;

/// Big-endian bits from bytes.
const BitReader = struct {
    b: []const u8,
    bit: u64 = 0,
    fn get(r: *BitReader, n: u6) error{Malformed}!u32 {
        var v: u32 = 0;
        for (0..n) |_| {
            if (r.bit >= @as(u64, r.b.len) * 8) return error.Malformed;
            v = (v << 1) | ((r.b[@intCast(r.bit / 8)] >> @intCast(7 - r.bit % 8)) & 1);
            r.bit += 1;
        }
        return v;
    }
};

/// OpenEXR's Huffman stream (ImfHuf.cpp) into exactly `out`.
fn hufDecode(t: *Piz, src: []const u8, out: []u16) error{Malformed}!void {
    if (src.len == 0) {
        if (out.len != 0) return error.Malformed;
        return;
    }
    if (src.len < 20) return error.Malformed;
    const im = std.mem.readInt(u32, src[0..4], .little);
    const iM = std.mem.readInt(u32, src[4..8], .little);
    const nbits = std.mem.readInt(u32, src[12..16], .little);
    if (im > iM or iM >= 65537) return error.Malformed;
    // The code lengths, 6 bits each, runs of zeros 59..63.
    @memset(&t.lengths, 0);
    var table: BitReader = .{ .b = src[20..] };
    var sym: u32 = im;
    while (sym <= iM) {
        const l = try table.get(6);
        if (l >= 59) {
            const run = if (l == 63) (try table.get(8)) + 6 else l - 59 + 2;
            if (sym + run > iM + 1) return error.Malformed;
            sym += run;
            continue;
        }
        t.lengths[sym] = @intCast(l);
        sym += 1;
    }
    const data_at = 20 + (table.bit + 7) / 8;
    if (@as(u64, nbits) > (src.len - data_at) * 8) return error.Malformed;
    // Canonical codes, longest first (hufCanonicalCodeTable).
    var count: [max_code + 1]u64 = @splat(0);
    for (t.lengths[im .. iM + 1]) |l| count[l] += 1;
    var base: [max_code + 1]u64 = @splat(0);
    var c: u64 = 0;
    var l: usize = max_code;
    while (l > 0) : (l -= 1) {
        base[l] = c;
        c = (c + count[l]) >> 1;
        if (base[l] + count[l] > @as(u64, 1) << @intCast(l)) return error.Malformed;
    }
    // Symbols by length, then by value: each length's codes in order.
    var first: [max_code + 2]u32 = @splat(0);
    for (1..max_code + 1) |k| first[k + 1] = first[k] + @as(u32, @intCast(count[k]));
    var fill = first;
    for (im..iM + 1) |s| {
        const len = t.lengths[s];
        if (len == 0) continue;
        t.symbols[fill[len]] = @intCast(s);
        fill[len] += 1;
    }
    var data: BitReader = .{ .b = src[data_at..] };
    var o: usize = 0;
    var v: u64 = 0;
    var len: usize = 0;
    while (data.bit < nbits) {
        v = v << 1 | try data.get(1);
        len += 1;
        if (len > max_code) return error.Malformed;
        if (count[len] == 0 or v < base[len] or v - base[len] >= count[len]) continue;
        const s = t.symbols[first[len] + @as(u32, @intCast(v - base[len]))];
        v = 0;
        len = 0;
        if (s == iM) { // a run of the last value
            if (data.bit + 8 > nbits) return error.Malformed;
            const run = try data.get(8);
            if (o == 0 or run > out.len - o) return error.Malformed;
            @memset(out[o..][0..run], out[o - 1]);
            o += run;
        } else {
            if (o >= out.len) return error.Malformed;
            out[o] = @intCast(s);
            o += 1;
        }
    }
    if (len != 0 or o != out.len) return error.Malformed;
}

// --- Tests --------------------------------------------------------------

const testing = std.testing;

/// Our decode against ffmpeg's (planes G, B, R, A as floats, or Y):
/// floats exactly; halves as ffmpeg gives them, held to 0..1 in 16 bits.
fn expectFfmpeg(comptime name: []const u8, comptime planes: []const u8, comptime half_precision: bool) !void {
    const file = @embedFile("testdata/exr/" ++ name ++ ".exr");
    const ref = @embedFile("testdata/exr/" ++ name ++ ".f32");
    const l = try decodeLinear(testing.allocator, file, .{});
    defer l.deinit(testing.allocator);
    const n = @as(usize, l.width) * l.height;
    try testing.expectEqual(n * planes.len * 4, ref.len);
    for (planes, 0..) |c, k| for (0..n) |i| {
        const want: f32 = @bitCast(std.mem.readInt(u32, ref[(k * n + i) * 4 ..][0..4], .little));
        const ch: usize = switch (c) {
            'R', 'Y' => 0,
            'G' => 1,
            'B' => 2,
            else => 3,
        };
        const got = l.rgba[4 * i + ch];
        const ok = if (half_precision) @abs(std.math.clamp(got, 0, 1) - want) <= 1e-3 else got == want;
        if (!ok) {
            std.debug.print("{s}: pixel {d} {c} want {d} got {d}\n", .{ name, i, c, want, got });
            return error.TestExpectedEqual;
        }
    };
}

test "exr (#971): uncompressed-in-chunk, RLE, ZIPS, ZIP, PIZ and PXR24, scanlines and tiles, read as ffmpeg reads them" {
    try expectFfmpeg("piz_float", "GBR", false);
    try expectFfmpeg("pxr24_float", "GBR", false);
    try expectFfmpeg("tiled_zip", "GBR", false);
    try expectFfmpeg("zips_float", "GBRA", false);
    try expectFfmpeg("piz_half", "GBRA", true);
    try expectFfmpeg("pxr24_half", "GBRA", true);
    try expectFfmpeg("rle_half", "GBRA", true);
    try expectFfmpeg("tiled_piz", "GBRA", true);
    try expectFfmpeg("zip_y", "Y", true);
    try expectFfmpeg("window", "GBRA", true);
    // PIZ whose every chunk is compressed (the noisy ones above store
    // some raw: PIZ came out larger).
    try expectFfmpeg("piz_smooth_half", "GBRA", true);
    try expectFfmpeg("piz_smooth_float", "GBR", false);
    try expectFfmpeg("piz_tiled_smooth", "GBRA", true);
    // ffmpeg's own files (an encoder apart from ours).
    inline for (.{ "none", "rle", "zip1", "zip16" }) |c| {
        try expectFfmpeg("ff_" ++ c ++ "_float", "GBRA", false);
        try expectFfmpeg("ff_" ++ c ++ "_half", "GBRA", true);
    }
}

test "exr (#971): tiles as their scanlines; mixed half and float channels each as its own; a data window in its display window" {
    const gpa = testing.allocator;
    const read = struct {
        fn f(comptime name: []const u8) !Linear {
            return decodeLinear(testing.allocator, @embedFile("testdata/exr/" ++ name ++ ".exr"), .{});
        }
    }.f;
    const ph = try read("piz_half");
    defer ph.deinit(gpa);
    const pf = try read("piz_float");
    defer pf.deinit(gpa);
    const tp = try read("tiled_piz");
    defer tp.deinit(gpa);
    try testing.expectEqualSlices(f32, ph.rgba, tp.rgba);
    const tz = try read("tiled_zip");
    defer tz.deinit(gpa);
    try testing.expectEqualSlices(f32, pf.rgba, tz.rgba);
    // R and B half, G float.
    const m = try read("mixed");
    defer m.deinit(gpa);
    for (0..m.rgba.len / 4) |i| {
        try testing.expectEqual(ph.rgba[4 * i], m.rgba[4 * i]);
        try testing.expectEqual(pf.rgba[4 * i + 1], m.rgba[4 * i + 1]);
        try testing.expectEqual(ph.rgba[4 * i + 2], m.rgba[4 * i + 2]);
        try testing.expectEqual(@as(f32, 1), m.rgba[4 * i + 3]);
    }
    // The data window from (3, 4) in a display window 3 wider, 2 taller.
    const w = try read("window");
    defer w.deinit(gpa);
    try testing.expectEqual(@as(u32, 26), w.width);
    try testing.expectEqual(@as(u32, 39), w.height);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0, 0 }, w.rgba[0..4]);
    // Display (3, 4) is the data's (3, 4): piz_half's same pixel.
    try testing.expectEqualSlices(f32, ph.rgba[4 * (4 * 23 + 3) ..][0..4], w.rgba[4 * (4 * 26 + 3) ..][0..4]);
    // For display, tone-mapped with alpha divided out.
    const img = try decode(gpa, @embedFile("testdata/exr/piz_float.exr"), .{});
    defer img.deinit(gpa);
    try testing.expectEqual(tonemap.pixel(pf.rgba[4], pf.rgba[5], pf.rgba[6], 1), img.pixels[1]);
}

fn find(file: []const u8, comptime name: []const u8) usize {
    // An attribute's value: after its name, type and size.
    const at = std.mem.indexOf(u8, file, name ++ "\x00").?;
    const type_end = std.mem.indexOfScalarPos(u8, file, at + name.len + 1, 0).?;
    return type_end + 1 + 4;
}

test "exr (#971): deep, multipart, B44, subsampled or colourless files Unsupported; a broken header Malformed" {
    const gpa = testing.allocator;
    const file = @embedFile("testdata/exr/rle_half.exr");
    const c = try gpa.dupe(u8, file);
    defer gpa.free(c);
    for ([_]u32{ 0x802, 0x1002 }) |v| {
        std.mem.writeInt(u32, c[4..8], v, .little);
        try testing.expectError(error.Unsupported, decode(gpa, c, .{}));
    }
    std.mem.writeInt(u32, c[4..8], 3, .little);
    try testing.expectError(error.Malformed, decode(gpa, c, .{}));
    std.mem.writeInt(u32, c[4..8], 0x202, .little); // tiled without tiles
    try testing.expectError(error.Malformed, decode(gpa, c, .{}));
    @memcpy(c, file);
    c[find(c, "compression")] = 6; // B44
    try testing.expectError(error.Unsupported, decode(gpa, c, .{}));
    c[find(c, "compression")] = 10;
    try testing.expectError(error.Malformed, decode(gpa, c, .{}));
    @memcpy(c, file);
    // The first channel (A) subsampled.
    const ch = find(c, "channels");
    std.mem.writeInt(i32, c[ch + 2 + 8 ..][0..4], 2, .little);
    try testing.expectError(error.Unsupported, decode(gpa, c, .{}));
    @memcpy(c, file);
    // Channels renamed: no colour left.
    for ([_]usize{ ch, ch + 18, ch + 36, ch + 54 }) |k| c[k] = 'Q';
    try testing.expectError(error.Unsupported, decode(gpa, c, .{}));
    @memcpy(c, file);
    // A data window upside down.
    const dw = find(c, "dataWindow");
    std.mem.writeInt(i32, c[dw + 12 ..][0..4], -5, .little);
    try testing.expectError(error.Malformed, decode(gpa, c, .{}));
    try testing.expectError(error.TooLarge, decode(gpa, file, .{ .max_pixels = 800 }));
    try testing.expect(isExr(file) and !isExr("\x76\x2f\x31"));
}

test "exr (#971): an offset past the file, a misplaced chunk or one that doesn't decode is transparent; a cut file keeps its chunks" {
    const gpa = testing.allocator;
    const file = @embedFile("testdata/exr/pxr24_half.exr");
    const whole = try decodeLinear(gpa, file, .{});
    defer whole.deinit(gpa);
    const h = try parseHeader(file);
    const c = try gpa.dupe(u8, file);
    defer gpa.free(c);
    const block = 23 * 16 * 4; // a PXR24 block's 16 lines
    {
        // The second chunk's offset past the file.
        std.mem.writeInt(u64, c[h.table + 8 ..][0..8], 1 << 40, .little);
        const l = try decodeLinear(gpa, c, .{});
        defer l.deinit(gpa);
        try testing.expectEqualSlices(f32, whole.rgba[0..block], l.rgba[0..block]);
        for (l.rgba[block .. 2 * block]) |v| try testing.expectEqual(@as(f32, 0), v);
        try testing.expectEqualSlices(f32, whole.rgba[2 * block ..], l.rgba[2 * block ..]);
    }
    @memcpy(c, file);
    {
        // The first chunk says it's line 3; its zlib broken in the second.
        const first = std.mem.readInt(u64, c[h.table..][0..8], .little);
        std.mem.writeInt(i32, c[@intCast(first)..][0..4], 3, .little);
        const second = std.mem.readInt(u64, c[h.table + 8 ..][0..8], .little);
        c[@intCast(second + 8 + 5)] ^= 0xff;
        const l = try decodeLinear(gpa, c, .{});
        defer l.deinit(gpa);
        for (l.rgba[0 .. 2 * block]) |v| try testing.expectEqual(@as(f32, 0), v);
        try testing.expectEqualSlices(f32, whole.rgba[2 * block ..], l.rgba[2 * block ..]);
    }
    {
        // Cut inside the last chunk: the two before kept.
        const third = std.mem.readInt(u64, file[h.table + 16 ..][0..8], .little);
        const l = try decodeLinear(gpa, file[0..@intCast(third + 20)], .{});
        defer l.deinit(gpa);
        try testing.expectEqualSlices(f32, whole.rgba[0 .. 2 * block], l.rgba[0 .. 2 * block]);
        for (l.rgba[2 * block ..]) |v| try testing.expectEqual(@as(f32, 0), v);
    }
}

test "exr (#971): a Huffman run past its block, before any value, or codes past their lengths are refused" {
    var t: Piz = undefined;
    var out: [4]u16 = undefined;
    // im 5, iM 6 (6 the run symbol); lengths 1 and 1; then data.
    const head = "\x05\x00\x00\x00\x06\x00\x00\x00\x02\x00\x00\x00";
    // Table: 000001 000001 (padded): 0x04 0x10.
    // Codes: 5 is 0, the run 1 (one length: in symbol order).
    // "0" then the run "1" of 3: 0 1 00000011 = 10 bits.
    try hufDecode(&t, head ++ "\x0a\x00\x00\x00\x00\x00\x00\x00\x04\x10\x40\xc0", &out);
    try testing.expectEqualSlices(u16, &.{ 5, 5, 5, 5 }, &out);
    // A run of 4 after one value: past the block.
    try testing.expectError(error.Malformed, hufDecode(&t, head ++ "\x0a\x00\x00\x00\x00\x00\x00\x00\x04\x10\x41\x00", &out));
    // A run first.
    try testing.expectError(error.Malformed, hufDecode(&t, head ++ "\x09\x00\x00\x00\x00\x00\x00\x00\x04\x10\x80\x80", &out));
    // Three codes of length 1: no room.
    const three = "\x04\x00\x00\x00\x06\x00\x00\x00\x03\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x04\x10\x40\x00";
    try testing.expectError(error.Malformed, hufDecode(&t, three, &out));
    // More bits said than there are.
    try testing.expectError(error.Malformed, hufDecode(&t, head ++ "\xff\x00\x00\x00\x00\x00\x00\x00\x04\x10\x80\xc0", &out));
}

test "exr (#971): every prefix and byte flips decode or fail, never panic; out of memory leaks nothing" {
    const gpa = testing.allocator;
    inline for (.{ "piz_smooth_half", "piz_smooth_float", "piz_tiled_smooth", "pxr24_float", "rle_half", "zips_float", "window" }) |name| {
        const file = @embedFile("testdata/exr/" ++ name ++ ".exr");
        var n: usize = 0;
        while (n < file.len) : (n += 7) {
            if (decode(gpa, file[0..n], .{})) |img| img.deinit(gpa) else |_| {}
        }
        const copy = try gpa.dupe(u8, file);
        defer gpa.free(copy);
        var prng: std.Random.DefaultPrng = .init(971);
        for (0..1200) |_| {
            const i = prng.random().uintLessThan(usize, copy.len);
            const old = copy[i];
            copy[i] ^= @as(u8, 1) << prng.random().int(u3);
            if (decode(gpa, copy, .{ .max_pixels = 1 << 14 })) |img| img.deinit(gpa) else |_| {}
            copy[i] = old;
        }
        // window.exr's large ZIP blocks grow inflate's buffer by remaps
        // that land in place or not as memory lies: a count of
        // allocations that varies (ReleaseSafe), so it's left out here.
        if (comptime std.mem.eql(u8, name, "window")) continue;
        try testing.checkAllAllocationFailures(gpa, struct {
            fn f(a: std.mem.Allocator, b: []const u8) !void {
                const img = try decode(a, b, .{});
                img.deinit(a);
            }
        }.f, .{file});
    }
}

test "exr (#971): the smooth PIZ fixtures' chunks are all compressed, so PIZ itself is what's read" {
    inline for (.{ "piz_smooth_half", "piz_smooth_float" }) |name| {
        const file = @embedFile("testdata/exr/" ++ name ++ ".exr");
        const h = try parseHeader(file);
        var pixel_bytes: u64 = 0;
        for (h.channels[0..h.count]) |c| pixel_bytes += typeSize(c.kind);
        for (0..2) |k| {
            const at: usize = @intCast(std.mem.readInt(u64, file[h.table + 8 * k ..][0..8], .little));
            const size = std.mem.readInt(i32, file[at + 4 ..][0..4], .little);
            const lines: u64 = if (k == 0) 32 else 45 - 32;
            try testing.expect(size > 0 and @as(u64, @intCast(size)) < 61 * lines * pixel_bytes);
        }
    }
}

/// OpenEXR's encoder side (ImfWav.cpp), for the round trip below.
fn wenc16(a: u16, b: u16) [2]u16 {
    const ao: i32 = (@as(i32, a) + 32768) & 0xffff;
    var m: i32 = (ao + b) >> 1;
    const d: i32 = ao - b;
    if (d < 0) m = (m + 32768) & 0xffff;
    return .{ @intCast(m), @intCast(d & 0xffff) };
}

fn wenc14(a: u16, b: u16) [2]u16 {
    const as: i32 = @as(i16, @bitCast(a));
    const bs: i32 = @as(i16, @bitCast(b));
    const m: i16 = @truncate((as + bs) >> 1);
    const d: i16 = @truncate(as - bs);
    return .{ @bitCast(m), @bitCast(d) };
}

fn wav2Encode(in: []u16, nx: usize, ox: usize, ny: usize, oy: usize, mx: u16) void {
    const enc = if (mx < (1 << 14)) &wenc14 else &wenc16;
    const n = @min(nx, ny);
    var p: usize = 1;
    var p2: usize = 2;
    while (p2 <= n) {
        const oy1 = oy * p;
        const oy2 = oy * p2;
        const ox1 = ox * p;
        const ox2 = ox * p2;
        var py: usize = 0;
        const ey = oy * (ny - p2);
        while (py <= ey) : (py += oy2) {
            var px = py;
            const ex = py + ox * (nx - p2);
            while (px <= ex) : (px += ox2) {
                const p01 = px + ox1;
                const p10 = px + oy1;
                const p11 = p10 + ox1;
                const a = enc(in[px], in[p01]);
                const b = enc(in[p10], in[p11]);
                const c = enc(a[0], b[0]);
                const d = enc(a[1], b[1]);
                in[px] = c[0];
                in[p10] = c[1];
                in[p01] = d[0];
                in[p11] = d[1];
            }
            if (nx & p != 0) {
                const p10 = px + oy1;
                const a = enc(in[px], in[p10]);
                in[px] = a[0];
                in[p10] = a[1];
            }
        }
        if (ny & p != 0) {
            var px = py;
            const ex = py + ox * (nx - p2);
            while (px <= ex) : (px += ox2) {
                const p01 = px + ox1;
                const a = enc(in[px], in[p01]);
                in[px] = a[0];
                in[p01] = a[1];
            }
        }
        p = p2;
        p2 <<= 1;
    }
}

test "exr (#971): the wavelet undoes OpenEXR's, 14-bit and 16-bit, odd sides, strided" {
    var prng: std.Random.DefaultPrng = .init(14);
    var buf: [2 * 23 * 17]u16 = undefined;
    for ([_]u16{ 1000, 16383, 16384, 20000, 40000 }) |mx| for ([_][2]usize{ .{ 23, 17 }, .{ 1, 9 }, .{ 16, 16 }, .{ 7, 1 } }) |dims| {
        const n = dims[0] * dims[1] * 2;
        for (buf[0..n]) |*v| v.* = prng.random().uintAtMost(u16, mx);
        const orig = buf;
        // Two interleaved components (a float's words), each its own.
        for (0..2) |j| wav2Encode(buf[j..n], dims[0], 2, dims[1], dims[0] * 2, mx);
        for (0..2) |j| wav2Decode(buf[j..n], dims[0], 2, dims[1], dims[0] * 2, mx);
        try testing.expectEqualSlices(u16, orig[0..n], buf[0..n]);
    };
}

test "exr (#971): colour divided by alpha before the tone map; the display window cuts the data on every side" {
    const gpa = testing.allocator;
    const file = @embedFile("testdata/exr/piz_smooth_half.exr");
    const l = try decodeLinear(gpa, file, .{});
    defer l.deinit(gpa);
    const img = try decode(gpa, file, .{});
    defer img.deinit(gpa);
    const v = l.rgba[0..4];
    try testing.expect(v[3] < 1);
    try testing.expectEqual(tonemap.pixel(v[0] / v[3], v[1] / v[3], v[2] / v[3], v[3]), img.pixels[0]);
    // A display window of (5, 6) to (30, 40) inside the data's 61 × 45.
    const c = try gpa.dupe(u8, file);
    defer gpa.free(c);
    const dw = find(c, "displayWindow");
    for ([_]i32{ 5, 6, 30, 40 }, 0..) |x, k| std.mem.writeInt(i32, c[dw + 4 * k ..][0..4], x, .little);
    const cut = try decodeLinear(gpa, c, .{});
    defer cut.deinit(gpa);
    try testing.expectEqual(@as(u32, 26), cut.width);
    try testing.expectEqual(@as(u32, 35), cut.height);
    for (0..35) |y| try testing.expectEqualSlices(f32, l.rgba[4 * ((y + 6) * 61 + 5) ..][0 .. 4 * 26], cut.rgba[4 * y * 26 ..][0 .. 4 * 26]);
}

test "exr (#971): Huffman codes past their lengths' room or ending mid-code are refused" {
    var t: Piz = undefined;
    var one: [1]u16 = undefined;
    // Three codes of length 1 (4, 5 and the run 6), one bit of data.
    try testing.expectError(error.Malformed, hufDecode(&t, "\x04\x00\x00\x00\x06\x00\x00\x00\x03\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x04\x10\x40\x00", &one));
    // 5 is "1", 6 "00", the run 7 "01": "1" then a lone "0".
    const head = "\x05\x00\x00\x00\x07\x00\x00\x00\x03\x00\x00\x00";
    try hufDecode(&t, head ++ "\x01\x00\x00\x00\x00\x00\x00\x00\x04\x20\x80\x80", &one);
    try testing.expectEqual(@as(u16, 5), one[0]);
    try testing.expectError(error.Malformed, hufDecode(&t, head ++ "\x02\x00\x00\x00\x00\x00\x00\x00\x04\x20\x80\x80", &one));
}

test "exr (#971): a chunk claiming far more pixels than its bytes could hold is refused before its room is taken" {
    // The data window 200,001 wide (its lines 1.6 MB raw, their chunks a
    // few hundred bytes): within 1 MB of memory, nothing for the chunks.
    const file = @embedFile("testdata/exr/rle_half.exr");
    var copy: [file.len]u8 = file.*;
    std.mem.writeInt(i32, copy[find(&copy, "dataWindow") + 8 ..][0..4], 200000, .little);
    var mem: [1 << 20]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&mem);
    const img = try decode(fba.allocator(), &copy, .{});
    for (img.pixels) |p| try testing.expectEqual(@as(u32, 0), p);
}

test "exr (#971): windows the whole i32 range wide are TooLarge, whatever max_pixels says; a chunk past the cap refused" {
    const gpa = testing.allocator;
    const file = @embedFile("testdata/exr/rle_half.exr");
    var copy: [file.len]u8 = file.*;
    inline for (.{ "dataWindow", "displayWindow" }) |name| {
        const at = find(&copy, name);
        for ([_]i32{ std.math.minInt(i32), std.math.minInt(i32), std.math.maxInt(i32), std.math.maxInt(i32) }, 0..) |v, k| std.mem.writeInt(i32, copy[at + 4 * k ..][0..4], v, .little);
    }
    try testing.expectError(error.TooLarge, decode(gpa, &copy, .{}));
    try testing.expectError(error.TooLarge, decode(gpa, &copy, .{ .max_pixels = std.math.maxInt(u64) }));
    // One line 2^32 wide, allowed by a caller's max_pixels: still too wide.
    copy = file.*;
    inline for (.{ "dataWindow", "displayWindow" }) |name| {
        const at = find(&copy, name);
        for ([_]i32{ std.math.minInt(i32), 0, std.math.maxInt(i32), 0 }, 0..) |v, k| std.mem.writeInt(i32, copy[at + 4 * k ..][0..4], v, .little);
    }
    try testing.expectError(error.TooLarge, decode(gpa, &copy, .{ .max_pixels = 1 << 40 }));
}

test "exr (#971 review): alpha past one is divided out as stored before it's held to one" {
    try testing.expectEqual(display(.{ 1, 1, 1, 1 }), display(.{ 2, 2, 2, 2 }));
    try testing.expectEqual(display(.{ 0.25, 0.25, 0.25, 1 }), display(.{ 0.5, 0.5, 0.5, 2 }));
    try testing.expectEqual(@as(u32, 0), display(.{ 1, 1, 1, std.math.nan(f32) }));
    try testing.expectEqual(display(.{ 0, 0, 0, 1 }), display(.{ 1, 1, 1, std.math.inf(f32) }));
}
