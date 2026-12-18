// SPDX-License-Identifier: MIT

//! Color spaces: how a color's components (one gray, three RGB, four
//! CMYK, an index into a palette, a tint of an ink) become an sRGB color.
//!
//! Spec: ISO 32000-1 (PDF 1.7), 8.6 Colour spaces.
//!
//! An ICCBased space's profile, when `icc` reads it (matrix/TRC RGB or
//! gray), makes its colors sRGB.
//!
//! ponytail: other ICC profiles (CMYK, LUT ones) aren't applied: such an
//! ICCBased space is read as its Alternate or the device space with its
//! number of components; CalGray and CalRGB as DeviceGray and DeviceRGB,
//! and CMYK is converted naively (no profile). Lab uses its white point
//! without chromatic adaptation.

const std = @import("std");
const File = @import("File.zig");
const syntax = @import("syntax.zig");
const function = @import("function.zig");
const icc = @import("../icc.zig");
const Color = @import("../../render/color.zig").Color;
const test_pdf = @import("test_pdf.zig");
const test_icc = @import("../test_icc.zig");
const testing = std.testing;

/// A color space.
pub const Space = union(enum) {
    gray,
    rgb,
    cmyk,
    /// CIE L*a*b*: its white point (X, Y, Z) and the a* and b* ranges
    /// (amin, amax, bmin, bmax).
    lab: Lab,
    /// Colors 0 to `hival` from a palette of `base` colors.
    indexed: struct { base: *const Space, hival: u8, lookup: []const u8 },
    /// Separation (one ink) or DeviceN (`n` inks): tints through
    /// `tint` into `alt`.
    tinted: struct { n: u8, alt: *const Space, tint: function.Function },
    /// Paint with a pattern: `base` colors an uncolored tiling pattern.
    pattern: ?*const Space,
    /// An ICCBased space with a profile `icc` applies (gray or RGB).
    profiled: *const icc.Transform,

    /// How many components a color in this space has.
    pub fn components(s: Space) usize {
        return switch (s) {
            .gray, .indexed => 1,
            .rgb, .lab => 3,
            .profiled => |t| if (t.gray) 1 else 3,
            .cmyk => 4,
            .tinted => |t| t.n,
            .pattern => |b| if (b) |x| x.components() else 0,
        };
    }

    /// The initial color (all components 0, black, or full tint; index 0).
    pub fn initial(s: Space, out: *[max_components]f32) void {
        out.* = @splat(0);
        switch (s) {
            .cmyk => out[3] = 1,
            .tinted => |t| @memset(out[0..t.n], 1),
            else => {},
        }
    }

    /// The sRGB color `c` (this space's components) stands for.
    pub fn color(s: Space, c: []const f32) Color {
        var v: [max_components]f32 = @splat(0);
        @memcpy(v[0..@min(c.len, max_components)], c[0..@min(c.len, max_components)]);
        return switch (s) {
            .gray => rgbColor(v[0], v[0], v[0]),
            .rgb => rgbColor(v[0], v[1], v[2]),
            .cmyk => rgbColor((1 - v[0]) * (1 - v[3]), (1 - v[1]) * (1 - v[3]), (1 - v[2]) * (1 - v[3])),
            .lab => |l| lab(l.white, v[0], v[1], v[2]),
            .indexed => |ix| {
                const i: usize = @intFromFloat(std.math.clamp(@round(finite(v[0])), 0, @as(f32, @floatFromInt(ix.hival))));
                const n = ix.base.components();
                var b: [max_components]f32 = @splat(0);
                for (0..n) |k| {
                    const at = i * n + k;
                    b[k] = if (at < ix.lookup.len) @as(f32, @floatFromInt(ix.lookup[at])) / 255 else 0;
                }
                if (ix.base.* == .lab) {
                    // Lab palettes hold L 0-100 and a, b over their ranges as bytes.
                    const r = ix.base.lab.range;
                    b[0] *= 100;
                    b[1] = r[0] + b[1] * (r[1] - r[0]);
                    b[2] = r[2] + b[2] * (r[3] - r[2]);
                }
                return ix.base.color(b[0..n]);
            },
            .tinted => |t| {
                var out: [max_components]f32 = @splat(0);
                t.tint.eval(v[0..t.n], &out);
                return t.alt.color(out[0..t.alt.components()]);
            },
            .pattern => |b| if (b) |x| x.color(c) else rgbColor(0, 0, 0),
            .profiled => |t| {
                const o = t.mapFloat(v[0..if (t.gray) 1 else 3]);
                return .{ .r = o[0], .g = o[1], .b = o[2] };
            },
        };
    }
};

/// A Lab space's white point and a*, b* ranges.
pub const Lab = struct {
    white: [3]f32 = .{ 0.9505, 1, 1.089 },
    range: [4]f32 = .{ -100, 100, -100, 100 },
};

fn finite(x: f32) f32 {
    return if (std.math.isFinite(x)) x else 0;
}

fn rgbColor(r: f32, g: f32, b: f32) Color {
    return .{ .r = byte(r), .g = byte(g), .b = byte(b) };
}

fn byte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(finite(v), 0, 1) * 255));
}

fn lab(w: [3]f32, l: f32, a: f32, b: f32) Color {
    const fy = (finite(l) + 16) / 116;
    const fx = fy + finite(a) / 500;
    const fz = fy - finite(b) / 200;
    const g = struct {
        fn g(t: f32) f32 {
            return if (t > 6.0 / 29.0) t * t * t else 3 * (6.0 / 29.0) * (6.0 / 29.0) * (t - 4.0 / 29.0);
        }
    }.g;
    const x = w[0] * g(fx);
    const y = w[1] * g(fy);
    const z = w[2] * g(fz);
    const enc = struct {
        fn enc(u: f32) f32 {
            const c = std.math.clamp(u, 0, 1);
            return if (c <= 0.0031308) 12.92 * c else 1.055 * std.math.pow(f32, c, 1.0 / 2.4) - 0.055;
        }
    }.enc;
    return rgbColor(
        enc(3.2406 * x - 1.5372 * y - 0.4986 * z),
        enc(-0.9689 * x + 1.8758 * y + 0.0415 * z),
        enc(0.0557 * x - 0.2040 * y + 1.0570 * z),
    );
}

/// Reads the color space `o` (a name or an array), allocating with `a`;
/// `resources` holds the named ones (`/ColorSpace`). Null if unknown or
/// broken.
pub fn parse(file: *File, a: std.mem.Allocator, o: syntax.Object, resources: ?syntax.Dict) File.Error!?Space {
    return parseDepth(file, a, o, resources, 0);
}

fn alloc(a: std.mem.Allocator, s: Space) File.Error!*const Space {
    const p = try a.create(Space);
    p.* = s;
    return p;
}

fn parseDepth(file: *File, a: std.mem.Allocator, o_in: syntax.Object, resources: ?syntax.Dict, depth: usize) File.Error!?Space {
    if (depth > 8) return null;
    const o = try file.resolve(o_in);
    const name: []const u8, const args: []const syntax.Object = switch (o) {
        .name => |n| .{ n, &.{} },
        .array => |arr| if (arr.len > 0 and (try file.resolve(arr[0])) == .name) .{ (try file.resolve(arr[0])).name, arr[1..] } else return null,
        else => return null,
    };
    const eql = struct {
        fn f(x: []const u8, comptime names: []const []const u8) bool {
            inline for (names) |n| if (std.mem.eql(u8, x, n)) return true;
            return false;
        }
    }.f;
    if (eql(name, &.{ "DeviceGray", "G", "CalGray" })) return .gray;
    if (eql(name, &.{ "DeviceRGB", "RGB", "CalRGB" })) return .rgb;
    if (eql(name, &.{ "DeviceCMYK", "CMYK" })) return .cmyk;
    if (eql(name, &.{"Pattern"})) {
        if (args.len > 0) if (try parseDepth(file, a, args[0], resources, depth + 1)) |b| return .{ .pattern = try alloc(a, b) };
        return .{ .pattern = null };
    }
    if (eql(name, &.{"Lab"})) {
        var l: Lab = .{};
        if (args.len > 0) if (try file.dictOf(args[0])) |d| {
            const wp = try file.resolve(d.get("WhitePoint") orelse .null);
            if (wp == .array and wp.array.len == 3) for (&l.white, wp.array) |*x, e| {
                x.* = @floatCast((try file.resolve(e)).number() orelse 1);
            };
            const rg = try file.resolve(d.get("Range") orelse .null);
            if (rg == .array and rg.array.len == 4) for (&l.range, rg.array) |*x, e| {
                const v = (try file.resolve(e)).number() orelse continue;
                if (std.math.isFinite(v) and @abs(v) < 1e6) x.* = @floatCast(v);
            };
        };
        return .{ .lab = l };
    }
    if (eql(name, &.{"ICCBased"})) {
        if (args.len == 0) return null;
        const d = try file.dictOf(args[0]) orelse return null;
        const n_icc = (try file.resolve(d.get("N") orelse .null)).number() orelse 3;
        if (args[0] == .ref and (n_icc == 1 or n_icc == 3)) if (try profileOf(file, args[0].ref)) |t|
            if (t.gray == (n_icc == 1)) return .{ .profiled = t };
        if (d.get("Alternate")) |alt| if (try parseDepth(file, a, alt, resources, depth + 1)) |s| return s;
        const n = (try file.resolve(d.get("N") orelse .null)).number() orelse 3;
        return if (n == 1) .gray else if (n == 4) .cmyk else .rgb;
    }
    if (eql(name, &.{ "Indexed", "I" })) {
        if (args.len < 3) return null;
        const base = try parseDepth(file, a, args[0], resources, depth + 1) orelse return null;
        if (base == .indexed or base == .pattern) return null;
        const hival = (try file.resolve(args[1])).number() orelse return null;
        const lookup: []const u8 = switch (try file.resolve(args[2])) {
            .string => |s| s,
            .stream => |s| (file.decode(a, s, 1 << 16) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            }).data,
            else => return null,
        };
        return .{ .indexed = .{ .base = try alloc(a, base), .hival = @intFromFloat(std.math.clamp(finite(@floatCast(hival)), 0, 255)), .lookup = lookup } };
    }
    if (eql(name, &.{ "Separation", "DeviceN" })) {
        const dn = std.mem.eql(u8, name, "DeviceN");
        if (args.len < 3) return null;
        const n: usize = if (dn) dn: {
            const inks = try file.resolve(args[0]);
            break :dn if (inks == .array) inks.array.len else return null;
        } else 1;
        if (n == 0 or n > max_components) return null;
        const alt = try parseDepth(file, a, args[1], resources, depth + 1) orelse return null;
        if (alt == .pattern) return null;
        const tint = try function.parse(file, a, args[2]) orelse return null;
        if (tint.outputs < alt.components()) return null;
        return .{ .tinted = .{ .n = @intCast(n), .alt = try alloc(a, alt), .tint = tint } };
    }
    // A name from the resources.
    if (args.len == 0) if (resources) |res| {
        const spaces = try file.dictOf(res.get("ColorSpace")) orelse return null;
        return parseDepth(file, a, spaces.get(name) orelse return null, resources, depth + 1);
    };
    return null;
}

/// The most profiles a file has made (more are read as their device
/// space).
const max_profiles = 64;

/// The transform of the ICC profile in stream object `ref`, made once a
/// file and kept in its memory (charged to its budget); null when it
/// doesn't read or there's no room.
fn profileOf(file: *File, ref: syntax.Ref) File.Error!?*const icc.Transform {
    if (file.profiles.get(ref.num)) |t| return t;
    if (file.profiles.count() >= max_profiles) return null;
    const t: ?*const icc.Transform = made: {
        const st = switch (try file.resolve(.{ .ref = ref })) {
            .stream => |st| st,
            else => break :made null,
        };
        const data = (file.decode(file.a, st, icc.max_profile) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :made null,
        }).data;
        const p = icc.parse(data) catch break :made null;
        if (file.kept_left < @sizeOf(icc.Transform)) break :made null;
        file.kept_left -= @sizeOf(icc.Transform);
        const x = try file.a.create(icc.Transform);
        x.* = .init(p);
        break :made x;
    };
    try file.profiles.put(file.a, ref.num, t);
    return t;
}

/// Most components a color has (DeviceN's limit).
pub const max_components = function.max_io;

fn testFile(arena: *std.heap.ArenaAllocator, objects: []const []const u8) !*File {
    const a = arena.allocator();
    const all = try std.mem.concat(a, []const u8, &.{ &.{"<< /Type /Catalog /Pages 99 0 R >>"}, objects });
    const file = try a.create(File);
    file.* = try File.open(a, try test_pdf.build(a, .{ .objects = all }), .{});
    return file;
}

fn spaceOf(file: *File, text: []const u8, resources: ?syntax.Dict) !?Space {
    var p: syntax.Parser = .{ .s = text, .a = file.a };
    return parse(file, file.a, try p.object(), resources);
}

fn expectColor(want: [3]u8, got: Color) !void {
    try testing.expectEqual(want, [3]u8{ got.r, got.g, got.b });
}

test "device spaces, and ICCBased and Cal spaces read as them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const file = try testFile(&arena, &.{"<< /N 4 /Length 0 >>\nstream\n\nendstream"});
    const rgb = (try spaceOf(file, "/DeviceRGB", null)).?;
    try testing.expectEqual(3, rgb.components());
    try expectColor(.{ 255, 0, 0 }, rgb.color(&.{ 1, 0, 0 }));
    const cmyk = (try spaceOf(file, "/DeviceCMYK", null)).?;
    try expectColor(.{ 0, 0, 0 }, cmyk.color(&.{ 0, 0, 0, 1 }));
    try expectColor(.{ 0, 255, 255 }, cmyk.color(&.{ 1, 0, 0, 0 }));
    try expectColor(.{ 128, 128, 128 }, (try spaceOf(file, "/G", null)).?.color(&.{0.5}));
    try testing.expectEqual(4, (try spaceOf(file, "[/ICCBased 2 0 R]", null)).?.components());
    try testing.expectEqual(1, (try spaceOf(file, "[/CalGray << /WhitePoint [1 1 1] >>]", null)).?.components());
    try testing.expectEqual(.pattern, std.meta.activeTag((try spaceOf(file, "/Pattern", null)).?));
    try testing.expectEqual(null, try spaceOf(file, "/Nonsense", null));
}

/// An object of `prof` as an ICCBased stream with `/N n`.
fn iccObject(a: std.mem.Allocator, prof: []const u8, n: u8, extra: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< /N {d} {s} /Length {d} >>\nstream\n{s}\nendstream", .{ n, extra, prof.len, prof });
}

test "ICCBased: a matrix/TRC profile makes the colors sRGB, as lcms does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [1024]u8 = undefined;
    const adobe = test_icc.adobeRgb(&buf);
    var gbuf: [1024]u8 = undefined;
    const file = try testFile(&arena, &.{
        try iccObject(a, adobe, 3, "/Alternate /DeviceGray"),
        try iccObject(a, test_icc.gray(&gbuf, 1.0), 1, ""),
        try iccObject(a, adobe, 1, ""),
    });
    const rgb = (try spaceOf(file, "[/ICCBased 2 0 R]", null)).?;
    try testing.expectEqual(3, rgb.components());
    for (test_icc.adobe_rgb_expected) |e| {
        var c: [3]f32 = undefined;
        for (&c, e[0]) |*x, v| x.* = @as(f32, @floatFromInt(v)) / 255;
        const got = rgb.color(&c);
        for (e[1], [3]u8{ got.r, got.g, got.b }) |w, g| try testing.expect(@abs(@as(i16, w) - g) <= 1);
    }
    // A gray profile: linear gray.
    const gray = (try spaceOf(file, "[/ICCBased 3 0 R]", null)).?;
    try testing.expectEqual(1, gray.components());
    try expectColor(.{ 188, 188, 188 }, gray.color(&.{0.5}));
    // A profile not of N's components: by N, as before.
    try expectColor(.{ 128, 128, 128 }, (try spaceOf(file, "[/ICCBased 4 0 R]", null)).?.color(&.{0.5}));
    // In a palette too.
    const idx = (try spaceOf(file, "[/Indexed [/ICCBased 2 0 R] 0 <c8641e>]", null)).?;
    const got = idx.color(&.{0});
    try testing.expect(@abs(@as(i16, 227) - got.r) <= 1 and @abs(@as(i16, 13) - got.b) <= 1);
}

test "indexed, separation and DeviceN: through a palette or a tint function" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const file = try testFile(&arena, &.{"<< /FunctionType 2 /Domain [0 1] /C0 [0 0 0 0] /C1 [0 0 0 1] /N 1 >>"});
    const idx = (try spaceOf(file, "[/Indexed /DeviceRGB 1 <ff000000ff00>]", null)).?;
    try testing.expectEqual(1, idx.components());
    try expectColor(.{ 0, 255, 0 }, idx.color(&.{1}));
    try expectColor(.{ 0, 255, 0 }, idx.color(&.{9})); // clamped to hival
    const sep = (try spaceOf(file, "[/Separation /Spot /DeviceCMYK 2 0 R]", null)).?;
    try expectColor(.{ 0, 0, 0 }, sep.color(&.{1}));
    try expectColor(.{ 255, 255, 255 }, sep.color(&.{0}));
    const dn = (try spaceOf(file, "[/DeviceN [/A /B] /DeviceCMYK << /FunctionType 4 /Domain [0 1 0 1] /Range [0 1 0 1 0 1 0 1] >>]", null));
    _ = dn; // a calculator needs a stream: not a function, so no space
    const lab_space = (try spaceOf(file, "[/Lab << /WhitePoint [0.9505 1 1.089] /Range [-100 100 -100 100] >>]", null)).?;
    try expectColor(.{ 255, 255, 255 }, lab_space.color(&.{ 100, 0, 0 }));
    try expectColor(.{ 0, 0, 0 }, lab_space.color(&.{ 0, 0, 0 }));
}

test "named spaces from resources; a space that names itself is cut off" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const file = try testFile(&arena, &.{"<< /CS0 [/Indexed /CS0 0 <00>] /CS1 /DeviceCMYK >>"});
    const res: syntax.Dict = .{ .keys = &.{"ColorSpace"}, .values = &.{.{ .ref = .{ .num = 2, .gen = 0 } }} };
    try testing.expectEqual(4, (try spaceOf(file, "/CS1", res)).?.components());
    try testing.expectEqual(null, try spaceOf(file, "/CS0", res));
}

test "review of #369: an Indexed Lab palette spans the Lab space's Range" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const file = try testFile(&arena, &.{"<< >>"});
    const ranged = "<< /WhitePoint [0.9505 1 1.089] /Range [-50 50 -25 25] >>";
    const idx = (try spaceOf(file, "[/Indexed [/Lab " ++ ranged ++ "] 0 <ffff80>]", null)).?;
    const lab_space = (try spaceOf(file, "[/Lab " ++ ranged ++ "]", null)).?;
    try testing.expectEqual(lab_space.color(&.{ 100, 50, -25 + 128.0 / 255.0 * 50 }), idx.color(&.{0}));
}
