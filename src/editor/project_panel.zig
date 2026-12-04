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
//! does. Agents run the same search with the `search_project` command
//! and read it with `project_results`.
// ponytail: results are sorted by path as they come in, so the rows
// below the selection move while a search runs; a stable order (the
// walk's) would keep them still.

const std = @import("std");
const zui = @import("zui");
const w = zui.widgets;
const search = @import("project/search.zig");
const Search = search.Search;
const find = @import("find.zig");
const Rope = @import("rope.zig").Rope;
const View = @import("view.zig").View;

pub const ProjectPanel = struct {
    open: bool = false,
    /// The query field takes the focus next frame.
    focus_query: bool = false,
    query: std.ArrayList(u8) = .empty,
    /// Globs, space-separated; `!` in front leaves out.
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

    const query_src = srcHere();
    fn srcHere() std.builtin.SourceLocation {
        return @src();
    }

    pub fn queryId(f: *const zui.Ui.Frame) zui.Id {
        return f.id(query_src, 0);
    }

    pub fn deinit(p: *ProjectPanel, gpa: std.mem.Allocator) void {
        p.stop(gpa);
        p.query.deinit(gpa);
        p.files.deinit(gpa);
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
        if (p.query.items.len == 0) return;
        const bg = p.background orelse return;
        var include: std.ArrayList([]const u8) = .empty;
        defer include.deinit(gpa);
        var exclude: std.ArrayList([]const u8) = .empty;
        defer exclude.deinit(gpa);
        var it = std.mem.tokenizeScalar(u8, p.files.items, ' ');
        while (it.next()) |g| {
            if (g[0] == '!') {
                if (g.len > 1) try exclude.append(gpa, g[1..]);
            } else try include.append(gpa, g);
        }
        var open: [1]search.Open = undefined;
        var n: usize = 0;
        if (v.document) |d| if (relative(p.root, d.path)) |rel| {
            open[0] = .{ .path = rel, .text = v.editor.buffer.snapshot() };
            n = 1;
        };
        p.search = Search.start(gpa, bg.io, p.root, .{
            .query = .{ .pattern = p.query.items, .regex = p.regex, .case_sensitive = p.case_sensitive, .whole_word = p.whole_word },
            .walk = .{ .include = include.items, .exclude = exclude.items },
        }, open[0..n], bg.wake) catch |e| switch (e) {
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
            p.focus_query = false;
        }

        // Keys in the query: Up, Down and Enter are the results'.
        var move: isize = 0;
        var enter = false;
        for (f.events, 0..) |e, k| if (e == .key and e.key.pressed and k < f.targets.len and f.targets[k] == query_id) {
            switch (e.key.key) {
                .down => move += 1,
                .up => move -= 1,
                .enter => enter = !e.key.repeat,
                else => {},
            }
        };

        const toggle_w = @round(ch * 1.3);
        const files_w = @round(@min(rect.w * 0.25, 220 * s));
        const field_w = @max(0, rect.w - 4 * gap - 3 * (toggle_w + gap) - files_w);
        const row1 = rect.y + gap;
        // Opened again after a close: the fields' search runs again.
        var again = p.search == null and p.query.items.len > 0 and !p.invalid and p.background != null;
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
        const g = try w.textInput(f, @src(), .{ .x = x, .y = row1, .w = files_w, .h = ch }, gpa, &p.files, .{ .placeholder = "files: *.zig !vendor", .label = "files to search" });
        if (g.changed) again = true;
        if (again) try p.restart(v);
        try p.poll(gpa);

        // The status line, then the results.
        const row2 = row1 + ch + gap;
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
            if (at.match) |mi| {
                const m = fm.matches[mi];
                const text = try std.fmt.allocPrint(f.arena, "{d}: {s}", .{ m.line + 1, m.context });
                const lead: u32 = @intCast(text.len - m.context.len);
                const hl = [_]zui.run.Colored{.{ .start = lead + @as(u32, @intCast(m.context_start)), .end = lead + @as(u32, @intCast(m.context_end)), .color = c.accent }};
                try w.label(f, .{ .x = inner.x + pad, .y = inner.y, .w = @max(0, inner.w - pad), .h = inner.h }, text, .{ .highlight = try f.arena.dupe(zui.run.Colored, &hl) });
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

    fn choice(p: *const ProjectPanel, k: usize) ?Choice {
        const at = p.row(k) orelse return null;
        const fm = p.results.items[at.file];
        const m = fm.matches[at.match orelse return null];
        return .{ .path = fm.path, .start = m.start, .end = m.end };
    }

    /// "12 matches in 3 files", with how far the search is.
    fn status(p: *const ProjectPanel, buf: []u8) []const u8 {
        if (p.invalid) return "Not a valid regular expression";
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
/// working folder); null when it isn't under it.
fn relative(root: []const u8, path: []const u8) ?[]const u8 {
    var p = path;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (std.mem.eql(u8, root, ".") or root.len == 0) return if (std.fs.path.isAbsolute(p)) null else p;
    const r = std.mem.trimEnd(u8, root, "/");
    if (p.len > r.len and std.mem.startsWith(u8, p, r) and p[r.len] == '/') return p[r.len + 1 ..];
    return null;
}
