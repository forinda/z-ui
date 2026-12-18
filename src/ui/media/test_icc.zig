// SPDX-License-Identifier: MIT

//! Test-only: ICC profiles built in memory (version 4.3, display class):
//! an sRGB one, an Adobe RGB (1998)-like one (gamma 563/256, its D50
//! colorants) and a gray one. `.scratch/icc/gen.py` writes the same
//! bytes to files for lcms's `transicc`, which gave `adobe_rgb_expected`.

const std = @import("std");

const Tag = struct { sig: *const [4]u8, data: []const u8 };

fn s15(v: f64) [4]u8 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(i32, &b, @intFromFloat(@round(v * 65536)), .big);
    return b;
}

fn xyz(v: [3]f64) [20]u8 {
    var b: [20]u8 = @splat(0);
    @memcpy(b[0..4], "XYZ ");
    for (0..3) |k| @memcpy(b[8 + 4 * k ..][0..4], &s15(v[k]));
    return b;
}

/// `curv` with one entry: gamma in 8.8 fixed point.
fn gammaCurve(g256: u16) [16]u8 {
    var b: [16]u8 = @splat(0);
    @memcpy(b[0..4], "curv");
    std.mem.writeInt(u32, b[8..12], 1, .big);
    std.mem.writeInt(u16, b[12..14], g256, .big);
    return b;
}

/// `para` type 3: sRGB's curve.
fn srgbCurve() [32]u8 {
    var b: [32]u8 = @splat(0);
    @memcpy(b[0..4], "para");
    std.mem.writeInt(u16, b[8..10], 3, .big);
    const p = [_]f64{ 2.4, 1.0 / 1.055, 0.055 / 1.055, 1.0 / 12.92, 0.04045 };
    for (p, 0..) |v, k| @memcpy(b[12 + 4 * k ..][0..4], &s15(v));
    return b;
}

/// A profile of `tags` for color space `space` in `buf`.
pub fn build(buf: []u8, space: *const [4]u8, tags: []const Tag) []u8 {
    @memset(buf, 0);
    var at: usize = 132 + 12 * tags.len;
    std.mem.writeInt(u32, buf[128..132], @intCast(tags.len), .big);
    for (tags, 0..) |t, k| {
        const e = buf[132 + 12 * k ..][0..12];
        @memcpy(e[0..4], t.sig);
        std.mem.writeInt(u32, e[4..8], @intCast(at), .big);
        std.mem.writeInt(u32, e[8..12], @intCast(t.data.len), .big);
        @memcpy(buf[at..][0..t.data.len], t.data);
        at = std.mem.alignForward(usize, at + t.data.len, 4);
    }
    std.mem.writeInt(u32, buf[0..4], @intCast(at), .big);
    buf[8] = 4;
    buf[9] = 0x30;
    @memcpy(buf[12..16], "mntr");
    @memcpy(buf[16..20], space);
    @memcpy(buf[20..24], "XYZ ");
    @memcpy(buf[36..40], "acsp");
    @memcpy(buf[68..80], xyz(.{ 0.9642, 1, 0.8249 })[8..20]);
    return buf[0..at];
}

/// sRGB: its curve and D50 colorants.
pub fn srgb(buf: []u8) []u8 {
    const c = srgbCurve();
    return build(buf, "RGB ", &.{
        .{ .sig = "rXYZ", .data = &xyz(.{ 0.4360747, 0.2225045, 0.0139322 }) },
        .{ .sig = "gXYZ", .data = &xyz(.{ 0.3850649, 0.7168786, 0.0971045 }) },
        .{ .sig = "bXYZ", .data = &xyz(.{ 0.1430804, 0.0606169, 0.7141733 }) },
        .{ .sig = "rTRC", .data = &c },
        .{ .sig = "gTRC", .data = &c },
        .{ .sig = "bTRC", .data = &c },
    });
}

/// sRGB's colorants with `curve` (a whole `curv` or `para` tag) for each
/// channel.
pub fn srgbWithCurve(buf: []u8, curve: []const u8) []u8 {
    return build(buf, "RGB ", &.{
        .{ .sig = "rXYZ", .data = &xyz(.{ 0.4360747, 0.2225045, 0.0139322 }) },
        .{ .sig = "gXYZ", .data = &xyz(.{ 0.3850649, 0.7168786, 0.0971045 }) },
        .{ .sig = "bXYZ", .data = &xyz(.{ 0.1430804, 0.0606169, 0.7141733 }) },
        .{ .sig = "rTRC", .data = curve },
        .{ .sig = "gTRC", .data = curve },
        .{ .sig = "bTRC", .data = curve },
    });
}

/// `prof` again in `buf` with one more tag, `sig` holding `data`.
pub fn withTag(buf: []u8, prof: []const u8, sig: *const [4]u8, data: []const u8) []u8 {
    const count = std.mem.readInt(u32, prof[128..132], .big);
    var tags: [16]Tag = undefined;
    for (0..count) |k| {
        const e = prof[132 + 12 * k ..][0..12];
        const at = std.mem.readInt(u32, e[4..8], .big);
        const len = std.mem.readInt(u32, e[8..12], .big);
        tags[k] = .{ .sig = e[0..4], .data = prof[at..][0..len] };
    }
    tags[count] = .{ .sig = sig, .data = data };
    return build(buf, prof[16..20], tags[0 .. count + 1]);
}

/// Adds `delta`/65536 to component `k` of XYZ tag `sig` in place.
pub fn addFixed(prof: []u8, sig: *const [4]u8, k: usize, delta: i32) void {
    const count = std.mem.readInt(u32, prof[128..132], .big);
    for (0..count) |n| {
        const e = prof[132 + 12 * n ..][0..12];
        if (!std.mem.eql(u8, e[0..4], sig)) continue;
        const at = std.mem.readInt(u32, e[4..8], .big) + 8 + 4 * k;
        const v = std.mem.readInt(i32, prof[at..][0..4], .big);
        std.mem.writeInt(i32, prof[at..][0..4], v + delta, .big);
    }
}

/// Adobe RGB (1998): gamma 563/256 and its D50 colorants.
pub fn adobeRgb(buf: []u8) []u8 {
    const c = gammaCurve(563);
    return build(buf, "RGB ", &.{
        .{ .sig = "rXYZ", .data = &xyz(.{ 0.6097559, 0.3111242, 0.0194811 }) },
        .{ .sig = "gXYZ", .data = &xyz(.{ 0.2052401, 0.6256560, 0.0608902 }) },
        .{ .sig = "bXYZ", .data = &xyz(.{ 0.1492240, 0.0632197, 0.7448387 }) },
        .{ .sig = "rTRC", .data = &c },
        .{ .sig = "gTRC", .data = &c },
        .{ .sig = "bTRC", .data = &c },
    });
}

/// Gray at gamma `g`.
pub fn gray(buf: []u8, g: f64) []u8 {
    const c = gammaCurve(@intFromFloat(@round(g * 256)));
    return build(buf, "GRAY", &.{.{ .sig = "kTRC", .data = &c }});
}

/// Adobe RGB colors and their sRGB from lcms 2 (`transicc -t 1`,
/// relative colorimetric, clipped).
pub const adobe_rgb_expected = [_][2][3]u8{
    .{ .{ 0, 0, 0 }, .{ 0, 0, 0 } },
    .{ .{ 255, 255, 255 }, .{ 255, 255, 255 } },
    .{ .{ 255, 0, 0 }, .{ 255, 0, 0 } },
    .{ .{ 0, 255, 0 }, .{ 0, 255, 0 } },
    .{ .{ 0, 0, 255 }, .{ 0, 0, 255 } },
    .{ .{ 128, 128, 128 }, .{ 129, 129, 129 } },
    .{ .{ 200, 100, 30 }, .{ 227, 100, 13 } },
    .{ .{ 10, 20, 200 }, .{ 0, 12, 205 } },
    .{ .{ 30, 200, 60 }, .{ 0, 201, 37 } },
    .{ .{ 64, 0, 0 }, .{ 73, 0, 0 } },
    .{ .{ 250, 240, 10 }, .{ 254, 240, 0 } },
    .{ .{ 1, 2, 3 }, .{ 0, 0, 0 } },
};
