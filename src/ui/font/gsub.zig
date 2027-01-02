// SPDX-License-Identifier: MIT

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
//! marks (by their GDEF class), or marks outside a mark filtering set or
//! attachment class, while matching (otl.Gdef); contexts are matched by
//! otl.context, which GPOS shares.
//!
//! The script's features: each run of text has one script
//! (text/script.zig), and `Options.script` names its OpenType tags; the
//! font's entry for the first it has, else `DFLT`, `dflt` or `latn`
//! (otl.langSys, as HarfBuzz picks), gives the features applied. This
//! is the seam a script's own shaper hooks into. Joining scripts
//! (Arabic, Syriac, ...: `Options.joining`) apply theirs in stages, as
//! HarfBuzz's Arabic shaper does: `ccmp` and `locl`; then each of
//! `isol`, `fina`, `fin2`, `fin3`, `medi`, `med2`, `init` alone, at the
//! glyphs whose `Item.form` (text/joining.zig) it names (a ligature's
//! every component of that form, a context's nested lookups too); then
//! `rlig`
//! (lam-alef); then `rclt` and `calt`; then `mset`, `liga`, `clig`.
//! Within a stage lookups go in lookup order; a stage sees what the one
//! before made.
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
// calt, clig, liga), the joining ones and the Indic shaper's
// (font/indic.zig), with no per-range on/off; alternate (3) lookups are
// not applied. ZWJ and
// ZWNJ are matched like any glyph (HarfBuzz passes over ZWJ in most
// features' contexts).

const std = @import("std");
const Font = @import("Font.zig");
const otl = @import("otl.zig");
const sub = otl.sub;
const be = otl.be;
const indic = @import("indic.zig");
const use_shaper = @import("use.zig");

/// One glyph of the buffer substitution works on, the byte of the text
/// it came from (its cluster), and its joining form (text/joining.zig):
/// which of the joining features (`isol`, `fina`, ...) apply to it when
/// `Options.joining` is on. The Indic shaper's (font/indic.zig): the
/// character's category and position, its syllable, the features that
/// may apply to it (`mask`).
pub const Item = struct {
    glyph: u16,
    /// Its cluster: shaping may merge several glyphs' into the first's.
    byte: u32,
    form: Form = .none,
    /// The byte its character starts at, whatever its cluster.
    origin: u32 = 0,
    /// A masked feature (`Stage.masked`) applies to it when its bit is
    /// here.
    mask: u16 = 0,
    /// Its syllable, numbered from 1 (low three bits: its `indic.Kind`);
    /// 0 for none. A per-syllable stage's lookups don't match across a
    /// change of it.
    syllable: u16 = 0,
    cat: indic.Category = .x,
    pos: indic.Position = .end,
    /// Its USE category (font/use.zig): what the Universal Shaping
    /// Engine's reordering reads.
    use: use_shaper.Category = .o,
    flags: Flags = .{},
    /// Ligature properties, HarfBuzz's lig_props: a ligature's id (the
    /// top three bits) and, on the ligature, a flag (`lig_base`) and its
    /// component count; on a mark inside or after it (or a multiple
    /// substitution's glyph), which component it goes with (from 1). What
    /// GPOS's mark-to-ligature and mark-to-mark read (`ligId`, `ligComp`).
    lig: u8 = 0,
};

const lig_base: u8 = 0x10;

/// `it`'s ligature id: the ligature it is or belongs to, 0 for none.
pub fn ligId(it: Item) u3 {
    return @intCast(it.lig >> 5);
}

/// The component of its ligature `it` goes with (from 1); 0 for a
/// ligature itself or a glyph in none.
pub fn ligComp(it: Item) u4 {
    return if (it.lig & lig_base != 0) 0 else @truncate(it.lig);
}

fn setLigMark(it: *Item, id: u3, comp: usize) void {
    it.lig = @as(u8, id) << 5 | @as(u4, @truncate(comp));
}

/// What substitution did to a glyph, and whether its character is a
/// letter, mark or format character (the Indic shaper's word test).
pub const Flags = packed struct(u8) {
    substituted: bool = false,
    ligated: bool = false,
    multiplied: bool = false,
    word_char: bool = false,
    /// A default ignorable (ZWJ, ZWNJ, a bidi mark) drawn as nothing:
    /// positioning passes over it, as HarfBuzz's.
    ignorable: bool = false,
    /// A multiple substitution's glyph after its first (HarfBuzz's
    /// non-zero lig_comp): the USE shaper moves only the first.
    part: bool = false,
    /// A ZWJ among the default ignorables: GPOS's `mark` and `mkmk`
    /// don't pass over it.
    zwj: bool = false,
    /// A ligature's component, gone from the buffer: skipped until the
    /// lookup's pass ends and takes them all out at once (`Ctx.compact`),
    /// so a pass of many ligatures stays linear.
    gone: bool = false,
};

/// A cursive script's joining form, named by the feature that gives it:
/// isolated, final (Syriac's second and third final for Alaph), medial
/// (second medial), initial; `none` for characters that don't join.
pub const Form = enum(u3) { none, isol, fina, fin2, fin3, medi, med2, init };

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
    /// The text joins (Arabic, Syriac, ...: `text.joining`): the
    /// features apply in the stages HarfBuzz's Arabic shaper has, each of
    /// `isol`, `fina`, `fin2`, `fin3`, `medi`, `med2` and `init` to the
    /// glyphs of its `Item.form` only.
    joining: bool = false,
    /// #1151: more features (OpenType tags: `tnum`, `ss01`, `smcp`...),
    /// applied after the default ones (a joining run's: after its
    /// joining stages).
    features: []const [4]u8 = &.{},
};

/// Lookups the chosen features may name: a real font names a few
/// hundred at most (JetBrains Mono's `calt`: 154).
const max_lookups = 1024;
/// How deep contexts may nest lookups (HarfBuzz allows 6).
const max_depth = 6;
const max_context = otl.max_context;

/// Applies `f`'s substitutions to `items` in place.
pub fn apply(gpa: std.mem.Allocator, f: *const Font, items: *std.ArrayList(Item), options: Options) error{OutOfMemory}!void {
    const more = [_]Stage{ default_stages[0], .{ .tags = options.features } };
    var joined_more: [joining_stages.len + 1]Stage = undefined;
    @memcpy(joined_more[0..joining_stages.len], &joining_stages);
    joined_more[joining_stages.len] = .{ .tags = options.features };
    const stages: []const Stage = if (options.joining)
        (if (options.features.len > 0) &joined_more else &joining_stages)
    else if (options.features.len > 0) &more else &default_stages;
    _ = try applyWork(gpa, f, items, options.script, stages, .{ .ligatures = options.ligatures });
}

/// What applies besides a stage's own features.
pub const StageOptions = struct {
    ligatures: bool = true,
    /// The language system's required feature with the first stage: off
    /// for a shaper's later calls, as HarfBuzz applies it once.
    required: bool = true,
};

/// Applies `stages` of `f`'s substitutions for `script` to `items`, in
/// order: a shaper's own (font/indic.zig). The first stage also applies
/// the required feature.
pub fn applyStages(gpa: std.mem.Allocator, f: *const Font, items: *std.ArrayList(Item), script: []const [4]u8, stages: []const Stage) error{OutOfMemory}!void {
    _ = try applyWork(gpa, f, items, script, stages, .{});
}

/// `applyStages` with `opts`.
pub fn applyStagesWith(gpa: std.mem.Allocator, f: *const Font, items: *std.ArrayList(Item), script: []const [4]u8, stages: []const Stage, opts: StageOptions) error{OutOfMemory}!void {
    _ = try applyWork(gpa, f, items, script, stages, opts);
}

/// A lookup to apply and the `Item.mask` bit it needs (0: any glyph).
const Want = struct { index: u16, mask: u16 = 0 };

/// A stage's lookups into `out`, in lookup order: its features' at any
/// glyph, its masked features' (lookups not already wanted at any glyph)
/// at glyphs with their bit.
fn stageLookups(table: []const u8, script: []const [4]u8, stage: Stage, opts: StageOptions, required: bool, out: []Want) usize {
    var tags: [16][4]u8 = undefined;
    @memcpy(tags[0..stage.tags.len], stage.tags);
    if (opts.ligatures) @memcpy(tags[stage.tags.len..][0..stage.ligatures.len], stage.ligatures);
    const n = stage.tags.len + if (opts.ligatures) stage.ligatures.len else 0;
    var all: [max_lookups]u16 = undefined;
    const global = otl.featureLookups(table, script, tags[0..n], required, &all);
    var used: usize = 0;
    for (global) |index| {
        if (used == out.len) return used;
        out[used] = .{ .index = index };
        used += 1;
    }
    for (stage.masked) |m| {
        var some: [max_lookups]u16 = undefined;
        for (otl.featureLookups(table, script, &.{m.tag}, false, &some)) |index| {
            const have = for (out[0..used]) |*w| {
                if (w.index == index) break w;
            } else null;
            if (have) |w| {
                if (w.mask != 0) w.mask |= m.bit;
                continue;
            }
            if (used == out.len) return used;
            out[used] = .{ .index = index, .mask = m.bit };
            used += 1;
        }
    }
    std.mem.sort(Want, out[0..used], {}, struct {
        fn lt(_: void, a: Want, b: Want) bool {
            return a.index < b.index;
        }
    }.lt);
    return used;
}

/// `apply` of `stages`, returning the work it did (subtables, rules and
/// glyphs tried), which is bounded by the buffer's length and the
/// lookups.
fn applyWork(gpa: std.mem.Allocator, f: *const Font, items: *std.ArrayList(Item), script: []const [4]u8, stages: []const Stage, opts: StageOptions) error{OutOfMemory}!u64 {
    const table = f.tables.gsub orelse return 0;
    if (items.items.len == 0) return 0;
    // Each stage's lookups, one after the other in `wanted`.
    var wanted: [max_lookups]Want = undefined;
    var ends: [max_stages]usize = undefined;
    var used: usize = 0;
    for (stages[0..@min(stages.len, max_stages)], 0..) |stage, k| {
        used += stageLookups(table, script, stage, opts, k == 0 and opts.required, wanted[used..]);
        ends[k] = used;
    }
    const list = sub(table, 0, be(u16, table, 8) orelse return 0) orelse return 0;
    // 64 a lookup or subtable a glyph is plenty (JetBrains Mono's 157
    // lookups match HarfBuzz on long lines).
    var indexes: [max_lookups]u16 = undefined;
    for (wanted[0..used], indexes[0..used]) |w, *x| x.* = w.index;
    const budget = otl.Lookup.budget(list, indexes[0..used], items.items.len);
    var c: Ctx = .{
        .gpa = gpa,
        .list = list,
        .gdef = .init(f.tables.gdef),
        .items = items,
        .max_len = @max(64, items.items.len * 8),
        .budget = budget,
        .next_lig = ligSeed(items.items),
    };
    var start: usize = 0;
    for (stages[0..@min(stages.len, max_stages)], ends[0..@min(stages.len, max_stages)]) |stage, end| {
        defer start = end;
        c.form = stage.form;
        c.per_syllable = stage.per_syllable;
        for (wanted[start..end]) |want| {
            const index = want.index;
            c.mask = want.mask;
            if (c.lookupKind(index) == 8) {
                // Reverse chaining: right to left, one glyph each.
                var i = items.items.len;
                while (i > 0 and c.budget > 0) {
                    i -= 1;
                    if (stage.form == .none or items.items[i].form == stage.form) _ = try c.applyAt(index, i, 0);
                }
                c.compact();
                continue;
            }
            var i: usize = 0;
            while (i < items.items.len and c.budget > 0) {
                if (stage.form != .none and items.items[i].form != stage.form) {
                    i += 1;
                    continue;
                }
                i = try c.applyAt(index, i, 0) orelse i + 1;
            }
            c.compact();
        }
    }
    return budget - c.budget;
}

/// Features applied together, their lookups in lookup order: `tags`
/// always, `ligatures` when `Options.ligatures` is on; with a `form`,
/// only at glyphs of that joining form; `masked` ones only at glyphs
/// with their bit in `Item.mask`. A `per_syllable` stage's lookups match
/// within one `Item.syllable`. The first stage also applies the language
/// system's required feature.
pub const Stage = struct {
    tags: []const [4]u8,
    ligatures: []const [4]u8 = &.{},
    form: Form = .none,
    masked: []const Masked = &.{},
    per_syllable: bool = false,
};

/// A feature applied only at glyphs with `bit` in their `Item.mask`.
pub const Masked = struct { tag: [4]u8, bit: u16 };

/// Whether `tag`'s lookups would apply to exactly `glyphs`, with no
/// context around them (HarfBuzz's would_substitute): a single, multiple
/// or alternate substitution to one glyph, a ligature of all of them, a
/// context whose input is all of them. Nothing is changed.
pub fn wouldApply(gpa: std.mem.Allocator, f: *const Font, script: []const [4]u8, tag: [4]u8, glyphs: []const u16, zero_context: bool) error{OutOfMemory}!bool {
    const table = f.tables.gsub orelse return false;
    if (glyphs.len == 0) return false;
    const list = sub(table, 0, be(u16, table, 8) orelse return false) orelse return false;
    var buf: std.ArrayList(Item) = .empty;
    defer buf.deinit(gpa);
    for (glyphs) |g| try buf.append(gpa, .{ .glyph = g, .byte = 0 });
    var lookups: [max_lookups]u16 = undefined;
    // One budget for the call, however many lookups it tries.
    var c: Ctx = .{ .gpa = gpa, .list = list, .gdef = .init(f.tables.gdef), .items = &buf, .max_len = buf.items.len, .budget = 4096, .probe = true, .zero_context = zero_context };
    for (otl.featureLookups(table, script, &.{tag}, false, &lookups)) |index| {
        if (try c.applyAt(index, 0, 0) != null) return true;
        if (c.budget == 0) return false;
    }
    return false;
}

/// The ligature id after the highest in `items`, so a stage's new
/// ligatures don't take one in use.
fn ligSeed(items: []const Item) u3 {
    var top: u3 = 0;
    for (items) |it| top = @max(top, ligId(it));
    return if (top == 7) 1 else top + 1;
}

/// Puts `items[start..end]` in one cluster, the least of theirs, and
/// with them the glyphs either side sharing a cluster with the range's
/// ends (HarfBuzz's merge_clusters).
pub fn mergeClusters(items: []Item, start: usize, end: usize) void {
    if (end - start < 2) return;
    var lo = start;
    var hi = end;
    var least: u32 = std.math.maxInt(u32);
    for (items[start..end]) |it| least = @min(least, it.byte);
    // Neighbours sharing an end's cluster join it, unless that cluster is
    // the least already: then they hold its byte, and walking them would
    // cost every merge in a long run of one cluster the whole run.
    if (items[end - 1].byte != least) while (hi < items.len and items[hi].byte == items[hi - 1].byte) {
        hi += 1;
    };
    if (items[start].byte != least) while (lo > 0 and items[lo - 1].byte == items[lo].byte) {
        lo -= 1;
    };
    for (items[lo..hi]) |*it| it.byte = least;
}

/// Stages a call applies at most.
const max_stages = 16;

/// Every script but the joining ones: one stage.
const default_stages = [_]Stage{
    .{ .tags = &.{ "ccmp".*, "locl".*, "rlig".*, "rclt".* }, .ligatures = &.{ "calt".*, "clig".*, "liga".* } },
};

/// #796: a vertical line's features, as HarfBuzz's for top-to-bottom
/// text: the common ones and `vert`, none of the horizontal ones (`liga`,
/// `clig`, `calt`, `rclt`).
const vertical_stages = [_]Stage{.{ .tags = &.{ "ccmp".*, "locl".*, "rlig".*, "vert".* } }};
/// The same with `vrt2`, for a font without `vert` (`vrt2` holds its
/// substitutions too).
const vrt2_stages = [_]Stage{.{ .tags = &.{ "ccmp".*, "locl".*, "rlig".*, "vrt2".* } }};

/// #796: `f`'s substitutions for upright glyphs in a vertical line
/// (`run.shapeVertical`): `vertical_stages`, `vrt2_stages` where the
/// font's script lists no `vert`.
pub fn applyVertical(gpa: std.mem.Allocator, f: *const Font, items: *std.ArrayList(Item), script: []const [4]u8) error{OutOfMemory}!void {
    if (f.tables.gsub == null) return;
    _ = try applyWork(gpa, f, items, script, if (hasVert(f, script)) &vertical_stages else &vrt2_stages, .{ .ligatures = false });
}

/// Whether `f`'s language system for `script` lists `vert`.
fn hasVert(f: *const Font, script: []const [4]u8) bool {
    const table = f.tables.gsub orelse return false;
    var one: [1]u16 = undefined;
    return otl.featureLookups(table, script, &.{"vert".*}, false, &one).len > 0;
}

/// #796: whether `vert` (else `vrt2`) gives `glyph` a vertical form:
/// a Tr character (UAX #50) stands upright then, else turns sideways.
pub fn hasVerticalForm(gpa: std.mem.Allocator, f: *const Font, script: []const [4]u8, glyph: u16) error{OutOfMemory}!bool {
    // Review of #796: the feature `applyVertical` will apply, alone.
    return wouldApply(gpa, f, script, if (hasVert(f, script)) "vert".* else "vrt2".*, &.{glyph}, true);
}

/// Joining scripts, as HarfBuzz's Arabic shaper orders them: the
/// composition features, each joining form's feature on its own, the
/// required ligatures (lam-alef), contextual alternates, then the rest
/// (`mset`: mark positioning by substitution).
// ponytail: no `stch` (Syriac's stretched abbreviation mark is drawn
// unstretched), and no fallback shaping for fonts without these features
// (HarfBuzz builds them from the presentation forms in a font's cmap):
// such text draws in isolated forms.
const joining_stages = [_]Stage{
    .{ .tags = &.{ "ccmp".*, "locl".* } },
    .{ .tags = &.{"isol".*}, .form = .isol },
    .{ .tags = &.{"fina".*}, .form = .fina },
    .{ .tags = &.{"fin2".*}, .form = .fin2 },
    .{ .tags = &.{"fin3".*}, .form = .fin3 },
    .{ .tags = &.{"medi".*}, .form = .medi },
    .{ .tags = &.{"med2".*}, .form = .med2 },
    .{ .tags = &.{"init".*}, .form = .init },
    .{ .tags = &.{"rlig".*} },
    .{ .tags = &.{"rclt".*}, .ligatures = &.{"calt".*} },
    .{ .tags = &.{"mset".*}, .ligatures = &.{ "liga".*, "clig".* } },
};

/// State while applying lookups to one buffer.
const Ctx = struct {
    gpa: std.mem.Allocator,
    list: []const u8,
    /// What lookup flags skip.
    gdef: otl.Gdef,
    items: *std.ArrayList(Item),
    /// The buffer may grow to this many glyphs, no further.
    max_len: usize,
    /// Work left: subtables, rules and glyphs tried.
    budget: u64,
    /// The stage's joining form: a ligature's every component has it
    /// (`.none`: any).
    form: Form = .none,
    /// The lookup's `Item.mask` bit, which the glyph it starts at needs
    /// (0: none needed).
    mask: u16 = 0,
    /// Matching stops at a change of `Item.syllable`.
    per_syllable: bool = false,
    /// `wouldApply`: report whether a lookup matches the whole buffer,
    /// changing nothing.
    probe: bool = false,
    /// With `probe`: a context with backtrack or lookahead never matches
    /// (HarfBuzz's zero_context); off, only its input is compared.
    zero_context: bool = true,
    /// Glyphs marked `gone` and not yet taken out.
    dead: usize = 0,
    /// The ligature id the next ligature takes (1 to 7, wrapping), past
    /// those in the buffer (HarfBuzz's allocate_lig_id).
    next_lig: u3 = 1,

    /// A new ligature id.
    fn newLigId(c: *Ctx) u3 {
        const id = c.next_lig;
        c.next_lig = if (id == 7) 1 else id + 1;
        return id;
    }

    /// How many components `it` stands for: a ligature's count when GDEF
    /// calls it a ligature, else 1 (HarfBuzz's get_lig_num_comps).
    fn numComps(c: *const Ctx, it: Item) usize {
        if (c.gdef.class(it.glyph) == 2 and it.lig & lig_base != 0) return it.lig & 0xf;
        return 1;
    }

    /// Takes `n` units of work; false when there is no more.
    pub fn spend(c: *Ctx, n: u64) bool {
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
        const l = otl.Lookup.at(c.list, index) orelse return 0;
        const kind, _ = l.subtable(0, 7) orelse return 0;
        return kind;
    }

    /// The buffer.
    pub fn glyphs(c: *Ctx) []Item {
        return c.items.items;
    }

    /// The glyphs in the buffer, those `gone` aside: what a context
    /// compares before and after a nested lookup.
    pub fn live(c: *Ctx) usize {
        return c.items.items.len - c.dead;
    }

    /// Takes the `gone` glyphs out, keeping the order of the rest: once,
    /// after a lookup's pass.
    fn compact(c: *Ctx) void {
        if (c.dead == 0) return;
        var w: usize = 0;
        for (c.items.items) |g| {
            if (g.flags.gone) continue;
            c.items.items[w] = g;
            w += 1;
        }
        c.items.shrinkRetainingCapacity(w);
        c.dead = 0;
    }

    /// The next glyph after `i` that `props` doesn't skip.
    pub fn next(c: *Ctx, props: otl.Props, i: usize) ?usize {
        var j = i + 1;
        while (j < c.glyphs().len) : (j += 1) {
            if (c.glyphs()[j].flags.gone) continue;
            if (c.per_syllable and c.glyphs()[j].syllable != c.glyphs()[i].syllable) return null;
            if (!c.gdef.skips(props, c.glyphs()[j].glyph)) return j;
        }
        return null;
    }

    /// The previous glyph before `i` that `props` doesn't skip.
    pub fn prev(c: *Ctx, props: otl.Props, i: usize) ?usize {
        var j = i;
        while (j > 0) {
            j -= 1;
            if (c.glyphs()[j].flags.gone) continue;
            if (c.per_syllable and c.glyphs()[j].syllable != c.glyphs()[i].syllable) return null;
            if (!c.gdef.skips(props, c.glyphs()[j].glyph)) return j;
        }
        return null;
    }

    /// Applies lookup `index` at glyph `i` once. Returns where to go on
    /// from (past what it changed), or null when nothing applied.
    pub fn applyAt(c: *Ctx, index: u16, i: usize, depth: u32) error{OutOfMemory}!?usize {
        if (depth > max_depth or !c.spend(1)) return null;
        const lookup = otl.Lookup.at(c.list, index) orelse return null;
        const props = lookup.props;
        // A probe compares the glyphs as given (HarfBuzz's would_apply
        // skips nothing).
        if (i >= c.glyphs().len or c.glyphs()[i].flags.gone or (!c.probe and c.gdef.skips(props, c.glyphs()[i].glyph))) return null;
        // A joining form's stage acts on glyphs of that form only: a
        // context's nested lookups too, wherever its records point.
        if (c.form != .none and c.glyphs()[i].form != c.form) return null;
        if (c.mask != 0 and c.glyphs()[i].mask & c.mask == 0) return null;
        for (0..lookup.count) |s| {
            if (!c.spend(1)) return null;
            const kind, const st = lookup.subtable(s, 7) orelse continue;
            if (c.probe and kind != 5 and kind != 6) {
                if (c.wouldMatch(kind, st)) return c.glyphs().len;
                continue;
            }
            const done = switch (kind) {
                1 => c.single(st, i),
                2 => try c.multiple(st, i),
                4 => c.ligature(st, props, i),
                5 => try otl.context(c, st, props, i, depth, false),
                6 => try otl.context(c, st, props, i, depth, true),
                8 => if (depth == 0) c.reverseChain(st, props, i) else null,
                else => null,
            };
            if (done) |n| return n;
        }
        return null;
    }

    /// HarfBuzz's would_apply for a lookup type acting on one glyph or
    /// one ligature: the buffer is exactly what it takes.
    fn wouldMatch(c: *Ctx, kind: u16, st: []const u8) bool {
        const g = c.glyphs();
        const cov = sub(st, 0, be(u16, st, 2) orelse return false) orelse return false;
        const k = otl.coverageIndex(cov, g[0].glyph) orelse return false;
        switch (kind) {
            1, 2, 3, 8 => return g.len == 1,
            4 => {
                if (be(u16, st, 0) != 1 or k >= (be(u16, st, 4) orelse return false)) return false;
                const set = sub(st, 0, be(u16, st, 6 + 2 * @as(usize, k)) orelse return false) orelse return false;
                for (0..be(u16, set, 0) orelse return false) |l| {
                    if (!c.spend(1)) return false;
                    const lig = sub(set, 0, be(u16, set, 2 + 2 * l) orelse return false) orelse continue;
                    if ((be(u16, lig, 2) orelse continue) != g.len) continue;
                    if (!c.spend(g.len - 1)) return false;
                    for (g[1..], 0..) |it, p| {
                        if (be(u16, lig, 4 + 2 * p) != it.glyph) break;
                    } else return true;
                }
                return false;
            },
            else => return false,
        }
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
        c.glyphs()[i].flags.substituted = true;
        return i + 1;
    }

    fn multiple(c: *Ctx, st: []const u8, i: usize) error{OutOfMemory}!?usize {
        if (be(u16, st, 0) != 1) return null;
        const k = otl.coverageIndex(sub(st, 0, be(u16, st, 2) orelse return null) orelse return null, c.glyphs()[i].glyph) orelse return null;
        if (k >= (be(u16, st, 4) orelse return null)) return null;
        const seq = sub(st, 0, be(u16, st, 6 + 2 * @as(usize, k)) orelse return null) orelse return null;
        const n = be(u16, seq, 0) orelse return null;
        if (n == 0 or 2 + 2 * @as(usize, n) > seq.len) return null;
        // The buffer as it is, gone glyphs too: a pass can't outgrow it.
        if (c.glyphs().len + n - 1 > c.max_len) return null;
        var copy = c.glyphs()[i];
        copy.flags.substituted = true;
        copy.flags.multiplied = n > 1;
        copy.flags.part = false;
        // Each glyph its component number, unless it belongs to a
        // ligature already (HarfBuzz's Sequence::apply).
        const numbered = n > 1 and ligId(copy) == 0;
        if (numbered) setLigMark(&copy, 0, 0);
        c.glyphs()[i] = copy;
        c.glyphs()[i].glyph = be(u16, seq, 2).?;
        copy.flags.part = true;
        for (1..n) |j| {
            copy.glyph = be(u16, seq, 2 + 2 * j).?;
            if (numbered) setLigMark(&copy, 0, j);
            try c.items.insert(c.gpa, i + j, copy);
        }
        return i + n;
    }

    fn ligature(c: *Ctx, st: []const u8, props: otl.Props, i: usize) ?usize {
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
                at[p] = c.next(props, at[p - 1]) orelse {
                    ok = false;
                    break;
                };
                // Every component as the first: of the stage's form, with
                // its feature's bit (HarfBuzz matches with the lookup's mask).
                const g = c.glyphs()[at[p]];
                if (g.glyph != want or (c.form != .none and g.form != c.form) or (c.mask != 0 and g.mask & c.mask == 0)) {
                    ok = false;
                    break;
                }
            }
            if (!ok) continue;
            if (!c.probe) c.ligProps(at[0..parts]);
            // One cluster from the first component to the last, and
            // any glyphs beside them in one of its clusters, as HarfBuzz
            // merges a ligature's.
            mergeClusters(c.glyphs(), i, at[parts - 1] + 1);
            // The first glyph becomes the ligature; the other components
            // go (skipped glyphs between them stay, after it).
            c.glyphs()[i].glyph = glyph;
            c.glyphs()[i].flags.substituted = true;
            c.glyphs()[i].flags.ligated = parts > 1;
            c.glyphs()[i].flags.multiplied = false;
            c.glyphs()[i].flags.part = false;
            for (at[1..parts]) |gone| c.glyphs()[gone].flags.gone = true;
            c.dead += parts - 1;
            return i + 1;
        }
        return null;
    }

    /// The ligature properties of a ligature of the glyphs at `at` and of
    /// the glyphs between them and the marks after it, as HarfBuzz's
    /// ligate_input sets them: a base and marks ligated stay a base, marks
    /// alone a mark; else a ligature with a new id, each glyph skipped
    /// between components numbered by the component before it, marks
    /// after it of the last component's ligature renumbered.
    fn ligProps(c: *Ctx, at: []const usize) void {
        const items = c.glyphs();
        var is_base = c.gdef.class(items[at[0]].glyph) == 1;
        var is_mark = c.gdef.class(items[at[0]].glyph) == 3;
        var total: usize = 0;
        for (at, 0..) |k, p| {
            total += c.numComps(items[k]);
            if (p > 0 and c.gdef.class(items[k].glyph) != 3) {
                is_base = false;
                is_mark = false;
            }
        }
        const is_ligature = !is_base and !is_mark;
        const id: u3 = if (is_ligature) c.newLigId() else 0;
        var last_id = ligId(items[at[0]]);
        var last_num = c.numComps(items[at[0]]);
        var so_far = last_num;
        for (at[1..], 1..) |k, p| {
            if (is_ligature) for (items[at[p - 1] + 1 .. k]) |*it| {
                if (!c.spend(1)) break;
                if (it.flags.gone) continue;
                const this: usize = if (ligComp(it.*) == 0) last_num else ligComp(it.*);
                setLigMark(it, id, so_far - last_num + @min(this, last_num));
            };
            last_id = ligId(items[k]);
            last_num = c.numComps(items[k]);
            so_far += last_num;
        }
        if (is_ligature) items[at[0]].lig = @as(u8, id) << 5 | lig_base | @as(u4, @truncate(total));
        // Charged to the work budget: a chain of ligatures over a long run
        // of marks would walk it again for each (out of work, the rest
        // keep their old numbers).
        if (!is_mark and last_id != 0) for (items[at[at.len - 1] + 1 ..]) |*it| {
            if (!c.spend(1)) return;
            if (it.flags.gone) continue;
            if (ligId(it.*) != last_id or ligComp(it.*) == 0) break;
            setLigMark(it, id, so_far - last_num + @min(ligComp(it.*), last_num));
        };
    }

    /// Reverse chaining single substitution (type 8, format 1): one glyph
    /// replaced when backtrack and lookahead coverages match around it.
    /// Applied right to left by `apply`, never nested.
    fn reverseChain(c: *Ctx, st: []const u8, props: otl.Props, i: usize) ?usize {
        if (be(u16, st, 0) != 1) return null;
        const k = otl.coverageIndex(sub(st, 0, be(u16, st, 2) orelse return null) orelse return null, c.glyphs()[i].glyph) orelse return null;
        const nb = be(u16, st, 4) orelse return null;
        const ahead_at = 6 + 2 * @as(usize, nb);
        const na = be(u16, st, ahead_at) orelse return null;
        const subs_at = ahead_at + 2 + 2 * @as(usize, na);
        if (nb > max_context or na > max_context or !c.spend(1 + nb + na)) return null;
        const back: otl.Seq = .{ .kind = .coverage, .data = st, .at = 6, .len = nb, .def = null };
        const ahead: otl.Seq = .{ .kind = .coverage, .data = st, .at = ahead_at + 2, .len = na, .def = null };
        var j = i;
        for (0..nb) |b| {
            j = c.prev(props, j) orelse return null;
            if (!back.matches(b, c.glyphs()[j].glyph)) return null;
        }
        j = i;
        for (0..na) |a| {
            j = c.next(props, j) orelse return null;
            if (!ahead.matches(a, c.glyphs()[j].glyph)) return null;
        }
        if (k >= (be(u16, st, subs_at) orelse return null)) return null;
        c.glyphs()[i].glyph = be(u16, st, subs_at + 2 + 2 * @as(usize, k)) orelse return null;
        return i + 1;
    }
};

const testing = std.testing;
const test_otl = @import("test_otl.zig");
const bytes = test_otl.bytes;
const coverage = test_otl.coverage;
const coverageRange = test_otl.coverageRange;
const classDef = test_otl.classDef;
const chain3 = test_otl.chain3;
const context3 = test_otl.context3;
const chainRules = test_otl.chainRules;
const extension = test_otl.extension;
const gsubTable = test_otl.layoutTable;
const gsubScripts = test_otl.layoutScripts;
const gdefTable = test_otl.gdefTable;
const Feature = test_otl.Feature;
const Lookup = test_otl.Lookup;

/// Test helper: a test font whose GSUB (and GDEF) are the given bytes.
fn fontWith(gpa: std.mem.Allocator, gsub: []const u8, gdef: ?[]const u8) !Font {
    return test_otl.fontWith(gpa, .{ .gsub = gsub, .gdef = gdef });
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

/// `run` with a joining form per glyph and `Options.joining` on.
fn runForms(gpa: std.mem.Allocator, f: *const Font, glyphs: []const u16, forms: []const Form, options: Options) ![]const u16 {
    var items: std.ArrayList(Item) = .empty;
    for (glyphs, forms, 0..) |g, form, i| try items.append(gpa, .{ .glyph = g, .byte = @intCast(i), .form = form });
    var o = options;
    o.joining = true;
    try apply(gpa, f, &items, o);
    const out = try gpa.alloc(u16, items.items.len);
    for (items.items, out) |it, *g| g.* = it.glyph;
    return out;
}

test "joining: each form's feature applies to the glyphs of that form only" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "arab", &.{
        .{ .tag = "isol", .lookups = &.{0} },
        .{ .tag = "fina", .lookups = &.{1} },
        .{ .tag = "medi", .lookups = &.{2} },
        .{ .tag = "init", .lookups = &.{3} },
        .{ .tag = "fin2", .lookups = &.{4} },
        .{ .tag = "fin3", .lookups = &.{5} },
        .{ .tag = "med2", .lookups = &.{6} },
    }, &.{
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{1}, 10)} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{1}, 20)} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{1}, 30)} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{1}, 40)} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{1}, 50)} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{1}, 60)} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{1}, 70)} },
    }), null);
    const opts: Options = .{ .script = &.{"arab".*} };
    try testing.expectEqualSlices(u16, &.{ 11, 41, 31, 21, 1, 51, 61, 71 }, try runForms(gpa, &f, &.{ 1, 1, 1, 1, 1, 1, 1, 1 }, &.{ .isol, .init, .medi, .fina, .none, .fin2, .fin3, .med2 }, opts));
    // Without joining, the form features aren't applied at all.
    try testing.expectEqualSlices(u16, &.{ 1, 1 }, try run(gpa, &f, &.{ 1, 1 }, opts, null));
}

test "joining: features apply stage by stage in HarfBuzz's order, not lookup order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // Lam (3) alef (2): init and fina give their joined forms (5, 6),
    // then rlig makes the lam-alef ligature (7) of them, then calt
    // turns it into 8 and liga 8 into 9. mset shares liga's stage, in
    // lookup order: its 9 → 10 came before there was a 9. The lookups
    // are listed backwards: by lookup order alone nothing would match.
    const f = try fontWith(gpa, try gsubTable(gpa, "arab", &.{
        .{ .tag = "mset", .lookups = &.{0} },
        .{ .tag = "liga", .lookups = &.{1} },
        .{ .tag = "calt", .lookups = &.{2} },
        .{ .tag = "rlig", .lookups = &.{3} },
        .{ .tag = "init", .lookups = &.{4} },
        .{ .tag = "fina", .lookups = &.{5} },
        .{ .tag = "ccmp", .lookups = &.{6} },
    }, &.{
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{9}, &.{10})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{8}, &.{9})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{7}, &.{8})} },
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{5}, &.{&.{.{ .glyph = 7, .components = &.{6} }}})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{3}, &.{5})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{2}, &.{6})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{4}, &.{3})} }, // ccmp first: 4 → lam
    }), null);
    const opts: Options = .{ .script = &.{"arab".*} };
    try testing.expectEqualSlices(u16, &.{9}, try runForms(gpa, &f, &.{ 4, 2 }, &.{ .init, .fina }, opts));
    // Ligatures off: no calt or liga, still rlig.
    var off = opts;
    off.ligatures = false;
    try testing.expectEqualSlices(u16, &.{7}, try runForms(gpa, &f, &.{ 4, 2 }, &.{ .init, .fina }, off));
}

test "joining: a decomposed glyph keeps its form; a ligature the first component's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "arab", &.{
        .{ .tag = "ccmp", .lookups = &.{ 0, 1 } },
        .{ .tag = "init", .lookups = &.{2} },
    }, &.{
        .{ .kind = 2, .subtables = &.{try multiple(gpa, &.{1}, &.{&.{ 1, 2 }})} }, // 1 → 1 2
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{4}, &.{&.{.{ .glyph = 3, .components = &.{5} }}})} }, // 4 5 → 3
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{ 1, 2, 3 }, 100)} },
    }), null);
    const opts: Options = .{ .script = &.{"arab".*} };
    try testing.expectEqualSlices(u16, &.{ 101, 102, 5 }, try runForms(gpa, &f, &.{ 1, 5 }, &.{ .init, .fina }, opts));
    try testing.expectEqualSlices(u16, &.{103}, try runForms(gpa, &f, &.{ 4, 5 }, &.{ .init, .fina }, opts));
    try testing.expectEqualSlices(u16, &.{3}, try runForms(gpa, &f, &.{ 4, 5 }, &.{ .fina, .init }, opts));
}

test "joining: a form's ligature takes only components of that form" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "arab", &.{
        .{ .tag = "init", .lookups = &.{0} },
    }, &.{
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{1}, &.{&.{.{ .glyph = 9, .components = &.{2} }}})} },
    }), null);
    const opts: Options = .{ .script = &.{"arab".*} };
    try testing.expectEqualSlices(u16, &.{ 1, 2 }, try runForms(gpa, &f, &.{ 1, 2 }, &.{ .init, .fina }, opts));
    try testing.expectEqualSlices(u16, &.{9}, try runForms(gpa, &f, &.{ 1, 2 }, &.{ .init, .init }, opts));
}

test "joining: a context's nested lookups apply only at glyphs of the stage's form" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // init: in 1 2 3, lookup 1 at 2 (2 → 20), lookup 2 at 2 (2 3 → 23).
    const f = try fontWith(gpa, try gsubTable(gpa, "arab", &.{
        .{ .tag = "init", .lookups = &.{0} },
    }, &.{
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{ &.{1}, &.{2}, &.{3} }, &.{ .{ .at = 1, .lookup = 1 }, .{ .at = 1, .lookup = 2 } })} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{2}, &.{20})} },
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{2}, &.{&.{.{ .glyph = 23, .components = &.{3} }}})} },
    }), null);
    const opts: Options = .{ .script = &.{"arab".*} };
    try testing.expectEqualSlices(u16, &.{ 1, 2, 3 }, try runForms(gpa, &f, &.{ 1, 2, 3 }, &.{ .init, .fina, .init }, opts));
    try testing.expectEqualSlices(u16, &.{ 1, 20, 3 }, try runForms(gpa, &f, &.{ 1, 2, 3 }, &.{ .init, .init, .init }, opts));
}

test "joining: running out of memory anywhere leaves no leak" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try fontWith(a, try gsubTable(a, "arab", &.{
        .{ .tag = "init", .lookups = &.{0} },
    }, &.{
        .{ .kind = 2, .subtables = &.{try multiple(a, &.{1}, &.{&.{ 1, 2, 3 }})} },
    }), null);
    try testing.checkAllAllocationFailures(gpa, struct {
        fn go(g: std.mem.Allocator, font: *const Font) !void {
            var items: std.ArrayList(Item) = .empty;
            defer items.deinit(g);
            try items.appendSlice(g, &.{ .{ .glyph = 1, .byte = 0, .form = .init }, .{ .glyph = 1, .byte = 2, .form = .fina } });
            try apply(g, font, &items, .{ .script = &.{"arab".*}, .joining = true });
            try testing.expectEqual(4, items.items.len);
        }
    }.go, .{&f});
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

test "a pass of many ligatures takes linear time: components leave the buffer once a lookup is done" {
    // Each ligature used to shift the rest of the buffer down: four times
    // the text took sixteen times as long.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "liga", .lookups = &.{0} }}, &.{
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{5}, &.{&.{.{ .glyph = 50, .components = &.{6} }}})} },
    }), null);
    var times: [2]i96 = undefined;
    for ([_]usize{ 20_000, 80_000 }, &times) |n, *t| {
        const glyphs = try gpa.alloc(u16, 2 * n);
        for (glyphs, 0..) |*g, k| g.* = if (k % 2 == 0) 5 else 6;
        t.* = std.math.maxInt(i96);
        for (0..3) |_| {
            const start = std.Io.Clock.awake.now(testing.io);
            const out = try run(gpa, &f, glyphs, .{}, null);
            t.* = @min(t.*, start.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds);
            try testing.expectEqual(n, out.len);
            try testing.expect(std.mem.allEqual(u16, out, 50));
        }
    }
    try testing.expect(times[1] < 8 * times[0]);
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

test "#823: ligature properties: a ligature's id and count; marks skipped inside numbered by component; a base and marks stay a base; a multiple substitution's glyphs numbered" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const lig = try ligature(gpa, &.{5}, &.{&.{.{ .glyph = 51, .components = &.{ 6, 8 } }}});
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "liga", .lookups = &.{0} }}, &.{
        .{ .kind = 4, .flag = 0x8, .subtables = &.{lig} }, // ignore marks
    }), try gdefTable(gpa, &.{ .{ 40, 41, 3 }, .{ 51, 51, 2 } }));
    // 5 mark 6 mark 8 mark: the first mark component 1, the second 2,
    // the one after 3 (the last), as HarfBuzz numbers them.
    var items: std.ArrayList(Item) = .empty;
    for ([_]u16{ 5, 40, 6, 41, 8, 40 }, 0..) |g, i| try items.append(gpa, .{ .glyph = g, .byte = @intCast(i) });
    try apply(gpa, &f, &items, .{});
    try testing.expectEqual(4, items.items.len);
    const id = ligId(items.items[0]);
    try testing.expect(id != 0);
    try testing.expectEqual(@as(u4, 0), ligComp(items.items[0]));
    try testing.expectEqual(@as(u8, 3), items.items[0].lig & 0xf);
    for (items.items[1..3], [_]u4{ 1, 2 }) |it, comp| {
        try testing.expectEqual(id, ligId(it));
        try testing.expectEqual(comp, ligComp(it));
    }
    // The mark after it wasn't ligated around: no id, no component.
    try testing.expectEqual(@as(u8, 0), items.items[3].lig);
    // A ligature whose last component is a ligature: the marks after it
    // that went with that one renumbered past the first component.
    const again = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "liga", .lookups = &.{ 0, 1 } }}, &.{
        .{ .kind = 4, .flag = 0x8, .subtables = &.{lig} },
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{9}, &.{&.{.{ .glyph = 60, .components = &.{51} }}})} },
    }), try gdefTable(gpa, &.{ .{ 40, 41, 3 }, .{ 51, 51, 2 } }));
    var four: std.ArrayList(Item) = .empty;
    for ([_]u16{ 9, 5, 40, 6, 41, 8 }, 0..) |gl, i| try four.append(gpa, .{ .glyph = gl, .byte = @intCast(i) });
    try apply(gpa, &again, &four, .{});
    try testing.expectEqualSlices(u16, &.{ 60, 40, 41 }, &.{ four.items[0].glyph, four.items[1].glyph, four.items[2].glyph });
    const outer = ligId(four.items[0]);
    try testing.expect(outer != 0);
    try testing.expectEqual(@as(u8, 4), four.items[0].lig & 0xf); // 1 + 3 components
    for (four.items[1..], [_]u4{ 2, 3 }) |it, comp| {
        try testing.expectEqual(outer, ligId(it));
        try testing.expectEqual(comp, ligComp(it));
    }
    // A base ligated with marks only stays a base: no id.
    const g = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "liga", .lookups = &.{0} }}, &.{
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{5}, &.{&.{.{ .glyph = 51, .components = &.{40} }}})} },
    }), try gdefTable(gpa, &.{ .{ 5, 5, 1 }, .{ 40, 41, 3 } }));
    var two: std.ArrayList(Item) = .empty;
    for ([_]u16{ 5, 40 }, 0..) |gl, i| try two.append(gpa, .{ .glyph = gl, .byte = @intCast(i) });
    try apply(gpa, &g, &two, .{});
    try testing.expectEqual(@as(u3, 0), ligId(two.items[0]));
    // A multiple substitution numbers its glyphs 0, 1, 2.
    const m = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "ccmp", .lookups = &.{0} }}, &.{
        .{ .kind = 2, .subtables = &.{try multiple(gpa, &.{5}, &.{&.{ 7, 8, 9 }})} },
    }), null);
    var three: std.ArrayList(Item) = .empty;
    try three.append(gpa, .{ .glyph = 5, .byte = 0 });
    try apply(gpa, &m, &three, .{});
    for (three.items, [_]u4{ 0, 1, 2 }) |it, comp| {
        try testing.expectEqual(@as(u3, 0), ligId(it));
        try testing.expectEqual(comp, ligComp(it));
    }
}

test "#823: a mark of a ligature ligated again keeps its component; a stage's ligature ids start past those in the buffer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "liga", .lookups = &.{ 0, 1 } }}, &.{
        .{ .kind = 4, .flag = 0x8, .subtables = &.{try ligature(gpa, &.{5}, &.{&.{.{ .glyph = 51, .components = &.{6} }}})} },
        .{ .kind = 4, .flag = 0x8, .subtables = &.{try ligature(gpa, &.{51}, &.{&.{.{ .glyph = 60, .components = &.{8} }}})} },
    }), try gdefTable(gpa, &.{ .{ 40, 41, 3 }, .{ 51, 51, 2 } }));
    // 5 6 mark 8: the mark after 51 (its second component) is inside 60
    // between 51 and 8: still 51's second, so 60's second too; the old
    // count (2) would make it so whatever it was.
    var items: std.ArrayList(Item) = .empty;
    for ([_]u16{ 5, 40, 6, 8 }, 0..) |g, i| try items.append(gpa, .{ .glyph = g, .byte = @intCast(i) });
    try apply(gpa, &f, &items, .{});
    try testing.expectEqualSlices(u16, &.{ 60, 40 }, &.{ items.items[0].glyph, items.items[1].glyph });
    try testing.expectEqual(@as(u4, 1), ligComp(items.items[1]));
    try testing.expectEqual(ligId(items.items[0]), ligId(items.items[1]));
    // A buffer holding id 1 starts at 2; one holding 7 wraps to 1.
    try testing.expectEqual(@as(u3, 2), ligSeed(&.{.{ .glyph = 1, .byte = 0, .lig = 1 << 5 | 0x12 }}));
    try testing.expectEqual(@as(u3, 1), ligSeed(&.{.{ .glyph = 1, .byte = 0, .lig = 7 << 5 | 1 }}));
    try testing.expectEqual(@as(u3, 1), ligSeed(&.{}));
}

test "#823: renumbering the marks after a ligature is charged to the work budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // A (base) and B (a ligature of two, id 3) ligate; 100 marks of B's
    // second component follow. With 10 units of work, about 10 are
    // renumbered and the rest keep id 3: the walk stops, nothing breaks.
    var buf: std.ArrayList(Item) = .empty;
    try buf.append(gpa, .{ .glyph = 1, .byte = 0 });
    try buf.append(gpa, .{ .glyph = 2, .byte = 1, .lig = 3 << 5 | lig_base | 2 });
    for (0..100) |k| try buf.append(gpa, .{ .glyph = 40, .byte = @intCast(2 + k), .lig = 3 << 5 | 2 });
    var c: Ctx = .{ .gpa = gpa, .list = &.{}, .gdef = .init(try gdefTable(gpa, &.{ .{ 1, 1, 1 }, .{ 2, 2, 2 }, .{ 40, 40, 3 } })), .items = &buf, .max_len = buf.items.len, .budget = 10, .next_lig = 4 };
    c.ligProps(&.{ 0, 1 });
    try testing.expectEqual(@as(u3, 4), ligId(buf.items[0]));
    try testing.expectEqual(@as(u3, 4), ligId(buf.items[2]));
    try testing.expectEqual(@as(u4, 3), ligComp(buf.items[2])); // A one component, then B's second: the third
    try testing.expectEqual(@as(u3, 3), ligId(buf.items[101]));
    try testing.expectEqual(@as(u64, 0), c.budget);
    // With work to spare, all of them.
    buf.items[0].lig = 0;
    for (buf.items[2..]) |*it| it.lig = 3 << 5 | 2;
    c.budget = 1000;
    c.ligProps(&.{ 0, 1 });
    for (buf.items[2..]) |it| try testing.expectEqual(ligId(buf.items[0]), ligId(it));
}

test "a mark filtering set: marks outside it are skipped, marks in it are not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const lig = try ligature(gpa, &.{5}, &.{&.{.{ .glyph = 51, .components = &.{6} }}});
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "liga", .lookups = &.{0} }}, &.{
        .{ .kind = 4, .flag = 0x10, .set = 0, .subtables = &.{lig} }, // marks only from set 0: {40}
    }), try test_otl.gdefFull(gpa, &.{.{ 40, 41, 3 }}, &.{}, &.{&.{40}}));
    try testing.expectEqualSlices(u16, &.{ 51, 41 }, try run(gpa, &f, &.{ 5, 41, 6 }, .{}, null));
    try testing.expectEqualSlices(u16, &.{ 5, 40, 6 }, try run(gpa, &f, &.{ 5, 40, 6 }, .{}, null));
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

test "a nested lookup that takes a glyph and adds one: later records find the input as changed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // Input 1 2 3: a nested context makes 1 2 a ligature 12, then 12 13;
    // the live count is the same, the input now 12 13 3, so position 2
    // is the 3 (HarfBuzz's too).
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{ &.{1}, &.{2}, &.{3} }, &.{ .{ .at = 0, .lookup = 1 }, .{ .at = 2, .lookup = 4 } })} },
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{ &.{1}, &.{2} }, &.{ .{ .at = 0, .lookup = 2 }, .{ .at = 0, .lookup = 3 } })} },
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{1}, &.{&.{.{ .glyph = 12, .components = &.{2} }}})} },
        .{ .kind = 2, .subtables = &.{try multiple(gpa, &.{12}, &.{&.{ 12, 13 }})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{ 2, 3 }, &.{ 22, 33 })} },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 12, 13, 33 }, try run(gpa, &f, &.{ 1, 2, 3 }, .{}, null));
}

test "a nested lookup adding a glyph past one a ligature took: later records find it (HarfBuzz's positions)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // Input 1 2 3: 1 2 ligate to 12 (the input now 12 3), then a context
    // at 12 expands the 3 into 30 31; position 1 is the 30.
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{ &.{1}, &.{2}, &.{3} }, &.{ .{ .at = 0, .lookup = 1 }, .{ .at = 0, .lookup = 2 }, .{ .at = 1, .lookup = 4 } })} },
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{1}, &.{&.{.{ .glyph = 12, .components = &.{2} }}})} },
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{ &.{12}, &.{3} }, &.{.{ .at = 1, .lookup = 3 }})} },
        .{ .kind = 2, .subtables = &.{try multiple(gpa, &.{3}, &.{&.{ 30, 31 }})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{30}, &.{300})} },
    }), null);
    try testing.expectEqualSlices(u16, &.{ 12, 300, 31 }, try run(gpa, &f, &.{ 1, 2, 3 }, .{}, null));
}

test "a context ligating each of many pairs pays for the positions it walks, not the rest of the buffer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // 5 6 → 50 by a nested ligature, 1000 times over: each pair's walk
    // back is one position, so all of them ligate.
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{ &.{5}, &.{6} }, &.{.{ .at = 0, .lookup = 1 }})} },
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{5}, &.{&.{.{ .glyph = 50, .components = &.{6} }}})} },
    }), null);
    var input: [2000]u16 = undefined;
    for (0..1000) |k| input[2 * k ..][0..2].* = .{ 5, 6 };
    const out = try run(gpa, &f, &input, .{}, null);
    try testing.expectEqual(1000, out.len);
    for (out) |g| try testing.expectEqual(50, g);
}

test "a full context whose nested lookup takes a glyph and adds one keeps all its positions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // 64 glyphs, 101 to 164: the first record ligates 101 102 into 200,
    // then expands it into 200 201 (64 live still); the last applies at
    // position 63, the 164.
    var sets: [64][]const u16 = undefined;
    var input: [64]u16 = undefined;
    for (&sets, &input, 0..) |*set, *g, k| {
        g.* = @intCast(101 + k);
        set.* = try gpa.dupe(u16, &.{g.*});
    }
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 5, .subtables = &.{try context3(gpa, &sets, &.{ .{ .at = 0, .lookup = 1 }, .{ .at = 63, .lookup = 4 } })} },
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{ &.{101}, &.{102} }, &.{ .{ .at = 0, .lookup = 2 }, .{ .at = 0, .lookup = 3 } })} },
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{101}, &.{&.{.{ .glyph = 200, .components = &.{102} }}})} },
        .{ .kind = 2, .subtables = &.{try multiple(gpa, &.{200}, &.{&.{ 200, 201 }})} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{164}, &.{300})} },
    }), null);
    const out = try run(gpa, &f, &input, .{}, null);
    try testing.expectEqual(64, out.len);
    try testing.expectEqual(300, out[63]);
}

test "a context's records that change nothing count its positions once, not once each" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // 50 records at 1, each a lookup that doesn't apply there.
    var recs: [50]test_otl.Rec = undefined;
    for (&recs) |*r| r.* = .{ .at = 0, .lookup = 1 };
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{ &.{1}, &.{2} }, &recs)} },
        .{ .kind = 1, .subtables = &.{try single2(gpa, &.{9}, &.{90})} },
    }), null);
    otl.rank_scans = 0;
    try testing.expectEqualSlices(u16, &.{ 1, 2 }, try run(gpa, &f, &.{ 1, 2 }, .{}, null));
    try testing.expect(otl.rank_scans <= 1);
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
    try testing.expect(try applyWork(gpa, &f, &items, &.{"latn".*}, &default_stages, .{}) <= 1_000_000);
}

test "every sequence lookup record is work, applied or not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // 3000 records at an input position past the match: each one read.
    var recs: [3000]test_otl.Rec = undefined;
    for (&recs) |*r| r.* = .{ .at = 9, .lookup = 0 };
    const f = try fontWith(gpa, try gsubTable(gpa, "DFLT", &.{.{ .tag = "calt", .lookups = &.{0} }}, &.{
        .{ .kind = 5, .subtables = &.{try context3(gpa, &.{&.{5}}, &recs)} },
    }), null);
    var items: std.ArrayList(Item) = .empty;
    try items.append(gpa, .{ .glyph = 5, .byte = 0 });
    try testing.expect(try applyWork(gpa, &f, &items, &.{"latn".*}, &default_stages, .{}) >= 3000);
}

test "a merge within one cluster costs its range, not the run around it" {
    // A run of thousands of glyphs in one cluster (marks with no base):
    // each syllable's merges stay within it, however long the run.
    const gpa = testing.allocator;
    const io = testing.io;
    var ns: [2]i96 = undefined;
    for ([_]usize{ 10_000, 100_000 }, &ns) |n, *took| {
        const items = try gpa.alloc(Item, n);
        defer gpa.free(items);
        @memset(items, .{ .glyph = 1, .byte = 0 });
        const start = std.Io.Clock.awake.now(io);
        for (0..2_000) |k| mergeClusters(items, (k * 3) % (n - 8), (k * 3) % (n - 8) + 8);
        took.* = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
    }
    try testing.expect(ns[1] < 3 * ns[0] + std.time.ns_per_ms);
}

test "a masked feature's ligature takes only components with its bit; the required feature only when asked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubScripts(gpa, &.{.{ .tag = "dev2", .features = &.{0}, .required = 1 }}, &.{
        .{ .tag = "half", .lookups = &.{0} },
        .{ .tag = "zzzz", .lookups = &.{1} },
    }, &.{
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{1}, &.{&.{.{ .glyph = 9, .components = &.{ 2, 3 } }}})} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{7}, 1)} },
    }), null);
    const script: []const [4]u8 = &.{"dev2".*};
    const stage = [_]Stage{.{ .tags = &.{}, .masked = &.{.{ .tag = "half".*, .bit = 1 }} }};
    var items: std.ArrayList(Item) = .empty;
    // The third glyph without the bit: no ligature.
    for ([_]u16{ 1, 2, 3 }, [_]u16{ 1, 1, 0 }, 0..) |g, m, k| try items.append(gpa, .{ .glyph = g, .byte = @intCast(k), .mask = m });
    try applyStagesWith(gpa, &f, &items, script, &stage, .{ .required = false });
    try testing.expectEqual(3, items.items.len);
    // All three with it: one.
    items.items[2].mask = 1;
    try applyStagesWith(gpa, &f, &items, script, &stage, .{ .required = false });
    try testing.expectEqual(1, items.items.len);
    // The required feature: not with `required` off, then once.
    items.clearRetainingCapacity();
    try items.append(gpa, .{ .glyph = 7, .byte = 0 });
    try applyStagesWith(gpa, &f, &items, script, &stage, .{ .required = false });
    try testing.expectEqual(7, items.items[0].glyph);
    try applyStagesWith(gpa, &f, &items, script, &stage, .{});
    try testing.expectEqual(8, items.items[0].glyph);
}

test "wouldApply: a single substitution only to one glyph, a ligature only to all its components" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "dev2", &.{
        .{ .tag = "blwf", .lookups = &.{0} },
        .{ .tag = "pstf", .lookups = &.{1} },
    }, &.{
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{5}, 1)} },
        .{ .kind = 4, .subtables = &.{try ligature(gpa, &.{1}, &.{&.{.{ .glyph = 9, .components = &.{2} }}})} },
    }), null);
    const script: []const [4]u8 = &.{"dev2".*};
    try testing.expect(try wouldApply(gpa, &f, script, "blwf".*, &.{5}, true));
    try testing.expect(!try wouldApply(gpa, &f, script, "blwf".*, &.{ 5, 2 }, true));
    try testing.expect(!try wouldApply(gpa, &f, script, "blwf".*, &.{ 2, 5 }, true));
    try testing.expect(try wouldApply(gpa, &f, script, "pstf".*, &.{ 1, 2 }, true));
    try testing.expect(!try wouldApply(gpa, &f, script, "pstf".*, &.{ 1, 2, 2 }, true));
    try testing.expect(!try wouldApply(gpa, &f, script, "pstf".*, &.{1}, true));
}

test "wouldApply compares the glyphs as given: a first glyph the lookup's flag would skip still matches" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // IgnoreMarks, and glyph 1 (a virama, say) a mark.
    const f = try fontWith(gpa, try gsubTable(gpa, "dev2", &.{.{ .tag = "pref", .lookups = &.{0} }}, &.{
        .{ .kind = 4, .flag = 0x0008, .subtables = &.{try ligature(gpa, &.{1}, &.{&.{.{ .glyph = 9, .components = &.{2} }}})} },
    }), try gdefTable(gpa, &.{.{ 1, 1, 3 }}));
    try testing.expect(try wouldApply(gpa, &f, &.{"dev2".*}, "pref".*, &.{ 1, 2 }, true));
}

/// LigatureSubst format 1 for glyph 1: `n` records, all but the last
/// (with `last`) ligating 1 with 3, the last 1 with 2.
fn manyLigatures(gpa: std.mem.Allocator, n: u16, last: bool) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 1, 8, 1, 14, 1, 1, 1, n });
    for (0..n) |k| try b.u16s(&.{2 + 2 * n + if (last and k == n - 1) @as(u16, 6) else 0});
    try b.u16s(&.{ 9, 2, 3, 9, 2, 2 });
    return b.buf.items;
}

test "wouldApply counts every ligature record it reads against its budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try fontWith(gpa, try gsubTable(gpa, "dev2", &.{.{ .tag = "pref", .lookups = &.{0} }}, &.{
        .{ .kind = 4, .subtables = &.{try manyLigatures(gpa, 5000, true)} },
    }), null);
    try testing.expect(!try wouldApply(gpa, &f, &.{"dev2".*}, "pref".*, &.{ 1, 2 }, true));
}

test "wouldApply counts every component it compares against its budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // Two ligatures of 2100 glyphs: the first differs at its end, the
    // second is the probe's.
    const n = 2100;
    var b = bytes(gpa);
    try b.u16s(&.{ 1, 8, 1, 14, 1, 1, 1, 2, 6, 8 + 2 * n });
    for (0..2) |r| {
        try b.u16s(&.{ 9, n });
        for (1..n) |k| try b.u16s(&.{if (r == 0 and k == n - 1) 3 else 2});
    }
    const f = try fontWith(gpa, try gsubTable(gpa, "dev2", &.{.{ .tag = "pref", .lookups = &.{0} }}, &.{
        .{ .kind = 4, .subtables = &.{b.buf.items} },
    }), null);
    var glyphs: [n]u16 = @splat(2);
    glyphs[0] = 1;
    try testing.expect(!try wouldApply(gpa, &f, &.{"dev2".*}, "pref".*, &glyphs, true));
}

test "wouldApply's budget is the call's, shared by every lookup it tries" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const big: Lookup = .{ .kind = 4, .subtables = &.{try manyLigatures(gpa, 2000, false)} };
    const f = try fontWith(gpa, try gsubTable(gpa, "dev2", &.{.{ .tag = "pref", .lookups = &.{ 0, 1, 2, 3 } }}, &.{
        big, big, big, .{ .kind = 4, .subtables = &.{try manyLigatures(gpa, 1, true)} },
    }), null);
    try testing.expect(!try wouldApply(gpa, &f, &.{"dev2".*}, "pref".*, &.{ 1, 2 }, true));
    // Within the budget, the last lookup still matches.
    const g = try fontWith(gpa, try gsubTable(gpa, "dev2", &.{.{ .tag = "pref", .lookups = &.{ 0, 1 } }}, &.{
        big, .{ .kind = 4, .subtables = &.{try manyLigatures(gpa, 1, true)} },
    }), null);
    try testing.expect(try wouldApply(gpa, &g, &.{"dev2".*}, "pref".*, &.{ 1, 2 }, true));
}

test "wouldApply with zero context refuses a context needing glyphs around; without, it compares the input alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // rphf: 1 2 followed by 3.
    const f = try fontWith(gpa, try gsubTable(gpa, "deva", &.{.{ .tag = "rphf", .lookups = &.{0} }}, &.{
        .{ .kind = 6, .subtables = &.{try chain3(gpa, &.{}, &.{ &.{1}, &.{2} }, &.{&.{3}}, &.{.{ .at = 0, .lookup = 1 }})} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{1}, 5)} },
    }), null);
    const script: []const [4]u8 = &.{"deva".*};
    try testing.expect(!try wouldApply(gpa, &f, script, "rphf".*, &.{ 1, 2 }, true));
    try testing.expect(try wouldApply(gpa, &f, script, "rphf".*, &.{ 1, 2 }, false));
    try testing.expect(!try wouldApply(gpa, &f, script, "rphf".*, &.{ 1, 3 }, false));
    try testing.expect(!try wouldApply(gpa, &f, script, "rphf".*, &.{1}, false));
}

test "review of #796: a vertical form is what applyVertical gives: vert where the font has it, vrt2 only without" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // vert maps glyph 1, vrt2 maps glyph 2: with vert, only 1 has a form.
    const both = try fontWith(gpa, try gsubTable(gpa, "hani", &.{ .{ .tag = "vert", .lookups = &.{0} }, .{ .tag = "vrt2", .lookups = &.{1} } }, &.{
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{1}, 10)} },
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{2}, 10)} },
    }), null);
    const tags = &.{"hani".*};
    try testing.expect(try hasVerticalForm(gpa, &both, tags, 1));
    try testing.expect(!try hasVerticalForm(gpa, &both, tags, 2));
    var items: std.ArrayList(Item) = .empty;
    try items.appendSlice(gpa, &.{ .{ .glyph = 1, .byte = 0 }, .{ .glyph = 2, .byte = 1 } });
    try applyVertical(gpa, &both, &items, tags);
    try testing.expectEqual(11, items.items[0].glyph);
    try testing.expectEqual(2, items.items[1].glyph);
    // vrt2 alone: used.
    const only = try fontWith(gpa, try gsubTable(gpa, "hani", &.{.{ .tag = "vrt2", .lookups = &.{0} }}, &.{
        .{ .kind = 1, .subtables = &.{try single1(gpa, &.{2}, 10)} },
    }), null);
    try testing.expect(try hasVerticalForm(gpa, &only, tags, 2));
}
