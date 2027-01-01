// SPDX-License-Identifier: MIT

//! PostScript's syntax (PostScript Language Reference, 3rd edition, 3.2):
//! the tokens a program is read as, one at a time, from bytes whose read
//! position the interpreter shares (`currentfile` reads on from where the
//! last token ended).
//!
//! Numbers (integers, reals, radix numbers `16#FF`), names (`name`, `/name`,
//! `//name`), strings (`(…)` with escapes and nesting, `<hex>`, `<~ASCII85~>`),
//! the brackets `{` `}` `[` `]` `<<` `>>`, and comments.
//!
//! Untrusted input: a string at most `max_string` bytes (`TooLong`), one cut
//! off by the end `Syntax`; a number too long or past an i64 read as a real.

const std = @import("std");

/// The longest string a token makes (the reference's implementation limit).
pub const max_string = 65535;

pub const Error = error{ Syntax, TooLong, OutOfMemory };

pub const Token = union(enum) {
    int: i64,
    real: f64,
    /// An executable name.
    name: []const u8,
    /// `/name`.
    literal: []const u8,
    /// `//name`: looked up as it's read.
    immediate: []const u8,
    /// Its bytes, in the caller's allocator.
    string: []u8,
    open_proc,
    close_proc,
};

/// What's white space: NUL, tab, line feed, form feed, return, space.
pub fn isSpace(c: u8) bool {
    return c == 0 or c == '\t' or c == '\n' or c == 0x0c or c == '\r' or c == ' ';
}

/// What ends a name: white space and `()<>[]{}/%`.
pub fn isDelimiter(c: u8) bool {
    return isSpace(c) or switch (c) {
        '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
        else => false,
    };
}

pub const Scanner = struct {
    bytes: []const u8,
    pos: usize = 0,

    /// The next token, null at the end. Strings are allocated in `a`.
    pub fn next(s: *Scanner, a: std.mem.Allocator) Error!?Token {
        while (s.pos < s.bytes.len) {
            const c = s.bytes[s.pos];
            if (isSpace(c)) {
                s.pos += 1;
                continue;
            }
            if (c == '%') {
                while (s.pos < s.bytes.len and s.bytes[s.pos] != '\n' and s.bytes[s.pos] != '\r') s.pos += 1;
                continue;
            }
            break;
        } else return null;
        const c = s.bytes[s.pos];
        switch (c) {
            '{' => {
                s.pos += 1;
                return .open_proc;
            },
            '}' => {
                s.pos += 1;
                return .close_proc;
            },
            '[', ']' => {
                s.pos += 1;
                return .{ .name = s.bytes[s.pos - 1 .. s.pos] };
            },
            '(' => return .{ .string = try s.literalString(a) },
            ')' => return error.Syntax,
            '<' => {
                if (s.pos + 1 < s.bytes.len and s.bytes[s.pos + 1] == '<') {
                    s.pos += 2;
                    return .{ .name = "<<" };
                }
                if (s.pos + 1 < s.bytes.len and s.bytes[s.pos + 1] == '~') return .{ .string = try s.ascii85(a) };
                return .{ .string = try s.hexString(a) };
            },
            '>' => {
                if (s.pos + 1 < s.bytes.len and s.bytes[s.pos + 1] == '>') {
                    s.pos += 2;
                    return .{ .name = ">>" };
                }
                return error.Syntax;
            },
            '/' => {
                s.pos += 1;
                if (s.pos < s.bytes.len and s.bytes[s.pos] == '/') {
                    s.pos += 1;
                    return .{ .immediate = s.word() };
                }
                return .{ .literal = s.word() };
            },
            else => {
                const w = s.word();
                if (w.len == 0) {
                    // A byte no token starts with: passed over.
                    s.pos += 1;
                    return .{ .name = s.bytes[s.pos - 1 .. s.pos] };
                }
                if (number(w)) |n| return n;
                return .{ .name = w };
            },
        }
    }

    fn word(s: *Scanner) []const u8 {
        const start = s.pos;
        while (s.pos < s.bytes.len and !isDelimiter(s.bytes[s.pos])) s.pos += 1;
        return s.bytes[start..s.pos];
    }

    /// After a token, the reference's rule: one white-space character
    /// following it is part of it (so `currentfile` reads from the next).
    pub fn skipOneSpace(s: *Scanner) void {
        if (s.pos < s.bytes.len and isSpace(s.bytes[s.pos])) {
            if (s.bytes[s.pos] == '\r' and s.pos + 1 < s.bytes.len and s.bytes[s.pos + 1] == '\n') s.pos += 1;
            s.pos += 1;
        }
    }

    fn literalString(s: *Scanner, a: std.mem.Allocator) Error![]u8 {
        s.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var depth: usize = 0;
        while (s.pos < s.bytes.len) {
            if (out.items.len > max_string) return error.TooLong;
            const c = s.bytes[s.pos];
            s.pos += 1;
            switch (c) {
                '(' => {
                    depth += 1;
                    try out.append(a, c);
                },
                ')' => {
                    if (depth == 0) return out.toOwnedSlice(a);
                    depth -= 1;
                    try out.append(a, c);
                },
                '\r' => {
                    // An end of line in a string is a line feed.
                    if (s.pos < s.bytes.len and s.bytes[s.pos] == '\n') s.pos += 1;
                    try out.append(a, '\n');
                },
                '\\' => {
                    if (s.pos >= s.bytes.len) break;
                    const e = s.bytes[s.pos];
                    s.pos += 1;
                    switch (e) {
                        'n' => try out.append(a, '\n'),
                        'r' => try out.append(a, '\r'),
                        't' => try out.append(a, '\t'),
                        'b' => try out.append(a, 8),
                        'f' => try out.append(a, 12),
                        '\n' => {},
                        '\r' => if (s.pos < s.bytes.len and s.bytes[s.pos] == '\n') {
                            s.pos += 1;
                        },
                        '0'...'7' => {
                            var v: u32 = e - '0';
                            var n: usize = 1;
                            while (n < 3 and s.pos < s.bytes.len and s.bytes[s.pos] >= '0' and s.bytes[s.pos] <= '7') : (n += 1) {
                                v = v * 8 + s.bytes[s.pos] - '0';
                                s.pos += 1;
                            }
                            try out.append(a, @truncate(v));
                        },
                        else => try out.append(a, e),
                    }
                },
                else => try out.append(a, c),
            }
        }
        return error.Syntax;
    }

    fn hexString(s: *Scanner, a: std.mem.Allocator) Error![]u8 {
        s.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var half: ?u8 = null;
        while (s.pos < s.bytes.len) {
            const c = s.bytes[s.pos];
            s.pos += 1;
            if (c == '>') {
                if (half) |h| try out.append(a, h << 4);
                return out.toOwnedSlice(a);
            }
            if (isSpace(c)) continue;
            const v = std.fmt.charToDigit(c, 16) catch return error.Syntax;
            if (half) |h| {
                if (out.items.len >= max_string) return error.TooLong;
                try out.append(a, h << 4 | v);
                half = null;
            } else half = v;
        }
        return error.Syntax;
    }

    fn ascii85(s: *Scanner, a: std.mem.Allocator) Error![]u8 {
        s.pos += 2;
        const end = std.mem.indexOfPos(u8, s.bytes, s.pos, "~>") orelse return error.Syntax;
        const out = try decodeAscii85(a, s.bytes[s.pos..end], max_string);
        s.pos = end + 2;
        return out;
    }
};

/// ASCII85 (PLRM 3.13.3) decoded, white space passed over, `z` four zeros,
/// up to `limit` bytes (`TooLong`); a bad character `Syntax`.
pub fn decodeAscii85(a: std.mem.Allocator, text: []const u8, limit: usize) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var group: [5]u8 = undefined;
    var n: usize = 0;
    for (text) |c| {
        if (isSpace(c)) continue;
        if (c == 'z' and n == 0) {
            if (out.items.len + 4 > limit) return error.TooLong;
            try out.appendNTimes(a, 0, 4);
            continue;
        }
        if (c < '!' or c > 'u') return error.Syntax;
        group[n] = c - '!';
        n += 1;
        if (n == 5) {
            const v = try groupValue(group);
            if (out.items.len + 4 > limit) return error.TooLong;
            try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
            n = 0;
        }
    }
    if (n == 1) return error.Syntax;
    if (n > 1) {
        for (n..5) |k| group[k] = 84;
        const v = try groupValue(group);
        if (out.items.len + n - 1 > limit) return error.TooLong;
        try out.appendSlice(a, std.mem.toBytes(std.mem.nativeToBig(u32, v))[0 .. n - 1]);
    }
    return out.toOwnedSlice(a);
}

fn groupValue(g: [5]u8) Error!u32 {
    var v: u64 = 0;
    for (g) |d| v = v * 85 + d;
    if (v > std.math.maxInt(u32)) return error.Syntax;
    return @intCast(v);
}

/// A number token: an integer, a real or a radix number; null if `w` isn't one.
fn number(w: []const u8) ?Token {
    if (std.mem.indexOfScalar(u8, w, '#')) |h| {
        const base = std.fmt.parseInt(u8, w[0..h], 10) catch return null;
        if (base < 2 or base > 36 or h + 1 == w.len) return null;
        const v = std.fmt.parseInt(u64, w[h + 1 ..], base) catch return null;
        // A radix number is an integer's bits (16#FFFFFFFF is -1 in 32 bits).
        return if (v <= std.math.maxInt(u32)) .{ .int = @as(i32, @bitCast(@as(u32, @intCast(v)))) } else .{ .real = @floatFromInt(v) };
    }
    var digits = false;
    var real = false;
    for (w, 0..) |c, i| switch (c) {
        '0'...'9' => digits = true,
        '+', '-' => if (i != 0 and !(w[i - 1] == 'e' or w[i - 1] == 'E')) return null,
        '.', 'e', 'E' => real = true,
        else => return null,
    };
    if (!digits) return null;
    if (!real) {
        if (std.fmt.parseInt(i64, w, 10)) |v| return .{ .int = v } else |_| {}
    }
    const v = std.fmt.parseFloat(f64, w) catch return null;
    return .{ .real = v };
}

fn testTokens(text: []const u8, want: []const Token) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var s: Scanner = .{ .bytes = text };
    for (want) |w| {
        const t = (try s.next(arena.allocator())).?;
        try std.testing.expectEqual(std.meta.activeTag(w), std.meta.activeTag(t));
        switch (w) {
            .int => |v| try std.testing.expectEqual(v, t.int),
            .real => |v| try std.testing.expectApproxEqAbs(v, t.real, 1e-9),
            .name => |v| try std.testing.expectEqualStrings(v, t.name),
            .literal => |v| try std.testing.expectEqualStrings(v, t.literal),
            .immediate => |v| try std.testing.expectEqualStrings(v, t.immediate),
            .string => |v| try std.testing.expectEqualSlices(u8, v, t.string),
            else => {},
        }
    }
    try std.testing.expectEqual(@as(?Token, null), try s.next(arena.allocator()));
}

test "ps scan (#978): numbers, names, strings, brackets and comments as PLRM 3.2 reads them" {
    var hello = "hello".*;
    var nested = "a(b)c\n\x07\x08Z".*;
    var hex = "\xab\xc0".*;
    var a85 = "some".*;
    try testTokens(
        \\%!PS comment
        \\1 -2 +3 4.5 .5 -.5 1e3 6. 8#17 16#FF 36#Z 2#1111111111111111111111111111111
        \\abc /lit //imm [ ] << >> { }
        \\(hello) (a(b)c\n\7\010\
        \\Z) <ab c> <~F)Po,~>
    , &.{
        .{ .int = 1 },       .{ .int = -2 },        .{ .int = 3 },           .{ .real = 4.5 },
        .{ .real = 0.5 },    .{ .real = -0.5 },     .{ .real = 1000 },       .{ .real = 6 },
        .{ .int = 15 },      .{ .int = 255 },       .{ .int = 35 },          .{ .int = 0x7fffffff },
        .{ .name = "abc" },  .{ .literal = "lit" }, .{ .immediate = "imm" }, .{ .name = "[" },
        .{ .name = "]" },    .{ .name = "<<" },     .{ .name = ">>" },       .open_proc,
        .close_proc,         .{ .string = &hello }, .{ .string = &nested },  .{ .string = &hex },
        .{ .string = &a85 },
    });
    // Not numbers: names.
    try testTokens("1a -- 1e+ + 3#", &.{ .{ .name = "1a" }, .{ .name = "--" }, .{ .name = "1e+" }, .{ .name = "+" }, .{ .name = "3#" } });
    // Past an i64: a real.
    try testTokens("99999999999999999999", &.{.{ .real = 1e20 }});
    try testTokens("16#FFFFFFFF", &.{.{ .int = -1 }});
}

test "ps scan: strings cut off, too long, bad hex or ASCII85 are errors; currentfile's one space" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "(abc", "<abz>", "<abc", "<~abc", "<~a~>", ")", ">" }) |t| {
        var s: Scanner = .{ .bytes = t };
        try std.testing.expectError(error.Syntax, s.next(a));
    }
    const long = try a.alloc(u8, max_string + 10);
    defer a.free(long);
    @memset(long, 'x');
    long[0] = '(';
    var s: Scanner = .{ .bytes = long };
    try std.testing.expectError(error.TooLong, s.next(a));
    var c: Scanner = .{ .bytes = "currentfile\r\nDATA" };
    _ = try c.next(a);
    c.skipOneSpace();
    try std.testing.expectEqualStrings("DATA", c.bytes[c.pos..]);
}
