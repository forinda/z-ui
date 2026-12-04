// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Lenient JSON for files people write by hand (config.json,
//! keymap.json): `//` and `/* */` comments and trailing commas are
//! allowed, as in JSONC (https://code.visualstudio.com/docs/languages/json#_json-with-comments).
//! They are blanked out (newlines kept, so every byte stays where it
//! was) and what's left is parsed by std.json; a syntax error comes back
//! with its line and column.

const std = @import("std");

/// Where a parse failed: 1-based line and column (in bytes).
pub const Place = struct { line: u64, column: u64 };

pub const Error = error{ OutOfMemory, SyntaxError };

/// `text` parsed as a JSON value, in `arena`. On `SyntaxError`,
/// `place` says where.
pub fn parse(arena: std.mem.Allocator, text: []const u8, place: *Place) Error!std.json.Value {
    const plain = try blank(arena, text);
    var scanner: std.json.Scanner = .initCompleteInput(arena, plain);
    defer scanner.deinit();
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);
    // A key given twice: the last wins, as in other editors' settings.
    return std.json.parseFromTokenSourceLeaky(std.json.Value, arena, &scanner, .{ .duplicate_field_behavior = .use_last }) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            place.* = .{ .line = diagnostics.getLine(), .column = diagnostics.getColumn() };
            return error.SyntaxError;
        },
    };
}

/// `text` with comments and trailing commas turned into spaces, in
/// `gpa`'s memory; strings are left as they are. An unclosed block
/// comment is left as it is (std.json then reports it where it starts).
pub fn blank(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    const out = try gpa.dupe(u8, text);
    // Comments.
    var i: usize = 0;
    while (i < out.len) {
        switch (out[i]) {
            '"' => i = stringEnd(out, i),
            '/' => if (i + 1 < out.len and out[i + 1] == '/') {
                const end = std.mem.indexOfScalarPos(u8, out, i, '\n') orelse out.len;
                @memset(out[i..end], ' ');
                i = end;
            } else if (i + 1 < out.len and out[i + 1] == '*') {
                // Unclosed: left as it is, for std.json to report there.
                const end = (std.mem.indexOfPos(u8, out, i + 2, "*/") orelse break) + 2;
                for (out[i..end]) |*c| {
                    if (c.* != '\n') c.* = ' ';
                }
                i = end;
            } else {
                i += 1;
            },
            else => i += 1,
        }
    }
    // Trailing commas: after a value, with only spaces before `]` or `}`.
    i = 0;
    while (i < out.len) {
        switch (out[i]) {
            '"' => i = stringEnd(out, i),
            ',' => {
                var j = i + 1;
                while (j < out.len and std.ascii.isWhitespace(out[j])) j += 1;
                // After a value: not `{,}` or `[1,,]`.
                var k = i;
                while (k > 0 and std.ascii.isWhitespace(out[k - 1])) k -= 1;
                const after_value = k > 0 and std.mem.indexOfScalar(u8, "{[,:", out[k - 1]) == null;
                if (after_value and j < out.len and (out[j] == ']' or out[j] == '}')) out[i] = ' ';
                i += 1;
            },
            else => i += 1,
        }
    }
    return out;
}

/// Just past the string starting at `start` (its opening quote), or the
/// end of the text if it isn't closed.
fn stringEnd(text: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '\\' => i += 1,
        '"' => return i + 1,
        else => {},
    };
    return text.len;
}

const testing = std.testing;

test "comments and trailing commas are blanked, strings left alone, offsets kept" {
    const gpa = testing.allocator;
    const text =
        \\{
        \\  // a comment, with "quotes"
        \\  "a": "x // not a comment", /* block
        \\  over lines */ "b": [1, 2,],
        \\  "c": "\"/*\"",
        \\}
    ;
    const out = try blank(gpa, text);
    defer gpa.free(out);
    try testing.expectEqual(text.len, out.len);
    try testing.expectEqual(std.mem.count(u8, text, "\n"), std.mem.count(u8, out, "\n"));
    try testing.expect(std.mem.indexOf(u8, out, "comment, with") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\"x // not a comment\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "over lines") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\"\\\"/*\\\"\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "2,]") == null);
}

test "parse: lenient JSON to a value; a syntax error says where" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var place: Place = undefined;
    const v = try parse(arena.allocator(), "{\n  // tabs\n  \"tab_width\": 2, /* x */\n}\n", &place);
    try testing.expectEqual(2, v.object.get("tab_width").?.integer);
    try testing.expectError(error.SyntaxError, parse(arena.allocator(), "{\n  \"a\": 1\n  \"b\": 2\n}", &place));
    try testing.expectEqual(Place{ .line = 3, .column = 3 }, place);
    // Unclosed comment, unclosed string, nothing at all: errors, no panic.
    for ([_][]const u8{ "{ /* forever", "{\"a\": \"open", "", "/", "{,}", "[1,,]" }) |bad|
        try testing.expectError(error.SyntaxError, parse(arena.allocator(), bad, &place));
}

test "an unclosed block comment is an error where it starts, even after a whole value" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var place: Place = .{ .line = 0, .column = 0 };
    try testing.expectError(error.SyntaxError, parse(arena.allocator(), "{\"tab_width\": 2}\n  /* unfinished", &place));
    try testing.expectEqual(2, place.line);
    // A closed one at the end is fine.
    _ = try parse(arena.allocator(), "{\"tab_width\": 2} /* done */", &place);
}
