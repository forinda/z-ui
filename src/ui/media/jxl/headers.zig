// SPDX-License-Identifier: MIT

//! JPEG XL's codestream headers (ISO/IEC 18181-1 §A): the signature
//! (FF 0A), `SizeHeader`, `ImageMetadata` (orientation, animation, bit
//! depth, extra channels, `ColourEncoding`, `ToneMapping`, extensions,
//! the opsin inverse matrix), over untrusted bits.
//!
//! Written from J40 (Kang Seonghoon's public-domain decoder,
//! https://github.com/lifthrasiir/j40), read as a reference to the spec.
// ponytail: a preview (`have_preview`) and custom upsampling weights
// (`cw_mask`) are `Unsupported`: libjxl writes neither by default.

const std = @import("std");
const bits = @import("bits.zig");

pub const Error = bits.Error || error{Unsupported};
const Reader = bits.Reader;

/// Extra channels a file may have here; the format allows 4,100.
pub const max_extra_channels = 64;
/// A side's largest value: Level 10's 2^30.
pub const max_side: u32 = 1 << 30;

pub const ExtraType = enum(u5) {
    alpha = 0,
    depth = 1,
    spot_colour = 2,
    selection_mask = 3,
    black = 4,
    cfa = 5,
    thermal = 6,
    non_optional = 15,
    optional = 16,
    _,
};

pub const BitDepth = struct {
    /// Bits a sample.
    bits: u6 = 8,
    /// Exponent bits of a float sample; 0 for integers.
    exp_bits: u4 = 0,

    pub fn float(d: BitDepth) bool {
        return d.exp_bits != 0;
    }
};

pub const ExtraChannel = struct {
    type: ExtraType = .alpha,
    depth: BitDepth = .{},
    /// Its samples are subsampled by 2^dim_shift each way.
    dim_shift: u2 = 0,
    alpha_associated: bool = false,
};

pub const ColourSpace = enum(u2) { rgb = 0, grey = 1, xyb = 2, unknown = 3 };

pub const Transfer = enum(u5) {
    bt709 = 1,
    unknown = 2,
    linear = 8,
    srgb = 13,
    pq = 16,
    dci = 17,
    hlg = 18,
    _,
};

pub const Colour = struct {
    /// An ICC profile follows the metadata.
    want_icc: bool = false,
    space: ColourSpace = .rgb,
    /// White point and primaries as CIE xy: white, red, green, blue.
    xy: [4][2]f32 = srgb_xy,
    /// A gamma (times 10^7) when set, else `transfer`.
    gamma: u32 = 0,
    transfer: Transfer = .srgb,
    intent: u2 = 1,

    pub const srgb_xy = [4][2]f32{
        .{ 0.3127, 0.3290 },           .{ 0.639998686, 0.330010138 },
        .{ 0.300003784, 0.600003357 }, .{ 0.150002046, 0.059997204 },
    };

    /// Whether it's sRGB as zui shows it: sRGB primaries, D65 and the
    /// sRGB curve (or grey with it).
    pub fn isSrgb(c: Colour) bool {
        if (c.want_icc or c.space == .xyb or c.space == .unknown) return false;
        if (c.gamma != 0 or c.transfer != .srgb) return false;
        for (c.xy, srgb_xy) |a, b| if (@abs(a[0] - b[0]) > 1e-4 or @abs(a[1] - b[1]) > 1e-4) return false;
        return true;
    }
};

pub const Animation = struct {
    /// Ticks a second: `tps_num / tps_den`.
    tps_num: u32,
    tps_den: u32,
    /// 0 forever.
    loops: u32,
    have_timecodes: bool,
};

pub const Metadata = struct {
    width: u32,
    height: u32,
    /// Exif's 1..8.
    orientation: u4 = 1,
    animation: ?Animation = null,
    depth: BitDepth = .{},
    modular_16bit: bool = true,
    extra: []ExtraChannel = &.{},
    xyb: bool = true,
    colour: Colour = .{},
    intensity_target: f32 = 255,
    opsin_inv: [3][3]f32 = default_opsin_inv,
    opsin_bias: [3]f32 = .{ -0.0037930732552754493, -0.0037930732552754493, -0.0037930732552754493 },
    quant_bias: [3]f32 = .{ 1.0 - 0.05465007330715401, 1.0 - 0.07005449891748593, 1.0 - 0.049935103337343655 },
    quant_bias_num: f32 = 0.145,

    pub const default_opsin_inv = [3][3]f32{
        .{ 11.031566901960783, -9.866943921568629, -0.16462299647058826 },
        .{ -3.254147380392157, 4.418770392156863, -0.16462299647058826 },
        .{ -3.6588512862745097, 2.7129230470588235, 1.9459282392156863 },
    };

    /// The first alpha channel's index among the extra channels.
    pub fn alpha(m: Metadata) ?usize {
        for (m.extra, 0..) |e, i| if (e.type == .alpha) return i;
        return null;
    }

    /// Width and height as shown: orientations 5 to 8 swap them.
    pub fn shownSize(m: Metadata) [2]u32 {
        return if (m.orientation > 4) .{ m.height, m.width } else .{ m.width, m.height };
    }

    pub fn deinit(m: *Metadata, gpa: std.mem.Allocator) void {
        gpa.free(m.extra);
        m.* = undefined;
    }
};

pub fn signature(r: *Reader) Error!void {
    if (try r.u(16) != 0x0aff) return error.Malformed;
}

/// `SizeHeader`: a side `(u(5) + 1) * 8` when `div8`, else a `U32`.
pub fn size(r: *Reader) Error![2]u32 {
    const div8 = try r.flag();
    const h: u32 = if (div8) (try r.u(5) + 1) * 8 else try r.u32of(1, 9, 1, 13, 1, 18, 1, 30);
    const ratio = try r.u(3);
    const h64: u64 = h;
    const w: u64 = switch (ratio) {
        0 => if (div8) (try r.u(5) + 1) * 8 else try r.u32of(1, 9, 1, 13, 1, 18, 1, 30),
        1 => h64,
        2 => h64 * 6 / 5,
        3 => h64 * 4 / 3,
        4 => h64 * 3 / 2,
        5 => h64 * 16 / 9,
        6 => h64 * 5 / 4,
        else => h64 * 2,
    };
    if (w > max_side or h > max_side) return error.Unsupported;
    return .{ @intCast(w), h };
}

fn bitDepth(r: *Reader) Error!BitDepth {
    if (try r.flag()) {
        const b = try r.u32of(32, 0, 16, 0, 24, 0, 1, 6);
        const e = try r.u(4) + 1;
        if (e < 2 or e > 8) return error.Malformed;
        if (b < e + 3 or b - e - 1 > 23) return error.Malformed;
        return .{ .bits = @intCast(b), .exp_bits = @intCast(e) };
    }
    const b = try r.u32of(8, 0, 10, 0, 12, 0, 1, 6);
    if (b < 1 or b > 31) return error.Malformed;
    return .{ .bits = @intCast(b) };
}

/// A name: its bytes skipped, as zui doesn't keep them; checked UTF-8.
fn name(r: *Reader) Error!void {
    const len = try r.u32of(0, 0, 0, 4, 16, 5, 48, 10);
    var buf: [1071]u8 = undefined;
    for (buf[0..len]) |*b| b.* = @intCast(try r.u(8));
    if (!std.unicode.utf8ValidateSlice(buf[0..len])) return error.Malformed;
}

fn unpackSigned(v: u32) i32 {
    const half: i64 = v >> 1;
    return @intCast(if (v & 1 != 0) -half - 1 else half);
}

fn customXy(r: *Reader) Error![2]f32 {
    var xy: [2]f32 = undefined;
    for (&xy) |*c| {
        const v = try r.u32of(0, 19, 0x80000, 19, 0x100000, 20, 0x200000, 21);
        c.* = @as(f32, @floatFromInt(unpackSigned(v))) / 100000.0;
    }
    return xy;
}

/// `Extensions`: their bits skipped.
pub fn extensions(r: *Reader) Error!void {
    const set = try r.u64v();
    var total: u64 = 0;
    for (0..64) |i| {
        if (set >> @intCast(i) & 1 == 0) continue;
        const n = try r.u64v();
        total = std.math.add(u64, total, n) catch return error.Truncated;
    }
    if (total > r.left()) return error.Truncated;
    try r.skip(@intCast(total));
}

fn colour(r: *Reader) Error!Colour {
    var c: Colour = .{};
    if (try r.flag()) return c; // all_default
    c.want_icc = try r.flag();
    c.space = switch (try r.enumv()) {
        0 => .rgb,
        1 => .grey,
        2 => .xyb,
        3 => .unknown,
        else => return error.Malformed,
    };
    if (c.want_icc) return c;
    if (c.space != .xyb) {
        switch (try r.enumv()) {
            1 => {},
            2 => c.xy[0] = try customXy(r),
            10 => c.xy[0] = .{ 1.0 / 3.0, 1.0 / 3.0 },
            11 => c.xy[0] = .{ 0.314, 0.351 },
            else => return error.Malformed,
        }
        if (c.space != .grey) switch (try r.enumv()) {
            1 => {},
            2 => for (1..4) |i| {
                c.xy[i] = try customXy(r);
            },
            9 => c.xy[1..4].* = .{ .{ 0.708, 0.292 }, .{ 0.170, 0.797 }, .{ 0.131, 0.046 } },
            11 => c.xy[1..4].* = .{ .{ 0.680, 0.320 }, .{ 0.265, 0.690 }, .{ 0.150, 0.060 } },
            else => return error.Malformed,
        };
    }
    if (try r.flag()) {
        c.gamma = try r.u(24);
        if (c.gamma == 0 or c.gamma > 10_000_000) return error.Malformed;
        if (c.space == .xyb and c.gamma != 3333333) return error.Malformed;
    } else {
        const t = try r.enumv();
        switch (t) {
            1, 2, 8, 13, 16, 17, 18 => c.transfer = @fromBackingInt(@intCast(t)),
            else => return error.Malformed,
        }
    }
    const intent = try r.enumv();
    if (intent > 3) return error.Malformed;
    c.intent = @intCast(intent);
    return c;
}

/// `ImageMetadata` after the size header. Its extra channels are
/// allocated by `gpa` (`Metadata.deinit`).
pub fn metadata(gpa: std.mem.Allocator, r: *Reader) (Error || std.mem.Allocator.Error)!Metadata {
    const wh = try size(r);
    var m: Metadata = .{ .width = wh[0], .height = wh[1] };
    if (try r.flag()) { // all_default
        try defaultTransform(r, &m);
        return m;
    }
    const extra_fields = try r.flag();
    if (extra_fields) {
        m.orientation = @intCast(try r.u(3) + 1);
        if (try r.flag()) _ = try size(r); // intrinsic size: unused
        if (try r.flag()) return error.Unsupported; // preview
        if (try r.flag()) {
            m.animation = .{
                .tps_num = try r.u32of(100, 0, 1000, 0, 1, 10, 1, 30),
                .tps_den = try r.u32of(1, 0, 1001, 0, 1, 8, 1, 10),
                .loops = try r.u32of(0, 0, 0, 3, 0, 16, 0, 32),
                .have_timecodes = try r.flag(),
            };
        }
    }
    m.depth = try bitDepth(r);
    m.modular_16bit = try r.flag();
    const n = try r.u32of(0, 0, 1, 0, 2, 4, 1, 12);
    if (n > max_extra_channels) return error.Unsupported;
    const extra = try gpa.alloc(ExtraChannel, n);
    errdefer gpa.free(extra);
    for (extra) |*e| {
        e.* = .{};
        if (try r.flag()) continue; // d_alpha: 8-bit straight alpha
        const t = try r.enumv();
        e.type = @fromBackingInt(@intCast(t));
        e.depth = try bitDepth(r);
        const shift = try r.u32of(0, 0, 3, 0, 4, 0, 1, 3);
        if (shift > 3) return error.Malformed;
        e.dim_shift = @intCast(shift);
        try name(r);
        switch (e.type) {
            .alpha => e.alpha_associated = try r.flag(),
            .spot_colour => for (0..4) |_| {
                _ = try r.f16v();
            },
            .cfa => _ = try r.u32of(1, 0, 0, 2, 3, 4, 19, 8),
            .depth, .selection_mask, .black, .thermal, .non_optional, .optional => {},
            _ => return error.Malformed,
        }
    }
    m.extra = extra;
    m.xyb = try r.flag();
    m.colour = try colour(r);
    if (extra_fields and !try r.flag()) { // ToneMapping
        m.intensity_target = try r.f16v();
        if (!(m.intensity_target > 0)) return error.Malformed;
        const min_nits = try r.f16v();
        if (!(min_nits >= 0 and min_nits <= m.intensity_target)) return error.Malformed;
        const relative = try r.flag();
        const below = try r.f16v();
        if (below < 0 or (relative and below > 1)) return error.Malformed;
    }
    try extensions(r);
    try defaultTransform(r, &m);
    return m;
}

fn defaultTransform(r: *Reader, m: *Metadata) Error!void {
    if (try r.flag()) return; // default_m
    // OpsinInverseMatrix is a bundle of its own, with its own
    // all_default (J40 leaves it out; libjxl reads it).
    if (m.xyb and !try r.flag()) {
        for (&m.opsin_inv) |*row| for (row) |*v| {
            v.* = try r.f16v();
        };
        for (&m.opsin_bias) |*v| v.* = try r.f16v();
        for (&m.quant_bias) |*v| v.* = try r.f16v();
        m.quant_bias_num = try r.f16v();
    }
    if (try r.u(3) != 0) return error.Unsupported; // custom upsampling weights
}

const testing = std.testing;

/// Writes bits least significant first, for tests.
pub const TestWriter = struct {
    buf: [256]u8 = @splat(0),
    pos: usize = 0,

    pub fn put(w: *TestWriter, v: u64, n: u7) void {
        for (0..n) |i| {
            if (v >> @intCast(i) & 1 != 0) w.buf[(w.pos + i) >> 3] |= @as(u8, 1) << @intCast((w.pos + i) & 7);
        }
        w.pos += n;
    }

    pub fn bytes(w: *const TestWriter) []const u8 {
        return w.buf[0 .. (w.pos + 7) / 8];
    }
};

test "jxl headers: a small all-default image" {
    var w: TestWriter = .{};
    w.put(0x0aff, 16);
    // SizeHeader: div8, height (7+1)*8 = 64, ratio 1 (square).
    w.put(1, 1);
    w.put(7, 5);
    w.put(1, 3);
    w.put(1, 1); // all_default metadata
    w.put(1, 1); // default_m
    var r: Reader = .init(w.bytes());
    try signature(&r);
    var m = try metadata(testing.allocator, &r);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 64), m.width);
    try testing.expectEqual(@as(u32, 64), m.height);
    try testing.expect(m.xyb);
    try testing.expect(m.colour.isSrgb());
    try testing.expectEqual(null, m.alpha());
}

test "jxl headers: size ratios and U32 sides" {
    var w: TestWriter = .{};
    w.put(0, 1);
    w.put(1, 2); // U32 selector 1: 1 + u(13)
    w.put(99, 13);
    w.put(5, 3); // 16:9
    var r: Reader = .init(w.bytes());
    const s = try size(&r);
    try testing.expectEqual([2]u32{ 177, 100 }, s);
}

test "jxl headers: extra channels, a preview refused, prefixes and out of memory" {
    var w: TestWriter = .{};
    w.put(1, 1);
    w.put(0, 5);
    w.put(1, 3); // 8 x 8
    w.put(0, 1); // not all default
    w.put(0, 1); // no extra fields
    w.put(0, 1); // integer depth
    w.put(0, 2); // 8 bits
    w.put(1, 1); // 16-bit buffers
    w.put(1, 2); // one extra channel
    w.put(1, 1); // d_alpha
    w.put(0, 1); // not xyb
    w.put(1, 1); // colour all default
    w.put(0, 2); // no extensions
    w.put(1, 1); // default_m
    const all = w.bytes();
    var r: Reader = .init(all);
    var m = try metadata(testing.allocator, &r);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(?usize, 0), m.alpha());
    try testing.expect(!m.xyb);
    for (0..all.len - 1) |n| {
        var p: Reader = .init(all[0..n]);
        if (metadata(testing.allocator, &p)) |got| {
            var g = got;
            g.deinit(testing.allocator);
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var q: Reader = .init(all);
    try testing.expectError(error.OutOfMemory, metadata(fa.allocator(), &q));

    var pv: TestWriter = .{};
    pv.put(1, 1);
    pv.put(0, 5);
    pv.put(1, 3);
    pv.put(0, 1);
    pv.put(1, 1); // extra fields
    pv.put(0, 3); // orientation 1
    pv.put(0, 1); // no intrinsic size
    pv.put(1, 1); // a preview
    var pr: Reader = .init(pv.bytes());
    try testing.expectError(error.Unsupported, metadata(testing.allocator, &pr));
}

test "jxl headers: review of #974: an extra channel's dim_shift past 3 refused" {
    var w: TestWriter = .{};
    w.put(1, 1);
    w.put(0, 5);
    w.put(1, 3); // 8 x 8
    w.put(0, 1); // not all default
    w.put(0, 1); // no extra fields
    w.put(0, 1); // integer depth
    w.put(0, 2); // 8 bits
    w.put(1, 1); // 16-bit buffers
    w.put(1, 2); // one extra channel
    w.put(0, 1); // not d_alpha
    w.put(0, 2); // type: alpha
    w.put(0, 1); // integer depth
    w.put(0, 2); // 8 bits
    w.put(2, 2); // dim_shift 4
    var r: Reader = .init(w.bytes());
    try testing.expectError(error.Malformed, metadata(testing.allocator, &r));
}

test "jxl headers: review of #974: a custom transform's opsin matrix left at its defaults by its own flag" {
    var w: TestWriter = .{};
    w.put(1, 1);
    w.put(7, 5);
    w.put(1, 3);
    w.put(1, 1); // all_default metadata (XYB)
    w.put(0, 1); // not default_m
    w.put(1, 1); // OpsinInverseMatrix all_default
    w.put(0, 3); // no custom upsampling weights
    w.put(0x5a5a, 16); // what follows: not read as the matrix
    var r: Reader = .init(w.bytes());
    var m = try metadata(testing.allocator, &r);
    defer m.deinit(testing.allocator);
    const d: Metadata = .{ .width = 0, .height = 0 };
    try testing.expectEqual(d.opsin_inv, m.opsin_inv);
    try testing.expectEqual(@as(u64, 0x5a5a), try r.u(16));
}

test "jxl headers: review of #974: tone mapping with a minimum of 0 nits" {
    var w: TestWriter = .{};
    w.put(1, 1);
    w.put(0, 5);
    w.put(1, 3); // 8 x 8
    w.put(0, 1); // not all default
    w.put(1, 1); // extra fields
    w.put(0, 3); // orientation 1
    w.put(0, 1); // no intrinsic size
    w.put(0, 1); // no preview
    w.put(0, 1); // no animation
    w.put(0, 1); // integer depth
    w.put(0, 2); // 8 bits
    w.put(1, 1); // 16-bit buffers
    w.put(0, 2); // no extra channels
    w.put(0, 1); // not xyb
    w.put(1, 1); // colour all default
    w.put(0, 1); // tone mapping not all default
    w.put(0x5500, 16); // intensity target 80
    w.put(0, 16); // min_nits 0
    w.put(0, 1); // not relative
    w.put(0, 16); // linear below 0
    w.put(0, 2); // no extensions
    w.put(1, 1); // default_m
    var r: Reader = .init(w.bytes());
    var m = try metadata(testing.allocator, &r);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(f32, 80), m.intensity_target);
}
