// SPDX-License-Identifier: MIT

//! Pieces the OpenType layout tables (GSUB, GPOS, GDEF) share: coverage
//! tables (which glyphs a subtable applies to, and their index), class
//! definitions (glyph → class), the script → feature → lookup lists
//! (`langSys`, `featureLookups`, `Lookup`), what a lookup's flag skips
//! by GDEF's classes and mark sets (`Gdef`, `Props`), and contexts
//! (`context`: GSUB types 5 and 6, GPOS 7 and 8, the same matching),
//! plus bounds-checked big-endian reads. Malformed data reads as "not
//! covered" or class 0, never out of bounds.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/chapter2,
//! .../gdef

const std = @import("std");
const builtin = @import("builtin");

/// `glyph`'s index in a coverage table, null when not covered.
pub fn coverageIndex(table: []const u8, glyph: u16) ?u16 {
    const format = be(u16, table, 0) orelse return null;
    const n = be(u16, table, 2) orelse return null;
    var lo: usize = 0;
    var hi: usize = n;
    switch (format) {
        1 => while (lo < hi) { // sorted glyphs
            const mid = (lo + hi) / 2;
            const g = be(u16, table, 4 + 2 * mid) orelse return null;
            if (g == glyph) return @intCast(mid);
            if (g < glyph) lo = mid + 1 else hi = mid;
        },
        2 => while (lo < hi) { // sorted ranges: start, end, first index
            const mid = (lo + hi) / 2;
            const at = 4 + 6 * mid;
            const first = be(u16, table, at) orelse return null;
            const last = be(u16, table, at + 2) orelse return null;
            if (glyph < first) {
                hi = mid;
            } else if (glyph > last) {
                lo = mid + 1;
            } else return std.math.add(u16, be(u16, table, at + 4) orelse return null, glyph - first) catch null;
        },
        else => {},
    }
    return null;
}

/// `glyph`'s class in a class definition table; 0 when not listed.
pub fn classOf(table: []const u8, glyph: u16) u16 {
    switch (be(u16, table, 0) orelse return 0) {
        1 => { // a run of classes from a start glyph
            const first = be(u16, table, 2) orelse return 0;
            const n = be(u16, table, 4) orelse return 0;
            if (glyph < first or glyph - first >= n) return 0;
            return be(u16, table, 6 + 2 * @as(usize, glyph - first)) orelse 0;
        },
        2 => { // sorted ranges: start, end, class
            var lo: usize = 0;
            var hi: usize = be(u16, table, 2) orelse return 0;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const at = 4 + 6 * mid;
                const first = be(u16, table, at) orelse return 0;
                const last = be(u16, table, at + 2) orelse return 0;
                if (glyph < first) {
                    hi = mid;
                } else if (glyph > last) {
                    lo = mid + 1;
                } else return be(u16, table, at + 4) orelse 0;
            }
            return 0;
        },
        else => return 0,
    }
}

/// The default language system of a GSUB or GPOS table's script for
/// the text: the first of `tags` the font has, else `DFLT`, else the
/// misspelt `dflt` some fonts have, else `latn` (old fonts put every
/// script's features there), as HarfBuzz picks; null when the font has
/// none of them or the script has no default language system.
pub fn langSys(table: []const u8, tags: []const [4]u8) ?[]const u8 {
    const scripts = sub(table, 0, be(u16, table, 4) orelse return null) orelse return null;
    const n = be(u16, scripts, 0) orelse return null;
    const fallback = [_][4]u8{ "DFLT".*, "dflt".*, "latn".* };
    for ([_][]const [4]u8{ tags, &fallback }) |list| for (list) |want| {
        for (0..n) |i| {
            const rec = 2 + 6 * i;
            if (rec + 6 > scripts.len) break;
            if (!std.mem.eql(u8, scripts[rec..][0..4], &want)) continue;
            const script = sub(scripts, 0, be(u16, scripts, rec + 4).?) orelse return null;
            const off = be(u16, script, 0) orelse return null;
            if (off == 0) return null;
            return sub(script, 0, off);
        }
    };
    return null;
}

/// The first of `tags` `table` has a script record for (no fallback),
/// or null.
pub fn chosenScript(table: []const u8, tags: []const [4]u8) ?[4]u8 {
    const scripts = sub(table, 0, be(u16, table, 4) orelse return null) orelse return null;
    const n = be(u16, scripts, 0) orelse return null;
    for (tags) |want| for (0..n) |i| {
        const rec = 2 + 6 * i;
        if (rec + 6 > scripts.len) break;
        if (std.mem.eql(u8, scripts[rec..][0..4], &want)) return want;
    };
    return null;
}

/// The lookups of the features `table`'s language system for `tags`
/// (`langSys`) names whose tag is in `want`, and its required feature's
/// when `required`; sorted, each once, at most `out.len`.
pub fn featureLookups(table: []const u8, tags: []const [4]u8, want: []const [4]u8, required: bool, out: []u16) []u16 {
    const features = sub(table, 0, be(u16, table, 6) orelse return out[0..0]) orelse return out[0..0];
    const feature_count = be(u16, features, 0) orelse return out[0..0];
    const lang = langSys(table, tags) orelse return out[0..0];
    const required_index = be(u16, lang, 2) orelse return out[0..0];
    const listed = be(u16, lang, 4) orelse return out[0..0];
    var n: usize = 0;
    for (0..@as(usize, listed) + 1) |k| {
        // The required feature (if any), then the listed ones.
        const index = if (k == 0) required_index else be(u16, lang, 6 + 2 * (k - 1)) orelse break;
        if (index >= feature_count) continue; // 0xffff: no required feature
        const rec = 2 + 6 * @as(usize, index);
        if (rec + 6 > features.len) continue;
        if (!(k == 0 and required) and !hasTag(want, features[rec..][0..4])) continue;
        const feature = sub(features, 0, be(u16, features, rec + 4).?) orelse continue;
        const m = be(u16, feature, 2) orelse continue;
        for (0..m) |j| {
            if (n == out.len) break;
            out[n] = be(u16, feature, 4 + 2 * j) orelse break;
            n += 1;
        }
    }
    std.mem.sort(u16, out[0..n], {}, std.sort.asc(u16));
    var w: usize = 0;
    for (out[0..n], 0..) |v, i| {
        if (i > 0 and out[i - 1] == v) continue; // named twice: once
        out[w] = v;
        w += 1;
    }
    return out[0..w];
}

fn hasTag(list: []const [4]u8, tag: *const [4]u8) bool {
    for (list) |t| if (std.mem.eql(u8, &t, tag)) return true;
    return false;
}

/// How a lookup matches: its flag (which glyph classes it skips, mark
/// attachment type, right to left for cursive attachment) and the mark
/// filtering set it names when the flag has UseMarkFilteringSet.
pub const Props = struct { flag: u16 = 0, set: u16 = 0 };

/// A lookup of a lookup list.
pub const Lookup = struct {
    data: []const u8,
    /// Its type, as written (an extension's is 7 in GSUB, 9 in GPOS).
    kind: u16,
    props: Props,
    count: u16,

    /// Lookup `index` of lookup list `list`; null when it isn't there.
    pub fn at(list: []const u8, index: u16) ?Lookup {
        if (index >= (be(u16, list, 0) orelse return null)) return null;
        const data = sub(list, 0, be(u16, list, 2 + 2 * @as(usize, index)) orelse return null) orelse return null;
        const flag = be(u16, data, 2) orelse return null;
        const count = be(u16, data, 4) orelse return null;
        const set = if (flag & 0x10 != 0) be(u16, data, 6 + 2 * @as(usize, count)) orelse return null else 0;
        return .{ .data = data, .kind = be(u16, data, 0).?, .props = .{ .flag = flag, .set = set }, .count = count };
    }

    /// The work budget of applying `lookups` of `list` to `len` glyphs:
    /// real fonts try a handful of subtables and rules per glyph and
    /// lookup or subtable (Noto Sans Balinese's `dist`: 337 subtables);
    /// a font built to make far more work stops there. A lookup counts
    /// the subtables its bytes can hold, at most `max_subtables`.
    pub fn budget(list: []const u8, lookups: []const u16, len: usize) u64 {
        var units: u64 = lookups.len;
        for (lookups) |index| if (at(list, index)) |l| {
            units += @min(l.count, (l.data.len -| 6) / 2, max_subtables);
        };
        return 4096 +| 64 *| units *| len;
    }

    /// The most subtables of a lookup the budget counts.
    pub const max_subtables = 512;

    /// Subtable `k` and its type, an extension (lookup type `ext`: 7 in
    /// GSUB, 9 in GPOS) seen through; null when unreadable.
    pub fn subtable(l: Lookup, k: usize, ext: u16) ?struct { u16, []const u8 } {
        const st = sub(l.data, 0, be(u16, l.data, 6 + 2 * k) orelse return null) orelse return null;
        if (l.kind != ext) return .{ l.kind, st };
        if (be(u16, st, 0) != 1) return null;
        const real = be(u16, st, 2) orelse return null;
        if (real == ext) return null;
        return .{ real, sub(st, 0, be(u32, st, 4) orelse return null) orelse return null };
    }
};

/// A font's GDEF: glyph classes (1 base, 2 ligature, 3 mark, 4
/// component), mark attachment classes and mark glyph sets, which say
/// what a lookup's flag skips. A font without GDEF skips nothing.
pub const Gdef = struct {
    classes: ?[]const u8 = null,
    attach: ?[]const u8 = null,
    sets: ?[]const u8 = null,

    /// GDEF table `table` (null: none).
    pub fn init(table: ?[]const u8) Gdef {
        const t = table orelse return .{};
        const minor = be(u16, t, 2) orelse return .{};
        return .{ .classes = offset(t, 4), .attach = offset(t, 10), .sets = if (minor >= 2) offset(t, 12) else null };
    }

    fn offset(t: []const u8, at: usize) ?[]const u8 {
        const o = be(u16, t, at) orelse return null;
        return if (o == 0) null else sub(t, 0, o);
    }

    /// `glyph`'s glyph class; 0 when unlisted.
    pub fn class(g: Gdef, glyph: u16) u16 {
        return classOf(g.classes orelse return 0, glyph);
    }

    /// Whether `glyph` is a mark (glyph class 3).
    pub fn isMark(g: Gdef, glyph: u16) bool {
        return g.class(glyph) == 3;
    }

    /// Whether a lookup with `props` skips `glyph` while matching: the
    /// classes its flag ignores, and marks outside its mark filtering
    /// set or attachment class.
    pub fn skips(g: Gdef, props: Props, glyph: u16) bool {
        const flag = props.flag;
        if (flag & 0xff1e == 0) return false;
        const c = g.class(glyph);
        if ((flag & 0x2 != 0 and c == 1) or (flag & 0x4 != 0 and c == 2) or (flag & 0x8 != 0 and c == 3)) return true;
        if (c != 3) return false;
        if (flag & 0x10 != 0) return !g.inSet(props.set, glyph);
        if (flag & 0xff00 != 0) return classOf(g.attach orelse return true, glyph) != flag >> 8;
        return false;
    }

    /// Whether `glyph` is in mark glyph set `set`.
    fn inSet(g: Gdef, set: u16, glyph: u16) bool {
        const sets = g.sets orelse return false;
        if (be(u16, sets, 0) != 1 or set >= (be(u16, sets, 2) orelse return false)) return false;
        const cov = sub(sets, 0, be(u32, sets, 4 + 4 * @as(usize, set)) orelse return false) orelse return false;
        return coverageIndex(cov, glyph) != null;
    }
};

/// The first and last glyph a coverage table lists; null when it lists
/// none or can't be read. A cheap bound: a glyph outside it isn't
/// covered.
pub fn coverageBounds(table: []const u8) ?[2]u16 {
    const n = be(u16, table, 2) orelse return null;
    if (n == 0) return null;
    return switch (be(u16, table, 0) orelse return null) {
        1 => .{ be(u16, table, 4) orelse return null, be(u16, table, 4 + 2 * (@as(usize, n) - 1)) orelse return null },
        2 => .{ be(u16, table, 4) orelse return null, be(u16, table, 4 + 6 * (@as(usize, n) - 1) + 2) orelse return null },
        else => null,
    };
}

/// Most glyphs one context matches (input, backtrack or lookahead).
pub const max_context = 64;

/// Contexts (GSUB 5, GPOS 7) and chained contexts (GSUB 6, GPOS 8),
/// formats 1-3, at glyph `i`: a match applies the nested lookups. `c` is
/// the table's state: `glyphs()` (items with a `glyph`), `next(props,
/// i)`/`prev(props, i)` (the neighbours `props` doesn't skip),
/// `spend(n)` (false when out of work), and `applyAt(lookup, i, depth)`
/// (a nested lookup, null when it didn't apply). Returns where to go on
/// from, or null when nothing matched.
pub fn context(c: anytype, st: []const u8, props: Props, i: usize, depth: u32, chained: bool) error{OutOfMemory}!?usize {
    const glyph = c.glyphs()[i].glyph;
    switch (be(u16, st, 0) orelse return null) {
        1, 2 => |format| {
            const k = coverageIndex(sub(st, 0, be(u16, st, 2) orelse return null) orelse return null, glyph) orelse return null;
            // Format 2: class definitions (chained: backtrack, input, lookahead).
            var defs: [3]?[]const u8 = .{ null, null, null };
            var sets_at: usize = 4;
            if (format == 2) {
                const nd: usize = if (chained) 3 else 1;
                for (0..nd) |d| {
                    const o = be(u16, st, 4 + 2 * d) orelse return null;
                    defs[d] = if (o == 0) null else sub(st, 0, o);
                }
                if (!chained) defs = .{ defs[0], defs[0], defs[0] };
                sets_at = 4 + 2 * nd;
            }
            const which: u16 = if (format == 2) classIn(defs[1], glyph) else k;
            if (which >= (be(u16, st, sets_at) orelse return null)) return null;
            const set_off = be(u16, st, sets_at + 2 + 2 * @as(usize, which)) orelse return null;
            if (set_off == 0) return null;
            const set = sub(st, 0, set_off) orelse return null;
            const rules = be(u16, set, 0) orelse return null;
            for (0..rules) |r| {
                if (!c.spend(1)) return null;
                const rule = sub(set, 0, be(u16, set, 2 + 2 * r) orelse return null) orelse continue;
                const kind: Match = if (format == 2) .class else .glyph;
                var seqs: [3]Seq = undefined;
                var at: usize = 0;
                if (chained) {
                    const nb = be(u16, rule, 0) orelse continue;
                    seqs[0] = .{ .kind = kind, .data = rule, .at = 2, .len = nb, .def = defs[0] };
                    at = 2 + 2 * @as(usize, nb);
                } else seqs[0] = .{ .kind = kind, .data = rule, .at = 0, .len = 0, .def = null };
                const ni = be(u16, rule, at) orelse continue;
                if (ni == 0) continue;
                // Context format 1/2 rules: inputCount, seqLookupCount, input.
                const input_at = if (chained) at + 2 else at + 4;
                seqs[1] = .{ .kind = kind, .data = rule, .at = input_at, .len = ni - 1, .def = defs[1] };
                at = input_at + 2 * @as(usize, ni - 1);
                var recs_count: u16 = undefined;
                if (chained) {
                    const na = be(u16, rule, at) orelse continue;
                    seqs[2] = .{ .kind = kind, .data = rule, .at = at + 2, .len = na, .def = defs[2] };
                    at += 2 + 2 * @as(usize, na);
                    recs_count = be(u16, rule, at) orelse continue;
                    at += 2;
                } else {
                    seqs[2] = .{ .kind = kind, .data = rule, .at = 0, .len = 0, .def = null };
                    recs_count = be(u16, rule, 2) orelse continue;
                }
                if (try matchAndApply(c, props, i, seqs, false, rule, at, recs_count, depth)) |n| return n;
            }
            return null;
        },
        3 => {
            var seqs: [3]Seq = undefined;
            var at: usize = 2;
            var recs_count: u16 = undefined;
            if (chained) {
                for (&seqs) |*q| {
                    const n = be(u16, st, at) orelse return null;
                    q.* = .{ .kind = .coverage, .data = st, .at = at + 2, .len = n, .def = null };
                    at += 2 + 2 * @as(usize, n);
                }
                recs_count = be(u16, st, at) orelse return null;
                at += 2;
            } else {
                const n = be(u16, st, 2) orelse return null;
                recs_count = be(u16, st, 4) orelse return null;
                seqs = .{
                    .{ .kind = .coverage, .data = st, .at = 0, .len = 0, .def = null },
                    .{ .kind = .coverage, .data = st, .at = 6, .len = n, .def = null },
                    .{ .kind = .coverage, .data = st, .at = 0, .len = 0, .def = null },
                };
                at = 6 + 2 * @as(usize, n);
            }
            if (seqs[1].len == 0) return null;
            return matchAndApply(c, props, i, seqs, true, st, at, recs_count, depth);
        },
        else => return null,
    }
}

/// The coverage a context subtable is tried by (the first input
/// glyph's): format 1 and 2's at offset 2, format 3's first input one.
pub fn contextCoverage(st: []const u8, chained: bool) ?[]const u8 {
    switch (be(u16, st, 0) orelse return null) {
        1, 2 => return sub(st, 0, be(u16, st, 2) orelse return null),
        3 => {
            var at: usize = 2;
            if (chained) at += 2 + 2 * @as(usize, be(u16, st, 2) orelse return null);
            if ((be(u16, st, at) orelse return null) == 0) return null;
            return sub(st, 0, be(u16, st, at + if (chained) @as(usize, 2) else 4) orelse return null);
        },
        else => return null,
    }
}

/// Matches backtrack (`seqs[0]`, nearest first), input (`seqs[1]`)
/// and lookahead (`seqs[2]`) around glyph `i`, then applies the
/// sequence lookup records at `data[recs..]`. `first_in_input`: the
/// input sequence includes the first glyph (format 3); otherwise it
/// was matched already (formats 1 and 2: coverage or class).
fn matchAndApply(c: anytype, props: Props, i: usize, seqs: [3]Seq, first_in_input: bool, data: []const u8, recs: usize, count: u16, depth: u32) error{OutOfMemory}!?usize {
    const extra: usize = if (first_in_input) 0 else 1;
    const n_input = seqs[1].len + extra;
    if (n_input > max_context or seqs[0].len > max_context or seqs[2].len > max_context) return null;
    if (!c.spend(n_input + seqs[0].len + seqs[2].len)) return null;
    // GSUB's would_apply: the input is the whole buffer, compared as
    // given; backtrack and lookahead refused with zero context, else
    // not looked at. Nothing applied.
    if (@hasField(@TypeOf(c.*), "probe") and c.probe) {
        const g = c.glyphs();
        if (i != 0 or n_input != g.len) return null;
        if (c.zero_context and (seqs[0].len != 0 or seqs[2].len != 0)) return null;
        for (extra..n_input) |k| if (!seqs[1].matches(k - extra, g[k].glyph)) return null;
        return g.len;
    }
    var at: [max_context]usize = undefined;
    at[0] = i;
    if (first_in_input and !seqs[1].matches(0, c.glyphs()[i].glyph)) return null;
    for (1..n_input) |k| {
        at[k] = c.next(props, at[k - 1]) orelse return null;
        if (!seqs[1].matches(k - extra, c.glyphs()[at[k]].glyph)) return null;
    }
    var j = i;
    for (0..seqs[0].len) |k| {
        j = c.prev(props, j) orelse return null;
        if (!seqs[0].matches(k, c.glyphs()[j].glyph)) return null;
    }
    j = at[n_input - 1];
    for (0..seqs[2].len) |k| {
        j = c.next(props, j) orelse return null;
        if (!seqs[2].matches(k, c.glyphs()[j].glyph)) return null;
    }
    // Matched: apply each record at its input position. A nested
    // lookup that changes the buffer's length (GSUB only) changes the
    // input sequence too, as HarfBuzz's apply_lookup does it: positions
    // are counted as HarfBuzz's buffer holds glyphs, without those a
    // ligature took (GSUB's `Item.flags.gone`, which stay where they
    // stood here), moved by the change in that count, then found in the
    // buffer again; later records index the sequence as changed.
    var n = n_input;
    var end = at[n - 1] + 1;
    // Each position as glyphs not taken, from the first's: counted once,
    // kept by the arithmetic below as records change the buffer. GPOS's
    // buffer never changes length: none counted.
    var rank: [max_context]usize = undefined;
    const Item = @typeInfo(@TypeOf(c.glyphs())).pointer.child;
    const takes = comptime @hasField(Item, "flags") and @hasField(@FieldType(Item, "flags"), "gone");
    if (takes) {
        if (builtin.is_test) rank_scans += 1;
        if (!c.spend(at[n - 1] - at[0])) return @min(@max(end, i + 1), c.glyphs().len);
        const g = c.glyphs();
        var live: usize = 0;
        var p = at[0];
        for (0..n) |k| {
            while (p < at[k]) : (p += 1) {
                if (!isGone(g[p])) live += 1;
            }
            rank[k] = live;
        }
    }
    for (0..count) |r| {
        // Each record is work, applied or not.
        if (!c.spend(1)) break;
        const seq_index = be(u16, data, recs + 4 * r) orelse break;
        const lookup = be(u16, data, recs + 4 * r + 2) orelse break;
        if (seq_index >= n) continue;
        const len_before = c.glyphs().len;
        const live_before = c.live();
        _ = try c.applyAt(lookup, at[seq_index], depth + 1);
        const inserted = c.glyphs().len - len_before;
        if (inserted == 0 and c.live() == live_before) continue;
        if (!takes) continue; // GPOS: nothing moves
        end += inserted;
        // HarfBuzz's arithmetic on the counted positions.
        const delta: isize = @as(isize, @intCast(c.live())) - @as(isize, @intCast(live_before));
        if (delta != 0) {
            const next: usize = @as(usize, seq_index) + 1;
            if (delta > 0) {
                const d: usize = @intCast(delta);
                if (n + d > max_context) break; // as HarfBuzz: no more records
                std.mem.copyBackwards(usize, rank[next + d .. n + d], rank[next..n]);
                for (next..next + d) |k| rank[k] = rank[k - 1] + 1;
                for (next + d..n + d) |k| rank[k] += d;
                n += d;
            } else {
                const d: usize = @min(@as(usize, @intCast(-delta)), n - next);
                std.mem.copyForwards(usize, rank[next .. n - d], rank[next + d .. n]);
                n -= d;
                for (next..n) |k| rank[k] -|= @as(usize, @intCast(-delta));
            }
        }
        // Back to the buffer: the glyph not taken at each count from the
        // first position (which a nested lookup keeps: it applies there
        // or after it).
        const g = c.glyphs();
        var live: usize = 0;
        var p = at[0];
        var w: usize = 0;
        for (0..n) |k| {
            while (p < g.len and (isGone(g[p]) or live < rank[k])) : (p += 1) {
                if (!isGone(g[p])) live += 1;
            }
            if (p >= g.len or (w > 0 and p <= at[w - 1])) break;
            at[w] = p;
            w += 1;
        }
        n = w;
        // The walk back, as work: the positions it went over, so a short
        // context near the start doesn't pay for the whole buffer.
        if (!c.spend((@min(p, g.len) -| at[0]) + 1)) break;
        if (n == 0) break;
    }
    return @min(@max(end, i + 1), c.glyphs().len);
}

/// How often a context counted its positions (tests).
pub var rank_scans: usize = 0;

/// Whether a buffer's glyph was taken by a ligature (GSUB's items;
/// GPOS's never are).
fn isGone(item: anytype) bool {
    const T = @TypeOf(item);
    if (!@hasField(T, "flags") or !@hasField(@FieldType(T, "flags"), "gone")) return false;
    return item.flags.gone;
}

/// The class of `glyph` in class definition `def`; class 0 for every
/// glyph when there is none (a null offset).
fn classIn(def: ?[]const u8, glyph: u16) u16 {
    return classOf(def orelse return 0, glyph);
}

/// What a context's sequence lists: glyph ids, classes or coverages.
pub const Match = enum { glyph, class, coverage };

/// A sequence a context matches: glyph ids, classes, or coverage tables
/// (offsets from `data`'s start), `len` u16s at `data[at..]`.
pub const Seq = struct {
    kind: Match,
    data: []const u8,
    at: usize,
    len: usize,
    def: ?[]const u8,

    /// Whether item `k` of the sequence matches `glyph`.
    pub fn matches(s: Seq, k: usize, glyph: u16) bool {
        const v = be(u16, s.data, s.at + 2 * k) orelse return false;
        return switch (s.kind) {
            .glyph => v == glyph,
            .class => classIn(s.def, glyph) == v,
            .coverage => coverageIndex(sub(s.data, 0, v) orelse return false, glyph) != null,
        };
    }
};

/// `bytes[off..]`, null when `off` is past the end.
pub fn sub(bytes: []const u8, base: usize, off: usize) ?[]const u8 {
    const at = std.math.add(usize, base, off) catch return null;
    if (at > bytes.len) return null;
    return bytes[at..];
}

/// The big-endian `T` at `off` in `bytes`; null when it doesn't fit.
pub fn be(comptime T: type, bytes: []const u8, off: usize) ?T {
    if (off > bytes.len or bytes.len - off < @sizeOf(T)) return null;
    return std.mem.readInt(T, bytes[off..][0..@sizeOf(T)], .big);
}

const testing = std.testing;

test "the work budget counts only the subtables a lookup's bytes can hold, at most max_subtables each" {
    // A lookup list of one lookup at offset 4: type 1, flag 0, a count of
    // 65535 subtables, and room for two offsets.
    const list = [_]u8{ 0, 1, 0, 4, 0, 1, 0, 0, 0xff, 0xff, 0, 0, 0, 0 };
    try testing.expectEqual(@as(u64, 4096 + 64 * (1 + 2) * 10), Lookup.budget(&list, &.{0}, 10));
    // Huge lengths saturate rather than wrap.
    try testing.expectEqual(std.math.maxInt(u64), Lookup.budget(&list, &.{0}, std.math.maxInt(usize)));
}
