// SPDX-License-Identifier: MIT

//! ICC color profiles: the colors a PNG, JPEG or PDF image means, made
//! sRGB.
//!
//! Spec: ICC.1:2022 (profile version 4.4), https://www.color.org/specification/ICC.1-2022-05.pdf;
//! version 2 profiles (ICC.1:2001-04) read the same way.
//!
//! A profile is a 128-byte header, a tag table and tags. A matrix/TRC
//! profile takes RGB to the profile connection space (CIE XYZ, D50) in
//! two steps: a tone curve per channel (rTRC, gTRC, bTRC: `curv` or
//! `para`) makes the values linear, then the colorants (rXYZ, gXYZ,
//! bXYZ, already adapted to D50) are a 3×3 matrix to XYZ. A gray profile
//! has one curve (kTRC) to luminance. From XYZ D50, Bradford's matrix
//! takes the color to linear sRGB (D65), which is encoded as sRGB: the
//! relative colorimetric intent, white to white.
//!
//! Untrusted input: every offset, count and size is checked against the
//! profile; a malformed one is an error, never a crash.
// ponytail: matrix/TRC and gray profiles only. LUT profiles (A2B0:
// mAB, mft1, mft2, and so every CMYK profile), Lab connection spaces,
// the perceptual intent and the profile's black point are not read;
// callers fall back to treating the colors as sRGB.

const std = @import("std");
const srgb = @import("../render/color.zig");

/// Why a profile can't be used.
pub const Error = error{
    /// Not a profile, or a broken one: a bad header, tag table or tag.
    Malformed,
    /// A profile this reader doesn't apply: a LUT profile, a color space
    /// other than RGB and gray, a Lab connection space, a device link.
    Unsupported,
};

/// The largest profile callers read (embedded matrix/TRC profiles are a
/// few kilobytes; LUT profiles, which aren't applied, can be large).
pub const max_profile = 1 << 20;

/// A tone curve: a device value (0..1) to linear light (0..1).
pub const Curve = union(enum) {
    /// y = x^gamma (`curv` with one entry, or none: gamma 1).
    gamma: f32,
    /// Points evenly spaced over 0..1, linearly interpolated: the raw
    /// big-endian u16s, borrowed from the profile.
    table: []const u8,
    /// A `para` function type 0 to 4 and its parameters g, a, b, c, d,
    /// e, f (unused ones 0).
    parametric: struct { kind: u16, p: [7]f32 },

    /// The curve at `x` (0..1), clamped to 0..1.
    pub fn eval(c: Curve, x: f32) f32 {
        const y: f32 = switch (c) {
            .gamma => |g| pow(x, g),
            .table => |t| table: {
                const n = t.len / 2;
                const pos = x * @as(f32, @floatFromInt(n - 1));
                const i: usize = @intFromFloat(@floor(pos));
                const at = struct {
                    fn f(tt: []const u8, k: usize) f32 {
                        return @as(f32, @floatFromInt(std.mem.readInt(u16, tt[2 * k ..][0..2], .big))) / 65535;
                    }
                }.f;
                if (i + 1 >= n) break :table at(t, n - 1);
                const frac = pos - @as(f32, @floatFromInt(i));
                break :table at(t, i) + (at(t, i + 1) - at(t, i)) * frac;
            },
            .parametric => |pa| para: {
                const g, const a, const b, const cc, const d, const e, const f = pa.p;
                break :para switch (pa.kind) {
                    0 => pow(x, g),
                    // Types 1 and 2 switch where a·x + b turns negative
                    // (-b/a in the spec, which a = 0 would divide by).
                    1 => if (a * x + b >= 0) pow(a * x + b, g) else 0,
                    2 => if (a * x + b >= 0) pow(a * x + b, g) + cc else cc,
                    3 => if (x >= d) pow(a * x + b, g) else cc * x,
                    else => if (x >= d) pow(a * x + b, g) + e else cc * x + f,
                };
            },
        };
        // Out of range clips (ICC.1 10.18), an infinity too; NaN is 0.
        return if (std.math.isNan(y)) 0 else std.math.clamp(y, 0, 1);
    }

    fn pow(x: f32, g: f32) f32 {
        if (x <= 0) return 0;
        return std.math.pow(f32, x, g);
    }
};

/// A matrix/TRC or gray profile, its tables borrowed from the bytes.
pub const Profile = struct {
    /// Gray (one channel, `curves[0]`) or RGB.
    gray: bool,
    curves: [3]Curve,
    /// Columns: the red, green and blue colorants' XYZ (D50).
    matrix: [3][3]f32,

    /// The channels a color in it has.
    pub fn channels(p: Profile) usize {
        return if (p.gray) 1 else 3;
    }
};

/// Reads profile `bytes`. Tables in the result point into them.
pub fn parse(bytes: []const u8) Error!Profile {
    if (bytes.len < 132) return error.Malformed;
    const size = std.mem.readInt(u32, bytes[0..4], .big);
    if (size < 132 or size > bytes.len) return error.Malformed;
    const prof = bytes[0..size];
    if (!std.mem.eql(u8, prof[36..40], "acsp")) return error.Malformed;
    const major = prof[8];
    if (major < 2 or major > 4) return error.Unsupported;
    const class = prof[12..16];
    if (std.mem.eql(u8, class, "link") or std.mem.eql(u8, class, "abst") or std.mem.eql(u8, class, "nmcl")) return error.Unsupported;
    if (!std.mem.eql(u8, prof[20..24], "XYZ ")) return error.Unsupported;
    const space = prof[16..20];
    const gray = std.mem.eql(u8, space, "GRAY");
    if (!gray and !std.mem.eql(u8, space, "RGB ")) return error.Unsupported;

    const count = std.mem.readInt(u32, prof[128..132], .big);
    if (count > (size - 132) / 12) return error.Malformed;
    const tags: Tags = .{ .prof = prof, .count = count };
    // Every entry in the table must lie inside the profile.
    for (0..count) |k| _ = try tags.entry(k);
    // An AToB transform takes precedence over matrix/TRC and gray TRC
    // (ICC.1 8.10.2, 8.3): a LUT we don't read.
    for ([_]*const [4]u8{ "A2B0", "A2B1", "A2B2", "D2B0", "D2B1", "D2B2" }) |sig|
        if (try tags.find(sig) != null) return error.Unsupported;

    var p: Profile = .{ .gray = gray, .curves = undefined, .matrix = undefined };
    if (gray) {
        p.curves[0] = try curve(try tags.find("kTRC") orelse return error.Unsupported);
        p.curves[1] = p.curves[0];
        p.curves[2] = p.curves[0];
        // Luminance alone: the D50 white's XYZ, scaled.
        p.matrix = .{ .{ d50[0], 0, 0 }, .{ d50[1], 0, 0 }, .{ d50[2], 0, 0 } };
        return p;
    }
    for ([_]*const [4]u8{ "rTRC", "gTRC", "bTRC" }, 0..) |sig, k|
        p.curves[k] = try curve(try tags.find(sig) orelse return error.Unsupported);
    for ([_]*const [4]u8{ "rXYZ", "gXYZ", "bXYZ" }, 0..) |sig, k| {
        const t = try tags.find(sig) orelse return error.Unsupported;
        if (t.len < 20 or !std.mem.eql(u8, t[0..4], "XYZ ")) return error.Malformed;
        for (0..3) |r| p.matrix[r][k] = fixed(t[8 + 4 * r ..][0..4]);
    }
    return p;
}

/// The D50 white the connection space is in (ICC.1 7.2.16).
const d50 = [3]f32{ 0.9642, 1.0, 0.8249 };

/// Linear sRGB from XYZ under D50, through Bradford's adaptation to D65
/// (Lindbloom's matrix), each row scaled so the D50 white is exactly
/// sRGB's (its 7 digits leave blue 0.04% short).
const srgb_from_d50 = blk: {
    var m = [3][3]f32{
        .{ 3.1338561, -1.6168667, -0.4906146 },
        .{ -0.9787684, 1.9161415, 0.0334540 },
        .{ 0.0719453, -0.2289914, 1.4052427 },
    };
    for (&m) |*row| {
        const w = row[0] * d50[0] + row[1] * d50[1] + row[2] * d50[2];
        for (row) |*v| v.* /= w;
    }
    break :blk m;
};

fn fixed(b: *const [4]u8) f32 {
    return @as(f32, @floatFromInt(std.mem.readInt(i32, b, .big))) / 65536;
}

const Tags = struct {
    prof: []const u8,
    count: u32,

    /// Entry `k`: its signature and data.
    fn entry(t: Tags, k: usize) Error!struct { []const u8, []const u8 } {
        const e = t.prof[132 + 12 * k ..][0..12];
        const off = std.mem.readInt(u32, e[4..8], .big);
        const len = std.mem.readInt(u32, e[8..12], .big);
        if (@as(u64, off) + len > t.prof.len) return error.Malformed;
        return .{ e[0..4], t.prof[off..][0..len] };
    }

    /// The first tag with signature `sig`, or null.
    fn find(t: Tags, sig: *const [4]u8) Error!?[]const u8 {
        for (0..t.count) |k| {
            const s, const data = try t.entry(k);
            if (std.mem.eql(u8, s, sig)) return data;
        }
        return null;
    }
};

/// A `curv` or `para` tag.
fn curve(t: []const u8) Error!Curve {
    if (t.len < 12) return error.Malformed;
    if (std.mem.eql(u8, t[0..4], "curv")) {
        const n = std.mem.readInt(u32, t[8..12], .big);
        if (n > (t.len - 12) / 2) return error.Malformed;
        if (n == 0) return .{ .gamma = 1 };
        if (n == 1) return .{ .gamma = @as(f32, @floatFromInt(std.mem.readInt(u16, t[12..14], .big))) / 256 };
        return .{ .table = t[12..][0 .. 2 * n] };
    }
    if (std.mem.eql(u8, t[0..4], "para")) {
        const kind = std.mem.readInt(u16, t[8..10], .big);
        const counts = [_]usize{ 1, 3, 4, 5, 7 };
        if (kind >= counts.len) return error.Malformed;
        const n = counts[kind];
        if (t.len < 12 + 4 * n) return error.Malformed;
        var p: [7]f32 = @splat(0);
        for (0..n) |k| p[k] = fixed(t[12 + 4 * k ..][0..4]);
        return .{ .parametric = .{ .kind = kind, .p = p } };
    }
    return error.Malformed;
}

/// A profile made ready to convert colors: each curve sampled at 4096
/// levels into linear light, and one matrix from the profile's linear
/// values to linear sRGB.
pub const Transform = struct {
    gray: bool,
    /// Each channel's curve at 12-bit levels, as `srgb.Linear`.
    lin: [3][4096]srgb.Linear,
    matrix: [3][3]f32,
    /// Converting changes no color, of any channel's 12-bit levels, mixed
    /// or not, by more than one 8-bit level (an sRGB profile): callers may
    /// skip it, 16-bit samples too.
    identity: bool,

    /// The transform of `p`.
    pub fn init(p: Profile) Transform {
        var t: Transform = .{ .gray = p.gray, .lin = undefined, .matrix = undefined, .identity = false };
        for (0..p.channels()) |ch| for (&t.lin[ch], 0..) |*v, k| {
            const y = p.curves[ch].eval(@as(f32, @floatFromInt(k)) / 4095);
            v.* = @intFromFloat(@round(y * srgb.linear_max));
        };
        for (0..3) |r| for (0..3) |c| {
            var s: f32 = 0;
            for (0..3) |k| s += srgb_from_d50[r][k] * p.matrix[k][c];
            t.matrix[r][c] = s;
        };
        t.identity = t.isIdentity();
        return t;
    }

    /// Device levels at 12 bits (0..4095) to sRGB; a gray profile reads
    /// the first.
    pub fn map12(t: *const Transform, v: [3]u12) [3]u8 {
        var l: [3]f32 = undefined;
        for (0..3) |ch| {
            const k = if (t.gray) 0 else ch;
            l[ch] = @floatFromInt(t.lin[k][v[k]]);
        }
        var out: [3]u8 = undefined;
        for (0..3) |r| {
            const m = t.matrix[r];
            const y = if (t.gray) m[0] * l[0] else m[0] * l[0] + m[1] * l[1] + m[2] * l[2];
            const c = std.math.clamp(y, 0, srgb.linear_max);
            out[r] = srgb.encode(@intFromFloat(@round(c)));
        }
        return out;
    }

    /// 8-bit device levels to sRGB.
    pub fn map8(t: *const Transform, v: [3]u8) [3]u8 {
        return t.map12(.{ widen(v[0]), widen(v[1]), widen(v[2]) });
    }

    /// Device values 0..1 (one for gray) to sRGB.
    pub fn mapFloat(t: *const Transform, c: []const f32) [3]u8 {
        var v: [3]u12 = @splat(0);
        for (0..@min(c.len, 3)) |k| {
            const x = if (std.math.isFinite(c[k])) std.math.clamp(c[k], 0, 1) else 0;
            v[k] = @intFromFloat(@round(x * 4095));
        }
        return t.map12(v);
    }

    /// Opaque or straight 0xAARRGGBB pixels converted in place (alpha
    /// kept).
    pub fn mapPixels(t: *const Transform, pixels: []u32) void {
        for (pixels) |*p| {
            const v = p.*;
            const o = t.map8(.{ @truncate(v >> 16), @truncate(v >> 8), @truncate(v) });
            p.* = (v & 0xff000000) | @as(u32, o[0]) << 16 | @as(u32, o[1]) << 8 | o[2];
        }
    }

    fn isIdentity(t: *const Transform) bool {
        if (t.gray) return false;
        // Each output channel r is m[r]·l: linear in the other channels'
        // linear values, so its worst error at a level of its own is with
        // each of them at its curve's least or greatest value.
        var lo: [3]f32 = undefined;
        var hi: [3]f32 = undefined;
        for (0..3) |c| {
            lo[c] = std.math.floatMax(f32);
            hi[c] = 0;
            for (t.lin[c]) |v| {
                lo[c] = @min(lo[c], @as(f32, @floatFromInt(v)));
                hi[c] = @max(hi[c], @as(f32, @floatFromInt(v)));
            }
        }
        for (0..3) |r| {
            const a = (r + 1) % 3;
            const b = (r + 2) % 3;
            const m = t.matrix[r];
            for (t.lin[r], 0..) |v, k| {
                const want: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(k)) * 255 / 4095));
                const own = m[r] * @as(f32, @floatFromInt(v));
                for ([_]f32{ lo[a], hi[a] }) |la| for ([_]f32{ lo[b], hi[b] }) |lb| {
                    const y = std.math.clamp(own + m[a] * la + m[b] * lb, 0, srgb.linear_max);
                    const got: i32 = srgb.encode(@intFromFloat(@round(y)));
                    if (@abs(got - want) > 1) return false;
                };
            }
        }
        return true;
    }
};

/// An 8-bit level as a 12-bit one (255 to 4095).
pub fn widen(v: u8) u12 {
    return @as(u12, v) << 4 | v >> 4;
}

const testing = std.testing;
const test_icc = @import("test_icc.zig");

test "a parametric curve past 1 clips to 1, not 0 (an infinity is past 1)" {
    // Type 1, g 32, a 16, b 0: 16^32 overflows to infinity at x = 1.
    const c: Curve = .{ .parametric = .{ .kind = 1, .p = .{ 32, 16, 0, 0, 0, 0, 0 } } };
    try testing.expectEqual(1, c.eval(1));
    try testing.expectEqual(1, c.eval(0.5));
    try testing.expectEqual(0, c.eval(0));
}

test "a profile with an AToB transform beside its matrix is unsupported: the LUT comes first" {
    var buf: [1024]u8 = undefined;
    var with: [2048]u8 = undefined;
    const base = test_icc.srgb(&buf);
    for ([_]*const [4]u8{ "A2B0", "A2B1" }) |sig| {
        const prof = test_icc.withTag(&with, base, sig, "mft2\x00\x00\x00\x00");
        try testing.expectError(error.Unsupported, parse(prof));
    }
}

test "near-identity colorants that shift a mixed color aren't taken as the identity" {
    var buf: [1024]u8 = undefined;
    const prof = test_icc.srgb(&buf);
    // 250/65536 of green's X moved to red's: the white point stays.
    test_icc.addFixed(prof, "gXYZ", 0, -250);
    test_icc.addFixed(prof, "rXYZ", 0, 250);
    const t = Transform.init(try parse(prof));
    try testing.expect(!t.identity);
    const got = t.map8(.{ 248, 16, 0 });
    try testing.expect(got[1] < 15 or got[1] > 17);
}

test "a curve that differs from sRGB only at 12-bit levels 8-bit ones never reach isn't the identity (16-bit samples reach it)" {
    var buf: [32768]u8 = undefined;
    var table: [12 + 2 * 4096]u8 = @splat(0);
    @memcpy(table[0..4], "curv");
    std.mem.writeInt(u32, table[8..12], 4096, .big);
    const srgb_curve: Curve = .{ .parametric = .{ .kind = 3, .p = .{ 2.4, 1.0 / 1.055, 0.055 / 1.055, 1.0 / 12.92, 0.04045, 0, 0 } } };
    for (0..4096) |k| {
        const y = srgb_curve.eval(@as(f32, @floatFromInt(k)) / 4095);
        std.mem.writeInt(u16, table[12 + 2 * k ..][0..2], @intFromFloat(@round(y * 65535)), .big);
    }
    const exact = Transform.init(try parse(test_icc.srgbWithCurve(&buf, &table)));
    try testing.expect(exact.identity);
    // Level 2048: between widen(127) = 2039 and widen(128) = 2056.
    std.mem.writeInt(u16, table[12 + 2 * 2048 ..][0..2], 0, .big);
    const off = Transform.init(try parse(test_icc.srgbWithCurve(&buf, &table)));
    try testing.expect(!off.identity);
}

test "an sRGB profile is the identity" {
    var buf: [1024]u8 = undefined;
    const t = Transform.init(try parse(test_icc.srgb(&buf)));
    try testing.expect(t.identity);
    try testing.expectEqual([3]u8{ 200, 100, 30 }, t.map8(.{ 200, 100, 30 }));
}

test "colors through a wide-gamut profile, as lcms makes them" {
    var buf: [1024]u8 = undefined;
    const t = Transform.init(try parse(test_icc.adobeRgb(&buf)));
    try testing.expect(!t.identity);
    // transicc -i <profile> -o *sRGB -t 1 (relative colorimetric), with
    // values clipped as 8 bits: see test_icc.zig.
    for (test_icc.adobe_rgb_expected) |e| {
        const got = t.map8(e[0]);
        for (e[1], got) |want, g| try testing.expect(@abs(@as(i16, want) - g) <= 1);
    }
}

test "gray profiles: one curve to luminance, white to white" {
    var buf: [1024]u8 = undefined;
    const t = Transform.init(try parse(test_icc.gray(&buf, 1.0)));
    try testing.expectEqual([3]u8{ 255, 255, 255 }, t.map8(.{ 255, 0, 0 }));
    try testing.expectEqual([3]u8{ 0, 0, 0 }, t.map8(.{ 0, 0, 0 }));
    // Linear 0.5 is sRGB 188.
    try testing.expectEqual([3]u8{ 188, 188, 188 }, t.mapFloat(&.{0.5}));
}

test "curves: gamma, tables and every parametric type" {
    try testing.expectApproxEqAbs(0.25, (Curve{ .gamma = 2 }).eval(0.5), 1e-6);
    const tbl = [_]u8{ 0, 0, 0x80, 0, 0xff, 0xff };
    try testing.expectApproxEqAbs(0.25, (Curve{ .table = &tbl }).eval(0.25), 1e-3);
    try testing.expectApproxEqAbs(1, (Curve{ .table = &tbl }).eval(1), 1e-6);
    const srgb_p: [7]f32 = .{ 2.4, 1.0 / 1.055, 0.055 / 1.055, 1.0 / 12.92, 0.04045, 0, 0 };
    try testing.expectApproxEqAbs(0.2140, (Curve{ .parametric = .{ .kind = 3, .p = srgb_p } }).eval(0.5), 1e-3);
    try testing.expectApproxEqAbs(0.01 / 12.92, (Curve{ .parametric = .{ .kind = 3, .p = srgb_p } }).eval(0.01), 1e-6);
    try testing.expectApproxEqAbs(0, (Curve{ .parametric = .{ .kind = 1, .p = .{ 1, 1, -0.5, 0, 0, 0, 0 } } }).eval(0.25), 1e-6);
    try testing.expectApproxEqAbs(0.3, (Curve{ .parametric = .{ .kind = 2, .p = .{ 1, 1, -0.5, 0.3, 0, 0, 0 } } }).eval(0.25), 1e-6);
    try testing.expectApproxEqAbs(0.35, (Curve{ .parametric = .{ .kind = 4, .p = .{ 1, 1, 0, 1, 0.5, 0, 0.1 } } }).eval(0.25), 1e-6);
    // a = 0 divides nothing; huge or negative results clamp.
    try testing.expectEqual(0, (Curve{ .parametric = .{ .kind = 1, .p = .{ 1, 0, -1, 0, 0, 0, 0 } } }).eval(0.5));
    try testing.expectEqual(1, (Curve{ .gamma = -3 }).eval(0.5));
}

test "LUT profiles, other spaces and Lab connection spaces are unsupported" {
    var buf: [1024]u8 = undefined;
    const good = test_icc.srgb(&buf);
    var copy: [1024]u8 = undefined;
    @memcpy(copy[0..good.len], good);
    @memcpy(copy[16..20], "CMYK");
    try testing.expectError(error.Unsupported, parse(copy[0..good.len]));
    @memcpy(copy[16..20], "RGB ");
    @memcpy(copy[20..24], "Lab ");
    try testing.expectError(error.Unsupported, parse(copy[0..good.len]));
    @memcpy(copy[20..24], "XYZ ");
    @memcpy(copy[12..16], "link");
    try testing.expectError(error.Unsupported, parse(copy[0..good.len]));
    // No rXYZ (renamed): a LUT profile, as far as this reader goes.
    @memcpy(copy[12..16], "mntr");
    const at = std.mem.indexOf(u8, copy[0..good.len], "rXYZ").?;
    @memcpy(copy[at..][0..4], "A2B0");
    try testing.expectError(error.Unsupported, parse(copy[0..good.len]));
}

test "a tag table or curve one entry past its room is malformed" {
    var buf: [1024]u8 = undefined;
    const good = test_icc.adobeRgb(&buf);
    var copy: [1024]u8 = undefined;
    // A table whose last entry would end 12 bytes past the profile.
    @memcpy(copy[0..good.len], good);
    std.mem.writeInt(u32, copy[128..132], @intCast((good.len - 132) / 12 + 1), .big);
    try testing.expectError(error.Malformed, parse(copy[0..good.len]));
    // A profile with room for one entry (offset 0, length 0) said to
    // have two.
    var tiny: [144]u8 = @splat(0);
    std.mem.writeInt(u32, tiny[0..4], 144, .big);
    tiny[8] = 4;
    @memcpy(tiny[16..20], "RGB ");
    @memcpy(tiny[20..24], "XYZ ");
    @memcpy(tiny[36..40], "acsp");
    std.mem.writeInt(u32, tiny[128..132], 1, .big);
    try testing.expectError(error.Unsupported, parse(&tiny));
    std.mem.writeInt(u32, tiny[128..132], 2, .big);
    try testing.expectError(error.Malformed, parse(&tiny));
    // rTRC's curve (one entry, 14 bytes of 16) said to have two: 16
    // bytes, fits; three: past its tag.
    @memcpy(copy[0..good.len], good);
    const at = std.mem.indexOf(u8, copy[0..good.len], "curv").?;
    std.mem.writeInt(u32, copy[at + 8 ..][0..4], 3, .big);
    try testing.expectError(error.Malformed, parse(copy[0..good.len]));
    std.mem.writeInt(u32, copy[at + 8 ..][0..4], 2, .big);
    _ = try parse(copy[0..good.len]);
}

test "truncated and byte-flipped profiles never crash" {
    var buf: [1024]u8 = undefined;
    const good = test_icc.adobeRgb(&buf);
    for (0..good.len) |n| {
        if (parse(good[0..n])) |p| _ = Transform.init(p) else |_| {}
    }
    var copy: [1024]u8 = undefined;
    for (0..good.len) |i| for ([_]u8{ 0x00, 0xff, 0x80, 0x01 }) |x| {
        @memcpy(copy[0..good.len], good);
        copy[i] ^= x;
        if (parse(copy[0..good.len])) |p| _ = Transform.init(p) else |_| {}
    };
    try testing.expectError(error.Malformed, parse(good[0..131]));
}
