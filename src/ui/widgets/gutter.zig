// SPDX-License-Identifier: MIT

//! Gutter: line numbers and per-line markers beside a text area, lined
//! up with the lines it shows.
//!
//!     const r = try zui.widgets.textArea(f, @src(), text_rect, gpa, &text, .{});
//!     const g = try zui.widgets.gutter(f, @src(), gutter_rect, r.visible, .{ .markers = &marks });
//!     for (g.clicks) |c| switch (c.on) {
//!         .number => app.selectLine(c.line),
//!         .margin, .marker => app.toggleBreakpoint(c.line),
//!     };
//!
//! The area reports its lines on screen (`text_area.Visible`) once the
//! frame's input is in, so a gutter built after it in the same frame
//! matches what the area drew, scrolled and edited. A line is a logical
//! line (the text split at `\n`): its number sits on its first row, on
//! the text's baseline, at the text's size, as editors number wrapped
//! lines; the current line's (the caret's) in the text color, the rest
//! muted. Numbers are right-aligned in a column as wide as the last
//! line's number (`gutterWidth`), in the gutter's faces (`Options.faces`:
//! a mono face's tabular digits) or the theme's.
//!
//! Columns, left to right: icons (`Options.icons`), numbers, change bars
//! (`Options.bars`). Markers are the caller's (zui knows nothing of
//! breakpoints or version control): an icon on a line's first row (a
//! breakpoint, a bookmark), or a change bar over all its rows (added,
//! changed; a deleted one is a wedge at the line's top, where lines were
//! taken out).
//!
//! Folds (`Options.folds`): a column of chevrons right of the numbers,
//! one per foldable line the caller marks (`Mark.fold`): right while
//! folded, down while open (Lucide's, as VS Code draws them); labelled,
//! they are expandable buttons, expanded while open, whose clicks,
//! Space and Enter the caller turns into its folds for the text area
//! (`text_area.Options.folds`). Folded lines aren't in the area's
//! visible lines, so their numbers are skipped.
//!
//! Clicks: on a number, the margin or a marker each come back as a
//! `Click` (`line`, `on`), in the order the frame's events made them; one
//! click a frame (`Ui.begin` gives each its own, #534), plus Space or Enter on a focused marker. What a
//! click does is the caller's: selecting the line in the area
//! (`text_area.Options.select`), toggling a breakpoint. The pointer is a
//! hand over what takes clicks.
//!
//! Screen readers: numbers are presentational (GTK's source view gutter
//! isn't exposed either; the text area says which line the caret is on).
//! A marker with a `label` ("Breakpoint on line 12") is a button: focused
//! by Tab, all of them one Tab stop (a focus group, `Options.label`), Up
//! and Down between them. A marker without one is decoration and takes
//! no clicks.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/button/,
//! https://www.w3.org/WAI/ARIA/apg/practices/keyboard-interface/#kbd_roving_tabindex
// ponytail: a click lands on the line that was under the pointer when it
// was made (last frame's place, as all input in zui); a line that the
// same frame scrolled out of view isn't built, so its click is dropped.
// ponytail: the wheel over the gutter doesn't scroll the area; give the
// area a scroll region over both when an app asks.
// ponytail: one clickable icon and one clickable bar a line; more of a
// kind on a line are drawn, not clickable (their ids would clash).

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Color = @import("../render/color.zig").Color;
const Interaction = @import("../core/input.zig").Interaction;
const layout = @import("../core/layout.zig");
const measure = @import("../text/measure.zig");
const Face = measure.Face;
const text_run = @import("../text/run.zig");
const icons = @import("../icons/icons.zig");
const lucide = @import("../icons/lucide.zig");
const text_area = @import("text_area.zig");
const common = @import("common.zig");
const icon = @import("icon.zig");

/// How a gutter is built.
pub const Options = struct {
    /// Tells apart gutters built by the same call (in a loop).
    key: u64 = 0,
    /// What its markers are ("Breakpoints"), for the semantic tree: the
    /// focus group holding the labelled ones.
    label: []const u8 = "",
    /// The faces numbers are drawn in (a mono face's tabular digits);
    /// null for the theme's (`Frame.faces`). Borrowed for the call.
    faces: ?[]const Face = null,
    /// The caller's markers, any order. Borrowed for the call.
    markers: []const Marker = &.{},
    /// A column for icon markers, left of the numbers.
    icons: bool = true,
    /// A column for fold markers (`Mark.fold`), right of the numbers.
    folds: bool = false,
    /// A column for change bars, right of the numbers (and the folds).
    bars: bool = true,
};

/// A mark on a line: an icon or a change bar.
pub const Marker = struct {
    /// The line, from 0 (`text_area.VisibleLine.index`).
    line: usize,
    mark: Mark,
    /// Null for the mark's own: the text color for an icon; for a bar,
    /// the accent (added), the warning color (changed), the error color
    /// (deleted). Give your own green for added lines.
    color: ?Color = null,
    /// What it means, for screen readers ("Breakpoint on line 12"): a
    /// marker with one is a button and takes clicks; without, decoration.
    label: []const u8 = "",
};

/// What a marker shows.
pub const Mark = union(enum) {
    /// An icon in the icon column, on the line's first row.
    icon: icons.Icon,
    /// A change bar in the bar column.
    bar: Change,
    /// A foldable line's chevron in the fold column (`Options.folds`):
    /// true while folded (pointing right), false while open (down). The
    /// caller adds one per line that can fold and, given a `label`
    /// ("Fold lines 3 to 9"), hears its clicks (`Part.marker`), Space and
    /// Enter: it toggles its fold (`text_area.Options.folds`).
    fold: bool,
};

/// How a line differs from the saved text.
pub const Change = enum {
    /// A bar over the line's rows.
    added,
    /// A bar over the line's rows.
    changed,
    /// Lines taken out above this one: a wedge at its top.
    deleted,
};

/// A click on the gutter.
pub const Click = struct {
    /// The line clicked, from 0.
    line: usize,
    on: Part,
    /// The index in `Frame.events` of the event that made it: the left
    /// release for a pointer click, the key for Space or Enter on a
    /// marker. The gutter is built after its text took the frame's
    /// events, so an app applying a click (moving the caret) after
    /// text typed in the same frame checks it against this, as
    /// `Frame.focusAfter` does.
    at: usize = 0,
};

/// What of the gutter was clicked.
pub const Part = union(enum) {
    /// The line's number.
    number,
    /// The rest of the line's row: the icon and bar columns where no
    /// clickable marker is (a click there adds a breakpoint, in editors).
    margin,
    /// A labelled marker: its index in `Options.markers`.
    marker: usize,
};

/// What happened to the gutter this frame.
pub const Result = struct {
    /// Every click, Space and Enter, in the order of the frame's events.
    /// In the frame's arena.
    clicks: []const Click = &.{},
};

/// The gutter's columns, from its left edge (pixels).
const Columns = struct {
    icon_x: f32,
    icon_w: f32,
    num_x: f32,
    num_w: f32,
    fold_x: f32,
    fold_w: f32,
    bar_x: f32,
    bar_w: f32,
    width: f32,
};

fn facesOf(f: *const Ui.Frame, opts: Options) []const Face {
    return opts.faces orelse f.faces;
}

fn columns(f: *const Ui.Frame, count: usize, opts: Options) Columns {
    const s = f.scale;
    const size = f.theme.text_sizes.body * s;
    const pad = @round(f.theme.spacing.sm * s);
    // The widest digit, so any number fits whatever the face.
    var digit_w: f32 = 0;
    const faces = facesOf(f, opts);
    if (faces.len > 0) for ("0123456789") |d| {
        digit_w = @max(digit_w, measure.width(faces, &.{d}, size));
    };
    var digits: f32 = 1;
    var n = @max(count, 1);
    while (n >= 10) : (n /= 10) digits += 1;
    var c: Columns = .{ .icon_x = pad, .icon_w = 0, .num_x = 0, .num_w = @ceil(digits * digit_w), .fold_x = 0, .fold_w = 0, .bar_x = 0, .bar_w = 0, .width = 0 };
    if (opts.icons) c.icon_w = @ceil(size) + pad;
    c.num_x = c.icon_x + c.icon_w;
    c.fold_x = c.num_x + c.num_w + pad;
    if (opts.folds) c.fold_w = @ceil(size);
    c.bar_x = c.fold_x + c.fold_w;
    if (opts.bars) c.bar_w = @max(1, @round(3 * s));
    c.width = c.bar_x + c.bar_w + pad;
    return c;
}

/// The width (pixels) of a gutter numbering `count` lines: as many
/// digits as `count` has, and the columns `opts` asks for.
pub fn gutterWidth(f: *const Ui.Frame, count: usize, opts: Options) f32 {
    return columns(f, count, opts).width;
}

/// A gutter's size for layout: `gutterWidth` wide, any height.
pub fn gutterContent(f: *Ui.Frame, count: usize, opts: Options) error{OutOfMemory}!layout.Content {
    return common.fixedContent(f, gutterWidth(f, count, opts), 0);
}

/// A gutter over `rect` (pixels) for the lines a text area shows
/// (`lines`, its `Result.visible` this frame).
pub fn gutter(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, lines: text_area.Visible, opts: Options) error{OutOfMemory}!Result {
    const gid = f.id(src, opts.key);
    const c = f.theme.colors;
    const cols = columns(f, lines.count, opts);
    const faces = facesOf(f, opts);
    const size = f.theme.text_sizes.body * f.scale;
    var clicks: std.ArrayList(Click) = .empty;

    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
    try f.draw(.{ .push_clip = rect });
    // A row band per line: its number, and the margin around it.
    for (lines.lines) |ln| {
        const band: Rect = .{ .x = rect.x, .y = ln.y, .w = rect.w, .h = lines.row_h * @as(f32, @floatFromInt(ln.rows)) };
        // The band is the margin; the number a region of its own over
        // it, so a click is told by what it went down on, whatever
        // frame it comes up in.
        const num: Rect = .{ .x = rect.x + cols.num_x, .y = band.y, .w = cols.fold_x - cols.num_x, .h = band.h };
        // Only where the gutter is: a narrow one's number column, or a
        // wrapped line's rows past its top or bottom, would take the
        // text's clicks.
        inline for (.{ Part.margin, Part.number }, .{ band, num }, 0..) |on, r, k| {
            const i = try f.interact(Id.of(gid, @src(), ln.index * 2 + k), within(r, rect), .{ .click = true });
            if (i.hovered or i.active) f.cursor = .pointer;
            if (i.clicked) try clicks.append(f.arena, .{ .line = ln.index, .on = on, .at = releaseAt(f) });
        }
        if (faces.len == 0) continue;
        const digits = try std.fmt.allocPrint(f.arena, "{d}", .{ln.index + 1});
        const r = try f.textRun(faces, digits, size, .ltr);
        const right = rect.x + cols.num_x + cols.num_w;
        try text_run.draw(&f.list, f.arena, r, right - r.width, ln.y + lines.baseline, if (ln.index == lines.current) c.text else c.text_muted);
    }

    // Markers over the bands: the labelled ones are buttons, one Tab
    // stop together.
    const claimed = try f.arena.alloc(u3, lines.lines.len);
    @memset(claimed, 0);
    var group = false;
    for (opts.markers, 0..) |m, k| {
        const at = find(lines.lines, m.line) orelse continue;
        const ln = lines.lines[at];
        const h = lines.row_h * @as(f32, @floatFromInt(ln.rows));
        const tag: u3 = switch (m.mark) {
            .icon => 1,
            .bar => 2,
            .fold => 4,
        };
        // Where it takes clicks.
        var hot: Rect = undefined;
        switch (m.mark) {
            .icon => |ic| {
                hot = .{ .x = rect.x + cols.icon_x, .y = ln.y, .w = cols.icon_w, .h = lines.row_h };
                try icon.icon(f, hot, ic, .{ .size = f.theme.text_sizes.body * 0.85, .color = m.color orelse c.text });
            },
            .bar => |ch| {
                const color = m.color orelse switch (ch) {
                    .added => c.accent,
                    .changed => c.warningColor(),
                    .deleted => c.invalid,
                };
                const x = rect.x + cols.bar_x;
                hot = .{ .x = x - cols.bar_w, .y = ln.y, .w = 3 * cols.bar_w, .h = h };
                if (ch == .deleted) {
                    // A wedge on the line's top edge, pointing into the
                    // text: lines were taken out above it.
                    const half = @round(2 * cols.bar_w);
                    try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = ln.y - half / 2, .w = 2 * cols.bar_w, .h = half }, .color = color, .radius = .all(half / 2) } });
                    hot.h = lines.row_h;
                } else try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = ln.y, .w = cols.bar_w, .h = h }, .color = color } });
            },
            .fold => |folded| {
                hot = .{ .x = rect.x + cols.fold_x, .y = ln.y, .w = cols.fold_w, .h = lines.row_h };
                try icon.icon(f, hot, if (folded) lucide.chevron_right else lucide.chevron_down, .{ .size = f.theme.text_sizes.body * 0.85, .color = m.color orelse c.text_muted });
            },
        }
        if (m.label.len == 0 or claimed[at] & tag != 0) continue;
        claimed[at] |= tag;
        if (!group) {
            group = true;
            try f.beginFocusGroup(Id.of(gid, @src(), 0), .{ .label = opts.label, .orientation = .vertical, .wrap = false });
        }
        const id = Id.of(gid, @src(), m.line * 8 + tag);
        const i = try f.interact(id, within(hot, rect), .{ .click = true, .focus = true });
        const folded: ?bool = if (m.mark == .fold) m.mark.fold else null;
        try f.describe(.{ .id = id, .role = .button, .label = m.label, .bounds = hot, .expandable = folded != null, .expanded = folded == false });
        if (i.hovered or i.active) f.cursor = .pointer;
        if (i.focused) try common.focusRing(f, hot, f.theme.radii.sm * f.scale);
        const click: Click = .{ .line = m.line, .on = .{ .marker = k }, .at = releaseAt(f) };
        if (i.clicked) try clicks.append(f.arena, click);
        for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and !e.key.repeat and common.sentTo(f, n, id, i)) {
            const mods = e.key.mods;
            if (mods.ctrl or mods.alt or mods.super) continue;
            if (e.key.sym == .space or e.key.sym == .enter) try clicks.append(f.arena, .{ .line = click.line, .on = click.on, .at = n });
        };
    }
    if (group) f.endFocusGroup();
    try f.draw(.pop_clip);

    // In the order of the events that made them: a marker's click comes
    // under its line's band, so a band's click is its own only when no
    // marker took it.
    std.sort.insertion(Click, clicks.items, {}, struct {
        fn before(_: void, a: Click, b: Click) bool {
            return a.at < b.at;
        }
    }.before);
    return .{ .clicks = clicks.items };
}

/// The event a click this frame came with: the last left release (one
/// click a frame: `Ui.begin` gives each its own, #534).
fn releaseAt(f: *const Ui.Frame) usize {
    var at = f.events.len;
    for (f.events, 0..) |e, k| if (e == .pointer_button and e.pointer_button.button == .left and !e.pointer_button.pressed) {
        at = k;
    };
    return at;
}

/// `r` cut to `bounds` (empty when they don't meet).
fn within(r: Rect, bounds: Rect) Rect {
    const x0 = @max(r.x, bounds.x);
    const y0 = @max(r.y, bounds.y);
    return .{ .x = x0, .y = y0, .w = @max(0, @min(r.x + r.w, bounds.x + bounds.w) - x0), .h = @max(0, @min(r.y + r.h, bounds.y + bounds.h) - y0) };
}

/// The place of line `index` in `lines` (sorted by index), or null.
fn find(lines: []const text_area.VisibleLine, index: usize) ?usize {
    var lo: usize = 0;
    var hi = lines.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (lines[mid].index < index) lo = mid + 1 else hi = mid;
    }
    return if (lo < lines.len and lines[lo].index == index) lo else null;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const Font = @import("../font/Font.zig");

const area_box: Rect = .{ .x = 60, .y = 10, .w = 200, .h = 150 };
const here = struct {
    fn src() std.builtin.SourceLocation {
        return @src();
    }
}.src();
const gutter_here = struct {
    fn src() std.builtin.SourceLocation {
        return @src();
    }
}.src();

/// A text area with a gutter to its left, in a test Ui.
const Pair = struct {
    t: t_ui.TestUi = undefined,
    text: std.ArrayList(u8) = .empty,
    f: Ui.Frame = undefined,
    area: text_area.Options = .{},
    opts: Options = .{},
    last: Result = .{},
    shown: text_area.Visible = .{},
    /// The gutter's width; null for `gutterWidth`.
    width: ?f32 = null,

    fn init(p: *Pair, s: []const u8) !void {
        p.* = .{};
        try p.t.init();
        try p.text.appendSlice(testing.allocator, s);
        try p.frame();
    }

    fn deinit(p: *Pair) void {
        p.text.deinit(testing.allocator);
        p.t.deinit();
    }

    fn rect(p: *Pair) Rect {
        const w = p.width orelse gutterWidth(&p.f, p.shown.count, p.opts);
        return .{ .x = area_box.x - w, .y = area_box.y, .w = w, .h = area_box.h };
    }

    fn frame(p: *Pair) !void {
        p.f = try p.t.frame(300, 200, 1);
        p.shown = (try text_area.textArea(&p.f, here, area_box, testing.allocator, &p.text, p.area)).visible;
        p.last = try gutter(&p.f, gutter_here, p.rect(), p.shown, p.opts);
        try p.f.end();
    }

    /// The window y of line `index`'s first row, as last shown.
    fn yOf(p: *Pair, index: usize) f32 {
        for (p.shown.lines) |ln| if (ln.index == index) return ln.y;
        unreachable;
    }
};

/// `got`'s lines and parts are `want`'s, in order (`at` aside).
fn expectClicks(want: []const Click, got: []const Click) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqual(w.line, g.line);
        try testing.expectEqual(w.on, g.on);
    }
}

/// The glyphs drawn left of the area: the gutter's.
fn gutterGlyphs(f: *const Ui.Frame) ![]const @FieldType(@import("../render/DrawList.zig").Command, "glyph") {
    var out: std.ArrayList(@FieldType(@import("../render/DrawList.zig").Command, "glyph")) = .empty;
    for (f.list.commands.items) |c| if (c == .glyph and c.glyph.x < area_box.x) try out.append(f.arena, c.glyph);
    return out.items;
}

/// The text's glyphs: right of the gutter.
fn areaGlyphY(f: *const Ui.Frame, near: f32) ?f32 {
    for (f.list.commands.items) |c| if (c == .glyph and c.glyph.x > area_box.x and @abs(c.glyph.y - near) < 5) return c.glyph.y;
    return null;
}

test "numbers sit on each line's first row, on the text's baseline, right-aligned; the current line's in the text color" {
    var p: Pair = undefined;
    try p.init("one\nthe quick brown fox jumps over the lazy dog and on\nthree");
    defer p.deinit();
    try p.frame();
    const v = p.shown;
    try testing.expect(v.lines[1].rows > 1);
    const gl = try gutterGlyphs(&p.f);
    try testing.expectEqual(3, gl.len); // "1", "2", "3": none on wrapped rows
    const c = p.f.theme.colors;
    for (gl, 0..) |g, k| {
        try testing.expectEqual(v.lines[k].y + v.baseline, g.y);
        try testing.expectEqual(areaGlyphY(&p.f, g.y).?, g.y);
        try testing.expectEqual(if (k == 0) c.text else c.text_muted, g.color);
    }
    // Right-aligned: "1" and "3" end at the same x, inside the gutter.
    const cols = columns(&p.f, 3, .{});
    const r = p.rect();
    for (gl) |g| try testing.expect(g.x >= r.x + cols.num_x and g.x < r.x + cols.num_x + cols.num_w);
    // The caret on line 3: its number in the text color.
    p.area.select = .{ .anchor = p.text.items.len, .caret = p.text.items.len };
    try p.frame();
    p.area.select = null;
    try testing.expectEqual(2, p.shown.current);
    const gl2 = try gutterGlyphs(&p.f);
    try testing.expectEqual(c.text_muted, gl2[0].color);
    try testing.expectEqual(c.text, gl2[2].color);
}

test "#959: beside a text area at 1.5 line height, the numbers stay on the text's baselines, a line height apart" {
    var p: Pair = undefined;
    try p.init("one\nthe quick brown fox jumps over the lazy dog and on\nthree");
    defer p.deinit();
    p.t.ui.theme.line_height = 1.5;
    try p.frame();
    const v = p.shown;
    const line_h = @ceil(1.5 * p.f.theme.text_sizes.body);
    try testing.expectEqual(line_h, v.row_h);
    try testing.expect(v.lines[1].rows > 1);
    try testing.expectEqual(v.lines[0].y + line_h, v.lines[1].y);
    const gl = try gutterGlyphs(&p.f);
    try testing.expectEqual(3, gl.len);
    for (gl, 0..) |g, k| {
        try testing.expectEqual(v.lines[k].y + v.baseline, g.y);
        try testing.expectEqual(areaGlyphY(&p.f, g.y).?, g.y);
    }
}

test "a mono gutter beside sans text: the digits in mono, on the same baselines" {
    var p: Pair = undefined;
    try p.init("a\nb\nc");
    defer p.deinit();
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    const faces = [_]Face{.{ .font = &mono, .id = try p.t.ui.glyphs.addFont(mono) }};
    p.opts.faces = &faces;
    try p.frame();
    const gl = try gutterGlyphs(&p.f);
    try testing.expectEqual(3, gl.len);
    for (gl, 0..) |g, k| {
        try testing.expectEqual(faces[0].id, g.font);
        try testing.expectEqual(p.shown.lines[k].y + p.shown.baseline, g.y);
        try testing.expectEqual(areaGlyphY(&p.f, g.y).?, g.y);
    }
}

test "the width grows with the last line's digit count" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 200, 1);
    defer f.end() catch {};
    const w1 = gutterWidth(&f, 9, .{});
    const w2 = gutterWidth(&f, 10, .{});
    try testing.expect(w2 > w1);
    try testing.expectEqual(w2, gutterWidth(&f, 99, .{}));
    try testing.expectEqual(w2 - w1, gutterWidth(&f, 100, .{}) - w2);
    try testing.expect(gutterWidth(&f, 9, .{ .icons = false, .bars = false }) < w1);
    const c = try gutterContent(&f, 10, .{});
    try testing.expectEqual(w2, c.min_width);
}

test "an empty text: one line, numbered 1" {
    var p: Pair = undefined;
    try p.init("");
    defer p.deinit();
    try p.frame();
    const gl = try gutterGlyphs(&p.f);
    try testing.expectEqual(1, gl.len);
    try testing.expectEqual(p.t.sans.glyphIndex('1'), gl[0].id);
}

test "a click on a number or the margin says which line; the pointer is a hand over it" {
    var p: Pair = undefined;
    try p.init("a\nb\nc");
    defer p.deinit();
    try p.frame();
    const r = p.rect();
    const cols = columns(&p.f, 3, .{});
    const y = p.yOf(1) + 2;
    t_ui.click(&p.t.ui, r.x + cols.num_x + cols.num_w / 2, y);
    try p.frame();
    try expectClicks(&.{.{ .line = 1, .on = .number }}, p.last.clicks);
    try testing.expectEqual(.pointer, p.f.cursor);
    t_ui.click(&p.t.ui, r.x + cols.icon_x + 2, p.yOf(2) + 2);
    try p.frame();
    try expectClicks(&.{.{ .line = 2, .on = .margin }}, p.last.clicks);
    try p.frame();
    try testing.expectEqual(0, p.last.clicks.len);
}

test "a number pressed in one frame and released in the next is still a click on the number, as the margin's is on the margin" {
    var p: Pair = undefined;
    try p.init("a\nb\nc");
    defer p.deinit();
    try p.frame();
    const r = p.rect();
    const cols = columns(&p.f, 3, .{});
    inline for (.{ .{ r.x + cols.num_x + cols.num_w / 2, Part.number }, .{ r.x + cols.icon_x + 2, Part.margin } }) |at| {
        const x = at[0];
        const y = p.yOf(1) + 2;
        p.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
        p.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
        try p.frame();
        try testing.expectEqual(0, p.last.clicks.len);
        p.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
        try p.frame();
        try expectClicks(&.{.{ .line = 1, .on = at[1] }}, p.last.clicks);
    }
}

test "#521: a gutter narrower than its columns: its numbers take no clicks past its edge, on the text beside it" {
    var p: Pair = undefined;
    try p.init("a\nb\nc");
    defer p.deinit();
    p.opts.icons = true;
    const cols = columns(&p.f, 3, p.opts);
    // The numbers' column starts at the gutter's right edge.
    p.width = cols.num_x;
    try p.frame();
    t_ui.click(&p.t.ui, area_box.x + 2, p.yOf(1) + 2);
    try p.frame();
    try testing.expectEqual(0, p.last.clicks.len);
    // Its margin still takes them.
    t_ui.click(&p.t.ui, area_box.x - 2, p.yOf(1) + 2);
    try p.frame();
    try expectClicks(&.{.{ .line = 1, .on = .margin }}, p.last.clicks);
}

const breakpoint: Marker = .{ .line = 0, .mark = .{ .icon = lucide.circle }, .label = "Breakpoint on line 1" };

test "markers: an icon on the first row, a bar over every row, a deleted wedge at the top; labelled ones are buttons" {
    var p: Pair = undefined;
    try p.init("one\nthe quick brown fox jumps over the lazy dog and on\nthree");
    defer p.deinit();
    const red: Color = .hex(0xff0000);
    const green: Color = .hex(0x00ff00);
    const blue: Color = .hex(0x0000ff);
    p.opts.markers = &.{
        .{ .line = 0, .mark = .{ .icon = lucide.circle }, .color = red, .label = "Breakpoint on line 1" },
        .{ .line = 1, .mark = .{ .bar = .added }, .color = green },
        .{ .line = 2, .mark = .{ .bar = .deleted }, .color = blue },
        .{ .line = 40, .mark = .{ .bar = .changed } }, // not shown
    };
    p.opts.label = "Breakpoints";
    try p.frame();
    const v = p.shown;
    const r = p.rect();
    const cols = columns(&p.f, 3, p.opts);
    var icon_path = false;
    var bar: ?Rect = null;
    var wedge: ?Rect = null;
    for (p.f.list.commands.items) |c| switch (c) {
        .path => |pa| if (std.meta.eql(pa.paint.solid, red)) {
            icon_path = true;
        },
        .rect => |re| {
            if (std.meta.eql(re.color, green)) bar = re.bounds;
            if (std.meta.eql(re.color, blue)) wedge = re.bounds;
        },
        else => {},
    };
    try testing.expect(icon_path);
    try testing.expectEqual(v.lines[1].y, bar.?.y);
    try testing.expectEqual(v.row_h * @as(f32, @floatFromInt(v.lines[1].rows)), bar.?.h);
    try testing.expectEqual(r.x + cols.bar_x, bar.?.x);
    try testing.expect(wedge.?.h < v.row_h / 2);
    try testing.expect(@abs(wedge.?.y - v.lines[2].y) < v.row_h / 2);
    var buttons: usize = 0;
    var group = false;
    for (p.f.semantics.nodes.items) |n| {
        if (n.role == .button and std.mem.eql(u8, n.label, "Breakpoint on line 1")) buttons += 1;
        if (n.role == .group and std.mem.eql(u8, n.label, "Breakpoints")) group = true;
    }
    try testing.expectEqual(1, buttons);
    try testing.expect(group);
    // A click on the unlabelled bar is the margin's.
    const y0 = v.lines[0].y + v.row_h / 2;
    t_ui.click(&p.t.ui, r.x + cols.bar_x + 1, v.lines[1].y + 2);
    try p.frame();
    try expectClicks(&.{.{ .line = 1, .on = .margin }}, p.last.clicks);
    t_ui.click(&p.t.ui, r.x + cols.icon_x + cols.icon_w / 2, y0);
    try p.frame();
    try expectClicks(&.{.{ .line = 0, .on = .{ .marker = 0 } }}, p.last.clicks);
}

test "#636: each click says the event that made it: the release for a pointer, the key for a marker; typing after it in one frame comes later" {
    var p: Pair = undefined;
    try p.init("a\nb\nc");
    defer p.deinit();
    p.opts.markers = &.{.{ .line = 2, .mark = .{ .icon = lucide.circle }, .label = "Breakpoint on line 3" }};
    try p.frame();
    const r = p.rect();
    const cols = columns(&p.f, 3, p.opts);
    // Line b's number clicked, then Z typed, in one frame.
    t_ui.click(&p.t.ui, r.x + cols.num_x + cols.num_w / 2, p.yOf(1) + 2);
    t_ui.typeText(&p.t.ui, "Z");
    try p.frame();
    var release: ?usize = null;
    var text: ?usize = null;
    for (p.f.events, 0..) |e, k| switch (e) {
        .pointer_button => |b| if (!b.pressed) {
            release = k;
        },
        .text => text = k,
        else => {},
    };
    try testing.expectEqual(1, p.last.clicks.len);
    try testing.expectEqual(release.?, p.last.clicks[0].at);
    try testing.expect(p.last.clicks[0].at < text.?);
    // The marker focused by a click, then Enter on it: the key's index.
    t_ui.click(&p.t.ui, r.x + cols.icon_x + cols.icon_w / 2, p.yOf(2) + 2);
    try p.frame();
    t_ui.typeText(&p.t.ui, "Y");
    t_ui.key(&p.t.ui, .enter);
    try p.frame();
    var key: ?usize = null;
    for (p.f.events, 0..) |e, k| if (e == .key) {
        key = k;
    };
    try testing.expectEqual(1, p.last.clicks.len);
    try testing.expectEqual(key.?, p.last.clicks[0].at);
}

test "two markers in one frame: Enter on the focused one and a click on another come in event order; across frames, one click each" {
    var p: Pair = undefined;
    try p.init("a\nb\nc");
    defer p.deinit();
    p.opts.markers = &.{
        .{ .line = 0, .mark = .{ .icon = lucide.circle }, .label = "Breakpoint on line 1" },
        .{ .line = 2, .mark = .{ .icon = lucide.circle }, .label = "Breakpoint on line 3" },
    };
    try p.frame();
    const r = p.rect();
    const cols = columns(&p.f, 3, p.opts);
    const x = r.x + cols.icon_x + cols.icon_w / 2;
    // Clicks across frames: one each.
    t_ui.click(&p.t.ui, x, p.yOf(0) + 2);
    try p.frame();
    try expectClicks(&.{.{ .line = 0, .on = .{ .marker = 0 } }}, p.last.clicks);
    t_ui.click(&p.t.ui, x, p.yOf(2) + 2);
    try p.frame();
    try expectClicks(&.{.{ .line = 2, .on = .{ .marker = 1 } }}, p.last.clicks);
    // Marker 2 focused (by its click): Enter on it, then a click on
    // marker 1.
    t_ui.key(&p.t.ui, .enter);
    t_ui.click(&p.t.ui, x, p.yOf(0) + 2);
    try p.frame();
    try expectClicks(&.{ .{ .line = 2, .on = .{ .marker = 1 } }, .{ .line = 0, .on = .{ .marker = 0 } } }, p.last.clicks);
    // Now marker 1 focused: a click on marker 2, then Enter (on it: the
    // press focused it).
    t_ui.click(&p.t.ui, x, p.yOf(2) + 2);
    t_ui.key(&p.t.ui, .space);
    try p.frame();
    try expectClicks(&.{ .{ .line = 2, .on = .{ .marker = 1 } }, .{ .line = 2, .on = .{ .marker = 1 } } }, p.last.clicks);
    // Down moves focus to the other marker (one Tab stop, the arrows
    // between them).
    t_ui.key(&p.t.ui, .up);
    try p.frame();
    t_ui.key(&p.t.ui, .enter);
    try p.frame();
    try expectClicks(&.{.{ .line = 0, .on = .{ .marker = 0 } }}, p.last.clicks);
}

test "the area scrolled in the frame the gutter is clicked: the click is the line that was under the pointer" {
    var p: Pair = undefined;
    try p.init("");
    defer p.deinit();
    for (0..40) |k| try p.text.print(testing.allocator, "line {d}\n", .{k});
    try p.frame();
    const r = p.rect();
    const cols = columns(&p.f, p.shown.count, p.opts);
    const y = p.yOf(2) + 2;
    p.t.ui.addEvent(.{ .pointer_motion = .{ .x = area_box.x + 20, .y = area_box.y + 20 } });
    p.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 15, .steps_y = 1, .source = .wheel } });
    t_ui.click(&p.t.ui, r.x + cols.num_x + 2, y);
    try p.frame();
    try testing.expect(p.shown.scroll_y > 0);
    try expectClicks(&.{.{ .line = 2, .on = .number }}, p.last.clicks);
    // Drawn where the area now has it.
    try testing.expect(p.yOf(2) < y - 2);
}

test "out of memory anywhere in frames of an area with a gutter comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try Font.parse(@import("../font/bundled.zig").sans);
            var faces = [_]Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            try text.appendSlice(gpa, "one\nthe quick brown fox jumps over the lazy dog\nthree");
            const markers = [_]Marker{
                breakpoint,
                .{ .line = 1, .mark = .{ .bar = .changed }, .label = "Changed" },
                .{ .line = 2, .mark = .{ .bar = .deleted } },
            };
            for (0..3) |k| {
                if (k == 1) t_ui.click(&ui, 20, 15);
                if (k == 2) t_ui.key(&ui, .enter);
                var f = try ui.begin(300, 200, 1);
                const v = (try text_area.textArea(&f, here, area_box, gpa, &text, .{})).visible;
                _ = try gutter(&f, gutter_here, .{ .x = 10, .y = 10, .w = 50, .h = 100 }, v, .{ .markers = &markers });
                try f.end();
            }
        }
    }.run, .{});
}

/// The box around a path's points (moves and lines: Lucide's chevrons),
/// on screen.
fn pathBox(pa: @FieldType(@import("../render/DrawList.zig").Command, "path")) Rect {
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    for (pa.segments) |sg| switch (sg) {
        .move, .line => |raw| {
            const pt = pa.transform.apply(raw);
            x0 = @min(x0, pt.x);
            y0 = @min(y0, pt.y);
            x1 = @max(x1, pt.x);
            y1 = @max(y1, pt.y);
        },
        else => {},
    };
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

const two_blocks = "fn a() {\n  x\n}\nfn b() {\n  y\n}";
const fold_markers = [_]Marker{
    .{ .line = 0, .mark = .{ .fold = true }, .label = "Unfold lines 2 to 2" },
    .{ .line = 3, .mark = .{ .fold = false }, .label = "Fold lines 5 to 5" },
};

test "fold markers: a chevron in the fold column, right while folded and down while open; buttons, expandable; a click is the marker's" {
    var p: Pair = undefined;
    try p.init(two_blocks);
    defer p.deinit();
    p.area.folds = &.{.{ .line = 0, .end = 1 }};
    p.opts.folds = true;
    p.opts.markers = &fold_markers;
    try p.frame();
    try testing.expect(gutterWidth(&p.f, 6, .{ .folds = true }) > gutterWidth(&p.f, 6, .{}));
    const r = p.rect();
    const cols = columns(&p.f, p.shown.count, p.opts);
    // Line 1 hidden: the gutter numbers 1, 3, 4...
    try testing.expectEqual(2, p.shown.lines[1].index);
    var boxes: std.ArrayList(Rect) = .empty;
    for (p.f.list.commands.items) |c| if (c == .path) {
        const b = pathBox(c.path);
        if (b.x >= r.x + cols.fold_x and b.x + b.w <= r.x + cols.fold_x + cols.fold_w) try boxes.append(p.f.arena, b);
    };
    try testing.expectEqual(2, boxes.items.len);
    try testing.expect(boxes.items[0].h > boxes.items[0].w); // >
    try testing.expect(boxes.items[1].w > boxes.items[1].h); // v
    try testing.expect(@abs(boxes.items[0].y + boxes.items[0].h / 2 - (p.yOf(0) + p.shown.row_h / 2)) < 2);
    var seen: usize = 0;
    for (p.f.semantics.nodes.items) |n| if (n.role == .button) {
        if (std.mem.eql(u8, n.label, fold_markers[0].label)) {
            try testing.expect(n.state.expandable and !n.state.expanded);
            seen += 1;
        }
        if (std.mem.eql(u8, n.label, fold_markers[1].label)) {
            try testing.expect(n.state.expandable and n.state.expanded);
            seen += 1;
        }
    };
    try testing.expectEqual(2, seen);
    t_ui.click(&p.t.ui, r.x + cols.fold_x + cols.fold_w / 2, p.yOf(3) + 2);
    try p.frame();
    try expectClicks(&.{.{ .line = 3, .on = .{ .marker = 1 } }}, p.last.clicks);
    // The fold column without a marker is margin, not the number.
    t_ui.click(&p.t.ui, r.x + cols.fold_x + 1, p.yOf(2) + 2);
    try p.frame();
    try expectClicks(&.{.{ .line = 2, .on = .margin }}, p.last.clicks);
}

test "golden: folded code with its placeholder and the gutter's fold markers; dark, light and high contrast" {
    const golden = @import("../render/golden.zig");
    const Theme = @import("../core/theme.zig").Theme;
    const names = .{ "gutter_folds_dark", "gutter_folds_light", "gutter_folds_high_contrast_dark", "gutter_folds_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        var p: Pair = undefined;
        try p.init("fn area(w: f32) f32 {\n    return w * w;\n}\n\nfn twice(x: f32) f32 {\n    const y = x;\n    return y + y;\n}");
        defer p.deinit();
        p.t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        p.t.ui.high_contrast = k >= 2;
        p.area.folds = &.{.{ .line = 4, .end = 6 }};
        p.opts.folds = true;
        p.opts.markers = &.{
            .{ .line = 0, .mark = .{ .fold = false }, .label = "Fold lines 2 to 2" },
            .{ .line = 4, .mark = .{ .fold = true }, .label = "Unfold lines 6 to 7" },
        };
        try p.frame();
        p.f = try p.t.frame(300, 200, 1);
        p.shown = (try text_area.textArea(&p.f, here, area_box, testing.allocator, &p.text, p.area)).visible;
        _ = try gutter(&p.f, gutter_here, p.rect(), p.shown, p.opts);
        const b = try p.t.render(&p.f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "golden: numbers, a wrapped line, a breakpoint and change bars; dark, light and high contrast" {
    const golden = @import("../render/golden.zig");
    const Theme = @import("../core/theme.zig").Theme;
    const names = .{ "gutter_dark", "gutter_light", "gutter_high_contrast_dark", "gutter_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        var p: Pair = undefined;
        try p.init("fn main() void {\n    // a comment long enough to wrap onto the next row\n    run();\n}");
        defer p.deinit();
        p.t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        p.t.ui.high_contrast = k >= 2;
        p.area.select = .{ .anchor = 60, .caret = 60 };
        p.opts.markers = &.{
            .{ .line = 2, .mark = .{ .icon = lucide.circle }, .label = "Breakpoint on line 3" },
            .{ .line = 1, .mark = .{ .bar = .changed } },
            .{ .line = 2, .mark = .{ .bar = .added }, .color = .hex(0x40a02b) },
            .{ .line = 3, .mark = .{ .bar = .deleted } },
        };
        try p.frame();
        p.f = try p.t.frame(300, 200, 1);
        p.shown = (try text_area.textArea(&p.f, here, area_box, testing.allocator, &p.text, p.area)).visible;
        _ = try gutter(&p.f, gutter_here, p.rect(), p.shown, p.opts);
        const b = try p.t.render(&p.f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}
