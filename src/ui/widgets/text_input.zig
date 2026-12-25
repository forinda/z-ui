// SPDX-License-Identifier: MIT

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
//! - with a `TextHistory` (`Options.history`), Ctrl+Z to undo,
//!   Ctrl+Shift+Z or Ctrl+Y to redo, as the text area;
//! - Enter: `submitted`;
//! - a click places the caret at the nearest cluster edge, a drag
//!   selects, Shift+click extends the selection; a double click selects
//!   the word under the pointer (or the spaces), a triple click all of
//!   it (the desktop's double-click time, `Frame.system`);
//! - text selected (once the drag ends) becomes the primary selection
//!   (`Frame.copyPrimary`), never a password's; a middle click pastes
//!   the primary selection where it lands, focusing the field, the
//!   clipboard left as it is (a paste still being read goes in when its
//!   `paste` event comes).
//!
//! The caret blinks at the desktop's pace (`System.caret_blink`,
//! `caret_blink_ms`), shown at once on input, and holds still after
//! `blink_timeout_ms` idle, when blinking is off, the window isn't
//! focused or text is selected: frames come by `Frame.redrawIn`, none
//! once it holds still.
//!
//! `Options.password` hides the text as GTK's password entry does: a
//! bullet per character drawn and given to the semantic tree (role
//! `password_input`, AT-SPI's password text), no copy, cut or undo, word
//! moves and double clicks taking it all, and no composing shown.
//!
//! Input methods: the caret's rect goes to `Frame.text_area` while
//! focused, and the preedit (text being composed) shows underlined at
//! the caret until the input method commits it as typed text.
//! A text wider than the field scrolls to keep the caret in view.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/textbox/; GTK's
//! gtktext.c for the blink, clicks and password mode.
// ponytail: arrows move in logical order and the field lays out left to
// right (right-to-left text shows right, but Left moves back in memory);
// a field direction option and visual moves come with swala's #272.
// ponytail: a password field sets no `Frame.text_area`, so no input
// method takes its keys (none can type CJK into it), rather than being
// told it's one (zwp_text_input_v3 content purpose `password`, IBus's
// and fcitx's password purpose); its preedit is dropped too. Send the
// purpose when `Frame.text_area` carries one.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Event = @import("../platform/event.zig").Event;
const Interaction = @import("../core/input.zig").Interaction;
const measure = @import("../text/measure.zig");
const text_run = @import("../text/run.zig");
const hit = @import("../text/hit.zig");
const label = @import("label.zig");
const common = @import("common.zig");
const edit = @import("edit.zig");

/// How a text field is built.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`);
    /// its look (#952) the box's (with `frame`): `background`, `border`,
    /// `shadows`, `outline` its focused edge.
    style: Ui.Style = .{},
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
    /// Takes the wheel's scrolls over it (routed to it as its events),
    /// for a field that does something with them (a number field steps).
    scroll: bool = false,
    /// Hides the text (a password): a bullet is drawn per character, the
    /// semantic tree gets the bullets (`password_input`), copy, cut and
    /// undo are off, word moves go to the ends, and an input method's
    /// composing isn't shown.
    password: bool = false,
    /// Where edits are kept for undo (Ctrl+Z) and redo (Ctrl+Shift+Z,
    /// Ctrl+Y); none, no undo. The caller keeps it with the text and
    /// clears it when changing the text. Not used with `password`.
    history: ?*edit.TextHistory = null,
    /// Room kept free at the right end, in logical pixels, for a button
    /// drawn over the field (a combobox's arrow): no text or caret goes
    /// there.
    trailing: f32 = 0,
    /// Draws the field's box: background, border, focus ring. Off: only
    /// the text, for a field inside another's box (a multi-select's).
    frame: bool = true,
    /// Gives back the text as it was around each of this frame's events
    /// (`Result.texts`), for a caller that acts on the field's keys in
    /// order and needs the text at each: the field takes all of a
    /// frame's events before its caller sees them.
    texts: bool = false,
    /// Called with each key sent to the field (and its event's index)
    /// before the field acts on it, the text as it is then: for a caller
    /// whose keys edit the text too (a combobox's Escape, its picks), so
    /// its edits and the field's go in the order the keys came. The
    /// caret and anchor are kept within what it leaves.
    on_key: ?KeyHook = null,
    /// A search box (`search_input`, WAI-ARIA's searchbox) rather than a
    /// text field: `search_field.zig`'s.
    search: bool = false,
};

/// A caller's key handler, run by the field in event order (`Options.on_key`).
pub const KeyHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, n: usize, k: Event.Key) Error!void,

    /// What a hook fails with: what getting widget state fails with.
    pub const Error = error{ OutOfMemory, StateTypeMismatch };
};

/// What happened to the field this frame.
pub const Result = struct {
    /// The text changed.
    changed: bool = false,
    /// Enter was pressed.
    submitted: bool = false,
    /// The field's widget id (its keys, scrolls and focus).
    id: Id = .none,
    /// With `Options.texts`: `texts[0]` is the text before this frame,
    /// `texts[n + 1]` the text after event `n` (so `texts[n]` is the text
    /// event `n` met). Copies in the frame's arena, one slice shared by
    /// the events that left the text as it was; empty without the
    /// option.
    texts: []const []const u8 = &.{},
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
    /// A middle-click paste asked for the primary selection, still being
    /// read.
    primary_pending: bool = false,
    /// The selection last made the primary selection
    /// (`common.offerPrimary`).
    primary: u64 = 0,
    /// Pressed and held: pointer moves select.
    dragging: bool = false,
    /// Presses in a row (1 to 3: caret, word, all), when the last one
    /// came (the system's clock, ms) and where.
    clicks: u8 = 0,
    click_time: u32 = 0,
    click_at: [2]f32 = .{ 0, 0 },
    /// The caret's blink.
    blink: common.CaretBlink = .{},
};

/// How long the caret blinks after the last input (ms) before it holds
/// still (`common.blink_timeout_ms`).
pub const blink_timeout_ms = common.blink_timeout_ms;
/// How far (logical pixels) a second press may land from the first and
/// still count as a double click.
const click_slop = 3;
/// What a password field draws for each character: GTK's fallback
/// invisible char.
const bullet = "\u{2022}";

/// Selects all of field `id`'s text (as Ctrl+A does), so what's typed
/// next replaces it: for a field given the focus from code with its old
/// text in it (a search reopened).
pub fn selectAll(f: *Ui.Frame, id: Id) !void {
    const st = try f.state(State, id);
    st.anchor = 0;
    st.caret = std.math.maxInt(usize); // the end: clamped to the text next frame
}

/// Puts field `id`'s caret at the end of its text, nothing selected: for
/// a field whose text was just replaced (a number field stepped).
pub fn caretToEnd(f: *Ui.Frame, id: Id) !void {
    const st = try f.state(State, id);
    st.anchor = std.math.maxInt(usize);
    st.caret = std.math.maxInt(usize); // the end: clamped to the text next frame
}

/// The text as a field shows it: itself, or a bullet per character for
/// a password. Offsets in it are `shownAt` of the text's.
fn shownText(arena: std.mem.Allocator, text: []const u8, password: bool) error{OutOfMemory}![]const u8 {
    if (!password) return text;
    return masked(arena, text);
}

/// A bullet per character of `text` (a byte starting one: what
/// `edit.boundary` stops at).
fn masked(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    const n = chars(text, text.len);
    const out = try arena.alloc(u8, n * bullet.len);
    for (0..n) |k| @memcpy(out[k * bullet.len ..][0..bullet.len], bullet);
    return out;
}

/// The characters in `text[0..at]`.
fn chars(text: []const u8, at: usize) usize {
    var n: usize = 0;
    for (text[0..@min(at, text.len)], 0..) |b, k| n += @intFromBool(k == 0 or b & 0xc0 != 0x80);
    return n;
}

/// Byte `at` of the text as an offset in what's shown.
fn shownAt(text: []const u8, at: usize, password: bool) usize {
    return if (password) chars(text, at) * bullet.len else at;
}

/// An offset in what's shown as a byte of the text.
fn textAt(text: []const u8, at: usize, password: bool) usize {
    if (!password) return at;
    const want = at / bullet.len;
    var n: usize = 0;
    for (text, 0..) |b, k| if (k == 0 or b & 0xc0 != 0x80) {
        if (n == want) return k;
        n += 1;
    };
    return text.len;
}

/// Where a press at `x` (from the text's start) lands in `text`: the
/// caret nearest it, and the start of the cluster under it.
fn pointed(f: *Ui.Frame, text: []const u8, size: f32, x: f32, password: bool) error{OutOfMemory}![2]usize {
    const shown = try shownText(f.arena, text, password);
    const r = try f.textRun(f.faces, shown, size, .ltr);
    const place = hit.hit(r, shown, x);
    const p = place.at;
    // A trailing caret is the end of the cluster under `x`, whichever
    // way it runs.
    const under = if (place.trailing) prevCluster(shown, p) else p;
    return .{ textAt(text, p, password), textAt(text, under, password) };
}

/// An event's x in the space the field is laid out in (review of #997:
/// a transform around it, its style's own).
fn localX(f: *const Ui.Frame, x: f32, y: f32) f32 {
    return (f.layoutPoint(.{ .x = x, .y = y }) orelse return x).x;
}

/// A text field over `rect` (pixels) editing `text` (grown with `gpa`).
pub fn textInput(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, gpa: std.mem.Allocator, text: *std.ArrayList(u8), opts: Options) !Result {
    const id = f.id(src, opts.key);
    // A field shows no hover of its own: only a style's hover variant.
    // Its focused look whatever brought the focus, as its edge (#960).
    const was = f.interaction(id);
    const sty = try common.beginStyled(f, id, rect, opts.style, .{ .hover = was.hovered and !opts.disabled and opts.style.states.hover != null, .focused = was.focused and !opts.disabled, .disabled = opts.disabled }, .{});
    defer sty.end();
    // Its input never reaches debug clients (#943), disabled or not.
    if (opts.password) try f.sensitive.append(f.arena, id);
    const st = try f.state(State, id);
    const i: Interaction = if (opts.disabled) .{} else try f.interact(id, rect, .{ .click = true, .focus = true, .scroll = opts.scroll, .paste = true });
    if (i.hovered or i.active) f.cursor = .text;
    st.caret = boundary(text.items, st.caret);
    st.anchor = boundary(text.items, st.anchor);

    var ed: Editor = .{ .f = f, .gpa = gpa, .text = text, .st = st, .max_len = opts.max_len, .password = opts.password, .history = if (opts.password) null else opts.history };
    const size = f.theme.text_sizes.body * f.scale;
    const x0 = textX(f, rect);
    // Input this frame: the caret shows, its blink starts over.
    var input = false;
    // A middle click focused it this frame.
    var took_focus = false;
    // Events in the order they came: a click then typing types where the
    // click put the caret. The pointer: a press on the field places the
    // caret (Shift: moves it, keeping the anchor), a second selects the
    // word, a third all; moves while it is held select.
    const texts: []([]const u8) = if (opts.texts) try f.arena.alloc([]const u8, f.events.len + 1) else &.{};
    if (opts.texts) texts[0] = try f.arena.dupe(u8, text.items);
    for (f.events, 0..) |e, n| {
        switch (e) {
            .pointer_button => |b| if (b.button == .left) {
                const on_field = if (f.targets.len == f.events.len) f.targets[n] == id and id != .none else i.pressed;
                if (b.pressed and on_field and f.faces.len > 0) {
                    input = true;
                    ed.seal();
                    const near = click_slop * f.scale;
                    const again = st.clicks > 0 and b.time != 0 and b.time -% st.click_time <= common.doubleClickMs(f) and
                        @abs(b.x - st.click_at[0]) <= near and @abs(b.y - st.click_at[1]) <= near;
                    st.clicks = if (again) st.clicks % 3 + 1 else 1;
                    st.click_time = b.time;
                    st.click_at = .{ b.x, b.y };
                    const at = try pointed(f, text.items, size, localX(f, b.x, b.y) - x0 + st.scroll, opts.password);
                    // ponytail: a drag after a double or triple click leaves
                    // the selection (GTK grows it by words); add when asked.
                    st.dragging = st.clicks == 1;
                    switch (st.clicks) {
                        1 => ed.move(at[0], b.mods.shift),
                        // A password's words aren't shown: all of it.
                        2 => if (opts.password) ed.selectAll() else {
                            const w = edit.wordAround(text.items, at[1]);
                            st.anchor = w[0];
                            st.caret = w[1];
                        },
                        else => ed.selectAll(),
                    }
                } else if (!b.pressed) st.dragging = false;
            } else if (!opts.disabled and f.faces.len > 0 and common.middlePressed(f, n, id, i)) {
                // A middle-click paste: the primary selection at the point,
                // the field focused (as GTK), the clipboard left alone.
                // ponytail: the caret moves to the point, so a click inside
                // the selection doesn't paste over it as GTK's does; keep
                // the selection when the point is in it if someone asks.
                input = true;
                took_focus = true;
                f.focus(id); // routing already did (`Sense.paste`), unless built by hand
                ed.move((try pointed(f, text.items, size, localX(f, b.x, b.y) - x0 + st.scroll, opts.password))[0], false);
                if (try f.pastePrimary()) |s| {
                    if (try ed.pasted(s)) ed.result.changed = true;
                } else st.primary_pending = true;
            },
            .pointer_motion => |m| if (st.dragging and f.faces.len > 0) {
                st.caret = (try pointed(f, text.items, size, localX(f, m.x, m.y) - x0 + st.scroll, opts.password))[0];
            },
            .pointer_leave => st.dragging = false,
            // The rest go to the field focused when each came (a Tab between
            // typed texts moves the rest on).
            else => if (!opts.disabled and common.sentTo(f, n, id, i)) switch (e) {
                // Committed text: the preedit event before it (empty, or the
                // next composition begun) has already set the preedit.
                .text => |t| {
                    input = true;
                    if (try ed.insert(t.slice())) ed.result.changed = true;
                },
                // A password's composing isn't shown: it would show the text.
                .preedit => |p| if (!opts.password) {
                    input = true;
                    st.preedit = p;
                },
                // The event doesn't say which read is in: each waits until
                // its own gives text.
                // ponytail: a read that ends with no text keeps its paste
                // waiting until the field loses focus; a paste event naming
                // its selection would end it at once.
                .paste => {
                    if (st.paste_pending) if (try f.paste()) |s| {
                        st.paste_pending = false;
                        if (try ed.pasted(s)) ed.result.changed = true;
                    };
                    if (st.primary_pending) if (try f.pastePrimary()) |s| {
                        st.primary_pending = false;
                        if (try ed.pasted(s)) ed.result.changed = true;
                    };
                },
                .key => |k| if (k.pressed) {
                    input = true;
                    if (opts.on_key) |h| {
                        try h.call(h.ctx, n, k);
                        st.caret = boundary(text.items, st.caret);
                        st.anchor = boundary(text.items, st.anchor);
                    }
                    try ed.key(k);
                },
                else => {},
            },
        }
        if (opts.texts) texts[n + 1] = if (std.mem.eql(u8, texts[n], text.items)) texts[n] else try f.arena.dupe(u8, text.items);
    }
    if (!i.active) st.dragging = false;
    // A selection made (not mid-drag) is the primary selection; a
    // password's never is.
    if (i.focused and !opts.password and !st.dragging) {
        try common.offerPrimary(f, &st.primary, ed.selected(), @min(st.caret, st.anchor));
    }
    if (opts.password) st.preedit = .{}; // one from before it was a password
    if (!i.focused and !took_focus) {
        st.preedit = .{};
        st.paste_pending = false;
        st.primary_pending = false;
    }
    st.blink.track(f, i.focused or took_focus, input);

    const shown = try shownText(f.arena, text.items, opts.password);
    try f.describe(.{
        .id = if (opts.disabled) .none else id,
        .role = if (opts.password) .password_input else if (opts.search) .search_input else .text_input,
        .label = if (opts.label.len > 0) opts.label else opts.placeholder,
        .value = shown,
        .bounds = rect,
        .disabled = opts.disabled,
        .caret = .of(shownAt(text.items, st.caret, opts.password), shownAt(text.items, st.anchor, opts.password), shown.len),
    });
    try draw(f, rect, i, st, text.items, shown, opts, sty.look);
    ed.result.id = id;
    ed.result.texts = texts;
    return ed.result;
}

/// Where the text starts across `rect`, before scrolling.
fn textX(f: *const Ui.Frame, rect: Rect) f32 {
    return rect.x + @round(f.theme.spacing.md * f.scale);
}

/// Pointer, scrolling and drawing; `shown` is the text as drawn (bullets
/// for a password).
fn draw(f: *Ui.Frame, rect: Rect, i: Interaction, st: *State, text: []const u8, shown_text: []const u8, opts: Options, look: common.Look) error{OutOfMemory}!void {
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    const edge = @max(1, @round(f.scale));
    if (opts.frame) {
        // Disabled, the theme's fill: it looks disabled.
        try common.paintBox(f, rect, .all(radius), look.unless(opts.disabled), if (opts.disabled) c.surface else c.background);
        if (look.border == null) try f.draw(.{ .border = .{ .bounds = rect, .color = c.border, .width = edge, .radius = .all(radius) } });
        if (i.focused) try common.focusEdgeWith(f, rect, radius, look.outline);
    }
    if (f.faces.len == 0) return;

    const size = f.theme.text_sizes.body * f.scale;
    const x0 = textX(f, rect);
    const kept = @min(rect.w, @max(0, @round(opts.trailing * f.scale)));
    const inner_w = @max(0, rect.w - kept - 2 * (x0 - rect.x));
    const caret_in = shownAt(text, st.caret, opts.password);
    const anchor_in = shownAt(text, st.anchor, opts.password);
    // The preedit goes in at the caret, for show.
    const pre = st.preedit.slice();
    const shown = if (pre.len == 0) shown_text else try std.mem.concat(f.arena, u8, &.{ shown_text[0..caret_in], pre, shown_text[caret_in..] });
    const caret_at = caret_in + if (pre.len == 0) 0 else @as(usize, st.preedit.cursor orelse st.preedit.len);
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
    try f.draw(.{ .push_clip = .{ .x = rect.x + edge, .y = rect.y + edge, .w = @max(0, rect.w - kept - 2 * edge), .h = @max(0, rect.h - 2 * edge) } });
    if (pre.len == 0 and caret_in != anchor_in) {
        for (try hit.selection(f.arena, r, shown, anchor_in, caret_in)) |sp| {
            const color = if (i.focused) c.selection else c.selection_unfocused;
            try f.draw(.{ .rect = .{ .bounds = .{ .x = ox + sp.x0, .y = top, .w = sp.x1 - sp.x0, .h = glyphs_h }, .color = color } });
        }
    }
    if (shown.len == 0) {
        try label.draw(f, .{ .x = x0, .y = rect.y, .w = inner_w, .h = rect.h }, opts.placeholder, .{ .color = c.text_muted });
    } else {
        try text_run.draw(&f.list, f.arena, r, ox, baseline, if (opts.disabled) c.text_muted else c.text);
    }
    if (pre.len > 0) {
        const a = ox + hit.caretX(r, shown, caret_in);
        const b = ox + hit.caretX(r, shown, caret_in + pre.len);
        const y = baseline + @round(2 * f.scale) + edge / 2;
        try f.draw(.{ .line = .{ .from = .{ .x = a, .y = y }, .to = .{ .x = b, .y = y }, .width = edge, .color = c.text } });
    }
    const caret: Rect = .{ .x = @round(ox + cx), .y = top, .w = caret_w, .h = glyphs_h };
    if (i.focused and st.blink.shown(f, caret_in != anchor_in)) try f.draw(.{ .rect = .{ .bounds = caret, .color = c.caret } });
    try f.draw(.pop_clip);
    // #937 review: a password's keys go to no input method (as GTK's
    // and Qt's IM modules go direct for a password purpose): none is told
    // it has a caret, so Wayland's text-input, XIM and fcitx/IBus leave it.
    // Where the caret is drawn (#954): through the transforms open here.
    if (i.focused and !opts.password) {
        const drawn = f.drawnRect(caret);
        f.text_area = .{ .x = drawn.x, .y = drawn.y, .w = drawn.w, .h = drawn.h };
    }
}

/// The edits one frame's keys and text make.
const Editor = struct {
    f: *Ui.Frame,
    gpa: std.mem.Allocator,
    text: *std.ArrayList(u8),
    st: *State,
    max_len: usize,
    /// The text is hidden: no copy, cut or word moves.
    password: bool = false,
    /// Where edits go for undo; null for none (and for a password).
    history: ?*edit.TextHistory = null,
    result: Result = .{},

    fn selected(ed: *const Editor) []const u8 {
        return ed.text.items[@min(ed.st.caret, ed.st.anchor)..@max(ed.st.caret, ed.st.anchor)];
    }

    /// The word being typed ends: the next edit is undone on its own.
    fn seal(ed: *Editor) void {
        if (ed.history) |h| h.seal();
    }

    /// Moves the caret to `to`; without `extend` the selection goes.
    fn move(ed: *Editor, to: usize, extend: bool) void {
        ed.st.caret = to;
        if (!extend) ed.st.anchor = to;
        ed.seal();
    }

    fn selectAll(ed: *Editor) void {
        ed.move(0, false);
        ed.move(ed.text.items.len, true);
    }

    /// The word edge before (`left`) or after `at`; a password's words
    /// aren't shown, so its ends (as GTK).
    fn word(ed: *const Editor, at: usize, left: bool) usize {
        const t = ed.text.items;
        if (ed.password) return if (left) 0 else t.len;
        return if (left) wordLeft(t, at) else wordRight(t, at);
    }

    fn key(ed: *Editor, k: Event.Key) error{OutOfMemory}!void {
        const m = k.mods;
        if (m.alt or m.super) return;
        const t = ed.text.items;
        const st = ed.st;
        const has_sel = st.caret != st.anchor;
        switch (k.sym) {
            .left, .right => {
                const left = k.sym == .left;
                if (has_sel and !m.shift) {
                    ed.move(if (left) @min(st.caret, st.anchor) else @max(st.caret, st.anchor), false);
                } else {
                    const to = if (m.ctrl) ed.word(st.caret, left) else if (left) prevCluster(t, st.caret) else nextCluster(t, st.caret);
                    ed.move(to, m.shift);
                }
            },
            .home => ed.move(0, m.shift),
            .end => ed.move(t.len, m.shift),
            .backspace, .delete => {
                const before: edit.TextHistory.Caret = .{ .caret = st.caret, .anchor = st.anchor };
                if (!has_sel) {
                    const back = k.sym == .backspace;
                    st.anchor = if (m.ctrl) ed.word(st.caret, back) else if (back) prevCluster(t, st.caret) else nextCluster(t, st.caret);
                }
                if (try ed.replaceFrom("", before)) ed.result.changed = true;
            },
            .a => if (m.ctrl) ed.selectAll(),
            // A password never leaves the field.
            .c => if (m.ctrl and has_sel and !ed.password) {
                _ = try ed.f.copy(ed.selected());
            },
            // Cut deletes only what reached the clipboard.
            .x => if (m.ctrl and has_sel and !ed.password) {
                if (try ed.f.copy(ed.selected()) == .published and try ed.replace("")) ed.result.changed = true;
            },
            .v => if (m.ctrl) {
                if (try ed.f.paste()) |s| {
                    if (try ed.pasted(s)) ed.result.changed = true;
                } else st.paste_pending = true;
            },
            .z => if (m.ctrl) try ed.undo(!m.shift),
            .y => if (m.ctrl) try ed.undo(false),
            .enter => ed.result.submitted = true,
            else => {},
        }
    }

    /// Undoes (or redoes) the history's last edit.
    fn undo(ed: *Editor, back: bool) error{OutOfMemory}!void {
        const h = ed.history orelse return;
        const to = (if (back) try h.undo(ed.gpa, ed.text) else try h.redo(ed.gpa, ed.text)) orelse return;
        ed.st.caret = boundary(ed.text.items, to.caret);
        ed.st.anchor = boundary(ed.text.items, to.anchor);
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
        if (ed.history) |h| try h.record(lo, ed.text.items[lo..hi], s, before);
        ed.text.replaceRangeAssumeCapacity(lo, hi - lo, s);
        ed.st.caret = lo + s.len;
        ed.st.anchor = ed.st.caret;
        return true;
    }

    /// A paste: an edit of its own for undo, never joined to typing.
    fn pasted(ed: *Editor, s: []const u8) error{OutOfMemory}!bool {
        ed.seal();
        defer ed.seal();
        return ed.insert(s);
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
        return ed.replace(s);
    }
};

/// `s` without control characters: newlines (also "\r\n") and tabs
/// become spaces, a lone "\r" (Enter typed as text) and the rest go.
fn clean(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]u8 {
    return edit.clean(arena, s, .spaces);
}

const boundary = edit.boundary;
const prevCluster = edit.prevCluster;
const nextCluster = edit.nextCluster;
const wordLeft = edit.wordLeft;
const wordRight = edit.wordRight;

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
    prim: t_ui.FakeClipboard = .{},
    f: Ui.Frame = undefined,
    opts: Options = .{},
    last: Result = .{},
    history: edit.TextHistory = .init(testing.allocator),
    /// Whether the window is focused.
    window_focused: bool = true,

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
        fd.history.deinit();
        fd.clip.deinit();
        fd.prim.deinit();
        fd.t.deinit();
    }

    /// Builds a frame with the field in it.
    fn frame(fd: *Field) !void {
        fd.f = try fd.t.frame(300, 100, 1);
        fd.f.clipboard = fd.clip.clipboard();
        fd.f.primary = fd.prim.clipboard();
        fd.f.focused = fd.window_focused;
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

    /// A left press and release at `x` at `time` (ms), with `mods`.
    fn press(fd: *Field, x: f32, time: u32, mods: @import("../platform/key.zig").Mods) !void {
        fd.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = 20 } });
        fd.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = 20, .time = time, .mods = mods } });
        fd.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = 20, .time = time + 30, .mods = mods } });
        try fd.frame();
    }

    /// The caret's rect drawn this frame, if it is.
    fn caretShown(fd: *Field) bool {
        const want = fd.f.theme.colors.caret;
        for (fd.f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, want)) return true;
        return false;
    }

    fn st(fd: *Field) *State {
        return fd.f.state(State, fd.f.id(here, 0)) catch unreachable;
    }

    /// The x on screen of byte `i` of the text, scrolled.
    fn xOf(fd: *Field, i: usize) f32 {
        return textX(&fd.f, box) + measure.width(&fd.t.faces, fd.text.items[0..i], 14);
    }
};

test "#648: a label and a field in a Ui with no faces take typing and clicks without a panic" {
    var fd: Field = .{};
    try fd.t.init();
    defer fd.deinit();
    fd.t.ui.faces = &.{};
    try fd.frame();
    try @import("label.zig").label(&fd.f, .{ .x = 10, .y = 50, .w = 200, .h = 20 }, "Name", .{});
    t_ui.click(&fd.t.ui, box.x + 2, box.y + 2);
    try fd.frame();
    try fd.typed("héllo");
    try fd.key(.left);
    try fd.key(.home);
    try testing.expectEqualStrings("héllo", fd.text.items);
}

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

test "texts: the text before the frame and after each of its events, shared while unchanged" {
    var fd: Field = undefined;
    try fd.init("a"); // caret at the start
    defer fd.deinit();
    try fd.typed("b");
    try testing.expectEqual(0, fd.last.texts.len); // off unless asked
    fd.opts.texts = true;
    t_ui.typeText(&fd.t.ui, "x");
    t_ui.key(&fd.t.ui, .left);
    t_ui.key(&fd.t.ui, .delete);
    try fd.frame();
    const ts = fd.last.texts;
    try testing.expectEqual(4, ts.len);
    try testing.expectEqualStrings("ba", ts[0]);
    try testing.expectEqualStrings("bxa", ts[1]);
    try testing.expectEqualStrings("bxa", ts[2]);
    try testing.expectEqual(ts[1].ptr, ts[2].ptr); // the left arrow changed nothing
    try testing.expectEqualStrings("ba", ts[3]);
    try testing.expectEqualStrings("ba", fd.text.items);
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

/// A middle press and release at `x`.
fn middleClick(ui: *Ui, x: f32, y: f32) void {
    ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = x, .y = y } });
    ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = false, .x = x, .y = y } });
}

test "a selection becomes the primary selection once made, not mid-drag, and only when it changes" {
    var fd: Field = undefined;
    try fd.init("hello world");
    defer fd.deinit();
    fd.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = fd.xOf(1), .y = 20 } });
    try fd.frame();
    fd.t.ui.addEvent(.{ .pointer_motion = .{ .x = fd.xOf(5), .y = 20 } });
    try fd.frame();
    try testing.expectEqual(0, fd.prim.sets); // still dragging
    fd.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = fd.xOf(5), .y = 20 } });
    try fd.frame();
    try testing.expectEqualStrings("ello", fd.prim.text.items);
    try testing.expectEqual(1, fd.prim.sets);
    try fd.frame();
    try testing.expectEqual(1, fd.prim.sets); // the same selection: not again
    try fd.keyWith(.right, .{ .shift = true });
    try testing.expectEqualStrings("ello ", fd.prim.text.items);
    try testing.expectEqual(0, fd.clip.sets); // the clipboard is another thing
    // Collapsed, then the same text selected again: set again (another
    // app may have taken it meanwhile).
    try fd.key(.home);
    try fd.keyWith(.end, .{ .shift = true });
    try fd.key(.home);
    try fd.keyWith(.end, .{ .shift = true });
    try testing.expectEqualStrings("hello world", fd.prim.text.items);
    try testing.expectEqual(4, fd.prim.sets);
}

test "a password field never sets the primary selection, however its text is selected" {
    var fd: Field = undefined;
    try fd.init("secret");
    defer fd.deinit();
    fd.opts.password = true;
    try fd.keyWith(.a, .{ .ctrl = true });
    try fd.keyWith(.left, .{ .shift = true });
    try fd.press(fd.xOf(2), 1000, .{});
    try fd.press(fd.xOf(2), 1100, .{}); // a double click: all of it
    try testing.expectEqual(6, @max(fd.st().caret, fd.st().anchor) - @min(fd.st().caret, fd.st().anchor));
    fd.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = fd.xOf(0), .y = 20 } });
    fd.t.ui.addEvent(.{ .pointer_motion = .{ .x = fd.xOf(4), .y = 20 } });
    fd.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = fd.xOf(4), .y = 20 } });
    try fd.frame();
    try testing.expectEqual(0, fd.prim.sets);
    try testing.expectEqual(0, fd.clip.sets);
}

test "a middle click pastes the primary selection where it lands and focuses the field; the clipboard stays" {
    var fd: Field = undefined;
    try fd.init("hello world");
    defer fd.deinit();
    try fd.clip.text.appendSlice(testing.allocator, "CLIP");
    try fd.prim.text.appendSlice(testing.allocator, "X\n");
    t_ui.click(&fd.t.ui, 290, 90); // off the field: unfocused
    try fd.frame();
    try testing.expect(!fd.f.interaction(fd.f.id(here, 0)).focused);
    middleClick(&fd.t.ui, fd.xOf(5), 20);
    try fd.frame();
    try testing.expectEqualStrings("helloX  world", fd.text.items); // the newline a space, as typed
    try testing.expect(fd.last.changed);
    try testing.expectEqual(7, fd.st().caret);
    try fd.frame();
    try testing.expect(fd.f.interaction(fd.f.id(here, 0)).focused);
    try testing.expectEqualStrings("CLIP", fd.clip.text.items);
    try testing.expectEqual(0, fd.prim.sets); // nothing selected by it

    // Still being read: it goes in when the paste event says so.
    fd.prim.pending = true;
    middleClick(&fd.t.ui, fd.xOf(0), 20);
    try fd.frame();
    try testing.expectEqualStrings("helloX  world", fd.text.items);
    fd.prim.pending = false;
    fd.t.ui.addEvent(.paste);
    try fd.frame();
    try testing.expectEqualStrings("X helloX  world", fd.text.items);
    fd.t.ui.addEvent(.paste); // once only
    try fd.frame();
    try testing.expectEqualStrings("X helloX  world", fd.text.items);

    // Disabled: nothing.
    fd.opts.disabled = true;
    middleClick(&fd.t.ui, fd.xOf(0), 20);
    try fd.frame();
    try testing.expectEqualStrings("X helloX  world", fd.text.items);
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

test "with a history, Ctrl+Z undoes typing, deletes, cuts and pastes; Ctrl+Shift+Z and Ctrl+Y redo" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    fd.opts.history = &fd.history;
    try fd.typed("one");
    try fd.typed(" ");
    try fd.typed("two"); // two edits: "one " and "two"
    try fd.keyWith(.backspace, .{ .ctrl = true });
    try testing.expectEqualStrings("one ", fd.text.items);
    try fd.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("one two", fd.text.items);
    try testing.expect(fd.last.changed);
    try testing.expectEqual(7, fd.st().caret);
    try fd.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("one ", fd.text.items);
    try fd.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("", fd.text.items);
    try fd.keyWith(.z, .{ .ctrl = true }); // nothing left
    try testing.expect(!fd.last.changed);
    try fd.keyWith(.z, .{ .ctrl = true, .shift = true });
    try testing.expectEqualStrings("one ", fd.text.items);
    try fd.keyWith(.y, .{ .ctrl = true });
    try testing.expectEqualStrings("one two", fd.text.items);
    try testing.expectEqual(7, fd.st().caret);
    // A cut and a paste over a selection are edits too.
    try fd.keyWith(.left, .{ .ctrl = true, .shift = true });
    try fd.keyWith(.x, .{ .ctrl = true });
    try testing.expectEqualStrings("one ", fd.text.items);
    try fd.keyWith(.v, .{ .ctrl = true });
    try fd.keyWith(.v, .{ .ctrl = true });
    try testing.expectEqualStrings("one twotwo", fd.text.items);
    try fd.keyWith(.z, .{ .ctrl = true });
    try fd.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("one ", fd.text.items);
    try fd.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("one two", fd.text.items);
    // The selection comes back with what the cut took.
    try testing.expectEqual(4, @min(fd.st().caret, fd.st().anchor));
    try testing.expectEqual(7, @max(fd.st().caret, fd.st().anchor));
}

test "a caret move ends the word being typed: undo takes back only what came after" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    fd.opts.history = &fd.history;
    try fd.typed("ab");
    try fd.key(.left);
    try fd.typed("c");
    try testing.expectEqualStrings("acb", fd.text.items);
    try fd.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("ab", fd.text.items);
}

test "without a history Ctrl+Z changes nothing" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    try fd.typed("ab");
    try fd.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("ab", fd.text.items);
    try testing.expect(!fd.last.changed);
}

test "an edit that runs out of memory leaves the text and its history as they were" {
    var fd: Field = undefined;
    try fd.init("ab");
    defer fd.deinit();
    try fd.key(.end);
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    // The text has no room to spare: growing it fails first.
    fd.text.clearAndFree(testing.allocator);
    try fd.text.ensureTotalCapacityPrecise(testing.allocator, 2);
    fd.text.appendSliceAssumeCapacity("ab");
    var ed: Editor = .{ .f = &fd.f, .gpa = failing.allocator(), .text = &fd.text, .st = fd.st(), .max_len = std.math.maxInt(usize), .history = &fd.history };
    try testing.expectError(error.OutOfMemory, ed.insert("a longer piece"));
    try testing.expectEqualStrings("ab", fd.text.items);
    try testing.expectEqual(0, fd.history.edits.items.len);
    // The history failing to grow leaves the text alone too.
    var history_fails: edit.TextHistory = .init(failing.allocator());
    defer history_fails.deinit();
    ed.gpa = testing.allocator;
    ed.history = &history_fails;
    try testing.expectError(error.OutOfMemory, ed.insert("cd"));
    try testing.expectEqualStrings("ab", fd.text.items);
}

test "a double click selects the word under it, a triple click the whole line; slow clicks don't" {
    var fd: Field = undefined;
    try fd.init("hello big world");
    defer fd.deinit();
    const x = fd.xOf(7); // inside "big"
    try fd.press(x, 1000, .{});
    try fd.press(x, 1200, .{});
    try testing.expectEqual(6, @min(fd.st().caret, fd.st().anchor));
    try testing.expectEqual(9, @max(fd.st().caret, fd.st().anchor));
    try fd.press(x, 1400, .{});
    try testing.expectEqual(0, fd.st().anchor);
    try testing.expectEqual(15, fd.st().caret);
    // A fourth starts over: a caret.
    try fd.press(x, 1600, .{});
    try testing.expectEqual(fd.st().anchor, fd.st().caret);
    // Too slow (past the desktop's double-click time), or unknown times.
    fd.t.ui.system.double_click_ms = 100;
    try fd.press(x, 3000, .{});
    try fd.press(x, 3200, .{});
    try testing.expectEqual(fd.st().anchor, fd.st().caret);
    try fd.press(x, 0, .{});
    try fd.press(x, 0, .{});
    try testing.expectEqual(fd.st().anchor, fd.st().caret);
    // Far apart: two clicks, not a double one.
    try fd.press(fd.xOf(1), 5000, .{});
    try fd.press(fd.xOf(13), 5050, .{});
    try testing.expectEqual(fd.st().anchor, fd.st().caret);
}

test "a double click between words selects the space there" {
    var fd: Field = undefined;
    try fd.init("ab   cd");
    defer fd.deinit();
    const x = fd.xOf(3);
    try fd.press(x, 1000, .{});
    try fd.press(x, 1100, .{});
    try testing.expectEqual(2, @min(fd.st().caret, fd.st().anchor));
    try testing.expectEqual(5, @max(fd.st().caret, fd.st().anchor));
}

test "Shift+click extends the selection from its anchor" {
    var fd: Field = undefined;
    try fd.init("hello world");
    defer fd.deinit();
    try fd.press(fd.xOf(2), 1000, .{});
    try fd.press(fd.xOf(8), 5000, .{ .shift = true });
    try testing.expectEqual(2, fd.st().anchor);
    try testing.expectEqual(8, fd.st().caret);
    try fd.press(fd.xOf(1), 9000, .{ .shift = true });
    try testing.expectEqual(2, fd.st().anchor);
    try testing.expectEqual(1, fd.st().caret);
}

test "a password field draws a bullet per character and tells the tree only bullets" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    fd.opts.password = true;
    try fd.typed("pä👍");
    try testing.expectEqualStrings("pä👍", fd.text.items);
    var glyph: ?u16 = null;
    var n: usize = 0;
    for (fd.f.list.commands.items) |c| if (c == .glyph) {
        if (glyph) |g| try testing.expectEqual(g, c.glyph.id);
        glyph = c.glyph.id;
        n += 1;
    };
    try testing.expectEqual(3, n);
    const node = fd.f.semantics.nodes.items[0];
    try testing.expectEqual(.password_input, node.role);
    try testing.expectEqualStrings("•••", node.value);
    // The caret in the bullets: after the second.
    try fd.key(.left);
    try testing.expectEqual(6, fd.f.semantics.nodes.items[0].caret.?.at);
}

test "a password field refuses copy and cut, keeps no history, and word moves go to the ends" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    fd.opts.password = true;
    fd.opts.history = &fd.history;
    try fd.typed("secret pass");
    try fd.keyWith(.a, .{ .ctrl = true });
    try fd.keyWith(.c, .{ .ctrl = true });
    try fd.keyWith(.x, .{ .ctrl = true });
    try testing.expectEqualStrings("", fd.clip.text.items);
    try testing.expectEqualStrings("secret pass", fd.text.items);
    try testing.expectEqual(0, fd.history.edits.items.len);
    try fd.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("secret pass", fd.text.items);
    try fd.key(.end);
    try fd.keyWith(.left, .{ .ctrl = true });
    try testing.expectEqual(0, fd.st().caret);
    try fd.keyWith(.right, .{ .ctrl = true });
    try testing.expectEqual(11, fd.st().caret);
    try fd.keyWith(.backspace, .{ .ctrl = true });
    try testing.expectEqualStrings("", fd.text.items);
    // Pasting in still works.
    try fd.clip.text.appendSlice(testing.allocator, "pw");
    try fd.keyWith(.v, .{ .ctrl = true });
    try testing.expectEqualStrings("pw", fd.text.items);
}

test "a password field shows no input method composing, but takes what it commits" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    fd.opts.password = true;
    try fd.frame();
    // Focused, it tells no input method of a caret: none takes its keys.
    try testing.expect(fd.f.text_area == null);
    fd.t.ui.addEvent(.{ .preedit = .init("ka", 2) });
    try fd.frame();
    try testing.expectEqual(0, t_ui.glyphs(&fd.f));
    try testing.expect(t_ui.first(&fd.f, .line) == null);
    fd.t.ui.addEvent(.{ .preedit = .init("", null) });
    t_ui.typeText(&fd.t.ui, "か");
    try fd.frame();
    try testing.expectEqualStrings("か", fd.text.items);
    try testing.expectEqual(1, t_ui.glyphs(&fd.f));
}

test "a password field's double click selects it all: words aren't shown" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    fd.opts.password = true;
    try fd.typed("ab cd");
    try fd.press(fd.xOf(1), 1000, .{});
    try fd.press(fd.xOf(1), 1100, .{});
    try testing.expectEqual(0, @min(fd.st().caret, fd.st().anchor));
    try testing.expectEqual(5, @max(fd.st().caret, fd.st().anchor));
}

test "the caret blinks at the desktop's pace, asking for a frame at each change" {
    var fd: Field = undefined;
    try fd.init("ab");
    defer fd.deinit();
    fd.t.ui.system.caret_blink_ms = 1000;
    fd.t.ui.clock_ms = 10_000;
    try fd.typed("c"); // input: the blink starts over, on
    try testing.expect(fd.caretShown());
    try testing.expectEqual(500, fd.f.redraw_in.?);
    fd.t.ui.clock_ms = 10_500;
    try fd.frame();
    try testing.expect(!fd.caretShown());
    try testing.expectEqual(500, fd.f.redraw_in.?);
    fd.t.ui.clock_ms = 10_700;
    try fd.frame();
    try testing.expect(!fd.caretShown());
    try testing.expectEqual(300, fd.f.redraw_in.?);
    // A key shows it at once.
    try fd.key(.left);
    try testing.expect(fd.caretShown());
    try testing.expectEqual(500, fd.f.redraw_in.?);
}

test "the caret stops blinking after 10 s without input, asking for no more frames" {
    var fd: Field = undefined;
    try fd.init("ab");
    defer fd.deinit();
    fd.t.ui.system.caret_blink_ms = 1000;
    fd.t.ui.clock_ms = 1000;
    try fd.typed("c");
    fd.t.ui.clock_ms = 10_800; // 9.8 s on: the next change is cut to the 10 s
    try fd.frame();
    try testing.expectEqual(200, fd.f.redraw_in.?);
    fd.t.ui.clock_ms = 11_000;
    try fd.frame();
    try testing.expect(fd.caretShown());
    try testing.expectEqual(null, fd.f.redraw_in);
}

test "the caret holds still when the desktop turns blinking off, the window isn't focused, or text is selected" {
    var fd: Field = undefined;
    try fd.init("ab");
    defer fd.deinit();
    fd.t.ui.system.caret_blink = false;
    fd.t.ui.clock_ms = 500;
    try fd.typed("c");
    fd.t.ui.clock_ms = 1100;
    try fd.frame();
    try testing.expect(fd.caretShown());
    try testing.expectEqual(null, fd.f.redraw_in);
    fd.t.ui.system.caret_blink = null; // the default: blinks
    try fd.frame();
    try testing.expect(fd.f.redraw_in != null);
    fd.window_focused = false;
    try fd.frame();
    try testing.expectEqual(null, fd.f.redraw_in);
    fd.window_focused = true;
    try fd.keyWith(.left, .{ .shift = true });
    try testing.expectEqual(null, fd.f.redraw_in);
    // Unfocused field: no caret, no frames.
    try fd.key(.right);
    t_ui.click(&fd.t.ui, 290, 90);
    try fd.frame();
    try testing.expect(!fd.caretShown());
    try testing.expectEqual(null, fd.f.redraw_in);
}

test "a password field places clicks among its bullets, and bad UTF-8 is fine" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    fd.opts.password = true;
    try fd.typed("héllo");
    const w = measure.width(&fd.t.faces, bullet, 14);
    try fd.press(textX(&fd.f, box) + 2 * w, 1000, .{});
    try testing.expectEqual(3, fd.st().caret); // after "hé"
    try testing.expectEqual(6, fd.f.semantics.nodes.items[0].caret.?.at);
    fd.text.clearRetainingCapacity();
    try fd.text.appendSlice(testing.allocator, "\x80a\xffb\x80");
    try fd.frame();
    try testing.expectEqualStrings("••••", fd.f.semantics.nodes.items[0].value);
    try fd.key(.end);
    try fd.key(.backspace);
    try fd.key(.home);
    try fd.key(.delete);
    try testing.expectEqualStrings("a\xffb", fd.text.items);
}

test "#499: a double click on the left half of a right-to-left letter selects its word, not the space after it" {
    var fd: Field = undefined;
    try fd.init("אב גד");
    defer fd.deinit();
    // Shown right to left: ד ג, the space, then ב א; ב starts after "גד ".
    const x = textX(&fd.f, box) + measure.width(&fd.t.faces, "גד ", 14) + measure.width(&fd.t.faces, "ב", 14) / 4;
    try fd.press(x, 1000, .{});
    try fd.press(x, 1100, .{});
    try testing.expectEqual(0, @min(fd.st().caret, fd.st().anchor));
    try testing.expectEqual(4, @max(fd.st().caret, fd.st().anchor));
}

test "#499: a password field drops a preedit it had before it became one" {
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    fd.t.ui.addEvent(.{ .preedit = .init("ka", 2) });
    try fd.frame();
    try testing.expectEqualStrings("ka", fd.st().preedit.slice());
    fd.opts.password = true;
    try fd.frame();
    try testing.expectEqual(0, fd.st().preedit.len);
    try testing.expectEqual(0, t_ui.glyphs(&fd.f));
}

test "#499: a clipboard paste and a middle-click paste read at once each go in when their own read is" {
    for ([_]bool{ true, false }) |clip_first| {
        var fd: Field = undefined;
        try fd.init("");
        defer fd.deinit();
        try fd.clip.text.appendSlice(testing.allocator, "C");
        try fd.prim.text.appendSlice(testing.allocator, "P");
        fd.clip.pending = true;
        fd.prim.pending = true;
        try fd.keyWith(.v, .{ .ctrl = true });
        middleClick(&fd.t.ui, fd.xOf(0), 20);
        try fd.frame();
        if (clip_first) fd.clip.pending = false else fd.prim.pending = false;
        fd.t.ui.addEvent(.paste);
        try fd.frame();
        try testing.expectEqualStrings(if (clip_first) "C" else "P", fd.text.items);
        fd.clip.pending = false;
        fd.prim.pending = false;
        fd.t.ui.addEvent(.paste);
        try fd.frame();
        try testing.expectEqual(2, fd.text.items.len);
    }
    // Both in by one paste event: both go in.
    var fd: Field = undefined;
    try fd.init("");
    defer fd.deinit();
    try fd.clip.text.appendSlice(testing.allocator, "C");
    try fd.prim.text.appendSlice(testing.allocator, "P");
    fd.clip.pending = true;
    fd.prim.pending = true;
    try fd.keyWith(.v, .{ .ctrl = true });
    middleClick(&fd.t.ui, fd.xOf(0), 20);
    try fd.frame();
    fd.clip.pending = false;
    fd.prim.pending = false;
    fd.t.ui.addEvent(.paste);
    try fd.frame();
    try testing.expectEqualStrings("CP", fd.text.items);
}

test "#427: room kept at the end holds no text or caret; a field without a frame draws no box" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "a long line of text, far wider than the field");
    const rect: Rect = .{ .x = 0, .y = 0, .w = 120, .h = 30 };
    for (0..2) |k| {
        var f = try t.frame(200, 60, 1);
        const r = try textInput(&f, @src(), rect, testing.allocator, &text, .{ .trailing = 30, .frame = false });
        if (k == 0) {
            f.focus(r.id);
            try caretToEnd(&f, r.id);
        }
        try f.end();
        if (k == 0) continue;
        // The clip ends before the room kept; the caret too.
        const clip = t_ui.first(&f, .push_clip).?;
        try testing.expect(clip.x + clip.w <= rect.x + rect.w - 30);
        var caret_x: f32 = 0;
        for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.caret)) {
            caret_x = c.rect.bounds.x + c.rect.bounds.w;
        };
        try testing.expect(caret_x > 0 and caret_x <= rect.x + rect.w - 30);
        // No box, border or focus ring.
        try testing.expect(t_ui.first(&f, .border) == null);
        for (f.list.commands.items) |c| if (c == .rect) try testing.expect(!std.meta.eql(c.rect.bounds, rect));
    }
}

test "review of #997: a field moved 100 px places its caret and drags a selection where its text is drawn" {
    var fd: Field = undefined;
    try fd.init("hello");
    defer fd.deinit();
    fd.opts.style = .{ .transform = .{ .translate = .{ 100, 0 } } };
    try fd.frame();
    try fd.press(fd.xOf(1) + 100, 0, .{});
    try testing.expectEqual(1, fd.st().caret);
    fd.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = fd.xOf(1) + 100, .y = 20, .time = 5000 } });
    fd.t.ui.addEvent(.{ .pointer_motion = .{ .x = fd.xOf(4) + 100, .y = 20 } });
    fd.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = fd.xOf(4) + 100, .y = 20, .time = 5030 } });
    try fd.frame();
    try testing.expectEqual(1, fd.st().anchor);
    try testing.expectEqual(4, fd.st().caret);
}

test "review of #954: a field moved by its style tells the input method where its caret is drawn" {
    var fd: Field = undefined;
    try fd.init("ab");
    defer fd.deinit();
    try fd.key(.right);
    const at = fd.f.text_area.?.x;
    fd.opts.style = .{ .transform = .{ .translate = .{ 50, 0 } } };
    try fd.frame();
    try testing.expectApproxEqAbs(at + 50, fd.f.text_area.?.x, 0.5);
}
