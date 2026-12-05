// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Shaped runs: a string laid out once, at a size, in a list of faces:
//! each glyph's face, id, position and the byte of the text it came from.
//! Drawing a run, measuring it, and hit testing (x ↔ byte, carets,
//! selections) all read the same glyphs instead of looking every code
//! point up again.
//!
//! `Cache` keeps runs across frames: an editor draws mostly the same lines
//! frame after frame. A run not asked for during a frame is dropped when
//! the next frame begins, like widget state (core/store.zig).
//!
//! Shaping: each code point's glyph from the first face that has it, then
//! each face's stretch of glyphs through its substitutions (GSUB:
//! ligatures, contextual alternates; see font/gsub.zig), then advances
//! from hmtx, kerned with the next glyph: a glyph's `advance` includes
//! its kerning, so the next glyph starts where its box ends. A ligature
//! keeps the byte of its first character; hit.zig splits its width
//! between the characters it covers.
//!
//! Bidirectional text (bidi.zig, UAX #9): each code point gets an
//! embedding level, the paragraph's direction from its first strong
//! character. Stretches split where the level changes; brackets at odd
//! levels mirror; then glyphs, each with the marks after it, are placed
//! in visual order. `glyphs` stays in byte order, so x no longer rises
//! with it once `rtl` is set.
// ponytail: no complex scripts (reordering, positioning marks: GPOS mark
// attachment); shaping proper fills the same `Run` later (E3). Marks in
// right-to-left text sit after their base as in left-to-right text.

const std = @import("std");
const wrap = @import("wrap.zig");
const DrawList = @import("../render/DrawList.zig");
const Color = @import("../render/color.zig").Color;
const measure = @import("measure.zig");
const utf8 = @import("utf8.zig");
const gsub = @import("../font/gsub.zig");
const bidi = @import("bidi.zig");
const Face = measure.Face;
const compact = @import("../hash_map.zig").compact;

/// One glyph of a run.
pub const Glyph = struct {
    /// GlyphCache font id (`Face.id`) and glyph in that font.
    font: u16,
    glyph: u16,
    /// Pen position from the run's start, and how far the pen moves.
    x: f32,
    advance: f32,
    /// Byte offset in the text of the code point it shows.
    byte: u32,
    /// Its bidi embedding level: odd is right to left (bidi.zig).
    level: u8 = 0,
};

/// A laid-out string.
pub const Run = struct {
    glyphs: []const Glyph,
    /// Pen position after the last glyph.
    width: f32,
    size: f32,
    /// Length of the text in bytes.
    len: u32,
    /// Some glyphs are right to left: x no longer rises with the byte.
    rtl: bool = false,
};

/// Lays `text` out at `size`, each code point in the first face that has
/// it. `base` is the paragraph direction, or null to take it from the
/// text (its first strong character); a code editor passes `.ltr`. The
/// glyphs are allocated with `gpa` (free `run.glyphs`). Only the first 4
/// GiB of `text` is laid out.
// ponytail: byte offsets are u32 to keep glyphs small; text past 4 GiB is
// cut rather than panicking. A line that long needs a different layout
// (split into runs) anyway.
pub fn shape(gpa: std.mem.Allocator, faces: []const Face, all: []const u8, size: f32, base: ?bidi.Direction) error{OutOfMemory}!Run {
    const text = all[0..@min(all.len, std.math.maxInt(u32))];
    var glyphs: std.ArrayList(Glyph) = .empty;
    errdefer glyphs.deinit(gpa);
    var stretch: std.ArrayList(gsub.Item) = .empty;
    defer stretch.deinit(gpa);

    // Bidi levels per byte, when the text has anything right to left.
    const levels = try bidiLevels(gpa, text, base);
    defer if (levels) |l| gpa.free(l);
    const levelAt = struct {
        fn f(ls: ?[]const u8, at: usize) u8 {
            return if (ls) |l| l[at] else 0;
        }
    }.f;

    var pen: f32 = 0;
    var prev: Face = undefined; // the last glyph's face
    var at: usize = 0;
    while (at < text.len) {
        // A stretch of code points whose glyphs come from one face, at
        // one level.
        const level = levelAt(levels, at);
        const d = utf8.decode(text[at..]);
        const f, const g = measure.pick(faces, cpAt(d.cp, level));
        stretch.clearRetainingCapacity();
        try stretch.append(gpa, .{ .glyph = g, .byte = @intCast(at) });
        at += d.len;
        while (at < text.len and levelAt(levels, at) == level) {
            const e = utf8.decode(text[at..]);
            const f2, const g2 = measure.pick(faces, cpAt(e.cp, level));
            if (f2.id != f.id) break;
            try stretch.append(gpa, .{ .glyph = g2, .byte = @intCast(at) });
            at += e.len;
        }
        try gsub.apply(gpa, f.font, &stretch, .{ .ligatures = f.ligatures });
        for (stretch.items) |item| {
            var adv = measure.advance(f.font, item.glyph, size);
            if (glyphs.items.len > 0) {
                const last = &glyphs.items[glyphs.items.len - 1];
                // Kerning within one direction only: across a change the
                // two aren't neighbours on screen. Pairs are kerned as
                // they show, and the left one's advance takes it: right
                // to left, the new glyph shows left of the last.
                if (last.level == level) {
                    if (level & 1 == 0) {
                        const k = measure.kern(prev, last.glyph, f, item.glyph, size);
                        last.advance += k;
                        pen += k;
                    } else adv += measure.kern(f, item.glyph, prev, last.glyph, size);
                }
            }
            prev = f;
            try glyphs.append(gpa, .{ .font = f.id, .glyph = item.glyph, .x = pen, .advance = adv, .byte = item.byte, .level = level });
            pen += adv;
        }
    }
    const rtl = levels != null and try placeVisually(gpa, glyphs.items);
    return .{ .glyphs = try glyphs.toOwnedSlice(gpa), .width = pen, .size = size, .len = @intCast(text.len), .rtl = rtl };
}

/// The code point to draw: its mirror at a right-to-left level ("(" for
/// ")", rule L4).
fn cpAt(cp: u21, level: u8) u21 {
    return if (level & 1 == 1) bidi.mirrored(cp) else cp;
}

/// The bidi level of each byte of `text` (its code point's), or null when
/// nothing in it is right to left. Characters bidi leaves out (embedding
/// controls) take the level before them.
fn bidiLevels(gpa: std.mem.Allocator, text: []const u8, base: ?bidi.Direction) error{OutOfMemory}!?[]u8 {
    var any = false;
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        const d = utf8.decode(text[i..]);
        i += d.len;
        switch (bidi.classOf(d.cp)) {
            .r, .al, .an, .rle, .rlo, .rli, .fsi => any = true,
            else => {},
        }
    }
    if (!any and base != .rtl) return null;
    const cps = try gpa.alloc(u21, n);
    defer gpa.free(cps);
    i = 0;
    for (cps) |*cp| {
        const d = utf8.decode(text[i..]);
        cp.* = d.cp;
        i += d.len;
    }
    const cp_levels = try gpa.alloc(u8, n);
    defer gpa.free(cp_levels);
    const para = try bidi.resolve(gpa, cps, base, cp_levels);
    const out = try gpa.alloc(u8, text.len);
    var last = para;
    i = 0;
    for (cp_levels) |l| {
        const d = utf8.decode(text[i..]);
        if (l != bidi.removed) last = l;
        @memset(out[i..][0..d.len], last);
        i += d.len;
    }
    return out;
}

/// Places glyphs in visual order (UAX #9 rule L2): each glyph with the
/// marks after it (zero advance) is one unit, reordered by its level;
/// x follows that order. Returns whether any unit is right to left.
fn placeVisually(gpa: std.mem.Allocator, glyphs: []Glyph) error{OutOfMemory}!bool {
    var units: std.ArrayList(u32) = .empty; // the first glyph of each unit
    defer units.deinit(gpa);
    var unit_levels: std.ArrayList(u8) = .empty;
    defer unit_levels.deinit(gpa);
    var rtl = false;
    for (glyphs, 0..) |g, k| {
        if (k > 0 and g.advance == 0 and glyphs[k - 1].level == g.level) continue;
        try units.append(gpa, @intCast(k));
        try unit_levels.append(gpa, g.level);
        if (g.level & 1 == 1) rtl = true;
    }
    if (!rtl) return false;
    const order = try gpa.alloc(u32, units.items.len);
    defer gpa.free(order);
    var pen: f32 = 0;
    for (bidi.reorder(unit_levels.items, order)) |u| {
        const end = if (u + 1 < units.items.len) units.items[u + 1] else glyphs.len;
        for (glyphs[units.items[u]..end]) |*g| {
            g.x = pen;
            pen += g.advance;
        }
    }
    return true;
}

/// Appends `run`'s glyph commands, pen starting at `x` on baseline `y`.
pub fn draw(list: *DrawList, gpa: std.mem.Allocator, run: *const Run, x: f32, y: f32, color: Color) error{OutOfMemory}!void {
    try list.commands.ensureUnusedCapacity(gpa, run.glyphs.len);
    for (run.glyphs) |g| {
        list.commands.appendAssumeCapacity(.{ .glyph = .{ .font = g.font, .glyph = g.glyph, .size = run.size, .x = x + g.x, .y = y, .color = color } });
    }
}

/// `draw`, but only the glyphs whose box (pen to pen + advance) reaches
/// into `left`..`right`, and the zero-advance marks on them: text
/// scrolled past a view's edges costs no draw commands.
pub fn drawSpan(list: *DrawList, gpa: std.mem.Allocator, run: *const Run, x: f32, y: f32, color: Color, left: f32, right: f32) error{OutOfMemory}!void {
    return drawColored(list, gpa, run, x, y, color, &.{}, left, right);
}

/// Bytes `start..end` of a run's text drawn in `color` (syntax
/// highlighting, say).
pub const Colored = struct { start: u32, end: u32, color: Color };

/// `drawSpan`, each glyph in the color of the range in `ranges` (sorted,
/// not overlapping) holding its byte, `color` outside them.
pub fn drawColored(list: *DrawList, gpa: std.mem.Allocator, run: *const Run, x: f32, y: f32, color: Color, ranges: []const Colored, left: f32, right: f32) error{OutOfMemory}!void {
    // A zero-advance glyph (a combining mark) sits at its base's end and
    // inks over the base: it is drawn exactly when its base is.
    var base_drawn = false;
    for (run.glyphs) |g| {
        const at = x + g.x;
        if (g.advance == 0) {
            if (!base_drawn) continue;
        } else {
            if (at >= right) {
                base_drawn = false; // nor its marks
                if (run.rtl) continue; // x doesn't rise with the byte
                break; // glyphs go left to right
            }
            base_drawn = at + g.advance > left;
            if (!base_drawn) continue;
        }
        try list.commands.append(gpa, .{ .glyph = .{ .font = g.font, .glyph = g.glyph, .size = run.size, .x = at, .y = y, .color = colorAt(ranges, g.byte, color) } });
    }
}

/// The color of the range holding `byte`, else `color`.
fn colorAt(ranges: []const Colored, byte: u32, color: Color) Color {
    // Glyphs come in visual order, not by byte: a search each.
    var lo: usize = 0;
    var hi = ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (ranges[mid].end <= byte) lo = mid + 1 else hi = mid;
    }
    return if (lo < ranges.len and ranges[lo].start <= byte) ranges[lo].color else color;
}

/// Runs kept across frames, keyed by text, size and faces.
pub const Cache = struct {
    gpa: std.mem.Allocator,
    map: std.HashMapUnmanaged(Key, *Entry, KeyContext, std.hash_map.default_max_load_percentage) = .empty,
    /// Runs found cached, and shaped (cache misses): for tests, the
    /// debug log and `stats`.
    hits: u64 = 0,
    misses: u64 = 0,
    /// Runs wrapped (`wrapped` not answered from the cache).
    wraps: u64 = 0,
    /// Runs dropped since the table was last rebuilt (`hash_map.compact`).
    removed: usize = 0,

    /// `faces`: a hash of the faces (ids, ligatures) and the direction.
    const Key = struct { text: []const u8, size: u32, faces: u64 };
    /// A cached run, its text, and its lines at the width last asked for
    /// (`wrapped`).
    const Entry = struct { text: []u8, run: Run, used: bool, lines: []wrap.Line = &.{}, lines_width: f32 = -1 };

    const KeyContext = struct {
        /// Hashes a cache key.
        pub fn hash(_: KeyContext, k: Key) u64 {
            var h = std.hash.Wyhash.init(k.faces);
            h.update(std.mem.asBytes(&k.size));
            h.update(k.text);
            return h.final();
        }
        /// Whether two cache keys are the same.
        pub fn eql(_: KeyContext, a: Key, b: Key) bool {
            return a.size == b.size and a.faces == b.faces and std.mem.eql(u8, a.text, b.text);
        }
    };

    /// An empty cache.
    pub fn init(gpa: std.mem.Allocator) Cache {
        return .{ .gpa = gpa };
    }

    /// Frees the cached runs.
    pub fn deinit(c: *Cache) void {
        var it = c.map.valueIterator();
        while (it.next()) |e| c.free(e.*);
        c.map.deinit(c.gpa);
    }

    fn free(c: *Cache, e: *Entry) void {
        c.gpa.free(e.lines);
        c.gpa.free(e.run.glyphs);
        c.gpa.free(e.text);
        c.gpa.destroy(e);
    }

    /// The run for `text` at `size` in `faces` (paragraph direction
    /// `base`, see `shape`), shaped on first use. Valid until the next
    /// `beginFrame`; the cache keeps its own copy of the text.
    pub fn get(c: *Cache, faces: []const Face, text: []const u8, size: f32, base: ?bidi.Direction) error{OutOfMemory}!*const Run {
        var ids = std.hash.Wyhash.init(0);
        ids.update(&.{if (base) |d| @as(u8, @backingInt(d)) + 1 else 0});
        for (faces) |f| {
            ids.update(std.mem.asBytes(&f.id));
            ids.update(&.{@intFromBool(f.ligatures)});
        }
        const key: Key = .{ .text = text, .size = @bitCast(size), .faces = ids.final() };
        const slot = try c.map.getOrPut(c.gpa, key);
        if (slot.found_existing) {
            c.hits += 1;
            slot.value_ptr.*.used = true;
            return &slot.value_ptr.*.run;
        }
        // Until filled in, the new slot must not stay in the map.
        errdefer _ = c.map.remove(key);
        const e = try c.gpa.create(Entry);
        errdefer c.gpa.destroy(e);
        const copy = try c.gpa.dupe(u8, text);
        errdefer c.gpa.free(copy);
        e.* = .{ .text = copy, .run = try shape(c.gpa, faces, text, size, base), .used = true };
        // The key points at the cache's copy, not the caller's text.
        slot.key_ptr.text = copy;
        slot.value_ptr.* = e;
        c.misses += 1;
        return &e.run;
    }

    /// `run`'s lines no wider than `width` (`wrap.wrap`), kept with it:
    /// wrapped again only when the width changes. `run` must come from
    /// this cache (`get`). The lines are valid until the run is dropped
    /// (`beginFrame`) or wrapped at another width: one width is kept per
    /// text, so copy them before wrapping the same text twice.
    pub fn wrapped(c: *Cache, run: *const Run, width: f32) error{OutOfMemory}![]const wrap.Line {
        const e: *Entry = @alignCast(@fieldParentPtr("run", @constCast(run)));
        if (e.lines_width == width) return e.lines;
        var lines: std.ArrayList(wrap.Line) = .empty;
        defer lines.deinit(c.gpa);
        try wrap.wrap(c.gpa, run, e.text, width, &lines);
        const kept = try lines.toOwnedSlice(c.gpa);
        c.gpa.free(e.lines);
        e.lines = kept;
        e.lines_width = width;
        c.wraps += 1;
        return kept;
    }

    /// Starts a frame: drops the runs the last frame didn't ask for, and
    /// rebuilds the table when the drops pile up (see `hash_map.compact`).
    pub fn beginFrame(c: *Cache) void {
        var it = c.map.iterator();
        while (it.next()) |kv| {
            const e = kv.value_ptr.*;
            if (e.used) {
                e.used = false;
                continue;
            }
            c.map.removeByPtr(kv.key_ptr);
            c.free(e);
            c.removed += 1;
        }
        compact(&c.map, c.gpa, &c.removed);
    }

    /// How many runs are kept.
    pub fn count(c: *const Cache) usize {
        return c.map.count();
    }
};

const testing = std.testing;
const Font = @import("../font/Font.zig");
const TestFont = @import("../font/test_font.zig").TestFont;

// Test font: units per em 1000; 'A' 'B' 'C' are glyphs 1-3 advancing 600,
// anything else is .notdef advancing 500.

test "a run places each code point's glyph and remembers its byte" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 3 }}, "A\u{e9}B", 10, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(17, run.width);
    try testing.expectEqual(4, run.len);
    try testing.expectEqual(10, run.size);
    try testing.expectEqual(3, run.glyphs.len);
    for (run.glyphs, [_]f32{ 0, 6, 11 }, [_]u32{ 0, 1, 3 }, [_]u16{ 1, 0, 2 }) |g, x, byte, glyph| {
        try testing.expectEqual(x, g.x);
        try testing.expectEqual(byte, g.byte);
        try testing.expectEqual(glyph, g.glyph);
        try testing.expectEqual(3, g.font);
    }
    const empty = try shape(testing.allocator, &.{.{ .font = &f, .id = 3 }}, "", 10, null);
    try testing.expectEqual(0, empty.glyphs.len);
    try testing.expectEqual(0, empty.width);
}

test "drawSpan draws only the glyphs that reach into the span" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 3 }}, "A\u{e9}B", 10, null);
    defer testing.allocator.free(run.glyphs);
    // At pen 100: A covers 100..106, é 106..111, B 111..117.
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    for ([_][2]f32{ .{ 105, 112 }, .{ 107, 110 }, .{ 106, 111 }, .{ 0, 100 }, .{ 117, 200 }, .{ 0, 1000 } }, [_][]const u16{ &.{ 1, 0, 2 }, &.{0}, &.{0}, &.{}, &.{}, &.{ 1, 0, 2 } }) |span, want| {
        list.commands.clearRetainingCapacity();
        try drawSpan(&list, testing.allocator, &run, 100, 20, Color.hex(0xffffff), span[0], span[1]);
        try testing.expectEqual(want.len, list.commands.items.len);
        for (list.commands.items, want) |c, glyph| try testing.expectEqual(glyph, c.glyph.glyph);
    }
}

test "drawColored: each glyph in the color of the range holding its byte" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    // A, é (2 bytes), B: bytes 0, 1, 3.
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 3 }}, "A\u{e9}B", 10, null);
    defer testing.allocator.free(run.glyphs);
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    const white = Color.hex(0xffffff);
    const red = Color.hex(0xff0000);
    const blue = Color.hex(0x0000ff);
    // Ranges sorted; bytes outside any are `color`.
    try drawColored(&list, testing.allocator, &run, 100, 20, white, &.{ .{ .start = 1, .end = 3, .color = red }, .{ .start = 3, .end = 9, .color = blue } }, 0, 1000);
    try testing.expectEqual(@as(usize, 3), list.commands.items.len);
    for (list.commands.items, [_]Color{ white, red, blue }) |c, want| try testing.expectEqual(want, c.glyph.color);
    // Cut like drawSpan: only é reaches into 107..110.
    list.commands.clearRetainingCapacity();
    try drawColored(&list, testing.allocator, &run, 100, 20, white, &.{.{ .start = 1, .end = 3, .color = red }}, 107, 110);
    try testing.expectEqual(@as(usize, 1), list.commands.items.len);
    try testing.expectEqual(red, list.commands.items[0].glyph.color);
}

test "drawing a run gives the same commands as drawing the text" {
    var t1: TestFont = .{};
    defer t1.deinit();
    var t2: TestFont = .{};
    defer t2.deinit();
    const primary = try Font.parse(try t1.build(false));
    const emoji = try Font.parse(try t2.build(true));
    const faces = [_]Face{ .{ .font = &primary, .id = 4 }, .{ .font = &emoji, .id = 9 } };
    const text = "A\u{1F600}z\xffB";
    var direct: DrawList = .{};
    defer direct.deinit(testing.allocator);
    const end = try measure.draw(&direct, testing.allocator, &faces, text, 2.5, 30, 10, Color.hex(0xffffff));
    const run = try shape(testing.allocator, &faces, text, 10, null);
    defer testing.allocator.free(run.glyphs);
    var shaped: DrawList = .{};
    defer shaped.deinit(testing.allocator);
    try draw(&shaped, testing.allocator, &run, 2.5, 30, Color.hex(0xffffff));
    try testing.expectEqualSlices(DrawList.Command, direct.commands.items, shaped.commands.items);
    try testing.expectEqual(end - 2.5, run.width);
    try testing.expectEqual(measure.width(&faces, text, 10), run.width);
}

test "the cache shapes once per text, size and faces, and drops what a frame didn't use" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    const other = [_]Face{.{ .font = &f, .id = 1 }};
    var c: Cache = .init(testing.allocator);
    defer c.deinit();

    var buf = "ABC".*;
    const a = try c.get(&faces, &buf, 10, null);
    try testing.expectEqual(a, try c.get(&faces, "ABC", 10, null)); // same bytes, other memory
    try testing.expectEqual(1, c.misses);
    try testing.expectEqual(1, c.hits);
    buf[0] = 'C'; // the caller's text changes; the cached run doesn't
    try testing.expectEqual(1, a.glyphs[0].glyph);
    try testing.expect(a != try c.get(&faces, "ABC", 12, null)); // another size
    try testing.expect(a != try c.get(&other, "ABC", 10, null)); // other faces
    _ = try c.get(&faces, "AB", 10, null);
    try testing.expectEqual(4, c.count());

    c.beginFrame(); // all four were used: kept
    try testing.expectEqual(4, c.count());
    _ = try c.get(&faces, "ABC", 10, null);
    c.beginFrame(); // only "ABC" at 10 was asked for
    try testing.expectEqual(1, c.count());
    try testing.expectEqual(4, c.misses);
    c.beginFrame();
    c.beginFrame(); // nothing asked for
    try testing.expectEqual(0, c.count());
}

test "runs coming and going don't fill the table with tombstones" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    var c: Cache = .init(testing.allocator);
    defer c.deinit();
    var next: u64 = 0;
    for (0..1000) |_| {
        c.beginFrame();
        for (0..50) |_| {
            var buf: [20]u8 = undefined;
            _ = try c.get(&faces, try std.fmt.bufPrint(&buf, "{d}", .{next}), 10, null);
            next += 1;
        }
        try testing.expect(@import("../hash_map.zig").freeSlots(c.map) > 0);
    }
    try testing.expect(c.count() <= 100);
}

test "a kerned pair: the first glyph's advance takes the kerning, so carets and widths agree" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{.{ .font = &sans, .id = 0 }};
    const run = try shape(testing.allocator, &faces, "AV", 20, null);
    defer testing.allocator.free(run.glyphs);
    const k = measure.kern(faces[0], run.glyphs[0].glyph, faces[0], run.glyphs[1].glyph, 20);
    try testing.expect(k < 0);
    try testing.expectEqual(measure.advance(&sans, run.glyphs[0].glyph, 20) + k, run.glyphs[0].advance);
    try testing.expectEqual(run.glyphs[0].advance, run.glyphs[1].x);
    try testing.expectEqual(measure.width(&faces, "AV", 20), run.width);
}

test "code ligatures: JetBrains Mono's arrow keeps a glyph per character; off when the face says so" {
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    const run = try shape(testing.allocator, &.{.{ .font = &mono, .id = 0 }}, "a->b", 20, null);
    defer testing.allocator.free(run.glyphs);
    // Glyphs from hb-shape on the bundled font: a, spacer, arrow, b.
    try testing.expectEqual(4, run.glyphs.len);
    for (run.glyphs, [_]u16{ 189, 1742, 881, 214 }, [_]u32{ 0, 1, 2, 3 }) |g, want, byte| {
        try testing.expectEqual(want, g.glyph);
        try testing.expectEqual(byte, g.byte);
        try testing.expectEqual(12, g.advance); // monospaced, ligature or not
    }
    const plain = try shape(testing.allocator, &.{.{ .font = &mono, .id = 0, .ligatures = false }}, "->", 20, null);
    defer testing.allocator.free(plain.glyphs);
    try testing.expectEqual(mono.glyphIndex('-'), plain.glyphs[0].glyph);
    try testing.expectEqual(mono.glyphIndex('>'), plain.glyphs[1].glyph);
}

test "the cache keeps a run's lines at a width: wrapped once until the width changes" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    var c: Cache = .init(testing.allocator);
    defer c.deinit();
    const r = try c.get(&faces, "AB CA BC", 10, null);
    const lines = try c.wrapped(r, 12);
    try testing.expect(lines.len > 1);
    try testing.expectEqual(1, c.wraps);
    try testing.expectEqual(lines.ptr, (try c.wrapped(r, 12)).ptr); // kept
    try testing.expectEqual(1, c.wraps);
    const wide = try c.wrapped(r, 1000);
    try testing.expectEqual(1, wide.len);
    try testing.expectEqual(2, c.wraps);
    c.beginFrame(); // still used: kept, lines and all
    try testing.expectEqual(1, (try c.wrapped(try c.get(&faces, "AB CA BC", 10, null), 1000)).len);
    try testing.expectEqual(2, c.wraps);
}

test "the cache keeps runs with and without ligatures apart" {
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    var cache: Cache = .init(testing.allocator);
    defer cache.deinit();
    const on = try cache.get(&.{.{ .font = &mono, .id = 0 }}, "->", 20, null);
    const off = try cache.get(&.{.{ .font = &mono, .id = 0, .ligatures = false }}, "->", 20, null);
    try testing.expect(on.glyphs[1].glyph != off.glyphs[1].glyph);
}

test "substitution happens within each face's stretch of text" {
    var t: TestFont = .{};
    defer t.deinit();
    const test_face = try Font.parse(try t.build(false));
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    // 'A' comes from the test font, the arrow from JetBrains Mono.
    const run = try shape(testing.allocator, &.{ .{ .font = &test_face, .id = 1 }, .{ .font = &mono, .id = 2 } }, "A->", 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(1, run.glyphs[0].font);
    try testing.expectEqual(1742, run.glyphs[1].glyph);
    try testing.expectEqual(881, run.glyphs[2].glyph);
}

test "right-to-left text: Hebrew inside Latin is placed right to left, by level" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    // A B א ב C: the Hebrew letters (.notdef here, 5 wide) show as ב א.
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "AB\u{5D0}\u{5D1}C", 10, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expect(run.rtl);
    for (run.glyphs, [_]f32{ 0, 6, 17, 12, 22 }, [_]u8{ 0, 0, 1, 1, 0 }, [_]u32{ 0, 1, 2, 4, 6 }) |g, x, level, byte| {
        try testing.expectEqual(x, g.x);
        try testing.expectEqual(level, g.level);
        try testing.expectEqual(byte, g.byte);
    }
    try testing.expectEqual(28, run.width);
    const ltr = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "ABC", 10, null);
    defer testing.allocator.free(ltr.glyphs);
    try testing.expect(!ltr.rtl);
}

test "right-to-left: brackets mirror, marks stay after their base" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    // A right-to-left paragraph: "(" shows as ")".
    const run = try shape(testing.allocator, &.{.{ .font = &sans, .id = 0 }}, "\u{5D0}(", 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(sans.glyphIndex(')'), run.glyphs[1].glyph);
    try testing.expect(run.glyphs[1].x < run.glyphs[0].x);
    // א with a point (zero advance): the point stays after its base, at
    // its end, as in left-to-right text; ב goes left of them.
    var glyphs = [_]Glyph{
        .{ .font = 0, .glyph = 1, .x = 0, .advance = 6, .byte = 0 },
        .{ .font = 0, .glyph = 2, .x = 0, .advance = 5, .byte = 1, .level = 1 },
        .{ .font = 0, .glyph = 3, .x = 0, .advance = 0, .byte = 3, .level = 1 },
        .{ .font = 0, .glyph = 4, .x = 0, .advance = 5, .byte = 5, .level = 1 },
    };
    try testing.expect(try placeVisually(testing.allocator, &glyphs));
    for (glyphs, [_]f32{ 0, 11, 16, 6 }) |g, x| try testing.expectEqual(x, g.x);
}

test "drawSpan draws right-to-left glyphs in the span wherever they are" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "AB\u{5D0}\u{5D1}C", 10, null);
    defer testing.allocator.free(run.glyphs);
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    // Only ב (12..17) and א (17..22) reach into 13..21; א comes first in
    // the run but sits right of ב.
    try drawSpan(&list, testing.allocator, &run, 0, 0, Color.hex(0xffffff), 13, 21);
    try testing.expectEqual(2, list.commands.items.len);
}

test "a caller can fix the paragraph direction: code stays left to right" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    // "א A": on its own a right-to-left paragraph (A left of א); fixed
    // left to right, א stays first.
    const auto = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "\u{5D0} A", 10, null);
    defer testing.allocator.free(auto.glyphs);
    try testing.expect(auto.glyphs[0].x > auto.glyphs[2].x);
    const ltr = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "\u{5D0} A", 10, .ltr);
    defer testing.allocator.free(ltr.glyphs);
    try testing.expectEqual(0, ltr.glyphs[0].x);
    try testing.expect(ltr.glyphs[2].x > ltr.glyphs[0].x);
    // The cache keeps the two apart.
    var cache: Cache = .init(testing.allocator);
    defer cache.deinit();
    const a = try cache.get(&.{.{ .font = &f, .id = 0 }}, "\u{5D0} A", 10, null);
    const b = try cache.get(&.{.{ .font = &f, .id = 0 }}, "\u{5D0} A", 10, .ltr);
    try testing.expect(a != b);
}

test "right to left: kerning goes between the pair as they show (the left one's advance)" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{.{ .font = &sans, .id = 0 }};
    // RLO A V: shown V A. The pair on screen is (V, A); V, on the left,
    // takes the kerning, and its box ends where A's starts.
    const run = try shape(testing.allocator, &faces, "\u{202E}AV", 20, null);
    defer testing.allocator.free(run.glyphs);
    const a = run.glyphs[run.glyphs.len - 2];
    const v = run.glyphs[run.glyphs.len - 1];
    const k = measure.kern(faces[0], v.glyph, faces[0], a.glyph, 20);
    try testing.expect(k < 0);
    try testing.expectEqual(measure.advance(&sans, a.glyph, 20), a.advance);
    try testing.expectEqual(measure.advance(&sans, v.glyph, 20) + k, v.advance);
    try testing.expectEqual(a.x, v.x + v.advance);
}

test "drawSpan: right to left, a mark of a base outside the span isn't drawn" {
    const glyphs = [_]Glyph{
        .{ .font = 0, .glyph = 1, .x = 0, .advance = 5, .byte = 0, .level = 1 },
        .{ .font = 0, .glyph = 2, .x = 12, .advance = 5, .byte = 2, .level = 1 },
        .{ .font = 0, .glyph = 3, .x = 17, .advance = 0, .byte = 4, .level = 1 },
    };
    const run: Run = .{ .glyphs = &glyphs, .width = 17, .size = 10, .len = 6, .rtl = true };
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    try drawSpan(&list, testing.allocator, &run, 0, 0, Color.hex(0xffffff), 0, 10);
    try testing.expectEqual(1, list.commands.items.len);
}
