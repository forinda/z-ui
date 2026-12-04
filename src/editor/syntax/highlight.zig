// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Syntax highlighting (#255): a grammar's `highlights.scm` run over the
//! part of a tree on screen, its predicates evaluated here, its captures
//! resolved into spans of styles.

const std = @import("std");
const zui = @import("zui");
const ts = @import("tree_sitter.zig");
const Rope = @import("../rope.zig").Rope;

const Regex = @import("../regex/Regex.zig");
const input = @import("../regex/input.zig");
const Buffer = @import("../Buffer.zig");
const Syntax = @import("Syntax.zig");
const Background = @import("Background.zig");

const log = std.log.scoped(.syntax);

/// What a capture is drawn as. Capture names are dotted, most general
/// first (`string.special.key`); each maps to the style of its longest
/// prefix known here (`Style.of`).
pub const Style = enum(u8) {
    none,
    attribute,
    comment,
    constant,
    escape,
    function,
    key,
    keyword,
    label,
    number,
    operator,
    property,
    punctuation,
    string,
    tag,
    type,
    variable,

    const names = [_]struct { []const u8, Style }{
        .{ "attribute", .attribute },
        .{ "boolean", .constant },
        .{ "comment", .comment },
        .{ "constant", .constant },
        .{ "constructor", .type },
        .{ "escape", .escape },
        .{ "function", .function },
        .{ "keyword", .keyword },
        .{ "label", .label },
        .{ "module", .type },
        .{ "number", .number },
        .{ "operator", .operator },
        .{ "property", .property },
        .{ "punctuation", .punctuation },
        .{ "string", .string },
        .{ "string.escape", .escape },
        .{ "string.special.key", .key },
        .{ "tag", .tag },
        .{ "type", .type },
        .{ "variable", .variable },
        .{ "variable.member", .property },
    };

    /// The style of capture `name`: its longest known prefix, whole
    /// components only; `none` when there is none (`_hidden`, `spell`).
    pub fn of(name: []const u8) Style {
        var best: Style = .none;
        var best_len: usize = 0;
        for (names) |n| {
            const prefix = n[0];
            if (prefix.len <= best_len or !std.mem.startsWith(u8, name, prefix)) continue;
            if (name.len > prefix.len and name[prefix.len] != '.') continue;
            best = n[1];
            best_len = prefix.len;
        }
        return best;
    }
};

/// The color `style` is drawn in, by the theme's scheme; null for the
/// theme's text color. Dark: Catppuccin Mocha's accents, as the dark
/// theme; light: Latte's hues darkened to 4.5:1 on its background.
// ponytail: a palette in code until swala has settings and themes.
pub fn color(style: Style, scheme: zui.Theme.Scheme) ?zui.Color {
    const dark = scheme == .dark;
    const hex: u24 = switch (style) {
        .none, .variable => return null,
        .keyword, .tag => if (dark) 0xcba6f7 else 0x7a2bd9,
        .string => if (dark) 0xa6e3a1 else 0x2f7a1f,
        .key, .function => if (dark) 0x89b4fa else 0x1e57d6,
        .number => if (dark) 0xfab387 else 0xb04a08,
        .constant => if (dark) 0xf38ba8 else 0xb80d32,
        .comment, .punctuation => if (dark) 0x9399b2 else 0x5c5f77,
        .escape => if (dark) 0xf5c2e7 else 0xa8327f,
        .type, .attribute => if (dark) 0xf9e2af else 0x8a5a0b,
        .property => if (dark) 0xb4befe else 0x5a4fc4,
        .operator => if (dark) 0x89dceb else 0x0b6e7a,
        .label => if (dark) 0x74c7ec else 0x166e98,
    };
    return .hex(hex);
}

/// Bytes `start..end` of a text drawn as `style`.
pub const Span = struct { start: usize, end: usize, style: Style };

/// A predicate of a pattern, on a capture: `#eq?` with a string or
/// another capture, `#match?`, `#any-of?`; `not` for the `#not-` forms.
const Predicate = struct {
    not: bool,
    capture: u32,
    arg: union(enum) {
        string: []const u8,
        capture: u32,
        regex: *Regex,
        any_of: []const []const u8,
    },
};

/// A compiled highlights query.
pub const Highlighter = struct {
    gpa: std.mem.Allocator,
    query: ts.Query,
    /// Per capture index.
    styles: []Style,
    /// Per pattern; null when it is left out.
    predicates: []?[]Predicate,
    /// Patterns left out: a predicate we don't know (`#lua-match?`) or a
    /// regex ours doesn't take. Logged when made.
    disabled: usize = 0,

    /// Compiles `source` (a highlights.scm) for `language`. A pattern
    /// with a predicate it can't evaluate is left out, not the query.
    pub fn init(gpa: std.mem.Allocator, language: ts.Language, source: []const u8) error{ OutOfMemory, InvalidQuery, TooBig }!Highlighter {
        var query = try ts.Query.init(language, source, null);
        errdefer query.deinit();
        const styles = try gpa.alloc(Style, query.captureCount());
        errdefer gpa.free(styles);
        for (styles, 0..) |*st, i| st.* = Style.of(query.captureName(@intCast(i)));
        const predicates = try gpa.alloc(?[]Predicate, query.patternCount());
        @memset(predicates, &.{});
        var h: Highlighter = .{ .gpa = gpa, .query = query, .styles = styles, .predicates = predicates };
        errdefer h.freePredicates();
        for (predicates, 0..) |*slot, i| {
            slot.* = h.compile(@intCast(i)) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unsupported => blk: {
                    h.disabled += 1;
                    break :blk null;
                },
            };
        }
        return h;
    }

    pub fn deinit(h: *Highlighter) void {
        h.freePredicates();
        h.gpa.free(h.styles);
        h.query.deinit();
    }

    fn freePredicates(h: *Highlighter) void {
        for (h.predicates) |slot| if (slot) |list| {
            for (list) |p| freePredicate(h.gpa, p);
            h.gpa.free(list);
        };
        h.gpa.free(h.predicates);
    }

    fn freePredicate(gpa: std.mem.Allocator, p: Predicate) void {
        switch (p.arg) {
            .regex => |re| {
                re.deinit(gpa);
                gpa.destroy(re);
            },
            .any_of => |list| gpa.free(list),
            else => {},
        }
    }

    /// Pattern `pattern`'s predicates, or `Unsupported`.
    fn compile(h: *Highlighter, pattern: u32) error{ OutOfMemory, Unsupported }![]Predicate {
        const q = &h.query;
        const steps = q.predicates(pattern);
        var out: std.ArrayList(Predicate) = .empty;
        errdefer {
            for (out.items) |p| freePredicate(h.gpa, p);
            out.deinit(h.gpa);
        }
        var i: usize = 0;
        while (i < steps.len) {
            var end = i;
            while (end < steps.len and q.step(steps[end]) != .done) end += 1;
            const args = steps[i..end];
            i = end + 1;
            if (args.len == 0 or q.step(args[0]) != .string) return error.Unsupported;
            const name = q.step(args[0]).string;
            // Directives (`#set!`) carry data for other tools: no effect
            // on what matches.
            if (std.mem.endsWith(u8, name, "!")) continue;
            const not = std.mem.startsWith(u8, name, "not-");
            const base = if (not) name[4..] else name;
            if (args.len < 3 or q.step(args[1]) != .capture) return unsupported(q, pattern, name);
            const capture = q.step(args[1]).capture;
            const p: Predicate = if (std.mem.eql(u8, base, "eq?") and args.len == 3) .{ .not = not, .capture = capture, .arg = switch (q.step(args[2])) {
                .capture => |other| .{ .capture = other },
                .string => |str| .{ .string = str },
                .done => unreachable,
            } } else if (std.mem.eql(u8, base, "match?") and args.len == 3 and q.step(args[2]) == .string) blk: {
                const re = try h.gpa.create(Regex);
                errdefer h.gpa.destroy(re);
                re.* = Regex.compile(h.gpa, q.step(args[2]).string, null) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        log.warn("highlights pattern {d} left out: regex {s}: {t}", .{ pattern, q.step(args[2]).string, e });
                        return error.Unsupported;
                    },
                };
                break :blk .{ .not = not, .capture = capture, .arg = .{ .regex = re } };
            } else if (std.mem.eql(u8, base, "any-of?")) blk: {
                const list = try h.gpa.alloc([]const u8, args.len - 2);
                for (args[2..], list) |a, *slot| switch (q.step(a)) {
                    .string => |str| slot.* = str,
                    else => {
                        h.gpa.free(list);
                        return unsupported(q, pattern, name);
                    },
                };
                break :blk .{ .not = not, .capture = capture, .arg = .{ .any_of = list } };
            } else return unsupported(q, pattern, name);
            errdefer freePredicate(h.gpa, p);
            try out.append(h.gpa, p);
        }
        return out.toOwnedSlice(h.gpa);
    }

    fn unsupported(_: *const ts.Query, pattern: u32, name: []const u8) error{Unsupported} {
        log.warn("highlights pattern {d} left out: #{s} not supported", .{ pattern, name });
        return error.Unsupported;
    }

    /// Appends to `out` the spans of `text` (what `tree` was parsed from)
    /// within bytes `from..to`: sorted, not overlapping, cut to the
    /// range. Where captures overlap, the smaller node wins; on the same
    /// node, the pattern written first.
    pub fn spans(h: *const Highlighter, gpa: std.mem.Allocator, tree: *const ts.Tree, text: *const Rope, from: usize, to: usize, out: *std.ArrayList(Span)) error{OutOfMemory}!void {
        const end = @min(to, text.len());
        if (from >= end) return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const Hit = struct { start: usize, end: usize, style: Style, pattern: u32 };
        var hits: std.ArrayList(Hit) = .empty;
        var cursor = ts.QueryCursor.init();
        defer cursor.deinit();
        cursor.setByteRange(from, end);
        cursor.exec(&h.query, tree.root());
        while (cursor.nextMatch()) |m| {
            const preds = h.predicates[m.pattern] orelse continue;
            if (!try holds(a, preds, m, text)) continue;
            for (0..m.captures.len) |i| {
                const cap = m.capture(i);
                const style = h.styles[cap.index];
                if (style == .none) continue;
                const s = @max(cap.node.start(), from);
                const e = @min(cap.node.end(), end);
                if (s >= e) continue;
                try hits.append(a, .{ .start = cap.node.start(), .end = cap.node.end(), .style = style, .pattern = m.pattern });
            }
        }
        // Paint larger nodes first, and on one node the later pattern
        // first: what's painted last wins.
        std.mem.sort(Hit, hits.items, {}, struct {
            fn less(_: void, x: Hit, y: Hit) bool {
                const xl = x.end - x.start;
                const yl = y.end - y.start;
                if (xl != yl) return xl > yl;
                return x.pattern > y.pattern;
            }
        }.less);
        const paint = try a.alloc(Style, end - from);
        @memset(paint, .none);
        for (hits.items) |hit| @memset(paint[@max(hit.start, from) - from .. @min(hit.end, end) - from], hit.style);
        var i: usize = 0;
        while (i < paint.len) {
            var j = i + 1;
            while (j < paint.len and paint[j] == paint[i]) j += 1;
            if (paint[i] != .none) try out.append(gpa, .{ .start = from + i, .end = from + j, .style = paint[i] });
            i = j;
        }
    }

    /// Whether every predicate holds for match `m`. A capture quantified
    /// (`@a+`) holds when each of its nodes does.
    fn holds(a: std.mem.Allocator, preds: []const Predicate, m: ts.Match, text: *const Rope) error{OutOfMemory}!bool {
        for (preds) |p| {
            for (0..m.captures.len) |i| {
                const cap = m.capture(i);
                if (cap.index != p.capture) continue;
                const t = try nodeText(a, text, cap.node);
                const yes = switch (p.arg) {
                    .string => |str| std.mem.eql(u8, t, str),
                    .capture => |other| for (0..m.captures.len) |k| {
                        const o = m.capture(k);
                        if (o.index == other) break std.mem.eql(u8, t, try nodeText(a, text, o.node));
                    } else false,
                    .regex => |re| blk: {
                        var matcher = try Regex.Matcher.init(a, re, .{ .captures = false });
                        defer matcher.deinit();
                        break :blk try matcher.find(&input.Bytes{ .bytes = t }, 0) != null;
                    },
                    .any_of => |list| for (list) |str| {
                        if (std.mem.eql(u8, t, str)) break true;
                    } else false,
                };
                if (yes == p.not) return false;
            }
        }
        return true;
    }

    // ponytail: a predicate reads its node's text whole, every time; a
    // capture over a huge node (a 10 MB string) under `#match?` reads it
    // per frame. Reading only what the regex needs (a rope haystack) or
    // caching per node would bound it.
    fn nodeText(a: std.mem.Allocator, text: *const Rope, n: ts.Node) error{OutOfMemory}![]const u8 {
        const end = @min(n.end(), text.len());
        return text.dupe(a, @min(n.start(), end), end);
    }
};

/// The highlights of what's on screen, per line, for the view: from the
/// latest tree (`show`), kept while neither the tree nor the text
/// changes, so scrolling queries only the lines new to the view.
///
/// Any change empties it: a new tree, or an edit. Changed ranges can't
/// say which lines kept their highlights (a key turned into a value
/// over the same bytes isn't in them: Syntax.zig), so the lines on
/// screen are queried again; that is bounded by the view, not the file.
///
/// Edits the tree hasn't seen yet (it is parsed in the background) are
/// followed: a line is looked up in the tree's text through the edits
/// backwards, and its spans moved forwards, as anchors move. Text typed
/// since is plain until the tree catches up.
pub const Highlights = struct {
    gpa: std.mem.Allocator,
    highlighter: *const Highlighter,
    tree: ?ts.Tree = null,
    /// What `tree` was parsed from, and the buffer's log length then.
    text: ?Rope = null,
    ops: usize = 0,
    /// Spans of the lines asked for since the last change, by range.
    cache: std.AutoHashMapUnmanaged(ts.Range, []Span) = .empty,
    /// The buffer's log length the cache is for.
    cache_ops: usize = 0,
    /// Bytes queried, all told (tests).
    queried: usize = 0,

    /// Lines kept at most; past it the cache starts over.
    const max_lines = 4096;

    pub fn init(gpa: std.mem.Allocator, highlighter: *const Highlighter) Highlights {
        return .{ .gpa = gpa, .highlighter = highlighter };
    }

    pub fn deinit(hl: *Highlights) void {
        hl.clear();
        hl.cache.deinit(hl.gpa);
        if (hl.tree) |*t| t.deinit();
        if (hl.text) |*t| t.deinit();
    }

    fn clear(hl: *Highlights) void {
        var it = hl.cache.valueIterator();
        while (it.next()) |v| hl.gpa.free(v.*);
        hl.cache.clearRetainingCapacity();
    }

    /// Highlights from `tree`, parsed from `text` when the buffer's log
    /// held `ops` ops; takes both.
    pub fn show(hl: *Highlights, tree: ts.Tree, text: Rope, ops: usize) void {
        if (hl.tree) |*t| t.deinit();
        if (hl.text) |*t| t.deinit();
        hl.tree = tree;
        hl.text = text;
        hl.ops = ops;
        hl.clear();
    }

    /// Hands `bg` the buffer's new edits and shows its latest tree, if a
    /// new one is in. Call once a frame, before drawing.
    pub fn follow(hl: *Highlights, bg: *Background, buffer: *const Buffer) void {
        bg.submit(buffer);
        if (bg.take()) |p| {
            hl.gpa.free(p.changed);
            hl.show(p.tree, p.text, p.ops);
        }
    }

    /// The spans of bytes `from..to` of `buffer`'s text (a line, or the
    /// part of it drawn), in `buffer`'s offsets, sorted; in `arena`.
    pub fn line(hl: *Highlights, arena: std.mem.Allocator, buffer: *const Buffer, from: usize, to: usize) error{OutOfMemory}![]const Span {
        const tree = &(hl.tree orelse return &.{});
        const text = &hl.text.?;
        const now = buffer.log.items.len;
        if (now != hl.cache_ops or hl.cache.count() >= max_lines) {
            hl.clear();
            hl.cache_ops = now;
        }
        const key: ts.Range = .{ .start = from, .end = to };
        if (hl.cache.get(key)) |cached| return arena.dupe(Span, cached);

        // Edits since the tree: where the line's pieces were in its text
        // (no more than the line: text typed since isn't there, text
        // deleted since isn't looked at).
        const ops = buffer.log.items[@min(hl.ops, now)..now];
        var found: std.ArrayList(Span) = .empty;
        defer found.deinit(hl.gpa);
        for (try back(arena, from, to, ops)) |piece| {
            try hl.highlighter.spans(hl.gpa, tree, text, piece.start, piece.end, &found);
            hl.queried += piece.end - piece.start;
        }
        // And where its spans are now.
        var out: std.ArrayList(Span) = .empty;
        errdefer out.deinit(hl.gpa);
        for (found.items) |span| {
            const s = @max(forward(span.start, ops, .start), from);
            const e = @min(forward(span.end, ops, .end), to);
            if (s < e) try out.append(hl.gpa, .{ .start = s, .end = e, .style = span.style });
        }
        const owned = try out.toOwnedSlice(hl.gpa);
        hl.cache.put(hl.gpa, key, owned) catch |e| {
            hl.gpa.free(owned);
            return e;
        };
        return arena.dupe(Span, owned);
    }

    /// Where `pos` (before `ops`) is after them. Text inserted right at
    /// a span stays out of it: its start moves past, its end stays
    /// before (as anchors with bias). Inside replaced text, the edge of
    /// what replaced it.
    fn forward(pos: usize, ops: []const Buffer.Op, side: enum { start, end }) usize {
        var p = pos;
        for (ops) |op| {
            const removed_end = op.at + op.removed.len;
            if (p < op.at or (p == op.at and side == .end)) continue;
            if (p >= removed_end and !(p == op.at and op.removed.len == 0 and side == .end)) {
                p = p - op.removed.len + op.inserted.len;
            } else p = if (side == .start) op.at + op.inserted.len else op.at;
        }
        return p;
    }

    /// The pieces of bytes `from..to` (now) as they were before `ops`,
    /// sorted: text the ops inserted is left out.
    fn back(arena: std.mem.Allocator, from: usize, to: usize, ops: []const Buffer.Op) error{OutOfMemory}![]const ts.Range {
        var cur: std.ArrayList(ts.Range) = .empty;
        try cur.append(arena, .{ .start = from, .end = to });
        var i = ops.len;
        while (i > 0) {
            i -= 1;
            const op = ops[i];
            const ins_end = op.at + op.inserted.len;
            var next: std.ArrayList(ts.Range) = .empty;
            for (cur.items) |r| {
                if (r.start < op.at) try next.append(arena, .{ .start = r.start, .end = @min(r.end, op.at) });
                if (r.end > ins_end) {
                    const s0 = @max(r.start, ins_end);
                    try next.append(arena, .{ .start = s0 - op.inserted.len + op.removed.len, .end = r.end - op.inserted.len + op.removed.len });
                }
            }
            cur = next;
        }
        return cur.items;
    }
};

const testing = std.testing;

fn parse(text: []const u8) !struct { tree: ts.Tree, rope: Rope } {
    var p = try ts.Parser.init(.json());
    defer p.deinit();
    var rope = try Rope.init(testing.allocator, text);
    errdefer rope.deinit();
    return .{ .tree = try p.parse(&rope, null), .rope = rope };
}

/// Spans as "text:style" words, for readable expectations.
fn describe(gpa: std.mem.Allocator, text: []const u8, spans: []const Span) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (spans, 0..) |s, i| {
        if (i > 0) try out.append(gpa, ' ');
        try out.print(gpa, "{s}:{t}", .{ text[s.start..s.end], s.style });
    }
    return out.toOwnedSlice(gpa);
}

fn expectSpans(h: *const Highlighter, text: []const u8, from: usize, to: usize, want: []const u8) !void {
    const gpa = testing.allocator;
    var t = try parse(text);
    defer t.tree.deinit();
    defer t.rope.deinit();
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(gpa);
    try h.spans(gpa, &t.tree, &t.rope, from, to, &spans);
    const got = try describe(gpa, text, spans.items);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

test "JSON: keys, strings, escapes, numbers and constants; the innermost capture wins" {
    var h = try Highlighter.init(testing.allocator, .json(), ts.highlights_json);
    defer h.deinit();
    const text = "{\"a\": [1, true, \"s\\n\", null]}";
    // The key is both @string.special.key and @string: the first pattern
    // wins. The escape is inside the string: the smaller node wins.
    try expectSpans(&h, text, 0, text.len, "\"a\":key 1:number true:constant \"s:string \\n:escape \":string null:constant");
    // Only what overlaps the range, cut to it.
    try expectSpans(&h, text, 8, 12, "tr:constant");
}

test "predicates: eq, not-eq, match, any-of, between captures and strings" {
    var h = try Highlighter.init(testing.allocator, .json(),
        \\((string) @keyword (#eq? @keyword "\"if\""))
        \\((string) @function (#match? @function "^\"f[a-z]"))
        \\((number) @constant (#any-of? @constant "1" "2"))
        \\((number) @comment (#not-eq? @comment "1"))
        \\((pair key: (string) @property value: (string) @string) (#eq? @property @string))
        \\((string) @type (#not-match? @type "^\"[a-z]"))
    );
    defer h.deinit();
    try expectSpans(&h, "[\"if\", \"fx\", \"f\", 1, 2, 3]", 0, 25, "\"if\":keyword \"fx\":function 1:constant 2:constant 3:comment");
    try expectSpans(&h, "[{\"k\": \"k\"}, {\"k\": \"v\"}, \"X\"]", 0, 29, "\"k\":property \"k\":string \"X\":type");
}

test "a pattern with a predicate we don't know, or a bad regex, is left out; the rest work" {
    var h = try Highlighter.init(testing.allocator, .json(),
        \\((string) @keyword (#lua-match? @keyword "^x"))
        \\((string) @function (#match? @function "(unclosed"))
        \\((string) @string (#set! priority 105))
        \\(number) @number
    );
    defer h.deinit();
    try testing.expectEqual(@as(usize, 2), h.disabled);
    try expectSpans(&h, "[\"x\", 1]", 0, 8, "\"x\":string 1:number");
}

test "capture names map to styles by their longest known prefix" {
    try testing.expectEqual(Style.key, Style.of("string.special.key"));
    try testing.expectEqual(Style.string, Style.of("string.special"));
    try testing.expectEqual(Style.constant, Style.of("constant.builtin"));
    try testing.expectEqual(Style.function, Style.of("function.method.call"));
    try testing.expectEqual(Style.none, Style.of("spell"));
    try testing.expectEqual(Style.none, Style.of("_hidden"));
}

/// A JSON document of `n` lines, each `  {"k": <i>, "s": "v"},`.
fn manyLines(gpa: std.mem.Allocator, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "[\n");
    for (0..n) |i| try out.print(gpa, "  {{\"k\": {d}, \"s\": \"v\"}},\n", .{i});
    try out.appendSlice(gpa, "  0]\n");
    return out.toOwnedSlice(gpa);
}

/// Lines `first..end` of the buffer's text, as (start, end) offsets.
fn lineRanges(gpa: std.mem.Allocator, b: *const Buffer, first: usize, end: usize) ![]ts.Range {
    const text = try b.text.dupe(gpa, 0, b.len());
    defer gpa.free(text);
    var out: std.ArrayList(ts.Range) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    var at: usize = 0;
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (i >= first and i < end) try out.append(gpa, .{ .start = at, .end = at + line.len });
        at += line.len + 1;
    }
    return out.toOwnedSlice(gpa);
}

test "scrolling queries only the lines new to the view; the work is bounded by the view, not the file" {
    const gpa = testing.allocator;
    const doc = try manyLines(gpa, 20_000); // ~500 KB
    defer gpa.free(doc);
    var b = try Buffer.init(gpa, 1, doc);
    defer b.deinit();
    var s = try Syntax.init(.json(), &b);
    defer s.deinit();
    var h = try Highlighter.init(gpa, .json(), ts.highlights_json);
    defer h.deinit();
    var hl = Highlights.init(gpa, &h);
    defer hl.deinit();
    hl.show(s.tree.copy(), s.text.clone(), b.log.items.len);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const view = try lineRanges(gpa, &b, 5000, 5040);
    defer gpa.free(view);
    var bytes: usize = 0;
    for (view) |r| {
        bytes += r.end - r.start;
        const spans = try hl.line(arena.allocator(), &b, r.start, r.end);
        // `  {"k": 4999, "s": "v"},`: key, number, key, string.
        try testing.expectEqual(@as(usize, 4), spans.len);
        try testing.expectEqual(Style.number, spans[1].style);
    }
    try testing.expectEqual(bytes, hl.queried);
    // The same lines again: nothing queried.
    for (view) |r| _ = try hl.line(arena.allocator(), &b, r.start, r.end);
    try testing.expectEqual(bytes, hl.queried);
    // Ten lines down: the ten new ones only.
    const lower = try lineRanges(gpa, &b, 5010, 5050);
    defer gpa.free(lower);
    var new: usize = 0;
    for (lower[30..]) |r| new += r.end - r.start;
    for (lower) |r| _ = try hl.line(arena.allocator(), &b, r.start, r.end);
    try testing.expectEqual(bytes + new, hl.queried);
}

test "until the new tree is in, the old highlights move with the edits; typed text is plain" {
    const gpa = testing.allocator;
    var b = try Buffer.init(gpa, 1, "[1,\n \"s\"]");
    defer b.deinit();
    var s = try Syntax.init(.json(), &b);
    defer s.deinit();
    var h = try Highlighter.init(gpa, .json(), ts.highlights_json);
    defer h.deinit();
    var hl = Highlights.init(gpa, &h);
    defer hl.deinit();
    hl.show(s.tree.copy(), s.text.clone(), b.log.items.len);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    // `true, ` typed before `1`: the tree hasn't seen it.
    try b.edit(Buffer.local, &.{.{ .from = 1, .to = 1, .text = "true, " }}); // [true, 1,\n "s"]
    const first = try hl.line(arena.allocator(), &b, 0, 10);
    try testing.expectEqual(@as(usize, 1), first.len);
    try testing.expectEqual(Span{ .start = 7, .end = 8, .style = .number }, first[0]);
    const second = try hl.line(arena.allocator(), &b, 10, 15);
    try testing.expectEqualSlices(Span, &.{.{ .start = 11, .end = 14, .style = .string }}, second);

    // The new tree: `true` is a constant now.
    gpa.free(try s.update(gpa, &b));
    hl.show(s.tree.copy(), s.text.clone(), b.log.items.len);
    const again = try hl.line(arena.allocator(), &b, 0, 10);
    try testing.expectEqualSlices(Span, &.{ .{ .start = 1, .end = 5, .style = .constant }, .{ .start = 7, .end = 8, .style = .number } }, again);
}

test "every style's color reads on the background, dark and light (WCAG 4.5:1)" {
    for ([_]zui.Theme{ .dark, .light }) |theme| {
        for (std.enums.values(Style)) |style| {
            const c = color(style, theme.scheme) orelse continue;
            const ratio = zui.Theme.contrast(c, theme.colors.background);
            if (ratio < 4.5) {
                std.debug.print("{t} on {t}: {d:.2}\n", .{ style, theme.scheme, ratio });
                return error.TestUnexpectedResult;
            }
        }
    }
    // Plain text and variables take the theme's text color.
    try testing.expectEqual(@as(?zui.Color, null), color(.none, .dark));
    try testing.expectEqual(@as(?zui.Color, null), color(.variable, .light));
}

test "a line joined over a big deletion the tree hasn't seen costs its own length, not the deletion's" {
    const gpa = testing.allocator;
    const doc = try manyLines(gpa, 2000);
    defer gpa.free(doc);
    var b = try Buffer.init(gpa, 1, doc);
    defer b.deinit();
    var s = try Syntax.init(.json(), &b);
    defer s.deinit();
    var h = try Highlighter.init(gpa, .json(), ts.highlights_json);
    defer h.deinit();
    var hl = Highlights.init(gpa, &h);
    defer hl.deinit();
    hl.show(s.tree.copy(), s.text.clone(), b.log.items.len);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // From line 1's middle to line 1990's: one short line now.
    const lines = try lineRanges(gpa, &b, 1, 1991);
    defer gpa.free(lines);
    try b.edit(Buffer.local, &.{.{ .from = lines[0].start + 5, .to = lines[lines.len - 1].start + 5, .text = "" }});
    const line_len = lines[0].end - lines[0].start; // about the same as before
    _ = try hl.line(arena.allocator(), &b, lines[0].start, lines[0].start + line_len);
    try testing.expect(hl.queried <= 4 * line_len);
}
