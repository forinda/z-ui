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
const languages = @import("languages.zig");
const lexer = @import("lexer.zig");
const crash = @import("crash.zig");
const theme_mod = @import("../theme.zig");
const Theme = theme_mod.Theme;

const log = std.log.scoped(.syntax);

/// What a capture is drawn as: a style of the theme (`theme.zig`),
/// found once per capture by its name.
pub const Style = theme_mod.Style;
pub const plain = theme_mod.plain;

/// Bytes `start..end` of a text drawn as `style`.
pub const Span = struct { start: usize, end: usize, style: Style };

/// A predicate of a pattern, on a capture: `#eq?` with a string or
/// another capture, `#match?` (or `#lua-match?`, translated), `#any-of?`;
/// `not` for the `#not-` forms.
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

/// What a pattern's `#set!` directives say, for injections.
const Props = struct {
    /// `injection.language`: the language embedded, by name.
    language: ?[]const u8 = null,
    /// `injection.include-children`: the content's children are parsed
    /// with it, not left out.
    include_children: bool = false,
};

/// A query with its predicates compiled, for this file's evaluation.
const Compiled = struct {
    query: ts.Query,
    /// Per pattern; null when it is left out.
    predicates: []?[]Predicate,
    props: []Props,
    /// Patterns left out: a predicate we can't evaluate, or a regex ours
    /// doesn't take. Logged when made.
    disabled: usize = 0,

    fn init(gpa: std.mem.Allocator, language: ts.Language, source: []const u8) error{ OutOfMemory, InvalidQuery, TooBig }!Compiled {
        var query = try ts.Query.init(language, source, null);
        errdefer query.deinit();
        const n = query.patternCount();
        const props = try gpa.alloc(Props, n);
        errdefer gpa.free(props);
        @memset(props, .{});
        const predicates = try gpa.alloc(?[]Predicate, n);
        @memset(predicates, &.{});
        var cq: Compiled = .{ .query = query, .predicates = predicates, .props = props };
        errdefer freePredicates(gpa, predicates);
        for (predicates, props, 0..) |*slot, *pr, i| {
            slot.* = compile(gpa, &cq.query, @intCast(i), pr) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unsupported => blk: {
                    cq.disabled += 1;
                    break :blk null;
                },
            };
        }
        return cq;
    }

    fn deinit(cq: *Compiled, gpa: std.mem.Allocator) void {
        freePredicates(gpa, cq.predicates);
        gpa.free(cq.props);
        cq.query.deinit();
    }

    fn freePredicates(gpa: std.mem.Allocator, predicates: []?[]Predicate) void {
        for (predicates) |slot| if (slot) |list| {
            for (list) |p| freePredicate(gpa, p);
            gpa.free(list);
        };
        gpa.free(predicates);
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

    /// Pattern `pattern`'s predicates (and its directives into `props`),
    /// or `Unsupported`.
    fn compile(gpa: std.mem.Allocator, q: *const ts.Query, pattern: u32, props: *Props) error{ OutOfMemory, Unsupported }![]Predicate {
        const steps = q.predicates(pattern);
        var out: std.ArrayList(Predicate) = .empty;
        errdefer {
            for (out.items) |p| freePredicate(gpa, p);
            out.deinit(gpa);
        }
        var i: usize = 0;
        while (i < steps.len) {
            var end = i;
            while (end < steps.len and q.step(steps[end]) != .done) end += 1;
            const args = steps[i..end];
            i = end + 1;
            if (args.len == 0 or q.step(args[0]) != .string) return error.Unsupported;
            const name = q.step(args[0]).string;
            if (std.mem.eql(u8, name, "set!")) {
                // Injections' settings; others (`priority`) don't change
                // what's drawn here.
                if (args.len >= 2 and q.step(args[1]) == .string) {
                    const key = q.step(args[1]).string;
                    if (std.mem.eql(u8, key, "injection.language") and args.len == 3 and q.step(args[2]) == .string)
                        props.language = q.step(args[2]).string
                    else if (std.mem.eql(u8, key, "injection.include-children"))
                        props.include_children = true;
                }
                continue;
            }
            if (std.mem.endsWith(u8, name, "!")) continue; // other directives
            const not = std.mem.startsWith(u8, name, "not-");
            const base = if (not) name[4..] else name;
            if (args.len < 3 or q.step(args[1]) != .capture) return unsupported(pattern, name);
            const capture = q.step(args[1]).capture;
            const lua = std.mem.eql(u8, base, "lua-match?");
            const p: Predicate = if (std.mem.eql(u8, base, "eq?") and args.len == 3) .{ .not = not, .capture = capture, .arg = switch (q.step(args[2])) {
                .capture => |other| .{ .capture = other },
                .string => |str| .{ .string = str },
                .done => unreachable,
            } } else if ((lua or std.mem.eql(u8, base, "match?")) and args.len == 3 and q.step(args[2]) == .string) blk: {
                const source = q.step(args[2]).string;
                const pattern_text = if (lua) luaToRegex(gpa, source) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Unsupported => {
                        log.warn("highlights pattern {d} left out: Lua pattern {s} has no regex", .{ pattern, source });
                        return error.Unsupported;
                    },
                } else source;
                defer if (lua) gpa.free(pattern_text);
                const re = try gpa.create(Regex);
                errdefer gpa.destroy(re);
                re.* = Regex.compile(gpa, pattern_text, null) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        log.warn("highlights pattern {d} left out: regex {s}: {t}", .{ pattern, pattern_text, e });
                        return error.Unsupported;
                    },
                };
                break :blk .{ .not = not, .capture = capture, .arg = .{ .regex = re } };
            } else if (std.mem.eql(u8, base, "any-of?")) blk: {
                const list = try gpa.alloc([]const u8, args.len - 2);
                for (args[2..], list) |a, *slot| switch (q.step(a)) {
                    .string => |str| slot.* = str,
                    else => {
                        gpa.free(list);
                        return unsupported(pattern, name);
                    },
                };
                break :blk .{ .not = not, .capture = capture, .arg = .{ .any_of = list } };
            } else return unsupported(pattern, name);
            errdefer freePredicate(gpa, p);
            try out.append(gpa, p);
        }
        return out.toOwnedSlice(gpa);
    }

    fn unsupported(pattern: u32, name: []const u8) error{Unsupported} {
        log.warn("query pattern {d} left out: #{s} not supported", .{ pattern, name });
        return error.Unsupported;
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
};

// ponytail: a predicate reads its node's text whole, every time; a
// capture over a huge node (a 10 MB string) under `#match?` reads it per
// frame. Reading only what the regex needs (a rope haystack) or caching
// per node would bound it.
fn nodeText(a: std.mem.Allocator, text: *const Rope, n: ts.Node) error{OutOfMemory}![]const u8 {
    const end = @min(n.end(), text.len());
    return text.dupe(a, @min(n.start(), end), end);
}

/// A Lua pattern (nvim queries' `#lua-match?`) as a regex for ours, with
/// Lua's meaning: classes are ASCII (`%d` is `[0-9]`), `.` is any byte,
/// `-` is a lazy `*`; a quantifier repeats one character class only and
/// is literal elsewhere (after `)`); in a set, `]` first and `-` next to
/// a class or an end are literal. Regex syntax Lua takes literally (`|`,
/// `{`, `}`, `\`) is escaped. `%b`, `%f` and back references have no
/// regex: `Unsupported`.
/// Lua patterns: https://www.lua.org/manual/5.4/manual.html#6.4.1
fn luaToRegex(gpa: std.mem.Allocator, lua: []const u8) error{ OutOfMemory, Unsupported }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    // Outside a set: whether the last item was one character class, the
    // only thing a quantifier repeats.
    var single = false;
    var i: usize = 0;
    while (i < lua.len) : (i += 1) {
        const ch = lua[i];
        switch (ch) {
            '%' => {
                i += 1;
                if (i >= lua.len) return error.Unsupported;
                const k = lua[i];
                if (std.ascii.isAlphabetic(k)) {
                    try out.appendSlice(gpa, if (std.ascii.isUpper(k)) "[^" else "[");
                    try out.appendSlice(gpa, try luaClass(k));
                    try out.append(gpa, ']');
                } else if (std.ascii.isDigit(k)) {
                    return error.Unsupported; // back references
                } else try escaped(gpa, &out, k);
                single = true;
            },
            '[' => {
                i = try luaSet(gpa, &out, lua, i);
                single = true;
            },
            '*', '+', '?', '-' => {
                if (single) {
                    try out.appendSlice(gpa, if (ch == '-') "*?" else &.{ch});
                } else try out.appendSlice(gpa, &.{ '\\', ch });
                single = false;
            },
            '.' => {
                try out.appendSlice(gpa, "(?s:.)");
                single = true;
            },
            '^' => {
                try out.appendSlice(gpa, if (i == 0) "^" else "\\^");
                single = i != 0;
            },
            '$' => {
                try out.appendSlice(gpa, if (i == lua.len - 1) "$" else "\\$");
                single = i != lua.len - 1;
            },
            '(', ')' => {
                try out.append(gpa, ch);
                single = false;
            },
            else => {
                try escaped(gpa, &out, ch);
                single = true;
            },
        }
    }
    return out.toOwnedSlice(gpa);
}

/// The set opening at `lua[open]` (a `[`), as a regex class; returns the
/// index of its closing `]`.
fn luaSet(gpa: std.mem.Allocator, out: *std.ArrayList(u8), lua: []const u8, open: usize) error{ OutOfMemory, Unsupported }!usize {
    try out.append(gpa, '[');
    var i = open + 1;
    if (i < lua.len and lua[i] == '^') {
        try out.append(gpa, '^');
        i += 1;
    }
    const first = i;
    // Whether the last item was a class (`%a`): no range from it.
    var after_class = false;
    while (i < lua.len) : (i += 1) {
        const ch = lua[i];
        if (ch == ']' and i != first) {
            try out.append(gpa, ']');
            return i;
        }
        if (ch == '%') {
            i += 1;
            if (i >= lua.len) return error.Unsupported;
            const k = lua[i];
            if (std.ascii.isAlphabetic(k)) {
                if (std.ascii.isUpper(k)) return error.Unsupported; // a negated class in a set
                try out.appendSlice(gpa, try luaClass(k));
                after_class = true;
            } else {
                try escaped(gpa, out, k);
                after_class = false;
            }
            continue;
        }
        if (ch == '-' and (i == first or after_class or i + 1 >= lua.len or lua[i + 1] == ']')) {
            try out.appendSlice(gpa, "\\-");
        } else if (ch == '-') {
            try out.append(gpa, '-');
        } else try escaped(gpa, out, ch);
        after_class = false;
    }
    return error.Unsupported; // unclosed
}

/// Lua class letter `k` (either case) as the inside of a regex class.
fn luaClass(k: u8) error{Unsupported}![]const u8 {
    return switch (std.ascii.toLower(k)) {
        'a' => "A-Za-z",
        'd' => "0-9",
        'l' => "a-z",
        'u' => "A-Z",
        'w' => "A-Za-z0-9",
        'x' => "0-9A-Fa-f",
        's' => " \\t\\n\\r\\f\\v",
        'p' => "!-/:-@\\[-`{-~",
        'c' => "\\x00-\\x1f\\x7f",
        else => error.Unsupported, // %b, %f, %g...
    };
}

/// Literal character `ch`, escaped when it means something to our regex.
fn escaped(gpa: std.mem.Allocator, out: *std.ArrayList(u8), ch: u8) error{OutOfMemory}!void {
    if (std.mem.indexOfScalar(u8, "\\.^$|?*+()[]{}-", ch) != null) try out.append(gpa, '\\');
    try out.append(gpa, ch);
}

/// Another language embedded in a tree: `language` over `ranges`.
const Injection = struct {
    language: *const languages.Language,
    /// The content node's bytes, its named children left out (unless the
    /// pattern says to include them): sorted, not empty.
    ranges: []const ts.Range,
};

/// A language's compiled queries.
pub const Highlighter = struct {
    gpa: std.mem.Allocator,
    highlights: Compiled,
    /// Per capture index, in `theme`'s styles; null paints nothing.
    styles: []?Style,
    theme: *const Theme,
    injections: ?Compiled = null,
    /// Where several patterns capture one node, the last written wins
    /// (nvim-treesitter's queries), else the first (tree-sitter's own).
    later_wins: bool = false,
    /// Patterns left out of the highlights query.
    disabled: usize = 0,

    pub const Options = struct { injections: []const u8 = "", later_wins: bool = false, theme: *const Theme = &Theme.dark };

    /// Compiles `source` (a highlights.scm) for `language`. A pattern
    /// with a predicate it can't evaluate is left out, not the query.
    pub fn init(gpa: std.mem.Allocator, language: ts.Language, source: []const u8) error{ OutOfMemory, InvalidQuery, TooBig }!Highlighter {
        return initWith(gpa, language, source, .{});
    }

    /// A known language's queries, its captures styled by `theme`.
    pub fn of(gpa: std.mem.Allocator, l: *const languages.Language, theme: *const Theme) error{ OutOfMemory, InvalidQuery, TooBig }!Highlighter {
        return initWith(gpa, l.grammar(), l.highlights, .{ .injections = l.injections, .later_wins = l.later_wins, .theme = theme });
    }

    pub fn initWith(gpa: std.mem.Allocator, language: ts.Language, source: []const u8, options: Options) error{ OutOfMemory, InvalidQuery, TooBig }!Highlighter {
        var highlights = try Compiled.init(gpa, language, source);
        errdefer highlights.deinit(gpa);
        const styles = try gpa.alloc(?Style, highlights.query.captureCount());
        errdefer gpa.free(styles);
        for (styles, 0..) |*st, i| st.* = options.theme.resolve(highlights.query.captureName(@intCast(i)));
        const injections: ?Compiled = if (options.injections.len > 0) try Compiled.init(gpa, language, options.injections) else null;
        return .{ .gpa = gpa, .highlights = highlights, .styles = styles, .theme = options.theme, .injections = injections, .later_wins = options.later_wins, .disabled = highlights.disabled };
    }

    pub fn deinit(h: *Highlighter) void {
        h.highlights.deinit(h.gpa);
        if (h.injections) |*q| q.deinit(h.gpa);
        h.gpa.free(h.styles);
    }

    /// Appends to `out` the spans of `text` (what `tree` was parsed from)
    /// within bytes `from..to`: sorted, not overlapping, cut to the
    /// range. Where captures overlap, the smaller node wins; on the same
    /// node, the pattern written first (or last: `later_wins`).
    pub fn spans(h: *const Highlighter, gpa: std.mem.Allocator, tree: *const ts.Tree, text: *const Rope, from: usize, to: usize, out: *std.ArrayList(Span)) error{OutOfMemory}!void {
        const end = @min(to, text.len());
        if (from >= end) return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const buf = try arena.allocator().alloc(?Style, end - from);
        @memset(buf, null);
        try h.paint(arena.allocator(), tree, text, from, buf);
        try appendSpans(gpa, from, buf, out);
    }

    /// Paints `tree`'s captures over `paint` (bytes `from..` of `text`):
    /// smaller nodes over larger ones; a capture styled `none` paints
    /// plain, one with no style leaves what's there.
    fn paint(h: *const Highlighter, a: std.mem.Allocator, tree: *const ts.Tree, text: *const Rope, from: usize, paint_: []?Style) error{OutOfMemory}!void {
        const end = from + paint_.len;
        const Hit = struct { start: usize, end: usize, style: Style, pattern: u32 };
        var hits: std.ArrayList(Hit) = .empty;
        var cursor = ts.QueryCursor.init();
        defer cursor.deinit();
        cursor.setByteRange(from, end);
        cursor.exec(&h.highlights.query, tree.root());
        while (cursor.nextMatch()) |m| {
            const preds = h.highlights.predicates[m.pattern] orelse continue;
            if (!try Compiled.holds(a, preds, m, text)) continue;
            for (0..m.captures.len) |i| {
                const cap = m.capture(i);
                const style = h.styles[cap.index] orelse continue;
                if (@max(cap.node.start(), from) >= @min(cap.node.end(), end)) continue;
                try hits.append(a, .{ .start = cap.node.start(), .end = cap.node.end(), .style = style, .pattern = m.pattern });
            }
        }
        // Larger nodes first; on one node, the winning pattern last.
        const Order = struct {
            later_wins: bool,
            fn less(o: @This(), x: Hit, y: Hit) bool {
                const xl = x.end - x.start;
                const yl = y.end - y.start;
                if (xl != yl) return xl > yl;
                return if (o.later_wins) x.pattern < y.pattern else x.pattern > y.pattern;
            }
        };
        std.mem.sort(Hit, hits.items, Order{ .later_wins = h.later_wins }, Order.less);
        for (hits.items) |hit| @memset(paint_[@max(hit.start, from) - from .. @min(hit.end, end) - from], hit.style);
    }

    /// The injections whose content overlaps bytes `from..to`, in `a`.
    /// Content in a language swala doesn't have is left out.
    fn injectionsIn(h: *const Highlighter, a: std.mem.Allocator, tree: *const ts.Tree, text: *const Rope, from: usize, to: usize) error{OutOfMemory}![]const Injection {
        const q = &(h.injections orelse return &.{});
        var out: std.ArrayList(Injection) = .empty;
        var cursor = ts.QueryCursor.init();
        defer cursor.deinit();
        cursor.setByteRange(from, to);
        cursor.exec(&q.query, tree.root());
        while (cursor.nextMatch()) |m| {
            const preds = q.predicates[m.pattern] orelse continue;
            if (!try Compiled.holds(a, preds, m, text)) continue;
            const props = q.props[m.pattern];
            var name: ?[]const u8 = props.language;
            var content: ?ts.Node = null;
            for (0..m.captures.len) |i| {
                const cap = m.capture(i);
                const cname = q.query.captureName(cap.index);
                if (std.mem.eql(u8, cname, "injection.content")) content = cap.node;
                if (std.mem.eql(u8, cname, "injection.language")) name = try nodeText(a, text, cap.node);
            }
            const node = content orelse continue;
            const language = languages.byName(name orelse continue) orelse continue;
            var ranges: std.ArrayList(ts.Range) = .empty;
            var at = node.start();
            // Named children only: a grammar can also put the content's
            // own punctuation in as anonymous tokens (Markdown's blocks do).
            if (!props.include_children) for (0..node.namedChildCount()) |i| {
                const child = node.namedChild(i).?;
                if (child.start() > at) try ranges.append(a, .{ .start = at, .end = child.start() });
                at = @max(at, child.end());
            };
            if (node.end() > at) try ranges.append(a, .{ .start = at, .end = node.end() });
            if (ranges.items.len == 0) continue;
            try out.append(a, .{ .language = language, .ranges = ranges.items });
        }
        return out.items;
    }
};

/// Runs of `paint` (bytes `from..`) with a style other than plain.
fn appendSpans(gpa: std.mem.Allocator, from: usize, paint: []const ?Style, out: *std.ArrayList(Span)) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i < paint.len) {
        var j = i + 1;
        while (j < paint.len and paint[j] == paint[i]) j += 1;
        if (paint[i]) |style| if (style != plain) try out.append(gpa, .{ .start = from + i, .end = from + j, .style = style });
        i = j;
    }
}

/// Each known language's highlighter and parser, made when first asked
/// for: the host language's, and those embedded in it.
pub const Set = struct {
    gpa: std.mem.Allocator,
    /// What captures are drawn as; outlives the set.
    theme: *const Theme,
    /// Crash flags (#259): embedded languages are parsed with theirs up,
    /// and not at all if it was left up; null: none kept.
    flags: ?*crash.Flags = null,
    /// Per language: its flag was up when the set first asked.
    crashed: [languages.all.len]?bool = @splat(null),
    highlighters: [languages.all.len]?Highlighter = @splat(null),
    parsers: [languages.all.len]?ts.Parser = @splat(null),

    pub fn init(gpa: std.mem.Allocator, theme: *const Theme) Set {
        return .{ .gpa = gpa, .theme = theme };
    }

    pub fn deinit(set: *Set) void {
        for (&set.highlighters) |*h| if (h.*) |*x| x.deinit();
        for (&set.parsers) |*p| if (p.*) |*x| x.deinit();
    }

    fn index(l: *const languages.Language) usize {
        for (languages.all, 0..) |x, i| if (x == l) return i;
        unreachable; // only languages.all's
    }

    pub fn highlighter(set: *Set, l: *const languages.Language) error{ OutOfMemory, InvalidQuery, TooBig }!*Highlighter {
        const slot = &set.highlighters[index(l)];
        if (slot.* == null) slot.* = try Highlighter.of(set.gpa, l, set.theme);
        return &slot.*.?;
    }

    /// Whether `l`'s grammar crashed swala last time it ran (asked once).
    pub fn isCrashed(set: *Set, l: *const languages.Language) bool {
        const slot = &set.crashed[index(l)];
        if (slot.* == null) {
            slot.* = if (set.flags) |f| f.crashed(l.names[0]) else false;
            if (slot.*.?) log.warn("{s}: its grammar crashed swala last time; colored by a lexer until {s}/crashed-{s}-* is deleted", .{ l.names[0], set.flags.?.path, l.names[0] });
        }
        return slot.*.?;
    }

    fn parser(set: *Set, l: *const languages.Language) error{IncompatibleLanguage}!*ts.Parser {
        const slot = &set.parsers[index(l)];
        if (slot.* == null) slot.* = try ts.Parser.init(l.grammar());
        return &slot.*.?;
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
///
/// Languages embedded in the text (Markdown's inline text, a fenced code
/// block) are parsed when a line shows some of them, over just their
/// bytes (`ts_parser_set_included_ranges`), kept until the next tree,
/// and painted over the host's highlights.
// ponytail: embedded parses run on the UI thread, whole (a fenced block
// of thousands of lines is parsed whole when one of them shows); moving
// them to the worker, or reusing them across trees, would bound it.
pub const Highlights = struct {
    gpa: std.mem.Allocator,
    set: *Set,
    language: *const languages.Language,
    tree: ?ts.Tree = null,
    /// What `tree` was parsed from, and the buffer's log length then.
    text: ?Rope = null,
    ops: usize = 0,
    /// Spans of the lines asked for since the last change, by range.
    cache: std.AutoHashMapUnmanaged(ts.Range, []Span) = .empty,
    /// The buffer's log length the cache is for.
    cache_ops: usize = 0,
    /// Embedded languages' trees, for `tree`.
    injected: std.AutoHashMapUnmanaged(InjectedKey, ts.Tree) = .empty,
    /// Bytes queried, all told (tests).
    queried: usize = 0,
    /// Colored by the language's lexer instead (`useLexer`).
    lexing: bool = false,

    const InjectedKey = struct { language: usize, start: usize, end: usize };

    /// Lines kept at most; past it the cache starts over.
    const max_lines = 4096;
    /// Languages in languages in languages: no deeper.
    const max_depth = 3;

    pub fn init(gpa: std.mem.Allocator, set: *Set, language: *const languages.Language) Highlights {
        return .{ .gpa = gpa, .set = set, .language = language };
    }

    pub fn deinit(hl: *Highlights) void {
        hl.clear();
        hl.cache.deinit(hl.gpa);
        hl.clearInjected();
        hl.injected.deinit(hl.gpa);
        if (hl.tree) |*t| t.deinit();
        if (hl.text) |*t| t.deinit();
    }

    fn clear(hl: *Highlights) void {
        var it = hl.cache.valueIterator();
        while (it.next()) |v| hl.gpa.free(v.*);
        hl.cache.clearRetainingCapacity();
    }

    fn clearInjected(hl: *Highlights) void {
        var it = hl.injected.valueIterator();
        while (it.next()) |t| t.deinit();
        hl.injected.clearRetainingCapacity();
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
        hl.clearInjected();
    }

    /// Colors with the language's lexer from now on, not a tree: the
    /// parser gave up, or isn't to be trusted (#259).
    pub fn useLexer(hl: *Highlights) void {
        if (hl.tree) |*t| t.deinit();
        if (hl.text) |*t| t.deinit();
        hl.tree = null;
        hl.text = null;
        hl.clear();
        hl.clearInjected();
        hl.lexing = true;
    }

    /// Hands `bg` the buffer's new edits and shows its latest tree, if a
    /// new one is in; once `bg` gives up, the lexer. Call once a frame,
    /// before drawing.
    pub fn follow(hl: *Highlights, bg: *Background, buffer: *const Buffer) void {
        if (hl.lexing) return;
        if (bg.gaveUp() != .no) return hl.useLexer();
        bg.submit(buffer);
        if (bg.take()) |p| {
            hl.gpa.free(p.changed);
            hl.show(p.tree, p.text, p.ops);
        }
    }

    /// The spans of bytes `from..to` of `buffer`'s text (a line, or the
    /// part of it drawn), in `buffer`'s offsets, sorted; in `arena`.
    pub fn line(hl: *Highlights, arena: std.mem.Allocator, buffer: *const Buffer, from: usize, to: usize) error{OutOfMemory}![]const Span {
        if (hl.lexing) return hl.lexed(arena, buffer, from, to);
        const tree = &(hl.tree orelse return &.{});
        const text = &hl.text.?;
        const host = hl.set.highlighter(hl.language) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{}, // a vendored query that doesn't compile: tests catch it
        };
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
            const end = @min(piece.end, text.len());
            if (piece.start >= end) continue;
            const paint = try arena.alloc(?Style, end - piece.start);
            @memset(paint, null);
            try hl.paintLayer(arena, host, tree, piece.start, paint, 0);
            try appendSpans(hl.gpa, piece.start, paint, &found);
            hl.queried += end - piece.start;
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

    /// Bytes `from..to` of `buffer` colored by the lexer, in `arena`.
    /// Lexed from their line's start (a quote or `//` left of a view
    /// scrolled right still counts), at most `max_lexed` bytes before
    /// `from` and after it: a line of a file with no newlines can be the
    /// whole file. Cheap, so not cached.
    fn lexed(hl: *Highlights, arena: std.mem.Allocator, buffer: *const Buffer, from: usize, to: usize) error{OutOfMemory}![]const Span {
        const text = &buffer.text;
        const end = @min(to, text.len(), from +| max_lexed);
        if (from >= end) return &.{};
        const before = from -| max_lexed;
        var bytes = try text.dupe(arena, before, end);
        var start = before;
        if (std.mem.lastIndexOfScalar(u8, bytes[0 .. from - before], '\n')) |nl| {
            bytes = bytes[nl + 1 ..];
            start = before + nl + 1;
        }
        var toks: std.ArrayList(lexer.Token) = .empty;
        try lexer.lex(arena, &hl.language.lexer, bytes, &toks);
        var out: std.ArrayList(Span) = .empty;
        for (toks.items) |t| {
            const s = @max(start + t.start, from);
            const e = @min(start + t.end, end);
            if (s >= e) continue;
            const style = hl.set.theme.resolve(t.name) orelse continue;
            if (style == plain) continue;
            try out.append(arena, .{ .start = s, .end = e, .style = style });
        }
        return out.items;
    }

    const max_lexed = 64 * 1024;

    /// Paints `h`'s highlights of `tree` over `paint` (bytes `from..` of
    /// the text), then the languages embedded there over them.
    fn paintLayer(hl: *Highlights, a: std.mem.Allocator, h: *const Highlighter, tree: *const ts.Tree, from: usize, paint: []?Style, depth: usize) error{OutOfMemory}!void {
        const text = &hl.text.?;
        try h.paint(a, tree, text, from, paint);
        if (depth + 1 >= max_depth) return;
        const end = from + paint.len;
        for (try h.injectionsIn(a, tree, text, from, end)) |inj| {
            const inner = hl.set.highlighter(inj.language) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const t = hl.injectedTree(inj) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            // Range by range: the bytes between them are the host's.
            for (inj.ranges) |r| {
                const s = @max(from, r.start);
                const e = @min(end, r.end);
                if (s >= e) continue;
                try hl.paintLayer(a, inner, t, s, paint[s - from .. e - from], depth + 1);
            }
        }
    }

    /// `inj`'s tree: parsed now, or kept from before (same tree).
    fn injectedTree(hl: *Highlights, inj: Injection) (error{ OutOfMemory, TooBig, IncompatibleLanguage, Crashed } || ts.Parser.Error)!*const ts.Tree {
        const key: InjectedKey = .{ .language = Set.index(inj.language), .start = inj.ranges[0].start, .end = inj.ranges[inj.ranges.len - 1].end };
        if (hl.injected.getPtr(key)) |t| return t;
        if (hl.set.isCrashed(inj.language)) return error.Crashed;
        const p = try hl.set.parser(inj.language);
        try p.setIncludedRanges(hl.gpa, inj.ranges);
        defer p.setIncludedRanges(hl.gpa, &.{}) catch {};
        const name = inj.language.names[0];
        if (hl.set.flags) |f| f.enter(name);
        const parsed = p.parse(&hl.text.?, null);
        if (hl.set.flags) |f| f.leave(name);
        var t = try parsed;
        errdefer t.deinit();
        try hl.injected.put(hl.gpa, key, t);
        return hl.injected.getPtr(key).?;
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

/// The dark theme's style named `name`.
fn styleNamed(name: []const u8) Style {
    return Theme.dark.resolve(name).?;
}

fn parse(text: []const u8) !struct { tree: ts.Tree, rope: Rope } {
    var p = try ts.Parser.init(.json());
    defer p.deinit();
    var rope = try Rope.init(testing.allocator, text);
    errdefer rope.deinit();
    return .{ .tree = try p.parse(&rope, null), .rope = rope };
}

/// Spans as "text:style" words, for readable expectations.
fn describe(gpa: std.mem.Allocator, theme: *const Theme, text: []const u8, spans: []const Span) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (spans, 0..) |s, i| {
        if (i > 0) try out.append(gpa, ' ');
        try out.print(gpa, "{s}:{s}", .{ text[s.start..s.end], theme.nameOf(s.style) });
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
    const got = try describe(gpa, h.theme, text, spans.items);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

test "JSON: keys, strings, escapes, numbers and constants; the innermost capture wins" {
    var h = try Highlighter.init(testing.allocator, .json(), ts.highlights_json);
    defer h.deinit();
    const text = "{\"a\": [1, true, \"s\\n\", null]}";
    // The key is both @string.special.key and @string: the first pattern
    // wins. The escape is inside the string: the smaller node wins.
    try expectSpans(&h, text, 0, text.len, "\"a\":property 1:number true:constant \"s:string \\n:escape \":string null:constant");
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
        \\((string) @keyword (#unknown-match? @keyword "^x"))
        \\((string) @function (#match? @function "(unclosed"))
        \\((string) @string (#set! priority 105))
        \\(number) @number
    );
    defer h.deinit();
    try testing.expectEqual(@as(usize, 2), h.disabled);
    try expectSpans(&h, "[\"x\", 1]", 0, 8, "\"x\":string 1:number");
}

test "Lua patterns (#lua-match?) become regexes" {
    const gpa = testing.allocator;
    for ([_][2][]const u8{
        .{ "^[A-Z][A-Z_0-9]+$", "^[A-Z][A-Z_0-9]+$" },
        .{ "^//!", "^//!" },
        .{ "%d+%.%a", "[0-9]+\\.[A-Za-z]" },
        .{ "[%a_][%w_]*", "[A-Za-z_][A-Za-z0-9_]*" },
        .{ "a-b", "a*?b" },
        .{ "100%%", "100%" },
        .{ "x|y{2}\\", "x\\|y\\{2\\}\\\\" },
        .{ "[^%s]", "[^ \\t\\n\\r\\f\\v]" },
        .{ "[%]x]", "[\\]x]" },
        // Lua's `.` is any byte, newlines too.
        .{ "a.b", "a(?s:.)b" },
        // `-` after a class in a set, or at either end of it, is literal.
        .{ "[%w-_]", "[A-Za-z0-9\\-_]" },
        .{ "[-a]", "[\\-a]" },
        // `]` first in a set is literal.
        .{ "[]a-]", "[\\]a\\-]" },
        .{ "[^]a]", "[^\\]a]" },
        // Quantifiers repeat one character class only; elsewhere literal.
        .{ "(ab)*", "(ab)\\*" },
        .{ "(a)-", "(a)\\-" },
        .{ "^*", "^\\*" },
        .{ "(+)", "(\\+)" },
    }) |pair| {
        const got = try luaToRegex(gpa, pair[0]);
        defer gpa.free(got);
        try testing.expectEqualStrings(pair[1], got);
        var re = try Regex.compile(gpa, got, null);
        re.deinit(gpa);
    }
    // No regex for balanced pairs or frontiers.
    try testing.expectError(error.Unsupported, luaToRegex(gpa, "%b()"));
    try testing.expectError(error.Unsupported, luaToRegex(gpa, "%f[%w]"));
}

fn expectSpansIn(set: *Set, lang: *const languages.Language, text: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    var b = try Buffer.init(gpa, 1, text);
    defer b.deinit();
    var p = try ts.Parser.init(lang.grammar());
    defer p.deinit();
    var rope = b.snapshot();
    const tree = try p.parse(&rope, null);
    var hl = Highlights.init(gpa, set, lang);
    defer hl.deinit();
    hl.show(tree, rope, b.log.items.len);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const spans = try hl.line(arena.allocator(), &b, 0, text.len);
    const got = try describe(gpa, set.theme, text, spans);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

test "Zig: later patterns win (nvim's queries), #lua-match? patterns work" {
    var set = Set.init(testing.allocator, &Theme.dark);
    defer set.deinit();
    try expectSpansIn(&set, &languages.zig,
        \\//! Top.
        \\const MAX = 4;
        \\const Point = struct {};
    , "//! Top.:comment const:keyword MAX:constant =:operator 4:number ;:punctuation const:keyword Point:type =:operator struct:keyword {};:punctuation");
}

test "Markdown: an embedded language doesn't paint the host's bytes it skips (a quote's markers)" {
    var set = Set.init(testing.allocator, &Theme.dark);
    defer set.deinit();
    // Emphasis over two lines of a quote: the inline parse skips the
    // second `> `, which stays the block grammar's punctuation.
    try expectSpansIn(&set, &languages.markdown, "> some *emph\n> asis* text\n", "> :punctuation *:punctuation emph\n:emphasis > :punctuation asis:emphasis *:punctuation");
}

test "Markdown: inline text and fenced code are highlighted in their own languages (injections)" {
    var set = Set.init(testing.allocator, &Theme.dark);
    defer set.deinit();
    try expectSpansIn(&set, &languages.markdown,
        \\# Title
        \\
        \\Some *em* and `x`.
        \\
        \\```json
        \\{"a": 1}
        \\```
        \\
    , "#:punctuation Title:heading *:punctuation em:emphasis *:punctuation `:punctuation x:literal `:punctuation ```:punctuation json\n:literal \"a\":property 1:number ```:punctuation \n:literal");
}

test "a theme's own capture names change what's drawn: precompiled per theme" {
    const blue: zui.Theme.TokenStyle = .{ .color = .hex(0x0000ff) };
    const mine: Theme = .{ .ui = .dark, .rules = &.{.{ .name = "string.special.key", .style = blue }} };
    var h = try Highlighter.initWith(testing.allocator, .json(), ts.highlights_json, .{ .theme = &mine });
    defer h.deinit();
    try expectSpans(&h, "{\"a\": 1}", 0, 8, "\"a\":string.special.key 1:number");
    // Every capture named so is drawn in the rule's style.
    for (h.styles, 0..) |st, i| if (std.mem.eql(u8, h.highlights.query.captureName(@intCast(i)), "string.special.key")) {
        try testing.expectEqual(blue, mine.style(st.?).?);
    };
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
    var set = Set.init(gpa, &Theme.dark);
    defer set.deinit();
    var hl = Highlights.init(gpa, &set, &languages.json);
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
        try testing.expectEqualStrings("number", Theme.dark.nameOf(spans[1].style));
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
    var set = Set.init(gpa, &Theme.dark);
    defer set.deinit();
    var hl = Highlights.init(gpa, &set, &languages.json);
    defer hl.deinit();
    hl.show(s.tree.copy(), s.text.clone(), b.log.items.len);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    // `true, ` typed before `1`: the tree hasn't seen it.
    try b.edit(Buffer.local, &.{.{ .from = 1, .to = 1, .text = "true, " }}); // [true, 1,\n "s"]
    const first = try hl.line(arena.allocator(), &b, 0, 10);
    try testing.expectEqual(@as(usize, 1), first.len);
    try testing.expectEqual(Span{ .start = 7, .end = 8, .style = styleNamed("number") }, first[0]);
    const second = try hl.line(arena.allocator(), &b, 10, 15);
    try testing.expectEqualSlices(Span, &.{.{ .start = 11, .end = 14, .style = styleNamed("string") }}, second);

    // The new tree: `true` is a constant now.
    gpa.free(try s.update(gpa, &b));
    hl.show(s.tree.copy(), s.text.clone(), b.log.items.len);
    const again = try hl.line(arena.allocator(), &b, 0, 10);
    const constant = Theme.dark.resolve("constant").?;
    const number = Theme.dark.resolve("number").?;
    try testing.expectEqualSlices(Span, &.{ .{ .start = 1, .end = 5, .style = constant }, .{ .start = 7, .end = 8, .style = number } }, again);
}

test "a line joined over a big deletion the tree hasn't seen costs its own length, not the deletion's" {
    const gpa = testing.allocator;
    const doc = try manyLines(gpa, 2000);
    defer gpa.free(doc);
    var b = try Buffer.init(gpa, 1, doc);
    defer b.deinit();
    var s = try Syntax.init(.json(), &b);
    defer s.deinit();
    var set = Set.init(gpa, &Theme.dark);
    defer set.deinit();
    var hl = Highlights.init(gpa, &set, &languages.json);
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

test "without a parser, lines are colored by the language's lexer" {
    const gpa = testing.allocator;
    var set = Set.init(gpa, &Theme.dark);
    defer set.deinit();
    var b = try Buffer.init(gpa, 1, "const s = \"hi\"; // 42\n");
    defer b.deinit();
    var hl = Highlights.init(gpa, &set, &languages.zig);
    defer hl.deinit();
    hl.useLexer();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const spans = try hl.line(arena.allocator(), &b, 0, b.text.len());
    const got = try describe(gpa, set.theme, "const s = \"hi\"; // 42\n", spans);
    defer gpa.free(got);
    try testing.expectEqualStrings("\"hi\":string // 42:comment", got);
}

test "when the worker gives up (a text over the cap), follow switches to the lexer" {
    const gpa = testing.allocator;
    var set = Set.init(gpa, &Theme.dark);
    defer set.deinit();
    var b = try Buffer.init(gpa, 1, "[\"a\", 1]");
    defer b.deinit();
    const bg = try Background.startOptions(gpa, testing.io, .json(), &b, null, .{ .max_bytes = 4 });
    defer bg.stop();
    var hl = Highlights.init(gpa, &set, &languages.json);
    defer hl.deinit();
    try bg.waitIdle();
    hl.follow(bg, &b);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const spans = try hl.line(arena.allocator(), &b, 0, 8);
    const got = try describe(gpa, set.theme, "[\"a\", 1]", spans);
    defer gpa.free(got);
    try testing.expectEqualStrings("\"a\":string 1:number", got);
}

test "an embedded language whose grammar crashed swala isn't parsed; one that's fine is, its flag up meanwhile" {
    if (!@import("crash.zig").Flags.supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const doc = "```json\n{\"a\": 1}\n```\n";
    // json crashed last time: the block stays plain.
    // (pid 99999999: past Linux's pid_max, so never running.)
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "crashed-json-99999999", .data = "" });
    var flags: crash.Flags = .init(testing.io, tmp.dir);
    var set = Set.init(gpa, &Theme.dark);
    set.flags = &flags;
    defer set.deinit();
    try expectSpansIn(&set, &languages.markdown, doc, "```:punctuation json\n:literal ```:punctuation \n:literal");
    // Not any more: parsed, and the flag is down after.
    try tmp.dir.deleteFile(testing.io, "crashed-json-99999999");
    var flags2: crash.Flags = .init(testing.io, tmp.dir);
    var set2 = Set.init(gpa, &Theme.dark);
    set2.flags = &flags2;
    defer set2.deinit();
    try expectSpansIn(&set2, &languages.markdown, doc, "```:punctuation json\n:literal \"a\":property 1:number ```:punctuation \n:literal");
    try testing.expect(!flags2.crashed("json"));
}

test "lexing part of a line (scrolled right) starts from the line's start" {
    const gpa = testing.allocator;
    var set = Set.init(gpa, &Theme.dark);
    defer set.deinit();
    const text = "x\nf(\"hello world\") // x\n";
    var b = try Buffer.init(gpa, 1, text);
    defer b.deinit();
    var hl = Highlights.init(gpa, &set, &languages.zig);
    defer hl.deinit();
    hl.useLexer();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // From "world": the string started left of it, and "// x" is a comment.
    const from = std.mem.indexOf(u8, text, "world").?;
    const spans = try hl.line(arena.allocator(), &b, from, text.len - 1);
    const got = try describe(gpa, set.theme, text, spans);
    defer gpa.free(got);
    try testing.expectEqualStrings("world\":string // x:comment", got);
}
