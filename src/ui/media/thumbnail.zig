//! Thumbnails (#1024): an image shrunk to fit a side, for an asset grid
//! or a project list. Drawn by the software renderer itself (one image
//! command into a bitmap of the fitted size), so a thumbnail is the same
//! pixels the image shows at that size on screen: past a 2× shrink every
//! covered pixel averaged, in linear light, premultiplied kept
//! (`render/software.zig`'s `drawScaled`).

const std = @import("std");
const Image = @import("png.zig").Image;
const Bitmap = @import("../render/Bitmap.zig");
const software = @import("../render/software.zig");
const Rasterizer = @import("../render/Rasterizer.zig");
const GlyphCache = @import("../font/GlyphCache.zig");

pub const Error = error{ OutOfMemory, InvalidSize };

/// The size `width` × `height` takes within `max_side` (its longer side
/// `max_side`, the other in proportion, at least 1); its own when it fits.
pub fn fit(width: u32, height: u32, max_side: u32) struct { w: u32, h: u32 } {
    const long = @max(width, height);
    if (long <= max_side) return .{ .w = width, .h = height };
    const k = @as(f64, @floatFromInt(max_side)) / @as(f64, @floatFromInt(long));
    const side = struct {
        fn of(v: u32, by: f64, cap: u32) u32 {
            return std.math.clamp(@as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(v)) * by))), 1, cap);
        }
    }.of;
    return .{ .w = side(width, k, max_side), .h = side(height, k, max_side) };
}

/// `image` within `max_side` pixels (a copy when it fits already), new
/// pixels from `gpa`. A side or `max_side` of 0: `error.InvalidSize`.
pub fn thumbnail(gpa: std.mem.Allocator, image: Image, max_side: u32) Error!Image {
    if (max_side == 0 or image.width == 0 or image.height == 0) return error.InvalidSize;
    if (image.pixels.len < @as(usize, image.width) * image.height) return error.InvalidSize;
    const size = fit(image.width, image.height, max_side);
    const px = try gpa.alloc(u32, @as(usize, size.w) * size.h);
    errdefer gpa.free(px);
    if (size.w == image.width and size.h == image.height) {
        @memcpy(px, image.pixels[0..px.len]);
        return .{ .width = size.w, .height = size.h, .pixels = px };
    }
    @memset(px, 0);
    var target: Bitmap = .{
        .pixels = px,
        .width = std.math.cast(i32, size.w) orelse return error.InvalidSize,
        .height = std.math.cast(i32, size.h) orelse return error.InvalidSize,
        .stride = size.w,
    };
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var glyphs: GlyphCache = .init(gpa, 0);
    defer glyphs.deinit();
    const bounds: @import("../render/DrawList.zig").Rect = .{ .x = 0, .y = 0, .w = @floatFromInt(size.w), .h = @floatFromInt(size.h) };
    // One image command, no clips: only memory can fail.
    software.render(gpa, &.{.{ .image = .{ .bounds = bounds, .pixel_width = image.width, .pixel_height = image.height, .pixels = image.pixels } }}, &target, &r, &glyphs) catch return error.OutOfMemory;
    return .{ .width = size.w, .height = size.h, .pixels = px };
}

/// #470: an icon of `side` × `side` pixels from a picture or an SVG (`load`'s image or vector; an
/// animation's first frame): drawn fitted and centred, up or down, transparent around it. New pixels
/// from `gpa`. Another kind (a PDF, a sound) or a side of 0: `error.InvalidSize`.
pub fn iconAt(gpa: std.mem.Allocator, media: *const @import("load.zig").Media, side: u32) Error!Image {
    const DrawList = @import("../render/DrawList.zig");
    if (side == 0 or side > 4096) return error.InvalidSize;
    const s: f32 = @floatFromInt(side);
    const size = media.size();
    if (!(size.w > 0 and size.h > 0)) return error.InvalidSize;
    const k = @min(s / size.w, s / size.h);
    const w = size.w * k;
    const h = size.h * k;
    const bounds: DrawList.Rect = .{ .x = (s - w) / 2, .y = (s - h) / 2, .w = w, .h = h };
    var list: DrawList = .{};
    defer list.deinit(gpa);
    switch (media.value) {
        .image => |i| try list.add(gpa, .{ .image = .{ .bounds = bounds, .pixel_width = i.width, .pixel_height = i.height, .pixels = i.pixels } }),
        .animation => |a| {
            if (a.frames.len == 0) return error.InvalidSize;
            try list.add(gpa, .{ .image = .{ .bounds = bounds, .pixel_width = a.width, .pixel_height = a.height, .pixels = a.frames[0].pixels } });
        },
        .vector => |*v| {
            const Sink = struct {
                list: *DrawList,
                gpa: std.mem.Allocator,
                pub fn draw(sink: @This(), c: DrawList.Command) !void {
                    try sink.list.add(sink.gpa, c);
                }
            };
            v.draw(bounds, Sink{ .list = &list, .gpa = gpa }) catch return error.OutOfMemory;
        },
        else => return error.InvalidSize,
    }
    const px = try gpa.alloc(u32, @as(usize, side) * side);
    errdefer gpa.free(px);
    @memset(px, 0);
    var target: Bitmap = .{ .pixels = px, .width = @intCast(side), .height = @intCast(side), .stride = side };
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var glyphs: GlyphCache = .init(gpa, 1 << 20);
    defer glyphs.deinit();
    software.render(gpa, list.commands.items, &target, &r, &glyphs) catch return error.OutOfMemory;
    return .{ .width = side, .height = side, .pixels = px };
}

const testing = std.testing;

test "#470: an icon from an SVG and a wide picture: square, centred, transparent around" {
    const load = @import("load.zig");
    var m = try load.load(testing.allocator, "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 10 10'><rect width='10' height='10' fill='red'/></svg>", .{});
    defer m.deinit(testing.allocator);
    const icon = try iconAt(testing.allocator, &m, 44);
    defer icon.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 44), icon.width);
    try testing.expectEqual(@as(u32, 0xffff0000), icon.pixels[22 * 44 + 22]);
    // A 4 × 2 picture into 8 × 8: rows 2..6 drawn, the rest transparent.
    var px: [8]u32 = @splat(0xff0000ff);
    var wide: load.Media = .{ .kind = .png, .value = .{ .image = .{ .width = 4, .height = 2, .pixels = &px } } };
    const w = try iconAt(testing.allocator, &wide, 8);
    defer w.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), w.pixels[0]);
    try testing.expectEqual(@as(u32, 0xff0000ff), w.pixels[4 * 8 + 4]);
    try testing.expectError(error.InvalidSize, iconAt(testing.allocator, &wide, 0));
}

test "#1024: fit keeps the proportion, the longer side at the limit, never under 1" {
    try testing.expectEqual(@as(u32, 10), fit(100, 50, 10).w);
    try testing.expectEqual(@as(u32, 5), fit(100, 50, 10).h);
    try testing.expectEqual(@as(u32, 1), fit(1000, 1, 10).h);
    try testing.expectEqual(@as(u32, 3), fit(3, 2, 10).w); // fits: its own
}

test "#1024: a checkerboard shrunk averages in linear light; transparency stays premultiplied" {
    var px: [16]u32 = undefined;
    for (&px, 0..) |*p, i| p.* = if ((i / 4 + i % 4) % 2 == 0) 0xff000000 else 0xffffffff;
    const t = try thumbnail(testing.allocator, .{ .width = 4, .height = 4, .pixels = &px }, 1);
    defer t.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), t.width);
    // Half black, half white in linear light: sRGB 188, not 128.
    const g = (t.pixels[0] >> 8) & 0xff;
    try testing.expect(g >= 186 and g <= 189);
    // Half-transparent red, premultiplied: alpha 128, red 128.
    var red: [4]u32 = @splat(0x80800000);
    const r = try thumbnail(testing.allocator, .{ .width = 2, .height = 2, .pixels = &red }, 1);
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0x80), r.pixels[0] >> 24);
    try testing.expect(((r.pixels[0] >> 16) & 0xff) <= 0x80);
}

test "#1024: an image that fits is copied; sizes of 0 refused; a huge limit copies; out of memory leaks nothing" {
    var px: [6]u32 = @splat(0xff112233);
    const img: Image = .{ .width = 3, .height = 2, .pixels = &px };
    const c = try thumbnail(testing.allocator, img, 1 << 30);
    defer c.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &px, c.pixels);
    try testing.expect(c.pixels.ptr != &px);
    try testing.expectError(error.InvalidSize, thumbnail(testing.allocator, img, 0));
    try testing.expectError(error.InvalidSize, thumbnail(testing.allocator, .{ .width = 0, .height = 2, .pixels = &.{} }, 4));
    var big: [64 * 48]u32 = @splat(0xff808080);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn go(gpa: std.mem.Allocator, b: []u32) !void {
            const t = try thumbnail(gpa, .{ .width = 64, .height = 48, .pixels = b }, 8);
            t.deinit(gpa);
        }
    }.go, .{&big});
}
