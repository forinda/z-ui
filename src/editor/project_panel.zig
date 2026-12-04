// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The project search panel, below the text (Ctrl+Shift+F): a query, its
//! options (case, whole word, regex) and a files field (globs: `*.zig`
//! keeps only those, `!vendor` leaves a folder out), over the results:
//! each file with matches, then its matches (line and the line's text,
//! the match in the accent color). Typing searches again (the search in
//! flight stops: `project/search.zig`); Up and Down in the query move
//! through the matches, Enter opens the selected one, as a press on it
//! does. A replacement typed below the query shows in every row (the
//! match, then what takes its place); Replace all (or Ctrl+Alt+Enter)
//! applies it to the files listed (`project/replace.zig`), each in one
//! undo step. Agents run the same search with the `search_project`
//! command, read it with `project_results`, replace with
//! `replace_project`.
// ponytail: results are sorted by path as they come in, so the rows
// below the selection move while a search runs; a stable order (the
// walk's) would keep them still. The preview fills a template's groups
// from the match's line alone: a pattern looking past the line (`\n`,
// `$` before a line end) may preview differently from what replacing
// writes.

const std = @import("std");
const zui = @import("zui");
const w = zui.widgets;
const search = @import("project/search.zig");
const Search = search.Search;
const find = @import("find.zig");
const Rope = @import("rope.zig").Rope;
const View = @import("view.zig").View;
const replace = @import("project/replace.zig");
const Regex = @import("regex/Regex.zig");

pub const ProjectPanel = struct {
    open: bool = false,
    /// The query field takes the focus next frame, its text selected.
    focus_query: bool = false,
    /// The query changed from outside its field: search again.
    refind: bool = false,
    query: std.ArrayList(u8) = .empty,
    /// Globs, space-separated, as .gitignore lines are (`*.zig`,
    /// `src/*.zig`, `**/test`); a folder ending in `/` means the files
    /// under it; `!` in front leaves out.
    files: std.ArrayList(u8) = .empty,
    case_sensitive: bool = false,
    whole_word: bool = false,
    regex: bool = false,
    /// The folder searched, relative to the working folder.
    root: []const u8 = ".",
    /// How searches run: without it (no threads), none does.
    background: ?struct { io: std.Io, wake: Rope.Done } = null,
    search: ?*Search = null,
    results: std.ArrayList(search.FileMatches) = .empty,
    progress: Search.Progress = .{},
    /// The query isn't a valid regex.
    invalid: bool = false,
    /// The selected row (files and matches, as listed).
    selected: usize = 0,
    /// Matches listed; past these they're only counted (and a replace
    /// leaves them alone).
    max_matches: usize = 10_000,
    /// Tests: searches wait while it's raised (`search.Options.hold`).
    hold: ?*const std.atomic.Value(bool) = null,
    /// What replaces each match.
    with: std.ArrayList(u8) = .empty,
    /// What the last replace did, for the status line ("" for none).
    note: []const u8 = "",
    note_buf: [160]u8 = undefined,

    const query_src = srcHere();
    fn srcHere() std.builtin.SourceLocation {
        return @src();
    }
    const with_src = withHere();
    fn withHere() std.builtin.SourceLocation {
        return @src();
    }

    pub fn queryId(f: *const zui.Ui.Frame) zui.Id {
        return f.id(query_src, 0);
    }

    pub fn deinit(p: *ProjectPanel, gpa: std.mem.Allocator) void {
        p.stop(gpa);
        p.query.deinit(gpa);
        p.files.deinit(gpa);
        p.with.deinit(gpa);
    }

    /// Opens the panel with the query's text selected (typing replaces
    /// it), or `editor`'s selection as the query when that's one line.
    pub fn show(p: *ProjectPanel, gpa: std.mem.Allocator, editor: *@import("Editor.zig")) !void {
        p.open = true;
        p.focus_query = true;
        const s = try editor.selectionsOf(@import("Buffer.zig").local);
        const from, const to = s.range(&editor.buffer, 0);
        if (to > from and to - from <= 1000) {
            const text = try editor.buffer.text.dupe(gpa, from, to);
            defer gpa.free(text);
            if (std.mem.indexOfScalar(u8, text, '\n') == null) {
                p.query.clearRetainingCapacity();
                try p.query.appendSlice(gpa, text);
                p.refind = true;
            }
        }
    }

    /// Closes the panel, stopping its search; the fields stay, and
    /// opening it again searches again.
    pub fn close(p: *ProjectPanel, gpa: std.mem.Allocator) void {
        p.open = false;
        p.stop(gpa);
    }

    fn stop(p: *ProjectPanel, gpa: std.mem.Allocator) void {
        if (p.search) |s| s.stop();
        p.search = null;
        p.results.clearAndFree(gpa);
        p.progress = .{};
        p.selected = 0;
    }

    /// The panel's height in `f`: 0 when closed.
    pub fn height(p: *const ProjectPanel, f: *const zui.Ui.Frame) f32 {
        if (!p.open) return 0;
        return @round(@min(f.height * 0.4, 360 * f.scale));
    }

    /// Searches again for what the fields say (the search in flight
    /// stops). `v`'s open document is searched as its buffer is.
    pub fn restart(p: *ProjectPanel, v: *View) !void {
        const gpa = v.editor.gpa;
        p.stop(gpa);
        p.invalid = false;
        p.note = "";
        if (p.query.items.len == 0) return;
        const bg = p.background orelse return;
        var include: std.ArrayList([]const u8) = .empty;
        defer include.deinit(gpa);
        var exclude: std.ArrayList([]const u8) = .empty;
        defer exclude.deinit(gpa);
        var globs: std.heap.ArenaAllocator = .init(gpa); // the search copies them
        defer globs.deinit();
        var it = std.mem.tokenizeScalar(u8, p.files.items, ' ');
        while (it.next()) |g| {
            if (g[0] == '!') {
                if (g.len > 1) try exclude.append(gpa, g[1..]);
            } else if (g[g.len - 1] == '/') {
                // A folder: the files under it (as a gitignore line, "src/"
                // would match the folder alone, and no file).
                try include.append(gpa, try std.mem.concat(globs.allocator(), u8, &.{ g, "**" }));
            } else try include.append(gpa, g);
        }
        // Open files are searched as their buffers are (the search frees
        // their texts, even on failure).
        const buffers = if (v.files) |fs| try fs.buffers(gpa, p.root) else one: {
            const d = v.document orelse break :one try gpa.alloc(search.Open, 0);
            const rel = relative(p.root, d.path) orelse break :one try gpa.alloc(search.Open, 0);
            const one = try gpa.alloc(search.Open, 1);
            one[0] = .{ .path = rel, .text = v.editor.buffer.snapshot(), .ops = v.editor.buffer.log.items.len };
            break :one one;
        };
        defer gpa.free(buffers);
        p.search = Search.start(gpa, bg.io, p.root, .{
            .query = .{ .pattern = p.query.items, .regex = p.regex, .case_sensitive = p.case_sensitive, .whole_word = p.whole_word },
            .walk = .{ .include = include.items, .exclude = exclude.items },
            .hold = p.hold,
            .max_matches = p.max_matches,
        }, buffers, bg.wake) catch |e| switch (e) {
            error.InvalidPattern => {
                p.invalid = true;
                return;
            },
            else => |x| return x,
        };
    }

    /// Takes in what the search found since the last frame.
    pub fn poll(p: *ProjectPanel, gpa: std.mem.Allocator) !void {
        const s = p.search orelse return;
        const before = p.results.items.len;
        p.progress = try s.poll(gpa, &p.results);
        if (p.results.items.len != before) std.mem.sort(search.FileMatches, p.results.items, {}, struct {
            fn less(_: void, a: search.FileMatches, b: search.FileMatches) bool {
                return std.mem.order(u8, a.path, b.path) == .lt;
            }
        }.less);
    }

    /// Row `k` as listed: a file (`match` null) or one of its matches.
    pub fn row(p: *const ProjectPanel, k: usize) ?struct { file: usize, match: ?usize } {
        var at: usize = 0;
        for (p.results.items, 0..) |fm, i| {
            if (k == at) return .{ .file = i, .match = null };
            if (k <= at + fm.matches.len) return .{ .file = i, .match = k - at - 1 };
            at += 1 + fm.matches.len;
        }
        return null;
    }

    fn rows(p: *const ProjectPanel) usize {
        var n: usize = 0;
        for (p.results.items) |fm| n += 1 + fm.matches.len;
        return n;
    }

    /// What was chosen: open `path` and select `start`..`end` in it.
    pub const Choice = struct { path: []const u8, start: usize, end: usize };

    /// Draws the panel over `rect`; the match chosen (Enter or a press),
    /// if any. `text_id`: where Escape gives the keys back.
    pub fn build(p: *ProjectPanel, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, v: *View) !?Choice {
        const gpa = v.editor.gpa;
        const s = f.scale;
        const gap = @round(4 * s);
        const ch = w.controlHeight(f);
        const c = f.theme.colors;
        try f.add(.{ .rect = .{ .rect = rect, .color = c.surface } });
        try f.add(.{ .rect = .{ .rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = @max(1, @round(s)) }, .color = c.border } });
        try f.beginNode(.{ .role = .group, .label = "project search", .bounds = rect });
        defer f.endNode();
        const query_id = queryId(f);
        if (p.focus_query) {
            f.focus(query_id);
            try w.textInputSelectAll(f, query_id);
            p.focus_query = false;
        }

        // Keys in the query: Up, Down and Enter are the results'.
        // Ctrl+Alt+Enter, there or in the replacement, replaces all.
        const with_id = f.id(with_src, 0);
        var move: isize = 0;
        var enter = false;
        var replace_all = false;
        for (f.events, 0..) |e, k| if (e == .key and e.key.pressed and k < f.targets.len and (f.targets[k] == query_id or f.targets[k] == with_id)) {
            const in_query = f.targets[k] == query_id;
            switch (e.key.key) {
                .down => if (in_query) {
                    move += 1;
                },
                .up => if (in_query) {
                    move -= 1;
                },
                .enter => if (e.key.mods.ctrl and e.key.mods.alt) {
                    replace_all = !e.key.repeat;
                } else if (in_query) {
                    enter = !e.key.repeat;
                },
                else => {},
            }
        };

        const toggle_w = @round(ch * 1.3);
        const files_w = @round(@min(rect.w * 0.25, 220 * s));
        const field_w = @max(0, rect.w - 4 * gap - 3 * (toggle_w + gap) - files_w);
        const row1 = rect.y + gap;
        // Opened again after a close: the fields' search runs again.
        var again = p.refind or (p.search == null and p.query.items.len > 0 and !p.invalid and p.background != null);
        p.refind = false;
        const q = try w.textInput(f, query_src, .{ .x = rect.x + gap, .y = row1, .w = field_w, .h = ch }, gpa, &p.query, .{ .placeholder = "Search the project", .label = "search the project" });
        if (q.changed) again = true;
        var x = rect.x + gap + field_w + gap;
        inline for (.{ .{ "Aa", "case_sensitive" }, .{ "ab", "whole_word" }, .{ ".*", "regex" } }, 0..) |t, i| {
            const on = &@field(p, t[1]);
            if (try w.button(f, @src(), .{ .x = x, .y = row1, .w = toggle_w, .h = ch }, t[0], .{ .key = i, .kind = if (on.*) .primary else .normal })) {
                on.* = !on.*;
                again = true;
                f.focus(query_id);
            }
            x += toggle_w + gap;
        }
        const g = try w.textInput(f, @src(), .{ .x = x, .y = row1, .w = files_w, .h = ch }, gpa, &p.files, .{ .placeholder = "files: src/ *.zig !vendor", .label = "files to search" });
        if (g.changed) again = true;
        if (again) try p.restart(v);
        try p.poll(gpa);

        // The replacement, then the status line, then the results.
        const row_r = row1 + ch + gap;
        const button_w = @round(110 * s);
        const with_w = @max(0, field_w);
        _ = try w.textInput(f, with_src, .{ .x = rect.x + gap, .y = row_r, .w = with_w, .h = ch }, gpa, &p.with, .{ .placeholder = "Replace", .label = "replace with" });
        if (try w.button(f, @src(), .{ .x = rect.x + 2 * gap + with_w, .y = row_r, .w = button_w, .h = ch }, "Replace all", .{})) replace_all = true;
        if (replace_all) {
            _ = try p.replaceAll(v, f.arena, @import("Buffer.zig").local);
            f.focus(query_id);
        }
        const row2 = row_r + ch + gap;
        var buf: [128]u8 = undefined;
        const said = p.status(&buf);
        try w.label(f, .{ .x = rect.x + gap, .y = row2, .w = @max(0, rect.w - 2 * gap), .h = ch }, said, .{ .color = if (p.invalid) c.accent else c.text_muted, .size = f.theme.text.small });

        const n = p.rows();
        if (n > 0) {
            // Start on the first match, not its file.
            if (p.selected == 0 and n > 1) p.selected = 1;
            p.selected = @min(p.selected, n - 1);
            // Up and Down step from match to match, over the files' rows.
            var left = move;
            while (left != 0) {
                const step: isize = if (left > 0) 1 else -1;
                var k: isize = @intCast(p.selected);
                while (true) {
                    k += step;
                    if (k < 0 or k >= n) break;
                    if (p.row(@intCast(k)).?.match != null) {
                        p.selected = @intCast(k);
                        break;
                    }
                }
                left -= step;
            }
        }
        const list_y = row2 + ch;
        const list_rect: zui.DrawList.Rect = .{ .x = rect.x, .y = list_y, .w = rect.w, .h = @max(0, rect.y + rect.h - list_y) };
        var sel = p.selected;
        var l = try w.beginList(f, @src(), list_rect, n, &sel, .{ .label = "results" });
        const pad = @round(8 * s);
        while (try l.next()) |r| {
            const at = p.row(r.index) orelse continue;
            const fm = p.results.items[at.file];
            const inner: zui.DrawList.Rect = .{ .x = r.rect.x + pad, .y = r.rect.y, .w = @max(0, r.rect.w - 2 * pad), .h = r.rect.h };
            if (at.match != null) {
                // The match in the accent color; with a replacement, the
                // match muted and the replacement after it.
                const t = (try p.rowText(f.arena, r.index)).?;
                const hl = try f.arena.alloc(zui.run.Colored, 2);
                hl[0] = .{ .start = @intCast(t.old.start), .end = @intCast(t.old.end), .color = if (p.with.items.len > 0) c.text_muted else c.accent };
                hl[1] = .{ .start = @intCast(t.new.start), .end = @intCast(t.new.end), .color = c.accent };
                try w.label(f, .{ .x = inner.x + pad, .y = inner.y, .w = @max(0, inner.w - pad), .h = inner.h }, t.text, .{ .highlight = hl });
            } else {
                const text = try std.fmt.allocPrint(f.arena, "{s}  ({d})", .{ fm.path, fm.matches.len });
                try w.label(f, inner, text, .{ .color = c.text_muted });
            }
        }
        const res = try l.end();
        p.selected = sel;
        if (res.pressed) |k| return p.choice(k);
        if (res.activated) |k| return p.choice(k);
        if (enter and n > 0) return p.choice(p.selected);
        return null;
    }

    pub const Span = struct { start: usize, end: usize };

    /// Row `k`'s text when it's a match: its line number and context,
    /// with the replacement (if any) right after the match; where the
    /// match (`old`) and the replacement (`new`) are in it.
    pub fn rowText(p: *const ProjectPanel, arena: std.mem.Allocator, k: usize) !?struct { text: []const u8, old: Span, new: Span } {
        const at = p.row(k) orelse return null;
        const m = p.results.items[at.file].matches[at.match orelse return null];
        const new = try p.preview(arena, m);
        const text = try std.fmt.allocPrint(arena, "{d}: {s}{s}{s}", .{ m.line + 1, m.context[0..m.context_end], new, m.context[m.context_end..] });
        const lead = text.len - m.context.len - new.len;
        const old: Span = .{ .start = lead + m.context_start, .end = lead + m.context_end };
        return .{ .text = text, .old = old, .new = .{ .start = old.end, .end = old.end + new.len } };
    }

    /// What replaces `m`: the template, its groups filled from the
    /// match in its line.
    fn preview(p: *const ProjectPanel, arena: std.mem.Allocator, m: search.Match) ![]const u8 {
        const template = p.with.items;
        if (std.mem.indexOfScalar(u8, template, '$') == null) return template;
        const s = p.search orelse return template;
        var line = try Rope.init(arena, m.context);
        defer line.deinit();
        var matcher = try Regex.Matcher.init(arena, &s.re, .{});
        defer matcher.deinit();
        var it = matcher.iterator(&line, m.context_start);
        const span = (try it.next()) orelse return template;
        if (span.start != m.context_start) return template;
        return find.expand(arena, template, &s.re, &matcher, &line);
    }

    /// Replaces every match listed (the search must be done), then
    /// searches again; what happened goes in `note` (and is returned,
    /// in `arena`), as `author`. Null when there was nothing to replace
    /// or no files to do it in.
    pub fn replaceAll(p: *ProjectPanel, v: *View, arena: std.mem.Allocator, author: @import("Buffer.zig").Author) !?replace.Outcome {
        const s = p.search orelse return null;
        const fs = v.files orelse return null;
        if (!p.progress.done) {
            p.note = "Wait for the search to finish";
            return null;
        }
        var out = try replace.apply(arena, fs, p.root, &s.re, p.with.items, p.results.items, author);
        out.unlisted = p.progress.more;
        // The files are changed: what was done is reported even when the
        // search showing the new state can't start.
        p.restart(v) catch |e| std.log.scoped(.swala).warn("project search not run again after the replace: {t}", .{e});
        p.note = noteFor(&p.note_buf, out);
        return out;
    }

    fn noteFor(buf: []u8, out: replace.Outcome) []const u8 {
        var b: std.Io.Writer = .fixed(buf);
        b.print("Replaced {d} {s} in {d} {s}", .{ out.replaced, if (out.replaced == 1) "match" else "matches", out.files, if (out.files == 1) "file" else "files" }) catch return b.buffered();
        if (out.refused.len > 0) b.print("; {d} changed since the search, left alone", .{out.refused.len}) catch return b.buffered();
        if (out.unsaved.len > 0) b.print("; {d} not saved (see the log)", .{out.unsaved.len}) catch return b.buffered();
        if (out.unlisted > 0) b.print("; {d} past the limit not replaced", .{out.unlisted}) catch return b.buffered();
        return b.buffered();
    }

    fn choice(p: *const ProjectPanel, k: usize) ?Choice {
        const at = p.row(k) orelse return null;
        const fm = p.results.items[at.file];
        const m = fm.matches[at.match orelse return null];
        return .{ .path = fm.path, .start = m.start, .end = m.end };
    }

    /// "12 matches in 3 files", with how far the search is.
    fn status(p: *const ProjectPanel, buf: []u8) []const u8 {
        if (p.invalid) return "Not a valid regular expression";
        if (p.note.len > 0) return p.note;
        if (p.search == null) return if (p.query.items.len == 0) "Type to search every file in the folder" else "";
        var matches: usize = 0;
        for (p.results.items) |fm| matches += fm.matches.len;
        const pr = p.progress;
        const more = if (pr.more > 0) std.fmt.bufPrint(buf[64..], " ({d} more not shown)", .{pr.more}) catch "" else "";
        if (pr.done) return std.fmt.bufPrint(buf[0..64], "{d} matches in {d} files{s}", .{ matches, p.results.items.len, more }) catch "";
        return std.fmt.bufPrint(buf[0..64], "{d} matches, searching {d}/{d} files", .{ matches, pr.searched, pr.files orelse 0 }) catch "";
    }

    /// The results as JSON for `project_results`: progress, then each
    /// match (`path`, `line` and `column` from 1, `text` its line).
    pub fn json(p: *ProjectPanel, gpa: std.mem.Allocator, arena: std.mem.Allocator) ![]const u8 {
        try p.poll(gpa);
        var out: std.Io.Writer.Allocating = .init(arena);
        var j: std.json.Stringify = .{ .writer = &out.writer };
        try j.beginObject();
        try j.objectField("done");
        try j.write(p.search == null or p.progress.done);
        try j.objectField("searched");
        try j.write(p.progress.searched);
        try j.objectField("more");
        try j.write(p.progress.more);
        try j.objectField("matches");
        try j.beginArray();
        for (p.results.items) |fm| for (fm.matches) |m| {
            try j.beginObject();
            try j.objectField("path");
            try j.write(fm.path);
            try j.objectField("line");
            try j.write(m.line + 1);
            try j.objectField("column");
            try j.write(m.column + 1);
            try j.objectField("text");
            try j.write(m.context);
            try j.endObject();
        };
        try j.endArray();
        try j.endObject();
        return out.written();
    }
};

/// `path` relative to `root` ("." or a folder, both relative to the
/// working folder), written alike; null when it isn't under it. With
/// the files open (`View.files`), real paths are compared instead.
pub fn relative(root: []const u8, path: []const u8) ?[]const u8 {
    var p = path;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (std.mem.eql(u8, root, ".") or root.len == 0) return if (std.fs.path.isAbsolute(p)) null else p;
    const r = std.mem.trimEnd(u8, root, "/");
    if (p.len > r.len and std.mem.startsWith(u8, p, r) and p[r.len] == '/') return p[r.len + 1 ..];
    return null;
}
