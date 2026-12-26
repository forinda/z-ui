// SPDX-License-Identifier: MIT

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
//! - a click places the caret, a drag or Shift+click selects; the wheel scrolls, and
//!   the caret stays in view as it moves;
//! - text selected becomes the primary selection (read-only too); a
//!   middle click pastes it where it lands (not read-only).
//!
//! Input methods get the caret's rect (`Frame.text_area`); the preedit
//! shows underlined at the caret. The carets blink together as a text
//! field's caret does (`common.CaretBlink`).
//!
//! Several carets, as in VS Code: Alt+click adds one, Ctrl+Alt+Up/Down
//! one on the row above the first (below the last) at the column it
//! aims for, Ctrl+D selects the word at the caret, then the next
//! occurrence of the selection (wrapping, skipping those taken). The
//! one added last is the main caret: input methods, the semantic node
//! (and so screen readers) and scrolling follow it; Escape or a plain
//! click goes back to it alone. Typing, Backspace/Delete, Enter, paste
//! and cut act at every caret, made from the text's end so each edit
//! leaves the offsets of those still to make as they were; a Ctrl+Delete
//! never reaches past the next caret's edit. The arrows, Home/End and
//! Page Up/Down move each caret. Carets that meet merge (two at one
//! place, a caret at a selection's end, selections that overlap). An
//! edit at several carets is one undo step (`TextHistory.recordStep`),
//! and undo puts every caret back. Ctrl+C copies the selections with a
//! newline between. At most `max_carets`.
//!
//! Spans (`Options.spans`, given each frame) draw byte ranges their own
//! way: a color, bold or italic, a straight or wavy underline, a
//! background; an app's syntax colors (`Theme.syntax`), search hits and
//! diagnostics. They are resolved into stretches that don't overlap
//! (`flatten`: the last span to set an attribute wins). Bold and italic
//! change the glyphs, so they shape the paragraph (`Frame.textRunStyled`,
//! cached by styles alone); the rest is paint over the cached run, so
//! recoloring every frame reshapes nothing. Painted per line: span
//! backgrounds, the selection over them (as editors draw search hits),
//! the text (selected text in the theme's text color, as on any
//! selection), then underlines, one per piece `hit.selection` gives
//! (a span over a wrap or a change of direction has several).
//!
//! What shows (`Result.visible`): the logical lines (paragraphs) with a
//! row in view, each with its index, bytes, first row's y and wrapped
//! rows, worked out after the frame's input from the layout drawn, for
//! a gutter (gutter.zig) built after the area in the same frame.
//! `Options.select` makes a selection from the app (a gutter's line
//! number clicked).
//!
//! Folding (`Options.folds`): line ranges the caller hides, given each
//! frame (zui knows nothing of blocks: swala takes them from its syntax
//! tree). A folded header line stays, a placeholder pill with an
//! ellipsis after its text; the lines under it take no height, aren't
//! shaped and aren't in `Result.visible`, so a gutter's numbers skip
//! them (3, then 9). The caret never stops inside, as in VS Code: Up and
//! Down step over a fold, Left and Right at its edges jump it, a word
//! move landing in it goes on past it (or back to the header's end). A
//! selection across a fold holds the hidden text: copying copies it,
//! Ctrl+A takes it without opening it. What would open a fold is asked
//! of the caller (`Result.unfold`), which owns the list: a click on the
//! placeholder, the caret or a selection's end put inside by code
//! (`Options.select`: a find match; an undo) or an edit, a Backspace or
//! Delete reaching into it (which deletes nothing). Ctrl+Shift+[ and
//! Ctrl+Shift+] ask to fold and unfold at the caret's line
//! (`Result.fold_toggles`). A gutter's `Mark.fold` chevrons toggle them
//! too. Screen readers get the whole text, hidden lines and all.
//!
//! Atomic ranges (`Options.atomic`, given each frame): bytes that act
//! as one piece, a mention a chat input completed. No caret stops
//! inside one (the main one, the others, the node's caret screen
//! readers read): the arrows and word moves step over it, Backspace or
//! Delete next to it or a selection reaching in removes it whole (one
//! undo step), a click inside goes to its nearer edge, a drag or
//! Shift+click to the edge away from the anchor; typing and a preedit go
//! in at an edge. `chip` draws one as a pill behind its text (the
//! theme's `control` under its `text`; edged in high contrast). The
//! main caret and anchor come back in `Result.caret` and `anchor`, for
//! a completion reading the word at the caret.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/textbox/ (a textbox,
//! multiline).
// ponytail: spans are visual only: AT-SPI's Text.GetAttributeRun
// doesn't report them. Add when a screen reader user asks for colors
// or diagnostics read out (atspi/Bridge.zig, from `flatten`'s stretches).
// ponytail: underlines take the primary face's post metrics, not each
// fallback face's; a wave starts at its piece's left edge, not on a
// grid, so it shifts as the span grows. Disabled areas draw span colors
// as given.
// ponytail: hidden lines aren't marked for screen readers: the Text
// interface reads them as any other (the text is whole), the caret's
// offset is the text's, and extents are the node's; the placeholder
// isn't a node (the gutter's fold markers are the accessible way to
// open a fold). Add a "collapsed" text attribute and the placeholder as
// a button when AT-SPI clients ask.
// ponytail: the placeholder goes after the header's last row on the
// right, even for a right-to-left header (where it may be clipped).
// ponytail: folds are line numbers for the text as laid out after the
// frame's edits: an edit adding or removing lines above or inside a fold
// shifts it by a line until the caller recomputes it next frame (the
// caller is told when the caret lands inside). A caret put at the text's
// end by Ctrl+A or code inside a fold to the end doesn't ask it open.
// ponytail: several carets live in the widget's state, a fixed array of
// `max_carets` (32; state is plain data); a list kept by the caller when
// an app wants hundreds (select every match). Typing at several carets
// undoes a character at a time (each a step; one caret's typing joins up
// to a space); join steps of the same carets when it bothers. A paste
// goes in whole at every caret (VS Code splits it by line when the counts
// match); a preedit shows at the main caret only. Ctrl+D is case
// sensitive and finds substrings, not whole words.
// ponytail: lays out every paragraph every frame, each shaped and
// wrapped once and then cached (an edit reshapes its paragraph): fine
// for notes and pages of text, not megabytes (swala's rope); lines in
// view only when an app needs more. Arrows move in logical order, as the text field's. No
// double-click word selection.
// ponytail: atomic ranges: a click's nearer edge is by bytes, not
// pixels; a chip takes no room in the layout (its pill reaches 2 px past
// the text, over a neighbouring glyph with no space between); an undo or
// redo drops the ranges until the next frame (they were the text's
// before it); screen readers read a chip as its text, unmarked. Add
// pixel distance, padding through the shaper's advances, or an AT-SPI
// attribute when an app asks.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Color = @import("../render/color.zig").Color;
const Event = @import("../platform/event.zig").Event;
const Interaction = @import("../core/input.zig").Interaction;
const Scroll = @import("../core/scroll.zig").Scroll;
const measure = @import("../text/measure.zig");
const Face = measure.Face;
const text_run = @import("../text/run.zig");
const wrap = @import("../text/wrap.zig");
const grapheme = @import("../text/grapheme.zig");
const bidi = @import("../text/bidi.zig");
const hit = @import("../text/hit.zig");
const label = @import("label.zig");
const icon = @import("icon.zig");
const lucide = @import("../icons/lucide.zig");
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
    /// Ranges drawn their own way (`Span`), given each frame; borrowed
    /// for the call. Offsets are into `text` as passed: ones left stale
    /// by an edit are cut to the text, never a fault.
    spans: []const Span = &.{},
    /// A selection to make this frame, before its input: `anchor` to
    /// `caret` (bytes, moved back to a character's start), scrolled into
    /// view. What a gutter's click on a line number asks for. Null keeps
    /// the area's own.
    select: ?Selection = null,
    /// Line ranges folded away (`Fold`), given each frame; borrowed for
    /// the call. The caller owns which are folded: the area asks to open
    /// or close one (`Result.unfold`, `Result.fold_toggles`), never
    /// changes the list.
    folds: []const Fold = &.{},
    /// Byte ranges the carets never stop inside (`Atomic`): a mention,
    /// a tag, a chip. Given each frame; borrowed for the call.
    atomic: []const Atomic = &.{},
};

/// Bytes `start..end` of the text that act as one piece (a mention
/// `@path` a chat input completed): no caret stops inside. The arrows
/// and word moves step over it; Backspace or Delete next to it, or a
/// selection reaching into it, removes it whole, as one undo step; a
/// click inside puts the caret at its nearer edge, a drag or a
/// Shift+click the edge away from the selection's other end; typing and
/// a preedit go in at an edge, never inside. Offsets are into `text` as
/// passed, cut to it and moved back to a character's start; an empty or
/// reversed range is dropped, and so is one overlapping another kept
/// (the earlier, then the longer, wins). Edits the area makes in a frame
/// move the ranges after them (one an edit reaches into is gone); an
/// undo or redo drops them until the next frame gives them again.
pub const Atomic = struct {
    start: usize,
    end: usize,
    /// Drawn as a chip: a rounded fill (`Theme.colors.control`) behind
    /// its text.
    chip: bool = false,
};

/// A folded line range: line `line` (from 0, a logical line: the text
/// split at `\n`) stays, its text followed by a placeholder; lines
/// `line + 1` through `end` (inclusive) are hidden. Lines, not bytes, as
/// a gutter speaks lines: the caller works them out from its own model
/// (a syntax tree's blocks) each frame, so a fold follows the text as it
/// changes; the area applies them to the text as it lays it out, after
/// the frame's edits. An `end` past the last line is cut to it; a fold
/// with `end <= line`, or past the text, is dropped; a fold whose header
/// line another fold hides (nested in it, or overlapping it) is dropped:
/// the outer one wins.
pub const Fold = struct { line: usize, end: usize };

/// A request from the keys to fold or unfold at a line
/// (`Result.fold_toggles`): which range is the caller's.
pub const FoldToggle = struct {
    /// The caret's line (from 0).
    line: usize,
    /// Ctrl+Shift+[ folds (true), Ctrl+Shift+] unfolds (false), as VS
    /// Code's.
    fold: bool,
};

/// A selection from `anchor` to `caret` (bytes into the text).
pub const Selection = struct { anchor: usize, caret: usize };

/// Bytes `start..end` of the text drawn their own way: a syntax color,
/// bold or italic, a search hit's background, a diagnostic's wavy
/// underline. Offsets are into the whole text. Spans may overlap, in
/// any order: for each of color, background and underline the last
/// span setting it wins (put search hits after syntax colors); bold and
/// italic hold where any span sets them. A span is cut to the text, its
/// ends moved back to a character's start; one left empty or reversed
/// is dropped.
pub const Span = struct {
    start: usize,
    end: usize,
    /// The text's color here; null leaves it to spans below, else the
    /// theme's.
    color: ?Color = null,
    /// Bold and italic change the glyphs: the paragraph is shaped
    /// again (`Frame.textRunStyled`). Color, underline and background
    /// don't.
    bold: bool = false,
    italic: bool = false,
    underline: Underline = .{},
    /// Drawn behind the text and under the selection.
    background: ?Color = null,
    /// Drawn as a bullet per grapheme cluster (a password field's), the
    /// carets and selection on the bullets; the text itself is still
    /// what's edited and copied. Screen readers get bullets there too.
    /// The app shows the text by leaving it off (on the caret's line,
    /// or when the user asks).
    conceal: bool = false,
};

/// A line under a span's text, where the font says (post table).
pub const Underline = struct {
    kind: Kind = .none,
    /// Null for the text's color there.
    color: ?Color = null,

    /// How the line is drawn.
    pub const Kind = enum { none, straight, wavy };
};

/// A stretch of text in one look: spans resolved (`flatten`).
const Flat = struct {
    start: usize,
    end: usize,
    color: ?Color = null,
    style: measure.Style = .{},
    underline: Underline = .{},
    background: ?Color = null,
    conceal: bool = false,

    fn sameLook(a: Flat, b: Flat) bool {
        return std.meta.eql(a.color, b.color) and a.style == b.style and std.meta.eql(a.underline, b.underline) and std.meta.eql(a.background, b.background) and a.conceal == b.conceal;
    }
};

/// `spans` resolved over `text` (see `Span`): sorted stretches that
/// don't overlap, each in the look the spans over it give. Caller frees.
fn flatten(gpa: std.mem.Allocator, text: []const u8, spans: []const Span) error{OutOfMemory}![]Flat {
    // Each span cut to the text, with its index: its priority.
    const Cut = struct {
        start: usize,
        end: usize,
        k: usize,
        fn before(_: void, x: @This(), y: @This()) bool {
            return x.start < y.start;
        }
        fn endsFirst(_: void, x: @This(), y: @This()) bool {
            return x.end < y.end;
        }
        /// The later span first: it wins.
        fn wins(_: void, x: @This(), y: @This()) std.math.Order {
            return std.math.order(y.k, x.k);
        }
    };
    var cuts: std.ArrayList(Cut) = .empty;
    defer cuts.deinit(gpa);
    var edges: std.ArrayList(usize) = .empty;
    defer edges.deinit(gpa);
    for (spans, 0..) |sp, k| {
        const a = edit.boundary(text, sp.start);
        const b = edit.boundary(text, sp.end);
        if (a >= b) continue;
        try cuts.append(gpa, .{ .start = a, .end = b, .k = k });
        try edges.appendSlice(gpa, &.{ a, b });
    }
    std.mem.sort(Cut, cuts.items, {}, Cut.before);
    std.mem.sort(usize, edges.items, {}, std.sort.asc(usize));
    const ends = try gpa.dupe(Cut, cuts.items);
    defer gpa.free(ends);
    std.mem.sort(Cut, ends, {}, Cut.endsFirst);

    // A sweep over the stretches between edges. Per attribute a heap of
    // the spans over the stretch that set it, the winner on top (those
    // that ended popped as they come up); bold and italic a count. Each
    // span goes in and out once: O(n log n), however they nest.
    var out: std.ArrayList(Flat) = .empty;
    errdefer out.deinit(gpa);
    const Heap = std.PriorityQueue(Cut, void, Cut.wins);
    var heaps: [3]Heap = .{ .empty, .empty, .empty }; // color, background, underline
    defer for (&heaps) |*h| h.deinit(gpa);
    var bold: usize = 0;
    var italic: usize = 0;
    var conceal: usize = 0;
    var next: usize = 0;
    var gone: usize = 0;
    for (edges.items[0..edges.items.len -| 1], edges.items[@min(1, edges.items.len)..]) |a, b| {
        if (a == b) continue;
        while (gone < ends.len and ends[gone].end <= a) : (gone += 1) {
            const sp = spans[ends[gone].k];
            bold -= @intFromBool(sp.bold);
            italic -= @intFromBool(sp.italic);
            conceal -= @intFromBool(sp.conceal);
        }
        while (next < cuts.items.len and cuts.items[next].start <= a) : (next += 1) {
            const c = cuts.items[next];
            const sp = spans[c.k];
            if (sp.color != null) try heaps[0].push(gpa, c);
            if (sp.background != null) try heaps[1].push(gpa, c);
            if (sp.underline.kind != .none) try heaps[2].push(gpa, c);
            bold += @intFromBool(sp.bold);
            italic += @intFromBool(sp.italic);
            conceal += @intFromBool(sp.conceal);
        }
        var by: [3]?Span = .{ null, null, null };
        for (&heaps, &by) |*h, *won| {
            while (h.peek()) |top| if (top.end <= a) {
                _ = h.pop();
            } else break;
            if (h.peek()) |top| won.* = spans[top.k];
        }
        var fl: Flat = .{ .start = a, .end = b, .style = .{ .bold = bold > 0, .italic = italic > 0 }, .conceal = conceal > 0 };
        if (by[0]) |sp| fl.color = sp.color;
        if (by[1]) |sp| fl.background = sp.background;
        if (by[2]) |sp| fl.underline = sp.underline;
        if (fl.sameLook(.{ .start = a, .end = b })) continue;
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (last.end == a and last.sameLook(fl)) {
                last.end = b;
                continue;
            }
        }
        try out.append(gpa, fl);
    }
    return out.toOwnedSlice(gpa);
}

/// A fold as kept (`resolveFolds`): `k` its index in `Options.folds`.
const Hidden = struct { k: usize, line: usize, end: usize };

/// `folds` over a text of `count` lines (see `Fold`): cut, the bad ones
/// dropped, sorted by line, none hiding another's header. In `arena`.
fn resolveFolds(arena: std.mem.Allocator, folds: []const Fold, count: usize) error{OutOfMemory}![]const Hidden {
    var out: std.ArrayList(Hidden) = .empty;
    for (folds, 0..) |fd, k| {
        if (fd.line >= count) continue;
        const end = @min(fd.end, count - 1);
        if (end <= fd.line) continue;
        try out.append(arena, .{ .k = k, .line = fd.line, .end = end });
    }
    // By header, the outer (longer) first, then the caller's order.
    std.mem.sort(Hidden, out.items, {}, struct {
        fn before(_: void, a: Hidden, b: Hidden) bool {
            if (a.line != b.line) return a.line < b.line;
            if (a.end != b.end) return a.end > b.end;
            return a.k < b.k;
        }
    }.before);
    // Those kept are apart and sorted: only the last can hide a header.
    var n: usize = 0;
    for (out.items) |h| if (n == 0 or h.line > out.items[n - 1].end) {
        out.items[n] = h;
        n += 1;
    };
    return out.items[0..n];
}

/// `ranges` over `text` (see `Atomic`): cut, the bad ones dropped,
/// sorted, apart. In `arena`.
fn resolveAtoms(arena: std.mem.Allocator, text: []const u8, ranges: []const Atomic) error{OutOfMemory}![]Atomic {
    var out: std.ArrayList(Atomic) = .empty;
    errdefer out.deinit(arena);
    for (ranges) |r| {
        const a = edit.boundary(text, r.start);
        const b = edit.boundary(text, r.end);
        if (a < b) try out.append(arena, .{ .start = a, .end = b, .chip = r.chip });
    }
    // By start, the longer first, then the caller's order (a stable sort).
    std.mem.sort(Atomic, out.items, {}, struct {
        fn before(_: void, x: Atomic, y: Atomic) bool {
            return if (x.start != y.start) x.start < y.start else x.end > y.end;
        }
    }.before);
    var n: usize = 0;
    for (out.items) |r| if (n == 0 or r.start >= out.items[n - 1].end) {
        out.items[n] = r;
        n += 1;
    };
    out.shrinkRetainingCapacity(n);
    return out.toOwnedSlice(arena);
}

/// The range of `atoms` (sorted, apart) with `p` strictly inside it.
fn atomAt(atoms: []const Atomic, p: usize) ?Atomic {
    // The last starting before `p`.
    var a: usize = 0;
    var b = atoms.len;
    while (a < b) {
        const mid = (a + b) / 2;
        if (atoms[mid].start < p) a = mid + 1 else b = mid;
    }
    if (a == 0) return null;
    const r = atoms[a - 1];
    return if (p < r.end) r else null;
}

/// What happened to the area this frame.
pub const Result = struct {
    /// The text changed.
    changed: bool = false,
    /// Ctrl+Enter was pressed.
    submitted: bool = false,
    /// The area's id, to give it focus (`Frame.focus`).
    id: Id = .none,
    /// The lines on screen once this frame's input is in (typed, scrolled),
    /// as drawn: what a gutter lines up with.
    visible: Visible = .{},
    /// Folds to open, as indices into `Options.folds`, each once: its
    /// placeholder clicked, or the caret or a selection's end put inside
    /// it by code (`Options.select`, an undo) or an edit, or a Backspace
    /// or Delete reaching into it (which then deletes nothing). The
    /// caller drops them from its folds. In the frame's arena.
    unfold: []const usize = &.{},
    /// Ctrl+Shift+[ and Ctrl+Shift+], in order. In the frame's arena.
    fold_toggles: []const FoldToggle = &.{},
    /// The main caret and its selection's other end once this frame's
    /// input is in (bytes into the text): where a completion reads the
    /// word being typed.
    caret: usize = 0,
    anchor: usize = 0,
};

/// The text's lines on screen (`Result.visible`), top to bottom. A line
/// is a logical line: the text split at `\n` (a paragraph), however many
/// rows it wraps into. In the frame's arena.
pub const Visible = struct {
    /// The lines with a row in view, in order; a gutter numbers each.
    /// Folded lines (`Options.folds`) are left out, so read
    /// `VisibleLine.index`, never count.
    lines: []const VisibleLine = &.{},
    /// How many lines the text has (the last line's number).
    count: usize = 1,
    /// The line holding the caret.
    current: usize = 0,
    /// One row's height (pixels).
    row_h: f32 = 0,
    /// A row's baseline, from its top (pixels): where its text sits.
    baseline: f32 = 0,
    /// How far the text is scrolled (pixels).
    scroll_y: f64 = 0,
    /// Where the text is drawn and clipped (pixels).
    clip: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
};

/// One logical line on screen.
pub const VisibleLine = struct {
    /// Which line, from 0.
    index: usize,
    /// Its bytes in the text, without the newline.
    start: usize,
    end: usize,
    /// The top of its first row, in the window (pixels; above the clip
    /// when scrolled part way out).
    y: f32,
    /// The rows it wraps into: at least 1. Its height is `rows * row_h`.
    rows: usize,
};

/// Most carets an area holds (`Alt+click`, Ctrl+Alt+Up/Down, Ctrl+D
/// add them); past it none is added.
pub const max_carets = 32;

/// A caret other than the main one, with its selection's other end.
const Cursor = struct {
    caret: usize = 0,
    anchor: usize = 0,
    upstream: bool = false,
    goal_x: ?f32 = null,
};

const State = struct {
    /// The main caret: input methods and screen readers follow it.
    caret: usize = 0,
    anchor: usize = 0,
    /// The x Up and Down aim for: where the caret was when they began.
    goal_x: ?f32 = null,
    /// The caret is at the end of a wrapped line, not at the start of the
    /// next (the same byte): after End, or a click past a line's end.
    upstream: bool = false,
    scroll: Scroll = .{},
    /// The caret moved into a fold: it's scrolled to once a frame shows
    /// its line (the caller opens the fold after the frame asked).
    follow_pending: bool = false,
    preedit: Event.Preedit = .{},
    paste_pending: bool = false,
    /// A middle-click paste waits for the primary selection to be read.
    primary_pending: bool = false,
    /// The selection last made the primary selection
    /// (`common.offerPrimary`).
    primary: u64 = 0,
    dragging: bool = false,
    /// The other carets, in no order.
    more: [max_carets - 1]Cursor = @splat(.{}),
    more_n: usize = 0,
    /// The carets' blink (one for all, as VS Code's).
    blink: common.CaretBlink = .{},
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
    /// Its logical line (paragraph), from 0.
    para: usize,
    /// The fold after it, when it ends a folded header: an index into
    /// `Layout.folds`. Its placeholder is drawn after the line's text.
    fold: ?usize = null,
};

/// A fold as laid out: the bytes it hides are past `at` (its header's
/// end) and before `resume` (the start of the line after it; null when
/// it runs to the text's end).
const FoldSpan = struct {
    /// Its index in `Options.folds`.
    k: usize,
    at: usize,
    resume_at: ?usize,

    /// Whether the caret at `p` would be in the hidden lines.
    fn hides(fs: FoldSpan, p: usize) bool {
        return p > fs.at and (if (fs.resume_at) |r| p < r else true);
    }
};

/// A caret place: the byte, and whether it ends the line above (a wrap
/// point, `State.upstream`).
const Place = struct { at: usize, up: bool = false };

const Layout = struct {
    lines: []const Line,
    /// How many logical lines the text has, hidden ones too.
    count: usize,
    /// The folds kept, in text order (`Options.folds` resolved).
    folds: []const FoldSpan,
    line_h: f32,
    /// The glyphs' box in a line: its top and its baseline from the
    /// line's top.
    glyph_top: f32,
    baseline: f32,
    glyph_h: f32,
    /// Where selections and span backgrounds go in a line, from its top.
    band_top: f32,
    band_h: f32,
    /// Where carets go in a line: the glyphs' box within the line's.
    caret_top: f32,
    caret_h: f32,

    fn height(l: Layout) f32 {
        return l.line_h * @as(f32, @floatFromInt(l.lines.len));
    }

    /// The fold hiding the caret place `p`, if one does.
    fn foldAt(l: Layout, p: usize) ?FoldSpan {
        return l.foldIn(p, p);
    }

    /// A fold hiding a caret place in `lo..hi` (inclusive), if one does.
    fn foldIn(l: Layout, lo: usize, hi: usize) ?FoldSpan {
        // The last fold starting before `hi`: folds are apart and in
        // order, so if it ends before `lo`, so do those before it.
        var a: usize = 0;
        var b = l.folds.len;
        while (a < b) {
            const mid = (a + b) / 2;
            if (l.folds[mid].at < hi) a = mid + 1 else b = mid;
        }
        if (a == 0) return null;
        const fs = l.folds[a - 1];
        const last = if (fs.resume_at) |r| r - 1 else std.math.maxInt(usize);
        return if (@max(fs.at + 1, lo) <= @min(last, hi)) fs else null;
    }

    /// The placeholder after line `ln` (which ends a folded header),
    /// from the text's top left: a pill a little smaller than the text.
    fn pillOf(l: Layout, f: *const Ui.Frame, ln: Line) Rect {
        const h = @round(l.glyph_h * 0.7);
        const gap = @round(f.theme.spacing.sm * f.scale);
        return .{ .x = @round(ln.x + ln.run.width + gap), .y = ln.y + l.glyph_top + @round((l.glyph_h - h) / 2), .w = @round(h * 1.8), .h = h };
    }

    /// The fold whose placeholder is under (`x`, `y`), from the text's
    /// top left.
    fn pillAt(l: Layout, f: *const Ui.Frame, x: f32, y: f32) ?FoldSpan {
        for (l.lines) |ln| if (ln.fold) |k| {
            const r = l.pillOf(f, ln);
            if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return l.folds[k];
        };
        return null;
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

/// The text's lines at `width`, in the body text size, bold and italic
/// where `flats` say, the lines `folds` hide left out (not shaped, no
/// height). Each paragraph is shaped on its own (cached by its text and
/// its styles, not its colors), so an edit reshapes only the paragraph
/// it's in, and a recolor nothing.
fn layout(f: *Ui.Frame, text: []const u8, width: f32, flats: []const Flat, folds: []const Fold) error{OutOfMemory}!Layout {
    const size = f.theme.text_sizes.body * f.scale;
    const count = std.mem.count(u8, text, "\n") + 1;
    const hidden = try resolveFolds(f.arena, folds, count);
    var spans: std.ArrayList(FoldSpan) = .empty;
    var next_fold: usize = 0;
    var para_no: usize = 0;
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
        const shaped = try f.textRunStyled(f.faces, para, size, dir, try stylesIn(f.arena, flats, start, end));
        // Concealed text: its glyphs swapped for bullets, in the arena
        // (the cached run stays the text's), wrapped there too.
        const hides = concealsIn(flats, start, end);
        const pr = if (hides) try concealRun(f, shaped, para, flats, start) else shaped;
        for (pr.glyphs) |g| if (g.font != last_font) {
            last_font = g.font;
            if (std.mem.indexOfScalar(u16, used.items, g.font) == null) try used.append(f.arena, g.font);
        };
        const kept = if (hides) blk: {
            var ls: std.ArrayList(wrap.Line) = .empty;
            try wrap.wrap(f.arena, pr, para, width, &ls);
            break :blk ls.items;
        } else try f.wrapped(pr, width);
        const wrapped: []const wrap.Line = if (kept.len == 0) &.{.{ .start = 0, .end = 0, .width = 0 }} else kept;
        for (wrapped, 0..) |w, k| {
            const last = k + 1 == wrapped.len;
            // A line's run is its own text: the paragraph's, when it's
            // all one line.
            const r = if (w.start == 0 and w.end == para.len) pr else line: {
                const lr = try f.textRunStyled(f.faces, para[w.start..w.end], size, dir, try stylesIn(f.arena, flats, start + w.start, start + w.end));
                break :line if (concealsIn(flats, start + w.start, start + w.end)) try concealRun(f, lr, para[w.start..w.end], flats, start + w.start) else lr;
            };
            try lines.append(f.arena, .{
                .start = start + w.start,
                .end = start + w.end,
                .soft = !last,
                .x = if (dir == .rtl) width - r.width else 0,
                .y = 0,
                .width = w.width,
                .run = r,
                .para = para_no,
            });
        }
        start = (nl orelse break) + 1;
        para_no += 1;
        // A folded header: the lines it hides skipped, newline to newline.
        if (next_fold < hidden.len and hidden[next_fold].line == para_no - 1) {
            const h = hidden[next_fold];
            next_fold += 1;
            var resume_at: ?usize = null;
            while (para_no <= h.end) : (para_no += 1) {
                start = (std.mem.indexOfScalarPos(u8, text, start, '\n') orelse break) + 1;
            } else resume_at = start;
            lines.items[lines.items.len - 1].fold = spans.items.len;
            try spans.append(f.arena, .{ .k = h.k, .at = end, .resume_at = resume_at });
            if (resume_at == null) break;
        }
    }
    const font = metricsOf(f.faces, used.items, size);
    const m = measure.withLineHeight(font, size, f.theme.line_height);
    const line_h = @max(1, @ceil(m.height));
    const glyph_h = @ceil(m.ascent + m.descent);
    const glyph_top = @round((line_h - glyph_h) / 2);
    for (lines.items, 0..) |*ln, k| ln.y = line_h * @as(f32, @floatFromInt(k));
    // A style's line height (#959): selections fill the line box, so
    // lines selected together touch; the font's line, its glyphs' box,
    // as before. Carets kept inside the line box either way (the font's
    // glyph box always is).
    const boxed = measure.lineHeight(f.theme.line_height) != null;
    return .{
        .lines = lines.items,
        .count = count,
        .folds = spans.items,
        .line_h = line_h,
        .glyph_top = glyph_top,
        .baseline = glyph_top + @round(m.ascent),
        .glyph_h = glyph_h,
        .band_top = if (boxed) 0 else glyph_top,
        .band_h = if (boxed) line_h else glyph_h,
        .caret_top = @max(0, glyph_top),
        .caret_h = @min(glyph_h, line_h),
    };
}

/// Whether any of `flats` conceals text in `from..to`.
fn concealsIn(flats: []const Flat, from: usize, to: usize) bool {
    for (within(flats, from, to)) |fl| if (fl.conceal) return true;
    return false;
}

/// The grapheme clusters of `text`: `starts` in order, the text's
/// length last, and each byte's cluster (`of`). In `arena`.
const Clusters = struct {
    starts: []const u32,
    of: []const u32,

    fn init(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Clusters {
        var starts: std.ArrayList(u32) = .empty;
        const of = try arena.alloc(u32, text.len);
        var it: grapheme.Iterator = .{ .bytes = text };
        var at: usize = 0;
        while (it.next()) |_| {
            @memset(of[at..it.i], @intCast(starts.items.len));
            try starts.append(arena, @intCast(at));
            at = it.i;
        }
        try starts.append(arena, @intCast(text.len));
        return .{ .starts = starts.items, .of = of };
    }

    /// Whether `flats` conceal any byte of cluster `k` (`text` at
    /// `from` in the whole text).
    fn hidden(c: Clusters, flats: []const Flat, from: usize, k: usize) bool {
        return concealsIn(flats, from + c.starts[k], from + c.starts[k + 1]);
    }
};

/// `run` (of `text`, at `from` in the whole text) with each grapheme
/// cluster `flats` conceal any byte of drawn as one bullet, laid out
/// again from the left: the bullet's byte is the cluster's first, so
/// carets, hits and selections land on the bullets as on any glyph. A
/// glyph standing for several clusters (a ligature) is bullets for all
/// of them when any is concealed. In the arena.
// ponytail: positions are laid out again left to right, so a concealed
// cluster in a right-to-left run reads in visual order.
fn concealRun(f: *Ui.Frame, run: *const text_run.Run, text: []const u8, flats: []const Flat, from: usize) error{OutOfMemory}!*const text_run.Run {
    const dot = try f.textRun(f.faces, "\u{2022}", run.size, .ltr);
    if (dot.glyphs.len == 0) return run;
    const b = dot.glyphs[0];
    const cl = try Clusters.init(f.arena, text);
    // The glyphs' bytes, sorted: a glyph stands for the bytes up to the
    // next glyph's.
    const bytes = try f.arena.alloc(u32, run.glyphs.len);
    for (run.glyphs, bytes) |g, *x| x.* = g.byte;
    std.mem.sort(u32, bytes, {}, std.sort.asc(u32));
    const done = try f.arena.alloc(bool, cl.starts.len);
    @memset(done, false);
    const out = try f.arena.alloc(text_run.Glyph, run.glyphs.len + cl.starts.len);
    var n: usize = 0;
    var x: f32 = 0;
    for (run.glyphs) |g| {
        if (g.byte >= text.len) continue;
        const next = std.sort.upperBound(u32, bytes, g.byte, struct {
            fn order(key: u32, item: u32) std.math.Order {
                return std.math.order(key, item);
            }
        }.order);
        const end: usize = if (next < bytes.len) bytes[next] else text.len;
        const first = cl.of[g.byte];
        const last = cl.of[@max(end, g.byte + 1) - 1];
        var hidden = false;
        for (first..last + 1) |k| hidden = hidden or cl.hidden(flats, from, k);
        if (!hidden) {
            out[n] = g;
            out[n].x = x;
            x += g.advance;
            n += 1;
            continue;
        }
        for (first..last + 1) |k| if (!done[k]) {
            done[k] = true;
            out[n] = .{ .font = b.font, .glyph = b.glyph, .x = x, .advance = b.advance, .byte = cl.starts[k], .level = g.level };
            x += b.advance;
            n += 1;
        };
    }
    const r = try f.arena.create(text_run.Run);
    r.* = .{ .glyphs = out[0..n], .width = x, .size = run.size, .len = run.len, .rtl = run.rtl };
    return r;
}

/// `text` as screen readers get it, a bullet per grapheme cluster
/// `flats` conceal any byte of, with `caret` and `anchor` (bytes in
/// `text`) moved to the same places in it.
fn concealedText(arena: std.mem.Allocator, text: []const u8, flats: []const Flat, caret: usize, anchor: usize) error{OutOfMemory}!struct { value: []const u8, caret: usize, anchor: usize } {
    if (!concealsIn(flats, 0, text.len)) return .{ .value = text, .caret = caret, .anchor = anchor };
    const cl = try Clusters.init(arena, text);
    var out: std.ArrayList(u8) = .empty;
    var c = caret;
    var a = anchor;
    for (0..cl.starts.len - 1) |k| {
        const at = cl.starts[k];
        // A place at or inside this cluster: its start in the value.
        if (caret >= at and caret < cl.starts[k + 1]) c = out.items.len;
        if (anchor >= at and anchor < cl.starts[k + 1]) a = out.items.len;
        try out.appendSlice(arena, if (cl.hidden(flats, 0, k)) "\u{2022}" else text[at..cl.starts[k + 1]]);
    }
    if (caret >= text.len) c = out.items.len;
    if (anchor >= text.len) a = out.items.len;
    return .{ .value = out.items, .caret = c, .anchor = a };
}

/// The stretches of `flats` (sorted, apart) reaching into `from..to`.
fn within(flats: []const Flat, from: usize, to: usize) []const Flat {
    var lo: usize = 0;
    var hi = flats.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (flats[mid].end <= from) lo = mid + 1 else hi = mid;
    }
    var end = lo;
    while (end < flats.len and flats[end].start < to) end += 1;
    return flats[lo..end];
}

/// The bold and italic of `flats` in `text[from..to]`, from 0 there:
/// what shapes it. Colors are left out so a recolor shapes nothing.
fn stylesIn(arena: std.mem.Allocator, flats: []const Flat, from: usize, to: usize) error{OutOfMemory}![]const text_run.Colored {
    var out: std.ArrayList(text_run.Colored) = .empty;
    for (within(flats, from, to)) |fl| if (fl.style != measure.Style{}) try out.append(arena, .{
        .start = @intCast(@max(fl.start, from) - from),
        .end = @intCast(@min(fl.end, to) - from),
        .color = .hex(0),
        .style = fl.style,
    });
    return out.items;
}

/// The colors of `flats` in `text[from..to]`, from 0 there, for
/// `drawColored`: each its own (`base` without one), and the bytes in
/// `sels` (selected: sorted, apart) in `base`, as the theme draws text
/// on a selection.
fn colorsIn(arena: std.mem.Allocator, flats: []const Flat, from: usize, to: usize, base: Color, sels: []const [2]usize) error{OutOfMemory}![]const text_run.Colored {
    var out: std.ArrayList(text_run.Colored) = .empty;
    for (within(flats, from, to)) |fl| {
        const color = fl.color orelse continue;
        const b = @min(fl.end, to);
        var x = @max(fl.start, from);
        for (sels) |sl| {
            const s0 = std.math.clamp(sl[0], x, b);
            const s1 = std.math.clamp(sl[1], x, b);
            if (s0 > x) try out.append(arena, .{ .start = @intCast(x - from), .end = @intCast(s0 - from), .color = color });
            if (s1 > s0) try out.append(arena, .{ .start = @intCast(s0 - from), .end = @intCast(s1 - from), .color = base });
            x = @max(x, s1);
        }
        if (x < b) try out.append(arena, .{ .start = @intCast(x - from), .end = @intCast(b - from), .color = color });
    }
    return out.items;
}

/// `flats` moved for a preedit of `n` bytes shown at `at`: what starts
/// at or after it moves past it; one around it takes it in.
fn shifted(arena: std.mem.Allocator, flats: []const Flat, at: usize, n: usize) error{OutOfMemory}![]const Flat {
    const out = try arena.dupe(Flat, flats);
    for (out) |*fl| {
        if (fl.start >= at) fl.start += n;
        if (fl.end > at) fl.end += n;
    }
    return out;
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
    defer f.pop();
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    const i: Interaction = if (opts.disabled) .{} else try f.interact(id, rect, .{ .click = true, .focus = true, .paste = !opts.read_only });
    if (i.hovered or i.active) f.cursor = .text;
    st.caret = edit.boundary(text.items, st.caret);
    st.anchor = edit.boundary(text.items, st.anchor);
    for (st.more[0..st.more_n]) |*c| {
        c.caret = edit.boundary(text.items, c.caret);
        c.anchor = edit.boundary(text.items, c.anchor);
    }
    const inner = innerOf(f, rect);

    var ed: Editor = .{ .f = f, .gpa = gpa, .text = text, .st = st, .opts = opts, .width = inner.w, .view_h = inner.h };
    ed.result.id = id;
    ed.atoms = try resolveAtoms(f.arena, text.items, opts.atomic);
    // The text changed under the carets: those it brought together are one.
    if (st.more_n > 0) ed.merge();
    // Where code puts it, even in a fold: it asks the fold open below.
    if (opts.select) |sel| {
        st.more_n = 0;
        ed.place(.{ .at = edit.boundary(text.items, sel.anchor) }, false);
        ed.place(.{ .at = edit.boundary(text.items, sel.caret) }, true);
    }
    // A middle click focused it this frame.
    var took_focus = false;
    if (f.faces.len > 0) for (f.events, 0..) |e, n| {
        // Code, a merge or a stale range may have put a caret inside.
        ed.keepOut();
        switch (e) {
            .pointer_button => |b| if (b.button == .left) {
                const on_area = if (f.targets.len == f.events.len) f.targets[n] == id and id != .none else i.pressed;
                if (b.pressed and on_area) {
                    const s = st.scroll;
                    const l = try ed.lines();
                    const at = local(f, b.x, b.y);
                    if (l.pillAt(f, at.x - inner.x + @as(f32, @floatCast(s.x)), at.y - inner.y + @as(f32, @floatCast(s.y)))) |fs| {
                        // The placeholder: open it, the caret at its header's
                        // end (VS Code's).
                        try ed.askUnfold(fs.k);
                        ed.place(.{ .at = fs.at }, false);
                        continue;
                    }
                    // A middle-click paste still being read was for where
                    // the caret was: this press puts it elsewhere.
                    st.primary_pending = false;
                    // Alt adds a caret there (the main one, which a drag
                    // moves); a plain click leaves one.
                    if (b.mods.alt) ed.pushMain() else st.more_n = 0;
                    // Shift extends the main selection.
                    const extend = b.mods.shift and !b.mods.alt;
                    try ed.moveTo(try ed.pointAt(inner, at.x, at.y, extend), extend);
                    ed.merge();
                    st.dragging = true;
                } else if (!b.pressed) st.dragging = false;
            } else if (!opts.disabled and !opts.read_only and common.middlePressed(f, n, id, i)) {
                // A middle-click paste: the primary selection at the point,
                // the area focused, the clipboard left alone.
                took_focus = true;
                f.focus(id); // routing already did (`Sense.paste`), unless built by hand
                st.more_n = 0;
                const at = local(f, b.x, b.y);
                try ed.moveTo(try ed.pointAt(inner, at.x, at.y, false), false);
                if (try f.pastePrimary()) |s| {
                    if (try ed.insert(s)) ed.result.changed = true;
                } else st.primary_pending = true;
            },
            .pointer_motion => |m| if (st.dragging) {
                const at = local(f, m.x, m.y);
                try ed.moveTo(try ed.pointAt(inner, at.x, at.y, true), true);
                // Merged before an edit later in the frame uses the ranges.
                if (st.more_n > 0) ed.merge();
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
        }
    };
    if (!i.active) st.dragging = false;
    ed.keepOut();
    // A drag or code may have taken the main caret over another.
    if (st.more_n > 0) ed.merge();
    // The caret or the selection's other end inside a fold (put there by
    // code, an undo, an edit the caller's folds don't know of yet): ask
    // for it open. A selection of everything doesn't.
    if (f.faces.len > 0 and opts.folds.len > 0) {
        const l = try ed.lines();
        const all = @min(st.caret, st.anchor) == 0 and @max(st.caret, st.anchor) == text.items.len;
        if (!all) for (try ed.marks()) |mk| for ([_]usize{ mk.cur.caret, mk.cur.anchor }) |p| if (l.foldAt(p)) |fs| try ed.askUnfold(fs.k);
    }
    ed.result.unfold = ed.unfold.items;
    ed.result.fold_toggles = ed.toggles.items;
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
    st.blink.track(f, i.focused or took_focus, tookInput(f, id, i));

    // The spans as `lines` flattens them, without laying out (no fonts,
    // no layout: `draw` returns before it).
    const flats = if (ed.lay != null) ed.flats else try flatten(f.arena, text.items, opts.spans);
    const shown = try concealedText(f.arena, text.items, flats, st.caret, st.anchor);
    try f.describe(.{
        .id = if (opts.disabled) .none else id,
        .role = .text_input,
        .label = if (opts.label.len > 0) opts.label else opts.placeholder,
        .value = shown.value,
        .bounds = rect,
        .disabled = opts.disabled,
        .multiline = true,
        .read_only = opts.read_only,
        .caret = .of(shown.caret, shown.anchor, shown.value.len),
    });
    try draw(f, id, rect, inner, i, &ed);
    ed.result.caret = st.caret;
    ed.result.anchor = st.anchor;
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
    /// `opts.spans` resolved over the text as it is now (`flatten`),
    /// with `lay`.
    flats: []const Flat = &.{},
    /// Folds to open (`Result.unfold`) and the fold keys, in the arena.
    unfold: std.ArrayList(usize) = .empty,
    toggles: std.ArrayList(FoldToggle) = .empty,
    /// `opts.atomic` resolved (`resolveAtoms`), moved by the frame's
    /// edits; in the arena.
    atoms: []Atomic = &.{},

    /// The carets moved out of the atomic ranges: a caret alone to the
    /// nearer edge, a selection's ends outward, so it holds them whole.
    fn keepOut(ed: *Editor) void {
        if (ed.atoms.len == 0) return;
        const out = struct {
            fn of(atoms: []const Atomic, c: *Cursor) void {
                if (c.caret == c.anchor) {
                    const r = atomAt(atoms, c.caret) orelse return;
                    c.caret = if (c.caret - r.start <= r.end - c.caret) r.start else r.end;
                    c.anchor = c.caret;
                    c.upstream = false;
                    return;
                }
                const back = c.caret < c.anchor;
                if (atomAt(atoms, c.caret)) |r| {
                    c.caret = if (back) r.start else r.end;
                    c.upstream = false;
                }
                if (atomAt(atoms, c.anchor)) |r| c.anchor = if (back) r.end else r.start;
            }
        }.of;
        var main = ed.save();
        const was = main;
        out(ed.atoms, &main);
        ed.load(main);
        // Moved off its place: kept in view, as any caret code moves.
        if (main.caret != was.caret or main.anchor != was.anchor) ed.follow = true;
        for (ed.st.more[0..ed.st.more_n]) |*c| out(ed.atoms, c);
        if (ed.st.more_n > 0) ed.merge();
    }

    /// `c` grown to hold every atomic range it reaches into.
    fn widen(ed: *const Editor, c: *Spot) void {
        if (atomAt(ed.atoms, c.lo)) |r| c.lo = r.start;
        if (atomAt(ed.atoms, c.hi)) |r| c.hi = r.end;
    }

    /// The atomic ranges after the edits `cuts` made (each put `put`
    /// bytes): those after an edit moved by it, one an edit reached
    /// into gone. Nothing allocated.
    fn moveAtoms(ed: *Editor, cuts: []const Spot, put: usize) void {
        var n: usize = 0;
        next: for (ed.atoms) |r| {
            var delta: isize = 0;
            for (cuts) |c| {
                if (c.lo == c.hi and put == 0) continue;
                if (c.hi <= r.start) {
                    delta += @as(isize, @intCast(put)) - @as(isize, @intCast(c.hi - c.lo));
                } else if (c.lo < r.end) continue :next;
            }
            ed.atoms[n] = .{ .start = @intCast(@as(isize, @intCast(r.start)) + delta), .end = @intCast(@as(isize, @intCast(r.end)) + delta), .chip = r.chip };
            n += 1;
        }
        ed.atoms = ed.atoms[0..n];
    }

    fn askUnfold(ed: *Editor, k: usize) error{OutOfMemory}!void {
        if (std.mem.indexOfScalar(usize, ed.unfold.items, k) == null) try ed.unfold.append(ed.f.arena, k);
    }

    fn lines(ed: *Editor) error{OutOfMemory}!Layout {
        if (ed.lay == null) {
            // Spans given for the text before an edit are cut to it.
            ed.flats = try flatten(ed.f.arena, ed.text.items, ed.opts.spans);
            ed.lay = try layout(ed.f, ed.text.items, ed.width, ed.flats, ed.opts.folds);
        }
        return ed.lay.?;
    }

    /// The caret nearest a point on screen, out of the atomic ranges:
    /// at the nearer edge, or extending a selection the edge away from
    /// its anchor.
    fn pointAt(ed: *Editor, inner: Rect, x: f32, y: f32, extend: bool) error{OutOfMemory}!Place {
        const s = ed.st.scroll;
        const p = (try ed.lines()).pointed(ed.text.items, x - inner.x + @as(f32, @floatCast(s.x)), y - inner.y + @as(f32, @floatCast(s.y)));
        const r = atomAt(ed.atoms, p.at) orelse return p;
        const end = if (extend) p.at > ed.st.anchor else r.end - p.at < p.at - r.start;
        return .{ .at = if (end) r.end else r.start };
    }

    /// The caret moved, not by typing: the word being typed ends.
    fn moved(ed: *Editor) void {
        ed.follow = true;
        if (ed.opts.history) |h| h.seal();
    }

    fn move(ed: *Editor, to: usize, extend: bool) error{OutOfMemory}!void {
        try ed.moveTo(.{ .at = to }, extend);
    }

    /// The caret to `p`, moved over a fold it would land in: on past it
    /// when going forward, else to its header's end (where it is when
    /// the fold runs to the text's end).
    fn moveTo(ed: *Editor, p: Place, extend: bool) error{OutOfMemory}!void {
        var to = p;
        // Over an atomic range, the way it goes.
        if (atomAt(ed.atoms, p.at)) |r| to = .{ .at = if (p.at > ed.st.caret) r.end else r.start };
        if (ed.opts.folds.len > 0) if ((try ed.lines()).foldAt(to.at)) |fs| {
            to = .{ .at = if (to.at > ed.st.caret) fs.resume_at orelse fs.at else fs.at };
        };
        ed.place(to, extend);
    }

    /// The caret to `p`, folds or not.
    fn place(ed: *Editor, p: Place, extend: bool) void {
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
        try ed.moveTo(to, extend);
        ed.st.goal_x = goal;
    }

    fn key(ed: *Editor, k: Event.Key) error{OutOfMemory}!void {
        const m = k.mods;
        const st = ed.st;
        // Several carets: Ctrl+Alt+Up/Down add one, Escape leaves one.
        if (m.ctrl and m.alt and !m.shift and !m.super and (k.sym == .up or k.sym == .down)) return ed.addRow(k.sym == .down);
        if (k.sym == .escape and st.more_n > 0 and !ed.f.escape_taken and !m.ctrl and !m.alt and !m.shift and !m.super) {
            st.more_n = 0;
            ed.f.escape_taken = true;
            return;
        }
        if (m.alt or m.super) return;
        const t = ed.text.items;
        const has_sel = ed.anySelected();
        const editable = !ed.opts.read_only;
        switch (k.sym) {
            .left, .right, .up, .down, .page_up, .page_down, .home, .end => {
                if (st.more_n == 0) return ed.moveKey(k);
                // Each caret moves on its own; those that meet merge.
                const ms = try ed.marks();
                const main_was = ed.save();
                errdefer ed.load(main_was);
                for (ms) |*mk| {
                    ed.load(mk.cur);
                    try ed.moveKey(k);
                    mk.cur = ed.save();
                }
                ed.setMarks(ms);
                return;
            },
            else => {},
        }
        // Kept by Up, Down, Page Up and Page Down only.
        st.goal_x = null;
        for (st.more[0..st.more_n]) |*c| c.goal_x = null;
        switch (k.sym) {
            .backspace, .delete => if (editable) try ed.erase(k.sym == .backspace, m.ctrl),
            .enter => if (m.ctrl) {
                ed.result.submitted = true;
            } else if (editable and try ed.insert("\n")) {
                ed.result.changed = true;
            },
            // Everything, folded lines too, without opening them.
            .a => if (m.ctrl) {
                st.more_n = 0;
                ed.place(.{ .at = 0 }, false);
                ed.place(.{ .at = t.len }, true);
            },
            .d => if (m.ctrl and !m.shift) try ed.nextOccurrence(),
            // Asked of the caller, who owns the folds.
            .bracket_left, .bracket_right => if (m.ctrl and m.shift) {
                const l = try ed.lines();
                try ed.toggles.append(ed.f.arena, .{ .line = l.lines[l.lineOf(.{ .at = st.caret, .up = st.upstream })].para, .fold = k.sym == .bracket_left });
            },
            .c => if (m.ctrl and has_sel) {
                _ = try ed.f.copy(try ed.selectedAll());
            },
            .x => if (m.ctrl and has_sel) {
                if (try ed.f.copy(try ed.selectedAll()) == .published and editable and try ed.replace("")) ed.result.changed = true;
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

    /// The main caret moved by an arrow, Page Up/Down, Home or End.
    fn moveKey(ed: *Editor, k: Event.Key) error{OutOfMemory}!void {
        const m = k.mods;
        const t = ed.text.items;
        const st = ed.st;
        const goal = st.goal_x;
        st.goal_x = null; // kept by Up, Down, Page Up and Page Down only
        switch (k.sym) {
            .left, .right => {
                const left = k.sym == .left;
                if (st.caret != st.anchor and !m.shift) {
                    try ed.move(if (left) @min(st.caret, st.anchor) else @max(st.caret, st.anchor), false);
                } else {
                    const to = if (left)
                        (if (m.ctrl) edit.wordLeft(t, st.caret) else edit.prevCluster(t, st.caret))
                    else
                        (if (m.ctrl) edit.wordRight(t, st.caret) else edit.nextCluster(t, st.caret));
                    try ed.move(to, m.shift);
                }
            },
            .up, .down, .page_up, .page_down => {
                st.goal_x = goal;
                const l = try ed.lines();
                const page: isize = @max(1, @as(isize, @intFromFloat(@floor(ed.view_h / l.line_h))));
                const by: isize = switch (k.sym) {
                    .up => -1,
                    .down => 1,
                    .page_up => -page,
                    else => page,
                };
                try ed.vertical(by, m.shift);
            },
            .home, .end => {
                const to: Place = if (m.ctrl) .{ .at = if (k.sym == .home) 0 else t.len } else blk: {
                    const l = try ed.lines();
                    const line = l.lineOf(.{ .at = st.caret, .up = st.upstream });
                    break :blk if (k.sym == .home) .{ .at = l.lines[line].start } else l.lastOf(t, line);
                };
                try ed.moveTo(to, m.shift);
            },
            else => {},
        }
    }

    fn history(ed: *Editor, undo: bool) error{OutOfMemory}!void {
        const h = ed.opts.history orelse return;
        var buf: [max_carets]edit.TextHistory.Caret = undefined;
        const to = (if (undo) try h.undoInto(ed.gpa, ed.text, &buf) else try h.redoInto(ed.gpa, ed.text, &buf)) orelse return;
        // Every caret the step had, the main one first.
        const st = ed.st;
        st.caret = edit.boundary(ed.text.items, to[0].caret);
        st.anchor = edit.boundary(ed.text.items, to[0].anchor);
        st.more_n = 0;
        for (to[1..]) |c| {
            st.more[st.more_n] = .{ .caret = edit.boundary(ed.text.items, c.caret), .anchor = edit.boundary(ed.text.items, c.anchor) };
            st.more_n += 1;
        }
        ed.merge();
        // The ranges were the text's before the step: unknown now.
        ed.atoms = &.{};
        ed.lay = null;
        ed.follow = true;
        ed.result.changed = true;
    }

    /// Every caret, the main one marked, in text order (by where its
    /// selection starts). In the arena.
    fn marks(ed: *Editor) error{OutOfMemory}![]Mark {
        var buf: [max_carets]Mark = undefined;
        return ed.f.arena.dupe(Mark, ed.marksInto(&buf));
    }

    /// `marks` into `buf`: nothing allocated.
    fn marksInto(ed: *Editor, buf: *[max_carets]Mark) []Mark {
        const st = ed.st;
        const out = buf[0 .. st.more_n + 1];
        out[0] = .{ .cur = ed.save(), .main = true };
        for (st.more[0..st.more_n], out[1..]) |c, *mk| mk.* = .{ .cur = c };
        std.mem.sort(Mark, out, {}, Mark.before);
        return out;
    }

    /// The carets as `ms` has them, put in text order (moves can cross
    /// them), those that meet merged: two at one place, a caret at a
    /// selection's end, selections that overlap.
    fn setMarks(ed: *Editor, ms: []Mark) void {
        std.mem.sort(Mark, ms, {}, Mark.before);
        var n: usize = 0;
        for (ms) |mk| {
            if (n > 0) {
                const p = &ms[n - 1];
                const plo = @min(p.cur.caret, p.cur.anchor);
                const phi = @max(p.cur.caret, p.cur.anchor);
                const lo = @min(mk.cur.caret, mk.cur.anchor);
                const hi = @max(mk.cur.caret, mk.cur.anchor);
                if (lo < phi or (lo == phi and (plo == phi or lo == hi))) {
                    // One selection over both, the way the main one (or
                    // the first) goes.
                    const back = if (mk.main) mk.cur.caret < mk.cur.anchor else p.cur.caret < p.cur.anchor;
                    const top = @max(phi, hi);
                    if (mk.main) p.cur = mk.cur;
                    p.cur.anchor = if (back) top else plo;
                    p.cur.caret = if (back) plo else top;
                    p.main = p.main or mk.main;
                    continue;
                }
            }
            ms[n] = mk;
            n += 1;
        }
        const st = ed.st;
        st.more_n = 0;
        for (ms[0..n]) |mk| if (mk.main) ed.load(mk.cur) else {
            st.more[st.more_n] = mk.cur;
            st.more_n += 1;
        };
    }

    /// The carets sorted and merged (`setMarks`); nothing allocated, so
    /// it never fails after an edit is made.
    fn merge(ed: *Editor) void {
        var buf: [max_carets]Mark = undefined;
        ed.setMarks(ed.marksInto(&buf));
    }

    /// The main caret into the state's own fields.
    fn load(ed: *Editor, c: Cursor) void {
        ed.st.caret = c.caret;
        ed.st.anchor = c.anchor;
        ed.st.upstream = c.upstream;
        ed.st.goal_x = c.goal_x;
    }

    fn save(ed: *const Editor) Cursor {
        return .{ .caret = ed.st.caret, .anchor = ed.st.anchor, .upstream = ed.st.upstream, .goal_x = ed.st.goal_x };
    }

    /// The main caret kept as another, so a new one can be the main one;
    /// nothing with `max_carets` already.
    fn pushMain(ed: *Editor) void {
        if (ed.st.more_n + 1 >= max_carets) return;
        ed.st.more[ed.st.more_n] = ed.save();
        ed.st.more_n += 1;
    }

    /// Ctrl+Alt+Down (Up): a caret on the row below the last caret
    /// (above the first), at the column it aims for; the new main one.
    fn addRow(ed: *Editor, down: bool) error{OutOfMemory}!void {
        if (ed.st.more_n + 1 >= max_carets) return;
        const l = try ed.lines();
        const t = ed.text.items;
        const ms = try ed.marks();
        const from = if (down) ms[ms.len - 1].cur else ms[0].cur;
        const c = l.caretOf(t, .{ .at = from.caret, .up = from.upstream });
        if (if (down) c.k + 1 >= l.lines.len else c.k == 0) return;
        const goal = from.goal_x orelse c.x;
        const p = l.onLine(t, if (down) c.k + 1 else c.k - 1, goal);
        // A middle-click paste still being read was for one caret.
        ed.st.primary_pending = false;
        ed.pushMain();
        ed.place(p, false);
        ed.st.goal_x = goal;
        ed.merge();
    }

    /// Ctrl+D: with nothing selected, the word at the main caret (or
    /// ending there); else the next occurrence of the main selection's
    /// text after it, wrapping, one no caret holds, as a new main caret.
    fn nextOccurrence(ed: *Editor) error{OutOfMemory}!void {
        const t = ed.text.items;
        const st = ed.st;
        if (st.caret == st.anchor) {
            const at = st.caret;
            const w = if (at < t.len and edit.isWord(t[at]))
                edit.wordAround(t, at)
            else if (at > 0 and edit.isWord(t[at - 1]))
                edit.wordAround(t, at - 1)
            else
                return;
            ed.place(.{ .at = w[0] }, false);
            ed.place(.{ .at = w[1] }, true);
            // Over another caret: merged before the next event edits.
            ed.merge();
            return;
        }
        if (st.more_n + 1 >= max_carets) return;
        const lo = @min(st.caret, st.anchor);
        const hi = @max(st.caret, st.anchor);
        const needle = t[lo..hi];
        const ms = try ed.marks();
        var from = hi;
        var wrapped = false;
        while (true) {
            const found = std.mem.indexOfPos(u8, t, from, needle) orelse {
                if (wrapped) return;
                wrapped = true;
                from = 0;
                continue;
            };
            if (wrapped and found >= lo) return; // all the way round
            const end = found + needle.len;
            const taken = for (ms) |mk| {
                if (found < @max(mk.cur.caret, mk.cur.anchor) and end > @min(mk.cur.caret, mk.cur.anchor)) break true;
            } else false;
            if (!taken) {
                ed.pushMain();
                ed.place(.{ .at = found }, false);
                ed.place(.{ .at = end }, true);
                return ed.merge();
            }
            from = found + 1;
        }
    }

    /// Whether any caret has a selection.
    fn anySelected(ed: *const Editor) bool {
        if (ed.st.caret != ed.st.anchor) return true;
        for (ed.st.more[0..ed.st.more_n]) |c| if (c.caret != c.anchor) return true;
        return false;
    }

    /// What Ctrl+C copies: the selections in text order, a newline
    /// between each (in the arena with several).
    fn selectedAll(ed: *Editor) error{OutOfMemory}![]const u8 {
        if (ed.st.more_n == 0) return ed.selected();
        var out: std.ArrayList(u8) = .empty;
        for (try ed.marks()) |mk| {
            const lo = @min(mk.cur.caret, mk.cur.anchor);
            const hi = @max(mk.cur.caret, mk.cur.anchor);
            if (lo == hi) continue;
            if (out.items.len > 0) try out.append(ed.f.arena, '\n');
            try out.appendSlice(ed.f.arena, ed.text.items[lo..hi]);
        }
        return out.items;
    }

    /// Each caret's selection, in text order: what an edit replaces.
    fn selections(ed: *Editor) error{OutOfMemory}![]Spot {
        const ms = try ed.marks();
        const cuts = try ed.f.arena.alloc(Spot, ms.len);
        for (ms, cuts) |mk, *c| {
            c.* = .{ .lo = @min(mk.cur.caret, mk.cur.anchor), .hi = @max(mk.cur.caret, mk.cur.anchor), .mark = mk };
            ed.widen(c);
        }
        return cuts;
    }

    /// Backspace (Delete) at every caret: its selection, else the
    /// character (Ctrl: word) before (after) it. One reaching into a
    /// fold deletes nothing and asks for it open.
    fn erase(ed: *Editor, back: bool, word: bool) error{OutOfMemory}!void {
        const t = ed.text.items;
        const cuts = try ed.selections();
        for (cuts) |*c| if (c.lo == c.hi) {
            const at = c.mark.cur.caret;
            const to = if (back)
                (if (word) edit.wordLeft(t, at) else edit.prevCluster(t, at))
            else
                (if (word) edit.wordRight(t, at) else edit.nextCluster(t, at));
            c.lo = @min(at, to);
            c.hi = @max(at, to);
            // Next to an atomic range: it goes whole.
            ed.widen(c);
            // Into a fold: open it rather than delete unseen text.
            if (ed.opts.folds.len > 0) if ((try ed.lines()).foldIn(c.lo, c.hi)) |fs| {
                c.lo = at;
                c.hi = at;
                try ed.askUnfold(fs.k);
            };
        };
        if (try ed.replaceAll("", cuts)) ed.result.changed = true;
    }

    /// Puts `s` over every caret's selection; true when the text changed.
    fn replace(ed: *Editor, s: []const u8) error{OutOfMemory}!bool {
        return ed.replaceAll(s, try ed.selections());
    }

    /// Puts `s` over `cuts` (in text order, one per caret), noting it in
    /// the history as one step; each caret after what it put. Made from
    /// the text's end, so no edit moves the offsets of those still to
    /// make; one reaching into the next is cut where the one before it
    /// ends (a Ctrl+Delete never deletes past the next caret's edit).
    /// True when the text changed. Out of memory changes nothing.
    fn replaceAll(ed: *Editor, s: []const u8, cuts: []Spot) error{OutOfMemory}!bool {
        for (1..cuts.len) |k| {
            // One reaching past the next's start stops there (a Ctrl+Delete
            // over the next caret's selection); one reaching back into the
            // one before (a Ctrl+Backspace) starts where it ends.
            cuts[k - 1].hi = @max(cuts[k - 1].lo, @min(cuts[k - 1].hi, cuts[k].lo));
            cuts[k].lo = @max(cuts[k].lo, cuts[k - 1].hi);
            cuts[k].hi = @max(cuts[k].hi, cuts[k].lo);
        }
        // How much the text grows at most on the way: room first, so
        // the history never notes an edit the text didn't get.
        var changes: usize = 0;
        var grow: isize = 0;
        var most: isize = 0;
        var k = cuts.len;
        while (k > 0) {
            k -= 1;
            const c = cuts[k];
            if (c.lo == c.hi and s.len == 0) continue;
            changes += 1;
            grow += @as(isize, @intCast(s.len)) - @as(isize, @intCast(c.hi - c.lo));
            most = @max(most, grow);
        }
        if (changes == 0) return false;
        try ed.text.ensureUnusedCapacity(ed.gpa, @intCast(most));
        const t = ed.text.items;
        if (ed.opts.history) |h| {
            const before = struct {
                fn of(c: Spot) edit.TextHistory.Caret {
                    return .{ .caret = c.mark.cur.caret, .anchor = c.mark.cur.anchor, .main = c.mark.main };
                }
            }.of;
            if (cuts.len == 1) {
                try h.record(cuts[0].lo, t[cuts[0].lo..cuts[0].hi], s, before(cuts[0]));
            } else {
                // Every caret, those with nothing to do too, so an undo
                // puts each back.
                const step = try ed.f.arena.alloc(edit.TextHistory.Change, cuts.len);
                for (step, 0..) |*ch, n| {
                    const c = cuts[cuts.len - 1 - n];
                    ch.* = .{ .at = c.lo, .removed = t[c.lo..c.hi], .put = s, .before = before(c) };
                }
                try h.recordStep(step);
            }
        }
        k = cuts.len;
        while (k > 0) {
            k -= 1;
            const c = cuts[k];
            if (c.lo == c.hi and s.len == 0) continue;
            ed.text.replaceRangeAssumeCapacity(c.lo, c.hi - c.lo, s);
        }
        ed.moveAtoms(cuts, s.len);
        // Each caret after what it put, moved by the edits before it.
        var buf: [max_carets]Mark = undefined;
        const ms = buf[0..cuts.len];
        var delta: isize = 0;
        for (cuts, ms) |c, *mk| {
            const at: usize = @intCast(@as(isize, @intCast(c.lo + s.len)) + delta);
            mk.* = .{ .cur = .{ .caret = at, .anchor = at, .goal_x = c.mark.cur.goal_x }, .main = c.mark.main };
            delta += @as(isize, @intCast(s.len)) - @as(isize, @intCast(c.hi - c.lo));
        }
        ed.setMarks(ms);
        ed.lay = null;
        ed.follow = true;
        return true;
    }

    /// Puts `raw` (cleaned, cut to `max_len`) over every caret's
    /// selection.
    fn insert(ed: *Editor, raw: []const u8) error{OutOfMemory}!bool {
        var s = try edit.clean(ed.f.arena, raw, .lines);
        const cuts = try ed.selections();
        var selected_n: usize = 0;
        for (cuts) |c| selected_n += c.hi - c.lo;
        const room = (ed.opts.max_len -| (ed.text.items.len - selected_n)) / cuts.len;
        if (s.len > room) {
            var n = room;
            while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
            s = s[0..n];
        }
        if (s.len == 0) return false;
        return ed.replaceAll(s, cuts);
    }
};

/// A caret as the editor works on several: the main one marked.
const Mark = struct {
    cur: Cursor,
    main: bool = false,

    fn before(_: void, a: Mark, b: Mark) bool {
        const alo = @min(a.cur.caret, a.cur.anchor);
        const blo = @min(b.cur.caret, b.cur.anchor);
        if (alo != blo) return alo < blo;
        return @max(a.cur.caret, a.cur.anchor) < @max(b.cur.caret, b.cur.anchor);
    }
};

/// What an edit replaces at one caret: bytes `lo..hi`.
const Spot = struct { lo: usize, hi: usize, mark: Mark };

/// Whether the frame took input for the area `id`: a key, text, preedit
/// or paste sent to it (`common.sentTo`: by focus in a frame built by
/// hand), a press on it, a middle-click paste. Its carets' blink starts
/// over.
fn tookInput(f: *const Ui.Frame, id: Id, i: Interaction) bool {
    if (i.pressed) return true;
    for (f.events, 0..) |e, n| switch (e) {
        .key, .text, .preedit, .paste => if (common.sentTo(f, n, id, i)) return true,
        .pointer_button => if (common.middlePressed(f, n, id, i)) return true,
        else => {},
    };
    return false;
}

/// Scrolling, drawing and the caret for input methods.
fn draw(f: *Ui.Frame, id: Id, rect: Rect, inner: Rect, i: Interaction, ed: *Editor) error{OutOfMemory}!void {
    const st = ed.st;
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    const edge = @max(1, @round(f.scale));
    try f.draw(.{ .rect = .{ .bounds = rect, .color = if (ed.opts.disabled) c.surface else c.background, .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = rect, .color = c.border, .width = edge, .radius = .all(radius) } });
    if (i.focused) try common.focusEdge(f, rect, radius);
    if (f.faces.len == 0) return;

    // The preedit goes in at the caret, for show.
    const text = ed.text.items;
    const pre = st.preedit.slice();
    const shown = if (pre.len == 0) text else try std.mem.concat(f.arena, u8, &.{ text[0..st.caret], pre, text[st.caret..] });
    const caret_at = st.caret + if (pre.len == 0) 0 else @as(usize, st.preedit.cursor orelse st.preedit.len);
    const l0 = try ed.lines();
    const flats = if (pre.len == 0) ed.flats else try shifted(f.arena, ed.flats, st.caret, pre.len);
    const l = if (pre.len == 0) l0 else try layout(f, shown, inner.w, flats, ed.opts.folds);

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
    // A caret in a fold has no row of its own: its header is scrolled
    // to now, and the caret once the fold opens. So is a caret below the
    // fold the selection's other end opens: its row moves down.
    const was_pending = st.follow_pending;
    const opens_above = if (l0.foldAt(st.anchor)) |fs| fs.at < st.caret else false;
    st.follow_pending = (ed.follow or was_pending) and (l.foldAt(caret_at) != null or opens_above);
    if (ed.follow or (was_pending and !st.follow_pending)) {
        if (cy < st.scroll.y) st.scroll.y = cy;
        if (cy + l.line_h > st.scroll.y + inner.h) st.scroll.y = cy + l.line_h - inner.h;
        st.scroll.y = @max(0, st.scroll.y);
    }
    const ox = inner.x;
    const oy = inner.y - @as(f32, @floatCast(st.scroll.y));

    const clip: Rect = .{ .x = rect.x + edge, .y = rect.y + edge, .w = @max(0, rect.w - 2 * edge), .h = @max(0, rect.h - 2 * edge) };
    try f.draw(.{ .push_clip = clip });
    // No selection, and only the main caret, shows while an input method
    // composes.
    const ms: []const Mark = if (pre.len == 0) try ed.marks() else &.{};
    var sels: std.ArrayList([2]usize) = .empty;
    for (ms) |mk| if (mk.cur.caret != mk.cur.anchor) try sels.append(f.arena, .{ @min(mk.cur.caret, mk.cur.anchor), @max(mk.cur.caret, mk.cur.anchor) });
    const sel_color = if (i.focused) c.selection else c.selection_unfocused;
    const nl_w = @round(f.theme.text_sizes.body * f.scale / 3);
    const base = if (ed.opts.disabled) c.text_muted else c.text;
    const under = underlineAt(f);
    // Chips, moved past a preedit (shown at the caret, never inside one).
    const atoms = try f.arena.dupe(Atomic, ed.atoms);
    for (atoms) |*r| if (r.start >= st.caret) {
        r.start += pre.len;
        r.end += pre.len;
    };
    const chip_pad = @round(2 * f.scale);
    for (l.lines) |ln| {
        const top = oy + ln.y;
        if (top + l.line_h < rect.y or top > rect.y + rect.h) continue;
        const line_text = shown[ln.start..ln.end];
        const here_flats = within(flats, ln.start, ln.end);
        // Under everything: a pill behind each piece of a chip's text.
        for (atoms) |r| if (r.chip and r.start < ln.end and r.end > ln.start) for (try piecesOf(f.arena, ln, line_text, .{ .start = r.start, .end = r.end })) |sp| {
            const pill: Rect = .{ .x = ox + ln.x + sp.x0 - chip_pad, .y = top + l.glyph_top, .w = sp.x1 - sp.x0 + 2 * chip_pad, .h = l.glyph_h };
            try f.draw(.{ .rect = .{ .bounds = pill, .color = c.control, .radius = .all(pill.h / 2) } });
            if (f.theme.level == .aaa) try f.draw(.{ .border = .{ .bounds = pill, .color = c.border, .width = edge, .radius = .all(pill.h / 2) } });
        };
        // Span backgrounds (search hits) under the selection, as editors
        // draw them.
        for (here_flats) |fl| if (fl.background) |bg| for (try piecesOf(f.arena, ln, line_text, fl)) |sp| {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = ox + ln.x + sp.x0, .y = top + l.band_top, .w = sp.x1 - sp.x0, .h = l.band_h }, .color = bg } });
        };
        for (sels.items) |sel| if (sel[0] <= ln.end and sel[1] > ln.start) {
            const a = @max(sel[0], ln.start) - ln.start;
            const b = @min(sel[1], ln.end) - ln.start;
            if (a < b) for (try hit.selection(f.arena, ln.run, line_text, a, b)) |sp| {
                try f.draw(.{ .rect = .{ .bounds = .{ .x = ox + ln.x + sp.x0, .y = top + l.band_top, .w = sp.x1 - sp.x0, .h = l.band_h }, .color = sel_color } });
            };
            // The newline selected too: a sliver past the line's end.
            if (!ln.soft and sel[1] > ln.end and ln.end < shown.len) {
                try f.draw(.{ .rect = .{ .bounds = .{ .x = ox + ln.x + ln.run.width, .y = top + l.band_top, .w = nl_w, .h = l.band_h }, .color = sel_color } });
            }
        };
        const colored = try colorsIn(f.arena, here_flats, ln.start, ln.end, base, sels.items);
        try text_run.drawColored(&f.list, f.arena, ln.run, ox + ln.x, top + l.baseline, base, colored, -std.math.inf(f32), std.math.inf(f32));
        // Underlines over the text, each piece on its own.
        for (here_flats) |fl| if (fl.underline.kind != .none) for (try piecesOf(f.arena, ln, line_text, fl)) |sp| {
            const color = fl.underline.color orelse fl.color orelse base;
            try drawUnderline(f, fl.underline.kind, ox + ln.x + sp.x0, ox + ln.x + sp.x1, top + l.baseline, top + l.line_h, under, color);
        };
        // A folded header's placeholder: a pill holding an ellipsis.
        if (ln.fold != null) {
            var pill = l.pillOf(f, ln);
            pill.x += ox;
            pill.y += oy;
            try f.draw(.{ .rect = .{ .bounds = pill, .color = c.control, .radius = .all(pill.h / 2) } });
            try icon.icon(f, pill, lucide.ellipsis, .{ .size = pill.h / f.scale, .color = c.text_muted });
            if (i.hovered) if (f.pointer) |raw| if (f.layoutPoint(raw)) |pt| if (pt.x >= pill.x and pt.x < pill.x + pill.w and pt.y >= pill.y and pt.y < pill.y + pill.h) {
                f.cursor = .pointer;
            };
        }
    }
    if (shown.len == 0 and ed.opts.placeholder.len > 0) {
        // On the first line's baseline, where typed text sits, at any
        // line height (#959); too wide, cut with an ellipsis inside the
        // padding (#1001).
        const dir = bidi.paragraphDirection(ed.opts.placeholder);
        const r = try label.ellipsized(f, ed.opts.placeholder, f.theme.text_sizes.body * f.scale, inner.w, dir);
        const x = if (dir == .rtl or f.direction == .rtl) ox + inner.w - r.width else ox;
        try text_run.draw(&f.list, f.arena, r, x, oy + l.baseline, c.text_muted);
    }
    const caret: Rect = .{ .x = @round(ox + cp.x), .y = oy + cy32 + l.caret_top, .w = edge, .h = l.caret_h };
    if (pre.len > 0) {
        const ln = l.lines[cp.k];
        const a = ox + ln.x + hit.caretX(ln.run, shown[ln.start..ln.end], @min(st.caret -| ln.start, ln.end - ln.start));
        const b = ox + ln.x + hit.caretX(ln.run, shown[ln.start..ln.end], @min((st.caret + pre.len) -| ln.start, ln.end - ln.start));
        const y = oy + cy32 + l.baseline + @round(2 * f.scale) + edge / 2;
        try f.draw(.{ .line = .{ .from = .{ .x = a, .y = y }, .to = .{ .x = b, .y = y }, .width = edge, .color = c.text } });
    }
    if (i.focused and st.blink.shown(f, ed.anySelected())) {
        try f.draw(.{ .rect = .{ .bounds = caret, .color = c.caret } });
        for (ms) |mk| if (!mk.main) {
            const at = l.caretOf(shown, .{ .at = mk.cur.caret, .up = mk.cur.upstream });
            try f.draw(.{ .rect = .{ .bounds = .{ .x = @round(ox + at.x), .y = oy + l.lines[at.k].y + l.caret_top, .w = edge, .h = l.caret_h }, .color = c.caret } });
        };
    }
    try f.draw(.pop_clip);
    ed.result.visible = try visibleOf(f.arena, l, oy, clip, .{ .at = st.caret, .n = pre.len }, cp.k);
    ed.result.visible.scroll_y = st.scroll.y;
    try st.scroll.bars(f, scroll_id, bounds, f.theme.scrollbar());
    // Where it's drawn (review of #997: through a transform around it).
    if (i.focused) {
        const drawn = f.drawnRect(caret);
        f.text_area = .{ .x = drawn.x, .y = drawn.y, .w = drawn.w, .h = drawn.h };
    }
}

/// An event's point in the space the area is laid out in (review of
/// #997: a transform around it).
fn local(f: *const Ui.Frame, x: f32, y: f32) @import("../platform/event.zig").Event.Point {
    return f.layoutPoint(.{ .x = x, .y = y }) orelse .{ .x = x, .y = y };
}

/// The logical lines of `l` (drawn with its top at `oy`) with a row in
/// `clip`, for `Result.visible`. Byte offsets are the text's: a preedit
/// of `pre.n` bytes shown at `pre.at` taken out. `caret_row` is the
/// caret's row.
fn visibleOf(arena: std.mem.Allocator, l: Layout, oy: f32, clip: Rect, pre: struct { at: usize, n: usize }, caret_row: usize) error{OutOfMemory}!Visible {
    var out: std.ArrayList(VisibleLine) = .empty;
    var v: Visible = .{ .row_h = l.line_h, .baseline = l.baseline, .clip = clip, .count = l.count, .current = l.lines[caret_row].para };
    const real = struct {
        fn of(x: usize, p: @TypeOf(pre)) usize {
            return if (x <= p.at) x else if (x >= p.at + p.n) x - p.n else p.at;
        }
    }.of;
    var first: usize = 0; // the row starting this line
    for (l.lines, 0..) |ln, k| {
        if (ln.soft) continue;
        // Rows first..k are line `ln.para`.
        const top = oy + l.lines[first].y;
        const bottom = oy + ln.y + l.line_h;
        if (bottom >= clip.y and top <= clip.y + clip.h) try out.append(arena, .{
            .index = ln.para,
            .start = real(l.lines[first].start, pre),
            .end = real(ln.end, pre),
            .y = top,
            .rows = k + 1 - first,
        });
        first = k + 1;
    }
    v.lines = out.items;
    return v;
}

/// What of `fl` shows on line `ln` (its text `line_text`): a span on
/// screen for each piece, several where the direction changes.
fn piecesOf(arena: std.mem.Allocator, ln: Line, line_text: []const u8, fl: Flat) error{OutOfMemory}![]const hit.Span {
    const a = @max(fl.start, ln.start) - ln.start;
    const b = @min(fl.end, ln.end) - ln.start;
    if (a >= b) return &.{};
    return hit.selection(arena, ln.run, line_text, a, b);
}

/// The primary face's underline at the body size, in whole pixels.
fn underlineAt(f: *const Ui.Frame) measure.Underline {
    return underlineMetrics(f, f.theme.text_sizes.body);
}

/// The underline for the frame's faces at text size `size` (logical
/// pixels), in whole pixels at the frame's scale, at least one thick: what
/// a text area draws its span underlines with. For `drawUnderline` in an
/// app that draws its own text.
pub fn underlineMetrics(f: *const Ui.Frame, size: f32) measure.Underline {
    const u = measure.underlineFor(f.faces, size * f.scale);
    return .{ .top = @round(u.top), .thickness = @max(1, @round(u.thickness)) };
}

/// An underline from `x0` to `x1` under the baseline at `baseline`: a
/// line, or a wave of quadratic curves (`u.thickness` up and down, a
/// crest every 3 thicknesses) around where the line would be, lifted to
/// stay above `bottom` (the line box's): it never reaches the next line.
/// In pixels, `u` from `underlineMetrics`: the text area's own, for an
/// app drawing its own text (an editor over a rope, a terminal).
pub fn drawUnderline(f: *Ui.Frame, kind: Underline.Kind, x0: f32, x1: f32, baseline: f32, bottom: f32, u: measure.Underline, color: Color) error{OutOfMemory}!void {
    const t = u.thickness;
    switch (kind) {
        .none => {},
        .straight => {
            const y = baseline + u.top + t / 2;
            try f.draw(.{ .line = .{ .from = .{ .x = x0, .y = y }, .to = .{ .x = x1, .y = y }, .width = t, .color = color } });
        },
        .wavy => {
            const mid = @min(baseline + u.top + t / 2, bottom - 1.5 * t);
            const half = 3 * t;
            var b = @import("../render/path.zig").Builder.init(f.arena);
            try b.moveTo(.{ .x = x0, .y = mid });
            var x = x0;
            var up = true;
            while (x < x1) : (up = !up) {
                const to = @min(x1, x + half);
                try b.quadTo(.{ .x = (x + to) / 2, .y = if (up) mid - 2 * t else mid + 2 * t }, .{ .x = to, .y = mid });
                x = to;
            }
            try f.draw(.{ .path = .{ .segments = b.segments.items, .paint = .{ .solid = color }, .stroke = .{ .width = t } } });
        },
    }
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

test "#625: an app draws the text area's underlines: a straight line under the baseline, a wave kept inside its line" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]f32{ 1, 2 }) |scale| {
        var f = try t.frame(300, 200, scale);
        const u = underlineMetrics(&f, 14);
        try testing.expectEqual(u, underlineAt(&f)); // the text area's at the body size
        try testing.expect(u.thickness >= 1 and u.top == @round(u.top));
        try drawUnderline(&f, .straight, 10, 50, 30, 36, u, red);
        try drawUnderline(&f, .wavy, 10, 50, 30, 36, u, red);
        const cmds = f.list.commands.items;
        const line = cmds[cmds.len - 2].line;
        try testing.expectEqual(30 + u.top + u.thickness / 2, line.from.y);
        try testing.expectEqual(@as(f32, 10), line.from.x);
        try testing.expectEqual(@as(f32, 50), line.to.x);
        // A wave around its middle, from x0 to x1; its crests (a
        // thickness either side, a half stroke more) inside the line.
        const segs = cmds[cmds.len - 1].path.segments;
        const mid = segs[0].move.y;
        try testing.expectEqual(@as(f32, 10), segs[0].move.x);
        try testing.expectEqual(@as(f32, 50), segs[segs.len - 1].quad.to.x);
        try testing.expect(mid + 1.5 * u.thickness <= 36);
        for (segs[1..]) |sg| try testing.expectEqual(mid, sg.quad.to.y);
        try f.end();
    }
}

test "#642: a text area's carets blink as a text field's, shown at once on a key" {
    var a: Area = undefined;
    try a.init("one two");
    defer a.deinit();
    a.t.ui.system.caret_blink_ms = 1000;
    a.t.ui.clock_ms = 10_000;
    try a.typed("x");
    const caret_color = a.f.theme.colors.caret;
    try testing.expectEqual(1, countColored(&a.f, .rect, caret_color));
    try testing.expectEqual(500, a.f.redraw_in.?);
    a.t.ui.clock_ms = 10_500;
    try a.frame();
    try testing.expectEqual(0, countColored(&a.f, .rect, caret_color));
    try a.key(.left);
    try testing.expectEqual(1, countColored(&a.f, .rect, caret_color));
    a.t.ui.clock_ms = 21_000; // 10 s idle: still, shown
    try a.frame();
    try testing.expectEqual(1, countColored(&a.f, .rect, caret_color));
    try testing.expectEqual(null, a.f.redraw_in);
}

test "review of #658: a key in a frame built by hand (no targets) starts the blink over, as it moves the caret" {
    var a: Area = undefined;
    try a.init("one two");
    defer a.deinit();
    a.t.ui.system.caret_blink_ms = 1000;
    a.t.ui.clock_ms = 10_000;
    try a.typed("x");
    a.t.ui.clock_ms = 10_500; // the hidden half
    t_ui.key(&a.t.ui, .left);
    a.f = try a.t.frame(300, 200, 1);
    a.f.targets = &.{}; // routed by focus, as a hand-built frame is
    var o = a.opts;
    o.history = &a.history;
    a.last = try textArea(&a.f, here, box, testing.allocator, &a.text, o);
    try testing.expectEqual(@as(?i64, 10_500), a.st().blink.from);
    try a.f.end();
}

test "review of #658: a middle-click paste on a focused area starts the blink over" {
    var a: Area = undefined;
    try a.init("one two");
    defer a.deinit();
    a.t.ui.system.caret_blink_ms = 1000;
    a.t.ui.clock_ms = 10_000;
    try a.typed("x");
    a.t.ui.clock_ms = 10_500;
    a.t.ui.addEvent(.{ .pointer_motion = .{ .x = box.x + 30, .y = box.y + 5 } });
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = box.x + 30, .y = box.y + 5 } });
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = false, .x = box.x + 30, .y = box.y + 5 } });
    try a.frame();
    try testing.expectEqual(1, countColored(&a.f, .rect, a.f.theme.colors.caret));
}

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
    /// The area built moved this far right (a transform).
    moved_by: ?f32 = null,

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
        if (a.moved_by) |d| try a.f.pushTransform(.translation(d, 0));
        a.last = try textArea(&a.f, here, box, testing.allocator, &a.text, o);
        if (a.moved_by != null) try a.f.popTransform();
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
        return layout(&a.f, a.text.items, innerOf(&a.f, box).w, try flatten(a.f.arena, a.text.items, a.opts.spans), a.opts.folds);
    }
};

test "review of #997: an area moved 100 px places its caret where its text is drawn and tells the input method there" {
    var a: Area = undefined;
    try a.init("hello world, hello");
    defer a.deinit();
    try a.key(.end);
    const at = a.f.text_area.?.x;
    a.moved_by = 100;
    try a.frame();
    try testing.expectApproxEqAbs(at + 100, a.f.text_area.?.x, 0.5);
    t_ui.click(&a.t.ui, box.x + 2 + 100, box.y + 2); // the drawn start
    try a.frame();
    try testing.expectEqual(0, a.caret());
}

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

test "#959: at a style's line height (1, 1.5, 2) rows are its multiple of the size apart, glyphs centred; carets, clicks, Up/Down and selections follow the line box" {
    for ([_]f32{ 1, 1.5, 2 }) |mult| {
        var a: Area = undefined;
        try a.init("first\nsecond\nthird");
        defer a.deinit();
        a.t.ui.theme.line_height = mult;
        try a.frame();
        const size = a.f.theme.text_sizes.body;
        const l = try a.lines();
        const line_h = @max(@ceil(mult * size), l.glyph_h); // never under the glyphs
        try testing.expectEqual(line_h, l.line_h);
        for (l.lines, 0..) |ln, k| try testing.expectEqual(line_h * @as(f32, @floatFromInt(k)), ln.y);
        // The glyphs' box centred in the line, its baseline a whole pixel.
        try testing.expectEqual(@round((line_h - l.glyph_h) / 2), l.glyph_top);
        try testing.expectEqual(@round(l.baseline), l.baseline);
        const inner = innerOf(&a.f, box);
        try testing.expectEqual(line_h, a.last.visible.row_h);
        try testing.expectEqual(l.baseline, a.last.visible.baseline);
        var on_lines: usize = 0;
        for (a.f.list.commands.items) |c| if (c == .glyph) {
            const k = @round((c.glyph.y - inner.y - l.baseline) / line_h);
            try testing.expectEqual(inner.y + k * line_h + l.baseline, c.glyph.y);
            on_lines += 1;
        };
        try testing.expect(on_lines > 0);
        // A click on the middle of the third line: its start.
        t_ui.click(&a.t.ui, inner.x + 1, inner.y + 2 * line_h + line_h / 2);
        try a.frame();
        try testing.expectEqual(13, a.caret());
        // Up keeps the column, a line up.
        try a.key(.right);
        try a.key(.up);
        try testing.expectEqual(7, a.caret());
        // The caret inside its line box.
        var carets: usize = 0;
        for (a.f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, a.f.theme.colors.caret)) {
            try testing.expect(c.rect.bounds.y >= inner.y + line_h - 0.01);
            try testing.expect(c.rect.bounds.y + c.rect.bounds.h <= inner.y + 2 * line_h + 0.01);
            carets += 1;
        };
        try testing.expectEqual(1, carets);
        // A selection over all three lines: each line's part its whole line
        // box, touching the next, none overlapping.
        a.st().anchor = 0;
        a.st().caret = a.text.items.len;
        try a.frame();
        var tops: [8]f32 = undefined;
        var n: usize = 0;
        for (a.f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, a.f.theme.colors.selection)) {
            try testing.expectEqual(line_h, c.rect.bounds.h);
            if (n == 0 or tops[n - 1] != c.rect.bounds.y) {
                tops[n] = c.rect.bounds.y;
                n += 1;
            }
        };
        try testing.expectEqual(3, n);
        for (tops[0..n], 0..) |y, k| try testing.expectEqual(inner.y + line_h * @as(f32, @floatFromInt(k)), y);
    }
}

test "#959 review: a placeholder sits on the first line's baseline at line heights 1, 1.5 and 2, inside the area's clip" {
    for ([_]?f32{ null, 1, 1.5, 2 }) |mult| {
        var a: Area = undefined;
        try a.init("");
        defer a.deinit();
        a.opts.placeholder = "Message";
        a.t.ui.theme.line_height = mult;
        try a.frame();
        const l = try a.lines();
        const inner = innerOf(&a.f, box);
        var glyphs: usize = 0;
        var clipped = false;
        var depth: usize = 0;
        for (a.f.list.commands.items) |c| switch (c) {
            .push_clip => depth += 1,
            .pop_clip => depth -= 1,
            .glyph => |g| {
                try testing.expectEqual(inner.y + l.baseline, g.y);
                try testing.expectEqual(a.f.theme.colors.text_muted, g.color);
                clipped = clipped or depth > 0;
                glyphs += 1;
            },
            else => {},
        };
        try testing.expectEqual("Message".len, glyphs);
        try testing.expect(clipped);
    }
}

test "#1001: a placeholder too wide ends in an ellipsis inside the padding, on the baseline, either direction" {
    for ([_][]const u8{ "Message Fake (Enter to send, Shift+Enter for a new line)", "\u{5d4}\u{5d5}\u{5d3}\u{5e2}\u{5d4} \u{5d0}\u{5e8}\u{5d5}\u{5db}\u{5d4} \u{5de}\u{5d0}\u{5d5}\u{5d3} \u{5de}\u{5d0}\u{5d5}\u{5d3} \u{5de}\u{5d0}\u{5d5}\u{5d3} \u{5de}\u{5d0}\u{5d5}\u{5d3}" }) |text| {
        var a: Area = undefined;
        try a.init("");
        defer a.deinit();
        a.opts.placeholder = text;
        try a.frame();
        const inner = innerOf(&a.f, box);
        const l = try a.lines();
        var glyphs: usize = 0;
        var right: f32 = -std.math.inf(f32);
        var left: f32 = std.math.inf(f32);
        for (a.f.list.commands.items) |c| if (c == .glyph) {
            const g = c.glyph;
            try testing.expectEqual(inner.y + l.baseline, g.y);
            // The ink's right edge as damage counts it (a pixel around); the
            // pen's place on the left.
            const gb = @import("../render/damage.zig").bounds(c, a.t.ui.glyphs.fonts.items) orelse continue;
            right = @max(right, @as(f32, @floatFromInt(gb.x1)));
            left = @min(left, g.x);
            glyphs += 1;
        };
        try testing.expect(glyphs > 0 and glyphs < std.unicode.utf8CountCodepoints(text) catch unreachable);
        try testing.expect(left >= inner.x - 2);
        try testing.expect(right <= inner.x + inner.w + 2);
    }
}

test "#959: with no line height set a text area lays out as it did: the font's line, selections in the glyphs' box" {
    var a: Area = undefined;
    try a.init("first\nsecond");
    defer a.deinit();
    const before = try a.lines();
    const m = measure.lineMetricsFor(a.f.faces, "first", a.f.theme.text_sizes.body);
    try testing.expectEqual(@max(1, @ceil(m.height)), before.line_h);
    a.st().anchor = 0;
    a.st().caret = a.text.items.len;
    try a.frame();
    for (a.f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, a.f.theme.colors.selection)) {
        try testing.expectEqual(before.glyph_h, c.rect.bounds.h);
    };
    // NaN or 0 are no line height.
    for ([_]f32{ std.math.nan(f32), 0, -2 }) |bad| {
        a.t.ui.theme.line_height = bad;
        try a.frame();
        try testing.expectEqual(before.line_h, (try a.lines()).line_h);
    }
}

test "#959: in a font with a line gap, selections fill the glyphs' box with no line height set, the whole line box with one" {
    const TestFont = @import("../font/test_font.zig").TestFont;
    var tf: TestFont = .{}; // a line gap of 90 units, glyphs for A..C
    defer tf.deinit();
    var a: Area = undefined;
    try a.init("ABC\nCBA");
    defer a.deinit();
    var gap = try Font.parse(try tf.build(false));
    var faces = [_]Face{.{ .font = &gap, .id = try a.t.ui.glyphs.addFont(gap) }};
    a.t.ui.faces = &faces;
    a.st().anchor = 0;
    a.st().caret = a.text.items.len;
    for ([_]?f32{ null, 1.5 }) |mult| {
        a.t.ui.theme.line_height = mult;
        try a.frame();
        const l = try a.lines();
        try testing.expect(l.glyph_h < l.line_h or mult != null);
        var n: usize = 0;
        for (a.f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, a.f.theme.colors.selection)) {
            try testing.expectEqual(if (mult == null) l.glyph_h else l.line_h, c.rect.bounds.h);
            n += 1;
        };
        try testing.expect(n >= 2);
    }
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
    const l = try layout(&f, "A\r\nB", 1000, &.{}, &.{});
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

fn expectFlats(want: []const Flat, text: []const u8, spans: []const Span) !void {
    const got = try flatten(testing.allocator, text, spans);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(Flat, want, got);
}

test "overlapping spans: the last to set color, background or underline wins; bold holds where any sets it" {
    const wavy: Underline = .{ .kind = .wavy, .color = red };
    const text = "abcdefghijklmnopqrst";
    try expectFlats(&.{
        .{ .start = 0, .end = 3, .color = red },
        .{ .start = 3, .end = 5, .color = red, .background = yellow },
        .{ .start = 5, .end = 8, .color = blue, .style = .{ .bold = true }, .background = yellow },
        .{ .start = 8, .end = 12, .color = blue, .style = .{ .bold = true } },
        .{ .start = 12, .end = 15, .color = blue, .style = .{ .bold = true }, .underline = wavy },
        .{ .start = 15, .end = 20, .underline = wavy },
    }, text, &.{
        .{ .start = 0, .end = 10, .color = red },
        .{ .start = 5, .end = 15, .color = blue, .bold = true },
        .{ .start = 3, .end = 8, .background = yellow },
        .{ .start = 12, .end = 20, .underline = wavy },
    });
    // Order is priority, not position: the earlier-starting span given
    // last wins where they meet; a later span without bold keeps it.
    try expectFlats(&.{
        .{ .start = 0, .end = 10, .color = red, .style = .{ .bold = true } },
        .{ .start = 10, .end = 15, .color = blue, .style = .{ .bold = true } },
    }, text, &.{
        .{ .start = 5, .end = 15, .color = blue, .bold = true },
        .{ .start = 0, .end = 10, .color = red, .bold = true },
    });
    try expectFlats(&.{
        .{ .start = 0, .end = 2, .style = .{ .italic = true } },
        .{ .start = 2, .end = 4, .color = red, .style = .{ .italic = true } },
        .{ .start = 4, .end = 6, .color = red },
    }, text, &.{
        .{ .start = 0, .end = 4, .italic = true },
        .{ .start = 2, .end = 6, .color = red },
    });
}

test "hostile spans: past the end, reversed, empty or mid-character are cut or dropped" {
    // "é" is bytes 1..3.
    try expectFlats(&.{
        .{ .start = 1, .end = 6, .color = red },
    }, "héllo", &.{
        .{ .start = 3, .end = 2, .color = red },
        .{ .start = 2, .end = 999, .color = red },
        .{ .start = 900, .end = 999, .color = red },
        .{ .start = 4, .end = 4, .color = red },
        .{ .start = std.math.maxInt(usize), .end = 0, .color = red },
    });
    try expectFlats(&.{}, "", &.{.{ .start = 0, .end = 5, .color = red }});
    // A span with nothing to draw leaves no stretch.
    try expectFlats(&.{}, "abc", &.{.{ .start = 0, .end = 3 }});
}

test "flattening random spans gives what each byte's spans say, merged" {
    var prng: std.Random.DefaultPrng = .init(521);
    const rnd = prng.random();
    const colors = [_]?Color{ null, red, blue };
    const backs = [_]?Color{ null, yellow };
    const lines = [_]Underline{ .{}, .{ .kind = .wavy, .color = red }, .{ .kind = .straight } };
    var spans: [24]Span = undefined;
    const text = "abcdefghijklmnopqrstuvwxyz0123456789";
    for (0..200) |_| {
        const n = rnd.uintLessThan(usize, spans.len + 1);
        for (spans[0..n]) |*sp| sp.* = .{
            .start = rnd.uintLessThan(usize, text.len + 4),
            .end = rnd.uintLessThan(usize, text.len + 4),
            .color = colors[rnd.uintLessThan(usize, colors.len)],
            .background = backs[rnd.uintLessThan(usize, backs.len)],
            .underline = lines[rnd.uintLessThan(usize, lines.len)],
            .bold = rnd.boolean(),
            .italic = rnd.uintLessThan(u8, 4) == 0,
        };
        // Byte by byte: the last span over it to set each attribute.
        var want: std.ArrayList(Flat) = .empty;
        defer want.deinit(testing.allocator);
        for (0..text.len) |b| {
            var fl: Flat = .{ .start = b, .end = b + 1 };
            for (spans[0..n]) |sp| if (sp.start <= b and b < sp.end) {
                if (sp.color != null) fl.color = sp.color;
                if (sp.background != null) fl.background = sp.background;
                if (sp.underline.kind != .none) fl.underline = sp.underline;
                fl.style.bold = fl.style.bold or sp.bold;
                fl.style.italic = fl.style.italic or sp.italic;
            };
            if (fl.sameLook(.{ .start = b, .end = b + 1 })) continue;
            if (want.items.len > 0 and want.items[want.items.len - 1].end == b and want.items[want.items.len - 1].sameLook(fl)) {
                want.items[want.items.len - 1].end = b + 1;
            } else try want.append(testing.allocator, fl);
        }
        try expectFlats(want.items, text, spans[0..n]);
    }
}

test "ten thousand nested spans over 20 KB flatten in one pass, not one per stretch" {
    const gpa = testing.allocator;
    const text = try gpa.alloc(u8, 20_000);
    defer gpa.free(text);
    @memset(text, 'a');
    const spans = try gpa.alloc(Span, 10_000);
    defer gpa.free(spans);
    for (spans, 0..) |*sp, k| sp.* = .{ .start = k, .end = text.len - k, .color = red, .bold = true };
    const got = try flatten(gpa, text, spans);
    defer gpa.free(got);
    try testing.expectEqualSlices(Flat, &.{.{ .start = 0, .end = text.len, .color = red, .style = .{ .bold = true } }}, got);
}

test "flattening spans out of memory anywhere fails cleanly" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const spans = [_]Span{
                .{ .start = 0, .end = 10, .color = red },
                .{ .start = 5, .end = 15, .bold = true },
                .{ .start = 3, .end = 8, .background = yellow },
            };
            gpa.free(try flatten(gpa, "abcdefghijklmnopqrst", &spans));
        }
    }.run, .{});
}

test "folds: past the text cut or dropped, reversed and empty dropped, an outer fold hides those inside and overlapping it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try resolveFolds(arena.allocator(), &.{
        .{ .line = 20, .end = 25 }, // past the text (10 lines)
        .{ .line = 6, .end = 40 }, // cut to line 9
        .{ .line = 4, .end = 4 }, // empty
        .{ .line = 3, .end = 1 }, // reversed
        .{ .line = 1, .end = 5 }, // outer
        .{ .line = 2, .end = 3 }, // inside it
        .{ .line = 4, .end = 7 }, // overlapping it: its header hidden
        .{ .line = 1, .end = 2 }, // the same header, inside it
    }, 10);
    try testing.expectEqualSlices(Hidden, &.{
        .{ .k = 4, .line = 1, .end = 5 },
        .{ .k = 1, .line = 6, .end = 9 },
    }, got);
    try testing.expectEqual(0, (try resolveFolds(arena.allocator(), &.{.{ .line = 0, .end = 5 }}, 1)).len);
    // The same fold twice: once.
    try testing.expectEqualSlices(Hidden, &.{.{ .k = 0, .line = 0, .end = 2 }}, try resolveFolds(arena.allocator(), &.{ .{ .line = 0, .end = 2 }, .{ .line = 0, .end = 2 } }, 3));
}

/// The colors of the glyph commands drawn, in order.
fn glyphColors(f: *const Ui.Frame) ![]Color {
    var out: std.ArrayList(Color) = .empty;
    for (f.list.commands.items) |c| if (c == .glyph) try out.append(f.arena, c.glyph.color);
    return out.items;
}

/// How many commands of a kind are drawn in `color`.
fn countColored(f: *const Ui.Frame, comptime tag: std.meta.Tag(@import("../render/DrawList.zig").Command), color: Color) usize {
    var n: usize = 0;
    for (f.list.commands.items) |c| if (c == tag) {
        const col = switch (tag) {
            .rect => c.rect.color,
            .line => c.line.color,
            .path => c.path.paint.solid,
            else => unreachable,
        };
        n += @intFromBool(std.meta.eql(col, color));
    };
    return n;
}

const red: Color = .hex(0xff0000);
const blue: Color = .hex(0x0000ff);
const yellow: Color = .hex(0xffff00);

test "spans recolored each frame cost no reshaping; bold reshapes only its paragraph" {
    var a: Area = undefined;
    try a.init("let x = 1;\nsecond line\nthird line");
    defer a.deinit();
    a.opts.spans = &.{.{ .start = 0, .end = 3, .color = red }};
    try a.frame();
    try a.frame();
    const before = a.t.ui.runs.misses;
    a.opts.spans = &.{ .{ .start = 0, .end = 3, .color = blue }, .{ .start = 11, .end = 17, .background = yellow, .underline = .{ .kind = .wavy } } };
    try a.frame();
    try testing.expectEqual(before, a.t.ui.runs.misses);
    try testing.expectEqual(blue, (try glyphColors(&a.f))[0]);
    a.opts.spans = &.{.{ .start = 0, .end = 3, .color = blue, .bold = true }};
    try a.frame();
    try testing.expectEqual(1, a.t.ui.runs.misses - before);
}

test "span colors on the glyphs; selected text in the theme's text color; backgrounds under the selection" {
    var a: Area = undefined;
    try a.init("abc def");
    defer a.deinit();
    a.opts.spans = &.{.{ .start = 0, .end = 3, .color = red, .background = yellow }};
    a.st().anchor = 1;
    a.st().caret = 5;
    try a.frame();
    const c = a.f.theme.colors;
    const cols = try glyphColors(&a.f);
    try testing.expectEqual(red, cols[0]);
    for (cols[1..5]) |col| try testing.expectEqual(c.text, col);
    try testing.expectEqual(c.text, cols[6]);
    var bg: ?usize = null;
    var sel: ?usize = null;
    for (a.f.list.commands.items, 0..) |cmd, k| if (cmd == .rect) {
        if (std.meta.eql(cmd.rect.color, yellow)) bg = k;
        if (std.meta.eql(cmd.rect.color, c.selection)) sel = k;
    };
    try testing.expect(bg.? < sel.?);
}

test "underlines: straight is a line, wavy a path, one per piece across wrapped lines and a change of direction" {
    var a: Area = undefined;
    try a.init("the quick brown fox jumps over the lazy dog and keeps running far away");
    defer a.deinit();
    a.opts.spans = &.{.{ .start = 0, .end = 3, .color = red, .underline = .{ .kind = .straight } }};
    try a.frame();
    try testing.expectEqual(1, countColored(&a.f, .line, red)); // the text's color
    const l = try a.lines();
    try testing.expect(l.lines.len > 1);
    a.opts.spans = &.{.{ .start = 4, .end = a.text.items.len, .underline = .{ .kind = .wavy, .color = blue } }};
    try a.frame();
    try testing.expectEqual(l.lines.len, countColored(&a.f, .path, blue));
    // Under the baseline, within the line.
    const inner = innerOf(&a.f, box);
    var k: f32 = 0;
    for (a.f.list.commands.items) |cmd| if (cmd == .path) {
        const y = cmd.path.segments[0].move.y - inner.y - k * l.line_h;
        try testing.expect(y > l.baseline and y + 1.5 <= l.line_h);
        k += 1;
    };
    // Into a right-to-left word: two pieces on one line.
    a.text.clearRetainingCapacity();
    try a.text.appendSlice(testing.allocator, "abc שלום def");
    a.opts.spans = &.{.{ .start = 2, .end = 7, .underline = .{ .kind = .wavy, .color = blue } }};
    try a.frame();
    try testing.expectEqual(2, countColored(&a.f, .path, blue));
}

/// The glyphs drawn, by glyph id (bullets are one id).
fn glyphIds(f: *const Ui.Frame) ![]u16 {
    var out: std.ArrayList(u16) = .empty;
    for (f.list.commands.items) |c| if (c == .glyph) try out.append(f.arena, c.glyph.id);
    return out.items;
}

test "#734: a concealed span is drawn as a bullet per grapheme cluster, in its color; carets and hits land on the bullets" {
    var a: Area = undefined;
    // "e" and a zero width joiner: one cluster of two glyphs, one bullet.
    try a.init("key=se\u{200d}cret;\nnext");
    defer a.deinit();
    const secret = "se\u{200d}cret";
    a.opts.spans = &.{.{ .start = 4, .end = 4 + secret.len, .color = red, .conceal = true }};
    try a.frame();
    const ids = try glyphIds(&a.f);
    const cols = try glyphColors(&a.f);
    // "key=", six bullets, ";", "next".
    try testing.expectEqual(4 + 6 + 1 + 4, ids.len);
    for (ids[4..10]) |g| try testing.expectEqual(ids[4], g);
    try testing.expect(ids[3] != ids[4] and ids[10] != ids[4]);
    for (cols[4..10]) |c| try testing.expectEqual(red, c);
    // Bullets all one width: the caret after the 3rd cluster ("se\u{200d}c")
    // is three bullets past the first.
    const l = try a.lines();
    const at4 = l.caretOf(a.text.items, .{ .at = 4 }).x;
    const at5 = l.caretOf(a.text.items, .{ .at = 5 }).x;
    const bullet = at5 - at4;
    try testing.expect(bullet > 0);
    const third = 4 + "se\u{200d}c".len;
    try testing.expectApproxEqAbs(at4 + 3 * bullet, l.caretOf(a.text.items, .{ .at = third }).x, 0.01);
    try testing.expectEqual(third, l.onLine(a.text.items, 0, at4 + 3 * bullet + 1).at);
    // What follows is drawn right after the last bullet.
    var xs: std.ArrayList(f32) = .empty;
    for (a.f.list.commands.items) |c| if (c == .glyph) try xs.append(a.f.arena, c.glyph.x);
    try testing.expectApproxEqAbs(xs.items[9] + bullet, xs.items[10], 0.01);
    try testing.expectApproxEqAbs(innerOf(&a.f, box).x + l.caretOf(a.text.items, .{ .at = 4 + secret.len }).x, xs.items[10], 1);
    // Right moves a cluster (a bullet) at a time.
    a.place(4);
    try a.frame();
    try a.key(.right);
    try a.key(.right);
    try testing.expectEqual(4 + "se\u{200d}".len, a.caret());
}

test "#734 golden: concealed values in a .env file, one line shown, a selection over bullets; dark and light" {
    const golden = @import("../render/golden.zig");
    const Theme = @import("../core/theme.zig").Theme;
    const text = "# secrets\nAPI_KEY=sk-live-4f9a2c\nDB_PASSWORD=hunter2\nDEBUG=true";
    const at = struct {
        fn f(x: []const u8) usize {
            return std.mem.indexOf(u8, text, x).?;
        }
    }.f;
    inline for (.{ "text_area_concealed_dark", "text_area_concealed_light" }, 0..) |name, k| {
        var a: Area = undefined;
        try a.init(text);
        defer a.deinit();
        a.t.ui.theme = if (k == 0) Theme.dark else Theme.light;
        // A selection over the key's bullets; the password left shown,
        // as an app does for the caret's line.
        a.st().anchor = at("sk-") + 3;
        a.st().caret = at("sk-") + 9;
        a.f = try a.t.frame(300, 200, 1);
        const syn = a.f.theme.syntax;
        const spans = [_]Span{
            .{ .start = 0, .end = 9, .color = syn.get(.comment).color },
            .{ .start = at("API_KEY"), .end = at("API_KEY") + 7, .color = syn.get(.keyword).color },
            .{ .start = at("sk-"), .end = at("sk-") + 15, .color = syn.get(.string).color, .conceal = true },
            .{ .start = at("DB_PASSWORD"), .end = at("DB_PASSWORD") + 11, .color = syn.get(.keyword).color },
            .{ .start = at("hunter2"), .end = at("hunter2") + 7, .color = syn.get(.string).color },
            .{ .start = at("DEBUG"), .end = at("DEBUG") + 5, .color = syn.get(.keyword).color },
            .{ .start = at("true"), .end = at("true") + 4, .color = syn.get(.string).color, .conceal = true },
        };
        _ = try textArea(&a.f, here, box, testing.allocator, &a.text, .{ .spans = &spans });
        const b = try a.t.render(&a.f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "#734: concealed text is copied as it is; the node's value has bullets over it" {
    var a: Area = undefined;
    try a.init("key=secret");
    defer a.deinit();
    a.opts.spans = &.{.{ .start = 4, .end = 10, .conceal = true }};
    try a.frame();
    try a.keyWith(.a, .{ .ctrl = true });
    try a.keyWith(.c, .{ .ctrl = true });
    try testing.expectEqualStrings("key=secret", a.clip.text.items);
    try testing.expectEqualStrings("key=secret", a.prim.text.items);
    var value: []const u8 = "";
    for (a.f.semantics.nodes.items) |n| if (n.role == .text_input) {
        value = n.value;
    };
    try testing.expectEqualStrings("key=\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}", value);
}

test "#734: a cluster or ligature only partly concealed is a bullet whole: no glyph shows a concealed byte" {
    var a: Area = undefined;
    // b and a combining acute: one cluster, its mark alone concealed.
    // "fi" and "ffi": ligatures in many fonts, their last letter alone
    // concealed.
    try a.init("ab\u{301}c fi ffi");
    defer a.deinit();
    const t = a.text.items;
    const fi = std.mem.indexOf(u8, t, "fi ").?;
    const ffi = std.mem.indexOf(u8, t, "ffi").?;
    a.opts.spans = &.{ .{ .start = 2, .end = 4, .conceal = true }, .{ .start = fi + 1, .end = fi + 2, .conceal = true }, .{ .start = ffi + 2, .end = ffi + 3, .conceal = true } };
    try a.frame();
    const bullet = (try a.f.textRun(a.f.faces, "\u{2022}", a.f.theme.text_sizes.body * a.f.scale, .ltr)).glyphs[0].glyph;
    const run = (try a.lines()).lines[0].run;
    // The b goes with its mark; the f's only inside a ligature.
    const hidden = [_]usize{ 1, 2, 3, fi + 1, ffi + 2 };
    for (run.glyphs) |g| {
        if (g.glyph == bullet) continue;
        // The bytes this glyph stands for: to the next glyph's byte.
        var end: usize = t.len;
        for (run.glyphs) |h| if (h.byte > g.byte and h.byte < end) {
            end = h.byte;
        };
        for (hidden) |k| try testing.expect(k < g.byte or k >= end);
    }
    try testing.expectEqual(0, std.mem.count(u16, try glyphIds(&a.f), &.{a.t.sans.glyphIndex('b')}));
    // Screen readers: the b and its mark one bullet.
    for (a.f.semantics.nodes.items) |n| if (n.role == .text_input) try testing.expect(std.mem.startsWith(u8, n.value, "a\u{2022}c "));
    // A ligature: one glyph for "fi" (the bundled faces make none), its
    // i concealed: bullets for both, the x after them.
    const lig = [_]text_run.Glyph{
        .{ .font = 0, .glyph = 900, .x = 0, .advance = 9, .byte = 0 },
        .{ .font = 0, .glyph = 901, .x = 9, .advance = 5, .byte = 2 },
    };
    const lr: text_run.Run = .{ .glyphs = &lig, .width = 14, .size = run.size, .len = 3 };
    const got = try concealRun(&a.f, &lr, "fix", &.{.{ .start = 1, .end = 2, .conceal = true }}, 0);
    try testing.expectEqual(3, got.glyphs.len);
    try testing.expectEqual(bullet, got.glyphs[0].glyph);
    try testing.expectEqual(bullet, got.glyphs[1].glyph);
    try testing.expectEqual(1, got.glyphs[1].byte);
    try testing.expectEqual(901, got.glyphs[2].glyph);
}

test "#734: the node's caret and anchor count bytes in its value, bullets and all" {
    var a: Area = undefined;
    try a.init("pw=h\u{e9}llo!");
    defer a.deinit();
    a.opts.spans = &.{.{ .start = 3, .end = 9, .conceal = true }};
    a.st().anchor = 6; // after the é
    a.st().caret = 9; // before the !
    try a.frame();
    for (a.f.semantics.nodes.items) |n| if (n.role == .text_input) {
        try testing.expectEqual(3 + 2 * 3, n.caret.?.anchor);
        try testing.expectEqual(3 + 5 * 3, n.caret.?.at);
        try testing.expectEqual(n.value.len - 1, n.caret.?.at);
    };
    a.st().caret = 10; // the end
    try a.frame();
    for (a.f.semantics.nodes.items) |n| if (n.role == .text_input) try testing.expectEqual(n.value.len, n.caret.?.at);
}

test "#734: a span concealed, then not, then again: the text's glyphs come back, the cache untouched" {
    var a: Area = undefined;
    try a.init("pass=hunter2 and more words to wrap the line over the width of the box");
    defer a.deinit();
    try a.frame();
    const plain = try testing.allocator.dupe(u16, try glyphIds(&a.f));
    defer testing.allocator.free(plain);
    a.opts.spans = &.{.{ .start = 5, .end = 12, .conceal = true }};
    try a.frame();
    const hidden = try testing.allocator.dupe(u16, try glyphIds(&a.f));
    defer testing.allocator.free(hidden);
    try testing.expectEqual(plain.len, hidden.len); // one bullet per letter
    try testing.expect(!std.mem.eql(u16, plain, hidden));
    try testing.expect((try a.lines()).lines.len > 1); // wrapped
    a.opts.spans = &.{};
    try a.frame();
    try testing.expectEqualSlices(u16, plain, try glyphIds(&a.f));
    a.opts.spans = &.{.{ .start = 5, .end = 12, .conceal = true }};
    try a.frame();
    try testing.expectEqualSlices(u16, hidden, try glyphIds(&a.f));
}

test "spans left stale by typing are cut to the text: past the end, after everything is deleted" {
    var a: Area = undefined;
    try a.init("hello world");
    defer a.deinit();
    a.opts.spans = &.{ .{ .start = 6, .end = 11, .color = red, .bold = true, .underline = .{ .kind = .wavy } }, .{ .start = 40, .end = 90, .background = yellow } };
    try a.frame();
    try testing.expectEqual(1, countColored(&a.f, .path, red));
    // Everything selected and deleted in one frame, the spans as they were.
    t_ui.keyWith(&a.t.ui, .a, .{ .ctrl = true });
    t_ui.key(&a.t.ui, .backspace);
    try a.frame();
    try testing.expectEqualStrings("", a.text.items);
    try testing.expectEqual(0, countColored(&a.f, .path, red));
    try a.typed("hey");
    try testing.expectEqual(0, countColored(&a.f, .path, red));
}

test "while an input method composes, spans after the caret keep their text" {
    var a: Area = undefined;
    try a.init("ab cd");
    defer a.deinit();
    a.opts.spans = &.{.{ .start = 3, .end = 5, .color = red }};
    a.place(2);
    a.t.ui.addEvent(.{ .preedit = .init("xy", null) });
    try a.frame();
    const cols = try glyphColors(&a.f);
    try testing.expectEqual(7, cols.len);
    for (cols[0..5]) |col| try testing.expectEqual(a.f.theme.colors.text, col);
    try testing.expectEqual(red, cols[5]);
    try testing.expectEqual(red, cols[6]);
}

test "a span changed on one line damages only that line" {
    var a: Area = undefined;
    try a.init("first\nsecond\nthird\nfourth");
    defer a.deinit();
    a.opts.spans = &.{.{ .start = 13, .end = 18, .color = red }};
    try a.frame();
    const l = try a.lines();
    a.f = try a.t.frame(300, 200, 1);
    a.opts.history = &a.history;
    _ = try textArea(&a.f, here, box, testing.allocator, &a.text, a.opts);
    const prev = try testing.allocator.dupe(@import("../render/DrawList.zig").Command, a.f.list.commands.items);
    defer testing.allocator.free(prev);
    try a.f.end();
    a.opts.spans = &.{.{ .start = 13, .end = 18, .color = blue, .background = yellow }};
    try a.frame();
    const damage = @import("../render/damage.zig");
    const region = damage.diff(prev, a.f.list.commands.items, .{ .x0 = 0, .y0 = 0, .x1 = 300, .y1 = 200 }, a.t.ui.glyphs.fonts.items).?;
    const inner = innerOf(&a.f, box);
    const b = region.bounds().?;
    // Line 2 ("third") only.
    try testing.expect(@as(f32, @floatFromInt(b.y0)) >= inner.y + 2 * l.line_h - 1);
    try testing.expect(@as(f32, @floatFromInt(b.y1)) <= inner.y + 3 * l.line_h + 1);
}

test "out of memory anywhere in frames with spans comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try Font.parse(@import("../font/bundled.zig").sans);
            var faces = [_]Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            try text.appendSlice(gpa, "the quick brown fox jumps over the lazy dog\nשלום abc");
            const spans = [_]Span{
                .{ .start = 4, .end = 9, .color = red, .bold = true },
                .{ .start = 10, .end = 50, .underline = .{ .kind = .wavy, .color = blue } },
                .{ .start = 0, .end = 20, .background = yellow },
            };
            for (0..3) |k| {
                if (k == 1) t_ui.click(&ui, 20, 15);
                if (k == 2) t_ui.keyWith(&ui, .a, .{ .ctrl = true });
                var f = try ui.begin(300, 200, 1);
                _ = try textArea(&f, here, box, gpa, &text, .{ .spans = &spans });
                try f.end();
            }
        }
    }.run, .{});
}

test "#959 golden: a wrapped label, a rich label with a link and a text area with a selection at line heights 1, 1.5 and 2; dark, light and high contrast, audited" {
    const golden = @import("../render/golden.zig");
    const audit = @import("../core/audit.zig");
    const Theme = @import("../core/theme.zig").Theme;
    const rich = @import("rich_label.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var texts: [3]std.ArrayList(u8) = @splat(.empty);
    defer for (&texts) |*x| x.deinit(testing.allocator);
    for (&texts) |*x| try x.appendSlice(testing.allocator, "one line\ntwo lines\nthree");
    const prose = "Lines spaced by the style, half above and half below.";
    const spans = [_]rich.Span{.{ .start = 16, .end = 19, .link = "https://example.org" }};
    inline for (.{ "line_height_dark", "line_height_light", "line_height_high_contrast_dark", "line_height_high_contrast_light" }, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        t.ui.high_contrast = k >= 2;
        var f = try t.frame(480, 330, 1);
        for ([_]f32{ 1, 1.5, 2 }, 0..) |mult, row| {
            try f.pushStyle(.{ .line_height = mult });
            defer f.pop();
            const y: f32 = 10 + 110 * @as(f32, @floatFromInt(row));
            try f.pushId(f.id(@src(), row));
            defer f.popId();
            try label.label(&f, .{ .x = 10, .y = y, .w = 140, .h = 100 }, prose, .{ .wrap = true });
            _ = try rich.richLabel(&f, @src(), .{ .x = 165, .y = y, .w = 140, .h = 100 }, prose, &spans, .{});
            _ = try textArea(&f, @src(), .{ .x = 320, .y = y, .w = 150, .h = 100 }, testing.allocator, &texts[row], .{ .label = "Notes", .select = .{ .anchor = 4, .caret = 13 } });
        }
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
        var found = try audit.audit(testing.allocator, audit.Input.fromFrame(&f, b));
        defer found.deinit();
        try found.expectAccessible(.{});
    }
}

test "golden: syntax spans across a wrap and a right-to-left string, wavy underlines, a search hit under the selection; dark, light and high contrast" {
    const golden = @import("../render/golden.zig");
    const Theme = @import("../core/theme.zig").Theme;
    const names = .{ "text_area_spans_dark", "text_area_spans_light", "text_area_spans_high_contrast_dark", "text_area_spans_high_contrast_light" };
    const code = "fn greet() {\n  say(\"שלום עולם\", 42); // a comment that wraps onto the next line\n}";
    const at = struct {
        fn f(s: []const u8) usize {
            return std.mem.indexOf(u8, code, s).?;
        }
    }.f;
    inline for (names, 0..) |name, k| {
        var a: Area = undefined;
        try a.init(code);
        defer a.deinit();
        a.t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        a.t.ui.high_contrast = k >= 2;
        // The selection from inside the search hit ("onto") on.
        a.st().anchor = at("onto") + 2;
        a.st().caret = at("next");
        a.f = try a.t.frame(300, 200, 1);
        const syn = a.f.theme.syntax;
        const tok = struct {
            fn f(s: []const u8, style: Theme.TokenStyle) Span {
                return .{ .start = at(s), .end = at(s) + s.len, .color = style.color, .bold = style.bold, .italic = style.italic };
            }
        }.f;
        const spans = [_]Span{
            tok("fn", syn.get(.keyword)),
            tok("greet", syn.get(.function)),
            tok("say", syn.get(.function)),
            tok("\"שלום עולם\"", syn.get(.string)),
            tok("42", syn.get(.number)),
            tok("// a comment that wraps onto the next line", syn.get(.comment)),
            // A diagnostic from inside the string past it, and one over
            // the wrap.
            .{ .start = at("עולם"), .end = at("42") + 2, .underline = .{ .kind = .wavy, .color = a.f.theme.colors.invalid } },
            .{ .start = at("wraps"), .end = at("next") + 4, .underline = .{ .kind = .wavy, .color = a.f.theme.colors.accent } },
            .{ .start = at("onto"), .end = at("onto") + 4, .background = a.f.theme.colors.accent.fade(0.35) },
            .{ .start = at("greet"), .end = at("greet") + 5, .underline = .{ .kind = .straight } },
        };
        _ = try textArea(&a.f, here, box, testing.allocator, &a.text, .{ .spans = &spans });
        const b = try a.t.render(&a.f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "visible lines: each logical line once, its first row's y and its wrapped rows, below the one before" {
    var a: Area = undefined;
    try a.init("one\nthe quick brown fox jumps over the lazy dog and keeps running\nthree");
    defer a.deinit();
    const v = a.last.visible;
    const l = try a.lines();
    const inner = innerOf(&a.f, box);
    try testing.expectEqual(3, v.count);
    try testing.expectEqual(3, v.lines.len);
    try testing.expectEqual(l.line_h, v.row_h);
    try testing.expectEqual(l.baseline, v.baseline);
    try testing.expectEqual(0, v.lines[0].index);
    try testing.expectEqual(1, v.lines[0].rows);
    try testing.expectEqual(inner.y, v.lines[0].y);
    const wrapped = v.lines[1];
    try testing.expectEqual(1, wrapped.index);
    try testing.expect(wrapped.rows > 1);
    try testing.expectEqual(inner.y + l.line_h, wrapped.y);
    try testing.expectEqualStrings("three", a.text.items[v.lines[2].start..v.lines[2].end]);
    try testing.expectEqual(inner.y + l.line_h * @as(f32, @floatFromInt(1 + wrapped.rows)), v.lines[2].y);
    try testing.expectEqual(0, v.current);
    try testing.expectEqual(a.f.id(here, 0), a.last.id);
}

test "visible lines follow a scroll and a newline typed in the same frame, as drawn" {
    var a: Area = undefined;
    try a.init("");
    defer a.deinit();
    for (0..30) |k| try a.text.print(testing.allocator, "line {d}\n", .{k});
    try a.frame();
    a.place(102); // the start of line 14
    const view = innerOf(&a.f, box);
    a.t.ui.addEvent(.{ .pointer_motion = .{ .x = view.x + 5, .y = view.y + 5 } });
    a.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 45, .steps_y = 3, .source = .wheel } });
    t_ui.key(&a.t.ui, .enter);
    try a.frame();
    const v = a.last.visible;
    try testing.expectEqual(32, v.count);
    try testing.expectEqual(a.st().scroll.y, v.scroll_y);
    try testing.expect(v.scroll_y > 0);
    try testing.expect(v.lines[0].index > 0);
    // Each line with text has its glyphs on its baseline: the report is
    // what was drawn.
    for (v.lines) |ln| {
        if (ln.start == ln.end) continue;
        var found = false;
        for (a.f.list.commands.items) |c| if (c == .glyph and c.glyph.y == ln.y + v.baseline) {
            found = true;
        };
        try testing.expect(found);
        try testing.expectEqualStrings("line ", a.text.items[ln.start..][0..5]);
    }
    // Only lines with a row in the clip.
    for (v.lines) |ln| try testing.expect(ln.y + v.row_h >= v.clip.y and ln.y <= v.clip.y + v.clip.h);
}

test "an empty text is one visible line; a preedit doesn't move the byte offsets of the lines after it" {
    var a: Area = undefined;
    try a.init("");
    defer a.deinit();
    try testing.expectEqual(1, a.last.visible.lines.len);
    try testing.expectEqual(1, a.last.visible.count);
    try testing.expectEqual(1, a.last.visible.lines[0].rows);
    try a.typed("ab\ncd");
    a.place(1);
    a.t.ui.addEvent(.{ .preedit = .init("xyz", null) });
    try a.frame();
    const v = a.last.visible;
    try testing.expectEqual(2, v.count);
    try testing.expectEqualStrings("cd", a.text.items[v.lines[1].start..v.lines[1].end]);
    try testing.expectEqual(2, v.lines[0].end);
}

test "Options.select selects a range before the frame's input and scrolls it into view" {
    var a: Area = undefined;
    try a.init("");
    defer a.deinit();
    for (0..30) |k| try a.text.print(testing.allocator, "line {d}\n", .{k});
    a.opts.select = .{ .anchor = 140, .caret = 148 };
    try a.frame();
    a.opts.select = null;
    try testing.expectEqual(140, a.st().anchor);
    try testing.expectEqual(148, a.caret());
    try testing.expect(a.st().scroll.y > 0);
    try testing.expect(a.last.visible.current > 15);
    // Past the end: cut to the text.
    a.opts.select = .{ .anchor = 9999, .caret = 0 };
    try a.frame();
    try testing.expectEqual(a.text.items.len, a.st().anchor);
}

/// "a {" (0..3), "  b" (4..7), "}" (8..9), "c" (10..11): lines 1 and 2
/// folded under line 0.
const folded_text = "a {\n  b\n}\nc";
const fold_a: []const Fold = &.{.{ .line = 0, .end = 2 }};

/// The rects drawn in `color` whose top is in `y0..y1`.
fn rectsIn(f: *const Ui.Frame, color: Color, y0: f32, y1: f32) ![]const Rect {
    var out: std.ArrayList(Rect) = .empty;
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, color) and c.rect.bounds.y >= y0 and c.rect.bounds.y < y1) try out.append(f.arena, c.rect.bounds);
    return out.items;
}

test "folded lines take no height and aren't shaped; the visible lines skip them" {
    var plain: Area = undefined;
    var a: Area = undefined;
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    for (0..40) |k| try long.print(testing.allocator, "line {d}\n", .{k});
    try plain.init(long.items);
    defer plain.deinit();
    a = .{};
    try a.t.init();
    a.opts.folds = &.{.{ .line = 2, .end = 8 }};
    try a.text.appendSlice(testing.allocator, long.items);
    try a.frame();
    defer a.deinit();
    // Six paragraphs fewer shaped.
    try testing.expectEqual(plain.t.ui.runs.misses - 6, a.t.ui.runs.misses);
    const v = a.last.visible;
    try testing.expectEqual(41, v.count);
    const want = [_]usize{ 0, 1, 2, 9, 10 };
    for (want, 0..) |index, k| {
        try testing.expectEqual(index, v.lines[k].index);
        try testing.expectEqual(v.lines[0].y + v.row_h * @as(f32, @floatFromInt(k)), v.lines[k].y);
    }
    try testing.expectEqualStrings("line 9", a.text.items[v.lines[3].start..v.lines[3].end]);
}

test "a placeholder sits after the folded header's text, on its row" {
    var a: Area = undefined;
    try a.init(folded_text);
    defer a.deinit();
    a.opts.folds = fold_a;
    try a.frame();
    const v = a.last.visible;
    try testing.expectEqual(2, v.lines.len);
    try testing.expectEqual(3, v.lines[1].index);
    const c = a.f.theme.colors;
    const pills = try rectsIn(&a.f, c.control, v.lines[0].y, v.lines[0].y + v.row_h);
    try testing.expectEqual(1, pills.len);
    // After "a {": right of every glyph of the header.
    for (a.f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.y < v.lines[0].y + v.row_h) {
        try testing.expect(cmd.glyph.x < pills[0].x);
    };
    try testing.expect(pills[0].y + pills[0].h <= v.lines[0].y + v.row_h);
    // None once open.
    a.opts.folds = &.{};
    try a.frame();
    try testing.expectEqual(0, (try rectsIn(&a.f, c.control, v.lines[0].y, v.lines[0].y + v.row_h)).len);
}

test "the caret moves over a fold: Right at the header's end past it, Left back, Up and Down over it" {
    var a: Area = undefined;
    try a.init(folded_text);
    defer a.deinit();
    a.opts.folds = fold_a;
    a.place(3);
    try a.key(.right);
    try testing.expectEqual(10, a.caret());
    try a.key(.left);
    try testing.expectEqual(3, a.caret());
    a.place(1);
    try a.key(.down);
    try testing.expectEqual(11, a.caret()); // "c", column 1
    try a.key(.up);
    try testing.expectEqual(1, a.caret());
    // Word moves too.
    a.place(3);
    try a.keyWith(.right, .{ .ctrl = true });
    try testing.expect(a.caret() >= 10);
    a.place(10);
    try a.keyWith(.left, .{ .ctrl = true });
    try testing.expect(a.caret() <= 3);
    try testing.expectEqual(0, a.last.unfold.len);
}

test "a fold to the text's end: Down on the line before it goes to the header, Down again and Ctrl+End stay at the header's end" {
    var a: Area = undefined;
    try a.init("x\na {\n  b\n}");
    defer a.deinit();
    a.opts.folds = &.{.{ .line = 1, .end = 3 }};
    try a.frame();
    try a.key(.down);
    try testing.expectEqual(2, a.caret());
    try a.key(.down);
    try testing.expectEqual(5, a.caret());
    try a.keyWith(.end, .{ .ctrl = true });
    try testing.expectEqual(5, a.caret());
    try a.key(.right);
    try testing.expectEqual(5, a.caret());
    try testing.expectEqual(0, a.last.unfold.len);
    // Ctrl+A selects all of it, hidden lines too, without opening it.
    try a.keyWith(.a, .{ .ctrl = true });
    try a.keyWith(.c, .{ .ctrl = true });
    try testing.expectEqualStrings("x\na {\n  b\n}", a.clip.text.items);
    try testing.expectEqual(0, a.last.unfold.len);
}

test "a selection across a fold takes its hidden lines: copying copies them" {
    var a: Area = undefined;
    try a.init(folded_text);
    defer a.deinit();
    a.opts.folds = fold_a;
    a.place(3);
    try a.keyWith(.right, .{ .shift = true });
    try testing.expectEqual(3, a.st().anchor);
    try testing.expectEqual(10, a.caret());
    try a.keyWith(.c, .{ .ctrl = true });
    try testing.expectEqualStrings("\n  b\n}\n", a.clip.text.items);
    a.place(0);
    try a.keyWith(.down, .{ .shift = true });
    try a.keyWith(.c, .{ .ctrl = true });
    try testing.expectEqualStrings("a {\n  b\n}\n", a.clip.text.items);
}

test "the caret put inside a fold by code asks for it open, and is kept there" {
    var a: Area = undefined;
    try a.init(folded_text);
    defer a.deinit();
    a.opts.folds = &.{ .{ .line = 9, .end = 12 }, .{ .line = 0, .end = 2 } };
    // A find match: "b", inside.
    a.opts.select = .{ .anchor = 6, .caret = 7 };
    try a.frame();
    a.opts.select = null;
    try testing.expectEqualSlices(usize, &.{1}, a.last.unfold);
    try testing.expectEqual(7, a.caret());
    // Not again by itself the next frame unless still inside.
    try a.frame();
    try testing.expectEqualSlices(usize, &.{1}, a.last.unfold);
    a.opts.folds = &.{};
    try a.frame();
    try testing.expectEqual(0, a.last.unfold.len);
}

test "a match selected deep in a fold is scrolled to once the caller opens the fold, a frame later; one in view at once" {
    var a: Area = undefined;
    const long = comptime blk: {
        var t: []const u8 = "x {\n";
        for (0..38) |_| t = t ++ "  y\n";
        break :blk t ++ "  match\n}";
    };
    try a.init(long);
    defer a.deinit();
    a.opts.folds = &.{.{ .line = 0, .end = 40 }};
    try a.frame();
    const at = std.mem.indexOf(u8, a.text.items, "match").?;
    a.opts.select = .{ .anchor = at, .caret = at + 5 };
    try a.frame();
    a.opts.select = null;
    try testing.expectEqualSlices(usize, &.{0}, a.last.unfold);
    // The caller opens it after the area returned; the match comes in
    // view on the next frame.
    a.opts.folds = &.{};
    try a.frame();
    const l = try layout(&a.f, a.text.items, innerOf(&a.f, box).w, &.{}, &.{});
    const y = l.lines[l.caretOf(a.text.items, .{ .at = at + 5 }).k].y;
    const s = a.st().scroll.y;
    try testing.expect(s > 0);
    try testing.expect(y >= s and y + l.line_h <= s + innerOf(&a.f, box).h);
    // Once there, the request is spent: a scroll away stays away.
    a.st().scroll.y = 0;
    try a.frame();
    try testing.expectEqual(0, a.st().scroll.y);
    // A selection in view scrolls in the frame it's given.
    a.opts.select = .{ .anchor = 0, .caret = 1 };
    a.st().scroll.y = 40;
    try a.frame();
    a.opts.select = null;
    try testing.expectEqual(0, a.st().scroll.y);
}

test "#521: a selection from inside a fold to a line below it: once the caller opens the fold, the caret is scrolled to" {
    var a: Area = undefined;
    const long = comptime blk: {
        var t: []const u8 = "x {\n";
        for (0..38) |_| t = t ++ "  y\n";
        break :blk t ++ "  match\n}\nz";
    };
    try a.init(long);
    defer a.deinit();
    a.opts.folds = &.{.{ .line = 0, .end = 40 }};
    try a.frame();
    const at = std.mem.indexOf(u8, a.text.items, "match").?;
    a.opts.select = .{ .anchor = at, .caret = a.text.items.len };
    try a.frame();
    a.opts.select = null;
    try testing.expectEqualSlices(usize, &.{0}, a.last.unfold);
    // Folded, the caret's line is in view.
    try testing.expectEqual(0, a.st().scroll.y);
    a.opts.folds = &.{};
    try a.frame();
    const l = try layout(&a.f, a.text.items, innerOf(&a.f, box).w, &.{}, &.{});
    const y = l.lines[l.caretOf(a.text.items, .{ .at = a.text.items.len }).k].y;
    const s = a.st().scroll.y;
    try testing.expect(y >= s and y + l.line_h <= s + innerOf(&a.f, box).h);
}

test "an undo that puts the caret inside a fold asks for it open" {
    var a: Area = undefined;
    try a.init(folded_text);
    defer a.deinit();
    a.place(6);
    try a.typed("X");
    a.opts.folds = fold_a;
    a.place(0);
    try a.frame();
    try testing.expectEqual(0, a.last.unfold.len);
    try a.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings(folded_text, a.text.items);
    try testing.expectEqualSlices(usize, &.{0}, a.last.unfold);
}

test "a click on the placeholder asks for the fold open; Ctrl+Shift+[ and ] ask to fold and unfold at the caret's line" {
    var a: Area = undefined;
    try a.init(folded_text);
    defer a.deinit();
    a.opts.folds = fold_a;
    try a.frame();
    const v = a.last.visible;
    const pill = (try rectsIn(&a.f, a.f.theme.colors.control, v.lines[0].y, v.lines[0].y + v.row_h))[0];
    // A click and a key in one frame: both told, in their lists.
    t_ui.click(&a.t.ui, pill.x + pill.w / 2, pill.y + pill.h / 2);
    t_ui.keyWith(&a.t.ui, .bracket_right, .{ .ctrl = true, .shift = true });
    try a.frame();
    try testing.expectEqualSlices(usize, &.{0}, a.last.unfold);
    try testing.expectEqualSlices(FoldToggle, &.{.{ .line = 0, .fold = false }}, a.last.fold_toggles);
    try testing.expectEqual(3, a.caret()); // the header's end
    a.opts.folds = &.{};
    a.place(5);
    try a.keyWith(.bracket_left, .{ .ctrl = true, .shift = true });
    try testing.expectEqualSlices(FoldToggle, &.{.{ .line = 1, .fold = true }}, a.last.fold_toggles);
    try testing.expectEqualStrings(folded_text, a.text.items);
    try a.frame();
    try testing.expectEqual(0, a.last.fold_toggles.len);
}

test "Backspace and Delete reaching into a fold delete nothing and ask for it open" {
    var a: Area = undefined;
    try a.init(folded_text);
    defer a.deinit();
    a.opts.folds = fold_a;
    a.place(10);
    try a.key(.backspace);
    try testing.expectEqualStrings(folded_text, a.text.items);
    try testing.expectEqualSlices(usize, &.{0}, a.last.unfold);
    a.place(3);
    try a.key(.delete);
    try testing.expectEqualStrings(folded_text, a.text.items);
    try testing.expectEqualSlices(usize, &.{0}, a.last.unfold);
    // A selection over it is deleted whole, as selected.
    a.st().anchor = 3;
    a.st().caret = 10;
    try a.key(.delete);
    try testing.expectEqualStrings("a {c", a.text.items);
}

test "typing at a folded header's end: text stays on the header; Enter puts the caret in the lines the stale fold hides, so it asks for it open" {
    var a: Area = undefined;
    try a.init(folded_text);
    defer a.deinit();
    a.opts.folds = fold_a;
    a.place(3);
    try a.typed("x");
    try testing.expectEqualStrings("a {x\n  b\n}\nc", a.text.items);
    try testing.expectEqual(0, a.last.unfold.len);
    try testing.expectEqual(3, a.last.visible.lines[1].index);
    // The caller didn't move its fold: line 1 is now the new empty one.
    try a.key(.enter);
    try testing.expectEqualSlices(usize, &.{0}, a.last.unfold);
}

test "spans in folded lines aren't drawn; opening the fold draws them and damages from the header down" {
    var a: Area = undefined;
    try a.init(folded_text);
    defer a.deinit();
    a.opts.spans = &.{.{ .start = 6, .end = 7, .color = red }};
    a.opts.folds = fold_a;
    try a.frame();
    for (try glyphColors(&a.f)) |col| try testing.expect(!std.meta.eql(col, red));
    const header = a.last.visible.lines[0];
    const row_h = a.last.visible.row_h;
    a.f = try a.t.frame(300, 200, 1);
    a.opts.history = &a.history;
    _ = try textArea(&a.f, here, box, testing.allocator, &a.text, a.opts);
    const prev = try testing.allocator.dupe(@import("../render/DrawList.zig").Command, a.f.list.commands.items);
    defer testing.allocator.free(prev);
    try a.f.end();
    a.opts.folds = &.{};
    try a.frame();
    try testing.expectEqual(1, countGlyphs(&a.f, red));
    try testing.expectEqual(4, a.last.visible.lines.len);
    const damage = @import("../render/damage.zig");
    const b = damage.diff(prev, a.f.list.commands.items, .{ .x0 = 0, .y0 = 0, .x1 = 300, .y1 = 200 }, a.t.ui.glyphs.fonts.items).?.bounds().?;
    try testing.expect(@as(f32, @floatFromInt(b.y0)) >= header.y - 1);
    try testing.expect(@as(f32, @floatFromInt(b.y0)) < header.y + row_h);
    try testing.expect(@as(f32, @floatFromInt(b.y1)) >= header.y + 3 * row_h);
}

fn countGlyphs(f: *const Ui.Frame, color: Color) usize {
    var n: usize = 0;
    for (f.list.commands.items) |c| n += @intFromBool(c == .glyph and std.meta.eql(c.glyph.color, color));
    return n;
}

test "screen readers get the whole text, folded lines too, and the caret as it is" {
    var a: Area = undefined;
    try a.init(folded_text);
    defer a.deinit();
    a.opts.folds = fold_a;
    a.place(10);
    try a.frame();
    var node: ?@import("../core/semantics.zig").Node = null;
    for (a.f.semantics.nodes.items) |n| if (n.role == .text_input) {
        node = n;
    };
    try testing.expectEqualStrings(folded_text, node.?.value);
    try testing.expectEqual(10, node.?.caret.?.at);
}

test "out of memory anywhere in frames with folds comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try Font.parse(@import("../font/bundled.zig").sans);
            var faces = [_]Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            try text.appendSlice(gpa, folded_text);
            const folds = [_]Fold{ .{ .line = 0, .end = 2 }, .{ .line = 1, .end = 9 } };
            for (0..4) |k| {
                if (k == 1) t_ui.click(&ui, 20, 15);
                if (k == 2) t_ui.key(&ui, .right);
                if (k == 3) t_ui.key(&ui, .backspace);
                var f = try ui.begin(300, 200, 1);
                _ = try textArea(&f, here, box, gpa, &text, .{ .folds = &folds, .select = if (k == 0) .{ .anchor = 5, .caret = 5 } else null });
                try f.end();
            }
        }
    }.run, .{});
}

// Several carets.

/// Every caret of the area (`Selection`s), in text order, and the main
/// one.
fn caretsOf(a: *Area) !struct { all: []Selection, main: Selection } {
    const st = a.st();
    var out: std.ArrayList(Selection) = .empty;
    try out.append(a.f.arena, .{ .anchor = st.anchor, .caret = st.caret });
    for (st.more[0..st.more_n]) |c| try out.append(a.f.arena, .{ .anchor = c.anchor, .caret = c.caret });
    std.mem.sort(Selection, out.items, {}, struct {
        fn before(_: void, x: Selection, y: Selection) bool {
            return @min(x.caret, x.anchor) < @min(y.caret, y.anchor);
        }
    }.before);
    return .{ .all = out.items, .main = .{ .anchor = st.anchor, .caret = st.caret } };
}

fn expectCarets(a: *Area, want: []const usize) !void {
    const got = try caretsOf(a);
    var at: std.ArrayList(usize) = .empty;
    for (got.all) |s| {
        try testing.expectEqual(s.caret, s.anchor);
        try at.append(a.f.arena, s.caret);
    }
    try testing.expectEqualSlices(usize, want, at.items);
}

/// The point at the start of row `k` plus `dx`, in the window, as
/// scrolled.
fn rowPoint(a: *Area, k: usize, dx: f32) !struct { x: f32, y: f32 } {
    const l = try a.lines();
    const inner = innerOf(&a.f, box);
    const sy: f32 = @floatCast(a.st().scroll.y);
    return .{ .x = inner.x + dx, .y = inner.y - sy + l.lines[k].y + l.line_h / 2 };
}

/// Queues an Alt+click at the start of row `k`.
fn altClick(a: *Area, k: usize) !void {
    const p = try rowPoint(a, k, 1);
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y, .mods = .{ .alt = true } } });
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y, .mods = .{ .alt = true } } });
}

test "Alt+click adds a caret; typing, Backspace and Enter go in at every caret; a plain click goes back to one" {
    var a: Area = undefined;
    try a.init("one\ntwo\nthree");
    defer a.deinit();
    try altClick(&a, 1);
    try a.frame();
    try altClick(&a, 2);
    try a.frame();
    try expectCarets(&a, &.{ 0, 4, 8 });
    try testing.expectEqual(8, a.caret()); // the one added last is the main one
    try a.typed("> ");
    try testing.expectEqualStrings("> one\n> two\n> three", a.text.items);
    try expectCarets(&a, &.{ 2, 8, 14 });
    try testing.expect(a.last.changed);
    try a.key(.backspace);
    try testing.expectEqualStrings(">one\n>two\n>three", a.text.items);
    try a.key(.enter);
    try testing.expectEqualStrings(">\none\n>\ntwo\n>\nthree", a.text.items);
    try expectCarets(&a, &.{ 2, 8, 14 });
    const p = try rowPoint(&a, 0, 1);
    t_ui.click(&a.t.ui, p.x, p.y);
    try a.frame();
    try expectCarets(&a, &.{0});
}

test "Ctrl+Alt+Down and Up add a caret on the row below the lowest and above the highest, keeping the column" {
    var a: Area = undefined;
    try a.init("abcdef\nabc\nabcdef");
    defer a.deinit();
    a.place(5);
    try a.keyWith(.down, .{ .ctrl = true, .alt = true });
    try expectCarets(&a, &.{ 5, 10 });
    try a.keyWith(.down, .{ .ctrl = true, .alt = true });
    try expectCarets(&a, &.{ 5, 10, 16 });
    try testing.expectEqual(16, a.caret());
    // Nothing above the first row, nothing below the last.
    try a.keyWith(.up, .{ .ctrl = true, .alt = true });
    try a.keyWith(.down, .{ .ctrl = true, .alt = true });
    try expectCarets(&a, &.{ 5, 10, 16 });
    // The arrows move them all; Down on the last row goes to its end, and
    // carets that meet merge.
    try a.key(.down);
    try expectCarets(&a, &.{ 10, 16, 17 });
    try a.key(.down);
    try expectCarets(&a, &.{ 16, 17 });
}

test "Ctrl+D selects the word at the caret, then each next occurrence, wrapping, skipping those taken" {
    var a: Area = undefined;
    try a.init("foo bar foo baz foo");
    defer a.deinit();
    a.place(9);
    try a.keyWith(.d, .{ .ctrl = true });
    try testing.expectEqual(Selection{ .anchor = 8, .caret = 11 }, (try caretsOf(&a)).main);
    try a.keyWith(.d, .{ .ctrl = true });
    try a.keyWith(.d, .{ .ctrl = true });
    const got = try caretsOf(&a);
    try testing.expectEqualSlices(Selection, &.{ .{ .anchor = 0, .caret = 3 }, .{ .anchor = 8, .caret = 11 }, .{ .anchor = 16, .caret = 19 } }, got.all);
    try testing.expectEqual(Selection{ .anchor = 0, .caret = 3 }, got.main);
    // All taken: nothing more.
    try a.keyWith(.d, .{ .ctrl = true });
    try testing.expectEqual(3, (try caretsOf(&a)).all.len);
    // A caret at a word's end takes the word before it.
    try a.key(.escape);
    a.place(7);
    try a.keyWith(.d, .{ .ctrl = true });
    try testing.expectEqual(Selection{ .anchor = 4, .caret = 7 }, (try caretsOf(&a)).main);
}

test "an edit at several carets is one undo step that puts every caret back; redo puts them after it" {
    var a: Area = undefined;
    try a.init("foo bar foo baz foo");
    defer a.deinit();
    a.place(1);
    for (0..3) |_| try a.keyWith(.d, .{ .ctrl = true });
    try a.typed("x");
    try testing.expectEqualStrings("x bar x baz x", a.text.items);
    try a.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("foo bar foo baz foo", a.text.items);
    const got = try caretsOf(&a);
    try testing.expectEqualSlices(Selection, &.{ .{ .anchor = 0, .caret = 3 }, .{ .anchor = 8, .caret = 11 }, .{ .anchor = 16, .caret = 19 } }, got.all);
    try testing.expectEqual(Selection{ .anchor = 16, .caret = 19 }, got.main);
    try a.keyWith(.z, .{ .ctrl = true, .shift = true });
    try testing.expectEqualStrings("x bar x baz x", a.text.items);
    try expectCarets(&a, &.{ 1, 7, 13 });
    try testing.expectEqual(13, a.caret());
}

test "carets that meet merge: Backspace into each other, a selection grown over another" {
    var a: Area = undefined;
    try a.init("abc");
    defer a.deinit();
    a.place(1);
    a.st().more[0] = .{ .caret = 2, .anchor = 2 };
    a.st().more_n = 1;
    try a.key(.backspace);
    try testing.expectEqualStrings("c", a.text.items);
    try expectCarets(&a, &.{0});
    // Shift+End on two lines: apart; Ctrl+Shift+End takes both to the
    // end, one over the other.
    a.text.clearRetainingCapacity();
    try a.text.appendSlice(testing.allocator, "ab\ncd");
    a.place(0);
    try a.keyWith(.down, .{ .ctrl = true, .alt = true });
    try a.keyWith(.end, .{ .shift = true });
    try testing.expectEqual(2, (try caretsOf(&a)).all.len);
    try a.keyWith(.end, .{ .shift = true, .ctrl = true });
    try testing.expectEqualSlices(Selection, &.{.{ .anchor = 0, .caret = 5 }}, (try caretsOf(&a)).all);
}

test "Delete and Ctrl+Delete at carets close together never reach past the next" {
    var a: Area = undefined;
    try a.init("a  b c");
    defer a.deinit();
    a.place(1);
    try altClick(&a, 0); // at 0, then moved to 2 below
    try a.frame();
    a.st().caret = 2;
    a.st().anchor = 2;
    try expectCarets(&a, &.{ 1, 2 });
    try a.keyWith(.delete, .{ .ctrl = true });
    try testing.expectEqualStrings("a c", a.text.items);
    try expectCarets(&a, &.{1});
    try a.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("a  b c", a.text.items);
    try expectCarets(&a, &.{ 1, 2 });
}

test "copy joins the selections with newlines; cut takes each out; paste goes in at each" {
    var a: Area = undefined;
    try a.init("foo bar foo");
    defer a.deinit();
    a.place(0);
    try a.keyWith(.d, .{ .ctrl = true });
    try a.keyWith(.d, .{ .ctrl = true });
    try a.keyWith(.c, .{ .ctrl = true });
    try testing.expectEqualStrings("foo\nfoo", a.clip.text.items);
    try a.keyWith(.x, .{ .ctrl = true });
    try testing.expectEqualStrings(" bar ", a.text.items);
    try expectCarets(&a, &.{ 0, 5 });
    a.clip.text.clearRetainingCapacity();
    try a.clip.text.appendSlice(testing.allocator, "[]");
    try a.keyWith(.v, .{ .ctrl = true });
    try testing.expectEqualStrings("[] bar []", a.text.items);
    try expectCarets(&a, &.{ 2, 9 });
}

test "Escape goes back to the main caret and is taken; with one caret it's left to others" {
    var a: Area = undefined;
    try a.init("one\ntwo");
    defer a.deinit();
    try altClick(&a, 1);
    try a.frame();
    try a.key(.escape);
    try expectCarets(&a, &.{4});
    try testing.expect(a.f.escape_taken);
    try a.key(.escape);
    try testing.expect(!a.f.escape_taken);
}

test "input methods and screen readers follow the main caret; every caret is drawn" {
    var a: Area = undefined;
    try a.init("one\ntwo\nthree");
    defer a.deinit();
    try altClick(&a, 2);
    try a.frame();
    try altClick(&a, 1);
    try a.frame();
    try testing.expectEqual(4, a.caret());
    const l = try a.lines();
    const inner = innerOf(&a.f, box);
    try testing.expectEqual(inner.y + l.lines[1].y + l.glyph_top, a.f.text_area.?.y);
    var node: ?@import("../core/semantics.zig").Node = null;
    for (a.f.semantics.nodes.items) |n| if (n.role == .text_input) {
        node = n;
    };
    try testing.expectEqual(4, node.?.caret.?.at);
    try testing.expectEqual(3, countColored(&a.f, .rect, a.f.theme.colors.caret));
    // The node's caret moves with the main caret after an edit too.
    try a.typed("x");
    for (a.f.semantics.nodes.items) |n| if (n.role == .text_input) {
        node = n;
    };
    try testing.expectEqual(6, node.?.caret.?.at);
}

test "a key and an Alt+click in the same frame go in event order" {
    var a: Area = undefined;
    try a.init("one\ntwo");
    defer a.deinit();
    // Typed, then the caret added: the text at the first caret only.
    t_ui.typeText(&a.t.ui, "a");
    try altClick(&a, 1);
    try a.frame();
    try testing.expectEqualStrings("aone\ntwo", a.text.items);
    try expectCarets(&a, &.{ 1, 5 });
    // The caret added, then typed: at both.
    try a.key(.escape);
    try altClick(&a, 0);
    t_ui.typeText(&a.t.ui, "b");
    try a.frame();
    try testing.expectEqualStrings("baone\nbtwo", a.text.items);
}

test "carets are bounded: past max_carets none is added" {
    var a: Area = undefined;
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    for (0..max_carets + 10) |_| try long.appendSlice(testing.allocator, "x\n");
    try a.init(long.items);
    defer a.deinit();
    for (0..max_carets + 5) |_| t_ui.keyWith(&a.t.ui, .down, .{ .ctrl = true, .alt = true });
    try a.frame();
    try testing.expectEqual(max_carets, (try caretsOf(&a)).all.len);
    try a.typed("y");
    try testing.expectEqual(long.items.len + max_carets, a.text.items.len);
}

test "an edit at several carets that runs out of memory leaves the text and its history as they were" {
    var a: Area = undefined;
    try a.init("ab\ncd");
    defer a.deinit();
    try altClick(&a, 1);
    try a.frame();
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    a.text.clearAndFree(testing.allocator);
    try a.text.ensureTotalCapacityPrecise(testing.allocator, 5);
    a.text.appendSliceAssumeCapacity("ab\ncd");
    var ed: Editor = .{ .f = &a.f, .gpa = failing.allocator(), .text = &a.text, .st = a.st(), .opts = .{ .history = &a.history }, .width = 100, .view_h = 100 };
    try testing.expectError(error.OutOfMemory, ed.insert("x"));
    try testing.expectEqualStrings("ab\ncd", a.text.items);
    try testing.expectEqual(0, a.history.edits.items.len);
    try expectCarets(&a, &.{ 0, 3 });
}

test "out of memory anywhere in frames with several carets comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try Font.parse(@import("../font/bundled.zig").sans);
            var faces = [_]Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            var history: edit.TextHistory = .init(gpa);
            defer history.deinit();
            try text.appendSlice(gpa, "foo bar\nfoo baz");
            for (0..6) |k| {
                switch (k) {
                    1 => t_ui.click(&ui, 20, 15),
                    2 => {
                        t_ui.keyWith(&ui, .d, .{ .ctrl = true });
                        t_ui.keyWith(&ui, .d, .{ .ctrl = true });
                        t_ui.keyWith(&ui, .down, .{ .ctrl = true, .alt = true });
                    },
                    3 => t_ui.typeText(&ui, "xy"),
                    4 => {
                        t_ui.key(&ui, .backspace);
                        t_ui.keyWith(&ui, .z, .{ .ctrl = true });
                    },
                    5 => t_ui.keyWith(&ui, .z, .{ .ctrl = true, .shift = true }),
                    else => {},
                }
                var f = try ui.begin(300, 200, 1);
                _ = try textArea(&f, here, box, gpa, &text, .{ .history = &history });
                try f.end();
            }
        }
    }.run, .{});
}

test "review of #548: carets that cross as they move stay apart; those that meet still merge" {
    var a: Area = undefined;
    try a.init("abcdef\nab\nab");
    defer a.deinit();
    // The main caret aims far right (an earlier Up over a long line);
    // the other, after it, aims at its own column: Up puts them the
    // other way round.
    a.place(7);
    a.st().goal_x = 1e6;
    a.st().more[0] = .{ .caret = 8, .anchor = 8 };
    a.st().more_n = 1;
    try a.key(.up);
    try expectCarets(&a, &.{ 1, 6 });
    try testing.expectEqual(6, a.caret());
    // Down twice: both at the last line's end, one.
    try a.key(.down);
    try a.key(.down);
    try a.key(.end);
    try expectCarets(&a, &.{12});
}

test "review of #548: an undo or redo at several carets that runs out of memory after it is made still says changed" {
    var a: Area = undefined;
    try a.init("ab\ncd");
    defer a.deinit();
    try altClick(&a, 1);
    try a.frame();
    try a.typed("x");
    try testing.expectEqualStrings("xab\nxcd", a.text.items);
    for ([_]bool{ true, false }) |undo| {
        const arena = a.f.arena;
        var failing = std.testing.FailingAllocator.init(arena, .{ .fail_index = 0 });
        a.f.arena = failing.allocator();
        var ed: Editor = .{ .f = &a.f, .gpa = testing.allocator, .text = &a.text, .st = a.st(), .opts = .{ .history = &a.history }, .width = 100, .view_h = 100 };
        try ed.history(undo);
        a.f.arena = arena;
        try testing.expect(ed.result.changed);
        try testing.expectEqualStrings(if (undo) "ab\ncd" else "xab\nxcd", a.text.items);
        try expectCarets(&a, if (undo) &.{ 0, 3 } else &.{ 1, 5 });
    }
}

test "review of #548: an edit at several carets out of memory at any point changes nothing, or is made whole" {
    var a: Area = undefined;
    try a.init("ab\ncd");
    defer a.deinit();
    try altClick(&a, 1);
    try a.frame();
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(a.f.arena, .{ .fail_index = i });
        const arena = a.f.arena;
        a.f.arena = failing.allocator();
        defer a.f.arena = arena;
        var ed: Editor = .{ .f = &a.f, .gpa = testing.allocator, .text = &a.text, .st = a.st(), .opts = .{ .history = &a.history }, .width = 100, .view_h = 100 };
        const got = ed.insert("x");
        a.f.arena = arena;
        if (got) |changed| {
            try testing.expect(changed);
            try testing.expectEqualStrings("xab\nxcd", a.text.items);
            try expectCarets(&a, &.{ 1, 5 });
            break;
        } else |_| {
            try testing.expectEqualStrings("ab\ncd", a.text.items);
            try testing.expectEqual(0, a.history.edits.items.len);
        }
    }
}

test "review of #548: Ctrl+Delete at a caret before another's selection stops at that selection" {
    var a: Area = undefined;
    try a.init("abcdef gh");
    defer a.deinit();
    a.place(0);
    a.st().more[0] = .{ .caret = 4, .anchor = 2 };
    a.st().more_n = 1;
    try a.keyWith(.delete, .{ .ctrl = true });
    try testing.expectEqualStrings("ef gh", a.text.items);
}

test "review of #548: a middle-click paste still being read goes in where it was clicked only, not at a caret added since" {
    var a: Area = undefined;
    try a.init("one\ntwo");
    defer a.deinit();
    try a.prim.text.appendSlice(testing.allocator, "P");
    a.prim.pending = true;
    const p = try rowPoint(&a, 0, 1);
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = p.x, .y = p.y } });
    try a.frame();
    try altClick(&a, 1);
    try a.frame();
    a.prim.pending = false;
    a.t.ui.addEvent(.paste);
    try a.frame();
    try testing.expect(std.mem.count(u8, a.text.items, "P") <= 1);
}

test "review of #548: Ctrl+Alt+Down while a middle-click paste is read cancels it, as a press elsewhere does" {
    var a: Area = undefined;
    try a.init("one\ntwo");
    defer a.deinit();
    try a.prim.text.appendSlice(testing.allocator, "P");
    a.prim.pending = true;
    const p = try rowPoint(&a, 0, 1);
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = p.x, .y = p.y } });
    try a.frame();
    try a.keyWith(.down, .{ .ctrl = true, .alt = true });
    try expectCarets(&a, &.{ 0, 4 });
    a.prim.pending = false;
    a.t.ui.addEvent(.paste);
    try a.frame();
    try testing.expectEqualStrings("one\ntwo", a.text.items);
}

test "review of #548: Ctrl+D's word over another caret then typing in the same frame: merged first" {
    var a: Area = undefined;
    try a.init("foo bar");
    defer a.deinit();
    a.place(1);
    a.st().more[0] = .{ .caret = 2, .anchor = 2 };
    a.st().more_n = 1;
    t_ui.keyWith(&a.t.ui, .d, .{ .ctrl = true });
    t_ui.typeText(&a.t.ui, "x");
    try a.frame();
    try testing.expectEqualStrings("x bar", a.text.items);
    // A word over no other caret stays as it is.
    a.place(5);
    a.st().more[0] = .{ .caret = 0, .anchor = 0 };
    a.st().more_n = 1;
    try a.keyWith(.d, .{ .ctrl = true });
    const got = try caretsOf(&a);
    try testing.expectEqualSlices(Selection, &.{ .{ .anchor = 0, .caret = 0 }, .{ .anchor = 2, .caret = 5 } }, got.all);
}

test "review of #548: a drag over another caret's selection then typing in the same frame: merged first" {
    var a: Area = undefined;
    try a.init("foo foo");
    defer a.deinit();
    a.place(7);
    a.st().more[0] = .{ .caret = 3, .anchor = 0 };
    a.st().more_n = 1;
    a.st().dragging = true;
    const p = try rowPoint(&a, 0, 0);
    a.t.ui.addEvent(.{ .pointer_motion = .{ .x = p.x - 5, .y = p.y } });
    t_ui.typeText(&a.t.ui, "x");
    try a.frame();
    try testing.expectEqualStrings("x", a.text.items);
}

test "golden: three selections (one over a colored span) and a caret alone; dark and light" {
    const golden = @import("../render/golden.zig");
    const Theme = @import("../core/theme.zig").Theme;
    inline for (.{ "text_area_carets_dark", "text_area_carets_light" }, 0..) |name, k| {
        var a: Area = undefined;
        try a.init("let a = 1;\nlet b = 2;\nlet c = 3;\nend");
        defer a.deinit();
        a.t.ui.theme = if (k == 0) Theme.dark else Theme.light;
        a.place(1);
        for (0..3) |_| t_ui.keyWith(&a.t.ui, .d, .{ .ctrl = true });
        try a.frame();
        a.st().more[a.st().more_n] = .{ .caret = 36, .anchor = 36 };
        a.st().more_n += 1;
        a.f = try a.t.frame(300, 200, 1);
        const spans = [_]Span{.{ .start = 11, .end = 14, .color = a.f.theme.syntax.get(.keyword).color }};
        _ = try textArea(&a.f, here, box, testing.allocator, &a.text, .{ .spans = &spans });
        const b = try a.t.render(&a.f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "#734: a text area in a Ui without fonts draws nothing and says its value, concealed, without panicking" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "key=secret");
    var f = try ui.begin(200, 100, 1);
    _ = try textArea(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 100 }, testing.allocator, &text, .{ .label = "Env", .spans = &.{.{ .start = 4, .end = 10, .conceal = true }} });
    var value: []const u8 = "";
    for (f.semantics.nodes.items) |n| if (n.role == .text_input) {
        value = n.value;
    };
    try testing.expectEqualStrings("key=\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}", value);
    try f.end();
}

/// The point on screen where the caret at byte `at` is drawn, on its
/// row's middle.
fn bytePoint(a: *Area, at: usize) !struct { x: f32, y: f32 } {
    const l = try a.lines();
    const c = l.caretOf(a.text.items, .{ .at = at });
    const inner = innerOf(&a.f, box);
    return .{ .x = inner.x + c.x, .y = inner.y + l.lines[c.k].y + l.line_h / 2 };
}

fn nodeCaret(a: *Area) !@TypeOf(@as(@import("../core/semantics.zig").Node, undefined).caret) {
    for (a.f.semantics.nodes.items) |n| if (n.role == .text_input) return n.caret;
    return error.NoNode;
}

const mention = "hi @ada there"; // "@ada" is bytes 3..7
const ada: []const Atomic = &.{.{ .start = 3, .end = 7, .chip = true }};

test "#998: Result gives the main caret and anchor once the frame's input is in: a click and Shift+keys in one frame" {
    var a: Area = undefined;
    try a.init("hello world");
    defer a.deinit();
    const p = try bytePoint(&a, 5);
    t_ui.click(&a.t.ui, p.x, p.y);
    t_ui.keyWith(&a.t.ui, .right, .{ .shift = true });
    t_ui.keyWith(&a.t.ui, .right, .{ .shift = true });
    try a.frame();
    try testing.expectEqual(7, a.last.caret);
    try testing.expectEqual(5, a.last.anchor);
    // Options.select sets them; the Result reads them back.
    a.opts.select = .{ .anchor = 11, .caret = 6 };
    try a.frame();
    a.opts.select = null;
    try testing.expectEqual(6, a.last.caret);
    try testing.expectEqual(11, a.last.anchor);
}

test "#998: the arrows and word moves step over an atomic range whole" {
    var a: Area = undefined;
    try a.init(mention);
    defer a.deinit();
    a.opts.atomic = ada;
    a.place(3);
    try a.key(.right);
    try testing.expectEqual(7, a.caret());
    try a.key(.left);
    try testing.expectEqual(3, a.caret());
    a.place(7);
    try a.keyWith(.left, .{ .ctrl = true }); // a word move into "ada"
    try testing.expectEqual(3, a.caret());
    try a.keyWith(.right, .{ .shift = true });
    try testing.expectEqual(7, a.last.caret);
    try testing.expectEqual(3, a.last.anchor);
    // From past its end, Left stops at its end; Backspace there takes
    // the space alone.
    a.place(8);
    try a.key(.left);
    try testing.expectEqual(7, a.caret());
    a.place(8);
    try a.key(.backspace);
    try testing.expectEqualStrings("hi @adathere", a.text.items);
}

test "#998: Backspace or Delete next to a range removes it whole, one undo step; redo removes it again" {
    var a: Area = undefined;
    try a.init(mention);
    defer a.deinit();
    a.opts.atomic = ada;
    a.place(7);
    try a.key(.backspace);
    try testing.expectEqualStrings("hi  there", a.text.items);
    try testing.expectEqual(3, a.caret());
    try a.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings(mention, a.text.items);
    try testing.expectEqual(7, a.caret());
    try a.keyWith(.z, .{ .ctrl = true, .shift = true });
    try testing.expectEqualStrings("hi  there", a.text.items);
    try a.keyWith(.z, .{ .ctrl = true });
    a.place(3);
    try a.key(.delete);
    try testing.expectEqualStrings("hi  there", a.text.items);
    // A selection reaching in, made by code, takes it whole too.
    try a.keyWith(.z, .{ .ctrl = true });
    a.opts.select = .{ .anchor = 0, .caret = 5 };
    try a.frame();
    a.opts.select = null;
    try testing.expectEqual(7, a.last.caret);
    try a.key(.backspace);
    try testing.expectEqualStrings(" there", a.text.items);
    // An anchor inside goes outward too.
    try a.keyWith(.z, .{ .ctrl = true });
    a.opts.select = .{ .anchor = 5, .caret = 13 };
    try a.frame();
    a.opts.select = null;
    try testing.expectEqual(3, a.last.anchor);
    a.opts.select = .{ .anchor = 5, .caret = 0 };
    try a.frame();
    a.opts.select = null;
    try testing.expectEqual(7, a.last.anchor);
}

test "#998: an undo drops the ranges for the rest of its frame: they were the text's before it" {
    var a: Area = undefined;
    try a.init(mention);
    defer a.deinit();
    a.opts.atomic = ada;
    a.place(7);
    try a.key(.backspace);
    try testing.expectEqualStrings("hi  there", a.text.items);
    a.opts.atomic = &.{.{ .start = 4, .end = 9 }}; // "there", as the caller now sees it
    try a.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings(mention, a.text.items);
    try testing.expectEqual(7, a.last.caret); // where it was, not moved by a stale range
}

test "#998: a caret put inside by code and typing in one frame: the text goes in at the nearer edge" {
    var a: Area = undefined;
    try a.init(mention);
    defer a.deinit();
    a.opts.atomic = ada;
    a.opts.select = .{ .anchor = 5, .caret = 5 };
    t_ui.typeText(&a.t.ui, "x");
    try a.frame();
    a.opts.select = null;
    try testing.expectEqualStrings("hi x@ada there", a.text.items);
    try testing.expectEqual(4, a.last.caret);
}

test "#998: a click inside puts the caret at the nearer edge; a drag and a Shift+click take the range whole" {
    var a: Area = undefined;
    try a.init(mention);
    defer a.deinit();
    a.opts.atomic = ada;
    var p = try bytePoint(&a, 4);
    t_ui.click(&a.t.ui, p.x, p.y);
    try a.frame();
    try testing.expectEqual(3, a.last.caret);
    p = try bytePoint(&a, 6);
    t_ui.click(&a.t.ui, p.x, p.y);
    try a.frame();
    try testing.expectEqual(7, a.last.caret);
    // Shift+click from the start: the selection takes it.
    a.place(0);
    p = try bytePoint(&a, 4);
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y, .mods = .{ .shift = true } } });
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y, .mods = .{ .shift = true } } });
    try a.frame();
    try testing.expectEqual(0, a.last.anchor);
    try testing.expectEqual(7, a.last.caret);
    // A drag from the end back into it.
    const from = try bytePoint(&a, 13);
    const to = try bytePoint(&a, 6);
    a.t.ui.addEvent(.{ .pointer_motion = .{ .x = from.x, .y = from.y } });
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = from.x, .y = from.y } });
    a.t.ui.addEvent(.{ .pointer_motion = .{ .x = to.x, .y = to.y } });
    try a.frame();
    try testing.expectEqual(13, a.last.anchor);
    try testing.expectEqual(3, a.last.caret);
    a.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = to.x, .y = to.y } });
    try a.frame();
}

test "#998: a click inside and typing in one frame: the text goes in at the edge; a key after it steps over the moved range" {
    var a: Area = undefined;
    try a.init(mention);
    defer a.deinit();
    a.opts.atomic = ada;
    const p = try bytePoint(&a, 4);
    t_ui.click(&a.t.ui, p.x, p.y);
    t_ui.typeText(&a.t.ui, "x");
    t_ui.key(&a.t.ui, .right); // over "@ada", now at 4..8
    try a.frame();
    try testing.expectEqualStrings("hi x@ada there", a.text.items);
    try testing.expectEqual(8, a.last.caret);
    // A range removed is gone for the frame's later keys.
    a.opts.atomic = &.{.{ .start = 4, .end = 8 }};
    a.place(8);
    t_ui.key(&a.t.ui, .backspace);
    t_ui.key(&a.t.ui, .right);
    try a.frame();
    try testing.expectEqualStrings("hi x there", a.text.items);
    try testing.expectEqual(5, a.last.caret);
}

test "#998: several carets stay out of ranges: each steps over, each Backspace removes its own whole" {
    var a: Area = undefined;
    try a.init("@a x @b y");
    defer a.deinit();
    a.opts.atomic = &.{ .{ .start = 0, .end = 2 }, .{ .start = 5, .end = 7 } };
    a.place(0);
    a.st().more[0] = .{ .caret = 5, .anchor = 5 };
    a.st().more_n = 1;
    try a.key(.right);
    try expectCarets(&a, &.{ 2, 7 });
    try a.key(.backspace);
    try testing.expectEqualStrings(" x  y", a.text.items);
    try expectCarets(&a, &.{ 0, 3 });
    try a.keyWith(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("@a x @b y", a.text.items);
    try expectCarets(&a, &.{ 2, 7 });
    // Carets put inside by code are moved out, to the nearer edge.
    a.place(1);
    a.st().more[0] = .{ .caret = 6, .anchor = 6 };
    a.st().more_n = 1;
    try a.frame();
    try expectCarets(&a, &.{ 0, 5 });
}

test "#998: ranges at the text's start and end" {
    var a: Area = undefined;
    try a.init("@a b @c");
    defer a.deinit();
    a.opts.atomic = &.{ .{ .start = 0, .end = 2 }, .{ .start = 5, .end = 7 } };
    a.place(0);
    try a.key(.right);
    try testing.expectEqual(2, a.caret());
    try a.keyWith(.end, .{ .ctrl = true });
    try a.key(.left);
    try testing.expectEqual(5, a.caret());
    try a.key(.delete);
    try testing.expectEqualStrings("@a b ", a.text.items);
    a.place(2);
    try a.key(.backspace);
    try testing.expectEqualStrings(" b ", a.text.items);
}

test "#998: hostile ranges: past the end, reversed, empty, mid-character or overlapping are cut or dropped" {
    const text = "a\u{e9}b@cd ef"; // é is bytes 1..3
    const got = try resolveAtoms(testing.allocator, text, &.{
        .{ .start = 9, .end = 400 }, // cut to 9..10
        .{ .start = 6, .end = 4 }, // reversed
        .{ .start = 5, .end = 5 }, // empty
        .{ .start = 2, .end = 4 }, // mid-character: 1..4
        .{ .start = 3, .end = 6 }, // overlaps the one before: dropped
        .{ .start = 4, .end = 7, .chip = true }, // starts at its end: kept
        .{ .start = 4, .end = 6 }, // inside one kept: dropped
        .{ .start = std.math.maxInt(usize), .end = std.math.maxInt(usize) }, // past it all
    });
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(Atomic, &.{
        .{ .start = 1, .end = 4 },
        .{ .start = 4, .end = 7, .chip = true },
        .{ .start = 9, .end = 10 },
    }, got);
}

test "#998: random ranges and keys never leave a caret inside a range kept" {
    var a: Area = undefined;
    try a.init("the quick @brown fox\njumps @over the lazy dog");
    defer a.deinit();
    var prng = std.Random.DefaultPrng.init(998);
    const r = prng.random();
    const keys = [_]Key{ .left, .right, .up, .down, .home, .end, .backspace, .delete };
    for (0..200) |_| {
        var ranges: [6]Atomic = undefined;
        for (&ranges) |*x| x.* = .{ .start = r.uintAtMost(usize, a.text.items.len + 4), .end = r.uintAtMost(usize, a.text.items.len + 4) };
        a.opts.atomic = &ranges;
        if (r.boolean()) a.place(r.uintAtMost(usize, a.text.items.len));
        t_ui.keyWith(&a.t.ui, keys[r.uintLessThan(usize, keys.len)], .{ .ctrl = r.boolean(), .shift = r.boolean() });
        try a.frame();
        // A frame with the ranges given for the text as it is now.
        try a.frame();
        const now = try resolveAtoms(testing.allocator, a.text.items, &ranges);
        defer testing.allocator.free(now);
        for (now) |x| for ([_]usize{ a.last.caret, a.last.anchor }) |p| try testing.expect(!(p > x.start and p < x.end));
    }
}

test "review of #997: a range given around the caret moves it to an edge out of view: the view follows it" {
    var lines: [200]u8 = undefined;
    for (0..100) |k| lines[2 * k ..][0..2].* = "x\n".*;
    var a: Area = undefined;
    try a.init(&lines);
    defer a.deinit();
    a.st().scroll.y = 300;
    a.place(60); // line 30
    try a.frame();
    try testing.expectEqual(300, a.st().scroll.y);
    a.opts.atomic = &.{.{ .start = 0, .end = 160 }};
    try a.frame();
    try testing.expectEqual(0, a.last.caret);
    try testing.expectEqual(0, a.st().scroll.y);
}

test "#998: screen readers get a caret outside ranges; a preedit shows at the edge, the chip after it" {
    var a: Area = undefined;
    try a.init(mention);
    defer a.deinit();
    a.opts.atomic = ada;
    a.place(6);
    try a.frame();
    try testing.expectEqual(7, (try nodeCaret(&a)).?.at);
    a.place(5);
    try a.frame();
    try testing.expectEqual(3, (try nodeCaret(&a)).?.at);
    try testing.expectEqual(3, a.last.caret);
    const chip = a.f.theme.colors.control;
    const was = try rectsIn(&a.f, chip, 0, 1000);
    try testing.expectEqual(1, was.len);
    const before = was[0]; // the frame's arena goes with the next frame
    a.t.ui.addEvent(.{ .preedit = Event.Preedit.init("xy", null) });
    try a.frame();
    const after = try rectsIn(&a.f, chip, 0, 1000);
    try testing.expectEqual(1, after.len);
    try testing.expect(after[0].x > before.x + 2);
    try testing.expectEqual(before.w, after[0].w);
}

test "#998: out of memory anywhere in frames with atomic ranges comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try Font.parse(@import("../font/bundled.zig").sans);
            var faces = [_]Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            var history = edit.TextHistory.init(gpa);
            defer history.deinit();
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            try text.appendSlice(gpa, mention);
            for (0..4) |k| {
                if (k == 1) t_ui.click(&ui, 40, 15);
                if (k == 2) t_ui.key(&ui, .backspace);
                if (k == 3) t_ui.keyWith(&ui, .z, .{ .ctrl = true });
                var f = try ui.begin(300, 200, 1);
                _ = try textArea(&f, here, box, gpa, &text, .{ .atomic = ada, .history = &history });
                try f.end();
            }
        }
    }.run, .{});
}

test "#998 golden: chips on a wrapped line, one selected, a caret after one; dark, light and high contrast, audited" {
    const golden = @import("../render/golden.zig");
    const audit = @import("../core/audit.zig");
    const Theme = @import("../core/theme.zig").Theme;
    inline for (.{ "text_area_chips_dark", "text_area_chips_light", "text_area_chips_high_contrast_dark", "text_area_chips_high_contrast_light" }, 0..) |name, k| {
        var a: Area = undefined;
        try a.init("ask @ada and @grace about the @compiler-backend before friday");
        defer a.deinit();
        a.t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        a.t.ui.high_contrast = k >= 2;
        a.opts.label = "Message";
        a.opts.atomic = &.{ .{ .start = 4, .end = 8, .chip = true }, .{ .start = 13, .end = 19, .chip = true }, .{ .start = 30, .end = 47, .chip = true } };
        a.opts.select = .{ .anchor = 12, .caret = 19 };
        try a.frame();
        a.opts.select = null;
        a.place(8);
        a.f = try a.t.frame(300, 200, 1);
        a.f.focus(a.last.id);
        a.st().more[0] = .{ .caret = 12, .anchor = 19 };
        a.st().more_n = 1;
        _ = try textArea(&a.f, here, box, testing.allocator, &a.text, a.opts);
        const b = try a.t.render(&a.f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
        var found = try audit.audit(testing.allocator, audit.Input.fromFrame(&a.f, b));
        defer found.deinit();
        try found.expectAccessible(.{});
    }
}
