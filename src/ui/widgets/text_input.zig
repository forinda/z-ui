// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Single-line text input: a field editing text the caller owns.
//!
//!     const r = try zui.widgets.textInput(f, @src(), rect, gpa, &query, .{ .placeholder = "Search" });
//!     if (r.changed) refilter();
//!     if (r.submitted) open();
//!
//! The text is an `std.ArrayList(u8)` the caller keeps (and frees),
//! grown with `gpa`; the caret and selection are widget state, pulled
//! back inside the text when the caller changes it.
//!
//! Focused (a click or Tab), it takes:
//! - typed text at the caret, over the selection; control characters
//!   are dropped, and newlines and tabs become spaces;
//! - Left/Right by grapheme cluster (UAX #29), with Ctrl by word,
//!   Home/End to the ends, Shift to select;
//! - Backspace/Delete a cluster or the selection, with Ctrl a word;
//! - Ctrl+A, Ctrl+C, Ctrl+X, Ctrl+V (a paste still being read from
//!   another app goes in when its `paste` event comes);
//! - Enter: `submitted`;
//! - a click places the caret at the nearest cluster edge, a drag
//!   selects.
//!
//! Input methods: the caret's rect goes to `Frame.text_area` while
//! focused, and the preedit (text being composed) shows underlined at
//! the caret until the input method commits it as typed text.
//! A text wider than the field scrolls to keep the caret in view.
// ponytail: arrows move in logical order and the field lays out left to
// right (right-to-left text shows right, but Left moves back in memory);
// a field direction option and visual moves come with swala's #272.
// ponytail: no undo, double-click word selection, Shift+click, caret
// blink or password masking yet; each comes when something needs it.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Event = @import("../platform/event.zig").Event;
const Interaction = @import("../core/input.zig").Interaction;
const measure = @import("../text/measure.zig");
const text_run = @import("../text/run.zig");
const hit = @import("../text/hit.zig");
const grapheme = @import("../text/grapheme.zig");
const label = @import("label.zig");
const common = @import("common.zig");

pub const Options = struct {
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    /// Shown, muted, while the text is empty.
    placeholder: []const u8 = "",
    /// What the field is for, for the semantic tree; empty for the
    /// placeholder.
    label: []const u8 = "",
    /// Most bytes the text grows to by typing or pasting (cut on a
    /// character boundary). Text set by the caller may be longer.
    max_len: usize = std.math.maxInt(usize),
    /// Shown, but takes no focus or edits.
    disabled: bool = false,
};

/// What happened to the field this frame.
pub const Result = struct {
    /// The text changed.
    changed: bool = false,
    /// Enter was pressed.
    submitted: bool = false,
};

/// Widget state: caret, selection, scroll and what the input method is
/// composing.
const State = struct {
    /// Byte offsets of the caret and the selection's other end.
    caret: usize = 0,
    anchor: usize = 0,
    /// Pixels of text scrolled out on the left.
    scroll: f32 = 0,
    preedit: Event.Preedit = .{},
    /// A paste asked for text still being read.
    paste_pending: bool = false,
    /// Pressed and held: pointer moves select.
    dragging: bool = false,
};

/// Selects all of field `id`'s text (as Ctrl+A does), so what's typed
/// next replaces it: for a field given the focus from code with its old
/// text in it (a search reopened).
pub fn selectAll(f: *Ui.Frame, id: Id) !void {
    const st = try f.state(State, id);
    st.anchor = 0;
    st.caret = std.math.maxInt(usize); // the end: clamped to the text next frame
}

/// The caret nearest `x` (from the text's start) in `text` as it is now.
fn caretAt(f: *Ui.Frame, text: []const u8, size: f32, x: f32) error{OutOfMemory}!usize {
    const r = try f.textRun(f.faces, text, size, .ltr);
    return hit.hit(r, text, x).at;
}

/// A text field over `rect` (pixels) editing `text` (grown with `gpa`).
pub fn textInput(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, gpa: std.mem.Allocator, text: *std.ArrayList(u8), opts: Options) !Result {
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    const i: Interaction = if (opts.disabled) .{} else try f.interact(id, rect, .{ .click = true, .focus = true });
    if (i.hovered or i.active) f.cursor = .text;
    st.caret = boundary(text.items, st.caret);
    st.anchor = boundary(text.items, st.anchor);

    var ed: Editor = .{ .f = f, .gpa = gpa, .text = text, .st = st, .max_len = opts.max_len };
    const size = f.theme.text.body * f.scale;
    const x0 = textX(f, rect);
    // Events in the order they came: a click then typing types where the
    // click put the caret. The pointer: a press on the field places the
    // caret, moves while it is held select.
    for (f.events, 0..) |e, n| switch (e) {
        .pointer_button => |b| if (b.button == .left) {
            const on_field = if (f.targets.len == f.events.len) f.targets[n] == id and id != .none else i.pressed;
            if (b.pressed and on_field and f.faces.len > 0) {
                st.caret = try caretAt(f, text.items, size, b.x - x0 + st.scroll);
                st.anchor = st.caret;
                st.dragging = true;
            } else if (!b.pressed) st.dragging = false;
        },
        .pointer_motion => |m| if (st.dragging and f.faces.len > 0) {
            st.caret = try caretAt(f, text.items, size, m.x - x0 + st.scroll);
        },
        .pointer_leave => st.dragging = false,
        // The rest go to the field focused when each came (a Tab between
        // typed texts moves the rest on).
        else => if (!opts.disabled and common.sentTo(f, n, id, i)) switch (e) {
            // Committed text: the preedit event before it (empty, or the
            // next composition begun) has already set the preedit.
            .text => |t| if (try ed.insert(t.slice())) {
                ed.result.changed = true;
            },
            .preedit => |p| st.preedit = p,
            .paste => if (st.paste_pending) {
                st.paste_pending = false;
                if (try f.paste()) |s| {
                    if (try ed.insert(s)) ed.result.changed = true;
                }
            },
            .key => |k| if (k.pressed) try ed.key(k),
            else => {},
        },
    };
    if (!i.active) st.dragging = false;
    if (!i.focused) {
        st.preedit = .{};
        st.paste_pending = false;
    }

    try f.describe(.{
        .id = if (opts.disabled) .none else id,
        .role = .text_input,
        .label = if (opts.label.len > 0) opts.label else opts.placeholder,
        .value = text.items,
        .bounds = rect,
        .disabled = opts.disabled,
    });
    try draw(f, rect, i, st, text.items, opts);
    return ed.result;
}

/// Where the text starts across `rect`, before scrolling.
fn textX(f: *const Ui.Frame, rect: Rect) f32 {
    return rect.x + @round(f.theme.spacing.md * f.scale);
}

/// Pointer, scrolling and drawing.
fn draw(f: *Ui.Frame, rect: Rect, i: Interaction, st: *State, text: []const u8, opts: Options) error{OutOfMemory}!void {
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    const edge = @max(1, @round(f.scale));
    try f.add(.{ .rect = .{ .rect = rect, .color = if (opts.disabled) c.surface else c.background, .radius = .all(radius) } });
    try f.add(.{ .border = .{ .rect = rect, .color = c.border, .width = edge, .radius = .all(radius) } });
    if (i.focused) try common.focusRing(f, rect, radius);
    if (f.faces.len == 0) return;

    const size = f.theme.text.body * f.scale;
    const x0 = textX(f, rect);
    const inner_w = @max(0, rect.w - 2 * (x0 - rect.x));
    // The preedit goes in at the caret, for show.
    const pre = st.preedit.slice();
    const shown = if (pre.len == 0) text else try std.mem.concat(f.arena, u8, &.{ text[0..st.caret], pre, text[st.caret..] });
    const caret_at = st.caret + if (pre.len == 0) 0 else @as(usize, st.preedit.cursor orelse st.preedit.len);
    const r = try f.textRun(f.faces, shown, size, .ltr);
    const cx = hit.caretX(r, shown, caret_at);
    const caret_w = edge;
    st.scroll = @min(st.scroll, @max(0, r.width + caret_w - inner_w));
    if (cx + caret_w - st.scroll > inner_w) st.scroll = cx + caret_w - inner_w;
    if (cx < st.scroll) st.scroll = cx;
    st.scroll = @max(0, st.scroll);
    const ox = x0 - st.scroll;

    const m = measure.lineMetricsFor(f.faces, shown, size);
    const glyphs_h = @ceil(m.ascent + m.descent);
    const top = @round(rect.y + (rect.h - glyphs_h) / 2);
    const baseline = top + @round(m.ascent);
    try f.add(.{ .push_clip = .{ .x = rect.x + edge, .y = rect.y + edge, .w = @max(0, rect.w - 2 * edge), .h = @max(0, rect.h - 2 * edge) } });
    if (pre.len == 0 and st.caret != st.anchor) {
        for (try hit.selection(f.arena, r, shown, st.anchor, st.caret)) |sp| {
            const color = if (i.focused) c.selection else c.selection_unfocused;
            try f.add(.{ .rect = .{ .rect = .{ .x = ox + sp.x0, .y = top, .w = sp.x1 - sp.x0, .h = glyphs_h }, .color = color } });
        }
    }
    if (shown.len == 0) {
        try label.draw(f, .{ .x = x0, .y = rect.y, .w = inner_w, .h = rect.h }, opts.placeholder, .{ .color = c.text_muted });
    } else {
        try text_run.draw(&f.list, f.arena, r, ox, baseline, if (opts.disabled) c.text_muted else c.text);
    }
    if (pre.len > 0) {
        const a = ox + hit.caretX(r, shown, st.caret);
        const b = ox + hit.caretX(r, shown, st.caret + pre.len);
        const y = baseline + @round(2 * f.scale) + edge / 2;
        try f.add(.{ .line = .{ .from = .{ .x = a, .y = y }, .to = .{ .x = b, .y = y }, .width = edge, .color = c.text } });
    }
    const caret: Rect = .{ .x = @round(ox + cx), .y = top, .w = caret_w, .h = glyphs_h };
    if (i.focused) try f.add(.{ .rect = .{ .rect = caret, .color = c.caret } });
    try f.add(.pop_clip);
    if (i.focused) f.text_area = .{ .x = caret.x, .y = caret.y, .w = caret.w, .h = caret.h };
}

/// The edits one frame's keys and text make.
const Editor = struct {
    f: *Ui.Frame,
    gpa: std.mem.Allocator,
    text: *std.ArrayList(u8),
    st: *State,
    max_len: usize,
    result: Result = .{},

    fn selected(ed: *const Editor) []const u8 {
        return ed.text.items[@min(ed.st.caret, ed.st.anchor)..@max(ed.st.caret, ed.st.anchor)];
    }

    /// Moves the caret to `to`; without `extend` the selection goes.
    fn move(ed: *Editor, to: usize, extend: bool) void {
        ed.st.caret = to;
        if (!extend) ed.st.anchor = to;
    }

    fn key(ed: *Editor, k: Event.Key) error{OutOfMemory}!void {
        const m = k.mods;
        if (m.alt or m.super) return;
        const t = ed.text.items;
        const st = ed.st;
        const has_sel = st.caret != st.anchor;
        switch (k.key) {
            .left, .right => {
                const left = k.key == .left;
                if (has_sel and !m.shift) {
                    ed.move(if (left) @min(st.caret, st.anchor) else @max(st.caret, st.anchor), false);
                } else {
                    const to = if (left)
                        (if (m.ctrl) wordLeft(t, st.caret) else prevCluster(t, st.caret))
                    else
                        (if (m.ctrl) wordRight(t, st.caret) else nextCluster(t, st.caret));
                    ed.move(to, m.shift);
                }
            },
            .home => ed.move(0, m.shift),
            .end => ed.move(t.len, m.shift),
            .backspace, .delete => {
                if (!has_sel) {
                    const back = k.key == .backspace;
                    const to = if (back)
                        (if (m.ctrl) wordLeft(t, st.caret) else prevCluster(t, st.caret))
                    else
                        (if (m.ctrl) wordRight(t, st.caret) else nextCluster(t, st.caret));
                    st.anchor = to;
                }
                if (ed.deleteSelection()) ed.result.changed = true;
            },
            .a => if (m.ctrl) {
                st.anchor = 0;
                st.caret = t.len;
            },
            .c => if (m.ctrl and has_sel) {
                _ = try ed.f.copy(ed.selected());
            },
            // Cut deletes only what reached the clipboard.
            .x => if (m.ctrl and has_sel) {
                if (try ed.f.copy(ed.selected()) == .published and ed.deleteSelection()) ed.result.changed = true;
            },
            .v => if (m.ctrl) {
                if (try ed.f.paste()) |s| {
                    if (try ed.insert(s)) ed.result.changed = true;
                } else st.paste_pending = true;
            },
            .enter => ed.result.submitted = true,
            else => {},
        }
    }

    /// Removes the selection; true when there was one.
    fn deleteSelection(ed: *Editor) bool {
        const lo = @min(ed.st.caret, ed.st.anchor);
        const hi = @max(ed.st.caret, ed.st.anchor);
        if (lo == hi) return false;
        ed.text.replaceRangeAssumeCapacity(lo, hi - lo, &.{});
        ed.move(lo, false);
        return true;
    }

    /// Puts `raw` (cleaned of control characters, cut to `max_len`) over
    /// the selection; true when the text changed. Nothing to put leaves
    /// the selection.
    fn insert(ed: *Editor, raw: []const u8) error{OutOfMemory}!bool {
        var s = try clean(ed.f.arena, raw);
        const lo = @min(ed.st.caret, ed.st.anchor);
        const hi = @max(ed.st.caret, ed.st.anchor);
        const room = ed.max_len -| (ed.text.items.len - (hi - lo));
        if (s.len > room) {
            var n = room;
            while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
            s = s[0..n];
        }
        if (s.len == 0) return false;
        try ed.text.replaceRange(ed.gpa, lo, hi - lo, s);
        ed.move(lo + s.len, false);
        return true;
    }
};

/// `s` without control characters: newlines (also "\r\n") and tabs
/// become spaces, a lone "\r" (Enter typed as text) and the rest go.
fn clean(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]u8 {
    const out = try arena.alloc(u8, s.len);
    var n: usize = 0;
    for (s, 0..) |b, k| {
        if (b == '\n' or b == '\t') {
            out[n] = ' ';
            n += 1;
        } else if (b >= 0x20 and b != 0x7f) {
            out[n] = b;
            n += 1;
        } else if (b == '\r' and k + 1 < s.len and s[k + 1] == '\n') {
            // the "\n" after it makes the space
        }
    }
    return out[0..n];
}

/// `at` within `text`, moved back to the start of the character it is
/// inside of.
fn boundary(text: []const u8, at: usize) usize {
    var i = @min(at, text.len);
    while (i > 0 and i < text.len and text[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

/// The grapheme cluster boundary before `at` (0 at the start).
// ponytail: walks from the text's start; fine for a line of a field.
fn prevCluster(text: []const u8, at: usize) usize {
    var it: grapheme.Iterator = .{ .bytes = text };
    var last: usize = 0;
    while (it.next()) |_| {
        if (it.i >= at) break;
        last = it.i;
    }
    return last;
}

/// The grapheme cluster boundary after `at` (the end at the end).
fn nextCluster(text: []const u8, at: usize) usize {
    var it: grapheme.Iterator = .{ .bytes = text, .i = at };
    _ = it.next() orelse return at;
    return it.i;
}

/// Whether `b` is part of a word: ASCII letters, digits and '_', and
/// every byte of a non-ASCII character.
// ponytail: not UAX #29 word boundaries: non-ASCII punctuation counts as
// word, as in swala's word moves.
fn isWord(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
}

/// The end of the next word after `at`.
fn wordRight(text: []const u8, at: usize) usize {
    var i = at;
    while (i < text.len and !isWord(text[i])) i += 1;
    while (i < text.len and isWord(text[i])) i += 1;
    return i;
}

/// The start of the word before `at`.
fn wordLeft(text: []const u8, at: usize) usize {
    var i = at;
    while (i > 0 and !isWord(text[i - 1])) i -= 1;
    while (i > 0 and isWord(text[i - 1])) i -= 1;
    return i;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const Key = @import("../platform/key.zig").Key;

const box: Rect = .{ .x = 10, .y = 10, .w = 200, .h = 30 };
const here = struct {
    fn src() std.builtin.SourceLocation {
        return @src();
    }
}.src(); // the field's call site, for its ID

/// A field over `at` in a test Ui, with a clipboard.
const Field = struct {
    t: t_ui.TestUi = undefined,
    text: std.ArrayList(u8) = .empty,
    clip: t_ui.FakeClipboard = .{},
    f: Ui.Frame = undefined,
    opts: Options = .{},
    last: Result = .{},

    fn init(fd: *Field, s: []const u8) !void {
        fd.* = .{};
        try fd.t.init();
        try fd.text.appendSlice(testing.allocator, s);
        try fd.frame(); // registered, so the click below finds it
        t_ui.click(&fd.t.ui, box.x + 2, box.y + 2); // focused, caret at the start
        try fd.frame();
    }

    fn deinit(fd: *Field) void {
        fd.text.deinit(testing.allocator);
        fd.clip.deinit();
        fd.t.deinit();
    }

    /// Builds a frame with the field in it.
    fn frame(fd: *Field) !void {
        fd.f = try fd.t.frame(300, 100, 1);
        fd.f.clipboard = fd.clip.clipboard();
        fd.last = try textInput(&fd.f, here, box, testing.allocator, &fd.text, fd.opts);
    }

    fn key(fd: *Field, k: Key) !void {
        t_ui.key(&fd.t.ui, k);
        try fd.frame();
    }

    fn keyWith(fd: *Field, k: Key, mods: @import("../platform/key.zig").Mods) !void {
        t_ui.keyWith(&fd.t.ui, k, mods);
        try fd.frame();
    }

    fn typed(fd: *Field, s: []const u8) !void {
        t_ui.typeText(&fd.t.ui, s);
        try fd.frame();
    }

    fn st(fd: *Field) *State {
        return fd.f.state(State, fd.f.id(here, 0)) catch unreachable;
    }

    /// The x on screen of byte `i` of the text, scrolled.
    fn xOf(fd: *Field, i: usize) f32 {
        return textX(&fd.f, box) + measure.width(&fd.t.faces, fd.text.items[0..i], 14);
    }
};

test "typing inserts box the caret of a focused field, and says it changed" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    try fd.typed("hé");
    try testing.expect(fd.last.changed);
    try fd.typed("llo");
    try testing.expectEqualStrings("héllo", fd.text.items);
    try fd.frame();
    try testing.expect(!fd.last.changed);
    // Unfocused (a click outside), it ignores typing.
    t_ui.click(&fd.t.ui, 290, 90);
    try fd.frame();
    try fd.typed("x");
    try testing.expectEqualStrings("héllo", fd.text.items);
}

test "control characters typed or pasted don't go in: newlines and tabs become spaces" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    try fd.typed("\r");
    try fd.typed("a\x1b");
    try testing.expectEqualStrings("a", fd.text.items);
    try fd.clip.text.appendSlice(testing.allocator, "b\r\nc\td\n");
    try fd.keyWith(.v, .{ .ctrl = true });
    try testing.expectEqualStrings("ab c d ", fd.text.items);
}

test "Backspace and Delete remove a whole grapheme; Ctrl removes a word" {
    var fd: Field = undefined;
    try fd.init("one tw👍🏽o");
    defer fd.deinit();
    try fd.key(.end);
    try fd.key(.left); // before "o"
    try fd.key(.backspace); // the thumbs up and its skin tone, together
    try testing.expectEqualStrings("one two", fd.text.items);
    try fd.key(.home);
    try fd.key(.delete);
    try testing.expectEqualStrings("ne two", fd.text.items);
    try fd.key(.end);
    try fd.keyWith(.backspace, .{ .ctrl = true });
    try testing.expectEqualStrings("ne ", fd.text.items);
    try fd.key(.home);
    try fd.keyWith(.delete, .{ .ctrl = true });
    try testing.expectEqualStrings(" ", fd.text.items);
    // At the ends there's nothing to remove.
    try fd.key(.end);
    try fd.key(.delete);
    try fd.key(.home);
    try fd.key(.backspace);
    try testing.expectEqualStrings(" ", fd.text.items);
    try testing.expect(!fd.last.changed);
}

test "arrows move by grapheme, Ctrl by word, Home/End to the ends; Shift selects; typing replaces the selection" {
    var fd: Field = undefined;
    try fd.init("ab cd ef");
    defer fd.deinit();
    try fd.key(.right);
    try testing.expectEqual(1, fd.st().caret);
    try fd.keyWith(.right, .{ .ctrl = true });
    try testing.expectEqual(2, fd.st().caret);
    try fd.keyWith(.right, .{ .ctrl = true });
    try testing.expectEqual(5, fd.st().caret);
    try fd.keyWith(.left, .{ .ctrl = true });
    try testing.expectEqual(3, fd.st().caret);
    try fd.keyWith(.right, .{ .shift = true });
    try fd.keyWith(.right, .{ .shift = true });
    try testing.expectEqual(3, fd.st().anchor);
    try testing.expectEqual(5, fd.st().caret);
    try fd.typed("X");
    try testing.expectEqualStrings("ab X ef", fd.text.items);
    // Left or Right with a selection goes to its edge.
    try fd.keyWith(.home, .{ .shift = true });
    try fd.key(.right);
    try testing.expectEqual(4, fd.st().caret);
    try testing.expectEqual(4, fd.st().anchor);
    try fd.keyWith(.end, .{ .shift = true });
    try fd.key(.left);
    try testing.expectEqual(4, fd.st().caret);
    try fd.key(.end);
    try testing.expectEqual(7, fd.st().caret);
    try fd.key(.right); // box the end, stays
    try testing.expectEqual(7, fd.st().caret);
}

test "Ctrl+A selects all, Ctrl+C copies, Ctrl+X cuts, Ctrl+V pastes over the selection" {
    var fd: Field = undefined;
    try fd.init("hello world");
    defer fd.deinit();
    try fd.keyWith(.right, .{ .ctrl = true, .shift = true });
    try fd.keyWith(.c, .{ .ctrl = true });
    try testing.expectEqualStrings("hello", fd.clip.text.items);
    try testing.expect(!fd.last.changed);
    try fd.keyWith(.x, .{ .ctrl = true });
    try testing.expectEqualStrings(" world", fd.text.items);
    try testing.expect(fd.last.changed);
    try fd.keyWith(.a, .{ .ctrl = true });
    try fd.keyWith(.v, .{ .ctrl = true });
    try testing.expectEqualStrings("hello", fd.text.items);
    try testing.expectEqual(5, fd.st().caret);
    // Copying nothing leaves the clipboard alone.
    try fd.keyWith(.c, .{ .ctrl = true });
    try testing.expectEqualStrings("hello", fd.clip.text.items);
}

test "selectAll from code: what's typed next replaces the text" {
    var fd: Field = undefined;
    try fd.init("old query");
    defer fd.deinit();
    try selectAll(&fd.f, fd.f.id(here, 0));
    try fd.typed("new");
    try testing.expectEqualStrings("new", fd.text.items);
}

test "a paste still being read goes in when the paste event says it's in" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    try fd.clip.text.appendSlice(testing.allocator, "later");
    fd.clip.pending = true;
    try fd.keyWith(.v, .{ .ctrl = true });
    try testing.expectEqualStrings("", fd.text.items);
    fd.clip.pending = false;
    fd.t.ui.addEvent(.paste);
    try fd.frame();
    try testing.expectEqualStrings("later", fd.text.items);
    try testing.expect(fd.last.changed);
    // Only once: another paste event (another widget's) doesn't repeat it.
    fd.t.ui.addEvent(.paste);
    try fd.frame();
    try testing.expectEqualStrings("later", fd.text.items);
}

test "max_len: typing and pasting stop box it, on a character boundary" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    fd.opts.max_len = 4;
    try fd.typed("abc");
    try fd.typed("éé"); // é is two bytes: none fits in the one left
    try testing.expectEqualStrings("abc", fd.text.items);
    try fd.typed("dé");
    try testing.expectEqualStrings("abcd", fd.text.items);
}

test "a click puts the caret box the nearest grapheme edge; dragging selects" {
    var fd: Field = undefined;
    try fd.init("hello world");
    defer fd.deinit();
    t_ui.click(&fd.t.ui, fd.xOf(4) + 1, 20); // just past "hell": nearer its end
    try fd.frame();
    try testing.expectEqual(4, fd.st().caret);
    try testing.expectEqual(4, fd.st().anchor);
    fd.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = fd.xOf(1), .y = 20 } });
    try fd.frame();
    fd.t.ui.addEvent(.{ .pointer_motion = .{ .x = fd.xOf(7), .y = 25 } });
    try fd.frame();
    try testing.expectEqual(1, fd.st().anchor);
    try testing.expectEqual(7, fd.st().caret);
    // Dragged past the field's end: the text's end.
    fd.t.ui.addEvent(.{ .pointer_motion = .{ .x = 290, .y = 25 } });
    try fd.frame();
    try testing.expectEqual(11, fd.st().caret);
}

test "Enter submits" {
    var fd: Field = undefined;
    try fd.init("go");
    defer fd.deinit();
    try fd.key(.enter);
    try testing.expect(fd.last.submitted and !fd.last.changed);
    try fd.frame();
    try testing.expect(!fd.last.submitted);
}

test "focused, it tells the input method where the caret is; the preedit shows box the caret until committed" {
    var fd: Field = undefined;
    try fd.init("ab");
    defer fd.deinit();
    try fd.key(.right);
    const area = fd.f.text_area.?;
    try testing.expectApproxEqAbs(fd.xOf(1), area.x, 0.5);
    try testing.expect(area.y >= box.y and area.y + area.h <= box.y + box.h);
    fd.t.ui.addEvent(.{ .preedit = .init("ka", 2) });
    try fd.frame();
    try testing.expectEqualStrings("ab", fd.text.items); // not in the text yet
    var shown: usize = 0;
    for (fd.f.list.commands.items) |c| shown += @intFromBool(c == .glyph);
    try testing.expectEqual(4, shown); // a, k, a, b
    try testing.expect(t_ui.first(&fd.f, .line) != null); // underlined
    // Committed: the input method clears the preedit, then sends the text.
    fd.t.ui.addEvent(.{ .preedit = .init("", null) });
    t_ui.typeText(&fd.t.ui, "か");
    try fd.frame();
    try testing.expectEqualStrings("aかb", fd.text.items);
    try testing.expect(t_ui.first(&fd.f, .line) == null);
    // Unfocused: no text area.
    t_ui.click(&fd.t.ui, 290, 90);
    try fd.frame();
    try testing.expect(fd.f.text_area == null);
}

test "a text longer than the field scrolls to keep the caret in view" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    for (0..60) |_| try fd.typed("w");
    const caret = fd.f.text_area.?;
    try testing.expect(caret.x <= box.x + box.w);
    try testing.expect(caret.x >= box.x);
    try fd.key(.home);
    try testing.expectApproxEqAbs(textX(&fd.f, box), fd.f.text_area.?.x, 0.5);
    // Text is clipped to the field.
    try testing.expect(t_ui.first(&fd.f, .push_clip) != null);
}

test "it says its role, label and value; empty, it shows its placeholder" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    fd.opts = .{ .placeholder = "Search", .label = "Find" };
    try fd.frame();
    const n = fd.f.semantics.nodes.items[0];
    try testing.expectEqual(.text_input, n.role);
    try testing.expectEqualStrings("Find", n.label);
    try testing.expectEqualStrings("", n.value);
    try testing.expect(n.state.focused);
    try testing.expectEqual(fd.f.theme.colors.text_muted, t_ui.first(&fd.f, .glyph).?.color);
    try fd.typed("x");
    try testing.expectEqualStrings("x", fd.f.semantics.nodes.items[0].value);
    try testing.expectEqual(fd.f.theme.colors.text, t_ui.first(&fd.f, .glyph).?.color);
    // Without a label, the placeholder names it.
    fd.opts.label = "";
    try fd.frame();
    try testing.expectEqualStrings("Search", fd.f.semantics.nodes.items[0].label);
}

test "a caret left past the text or inside a character by the caller's edits is pulled back; bad UTF-8 is fine" {
    var fd: Field = undefined;
    try fd.init("héllo");
    defer fd.deinit();
    const gpa = testing.allocator;
    try fd.key(.end); // 6
    fd.text.clearRetainingCapacity();
    try fd.text.appendSlice(gpa, "abc");
    try fd.frame();
    try testing.expectEqual(3, fd.st().caret); // past the end: the end
    fd.text.clearRetainingCapacity();
    try fd.text.appendSlice(gpa, "éé"); // byte 3 is inside the second é
    try fd.frame();
    try testing.expectEqual(2, fd.st().caret);
    try fd.typed("i");
    try testing.expectEqualStrings("éié", fd.text.items);
    fd.text.clearRetainingCapacity();
    try fd.text.appendSlice(gpa, "a\xffb\xc3");
    try fd.key(.end);
    try fd.key(.backspace);
    try fd.key(.left);
    try fd.key(.backspace);
    try testing.expectEqualStrings("ab", fd.text.items);
}

test "a disabled field takes no focus or edits and says it's disabled" {
    var fd: Field = undefined;
    fd = .{};
    try fd.t.init();
    defer fd.deinit();
    fd.opts.disabled = true;
    try fd.frame();
    t_ui.click(&fd.t.ui, 20, 20);
    t_ui.typeText(&fd.t.ui, "x");
    try fd.frame();
    try testing.expectEqualStrings("", fd.text.items);
    const s = fd.f.semantics.nodes.items[0].state;
    try testing.expect(s.disabled and !s.focused);
}

test "typing, then Tab, then typing in one frame fills both fields in turn" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(testing.allocator);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(testing.allocator);
    for (0..3) |frame| {
        if (frame == 1) t_ui.key(&t.ui, .tab);
        if (frame == 2) {
            t_ui.typeText(&t.ui, "one");
            t_ui.key(&t.ui, .tab);
            t_ui.typeText(&t.ui, "two");
        }
        var f = try t.frame(300, 100, 1);
        _ = try textInput(&f, @src(), .{ .x = 0, .y = 0, .w = 100, .h = 30 }, testing.allocator, &a, .{});
        _ = try textInput(&f, @src(), .{ .x = 0, .y = 40, .w = 100, .h = 30 }, testing.allocator, &b, .{});
    }
    try testing.expectEqualStrings("one", a.items);
    try testing.expectEqualStrings("two", b.items);
}

test "a commit that comes with the next preedit keeps that preedit (Hangul: one syllable done, the next begun)" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    fd.t.ui.addEvent(.{ .preedit = .init("ㄱ", null) });
    t_ui.typeText(&fd.t.ui, "한");
    try fd.frame();
    try testing.expectEqualStrings("한", fd.text.items);
    try testing.expectEqualStrings("ㄱ", fd.st().preedit.slice());
}

test "a click and typing in one frame type where the click put the caret" {
    var fd: Field = undefined;
    try fd.init("hello world");
    defer fd.deinit();
    try fd.key(.end);
    t_ui.click(&fd.t.ui, fd.xOf(5), 20);
    t_ui.typeText(&fd.t.ui, "X");
    try fd.frame();
    try testing.expectEqualStrings("helloX world", fd.text.items);
    try testing.expectEqual(6, fd.st().caret);
    try testing.expectEqual(6, fd.st().anchor);
}

test "typing while the button is still held after a press doesn't select what was typed" {
    var fd: Field = undefined;
    try fd.init("hello world");
    defer fd.deinit();
    fd.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = fd.xOf(1), .y = 20 } });
    try fd.frame();
    try fd.typed("X");
    try testing.expectEqualStrings("hXello world", fd.text.items);
    try testing.expectEqual(2, fd.st().caret);
    try testing.expectEqual(2, fd.st().anchor);
}

test "focused from code (Frame.focus), the field takes the next keys" {
    var fd: Field = .{};
    try fd.t.init();
    try fd.text.appendSlice(testing.allocator, "");
    defer fd.deinit();
    try fd.frame();
    try fd.typed("x");
    try testing.expectEqualStrings("", fd.text.items); // not focused
    fd.f.focus(fd.f.id(here, 0));
    try fd.typed("y");
    try testing.expectEqualStrings("y", fd.text.items);
}
