// SPDX-License-Identifier: MIT

//! JPEG XL decoding (#974): ISO/IEC 18181-1 codestreams, bare (FF 0A) or
//! in the 18181-2 container (`JXL ` and `ftyp` boxes, the codestream in
//! a `jxlc` box or `jxlp` pieces; a `jbrd` box's JPEG is decoded as the
//! image the codestream holds), to premultiplied sRGB pixels.
//!
//! Untrusted input: every count and size checked against the bytes and
//! `Options.max_pixels` before pixels are taken; everything a decode
//! allocates comes out of one budget (`Options.max_bytes`), past it
//! `TooLarge`; malformed input is an error, never a panic.
//!
//! Written from J40 (Kang Seonghoon's public-domain decoder,
//! https://github.com/lifthrasiir/j40), read as a reference to the spec,
//! checked against libjxl's decodes (ffmpeg's `libjxl`).
// ponytail: one regular frame: lossless Modular (8 to 16 bits, sRGB or
// grey) or VarDCT in XYB to 8-bit sRGB; the rest `Unsupported`: lossy
// Modular, ICC profiles applied, animation, blending, Brotli boxes
// (`brob`). The whole frame is held in floats while it's restored.
// Lossless files from libjxl's effort 9 (trees on properties 2-8 and
// 14, large palettes) don't decode yet: their samples go wrong a few
// pixels in and the stream runs out (`Malformed`); efforts up to 7 do.

const std = @import("std");
const png = @import("../png.zig");
const jpeg = @import("../jpeg.zig");
const bits = @import("bits.zig");
const headers = @import("headers.zig");
const entropy = @import("entropy.zig");
const frame = @import("frame.zig");

pub const Error = error{ Malformed, Unsupported, TooLarge } || std.mem.Allocator.Error;

pub const Image = png.Image;

pub const Options = struct {
    /// The most pixels an image may have (64 Mi: 8192 × 8192).
    max_pixels: u64 = 1 << 26,
    /// The most a decode may allocate along the way, in bytes.
    max_bytes: usize = 1 << 30,
};

const container_signature = "\x00\x00\x00\x0cJXL \x0d\x0a\x87\x0a";

/// Whether `bytes` start as JPEG XL does: a bare codestream (FF 0A) or
/// the container's signature box.
pub fn isJxl(bytes: []const u8) bool {
    if (bytes.len >= 2 and bytes[0] == 0xff and bytes[1] == 0x0a) return true;
    return std.mem.startsWith(u8, bytes, container_signature);
}

/// The codestream: `bytes` themselves when bare or in one `jxlc`, else
/// the `jxlp` pieces joined in `arena`.
fn codestream(arena: std.mem.Allocator, bytes: []const u8) Error![]const u8 {
    if (bytes.len >= 2 and bytes[0] == 0xff and bytes[1] == 0x0a) return bytes;
    if (!std.mem.startsWith(u8, bytes, container_signature)) return error.Malformed;
    var at: usize = container_signature.len;
    var pieces: std.ArrayList(u8) = .empty;
    var whole: ?[]const u8 = null;
    var seen_ftyp = false;
    var last_piece = false;
    while (at < bytes.len) {
        if (bytes.len - at < 8) return error.Malformed;
        const size32 = std.mem.readInt(u32, bytes[at..][0..4], .big);
        const ty = bytes[at + 4 ..][0..4];
        var head: usize = 8;
        var size: u64 = size32;
        if (size32 == 1) {
            if (bytes.len - at < 16) return error.Malformed;
            size = std.mem.readInt(u64, bytes[at + 8 ..][0..8], .big);
            head = 16;
        } else if (size32 == 0) size = bytes.len - at;
        if (size < head or size > bytes.len - at) return error.Malformed;
        const body = bytes[at + head .. at + @as(usize, @intCast(size))];
        if (!seen_ftyp) {
            if (!std.mem.eql(u8, ty, "ftyp") or body.len < 8 or !std.mem.eql(u8, body[0..4], "jxl ")) return error.Malformed;
            seen_ftyp = true;
        } else if (std.mem.eql(u8, ty, "jxlc")) {
            if (whole != null or pieces.items.len != 0) return error.Malformed;
            whole = body;
        } else if (std.mem.eql(u8, ty, "jxlp")) {
            if (whole != null or last_piece or body.len < 4) return error.Malformed;
            if (body[0] & 0x80 != 0) last_piece = true;
            try pieces.appendSlice(arena, body[4..]);
        } else if (std.mem.eql(u8, ty, "brob")) {
            if (body.len >= 4 and std.mem.startsWith(u8, body[0..4], "jxl")) return error.Unsupported;
        }
        at += @intCast(size);
    }
    if (whole) |w| return w;
    if (pieces.items.len == 0) return error.Malformed;
    return pieces.items;
}

/// The ICC profile's encoded stream (§E.4), read to be stepped over:
/// zui takes the colour encoding's own values for now.
fn skipIcc(arena: std.mem.Allocator, r: *bits.Reader) (Error || bits.Error)!void {
    const enc = try r.u64v();
    const spec = try entropy.Spec.read(arena, r, 41, true);
    var code: entropy.Code = .init(&spec);
    var index: u64 = 0;
    // The output size, a varint.
    var out: u64 = 0;
    var shift: u6 = 0;
    while (true) {
        if (index >= enc) return error.Malformed;
        index += 1;
        const b = try code.read(arena, r, 0, 0);
        out |= @as(u64, b & 0x7f) << shift;
        if (b < 128) break;
        if (shift >= 56) return error.Malformed;
        shift += 7;
    }
    if (out > 1 << 20 or out < enc / 21) return error.Malformed;
    var prev: u32 = 0;
    var pprev: u32 = 0;
    var byte: u32 = 0;
    while (index < enc) : (index += 1) {
        pprev = prev;
        prev = byte;
        var ctx: u32 = 0;
        if (index > 128) {
            if (prev < 16) ctx = if (prev < 2) prev + 3 else 5 else if (prev > 240) ctx = 6 + @as(u32, @intFromBool(prev == 255)) else if ((prev | 32) >= 97 and (prev | 32) <= 122) ctx = 1 else if (prev == 44 or prev == 46 or (prev >= 48 and prev < 58)) ctx = 2 else ctx = 8;
            if (pprev < 16) ctx += 16 else if (pprev > 240) ctx += 24 else if ((pprev | 32) >= 97 and (pprev | 32) <= 122) {} else if (pprev == 44 or pprev == 46 or (pprev >= 48 and pprev < 58)) ctx += 8 else ctx += 32;
        }
        byte = try code.read(arena, r, ctx, 0);
    }
    try code.finish(r);
}

/// An allocator charging every byte to a budget; past it, OutOfMemory
/// with `over` set (so the decode says `TooLarge`).
const Budget = struct {
    backing: std.mem.Allocator,
    left: usize,
    over: bool = false,

    fn allocator(b: *Budget) std.mem.Allocator {
        return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn take(b: *Budget, n: usize) bool {
        if (n > b.left) {
            b.over = true;
            return false;
        }
        b.left -= n;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        if (!b.take(len)) return null;
        const p = b.backing.rawAlloc(len, a, ra) orelse {
            b.left += len;
            return null;
        };
        return p;
    }

    fn resize(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new: usize, ra: usize) bool {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        if (new > mem.len and !b.take(new - mem.len)) return false;
        if (!b.backing.rawResize(mem, a, new, ra)) {
            if (new > mem.len) b.left += new - mem.len;
            return false;
        }
        if (new < mem.len) b.left += mem.len - new;
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new: usize, ra: usize) ?[*]u8 {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        if (new > mem.len and !b.take(new - mem.len)) return null;
        const p = b.backing.rawRemap(mem, a, new, ra) orelse {
            if (new > mem.len) b.left += new - mem.len;
            return null;
        };
        if (new < mem.len) b.left += mem.len - new;
        return p;
    }

    fn free(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, ra: usize) void {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        b.backing.rawFree(mem, a, ra);
        b.left += mem.len;
    }
};

/// Decodes a JPEG XL file's first frame.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    var budget: Budget = .{ .backing = gpa, .left = opts.max_bytes };
    var arena_state: std.heap.ArenaAllocator = .init(budget.allocator());
    defer arena_state.deinit();
    const img = decodeIn(gpa, arena_state.allocator(), &budget, bytes, opts) catch |err| switch (err) {
        error.OutOfMemory => return if (budget.over) error.TooLarge else error.OutOfMemory,
        error.Truncated => return error.Malformed,
        else => |e| return e,
    };
    return img;
}

fn decodeIn(gpa: std.mem.Allocator, arena: std.mem.Allocator, budget: *Budget, bytes: []const u8, opts: Options) (Error || bits.Error)!Image {
    const cs = try codestream(arena, bytes);
    var r: bits.Reader = .init(cs);
    try headers.signature(&r);
    const m = try headers.metadata(arena, &r);
    if (@as(u64, m.width) * m.height > opts.max_pixels) return error.TooLarge;
    if (m.colour.want_icc) try skipIcc(arena, &r);
    // Grey with sRGB's transfer, unless an ICC profile (skipped, not
    // applied) says otherwise.
    const srgb_grey = m.colour.space == .grey and !m.colour.want_icc and m.colour.transfer == .srgb and m.colour.gamma == 0;
    if (!m.colour.isSrgb() and !srgb_grey) return error.Unsupported;
    if (m.depth.float() or m.depth.bits > 16) return error.Unsupported;
    // ponytail: an XYB image's own ICC profile, or grey XYB, not mapped.
    if (m.xyb and (m.colour.want_icc or m.colour.space == .grey)) return error.Unsupported;
    const h = try frame.header(arena, &r, &m);
    if (h.type != .regular or !h.full_frame or h.x0 != 0 or h.y0 != 0 or h.width != m.width or h.height != m.height) return error.Unsupported;
    const d = try frame.decode(arena, &r, h, &m);
    // The pixels handed back and the copy a turn makes, from `gpa`
    // beside the arena still held: charged to the budget too.
    if (!budget.take(2 * @as(usize, m.width) * m.height * 4)) return error.OutOfMemory;
    var img = try toPixels(gpa, d, &m);
    errdefer img.deinit(gpa);
    return jpeg.reorient(gpa, img, m.orientation) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Malformed,
    };
}

fn toPixels(gpa: std.mem.Allocator, d: frame.Decoded, m: *const headers.Metadata) Error!Image {
    const n = @as(usize, m.width) * m.height;
    const grey = m.colour.space == .grey and d.colour == null;
    const colours: usize = if (d.colour != null) 0 else if (grey) 1 else 3;
    if (d.channels.len < colours + m.extra.len) return error.Malformed;
    for (d.channels) |c| if (c.w != m.width or c.h != m.height) return error.Malformed;
    const alpha = m.alpha();
    const pixels = try gpa.alloc(u32, n);
    errdefer gpa.free(pixels);
    const max: i64 = (@as(i64, 1) << m.depth.bits) - 1;
    const amax: i64 = if (alpha) |a| (@as(i64, 1) << m.extra[a].depth.bits) - 1 else 1;
    const to8 = struct {
        fn f(v: i32, mx: i64) u32 {
            const c = std.math.clamp(@as(i64, v), 0, mx);
            return @intCast(@divTrunc(c * 255 + @divTrunc(mx, 2), mx));
        }
    }.f;
    const f8 = struct {
        fn f(v: f32) u32 {
            return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
        }
    }.f;
    for (pixels, 0..) |*p, i| {
        var r: u32 = undefined;
        var g: u32 = undefined;
        var b: u32 = undefined;
        if (d.colour) |cp| {
            r = f8(cp[0][i]);
            g = f8(cp[1][i]);
            b = f8(cp[2][i]);
        } else {
            r = to8(d.channels[0].data[i], max);
            g = if (grey) r else to8(d.channels[1].data[i], max);
            b = if (grey) r else to8(d.channels[2].data[i], max);
        }
        const a: u32 = if (alpha) |ai| to8(d.channels[colours + ai].data[i], amax) else 255;
        const premul = alpha != null and !m.extra[alpha.?].alpha_associated;
        const mul = struct {
            fn f(c: u32, al: u32) u32 {
                return (c * al + 127) / 255;
            }
        }.f;
        if (premul) {
            p.* = a << 24 | mul(r, a) << 16 | mul(g, a) << 8 | mul(b, a);
        } else {
            p.* = a << 24 | @min(r, a) << 16 | @min(g, a) << 8 | @min(b, a);
        }
    }
    return .{ .width = m.width, .height = m.height, .pixels = pixels };
}

const testing = std.testing;

test "jxl: signatures" {
    try testing.expect(isJxl("\xff\x0a\x00"));
    try testing.expect(isJxl(container_signature ++ "\x00\x00\x00\x14ftyp"));
    try testing.expect(!isJxl("\xff\xd8\xff"));
    try testing.expect(!isJxl("\xff"));
}

fn expectDecodes(comptime name: []const u8) !void {
    const gpa = testing.allocator;
    const img = try decode(gpa, @embedFile("../testdata/jxl/" ++ name ++ ".jxl"), .{});
    defer img.deinit(gpa);
    const want = @embedFile("../testdata/jxl/" ++ name ++ ".rgba");
    try testing.expectEqual(want.len, img.pixels.len * 4);
    for (img.pixels, 0..) |p, i| {
        const s = want[i * 4 ..][0..4];
        const a: u32 = s[3];
        const m = struct {
            fn f(c: u8, al: u32) u32 {
                return (@as(u32, c) * al + 127) / 255;
            }
        }.f;
        const expect = a << 24 | m(s[0], a) << 16 | m(s[1], a) << 8 | m(s[2], a);
        if (p != expect) {
            std.debug.print("{s}: pixel {d} ({d}, {d}): got {x:0>8}, libjxl {x:0>8}\n", .{ name, i, i % img.width, i / img.width, p, expect });
            return error.TestUnexpectedResult;
        }
    }
}

/// Decodes `name`.jxl and compares it with libjxl's decode (`name`.png):
/// each channel within `max` levels, their mean within `mean` (VarDCT is
/// floating point: libjxl's float steps round differently).
fn expectNear(comptime name: []const u8, max: u32, mean: f64) !void {
    const gpa = testing.allocator;
    const img = try decode(gpa, @embedFile("../testdata/jxl/" ++ name ++ ".jxl"), .{});
    defer img.deinit(gpa);
    const want = try png.decode(gpa, @embedFile("../testdata/jxl/" ++ name ++ ".png"), .{});
    defer want.deinit(gpa);
    try testing.expectEqual(want.width, img.width);
    try testing.expectEqual(want.height, img.height);
    var worst: u32 = 0;
    var sum: u64 = 0;
    for (img.pixels, want.pixels) |p, q| for (0..4) |k| {
        const sh: u5 = @intCast(k * 8);
        const d: u32 = @abs(@as(i32, @intCast(p >> sh & 0xff)) - @as(i32, @intCast(q >> sh & 0xff)));
        worst = @max(worst, d);
        sum += d;
    };
    const avg = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(img.pixels.len * 4));
    if (worst > max or avg > mean) {
        std.debug.print("{s}: worst {d}, mean {d:.3}\n", .{ name, worst, avg });
        return error.TestUnexpectedResult;
    }
}

test "jxl: VarDCT images decode within a level of libjxl" {
    try expectNear("lossy_small_d1", 1, 0.25);
    try expectNear("lossy_small_d3", 1, 0.25);
    try expectNear("lossy_smooth_d3", 1, 0.25);
    try expectNear("lossy_big_d1", 1, 0.25);
    try expectNear("lossy_two_groups", 1, 0.25);
    try expectNear("lossy_cfl", 1, 0.25);
}

test "jxl: lossless Modular images decode as libjxl does" {
    try expectDecodes("lossless_rgb");
    try expectDecodes("lossless_rgba");
    try expectDecodes("lossless_grey");
    try expectDecodes("lossless_big");
}

fn box(out: *std.ArrayList(u8), ty: *const [4]u8, body: []const u8) !void {
    var head: [8]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], @intCast(body.len + 8), .big);
    head[4..8].* = ty.*;
    try out.appendSlice(testing.allocator, &head);
    try out.appendSlice(testing.allocator, body);
}

test "jxl: the container: one jxlc box, or jxlp pieces, with other boxes beside" {
    const gpa = testing.allocator;
    const cs = @embedFile("../testdata/jxl/lossless_rgb.jxl");
    const bare = try decode(gpa, cs, .{});
    defer bare.deinit(gpa);
    const ftyp = "jxl \x00\x00\x00\x00jxl ";
    var one: std.ArrayList(u8) = .empty;
    defer one.deinit(gpa);
    try one.appendSlice(gpa, container_signature);
    try box(&one, "ftyp", ftyp);
    try box(&one, "Exif", "\x00\x00\x00\x00MM");
    try box(&one, "jxlc", cs);
    const a = try decode(gpa, one.items, .{});
    defer a.deinit(gpa);
    try testing.expectEqualSlices(u32, bare.pixels, a.pixels);
    var parts: std.ArrayList(u8) = .empty;
    defer parts.deinit(gpa);
    try parts.appendSlice(gpa, container_signature);
    try box(&parts, "ftyp", ftyp);
    var p0: [104]u8 = undefined;
    @memcpy(p0[0..4], "\x00\x00\x00\x00");
    @memcpy(p0[4..], cs[0..100]);
    try box(&parts, "jxlp", &p0);
    var p1: std.ArrayList(u8) = .empty;
    defer p1.deinit(gpa);
    try p1.appendSlice(gpa, "\x80\x00\x00\x01");
    try p1.appendSlice(gpa, cs[100..]);
    try box(&parts, "jxlp", p1.items);
    const b = try decode(gpa, parts.items, .{});
    defer b.deinit(gpa);
    try testing.expectEqualSlices(u32, bare.pixels, b.pixels);
    // A box past the end, no ftyp, a jxlc after jxlp: refused.
    try testing.expectError(error.Malformed, decode(gpa, one.items[0 .. one.items.len - 1], .{}));
    try testing.expectError(error.Malformed, decode(gpa, container_signature ++ "\x00\x00\x00\x08jxlc", .{}));
}

test "jxl: every prefix and byte flips are an error or an image, never a panic; a budget is TooLarge" {
    const gpa = testing.allocator;
    const opts: Options = .{ .max_bytes = 64 << 20 };
    inline for (.{ "lossless_rgb", "lossless_rgba", "lossless_grey", "lossy_small_d3" }) |name| {
        const file = @embedFile("../testdata/jxl/" ++ name ++ ".jxl");
        for (0..file.len) |n| {
            if (decode(gpa, file[0..n], opts)) |img| img.deinit(gpa) else |_| {}
        }
        var buf: [file.len]u8 = file.*;
        for (0..file.len) |i| {
            for ([_]u8{ 0x01, 0x10, 0x80, 0xff }) |x| {
                buf[i] ^= x;
                if (decode(gpa, &buf, opts)) |img| img.deinit(gpa) else |_| {}
                buf[i] ^= x;
            }
        }
    }
    try testing.expectError(error.TooLarge, decode(gpa, @embedFile("../testdata/jxl/lossless_big.jxl"), .{ .max_bytes = 4096 }));
    try testing.expectError(error.TooLarge, decode(gpa, @embedFile("../testdata/jxl/lossless_big.jxl"), .{ .max_pixels = 1000 }));
    const two = @embedFile("../testdata/jxl/lossy_two_groups.jxl");
    for (0..two.len) |n| {
        if (decode(gpa, two[0..n], opts)) |img| img.deinit(gpa) else |_| {}
    }
    try testing.expectError(error.TooLarge, decode(gpa, @embedFile("../testdata/jxl/lossy_big_d1.jxl"), .{ .max_bytes = 1 << 20 }));
    try testing.expectError(error.TooLarge, decode(gpa, @embedFile("../testdata/jxl/lossy_big_d1.jxl"), .{ .max_pixels = 1000 }));
}

test "jxl: out of memory at any allocation leaks nothing" {
    inline for (.{ "lossless_rgba", "lossy_small_d3" }) |name| {
        const file = @embedFile("../testdata/jxl/" ++ name ++ ".jxl");
        var i: usize = 0;
        while (true) : (i += 1) {
            var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
            if (decode(fa.allocator(), file, .{})) |img| {
                img.deinit(fa.allocator());
                break;
            } else |err| try testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test {
    _ = bits;
    _ = headers;
    _ = entropy;
    _ = @import("modular.zig");
    _ = frame;
    _ = @import("vardct.zig");
    _ = @import("dct.zig");
    _ = @import("filters.zig");
}
