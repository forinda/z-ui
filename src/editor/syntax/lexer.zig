// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A small lexer per language, for when tree-sitter isn't used: a file
//! over the size cap or past 4 GiB, a parse over its time budget, or a
//! grammar that crashed swala (#259). It colors what a line alone can
//! tell: comments, strings, numbers (and Markdown's headings and code
//! spans). It reads one line at a time, so only what's on screen is
//! looked at; a string or comment that started on an earlier line
//! isn't known.
//!
//! Styles come by capture name, as from a highlights query
//! (`string`, `comment`, `number`, `string.escape`), so a theme colors
//! both alike.

const std = @import("std");

/// What a language's lexer knows.
pub const Rules = struct {
    /// Where a comment runs to the end of the line: `//`, `#`.
    line_comments: []const []const u8 = &.{},
    /// Quoted text: the quote, and the capture name it's drawn as.
    quotes: []const Quote = &.{},
    /// A prefix that makes the rest of the line a string (Zig's `\\`).
    line_strings: []const []const u8 = &.{},
    /// Decimal and `0x` numbers, not inside a word.
    numbers: bool = false,
    /// A line starting with this (after spaces) is a heading: `#`.
    heading: ?u8 = null,

    pub const Quote = struct { char: u8, name: []const u8 = "string" };
};

/// A span of a line and the capture name it's drawn as.
pub const Token = struct { start: usize, end: usize, name: []const u8 };

/// Appends `line`'s tokens to `out`, offsets within `line`, sorted.
pub fn lex(gpa: std.mem.Allocator, rules: *const Rules, line: []const u8, out: *std.ArrayList(Token)) error{OutOfMemory}!void {
    if (rules.heading) |h| {
        const first = std.mem.indexOfNone(u8, line, " \t") orelse return;
        if (line[first] == h) return out.append(gpa, .{ .start = first, .end = trimEnd(line), .name = "markup.heading" });
    }
    var i: usize = 0;
    scan: while (i < line.len) {
        const rest = line[i..];
        for (rules.line_strings) |prefix| if (std.mem.startsWith(u8, rest, prefix)) {
            return add(gpa, out, i, trimEnd(line), "string");
        };
        for (rules.line_comments) |prefix| if (std.mem.startsWith(u8, rest, prefix)) {
            return add(gpa, out, i, trimEnd(line), "comment");
        };
        for (rules.quotes) |q| if (line[i] == q.char) {
            i = try quoted(gpa, line, i, q, out);
            continue :scan;
        };
        if (rules.numbers and std.ascii.isDigit(line[i]) and (i == 0 or !isWord(line[i - 1]))) {
            var j = i + 1;
            while (j < line.len) : (j += 1) {
                const c = line[j];
                if (isWord(c) or c == '.') continue;
                // An exponent's sign: `1e-3`.
                if ((c == '-' or c == '+') and (line[j - 1] == 'e' or line[j - 1] == 'E') and !hasHex(line[i..j])) continue;
                break;
            }
            try add(gpa, out, i, j, "number");
            i = j;
            continue;
        }
        i += 1;
    }
}

/// The text quoted from `line[at]` (the opening quote) to its closing
/// one, or the line's end; escapes (`\"`) apart. Returns where it ends.
fn quoted(gpa: std.mem.Allocator, line: []const u8, at: usize, q: Rules.Quote, out: *std.ArrayList(Token)) error{OutOfMemory}!usize {
    var piece = at;
    var j = at + 1;
    while (j < line.len) {
        if (line[j] == '\\' and j + 1 < line.len) {
            try add(gpa, out, piece, j, q.name);
            try add(gpa, out, j, j + 2, "string.escape");
            j += 2;
            piece = j;
        } else if (line[j] == q.char) {
            try add(gpa, out, piece, j + 1, q.name);
            return j + 1;
        } else j += 1;
    }
    const end = @max(piece, trimEnd(line));
    try add(gpa, out, piece, end, q.name);
    return line.len;
}

fn add(gpa: std.mem.Allocator, out: *std.ArrayList(Token), start: usize, end: usize, name: []const u8) error{OutOfMemory}!void {
    if (start < end) try out.append(gpa, .{ .start = start, .end = end, .name = name });
}

/// `line` without its line ending.
fn trimEnd(line: []const u8) usize {
    var n = line.len;
    while (n > 0 and (line[n - 1] == '\n' or line[n - 1] == '\r')) n -= 1;
    return n;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn hasHex(num: []const u8) bool {
    return num.len > 1 and num[0] == '0' and (num[1] == 'x' or num[1] == 'X');
}

const testing = std.testing;

fn expectTokens(rules: *const Rules, line: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    var toks: std.ArrayList(Token) = .empty;
    defer toks.deinit(gpa);
    try lex(gpa, rules, line, &toks);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    for (toks.items, 0..) |t, i| {
        if (i > 0) try got.append(gpa, ' ');
        try got.print(gpa, "{s}:{s}", .{ line[t.start..t.end], t.name });
    }
    try testing.expectEqualStrings(want, got.items);
}

const zig_like: Rules = .{
    .line_comments = &.{"//"},
    .quotes = &.{ .{ .char = '"' }, .{ .char = '\'', .name = "character" } },
    .line_strings = &.{"\\\\"},
    .numbers = true,
};

test "comments, strings with escapes, numbers" {
    try expectTokens(&zig_like, "const x = 0x1F + 42; // done", "0x1F:number 42:number // done:comment");
    try expectTokens(&zig_like, "f(\"a\\\"b\", 'c', 1.5e3)", "\"a:string \\\":string.escape b\":string 'c':character 1.5e3:number");
    // Not numbers: inside a word.
    try expectTokens(&zig_like, "x1 = u8_2;", "");
    // A comment marker inside a string is the string's.
    try expectTokens(&zig_like, "\"// no\" // yes", "\"// no\":string // yes:comment");
    // A string left open runs to the end of the line.
    try expectTokens(&zig_like, "s = \"open", "\"open:string");
    try expectTokens(&zig_like, "    \\\\ multiline \"x\"", "\\\\ multiline \"x\":string");
}

test "Markdown: headings and code spans" {
    const md: Rules = .{ .quotes = &.{.{ .char = '`', .name = "markup.raw" }}, .heading = '#' };
    try expectTokens(&md, "## Title `x`", "## Title `x`:markup.heading");
    try expectTokens(&md, "Some `code` here", "`code`:markup.raw");
    try expectTokens(&md, "a # not a heading", "");
}

test "anything goes in: never out of bounds, tokens sorted and inside the line" {
    var prng: std.Random.DefaultPrng = .init(259);
    const r = prng.random();
    const alphabet = "\"'\\/#`0x1.e9 ab_\n\t";
    var buf: [64]u8 = undefined;
    var toks: std.ArrayList(Token) = .empty;
    defer toks.deinit(testing.allocator);
    for (0..2000) |_| {
        const n = r.uintLessThan(usize, buf.len);
        for (buf[0..n]) |*c| c.* = if (r.boolean()) alphabet[r.uintLessThan(usize, alphabet.len)] else r.int(u8);
        toks.clearRetainingCapacity();
        try lex(testing.allocator, &zig_like, buf[0..n], &toks);
        var at: usize = 0;
        for (toks.items) |t| {
            try testing.expect(t.start >= at and t.start < t.end and t.end <= n);
            at = t.end;
        }
    }
}
