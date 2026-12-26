// SPDX-License-Identifier: MIT

//! The Indic shaper (#404): Devanagari, Bengali, Gurmukhi, Gujarati,
//! Oriya, Tamil, Telugu, Kannada and Malayalam, as HarfBuzz shapes them
//! (hb-ot-shaper-indic.cc), which follows Microsoft's script development
//! specs. A run's glyphs come in with each character's shaping category,
//! position and syllable (text/indic.zig); then:
//!
//! 1. `ccmp` and `locl`, within each syllable;
//! 2. consonants' positions from the font: one with a below-base or
//!    post-base form (`blwf`, `vatu`, `pstf`, `pref` substitute it next to
//!    a virama) is placed there; a broken syllable (a mark with no base)
//!    gets a dotted circle (U+25CC) to sit on;
//! 3. initial reordering, per syllable: the base consonant found (from
//!    the end, past consonants with below or post forms; an initial
//!    Ra + virama is a reph when `rphf` makes one), pre-base matras put
//!    before the base, marks sorted by position, and each glyph marked for
//!    the features that apply to it (`rphf` on the reph, `half` before the
//!    base, `blwf`, `abvf`, `pstf` after it, `pref` on the Halant-Ra
//!    pair); ZWNJ stops a half form;
//! 4. the basic features one at a time, in order: `nukt`, `akhn`, `rphf`,
//!    `rkrf`, `pref`, `blwf`, `abvf`, `half`, `pstf`, `vatu`, `cjct`;
//! 5. final reordering, per syllable: pre-base matras moved after the
//!    half forms to just before the base, the reph moved to its script's
//!    place, a pre-base-reordering consonant moved before the base, `init`
//!    on a matra that starts a word;
//! 6. the presentation features together: `init`, `pres`, `abvs`, `blws`,
//!    `psts`, `haln`, with `rlig`, `rclt`, `calt`, `clig` (no `liga`).
//!
//! Clusters are merged where glyphs move, as HarfBuzz's are: a syllable's
//! reordered glyphs share the first's byte. New-spec fonts (`dev2`...)
//! and old-spec ones (`deva`...) are both shaped; old-spec moves the
//! first post-base virama after the last consonant.
//!
//! Spec: https://learn.microsoft.com/typography/script-development/devanagari
//! (and the other scripts' pages); HarfBuzz's code is the reference its
//! tests compare against.
// ponytail: no syllable longer than `max_syllable` characters (a longer
// one is shaped in pieces); glyphs GSUB adds past `max_window` stay
// where they are, after those reordered; `rlig`/`calt`/`clig` don't cross syllables;
// a virama a ligature made and a multiple substitution split again
// isn't taken back as a virama; the old-spec path follows HarfBuzz but
// no old-spec font checks it (test/indic's are all `dev2`...); a mark
// after a joiner can attach or substitute differently from HarfBuzz
// (random strings: 1 in 2,000). The Universal Shaping Engine's scripts
// (Sinhala, Tibetan...) are font/use.zig's; Khmer's and Myanmar's,
// font/khmer.zig's and font/myanmar.zig's.

const std = @import("std");
const Font = @import("Font.zig");
const gsub = @import("gsub.zig");
const otl = @import("otl.zig");
const Item = gsub.Item;

/// A character's shaping category (HarfBuzz's indic categories, from
/// Indic_Syllabic_Category).
pub const Category = enum(u8) {
    x,
    c,
    v,
    n,
    h,
    zwnj,
    zwj,
    m,
    sm,
    a,
    vd,
    placeholder,
    dotted_circle,
    rs,
    mpst,
    repha,
    ra,
    cm,
    symbol,
    cs,
    sm_pst,
    // Khmer's and Myanmar's (#823, #824): vowel signs by their place,
    // Khmer's register shifters and sign groups, Myanmar's asat,
    // medials, pwo tones, variation selectors.
    v_abv,
    v_blw,
    v_pre,
    v_pst,
    robatic,
    xgroup,
    ygroup,
    asat,
    mh,
    ml,
    mr,
    mw,
    my,
    pt,
    vs,
};

/// Where a character goes in its syllable, left to right (HarfBuzz's
/// `ot_position_t`, from Indic_Positional_Category).
pub const Position = enum(u8) {
    start,
    ra_to_become_reph,
    pre_m,
    pre_c,
    base_c,
    after_main,
    above_c,
    before_sub,
    below_c,
    after_sub,
    before_post,
    post_c,
    after_post,
    smvd,
    end,
};

/// What a syllable is (`Item.syllable`'s low bits).
pub const Kind = enum(u3) { consonant, vowel, standalone, symbol, broken, non_indic };

/// The script, where its shaping differs.
pub const Script = enum { devanagari, bengali, gurmukhi, gujarati, oriya, tamil, telugu, kannada, malayalam };

const RephMode = enum { implicit, explicit, log_repha };

/// A script's shaping: its virama, where a reph goes, how one is made,
/// whether `blwf` applies before the base too.
pub const Config = struct {
    script: Script,
    virama: u21,
    reph_pos: Position,
    reph_mode: RephMode = .implicit,
    blwf_post_only: bool = false,

    /// HarfBuzz's `indic_configs`.
    pub fn of(s: Script) Config {
        return switch (s) {
            .devanagari => .{ .script = s, .virama = 0x094D, .reph_pos = .before_post },
            .bengali => .{ .script = s, .virama = 0x09CD, .reph_pos = .after_sub },
            .gurmukhi => .{ .script = s, .virama = 0x0A4D, .reph_pos = .before_sub },
            .gujarati => .{ .script = s, .virama = 0x0ACD, .reph_pos = .before_post },
            .oriya => .{ .script = s, .virama = 0x0B4D, .reph_pos = .after_main },
            .tamil => .{ .script = s, .virama = 0x0BCD, .reph_pos = .after_post },
            .telugu => .{ .script = s, .virama = 0x0C4D, .reph_pos = .after_post, .reph_mode = .explicit, .blwf_post_only = true },
            .kannada => .{ .script = s, .virama = 0x0CCD, .reph_pos = .after_post, .blwf_post_only = true },
            .malayalam => .{ .script = s, .virama = 0x0D4D, .reph_pos = .after_main, .reph_mode = .log_repha },
        };
    }
};

/// Characters a syllable may hold; longer ones are cut.
pub const max_syllable = 63;

/// Glyphs the initial reorder takes of a syllable: its characters, a
/// dotted circle put in, and 8 more for what `ccmp`/`locl` grew it by.
/// The final reorder takes 8 more again, for the basic features'.
const max_window = max_syllable + 1 + 8;

// Feature bits in `Item.mask`.
const rphf: u16 = 1;
const pref: u16 = 2;
const blwf: u16 = 4;
const abvf: u16 = 8;
const half: u16 = 16;
const pstf: u16 = 32;
const init_bit: u16 = 64;

/// One basic feature's stage.
fn basic(comptime tag: []const u8, comptime bit: u16) gsub.Stage {
    return if (bit == 0)
        .{ .tags = &.{tag[0..4].*}, .per_syllable = true }
    else
        .{ .tags = &.{}, .masked = &.{.{ .tag = tag[0..4].*, .bit = bit }}, .per_syllable = true };
}

const first_stage = [_]gsub.Stage{.{ .tags = &.{ "locl".*, "ccmp".* }, .per_syllable = true }};
const basic_stages = [_]gsub.Stage{
    basic("nukt", 0),    basic("akhn", 0),    basic("rphf", rphf), basic("rkrf", 0),
    basic("pref", pref), basic("blwf", blwf), basic("abvf", abvf), basic("half", half),
    basic("pstf", pstf), basic("vatu", 0),    basic("cjct", 0),
};
const last_stages = [_]gsub.Stage{.{
    .tags = &.{ "pres".*, "abvs".*, "blws".*, "psts".*, "haln".*, "rlig".*, "rclt".* },
    .ligatures = &.{ "calt".*, "clig".* },
    .masked = &.{.{ .tag = "init".*, .bit = init_bit }},
    .per_syllable = true,
}};

/// What the shaper knows of the font for one run.
const Plan = struct {
    gpa: std.mem.Allocator,
    font: *const Font,
    cfg: Config,
    script: []const [4]u8,
    old_spec: bool,
    virama: u16,
    has: struct { rphf: bool, pref: bool, blwf: bool, pstf: bool, vatu: bool },

    fn hasFeature(p: *const Plan, tag: []const u8) bool {
        const table = p.font.tables.gsub orelse return false;
        var out: [1]u16 = undefined;
        return otl.featureLookups(table, p.script, &.{tag[0..4].*}, false, &out).len > 0;
    }

    /// Whether `tag`'s lookups apply to `glyphs`, alone (HarfBuzz's
    /// would_substitute: zero context but for old-spec fonts and
    /// Malayalam).
    fn wouldSubstitute(p: *const Plan, comptime tag: []const u8, glyphs: []const u16) error{OutOfMemory}!bool {
        const zero = !p.old_spec and p.cfg.script != .malayalam;
        return gsub.wouldApply(p.gpa, p.font, p.script, tag[0..4].*, glyphs, zero);
    }
};

/// Shapes `items` (a run of one Indic script, each with its category,
/// position and syllable) through `font`'s GSUB, reordering as the
/// script asks.
pub fn shape(gpa: std.mem.Allocator, font: *const Font, items: *std.ArrayList(Item), cfg: Config, script: []const [4]u8, ligatures: bool) error{OutOfMemory}!void {
    if (items.items.len == 0) return;
    var p: Plan = .{ .gpa = gpa, .font = font, .cfg = cfg, .script = script, .old_spec = false, .virama = font.glyphIndex(cfg.virama), .has = undefined };
    p.old_spec = oldSpec(font, script);
    p.has = .{ .rphf = p.hasFeature("rphf"), .pref = p.hasFeature("pref"), .blwf = p.hasFeature("blwf"), .pstf = p.hasFeature("pstf"), .vatu = p.hasFeature("vatu") };
    const opts: gsub.StageOptions = .{ .ligatures = ligatures };

    try gsub.applyStagesWith(gpa, font, items, script, &first_stage, opts);
    try consonantPositions(&p, items.items);
    try dottedCircles(&p, items);
    var start: usize = 0;
    while (start < items.items.len) {
        const end = syllableEnd(items.items, start);
        try initialReorder(&p, items.items, start, end);
        start = end;
    }
    // The required feature went with the first stage, once.
    const later: gsub.StageOptions = .{ .ligatures = ligatures, .required = false };
    try gsub.applyStagesWith(gpa, font, items, script, &basic_stages, later);
    start = 0;
    while (start < items.items.len) {
        const end = syllableEnd(items.items, start);
        finalReorder(&p, items.items, start, end);
        start = end;
    }
    try gsub.applyStagesWith(gpa, font, items, script, &last_stages, later);
}

/// Whether the font's script tag chosen for `script` is an old-spec one
/// (`deva`, not `dev2`).
fn oldSpec(font: *const Font, script: []const [4]u8) bool {
    const table = font.tables.gsub orelse return true;
    // As HarfBuzz: the script the font has, `ory2` new, `orya` or none
    // old (a font's DFLT taken for an Indic script is old too).
    const tag = otl.chosenScript(table, script) orelse return true;
    return tag[3] != '2' and tag[3] != '3';
}

fn syllableEnd(items: []const Item, start: usize) usize {
    var end = start + 1;
    while (end < items.len and items[end].syllable == items[start].syllable) end += 1;
    return end;
}

fn kindOf(it: Item) Kind {
    return @fromBackingInt(@intCast(@as(u3, @truncate(it.syllable))));
}

fn isOneOf(it: Item, comptime cats: []const Category) bool {
    if (it.flags.ligated) return false;
    inline for (cats) |c| if (it.cat == c) return true;
    return false;
}

const consonants = [_]Category{ .c, .cs, .ra, .cm, .v, .placeholder, .dotted_circle };
fn isConsonant(it: Item) bool {
    return isOneOf(it, &consonants);
}
fn isJoiner(it: Item) bool {
    return isOneOf(it, &.{ .zwj, .zwnj });
}
fn isHalant(it: Item) bool {
    return isOneOf(it, &.{.h});
}

/// A consonant with a below-base or post-base form is placed there.
fn consonantPositions(p: *const Plan, items: []Item) error{OutOfMemory}!void {
    if (p.virama == 0) return;
    // A consonant's position asked of the font once a run: a script has
    // a few dozen consonants, the run may have thousands of syllables.
    var known: [64]struct { glyph: u16, pos: Position } = undefined;
    var n: usize = 0;
    for (items) |*it| if (it.pos == .base_c) {
        if (for (known[0..n]) |k| {
            if (k.glyph == it.glyph) break k.pos;
        } else null) |pos| {
            it.pos = pos;
            continue;
        }
        const g = [3]u16{ p.virama, it.glyph, p.virama };
        it.pos = if ((p.has.blwf and (try p.wouldSubstitute("blwf", g[0..2]) or try p.wouldSubstitute("blwf", g[1..3]))) or
            (p.has.vatu and (try p.wouldSubstitute("vatu", g[0..2]) or try p.wouldSubstitute("vatu", g[1..3]))))
            .below_c
        else if ((p.has.pstf and (try p.wouldSubstitute("pstf", g[0..2]) or try p.wouldSubstitute("pstf", g[1..3]))) or
            (p.has.pref and (try p.wouldSubstitute("pref", g[0..2]) or try p.wouldSubstitute("pref", g[1..3]))))
            .post_c
        else
            .base_c;
        if (n < known.len) {
            known[n] = .{ .glyph = it.glyph, .pos = it.pos };
            n += 1;
        }
    };
}

/// A dotted circle at the start of each broken syllable (after a reph),
/// when the font has one.
fn dottedCircles(p: *const Plan, items: *std.ArrayList(Item)) error{OutOfMemory}!void {
    const circle = p.font.glyphIndex(0x25CC);
    if (circle == 0) return;
    // One pass over the syllables into a new list: inserting in place
    // would cost each broken cluster the rest of the run.
    var any = false;
    var i: usize = 0;
    while (i < items.items.len) : (i = syllableEnd(items.items, i)) {
        if (kindOf(items.items[i]) == .broken) any = true;
    }
    if (!any) return;
    var out: std.ArrayList(Item) = .empty;
    errdefer out.deinit(p.gpa);
    try out.ensureTotalCapacity(p.gpa, items.items.len + 1);
    i = 0;
    while (i < items.items.len) {
        const start = i;
        const end = syllableEnd(items.items, start);
        i = end;
        const s = items.items;
        if (kindOf(s[start]) != .broken) {
            try out.appendSlice(p.gpa, s[start..end]);
            continue;
        }
        var at = start;
        if (s[at].cat == .repha) {
            at += 1;
        } else if (at + 1 < end and s[at].cat == .ra and s[at + 1].cat == .h) at += 2;
        var dot = s[@min(at, end - 1)];
        dot.glyph = circle;
        dot.cat = .dotted_circle;
        dot.pos = .end;
        dot.flags = .{};
        dot.mask = 0;
        dot.syllable = (dot.syllable & ~@as(u16, 7)) | @backingInt(Kind.standalone);
        const first = out.items.len;
        try out.appendSlice(p.gpa, s[start..at]);
        try out.append(p.gpa, dot);
        try out.appendSlice(p.gpa, s[at..end]);
        for (out.items[first..]) |*it| it.syllable = dot.syllable;
    }
    items.deinit(p.gpa);
    items.* = out;
}

/// HarfBuzz's merge_clusters, shared with GSUB's ligatures.
const mergeClusters = gsub.mergeClusters;

fn initialReorder(p: *const Plan, items: []Item, start: usize, end_in: usize) error{OutOfMemory}!void {
    switch (kindOf(items[start])) {
        .consonant, .vowel, .standalone, .broken => {},
        .symbol, .non_indic => return,
    }
    const end = @min(end_in, start + max_window);
    const s = items;
    const cfg = p.cfg;

    if (cfg.script == .kannada and start + 3 <= end and s[start].cat == .ra and s[start + 1].cat == .h and s[start + 2].cat == .zwj) {
        mergeClusters(s, start + 1, start + 3);
        std.mem.swap(Item, &s[start + 1], &s[start + 2]);
    }

    // 1. The base consonant.
    var base = end;
    var has_reph = false;
    var limit = start;
    if (p.has.rphf and start + 3 <= end and
        ((cfg.reph_mode == .implicit and !isJoiner(s[start + 2])) or (cfg.reph_mode == .explicit and s[start + 2].cat == .zwj)))
    {
        const g = [3]u16{ s[start].glyph, s[start + 1].glyph, if (cfg.reph_mode == .explicit) s[start + 2].glyph else 0 };
        if (try p.wouldSubstitute("rphf", g[0..2]) or (cfg.reph_mode == .explicit and try p.wouldSubstitute("rphf", g[0..3]))) {
            limit += 2;
            while (limit < end and isJoiner(s[limit])) limit += 1;
            base = start;
            has_reph = true;
        }
    } else if (cfg.reph_mode == .log_repha and s[start].cat == .repha) {
        limit += 1;
        while (limit < end and isJoiner(s[limit])) limit += 1;
        base = start;
        has_reph = true;
    }
    {
        var i = end;
        var seen_below = false;
        while (true) {
            i -= 1;
            if (isConsonant(s[i])) {
                if (s[i].pos != .below_c and (s[i].pos != .post_c or seen_below)) {
                    base = i;
                    break;
                }
                if (s[i].pos == .below_c) seen_below = true;
                base = i;
            } else if (start < i and s[i].cat == .zwj and s[i - 1].cat == .h) break;
            if (i <= limit) break;
        }
    }
    if (has_reph and base == start and limit - base <= 2) has_reph = false;

    // Positions: before the base at most pre-consonant; the base; a reph.
    for (s[start..base]) |*it| it.pos = @fromBackingInt(@intCast(@min(@backingInt(Position.pre_c), @backingInt(it.pos))));
    if (base < end) s[base].pos = .base_c;
    if (has_reph) s[start].pos = .ra_to_become_reph;

    // Old spec: the first post-base virama after the last consonant.
    if (p.old_spec) {
        const no_double = cfg.script == .kannada;
        var i = base + 1;
        while (i < end) : (i += 1) if (s[i].cat == .h) {
            var j = end - 1;
            while (j > i) : (j -= 1) if (isConsonant(s[j]) or (no_double and s[j].cat == .h)) break;
            if (s[j].cat != .h and j > i) {
                const t = s[i];
                std.mem.copyForwards(Item, s[i..j], s[i + 1 .. j + 1]);
                s[j] = t;
            }
            break;
        };
    }

    // Marks go with the character before them.
    {
        var last: Position = .start;
        for (start..end) |i| {
            const it = &s[i];
            if (isOneOfRaw(it.*, &.{ .zwj, .zwnj, .n, .rs, .cm, .h })) {
                it.pos = last;
                if (it.cat == .h and it.pos == .pre_m) {
                    // Uniscribe leaves a virama after a left matra where it is.
                    var j = i;
                    while (j > start) : (j -= 1) if (s[j - 1].pos != .pre_m) {
                        it.pos = s[j - 1].pos;
                        break;
                    };
                }
            } else if (it.pos != .smvd) {
                if (it.cat == .mpst and i > start and s[i - 1].cat == .sm) s[i - 1].pos = it.pos;
                last = it.pos;
            }
        }
    }
    // A post-base consonant owns what comes before it since the last
    // consonant or matra.
    {
        var last = base;
        for (@min(base + 1, end)..end) |i| {
            if (isConsonant(s[i])) {
                for (last + 1..i) |j| if (@backingInt(s[j].pos) < @backingInt(Position.smvd)) {
                    s[j].pos = s[i].pos;
                };
                last = i;
            } else if (isOneOfRaw(s[i], &.{ .m, .mpst })) last = i;
        }
    }

    // Sorted by position, stably; the original order kept to merge
    // clusters of what moved after the base.
    var from: [max_window]u8 = undefined;
    var keyed: [max_window]struct { Item, u8 } = undefined;
    const n = end - start;
    for (0..n) |k| keyed[k] = .{ s[start + k], @intCast(k) };
    std.sort.insertion(struct { Item, u8 }, keyed[0..n], {}, struct {
        fn lt(_: void, a: struct { Item, u8 }, b: struct { Item, u8 }) bool {
            return @backingInt(a[0].pos) < @backingInt(b[0].pos);
        }
    }.lt);
    for (0..n) |k| {
        s[start + k] = keyed[k][0];
        from[k] = keyed[k][1];
    }
    // The base again; a run of left matras flipped.
    base = end;
    var first_left: usize = end;
    var last_left: usize = end;
    for (start..end) |i| {
        if (s[i].pos == .base_c) {
            base = i;
            break;
        } else if (s[i].pos == .pre_m) {
            if (first_left == end) first_left = i;
            last_left = i;
        }
    }
    if (first_left < last_left) {
        std.mem.reverse(Item, s[first_left .. last_left + 1]);
        var i = first_left;
        for (first_left..last_left + 1) |j| if (isOneOfRaw(s[j], &.{ .m, .mpst })) {
            std.mem.reverse(Item, s[i .. j + 1]);
            i = j + 1;
        };
    }
    if (p.old_spec) {
        mergeClusters(s, base, end);
    } else {
        // Each cycle of the permutation after the base: its span merged.
        var seen: [max_window]bool = @splat(false);
        for (base - start..n) |k| {
            if (seen[k]) continue;
            var lo = k;
            var hi = k;
            var j: usize = from[k];
            seen[k] = true;
            while (j != k) {
                lo = @min(lo, j);
                hi = @max(hi, j);
                seen[j] = true;
                j = from[j];
            }
            mergeClusters(s, start + @max(base - start, lo), start + hi + 1);
        }
    }

    // Masks: where each feature may apply.
    for (start..end) |i| {
        if (s[i].pos != .ra_to_become_reph) break;
        s[i].mask |= rphf;
    }
    var pre: u16 = half;
    if (!p.old_spec and !cfg.blwf_post_only) pre |= blwf;
    for (s[start..base]) |*it| it.mask |= pre;
    for (s[@min(base + 1, end)..end]) |*it| it.mask |= blwf | abvf | pstf;
    if (p.old_spec and cfg.script == .devanagari) {
        // The old spec's eyelash Ra: below form under a half form too.
        var i = start;
        while (i + 1 < base) : (i += 1) if (s[i].cat == .ra and s[i + 1].cat == .h and (i + 2 == base or s[i + 2].cat != .zwj)) {
            s[i].mask |= blwf;
            s[i + 1].mask |= blwf;
        };
    }
    if (p.has.pref and base + 2 < end) {
        var i = base + 1;
        while (i + 1 < end) : (i += 1) {
            if (try p.wouldSubstitute("pref", &.{ s[i].glyph, s[i + 1].glyph })) {
                s[i].mask |= pref;
                s[i + 1].mask |= pref;
                break;
            }
        }
    }
    // ZWNJ: no half form before it.
    for (start + 1..end) |i| if (isJoiner(s[i]) and s[i].cat == .zwnj) {
        var j = i;
        while (true) {
            j -= 1;
            s[j].mask &= ~half;
            if (j <= start or isConsonant(s[j])) break;
        }
    };
}

fn isOneOfRaw(it: Item, comptime cats: []const Category) bool {
    inline for (cats) |c| if (it.cat == c) return true;
    return false;
}

fn finalReorder(p: *const Plan, items: []Item, start: usize, end_in: usize) void {
    const s = items;
    const end = @min(end_in, start + max_window + 8);
    const cfg = p.cfg;
    var try_pref = p.has.pref;

    // The base: the first glyph at or after the base position.
    var base = start;
    while (base < end) : (base += 1) if (@backingInt(s[base].pos) >= @backingInt(Position.base_c)) {
        if (try_pref and base + 1 < end) {
            for (base + 1..end) |i| if (s[i].mask & pref != 0) {
                if (!(s[i].flags.substituted and s[i].flags.ligated and !s[i].flags.multiplied)) {
                    base = i;
                    while (base < end and isHalant(s[base])) base += 1;
                    if (base < end) s[base].pos = .base_c;
                    try_pref = false;
                }
                break;
            };
            if (base == end) break;
        }
        if (cfg.script == .malayalam) {
            var i = base + 1;
            while (i < end) : (i += 1) {
                while (i < end and isJoiner(s[i])) i += 1;
                if (i == end or !isHalant(s[i])) break;
                i += 1;
                while (i < end and isJoiner(s[i])) i += 1;
                if (i < end and isConsonant(s[i]) and s[i].pos == .below_c) {
                    base = i;
                    s[base].pos = .base_c;
                }
            }
        }
        if (start < base and @backingInt(s[base].pos) > @backingInt(Position.base_c)) base -= 1;
        break;
    };
    if (base == end and start < base and isOneOf(s[base - 1], &.{.zwj})) base -= 1;
    if (base < end) while (start < base and isOneOf(s[base], &.{ .n, .h })) {
        base -= 1;
    };

    // Pre-base matras: to just before the base, after any half forms.
    if (start + 1 < end and start < base) {
        var new_pos: usize = if (base == end) base - 2 else base - 1;
        if (cfg.script != .malayalam and cfg.script != .tamil) {
            while (true) {
                while (new_pos > start and !isOneOf(s[new_pos], &.{ .m, .mpst, .h })) new_pos -= 1;
                if (isHalant(s[new_pos]) and s[new_pos].pos != .pre_m) {
                    if (new_pos + 1 < end and s[new_pos + 1].cat == .zwj and new_pos > start) {
                        new_pos -= 1;
                        continue;
                    }
                } else new_pos = start;
                break;
            }
        }
        if (start < new_pos and s[new_pos].pos != .pre_m) {
            var i = new_pos;
            while (i > start) : (i -= 1) if (s[i - 1].pos == .pre_m) {
                const old = i - 1;
                if (old < base and base <= new_pos) base -= 1;
                const t = s[old];
                std.mem.copyForwards(Item, s[old..new_pos], s[old + 1 .. new_pos + 1]);
                s[new_pos] = t;
                mergeClusters(s, new_pos, @min(end, base + 1));
                new_pos -= 1;
            };
        } else {
            for (start..base) |i| if (s[i].pos == .pre_m) {
                mergeClusters(s, i, @min(end, base + 1));
                break;
            };
        }
    }

    // The reph: to its script's place.
    if (start + 1 < end and s[start].pos == .ra_to_become_reph and
        ((s[start].cat == .repha) != (s[start].flags.ligated and !s[start].flags.multiplied)))
    {
        const new_reph = rephPlace(s, start, end, base, cfg.reph_pos);
        mergeClusters(s, start, new_reph + 1);
        const reph = s[start];
        std.mem.copyForwards(Item, s[start..new_reph], s[start + 1 .. new_reph + 1]);
        s[new_reph] = reph;
        if (start < base and base <= new_reph) base -= 1;
    }

    // A pre-base-reordering consonant: before the base.
    if (try_pref and base + 1 < end) {
        for (base + 1..end) |i| if (s[i].mask & pref != 0) {
            if (s[i].flags.ligated and !s[i].flags.multiplied) {
                var new_pos = base;
                if (cfg.script != .malayalam and cfg.script != .tamil) {
                    while (new_pos > start and !isOneOf(s[new_pos - 1], &.{ .m, .mpst, .h })) new_pos -= 1;
                }
                if (new_pos > start and isHalant(s[new_pos - 1]) and new_pos < end and isJoiner(s[new_pos])) new_pos += 1;
                mergeClusters(s, new_pos, i + 1);
                const t = s[i];
                std.mem.copyBackwards(Item, s[new_pos + 1 .. i + 1], s[new_pos..i]);
                s[new_pos] = t;
                if (new_pos <= base and base < i) base += 1;
            }
            break;
        };
    }

    // A matra starting a word: its initial form.
    if (s[start].pos == .pre_m and (start == 0 or !startsAfterLetter(s[start - 1]))) s[start].mask |= init_bit;
}

/// Whether the glyph before a syllable is part of a word (a letter or
/// mark: HarfBuzz's general categories Cf to Mn); approximated by its
/// shaping category.
fn startsAfterLetter(prev: Item) bool {
    return prev.flags.word_char;
}

fn rephPlace(s: []const Item, start: usize, end: usize, base: usize, pos: Position) usize {
    if (pos != .after_post) {
        // 1. After the first explicit halant before the base.
        var r = start + 1;
        while (r < base and !isHalant(s[r])) r += 1;
        if (r < base and isHalant(s[r])) {
            if (r + 1 < base and isJoiner(s[r + 1])) r += 1;
            return r;
        }
        if (pos == .after_main) {
            r = base;
            while (r + 1 < end and @backingInt(s[r + 1].pos) <= @backingInt(Position.after_main)) r += 1;
            if (r < end) return r;
        }
        if (pos == .after_sub) {
            r = base;
            while (r + 1 < end and !(s[r + 1].pos == .post_c or s[r + 1].pos == .after_post or s[r + 1].pos == .smvd)) r += 1;
            if (r < end) return r;
        }
    }
    // 5. After the first halant before the base, else at the end before
    // the syllable modifiers.
    var r = start + 1;
    while (r < base and !isHalant(s[r])) r += 1;
    if (r < base and isHalant(s[r])) {
        if (r + 1 < base and isJoiner(s[r + 1])) r += 1;
        return r;
    }
    r = end - 1;
    while (r > start and s[r].pos == .smvd) r -= 1;
    if (isHalant(s[r])) {
        for (base + 1..r) |i| if (isOneOf(s[i], &.{ .m, .mpst })) {
            r -= 1;
        };
    }
    return r;
}
