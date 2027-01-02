// SPDX-License-Identifier: MIT

//! Content streams: the operators that draw a page, run into a list of
//! items to draw (paths, clips, images) and the text it shows.
//!
//! The graphics state (q/Q, cm, line style, colors, ExtGState alpha),
//! paths (m l c v y h re) painted by fill and stroke operators, clipping
//! (W, W*: a rectangle clip, or a group drawn through the clip path),
//! text (BT…ET: fonts, positioning, spacing, render modes; each glyph's
//! outline as a path, each string's text as a `Span`), XObjects (forms
//! run inside the current state, images), inline images, shadings (sh,
//! and shading patterns as gradients).
//!
//! Spec: ISO 32000-1 (PDF 1.7), 7.8 Content streams, 8.2–8.5 Graphics
//! state and paths, 8.7 Patterns, 8.8–8.10 External objects, images and
//! forms, 9.2–9.4 Text.
//!
//! Untrusted input: operators run, items made and forms nested are all
//! capped (`Limits`); a bad operand skips its operator.
//! ponytail: tiling patterns fill with a flat gray; shadings other than
//! axial and radial fill with their middle color; a radial shading's
//! start circle is a point; clipping text render modes (4–7) don't clip;
//! a group nesting deeper than the renderer allows (`max_groups`) draws
//! unclipped, and a blend mode or soft mask that would go past it draws
//! as normal, unmasked; a soft mask's transfer function (TR) is ignored
//! and its backdrop (BC) read only as gray or RGB.

const std = @import("std");
const File = @import("File.zig");
const syntax = @import("syntax.zig");
const font_mod = @import("font.zig");
const colorspace = @import("colorspace.zig");
const function = @import("function.zig");
const image = @import("image.zig");
const cmap = @import("cmap.zig");
const path = @import("../../render/path.zig");
const Color = @import("../../render/color.zig").Color;
const DrawList = @import("../../render/DrawList.zig");
const test_pdf = @import("test_pdf.zig");
const testing = std.testing;

const Dict = syntax.Dict;
const Object = syntax.Object;
const Transform = path.Transform;
const Point = path.Point;

/// A rectangle in page space (y up).
pub const Box = struct { x: f32, y: f32, w: f32, h: f32 };

/// Something to draw, in page space (the page's default user space).
pub const Item = union(enum) {
    /// A path; its transform maps it to page space.
    shape: path.Path,
    /// What follows, up to the matching `end_clip`, is clipped to the box.
    clip: Box,
    end_clip,
    /// What follows, up to the matching `end_group`, is drawn as a group
    /// (within `box`) put back through `clip` at `opacity`, blended with
    /// what's beneath by `blend`. With a `mask`, the items up to `end_mask`
    /// are the mask (8.4.5, 11.6.5 soft masks), the rest the group.
    group: struct { box: Box, clip: ?path.Path, opacity: u8 = 255, mask: DrawList.Mask = .none, blend: DrawList.Blend = .normal },
    end_mask,
    end_group,
    /// An image: `transform` maps the unit square to page space, the
    /// image's first row along y = 1.
    /// `oriented`: its pixels laid out as shown when it's turned a quarter
    /// or mirrored (`Document.page`); false, drawn through its transform.
    image: struct { transform: Transform, width: u32, height: u32, pixels: []const u32, oriented: bool = true },
};

/// A string of text shown on the page: where it starts (its baseline, in
/// page space), the font size there, and how far it runs.
pub const Span = struct {
    text: []const u8,
    /// Where its baseline starts, in page space.
    x: f32,
    y: f32,
    size: f32,
    width: f32,
    /// Each byte's start along the baseline from (`x`, `y`), in page
    /// units, and its end last (`text.len + 1` of them): a glyph's
    /// advance split across its bytes (a ligature's letters), a TJ gap's
    /// space over the gap (#904).
    carets: []const f32 = &.{0},
    /// Where each byte's glyph ends along the baseline (`text.len` of
    /// them): its caret plus its advance, either way (a mirrored text
    /// matrix draws leftward), and a TJ gap's space where the gap ends.
    ends: []const f32 = &.{},
    /// The baseline's direction in page space (a unit vector).
    dir: Point = .{ .x = 1, .y = 0 },
    /// Which way the glyphs go up in page space (a unit vector): a
    /// quarter turn from `dir`, unless the text is mirrored or sheared.
    up: Point = .{ .x = 0, .y = 1 },
};

/// What running a content stream gives.
pub const Output = struct {
    items: std.ArrayList(Item) = .empty,
    spans: std.ArrayList(Span) = .empty,
};

/// How much `run` takes on.
pub const Limits = struct {
    max_items: usize = 1 << 20,
    max_spans: usize = 1 << 18,
    /// Text only (#905): nothing drawn, no glyph outline made, no image
    /// decoded.
    text_only: bool = false,
    /// Bytes of text the page's spans keep, all told: past it a span
    /// keeps none (#904: each byte costs a caret too).
    max_text: usize = 1 << 22,
    /// Operators run, forms included.
    max_ops: usize = 1 << 24,
    /// Forms inside forms.
    max_forms: usize = 12,
    /// Clips and groups open at once (the renderer allows 64 with the
    /// page's own), and groups among them (it allows 16).
    max_clips: usize = 60,
    max_groups: usize = 15,
    /// Saved graphics states (q) at once.
    max_saves: usize = 256,
    /// Path segments in the path being built.
    max_segments: usize = 1 << 20,
    /// Bytes the page may decode, all told: contents, forms, images,
    /// functions (`File.beginPage`).
    max_decoded: usize = 256 << 20,
    /// Content bytes read, forms and glyph procedures each time they run.
    max_scan: usize = 256 << 20,
    image: image.Options = .{},
};

/// Why a content stream couldn't run: only memory; anything broken in
/// it is skipped.
pub const Error = error{OutOfMemory};

const Pattern = struct {
    /// The paint in pattern space, and pattern space to page space.
    paint: path.Paint,
    to_page: Transform,
};

const TextState = struct {
    tc: f32 = 0,
    tw: f32 = 0,
    th: f32 = 1,
    tl: f32 = 0,
    font: ?*const font_mod.Font = null,
    size: f32 = 0,
    mode: u8 = 0,
    rise: f32 = 0,
};

const Ink = struct {
    space: colorspace.Space = .gray,
    comps: [colorspace.max_components]f32 = @splat(0),
    pattern: ?Pattern = null,
    alpha: f32 = 1,
};

const GState = struct {
    ctm: Transform = .identity,
    fill: Ink = .{},
    stroke: Ink = .{},
    line: path.Stroke = .{},
    text: TextState = .{},
    /// ExtGState's BM and SMask: each object painted is blended, or
    /// masked, with what's beneath (11.3.5, 11.6.5.2).
    blend: DrawList.Blend = .normal,
    smask: ?*const SoftMask = null,
    /// How many clips and groups were open when it was saved.
    opened: usize = 0,
};

const Opened = enum { clip, group };

/// A soft mask's items, drawn once when the graphics state set it (in
/// page space), put under each object it masks; how deep its clips and
/// groups nest.
const SoftMask = struct {
    items: []const Item,
    kind: DrawList.Mask,
    clips: usize,
    groups: usize,
    /// A luminosity mask's backdrop (BC), under its items.
    backdrop: ?Color = null,
};
const GlyphKey = struct { font: usize, glyph: u16 };

/// Fonts and glyph outlines, kept from page to page: they live in the
/// file's arena, with the document.
pub const Cache = struct {
    fonts: std.AutoHashMapUnmanaged(u64, ?*const font_mod.Font) = .empty,
    glyphs: std.AutoHashMapUnmanaged(GlyphKey, []const path.Segment) = .empty,
    /// Type 3 glyph procedures, decoded, by object number.
    procs: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
};

const Op = enum {
    q,
    Q,
    cm,
    w,
    J,
    j,
    M,
    d,
    ri,
    i,
    gs,
    m,
    l,
    c,
    v,
    y,
    h,
    re,
    S,
    s,
    f,
    F,
    @"f*",
    B,
    @"B*",
    b,
    @"b*",
    n,
    W,
    @"W*",
    CS,
    cs,
    SC,
    SCN,
    sc,
    scn,
    G,
    g,
    RG,
    rg,
    K,
    k,
    BT,
    ET,
    Tc,
    Tw,
    Tz,
    TL,
    Tf,
    Tr,
    Ts,
    Td,
    TD,
    Tm,
    @"T*",
    Tj,
    TJ,
    @"'",
    @"\"",
    Do,
    BI,
    sh,
};

const IErr = File.Error;

const Interp = struct {
    file: *File,
    a: std.mem.Allocator,
    out: *Output,
    limits: Limits,
    gs: GState,
    saved: std.ArrayList(GState) = .empty,
    opened: std.ArrayList(Opened) = .empty,
    groups: usize = 0,
    segs: std.ArrayList(path.Segment) = .empty,
    start: Point = .{ .x = 0, .y = 0 },
    cur: ?Point = null,
    clip_rule: ?path.FillRule = null,
    tm: Transform = .identity,
    tlm: Transform = .identity,
    ops: usize = 0,
    /// Items a text-only run didn't keep (`Limits.text_only`).
    skipped: usize = 0,
    /// Bytes of text the spans kept (`Limits.max_text`).
    text_used: usize = 0,
    forms: usize = 0,
    /// Pattern space for the stream running: the CTM it started with.
    base: Transform,
    cache: *Cache,
    operands: std.ArrayList(Object) = .empty,
    full: bool = false,
    /// The resources of the stream running.
    res: Dict = .{},
    /// Inside a Type 3 glyph's procedure: its text isn't the page's.
    in_glyph: usize = 0,
    /// Forms and images decoded this page, by object number.
    form_data: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    images: std.AutoHashMapUnmanaged(u32, ?image.Image) = .empty,
    /// Content bytes read so far (`Limits.max_scan`).
    scanned: usize = 0,
    /// The opacity of the next blended or masked object's group (an
    /// image's fill alpha: shapes carry theirs in their paint).
    blend_opacity: u8 = 255,

    /// Adds a clip or group and notes it open; false if items ran out,
    /// so nothing will close it.
    fn open(it: *Interp, item: Item, kind: Opened) IErr!bool {
        if (it.used() >= it.limits.max_items) {
            it.full = true;
            return false;
        }
        try it.out.items.append(it.a, item);
        try it.opened.append(it.a, kind);
        if (kind == .group) it.groups += 1;
        return true;
    }

    fn add(it: *Interp, item: Item) IErr!void {
        if ((item == .shape or item == .image) and (it.gs.blend != .normal or it.gs.smask != null)) return it.addBlended(item);
        if (it.used() >= it.limits.max_items) {
            it.full = true;
            return;
        }
        try it.put(&.{item});
    }

    /// Items so far, kept or (text alone) counted.
    fn used(it: *const Interp) usize {
        return it.out.items.items.len + it.skipped;
    }

    /// Appends `items`; text alone counts them, not kept, so it stops
    /// where a drawn run would.
    // ponytail: images aren't decoded, so the page's decode budget
    // lasts longer than a drawn run's.
    fn put(it: *Interp, items: []const Item) IErr!void {
        if (it.limits.text_only) {
            it.skipped += items.len;
            return;
        }
        try it.out.items.appendSlice(it.a, items);
    }

    /// Whether a group with the graphics state's soft mask fits within
    /// the renderer's nesting.
    fn maskFits(it: *Interp) bool {
        const m = it.gs.smask;
        const clips = if (m) |sm| sm.clips else 0;
        const groups = if (m) |sm| sm.groups else 0;
        return it.groups + 1 + groups <= it.limits.max_groups and it.opened.items.len + 1 + clips <= it.limits.max_clips;
    }

    /// After a group's start: the soft mask's items, then `end_mask`.
    fn maskItems(it: *Interp, box: Box) IErr!void {
        const m = it.gs.smask orelse return;
        if (it.limits.text_only) {
            it.skipped += m.items.len + 1 + @intFromBool(if (m.backdrop) |bc| bc.a != 0 else false);
            return;
        }
        try it.out.items.ensureUnusedCapacity(it.a, m.items.len + 2);
        if (m.backdrop) |bc| if (bc.a != 0) {
            const rect = try it.a.dupe(path.Segment, &.{ .{ .move = .{ .x = box.x, .y = box.y } }, .{ .line = .{ .x = box.x + box.w, .y = box.y } }, .{ .line = .{ .x = box.x + box.w, .y = box.y + box.h } }, .{ .line = .{ .x = box.x, .y = box.y + box.h } }, .close });
            it.out.items.appendAssumeCapacity(.{ .shape = .{ .segments = rect, .paint = .{ .solid = bc } } });
        };
        it.out.items.appendSliceAssumeCapacity(m.items);
        it.out.items.appendAssumeCapacity(.end_mask);
    }

    /// One object blended or masked by the graphics state: a group of
    /// its own (a later object is blended with this one as painted).
    fn addBlended(it: *Interp, item: Item) IErr!void {
        const box: Box = switch (item) {
            .shape => |sh| if (path.bounds(sh)) |r| .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h } else return,
            .image => |img| bounds(&.{ img.transform.apply(.{ .x = 0, .y = 0 }), img.transform.apply(.{ .x = 1, .y = 0 }), img.transform.apply(.{ .x = 1, .y = 1 }), img.transform.apply(.{ .x = 0, .y = 1 }) }),
            else => unreachable,
        };
        if (!it.maskFits()) {
            // Drawn plain, but an image's opacity kept when a group of
            // it alone fits (a shape's is in its paint).
            const g = it.gs;
            const op = it.blend_opacity;
            it.gs.blend = .normal;
            it.gs.smask = null;
            it.blend_opacity = 255;
            defer {
                it.gs = g;
                it.blend_opacity = op;
            }
            const fade = op < 255 and it.groups < it.limits.max_groups and it.opened.items.len < it.limits.max_clips and it.used() + 3 <= it.limits.max_items;
            if (fade) try it.put(&.{.{ .group = .{ .box = box, .clip = null, .opacity = op } }});
            try it.add(item);
            if (fade) try it.put(&.{.end_group});
            return;
        }
        const masked = if (it.gs.smask) |m| m.items.len + 3 else 0;
        if (it.used() + 3 + masked > it.limits.max_items) {
            it.full = true;
            return;
        }
        try it.put(&.{.{ .group = .{ .box = box, .clip = null, .opacity = it.blend_opacity, .mask = if (it.gs.smask) |m| m.kind else .none, .blend = it.gs.blend } }});
        try it.maskItems(box);
        try it.put(&.{ item, .end_group });
    }

    /// The last `n` operands as numbers, or null.
    fn nums(it: *Interp, comptime n: usize) ?[n]f32 {
        const o = it.operands.items;
        if (o.len < n) return null;
        var v: [n]f32 = undefined;
        for (&v, o[o.len - n ..]) |*x, e| {
            const f = e.number() orelse return null;
            if (!std.math.isFinite(f) or @abs(f) > 1e15) return null;
            x.* = @floatCast(f);
        }
        return v;
    }

    fn name(it: *Interp) ?[]const u8 {
        const o = it.operands.items;
        if (o.len == 0 or o[o.len - 1] != .name) return null;
        return o[o.len - 1].name;
    }

    /// A resource: `/category` `/key` in `res`.
    fn resource(it: *Interp, res: Dict, category: []const u8, key: []const u8) IErr!?Object {
        const d = try it.file.dictOf(res.get(category)) orelse return null;
        return d.get(key);
    }

    fn color(ink: Ink) Color {
        var c = ink.space.color(ink.comps[0..ink.space.components()]);
        c.a = @intFromFloat(@round(std.math.clamp(ink.alpha, 0, 1) * 255));
        return c;
    }

    fn paintOf(it: *Interp, ink: Ink) path.Paint {
        if (ink.pattern) |p| {
            var pt = p.paint;
            const to_path = p.to_page.then(it.gs.ctm.inverse() orelse Transform.identity);
            const alpha: u8 = @intFromFloat(@round(std.math.clamp(ink.alpha, 0, 1) * 255));
            switch (pt) {
                .solid => |*c| c.a = @intCast(@as(u16, c.a) * alpha / 255),
                .linear => |*l| {
                    l.gradient.transform = l.gradient.transform.then(to_path);
                    l.gradient.stops = withAlpha(it.a, l.gradient.stops, alpha) catch l.gradient.stops;
                },
                .radial => |*r| {
                    r.gradient.transform = r.gradient.transform.then(to_path);
                    r.gradient.stops = withAlpha(it.a, r.gradient.stops, alpha) catch r.gradient.stops;
                },
                .conic => |*r| {
                    r.gradient.transform = r.gradient.transform.then(to_path);
                    r.gradient.stops = withAlpha(it.a, r.gradient.stops, alpha) catch r.gradient.stops;
                },
            }
            return pt;
        }
        return .{ .solid = color(ink) };
    }

    fn strokeStyle(it: *Interp) path.Stroke {
        var s = it.gs.line;
        if (s.width <= 0) {
            // A hairline: the thinnest line, here 0.6 of a point.
            const det = @abs(it.gs.ctm.a * it.gs.ctm.d - it.gs.ctm.b * it.gs.ctm.c);
            s.width = 0.6 / (if (det > 1e-12) @sqrt(det) else 1);
        }
        return s;
    }

    fn paint(it: *Interp, fill: ?path.FillRule, stroke: bool) IErr!void {
        if (it.segs.items.len > 0 and (fill != null or stroke)) {
            const segs = try it.a.dupe(path.Segment, it.segs.items);
            if (fill) |rule| try it.add(.{ .shape = .{ .segments = segs, .paint = it.paintOf(it.gs.fill), .rule = rule, .transform = it.gs.ctm } });
            if (stroke) try it.add(.{ .shape = .{ .segments = segs, .paint = it.paintOf(it.gs.stroke), .stroke = it.strokeStyle(), .transform = it.gs.ctm } });
        }
        if (it.clip_rule) |rule| try it.clip(rule);
        it.clip_rule = null;
        it.segs.clearRetainingCapacity();
        it.cur = null;
    }

    fn clip(it: *Interp, rule: path.FillRule) IErr!void {
        if (it.opened.items.len >= it.limits.max_clips) return;
        const t = it.gs.ctm;
        const s = it.segs.items;
        // A rectangle that stays one after the transform: a plain clip.
        if (s.len == 5 and s[0] == .move and s[1] == .line and s[2] == .line and s[3] == .line and s[4] == .close) {
            const q = [4]Point{ t.apply(s[0].move), t.apply(s[1].line), t.apply(s[2].line), t.apply(s[3].line) };
            const eq = struct {
                fn f(a: f32, b: f32) bool {
                    return @abs(a - b) <= 1e-3 * @max(1, @max(@abs(a), @abs(b)));
                }
            }.f;
            const across = eq(q[0].y, q[1].y) and eq(q[1].x, q[2].x) and eq(q[2].y, q[3].y) and eq(q[3].x, q[0].x);
            const down = eq(q[0].x, q[1].x) and eq(q[1].y, q[2].y) and eq(q[2].x, q[3].x) and eq(q[3].y, q[0].y);
            if (across or down) {
                _ = try it.open(.{ .clip = bounds(&q) }, .clip);
                return;
            }
        }
        if (s.len == 0) {
            _ = try it.open(.{ .clip = .{ .x = 0, .y = 0, .w = 0, .h = 0 } }, .clip);
            return;
        }
        if (it.groups >= it.limits.max_groups) return;
        var pts: std.ArrayList(Point) = .empty;
        for (s) |seg| switch (seg) {
            .move, .line => |p| try pts.append(it.a, t.apply(p)),
            .quad => |q| try pts.appendSlice(it.a, &.{ t.apply(q.c), t.apply(q.to) }),
            .cubic => |c| try pts.appendSlice(it.a, &.{ t.apply(c.c1), t.apply(c.c2), t.apply(c.to) }),
            .close => {},
        };
        _ = try it.open(.{ .group = .{ .box = bounds(pts.items), .clip = .{ .segments = try it.a.dupe(path.Segment, s), .paint = .{ .solid = .{ .r = 0, .g = 0, .b = 0 } }, .rule = rule, .transform = t } } }, .group);
    }

    /// Closes clips and groups opened since `to` were.
    fn closeTo(it: *Interp, to: usize) IErr!void {
        while (it.opened.items.len > to) {
            switch (it.opened.pop().?) {
                .clip => try it.out.items.append(it.a, .end_clip),
                .group => {
                    try it.out.items.append(it.a, .end_group);
                    it.groups -= 1;
                },
            }
        }
    }

    fn save(it: *Interp) IErr!bool {
        if (it.saved.items.len >= it.limits.max_saves) return false;
        var g = it.gs;
        g.opened = it.opened.items.len;
        try it.saved.append(it.a, g);
        return true;
    }

    fn restore(it: *Interp, floor: usize) IErr!void {
        if (it.saved.items.len <= floor) return;
        const g = it.saved.pop().?;
        try it.closeTo(g.opened);
        it.gs = g;
    }

    fn setColor(it: *Interp, ink: *Ink, res: Dict) IErr!void {
        const n = ink.space.components();
        const o = it.operands.items;
        if (ink.space == .pattern) {
            const pname = it.name() orelse return;
            ink.pattern = try it.pattern(res, pname, o[0 .. o.len - 1], ink.space.pattern);
            return;
        }
        if (o.len < n) return;
        for (0..n) |k| {
            const v = o[o.len - n + k].number() orelse return;
            ink.comps[k] = if (std.math.isFinite(v)) @floatCast(v) else 0;
        }
        ink.pattern = null;
    }

    /// `base`: the color space under the ink's Pattern space (an
    /// uncolored tiling pattern's colors are in it).
    fn pattern(it: *Interp, res: Dict, pname: []const u8, comps: []const Object, base_space: ?*const colorspace.Space) IErr!?Pattern {
        const pobj = try it.resource(res, "Pattern", pname) orelse return null;
        const d = try it.file.dictOf(pobj) orelse return null;
        const m = try matrixOf(it.file, d.get("Matrix")) orelse Transform.identity;
        const to_page = m.then(it.base);
        const typ = (try it.file.resolve(d.get("PatternType") orelse .null)).number() orelse return null;
        if (typ == 2) {
            const p = try it.shading(res, d.get("Shading") orelse return null) orelse return null;
            return .{ .paint = p, .to_page = to_page };
        }
        // ponytail: a tiling pattern fills flat: its color if uncolored,
        // else a middle gray.
        var c: Color = .{ .r = 128, .g = 128, .b = 128 };
        if (base_space) |base| if (comps.len >= base.components()) {
            var v: [colorspace.max_components]f32 = @splat(0);
            for (0..base.components()) |k| v[k] = @floatCast(comps[k].number() orelse 0);
            c = base.color(v[0..base.components()]);
        };
        return .{ .paint = .{ .solid = c }, .to_page = to_page };
    }

    /// A shading's paint, in shading space.
    fn shading(it: *Interp, res: Dict, o: Object) IErr!?path.Paint {
        const d = try it.file.dictOf(o) orelse return null;
        const typ = (try it.file.resolve(d.get("ShadingType") orelse .null)).number() orelse return null;
        const space = try colorspace.parse(it.file, it.a, d.get("ColorSpace") orelse return null, res) orelse return null;
        if (space == .pattern) return null;
        var fns: [colorspace.max_components]function.Function = undefined;
        var nfns: usize = 0;
        if (d.get("Function")) |fo| {
            const r = try it.file.resolve(fo);
            if (r == .array) {
                for (r.array) |e| {
                    if (nfns == fns.len) break;
                    fns[nfns] = try function.parse(it.file, it.a, e) orelse return null;
                    nfns += 1;
                }
            } else {
                fns[0] = try function.parse(it.file, it.a, fo) orelse return null;
                nfns = 1;
            }
        }
        var domain: [2]f32 = .{ 0, 1 };
        const dom = try it.file.resolve(d.get("Domain") orelse .null);
        if (dom == .array and dom.array.len == 2) for (&domain, dom.array) |*x, e| {
            x.* = @floatCast((try it.file.resolve(e)).number() orelse x.*);
        };
        const colorAt = struct {
            fn f(sp: colorspace.Space, fs: []const function.Function, t: f32) Color {
                var comps: [colorspace.max_components]f32 = @splat(0);
                if (fs.len == 1) {
                    fs[0].eval(&.{t}, &comps);
                } else for (fs, 0..) |fx, k| {
                    var one: [function.max_io]f32 = undefined;
                    fx.eval(&.{t}, &one);
                    comps[k] = one[0];
                }
                return sp.color(comps[0..sp.components()]);
            }
        }.f;
        const coords = try it.file.resolve(d.get("Coords") orelse .null);
        var cv: [6]f32 = @splat(0);
        const ncoords: usize = if (typ == 2) 4 else if (typ == 3) 6 else 0;
        if (nfns == 0 or ncoords == 0 or coords != .array or coords.array.len < ncoords) {
            // ponytail: other shadings fill with one color.
            const mid = if (nfns > 0) colorAt(space, fns[0..nfns], (domain[0] + domain[1]) / 2) else Color{ .r = 128, .g = 128, .b = 128 };
            return .{ .solid = mid };
        }
        for (cv[0..ncoords], coords.array[0..ncoords]) |*x, e| {
            const v = (try it.file.resolve(e)).number() orelse return null;
            if (!std.math.isFinite(v)) return null;
            x.* = @floatCast(v);
        }
        const n_stops = 17;
        if (typ == 2) {
            // Past an end it doesn't extend, an axial shading paints
            // nothing. The line runs a length further each way, its own
            // stops in the middle third, and each end's stops beyond are
            // its color (extended) or transparent from a hard edge.
            var extend: [2]bool = .{ false, false };
            const ex = try it.file.resolve(d.get("Extend") orelse .null);
            if (ex == .array and ex.array.len == 2) for (&extend, ex.array) |*x, e| {
                const v = try it.file.resolve(e);
                x.* = v == .boolean and v.boolean;
            };
            const stops = try it.a.alloc(path.Stop, n_stops + 4);
            for (stops[2..][0..n_stops], 0..) |*st, k| {
                const u = @as(f32, @floatFromInt(k)) / (n_stops - 1);
                st.* = .{ .offset = (1 + u) / 3, .color = colorAt(space, fns[0..nfns], domain[0] + u * (domain[1] - domain[0])) };
            }
            const first = stops[2].color;
            const last = stops[n_stops + 1].color;
            const clear: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
            stops[0] = .{ .offset = 0, .color = if (extend[0]) first else clear };
            stops[1] = .{ .offset = 1.0 / 3.0, .color = stops[0].color };
            stops[n_stops + 2] = .{ .offset = 2.0 / 3.0, .color = if (extend[1]) last else clear };
            stops[n_stops + 3] = .{ .offset = 1, .color = stops[n_stops + 2].color };
            const dx = cv[2] - cv[0];
            const dy = cv[3] - cv[1];
            return .{ .linear = .{
                .from = .{ .x = cv[0] - dx, .y = cv[1] - dy },
                .to = .{ .x = cv[2] + dx, .y = cv[3] + dy },
                .gradient = .{ .stops = stops },
            } };
        }
        // ponytail: a radial shading paints past its circles as if
        // extended (Extend is read only for axial ones).
        const stops = try it.a.alloc(path.Stop, n_stops);
        for (stops, 0..) |*st, k| {
            const u = @as(f32, @floatFromInt(k)) / (n_stops - 1);
            st.* = .{ .offset = u, .color = colorAt(space, fns[0..nfns], domain[0] + u * (domain[1] - domain[0])) };
        }
        const g: path.Gradient = .{ .stops = stops };
        return .{ .radial = .{ .center = .{ .x = cv[3], .y = cv[4] }, .radius = cv[5], .focus = .{ .x = cv[0], .y = cv[1] }, .gradient = g } };
    }

    fn setFont(it: *Interp, res: Dict, fname: []const u8, size: f32) IErr!void {
        it.gs.text.size = size;
        it.gs.text.font = null;
        const fobj = try it.resource(res, "Font", fname) orelse return;
        const key: u64 = switch (fobj) {
            .ref => |r| r.num,
            .dict => |d| @as(u64, 1) << 63 | @intFromPtr(d.keys.ptr),
            else => return,
        };
        const gop = try it.cache.fonts.getOrPut(it.file.a, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = null;
            if (try it.file.dictOf(fobj)) |d| {
                if (font_mod.load(it.file, d)) |f| {
                    const p = try it.file.a.create(font_mod.Font);
                    p.* = f;
                    gop.value_ptr.* = p;
                } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
            }
        }
        it.gs.text.font = gop.value_ptr.*;
    }

    fn glyphOutline(it: *Interp, f: *const font_mod.Font, g: u16) IErr![]const path.Segment {
        // Put in the cache only once made: a failed outline leaves no
        // entry without a value for a later page to read.
        const key: GlyphKey = .{ .font = @intFromPtr(f), .glyph = g };
        if (it.cache.glyphs.get(key)) |segs| return segs;
        var segs: std.ArrayList(path.Segment) = .empty;
        try f.outline(it.file.a, g, &segs);
        try it.cache.glyphs.put(it.file.a, key, segs.items);
        return segs.items;
    }

    /// The text pen's point, in page space.
    fn pen(it: *const Interp) Point {
        return it.tm.then(it.gs.ctm).apply(.{ .x = 0, .y = it.gs.text.rise });
    }

    /// Shows `s`, adding its text to `text` and each byte's start to
    /// `starts` (the pen, a glyph's advance split across its bytes).
    /// Where a span's kept text ends: the pen after its last glyph kept
    /// whole, once one didn't fit the text's budget.
    const Kept = struct { end: Point, cut: bool = false };

    fn fits(it: *const Interp, text: []const u8, more: usize) bool {
        return text.len + more <= 1 << 16 and it.text_used + text.len + more <= it.limits.max_text;
    }

    fn show(it: *Interp, s: []const u8, text: *std.ArrayList(u8), starts: *std.ArrayList(Point), ends: *std.ArrayList(Point), kept: *Kept) IErr!void {
        const ts = it.gs.text;
        const f = ts.font orelse return;
        var i: usize = 0;
        var buf: [cmap.max_text]u21 = undefined;
        const keep_text = it.in_glyph == 0 and it.out.spans.items.len < it.limits.max_spans;
        while (f.next(s, &i)) |code| {
            // Each glyph is work, like an operator.
            it.ops += 1;
            if (it.ops > it.limits.max_ops) return;
            const before = text.items.len;
            const before_starts = starts.items.len;
            const p0 = it.pen();
            const mode = ts.mode;
            // Text alone too: `add` counts the glyphs' items, so it stops
            // where a drawn run would.
            if (f.type3) |t3| {
                if (mode != 3 and mode != 7 and code.value < 256) {
                    const trm = (Transform{ .a = ts.size * ts.th, .d = ts.size, .f = ts.rise }).then(it.tm).then(it.gs.ctm);
                    try it.type3Glyph(t3, t3.procs[code.value], trm);
                }
            } else if (mode != 3 and mode != 7) {
                var gbuf: [3]u16 = undefined;
                var dx: f32 = 0;
                for (f.glyphRun(code, &gbuf)) |g| {
                    const segs = try it.glyphOutline(f, g);
                    defer dx += f.advance(g);
                    if (segs.len == 0) continue;
                    const trm = (Transform{ .a = ts.size * ts.th, .d = ts.size, .e = dx * ts.size * ts.th, .f = ts.rise }).then(it.tm).then(it.gs.ctm);
                    const fill = mode == 0 or mode == 2 or mode == 4 or mode == 6;
                    const stroke = mode == 1 or mode == 2 or mode == 5 or mode == 6;
                    if (fill) try it.add(.{ .shape = .{ .segments = segs, .paint = it.paintOf(it.gs.fill), .transform = trm } });
                    // Faux bold: the outline stroked a little, in ems.
                    if (fill and f.bold) try it.add(.{ .shape = .{ .segments = segs, .paint = it.paintOf(it.gs.fill), .stroke = .{ .width = 0.035, .join = .round }, .transform = trm } });
                    if (stroke) {
                        var st = it.strokeStyle();
                        // The line width is in user space, the glyph in ems.
                        const det = @abs(trm.a * trm.d - trm.b * trm.c);
                        const cdet = @abs(it.gs.ctm.a * it.gs.ctm.d - it.gs.ctm.b * it.gs.ctm.c);
                        if (det > 1e-12) st.width *= @sqrt(cdet / det);
                        try it.add(.{ .shape = .{ .segments = segs, .paint = it.paintOf(it.gs.stroke), .stroke = st, .transform = trm } });
                    }
                }
            }
            if (keep_text) for (f.text(code, &buf)) |u| {
                // Ligatures read as their letters, so a search finds them.
                var enc: [4]u8 = undefined;
                const piece: []const u8 = switch (u) {
                    0xfb00 => "ff",
                    0xfb01 => "fi",
                    0xfb02 => "fl",
                    0xfb03 => "ffi",
                    0xfb04 => "ffl",
                    else => enc[0 .. std.unicode.utf8Encode(u, &enc) catch continue],
                };
                // Within a span's 64 KiB and the page's `max_text`.
                if (!kept.cut and it.fits(text.items, piece.len)) try text.appendSlice(it.a, piece) else {
                    kept.cut = true;
                }
            };
            const word: f32 = if (code.len == 1 and code.value == 32) ts.tw else 0;
            const tx = (f.width(code) * ts.size + ts.tc + word) * ts.th;
            it.tm = Transform.translation(tx, 0).then(it.tm);
            const p1 = it.pen();
            // Its text kept, whole or in part: the kept text ends here.
            if (!kept.cut or text.items.len > before) kept.end = p1;
            // The advance split across the glyph's characters; a
            // character's later bytes at its start.
            const got = text.items[before..];
            var chars: usize = 0;
            for (got) |c| chars += @intFromBool(c & 0xc0 != 0x80);
            try starts.ensureUnusedCapacity(it.a, got.len);
            try ends.ensureUnusedCapacity(it.a, got.len);
            var nth: usize = 0;
            for (got) |c| {
                if (c & 0xc0 != 0x80 and starts.items.len > before_starts) nth += 1;
                const t: f32 = @as(f32, @floatFromInt(nth)) / @as(f32, @floatFromInt(@max(chars, 1)));
                const t1: f32 = @as(f32, @floatFromInt(nth + 1)) / @as(f32, @floatFromInt(@max(chars, 1)));
                starts.appendAssumeCapacity(.{ .x = p0.x + (p1.x - p0.x) * t, .y = p0.y + (p1.y - p0.y) * t });
                ends.appendAssumeCapacity(.{ .x = p0.x + (p1.x - p0.x) * t1, .y = p0.y + (p1.y - p0.y) * t1 });
            }
        }
    }

    /// Runs a Type 3 glyph's procedure `proc` with glyph space at `trm`.
    fn type3Glyph(it: *Interp, t3: *const font_mod.Type3, proc: ?Object, trm: Transform) IErr!void {
        if (it.forms >= it.limits.max_forms) return;
        const data = try it.procData(proc orelse return) orelse return;
        const floor = it.saved.items.len;
        if (!try it.save()) return;
        it.gs.ctm = t3.matrix.then(trm);
        const base = it.base;
        it.base = it.gs.ctm;
        const tm = it.tm;
        const tlm = it.tlm;
        it.forms += 1;
        it.in_glyph += 1;
        // ponytail: color operators in an uncolored glyph (d1) are obeyed,
        // not ignored.
        try it.exec(data, t3.resources orelse it.res);
        it.in_glyph -= 1;
        it.forms -= 1;
        it.tm = tm;
        it.tlm = tlm;
        while (it.saved.items.len > floor) try it.restore(floor);
        it.base = base;
    }

    /// A glyph procedure's content, decoded once per document.
    fn procData(it: *Interp, proc: Object) IErr!?[]const u8 {
        const key: ?u32 = if (proc == .ref) proc.ref.num else null;
        if (key) |k| if (it.cache.procs.get(k)) |d| return d;
        const s = try it.file.resolve(proc);
        if (s != .stream) return null;
        const data = (it.file.decode(it.file.a, s.stream, 1 << 20) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        }).data;
        if (key) |k| try it.cache.procs.put(it.file.a, k, data);
        return data;
    }

    /// Runs a text-showing operator's strings as one span.
    fn showSpan(it: *Interp, strings: []const Object) IErr!void {
        const ts = it.gs.text;
        if (ts.font == null) return;
        const m = it.tm.then(it.gs.ctm);
        const start = m.apply(.{ .x = 0, .y = ts.rise });
        const up = Point{ .x = m.c * ts.size, .y = m.d * ts.size };
        var text: std.ArrayList(u8) = .empty;
        var starts: std.ArrayList(Point) = .empty;
        var ends: std.ArrayList(Point) = .empty;
        var kept: Kept = .{ .end = it.pen() };
        for (strings) |o| switch (o) {
            .string => |s| try it.show(s, &text, &starts, &ends, &kept),
            .integer, .real => {
                const v: f32 = @floatCast(o.number().?);
                if (!std.math.isFinite(v)) continue;
                const p0 = it.pen();
                it.tm = Transform.translation(-v / 1000 * ts.size * ts.th, 0).then(it.tm);
                // A gap of a quarter em or more reads as a space.
                if (!kept.cut and v <= -250 and text.items.len > 0 and text.items[text.items.len - 1] != ' ') {
                    if (it.fits(text.items, 1)) {
                        try text.append(it.a, ' ');
                        try starts.append(it.a, p0);
                        try ends.append(it.a, it.pen());
                    } else kept.cut = true;
                }
                if (!kept.cut) kept.end = it.pen();
            },
            else => {},
        };
        // The carets end with the text kept; the span's width is all of it.
        const all_end = it.pen();
        const end = if (kept.cut) kept.end else all_end;
        if (it.in_glyph > 0 or it.out.spans.items.len >= it.limits.max_spans) return;
        it.text_used += text.items.len;
        // Along the text's own x axis (where it goes, even when it moves
        // nowhere), from the start.
        var dir: Point = .{ .x = m.a, .y = m.b };
        const len = @sqrt(dir.x * dir.x + dir.y * dir.y);
        dir = if (len > 1e-12 and std.math.isFinite(len)) .{ .x = dir.x / len, .y = dir.y / len } else .{ .x = 1, .y = 0 };
        const carets = try it.a.alloc(f32, starts.items.len + 1);
        for (carets[0..starts.items.len], starts.items) |*c, q| c.* = (q.x - start.x) * dir.x + (q.y - start.y) * dir.y;
        carets[starts.items.len] = (end.x - start.x) * dir.x + (end.y - start.y) * dir.y;
        const glyph_ends = try it.a.alloc(f32, ends.items.len);
        for (glyph_ends, ends.items) |*c, q| c.* = (q.x - start.x) * dir.x + (q.y - start.y) * dir.y;
        try it.out.spans.append(it.a, .{
            .text = text.items,
            .x = start.x,
            .y = start.y,
            .size = @sqrt(up.x * up.x + up.y * up.y),
            .width = @sqrt((all_end.x - start.x) * (all_end.x - start.x) + (all_end.y - start.y) * (all_end.y - start.y)),
            .carets = carets,
            .ends = glyph_ends,
            .dir = dir,
            .up = upOf(up, dir),
        });
    }

    /// `up` as a unit vector; a quarter turn from `dir` when it has none.
    fn upOf(up: Point, dir: Point) Point {
        const len = @sqrt(up.x * up.x + up.y * up.y);
        return if (len > 1e-12 and std.math.isFinite(len)) .{ .x = up.x / len, .y = up.y / len } else .{ .x = -dir.y, .y = dir.x };
    }

    fn nextLine(it: *Interp, tx: f32, ty: f32) void {
        it.tlm = Transform.translation(tx, ty).then(it.tlm);
        it.tm = it.tlm;
    }

    fn extGState(it: *Interp, res: Dict, gname: []const u8) IErr!void {
        const d = try it.file.dictOf(try it.resource(res, "ExtGState", gname)) orelse return;
        const n = struct {
            fn f(file: *File, o: ?Object) IErr!?f32 {
                const v = (file.resolve(o orelse return null) catch |e| return e).number() orelse return null;
                return if (std.math.isFinite(v)) @floatCast(v) else null;
            }
        }.f;
        if (try n(it.file, d.get("LW"))) |v| it.gs.line.width = v;
        if (try n(it.file, d.get("LC"))) |v| it.gs.line.cap = capOf(v);
        if (try n(it.file, d.get("LJ"))) |v| it.gs.line.join = joinOf(v);
        if (try n(it.file, d.get("ML"))) |v| it.gs.line.miter_limit = v;
        if (try n(it.file, d.get("CA"))) |v| it.gs.stroke.alpha = v;
        if (try n(it.file, d.get("ca"))) |v| it.gs.fill.alpha = v;
        if (d.get("BM")) |bm| it.gs.blend = try blendOf(it.file, bm);
        if (d.get("SMask")) |sm| try it.softMask(sm, res);
        const dash = try it.file.resolve(d.get("D") orelse .null);
        if (dash == .array and dash.array.len == 2) {
            const arr = try it.file.resolve(dash.array[0]);
            if (arr == .array) try it.setDash(arr.array, (try it.file.resolve(dash.array[1])).number() orelse 0);
        }
        const fo = try it.file.resolve(d.get("Font") orelse .null);
        if (fo == .array and fo.array.len == 2) if ((try it.file.resolve(fo.array[1])).number()) |size| {
            if (fo.array[0] == .ref) {
                // A font given directly, not by name: load it under its number.
                const gop = try it.cache.fonts.getOrPut(it.file.a, fo.array[0].ref.num);
                if (!gop.found_existing) {
                    gop.value_ptr.* = null;
                    if (try it.file.dictOf(fo.array[0])) |fd| if (font_mod.load(it.file, fd)) |f| {
                        const p = try it.file.a.create(font_mod.Font);
                        p.* = f;
                        gop.value_ptr.* = p;
                    } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
                }
                it.gs.text.font = gop.value_ptr.*;
                it.gs.text.size = @floatCast(size);
            }
        };
    }

    /// SMask: None, or a dictionary whose form `G` is drawn now, in the
    /// current CTM, from an initial graphics state (11.6.5.2).
    fn softMask(it: *Interp, o: Object, res: Dict) IErr!void {
        const sm = try it.file.resolve(o);
        if (sm == .name) {
            if (std.mem.eql(u8, sm.name, "None")) it.gs.smask = null;
            return;
        }
        const d = try it.file.dictOf(sm) orelse return;
        const kind_name = try it.file.resolve(d.get("S") orelse .null);
        if (kind_name != .name) return;
        const kind: DrawList.Mask = if (std.mem.eql(u8, kind_name.name, "Alpha")) .alpha else if (std.mem.eql(u8, kind_name.name, "Luminosity")) .luminance else return;
        const gref = d.get("G") orelse return;
        const g = try it.file.resolve(gref);
        if (g != .stream) return;
        var mo: Output = .{};
        const out = it.out;
        const floor = it.saved.items.len;
        if (!try it.save()) return;
        it.gs = .{ .ctm = it.gs.ctm, .line = .{ .width = 1 } };
        it.out = &mo;
        // The path under construction isn't the mask's: kept aside.
        const segs = it.segs;
        const start = it.start;
        const cur = it.cur;
        const clip_rule = it.clip_rule;
        it.segs = .empty;
        it.cur = null;
        it.clip_rule = null;
        defer {
            it.segs = segs;
            it.start = start;
            it.cur = cur;
            it.clip_rule = clip_rule;
        }
        const ran = it.drawForm(g.stream, if (gref == .ref) gref.ref.num else null, res) catch |e| {
            it.out = out;
            return e;
        };
        while (it.saved.items.len > floor) try it.restore(floor);
        it.out = out;
        // Its form refused (nested too deep, unreadable): no mask, not an
        // empty one (which would hide all it masks).
        if (!ran) return;
        var depth_c: usize = 0;
        var depth_g: usize = 0;
        var max_c: usize = 0;
        var max_g: usize = 0;
        for (mo.items.items) |item| switch (item) {
            .clip, .group => {
                depth_c += 1;
                if (item == .group) depth_g += 1;
                max_c = @max(max_c, depth_c);
                max_g = @max(max_g, depth_g);
            },
            .end_clip => depth_c -|= 1,
            .end_group => {
                depth_c -|= 1;
                depth_g -|= 1;
            },
            else => {},
        };
        var backdrop: ?Color = null;
        if (kind == .luminance) if (try it.file.resolve(d.get("BC") orelse .null) == .array) {
            const bc = (try it.file.resolve(d.get("BC").?)).array;
            var v: [3]f32 = undefined;
            for (bc[0..@min(bc.len, 3)], 0..) |x, i| {
                const f = (try it.file.resolve(x)).number() orelse 0;
                v[i] = if (std.math.isFinite(f)) @floatCast(std.math.clamp(f, 0, 1)) else 0;
            }
            const space: colorspace.Space = switch (bc.len) {
                1 => .gray,
                3 => .rgb,
                else => .gray,
            };
            if (bc.len == 1 or bc.len == 3) backdrop = space.color(v[0..bc.len]);
        };
        const m = try it.a.create(SoftMask);
        m.* = .{ .items = mo.items.items, .kind = kind, .clips = max_c, .groups = max_g, .backdrop = backdrop };
        it.gs.smask = m;
    }

    fn setDash(it: *Interp, arr: []const Object, phase: f64) IErr!void {
        const dashes = try it.a.alloc(f32, @min(arr.len, 32));
        for (dashes, arr[0..dashes.len]) |*x, e| {
            const v = (try it.file.resolve(e)).number() orelse 0;
            x.* = if (std.math.isFinite(v)) @floatCast(v) else 0;
        }
        it.gs.line.dashes = dashes;
        it.gs.line.dash_offset = if (std.math.isFinite(phase)) @floatCast(phase) else 0;
    }

    fn xobject(it: *Interp, res: Dict, xname: []const u8) IErr!void {
        const ref = try it.resource(res, "XObject", xname) orelse return;
        const o = try it.file.resolve(ref);
        if (o != .stream) return;
        const sub = try it.file.resolve(o.stream.dict.get("Subtype") orelse .null);
        if (sub != .name) return;
        const key: ?u32 = if (ref == .ref) ref.ref.num else null;
        if (std.mem.eql(u8, sub.name, "Image")) return it.drawImage(o.stream, res, key);
        if (!std.mem.eql(u8, sub.name, "Form")) return;
        _ = try it.drawForm(o.stream, key, res);
    }

    /// Runs form `s` (`key`, its object number, keeps it decoded for the
    /// page), with `res` as the resources it falls back on.
    fn drawForm(it: *Interp, s: syntax.Stream, key: ?u32, res: Dict) IErr!bool {
        if (it.forms >= it.limits.max_forms) return false;
        const o: Object = .{ .stream = s };
        // Decoded once a page, however often it's drawn.
        const data = (if (key) |k| it.form_data.get(k) else null) orelse decoded: {
            const d = (it.file.decode(it.a, o.stream, 64 << 20) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return false,
            }).data;
            if (key) |k| try it.form_data.put(it.a, k, d);
            break :decoded d;
        };
        // Past the scan budget it wouldn't run: refused, as `exec` would
        // leave it.
        if (it.scanned +| data.len > it.limits.max_scan) return false;
        const floor = it.saved.items.len;
        if (!try it.save()) return false;
        const m = try matrixOf(it.file, o.stream.dict.get("Matrix")) orelse Transform.identity;
        it.gs.ctm = m.then(it.gs.ctm);
        const base = it.base;
        it.base = it.gs.ctm;
        if (try it.file.rect(o.stream.dict.get("BBox"))) |bb| {
            const x0: f32 = @floatCast(bb[0]);
            const y0: f32 = @floatCast(bb[1]);
            const x1: f32 = @floatCast(bb[2]);
            const y1: f32 = @floatCast(bb[3]);
            it.segs.clearRetainingCapacity();
            try it.segs.appendSlice(it.a, &.{ .{ .move = .{ .x = x0, .y = y0 } }, .{ .line = .{ .x = x1, .y = y0 } }, .{ .line = .{ .x = x1, .y = y1 } }, .{ .line = .{ .x = x0, .y = y1 } }, .close });
            try it.clip(.non_zero);
            it.segs.clearRetainingCapacity();
        }
        const form_res = try it.file.dictOf(o.stream.dict.get("Resources")) orelse res;
        // A transparency group: drawn whole, then put down at the alpha
        // in effect, which inside starts again at 1.
        const grouped = try isTransparencyGroup(it.file, o.stream.dict);
        const alpha: u8 = @intFromFloat(@round(std.math.clamp(it.gs.fill.alpha, 0, 1) * 255));
        const effects = alpha < 255 or it.gs.blend != .normal or it.gs.smask != null;
        if (grouped and effects and it.maskFits() and it.used() + 2 + (if (it.gs.smask) |sm| sm.items.len + 1 else 0) <= it.limits.max_items) {
            const bb = try it.file.rect(o.stream.dict.get("BBox")) orelse [4]f64{ -1e5, -1e5, 1e5, 1e5 };
            const t = it.gs.ctm;
            const x0: f32 = @floatCast(bb[0]);
            const y0: f32 = @floatCast(bb[1]);
            const x1: f32 = @floatCast(bb[2]);
            const y1: f32 = @floatCast(bb[3]);
            const corners = [4]Point{ t.apply(.{ .x = x0, .y = y0 }), t.apply(.{ .x = x1, .y = y0 }), t.apply(.{ .x = x1, .y = y1 }), t.apply(.{ .x = x0, .y = y1 }) };
            const box = bounds(&corners);
            if (try it.open(.{ .group = .{ .box = box, .clip = null, .opacity = alpha, .mask = if (it.gs.smask) |sm| sm.kind else .none, .blend = it.gs.blend } }, .group)) {
                try it.maskItems(box);
                it.gs.fill.alpha = 1;
                it.gs.stroke.alpha = 1;
                it.gs.blend = .normal;
                it.gs.smask = null;
            }
        } else if (grouped) {
            // ponytail: past the group limit the alpha goes to each shape.
        }
        it.forms += 1;
        const tm = it.tm;
        const tlm = it.tlm;
        try it.exec(data, form_res);
        it.tm = tm;
        it.tlm = tlm;
        it.forms -= 1;
        // Restore what the form left saved, then the state from before it.
        while (it.saved.items.len > floor) try it.restore(floor);
        it.base = base;
        return true;
    }

    /// Draws image `s`; `key`, its object number, keeps it decoded for
    /// the page's other uses (unless it's a stencil, in the fill color).
    fn drawImage(it: *Interp, s: syntax.Stream, res: Dict, key: ?u32) IErr!void {
        // Text alone: counted as drawn, groups too, not decoded.
        // ponytail: one that wouldn't decode is counted here, not drawn.
        const mask = if (it.limits.text_only) .null else try it.file.resolve(s.dict.get("ImageMask") orelse .null);
        const cacheable = key != null and !(mask == .boolean and mask.boolean);
        const img: image.Image = if (it.limits.text_only) .{ .width = 0, .height = 0, .pixels = &.{} } else (if (cacheable) it.images.get(key.?) else null) orelse decoded: {
            if (it.file.page_left == 0) return;
            const got = image.decode(it.file, it.a, s, res, color(it.gs.fill), it.limits.image) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (cacheable) try it.images.put(it.a, key.?, got);
            break :decoded got;
        } orelse return;
        const t = it.gs.ctm;
        const alpha: u8 = @intFromFloat(@round(std.math.clamp(it.gs.fill.alpha, 0, 1) * 255));
        // Blended or masked: its group takes the opacity too, so the
        // blend sees the page, not a faded layer of its own.
        const blended = it.gs.blend != .normal or it.gs.smask != null;
        it.blend_opacity = if (blended) alpha else 255;
        defer it.blend_opacity = 255;
        var faded = !blended and alpha < 255 and it.groups < it.limits.max_groups and it.opened.items.len < it.limits.max_clips;
        if (faded) {
            const corners = [4]Point{ t.apply(.{ .x = 0, .y = 0 }), t.apply(.{ .x = 1, .y = 0 }), t.apply(.{ .x = 1, .y = 1 }), t.apply(.{ .x = 0, .y = 1 }) };
            const before = it.used();
            try it.add(.{ .group = .{ .box = bounds(&corners), .clip = null, .opacity = alpha } });
            faded = it.used() > before;
        }
        try it.add(.{ .image = .{ .transform = t, .width = img.width, .height = img.height, .pixels = img.pixels } });
        if (faded) try it.put(&.{.end_group});
    }

    /// An unfiltered inline image's data length, from its size, bits and
    /// color space; null if filtered or unknown.
    fn inlineLength(it: *Interp, d: Dict, res: Dict) IErr!?usize {
        if (d.get("Filter") != null) return null;
        const num = struct {
            fn of(o: ?Object) ?u64 {
                const v = (o orelse return null).number() orelse return null;
                return if (v >= 1 and v <= 1 << 20) @intFromFloat(v) else null;
            }
        }.of;
        const w = num(d.get("Width")) orelse return null;
        const h = num(d.get("Height")) orelse return null;
        const mask = d.get("ImageMask");
        const stencil = mask != null and mask.? == .boolean and mask.?.boolean;
        const bpc = if (stencil) 1 else num(d.get("BitsPerComponent")) orelse return null;
        const n: u64 = if (stencil) 1 else comps: {
            const cs = d.get("ColorSpace") orelse return null;
            const space = (colorspace.parse(it.file, it.a, cs, res) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            }) orelse return null;
            break :comps space.components();
        };
        const len = (w * n * bpc + 7) / 8 * h;
        return std.math.cast(usize, len);
    }

    fn inlineImage(it: *Interp, p: *syntax.Parser, res: Dict) IErr!void {
        var keys: std.ArrayList([]const u8) = .empty;
        var values: std.ArrayList(Object) = .empty;
        const long = [_][2][]const u8{
            .{ "W", "Width" },       .{ "H", "Height" },       .{ "BPC", "BitsPerComponent" }, .{ "CS", "ColorSpace" },
            .{ "D", "Decode" },      .{ "DP", "DecodeParms" }, .{ "F", "Filter" },             .{ "IM", "ImageMask" },
            .{ "I", "Interpolate" }, .{ "L", "Length" },
        };
        // A dictionary it can't read is still skipped, data and all, so
        // the data isn't run as operators.
        var bad = false;
        while (true) {
            const t = p.token() catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.End => return,
                else => {
                    p.i += 1;
                    bad = true;
                    continue;
                },
            };
            if (t == .keyword and std.mem.eql(u8, t.keyword, "ID")) break;
            if (bad) continue;
            if (t != .name or keys.items.len >= 32) {
                bad = true;
                continue;
            }
            const v = p.object() catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                bad = true;
                continue;
            };
            var k = t.name;
            for (long) |l| if (std.mem.eql(u8, l[0], k)) {
                k = l[1];
            };
            try keys.append(it.a, k);
            try values.append(it.a, v);
        }
        // One white-space byte, then the data: as long as its samples
        // when it has no filter (they may spell " EI "), else up to a
        // white-space-framed EI.
        if (p.i < p.s.len) p.i += 1;
        const begin = p.i;
        var end = p.s.len;
        var after = p.s.len;
        var k = begin;
        const d: Dict = .{ .keys = keys.items, .values = values.items };
        if (!bad) if (try it.inlineLength(d, res)) |len| if (len <= p.s.len - begin) {
            var e = begin + len;
            while (e < p.s.len and syntax.Parser.isSpaceByte(p.s[e])) e += 1;
            if (std.mem.startsWith(u8, p.s[e..], "EI") and (e + 2 == p.s.len or syntax.Parser.isSpaceByte(p.s[e + 2]))) {
                p.i = e + 2;
                return it.drawImage(.{ .dict = d, .data = p.s[begin..][0..len] }, res, null);
            }
        };
        while (std.mem.indexOfPos(u8, p.s, k, "EI")) |at| {
            k = at + 2;
            const before_ok = at > begin and syntax.Parser.isSpaceByte(p.s[at - 1]);
            const after_ok = at + 2 == p.s.len or syntax.Parser.isSpaceByte(p.s[at + 2]);
            if (before_ok and after_ok) {
                end = at - 1;
                after = at + 2;
                break;
            }
        }
        p.i = after;
        if (bad) return;
        try it.drawImage(.{ .dict = d, .data = p.s[begin..@max(begin, end)] }, res, null);
    }

    fn exec(it: *Interp, content: []const u8, res: Dict) IErr!void {
        it.scanned +|= content.len;
        if (it.scanned > it.limits.max_scan) return;
        const outer = it.res;
        it.res = res;
        defer it.res = outer;
        var p: syntax.Parser = .{ .s = content, .a = it.a };
        const floor = it.saved.items.len;
        it.operands.clearRetainingCapacity();
        while (!it.full) {
            const t = p.token() catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.End => break,
                else => {
                    p.i += 1;
                    it.operands.clearRetainingCapacity();
                    continue;
                },
            };
            if (t == .keyword and !std.mem.eql(u8, t.keyword, "true") and !std.mem.eql(u8, t.keyword, "false") and !std.mem.eql(u8, t.keyword, "null")) {
                it.ops += 1;
                if (it.ops > it.limits.max_ops) break;
                if (std.meta.stringToEnum(Op, t.keyword)) |op| it.operator(op, &p, res, floor) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {}, // a broken operand or resource: the operator is skipped
                };
                it.operands.clearRetainingCapacity();
                continue;
            }
            const o = p.objectFrom(t, 0) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    it.operands.clearRetainingCapacity();
                    continue;
                },
            };
            if (it.operands.items.len < 64) try it.operands.append(it.a, o);
        }
        // Whatever the stream left saved is restored.
        while (it.saved.items.len > floor) try it.restore(floor);
    }

    fn operator(it: *Interp, op: Op, p: *syntax.Parser, res: Dict, floor: usize) IErr!void {
        const gs = &it.gs;
        switch (op) {
            .m, .l, .c, .v, .y, .h, .re => if (it.segs.items.len + 5 > it.limits.max_segments) return,
            else => {},
        }
        switch (op) {
            .q => _ = try it.save(),
            .Q => try it.restore(floor),
            .cm => if (it.nums(6)) |v| {
                gs.ctm = (Transform{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] }).then(gs.ctm);
            },
            .w => if (it.nums(1)) |v| {
                gs.line.width = @abs(v[0]);
            },
            .J => if (it.nums(1)) |v| {
                gs.line.cap = capOf(v[0]);
            },
            .j => if (it.nums(1)) |v| {
                gs.line.join = joinOf(v[0]);
            },
            .M => if (it.nums(1)) |v| {
                gs.line.miter_limit = v[0];
            },
            .d => {
                const o = it.operands.items;
                if (o.len >= 2 and o[o.len - 2] == .array) try it.setDash(o[o.len - 2].array, o[o.len - 1].number() orelse 0);
            },
            .ri, .i => {},
            .gs => if (it.name()) |n| try it.extGState(res, n),
            .m => if (it.nums(2)) |v| {
                const pt: Point = .{ .x = v[0], .y = v[1] };
                try it.segs.append(it.a, .{ .move = pt });
                it.start = pt;
                it.cur = pt;
            },
            .l => if (it.nums(2)) |v| {
                const pt: Point = .{ .x = v[0], .y = v[1] };
                try it.segs.append(it.a, if (it.cur == null) .{ .move = pt } else .{ .line = pt });
                if (it.cur == null) it.start = pt;
                it.cur = pt;
            },
            .c, .v, .y => {
                const n: usize = if (op == .c) 6 else 4;
                const o = it.operands.items;
                if (o.len < n) return;
                const v = if (op == .c) it.nums(6) orelse return else blk: {
                    const w = it.nums(4) orelse return;
                    break :blk [6]f32{ w[0], w[1], w[2], w[3], 0, 0 };
                };
                const cur = it.cur orelse return;
                const c1: Point, const c2: Point, const to: Point = switch (op) {
                    .c => .{ .{ .x = v[0], .y = v[1] }, .{ .x = v[2], .y = v[3] }, .{ .x = v[4], .y = v[5] } },
                    .v => .{ cur, .{ .x = v[0], .y = v[1] }, .{ .x = v[2], .y = v[3] } },
                    else => .{ .{ .x = v[0], .y = v[1] }, .{ .x = v[2], .y = v[3] }, .{ .x = v[2], .y = v[3] } },
                };
                try it.segs.append(it.a, .{ .cubic = .{ .c1 = c1, .c2 = c2, .to = to } });
                it.cur = to;
            },
            .h => if (it.cur != null) {
                try it.segs.append(it.a, .close);
                it.cur = it.start;
            },
            .re => if (it.nums(4)) |v| {
                const x = v[0];
                const y = v[1];
                try it.segs.appendSlice(it.a, &.{ .{ .move = .{ .x = x, .y = y } }, .{ .line = .{ .x = x + v[2], .y = y } }, .{ .line = .{ .x = x + v[2], .y = y + v[3] } }, .{ .line = .{ .x = x, .y = y + v[3] } }, .close });
                it.start = .{ .x = x, .y = y };
                it.cur = it.start;
            },
            .S => try it.paint(null, true),
            .s => {
                if (it.cur != null) try it.segs.append(it.a, .close);
                try it.paint(null, true);
            },
            .f, .F => try it.paint(.non_zero, false),
            .@"f*" => try it.paint(.even_odd, false),
            .B => try it.paint(.non_zero, true),
            .@"B*" => try it.paint(.even_odd, true),
            .b, .@"b*" => {
                if (it.cur != null) try it.segs.append(it.a, .close);
                try it.paint(if (op == .b) .non_zero else .even_odd, true);
            },
            .n => try it.paint(null, false),
            .W => it.clip_rule = .non_zero,
            .@"W*" => it.clip_rule = .even_odd,
            .CS, .cs => if (it.name()) |n| {
                const ink = if (op == .CS) &gs.stroke else &gs.fill;
                const sp = try colorspace.parse(it.file, it.a, .{ .name = n }, res) orelse return;
                ink.space = sp;
                sp.initial(&ink.comps);
                ink.pattern = null;
            },
            .SC, .SCN => try it.setColor(&gs.stroke, res),
            .sc, .scn => try it.setColor(&gs.fill, res),
            .G, .g, .RG, .rg, .K, .k => {
                const stroke = op == .G or op == .RG or op == .K;
                const space: colorspace.Space = switch (op) {
                    .G, .g => .gray,
                    .RG, .rg => .rgb,
                    else => .cmyk,
                };
                const n = space.components();
                const o = it.operands.items;
                if (o.len < n) return;
                const ink = if (stroke) &gs.stroke else &gs.fill;
                var comps: [colorspace.max_components]f32 = @splat(0);
                for (0..n) |k| {
                    const v = o[o.len - n + k].number() orelse return;
                    comps[k] = if (std.math.isFinite(v)) @floatCast(v) else 0;
                }
                ink.space = space;
                ink.comps = comps;
                ink.pattern = null;
            },
            .BT => {
                it.tm = .identity;
                it.tlm = .identity;
            },
            .ET => {},
            .Tc => if (it.nums(1)) |v| {
                gs.text.tc = v[0];
            },
            .Tw => if (it.nums(1)) |v| {
                gs.text.tw = v[0];
            },
            .Tz => if (it.nums(1)) |v| {
                gs.text.th = v[0] / 100;
            },
            .TL => if (it.nums(1)) |v| {
                gs.text.tl = v[0];
            },
            .Tr => if (it.nums(1)) |v| {
                gs.text.mode = @intFromFloat(std.math.clamp(@round(v[0]), 0, 7));
            },
            .Ts => if (it.nums(1)) |v| {
                gs.text.rise = v[0];
            },
            .Tf => {
                const o = it.operands.items;
                if (o.len < 2 or o[o.len - 2] != .name) return;
                const size = o[o.len - 1].number() orelse return;
                if (!std.math.isFinite(size)) return;
                try it.setFont(res, o[o.len - 2].name, @floatCast(size));
            },
            .Td => if (it.nums(2)) |v| it.nextLine(v[0], v[1]),
            .TD => if (it.nums(2)) |v| {
                gs.text.tl = -v[1];
                it.nextLine(v[0], v[1]);
            },
            .Tm => if (it.nums(6)) |v| {
                it.tlm = .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
                it.tm = it.tlm;
            },
            .@"T*" => it.nextLine(0, -gs.text.tl),
            .Tj => {
                const o = it.operands.items;
                if (o.len > 0 and o[o.len - 1] == .string) try it.showSpan(o[o.len - 1 ..]);
            },
            .TJ => {
                const o = it.operands.items;
                if (o.len > 0 and o[o.len - 1] == .array) try it.showSpan(o[o.len - 1].array);
            },
            .@"'" => {
                const o = it.operands.items;
                if (o.len == 0 or o[o.len - 1] != .string) return;
                it.nextLine(0, -gs.text.tl);
                try it.showSpan(o[o.len - 1 ..]);
            },
            .@"\"" => {
                const o = it.operands.items;
                if (o.len < 3 or o[o.len - 1] != .string) return;
                const v = it.nums(3) orelse [3]f32{ 0, 0, 0 };
                _ = v;
                const aw = o[o.len - 3].number() orelse return;
                const ac = o[o.len - 2].number() orelse return;
                gs.text.tw = @floatCast(aw);
                gs.text.tc = @floatCast(ac);
                it.nextLine(0, -gs.text.tl);
                try it.showSpan(o[o.len - 1 ..]);
            },
            .Do => if (it.name()) |n| try it.xobject(res, n),
            .BI => try it.inlineImage(p, res),
            .sh => if (it.name()) |n| {
                const so = try it.resource(res, "Shading", n) orelse return;
                const sp = try it.shading(res, so) orelse return;
                var paint_v = sp;
                const alpha: u8 = @intFromFloat(@round(std.math.clamp(gs.fill.alpha, 0, 1) * 255));
                switch (paint_v) {
                    .solid => |*c| c.a = alpha,
                    .linear => |*l| l.gradient.stops = try withAlpha(it.a, l.gradient.stops, alpha),
                    .radial => |*r| r.gradient.stops = try withAlpha(it.a, r.gradient.stops, alpha),
                    .conic => |*r| r.gradient.stops = try withAlpha(it.a, r.gradient.stops, alpha),
                }
                // The shading covers what is clipped: a big rectangle, or its BBox.
                const sd = try it.file.dictOf(so) orelse return;
                const bb = try it.file.rect(sd.get("BBox")) orelse [4]f64{ -1e5, -1e5, 1e5, 1e5 };
                const r = [4]f32{ @floatCast(bb[0]), @floatCast(bb[1]), @floatCast(bb[2]), @floatCast(bb[3]) };
                const segs = try it.a.dupe(path.Segment, &.{ .{ .move = .{ .x = r[0], .y = r[1] } }, .{ .line = .{ .x = r[2], .y = r[1] } }, .{ .line = .{ .x = r[2], .y = r[3] } }, .{ .line = .{ .x = r[0], .y = r[3] } }, .close });
                try it.add(.{ .shape = .{ .segments = segs, .paint = paint_v, .transform = gs.ctm } });
            },
        }
    }
};

/// A blend mode: a name, or an array of names of which the first known
/// one counts (11.6.3); unknown ones are Normal.
fn blendOf(file: *File, o: Object) IErr!DrawList.Blend {
    const v = try file.resolve(o);
    const names: []const Object = switch (v) {
        .name => &.{v},
        .array => |arr| arr,
        else => return .normal,
    };
    for (names) |x| {
        const n = try file.resolve(x);
        if (n != .name) continue;
        const pdf_names = [_]struct { []const u8, DrawList.Blend }{
            .{ "Normal", .normal },         .{ "Compatible", .normal },    .{ "Multiply", .multiply },     .{ "Screen", .screen },
            .{ "Overlay", .overlay },       .{ "Darken", .darken },        .{ "Lighten", .lighten },       .{ "ColorDodge", .color_dodge },
            .{ "ColorBurn", .color_burn },  .{ "HardLight", .hard_light }, .{ "SoftLight", .soft_light },  .{ "Difference", .difference },
            .{ "Exclusion", .exclusion },   .{ "Hue", .hue },              .{ "Saturation", .saturation }, .{ "Color", .color },
            .{ "Luminosity", .luminosity },
        };
        for (pdf_names) |pn| if (std.mem.eql(u8, pn[0], n.name)) return pn[1];
    }
    return .normal;
}

fn isTransparencyGroup(file: *File, d: Dict) IErr!bool {
    const g = try file.dictOf(d.get("Group")) orelse return false;
    const s = try file.resolve(g.get("S") orelse .null);
    return s == .name and std.mem.eql(u8, s.name, "Transparency");
}

fn withAlpha(a: std.mem.Allocator, stops: []const path.Stop, alpha: u8) Error![]const path.Stop {
    if (alpha == 255) return stops;
    const out = try a.dupe(path.Stop, stops);
    for (out) |*s| s.color.a = @intCast(@as(u16, s.color.a) * alpha / 255);
    return out;
}

fn capOf(v: f32) path.Cap {
    return switch (@as(i32, @intFromFloat(std.math.clamp(v, 0, 2)))) {
        1 => .round,
        2 => .square,
        else => .butt,
    };
}

fn joinOf(v: f32) path.Join {
    return switch (@as(i32, @intFromFloat(std.math.clamp(v, 0, 2)))) {
        1 => .round,
        2 => .bevel,
        else => .miter,
    };
}

fn bounds(pts: []const Point) Box {
    if (pts.len == 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    var x0 = pts[0].x;
    var y0 = pts[0].y;
    var x1 = x0;
    var y1 = y0;
    for (pts[1..]) |p| {
        x0 = @min(x0, p.x);
        y0 = @min(y0, p.y);
        x1 = @max(x1, p.x);
        y1 = @max(y1, p.y);
    }
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// A matrix array as a transform; null if it isn't one.
pub fn matrixOf(file: *File, o: ?Object) File.Error!?Transform {
    const arr = try file.resolve(o orelse return null);
    if (arr != .array or arr.array.len != 6) return null;
    var v: [6]f32 = undefined;
    for (&v, arr.array) |*x, e| {
        const n = (try file.resolve(e)).number() orelse return null;
        if (!std.math.isFinite(n) or @abs(n) > 1e15) return null;
        x.* = @floatCast(n);
    }
    return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
}

/// Runs `content` with `resources`, starting from `ctm` (page space to
/// what the caller draws in, usually identity), adding to `out`. What it
/// makes is allocated with `a` (an arena: freed all at once); fonts and
/// outlines go in `cache`, in the file's arena.
pub fn run(file: *File, cache: *Cache, a: std.mem.Allocator, resources: Dict, content: []const u8, ctm: Transform, out: *Output, limits: Limits) Error!void {
    return runWith(file, cache, a, resources, content, &.{}, ctm, out, limits);
}

/// A form drawn after the content: an annotation's appearance, `ctm`
/// mapping it onto the page (12.5.5).
pub const Form = struct { stream: syntax.Stream, ctm: Transform };

/// `run`, then `forms` over what it drew, each from the initial graphics
/// state but its CTM, all within the same limits.
pub fn runWith(file: *File, cache: *Cache, a: std.mem.Allocator, resources: Dict, content: []const u8, forms: []const Form, ctm: Transform, out: *Output, limits: Limits) Error!void {
    var it: Interp = .{ .file = file, .cache = cache, .a = a, .out = out, .limits = limits, .gs = .{ .ctm = ctm }, .base = ctm };
    it.exec(content, resources) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
    it.closeTo(0) catch return error.OutOfMemory;
    for (forms) |form| {
        it.saved.clearRetainingCapacity();
        it.gs = .{ .ctm = form.ctm.then(ctm) };
        _ = it.drawForm(form.stream, null, resources) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => false,
        };
        it.closeTo(0) catch return error.OutOfMemory;
    }
}

/// Runs `content` with object 2 as its resources (object 1 a catalog).
fn testRun(arena: *std.heap.ArenaAllocator, content: []const u8, objects: []const []const u8) !Output {
    const a = arena.allocator();
    const all = try std.mem.concat(a, []const u8, &.{ &.{"<< /Type /Catalog /Pages 99 0 R >>"}, objects });
    const file = try a.create(File);
    file.* = try File.open(a, try test_pdf.build(a, .{ .objects = all }), .{});
    const res = try file.dictOf(.{ .ref = .{ .num = 2, .gen = 0 } }) orelse Dict{};
    var out: Output = .{};
    const cache = try a.create(Cache);
    cache.* = .{};
    try run(file, cache, a, res, content, .identity, &out, .{});
    return out;
}

fn tags(out: Output, buf: []std.meta.Tag(Item)) []std.meta.Tag(Item) {
    for (out.items.items, 0..) |it, i| buf[i] = it;
    return buf[0..out.items.items.len];
}

fn expectTags(want: []const std.meta.Tag(Item), out: Output) !void {
    var buf: [64]std.meta.Tag(Item) = undefined;
    try testing.expectEqualSlices(std.meta.Tag(Item), want, tags(out, &buf));
}

test "paths: filled and stroked, with the graphics state's colors and line style" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "1 0 0 rg 2 w 1 J 1 j [3 1] 0.5 d 10 20 m 30 40 l S 5 5 10 10 re f* 0 0 m 1 1 l h B", &.{"<< >>"});
    try expectTags(&.{ .shape, .shape, .shape, .shape }, out);
    const line = out.items.items[0].shape;
    try testing.expectEqual(2, line.stroke.?.width);
    try testing.expectEqual(.round, line.stroke.?.cap);
    try testing.expectEqual(.round, line.stroke.?.join);
    try testing.expectEqualSlices(f32, &.{ 3, 1 }, line.stroke.?.dashes);
    try testing.expectEqual(0.5, line.stroke.?.dash_offset);
    try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 0 }, line.paint.solid);
    try testing.expectEqual(2, line.segments.len);
    const rect = out.items.items[1].shape;
    try testing.expectEqual(null, rect.stroke);
    try testing.expectEqual(.even_odd, rect.rule);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0 }, rect.paint.solid);
    try testing.expectEqual(5, rect.segments.len); // m l l l h
    // B: filled, then stroked.
    try testing.expectEqual(null, out.items.items[2].shape.stroke);
    try testing.expect(out.items.items[3].shape.stroke != null);
}

test "cm and q/Q: the transform, saved and restored; colors by every operator" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "q 2 0 0 2 10 10 cm 0 0 0 1 k 0 0 1 1 re f Q 0.5 g 0 0 1 1 re f Q Q 1 0 0 RG 0 0 m 1 0 l S", &.{"<< >>"});
    try expectTags(&.{ .shape, .shape, .shape }, out);
    try testing.expectEqual(Transform{ .a = 2, .d = 2, .e = 10, .f = 10 }, out.items.items[0].shape.transform);
    try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 0 }, out.items.items[0].shape.paint.solid);
    try testing.expectEqual(Transform.identity, out.items.items[1].shape.transform);
    try testing.expectEqual(Color{ .r = 128, .g = 128, .b = 128 }, out.items.items[1].shape.paint.solid);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0 }, out.items.items[2].shape.paint.solid);
}

test "clipping: a rectangle clip, or a group through the clip path, ended by Q" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "q 10 20 30 40 re W n 0 0 100 100 re f Q q 0 0 m 10 0 l 0 10 l h W* n 0 0 5 5 re f Q q 1 0 1 1 0 0 cm 0 0 1 1 re W n 0 0 5 5 re f", &.{"<< >>"});
    try expectTags(&.{ .clip, .shape, .end_clip, .group, .shape, .end_group, .group, .shape, .end_group }, out);
    try testing.expectEqual(Box{ .x = 10, .y = 20, .w = 30, .h = 40 }, out.items.items[0].clip);
    const g = out.items.items[3].group;
    try testing.expectEqual(.even_odd, g.clip.?.rule);
    try testing.expectEqual(Box{ .x = 0, .y = 0, .w = 10, .h = 10 }, g.box);
    // Sheared: a group, its box around the slanted square.
    try testing.expectEqual(Box{ .x = 0, .y = 0, .w = 2, .h = 1 }, out.items.items[6].group.box);
    // Turned a quarter: still a rectangle on the page.
    const turned = try testRun(&arena, "0 1 -1 0 0 0 cm 0 0 1 1 re W n", &.{"<< >>"});
    try testing.expectEqual(Box{ .x = -1, .y = 0, .w = 1, .h = 1 }, turned.items.items[0].clip);
}

test "text: glyphs placed along the line, spacing, TJ adjustments, render modes, spans" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const objects = [_][]const u8{
        "<< /Font << /F1 3 0 R >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 65 /LastChar 66 /Widths [600 700] >>",
    };
    const out = try testRun(&arena, "BT /F1 10 Tf 100 200 Td (AB) Tj 2 Tc [(A) -1000 (B)] TJ 3 Tr (A) Tj ET", &objects);
    try expectTags(&.{ .shape, .shape, .shape, .shape }, out);
    const t0 = out.items.items[0].shape.transform;
    try testing.expectEqual(Transform{ .a = 10, .d = 10, .e = 100, .f = 200 }, t0);
    try testing.expectEqual(106, out.items.items[1].shape.transform.e); // A is 0.6 em
    // After "AB" (13): A at 113, then 2 of spacing and 10 of adjustment.
    try testing.expectEqual(113, out.items.items[2].shape.transform.e);
    try testing.expectEqual(113 + 6 + 2 + 10, out.items.items[3].shape.transform.e);
    const spans = out.spans.items;
    try testing.expectEqual(3, spans.len); // Tr 3 draws nothing but is text
    try testing.expectEqualStrings("AB", spans[0].text);
    try testing.expectEqual(100, spans[0].x);
    try testing.expectEqual(200, spans[0].y);
    try testing.expectEqual(10, spans[0].size);
    try testing.expectEqual(13, spans[0].width);
    try testing.expectEqualStrings("A B", spans[1].text); // a big gap reads as a space
}

test "#904: carets: each byte's place along the baseline, a TJ gap's space over it, a ligature's advance split, the baseline's direction" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const objects = [_][]const u8{
        "<< /Font << /F1 3 0 R /F2 4 0 R >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 65 /LastChar 66 /Widths [600 700] >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /Differences [65 /fi] >> /FirstChar 65 /LastChar 65 /Widths [800] >>",
    };
    const out = try testRun(&arena, "BT /F1 10 Tf 100 200 Td (AB) Tj 2 Tc [(A) -1000 (B)] TJ 0 Tc /F2 10 Tf (A) Tj ET " ++
        "q 0 1 -1 0 0 0 cm BT /F1 10 Tf (AB) Tj ET Q", &objects);
    const spans = out.spans.items;
    try testing.expectEqual(4, spans.len);
    try testing.expectEqualSlices(f32, &.{ 0, 6, 13 }, spans[0].carets);
    try testing.expectEqual(content_point(1, 0), spans[0].dir);
    // A (6 and 2 of spacing), the gap's space (10), B (7 and 2).
    try testing.expectEqualStrings("A B", spans[1].text);
    try testing.expectEqualSlices(f32, &.{ 0, 8, 18, 27 }, spans[1].carets);
    // One glyph, two letters: its 8 split between them.
    try testing.expectEqualStrings("fi", spans[2].text);
    try testing.expectEqualSlices(f32, &.{ 0, 4, 8 }, spans[2].carets);
    // Turned a quarter: up the page.
    try testing.expectEqualSlices(f32, &.{ 0, 6, 13 }, spans[3].carets);
    const d = spans[3].dir;
    try testing.expect(@abs(d.x) < 1e-6 and @abs(d.y - 1) < 1e-6);
}

test "#904: past max_text a page's spans keep no more text, checked as it's kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const objects = [_][]const u8{
        "<< /Font << /F1 3 0 R >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 65 /LastChar 66 /Widths [600 700] >>",
    };
    const out = try testRunWith(&arena, "BT /F1 10 Tf (AB) Tj (AB) Tj (A) Tj ET", &objects, .{ .max_text = 3 });
    const spans = out.spans.items;
    try testing.expectEqualStrings("AB", spans[0].text);
    try testing.expectEqualStrings("A", spans[1].text);
    try testing.expectEqual(2, spans[1].carets.len);
    try testing.expectEqualStrings("", spans[2].text);
    try testing.expectEqual(1, spans[2].carets.len);
}

test "review of #904: a glyph's advance splits by characters, a character's later bytes at its start" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const objects = [_][]const u8{
        "<< /Font << /F1 3 0 R >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /FirstChar 233 /LastChar 233 /Widths [500] >>",
    };
    const out = try testRun(&arena, "BT /F1 10 Tf (\\351) Tj ET", &objects);
    try testing.expectEqualStrings("\xc3\xa9", out.spans.items[0].text);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 5 }, out.spans.items[0].carets);
}

fn content_point(x: f32, y: f32) Point {
    return .{ .x = x, .y = y };
}

test "text in a fallback font: faux bold strokes, ligatures drawn and read as letters" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const objects = [_][]const u8{
        "<< /Font << /F1 3 0 R >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding << /Differences [65 /fi] >> >>",
    };
    const out = try testRun(&arena, "BT /F1 10 Tf (A) Tj ET", &objects);
    // f and i, each filled then stroked.
    try expectTags(&.{ .shape, .shape, .shape, .shape }, out);
    try testing.expect(out.items.items[0].shape.stroke == null);
    try testing.expect(out.items.items[1].shape.stroke != null);
    try testing.expect(out.items.items[2].shape.transform.e > 0); // i after f
    try testing.expectEqualStrings("fi", out.spans.items[0].text);
}

fn testRunWith(arena: *std.heap.ArenaAllocator, content: []const u8, objects: []const []const u8, limits: Limits) !Output {
    const a = arena.allocator();
    const all = try std.mem.concat(a, []const u8, &.{ &.{"<< /Type /Catalog /Pages 99 0 R >>"}, objects });
    const file = try a.create(File);
    file.* = try File.open(a, try test_pdf.build(a, .{ .objects = all }), .{});
    const res = try file.dictOf(.{ .ref = .{ .num = 2, .gen = 0 } }) orelse Dict{};
    var out: Output = .{};
    const cache = try a.create(Cache);
    cache.* = .{};
    try run(file, cache, a, res, content, .identity, &out, limits);
    return out;
}

test "limits: clips stay balanced when items run out; segments and glyphs capped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRunWith(&arena, "0 0 1 1 re f 0 0 1 1 re f q 0 0 5 5 re W n 0 0 1 1 re f Q", &.{"<< >>"}, .{ .max_items = 2 });
    var open: i32 = 0;
    for (out.items.items) |x| switch (x) {
        .clip, .group => open += 1,
        .end_clip, .end_group => open -= 1,
        else => {},
    };
    try testing.expectEqual(0, open);
    const segs = try testRunWith(&arena, "0 0 1 1 re 0 0 1 1 re 0 0 1 1 re f", &.{"<< >>"}, .{ .max_segments = 10 });
    try testing.expect(segs.items.items[0].shape.segments.len <= 10);
    const glyphs = try testRunWith(&arena, "BT /F1 10 Tf (AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA) Tj ET", &.{
        "<< /Font << /F1 3 0 R >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    }, .{ .max_ops = 20 });
    try testing.expect(glyphs.items.items.len < 20);
}

test "an inline image with a dictionary it can't read is still skipped to EI" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var keys: std.ArrayList(u8) = .empty;
    for (0..40) |k| try keys.print(arena.allocator(), "/K{d} 1 ", .{k});
    const c = try std.fmt.allocPrint(arena.allocator(), "BI {s} ID 0 0 9 9 re f EI 0 0 1 1 re f", .{keys.items});
    const out = try testRun(&arena, c, &.{"<< >>"});
    try expectTags(&.{.shape}, out);
}

test "text positioning: TL, T*, ', \", Tm, Tz and Ts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const objects = [_][]const u8{
        "<< /Font << /F1 3 0 R >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 32 /LastChar 65 /Widths [250 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 600] >>",
    };
    const out = try testRun(&arena, "BT /F1 10 Tf 12 TL 1 0 0 1 50 100 Tm (A) ' 5 3 (A A) \" 50 Tz 4 Ts T* (A) Tj ET", &objects);
    const it = out.items.items;
    try testing.expectEqual(88, it[0].shape.transform.f); // ' moved down a line first
    try testing.expectEqual(76, it[1].shape.transform.f);
    // " set Tw 5 and Tc 3: A, then space + 5 + 3, then A.
    try testing.expectEqual(50 + 6 + 3 + 2.5 + 5 + 3, it[2].shape.transform.e);
    try testing.expectEqual(5, it[3].shape.transform.a); // Tz 50
    try testing.expectEqual(64 + 4, it[3].shape.transform.f); // T*, then the rise
}

test "#451: ExtGState's BM blends each object painted, in a group of its own; Q puts Normal back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "q /M gs 0 0 10 10 re f Q 0 0 1 1 re f q /A gs 0 0 1 1 re f Q", &.{"<< /ExtGState << /M << /BM /Multiply >> /A << /BM [/Nonsense /Screen] >> >> >>"});
    try expectTags(&.{ .group, .shape, .end_group, .shape, .group, .shape, .end_group }, out);
    const g = out.items.items[0].group;
    try testing.expectEqual(DrawList.Blend.multiply, g.blend);
    try testing.expectEqual(DrawList.Mask.none, g.mask);
    // The group is around the shape, a pixel out.
    try testing.expect(g.box.x <= 0 and g.box.x >= -2 and g.box.w >= 10 and g.box.w <= 14);
    try testing.expectEqual(DrawList.Blend.screen, out.items.items[4].group.blend);
}

test "an image faded and blended: one group with both, blending with the page, not with a faded layer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "q /M gs BI /W 1 /H 1 /CS /RGB /BPC 8 ID \xff\x00\x00 EI Q", &.{"<< /ExtGState << /M << /BM /Multiply /ca 0.5 >> >> >>"});
    try expectTags(&.{ .group, .image, .end_group }, out);
    const g = out.items.items[0].group;
    try testing.expectEqual(DrawList.Blend.multiply, g.blend);
    try testing.expectEqual(128, g.opacity);
}

test "#451: a soft mask: its form drawn once in the CTM of gs, under every object it masks; None ends it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "2 0 0 2 0 0 cm /S gs 0 0 5 5 re f 1 1 2 2 re f /N gs 0 0 1 1 re f", &.{
        "<< /ExtGState << /S << /SMask << /S /Luminosity /G 3 0 R /BC [0.5] >> >> /N << /SMask /None >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 5 5] /Group << /S /Transparency >> /Length 23 >>\nstream\n1 g 0 0 2 5 re f\nendstream",
    });
    // Each masked object: group, backdrop, the form's clip and square, end_mask, the object.
    try expectTags(&.{ .group, .shape, .clip, .shape, .end_clip, .end_mask, .shape, .end_group, .group, .shape, .clip, .shape, .end_clip, .end_mask, .shape, .end_group, .shape }, out);
    const g = out.items.items[0].group;
    try testing.expectEqual(DrawList.Mask.luminance, g.mask);
    // The backdrop: gray 0.5 over the object's box.
    try testing.expectEqual(Color{ .r = 128, .g = 128, .b = 128, .a = 255 }, out.items.items[1].shape.paint.solid);
    // The mask's square in the CTM gs had: twice its size.
    const sq = out.items.items[3].shape;
    try testing.expectEqual(@as(f32, 2), sq.transform.a);
    try testing.expectEqual(Color{ .r = 255, .g = 255, .b = 255, .a = 255 }, sq.paint.solid);
}

test "a soft mask set between a path and its paint leaves the path to be painted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "0 0 10 10 re /S gs f", &.{
        "<< /ExtGState << /S << /SMask << /S /Luminosity /G 3 0 R >> >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 5 5] /Group << /S /Transparency >> /Length 23 >>\nstream\n1 g 0 0 2 5 re f\nendstream",
    });
    // Masked: the group, the mask's clip and square, end_mask, then the rectangle.
    try expectTags(&.{ .group, .clip, .shape, .end_clip, .end_mask, .shape, .end_group }, out);
}

test "#451: an alpha soft mask, and a transparency group put down through the mask and blend as a whole" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "/S gs /X Do", &.{
        "<< /ExtGState << /S << /BM /Darken /SMask << /S /Alpha /G 3 0 R >> >> >> /XObject << /X 4 0 R >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 5 5] /Length 12 >>\nstream\n0 0 2 5 re f\nendstream",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 5 5] /Group << /S /Transparency >> /Length 25 >>\nstream\n0 0 5 5 re f 1 1 1 1 re f\nendstream",
    });
    // One group for the form: its clip, the mask, then both shapes plain.
    try expectTags(&.{ .clip, .group, .clip, .shape, .end_clip, .end_mask, .shape, .shape, .end_group, .end_clip }, out);
    const g = out.items.items[1].group;
    try testing.expectEqual(DrawList.Mask.alpha, g.mask);
    try testing.expectEqual(DrawList.Blend.darken, g.blend);
}

test "#451: a soft mask too deep to nest within the renderer's groups draws unmasked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRunWith(&arena, "/S gs 0 0 1 1 re f", &.{
        "<< /ExtGState << /S << /SMask << /S /Luminosity /G 3 0 R >> >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 5 5] /Length 12 >>\nstream\n0 0 2 5 re f\nendstream",
    }, .{ .max_clips = 1 });
    try expectTags(&.{.shape}, out);
}

test "an image faded under a soft mask too deep to nest keeps its opacity" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRunWith(&arena, "/S gs BI /W 1 /H 1 /CS /RGB /BPC 8 ID \xff\x00\x00 EI", &.{
        "<< /ExtGState << /S << /ca 0.5 /SMask << /S /Luminosity /G 3 0 R >> >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 5 5] /Length 12 >>\nstream\n0 0 2 5 re f\nendstream",
    }, .{ .max_clips = 1 });
    try expectTags(&.{ .group, .image, .end_group }, out);
    const g = out.items.items[0].group;
    try testing.expectEqual(128, g.opacity);
    try testing.expectEqual(DrawList.Mask.none, g.mask);
}

test "a soft mask whose form is past the scan budget isn't installed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The page's 19 bytes fit; the form's 12 more don't.
    const out = try testRunWith(&arena, "/S gs 0 0 1 1 re f", &.{
        "<< /ExtGState << /S << /SMask << /S /Luminosity /G 3 0 R >> >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 5 5] /Length 12 >>\nstream\n0 0 2 5 re f\nendstream",
    }, .{ .max_scan = 20 });
    try expectTags(&.{.shape}, out);
}

test "a soft mask whose form can't run (forms nested too deep) isn't installed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRunWith(&arena, "/S gs 0 0 1 1 re f", &.{
        "<< /ExtGState << /S << /SMask << /S /Luminosity /G 3 0 R >> >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 5 5] /Length 12 >>\nstream\n0 0 2 5 re f\nendstream",
    }, .{ .max_forms = 0 });
    try expectTags(&.{.shape}, out);
}

test "ExtGState: alpha and line width" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "/GS0 gs 0 0 1 1 re f 0 0 m 1 1 l S", &.{"<< /ExtGState << /GS0 << /ca 0.5 /CA 0.25 /LW 3 >> >> >>"});
    try testing.expectEqual(128, out.items.items[0].shape.paint.solid.a);
    try testing.expectEqual(64, out.items.items[1].shape.paint.solid.a);
    try testing.expectEqual(3, out.items.items[1].shape.stroke.?.width);
}

test "XObjects: a form inside its matrix and box, an image, an inline image; forms that loop stop" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const objects = [_][]const u8{
        "<< /XObject << /Fm0 3 0 R /Im0 4 0 R /Loop 5 0 R >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 10 10] /Matrix [1 0 0 1 5 5] /Length 14 >>\nstream\n0 0 1 1 re f\nendstream",
        "<< /Type /XObject /Subtype /Image /Width 1 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length 3 >>\nstream\n\x00\x00\xff\nendstream",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 1 1] /Resources 2 0 R /Length 9 >>\nstream\n/Loop Do\nendstream",
    };
    const out = try testRun(&arena, "/Fm0 Do q 20 0 0 10 1 2 cm /Im0 Do Q BI /W 1 /H 1 /CS /RGB /BPC 8 ID \xff\x00\x00 EI /Loop Do", &objects);
    var n_clips: usize = 0;
    for (out.items.items[5..]) |it| n_clips += @intFromBool(it == .clip);
    try testing.expectEqual(out.items.items.len - 5, 2 * n_clips); // only clips and their ends
    var first: Output = .{};
    try first.items.appendSlice(arena.allocator(), out.items.items[0..5]);
    try expectTags(&.{ .clip, .shape, .end_clip, .image, .image }, first);
    try testing.expectEqual(Box{ .x = 5, .y = 5, .w = 10, .h = 10 }, out.items.items[0].clip);
    try testing.expectEqual(Transform{ .e = 5, .f = 5 }, out.items.items[1].shape.transform);
    const img = out.items.items[3].image;
    try testing.expectEqual(Transform{ .a = 20, .d = 10, .e = 1, .f = 2 }, img.transform);
    try testing.expectEqualSlices(u32, &.{0xff0000ff}, img.pixels);
    try testing.expectEqualSlices(u32, &.{0xffff0000}, out.items.items[4].image.pixels);
}

test "a transparency group form takes the alpha as a whole; Type 3 glyphs run their procedures" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const objects = [_][]const u8{
        "<< /XObject << /X 3 0 R >> /ExtGState << /Half << /ca 0.5 >> /Full << /ca 1 >> >> /Font << /T3 4 0 R >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 10 10] /Group << /S /Transparency >> /Length 19 >>\nstream\n0 0 10 10 re f\nendstream",
        "<< /Type /Font /Subtype /Type3 /FontMatrix [0.001 0 0 0.001 0 0] /FontBBox [0 0 1000 1000] /CharProcs << /box 5 0 R >> /Encoding << /Differences [65 /box] >> /FirstChar 65 /LastChar 65 /Widths [1000] >>",
        "<< /Length 30 >>\nstream\n1000 0 0 0 1000 1000 d1 0 0 1000 1000 re f\nendstream",
    };
    const out = try testRun(&arena, "/Half gs /X Do /Full gs BT /T3 10 Tf 5 5 Td (AA) Tj ET", &objects);
    try expectTags(&.{ .clip, .group, .shape, .end_group, .end_clip, .shape, .shape }, out);
    try testing.expectEqual(128, out.items.items[1].group.opacity);
    try testing.expectEqual(255, out.items.items[2].shape.paint.solid.a); // not twice
    const t = out.items.items[5].shape.transform;
    try testing.expectApproxEqAbs(0.01, t.a, 1e-6);
    try testing.expectApproxEqAbs(0.01, t.d, 1e-6);
    try testing.expectEqual(path.Point{ .x = 5, .y = 5 }, t.apply(.{ .x = 0, .y = 0 }));
    try testing.expectApproxEqAbs(15, out.items.items[6].shape.transform.e, 1e-4); // a 1000 wide glyph
}

test "shadings: sh and shading patterns as gradients" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const objects = [_][]const u8{
        "<< /Shading << /Sh0 3 0 R >> /Pattern << /P0 << /PatternType 2 /Shading 3 0 R /Matrix [2 0 0 2 0 0] >> >> >>",
        "<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 10 0] /Function << /FunctionType 2 /Domain [0 1] /C0 [1 0 0] /C1 [0 0 1] /N 1 >> >>",
    };
    const out = try testRun(&arena, "q 0 0 5 5 re W n /Sh0 sh Q /Pattern cs /P0 scn 0 0 10 10 re f", &objects);
    try expectTags(&.{ .clip, .shape, .end_clip, .shape }, out);
    const lin = out.items.items[1].shape.paint.linear;
    // The line a length further each way, the shading's colors in its middle third.
    try testing.expectEqual(Point{ .x = 20, .y = 0 }, lin.to);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0 }, path.paintAt(.{ .linear = lin }, .identity, 0.01, 0));
    try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 255 }, path.paintAt(.{ .linear = lin }, .identity, 9.99, 0));
    try testing.expectEqual(Transform{ .a = 2, .d = 2 }, out.items.items[3].shape.paint.linear.gradient.transform);
}

test "named color spaces and scn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "/CS0 cs 1 scn 0 0 1 1 re f /DeviceRGB CS 0 1 0 SC 0 0 m 1 1 l S", &.{"<< /ColorSpace << /CS0 [/Separation /Spot /DeviceCMYK << /FunctionType 2 /Domain [0 1] /C0 [0 0 0 0] /C1 [1 0 0 0] /N 1 >>] >> >>"});
    try testing.expectEqual(Color{ .r = 0, .g = 255, .b = 255 }, out.items.items[0].shape.paint.solid);
    try testing.expectEqual(Color{ .r = 0, .g = 255, .b = 0 }, out.items.items[1].shape.paint.solid);
}

test "broken content: missing operands, unknown operators, unbalanced Q, deep q, limits, garbage" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "Q Q 1 rg re f 0 0 1 1 re f foo bar 5 Tf BT (x) Tj ET /Nope Do /Nope sh /Nope gs", &.{"<< >>"});
    try expectTags(&.{.shape}, out);
    var deep: std.ArrayList(u8) = .empty;
    for (0..1000) |_| try deep.appendSlice(arena.allocator(), "q 0 0 1 1 re W n ");
    const d = try testRun(&arena, deep.items, &.{"<< >>"});
    // Clips stop nesting at the cap; every one opened is closed.
    var open: usize = 0;
    for (d.items.items) |it| switch (it) {
        .clip, .group => open += 1,
        .end_clip, .end_group => open -= 1,
        else => {},
    };
    try testing.expectEqual(0, open);
    var prng: std.Random.DefaultPrng = .init(2397);
    const r = prng.random();
    const objects = [_][]const u8{
        "<< /Font << /F1 3 0 R >> /XObject << /X 4 0 R >> >>",
        "<< /Type /Font /Subtype /Type0 /Encoding /Identity-H /DescendantFonts [<< /Subtype /CIDFontType2 >>] >>",
        "<< /Subtype /Form /BBox [0 0 1 1] /Resources 2 0 R /Length 3 >>\nstream\n/X Do\nendstream",
    };
    const seed = "q 1 0 0 1 2 3 cm BT /F1 12 Tf [(ab) 3 <0001>] TJ ET 0 0 m 1 2 3 4 5 6 c 7 8 v 9 9 y h W n BI /W 2 /H 1 /BPC 1 /IM true ID \x80 EI /X Do Q";
    var work: [seed.len]u8 = undefined;
    for (0..3000) |k| {
        _ = arena.reset(.retain_capacity);
        @memcpy(&work, seed);
        for (0..1 + k % 5) |_| work[r.uintLessThan(usize, work.len)] = "qQ()<>[]/ 019.-cmTJfWnBIDE"[r.uintLessThan(usize, 27)];
        _ = testRun(&arena, work[0..r.uintLessThan(usize, work.len + 1)], &objects) catch {};
    }
}

test "review of #369: an uncolored tiling pattern for strokes takes the stroke's base space" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try testRun(&arena, "/PS CS 0 1 0 /P0 SCN 0 0 m 1 1 l S", &.{"<< /ColorSpace << /PS [/Pattern /DeviceRGB] >> /Pattern << /P0 << /PatternType 1 /PaintType 2 /TilingType 1 /BBox [0 0 1 1] /XStep 1 /YStep 1 /Length 0 >> >> >>"});
    try expectTags(&.{.shape}, out);
    try testing.expectEqual(Color{ .r = 0, .g = 255, .b = 0 }, out.items.items[0].shape.paint.solid);
}

test "review of #369: an unfiltered inline image runs to its size, whatever its samples spell" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // 16 gray samples that read " EI 0 0 1 1 re f": data, not operators.
    const out = try testRun(&arena, "BI /W 16 /H 1 /BPC 8 /CS /G ID  EI 0 0 1 1 re f EI", &.{"<< >>"});
    try expectTags(&.{.image}, out);
    try testing.expectEqual(0xff202020, out.items.items[0].image.pixels[0]); // ' '
}

test "review of #369: an axial shading leaves its ends unpainted unless it extends them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sh = "/ShadingType 2 /ColorSpace /DeviceRGB /Coords [10 0 20 0] /Function << /FunctionType 2 /Domain [0 1] /C0 [1 0 0] /C1 [0 0 1] /N 1 >>";
    const objects = [_][]const u8{
        "<< /Shading << /A 3 0 R /B 4 0 R >> >>",
        "<< " ++ sh ++ " >>",
        "<< " ++ sh ++ " /Extend [true false] >>",
    };
    const out = try testRun(&arena, "/A sh /B sh", &objects);
    const none = out.items.items[0].shape.paint;
    const start = out.items.items[1].shape.paint;
    try testing.expectEqual(0, path.paintAt(none, .identity, 5, 0).a);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0 }, path.paintAt(none, .identity, 10.01, 0));
    try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 255 }, path.paintAt(none, .identity, 19.99, 0));
    try testing.expectEqual(0, path.paintAt(none, .identity, 25, 0).a);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0 }, path.paintAt(start, .identity, -100, 0));
    try testing.expectEqual(0, path.paintAt(start, .identity, 25, 0).a);
}
