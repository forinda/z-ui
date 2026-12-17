// SPDX-License-Identifier: MIT

//! Font variations: one font file drawing a range of weights, widths
//! and slants (OpenType Font Variations).
//!
//! `fvar` lists the font's axes (wght 100..900, wdth, slnt...), each
//! with a default. An instance is a value per axis, normalized to -1..1
//! around the default (`normalize`) and bent by `avar`'s maps, kept as
//! F2Dot14 (`Coords`). Every variation then says how much it applies at
//! those coordinates: a region (a peak per axis, with a start and an
//! end) gives a scalar 0..1 (`axisScalar`), and deltas times scalars are
//! added to the default values:
//!
//! - `gvar`: the points of TrueType outlines, per glyph, as tuples of
//!   packed point numbers and deltas; points a tuple doesn't name get
//!   theirs from their neighbours in the contour (interpolated);
//! - an item variation store (`Store`): rows of deltas over regions,
//!   used by `HVAR` (advance widths, by glyph through a delta-set index
//!   map), `MVAR` (font-wide metrics by tag) and CFF2's `blend`.
//!
//! Fonts are untrusted input: every read is bounds-checked, counts are
//! checked against what's there, and malformed variation data is
//! error.InvalidFont, never a crash.
//!
//! ponytail: no HVAR left side bearings, and no advance from gvar's
//! phantom points (fonts without HVAR keep their default advances); no
//! avar version 2 variations (its segment maps are applied); at most
//! `max_axes` axes are set (more stay at their default); GPOS device
//! tables (variation indexes) aren't applied.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/otvaroverview,
//! .../fvar, .../avar, .../gvar, .../hvar, .../mvar,
//! .../otvarcommonformats (item variation store, delta-set index maps)

const std = @import("std");

/// Most axes an instance sets; later axes stay at their default.
pub const max_axes = 16;

/// Most work a glyph's variations may take (each tuple's axes, and the
/// glyph's points for each tuple that applies): a hostile gvar of
/// thousands of tuples over a big glyph or many axes is `InvalidFont`,
/// not minutes of work.
pub const max_work = 1 << 20;
/// The most region-axis evaluations one item variation store lookup
/// (`Store.delta`, `Store.scalars`) may make: real fonts use a few
/// hundred; past it the lookup varies nothing.
pub const max_region_work = 1 << 14;

/// An instance's normalized coordinates, one per axis in `fvar` order,
/// in F2Dot14 (16384 is 1). All zero: the default instance.
pub const Coords = [max_axes]i16;

/// One of the font's axes (`fvar`), in user units.
pub const Axis = struct {
    tag: [4]u8,
    min: f32,
    default: f32,
    max: f32,
    /// Not meant to be shown in a UI (`HIDDEN_AXIS`).
    hidden: bool,
};

/// A value for one axis, in user units (wght 700).
pub const Setting = struct { tag: [4]u8, value: f32 };

/// `InvalidFont`: variation data that is malformed or past its work
/// budget; `OutOfMemory`: an allocation failed.
pub const Error = error{ InvalidFont, OutOfMemory };

/// How many axes `fvar` lists (0 when it's malformed).
pub fn axisCount(fvar: []const u8) u16 {
    if (be(u16, fvar, 0) != 1) return 0;
    const off = be(u16, fvar, 4) orelse return 0;
    const n = be(u16, fvar, 8) orelse return 0;
    const size = be(u16, fvar, 10) orelse return 0;
    if (size < 20 or @as(u64, off) + @as(u64, n) * size > fvar.len) return 0;
    return n;
}

/// Axis `i` of `fvar`, or null past the last or when its range is
/// backwards (such an axis is never set).
pub fn axis(fvar: []const u8, i: u16) ?Axis {
    if (i >= axisCount(fvar)) return null;
    const at = @as(usize, be(u16, fvar, 4).?) + @as(usize, i) * be(u16, fvar, 10).?;
    const a: Axis = .{
        .tag = fvar[at..][0..4].*,
        .min = fixed(fvar, at + 4),
        .default = fixed(fvar, at + 8),
        .max = fixed(fvar, at + 12),
        .hidden = be(u16, fvar, at + 16).? & 1 != 0,
    };
    if (!(a.min <= a.default and a.default <= a.max)) return null;
    return a;
}

/// The normalized coordinates of `settings` (the last for a tag wins;
/// unknown tags and values that aren't numbers ignored, the rest clamped
/// to their axis), through `avar` when the font has one.
pub fn normalize(fvar: []const u8, avar: ?[]const u8, settings: []const Setting) Coords {
    var c: Coords = @splat(0);
    const n = @min(axisCount(fvar), max_axes);
    for (0..n) |i| {
        const a = axis(fvar, @intCast(i)) orelse continue;
        var v = a.default;
        for (settings) |s| if (std.mem.eql(u8, &s.tag, &a.tag) and std.math.isFinite(s.value)) {
            v = s.value;
        };
        v = std.math.clamp(v, a.min, a.max);
        const norm: f32 = if (v < a.default)
            -(a.default - v) / (a.default - a.min)
        else if (v > a.default)
            (v - a.default) / (a.max - a.default)
        else
            0;
        c[i] = @intFromFloat(@round(std.math.clamp(norm, -1, 1) * 16384));
    }
    if (avar) |t| mapAvar(t, axisCount(fvar), &c);
    return c;
}

/// `avar`'s segment maps, applied to each axis; a map without -1, 0 and
/// 1 in place, or not in order, is skipped, as is the whole table when
/// it is for another number of axes.
fn mapAvar(t: []const u8, axes: u16, c: *Coords) void {
    const major = be(u16, t, 0) orelse return;
    if ((major != 1 and major != 2) or be(u16, t, 6) != axes) return;
    var at: usize = 8;
    for (0..axes) |i| {
        const count = be(u16, t, at) orelse return;
        const pairs = at + 2;
        at = pairs + 4 * @as(usize, count);
        if (at > t.len) return;
        if (i >= max_axes) continue;
        c[i] = mapSegments(t[pairs..at], c[i]) orelse c[i];
    }
}

fn mapSegments(p: []const u8, v: i16) ?i16 {
    const n = p.len / 4;
    if (n < 3) return null;
    var has = [3]bool{ false, false, false };
    for (0..n) |k| {
        const from = be(i16, p, 4 * k).?;
        const to = be(i16, p, 4 * k + 2).?;
        if (k > 0 and from <= be(i16, p, 4 * (k - 1)).?) return null;
        inline for (.{ -16384, 0, 16384 }, 0..) |want, j| if (from == want and to == want) {
            has[j] = true;
        };
    }
    if (!(has[0] and has[1] and has[2])) return null;
    for (1..n) |k| {
        const f0 = be(i16, p, 4 * (k - 1)).?;
        const f1 = be(i16, p, 4 * k).?;
        if (v > f1) continue;
        const t0: f32 = @floatFromInt(be(i16, p, 4 * (k - 1) + 2).?);
        const t1: f32 = @floatFromInt(be(i16, p, 4 * k + 2).?);
        if (f1 == f0) return @intFromFloat(t1);
        const r = t0 + (t1 - t0) * @as(f32, @floatFromInt(@as(i32, v) - f0)) / @as(f32, @floatFromInt(@as(i32, f1) - f0));
        return @intFromFloat(@round(r));
    }
    return v;
}

/// How much a variation applies on one axis at `coord`: 1 at its peak,
/// falling to 0 at its start and end (F2Dot14 all). A peak of 0, or a
/// region that isn't one (backwards, or across 0), doesn't limit it.
pub fn axisScalar(coord: i16, start: i16, peak: i16, end: i16) f32 {
    if (peak == 0 or start > peak or peak > end or (start < 0 and end > 0)) return 1;
    if (coord < start or coord > end) return 0;
    if (coord == peak) return 1;
    const c: f32 = @floatFromInt(coord);
    return if (coord < peak)
        (c - @as(f32, @floatFromInt(start))) / @as(f32, @floatFromInt(@as(i32, peak) - start))
    else
        (@as(f32, @floatFromInt(end)) - c) / @as(f32, @floatFromInt(@as(i32, end) - peak));
}

/// An item variation store: rows of deltas over regions.
pub const Store = struct {
    t: []const u8,

    /// The store at `off` in `table` (null offsets give an empty one).
    pub fn at(table: []const u8, off: usize) Store {
        if (off == 0 or off >= table.len) return .{ .t = &.{} };
        return .{ .t = table[off..] };
    }

    /// The delta of item (`outer`, `inner`) at `coords`; 0 where the
    /// store has no such item.
    pub fn delta(s: Store, coords: *const Coords, outer: u16, inner: u16) f32 {
        const d = s.data(outer) orelse return 0;
        const rc = be(u16, d, 4).?;
        const shape = rowShape(d) orelse return 0;
        if (inner >= be(u16, d, 0).?) return 0;
        const row = 6 + 2 * @as(usize, rc) + @as(usize, inner) * shape.len;
        if (row + shape.len > d.len) return 0;
        if (!s.affordable(rc)) return 0;
        var sum: f32 = 0;
        for (0..rc) |k| {
            const sc = s.regionScalar(be(u16, d, 6 + 2 * k).?, coords);
            if (sc == 0) continue;
            sum += sc * shape.value(d, row, k);
        }
        return sum;
    }

    /// The scalars of item variation data `outer`'s regions at `coords`
    /// into `out`, and how many there are (CFF2's `blend`); null when
    /// there's no such data or more regions than `out` holds.
    pub fn scalars(s: Store, coords: *const Coords, outer: u16, out: []f32) ?usize {
        const d = s.data(outer) orelse return null;
        const rc = be(u16, d, 4).?;
        if (rc > out.len or 6 + 2 * @as(usize, rc) > d.len) return null;
        if (!s.affordable(rc)) return null;
        for (out[0..rc], 0..) |*o, k| o.* = s.regionScalar(be(u16, d, 6 + 2 * k).?, coords);
        return rc;
    }

    fn data(s: Store, outer: u16) ?[]const u8 {
        if (be(u16, s.t, 0) != 1) return null;
        const count = be(u16, s.t, 6) orelse return null;
        if (outer >= count) return null;
        const off = be(u32, s.t, 8 + 4 * @as(usize, outer)) orelse return null;
        if (@as(u64, off) + 6 > s.t.len) return null;
        return s.t[off..];
    }

    /// Whether weighing `regions` regions stays within `max_region_work`
    /// and every axis of theirs is one we set. ponytail: a font of more
    /// than `max_axes` axes varies nothing through its stores.
    fn affordable(s: Store, regions: u16) bool {
        const list = be(u32, s.t, 2) orelse return false;
        const axes = be(u16, s.t, list) orelse return false;
        return axes <= max_axes and @as(u32, regions) * axes <= max_region_work;
    }

    fn regionScalar(s: Store, region: u16, coords: *const Coords) f32 {
        const list = be(u32, s.t, 2) orelse return 0;
        const axes = be(u16, s.t, list) orelse return 0;
        if (region >= (be(u16, s.t, @as(usize, list) + 2) orelse return 0)) return 0;
        const r = @as(usize, list) + 4 + @as(usize, region) * axes * 6;
        if (r + @as(usize, axes) * 6 > s.t.len) return 0;
        var sc: f32 = 1;
        for (0..axes) |a| {
            const coord = if (a < max_axes) coords[a] else 0;
            sc *= axisScalar(coord, be(i16, s.t, r + 6 * a).?, be(i16, s.t, r + 6 * a + 2).?, be(i16, s.t, r + 6 * a + 4).?);
            if (sc == 0) break;
        }
        return sc;
    }

    /// A row's layout: `words` wide values (2 or 4 bytes) then narrow
    /// ones (1 or 2).
    const Shape = struct {
        words: usize,
        long: bool,
        len: usize,

        fn value(sh: Shape, d: []const u8, row: usize, k: usize) f32 {
            const v: i32 = if (k < sh.words)
                (if (sh.long) be(i32, d, row + 4 * k).? else be(i16, d, row + 2 * k).?)
            else if (sh.long)
                be(i16, d, row + 4 * sh.words + 2 * (k - sh.words)).?
            else
                be(i8, d, row + 2 * sh.words + (k - sh.words)).?;
            return @floatFromInt(v);
        }
    };

    fn rowShape(d: []const u8) ?Shape {
        const wc = be(u16, d, 2).?;
        const rc = be(u16, d, 4).?;
        const long = wc & 0x8000 != 0;
        const words = wc & 0x7fff;
        if (words > rc) return null;
        const wide: usize = if (long) 4 else 2;
        return .{ .words = words, .long = long, .len = words * wide + (rc - words) * (wide / 2) };
    }
};

/// Entry `i` of the delta-set index map at `off` in `t`: the item's
/// outer and inner indexes (past the map's end, its last entry).
fn mapIndex(t: []const u8, off: usize, i: u32) ?[2]u16 {
    const format = be(u8, t, off) orelse return null;
    const entry = be(u8, t, off + 1) orelse return null;
    const count: u32 = switch (format) {
        0 => be(u16, t, off + 2) orelse return null,
        1 => be(u32, t, off + 2) orelse return null,
        else => return null,
    };
    if (count == 0) return null;
    const size: usize = ((entry >> 4) & 3) + 1;
    const inner_bits: u5 = @intCast((entry & 0xf) + 1);
    const at = off + @as(usize, if (format == 0) 4 else 6) + @as(usize, @min(i, count - 1)) * size;
    if (at + size > t.len) return null;
    var v: u32 = 0;
    for (t[at..][0..size]) |b| v = (v << 8) | b;
    return .{ @truncate(v >> inner_bits), @truncate(v & ((@as(u32, 1) << inner_bits) - 1)) };
}

/// `HVAR`'s delta for glyph `glyph`'s advance width at `coords`.
pub fn advanceDelta(hvar: []const u8, coords: *const Coords, glyph: u16) f32 {
    if (be(u16, hvar, 0) != 1) return 0;
    const store: Store = .at(hvar, be(u32, hvar, 4) orelse return 0);
    const map = be(u32, hvar, 8) orelse return 0;
    const idx: [2]u16 = if (map == 0) .{ 0, glyph } else mapIndex(hvar, map, glyph) orelse return 0;
    return store.delta(coords, idx[0], idx[1]);
}

/// `MVAR`'s delta for the metric `tag` (hasc, hdsc, hlgp, xhgt, undo,
/// unds...) at `coords`.
pub fn metricDelta(mvar: []const u8, coords: *const Coords, tag: *const [4]u8) f32 {
    if (be(u16, mvar, 0) != 1) return 0;
    const size = be(u16, mvar, 6) orelse return 0;
    const count = be(u16, mvar, 8) orelse return 0;
    const store: Store = .at(mvar, be(u16, mvar, 10) orelse return 0);
    if (size < 8) return 0;
    for (0..count) |k| {
        const r = 12 + k * size;
        if (r + 8 > mvar.len) return 0;
        if (std.mem.eql(u8, mvar[r..][0..4], tag)) return store.delta(coords, be(u16, mvar, r + 4).?, be(u16, mvar, r + 6).?);
    }
    return 0;
}

/// Adds glyph `glyph`'s `gvar` deltas at `coords` to `out` (one per
/// point: the outline's, then four phantom points; a composite's: one
/// per component). `orig` and `ends` (the last point of each contour)
/// let points a tuple doesn't name be inferred from their neighbours;
/// without `ends` (composites) they get none. Nothing for a glyph
/// without variations, or a table for another number of axes.
pub fn glyphDeltas(gpa: std.mem.Allocator, gvar: []const u8, coords: *const Coords, glyph: u16, orig: []const [2]f32, ends: ?[]const u16, out: [][2]f32) Error!void {
    var left: usize = max_work;
    return glyphDeltasWithin(gpa, gvar, coords, glyph, orig, ends, out, &left);
}

/// `glyphDeltas` taking its work from `left`, shared by several calls
/// (a composite's components): `InvalidFont` once it runs out.
pub fn glyphDeltasWithin(gpa: std.mem.Allocator, gvar: []const u8, coords: *const Coords, glyph: u16, orig: []const [2]f32, ends: ?[]const u16, out: [][2]f32, left: *usize) Error!void {
    std.debug.assert(orig.len == out.len);
    const g = glyphData(gvar, glyph) orelse return;
    if (g.len == 0) return;
    const axes = be(u16, gvar, 4).?;
    const n = out.len;
    const head = be(u16, g, 0) orelse return error.InvalidFont;
    const count = head & 0x0fff;
    const ser_off = be(u16, g, 2) orelse return error.InvalidFont;
    if (ser_off > g.len) return error.InvalidFont;
    const ser = g[ser_off..];
    var p: usize = 0;
    var shared: std.ArrayList(u16) = .empty;
    defer shared.deinit(gpa);
    const shared_all = if (head & 0x8000 != 0) try readPoints(gpa, ser, &p, &shared) else true;
    var own: std.ArrayList(u16) = .empty;
    defer own.deinit(gpa);
    const buf = try gpa.alloc([2]f32, n);
    defer gpa.free(buf);
    const touched = try gpa.alloc(bool, n);
    defer gpa.free(touched);
    // Grown to a tuple's entries: a point may be named more than once.
    var xs: std.ArrayList(f32) = .empty;
    defer xs.deinit(gpa);
    var h: usize = 4;
    for (0..count) |_| {
        const size = be(u16, g, h) orelse return error.InvalidFont;
        const idx = be(u16, g, h + 2) orelse return error.InvalidFont;
        h += 4;
        const peak_at: usize = if (idx & 0x8000 != 0) blk: {
            const at = h;
            h += 2 * @as(usize, axes);
            break :blk at;
        } else blk: {
            const shared_count = be(u16, gvar, 6).?;
            if (idx & 0x0fff >= shared_count) return error.InvalidFont;
            break :blk @as(usize, be(u32, gvar, 8).?) + @as(usize, idx & 0x0fff) * 2 * axes;
        };
        const peaks = if (idx & 0x8000 != 0) g else gvar;
        const inter: ?usize = if (idx & 0x4000 != 0) h else null;
        if (inter != null) h += 4 * @as(usize, axes);
        if (h > g.len or peak_at + 2 * @as(usize, axes) > peaks.len) return error.InvalidFont;
        const data_end = p + size;
        if (data_end > ser.len) return error.InvalidFont;
        defer p = data_end;
        // Each tuple's axes count too: a shared peak over thousands of
        // axes costs nothing to name again.
        if (axes > left.*) return error.InvalidFont;
        left.* -= axes;
        var scalar: f32 = 1;
        for (0..axes) |a| {
            const peak = be(i16, peaks, peak_at + 2 * a).?;
            const coord = if (a < max_axes) coords[a] else 0;
            scalar *= if (inter) |i|
                axisScalar(coord, be(i16, g, i + 2 * a).?, peak, be(i16, g, i + 2 * (a + axes)).?)
            else
                axisScalar(coord, @min(0, peak), peak, @max(0, peak));
        }
        if (scalar == 0) continue;
        const d = ser[0..data_end];
        var q = p;
        own.clearRetainingCapacity();
        const all = if (idx & 0x2000 != 0) try readPoints(gpa, d, &q, &own) else shared_all;
        const pts = if (idx & 0x2000 != 0) own.items else shared.items;
        const m = if (all) n else pts.len;
        if (@max(n, m) > left.*) return error.InvalidFont;
        left.* -= @max(n, m);
        try xs.resize(gpa, m);
        try readDeltas(d, &q, xs.items);
        if (all) {
            for (out, xs.items) |*o, x| o[0] += scalar * x;
            try readDeltas(d, &q, xs.items);
            for (out, xs.items) |*o, y| o[1] += scalar * y;
            continue;
        }
        @memset(buf, .{ 0, 0 });
        @memset(touched, false);
        // A point named twice adds both (OpenType: deltas accumulate).
        for (pts, xs.items) |pt, x| if (pt < n) {
            buf[pt][0] += x;
            touched[pt] = true;
        };
        try readDeltas(d, &q, xs.items);
        for (pts, xs.items) |pt, y| if (pt < n) {
            buf[pt][1] += y;
        };
        if (ends) |e| infer(orig, buf, touched, e);
        for (out, buf) |*o, b| {
            o[0] += scalar * b[0];
            o[1] += scalar * b[1];
        }
    }
}

/// Glyph `glyph`'s variation data in `gvar`, or null for none (or a
/// table that isn't one, or is for more axes than it says).
fn glyphData(gvar: []const u8, glyph: u16) ?[]const u8 {
    if (be(u16, gvar, 0) != 1) return null;
    const glyphs = be(u16, gvar, 12) orelse return null;
    const flags = be(u16, gvar, 14) orelse return null;
    const array = be(u32, gvar, 16) orelse return null;
    if (glyph >= glyphs) return null;
    const long = flags & 1 != 0;
    const start: u64 = if (long) be(u32, gvar, 20 + 4 * @as(usize, glyph)) orelse return null else 2 * @as(u64, be(u16, gvar, 20 + 2 * @as(usize, glyph)) orelse return null);
    const end: u64 = if (long) be(u32, gvar, 24 + 4 * @as(usize, glyph)) orelse return null else 2 * @as(u64, be(u16, gvar, 22 + 2 * @as(usize, glyph)) orelse return null);
    if (end < start or array + end > gvar.len) return null;
    return gvar[@intCast(array + start)..@intCast(array + end)];
}

/// Packed point numbers at `d[p.*]` into `list`; true when they mean
/// every point (a count of 0).
fn readPoints(gpa: std.mem.Allocator, d: []const u8, p: *usize, list: *std.ArrayList(u16)) Error!bool {
    const b0 = be(u8, d, p.*) orelse return error.InvalidFont;
    p.* += 1;
    if (b0 == 0) return true;
    var count: usize = b0;
    if (b0 & 0x80 != 0) {
        count = (@as(usize, b0 & 0x7f) << 8) | (be(u8, d, p.*) orelse return error.InvalidFont);
        p.* += 1;
    }
    try list.ensureTotalCapacity(gpa, count);
    var last: u32 = 0;
    while (list.items.len < count) {
        const ctrl = be(u8, d, p.*) orelse return error.InvalidFont;
        p.* += 1;
        const run = @as(usize, ctrl & 0x7f) + 1;
        if (list.items.len + run > count) return error.InvalidFont;
        for (0..run) |_| {
            const v: u32 = if (ctrl & 0x80 != 0) be(u16, d, p.*) orelse return error.InvalidFont else be(u8, d, p.*) orelse return error.InvalidFont;
            p.* += if (ctrl & 0x80 != 0) 2 else 1;
            last += v;
            if (last > 0xffff) return error.InvalidFont;
            list.appendAssumeCapacity(@intCast(last));
        }
    }
    return false;
}

/// Packed deltas at `d[p.*]`, as many as `out` holds.
fn readDeltas(d: []const u8, p: *usize, out: []f32) Error!void {
    var i: usize = 0;
    while (i < out.len) {
        const ctrl = be(u8, d, p.*) orelse return error.InvalidFont;
        p.* += 1;
        const run = @as(usize, ctrl & 0x3f) + 1;
        if (i + run > out.len) return error.InvalidFont;
        const size: usize = switch (ctrl & 0xc0) {
            0x80 => 0,
            0x40 => 2,
            0xc0 => 4,
            else => 1,
        };
        for (out[i..][0..run]) |*o| {
            const v: i32 = switch (size) {
                0 => 0,
                1 => be(i8, d, p.*) orelse return error.InvalidFont,
                2 => be(i16, d, p.*) orelse return error.InvalidFont,
                else => be(i32, d, p.*) orelse return error.InvalidFont,
            };
            p.* += size;
            o.* = @floatFromInt(v);
        }
        i += run;
    }
}

/// Deltas for the points of each contour a tuple doesn't name, from the
/// named ones before and after them (gvar's "inferred deltas"): between
/// their coordinates, interpolated; outside, the nearer one's; both at
/// one coordinate, their delta when they agree, else none.
fn infer(orig: []const [2]f32, buf: [][2]f32, touched: []const bool, ends: []const u16) void {
    var start: usize = 0;
    for (ends) |e| {
        const end = @min(@as(usize, e), buf.len - 1);
        if (end < start) break;
        defer start = end + 1;
        const first = for (start..end + 1) |i| {
            if (touched[i]) break i;
        } else continue;
        var prev = first;
        while (true) {
            var j = if (prev == end) start else prev + 1;
            while (!touched[j]) j = if (j == end) start else j + 1;
            var k = if (prev == end) start else prev + 1;
            while (k != j) : (k = if (k == end) start else k + 1) {
                inline for (0..2) |a| buf[k][a] = between(orig[k][a], orig[prev][a], buf[prev][a], orig[j][a], buf[j][a]);
            }
            prev = j;
            if (j == first) break;
        }
    }
}

fn between(c: f32, c1_in: f32, d1_in: f32, c2_in: f32, d2_in: f32) f32 {
    const swap = c1_in > c2_in;
    const c1 = if (swap) c2_in else c1_in;
    const d1 = if (swap) d2_in else d1_in;
    const c2 = if (swap) c1_in else c2_in;
    const d2 = if (swap) d1_in else d2_in;
    if (c1 == c2) return if (d1 == d2) d1 else 0;
    if (c <= c1) return d1;
    if (c >= c2) return d2;
    return d1 + (d2 - d1) * (c - c1) / (c2 - c1);
}

fn fixed(t: []const u8, off: usize) f32 {
    return @as(f32, @floatFromInt(be(i32, t, off).?)) / 65536.0;
}

fn be(comptime T: type, bytes: []const u8, off: usize) ?T {
    if (off > bytes.len or bytes.len - off < @sizeOf(T)) return null;
    return std.mem.readInt(T, bytes[off..][0..@sizeOf(T)], .big);
}

const testing = std.testing;
const tables = @import("test_font.zig");

test "normalize: user values around the default, clamped, the last setting for a tag; NaN and unknown tags ignored" {
    const fvar = try tables.fvarTable(testing.allocator, &.{ .{ "wght", 100, 400, 900 }, .{ "wdth", 75, 100, 100 } });
    defer testing.allocator.free(fvar);
    try testing.expectEqual(2, axisCount(fvar));
    try testing.expectEqualStrings("wdth", &axis(fvar, 1).?.tag);
    var c = normalize(fvar, null, &.{.{ .tag = "wght".*, .value = 700 }});
    try testing.expectEqual(@as(i16, 9830), c[0]); // 0.6
    try testing.expectEqual(@as(i16, 0), c[1]);
    c = normalize(fvar, null, &.{ .{ .tag = "wght".*, .value = 2000 }, .{ .tag = "wdth".*, .value = 87.5 }, .{ .tag = "slnt".*, .value = 9 } });
    try testing.expectEqual([2]i16{ 16384, -8192 }, c[0..2].*);
    c = normalize(fvar, null, &.{ .{ .tag = "wght".*, .value = 100 }, .{ .tag = "wght".*, .value = std.math.nan(f32) } });
    try testing.expectEqual(@as(i16, -16384), c[0]);
}

test "normalize: avar's segment maps bend the coordinates; a map without -1, 0, 1 is skipped" {
    const fvar = try tables.fvarTable(testing.allocator, &.{ .{ "wght", 100, 400, 900 }, .{ "wdth", 75, 100, 125 } });
    defer testing.allocator.free(fvar);
    const avar = try tables.avarTable(testing.allocator, &.{
        &.{ .{ -1, -1 }, .{ 0, 0 }, .{ 0.5, 0.8 }, .{ 1, 1 } },
        &.{ .{ -1, -1 }, .{ 0.5, 0.8 }, .{ 1, 1 } }, // no 0: skipped
    });
    defer testing.allocator.free(avar);
    const c = normalize(fvar, avar, &.{ .{ .tag = "wght".*, .value = 525 }, .{ .tag = "wdth".*, .value = 112.5 } });
    try testing.expectEqual(@as(i16, 6554), c[0]); // 0.25 halfway to 0.5: 0.4
    try testing.expectEqual(@as(i16, 8192), c[1]);
}

test "axisScalar: 1 at the peak, falling to the start and end; no peak or a region that isn't one doesn't limit" {
    try testing.expectEqual(@as(f32, 1), axisScalar(16384, 0, 16384, 16384));
    try testing.expectEqual(@as(f32, 0.5), axisScalar(8192, 0, 16384, 16384));
    try testing.expectEqual(@as(f32, 0), axisScalar(-8192, 0, 16384, 16384));
    try testing.expectEqual(@as(f32, 0.5), axisScalar(12288, 0, 8192, 16384));
    try testing.expectEqual(@as(f32, 1), axisScalar(-16384, 0, 0, 0));
    try testing.expectEqual(@as(f32, 1), axisScalar(0, -8192, 8192, 16384)); // across 0
    try testing.expectEqual(@as(f32, 1), axisScalar(0, 16384, 8192, 16384)); // backwards
}

test "Store: deltas of words, bytes and long words over regions; HVAR through a map and without; MVAR by tag" {
    const gpa = testing.allocator;
    // Region 0: wght 0..1 peak 1; region 1: wght 0..0.5..1.
    const store = try tables.itemStore(gpa, &.{ .{ 0, 16384, 16384 }, .{ 0, 8192, 16384 } }, &.{
        .{ .regions = &.{ 0, 1 }, .words = 1, .rows = &.{ &.{ 300, -2 }, &.{ -100, 5 } } },
        .{ .regions = &.{ 0, 1 }, .words = 1, .long = true, .rows = &.{&.{ 70000, -300 }} },
    });
    defer gpa.free(store);
    var c: Coords = @splat(0);
    c[0] = 12288; // 0.75: region 0 0.75, region 1 0.5
    const s: Store = .{ .t = store };
    try testing.expectEqual(@as(f32, 224), s.delta(&c, 0, 0));
    try testing.expectEqual(@as(f32, -72.5), s.delta(&c, 0, 1));
    try testing.expectEqual(@as(f32, 52350), s.delta(&c, 1, 0));
    try testing.expectEqual(@as(f32, 0), s.delta(&c, 0, 2));
    try testing.expectEqual(@as(f32, 0), s.delta(&c, 2, 0));
    var sc: [4]f32 = undefined;
    try testing.expectEqual(@as(?usize, 2), s.scalars(&c, 0, &sc));
    try testing.expectEqual([2]f32{ 0.75, 0.5 }, sc[0..2].*);

    const hvar = try tables.hvarTable(gpa, store, null);
    defer gpa.free(hvar);
    try testing.expectEqual(@as(f32, -72.5), advanceDelta(hvar, &c, 1));
    const mapped = try tables.hvarTable(gpa, store, &.{ .{ 1, 0 }, .{ 0, 1 } });
    defer gpa.free(mapped);
    try testing.expectEqual(@as(f32, 52350), advanceDelta(mapped, &c, 0));
    try testing.expectEqual(@as(f32, -72.5), advanceDelta(mapped, &c, 7)); // past the map: its last
    const mvar = try tables.mvarTable(gpa, store, &.{ .{ "hasc", 0, 0 }, .{ "xhgt", 0, 1 } });
    defer gpa.free(mvar);
    try testing.expectEqual(@as(f32, 224), metricDelta(mvar, &c, "hasc"));
    try testing.expectEqual(@as(f32, -72.5), metricDelta(mvar, &c, "xhgt"));
    try testing.expectEqual(@as(f32, 0), metricDelta(mvar, &c, "undo"));
}

test "gvar: every point, named points with the rest inferred along the contour, shared tuples and intermediate regions" {
    const gpa = testing.allocator;
    // A square, then 4 phantom points.
    const orig = [_][2]f32{ .{ 0, 0 }, .{ 100, 0 }, .{ 100, 100 }, .{ 0, 100 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
    const gvar = try tables.gvarTable(gpa, 1, &.{&.{16384}}, &.{&.{
        // Every point, shared peak wght 1.
        .{ .shared = 0, .xs = &.{ 10, 10, 10, 10, 0, 0, 0, 0 }, .ys = &.{ 0, 0, 20, 20, 0, 0, 0, 0 } },
        // Points 0 and 2 only (1 and 3 inferred), its own peak 0.5 between 0 and 1.
        .{ .peak = &.{8192}, .start = &.{0}, .end = &.{16384}, .points = &.{ 0, 2 }, .xs = &.{ -8, 8 }, .ys = &.{ 0, 4 } },
    }});
    defer gpa.free(gvar);
    var c: Coords = @splat(0);
    var out: [8][2]f32 = @splat(.{ 0, 0 });
    try glyphDeltas(gpa, gvar, &c, 0, &orig, &.{3}, &out);
    try testing.expectEqual([2]f32{ 0, 0 }, out[2]);
    c[0] = 8192; // shared at 0.5, the intermediate at its peak
    try glyphDeltas(gpa, gvar, &c, 0, &orig, &.{3}, &out);
    // Point 1 (100, 0): x as point 2 (both at 100), y between 0 and 4: 0
    // (its y is point 0's). Point 3 (0, 100): x as 0's, y as 2's.
    try testing.expectEqual([2]f32{ 5 - 8, 0 }, out[0]);
    try testing.expectEqual([2]f32{ 5 + 8, 0 }, out[1]);
    try testing.expectEqual([2]f32{ 5 + 8, 10 + 4 }, out[2]);
    try testing.expectEqual([2]f32{ 5 - 8, 10 + 4 }, out[3]);
    // A glyph past the table's: nothing; a composite (no ends): only
    // what tuples name, nothing inferred.
    @memset(&out, .{ 0, 0 });
    try glyphDeltas(gpa, gvar, &c, 1, &orig, &.{3}, &out);
    try testing.expectEqual([2]f32{ 0, 0 }, out[0]);
    try glyphDeltas(gpa, gvar, &c, 0, &orig, null, &out);
    try testing.expectEqual([2]f32{ 5, 0 }, out[1]);
    try testing.expectEqual([2]f32{ 5 + 8, 10 + 4 }, out[2]);
}

test "gvar: inferred deltas: references at one coordinate agree or give none; outside them, the nearer one's" {
    // Points 1 and 3 named: x 100 and 0, y 0 and 100.
    const orig = [_][2]f32{ .{ 0, 0 }, .{ 100, 0 }, .{ 100, 100 }, .{ 0, 100 }, .{ 50, 200 } };
    var buf = [_][2]f32{ .{ 0, 0 }, .{ 4, 6 }, .{ 0, 0 }, .{ -4, 2 }, .{ 0, 0 } };
    const touched = [_]bool{ false, true, false, true, false };
    infer(&orig, &buf, &touched, &.{4});
    // Point 2 (100, 100), between 1 and 3: x at 1's end (4), y at 3's (2).
    try testing.expectEqual([2]f32{ 4, 2 }, buf[2]);
    // Point 4 (50, 200), between 3 and 1 (wrapping): x halfway, y past
    // 3's 100: 3's delta.
    try testing.expectEqual([2]f32{ 0, 2 }, buf[4]);
    // Point 0 (0, 0): x at 3's (-4), y at 1's (6).
    try testing.expectEqual([2]f32{ -4, 6 }, buf[0]);
    // References both at x 100: agreeing, their delta; not, none, even
    // for a point outside them.
    var same = [_][2]f32{ .{ 0, 0 }, .{ 5, 0 }, .{ 5, 0 }, .{ 0, 0 } };
    infer(orig[0..4], &same, &.{ false, true, true, false }, &.{3});
    try testing.expectEqual(@as(f32, 5), same[0][0]);
    var differ = [_][2]f32{ .{ 0, 0 }, .{ 5, 0 }, .{ 7, 0 }, .{ 0, 0 } };
    infer(orig[0..4], &differ, &.{ false, true, true, false }, &.{3});
    try testing.expectEqual(@as(f32, 0), differ[0][0]);
}

test "gvar: packed point numbers add up, in bytes and words; packed deltas of bytes, words, longs and zeros" {
    var list: std.ArrayList(u16) = .empty;
    defer list.deinit(testing.allocator);
    // 4 points: a run of 2 bytes (1, +2), a run of 2 words (+300, +1).
    const pts = [_]u8{ 4, 0x01, 1, 2, 0x81, 0x01, 0x2c, 0x00, 0x01 };
    var p: usize = 0;
    try testing.expect(!try readPoints(testing.allocator, &pts, &p, &list));
    try testing.expectEqualSlices(u16, &.{ 1, 3, 303, 304 }, list.items);
    try testing.expectEqual(pts.len, p);
    // 2 bytes, 3 zeros, a word, a long.
    const ds = [_]u8{ 0x01, 0xff, 0x05, 0x82, 0x40, 0x01, 0x00, 0xc0, 0x00, 0x01, 0x00, 0x00 };
    var out: [7]f32 = undefined;
    p = 0;
    try readDeltas(&ds, &p, &out);
    try testing.expectEqual([7]f32{ -1, 5, 0, 0, 0, 256, 65536 }, out);
    try testing.expectEqual(ds.len, p);
}

test "gvar: thousands of tuples over a big glyph are too much work: an error, at once" {
    const gpa = testing.allocator;
    const n = 4096;
    const orig = try gpa.alloc([2]f32, n);
    defer gpa.free(orig);
    @memset(orig, .{ 0, 0 });
    var out: [n][2]f32 = undefined;
    @memset(&out, .{ 0, 0 });
    // 300 tuples each naming point 0 (one delta pair), all at the peak.
    var tuples: [300]tables.Tuple = @splat(.{ .peak = &.{16384}, .points = &.{0}, .xs = &.{1}, .ys = &.{1} });
    var c: Coords = @splat(0);
    c[0] = 16384;
    const gvar = try tables.gvarTable(gpa, 1, &.{}, &.{&tuples});
    defer gpa.free(gvar);
    try testing.expectError(error.InvalidFont, glyphDeltas(gpa, gvar, &c, 0, orig, &.{n - 1}, &out));
    // Fewer fit.
    @memset(&out, .{ 0, 0 });
    const few = try tables.gvarTable(gpa, 1, &.{}, &.{tuples[0..200]});
    defer gpa.free(few);
    try glyphDeltas(gpa, few, &c, 0, orig, &.{n - 1}, &out);
    try testing.expectEqual([2]f32{ 200, 200 }, out[n / 2]);
}

test "gvar: tuples naming a shared peak over thousands of axes are too much work too" {
    const gpa = testing.allocator;
    const axes = 4000;
    const peak = try gpa.alloc(i16, axes);
    defer gpa.free(peak);
    @memset(peak, 0);
    var tuples: [300]tables.Tuple = @splat(.{ .shared = 0, .points = &.{0}, .xs = &.{1}, .ys = &.{1} });
    const gvar = try tables.gvarTable(gpa, axes, &.{peak}, &.{&tuples});
    defer gpa.free(gvar);
    const orig = [_][2]f32{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
    var out: [5][2]f32 = @splat(.{ 0, 0 });
    const c: Coords = @splat(0);
    try testing.expectError(error.InvalidFont, glyphDeltas(gpa, gvar, &c, 0, &orig, &.{0}, &out));
}

test "gvar: truncated or byte-flipped data is an error or nothing, never a crash" {
    const gpa = testing.allocator;
    const orig = [_][2]f32{ .{ 0, 0 }, .{ 100, 0 }, .{ 100, 100 }, .{ 0, 100 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
    const gvar = try tables.gvarTable(gpa, 1, &.{&.{16384}}, &.{&.{
        .{ .shared = 0, .xs = &.{ 10, 300, 10, 10, 0, 0, 0, 0 }, .ys = &.{ 0, 0, 20, -20, 0, 0, 0, 0 } },
        .{ .peak = &.{8192}, .start = &.{0}, .end = &.{16384}, .points = &.{ 0, 2, 300 }, .xs = &.{ -8, 8, 1 }, .ys = &.{ 0, 4, 1 } },
    }});
    defer gpa.free(gvar);
    var c: Coords = @splat(0);
    c[0] = 8192;
    var out: [8][2]f32 = undefined;
    for (0..gvar.len) |cut| {
        @memset(&out, .{ 0, 0 });
        glyphDeltas(gpa, gvar[0..cut], &c, 0, &orig, &.{3}, &out) catch {};
    }
    const copy = try gpa.dupe(u8, gvar);
    defer gpa.free(copy);
    for (0..copy.len) |i| for ([_]u8{ 0xff, 0x80, 0x01 }) |x| {
        @memcpy(copy, gvar);
        copy[i] ^= x;
        @memset(&out, .{ 0, 0 });
        glyphDeltas(gpa, copy, &c, 0, &orig, &.{3}, &out) catch {};
    };
}

test "Store: a lookup's region work is bounded: regions over more axes than are set, or too many regions, vary nothing" {
    const gpa = testing.allocator;
    var c: Coords = @splat(0);
    c[0] = 16384;
    // Regions over 17 axes (fvar's past `max_axes`): every one scanned per
    // region, unbounded by the 16 we set. Axis 0 peaks at 1, the rest 0.
    {
        const store = try tables.itemStore(gpa, &.{.{ 0, 16384, 16384 }}, &.{
            .{ .regions = &.{0}, .words = 1, .rows = &.{&.{100}} },
        });
        defer gpa.free(store);
        const s: Store = .{ .t = store };
        try testing.expectEqual(@as(f32, 100), s.delta(&c, 0, 0));
        var wide: std.ArrayList(u8) = .empty;
        defer wide.deinit(gpa);
        try wide.appendSlice(gpa, store);
        const list = std.mem.readInt(u32, store[2..6], .big);
        std.mem.writeInt(u16, wide.items[list..][0..2], max_axes + 1, .big);
        try wide.appendNTimes(gpa, 0, 6 * max_axes);
        const w: Store = .{ .t = wide.items };
        try testing.expectEqual(@as(f32, 0), w.delta(&c, 0, 0));
        var sc: [4]f32 = undefined;
        try testing.expectEqual(@as(?usize, null), w.scalars(&c, 0, &sc));
    }
    // A row over more regions than a lookup may weigh.
    {
        const n = max_region_work + 1;
        const regions = try gpa.alloc([3]i16, n);
        defer gpa.free(regions);
        @memset(regions, .{ 0, 16384, 16384 });
        const idx = try gpa.alloc(u16, n);
        defer gpa.free(idx);
        for (idx, 0..) |*r, k| r.* = @intCast(k);
        const row = try gpa.alloc(i32, n);
        defer gpa.free(row);
        @memset(row, 1);
        const store = try tables.itemStore(gpa, regions, &.{.{ .regions = idx, .words = 0, .rows = &.{row} }});
        defer gpa.free(store);
        const s: Store = .{ .t = store };
        try testing.expectEqual(@as(f32, 0), s.delta(&c, 0, 0));
    }
}

test "gvar: a point named twice in a tuple takes both deltas; more entries than points is no error" {
    const gpa = testing.allocator;
    const orig = [_][2]f32{ .{ 0, 0 }, .{ 100, 0 }, .{ 100, 100 }, .{ 0, 100 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
    const gvar = try tables.gvarTable(gpa, 1, &.{&.{16384}}, &.{&.{
        .{ .shared = 0, .points = &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .xs = &.{ 3, 4, 0, 0, 0, 0, 0, 0, 0, 0 }, .ys = &.{ 1, 1, 0, 0, 0, 0, 0, 0, 0, 0 } },
    }});
    defer gpa.free(gvar);
    var c: Coords = @splat(0);
    c[0] = 16384;
    var out: [8][2]f32 = @splat(.{ 0, 0 });
    try glyphDeltas(gpa, gvar, &c, 0, &orig, null, &out);
    try testing.expectEqual([2]f32{ 7, 2 }, out[0]);
}

test "avar: a map naming one source coordinate twice is skipped" {
    // (-1,-1) (0,0.5) (0,0) (1,1): 0 would read 0.5.
    var p: [16]u8 = undefined;
    for ([_][2]i16{ .{ -16384, -16384 }, .{ 0, 8192 }, .{ 0, 0 }, .{ 16384, 16384 } }, 0..) |m, k| {
        std.mem.writeInt(i16, p[4 * k ..][0..2], m[0], .big);
        std.mem.writeInt(i16, p[4 * k + 2 ..][0..2], m[1], .big);
    }
    try testing.expectEqual(null, mapSegments(&p, 0));
}
