// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Glyph substitution (GSUB): the font replacing glyphs before they are
//! placed. Ligatures ("ffi" as one glyph), contextual alternates (a
//! glyph's shape chosen by its neighbours) and code ligatures ("->",
//! "!=") all come from here. JetBrains Mono, for instance, builds its
//! code ligatures as chained contexts: in "->", the '-' becomes an empty
//! spacer and the '>' a wide arrow drawn back over it, one glyph per
//! character, so carets still land between them.
//!
//! A font's features name lookups; lookups apply in the lookup list's
//! order, each across the whole buffer, left to right. A lookup is a list
//! of subtables tried in turn at each glyph: single (1), multiple (2) and
//! ligature (4) substitution, contexts (5) and chained contexts (6) that
//! match a sequence and then apply other lookups inside it, and extension
//! (7) wrapping any of them. Lookup flags skip base glyphs, ligatures or
//! marks (by their GDEF class) while matching.
//!
//! The script's features: each run of text has one script
//! (text/script.zig), and `Options.script` names its OpenType tags; the
//! font's entry for the first it has, else `DFLT`, `dflt` or `latn`
//! (otl.langSys, as HarfBuzz picks), gives the features applied. This
//! is the seam a script's own shaper (Arabic joining forms, Indic
//! reordering) hooks into: it picks the features by script before the
//! lookups run.
//!
//! Fonts are untrusted: reads are bounds-checked, nested lookups are
//! limited in depth, and the buffer's growth and the work per call are
//! bounded; malformed data substitutes nothing.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/gsub,
//! .../chapter2 (script, feature and lookup lists, contexts), .../gdef
// ponytail: each script's default language system (no language input
// picks another: languages and locales, E31); the features are the
// default horizontal ones HarfBuzz turns on (ccmp, locl, rlig, rclt,
// calt, clig, liga), with no per-range on/off; no script's own features
// (Arabic's init/medi/fina, Indic's) or shaper (#403, #404); alternate
// (3) lookups, mark filtering sets and mark attachment classes are not
// applied. Enough for Latin, Greek, Cyrillic and code ligatures.

const std = @import("std");
const Font = @import("Font.zig");
const otl = @import("otl.zig");
const sub = otl.sub;
const be = otl.be;

/// One glyph of the buffer substitution works on, and the byte of the
/// text it came from (its cluster).
pub const Item = struct { glyph: u16, byte: u32 };

/// Which optional features apply. The required ones (`ccmp`, `locl`,
/// `rlig`, `rclt`) always do.
pub const Options = struct {
    /// `liga`, `clig` and `calt`: ligatures and contextual alternates,
    /// code ligatures among them.
    ligatures: bool = true,
    /// The text's OpenType script tags, the ones to look for first first
    /// (`text.script.otTags`); then `DFLT`, `dflt` and `latn`, as
    /// HarfBuzz looks. Empty: the font's default script.
    script: []const [4]u8 = &.{"latn".*},
};

/// Lookups the chosen features may name: a real font names a few
/// hundred at most (JetBrains Mono's `calt`: 154).
const max_lookups = 1024;
/// How deep contexts may nest lookups (HarfBuzz allows 6).
const max_depth = 6;
/// Most glyphs one context matches (input, backtrack or lookahead).
const max_context = 64;

/// Applies `f`'s substitutions to `items` in place.
pub fn apply(gpa: std.mem.Allocator, f: *const Font, items: *std.ArrayList(Item), options: Options) error{OutOfMemory}!void {
    _ = try applyWork(gpa, f, items, options);
}

/// `apply`, returning the work it did (subtables, rules and glyphs
/// tried), which is bounded by the buffer's length and the lookups.
fn applyWork(gpa: std.mem.Allocator, f: *const Font, items: *std.ArrayList(Item), options: Options) error{OutOfMemory}!u64 {
    const table = f.tables.gsub orelse return 0;
    if (items.items.len == 0) return 0;
    var wanted: [max_lookups]u16 = undefined;
    const lookups = chosenLookups(table, options, &wanted);
    const list = sub(table, 0, be(u16, table, 8) orelse return 0) orelse return 0;
    // Real fonts try a handful of subtables and rules per glyph and
    // lookup; 64 is plenty (JetBrains Mono's 157 lookups match HarfBuzz on
    // long lines), and a font built to make far more work stops there.
    const budget: u64 = 4096 + 64 * @as(u64, lookups.len) * items.items.len;
    var c: Ctx = .{
        .gpa = gpa,
        .list = list,
        .classes = if (f.tables.gdef) |g| if (be(u16, g, 4)) |o| if (o != 0) sub(g, 0, o) else null else null else null,
        .items = items,
        .max_len = @max(64, items.items.len * 8),
        .budget = budget,
    };
    for (lookups) |index| {
        if (c.lookupKind(index) == 8) {
            // Reverse chaining: right to left, one glyph each.
            var i = items.items.len;
            while (i > 0 and c.budget > 0) {
                i -= 1;
                _ = try c.applyAt(index, i, 0);
            }
            continue;
        }
        var i: usize = 0;
        while (i < items.items.len and c.budget > 0) i = try c.applyAt(index, i, 0) orelse i + 1;
    }
    return budget - c.budget;
}

/// The lookups of the features we apply, sorted, each once.
fn chosenLookups(table: []const u8, options: Options, out: *[max_lookups]u16) []const u16 {
    const features = sub(table, 0, be(u16, table, 6) orelse return &.{}) orelse return &.{};
    const lang = otl.langSys(table, options.script) orelse return &.{};
    var n: usize = 0;
    const required = be(u16, lang, 2) orelse return &.{};
    const count = be(u16, lang, 4) orelse return &.{};
    for (0..@as(usize, count) + 1) |k| {
        // The required feature (if any), then the listed ones.
        const index = if (k == 0) required else be(u16, lang, 6 + 2 * (k - 1)) orelse break;
        if (index == 0xffff or index >= (be(u16, features, 0) orelse 0)) continue;
        const rec = 2 + 6 * @as(usize, index);
        const tag = if (rec + 6 <= features.len) features[rec..][0..4] else continue;
        if (k != 0 and !wantedFeature(tag, options)) continue;
        const feature = sub(features, 0, be(u16, features, rec + 4).?) orelse continue;
        const m = be(u16, feature, 2) orelse continue;
        for (0..m) |j| {
            if (n == out.len) break;
            out[n] = be(u16, feature, 4 + 2 * j) orelse break;
            n += 1;
        }
    }
    std.mem.sort(u16, out[0..n], {}, std.sort.asc(u16));
    // Drop repeats.
    var w: usize = 0;
    for (out[0..n], 0..) |v, k| {
        if (k > 0 and out[k - 1] == v) continue;
        out[w] = v;
        w += 1;
    }
    return out[0..w];
}

fn wantedFeature(tag: *const [4]u8, options: Options) bool {
    for ([_]*const [4]u8{ "ccmp", "locl", "rlig", "rclt" }) |t| if (std.mem.eql(u8, tag, t)) return true;
    if (!options.ligatures) return false;
    for ([_]*const [4]u8{ "calt", "clig", "liga" }) |t| if (std.mem.eql(u8, tag, t)) return true;
    return false;
}

/// State while applying lookups to one buffer.
const Ctx = struct {
    gpa: std.mem.Allocator,
    list: []const u8,
    /// GDEF glyph classes: 1 base, 2 ligature, 3 mark, 4 component.
    classes: ?[]const u8,
    items: *std.ArrayList(Item),
    /// The buffer may grow to this many glyphs, no further.
    max_len: usize,
    /// Work left: subtables, rules and glyphs tried.
    budget: u64,

    /// Takes `n` units of work; false when there is no more.
    fn spend(c: *Ctx, n: u64) bool {
        if (c.budget < n) {
            c.budget = 0;
            return false;
        }
        c.budget -= n;
        return true;
    }

    /// The lookup's type, an extension's seen through (by its first
    /// subtable); 0 when unreadable.
    fn lookupKind(c: *const Ctx, index: u16) u16 {
        if (index >= (be(u16, c.list, 0) orelse return 0)) return 0;
        const lookup = sub(c.list, 0, be(u16, c.list, 2 + 2 * @as(usize, index)) orelse return 0) orelse return 0;
        const kind = be(u16, lookup, 0) orelse return 0;
        if (kind != 7) return kind;
        const st = sub(lookup, 0, be(u16, lookup, 6) orelse return 0) orelse return 0;
        return be(u16, st, 2) orelse 0;
    }

    fn glyphs(c: *Ctx) []Item {
        return c.items.items;
    }

    /// Whether lookup flag `flag` skips `glyph` while matching.
    fn skips(c: *const Ctx, flag: u16, glyph: u16) bool {
        if (flag & 0x0e == 0) return false;
        const t = c.classes orelse return false;
        const class = otl.classOf(t, glyph);
        return (flag & 0x2 != 0 and class == 1) or (flag & 0x4 != 0 and class == 2) or (flag & 0x8 != 0 and class == 3);
    }

    /// The next glyph after `i` that `flag` doesn't skip.
    fn next(c: *Ctx, flag: u16, i: usize) ?usize {
        var j = i + 1;
        while (j < c.glyphs().len) : (j += 1) if (!c.skips(flag, c.glyphs()[j].glyph)) return j;
        return null;
    }

    /// The previous glyph before `i` that `flag` doesn't skip.
    fn prev(c: *Ctx, flag: u16, i: usize) ?usize {
        var j = i;
        while (j > 0) {
            j -= 1;
            if (!c.skips(flag, c.glyphs()[j].glyph)) return j;
        }
        return null;
    }

    /// Applies lookup `index` at glyph `i` once. Returns where to go on
    /// from (past what it changed), or null when nothing applied.
    fn applyAt(c: *Ctx, index: u16, i: usize, depth: u32) error{OutOfMemory}!?usize {
        if (depth > max_depth or !c.spend(1)) return null;
        if (index >= (be(u16, c.list, 0) orelse return null)) return null;
        const lookup = sub(c.list, 0, be(u16, c.list, 2 + 2 * @as(usize, index)) orelse return null) orelse return null;
        const lookup_kind = be(u16, lookup, 0) orelse return null;
        const flag = be(u16, lookup, 2) orelse return null;
        const count = be(u16, lookup, 4) orelse return null;
        if (i >= c.glyphs().len or c.skips(flag, c.glyphs()[i].glyph)) return null;
        for (0..count) |s| {
            if (!c.spend(1)) return null;
            var st = sub(lookup, 0, be(u16, lookup, 6 + 2 * s) orelse return null) orelse continue;
            var kind = lookup_kind;
            if (kind == 7) { // extension: the real type, a 32-bit offset
                const real = be(u16, st, 2) orelse continue;
                st = sub(st, 0, be(u32, st, 4) orelse continue) orelse continue;
                if (real == 7) continue;
                kind = real;
            }
            const done = switch (kind) {
                1 => c.single(st, i),
                2 => try c.multiple(st, i),
                4 => c.ligature(st, flag, i),
                5 => try c.context(st, flag, i, depth, false),
                6 => try c.context(st, flag, i, depth, true),
                8 => if (depth == 0) c.reverseChain(st, flag, i) else null,
                else => null,
            };
            if (done) |n| return n;
        }
        return null;
    }

    fn single(c: *Ctx, st: []const u8, i: usize) ?usize {
        const g = &c.glyphs()[i].glyph;
        const k = otl.coverageIndex(sub(st, 0, be(u16, st, 2) orelse return null) orelse return null, g.*) orelse return null;
        switch (be(u16, st, 0) orelse return null) {
            1 => g.* +%= @bitCast(be(i16, st, 4) orelse return null),
            2 => {
                if (k >= (be(u16, st, 4) orelse return null)) return null;
                g.* = be(u16, st, 6 + 2 * @as(usize, k)) orelse return null;
            },
            else => return null,
        }
        return i + 1;
    }

    fn multiple(c: *Ctx, st: []const u8, i: usize) error{OutOfMemory}!?usize {
        if (be(u16, st, 0) != 1) return null;
        const k = otl.coverageIndex(sub(st, 0, be(u16, st, 2) orelse return null) orelse return null, c.glyphs()[i].glyph) orelse return null;
        if (k >= (be(u16, st, 4) orelse return null)) return null;
        const seq = sub(st, 0, be(u16, st, 6 + 2 * @as(usize, k)) orelse return null) orelse return null;
        const n = be(u16, seq, 0) orelse return null;
        if (n == 0 or 2 + 2 * @as(usize, n) > seq.len) return null;
        if (c.glyphs().len + n - 1 > c.max_len) return null;
        const byte = c.glyphs()[i].byte;
        c.glyphs()[i].glyph = be(u16, seq, 2).?;
        for (1..n) |j| try c.items.insert(c.gpa, i + j, .{ .glyph = be(u16, seq, 2 + 2 * j).?, .byte = byte });
        return i + n;
    }

    fn ligature(c: *Ctx, st: []const u8, flag: u16, i: usize) ?usize {
        if (be(u16, st, 0) != 1) return null;
        const k = otl.coverageIndex(sub(st, 0, be(u16, st, 2) orelse return null) orelse return null, c.glyphs()[i].glyph) orelse return null;
        if (k >= (be(u16, st, 4) orelse return null)) return null;
        const set = sub(st, 0, be(u16, st, 6 + 2 * @as(usize, k)) orelse return null) orelse return null;
        const n = be(u16, set, 0) orelse return null;
        var at: [max_context]usize = undefined;
        for (0..n) |l| {
            const lig = sub(set, 0, be(u16, set, 2 + 2 * l) orelse return null) orelse continue;
            if (!c.spend(1)) return null;
            const glyph = be(u16, lig, 0) orelse continue;
            const parts = be(u16, lig, 2) orelse continue;
            if (parts == 0 or parts > max_context) continue;
            at[0] = i;
            var ok = true;
            for (1..parts) |p| {
                const want = be(u16, lig, 4 + 2 * (p - 1)) orelse {
                    ok = false;
                    break;
                };
                at[p] = c.next(flag, at[p - 1]) orelse {
                    ok = false;
                    break;
                };
                if (c.glyphs()[at[p]].glyph != want) {
                    ok = false;
                    break;
                }
            }
            if (!ok) continue;
            // The first glyph becomes the ligature; the other components
            // go (skipped glyphs between them stay, after it).
            c.glyphs()[i].glyph = glyph;
            var p: usize = parts;
            while (p > 1) {
                p -= 1;
                _ = c.items.orderedRemove(at[p]);
            }
            return i + 1;
        }
        return null;
    }

    /// Reverse chaining single substitution (type 8, format 1): one glyph
    /// replaced when backtrack and lookahead coverages match around it.
    /// Applied right to left by `apply`, never nested.
    fn reverseChain(c: *Ctx, st: []const u8, flag: u16, i: usize) ?usize {
        if (be(u16, st, 0) != 1) return null;
        const k = otl.coverageIndex(sub(st, 0, be(u16, st, 2) orelse return null) orelse return null, c.glyphs()[i].glyph) orelse return null;
        const nb = be(u16, st, 4) orelse return null;
        const ahead_at = 6 + 2 * @as(usize, nb);
        const na = be(u16, st, ahead_at) orelse return null;
        const subs_at = ahead_at + 2 + 2 * @as(usize, na);
        if (nb > max_context or na > max_context or !c.spend(1 + nb + na)) return null;
        const back: Seq = .{ .kind = .coverage, .data = st, .at = 6, .len = nb, .def = null };
        const ahead: Seq = .{ .kind = .coverage, .data = st, .at = ahead_at + 2, .len = na, .def = null };
        var j = i;
        for (0..nb) |b| {
            j = c.prev(flag, j) orelse return null;
            if (!back.matches(b, c.glyphs()[j].glyph)) return null;
        }
        j = i;
        for (0..na) |a| {
            j = c.next(flag, j) orelse return null;
            if (!ahead.matches(a, c.glyphs()[j].glyph)) return null;
        }
        if (k >= (be(u16, st, subs_at) orelse return null)) return null;
        c.glyphs()[i].glyph = be(u16, st, subs_at + 2 + 2 * @as(usize, k)) orelse return null;
        return i + 1;
    }

    /// Contexts (type 5) and chained contexts (type 6), formats 1-3.
    fn context(c: *Ctx, st: []const u8, flag: u16, i: usize, depth: u32, chained: bool) error{OutOfMemory}!?usize {
        const glyph = c.glyphs()[i].glyph;
        switch (be(u16, st, 0) orelse return null) {
            1, 2 => |format| {
                const k = otl.coverageIndex(sub(st, 0, be(u16, st, 2) orelse return null) orelse return null, glyph) orelse return null;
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
                    if (try c.matchAndApply(flag, i, seqs, false, rule, at, recs_count, depth)) |n| return n;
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
                return c.matchAndApply(flag, i, seqs, true, st, at, recs_count, depth);
            },
            else => return null,
        }
    }

    /// Matches backtrack (`seqs[0]`, nearest first), input (`seqs[1]`)
    /// and lookahead (`seqs[2]`) around glyph `i`, then applies the
    /// sequence lookup records at `data[recs..]`. `first_in_input`: the
    /// input sequence includes the first glyph (format 3); otherwise it
    /// was matched already (formats 1 and 2: coverage or class).
    fn matchAndApply(c: *Ctx, flag: u16, i: usize, seqs: [3]Seq, first_in_input: bool, data: []const u8, recs: usize, count: u16, depth: u32) error{OutOfMemory}!?usize {
        const extra: usize = if (first_in_input) 0 else 1;
        const n_input = seqs[1].len + extra;
        if (n_input > max_context or seqs[0].len > max_context or seqs[2].len > max_context) return null;
        if (!c.spend(n_input + seqs[0].len + seqs[2].len)) return null;
        var at: [max_context]usize = undefined;
        at[0] = i;
        if (first_in_input and !seqs[1].matches(0, c.glyphs()[i].glyph)) return null;
        for (1..n_input) |k| {
            at[k] = c.next(flag, at[k - 1]) orelse return null;
            if (!seqs[1].matches(k - extra, c.glyphs()[at[k]].glyph)) return null;
        }
        var j = i;
        for (0..seqs[0].len) |k| {
            j = c.prev(flag, j) orelse return null;
            if (!seqs[0].matches(k, c.glyphs()[j].glyph)) return null;
        }
        j = at[n_input - 1];
        for (0..seqs[2].len) |k| {
            j = c.next(flag, j) orelse return null;
            if (!seqs[2].matches(k, c.glyphs()[j].glyph)) return null;
        }
        // Matched: apply each record at its input position. A nested
        // lookup that changes the buffer's length changes the input
        // sequence too, as in HarfBuzz: glyphs a multiple substitution
        // adds join it after the position, glyphs a ligature takes leave
        // it; later records index the sequence as changed.
        var n = n_input;
        var end = at[n - 1] + 1;
        for (0..count) |r| {
            const seq_index = be(u16, data, recs + 4 * r) orelse break;
            const lookup = be(u16, data, recs + 4 * r + 2) orelse break;
            if (seq_index >= n) continue;
            const before = c.glyphs().len;
            _ = try c.applyAt(lookup, at[seq_index], depth + 1);
            const after = c.glyphs().len;
            if (after == before) continue;
            if (after > before) {
                const added = @min(after - before, max_context - n);
                const shift = after - before;
                // Later positions move right; the added glyphs follow.
                var k = n;
                while (k > seq_index + 1) {
                    k -= 1;
                    if (k + added < max_context) at[k + added] = at[k] + shift;
                }
                for (1..added + 1) |a| at[seq_index + a] = at[seq_index] + a;
                n += added;
                end += shift;
            } else {
                const removed = before - after;
                const gone = @min(removed, n - seq_index - 1);
                for (seq_index + 1..n - gone) |k| at[k] = at[k + gone] - removed;
                n -= gone;
                end -= @min(end - at[seq_index] - 1, removed);
            }
        }
        return @min(@max(end, i + 1), c.glyphs().len);
    }
};

/// The class of `glyph` in class definition `def`; class 0 for every
/// glyph when there is none (a null offset).
fn classIn(def: ?[]const u8, glyph: u16) u16 {
    return otl.classOf(def orelse return 0, glyph);
}

const Match = enum { glyph, class, coverage };

/// A sequence a context matches: glyph ids, classes, or coverage tables
/// (offsets from `data`'s start), `len` u16s at `data[at..]`.
const Seq = struct {
    kind: Match,
    data: []const u8,
    at: usize,
    len: usize,
    def: ?[]const u8,

    fn matches(s: Seq, k: usize, glyph: u16) bool {
        const v = be(u16, s.data, s.at + 2 * k) orelse return false;
        return switch (s.kind) {
            .glyph => v == glyph,
            .class => classIn(s.def, glyph) == v,
            .coverage => otl.coverageIndex(sub(s.data, 0, v) orelse return false, glyph) != null,
        };
    }
};

const testing = std.testing;
const test_font = @import("test_font.zig");

/// Test helper: big-endian bytes; child tables appended after their
/// parent, offsets patched in.
const Bytes = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    fn u16s(b: *Bytes, vs: []const u16) !void {
        for (vs) |v| try b.buf.appendSlice(b.gpa, &std.mem.toBytes(std.mem.nativeToBig(u16, v)));
    }
    fn u32s(b: *Bytes, vs: []const u32) !void {
        for (vs) |v| try b.buf.appendSlice(b.gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
    }
    fn len(b: *const Bytes) usize {
        return b.buf.items.len;
    }
    /// Reserves a u16 offset field; returns where it is.
    fn offset(b: *Bytes) !usize {
        const at = b.len();
        try b.u16s(&.{0});
        return at;
    }
    /// Appends `child` and points the u16 field at `field` to it, counted
    /// from `base`.
    fn child(b: *Bytes, field: usize, base: usize, data: []const u8) !void {
        std.mem.writeInt(u16, b.buf.items[field..][0..2], @intCast(b.len() - base), .big);
        try b.buf.appendSlice(b.gpa, data);
    }
};

fn bytes(gpa: std.mem.Allocator) Bytes {
    return .{ .gpa = gpa };
}

/// Coverage format 1 (sorted glyphs).
fn coverage(gpa: std.mem.Allocator, glyphs: []const u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 1, @intCast(glyphs.len) });
    try b.u16s(glyphs);
    return b.buf.items;
}

/// Coverage format 2: one range of glyphs.
fn coverageRange(gpa: std.mem.Allocator, first: u16, last: u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 2, 1, first, last, 0 });
    return b.buf.items;
}

/// Class definition format 2 from (first, last, class) ranges.
fn classDef(gpa: std.mem.Allocator, ranges: []const [3]u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 2, @intCast(ranges.len) });
    for (ranges) |r| try b.u16s(&r);
    return b.buf.items;
}

/// SingleSubst format 1: covered glyphs + delta.
fn single1(gpa: std.mem.Allocator, glyphs: []const u16, delta: i16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{1});
    const cov = try b.offset();
    try b.u16s(&.{@bitCast(delta)});
    try b.child(cov, 0, try coverage(gpa, glyphs));
    return b.buf.items;
}

/// SingleSubst format 2: covered glyphs → substitutes.
fn single2(gpa: std.mem.Allocator, glyphs: []const u16, subs: []const u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{2});
    const cov = try b.offset();
    try b.u16s(&.{@intCast(subs.len)});
    try b.u16s(subs);
    try b.child(cov, 0, try coverage(gpa, glyphs));
    return b.buf.items;
}

/// MultipleSubst format 1: each covered glyph → a sequence.
fn multiple(gpa: std.mem.Allocator, glyphs: []const u16, seqs: []const []const u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{1});
    const cov = try b.offset();
    try b.u16s(&.{@intCast(seqs.len)});
    var fields: [8]usize = undefined;
    for (seqs, 0..) |_, i| fields[i] = try b.offset();
    try b.child(cov, 0, try coverage(gpa, glyphs));
    for (seqs, 0..) |s, i| {
        var q = bytes(gpa);
        try q.u16s(&.{@intCast(s.len)});
        try q.u16s(s);
        try b.child(fields[i], 0, q.buf.items);
    }
    return b.buf.items;
}

const Lig = struct { glyph: u16, components: []const u16 };

/// LigatureSubst format 1: per covered first glyph, ligatures in order.
fn ligature(gpa: std.mem.Allocator, firsts: []const u16, sets: []const []const Lig) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{1});
    const cov = try b.offset();
    try b.u16s(&.{@intCast(sets.len)});
    var fields: [8]usize = undefined;
    for (sets, 0..) |_, i| fields[i] = try b.offset();
    try b.child(cov, 0, try coverage(gpa, firsts));
    for (sets, 0..) |set, i| {
        var s = bytes(gpa);
        try s.u16s(&.{@intCast(set.len)});
        var lf: [8]usize = undefined;
        for (set, 0..) |_, j| lf[j] = try s.offset();
        for (set, 0..) |l, j| {
            var q = bytes(gpa);
            try q.u16s(&.{ l.glyph, @intCast(l.components.len + 1) });
            try q.u16s(l.components);
            try s.child(lf[j], 0, q.buf.items);
        }
        try b.child(fields[i], 0, s.buf.items);
    }
    return b.buf.items;
}

/// A SequenceLookupRecord: apply lookup `lookup` at input position `at`.
const Rec = struct { at: u16, lookup: u16 };

/// ChainContextSubst format 3: a coverage per position.
fn chain3(gpa: std.mem.Allocator, back: []const []const u16, input: []const []const u16, ahead: []const []const u16, recs: []const Rec) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{3});
    var fields: [24]usize = undefined;
    var n: usize = 0;
    var covs: [24][]const u16 = undefined;
    for ([_][]const []const u16{ back, input, ahead }) |part| {
        try b.u16s(&.{@intCast(part.len)});
        for (part) |c| {
            fields[n] = try b.offset();
            covs[n] = c;
            n += 1;
        }
    }
    try b.u16s(&.{@intCast(recs.len)});
    for (recs) |r| try b.u16s(&.{ r.at, r.lookup });
    for (0..n) |i| try b.child(fields[i], 0, try coverage(gpa, covs[i]));
    return b.buf.items;
}

/// ContextSubst format 3 (no backtrack or lookahead).
fn context3(gpa: std.mem.Allocator, input: []const []const u16, recs: []const Rec) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 3, @intCast(input.len), @intCast(recs.len) });
    var fields: [8]usize = undefined;
    for (input, 0..) |_, i| fields[i] = try b.offset();
    for (recs) |r| try b.u16s(&.{ r.at, r.lookup });
    for (input, 0..) |c, i| try b.child(fields[i], 0, try coverage(gpa, c));
    return b.buf.items;
}

const ChainRule = struct { back: []const u16, input: []const u16, ahead: []const u16, recs: []const Rec };

/// ChainContextSubst format 1 (glyph sequences) or 2 (class sequences,
/// with one class definition used for all three parts): rule sets per
/// first glyph (format 1, in coverage order) or per first class (format 2).
fn chainRules(gpa: std.mem.Allocator, format: u16, cov: []const u8, classes: ?[]const u8, sets: []const []const ChainRule) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{format});
    const cf = try b.offset();
    var class_fields: [3]usize = undefined;
    if (format == 2) for (&class_fields) |*f| {
        f.* = try b.offset();
    };
    try b.u16s(&.{@intCast(sets.len)});
    var fields: [8]usize = undefined;
    for (sets, 0..) |_, i| fields[i] = try b.offset();
    try b.child(cf, 0, cov);
    if (format == 2) {
        // All three class fields point at the same class definition.
        std.mem.writeInt(u16, b.buf.items[class_fields[0]..][0..2], @intCast(b.len()), .big);
        std.mem.writeInt(u16, b.buf.items[class_fields[1]..][0..2], @intCast(b.len()), .big);
        try b.child(class_fields[2], 0, classes.?);
    }
    for (sets, 0..) |set, i| {
        if (set.len == 0) continue; // a null offset: no rules
        var s = bytes(gpa);
        try s.u16s(&.{@intCast(set.len)});
        var rf: [8]usize = undefined;
        for (set, 0..) |_, j| rf[j] = try s.offset();
        for (set, 0..) |r, j| {
            var q = bytes(gpa);
            try q.u16s(&.{@intCast(r.back.len)});
            try q.u16s(r.back);
            try q.u16s(&.{@intCast(r.input.len + 1)});
            try q.u16s(r.input);
            try q.u16s(&.{@intCast(r.ahead.len)});
            try q.u16s(r.ahead);
            try q.u16s(&.{@intCast(r.recs.len)});
            for (r.recs) |rec| try q.u16s(&.{ rec.at, rec.lookup });
            try s.child(rf[j], 0, q.buf.items);
        }
        try b.child(fields[i], 0, s.buf.items);
    }
    return b.buf.items;
}

/// An Extension subtable (lookup type 7) wrapping a subtable of `kind`.
fn extension(gpa: std.mem.Allocator, kind: u16, subtable: []const u8) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 1, kind });
    try b.u32s(&.{8});
    try b.buf.appendSlice(gpa, subtable);
    return b.buf.items;
}

const Lookup = struct { kind: u16, flag: u16 = 0, subtables: []const []const u8 };
const Feature = struct { tag: *const [4]u8, lookups: []const u16 };

/// A GSUB table: one script (`script`, default LangSys using every
/// feature), the features, the lookups.
fn gsubTable(gpa: std.mem.Allocator, script: *const [4]u8, features: []const Feature, lookups: []const Lookup) ![]const u8 {
    var all: [8]u16 = undefined;
    for (0..features.len) |i| all[i] = @intCast(i);
    return gsubScripts(gpa, &.{.{ .tag = script, .features = all[0..features.len] }}, features, lookups);
}

/// A script and the features its default LangSys lists (by index), and
/// its required feature.
const Script = struct { tag: *const [4]u8, features: []const u16, required: u16 = 0xffff };

/// A GSUB table with several scripts.
fn gsubScripts(gpa: std.mem.Allocator, scripts: []const Script, features: []const Feature, lookups: []const Lookup) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 1, 0 });
    const sl = try b.offset();
    const fl = try b.offset();
    const ll = try b.offset();
    // ScriptList → Script → default LangSys.
    {
        var s = bytes(gpa);
        try s.u16s(&.{@intCast(scripts.len)});
        var fields: [8]usize = undefined;
        for (scripts, 0..) |sp, i| {
            try s.buf.appendSlice(gpa, sp.tag);
            fields[i] = try s.offset();
        }
        for (scripts, 0..) |sp, i| {
            var sc = bytes(gpa);
            const lso = try sc.offset();
            try sc.u16s(&.{0}); // no other language systems
            var ls = bytes(gpa);
            try ls.u16s(&.{ 0, sp.required, @intCast(sp.features.len) });
            try ls.u16s(sp.features);
            try sc.child(lso, 0, ls.buf.items);
            try s.child(fields[i], 0, sc.buf.items);
        }
        try b.child(sl, 0, s.buf.items);
    }
    {
        var f = bytes(gpa);
        try f.u16s(&.{@intCast(features.len)});
        var fields: [8]usize = undefined;
        for (features, 0..) |ft, i| {
            try f.buf.appendSlice(gpa, ft.tag);
            fields[i] = try f.offset();
        }
        for (features, 0..) |ft, i| {
            var q = bytes(gpa);
            try q.u16s(&.{ 0, @intCast(ft.lookups.len) });
            try q.u16s(ft.lookups);
            try f.child(fields[i], 0, q.buf.items);
        }
        try b.child(fl, 0, f.buf.items);
    }
    {
        var l = bytes(gpa);
        try l.u16s(&.{@intCast(lookups.len)});
        var fields: [16]usize = undefined;
        for (lookups, 0..) |_, i| fields[i] = try l.offset();
        for (lookups, 0..) |lk, i| {
            var q = bytes(gpa);
            try q.u16s(&.{ lk.kind, lk.flag, @intCast(lk.subtables.len) });
            var sf: [8]usize = undefined;
            for (lk.subtables, 0..) |_, j| sf[j] = try q.offset();
            for (lk.subtables, 0..) |st, j| try q.child(sf[j], 0, st);
            try l.child(fields[i], 0, q.buf.items);
        }
        try b.child(ll, 0, l.buf.items);
    }
    return b.buf.items;
}

/// A GDEF table whose glyph classes come from `classes` ranges.
fn gdefTable(gpa: std.mem.Allocator, classes: []const [3]u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 1, 0 });
    const cd = try b.offset();
    try b.u16s(&.{ 0, 0, 0 }); // attach list, lig caret list, mark attach class def
    try b.child(cd, 0, try classDef(gpa, classes));
    return b.buf.items;
}

/// Test helper: a test font whose GSUB (and GDEF) are the given bytes.
fn fontWith(gpa: std.mem.Allocator, gsub: []const u8, gdef: ?[]const u8) !Font {
    var t: test_font.TestFont = .{};
    const data = try gpa.dupe(u8, try t.build(false));
    t.deinit();
    var f = try Font.parse(data);
    f.tables.gsub = gsub;
    f.tables.gdef = gdef;
    return f;
}

/// Runs substitution over `glyphs` (bytes 0, 1, 2...) and returns the
/// resulting glyphs, and their bytes in `out_bytes` when given.
fn run(gpa: std.mem.Allocator, f: *const Font, glyphs: []const u16, options: Options, out_bytes: ?*[]const u32) ![]const u16 {
    var items: std.ArrayList(Item) = .empty;
    for (glyphs, 0..) |g, i| try items.append(gpa, .{ .glyph = g, .byte = @intCast(i) });
    try apply(gpa, f, &items, options);
    const out = try gpa.alloc(u16, items.items.len);
    const bs = try gpa.alloc(u32, items.items.len);
    for (items.items, out, bs) |it, *g, *b| {
        g.* = it.glyph;
        b.* = it.byte;
    }
    if (out_bytes) |p| p.* = bs;
    return out;
}

test "single substitutions, both formats, in lookup order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "latn", &.{.{ .tag = "calt", .lookups = &.{ 1, 0 } }}, &.{
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{ 10, 11 }, 100)} }, // 10 → 110, 11 → 111
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{ 12, 110 }, &.{ 8, 7 })} }, // 12 → 8, 110 → 7 (coverage sorted)
    }), null);
    // Lookup 0 runs first (lookup order, not the feature's list order).
    try testing.expectEqualSlices(u16, &.{ 7, 111, 8, 13 }, try run(gpa, &f, &.{ 10, 11, 12, 13 }, .{}, null));
}

test "ligatures: the first that matches, components merged into one cluster" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "liga", .lookups = &.{0} }}, &.{
        .{
            .kind = 4,
            .subtables = &.{try ligature(gpa, &.{5}, &.{&.{
                .{ .glyph = 50, .components = &.{ 5, 6 } }, // f f i
                .{ .glyph = 51, .components = &.{5} }, // f f
            }})},
        },
    }), null);
    var bs: []const u32 = undefined;
    try testing.expectEqualSlices(u16, &.{ 50, 9, 51, 5 }, try run(gpa, &f, &.{ 5, 5, 6, 9, 5, 5, 5 }, .{}, &bs));
    try testing.expectEqualSlices(u32, &.{ 0, 3, 4, 6 }, bs);
    // Ligatures off: nothing changes.
    try testing.expectEqualSlices(u16, &.{ 5, 5, 6 }, try run(gpa, &f, &.{ 5, 5, 6 }, .{ .ligatures = false }, null));
}

test "multiple substitution: one glyph becomes several, same cluster" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "ccmp", .lookups = &.{0} }}, &.{
        .{ .kind = 2, .subtables = &.{try multiple(gpa, &.{20}, &.{&.{ 21, 22, 23 }})} },
    }), null);
    var bs: []const u32 = undefined;
    // ccmp applies even with ligatures off.
    try testing.expectEqualSlices(u16, &.{ 1, 21, 22, 23, 2 }, try run(gpa, &f, &.{ 1, 20, 2 }, .{ .ligatures = false }, &bs));
    try testing.expectEqualSlices(u32, &.{ 0, 1, 1, 1, 2 }, bs);
}

test "code ligatures as fonts like JetBrains Mono build them: chained contexts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // "->" (glyphs 30 31): not after another '-', the '-' becomes the
    // spacer 90 and the '>' the arrow's drawing 91.
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 6, .subtables = &.{
            try chain3(gpa, &.{&.{ 1, 2 }}, &.{ &.{30}, &.{31} }, &.{}, &.{ .{ .at = 0, .lookup = 1 }, .{ .at = 1, .lookup = 2 } }),
            try chain3(gpa, &.{}, &.{ &.{30}, &.{31} }, &.{}, &.{ .{ .at = 0, .lookup = 1 }, .{ .at = 1, .lookup = 2 } }),
        } },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{30}, &.{90})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{31}, &.{91})} },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 3, 90, 91, 30 }, try run(gpa, &f, &.{ 3, 30, 31, 30 }, .{}, null));
    try testing.expectEqualSlices(u16, &.{ 30, 30 }, try run(gpa, &f, &.{ 30, 30 }, .{}, null));
}

test "chained context with backtrack and lookahead must match around the input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        // 7 becomes 70 only between 6 (before) and 8 (after).
        .{ .kind = 6, .subtables = &.{try chain3(gpa, &.{&.{6}}, &.{&.{7}}, &.{&.{8}}, &.{.{ .at = 0, .lookup = 1 }})} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{7}, 63)} },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 6, 70, 8, 7, 8, 6, 7 }, try run(gpa, &f, &.{ 6, 7, 8, 7, 8, 6, 7 }, .{}, null));
}

test "chained context formats 1 (glyphs) and 2 (classes)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // Format 1: after 4, the pair 5 6 has 5 → 105.
    // Format 2: class 1 = glyphs 10..12, class 2 = 20..22: a class-1 glyph
    // before a class-2 glyph has the class-1 glyph + 100.
    const classes = try classDef(gpa, &.{ .{ 10, 12, 1 }, .{ 20, 22, 2 } });
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{ 0, 1 } }}, &.{
        .{ .kind = 6, .subtables = &.{try chainRules(gpa, 1, try coverage(gpa, &.{5}), null, &.{&.{
            .{ .back = &.{4}, .input = &.{6}, .ahead = &.{}, .recs = &.{.{ .at = 0, .lookup = 2 }} },
        }})} },
        .{
            .kind = 6,
            .subtables = &.{try chainRules(gpa, 2, try coverageRange(gpa, 10, 12), classes, &.{
                &.{}, // class 0: no rules
                &.{.{ .back = &.{}, .input = &.{2}, .ahead = &.{}, .recs = &.{.{ .at = 0, .lookup = 2 }} }},
            })},
        },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{ 5, 10, 11, 12 }, 100)} },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 4, 105, 6, 5, 6 }, try run(gpa, &f, &.{ 4, 5, 6, 5, 6 }, .{}, null));
    try testing.expectEqualSlices(u16, &.{ 111, 21, 11, 11 }, try run(gpa, &f, &.{ 11, 21, 11, 11 }, .{}, null));
}

test "context format 3 applying a ligature inside its match" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // In "1 2 3", ligate 2 3 → 23, then turn 1 into 10 (the record after
    // the ligature still finds its place).
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{ &.{1}, &.{2}, &.{3} }, &.{ .{ .at = 1, .lookup = 1 }, .{ .at = 0, .lookup = 2 } })} },
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{2}, &.{&.{.{ .glyph = 23, .components = &.{3} }}})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{1}, &.{10})} },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 10, 23, 4 }, try run(gpa, &f, &.{ 1, 2, 3, 4 }, .{}, null));
}

test "extension lookups" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "liga", .lookups = &.{0} }}, &.{
        .{ .kind = 7, .subtables = &.{try extension(gpa, 4, try ligature(gpa, &.{5}, &.{&.{.{ .glyph = 51, .components = &.{6} }}}))} },
    }), null);
    try testing.expectEqualSlices(u16, &.{51}, try run(gpa, &f, &.{ 5, 6 }, .{}, null));
}

test "lookup flags skip marks (GDEF class 3) between ligature components" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const lig = try ligature(gpa, &.{5}, &.{&.{.{ .glyph = 51, .components = &.{6} }}});
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "liga", .lookups = &.{ 0, 1 } }}, &.{
        .{ .kind = 4, .flag = 0x8, .subtables = &.{lig} }, // ignore marks
    }), try gdefTable(gpa, &.{.{ 40, 40, 3 }}));
    // 5, mark 40, 6: the mark is skipped; it stays, after the ligature.
    try testing.expectEqualSlices(u16, &.{ 51, 40 }, try run(gpa, &f, &.{ 5, 40, 6 }, .{}, null));
    const g = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "liga", .lookups = &.{0} }}, &.{
        .{ .kind = 4, .subtables = &.{lig} }, // no flag: the mark blocks it
    }), try gdefTable(gpa, &.{.{ 40, 40, 3 }}));
    try testing.expectEqualSlices(u16, &.{ 5, 40, 6 }, try run(gpa, &g, &.{ 5, 40, 6 }, .{}, null));
}

test "features not on by default (dlig) and other scripts' features don't apply" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const lk: []const Lookup = &.{.{ .kind = 1, .subtables = &.{try single1(gpa, &.{5}, 1)} }};
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "dlig", .lookups = &.{0} }}, lk), null);
    try testing.expectEqualSlices(u16, &.{5}, try run(gpa, &f, &.{5}, .{}, null));
    const g = try fontWith(gpa, try gsubTable(gpa, "arab", &.{.{ .tag = "liga", .lookups = &.{0} }}, lk), null);
    try testing.expectEqualSlices(u16, &.{5}, try run(gpa, &g, &.{5}, .{}, null));
}

test "a context lookup that calls itself, or grows the buffer forever, stops" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{ 0, 1 } }}, &.{
        .{ .kind = 6, .subtables = &.{try chain3(gpa, &.{}, &.{&.{5}}, &.{}, &.{.{ .at = 0, .lookup = 0 }})} },
        .{ .kind = 2, .subtables = &.{try multiple(gpa, &.{6}, &.{&.{ 6, 6, 6, 6, 6, 6, 6, 6 }})} },
    }), null);
    _ = try run(gpa, &f, &.{ 5, 5 }, .{}, null);
    // 6 → eight 6s, once per glyph (the lookup moves past what it wrote).
    try testing.expectEqual(16, (try run(gpa, &f, &.{ 6, 6 }, .{}, null)).len);
}

test "JetBrains Mono's code ligatures match HarfBuzz" {
    const bundled = @import("bundled.zig");
    const f = try Font.parse(bundled.mono);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // Expected glyphs from hb-shape (HarfBuzz 8) on the bundled font.
    const cases = .{
        .{ "->", &[_]u16{ 1742, 881 } },
        .{ "!=", &[_]u16{ 1742, 912 } },
        .{ "=>", &[_]u16{ 1742, 1574 } },
        .{ "a != b", &[_]u16{ 189, 958, 1742, 912, 958, 214 } },
        .{ "<=>", &[_]u16{ 1742, 1742, 1611 } },
        .{ "===", &[_]u16{ 1742, 1742, 1572 } },
        .{ "www", &[_]u16{ 362, 362, 362 } },
        .{ "fi", &[_]u16{ 244, 255 } },
    };
    inline for (cases) |c| {
        var glyphs: [16]u16 = undefined;
        var n: usize = 0;
        for (c[0]) |ch| {
            glyphs[n] = f.glyphIndex(ch);
            n += 1;
        }
        try testing.expectEqualSlices(u16, c[1], try run(gpa, &f, glyphs[0..n], .{}, null));
    }
    // Off: the plain glyphs.
    try testing.expectEqualSlices(u16, &.{ f.glyphIndex('-'), f.glyphIndex('>') }, try run(gpa, &f, &.{ f.glyphIndex('-'), f.glyphIndex('>') }, .{ .ligatures = false }, null));
}

test "Inter's arrow ligature matches HarfBuzz" {
    const bundled = @import("bundled.zig");
    const f = try Font.parse(bundled.sans);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    try testing.expectEqualSlices(u16, &.{1805}, try run(gpa, &f, &.{ f.glyphIndex('-'), f.glyphIndex('>') }, .{}, null));
    try testing.expectEqualSlices(u16, &.{ 411, 507 }, try run(gpa, &f, &.{ f.glyphIndex('T'), f.glyphIndex('a') }, .{}, null));
}

test "truncated and corrupted GSUB tables never crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const table = try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{ 0, 1, 2, 3 } }}, &.{
        .{ .kind = 6, .subtables = &.{try chain3(gpa, &.{&.{1}}, &.{ &.{30}, &.{31} }, &.{&.{2}}, &.{ .{ .at = 0, .lookup = 1 }, .{ .at = 1, .lookup = 3 } })} },
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{30}, &.{&.{.{ .glyph = 50, .components = &.{31} }}})} },
        .{ .kind = 2, .subtables = &.{try multiple(gpa, &.{5}, &.{&.{ 6, 7 }})} },
        .{ .kind = 7, .subtables = &.{try extension(gpa, 1, try single1(gpa, &.{ 31, 7 }, 3))} },
    });
    const gdef = try gdefTable(gpa, &.{.{ 40, 40, 3 }});
    const input: []const u16 = &.{ 1, 30, 31, 2, 5, 40, 30, 31, 7 };
    for (0..table.len) |n| {
        const f = try fontWith(gpa, table[0..n], gdef);
        _ = try run(gpa, &f, input, .{}, null);
    }
    const copy = try gpa.dupe(u8, table);
    var prng: std.Random.DefaultPrng = .init(33);
    for (0..5000) |_| {
        @memcpy(copy, table);
        for (0..3) |_| copy[prng.random().uintLessThan(usize, copy.len)] = prng.random().int(u8);
        const f = try fontWith(gpa, copy, gdef);
        _ = try run(gpa, &f, input, .{}, null);
    }
}

/// ReverseChainSingleSubst format 1: covered input glyphs → substitutes,
/// between backtrack and lookahead coverages.
fn reverse(gpa: std.mem.Allocator, glyphs: []const u16, subs: []const u16, back: []const []const u16, ahead: []const []const u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{1});
    const cov = try b.offset();
    var fields: [16]usize = undefined;
    var covs: [16][]const u16 = undefined;
    var n: usize = 0;
    for ([_][]const []const u16{ back, ahead }) |part| {
        try b.u16s(&.{@intCast(part.len)});
        for (part) |c| {
            fields[n] = try b.offset();
            covs[n] = c;
            n += 1;
        }
    }
    try b.u16s(&.{@intCast(subs.len)});
    try b.u16s(subs);
    try b.child(cov, 0, try coverage(gpa, glyphs));
    for (0..n) |i| try b.child(fields[i], 0, try coverage(gpa, covs[i]));
    return b.buf.items;
}

test "an extension lookup's every subtable is unwrapped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "liga", .lookups = &.{0} }}, &.{
        .{
            .kind = 7,
            .subtables = &.{
                try extension(gpa, 1, try single1(gpa, &.{5}, 1)),
                try extension(gpa, 1, try single1(gpa, &.{8}, 2)), // only this one matches 8
            },
        },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 6, 10 }, try run(gpa, &f, &.{ 5, 8 }, .{}, null));
}

test "latn comes before DFLT, as HarfBuzz picks for Latin text; the required feature applies" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const features: []const Feature = &.{ .{ .tag = "liga", .lookups = &.{0} }, .{ .tag = "zzzz", .lookups = &.{1} } };
    const lookups: []const Lookup = &.{
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{5}, 1)} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{8}, 1)} },
    };
    // DFLT has nothing; latn has liga, and an unknown feature as its
    // required one, which applies anyway.
    const f = try fontWith(gpa, try gsubScripts(gpa, &.{
        .{ .tag = "DFLT", .features = &.{} },
        .{ .tag = "latn", .features = &.{0}, .required = 1 },
    }, features, lookups), null);
    try testing.expectEqualSlices(u16, &.{ 6, 9 }, try run(gpa, &f, &.{ 5, 8 }, .{}, null));
}

test "each script's own features: its tags first, then DFLT, dflt, latn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // liga: 5 → 6 for Latin, 5 → 7 for Cyrillic, 5 → 8 for the default
    // script, 5 → 9 for Devanagari's newer tag.
    const features: []const Feature = &.{
        .{ .tag = "liga", .lookups = &.{0} },
        .{ .tag = "liga", .lookups = &.{1} },
        .{ .tag = "liga", .lookups = &.{2} },
        .{ .tag = "liga", .lookups = &.{3} },
    };
    const lookups: []const Lookup = &.{
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{5}, 1)} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{5}, 2)} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{5}, 3)} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{5}, 4)} },
    };
    const f = try fontWith(gpa, try gsubScripts(gpa, &.{
        .{ .tag = "DFLT", .features = &.{2} },
        .{ .tag = "cyrl", .features = &.{1} },
        .{ .tag = "dev2", .features = &.{3} },
        .{ .tag = "latn", .features = &.{0} },
    }, features, lookups), null);
    try testing.expectEqualSlices(u16, &.{6}, try run(gpa, &f, &.{5}, .{ .script = &.{"latn".*} }, null));
    try testing.expectEqualSlices(u16, &.{7}, try run(gpa, &f, &.{5}, .{ .script = &.{"cyrl".*} }, null));
    // Greek isn't in the font: the default script's.
    try testing.expectEqualSlices(u16, &.{8}, try run(gpa, &f, &.{5}, .{ .script = &.{"grek".*} }, null));
    try testing.expectEqualSlices(u16, &.{8}, try run(gpa, &f, &.{5}, .{ .script = &.{} }, null));
    try testing.expectEqualSlices(u16, &.{9}, try run(gpa, &f, &.{5}, .{ .script = &.{ "dev3".*, "dev2".*, "deva".* } }, null));
    // No DFLT: latn's, as HarfBuzz falls back for old fonts.
    const g = try fontWith(gpa, try gsubScripts(gpa, &.{
        .{ .tag = "cyrl", .features = &.{1} },
        .{ .tag = "latn", .features = &.{0} },
    }, features, lookups), null);
    try testing.expectEqualSlices(u16, &.{6}, try run(gpa, &g, &.{5}, .{ .script = &.{"grek".*} }, null));
    try testing.expectEqualSlices(u16, &.{7}, try run(gpa, &g, &.{5}, .{ .script = &.{"cyrl".*} }, null));
}

test "records after a nested lookup that changed the length index the changed input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        // Input 1 2: glyph 1 becomes 10 11; then input position 1, now the
        // 11, becomes 99 (HarfBuzz does the same).
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{ &.{1}, &.{2} }, &.{ .{ .at = 0, .lookup = 1 }, .{ .at = 1, .lookup = 2 } })} },
        .{ .kind = 2, .subtables = &.{try multiple(gpa, &.{1}, &.{&.{ 10, 11 }})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{ 2, 11 }, &.{ 98, 99 })} },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 10, 99, 2 }, try run(gpa, &f, &.{ 1, 2 }, .{}, null));
    // A ligature consuming positions 0-1: position 1 is then the old 2.
    const g = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{ &.{1}, &.{2}, &.{3} }, &.{ .{ .at = 0, .lookup = 1 }, .{ .at = 1, .lookup = 2 } })} },
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{1}, &.{&.{.{ .glyph = 12, .components = &.{2} }}})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{ 3, 12 }, &.{ 33, 120 })} },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 12, 33 }, try run(gpa, &g, &.{ 1, 2, 3 }, .{}, null));
}

test "a null class definition offset reads as class 0 for every glyph" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // ContextSubst format 2 whose ClassDef offset is 0: every glyph is
    // class 0, so the rule (input: class 0, class 0) matches 5 6 and
    // applies lookup 1 at its second glyph.
    var st = bytes(gpa);
    try st.u16s(&.{2});
    const cov = try st.offset();
    try st.u16s(&.{ 0, 1 }); // no ClassDef, one class set
    const set = try st.offset();
    try st.child(cov, 0, try coverage(gpa, &.{5}));
    var cs = bytes(gpa);
    try cs.u16s(&.{1});
    const rule = try cs.offset();
    try cs.child(rule, 0, &.{ 0, 2, 0, 1, 0, 0, 0, 1, 0, 1 }); // 2 glyphs, 1 record, class 0, (1, lookup 1)
    try st.child(set, 0, cs.buf.items);
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 5, .subtables = &.{st.buf.items} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{6}, 1)} },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 5, 7 }, try run(gpa, &f, &.{ 5, 6 }, .{}, null));
}

test "reverse chaining substitutes right to left" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // 5 before a 6 or a 60 becomes 60: right to left, so a whole run of
    // 5s before a 6 turns over, as long arrows do.
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 8, .subtables = &.{try reverse(gpa, &.{5}, &.{60}, &.{}, &.{&.{ 6, 60 }})} },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 60, 60, 60, 6, 5 }, try run(gpa, &f, &.{ 5, 5, 5, 6, 5 }, .{}, null));
    // Inside an extension too.
    const g = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 7, .subtables = &.{try extension(gpa, 8, try reverse(gpa, &.{5}, &.{60}, &.{}, &.{&.{ 6, 60 }}))} },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 60, 60, 6 }, try run(gpa, &g, &.{ 5, 5, 6 }, .{}, null));
}

test "work is bounded even when offsets are shared to make a table huge" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // A chained-context subtable whose rule set has 1000 offsets to one
    // rule that fails on its second glyph, 8 times in one lookup: 8000
    // rules tried per glyph unless the work is bounded.
    var st = bytes(gpa);
    try st.u16s(&.{1});
    const cov = try st.offset();
    try st.u16s(&.{1});
    const set = try st.offset();
    try st.child(cov, 0, try coverage(gpa, &.{5}));
    var rs = bytes(gpa);
    try rs.u16s(&.{1000});
    for (0..1000) |_| try rs.u16s(&.{2 + 2 * 1000});
    try rs.u16s(&.{ 0, 2, 9, 0, 0 }); // no backtrack, input 5 9, no lookahead, no records
    try st.child(set, 0, rs.buf.items);
    var subs: [8][]const u8 = undefined;
    for (&subs) |*x| x.* = st.buf.items;
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{.{ .kind = 6, .subtables = &subs }}), null);
    var items: std.ArrayList(Item) = .empty;
    for (0..200) |i| try items.append(gpa, .{ .glyph = 5, .byte = @intCast(i) });
    try testing.expect(try applyWork(gpa, &f, &items, .{}) <= 1_000_000);
}
