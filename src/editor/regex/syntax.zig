// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Regex syntax: a pattern parsed into a tree (`Node`). The syntax is the
//! one people and models write most, close to Rust's regex crate and
//! RE2:
//!
//! - literals, `.`, classes `[a-z]`, `[^...]`, `[[:alpha:]]`, Perl classes
//!   `\d \w \s` (and `\D \W \S`), Unicode categories `\p{L}`, `\pN`,
//!   `\P{Lu}`;
//! - groups `(...)`, `(?:...)`, `(?P<name>...)`, `(?<name>...)`;
//!   alternation `|`;
//! - repetition `* + ? {n} {n,} {n,m}`, lazy with a `?` after;
//! - anchors `^ $ \A \z`, word boundaries `\b \B`;
//! - flags `(?imsx)`, `(?i:...)`, `(?-i)`: case-insensitive, `^ $` at
//!   lines, `.` takes newlines, spaces and `#` comments ignored;
//! - escapes `\n \t \r \f \v \a \e \xhh \x{h...} \u{h...}`, and any
//!   punctuation escaped.
//!
//! Backreferences and lookaround are refused with an error naming them:
//! no automaton matches them in linear time. Patterns come from people
//! and agents, so everything is bounded (`limits`) and an error says
//! where and what (`Diagnostic`), never a crash.
//!
//! Spec: https://docs.rs/regex/latest/regex/#syntax

const std = @import("std");
const zui = @import("zui");
const class = @import("class.zig");
const Range = class.Range;
const Set = class.Set;

/// What a pattern may be, at most.
pub const limits = struct {
    /// Bytes of pattern.
    pub const pattern = 64 << 10;
    /// Groups inside groups.
    pub const depth = 200;
    /// A counted repetition's bounds (`{n,m}`).
    pub const repeat = 1000;
    /// Capturing groups.
    pub const groups = 1000;
};

/// A zero-width assertion.
pub const Look = enum {
    /// `\A`, and `^` without `(?m)`.
    start_text,
    /// `\z`, and `$` without `(?m)`.
    end_text,
    /// `^` with `(?m)`: at the start or after a '\n'.
    start_line,
    /// `$` with `(?m)`: at the end or before a '\n'.
    end_line,
    /// `\b`: a word character on one side only.
    word,
    /// `\B`.
    not_word,
};

/// A node of a parsed pattern.
pub const Node = union(enum) {
    /// Matches the empty string.
    empty,
    /// One code point.
    char: u21,
    /// Any code point in the (canonical) ranges.
    class: []const Range,
    look: Look,
    /// `index` for a capturing group (1 for the first), null otherwise.
    group: struct { index: ?u32, node: *const Node },
    concat: []const Node,
    alt: []const Node,
    /// `max` null: no upper bound.
    repeat: struct { min: u32, max: ?u32, greedy: bool, node: *const Node },
};

/// Where a pattern went wrong and why.
pub const Diagnostic = struct {
    /// Byte offset in the pattern.
    pos: usize = 0,
    message: []const u8 = "",
};

/// `InvalidPattern`: see the `Diagnostic`.
pub const Error = error{ InvalidPattern, OutOfMemory };

/// A parsed pattern: the tree, in the arena given to `parse`.
pub const Ast = struct {
    node: Node,
    /// Capturing groups, not counting the whole match.
    groups: u32,
    /// Each group's name (index - 1), "" for none.
    names: []const []const u8,
};

const Flags = packed struct {
    i: bool = false,
    m: bool = false,
    s: bool = false,
    x: bool = false,
};

/// Parses `pattern` into a tree allocated in `arena`. On
/// `error.InvalidPattern`, `diag` says where and why.
pub fn parse(arena: std.mem.Allocator, pattern: []const u8, diag: ?*Diagnostic) Error!Ast {
    var p: Parser = .{ .arena = arena, .src = pattern, .diag = diag };
    if (pattern.len > limits.pattern) return p.fail(0, "pattern too long (at most 64 KiB)");
    if (!std.unicode.utf8ValidateSlice(pattern)) {
        var at: usize = 0;
        while (at < pattern.len) {
            const n = std.unicode.utf8ByteSequenceLength(pattern[at]) catch break;
            if (at + n > pattern.len or !std.unicode.utf8ValidateSlice(pattern[at..][0..n])) break;
            at += n;
        }
        return p.fail(at, "pattern is not valid UTF-8");
    }
    var flags: Flags = .{};
    const node = try p.alternation(&flags, 0);
    if (p.pos < p.src.len) {
        // Only an unmatched ')' stops the top level.
        return p.fail(p.pos, "unmatched ')'");
    }
    return .{ .node = node, .groups = p.groups, .names = p.names.items };
}

const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    diag: ?*Diagnostic,
    groups: u32 = 0,
    names: std.ArrayList([]const u8) = .empty,
    /// Classes from escapes (`\w`, `\p{Lu}`), built once per pattern:
    /// a `\w` is some 1500 ranges, and a pattern may hold thousands.
    /// Keyed by case flag, letter and property name.
    escapes: std.StringHashMapUnmanaged([]const Range) = .empty,

    fn fail(p: *Parser, pos: usize, message: []const u8) error{InvalidPattern} {
        if (p.diag) |d| d.* = .{ .pos = pos, .message = message };
        return error.InvalidPattern;
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else null;
    }

    fn startsWith(p: *const Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, p.src[p.pos..], s);
    }

    /// The code point at `pos`, moved past.
    fn next(p: *Parser) u21 {
        const n = std.unicode.utf8ByteSequenceLength(p.src[p.pos]) catch unreachable; // validated
        const cp = std.unicode.utf8Decode(p.src[p.pos..][0..n]) catch unreachable;
        p.pos += n;
        return cp;
    }

    /// Under `(?x)`: past spaces and `#` comments.
    fn skipSpace(p: *Parser, flags: Flags) void {
        if (!flags.x) return;
        while (p.peek()) |c| {
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0B or c == 0x0C) {
                p.pos += 1;
            } else if (c == '#') {
                while (p.peek()) |d| : (p.pos += 1) if (d == '\n') break;
            } else return;
        }
    }

    fn box(p: *Parser, n: Node) error{OutOfMemory}!*const Node {
        const b = try p.arena.create(Node);
        b.* = n;
        return b;
    }

    /// Alternatives up to a ')' or the end. `flags` may be changed by
    /// `(?i)` inside, for the rest of the group.
    fn alternation(p: *Parser, flags: *Flags, depth: usize) Error!Node {
        if (depth > limits.depth) return p.fail(p.pos, "groups nested too deeply (at most 200)");
        var alts: std.ArrayList(Node) = .empty;
        while (true) {
            try alts.append(p.arena, try p.concatenation(flags, depth));
            if (p.peek() == '|') {
                p.pos += 1;
            } else break;
        }
        return if (alts.items.len == 1) alts.items[0] else .{ .alt = alts.items };
    }

    fn concatenation(p: *Parser, flags: *Flags, depth: usize) Error!Node {
        var items: std.ArrayList(Node) = .empty;
        while (true) {
            p.skipSpace(flags.*);
            const c = p.peek() orelse break;
            if (c == '|' or c == ')') break;
            const a = try p.atom(flags, depth) orelse continue; // a flag group: nothing to add
            try items.append(p.arena, try p.quantified(a, flags.*));
        }
        return switch (items.items.len) {
            0 => .empty,
            1 => items.items[0],
            else => .{ .concat = items.items },
        };
    }

    /// `atom` with the quantifiers after it.
    fn quantified(p: *Parser, item: Node, flags: Flags) Error!Node {
        p.skipSpace(flags);
        const at = p.pos;
        const c = p.peek() orelse return item;
        var min: u32 = undefined;
        var max: ?u32 = undefined;
        switch (c) {
            '*' => {
                min = 0;
                max = null;
                p.pos += 1;
            },
            '+' => {
                min = 1;
                max = null;
                p.pos += 1;
            },
            '?' => {
                min = 0;
                max = 1;
                p.pos += 1;
            },
            '{' => {
                const bounds = try p.counted() orelse return item; // a literal '{'
                min = bounds[0];
                max = bounds[1];
            },
            else => return item,
        }
        if (item == .look) return p.fail(at, "nothing to repeat");
        var greedy = true;
        if (p.peek() == '?') {
            greedy = false;
            p.pos += 1;
        } else if (p.peek() == '+') {
            return p.fail(p.pos, "possessive quantifiers ('*+') aren't supported");
        }
        p.skipSpace(flags);
        if (p.peek()) |d| if (d == '*' or d == '+' or d == '?' or (d == '{' and p.isCounted())) {
            return p.fail(p.pos, "a quantifier can't follow another; put the first in a group");
        };
        return .{ .repeat = .{ .min = min, .max = max, .greedy = greedy, .node = try p.box(item) } };
    }

    fn isCounted(p: *Parser) bool {
        const save = p.pos;
        defer p.pos = save;
        return (p.counted() catch return true) != null;
    }

    /// `{n}`, `{n,}` or `{n,m}` at `pos`, moved past; null (not moved)
    /// when it isn't one: then '{' is a literal.
    fn counted(p: *Parser) Error!?struct { u32, ?u32 } {
        const start = p.pos;
        var i = p.pos + 1;
        const n0 = digits(p.src, &i) orelse return null;
        var max: ?u64 = n0;
        if (i < p.src.len and p.src[i] == ',') {
            i += 1;
            max = digits(p.src, &i);
        }
        if (i >= p.src.len or p.src[i] != '}') return null;
        p.pos = i + 1;
        if (n0 > limits.repeat or (max orelse 0) > limits.repeat) return p.fail(start, "repetition count too big (at most 1000)");
        if (max) |m| if (m < n0) return p.fail(start, "repetition range is backwards ({n,m} with m < n)");
        return .{ @intCast(n0), if (max) |m| @intCast(m) else null };
    }

    fn atom(p: *Parser, flags: *Flags, depth: usize) Error!?Node {
        const start = p.pos;
        const c = p.peek().?;
        switch (c) {
            '(' => return p.group(flags, depth),
            '[' => return try p.bracket(flags.*),
            '.' => {
                p.pos += 1;
                var s: Set = .{};
                if (flags.s) try s.add(p.arena, 0, class.max_cp) else {
                    try s.add(p.arena, 0, '\n' - 1);
                    try s.add(p.arena, '\n' + 1, class.max_cp);
                }
                return .{ .class = s.ranges.items };
            },
            '^' => {
                p.pos += 1;
                return .{ .look = if (flags.m) .start_line else .start_text };
            },
            '$' => {
                p.pos += 1;
                return .{ .look = if (flags.m) .end_line else .end_text };
            },
            '\\' => return try p.escape(flags.*),
            '*', '+', '?' => return p.fail(start, "nothing to repeat"),
            '{' => {
                if (try p.counted() != null) return p.fail(start, "nothing to repeat");
                p.pos = start;
                return try p.literal(p.next(), flags.*);
            },
            else => return try p.literal(p.next(), flags.*),
        }
    }

    /// A literal code point: under `(?i)`, a class of its cases.
    fn literal(p: *Parser, cp: u21, flags: Flags) Error!Node {
        if (!flags.i) return .{ .char = cp };
        // Uncased (most of a long literal): one lookup, no set.
        var at = class.orbitNext(cp) orelse return .{ .char = cp };
        var s: Set = .{};
        try s.add(p.arena, cp, cp);
        while (at != cp) : (at = class.orbitNext(at).?) try s.add(p.arena, at, at);
        s.canonical();
        return .{ .class = s.ranges.items };
    }

    fn group(p: *Parser, flags: *Flags, depth: usize) Error!?Node {
        const start = p.pos;
        p.pos += 1; // '('
        var inner = flags.*;
        var index: ?u32 = null;
        if (p.peek() == '?') {
            p.pos += 1;
            const unsupported = [_]struct { []const u8, []const u8 }{
                .{ "=", "lookahead ('(?=') isn't supported: matching stays linear in time without it" },
                .{ "!", "negative lookahead ('(?!') isn't supported: matching stays linear in time without it" },
                .{ "<=", "lookbehind ('(?<=') isn't supported: matching stays linear in time without it" },
                .{ "<!", "negative lookbehind ('(?<!') isn't supported: matching stays linear in time without it" },
                .{ ">", "atomic groups ('(?>') aren't supported" },
                .{ "#", "comment groups ('(?#') aren't supported; use (?x) and #" },
                .{ "P=", "backreferences ('(?P=name)') aren't supported: they make matching exponential" },
                .{ "R", "recursion ('(?R)') isn't supported" },
            };
            for (unsupported) |u| if (p.startsWith(u[0])) return p.fail(start, u[1]);
            if (p.startsWith("P<") or p.startsWith("<")) {
                p.pos += if (p.src[p.pos] == 'P') 2 else 1;
                index = try p.capture(try p.groupName());
            } else if (p.peek() == ':') {
                p.pos += 1;
            } else {
                // Flags: `(?i)` for the rest of the group, `(?i:...)`
                // inside it.
                var on = true;
                var any = false;
                while (true) {
                    const f = p.peek() orelse return p.fail(start, "unclosed group");
                    p.pos += 1;
                    switch (f) {
                        'i' => inner.i = on,
                        'm' => inner.m = on,
                        's' => inner.s = on,
                        'x' => inner.x = on,
                        '-' => {
                            if (!on) return p.fail(p.pos - 1, "two '-' in flags");
                            on = false;
                            continue;
                        },
                        ')' => {
                            if (!any) return p.fail(start, "empty flags group '(?)'");
                            flags.* = inner;
                            return null;
                        },
                        ':' => break,
                        else => return p.fail(p.pos - 1, "unknown flag (flags are i, m, s and x)"),
                    }
                    any = true;
                }
            }
        } else index = try p.capture("");
        const node = try p.alternation(&inner, depth + 1);
        if (p.peek() != ')') return p.fail(start, "unclosed group");
        p.pos += 1;
        return .{ .group = .{ .index = index, .node = try p.box(node) } };
    }

    fn capture(p: *Parser, name: []const u8) Error!u32 {
        if (p.groups >= limits.groups) return p.fail(p.pos, "too many groups (at most 1000)");
        if (name.len > 0) for (p.names.items) |n| if (std.mem.eql(u8, n, name)) return p.fail(p.pos, "two groups with one name");
        p.groups += 1;
        try p.names.append(p.arena, name);
        return p.groups;
    }

    /// `name>` of a named group.
    fn groupName(p: *Parser) Error![]const u8 {
        const start = p.pos;
        while (p.peek()) |c| : (p.pos += 1) {
            if (c == '>') break;
            const ok = std.ascii.isAlphabetic(c) or c == '_' or (p.pos > start and std.ascii.isDigit(c));
            if (!ok) return p.fail(p.pos, "a group name is letters, digits and '_', not starting with a digit");
        } else return p.fail(start, "unclosed group name");
        if (p.pos == start) return p.fail(start, "empty group name");
        const name = try p.arena.dupe(u8, p.src[start..p.pos]);
        p.pos += 1;
        return name;
    }

    /// An escape outside a bracket class.
    fn escape(p: *Parser, flags: Flags) Error!Node {
        const start = p.pos;
        p.pos += 1;
        const c = p.peek() orelse return p.fail(start, "pattern ends with '\\'");
        switch (c) {
            'A' => {
                p.pos += 1;
                return .{ .look = .start_text };
            },
            'z' => {
                p.pos += 1;
                return .{ .look = .end_text };
            },
            'b' => {
                p.pos += 1;
                return .{ .look = .word };
            },
            'B' => {
                p.pos += 1;
                return .{ .look = .not_word };
            },
            '1'...'9' => return p.fail(start, "backreferences ('\\1') aren't supported: they make matching exponential"),
            'k' => return p.fail(start, "backreferences ('\\k<name>') aren't supported: they make matching exponential"),
            'Z' => return p.fail(start, "'\\Z' isn't supported; use '\\z' (end of text) or '$'"),
            'G', 'K' => return p.fail(start, "'\\G' and '\\K' aren't supported"),
            else => {},
        }
        p.pos = start;
        if (try p.classEscape(flags)) |ranges| return .{ .class = ranges };
        p.pos = start;
        return try p.literal(try p.charEscape(), flags);
    }

    /// The class of a `\d \w \s \D \W \S \p.. \P..` at `pos` (on the
    /// '\'), moved past (closed under case for `(?i)`); null (not moved)
    /// for other escapes. Shared: built once per pattern.
    fn classEscape(p: *Parser, flags: Flags) Error!?[]const Range {
        const start = p.pos;
        if (p.pos + 1 >= p.src.len) return null;
        const c = p.src[p.pos + 1];
        var key_buf: [2 + max_property]u8 = undefined;
        key_buf[0] = if (flags.i) 'i' else '-';
        key_buf[1] = c;
        var key: []const u8 = key_buf[0..2];
        switch (c) {
            'd', 'w', 's', 'D', 'W', 'S' => p.pos += 2,
            'p', 'P' => {
                p.pos += 2;
                const name = try p.propertyName(start, key_buf[2..]);
                key = key_buf[0 .. 2 + name.len];
            },
            else => return null,
        }
        if (p.escapes.get(key)) |ranges| return ranges;
        var one: Set = .{};
        if (c == 'p' or c == 'P') {
            if (!try addProperty(&one, p.arena, key[2..])) return p.fail(start, "unknown Unicode property; supported: general categories (L, Lu, Letter, Nd...), Any, ASCII");
            one.canonical();
        } else try class.perl(&one, p.arena, std.ascii.toLower(c));
        if (flags.i) try one.caseClose(p.arena);
        if (std.ascii.isUpper(c)) try one.negate(p.arena);
        try p.escapes.put(p.arena, try p.arena.dupe(u8, key), one.ranges.items);
        return one.ranges.items;
    }

    /// The name after `\p` (one letter, or `{...}`), moved past, made
    /// loose (UAX #44 LM3: case, spaces, '-' and '_' ignored) into `buf`.
    fn propertyName(p: *Parser, start: usize, buf: []u8) Error![]const u8 {
        const raw = if (p.peek() == '{') name: {
            const close = std.mem.indexOfScalarPos(u8, p.src, p.pos, '}') orelse return p.fail(start, "unclosed '\\p{'");
            const n = p.src[p.pos + 1 .. close];
            p.pos = close + 1;
            break :name n;
        } else if (p.peek()) |c| name: {
            if (!std.ascii.isAlphabetic(c)) return p.fail(start, "'\\p' needs a property: '\\pL' or '\\p{Lu}'");
            p.pos += 1;
            break :name p.src[p.pos - 1 .. p.pos];
        } else return p.fail(start, "'\\p' needs a property: '\\pL' or '\\p{Lu}'");
        var n: usize = 0;
        for (raw) |c| if (!std.ascii.isWhitespace(c) and c != '-' and c != '_') {
            if (n == buf.len) return p.fail(start, "unknown Unicode property; supported: general categories (L, Lu, Letter, Nd...), Any, ASCII");
            buf[n] = std.ascii.toLower(c);
            n += 1;
        };
        // LM3 also ignores a leading "is": `Is_Lu` is `Lu`.
        if (n > 2 and std.mem.eql(u8, buf[0..2], "is")) {
            std.mem.copyForwards(u8, buf[0 .. n - 2], buf[2..n]);
            n -= 2;
        }
        return buf[0..n];
    }

    /// One code point from an escape at `pos` (on the '\'), moved past.
    fn charEscape(p: *Parser) Error!u21 {
        const start = p.pos;
        p.pos += 1;
        const c = p.peek() orelse return p.fail(start, "pattern ends with '\\'");
        p.pos += 1;
        switch (c) {
            'n' => return '\n',
            't' => return '\t',
            'r' => return '\r',
            'f' => return 0x0C,
            'v' => return 0x0B,
            'a' => return 0x07,
            'e' => return 0x1B,
            '0' => return 0,
            'x', 'u' => {
                const n: usize = if (c == 'x') 2 else 4;
                var hex: []const u8 = undefined;
                if (p.peek() == '{') {
                    const close = std.mem.indexOfScalarPos(u8, p.src, p.pos, '}') orelse return p.fail(start, "unclosed '\\x{'");
                    hex = p.src[p.pos + 1 .. close];
                    p.pos = close + 1;
                } else {
                    if (p.pos + n > p.src.len) return p.fail(start, "'\\x' needs two hex digits, '\\u' four, or braces: '\\x{1F600}'");
                    hex = p.src[p.pos..][0..n];
                    p.pos += n;
                }
                if (hex.len == 0 or hex.len > 6) return p.fail(start, "bad hex digits in escape");
                for (hex) |h| if (!std.ascii.isHex(h)) return p.fail(start, "bad hex digits in escape");
                const v = std.fmt.parseInt(u32, hex, 16) catch unreachable; // 1-6 hex digits
                if (v > class.max_cp or (v >= 0xD800 and v <= 0xDFFF)) return p.fail(start, "escape is not a Unicode scalar value");
                return @intCast(v);
            },
            else => {
                // Any punctuation escaped is itself.
                if (c < 0x80 and !std.ascii.isAlphanumeric(c) and c > ' ') return c;
                if (c == ' ') return ' '; // `\ ` under (?x)
                return p.fail(start, "unknown escape");
            },
        }
    }

    /// `[...]`.
    fn bracket(p: *Parser, flags: Flags) Error!Node {
        const start = p.pos;
        p.pos += 1;
        var negated = false;
        if (p.peek() == '^') {
            negated = true;
            p.pos += 1;
        }
        var s: Set = .{};
        // Escape classes added so far: each shared set once.
        var added: std.ArrayList([*]const Range) = .empty;
        var first = true;
        while (true) {
            p.skipSpace(flags);
            const c = p.peek() orelse return p.fail(start, "unclosed '['");
            if (c == ']' and !first) {
                p.pos += 1;
                break;
            }
            first = false;
            if (p.startsWith("[:")) {
                if (try p.posix(&s, flags)) continue;
            }
            if (c == '\\') if (try p.classEscape(flags)) |ranges| {
                for (added.items) |a| {
                    if (a == ranges.ptr) break;
                } else {
                    try added.append(p.arena, ranges.ptr);
                    try s.addSet(p.arena, ranges);
                }
                continue;
            };
            const lo = try p.bracketChar();
            const after_lo = p.pos;
            // A range: `lo-hi`, with spaces around '-' under (?x). A '-'
            // with only ']' (or nothing) after it is literal.
            p.skipSpace(flags);
            const is_range = p.peek() == '-' and range: {
                p.pos += 1;
                p.skipSpace(flags);
                break :range p.peek() != null and p.peek() != ']';
            };
            if (!is_range) {
                p.pos = after_lo; // the spaces and '-' are read next time round
                try s.add(p.arena, lo, lo);
                continue;
            }
            if (p.peek() == '\\' and p.pos + 1 < p.src.len and std.mem.indexOfScalar(u8, "dwsDWSpP", p.src[p.pos + 1]) != null)
                return p.fail(p.pos, "a range can't end in a class");
            const hi = try p.bracketChar();
            if (hi < lo) return p.fail(start, "class range is backwards");
            try s.add(p.arena, lo, hi);
        }
        s.canonical();
        if (flags.i) try s.caseClose(p.arena);
        if (negated) try s.negate(p.arena);
        return .{ .class = s.ranges.items };
    }

    fn bracketChar(p: *Parser) Error!u21 {
        if (p.peek() == '\\') return p.charEscape();
        return p.next();
    }

    /// `[:alpha:]` (ASCII) inside a bracket, added to `s` (closed under
    /// case for `(?i)` before `[:^..:]` negates it); false (not moved)
    /// when it isn't one: `:]` must follow the name.
    fn posix(p: *Parser, s: *Set, flags: Flags) Error!bool {
        var close = p.pos + 2;
        if (close < p.src.len and p.src[close] == '^') close += 1;
        while (close < p.src.len and std.ascii.isAlphabetic(p.src[close])) close += 1;
        if (!std.mem.startsWith(u8, p.src[close..], ":]")) return false;
        var name = p.src[p.pos + 2 .. close];
        const negated = name.len > 0 and name[0] == '^';
        if (negated) name = name[1..];
        const Posix = struct { []const u8, []const Range };
        const table = [_]Posix{
            .{ "alnum", &.{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = 'a', .hi = 'z' } } },
            .{ "alpha", &.{ .{ .lo = 'A', .hi = 'Z' }, .{ .lo = 'a', .hi = 'z' } } },
            .{ "ascii", &.{.{ .lo = 0, .hi = 0x7F }} },
            .{ "blank", &.{ .{ .lo = '\t', .hi = '\t' }, .{ .lo = ' ', .hi = ' ' } } },
            .{ "cntrl", &.{ .{ .lo = 0, .hi = 0x1F }, .{ .lo = 0x7F, .hi = 0x7F } } },
            .{ "digit", &.{.{ .lo = '0', .hi = '9' }} },
            .{ "graph", &.{.{ .lo = '!', .hi = '~' }} },
            .{ "lower", &.{.{ .lo = 'a', .hi = 'z' }} },
            .{ "print", &.{.{ .lo = ' ', .hi = '~' }} },
            .{ "punct", &.{ .{ .lo = '!', .hi = '/' }, .{ .lo = ':', .hi = '@' }, .{ .lo = '[', .hi = '`' }, .{ .lo = '{', .hi = '~' } } },
            .{ "space", &.{ .{ .lo = '\t', .hi = 0x0D }, .{ .lo = ' ', .hi = ' ' } } },
            .{ "upper", &.{.{ .lo = 'A', .hi = 'Z' }} },
            .{ "word", &.{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = '_', .hi = '_' }, .{ .lo = 'a', .hi = 'z' } } },
            .{ "xdigit", &.{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'F' }, .{ .lo = 'a', .hi = 'f' } } },
        };
        for (table) |t| if (std.mem.eql(u8, t[0], name)) {
            var one: Set = .{};
            try one.addSet(p.arena, t[1]);
            if (flags.i) try one.caseClose(p.arena);
            if (negated) try one.negate(p.arena);
            try s.addSet(p.arena, one.ranges.items);
            p.pos = close + 2;
            return true;
        };
        return p.fail(p.pos, "unknown POSIX class");
    }
};

/// Reads decimal digits at `i` (moved past); null if none or too many.
fn digits(src: []const u8, i: *usize) ?u64 {
    const start = i.*;
    var v: u64 = 0;
    while (i.* < src.len and std.ascii.isDigit(src[i.*])) : (i.* += 1) {
        // Saturates: past any limit, and reported as too big.
        v = @min(v * 10 + (src[i.*] - '0'), std.math.maxInt(u32));
    }
    return if (i.* == start) null else v;
}

/// Adds the code points of Unicode property `name` (a general category
/// by short or long name, `Any`, `ASCII`) to `s`; false if unknown.
// ponytail: no scripts (\p{Greek}) or binary properties (\p{Alphabetic});
// both want tables generated from Scripts.txt and PropList.txt.
/// Longest property name looked up (`connectorpunctuation` is 20).
const max_property = 40;

fn addProperty(s: *Set, gpa: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!bool {
    var buf: [max_property]u8 = undefined;
    if (raw.len > buf.len) return false;
    // Loose matching (UAX #44 LM3): case, spaces, '-' and '_' ignored.
    var n: usize = 0;
    for (raw) |c| if (c != ' ' and c != '-' and c != '_') {
        buf[n] = std.ascii.toLower(c);
        n += 1;
    };
    const name = buf[0..n];
    if (std.mem.eql(u8, name, "any")) {
        try s.add(gpa, 0, class.max_cp);
        return true;
    }
    if (std.mem.eql(u8, name, "ascii")) {
        try s.add(gpa, 0, 0x7F);
        return true;
    }
    const Group = struct { []const u8, []const u8, []const u8 }; // short, long, categories
    const groups = [_]Group{
        .{ "l", "letter", "lu ll lt lm lo" },
        .{ "lc", "casedletter", "lu ll lt" },
        .{ "m", "mark", "mn mc me" },
        .{ "n", "number", "nd nl no" },
        .{ "p", "punctuation", "pc pd ps pe pi pf po" },
        .{ "s", "symbol", "sm sc sk so" },
        .{ "z", "separator", "zs zl zp" },
        .{ "c", "other", "cc cf cs co cn" },
        .{ "lu", "uppercaseletter", "lu" },
        .{ "ll", "lowercaseletter", "ll" },
        .{ "lt", "titlecaseletter", "lt" },
        .{ "lm", "modifierletter", "lm" },
        .{ "lo", "otherletter", "lo" },
        .{ "mn", "nonspacingmark", "mn" },
        .{ "mc", "spacingmark", "mc" },
        .{ "me", "enclosingmark", "me" },
        .{ "nd", "decimalnumber", "nd" },
        .{ "nl", "letternumber", "nl" },
        .{ "no", "othernumber", "no" },
        .{ "pc", "connectorpunctuation", "pc" },
        .{ "pd", "dashpunctuation", "pd" },
        .{ "ps", "openpunctuation", "ps" },
        .{ "pe", "closepunctuation", "pe" },
        .{ "pi", "initialpunctuation", "pi" },
        .{ "pf", "finalpunctuation", "pf" },
        .{ "po", "otherpunctuation", "po" },
        .{ "sm", "mathsymbol", "sm" },
        .{ "sc", "currencysymbol", "sc" },
        .{ "sk", "modifiersymbol", "sk" },
        .{ "so", "othersymbol", "so" },
        .{ "zs", "spaceseparator", "zs" },
        .{ "zl", "lineseparator", "zl" },
        .{ "zp", "paragraphseparator", "zp" },
        .{ "cc", "control", "cc" },
        .{ "cf", "format", "cf" },
        .{ "cs", "surrogate", "cs" },
        .{ "co", "privateuse", "co" },
        .{ "cn", "unassigned", "cn" },
    };
    for (groups) |g| if (std.mem.eql(u8, name, g[0]) or std.mem.eql(u8, name, g[1])) {
        var it = std.mem.tokenizeScalar(u8, g[2], ' ');
        var next: u32 = 0;
        var want = std.EnumSet(zui.category.Category){};
        while (it.next()) |cat| want.insert(std.meta.stringToEnum(zui.category.Category, cat).?);
        for (zui.category.ranges) |r| {
            if (r.lo > next and want.contains(.cn)) try s.add(gpa, @intCast(next), r.lo - 1);
            if (want.contains(r.cat)) try s.add(gpa, r.lo, r.hi);
            next = @as(u32, r.hi) + 1;
        }
        if (next <= class.max_cp and want.contains(.cn)) try s.add(gpa, @intCast(next), class.max_cp);
        return true;
    };
    return false;
}

const testing = std.testing;

fn parseOk(arena: std.mem.Allocator, pattern: []const u8) !Ast {
    var d: Diagnostic = .{};
    return parse(arena, pattern, &d) catch |e| {
        std.debug.print("{s}: {s} at {d}\n", .{ pattern, d.message, d.pos });
        return e;
    };
}

test "literals, concatenation, alternation and groups make a tree" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ast = try parseOk(a.allocator(), "ab|(c)");
    try testing.expectEqual(1, ast.groups);
    const alt = ast.node.alt;
    try testing.expectEqual(2, alt.len);
    try testing.expectEqual(@as(u21, 'a'), alt[0].concat[0].char);
    try testing.expectEqual(@as(?u32, 1), alt[1].group.index);
}

test "repetition: greedy, lazy and counted" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const r = (try parseOk(a.allocator(), "a{2,5}?")).node.repeat;
    try testing.expectEqual(2, r.min);
    try testing.expectEqual(@as(?u32, 5), r.max);
    try testing.expect(!r.greedy);
    try testing.expectEqual(@as(?u32, null), (try parseOk(a.allocator(), "a{3,}")).node.repeat.max);
    // Not a counted repetition: a literal '{'.
    try testing.expectEqual(@as(u21, '{'), (try parseOk(a.allocator(), "a{x")).node.concat[1].char);
}

test "named groups, flags for the rest of a group and inside one" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ast = try parseOk(a.allocator(), "(?P<year>\\d+)-(?<month>x)(?i)k(?-i:k)");
    try testing.expectEqualStrings("year", ast.names[0]);
    try testing.expectEqualStrings("month", ast.names[1]);
    const items = ast.node.concat;
    try testing.expect(items[3] == .class); // (?i)k: k, K and the Kelvin sign
    try testing.expectEqual(@as(u21, 'k'), items[4].group.node.char);
}

test "(?x) ignores spaces and comments" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ast = try parseOk(a.allocator(), "(?x) a  b # comment\n c\\ d");
    const items = ast.node.concat;
    try testing.expectEqual(5, items.len);
    try testing.expectEqual(@as(u21, ' '), items[3].char);
}

test "classes: ranges, negation, Perl and Unicode classes, POSIX" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const c = (try parseOk(a.allocator(), "[a-c\\d_[:space:]]")).node.class;
    for ([_]u21{ 'b', '5', '_', ' ', 0x0663 }) |cp| try testing.expect(class.contains(c, cp));
    try testing.expect(!class.contains(c, 'd'));
    const n = (try parseOk(a.allocator(), "[^]a]")).node.class;
    try testing.expect(!class.contains(n, ']') and !class.contains(n, 'a') and class.contains(n, 'b'));
    const l = (try parseOk(a.allocator(), "\\p{Lu}")).node.class;
    try testing.expect(class.contains(l, 'A') and !class.contains(l, 'a'));
    const nl = (try parseOk(a.allocator(), "\\PL")).node.class;
    try testing.expect(!class.contains(nl, 'a') and class.contains(nl, '1'));
    const long = (try parseOk(a.allocator(), "\\p{Decimal_Number}")).node.class;
    try testing.expect(class.contains(long, '9'));
    // (?i) closes a class under case before negating it.
    const ni = (try parseOk(a.allocator(), "(?i)[^a]")).node.class;
    try testing.expect(!class.contains(ni, 'A') and class.contains(ni, 'b'));
}

test "dot takes newlines only under (?s); ^ and $ are lines under (?m)" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    try testing.expect(!class.contains((try parseOk(a.allocator(), ".")).node.class, '\n'));
    try testing.expect(class.contains((try parseOk(a.allocator(), "(?s).")).node.class, '\n'));
    try testing.expectEqual(Look.start_text, (try parseOk(a.allocator(), "^")).node.look);
    try testing.expectEqual(Look.end_line, (try parseOk(a.allocator(), "(?m)$")).node.look);
}

test "escapes: control characters, hex and Unicode, punctuation" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const items = (try parseOk(a.allocator(), "\\n\\x41\\x{1F600}\\u00e9\\.")).node.concat;
    try testing.expectEqual(@as(u21, '\n'), items[0].char);
    try testing.expectEqual(@as(u21, 'A'), items[1].char);
    try testing.expectEqual(@as(u21, 0x1F600), items[2].char);
    try testing.expectEqual(@as(u21, 0xE9), items[3].char);
    try testing.expectEqual(@as(u21, '.'), items[4].char);
}

/// The error `pattern` gives, and where.
fn expectError(pattern: []const u8, pos: usize, says: []const u8) !void {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidPattern, parse(a.allocator(), pattern, &d));
    if (std.mem.indexOf(u8, d.message, says) == null) {
        std.debug.print("{s}: got \"{s}\"\n", .{ pattern, d.message });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(pos, d.pos);
}

test "what isn't supported is an error naming it" {
    try expectError("(a)\\1", 3, "backreferences");
    try expectError("x(?=y)", 1, "lookahead");
    try expectError("x(?<!y)", 1, "lookbehind");
    try expectError("(?>a)", 0, "atomic");
    try expectError("a*+", 2, "possessive");
    try expectError("\\p{Greek}", 0, "unknown Unicode property");
}

test "malformed patterns are errors that say where" {
    try expectError("(ab", 0, "unclosed group");
    try expectError("ab)", 2, "unmatched ')'");
    try expectError("[ab", 0, "unclosed '['");
    try expectError("*a", 0, "nothing to repeat");
    try expectError("a**", 2, "can't follow another");
    try expectError("a{5,2}", 1, "backwards");
    try expectError("a{1001}", 1, "too big");
    try expectError("[z-a]", 0, "backwards");
    try expectError("\\q", 0, "unknown escape");
    try expectError("(?q)", 2, "unknown flag");
    try expectError("(?P<1a>x)", 4, "group name");
    try expectError("(?<n>a)(?<n>b)", 12, "one name");
    try expectError("a\xff", 1, "UTF-8");
    try expectError("\\", 0, "ends with");
}

test "hex escapes take hex digits only; a huge count is too big, not a literal" {
    try expectError("\\x+1", 0, "hex");
    try expectError("\\x{1_0}", 0, "hex");
    try expectError("a{12345678901}", 1, "too big");
}

test "every truncated prefix of a valid pattern parses or fails cleanly" {
    const pattern = "(?P<n>[a-c\\d[:alpha:]]+?)|\\p{Lu}{2,5}(?i:x\\b)\\x{1F600}$";
    for (0..pattern.len + 1) |n| {
        var a = std.heap.ArenaAllocator.init(testing.allocator);
        defer a.deinit();
        var d: Diagnostic = .{};
        _ = parse(a.allocator(), pattern[0..n], &d) catch |e| {
            try testing.expectEqual(error.InvalidPattern, e);
            try testing.expect(d.message.len > 0 and d.pos <= n);
        };
    }
}

test "a pattern full of big classes takes little memory: each class is built once" {
    var buf: [limits.pattern]u8 = undefined;
    var n: usize = 0;
    buf[0] = '(';
    @memcpy(buf[1..5], "?i)[");
    n = 5;
    while (n + 3 <= buf.len - 1) : (n += 2) @memcpy(buf[n..][0..2], "\\W");
    buf[n] = ']';
    n += 1;
    // Counting what the arena takes.
    var counting = std.heap.ArenaAllocator.init(testing.allocator);
    defer counting.deinit();
    _ = try parse(counting.allocator(), buf[0..n], null);
    try testing.expect(counting.queryCapacity() < 16 << 20);
}

test "group names belong to the arena, not the pattern's buffer" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var buf = "(?<name>a)".*;
    const ast = try parse(a.allocator(), &buf, null);
    @memset(&buf, 'x');
    try testing.expectEqualStrings("name", ast.names[0]);
}

test "nesting is bounded, not a stack overflow" {
    var buf: [2 * (limits.depth + 10)]u8 = undefined;
    @memset(buf[0 .. buf.len / 2], '(');
    @memset(buf[buf.len / 2 ..], ')');
    try expectError(&buf, limits.depth + 1, "nested too deeply");
}
