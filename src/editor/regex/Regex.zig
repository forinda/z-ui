// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A compiled regular expression, matched in time linear in the input
//! over any haystack (input.zig: a rope, a slice, pieces):
//!
//!     var re = try Regex.compile(gpa, "fn (\\w+)", &diag);
//!     defer re.deinit(gpa);
//!     var m = try Regex.Matcher.init(gpa, &re, .{});
//!     defer m.deinit();
//!     var it = m.iterator(&rope, 0);
//!     while (try it.next()) |span| use(span, m.group(1));
//!
//! The pieces: syntax.zig parses (and refuses what can't run in linear
//! time), compile.zig builds a program, literals.zig finds what to scan
//! for first, pike.zig runs it. Matching is by code point; bytes that
//! aren't UTF-8 match nothing, never crash.
// ponytail: one engine, the Pike VM; a lazy DFA for searches without
// captures is the next step for speed (#242 names it).

const std = @import("std");
const syntax = @import("syntax.zig");
const compile_ = @import("compile.zig");
const literals = @import("literals.zig");
const pike = @import("pike.zig");
pub const input = @import("input.zig");

const Regex = @This();

pub const Diagnostic = syntax.Diagnostic;
pub const Error = error{ InvalidPattern, OutOfMemory };

/// Bytes `start`..`end` of the haystack.
pub const Span = struct { start: usize, end: usize };

prog: compile_.Program,
prefilter: ?literals.Prefilter,
/// A string every match contains.
required: ?[]const u8,

/// Capture slots times instructions a program may need (the VM keeps
/// slots per instruction, twice).
const max_cells = 4 << 20;

/// Compiles `pattern`; on `error.InvalidPattern`, `diag` says where and
/// why.
pub fn compile(gpa: std.mem.Allocator, pattern: []const u8, diag: ?*Diagnostic) Error!Regex {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ast = try syntax.parse(arena.allocator(), pattern, diag);
    var prog = compile_.compile(gpa, ast) catch |e| switch (e) {
        error.TooBig => return tooBig(diag),
        error.OutOfMemory => return error.OutOfMemory,
    };
    errdefer prog.deinit(gpa);
    if (prog.insts.len * prog.slots > max_cells) return tooBig(diag);
    var pre = try literals.prefilter(gpa, ast.node);
    errdefer if (pre) |*p| p.deinit(gpa);
    const req = try literals.required(gpa, ast.node);
    return .{ .prog = prog, .prefilter = pre, .required = req };
}

fn tooBig(diag: ?*Diagnostic) error{InvalidPattern} {
    if (diag) |d| d.* = .{ .pos = 0, .message = "pattern too big once compiled (counted repetitions multiply it)" };
    return error.InvalidPattern;
}

pub fn deinit(re: *Regex, gpa: std.mem.Allocator) void {
    re.prog.deinit(gpa);
    if (re.prefilter) |*p| p.deinit(gpa);
    if (re.required) |r| gpa.free(r);
}

/// Capturing groups, not counting the whole match.
pub fn groups(re: *const Regex) usize {
    return re.prog.slots / 2 - 1;
}

/// The index of the group named `name`.
pub fn groupNamed(re: *const Regex, name: []const u8) ?usize {
    for (re.prog.names, 1..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return null;
}

/// Searches with a regex, keeping the VM's memory between searches. One
/// matcher per thread.
pub const Matcher = struct {
    re: *const Regex,
    vm: pike.Vm,
    slots: []?usize,

    pub const Options = struct {
        /// Keep groups' spans (`group`); off, only the whole match's.
        captures: bool = true,
    };

    pub fn init(gpa: std.mem.Allocator, re: *const Regex, opts: Options) error{OutOfMemory}!Matcher {
        const width: usize = if (opts.captures) re.prog.slots else 2;
        var vm = try pike.Vm.init(gpa, &re.prog, width);
        errdefer vm.deinit();
        return .{ .re = re, .vm = vm, .slots = try gpa.alloc(?usize, width) };
    }

    pub fn deinit(m: *Matcher) void {
        m.vm.gpa.free(m.slots);
        m.vm.deinit();
    }

    /// The leftmost-first match starting at or after `from` in
    /// `haystack` (input.zig).
    pub fn find(m: *Matcher, haystack: anytype, from: usize) error{OutOfMemory}!?Span {
        var cursor = input.Cursor(@TypeOf(haystack.*)).init(haystack);
        return m.findIn(&cursor, from);
    }

    fn findIn(m: *Matcher, cursor: anytype, from: usize) error{OutOfMemory}!?Span {
        if (from > cursor.len) return null;
        if (m.re.required) |r| if (cursor.find(from, r) == null) return null;
        const pre: ?*const literals.Prefilter = if (m.re.prefilter) |*p| p else null;
        if (!try m.vm.exec(cursor, from, m.slots, pre)) return null;
        return .{ .start = m.slots[0].?, .end = m.slots[1].? };
    }

    /// Group `i`'s span in the last match (0: the whole match); null if
    /// it took no part, or captures are off.
    pub fn group(m: *const Matcher, i: usize) ?Span {
        if (2 * i + 1 >= m.slots.len) return null;
        const s = m.slots[2 * i] orelse return null;
        const e = m.slots[2 * i + 1] orelse return null;
        return .{ .start = s, .end = e };
    }

    /// Every match from `from` on, none overlapping. After an empty
    /// match the next search starts a code point further on; an empty
    /// match right where the last one ended isn't one (as in Rust's
    /// regex crate: `a*` in "baa" is "", "aa", not a third "").
    pub fn iterator(m: *Matcher, haystack: anytype, from: usize) Iterator(@TypeOf(haystack.*)) {
        return .{ .m = m, .cursor = .init(haystack), .pos = from };
    }
};

pub fn Iterator(comptime H: type) type {
    return struct {
        m: *Matcher,
        cursor: input.Cursor(H),
        pos: usize,
        last_end: ?usize = null,
        done: bool = false,

        pub fn next(it: *@This()) error{OutOfMemory}!?Span {
            while (!it.done) {
                const span = try it.m.findIn(&it.cursor, it.pos) orelse {
                    it.done = true;
                    return null;
                };
                if (span.start == span.end and it.last_end == span.end) {
                    // An empty match where the last one ended: try again
                    // a code point on.
                    if (span.end >= it.cursor.len) {
                        it.done = true;
                        return null;
                    }
                    it.pos = span.end + it.cursor.unitAt(span.end).len;
                    continue;
                }
                it.last_end = span.end;
                if (span.start == span.end) {
                    if (span.end >= it.cursor.len) it.done = true else it.pos = span.end + it.cursor.unitAt(span.end).len;
                } else it.pos = span.end;
                return span;
            }
            return null;
        }
    };
}

const testing = std.testing;
const Bytes = input.Bytes;
const Pieces = input.Pieces;

const Case = struct {
    pattern: []const u8,
    text: []const u8,
    /// The first match, or null for none.
    want: ?Span,
    /// A group to check, and its span.
    group: ?struct { usize, ?Span } = null,
};

fn sp(a: usize, b: usize) ?Span {
    return .{ .start = a, .end = b };
}

const cases = [_]Case{
    // Literals and classes.
    .{ .pattern = "abc", .text = "xxabcxx", .want = sp(2, 5) },
    .{ .pattern = "abc", .text = "ababd", .want = null },
    .{ .pattern = "a.c", .text = "a\nc abc", .want = sp(4, 7) },
    .{ .pattern = "(?s)a.c", .text = "a\nc", .want = sp(0, 3) },
    .{ .pattern = "[a-c]+", .text = "xxbcaz", .want = sp(2, 5) },
    .{ .pattern = "[^a-c]+", .text = "abxyc", .want = sp(2, 4) },
    .{ .pattern = "\\d+", .text = "ab 2024 x", .want = sp(3, 7) },
    .{ .pattern = "\\d", .text = "x\u{663}", .want = sp(1, 3) }, // Arabic-Indic three
    .{ .pattern = "\\w+", .text = "  héllo_1 ", .want = sp(2, 10) },
    .{ .pattern = "\\s+", .text = "a \t\nb", .want = sp(1, 4) },
    .{ .pattern = "\\p{Lu}\\p{Ll}+", .text = "abc Hello", .want = sp(4, 9) },
    .{ .pattern = "\\p{Greek}?x|\\PL", .text = "ab1", .want = null }, // compile error: skipped below
    .{ .pattern = "\\PL", .text = "ab1", .want = sp(2, 3) },
    .{ .pattern = "[[:digit:]x]+", .text = "a1x2", .want = sp(1, 4) },
    // Unicode: matching is by code point.
    .{ .pattern = "é", .text = "cafe café", .want = sp(8, 10) },
    .{ .pattern = "..", .text = "€€", .want = sp(0, 6) },
    .{ .pattern = "\\x{1F600}", .text = "a\u{1F600}", .want = sp(1, 5) },
    // Alternation and priority: leftmost, then first alternative.
    .{ .pattern = "ab|a", .text = "xab", .want = sp(1, 3) },
    .{ .pattern = "a|ab", .text = "xab", .want = sp(1, 2) },
    .{ .pattern = "b|ab", .text = "xab", .want = sp(1, 3) },
    // Repetition: greedy and lazy.
    .{ .pattern = "a+", .text = "baaa", .want = sp(1, 4) },
    .{ .pattern = "a+?", .text = "baaa", .want = sp(1, 2) },
    .{ .pattern = "a*", .text = "baaa", .want = sp(0, 0) },
    .{ .pattern = "<.*>", .text = "<a><b>", .want = sp(0, 6) },
    .{ .pattern = "<.*?>", .text = "<a><b>", .want = sp(0, 3) },
    .{ .pattern = "a{2,3}", .text = "aaaa", .want = sp(0, 3) },
    .{ .pattern = "a{2,3}?", .text = "aaaa", .want = sp(0, 2) },
    .{ .pattern = "a{2}", .text = "a aa", .want = sp(2, 4) },
    .{ .pattern = "a{2,}", .text = "aaaaa", .want = sp(0, 5) },
    .{ .pattern = "(ab)?c", .text = "c", .want = sp(0, 1), .group = .{ 1, null } },
    .{ .pattern = "x{", .text = "ax{", .want = sp(1, 3) },
    // Groups.
    .{ .pattern = "(\\w+)@(\\w+)", .text = "mail me@host now", .want = sp(5, 12), .group = .{ 2, sp(8, 12) } },
    .{ .pattern = "(a|ab)(c|bcd)", .text = "abcd", .want = sp(0, 4), .group = .{ 1, sp(0, 1) } },
    .{ .pattern = "(a)*", .text = "aaa", .want = sp(0, 3), .group = .{ 1, sp(2, 3) } },
    .{ .pattern = "(?:ab)+", .text = "ababa", .want = sp(0, 4) },
    .{ .pattern = "(a*)*b", .text = "aab", .want = sp(0, 3) },
    .{ .pattern = "(a*)+$", .text = "b", .want = sp(1, 1) },
    // Anchors and boundaries.
    .{ .pattern = "^b", .text = "ab\nb", .want = null },
    .{ .pattern = "(?m)^b", .text = "ab\nb", .want = sp(3, 4) },
    .{ .pattern = "a$", .text = "a\na", .want = sp(2, 3) },
    .{ .pattern = "(?m)a$", .text = "a\na", .want = sp(0, 1) },
    .{ .pattern = "\\Aa", .text = "ba", .want = null },
    .{ .pattern = "a\\z", .text = "a\n", .want = null },
    .{ .pattern = "\\bis\\b", .text = "this is", .want = sp(5, 7) },
    .{ .pattern = "\\Bis", .text = "is this", .want = sp(5, 7) },
    .{ .pattern = "\\bé", .text = "xé é", .want = sp(4, 6) },
    .{ .pattern = "^$", .text = "", .want = sp(0, 0) },
    .{ .pattern = "(?m)^$", .text = "a\n\nb", .want = sp(2, 2) },
    // Case-insensitive.
    .{ .pattern = "(?i)hello", .text = "say HeLLo", .want = sp(4, 9) },
    .{ .pattern = "(?i)straße", .text = "STRAẞE", .want = sp(0, 8) },
    .{ .pattern = "(?i)k", .text = "\u{212A}", .want = sp(0, 3) }, // Kelvin sign
    .{ .pattern = "(?i)[^a]", .text = "Ab", .want = sp(1, 2) },
    .{ .pattern = "a(?i)b|c", .text = "C", .want = sp(0, 1) },
    .{ .pattern = "(?i:a)b", .text = "AB Ab", .want = sp(3, 5) },
    // (?x)
    .{ .pattern = "(?x) a b # c\n c", .text = "abc", .want = sp(0, 3) },
    // Bytes that aren't UTF-8 match nothing, not even '.'.
    .{ .pattern = ".", .text = "\xff\xfe", .want = null },
    .{ .pattern = "a.b", .text = "a\xffb", .want = null },
    .{ .pattern = "\\w+", .text = "ab\xffcd", .want = sp(0, 2) },
    .{ .pattern = "\u{FFFD}", .text = "\xff\u{FFFD}", .want = sp(1, 4) },
    // Empty pattern.
    .{ .pattern = "", .text = "abc", .want = sp(0, 0) },
};

/// Runs `c` over `h`, checking the match and group.
fn check(c: Case, h: anytype) !void {
    var d: Diagnostic = .{};
    var re = compile(testing.allocator, c.pattern, &d) catch |e| {
        if (e == error.InvalidPattern and c.want == null) return; // an expected refusal
        std.debug.print("{s}: {s}\n", .{ c.pattern, d.message });
        return e;
    };
    defer re.deinit(testing.allocator);
    var m = try Matcher.init(testing.allocator, &re, .{});
    defer m.deinit();
    const got = try m.find(h, 0);
    testing.expectEqual(c.want, got) catch |e| {
        std.debug.print("/{s}/ on \"{f}\"\n", .{ c.pattern, std.zig.fmtString(c.text) });
        return e;
    };
    if (c.group) |g| testing.expectEqual(g[1], m.group(g[0])) catch |e| {
        std.debug.print("/{s}/ group {d}\n", .{ c.pattern, g[0] });
        return e;
    };
}

test "a table of patterns and the spans they match" {
    for (cases) |c| try check(c, &Bytes{ .bytes = c.text });
}

test "the same table over text split into one-byte pieces" {
    var pieces: [64][]const u8 = undefined;
    for (cases) |c| {
        for (0..c.text.len) |k| pieces[k] = c.text[k..][0..1];
        try check(c, &Pieces{ .pieces = pieces[0..c.text.len] });
    }
}

test "the iterator finds every match, none overlapping, and moves past empty ones" {
    // "", "aa", then not the "" where "aa" ended, then past é: "a".
    var re = try compile(testing.allocator, "a*", null);
    defer re.deinit(testing.allocator);
    var m = try Matcher.init(testing.allocator, &re, .{ .captures = false });
    defer m.deinit();
    var it = m.iterator(&Bytes{ .bytes = "baaéa" }, 0);
    const want = [_]Span{ .{ .start = 0, .end = 0 }, .{ .start = 1, .end = 3 }, .{ .start = 5, .end = 6 } };
    for (want) |w| try testing.expectEqual(w, (try it.next()).?);
    try testing.expectEqual(null, try it.next());
}

test "groups by name" {
    var re = try compile(testing.allocator, "(?P<key>\\w+)=(?<value>\\w*)", null);
    defer re.deinit(testing.allocator);
    try testing.expectEqual(2, re.groups());
    try testing.expectEqual(@as(?usize, 2), re.groupNamed("value"));
    try testing.expectEqual(@as(?usize, null), re.groupNamed("nope"));
}

test "a pattern too big once compiled is refused" {
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidPattern, compile(testing.allocator, "(\\w{1000}){1000}", &d));
    try testing.expect(std.mem.indexOf(u8, d.message, "too big") != null);
}

test "searches are linear: patterns that make backtrackers explode don't" {
    const gpa = testing.allocator;
    const n = 20_000;
    const text = try gpa.alloc(u8, n);
    defer gpa.free(text);
    @memset(text, 'a');
    for ([_][]const u8{ "(a*)*b", "(a|a)*b", "(a+)+$x", "(x+x+)+y|a*c", "(?:a?){30}a{30}b" }) |p| {
        var re = try compile(gpa, p, null);
        defer re.deinit(gpa);
        var m = try Matcher.init(gpa, &re, .{});
        defer m.deinit();
        try testing.expectEqual(null, try m.find(&Bytes{ .bytes = text }, 0));
        // At most a few visits per instruction per byte.
        try testing.expect(m.vm.steps <= 4 * re.prog.insts.len * (n + 1));
    }
}

test "the required literal rules out a long text without running the VM" {
    const gpa = testing.allocator;
    const text = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(text);
    @memset(text, 'x');
    var re = try compile(gpa, "\\w+Error", null);
    defer re.deinit(gpa);
    var m = try Matcher.init(gpa, &re, .{});
    defer m.deinit();
    try testing.expectEqual(null, try m.find(&Bytes{ .bytes = text }, 0));
    try testing.expectEqual(0, m.vm.steps);
}

test "the prefilter skips to where a match can start" {
    const gpa = testing.allocator;
    const text = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(text);
    @memset(text, 'x');
    @memcpy(text[text.len - 7 ..], "fn main");
    var re = try compile(gpa, "fn \\w+", null);
    defer re.deinit(gpa);
    var m = try Matcher.init(gpa, &re, .{});
    defer m.deinit();
    try testing.expectEqual(sp(text.len - 7, text.len), try m.find(&Bytes{ .bytes = text }, 0));
    try testing.expect(m.vm.steps < 1000);
}

/// A backtracking reference: runs the program depth first, in priority
/// order, visiting each (instruction, position) once, as RE2's BitState
/// does. Gives the same leftmost-first match as the Pike VM.
const Reference = struct {
    prog: *const compile_.Program,
    cursor: input.Cursor(Bytes),
    seen: std.DynamicBitSet,
    slots: []?usize,

    fn run(r: *Reference, pc: u32, pos: usize) bool {
        const len = r.cursor.len;
        const bit = pc * (len + 1) + pos;
        if (r.seen.isSet(bit)) return false;
        r.seen.set(bit);
        switch (r.prog.insts[pc]) {
            .match => return true,
            .char => |c| {
                const u = r.cursor.unitAt(pos);
                return u.cp == c and r.run(pc + 1, pos + u.len);
            },
            .class => |c| {
                const u = r.cursor.unitAt(pos);
                const cp = u.cp orelse return false;
                return @import("class.zig").contains(r.prog.classOf(c), cp) and r.run(pc + 1, pos + u.len);
            },
            .jmp => |t| return r.run(t, pos),
            .split => |br| return r.run(br.x, pos) or r.run(br.y, pos),
            .save => |n| {
                const old = r.slots[n];
                r.slots[n] = pos;
                if (r.run(pc + 1, pos)) return true;
                r.slots[n] = old;
                return false;
            },
            .look => |l| return pike.holds(l, pos, len, r.cursor.unitBefore(pos), r.cursor.unitAt(pos)) and r.run(pc + 1, pos),
        }
    }

    fn find(gpa: std.mem.Allocator, re: *const Regex, text: []const u8, slots: []?usize) !bool {
        const h: Bytes = .{ .bytes = text };
        var r: Reference = .{
            .prog = &re.prog,
            .cursor = .init(&h),
            .seen = try .initEmpty(gpa, re.prog.insts.len * (text.len + 1)),
            .slots = slots,
        };
        defer r.seen.deinit();
        var start: usize = 0;
        while (start <= text.len) {
            @memset(slots, null);
            if (r.run(0, start)) return true;
            start += @max(1, r.cursor.unitAt(start).len);
        }
        return false;
    }
};

test "random patterns match as the backtracking reference does, groups too, and never crash" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x242);
    const rand = prng.random();
    // Groups open and close as whole atoms, so most patterns compile.
    const atoms = [_][]const u8{ "a", "b", "é", ".", "\\w", "\\b", "^", "$", "[ab]", "[^a]", "(a|b)", "(a*)", "(|a)", "|", "*", "+", "?", "*?", "{1,2}", "(?:ab)", "(?i)", "\\d", "(?m)", "((a)|b)" };
    const letters = "ab\n é1\xffA";
    var pattern: [64]u8 = undefined;
    var text: [12]u8 = undefined;
    var compiled: usize = 0;
    for (0..3000) |_| {
        var n: usize = 0;
        for (0..rand.intRangeAtMost(usize, 1, 8)) |_| {
            const a = atoms[rand.uintLessThan(usize, atoms.len)];
            @memcpy(pattern[n..][0..a.len], a);
            n += a.len;
        }
        for (&text) |*c| c.* = letters[rand.uintLessThan(usize, letters.len)];
        const t = text[0..rand.uintAtMost(usize, text.len)];
        var re = compile(gpa, pattern[0..n], null) catch continue;
        defer re.deinit(gpa);
        compiled += 1;
        var m = try Matcher.init(gpa, &re, .{});
        defer m.deinit();
        const got = try m.find(&Bytes{ .bytes = t }, 0);
        const ref_slots = try gpa.alloc(?usize, re.prog.slots);
        defer gpa.free(ref_slots);
        const ref = try Reference.find(gpa, &re, t, ref_slots);
        const same = (got != null) == ref and (!ref or std.mem.eql(?usize, m.slots, ref_slots));
        if (!same) {
            std.debug.print("/{s}/ on \"{f}\": vm {?} {any}, reference {} {any}\n", .{ pattern[0..n], std.zig.fmtString(t), got, m.slots, ref, ref_slots });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(compiled > 1500);
}

test "random bytes as patterns are errors or regexes, never crashes" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    var pattern: [24]u8 = undefined;
    const alphabet = "()[]{}|*+?^$.\\-,:<>=!PpdwsbBAzxu0129ai#\x80\xff ";
    for (0..20_000) |_| {
        const n = rand.uintAtMost(usize, pattern.len);
        for (pattern[0..n]) |*c| c.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
        var d: Diagnostic = .{};
        var re = compile(gpa, pattern[0..n], &d) catch |e| {
            try testing.expectEqual(error.InvalidPattern, e);
            try testing.expect(d.message.len > 0 and d.pos <= n);
            continue;
        };
        defer re.deinit(gpa);
        var m = try Matcher.init(gpa, &re, .{});
        defer m.deinit();
        _ = try m.find(&Bytes{ .bytes = "ab\n\xff{}x" }, 0);
    }
}

test "searches a rope across its leaves" {
    const gpa = testing.allocator;
    const Rope = @import("../rope.zig").Rope;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..20_000) |i| try text.print(gpa, "line {d} café\n", .{i});
    // Built from inserts 777 bytes long: leaf ends fall mid-line, some
    // inside an "é".
    var rope = try Rope.init(gpa, "");
    var at: usize = 0;
    var split_e = false;
    while (at < text.items.len) {
        const n = @min(777, text.items.len - at);
        const next = try rope.replace(at, at, text.items[at..][0..n]);
        rope.deinit();
        rope = next;
        at += n;
        if (at < text.items.len and text.items[at] & 0xC0 == 0x80) split_e = true;
    }
    defer rope.deinit();
    try testing.expect(split_e);
    try testing.expect(rope.leafAt(0)[0].len < text.items.len);
    var re = try compile(gpa, "(?m)^line (1999\\d) caf(é)$", null);
    defer re.deinit(gpa);
    var m = try Matcher.init(gpa, &re, .{});
    defer m.deinit();
    var it = m.iterator(&rope, 0);
    var count: usize = 0;
    while (try it.next()) |span| : (count += 1) {
        const got = try rope.dupe(gpa, span.start, span.end);
        defer gpa.free(got);
        const want = std.mem.indexOf(u8, text.items, got).?;
        try testing.expectEqual(want, span.start);
        try testing.expectEqualStrings("é", text.items[m.group(2).?.start..m.group(2).?.end]);
    }
    try testing.expectEqual(10, count);
}
