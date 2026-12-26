// SPDX-License-Identifier: MIT

//! TIFF decoding (#963): the first image of a TIFF file to premultiplied
//! pixels.
//!
//! Spec: TIFF Revision 6.0 (Adobe, 1992); Adobe's TIFF Technical Note 2
//! (JPEG in TIFF) and the Adobe Deflate and PostScript TechNotes; the
//! BigTIFF proposal (libtiff.org).
//!
//! A TIFF is a header (`II` little-endian or `MM` big-endian, 42 or
//! BigTIFF's 43, the first IFD's offset), then IFDs: each a count of
//! 12-byte entries (20 in BigTIFF: tag, type, count, the value or where
//! it is). The first IFD describes the first image: its size, samples
//! (bits each, how many, chunky or one plane each), how they're
//! compressed, what they mean (photometric: white or black is zero,
//! RGB, a palette, CMYK, YCbCr) and where its pieces are: strips of rows
//! or tiles, each compressed on its own (none, PackBits, LZW, Deflate,
//! CCITT fax, JPEG), maybe predicted from the sample to the left first.
//!
//! Untrusted input: every entry, offset and count is checked against the
//! file; only the first IFD is read (no chain to loop); the size is
//! capped before pixel memory is taken. A strip or tile that is missing
//! or doesn't decode is left transparent, the rest drawn.
// ponytail: pages past the first, old-style JPEG (6), Lab and CIELab,
// float and signed samples, the floating-point predictor (3, for float
// samples) and thumbnails' sub-IFDs are Unsupported or left out; CMYK
// is drawn by the naive formula, its ICC profile not applied (icc reads
// matrix/TRC profiles only); subsampled YCbCr only chunky at 8 bits,
// chroma replicated (as libtiff's RGBA reader); an ICC profile is
// applied to associated-alpha colours as they are.

const std = @import("std");
const png = @import("png.zig");
const jpeg = @import("jpeg.zig");
const icc = @import("icc.zig");
const inflate = @import("inflate.zig");
const ccitt = @import("pdf/ccitt.zig");
const Bitmap = @import("../render/Bitmap.zig");

/// Why a TIFF couldn't be decoded.
pub const Error = error{
    /// Not a TIFF, or a broken one: a bad header, IFD, entry or size.
    Malformed,
    /// Valid, but uses what this decoder doesn't (see the file's
    /// `ponytail:`), or samples nothing writes.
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

/// Whether `bytes` start as a TIFF: classic or BigTIFF, either order.
pub fn isTiff(bytes: []const u8) bool {
    if (bytes.len < 8) return false;
    if (std.mem.startsWith(u8, bytes, "II*\x00") or std.mem.startsWith(u8, bytes, "MM\x00*")) return true;
    // BigTIFF: 43, offsets of 8 bytes, 0.
    return std.mem.eql(u8, bytes[0..8], "II+\x00\x08\x00\x00\x00") or std.mem.eql(u8, bytes[0..8], "MM\x00+\x00\x08\x00\x00");
}

/// The most entries an IFD may have.
const max_entries = 4096;
/// The most samples a pixel may have.
const max_samples = 8;
/// The most chunks (strips or tiles) read.
const max_chunks = 1 << 20;

const File = struct {
    bytes: []const u8,
    endian: std.builtin.Endian,
    big: bool,

    fn int(f: File, comptime T: type, at: u64) Error!T {
        const n = @sizeOf(T);
        if (at > f.bytes.len or f.bytes.len - at < n) return error.Malformed;
        return std.mem.readInt(T, f.bytes[@intCast(at)..][0..n], f.endian);
    }
};

/// An IFD entry: its type, count and where its values are.
const Entry = struct {
    typ: u16,
    count: u64,
    at: usize,

    fn size(typ: u16) ?usize {
        return switch (typ) {
            1, 2, 6, 7 => 1,
            3, 8 => 2,
            4, 9, 11 => 4,
            5, 10, 12, 16, 17, 18 => 8,
            else => null,
        };
    }

    /// Value `i` as an unsigned number (bytes, shorts, longs, long8s).
    fn get(e: Entry, f: File, i: u64) Error!u64 {
        if (i >= e.count) return error.Malformed;
        return switch (e.typ) {
            1, 7 => try f.int(u8, e.at + i),
            3 => try f.int(u16, e.at + 2 * i),
            4, 13 => try f.int(u32, e.at + 4 * i),
            16, 18 => try f.int(u64, e.at + 8 * i),
            else => error.Malformed,
        };
    }

    fn bytesOf(e: Entry, f: File) []const u8 {
        return f.bytes[e.at..][0..@intCast(e.count)];
    }
};

const Tag = enum(u16) {
    width = 256,
    height = 257,
    bits = 258,
    compression = 259,
    photometric = 262,
    fill_order = 266,
    strip_offsets = 273,
    orientation = 274,
    samples = 277,
    rows_per_strip = 278,
    strip_counts = 279,
    planar = 284,
    t4_options = 292,
    predictor = 317,
    color_map = 320,
    tile_width = 322,
    tile_height = 323,
    tile_offsets = 324,
    tile_counts = 325,
    ink_set = 332,
    extra_samples = 338,
    sample_format = 339,
    jpeg_tables = 347,
    ycbcr_coefficients = 529,
    ycbcr_subsampling = 530,
    reference = 532,
    icc = 34675,
};

const Entries = std.EnumArray(Tag, ?Entry);

/// Reads the first IFD's entries of the tags zui reads.
fn readIfd(f: File) Error!Entries {
    var out: Entries = .initFill(null);
    const first: u64 = if (f.big) try f.int(u64, 8) else try f.int(u32, 4);
    const count: u64 = if (f.big) try f.int(u64, first) else try f.int(u16, first);
    if (count == 0 or count > max_entries) return error.Malformed;
    const entry_len: u64 = if (f.big) 20 else 12;
    const start = first + (if (f.big) @as(u64, 8) else 2);
    if (start > f.bytes.len or (f.bytes.len - start) / entry_len < count) return error.Malformed;
    for (0..@intCast(count)) |k| {
        const at = start + k * entry_len;
        const tag = try f.int(u16, at);
        const t = std.enums.fromInt(Tag, tag) orelse continue;
        const typ = try f.int(u16, at + 2);
        const n: u64 = if (f.big) try f.int(u64, at + 4) else try f.int(u32, at + 4);
        const elem = Entry.size(typ) orelse continue; // an unknown type: skipped
        const inline_len: u64 = if (f.big) 8 else 4;
        const value_at = at + (if (f.big) @as(u64, 12) else 8);
        const len = std.math.mul(u64, n, elem) catch return error.Malformed;
        const where: u64 = if (len <= inline_len) value_at else if (f.big) try f.int(u64, value_at) else try f.int(u32, value_at);
        if (where > f.bytes.len or f.bytes.len - where < len) return error.Malformed;
        out.set(t, .{ .typ = typ, .count = n, .at = @intCast(where) });
    }
    return out;
}

/// What the samples mean.
const Model = enum { white_is_zero, black_is_zero, rgb, palette, cmyk, ycbcr };

const Image_ = struct {
    width: u32,
    height: u32,
    bps: u32,
    spp: u32,
    model: Model,
    /// The samples of colour; the rest extra.
    colors: u32,
    planar: bool,
    compression: u32,
    predictor: u32,
    fill_reversed: bool,
    /// The extra sample that's alpha, and whether its colours are
    /// premultiplied by it.
    alpha: ?u32,
    associated: bool,
    /// Strips: width × rows; tiles: their size.
    chunk_w: u32,
    chunk_h: u32,
    tiled: bool,
    offsets: Entry,
    counts: ?Entry,
    subsampling: [2]u32,
    t4: u32,
    max_pixels: u64,
};

fn get(f: File, e: Entries, t: Tag, default: ?u64) Error!u64 {
    const en = e.get(t) orelse return default orelse error.Malformed;
    return en.get(f, 0);
}

/// Decodes a TIFF file's first image.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    if (!isTiff(bytes)) return error.Malformed;
    const f: File = .{ .bytes = bytes, .endian = if (bytes[0] == 'I') .little else .big, .big = bytes[2] == '+' or bytes[3] == '+' };
    const e = try readIfd(f);

    const width = try get(f, e, .width, null);
    const height = try get(f, e, .height, null);
    if (width == 0 or height == 0 or width > 1 << 24 or height > 1 << 24) return error.Malformed;
    if (width * height > opts.max_pixels) return error.TooLarge;
    const spp = try get(f, e, .samples, 1);
    if (spp == 0 or spp > max_samples) return error.Unsupported;
    const bps = try get(f, e, .bits, 1);
    if (e.get(.bits)) |b| for (1..@intCast(@min(b.count, spp))) |k| if (try b.get(f, k) != bps) return error.Unsupported;
    if (!(bps == 1 or bps == 2 or bps == 4 or bps == 8 or bps == 16)) return error.Unsupported;
    if (try get(f, e, .sample_format, 1) != 1) return error.Unsupported;

    const photometric = try get(f, e, .photometric, if (spp >= 3) 2 else 1);
    const model: Model = switch (photometric) {
        0 => .white_is_zero,
        1 => .black_is_zero,
        2 => .rgb,
        3 => .palette,
        5 => if (try get(f, e, .ink_set, 1) == 1) .cmyk else return error.Unsupported,
        6 => .ycbcr,
        else => return error.Unsupported,
    };
    const colors: u32 = switch (model) {
        .white_is_zero, .black_is_zero, .palette => 1,
        .rgb, .ycbcr => 3,
        .cmyk => 4,
    };
    if (spp < colors) return error.Unsupported;
    var alpha: ?u32 = null;
    var associated = false;
    if (e.get(.extra_samples)) |x| if (spp > colors and x.count > 0) {
        const kind = try x.get(f, 0);
        if (kind == 1 or kind == 2) {
            alpha = colors;
            associated = kind == 1;
        }
    };
    const compression = try get(f, e, .compression, 1);
    const planar = try get(f, e, .planar, 1) == 2 and spp > 1;
    const predictor = try get(f, e, .predictor, 1);
    // 3 is floating point's (ponytail); others nothing writes.
    if (predictor != 1 and predictor != 2) return error.Unsupported;
    if (predictor == 2 and bps < 8) return error.Unsupported;
    var sub: [2]u32 = .{ 1, 1 };
    if (model == .ycbcr and compression != 7) {
        if (e.get(.ycbcr_subsampling)) |s| {
            if (s.count < 2) return error.Malformed;
            sub = .{ @intCast(@min(try s.get(f, 0), 255)), @intCast(@min(try s.get(f, 1), 255)) };
        } else sub = .{ 2, 2 };
        for (sub) |v| if (v != 1 and v != 2 and v != 4) return error.Malformed;
        // Data units hold Y, Cb and Cr only: no extra samples.
        if ((sub[0] != 1 or sub[1] != 1) and (planar or bps != 8 or predictor != 1 or spp != 3)) return error.Unsupported;
    }
    switch (compression) {
        1, 2, 3, 4, 5, 7, 8, 32946, 32773 => {},
        else => return error.Unsupported,
    }
    if ((compression == 2 or compression == 3 or compression == 4) and (bps != 1 or spp != 1)) return error.Unsupported;

    const tiled = e.get(.tile_width) != null;
    const im: Image_ = .{
        .width = @intCast(width),
        .height = @intCast(height),
        .bps = @intCast(bps),
        .spp = @intCast(spp),
        .model = model,
        .colors = colors,
        .planar = planar,
        .compression = @intCast(compression),
        .predictor = @intCast(predictor),
        .fill_reversed = try get(f, e, .fill_order, 1) == 2,
        .alpha = alpha,
        .associated = associated,
        .chunk_w = if (tiled) @intCast(@min(try get(f, e, .tile_width, null), 1 << 24)) else @intCast(width),
        .chunk_h = if (tiled) @intCast(@min(try get(f, e, .tile_height, null), 1 << 24)) else @intCast(@min(try get(f, e, .rows_per_strip, height), height)),
        .tiled = tiled,
        .offsets = (if (tiled) e.get(.tile_offsets) else e.get(.strip_offsets)) orelse return error.Malformed,
        .counts = if (tiled) e.get(.tile_counts) else e.get(.strip_counts),
        .subsampling = sub,
        .t4 = @intCast(try get(f, e, .t4_options, 0) & 0xffff_ffff),
        .max_pixels = opts.max_pixels,
    };
    if (im.chunk_w == 0 or im.chunk_h == 0) return error.Malformed;
    // A tile's buffer is its whole area: held to the image budget too;
    // and all the chunks' area, padding and all, to four times the
    // image's (a 256 × 256 tile on a small image still read).
    if (@as(u64, im.chunk_w) * im.chunk_h > opts.max_pixels) return error.TooLarge;
    const counts = chunkCounts(im);
    if (counts[0] * counts[1] * im.chunk_w * im.chunk_h > 4 * width * height + (1 << 16)) return error.TooLarge;
    // A tile's left edge must start on a byte of samples.
    if (tiled and (@as(u64, im.chunk_w) * (if (planar) 1 else spp) * bps) % 8 != 0) return error.Unsupported;

    const pixels = try gpa.alloc(u32, @intCast(width * height));
    errdefer gpa.free(pixels);
    @memset(pixels, 0);
    if (compression == 7) {
        try jpegChunks(gpa, f, e, im, pixels);
    } else {
        try sampleChunks(gpa, f, e, im, pixels);
    }
    const o = try get(f, e, .orientation, 1);
    return jpeg.reorient(gpa, .{ .width = im.width, .height = im.height, .pixels = pixels }, if (o >= 1 and o <= 8) @intCast(o) else 1) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
}

/// How many chunks across and down, and in all (planes too).
fn chunkCounts(im: Image_) [3]u64 {
    const across: u64 = if (im.tiled) (@as(u64, im.width) + im.chunk_w - 1) / im.chunk_w else 1;
    const down: u64 = (@as(u64, im.height) + im.chunk_h - 1) / im.chunk_h;
    const planes: u64 = if (im.planar) im.spp else 1;
    return .{ across, down, across * down * planes };
}

/// How many bytes the chunks may read in all: twice the file's.
fn chunkBudget(f: File) u64 {
    return 2 * @as(u64, f.bytes.len) + 4096;
}

/// Chunk `k`'s bytes, or null when it's missing or past the file.
fn chunkBytes(f: File, im: Image_, k: u64) ?[]const u8 {
    if (k >= im.offsets.count) return null;
    const off = im.offsets.get(f, k) catch return null;
    if (off >= f.bytes.len) return null;
    const avail = f.bytes.len - off;
    const len: u64 = if (im.counts) |c| (c.get(f, k) catch return null) else avail;
    return f.bytes[@intCast(off)..][0..@intCast(@min(len, avail))];
}

/// The bytes of a row of `n` pixels of `samples` samples.
fn rowBytes(n: u64, samples: u64, bps: u64) u64 {
    return (n * samples * bps + 7) / 8;
}

/// Strips and tiles of samples: decompressed into the whole image's
/// samples, then made pixels.
fn sampleChunks(gpa: std.mem.Allocator, f: File, e: Entries, im: Image_, pixels: []u32) Error!void {
    const per_chunk: u64 = if (im.planar) 1 else im.spp;
    // Subsampled YCbCr is kept as full-size Y, Cb, Cr.
    const stored_spp: u64 = if (im.model == .ycbcr and (im.subsampling[0] != 1 or im.subsampling[1] != 1)) 3 else im.spp;
    const plane_row = rowBytes(im.width, if (im.planar) 1 else stored_spp, im.bps);
    const plane_len = plane_row * im.height;
    const planes: u64 = if (im.planar) im.spp else 1;
    const raw = try gpa.alloc(u8, @intCast(plane_len * planes));
    defer gpa.free(raw);
    @memset(raw, 0);
    const counts = chunkCounts(im);
    if (counts[2] > max_chunks) return error.Unsupported;
    // Each region's planes that came (a bit a plane): drawn only with
    // all of them, the rest transparent.
    const covered = try gpa.alloc(u8, @intCast(counts[0] * counts[1]));
    defer gpa.free(covered);
    @memset(covered, 0);
    const all_planes: u8 = if (im.planar) @intCast((@as(u16, 1) << @intCast(im.spp)) - 1) else 1;

    const cw = im.chunk_w;
    const ch = im.chunk_h;
    const sub = im.subsampling;
    const subsampled = sub[0] != 1 or sub[1] != 1;
    const chunk_row = if (subsampled) ((@as(u64, cw) + sub[0] - 1) / sub[0]) * (sub[0] * sub[1] + 2) else rowBytes(cw, per_chunk, im.bps);
    const chunk_rows: u64 = if (subsampled) (@as(u64, ch) + sub[1] - 1) / sub[1] else ch;
    const expect = chunk_row * chunk_rows;
    const buf = try gpa.alloc(u8, @intCast(expect));
    defer gpa.free(buf);

    var budget = chunkBudget(f);
    for (0..@intCast(counts[2])) |k| {
        const data = chunkBytes(f, im, k) orelse continue;
        // Chunks may share bytes: what they read in all is held to
        // twice the file's, the rest left transparent.
        if (data.len == 0) continue;
        if (data.len > budget) break;
        budget -= data.len;
        const plane = k / (counts[0] * counts[1]);
        const local = k % (counts[0] * counts[1]);
        const x0: u64 = (local % counts[0]) * cw;
        const y0: u64 = (local / counts[0]) * ch;
        @memset(buf, 0);
        const got = decompress(gpa, f, e, im, data, buf, cw, @intCast(@min(ch, im.height - y0))) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (got == 0) continue;
        if (im.predictor == 2) predict(buf, chunk_row, per_chunk, im.bps, f.endian);
        // Each chunk's rows into the image's.
        const rows = @min(ch, im.height - y0);
        const cols = @min(cw, im.width - x0);
        if (subsampled) {
            ycbcrUnits(buf, chunk_row, raw, plane_row, im, x0, y0, cols, rows);
        } else for (0..rows) |r| {
            const src = buf[r * chunk_row ..][0..@intCast(rowBytes(cols, per_chunk, im.bps))];
            const at = plane * plane_len + (y0 + r) * plane_row + rowBytes(x0, per_chunk, im.bps);
            @memcpy(raw[@intCast(at)..][0..src.len], src);
        }
        covered[local] |= @as(u8, 1) << @intCast(plane);
    }

    const colour: Colour = try .init(f, e, im);
    for (0..im.height) |y| for (0..im.width) |x| {
        const chunk = (y / ch) * counts[0] + (if (im.tiled) x / cw else 0);
        if (covered[chunk] != all_planes) continue;
        var s: [max_samples]u32 = @splat(0);
        for (0..@intCast(if (subsampled) 3 else im.spp)) |c| s[c] = sampleAt(raw, im, plane_row, plane_len, stored_spp, x, y, c, f.endian);
        pixels[y * im.width + x] = colour.pixel(&s, im);
    };
}

/// Sample `c` of pixel (`x`, `y`) from the image's samples.
fn sampleAt(raw: []const u8, im: Image_, plane_row: u64, plane_len: u64, stored_spp: u64, x: u64, y: u64, c: u64, endian: std.builtin.Endian) u32 {
    const per: u64 = if (im.planar) 1 else stored_spp;
    const base: u64 = (if (im.planar) c * plane_len else 0) + y * plane_row;
    const index = x * per + (if (im.planar) 0 else c);
    return switch (im.bps) {
        16 => std.mem.readInt(u16, raw[@intCast(base + index * 2)..][0..2], endian),
        8 => raw[@intCast(base + index)],
        else => blk: {
            const bit = index * im.bps;
            const byte = raw[@intCast(base + bit / 8)];
            const shift: u3 = @intCast(8 - im.bps - bit % 8);
            break :blk (byte >> shift) & ((@as(u8, 1) << @intCast(im.bps)) - 1);
        },
    };
}

/// Subsampled YCbCr's data units (each `h` × `v` Y samples, Cb, Cr)
/// spread into full-size Y, Cb, Cr, the chroma replicated.
fn ycbcrUnits(buf: []const u8, chunk_row: u64, raw: []u8, plane_row: u64, im: Image_, x0: u64, y0: u64, cols: u64, rows: u64) void {
    const sh = im.subsampling[0];
    const sv = im.subsampling[1];
    const unit = sh * sv + 2;
    var by: u64 = 0;
    while (by * sv < rows) : (by += 1) {
        var bx: u64 = 0;
        while (bx * sh < cols) : (bx += 1) {
            const u = buf[@intCast(by * chunk_row + bx * unit)..][0..@intCast(unit)];
            for (0..sv) |dy| for (0..sh) |dx| {
                const x = bx * sh + dx;
                const y = by * sv + dy;
                if (x >= cols or y >= rows) continue;
                const at: usize = @intCast((y0 + y) * plane_row + (x0 + x) * 3);
                raw[at] = u[dy * sh + dx];
                raw[at + 1] = u[sh * sv];
                raw[at + 2] = u[sh * sv + 1];
            };
        }
    }
}

/// Undoes horizontal differencing (predictor 2) row by row.
fn predict(buf: []u8, row: u64, samples: u64, bps: u32, endian: std.builtin.Endian) void {
    var r: usize = 0;
    while (r + row <= buf.len) : (r += @intCast(row)) {
        const line = buf[r..][0..@intCast(row)];
        if (bps == 8) {
            for (@intCast(samples)..line.len) |i| line[i] +%= line[i - @as(usize, @intCast(samples))];
        } else {
            const n = line.len / 2;
            for (@intCast(samples)..n) |i| {
                const prev = std.mem.readInt(u16, line[(i - @as(usize, @intCast(samples))) * 2 ..][0..2], endian);
                const cur = std.mem.readInt(u16, line[i * 2 ..][0..2], endian);
                std.mem.writeInt(u16, line[i * 2 ..][0..2], cur +% prev, endian);
            }
        }
    }
}

/// Decompresses one chunk into `out` (its bytes as stored, rows
/// padded); how many bytes came. Fill order 2 reverses each byte's bits
/// first.
fn decompress(gpa: std.mem.Allocator, f: File, e: Entries, im: Image_, data_in: []const u8, out: []u8, cw: u32, rows: u32) Error!usize {
    var owned: ?[]u8 = null;
    defer if (owned) |b| gpa.free(b);
    var data = data_in;
    if (im.fill_reversed) {
        const b = try gpa.dupe(u8, data_in);
        for (b) |*c| c.* = @bitReverse(c.*);
        owned = b;
        data = b;
    }
    _ = f;
    _ = e;
    switch (im.compression) {
        1 => {
            const n = @min(data.len, out.len);
            @memcpy(out[0..n], data[0..n]);
            return n;
        },
        32773 => return packBits(data, out),
        5 => return lzw(data, out),
        8, 32946 => {
            const got = inflate.zlib(gpa, data, out.len) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Malformed,
            };
            defer gpa.free(got);
            @memcpy(out[0..got.len], got);
            return got.len;
        },
        2, 3, 4 => {
            const p: ccitt.Params = switch (im.compression) {
                2 => .{ .k = 0, .columns = cw, .byte_align = true, .black_is_1 = true },
                3 => .{ .k = if (im.t4 & 1 != 0) 1 else 0, .columns = cw, .byte_align = im.t4 & 4 != 0, .end_of_line = im.t4 & 4 != 0, .black_is_1 = true },
                else => .{ .k = -1, .columns = cw, .black_is_1 = true },
            };
            var budget: usize = std.math.maxInt(usize);
            const got = ccitt.decode(gpa, data, p, cw, rows, &budget) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Malformed,
            };
            defer gpa.free(got);
            const n = @min(got.len, out.len);
            @memcpy(out[0..n], got[0..n]);
            return n;
        },
        else => return error.Unsupported,
    }
}

/// PackBits (TIFF 6.0 §9): a count byte n, then n + 1 bytes as they
/// are (0..127) or one byte 1 - n times (-127..-1); -128 nothing.
fn packBits(data: []const u8, out: []u8) usize {
    var i: usize = 0;
    var o: usize = 0;
    while (i < data.len and o < out.len) {
        const n: i8 = @bitCast(data[i]);
        i += 1;
        if (n >= 0) {
            const len = @min(@as(usize, @intCast(n)) + 1, data.len - i, out.len - o);
            @memcpy(out[o..][0..len], data[i..][0..len]);
            i += @as(usize, @intCast(n)) + 1;
            o += len;
        } else if (n != -128) {
            if (i >= data.len) break;
            const len = @min(@as(usize, @intCast(1 - @as(i16, n))), out.len - o);
            @memset(out[o..][0..len], data[i]);
            i += 1;
            o += len;
        }
    }
    return o;
}

/// TIFF's LZW (TIFF 6.0 §13): codes most significant bit first, from 9
/// to 12 bits, a width early; 256 clears, 257 ends. Files written by
/// libtiff before 1992 ("old-style": least significant bit first, the
/// width on time) are told by their first bytes, as libtiff does.
fn lzw(data: []const u8, out: []u8) usize {
    const old = data.len >= 2 and data[0] == 0 and data[1] & 1 != 0;
    var prefix: [4096]u16 = undefined;
    var suffix: [4096]u8 = undefined;
    var length: [4096]u16 = undefined;
    for (0..256) |c| {
        suffix[c] = @intCast(c);
        length[c] = 1;
    }
    var next: u32 = 258;
    var width: u5 = 9;
    var prev: ?u16 = null;
    var bits: u64 = 0;
    var nbits: u6 = 0;
    var i: usize = 0;
    var o: usize = 0;
    while (o < out.len) {
        while (nbits < width) {
            if (i >= data.len) return o;
            if (old) bits |= @as(u64, data[i]) << nbits else bits = bits << 8 | data[i];
            nbits += 8;
            i += 1;
        }
        const code: u16 = if (old) @intCast(bits & ((@as(u64, 1) << width) - 1)) else @intCast((bits >> (nbits - width)) & ((@as(u64, 1) << width) - 1));
        if (old) bits >>= width;
        nbits -= width;
        if (!old) bits &= (@as(u64, 1) << nbits) - 1;
        if (code == 256) {
            next = 258;
            width = 9;
            prev = null;
            continue;
        }
        if (code == 257) return o;
        if (code < next) {
            const first = emit(&prefix, &suffix, &length, code, out, &o);
            if (prev) |p| add(&prefix, &suffix, &length, &next, p, first);
        } else if (code == next and prev != null) {
            const p = prev.?;
            // The string of `p` and its own first byte.
            var f = p;
            while (length[f] > 1) f = prefix[f];
            add(&prefix, &suffix, &length, &next, p, suffix[f]);
            _ = emit(&prefix, &suffix, &length, code, out, &o);
        } else return o; // a code not made yet
        prev = code;
        const limit: u32 = if (old) @as(u32, 1) << width else (@as(u32, 1) << width) - 1;
        if (next >= limit and width < 12) width += 1;
    }
    return o;
}

fn add(prefix: *[4096]u16, suffix: *[4096]u8, length: *[4096]u16, next: *u32, p: u16, c: u8) void {
    if (next.* >= 4096) return;
    prefix[next.*] = p;
    suffix[next.*] = c;
    length[next.*] = length[p] + 1;
    next.* += 1;
}

/// Writes `code`'s string at `o.*` (cut at `out`'s end); its first byte.
fn emit(prefix: *const [4096]u16, suffix: *const [4096]u8, length: *const [4096]u16, code: u16, out: []u8, o: *usize) u8 {
    const n: usize = length[code];
    var c = code;
    var k = n;
    while (k > 0) : (k -= 1) {
        if (o.* + k - 1 < out.len) out[o.* + k - 1] = suffix[c];
        if (k > 1) c = prefix[c];
    }
    o.* = @min(o.* + n, out.len);
    return suffix[c];
}

/// What samples become as colours: the palette, the YCbCr matrix, the
/// profile.
const Colour = struct {
    palette: ?[]const u8 = null,
    endian: std.builtin.Endian,
    palette_len: usize = 0,
    /// A colour map of values all under 256 holds 8-bit ones (old
    /// writers'; libtiff's checkcmap).
    palette_8bit: bool = false,
    xf: ?icc.Transform = null,
    /// ReferenceBlackWhite and the luma coefficients, for YCbCr.
    ref: [6]f32 = .{ 0, 255, 128, 255, 128, 255 },
    luma: [3]f32 = .{ 0.299, 0.587, 0.114 },

    fn init(f: File, e: Entries, im: Image_) Error!Colour {
        var c: Colour = .{ .endian = f.endian };
        if (im.model == .palette) {
            const m = e.get(.color_map) orelse return error.Malformed;
            const n = @as(u64, 1) << @intCast(im.bps);
            if (m.typ != 3 or m.count < 3 * n) return error.Malformed;
            c.palette = f.bytes[m.at..][0..@intCast(6 * n)];
            c.palette_len = @intCast(n);
            c.palette_8bit = for (0..@intCast(3 * n)) |k| {
                if (std.mem.readInt(u16, c.palette.?[k * 2 ..][0..2], f.endian) >= 256) break false;
            } else true;
        }
        if (e.get(.icc)) |p| if (im.model != .cmyk and im.model != .ycbcr) {
            if (icc.parse(p.bytesOf(f))) |prof| {
                const gray = im.model == .white_is_zero or im.model == .black_is_zero;
                if (prof.gray == gray) {
                    const t = icc.Transform.init(prof);
                    if (!t.identity) c.xf = t;
                }
            } else |_| {}
        };
        if (im.model == .ycbcr) {
            if (e.get(.reference)) |r| if (r.typ == 5 and r.count == 6) for (&c.ref, 0..) |*v, k| {
                const num = try f.int(u32, r.at + 8 * k);
                const den = try f.int(u32, r.at + 8 * k + 4);
                v.* = if (den == 0) 0 else @as(f32, @floatFromInt(num)) / @as(f32, @floatFromInt(den));
            };
            if (e.get(.ycbcr_coefficients)) |r| if (r.typ == 5 and r.count == 3) for (&c.luma, 0..) |*v, k| {
                const num = try f.int(u32, r.at + 8 * k);
                const den = try f.int(u32, r.at + 8 * k + 4);
                if (den != 0 and num != 0) v.* = @as(f32, @floatFromInt(num)) / @as(f32, @floatFromInt(den));
            };
        }
        return c;
    }

    fn pixel(c: *const Colour, s: []const u32, im: Image_) u32 {
        const to8 = struct {
            fn f(v: u32, bps: u32) u8 {
                return switch (bps) {
                    16 => @intCast((v * 255 + 32767) / 65535),
                    8 => @intCast(v),
                    else => @intCast(v * 255 / ((@as(u32, 1) << @intCast(bps)) - 1)),
                };
            }
        }.f;
        var rgb: [3]u8 = undefined;
        switch (im.model) {
            .white_is_zero, .black_is_zero => {
                var g = to8(s[0], im.bps);
                if (im.model == .white_is_zero) g = 255 - g;
                rgb = .{ g, g, g };
            },
            .rgb => rgb = .{ to8(s[0], im.bps), to8(s[1], im.bps), to8(s[2], im.bps) },
            .palette => {
                if (s[0] >= c.palette_len) return 0;
                const p = c.palette.?;
                const n = c.palette_len;
                for (&rgb, 0..) |*v, k| {
                    const e = std.mem.readInt(u16, p[(k * n + s[0]) * 2 ..][0..2], c.endian);
                    v.* = if (c.palette_8bit) @intCast(e) else to8(e, 16);
                }
            },
            .cmyk => {
                const k = 255 - @as(u32, to8(s[3], im.bps));
                for (&rgb, 0..) |*v, i| v.* = @intCast(((255 - @as(u32, to8(s[i], im.bps))) * k + 127) / 255);
            },
            .ycbcr => rgb = c.ycbcr(s),
        }
        if (c.xf) |*t| rgb = t.map8(rgb);
        if (im.alpha) |ai| {
            const a = to8(s[ai], im.bps);
            if (im.associated) return @as(u32, a) << 24 | @as(u32, @min(rgb[0], a)) << 16 | @as(u32, @min(rgb[1], a)) << 8 | @min(rgb[2], a);
            return Bitmap.pack(.{ .r = rgb[0], .g = rgb[1], .b = rgb[2], .a = a });
        }
        return Bitmap.pack(.{ .r = rgb[0], .g = rgb[1], .b = rgb[2], .a = 255 });
    }

    /// YCbCr to RGB as TIFF 6.0 §21 says, in libtiff's arithmetic
    /// (TIFFYCbCrToRGBInit and TIFFYCbCrtoRGB in tif_color.c: each code
    /// scaled by ReferenceBlackWhite and truncated, the matrix in 16.16
    /// fixed point).
    fn ycbcr(c: *const Colour, s: []const u32) [3]u8 {
        const code = struct {
            fn v(x: u32, black: f32, white: f32, range: f32) i64 {
                const d = if (white - black == 0) 1 else white - black;
                const f = (@as(f32, @floatFromInt(x)) - black) * range / d;
                // CLAMPw to ±128 × 32, then C's truncating cast.
                const clamped = std.math.clamp(f, -4096, 4096);
                return if (std.math.isNan(clamped)) 0 else @intFromFloat(clamped);
            }
            fn fix(x: f32) i64 {
                return @intFromFloat(std.math.clamp(x, 0, 2) * 65536 + 0.5);
            }
        };
        const y = code.v(s[0], c.ref[0], c.ref[1], 255);
        const cb = code.v(s[1], c.ref[2], c.ref[3], 127);
        const cr = code.v(s[2], c.ref[4], c.ref[5], 127);
        const lr = c.luma[0];
        const lg = if (c.luma[1] == 0) 1 else c.luma[1];
        const lb = c.luma[2];
        const f1 = 2 - 2 * lr;
        const f3 = 2 - 2 * lb;
        const d1 = code.fix(f1);
        const d2 = -code.fix(lr * f1 / lg);
        const d3 = code.fix(f3);
        const d4 = -code.fix(lb * f3 / lg);
        const half: i64 = 1 << 15;
        const r = y + ((d1 * cr + half) >> 16);
        const g = y + ((d4 * cb + half + d2 * cr) >> 16);
        const b = y + ((d3 * cb + half) >> 16);
        const clamp = struct {
            fn f(v: i64) u8 {
                return @intCast(std.math.clamp(v, 0, 255));
            }
        }.f;
        return .{ clamp(r), clamp(g), clamp(b) };
    }
};

/// JPEG strips and tiles (TechNote 2): each a JPEG stream, its tables
/// maybe in JPEGTables, decoded and placed.
fn jpegChunks(gpa: std.mem.Allocator, f: File, e: Entries, im: Image_, pixels: []u32) Error!void {
    if (im.planar or im.bps != 8) return error.Unsupported;
    const tables: []const u8 = if (e.get(.jpeg_tables)) |t| t.bytesOf(f) else "";
    const counts = chunkCounts(im);
    if (counts[2] > max_chunks) return error.Unsupported;
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(gpa);
    var budget = chunkBudget(f);
    // The TIFF's ICC profile, as the other compressions get it (the
    // JPEG's own is never read: one profile).
    const colour: Colour = try .init(f, e, im);
    for (0..@intCast(counts[2])) |k| {
        const data = chunkBytes(f, im, k) orelse continue;
        // Chunks may share bytes: what they read in all is held to
        // twice the file's, the rest left transparent.
        // The tables are fed again with each chunk: charged each time.
        const cost = data.len + tables.len;
        if (data.len == 0) continue;
        if (cost > budget) break;
        budget -= cost;
        joined.clearRetainingCapacity();
        // The tables' SOI and markers, then the chunk past its SOI.
        if (tables.len >= 4 and std.mem.startsWith(u8, tables, jpeg.signature) and std.mem.endsWith(u8, tables, "\xff\xd9") and std.mem.startsWith(u8, data, jpeg.signature)) {
            try joined.appendSlice(gpa, tables[0 .. tables.len - 2]);
            try joined.appendSlice(gpa, data[2..]);
        } else try joined.appendSlice(gpa, data);
        const img = jpeg.decode(gpa, joined.items, .{ .orient = false, .profile = false, .max_pixels = @min(@as(u64, im.chunk_w) * im.chunk_h, im.max_pixels) }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer img.deinit(gpa);
        const x0: u64 = (k % counts[0]) * im.chunk_w;
        const y0: u64 = (k / counts[0]) * im.chunk_h;
        // Within its chunk: a JPEG bigger than its tile paints no other.
        const rows = @min(img.height, im.chunk_h, im.height - y0);
        const cols = @min(img.width, im.chunk_w, im.width - x0);
        for (0..rows) |r| for (0..cols) |c| {
            var v = img.pixels[r * img.width + c];
            // Opaque: its channels are straight.
            if (colour.xf) |*t| {
                const o = t.map8(.{ @truncate(v >> 16), @truncate(v >> 8), @truncate(v) });
                v = v & 0xff000000 | @as(u32, o[0]) << 16 | @as(u32, o[1]) << 8 | o[2];
            }
            pixels[@intCast((y0 + r) * im.width + x0 + c)] = v;
        };
    }
}

const testing = std.testing;

/// Decodes `name`.tif and checks it against `name`.png (libtiff's decode
/// through Pillow), each channel within `tolerance`.
fn checkFile(comptime name: []const u8, tolerance: u8) !void {
    const got = try decode(testing.allocator, @embedFile("testdata/tiff/" ++ name ++ ".tif"), .{});
    defer got.deinit(testing.allocator);
    const want = try png.decode(testing.allocator, @embedFile("testdata/tiff/" ++ name ++ ".png"), .{});
    defer want.deinit(testing.allocator);
    try testing.expectEqual(want.width, got.width);
    try testing.expectEqual(want.height, got.height);
    for (want.pixels, got.pixels, 0..) |w, g, i| inline for ([_]u5{ 0, 8, 16, 24 }) |sh| {
        const a: i32 = @intCast(w >> sh & 0xff);
        const b: i32 = @intCast(g >> sh & 0xff);
        if (@abs(a - b) > tolerance) {
            std.debug.print("{s} pixel {d}: want {x} got {x}\n", .{ name, i, w, g });
            return error.TestExpectedEqual;
        }
    };
}

test "#963: TIFFs written by Pillow (libtiff), ffmpeg and by hand, as libtiff decodes them" {
    inline for (.{
        "lzw",      "lzw_pred",  "deflate_la", "packbits_p", "g3",      "g4",      "ccitt_rle", "bits_raw", "cmyk",      "big_tiff",
        "rgba_lzw", "tiled",     "planar",     "mm16_pred",  "orient6", "unassoc", "assoc",     "pal4",     "gray2_wiz", "fill2",
        "lzw_big",  "pal4_8bit", "cmyk_k",
    }) |n| try checkFile(n, 1);
    // YCbCr in libtiff's own arithmetic: exactly.
    try checkFile("yuv420p", 0);
    try checkFile("yuv422p", 0);
    // JPEG: libjpeg's fancy upsampling of the chroma against zui's.
    try checkFile("jpeg", 12);
}

/// An IFD entry for `testTiff`: short values unless `typ` says.
/// A test IFD entry: numbers, or `raw` bytes (type UNDEFINED).
const TestEntry = struct { tag: u16, typ: u16 = 3, values: []const u32 = &.{}, raw: []const u8 = "" };

/// A little-endian classic TIFF of `entries` and one chunk `data`,
/// StripOffsets and StripByteCounts added for it unless `entries` has
/// them.
fn testTiff(buf: []u8, entries: []const TestEntry, data: []const u8) []u8 {
    var all: [32]TestEntry = undefined;
    var n: usize = 0;
    var has_offsets = false;
    for (entries) |en| {
        all[n] = en;
        n += 1;
        if (en.tag == 273 or en.tag == 324) has_offsets = true;
    }
    const ifd_len = 2 + 12 * (n + @as(usize, if (has_offsets) 0 else 2)) + 4;
    var extra_at: usize = 8 + ifd_len;
    // Values past 4 bytes, then the data.
    var extra_len: usize = 0;
    for (all[0..n]) |en| {
        const sz: usize = if (en.typ == 3) 2 else 4;
        if (en.values.len * sz > 4) extra_len += en.values.len * sz;
        if (en.raw.len > 4) extra_len += en.raw.len;
    }
    const data_at: u32 = @intCast(extra_at + extra_len);
    var offs: [1]u32 = .{data_at};
    var lens: [1]u32 = .{@intCast(data.len)};
    if (!has_offsets) {
        all[n] = .{ .tag = 273, .typ = 4, .values = &offs };
        all[n + 1] = .{ .tag = 279, .typ = 4, .values = &lens };
        n += 2;
    }
    std.mem.sort(TestEntry, all[0..n], {}, struct {
        fn lt(_: void, a: TestEntry, b: TestEntry) bool {
            return a.tag < b.tag;
        }
    }.lt);
    @memcpy(buf[0..4], "II*\x00");
    std.mem.writeInt(u32, buf[4..8], 8, .little);
    std.mem.writeInt(u16, buf[8..10], @intCast(n), .little);
    for (all[0..n], 0..) |en, k| {
        const at = 10 + 12 * k;
        std.mem.writeInt(u16, buf[at..][0..2], en.tag, .little);
        if (en.raw.len > 0) {
            std.mem.writeInt(u16, buf[at + 2 ..][0..2], 7, .little);
            std.mem.writeInt(u32, buf[at + 4 ..][0..4], @intCast(en.raw.len), .little);
            @memset(buf[at + 8 ..][0..4], 0);
            if (en.raw.len > 4) {
                std.mem.writeInt(u32, buf[at + 8 ..][0..4], @intCast(extra_at), .little);
                @memcpy(buf[extra_at..][0..en.raw.len], en.raw);
                extra_at += en.raw.len;
            } else @memcpy(buf[at + 8 ..][0..en.raw.len], en.raw);
            continue;
        }
        std.mem.writeInt(u16, buf[at + 2 ..][0..2], en.typ, .little);
        std.mem.writeInt(u32, buf[at + 4 ..][0..4], @intCast(en.values.len), .little);
        const sz: usize = if (en.typ == 3) 2 else 4;
        var dst: usize = at + 8;
        @memset(buf[dst..][0..4], 0);
        if (en.values.len * sz > 4) {
            std.mem.writeInt(u32, buf[dst..][0..4], @intCast(extra_at), .little);
            dst = extra_at;
            extra_at += en.values.len * sz;
        }
        for (en.values, 0..) |v, i| {
            if (sz == 2) std.mem.writeInt(u16, buf[dst + 2 * i ..][0..2], @intCast(v), .little) else std.mem.writeInt(u32, buf[dst + 4 * i ..][0..4], v, .little);
        }
    }
    std.mem.writeInt(u32, buf[10 + 12 * n ..][0..4], 0, .little);
    @memcpy(buf[data_at..][0..data.len], data);
    return buf[0 .. data_at + data.len];
}

fn pix(r: u8, g: u8, b: u8, a: u8) u32 {
    return Bitmap.pack(.{ .r = r, .g = g, .b = b, .a = a });
}

/// 2 × 1 gray, 8 bits, uncompressed, and `more`.
fn gray2(buf: []u8, more: []const TestEntry, data: []const u8) []u8 {
    var all: [16]TestEntry = undefined;
    const base = [_]TestEntry{ .{ .tag = 256, .values = &.{2} }, .{ .tag = 257, .values = &.{1} }, .{ .tag = 258, .values = &.{8} }, .{ .tag = 262, .values = &.{1} } };
    var n: usize = 0;
    outer: for (base) |b| {
        for (more) |m| if (m.tag == b.tag) continue :outer;
        all[n] = b;
        n += 1;
    }
    for (more) |m| {
        all[n] = m;
        n += 1;
    }
    return testTiff(buf, all[0..n], data);
}

test "#963: hostile IFDs: past the file, no entries, values past the file, counts overflowing; unknown tags and types passed over" {
    const gpa = testing.allocator;
    var buf: [512]u8 = undefined;
    try testing.expectError(error.Malformed, decode(gpa, "II*\x00\xff\x00\x00\x00", .{}));
    try testing.expectError(error.Malformed, decode(gpa, "II*\x00\x08\x00\x00\x00\x00\x00", .{}));
    try testing.expectError(error.Malformed, decode(gpa, "II*\x00\x08\x00\x00\x00\xff\xff", .{}));
    // An entry's count of 2^30 values: past the file.
    var f = gray2(&buf, &.{}, "\x10\x20");
    std.mem.writeInt(u32, f[10 + 4 ..][0..4], 1 << 30, .little); // the first entry's count
    try testing.expectError(error.Malformed, decode(gpa, f, .{}));
    // BigTIFF: a count of 2^62 eight-byte values overflows.
    var big: [64]u8 = @splat(0);
    @memcpy(big[0..8], "II+\x00\x08\x00\x00\x00");
    std.mem.writeInt(u64, big[8..16], 16, .little);
    std.mem.writeInt(u64, big[16..24], 1, .little);
    std.mem.writeInt(u16, big[24..26], 256, .little);
    std.mem.writeInt(u16, big[26..28], 16, .little);
    std.mem.writeInt(u64, big[28..36], 1 << 62, .little);
    try testing.expectError(error.Malformed, decode(gpa, &big, .{}));
    // An unknown tag and a known tag of an unknown type, passed over.
    const ok = try decode(gpa, gray2(&buf, &.{ .{ .tag = 999, .values = &.{1} }, .{ .tag = 274, .typ = 99, .values = &.{3} } }, "\x10\x20"), .{});
    defer ok.deinit(gpa);
    try testing.expectEqualSlices(u32, &.{ pix(16, 16, 16, 255), pix(32, 32, 32, 255) }, ok.pixels);
}

test "#963: samples nothing writes Unsupported; sizes refused before allocating; missing parts" {
    const gpa = testing.allocator;
    var buf: [512]u8 = undefined;
    const U = error.Unsupported;
    for ([_][]const TestEntry{
        &.{.{ .tag = 258, .values = &.{3} }}, // 3 bits
        &.{ .{ .tag = 277, .values = &.{3} }, .{ .tag = 258, .values = &.{ 8, 16, 8 } }, .{ .tag = 262, .values = &.{2} } },
        &.{.{ .tag = 277, .values = &.{9} }},
        &.{.{ .tag = 339, .values = &.{3} }}, // float
        &.{.{ .tag = 262, .values = &.{8} }}, // CIELab
        &.{.{ .tag = 259, .values = &.{6} }}, // old-style JPEG
        &.{ .{ .tag = 259, .values = &.{5} }, .{ .tag = 317, .values = &.{3} } },
        &.{.{ .tag = 259, .values = &.{4} }}, // fax of 8-bit samples
        &.{.{ .tag = 262, .values = &.{2} }}, // RGB of one sample
        &.{ .{ .tag = 262, .values = &.{5} }, .{ .tag = 277, .values = &.{4} }, .{ .tag = 332, .values = &.{2} } },
        &.{ .{ .tag = 262, .values = &.{6} }, .{ .tag = 277, .values = &.{3} }, .{ .tag = 284, .values = &.{2} } }, // planar subsampled
        &.{ .{ .tag = 258, .values = &.{1} }, .{ .tag = 322, .values = &.{3} }, .{ .tag = 323, .values = &.{1} }, .{ .tag = 324, .typ = 4, .values = &.{0} } },
    }) |more| try testing.expectError(U, decode(gpa, gray2(&buf, more, "\x10\x20"), .{}));
    try testing.expectError(error.Malformed, decode(gpa, gray2(&buf, &.{ .{ .tag = 262, .values = &.{6} }, .{ .tag = 277, .values = &.{3} }, .{ .tag = 530, .values = &.{ 3, 1 } } }, "\x10\x20"), .{}));
    try testing.expectError(error.Malformed, decode(gpa, gray2(&buf, &.{.{ .tag = 256, .values = &.{0} }}, "\x10\x20"), .{}));
    try testing.expectError(error.TooLarge, decode(testing.failing_allocator, gray2(&buf, &.{ .{ .tag = 256, .typ = 4, .values = &.{1 << 24} }, .{ .tag = 257, .typ = 4, .values = &.{1 << 24} } }, ""), .{}));
    // No width; no offsets.
    try testing.expectError(error.Malformed, decode(gpa, testTiff(&buf, &.{ .{ .tag = 257, .values = &.{1} }, .{ .tag = 258, .values = &.{8} } }, "x"), .{}));
    try testing.expectError(error.Malformed, decode(gpa, testTiff(&buf, &.{ .{ .tag = 256, .values = &.{1} }, .{ .tag = 257, .values = &.{1} }, .{ .tag = 258, .values = &.{8} }, .{ .tag = 322, .values = &.{16} }, .{ .tag = 323, .values = &.{16} } }, "x"), .{}));
    // A strip past the file, one strip of two missing: left transparent.
    {
        const img = try decode(gpa, gray2(&buf, &.{ .{ .tag = 273, .typ = 4, .values = &.{9999} }, .{ .tag = 279, .typ = 4, .values = &.{2} } }, "\x10\x20"), .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, &.{ 0, 0 }, img.pixels);
    }
    {
        const f = gray2(&buf, &.{ .{ .tag = 257, .values = &.{2} }, .{ .tag = 278, .values = &.{1} } }, "\x10\x20");
        const img = try decode(gpa, f, .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, &.{ pix(16, 16, 16, 255), pix(32, 32, 32, 255), 0, 0 }, img.pixels);
    }
}

/// `codes` packed `width` bits each, most or least significant first.
fn packCodes(out: []u8, codes: []const u16, width: u5, lsb: bool) []u8 {
    var bits: u64 = 0;
    var n: u6 = 0;
    var o: usize = 0;
    for (codes) |c| {
        if (lsb) bits |= @as(u64, c) << n else bits = bits << width | c;
        n += width;
        while (n >= 8) {
            if (lsb) {
                out[o] = @truncate(bits);
                bits >>= 8;
            } else out[o] = @truncate(bits >> (n - 8));
            n -= 8;
            o += 1;
        }
    }
    if (n > 0) {
        out[o] = if (lsb) @truncate(bits) else @truncate(bits << (8 - n));
        o += 1;
    }
    return out[0..o];
}

test "#963: LZW new and old style, a code made as it's read (KwKwK), a code not made yet ends it; PackBits" {
    var enc: [32]u8 = undefined;
    var out: [16]u8 = undefined;
    // A, B, AB, then 260 = ABA before it's in the table... as KwKwK: after
    // AB (259 = BA added), 260 is AB + A.
    const codes = [_]u16{ 256, 'A', 'B', 258, 260, 'C', 257 };
    for ([_]bool{ false, true }) |old| {
        const n = lzw(packCodes(&enc, &codes, 9, old), &out);
        try testing.expectEqualStrings("ABABABAC", out[0..n]);
    }
    try testing.expectEqual(@as(usize, 1), lzw(packCodes(&enc, &.{ 256, 'A', 300, 'B' }, 9, false), &out));
    // Cut at the output's end.
    var small: [3]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), lzw(packCodes(&enc, &codes, 9, false), &small));
    try testing.expectEqualStrings("ABA", &small);
    // PackBits: a literal of 2, a run of 3, a no-op, a run cut by the end.
    try testing.expectEqual(@as(usize, 5), packBits(&.{ 1, 'x', 'y', 0xfe, 'z', 0x80, 0xff }, &out));
    try testing.expectEqualStrings("xyzzz", out[0..5]);
    // A count of 0: one byte as it is.
    try testing.expectEqual(@as(usize, 2), packBits(&.{ 0, 'q', 0, 'r' }, &out));
    try testing.expectEqualStrings("qr", out[0..2]);
    try testing.expectEqual(@as(usize, 5), packBits(&.{ 1, 'x', 'y', 0xfe, 'z', 0x80, 0xff }, out[0..5]));
}

test "#963: every prefix and byte flips of the fixtures never crash; out of memory cleanly" {
    const seeds = [_][]const u8{
        @embedFile("testdata/tiff/lzw_pred.tif"), @embedFile("testdata/tiff/tiled.tif"),     @embedFile("testdata/tiff/planar.tif"),
        @embedFile("testdata/tiff/g4.tif"),       @embedFile("testdata/tiff/yuv420p.tif"),   @embedFile("testdata/tiff/jpeg.tif"),
        @embedFile("testdata/tiff/big_tiff.tif"), @embedFile("testdata/tiff/mm16_pred.tif"),
    };
    var buf: [8192]u8 = undefined;
    for (seeds) |seed| {
        for (0..seed.len) |n| {
            if (decode(testing.allocator, seed[0..n], .{})) |img| img.deinit(testing.allocator) else |_| {}
        }
        for (0..@min(seed.len, 600)) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
            @memcpy(buf[0..seed.len], seed);
            buf[i] ^= x;
            if (decode(testing.allocator, buf[0..seed.len], .{ .max_pixels = 1 << 16 })) |img| img.deinit(testing.allocator) else |_| {}
        };
    }
    // (Deflate in many tiles isn't here: the backing allocator resizing in
    // place or not changes how many allocations inflate's list makes.)
    inline for (.{ "deflate_la", "planar", "lzw_pred", "jpeg", "yuv420p", "g4" }) |n| try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const img = try decode(gpa, @embedFile("testdata/tiff/" ++ n ++ ".tif"), .{});
            img.deinit(gpa);
        }
    }.run, .{});
}

test "#963: a tile bigger than the image budget, subsampled YCbCr with more than three samples, an unknown predictor refused" {
    var buf: [512]u8 = undefined;
    // 1 × 1 image in one 65536 × 65536 tile: refused before allocating.
    try testing.expectError(error.TooLarge, decode(testing.failing_allocator, testTiff(&buf, &.{
        .{ .tag = 256, .values = &.{1} },               .{ .tag = 257, .values = &.{1} },
        .{ .tag = 258, .values = &.{8} },               .{ .tag = 262, .values = &.{1} },
        .{ .tag = 322, .typ = 4, .values = &.{65536} }, .{ .tag = 323, .typ = 4, .values = &.{65536} },
        .{ .tag = 324, .typ = 4, .values = &.{8} },
    }, "x"), .{}));
    // Subsampled YCbCr of four samples (an alpha the data units don't hold).
    try testing.expectError(error.Unsupported, decode(testing.allocator, gray2(&buf, &.{
        .{ .tag = 262, .values = &.{6} }, .{ .tag = 277, .values = &.{4} },      .{ .tag = 258, .values = &.{ 8, 8, 8, 8 } },
        .{ .tag = 338, .values = &.{2} }, .{ .tag = 530, .values = &.{ 2, 2 } },
    }, "\x10\x20\x30\x40\x50\x60"), .{}));
    // A predictor past 32 bits, and one that isn't 1 or 2.
    try testing.expectError(error.Unsupported, decode(testing.allocator, gray2(&buf, &.{.{ .tag = 317, .typ = 4, .values = &.{0xffff_ffff} }}, "\x10\x20"), .{}));
    try testing.expectError(error.Unsupported, decode(testing.allocator, gray2(&buf, &.{.{ .tag = 317, .values = &.{7} }}, "\x10\x20"), .{}));
}

test "#963: chunks sharing their bytes read no more than twice the file's" {
    var offsets: [1024]u32 = undefined;
    var counts: [1024]u32 = undefined;
    var data: [4000]u8 = undefined;
    @memset(&data, 0x55);
    @memset(&counts, data.len);
    // 1024 strips of a row each, all of them the same 4000 bytes: read
    // each time, 4 MB of work from a 12 KB file.
    const entries = [_]TestEntry{
        .{ .tag = 256, .values = &.{4000} },          .{ .tag = 257, .values = &.{1024} },
        .{ .tag = 258, .values = &.{8} },             .{ .tag = 262, .values = &.{1} },
        .{ .tag = 278, .values = &.{1} },             .{ .tag = 273, .typ = 4, .values = &offsets },
        .{ .tag = 279, .typ = 4, .values = &counts },
    };
    var buf: [16384 + 4000]u8 = undefined;
    // Where the encoder puts the data: after the arrays.
    @memset(&offsets, 0);
    const end: u32 = @intCast(testTiff(&buf, &entries, "").len);
    @memset(&offsets, end);
    const file = testTiff(&buf, &entries, &data);
    const img = try decode(testing.allocator, file, .{});
    defer img.deinit(testing.allocator);
    const rows_read = chunkBudget(.{ .bytes = file, .endian = .little, .big = false }) / data.len;
    try testing.expect(rows_read < 10);
    try testing.expectEqual(pix(0x55, 0x55, 0x55, 255), img.pixels[0]);
    try testing.expectEqual(@as(u32, 0), img.pixels[@intCast(rows_read * 4000)]);
}

/// A `w` × `h` gray JPEG of one level (DC `dc`), for TIFF's JPEG chunks.
fn grayJpeg(gpa: std.mem.Allocator, w: u16, h: u16, dc: i16) ![]u8 {
    const tj = @import("test_jpeg.zig");
    const o0: tj.Options = .{ .width = w, .height = h, .comps = &.{.{ .id = 1 }}, .qt = &.{@splat(1)}, .coefs = &.{} };
    const g = tj.grid(o0, 0);
    const coefs = try gpa.alloc(i16, g.w * g.h * 64);
    defer gpa.free(coefs);
    @memset(coefs, 0);
    for (0..g.w * g.h) |b| coefs[b * 64] = dc;
    var o = o0;
    o.coefs = &.{coefs};
    return tj.encode(gpa, o);
}

test "#963: JPEG chunks: a JPEG wider than its tile paints only its tile; the TIFF's ICC profile applied" {
    const gpa = testing.allocator;
    const jpg = try grayJpeg(gpa, 32, 8, 50);
    defer gpa.free(jpg);
    var big: [4096]u8 = undefined;
    var offs: [2]u32 = .{ 0, 0 };
    var lens: [2]u32 = .{ @intCast(jpg.len), 0 };
    const entries = [_]TestEntry{
        .{ .tag = 256, .values = &.{32} },          .{ .tag = 257, .values = &.{16} },
        .{ .tag = 258, .values = &.{8} },           .{ .tag = 259, .values = &.{7} },
        .{ .tag = 262, .values = &.{1} },           .{ .tag = 322, .values = &.{16} },
        .{ .tag = 323, .values = &.{16} },          .{ .tag = 324, .typ = 4, .values = &offs },
        .{ .tag = 325, .typ = 4, .values = &lens },
    };
    offs[0] = @intCast(testTiff(&big, &entries, "").len);
    const img = try decode(gpa, testTiff(&big, &entries, jpg), .{});
    defer img.deinit(gpa);
    try testing.expect(img.pixels[0] != 0);
    // The second tile is missing: transparent, whatever the first's
    // JPEG held past its own 16 columns.
    try testing.expectEqual(@as(u32, 0), img.pixels[20]);

    // A gray profile (gamma 1.0) on a one-strip gray JPEG: its pixels
    // through it, as the same strip uncompressed would be.
    const one = try grayJpeg(gpa, 8, 8, 50);
    defer gpa.free(one);
    var pbuf: [1024]u8 = undefined;
    const prof = @import("test_icc.zig").gray(&pbuf, 1.0);
    const base = [_]TestEntry{
        .{ .tag = 256, .values = &.{8} }, .{ .tag = 257, .values = &.{8} },
        .{ .tag = 258, .values = &.{8} }, .{ .tag = 259, .values = &.{7} },
        .{ .tag = 262, .values = &.{1} },
    };
    var with: [6]TestEntry = undefined;
    @memcpy(with[0..5], &base);
    with[5] = .{ .tag = 34675, .raw = prof };
    const plain = try decode(gpa, testTiff(&big, &base, one), .{});
    defer plain.deinit(gpa);
    var big2: [4096]u8 = undefined;
    const profiled = try decode(gpa, testTiff(&big2, &with, one), .{});
    defer profiled.deinit(gpa);
    try testing.expect(plain.pixels[0] != profiled.pixels[0]);
}

test "#963: a planar image's region drawn only when every plane it needs came" {
    // 1 × 1 RGB, planar: red and blue strips, the green one empty.
    var buf: [512]u8 = undefined;
    var offs: [3]u32 = .{ 0, 0, 0 };
    const lens = [_]u32{ 1, 0, 1 };
    const entries = [_]TestEntry{
        .{ .tag = 256, .values = &.{1} },           .{ .tag = 257, .values = &.{1} },
        .{ .tag = 258, .values = &.{ 8, 8, 8 } },   .{ .tag = 262, .values = &.{2} },
        .{ .tag = 273, .typ = 4, .values = &offs }, .{ .tag = 277, .values = &.{3} },
        .{ .tag = 279, .typ = 4, .values = &lens }, .{ .tag = 284, .values = &.{2} },
    };
    const at: u32 = @intCast(testTiff(&buf, &entries, "").len);
    offs = .{ at, at + 1, at + 1 };
    const img = try decode(testing.allocator, testTiff(&buf, &entries, "\xc0\x40"), .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), img.pixels[0]);
}

test "#963: chunks padded far past the image refused; JPEG tables charged with every chunk" {
    var buf: [512]u8 = undefined;
    // A 1 × 1 image in a 4096 × 4096 tile: within the pixel budget, but
    // 16 Mi pixels decoded for one.
    try testing.expectError(error.TooLarge, decode(testing.failing_allocator, testTiff(&buf, &.{
        .{ .tag = 256, .values = &.{1} },              .{ .tag = 257, .values = &.{1} },
        .{ .tag = 258, .values = &.{8} },              .{ .tag = 262, .values = &.{1} },
        .{ .tag = 322, .typ = 4, .values = &.{4096} }, .{ .tag = 323, .typ = 4, .values = &.{4096} },
        .{ .tag = 324, .typ = 4, .values = &.{8} },
    }, "x"), .{}));
    // A 256 × 256 tile on a 13 × 9 image: read.
    var tile: [256 * 256]u8 = @splat(0x40);
    tile[0] = 0x10;
    var big: [256 * 256 + 512]u8 = undefined;
    var at: [1]u32 = .{0};
    const entries = [_]TestEntry{
        .{ .tag = 256, .values = &.{13} },        .{ .tag = 257, .values = &.{9} },
        .{ .tag = 258, .values = &.{8} },         .{ .tag = 262, .values = &.{1} },
        .{ .tag = 322, .values = &.{256} },       .{ .tag = 323, .values = &.{256} },
        .{ .tag = 324, .typ = 4, .values = &at },
    };
    at[0] = @intCast(testTiff(&big, &entries, "").len); // where the tile goes
    const img = try decode(testing.allocator, testTiff(&big, &entries, &tile), .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(pix(0x10, 0x10, 0x10, 255), img.pixels[0]);
    try testing.expectEqual(pix(0x40, 0x40, 0x40, 255), img.pixels[13 * 9 - 1]);
}
