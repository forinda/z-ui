// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! swala's binding to tree-sitter's C runtime (vendor/tree-sitter, #251):
//! `Parser`, `Tree`, `Node`, `Query`, `QueryCursor`, kept narrow so a
//! runtime written in Zig (#261) could stand in behind it.
//!
//! Text is read where it lies: a parse asks for bytes at an offset, and
//! gets the rest of the rope leaf holding it (`leafAt`), never a copy.
//! Any type with `len()` and `leafAt(pos)` (the rope, `input.Bytes`) can
//! be parsed. Text is UTF-8 only: tree-sitter's UTF-16 decoders aren't
//! used. Offsets are 32-bit in tree-sitter, so text past 4 GiB is
//! refused (`error.TooBig`); the editor falls back to plain text there.
//!
//! tree-sitter's memory goes through `memory`, which counts it.
//!
//! tree-sitter: https://tree-sitter.github.io/tree-sitter/using-parsers/

const std = @import("std");
const Rope = @import("../rope.zig").Rope;
const input = @import("../regex/input.zig");

/// The C API, `vendor/tree-sitter/lib/include/tree_sitter/api.h`. Use
/// the binding instead: anything allocated before `memory` is installed
/// would later be freed through it.
pub const c = @import("tree_sitter_c");

extern fn tree_sitter_json() *const c.TSLanguage;
extern fn tree_sitter_zig() *const c.TSLanguage;
extern fn tree_sitter_markdown() *const c.TSLanguage;
extern fn tree_sitter_markdown_inline() *const c.TSLanguage;

/// The grammars' queries (vendor/*/queries): what to highlight, and
/// where other languages are embedded (injections).
pub const highlights_json = @embedFile("json_highlights");
pub const highlights_zig = @embedFile("zig_highlights");
pub const injections_zig = @embedFile("zig_injections");
pub const highlights_markdown = @embedFile("markdown_highlights");
pub const injections_markdown = @embedFile("markdown_injections");
pub const highlights_markdown_inline = @embedFile("markdown_inline_highlights");
pub const injections_markdown_inline = @embedFile("markdown_inline_injections");

/// A grammar compiled into swala.
pub const Language = struct {
    raw: *const c.TSLanguage,

    /// JSON (vendor/tree-sitter-json).
    pub fn json() Language {
        return .{ .raw = tree_sitter_json() };
    }

    /// Zig (vendor/tree-sitter-zig).
    pub fn zig() Language {
        return .{ .raw = tree_sitter_zig() };
    }

    /// Markdown's block structure: headings, lists, code blocks; the
    /// text inside them is `inline` nodes, for `markdownInline`.
    pub fn markdown() Language {
        return .{ .raw = tree_sitter_markdown() };
    }

    /// Markdown's inline syntax: emphasis, code spans, links.
    pub fn markdownInline() Language {
        return .{ .raw = tree_sitter_markdown_inline() };
    }
};

/// tree-sitter's allocations, counted. Its hooks are process-wide, so
/// they sit over the C allocator (thread-safe; swala links libc for
/// tree-sitter anyway) and are installed before the first parser, query
/// or cursor exists. Each block carries its size in a 16-byte header.
pub const memory = struct {
    var in_use: std.atomic.Value(usize) = .init(0);
    /// 0: not yet, 1: being installed, 2: in.
    var state: std.atomic.Value(u8) = .init(0);
    const header = 16;
    const gpa = std.heap.c_allocator;

    /// Bytes tree-sitter holds now: trees, parsers, queries, cursors.
    pub fn inUse() usize {
        return in_use.load(.monotonic);
    }

    /// Installs the hooks once; a thread that comes while another is
    /// installing them waits until they are in, so nothing it allocates
    /// bypasses them.
    fn install() void {
        if (state.load(.acquire) == 2) return;
        if (state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            c.ts_set_allocator(malloc, calloc, realloc, free);
            state.store(2, .release);
            return;
        }
        while (state.load(.acquire) != 2) std.atomic.spinLoopHint();
    }

    fn block(ptr: *anyopaque) []align(header) u8 {
        const base: [*]align(header) u8 = @alignCast(@as([*]u8, @ptrCast(ptr)) - header);
        const size = std.mem.bytesToValue(usize, base[0..@sizeOf(usize)]);
        return base[0 .. header + size];
    }

    /// Like the C runtime's default, which aborts: tree-sitter doesn't
    /// check for null.
    fn outOfMemory() noreturn {
        @panic("tree-sitter: out of memory");
    }

    fn malloc(size: usize) callconv(.c) ?*anyopaque {
        const total = std.math.add(usize, size, header) catch outOfMemory();
        const bytes = gpa.alignedAlloc(u8, .fromByteUnits(header), total) catch outOfMemory();
        @memcpy(bytes[0..@sizeOf(usize)], std.mem.asBytes(&size));
        _ = in_use.fetchAdd(size, .monotonic);
        return bytes.ptr + header;
    }

    fn calloc(n: usize, size: usize) callconv(.c) ?*anyopaque {
        const total = std.math.mul(usize, n, size) catch outOfMemory();
        const ptr = malloc(total).?;
        @memset(@as([*]u8, @ptrCast(ptr))[0..total], 0);
        return ptr;
    }

    fn realloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
        const old = ptr orelse return malloc(size);
        const new = malloc(size).?;
        const have = block(old).len - header;
        @memcpy(@as([*]u8, @ptrCast(new))[0..@min(have, size)], @as([*]const u8, @ptrCast(old))[0..@min(have, size)]);
        free(old);
        return new;
    }

    /// Frees what tree-sitter allocated and handed over (`ts_node_string`).
    pub fn free(ptr: ?*anyopaque) callconv(.c) void {
        const p = ptr orelse return;
        const b = block(p);
        _ = in_use.fetchSub(b.len - header, .monotonic);
        gpa.free(b);
    }
};

/// Parses text in one language, reusing its memory from parse to parse.
/// Not for two threads at once.
pub const Parser = struct {
    raw: *c.TSParser,
    /// Asked every so often during a parse whether to stop (#254).
    progress: ?Progress = null,

    /// `call(ctx, at)`, `at` the byte the parse has reached: true stops
    /// it (`error.Cancelled`). Called on the parsing thread.
    pub const Progress = struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque, at: usize) bool };

    /// `TooBig`: text past 4 GiB. `Cancelled`: the parse was stopped
    /// (#254).
    pub const Error = error{ TooBig, Cancelled };

    /// A parser for `language`; `error.IncompatibleLanguage` if the
    /// grammar was generated for an ABI the runtime doesn't take.
    pub fn init(language: Language) error{IncompatibleLanguage}!Parser {
        memory.install();
        const raw = c.ts_parser_new().?; // never null: allocation failure panics
        if (!c.ts_parser_set_language(raw, language.raw)) {
            c.ts_parser_delete(raw);
            return error.IncompatibleLanguage;
        }
        return .{ .raw = raw };
    }

    /// Limits later parses to `ranges` of the text (sorted, not
    /// overlapping): a language embedded in another (injections).
    /// Empty: the whole text again.
    pub fn setIncludedRanges(p: *Parser, gpa: std.mem.Allocator, ranges: []const Range) error{ OutOfMemory, TooBig }!void {
        const buf = try gpa.alloc(c.TSRange, ranges.len);
        defer gpa.free(buf); // tree-sitter keeps a copy
        for (ranges, buf) |r, *t| {
            if (r.end > std.math.maxInt(u32)) return error.TooBig;
            t.* = .{ .start_byte = @intCast(r.start), .end_byte = @intCast(r.end), .start_point = .{ .row = 0, .column = 0 }, .end_point = .{ .row = 0, .column = 0 } };
        }
        // False only for ranges unsorted or overlapping: the caller's.
        std.debug.assert(c.ts_parser_set_included_ranges(p.raw, buf.ptr, @intCast(buf.len)));
    }

    /// Frees the parser; trees it made live on.
    pub fn deinit(p: *Parser) void {
        c.ts_parser_delete(p.raw);
    }

    /// Parses `text` (a pointer to anything with `len()` and
    /// `leafAt(pos)`, read in place; it must not change during the
    /// parse). With `old`, the tree of the text before an edit that has
    /// been applied to it with `Tree.edit` (#253), unchanged parts are
    /// reused.
    pub fn parse(p: *Parser, text: anytype, old: ?*const Tree) Error!Tree {
        const H = @TypeOf(text.*);
        if (text.len() > std.math.maxInt(u32)) return error.TooBig;
        var reader: Reader(H) = .{ .h = text };
        const in: c.TSInput = .{
            .payload = @ptrCast(&reader),
            .read = Reader(H).read,
            .encoding = c.TSInputEncodingUTF8,
            .decode = null,
        };
        const options: c.TSParseOptions = .{
            .payload = if (p.progress) |*pr| @ptrCast(pr) else null,
            .progress_callback = if (p.progress != null) check else null,
        };
        // Null only when a parse is cancelled: a language is set.
        const raw = c.ts_parser_parse_with_options(p.raw, if (old) |o| o.raw else null, in, options) orelse {
            // A stopped parse would resume on the next call, whatever its
            // text: start over instead.
            c.ts_parser_reset(p.raw);
            return error.Cancelled;
        };
        return .{ .raw = raw };
    }

    fn check(state: [*c]c.TSParseState) callconv(.c) bool {
        const pr: *const Progress = @ptrCast(@alignCast(state.*.payload));
        return pr.call(pr.ctx, state.*.current_byte_offset);
    }
};

/// What a parse reads text through: the rest of the leaf holding an
/// offset, in place. One exception: when a leaf ends inside a UTF-8
/// sequence, the lexer asks again from the character's start, and the
/// same short tail would fail to decode again (byte by byte, as errors);
/// that one character is put together in `buf` instead.
fn Reader(comptime H: type) type {
    return struct {
        const Self = @This();

        h: *const H,
        buf: [4]u8 = undefined,

        fn read(payload: ?*anyopaque, at: u32, _: c.TSPoint, n: [*c]u32) callconv(.c) [*c]const u8 {
            const r: *Self = @ptrCast(@alignCast(payload));
            return r.chunk(at, n);
        }

        fn chunk(r: *Self, at: usize, n: *u32) [*]const u8 {
            const len = r.h.len();
            if (at >= len) {
                n.* = 0;
                return "";
            }
            const leaf, const base = r.h.leafAt(at);
            const rest = leaf[at - base ..];
            const want = @min(std.unicode.utf8ByteSequenceLength(rest[0]) catch 1, len - at);
            if (want <= rest.len) {
                n.* = @intCast(rest.len);
                return rest.ptr;
            }
            // The character runs into the next leaves.
            var k: usize = 0;
            while (k < want) {
                const l, const b = r.h.leafAt(at + k);
                const part = l[at + k - b ..][0..@min(l.len - (at + k - b), want - k)];
                @memcpy(r.buf[k..][0..part.len], part);
                k += part.len;
            }
            n.* = @intCast(want);
            return &r.buf;
        }
    };
}

/// A position as row and byte column, both from 0.
pub const Point = struct { row: usize, column: usize };

/// Bytes `start..end`.
pub const Range = struct { start: usize, end: usize };

/// One change to a tree's text, for `Tree.edit`: bytes `start..old_end`
/// became `start..new_end`. Points are optional: null (zero) while the
/// text's lines aren't counted. tree-sitter asks for them, but reuses
/// nodes by bytes: in our tests the trees come out the same, rows and
/// columns included, with or without them.
pub const InputEdit = struct {
    start: usize,
    old_end: usize,
    new_end: usize,
    start_point: ?Point = null,
    old_end_point: ?Point = null,
    new_end_point: ?Point = null,
};

fn point(p: ?Point) c.TSPoint {
    const q = p orelse return .{ .row = 0, .column = 0 };
    const clamp = std.math.maxInt(u32);
    return .{ .row = @intCast(@min(q.row, clamp)), .column = @intCast(@min(q.column, clamp)) };
}

/// A syntax tree. Immutable once made; `copy` is cheap (shared, counted).
pub const Tree = struct {
    raw: *c.TSTree,

    /// Frees this tree (its copies live on).
    pub fn deinit(t: *Tree) void {
        c.ts_tree_delete(t.raw);
    }

    /// Another handle on the same tree, for another thread.
    pub fn copy(t: *const Tree) Tree {
        return .{ .raw = c.ts_tree_copy(t.raw).? };
    }

    /// The root node.
    pub fn root(t: *const Tree) Node {
        return .{ .raw = c.ts_tree_root_node(t.raw) };
    }

    /// Tells the tree its text changed, so the next `Parser.parse` with
    /// it reuses what the change didn't touch. Edits on one tree are
    /// applied in the order they were made, each in the offsets of the
    /// text as it was just before. Offsets must fit in 32 bits, before
    /// and after the edit: past that, parse the new text whole instead.
    pub fn edit(t: *Tree, e: InputEdit) void {
        std.debug.assert(@max(e.old_end, e.new_end) <= std.math.maxInt(u32));
        const in: c.TSInputEdit = .{
            .start_byte = @intCast(e.start),
            .old_end_byte = @intCast(e.old_end),
            .new_end_byte = @intCast(e.new_end),
            .start_point = point(e.start_point),
            .old_end_point = point(e.old_end_point),
            .new_end_point = point(e.new_end_point),
        };
        c.ts_tree_edit(t.raw, &in);
    }

    /// Appends to `out` the ranges of `new` whose syntax differs from
    /// `old` (`old` edited to match the text `new` was parsed from).
    pub fn changedRanges(old: *const Tree, new: *const Tree, gpa: std.mem.Allocator, out: *std.ArrayList(Range)) error{OutOfMemory}!void {
        var n: u32 = 0;
        const ranges = c.ts_tree_get_changed_ranges(old.raw, new.raw, &n);
        // Allocated through tree-sitter's allocator: `memory`'s hooks.
        defer memory.free(ranges);
        if (n == 0) return; // null then
        try out.ensureUnusedCapacity(gpa, n);
        for (ranges[0..n]) |r| out.appendAssumeCapacity(.{ .start = r.start_byte, .end = r.end_byte });
    }
};

/// A node of a tree, valid while its tree is. A plain value: copy it.
pub const Node = struct {
    raw: c.TSNode,

    fn of(raw: c.TSNode) ?Node {
        return if (c.ts_node_is_null(raw)) null else .{ .raw = raw };
    }

    /// Its grammar's name for it: `object`, `pair`, or the text of an
    /// unnamed node (`{`).
    pub fn kind(n: Node) []const u8 {
        return std.mem.span(c.ts_node_type(n.raw));
    }

    /// Whether it is a named rule, not punctuation or a keyword.
    pub fn isNamed(n: Node) bool {
        return c.ts_node_is_named(n.raw);
    }

    /// Whether it, or anything in it, is a syntax error.
    pub fn hasError(n: Node) bool {
        return c.ts_node_has_error(n.raw);
    }

    /// Whether it is an `ERROR` node (text the grammar couldn't place).
    pub fn isError(n: Node) bool {
        return c.ts_node_is_error(n.raw);
    }

    /// Whether the parser made it up to recover (a missing `]`): empty.
    pub fn isMissing(n: Node) bool {
        return c.ts_node_is_missing(n.raw);
    }

    /// Byte offset of its start.
    pub fn start(n: Node) usize {
        return c.ts_node_start_byte(n.raw);
    }

    /// Byte offset just past its end.
    pub fn end(n: Node) usize {
        return c.ts_node_end_byte(n.raw);
    }

    /// Children, named or not.
    pub fn childCount(n: Node) usize {
        return c.ts_node_child_count(n.raw);
    }

    /// The `i`-th child, or null past the last.
    pub fn child(n: Node, i: usize) ?Node {
        if (i >= n.childCount()) return null;
        return of(c.ts_node_child(n.raw, @intCast(i)));
    }

    /// Named children.
    pub fn namedChildCount(n: Node) usize {
        return c.ts_node_named_child_count(n.raw);
    }

    /// The `i`-th named child, or null past the last.
    pub fn namedChild(n: Node, i: usize) ?Node {
        if (i >= n.namedChildCount()) return null;
        return of(c.ts_node_named_child(n.raw, @intCast(i)));
    }

    /// The child in field `name` (a pair's `key`), or null.
    pub fn field(n: Node, name: []const u8) ?Node {
        return of(c.ts_node_child_by_field_name(n.raw, name.ptr, @intCast(name.len)));
    }

    /// Its parent, or null for the root.
    pub fn parent(n: Node) ?Node {
        return of(c.ts_node_parent(n.raw));
    }

    /// Whether `a` and `b` are the same node of the same tree.
    pub fn eql(a: Node, b: Node) bool {
        return c.ts_node_eq(a.raw, b.raw);
    }
};

/// A compiled query (`highlights.scm`): patterns over a language's
/// trees, naming what they capture.
pub const Query = struct {
    raw: *c.TSQuery,

    /// Why a query was refused, and where.
    pub const Diagnostic = struct {
        /// Byte offset in the query's source.
        offset: usize = 0,
        kind: Kind = .none,

        /// What was wrong.
        pub const Kind = enum { none, syntax, node_type, field, capture, structure, language };
    };

    /// Compiles `source` for `language`; `error.InvalidQuery` with
    /// `diag` filled in when it is malformed or names what the grammar
    /// doesn't have.
    pub fn init(language: Language, source: []const u8, diag: ?*Diagnostic) error{ InvalidQuery, TooBig }!Query {
        memory.install();
        const len = std.math.cast(u32, source.len) orelse return error.TooBig;
        var offset: u32 = 0;
        var kind: c.TSQueryError = c.TSQueryErrorNone;
        const raw = c.ts_query_new(language.raw, source.ptr, len, &offset, &kind) orelse {
            if (diag) |d| d.* = .{ .offset = offset, .kind = switch (kind) {
                c.TSQueryErrorSyntax => .syntax,
                c.TSQueryErrorNodeType => .node_type,
                c.TSQueryErrorField => .field,
                c.TSQueryErrorCapture => .capture,
                c.TSQueryErrorStructure => .structure,
                c.TSQueryErrorLanguage => .language,
                else => .none,
            } };
            return error.InvalidQuery;
        };
        return .{ .raw = raw };
    }

    /// Frees the query.
    pub fn deinit(q: *Query) void {
        c.ts_query_delete(q.raw);
    }

    /// How many capture names it has (`@string`, `@number`...).
    pub fn captureCount(q: *const Query) u32 {
        return c.ts_query_capture_count(q.raw);
    }

    /// The name of capture `index` (from `Capture.index`).
    pub fn captureName(q: *const Query, index: u32) []const u8 {
        std.debug.assert(index < q.captureCount());
        var len: u32 = 0;
        const name = c.ts_query_capture_name_for_id(q.raw, index, &len);
        return name[0..len];
    }

    /// How many patterns the query has.
    pub fn patternCount(q: *const Query) u32 {
        return c.ts_query_pattern_count(q.raw);
    }

    /// Pattern `pattern`'s predicates (`(#eq? @a "b")`), as steps: each
    /// predicate is its name, its arguments, then `done` (`step` reads
    /// them). tree-sitter only parses them; the caller evaluates them.
    pub fn predicates(q: *const Query, pattern: u32) []const c.TSQueryPredicateStep {
        std.debug.assert(pattern < q.patternCount());
        var len: u32 = 0;
        const steps = c.ts_query_predicates_for_pattern(q.raw, pattern, &len);
        return if (len == 0) &.{} else steps[0..len];
    }

    /// One predicate step.
    pub const Step = union(enum) { done, capture: u32, string: []const u8 };

    pub fn step(q: *const Query, s: c.TSQueryPredicateStep) Step {
        return switch (s.type) {
            c.TSQueryPredicateStepTypeCapture => .{ .capture = s.value_id },
            c.TSQueryPredicateStepTypeString => {
                var len: u32 = 0;
                const str = c.ts_query_string_value_for_id(q.raw, s.value_id, &len);
                return .{ .string = str[0..len] };
            },
            else => .done,
        };
    }
};

/// One match of a pattern: its captures, for the pattern's predicates.
pub const Match = struct {
    pattern: u32,
    captures: []const c.TSQueryCapture,

    pub fn capture(m: Match, i: usize) Capture {
        return .{ .node = .{ .raw = m.captures[i].node }, .index = m.captures[i].index };
    }
};

/// A node a query captured, and which capture name (`Query.captureName`).
pub const Capture = struct { node: Node, index: u32 };

/// Runs a query over a tree, one capture at a time, in the order they
/// appear in the text. Not for two threads at once.
pub const QueryCursor = struct {
    raw: *c.TSQueryCursor,
    /// An empty byte range was set: nothing matches.
    empty: bool = false,

    /// A cursor; reuse it from query to query. (Allocation failure
    /// panics, as everywhere in tree-sitter: see `memory`.)
    pub fn init() QueryCursor {
        memory.install();
        return .{ .raw = c.ts_query_cursor_new().? };
    }

    /// Frees the cursor.
    pub fn deinit(qc: *QueryCursor) void {
        c.ts_query_cursor_delete(qc.raw);
    }

    /// Limits `exec` to matches that overlap bytes `from..to` (what's
    /// on screen), from now until changed. An empty range (`from >=
    /// to`) matches nothing.
    pub fn setByteRange(qc: *QueryCursor, from: usize, to: usize) void {
        qc.empty = from >= to;
        if (qc.empty) return;
        const clamp = std.math.maxInt(u32);
        // `to` isn't 0 here: tree-sitter would read 0 as "to the end".
        _ = c.ts_query_cursor_set_byte_range(qc.raw, @intCast(@min(from, clamp)), @intCast(@min(to, clamp)));
    }

    /// Lets `exec` see the whole tree again.
    pub fn clearByteRange(qc: *QueryCursor) void {
        qc.empty = false;
        _ = c.ts_query_cursor_set_byte_range(qc.raw, 0, std.math.maxInt(u32));
    }

    /// Starts `q` over `node` and what's below it.
    pub fn exec(qc: *QueryCursor, q: *const Query, node: Node) void {
        c.ts_query_cursor_exec(qc.raw, q.raw, node.raw);
    }

    /// The next match, or null when there are no more. Its captures are
    /// valid until the next call.
    pub fn nextMatch(qc: *QueryCursor) ?Match {
        if (qc.empty) return null;
        var match: c.TSQueryMatch = undefined;
        if (!c.ts_query_cursor_next_match(qc.raw, &match)) return null;
        return .{ .pattern = match.pattern_index, .captures = if (match.capture_count == 0) &.{} else match.captures[0..match.capture_count] };
    }

    /// The next capture, or null when there are no more.
    pub fn nextCapture(qc: *QueryCursor) ?Capture {
        if (qc.empty) return null;
        var match: c.TSQueryMatch = undefined;
        var i: u32 = 0;
        if (!c.ts_query_cursor_next_capture(qc.raw, &match, &i)) return null;
        const cap = match.captures[i];
        return .{ .node = .{ .raw = cap.node }, .index = cap.index };
    }
};

const testing = std.testing;

test "JSON numbers with exponents are one number each (RFC 8259)" {
    var p = try Parser.init(.json());
    defer p.deinit();
    for ([_][]const u8{ "1e2", "1e+2", "1e-2", "-1.5E+10" }) |text| {
        var tree = try p.parse(&input.Bytes{ .bytes = text }, null);
        defer tree.deinit();
        const root = tree.root();
        try testing.expect(!root.hasError());
        const number = root.namedChild(0).?;
        try testing.expectEqualStrings("number", number.kind());
        try testing.expectEqual(text.len, number.end());
    }
}

test "malformed text gives a tree with errors, not a crash" {
    var p = try Parser.init(.json());
    defer p.deinit();
    for ([_][]const u8{ "{\"a\": [1, }", "]]]", "\xff\xfe\x00{", "" }) |text| {
        var tree = try p.parse(&input.Bytes{ .bytes = text }, null);
        defer tree.deinit();
        // Empty text is a valid, empty document: only that it parses.
        if (text.len > 0) try testing.expect(tree.root().hasError());
    }
}

/// Builds a rope of `text` from inserts `n` bytes long, so its leaves
/// end mid-token and mid-character.
fn ropeOf(gpa: std.mem.Allocator, text: []const u8, n: usize) !Rope {
    var rope = try Rope.init(gpa, "");
    errdefer rope.deinit();
    var at: usize = 0;
    while (at < text.len) {
        const k = @min(n, text.len - at);
        const next = try rope.replace(at, at, text[at..][0..k]);
        rope.deinit();
        rope = next;
        at += k;
    }
    return rope;
}

/// Every node of `a` and `b`, depth first, has the same kind and range.
fn expectSameTree(a: Node, b: Node) !void {
    try testing.expectEqualStrings(a.kind(), b.kind());
    try testing.expectEqual(a.start(), b.start());
    try testing.expectEqual(a.end(), b.end());
    try testing.expectEqual(a.childCount(), b.childCount());
    for (0..a.childCount()) |i| try expectSameTree(a.child(i).?, b.child(i).?);
}

test "a parse over a rope's leaves is the parse of the whole text" {
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.append(gpa, '[');
    for (0..2000) |i| try text.print(gpa, "{{\"name\": \"café {d}\", \"n\": {d}e+1, \"ok\": true}},\n", .{ i, i });
    try text.appendSlice(gpa, "null]");
    var rope = try ropeOf(gpa, text.items, 777);
    defer rope.deinit();
    try testing.expect(rope.leafAt(0)[0].len < text.items.len);

    var p = try Parser.init(.json());
    defer p.deinit();
    var from_rope = try p.parse(&rope, null);
    defer from_rope.deinit();
    var from_bytes = try p.parse(&input.Bytes{ .bytes = text.items }, null);
    defer from_bytes.deinit();
    const root = from_rope.root();
    try testing.expect(!root.hasError());
    try testing.expectEqual(@as(usize, text.items.len), root.end());
    try expectSameTree(root, from_bytes.root());
}

test "nodes: kinds, children, fields, parents, errors" {
    var p = try Parser.init(.json());
    defer p.deinit();
    const text = "{\"a\": [1, true]}";
    var tree = try p.parse(&input.Bytes{ .bytes = text }, null);
    defer tree.deinit();
    const object = tree.root().namedChild(0).?;
    try testing.expectEqualStrings("object", object.kind());
    const pair = object.namedChild(0).?;
    try testing.expectEqualStrings("pair", pair.kind());
    const key = pair.field("key").?;
    try testing.expectEqualStrings("\"a\"", text[key.start()..key.end()]);
    const value = pair.field("value").?;
    try testing.expectEqualStrings("array", value.kind());
    try testing.expectEqual(@as(usize, 2), value.namedChildCount());
    try testing.expect(value.namedChild(2) == null);
    try testing.expect(pair.field("nope") == null);
    try testing.expect(value.parent().?.eql(pair));
    try testing.expect(tree.root().parent() == null);
    // Unnamed nodes are the punctuation.
    try testing.expect(!object.child(0).?.isNamed());

    var bad = try p.parse(&input.Bytes{ .bytes = "[1, }" }, null);
    defer bad.deinit();
    try testing.expect(bad.root().hasError());
}

test "a query's captures, by name, limited to a byte range" {
    var q = try Query.init(.json(), highlights_json, null);
    defer q.deinit();
    var p = try Parser.init(.json());
    defer p.deinit();
    const text = "{\"a\": [1, true, \"s\"]}";
    var tree = try p.parse(&input.Bytes{ .bytes = text }, null);
    defer tree.deinit();

    var cursor = QueryCursor.init();
    defer cursor.deinit();
    cursor.exec(&q, tree.root());
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    while (cursor.nextCapture()) |cap| try got.print(testing.allocator, "{s}={s} ", .{ q.captureName(cap.index), text[cap.node.start()..cap.node.end()] });
    try testing.expectEqualStrings("string.special.key=\"a\" string=\"a\" number=1 constant.builtin=true string=\"s\" ", got.items);

    // Only what overlaps bytes 7..12 ("1, tr").
    cursor.setByteRange(7, 12);
    cursor.exec(&q, tree.root());
    got.clearRetainingCapacity();
    while (cursor.nextCapture()) |cap| try got.print(testing.allocator, "{s} ", .{q.captureName(cap.index)});
    try testing.expectEqualStrings("number constant.builtin ", got.items);
}

test "a character split across leaves is read whole: the lexer re-reads from its start" {
    // "é" is \xC3\xA9, split between two pieces.
    const text: input.Pieces = .{ .pieces = &.{ "[\"caf\xC3", "\xA9\"]" } };
    var r: Reader(input.Pieces) = .{ .h = &text };
    var n: u32 = 0;
    // Mid-leaf: the rest of the leaf, as it is.
    try testing.expectEqualStrings("caf\xC3", r.chunk(2, &n)[0..n]);
    // At the split character: the whole character.
    try testing.expectEqualStrings("\xC3\xA9", r.chunk(5, &n)[0..n]);
    try testing.expectEqualStrings("\"]", r.chunk(7, &n)[0..n]);
    _ = r.chunk(9, &n);
    try testing.expectEqual(@as(u32, 0), n);
    // A lead byte at the very end of the text: what there is.
    const cut: input.Pieces = .{ .pieces = &.{ "a", "\xE2\x82" } };
    var r2: Reader(input.Pieces) = .{ .h = &cut };
    try testing.expectEqualStrings("\xE2\x82", r2.chunk(1, &n)[0..n]);
}

test "a byte range stays until changed; an empty or backwards one matches nothing" {
    var q = try Query.init(.json(), highlights_json, null);
    defer q.deinit();
    var p = try Parser.init(.json());
    defer p.deinit();
    var tree = try p.parse(&input.Bytes{ .bytes = "[1, 2, 3]" }, null);
    defer tree.deinit();
    var cursor = QueryCursor.init();
    defer cursor.deinit();
    const count = struct {
        fn count(qc: *QueryCursor, query: *const Query, root: Node) usize {
            qc.exec(query, root);
            var k: usize = 0;
            while (qc.nextCapture()) |_| k += 1;
            return k;
        }
    }.count;
    try testing.expectEqual(@as(usize, 3), count(&cursor, &q, tree.root()));
    cursor.setByteRange(0, 2);
    try testing.expectEqual(@as(usize, 1), count(&cursor, &q, tree.root()));
    try testing.expectEqual(@as(usize, 1), count(&cursor, &q, tree.root())); // still set
    cursor.setByteRange(0, 0);
    try testing.expectEqual(@as(usize, 0), count(&cursor, &q, tree.root()));
    cursor.setByteRange(7, 2);
    try testing.expectEqual(@as(usize, 0), count(&cursor, &q, tree.root()));
    cursor.clearByteRange();
    try testing.expectEqual(@as(usize, 3), count(&cursor, &q, tree.root()));
}

test "a malformed query says where and why" {
    var d: Query.Diagnostic = .{};
    try testing.expectError(error.InvalidQuery, Query.init(.json(), "(pair key: (_) @k", &d));
    try testing.expectEqual(Query.Diagnostic.Kind.syntax, d.kind);
    try testing.expectError(error.InvalidQuery, Query.init(.json(), "(no_such_node) @x", &d));
    try testing.expectEqual(Query.Diagnostic.Kind.node_type, d.kind);
    try testing.expectEqual(@as(usize, 1), d.offset);
}

test "text past 4 GiB is refused before anything is read" {
    const Huge = struct {
        fn len(_: *const @This()) usize {
            return @as(usize, std.math.maxInt(u32)) + 1;
        }
        fn leafAt(_: *const @This(), _: usize) struct { []const u8, usize } {
            unreachable;
        }
    };
    var p = try Parser.init(.json());
    defer p.deinit();
    try testing.expectError(error.TooBig, p.parse(&Huge{}, null));
}

test "tree-sitter's memory is counted, and given back" {
    const before = memory.inUse();
    var p = try Parser.init(.json());
    var tree = try p.parse(&input.Bytes{ .bytes = "[1, 2, 3, {\"a\": null}]" }, null);
    try testing.expect(memory.inUse() > before);
    tree.deinit();
    p.deinit();
    try testing.expectEqual(before, memory.inUse());
}

test "a parse stops when its progress check says so, and the parser starts over after" {
    const gpa = testing.allocator;
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    try big.append(gpa, '[');
    for (0..20_000) |i| try big.print(gpa, "{d}, ", .{i});
    try big.appendSlice(gpa, "0]");
    var text = input.Bytes{ .bytes = big.items };
    var p = try Parser.init(.json());
    defer p.deinit();

    const Count = struct {
        calls: usize = 0,
        stop_at: usize,
        last: usize = 0,
        fn check(ctx: *anyopaque, at: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(at >= self.last);
            self.last = at;
            self.calls += 1;
            return self.calls >= self.stop_at;
        }
    };
    var stop: Count = .{ .stop_at = 3 };
    p.progress = .{ .ctx = &stop, .call = Count.check };
    try testing.expectError(error.Cancelled, p.parse(&text, null));
    try testing.expectEqual(@as(usize, 3), stop.calls);
    try testing.expect(stop.last > 0 and stop.last < big.items.len);

    // Other text after a cancelled parse: parsed from the start, not
    // resumed from where the old one stopped.
    var go: Count = .{ .stop_at = std.math.maxInt(usize) };
    p.progress = .{ .ctx = &go, .call = Count.check };
    var small = input.Bytes{ .bytes = "{\"a\": [true]}" };
    var t = try p.parse(&small, null);
    defer t.deinit();
    try testing.expect(!t.root().hasError());
    try testing.expectEqualStrings("object", t.root().namedChild(0).?.kind());
}

test "matches come whole, with their pattern; a pattern's predicates are read as steps" {
    var p = try Parser.init(.json());
    defer p.deinit();
    const text = "{\"a\": 1}";
    var tree = try p.parse(&input.Bytes{ .bytes = text }, null);
    defer tree.deinit();
    var q = try Query.init(.json(),
        \\(number) @n
        \\((pair key: (string) @k value: (_) @v) (#eq? @k "\"a\"") (#any-of? @v "1" "2"))
    , null);
    defer q.deinit();
    try testing.expectEqual(@as(u32, 2), q.patternCount());
    try testing.expectEqual(@as(usize, 0), q.predicates(0).len);
    const steps = q.predicates(1);
    // #eq? @k "\"a\"" ; #any-of? @v "1" "2" ; each ends in `done`.
    try testing.expectEqual(@as(usize, 9), steps.len);
    try testing.expectEqualStrings("eq?", q.step(steps[0]).string);
    try testing.expectEqualStrings("k", q.captureName(q.step(steps[1]).capture));
    try testing.expectEqualStrings("\"a\"", q.step(steps[2]).string);
    try testing.expect(q.step(steps[3]) == .done);
    try testing.expectEqualStrings("any-of?", q.step(steps[4]).string);

    var cursor = QueryCursor.init();
    defer cursor.deinit();
    cursor.exec(&q, tree.root());
    var seen: [2]bool = .{ false, false };
    while (cursor.nextMatch()) |m| {
        seen[m.pattern] = true;
        if (m.pattern == 1) {
            try testing.expectEqual(@as(usize, 2), m.captures.len);
            try testing.expectEqual(@as(usize, 1), m.capture(0).node.start());
            try testing.expectEqualStrings("number", m.capture(1).node.kind());
        }
    }
    try testing.expect(seen[0] and seen[1]);
}

test "the Zig and Markdown grammars parse; their queries compile" {
    var p = try Parser.init(.zig());
    defer p.deinit();
    var t = try p.parse(&input.Bytes{ .bytes = "const std = @import(\"std\");\npub fn main() void {}\n" }, null);
    defer t.deinit();
    try testing.expect(!t.root().hasError());
    try testing.expectEqualStrings("source_file", t.root().kind());

    var md = try Parser.init(.markdown());
    defer md.deinit();
    var m = try md.parse(&input.Bytes{ .bytes = "# Title\n\nSome *text*.\n\n```zig\nconst a = 1;\n```\n" }, null);
    defer m.deinit();
    try testing.expect(!m.root().hasError());
    try testing.expectEqualStrings("document", m.root().kind());

    for ([_]struct { Language, []const u8 }{
        .{ .zig(), highlights_zig },                        .{ .zig(), injections_zig },
        .{ .markdown(), highlights_markdown },              .{ .markdown(), injections_markdown },
        .{ .markdownInline(), highlights_markdown_inline }, .{ .markdownInline(), injections_markdown_inline },
    }) |pair| {
        var q = try Query.init(pair[0], pair[1], null);
        q.deinit();
    }
}

test "included ranges: a parse sees only those bytes" {
    // The inline grammar over the two halves of "*a* | `b`", the middle
    // left out: emphasis, then a code span, nothing between.
    const text = "*a* | `b`";
    var p = try Parser.init(.markdownInline());
    defer p.deinit();
    try p.setIncludedRanges(testing.allocator, &.{ .{ .start = 0, .end = 3 }, .{ .start = 6, .end = 9 } });
    var t = try p.parse(&input.Bytes{ .bytes = text }, null);
    defer t.deinit();
    const root = t.root();
    try testing.expectEqual(@as(usize, 2), root.namedChildCount());
    try testing.expectEqualStrings("emphasis", root.namedChild(0).?.kind());
    try testing.expectEqualStrings("code_span", root.namedChild(1).?.kind());
    try testing.expectEqual(@as(usize, 6), root.namedChild(1).?.start());
    // Back to the whole text.
    try p.setIncludedRanges(testing.allocator, &.{});
    var whole = try p.parse(&input.Bytes{ .bytes = "x" }, null);
    whole.deinit();
}
