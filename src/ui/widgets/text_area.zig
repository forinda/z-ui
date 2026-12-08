// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Multi-line text area: wrapped text the caller owns, for comments,
//! messages and notes (not a code editor: that is swala's).
//!
//!     const r = try zui.widgets.textArea(f, @src(), rect, gpa, &note, .{ .history = &note_history });
//!     if (r.changed) save();
//!     if (r.submitted) send(); // Ctrl+Enter
//!
//! The text is an `std.ArrayList(u8)` the caller keeps, grown with
//! `gpa`; lines wrap between words at the area's width (text/wrap.zig,
//! UAX #14), each paragraph in its own direction (UAX #9: a
//! right-to-left one starts at the right edge). Focused, it takes:
//! - typed text at the caret, over the selection (newlines kept, tabs
//!   as spaces, other control characters dropped); Enter starts a line,
//!   Ctrl+Enter is `submitted`;
//! - Left/Right by grapheme cluster, Ctrl by word; Up/Down a line,
//!   keeping the column the caret had; Page Up/Down by the lines in
//!   view; Home/End the line's ends, Ctrl the text's; Shift selects;
//! - Backspace/Delete, Ctrl+A/C/X/V, and with a `TextHistory`,
//!   Ctrl+Z to undo, Ctrl+Shift+Z or Ctrl+Y to redo;
//! - a click places the caret, a drag selects; the wheel scrolls, and
//!   the caret stays in view as it moves;
//! - text selected becomes the primary selection (read-only too); a
//!   middle click pastes it where it lands (not read-only).
//!
//! Input methods get the caret's rect (`Frame.text_area`); the preedit
//! shows underlined at the caret.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/textbox/ (a textbox,
//! multiline).
// ponytail: lays out every paragraph every frame, each shaped and
// wrapped once and then cached (an edit reshapes its paragraph): fine
// for notes and pages of text, not megabytes (swala's rope); lines in
// view only when an app needs more. Arrows move in logical order, as the text field's. No
// double-click word selection or Shift+click.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Event = @import("../platform/event.zig").Event;
const Interaction = @import("../core/input.zig").Interaction;
const Scroll = @import("../core/scroll.zig").Scroll;
const measure = @import("../text/measure.zig");
const Face = measure.Face;
const text_run = @import("../text/run.zig");
const wrap = @import("../text/wrap.zig");
const bidi = @import("../text/bidi.zig");
const hit = @import("../text/hit.zig");
const label = @import("label.zig");
const common = @import("common.zig");
const edit = @import("edit.zig");

/// How a text area is built.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`).
    style: Ui.Style = .{},
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    /// Shown, muted, while the text is empty.
    placeholder: []const u8 = "",
    /// What the area is for, for the semantic tree; empty for the
    /// placeholder.
    label: []const u8 = "",
    /// Most bytes the text grows to by typing or pasting.
    max_len: usize = std.math.maxInt(usize),
    /// Selectable and copyable, never edited.
    read_only: bool = false,
    /// Shown, but takes no focus or edits.
    disabled: bool = false,
    /// Where edits are kept for undo and redo; none, no undo. The caller
    /// keeps it with the text, and clears it when changing the text.
    history: ?*edit.TextHistory = null,
};

/// What happened to the area this frame.
pub const Result = struct {
    /// The text changed.
    changed: bool = false,
    /// Ctrl+Enter was pressed.
    submitted: bool = false,
};

const State = struct {
    caret: usize = 0,
    anchor: usize = 0,
    /// The x Up and Down aim for: where the caret was when they began.
    goal_x: ?f32 = null,
    /// The caret is at the end of a wrapped line, not at the start of the
    /// next (the same byte): after End, or a click past a line's end.
    upstream: bool = false,
    scroll: Scroll = .{},
    preedit: Event.Preedit = .{},
    paste_pending: bool = false,
    /// A middle-click paste waits for the primary selection to be read.
    primary_pending: bool = false,
    /// The selection last made the primary selection
    /// (`common.offerPrimary`).
    primary: u64 = 0,
    dragging: bool = false,
};

/// One laid out line: `text[start..end]` (without its newline), `y` from
/// the text's top, `x` where its run starts (a right-to-left paragraph's
/// lines end at the right edge).
const Line = struct {
    start: usize,
    end: usize,
    /// Whether the text wraps here (no newline): the next line starts
    /// at `end`.
    soft: bool,
    x: f32,
    y: f32,
    /// What shows, without trailing spaces (wrap.zig).
    width: f32,
    run: *const text_run.Run,
};

/// A caret place: the byte, and whether it ends the line above (a wrap
/// point, `State.upstream`).
const Place = struct { at: usize, up: bool = false };

const Layout = struct {
    lines: []const Line,
    line_h: f32,
    /// The glyphs' box in a line: its top and its baseline from the
    /// line's top.
    glyph_top: f32,
    baseline: f32,
    glyph_h: f32,

    fn height(l: Layout) f32 {
        return l.line_h * @as(f32, @floatFromInt(l.lines.len));
    }

    /// The line holding the caret at `p`: a wrap point is the next
    /// line's, unless the caret ends the line above.
    fn lineOf(l: Layout, p: Place) usize {
        var k: usize = 0;
        while (k + 1 < l.lines.len and l.lines[k + 1].start <= p.at) k += 1;
        if (p.up and k > 0 and l.lines[k - 1].soft and l.lines[k - 1].end == p.at) k -= 1;
        return k;
    }

    /// The last place the caret can be on line `k`: before a newline or
    /// the spaces a wrap leaves; at the wrap point, ending this line,
    /// when there are none (a break after a hyphen, a cut word); the
    /// text's end.
    fn lastOf(l: Layout, text: []const u8, k: usize) Place {
        const ln = l.lines[k];
        if (!ln.soft) return .{ .at = ln.end };
        var e = ln.end;
        while (e > ln.start and text[e - 1] == ' ') e -= 1;
        return if (e < ln.end) .{ .at = e } else .{ .at = ln.end, .up = true };
    }

    /// Where the caret at `p` is, from the text's top left.
    fn caretOf(l: Layout, text: []const u8, p: Place) struct { x: f32, k: usize } {
        const k = l.lineOf(p);
        const ln = l.lines[k];
        const in = @min(p.at -| ln.start, ln.end - ln.start);
        return .{ .x = ln.x + hit.caretX(ln.run, text[ln.start..ln.end], in), .k = k };
    }

    /// The caret nearest `x` on line `k`.
    fn onLine(l: Layout, text: []const u8, k: usize, x: f32) Place {
        const ln = l.lines[k];
        const at = ln.start + hit.hit(ln.run, text[ln.start..ln.end], x - ln.x).at;
        const last = l.lastOf(text, k);
        return if (at >= last.at) last else .{ .at = at };
    }

    /// The caret nearest the point (`x`, `y`) from the text's top left.
    fn pointed(l: Layout, text: []const u8, x: f32, y: f32) Place {
        const n: f32 = @floatFromInt(l.lines.len);
        const k: usize = @intFromFloat(std.math.clamp(@floor(y / l.line_h), 0, n - 1));
        return l.onLine(text, k, x);
    }
};

/// The text's lines at `width`, in the body text size. Each paragraph
/// is shaped on its own (cached by its text), so an edit reshapes only
/// the paragraph it's in.
fn layout(f: *Ui.Frame, text: []const u8, width: f32) error{OutOfMemory}!Layout {
    const size = f.theme.text.body * f.scale;
    var lines: std.ArrayList(Line) = .empty;
    // The faces the text's glyphs come from, for the line height.
    var used: std.ArrayList(u16) = .empty;
    var last_font: ?u16 = null;
    var start: usize = 0;
    while (true) {
        const nl = std.mem.indexOfScalarPos(u8, text, start, '\n');
        // CRLF ends a paragraph as LF does (text the app set may have it).
        const end = if (nl) |i| (if (i > start and text[i - 1] == '\r') i - 1 else i) else text.len;
        const para = text[start..end];
        const dir = bidi.paragraphDirection(para);
        const pr = try f.textRun(f.faces, para, size, dir);
        for (pr.glyphs) |g| if (g.font != last_font) {
            last_font = g.font;
            if (std.mem.indexOfScalar(u16, used.items, g.font) == null) try used.append(f.arena, g.font);
        };
        const kept = try f.wrapped(pr, width);
        const wrapped: []const wrap.Line = if (kept.len == 0) &.{.{ .start = 0, .end = 0, .width = 0 }} else kept;
        for (wrapped, 0..) |w, k| {
            const last = k + 1 == wrapped.len;
            // A line's run is its own text: the paragraph's, when it's
            // all one line.
            const r = if (w.start == 0 and w.end == para.len) pr else try f.textRun(f.faces, para[w.start..w.end], size, dir);
            try lines.append(f.arena, .{
                .start = start + w.start,
                .end = start + w.end,
                .soft = !last,
                .x = if (dir == .rtl) width - r.width else 0,
                .y = 0,
                .width = w.width,
                .run = r,
            });
        }
        start = (nl orelse break) + 1;
    }
    const m = metricsOf(f.faces, used.items, size);
    const line_h = @max(1, @ceil(m.height));
    const glyph_h = @ceil(m.ascent + m.descent);
    const glyph_top = @round((line_h - glyph_h) / 2);
    for (lines.items, 0..) |*ln, k| ln.y = line_h * @as(f32, @floatFromInt(k));
    return .{ .lines = lines.items, .line_h = line_h, .glyph_top = glyph_top, .baseline = glyph_top + @round(m.ascent), .glyph_h = glyph_h };
}

/// Line metrics of the primary face and every other face in `used` (by
/// `Face.id`): what `measure.lineMetricsFor` finds by scanning the
/// text, read off its shaped glyphs instead.
fn metricsOf(faces: []const Face, used: []const u16, size: f32) measure.LineMetrics {
    var m = measure.lineMetrics(faces[0].font, size);
    var gap = m.height - m.ascent - m.descent;
    for (faces[1..]) |face| {
        if (std.mem.indexOfScalar(u16, used, face.id) == null or face.font == faces[0].font) continue;
        const o = measure.lineMetrics(face.font, size);
        m.ascent = @max(m.ascent, o.ascent);
        m.descent = @max(m.descent, o.descent);
        gap = @max(gap, o.height - o.ascent - o.descent);
    }
    m.height = m.ascent + m.descent + gap;
    return m;
}

/// Where the text goes in `rect`: inside the padding, left of the
/// scrollbar.
fn innerOf(f: *const Ui.Frame, rect: Rect) Rect {
    const px = @round(f.theme.spacing.md * f.scale);
    const py = @round(f.theme.spacing.sm * f.scale);
    const bar = barWidth(f);
    return .{ .x = rect.x + px, .y = rect.y + py, .w = @max(1, rect.w - 2 * px - bar), .h = @max(0, rect.h - 2 * py) };
}

fn barWidth(f: *const Ui.Frame) f32 {
    return @round(8 * f.scale);
}

/// A text area over `rect` (pixels) editing `text` (grown with `gpa`).
pub fn textArea(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, gpa: std.mem.Allocator, text: *std.ArrayList(u8), opts: Options) !Result {
    try f.pushStyle(opts.style);
    defer f.popTheme();
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    const i: Interaction = if (opts.disabled) .{} else try f.interact(id, rect, .{ .click = true, .focus = true, .paste = !opts.read_only });
    if (i.hovered or i.active) f.cursor = .text;
    st.caret = edit.boundary(text.items, st.caret);
    st.anchor = edit.boundary(text.items, st.anchor);
    const inner = innerOf(f, rect);

    var ed: Editor = .{ .f = f, .gpa = gpa, .text = text, .st = st, .opts = opts, .width = inner.w, .view_h = inner.h };
    // A middle click focused it this frame.
    var took_focus = false;
    if (f.faces.len > 0) for (f.events, 0..) |e, n| switch (e) {
        .pointer_button => |b| if (b.button == .left) {
            const on_area = if (f.targets.len == f.events.len) f.targets[n] == id and id != .none else i.pressed;
            if (b.pressed and on_area) {
                ed.moveTo(try ed.pointAt(inner, b.x, b.y), false);
                st.dragging = true;
            } else if (!b.pressed) st.dragging = false;
        } else if (!opts.disabled and !opts.read_only and common.middlePressed(f, n, id, i)) {
            // A middle-click paste: the primary selection at the point,
            // the area focused, the clipboard left alone.
            took_focus = true;
            f.focus(id); // routing already did (`Sense.paste`), unless built by hand
            ed.moveTo(try ed.pointAt(inner, b.x, b.y), false);
            if (try f.pastePrimary()) |s| {
                if (try ed.insert(s)) ed.result.changed = true;
            } else st.primary_pending = true;
        },
        .pointer_motion => |m| if (st.dragging) {
            ed.moveTo(try ed.pointAt(inner, m.x, m.y), true);
        },
        .pointer_leave => st.dragging = false,
        else => if (!opts.disabled and common.sentTo(f, n, id, i)) switch (e) {
            .text => |t| if (!opts.read_only and try ed.insert(t.slice())) {
                ed.result.changed = true;
            },
            .preedit => |p| if (!opts.read_only) {
                st.preedit = p;
                ed.follow = true;
            },
            // The event doesn't say which read is in: each waits until
            // its own gives text (as text_input.zig's, with its limit).
            .paste => if (!opts.read_only) {
                if (st.paste_pending) if (try f.paste()) |s| {
                    st.paste_pending = false;
                    if (try ed.insert(s)) ed.result.changed = true;
                };
                if (st.primary_pending) if (try f.pastePrimary()) |s| {
                    st.primary_pending = false;
                    if (try ed.insert(s)) ed.result.changed = true;
                };
            },
            .key => |k| if (k.pressed) try ed.key(k),
            else => {},
        },
    };
    if (!i.active) st.dragging = false;
    // A selection made (not mid-drag) is the primary selection, read-only
    // or not.
    if (i.focused and !st.dragging) {
        try common.offerPrimary(f, &st.primary, ed.selected(), @min(st.caret, st.anchor));
    }
    if ((!i.focused and !took_focus) or opts.read_only) {
        st.preedit = .{};
        st.paste_pending = false;
        st.primary_pending = false;
    }

    try f.describe(.{
        .id = if (opts.disabled) .none else id,
        .role = .text_input,
        .label = if (opts.label.len > 0) opts.label else opts.placeholder,
        .value = text.items,
        .bounds = rect,
        .disabled = opts.disabled,
        .multiline = true,
        .read_only = opts.read_only,
        .caret = .of(st.caret, st.anchor, text.items.len),
    });
    try draw(f, id, rect, inner, i, &ed);
    return ed.result;
}

/// The edits and moves one frame's keys and text make.
const Editor = struct {
    f: *Ui.Frame,
    gpa: std.mem.Allocator,
    text: *std.ArrayList(u8),
    st: *State,
    opts: Options,
    width: f32,
    view_h: f32,
    result: Result = .{},
    /// The caret moved or the text changed: keep the caret in view.
    follow: bool = false,
    /// The text laid out as it is now; null after an edit.
    lay: ?Layout = null,

    fn lines(ed: *Editor) error{OutOfMemory}!Layout {
        if (ed.lay == null) ed.lay = try layout(ed.f, ed.text.items, ed.width);
        return ed.lay.?;
    }

    /// The caret nearest a point on screen.
    fn pointAt(ed: *Editor, inner: Rect, x: f32, y: f32) error{OutOfMemory}!Place {
        const s = ed.st.scroll;
        return (try ed.lines()).pointed(ed.text.items, x - inner.x + @as(f32, @floatCast(s.x)), y - inner.y + @as(f32, @floatCast(s.y)));
    }

    /// The caret moved, not by typing: the word being typed ends.
    fn moved(ed: *Editor) void {
        ed.follow = true;
        if (ed.opts.history) |h| h.seal();
    }

    fn move(ed: *Editor, to: usize, extend: bool) void {
        ed.moveTo(.{ .at = to }, extend);
    }

    fn moveTo(ed: *Editor, p: Place, extend: bool) void {
        ed.st.caret = p.at;
        ed.st.upstream = p.up;
        if (!extend) ed.st.anchor = p.at;
        ed.moved();
    }

    fn selected(ed: *const Editor) []const u8 {
        return ed.text.items[@min(ed.st.caret, ed.st.anchor)..@max(ed.st.caret, ed.st.anchor)];
    }

    /// Up (-1) or down (1) `n` lines, toward the column the caret aims for.
    fn vertical(ed: *Editor, by: isize, extend: bool) error{OutOfMemory}!void {
        const l = try ed.lines();
        const t = ed.text.items;
        const c = l.caretOf(t, .{ .at = ed.st.caret, .up = ed.st.upstream });
        const goal = ed.st.goal_x orelse c.x;
        const k: isize = @as(isize, @intCast(c.k)) + by;
        const last: isize = @intCast(l.lines.len - 1);
        const to: Place = if (k < 0) .{ .at = 0 } else if (k > last) .{ .at = t.len } else l.onLine(t, @intCast(k), goal);
        ed.moveTo(to, extend);
        ed.st.goal_x = goal;
    }

    fn key(ed: *Editor, k: Event.Key) error{OutOfMemory}!void {
        const m = k.mods;
        if (m.alt or m.super) return;
        const t = ed.text.items;
        const st = ed.st;
        const has_sel = st.caret != st.anchor;
        const editable = !ed.opts.read_only;
        const goal = st.goal_x;
        st.goal_x = null; // kept by Up, Down, Page Up and Page Down only
        switch (k.key) {
            .left, .right => {
                const left = k.key == .left;
                if (has_sel and !m.shift) {
                    ed.move(if (left) @min(st.caret, st.anchor) else @max(st.caret, st.anchor), false);
                } else {
                    const to = if (left)
                        (if (m.ctrl) edit.wordLeft(t, st.caret) else edit.prevCluster(t, st.caret))
                    else
                        (if (m.ctrl) edit.wordRight(t, st.caret) else edit.nextCluster(t, st.caret));
                    ed.move(to, m.shift);
                }
            },
            .up, .down, .page_up, .page_down => {
                st.goal_x = goal;
                const l = try ed.lines();
                const page: isize = @max(1, @as(isize, @intFromFloat(@floor(ed.view_h / l.line_h))));
                const by: isize = switch (k.key) {
                    .up => -1,
                    .down => 1,
                    .page_up => -page,
                    else => page,
                };
                try ed.vertical(by, m.shift);
            },
            .home, .end => {
                const to: Place = if (m.ctrl) .{ .at = if (k.key == .home) 0 else t.len } else blk: {
                    const l = try ed.lines();
                    const line = l.lineOf(.{ .at = st.caret, .up = st.upstream });
                    break :blk if (k.key == .home) .{ .at = l.lines[line].start } else l.lastOf(t, line);
                };
                ed.moveTo(to, m.shift);
            },
            .backspace, .delete => if (editable) {
                const before: edit.TextHistory.Caret = .{ .caret = st.caret, .anchor = st.anchor };
                if (!has_sel) {
                    const back = k.key == .backspace;
                    st.anchor = if (back)
                        (if (m.ctrl) edit.wordLeft(t, st.caret) else edit.prevCluster(t, st.caret))
                    else
                        (if (m.ctrl) edit.wordRight(t, st.caret) else edit.nextCluster(t, st.caret));
                }
                if (try ed.replaceFrom("", before)) ed.result.changed = true;
            },
            .enter => if (m.ctrl) {
                ed.result.submitted = true;
            } else if (editable and try ed.insert("\n")) {
                ed.result.changed = true;
            },
            .a => if (m.ctrl) {
                ed.move(0, false);
                ed.move(t.len, true);
            },
            .c => if (m.ctrl and has_sel) {
                _ = try ed.f.copy(ed.selected());
            },
            .x => if (m.ctrl and has_sel) {
                if (try ed.f.copy(ed.selected()) == .published and editable and try ed.replace("")) ed.result.changed = true;
            },
            .v => if (m.ctrl and editable) {
                if (try ed.f.paste()) |s| {
                    if (try ed.insert(s)) ed.result.changed = true;
                } else st.paste_pending = true;
            },
            .z => if (m.ctrl and editable) try ed.history(!m.shift),
            .y => if (m.ctrl and editable) try ed.history(false),
            else => {},
        }
    }

    fn history(ed: *Editor, undo: bool) error{OutOfMemory}!void {
        const h = ed.opts.history orelse return;
        const to = (if (undo) try h.undo(ed.gpa, ed.text) else try h.redo(ed.gpa, ed.text)) orelse return;
        ed.st.caret = edit.boundary(ed.text.items, to.caret);
        ed.st.anchor = edit.boundary(ed.text.items, to.anchor);
        ed.lay = null;
        ed.follow = true;
        ed.result.changed = true;
    }

    /// Puts `s` over the selection, noting it in the history; true when
    /// the text changed.
    fn replace(ed: *Editor, s: []const u8) error{OutOfMemory}!bool {
        return ed.replaceFrom(s, .{ .caret = ed.st.caret, .anchor = ed.st.anchor });
    }

    /// `replace`, the caret before it being `before` for undo (a
    /// Backspace's, before it selected what it deletes).
    fn replaceFrom(ed: *Editor, s: []const u8, before: edit.TextHistory.Caret) error{OutOfMemory}!bool {
        const lo = @min(ed.st.caret, ed.st.anchor);
        const hi = @max(ed.st.caret, ed.st.anchor);
        if (lo == hi and s.len == 0) return false;
        // Room first: the history never notes an edit the text didn't get.
        try ed.text.ensureUnusedCapacity(ed.gpa, s.len -| (hi - lo));
        if (ed.opts.history) |h| try h.record(lo, ed.text.items[lo..hi], s, before);
        ed.text.replaceRangeAssumeCapacity(lo, hi - lo, s);
        ed.st.caret = lo + s.len;
        ed.st.anchor = ed.st.caret;
        ed.st.upstream = false;
        ed.lay = null;
        ed.follow = true;
        return true;
    }

    /// Puts `raw` (cleaned, cut to `max_len`) over the selection.
    fn insert(ed: *Editor, raw: []const u8) error{OutOfMemory}!bool {
        var s = try edit.clean(ed.f.arena, raw, .lines);
        const lo = @min(ed.st.caret, ed.st.anchor);
        const hi = @max(ed.st.caret, ed.st.anchor);
        const room = ed.opts.max_len -| (ed.text.items.len - (hi - lo));
        if (s.len > room) {
            var n = room;
            while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
            s = s[0..n];
        }
        if (s.len == 0) return false;
        return ed.replace(s);
    }
};

/// Scrolling, drawing and the caret for input methods.
fn draw(f: *Ui.Frame, id: Id, rect: Rect, inner: Rect, i: Interaction, ed: *Editor) error{OutOfMemory}!void {
    const st = ed.st;
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    const edge = @max(1, @round(f.scale));
    try f.add(.{ .rect = .{ .rect = rect, .color = if (ed.opts.disabled) c.surface else c.background, .radius = .all(radius) } });
    try f.add(.{ .border = .{ .rect = rect, .color = c.border, .width = edge, .radius = .all(radius) } });
    if (i.focused) try common.focusRing(f, rect, radius);
    if (f.faces.len == 0) return;

    // The preedit goes in at the caret, for show.
    const text = ed.text.items;
    const pre = st.preedit.slice();
    const shown = if (pre.len == 0) text else try std.mem.concat(f.arena, u8, &.{ text[0..st.caret], pre, text[st.caret..] });
    const caret_at = st.caret + if (pre.len == 0) 0 else @as(usize, st.preedit.cursor orelse st.preedit.len);
    const l = if (pre.len == 0) try ed.lines() else try layout(f, shown, inner.w);

    // Scroll: the wheel and the bar, then the caret back in view if it
    // moved.
    const scroll_id = Id.of(id, @src(), 0);
    const bounds: Scroll.Bounds = .{
        .hit = rect,
        .view = inner,
        .content_w = inner.w,
        .content_h = l.height(),
        .step = 3 * l.line_h,
        .bar = barWidth(f),
    };
    try st.scroll.update(f, scroll_id, bounds);
    const cp = l.caretOf(shown, .{ .at = caret_at, .up = st.upstream and pre.len == 0 });
    const cy: f64 = l.lines[cp.k].y;
    const cy32: f32 = l.lines[cp.k].y;
    if (ed.follow) {
        if (cy < st.scroll.y) st.scroll.y = cy;
        if (cy + l.line_h > st.scroll.y + inner.h) st.scroll.y = cy + l.line_h - inner.h;
        st.scroll.y = @max(0, st.scroll.y);
    }
    const ox = inner.x;
    const oy = inner.y - @as(f32, @floatCast(st.scroll.y));

    try f.add(.{ .push_clip = .{ .x = rect.x + edge, .y = rect.y + edge, .w = @max(0, rect.w - 2 * edge), .h = @max(0, rect.h - 2 * edge) } });
    const lo = @min(st.caret, st.anchor);
    const hi = @max(st.caret, st.anchor);
    const sel_color = if (i.focused) c.selection else c.selection_unfocused;
    const nl_w = @round(f.theme.text.body * f.scale / 3);
    for (l.lines) |ln| {
        const top = oy + ln.y;
        if (top + l.line_h < rect.y or top > rect.y + rect.h) continue;
        const line_text = shown[ln.start..ln.end];
        if (pre.len == 0 and lo < hi and lo <= ln.end and hi > ln.start) {
            const a = @max(lo, ln.start) - ln.start;
            const b = @min(hi, ln.end) - ln.start;
            if (a < b) for (try hit.selection(f.arena, ln.run, line_text, a, b)) |sp| {
                try f.add(.{ .rect = .{ .rect = .{ .x = ox + ln.x + sp.x0, .y = top + l.glyph_top, .w = sp.x1 - sp.x0, .h = l.glyph_h }, .color = sel_color } });
            };
            // The newline selected too: a sliver past the line's end.
            if (!ln.soft and hi > ln.end and ln.end < shown.len) {
                try f.add(.{ .rect = .{ .rect = .{ .x = ox + ln.x + ln.run.width, .y = top + l.glyph_top, .w = nl_w, .h = l.glyph_h }, .color = sel_color } });
            }
        }
        try text_run.draw(&f.list, f.arena, ln.run, ox + ln.x, top + l.baseline, if (ed.opts.disabled) c.text_muted else c.text);
    }
    if (shown.len == 0) {
        try label.draw(f, .{ .x = ox, .y = oy, .w = inner.w, .h = l.line_h }, ed.opts.placeholder, .{ .color = c.text_muted });
    }
    const caret: Rect = .{ .x = @round(ox + cp.x), .y = oy + cy32 + l.glyph_top, .w = edge, .h = l.glyph_h };
    if (pre.len > 0) {
        const ln = l.lines[cp.k];
        const a = ox + ln.x + hit.caretX(ln.run, shown[ln.start..ln.end], @min(st.caret -| ln.start, ln.end - ln.start));
        const b = ox + ln.x + hit.caretX(ln.run, shown[ln.start..ln.end], @min((st.caret + pre.len) -| ln.start, ln.end - ln.start));
        const y = oy + cy32 + l.baseline + @round(2 * f.scale) + edge / 2;
        try f.add(.{ .line = .{ .from = .{ .x = a, .y = y }, .to = .{ .x = b, .y = y }, .width = edge, .color = c.text } });
    }
    if (i.focused) try f.add(.{ .rect = .{ .rect = caret, .color = c.caret } });
    try f.add(.pop_clip);
    try st.scroll.bars(f, scroll_id, bounds, f.theme.scrollbar());
    if (i.focused) f.text_area = .{ .x = caret.x, .y = caret.y, .w = caret.w, .h = caret.h };
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const Font = @import("../font/Font.zig");
const Key = @import("../platform/key.zig").Key;
const Mods = @import("../platform/key.zig").Mods;

const box: Rect = .{ .x = 10, .y = 10, .w = 200, .h = 100 };
const here = struct {
    fn src() std.builtin.SourceLocation {
        return @src();
    }
}.src(); // the area's call site, for its ID

/// A text area over `box` in a test Ui, with a clipboard and a history.
const Area = struct {
    t: t_ui.TestUi = undefined,
    text: std.ArrayList(u8) = .empty,
    history: edit.TextHistory = .init(testing.allocator),
    clip: t_ui.FakeClipboard = .{},
    prim: t_ui.FakeClipboard = .{},
    f: Ui.Frame = undefined,
    opts: Options = .{},
    last: Result = .{},

    /// Focused, the caret at the start.
    fn init(a: *Area, s: []const u8) !void {
        a.* = .{};
        try a.t.init();
        try a.text.appendSlice(testing.allocator, s);
        try a.frame();
        t_ui.click(&a.t.ui, box.x + 2, box.y + 2);
        try a.frame();
    }

    fn deinit(a: *Area) void {
        a.text.deinit(testing.allocator);
        a.history.deinit();
        a.clip.deinit();
        a.prim.deinit();
        a.t.deinit();
    }

    fn frame(a: *Area) !void {
        a.f = try a.t.frame(300, 200, 1);
        a.f.clipboard = a.clip.clipboard();
        a.f.primary = a.prim.clipboard();
        var o = a.opts;
        o.history = &a.history;
        a.last = try textArea(&a.f, here, box, testing.allocator, &a.text, o);
        try a.f.end();
    }

    fn key(a: *Area, k: Key) !void {
        t_ui.key(&a.t.ui, k);
        try a.frame();
    }

    fn keyWith(a: *Area, k: Key, mods: Mods) !void {
        t_ui.keyWith(&a.t.ui, k, mods);
        try a.frame();
    }

    fn typed(a: *Area, s: []const u8) !void {
        t_ui.typeText(&a.t.ui, s);
        try a.frame();
    }

    fn st(a: *Area) *State {
        return a.f.state(State, a.f.id(here, 0)) catch unreachable;
    }

    fn caret(a: *Area) usize {
        return a.st().caret;
    }

    fn place(a: *Area, at: usize) void {
        a.st().caret = at;
        a.st().anchor = at;
    }

    /// The laid out lines of the text as the area shows it.
    fn lines(a: *Area) !Layout {
        return layout(&a.f, a.text.items, innerOf(&a.f, box).w);
    }
};

test "typing goes in at the caret; Enter starts a new line; Ctrl+Enter submits" {
    var a: Area = undefined;
    try a.init("");
    defer a.deinit();
    try a.typed("one");
    try a.key(.enter);
    try a.typed("two");
    try testing.expectEqualStrings("one\ntwo", a.text.items);
    try testing.expect(a.last.changed);
    try testing.expectEqual(7, a.caret());
    try a.keyWith(.enter, .{ .ctrl = true });
    try testing.expect(a.last.submitted);
    try testing.expectEqualStrings("one\ntwo", a.text.items);
    // Pasted line breaks stay, as "\n".
    try a.clip.text.appendSlice(testing.allocator, "\r\nthree\tfour");
    try a.keyWith(.v, .{ .ctrl = true });
    try testing.expectEqualStrings("one\ntwo\nthree four", a.text.items);
}

test "long lines wrap at the area's width, between words" {
    var a: Area = undefined;
    try a.init("the quick brown fox jumps over the lazy dog and keeps running far away");
    defer a.deinit();
    const l = try a.lines();
    try testing.expect(l.lines.len > 1);
    for (l.lines) |line| try testing.expect(line.width <= innerOf(&a.f, box).w);
    // Lines follow each other, each a line height lower.
    try testing.expectEqual(l.line_h, l.lines[1].y - l.lines[0].y);
}

test "typing reshapes only the paragraph typed in, not the whole text" {
    var a: Area = undefined;
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    for (0..40) |k| try long.print(testing.allocator, "line {d}\n", .{k});
    try a.init(long.items);
    defer a.deinit();
    try a.typed("x"); // a first frame shapes all
    const before = a.t.ui.runs.misses;
    try a.typed("y");
    // The paragraph typed in, its one line shaped with it: not the
    // whole text again.
    try testing.expectEqual(1, a.t.ui.runs.misses - before);
}

test "a paragraph wraps with the lines around it in place, empty ones included" {
    var a: Area = undefined;
    try a.init("one\n\nthe quick brown fox jumps over the lazy dog and keeps running far away\nend\n");
    defer a.deinit();
    const l = try a.lines();
    try testing.expect(l.lines.len > 5);
    try testing.expectEqualStrings("one", a.text.items[l.lines[0].start..l.lines[0].end]);
    try testing.expectEqual(l.lines[1].start, l.lines[1].end); // the empty paragraph
    try testing.expect(!l.lines[0].soft and !l.lines[1].soft and l.lines[2].soft);
    const last = l.lines[l.lines.len - 1];
    try testing.expectEqual(a.text.items.len, last.start); // after the final newline
    try testing.expectEqualStrings("end", a.text.items[l.lines[l.lines.len - 2].start..l.lines[l.lines.len - 2].end]);
    for (l.lines, 0..) |ln, k| try testing.expectEqual(l.line_h * @as(f32, @floatFromInt(k)), ln.y);
}

test "Up and Down keep the column the caret had, across shorter lines" {
    var a: Area = undefined;
    try a.init("abcdef\nab\nabcdef");
    defer a.deinit();
    a.place(5);
    try a.key(.down);
    try testing.expectEqual(9, a.caret()); // the end of "ab"
    try a.key(.down);
    try testing.expectEqual(15, a.caret()); // back at column 5
    try a.key(.up);
    try a.key(.up);
    try testing.expectEqual(5, a.caret());
    // Up on the first line goes to its start, Down on the last to its end.
    try a.key(.up);
    try testing.expectEqual(0, a.caret());
    a.place(12);
    try a.key(.down);
    try testing.expectEqual(16, a.caret());
    // Shift selects.
    try a.keyWith(.up, .{ .shift = true });
    try testing.expectEqual(16, a.st().anchor);
}

test "Home and End go to the line's ends, with Ctrl to the text's" {
    var a: Area = undefined;
    try a.init("first line\nsecond line");
    defer a.deinit();
    a.place(14);
    try a.key(.home);
    try testing.expectEqual(11, a.caret());
    try a.key(.end);
    try testing.expectEqual(22, a.caret());
    try a.keyWith(.home, .{ .ctrl = true });
    try testing.expectEqual(0, a.caret());
    try a.key(.end);
    try testing.expectEqual(10, a.caret()); // before the newline
    try a.keyWith(.end, .{ .ctrl = true, .shift = true });
    try testing.expectEqual(22, a.caret());
    try testing.expectEqual(10, a.st().anchor);
}

test "a click places the caret on the line under it; a drag selects across lines; copy takes the line break" {
    var a: Area = undefined;
    try a.init("first\nsecond\nthird");
    defer a.deinit();
    const l = try a.lines();
    const inner = innerOf(&a.f, box);
    const y2 = inner.y + l.lines[1].y + l.line_h / 2;
    t_ui.click(&a.t.ui, inner.x + 1, y2);
    try a.frame();
    try testing.expectEqual(6, a.caret()); // the start of "second"
    // Press on "second", drag to the end of "third".
    const y3 = inner.y + l.lines[2].y + l.line_h / 2;
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = inner.x + 1, .y = y2 } });
    a.t.ui.addEvent(.{ .pointer_motion = .{ .x = inner.x + 190, .y = y3 } });
    try a.frame();
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = inner.x + 190, .y = y3 } });
    try a.frame();
    try testing.expectEqual(6, a.st().anchor);
    try testing.expectEqual(18, a.caret());
    try a.keyWith(.c, .{ .ctrl = true });
    try testing.expectEqualStrings("second\nthird", a.clip.text.items);
}

test "a selection, made, becomes the primary selection, in a read-only area too" {
    var a: Area = undefined;
    try a.init("first\nsecond");
    defer a.deinit();
    const l = try a.lines();
    const inner = innerOf(&a.f, box);
    const y2 = inner.y + l.lines[1].y + l.line_h / 2;
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = inner.x + 1, .y = inner.y + 2 } });
    a.t.ui.addEvent(.{ .pointer_motion = .{ .x = inner.x + 190, .y = y2 } });
    try a.frame();
    try testing.expectEqual(0, a.prim.sets); // still dragging
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = inner.x + 190, .y = y2 } });
    try a.frame();
    try testing.expectEqualStrings("first\nsecond", a.prim.text.items);
    try testing.expectEqual(1, a.prim.sets);
    try testing.expectEqual(0, a.clip.sets);
    a.opts.read_only = true;
    try a.keyWith(.home, .{ .ctrl = true });
    try a.keyWith(.right, .{ .shift = true });
    try testing.expectEqualStrings("f", a.prim.text.items);
}

test "a middle click pastes the primary selection where it lands, not in a read-only area" {
    var a: Area = undefined;
    try a.init("ab\ncd");
    defer a.deinit();
    try a.prim.text.appendSlice(testing.allocator, "X\nY");
    const l = try a.lines();
    const inner = innerOf(&a.f, box);
    const y2 = inner.y + l.lines[1].y + l.line_h / 2;
    a.opts.read_only = true;
    a.t.ui.addEvent(.{ .pointer_motion = .{ .x = inner.x + 1, .y = y2 } });
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = inner.x + 1, .y = y2 } });
    try a.frame();
    try testing.expectEqualStrings("ab\ncd", a.text.items);
    a.opts.read_only = false;
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = inner.x + 1, .y = y2 } });
    try a.frame();
    try testing.expectEqualStrings("ab\nX\nYcd", a.text.items); // line breaks kept
    try testing.expect(a.last.changed);
    try testing.expectEqual(0, a.clip.sets);
    // Still being read: in when the paste event comes.
    a.prim.pending = true;
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = inner.x + 1, .y = inner.y + 2 } });
    try a.frame();
    try testing.expectEqualStrings("ab\nX\nYcd", a.text.items);
    a.prim.pending = false;
    a.t.ui.addEvent(.paste);
    try a.frame();
    try testing.expectEqualStrings("X\nYab\nX\nYcd", a.text.items);
}

test "Page Down and Page Up move by the lines that fit" {
    var a: Area = undefined;
    try a.init("");
    defer a.deinit();
    for (0..30) |k| {
        if (k > 0) try a.text.append(testing.allocator, '\n');
        try a.text.append(testing.allocator, 'a' + @as(u8, @intCast(k % 26)));
    }
    try a.frame();
    const l = try a.lines();
    const fit: usize = @intFromFloat(@floor(innerOf(&a.f, box).h / l.line_h));
    try a.key(.page_down);
    try testing.expectEqual(2 * fit, a.caret()); // line `fit`: two bytes a line
    try a.key(.page_up);
    try testing.expectEqual(0, a.caret());
}

test "the caret stays in view: moving past the bottom scrolls, and the wheel scrolls too" {
    var a: Area = undefined;
    try a.init("");
    defer a.deinit();
    for (0..30) |_| try a.text.appendSlice(testing.allocator, "line\n");
    try a.frame();
    try a.keyWith(.end, .{ .ctrl = true });
    const l = try a.lines();
    const view = innerOf(&a.f, box);
    const s = a.st().scroll.y;
    const last_y: f64 = l.lines[l.lines.len - 1].y;
    try testing.expect(s > 0);
    try testing.expect(last_y >= s and last_y + l.line_h <= s + view.h + 0.5);
    // The wheel moves the view without moving the caret.
    a.t.ui.addEvent(.{ .pointer_motion = .{ .x = view.x + 5, .y = view.y + 5 } });
    a.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = -45, .steps_y = -3, .source = .wheel } });
    try a.frame();
    try testing.expect(a.st().scroll.y < s);
    try testing.expectEqual(a.text.items.len, a.caret());
}

test "Ctrl+Z undoes, Ctrl+Shift+Z and Ctrl+Y redo; typed words undo one at a time" {
    var a: Area = undefined;
    try a.init("");
    defer a.deinit();
    try a.typed("h");
    try a.typed("i");
    try a.typed(" ");
    try a.typed("there");
    try a.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("hi ", a.text.items);
    try testing.expect(a.last.changed);
    try a.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("", a.text.items);
    try a.keyWith(.z, .{ .ctrl = true, .shift = true });
    try testing.expectEqualStrings("hi ", a.text.items);
    try a.keyWith(.y, .{ .ctrl = true });
    try testing.expectEqualStrings("hi there", a.text.items);
    try testing.expectEqual(8, a.caret());
    // A move ends the word being typed: what follows undoes alone.
    try a.key(.left);
    try a.typed("x");
    try a.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("hi there", a.text.items);
}

test "read-only: selects and copies, never edits; max length; placeholder; described as multiline" {
    var a: Area = undefined;
    try a.init("fixed");
    defer a.deinit();
    a.opts.read_only = true;
    try a.typed("x");
    try a.key(.enter);
    try a.key(.backspace);
    try a.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("fixed", a.text.items);
    try a.keyWith(.a, .{ .ctrl = true });
    try a.keyWith(.c, .{ .ctrl = true });
    try testing.expectEqualStrings("fixed", a.clip.text.items);
    a.opts = .{ .max_len = 7, .placeholder = "Message" };
    try a.keyWith(.end, .{ .ctrl = true }); // the selection gone
    try a.typed("abc");
    try testing.expectEqualStrings("ab", a.text.items[a.text.items.len - 2 ..]);
    try testing.expectEqual(7, a.text.items.len);
    a.text.clearRetainingCapacity();
    try a.frame();
    for (a.f.semantics.nodes.items) |n| if (n.role == .text_input) {
        try testing.expectEqualStrings("Message", n.label);
        try testing.expect(n.state.multiline);
        try testing.expect(n.state.focused);
    };
    try testing.expect(a.f.text_area != null); // for input methods
}

test "a right-to-left line starts at the area's right edge" {
    var a: Area = undefined;
    try a.init("שלום");
    defer a.deinit();
    const l = try a.lines();
    const inner = innerOf(&a.f, box);
    try testing.expect(l.lines[0].x > 0);
    try testing.expectApproxEqAbs(inner.w, l.lines[0].x + l.lines[0].run.width, 0.5);
}

test "End on a line wrapped after a hyphen goes after it, and the caret stays on that line" {
    var a: Area = undefined;
    try a.init("xxxxxxxxxxxxxxx-yyyyyyyyyyyyyyyyyyyy");
    defer a.deinit();
    const l = try a.lines();
    try testing.expect(l.lines[0].soft);
    try testing.expectEqual('-', a.text.items[l.lines[0].end - 1]);
    try a.key(.end);
    try testing.expectEqual(l.lines[0].end, a.caret());
    const inner = innerOf(&a.f, box);
    try testing.expect(a.f.text_area.?.y < inner.y + l.line_h); // drawn on the first line
    try a.typed("z");
    try testing.expectEqualStrings("xxxxxxxxxxxxxxx-z", a.text.items[0..17]);
}

test "a paste that comes after the area turned read-only doesn't go in" {
    var a: Area = undefined;
    try a.init("ab");
    defer a.deinit();
    a.clip.pending = true;
    try a.keyWith(.v, .{ .ctrl = true });
    a.opts.read_only = true;
    a.clip.pending = false;
    try a.clip.text.appendSlice(testing.allocator, "late");
    a.t.ui.addEvent(.paste);
    try a.frame();
    try testing.expectEqualStrings("ab", a.text.items);
}

test "undoing a Backspace puts the caret back, with nothing selected" {
    var a: Area = undefined;
    try a.init("abc");
    defer a.deinit();
    try a.keyWith(.end, .{ .ctrl = true });
    try a.key(.backspace);
    try a.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("abc", a.text.items);
    try testing.expectEqual(3, a.caret());
    try testing.expectEqual(3, a.st().anchor);
}

test "Ctrl+A shows the caret at the text's end" {
    var a: Area = undefined;
    try a.init("");
    defer a.deinit();
    for (0..30) |_| try a.text.appendSlice(testing.allocator, "line\n");
    try a.frame();
    try a.keyWith(.a, .{ .ctrl = true });
    try testing.expect(a.st().scroll.y > 0);
}

test "the wheel scrolls while an input method composes" {
    var a: Area = undefined;
    try a.init("");
    defer a.deinit();
    for (0..30) |_| try a.text.appendSlice(testing.allocator, "line\n");
    try a.frame();
    a.t.ui.addEvent(.{ .preedit = .init("ka", null) });
    try a.frame();
    const view = innerOf(&a.f, box);
    a.t.ui.addEvent(.{ .pointer_motion = .{ .x = view.x + 5, .y = view.y + 5 } });
    a.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 45, .steps_y = 3, .source = .wheel } });
    try a.frame();
    try testing.expect(a.st().scroll.y > 0);
}

test "an edit that runs out of memory leaves the text and its history as they were" {
    var a: Area = undefined;
    try a.init("ab");
    defer a.deinit();
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    a.text.clearAndFree(testing.allocator);
    try a.text.ensureTotalCapacityPrecise(testing.allocator, 2);
    a.text.appendSliceAssumeCapacity("ab");
    var ed: Editor = .{ .f = &a.f, .gpa = failing.allocator(), .text = &a.text, .st = a.st(), .opts = .{ .history = &a.history }, .width = 100, .view_h = 100 };
    try testing.expectError(error.OutOfMemory, ed.insert("cdefgh"));
    try testing.expectEqualStrings("ab", a.text.items);
    try testing.expectEqual(0, a.history.edits.items.len);
}

test "CRLF ends a paragraph as LF does: no empty line between" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    const l = try layout(&f, "A\r\nB", 1000);
    try testing.expectEqual(2, l.lines.len);
    try testing.expectEqual(1, l.lines[0].end);
    try testing.expectEqual(3, l.lines[1].start);
    try f.end();
}

test "line metrics count the faces used, by their whole id" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    const faces = [_]Face{ .{ .font = &sans, .id = 0 }, .{ .font = &mono, .id = 64 } };
    const m = metricsOf(&faces, &.{0}, 20);
    const own = measure.lineMetrics(&sans, 20);
    try testing.expectEqual(own.ascent, m.ascent);
    try testing.expectEqual(own.descent, m.descent);
    try testing.expect(measure.lineMetrics(&mono, 20).ascent != own.ascent or measure.lineMetrics(&mono, 20).descent != own.descent);
}

test "#499: a clipboard paste and a middle-click paste read at once each go in when their own read is" {
    for ([_]bool{ true, false }) |clip_first| {
        var a: Area = undefined;
        try a.init("");
        defer a.deinit();
        try a.clip.text.appendSlice(testing.allocator, "C");
        try a.prim.text.appendSlice(testing.allocator, "P");
        a.clip.pending = true;
        a.prim.pending = true;
        try a.keyWith(.v, .{ .ctrl = true });
        a.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = box.x + 2, .y = box.y + 2 } });
        try a.frame();
        if (clip_first) a.clip.pending = false else a.prim.pending = false;
        a.t.ui.addEvent(.paste);
        try a.frame();
        try testing.expectEqualStrings(if (clip_first) "C" else "P", a.text.items);
        a.clip.pending = false;
        a.prim.pending = false;
        a.t.ui.addEvent(.paste);
        try a.frame();
        try testing.expectEqual(2, a.text.items.len);
    }
}
