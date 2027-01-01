// SPDX-License-Identifier: MIT

//! JB2, DjVu's bilevel image coding (DjVu3 Specification, Appendix 2):
//! records read through the Z′-Coder — integers by a tree of binary
//! decisions per kind of value (its nodes made as they're first reached,
//! decisions the range already settles skipped), bitmaps pixel by pixel
//! with a 10-pixel direct template or an 11-pixel refinement one against a
//! library symbol aligned on its centre — placing symbols into a page (an
//! Sjbz chunk) or a shared library (a Djbz chunk). Coordinates as the
//! specification gives them: columns from 1 at the left, rows from 1 at the
//! bottom.
//!
//! Untrusted input: sizes held to 262142 and a page to the caller's pixel
//! cap, a symbol to `max_symbol_pixels`, the library to `max_symbols`, the
//! decision tree's nodes to `max_nodes` (a reset record frees them), every
//! pixel decoded or placed counted against `work_per_pixel` times the pixel cap; past any of them
//! `TooLarge`.

const std = @import("std");
const zp = @import("zp.zig");

pub const Error = error{ Malformed, TooLarge, OutOfMemory };

pub const max_symbols = 1 << 18;
pub const max_symbol_pixels = 1 << 24;
pub const max_nodes = 1 << 20;
/// Pixels decoded or placed in a chunk: this many times the caller's pixel cap, so a small file of blank
/// symbols (each pixel a near-certain decision costs almost no data) can't run for long.
pub const work_per_pixel = 4;

const big = 262142;

/// A bitmap, rows top first, a byte a pixel (1 black).
pub const Bitmap = struct {
    w: u32,
    h: u32,
    px: []u8,

    pub fn deinit(b: Bitmap, gpa: std.mem.Allocator) void {
        gpa.free(b.px);
    }

    fn at(b: *const Bitmap, x: i64, y: i64) u1 {
        if (x < 0 or y < 0 or x >= b.w or y >= b.h) return 0;
        return @intCast(b.px[@as(usize, @intCast(y)) * b.w + @as(usize, @intCast(x))]);
    }
};

/// Told each bitmap placed on the page, in order (a blit: its index from 0), with its top-left pixel's column
/// and row (from 0, rows down): FGbz colours them.
pub const Painter = struct {
    ctx: *anyopaque,
    paint: *const fn (ctx: *anyopaque, blit: usize, b: *const Bitmap, left: i64, top: i64) Error!void,
};

/// A shared library of symbols (a Djbz chunk's), or one a page built.
pub const Library = struct {
    symbols: std.ArrayList(Bitmap) = .empty,

    pub fn deinit(l: *Library, gpa: std.mem.Allocator) void {
        for (l.symbols.items) |s| s.deinit(gpa);
        l.symbols.deinit(gpa);
    }
};

/// The integer decoder's tree of binary contexts, shared by every kind of value: each kind a root.
const Numbers = struct {
    gpa: std.mem.Allocator,
    state: std.ArrayList(u8) = .empty,
    kids: std.ArrayList([2]u32) = .empty,

    fn deinit(n: *Numbers) void {
        n.state.deinit(n.gpa);
        n.kids.deinit(n.gpa);
    }

    fn node(n: *Numbers) Error!u32 {
        if (n.state.items.len >= max_nodes) return error.TooLarge;
        try n.state.append(n.gpa, 0);
        n.kids.append(n.gpa, .{ 0, 0 }) catch |e| {
            n.state.items.len -= 1;
            return e;
        };
        return @intCast(n.state.items.len); // 1-based: 0 is "not made yet"
    }

    /// One integer in `low..high` from the tree rooted at `root.*` (made on first use).
    fn decode(n: *Numbers, d: *zp.Decoder, root: *u32, low_in: i32, high_in: i32) Error!i32 {
        var low = low_in;
        var high = high_in;
        var cutoff: i32 = 0;
        var phase: u2 = 1;
        var range: i32 = -1;
        var negative = false;
        // The node reached (1-based, 0 not made yet) and where it hangs: the root, or a parent's side.
        var cur = root.*;
        var parent: ?u32 = null;
        var side: u1 = 0;
        while (range != 1) {
            if (cur == 0) {
                cur = try n.node();
                if (parent) |p| n.kids.items[p][side] = cur else root.* = cur;
            }
            const i = cur - 1;
            const decision: u1 = if (low < cutoff and high >= cutoff) d.decode(&n.state.items[i]) else @intFromBool(low >= cutoff);
            parent = i;
            side = decision;
            cur = n.kids.items[i][decision];
            switch (phase) {
                1 => {
                    negative = decision == 0;
                    if (negative) {
                        const t = -low - 1;
                        low = -high - 1;
                        high = t;
                    }
                    phase = 2;
                    cutoff = 1;
                },
                2 => if (decision == 0) {
                    phase = 3;
                    range = @divTrunc(cutoff + 1, 2);
                    if (range == 1) cutoff = 0 else cutoff -= @divTrunc(range, 2);
                } else {
                    cutoff = 2 * cutoff + 1;
                    if (cutoff > 2 * big) return error.Malformed;
                },
                3 => {
                    range = @divTrunc(range, 2);
                    if (range != 1) {
                        if (decision == 0) cutoff -= @divTrunc(range, 2) else cutoff += @divTrunc(range, 2);
                    } else if (decision == 0) cutoff -= 1;
                },
                0 => unreachable,
            }
            if (d.exhausted()) return error.Malformed;
        }
        return if (negative) -cutoff - 1 else cutoff;
    }
};

const Roots = struct {
    record: u32 = 0,
    image_size: u32 = 0,
    match: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    width_diff: u32 = 0,
    height_diff: u32 = 0,
    column: u32 = 0,
    row: u32 = 0,
    same_column: u32 = 0,
    same_row: u32 = 0,
    new_column: u32 = 0,
    new_row: u32 = 0,
    comment_length: u32 = 0,
    comment_byte: u32 = 0,
    dict_size: u32 = 0,
};

/// The state a chunk's records are decoded in.
const Coder = struct {
    gpa: std.mem.Allocator,
    d: zp.Decoder,
    nums: Numbers,
    roots: Roots = .{},
    refine_flag: u8 = 0,
    offset_type: u8 = 0,
    direct: [1024]u8 = @splat(0),
    refine: [2048]u8 = @splat(0),
    work: u64 = 0,
    budget: u64,
    painter: ?Painter = null,
    blits: usize = 0,

    fn num(c: *Coder, root: *u32, low: i32, high: i32) Error!i32 {
        return c.nums.decode(&c.d, root, low, high);
    }

    fn reset(c: *Coder) void {
        c.nums.state.clearRetainingCapacity();
        c.nums.kids.clearRetainingCapacity();
        c.roots = .{};
    }

    fn charge(c: *Coder, n: u64) Error!void {
        c.work += n;
        if (c.work > c.budget) return error.TooLarge;
    }

    fn newBitmap(c: *Coder, w: i32, h: i32) Error!Bitmap {
        if (w < 0 or h < 0) return error.Malformed;
        const n = @as(u64, @intCast(w)) * @as(u64, @intCast(h));
        if (n > max_symbol_pixels) return error.TooLarge;
        // Its rows and columns too: an empty symbol still reads its size.
        try c.charge(n + @as(u64, @intCast(w)) + @as(u64, @intCast(h)) + 1);
        const px = try c.gpa.alloc(u8, @intCast(n));
        @memset(px, 0);
        return .{ .w = @intCast(w), .h = @intCast(h), .px = px };
    }

    fn directBitmap(c: *Coder, w: i32, h: i32) Error!Bitmap {
        const b = try c.newBitmap(w, h);
        for (0..b.h) |yu| {
            const y: i64 = @intCast(yu);
            for (0..b.w) |xu| {
                const x: i64 = @intCast(xu);
                var cx: u32 = 0;
                const pts = [_][2]i64{ .{ -1, -2 }, .{ 0, -2 }, .{ 1, -2 }, .{ -2, -1 }, .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, .{ 2, -1 }, .{ -2, 0 }, .{ -1, 0 } };
                for (pts) |p| cx = cx << 1 | b.at(x + p[0], y + p[1]);
                b.px[yu * b.w + xu] = c.d.decode(&c.direct[cx]);
            }
            if (c.d.exhausted()) {
                b.deinit(c.gpa);
                return error.Malformed;
            }
        }
        return b;
    }

    fn refineBitmap(c: *Coder, w: i32, h: i32, m: *const Bitmap) Error!Bitmap {
        const b = try c.newBitmap(w, h);
        // Pixel (x, y) of the new bitmap lines up with (x + dx, y + dy) of the match: centres together.
        const dx: i64 = @as(i64, (m.w -| 1) / 2) - @as(i64, (b.w -| 1) / 2);
        const dy: i64 = @as(i64, m.h / 2) - @as(i64, b.h / 2);
        for (0..b.h) |yu| {
            const y: i64 = @intCast(yu);
            for (0..b.w) |xu| {
                const x: i64 = @intCast(xu);
                var cx: u32 = 0;
                const own = [_][2]i64{ .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, .{ -1, 0 } };
                for (own) |p| cx = cx << 1 | b.at(x + p[0], y + p[1]);
                const ref = [_][2]i64{ .{ 0, -1 }, .{ -1, 0 }, .{ 0, 0 }, .{ 1, 0 }, .{ -1, 1 }, .{ 0, 1 }, .{ 1, 1 } };
                for (ref) |p| cx = cx << 1 | m.at(x + dx + p[0], y + dy + p[1]);
                b.px[yu * b.w + xu] = c.d.decode(&c.refine[cx]);
            }
            if (c.d.exhausted()) {
                b.deinit(c.gpa);
                return error.Malformed;
            }
        }
        return b;
    }
};

/// A symbol's bitmap with its empty edge rows and columns taken off, as kept in the library.
fn trimmed(gpa: std.mem.Allocator, b: *const Bitmap) Error!Bitmap {
    var x0: u32 = b.w;
    var x1: u32 = 0;
    var y0: u32 = b.h;
    var y1: u32 = 0;
    for (0..b.h) |y| for (0..b.w) |x| if (b.px[y * b.w + x] != 0) {
        x0 = @min(x0, @as(u32, @intCast(x)));
        x1 = @max(x1, @as(u32, @intCast(x)) + 1);
        y0 = @min(y0, @as(u32, @intCast(y)));
        y1 = @max(y1, @as(u32, @intCast(y)) + 1);
    };
    if (x0 >= x1) return .{ .w = 0, .h = 0, .px = try gpa.alloc(u8, 0) };
    const w = x1 - x0;
    const h = y1 - y0;
    const px = try gpa.alloc(u8, @as(usize, w) * h);
    for (0..h) |y| @memcpy(px[y * w ..][0..w], b.px[(y0 + y) * b.w + x0 ..][0..w]);
    return .{ .w = w, .h = h, .px = px };
}

/// Where the next symbol goes when placed relative to the ones before: the specification's text lines.
const Lines = struct {
    first_left: i64 = 0,
    first_bottom: i64,
    last_right: i64 = 0,
    bottoms: [3]i64 = undefined,
    count: usize = 0,

    fn baseline(l: *const Lines) i64 {
        if (l.count < 3) return l.first_bottom;
        var s = l.bottoms;
        std.mem.sort(i64, &s, {}, std.sort.asc(i64));
        return s[1];
    }

    fn note(l: *Lines, left: i64, bottom: i64, w: i64) void {
        l.last_right = left + w - 1;
        l.bottoms[l.count % 3] = bottom;
        l.count += 1;
    }
};

pub const Image = struct {
    w: u32,
    h: u32,
    /// Rows top first, a byte a pixel (1 black).
    px: []u8,

    pub fn deinit(i: Image, gpa: std.mem.Allocator) void {
        gpa.free(i.px);
    }
};

/// A page's Sjbz chunk decoded, with `shared` the Djbz library it names (null when it names none), each
/// placement told to `painter` too.
pub fn decodePage(gpa: std.mem.Allocator, data: []const u8, shared: ?*const Library, max_pixels: u64, painter: ?Painter) Error!Image {
    var lib: Library = .{};
    defer lib.deinit(gpa);
    var image: ?Image = null;
    errdefer if (image) |i| i.deinit(gpa);
    try run(gpa, data, shared, &lib, &image, @max(max_pixels, 1), max_pixels, painter);
    return image orelse error.Malformed;
}

/// A Djbz chunk's library (its own `shared` the one it names, if any), its work held as a page's of
/// `max_pixels` is. The caller frees it.
pub fn decodeLibrary(gpa: std.mem.Allocator, data: []const u8, shared: ?*const Library, max_pixels: u64) Error!Library {
    var lib: Library = .{};
    errdefer lib.deinit(gpa);
    var image: ?Image = null;
    defer if (image) |i| i.deinit(gpa);
    try run(gpa, data, shared, &lib, &image, 0, max_pixels, null);
    return lib;
}

fn run(gpa: std.mem.Allocator, data: []const u8, shared: ?*const Library, lib: *Library, image: *?Image, max_pixels: u64, cap: u64, painter: ?Painter) Error!void {
    const budget = std.math.mul(u64, @max(cap, 1 << 16), work_per_pixel) catch std.math.maxInt(u64);
    var c: Coder = .{ .gpa = gpa, .d = zp.Decoder.init(data), .nums = .{ .gpa = gpa }, .painter = painter, .budget = budget };
    defer c.nums.deinit();
    var started = false;
    var lines: Lines = .{ .first_bottom = 0 };
    // Symbols the shared library gives: indexes below `inherited` are its.
    var inherited: usize = 0;
    while (true) {
        // Every record costs a unit of work, so one decision coded in a few bits can't repeat forever.
        try c.charge(1);
        const t = try c.num(&c.roots.record, 0, 11);
        if (!started and t != 0 and t != 9 and t != 10) return error.Malformed;
        switch (t) {
            0 => {
                if (started) return error.Malformed;
                const w = try c.num(&c.roots.image_size, 0, big);
                const h = try c.num(&c.roots.image_size, 0, big);
                if (c.d.decode(&c.refine_flag) != 0) return error.Malformed; // refinement data: never in DjVu 3
                started = true;
                if (max_pixels > 0) {
                    if (w == 0 or h == 0) return error.Malformed;
                    const n = @as(u64, @intCast(w)) * @as(u64, @intCast(h));
                    if (n > max_pixels) return error.TooLarge;
                    const px = try gpa.alloc(u8, @intCast(n));
                    @memset(px, 0);
                    image.* = .{ .w = @intCast(w), .h = @intCast(h), .px = px };
                }
                lines = .{ .first_bottom = h };
            },
            9 => if (!started) {
                const n = try c.num(&c.roots.dict_size, 0, big);
                const s = shared orelse return error.Malformed;
                if (n > s.symbols.items.len or lib.symbols.items.len != 0) return error.Malformed;
                inherited = @intCast(n);
            } else c.reset(),
            10 => {
                const n = try c.num(&c.roots.comment_length, 0, big);
                try c.charge(@intCast(n));
                for (0..@intCast(n)) |_| _ = try c.num(&c.roots.comment_byte, 0, 255);
            },
            11 => return,
            1, 2, 3, 8 => {
                const w = try c.num(&c.roots.width, 0, big);
                const h = try c.num(&c.roots.height, 0, big);
                var b = try c.directBitmap(w, h);
                defer b.deinit(gpa);
                if (t == 8) {
                    const left = try c.num(&c.roots.column, 1, if (image.*) |i| @intCast(i.w) else big);
                    const top = try c.num(&c.roots.row, 1, if (image.*) |i| @intCast(i.h) else big);
                    try place(&c, image, &b, left, @as(i64, top) - @as(i64, b.h) + 1);
                } else {
                    if (t != 2) try placeRelative(&c, image, &lines, &b);
                    if (t != 3) try keep(gpa, lib, &b);
                }
            },
            4, 5, 6, 7 => {
                const count = inherited + lib.symbols.items.len;
                if (count == 0) return error.Malformed;
                const i: usize = @intCast(try c.num(&c.roots.match, 0, @intCast(count - 1)));
                const m = if (i < inherited) &shared.?.symbols.items[i] else &lib.symbols.items[i - inherited];
                if (t == 7) {
                    try placeRelative(&c, image, &lines, m);
                    continue;
                }
                const dw = try c.num(&c.roots.width_diff, -big - 1, big);
                const dh = try c.num(&c.roots.height_diff, -big - 1, big);
                var b = try c.refineBitmap(@as(i32, @intCast(m.w)) + dw, @as(i32, @intCast(m.h)) + dh, m);
                defer b.deinit(gpa);
                if (t != 5) try placeRelative(&c, image, &lines, &b);
                if (t != 6) try keep(gpa, lib, &b);
            },
            else => return error.Malformed,
        }
    }
}

fn keep(gpa: std.mem.Allocator, lib: *Library, b: *const Bitmap) Error!void {
    if (lib.symbols.items.len >= max_symbols) return error.TooLarge;
    try lib.symbols.ensureUnusedCapacity(gpa, 1);
    lib.symbols.appendAssumeCapacity(try trimmed(gpa, b));
}

fn placeRelative(c: *Coder, image: *?Image, l: *Lines, b: *const Bitmap) Error!void {
    const w: i64 = b.w;
    const h: i64 = b.h;
    var left: i64 = undefined;
    var bottom: i64 = undefined;
    if (c.d.decode(&c.offset_type) == 1) {
        const dx = try c.num(&c.roots.new_column, -big - 1, big);
        const dy = try c.num(&c.roots.new_row, -big - 1, big);
        left = l.first_left + dx;
        const top = l.first_bottom + dy;
        bottom = top - h + 1;
        l.* = .{ .first_left = left, .first_bottom = bottom };
    } else {
        const dx = try c.num(&c.roots.same_column, -big - 1, big);
        const dy = try c.num(&c.roots.same_row, -big - 1, big);
        left = l.last_right + dx;
        bottom = l.baseline() + dy;
    }
    l.note(left, bottom, w);
    try place(c, image, b, @intCast(std.math.clamp(left, -1 << 30, 1 << 30)), std.math.clamp(bottom, -1 << 30, 1 << 30));
}

/// `b` ORed into the page with its left column at `left` and bottom row at `bottom` (both 1-based, rows up).
fn place(c: *Coder, image: *?Image, b: *const Bitmap, left: i64, bottom: i64) Error!void {
    const img = image.* orelse return;
    try c.charge(@as(u64, b.w) * b.h);
    if (c.painter) |p| try p.paint(p.ctx, c.blits, b, left - 1, @as(i64, img.h) - (bottom + @as(i64, b.h) - 1));
    c.blits += 1;
    for (0..b.h) |yu| {
        // Bitmap row yu (from its top) is page row bottom + h − 1 − yu (from the bottom, 1-based).
        const row = bottom + @as(i64, b.h) - 1 - @as(i64, @intCast(yu));
        if (row < 1 or row > img.h) continue;
        const py: usize = @intCast(@as(i64, img.h) - row);
        for (0..b.w) |xu| {
            const col = left + @as(i64, @intCast(xu));
            if (col < 1 or col > img.w) continue;
            img.px[py * img.w + @as(usize, @intCast(col - 1))] |= b.px[yu * b.w + xu];
        }
    }
}

const T = @import("test_djvu.zig");
const iff = @import("iff.zig");

fn sjbz(file: []const u8) ![]const u8 {
    const top = try iff.top(file);
    var it = iff.Iterator.of(file, top);
    while (try it.next()) |c| if (std.mem.eql(u8, &c.id, "Sjbz")) return c.data;
    return error.Malformed;
}

fn expectRef(file: []const u8, ref_bytes: []const u8) !void {
    const gpa = std.testing.allocator;
    const img = try decodePage(gpa, try sjbz(file), null, 1 << 24, null);
    defer img.deinit(gpa);
    const r = try T.ref(gpa, ref_bytes);
    defer r.deinit(gpa);
    try std.testing.expectEqual(r.w, img.w);
    try std.testing.expectEqual(r.h, img.h);
    for (r.px, img.px) |want, got| try std.testing.expectEqual(want == 0xff000000, got != 0);
}

test "jb2 (#980): cjb2's pages, lossless (new symbols, refinements, copies) and lossy, as ddjvu draws them" {
    try expectRef(@embedFile("../testdata/djvu/text.djvu"), @embedFile("../testdata/djvu/text.ref.pbm"));
    try expectRef(@embedFile("../testdata/djvu/lossy.djvu"), @embedFile("../testdata/djvu/lossy.ref.pbm"));
}

const bar = T.Shape{ .w = 3, .h = 4, .px = &.{ 1, 1, 1, 0, 1, 0, 0, 1, 0, 1, 1, 1 } };
const dot = T.Shape{ .w = 2, .h = 2, .px = &.{ 1, 1, 1, 1 } };

fn library(gpa: std.mem.Allocator) ![]u8 {
    var j = try T.Jb2.init(gpa);
    defer j.deinit();
    try j.start(0, 0);
    try j.record(2);
    try j.shape(bar);
    try j.record(2);
    try j.shape(dot);
    try j.record(11);
    return j.finish();
}

const Count = struct {
    n: usize = 0,
    fn paint(ctx: *anyopaque, blit: usize, b: *const Bitmap, left: i64, top: i64) Error!void {
        const c: *Count = @ptrCast(@alignCast(ctx));
        _ = b;
        _ = left;
        _ = top;
        if (blit != c.n) return error.Malformed;
        c.n += 1;
    }
};

test "jb2: a Djbz library; a page inheriting it (record 9) copies its symbols, with a comment and a numcoder reset between" {
    const gpa = std.testing.allocator;
    const dict = try library(gpa);
    defer gpa.free(dict);
    var lib = try decodeLibrary(gpa, dict, null, 1 << 20);
    defer lib.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), lib.symbols.items.len);

    var j = try T.Jb2.init(gpa);
    defer j.deinit();
    try j.record(9);
    try j.num(.dict_size, 0, 262142, 2);
    try j.start(12, 8);
    try j.record(7); // the bar, a new line: its left at column 2, its top a row below the page's top
    try j.num(.match, 0, 1, 0);
    try j.newLine(2, -1);
    try j.record(10);
    try j.num(.comment_length, 0, 262142, 2);
    try j.num(.comment_byte, 0, 255, 'h');
    try j.num(.comment_byte, 0, 255, 'i');
    try j.record(9); // a reset: every integer tree starts over
    j.trees.clearRetainingCapacity();
    try j.record(7); // the dot a column past the bar's right, its bottom on the line's
    try j.num(.match, 0, 1, 1);
    try j.sameLine(1, 0);
    try j.record(11);
    const page = try j.finish();
    defer gpa.free(page);
    var count: Count = .{};
    const img = try decodePage(gpa, page, &lib, 1 << 20, .{ .ctx = &count, .paint = Count.paint });
    defer img.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), count.n);
    const want = [8]*const [12]u8{
        "............",
        ".###........",
        "..#.........",
        "..#.##......",
        ".#####......",
        "............",
        "............",
        "............",
    };
    for (want, 0..) |row, y| for (row, 0..) |ch, x| try std.testing.expectEqual(ch == '#', img.px[y * 12 + x] != 0);
    // Without the library it names, or naming more than it has: malformed.
    try std.testing.expectError(error.Malformed, decodePage(gpa, page, null, 1 << 20, null));
}

test "jb2: hostile records: data before the start, a match in an empty library, sizes past the caps, a second start" {
    const gpa = std.testing.allocator;
    const Case = struct {
        fn run(a: std.mem.Allocator, comptime build: fn (*T.Jb2) anyerror!void) ![]u8 {
            var j = try T.Jb2.init(a);
            defer j.deinit();
            try build(&j);
            return j.finish();
        }
    };
    const cases = .{
        struct { // a symbol before the start
            fn b(j: *T.Jb2) !void {
                try j.record(1);
                try j.shape(dot);
            }
        },
        struct { // a copy with nothing to copy
            fn b(j: *T.Jb2) !void {
                try j.start(8, 8);
                try j.record(7);
            }
        },
        struct { // two starts
            fn b(j: *T.Jb2) !void {
                try j.start(8, 8);
                try j.start(8, 8);
            }
        },
        struct { // a symbol of 4096 × 4096 pixels: past max_symbol_pixels
            fn b(j: *T.Jb2) !void {
                try j.start(8, 8);
                try j.record(1);
                try j.num(.width, 0, 262142, 4096);
                try j.num(.height, 0, 262142, 4097);
            }
        },
    };
    inline for (cases) |c| {
        const data = try Case.run(gpa, c.b);
        defer gpa.free(data);
        if (decodePage(gpa, data, null, 1 << 20, null)) |img| {
            img.deinit(gpa);
            return error.TestUnexpectedResult;
        } else |e| try std.testing.expect(e == error.Malformed or e == error.TooLarge);
    }
    // A page past the caller's cap.
    var j = try T.Jb2.init(gpa);
    defer j.deinit();
    try j.start(4096, 4096);
    const huge = try j.finish();
    defer gpa.free(huge);
    try std.testing.expectError(error.TooLarge, decodePage(gpa, huge, null, 1 << 20, null));
}

test "jb2: every prefix and flipped bytes of a real page never panic; out of memory leaks nothing" {
    const gpa = std.testing.allocator;
    const data = try sjbz(@embedFile("../testdata/djvu/text.djvu"));
    for (0..data.len) |n| if (decodePage(gpa, data[0..n], null, 1 << 20, null)) |img| img.deinit(gpa) else |_| {};
    var buf: [400]u8 = undefined;
    const b = buf[0..data.len];
    var prng = std.Random.DefaultPrng.init(5);
    for (0..300) |_| {
        @memcpy(b, data);
        b[prng.random().uintLessThan(usize, b.len)] ^= prng.random().int(u8) | 1;
        if (decodePage(gpa, b, null, 1 << 20, null)) |img| img.deinit(gpa) else |_| {}
    }
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator, d: []const u8) !void {
            const img = try decodePage(a, d, null, 1 << 20, null);
            img.deinit(a);
        }
    }.run, .{data});
}

test "jb2: blank symbols, each a near-free run of decisions, stop at the work cap: a small file can't run long" {
    const gpa = std.testing.allocator;
    const blank = try gpa.alloc(u8, 1000 * 1000);
    defer gpa.free(blank);
    @memset(blank, 0);
    var j = try T.Jb2.init(gpa);
    defer j.deinit();
    try j.start(8, 8);
    for (0..6) |_| {
        try j.record(3); // image only: not kept
        try j.shape(.{ .w = 1000, .h = 1000, .px = blank });
        try j.newLine(0, 0);
    }
    try j.record(11);
    const data = try j.finish();
    defer gpa.free(data);
    try std.testing.expect(data.len < 4096);
    // 6 million pixels past 4 × 2^20: refused.
    try std.testing.expectError(error.TooLarge, decodePage(gpa, data, null, 1 << 20, null));
    const img = try decodePage(gpa, data, null, 1 << 22, null); // decoded and placed: 12 million
    img.deinit(gpa);
}

test "jb2: comments count as work: a page of long comments stops at the work cap (security review of #980)" {
    const gpa = std.testing.allocator;
    var j = try T.Jb2.init(gpa);
    defer j.deinit();
    try j.start(8, 8);
    // Five comments of 60000 bytes: 300000 units past 4 × 2^16 (the least budget).
    for (0..5) |_| {
        try j.record(10);
        try j.num(.comment_length, 0, 262142, 60000);
        for (0..60000) |_| try j.num(.comment_byte, 0, 255, 0);
    }
    try j.record(11);
    const data = try j.finish();
    defer gpa.free(data);
    try std.testing.expectError(error.TooLarge, decodePage(gpa, data, null, 64, null));
}
