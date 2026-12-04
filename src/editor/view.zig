// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! swala's view of a file: the text with line numbers, scrolled both ways,
//! drawing only the visible lines and columns (`lines.zig`). It draws an
//! `Editor` and edits through it: keys and typed text become commands,
//! clicks place carets and drags select.

const std = @import("std");
const zui = @import("zui");
const lines = @import("lines.zig");
const Rope = @import("rope.zig").Rope;
const Editor = @import("Editor.zig");
const Buffer = Editor.Buffer;
const Document = @import("Document.zig");
const keymap = @import("keymap.zig");
const Keymap = keymap.Keymap;
const syntax = @import("syntax/tree_sitter.zig");
const highlight = @import("syntax/highlight.zig");
const Background = @import("syntax/Background.zig");
const config = @import("config.zig");
const FindBar = @import("find_bar.zig").FindBar;
const commands = @import("commands.zig");
const ProjectPanel = @import("project_panel.zig").ProjectPanel;

/// The palette's place in the source, for its ID.
const palette_src = paletteSrc();

fn paletteSrc() std.builtin.SourceLocation {
    return @src();
}
const find = @import("find.zig");
const log = std.log.scoped(.swala);

/// Text size in logical pixels.
pub const font_size = 14;

pub const View = struct {
    /// Fallback chain, primary first; line metrics come from the primary.
    faces: []const zui.text.Face,
    editor: *Editor,
    /// The file `editor` edits, if any: Ctrl+S saves it, and the window
    /// title names it (with `●` when modified).
    document: ?*Document = null,
    lines: lines.Lines,
    /// What keys do: `Keymap.default` to start with.
    keymap: Keymap,
    /// Settings that change while swala runs (`set_option`, config.json).
    options: config.Options = .{},
    /// Find and replace, above the text (Ctrl+F, Ctrl+H).
    find_bar: FindBar = .{},
    /// The command palette (Ctrl+Shift+P): shown, and what's typed in it.
    palette_open: bool = false,
    palette_query: std.ArrayList(u8) = .empty,
    /// What had the focus when the palette opened.
    palette_return: zui.Id = .none,
    /// Project search, below the text (Ctrl+Shift+F).
    project: ProjectPanel = .{},
    /// The files open (main's): searched as buffers, and where a
    /// project replace makes its edits. Null: only `document`.
    files: ?*@import("files.zig").Files = null,
    /// Opens another file (a project search result): true when it's
    /// open, in this view's editor. Unset, only the file shown opens.
    open_file: ?struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque, path: []const u8) bool } = null,
    /// Syntax highlighting, when the text's language is known: the
    /// highlights drawn and the worker parsing the text. Plain otherwise.
    syntax: ?Syntax = null,
    /// Columns of the widest line, for the horizontal scroll range: of
    /// the whole text when it is small enough to measure, otherwise of
    /// the lines shown so far (the range grows as wider lines show).
    // ponytail: columns × the width of "0" is right for monospace text;
    // wide characters from fallback fonts (CJK, emoji) are wider, so the
    // end of such lines can be out of reach, and carets and clicks on
    // them are off. Text layout (E4) will measure lines.
    widest: usize,
    /// Modifiers held, followed through key events: clicks need them
    /// (Alt adds a cursor, Shift extends).
    mods: zui.Mods = .{},
    /// What an input method is composing, shown at the first caret.
    preedit: zui.Event.Preedit = .{},
    /// A paste is waiting for another app's text (read in the background):
    /// it goes in at the caret when the `paste` event says it is there.
    // ponytail: also set when there was nothing to paste at all; a
    // later paste event (only Ctrl+V starts reads) then pastes.
    paste_wanted: bool = false,
    /// Where the selection being dragged started, while the left button
    /// is held on the text.
    // ponytail: an offset, not an anchor: an edit during a drag (another
    // author's) shifts what it points at.
    drag_from: ?usize = null,
    /// A caret, put by a click at the trailing edge of the
    /// cluster before it (`zui.hit.Place.trailing`): where the direction
    /// changes, one offset has two places on screen, and the caret shows
    /// on the edge clicked. Dropped by the next command, or an edit.
    trailing: ?struct { at: usize, ops: usize } = null,
    /// The first caret's column, kept until the caret or the text changes
    /// (finding it reads the line up to the caret).
    caret_column: ?struct { at: usize, ops: usize, column: usize } = null,
    /// Where text was last drawn: clicks of the next frame are placed
    /// with it (and tests aim with it).
    geometry: Geometry = .{},
    /// Where each line drawn last frame starts, from line `rows_first`:
    /// before lines are counted, line starts are estimates, so clicks
    /// must find the line drawn under them here, not estimate again.
    // ponytail: up to `max_rows` rows (a 4K screen at 14 px has ~110);
    // rows below fall back to estimates.
    rows: [max_rows]usize = undefined,
    rows_first: usize = 0,
    rows_len: usize = 0,
    /// The buffer's log length when `rows` were found: edits since (made
    /// earlier in the frame a click comes in) move them.
    rows_ops: usize = 0,
    /// Places reached on long lines, so the next frame (or caret column)
    /// walks on from near where the view is, not from the line's start.
    /// Dropped when the text changes.
    marks: [max_marks]Mark = undefined,
    marks_len: usize = 0,
    /// The next slot `remember` overwrites once `marks` is full.
    marks_next: usize = 0,
    marks_ops: usize = 0,
    /// Bytes walked over to reach columns, all told (tests check a step
    /// adds little).
    walked: usize = 0,

    /// Highlighting for the view (`syntax`): both outlive it.
    /// The view's highlights; `background` parses for them (null when
    /// the language is colored by its lexer).
    pub const Syntax = struct { highlights: *highlight.Highlights, background: ?*Background };

    const max_rows = 512;
    /// A view mark and a caret (or click) mark for every row shown.
    const max_marks = 2 * max_rows;
    /// Lines shorter than this are walked from their start: no mark.
    const mark_after = 4096;
    /// Lines with right-to-left text up to this long (bytes) are laid
    /// out whole (`Laid`); longer ones go by column.
    // ponytail: past it, right-to-left text is drawn in visual order per
    // tab segment but carets, selections and clicks go by logical
    // column; laying out only the part in view (from a mark) would lift
    // the limit.
    const max_laid = mark_after;

    /// Column `col` of the line starting at `start` begins `at` bytes in,
    /// at a cluster boundary. A line keeps one of each kind: where the
    /// view's left edge is, and where the caret or a click was, so one
    /// doesn't push out the other.
    const Mark = struct { start: usize, col: usize, at: usize, kind: Kind = .view };
    const Kind = enum { view, point };

    pub const Geometry = struct {
        /// x of column 0 and y of line 0's top, scrolled (pixels). y is
        /// f64: line 0 is far above the view in a file of millions of
        /// lines, and f32 is exact only to 16M; a row's y relative to the
        /// view is small again.
        // ponytail: x stays f32: scrolled past 16M pixels (some 2M
        // columns), text is drawn and hit a few pixels off; x relative to
        // the view, as for y, would fix it.
        text_x: f32 = 0,
        line0_y: f64 = 0,
        column_w: f32 = 0,
        line_h: f32 = 0,
        /// The scale these pixels are in.
        scale: f32 = 1,
    };

    /// Texts up to this size are measured whole for `widest`.
    const measured = 64 << 20;

    pub fn init(gpa: std.mem.Allocator, faces: []const zui.text.Face, editor: *Editor) !View {
        const text = &editor.buffer.text;
        const widest = if (text.len() <= measured) try lines.widest(gpa, text) else 0;
        return .{ .faces = faces, .editor = editor, .lines = .init(text), .keymap = try .default(gpa), .widest = widest };
    }

    /// Shows `editor` (`document` its file, `syntax` its colors) in
    /// place of the one shown: what was cached for the old text goes;
    /// the keys, options and panels stay.
    pub fn show(v: *View, editor: *Editor, document: ?*Document, colors: ?Syntax) !void {
        const text = &editor.buffer.text;
        v.widest = if (text.len() <= measured) try lines.widest(editor.gpa, text) else 0;
        v.editor = editor;
        v.document = document;
        v.syntax = colors;
        v.lines = .init(text);
        v.preedit = .{};
        v.drag_from = null;
        v.trailing = null;
        v.caret_column = null;
        v.rows_len = 0;
        v.rows_ops = 0;
        v.marks_len = 0;
        v.marks_ops = 0;
        v.walked = 0;
        // A Ctrl+V still being read was for the editor shown before.
        v.paste_wanted = false;
        // An open find bar's query applies to this editor too.
        v.find_bar.refind = true;
    }

    pub fn deinit(v: *View) void {
        v.keymap.deinit();
        v.find_bar.deinit(v.editor.gpa);
        v.palette_query.deinit(v.editor.gpa);
        v.project.deinit(v.editor.gpa);
    }

    /// Does what a key bound to `a` asks (key `k`); true when the
    /// selection moved.
    /// `ei`: the key's event.
    fn act(v: *View, f: *zui.Ui.Frame, a: keymap.Action, k: zui.Event.Key, ei: usize) !bool {
        switch (a) {
            .command => |cmd| {
                try v.run(cmd);
                return true;
            },
            .save => if (!k.repeat) v.save(), // holding Ctrl+S saves once
            .copy => try v.copy(f, false),
            .cut => {
                try v.copy(f, true);
                return true;
            },
            .option => |o| {
                var opts = v.options;
                // Checked when bound (keymap.json).
                opts.set(o.name, o.value) catch {};
                try v.setOptions(opts);
            },
            .paste => if (try f.paste()) |text| {
                try v.run(.{ .insert = .{ .text = text } });
                return true;
            } else {
                v.paste_wanted = true;
            },
            .open_find, .open_replace => {
                v.palette_open = false; // from the palette's field: the bar instead
                try v.find_bar.show(v.editor.gpa, v.editor, a == .open_replace);
                // What's typed after the shortcut goes to the query.
                f.focusAfter(FindBar.queryId(f), ei);
            },
            .open_project_search => {
                v.palette_open = false;
                try v.project.show(v.editor.gpa, v.editor);
                // What's typed after the shortcut goes to the query.
                f.focusAfter(ProjectPanel.queryId(f), ei);
            },
            .open_palette => {
                if (!v.palette_open) v.palette_return = f.input.?.focused;
                v.palette_open = true;
                f.focusAfter(zui.widgets.paletteFieldId(f, palette_src, 0), ei);
            },
        }
        return false;
    }

    /// The command palette, while open: the commands that need no
    /// arguments, with their shortcuts; true when it ran one.
    fn buildPalette(v: *View, f: *zui.Ui.Frame) !bool {
        if (!v.palette_open) {
            // Built closed too: it gives the focus back when it closes.
            _ = try zui.widgets.palette(f, palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, &.{}, .{});
            return false;
        }
        const items = try f.arena.alloc(zui.widgets.PaletteItem, commands.no_args.len);
        for (commands.no_args, items) |c, *it| {
            const buf = try f.arena.alloc(u8, 128);
            it.* = .{ .label = c.name, .detail = v.keymap.shortcut(buf, c.name) orelse "" };
        }
        const chosen = try zui.widgets.palette(f, palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .placeholder = "Run a command", .return_focus = v.palette_return }) orelse return false;
        const name = commands.no_args[chosen].name;
        _ = commands.run(v, f.arena, Buffer.local, name, null) catch |e| {
            log.warn("command {s}: {t}", .{ name, e });
            return false;
        };
        return true;
    }

    pub fn build(v: *View, f: *zui.Ui.Frame) !void {
        f.cursor = .text; // the whole window is text, for now
        const s = f.scale;
        const size = font_size * s;
        // One line height from the primary font (not lineMetricsFor): line
        // positions stay arithmetic; a taller fallback glyph (emoji, CJK)
        // may reach into the next line, as in other code editors.
        const m = zui.text.lineMetrics(v.faces[0].font, size);
        const line_h = @ceil(m.height);
        const digit = zui.text.width(v.faces, "0", size);
        const pad = @round(4 * s);

        // Keys and typed text first: they may change the line count, and
        // with it the gutter.
        var moved = false;
        // Modifiers as they were when the left button went down, in event
        // order (Alt can be released in the same frame as the click).
        var press_mods = v.mods;
        // A key the keymap took (an action, or part of a chord) types
        // nothing: its text event, right after it, is dropped. Text with
        // no key right before it (an input method's) always types.
        var took = false;
        // The text's click region. A press on it is taken here, in order
        // with keys and text (a click then typing types at the click), and
        // placed with last frame's geometry: what was drawn under the
        // pointer, even if a wheel in this frame scrolled since.
        const click_id = f.id(@src(), 0);
        // The scale event coordinates are in: last frame's, until a
        // resize in this frame changes it.
        var pointer_scale = v.geometry.scale;
        for (f.events, 0..) |e, ei| {
            const drop_text = took;
            took = false;
            // Keys and text for the find bar's fields are theirs, but for
            // bindings that aren't about editing text (save, find next,
            // ...): those still run.
            // A paste the text asked for (Ctrl+V before the bar opened) is
            // still the text's.
            const bar_event = e == .key or e == .text or e == .preedit or (e == .paste and !v.paste_wanted);
            if (bar_event) if (FindBar.took(f, ei, click_id)) {
                if (e == .key) {
                    v.trackMods(e.key);
                    // Escape closes the bar here, so what's typed after
                    // it in this frame goes to the text.
                    // With the palette open, Escape is its (it closes);
                    // else it closes the bar or panel that has the keys.
                    if (e.key.pressed and e.key.key == .escape and !v.palette_open) {
                        if (v.find_bar.open and FindBar.owns(f, f.targets[ei])) {
                            v.find_bar.open = false;
                            f.focusAfter(click_id, ei);
                            continue;
                        }
                        if (v.project.open) {
                            v.project.close(v.editor.gpa);
                            f.focusAfter(click_id, ei);
                            continue;
                        }
                        if (v.find_bar.open) {
                            v.find_bar.open = false;
                            f.focusAfter(click_id, ei);
                            continue;
                        }
                    }
                    if (e.key.pressed) switch (v.keymap.press(e.key)) {
                        .action => |a| if (FindBar.passes(a)) {
                            if (try v.act(f, a, e.key, ei)) moved = true;
                        },
                        else => {},
                    };
                }
                continue;
            };
            switch (e) {
                .key => |k| {
                    v.trackMods(k);
                    if (k.pressed) switch (v.keymap.press(k)) {
                        .action => |a| {
                            took = true;
                            if (try v.act(f, a, k, ei)) moved = true;
                        },
                        .pending => took = true,
                        .none => {},
                    };
                },
                .text => |t| {
                    if (drop_text) continue;
                    try v.run(.{ .insert = .{ .text = t.slice() } });
                    moved = true;
                },
                .preedit => |p| if (!std.meta.eql(p, v.preedit)) {
                    v.preedit = p;
                    moved = true; // composing shows the caret
                },
                // Only text coming back answers the Ctrl+V: a paste event
                // for a read the selection changed under starts another.
                .paste => if (v.paste_wanted) if (try f.paste()) |text| {
                    v.paste_wanted = false;
                    try v.run(.{ .insert = .{ .text = text } });
                    moved = true;
                },
                .resize => |r| pointer_scale = r.scale,
                .keyboard_leave => {
                    v.mods = .{};
                    v.preedit = .{};
                    v.keymap.reset(); // a chord doesn't wait across focus changes
                },
                .pointer_button => |p| if (p.pressed and p.button == .left) {
                    press_mods = v.mods;
                    if (ei < f.targets.len and f.targets[ei] == click_id) {
                        // Into last frame's pixels, where the text was drawn.
                        const k = if (pointer_scale > 0) v.geometry.scale / pointer_scale else 1;
                        try v.press(f, .{ .x = p.x * k, .y = p.y * k }, press_mods);
                        moved = true;
                    }
                },
                else => {},
            }
        }

        // A find_next waiting on a search in the background selects its
        // match once it's in.
        const waiting = v.editor.find_pending != null;
        if (try v.editor.syncFind() and waiting and v.editor.find_pending == null) moved = true;

        // The find bar, before the text is measured: what it runs (replace
        // all) shows in this frame.
        if (v.find_bar.open) {
            const bar_rect: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = f.width, .h = v.find_bar.height(f) };
            if (try v.find_bar.build(f, bar_rect, v, click_id)) moved = true;
        }
        // Project search, below the text; a match chosen opens.
        if (v.project.open) {
            const ph = v.project.height(f);
            if (try v.project.build(f, .{ .x = 0, .y = f.height - ph, .w = f.width, .h = ph }, v)) |c| {
                if (try v.openMatch(c)) {
                    f.focus(click_id);
                    moved = true;
                }
            }
        }
        // The command palette, over everything (a popup layer); what it
        // runs shows in this frame.
        if (try v.buildPalette(f)) moved = true;

        if (v.document) |d| f.title = try d.title(try f.arena.alloc(u8, d.path.len + 32));

        // Until a big file's lines are counted, the count and line starts
        // are estimates; the counting thread wakes the loop when done
        // (Document.openCounted), and the next frame shows the numbers.
        const known = v.lines.known();
        const count = v.lines.count();
        const digits: f32 = @floatFromInt(std.fmt.count("{d}", .{count}));
        const gutter_w = if (v.options.line_numbers) @round((digits + 2) * digit) else 0;

        // A row: the gutter, then the text in the rest. The text scrolls
        // both ways inside its viewport; the gutter follows it vertically
        // only.
        // The find bar, when open, above both.
        var l: zui.layout.Layout = .init(f.arena);
        const window = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow });
        _ = try l.node(window, .{ .width = .grow, .height = .fixed(v.find_bar.height(f)) });
        const body = try l.node(window, .{ .width = .grow, .height = .grow });
        const gutter = try l.node(body, .{ .width = .fixed(gutter_w), .height = .grow });
        const text = try l.node(body, .{ .width = .grow, .height = .grow });
        _ = try l.node(window, .{ .width = .grow, .height = .fixed(v.project.height(f)) });
        l.solve(.{ .x = 0, .y = 0, .w = f.width, .h = f.height });
        const gutter_view = l.rect(gutter);
        const text_view = l.rect(text);
        // Room for the scrollbars after the last column and line.
        const bar = @round(10 * s);
        const content_h = @as(f64, @floatFromInt(count)) * line_h + 2 * pad + bar;
        // The gutter scrolls the text too, as in every editor.
        // The scroll offset is the text view's state, kept by zui.
        const text_id = f.id(@src(), 0);
        const scroll = try f.state(zui.Scroll, text_id);
        var bounds: zui.Scroll.Bounds = .{
            .hit = l.rect(window),
            .view = text_view,
            .content_w = @as(f64, @floatFromInt(v.widest + 2)) * digit + bar,
            .content_h = content_h,
            .step = 3 * line_h,
            .bar = bar,
        };
        try scroll.update(f, text_id, bounds);
        v.geometry = .{
            .text_x = @floatCast(text_view.x + digit - scroll.x),
            .line0_y = text_view.y + pad - scroll.y,
            .column_w = digit,
            .line_h = line_h,
            .scale = s,
        };

        // Clicks on the text, registered before the scrollbars (which stay
        // on top). A press places the caret (Shift: extends, Alt: adds a
        // cursor); holding it and moving selects.
        // Focusable, so a click on the text takes the keys back from the
        // find bar; Tab stays the text's (it indents).
        const click = try f.interact(click_id, text_view, .{ .click = true, .focus = true, .tab = true });
        // A press was taken with the events above; a held one drags.
        if (click.active and !click.pressed) {
            if (v.drag_from) |from| if (f.pointer) |p| {
                const place = try v.offsetAt(f, p);
                try v.run(.{ .select = .{ .tail = from, .head = place.at } });
                v.keepEdge(place);
                moved = true;
            };
        } else if (!click.active) v.drag_from = null;

        if (moved) {
            try v.reveal(f, scroll, &bounds, pad);
            v.geometry.text_x = @floatCast(text_view.x + digit - scroll.x);
            v.geometry.line0_y = text_view.y + pad - scroll.y;
        }

        try f.add(.{ .rect = .{ .rect = l.rect(body), .color = f.theme.colors.background } });
        if (v.options.line_numbers) try f.add(.{ .rect = .{ .rect = gutter_view, .color = f.theme.colors.surface } });

        // Only the visible lines: line i spans pad + i * line_h, scrolled.
        const range = lines.visible(scroll.y, text_view.h, pad, line_h, count);
        const sel = try v.editor.selectionsOf(Buffer.local);
        const b = &v.editor.buffer;
        // This frame's edits to the parser; its newest tree, if one is in.
        if (v.syntax) |sy| if (sy.background) |bg| sy.highlights.follow(bg, b);
        const caret = sel.caret(b, 0);

        // What it is, for tests, agents and (later) screen readers.
        try f.beginNode(.{ .role = .window, .label = "swala", .bounds = l.rect(window) });
        if (v.options.line_numbers) try f.describe(.{ .role = .group, .label = "line numbers", .bounds = gutter_view });
        var shown_buf: [96]u8 = undefined;
        const shown = if (range.end <= range.first)
            "no lines"
        else if (known)
            std.fmt.bufPrint(&shown_buf, "lines {d}-{d} of {d}; line {d}, column {d}", .{
                range.first + 1, range.end, count, b.text.lineOf(caret).? + 1, try v.caretColumn(f.arena, caret) + 1,
            }) catch unreachable
        else
            "counting lines";
        // The document holds its scrollbars (`scroll.bars` describes them).
        // Its state (hovered) is the text's click region's, on top of the
        // scroll region.
        try f.beginNode(.{ .id = click_id, .role = .document, .label = "text", .value = shown, .bounds = text_view });
        // Baseline and top of line 0, f64 (far above in a big file); row
        // positions are made from them in f64, then drawn as f32.
        const top = @round(text_view.y + pad + m.ascent - scroll.y);
        const line0 = @round(text_view.y + pad - scroll.y);
        const text_x = v.geometry.text_x;
        // Numbers only once known: an estimated line number is wrong.
        // Clipped to the gutter: a row scrolled half under the find bar.
        try f.add(.{ .push_clip = gutter_view });
        if (known and v.options.line_numbers) for (range.first..range.end) |i| {
            const baseline: f32 = @floatCast(top + @as(f64, @floatFromInt(i)) * line_h);
            var buf: [20]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "{d}", .{i + 1}) catch unreachable;
            const r = try f.textRun(v.faces, label, size, .ltr);
            try zui.run.draw(&f.list, f.arena, r, gutter_view.x + gutter_view.w - digit - r.width, baseline, f.theme.colors.text_muted);
        };
        try f.add(.pop_clip);
        try scroll.begin(f, text_view);
        // Each line is read to its end or up to the last visible column
        // (`Lines.text`), so short lines cost their length.
        const right = text_view.x + text_view.w;
        const visible_columns: usize = if (digit > 0) @intFromFloat(std.math.clamp(@ceil((right - text_x) / digit), 0, 1 << 24)) else 0;
        // Lines are read from a column at or before the view's left edge.
        const first_column: usize = if (digit > 0) @intFromFloat(std.math.clamp(@floor((text_view.x - text_x) / digit), 0, 1 << 24)) else 0;
        const caret_w = @max(1, @round(2 * s));
        var at: ?usize = if (range.end > range.first) v.lines.start(range.first) else null;
        // Matches of the find query, while its bar is open: the first
        // that may reach the first line drawn, then onward line by line.
        const matches: []const find.Span = if (v.find_bar.open) v.editor.finder.matches.items else &.{};
        var mi: usize = if (at) |a0| firstEndingAfter(matches, a0) else matches.len;
        const match_color = matchColor(f.theme.*);
        v.rows_first = range.first;
        v.rows_len = 0;
        v.rows_ops = b.log.items.len;
        for (range.first..range.end) |i| {
            const start = at orelse break;
            if (v.rows_len < max_rows) {
                v.rows[v.rows_len] = start;
                v.rows_len += 1;
            }
            const next = v.lines.next(start);
            const line_top: f32 = @floatCast(line0 + @as(f64, @floatFromInt(i)) * line_h);
            const baseline: f32 = @floatCast(top + @as(f64, @floatFromInt(i)) * line_h);
            const from_mark = v.walkTo(start, first_column, std.math.maxInt(usize), .view);
            const s0 = start + from_mark.at; // where `line` starts: column from_mark.col
            const line = try v.lines.text(f.arena, s0, visible_columns -| from_mark.col);
            v.widest = @max(v.widest, lines.columnsFrom(from_mark.col, line));
            // The part of each selection on this line; past its end, one
            // more column for the line break.
            // ponytail: every selection is checked for every visible line;
            // thousands of cursors want a search for the first visible one.
            const row_end = v.lines.rowEnd(next);
            const end = row_end.at;
            // Whether `text` read the whole line (up to a "\r\n" too).
            const whole = s0 + line.len == end or (s0 + line.len + 1 == end and b.text.byteAt(end - 1) == '\r');
            const part: Part = .{ .line = line, .whole = whole, .start = s0, .col = from_mark.col, .last = visible_columns };
            // A line with right-to-left text: laid out whole, if short.
            // Decided from the whole line: the part in view may have no
            // right-to-left text and still be reordered with some.
            const laid = if (end - start > max_laid + 1)
                null
            else if (s0 == start and whole and line.len <= max_laid)
                try layOutIfRtl(f, v.faces, line, size, digit) // all of it read already
            else
                try v.laidLine(f, start, size, digit);
            if (laid) |ll| v.widest = @max(v.widest, columnsOf(ll.run.width, digit));
            while (mi < matches.len and matches[mi].end <= start) mi += 1;
            // Only those in view: from the first reaching what was read,
            // up to the first past it (right of the view).
            var mj = if (laid == null) @max(mi, firstEndingAfter(matches, s0)) else mi;
            while (mj < matches.len and matches[mj].start <= end) : (mj += 1) {
                const from = matches[mj].start;
                const to = matches[mj].end;
                if (laid == null and from > s0 + line.len) break;
                if (laid) |ll| {
                    const a = @min(from -| start, ll.text.len);
                    const z = @min(to -| start, ll.text.len);
                    for (try zui.hit.selection(f.arena, &ll.run, ll.text, a, z)) |span| try f.add(.{ .rect = .{
                        .rect = .{ .x = text_x + span.x0, .y = line_top, .w = span.x1 - span.x0, .h = line_h },
                        .color = match_color,
                    } });
                    // A matched line break: a column after the line's end.
                    if (to > end and row_end.breaks) try f.add(.{ .rect = .{
                        .rect = .{ .x = text_x + ll.run.width, .y = line_top, .w = digit, .h = line_h },
                        .color = match_color,
                    } });
                    continue;
                }
                const c0 = if (from <= start) 0 else part.colOf(from);
                const c1 = if (to > end) part.colOf(end) + @intFromBool(row_end.breaks) else part.colOf(to);
                if (c1 <= c0) continue;
                try f.add(.{ .rect = .{
                    .rect = .{ .x = text_x + @as(f32, @floatFromInt(c0)) * digit, .y = line_top, .w = @as(f32, @floatFromInt(c1 - c0)) * digit, .h = line_h },
                    .color = match_color,
                } });
            }
            const selection_color = if (f.focused) f.theme.colors.selection else f.theme.colors.selection_unfocused;
            for (0..sel.list.items.len) |k| {
                const from, const to = sel.range(b, k);
                if (from == to or to < start or from > end) continue;
                if (laid) |ll| {
                    const a = @min(from -| start, ll.text.len);
                    const z = @min(to - start, ll.text.len);
                    for (try zui.hit.selection(f.arena, &ll.run, ll.text, a, z)) |span| try f.add(.{ .rect = .{
                        .rect = .{ .x = text_x + span.x0, .y = line_top, .w = span.x1 - span.x0, .h = line_h },
                        .color = selection_color,
                    } });
                    // The line break: a column after the line's end.
                    if (to > end and row_end.breaks) try f.add(.{ .rect = .{
                        .rect = .{ .x = text_x + ll.run.width, .y = line_top, .w = digit, .h = line_h },
                        .color = selection_color,
                    } });
                    continue;
                }
                const c0 = if (from <= start) 0 else part.colOf(from);
                const c1 = if (to > end) part.colOf(end) + @intFromBool(row_end.breaks) else part.colOf(to);
                if (c1 <= c0) continue; // both past the right edge
                try f.add(.{ .rect = .{
                    .rect = .{ .x = text_x + @as(f32, @floatFromInt(c0)) * digit, .y = line_top, .w = @as(f32, @floatFromInt(c1 - c0)) * digit, .h = line_h },
                    .color = selection_color,
                } });
            }
            // ponytail: lines laid out whole (right-to-left text) are drawn
            // plain; their glyphs' bytes are the line's, so drawColored
            // with the line's spans would do.
            if (laid) |ll|
                try zui.run.drawSpan(&f.list, f.arena, &ll.shown, text_x, baseline, f.theme.colors.text, text_view.x, right)
            else
                try v.drawLine(f, line, from_mark.col, text_x, baseline, size, digit, text_view.x, right, try v.colorsOf(f, s0, line.len));
            if (f.focused) for (0..sel.list.items.len) |k| {
                const head = sel.caret(b, k);
                // A caret where a cut row ends is drawn on the next row.
                if (head < start or head > end or (head == end and !row_end.breaks and next != null)) continue;
                const caret_x = if (laid) |ll|
                    text_x + zui.hit.caretAt(&ll.run, ll.text, v.placeOf(head, start, ll.text.len))
                else x: {
                    // Left of what was read: left of the view, not drawn.
                    if (head < part.start and part.col > 0) continue;
                    break :x text_x + @as(f32, @floatFromInt(part.colOf(head))) * digit;
                };
                const at_caret: zui.DrawList.Rect = .{ .x = @round(caret_x), .y = line_top, .w = caret_w, .h = line_h };
                if (k == 0) {
                    // Input methods open their candidates by the first caret.
                    // Unless a find field has the keys (and put its caret).
                    if (f.text_area == null) f.text_area = .{ .x = at_caret.x, .y = at_caret.y, .w = at_caret.w, .h = at_caret.h };
                    if (v.preedit.len > 0) {
                        try v.drawPreedit(f, at_caret, baseline, size, caret_w);
                        continue;
                    }
                }
                try f.add(.{ .rect = .{ .rect = at_caret, .color = f.theme.colors.caret } });
            };
            at = next;
        }
        // The first caret scrolled out of view still takes text: input
        // methods stay on, their window at the view's top.
        if (f.focused and f.text_area == null) f.text_area = .{ .x = text_view.x, .y = text_view.y, .w = caret_w, .h = line_h };
        try scroll.end(f);
        try scroll.bars(f, text_id, bounds, f.theme.scrollbar());
        // Where the matches are in the whole text: ticks on the right edge.
        // ponytail: placed by byte, not by line (lines may still be being
        // counted); right for text with lines of even length.
        // One tick per row of ticks holding a match: a binary search each,
        // however many matches there are.
        if (matches.len > 0 and b.len() > 0) {
            const tick_h = @max(1, @round(2 * s));
            const rows: usize = @intFromFloat(@max(1, @floor(text_view.h / tick_h)));
            const len: f64 = @floatFromInt(b.len());
            for (0..rows) |row| {
                const r: f64 = @floatFromInt(row);
                const from: usize = @intFromFloat(@floor(r / @as(f64, @floatFromInt(rows)) * len));
                const to: usize = @intFromFloat(@floor((r + 1) / @as(f64, @floatFromInt(rows)) * len));
                if (!v.editor.finder.anyStartingIn(from, to)) continue;
                try f.add(.{ .rect = .{ .rect = .{ .x = text_view.x + text_view.w - bar, .y = text_view.y + @as(f32, @floatCast(r)) * tick_h, .w = bar, .h = tick_h }, .color = f.theme.colors.accent } });
            }
        }
        f.endNode(); // document
        f.endNode(); // window
    }

    /// Draws the text an input method is composing at `caret`, over the
    /// text after it, underlined, with its own caret.
    // ponytail: drawn over the line, not pushing the rest of it aside.
    fn drawPreedit(v: *const View, f: *zui.Ui.Frame, caret: zui.DrawList.Rect, baseline: f32, size: f32, caret_w: f32) !void {
        const text = v.preedit.slice();
        const r = try f.textRun(v.faces, text, size, .ltr);
        const w = @ceil(r.width);
        const thick = @max(1, @round(caret_w / 2));
        try f.add(.{ .rect = .{ .rect = .{ .x = caret.x, .y = caret.y, .w = w, .h = caret.h }, .color = f.theme.colors.background } });
        try zui.run.draw(&f.list, f.arena, r, caret.x, baseline, f.theme.colors.text);
        try f.add(.{ .rect = .{ .rect = .{ .x = caret.x, .y = caret.y + caret.h - thick, .w = w, .h = thick }, .color = f.theme.colors.accent } });
        if (v.preedit.cursor) |c| {
            const x = caret.x + zui.hit.caretX(r, text, c);
            try f.add(.{ .rect = .{ .rect = .{ .x = @round(x), .y = caret.y, .w = caret_w, .h = caret.h }, .color = f.theme.colors.caret } });
        }
    }

    /// Uses `o` from the next frame.
    pub fn setOptions(v: *View, o: config.Options) error{OutOfMemory}!void {
        const tab_changed = o.tab_width != lines.tabWidth();
        v.options = o;
        lines.setTabWidth(o.tab_width);
        // Columns of tabbed lines moved: measure again (as `init`).
        const text = &v.editor.buffer.text;
        if (!tab_changed) return;
        // Columns remembered with the old width.
        v.caret_column = null;
        v.marks_len = 0;
        v.marks_next = 0;
        if (text.len() <= measured) v.widest = try lines.widest(v.editor.gpa, text);
    }

    /// Runs `cmd` as the local user. An undo or redo over text someone
    /// else changed since is dropped (and logged).
    /// `run`, for callers outside the view (the command registry).
    /// Opens a project search match: in this file, or through
    /// `open_file`; selects it. False when it couldn't be opened.
    fn openMatch(v: *View, c: ProjectPanel.Choice) !bool {
        const root = v.project.root;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = if (std.mem.eql(u8, root, ".")) c.path else std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, c.path }) catch return false;
        const d = v.document;
        const here = if (v.files) |fs|
            (if (fs.find(path)) |o| d == &o.doc else false)
        else if (d) |doc|
            (if (@import("project_panel.zig").relative(root, doc.path)) |rel| std.mem.eql(u8, rel, c.path) else false)
        else
            false;
        if (!here) {
            const o = v.open_file orelse return false;
            if (!o.call(o.ctx, path)) return false;
        }
        try v.runLocal(.{ .select = .{ .tail = c.start, .head = c.end } });
        return true;
    }

    pub fn runLocal(v: *View, cmd: Editor.Command) Editor.Error!void {
        return v.run(cmd);
    }

    fn run(v: *View, cmd: Editor.Command) Editor.Error!void {
        v.trailing = null;
        v.editor.run(Buffer.local, cmd) catch |err| switch (err) {
            error.Conflict => log.info("{t}: someone else changed that text since; skipped", .{cmd}),
            else => |e| return e,
        };
    }

    /// Saves the document, if any. A failure is logged and leaves the
    /// text modified (the title says so).
    // ponytail: errors go to the log until swala has a status bar.
    /// Puts the selected text on the clipboard; with `cut`, deletes it
    /// (carets stay as they are). Nothing selected copies nothing.
    // ponytail: no selection copies nothing; editors often copy the line
    // then. Pasting puts all of the text at every cursor, not one line
    // per cursor.
    fn copy(v: *View, f: *zui.Ui.Frame, cut: bool) !void {
        const text = try v.editor.selectedText(Editor.Buffer.local, f.arena);
        if (text.len == 0) return;
        // A cut keeps the text unless other apps can paste it: copied
        // only within the window (before any input), it would be lost
        // to them.
        if (try f.copy(text) == .published and cut) try v.run(.{ .insert = .{ .text = "" } });
    }

    fn save(v: *View) void {
        _ = v.saveNow();
    }

    /// Saves the document, if any; false (and logged) when that failed.
    pub fn saveNow(v: *View) bool {
        const d = v.document orelse return true;
        d.save() catch |err| {
            switch (err) {
                error.ChangedOnDisk => log.warn("{s} changed on disk since it was opened; not saved", .{d.path}),
                else => log.err("saving {s}: {t}", .{ d.path, err }),
            }
            return false;
        };
        return true;
    }

    fn trackMods(v: *View, k: zui.Event.Key) void {
        v.mods = k.mods;
        switch (k.key) {
            .shift_left, .shift_right => v.mods.shift = k.pressed,
            .control_left, .control_right => v.mods.ctrl = k.pressed,
            .alt_left, .alt_right => v.mods.alt = k.pressed,
            else => {},
        }
    }

    /// A press on the text at `p`: places the caret (Shift: extends, Alt:
    /// adds a cursor) and starts a drag.
    fn press(v: *View, f: *zui.Ui.Frame, p: zui.Event.Point, mods: zui.Mods) !void {
        const place = try v.offsetAt(f, p);
        const at = place.at;
        const sel = try v.editor.selectionsOf(Buffer.local);
        if (mods.alt) {
            try v.run(.{ .add_cursor_at = .{ .at = at } });
            v.keepEdge(place);
            v.drag_from = null;
        } else {
            const tail = if (mods.shift) v.editor.buffer.offset(sel.list.items[0].tail) else at;
            try v.run(.{ .select = .{ .tail = tail, .head = at } });
            v.keepEdge(place);
            v.drag_from = tail;
        }
    }

    /// Shows the first caret, just put at `place`, on the edge `place`
    /// says.
    fn keepEdge(v: *View, place: zui.hit.Place) void {
        if (place.trailing) v.trailing = .{ .at = place.at, .ops = v.editor.buffer.log.items.len };
    }

    /// The place nearest pixel `p` (by last frame's geometry): a byte
    /// offset, and on a line with right-to-left text the edge it shows on.
    fn offsetAt(v: *View, f: *zui.Ui.Frame, p: zui.Event.Point) !zui.hit.Place {
        const g = v.geometry;
        if (!(g.line_h > 0) or !(g.column_w > 0)) return .{ .at = 0 };
        const count: f64 = @floatFromInt(v.lines.count());
        const line: usize = @intFromFloat(std.math.clamp(@floor((@as(f64, p.y) - g.line0_y) / g.line_h), 0, count - 1));
        const col: usize = @intFromFloat(std.math.clamp(@round((@as(f64, p.x) - g.text_x) / g.column_w), 0, 1 << 24));
        // Rows drawn last frame, moved through edits made since (earlier
        // this frame); text typed at a row's start is on that row, after
        // any line break in it.
        const start = if (line >= v.rows_first and line - v.rows_first < v.rows_len)
            v.editor.buffer.followLineStart(v.rows[line - v.rows_first], v.rows_ops)
        else
            v.lines.start(line);
        if (try v.laidLine(f, start, font_size * g.scale, g.column_w)) |laid| {
            const place = zui.hit.hit(&laid.run, laid.text, @floatCast(@as(f64, p.x) - g.text_x));
            return .{ .at = start + place.at, .trailing = place.trailing };
        }
        // From the last boundary a column before: the click may be nearer
        // the next cluster's start.
        const m = v.walkTo(start, col -| 1, std.math.maxInt(usize), .point);
        // Cluster by cluster from there (not `Lines.text`, whose byte
        // budget can cut a cluster): before the one whose middle is past
        // `col`.
        const b = &v.editor.buffer;
        var c: lines.Clusters = .init(&b.text, start + m.at, b.len());
        var n = m.col;
        var at = start + m.at;
        while (c.next()) |cluster| {
            if (cluster[0] == '\n' or std.mem.eql(u8, cluster, "\r\n")) break;
            const next = lines.advance(n, cluster);
            if (2 * col <= n + next) break;
            n = next;
            at = c.pos;
        }
        return .{ .at = at };
    }

    /// The mark of the line starting at `start` usable to reach column
    /// `col` or byte `at` (in from the start), or the line's start.
    fn markFor(v: *View, start: usize, col: usize, at: usize) Mark {
        const ops = v.editor.buffer.log.items.len;
        if (ops != v.marks_ops) {
            v.marks_len = 0;
            v.marks_next = 0;
            v.marks_ops = ops;
        }
        var best: Mark = .{ .start = start, .col = 0, .at = 0 };
        for (v.marks[0..v.marks_len]) |m| {
            if (m.start == start and m.col <= col and m.at <= at and m.at > best.at) best = m;
        }
        return best;
    }

    fn remember(v: *View, m: Mark) void {
        if (m.at < mark_after) return;
        for (v.marks[0..v.marks_len]) |*k| if (k.start == m.start and k.kind == m.kind) {
            k.* = m;
            return;
        };
        if (v.marks_len < max_marks) {
            v.marks[v.marks_len] = m;
            v.marks_len += 1;
        } else {
            v.marks[v.marks_next] = m;
            v.marks_next = (v.marks_next + 1) % max_marks;
        }
    }

    /// The last cluster boundary on the line starting at `start` at or
    /// before column `col`, or before byte `start + at`, whichever comes
    /// first; walked from a mark near it, nothing copied.
    // ponytail: the first walk to a place far into a gigabyte line reads
    // up to it (seconds); later frames start from the mark it leaves.
    // Columns in pixels are f32, exact to 16M; past that the view can't
    // reach (#207).
    fn walkTo(v: *View, start: usize, col: usize, at: usize, kind: Kind) Mark {
        const b = &v.editor.buffer;
        var m = v.markFor(start, col, at);
        m.kind = kind;
        var c: lines.Clusters = .init(&b.text, start + m.at, start +| at);
        while (true) {
            const before = c.pos;
            const g = c.next() orelse break;
            if (g[0] == '\n' or std.mem.eql(u8, g, "\r\n")) break;
            const n = lines.advance(m.col, g);
            if (n > col) break;
            v.walked += c.pos - before;
            m.col = n;
            m.at = c.pos - start;
        }
        v.remember(m);
        return m;
    }

    /// `columnOf(at)` for the first caret, cached.
    fn caretColumn(v: *View, arena: std.mem.Allocator, at: usize) !usize {
        const ops = v.editor.buffer.log.items.len;
        if (v.caret_column) |c| if (c.at == at and c.ops == ops) return c.column;
        const column = try v.columnOf(arena, at);
        v.caret_column = .{ .at = at, .ops = ops, .column = column };
        return column;
    }

    /// The column offset `at` is at on its line (walked from a mark).
    fn columnOf(v: *View, arena: std.mem.Allocator, at: usize) !usize {
        _ = arena;
        const start = v.editor.buffer.text.lineStartAt(at);
        return v.walkTo(start, std.math.maxInt(usize), at - start, .point).col;
    }

    /// Scrolls so the first caret shows, with a column and the scrollbar's
    /// room to spare; widens the content when the caret is past it.
    fn reveal(v: *View, f: *zui.Ui.Frame, scroll: *zui.Scroll, bounds: *zui.Scroll.Bounds, pad: f32) !void {
        const b = &v.editor.buffer;
        const caret = (try v.editor.selectionsOf(Buffer.local)).caret(b, 0);
        const g = v.geometry;
        // The caret's x in columns: on a line with right-to-left text,
        // where it is drawn.
        var col = try v.columnOf(f.arena, caret);
        const start = b.text.lineStartAt(caret);
        if (try v.laidLine(f, start, font_size * g.scale, g.column_w)) |laid| {
            const x = zui.hit.caretAt(&laid.run, laid.text, v.placeOf(caret, start, laid.text.len));
            col = @intFromFloat(std.math.clamp(@floor(x / g.column_w), 0, 1 << 24));
            v.widest = @max(v.widest, columnsOf(laid.run.width, g.column_w));
        }
        v.widest = @max(v.widest, col);
        bounds.content_w = @max(bounds.content_w, @as(f64, @floatFromInt(v.widest + 2)) * g.column_w + bounds.bar);
        const view = bounds.view;
        // ponytail: vertically only once lines are counted (the caret's
        // line number is needed).
        if (b.text.lineOf(caret)) |line| {
            const y = pad + @as(f64, @floatFromInt(line)) * g.line_h;
            if (y < scroll.y) scroll.y = y - pad;
            if (y + g.line_h > scroll.y + view.h - bounds.bar) scroll.y = y + g.line_h + pad + bounds.bar - view.h;
        }
        const x = @as(f64, @floatFromInt(col + 1)) * g.column_w;
        if (x < scroll.x + g.column_w) scroll.x = x - g.column_w;
        if (x + g.column_w > scroll.x + view.w - bounds.bar) scroll.x = x + g.column_w + bounds.bar - view.w;
        scroll.x = std.math.clamp(scroll.x, 0, @max(0, bounds.content_w - view.w));
        scroll.y = std.math.clamp(scroll.y, 0, @max(0, bounds.content_h - view.h));
    }

    /// The place of a caret at `at` on the line starting at `start`
    /// (`len` bytes long): on the edge a click put it, if it is still
    /// there.
    fn placeOf(v: *const View, at: usize, start: usize, len: usize) zui.hit.Place {
        const t = v.trailing;
        const kept = t != null and t.?.at == at and t.?.ops == v.editor.buffer.log.items.len;
        return .{ .at = @min(at - start, len), .trailing = kept };
    }

    /// The line starting at `start` laid out whole (`Laid`), if it is a
    /// line (not a row the read budget cut), has right-to-left text, and
    /// is at most `max_laid` bytes long; null otherwise.
    fn laidLine(v: *const View, f: *zui.Ui.Frame, start: usize, size: f32, column_w: f32) !?Laid {
        const t = &v.editor.buffer.text;
        if (start > 0 and t.byteAt(start - 1) != '\n') return null;
        // Its end, reading no further than a line can be laid out.
        const limit = start +| (max_laid + 2);
        const end = if (t.nextLineStartBefore(start, limit)) |n| n - 1 else if (limit >= t.len()) t.len() else return null;
        var text = try t.dupe(f.arena, start, end);
        // A '\r' before the '\n' ends the line with it (as `Lines.text`
        // reads it); a lone one ending the file is text.
        if (end < t.len() and text.len > 0 and text[text.len - 1] == '\r') text.len -= 1;
        if (text.len > max_laid) return null;
        return try layOutIfRtl(f, v.faces, text, size, column_w);
    }

    /// Draws `line`, which starts at column `col0` of a line whose
    /// column 0 is at `x`. Lines with right-to-left text are drawn from
    /// their `Laid` instead, short enough ones (`max_laid`).
    /// The highlights of `len` bytes from offset `at`, as colors over
    /// those bytes (0 at `at`); none without syntax.
    fn colorsOf(v: *View, f: *zui.Ui.Frame, at: usize, len: usize) ![]const zui.run.Colored {
        const sy = v.syntax orelse return &.{};
        const spans = try sy.highlights.line(f.arena, &v.editor.buffer, at, at + len);
        var out: std.ArrayList(zui.run.Colored) = .empty;
        for (spans) |span| {
            const c = (sy.highlights.set.theme.style(span.style) orelse continue).color;
            try out.append(f.arena, .{ .start = @intCast(span.start - at), .end = @intCast(span.end - at), .color = c });
        }
        return out.items;
    }

    /// `colored` (over `line`'s bytes) for the bytes `from..from+len` of
    /// it, moved to start at 0.
    fn colorsIn(arena: std.mem.Allocator, colored: []const zui.run.Colored, from: usize, len: usize) ![]const zui.run.Colored {
        if (colored.len == 0) return &.{};
        var out: std.ArrayList(zui.run.Colored) = .empty;
        for (colored) |c| {
            const s = @max(c.start, from);
            const e = @min(c.end, from + len);
            if (s < e) try out.append(arena, .{ .start = @intCast(s - from), .end = @intCast(e - from), .color = c.color });
        }
        return out.items;
    }

    fn drawLine(v: *const View, f: *zui.Ui.Frame, line: []const u8, col0: usize, x: f32, baseline: f32, size: f32, column_w: f32, left: f32, right: f32, colored: []const zui.run.Colored) !void {
        if (!(column_w > 0)) return; // a font without digit widths: nothing to place
        const most: f64 = @floatFromInt(col0 + line.len * lines.tabWidth() + 1);
        const first: usize = @intFromFloat(std.math.clamp(@floor((@as(f64, left) - x) / column_w), 0, most));
        const last: usize = @intFromFloat(std.math.clamp(@ceil((@as(f64, right) - x) / column_w), 0, most));
        // Segments between tabs start at whole columns (tab stops), never
        // at pixels: a fractional `x` (touchpad scrolling) could otherwise
        // make a tab 0 wide. Only ASCII segments are cut to the visible
        // columns, where a column is exactly one glyph. Other segments
        // (combining marks, wide CJK, malformed bytes) are shaped whole,
        // since their glyphs and columns differ, and drawn only where
        // their glyphs reach into the view.
        var column: usize = col0;
        var rest = line;
        var seg_at: usize = 0; // where `rest` starts in `line`
        while (column <= last) {
            const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse rest.len;
            const seg = rest[0..tab];
            const width = if (isAscii(seg)) seg.len else lines.columns(seg);
            if (isAscii(seg)) {
                const from = @min(seg.len, first -| column);
                const to = @min(seg.len, (last + 1) -| column);
                if (from < to) {
                    const pen = x + @as(f32, @floatFromInt(column + from)) * column_w;
                    const colors = try colorsIn(f.arena, colored, seg_at + from, to - from);
                    try zui.run.drawColored(&f.list, f.arena, try f.textRun(v.faces, seg[from..to], size, .ltr), pen, baseline, f.theme.colors.text, colors, -std.math.inf(f32), std.math.inf(f32));
                }
            } else {
                const pen = x + @as(f32, @floatFromInt(column)) * column_w;
                const colors = try colorsIn(f.arena, colored, seg_at, seg.len);
                try zui.run.drawColored(&f.list, f.arena, try f.textRun(v.faces, seg, size, .ltr), pen, baseline, f.theme.colors.text, colors, left, right);
            }
            if (tab == rest.len) break;
            column = ((column + width) / lines.tabWidth() + 1) * lines.tabWidth();
            rest = rest[tab + 1 ..];
            seg_at += tab + 1;
        }
    }
};

/// The part of a line read for drawing: `line`, from offset `start`
/// (column `col`), maybe cut short (`whole` false) past column `last`.
const Part = struct {
    line: []const u8,
    whole: bool,
    start: usize,
    col: usize,
    last: usize,

    /// The column of offset `off` on the line: before what was read is
    /// left of the view (its first column), past it right of the view,
    /// and every column past the right edge is the one just past it.
    fn colOf(p: Part, off: usize) usize {
        if (off <= p.start) return p.col;
        const in = off - p.start;
        const col = if (in <= p.line.len)
            lines.columnsFrom(p.col, p.line[0..in])
        else if (p.whole) lines.columnsFrom(p.col, p.line) else p.last + 1;
        return @min(col, p.last + 1);
    }
};

/// A line with right-to-left text, laid out whole: one run, its bidi
/// levels resolved over the line (UAX #9 resolves a paragraph at a time;
/// a tab doesn't end one), x in pixels from the line's column 0. Its
/// carets, selections and clicks come from hit.zig.
const Laid = struct {
    /// The line, without its ending.
    text: []const u8,
    /// Its glyphs, tabs too: each tab's advance reaches the next tab stop.
    run: zui.run.Run,
    /// `run` without the tabs' glyphs: what is drawn.
    shown: zui.run.Run,
};

/// Lays `text`, a line with right-to-left text, out as `Laid`, in
/// `f.arena`. Tabs are segment separators: bidi puts them at the
/// paragraph's level (rule L1), so on a left-to-right line each tab
/// segment stays in place, its glyphs together. Each segment is moved
/// to start at its tab stop column, as on other lines.
fn layOut(f: *zui.Ui.Frame, faces: []const zui.text.Face, text: []const u8, size: f32, column_w: f32) error{OutOfMemory}!Laid {
    const r = try f.textRun(faces, text, size, .ltr);
    const glyphs = try f.arena.dupe(zui.run.Glyph, r.glyphs);
    const tabs = std.mem.count(u8, text, "\t");
    // Segment k (after k tabs): its column, and its left edge in the run.
    const stop = try f.arena.alloc(f32, tabs + 1);
    const left = try f.arena.alloc(f32, tabs + 1);
    const tab_at = try f.arena.alloc(usize, tabs);
    const tab_x = try f.arena.alloc(f32, tabs); // each tab's glyph, in the run
    var column: usize = 0;
    var seg_start: usize = 0;
    var k: usize = 0;
    for (text, 0..) |c, i| if (c == '\t') {
        stop[k] = @as(f32, @floatFromInt(column)) * column_w;
        tab_at[k] = i;
        column = ((column + lines.columns(text[seg_start..i])) / lines.tabWidth() + 1) * lines.tabWidth();
        seg_start = i + 1;
        k += 1;
    };
    stop[k] = @as(f32, @floatFromInt(column)) * column_w;
    @memset(left, std.math.inf(f32));
    @memset(tab_x, -std.math.inf(f32));
    // Glyphs are in byte order: a glyph's segment is the tabs before it.
    // A tab's glyph is its segment's last, on the right.
    k = 0;
    for (glyphs) |g| {
        while (k < tabs and g.byte > tab_at[k]) k += 1;
        left[k] = @min(left[k], g.x);
        if (text[g.byte] == '\t') tab_x[k] = g.x;
    }
    // Where each segment starts: at its tab stop, or after the tab
    // ending the one before if that reaches further (glyphs from a
    // proportional fallback font wider than their columns).
    const pos = try f.arena.alloc(f32, tabs + 1);
    pos[0] = 0;
    for (1..tabs + 1) |j| {
        const tab_end = tab_x[j - 1] - left[j - 1] + pos[j - 1];
        pos[j] = @max(stop[j], tab_end);
    }
    k = 0;
    var shown: std.ArrayList(zui.run.Glyph) = .empty;
    var width: f32 = 0;
    for (glyphs) |*g| {
        while (k < tabs and g.byte > tab_at[k]) k += 1;
        g.x += pos[k] - left[k];
        if (text[g.byte] == '\t') {
            g.advance = @max(0, pos[k + 1] - g.x);
        } else try shown.append(f.arena, g.*);
        width = @max(width, g.x + g.advance);
    }
    return .{
        .text = text,
        .run = .{ .glyphs = glyphs, .width = width, .size = r.size, .len = r.len, .rtl = r.rtl },
        .shown = .{ .glyphs = shown.items, .width = width, .size = r.size, .len = r.len, .rtl = r.rtl },
    };
}

/// `layOut`, if `text` has right-to-left text; null otherwise.
fn layOutIfRtl(f: *zui.Ui.Frame, faces: []const zui.text.Face, text: []const u8, size: f32, column_w: f32) error{OutOfMemory}!?Laid {
    return if (hasRtl(text)) try layOut(f, faces, text, size, column_w) else null;
}

/// Columns `w` pixels take, rounded up.
/// What a find match is drawn in: the accent, a third of the way over
/// the background (opaque, so the text over it keeps its contrast).
pub fn matchColor(t: zui.Theme) zui.Color {
    const bg = t.colors.background;
    const ac = t.colors.accent;
    const mix = struct {
        fn of(x: u8, y: u8) u8 {
            return @intCast((@as(u16, x) * 2 + @as(u16, y)) / 3);
        }
    }.of;
    return .{ .r = mix(bg.r, ac.r), .g = mix(bg.g, ac.g), .b = mix(bg.b, ac.b) };
}

/// The first of `matches` (sorted) ending after `pos`.
fn firstEndingAfter(matches: []const find.Span, pos: usize) usize {
    var lo: usize = 0;
    var hi = matches.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (matches[mid].end <= pos) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn columnsOf(w: f32, column_w: f32) usize {
    return @intFromFloat(std.math.clamp(@ceil(w / column_w), 0, 1 << 24));
}

/// Whether `text` has anything bidi lays out right to left: what makes
/// `zui.run.shape` reorder.
fn hasRtl(text: []const u8) bool {
    if (isAscii(text)) return false;
    var i: usize = 0;
    while (i < text.len) {
        const d = zui.utf8.decode(text[i..]);
        i += d.len;
        switch (zui.bidi.classOf(d.cp)) {
            .r, .al, .an, .rle, .rlo, .rli, .fsi => return true,
            else => {},
        }
    }
    return false;
}

fn isAscii(text: []const u8) bool {
    for (text) |c| if (c >= 0x80) return false;
    return true;
}

test "tabs stop at whole columns, whatever the fractional start" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(std.testing.allocator, "");
    defer editor.deinit();
    var view = try View.init(std.testing.allocator, &faces, &editor);
    defer view.deinit();
    const digit = zui.text.width(&faces, "0", 14);
    // Sweep many fractional starts: float tab stops misplace a tab only
    // at a few of them (#48 review: 23 in 20 000).
    var x: f32 = 31.3;
    while (x < 31.3 + 20_000 * 0.0137) : (x += 0.0137) {
        var f = try ui.begin(800, 100, 1);
        try view.drawLine(&f, "abcd\tz", 0, x, 20, 14, digit, 0, 800, &.{});
        const glyphs = f.list.commands.items;
        try std.testing.expectEqual(5, glyphs.len);
        // z sits at column 8: a full tab after "abcd", never 0 wide.
        try std.testing.expectApproxEqAbs(x + 8 * digit, glyphs[4].glyph.x, 0.001);
    }
}

test "only the visible columns of a long line are drawn" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(std.testing.allocator, "");
    defer editor.deinit();
    var view = try View.init(std.testing.allocator, &faces, &editor);
    defer view.deinit();
    const digit = zui.text.width(&faces, "0", 14);
    var line: [10_000]u8 = undefined;
    for (&line, 0..) |*c, i| c.* = '0' + @as(u8, @intCast(i % 10));
    // Scrolled 5000 columns right; the viewport spans x 100..300.
    const x = 100 - 5000 * digit;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, &line, 0, x, 20, 14, digit, 100, 300, &.{});
    const glyphs = f.list.commands.items;
    const visible_columns: usize = @intFromFloat(@ceil(200 / digit));
    try std.testing.expect(glyphs.len >= visible_columns and glyphs.len <= visible_columns + 2);
    try std.testing.expectApproxEqAbs(x + 5000 * digit, glyphs[0].glyph.x, 0.001);
}

fn testView(ui: *zui.Ui, font: *const zui.Font, faces: *[1]zui.text.Face) !View {
    faces.* = .{.{ .font = font, .id = try ui.glyphs.addFont(font.*) }};
    // Only drawLine is used: no editor, no lines.
    return .{ .faces = faces, .editor = undefined, .lines = undefined, .keymap = undefined, .widest = 0 };
}

/// x of every glyph drawLine emits.
fn glyphXs(f: *const zui.Ui.Frame, out: []f32) []f32 {
    var n: usize = 0;
    for (f.list.commands.items) |c| {
        out[n] = c.glyph.x;
        n += 1;
    }
    return out[0..n];
}

test "non-ASCII segments are drawn whole: combining marks aren't columns" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    const e = "e\u{301}"; // e + combining acute: 2 code points, 1 wide
    const line = e ++ e ++ e ++ e ++ e ++ e ++ e ++ e ++ e ++ e; // 10 wide, 20 code points
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, 0, 0, 20, 14, digit, 0, 10.5 * digit, &.{});
    try std.testing.expectEqual(20, f.list.commands.items.len);
}

test "a long non-ASCII line draws only what the view shows" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    var buf: [10_000]u8 = undefined; // é ×5000: one column, two bytes each
    for (0..5000) |i| buf[2 * i ..][0..2].* = "\u{e9}".*;
    const line: []const u8 = &buf;
    // Scrolled 2000 columns right; the viewport spans x 100..300.
    const x = 100 - 2000 * digit;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, 0, x, 20, 14, digit, 100, 300, &.{});
    const visible_columns: usize = @intFromFloat(@ceil(200 / digit));
    const glyphs = f.list.commands.items;
    try std.testing.expect(glyphs.len >= visible_columns and glyphs.len <= visible_columns + 2);
    try std.testing.expect(glyphs[0].glyph.x + digit > 100);
    try std.testing.expect(glyphs[glyphs.len - 1].glyph.x < 300);
}

test "the last visible letter keeps its combining mark" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    // The right edge cuts the second e, then falls on its end: its accent
    // (zero advance, pen at the e's end) is drawn either way.
    for ([_]f32{ 1.5, 2 }) |cols| {
        var f = try ui.begin(800, 100, 1);
        try view.drawLine(&f, "e\u{301}e\u{301}e\u{301}", 0, 0, 20, 14, digit, 0, cols * digit, &.{});
        try std.testing.expectEqual(4, f.list.commands.items.len);
    }
}

test "scrolling sideways moves text, never reflows it" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    // ASCII cut inside a segment before a tab; malformed bytes and a
    // combining mark in another segment.
    const line = "abcdefgh\tz\x80\x80e\u{301}\tend";
    var all: [64]f32 = undefined;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, 0, 0, 20, 14, digit, 0, 800, &.{});
    const unscrolled = glyphXs(&f, &all);
    var some: [64]f32 = undefined;
    var g = try ui.begin(800, 100, 1);
    try view.drawLine(&g, line, 0, 0, 20, 14, digit, 6.5 * digit, 800, &.{}); // inside column 6
    const scrolled = glyphXs(&g, &some);
    // Every glyph still drawn sits where it did unscrolled.
    try std.testing.expectEqual(unscrolled.len - 6, scrolled.len); // "abcdef" cut
    for (scrolled, unscrolled[6..]) |a, b| try std.testing.expectApproxEqAbs(b, a, 0.001);
}

test "a font without a digit width draws nothing and doesn't crash" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, "abc", 0, -50, 20, 14, 0, 0, 800, &.{});
    try std.testing.expectEqual(0, f.list.commands.items.len);
}

test "swala runs headless: draws a file, and a scroll moves it" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    // A full first line, then many empty ones to scroll through.
    const newlines: [200]u8 = @splat('\n');
    var editor = try Editor.init(gpa, "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMM" ++ newlines);
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    const bg = zui.Bitmap.pack(zui.Theme.dark.colors.background);
    const gutter = zui.Bitmap.pack(zui.Theme.dark.colors.surface);
    try std.testing.expectEqual(gutter, w.bitmap().get(1, 60));
    try std.testing.expect(inkInTopRows(w.bitmap(), bg));

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 500 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expect(!inkInTopRows(w.bitmap(), bg));
}

/// A command as JSON (`{"name": {arguments}}`) through the registry.
fn runJsonForTest(v: *View, json: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{});
    _ = try @import("commands.zig").run(v, arena.allocator(), Buffer.local, value.object.keys()[0], value.object.values()[0]);
}

test "set_option changes the view: no line numbers hides the gutter, the tab width moves tab stops" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(gpa, "\tx\n");
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    defer lines.setTabWidth(4);
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"line_numbers\", \"value\": false}}");
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 2}}");
    try std.testing.expectEqual(2, lines.tabWidth());
    // The scroll range follows a wider tab.
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 16}}");
    try std.testing.expectEqual(17, view.widest);
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 2}}");
    try std.testing.expectError(error.BadArguments, runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 99}}"));
    try std.testing.expectError(error.BadArguments, runJsonForTest(&view, "{\"set_option\": {\"name\": \"nope\", \"value\": 1}}"));
    try std.testing.expectError(error.BadArguments, runJsonForTest(&view, "{\"set_option\": {}}"));
    // Editor commands go on to the editor.
    try runJsonForTest(&view, "{\"insert\": {\"text\": \"a\"}}");
    try std.testing.expectEqual(2, view.options.tab_width);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);
    const bg = zui.Bitmap.pack(zui.Theme.dark.colors.background);
    try std.testing.expectEqual(bg, w.bitmap().get(1, 60)); // no gutter
}

test "a key bound to set_option in keymap.json changes the option" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    defer lines.setTabWidth(4);
    try std.testing.expectEqual(0, try view.keymap.apply("{ \"ctrl+l\": { \"set_option\": { \"name\": \"line_numbers\", \"value\": false } } }", "keymap.json"));
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    w.inject(.{ .key = .{ .key = .l, .code = 38, .mods = .{ .ctrl = true }, .pressed = true } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expect(!view.options.line_numbers);
    try std.testing.expectEqual(1, editor.buffer.text.len()); // nothing typed
}

test "swala draws in the Ui's theme: light shows light" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.theme = .light;
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(gpa, "light");
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);
    const c = zui.Theme.light.colors;
    try std.testing.expectEqual(zui.Bitmap.pack(c.surface), w.bitmap().get(1, 60)); // the gutter
    try std.testing.expectEqual(zui.Bitmap.pack(c.background), w.bitmap().get(250, 100));
}

/// Whether anything but the background shows in the text area's top
/// 20 rows (the first line's glyphs), right of the gutter.
fn inkInTopRows(b: zui.Bitmap, bg: u32) bool {
    var y: i32 = 0;
    while (y < 20) : (y += 1) {
        var x: i32 = 100;
        while (x < 250) : (x += 1) if (b.get(x, y) != bg) return true;
    }
    return false;
}

test "swala describes itself: window, line numbers, and which lines the text shows" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    const newlines: [99]u8 = @splat('\n');
    var editor = try Editor.init(gpa, "fn main() {}" ++ newlines);
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    const n = ui.semantics;
    try std.testing.expectEqual(4, n.len);
    try std.testing.expectEqual(.window, n[0].role);
    try std.testing.expectEqual(.group, n[1].role);
    try std.testing.expectEqualStrings("line numbers", n[1].label);
    try std.testing.expectEqual(.document, n[2].role);
    try std.testing.expectEqualStrings("lines 1-7 of 100; line 1, column 1", n[2].value);
    try std.testing.expectEqual(0, n[2].parent.?);
    try std.testing.expectEqual(.scrollbar, n[3].role);
    try std.testing.expectEqualStrings("vertical", n[3].label);
    try std.testing.expectEqual(2, n[3].parent.?);

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 340 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    // Lines are 19 px (JetBrains Mono at 14 px), after 4 px of padding.
    try std.testing.expectEqualStrings("lines 18-24 of 100; line 1, column 1", ui.semantics[2].value);
    try std.testing.expect(ui.semantics[2].state.hovered);
}

test "before a big file's lines are counted, swala scrolls by estimate and shows no line numbers" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    const newlines: [200]u8 = @splat('\n');
    var editor = try Editor.init(gpa, "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMM" ++ newlines);
    defer editor.deinit();
    @import("rope.zig").forgetCounts(&editor.buffer.text);
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    try std.testing.expectEqualStrings("counting lines", ui.semantics[2].value);
    const bg = zui.Bitmap.pack(zui.Theme.dark.colors.background);
    try std.testing.expect(inkInTopRows(w.bitmap(), bg));
    // No numbers in the gutter: an estimated number would be wrong.
    const gutter = zui.Bitmap.pack(zui.Theme.dark.colors.surface);
    var y: i32 = 0;
    while (y < 120) : (y += 1) {
        var x: i32 = 0;
        while (x < 20) : (x += 1) try std.testing.expectEqual(gutter, w.bitmap().get(x, y));
    }

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 500 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expect(!inkInTopRows(w.bitmap(), bg));
}

/// swala on a headless window over `text`, for the editing tests.
const Harness = struct {
    font: zui.Font,
    ui: zui.Ui,
    faces: [1]zui.text.Face,
    editor: Editor,
    view: View,
    w: zui.headless.Window,

    fn init(h: *Harness, text: []const u8) !void {
        const gpa = std.testing.allocator;
        h.font = try zui.Font.parse(zui.fonts.mono);
        h.ui = zui.Ui.init(gpa);
        h.faces = .{.{ .font = &h.font, .id = try h.ui.glyphs.addFont(h.font) }};
        h.ui.faces = &h.faces; // widgets' font (the find bar's), as main sets it
        h.editor = try Editor.init(gpa, text);
        h.view = try View.init(gpa, &h.faces, &h.editor);
        h.w = try .open(gpa, 300, 120, 1);
        try h.frame();
    }

    fn deinit(h: *Harness) void {
        h.w.close();
        h.view.deinit();
        h.editor.deinit();
        h.ui.deinit();
    }

    fn frame(h: *Harness) !void {
        try h.ui.run(std.testing.io, &h.w, &h.view, View.build);
    }

    fn key(h: *Harness, k: zui.Key, mods: zui.Mods) void {
        h.w.inject(.{ .key = .{ .key = k, .code = 0, .mods = mods, .pressed = true } });
        h.w.inject(.{ .key = .{ .key = k, .code = 0, .mods = mods, .pressed = false } });
    }

    fn contents(h: *Harness) ![]u8 {
        return h.view.editor.text(std.testing.allocator); // the editor shown
    }

    fn range(h: *Harness, i: usize) struct { usize, usize } {
        const s = h.view.editor.selectionsOf(Editor.Buffer.local) catch unreachable;
        return s.range(&h.view.editor.buffer, i);
    }

    /// Pixel position of column `col` on line `line` (middle of the line).
    fn at(h: *Harness, line: usize, col: usize) zui.Event.Point {
        const g = h.view.geometry;
        return .{
            .x = g.text_x + @as(f32, @floatFromInt(col)) * g.column_w,
            .y = @floatCast(g.line0_y + (@as(f64, @floatFromInt(line)) + 0.5) * g.line_h),
        };
    }

    fn click(h: *Harness, p: zui.Event.Point) void {
        h.w.inject(.{ .pointer_motion = p });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y } });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y } });
    }

    /// A frame built with no events, for looking at what it draws.
    fn built(h: *Harness) !zui.Ui.Frame {
        var f = try h.ui.begin(300, 120, 1);
        try h.view.build(&f);
        try f.end();
        return f;
    }

    /// x of visual column `col` (fractional) of the text.
    fn colX(h: *Harness, col: f32) f32 {
        return h.view.geometry.text_x + col * h.view.geometry.column_w;
    }

    /// A point on line `line` at visual column `col` (fractional).
    fn atX(h: *Harness, line: usize, col: f32) zui.Event.Point {
        var p = h.at(line, 0);
        p.x = h.colX(col);
        return p;
    }

    fn shows(h: *Harness, c: zui.Color) bool {
        const want = zui.Bitmap.pack(c);
        const b = h.w.bitmap();
        var y: i32 = 0;
        while (y < b.height) : (y += 1) {
            var x: i32 = 0;
            while (x < b.width) : (x += 1) if (b.get(x, y) == want) return true;
        }
        return false;
    }
};

test "keys and text typed into swala edit the buffer; caret and selection are drawn" {
    var h: Harness = undefined;
    try h.init("hello\nworld");
    defer h.deinit();
    try std.testing.expect(h.shows(zui.Theme.dark.colors.caret));
    h.key(.end, .{});
    h.w.inject(.{ .text = .init("!") });
    h.key(.down, .{});
    h.key(.left, .{ .shift = true });
    try h.frame();
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("hello!\nworld", t);
    try std.testing.expectEqual(.{ 11, 12 }, h.range(0));
    try std.testing.expect(h.shows(zui.Theme.dark.colors.selection));
    try std.testing.expectEqualStrings("lines 1-2 of 2; line 2, column 5", h.ui.semantics[2].value);
}

test "Enter, Tab, Backspace, Delete, word moves, undo and redo" {
    var h: Harness = undefined;
    try h.init("foo bar");
    defer h.deinit();
    h.key(.right, .{ .ctrl = true }); // after foo
    h.key(.enter, .{});
    h.key(.tab, .{});
    h.key(.delete, .{}); // the space
    h.key(.backspace, .{}); // the tab
    try h.frame();
    var t = try h.contents();
    try std.testing.expectEqualStrings("foo\nbar", t);
    std.testing.allocator.free(t);
    // Three steps: the typing ("\n\t"), then each delete.
    for (0..3) |_| h.key(.z, .{ .ctrl = true });
    try h.frame();
    t = try h.contents();
    try std.testing.expectEqualStrings("foo bar", t);
    std.testing.allocator.free(t);
    h.key(.z, .{ .ctrl = true, .shift = true });
    try h.frame();
    t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expect(!std.mem.eql(u8, "foo bar", t));
}

test "a click places the caret, a drag selects, Alt+click adds a cursor" {
    var h: Harness = undefined;
    try h.init("hello\nworld");
    defer h.deinit();
    h.click(h.at(1, 3));
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(0));

    const from = h.at(0, 1);
    const to = h.at(1, 2);
    h.w.inject(.{ .pointer_motion = from });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = from.x, .y = from.y } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = to });
    try h.frame();
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = to.x, .y = to.y } });
    try h.frame();
    try std.testing.expectEqual(.{ 1, 8 }, h.range(0));

    h.w.inject(.{ .key = .{ .key = .alt_left, .code = 0, .pressed = true } });
    h.click(h.at(1, 4));
    h.w.inject(.{ .key = .{ .key = .alt_left, .code = 0, .pressed = false } });
    try h.frame();
    try std.testing.expectEqual(.{ 10, 10 }, h.range(1));
}

test "no caret in a window that isn't focused" {
    var h: Harness = undefined;
    try h.init("hello");
    defer h.deinit();
    h.w.activated = false;
    h.w.advance(16);
    try h.frame();
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.caret));
}

test "typing past the bottom scrolls the caret into view" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    for (0..30) |_| h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(std.mem.startsWith(u8, h.ui.semantics[2].value, "lines 2"));
    try std.testing.expect(std.mem.endsWith(u8, h.ui.semantics[2].value, "line 31, column 1"));
}

test "a selection on a long line read only in part draws without overflowing" {
    var long: [10_000]u8 = undefined;
    @memset(&long, 'a');
    var h: Harness = undefined;
    try h.init(long ++ "\nb");
    defer h.deinit();
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 200, .head = 10_002 } });
    h.w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try h.frame();
}

test "Shift+click keeps a backward selection's tail" {
    var h: Harness = undefined;
    try h.init("hello world");
    defer h.deinit();
    h.key(.end, .{});
    for (0..5) |_| h.key(.left, .{ .shift = true });
    try h.frame();
    h.w.inject(.{ .key = .{ .key = .shift_left, .code = 0, .pressed = true } });
    h.click(h.at(0, 2));
    h.w.inject(.{ .key = .{ .key = .shift_left, .code = 0, .pressed = false } });
    try h.frame();
    try std.testing.expectEqual(.{ 2, 11 }, h.range(0));
}

test "before lines are counted, a click lands on the line drawn under it" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try text.appendNTimes(std.testing.allocator, 'M', 100);
    for (0..200) |_| try text.appendSlice(std.testing.allocator, "\nx");
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    @import("rope.zig").forgetCounts(&h.editor.buffer.text);
    h.w.advance(16);
    try h.frame();
    h.click(h.at(3, 0));
    h.w.advance(16);
    try h.frame();
    try std.testing.expectEqual(.{ 105, 105 }, h.range(0)); // line 3: "M"×100, "\nx", "\nx", "\n" → 105
}

test "Ctrl+C copies the selection, Ctrl+X cuts it, Ctrl+V pastes" {
    var h: Harness = undefined;
    try h.init("hello world");
    defer h.deinit();
    const ctrl: zui.Mods = .{ .ctrl = true };
    h.key(.end, .{ .shift = true }); // select all of it, from the start
    // A key's text comes right after it: dropped, as the keymap took it.
    h.w.inject(.{ .key = .{ .key = .c, .code = 0, .mods = ctrl, .pressed = true } });
    h.w.inject(.{ .text = .init("c") });
    h.w.inject(.{ .key = .{ .key = .c, .code = 0, .mods = ctrl, .pressed = false } });
    try h.frame();
    try std.testing.expectEqualStrings("hello world", h.w.clipboard().?);

    try h.editor.run(Editor.Buffer.local, .{ .select = .{ .tail = 0, .head = 5 } });
    h.key(.x, ctrl);
    try h.frame();
    try std.testing.expectEqualStrings("hello", h.w.clipboard().?);
    var got = try h.contents();
    try std.testing.expectEqualStrings(" world", got);
    std.testing.allocator.free(got);

    h.key(.end, .{});
    h.key(.v, ctrl);
    try h.frame();
    got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(" worldhello", got);

    // Cutting with nothing selected leaves the text alone.
    h.key(.x, ctrl);
    try h.frame();
    const same = try h.contents();
    defer std.testing.allocator.free(same);
    try std.testing.expectEqualStrings(" worldhello", same);
    try std.testing.expectEqualStrings("hello", h.w.clipboard().?);
}

test "a click at the text's right edge, under the overlay scrollbar's track, places the caret" {
    var h: Harness = undefined;
    var text: [40 * 6]u8 = undefined;
    for (0..40) |i| @memcpy(text[i * 6 ..][0..6], "abcde\n"); // 40 lines: a vertical bar
    try h.init(&text);
    defer h.deinit();
    const p = h.at(2, 0);
    const top = h.view.geometry.line0_y;
    const edge: f32 = @floatFromInt(h.w.reported_size.width - 3);
    h.w.inject(.{ .pointer_motion = .{ .x = edge, .y = p.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = edge, .y = p.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = edge, .y = p.y } });
    try h.frame();
    try std.testing.expectEqual(.{ 2 * 6 + 5, 2 * 6 + 5 }, h.range(0)); // the end of line 2
    try std.testing.expectEqual(top, h.view.geometry.line0_y); // not scrolled
}

test "an input method sees the caret and shows what it composes there" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.key(.right, .{});
    try h.frame();
    const area = h.w.text_area.?;
    try std.testing.expectEqual(@round(h.at(0, 1).x), area.x);
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.accent));

    h.w.inject(.{ .preedit = .init("にほ", 6) });
    try h.frame();
    try std.testing.expect(h.shows(zui.Theme.dark.colors.accent));
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("ab", text); // composing types nothing

    // A key the keymap takes, then the input method's commit: it types.
    h.w.inject(.{ .key = .{ .key = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    h.w.inject(.{ .preedit = .{} });
    h.w.inject(.{ .text = .init("日本") });
    h.w.inject(.{ .key = .{ .key = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = false } });
    try h.frame();
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.accent));
    const typed = try h.contents();
    defer std.testing.allocator.free(typed);
    try std.testing.expectEqualStrings("a日本b", typed);
}

test "the input method stays on with the caret scrolled away, and an unchanged preedit doesn't scroll back" {
    var h: Harness = undefined;
    var text: [40 * 6]u8 = undefined;
    for (0..40) |i| @memcpy(text[i * 6 ..][0..6], "abcde\n");
    try h.init(&text);
    defer h.deinit();
    h.w.inject(.{ .pointer_enter = .{ .x = 100, .y = 50 } });
    h.w.inject(.{ .scroll = .{ .x = 0, .y = 400 } });
    try h.frame();
    const top = h.view.geometry.line0_y;
    try std.testing.expect(top < 0); // scrolled: the caret on line 0 is off-screen
    try std.testing.expect(h.w.text_area != null);
    h.w.inject(.{ .preedit = .{} });
    try h.frame();
    try std.testing.expectEqual(top, h.view.geometry.line0_y);
}

test "Ctrl+S saves the document; the title shows when it is modified" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "hi" });
    var doc = try Document.open(gpa, std.testing.io, tmp.dir, "a.txt");
    defer doc.deinit();
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var view = try View.init(gpa, &faces, &doc.editor);
    defer view.deinit();
    view.document = &doc;
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expectEqualStrings("a.txt - swala", w.title());

    w.inject(.{ .text = .init("!") });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expectEqualStrings("● a.txt - swala", w.title());

    w.inject(.{ .key = .{ .key = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expectEqualStrings("a.txt - swala", w.title());
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("!hi", try tmp.dir.readFile(std.testing.io, "a.txt", &buf));
}

test "keys go through the keymap: a chord runs, and its keys type nothing" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    try h.view.keymap.bind("ctrl+k x", .{ .command = .{ .move = .{ .motion = .doc_end } } });
    h.w.inject(.{ .key = .{ .key = .k, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    h.w.inject(.{ .key = .{ .key = .x, .code = 0, .pressed = true } });
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("abc", t);
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
}

test "a caret far into a long line is drawn and clicked from the columns in view, tab stops kept" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    // 9 bytes a piece: tabs land on different stops piece by piece.
    for (0..1 << 17) |_| try text.appendSlice(gpa, "abc\tdefgh");
    const line_len = text.items.len;
    try text.appendSlice(gpa, "\nz");
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.key(.end, .{});
    try h.frame();
    try h.frame();
    var want: [64]u8 = undefined;
    const cols = lines.columns(text.items[0..line_len]);
    try std.testing.expect(std.mem.endsWith(u8, h.ui.semantics[2].value, try std.fmt.bufPrint(&want, "line 1, column {d}", .{cols + 1})));
    // A frame reads from a column near the view, not the line's start.
    var before = h.view.walked;
    try h.frame();
    try std.testing.expect(h.view.walked - before < 64 << 10);
    // Steps and clicks near the caret, with the view where it is: a
    // keystroke costs what it reads near the view, not the line.
    before = h.view.walked;
    h.key(.left, .{});
    try h.frame();
    h.key(.left, .{});
    try h.frame();
    try std.testing.expect(h.view.walked - before < 64 << 10);
    // A click on the 'f' of the last piece lands on it.
    const f_at = line_len - 3;
    before = h.view.walked;
    h.click(h.at(0, lines.columns(text.items[0..f_at])));
    try h.frame();
    try std.testing.expectEqual(.{ f_at, f_at }, h.range(0));
    try std.testing.expect(h.view.walked - before < 64 << 10);
}

test "many long lines scrolled far right each keep their mark" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..100) |_| {
        try text.appendNTimes(gpa, 'x', 20_000);
        try text.append(gpa, '\n');
    }
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.w.close();
    h.w = try .open(gpa, 300, 2000, 1); // 100 rows show
    h.key(.end, .{});
    try h.frame();
    const before = h.view.walked;
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.walked - before < 64 << 10);
}

test "a caret scrolled out of view to the left isn't drawn at the edge" {
    var long: [5000]u8 = undefined;
    @memset(&long, 'x');
    var h: Harness = undefined;
    try h.init(&long);
    defer h.deinit();
    h.w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    h.w.inject(.{ .scroll = .{ .x = 20 * h.view.geometry.column_w, .y = 0, .source = .finger } });
    try h.frame();
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.caret));
}

test "a click after an edit in the same frame lands where it was aimed" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    h.w.inject(.{ .text = .init("X") }); // caret at 0: "Xa\nb\nc"
    h.click(h.at(1, 0)); // the start of "b", as drawn before the edit
    try h.frame();
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
    // Typed at a row's start, then that row's start clicked: the new text
    // is on the row, the caret before it.
    h.w.inject(.{ .text = .init("Y") }); // "Xa\nYb\nc"
    h.click(h.at(1, 0));
    try h.frame();
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
    // Enter at a row's start, then a click after its "b" as drawn: the
    // row moved down a line, past the new line break.
    h.w.inject(.{ .text = .init("\n") }); // "Xa\n\nYb\nc"
    h.click(h.at(1, 2));
    try h.frame();
    try std.testing.expectEqual(.{ 6, 6 }, h.range(0));
}

test "a click on a cluster longer than the read budget lands on its edge" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.append(gpa, 'e');
    for (0..3000) |_| try text.appendSlice(gpa, "\u{301}");
    try text.append(gpa, 'x');
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.click(h.at(0, 1));
    try h.frame();
    try std.testing.expectEqual(.{ 6001, 6001 }, h.range(0));
}

test "a click then typing in one frame types at the click" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    h.click(h.at(1, 0)); // before "b"
    h.w.inject(.{ .text = .init("Z") });
    try h.frame();
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("a\nZb\nc", text);
}

test "a wheel then a click in one frame lands on the line drawn under the pointer" {
    var text: [60]u8 = undefined;
    for (0..30) |i| {
        text[2 * i] = 'a' + @as(u8, @intCast(i % 26));
        text[2 * i + 1] = '\n';
    }
    var h: Harness = undefined;
    try h.init(&text);
    defer h.deinit();
    const p = h.at(1, 0); // line 1, as drawn
    h.w.inject(.{ .pointer_enter = p });
    h.w.inject(.{ .scroll = .{ .x = 0, .y = 1, .steps_y = 1, .source = .wheel } });
    h.click(p);
    try h.frame();
    try std.testing.expectEqual(.{ 2, 2 }, h.range(0));
}

test "a click after a scale change in the same frame lands on the line drawn under it" {
    var h: Harness = undefined;
    try h.init("a\nb\nc\nd\ne\nf\ng\nh");
    defer h.deinit();
    const p = h.at(1, 0); // line 1, as drawn at scale 1
    try h.w.resize(600, 240, 2);
    h.click(.{ .x = 2 * p.x, .y = 2 * p.y }); // the same spot, in the new scale's pixels
    try h.frame();
    try std.testing.expectEqual(.{ 2, 2 }, h.range(0));
}

test "Ctrl+V while another app's text is read pastes it once it is in" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.end, .{});
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    var got = try h.contents();
    try std.testing.expectEqualStrings("ab", got); // nothing yet
    std.testing.allocator.free(got);
    h.w.releasePaste();
    try h.frame();
    got = try h.contents();
    try std.testing.expectEqualStrings("abXY", got);
    std.testing.allocator.free(got);
    // A paste event no Ctrl+V asked for pastes nothing.
    h.w.inject(.paste);
    try h.frame();
    got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("abXY", got);
}

test "a paste event for an earlier read doesn't use up a Ctrl+V still waiting" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.end, .{});
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.paste); // a read the selection changed under: its text is gone
    try h.frame();
    h.w.releasePaste();
    try h.frame();
    const got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("abXY", got);
}

/// The rects of color `c` in `f`.
fn rectsOf(f: *const zui.Ui.Frame, c: zui.Color, out: []zui.DrawList.Rect) []zui.DrawList.Rect {
    var n: usize = 0;
    for (f.list.commands.items) |cmd| if (cmd == .rect and std.meta.eql(cmd.rect.color, c) and n < out.len) {
        out[n] = cmd.rect.rect;
        n += 1;
    };
    return out[0..n];
}

/// x of the first glyph `glyph` drawn in `f`.
fn glyphAt(f: *const zui.Ui.Frame, glyph: u16) ?f32 {
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.glyph == glyph) return cmd.glyph.x;
    return null;
}

/// "ab ", Hebrew alef, bet, gimel, " cd": shown as "ab גבא cd", the
/// Hebrew right to left. Bytes: a 0, b 1, space 2, alef 3, bet 5,
/// gimel 7, space 9, c 10, d 11. The mono font has no Hebrew: each
/// letter is its missing glyph, one column wide, so columns stay exact.
const rtl_line = "ab \u{5d0}\u{5d1}\u{5d2} cd";

test "on a line with right-to-left text, carets and selections are where its glyphs are" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    var buf: [8]zui.DrawList.Rect = undefined;
    // Before bet: between alef (column 5) and bet (column 4).
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 5, .head = 5 } });
    var f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(1, carets.len);
    try std.testing.expectEqual(@round(h.colX(5)), carets[0].x);
    // Alef and bet: columns 4 and 5.
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 3, .head = 7 } });
    f = try h.built();
    const sel = rectsOf(&f, f.theme.colors.selection, &buf);
    try std.testing.expectEqual(1, sel.len);
    try std.testing.expectApproxEqAbs(h.colX(4), sel[0].x, 0.01);
    try std.testing.expectApproxEqAbs(2 * h.view.geometry.column_w, sel[0].w, 0.01);
}

test "a selection on right-to-left text across a direction change is drawn in pieces" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    var buf: [8]zui.DrawList.Rect = undefined;
    // "b" and alef: column 1, and column 5.
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 1, .head = 5 } });
    const f = try h.built();
    const sel = rectsOf(&f, f.theme.colors.selection, &buf);
    try std.testing.expectEqual(2, sel.len);
    try std.testing.expectApproxEqAbs(h.colX(1), sel[0].x, 0.01);
    try std.testing.expectApproxEqAbs(2 * h.view.geometry.column_w, sel[0].w, 0.01); // "b "
    try std.testing.expectApproxEqAbs(h.colX(5), sel[1].x, 0.01);
    try std.testing.expectApproxEqAbs(h.view.geometry.column_w, sel[1].w, 0.01);
}

test "a click on right-to-left text lands on the cluster under it; the caret stays on the edge clicked" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    // Alef's right half (its leading half, right to left): before it.
    h.click(h.atX(0, 5.8));
    try h.frame();
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
    // Gimel's left half: after it, the caret on gimel's left edge
    // (column 3), not where the space after it starts (column 6).
    h.click(h.atX(0, 3.2));
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(0));
    var buf: [8]zui.DrawList.Rect = undefined;
    var f = try h.built();
    var carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(@round(h.colX(3)), carets[0].x);
    // A key moves the caret on: the edge clicked no longer holds.
    h.key(.right, .{});
    h.key(.left, .{});
    try h.frame();
    f = try h.built();
    carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(@round(h.colX(6)), carets[0].x);
}

test "levels are resolved over the whole line: an override goes on past a tab" {
    var h: Harness = undefined;
    // Right-to-left override, "ab", tab, "cd": both shown reversed.
    try h.init("\u{202e}ab\tcd");
    defer h.deinit();
    const f = try h.built();
    const c = glyphAt(&f, h.font.glyphIndex('c')).?;
    const d = glyphAt(&f, h.font.glyphIndex('d')).?;
    try std.testing.expect(d < c);
    // Still at the tab stop: column 4 and 5.
    try std.testing.expectApproxEqAbs(h.colX(4), d, 0.01);
}

test "the caret on a right-to-left line is scrolled into view where it is drawn" {
    var h: Harness = undefined;
    // 60 Hebrew letters: wider than the window. The caret at the start
    // shows at the line's right end.
    var text: [120]u8 = undefined;
    for (0..60) |i| text[2 * i ..][0..2].* = "\u{5d0}".*;
    try h.init(&text);
    defer h.deinit();
    h.key(.right, .{});
    h.key(.left, .{});
    try h.frame();
    var buf: [8]zui.DrawList.Rect = undefined;
    const f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(1, carets.len);
    try std.testing.expect(carets[0].x > 0 and carets[0].x < 300);
}

test "a selection past the end of a right-to-left line takes a column for its line break" {
    var h: Harness = undefined;
    try h.init(rtl_line ++ "\r\nz");
    defer h.deinit();
    var buf: [8]zui.DrawList.Rect = undefined;
    // "d", the line break, "z".
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 11, .head = 15 } });
    const f = try h.built();
    const sel = rectsOf(&f, f.theme.colors.selection, &buf);
    try std.testing.expectEqual(3, sel.len);
    try std.testing.expectApproxEqAbs(h.colX(8), sel[0].x, 0.01); // "d"
    try std.testing.expectApproxEqAbs(h.colX(9), sel[1].x, 0.01); // the break
    try std.testing.expectApproxEqAbs(h.view.geometry.column_w, sel[1].w, 0.01);
}

test "a right-to-left line scrolled past its Hebrew is still drawn as laid out, the caret in view" {
    var h: Harness = undefined;
    // In view after End: only digits, but they are laid out with the
    // alef (right to left, around them): digits at columns 11-50, alef
    // at 52.
    try h.init("aaaaaaaaaa \u{5d0} 1234567890123456789012345678901234567890");
    defer h.deinit();
    h.key(.end, .{});
    try h.frame();
    const f = try h.built();
    try std.testing.expectApproxEqAbs(h.colX(52), glyphAt(&f, 0).?, 0.01); // alef: the missing glyph
    var buf: [8]zui.DrawList.Rect = undefined;
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(1, carets.len);
    try std.testing.expect(carets[0].x >= 0 and carets[0].x < 300);
}

test "a right-to-left segment wider than its columns pushes the next tab segment along, never over it" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    _ = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    var f = try ui.begin(800, 100, 1);
    // Columns half a glyph wide: three letters (3 glyphs wide) pass the
    // tab stop at column 4 (2 glyphs).
    const text = "\u{5d0}\u{5d1}\u{5d2}\tz";
    const laid = try layOut(&f, &faces, text, 14, digit / 2);
    const tab = laid.run.glyphs[3];
    const z = laid.run.glyphs[4];
    try std.testing.expectApproxEqAbs(3 * digit, tab.x, 0.01);
    try std.testing.expect(z.x >= tab.x + tab.advance - 0.01);
    try std.testing.expect(z.x >= 3 * digit);
}

test "a click on right-to-left text after a tab lands on the cluster drawn there" {
    var h: Harness = undefined;
    // "x", tab, alef, bet: bet at column 4 (the tab stop), alef at 5.
    try h.init("x\t\u{5d0}\u{5d1}");
    defer h.deinit();
    h.click(h.atX(0, 4.8)); // bet's right half: before it
    try h.frame();
    try std.testing.expectEqual(.{ 4, 4 }, h.range(0));
}

test "a right-to-left line one byte past the layout limit is drawn and clicked by column alike" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    // 4097 bytes in a few clusters: read whole, too long to lay out.
    try text.appendSlice(gpa, rtl_line ++ "a");
    while (text.items.len < View.max_laid + 1) try text.appendSlice(gpa, "\u{301}");
    try std.testing.expectEqual(View.max_laid + 1, text.items.len);
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.click(h.atX(0, 3.2));
    try h.frame();
    var buf: [8]zui.DrawList.Rect = undefined;
    const f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(@round(h.colX(3)), carets[0].x);
}

test "an Alt+click keeps the edge clicked for the cursor it adds" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    h.w.inject(.{ .key = .{ .key = .alt_left, .code = 0, .pressed = true } });
    h.click(h.atX(0, 3.2)); // gimel's left half: after it, on its left edge
    h.w.inject(.{ .key = .{ .key = .alt_left, .code = 0, .pressed = false } });
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(1));
    var buf: [8]zui.DrawList.Rect = undefined;
    const f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(2, carets.len);
    try std.testing.expectEqual(@round(h.colX(3)), carets[1].x);
}

test "a lone carriage return ending the file stays on its right-to-left line" {
    var h: Harness = undefined;
    try h.init(rtl_line ++ "\r");
    defer h.deinit();
    h.click(h.atX(0, 20)); // past the line's end
    try h.frame();
    try std.testing.expectEqual(.{ rtl_line.len + 1, rtl_line.len + 1 }, h.range(0));
}

/// Holds the first parse it sees until let go.
const HoldParse = struct {
    started: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),
    fn call(ctx: *anyopaque, _: usize) bool {
        const h: *HoldParse = @ptrCast(@alignCast(ctx));
        if (h.calls.fetchAdd(1, .monotonic) == 0) {
            h.started.set(std.testing.io);
            h.release.waitUncancelable(std.testing.io);
        }
        return false;
    }
};

test "highlighted: typing during a slow parse keeps drawing, and ends in the colors of a fresh parse" {
    const gpa = std.testing.allocator;
    // Big enough that progress is checked mid-parse; the view shows the top.
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(gpa);
    try doc.appendSlice(gpa, "[\"s\", 1,\n");
    for (0..5000) |i| try doc.print(gpa, " {d},\n", .{i});
    try doc.appendSlice(gpa, " 0]\n");
    var h: Harness = undefined;
    try h.init(doc.items);
    defer h.deinit();

    var set = highlight.Set.init(gpa, &@import("theme.zig").Theme.dark);
    defer set.deinit();
    var highlights = highlight.Highlights.init(gpa, &set, &@import("syntax/languages.zig").json);
    const highlighter = try set.highlighter(&@import("syntax/languages.zig").json);
    defer highlights.deinit();
    var hold: HoldParse = .{};
    const bg = try Background.startWith(gpa, std.testing.io, .json(), &h.editor.buffer, null, .{ .ctx = &hold, .call = HoldParse.call });
    defer bg.stop();
    defer hold.release.set(std.testing.io); // before stop, also on failure
    h.view.syntax = .{ .highlights = &highlights, .background = bg };

    // The first parse is held: frames go on, plain, while typing.
    hold.started.waitUncancelable(std.testing.io);
    for ("true, ") |c| {
        h.w.inject(.{ .text = .init(&.{c}) });
        try h.frame();
    }
    var f = try h.built();
    const plain = h.ui.theme.colors.text;
    // The text's glyphs (not the line numbers in the gutter).
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.x >= h.colX(0) - 0.5) try std.testing.expectEqual(plain, cmd.glyph.color);

    // Let go: the parse is cancelled by the typing, the next one shows.
    hold.release.set(std.testing.io);
    try bg.waitIdle();
    try h.frame();
    f = try h.built();
    const text = try h.contents();
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "true, [\"s\", 1,"));
    // Glyph by glyph on the first line, colors as a fresh parse has them.
    var fresh_p = try syntax.Parser.init(.json());
    defer fresh_p.deinit();
    var rope = try Rope.init(gpa, text);
    defer rope.deinit();
    var fresh = try fresh_p.parse(&rope, null);
    defer fresh.deinit();
    var spans: std.ArrayList(highlight.Span) = .empty;
    defer spans.deinit(gpa);
    const first_line = std.mem.indexOfScalar(u8, text, '\n').?;
    try highlighter.spans(gpa, &fresh, &rope, 0, first_line, &spans);
    var got: std.ArrayList(zui.Color) = .empty;
    defer got.deinit(gpa);
    const x0 = h.colX(0);
    const x1 = h.colX(@floatFromInt(first_line));
    const y_first = h.view.geometry.line0_y + h.view.geometry.line_h;
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.y < y_first and cmd.glyph.x >= x0 - 0.5 and cmd.glyph.x < x1) {
        const col: usize = @intFromFloat(@round((cmd.glyph.x - x0) / h.view.geometry.column_w));
        const style = for (spans.items) |s| {
            if (s.start <= col and col < s.end) break s.style;
        } else highlight.plain;
        const expect = if (set.theme.style(style)) |ts_style| ts_style.color else plain;
        try std.testing.expectEqual(expect, cmd.glyph.color);
        try got.append(gpa, cmd.glyph.color);
    };
    try std.testing.expect(got.items.len >= 10);
    try std.testing.expectEqual(@as(u32, 1), bg.cancelled.load(.monotonic));
}

fn nodeNamed(ui: *const zui.Ui, label: []const u8) ?zui.semantics.Node {
    for (ui.semantics) |n| if (std.mem.eql(u8, n.label, label)) return n;
    return null;
}

test "the find bar: Ctrl+F opens it, typing finds, Enter steps, the count is described, Escape goes back to the text" {
    var h: Harness = undefined;
    try h.init("cat dog\ncat\ncat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(nodeNamed(&h.ui, "find") != null);
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    try std.testing.expectEqualStrings("1 of 3", nodeNamed(&h.ui, "matches").?.value);
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 8, 11 }, h.range(0));
    try std.testing.expectEqualStrings("2 of 3", nodeNamed(&h.ui, "matches").?.value);
    h.key(.enter, .{ .shift = true });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    // The text didn't take what the bar did.
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("cat dog\ncat\ncat", text);
    // Matches are drawn: a match color on screen.
    try std.testing.expect(h.shows(matchColor(zui.Theme.dark)));
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(nodeNamed(&h.ui, "find") == null);
    h.w.inject(.{ .text = .init("!") });
    try h.frame();
    const after = try h.contents();
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("!", after[0..1]);
}

test "the replace bar: Ctrl+H, replace one, replace all; a bad regex says so" {
    var h: Harness = undefined;
    try h.init("a1 b2 c3");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(nodeNamed(&h.ui, "replace with") != null);
    h.view.find_bar.regex = true;
    h.w.inject(.{ .text = .init("(\\w)(\\d)") });
    try h.frame();
    try std.testing.expectEqualStrings("1 of 3", nodeNamed(&h.ui, "matches").?.value);
    h.key(.tab, .{}); // to the replace field
    h.w.inject(.{ .text = .init("$2$1") });
    try h.frame();
    h.key(.enter, .{}); // replace this one
    try h.frame();
    const one = try h.contents();
    defer std.testing.allocator.free(one);
    try std.testing.expectEqualStrings("1a b2 c3", one);
    h.key(.enter, .{ .ctrl = true, .alt = true }); // replace all
    try h.frame();
    const all = try h.contents();
    defer std.testing.allocator.free(all);
    try std.testing.expectEqualStrings("1a 2b 3c", all);
    h.view.find_bar.focus_query = true;
    try h.frame();
    h.w.inject(.{ .text = .init("(") });
    try h.frame();
    try std.testing.expectEqualStrings("invalid pattern", nodeNamed(&h.ui, "matches").?.value);
}

test "with the find bar open, the text starts below it: glyphs and highlights on the same rows" {
    var h: Harness = undefined;
    try h.init("ab\ncd");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    const f = try h.built();
    const bar_h = h.view.find_bar.height(&f);
    try std.testing.expect(bar_h > 0);
    // The first row's top is under the bar, and the text's four glyphs
    // and two line numbers are drawn below it (the bar's own text,
    // "Find", above).
    try std.testing.expect(h.view.geometry.line0_y >= bar_h);
    var below: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph and c.glyph.y >= bar_h) {
        below += 1;
    };
    try std.testing.expectEqual(6, below);
}

test "Ctrl+F with a selection searches for it at once" {
    var h: Harness = undefined;
    try h.init("cat dog cat dog");
    defer h.deinit();
    try h.view.runLocal(.{ .select = .{ .tail = 4, .head = 7 } });
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("1 of 2", nodeNamed(&h.ui, "matches").?.value);
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 12, 15 }, h.range(0));
}

test "bindings still work from the find bar's fields" {
    var h: Harness = undefined;
    try h.init("cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.key(.h, .{ .ctrl = true }); // the replacement row, from the query field
    try h.frame();
    try std.testing.expect(nodeNamed(&h.ui, "replace with") != null);
    h.key(.l, .{ .ctrl = true, .shift = true }); // every match selected
    try h.frame();
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Buffer.local)).list.items.len);
    // The field's own keys stay the field's: Ctrl+A selects its text, not
    // the document's.
    h.key(.a, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Buffer.local)).list.items.len);
}

test "replace all from the bar: the frame drawn shows the text after it" {
    var h: Harness = undefined;
    try h.init("a\nb\nc\nd");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    h.view.find_bar.regex = true;
    h.w.inject(.{ .text = .init("\\n") });
    try h.frame();
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("abcd", text);
    // No line number drawn below the first (the gutter is plain there).
    const g = h.view.geometry;
    const b = h.w.bitmap();
    const top: i32 = @intFromFloat(g.line0_y + g.line_h);
    const plain = b.get(1, top);
    var y = top;
    while (y < @min(b.height, @as(i32, @intFromFloat(g.line0_y + 4 * g.line_h)))) : (y += 1) {
        var x: i32 = 0;
        while (x < @as(i32, @intFromFloat(g.text_x - g.column_w))) : (x += 1) try std.testing.expectEqual(plain, b.get(x, y));
    }
}

test "a long line of matches: those in view are drawn" {
    var h: Harness = undefined;
    const line = try std.testing.allocator.alloc(u8, 3 * 5000);
    defer std.testing.allocator.free(line);
    for (0..5000) |i| @memcpy(line[3 * i ..][0..3], "ab ");
    try h.init(line);
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("ab") });
    try h.frame();
    const f = try h.built();
    const mc = matchColor(zui.Theme.dark);
    var n: usize = 0;
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, mc)) {
        n += 1;
    };
    try std.testing.expect(n > 0 and n < 200);
}

fn expectContents(h: *Harness, want: []const u8) !void {
    const got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "Alt+Enter with no matches keeps the bar open, its field focused" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.view.runLocal(.{ .select = .{ .tail = 0, .head = 3 } });
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("zz") });
    try h.frame();
    h.key(.enter, .{ .alt = true });
    try h.frame();
    try std.testing.expect(h.view.find_bar.open);
    h.w.inject(.{ .text = .init("q") });
    try h.frame();
    try expectContents(&h, "cat dog"); // "cat" not typed over
    try std.testing.expectEqualStrings("zzq", h.view.find_bar.query.items);
}

test "the find bar's controls stay inside it when the window is narrow" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    for (h.ui.semantics) |n| if (n.role == .button or n.role == .text_input) {
        try std.testing.expect(n.bounds.x >= 0 and n.bounds.x + n.bounds.w <= 300);
    };
}

test "Ctrl+Alt+Enter replaces all only with the replacement field shown" {
    var h: Harness = undefined;
    try h.init("cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    try expectContents(&h, "cat cat");
}

test "F3 in a find field steps one match" {
    var h: Harness = undefined;
    try h.init("cat cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    h.key(.f3, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 4, 7 }, h.range(0));
}

test "a Ctrl+V still being read when the find bar opens pastes into the text" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.end, .{});
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.releasePaste();
    try h.frame();
    try expectContents(&h, "abXY");
}

test "keys after Ctrl+F or Escape in the same frame go where the focus went" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("c") });
    try h.frame();
    try expectContents(&h, "ab");
    try std.testing.expectEqualStrings("c", h.view.find_bar.query.items);
    h.key(.escape, .{});
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try std.testing.expectEqualStrings("c", h.view.find_bar.query.items);
    try expectContents(&h, "xab");
}

test "with a find field focused, the input method's caret is the field's" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const area = h.w.text_area.?;
    try std.testing.expect(area.y < h.view.geometry.line0_y);
}

test "a matched line break is highlighted, one column wide" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.view.find_bar.regex = true;
    h.w.inject(.{ .text = .init("\\n") });
    try h.frame();
    // The first is selected (drawn as a selection); the second shows as a match.
    try std.testing.expect(h.shows(matchColor(zui.Theme.dark)));
}

test "a new tab width moves the caret's column at once" {
    var h: Harness = undefined;
    try h.init("\tx");
    defer h.deinit();
    defer lines.setTabWidth(4);
    h.key(.right, .{});
    try h.frame();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(4, try h.view.caretColumn(arena.allocator(), 1));
    var o = h.view.options;
    o.tab_width = 2;
    try h.view.setOptions(o);
    try std.testing.expectEqual(2, try h.view.caretColumn(arena.allocator(), 1));
}

test "the find bar's controls stay inside it however narrow the window, down to 2 px" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    for ([_]f32{ 2, 6, 20, 40, 60, 100, 300 }) |width| {
        var f = try h.ui.begin(width, 120, 1);
        try h.view.build(&f);
        try f.end();
        for (f.semantics.nodes.items) |n| if (n.role == .button or n.role == .text_input or n.role == .label) {
            std.testing.expect(n.bounds.x >= 0 and n.bounds.x + n.bounds.w <= width) catch |e| {
                std.debug.print("width {d}: {s} at {d}..{d}\n", .{ width, n.label, n.bounds.x, n.bounds.x + n.bounds.w });
                return e;
            };
        };
    }
}

test "Ctrl+Shift+P opens the command palette; typing filters, Enter runs the command" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    h.key(.p, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("selall") }); // right after the shortcut: the palette's
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    try std.testing.expectEqualStrings("selall", h.view.palette_query.items);
    try expectContents(&h, "cat dog");
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    try std.testing.expectEqual(.{ 0, 7 }, h.range(0)); // select_all ran
    // The keys are the text's again.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "x");
}

test "Escape closes the palette and leaves the find bar open" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    try std.testing.expect(h.view.find_bar.open);
}

test "the palette over the find bar gives the keys back to the bar's query; Ctrl+F in it closes it" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "cat");
    try std.testing.expectEqualStrings("x", h.view.find_bar.query.items);
    // Ctrl+F from the palette: the find bar's query, the palette gone.
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    h.w.inject(.{ .text = .init("z") });
    try h.frame();
    try expectContents(&h, "cat");
    try std.testing.expect(std.mem.endsWith(u8, h.view.find_bar.query.items, "z"));
}

/// Project search in a temporary tree: the harness's panel searches it,
/// on threads, waking nothing (frames poll).
const ProjectFixture = struct {
    tmp: std.testing.TmpDir,
    root_buf: [128]u8 = undefined,
    opened: std.ArrayList(u8) = .empty,
    config: @import("config.zig").Config = undefined,
    set: highlight.Set = undefined,
    files: ?@import("files.zig").Files = null,

    fn init(p: *ProjectFixture, h: *Harness) !void {
        p.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }) };
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo cat\n" });
        try p.tmp.dir.createDirPath(std.testing.io, "src");
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/b.zig", .data = "const cat = 1;\n" });
        h.view.project.root = try std.fmt.bufPrint(&p.root_buf, ".zig-cache/tmp/{s}", .{p.tmp.sub_path});
        h.view.project.background = .{ .io = std.testing.io, .wake = .{ .ctx = p, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call } };
        h.view.open_file = .{
            .ctx = p,
            .call = struct {
                fn call(ctx: *anyopaque, path: []const u8) bool {
                    const q: *ProjectFixture = @ptrCast(@alignCast(ctx));
                    q.opened.appendSlice(std.testing.allocator, path) catch {};
                    return true; // as if opened: the view selects the match in its editor
                }
            }.call,
        };
    }

    fn deinit(p: *ProjectFixture) void {
        p.opened.deinit(std.testing.allocator);
        if (p.files) |*fs| {
            fs.deinit();
            p.set.deinit();
            p.config.deinit();
        }
        p.tmp.cleanup();
    }

    /// Replacing needs the files open as documents: the view gets them.
    fn withFiles(p: *ProjectFixture, h: *Harness) !void {
        p.config = try .parse(std.testing.allocator, "{}", "config.json");
        p.set = .init(std.testing.allocator, &@import("theme.zig").Theme.dark);
        p.files = .{ .gpa = std.testing.allocator, .io = std.testing.io, .dir = std.Io.Dir.cwd(), .wake = h.view.project.background.?.wake, .config = &p.config, .set = &p.set };
        h.view.files = &p.files.?;
    }

    fn read(p: *ProjectFixture, path: []const u8) ![]u8 {
        return p.tmp.dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1 << 20));
    }

    /// Frames until the search is done.
    fn settle(h: *Harness) !void {
        var n: usize = 0;
        while (h.view.project.search != null and !h.view.project.progress.done) : (n += 1) {
            if (n > 2000) return error.TestTimeout;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            try h.frame();
        }
        try h.frame();
    }
};

test "Ctrl+Shift+F searches the project; Enter opens the selected match" {
    var h: Harness = undefined;
    try h.init("0123456789");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expect(h.view.project.open);
    try ProjectFixture.settle(&h);
    try std.testing.expectEqual(2, h.view.project.results.items.len);
    try std.testing.expectEqualStrings("a.txt", h.view.project.results.items[0].path); // sorted by path
    try expectContents(&h, "0123456789"); // nothing typed into the text
    h.key(.down, .{}); // a.txt's match to src/b.zig's
    h.key(.enter, .{});
    try h.frame();
    // Under the searched folder, as the working folder sees it.
    var want: [160]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{s}/src/b.zig", .{h.view.project.root}), p.opened.items);
    try std.testing.expectEqual(.{ 6, 9 }, h.range(0)); // "cat" in "const cat"
    // Escape: the panel closes, the keys are the text's.
    h.key(.f, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.project.open);
    try std.testing.expectEqual(null, h.view.project.search); // stopped
    try std.testing.expectEqualStrings("678", h.view.project.query.items); // reopened on the selected match: it's the query
}

test "a folder in the files field (src/) searches the files under it" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"cat\", \"files\": \"src/\"}", .{});
    _ = try @import("commands.zig").run(&h.view, a, Buffer.local, "search_project", args);
    try ProjectFixture.settle(&h);
    const json = (try @import("commands.zig").run(&h.view, a, Buffer.local, "project_results", null)).?;
    const r = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const ms = r.object.get("matches").?.array.items;
    try std.testing.expectEqual(1, ms.len);
    try std.testing.expectEqualStrings("src/b.zig", ms[0].object.get("path").?.string);
}

test "search_project and project_results: the same search for agents, as JSON" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"c.t\", \"regex\": true, \"files\": \"*.zig\"}", .{});
    _ = try @import("commands.zig").run(&h.view, a, Buffer.local, "search_project", args);
    try ProjectFixture.settle(&h);
    const json = (try @import("commands.zig").run(&h.view, a, Buffer.local, "project_results", null)).?;
    const r = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try std.testing.expect(r.object.get("done").?.bool);
    const ms = r.object.get("matches").?.array.items;
    try std.testing.expectEqual(1, ms.len);
    try std.testing.expectEqualStrings("src/b.zig", ms[0].object.get("path").?.string);
    try std.testing.expectEqual(1, ms[0].object.get("line").?.integer); // from 1
    try std.testing.expectEqual(7, ms[0].object.get("column").?.integer);
    try std.testing.expectEqualStrings("const cat = 1;", ms[0].object.get("text").?.string);
}

test "show puts another editor in the view: its text, its selections" {
    var h: Harness = undefined;
    try h.init("first file\nline two");
    defer h.deinit();
    h.key(.end, .{ .ctrl = true });
    try h.frame();
    var other = try Editor.init(std.testing.allocator, "second");
    defer other.deinit();
    try h.view.show(&other, null, null);
    try h.frame();
    try expectContents(&h, "second");
    try std.testing.expectEqual(1, h.view.lines.count());
    try std.testing.expectEqual(.{ 0, 0 }, h.range(0)); // its own caret, not the first file's
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "xsecond");
}

test "an open find bar searches the editor show puts in the view" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqualStrings("1 of 1", nodeNamed(&h.ui, "matches").?.value);
    var other = try Editor.init(std.testing.allocator, "cat cat cat");
    defer other.deinit();
    try h.view.show(&other, null, null);
    try h.frame();
    try std.testing.expectEqualStrings("1 of 3", nodeNamed(&h.ui, "matches").?.value);
}

test "a paste still being read when another editor is shown goes nowhere" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    var other = try Editor.init(std.testing.allocator, "other");
    defer other.deinit();
    try h.view.show(&other, null, null);
    h.w.releasePaste();
    try h.frame();
    try expectContents(&h, "other");
}

test "Ctrl+Alt+Enter in the panel replaces every match it lists; each row previews its change first" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try ProjectFixture.settle(&h);
    try h.view.project.with.appendSlice(std.testing.allocator, "lion");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const row = (try h.view.project.rowText(arena.allocator(), 1)).?; // a.txt's match
    try std.testing.expectEqualStrings("2: two catlion", row.text);
    try std.testing.expectEqualStrings("cat", row.text[row.old.start..row.old.end]);
    try std.testing.expectEqualStrings("lion", row.text[row.new.start..row.new.end]);
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    const a = try p.read("a.txt");
    defer std.testing.allocator.free(a);
    try std.testing.expectEqualStrings("one\ntwo lion\n", a);
    const b = try p.read("src/b.zig");
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("const lion = 1;\n", b);
    try std.testing.expectEqualStrings("Replaced 2 matches in 2 files", h.view.project.note);
}

test "replace_project: the same for agents, after the search is done" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("commands.zig").run;
    const parse = struct {
        fn f(al: std.mem.Allocator, json: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, al, json, .{});
        }
    }.f;
    // Nothing searched yet.
    try std.testing.expectError(error.BadArguments, run(&h.view, a, Buffer.local, "replace_project", try parse(a, "{\"with\": \"x\"}")));
    try p.withFiles(&h);
    _ = try run(&h.view, a, Buffer.local, "search_project", try parse(a, "{\"query\": \"cat\"}"));
    try ProjectFixture.settle(&h);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "changed cat\n" }); // since the search
    const json = (try run(&h.view, a, Buffer.local, "replace_project", try parse(a, "{\"with\": \"dog\"}"))).?;
    try std.testing.expectEqualStrings("{\"files\":1,\"replaced\":1,\"refused\":[\"a.txt\"],\"unsaved\":[],\"unlisted\":0}", json);
    const b = try p.read("src/b.zig");
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("const dog = 1;\n", b);
}

test "frames keep coming while a search over a big tree runs; results stream in" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.tmp.dir.createDirPath(std.testing.io, "big");
    for (0..2000) |i| {
        var name: [32]u8 = undefined;
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&name, "big/f{d}.txt", .{i}), .data = "a cat here\n" });
    }
    var hold: std.atomic.Value(bool) = .init(true);
    h.view.project.hold = &hold;
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    // The workers wait: every frame still returns, the search not done.
    for (0..5) |_| try h.frame();
    try std.testing.expect(!h.view.project.progress.done);
    hold.store(false, .monotonic);
    try ProjectFixture.settle(&h);
    var n: usize = 0;
    for (h.view.project.results.items) |fm| n += fm.matches.len;
    try std.testing.expectEqual(2002, n); // big/ and the fixture's two
}

test "replace_project edits as the agent that ran it: its undo, not yours" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("commands.zig").run;
    const agent: Buffer.Author = 7;
    _ = try run(&h.view, a, agent, "search_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"cat\"}", .{}));
    try ProjectFixture.settle(&h);
    _ = try run(&h.view, a, agent, "replace_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"with\": \"dog\"}", .{}));
    var path: [160]u8 = undefined;
    const b = p.files.?.find(try std.fmt.bufPrint(&path, "{s}/src/b.zig", .{h.view.project.root})).?;
    const e = &b.doc.editor;
    try e.run(Buffer.local, .{ .undo = .{} }); // yours: nothing of yours to undo
    try std.testing.expectEqualStrings("const dog = 1;\n", try e.text(a));
    try e.run(agent, .{ .undo = .{} });
    try std.testing.expectEqualStrings("const cat = 1;\n", try e.text(a));
}

test "replace_project says how many matches past the cap weren't replaced" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    h.view.project.max_matches = 1;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("commands.zig").run;
    _ = try run(&h.view, a, Buffer.local, "search_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"cat\"}", .{}));
    try ProjectFixture.settle(&h);
    const json = (try run(&h.view, a, Buffer.local, "replace_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"with\": \"dog\"}", .{}))).?;
    try std.testing.expectEqualStrings("{\"files\":1,\"replaced\":1,\"refused\":[],\"unsaved\":[],\"unlisted\":1}", json);
    try std.testing.expectEqualStrings("Replaced 1 match in 1 file; 1 past the limit not replaced", h.view.project.note);
}

test "search_project with arguments it doesn't take changes nothing" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = @import("commands.zig").run;
    try std.testing.expectError(error.BadArguments, run(&h.view, a, Buffer.local, "search_project", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"query\": \"q\", \"regex\": true, \"colour\": 1}", .{})));
    try std.testing.expect(!h.view.project.regex);
    try std.testing.expectEqual(0, h.view.project.query.items.len);
}

test "Ctrl+Shift+F again: a one-line selection is the query, else the old query is selected" {
    var h: Harness = undefined;
    try h.init("0123456789");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("dog") });
    try h.frame();
    try std.testing.expectEqualStrings("dog", h.view.project.query.items); // typed over, not after
    h.key(.escape, .{});
    try h.frame();
    h.key(.right, .{ .shift = true });
    h.key(.right, .{ .shift = true });
    h.key(.f, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expectEqualStrings("01", h.view.project.query.items);
}
