// SPDX-License-Identifier: MIT

//! Radiance HDR decoding (#972): RGBE (.hdr, .pic) to linear light, and
//! through `tonemap.zig` to premultiplied sRGB pixels.
//!
//! Spec: Greg Ward, "Real Pixels", Graphics Gems II (1991), and the
//! Radiance file formats (https://radsite.lbl.gov/radiance/refer/filefmts.pdf):
//! a header of text lines from `#?` (`#?RADIANCE`, `#?RGBE`) to a blank
//! line, its `FORMAT=32-bit_rle_rgbe` or `32-bit_rle_xyze` (none: RGBE)
//! and `EXPOSURE=` lines (each multiplies the values' exposure: radiance
//! is a value over their product); then the resolution string, two axes
//! (`-Y 480 +X 640`: 480 scanlines from the top, each 640 pixels left to
//! right; `±X` first: scanlines are columns), then the scanlines. A
//! pixel is a mantissa per channel and a shared exponent: (m + 0.5) ·
//! 2^(e − 136), 0 when e is 0 (Ward's `colr_color`). A scanline 8 to
//! 32767 wide may be the new run-length form (2, 2, its width, then each
//! channel's runs: a count past 128 repeats one byte count − 128 times,
//! else that many bytes follow); otherwise pixels flat, where (1, 1, 1,
//! n) repeats the last pixel n times, n shifted up 8 bits for each such
//! pixel in a row (the old run-length form).
//!
//! Untrusted input: the size is capped before memory is taken, every run
//! checked against the row and the bytes; a header past `max_header`, a
//! count of 0, a run past the row or a width that lies is `Malformed`.
//! A file cut short keeps the scanlines it gave, the rest black.
//! XYZE is turned to sRGB's primaries by the D65 matrix.
//!
//! ponytail: the header's PRIMARIES, COLORCORR and VIEW lines are read
//! past; XYZ taken as D65 white, Radiance's equal-energy white not
//! adapted.

const std = @import("std");
const png = @import("png.zig");
const tonemap = @import("tonemap.zig");

/// Why a Radiance file couldn't be decoded.
pub const Error = error{
    /// Not one: no `#?` header, an unknown FORMAT, a resolution string
    /// that doesn't read, runs that lie.
    Malformed,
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

/// The header's longest, in bytes.
pub const max_header = 64 << 10;

/// Linear light, three floats a pixel (red, green, blue), rows top first.
pub const Linear = struct {
    width: u32,
    height: u32,
    rgb: []f32,

    pub fn deinit(l: Linear, gpa: std.mem.Allocator) void {
        gpa.free(l.rgb);
    }
};

/// Whether `bytes` start as a Radiance file: `#?` and a program's name.
pub fn isHdr(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "#?RADIANCE") or std.mem.startsWith(u8, bytes, "#?RGBE");
}

/// Decodes a Radiance file to pixels, tone-mapped (`tonemap.zig`).
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    const lin = try decodeLinear(gpa, bytes, opts);
    defer lin.deinit(gpa);
    const pixels = try gpa.alloc(u32, lin.rgb.len / 3);
    for (pixels, 0..) |*p, i| p.* = tonemap.pixel(lin.rgb[3 * i], lin.rgb[3 * i + 1], lin.rgb[3 * i + 2], 1);
    return .{ .width = lin.width, .height = lin.height, .pixels = pixels };
}

const Axis = struct { neg: bool, y: bool, n: u32 };

/// Decodes a Radiance file to linear light: its values over its
/// exposure.
pub fn decodeLinear(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Linear {
    if (!std.mem.startsWith(u8, bytes, "#?")) return error.Malformed;
    // The header: lines to a blank one.
    var at: usize = 0;
    var xyz = false;
    var exposure: f64 = 1;
    while (true) {
        if (at > max_header) return error.Malformed;
        const nl = std.mem.indexOfScalarPos(u8, bytes, at, '\n') orelse return error.Malformed;
        const line = bytes[at..nl];
        at = nl + 1;
        if (line.len == 0) break;
        if (std.mem.startsWith(u8, line, "FORMAT=")) {
            const f = std.mem.trim(u8, line[7..], " \t\r");
            if (std.mem.eql(u8, f, "32-bit_rle_xyze")) xyz = true else if (!std.mem.eql(u8, f, "32-bit_rle_rgbe")) return error.Malformed;
        } else if (std.mem.startsWith(u8, line, "EXPOSURE=")) {
            const e = std.fmt.parseFloat(f64, std.mem.trim(u8, line[9..], " \t\r")) catch return error.Malformed;
            if (!(e > 0) or std.math.isInf(e)) return error.Malformed;
            exposure *= e;
        }
    }
    if (at > max_header) return error.Malformed;
    // The resolution string.
    const nl = std.mem.indexOfScalarPos(u8, bytes, at, '\n') orelse return error.Malformed;
    var words = std.mem.tokenizeAny(u8, bytes[at..nl], " \t\r");
    const major = try axis(&words);
    const minor = try axis(&words);
    if (words.next() != null or major.y == minor.y) return error.Malformed;
    at = nl + 1;
    const width = if (major.y) minor.n else major.n;
    const height = if (major.y) major.n else minor.n;
    if (width == 0 or height == 0) return error.Malformed;
    const count = @as(u64, width) * height;
    if (count > opts.max_pixels) return error.TooLarge;
    if (!std.math.isFinite(exposure) or exposure == 0) return error.Malformed;

    const rgb = try gpa.alloc(f32, @intCast(count * 3));
    errdefer gpa.free(rgb);
    @memset(rgb, 0);
    const line = try gpa.alloc([4]u8, minor.n);
    defer gpa.free(line);
    for (0..major.n) |i| {
        at = (try scanline(bytes, at, line)) orelse break; // cut short: the rest black
        for (line, 0..) |px, j| {
            const along: u32 = @intCast(i);
            const across: u32 = @intCast(j);
            const pos_major = place(major, along);
            const pos_minor = place(minor, across);
            const x = if (major.y) pos_minor else pos_major;
            const y = if (major.y) pos_major else pos_minor;
            var c = rgbe(px);
            if (xyz) c = xyzToSrgb(c);
            const o = (@as(usize, y) * width + x) * 3;
            // Divided in f64: an exposure's reciprocal may be past an f32's.
            for (0..3) |k| rgb[o + k] = @floatCast(@as(f64, c[k]) / exposure);
        }
    }
    return .{ .width = width, .height = height, .rgb = rgb };
}

/// An axis of the resolution string: `-Y 480`.
fn axis(words: *std.mem.TokenIterator(u8, .any)) Error!Axis {
    const name = words.next() orelse return error.Malformed;
    const n = words.next() orelse return error.Malformed;
    if (name.len != 2 or (name[0] != '-' and name[0] != '+') or (name[1] != 'X' and name[1] != 'Y')) return error.Malformed;
    for (n) |d| if (!std.ascii.isDigit(d)) return error.Malformed;
    return .{ .neg = name[0] == '-', .y = name[1] == 'Y', .n = std.fmt.parseInt(u32, n, 10) catch return error.Malformed };
}

/// Where the `k`th step along an axis lands: Y counts up from the
/// bottom (`-Y` from the top), X from the left (`-X` from the right).
fn place(a: Axis, k: u32) u32 {
    return if (a.neg == a.y) k else a.n - 1 - k;
}

/// One scanline into `out`; the offset after it, null when the bytes
/// end first.
fn scanline(bytes: []const u8, start: usize, out: [][4]u8) Error!?usize {
    const w = out.len;
    var at = start;
    if (w >= 8 and w <= 0x7fff and bytes.len >= at + 4 and bytes[at] == 2 and bytes[at + 1] == 2 and bytes[at + 2] & 0x80 == 0) {
        if ((@as(usize, bytes[at + 2]) << 8 | bytes[at + 3]) != w) return error.Malformed;
        at += 4;
        for (0..4) |ch| {
            var x: usize = 0;
            while (x < w) {
                if (at >= bytes.len) return null;
                const n = bytes[at];
                at += 1;
                if (n > 128) {
                    const run = n - 128;
                    if (x + run > w) return error.Malformed;
                    if (at >= bytes.len) return null;
                    for (out[x..][0..run]) |*p| p[ch] = bytes[at];
                    at += 1;
                    x += run;
                } else {
                    if (n == 0 or x + n > w) return error.Malformed;
                    if (at + n > bytes.len) return null;
                    for (out[x..][0..n], bytes[at..][0..n]) |*p, b| p[ch] = b;
                    at += n;
                    x += n;
                }
            }
        }
        return at;
    }
    // Flat, with the old runs.
    var x: usize = 0;
    var shift: u6 = 0;
    while (x < w) {
        if (at + 4 > bytes.len) return null;
        const px: [4]u8 = bytes[at..][0..4].*;
        at += 4;
        if (px[0] == 1 and px[1] == 1 and px[2] == 1) {
            if (x == 0 or shift > 24) return error.Malformed;
            const run = @as(usize, px[3]) << @intCast(shift);
            if (x + run > w) return error.Malformed;
            for (out[x..][0..run]) |*p| p.* = out[x - 1];
            x += run;
            shift += 8;
        } else {
            out[x] = px;
            x += 1;
            shift = 0;
        }
    }
    return at;
}

/// A pixel's channels: (m + 0.5) · 2^(e − 136), black when e is 0.
fn rgbe(px: [4]u8) [3]f32 {
    if (px[3] == 0) return .{ 0, 0, 0 };
    const f = std.math.ldexp(@as(f32, 1), @as(i32, px[3]) - 136);
    return .{ (@as(f32, @floatFromInt(px[0])) + 0.5) * f, (@as(f32, @floatFromInt(px[1])) + 0.5) * f, (@as(f32, @floatFromInt(px[2])) + 0.5) * f };
}

/// CIE XYZ to linear sRGB (IEC 61966-2-1's matrix, D65).
fn xyzToSrgb(c: [3]f32) [3]f32 {
    return .{
        3.2404542 * c[0] - 1.5371385 * c[1] - 0.4985314 * c[2],
        -0.9692660 * c[0] + 1.8760108 * c[1] + 0.0415560 * c[2],
        0.0556434 * c[0] - 0.2040259 * c[1] + 1.0572252 * c[2],
    };
}

const testing = std.testing;

const grad = @embedFile("testdata/hdr/grad.hdr");

test "hdr (#972): ffmpeg's new run-length file reads as ffmpeg reads it, within the half step Ward adds" {
    const ref = @embedFile("testdata/hdr/grad.gbrpf32");
    const l = try decodeLinear(testing.allocator, grad, .{});
    defer l.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 37), l.width);
    try testing.expectEqual(@as(u32, 23), l.height);
    const n = 37 * 23;
    for (0..n) |i| {
        // gbrpf32: planes G, B, R.
        const want = [3]f32{ ref32(ref, 2 * n + i), ref32(ref, i), ref32(ref, n + i) };
        // The shared exponent: the half step is at most the largest
        // channel over 256.
        const top = @max(want[0], @max(want[1], want[2]));
        for (0..3) |c| try testing.expect(@abs(l.rgb[3 * i + c] - want[c]) <= top / 255 + 1e-30);
    }
    const img = try decode(testing.allocator, grad, .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0xff), img.pixels[0] >> 24);
}

fn ref32(b: []const u8, i: usize) f32 {
    return @bitCast(std.mem.readInt(u32, b[4 * i ..][0..4], .little));
}

/// A test file: a header, a resolution string, then `body`.
fn file(comptime head: []const u8, comptime res: []const u8, comptime body: []const u8) []const u8 {
    return "#?RADIANCE\n" ++ (if (head.len > 0) head ++ "\n" else "") ++ "\n" ++ res ++ "\n" ++ body;
}

test "hdr (#972): flat pixels, the old runs, every orientation, XYZE and EXPOSURE" {
    const gpa = testing.allocator;
    // 3 × 2, -Y +X: (1,0,0)·2^-7 ... flat, then an old run repeating.
    const a = [4]u8{ 128, 0, 0, 129 }; // red 128.5 · 2^-7
    const b = [4]u8{ 0, 128, 0, 129 };
    const run2 = [4]u8{ 1, 1, 1, 2 };
    const body = a ++ b ++ b ++ b ++ run2;
    {
        const l = try decodeLinear(gpa, file("FORMAT=32-bit_rle_rgbe", "-Y 2 +X 3", &body), .{});
        defer l.deinit(gpa);
        const r = (128.5) / 128.0;
        try testing.expectApproxEqAbs(r, l.rgb[0], 1e-6); // (0,0) red
        try testing.expectApproxEqAbs(r, l.rgb[3 + 1], 1e-6); // (1,0) green
        // Row 1: b, then b twice by the run.
        for (0..3) |x| try testing.expectApproxEqAbs(r, l.rgb[(3 + x) * 3 + 1], 1e-6);
    }
    {
        // +Y: rows from the bottom; -X: right to left.
        const l = try decodeLinear(gpa, file("", "+Y 2 -X 3", &body), .{});
        defer l.deinit(gpa);
        // The first pixel read lands bottom right.
        try testing.expect(l.rgb[(1 * 3 + 2) * 3] > 0.9);
    }
    {
        // X major: scanlines are columns. -X 3 +Y 2: columns from the right, each bottom up.
        const cols = a ++ b ++ b ++ b ++ b ++ b;
        const l = try decodeLinear(gpa, file("", "-X 3 +Y 2", &cols), .{});
        defer l.deinit(gpa);
        try testing.expectEqual(@as(u32, 3), l.width);
        try testing.expectEqual(@as(u32, 2), l.height);
        // First pixel: column x=2, from the bottom: (2, 1).
        try testing.expect(l.rgb[(1 * 3 + 2) * 3] > 0.9);
    }
    {
        const l = try decodeLinear(gpa, file("EXPOSURE=2\nEXPOSURE= 2", "-Y 2 +X 3", &body), .{});
        defer l.deinit(gpa);
        try testing.expectApproxEqAbs(128.5 / 128.0 / 4.0, l.rgb[0], 1e-6);
    }
    {
        // XYZ white (0.9505, 1, 1.089) is sRGB white: equal channels.
        const l = try decodeLinear(gpa, file("FORMAT=32-bit_rle_xyze", "-Y 1 +X 1", &[_]u8{ 221, 232, 253, 129 }), .{});
        defer l.deinit(gpa);
        try testing.expect(@abs(l.rgb[0] - l.rgb[1]) < 0.05 and @abs(l.rgb[2] - l.rgb[1]) < 0.06);
    }
}

test "hdr (#972): a literal of 128, old runs in a row shifted 8 bits, and a pixel only partly like a run" {
    const gpa = testing.allocator;
    {
        // New form, 128 wide: each channel one literal of 128 bytes.
        const lit = [_]u8{128} ++ @as([128]u8, @splat(200));
        const body = [_]u8{ 2, 2, 0, 128 } ++ lit ++ lit ++ lit ++ ([_]u8{128} ++ @as([128]u8, @splat(129)));
        const l = try decodeLinear(gpa, file("", "-Y 1 +X 128", &body), .{});
        defer l.deinit(gpa);
        try testing.expectApproxEqAbs(200.5 / 128.0, l.rgb[127 * 3 + 2], 1e-6);
    }
    {
        // 260 wide: a, a run of 2, then a run of 1 shifted (256), then b.
        const a = [4]u8{ 128, 0, 0, 129 };
        const b = [4]u8{ 0, 128, 0, 129 };
        const body = a ++ [4]u8{ 1, 1, 1, 2 } ++ [4]u8{ 1, 1, 1, 1 } ++ b;
        const l = try decodeLinear(gpa, file("", "-Y 1 +X 260", &body), .{});
        defer l.deinit(gpa);
        try testing.expect(l.rgb[258 * 3] > 0.9 and l.rgb[259 * 3 + 1] > 0.9);
    }
    {
        // Runs in a row past the fourth: Malformed, never a shift past 24
        // bits (runs of 0 move nothing, so the row never fills first).
        const zero = [4]u8{ 1, 1, 1, 0 };
        const body = [4]u8{ 128, 0, 0, 129 } ++ zero ++ zero ++ zero ++ zero ++ zero;
        try testing.expectError(error.Malformed, decodeLinear(gpa, file("", "-Y 1 +X 2", &body), .{}));
    }
    {
        // (1, 1, 9, e) is a pixel, not a run.
        const l = try decodeLinear(gpa, file("", "-Y 1 +X 1", &[_]u8{ 1, 1, 9, 129 }), .{});
        defer l.deinit(gpa);
        try testing.expectApproxEqAbs(9.5 / 128.0, l.rgb[2], 1e-6);
    }
}

test "hdr (#972): lying widths, runs past the row, a count of 0, other formats are Malformed; a cut file keeps its rows" {
    const gpa = testing.allocator;
    const bad = [_][]const u8{
        file("FORMAT=32-bit_rle_cmyk", "-Y 1 +X 1", "\x80\x80\x80\x80"),
        file("", "-Y 1 -Y 1", "\x80\x80\x80\x80"),
        file("", "-Y 1 +X", ""),
        file("", "-Y 0 +X 4", ""),
        file("EXPOSURE=0", "-Y 1 +X 1", "\x80\x80\x80\x80"),
        file("EXPOSURE=nan", "-Y 1 +X 1", "\x80\x80\x80\x80"),
        // New form announcing 9 in a row of 8.
        file("", "-Y 1 +X 8", "\x02\x02\x00\x09"),
        // A run of 9 in a row of 8.
        file("", "-Y 1 +X 8", "\x02\x02\x00\x08\x89\x01"),
        // A literal count of 0.
        file("", "-Y 1 +X 8", "\x02\x02\x00\x08\x00"),
        // An old run first, and one past the row.
        file("", "-Y 1 +X 2", "\x01\x01\x01\x01"),
        file("", "-Y 1 +X 2", "\x80\x80\x80\x80\x01\x01\x01\x05"),
        "#?RADIANCE\nno blank line",
    };
    for (bad) |b| try testing.expectError(error.Malformed, decodeLinear(gpa, b, .{}));
    try testing.expectError(error.TooLarge, decodeLinear(gpa, file("", "-Y 100 +X 100", ""), .{ .max_pixels = 9999 }));
    // Cut after the first of two rows: the second black.
    const l = try decodeLinear(gpa, file("", "-Y 2 +X 1", "\x80\x80\x80\x81"), .{});
    defer l.deinit(gpa);
    try testing.expect(l.rgb[0] > 0 and l.rgb[3] == 0);
}

test "hdr (#972): every prefix and byte flips decode or fail, never panic; out of memory leaks nothing" {
    const gpa = testing.allocator;
    for (0..grad.len) |n| {
        if (decode(gpa, grad[0..n], .{})) |img| img.deinit(gpa) else |_| {}
    }
    var copy = grad.*;
    var prng: std.Random.DefaultPrng = .init(972);
    for (0..2000) |_| {
        const i = prng.random().uintLessThan(usize, copy.len);
        const old = copy[i];
        copy[i] ^= @as(u8, 1) << prng.random().int(u3);
        if (decode(gpa, &copy, .{})) |img| img.deinit(gpa) else |_| {}
        copy[i] = old;
    }
    try testing.checkAllAllocationFailures(gpa, struct {
        fn f(a: std.mem.Allocator) !void {
            const img = try decode(a, grad, .{});
            img.deinit(a);
        }
    }.f, .{});
}

test "hdr (#972 review): an exposure whose reciprocal an f32 can't hold still divides out" {
    const gpa = testing.allocator;
    const l = try decodeLinear(gpa, file("EXPOSURE=1e-39", "-Y 1 +X 1", "\x08\x08\x08\x01"), .{});
    defer l.deinit(gpa);
    // (8.5)·2^(1−136) / 1e-39 ≈ 0.195.
    for (l.rgb) |v| try testing.expectApproxEqAbs(@as(f32, 0.1954), v, 1e-3);
}
