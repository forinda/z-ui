// SPDX-License-Identifier: MIT

//! SVG: a static subset of SVG 1.1/2 drawn as vector paths, sharp at any
//! size.
//!
//! Spec: SVG 2, https://www.w3.org/TR/SVG2/ (paths, shapes, painting,
//! coordinate systems, gradients, clipping); CSS Color 4 for colors.
//!
//! `parse` reads the XML (`xml.zig`) and walks it once: each shape
//! becomes a `path.Path` in the document's user space (its transform
//! the element's and its ancestors'), styled by its presentation
//! attributes and `style` declarations, inherited as CSS inherits them.
//! Group opacity and clip paths become groups (the draw list's
//! `push_group`). `Document.draw` maps the viewBox into a rectangle, as
//! preserveAspectRatio says, and adds the commands.
//!
//! Supported: svg, g, a, use, symbol, path, rect, circle, ellipse,
//! line, polyline, polygon; fill, stroke (width, caps, joins, miter
//! limit, dashes), fill-rule, opacity, fill- and stroke-opacity,
//! display, visibility, color/currentColor; linear and radial
//! gradients (units, transforms, spread, href); clipPath; transforms;
//! viewBox; `<style>` sheets with simple selectors (type, class, id);
//! var() with a fallback (the fallback is used); masks (luminance, their
//! region, `maskContentUnits`); filters of feGaussianBlur, feOffset,
//! feFlood, feDropShadow, feMerge and feComposite (over, in, out, atop,
//! xor), results by name; text and tspan (x, y, dx, dy: their first
//! values; font-size, text-anchor), shaped with the caller's fonts
//! (`Options.faces`; none, no text) and filled and stroked as shapes.
//!
//! Untrusted input: a malformed document is an error, never a crash;
//! elements, the shapes drawn (`use` can multiply them) and their
//! segments are capped.
// ponytail: no images, patterns or markers (left out). A filter with a
// primitive not listed above draws its element unfiltered; primitive
// subregions and primitiveUnits objectBoundingBox are ignored, a filter's
// lengths scaled by the drawing's mean scale. Text: font-family and
// font-weight don't pick faces (the caller's, in order), text-anchor
// moves the whole element, not each chunk, no textPath, rotate or
// textLength, and a gradient's box is its chunk's. Masks and filters on
// groups take the box of what they draw in the group's user space (exact
// under scaling and moving; a turned group's is the box around it).
// A clip path is its shapes' outlines joined into one path (by the first
// shape's clip-rule), and one on a group (not a shape) with
// objectBoundingBox units is ignored. Groups nest at most 8 deep in the
// draw list; deeper ones' opacity is folded into their shapes' colors
// and their clip paths dropped.

const std = @import("std");
const xml = @import("xml.zig");
const path = @import("../render/path.zig");
const DrawList = @import("../render/DrawList.zig");
const Color = @import("../render/color.zig").Color;
const testing = std.testing;

const Bitmap = @import("../render/Bitmap.zig");
const Rasterizer = @import("../render/Rasterizer.zig");
const GlyphCache = @import("../font/GlyphCache.zig");
const software = @import("../render/software.zig");
const golden = @import("../render/golden.zig");
const Font = @import("../font/Font.zig");
const text_measure = @import("../text/measure.zig");
const text_run = @import("../text/run.zig");

const Point = path.Point;
const Transform = path.Transform;
const Segment = path.Segment;
const Allocator = std.mem.Allocator;

/// Why a document couldn't be read.
pub const Error = error{
    /// Not well-formed XML, or not an SVG document.
    Malformed,
    /// More than `Options` allows.
    TooLarge,
} || Allocator.Error;

/// How much `parse` takes on.
pub const Options = struct {
    /// Most elements drawn, counting each time `use` draws one again.
    max_shapes: usize = 1 << 18,
    /// Most path segments in all (gradient stops count too).
    max_segments: usize = 1 << 21,
    /// Most work read again at each use: a filter's children visited, a
    /// text's bytes scanned.
    max_work: usize = 1 << 24,
    /// Most groups (layers for opacity and clip paths); past it, opacity
    /// is folded into the shapes' paint and clip paths are dropped.
    max_groups: usize = 256,
    /// The color `currentColor` starts as, before the document's own
    /// `color` properties: what a page around it would give (an icon's
    /// tint).
    color: Color = .{ .r = 0, .g = 0, .b = 0 },
    /// The fonts text is drawn in, the first that has each character
    /// (`run.shape`). None: text is left out.
    faces: []const text_measure.Face = &.{},
};

/// A rectangle in the document's user space.
pub const Box = struct { x: f32, y: f32, w: f32, h: f32 };

/// How the viewBox fits the rectangle it's drawn into
/// (preserveAspectRatio).
pub const Fit = struct {
    /// Where the scaled viewBox sits per axis: 0 at the start, 0.5 in
    /// the middle, 1 at the end. Null stretches it to fill (`none`).
    alignment: ?[2]f32 = .{ 0.5, 0.5 },
    /// Scale to cover the rectangle (cut off what overflows) instead of
    /// fitting inside it.
    slice: bool = false,
};

/// One thing to draw, in the document's user space.
pub const Item = union(enum) {
    /// A path (its transform the element's).
    shape: path.Path,
    /// The items up to the matching `end` drawn as a group: `box` around
    /// what they draw, put back through `clip` at `opacity`. With
    /// `mask`, the items up to `end_mask` draw its mask; `filter`'s
    /// lengths are in the document's user space.
    group: struct { box: Box, clip: ?path.Path, opacity: u8, mask: bool = false, filter: []const DrawList.FilterStep = &.{} },
    end_mask,
    end,
};

/// A parsed document: what to draw, in user space. Owns its memory.
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    /// What to draw, in order.
    items: []const Item,
    /// The size it asks for (its `width` and `height`, else its viewBox's).
    width: f32,
    height: f32,
    /// The part of user space shown.
    view_box: Box,
    /// How the viewBox fits a rectangle (preserveAspectRatio).
    fit: Fit,
    /// Whether a group past the budget or depth was left out: its
    /// opacity folded into each shape (overlaps show through), its clip
    /// path dropped.
    folded: bool = false,

    /// Frees the document.
    pub fn deinit(d: *Document) void {
        d.arena.deinit();
    }

    /// Maps user space into `rect` as the viewBox and fit say.
    pub fn transformFor(d: *const Document, rect: DrawList.Rect) Transform {
        return fitInto(d.view_box, d.fit, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h });
    }

    /// Adds the commands that draw the document into `rect` (pixels) to
    /// `sink`, anything with `draw(DrawList.Command) !void` (a
    /// `DrawList` through a small adapter, or a frame). The commands
    /// borrow the document's memory: keep it until they're rendered.
    /// They open at most `max_groups` (8) groups and `max_groups + 1`
    /// clips at once (the renderer allows 16 and 64, the caller's own
    /// included): call it with no more than 8 groups open.
    pub fn draw(d: *const Document, rect: DrawList.Rect, sink: anytype) !void {
        const v = d.transformFor(rect);
        try sink.draw(.{ .push_clip = rect });
        for (d.items) |it| switch (it) {
            .shape => |s| {
                var p = s;
                p.transform = s.transform.then(v);
                try sink.draw(.{ .path = p });
            },
            .group => |g| {
                var clip = g.clip;
                if (clip) |*c| c.transform = c.transform.then(v);
                // The layer covers what the group draws (v only scales and
                // moves), a pixel more each way, within `rect`; a filter's
                // is its region, no more.
                const a = v.apply(.{ .x = g.box.x, .y = g.box.y });
                const b = v.apply(.{ .x = g.box.x + g.box.w, .y = g.box.y + g.box.h });
                const pad: f32 = if (g.filter.len > 0) 0 else 1;
                const x0 = @max(rect.x, @min(a.x, b.x) - pad);
                const y0 = @max(rect.y, @min(a.y, b.y) - pad);
                const x1 = @min(rect.x + rect.w, @max(a.x, b.x) + pad);
                const y1 = @min(rect.y + rect.h, @max(a.y, b.y) + pad);
                try sink.draw(.{ .push_group = .{
                    .bounds = .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) },
                    .clip = clip,
                    .opacity = g.opacity,
                    .mask = if (g.mask) .luminance else .none,
                    .filter = g.filter,
                    .filter_scale = @sqrt(@abs(v.a * v.d - v.b * v.c)),
                } });
            },
            .end_mask => try sink.draw(.end_mask),
            .end => try sink.draw(.pop_group),
        };
        try sink.draw(.pop_clip);
    }
};

/// The transform that shows `vb` in `r` as `fit` says.
fn fitInto(vb: Box, fit: Fit, r: Box) Transform {
    if (!(vb.w > 0 and vb.h > 0)) return .translation(r.x, r.y);
    const sx = r.w / vb.w;
    const sy = r.h / vb.h;
    const al = fit.alignment orelse return .{ .a = sx, .d = sy, .e = r.x - vb.x * sx, .f = r.y - vb.y * sy };
    const s = if (fit.slice) @max(sx, sy) else @min(sx, sy);
    return .{
        .a = s,
        .d = s,
        .e = r.x + (r.w - vb.w * s) * al[0] - vb.x * s,
        .f = r.y + (r.h - vb.h * s) * al[1] - vb.y * s,
    };
}

/// Reads an SVG document. The caller frees it with `Document.deinit`.
pub fn parse(gpa: Allocator, bytes: []const u8, opts: Options) Error!Document {
    var x = xml.parse(gpa, bytes, .{ .max_depth = 128 }) catch |err| return switch (err) {
        error.Malformed => error.Malformed,
        error.TooLarge => error.TooLarge,
        error.OutOfMemory => error.OutOfMemory,
    };
    defer x.deinit();
    const root = x.root();
    if (!std.mem.eql(u8, local(root.name), "svg")) return error.Malformed;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const vb_attr = if (root.attr("viewBox")) |s| boxOf(s) else null;
    const wa = if (root.attr("width")) |s| absolute(s) else null;
    const ha = if (root.attr("height")) |s| absolute(s) else null;
    var width: f32 = 300;
    var height: f32 = 150;
    if (vb_attr) |vb| {
        width = wa orelse if (ha) |h| h * vb.w / vb.h else vb.w;
        height = ha orelse if (wa) |w| w * vb.h / vb.w else vb.h;
    } else {
        width = wa orelse 300;
        height = ha orelse 150;
    }
    if (!std.math.isFinite(width) or !std.math.isFinite(height)) {
        width = 300;
        height = 150;
    }
    const vb = vb_attr orelse Box{ .x = 0, .y = 0, .w = width, .h = height };

    var w: Walker = .{ .a = a, .x = &x, .opts = opts, .vb = vb };
    const parents = try a.alloc(u32, x.nodes.len);
    for (parents, 0..) |*p, i| p.* = @intCast(i);
    for (x.nodes, 0..) |n, i| for (n.kids) |k| {
        parents[k] = @intCast(i);
    };
    w.parents = parents;
    for (x.nodes, 0..) |n, i| if (n.attr("id")) |id| {
        const gop = try w.ids.getOrPut(a, id);
        if (!gop.found_existing) gop.value_ptr.* = @intCast(i);
    };
    var css: std.ArrayList(u8) = .empty;
    for (x.nodes) |n| if (std.mem.eql(u8, local(n.name), "style")) {
        try css.appendSlice(a, n.text);
        try css.append(a, '\n');
    };
    w.rules = try sheet(a, css.items);
    const defaults: Style = .{ .color = opts.color };
    try w.element(0, &defaults, .identity, 1, true);
    return .{
        .arena = arena,
        .items = w.items.items,
        .width = width,
        .height = height,
        .view_box = vb,
        .fit = if (root.attr("preserveAspectRatio")) |s| fitOf(s) else .{},
        .folded = w.folded,
    };
}

/// The value, or a var()'s fallback; null for a var() without one.
fn varFallback(value: []const u8) ?[]const u8 {
    var v = value;
    while (std.mem.startsWith(u8, v, "var(")) {
        if (v[v.len - 1] != ')') return null;
        const comma = std.mem.indexOfScalar(u8, v, ',') orelse return null;
        v = trim(v[comma + 1 .. v.len - 1]);
    }
    return v;
}

/// A style sheet rule with one simple selector: an element type, an id,
/// classes (`rect.a.b`, `#x`, `.a`, `*`).
const Rule = struct {
    type_name: ?[]const u8 = null,
    id: ?[]const u8 = null,
    classes: []const []const u8 = &.{},
    specificity: u32,
    decls: []const u8,

    /// Whether the rule applies to `n`, whose classes are `have`.
    fn matches(r: Rule, n: *const xml.Node, have: []const []const u8) bool {
        if (r.type_name) |t| if (!std.mem.eql(u8, t, local(n.name))) return false;
        if (r.id) |id| if (!std.mem.eql(u8, id, n.attr("id") orelse return false)) return false;
        for (r.classes) |c| {
            for (have) |h| {
                if (std.mem.eql(u8, h, c)) break;
            } else return false;
        }
        return true;
    }
};

/// Most rules read from style sheets.
const max_rules = 4096;
/// Most classes in one selector, and on one element.
const max_classes = 8;
/// Most stops in one gradient.
const max_stops = 256;

/// The rules of a style sheet that have simple selectors.
// ponytail: selectors with combinators (descendants, children),
// attributes or pseudo-classes are skipped, as are at-rules (@media);
// !important doesn't change the order.
fn sheet(a: Allocator, text: []const u8) Allocator.Error![]const Rule {
    // Comments out first.
    var css: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], "/*")) {
            i = if (std.mem.indexOfPos(u8, text, i + 2, "*/")) |e| e + 2 else text.len;
            try css.append(a, ' ');
        } else {
            try css.append(a, text[i]);
            i += 1;
        }
    }
    const s = css.items;
    var rules: std.ArrayList(Rule) = .empty;
    i = 0;
    while (i < s.len and rules.items.len < max_rules) {
        while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
        if (i >= s.len) break;
        // An at-rule: to its semicolon, or past its block; its prelude
        // scanned once.
        const at_end = if (s[i] == '@') std.mem.indexOfAnyPos(u8, s, i, ";{") orelse break else null;
        if (at_end) |e| if (s[e] == ';') {
            i = e + 1;
            continue;
        };
        const open = at_end orelse std.mem.indexOfScalarPos(u8, s, i, '{') orelse break;
        if (s[i] == '@') {
            var depth: usize = 0;
            var j = open;
            while (j < s.len) : (j += 1) switch (s[j]) {
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if (depth == 0) break;
                },
                else => {},
            };
            i = j + 1;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, s, open, '}') orelse break;
        const decls = s[open + 1 .. close];
        var sels = std.mem.splitScalar(u8, s[i..open], ',');
        while (sels.next()) |sel| {
            if (rules.items.len == max_rules) break;
            if (try selector(a, trim(sel), decls)) |r| try rules.append(a, r);
        }
        i = close + 1;
    }
    return rules.items;
}

/// A simple selector as a rule, or null if it isn't one.
fn selector(a: Allocator, sel: []const u8, decls: []const u8) Allocator.Error!?Rule {
    if (sel.len == 0) return null;
    for (sel) |c| switch (c) {
        ' ', '\t', '\r', '\n', '>', '+', '~', '[', ':' => return null,
        else => {},
    };
    var r: Rule = .{ .specificity = 0, .decls = decls };
    var classes: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < sel.len and sel[i] != '.' and sel[i] != '#') i += 1;
    const t = sel[0..i];
    if (t.len > 0 and !std.mem.eql(u8, t, "*")) {
        r.type_name = t;
        r.specificity += 1;
    }
    while (i < sel.len) {
        const kind = sel[i];
        i += 1;
        const start = i;
        while (i < sel.len and sel[i] != '.' and sel[i] != '#') i += 1;
        const name = sel[start..i];
        if (name.len == 0) return null;
        if (kind == '#') {
            r.id = name;
            r.specificity += 100;
        } else {
            if (classes.items.len == max_classes) return null;
            try classes.append(a, name);
            r.specificity += 10;
        }
    }
    r.classes = classes.items;
    return r;
}

/// A name without its namespace prefix.
fn local(name: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, name, ':') orelse return name;
    return name[i + 1 ..];
}

/// Paint as written: a color, none, currentColor, or a gradient by id
/// with what to use if there's no such gradient.
const Paint = union(enum) {
    none,
    current,
    color: Color,
    url: struct { id: []const u8, fallback: Fallback = .none },

    const Fallback = union(enum) { none, current, color: Color };
};

const black: Color = .{ .r = 0, .g = 0, .b = 0 };

/// The inherited properties.
const Style = struct {
    fill: Paint = .{ .color = black },
    fill_opacity: f32 = 1,
    fill_rule: path.FillRule = .non_zero,
    stroke: Paint = .none,
    stroke_opacity: f32 = 1,
    stroke_width: f32 = 1,
    cap: path.Cap = .butt,
    join: path.Join = .miter,
    miter: f32 = 4,
    dashes: []const f32 = &.{},
    dash_offset: f32 = 0,
    color: Color = black,
    visible: bool = true,
    clip_rule: path.FillRule = .non_zero,
    font_size: f32 = 16,
    anchor: Anchor = .start,
};

const Anchor = enum { start, middle, end };

/// The properties that don't inherit.
const Own = struct {
    opacity: f32 = 1,
    hidden: bool = false, // display: none
    clip: ?[]const u8 = null, // a clipPath's id
    mask: ?[]const u8 = null, // a mask's id
    filter: ?[]const u8 = null, // a filter's id
    stop_color: ?Paint = null,
    stop_opacity: f32 = 1,
};

/// Most groups (opacity, clip paths) nested in the draw list: half the
/// renderer's 16, the rest left to the caller (`Document.draw`).
pub const max_groups = 8;
/// Most `use` elements drawing inside each other.
const max_uses = 8;

const Walker = struct {
    a: Allocator,
    x: *const xml.Document,
    opts: Options,
    vb: Box,
    ids: std.StringHashMapUnmanaged(u32) = .empty,
    rules: []const Rule = &.{},
    items: std.ArrayList(Item) = .empty,
    shapes: usize = 0,
    segments: usize = 0,
    /// Work done again at each use (`Options.max_work`).
    work: usize = 0,
    /// Groups open now, and made in all.
    groups: usize = 0,
    groups_made: usize = 0,
    /// A group wanted but not made (`Document.folded`).
    folded: bool = false,
    /// Gradient elements' stops, read once each.
    stops: std.AutoHashMapUnmanaged(u32, []const path.Stop) = .empty,
    /// The elements `use` is drawing, innermost last.
    using: [max_uses]u32 = undefined,
    nusing: usize = 0,
    /// Each element's parent (the root's is itself).
    parents: []const u32 = &.{},
    /// The masks whose content is being walked, innermost last.
    masks: [max_groups]u32 = undefined,
    nmasks: usize = 0,
    /// The geometry of groups left out because they draw nothing (wholly
    /// clipped or masked), in the document's space, at the item index
    /// they would have started at: still part of their ancestors' object
    /// bounding boxes.
    dropped: std.ArrayList(struct { at: usize, box: Box }) = .empty,

    /// The geometry of what's after item `start` (a group's content):
    /// its shapes', and the dropped groups' there, mask content aside.
    fn geometryAfter(w: *const Walker, start: usize) ?Box {
        var box = geometryBounds(contentOf(w.items.items[start + 1 ..]));
        for (w.dropped.items) |d| if (d.at > start) {
            box = if (box) |b| join(b, d.box) else d.box;
        };
        return box;
    }

    /// The style element `i` has from its ancestors and itself, as if
    /// drawn where it is (a gradient's, for its stops).
    fn inheritedStyle(w: *Walker, i: u32) Allocator.Error!Style {
        var chain: std.ArrayList(u32) = .empty;
        var at = i;
        while (true) {
            try chain.append(w.a, at);
            const up = w.parents[at];
            if (up == at) break;
            at = up;
        }
        var st: Style = .{};
        var it = std.mem.reverseIterator(chain.items);
        while (it.next()) |n| {
            var own: Own = .{};
            try w.styleOf(w.x.node(n), &st, &own);
        }
        return st;
    }

    /// Reads one element's style: its presentation attributes, then the
    /// style sheet's rules that match it (least specific first), then
    /// its `style` attribute. `st` starts as its parent's.
    fn styleOf(w: *Walker, n: *const xml.Node, st: *Style, own: *Own) Allocator.Error!void {
        const parent = st.*;
        for (n.attrs) |at| try w.property(st, own, &parent, at.name, at.value);
        if (w.rules.len > 0) {
            var matched: [32]u32 = undefined;
            var m: usize = 0;
            // ponytail: an element's classes past the first 2 ×
            // max_classes aren't matched.
            var have: [2 * max_classes][]const u8 = undefined;
            var nh: usize = 0;
            var it = std.mem.tokenizeAny(u8, n.attr("class") orelse "", " \t\r\n");
            while (it.next()) |c| {
                if (nh == have.len) break;
                have[nh] = c;
                nh += 1;
            }
            for (w.rules, 0..) |r, ri| if (m < matched.len and r.matches(n, have[0..nh])) {
                // Insertion by specificity; equal ones stay in order.
                var j = m;
                while (j > 0 and w.rules[matched[j - 1]].specificity > r.specificity) : (j -= 1) matched[j] = matched[j - 1];
                matched[j] = @intCast(ri);
                m += 1;
            };
            for (matched[0..m]) |ri| try w.declarations(st, own, &parent, w.rules[ri].decls);
        }
        if (n.attr("style")) |decls| try w.declarations(st, own, &parent, decls);
    }

    /// Applies `name: value; ...`.
    fn declarations(w: *Walker, st: *Style, own: *Own, parent: *const Style, decls: []const u8) Allocator.Error!void {
        var it = std.mem.splitScalar(u8, decls, ';');
        while (it.next()) |d| {
            const colon = std.mem.indexOfScalar(u8, d, ':') orelse continue;
            const name = trim(d[0..colon]);
            var value = trim(d[colon + 1 ..]);
            if (std.mem.endsWith(u8, value, "!important")) value = trim(value[0 .. value.len - "!important".len]);
            try w.property(st, own, parent, name, value);
        }
    }

    fn property(w: *Walker, st: *Style, own: *Own, parent: *const Style, name: []const u8, value: []const u8) Allocator.Error!void {
        const P = enum { fill, @"fill-opacity", @"fill-rule", stroke, @"stroke-opacity", @"stroke-width", @"stroke-linecap", @"stroke-linejoin", @"stroke-miterlimit", @"stroke-dasharray", @"stroke-dashoffset", color, visibility, display, opacity, @"clip-path", @"clip-rule", @"stop-color", @"stop-opacity", @"font-size", @"text-anchor", mask, filter };
        const p = std.meta.stringToEnum(P, name) orelse return;
        // var(--x, fallback): no custom properties here, so the fallback.
        // Without one, or `inherit`: the parent's value (unset).
        const v = varFallback(value) orelse "inherit";
        if (std.mem.eql(u8, v, "inherit")) {
            switch (p) {
                .fill => st.fill = parent.fill,
                .@"fill-opacity" => st.fill_opacity = parent.fill_opacity,
                .@"fill-rule" => st.fill_rule = parent.fill_rule,
                .stroke => st.stroke = parent.stroke,
                .@"stroke-opacity" => st.stroke_opacity = parent.stroke_opacity,
                .@"stroke-width" => st.stroke_width = parent.stroke_width,
                .@"stroke-linecap" => st.cap = parent.cap,
                .@"stroke-linejoin" => st.join = parent.join,
                .@"stroke-miterlimit" => st.miter = parent.miter,
                .@"stroke-dasharray" => st.dashes = parent.dashes,
                .@"stroke-dashoffset" => st.dash_offset = parent.dash_offset,
                .color => st.color = parent.color,
                .visibility => st.visible = parent.visible,
                .@"clip-rule" => st.clip_rule = parent.clip_rule,
                .@"font-size" => st.font_size = parent.font_size,
                .@"text-anchor" => st.anchor = parent.anchor,
                .mask => own.mask = null,
                .filter => own.filter = null,
                // ponytail: these don't inherit; unset is their initial
                // value, and `inherit` is taken as that too.
                .display => own.hidden = false,
                .opacity => own.opacity = 1,
                .@"clip-path" => own.clip = null,
                .@"stop-color" => own.stop_color = null,
                .@"stop-opacity" => own.stop_opacity = 1,
            }
            return;
        }
        const diag = w.diagonal();
        switch (p) {
            .fill => if (paintOf(v)) |x| {
                st.fill = x;
            },
            .stroke => if (paintOf(v)) |x| {
                st.stroke = x;
            },
            .@"fill-opacity" => if (opacityOf(v)) |x| {
                st.fill_opacity = x;
            },
            .@"stroke-opacity" => if (opacityOf(v)) |x| {
                st.stroke_opacity = x;
            },
            .@"fill-rule" => if (ruleOf(v)) |x| {
                st.fill_rule = x;
            },
            .@"clip-rule" => if (ruleOf(v)) |x| {
                st.clip_rule = x;
            },
            .@"stroke-width" => if (length(v, diag)) |x| if (x >= 0) {
                st.stroke_width = x;
            },
            .@"stroke-linecap" => if (std.meta.stringToEnum(path.Cap, v)) |x| {
                st.cap = x;
            },
            .@"stroke-linejoin" => {
                if (std.mem.eql(u8, v, "miter-clip") or std.mem.eql(u8, v, "arcs")) st.join = .miter;
                if (std.meta.stringToEnum(path.Join, v)) |x| st.join = x;
            },
            .@"stroke-miterlimit" => if (numberOf(v)) |x| if (x >= 1) {
                st.miter = x;
            },
            .@"stroke-dasharray" => if (try w.dashesOf(v)) |x| {
                st.dashes = x;
            },
            .@"stroke-dashoffset" => if (length(v, diag)) |x| {
                st.dash_offset = x;
            },
            .color => if (colorOf(v)) |x| {
                st.color = x;
            },
            .visibility => st.visible = std.mem.eql(u8, v, "visible"),
            .display => own.hidden = std.mem.eql(u8, v, "none"),
            .opacity => if (opacityOf(v)) |x| {
                own.opacity = x;
            },
            .@"clip-path" => own.clip = urlId(v),
            .mask => own.mask = urlId(v),
            .filter => own.filter = urlId(v),
            .@"font-size" => if (fontSize(v, parent.font_size)) |x| if (x >= 0) {
                st.font_size = x;
            },
            .@"text-anchor" => if (std.meta.stringToEnum(Anchor, v)) |x| {
                st.anchor = x;
            },
            .@"stop-color" => own.stop_color = paintOf(v),
            .@"stop-opacity" => if (opacityOf(v)) |x| {
                own.stop_opacity = x;
            },
        }
    }

    /// What percentages of a length that's neither across nor down are
    /// of: the viewBox's diagonal over √2.
    fn diagonal(w: *const Walker) f32 {
        return @sqrt(w.vb.w * w.vb.w + w.vb.h * w.vb.h) / std.math.sqrt2;
    }

    /// A dash list; null when it's not one; empty for none.
    fn dashesOf(w: *Walker, v: []const u8) Allocator.Error!?[]const f32 {
        if (std.mem.eql(u8, v, "none")) return &.{};
        var list: std.ArrayList(f32) = .empty;
        var it = std.mem.tokenizeAny(u8, v, ", \t\r\n");
        var sum: f32 = 0;
        while (it.next()) |t| {
            const x = length(t, w.diagonal()) orelse return null;
            if (x < 0) return null; // invalid: the inherited list stays
            sum += x;
            try list.append(w.a, x);
            if (list.items.len > 64) return null;
        }
        if (!(sum > 0)) return &.{};
        // An odd list is repeated to make it even.
        if (list.items.len % 2 == 1) try list.appendSlice(w.a, try w.a.dupe(f32, list.items));
        return list.items;
    }

    fn element(w: *Walker, i: u32, parent: *const Style, ctm: Transform, fold: f32, root: bool) Error!void {
        w.shapes += 1;
        if (w.shapes > w.opts.max_shapes) return error.TooLarge;
        const n = w.x.node(i);
        const kind = std.meta.stringToEnum(Kind, local(n.name)) orelse return;
        if (kind == .symbol) return; // drawn only through use
        var st = parent.*;
        var own: Own = .{};
        try w.styleOf(n, &st, &own);
        if (own.hidden or !(own.opacity > 0)) return;

        var t = if (n.attr("transform")) |s| transformOf(s) else Transform.identity;
        switch (kind) {
            .use => t = Transform.translation(w.num(n, "x", w.vb.w), w.num(n, "y", w.vb.h)).then(t),
            .svg => if (!root) {
                // A nested viewport: its viewBox fit into its size.
                // ponytail: not clipped to the viewport, and percentages
                // inside still refer to the outer viewBox.
                const box: Box = .{ .x = w.num(n, "x", w.vb.w), .y = w.num(n, "y", w.vb.h), .w = w.numOr(n, "width", w.vb.w, w.vb.w), .h = w.numOr(n, "height", w.vb.h, w.vb.h) };
                const vb = if (n.attr("viewBox")) |s| boxOf(s) else null;
                const fit = if (n.attr("preserveAspectRatio")) |s| fitOf(s) else Fit{};
                t = (if (vb) |b| fitInto(b, fit, box) else Transform.translation(box.x, box.y)).then(t);
            },
            else => {},
        }
        t = t.then(ctm);

        // A shape's outline first: an objectBoundingBox clip needs its box.
        var segs: []const Segment = &.{};
        const shape = switch (kind) {
            .svg, .g, .a, .use, .symbol, .@"switch", .text => false,
            else => true,
        };
        if (shape) {
            segs = try w.outlineOf(n, local(n.name));
            if (segs.len == 0) return;
        }

        var clip: ?path.Path = null;
        if (own.clip) |id| if (w.ids.get(id)) |ci| if (std.mem.eql(u8, local(w.x.node(ci).name), "clipPath")) {
            clip = try w.clipOf(ci, t, if (shape) boundsOf(segs) else null);
        };
        // A filter: its steps; one with no primitives draws nothing, one
        // that isn't there or that we can't run draws the element as is.
        var filter: []const DrawList.FilterStep = &.{};
        var filter_node: ?u32 = null;
        if (own.filter) |id| if (w.ids.get(id)) |fi| if (std.mem.eql(u8, local(w.x.node(fi).name), "filter")) {
            switch (try w.filterOf(fi, t)) {
                .ignored => {},
                .hidden => return,
                .steps => |x| {
                    filter = x;
                    filter_node = fi;
                },
            }
        };
        // A mask, unless it's being drawn already (one inside itself).
        var mask: ?u32 = null;
        if (own.mask) |id| if (w.ids.get(id)) |mi| if (std.mem.eql(u8, local(w.x.node(mi).name), "mask")) {
            for (w.masks[0..w.nmasks]) |m| {
                if (m == mi) break;
            } else mask = mi;
        };
        // A shape painted once (a fill or a stroke) takes its opacity in
        // its paint: the same picture, no layer.
        const twice = shape and st.visible and st.fill != .none and st.stroke != .none and st.stroke_width > 0;
        const wanted = clip != null or mask != null or filter.len > 0 or (own.opacity < 1 and (twice or !shape));
        // ponytail: past the group budget or depth, opacity is folded
        // into each shape (overlaps show through) and clip paths, masks
        // and filters dropped.
        const grouped = wanted and w.groups < max_groups and w.groups_made < w.opts.max_groups;
        var inner = fold;
        const start = w.items.items.len;
        if (grouped) {
            try w.items.append(w.a, .{ .group = .{ .box = undefined, .clip = clip, .opacity = unit(own.opacity), .mask = mask != null, .filter = filter } });
            w.groups += 1;
            w.groups_made += 1;
        } else {
            inner *= own.opacity;
            if (wanted) w.folded = true;
        }
        switch (kind) {
            .svg, .g, .a => for (n.kids) |k| try w.element(k, &st, t, inner, false),
            .@"switch" => for (n.kids) |k| {
                // The first child that can draw; conditions aren't
                // checked, but required extensions are taken as missing.
                const kn = w.x.node(k);
                const kid_kind = std.meta.stringToEnum(Kind, local(kn.name));
                if (kid_kind == null or kn.attr("requiredExtensions") != null) continue;
                // Text without faces can't draw: the next one is tried.
                if (kid_kind.? == .text and w.opts.faces.len == 0) continue;
                try w.element(k, &st, t, inner, false);
                break;
            },
            .use => try w.use(n, &st, t, inner),
            .symbol => {},
            .text => try w.text(n, &st, t, inner),
            else => try w.paint(segs, &st, t, inner),
        }
        if (grouped) {
            // The group's box: around what it draws (not its mask),
            // within its clip.
            var box = itemsBounds(contentOf(w.items.items[start + 1 ..]));
            // The element's box in its own user space: what masks' and
            // filters' objectBoundingBox units are of.
            // Its geometry, not cut by clips nor grown by filters inside.
            const own_box: ?Box = if (shape) boundsOf(segs) else if (w.geometryAfter(start)) |b| userBox(b, t) else null;
            // A filter's region is all it may draw in, past what it draws.
            if (filter_node) |fi| box = if (own_box) |ob| if (w.regionOf(w.x.node(fi), "filterUnits", ob)) |r| docBox(r, t) else null else null;
            if (mask) |mi| if (box) |b| {
                const region = if (own_box) |ob| w.regionOf(w.x.node(mi), "maskUnits", ob) else null;
                // A filter's layer stays its region: the mask is put on
                // its result (an offset may move what it holds into it).
                const cut = if (region) |r| intersect(b, docBox(r, t)) else null;
                if (filter_node == null) box = cut;
                if (cut != null) try w.maskItems(mi, t, own_box.?, region.?, box.?, start + 1) else box = null;
            };
            w.groups -= 1;
            // A filter's layer isn't cut to its clip either: the clip is
            // put on the filter's result, as the renderer does.
            if (clip) |c| {
                const cut = if (path.bounds(c)) |cb| intersect(box, .{ .x = cb.x, .y = cb.y, .w = cb.w, .h = cb.h }) else null;
                if (cut == null) box = null else if (filter_node == null) box = cut;
            }
            if (box) |b| {
                w.items.items[start].group.box = b;
                try w.items.append(w.a, .end);
            } else {
                // Draws nothing, but its geometry stays its ancestors'
                // (not a mask's content's: no ancestor's box).
                // A mask's content's is kept while its traversal lasts
                // (`maskItems` drops it after), so it grows no other box.
                const geo = w.geometryAfter(start);
                var k: usize = 0;
                for (w.dropped.items) |d| if (d.at <= start) {
                    w.dropped.items[k] = d;
                    k += 1;
                };
                w.dropped.shrinkRetainingCapacity(k);
                w.items.shrinkRetainingCapacity(start);
                if (geo) |g| try w.dropped.append(w.a, .{ .at = start, .box = g });
            }
        }
    }

    const Kind = enum { svg, g, a, use, symbol, @"switch", text, path, rect, circle, ellipse, line, polyline, polygon };

    const FilterRef = union(enum) { ignored, hidden, steps: []const DrawList.FilterStep };

    /// A filter element's primitives as steps, their lengths through
    /// `t` (the user space of the element it filters) into the
    /// document's.
    fn filterOf(w: *Walker, fi: u32, t: Transform) Error!FilterRef {
        const fnode = w.x.node(fi);
        var steps: std.ArrayList(DrawList.FilterStep) = .empty;
        var names: [DrawList.max_filter_steps]?[]const u8 = @splat(null);
        const Prim = enum { feGaussianBlur, feOffset, feFlood, feDropShadow, feMerge, feComposite };
        for (fnode.kids) |k| {
            if (steps.items.len == DrawList.max_filter_steps) break;
            const kn = w.x.node(k);
            // Its attributes are read again at each use, its inputs
            // compared with each result named before.
            try w.spend(1 + kn.name.len + attrBytes(kn) * (1 + steps.items.len));
            const prim = std.meta.stringToEnum(Prim, local(kn.name)) orelse {
                if (std.mem.startsWith(u8, local(kn.name), "fe")) return .ignored;
                continue;
            };
            const done = names[0..steps.items.len];
            var step: DrawList.FilterStep = .{ .in = inputOf(kn.attr("in"), done) orelse return .ignored, .op = undefined };
            switch (prim) {
                .feGaussianBlur => {
                    const d = blurAxes(t, deviation(kn.attr("stdDeviation"), 0));
                    step.op = .{ .blur = .{ .x = d[0], .y = d[1] } };
                },
                .feOffset => {
                    const o = along(t, w.numOr(kn, "dx", 0, 0), w.numOr(kn, "dy", 0, 0));
                    step.op = .{ .offset = .{ .x = o.x, .y = o.y } };
                },
                .feFlood => step.op = .{ .flood = floodOf(kn) },
                .feDropShadow => {
                    const d = blurAxes(t, deviation(kn.attr("stdDeviation"), 2));
                    const o = along(t, w.numOr(kn, "dx", 0, 2), w.numOr(kn, "dy", 0, 2));
                    step.op = .{ .drop_shadow = .{ .dx = o.x, .dy = o.y, .x = d[0], .y = d[1], .color = floodOf(kn) } };
                },
                .feMerge => {
                    step.op = .{ .merge = .{} };
                    const m = &step.op.merge;
                    for (kn.kids) |mk| {
                        const mn = w.x.node(mk);
                        try w.spend(1 + mn.name.len + attrBytes(mn) * (1 + steps.items.len));
                        if (!std.mem.eql(u8, local(mn.name), "feMergeNode") or m.len == DrawList.max_merge) continue;
                        m.inputs[m.len] = inputOf(mn.attr("in"), done) orelse return .ignored;
                        m.len += 1;
                    }
                },
                .feComposite => {
                    step.op = .{ .composite = std.meta.stringToEnum(DrawList.CompositeOp, trim(kn.attr("operator") orelse "over")) orelse return .ignored };
                    step.in2 = inputOf(kn.attr("in2"), done) orelse return .ignored;
                },
            }
            // Trimmed once here: each later input compares with it as
            // it is, no more than the input's own (charged) bytes.
            names[steps.items.len] = if (kn.attr("result")) |r| trim(r) else null;
            try steps.append(w.a, step);
        }
        if (steps.items.len == 0) return .hidden;
        return .{ .steps = steps.items };
    }

    /// The bytes of `n`'s attributes, names and values: what reading
    /// them costs.
    fn attrBytes(n: *const xml.Node) usize {
        var bytes: usize = 0;
        for (n.attrs) |a| bytes +|= a.name.len + a.value.len;
        return bytes;
    }

    /// A mask's or filter's region (x, y, width, height in `units`:
    /// objectBoundingBox by default, of `ob`; else user space), null
    /// when it's empty.
    fn regionOf(w: *const Walker, n: *const xml.Node, units: []const u8, ob: Box) ?Box {
        const user = if (n.attr(units)) |u| std.mem.eql(u8, trim(u), "userSpaceOnUse") else false;
        const r: Box = if (user) .{
            .x = w.numOr(n, "x", w.vb.w, -0.1 * w.vb.w),
            .y = w.numOr(n, "y", w.vb.h, -0.1 * w.vb.h),
            .w = w.numOr(n, "width", w.vb.w, 1.2 * w.vb.w),
            .h = w.numOr(n, "height", w.vb.h, 1.2 * w.vb.h),
        } else blk: {
            const f = struct {
                fn of(nn: *const xml.Node, name: []const u8, d: f32) f32 {
                    return if (nn.attr(name)) |s| fraction(s) orelse d else d;
                }
            }.of;
            break :blk .{
                .x = ob.x + f(n, "x", -0.1) * ob.w,
                .y = ob.y + f(n, "y", -0.1) * ob.h,
                .w = f(n, "width", 1.2) * ob.w,
                .h = f(n, "height", 1.2) * ob.h,
            };
        };
        return if (r.w > 0 and r.h > 0 and std.math.isFinite(r.x + r.y + r.w + r.h)) r else null;
    }

    /// Walks a mask's content (in `t`, or `ob`'s box with
    /// maskContentUnits objectBoundingBox) and puts it before the group's
    /// content at `at`, then `end_mask`. Outside `region` the mask is
    /// black: a frame around it, as far as the layer (`box`) goes.
    fn maskItems(w: *Walker, mi: u32, t: Transform, ob: Box, region: Box, box: Box, at: usize) Error!void {
        const from = w.items.items.len;
        w.masks[w.nmasks] = mi;
        w.nmasks += 1;
        defer w.nmasks -= 1;
        // The content's dropped geometry is its own ancestors' alone.
        const dropped = w.dropped.items.len;
        defer w.dropped.shrinkRetainingCapacity(@min(dropped, w.dropped.items.len));
        const mn = w.x.node(mi);
        var ct = t;
        if (mn.attr("maskContentUnits")) |u| if (std.mem.eql(u8, trim(u), "objectBoundingBox")) {
            ct = (Transform{ .a = ob.w, .d = ob.h, .e = ob.x, .f = ob.y }).then(t);
        };
        const st = try w.inheritedStyle(mi);
        for (mn.kids) |k| try w.element(k, &st, ct, 1, false);
        w.segments += 10;
        if (w.segments > w.opts.max_segments) return error.TooLarge;
        const segs = try w.a.alloc(Segment, 10);
        const m = box.w + box.h + 16;
        const o: Box = .{ .x = box.x - m, .y = box.y - m, .w = box.w + 2 * m, .h = box.h + 2 * m };
        const corners = [4]Point{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 1 }, .{ .x = 0, .y = 1 } };
        for (corners, 0..) |c, i| {
            const op: Point = .{ .x = o.x + c.x * o.w, .y = o.y + c.y * o.h };
            const rp = t.apply(.{ .x = region.x + c.x * region.w, .y = region.y + c.y * region.h });
            segs[i] = if (i == 0) .{ .move = op } else .{ .line = op };
            segs[5 + i] = if (i == 0) .{ .move = rp } else .{ .line = rp };
        }
        segs[4] = .close;
        segs[9] = .close;
        try w.items.append(w.a, .{ .shape = .{ .segments = segs, .paint = .{ .solid = black }, .rule = .even_odd } });
        try w.items.append(w.a, .end_mask);
        std.mem.rotate(Item, w.items.items[at..], from - at);
    }

    /// A run of text in one style and where it starts.
    const Chunk = struct { text: std.ArrayList(u8) = .empty, st: Style, x: ?f32, y: ?f32, dx: f32, dy: f32, opacity: f32 = 1 };
    /// Where the next character goes, as set by the last x, y, dx, dy
    /// read, and whether the text so far ends in a space.
    const Pen = struct { x: ?f32 = null, y: ?f32 = null, dx: f32 = 0, dy: f32 = 0, space: bool = true };

    /// A text element: its characters (and its tspans', in order, in
    /// their styles) with white space collapsed (`xml:space` default),
    /// shaped in the caller's faces, each chunk's glyph outlines a shape.
    fn text(w: *Walker, n: *const xml.Node, st: *const Style, t: Transform, fold: f32) Error!void {
        if (w.opts.faces.len == 0) return;
        var chunks: std.ArrayList(Chunk) = .empty;
        var pen: Pen = .{};
        try w.gather(n, st, &chunks, &pen, 1);
        // Trailing spaces off.
        var i = chunks.items.len;
        while (i > 0) {
            i -= 1;
            const c = &chunks.items[i].text;
            while (c.items.len > 0 and c.items[c.items.len - 1] == ' ') c.items.len -= 1;
            if (c.items.len > 0) break;
        }
        var x: f32 = 0;
        var y: f32 = 0;
        var start_x: ?f32 = null;
        const first = w.items.items.len;
        for (chunks.items) |*c| {
            // Trimmed away: its position moves nothing.
            if (c.text.items.len == 0) continue;
            if (c.x) |v| x = v;
            if (c.y) |v| y = v;
            x += c.dx;
            y += c.dy;
            if (start_x == null) start_x = x;
            if (c.st.font_size == 0) continue; // no ink, no advance
            const r = try text_run.shape(w.a, w.opts.faces, c.text.items, c.st.font_size, null);
            const segs = try w.glyphOutlines(r, x, y);
            x += r.width;
            // Unseen, it keeps its place. ponytail: a tspan's opacity
            // scales its fill and stroke, not the two as one group.
            if (c.opacity == 0 or segs.len == 0) continue;
            var cst = c.st;
            cst.fill_opacity *= c.opacity;
            cst.stroke_opacity *= c.opacity;
            try w.paint(segs, &cst, t, fold);
        }
        const width = x - (start_x orelse 0);
        const shift: f32 = switch (st.anchor) {
            .start => 0,
            .middle => width / 2,
            .end => width,
        };
        if (shift != 0) for (w.items.items[first..]) |*it| {
            it.shape.transform = Transform.translation(-shift, 0).then(it.shape.transform);
        };
    }

    /// Reads `n`'s text and its tspans' into `chunks`.
    fn gather(w: *Walker, n: *const xml.Node, st: *const Style, chunks: *std.ArrayList(Chunk), pen: *Pen, opacity: f32) Error!void {
        if (firstOf(n.attr("x"), w.vb.w)) |v| pen.x = v;
        if (firstOf(n.attr("y"), w.vb.h)) |v| pen.y = v;
        if (firstOf(n.attr("dx"), w.vb.w)) |v| pen.dx += v;
        if (firstOf(n.attr("dy"), w.vb.h)) |v| pen.dy += v;
        var from: usize = 0;
        for (n.kids, 0..) |k, ki| {
            const at = @max(from, @min(if (ki < n.kid_at.len) n.kid_at[ki] else n.text.len, n.text.len));
            try w.addText(chunks, st, pen, n.text[from..at], opacity);
            from = at;
            const kn = w.x.node(k);
            const name = local(kn.name);
            if (!std.mem.eql(u8, name, "tspan") and !std.mem.eql(u8, name, "a")) continue;
            w.shapes += 1;
            if (w.shapes > w.opts.max_shapes) return error.TooLarge;
            var kst = st.*;
            var kown: Own = .{};
            try w.styleOf(kn, &kst, &kown);
            if (kown.hidden) continue;
            try w.gather(kn, &kst, chunks, pen, opacity * kown.opacity);
        }
        try w.addText(chunks, st, pen, n.text[from..], opacity);
    }

    /// Takes `n` units of `Options.max_work`.
    fn spend(w: *Walker, n: usize) Error!void {
        w.work +|= n;
        if (w.work > w.opts.max_work) return error.TooLarge;
    }

    fn addText(w: *Walker, chunks: *std.ArrayList(Chunk), st: *const Style, pen: *Pen, raw: []const u8, opacity: f32) Error!void {
        try w.spend(raw.len + 1);
        var c: Chunk = .{ .st = st.*, .x = pen.x, .y = pen.y, .dx = pen.dx, .dy = pen.dy, .opacity = opacity };
        for (raw) |ch| {
            if (ch == '\n') continue;
            const sp = ch == ' ' or ch == '\t' or ch == '\r';
            if (sp and pen.space) continue;
            try c.text.append(w.a, if (sp) ' ' else ch);
            pen.space = sp;
        }
        // Nothing: the position waits for the next character.
        if (c.text.items.len == 0) return;
        pen.* = .{ .space = pen.space };
        try chunks.append(w.a, c);
    }

    /// A shaped run's glyph outlines, its pen at (x, y), in user space.
    fn glyphOutlines(w: *Walker, r: text_run.Run, x: f32, y: f32) Error![]const Segment {
        var segs: std.ArrayList(Segment) = .empty;
        const room = w.opts.max_segments -| w.segments;
        for (r.glyphs) |g| {
            const face = for (w.opts.faces) |f| {
                if (f.id == g.font) break f;
            } else continue;
            const k = r.size / @as(f32, @floatFromInt(face.font.units_per_em));
            const kept = segs.items.len;
            var sink: GlyphSink = .{ .segs = &segs, .a = w.a, .room = room, .ox = x + g.x + g.dx, .oy = y + g.dy, .k = k };
            face.font.outline(w.a, g.glyph, &sink) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => segs.items.len = kept, // a glyph that doesn't read: left out
            };
            if (sink.failed) return error.OutOfMemory;
            if (sink.over) return error.TooLarge;
        }
        w.segments += segs.items.len;
        return segs.items;
    }

    /// Draws what a `use` element refers to, unless it's already being
    /// drawn through one (a loop) or uses nest too deep.
    fn use(w: *Walker, n: *const xml.Node, st: *const Style, t: Transform, fold: f32) Error!void {
        const href = n.attr("href") orelse n.attr("xlink:href") orelse return;
        if (href.len < 2 or href[0] != '#') return;
        const ref = w.ids.get(href[1..]) orelse return;
        if (w.nusing == max_uses) return;
        for (w.using[0..w.nusing]) |u| if (u == ref) return;
        w.using[w.nusing] = ref;
        w.nusing += 1;
        defer w.nusing -= 1;
        const rn = w.x.node(ref);
        if (!std.mem.eql(u8, local(rn.name), "symbol")) return w.element(ref, st, t, fold, false);
        // ponytail: a symbol draws as a group of its children; its own
        // viewBox and size are ignored.
        var sst = st.*;
        var sown: Own = .{};
        try w.styleOf(rn, &sst, &sown);
        if (sown.hidden) return;
        for (rn.kids) |k| try w.element(k, &sst, t, fold, false);
    }

    /// The `name` attribute as a length, percentages of `ref`; 0 if
    /// missing or bad.
    fn num(w: *const Walker, n: *const xml.Node, name: []const u8, ref: f32) f32 {
        return w.numOr(n, name, ref, 0);
    }

    fn numOr(w: *const Walker, n: *const xml.Node, name: []const u8, ref: f32, default: f32) f32 {
        _ = w;
        const s = n.attr(name) orelse return default;
        return length(s, ref) orelse default;
    }

    /// A shape element's outline, in its user space.
    fn outlineOf(w: *Walker, n: *const xml.Node, name: []const u8) Error![]const Segment {
        var b: path.Builder = .init(w.a);
        const vw = w.vb.w;
        const vh = w.vb.h;
        const Shape = enum { path, rect, circle, ellipse, line, polyline, polygon };
        switch (std.meta.stringToEnum(Shape, name) orelse return &.{}) {
            .path => try pathData(&b, n.attr("d") orelse "", w.opts.max_segments -| w.segments),
            .rect => {
                const x = w.num(n, "x", vw);
                const y = w.num(n, "y", vh);
                const width = w.num(n, "width", vw);
                const height = w.num(n, "height", vh);
                if (!(width > 0 and height > 0)) return &.{};
                const rxa = if (n.attr("rx")) |s| length(s, vw) else null;
                const rya = if (n.attr("ry")) |s| length(s, vh) else null;
                const rx = @min(@max(0, rxa orelse rya orelse 0), width / 2);
                const ry = @min(@max(0, rya orelse rxa orelse 0), height / 2);
                if (rx > 0 and ry > 0) {
                    try b.moveTo(.{ .x = x + rx, .y = y });
                    try b.lineTo(.{ .x = x + width - rx, .y = y });
                    try b.arcTo(rx, ry, 0, false, true, .{ .x = x + width, .y = y + ry });
                    try b.lineTo(.{ .x = x + width, .y = y + height - ry });
                    try b.arcTo(rx, ry, 0, false, true, .{ .x = x + width - rx, .y = y + height });
                    try b.lineTo(.{ .x = x + rx, .y = y + height });
                    try b.arcTo(rx, ry, 0, false, true, .{ .x = x, .y = y + height - ry });
                    try b.lineTo(.{ .x = x, .y = y + ry });
                    try b.arcTo(rx, ry, 0, false, true, .{ .x = x + rx, .y = y });
                    try b.close();
                } else try b.rect(.{ .x = x, .y = y, .w = width, .h = height });
            },
            .circle => {
                const r = w.num(n, "r", w.diagonal());
                if (!(r > 0)) return &.{};
                try b.ellipse(.{ .x = w.num(n, "cx", vw), .y = w.num(n, "cy", vh) }, r, r);
            },
            .ellipse => {
                const rxa = if (n.attr("rx")) |s| length(s, vw) else null;
                const rya = if (n.attr("ry")) |s| length(s, vh) else null;
                const rx = rxa orelse rya orelse 0;
                const ry = rya orelse rxa orelse 0;
                if (!(rx > 0 and ry > 0)) return &.{};
                try b.ellipse(.{ .x = w.num(n, "cx", vw), .y = w.num(n, "cy", vh) }, rx, ry);
            },
            .line => {
                try b.moveTo(.{ .x = w.num(n, "x1", vw), .y = w.num(n, "y1", vh) });
                try b.lineTo(.{ .x = w.num(n, "x2", vw), .y = w.num(n, "y2", vh) });
            },
            .polyline, .polygon => |k| {
                var sc: Scan = .{ .s = n.attr("points") orelse "" };
                var first = true;
                while (sc.number()) |px| {
                    const py = sc.number() orelse break;
                    if (w.segments + b.segments.items.len >= w.opts.max_segments) return error.TooLarge;
                    if (first) try b.moveTo(.{ .x = px, .y = py }) else try b.lineTo(.{ .x = px, .y = py });
                    first = false;
                }
                if (first) return &.{};
                if (k == .polygon) try b.close();
            },
        }
        w.segments += b.segments.items.len;
        if (w.segments > w.opts.max_segments) return error.TooLarge;
        return b.segments.items;
    }

    /// Adds a shape's fill, then its stroke.
    fn paint(w: *Walker, segs: []const Segment, st: *const Style, t: Transform, fold: f32) Error!void {
        if (!st.visible) return;
        const box = boundsOf(segs);
        const before = w.items.items.len;
        if (try w.resolve(st.fill, st.fill_opacity * fold, box, st.color)) |p|
            try w.items.append(w.a, .{ .shape = .{ .segments = segs, .paint = p, .rule = st.fill_rule, .transform = t } });
        if (st.stroke_width > 0) if (try w.resolve(st.stroke, st.stroke_opacity * fold, box, st.color)) |p|
            try w.items.append(w.a, .{ .shape = .{ .segments = segs, .paint = p, .transform = t, .stroke = .{
                .width = st.stroke_width,
                .join = st.join,
                .cap = st.cap,
                .miter_limit = st.miter,
                .dashes = st.dashes,
                .dash_offset = st.dash_offset,
            } } });
        // Painting nothing, its geometry is still its ancestors'.
        if (w.items.items.len == before) if (box) |b| try w.dropped.append(w.a, .{ .at = before, .box = docBox(b, t) });
    }

    /// Paint as drawn, or null for nothing.
    fn resolve(w: *Walker, p: Paint, alpha: f32, box: ?Box, current: Color) Error!?path.Paint {
        const solid = struct {
            fn f(c: Color, al: f32) ?path.Paint {
                const x = fade(c, al);
                return if (x.a == 0) null else .{ .solid = x };
            }
        }.f;
        return switch (p) {
            .none => null,
            .current => solid(current, alpha),
            .color => |c| solid(c, alpha),
            .url => |u| blk: {
                if (w.ids.get(u.id)) |gi| {
                    const name = local(w.x.node(gi).name);
                    if (std.mem.eql(u8, name, "linearGradient") or std.mem.eql(u8, name, "radialGradient"))
                        break :blk try w.gradient(gi, alpha, box);
                }
                break :blk switch (u.fallback) {
                    .none => null,
                    .current => solid(current, alpha),
                    .color => |c| solid(c, alpha),
                };
            },
        };
    }

    /// A gradient element (and those its href leads to) as paint.
    fn gradient(w: *Walker, gi: u32, alpha: f32, box: ?Box) Error!?path.Paint {
        // The chain of hrefs, loops cut.
        var chain: [8]u32 = undefined;
        var len: usize = 0;
        var at: ?u32 = gi;
        walk: while (at) |c| : (len += 1) {
            if (len == chain.len) break;
            for (chain[0..len]) |seen| if (seen == c) break :walk;
            chain[len] = c;
            const n = w.x.node(c);
            const href = n.attr("href") orelse n.attr("xlink:href") orelse "";
            at = if (href.len > 1 and href[0] == '#') w.ids.get(href[1..]) else null;
            if (at) |nx| {
                const name = local(w.x.node(nx).name);
                if (!std.mem.eql(u8, name, "linearGradient") and !std.mem.eql(u8, name, "radialGradient")) at = null;
            }
        }
        const nodes = chain[0..len];
        const G = struct {
            w: *Walker,
            nodes: []const u32,
            fn attr(g: @This(), name: []const u8) ?[]const u8 {
                for (g.nodes) |c| if (g.w.x.node(c).attr(name)) |v| return v;
                return null;
            }
        };
        const g: G = .{ .w = w, .nodes = nodes };

        // Stops: from the first element in the chain that has any; read
        // once per gradient, faded per use.
        const gop = try w.stops.getOrPut(w.a, gi);
        if (!gop.found_existing) gop.value_ptr.* = try w.stopsOf(nodes);
        var stops = gop.value_ptr.*;
        if (stops.len == 0) return null;
        if (alpha < 1) {
            w.segments += stops.len;
            if (w.segments > w.opts.max_segments) return error.TooLarge;
            const faded = try w.a.alloc(path.Stop, stops.len);
            for (stops, faded) |x, *f| f.* = .{ .offset = x.offset, .color = fade(x.color, alpha) };
            stops = faded;
        }
        if (stops.len == 1) return if (stops[0].color.a == 0) null else .{ .solid = stops[0].color };

        const user = if (g.attr("gradientUnits")) |u| std.mem.eql(u8, u, "userSpaceOnUse") else false;
        var gt = if (g.attr("gradientTransform")) |s| transformOf(s) else Transform.identity;
        if (!user) {
            const b = box orelse return null;
            if (!(b.w > 0 and b.h > 0)) return null;
            gt = gt.then(.{ .a = b.w, .d = b.h, .e = b.x, .f = b.y });
        }
        const spread: path.Spread = if (g.attr("spreadMethod")) |s| std.meta.stringToEnum(path.Spread, s) orelse .pad else .pad;
        const gr: path.Gradient = .{ .stops = stops, .spread = spread, .transform = gt };
        const Coord = struct {
            user: bool,
            fn of(c: @This(), s: ?[]const u8, default: f32, ref: f32) f32 {
                const v = s orelse return default;
                if (c.user) return length(v, ref) orelse default;
                return fraction(v) orelse default;
            }
        };
        const co: Coord = .{ .user = user };
        const vw = if (user) w.vb.w else 1;
        const vh = if (user) w.vb.h else 1;
        const vd = if (user) w.diagonal() else 1;
        if (std.mem.eql(u8, local(w.x.node(gi).name), "linearGradient")) {
            return .{ .linear = .{
                .from = .{ .x = co.of(g.attr("x1"), 0, vw), .y = co.of(g.attr("y1"), 0, vh) },
                .to = .{ .x = co.of(g.attr("x2"), vw, vw), .y = co.of(g.attr("y2"), 0, vh) },
                .gradient = gr,
            } };
        }
        const center: Point = .{ .x = co.of(g.attr("cx"), vw / 2, vw), .y = co.of(g.attr("cy"), vh / 2, vh) };
        const focus: Point = .{ .x = co.of(g.attr("fx"), center.x, vw), .y = co.of(g.attr("fy"), center.y, vh) };
        return .{ .radial = .{
            .center = center,
            .radius = co.of(g.attr("r"), vd / 2, vd),
            .focus = if (focus.x == center.x and focus.y == center.y) null else focus,
            .gradient = gr,
        } };
    }

    /// The stops of the first gradient in `chain` that has any, at most
    /// `max_stops`. A stop inherits from the gradient holding it (its
    /// currentColor is the `color` it has from there).
    fn stopsOf(w: *Walker, chain: []const u32) Error![]const path.Stop {
        var stops: std.ArrayList(path.Stop) = .empty;
        for (chain) |c| {
            var base: ?Style = null;
            for (w.x.node(c).kids) |k| {
                if (stops.items.len == max_stops) break;
                const sn = w.x.node(k);
                if (!std.mem.eql(u8, local(sn.name), "stop")) continue;
                if (base == null) base = try w.inheritedStyle(c);
                var sst: Style = base.?;
                var own: Own = .{};
                try w.styleOf(sn, &sst, &own);
                var off = if (sn.attr("offset")) |s| fraction(s) orelse 0 else 0;
                off = std.math.clamp(off, 0, 1);
                if (stops.items.len > 0) off = @max(off, stops.items[stops.items.len - 1].offset);
                const color: Color = switch (own.stop_color orelse Paint{ .color = black }) {
                    .color => |x| x,
                    .current => sst.color,
                    else => black,
                };
                try stops.append(w.a, .{ .offset = off, .color = fade(color, own.stop_opacity) });
            }
            if (stops.items.len > 0) break;
        }
        w.segments += stops.items.len;
        if (w.segments > w.opts.max_segments) return error.TooLarge;
        return stops.items;
    }

    /// A clipPath's shapes as one path, in the user space of the element
    /// it clips (`t` maps that to the document's). Null for no clip: an
    /// objectBoundingBox one without a box.
    fn clipOf(w: *Walker, ci: u32, t: Transform, box: ?Box) Error!?path.Path {
        const cn = w.x.node(ci);
        var st: Style = .{};
        var own: Own = .{};
        try w.styleOf(cn, &st, &own);
        var ct = if (cn.attr("transform")) |s| transformOf(s) else Transform.identity;
        if (cn.attr("clipPathUnits")) |u| if (std.mem.eql(u8, u, "objectBoundingBox")) {
            // ponytail: an objectBoundingBox clip on a group (no box here)
            // is ignored; it would need the group's contents' bounds.
            const b = box orelse return null;
            // The box first, then the clipPath's transform (in user units).
            ct = (Transform{ .a = b.w, .d = b.h, .e = b.x, .f = b.y }).then(ct);
        };
        var segs: std.ArrayList(Segment) = .empty;
        var rule: ?path.FillRule = null;
        for (cn.kids) |k| {
            const kn = w.x.node(k);
            var kst = st;
            var kown: Own = .{};
            try w.styleOf(kn, &kst, &kown);
            if (kown.hidden or !kst.visible) continue;
            w.shapes += 1;
            if (w.shapes > w.opts.max_shapes) return error.TooLarge;
            var kt = (if (kn.attr("transform")) |s| transformOf(s) else Transform.identity).then(ct);
            var sn = kn;
            if (std.mem.eql(u8, local(kn.name), "use")) {
                // A use clips by the shape it refers to (a shape, not
                // another use or a group), moved by x and y, then its
                // transform.
                const href = kn.attr("href") orelse kn.attr("xlink:href") orelse continue;
                if (href.len < 2 or href[0] != '#') continue;
                sn = w.x.node(w.ids.get(href[1..]) orelse continue);
                var rown: Own = .{};
                try w.styleOf(sn, &kst, &rown);
                if (rown.hidden or !kst.visible) continue;
                const moved = Transform.translation(w.num(kn, "x", w.vb.w), w.num(kn, "y", w.vb.h)).then(kt);
                kt = (if (sn.attr("transform")) |s| transformOf(s) else Transform.identity).then(moved);
            }
            const shape = try w.outlineOf(sn, local(sn.name));
            if (shape.len == 0) continue;
            rule = rule orelse kst.clip_rule;
            try segs.ensureUnusedCapacity(w.a, shape.len);
            for (shape) |s| segs.appendAssumeCapacity(mapSegment(s, kt));
        }
        return .{ .segments = segs.items, .paint = .{ .solid = .{ .r = 255, .g = 255, .b = 255 } }, .rule = rule orelse .non_zero, .transform = t };
    }
};

/// Takes a glyph's outline (font units, y up) into user space.
const GlyphSink = struct {
    segs: *std.ArrayList(Segment),
    a: Allocator,
    room: usize,
    ox: f32,
    oy: f32,
    k: f32,
    over: bool = false,
    failed: bool = false,

    fn add(s: *GlyphSink, seg: Segment) void {
        if (s.segs.items.len >= s.room) {
            s.over = true;
            return;
        }
        s.segs.append(s.a, seg) catch {
            s.failed = true;
        };
    }
    fn at(s: *const GlyphSink, p: Font.Point) Point {
        return .{ .x = s.ox + p.x * s.k, .y = s.oy - p.y * s.k };
    }
    pub fn moveTo(s: *GlyphSink, p: Font.Point) void {
        s.add(.{ .move = s.at(p) });
    }
    pub fn lineTo(s: *GlyphSink, p: Font.Point) void {
        s.add(.{ .line = s.at(p) });
    }
    pub fn quadTo(s: *GlyphSink, c: Font.Point, p: Font.Point) void {
        s.add(.{ .quad = .{ .c = s.at(c), .to = s.at(p) } });
    }
    pub fn close(s: *GlyphSink) void {
        s.add(.close);
    }
    /// Past the budget: a composite glyph stops here.
    pub fn full(s: *const GlyphSink) bool {
        return s.over or s.failed;
    }
};

/// A filter primitive's input: SourceGraphic, SourceAlpha, an earlier
/// result by name (the last of that name), else the one before. Null
/// for inputs we don't have (BackgroundImage, FillPaint...).
fn inputOf(attr: ?[]const u8, names: []const ?[]const u8) ?DrawList.FilterInput {
    const v = trim(attr orelse "");
    if (v.len == 0) return if (names.len == 0) .source else .previous;
    if (std.mem.eql(u8, v, "SourceGraphic")) return .source;
    if (std.mem.eql(u8, v, "SourceAlpha")) return .source_alpha;
    var i = names.len;
    while (i > 0) {
        i -= 1;
        if (names[i]) |nm| if (std.mem.eql(u8, nm, v)) return .{ .result = @intCast(i) };
    }
    const Other = enum { BackgroundImage, BackgroundAlpha, FillPaint, StrokePaint };
    if (std.meta.stringToEnum(Other, v) != null) return null;
    return .previous;
}

/// Deviations along the user space's axes as the document's: each
/// user axis's turned and scaled deviation projected on x and on y.
/// ponytail: exact for quarter turns, scales and flips; a blur turned
/// otherwise isn't separable, so it's taken as along the nearer axes.
fn blurAxes(t: Transform, d: [2]f32) [2]f32 {
    return .{ std.math.hypot(t.a * d[0], t.c * d[1]), std.math.hypot(t.b * d[0], t.d * d[1]) };
}

/// stdDeviation: one number for both axes or two; negative or not a
/// number is `d`... none.
fn deviation(attr: ?[]const u8, d: f32) [2]f32 {
    var sc: Scan = .{ .s = attr orelse return .{ d, d } };
    const x = sc.number() orelse return .{ d, d };
    const y = sc.number() orelse x;
    return .{ @max(0, x), @max(0, y) };
}

/// A vector (an offset) through `t`'s scale and turn, not its move.
fn along(t: Transform, x: f32, y: f32) Point {
    return .{ .x = t.a * x + t.c * y, .y = t.b * x + t.d * y };
}

/// flood-color and flood-opacity, from attributes or the style
/// attribute (which wins).
fn floodOf(n: *const xml.Node) Color {
    var c = black;
    var op: f32 = 1;
    if (n.attr("flood-color")) |v| c = colorOf(v) orelse c;
    if (n.attr("flood-opacity")) |v| op = opacityOf(v) orelse op;
    var it = std.mem.splitScalar(u8, n.attr("style") orelse "", ';');
    while (it.next()) |d| {
        const colon = std.mem.indexOfScalar(u8, d, ':') orelse continue;
        const name = trim(d[0..colon]);
        const v = trim(d[colon + 1 ..]);
        if (std.mem.eql(u8, name, "flood-color")) c = colorOf(v) orelse c;
        if (std.mem.eql(u8, name, "flood-opacity")) op = opacityOf(v) orelse op;
    }
    return fade(c, op);
}

/// The first of a list of lengths (x="10 20 30"), or null.
fn firstOf(attr: ?[]const u8, ref: f32) ?f32 {
    var it = std.mem.tokenizeAny(u8, attr orelse return null, ", \t\r\n");
    return length(it.next() orelse return null, ref);
}

/// The box around `b`'s corners through `t`.
fn docBox(b: Box, t: Transform) Box {
    const ps = [4]Point{
        t.apply(.{ .x = b.x, .y = b.y }),
        t.apply(.{ .x = b.x + b.w, .y = b.y }),
        t.apply(.{ .x = b.x, .y = b.y + b.h }),
        t.apply(.{ .x = b.x + b.w, .y = b.y + b.h }),
    };
    var x0 = ps[0].x;
    var y0 = ps[0].y;
    var x1 = x0;
    var y1 = y0;
    for (ps[1..]) |p| {
        x0 = @min(x0, p.x);
        y0 = @min(y0, p.y);
        x1 = @max(x1, p.x);
        y1 = @max(y1, p.y);
    }
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// A box in the document's space back in `t`'s user space (the box
/// around it there); null when `t` flattens it.
fn userBox(b: Box, t: Transform) ?Box {
    const det = t.a * t.d - t.b * t.c;
    if (!(@abs(det) > 1e-12) or !std.math.isFinite(det)) return null;
    const inv: Transform = .{
        .a = t.d / det,
        .b = -t.b / det,
        .c = -t.c / det,
        .d = t.a / det,
        .e = (t.c * t.f - t.d * t.e) / det,
        .f = (t.b * t.e - t.a * t.f) / det,
    };
    return docBox(b, inv);
}

/// The box around what `items` draw, in user space.
/// The shapes' bounds in `items`, masks' left out: geometry, as an
/// object bounding box is (SVG 2 §8.10), whatever clips or filters do.
fn geometryBounds(items: []const Item) ?Box {
    var box: ?Box = null;
    // Per open group: whether its mask's items are being read.
    // Nesting is far shallower (`max_groups` open); deeper ones untracked.
    var in_mask: [64]bool = undefined;
    var depth: usize = 0;
    var masked: usize = 0; // open groups reading their mask
    for (items) |it| switch (it) {
        .group => |g| {
            if (depth < in_mask.len) {
                in_mask[depth] = g.mask;
                if (g.mask) masked += 1;
            }
            depth += 1;
        },
        .end_mask => if (depth > 0 and depth <= in_mask.len and in_mask[depth - 1]) {
            in_mask[depth - 1] = false;
            masked -= 1;
        },
        .end => if (depth > 0) {
            depth -= 1;
            if (depth < in_mask.len and in_mask[depth]) masked -= 1;
        },
        .shape => |p| if (masked == 0) if (path.bounds(unstroked(p))) |b| {
            // Less the pixel of reach `bounds` pads with: geometry alone.
            const r: Box = .{ .x = b.x + 1, .y = b.y + 1, .w = @max(b.w - 2, 0), .h = @max(b.h - 2, 0) };
            box = if (box) |x| join(x, r) else r;
        },
    };
    return box;
}

fn unstroked(p: path.Path) path.Path {
    var q = p;
    q.stroke = null;
    return q;
}

/// A group's items past its mask's (up to its `end_mask`), if it has one.
fn contentOf(items: []const Item) []const Item {
    var depth: usize = 0;
    for (items, 0..) |it, i| switch (it) {
        .group => depth += 1,
        .end => depth -|= 1,
        .end_mask => if (depth == 0) return items[i + 1 ..],
        .shape => {},
    };
    return items;
}

fn itemsBounds(items: []const Item) ?Box {
    var box: ?Box = null;
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        const r: Box = switch (items[i]) {
            .shape => |p| if (path.bounds(p)) |b| .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h } else continue,
            // A group is its box: what's inside, its mask too, skipped.
            .group => |g| blk: {
                var depth: usize = 1;
                while (depth > 0 and i + 1 < items.len) {
                    i += 1;
                    switch (items[i]) {
                        .group => depth += 1,
                        .end => depth -= 1,
                        else => {},
                    }
                }
                break :blk g.box;
            },
            .end_mask, .end => continue,
        };
        box = if (box) |b| join(b, r) else r;
    }
    return box;
}

fn join(a: Box, b: Box) Box {
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    return .{ .x = x0, .y = y0, .w = @max(a.x + a.w, b.x + b.w) - x0, .h = @max(a.y + a.h, b.y + b.h) - y0 };
}

fn intersect(a: ?Box, b: Box) ?Box {
    const x = a orelse return null;
    const x0 = @max(x.x, b.x);
    const y0 = @max(x.y, b.y);
    const x1 = @min(x.x + x.w, b.x + b.w);
    const y1 = @min(x.y + x.h, b.y + b.h);
    if (!(x1 > x0 and y1 > y0)) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

fn mapSegment(s: Segment, t: Transform) Segment {
    return switch (s) {
        .move => |p| .{ .move = t.apply(p) },
        .line => |p| .{ .line = t.apply(p) },
        .quad => |q| .{ .quad = .{ .c = t.apply(q.c), .to = t.apply(q.to) } },
        .cubic => |c| .{ .cubic = .{ .c1 = t.apply(c.c1), .c2 = t.apply(c.c2), .to = t.apply(c.to) } },
        .close => .close,
    };
}

/// The box around a shape's points and control points.
// ponytail: control points can stand outside the curve, so a curved
// shape's box (for objectBoundingBox units) can be a little big; the
// curves' extrema would make it tight.
fn boundsOf(segs: []const Segment) ?Box {
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    for (segs) |s| {
        const pts: [3]?Point = switch (s) {
            .move, .line => |p| .{ p, null, null },
            .quad => |q| .{ q.c, q.to, null },
            .cubic => |c| .{ c.c1, c.c2, c.to },
            .close => .{ null, null, null },
        };
        for (pts) |o| if (o) |p| {
            x0 = @min(x0, p.x);
            y0 = @min(y0, p.y);
            x1 = @max(x1, p.x);
            y1 = @max(y1, p.y);
        };
    }
    if (!(x1 >= x0 and y1 >= y0)) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// `c` with its alpha times `alpha` (0–1).
fn fade(c: Color, alpha: f32) Color {
    var x = c;
    x.a = @intFromFloat(@round(@as(f32, @floatFromInt(c.a)) * std.math.clamp(alpha, 0, 1)));
    return x;
}

/// 0–1 as 0–255.
fn unit(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// Numbers in attribute values and path data: SVG's number grammar,
/// separated by whitespace and commas.
const Scan = struct {
    s: []const u8,
    i: usize = 0,

    fn space(sc: *Scan) void {
        while (sc.i < sc.s.len) : (sc.i += 1) switch (sc.s[sc.i]) {
            ' ', '\t', '\r', '\n', ',' => {},
            else => break,
        };
    }

    fn done(sc: *Scan) bool {
        sc.space();
        return sc.i >= sc.s.len;
    }

    /// The next number, or null (not moving) if there isn't one.
    fn number(sc: *Scan) ?f32 {
        sc.space();
        const start = sc.i;
        const end = numberEnd(sc.s, start) orelse return null;
        const v = std.fmt.parseFloat(f32, sc.s[start..end]) catch return null;
        if (!std.math.isFinite(v)) return null;
        sc.i = end;
        return v;
    }

    /// An arc flag: one character, 0 or 1.
    fn flag(sc: *Scan) ?bool {
        sc.space();
        if (sc.i >= sc.s.len) return null;
        const c = sc.s[sc.i];
        if (c != '0' and c != '1') return null;
        sc.i += 1;
        return c == '1';
    }
};

/// Where the number starting at `i` ends, or null if none starts there.
fn numberEnd(s: []const u8, start: usize) ?usize {
    var i = start;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    const d0 = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    var digits = i > d0;
    if (i < s.len and s[i] == '.') {
        const f0 = i + 1;
        var j = f0;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        if (j > f0 or digits) {
            digits = digits or j > f0;
            i = j;
        }
    }
    if (!digits) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        const e0 = j;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        if (j > e0) i = j;
    }
    return i;
}

/// A plain number, nothing after it.
fn numberOf(s: []const u8) ?f32 {
    var sc: Scan = .{ .s = trim(s) };
    const v = sc.number() orelse return null;
    return if (sc.i == sc.s.len) v else null;
}

/// A number or a percentage, as a fraction (50% and 0.5 alike).
fn fraction(s: []const u8) ?f32 {
    const t = trim(s);
    if (std.mem.endsWith(u8, t, "%")) return (numberOf(t[0 .. t.len - 1]) orelse return null) / 100;
    return numberOf(t);
}

fn opacityOf(s: []const u8) ?f32 {
    return std.math.clamp(fraction(s) orelse return null, 0, 1);
}

fn ruleOf(s: []const u8) ?path.FillRule {
    if (std.mem.eql(u8, s, "nonzero")) return .non_zero;
    if (std.mem.eql(u8, s, "evenodd")) return .even_odd;
    return null;
}

/// A length in user units (px); percentages of `ref`.
fn length(s: []const u8, ref: f32) ?f32 {
    const t = trim(s);
    var sc: Scan = .{ .s = t };
    if (t.len > 0 and t[0] == ',') return null;
    const v = sc.number() orelse return null;
    const unit_name = t[sc.i..];
    const per: f32 = if (unit_name.len == 0 or std.mem.eql(u8, unit_name, "px")) 1 else if (std.mem.eql(u8, unit_name, "%")) ref / 100 else if (std.mem.eql(u8, unit_name, "pt")) 4.0 / 3.0 else if (std.mem.eql(u8, unit_name, "pc")) 16 else if (std.mem.eql(u8, unit_name, "mm")) 96.0 / 25.4 else if (std.mem.eql(u8, unit_name, "cm")) 96.0 / 2.54 else if (std.mem.eql(u8, unit_name, "in")) 96 else if (std.mem.eql(u8, unit_name, "em")) 16 else if (std.mem.eql(u8, unit_name, "ex")) 8 else return null;
    const r = v * per;
    return if (std.math.isFinite(r)) r else null;
}

/// A font size: a length, em and ex of the parent's size, as % is.
fn fontSize(s: []const u8, parent: f32) ?f32 {
    const t = trim(s);
    for ([_]struct { []const u8, f32 }{ .{ "em", 1 }, .{ "ex", 0.5 } }) |u| if (std.mem.endsWith(u8, t, u[0])) {
        const v = length(t[0 .. t.len - u[0].len], 0) orelse return null;
        const r = v * u[1] * parent;
        return if (std.math.isFinite(r)) r else null;
    };
    return length(t, parent);
}

/// A length that isn't a percentage (the root's width and height).
fn absolute(s: []const u8) ?f32 {
    if (std.mem.endsWith(u8, trim(s), "%")) return null;
    const v = length(s, 0) orelse return null;
    return if (v > 0) v else null;
}

/// A viewBox: four numbers, a positive size.
fn boxOf(s: []const u8) ?Box {
    var sc: Scan = .{ .s = s };
    var v: [4]f32 = undefined;
    for (&v) |*x| x.* = sc.number() orelse return null;
    if (!sc.done() or !(v[2] > 0 and v[3] > 0)) return null;
    return .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] };
}

fn fitOf(s: []const u8) Fit {
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
    const a = it.next() orelse return .{};
    if (std.mem.eql(u8, a, "none")) return .{ .alignment = null };
    if (a.len != 8 or a[0] != 'x' or a[4] != 'Y') return .{};
    const pos = struct {
        fn f(p: []const u8) ?f32 {
            if (std.mem.eql(u8, p, "Min")) return 0;
            if (std.mem.eql(u8, p, "Mid")) return 0.5;
            if (std.mem.eql(u8, p, "Max")) return 1;
            return null;
        }
    }.f;
    const ax = pos(a[1..4]) orelse return .{};
    const ay = pos(a[5..8]) orelse return .{};
    const slice = if (it.next()) |m| std.mem.eql(u8, m, "slice") else false;
    return .{ .alignment = .{ ax, ay }, .slice = slice };
}

/// The id in `url(#id)`, or null.
fn urlId(s: []const u8) ?[]const u8 {
    const t = trim(s);
    if (!std.mem.startsWith(u8, t, "url(")) return null;
    const close = std.mem.indexOfScalar(u8, t, ')') orelse return null;
    const inner = std.mem.trim(u8, t[4..close], " \t\r\n\"'");
    if (inner.len < 2 or inner[0] != '#') return null;
    return inner[1..];
}

/// A paint value; null when it isn't one.
fn paintOf(s: []const u8) ?Paint {
    const t = trim(s);
    if (std.mem.eql(u8, t, "none")) return .none;
    if (std.ascii.eqlIgnoreCase(t, "currentColor")) return .current;
    if (std.mem.startsWith(u8, t, "url(")) {
        const id = urlId(t) orelse return null;
        const rest = trim(t[(std.mem.indexOfScalar(u8, t, ')') orelse return null) + 1 ..]);
        // A fallback is a plain paint: another url() isn't one, rejected
        // before it's read (so a chain of them can't recurse).
        if (std.mem.startsWith(u8, rest, "url(")) return null;
        const fallback: Paint.Fallback = if (rest.len == 0) .none else switch (paintOf(rest) orelse return null) {
            .none => .none,
            .current => .current,
            .color => |c| .{ .color = c },
            .url => return null,
        };
        return .{ .url = .{ .id = id, .fallback = fallback } };
    }
    return .{ .color = colorOf(t) orelse return null };
}

/// A CSS color: #rgb, #rgba, #rrggbb, #rrggbbaa, rgb()/rgba(), hsl()/
/// hsla(), a named color, transparent.
fn colorOf(s: []const u8) ?Color {
    const t = trim(s);
    if (t.len == 0) return null;
    if (t[0] == '#') {
        const h = t[1..];
        const v = std.fmt.parseInt(u32, h, 16) catch return null;
        if (h[0] == '+' or h[0] == '-') return null;
        return switch (h.len) {
            3 => Color.hex(@intCast((v >> 8) * 0x110000 + (v >> 4 & 0xf) * 0x1100 + (v & 0xf) * 0x11)),
            4 => Color.hexa((v >> 12) * 0x11000000 + (v >> 8 & 0xf) * 0x110000 + (v >> 4 & 0xf) * 0x1100 + (v & 0xf) * 0x11),
            6 => Color.hex(@intCast(v)),
            8 => Color.hexa(v),
            else => null,
        };
    }
    const open = std.mem.indexOfScalar(u8, t, '(') orelse {
        if (std.ascii.eqlIgnoreCase(t, "transparent")) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
        return Color.hex(named.get(t) orelse return null);
    };
    if (t[t.len - 1] != ')') return null;
    const fname = t[0..open];
    var args: [4][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, t[open + 1 .. t.len - 1], ", \t\r\n/");
    while (it.next()) |x| {
        if (n == 4) return null;
        args[n] = x;
        n += 1;
    }
    if (n < 3) return null;
    const alpha: f32 = if (n == 4) opacityOf(args[3]) orelse return null else 1;
    const channel = struct {
        fn f(x: []const u8) ?u8 {
            const v: f32 = if (std.mem.endsWith(u8, x, "%")) (numberOf(x[0 .. x.len - 1]) orelse return null) * 2.55 else numberOf(x) orelse return null;
            return @intFromFloat(@round(std.math.clamp(v, 0, 255)));
        }
    }.f;
    if (std.ascii.eqlIgnoreCase(fname, "rgb") or std.ascii.eqlIgnoreCase(fname, "rgba")) {
        return .{ .r = channel(args[0]) orelse return null, .g = channel(args[1]) orelse return null, .b = channel(args[2]) orelse return null, .a = unit(alpha) };
    }
    if (std.ascii.eqlIgnoreCase(fname, "hsl") or std.ascii.eqlIgnoreCase(fname, "hsla")) {
        const hs = if (std.mem.endsWith(u8, args[0], "deg")) args[0][0 .. args[0].len - 3] else args[0];
        const h = numberOf(hs) orelse return null;
        if (!std.mem.endsWith(u8, args[1], "%") or !std.mem.endsWith(u8, args[2], "%")) return null;
        const sat = std.math.clamp(fraction(args[1]) orelse return null, 0, 1);
        const l = std.math.clamp(fraction(args[2]) orelse return null, 0, 1);
        // CSS Color 4's hslToRgb.
        const k = struct {
            fn f(nn: f32, hh: f32, ss: f32, ll: f32) u8 {
                const kk = @mod(nn + hh / 30, 12);
                const a = ss * @min(ll, 1 - ll);
                return @intFromFloat(@round(255 * (ll - a * @max(-1, @min(kk - 3, @min(9 - kk, 1))))));
            }
        }.f;
        const hh = @mod(h, 360);
        return .{ .r = k(0, hh, sat, l), .g = k(8, hh, sat, l), .b = k(4, hh, sat, l), .a = unit(alpha) };
    }
    return null;
}

/// CSS Color 4's named colors (XPM's too, #973).
pub const named = std.StaticStringMapWithEql(u24, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{ "aliceblue", 0xf0f8ff },
    .{ "antiquewhite", 0xfaebd7 },
    .{ "aqua", 0x00ffff },
    .{ "aquamarine", 0x7fffd4 },
    .{ "azure", 0xf0ffff },
    .{ "beige", 0xf5f5dc },
    .{ "bisque", 0xffe4c4 },
    .{ "black", 0x000000 },
    .{ "blanchedalmond", 0xffebcd },
    .{ "blue", 0x0000ff },
    .{ "blueviolet", 0x8a2be2 },
    .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 },
    .{ "cadetblue", 0x5f9ea0 },
    .{ "chartreuse", 0x7fff00 },
    .{ "chocolate", 0xd2691e },
    .{ "coral", 0xff7f50 },
    .{ "cornflowerblue", 0x6495ed },
    .{ "cornsilk", 0xfff8dc },
    .{ "crimson", 0xdc143c },
    .{ "cyan", 0x00ffff },
    .{ "darkblue", 0x00008b },
    .{ "darkcyan", 0x008b8b },
    .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 },
    .{ "darkgreen", 0x006400 },
    .{ "darkgrey", 0xa9a9a9 },
    .{ "darkkhaki", 0xbdb76b },
    .{ "darkmagenta", 0x8b008b },
    .{ "darkolivegreen", 0x556b2f },
    .{ "darkorange", 0xff8c00 },
    .{ "darkorchid", 0x9932cc },
    .{ "darkred", 0x8b0000 },
    .{ "darksalmon", 0xe9967a },
    .{ "darkseagreen", 0x8fbc8f },
    .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f },
    .{ "darkslategrey", 0x2f4f4f },
    .{ "darkturquoise", 0x00ced1 },
    .{ "darkviolet", 0x9400d3 },
    .{ "deeppink", 0xff1493 },
    .{ "deepskyblue", 0x00bfff },
    .{ "dimgray", 0x696969 },
    .{ "dimgrey", 0x696969 },
    .{ "dodgerblue", 0x1e90ff },
    .{ "firebrick", 0xb22222 },
    .{ "floralwhite", 0xfffaf0 },
    .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff },
    .{ "gainsboro", 0xdcdcdc },
    .{ "ghostwhite", 0xf8f8ff },
    .{ "gold", 0xffd700 },
    .{ "goldenrod", 0xdaa520 },
    .{ "gray", 0x808080 },
    .{ "green", 0x008000 },
    .{ "greenyellow", 0xadff2f },
    .{ "grey", 0x808080 },
    .{ "honeydew", 0xf0fff0 },
    .{ "hotpink", 0xff69b4 },
    .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 },
    .{ "ivory", 0xfffff0 },
    .{ "khaki", 0xf0e68c },
    .{ "lavender", 0xe6e6fa },
    .{ "lavenderblush", 0xfff0f5 },
    .{ "lawngreen", 0x7cfc00 },
    .{ "lemonchiffon", 0xfffacd },
    .{ "lightblue", 0xadd8e6 },
    .{ "lightcoral", 0xf08080 },
    .{ "lightcyan", 0xe0ffff },
    .{ "lightgoldenrodyellow", 0xfafad2 },
    .{ "lightgray", 0xd3d3d3 },
    .{ "lightgreen", 0x90ee90 },
    .{ "lightgrey", 0xd3d3d3 },
    .{ "lightpink", 0xffb6c1 },
    .{ "lightsalmon", 0xffa07a },
    .{ "lightseagreen", 0x20b2aa },
    .{ "lightskyblue", 0x87cefa },
    .{ "lightslategray", 0x778899 },
    .{ "lightslategrey", 0x778899 },
    .{ "lightsteelblue", 0xb0c4de },
    .{ "lightyellow", 0xffffe0 },
    .{ "lime", 0x00ff00 },
    .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 },
    .{ "magenta", 0xff00ff },
    .{ "maroon", 0x800000 },
    .{ "mediumaquamarine", 0x66cdaa },
    .{ "mediumblue", 0x0000cd },
    .{ "mediumorchid", 0xba55d3 },
    .{ "mediumpurple", 0x9370db },
    .{ "mediumseagreen", 0x3cb371 },
    .{ "mediumslateblue", 0x7b68ee },
    .{ "mediumspringgreen", 0x00fa9a },
    .{ "mediumturquoise", 0x48d1cc },
    .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 },
    .{ "mintcream", 0xf5fffa },
    .{ "mistyrose", 0xffe4e1 },
    .{ "moccasin", 0xffe4b5 },
    .{ "navajowhite", 0xffdead },
    .{ "navy", 0x000080 },
    .{ "oldlace", 0xfdf5e6 },
    .{ "olive", 0x808000 },
    .{ "olivedrab", 0x6b8e23 },
    .{ "orange", 0xffa500 },
    .{ "orangered", 0xff4500 },
    .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa },
    .{ "palegreen", 0x98fb98 },
    .{ "paleturquoise", 0xafeeee },
    .{ "palevioletred", 0xdb7093 },
    .{ "papayawhip", 0xffefd5 },
    .{ "peachpuff", 0xffdab9 },
    .{ "peru", 0xcd853f },
    .{ "pink", 0xffc0cb },
    .{ "plum", 0xdda0dd },
    .{ "powderblue", 0xb0e0e6 },
    .{ "purple", 0x800080 },
    .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xff0000 },
    .{ "rosybrown", 0xbc8f8f },
    .{ "royalblue", 0x4169e1 },
    .{ "saddlebrown", 0x8b4513 },
    .{ "salmon", 0xfa8072 },
    .{ "sandybrown", 0xf4a460 },
    .{ "seagreen", 0x2e8b57 },
    .{ "seashell", 0xfff5ee },
    .{ "sienna", 0xa0522d },
    .{ "silver", 0xc0c0c0 },
    .{ "skyblue", 0x87ceeb },
    .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 },
    .{ "slategrey", 0x708090 },
    .{ "snow", 0xfffafa },
    .{ "springgreen", 0x00ff7f },
    .{ "steelblue", 0x4682b4 },
    .{ "tan", 0xd2b48c },
    .{ "teal", 0x008080 },
    .{ "thistle", 0xd8bfd8 },
    .{ "tomato", 0xff6347 },
    .{ "turquoise", 0x40e0d0 },
    .{ "violet", 0xee82ee },
    .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff },
    .{ "whitesmoke", 0xf5f5f5 },
    .{ "yellow", 0xffff00 },
    .{ "yellowgreen", 0x9acd32 },
});

/// A transform list: matrix, translate, scale, rotate, skewX, skewY,
/// the first outermost. Identity when it isn't one.
fn transformOf(s: []const u8) Transform {
    var t: Transform = .identity;
    var i: usize = 0;
    while (true) {
        while (i < s.len and (std.ascii.isWhitespace(s[i]) or s[i] == ',')) i += 1;
        if (i >= s.len) return t;
        const n0 = i;
        while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
        const name = s[n0..i];
        while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
        if (i >= s.len or s[i] != '(') return .identity;
        const close = std.mem.indexOfScalarPos(u8, s, i, ')') orelse return .identity;
        var sc: Scan = .{ .s = s[i + 1 .. close] };
        var v: [6]f32 = undefined;
        var n: usize = 0;
        while (sc.number()) |x| {
            if (n == 6) return .identity;
            v[n] = x;
            n += 1;
        }
        if (!sc.done()) return .identity;
        i = close + 1;
        const rad = std.math.pi / 180.0;
        const m: Transform = if (std.mem.eql(u8, name, "matrix") and n == 6)
            .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] }
        else if (std.mem.eql(u8, name, "translate") and (n == 1 or n == 2))
            .translation(v[0], if (n == 2) v[1] else 0)
        else if (std.mem.eql(u8, name, "scale") and (n == 1 or n == 2))
            .scaling(v[0], if (n == 2) v[1] else v[0])
        else if (std.mem.eql(u8, name, "rotate") and n == 1)
            rotationDeg(v[0])
        else if (std.mem.eql(u8, name, "rotate") and n == 3)
            Transform.translation(-v[1], -v[2]).then(rotationDeg(v[0])).then(.translation(v[1], v[2]))
        else if (std.mem.eql(u8, name, "skewX") and n == 1)
            .{ .c = @tan(v[0] * rad) }
        else if (std.mem.eql(u8, name, "skewY") and n == 1)
            .{ .b = @tan(v[0] * rad) }
        else
            return .identity;
        t = m.then(t);
    }
}

/// A rotation by `deg` degrees; quarter turns exact (cos 90° in floats
/// is -4.4e-8, not 0: a generated icon would carry it).
fn rotationDeg(deg: f32) Transform {
    if (@abs(deg) < 1e9 and @mod(deg, 90) == 0) {
        const q: i64 = @mod(@as(i64, @intFromFloat(deg / 90)), 4);
        const cos: f32 = switch (q) {
            0 => 1,
            2 => -1,
            else => 0,
        };
        const sin: f32 = switch (q) {
            1 => 1,
            3 => -1,
            else => 0,
        };
        return .{ .a = cos, .b = sin, .c = -sin, .d = cos };
    }
    return .rotation(deg * (std.math.pi / 180.0));
}

/// Path data (`d`) into `b`. A mistake ends the path there, keeping
/// what came before (SVG's error handling).
/// Path data into `b`, which never holds more than `limit` segments: a
/// command that could pass it (an arc counts as four) is `TooLarge`
/// before it's added, so a normal return is within it.
pub fn pathData(b: *path.Builder, d: []const u8, limit: usize) Error!void {
    var sc: Scan = .{ .s = d };
    var cmd: u8 = 0;
    // The last curve's control point, for S and T.
    var last: enum { other, cubic, quad } = .other;
    var ctrl: Point = .{ .x = 0, .y = 0 };
    while (!sc.done()) {
        const c = sc.s[sc.i];
        if (std.ascii.isAlphabetic(c)) {
            if (std.mem.indexOfScalar(u8, "MmLlHhVvCcSsQqTtAaZz", c) == null) return;
            if (cmd == 0 and c != 'M' and c != 'm') return;
            cmd = c;
            sc.i += 1;
        } else if (cmd == 0 or cmd == 'Z' or cmd == 'z') return;
        const rel = std.ascii.isLower(cmd);
        const cur = b.cur;
        const P = struct {
            fn at(s: *Scan, r: bool, from: Point) ?Point {
                const x = s.number() orelse return null;
                const y = s.number() orelse return null;
                return if (r) .{ .x = from.x + x, .y = from.y + y } else .{ .x = x, .y = y };
            }
        };
        var kind: @TypeOf(last) = .other;
        const need: usize = if (std.ascii.toUpper(cmd) == 'A') 4 else 1;
        if (b.segments.items.len + need > limit) return error.TooLarge;
        switch (std.ascii.toUpper(cmd)) {
            'M' => {
                try b.moveTo(P.at(&sc, rel, cur) orelse return);
                // Pairs after a move are lines.
                cmd = if (rel) 'l' else 'L';
            },
            'L' => try b.lineTo(P.at(&sc, rel, cur) orelse return),
            'H' => {
                const x = sc.number() orelse return;
                try b.lineTo(.{ .x = if (rel) cur.x + x else x, .y = cur.y });
            },
            'V' => {
                const y = sc.number() orelse return;
                try b.lineTo(.{ .x = cur.x, .y = if (rel) cur.y + y else y });
            },
            'C' => {
                const c1 = P.at(&sc, rel, cur) orelse return;
                const c2 = P.at(&sc, rel, cur) orelse return;
                const p = P.at(&sc, rel, cur) orelse return;
                try b.cubicTo(c1, c2, p);
                ctrl = c2;
                kind = .cubic;
            },
            'S' => {
                const c1: Point = if (last == .cubic) .{ .x = 2 * cur.x - ctrl.x, .y = 2 * cur.y - ctrl.y } else cur;
                const c2 = P.at(&sc, rel, cur) orelse return;
                const p = P.at(&sc, rel, cur) orelse return;
                try b.cubicTo(c1, c2, p);
                ctrl = c2;
                kind = .cubic;
            },
            'Q' => {
                const q = P.at(&sc, rel, cur) orelse return;
                const p = P.at(&sc, rel, cur) orelse return;
                try b.quadTo(q, p);
                ctrl = q;
                kind = .quad;
            },
            'T' => {
                const q: Point = if (last == .quad) .{ .x = 2 * cur.x - ctrl.x, .y = 2 * cur.y - ctrl.y } else cur;
                const p = P.at(&sc, rel, cur) orelse return;
                try b.quadTo(q, p);
                ctrl = q;
                kind = .quad;
            },
            'A' => {
                const rx = sc.number() orelse return;
                const ry = sc.number() orelse return;
                const rot = sc.number() orelse return;
                const large = sc.flag() orelse return;
                const sweep = sc.flag() orelse return;
                const p = P.at(&sc, rel, cur) orelse return;
                try b.arcTo(rx, ry, rot, large, sweep, p);
            },
            'Z' => try b.close(),
            else => unreachable,
        }
        last = kind;
    }
}

/// Adds draw commands to a DrawList (for tests).
const ListSink = struct {
    list: *DrawList,
    pub fn draw(s: ListSink, c: DrawList.Command) !void {
        try s.list.add(testing.allocator, c);
    }
};

/// Draws `source` into a `size`×`size` black bitmap; the caller frees
/// the pixels.
fn render(source: []const u8, size: usize) ![]u32 {
    const al = testing.allocator;
    var doc = try parse(al, source, .{});
    defer doc.deinit();
    var list: DrawList = .{};
    defer list.deinit(al);
    const s: f32 = @floatFromInt(size);
    try doc.draw(.{ .x = 0, .y = 0, .w = s, .h = s }, ListSink{ .list = &list });
    const px = try al.alloc(u32, size * size);
    errdefer al.free(px);
    @memset(px, 0xff000000);
    var b: Bitmap = .{ .pixels = px, .width = @intCast(size), .height = @intCast(size), .stride = size };
    var r = try Rasterizer.init(al, 1, 1);
    defer r.deinit(al);
    var cache = GlyphCache.init(al, 1 << 16);
    defer cache.deinit();
    try software.render(al, list.commands.items, &b, &r, &cache);
    return px;
}

/// The pixels as text, one row a line: '#' white, '.' black, '+' other.
fn picture(px: []const u32, size: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..size) |y| {
        for (0..size) |x| try out.append(testing.allocator, switch (px[y * size + x]) {
            0xffffffff => '#',
            0xff000000 => '.',
            else => '+',
        });
        try out.append(testing.allocator, '\n');
    }
    return out.toOwnedSlice(testing.allocator);
}

fn expectPicture(source: []const u8, size: usize, want: []const u8) !void {
    const px = try render(source, size);
    defer testing.allocator.free(px);
    const got = try picture(px, size);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "a rect in its color; the document's own size scaled to the rect drawn into" {
    try expectPicture(
        \\<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"><rect x="1" y="1" width="2" height="1" fill="#fff"/></svg>
    , 8,
        \\........
        \\........
        \\..####..
        \\..####..
        \\........
        \\........
        \\........
        \\........
        \\
    );
}

test "viewBox: scaled to fit, centered (xMidYMid meet); none stretches; slice fills" {
    const src = "<svg viewBox='0 0 4 2' preserveAspectRatio='{s}'><rect width='4' height='2' fill='white'/></svg>";
    var buf: [200]u8 = undefined;
    try expectPicture(try std.fmt.bufPrint(&buf, src, .{"xMidYMid"}), 4,
        \\....
        \\####
        \\####
        \\....
        \\
    );
    try expectPicture(try std.fmt.bufPrint(&buf, src, .{"xMinYMin meet"}), 4,
        \\####
        \\####
        \\....
        \\....
        \\
    );
    try expectPicture(try std.fmt.bufPrint(&buf, src, .{"none"}), 4,
        \\####
        \\####
        \\####
        \\####
        \\
    );
}

test "path data: every command, relative and absolute, implicit repeats, packed numbers" {
    const al = testing.allocator;
    var b: path.Builder = .init(al);
    defer b.deinit();
    try pathData(&b, "M1 2L3,4h1v-1zm.5.5l1e1-2 3 4H0V0C1 1 2 2 3 3S5 5 6 6Q1 1 2 2T4 4A1 1 0 0110 10", std.math.maxInt(usize));
    const s = b.segments.items;
    try testing.expectEqual(path.Segment{ .move = .{ .x = 1, .y = 2 } }, s[0]);
    try testing.expectEqual(path.Segment{ .line = .{ .x = 3, .y = 4 } }, s[1]);
    try testing.expectEqual(path.Segment{ .line = .{ .x = 4, .y = 4 } }, s[2]);
    try testing.expectEqual(path.Segment{ .line = .{ .x = 4, .y = 3 } }, s[3]);
    try testing.expect(s[4] == .close);
    // After z the subpath starts again at (1, 2): m.5.5 is from there.
    try testing.expectEqual(path.Segment{ .move = .{ .x = 1.5, .y = 2.5 } }, s[5]);
    try testing.expectEqual(path.Segment{ .line = .{ .x = 11.5, .y = 0.5 } }, s[6]);
    try testing.expectEqual(path.Segment{ .line = .{ .x = 14.5, .y = 4.5 } }, s[7]); // implicit l
    try testing.expectEqual(path.Segment{ .line = .{ .x = 0, .y = 4.5 } }, s[8]);
    try testing.expectEqual(path.Segment{ .line = .{ .x = 0, .y = 0 } }, s[9]);
    // S reflects the last control point (2, 2) about (3, 3): (4, 4).
    try testing.expectEqual(path.Segment{ .cubic = .{ .c1 = .{ .x = 4, .y = 4 }, .c2 = .{ .x = 5, .y = 5 }, .to = .{ .x = 6, .y = 6 } } }, s[11]);
    // T reflects (1, 1) about (2, 2): (3, 3).
    try testing.expectEqual(path.Segment{ .quad = .{ .c = .{ .x = 3, .y = 3 }, .to = .{ .x = 4, .y = 4 } } }, s[13]);
    // The arc's flags packed with no space ("0110 10": 0, 1, 10, 10).
    try testing.expect(s[s.len - 1] == .cubic);
    try testing.expectEqual(path.Point{ .x = 10, .y = 10 }, s[s.len - 1].cubic.to);
    // An error stops the path there; what came before stays.
    b.segments.clearRetainingCapacity();
    try pathData(&b, "M1 1L2 2L3 x L4 4", std.math.maxInt(usize));
    try testing.expectEqual(2, b.segments.items.len);
    b.segments.clearRetainingCapacity();
    try pathData(&b, "L1 1", std.math.maxInt(usize)); // must start with M
    // A normal return is within the limit: two segments don't fit one.
    var lim: path.Builder = .init(testing.allocator);
    defer lim.deinit();
    try testing.expectError(error.TooLarge, pathData(&lim, "M0,0 L1,1", 1));
    try testing.expect(lim.segments.items.len <= 1);
    lim.segments.clearRetainingCapacity();
    try pathData(&lim, "M0,0 L1,1", 2);
    try testing.expectEqual(@as(usize, 2), lim.segments.items.len);
    try testing.expectEqual(0, b.segments.items.len);
}

test "colors: hex, rgb(), named, transparent, none, currentColor" {
    try testing.expectEqual(Paint{ .color = Color.hex(0xff0000) }, paintOf("#f00").?);
    try testing.expectEqual(Paint{ .color = Color.hexa(0x11223344) }, paintOf("#11223344").?);
    try testing.expectEqual(Paint{ .color = Color.hex(0x0000ff) }, paintOf("rgb(0, 0, 255)").?);
    try testing.expectEqual(Paint{ .color = Color.hexa(0xff000080) }, paintOf("rgba(100%,0%,0%,.5)").?);
    try testing.expectEqual(Paint{ .color = Color.hexa(0x00ff0080) }, paintOf("rgb(0 255 0 / 50%)").?);
    try testing.expectEqual(Paint{ .color = Color.hex(0x6495ed) }, paintOf("CornflowerBlue").?);
    try testing.expectEqual(Paint{ .color = Color.hexa(0x00000000) }, paintOf("transparent").?);
    try testing.expectEqual(Paint.none, paintOf("none").?);
    try testing.expectEqual(Paint.current, paintOf("currentColor").?);
    try testing.expectEqualStrings("g", paintOf("url(#g) red").?.url.id);
    try testing.expectEqual(null, paintOf("#ggg"));
    try testing.expectEqual(null, paintOf("notacolor"));
}

test "quarter turns are exact" {
    try std.testing.expectEqual(Transform{ .a = 0, .b = 1, .c = -1, .d = 0 }, transformOf("rotate(90)"));
    try std.testing.expectEqual(Transform{ .a = -1, .b = 0, .c = 0, .d = -1 }, transformOf("rotate(-180)"));
    try std.testing.expectEqual(Transform{ .a = 0, .b = -1, .c = 1, .d = 0, .e = 0, .f = 24 }, transformOf("rotate(270 12 12)"));
}

test "a huge finite angle turns into finite coefficients" {
    const t = transformOf("rotate(2e38)");
    try testing.expect(std.math.isFinite(t.a) and std.math.isFinite(t.b) and std.math.isFinite(t.c) and std.math.isFinite(t.d));
}

test "transforms: each kind, in order" {
    const t = transformOf("translate(10 20) scale(2) rotate(90, 1, 1) skewX(0) matrix(1 0 0 1 3 4)");
    // (0, 0): +(3, 4), turned 90° about (1, 1) → (-2, 3), ×2, +(10, 20).
    const p = t.apply(.{ .x = 0, .y = 0 });
    try testing.expectApproxEqAbs(6, p.x, 1e-4);
    try testing.expectApproxEqAbs(26, p.y, 1e-4);
    // A bad transform is no transform.
    try testing.expectEqual(path.Transform.identity, transformOf("translate(1 2) bogus(3)"));
}

test "shapes: circle, ellipse, line, polygon, rounded rect" {
    try expectPicture(
        \\<svg viewBox="0 0 8 8">
        \\<circle cx="2" cy="2" r="1.5" fill="white"/>
        \\<line x1="0" y1="7.5" x2="8" y2="7.5" stroke="white"/>
        \\<polygon points="5,0 8,0 8,3 5,3" fill="white"/>
        \\</svg>
    , 8,
        \\++++.###
        \\+##+.###
        \\+##+.###
        \\++++....
        \\........
        \\........
        \\........
        \\########
        \\
    );
}

test "styles: inherited from groups, style declarations over attributes, display and visibility" {
    try expectPicture(
        \\<svg viewBox="0 0 4 2" fill="red">
        \\<g fill="white"><rect width="1" height="1"/><rect x="1" width="1" height="1" fill="black" style="fill: white !important"/></g>
        \\<rect x="2" width="1" height="1" fill="white" display="none"/>
        \\<g visibility="hidden"><rect x="3" width="1" height="1" fill="white"/><rect y="1" width="1" height="1" fill="white" visibility="visible"/></g>
        \\</svg>
    , 4,
        \\....
        \\##..
        \\#...
        \\....
        \\
    );
}

test "style sheets: type, class and id selectors by specificity, then the style attribute" {
    try expectPicture(
        \\<svg viewBox="0 0 4 2"><style><![CDATA[
        \\  /* a comment */ @media print { rect { fill: red } }
        \\  rect { fill: red }  .w, .x { fill: white } #b { fill: black } g rect { fill: red }
        \\  rect.k.w { fill: black }
        \\]]></style>
        \\<rect class="w" width="1" height="1"/><rect id="b" class="w" x="1" width="1" height="1"/>
        \\<rect class=" x  " x="2" width="1" height="1" fill="black"/><rect class="w" x="3" width="1" height="1" style="fill:black"/>
        \\<rect class="k w" y="1" width="1" height="1"/>
        \\</svg>
    , 4,
        \\....
        \\#.#.
        \\....
        \\....
        \\
    );
}

test "var() takes its fallback" {
    try expectPicture("<svg viewBox='0 0 2 2'><rect width='1' height='1' fill='var(--x, #fff)'/><rect x='1' width='1' height='1' fill='white' style='fill: var(--y)'/></svg>", 2,
        \\#.
        \\..
        \\
    );
}

test "linear gradients: object bounding box by default, stops, href" {
    const px = try render(
        \\<svg viewBox="0 0 8 8"><defs>
        \\<linearGradient id="a"><stop offset="0" stop-color="#000"/><stop offset="1" stop-color="#fff"/></linearGradient>
        \\<linearGradient id="b" href="#a" x1="1" x2="0"/>
        \\</defs>
        \\<rect width="8" height="4" fill="url(#a)"/><rect y="4" width="8" height="4" fill="url(#b)"/></svg>
    , 8);
    defer testing.allocator.free(px);
    const g = struct {
        fn of(p: u32) u32 {
            return p & 0xff;
        }
    }.of;
    try testing.expect(g(px[0]) < 0x20 and g(px[7]) > 0xe0 and g(px[3]) > g(px[2]));
    try testing.expect(g(px[5 * 8]) > 0xe0 and g(px[5 * 8 + 7]) < 0x20); // reversed by x1, x2
}

test "radial gradients and userSpaceOnUse" {
    const px = try render(
        \\<svg viewBox="0 0 8 8"><radialGradient id="r" gradientUnits="userSpaceOnUse" cx="4" cy="4" r="4">
        \\<stop offset="0" stop-color="white"/><stop offset="1" stop-color="black"/></radialGradient>
        \\<rect width="8" height="8" fill="url(#r)"/></svg>
    , 8);
    defer testing.allocator.free(px);
    try testing.expect(px[3 * 8 + 3] & 0xff > 0xc0);
    try testing.expect(px[0] & 0xff < 0x20);
}

test "clip paths, opacity, and use" {
    try expectPicture(
        \\<svg viewBox="0 0 8 8">
        \\<clipPath id="c"><rect x="0" y="0" width="2" height="2"/></clipPath>
        \\<rect id="r" width="4" height="4" fill="white" clip-path="url(#c)"/>
        \\<use href="#r" x="4"/>
        \\<g opacity="0.5"><rect y="6" width="8" height="2" fill="white"/><rect y="6" width="8" height="2" fill="white"/></g>
        \\</svg>
    , 8,
        \\##..##..
        \\##..##..
        \\........
        \\........
        \\........
        \\........
        \\++++++++
        \\++++++++
        \\
    );
    // Half opacity once, not twice over the overlap.
    const px = try render("<svg viewBox='0 0 1 1'><g opacity='.5'><rect width='1' height='1' fill='white'/><rect width='1' height='1' fill='white'/></g></svg>", 1);
    defer testing.allocator.free(px);
    const half = try render("<svg viewBox='0 0 1 1'><rect width='1' height='1' fill='white' fill-opacity='.5'/></svg>", 1);
    defer testing.allocator.free(half);
    try testing.expectEqual(half[0], px[0]);
}

test "use that refers to itself or loops is drawn once, not forever" {
    // g#a draws its rect, then itself once more through the use, whose
    // own use of #a is cut.
    try expectPicture(
        \\<svg viewBox="0 0 4 4"><g id="a"><rect width="1" height="1" fill="white"/><use href="#a" x="1"/></g><use id="b" href="#b"/></svg>
    , 4,
        \\##..
        \\....
        \\....
        \\....
        \\
    );
}

/// The draw list for `source` drawn into a `size` square.
fn commandsOf(doc: *const Document, size: f32, list: *DrawList) !void {
    try doc.draw(.{ .x = 0, .y = 0, .w = size, .h = size }, ListSink{ .list = list });
}

fn countGroups(list: *const DrawList) usize {
    var n: usize = 0;
    for (list.commands.items) |c| n += @intFromBool(c == .push_group);
    return n;
}

test "a group's layer covers only what it draws" {
    const al = testing.allocator;
    var doc = try parse(al, "<svg viewBox='0 0 100 100'><g opacity='.5'><rect x='10' y='20' width='5' height='5' fill='red'/><rect x='30' y='20' width='5' height='5' fill='red'/></g></svg>", .{});
    defer doc.deinit();
    var list: DrawList = .{};
    defer list.deinit(al);
    try commandsOf(&doc, 200, &list);
    const g = for (list.commands.items) |c| {
        if (c == .push_group) break c.push_group;
    } else return error.TestUnexpectedResult;
    // The rects span 10–35 × 20–25, times 2, a pixel or two of margin.
    try testing.expect(g.bounds.x >= 15 and g.bounds.x <= 20 and g.bounds.x + g.bounds.w >= 70 and g.bounds.x + g.bounds.w <= 75);
    try testing.expect(g.bounds.y >= 35 and g.bounds.y <= 40 and g.bounds.y + g.bounds.h >= 50 and g.bounds.y + g.bounds.h <= 55);
}

test "currentColor starts as the color the caller gives, until the document sets its own" {
    var doc = try parse(testing.allocator, "<svg viewBox='0 0 2 1'><rect width='1' height='1' fill='currentColor'/><rect x='1' width='1' height='1' fill='currentColor' color='#00f'/></svg>", .{ .color = .hex(0xff0000) });
    defer doc.deinit();
    try testing.expectEqual(Color.hex(0xff0000), doc.items[0].shape.paint.solid);
    try testing.expectEqual(Color.hex(0x0000ff), doc.items[1].shape.paint.solid);
}

test "opacity on a shape painted once is folded into its paint, not a group" {
    const al = testing.allocator;
    var doc = try parse(al, "<svg viewBox='0 0 4 4'><rect width='1' height='1' fill='white' opacity='.5'/><rect width='1' height='1' fill='white' stroke='red' opacity='.5'/></svg>", .{});
    defer doc.deinit();
    var list: DrawList = .{};
    defer list.deinit(al);
    try commandsOf(&doc, 4, &list);
    try testing.expectEqual(1, countGroups(&list)); // the second: fill and stroke
    const half = try render("<svg viewBox='0 0 1 1'><rect width='1' height='1' fill='white' opacity='.5'/></svg>", 1);
    defer al.free(half);
    const want = try render("<svg viewBox='0 0 1 1'><rect width='1' height='1' fill='white' fill-opacity='.5'/></svg>", 1);
    defer al.free(want);
    try testing.expectEqual(want[0], half[0]);
}

test "groups past the budget fold their opacity" {
    const al = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(al);
    try src.appendSlice(al, "<svg viewBox='0 0 4 4'>");
    for (0..50) |_| try src.appendSlice(al, "<g opacity='.5'><rect width='1' height='1' fill='white'/><rect width='1' height='1' fill='white'/></g>");
    try src.appendSlice(al, "</svg>");
    var doc = try parse(al, src.items, .{ .max_groups = 10 });
    defer doc.deinit();
    var list: DrawList = .{};
    defer list.deinit(al);
    try commandsOf(&doc, 4, &list);
    try testing.expectEqual(10, countGroups(&list));
}

test "a gradient's stops are read once and capped, however many shapes use it" {
    const al = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(al);
    try src.appendSlice(al, "<svg viewBox='0 0 4 4'><linearGradient id='g'>");
    for (0..2000) |_| try src.appendSlice(al, "<stop offset='.5' stop-color='red'/>");
    try src.appendSlice(al, "</linearGradient>");
    for (0..2000) |_| try src.appendSlice(al, "<rect width='1' height='1' fill='url(#g)'/>");
    try src.appendSlice(al, "</svg>");
    var doc = try parse(al, src.items, .{});
    defer doc.deinit();
    // About 3.2 MB here; stops copied per shape would be about 64 MB.
    // The bound leaves room for buffers the allocator can't grow in
    // place after other tests (#476).
    try testing.expect(doc.arena.queryCapacity() < 16 << 20);
    try testing.expect(doc.items[0].shape.paint.linear.gradient.stops.len <= max_stops);
    // Faded copies count against the segment budget.
    for (0..2000) |_| try src.insertSlice(al, src.items.len - "</svg>".len, "<rect width='1' height='1' fill='url(#g)' fill-opacity='.5'/>");
    try testing.expectError(error.TooLarge, parse(al, src.items, .{ .max_segments = 100_000 }));
}

test "var() nested deep doesn't overflow the stack" {
    const al = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(al);
    try src.appendSlice(al, "<svg viewBox='0 0 1 1'><rect width='1' height='1' fill='");
    for (0..400_000) |_| try src.appendSlice(al, "var(a,");
    try src.appendSlice(al, "white");
    for (0..400_000) |_| try src.append(al, ')');
    try src.appendSlice(al, "'/></svg>");
    var doc = try parse(al, src.items, .{});
    defer doc.deinit();
    try testing.expectEqual(Color.hex(0xffffff), doc.items[0].shape.paint.solid);
}

test "style sheets: at-rules skipped in one pass, rules and classes capped" {
    const al = testing.allocator;
    var css: std.ArrayList(u8) = .empty;
    defer css.deinit(al);
    for (0..200_000) |_| try css.appendSlice(al, "@a{}");
    try css.appendSlice(al, ".x{fill:red}");
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const rules = try sheet(arena.allocator(), css.items);
    try testing.expectEqual(1, rules.len);
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(al);
    for (0..max_rules + 100) |_| try many.appendSlice(al, "a,");
    try many.appendSlice(al, "a{fill:red} .a.b.c.d.e.f.g.h.i{fill:red}");
    const capped = try sheet(arena.allocator(), many.items);
    try testing.expectEqual(max_rules, capped.len);
    for (capped) |r| try testing.expect(r.classes.len <= max_classes);
}

test "a clip path in objectBoundingBox units: on a group it's ignored; its transform is in user units" {
    try expectPicture(
        \\<svg viewBox="0 0 8 8"><clipPath id="c" clipPathUnits="objectBoundingBox"><rect width=".5" height=".5"/></clipPath>
        \\<g clip-path="url(#c)"><rect width="8" height="1" fill="white"/></g></svg>
    , 8,
        \\########
        \\........
        \\........
        \\........
        \\........
        \\........
        \\........
        \\........
        \\
    );
    // The clip is the box's top-left quarter (0–4), moved 2 user units.
    try expectPicture(
        \\<svg viewBox="0 0 8 8"><clipPath id="c" clipPathUnits="objectBoundingBox" transform="translate(2 0)"><rect width=".5" height=".5"/></clipPath>
        \\<rect width="8" height="2" fill="white" clip-path="url(#c)"/></svg>
    , 8,
        \\..####..
        \\........
        \\........
        \\........
        \\........
        \\........
        \\........
        \\........
        \\
    );
}

test "sizes that overflow are no sizes" {
    try testing.expectEqual(null, absolute("1e38in"));
    try testing.expectEqual(null, length("1e38in", 0));
    var doc = try parse(testing.allocator, "<svg width='1e38in' height='1e38in'/>", .{});
    defer doc.deinit();
    try testing.expect(std.math.isFinite(doc.width) and std.math.isFinite(doc.height));
}

test "switch draws its first child; a negative dash list is invalid" {
    try expectPicture(
        \\<svg viewBox="0 0 2 2"><switch><rect width="1" height="1" fill="white"/><rect x="1" width="1" height="1" fill="white"/></switch>
        \\<g stroke-dasharray="1 1"><line x1="0" y1="1.5" x2="2" y2="1.5" stroke="white" stroke-dasharray="1 -1"/></g></svg>
    , 2,
        \\#.
        \\#.
        \\
    );
}

test "documents that aren't SVG are errors; so is too much" {
    const al = testing.allocator;
    try testing.expectError(error.Malformed, parse(al, "<html/>", .{}));
    try testing.expectError(error.Malformed, parse(al, "<svg>", .{}));
    try testing.expectError(error.Malformed, parse(al, "", .{}));
    // A use bomb: each level draws the one below ten times.
    var bomb: std.ArrayList(u8) = .empty;
    defer bomb.deinit(al);
    try bomb.appendSlice(al, "<svg><rect id='l0' width='1' height='1'/>");
    for (1..8) |i| {
        try bomb.print(al, "<g id='l{d}'>", .{i});
        for (0..10) |_| try bomb.print(al, "<use href='#l{d}'/>", .{i - 1});
        try bomb.appendSlice(al, "</g>");
    }
    try bomb.appendSlice(al, "</svg>");
    try testing.expectError(error.TooLarge, parse(al, bomb.items, .{ .max_shapes = 100_000 }));
}

test "every prefix and thousands of mutations: a document or an error, never a crash" {
    const al = testing.allocator;
    const seed =
        \\<svg viewBox="0 0 8 8" width="8"><defs><linearGradient id="a" gradientTransform="rotate(30)" spreadMethod="reflect"><stop offset=".2" stop-color="red" stop-opacity=".5"/><stop offset="1" style="stop-color:#0f0"/></linearGradient>
        \\<style>.k{fill:var(--q,#0f0)}rect.k#z{stroke:red}@media x{a{b:c}}/*c*/</style><radialGradient id="b" href="#a" fx="0.2" r="0.6"/><clipPath id="c" clipPathUnits="objectBoundingBox"><circle cx=".5" cy=".5" r=".5"/></clipPath></defs>
        \\<g transform="translate(1,1) scale(.9)" opacity=".7"><path d="M0 0L4 0Q6 2 4 4C2 6 1 5 0 4A2 2 0 1 1 0 0z" fill="url(#a)" stroke="url(#b)" stroke-width="0.5" stroke-dasharray="1 .5" stroke-linejoin="round"/>
        \\<rect id="z" class="k" x="1" y="1" width="3" height="2" rx="1" clip-path="url(#c)" fill="blue"/><polyline points="0,0 1,2 3,1" stroke="rgb(1,2,3)" fill="none"/><use href="#a"/></g></svg>
    ;
    var prng: std.Random.DefaultPrng = .init(2381);
    const r = prng.random();
    var work: [seed.len]u8 = undefined;
    var list: DrawList = .{};
    defer list.deinit(al);
    var px: [16 * 16]u32 = undefined;
    var bmp: Bitmap = .{ .pixels = &px, .width = 16, .height = 16, .stride = 16 };
    var ras = try Rasterizer.init(al, 1, 1);
    defer ras.deinit(al);
    var cache = GlyphCache.init(al, 1 << 16);
    defer cache.deinit();
    for (0..seed.len + 3000) |i| {
        const bytes = if (i < seed.len) seed[0..i] else blk: {
            @memcpy(&work, seed);
            for (0..1 + r.uintLessThan(usize, 4)) |_| work[r.uintLessThan(usize, work.len)] = switch (r.uintLessThan(u8, 3)) {
                0 => "0123456789.-e,#()% <>/\"'"[r.uintLessThan(usize, 24)],
                else => r.int(u8),
            };
            break :blk &work;
        };
        var doc = parse(al, bytes, .{}) catch continue;
        defer doc.deinit();
        list.clear();
        try doc.draw(.{ .x = 0, .y = 0, .w = 16, .h = 16 }, ListSink{ .list = &list });
        try software.render(al, list.commands.items, &bmp, &ras, &cache);
    }
}

test "review of #369: a long fallback chain of url() paints is no paint, without recursing" {
    const al = testing.allocator;
    var fill: std.ArrayList(u8) = .empty;
    defer fill.deinit(al);
    for (0..200_000) |_| try fill.appendSlice(al, "url(#a) ");
    try testing.expectEqual(null, paintOf(fill.items));
    const ok = paintOf("url(#g) red").?;
    try testing.expectEqualStrings("g", ok.url.id);
    try testing.expectEqual(null, paintOf("url(#g) url(#h)"));
}

test "review of #369: an outline stops at the segment budget before it's built" {
    const al = testing.allocator;
    var points: std.ArrayList(u8) = .empty;
    defer points.deinit(al);
    var d: std.ArrayList(u8) = .empty;
    defer d.deinit(al);
    try d.appendSlice(al, "M0 0");
    for (0..20_000) |_| {
        try points.appendSlice(al, "1 1 ");
        try d.appendSlice(al, "L1 1");
    }
    for ([_][]const u8{ "<polyline points='{s}'/>", "<path d='{s}'/>", "<clipPath id='c'><path d='{s}'/></clipPath><rect width='1' height='1' clip-path='url(#c)'/>" }, 0..) |shape, k| {
        const body = if (k == 0) points.items else d.items;
        const inner = try std.mem.replaceOwned(u8, al, shape, "{s}", body);
        defer al.free(inner);
        const src = try std.mem.concat(al, u8, &.{ "<svg viewBox='0 0 4 4'>", inner, "</svg>" });
        defer al.free(src);
        var counting = std.testing.FailingAllocator.init(al, .{});
        try testing.expectError(error.TooLarge, parse(counting.allocator(), src, .{ .max_segments = 10 }));
        // The source and the XML tree, not 20,000 segments.
        try testing.expect(counting.allocated_bytes < 6 * src.len + (64 << 10));
    }
}

test "review of #369: statement at-rules are skipped in one pass" {
    const al = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(al);
    try src.appendSlice(al, "<svg viewBox='0 0 1 1'><style>");
    for (0..20_000) |_| try src.appendSlice(al, "@import url(x.css);");
    try src.appendSlice(al, "@charset 'x';@media x{a{b:c}}rect{fill:#0f0}</style><rect width='1' height='1'/></svg>");
    var doc = try parse(al, src.items, .{});
    defer doc.deinit();
    try testing.expectEqual(Color.hex(0x00ff00), doc.items[0].shape.paint.solid);
}

test "review of #369: a stop's currentColor is the color its gradient inherits" {
    var doc = try parse(testing.allocator,
        \\<svg viewBox="0 0 1 1"><g color="red"><linearGradient id="a" color="lime"><stop stop-color="currentColor"/></linearGradient>
        \\<linearGradient id="b"><stop stop-color="currentColor"/></linearGradient></g>
        \\<rect width="1" height="1" fill="url(#a)"/><rect width="1" height="1" fill="url(#b)"/></svg>
    , .{});
    defer doc.deinit();
    try testing.expectEqual(Color.hex(0x00ff00), doc.items[0].shape.paint.solid);
    try testing.expectEqual(Color.hex(0xff0000), doc.items[1].shape.paint.solid);
}

test "review of #369: a use in a clip path clips by what it refers to, moved and transformed" {
    try expectPicture(
        \\<svg viewBox="0 0 8 8"><defs><rect id="r" width="2" height="2"/></defs>
        \\<clipPath id="c"><use href="#r" x="2" transform="translate(0 4)"/></clipPath>
        \\<rect width="8" height="8" fill="white" clip-path="url(#c)"/></svg>
    , 8,
        \\........
        \\........
        \\........
        \\........
        \\..##....
        \\..##....
        \\........
        \\........
        \\
    );
}

const bundled = @import("../font/bundled.zig");

test "masks: what they draw white shows, black hides, gray by its luminance" {
    try expectPicture(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><mask id="m"><rect width="4" height="8" fill="#fff"/></mask><rect width="8" height="8" fill="#fff" mask="url(#m)"/></svg>
    , 8,
        \\####....
        \\####....
        \\####....
        \\####....
        \\####....
        \\####....
        \\####....
        \\####....
        \\
    );
    const gray = try render(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><mask id="m" maskUnits="userSpaceOnUse" x="0" y="0" width="8" height="8"><rect width="8" height="8" fill="#808080"/></mask><rect width="8" height="8" fill="#fff" mask="url(#m)"/></svg>
    , 8);
    defer testing.allocator.free(gray);
    const half = try render(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><g opacity="0.502"><rect width="8" height="8" fill="#fff"/><rect width="1" height="1" fill="#fff"/></g></svg>
    , 8);
    defer testing.allocator.free(half);
    try testing.expectEqual(half[3 * 8 + 3], gray[3 * 8 + 3]);
    // The mask's region (in its user space here) cuts what shows.
    try expectPicture(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><mask id="m" maskUnits="userSpaceOnUse" x="2" y="0" width="2" height="8"><rect width="8" height="8" fill="#fff"/></mask><rect width="8" height="8" fill="#fff" mask="url(#m)"/></svg>
    , 8,
        \\..##....
        \\..##....
        \\..##....
        \\..##....
        \\..##....
        \\..##....
        \\..##....
        \\..##....
        \\
    );
}

test "filters: primitives read into steps, lengths in the document's units, results by name" {
    var doc = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20"><filter id="f">
        \\<feGaussianBlur stdDeviation="2 3" result="b"/><feOffset in="b" dx="1" dy="2"/>
        \\<feFlood flood-color="red" flood-opacity="0.5"/><feComposite operator="in" in2="SourceAlpha"/>
        \\<feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge>
        \\<feDropShadow dx="1" dy="1" stdDeviation="1" flood-color="#00f"/>
        \\</filter><g transform="scale(2)"><rect width="4" height="4" filter="url(#f)"/></g></svg>
    , .{});
    defer doc.deinit();
    const g = doc.items[0].group;
    // The region: the box 10% bigger each way, in the document's space.
    for ([_]f32{ g.box.x, g.box.y, g.box.w, g.box.h }, [_]f32{ -0.8, -0.8, 9.6, 9.6 }) |got, want|
        try testing.expectApproxEqAbs(want, got, 1e-4);
    const st = g.filter;
    try testing.expectEqual(6, st.len);
    try testing.expectEqual(DrawList.FilterInput.source, st[0].in);
    try testing.expectEqual(4, st[0].op.blur.x);
    try testing.expectEqual(6, st[0].op.blur.y);
    try testing.expectEqual(DrawList.FilterInput{ .result = 0 }, st[1].in);
    try testing.expectEqual(2, st[1].op.offset.x);
    try testing.expectEqual(4, st[1].op.offset.y);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0, .a = 128 }, st[2].op.flood);
    try testing.expectEqual(DrawList.CompositeOp.in, st[3].op.composite);
    try testing.expectEqual(DrawList.FilterInput.previous, st[3].in);
    try testing.expectEqual(DrawList.FilterInput.source_alpha, st[3].in2);
    try testing.expectEqual(2, st[4].op.merge.len);
    try testing.expectEqual(DrawList.FilterInput{ .result = 0 }, st[4].op.merge.inputs[0]);
    try testing.expectEqual(DrawList.FilterInput.source, st[4].op.merge.inputs[1]);
    try testing.expectEqual(2, st[5].op.drop_shadow.dx);
    try testing.expectEqual(2, st[5].op.drop_shadow.x);
    try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 255 }, st[5].op.drop_shadow.color);
    try testing.expect(doc.items[1] == .shape);
    try testing.expect(doc.items[2] == .end);
}

test "filters: a primitive not supported draws the element unfiltered; one with no primitives hides it" {
    var doc = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><filter id="f"><feColorMatrix type="saturate" values="0"/></filter><filter id="e"/><rect width="4" height="4" filter="url(#f)"/><rect width="4" height="4" filter="url(#e)"/></svg>
    , .{});
    defer doc.deinit();
    try testing.expectEqual(1, doc.items.len);
    try testing.expect(doc.items[0] == .shape);
}

test "a blur spreads past the shape, within the filter region" {
    const px = try render(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><filter id="f"><feGaussianBlur stdDeviation="1"/></filter><rect x="8" y="8" width="8" height="8" fill="#fff" filter="url(#f)"/></svg>
    , 24);
    defer testing.allocator.free(px);
    try testing.expect(px[12 * 24 + 7] != 0xff000000);
    try testing.expect(px[12 * 24 + 8] != 0xffffffff);
    try testing.expectEqual(0xffffffff, px[12 * 24 + 12]);
    // Out past the region (8 × 10% = 0.8 beyond the box): untouched.
    try testing.expectEqual(0xff000000, px[12 * 24 + 6]);
}

/// The bundled Inter as a face for text tests.
fn interFace(font: *Font) !text_measure.Face {
    font.* = try Font.parse(bundled.sans);
    return .{ .font = font, .id = 0 };
}

/// What `doc` draws: the box around its shapes' outlines, in user
/// space (`path.bounds` pads a pixel for anti-aliasing).
fn inkOf(doc: *const Document) ?Box {
    var box: ?Box = null;
    for (doc.items) |it| {
        const b = docBox(boundsOf(it.shape.segments) orelse continue, it.shape.transform);
        box = if (box) |x| join(x, b) else b;
    }
    return box;
}

test "text: no faces, nothing drawn; with them, glyph outlines filled like shapes" {
    const src =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 20"><text x="2" y="15" font-size="12" fill="#fff">Hi</text></svg>
    ;
    var none = try parse(testing.allocator, src, .{});
    defer none.deinit();
    try testing.expectEqual(0, none.items.len);
    var font: Font = undefined;
    const face = try interFace(&font);
    var doc = try parse(testing.allocator, src, .{ .faces = &.{face} });
    defer doc.deinit();
    try testing.expectEqual(1, doc.items.len);
    try testing.expectEqual(Color{ .r = 255, .g = 255, .b = 255 }, doc.items[0].shape.paint.solid);
    const ink = inkOf(&doc).?;
    // "Hi" at 12: from the pen at 2, cap height about 8.7 above 15.
    try testing.expect(ink.x >= 2 and ink.x < 4);
    try testing.expect(ink.y > 5 and ink.y < 7.5);
    try testing.expectApproxEqAbs(@as(f32, 15), ink.y + ink.h, 0.01);
    try testing.expect(ink.x + ink.w < 16);
}

test "text: anchored at its end or middle, tspans in order with their own style, spaces collapsed" {
    var font: Font = undefined;
    const face = try interFace(&font);
    const ink = struct {
        fn of(f: text_measure.Face, src: []const u8) !Box {
            var d = try parse(testing.allocator, src, .{ .faces = &.{f} });
            defer d.deinit();
            return inkOf(&d).?;
        }
    }.of;
    const start = try ink(face,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 20"><text x="30" y="15">Ab</text></svg>
    );
    const end = try ink(face,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 20"><text x="30" y="15" text-anchor="end">Ab</text></svg>
    );
    const middle = try ink(face,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 20"><text x="30" y="15" text-anchor="middle">Ab</text></svg>
    );
    try testing.expect(end.x + end.w <= 30.01 and end.x + end.w > 28);
    // Trailing white space isn't text: it doesn't move the end.
    const spaced = try ink(face,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 20"><text x="30" y="15" text-anchor="end">Ab   </text></svg>
    );
    try testing.expectApproxEqAbs(end.x, spaced.x, 0.01);
    // The middle is half as far back as the end.
    try testing.expectApproxEqAbs(start.x - 2 * (start.x - middle.x), end.x, 0.01);
    var doc = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 20"><text x="2" y="15" fill="#fff">  A <tspan fill="red" dy="-2">B</tspan>
        \\   D  </text></svg>
    , .{ .faces = &.{face} });
    defer doc.deinit();
    try testing.expectEqual(3, doc.items.len);
    const a = boundsOf(doc.items[0].shape.segments).?;
    const b = boundsOf(doc.items[1].shape.segments).?;
    const c = boundsOf(doc.items[2].shape.segments).?;
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0 }, doc.items[1].shape.paint.solid);
    try testing.expectEqual(Color{ .r = 255, .g = 255, .b = 255 }, doc.items[2].shape.paint.solid);
    // In order, a space between each (collapsed from runs of white).
    try testing.expect(a.x + a.w < b.x and b.x + b.w < c.x);
    try testing.expect(b.x - (a.x + a.w) > 3);
    // One space each: leading ones dropped, runs collapsed.
    try testing.expect(a.x < 3);
    // A space is about 4.5 wide at 16, two 9.
    try testing.expect(b.x - (a.x + a.w) < 8 and c.x - (b.x + b.w) < 8);
    // dy moves B up and what follows it too (D: flat on its baseline).
    try testing.expectApproxEqAbs(a.y + a.h - 2, b.y + b.h, 0.01);
    try testing.expectApproxEqAbs(a.y + a.h - 2, c.y + c.h, 0.01);
}

test "text: a trimmed chunk doesn't move the pen; font-size 0 and em; switch without faces; tspan opacity" {
    var font: Font = undefined;
    const face = try interFace(&font);
    const ink = struct {
        fn of(f: text_measure.Face, src: []const u8) !?Box {
            var d = try parse(testing.allocator, src, .{ .faces = &.{f} });
            defer d.deinit();
            return inkOf(&d);
        }
    }.of;
    const plain = (try ink(face,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 20"><text x="50" y="15" text-anchor="end">A</text></svg>
    )).?;
    const trailing = (try ink(face,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 20"><text x="50" y="15" text-anchor="end">A<tspan dx="40"> </tspan></text></svg>
    )).?;
    try testing.expectApproxEqAbs(plain.x, trailing.x, 0.01);
    // font-size 0: nothing drawn, not the inherited size.
    try testing.expectEqual(null, try ink(face,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 20"><text x="2" y="15" font-size="0">A</text></svg>
    ));
    // 1em is the parent's size, as 100% is.
    const pct = (try ink(face,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 90 40"><g font-size="30"><text x="2" y="35" font-size="100%">A</text></g></svg>
    )).?;
    const em = (try ink(face,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 90 40"><g font-size="30"><text x="2" y="35" font-size="1em">A</text></g></svg>
    )).?;
    try testing.expectApproxEqAbs(pct.h, em.h, 0.01);
    // A switch without faces passes its text by for what can draw.
    var sw = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><switch><text>Label</text><rect width="8" height="8"/></switch></svg>
    , .{});
    defer sw.deinit();
    try testing.expectEqual(1, sw.items.len);
    // A tspan at opacity 0 isn't painted, and keeps its place.
    var op = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 20"><text x="2" y="15">A<tspan opacity="0">B</tspan>C</text></svg>
    , .{ .faces = &.{face} });
    defer op.deinit();
    var all = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 20"><text x="2" y="15">ABC</text></svg>
    , .{ .faces = &.{face} });
    defer all.deinit();
    try testing.expectEqual(2, op.items.len);
    try testing.expectApproxEqAbs(boundsOf(all.items[0].shape.segments).?.x + boundsOf(all.items[0].shape.segments).?.w, boundsOf(op.items[1].shape.segments).?.x + boundsOf(op.items[1].shape.segments).?.w, 0.01);
}

test "a filter's children and a text's bytes, read again at every use, are charged to a budget" {
    var font: Font = undefined;
    const face = try interFace(&font);
    // A filter with many children that aren't primitives, used often.
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(testing.allocator);
    try f.appendSlice(testing.allocator, "<svg xmlns=\"http://www.w3.org/2000/svg\"><filter id=\"f\">");
    for (0..2000) |_| try f.appendSlice(testing.allocator, "<desc/>");
    try f.appendSlice(testing.allocator, "<feOffset dx=\"1\"/></filter>");
    for (0..2000) |_| try f.appendSlice(testing.allocator, "<rect width=\"1\" height=\"1\" filter=\"url(#f)\"/>");
    try f.appendSlice(testing.allocator, "</svg>");
    try testing.expectError(error.TooLarge, parse(testing.allocator, f.items, .{ .max_work = 1_000_000 }));
    // An feMerge of many children, used often.
    var m: std.ArrayList(u8) = .empty;
    defer m.deinit(testing.allocator);
    try m.appendSlice(testing.allocator, "<svg xmlns=\"http://www.w3.org/2000/svg\"><filter id=\"f\"><feMerge>");
    for (0..2000) |_| try m.appendSlice(testing.allocator, "<desc/>");
    try m.appendSlice(testing.allocator, "</feMerge></filter>");
    for (0..2000) |_| try m.appendSlice(testing.allocator, "<rect width=\"1\" height=\"1\" filter=\"url(#f)\"/>");
    try m.appendSlice(testing.allocator, "</svg>");
    try testing.expectError(error.TooLarge, parse(testing.allocator, m.items, .{ .max_work = 1_000_000 }));
    // A text of white space, used often: nothing drawn, every byte read.
    var u: std.ArrayList(u8) = .empty;
    defer u.deinit(testing.allocator);
    try u.appendSlice(testing.allocator, "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\"><defs><text id=\"t\">");
    for (0..5000) |_| try u.append(testing.allocator, ' ');
    try u.appendSlice(testing.allocator, "</text></defs>");
    for (0..1000) |_| try u.appendSlice(testing.allocator, "<use href=\"#t\"/>");
    try u.appendSlice(testing.allocator, "</svg>");
    try testing.expectError(error.TooLarge, parse(testing.allocator, u.items, .{ .faces = &.{face}, .max_work = 1_000_000 }));
}

test "a child's mask doesn't widen its parent's box: a group counts as its own box" {
    var doc = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><mask id="m" maskUnits="userSpaceOnUse" x="0" y="0" width="100" height="100"><rect width="100" height="100" fill="#fff"/></mask><g opacity="0.5"><rect width="4" height="4" mask="url(#m)"/></g></svg>
    , .{});
    defer doc.deinit();
    const outer = doc.items[0].group;
    // The rect's box, out to whole pixels; not the mask's 100.
    try testing.expect(outer.box.w < 10 and outer.box.h < 10);
}

test "an ancestor's object bounding box is its content's geometry, not cut by a child's clip" {
    var doc = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 40"><clipPath id="c"><rect width="2" height="2"/></clipPath><filter id="f"><feOffset dx="0"/></filter><g filter="url(#f)"><g clip-path="url(#c)"><rect width="10" height="10"/></g></g></svg>
    , .{});
    defer doc.deinit();
    // The filter's region, 120% of the 10 × 10 box, not of the 2 × 2 clip.
    try testing.expect(doc.items[0].group.box.w >= 12 and doc.items[0].group.box.w <= 13);
}

test "an ancestor's object bounding box keeps a child's geometry its clip or mask hides wholly: the flood still fills" {
    for ([_][]const u8{
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><clipPath id="c"><rect width="5" height="5"/></clipPath><filter id="f"><feFlood flood-color="red"/></filter><g filter="url(#f)"><g clip-path="url(#c)"><rect x="20" y="20" width="20" height="20"/></g></g></svg>
        ,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><mask id="m" maskUnits="userSpaceOnUse" x="0" y="0" width="5" height="5"><rect width="5" height="5" fill="#fff"/></mask><filter id="f"><feFlood flood-color="red"/></filter><g filter="url(#f)"><g mask="url(#m)"><rect x="20" y="20" width="20" height="20"/></g></g></svg>
    }) |src| {
        var doc = try parse(testing.allocator, src, .{});
        defer doc.deinit();
        try testing.expect(doc.items.len > 0);
        // 120% of the 20 × 20 box, from 18.
        const b = doc.items[0].group.box;
        try testing.expect(b.w >= 24 and b.w <= 25);
        try testing.expect(b.x >= 17 and b.x <= 18);
    }
}

test "an ancestor's object bounding box keeps a child that paints nothing: the flood still fills" {
    var doc = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><filter id="f"><feFlood flood-color="red"/></filter><g filter="url(#f)"><rect x="20" y="20" width="20" height="20" fill="none"/></g></svg>
    , .{});
    defer doc.deinit();
    try testing.expect(doc.items.len > 0);
    const b = doc.items[0].group.box;
    try testing.expect(b.w >= 24 and b.w <= 25);
    try testing.expect(b.x >= 17 and b.x <= 18);
}

test "inside a mask, a flood around a child its clip hides wholly still fills, and the mask's geometry stays its own" {
    var doc = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><clipPath id="c"><rect width="5" height="5"/></clipPath><filter id="f"><feFlood flood-color="#fff"/></filter>
        \\<mask id="m" maskUnits="userSpaceOnUse" x="0" y="0" width="100" height="100"><g filter="url(#f)"><g clip-path="url(#c)"><rect x="20" y="20" width="20" height="20"/></g></g></mask>
        \\<g mask="url(#m)"><rect x="60" y="60" width="10" height="10"/></g></svg>
    , .{});
    defer doc.deinit();
    // The masked group, then its mask's content: the flood's group, 120%
    // of the 20 × 20 box from 18.
    try testing.expect(doc.items.len > 1);
    const flood = doc.items[1].group.box;
    try testing.expect(flood.w >= 24 and flood.w <= 25);
    try testing.expect(flood.x >= 17 and flood.x <= 18);
}

test "a filter's children's names, read at each use, are charged to the work budget" {
    const gpa = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 10 10\"><filter id=\"f\"><");
    try src.appendNTimes(gpa, 'a', 10_000);
    try src.appendSlice(gpa, "/><feMerge><");
    try src.appendNTimes(gpa, 'b', 10_000);
    try src.appendSlice(gpa, "/></feMerge></filter>");
    for (0..20) |_| try src.appendSlice(gpa, "<rect width=\"1\" height=\"1\" filter=\"url(#f)\"/>");
    try src.appendSlice(gpa, "</svg>");
    try testing.expectError(error.TooLarge, parse(gpa, src.items, .{ .max_work = 100_000 }));
}

test "a filter's attributes, read again at each use, are charged to the work budget" {
    const gpa = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 10 10\"><filter id=\"f\"><feOffset in=\"");
    try src.appendNTimes(gpa, ' ', 10_000);
    try src.appendSlice(gpa, "SourceGraphic\"/></filter>");
    for (0..20) |_| try src.appendSlice(gpa, "<rect width=\"1\" height=\"1\" filter=\"url(#f)\"/>");
    try src.appendSlice(gpa, "</svg>");
    try testing.expectError(error.TooLarge, parse(gpa, src.items, .{ .max_work = 100_000 }));
}

test "a result named with spaces around it is found by inputs naming it without them" {
    var doc = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><filter id="f">
        \\<feGaussianBlur stdDeviation="1" result="   b   "/><feOffset in="b" dx="1"/><feMerge><feMergeNode in=" b "/></feMerge>
        \\</filter><rect width="4" height="4" filter="url(#f)"/></svg>
    , .{});
    defer doc.deinit();
    const st = doc.items[0].group.filter;
    try testing.expectEqual(DrawList.FilterInput{ .result = 0 }, st[1].in);
    try testing.expectEqual(DrawList.FilterInput{ .result = 0 }, st[2].op.merge.inputs[0]);
}

test "an ancestor's object bounding box leaves out strokes: geometry, as the shape's own" {
    var doc = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><filter id="f"><feFlood flood-color="red"/></filter><g filter="url(#f)"><rect x="30" y="30" width="10" height="10" stroke="black" stroke-width="10"/></g></svg>
    , .{});
    defer doc.deinit();
    const b = doc.items[0].group.box;
    try testing.expect(b.w >= 12 and b.w <= 13);
    try testing.expect(b.x >= 28 and b.x <= 29);
}

test "a filtered group's layer is its filter's region, not cut to its clip or mask: what an offset moves in stays" {
    for ([_][]const u8{
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 10"><clipPath id="c"><rect x="20" width="10" height="10"/></clipPath><filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="40" height="10"><feOffset dx="20"/></filter><rect x="2" width="4" height="10" filter="url(#f)" clip-path="url(#c)"/></svg>
        ,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 10"><mask id="m" maskUnits="userSpaceOnUse" x="20" y="0" width="10" height="10"><rect width="40" height="10" fill="#fff"/></mask><filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="40" height="10"><feOffset dx="20"/></filter><rect x="2" width="4" height="10" filter="url(#f)" mask="url(#m)"/></svg>
    }) |src| {
        var doc = try parse(testing.allocator, src, .{});
        defer doc.deinit();
        const b = doc.items[0].group.box;
        // The source at 2..6 is in the layer, and where it moves, 22..26.
        try testing.expect(b.x <= 2 and b.x + b.w >= 26);
    }
}

test "a blur of one axis on a turned element blurs along the axis it turned to" {
    var doc = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 40"><filter id="f"><feGaussianBlur stdDeviation="4 0"/><feDropShadow stdDeviation="2 0"/></filter><rect x="10" y="10" width="8" height="8" transform="rotate(90 14 14)" filter="url(#f)"/></svg>
    , .{});
    defer doc.deinit();
    const steps = doc.items[0].group.filter;
    try testing.expectApproxEqAbs(@as(f32, 0), steps[0].op.blur.x, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 4), steps[0].op.blur.y, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0), steps[1].op.drop_shadow.x, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 2), steps[1].op.drop_shadow.y, 1e-4);
}

test "masks and filters that refer to themselves or nest past the budget are cut, never endless" {
    var font: Font = undefined;
    const face = try interFace(&font);
    var doc = try parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><mask id="m"><rect width="8" height="8" fill="#fff" mask="url(#m)"/><use href="#r"/></mask><rect id="r" width="8" height="8" fill="#fff" mask="url(#m)"/></svg>
    , .{ .faces = &.{face} });
    defer doc.deinit();
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    try big.appendSlice(testing.allocator, "<svg xmlns=\"http://www.w3.org/2000/svg\"><filter id=\"f\">");
    for (0..40) |_| try big.appendSlice(testing.allocator, "<feOffset dx=\"1\"/>");
    try big.appendSlice(testing.allocator, "</filter><rect width=\"4\" height=\"4\" filter=\"url(#f)\"/></svg>");
    var many = try parse(testing.allocator, big.items, .{});
    defer many.deinit();
    try testing.expectEqual(DrawList.max_filter_steps, many.items[0].group.filter.len);
    // Text past the segment budget: too large.
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    try long.appendSlice(testing.allocator, "<svg xmlns=\"http://www.w3.org/2000/svg\"><text>");
    for (0..2000) |_| try long.appendSlice(testing.allocator, "Wombat ");
    try long.appendSlice(testing.allocator, "</text></svg>");
    try testing.expectError(error.TooLarge, parse(testing.allocator, long.items, .{ .faces = &.{face}, .max_segments = 10_000 }));
}

test "masks, filters and text: every prefix and thousands of mutations, a document or an error, never a crash" {
    const al = testing.allocator;
    var font: Font = undefined;
    const face = try interFace(&font);
    const seed =
        \\<svg viewBox="0 0 8 8"><mask id="m" maskContentUnits="objectBoundingBox" x="0" width="1"><rect width=".5" height="1" fill="#ccc"/></mask>
        \\<filter id="f" filterUnits="userSpaceOnUse" x="-1" y="-1" width="10" height="10"><feGaussianBlur stdDeviation="0.5 1" result="b"/><feOffset in="b" dx="1"/>
        \\<feFlood style="flood-color:red;flood-opacity:.4"/><feComposite operator="in" in2="SourceAlpha"/><feMerge><feMergeNode in="b"/><feMergeNode/></feMerge><feDropShadow/></filter>
        \\<g mask="url(#m)" filter="url(#f)" transform="rotate(10)"><text x="1 2" y="6" dy="-1" font-size="5" text-anchor="middle" fill="#fff">A<tspan dx="1" fill="red" style="text-anchor:end">b</tspan> c</text></g>
        \\<rect width="3" height="3" mask="url(#m)" filter="url(#f)" stroke="#0f0"/></svg>
    ;
    var prng: std.Random.DefaultPrng = .init(450);
    const r = prng.random();
    var work: [seed.len]u8 = undefined;
    var list: DrawList = .{};
    defer list.deinit(al);
    var px: [16 * 16]u32 = undefined;
    var bmp: Bitmap = .{ .pixels = &px, .width = 16, .height = 16, .stride = 16 };
    var ras = try Rasterizer.init(al, 1, 1);
    defer ras.deinit(al);
    var cache = GlyphCache.init(al, 1 << 16);
    defer cache.deinit();
    var drawn: usize = 0;
    for (0..seed.len + 2000) |i| {
        const bytes = if (i < seed.len) seed[0..i] else blk: {
            @memcpy(&work, seed);
            for (0..1 + r.uintLessThan(usize, 4)) |_| work[r.uintLessThan(usize, work.len)] = switch (r.uintLessThan(u8, 3)) {
                0 => "0123456789.-e,#()% <>/\"'"[r.uintLessThan(usize, 24)],
                else => r.int(u8),
            };
            break :blk &work;
        };
        var doc = parse(al, bytes, .{ .faces = &.{face} }) catch continue;
        defer doc.deinit();
        list.clear();
        try doc.draw(.{ .x = 0, .y = 0, .w = 16, .h = 16 }, ListSink{ .list = &list });
        try software.render(al, list.commands.items, &bmp, &ras, &cache);
        drawn += 1;
    }
    // Most mutants still parse: the drawing code ran on them.
    try testing.expect(drawn > 500);
}

test "out of memory while reading masks, filters and text: an error, nothing leaked" {
    var font: Font = undefined;
    const face = try interFace(&font);
    const src =
        \\<svg viewBox="0 0 8 8"><mask id="m"><rect width="4" height="8" fill="#fff"/></mask><filter id="f"><feGaussianBlur stdDeviation="1" result="b"/><feMerge><feMergeNode in="b"/></feMerge></filter>
        \\<text x="1" y="6" mask="url(#m)" filter="url(#f)">Hi<tspan dy="1">!</tspan></text></svg>
    ;
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(al: Allocator, s: []const u8, fc: text_measure.Face) !void {
            var doc = try parse(al, s, .{ .faces = &.{fc} });
            doc.deinit();
        }
    }.f, .{ src, face });
}

test "a filter's lengths scale with the drawing" {
    try expectPicture(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 4 4"><filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="4" height="4"><feOffset dx="2"/></filter><rect width="1" height="1" fill="#fff" filter="url(#f)"/></svg>
    , 8,
        \\....##..
        \\....##..
        \\........
        \\........
        \\........
        \\........
        \\........
        \\........
        \\
    );
}

test "a mask's content in objectBoundingBox units is in fractions of what it masks" {
    try expectPicture(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><mask id="m" maskContentUnits="objectBoundingBox"><rect width=".5" height="1" fill="#fff"/></mask><rect x="2" width="4" height="8" fill="#fff" mask="url(#m)"/></svg>
    , 8,
        \\..##....
        \\..##....
        \\..##....
        \\..##....
        \\..##....
        \\..##....
        \\..##....
        \\..##....
        \\
    );
}

test "masks, filters and text drawn: checked by hand against librsvg 2.61" {
    const al = testing.allocator;
    var font: Font = undefined;
    const face = try interFace(&font);
    var doc = try parse(al,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 160 120" width="160" height="120"><rect width="160" height="120" fill="#ffffff"/><mask id="m"><rect x="0" y="0" width="70" height="50" fill="#fff"/><circle cx="35" cy="25" r="12" fill="#000"/><rect x="0" y="35" width="70" height="15" fill="#808080"/></mask><filter id="b"><feGaussianBlur stdDeviation="3"/></filter><filter id="s" x="-30%" y="-30%" width="160%" height="160%"><feDropShadow dx="3" dy="3" stdDeviation="2" flood-color="#000" flood-opacity="0.6"/></filter><filter id="g"><feGaussianBlur in="SourceAlpha" stdDeviation="2" result="blur"/><feOffset in="blur" dx="2" dy="2" result="off"/><feFlood flood-color="#3060c0"/><feComposite operator="in" in2="off"/><feMerge><feMergeNode/><feMergeNode in="SourceGraphic"/></feMerge></filter><rect x="10" y="10" width="60" height="40" fill="#d03030" mask="url(#m)"/><rect x="90" y="15" width="40" height="30" fill="#30a050" filter="url(#b)"/><rect x="15" y="68" width="45" height="35" rx="6" fill="#e0b020" filter="url(#s)"/><text x="110" y="95" font-size="24" text-anchor="middle" fill="#202020" filter="url(#g)">Zig<tspan fill="#c03080" dy="-4">!</tspan></text></svg>
    , .{ .faces = &.{face} });
    defer doc.deinit();
    var list: DrawList = .{};
    defer list.deinit(al);
    try doc.draw(.{ .x = 0, .y = 0, .w = 320, .h = 240 }, ListSink{ .list = &list });
    const px = try al.alloc(u32, 320 * 240);
    defer al.free(px);
    @memset(px, 0xff000000);
    const b: Bitmap = .{ .pixels = px, .width = 320, .height = 240, .stride = 320 };
    var r = try Rasterizer.init(al, 1, 1);
    defer r.deinit(al);
    var cache = GlyphCache.init(al, 1 << 20);
    defer cache.deinit();
    var bb = b;
    try software.render(al, list.commands.items, &bb, &r, &cache);
    try golden.expectMatches(b, "svg_effects");
}
