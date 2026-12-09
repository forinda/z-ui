// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Shrunk images, kept so a large image drawn small is averaged once
//! instead of every redraw.
//!
//! The software renderer draws an image shrunk by more than 2× by
//! averaging every image pixel each target pixel covers, in linear light
//! (`software.zig`). That reads the whole image each time it's drawn.
//! This cache keeps the result: the target pixels themselves, worked out
//! by the same arithmetic, so a cached image draws bit for bit as an
//! averaged one. Not a mip chain (whose levels would only approximate
//! the average); the pixels are those of one size and one place within a
//! pixel.
//!
//! An entry is found by the image's memory (pixels, width, height) and
//! where its rect falls: its width and height and the fractions of its x
//! and y, so an image moved by whole pixels (scrolled) is still found
//! (unless the move changes the fraction's f32 bits: 4.3 + 7 isn't
//! 11.3 exactly; then it's averaged again, as the numbers differ).
//! Its pixels' hash (Wyhash, as `damage.zig` compares images) is checked
//! on every draw: an image rebuilt in the same memory is averaged again.
//! An image is averaged into the cache the second time it's drawn
//! unchanged: one that changes every frame (a video) is never kept.
//!
//! Memory is bounded: `budget` bytes of pixels, the least recently drawn
//! dropped to make room (found in one pass, sorted by age); an image
//! bigger than all of it isn't kept. At most `max_entries` records,
//! sweep or not: past it the least recently drawn half goes.
//! `sweep` (once a frame, `Ui.run`) drops entries for images the frame
//! doesn't draw. Lookups and building happen before a render's threads
//! start (`software.renderThreaded`); the threads only read.
//!
//! References: Mip-mapping and box filtering, Williams, "Pyramidal
//! Parametrics" (SIGGRAPH 1983), for what this isn't, and why: averages
//! of averages aren't the average.

const std = @import("std");
const DrawList = @import("DrawList.zig");

const ImageCache = @This();

gpa: std.mem.Allocator,
map: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
/// Bytes of pixels held, and the most held at once.
bytes: usize = 0,
budget: usize,
/// Draws found averaged in the cache, and draws averaged again.
hits: u64 = 0,
misses: u64 = 0,
/// Counts lookups (`prepare`): entries used by the current one aren't
/// dropped to make room.
stamp: u64 = 0,

/// Where an image command's rect may be for it to be cached: within
/// this many pixels of the origin, its x and y and their fractions are
/// exact as f32.
pub const max_offset: f32 = 1 << 22;

/// Finds an entry: the image's memory and its rect's size and place
/// within a pixel (the parts the averaged pixels depend on).
pub const Key = struct {
    pixels: usize,
    width: usize,
    height: usize,
    /// The rect's width and height, and the fractions of its x and y
    /// (`@bitCast`).
    w: u32,
    h: u32,
    fx: u32,
    fy: u32,
};

/// What the cache holds for one image.
pub const Entry = struct {
    /// The image's pixels' hash when they were last drawn.
    hash: u64,
    /// The averaged target pixels, `cols` × `rows`, starting at
    /// (`x0`, `y0`) from the whole pixel the rect starts in; null: seen
    /// once, not averaged into the cache yet.
    pixels: ?[]u32 = null,
    x0: i32 = 0,
    y0: i32 = 0,
    cols: usize = 0,
    rows: usize = 0,
    /// The last lookup that used it.
    stamp: u64,
    /// Drawn in the frame `sweep` looks at.
    live: bool = true,
};

/// An image command's averaged pixels, placed in the target: what a
/// render reads (several threads at once) instead of averaging.
pub const Shrunk = struct {
    /// The target pixel `pixels[0]` is.
    x0: i32,
    y0: i32,
    cols: usize,
    rows: usize,
    pixels: []const u32,

    /// The pixel at target (`x`, `y`), or null outside.
    pub fn at(s: Shrunk, x: i32, y: i32) ?u32 {
        if (x < s.x0 or y < s.y0) return null;
        const cx: usize = @intCast(x - s.x0);
        const cy: usize = @intCast(y - s.y0);
        if (cx >= s.cols or cy >= s.rows) return null;
        return s.pixels[cy * s.cols + cx];
    }
};

/// A cache holding up to `budget` bytes of pixels.
pub fn init(gpa: std.mem.Allocator, budget: usize) ImageCache {
    return .{ .gpa = gpa, .budget = budget };
}

/// Frees every entry.
pub fn deinit(c: *ImageCache) void {
    c.clear();
    c.map.deinit(c.gpa);
}

/// Drops every entry.
pub fn clear(c: *ImageCache) void {
    var it = c.map.valueIterator();
    while (it.next()) |e| if (e.pixels) |p| c.gpa.free(p);
    c.map.clearRetainingCapacity();
    c.bytes = 0;
}

/// Entries held (averaged or seen once).
pub fn count(c: *const ImageCache) usize {
    return c.map.count();
}

/// The key of an image command, or null when it can't be cached (its
/// rect too far out, or not finite).
pub fn keyOf(cmd: @FieldType(DrawList.Command, "image")) ?Key {
    const r = cmd.rect;
    if (!(@abs(r.x) < max_offset and @abs(r.y) < max_offset)) return null;
    return .{
        .pixels = @intFromPtr(cmd.pixels.ptr),
        .width = cmd.width,
        .height = cmd.height,
        .w = @bitCast(r.w),
        .h = @bitCast(r.h),
        .fx = @bitCast(r.x - @floor(r.x)),
        .fy = @bitCast(r.y - @floor(r.y)),
    };
}

/// Drops entries for images `cmds` doesn't draw: call once a frame with
/// the frame's whole draw list (not just the area rendered: an image
/// left on screen is still drawn).
// ponytail: a hash lookup per image command a frame; a generation per
// entry if lists of thousands of images show.
pub fn sweep(c: *ImageCache, cmds: []const DrawList.Command) void {
    var it = c.map.valueIterator();
    while (it.next()) |e| e.live = false;
    for (cmds) |cmd| if (cmd == .image) {
        const k = keyOf(cmd.image) orelse continue;
        if (c.map.getPtr(k)) |e| e.live = true;
    };
    var i: usize = 0;
    var keys = c.map.keyIterator();
    var dead: [64]Key = undefined;
    // Removing while iterating isn't allowed: in rounds of 64.
    while (true) {
        i = 0;
        keys = c.map.keyIterator();
        while (keys.next()) |k| {
            if (c.map.getPtr(k.*).?.live) continue;
            dead[i] = k.*;
            i += 1;
            if (i == dead.len) break;
        }
        for (dead[0..i]) |k| c.drop(k);
        if (i < dead.len) return;
    }
}

/// Removes an entry, freeing its pixels.
fn drop(c: *ImageCache, k: Key) void {
    const kv = c.map.fetchRemove(k) orelse return;
    c.forget(&kv.value);
}

/// Frees an entry's pixels, leaving it seen once.
fn forget(c: *ImageCache, e: *const Entry) void {
    if (e.pixels) |p| {
        c.bytes -= p.len * @sizeOf(u32);
        c.gpa.free(p);
    }
}

/// What `lookup` found for an image.
pub const Found = union(enum) {
    /// Averaged before: its pixels.
    hit: Shrunk,
    /// Seen before unchanged, not averaged yet: fill these (`cols` ×
    /// `rows`, as asked) before the next lookup, and draw from them.
    build: []u32,
    /// New, changed, or no room: average it while drawing.
    none,
};

/// Looks an image command up by `key`, its pixels hashing to `hash`.
/// `cols` × `rows` pixels from (`x0`, `y0`) (from the whole pixel its
/// rect starts in) are what it would hold. `ox`, `oy` place a hit in the
/// target. Out of memory, the entry is left as seen once.
/// Entries looked up since `stamp` last changed (a render's
/// images) are kept when making room.
pub fn lookup(c: *ImageCache, key: Key, hash: u64, ox: i32, oy: i32, x0: i32, y0: i32, cols: usize, rows: usize) error{OutOfMemory}!Found {
    // Records are bounded whether or not `sweep` runs (a caller drawing
    // without `Ui.run`): the oldest half make way.
    if (c.map.count() >= max_entries and !c.map.contains(key) and !try c.dropOldest()) return .none;
    const gop = try c.map.getOrPut(c.gpa, key);
    const e = gop.value_ptr;
    if (!gop.found_existing) {
        e.* = .{ .hash = hash, .stamp = c.stamp };
        c.misses += 1;
        return .none;
    }
    e.live = true;
    e.stamp = c.stamp;
    if (e.hash != hash) {
        c.forget(e);
        e.* = .{ .hash = hash, .stamp = c.stamp };
        c.misses += 1;
        return .none;
    }
    if (e.pixels) |p| {
        c.hits += 1;
        return .{ .hit = .{ .x0 = ox + e.x0, .y0 = oy + e.y0, .cols = e.cols, .rows = e.rows, .pixels = p } };
    }
    c.misses += 1;
    const n = std.math.mul(usize, cols, rows) catch return .none;
    const need = std.math.mul(usize, n, @sizeOf(u32)) catch return .none;
    if (!c.makeRoom(need)) return .none;
    const p = try c.gpa.alloc(u32, n);
    c.bytes += need;
    e.* = .{ .hash = hash, .pixels = p, .x0 = x0, .y0 = y0, .cols = cols, .rows = rows, .stamp = c.stamp };
    return .{ .build = p };
}

/// Frees the least recently drawn entries' pixels until `need` more
/// bytes fit, sparing those the current lookup uses. False when they
/// can't (or there's no memory to sort them).
fn makeRoom(c: *ImageCache, need: usize) bool {
    if (need > c.budget) return false;
    if (c.bytes + need <= c.budget) return true;
    const aged = c.byAge(true) catch return false;
    defer c.gpa.free(aged);
    for (aged) |a| {
        if (c.bytes + need <= c.budget) break;
        const e = c.map.getPtr(a.key).?;
        c.forget(e);
        e.pixels = null;
    }
    return c.bytes + need <= c.budget;
}

/// An entry's key and when it was last used.
const Aged = struct { stamp: u64, key: Key };

/// The entries the current lookup doesn't use (only those holding
/// pixels, when `held`), least recently used first: one pass over the
/// map and a sort, however many then go. Caller frees.
fn byAge(c: *ImageCache, held: bool) error{OutOfMemory}![]Aged {
    var list: std.ArrayList(Aged) = try .initCapacity(c.gpa, c.map.count());
    errdefer list.deinit(c.gpa);
    var it = c.map.iterator();
    while (it.next()) |kv| {
        if (@import("builtin").is_test) test_room_visits += 1;
        const e = kv.value_ptr;
        if ((held and e.pixels == null) or e.stamp == c.stamp) continue;
        list.appendAssumeCapacity(.{ .stamp = e.stamp, .key = kv.key_ptr.* });
    }
    std.mem.sortUnstable(Aged, list.items, {}, struct {
        fn lt(_: void, a: Aged, b: Aged) bool {
            return a.stamp < b.stamp;
        }
    }.lt);
    return list.toOwnedSlice(c.gpa);
}

/// Drops the least recently used half of the entries the current
/// lookup doesn't use; false when there are none to drop.
fn dropOldest(c: *ImageCache) error{OutOfMemory}!bool {
    const aged = try c.byAge(false);
    defer c.gpa.free(aged);
    if (aged.len == 0) return false;
    for (aged[0 .. (aged.len + 1) / 2]) |a| c.drop(a.key);
    return true;
}

/// Most entries (averaged or seen once) kept, whether or not `sweep`
/// runs: the oldest half goes to make room for more.
pub const max_entries = 4096;

/// Test-only: entries `makeRoom` looked at.
var test_room_visits: u64 = 0;

const testing = std.testing;

test "an entry is kept the second time an image is seen unchanged, and found the third" {
    var c = init(testing.allocator, 1024);
    defer c.deinit();
    const k: Key = .{ .pixels = 1, .width = 8, .height = 8, .w = 1, .h = 1, .fx = 0, .fy = 0 };
    try testing.expect((try c.lookup(k, 7, 0, 0, 0, 0, 2, 2)) == .none);
    const built = (try c.lookup(k, 7, 0, 0, 0, 0, 2, 2));
    try testing.expect(built == .build);
    @memset(built.build, 0xff00ff00);
    try testing.expectEqual(16, c.bytes);
    const hit = (try c.lookup(k, 7, 10, 20, 0, 0, 2, 2)).hit;
    try testing.expectEqual(10, hit.x0);
    try testing.expectEqual(0xff00ff00, hit.at(11, 21).?);
    try testing.expectEqual(null, hit.at(12, 21));
    // New pixels in the same memory: averaged again.
    try testing.expect((try c.lookup(k, 8, 0, 0, 0, 0, 2, 2)) == .none);
    try testing.expectEqual(0, c.bytes);
    try testing.expectEqual(1, c.hits);
}

test "the budget holds: the least recently drawn make room, the ones in use and the too big don't" {
    var c = init(testing.allocator, 64);
    defer c.deinit();
    var keys: [3]Key = undefined;
    for (&keys, 0..) |*k, i| k.* = .{ .pixels = i + 1, .width = 8, .height = 8, .w = 1, .h = 1, .fx = 0, .fy = 0 };
    // 8 pixels each: two fit.
    for (keys[0..2]) |k| {
        c.stamp += 1;
        _ = (try c.lookup(k, 1, 0, 0, 0, 0, 4, 2));
        c.stamp += 1;
        try testing.expect((try c.lookup(k, 1, 0, 0, 0, 0, 4, 2)) == .build);
    }
    try testing.expectEqual(64, c.bytes);
    c.stamp += 1;
    _ = (try c.lookup(keys[2], 1, 0, 0, 0, 0, 4, 2));
    try testing.expect((try c.lookup(keys[2], 1, 0, 0, 0, 0, 4, 2)) == .build);
    try testing.expectEqual(64, c.bytes);
    try testing.expectEqual(null, c.map.get(keys[0]).?.pixels); // the oldest gave way
    // Both left in use by this lookup: no room is made.
    _ = (try c.lookup(keys[1], 1, 0, 0, 0, 0, 4, 2));
    try testing.expect((try c.lookup(keys[0], 1, 0, 0, 0, 0, 4, 2)) == .none);
    // Bigger than the whole budget: never kept.
    c.stamp += 1;
    try testing.expect((try c.lookup(keys[0], 1, 0, 0, 0, 0, 5, 4)) == .none);
    try testing.expect(c.bytes <= c.budget);
}

test "the list of entries by age is freed when it can't be handed over" {
    var fa: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var c = init(fa.allocator(), 1024);
    defer c.deinit();
    for (0..2) |i| {
        c.stamp += 1;
        _ = try c.lookup(.{ .pixels = i + 1, .width = 8, .height = 8, .w = 1, .h = 1, .fx = 0, .fy = 0 }, 1, 0, 0, 0, 0, 2, 2);
    }
    // One of two entries is old: the list shrinks to it, and neither the
    // shrink nor a new buffer can be had.
    fa.resize_fail_index = fa.resize_index;
    fa.fail_index = fa.alloc_index + 1;
    try testing.expectError(error.OutOfMemory, c.byAge(false));
}

test "sweep drops entries for images a frame doesn't draw" {
    var c = init(testing.allocator, 1 << 20);
    defer c.deinit();
    var a = [_]u32{ 1, 2, 3, 4 };
    var b = [_]u32{ 5, 6, 7, 8 };
    const ia: DrawList.Command = .{ .image = .{ .rect = .{ .x = 0.5, .y = 0, .w = 1, .h = 1 }, .width = 2, .height = 2, .pixels = &a } };
    const ib: DrawList.Command = .{ .image = .{ .rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .width = 2, .height = 2, .pixels = &b } };
    for ([_]DrawList.Command{ ia, ib }) |cmd| {
        _ = (try c.lookup(keyOf(cmd.image).?, 1, 0, 0, 0, 0, 1, 1));
        _ = (try c.lookup(keyOf(cmd.image).?, 1, 0, 0, 0, 0, 1, 1));
    }
    try testing.expectEqual(2, c.count());
    // Moved by whole pixels: the same entry.
    var moved = ia;
    moved.image.rect.x += 3;
    c.sweep(&.{moved});
    try testing.expectEqual(1, c.count());
    try testing.expectEqual(4, c.bytes);
    c.sweep(&.{});
    try testing.expectEqual(0, c.count());
    try testing.expectEqual(0, c.bytes);
}

test "a rect too far out, or not finite, has no key" {
    const px = [_]u32{0};
    try testing.expectEqual(null, keyOf(.{ .rect = .{ .x = 1e30, .y = 0, .w = 1, .h = 1 }, .width = 1, .height = 1, .pixels = &px }));
    try testing.expectEqual(null, keyOf(.{ .rect = .{ .x = std.math.nan(f32), .y = 0, .w = 1, .h = 1 }, .width = 1, .height = 1, .pixels = &px }));
}

test "sweep removes more entries than one round holds" {
    var c = init(testing.allocator, 1 << 20);
    defer c.deinit();
    for (0..200) |i| {
        const k: Key = .{ .pixels = i + 1, .width = 1, .height = 1, .w = 1, .h = 1, .fx = 0, .fy = 0 };
        _ = (try c.lookup(k, 1, 0, 0, 0, 0, 1, 1));
        _ = (try c.lookup(k, 1, 0, 0, 0, 0, 1, 1));
    }
    c.sweep(&.{});
    try testing.expectEqual(0, c.count());
    try testing.expectEqual(0, c.bytes);
}

test "records are bounded without a sweep; the latest still warm up on their second draw" {
    var c = init(testing.allocator, 1 << 20);
    defer c.deinit();
    for (0..3 * max_entries) |i| {
        c.stamp += 1;
        const k: Key = .{ .pixels = i + 1, .width = 8, .height = 8, .w = 1, .h = 1, .fx = 0, .fy = 0 };
        try testing.expect((try c.lookup(k, 1, 0, 0, 0, 0, 1, 1)) == .none);
        try testing.expect(c.count() <= max_entries);
    }
    const last: Key = .{ .pixels = 3 * max_entries, .width = 8, .height = 8, .w = 1, .h = 1, .fx = 0, .fy = 0 };
    c.stamp += 1;
    try testing.expect((try c.lookup(last, 1, 0, 0, 0, 0, 1, 1)) == .build);
}

test "making room for a big image looks at each entry about once, not once per entry dropped" {
    const n = 1000;
    var c = init(testing.allocator, 4 * n);
    defer c.deinit();
    for (0..n) |i| {
        const k: Key = .{ .pixels = i + 1, .width = 8, .height = 8, .w = 1, .h = 1, .fx = 0, .fy = 0 };
        c.stamp += 1;
        _ = try c.lookup(k, 1, 0, 0, 0, 0, 1, 1);
        c.stamp += 1;
        try testing.expect((try c.lookup(k, 1, 0, 0, 0, 0, 1, 1)) == .build);
    }
    try testing.expectEqual(4 * n, c.bytes);
    const big: Key = .{ .pixels = n + 1, .width = 8, .height = 8, .w = 1, .h = 1, .fx = 0, .fy = 0 };
    c.stamp += 1;
    _ = try c.lookup(big, 1, 0, 0, 0, 0, n, 1);
    test_room_visits = 0;
    c.stamp += 1;
    try testing.expect((try c.lookup(big, 1, 0, 0, 0, 0, n, 1)) == .build);
    try testing.expect(test_room_visits <= 2 * (n + 1));
    try testing.expectEqual(4 * n, c.bytes);
}
