// SPDX-License-Identifier: MIT

//! Rich label: wrapped text with spans in their own style and color,
//! links, and text the user can select and copy. Help text, an about
//! box, a message with a link in it.
//!
//!     const r = try zui.widgets.richLabel(f, @src(), rect, "Read the manual.", &.{
//!         .{ .start = 9, .end = 15, .link = "https://example.org/manual" },
//!     }, .{ .selectable = true });
//!     for (r.activated) |k| _ = try f.openUri(spans[k].link.?);
//!
//! The text wraps between words to the rectangle's width (text/wrap.zig,
//! UAX #14), lines from the top, each in its paragraph's direction; what
//! doesn't fit is clipped. Spans (`Span`) give byte ranges a style
//! (bold, italic: `Frame.textRunStyled`), a color, or a link.
//!
//! Links are drawn in the accent, underlined, as GTK's. Each is its own
//! Tab stop and its own node (role `link`, named by its text) under the
//! label's node, as GTK 4's `GtkLabel` gives each of its links an
//! accessible of their own. A link split over two lines is one link with
//! two parts: both take clicks, both are outlined when it has focus. A
//! click (press and release on it, without moving past
//! `drag.threshold`) or Enter follows it; the pointer over it is a hand.
//! Following is the app's: `Result.activated` lists the links followed
//! this frame (a span's index; several in one frame, in order), and the
//! app opens them (`Frame.openUri`, which takes only http, https, mailto
//! and file links) or does what it likes with them (a link to a page of
//! its own, a "more…" that expands). zui doesn't open them itself: a
//! link's target is often not a URI at all, and a widget that opened
//! things behind the app's back couldn't be stopped or tested; GTK's
//! `activate-link` signal is the same choice, with a default.
//!
//! `selectable` text is selected as a field's: a drag (from on a link
//! too: past the threshold it selects and doesn't follow), a double click
//! for a word, a triple for all, Shift+click to extend; focused, Ctrl+A
//! for all, Shift+arrows, Ctrl+C to copy. A selection made becomes the
//! primary selection, as fields'. Ctrl+C on a focused link with nothing
//! selected copies its target (GTK's). The label's node carries the
//! selection (`Node.caret`), so screen readers read it through AT-SPI
//! Text as a field's.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/link/ (links: Enter
//! follows); GTK 4's gtklabel.c (links in labels, selectable labels).
// ponytail: no Hyperlink/Hypertext interfaces over AT-SPI (a link's
// target isn't exposed, its node and action are); no visited state; no
// link context menu (Open, Copy link). Up/Down, and Home/End by line,
// don't move a selectable label's selection: Shift+Home/End go to the
// text's ends. Add with the text area's line moves if asked.
// ponytail: a selectable label's selection moving sends no AT-SPI
// TextSelectionChanged (atspi/events.zig sends them for fields); a
// reader asking finds it. Send them for labels with a caret if asked.
// ponytail: a link node's bounds are its first part's (a screen reader's
// click lands on the link); a union of parts would cover text between.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Color = @import("../render/color.zig").Color;
const Event = @import("../platform/event.zig").Event;
const layout = @import("../core/layout.zig");
const drag = @import("../core/drag.zig");
const measure = @import("../text/measure.zig");
const text_run = @import("../text/run.zig");
const bidi = @import("../text/bidi.zig");
const hit = @import("../text/hit.zig");
const label = @import("label.zig");
const common = @import("common.zig");
const edit = @import("edit.zig");

/// Bytes `start..end` of a rich label's text, drawn their own way.
/// Spans are sorted and don't overlap: one starting before the last
/// one's end, empty, or past the text is dropped; ends are cut to the
/// text and moved back to a character's start.
pub const Span = struct {
    start: u32,
    end: u32,
    /// Bold, italic, or both (made up where the font has no such face).
    style: measure.Style = .{},
    /// Null for the text's color, or a link's: the accent.
    color: ?Color = null,
    /// Makes the span a link going here: a URI, or any name the app
    /// knows. zui doesn't open it (see `Result.activated`); Ctrl+C on the
    /// focused link copies it.
    link: ?[]const u8 = null,
};

/// How a rich label is built.
pub const Options = struct {
    /// Overrides for the theme's tokens (`Ui.Style`).
    style: Ui.Style = .{},
    /// Tells apart rich labels built by the same call (in a loop).
    key: u64 = 0,
    /// Text size in logical pixels; null for the theme's body size.
    size: ?f32 = null,
    /// The user can select the text and copy it.
    selectable: bool = false,
    /// Drawn and described, links and all, but takes no clicks, keys
    /// or focus: inside something sliding in or out (an info bar).
    inert: bool = false,
    /// #1046: the whole label a heading of this level (1 to 6), its
    /// links still links under it: a Markdown heading. Null: a label.
    heading: ?u8 = null,
};

/// What happened to a rich label this frame.
pub const Result = struct {
    /// The links followed this frame (click or Enter), as indexes into
    /// the spans given, in the order they were; empty for none. Valid
    /// until the frame ends.
    activated: []const usize = &.{},
    /// The label's id (`Frame.focus`); a link's is `linkId(id, k)`.
    id: Id = .none,
};

const State = struct {
    /// The selection: the end that moves, and the one that stays, in
    /// bytes.
    caret: usize = 0,
    anchor: usize = 0,
    /// Pressed on the text and held: moves past the threshold select.
    dragging: bool = false,
    /// The press moved past `drag.threshold`.
    moved: bool = false,
    /// The link (a span's index) a press went down on: followed if let
    /// go on it without moving.
    armed: ?usize = null,
    press_at: [2]f32 = .{ 0, 0 },
    /// Presses in a row (1 to 3: caret, word, all), when the last came
    /// (ms) and where; as the text field's.
    clicks: u8 = 0,
    click_time: u32 = 0,
    click_at: [2]f32 = .{ 0, 0 },
    /// The selection last made the primary selection.
    primary: u64 = 0,
};

/// Two presses at most this far apart (logical pixels) can be a double
/// click: the text field's.
const click_slop = 3;

/// The id of the link of span `k` of the label `label_id`: give it to
/// `Frame.focus` to put the keyboard on a link.
pub fn linkId(label_id: Id, k: usize) Id {
    return .of(label_id, @src(), k);
}

/// A span as drawn: in bounds, on character starts.
const Clean = struct { start: usize, end: usize, span: Span, index: usize };

/// One laid out line: `text[start..end]` (what shows, no trailing spaces
/// or newline), `x` from the rect's left, `top` from its top.
const Line = struct { start: usize, end: usize, x: f32, top: f32, run: *const text_run.Run };

/// A piece of a link on one line (pixels).
const Part = struct { link: usize, rect: Rect };

const Laid = struct {
    lines: []const Line,
    line_h: f32,
    /// The baseline from a line's top.
    baseline: f32,
    parts: []const Part,

    /// The byte nearest the point (`x`, `y`), pixels in the window.
    fn pointed(l: Laid, rect: Rect, text: []const u8, x: f32, y: f32) usize {
        const n: f32 = @floatFromInt(l.lines.len);
        const k: usize = @intFromFloat(std.math.clamp(@floor((y - rect.y) / l.line_h), 0, n - 1));
        const ln = l.lines[k];
        return ln.start + hit.hit(ln.run, text[ln.start..ln.end], x - rect.x - ln.x).at;
    }

    /// The link (a span's index) with a part under (`x`, `y`).
    fn linkAt(l: Laid, x: f32, y: f32) ?usize {
        for (l.parts) |p| if (inside(p.rect, x, y)) return p.link;
        return null;
    }
};

fn inside(r: Rect, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}

/// Draws `text` with `spans` wrapped into `rect` (pixels), takes its
/// clicks and keys, and describes it (a `label` node, its links `link`
/// nodes under it). `spans` (see `Span`) and `text` are borrowed for the
/// call. Draws nothing but the nodes in a frame without fonts.
pub fn richLabel(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, spans: []const Span, opts: Options) !Result {
    try f.pushStyle(opts.style);
    defer f.pop();
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    st.caret = edit.boundary(text, st.caret);
    st.anchor = edit.boundary(text, st.anchor);
    const clean = try cleaned(f.arena, text, spans);
    var links: std.ArrayList(Clean) = .empty;
    for (clean) |c| if (c.span.link != null) try links.append(f.arena, c);
    const size = (opts.size orelse f.theme.text_sizes.body) * f.scale;
    const laid: ?Laid = if (f.faces.len == 0) null else try lay(f, rect, text, clean, size, f.theme.line_height);

    // Regions: the text (when selectable), then each link's parts over
    // it. A part outside the rect is clipped away: it takes nothing, and
    // a link with no part showing is no Tab stop.
    const i: @import("../core/input.zig").Interaction = if (opts.selectable and !opts.inert) try f.interact(id, rect, .{ .click = true, .focus = true }) else .{};
    var any_focused = i.focused;
    var link_hovered = false;
    for (links.items) |c| {
        const lid = linkId(id, c.index);
        if (laid) |l| if (!opts.inert) for (l.parts) |p| if (p.link == c.index) {
            const r = intersect(p.rect, rect) orelse continue;
            _ = try f.interact(lid, r, .{ .click = true, .focus = true });
        };
        const li = f.interaction(lid);
        any_focused = any_focused or li.focused;
        link_hovered = link_hovered or li.hovered;
    }

    var activated: std.ArrayList(usize) = .empty;
    if (laid) |l| for (f.events, 0..) |e, n| switch (e) {
        .pointer_button => |b| if (b.button == .left) {
            // In the space the label is laid out in (review of #997).
            const pt = local(f, b.x, b.y);
            if (!b.pressed) {
                if (st.armed) |k| if (!st.moved) for (l.parts) |p| {
                    if (p.link == k and inside(p.rect, pt.x, pt.y)) {
                        try activated.append(f.arena, k);
                        break;
                    }
                };
                st.armed = null;
                st.dragging = false;
                continue;
            }
            if (!pressedOn(f, n, id, links.items, i)) continue;
            st.press_at = .{ pt.x, pt.y };
            st.moved = false;
            const link = l.linkAt(pt.x, pt.y);
            if (opts.selectable) {
                const near = click_slop * f.scale;
                const again = st.clicks > 0 and b.time != 0 and b.time -% st.click_time <= common.doubleClickMs(f) and
                    @abs(pt.x - st.click_at[0]) <= near and @abs(pt.y - st.click_at[1]) <= near;
                st.clicks = if (again) st.clicks % 3 + 1 else 1;
                st.click_time = b.time;
                st.click_at = .{ pt.x, pt.y };
                const at = l.pointed(rect, text, pt.x, pt.y);
                // ponytail: a drag after a double or triple click keeps
                // the selection (GTK grows it by words), as the field's.
                st.dragging = st.clicks == 1;
                switch (st.clicks) {
                    1 => {
                        st.caret = at;
                        if (!b.mods.shift) st.anchor = at;
                    },
                    2 => {
                        const w = edit.wordAround(text, at);
                        st.anchor = w[0];
                        st.caret = w[1];
                    },
                    else => {
                        st.anchor = 0;
                        st.caret = text.len;
                    },
                }
            }
            // Shift+click extends; a double click selects: neither follows.
            st.armed = if (b.mods.shift or st.clicks > 1) null else link;
        },
        .pointer_motion => |m| if (st.armed != null or st.dragging) {
            const mp = local(f, m.x, m.y);
            const reach = drag.threshold * f.scale;
            if (@abs(mp.x - st.press_at[0]) >= reach or @abs(mp.y - st.press_at[1]) >= reach) {
                st.moved = true;
                st.armed = null;
            }
            if (st.dragging and st.moved) st.caret = l.pointed(rect, text, mp.x, mp.y);
        },
        .pointer_leave => {
            st.dragging = false;
            st.armed = null;
        },
        .key => |k| if (k.pressed) {
            const to = keyTarget(f, n, id, links.items, opts.selectable) orelse continue;
            try keyed(f, st, k, text, to, links.items, opts.selectable, &activated);
        },
        else => {},
    };
    if (!anyActive(f, id, links.items)) st.dragging = false;
    if (opts.selectable and any_focused and !st.dragging) {
        const lo = @min(st.caret, st.anchor);
        try common.offerPrimary(f, &st.primary, text[lo..@max(st.caret, st.anchor)], lo);
    }

    // The pointer: a hand over a link, an I-beam over text to select.
    if (link_hovered and !(st.dragging and st.moved)) {
        f.cursor = .pointer;
    } else if (opts.selectable and (i.hovered or i.active or st.dragging)) {
        f.cursor = .text;
    }

    try f.beginNode(.{
        .id = if (opts.selectable) id else .none,
        .role = if (opts.heading != null) .heading else .label,
        .level = opts.heading orelse 0,
        .label = text,
        .bounds = rect,
        .caret = if (opts.selectable) .of(st.caret, st.anchor, text.len) else null,
    });
    for (links.items) |c| {
        var bounds = rect;
        if (laid) |l| for (l.parts) |p| if (p.link == c.index) {
            bounds = p.rect;
            break;
        };
        try f.describe(.{ .id = linkId(id, c.index), .role = .link, .label = text[c.start..c.end], .bounds = bounds });
    }
    f.endNode();

    if (laid) |l| try draw(f, id, rect, text, clean, l, st, any_focused, i.focused);
    return .{ .activated = activated.items, .id = id };
}

/// Whether press `n` landed on the label or one of its links. In a
/// frame built by hand, without targets: whether one of them is pressed.
fn pressedOn(f: *const Ui.Frame, n: usize, id: Id, links: []const Clean, i: @import("../core/input.zig").Interaction) bool {
    if (f.targets.len != f.events.len) {
        if (i.pressed) return true;
        for (links) |c| if (f.interaction(linkId(id, c.index)).pressed) return true;
        return false;
    }
    const t = f.targets[n];
    if (t == .none) return false;
    if (t == id) return true;
    for (links) |c| if (t == linkId(id, c.index)) return true;
    return false;
}

/// Whether the label's or one of its links' press is held.
fn anyActive(f: *const Ui.Frame, id: Id, links: []const Clean) bool {
    for (links) |c| if (f.interaction(linkId(id, c.index)).active) return true;
    return f.interaction(id).active;
}

/// Who key event `n` went to: the label (null link) or one of its
/// links; null when it went elsewhere.
const KeyTarget = struct { link: ?usize };

fn keyTarget(f: *const Ui.Frame, n: usize, id: Id, links: []const Clean, selectable: bool) ?KeyTarget {
    const hand = f.targets.len != f.events.len;
    const t = if (hand) (if (f.input) |in| in.focused else Id.none) else f.targets[n];
    if (t == .none) return null;
    if (selectable and t == id) return .{ .link = null };
    for (links) |c| if (t == linkId(id, c.index)) return .{ .link = c.index };
    return null;
}

/// A key sent to the label or one of its links.
fn keyed(f: *Ui.Frame, st: *State, k: Event.Key, text: []const u8, to: KeyTarget, links: []const Clean, selectable: bool, activated: *std.ArrayList(usize)) error{OutOfMemory}!void {
    const m = k.mods;
    if (m.alt or m.super) return;
    const lo = @min(st.caret, st.anchor);
    const hi = @max(st.caret, st.anchor);
    switch (k.sym) {
        .enter => if (!m.ctrl and !k.repeat) if (to.link) |l| try activated.append(f.arena, l),
        .c => if (m.ctrl) {
            if (lo < hi) {
                _ = try f.copy(text[lo..hi]);
            } else if (to.link) |l| for (links) |c| if (c.index == l) {
                _ = try f.copy(c.span.link.?);
            };
        },
        .a => if (m.ctrl and selectable) {
            st.anchor = 0;
            st.caret = text.len;
        },
        .left, .right => if (selectable) {
            const left = k.sym == .left;
            if (lo < hi and !m.shift) {
                st.caret = if (left) lo else hi;
            } else {
                st.caret = if (left)
                    (if (m.ctrl) edit.wordLeft(text, st.caret) else edit.prevCluster(text, st.caret))
                else
                    (if (m.ctrl) edit.wordRight(text, st.caret) else edit.nextCluster(text, st.caret));
            }
            if (!m.shift) st.anchor = st.caret;
        },
        .home, .end => if (selectable) {
            st.caret = if (k.sym == .home) 0 else text.len;
            if (!m.shift) st.anchor = st.caret;
        },
        else => {},
    }
}

/// `spans` made safe to draw (see `Span`).
fn cleaned(arena: std.mem.Allocator, text: []const u8, spans: []const Span) error{OutOfMemory}![]const Clean {
    var out: std.ArrayList(Clean) = .empty;
    var last: usize = 0;
    for (spans, 0..) |s, k| {
        const start = edit.boundary(text, s.start);
        const end = edit.boundary(text, s.end);
        if (start >= end or start < last) continue;
        try out.append(arena, .{ .start = start, .end = end, .span = s, .index = k });
        last = end;
    }
    return out.items;
}

/// The spans within `text[from..to]`, from 0 there, for shaping and
/// drawing: each in its color (`plain` when it has none and isn't a
/// link, `link` when it is), and bytes `sel_lo..sel_hi` in `plain`.
fn ranges(arena: std.mem.Allocator, clean: []const Clean, from: usize, to: usize, plain: Color, link: Color, sel_lo: usize, sel_hi: usize) error{OutOfMemory}![]const text_run.Colored {
    var out: std.ArrayList(text_run.Colored) = .empty;
    for (clean) |c| {
        const s = @max(c.start, from);
        const e = @min(c.end, to);
        if (s >= e) continue;
        const color = c.span.color orelse if (c.span.link != null) link else plain;
        // Cut where the selection starts and ends: selected, it is text
        // on the selection.
        const cuts = [_]usize{ s, std.math.clamp(sel_lo, s, e), std.math.clamp(sel_hi, s, e), e };
        for (0..3) |p| if (cuts[p] < cuts[p + 1]) try out.append(arena, .{
            .start = @intCast(cuts[p] - from),
            .end = @intCast(cuts[p + 1] - from),
            .color = if (p == 1) plain else color,
            .style = c.span.style,
        });
    }
    return out.items;
}

/// The text's lines in `rect`, and where its links are.
/// `line_height`: the style's multiplier (`Theme.line_height`).
fn lay(f: *Ui.Frame, rect: Rect, text: []const u8, clean: []const Clean, size: f32, line_height: ?f32) error{OutOfMemory}!Laid {
    const black: Color = .hex(0);
    const whole = try f.textRunStyled(f.faces, text, size, null, try ranges(f.arena, clean, 0, text.len, black, black, 0, 0));
    const wrapped = try f.wrapped(whole, rect.w);
    const m = measure.withLineHeight(measure.lineMetricsFor(f.faces, text, size), size, line_height);
    const line_h = @max(1, @ceil(m.height));
    var lines: std.ArrayList(Line) = .empty;
    var parts: std.ArrayList(Part) = .empty;
    for (wrapped, 0..) |w, k| {
        const shown = std.mem.trimEnd(u8, text[w.start..w.end], " \t\r\n");
        const end = w.start + shown.len;
        const para = if (std.mem.lastIndexOfScalar(u8, text[0..w.start], '\n')) |nl| nl + 1 else 0;
        const dir = bidi.paragraphDirection(text[para..]);
        const r = try f.textRunStyled(f.faces, shown, size, dir, try ranges(f.arena, clean, w.start, end, black, black, 0, 0));
        const ln: Line = .{
            .start = w.start,
            .end = end,
            .x = if (dir == .rtl) rect.w - r.width else 0,
            .top = line_h * @as(f32, @floatFromInt(k)),
            .run = r,
        };
        try lines.append(f.arena, ln);
        for (clean) |c| if (c.span.link != null and c.start < end and c.end > w.start) {
            const a = @max(c.start, w.start) - w.start;
            const b = @min(c.end, end) - w.start;
            for (try hit.selection(f.arena, r, shown, a, b)) |sp| try parts.append(f.arena, .{
                .link = c.index,
                .rect = .{ .x = rect.x + ln.x + sp.x0, .y = rect.y + ln.top, .w = sp.x1 - sp.x0, .h = line_h },
            });
        };
    }
    return .{
        .lines = lines.items,
        .line_h = line_h,
        .baseline = @round((line_h - m.ascent - m.descent) / 2 + m.ascent),
        .parts = parts.items,
    };
}

/// An event's point in the space the label is laid out in (review of
/// #997: a transform around it).
fn local(f: *const Ui.Frame, x: f32, y: f32) Event.Point {
    return f.layoutPoint(.{ .x = x, .y = y }) orelse .{ .x = x, .y = y };
}

fn intersect(a: Rect, b: Rect) ?Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// Selection, text, links' underlines and the focused link's outline.
fn draw(f: *Ui.Frame, id: Id, rect: Rect, text: []const u8, clean: []const Clean, l: Laid, st: *const State, focused: bool, label_focused: bool) error{OutOfMemory}!void {
    const c = f.theme.colors;
    const total = l.line_h * @as(f32, @floatFromInt(l.lines.len));
    const clip = total > rect.h;
    if (clip) try f.draw(.{ .push_clip = rect });
    const lo = @min(st.caret, st.anchor);
    const hi = @max(st.caret, st.anchor);
    const sel_color = if (focused) c.selection else c.selection_unfocused;
    // The selection's rects, for the underlines over them.
    var selected: std.ArrayList(Rect) = .empty;
    for (l.lines) |ln| {
        const top = rect.y + ln.top;
        const shown = text[ln.start..ln.end];
        if (lo < hi and lo < ln.end and hi > ln.start) {
            const a = @max(lo, ln.start) - ln.start;
            const b = @min(hi, ln.end) - ln.start;
            for (try hit.selection(f.arena, ln.run, shown, a, b)) |sp| {
                const r: Rect = .{ .x = rect.x + ln.x + sp.x0, .y = top, .w = sp.x1 - sp.x0, .h = l.line_h };
                try selected.append(f.arena, r);
                try f.draw(.{ .rect = .{ .bounds = r, .color = sel_color } });
            }
        }
        const colored = try ranges(f.arena, clean, ln.start, ln.end, c.text, c.accent, lo, hi);
        try text_run.drawColored(&f.list, f.arena, ln.run, rect.x + ln.x, top + l.baseline, c.text, colored, -std.math.inf(f32), std.math.inf(f32));
    }
    // Underlines: a line under each part, in the link's color.
    const edge = @max(1, @round(f.scale));
    for (l.parts) |p| {
        const span = for (clean) |s| {
            if (s.index == p.link) break s.span;
        } else continue;
        const y = p.rect.y + l.baseline + @round(2 * f.scale) - edge / 2;
        try f.draw(.{ .line = .{ .from = .{ .x = p.rect.x, .y = y }, .to = .{ .x = p.rect.x + p.rect.w, .y = y }, .width = edge, .color = span.color orelse c.accent } });
        // Selected, it is the text's color, as the glyphs over it.
        for (selected.items) |q| if (intersect(p.rect, q)) |o| {
            try f.draw(.{ .line = .{ .from = .{ .x = o.x, .y = y }, .to = .{ .x = o.x + o.w, .y = y }, .width = edge, .color = c.text } });
        };
    }
    if (clip) try f.draw(.pop_clip);
    // The focused link outlined, every part of it; the label itself when
    // the keyboard brought focus to it (a click shows its selection).
    for (clean) |s| if (s.span.link != null and f.interaction(linkId(id, s.index)).focused) {
        for (l.parts) |p| if (p.link == s.index) try common.focusRing(f, p.rect, f.theme.radii.sm * f.scale);
    };
    if (label_focused and f.input != null and f.input.?.focus_by_key) try common.focusRing(f, rect, f.theme.radii.sm * f.scale);
}

/// A rich label's size for layout: its widths (whole pixels: its widest
/// line unwrapped, its longest word), and its height at a width, the
/// text wrapped with its spans' styles. Valid for the frame.
// ponytail: the widths are the plain text's (`label.content`): a real
// bold face wider than the regular may wrap a line the widths said fits;
// the height at that width counts it, so nothing is cut.
pub fn content(f: *Ui.Frame, text: []const u8, spans: []const Span, opts: Options) error{OutOfMemory}!layout.Content {
    var c = try label.content(f, text, .{ .size = opts.size, .wrap = true });
    const m = try f.arena.create(Measured);
    m.* = .{ .f = f, .text = text, .spans = try cleaned(f.arena, text, spans), .size = (opts.size orelse f.theme.text_sizes.body) * f.scale, .line_height = f.theme.line_height };
    c.ctx = m;
    c.height = Measured.height;
    return c;
}

const Measured = struct {
    f: *Ui.Frame,
    text: []const u8,
    spans: []const Clean,
    size: f32,
    /// The style's at `content`: a scope ended before layout asks.
    line_height: ?f32,

    fn height(ctx: *const anyopaque, width: f32) f32 {
        const m: *const Measured = @ptrCast(@alignCast(ctx));
        if (m.f.faces.len == 0) return 0;
        const line_h = @ceil(measure.withLineHeight(measure.lineMetricsFor(m.f.faces, m.text, m.size), m.size, m.line_height).height);
        // ponytail: out of memory measures as one line, as `label`'s:
        // layout callbacks can't fail, and the frame's arena is out.
        const lines = lay(m.f, .{ .x = 0, .y = 0, .w = width, .h = 0 }, m.text, m.spans, m.size, m.line_height) catch return line_h;
        return line_h * @as(f32, @floatFromInt(lines.lines.len));
    }
};

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Key = @import("../platform/key.zig").Key;
const Mods = @import("../platform/key.zig").Mods;

const here = struct {
    fn src() std.builtin.SourceLocation {
        return @src();
    }
}.src(); // the label's call site, for its ID

/// "user manual" (a link, bytes 8..19) wraps: "See the user" on the
/// first line, "manual here." on the second, "Or ask us." on the third;
/// "us" (bytes 33..35) is the second link.
const sample = "See the user manual here. Or ask us.";
const sample_spans = [_]Span{
    .{ .start = 4, .end = 7, .style = .{ .bold = true } },
    .{ .start = 8, .end = 19, .link = "https://example.org/manual" },
    .{ .start = 33, .end = 35, .link = "mailto:help@example.org" },
};

/// A rich label in a test Ui, with a clipboard and a primary selection.
const Rich = struct {
    t: t_ui.TestUi = undefined,
    clip: t_ui.FakeClipboard = .{},
    prim: t_ui.FakeClipboard = .{},
    f: Ui.Frame = undefined,
    text: []const u8 = sample,
    spans: []const Span = &sample_spans,
    opts: Options = .{},
    rect: Rect = undefined,
    last: Result = .{},
    /// The label built moved this far right (a transform).
    moved_by: ?f32 = null,

    fn init(r: *Rich, opts: Options) !void {
        r.* = .{ .opts = opts };
        try r.t.init();
        const w = measure.width(&r.t.faces, "See the user", 14) + 4;
        r.rect = .{ .x = 10, .y = 10, .w = w, .h = 200 };
        try r.frame();
    }

    fn deinit(r: *Rich) void {
        r.clip.deinit();
        r.prim.deinit();
        r.t.deinit();
    }

    fn frame(r: *Rich) !void {
        r.f = try r.t.frame(400, 300, 1);
        r.f.clipboard = r.clip.clipboard();
        r.f.primary = r.prim.clipboard();
        if (r.moved_by) |d| try r.f.pushTransform(.translation(d, 0));
        r.last = try richLabel(&r.f, here, r.rect, r.text, r.spans, r.opts);
        if (r.moved_by != null) try r.f.popTransform();
    }

    fn lineH(r: *const Rich) f32 {
        return @ceil(measure.withLineHeight(measure.lineMetricsFor(&r.t.faces, r.text, 14), 14, r.t.ui.theme.line_height).height);
    }

    /// The middle of line `k` (from 0), in y.
    fn lineY(r: *const Rich, k: f32) f32 {
        return r.rect.y + (k + 0.5) * r.lineH();
    }

    /// The x of byte `i` of line text `line` (from the rect's left).
    fn xIn(r: *const Rich, line: []const u8, i: usize) f32 {
        return r.rect.x + measure.width(&r.t.faces, line[0..i], 14);
    }

    fn press(r: *Rich, x: f32, y: f32, time: u32, mods: Mods) void {
        r.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
        r.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y, .time = time, .mods = mods } });
    }

    fn release(r: *Rich, x: f32, y: f32, time: u32) void {
        r.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
        r.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y, .time = time } });
    }

    fn click(r: *Rich, x: f32, y: f32, time: u32, mods: Mods) void {
        r.press(x, y, time, mods);
        r.release(x, y, time + 30);
    }

    fn sel(r: *Rich) []const u8 {
        const st = r.f.state(State, r.last.id) catch unreachable;
        return r.text[@min(st.caret, st.anchor)..@max(st.caret, st.anchor)];
    }

    fn node(r: *const Rich, role: @import("../core/semantics.zig").Role, nth: usize) ?@import("../core/semantics.zig").Node {
        var k: usize = 0;
        for (r.f.semantics.nodes.items) |n| if (n.role == role) {
            if (k == nth) return n;
            k += 1;
        };
        return null;
    }

    fn activated(r: *const Rich) []const usize {
        return r.last.activated;
    }
};

test "spans draw in their style and color, wrapped to the width; links in the accent, underlined" {
    var r: Rich = undefined;
    try r.init(.{});
    defer r.deinit();
    var accent: usize = 0;
    var ys: [4]f32 = undefined;
    var lines: usize = 0;
    var synthetic_bold: usize = 0;
    for (r.f.list.commands.items) |c| if (c == .glyph) {
        if (std.meta.eql(c.glyph.color, r.f.theme.colors.accent)) accent += 1;
        if (c.glyph.synthetic.bold) synthetic_bold += 1;
        if (lines == 0 or ys[lines - 1] != c.glyph.y) {
            ys[lines] = c.glyph.y;
            lines += 1;
        }
        try testing.expect(c.glyph.x < r.rect.x + r.rect.w);
    };
    try testing.expectEqual(10 + 2, accent); // "usermanual", "us"
    try testing.expectEqual(3, synthetic_bold); // "the": the test font has no bold
    try testing.expectEqual(3, lines);
    // Each link part underlined in the accent: three parts.
    var underlines: usize = 0;
    for (r.f.list.commands.items) |c| if (c == .line and std.meta.eql(c.line.color, r.f.theme.colors.accent)) {
        underlines += 1;
    };
    try testing.expectEqual(3, underlines);
}

test "#425: an inert label draws and describes its links, but a click doesn't follow one and Tab doesn't reach it" {
    var r: Rich = undefined;
    try r.init(.{ .inert = true });
    defer r.deinit();
    try testing.expectEqual(.link, r.node(.link, 0).?.role);
    r.click(r.xIn("See the user", 10), r.lineY(0), 100, .{});
    try r.frame();
    try testing.expectEqual(0, r.activated().len);
    t_ui.key(&r.t.ui, .tab);
    try r.frame();
    try testing.expect(!r.node(.link, 0).?.state.focused);
    t_ui.key(&r.t.ui, .enter);
    try r.frame();
    try testing.expectEqual(0, r.activated().len);
}

test "the label is a label node with its text; each link a link node under it, named by its text" {
    var r: Rich = undefined;
    try r.init(.{});
    defer r.deinit();
    const n = r.f.semantics.nodes.items;
    try testing.expectEqual(3, n.len);
    try testing.expectEqual(.label, n[0].role);
    try testing.expectEqualStrings(sample, n[0].label);
    try testing.expectEqual(r.rect, n[0].bounds);
    try testing.expectEqual(.link, n[1].role);
    try testing.expectEqualStrings("user manual", n[1].label);
    try testing.expectEqual(0, n[1].parent);
    try testing.expectEqualStrings("us", n[2].label);
    try testing.expectEqual(0, n[2].parent);
    // The first part's box: on the first line, from "user".
    try testing.expectApproxEqAbs(r.xIn("See the user", 8), n[1].bounds.x, 0.5);
    try testing.expectEqual(r.rect.y, n[1].bounds.y);
}

test "each link is a Tab stop; Enter activates the focused one; the result says which" {
    var r: Rich = undefined;
    try r.init(.{});
    defer r.deinit();
    t_ui.key(&r.t.ui, .tab);
    try r.frame();
    try testing.expect(r.node(.link, 0).?.state.focused);
    t_ui.key(&r.t.ui, .enter);
    try r.frame();
    try testing.expectEqualSlices(usize, &.{1}, r.activated());
    try r.frame();
    try testing.expectEqual(0, r.activated().len);
    t_ui.key(&r.t.ui, .tab);
    try r.frame();
    try testing.expect(r.node(.link, 1).?.state.focused);
    t_ui.key(&r.t.ui, .tab); // past the last: around to the first
    try r.frame();
    try testing.expect(r.node(.link, 0).?.state.focused);
    // Space doesn't follow a link (Enter does, as in browsers and GTK).
    t_ui.key(&r.t.ui, .space);
    try r.frame();
    try testing.expectEqual(0, r.activated().len);
}

test "#499: two links activated in one frame both come back, in order" {
    var r: Rich = undefined;
    try r.init(.{});
    defer r.deinit();
    t_ui.key(&r.t.ui, .tab);
    t_ui.key(&r.t.ui, .enter);
    t_ui.key(&r.t.ui, .tab);
    t_ui.key(&r.t.ui, .enter);
    try r.frame();
    try testing.expectEqualSlices(usize, &.{ 1, 2 }, r.activated());
    // A click on one and Enter on the other too.
    r.click(r.rect.x + 2, r.lineY(1), 1000, .{}); // "manual": focuses link 1
    t_ui.key(&r.t.ui, .tab);
    t_ui.key(&r.t.ui, .enter);
    try r.frame();
    try testing.expectEqualSlices(usize, &.{ 1, 2 }, r.activated());
}

test "a link split over two lines: both parts take clicks and both are outlined when focused" {
    var r: Rich = undefined;
    try r.init(.{});
    defer r.deinit();
    r.click(r.xIn("See the user", 9), r.lineY(0), 1000, .{}); // "user"
    try r.frame();
    try testing.expectEqualSlices(usize, &.{1}, r.activated());
    r.click(r.rect.x + 2, r.lineY(1), 3000, .{}); // "manual"
    try r.frame();
    try testing.expectEqualSlices(usize, &.{1}, r.activated());
    try testing.expect(r.node(.link, 0).?.state.focused);
    try testing.expect(!t_ui.ringed(&r.f, null)); // clicked: no ring (#960)
    t_ui.key(&r.t.ui, .escape); // the keyboard in use: rings show
    try r.frame();
    try testing.expect(r.node(.link, 0).?.state.focused);
    var rings: usize = 0;
    for (r.f.list.commands.items) |c| if (c == .border and std.meta.eql(c.border.color, r.f.theme.colors.accent)) {
        rings += 1;
    };
    try testing.expectEqual(2, rings);
    // Plain text isn't a link.
    r.click(r.xIn("See the user", 1), r.lineY(0), 5000, .{});
    try r.frame();
    try testing.expectEqual(0, r.activated().len);
}

test "#959: at a style's line height, lines a line height apart on whole pixels, clicks hit the line under them, a focused link outlined in its line box; content follows" {
    for ([_]f32{ 1, 1.5, 2 }) |mult| {
        var r: Rich = undefined;
        try r.init(.{});
        defer r.deinit();
        r.t.ui.theme.line_height = mult;
        try r.frame();
        const m = measure.lineMetricsFor(&r.t.faces, r.text, 14);
        const line_h = @max(@ceil(mult * 14), @ceil(m.ascent + m.descent)); // never under the glyphs
        try testing.expectEqual(line_h, r.lineH());
        var ys: [8]f32 = undefined;
        var n: usize = 0;
        for (r.f.list.commands.items) |c| if (c == .glyph and (n == 0 or ys[n - 1] != c.glyph.y)) {
            ys[n] = c.glyph.y;
            n += 1;
        };
        try testing.expectEqual(3, n);
        try testing.expectEqual(r.rect.y + @round((line_h - m.ascent - m.descent) / 2 + m.ascent), ys[0]);
        for (1..n) |k| try testing.expectEqual(line_h, ys[k] - ys[k - 1]);
        // "manual", the link's second part, on the second line.
        r.click(r.rect.x + 2, r.lineY(1), 1000, .{});
        try r.frame();
        try testing.expectEqualSlices(usize, &.{1}, r.activated());
        t_ui.key(&r.t.ui, .escape); // the keyboard in use: rings show
        try r.frame();
        var rings: usize = 0;
        const w = 2; // the ring's width at scale 1, outside the line box
        for (r.f.list.commands.items) |c| if (c == .border and std.meta.eql(c.border.color, r.f.theme.colors.accent)) {
            try testing.expectEqual(r.rect.y + @as(f32, @floatFromInt(rings)) * line_h - w, c.border.bounds.y);
            try testing.expectEqual(line_h + 2 * w, c.border.bounds.h);
            rings += 1;
        };
        try testing.expectEqual(2, rings);
        const c = try content(&r.f, r.text, r.spans, .{});
        try testing.expectEqual(3 * line_h, c.height(c.ctx, r.rect.w));
    }
}

test "the pointer over a link is a hand; over selectable text an I-beam; elsewhere the default" {
    var r: Rich = undefined;
    try r.init(.{ .selectable = true });
    defer r.deinit();
    r.t.ui.addEvent(.{ .pointer_motion = .{ .x = r.rect.x + 2, .y = r.lineY(1) } });
    try r.frame();
    try testing.expectEqual(.pointer, r.f.cursor);
    r.t.ui.addEvent(.{ .pointer_motion = .{ .x = r.xIn("See the user", 1), .y = r.lineY(0) } });
    try r.frame();
    try testing.expectEqual(.text, r.f.cursor);
    r.opts.selectable = false;
    try r.frame();
    try r.frame();
    try testing.expectEqual(.default, r.f.cursor);
}

test "review of #997: a label moved 100 px selects the text drawn under a drag and follows the link drawn under a click" {
    var r: Rich = undefined;
    try r.init(.{ .selectable = true });
    defer r.deinit();
    r.moved_by = 100;
    try r.frame();
    r.press(r.xIn("See the user", 1) + 100, r.lineY(0), 1000, .{});
    r.release(r.xIn("See the user", 3) + 100, r.lineY(0), 1100);
    try r.frame();
    try testing.expectEqualStrings("ee", r.sel());
    r.click(r.xIn("See the user", 10) + 100, r.lineY(0), 5000, .{});
    try r.frame();
    try testing.expectEqualSlices(usize, &.{1}, r.activated());
}

test "a press on a link released off it, or dragged past the threshold, doesn't follow it" {
    var r: Rich = undefined;
    try r.init(.{});
    defer r.deinit();
    const x = r.xIn("See the user", 9);
    r.press(x, r.lineY(0), 1000, .{});
    r.release(r.xIn("See the user", 1), r.lineY(0), 1100);
    try r.frame();
    try testing.expectEqual(0, r.activated().len);
    // Out past the threshold and back: a drag, not a click. (Motions in
    // a row come as the last: the release is where it went back to.)
    r.press(x, r.lineY(0), 2000, .{});
    r.t.ui.addEvent(.{ .pointer_motion = .{ .x = x + 30, .y = r.lineY(0) } });
    r.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = r.lineY(0), .time = 2100 } });
    try r.frame();
    try testing.expectEqual(0, r.activated().len);
    // A wobble within it is still a click.
    r.press(x, r.lineY(0), 3000, .{});
    r.release(x + 2, r.lineY(0), 3100);
    try r.frame();
    try testing.expectEqualSlices(usize, &.{1}, r.activated());
}

test "selectable: a drag selects across lines, starting on plain text or on a link; copy takes it" {
    var r: Rich = undefined;
    try r.init(.{ .selectable = true });
    defer r.deinit();
    // From "the" (byte 4) to after "manual" on the next line (byte 19).
    r.press(r.xIn("See the user", 4), r.lineY(0), 1000, .{});
    r.release(r.xIn("manual here.", 6), r.lineY(1), 1200);
    try r.frame();
    try testing.expectEqualStrings("the user manual", r.sel());
    try testing.expectEqual(0, r.activated().len);
    t_ui.keyWith(&r.t.ui, .c, .{ .ctrl = true });
    try r.frame();
    try testing.expectEqualStrings("the user manual", r.clip.text.items);
    // The node says it: the selection in its caret.
    const n = r.node(.label, 0).?;
    try testing.expectEqual(4, n.caret.?.anchor);
    try testing.expectEqual(19, n.caret.?.at);
    // From on a link: selects, follows nothing.
    r.press(r.xIn("See the user", 9), r.lineY(0), 3000, .{});
    r.release(r.xIn("manual here.", 3), r.lineY(1), 3200);
    try r.frame();
    try testing.expectEqualStrings("ser man", r.sel());
    try testing.expectEqual(0, r.activated().len);
}

test "selectable: double click a word, triple all; Shift+click extends; Ctrl+A when focused" {
    var r: Rich = undefined;
    try r.init(.{ .selectable = true });
    defer r.deinit();
    const x = r.xIn("See the user", 5); // in "the"
    r.click(x, r.lineY(0), 1000, .{});
    r.click(x, r.lineY(0), 1100, .{});
    try r.frame();
    try r.frame(); // the second click's: a frame of its own (#534)
    try testing.expectEqualStrings("the", r.sel());
    r.click(x, r.lineY(0), 1200, .{});
    try r.frame();
    try testing.expectEqualStrings(sample, r.sel());
    r.click(r.xIn("See the user", 1), r.lineY(0), 5000, .{});
    r.click(r.xIn("manual here.", 6), r.lineY(1), 9000, .{ .shift = true });
    try r.frame();
    try r.frame();
    try testing.expectEqualStrings("ee the user manual", r.sel());
    t_ui.keyWith(&r.t.ui, .a, .{ .ctrl = true });
    try r.frame();
    try testing.expectEqualStrings(sample, r.sel());
    // Shift+arrows move the selection's end.
    t_ui.keyWith(&r.t.ui, .left, .{ .shift = true });
    try r.frame();
    try testing.expectEqualStrings(sample[0 .. sample.len - 1], r.sel());
}

test "a selection, made, becomes the primary selection; the selected text draws in the text color" {
    var r: Rich = undefined;
    try r.init(.{ .selectable = true });
    defer r.deinit();
    r.press(r.xIn("See the user", 8), r.lineY(0), 1000, .{});
    r.release(r.xIn("See the user", 12), r.lineY(0), 1200);
    try r.frame();
    try testing.expectEqualStrings("user", r.prim.text.items);
    try testing.expectEqual(1, r.prim.sets);
    try r.frame();
    try testing.expectEqual(1, r.prim.sets); // offered once
    var accent: usize = 0;
    var selection = false;
    for (r.f.list.commands.items) |c| {
        if (c == .glyph and std.meta.eql(c.glyph.color, r.f.theme.colors.accent)) accent += 1;
        if (c == .rect and std.meta.eql(c.rect.color, r.f.theme.colors.selection)) selection = true;
    }
    try testing.expect(selection);
    try testing.expectEqual(6 + 2, accent); // "manual", "us": "user" is selected
    // Its underline too is the text's color where it is selected: the
    // accent on the selection isn't a pair the themes keep readable.
    var under: usize = 0;
    for (r.f.list.commands.items) |c| if (c == .line and std.meta.eql(c.line.color, r.f.theme.colors.text)) {
        under += 1;
    };
    try testing.expectEqual(1, under);
}

test "#499: a selection and a link click before a frame: the click wins, the selection goes" {
    var r: Rich = undefined;
    try r.init(.{ .selectable = true });
    defer r.deinit();
    r.press(r.xIn("See the user", 0), r.lineY(0), 1000, .{});
    r.release(r.xIn("See the user", 7), r.lineY(0), 1100);
    r.click(r.rect.x + 2, r.lineY(1), 5000, .{}); // "manual"
    try r.frame();
    try r.frame(); // the click's: a frame of its own (#534)
    try testing.expectEqualSlices(usize, &.{1}, r.activated());
    try testing.expectEqualStrings("", r.sel());
    // Ctrl+A then Enter on the focused link: both happen.
    t_ui.keyWith(&r.t.ui, .a, .{ .ctrl = true });
    t_ui.key(&r.t.ui, .enter);
    try r.frame();
    try testing.expectEqualStrings(sample, r.sel());
    try testing.expectEqualSlices(usize, &.{1}, r.activated());
}

test "a selectable label is a Tab stop before its links, outlined when Tab brings focus to it" {
    var r: Rich = undefined;
    try r.init(.{ .selectable = true });
    defer r.deinit();
    t_ui.key(&r.t.ui, .tab);
    try r.frame();
    try testing.expect(r.node(.label, 0).?.state.focused);
    var ring = false;
    for (r.f.list.commands.items) |c| if (c == .border and std.meta.eql(c.border.bounds.x, r.rect.x - 2)) {
        ring = true;
    };
    try testing.expect(ring);
    t_ui.key(&r.t.ui, .tab);
    try r.frame();
    try testing.expect(r.node(.link, 0).?.state.focused);
    // A click focuses it too, without the outline: its selection shows.
    r.click(r.xIn("See the user", 1), r.lineY(0), 1000, .{});
    try r.frame();
    try testing.expect(r.node(.label, 0).?.state.focused);
    for (r.f.list.commands.items) |c| try testing.expect(!(c == .border and c.border.bounds.x == r.rect.x - 2));
}

test "Ctrl+C on a focused link with nothing selected copies where it goes" {
    var r: Rich = undefined;
    try r.init(.{});
    defer r.deinit();
    t_ui.key(&r.t.ui, .tab);
    t_ui.keyWith(&r.t.ui, .c, .{ .ctrl = true });
    try r.frame();
    try testing.expectEqualStrings("https://example.org/manual", r.clip.text.items);
}

test "a link wholly outside the rect takes no Tab and no clicks" {
    var r: Rich = undefined;
    try r.init(.{});
    defer r.deinit();
    r.rect.h = r.lineH(); // the second line is cut off: "us" with it
    try r.frame();
    t_ui.key(&r.t.ui, .tab);
    try r.frame();
    t_ui.key(&r.t.ui, .tab);
    try r.frame();
    try testing.expect(r.node(.link, 0).?.state.focused); // around, past "us"
    try testing.expect(!r.node(.link, 1).?.state.focused);
}

test "hostile spans: out of range, reversed, overlapping or mid-character, draw without a fault" {
    var r: Rich = undefined;
    try r.init(.{ .selectable = true });
    defer r.deinit();
    r.text = "héllo wörld";
    r.spans = &.{
        .{ .start = 2, .end = 1, .link = "x" },
        .{ .start = 0, .end = 900, .link = "y" },
        .{ .start = 2, .end = 3, .style = .{ .italic = true } },
        .{ .start = 800, .end = 900, .link = "z" },
        .{ .start = 1, .end = 2, .color = .hex(0xff0000), .link = "w" },
    };
    try r.frame();
    t_ui.key(&r.t.ui, .tab);
    t_ui.key(&r.t.ui, .enter);
    r.click(r.rect.x + 3, r.lineY(0), 1000, .{});
    t_ui.keyWith(&r.t.ui, .a, .{ .ctrl = true });
    t_ui.keyWith(&r.t.ui, .c, .{ .ctrl = true });
    try r.frame();
    try r.frame();
    const b = try r.t.render(&r.f);
    testing.allocator.free(b.pixels);
}

test "a rich label in a frame without fonts says what it is and draws nothing" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(100, 100, 1);
    _ = try richLabel(&f, here, .{ .x = 0, .y = 0, .w = 100, .h = 20 }, sample, &sample_spans, .{});
    try testing.expectEqual(0, f.list.commands.items.len);
    try testing.expectEqual(3, f.semantics.nodes.items.len);
}

test "its content: the widest line for layout, and taller as it gets narrower" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    const c = try content(&f, sample, &sample_spans, .{});
    try testing.expect(c.max_width >= @floor(measure.width(&t.faces, sample, 14)));
    const one = c.height(c.ctx, c.max_width);
    try testing.expect(one > 0);
    try testing.expect(c.height(c.ctx, c.min_width) > 2 * one);
}

test "out of memory anywhere in three frames comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").sans);
            var faces = [_]measure.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            for (0..3) |k| {
                if (k == 1) t_ui.click(&ui, 40, 15);
                if (k == 2) t_ui.keyWith(&ui, .a, .{ .ctrl = true });
                var f = try ui.begin(300, 120, 1);
                _ = try richLabel(&f, here, .{ .x = 10, .y = 10, .w = 100, .h = 100 }, sample, &sample_spans, .{ .selectable = true });
                try f.end();
            }
        }
    }.run, .{});
}

test "golden: links, styles and a selection, a wrapped link focused; dark, light and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    const names = .{ "rich_label_dark", "rich_label_light", "rich_label_high_contrast_dark", "rich_label_high_contrast_light" };
    const rect: Rect = .{ .x = 10, .y = 10, .w = 140, .h = 100 };
    const second: Rect = .{ .x = 160, .y = 10, .w = 130, .h = 100 };
    const text = "Note: read the user manual, or ask first.";
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        t.ui.high_contrast = k >= 2;
        // "Note" bold, "user manual" a link, "ask" italic in the theme's
        // error color, as an app picks a color of the theme's.
        const spans = [_]Span{
            .{ .start = 0, .end = 4, .style = .{ .bold = true } },
            .{ .start = 15, .end = 26, .link = "https://example.org" },
            .{ .start = 31, .end = 34, .style = .{ .italic = true }, .color = t.ui.theme.colors.invalid },
        };
        for (0..3) |frame| {
            if (frame == 1) {
                // A selection in the second label, then the link focused.
                t.ui.addEvent(.{ .pointer_motion = .{ .x = second.x + 1, .y = second.y + 4 } });
                t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = second.x + 1, .y = second.y + 4 } });
                t.ui.addEvent(.{ .pointer_motion = .{ .x = second.x + 60, .y = second.y + 22 } });
                t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = second.x + 60, .y = second.y + 22 } });
                t_ui.key(&t.ui, .tab);
            }
            var f = try t.frame(300, 120, 1);
            _ = try richLabel(&f, @src(), rect, text, &spans, .{});
            _ = try richLabel(&f, @src(), second, text, &spans, .{ .selectable = true });
            if (frame < 2) continue;
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
    }
}

test "review of #959: content keeps the line height of the style it was made in, measured after the style ends" {
    var r: Rich = undefined;
    try r.init(.{});
    defer r.deinit();
    try r.frame();
    try r.f.pushStyle(.{ .line_height = 2 });
    const c = try content(&r.f, r.text, r.spans, .{});
    r.f.pop();
    r.t.ui.theme.line_height = 2;
    const want = 3 * r.lineH();
    r.t.ui.theme.line_height = null;
    try testing.expectEqual(want, c.height(c.ctx, r.rect.w));
}

test "#1046: a rich label with a heading level is a heading, its links under it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 40, 1);
    _ = try richLabel(&f, @src(), .{ .x = 0, .y = 0, .w = 300, .h = 40 }, "Install zui", &.{.{ .start = 8, .end = 11, .link = "https://zui.forinda.org" }}, .{ .heading = 2 });
    try f.end();
    const n = f.semantics.nodes.items;
    try testing.expectEqual(.heading, n[0].role);
    try testing.expectEqual(2, n[0].level);
    try testing.expectEqual(.link, n[1].role);
    try testing.expectEqual(0, n[1].parent.?);
}
