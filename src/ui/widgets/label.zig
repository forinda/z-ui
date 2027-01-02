// SPDX-License-Identifier: MIT

//! Label: text that isn't edited, drawn into a rectangle.
//!
//!     try zui.widgets.label(f, rect, "Name", .{});
//!
//! One line by default: newlines still break it, and a line too wide for
//! the rectangle ends in an ellipsis ("…"). With `wrap` it breaks between
//! words (text/wrap.zig, UAX #14) to the rectangle's width. Lines stack
//! from the top, as a block centered in the rectangle's height when they
//! fit; when they don't, they start at the top and are clipped to it.
//! Each line is shaped on its own, in its paragraph's direction
//! (text/bidi.zig, P2/P3); `start` and `end` follow that direction.
//!
//! For layout (core/layout.zig), `content` gives the label's widths and a
//! height callback: a node with it fits its text, and a wrapping label
//! grows taller as it gets narrower.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Color = @import("../render/color.zig").Color;
const Theme = @import("../core/theme.zig").Theme;
const DrawList = @import("../render/DrawList.zig");
const layout = @import("../core/layout.zig");
const measure = @import("../text/measure.zig");
const utf8 = @import("../text/utf8.zig");
const case = @import("../text/case.zig");
const text_run = @import("../text/run.zig");
const common = @import("common.zig");
const wrap = @import("../text/wrap.zig");
const linebreak = @import("../text/linebreak.zig");
const grapheme = @import("../text/grapheme.zig");
const bidi = @import("../text/bidi.zig");
const Face = measure.Face;

/// Where each line goes across the rectangle: `start` is the left in a
/// left-to-right paragraph in a left-to-right frame, the right in a
/// right-to-left paragraph or frame (`Frame.direction`).
pub const Align = enum { start, center, end };

/// How a label is drawn.
pub const Options = struct {
    /// What the text is in the theme's type scale (`Theme.textStyle`):
    /// its size, weight and color, each unless set here.
    role: Theme.TextRole = .body,
    /// Text size in logical pixels; null for the role's.
    size: ?f32 = null,
    /// Null for the role's color.
    color: ?Color = null,
    /// Null for the role's weight: the family's face of it, else bold
    /// for semibold, else made-up bold (`measure.Weight`).
    weight: ?measure.Weight = null,
    /// #1046: a `title` or `heading` label is described as a heading,
    /// of level 1 or 2; this level in its place (a sub-section's 3).
    /// Body and caption labels stay labels.
    level: ?u8 = null,
    @"align": Align = .start,
    /// Break lines between words to the rectangle's width.
    wrap: bool = false,
    /// Byte ranges of the text drawn in their own color (sorted, not
    /// overlapping): a fuzzy match's letters. One line only: ignored
    /// when wrapping.
    highlight: []const text_run.Colored = &.{},
    /// #796: top to bottom (`text.run.shapeVertical`): each paragraph a
    /// column, the first at the right (CSS's `vertical-rl`), upright CJK
    /// and sideways Latin; `align` along the columns. Not wrapped, nor
    /// cut with an ellipsis: what doesn't fit is clipped.
    // ponytail: no wrapping into more columns, no highlight; shaped each
    // frame (not in the run cache).
    vertical: bool = false,
    /// #1151: figures all one width (`tnum`): numbers line up in a
    /// column.
    tabular: bool = false,
    /// #1151: letter spacing in ems in place of the role's.
    tracking: ?f32 = null,
    /// #1151: OpenType features beside the default ones (`ss01`,
    /// `smcp`...); at most `text_run.Shaping.max_features` with `tabular`.
    features: []const [4]u8 = &.{},
};

/// #1151: what a label's options and role add to its shaping.
fn shapingOf(f: *Ui.Frame, style: Theme.TextStyle, opts: Options) error{OutOfMemory}!text_run.Shaping {
    const n = @min(opts.features.len, text_run.Shaping.max_features - @as(usize, @intFromBool(opts.tabular)));
    const feats = try f.arena.alloc([4]u8, n + @intFromBool(opts.tabular));
    @memcpy(feats[0..n], opts.features[0..n]);
    if (opts.tabular) feats[n] = "tnum".*;
    return .{ .tracking = opts.tracking orelse style.tracking, .features = feats };
}

/// #1151: the text as a role's transform writes it (uppercase for an
/// overline), in the frame's arena; else as it is.
fn transformed(f: *Ui.Frame, text: []const u8, style: Theme.TextStyle) error{OutOfMemory}![]const u8 {
    if (style.transform == .none) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(f.arena, text.len);
    var it: utf8.Iterator = .{ .bytes = text };
    while (it.next()) |cp| {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(case.upper(cp), &buf) catch std.unicode.utf8Encode(0xfffd, &buf) catch unreachable;
        try out.appendSlice(f.arena, buf[0..n]);
    }
    return out.items;
}

const ellipsis = "\u{2026}";

/// Draws `text` into `rect` (pixels) and describes it (role `label`).
/// Draws nothing but the description in a frame without fonts.
pub fn label(f: *Ui.Frame, rect: Rect, text: []const u8, opts: Options) error{OutOfMemory}!void {
    const level: u8 = opts.level orelse switch (opts.role) {
        .display, .headline, .title => 1,
        .subtitle, .heading => 2,
        .body, .caption, .overline => 0,
    };
    const heading = level > 0;
    try f.describe(.{ .role = if (heading) .heading else .label, .label = text, .bounds = rect, .level = level });
    try draw(f, rect, text, opts);
}

/// `label` without describing it: for widgets whose own node says the
/// text (a button's label).
pub fn draw(f: *Ui.Frame, rect: Rect, text_in: []const u8, opts: Options) error{OutOfMemory}!void {
    if (f.faces.len == 0) return;
    const style = f.theme.textStyle(opts.role);
    const text = try transformed(f, text_in, style);
    const size = (opts.size orelse style.size) * f.scale;
    const color = opts.color orelse style.color;
    var sh = try shaping(f, opts.weight orelse style.weight);
    sh.extra = try shapingOf(f, style, opts);
    if (opts.vertical) return drawVertical(f, rect, text, size, color, sh, opts.@"align");
    const lines = try splitLines(f, sh, text, size, if (opts.wrap) rect.w else std.math.inf(f32));
    // A style's line height for wrapped text (#959); one line keeps the
    // font's, as a button's or a menu's label sits in its control.
    const m = measure.withLineHeight(measure.lineMetricsFor(sh.metrics, text, size), size, if (opts.wrap) style.line_height else null);
    const line_h = @ceil(m.height);
    const total = line_h * @as(f32, @floatFromInt(lines.len));
    const clip = total > rect.h;
    if (clip) try f.draw(.{ .push_clip = rect });
    var top = if (clip) rect.y else rect.y + (rect.h - total) / 2;
    // The glyphs' box in the line, with half the line gap above it.
    const baseline_in_line = (line_h - m.ascent - m.descent) / 2 + m.ascent;
    for (lines) |line| {
        const shown = trimEnd(text[line.start..line.end]);
        const para = if (std.mem.lastIndexOfScalar(u8, text[0..line.start], '\n')) |nl| nl + 1 else 0;
        const dir = bidi.paragraphDirection(text[para..]);
        var r = try sh.run(f, shown, size, dir);
        // Wrapped lines fit already: one measured a little wider here has
        // lost the kerning with the next line's first glyph, not a glyph.
        const cut = !opts.wrap and r.width > rect.w + 0.01;
        if (cut) r = try truncated(f, sh, r, shown, size, rect.w, dir);
        const left = rect.x;
        const right = rect.x + rect.w - r.width;
        // Start is the right in right-to-left text or a right-to-left frame.
        const from_right = dir == .rtl or f.direction == .rtl;
        const x = switch (opts.@"align") {
            .start => if (from_right) right else left,
            .center => rect.x + (rect.w - r.width) / 2,
            .end => if (from_right) left else right,
        };
        const baseline = @round(top + baseline_in_line);
        if (opts.highlight.len > 0 and lines.len == 1) {
            // Cut with an ellipsis: only what's kept is highlighted.
            const kept: u32 = if (cut) r.len -| @as(u32, ellipsis.len) else r.len;
            var ranges = try f.arena.alloc(text_run.Colored, opts.highlight.len);
            var n: usize = 0;
            for (opts.highlight) |h| if (h.start < kept) {
                ranges[n] = .{ .start = h.start, .end = @min(h.end, kept), .color = h.color };
                n += 1;
            };
            ranges = ranges[0..n];
            try text_run.drawColored(&f.list, f.arena, r, x, baseline, color, ranges, -std.math.inf(f32), std.math.inf(f32));
        } else {
            try text_run.draw(&f.list, f.arena, r, x, baseline, color);
        }
        top += line_h;
    }
    if (clip) try f.draw(.pop_clip);
}

/// #796: `draw`'s vertical text: a column a paragraph from the right.
fn drawVertical(f: *Ui.Frame, rect: Rect, text: []const u8, size: f32, color: Color, sh: Shaping, @"align": Align) error{OutOfMemory}!void {
    const col = try columns(f, sh, text, size);
    const total = col.width * @as(f32, @floatFromInt(col.runs.len));
    const clip = total > rect.w or col.longest > rect.h;
    if (clip) try f.draw(.{ .push_clip = rect });
    // The start is the right; centred across when they fit.
    var mid = if (total > rect.w) rect.x + rect.w - col.width / 2 else rect.x + (rect.w + total) / 2 - col.width / 2;
    for (col.runs) |r| {
        const top = switch (@"align") {
            .start => rect.y,
            .center => rect.y + (rect.h - r.width) / 2,
            .end => rect.y + rect.h - r.width,
        };
        try text_run.drawVertical(&f.list, f.arena, r, @round(mid), @round(top), color);
        mid -= col.width;
    }
    if (clip) try f.draw(.pop_clip);
}

/// A vertical label's columns: a paragraph each, shaped in the frame's
/// arena, as wide as a line is high (whole pixels).
const Columns = struct { runs: []const *const text_run.Run, width: f32, longest: f32 };

fn columns(f: *Ui.Frame, sh: Shaping, text: []const u8, size: f32) error{OutOfMemory}!Columns {
    var runs: std.ArrayList(*const text_run.Run) = .empty;
    var longest: f32 = 0;
    var paras = std.mem.splitScalar(u8, text, '\n');
    while (paras.next()) |p| {
        const r = try f.arena.create(text_run.Run);
        r.* = try text_run.shapeVerticalStyled(f.arena, sh.faces, p, size, .{ .bold = sh.bold });
        longest = @max(longest, r.width);
        try runs.append(f.arena, r);
    }
    return .{ .runs = runs.items, .width = @ceil(measure.lineMetricsFor(sh.metrics, text, size).height), .longest = longest };
}

/// A label's size for layout: its widths (whole pixels, rounded up), and
/// its height at a width (`layout.Content`). Valid for the frame.
pub fn content(f: *Ui.Frame, text_in: []const u8, opts: Options) error{OutOfMemory}!layout.Content {
    const c = try f.arena.create(Measured);
    const style = f.theme.textStyle(opts.role);
    const text = if (f.faces.len == 0) text_in else try transformed(f, text_in, style);
    c.* = .{ .f = f, .text = text, .size = (opts.size orelse style.size) * f.scale, .wrap = opts.wrap, .line_height = if (opts.wrap) style.line_height else null, .sh = .{ .faces = f.faces, .bold = false, .metrics = f.faces } };
    if (f.faces.len == 0) return .{ .ctx = c, .max_width = 0, .min_width = 0, .height = Measured.height };
    c.sh = try shaping(f, opts.weight orelse style.weight);
    c.sh.extra = try shapingOf(f, style, opts);
    if (opts.vertical) {
        const col = try columns(f, c.sh, text, c.size);
        const w = col.width * @as(f32, @floatFromInt(col.runs.len));
        return common.fixedContent(f, w, @ceil(col.longest));
    }
    const lines = try splitLines(f, c.sh, text, c.size, std.math.inf(f32));
    var widest: f32 = 0;
    for (lines) |l| widest = @max(widest, l.width);
    const min = if (opts.wrap) try longestWord(f, c.sh, text, c.size) else (try c.sh.run(f, ellipsis, c.size, null)).width;
    // Whole pixels, rounded up: layout rounds rects to whole pixels, and
    // text a fraction wider than its rect would be cut short.
    return .{ .ctx = c, .max_width = @ceil(widest), .min_width = @ceil(@min(min, widest)), .height = Measured.height };
}

/// What `content`'s height callback needs.
const Measured = struct {
    f: *Ui.Frame,
    text: []const u8,
    size: f32,
    wrap: bool,
    /// The style's line height, wrapping (`measure.withLineHeight`).
    line_height: ?f32,
    sh: Shaping,

    fn height(ctx: *const anyopaque, width: f32) f32 {
        const c: *const Measured = @ptrCast(@alignCast(ctx));
        if (c.f.faces.len == 0) return 0;
        const line_h = @ceil(measure.withLineHeight(measure.lineMetricsFor(c.sh.metrics, c.text, c.size), c.size, c.line_height).height);
        // ponytail: out of memory measures as one line; layout callbacks
        // can't fail. Frames are arena-backed, so it means the arena is.
        const lines = splitLines(c.f, c.sh, c.text, c.size, if (c.wrap) width else std.math.inf(f32)) catch return line_h;
        return line_h * @as(f32, @floatFromInt(lines.len));
    }
};

/// What a label's text is shaped with: the frame's faces, the first one
/// swapped for its family's face of the weight, and whether bold is left
/// to make up (or to `Styles.bold`, through a styled run).
const Shaping = struct {
    faces: []const measure.Face,
    bold: bool,
    /// The faces whose line metrics the text takes: `faces`, or for
    /// semibold, each family's semibold before its regular face.
    metrics: []const measure.Face,
    /// #1151: tracking and features.
    extra: text_run.Shaping = .{},

    fn run(sh: Shaping, f: *Ui.Frame, text: []const u8, size: f32, dir: ?bidi.Direction) error{OutOfMemory}!*const text_run.Run {
        const whole = [_]text_run.Colored{.{ .start = 0, .end = @intCast(text.len), .color = .hex(0), .style = .{ .bold = true } }};
        const spans: []const text_run.Colored = if (sh.bold) &whole else &.{};
        if (sh.extra.none()) return if (sh.bold) f.textRunStyled(sh.faces, text, size, dir, spans) else f.textRun(sh.faces, text, size, dir);
        return f.textRunWith(sh.faces, text, size, dir, spans, sh.extra);
    }
};

/// How a label in `weight` is shaped. Semibold, when the first family
/// has a semibold face: a bold run over faces whose "bold" is each
/// family's semibold, else its bold, so every family is drawn in its
/// heaviest face up to semibold, and a character that face lacks is
/// its regular glyph made bold (`measure.pickStyled`).
fn shaping(f: *Ui.Frame, weight: measure.Weight) error{OutOfMemory}!Shaping {
    // #1151: medium, the family's medium face where it has one, else
    // regular (never a made-up bold).
    if (weight == .medium) {
        const med = if (f.faces[0].styles) |s| s.medium else null;
        const m = med orelse return .{ .faces = f.faces, .bold = false, .metrics = f.faces };
        // Before the regular face, which stays the fallback for what
        // the medium face lacks.
        const faces = try f.arena.alloc(measure.Face, f.faces.len + 1);
        faces[0] = m;
        @memcpy(faces[1..], f.faces);
        return .{ .faces = faces, .bold = false, .metrics = faces };
    }
    const semi = if (weight == .semibold) if (f.faces[0].styles) |s| s.semibold else null else null;
    if (semi == null) return .{ .faces = f.faces, .bold = weight != .regular, .metrics = f.faces };
    const faces = try f.arena.dupe(measure.Face, f.faces);
    var metrics: std.ArrayList(measure.Face) = .empty;
    for (faces) |*face| {
        if (face.styles) |s| {
            const own = try f.arena.create(measure.Styles);
            own.* = s.*;
            own.bold = s.semibold orelse s.bold;
            face.styles = own;
            if (s.semibold) |sb| try metrics.append(f.arena, sb);
        }
        try metrics.append(f.arena, face.*);
    }
    return .{ .faces = faces, .bold = true, .metrics = metrics.items };
}

/// `text` cut into lines no wider than `max_width` (newlines always cut).
fn splitLines(f: *Ui.Frame, sh: Shaping, text: []const u8, size: f32, max_width: f32) error{OutOfMemory}![]const wrap.Line {
    const r = try sh.run(f, text, size, null);
    var lines: std.ArrayList(wrap.Line) = .empty;
    try wrap.wrap(f.arena, r, text, max_width, &lines);
    return lines.items;
}

/// `s` without the spaces and line ending at its end.
fn trimEnd(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, " \t\r\n");
}

/// The widest piece of `text` with no break opportunity in it.
fn longestWord(f: *Ui.Frame, sh: Shaping, text: []const u8, size: f32) error{OutOfMemory}!f32 {
    const r = try sh.run(f, text, size, null);
    const p = try byteAdvances(f.arena, r);
    var widest: f32 = 0;
    var start: usize = 0;
    var it: linebreak.Iterator = .{ .bytes = text };
    while (it.next()) |b| {
        const word = trimEnd(text[start..b.at]);
        widest = @max(widest, p[start + word.len] - p[start]);
        start = b.at;
    }
    return widest;
}

/// `p[i]`: the advances of the glyphs from the first `i` bytes of `r`'s
/// text, whatever their visual order; bytes `s` to `e` are `p[e] - p[s]`.
fn byteAdvances(arena: std.mem.Allocator, r: *const text_run.Run) error{OutOfMemory}![]const f32 {
    const p = try arena.alloc(f32, r.len + 1);
    @memset(p, 0);
    for (r.glyphs) |g| {
        if (g.byte < r.len) p[g.byte + 1] += g.advance;
    }
    for (1..p.len) |i| p[i] += p[i - 1];
    return p;
}

/// `text` in the frame's faces, shaped as one line in direction `dir`
/// and, wider than `width`, cut with an ellipsis to fit it (#1001: a
/// text area's placeholder).
pub fn ellipsized(f: *Ui.Frame, text: []const u8, size: f32, width: f32, dir: bidi.Direction) error{OutOfMemory}!*const text_run.Run {
    const sh: Shaping = .{ .faces = f.faces, .bold = false, .metrics = f.faces };
    const r = try sh.run(f, text, size, dir);
    if (r.width <= width) return r;
    return truncated(f, sh, r, text, size, width, dir);
}

/// `text` (shaped as `r`) cut at a grapheme boundary so that it and an
/// ellipsis fit in `width`, shaped in direction `dir`. At least the
/// ellipsis. The cut is measured from `r`, then checked once shaped:
/// the last glyph kept may have kerned with the first one cut.
fn truncated(f: *Ui.Frame, sh: Shaping, r: *const text_run.Run, text: []const u8, size: f32, width: f32, dir: bidi.Direction) error{OutOfMemory}!*const text_run.Run {
    const room = width - (try sh.run(f, ellipsis, size, dir)).width;
    const p = try byteAdvances(f.arena, r);
    var ends: std.ArrayList(usize) = .empty;
    var it: grapheme.Iterator = .{ .bytes = text };
    while (it.next()) |_| {
        if (p[it.i] > room) break;
        try ends.append(f.arena, it.i);
    }
    var n = ends.items.len;
    while (true) {
        const kept = trimEnd(text[0..if (n == 0) 0 else ends.items[n - 1]]);
        const s = try f.arena.alloc(u8, kept.len + ellipsis.len);
        @memcpy(s[0..kept.len], kept);
        @memcpy(s[kept.len..], ellipsis);
        const out = try sh.run(f, s, size, dir);
        if (n == 0 or out.width <= width + 0.01) return out;
        n -= 1;
    }
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

/// The first glyph `opts` draws "Hi" with.
fn firstGlyph(t: *t_ui.TestUi, opts: Options) !@FieldType(DrawList.Command, "glyph") {
    var f = try t.frame(200, 40, 1);
    try label(&f, .{ .x = 0, .y = 0, .w = 200, .h = 40 }, "Hi", opts);
    for (f.list.commands.items) |c| if (c == .glyph) return c.glyph;
    return error.TestUnexpectedResult;
}

test "#697: a label's weight draws from the family's face of that weight; semibold falls back to bold, bold to made-up bold" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const bundled = @import("../font/bundled.zig");
    const Font = @import("../font/Font.zig");
    var semi = try Font.parse(bundled.sans_semibold);
    var heavy = try Font.parse(bundled.sans_bold);
    const semi_id = try t.ui.glyphs.addFont(semi);
    const bold_id = try t.ui.glyphs.addFont(heavy);
    const regular = t.faces[0].id;
    const both: measure.Styles = .{ .semibold = .{ .font = &semi, .id = semi_id }, .bold = .{ .font = &heavy, .id = bold_id } };
    const bold_only: measure.Styles = .{ .bold = .{ .font = &heavy, .id = bold_id } };
    var faces = [_]measure.Face{.{ .font = &t.sans, .id = regular, .styles = &both }};
    t.ui.faces = &faces;
    try testing.expectEqual(regular, (try firstGlyph(&t, .{})).font);
    try testing.expectEqual(semi_id, (try firstGlyph(&t, .{ .weight = .semibold })).font);
    try testing.expectEqual(bold_id, (try firstGlyph(&t, .{ .weight = .bold })).font);
    try testing.expect(!(try firstGlyph(&t, .{ .weight = .bold })).synthetic.bold);
    faces[0].styles = &bold_only;
    try testing.expectEqual(bold_id, (try firstGlyph(&t, .{ .weight = .semibold })).font);
    faces[0].styles = null;
    const made = try firstGlyph(&t, .{ .weight = .semibold });
    try testing.expectEqual(regular, made.font);
    try testing.expect(made.synthetic.bold);
}

test "review of #710: a semibold face lacking a character leaves it to the regular one; its line height is the semibold's" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Font = @import("../font/Font.zig");
    const TestFont = @import("../font/test_font.zig").TestFont;
    var tf: TestFont = .{ .ascender = 3000, .descender = -1000 }; // maps A..C only, very tall
    defer tf.deinit();
    var semi = try Font.parse(try tf.build(false));
    const semi_id = try t.ui.glyphs.addFont(semi);
    const regular = t.faces[0].id;
    const styles: measure.Styles = .{ .semibold = .{ .font = &semi, .id = semi_id } };
    var faces = [_]measure.Face{.{ .font = &t.sans, .id = regular, .styles = &styles }};
    t.ui.faces = &faces;
    var f = try t.frame(200, 200, 1);
    try label(&f, .{ .x = 0, .y = 0, .w = 200, .h = 200 }, "Ax", .{ .weight = .semibold });
    var glyphs: std.ArrayList(@FieldType(DrawList.Command, "glyph")) = .empty;
    for (f.list.commands.items) |c| if (c == .glyph) try glyphs.append(f.arena, c.glyph);
    try testing.expectEqual(2, glyphs.items.len);
    try testing.expectEqual(semi_id, glyphs.items[0].font);
    try testing.expectEqual(regular, glyphs.items[1].font); // not the semibold's missing glyph
    try testing.expect(glyphs.items[1].id != 0);
    try testing.expect(glyphs.items[1].synthetic.bold); // made semibold-ish: bold made up
    try testing.expect(!glyphs.items[0].synthetic.bold);
    // A fallback family with a bold face but no semibold draws in its bold.
    const bold_id = try t.ui.glyphs.addFont(t.sans); // the sans again, standing for its bold
    const fb_styles: measure.Styles = .{ .bold = .{ .font = &t.sans, .id = bold_id } };
    var faces2 = [_]measure.Face{ .{ .font = &semi, .id = semi_id, .styles = &styles }, .{ .font = &t.sans, .id = regular, .styles = &fb_styles } };
    try f.end();
    t.ui.faces = &faces2;
    var g = try t.frame(200, 200, 1);
    try label(&g, .{ .x = 0, .y = 0, .w = 200, .h = 200 }, "Ax", .{ .weight = .semibold });
    var last: ?@FieldType(DrawList.Command, "glyph") = null;
    for (g.list.commands.items) |c| if (c == .glyph) {
        last = c.glyph;
    };
    try testing.expectEqual(bold_id, last.?.font);
    try testing.expect(!last.?.synthetic.bold);
    try g.end();
    t.ui.faces = &faces;
    f = try t.frame(200, 200, 1);
    const c_semi = try content(&f, "Ax", .{ .weight = .semibold });
    const c_reg = try content(&f, "Ax", .{});
    try testing.expect(c_semi.height(c_semi.ctx, 200) > c_reg.height(c_reg.ctx, 200) + 10);
}

test "#697: a label's role sets its size, weight and color, each unless the options set it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const theme = @import("../core/theme.zig").Theme.dark;
    const cap = try firstGlyph(&t, .{ .role = .caption });
    try testing.expectEqual(theme.text_sizes.caption, cap.size);
    try testing.expectEqual(theme.colors.text_muted, cap.color);
    const title = try firstGlyph(&t, .{ .role = .title, .color = theme.colors.accent, .size = 30 });
    try testing.expectEqual(30, title.size);
    try testing.expectEqual(theme.colors.accent, title.color);
    try testing.expect(title.synthetic.bold); // TestUi's sans has no bold face: made up
}

/// The baselines (glyph y) in `f`'s draw list, in order, each once.
fn baselines(f: *const Ui.Frame, out: []f32) []f32 {
    var n: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph) {
        if (n == 0 or out[n - 1] != c.glyph.y) {
            out[n] = c.glyph.y;
            n += 1;
        }
    };
    return out[0..n];
}

test "a label draws its text at the body size, scaled, centered in its height, and says what it is" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 2);
    const rect: Rect = .{ .x = 10, .y = 20, .w = 150, .h = 60 };
    try label(&f, rect, "Hi", .{});
    try testing.expectEqual(2, t_ui.glyphs(&f));
    const g = t_ui.first(&f, .glyph).?;
    try testing.expectEqual(28, g.size); // body 14 at scale 2
    try testing.expectEqual(10, g.x);
    try testing.expectEqual(f.theme.colors.text, g.color);
    // Centered: the line box's middle at the rect's.
    const m = measure.lineMetrics(t.faces[0].font, 28);
    const top = g.y - m.ascent;
    try testing.expectApproxEqAbs(rect.y + rect.h / 2, top + (m.ascent + m.descent) / 2, 1);
    const n = f.semantics.nodes.items;
    try testing.expectEqual(1, n.len);
    try testing.expectEqual(.label, n[0].role);
    try testing.expectEqualStrings("Hi", n[0].label);
    try testing.expectEqual(rect, n[0].bounds);
}

test "a label aligns its text at the start, center or end" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const w = measure.width(&t.faces, "Hi", 14);
    for ([_]Align{ .start, .center, .end }, [_]f32{ 0, (100 - w) / 2, 100 - w }) |a, x| {
        var f = try t.frame(200, 100, 1);
        try label(&f, .{ .x = 0, .y = 0, .w = 100, .h = 20 }, "Hi", .{ .@"align" = a });
        try testing.expectApproxEqAbs(x, t_ui.first(&f, .glyph).?.x, 0.5);
    }
}

test "#440: in a right-to-left frame a label's start is its right, even for left-to-right text" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const w = measure.width(&t.faces, "Hi", 14);
    for ([_]Align{ .start, .center, .end }, [_]f32{ 100 - w, (100 - w) / 2, 0 }) |a, x| {
        var f = try t.frame(200, 100, 1);
        f.direction = .rtl;
        try label(&f, .{ .x = 0, .y = 0, .w = 100, .h = 20 }, "Hi", .{ .@"align" = a });
        try testing.expectApproxEqAbs(x, t_ui.first(&f, .glyph).?.x, 0.5);
    }
}

test "text too wide for one line ends in an ellipsis, within the rect" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    try label(&f, .{ .x = 0, .y = 0, .w = 60, .h = 20 }, "A rather long label", .{});
    var last: ?@FieldType(@import("../render/DrawList.zig").Command, "glyph") = null;
    for (f.list.commands.items) |c| if (c == .glyph) {
        last = c.glyph;
    };
    try testing.expectEqual(t.sans.glyphIndex(0x2026), last.?.id);
    try testing.expect(last.?.x + measure.width(&t.faces, "\u{2026}", 14) <= 60.5);
    // What it says is still the whole text.
    try testing.expectEqualStrings("A rather long label", f.semantics.nodes.items[0].label);
}

test "a wrapping label breaks between words, line under line; newlines always break" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 200, 1);
    try label(&f, .{ .x = 0, .y = 0, .w = 50, .h = 200 }, "one two three", .{ .wrap = true });
    var buf: [8]f32 = undefined;
    const ys = baselines(&f, &buf);
    try testing.expectEqual(3, ys.len);
    try testing.expect(ys[0] < ys[1] and ys[1] < ys[2]);
    for (f.list.commands.items) |c| if (c == .glyph) try testing.expect(c.glyph.x < 50);
    var g = try t.frame(200, 200, 1);
    try label(&g, .{ .x = 0, .y = 0, .w = 200, .h = 200 }, "a\nb", .{});
    try testing.expectEqual(2, baselines(&g, &buf).len);
}

test "#959: a wrapping label's lines a line height apart (the style's multiplier of its size, whole pixels), glyphs centred in each; its content follows; one line keeps the font's" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var buf: [8]f32 = undefined;
    const font = measure.lineMetricsFor(&t.faces, "one", 14);
    for ([_]f32{ 1, 1.5, 2 }) |mult| {
        t.ui.theme.line_height = mult;
        const line_h = @max(@ceil(mult * 14), @ceil(font.ascent + font.descent)); // never under the glyphs
        var f = try t.frame(200, 200, 1);
        // Tall enough for the block to sit at the top: its first baseline
        // half the leading down.
        try label(&f, .{ .x = 0, .y = 0, .w = 50, .h = 3 * line_h }, "one two three", .{ .wrap = true });
        const ys = baselines(&f, &buf);
        try testing.expectEqual(3, ys.len);
        try testing.expectEqual(line_h, ys[1] - ys[0]);
        try testing.expectEqual(line_h, ys[2] - ys[1]);
        try testing.expectEqual(@round((line_h - font.ascent - font.descent) / 2 + font.ascent), ys[0]);
        for (ys) |y| try testing.expectEqual(@round(y), y);
        const c = try content(&f, "one two three", .{ .wrap = true });
        try testing.expectEqual(3 * line_h, c.height(c.ctx, 50));
        // Not wrapping: the font's line, as buttons and menus draw theirs.
        const n = try content(&f, "a\nb", .{});
        try testing.expectEqual(2 * @ceil(font.height), n.height(n.ctx, 100));
        var g = try t.frame(200, 200, 1);
        try label(&g, .{ .x = 0, .y = 0, .w = 200, .h = 200 }, "a\nb", .{});
        const two = baselines(&g, &buf);
        try testing.expectEqual(@ceil(font.height), two[1] - two[0]);
    }
}

test "a label's content: its widths for layout, and its height at a width" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 200, 1);
    const c = try content(&f, "one two three", .{ .wrap = true });
    try testing.expectEqual(@ceil(measure.width(&t.faces, "one two three", 14)), c.max_width);
    try testing.expectEqual(@ceil(measure.width(&t.faces, "three", 14)), c.min_width);
    const one = c.height(c.ctx, c.max_width);
    try testing.expect(one > 0);
    try testing.expectApproxEqAbs(3 * one, c.height(c.ctx, c.min_width), 0.01);
    // Without wrapping it can shrink to its ellipsis, on one line.
    const n = try content(&f, "one two three", .{});
    try testing.expectEqual(@ceil(measure.width(&t.faces, "\u{2026}", 14)), n.min_width);
    try testing.expectEqual(one, n.height(n.ctx, 1));
}

test "a label in a frame without fonts draws nothing, and still says what it is" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(100, 100, 1);
    try label(&f, .{ .x = 0, .y = 0, .w = 100, .h = 20 }, "Hi", .{});
    try testing.expectEqual(0, f.list.commands.items.len);
    try testing.expectEqual(1, f.semantics.nodes.items.len);
}

test "a label sized by its content in a layout shows all of it (whole-pixel rects)" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 100, 1);
    var l: layout.Layout = .init(f.arena);
    const row = try l.node(.none, .{ .width = .grow, .height = .grow });
    const n = try l.node(row, .{ .height = .grow, .content = try content(&f, "Widgets", .{}) });
    l.solve(.{ .x = 0, .y = 0, .w = 300, .h = 20 }); // 54.3 px of text in a 54 px rect
    try label(&f, l.rect(n), "Widgets", .{});
    try testing.expectEqual(7, t_ui.glyphs(&f));
}

test "a wrapped line never ends in an ellipsis, even where kerning made it measure wider" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const dots = t.sans.glyphIndex(0x2026);
    var w: f32 = 33;
    while (w <= 52) : (w += 1) {
        var f = try t.frame(300, 400, 1);
        try label(&f, .{ .x = 0, .y = 0, .w = w, .h = 400 }, "AVAVAVAVAVAVAVAVAVAVLTLTLTLTLTLTLT", .{ .wrap = true, .size = 28 });
        for (f.list.commands.items) |c| if (c == .glyph) try testing.expect(c.glyph.id != dots);
    }
}

test "text cut short with an ellipsis stays inside its rect, kerning and all" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const dots = t.sans.glyphIndex(0x2026);
    const dots_w = measure.width(&t.faces, ellipsis, 28);
    for ([_][]const u8{ "LTLTLTLTLTLTLTLT", "AVAVAVAVAVAVAVAV" }) |s| {
        var w: f32 = dots_w + 1;
        while (w < 200) : (w += 0.5) {
            var f = try t.frame(300, 100, 1);
            try label(&f, .{ .x = 0, .y = 0, .w = w, .h = 40 }, s, .{ .size = 28 });
            for (f.list.commands.items) |c| if (c == .glyph and c.glyph.id == dots) {
                try testing.expect(c.glyph.x + dots_w <= w + 0.01);
            };
        }
    }
}

test "wrapped lines keep their paragraph's direction; start is the right edge in right-to-left text" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const text = "אבגדהו abc.";
    const w = measure.width(&t.faces, "אבגדהו ", 14) + 1;
    var f = try t.frame(300, 100, 1);
    const rect: Rect = .{ .x = 0, .y = 0, .w = w, .h = 100 };
    try label(&f, rect, text, .{ .wrap = true });
    var dot: f32 = 0;
    var a: f32 = 0;
    for (f.list.commands.items) |c| if (c == .glyph) {
        if (c.glyph.id == t.sans.glyphIndex('.')) dot = c.glyph.x;
        if (c.glyph.id == t.sans.glyphIndex('a')) a = c.glyph.x;
    };
    try testing.expect(dot < a); // "abc." in a right-to-left paragraph: ".abc"
    // Its line ends at the right edge.
    const line2 = measure.width(&t.faces, "abc.", 14);
    try testing.expectApproxEqAbs(rect.w - line2, dot, 0.5);
}

test "highlighted bytes draw in their color, the rest in the label's" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 40, 1);
    const accent = f.theme.colors.accent;
    try label(&f, .{ .x = 0, .y = 0, .w = 200, .h = 40 }, "save_file", .{ .highlight = &.{ .{ .start = 0, .end = 1, .color = accent }, .{ .start = 5, .end = 6, .color = accent } } });
    var lit: usize = 0;
    var other: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph) {
        if (std.meta.eql(c.glyph.color, accent)) lit += 1 else other += 1;
    };
    try std.testing.expectEqual(2, lit);
    try std.testing.expectEqual(7, other);
    try f.end();
}

test "cut to as many bytes as it had, ellipsis and all: the ellipsis isn't highlighted" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 40, 1);
    const accent = f.theme.colors.accent;
    // "WWWW" (4 bytes) fits only as "W…" (4 bytes too).
    const size = f.theme.text_sizes.body;
    const w = measure.width(f.faces, "W", size) + measure.width(f.faces, ellipsis, size) + 0.5;
    try label(&f, .{ .x = 0, .y = 0, .w = w, .h = 40 }, "WWWW", .{ .highlight = &.{.{ .start = 1, .end = 2, .color = accent }} });
    var lit: usize = 0;
    var other: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph) {
        if (std.meta.eql(c.glyph.color, accent)) lit += 1 else other += 1;
    };
    try std.testing.expectEqual(0, lit);
    try std.testing.expectEqual(2, other);
    try f.end();
}

/// test/vertical's CJK font after the bundled sans, read at test time;
/// the caller frees `data` and keeps `font` where `faces` points.
const Cjk = struct {
    data: []u8,
    font: @import("../font/Font.zig"),
    faces: [2]measure.Face = undefined,

    fn load(c: *Cjk, t: *t_ui.TestUi) !void {
        var dir = try std.Io.Dir.cwd().openDir(testing.io, "test/vertical", .{});
        defer dir.close(testing.io);
        c.data = try dir.readFileAlloc(testing.io, "NotoSansCJKjp-Subset.otf", testing.allocator, .limited(1 << 20));
        c.font = try .parse(c.data);
        c.faces = .{ t.faces[0], .{ .font = &c.font, .id = try t.ui.glyphs.addFont(c.font) } };
        t.ui.faces = &c.faces;
    }
};

test "#796: a vertical label sets each paragraph top to bottom, columns right to left, and says what it is" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var c: Cjk = undefined;
    try c.load(&t);
    defer testing.allocator.free(c.data);
    var f = try t.frame(200, 200, 1);
    const rect: Rect = .{ .x = 10, .y = 20, .w = 100, .h = 150 };
    try label(&f, rect, "日本\n語", .{ .vertical = true });
    const n = f.semantics.nodes.items;
    try testing.expectEqual(1, n.len);
    try testing.expectEqualStrings("日本\n語", n[0].label);
    var xs: [3]f32 = undefined;
    var ys: [3]f32 = undefined;
    var k: usize = 0;
    for (f.list.commands.items) |cmd| if (cmd == .glyph) {
        xs[k] = cmd.glyph.x;
        ys[k] = cmd.glyph.y;
        k += 1;
    };
    try testing.expectEqual(3, k);
    // The first column at the rect's right, the second left of it; each
    // from the top, glyph under glyph a vertical advance apart.
    try testing.expectEqual(xs[0], xs[1]);
    try testing.expect(xs[2] < xs[0] and xs[0] < rect.x + rect.w);
    try testing.expect(ys[1] > ys[0] and ys[0] > rect.y);
    try testing.expectEqual(ys[0], ys[2]);
    // The weight kept (review of #796): made-up bold here, upright and
    // sideways alike.
    var b = try t.frame(200, 200, 1);
    try label(&b, rect, "日A", .{ .vertical = true, .weight = .bold });
    var bold: usize = 0;
    for (b.list.commands.items) |cmd| if (cmd == .glyph) {
        try testing.expect(cmd.glyph.synthetic.bold);
        bold += 1;
    };
    try testing.expectEqual(2, bold);
    // Latin turns sideways: drawn through a quarter turn.
    var g = try t.frame(200, 200, 1);
    try label(&g, rect, "AB", .{ .vertical = true });
    const grp = t_ui.first(&g, .push_group).?;
    try testing.expectEqual(@as(f32, 1), grp.transform.?.b);
    try testing.expectEqual(@as(f32, -1), grp.transform.?.c);
}

test "#796: a vertical label's content: as wide as its columns, as tall as its longest" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var c: Cjk = undefined;
    try c.load(&t);
    defer testing.allocator.free(c.data);
    var f = try t.frame(200, 200, 1);
    const one = try content(&f, "日本語", .{ .vertical = true });
    const two = try content(&f, "日本語\n日", .{ .vertical = true });
    try testing.expectEqual(one.max_width * 2, two.max_width);
    try testing.expectEqual(two.max_width, two.min_width);
    try testing.expectEqual(one.height(one.ctx, 0), two.height(two.ctx, 1000));
    try testing.expect(one.height(one.ctx, 0) >= 3 * 14);
}

test "#796 golden: vertical labels, upright CJK and sideways Latin, dark and light" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var c: Cjk = undefined;
    try c.load(&t);
    defer testing.allocator.free(c.data);
    const golden = @import("../render/golden.zig");
    inline for (.{ "label_vertical_dark", "label_vertical_light" }, .{ Theme.dark, Theme.light }) |name, theme| {
        t.ui.theme = theme;
        var f = try t.frame(160, 220, 1);
        try label(&f, .{ .x = 10, .y = 10, .w = 140, .h = 200 }, "縦書きのテキスト。\n「日本語」とABC 123", .{ .vertical = true, .size = 20 });
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "#1046: a title is a heading of level 1, a heading's of level 2, unless the label says its level; body and caption stay labels" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 200, 1);
    const at: Rect = .{ .x = 0, .y = 0, .w = 200, .h = 20 };
    try label(&f, at, "Tasks", .{ .role = .title });
    try label(&f, at, "Account", .{ .role = .heading });
    try label(&f, at, "Network", .{ .role = .heading, .level = 3 });
    try label(&f, at, "Plain", .{});
    try label(&f, at, "Hint", .{ .role = .caption });
    try f.end();
    const n = f.semantics.nodes.items;
    try testing.expectEqual(.heading, n[0].role);
    try testing.expectEqual(1, n[0].level);
    try testing.expectEqual(.heading, n[1].role);
    try testing.expectEqual(2, n[1].level);
    try testing.expectEqual(3, n[2].level);
    try testing.expectEqual(.label, n[3].role);
    try testing.expectEqual(.label, n[4].role);
}
