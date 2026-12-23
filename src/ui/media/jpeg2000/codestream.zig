// SPDX-License-Identifier: MIT

//! The JPEG 2000 codestream's markers (T.800 Annex A) and the geometry
//! they define (Annex B): the image and tile grids on the reference
//! grid, each tile's components, resolutions and bands.
//!
//! A codestream is SOC, SIZ (sizes, components), the rest of the main
//! header (COD and COC: coding styles; QCD and QCC: quantization), then
//! tile-parts: SOT, a tile header that may override the main one, SOD
//! and the tile-part's coded data. `parse` reads the headers and gathers
//! each tile's tile-parts into one buffer; tier-2 (`tier2.zig`) reads
//! the packets in it.
//!
//! A component's coding style: tile COC, else tile COD, else main COC,
//! else main COD (A.6.2). Its quantization: tile QCC, else tile QCD,
//! else main QCC, else main QCD (A.6.5).
//!
//! Spec: ITU-T T.800 (11/2015) | ISO/IEC 15444-1, A.2-A.6 (markers),
//! B.2-B.6 (image, tiles, tile-components, resolutions, bands), E.1
//! (quantization step sizes and bit-planes, E-2, E-3, E-5).
//!
//! Untrusted input: every count and size is checked before anything is
//! allocated: at most `max_components` components of 1 to 16 bits,
//! subsampling 1 to 255, the image area within `max_pixels`, at most
//! `max_tiles` tiles, `max_levels` decomposition levels, code-block
//! exponents 2 to 10 summing to at most 12; tile data is charged to the
//! caller's budget. Malformed headers are `Malformed`; a codestream cut
//! short keeps the tiles read so far.
//! ponytail: POC (progression changes), PPM and PPT (packed packet
//! headers), RGN (region of interest), CAP and Rsiz bit 14 (HTJ2K) and
//! bit 15 (Part 2) are `Unsupported`; POC would add ranges to the
//! packet order, PPM/PPT a header reader of their own, RGN a shift after
//! tier-1. PLT, PLM, TLM, CRG, CPF and COM are skipped.

const std = @import("std");

/// Why a codestream couldn't be read.
pub const Error = error{
    /// Markers or values that make no sense.
    Malformed,
    /// A feature of the codestream not decoded here.
    Unsupported,
    /// Past the image or memory budget.
    TooLarge,
} || std.mem.Allocator.Error;

/// The most components an image may have.
pub const max_components = 16;
/// The most decomposition levels (so at most 33 resolutions).
pub const max_levels = 32;
/// The most tiles (Isot is 16 bits).
pub const max_tiles = 65535;
/// The most bands a component has: LL, then three a level.
pub const max_bands = 3 * max_levels + 1;

/// A component as SIZ gives it.
pub const Component = struct {
    /// Bit depth, 1 to 16.
    bits: u5,
    signed: bool,
    /// Subsampling on the reference grid, 1 to 255.
    dx: u8,
    dy: u8,
};

/// The order packets come in (Table A.16).
pub const Progression = enum(u8) { lrcp, rlcp, rpcl, pcrl, cprl };

/// Code-block style bits (Table A.19).
pub const Style = struct {
    pub const bypass: u8 = 1;
    pub const reset: u8 = 2;
    pub const termall: u8 = 4;
    pub const causal: u8 = 8;
    pub const predictable: u8 = 16;
    pub const segmentation: u8 = 32;
};

/// A component's coding style: COD's SPcod or COC's SPcoc.
pub const Coding = struct {
    /// Decomposition levels, 0 to `max_levels`.
    levels: u8,
    /// Code-block width and height exponents, 2 to 10.
    cbw: u4,
    cbh: u4,
    /// `Style` bits.
    style: u8,
    /// The 5/3 wavelet (reversible) or the 9/7.
    reversible: bool,
    /// Precinct exponents per resolution: PPx in the low nibble, PPy in
    /// the high one (15 and 15 when none are given).
    precincts: [max_levels + 1]u8,
};

/// COD's parts that hold for a whole tile.
pub const Cod = struct {
    sop: bool,
    eph: bool,
    progression: Progression,
    /// Quality layers, 1 to 65535.
    layers: u16,
    /// The multiple component transform (RCT or ICT) on components 0-2.
    mct: bool,
    coding: Coding,
};

/// Quantization (QCD or QCC).
pub const Quant = struct {
    /// 0 none, 1 scalar derived, 2 scalar expounded.
    style: u2,
    guard: u3,
    /// Each band's exponent (high 5 bits) and mantissa (low 11).
    steps: [max_bands]u16,
    count: u8,

    /// Band `b`'s (0 LL, then HL, LH, HH a level from the coarsest)
    /// exponent and mantissa, for a component of `levels` levels. Null
    /// when the marker gave too few.
    pub fn step(q: *const Quant, levels: u8, b: usize) ?struct { exponent: u5, mantissa: u11 } {
        if (q.style == 1) {
            // E-5: the LL band's exponent, less a level for each finer one.
            const e0: i32 = q.steps[0] >> 11;
            const level: i32 = if (b == 0) levels else @as(i32, levels) - @as(i32, @intCast((b - 1) / 3));
            const e = e0 - levels + level;
            if (e < 0) return null;
            return .{ .exponent = @intCast(e), .mantissa = @truncate(q.steps[0]) };
        }
        if (b >= q.count) return null;
        return .{ .exponent = @intCast(q.steps[b] >> 11), .mantissa = @truncate(q.steps[b]) };
    }
};

/// A tile header's overrides, or the main header's.
pub const Defaults = struct {
    cod: ?Cod = null,
    coc: [max_components]?Coding = @splat(null),
    qcd: ?Quant = null,
    qcc: [max_components]?Quant = @splat(null),
};

/// A rectangle on some grid, x0 and y0 in, x1 and y1 out.
pub const Rect = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,

    pub fn width(r: Rect) u32 {
        return r.x1 - r.x0;
    }

    pub fn height(r: Rect) u32 {
        return r.y1 - r.y0;
    }

    pub fn area(r: Rect) u64 {
        return @as(u64, r.width()) * r.height();
    }
};

/// A tile: its overrides and coded data.
pub const Tile = struct {
    index: u16,
    /// Its tile header's overrides, made when it has any.
    header: ?*Defaults = null,
    /// Its tile-parts' data, in the order they came.
    data: std.ArrayList(u8) = .empty,
    /// Whether a tile-part of it came.
    seen: bool = false,
};

/// The main header and the tiles.
pub const Codestream = struct {
    /// The image area on the reference grid.
    image: Rect,
    /// The tile grid's origin and tile size.
    tx0: u32,
    ty0: u32,
    tw: u32,
    th: u32,
    tiles_x: u32,
    tiles_y: u32,
    components: []Component,
    main: Defaults,
    /// Every tile, by index.
    tiles: []Tile,

    /// Tile `t`'s area on the reference grid (B-7).
    pub fn tileRect(c: *const Codestream, t: u32) Rect {
        const p = t % c.tiles_x;
        const q = t / c.tiles_x;
        return .{
            .x0 = @max(clampU32(@as(u64, c.tx0) + @as(u64, p) * c.tw), c.image.x0),
            .y0 = @max(clampU32(@as(u64, c.ty0) + @as(u64, q) * c.th), c.image.y0),
            .x1 = @min(clampU32(@as(u64, c.tx0) + @as(u64, p + 1) * c.tw), c.image.x1),
            .y1 = @min(clampU32(@as(u64, c.ty0) + @as(u64, q + 1) * c.th), c.image.y1),
        };
    }

    /// Component `i`'s coding style in tile `t`.
    pub fn coding(c: *const Codestream, t: *const Tile, i: usize) Coding {
        if (t.header) |h| {
            if (h.coc[i]) |s| return s;
            if (h.cod) |s| return s.coding;
        }
        if (c.main.coc[i]) |s| return s;
        return c.main.cod.?.coding; // parse refuses a main header without COD
    }

    /// Tile `t`'s COD.
    pub fn cod(c: *const Codestream, t: *const Tile) Cod {
        if (t.header) |h| if (h.cod) |s| return s;
        return c.main.cod.?;
    }

    /// Component `i`'s quantization in tile `t`.
    pub fn quant(c: *const Codestream, t: *const Tile, i: usize) *const Quant {
        if (t.header) |h| {
            if (h.qcc[i]) |*q| return q;
            if (h.qcd) |*q| return q;
        }
        if (c.main.qcc[i]) |*q| return q;
        return &c.main.qcd.?; // parse refuses a main header without QCD
    }
};

/// How much `parse` takes on.
pub const Limits = struct {
    /// The most samples the image area may have.
    max_pixels: u64 = 1 << 26,
};

/// Reads a codestream (from SOC). Allocates with `a` and charges what it
/// allocates to `budget` (bytes); `a` an arena, nothing is freed.
pub fn parse(a: std.mem.Allocator, bytes: []const u8, limits: Limits, budget: *usize) Error!Codestream {
    var r: Reader = .{ .bytes = bytes };
    if (try r.int(u16) != 0xff4f) return error.Malformed;
    if (try r.int(u16) != 0xff51) return error.Malformed;
    var c = try readSiz(a, &r, limits, budget);
    // The main header, to the first SOT.
    while (true) {
        const marker = try r.int(u16);
        if (marker == 0xff90) break;
        try readMarker(&r, marker, &c.main, c.components.len);
    }
    if (c.main.cod == null or c.main.qcd == null) return error.Malformed;
    // Tile-parts: SOT, a tile header, SOD, data.
    var at = r.at - 2;
    while (at + 2 <= bytes.len) {
        var t: Reader = .{ .bytes = bytes, .at = at };
        const marker = t.int(u16) catch break;
        if (marker != 0xff90) break; // EOC, or junk: the tiles so far
        if ((t.int(u16) catch break) != 10) return error.Malformed;
        const index = t.int(u16) catch break;
        const psot = t.int(u32) catch break;
        _ = t.int(u16) catch break; // TPsot, TNsot
        if (index >= c.tiles.len) return error.Malformed;
        const tile = &c.tiles[index];
        while (true) {
            const m = t.int(u16) catch return c;
            if (m == 0xff93) break;
            if (tile.header == null) {
                try charge(budget, @sizeOf(Defaults));
                const h = try a.create(Defaults);
                h.* = .{};
                tile.header = h;
            }
            // A segment the bytes end inside: cut short, the tiles so
            // far kept (markers 0xFF30 to 0xFF3F have no segment).
            if (m < 0xff30 or m > 0xff3f) {
                if (t.at + 2 > bytes.len) return c;
                if (t.at + std.mem.readInt(u16, bytes[t.at..][0..2], .big) > bytes.len) return c;
            }
            try readMarker(&t, m, tile.header.?, c.components.len);
        }
        const end: usize = if (psot == 0) bytes.len else @min(bytes.len, at + @as(u64, psot));
        if (psot != 0 and at + @as(u64, psot) < t.at) return error.Malformed;
        var data = bytes[t.at..end];
        if (psot == 0 and data.len >= 2 and std.mem.eql(u8, data[data.len - 2 ..], "\xff\xd9")) data = data[0 .. data.len - 2];
        try reserve(u8, &tile.data, a, data.len, budget);
        tile.data.appendSliceAssumeCapacity(data);
        tile.seen = true;
        if (psot == 0) break;
        at = end;
    }
    return c;
}

fn readSiz(a: std.mem.Allocator, r: *Reader, limits: Limits, budget: *usize) Error!Codestream {
    const len = try r.int(u16);
    const rsiz = try r.int(u16);
    if (rsiz & 0xc000 != 0) return error.Unsupported;
    const x1 = try r.int(u32);
    const y1 = try r.int(u32);
    const x0 = try r.int(u32);
    const y0 = try r.int(u32);
    const tw = try r.int(u32);
    const th = try r.int(u32);
    const tx0 = try r.int(u32);
    const ty0 = try r.int(u32);
    const n = try r.int(u16);
    if (n == 0 or len != 38 + 3 * @as(u32, n)) return error.Malformed;
    if (n > max_components) return error.Unsupported;
    if (x1 <= x0 or y1 <= y0 or tw == 0 or th == 0) return error.Malformed;
    // B.3: the first tile holds the image's origin.
    if (tx0 > x0 or ty0 > y0 or @as(u64, tx0) + tw <= x0 or @as(u64, ty0) + th <= y0) return error.Malformed;
    if (@as(u64, x1 - x0) * (y1 - y0) > limits.max_pixels) return error.TooLarge;
    const tiles_x = ceilDiv(x1 - tx0, tw);
    const tiles_y = ceilDiv(y1 - ty0, th);
    if (@as(u64, tiles_x) * tiles_y > max_tiles) return error.TooLarge;
    var comps: [max_components]Component = undefined;
    for (comps[0..n]) |*comp| {
        const s = try r.int(u8);
        if (s & 0x7f > 15) return error.Unsupported;
        const dx = try r.int(u8);
        const dy = try r.int(u8);
        if (dx == 0 or dy == 0) return error.Malformed;
        // A component with no samples (B-12 gives it an empty area).
        if (ceilDiv(x1, dx) == ceilDiv(x0, dx) or ceilDiv(y1, dy) == ceilDiv(y0, dy)) return error.Malformed;
        comp.* = .{ .bits = @intCast((s & 0x7f) + 1), .signed = s & 0x80 != 0, .dx = dx, .dy = dy };
    }
    const count = tiles_x * tiles_y;
    try charge(budget, @sizeOf(Component) * n + @sizeOf(Tile) * @as(usize, count));
    const tiles = try a.alloc(Tile, count);
    for (tiles, 0..) |*t, i| t.* = .{ .index = @intCast(i) };
    return .{
        .image = .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 },
        .tx0 = tx0,
        .ty0 = ty0,
        .tw = tw,
        .th = th,
        .tiles_x = tiles_x,
        .tiles_y = tiles_y,
        .components = try a.dupe(Component, comps[0..n]),
        .main = .{},
        .tiles = tiles,
    };
}

/// Reads one marker segment of a main or tile header into `d`.
fn readMarker(r: *Reader, marker: u16, d: *Defaults, components: usize) Error!void {
    if (marker < 0xff30) return error.Malformed;
    if (marker <= 0xff3f) return; // no segment
    const len = try r.int(u16);
    if (len < 2) return error.Malformed;
    var s: Reader = .{ .bytes = try r.take(len - 2) };
    switch (marker) {
        0xff52 => {
            const scod = try s.int(u8);
            const prog = try s.int(u8);
            const layers = try s.int(u16);
            const mct = try s.int(u8);
            if (prog > 4 or layers == 0) return error.Malformed;
            if (mct > 1) return error.Unsupported;
            d.cod = .{
                .sop = scod & 2 != 0,
                .eph = scod & 4 != 0,
                .progression = @fromBackingInt(@intCast(prog)),
                .layers = layers,
                .mct = mct == 1,
                .coding = try readCoding(&s, scod & 1 != 0),
            };
        },
        0xff53 => {
            const i = try componentIndex(&s, components);
            const scoc = try s.int(u8);
            d.coc[i] = try readCoding(&s, scoc & 1 != 0);
        },
        0xff5c => d.qcd = try readQuant(&s),
        0xff5d => {
            const i = try componentIndex(&s, components);
            d.qcc[i] = try readQuant(&s);
        },
        // RGN, POC, PPM, PPT, CAP.
        0xff5e, 0xff5f, 0xff60, 0xff61, 0xff50 => return error.Unsupported,
        // TLM, PLM, PLT, CRG, COM, CPF and the rest: skipped.
        else => {},
    }
}

fn componentIndex(s: *Reader, components: usize) Error!usize {
    const i: usize = if (components < 257) try s.int(u8) else try s.int(u16);
    if (i >= components) return error.Malformed;
    return i;
}

fn readCoding(s: *Reader, precincts: bool) Error!Coding {
    const levels = try s.int(u8);
    const cbw = try s.int(u8);
    const cbh = try s.int(u8);
    const style = try s.int(u8);
    const transform = try s.int(u8);
    if (levels > max_levels) return error.Malformed;
    if (cbw > 8 or cbh > 8 or cbw + cbh > 8) return error.Malformed;
    if (style & 0xc0 != 0) return error.Unsupported; // HTJ2K, mixed
    if (transform > 1) return error.Unsupported;
    var c: Coding = .{
        .levels = levels,
        .cbw = @intCast(cbw + 2),
        .cbh = @intCast(cbh + 2),
        .style = style,
        .reversible = transform == 1,
        .precincts = @splat(0xff),
    };
    if (precincts) for (c.precincts[0 .. levels + 1], 0..) |*p, res| {
        p.* = try s.int(u8);
        // Only the lowest resolution may have 1-sample precincts: the
        // others' bands take half the exponent.
        if (res > 0 and (p.* & 0xf == 0 or p.* >> 4 == 0)) return error.Malformed;
    };
    return c;
}

fn readQuant(s: *Reader) Error!Quant {
    const sq = try s.int(u8);
    var q: Quant = .{ .style = @intCast(sq & 3), .guard = @intCast(sq >> 5), .steps = @splat(0), .count = 0 };
    if (sq & 0x1f > 2) return error.Malformed;
    const rest = s.bytes.len - s.at;
    const n = switch (q.style) {
        0 => rest,
        1 => if (rest == 2) 1 else return error.Malformed,
        else => if (rest % 2 == 0) rest / 2 else return error.Malformed,
    };
    if (n == 0 or n > max_bands) return error.Malformed;
    for (q.steps[0..n]) |*st| st.* = if (q.style == 0) @as(u16, try s.int(u8) >> 3) << 11 else try s.int(u16);
    q.count = @intCast(n);
    return q;
}

/// A band's orientation: LL, HL (horizontally high-pass), LH, HH.
pub const Orientation = enum(u2) { ll, hl, lh, hh };

/// A tile-component's area (B-12): the tile's on the component's grid.
pub fn componentRect(tile: Rect, comp: Component) Rect {
    return .{
        .x0 = ceilDiv(tile.x0, comp.dx),
        .y0 = ceilDiv(tile.y0, comp.dy),
        .x1 = ceilDiv(tile.x1, comp.dx),
        .y1 = ceilDiv(tile.y1, comp.dy),
    };
}

/// Resolution `r`'s area (B-14) of a tile-component of `levels` levels.
pub fn resolutionRect(tc: Rect, levels: u8, r: u8) Rect {
    const shift: u6 = @intCast(levels - r);
    return .{
        .x0 = ceilShift(tc.x0, shift),
        .y0 = ceilShift(tc.y0, shift),
        .x1 = ceilShift(tc.x1, shift),
        .y1 = ceilShift(tc.y1, shift),
    };
}

/// A band's area (B-15): the LL band of the lowest resolution, or a
/// high-pass band of decomposition level `level` (1 the finest).
pub fn bandRect(tc: Rect, level: u8, o: Orientation) Rect {
    const xo: u64 = @intFromBool(o == .hl or o == .hh);
    const yo: u64 = @intFromBool(o == .lh or o == .hh);
    return .{
        .x0 = bandEdge(tc.x0, level, xo),
        .y0 = bandEdge(tc.y0, level, yo),
        .x1 = bandEdge(tc.x1, level, xo),
        .y1 = bandEdge(tc.y1, level, yo),
    };
}

/// ceil((v - 2^(level-1) * o) / 2^level), never below 0 (as v >= the
/// offset whenever o is 1 and v > 0; v = 0 gives 0 as the spec's).
fn bandEdge(v: u32, level: u8, o: u64) u32 {
    if (level == 0) return v;
    const half = o << @intCast(level - 1);
    const s = @as(u64, v);
    if (s < half) return 0;
    return @intCast((s - half + (@as(u64, 1) << @intCast(level)) - 1) >> @intCast(level));
}

/// ceil(a / b) without overflow.
pub fn ceilDiv(a: u32, b: u32) u32 {
    return @intCast((@as(u64, a) + b - 1) / b);
}

/// ceil(a / 2^s).
pub fn ceilShift(a: u32, s: u6) u32 {
    return @intCast((@as(u64, a) + (@as(u64, 1) << s) - 1) >> s);
}

fn clampU32(v: u64) u32 {
    return @intCast(@min(v, std.math.maxInt(u32)));
}

/// Takes `n` bytes from `budget`, or `TooLarge`.
pub fn charge(budget: *usize, n: usize) Error!void {
    if (n > budget.*) return error.TooLarge;
    budget.* -= n;
}

/// Room in `list` for `extra` more items, its new capacity charged to
/// `budget` whole before it's taken (a grown list's old block may stay
/// in an arena).
pub fn reserve(comptime T: type, list: *std.ArrayList(T), a: std.mem.Allocator, extra: usize, budget: *usize) Error!void {
    const want = std.math.add(usize, list.items.len, extra) catch return error.TooLarge;
    if (want <= list.capacity) return;
    const cap = std.ArrayList(T).growCapacity(want);
    try charge(budget, std.math.mul(usize, cap, @sizeOf(T)) catch return error.TooLarge);
    try list.ensureTotalCapacityPrecise(a, cap);
}

/// Big-endian reads, every one checked.
pub const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.bytes.len - r.at) return error.Malformed;
        defer r.at += n;
        return r.bytes[r.at..][0..n];
    }

    pub fn int(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }
};

const testing = std.testing;

/// A marker segment: the marker, its length, then `body`.
fn segment(out: *std.ArrayList(u8), marker: u16, body: []const u8) !void {
    try out.print(testing.allocator, "{c}{c}{c}{c}", .{ @as(u8, @intCast(marker >> 8)), @as(u8, @truncate(marker)), @as(u8, @intCast((body.len + 2) >> 8)), @as(u8, @truncate(body.len + 2)) });
    try out.appendSlice(testing.allocator, body);
}

const Siz = struct {
    rsiz: u16 = 0,
    x1: u32 = 64,
    y1: u32 = 48,
    x0: u32 = 0,
    y0: u32 = 0,
    tw: u32 = 64,
    th: u32 = 48,
    tx0: u32 = 0,
    ty0: u32 = 0,
    comps: []const [3]u8 = &.{.{ 7, 1, 1 }},
};

fn sizBody(buf: []u8, s: Siz) []u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeInt(u16, s.rsiz, .big) catch unreachable;
    for ([_]u32{ s.x1, s.y1, s.x0, s.y0, s.tw, s.th, s.tx0, s.ty0 }) |v| w.writeInt(u32, v, .big) catch unreachable;
    w.writeInt(u16, @intCast(s.comps.len), .big) catch unreachable;
    for (s.comps) |c| w.writeAll(&c) catch unreachable;
    return w.buffered();
}

/// A main header with `siz` and the given segments, then one tile-part
/// of `data`.
fn stream(out: *std.ArrayList(u8), siz: Siz, segments: []const struct { u16, []const u8 }, data: []const u8) !void {
    try out.appendSlice(testing.allocator, "\xff\x4f");
    var buf: [256]u8 = undefined;
    try segment(out, 0xff51, sizBody(&buf, siz));
    for (segments) |s| try segment(out, s[0], s[1]);
    const psot: u32 = @intCast(14 + data.len);
    try out.appendSlice(testing.allocator, &.{ 0xff, 0x90, 0, 10, 0, 0, @intCast(psot >> 24), @truncate(psot >> 16), @truncate(psot >> 8), @truncate(psot), 0, 1, 0xff, 0x93 });
    try out.appendSlice(testing.allocator, data);
    try out.appendSlice(testing.allocator, "\xff\xd9");
}

const cod_53 = "\x00\x00\x00\x01\x00\x05\x04\x04\x00\x01"; // LRCP, 1 layer, 5 levels, 64x64, 5/3
const qcd_none = "\x40\x40\x48\x48\x50\x48\x48\x50\x48\x48\x50\x48\x48\x50\x48\x48\x50";

fn parseTest(bytes: []const u8) Error!Codestream {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var budget: usize = 1 << 20;
    var c = try parse(arena.allocator(), bytes, .{}, &budget);
    // The tests read only what's copied out.
    c.components = &.{};
    c.tiles = &.{};
    return c;
}

test "SIZ, COD and QCD of a main header parse into sizes, styles and step sizes" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try stream(&out, .{ .x1 = 75, .y1 = 61, .x0 = 5, .y0 = 3, .tw = 32, .th = 32, .tx0 = 2, .ty0 = 1, .comps = &.{ .{ 7, 1, 1 }, .{ 0x8b, 2, 2 } } }, &.{
        .{ 0xff52, "\x06\x02\x00\x03\x01\x02\x02\x03\x29\x00" }, // SOP, EPH, RPCL, 3 layers, MCT, 2 levels, 16x32, styles, 9/7
        .{ 0xff5c, "\x22\x40\x00\x48\x01\x48\x02\x50\x03\x48\x04\x48\x05\x50\x06" }, // expounded, 1 guard bit
    }, "\x00");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var budget: usize = 1 << 20;
    const c = try parse(arena.allocator(), out.items, .{}, &budget);
    try testing.expectEqual(Rect{ .x0 = 5, .y0 = 3, .x1 = 75, .y1 = 61 }, c.image);
    try testing.expectEqual(3, c.tiles_x);
    try testing.expectEqual(2, c.tiles_y);
    try testing.expectEqual(Rect{ .x0 = 5, .y0 = 3, .x1 = 34, .y1 = 33 }, c.tileRect(0));
    try testing.expectEqual(Rect{ .x0 = 66, .y0 = 33, .x1 = 75, .y1 = 61 }, c.tileRect(5));
    try testing.expectEqual(Component{ .bits = 8, .signed = false, .dx = 1, .dy = 1 }, c.components[0]);
    try testing.expectEqual(Component{ .bits = 12, .signed = true, .dx = 2, .dy = 2 }, c.components[1]);
    const cod = c.main.cod.?;
    try testing.expect(cod.sop and cod.eph and cod.mct);
    try testing.expectEqual(Progression.rpcl, cod.progression);
    try testing.expectEqual(3, cod.layers);
    try testing.expectEqual(Coding{ .levels = 2, .cbw = 4, .cbh = 5, .style = 0x29, .reversible = false, .precincts = @splat(0xff) }, cod.coding);
    const q = c.main.qcd.?;
    try testing.expectEqual(1, q.guard);
    try testing.expectEqual(7, q.count);
    try testing.expectEqual(8, q.step(2, 0).?.exponent);
    try testing.expectEqual(0x5003, q.steps[3]);
    try testing.expectEqual(10, q.step(2, 3).?.exponent);
    try testing.expectEqual(3, q.step(2, 3).?.mantissa);
    try testing.expectEqual(null, q.step(3, 7)); // too few
    try testing.expectEqualStrings("\x00", c.tiles[0].data.items);
}

test "derived quantization takes the LL band's step, a level finer for each finer band (E-5)" {
    var q: Quant = .{ .style = 1, .guard = 2, .steps = @splat(0), .count = 1 };
    q.steps[0] = 9 << 11 | 100;
    try testing.expectEqual(9, q.step(3, 0).?.exponent);
    try testing.expectEqual(9, q.step(3, 1).?.exponent); // level 3
    try testing.expectEqual(8, q.step(3, 4).?.exponent); // level 2
    try testing.expectEqual(7, q.step(3, 9).?.exponent); // level 1
    try testing.expectEqual(100, q.step(3, 9).?.mantissa);
}

test "sizes, depths, counts and exponents past their bounds are refused before anything is allocated" {
    const Case = struct { Siz, []const u8, Error };
    const seventeen: [17][3]u8 = @splat(.{ 7, 1, 1 });
    const cases = [_]Case{
        .{ .{ .comps = &seventeen }, cod_53, error.Unsupported },
        .{ .{ .comps = &.{.{ 16, 1, 1 }} }, cod_53, error.Unsupported },
        .{ .{ .comps = &.{.{ 7, 0, 1 }} }, cod_53, error.Malformed },
        // Subsampled to no samples at all: x 61..64 on a grid of 4.
        .{ .{ .x0 = 61, .tx0 = 61, .comps = &.{.{ 7, 4, 1 }} }, cod_53, error.Malformed },
        .{ .{ .x1 = 1 << 14, .y1 = 1 << 13, .tw = 1 << 14, .th = 1 << 13 }, cod_53, error.TooLarge },
        .{ .{ .x1 = 1024, .y1 = 1024, .tw = 2, .th = 2 }, cod_53, error.TooLarge },
        .{ .{ .tx0 = 1 }, cod_53, error.Malformed },
        .{ .{ .x0 = 64 }, cod_53, error.Malformed },
        .{ .{ .rsiz = 0x4000 }, cod_53, error.Unsupported },
        .{ .{ .rsiz = 0x8000 }, cod_53, error.Unsupported },
        .{ .{}, "\x00\x00\x00\x01\x00\x05\x05\x05\x00\x01", error.Malformed }, // exponents 7 + 7
        .{ .{}, "\x00\x00\x00\x01\x00\x21\x04\x04\x00\x01", error.Malformed }, // 33 levels
        .{ .{}, "\x00\x00\x00\x01\x00\x05\x04\x04\x40\x01", error.Unsupported }, // HT
        .{ .{}, "\x00\x00\x00\x01\x00\x05\x04\x04\x00\x02", error.Unsupported }, // Part 2 kernel
        .{ .{}, "\x00\x00\x00\x00\x00\x05\x04\x04\x00\x01", error.Malformed }, // 0 layers
        .{ .{}, "\x01\x00\x00\x01\x00\x01\x04\x04\x00\x01\x55\x50", error.Malformed }, // PPx 0 past resolution 0
    };
    for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        try stream(&out, case[0], &.{ .{ 0xff52, case[1] }, .{ 0xff5c, qcd_none } }, "");
        try testing.expectError(case[2], parseTest(out.items));
    }
}

test "POC, PPM, PPT, RGN and CAP are Unsupported; PLT, COM and unknown segments are skipped" {
    for ([_]u16{ 0xff5f, 0xff60, 0xff5e, 0xff50 }) |m| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        try stream(&out, .{}, &.{ .{ 0xff52, cod_53 }, .{ 0xff5c, qcd_none }, .{ m, "\x00\x00\x00" } }, "");
        try testing.expectError(error.Unsupported, parseTest(out.items));
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try stream(&out, .{}, &.{ .{ 0xff64, "\x00\x01hi" }, .{ 0xff52, cod_53 }, .{ 0xff55, "\x00\x00" }, .{ 0xff5c, qcd_none }, .{ 0xff70, "?" } }, "");
    _ = try parseTest(out.items);
    // A PPT in a tile header.
    var ppt: std.ArrayList(u8) = .empty;
    defer ppt.deinit(testing.allocator);
    try stream(&ppt, .{}, &.{ .{ 0xff52, cod_53 }, .{ 0xff5c, qcd_none } }, "");
    const sod = std.mem.indexOf(u8, ppt.items, "\xff\x93").?;
    try ppt.insertSlice(testing.allocator, sod, "\xff\x61\x00\x03\x00");
    std.mem.writeInt(u32, ppt.items[sod - 6 ..][0..4], 19, .big);
    try testing.expectError(error.Unsupported, parseTest(ppt.items));
    // No COD, no QCD.
    var bare: std.ArrayList(u8) = .empty;
    defer bare.deinit(testing.allocator);
    try stream(&bare, .{}, &.{.{ 0xff52, cod_53 }}, "");
    try testing.expectError(error.Malformed, parseTest(bare.items));
}

test "a component's style: tile COC, then tile COD, then main COC, then main COD" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    // Main: COD 5 levels, COC for component 1 (3 levels), QCC for 2.
    try stream(&out, .{ .comps = &.{ .{ 7, 1, 1 }, .{ 7, 1, 1 }, .{ 7, 1, 1 } } }, &.{
        .{ 0xff52, cod_53 },
        .{ 0xff53, "\x01\x00\x03\x04\x04\x00\x01" },
        .{ 0xff5c, qcd_none },
        .{ 0xff5d, "\x02\x22\x40\x00" },
    }, "");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var budget: usize = 1 << 20;
    const c = try parse(arena.allocator(), out.items, .{}, &budget);
    var th: Defaults = .{};
    var t: Tile = .{ .index = 0, .header = &th };
    try testing.expectEqual(5, c.coding(&t, 0).levels);
    try testing.expectEqual(3, c.coding(&t, 1).levels);
    try testing.expectEqual(0, c.quant(&t, 0).style);
    try testing.expectEqual(2, c.quant(&t, 2).style);
    // A tile COD wins over the main COC; a tile COC over the tile COD.
    var cod = c.main.cod.?;
    cod.coding.levels = 1;
    th.cod = cod;
    try testing.expectEqual(1, c.coding(&t, 1).levels);
    var coc = cod.coding;
    coc.levels = 4;
    th.coc[2] = coc;
    try testing.expectEqual(4, c.coding(&t, 2).levels);
    try testing.expectEqual(1, c.coding(&t, 0).levels);
    th.qcd = c.main.qcd;
    try testing.expectEqual(0, c.quant(&t, 2).style);
}

test "tile-parts gather per tile in any order; Psot 0 runs to EOC; a cut-short stream keeps its tiles" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try stream(&out, .{ .tw = 32 }, &.{ .{ 0xff52, cod_53 }, .{ 0xff5c, qcd_none } }, "");
    out.shrinkRetainingCapacity(out.items.len - 16); // to the first SOT
    const parts = [_]struct { u16, []const u8, bool }{ .{ 1, "ab", false }, .{ 0, "cd", false }, .{ 1, "ef", true } };
    for (parts) |p| {
        const psot: u32 = if (p[2]) 0 else @intCast(14 + p[1].len);
        try out.appendSlice(testing.allocator, &.{ 0xff, 0x90, 0, 10, 0, @intCast(p[0]), @intCast(psot >> 24), @truncate(psot >> 16), @truncate(psot >> 8), @truncate(psot), 0, 0, 0xff, 0x93 });
        try out.appendSlice(testing.allocator, p[1]);
    }
    try out.appendSlice(testing.allocator, "\xff\xd9");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var budget: usize = 1 << 20;
    const c = try parse(arena.allocator(), out.items, .{}, &budget);
    try testing.expectEqualStrings("cd", c.tiles[0].data.items);
    try testing.expectEqualStrings("abef", c.tiles[1].data.items);
    // Cut short in the last tile-part's header: the tiles before it stay.
    const cut = try parse(arena.allocator(), out.items[0 .. out.items.len - 8], .{}, &budget);
    try testing.expectEqualStrings("ab", cut.tiles[1].data.items);
    try testing.expectEqualStrings("cd", cut.tiles[0].data.items);
    // Cut short inside a tile-part header's COD segment: the same.
    var mid: std.ArrayList(u8) = .empty;
    defer mid.deinit(testing.allocator);
    try mid.appendSlice(testing.allocator, out.items[0 .. out.items.len - 2 - 16]); // the last tile-part gone
    try mid.appendSlice(testing.allocator, &.{ 0xff, 0x90, 0, 10, 0, 1, 0, 0, 0, 0, 0, 0, 0xff, 0x52, 0, 12, 0, 0 });
    const in_cod = try parse(arena.allocator(), mid.items, .{}, &budget);
    try testing.expectEqualStrings("ab", in_cod.tiles[1].data.items);
    try testing.expectEqualStrings("cd", in_cod.tiles[0].data.items);
    // Tile data is charged.
    var small: usize = 2000;
    _ = try parse(arena.allocator(), out.items, .{}, &small);
    var tiny: usize = @sizeOf(Component) + 2 * @sizeOf(Tile) + 3;
    try testing.expectError(error.TooLarge, parse(arena.allocator(), out.items, .{}, &tiny));
}

test "bands' areas at odd origins follow B-15" {
    // A tile-component from (3, 5) to (20, 14), 2 levels.
    const tc: Rect = .{ .x0 = 3, .y0 = 5, .x1 = 20, .y1 = 14 };
    try testing.expectEqual(Rect{ .x0 = 1, .y0 = 2, .x1 = 5, .y1 = 4 }, resolutionRect(tc, 2, 0));
    try testing.expectEqual(Rect{ .x0 = 2, .y0 = 3, .x1 = 10, .y1 = 7 }, resolutionRect(tc, 2, 1));
    try testing.expectEqual(Rect{ .x0 = 1, .y0 = 2, .x1 = 5, .y1 = 4 }, bandRect(tc, 2, .ll));
    // Level 1: HL starts at ceil((3 - 1) / 2) = 1, LL-side y at ceil(5 / 2).
    try testing.expectEqual(Rect{ .x0 = 1, .y0 = 3, .x1 = 10, .y1 = 7 }, bandRect(tc, 1, .hl));
    try testing.expectEqual(Rect{ .x0 = 2, .y0 = 2, .x1 = 10, .y1 = 7 }, bandRect(tc, 1, .lh));
    try testing.expectEqual(Rect{ .x0 = 1, .y0 = 2, .x1 = 10, .y1 = 7 }, bandRect(tc, 1, .hh));
    // Level 2's high bands: ceil((v - 2) / 4).
    try testing.expectEqual(Rect{ .x0 = 1, .y0 = 1, .x1 = 5, .y1 = 3 }, bandRect(tc, 2, .hh));
    // Every band of a level together is the resolution's area.
    const r1 = resolutionRect(tc, 2, 1);
    try testing.expectEqual(r1.width(), bandRect(tc, 2, .ll).width() + bandRect(tc, 2, .hl).width());
    try testing.expectEqual(r1.height(), bandRect(tc, 2, .ll).height() + bandRect(tc, 2, .lh).height());
}

test "#800 review: what a tile's data grows into is charged, not only its length" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try stream(&out, .{}, &.{ .{ 0xff52, cod_53 }, .{ 0xff5c, qcd_none } }, "");
    out.shrinkRetainingCapacity(out.items.len - 16); // to the first SOT
    for (0..40) |_| try out.appendSlice(testing.allocator, &.{ 0xff, 0x90, 0, 10, 0, 0, 0, 0, 0, 17, 0, 0, 0xff, 0x93, 1, 2, 3 });
    try out.appendSlice(testing.allocator, "\xff\xd9");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var counting = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const start: usize = 1 << 20;
    var budget = start;
    const c = try parse(counting.allocator(), out.items, .{}, &budget);
    try testing.expectEqual(120, c.tiles[0].data.items.len);
    try testing.expect(counting.allocated_bytes <= start - budget);
}
