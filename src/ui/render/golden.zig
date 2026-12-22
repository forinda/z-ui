// SPDX-License-Identifier: MIT

//! Test-only: golden-image checks (`zui.testing.golden`). A test renders
//! into a Bitmap and compares it, pixel for pixel, with a reviewed PNG:
//! zui's own in `src/ui/render/testdata/golden/` (`expectMatches`), an
//! app's anywhere in its tree (`expectMatchesFile`).
//!
//! - No golden yet: the bitmap is written as `<name>.png` and the test
//!   fails once, so a person looks at the new image before committing it.
//! - Mismatch: the rendering is written next to it as `<name>.actual.png`
//!   and the difference as `<name>.diff.png` (both gitignored), and the
//!   test fails with a summary. If the new rendering is right, run the
//!   tests again with `ZUI_UPDATE_GOLDENS=1` to write it over the golden.
//!
//! Comparison is exact. The renderer is integer and strict-IEEE float
//! arithmetic, plus `@sin`/`@cos` for arcs. IEEE does not pin those down
//! to the last bit, but they have matched on Linux, Windows and macOS in
//! CI; if a platform ever differs, goldens there need a tolerance.

const std = @import("std");
const log = std.log.scoped(.render);
const Bitmap = @import("Bitmap.zig");
const png = @import("png.zig");

const testing = std.testing;

/// Where goldens live, relative to the repository root (the test runner's
/// working directory, set in build.zig).
pub const dir_path = "src/ui/render/testdata/golden";

/// Checks `b` against the golden `<name>.png` in `dir_path` (zui's own).
pub fn expectMatches(b: Bitmap, comptime name: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, dir_path, .{});
    defer dir.close(testing.io);
    return expectMatchesIn(dir, dir_path, b, name);
}

/// `expectMatches` against goldens in `dir`; `where` names it in messages.
pub fn expectMatchesIn(dir: std.Io.Dir, where: []const u8, b: Bitmap, comptime name: []const u8) !void {
    return check(dir, where, name, b, updating());
}

/// For an app's tests: checks `b` (a headless window's `bitmap()`)
/// against the PNG at `path`, relative to where the tests run (an app's
/// `zig build test` runs them in the project's folder when its build
/// sets `setCwd(b.path("."))` on the run step).
///
/// - No golden yet: it is written, its folders made, and the test fails
///   once, so someone looks at the image before committing it.
/// - Mismatch: `<name>.actual.png` (the rendering) and `<name>.diff.png`
///   (the golden dimmed, differing pixels in `diff_red`) are written
///   beside it, and the test fails naming them.
/// - Match: stale `.actual` and `.diff` images are removed.
/// - With `ZUI_UPDATE_GOLDENS=1` in the environment, a missing or
///   different golden is written over and the test passes: for accepting
///   a change on purpose; look at the diff in version control after.
///
/// Stable across machines when the frame is built as tests build it:
/// bundled fonts only (no system fonts), the software renderer, any
/// number of render threads (bit for bit the same).
pub fn expectMatchesFile(b: Bitmap, path: []const u8) !void {
    return checkFile(path, b, updating());
}

/// Checks `text` against the golden text file at `path` (a `.txt` path
/// from where the tests run, its folders made), as `expectMatchesFile`
/// checks an image: missing written and the test fails once, a mismatch
/// writes `<name>.actual.txt` beside it, a match removes that,
/// `ZUI_UPDATE_GOLDENS=1` writes it over. For a semantic tree
/// (`semantics.write`) or anything else a frame says in text.
pub fn expectTextMatchesFile(text: []const u8, path: []const u8) !void {
    return checkText(path, text, updating());
}

fn checkText(path: []const u8, text: []const u8, update: bool) !void {
    if (!std.mem.endsWith(u8, path, ".txt")) return error.NotText;
    const gpa = testing.allocator;
    const io = testing.io;
    const dir_name = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_name, .{});
    defer dir.close(io);
    const actual_path = try std.mem.concat(gpa, u8, &.{ base[0 .. base.len - ".txt".len], ".actual.txt" });
    defer gpa.free(actual_path);
    const golden = dir.readFileAlloc(io, base, gpa, .limited(max_text + 1)) catch |err| switch (err) {
        error.FileNotFound => {
            try dir.writeFile(io, .{ .sub_path = base, .data = text });
            if (update) return;
            log.warn("golden: wrote new {s}; look at it, then commit it", .{path});
            return error.GoldenWritten;
        },
        else => return err,
    };
    defer gpa.free(golden);
    if (!std.mem.eql(u8, golden, text)) {
        if (update) {
            try dir.writeFile(io, .{ .sub_path = base, .data = text });
            try remove(dir, actual_path);
            log.info("golden: updated {s}", .{path});
            return;
        }
        try dir.writeFile(io, .{ .sub_path = actual_path, .data = text });
        const at = std.mem.indexOfDiff(u8, golden, text) orelse 0;
        const line = std.mem.count(u8, golden[0..@min(at, golden.len)], "\n") + 1;
        log.warn("golden: {s} differs from line {}; the text is saved as {s}/{s}", .{ path, line, dir_name, actual_path });
        log.warn("golden: to accept it, run the tests again with {s}=1", .{update_env});
        return error.GoldenMismatch;
    }
    try remove(dir, actual_path);
}

/// The largest text golden read.
pub const max_text = 1 << 20;

/// The environment variable that turns a mismatch into an update.
pub const update_env = "ZUI_UPDATE_GOLDENS";

/// Whether `update_env` is `1` in the tests' environment.
fn updating() bool {
    const v = std.process.Environ.getAlloc(testing.environ, testing.allocator, update_env) catch return false;
    defer testing.allocator.free(v);
    return std.mem.eql(u8, v, "1");
}

/// The color a diff image marks a different pixel with.
pub const diff_red: u32 = 0xffff0000;

fn checkFile(path: []const u8, b: Bitmap, update: bool) !void {
    if (!std.mem.endsWith(u8, path, ".png")) return error.NotPng;
    const dir_name = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    var dir = try std.Io.Dir.cwd().createDirPathOpen(testing.io, dir_name, .{});
    defer dir.close(testing.io);
    return check(dir, dir_name, base[0 .. base.len - ".png".len], b, update);
}

/// The golden `<name>.png` in `dir` against `b`; `update` writes it over
/// a mismatch and passes.
fn check(dir: std.Io.Dir, where: []const u8, name: []const u8, b: Bitmap, update: bool) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    var paths: [3][]u8 = undefined;
    for (&paths, [_][]const u8{ ".png", ".actual.png", ".diff.png" }) |*p, ext| p.* = try std.mem.concat(gpa, u8, &.{ name, ext });
    defer for (paths) |p| gpa.free(p);
    const golden_path, const actual_path, const diff_path = paths;

    const golden_bytes = dir.readFileAlloc(io, golden_path, gpa, .limited(png.max_encoded_len + 1)) catch |err| switch (err) {
        error.FileNotFound => {
            try write(dir, golden_path, b);
            if (update) {
                log.info("golden: wrote new {s}/{s}", .{ where, golden_path });
                return;
            }
            log.warn("golden: wrote new {s}/{s}; look at it, then commit it", .{ where, golden_path });
            return error.GoldenWritten;
        },
        else => return err,
    };
    defer gpa.free(golden_bytes);
    const golden = try png.decode(gpa, golden_bytes);
    defer golden.deinit(gpa);

    if (diff(golden, b)) |d| {
        if (update) {
            try write(dir, golden_path, b);
            try remove(dir, actual_path);
            try remove(dir, diff_path);
            log.info("golden: updated {s}/{s}", .{ where, golden_path });
            return;
        }
        try write(dir, actual_path, b);
        if (d.count == 0) {
            try remove(dir, diff_path);
            log.warn("golden: {s} is {}×{}, rendering is {}×{}", .{ golden_path, golden.width, golden.height, b.width, b.height });
            log.warn("golden: rendering saved as {s}/{s}", .{ where, actual_path });
        } else {
            const marked = try diffImage(gpa, golden, b);
            defer gpa.free(marked.pixels);
            try write(dir, diff_path, marked);
            log.warn("golden: {s}: {} pixels differ, first at ({}, {}): want 0x{x:0>8}, got 0x{x:0>8}", .{ golden_path, d.count, d.x, d.y, d.want, d.got });
            log.warn("golden: rendering saved as {s}/{s}, the difference as {s}/{s}", .{ where, actual_path, where, diff_path });
        }
        log.warn("golden: to accept it, run the tests again with {s}=1", .{update_env});
        return error.GoldenMismatch;
    }
    try remove(dir, actual_path);
    try remove(dir, diff_path);
}

fn write(dir: std.Io.Dir, path: []const u8, b: Bitmap) !void {
    const bytes = try png.encode(testing.allocator, b);
    defer testing.allocator.free(bytes);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = bytes });
}

fn remove(dir: std.Io.Dir, path: []const u8) !void {
    dir.deleteFile(testing.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// The golden at a quarter of its brightness, opaque, with the pixels
/// `b` differs in `diff_red`: where to look. Same size as both.
fn diffImage(gpa: std.mem.Allocator, golden: png.Image, b: Bitmap) !Bitmap {
    const px = try gpa.alloc(u32, golden.pixels.len);
    for (px, 0..) |*p, i| {
        const x = i % golden.width;
        const y = i / golden.width;
        const want = golden.pixels[i];
        p.* = if (want != b.pixels[y * b.stride + x]) diff_red else 0xff000000 | ((want >> 2) & 0x003f3f3f);
    }
    return .{ .pixels = px, .width = @intCast(golden.width), .height = @intCast(golden.height), .stride = golden.width };
}

const Diff = struct { count: usize, x: usize, y: usize, want: u32, got: u32 };

/// How `b` differs from `golden`; null if identical. A size mismatch is
/// a Diff with count 0.
fn diff(golden: png.Image, b: Bitmap) ?Diff {
    if (golden.width != b.width or golden.height != b.height) return .{ .count = 0, .x = 0, .y = 0, .want = 0, .got = 0 };
    var d: ?Diff = null;
    for (0..golden.height) |y| for (0..golden.width) |x| {
        const want = golden.pixels[y * golden.width + x];
        const got = b.pixels[y * b.stride + x];
        if (want == got) continue;
        if (d) |*found| found.count += 1 else d = .{ .count = 1, .x = x, .y = y, .want = want, .got = got };
    };
    return d;
}

fn solid(px: []u32, w: i32, h: i32, p: u32) Bitmap {
    @memset(px, p);
    return .{ .pixels = px, .width = w, .height = h, .stride = @intCast(w) };
}

fn exists(dir: std.Io.Dir, path: []const u8) bool {
    dir.access(testing.io, path, .{}) catch return false;
    return true;
}

test "a missing golden is written and the test fails once" {
    testing.log_level = .err; // its warnings are expected (#606)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var px: [4]u32 = undefined;
    const b = solid(&px, 2, 2, 0xff336699);
    try testing.expectError(error.GoldenWritten, expectMatchesIn(tmp.dir, "tmp", b, "new"));
    try expectMatchesIn(tmp.dir, "tmp", b, "new");
}

test "a matching rendering passes and leaves no .actual file" {
    testing.log_level = .err; // its warnings are expected (#606)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var px: [4]u32 = undefined;
    const b = solid(&px, 2, 2, 0xff336699);
    try testing.expectError(error.GoldenWritten, expectMatchesIn(tmp.dir, "tmp", b, "same"));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "same.actual.png", .data = "stale" });
    try expectMatchesIn(tmp.dir, "tmp", b, "same");
    try testing.expect(!exists(tmp.dir, "same.actual.png"));
}

test "a different pixel fails and writes the actual rendering" {
    testing.log_level = .err; // its warnings are expected (#606)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var px: [4]u32 = undefined;
    var b = solid(&px, 2, 2, 0xff336699);
    try testing.expectError(error.GoldenWritten, expectMatchesIn(tmp.dir, "tmp", b, "diff"));
    px[3] = 0xff336698;
    try testing.expectError(error.GoldenMismatch, expectMatchesIn(tmp.dir, "tmp", b, "diff"));
    const actual = try tmp.dir.readFileAlloc(testing.io, "diff.actual.png", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(actual);
    const img = try png.decode(testing.allocator, actual);
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &px, img.pixels);
    b.width = 1; // and a different size is a mismatch too
    try testing.expectError(error.GoldenMismatch, expectMatchesIn(tmp.dir, "tmp", b, "diff"));
}

/// A path in a test's own temporary folder, as tests run from the
/// repository root (`.zig-cache/tmp/<sub>/<rest>`).
fn tmpPath(buf: []u8, tmp: testing.TmpDir, rest: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, rest }) catch unreachable;
}

test "an app's golden by path: a missing one is written, its folders made, and the test fails once" {
    testing.log_level = .err; // its warnings are expected (#606)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var px: [4]u32 = undefined;
    const b = solid(&px, 2, 2, 0xff336699);
    var buf: [256]u8 = undefined;
    const path = tmpPath(&buf, tmp, "goldens/main/window.png");
    try testing.expectError(error.GoldenWritten, checkFile(path, b, false));
    try checkFile(path, b, false);
    try testing.expect(exists(tmp.dir, "goldens/main/window.png"));
}

test "an app's golden: a mismatch writes the actual image and a diff beside it, the different pixels in red" {
    testing.log_level = .err; // its warnings are expected (#606)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var px: [4]u32 = undefined;
    const b = solid(&px, 2, 2, 0xff336699);
    var buf: [256]u8 = undefined;
    const path = tmpPath(&buf, tmp, "window.png");
    try testing.expectError(error.GoldenWritten, checkFile(path, b, false));
    px[1] = 0xff000000;
    try testing.expectError(error.GoldenMismatch, checkFile(path, b, false));
    const gpa = testing.allocator;
    const actual = try tmp.dir.readFileAlloc(testing.io, "window.actual.png", gpa, .limited(1 << 20));
    defer gpa.free(actual);
    const a = try png.decode(gpa, actual);
    defer a.deinit(gpa);
    try testing.expectEqualSlices(u32, &px, a.pixels);
    const diff_bytes = try tmp.dir.readFileAlloc(testing.io, "window.diff.png", gpa, .limited(1 << 20));
    defer gpa.free(diff_bytes);
    const d = try png.decode(gpa, diff_bytes);
    defer d.deinit(gpa);
    try testing.expectEqual(diff_red, d.pixels[1]);
    try testing.expect(d.pixels[0] != diff_red and d.pixels[0] != 0xff336699); // the same pixels, dimmed
    // Fixed: both go.
    px[1] = 0xff336699;
    try checkFile(path, b, false);
    try testing.expect(!exists(tmp.dir, "window.actual.png"));
    try testing.expect(!exists(tmp.dir, "window.diff.png"));
}

test "updating goldens: a mismatch is written over and passes; a missing one is written and passes" {
    testing.log_level = .err; // its warnings are expected (#606)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var px: [4]u32 = undefined;
    const b = solid(&px, 2, 2, 0xff336699);
    var buf: [256]u8 = undefined;
    const path = tmpPath(&buf, tmp, "new/window.png");
    try checkFile(path, b, true);
    px[0] = 0xff000000;
    try checkFile(path, b, true);
    try checkFile(path, b, false); // what was written is the new rendering
    try testing.expect(!exists(tmp.dir, "new/window.actual.png"));
}

test "an app's golden must be a .png path" {
    var px: [4]u32 = undefined;
    const b = solid(&px, 2, 2, 0xff336699);
    try testing.expectError(error.NotPng, checkFile("window.bmp", b, false));
}

test "a text golden: a missing one is written and fails once, a match passes, a change fails and writes the actual text" {
    testing.log_level = .err; // its warnings are expected (#606)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = tmpPath(&buf, tmp, "trees/hello.tree.txt");
    try testing.expectError(error.GoldenWritten, checkText(path, "button \"Click me\"\n", false));
    try checkText(path, "button \"Click me\"\n", false);
    try testing.expectError(error.GoldenMismatch, checkText(path, "button \"Press\"\n", false));
    const actual = try tmp.dir.readFileAlloc(testing.io, "trees/hello.tree.actual.txt", testing.allocator, .limited(1 << 10));
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings("button \"Press\"\n", actual);
    try checkText(path, "button \"Press\"\n", true); // updating writes it over
    try checkText(path, "button \"Press\"\n", false);
    try testing.expect(!exists(tmp.dir, "trees/hello.tree.actual.txt"));
}
