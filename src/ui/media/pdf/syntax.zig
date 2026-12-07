// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! PDF's object syntax: the tokens of a file or a content stream, and
//! the objects they make (numbers, strings, names, arrays, dictionaries,
//! references, streams).
//!
//! Spec: ISO 32000-1 (PDF 1.7), 7.2 Lexical conventions and 7.3 Objects,
//! https://opensource.adobe.com/dc-acrobat-sdk-docs/pdfstandards/PDF32000_2008.pdf
//!
//! Untrusted input: anything malformed is `error.Malformed`, never a
//! crash; arrays and dictionaries nest at most `max_depth` deep.

const std = @import("std");
const testing = std.testing;

/// Most arrays and dictionaries open inside each other.
pub const max_depth = 64;

/// Why an object couldn't be read.
pub const Error = error{
    /// Not PDF syntax.
    Malformed,
    /// The input ended where an object was expected.
    End,
} || std.mem.Allocator.Error;

/// An indirect object's number and generation.
pub const Ref = struct { num: u32, gen: u16 };

/// A dictionary: names to objects.
pub const Dict = struct {
    keys: []const []const u8 = &.{},
    values: []const Object = &.{},

    /// The value for `key` (the first, if it's there twice).
    pub fn get(d: Dict, key: []const u8) ?Object {
        for (d.keys, d.values) |k, v| if (std.mem.eql(u8, k, key)) return v;
        return null;
    }
};

/// A stream: its dictionary and its bytes as stored (still encoded).
pub const Stream = struct { dict: Dict, data: []const u8 };

/// A PDF object. Strings and names are decoded (escapes, #xx).
pub const Object = union(enum) {
    null,
    boolean: bool,
    integer: i64,
    real: f64,
    string: []const u8,
    name: []const u8,
    array: []const Object,
    dict: Dict,
    ref: Ref,
    stream: Stream,

    /// A number as a float, or null if it isn't one.
    pub fn number(o: Object) ?f64 {
        return switch (o) {
            .integer => |i| @floatFromInt(i),
            .real => |r| r,
            else => null,
        };
    }
};

/// One token.
pub const Token = union(enum) {
    integer: i64,
    real: f64,
    string: []const u8,
    name: []const u8,
    /// A bare word: true, obj, R, an operator in a content stream.
    keyword: []const u8,
    array_open,
    array_close,
    dict_open,
    dict_close,
    /// `{`, `}` (PostScript functions), or a stray delimiter.
    other: u8,
};

/// An indirect object's number and generation, and the object.
pub const Indirect = struct { ref: Ref, object: Object };

/// What `Parser.indirectHead` read: the object, and whether a stream's
/// data follows.
pub const Head = struct { ref: Ref, object: Object, stream: bool };

/// Reads tokens and objects from `s`, allocating with `a` (an arena:
/// nothing is freed one by one).
pub const Parser = struct {
    s: []const u8,
    i: usize = 0,
    a: std.mem.Allocator,

    /// PDF whitespace: NUL, tab, newline, form feed, return, space.
    pub fn isSpaceByte(c: u8) bool {
        return isSpace(c);
    }

    fn isSpace(c: u8) bool {
        return c == 0 or c == 9 or c == 10 or c == 12 or c == 13 or c == 32;
    }

    fn isDelim(c: u8) bool {
        return switch (c) {
            '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
            else => false,
        };
    }

    /// Skips whitespace and comments.
    pub fn skip(p: *Parser) void {
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (isSpace(c)) {
                p.i += 1;
            } else if (c == '%') {
                while (p.i < p.s.len and p.s[p.i] != '\n' and p.s[p.i] != '\r') p.i += 1;
            } else break;
        }
    }

    /// The next token.
    pub fn token(p: *Parser) Error!Token {
        p.skip();
        if (p.i >= p.s.len) return error.End;
        const c = p.s[p.i];
        switch (c) {
            '[' => {
                p.i += 1;
                return .array_open;
            },
            ']' => {
                p.i += 1;
                return .array_close;
            },
            '{', '}', ')' => {
                p.i += 1;
                return .{ .other = c };
            },
            '(' => return .{ .string = try p.literal() },
            '<' => {
                if (p.i + 1 < p.s.len and p.s[p.i + 1] == '<') {
                    p.i += 2;
                    return .dict_open;
                }
                return .{ .string = try p.hex() };
            },
            '>' => {
                if (p.i + 1 < p.s.len and p.s[p.i + 1] == '>') {
                    p.i += 2;
                    return .dict_close;
                }
                p.i += 1;
                return .{ .other = c };
            },
            '/' => {
                p.i += 1;
                return .{ .name = try p.nameRest() };
            },
            else => {},
        }
        const start = p.i;
        while (p.i < p.s.len and !isSpace(p.s[p.i]) and !isDelim(p.s[p.i])) p.i += 1;
        const word = p.s[start..p.i];
        return numberOf(word) orelse .{ .keyword = word };
    }

    fn numberOf(w: []const u8) ?Token {
        var i: usize = 0;
        if (i < w.len and (w[i] == '+' or w[i] == '-')) i += 1;
        var digits = false;
        var dot = false;
        while (i < w.len) : (i += 1) switch (w[i]) {
            '0'...'9' => digits = true,
            '.' => {
                if (dot) return null;
                dot = true;
            },
            else => return null,
        };
        if (!digits) return null;
        if (!dot) if (std.fmt.parseInt(i64, w, 10)) |v| return .{ .integer = v } else |_| {};
        const v = std.fmt.parseFloat(f64, if (w[w.len - 1] == '.') w[0 .. w.len - 1] else w) catch return null;
        return .{ .real = v };
    }

    fn literal(p: *Parser) Error![]const u8 {
        p.i += 1; // (
        var out: std.ArrayList(u8) = .empty;
        var depth: usize = 1;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            p.i += 1;
            switch (c) {
                '(' => {
                    depth += 1;
                    try out.append(p.a, c);
                },
                ')' => {
                    depth -= 1;
                    if (depth == 0) return out.items;
                    try out.append(p.a, c);
                },
                '\r' => {
                    // An end of line, whatever its form, is a newline.
                    if (p.i < p.s.len and p.s[p.i] == '\n') p.i += 1;
                    try out.append(p.a, '\n');
                },
                '\\' => {
                    if (p.i >= p.s.len) break;
                    const e = p.s[p.i];
                    p.i += 1;
                    switch (e) {
                        'n' => try out.append(p.a, '\n'),
                        'r' => try out.append(p.a, '\r'),
                        't' => try out.append(p.a, '\t'),
                        'b' => try out.append(p.a, 8),
                        'f' => try out.append(p.a, 12),
                        '0'...'7' => {
                            var v: u32 = e - '0';
                            var n: usize = 1;
                            while (n < 3 and p.i < p.s.len and p.s[p.i] >= '0' and p.s[p.i] <= '7') : (n += 1) {
                                v = v * 8 + (p.s[p.i] - '0');
                                p.i += 1;
                            }
                            try out.append(p.a, @truncate(v));
                        },
                        '\r' => {
                            if (p.i < p.s.len and p.s[p.i] == '\n') p.i += 1;
                        },
                        '\n' => {},
                        else => try out.append(p.a, e),
                    }
                },
                else => try out.append(p.a, c),
            }
        }
        return error.Malformed;
    }

    fn hex(p: *Parser) Error![]const u8 {
        p.i += 1; // <
        var out: std.ArrayList(u8) = .empty;
        var half: ?u8 = null;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            p.i += 1;
            if (c == '>') {
                if (half) |h| try out.append(p.a, h << 4);
                return out.items;
            }
            if (isSpace(c)) continue;
            const v = std.fmt.charToDigit(c, 16) catch return error.Malformed;
            if (half) |h| {
                try out.append(p.a, h << 4 | v);
                half = null;
            } else half = v;
        }
        return error.Malformed;
    }

    fn nameRest(p: *Parser) Error![]const u8 {
        const start = p.i;
        while (p.i < p.s.len and !isSpace(p.s[p.i]) and !isDelim(p.s[p.i])) p.i += 1;
        const raw = p.s[start..p.i];
        if (std.mem.indexOfScalar(u8, raw, '#') == null) return raw;
        var out = try p.a.alloc(u8, raw.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '#' and i + 3 <= raw.len) {
                if (std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16)) |v| {
                    out[n] = v;
                    n += 1;
                    i += 3;
                    continue;
                } else |_| {}
            }
            out[n] = raw[i];
            n += 1;
            i += 1;
        }
        return out[0..n];
    }

    /// The next object.
    pub fn object(p: *Parser) Error!Object {
        return p.objectFrom(try p.token(), 0);
    }

    /// The object that starts with `t` (reading the rest of an array or
    /// dictionary, or a reference's `G R`).
    pub fn objectFrom(p: *Parser, t: Token, depth: usize) Error!Object {
        if (depth >= max_depth) return error.Malformed;
        switch (t) {
            .integer => |n| {
                // "N G R" is a reference.
                const save = p.i;
                if (n >= 0 and n <= std.math.maxInt(u32)) ref: {
                    const g = p.token() catch break :ref;
                    if (g != .integer or g.integer < 0 or g.integer > std.math.maxInt(u16)) break :ref;
                    const r = p.token() catch break :ref;
                    if (r == .keyword and std.mem.eql(u8, r.keyword, "R"))
                        return .{ .ref = .{ .num = @intCast(n), .gen = @intCast(g.integer) } };
                }
                p.i = save;
                return .{ .integer = n };
            },
            .real => |r| return .{ .real = r },
            .string => |s| return .{ .string = s },
            .name => |s| return .{ .name = s },
            .keyword => |k| {
                if (std.mem.eql(u8, k, "true")) return .{ .boolean = true };
                if (std.mem.eql(u8, k, "false")) return .{ .boolean = false };
                if (std.mem.eql(u8, k, "null")) return .null;
                return error.Malformed;
            },
            .array_open => {
                var items: std.ArrayList(Object) = .empty;
                while (true) {
                    const x = p.token() catch |e| return if (e == error.End) error.Malformed else e;
                    if (x == .array_close) return .{ .array = items.items };
                    try items.append(p.a, try p.objectFrom(x, depth + 1));
                }
            },
            .dict_open => {
                var keys: std.ArrayList([]const u8) = .empty;
                var values: std.ArrayList(Object) = .empty;
                while (true) {
                    const k = p.token() catch |e| return if (e == error.End) error.Malformed else e;
                    if (k == .dict_close) return .{ .dict = .{ .keys = keys.items, .values = values.items } };
                    if (k != .name) return error.Malformed;
                    const v = p.token() catch |e| return if (e == error.End) error.Malformed else e;
                    if (v == .dict_close) return error.Malformed;
                    try keys.append(p.a, k.name);
                    try values.append(p.a, try p.objectFrom(v, depth + 1));
                }
            },
            .array_close, .dict_close, .other => return error.Malformed,
        }
    }

    /// An indirect object's start: `N G obj`, the object, and either
    /// `endobj` or, after a dictionary, `stream` (`Head.stream`: finish
    /// it with `indirectEnd`, once its length is known).
    pub fn indirectHead(p: *Parser) Error!Head {
        const n = try p.token();
        const g = try p.token();
        const k = try p.token();
        if (n != .integer or g != .integer or k != .keyword or !std.mem.eql(u8, k.keyword, "obj")) return error.Malformed;
        if (n.integer < 0 or n.integer > std.math.maxInt(u32) or g.integer < 0 or g.integer > std.math.maxInt(u16)) return error.Malformed;
        const ref: Ref = .{ .num = @intCast(n.integer), .gen = @intCast(g.integer) };
        const o = try p.object();
        const t = try p.token();
        if (o == .dict and t == .keyword and std.mem.eql(u8, t.keyword, "stream")) return .{ .ref = ref, .object = o, .stream = true };
        if (t != .keyword or !std.mem.eql(u8, t.keyword, "endobj")) return error.Malformed;
        return .{ .ref = ref, .object = o, .stream = false };
    }

    /// Finishes the object `h` starts: a stream's data, then `endobj`.
    /// `ref_length`: its /Length when that's a reference, resolved by
    /// the caller; without it (or when the length is wrong) the data runs
    /// to `endstream`.
    pub fn indirectEnd(p: *Parser, h: Head, ref_length: ?i64) Error!Indirect {
        if (!h.stream) return .{ .ref = h.ref, .object = h.object };
        const d = h.object.dict;
        const len: ?i64 = if (d.get("Length")) |l| switch (l) {
            .integer => |v| v,
            .ref => ref_length,
            else => null,
        } else null;
        const o: Object = .{ .stream = .{ .dict = d, .data = try p.streamData(len) } };
        const t = try p.token();
        if (t != .keyword or !std.mem.eql(u8, t.keyword, "endobj")) return error.Malformed;
        return .{ .ref = h.ref, .object = o };
    }

    /// An indirect object at the parser's place: `N G obj ... endobj`,
    /// with its stream if it has one (a length given as a reference not
    /// followed: the data runs to `endstream`).
    pub fn indirect(p: *Parser) Error!Indirect {
        return p.indirectEnd(try p.indirectHead(), null);
    }

    fn streamData(p: *Parser, len: ?i64) Error![]const u8 {
        // The data starts after the end of line that follows `stream`.
        if (p.i < p.s.len and p.s[p.i] == '\r') p.i += 1;
        if (p.i < p.s.len and p.s[p.i] == '\n') p.i += 1;
        const start = p.i;
        if (len) |l| if (l >= 0 and l <= p.s.len - start) {
            var e = start + @as(usize, @intCast(l));
            while (e < p.s.len and isSpace(p.s[e])) e += 1;
            if (std.mem.startsWith(u8, p.s[e..], "endstream")) {
                p.i = e + "endstream".len;
                return p.s[start .. start + @as(usize, @intCast(l))];
            }
        };
        const at = std.mem.indexOfPos(u8, p.s, start, "endstream") orelse return error.Malformed;
        var end = at;
        if (end > start and p.s[end - 1] == '\n') end -= 1;
        if (end > start and p.s[end - 1] == '\r') end -= 1;
        p.i = at + "endstream".len;
        return p.s[start..end];
    }
};

test "numbers, booleans, null, names with #xx, strings with escapes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: Parser = .{ .s = "12 -3 +4.5 .5 -.25 4. true false null /Na#20me /A{ (a\\(b\\)\\n\\101\\0\\\r\nc) (nested (parens) ok) <48 65 6c6C 6f 7> ", .a = arena.allocator() };
    try testing.expectEqual(Object{ .integer = 12 }, try p.object());
    try testing.expectEqual(Object{ .integer = -3 }, try p.object());
    try testing.expectEqual(Object{ .real = 4.5 }, try p.object());
    try testing.expectEqual(Object{ .real = 0.5 }, try p.object());
    try testing.expectEqual(Object{ .real = -0.25 }, try p.object());
    try testing.expectEqual(Object{ .real = 4 }, try p.object());
    try testing.expectEqual(Object{ .boolean = true }, try p.object());
    try testing.expectEqual(Object{ .boolean = false }, try p.object());
    try testing.expectEqual(Object.null, try p.object());
    try testing.expectEqualStrings("Na me", (try p.object()).name);
    try testing.expectEqualStrings("A", (try p.object()).name);
    try testing.expectEqual(Token.other, std.meta.activeTag(try p.token())); // { isn't a name's
    try testing.expectEqualStrings("a(b)\nA\x00c", (try p.object()).string);
    try testing.expectEqualStrings("nested (parens) ok", (try p.object()).string);
    try testing.expectEqualStrings("Hello\x70", (try p.object()).string);
    try testing.expectError(error.End, p.object());
}

test "arrays, dictionaries, references, comments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: Parser = .{ .s = "<< /Type /Page % a comment\n /Kids [1 0 R 2 0 R] /N 3 /Sub << /A [ ] >> /Ref 5 0 R >>", .a = arena.allocator() };
    const d = (try p.object()).dict;
    try testing.expectEqualStrings("Page", d.get("Type").?.name);
    const kids = d.get("Kids").?.array;
    try testing.expectEqual(2, kids.len);
    try testing.expectEqual(Ref{ .num = 2, .gen = 0 }, kids[1].ref);
    try testing.expectEqual(3, d.get("N").?.integer);
    try testing.expectEqual(0, d.get("Sub").?.dict.get("A").?.array.len);
    try testing.expectEqual(Ref{ .num = 5, .gen = 0 }, d.get("Ref").?.ref);
    try testing.expectEqual(null, d.get("Missing"));
}

test "an indirect object with a stream: its length direct, or found by endstream" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Parser = .{ .s = "7 0 obj\n<< /Length 5 >>\nstream\r\nhello\nendstream\nendobj", .a = a };
    const o = try p.indirect();
    try testing.expectEqual(Ref{ .num = 7, .gen = 0 }, o.ref);
    try testing.expectEqualStrings("hello", o.object.stream.data);
    // A wrong or indirect length (with no way to look it up): to endstream.
    p = .{ .s = "8 0 obj << /Length 99 0 R >> stream\nabc\r\nendstream endobj", .a = a };
    try testing.expectEqualStrings("abc", (try p.indirect()).object.stream.data);
    p = .{ .s = "9 0 obj << /Length 2 >> stream\nabcdef\nendstream endobj", .a = a };
    try testing.expectEqualStrings("abcdef", (try p.indirect()).object.stream.data);
    p = .{ .s = "10 0 obj 42 endobj", .a = a };
    try testing.expectEqual(42, (try p.indirect()).object.integer);
}

test "malformed input is an error; nesting is capped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "[1 2", "<< /A >>", "<< 1 2 >>", "(unclosed", "<4G>", ">>", "]", "<< /A 1", "1 0 obj (x) " }) |s| {
        var p: Parser = .{ .s = s, .a = a };
        const r = if (std.mem.indexOf(u8, s, "obj") != null) (if (p.indirect()) |_| {} else |e| e) else (if (p.object()) |_| {} else |e| e);
        r catch |e| {
            try testing.expect(e == error.Malformed or e == error.End);
            continue;
        };
        std.debug.print("accepted: {s}\n", .{s});
        return error.TestUnexpectedResult;
    }
    var deep: [3 * max_depth]u8 = undefined;
    @memset(deep[0 .. max_depth + 1], '[');
    @memset(deep[max_depth + 1 ..], ']');
    var p: Parser = .{ .s = deep[0 .. 2 * max_depth + 2], .a = a };
    try testing.expectError(error.Malformed, p.object());
}

test "every prefix and thousands of mutations: an object or an error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const seed = "3 0 obj << /A [1 2.5 (s\\)t) <41> /N#41 true null 4 0 R << /B -1 >>] /Length 3 >> stream\nxyz\nendstream endobj";
    var prng: std.Random.DefaultPrng = .init(239);
    const r = prng.random();
    var work: [seed.len]u8 = undefined;
    for (0..seed.len + 5000) |i| {
        _ = arena.reset(.retain_capacity);
        const bytes = if (i < seed.len) seed[0..i] else blk: {
            @memcpy(&work, seed);
            for (0..1 + r.uintLessThan(usize, 4)) |_| work[r.uintLessThan(usize, work.len)] = switch (r.uintLessThan(u8, 3)) {
                0 => "<>[]()/\\%#0123456789.-+ Rjnobe"[r.uintLessThan(usize, 30)],
                else => r.int(u8),
            };
            break :blk &work;
        };
        var p: Parser = .{ .s = bytes, .a = arena.allocator() };
        _ = p.indirect() catch {};
        p = .{ .s = bytes, .a = arena.allocator() };
        while (p.object()) |_| {} else |_| {}
    }
}
