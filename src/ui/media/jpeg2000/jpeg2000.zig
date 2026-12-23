// SPDX-License-Identifier: MIT

//! JPEG 2000 decoding: a JP2 file or a raw codestream into components,
//! then into premultiplied pixels.
//!
//! A JP2 file is boxes (I.4): its signature, a file type, a header box
//! holding the image header, the colour specification (`colr`: sRGB,
//! greyscale, sYCC or an ICC profile), an optional palette (`pclr`) with
//! its component mapping (`cmap`), and channel definitions (`cdef`:
//! which channel is which colour and which is opacity); then the
//! codestream. A raw codestream (a `.j2k`, or PDF's JPXDecode data) is
//! that codestream alone.
//!
//! The codestream (`codestream.zig`) gives tiles; each tile's packets
//! (`tier2.zig`) give code-blocks their bytes; each code-block decodes
//! into coefficients (`tier1.zig`), dequantized (E.1), put back into
//! samples by the inverse wavelet transform (`dwt.zig`), the first three
//! components through the inverse RCT or ICT (G.2, G.3) when the tile
//! says, and shifted back to unsigned and clamped (G.1).
//!
//! Spec: ITU-T T.800 (11/2015) | ISO/IEC 15444-1, Annex E (dequantizing,
//! E-3), G (DC shift, RCT, ICT), I (JP2 boxes: I.4, I.5.3).
//!
//! Untrusted input: boxes longer than what holds them are `Malformed`,
//! the header box at most `max_header` bytes, a palette at most 1024
//! entries of 1 to 255 columns; `cmap` and `cdef` indexes are checked.
//! The codestream's bounds are codestream.zig's; every allocation is
//! charged to a budget before it's made; tier-1 work is held to
//! `Options.max_work_per_sample` times the image's samples.
//! ponytail: subsampled components are upsampled by the nearest sample,
//! not filtered; a whole tile's coefficients are in memory at once (band
//! or row strips for huge one-tile images); no reduced-resolution decode
//! (a thumbnail decodes at full size: stopping the inverse transform
//! early is the upgrade); three components with no `colr` whose second
//! and third are subsampled are read as YCbCr (OpenJPEG's guess); a
//! palette's signed columns are read unsigned; a `cdef` opacity for some
//! colours only is applied to the whole pixel; a `colr` enumerated space
//! other than sRGB, greyscale and sYCC (CMYK, e-sRGB...) is read by its
//! channel count; of several `colr` boxes the first understood one is
//! taken.

const std = @import("std");
const codestream = @import("codestream.zig");
const tier2 = @import("tier2.zig");
const tier1 = @import("tier1.zig");
const dwt = @import("dwt.zig");
const png = @import("../png.zig");
const icc = @import("../icc.zig");
const Bitmap = @import("../../render/Bitmap.zig");

/// Why a JPEG 2000 file or codestream couldn't be decoded.
pub const Error = codestream.Error;

/// Premultiplied 0xAARRGGBB pixels, the same as a PNG's.
pub const Image = png.Image;

/// How much a decode takes on.
pub const Options = struct {
    /// The most samples the image area (and so each component) may have.
    max_pixels: u64 = 1 << 26,
    /// Tier-1 work: coding passes times code-block samples, at most this
    /// many times the image's samples (all components); past it
    /// `TooLarge`. A file can't need more than 91 (3 Mb - 2 passes).
    max_work_per_sample: u32 = 128,
    /// The most bytes `decode` holds at once, the pixels it returns
    /// included: each allocation is charged before it's made, and what a
    /// tile or the codestream's own records took is given back once
    /// they're freed (`decodeRaw` takes its caller's budget).
    max_bytes: usize = 1 << 30,
    /// Whether the `colr` box is read. Off where the caller names the
    /// colour space itself (a PDF's `/ColorSpace`, ISO 32000-1 Table
    /// 89): its colours are left `unknown`, a CMYK one not refused.
    read_colour: bool = true,
};

/// The most bytes a JP2 header box may have.
pub const max_header = 1 << 16;
/// The most entries a palette may have.
pub const max_palette = 1024;

/// The JP2 signature box.
pub const jp2_signature = "\x00\x00\x00\x0cjP  \r\n\x87\n";
/// A raw codestream's first bytes: SOC, then SIZ.
pub const codestream_signature = "\xff\x4f\xff\x51";

/// One component as coded: its own size (the image area on its grid),
/// bit depth 1 to 16, samples unsigned (a signed one offset by
/// 2^(bits-1)), rows top first.
pub const Component = struct {
    width: u32,
    height: u32,
    /// Its first sample's place on its grid: ceil(image x0 / dx).
    x0: u32,
    y0: u32,
    dx: u8,
    dy: u8,
    bits: u5,
    signed: bool,
    samples: []u16,
};

/// A channel as the JP2 boxes describe it: a component, directly or
/// through a palette column.
pub const Channel = struct {
    component: u16,
    column: ?u8 = null,
    kind: Kind = .color,

    pub const Kind = enum { color, opacity, premultiplied };
};

/// The colour the `colr` box names; `icc` borrows the file's bytes.
pub const Colour = union(enum) { unknown, srgb, gray, sycc, icc: []const u8 };

/// A `pclr` palette: `entries` rows of `columns` values.
pub const Palette = struct {
    entries: u16,
    columns: u8,
    bits: []const u5,
    values: []const u32,
};

/// Components as decoded, before palette, colour and subsampling are
/// applied.
pub const Raw = struct {
    /// The image area's size and origin on the reference grid.
    width: u32,
    height: u32,
    x0: u32,
    y0: u32,
    components: []Component,
    palette: ?Palette,
    /// The colour channels in order (by `cdef`'s association, else the
    /// channels' order): one for gray, three for RGB.
    colour_channels: []const Channel,
    opacity: ?Channel,
    colour: Colour,

    /// Channel `ch`'s value at image pixel (x, y): the nearest sample of
    /// a subsampled component, through the palette when it names a
    /// column.
    pub fn value(r: *const Raw, ch: Channel, x: u32, y: u32) u32 {
        const c = &r.components[ch.component];
        const sx = std.math.clamp(@as(i64, (r.x0 + x) / c.dx) - c.x0, 0, @as(i64, c.width) - 1);
        const sy = std.math.clamp(@as(i64, (r.y0 + y) / c.dy) - c.y0, 0, @as(i64, c.height) - 1);
        const v = c.samples[@as(usize, @intCast(sy)) * c.width + @as(usize, @intCast(sx))];
        if (ch.column) |col| {
            const p = r.palette.?; // decodeRaw sets a column only with one
            const i = @min(v, p.entries - 1);
            return p.values[@as(usize, i) * p.columns + col];
        }
        return v;
    }

    /// Channel `ch`'s bit depth: its palette column's, else its
    /// component's.
    pub fn bitsOf(r: *const Raw, ch: Channel) u5 {
        if (ch.column) |col| return r.palette.?.bits[col];
        return r.components[ch.component].bits;
    }
};

/// Decodes a JP2 file or a raw codestream into components, allocating
/// with `a` (an arena: `Raw` has no deinit, and an error leaves what was
/// made in it) and charging every allocation to `budget` (bytes) before
/// it's made. What it allocates besides the result is freed into `a`;
/// a tile's memory, once freed, is given back to the budget and used
/// again by the next. Borrows `bytes` for `Colour.icc`.
pub fn decodeRaw(a: std.mem.Allocator, bytes: []const u8, opts: Options, budget: *usize) Error!Raw {
    return decodeRawIn(a, a, bytes, opts, budget, false);
}

/// `decodeRaw` with its scratch memory from `backing`; `refund`: what
/// the scratch held is given back to the budget once it's freed (only
/// when `backing` takes the memory back, not an arena `a` lives in).
fn decodeRawIn(a: std.mem.Allocator, backing: std.mem.Allocator, bytes: []const u8, opts: Options, budget: *usize, refund: bool) Error!Raw {
    var boxes: Boxes = .{};
    const cs_bytes = if (std.mem.startsWith(u8, bytes, jp2_signature)) blk: {
        boxes = try readFile(bytes);
        break :blk boxes.codestream orelse return error.Malformed;
    } else if (std.mem.startsWith(u8, bytes, codestream_signature)) bytes else return error.Malformed;
    const before = budget.*;
    var kept: usize = 0;
    var raw: Raw = scratch: {
        var arena: std.heap.ArenaAllocator = .init(backing);
        defer arena.deinit();
        const scratch = arena.allocator();
        const cs = try codestream.parse(scratch, cs_bytes, .{ .max_pixels = opts.max_pixels }, budget);
        const comps = try decodeComponents(a, scratch, backing, &cs, opts, budget, &kept, refund);
        break :scratch .{
            .width = cs.image.width(),
            .height = cs.image.height(),
            .x0 = cs.image.x0,
            .y0 = cs.image.y0,
            .components = comps,
            .palette = null,
            .colour_channels = &.{},
            .opacity = null,
            .colour = .unknown,
        };
    };
    if (refund) budget.* = before - kept;
    try describe(a, &raw, boxes.header, opts.read_colour, budget);
    return raw;
}

/// The image area its SIZ marker claims (width times height), read
/// without decoding; null when `bytes` aren't a JP2 file or codestream
/// whose SIZ can be read.
pub fn imageArea(bytes: []const u8) ?u64 {
    const cs = if (std.mem.startsWith(u8, bytes, jp2_signature))
        ((readFile(bytes) catch return null).codestream orelse return null)
    else
        bytes;
    if (!std.mem.startsWith(u8, cs, codestream_signature) or cs.len < 24) return null;
    const x1 = std.mem.readInt(u32, cs[8..12], .big);
    const y1 = std.mem.readInt(u32, cs[12..16], .big);
    const x0 = std.mem.readInt(u32, cs[16..20], .big);
    const y0 = std.mem.readInt(u32, cs[20..24], .big);
    if (x1 <= x0 or y1 <= y0) return null;
    return @as(u64, x1 - x0) * (y1 - y0);
}

/// Decodes a JP2 file or raw codestream into sRGB pixels: palette and
/// `cdef` applied, sYCC converted, an ICC profile through `icc` when it
/// parses, opacity premultiplied. Caller frees with `Image.deinit`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var budget = opts.max_bytes;
    const raw = try decodeRawIn(arena.allocator(), gpa, bytes, opts, &budget, true);
    try codestream.charge(&budget, @as(usize, raw.width) * raw.height * 4);
    return toPixels(gpa, &raw);
}

/// `raw`'s colour and opacity channels as premultiplied sRGB pixels, at
/// 8 bits a channel (rounded). Caller frees with `Image.deinit`.
pub fn toPixels(gpa: std.mem.Allocator, raw: *const Raw) Error!Image {
    const n = @as(usize, raw.width) * raw.height;
    const pixels = try gpa.alloc(u32, n);
    errdefer gpa.free(pixels);
    const chans = raw.colour_channels;
    for (0..raw.height) |yi| for (0..raw.width) |xi| {
        const x: u32 = @intCast(xi);
        const y: u32 = @intCast(yi);
        var c: [3]u8 = undefined;
        for (0..3) |k| {
            const ch = chans[if (chans.len >= 3) k else 0];
            c[k] = to8(raw.value(ch, x, y), raw.bitsOf(ch));
        }
        if (raw.colour == .sycc and chans.len >= 3) c = syccToRgb(c);
        const alpha: u8 = if (raw.opacity) |o| to8(raw.value(o, x, y), raw.bitsOf(o)) else 255;
        const kind: Channel.Kind = if (raw.opacity) |o| o.kind else .color;
        pixels[yi * raw.width + xi] = switch (kind) {
            .color => 0xff000000 | @as(u32, c[0]) << 16 | @as(u32, c[1]) << 8 | c[2],
            .opacity => Bitmap.pack(.{ .r = c[0], .g = c[1], .b = c[2], .a = alpha }),
            // Already premultiplied: kept, each held to the opacity.
            .premultiplied => @as(u32, alpha) << 24 | @as(u32, @min(c[0], alpha)) << 16 | @as(u32, @min(c[1], alpha)) << 8 | @min(c[2], alpha),
        };
    };
    if (raw.colour == .icc) if (icc.parse(raw.colour.icc) catch null) |p| if (p.channels() == @min(chans.len, 3)) {
        const t = icc.Transform.init(p);
        // The profile maps straight colours: undo the premultiplying
        // around it.
        if (!t.identity) {
            if (raw.opacity == null) t.mapPixels(pixels) else for (pixels) |*px| {
                const al = px.* >> 24;
                if (al == 0) continue;
                var one = [1]u32{unpremultiply(px.*)};
                t.mapPixels(&one);
                px.* = Bitmap.pack(.{ .r = @truncate(one[0] >> 16), .g = @truncate(one[0] >> 8), .b = @truncate(one[0]), .a = @intCast(al) });
            }
        }
    };
    return .{ .width = raw.width, .height = raw.height, .pixels = pixels };
}

/// A value of `bits` bits as 8 (rounded).
pub fn to8(v: u32, bits: u5) u8 {
    if (bits == 8) return @intCast(@min(v, 255));
    const max = (@as(u32, 1) << bits) - 1;
    return @intCast((@min(v, max) * 255 + max / 2) / max);
}

fn unpremultiply(p: u32) u32 {
    const a: u32 = p >> 24;
    const r: u32 = @min(255, ((p >> 16 & 0xff) * 255 + a / 2) / a);
    const g: u32 = @min(255, ((p >> 8 & 0xff) * 255 + a / 2) / a);
    const b: u32 = @min(255, ((p & 0xff) * 255 + a / 2) / a);
    return a << 24 | r << 16 | g << 8 | b;
}

/// sYCC (IEC 61966-2-1 Amendment 1) to sRGB, 8 bits, chroma centred on
/// 128.
fn syccToRgb(c: [3]u8) [3]u8 {
    const y: f32 = @floatFromInt(c[0]);
    const cb = @as(f32, @floatFromInt(c[1])) - 128;
    const cr = @as(f32, @floatFromInt(c[2])) - 128;
    return .{
        clamp8(y + 1.402 * cr),
        clamp8(y - 0.344136 * cb - 0.714136 * cr),
        clamp8(y + 1.772 * cb),
    };
}

fn clamp8(v: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(v), 0, 255));
}

/// What the file's boxes say.
const Boxes = struct {
    header: ?[]const u8 = null,
    codestream: ?[]const u8 = null,
};

/// A box: its type and body.
const Box = struct { kind: [4]u8, body: []const u8 };

/// Boxes one after another in `bytes` (I.4: LBox, TBox, XLBox).
const BoxReader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(r: *BoxReader) Error!?Box {
        if (r.at == r.bytes.len) return null;
        const rest = r.bytes[r.at..];
        if (rest.len < 8) return error.Malformed;
        const lbox = std.mem.readInt(u32, rest[0..4], .big);
        const kind = rest[4..8].*;
        var head: usize = 8;
        const len: u64 = switch (lbox) {
            0 => rest.len,
            1 => blk: {
                if (rest.len < 16) return error.Malformed;
                head = 16;
                break :blk std.mem.readInt(u64, rest[8..16], .big);
            },
            2...7 => return error.Malformed,
            else => lbox,
        };
        if (len < head or len > rest.len) return error.Malformed;
        r.at += @intCast(len);
        return .{ .kind = kind, .body = rest[head..@intCast(len)] };
    }
};

fn readFile(bytes: []const u8) Error!Boxes {
    var r: BoxReader = .{ .bytes = bytes };
    const sig = (try r.next()).?; // the signature is there: decodeRaw checked
    if (!std.mem.eql(u8, sig.body, "\r\n\x87\n")) return error.Malformed;
    const ftyp = (try r.next()) orelse return error.Malformed;
    if (!std.mem.eql(u8, &ftyp.kind, "ftyp") or ftyp.body.len < 8 or (ftyp.body.len - 8) % 4 != 0) return error.Malformed;
    if (!brandOk(ftyp.body)) return error.Unsupported;
    var out: Boxes = .{};
    while (try r.next()) |box| {
        if (std.mem.eql(u8, &box.kind, "jp2h") and out.header == null) {
            if (box.body.len > max_header) return error.TooLarge;
            out.header = box.body;
        } else if (std.mem.eql(u8, &box.kind, "jp2c")) {
            out.codestream = box.body;
            break;
        }
    }
    return out;
}

/// JP2 (`jp2 `) or JPX (`jpx `), as the brand or a compatible one.
fn brandOk(body: []const u8) bool {
    var i: usize = 0;
    while (i + 4 <= body.len) : (i += if (i == 0) 8 else 4) {
        const b = body[i..][0..4];
        if (std.mem.eql(u8, b, "jp2 ") or std.mem.eql(u8, b, "jpx ")) return true;
    }
    return false;
}

/// Fills in `raw`'s palette, channels, opacity and colour from the
/// header box's `colr`, `pclr`, `cmap` and `cdef` (I.5.3).
fn describe(a: std.mem.Allocator, raw: *Raw, header: ?[]const u8, read_colour: bool, budget: *usize) Error!void {
    var cmap: ?[]const u8 = null;
    var cdef: ?[]const u8 = null;
    if (header) |h| {
        var r: BoxReader = .{ .bytes = h };
        while (try r.next()) |box| {
            const k = &box.kind;
            if (std.mem.eql(u8, k, "colr") and raw.colour == .unknown) {
                if (!read_colour) continue;
                raw.colour = try colourOf(box.body);
            } else if (std.mem.eql(u8, k, "pclr") and raw.palette == null) {
                raw.palette = try readPalette(a, box.body, budget);
            } else if (std.mem.eql(u8, k, "cmap") and cmap == null) {
                cmap = box.body;
            } else if (std.mem.eql(u8, k, "cdef") and cdef == null) cdef = box.body;
        }
    }
    // The channels: the component mapping's, else one per component.
    var chans: std.ArrayList(Channel) = .empty;
    const ncomp = raw.components.len;
    if (cmap != null and raw.palette != null) {
        const m = cmap.?;
        if (m.len % 4 != 0 or m.len == 0) return error.Malformed;
        try codestream.charge(budget, m.len / 4 * @sizeOf(Channel));
        try chans.ensureTotalCapacityPrecise(a, m.len / 4);
        for (0..m.len / 4) |i| {
            const cmp = std.mem.readInt(u16, m[4 * i ..][0..2], .big);
            const mtyp = m[4 * i + 2];
            const pcol = m[4 * i + 3];
            if (cmp >= ncomp or mtyp > 1 or (mtyp == 1 and pcol >= raw.palette.?.columns)) return error.Malformed;
            chans.appendAssumeCapacity(.{ .component = cmp, .column = if (mtyp == 1) pcol else null });
        }
    } else {
        raw.palette = null;
        try codestream.charge(budget, ncomp * @sizeOf(Channel));
        try chans.ensureTotalCapacityPrecise(a, ncomp);
        for (0..ncomp) |i| chans.appendAssumeCapacity(.{ .component = @intCast(i) });
    }
    const n: usize = switch (raw.colour) {
        .gray => 1,
        .srgb, .sycc => 3,
        .icc => |p| if (icc.parse(p) catch null) |prof| prof.channels() else countOf(chans.items.len),
        .unknown => countOf(chans.items.len),
    };
    if (chans.items.len < n) {
        // A colour space the channels don't fill: read by their count.
        raw.colour = .unknown;
        try assign(a, raw, chans.items, countOf(chans.items.len), cdef, budget);
    } else try assign(a, raw, chans.items, n, cdef, budget);
    // Three components unnamed, the second and third subsampled: YCbCr,
    // as OpenJPEG and Pillow read them.
    const cc = raw.colour_channels;
    if (raw.colour == .unknown and cc.len == 3 and cc[0].column == null and cc[1].column == null and cc[2].column == null) {
        const y = raw.components[cc[0].component];
        const cb = raw.components[cc[1].component];
        const cr = raw.components[cc[2].component];
        if ((cb.dx > y.dx or cb.dy > y.dy) and cb.dx == cr.dx and cb.dy == cr.dy) raw.colour = .sycc;
    }
}

fn countOf(channels: usize) usize {
    return if (channels >= 3) 3 else 1;
}

/// The colour channels and opacity: by `cdef`, else the first `n`
/// channels with the one after them as opacity (a gray image's second,
/// an RGB one's fourth), as Pillow and OpenJPEG read it.
fn assign(a: std.mem.Allocator, raw: *Raw, chans: []Channel, n: usize, cdef: ?[]const u8, budget: *usize) Error!void {
    try codestream.charge(budget, n * @sizeOf(Channel));
    const colour = try a.alloc(Channel, n);
    for (colour, 0..) |*c, i| c.* = chans[i];
    if (cdef) |d| {
        if (d.len < 2) return error.Malformed;
        const count = std.mem.readInt(u16, d[0..2], .big);
        if (d.len != 2 + 6 * @as(usize, count)) return error.Malformed;
        for (0..count) |i| {
            const e = d[2 + 6 * i ..][0..6];
            const cn = std.mem.readInt(u16, e[0..2], .big);
            const typ = std.mem.readInt(u16, e[2..4], .big);
            const asoc = std.mem.readInt(u16, e[4..6], .big);
            if (cn >= chans.len) return error.Malformed;
            switch (typ) {
                0 => if (asoc >= 1 and asoc <= n) {
                    colour[asoc - 1] = chans[cn];
                },
                1, 2 => {
                    var o = chans[cn];
                    o.kind = if (typ == 1) .opacity else .premultiplied;
                    raw.opacity = o;
                },
                else => {},
            }
        }
    } else if (chans.len == n + 1) {
        var o = chans[n];
        o.kind = .opacity;
        raw.opacity = o;
    }
    raw.colour_channels = colour;
}

fn colourOf(body: []const u8) Error!Colour {
    if (body.len < 3) return error.Malformed;
    switch (body[0]) {
        1 => {
            if (body.len < 7) return error.Malformed;
            return switch (std.mem.readInt(u32, body[3..7], .big)) {
                16 => .srgb,
                17 => .gray,
                18 => .sycc,
                // CMYK (I.5.3.3's EnumCS 12): its K isn't opacity.
                // ponytail: CMYK left out; to RGB from the four, as PDF's
                // DeviceCMYK, is the upgrade.
                12 => error.Unsupported,
                else => .unknown,
            };
        },
        2, 3 => {
            if (body.len - 3 > icc.max_profile) return .unknown;
            const p = body[3..];
            // A profile of four channels or more (ICC.1 7.2.6's data
            // colour space): CMYK, or 4CLR to FCLR.
            if (p.len >= 20) {
                const space = p[16..20];
                if (std.mem.eql(u8, space, "CMYK") or (std.mem.eql(u8, space[1..], "CLR") and space[0] >= '4' and (space[0] <= '9' or (space[0] >= 'A' and space[0] <= 'F')))) return error.Unsupported;
            }
            return .{ .icc = p };
        },
        else => return .unknown,
    }
}

fn readPalette(a: std.mem.Allocator, body: []const u8, budget: *usize) Error!Palette {
    if (body.len < 3) return error.Malformed;
    const entries = std.mem.readInt(u16, body[0..2], .big);
    const columns: usize = body[2];
    if (entries == 0 or entries > max_palette or columns == 0 or body.len < 3 + @as(usize, columns)) return error.Malformed;
    try codestream.charge(budget, columns + @as(usize, entries) * columns * 4);
    const bits = try a.alloc(u5, columns);
    var row: usize = 0;
    for (bits, body[3..][0..columns]) |*b, v| {
        if (v & 0x7f > 15) return error.Unsupported; // past 16 bits, as components
        b.* = @intCast((v & 0x7f) + 1);
        row += (@as(usize, b.*) + 7) / 8;
    }
    const data = body[3 + columns ..];
    if (data.len < row * entries) return error.Malformed;
    const values = try a.alloc(u32, @as(usize, entries) * columns);
    var at: usize = 0;
    for (0..entries) |e| for (bits, 0..) |b, col| {
        const size = (@as(usize, b) + 7) / 8;
        var v: u32 = 0;
        for (data[at..][0..size]) |byte| v = v << 8 | byte;
        at += size;
        values[e * columns + col] = v & ((@as(u32, 1) << b) - 1);
    };
    return .{ .entries = entries, .columns = @intCast(columns), .bits = bits, .values = values };
}

/// Every tile decoded into components (allocated with `a`; the
/// codestream's records in `scratch`, each tile's in an arena over
/// `backing`).
fn decodeComponents(a: std.mem.Allocator, scratch: std.mem.Allocator, backing: std.mem.Allocator, cs: *const codestream.Codestream, opts: Options, budget: *usize, kept: *usize, refund: bool) Error![]Component {
    try codestream.charge(budget, cs.components.len * @sizeOf(Component));
    kept.* += cs.components.len * @sizeOf(Component);
    const comps = try a.alloc(Component, cs.components.len);
    var samples: u64 = 0;
    for (comps, cs.components) |*c, info| {
        const x0 = codestream.ceilDiv(cs.image.x0, info.dx);
        const y0 = codestream.ceilDiv(cs.image.y0, info.dy);
        const w = codestream.ceilDiv(cs.image.x1, info.dx) - x0;
        const h = codestream.ceilDiv(cs.image.y1, info.dy) - y0;
        const n = @as(usize, w) * h;
        samples += n;
        try codestream.charge(budget, n * 2);
        kept.* += n * 2;
        const s = try a.alloc(u16, n);
        // A tile that never came stays mid-gray, as zero coefficients.
        @memset(s, @as(u16, 1) << @intCast(info.bits - 1));
        c.* = .{ .width = w, .height = h, .x0 = x0, .y0 = y0, .dx = info.dx, .dy = info.dy, .bits = info.bits, .signed = info.signed, .samples = s };
    }
    var work: u64 = samples * opts.max_work_per_sample;
    var header_work: u64 = work;
    try codestream.charge(budget, @sizeOf(tier1.Decoder));
    const t1 = try scratch.create(tier1.Decoder);
    // One arena for every tile, its memory kept and used again: a
    // tile's charges are given back once it's done, only where that
    // memory goes back (`refund`: `backing` a real allocator, not the
    // caller's arena, which keeps what's freed into it).
    // ponytail: `decodeRaw` into an arena (a PDF page) charges every
    // tile, so a big tiled scan in a PDF may be refused; a page
    // allocator to decode on would let it refund too.
    var arena: std.heap.ArenaAllocator = .init(backing);
    defer arena.deinit();
    for (cs.tiles) |*t| {
        if (!t.seen) continue;
        const left = budget.*;
        try decodeTile(arena.allocator(), cs, t, comps, t1, budget, &work, &header_work);
        if (refund) budget.* = left;
        _ = arena.reset(.retain_capacity);
    }
    return comps;
}

const Coefficients = union(enum) { int: []i32, float: []f32 };

fn decodeTile(a: std.mem.Allocator, cs: *const codestream.Codestream, t: *const codestream.Tile, comps: []Component, t1: *tier1.Decoder, budget: *usize, work: *u64, header_work: *u64) Error!void {
    var tile = try tier2.build(a, cs, t, budget);
    try tier2.readPackets(a, &tile, t.data.items, budget, header_work);
    try codestream.charge(budget, tile.components.len * @sizeOf(Coefficients));
    const coefs = try a.alloc(Coefficients, tile.components.len);
    var longest: u32 = 0;
    for (tile.components, coefs, cs.components, 0..) |*tc, *out, info, ci| {
        const w = tc.rect.width();
        const h = tc.rect.height();
        longest = @max(longest, w, h);
        const n = @as(usize, w) * h;
        try codestream.charge(budget, n * 4);
        if (tc.coding.reversible) {
            const v = try a.alloc(i32, n);
            @memset(v, 0);
            out.* = .{ .int = v };
        } else {
            const v = try a.alloc(f32, n);
            @memset(v, 0);
            out.* = .{ .float = v };
        }
        const q = cs.quant(t, ci);
        for (tc.resolutions, 0..) |*res, r| {
            const prev = if (r == 0) res.rect else codestream.resolutionRect(tc.rect, tc.coding.levels, @intCast(r - 1));
            for (res.bands, 0..) |band, k| {
                const ox: u32 = if (band.orientation == .hl or band.orientation == .hh) prev.width() else 0;
                const oy: u32 = if (band.orientation == .lh or band.orientation == .hh) prev.height() else 0;
                // E-3: the step, Rb the component's bits and the band's gain.
                const st = q.step(tc.coding.levels, band.index).?; // tier2.build checked
                const gain: i32 = switch (band.orientation) {
                    .ll => 0,
                    .hl, .lh => 1,
                    .hh => 2,
                };
                const rb = @as(i32, info.bits) + gain;
                const step = std.math.ldexp(1.0 + @as(f32, @floatFromInt(st.mantissa)) / 2048.0, rb - st.exponent);
                for (res.precincts) |*p| for (p.bands[k].blocks) |*blk| {
                    if (blk.passes == 0) continue;
                    try t1.decode(.{
                        .width = blk.rect.width(),
                        .height = blk.rect.height(),
                        .orientation = band.orientation,
                        .style = tc.coding.style,
                        .planes = band.planes,
                        .zero_planes = blk.zero_planes,
                        .segments = blk.segments.items,
                        .data = blk.data.items,
                    }, work);
                    const bx = blk.rect.x0 - band.rect.x0 + ox;
                    const by = blk.rect.y0 - band.rect.y0 + oy;
                    for (0..blk.rect.height()) |yy| for (0..blk.rect.width()) |xx| {
                        const v = t1.value(@intCast(xx), @intCast(yy));
                        const at = (by + yy) * w + bx + xx;
                        switch (out.*) {
                            // Held to i32: 31 magnitude bits and the midpoint can pass it.
                            .int => |c| c[at] = @intCast(std.math.clamp(@divTrunc(v, 2), std.math.minInt(i32), std.math.maxInt(i32))),
                            .float => |c| c[at] = @as(f32, @floatFromInt(v)) * step / 2,
                        }
                    };
                };
            }
        }
    }
    try codestream.charge(budget, (@as(usize, longest) + 8) * 8);
    const line_i = try a.alloc(i32, longest + 8);
    const line_f = try a.alloc(f32, longest + 8);
    for (tile.components, coefs) |*tc, c| switch (c) {
        .int => |v| dwt.inverse(i32, v, tc.rect.width(), tc.rect, tc.coding.levels, line_i),
        .float => |v| dwt.inverse(f32, v, tc.rect.width(), tc.rect, tc.coding.levels, line_f),
    };
    if (tile.cod.mct and tile.components.len >= 3) try inverseMct(tile.components, coefs);
    for (tile.components, coefs, comps) |*tc, c, *out| {
        const half: i64 = @as(i64, 1) << (out.bits - 1);
        const max: i64 = (@as(i64, 1) << out.bits) - 1;
        const w = tc.rect.width();
        for (0..tc.rect.height()) |y| for (0..w) |x| {
            const v: i64 = switch (c) {
                .int => |s| s[y * w + x],
                .float => |s| if (std.math.isNan(s[y * w + x])) 0 else @intFromFloat(std.math.clamp(@round(s[y * w + x]), -1e9, 1e9)),
            };
            const ox = tc.rect.x0 + x - out.x0;
            const oy = tc.rect.y0 + y - out.y0;
            out.samples[oy * out.width + ox] = @intCast(std.math.clamp(v + half, 0, max));
        };
    }
}

/// The inverse RCT (G-6) or ICT (G-9) over components 0 to 2, when they
/// share a size and a filter.
fn inverseMct(tcs: []const tier2.Component, coefs: []Coefficients) Error!void {
    if (!std.meta.eql(tcs[0].rect, tcs[1].rect) or !std.meta.eql(tcs[0].rect, tcs[2].rect)) return;
    switch (coefs[0]) {
        .int => |y0| {
            if (coefs[1] != .int or coefs[2] != .int) return error.Malformed;
            for (y0, coefs[1].int, coefs[2].int) |*a, *b, *c| {
                // Wrapping: hostile coefficients give nonsense, not a trap.
                const g = a.* -% ((b.* +% c.*) >> 2);
                const r = c.* +% g;
                const bl = b.* +% g;
                a.* = r;
                b.* = g;
                c.* = bl;
            }
        },
        .float => |y0| {
            if (coefs[1] != .float or coefs[2] != .float) return error.Malformed;
            for (y0, coefs[1].float, coefs[2].float) |*a, *b, *c| {
                const y = a.*;
                const cb = b.*;
                const cr = c.*;
                a.* = y + 1.402 * cr;
                b.* = y - 0.34413 * cb - 0.71414 * cr;
                c.* = y + 1.772 * cb;
            }
        },
    }
}

const testing = std.testing;
const test_jpeg2000 = @import("test_jpeg2000.zig");

test {
    _ = codestream;
    _ = tier2;
    _ = tier1;
    _ = dwt;
}

const fixtures = struct {
    const gray_r1 = @embedFile("../testdata/jpeg2000/gray_r1.j2k");
    const gray = @embedFile("../testdata/jpeg2000/gray.j2k");
    const rgb = @embedFile("../testdata/jpeg2000/rgb.jp2");
    const tiled = @embedFile("../testdata/jpeg2000/tiled.j2k");
    const layers = @embedFile("../testdata/jpeg2000/layers.j2k");
    const rgba_jp2 = @embedFile("../testdata/jpeg2000/rgba.jp2");
    const rgba_j2k = @embedFile("../testdata/jpeg2000/rgba.j2k");
    const gray16 = @embedFile("../testdata/jpeg2000/gray16.j2k");
    const gray16_raw = @embedFile("../testdata/jpeg2000/gray16.raw");
    const rgb_lossy = @embedFile("../testdata/jpeg2000/rgb_lossy.jp2");
    const yuv420 = @embedFile("../testdata/jpeg2000/yuv420.j2k");
    const sop_eph = @embedFile("../testdata/jpeg2000/sop_eph.j2k");
    const pal8 = @embedFile("../testdata/jpeg2000/pal8.jp2");
    const pclr = @embedFile("../testdata/jpeg2000/pclr.jp2");
    const sycc = @embedFile("../testdata/jpeg2000/sycc.jp2");
};

const prog_rpcl = @embedFile("../testdata/jpeg2000/prog_rpcl.j2k");
const prog_pcrl = @embedFile("../testdata/jpeg2000/prog_pcrl.j2k");
const prog_cprl = @embedFile("../testdata/jpeg2000/prog_cprl.j2k");

/// Decodes `file` and compares it with OpenJPEG's decode (a PNG),
/// within `tolerance` per channel.
fn expectMatches(file: []const u8, reference: []const u8, tolerance: u8) !void {
    const got = try decode(testing.allocator, file, .{});
    defer got.deinit(testing.allocator);
    const want = try png.decode(testing.allocator, reference, .{});
    defer want.deinit(testing.allocator);
    try testing.expectEqual(want.width, got.width);
    try testing.expectEqual(want.height, got.height);
    var worst: u8 = 0;
    for (want.pixels, got.pixels) |w, g| for (0..4) |k| {
        const sh: u5 = @intCast(8 * k);
        const a: u8 = @truncate(w >> sh);
        const b: u8 = @truncate(g >> sh);
        worst = @max(worst, if (a > b) a - b else b - a);
    };
    if (worst > tolerance) {
        std.debug.print("worst difference {d}, tolerance {d}\n", .{ worst, tolerance });
        return error.TestExpectedEqual;
    }
}

test "one resolution, gray, lossless: exactly OpenJPEG's decode" {
    try expectMatches(fixtures.gray_r1, @embedFile("../testdata/jpeg2000/gray_r1.png"), 0);
}

test "lossless files decode exactly as OpenJPEG does: levels, RCT, tiles at offsets, layers, opacity" {
    try expectMatches(fixtures.gray, @embedFile("../testdata/jpeg2000/gray.png"), 0);
    try expectMatches(fixtures.rgb, @embedFile("../testdata/jpeg2000/rgb.png"), 0);
    try expectMatches(fixtures.tiled, @embedFile("../testdata/jpeg2000/tiled.png"), 0);
    try expectMatches(fixtures.layers, @embedFile("../testdata/jpeg2000/layers.png"), 0);
    try expectMatches(fixtures.rgba_jp2, @embedFile("../testdata/jpeg2000/rgba.png"), 0);
    try expectMatches(fixtures.rgba_j2k, @embedFile("../testdata/jpeg2000/rgba.png"), 0);
    try expectMatches(fixtures.sop_eph, @embedFile("../testdata/jpeg2000/sop_eph.png"), 0);
}

test "each of the five progression orders, with precincts and small code-blocks" {
    inline for (.{ "lrcp", "rlcp", "rpcl", "pcrl", "cprl" }) |order| {
        try expectMatches(@embedFile("../testdata/jpeg2000/prog_" ++ order ++ ".j2k"), @embedFile("../testdata/jpeg2000/prog_" ++ order ++ ".png"), 0);
    }
}

test "lossy 9/7 with ICT in layers is within a level of OpenJPEG's" {
    try expectMatches(fixtures.rgb_lossy, @embedFile("../testdata/jpeg2000/rgb_lossy.png"), 1);
}

test "subsampled 4:2:0 components take the nearest sample, read as YCbCr" {
    try expectMatches(fixtures.yuv420, @embedFile("../testdata/jpeg2000/yuv420.png"), 1);
}

test "16-bit gray comes back sample for sample" {
    var budget: usize = 1 << 24;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const raw = try decodeRaw(arena.allocator(), fixtures.gray16, .{}, &budget);
    try testing.expectEqual(16, raw.components[0].bits);
    for (raw.components[0].samples, 0..) |s, i| try testing.expectEqual(std.mem.readInt(u16, fixtures.gray16_raw[2 * i ..][0..2], .big), s);
}

test "palettes (pclr, cmap) and sYCC as Pillow reads them" {
    try expectMatches(fixtures.pal8, @embedFile("../testdata/jpeg2000/pal8.png"), 0);
    try expectMatches(fixtures.pclr, @embedFile("../testdata/jpeg2000/pclr.png"), 0);
    try expectMatches(fixtures.sycc, @embedFile("../testdata/jpeg2000/sycc.png"), 2);
}

test "every code-block style, as the test encoder writes it, decodes exactly as OpenJPEG does" {
    var pic: [32 * 32]u8 = undefined;
    test_jpeg2000.stylePicture(&pic);
    inline for (test_jpeg2000.style_fixtures) |f| {
        const file = @embedFile("../testdata/jpeg2000/styles_" ++ f[0] ++ ".j2k");
        // The committed file is still what the encoder writes.
        const again = try test_jpeg2000.styleStream(testing.allocator, &pic, 32, 32, f[1]);
        defer testing.allocator.free(again);
        try testing.expectEqualSlices(u8, file, again);
        try expectMatches(file, @embedFile("../testdata/jpeg2000/styles_" ++ f[0] ++ ".png"), 0);
    }
}

const test_icc = @import("../test_icc.zig");

/// The codestream inside a JP2 fixture.
fn codestreamOf(file: []const u8) []const u8 {
    return (readFile(file) catch unreachable).codestream.?;
}

/// A JP2 file: signature, `brand`, a header of `header` boxes, then
/// the codestream in a box written as `big` asks: 0 its plain length,
/// 1 an XL length, 2 a length of 0 (to the end). Test-only.
pub fn jp2(a: std.mem.Allocator, cs: []const u8, header: []const []const u8, brand: *const [4]u8, big: u2) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, jp2_signature);
    try out.appendSlice(a, "\x00\x00\x00\x14ftyp");
    try out.appendSlice(a, brand);
    try out.appendSlice(a, "\x00\x00\x00\x00");
    try out.appendSlice(a, brand);
    var hlen: u32 = 8;
    for (header) |h| hlen += @intCast(h.len);
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, hlen)));
    try out.appendSlice(a, "jp2h");
    for (header) |h| try out.appendSlice(a, h);
    switch (big) {
        0 => try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(cs.len + 8)))),
        1 => {
            try out.appendSlice(a, "\x00\x00\x00\x01");
        },
        else => try out.appendSlice(a, "\x00\x00\x00\x00"),
    }
    try out.appendSlice(a, "jp2c");
    if (big == 1) try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u64, cs.len + 16)));
    try out.appendSlice(a, cs);
    return out.items;
}

/// A header box of `kind` holding `body` (test-only, as `jp2`).
pub fn testBox(a: std.mem.Allocator, kind: *const [4]u8, body: []const u8) ![]u8 {
    const out = try a.alloc(u8, 8 + body.len);
    std.mem.writeInt(u32, out[0..4], @intCast(out.len), .big);
    @memcpy(out[4..8], kind);
    @memcpy(out[8..], body);
    return out;
}

test "colr: an ICC profile maps the colours to sRGB; one that doesn't read is ignored" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = codestreamOf(fixtures.rgb);
    const plain = try decode(testing.allocator, fixtures.rgb, .{});
    defer plain.deinit(testing.allocator);
    var pbuf: [1024]u8 = undefined;
    const prof = test_icc.adobeRgb(&pbuf);
    const t = icc.Transform.init(try icc.parse(prof));
    const want = try a.dupe(u32, plain.pixels);
    t.mapPixels(want);
    try testing.expect(!std.mem.eql(u32, want, plain.pixels));
    const colr = try testBox(a, "colr", try std.mem.concat(a, u8, &.{ "\x02\x00\x00", prof }));
    const got = try decode(testing.allocator, try jp2(a, cs, &.{colr}, "jp2 ", 0), .{});
    defer got.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, want, got.pixels);
    // A profile that doesn't parse: the plain decode.
    const junk = try testBox(a, "colr", "\x02\x00\x00not a profile");
    const kept = try decode(testing.allocator, try jp2(a, cs, &.{junk}, "jp2 ", 0), .{});
    defer kept.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, plain.pixels, kept.pixels);
}

test "XL and to-the-end box lengths, the jpx brand; a box past its parent is Malformed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = codestreamOf(fixtures.rgb);
    const plain = try decode(testing.allocator, fixtures.rgb, .{});
    defer plain.deinit(testing.allocator);
    const srgb = try testBox(a, "colr", "\x01\x00\x00\x00\x00\x00\x10");
    for ([_]u2{ 0, 1, 2 }) |big| for ([_]*const [4]u8{ "jp2 ", "jpx " }) |brand| {
        const got = try decode(testing.allocator, try jp2(a, cs, &.{srgb}, brand, big), .{});
        defer got.deinit(testing.allocator);
        try testing.expectEqualSlices(u32, plain.pixels, got.pixels);
    };
    try testing.expectError(error.Unsupported, decode(testing.allocator, try jp2(a, cs, &.{srgb}, "mjp2", 0), .{}));
    // A colr box claiming more than the header box holds.
    var long = try a.dupe(u8, srgb);
    std.mem.writeInt(u32, long[0..4], 200, .big);
    try testing.expectError(error.Malformed, decode(testing.allocator, try jp2(a, cs, &.{long}, "jp2 ", 0), .{}));
    // A codestream box longer than the file; a length under 8.
    var file = try jp2(a, cs, &.{srgb}, "jp2 ", 0);
    const at = std.mem.indexOf(u8, file, "jp2c").? - 4;
    std.mem.writeInt(u32, file[at..][0..4], @intCast(cs.len + 9), .big);
    try testing.expectError(error.Malformed, decode(testing.allocator, file, .{}));
    std.mem.writeInt(u32, file[at..][0..4], 5, .big);
    try testing.expectError(error.Malformed, decode(testing.allocator, file, .{}));
    // An XL length shorter than its own 16-byte head.
    const xl = try jp2(a, cs, &.{srgb}, "jp2 ", 1);
    const xat = std.mem.indexOf(u8, xl, "jp2c").? + 4;
    std.mem.writeInt(u64, xl[xat..][0..8], 12, .big);
    try testing.expectError(error.Malformed, decode(testing.allocator, xl, .{}));
}

test "cmap and cdef indexes past the channels are Malformed; cdef orders colours and names opacity" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = codestreamOf(fixtures.rgba_jp2);
    const srgb = try testBox(a, "colr", "\x01\x00\x00\x00\x00\x00\x10");
    const bad = try testBox(a, "cdef", "\x00\x01\x00\x04\x00\x01\x00\x00");
    try testing.expectError(error.Malformed, decode(testing.allocator, try jp2(a, cs, &.{ srgb, bad }, "jp2 ", 0), .{}));
    const pclr = try testBox(a, "pclr", "\x00\x02\x01\x07\x10\x20");
    const cmap = try testBox(a, "cmap", "\x00\x09\x01\x00");
    try testing.expectError(error.Malformed, decode(testing.allocator, try jp2(a, cs, &.{ srgb, pclr, cmap }, "jp2 ", 0), .{}));
    // Blue first, red last; channel 3 premultiplied opacity.
    const swap = try testBox(a, "cdef", "\x00\x04" ++ "\x00\x00\x00\x00\x00\x03" ++ "\x00\x01\x00\x00\x00\x02" ++ "\x00\x02\x00\x00\x00\x01" ++ "\x00\x03\x00\x02\x00\x00");
    var budget: usize = 1 << 24;
    const raw = try decodeRaw(a, try jp2(a, cs, &.{ srgb, swap }, "jp2 ", 0), .{}, &budget);
    try testing.expectEqual(2, raw.colour_channels[0].component);
    try testing.expectEqual(0, raw.colour_channels[2].component);
    try testing.expectEqual(Channel{ .component = 3, .kind = .premultiplied }, raw.opacity.?);
    // Premultiplied colours are kept, none past its opacity.
    const img = try toPixels(testing.allocator, &raw);
    defer img.deinit(testing.allocator);
    var clamped = false;
    for (img.pixels, 0..) |p, i| {
        const al = p >> 24;
        for ([_]u5{ 0, 8, 16 }) |sh| try testing.expect((p >> sh & 0xff) <= al);
        const x: u32 = @intCast(i % raw.width);
        const y: u32 = @intCast(i / raw.width);
        if (raw.value(raw.colour_channels[0], x, y) > raw.value(raw.opacity.?, x, y)) clamped = true;
    }
    try testing.expect(clamped);
}

test "every prefix and byte flips: an error or an image, never a crash; a cut-short codestream decodes as far as it goes" {
    // Flips that claim a bigger image are refused, not decoded at length.
    const small: Options = .{ .max_pixels = 1 << 14, .max_bytes = 4 << 20 };
    inline for (.{ fixtures.rgb_lossy, fixtures.pclr, fixtures.gray_r1 }) |file| {
        for (0..file.len) |n| {
            if (decode(testing.allocator, file[0..n], small)) |img| img.deinit(testing.allocator) else |_| {}
        }
    }
    // The tiled and precinct-ordered files: every prefix through their
    // headers and first packets, then one in 29 (each decodes whole, so
    // all of them take minutes in a debug build).
    inline for (.{ fixtures.tiled, prog_rpcl, prog_pcrl, prog_cprl }) |file| {
        var n: usize = 0;
        while (n < file.len) : (n += if (n < 384) 1 else 29) {
            if (decode(testing.allocator, file[0..n], small)) |img| img.deinit(testing.allocator) else |_| {}
        }
    }
    // Cut in the tile data: still an image.
    const cut = try decode(testing.allocator, fixtures.gray[0 .. fixtures.gray.len / 2], .{});
    cut.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(800);
    const rand = prng.random();
    inline for (.{ fixtures.rgb_lossy, fixtures.pal8, fixtures.sop_eph, @as([]const u8, @embedFile("../testdata/jpeg2000/styles_all.j2k")), fixtures.tiled, prog_rpcl, prog_pcrl, prog_cprl }) |file| {
        const copy = try testing.allocator.dupe(u8, file);
        defer testing.allocator.free(copy);
        for (0..if (file.len > 4096) 300 else 1000) |_| {
            @memcpy(copy, file);
            for (0..rand.intRangeAtMost(usize, 1, 4)) |_| copy[rand.uintLessThan(usize, copy.len)] ^= @as(u8, 1) << rand.int(u3);
            if (decode(testing.allocator, copy, small)) |img| img.deinit(testing.allocator) else |_| {}
        }
    }
}

fn decodeFree(gpa: std.mem.Allocator, file: []const u8) !void {
    const img = try decode(gpa, file, .{});
    img.deinit(gpa);
}

/// Every allocation failing in turn, through an allocator refusing
/// every resize, so the count doesn't hang on whether a block grew in
/// place (load.zig's `checkOom`).
fn checkOom(bytes: []const u8) !void {
    var no_resize: std.testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(no_resize.allocator(), decodeFree, .{bytes});
}

test "out of memory at every allocation leaks nothing" {
    try checkOom(fixtures.gray_r1);
    try checkOom(fixtures.pclr);
    try checkOom(@embedFile("../testdata/jpeg2000/styles_all.j2k"));
}

test "the budget is charged before memory is taken: a huge claimed image is refused with little allocated" {
    // SIZ claims 8000 x 8000 x 4 components; the data is one byte.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, "\xff\x4f\xff\x51\x00\x32\x00\x00");
    for ([_]u32{ 8000, 8000, 0, 0, 8000, 8000, 0, 0 }) |v| try out.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
    try out.appendSlice(testing.allocator, "\x00\x04\x07\x01\x01\x07\x01\x01\x07\x01\x01\x07\x01\x01");
    try out.appendSlice(testing.allocator, "\xff\x52\x00\x0c\x00\x00\x00\x01\x00\x05\x04\x04\x00\x01");
    try out.appendSlice(testing.allocator, "\xff\x5c\x00\x13\x40\x40\x48\x48\x50\x48\x48\x50\x48\x48\x50\x48\x48\x50\x48\x48\x50");
    try out.appendSlice(testing.allocator, "\xff\x90\x00\x0a\x00\x00\x00\x00\x00\x0f\x00\x01\xff\x93\x00\xff\xd9");
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    var budget: usize = 64 << 20;
    var arena: std.heap.ArenaAllocator = .init(counting.allocator());
    defer arena.deinit();
    try testing.expectError(error.TooLarge, decodeRaw(arena.allocator(), out.items, .{}, &budget));
    try testing.expect(counting.allocated_bytes < 1 << 16);
    // The least budget a decode takes (a tile's given back, so its peak,
    // not its sum); a byte short of it refused, and what's left
    // charged after it is at least the components it keeps.
    var lo: usize = 0;
    var hi: usize = 1 << 24;
    while (lo + 1 < hi) {
        const mid = (lo + hi) / 2;
        var b = mid;
        if (decodeRaw(arena.allocator(), fixtures.gray_r1, .{}, &b)) |_| hi = mid else |_| lo = mid;
    }
    var short = hi - 1;
    try testing.expectError(error.TooLarge, decodeRaw(arena.allocator(), fixtures.gray_r1, .{}, &short));
    var exact = hi;
    const raw = try decodeRaw(arena.allocator(), fixtures.gray_r1, .{}, &exact);
    try testing.expect(hi - exact >= raw.components[0].samples.len * 2);
}

test "tier-1 work past max_work_per_sample is TooLarge" {
    try testing.expectError(error.TooLarge, decode(testing.allocator, fixtures.gray, .{ .max_work_per_sample = 2 }));
    const img = try decode(testing.allocator, fixtures.gray, .{ .max_work_per_sample = 91 });
    img.deinit(testing.allocator);
}

test "#800 review: a tile's memory is given back once it's done: a tiled image whose tiles together pass the budget decodes" {
    // tiled.j2k's nine tiles took 350,226 bytes charged one after
    // another; at most one tile at a time, it needs 120,671.
    const img = try decode(testing.allocator, fixtures.tiled, .{ .max_bytes = 200_000 });
    img.deinit(testing.allocator);
    try testing.expectError(error.TooLarge, decode(testing.allocator, fixtures.tiled, .{ .max_bytes = 100_000 }));
}

test "#800 review: into the caller's arena, which keeps what's freed into it, a tile's memory isn't given back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var budget: usize = 200_000; // enough for decode, which refunds
    try testing.expectError(error.TooLarge, decodeRaw(arena.allocator(), fixtures.tiled, .{}, &budget));
}

test "#800 review: CMYK, named or by its profile, is Unsupported, its K never opacity" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = fixtures.rgba_j2k; // four components
    const cmyk = try testBox(a, "colr", "\x01\x00\x00\x00\x00\x00\x0c");
    try testing.expectError(error.Unsupported, decode(testing.allocator, try jp2(a, cs, &.{cmyk}, "jp2 ", 0), .{}));
    var pbuf: [256]u8 = undefined;
    const prof = test_icc.build(&pbuf, "CMYK", &.{});
    const by_icc = try testBox(a, "colr", try std.mem.concat(a, u8, &.{ "\x02\x00\x00", prof }));
    try testing.expectError(error.Unsupported, decode(testing.allocator, try jp2(a, cs, &.{by_icc}, "jp2 ", 0), .{}));
    // #922 review: a caller naming its own space (a PDF's) skips `colr`.
    var budget: usize = 1 << 24;
    const raw = try decodeRaw(a, try jp2(a, cs, &.{by_icc}, "jp2 ", 0), .{ .read_colour = false }, &budget);
    try testing.expect(raw.colour == .unknown);
}

test "#800 review: a palette column deeper than 16 bits is Unsupported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = codestreamOf(fixtures.rgb);
    const srgb = try testBox(a, "colr", "\x01\x00\x00\x00\x00\x00\x10");
    const pclr = try testBox(a, "pclr", "\x00\x01\x01\x10\x00\x00\x00");
    const cmap = try testBox(a, "cmap", "\x00\x00\x01\x00");
    try testing.expectError(error.Unsupported, decode(testing.allocator, try jp2(a, cs, &.{ srgb, pclr, cmap }, "jp2 ", 0), .{}));
}
