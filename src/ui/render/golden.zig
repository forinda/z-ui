// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Test-only: golden-image checks. A test renders into a Bitmap and
//! compares it, pixel for pixel, with a reviewed PNG in
//! `src/ui/render/testdata/golden/`.
//!
//! - No golden yet: the bitmap is written as `<name>.png` and the test
//!   fails once, so a person looks at the new image before committing it.
//! - Mismatch: the rendering is written next to it as `<name>.actual.png`
//!   (gitignored) and the test fails with a summary of the difference.
//!   Open both to compare; if the new one is right, delete the golden and
//!   rerun to accept it.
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

/// Checks `b` against the golden `<name>.png` in `dir_path`.
pub fn expectMatches(b: Bitmap, comptime name: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, dir_path, .{});
    defer dir.close(testing.io);
    return expectMatchesIn(dir, dir_path, b, name);
}

/// `expectMatches` against goldens in `dir`; `where` names it in messages.
pub fn expectMatchesIn(dir: std.Io.Dir, where: []const u8, b: Bitmap, comptime name: []const u8) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    const golden_path = name ++ ".png";
    const actual_path = name ++ ".actual.png";

    const golden_bytes = dir.readFileAlloc(io, golden_path, gpa, .limited(png.max_encoded_len + 1)) catch |err| switch (err) {
        error.FileNotFound => {
            const bytes = try png.encode(gpa, b);
            defer gpa.free(bytes);
            try dir.writeFile(io, .{ .sub_path = golden_path, .data = bytes });
            log.warn("golden: wrote new {s}/{s}; look at it, then commit it", .{ where, golden_path });
            return error.GoldenWritten;
        },
        else => return err,
    };
    defer gpa.free(golden_bytes);
    const golden = try png.decode(gpa, golden_bytes);
    defer golden.deinit(gpa);

    if (diff(golden, b)) |d| {
        const bytes = try png.encode(gpa, b);
        defer gpa.free(bytes);
        try dir.writeFile(io, .{ .sub_path = actual_path, .data = bytes });
        if (d.count == 0) {
            log.warn("golden: {s} is {}×{}, rendering is {}×{}", .{ golden_path, golden.width, golden.height, b.width, b.height });
        } else {
            log.warn("golden: {s}: {} pixels differ, first at ({}, {}): want 0x{x:0>8}, got 0x{x:0>8}", .{ golden_path, d.count, d.x, d.y, d.want, d.got });
        }
        log.warn("golden: rendering saved as {s}/{s}", .{ where, actual_path });
        return error.GoldenMismatch;
    }
    dir.deleteFile(io, actual_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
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
