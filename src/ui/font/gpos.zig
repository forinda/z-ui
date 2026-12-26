// SPDX-License-Identifier: MIT

//! Glyph positioning (GPOS) beyond kerning: where combining marks sit on
//! their base (an acute over an e, a dot under a Vietnamese vowel),
//! marks on marks, glyphs joined pen to pen (Arabic's cursive
//! attachment), and any of those chosen by context.
//!
//! A font's positioning features (`mark`, `mkmk`, `curs`, `dist`,
//! `abvm`, `blwm`, and the script's required feature) name lookups; the
//! lookups apply in the lookup list's order, each across the whole
//! buffer, left to right, as gsub.zig's do. Each glyph ends with a
//! `Position`: how far the pen moves after it, and where it is drawn
//! from its pen position (x and y). Lookup types:
//!
//! 1. single adjustment: a glyph moved, or its advance changed;
//! 2. pair adjustment: the same for two glyphs side by side;
//! 3. cursive attachment: one glyph's exit anchor joined to the next
//!    one's entry anchor, the pen moved to the join, the next glyph
//!    raised or lowered to meet it;
//! 4. mark-to-base: a mark's anchor put on its base's anchor for the
//!    mark's class; the base is the glyph before the marks;
//! 5. mark-to-ligature: the same on a ligature (on the component the
//!    mark went with, else its last);
//! 6. mark-to-mark: a mark on the mark before it;
//! 7, 8. contexts and chained contexts, matched as GSUB's are
//!    (otl.context), applying other lookups inside the match;
//! 9. extension, wrapping any of them.
//!
//! A glyph placed against another (a mark on its base, a cursive glyph
//! on its neighbour) keeps where its anchor put it relative to that
//! glyph; `apply` then works out each one's offset from its own pen,
//! parents first (HarfBuzz's "attachment chains"). Marks (GDEF class 3)
//! take no advance, so a mark sits over its base and the next letter
//! starts after the base, as HarfBuzz zeroes them. Left to right a mark
//! is drawn from the pen after its base; right to left a base and its
//! marks show in reverse, so from the base's own pen (`Options.rtl`),
//! which is how run.zig lays them out.
//!
//! Kerning is kern.zig's (`kern` features, per pair): this file leaves
//! the `kern` feature alone.
//!
//! Lookups are tried only where they can apply: each lookup's subtables'
//! first coverages give the lowest and highest glyph it can start at,
//! and a glyph outside that range isn't tried (a lookup whose range
//! misses the whole buffer isn't walked at all). Latin text without
//! marks walks no mark lookup.
//!
//! Fonts are untrusted: reads are bounds-checked, nested lookups are
//! limited in depth, the search for a mark's base in steps, and the work
//! per call is bounded; malformed data positions nothing.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/gpos,
//! .../chapter2 (lookup flags, contexts), .../gdef
// ponytail: device tables and variation deltas
// are not applied; y advances (vertical text) are read and dropped; a
// glyph attached twice by cursive lookups takes the second join without
// HarfBuzz's re-rooting of its old chain; fonts without GDEF classes
// have no marks (HarfBuzz makes them up from Unicode categories). Kerning
// with context (a `kern` feature's context lookups) is not applied:
// kern.zig reads pairs only.

const std = @import("std");
const Font = @import("Font.zig");
const otl = @import("otl.zig");
const kern = @import("kern.zig");
const gsub = @import("gsub.zig");
const Item = gsub.Item;
const sub = otl.sub;
const be = otl.be;

/// How a glyph is placed against another.
pub const Attach = enum(u2) { none, mark, cursive };

/// A glyph's place, in font units.
pub const Position = struct {
    /// How far the pen moves after the glyph.
    advance: i32 = 0,
    /// Where the glyph is drawn from its pen position; y up.
    x_offset: i32 = 0,
    y_offset: i32 = 0,
    /// While lookups apply: the glyph it's placed against (index
    /// difference; 0: none) and how. `apply` resolves these into the
    /// offsets above and clears them.
    attach: i32 = 0,
    kind: Attach = .none,
};

/// How positioning applies.
pub const Options = struct {
    /// The text's OpenType script tags, as `gsub.Options.script`.
    script: []const [4]u8 = &.{"latn".*},
    /// The text runs right to left: cursive attachment moves the pen
    /// the other way.
    rtl: bool = false,
    /// Marks take no advance (off for the Indic shaper, as HarfBuzz's).
    zero_marks: bool = true,
    /// `kern` applied here too, with the rest (the Indic shaper's; else
    /// kern.zig kerns pair by pair).
    kern: bool = false,
};

/// The positioning features applied (besides the required one), as
/// HarfBuzz turns on for horizontal text, less `kern` (kern.zig's).
const features = [_][4]u8{ "abvm".*, "blwm".*, "curs".*, "dist".*, "mark".*, "mkmk".* };

/// Lookups the features may name.
const max_lookups = 1024;
/// How deep contexts may nest lookups (HarfBuzz allows 6).
const max_depth = 6;
/// Marks a mark's base or ligature search steps over, and the longest
/// attachment chain followed: as many as a context matches.
const max_steps = otl.max_context;

/// Positions `items` (one glyph each, from GSUB) in font `f` into
/// `out` (as long as `items`): advances from `hmtx`, then the GPOS
/// lookups of the positioning features of `options.script`, marks
/// zeroed, attachments resolved into offsets.
pub fn apply(f: *const Font, items: []const Item, out: []Position, options: Options) void {
    _ = applyWork(f, items, out, options);
}

/// `apply`, returning the work done (bounded by the buffer and lookups).
fn applyWork(f: *const Font, items: []const Item, out: []Position, options: Options) u64 {
    std.debug.assert(items.len == out.len);
    for (items, out) |it, *p| p.* = .{ .advance = f.hMetric(it.glyph).advance };
    if (items.len == 0) return 0;
    var c: Ctx = .{
        .list = &.{},
        .gdef = .init(f.tables.gdef),
        .items = items,
        .out = out,
        .rtl = options.rtl,
        .budget = 0,
    };
    var work: u64 = 0;
    if (f.tables.gpos) |table| if (sub(table, 0, be(u16, table, 8) orelse table.len)) |list| {
        var wanted: [max_lookups]u16 = undefined;
        var listed_buf: [max_lookups]u16 = undefined;
        var kern_buf: [max_lookups]u16 = undefined;
        // `kern`'s lookups are kern.zig's (a required `kern` too): one
        // another feature here also names stays here only where
        // `kern.Kerning` doesn't apply it, a lookup of another type than
        // pair adjustment or a fixed-pitch font (run.zig doesn't kern
        // those), so each applies once.
        const feats: []const [4]u8 = if (options.kern) &(features ++ .{"kern".*}) else &features;
        const listed = otl.featureLookups(table, options.script, feats, false, &listed_buf);
        const kerned = otl.featureLookups(table, options.script, &.{"kern".*}, false, &kern_buf);
        const all = otl.featureLookups(table, options.script, feats, true, &wanted);
        var n: usize = 0;
        for (all) |l| if (options.kern or !sortedHas(kerned, l) or (sortedHas(listed, l) and (f.fixed_pitch or !pairLookup(list, l)))) {
            all[n] = l;
            n += 1;
        };
        const lookups = all[0..n];
        var manual_buf: [max_lookups]u16 = undefined;
        const manual = otl.featureLookups(table, options.script, &.{ "mark".*, "mkmk".* }, false, &manual_buf);
        const budget = otl.Lookup.budget(list, lookups, items.len);
        c.list = list;
        c.budget = budget;
        // The buffer's lowest and highest glyph: a lookup that can't
        // start at any glyph in between isn't walked.
        var lo: u16 = 0xffff;
        var hi: u16 = 0;
        for (items) |it| {
            lo = @min(lo, it.glyph);
            hi = @max(hi, it.glyph);
        }
        for (lookups) |index| {
            const range = c.startRange(index) orelse continue;
            if (range[1] < lo or range[0] > hi) continue;
            c.manual_zwj = sortedHas(manual, index);
            var i: usize = 0;
            while (i < items.len and c.budget > 0) {
                const g = items[i].glyph;
                if (g < range[0] or g > range[1]) {
                    i += 1;
                    continue;
                }
                i = c.applyAt(index, i, 0) catch unreachable orelse i + 1; // positioning never allocates
            }
        }
        work = budget - c.budget;
    };
    // Marks take no advance (HarfBuzz zeroes them by GDEF, after GPOS).
    for (items, out) |it, *p| if (options.zero_marks and c.gdef.isMark(it.glyph)) {
        p.advance = 0;
    };
    resolve(out, options.rtl);
    return work;
}

/// Turns attachments into offsets from each glyph's own pen: a mark's
/// offset from its parent's drawn place, less the pen's way from the
/// parent to it; a cursive glyph's y from its parent's. Parents first;
/// a chain longer than `max_steps` is cut (its top stays as it is).
/// Right to left the glyphs show in reverse, so the pen's way from a
/// parent to a mark after it is the advances after the parent up to
/// and with the mark, not the parent's own (as HarfBuzz works it out).
fn resolve(out: []Position, rtl: bool) void {
    for (0..out.len) |start| {
        if (out[start].attach == 0) continue;
        // The way up to a resolved glyph or a root, then down it.
        var path: [max_steps]usize = undefined;
        var n: usize = 0;
        var k = start;
        while (out[k].attach != 0 and n < max_steps) {
            path[n] = k;
            n += 1;
            const parent = @as(i64, @intCast(k)) + out[k].attach;
            if (parent < 0 or parent >= out.len) {
                out[k].attach = 0; // malformed: nothing to hang from
                break;
            }
            k = @intCast(parent);
        }
        while (n > 0) {
            n -= 1;
            const i = path[n];
            const rel = out[i].attach;
            if (rel == 0) continue;
            const j: usize = @intCast(@as(i64, @intCast(i)) + rel);
            const parent = out[j];
            switch (out[i].kind) {
                .mark => {
                    var x = out[i].x_offset +| parent.x_offset;
                    if (rtl) {
                        if (j < i) {
                            for (out[j + 1 .. i + 1]) |p| x +|= p.advance;
                        } else for (out[i + 1 .. j + 1]) |p| x -|= p.advance;
                    } else if (j < i) {
                        for (out[j..i]) |p| x -|= p.advance;
                    } else for (out[i..j]) |p| x +|= p.advance;
                    out[i].x_offset = x;
                    out[i].y_offset +|= parent.y_offset;
                },
                .cursive => out[i].y_offset +|= parent.y_offset,
                .none => {},
            }
            out[i].attach = 0;
            out[i].kind = .none;
        }
    }
}

/// Whether `list` (sorted, as `otl.featureLookups` gives) holds `v`.
/// Whether lookup `index` is pair adjustment, through an extension:
/// what `kern.Kerning` applies.
fn pairLookup(list: []const u8, index: u16) bool {
    const lookup = otl.Lookup.at(list, index) orelse return false;
    const kind, _ = lookup.subtable(0, 9) orelse return false;
    return kind == 2;
}

fn sortedHas(list: []const u16, v: u16) bool {
    return std.sort.binarySearch(u16, list, v, struct {
        fn order(a: u16, b: u16) std.math.Order {
            return std.math.order(a, b);
        }
    }.order) != null;
}

/// State while applying lookups to one buffer.
const Ctx = struct {
    list: []const u8,
    gdef: otl.Gdef,
    items: []const Item,
    out: []Position,
    rtl: bool,
    /// Work left: subtables, rules and glyphs tried.
    budget: u64,
    /// The lookup applied is a `mark` or `mkmk` one: a ZWJ stops the
    /// search for what a mark attaches to, as HarfBuzz's manual joiners.
    manual_zwj: bool = false,

    /// Takes `n` units of work; false when there is no more.
    pub fn spend(c: *Ctx, n: u64) bool {
        if (c.budget < n) {
            c.budget = 0;
            return false;
        }
        c.budget -= n;
        return true;
    }

    /// The buffer.
    /// The glyphs in the buffer: positioning never adds or takes any.
    pub fn live(c: *Ctx) usize {
        return c.glyphs().len;
    }

    pub fn glyphs(c: *Ctx) []const Item {
        return c.items;
    }

    /// The next glyph after `i` that `props` doesn't skip; each glyph
    /// looked at is work, null once there is no more.
    pub fn next(c: *Ctx, props: otl.Props, i: usize) ?usize {
        var j = i + 1;
        while (j < c.items.len) : (j += 1) {
            if (!c.visit()) return null;
            if (!c.items[j].flags.ignorable and !c.gdef.skips(props, c.items[j].glyph)) return j;
        }
        return null;
    }

    /// The previous glyph before `i` that `props` doesn't skip, as `next`.
    pub fn prev(c: *Ctx, props: otl.Props, i: usize) ?usize {
        var j = i;
        while (j > 0) {
            j -= 1;
            if (!c.visit()) return null;
            if (!c.items[j].flags.ignorable and !c.gdef.skips(props, c.items[j].glyph)) return j;
        }
        return null;
    }

    /// A glyph looked at in a search: one unit of work (counted in tests).
    fn visit(c: *Ctx) bool {
        if (@import("builtin").is_test) test_visited += 1;
        return c.spend(1);
    }

    /// The lowest and highest glyph lookup `index` can start at (its
    /// subtables' first coverages); null when none can be read.
    fn startRange(c: *Ctx, index: u16) ?[2]u16 {
        const lookup = otl.Lookup.at(c.list, index) orelse return null;
        var range: ?[2]u16 = null;
        for (0..lookup.count) |k| {
            if (!c.spend(1)) return null;
            const kind, const st = lookup.subtable(k, 9) orelse continue;
            const cov = switch (kind) {
                1...6 => sub(st, 0, be(u16, st, 2) orelse continue),
                7 => otl.contextCoverage(st, false),
                8 => otl.contextCoverage(st, true),
                else => null,
            } orelse continue;
            const b = otl.coverageBounds(cov) orelse continue;
            range = if (range) |r| .{ @min(r[0], b[0]), @max(r[1], b[1]) } else b;
        }
        return range;
    }

    /// Applies lookup `index` at glyph `i` once. Returns where to go on
    /// from, or null when nothing applied.
    pub fn applyAt(c: *Ctx, index: u16, i: usize, depth: u32) error{OutOfMemory}!?usize {
        if (depth > max_depth or !c.spend(1)) return null;
        const lookup = otl.Lookup.at(c.list, index) orelse return null;
        const props = lookup.props;
        if (i >= c.items.len or c.gdef.skips(props, c.items[i].glyph)) return null;
        for (0..lookup.count) |k| {
            if (!c.spend(1)) return null;
            const kind, const st = lookup.subtable(k, 9) orelse continue;
            const done = switch (kind) {
                1 => c.single(st, i),
                2 => c.pair(st, props, i),
                3 => c.cursive(st, props, i),
                4 => c.markToBase(st, i),
                5 => c.markToLigature(st, i),
                6 => c.markToMark(st, props, i),
                7 => try otl.context(c, st, props, i, depth, false),
                8 => try otl.context(c, st, props, i, depth, true),
                else => null,
            };
            if (done) |n| return n;
        }
        return null;
    }

    fn single(c: *Ctx, st: []const u8, i: usize) ?usize {
        const k = otl.coverageIndex(sub(st, 0, be(u16, st, 2) orelse return null) orelse return null, c.items[i].glyph) orelse return null;
        const format = be(u16, st, 4) orelse return null;
        const at: usize = switch (be(u16, st, 0) orelse return null) {
            1 => 6,
            2 => blk: {
                if (k >= (be(u16, st, 6) orelse return null)) return null;
                break :blk 8 + @as(usize, k) * kern.valueSize(format);
            },
            else => return null,
        };
        if (!c.adjust(i, st, at, format)) return null;
        return i + 1;
    }

    fn pair(c: *Ctx, st: []const u8, props: otl.Props, i: usize) ?usize {
        if (!c.spend(1)) return null;
        const j = c.next(props, i) orelse return null;
        const v = kern.pairValues(st, c.items[i].glyph, c.items[j].glyph) orelse return null;
        if (v.first + kern.valueSize(v.format1) + kern.valueSize(v.format2) > v.data.len) return null;
        _ = c.adjust(i, v.data, v.first, v.format1);
        _ = c.adjust(j, v.data, v.second, v.format2);
        // A record for the second glyph: the next pair starts after it.
        return if (v.format2 != 0) j + 1 else j;
    }

    /// Adds the value record of format `format` at `data[at..]` to glyph
    /// `i`'s position; false when it doesn't fit.
    fn adjust(c: *Ctx, i: usize, data: []const u8, at: usize, format: u16) bool {
        if (at + kern.valueSize(format) > data.len) return false;
        var field = at;
        const p = &c.out[i];
        for (0..4) |bit| {
            if (format & (@as(u16, 1) << @intCast(bit)) == 0) continue;
            const v: i32 = be(i16, data, field).?; // fits: checked above
            field += 2;
            switch (bit) {
                // Saturating: aliased subtables can add a value many
                // times over.
                0 => p.x_offset +|= v,
                1 => p.y_offset +|= v,
                2 => p.advance +|= v,
                else => {}, // y advance: vertical text only
            }
        }
        return true;
    }

    fn cursive(c: *Ctx, st: []const u8, props: otl.Props, i: usize) ?usize {
        if (be(u16, st, 0) != 1) return null;
        const cov = sub(st, 0, be(u16, st, 2) orelse return null) orelse return null;
        const count = be(u16, st, 4) orelse return null;
        const this = otl.coverageIndex(cov, c.items[i].glyph) orelse return null;
        if (this >= count) return null;
        const entry = anchorAt(st, st, 6 + 4 * @as(usize, this)) orelse return null;
        if (!c.spend(1)) return null;
        const p = c.prev(props, i) orelse return null;
        const before = otl.coverageIndex(cov, c.items[p].glyph) orelse return null;
        if (before >= count) return null;
        const exit = anchorAt(st, st, 6 + 4 * @as(usize, before) + 2) orelse return null;
        const out = c.out;
        // The pen goes from the earlier glyph's exit to the later one's
        // entry: left to right the earlier glyph's advance ends at its
        // exit and the later one is drawn its entry back; right to left
        // (pen still left to right on screen, glyphs reversed) the other
        // way round.
        // Glyphs the lookup passed over between the two keep their
        // advances (marks lose theirs after GPOS): the one first on
        // screen gives up as much, so the anchors still meet.
        var between: i32 = 0;
        for (p + 1..i) |j| if (!c.gdef.isMark(c.items[j].glyph)) {
            between +|= out[j].advance;
        };
        if (!c.rtl) {
            out[p].advance = (exit[0] +| out[p].x_offset) -| between;
            const d = entry[0] +| out[i].x_offset;
            out[i].advance -|= d;
            out[i].x_offset -|= d;
        } else {
            const d = exit[0] +| out[p].x_offset;
            out[p].advance -|= d;
            out[p].x_offset -|= d;
            out[i].advance = (entry[0] +| out[i].x_offset) -| between;
        }
        // Across: one glyph hangs from the other. The RightToLeft flag
        // (0x1) makes the later glyph the root, as Arabic needs (its
        // last letter sits on the baseline); without it the earlier.
        var child = p;
        var parent = i;
        var y = entry[1] - exit[1];
        if (props.flag & 0x1 == 0) {
            child = i;
            parent = p;
            y = -y;
        }
        out[child].attach = @as(i32, @intCast(parent)) - @as(i32, @intCast(child));
        out[child].kind = .cursive;
        out[child].y_offset = y;
        // The parent hanging from the child would be a loop: cut it.
        if (out[parent].attach == -out[child].attach) {
            out[parent].attach = 0;
            out[parent].kind = .none;
        }
        return i + 1;
    }

    /// Mark-to-base: the base is the glyph before the marks.
    fn markToBase(c: *Ctx, st: []const u8, i: usize) ?usize {
        if (be(u16, st, 0) != 1) return null;
        const mark = c.markRecord(st, i) orelse return null;
        const j = c.beforeMarks(i) orelse return null;
        const base = otl.coverageIndex(sub(st, 0, be(u16, st, 4) orelse return null) orelse return null, c.items[j].glyph) orelse return null;
        const bases = sub(st, 0, be(u16, st, 10) orelse return null) orelse return null;
        const to = rowAnchor(bases, base, mark.classes, mark.class) orelse return null;
        return c.attachMark(i, j, mark.at, to);
    }

    /// Mark-to-ligature: on the component the mark goes with when it was
    /// ligated around (`gsub.ligComp`, its ligature's id the ligature's),
    /// else the last (HarfBuzz's MarkLigPos).
    fn markToLigature(c: *Ctx, st: []const u8, i: usize) ?usize {
        if (be(u16, st, 0) != 1) return null;
        const mark = c.markRecord(st, i) orelse return null;
        const j = c.beforeMarks(i) orelse return null;
        const lig = otl.coverageIndex(sub(st, 0, be(u16, st, 4) orelse return null) orelse return null, c.items[j].glyph) orelse return null;
        const ligs = sub(st, 0, be(u16, st, 10) orelse return null) orelse return null;
        if (lig >= (be(u16, ligs, 0) orelse return null)) return null;
        const attach = sub(ligs, 0, be(u16, ligs, 2 + 2 * @as(usize, lig)) orelse return null) orelse return null;
        const components = be(u16, attach, 0) orelse return null;
        if (components == 0) return null;
        const id = gsub.ligId(c.items[j]);
        const comp = gsub.ligComp(c.items[i]);
        const index = if (id != 0 and id == gsub.ligId(c.items[i]) and comp > 0) @min(components, comp) - 1 else components - 1;
        const to = rowAnchor(attach, index, mark.classes, mark.class) orelse return null;
        return c.attachMark(i, j, mark.at, to);
    }

    /// Mark-to-mark: on the mark just before (by the lookup's mark
    /// filtering set or attachment class, not its ignore flags).
    fn markToMark(c: *Ctx, st: []const u8, props: otl.Props, i: usize) ?usize {
        if (be(u16, st, 0) != 1) return null;
        const mark = c.markRecord(st, i) orelse return null;
        if (!c.spend(1)) return null;
        const j = c.prev(.{ .flag = props.flag & ~@as(u16, 0xe), .set = props.set }, i) orelse return null;
        for (j + 1..i) |k| if (c.stops(k)) return null;
        if (!c.gdef.isMark(c.items[j].glyph)) return null;
        // The two marks of one base, or of one ligature's component; or
        // one of them a ligature of marks (HarfBuzz's MarkMarkPos).
        const id1 = gsub.ligId(c.items[i]);
        const id2 = gsub.ligId(c.items[j]);
        const comp1 = gsub.ligComp(c.items[i]);
        const comp2 = gsub.ligComp(c.items[j]);
        const same = if (id1 == id2) id1 == 0 or comp1 == comp2 else (id1 > 0 and comp1 == 0) or (id2 > 0 and comp2 == 0);
        if (!same) return null;
        const mark2 = otl.coverageIndex(sub(st, 0, be(u16, st, 4) orelse return null) orelse return null, c.items[j].glyph) orelse return null;
        const marks2 = sub(st, 0, be(u16, st, 10) orelse return null) orelse return null;
        const to = rowAnchor(marks2, mark2, mark.classes, mark.class) orelse return null;
        return c.attachMark(i, j, mark.at, to);
    }

    const MarkRecord = struct { class: u16, classes: u16, at: [2]i32 };

    /// Glyph `i`'s mark record in a mark attachment subtable (types 4-6
    /// share the layout: mark coverage at 2, class count at 6, mark
    /// array at 8): its class and anchor.
    fn markRecord(c: *Ctx, st: []const u8, i: usize) ?MarkRecord {
        const k = otl.coverageIndex(sub(st, 0, be(u16, st, 2) orelse return null) orelse return null, c.items[i].glyph) orelse return null;
        const classes = be(u16, st, 6) orelse return null;
        const marks = sub(st, 0, be(u16, st, 8) orelse return null) orelse return null;
        if (k >= (be(u16, marks, 0) orelse return null)) return null;
        const class = be(u16, marks, 2 + 4 * @as(usize, k)) orelse return null;
        if (class >= classes) return null;
        return .{ .class = class, .classes = classes, .at = anchorAt(marks, marks, 2 + 4 * @as(usize, k) + 2) orelse return null };
    }

    /// The glyph before `i` and the marks just before it, at most
    /// `max_steps` back.
    fn beforeMarks(c: *Ctx, i: usize) ?usize {
        var j = i;
        for (0..max_steps) |_| {
            if (j == 0 or !c.spend(1)) return null;
            j -= 1;
            if (c.stops(j) or !c.items[j].flags.ignorable and !c.gdef.isMark(c.items[j].glyph)) return j;
        }
        return null;
    }

    /// Whether glyph `j` is a ZWJ a `mark` or `mkmk` lookup's search
    /// stops at (and attaches nothing to).
    fn stops(c: *const Ctx, j: usize) bool {
        return c.manual_zwj and c.items[j].flags.zwj;
    }

    /// Hangs mark `i` from glyph `j`: anchor `at` on `to`.
    fn attachMark(c: *Ctx, i: usize, j: usize, at: [2]i32, to: [2]i32) usize {
        c.out[i].x_offset = to[0] - at[0];
        c.out[i].y_offset = to[1] - at[1];
        c.out[i].attach = @as(i32, @intCast(j)) - @as(i32, @intCast(i));
        c.out[i].kind = .mark;
        return i + 1;
    }
};

/// The anchor for class `class` in row `row` of an anchor matrix
/// (BaseArray, Mark2Array, a LigatureAttach: a count, then `classes`
/// offsets per row, from the matrix); null when it has none.
fn rowAnchor(matrix: []const u8, row: u16, classes: u16, class: u16) ?[2]i32 {
    if (row >= (be(u16, matrix, 0) orelse return null)) return null;
    return anchorAt(matrix, matrix, 2 + 2 * (@as(usize, row) * classes + class));
}

/// The anchor whose offset (from `base`) is at `data[at..]`: its x and
/// y (formats 1-3; a contour point or device table isn't read); null
/// for a null offset or one that can't be read.
fn anchorAt(base: []const u8, data: []const u8, at: usize) ?[2]i32 {
    const off = be(u16, data, at) orelse return null;
    if (off == 0) return null;
    const a = sub(base, 0, off) orelse return null;
    const format = be(u16, a, 0) orelse return null;
    if (format < 1 or format > 3) return null;
    return .{ be(i16, a, 2) orelse return null, be(i16, a, 4) orelse return null };
}

/// Test-only: glyphs `next` and `prev` looked at.
var test_visited: u64 = 0;

const testing = std.testing;
const test_otl = @import("test_otl.zig");
const bytes = test_otl.bytes;
const coverage = test_otl.coverage;

/// An anchor (format 1): a point in font units.
const Point = [2]i16;

fn anchor(gpa: std.mem.Allocator, p: Point) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 1, @bitCast(p[0]), @bitCast(p[1]) });
    return b.buf.items;
}

/// A value record with XPlacement, YPlacement and XAdvance (format 0x7).
const Value = [3]i16;

/// SinglePos format 1 (one record for all) or 2 (one per glyph).
fn singlePos(gpa: std.mem.Allocator, glyphs: []const u16, values: []const Value) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{if (values.len == 1) 1 else 2});
    const cov = try b.offset();
    try b.u16s(&.{0x7});
    if (values.len != 1) try b.u16s(&.{@intCast(values.len)});
    for (values) |v| for (v) |x| try b.u16s(&.{@bitCast(x)});
    try b.child(cov, 0, try coverage(gpa, glyphs));
    return b.buf.items;
}

/// PairPos format 1: `first` then each of `seconds`, both glyphs' value
/// records (format 0x7 each).
fn pairPos(gpa: std.mem.Allocator, first: u16, seconds: []const struct { u16, Value, Value }) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{1});
    const cov = try b.offset();
    try b.u16s(&.{ 0x7, 0x7, 1 });
    const set = try b.offset();
    try b.child(cov, 0, try coverage(gpa, &.{first}));
    var s = bytes(gpa);
    try s.u16s(&.{@intCast(seconds.len)});
    for (seconds) |r| {
        try s.u16s(&.{r[0]});
        for (r[1]) |x| try s.u16s(&.{@bitCast(x)});
        for (r[2]) |x| try s.u16s(&.{@bitCast(x)});
    }
    try b.child(set, 0, s.buf.items);
    return b.buf.items;
}

/// A mark: its glyph, class and anchor.
const Mark = struct { glyph: u16, class: u16, at: Point };
/// A base (or a mark below another, or a ligature component): its
/// glyph and an anchor per mark class (null: none).
const Base = struct { glyph: u16, anchors: []const ?Point };

/// MarkArray for `marks` (sorted by glyph).
fn markArray(gpa: std.mem.Allocator, marks: []const Mark) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{@intCast(marks.len)});
    var fields: [8]usize = undefined;
    for (marks, 0..) |m, i| {
        try b.u16s(&.{m.class});
        fields[i] = try b.offset();
    }
    for (marks, 0..) |m, i| try b.child(fields[i], 0, try anchor(gpa, m.at));
    return b.buf.items;
}

/// An anchor matrix: per row, an anchor offset per class (BaseArray,
/// Mark2Array, a LigatureAttach's components).
fn anchorRows(gpa: std.mem.Allocator, rows: []const []const ?Point) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{@intCast(rows.len)});
    var fields: [32]?usize = undefined;
    var n: usize = 0;
    for (rows) |row| for (row) |a| {
        fields[n] = if (a == null) blk: {
            try b.u16s(&.{0});
            break :blk null;
        } else try b.offset();
        n += 1;
    };
    n = 0;
    for (rows) |row| for (row) |a| {
        if (fields[n]) |fld| try b.child(fld, 0, try anchor(gpa, a.?));
        n += 1;
    };
    return b.buf.items;
}

/// MarkBasePos (type 4) or MarkMarkPos (type 6), format 1: the same
/// layout. `bases` sorted by glyph.
fn markOn(gpa: std.mem.Allocator, marks: []const Mark, bases: []const Base, classes: u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{1});
    const mc = try b.offset();
    const bc = try b.offset();
    try b.u16s(&.{classes});
    const ma = try b.offset();
    const ba = try b.offset();
    var mg: [8]u16 = undefined;
    for (marks, 0..) |m, i| mg[i] = m.glyph;
    var bg: [8]u16 = undefined;
    var rows: [8][]const ?Point = undefined;
    for (bases, 0..) |x, i| {
        bg[i] = x.glyph;
        rows[i] = x.anchors;
    }
    try b.child(mc, 0, try coverage(gpa, mg[0..marks.len]));
    try b.child(bc, 0, try coverage(gpa, bg[0..bases.len]));
    try b.child(ma, 0, try markArray(gpa, marks));
    try b.child(ba, 0, try anchorRows(gpa, rows[0..bases.len]));
    return b.buf.items;
}

/// MarkLigPos format 1: one ligature, its components' anchors.
fn markLig(gpa: std.mem.Allocator, marks: []const Mark, lig: u16, components: []const []const ?Point, classes: u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{1});
    const mc = try b.offset();
    const lc = try b.offset();
    try b.u16s(&.{classes});
    const ma = try b.offset();
    const la = try b.offset();
    var mg: [8]u16 = undefined;
    for (marks, 0..) |m, i| mg[i] = m.glyph;
    try b.child(mc, 0, try coverage(gpa, mg[0..marks.len]));
    try b.child(lc, 0, try coverage(gpa, &.{lig}));
    try b.child(ma, 0, try markArray(gpa, marks));
    var arr = bytes(gpa);
    try arr.u16s(&.{1});
    const attach = try arr.offset();
    try arr.child(attach, 0, try anchorRows(gpa, components));
    try b.child(la, 0, arr.buf.items);
    return b.buf.items;
}

/// A cursive glyph: its entry and exit anchors (null: none).
const Join = struct { glyph: u16, entry: ?Point, exit: ?Point };

/// CursivePos format 1 (`joins` sorted by glyph).
fn cursive(gpa: std.mem.Allocator, joins: []const Join) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{1});
    const cov = try b.offset();
    try b.u16s(&.{@intCast(joins.len)});
    var fields: [16]?usize = undefined;
    for (joins, 0..) |j, i| for ([_]?Point{ j.entry, j.exit }, 0..) |a, k| {
        fields[2 * i + k] = if (a == null) blk: {
            try b.u16s(&.{0});
            break :blk null;
        } else try b.offset();
    };
    var g: [8]u16 = undefined;
    for (joins, 0..) |j, i| g[i] = j.glyph;
    try b.child(cov, 0, try coverage(gpa, g[0..joins.len]));
    for (joins, 0..) |j, i| for ([_]?Point{ j.entry, j.exit }, 0..) |a, k| {
        if (fields[2 * i + k]) |fld| try b.child(fld, 0, try anchor(gpa, a.?));
    };
    return b.buf.items;
}

/// A GPOS table: one script (`DFLT`) whose default language system has
/// every feature.
fn gposTable(gpa: std.mem.Allocator, feats: []const test_otl.Feature, lookups: []const test_otl.Lookup) ![]const u8 {
    return test_otl.layoutTable(gpa, "DFLT", feats, lookups);
}

/// Glyph classes for the tests: 1..4 bases, 2 a ligature, 5..7 marks.
fn gdef(gpa: std.mem.Allocator) ![]const u8 {
    return test_otl.gdefTable(gpa, &.{ .{ 1, 1, 1 }, .{ 2, 2, 2 }, .{ 3, 4, 1 }, .{ 5, 7, 3 } });
}

/// Positions `glyphs` (bytes 0, 1, 2...) in `f`.
fn positions(gpa: std.mem.Allocator, f: *const Font, glyphs: []const u16, options: Options) ![]Position {
    const items = try gpa.alloc(Item, glyphs.len);
    for (items, glyphs, 0..) |*it, g, i| it.* = .{ .glyph = g, .byte = @intCast(i) };
    const out = try gpa.alloc(Position, glyphs.len);
    apply(f, items, out, options);
    return out;
}

/// A position's advance and drawn offset, for comparing.
fn placed(p: Position) [3]i32 {
    return .{ p.advance, p.x_offset, p.y_offset };
}

fn expectPlaced(want: []const [3]i32, got: []const Position) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqual(w, placed(g));
        try testing.expectEqual(0, g.attach); // resolved
    }
}

test "values that add up past i32 saturate, never overflow (lookups aliased into a long chain)" {
    var out = [_]Position{.{ .x_offset = std.math.maxInt(i32) - 10, .y_offset = std.math.minInt(i32) + 10, .advance = std.math.maxInt(i32) - 10 }};
    var c: Ctx = .{ .list = &.{}, .gdef = .{}, .items = &.{}, .out = &out, .rtl = false, .budget = 100 };
    // Format 0x7: x placement, y placement, x advance; +32767, -32768, +32767.
    const value = [_]u8{ 0x7f, 0xff, 0x80, 0x00, 0x7f, 0xff };
    try testing.expect(c.adjust(0, &value, 0, 0x7));
    try testing.expectEqual(std.math.maxInt(i32), out[0].x_offset);
    try testing.expectEqual(std.math.minInt(i32), out[0].y_offset);
    try testing.expectEqual(std.math.maxInt(i32), out[0].advance);
}

test "a font whose contexts add one glyph's values past i32 shapes, its sums saturated" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // A context of 5 records, each a context of 16,000 records of +32767
    // to the first glyph: 80,000 of them, past i32. Its lookup holds 64
    // copies, which the budget (by subtables) counts over 63 glyphs.
    const inner = try gpa.alloc(test_otl.Rec, 16000);
    @memset(inner, .{ .at = 0, .lookup = 1 });
    const five: [5]test_otl.Rec = @splat(.{ .at = 0, .lookup = 2 });
    const outer = try test_otl.context3(gpa, &.{&.{1}}, &five);
    const copies = try gpa.alloc([]const u8, 64);
    @memset(copies, outer);
    const f = try test_otl.fontWith(gpa, .{
        .gpos = try gposTable(gpa, &.{.{ .tag = "dist", .lookups = &.{0} }}, &.{
            .{ .kind = 7, .subtables = copies },
            .{ .kind = 1, .subtables = &.{try singlePos(gpa, &.{1}, &.{.{ 32767, 32767, 32767 }})} },
            // Last: its 64 KB can't put another's offset out of reach.
            .{ .kind = 7, .subtables = &.{try test_otl.context3(gpa, &.{&.{1}}, inner)} },
        }),
    });
    const glyphs = try gpa.alloc(u16, 63);
    @memset(glyphs, 1);
    const got = try positions(gpa, &f, glyphs, .{});
    try testing.expectEqual(std.math.maxInt(i32), got[0].x_offset);
}

test "without GPOS: advances from hmtx, marks (GDEF class 3) take none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try test_otl.fontWith(gpa, .{ .gdef = try gdef(gpa) });
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, 0, 0 }, .{ 500, 0, 0 } }, try positions(gpa, &f, &.{ 1, 5, 0 }, .{}));
    const g = try test_otl.fontWith(gpa, .{});
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 600, 0, 0 } }, try positions(gpa, &g, &.{ 1, 5 }, .{}));
}

test "single adjustment, formats 1 and 2: a glyph moved, its advance changed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try test_otl.fontWith(gpa, .{ .gpos = try gposTable(gpa, &.{.{ .tag = "dist", .lookups = &.{ 0, 1 } }}, &.{
        .{ .kind = 1, .subtables = &.{try singlePos(gpa, &.{ 1, 2 }, &.{.{ 10, 20, 30 }})} },
        .{ .kind = 1, .subtables = &.{try singlePos(gpa, &.{ 2, 3 }, &.{ .{ 1, 2, 3 }, .{ -5, -6, -7 } })} },
    }) });
    try expectPlaced(&.{ .{ 630, 10, 20 }, .{ 633, 11, 22 }, .{ 593, -5, -6 }, .{ 600, 0, 0 } }, try positions(gpa, &f, &.{ 1, 2, 3, 4 }, .{}));
}

test "pair adjustment: both glyphs' records; the second's moves on past it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try test_otl.fontWith(gpa, .{ .gpos = try gposTable(gpa, &.{.{ .tag = "dist", .lookups = &.{0} }}, &.{
        .{ .kind = 2, .subtables = &.{try pairPos(gpa, 1, &.{ .{ 1, .{ 0, 0, -10 }, .{ 0, 0, 0 } }, .{ 2, .{ 0, 5, -20 }, .{ 7, 0, 0 } } })} },
    }) });
    // The second glyph has a value record, so the next pair starts
    // after it: in 1 1 2 the second 1 doesn't pair with the 2.
    try expectPlaced(&.{ .{ 590, 0, 0 }, .{ 600, 0, 0 }, .{ 600, 0, 0 } }, try positions(gpa, &f, &.{ 1, 1, 2 }, .{}));
    try expectPlaced(&.{ .{ 580, 0, 5 }, .{ 600, 7, 0 }, .{ 590, 0, 0 }, .{ 600, 0, 0 } }, try positions(gpa, &f, &.{ 1, 2, 1, 1 }, .{}));
}

test "a required kern feature is kern.zig's too: applied once, not here as well" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const table = try test_otl.layoutScripts(gpa, &.{.{ .tag = "DFLT", .features = &.{0}, .required = 0 }}, &.{.{ .tag = "kern", .lookups = &.{0} }}, &.{
        .{ .kind = 2, .subtables = &.{try pairPos(gpa, 1, &.{.{ 2, .{ 0, 0, -40 }, .{ 0, 0, 0 } }})} },
    });
    const f = try test_otl.fontWith(gpa, .{ .gpos = table });
    try testing.expectEqual(-40, kern.Kerning.init(&f, &.{"DFLT".*}).pair(1, 2));
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 600, 0, 0 } }, try positions(gpa, &f, &.{ 1, 2 }, .{}));
}

test "a lookup kern and dist both name is applied once: by kern.zig where it kerns, else here" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var f = try test_otl.fontWith(gpa, .{ .gpos = try gposTable(gpa, &.{ .{ .tag = "dist", .lookups = &.{ 0, 1 } }, .{ .tag = "kern", .lookups = &.{ 0, 1 } } }, &.{
        .{ .kind = 2, .subtables = &.{try pairPos(gpa, 1, &.{.{ 2, .{ 0, 0, -40 }, .{ 0, 0, 0 } }})} },
        .{ .kind = 1, .subtables = &.{try singlePos(gpa, &.{2}, &.{.{ 0, 5, 0 }})} },
    }) });
    // The pair lookup is kern.zig's; the single adjustment it doesn't
    // apply stays here.
    try testing.expectEqual(-40, kern.Kerning.init(&f, &.{"DFLT".*}).pair(1, 2));
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 600, 0, 5 } }, try positions(gpa, &f, &.{ 1, 2 }, .{}));
    // A fixed-pitch font isn't kerned: dist's pair applied here.
    f.fixed_pitch = true;
    try expectPlaced(&.{ .{ 560, 0, 0 }, .{ 600, 0, 5 } }, try positions(gpa, &f, &.{ 1, 2 }, .{}));
}

test "kern is kern.zig's: its lookups aren't applied here" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try test_otl.fontWith(gpa, .{ .gpos = try gposTable(gpa, &.{.{ .tag = "kern", .lookups = &.{0} }}, &.{
        .{ .kind = 1, .subtables = &.{try singlePos(gpa, &.{1}, &.{.{ 10, 20, 30 }})} },
    }) });
    try expectPlaced(&.{.{ 600, 0, 0 }}, try positions(gpa, &f, &.{1}, .{}));
}

/// The mark lookups the tests share: lookup 0 mark-to-base (marks 5, 6
/// of class 0 and 1 on bases 1 and 3), lookup 1 mark-to-mark (mark 7
/// on mark 5 or 6), lookup 2 mark-to-ligature (marks on ligature 2).
fn markFont(gpa: std.mem.Allocator, mkmk_flag: u16, set: u16, gdef_table: []const u8) !Font {
    const marks: []const Mark = &.{ .{ .glyph = 5, .class = 0, .at = .{ 100, 500 } }, .{ .glyph = 6, .class = 1, .at = .{ 50, -20 } } };
    return test_otl.fontWith(gpa, .{
        .gpos = try gposTable(gpa, &.{ .{ .tag = "mark", .lookups = &.{ 0, 2 } }, .{ .tag = "mkmk", .lookups = &.{1} } }, &.{
            .{ .kind = 4, .subtables = &.{try markOn(gpa, marks, &.{
                .{ .glyph = 1, .anchors = &.{ .{ 300, 700 }, .{ 300, 0 } } },
                .{ .glyph = 3, .anchors = &.{ .{ 250, 650 }, null } },
            }, 2)} },
            .{ .kind = 6, .flag = mkmk_flag, .set = set, .subtables = &.{try markOn(gpa, &.{.{ .glyph = 7, .class = 0, .at = .{ 0, 0 } }}, &.{
                .{ .glyph = 5, .anchors = &.{.{ 120, 900 }} },
                .{ .glyph = 6, .anchors = &.{.{ 40, -300 }} },
            }, 1)} },
            .{ .kind = 5, .subtables = &.{try markLig(gpa, marks, 2, &.{
                &.{ .{ 100, 700 }, null },
                &.{ .{ 800, 710 }, .{ 800, 0 } },
            }, 2)} },
        }),
        .gdef = gdef_table,
    });
}

test "mark-to-base: the mark's anchor on its base's, past other marks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try markFont(gpa, 0, 0, try gdef(gpa));
    // 1 + 5: drawn at the base's anchor less the mark's, from the mark's
    // pen (the base's end, 600): (300 - 100) - 600, 700 - 500.
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, -400, 200 } }, try positions(gpa, &f, &.{ 1, 5 }, .{}));
    // 1 + 6 + 5: both on the base, each by its class; then another base.
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, -350, 20 }, .{ 0, -400, 200 }, .{ 600, 0, 0 } }, try positions(gpa, &f, &.{ 1, 6, 5, 4 }, .{}));
    // Base 3 has no anchor for class 1: 6 stays where it is.
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, 0, 0 } }, try positions(gpa, &f, &.{ 3, 6 }, .{}));
    // A base the lookup doesn't cover (4), or none at all: nothing.
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, 0, 0 } }, try positions(gpa, &f, &.{ 4, 5 }, .{}));
    try expectPlaced(&.{.{ 0, 0, 0 }}, try positions(gpa, &f, &.{5}, .{}));
}

test "right to left, a mark's offset is from its base's pen, as HarfBuzz gives it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try markFont(gpa, 0, 0, try gdef(gpa));
    // Right to left a base's marks are drawn from its pen (its left
    // edge on screen: run.zig puts them there), so the base's advance
    // isn't taken off: 300 - 100, 700 - 500.
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, 200, 200 } }, try positions(gpa, &f, &.{ 1, 5 }, .{ .rtl = true }));
    // Mark on mark: 5 on the base, 7 on 5 (5's anchor (120, 900)).
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, 200, 200 }, .{ 0, 320, 1100 } }, try positions(gpa, &f, &.{ 1, 5, 7 }, .{ .rtl = true }));
}

test "mark-to-base: a base moved by an earlier lookup takes its marks along" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const marks: []const Mark = &.{.{ .glyph = 5, .class = 0, .at = .{ 100, 500 } }};
    const f = try test_otl.fontWith(gpa, .{
        .gpos = try gposTable(gpa, &.{ .{ .tag = "dist", .lookups = &.{0} }, .{ .tag = "mark", .lookups = &.{1} } }, &.{
            .{ .kind = 1, .subtables = &.{try singlePos(gpa, &.{1}, &.{.{ 15, 25, 0 }})} },
            .{ .kind = 4, .subtables = &.{try markOn(gpa, marks, &.{.{ .glyph = 1, .anchors = &.{.{ 300, 700 }} }}, 1)} },
        }),
        .gdef = try gdef(gpa),
    });
    try expectPlaced(&.{ .{ 600, 15, 25 }, .{ 0, -385, 225 } }, try positions(gpa, &f, &.{ 1, 5 }, .{}));
}

test "mark-to-mark: a mark on the mark before it, and on through its base" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try markFont(gpa, 0, 0, try gdef(gpa));
    // 1 5 7: 5 on the base (-400, 200 from its pen), 7 on 5: 5's anchor
    // (120, 900) from 5's drawn place: -400 + 120, 200 + 900.
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, -400, 200 }, .{ 0, -280, 1100 } }, try positions(gpa, &f, &.{ 1, 5, 7 }, .{}));
    // The mark before must be a mark: 7 right after a base stays.
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, 0, 0 } }, try positions(gpa, &f, &.{ 1, 7 }, .{}));
}

test "mark-to-mark with a mark filtering set: marks outside it are passed over" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // Set 0 = {5, 7}: in 1 5 6 7, mark 6 isn't in it, so 7 goes on 5.
    const sets = try test_otl.gdefFull(gpa, &.{ .{ 1, 1, 1 }, .{ 2, 2, 2 }, .{ 3, 4, 1 }, .{ 5, 7, 3 } }, &.{}, &.{&.{ 5, 7 }});
    const f = try markFont(gpa, 0x10, 0, sets);
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, -400, 200 }, .{ 0, -350, 20 }, .{ 0, -280, 1100 } }, try positions(gpa, &f, &.{ 1, 5, 6, 7 }, .{}));
    // Without the set, 7 goes on 6.
    const g = try markFont(gpa, 0, 0, sets);
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, -400, 200 }, .{ 0, -350, 20 }, .{ 0, -310, -280 } }, try positions(gpa, &g, &.{ 1, 5, 6, 7 }, .{}));
}

test "mark attachment type: marks of another attachment class are passed over" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // Attachment class 1 = {5, 7}, 2 = {6}: a lookup of type 1 (flag
    // 0x0100) skips 6, as the filtering set did.
    const table = try test_otl.gdefFull(gpa, &.{ .{ 1, 1, 1 }, .{ 2, 2, 2 }, .{ 3, 4, 1 }, .{ 5, 7, 3 } }, &.{ .{ 5, 5, 1 }, .{ 6, 6, 2 }, .{ 7, 7, 1 } }, &.{});
    const f = try markFont(gpa, 0x100, 0, table);
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, -400, 200 }, .{ 0, -350, 20 }, .{ 0, -280, 1100 } }, try positions(gpa, &f, &.{ 1, 5, 6, 7 }, .{}));
}

test "mark-to-ligature: on the ligature's last component" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try markFont(gpa, 0, 0, try gdef(gpa));
    // Ligature 2 then 5 (class 0): component 1's anchor (800, 710).
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, 100, 210 } }, try positions(gpa, &f, &.{ 2, 5 }, .{}));
}

test "#823: mark-to-ligature: a mark ligated around goes on its component (lig id and comp); mark-to-mark only within one component" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try markFont(gpa, 0, 0, try gdef(gpa));
    const lig = (3 << 5) | 0x10 | 2; // ligature id 3, two components
    var items = [_]Item{ .{ .glyph = 2, .byte = 0, .lig = lig }, .{ .glyph = 5, .byte = 1, .lig = (3 << 5) | 1 } };
    var out: [2]Position = undefined;
    // Its component 1: (100, 700), the mark drawn from its pen after
    // the ligature's 600: x -600, y 200.
    apply(&f, &items, &out, .{});
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, -600, 200 } }, &out);
    // Another ligature's id: the last component.
    items[1].lig = (4 << 5) | 1;
    apply(&f, &items, &out, .{});
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, 100, 210 } }, &out);
    // A component past the count: the last.
    items[1].lig = (3 << 5) | 9;
    apply(&f, &items, &out, .{});
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 0, 100, 210 } }, &out);
    // mkmk: 7 on 5, both of ligature 3: on the same component only.
    var three = [_]Item{ .{ .glyph = 1, .byte = 0 }, .{ .glyph = 5, .byte = 1, .lig = (3 << 5) | 1 }, .{ .glyph = 7, .byte = 2, .lig = (3 << 5) | 2 } };
    var out3: [3]Position = undefined;
    apply(&f, &three, &out3, .{});
    try testing.expectEqual(@as(i32, 0), out3[2].x_offset + out3[2].y_offset); // not attached
    three[2].lig = (3 << 5) | 1;
    apply(&f, &three, &out3, .{});
    try testing.expect(out3[2].y_offset != 0); // attached
    // A ligature of marks (an id, no component) takes any.
    three[2].lig = (5 << 5) | 0x10 | 2;
    apply(&f, &three, &out3, .{});
    try testing.expect(out3[2].y_offset != 0);
}

test "cursive attachment, left to right: the pen meets the exit, the next glyph meets it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const joins: []const Join = &.{
        .{ .glyph = 3, .entry = .{ 50, 100 }, .exit = .{ 550, 300 } },
        .{ .glyph = 4, .entry = .{ 20, 120 }, .exit = null },
    };
    const f = try test_otl.fontWith(gpa, .{ .gpos = try gposTable(gpa, &.{.{ .tag = "curs", .lookups = &.{0} }}, &.{
        .{ .kind = 3, .subtables = &.{try cursive(gpa, joins)} },
    }), .gdef = try gdef(gpa) });
    // 3 3 4: each 3's advance ends at its exit (550); the next one is
    // drawn its entry back (-50, -20) and its advance shortened by as
    // much; without the RightToLeft flag the later glyph hangs from the
    // earlier: y = exit - entry, added down the chain.
    try expectPlaced(&.{ .{ 550, 0, 0 }, .{ 500, -50, 200 }, .{ 580, -20, 380 } }, try positions(gpa, &f, &.{ 3, 3, 4 }, .{}));
    // 4 has no exit: 4 3 aren't joined.
    try expectPlaced(&.{ .{ 600, 0, 0 }, .{ 600, 0, 0 } }, try positions(gpa, &f, &.{ 4, 3 }, .{}));
}

test "cursive attachment, right to left with the RightToLeft flag: the first glyph hangs from the last" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // Arabic-style: in logical order each glyph's exit (on its left)
    // joins the next one's entry (on its right).
    const joins: []const Join = &.{
        .{ .glyph = 3, .entry = .{ 580, 100 }, .exit = .{ 10, 300 } },
    };
    const f = try test_otl.fontWith(gpa, .{ .gpos = try gposTable(gpa, &.{.{ .tag = "curs", .lookups = &.{0} }}, &.{
        .{ .kind = 3, .flag = 0x1, .subtables = &.{try cursive(gpa, joins)} },
    }), .gdef = try gdef(gpa) });
    // Right to left: the earlier glyph's advance loses its exit x (it
    // is drawn that much left), the later one's ends at its entry. The
    // RightToLeft flag hangs the earlier glyph from the later: y =
    // entry - exit, so the last glyph stays on the baseline.
    try expectPlaced(&.{ .{ 590, -10, -400 }, .{ 570, -10, -200 }, .{ 580, 0, 0 } }, try positions(gpa, &f, &.{ 3, 3, 3 }, .{ .rtl = true }));
}

test "cursive attachment over a skipped glyph with an advance: the anchors still meet, both ways" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const joins: []const Join = &.{.{ .glyph = 3, .entry = .{ 50, 100 }, .exit = .{ 550, 300 } }};
    for ([_]bool{ false, true }) |rtl| {
        // IgnoreLigatures: the ligature (glyph 2, 600 wide) between the
        // two 3s is passed over.
        const f = try test_otl.fontWith(gpa, .{ .gpos = try gposTable(gpa, &.{.{ .tag = "curs", .lookups = &.{0} }}, &.{
            .{ .kind = 3, .flag = 0x4, .subtables = &.{try cursive(gpa, joins)} },
        }), .gdef = try gdef(gpa) });
        const ps = try positions(gpa, &f, &.{ 3, 2, 3 }, .{ .rtl = rtl });
        // Pens on screen: left to right in logical order, or reversed.
        var pen: [3]i32 = undefined;
        var x: i32 = 0;
        for (0..3) |k| {
            const at = if (rtl) 2 - k else k;
            pen[at] = x;
            x += ps[at].advance;
        }
        // The earlier glyph's exit meets the later's entry.
        try testing.expectEqual(pen[0] + ps[0].x_offset + 550, pen[2] + ps[2].x_offset + 50);
    }
}

test "contextual positioning: context and chained context, formats 1-3, through extensions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const classes = try test_otl.classDef(gpa, &.{ .{ 1, 2, 1 }, .{ 3, 4, 2 } });
    const f = try test_otl.fontWith(gpa, .{
        .gpos = try gposTable(gpa, &.{.{ .tag = "dist", .lookups = &.{ 0, 1, 2, 3 } }}, &.{
            // 0: context format 3: in 1 2, the 2 moves up 10.
            .{ .kind = 7, .subtables = &.{try test_otl.context3(gpa, &.{ &.{1}, &.{2} }, &.{.{ .at = 1, .lookup = 4 }})} },
            // 1: chained format 3 inside an extension: 3 after 4, before 1.
            .{ .kind = 9, .subtables = &.{try test_otl.extension(gpa, 8, try test_otl.chain3(gpa, &.{&.{4}}, &.{&.{3}}, &.{&.{1}}, &.{.{ .at = 0, .lookup = 4 }}))} },
            // 2: chained format 1: 4 4 after a 1.
            .{ .kind = 8, .subtables = &.{try test_otl.chainRules(gpa, 1, try coverage(gpa, &.{4}), null, &.{&.{
                .{ .back = &.{1}, .input = &.{4}, .ahead = &.{}, .recs = &.{.{ .at = 1, .lookup = 4 }} },
            }})} },
            // 3: chained format 2: a class-2 glyph before a class-1 glyph.
            .{ .kind = 8, .subtables = &.{try test_otl.chainRules(gpa, 2, try test_otl.coverageRange(gpa, 3, 4), classes, &.{
                &.{},
                &.{},
                &.{.{ .back = &.{}, .input = &.{}, .ahead = &.{1}, .recs = &.{.{ .at = 0, .lookup = 4 }} }},
            })} },
            // 4: y + 10 on 1..4.
            .{ .kind = 1, .subtables = &.{try singlePos(gpa, &.{ 1, 2, 3, 4 }, &.{.{ 0, 10, 0 }})} },
        }),
    });
    const ys = struct {
        fn of(gpa2: std.mem.Allocator, font: *const Font, glyphs: []const u16) ![]i32 {
            const ps = try positions(gpa2, font, glyphs, .{});
            const out = try gpa2.alloc(i32, ps.len);
            for (ps, out) |p, *y| y.* = p.y_offset;
            return out;
        }
    }.of;
    try testing.expectEqualSlices(i32, &.{ 0, 10 }, try ys(gpa, &f, &.{ 1, 2 }));
    try testing.expectEqualSlices(i32, &.{ 0, 0 }, try ys(gpa, &f, &.{ 2, 1 }));
    // 4 3 1: lookup 1 raises 3 (after 4, before 1); lookup 3 raises
    // the class-2 glyph before a class-1 one (3 again).
    try testing.expectEqualSlices(i32, &.{ 0, 20, 0 }, try ys(gpa, &f, &.{ 4, 3, 1 }));
    // 1 4 4: lookup 2 raises the second 4.
    try testing.expectEqualSlices(i32, &.{ 0, 0, 10 }, try ys(gpa, &f, &.{ 1, 4, 4 }));
}

test "a context lookup that calls itself stops" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try test_otl.fontWith(gpa, .{ .gpos = try gposTable(gpa, &.{.{ .tag = "dist", .lookups = &.{0} }}, &.{
        .{ .kind = 8, .subtables = &.{try test_otl.chain3(gpa, &.{}, &.{&.{1}}, &.{}, &.{ .{ .at = 0, .lookup = 0 }, .{ .at = 0, .lookup = 1 } })} },
        .{ .kind = 1, .subtables = &.{try singlePos(gpa, &.{1}, &.{.{ 1, 0, 0 }})} },
    }) });
    const items = try gpa.alloc(Item, 100);
    for (items, 0..) |*it, i| it.* = .{ .glyph = 1, .byte = @intCast(i) };
    const out = try gpa.alloc(Position, 100);
    try testing.expect(applyWork(&f, items, out, .{}) < 100_000);
    // Each glyph: one nested call per level (max_depth), each moving it 1.
    try testing.expect(out[0].x_offset > 0 and out[0].x_offset <= max_depth + 1);
}

test "a lookup that can't start at any glyph of the buffer isn't walked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // 64 mark lookups over marks 5..7, as a big font has; text without
    // marks (glyphs 1..4) costs a range check per lookup, not a try per
    // glyph and lookup.
    var lookups: [64]test_otl.Lookup = undefined;
    var indices: [64]u16 = undefined;
    const st = try markOn(gpa, &.{.{ .glyph = 5, .class = 0, .at = .{ 0, 0 } }}, &.{.{ .glyph = 1, .anchors = &.{.{ 0, 0 }} }}, 1);
    for (&lookups, &indices, 0..) |*l, *x, i| {
        l.* = .{ .kind = 4, .subtables = &.{st} };
        x.* = @intCast(i);
    }
    const f = try test_otl.fontWith(gpa, .{ .gpos = try gposTable(gpa, &.{.{ .tag = "mark", .lookups = &indices }}, &lookups), .gdef = try gdef(gpa) });
    const items = try gpa.alloc(Item, 1000);
    for (items, 0..) |*it, i| it.* = .{ .glyph = @intCast(1 + i % 4), .byte = @intCast(i) };
    const out = try gpa.alloc(Position, items.len);
    try testing.expectEqual(64, applyWork(&f, items, out, .{}));
    // One mark in the text: each lookup tries that glyph alone.
    items[501].glyph = 5; // after a 1
    try testing.expect(applyWork(&f, items, out, .{}) < 64 * 10);
    try testing.expectEqual(-600, out[501].x_offset);
}

test "the search for a mark's base stops after a context's worth of marks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try markFont(gpa, 0, 0, try gdef(gpa));
    // A base, then 100 marks: the first 64 find it; the rest give up.
    var glyphs: [101]u16 = undefined;
    glyphs[0] = 1;
    for (glyphs[1..]) |*g| g.* = 6;
    const ps = try positions(gpa, &f, &glyphs, .{});
    try testing.expectEqual(20, ps[64].y_offset);
    try testing.expectEqual(0, ps[65].y_offset);
}

/// Every lookup type in one table, for the robustness tests.
fn everything(gpa: std.mem.Allocator) ![]const u8 {
    const marks: []const Mark = &.{ .{ .glyph = 5, .class = 0, .at = .{ 100, 500 } }, .{ .glyph = 6, .class = 1, .at = .{ 50, -20 } } };
    return gposTable(gpa, &.{ .{ .tag = "mark", .lookups = &.{ 0, 1, 2, 3, 4, 5, 6 } }, .{ .tag = "curs", .lookups = &.{7} } }, &.{
        .{ .kind = 4, .subtables = &.{try markOn(gpa, marks, &.{.{ .glyph = 1, .anchors = &.{ .{ 300, 700 }, .{ 300, 0 } } }}, 2)} },
        .{ .kind = 6, .flag = 0x10, .set = 0, .subtables = &.{try markOn(gpa, &.{.{ .glyph = 7, .class = 0, .at = .{ 0, 0 } }}, &.{.{ .glyph = 5, .anchors = &.{.{ 120, 900 }} }}, 1)} },
        .{ .kind = 5, .subtables = &.{try markLig(gpa, marks, 2, &.{ &.{ .{ 100, 700 }, null }, &.{ .{ 800, 710 }, .{ 800, 0 } } }, 2)} },
        .{ .kind = 9, .subtables = &.{try test_otl.extension(gpa, 2, try pairPos(gpa, 1, &.{.{ 2, .{ 0, 5, -20 }, .{ 7, 0, 0 } }}))} },
        .{ .kind = 8, .subtables = &.{try test_otl.chain3(gpa, &.{&.{4}}, &.{&.{3}}, &.{&.{1}}, &.{.{ .at = 0, .lookup = 5 }})} },
        .{ .kind = 1, .subtables = &.{try singlePos(gpa, &.{ 1, 2, 3, 4 }, &.{ .{ 0, 10, 0 }, .{ 1, 2, 3 }, .{ 4, 5, 6 }, .{ 7, 8, 9 } })} },
        .{ .kind = 7, .subtables = &.{try test_otl.context3(gpa, &.{ &.{1}, &.{2} }, &.{.{ .at = 1, .lookup = 5 }})} },
        .{ .kind = 3, .flag = 0x1, .subtables = &.{try cursive(gpa, &.{ .{ .glyph = 3, .entry = .{ 50, 100 }, .exit = .{ 550, 300 } }, .{ .glyph = 4, .entry = .{ 20, 120 }, .exit = .{ 9, 9 } } })} },
    });
}

test "truncated, corrupted and random GPOS and GDEF tables never crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const table = try everything(gpa);
    const classes = try test_otl.gdefFull(gpa, &.{ .{ 1, 1, 1 }, .{ 2, 2, 2 }, .{ 3, 4, 1 }, .{ 5, 7, 3 } }, &.{.{ 5, 7, 1 }}, &.{&.{ 5, 7 }});
    const input: []const u16 = &.{ 1, 5, 7, 6, 2, 5, 4, 3, 1, 2, 3, 4, 3, 3, 0, 6, 1 };
    const items = try gpa.alloc(Item, input.len);
    for (items, input, 0..) |*it, g, i| it.* = .{ .glyph = g, .byte = @intCast(i) };
    const out = try gpa.alloc(Position, input.len);
    for (0..table.len) |n| {
        const f = try test_otl.fontWith(gpa, .{ .gpos = table[0..n], .gdef = classes });
        apply(&f, items, out, .{});
        apply(&f, items, out, .{ .rtl = true });
    }
    for (0..classes.len) |n| {
        const f = try test_otl.fontWith(gpa, .{ .gpos = table, .gdef = classes[0..n] });
        apply(&f, items, out, .{});
    }
    var prng: std.Random.DefaultPrng = .init(402);
    const rnd = prng.random();
    const copy = try gpa.dupe(u8, table);
    const gcopy = try gpa.dupe(u8, classes);
    for (0..5000) |_| {
        @memcpy(copy, table);
        @memcpy(gcopy, classes);
        for (0..3) |_| copy[rnd.uintLessThan(usize, copy.len)] = rnd.int(u8);
        gcopy[rnd.uintLessThan(usize, gcopy.len)] = rnd.int(u8);
        const f = try test_otl.fontWith(gpa, .{ .gpos = copy, .gdef = gcopy });
        apply(&f, items, out, .{ .rtl = rnd.boolean() });
    }
    // Random bytes behind a valid header and lists.
    const noise = try gpa.alloc(u8, 512);
    for (0..2000) |_| {
        rnd.bytes(noise);
        @memcpy(noise[0..@min(noise.len, 64)], table[0..64]);
        const f = try test_otl.fontWith(gpa, .{ .gpos = noise, .gdef = noise[rnd.uintLessThan(usize, 256)..] });
        apply(&f, items, out, .{});
    }
}

test "work is bounded even when offsets are shared to make a table huge" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // A chained context whose rule set has 1000 offsets to one rule
    // that fails on its second glyph, 8 times in one lookup.
    var st = bytes(gpa);
    try st.u16s(&.{1});
    const cov = try st.offset();
    try st.u16s(&.{1});
    const set = try st.offset();
    try st.child(cov, 0, try coverage(gpa, &.{1}));
    var rs = bytes(gpa);
    try rs.u16s(&.{1000});
    for (0..1000) |_| try rs.u16s(&.{2 + 2 * 1000});
    try rs.u16s(&.{ 0, 2, 9, 0, 0 }); // no backtrack, input 1 9, no lookahead, no records
    try st.child(set, 0, rs.buf.items);
    var subs: [8][]const u8 = undefined;
    for (&subs) |*x| x.* = st.buf.items;
    const f = try test_otl.fontWith(gpa, .{ .gpos = try gposTable(gpa, &.{.{ .tag = "mark", .lookups = &.{0} }}, &.{.{ .kind = 8, .subtables = &subs }}) });
    const items = try gpa.alloc(Item, 200);
    for (items, 0..) |*it, i| it.* = .{ .glyph = 1, .byte = @intCast(i) };
    const out = try gpa.alloc(Position, items.len);
    try testing.expect(applyWork(&f, items, out, .{}) <= 1_000_000);
}

test "glyphs passed over looking for a neighbour are work: rules looking past the same marks stop" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // 64 pair subtables on glyph 1, ignoring marks, each looking past
    // the same 4000 marks for its second glyph.
    const pp = try pairPos(gpa, 1, &.{.{ 2, .{ 0, 0, -10 }, .{ 0, 0, 0 } }});
    var subs: [8][]const u8 = undefined;
    for (&subs) |*x| x.* = pp;
    const lks: [8]test_otl.Lookup = @splat(.{ .kind = 2, .flag = 0x8, .subtables = &subs });
    const f = try test_otl.fontWith(gpa, .{ .gdef = try gdef(gpa), .gpos = try gposTable(gpa, &.{.{ .tag = "dist", .lookups = &.{ 0, 1, 2, 3, 4, 5, 6, 7 } }}, &lks) });
    const items = try gpa.alloc(Item, 4001);
    for (items, 0..) |*it, i| it.* = .{ .glyph = if (i == 0) 1 else 6, .byte = @intCast(i) };
    const out = try gpa.alloc(Position, items.len);
    test_visited = 0;
    const work = applyWork(&f, items, out, .{});
    try testing.expect(test_visited <= work);
}
