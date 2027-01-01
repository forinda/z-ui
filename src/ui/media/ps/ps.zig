// SPDX-License-Identifier: MIT

//! `zui.media.ps` (#978): PostScript and EPS. An EPS's embedded preview
//! first (EPSF 3.0, Adobe Technical Note 5002: the DOS EPS binary header's
//! TIFF section, an EPSI preview in comments), else the program run by
//! `interp.zig`, a Level 2 interpreter, onto a page as the PDF reader's
//! items; its size from the Document Structuring Conventions' bounding
//! box (Adobe Technical Note 5001), else US Letter.
//!
//! Untrusted input: the DOS header's sections inside the file; an EPSI
//! preview's size held to the caller's pixel cap and its rows to the
//! lines there (missing ones white); the interpreter's own limits.
//!
//! ponytail: the WMF preview isn't read (the program is run instead); a
//! program's pages after its first aren't run; the bounding box read from
//! the comments, `setpagedevice` never resizing the page.

const std = @import("std");
const interp = @import("interp.zig");
const content = @import("../pdf/content.zig");
const png = @import("../png.zig");

pub const Interp = interp.Interp;
pub const Limits = interp.Limits;

pub const Error = error{ Malformed, TooLarge, OutOfMemory };

/// What `sniff` finds.
pub const Kind = enum { eps, postscript };

const dos_magic = "\xc5\xd0\xd3\xc6";

/// PostScript by its signature: a DOS EPS header, `%!PS-Adobe-n.n EPSF-`
/// (an EPS), else `%!` (after a ^D some drivers put first).
pub fn sniff(bytes: []const u8) ?Kind {
    if (std.mem.startsWith(u8, bytes, dos_magic)) return .eps;
    const b = if (std.mem.startsWith(u8, bytes, "\x04")) bytes[1..] else bytes;
    if (!std.mem.startsWith(u8, b, "%!")) return null;
    const line = b[0 .. std.mem.indexOfAny(u8, b, "\r\n") orelse b.len];
    if (std.mem.startsWith(u8, line, "%!PS-Adobe-") and std.mem.indexOf(u8, line, " EPSF-") != null) return .eps;
    // A bare `%!` line counts only when a PostScript one: not a shell's `#!` or text.
    if (line.len == 2 or std.mem.startsWith(u8, line, "%!PS")) return .postscript;
    return null;
}

/// An EPS's parts: its program, and a TIFF preview if it has one.
pub const Parts = struct { program: []const u8, tiff: ?[]const u8 = null };

/// The DOS EPS header's sections (else the whole file is the program).
pub fn parts(bytes: []const u8) Error!Parts {
    if (!std.mem.startsWith(u8, bytes, dos_magic)) return .{ .program = bytes };
    if (bytes.len < 30) return error.Malformed;
    const at = struct {
        fn get(b: []const u8, i: usize) u32 {
            return std.mem.readInt(u32, b[i..][0..4], .little);
        }
    }.get;
    const section = struct {
        fn of(b: []const u8, off: u32, len: u32) ?[]const u8 {
            if (len == 0) return null;
            if (off > b.len or len > b.len - off) return null;
            return b[off..][0..len];
        }
    }.of;
    const program = section(bytes, at(bytes, 4), at(bytes, 8)) orelse return error.Malformed;
    return .{ .program = program, .tiff = section(bytes, at(bytes, 20), at(bytes, 24)) };
}

/// The page box (x0, y0, x1, y1, points): `%%HiResBoundingBox`, else
/// `%%BoundingBox` (the last one given, `(atend)` passed over), in the
/// header or trailer; none, US Letter.
pub fn box(program: []const u8) [4]f32 {
    for ([_][]const u8{ "%%HiResBoundingBox:", "%%BoundingBox:" }) |key| {
        var best: ?[4]f32 = null;
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, program, i, key)) |k| {
            i = k + key.len;
            if (k != 0 and program[k - 1] != '\n' and program[k - 1] != '\r') continue;
            const line = program[i .. std.mem.indexOfAnyPos(u8, program, i, "\r\n") orelse program.len];
            var tk = std.mem.tokenizeAny(u8, line, " \t");
            var v: [4]f32 = undefined;
            var ok = true;
            for (&v) |*x| {
                const t = tk.next() orelse {
                    ok = false;
                    break;
                };
                x.* = std.fmt.parseFloat(f32, t) catch {
                    ok = false;
                    break;
                };
                if (!std.math.isFinite(x.*) or @abs(x.*) > 1e6) ok = false;
            }
            if (ok and v[2] > v[0] and v[3] > v[1]) best = v;
        }
        if (best) |b| return b;
    }
    return .{ 0, 0, 612, 792 };
}

/// An EPSI preview (`%%BeginPreview: width height depth lines`, hex rows
/// in comments, top first, 0 white): premultiplied pixels; null if none.
pub fn epsiPreview(gpa: std.mem.Allocator, program: []const u8, max_pixels: u64) Error!?png.Image {
    const key = "%%BeginPreview:";
    const k = std.mem.indexOf(u8, program, key) orelse return null;
    var at = k + key.len;
    const line_end = std.mem.indexOfAnyPos(u8, program, at, "\r\n") orelse return error.Malformed;
    var tk = std.mem.tokenizeAny(u8, program[at..line_end], " \t");
    var v: [3]u32 = undefined;
    for (&v) |*x| x.* = std.fmt.parseInt(u32, tk.next() orelse return error.Malformed, 10) catch return error.Malformed;
    const w = v[0];
    const h = v[1];
    const depth = v[2];
    if (w == 0 or h == 0 or (depth != 1 and depth != 2 and depth != 4 and depth != 8)) return error.Malformed;
    if (@as(u64, w) * h > max_pixels) return error.TooLarge;
    const row = (@as(usize, w) * depth + 7) / 8;
    const bytes = try gpa.alloc(u8, row * h);
    defer gpa.free(bytes);
    @memset(bytes, 0);
    at = line_end;
    var n: usize = 0;
    var half: ?u8 = null;
    while (at < program.len and n < bytes.len) {
        while (at < program.len and (program[at] == '\r' or program[at] == '\n')) at += 1;
        if (!std.mem.startsWith(u8, program[at..], "%")) break;
        if (std.mem.startsWith(u8, program[at..], "%%EndPreview")) break;
        const end = std.mem.indexOfAnyPos(u8, program, at, "\r\n") orelse program.len;
        for (program[at + 1 .. end]) |c| {
            const d = std.fmt.charToDigit(c, 16) catch continue;
            if (half) |hh| {
                if (n < bytes.len) bytes[n] = hh << 4 | d;
                n += 1;
                half = null;
            } else half = d;
        }
        at = end;
    }
    const px = try gpa.alloc(u32, @as(usize, w) * h);
    const maxv: u32 = (@as(u32, 1) << @intCast(depth)) - 1;
    for (0..h) |y| for (0..w) |x| {
        const bit = x * depth;
        const b = bytes[y * row + bit / 8];
        const s: u32 = (b >> @intCast(8 - depth - bit % 8)) & maxv;
        const g: u32 = 255 - s * 255 / maxv;
        px[y * w + x] = 0xff000000 | g << 16 | g << 8 | g;
    };
    return .{ .width = w, .height = h, .pixels = px };
}

/// Runs `program`'s first page into `out`: items in `a` (the page's),
/// the interpreter's own memory freed when it ends.
pub fn render(gpa: std.mem.Allocator, a: std.mem.Allocator, out: *content.Output, program: []const u8, limits: Limits) error{OutOfMemory}!void {
    var vm: std.heap.ArenaAllocator = .init(gpa);
    defer vm.deinit();
    var it = try Interp.init(vm.allocator(), a, out, program, limits);
    try it.runProgram();
}

const testing = std.testing;

test "ps (#978): sniffed by signature: EPS by its header or DOS EPS magic, PostScript by %!" {
    try testing.expectEqual(Kind.eps, sniff("%!PS-Adobe-3.0 EPSF-3.0\n").?);
    try testing.expectEqual(Kind.eps, sniff(@embedFile("../testdata/ps/dos.eps")).?);
    try testing.expectEqual(Kind.postscript, sniff("%!PS-Adobe-3.0\n%%Pages: 1").?);
    try testing.expectEqual(Kind.postscript, sniff("\x04%!\n0 0 moveto").?);
    try testing.expectEqual(@as(?Kind, null), sniff("#!/bin/sh"));
    try testing.expectEqual(@as(?Kind, null), sniff("%!hello world"));
    try testing.expectEqual(@as(?Kind, null), sniff("%PDF-1.7"));
}

test "ps: the bounding box from the comments; (atend) read from the trailer; none, US Letter" {
    try testing.expectEqual([4]f32{ 0, 0, 200, 150 }, box(@embedFile("../testdata/ps/shapes.eps")));
    try testing.expectEqual([4]f32{ 1.5, 2, 10.25, 20 }, box("%!PS\n%%BoundingBox: 1 2 10 20\n%%HiResBoundingBox: 1.5 2 10.25 20\n"));
    try testing.expectEqual([4]f32{ 5, 5, 50, 60 }, box("%!PS\n%%BoundingBox: (atend)\n%%Trailer\n%%BoundingBox: 5 5 50 60\n"));
    try testing.expectEqual([4]f32{ 0, 0, 612, 792 }, box("%!PS\n%%BoundingBox: 9 9 1 1\n"));
}

test "ps: a DOS EPS's sections, a TIFF preview among them; sections past the file malformed" {
    const file = @embedFile("../testdata/ps/dos.eps");
    const p = try parts(file);
    try testing.expectEqualSlices(u8, @embedFile("../testdata/ps/shapes.eps"), p.program);
    try testing.expect(std.mem.startsWith(u8, p.tiff.?, "II*\x00") or std.mem.startsWith(u8, p.tiff.?, "MM\x00*"));
    var bad = file[0..40].*;
    bad[8] = 0xff;
    try testing.expectError(error.Malformed, parts(&bad));
    try testing.expectError(error.Malformed, parts(file[0..20]));
}

test "ps: an EPSI preview as ps2epsi wrote it; its size past the cap TooLarge; rows that aren't there white" {
    const gpa = testing.allocator;
    const img = (try epsiPreview(gpa, @embedFile("../testdata/ps/shapes.epsi"), 1 << 20)).?;
    defer gpa.free(img.pixels);
    try testing.expectEqual(@as(u32, 200), img.width);
    try testing.expectEqual(@as(u32, 150), img.height);
    // The blue box at the bottom left (rows top first), the cream paper at the top right.
    const blue = img.pixels[(150 - 30) * 200 + 40];
    const paper = img.pixels[5 * 200 + 195];
    try testing.expect((blue & 0xff) < (paper & 0xff));
    try testing.expectError(error.TooLarge, epsiPreview(gpa, @embedFile("../testdata/ps/shapes.epsi"), 100));
    const short = (try epsiPreview(gpa, "%%BeginPreview: 4 2 1 2\n%f0\n%%EndPreview\n", 100)).?;
    defer gpa.free(short.pixels);
    try testing.expectEqualSlices(u32, &.{ 0xff000000, 0xff000000, 0xff000000, 0xff000000, 0xffffffff, 0xffffffff, 0xffffffff, 0xffffffff }, short.pixels);
    try testing.expectEqual(@as(?png.Image, null), try epsiPreview(gpa, "%!PS\n", 100));
}

test "ps: hostile DOS headers and EPSI previews: every prefix and flipped bytes never panic; out of memory leaks nothing" {
    const gpa = testing.allocator;
    const dos = @embedFile("../testdata/ps/dos.eps");
    for (0..200) |n| _ = parts(dos[0..n]) catch {};
    const epsi = @embedFile("../testdata/ps/shapes.epsi");
    var n: usize = 0;
    while (n < epsi.len) : (n += 97) if (epsiPreview(gpa, epsi[0..n], 1 << 20)) |img| {
        if (img) |i| gpa.free(i.pixels);
    } else |_| {};
    var buf: [600]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(3);
    for (0..300) |_| {
        @memcpy(&buf, epsi[0..600]);
        buf[prng.random().uintLessThan(usize, 600)] = prng.random().int(u8);
        if (epsiPreview(gpa, &buf, 1 << 20)) |img| {
            if (img) |i| gpa.free(i.pixels);
        } else |_| {}
        _ = box(&buf);
    }
    try testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator, b: []const u8) !void {
            const img = try epsiPreview(a, b, 1 << 20);
            if (img) |i| a.free(i.pixels);
        }
    }.run, .{epsi});
}
