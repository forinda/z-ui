// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Glob patterns over `/`-separated relative paths, as .gitignore writes
//! them (https://git-scm.com/docs/gitignore#_pattern_format):
//!
//! - `*` any run of characters but `/`, `?` one character but `/`;
//! - `[abc]`, `[a-z]`, `[!a-z]` (or `[^a-z]`) one character of a set;
//! - `\x` the character x itself;
//! - `**` as a whole segment: any number of segments, none included
//!   (`**/foo`, `a/**/b`, `a/**`).
//!
//! Matching takes time linear in the pattern times the path, whatever
//! the pattern (repositories write the .gitignore files swala reads):
//! `**` backtracks over segments and `*` within a segment, each to its
//! last place only, as wildcard matchers do.

const std = @import("std");
const utf8 = @import("zui").utf8;

/// Whether `path` (segments separated by `/`, no leading or trailing
/// `/`) matches `pattern` as a whole.
pub fn match(pattern: []const u8, path: []const u8) bool {
    // Segment by segment; positions are byte offsets of segment starts.
    var pi: usize = 0;
    var si: usize = 0;
    // The last `**` seen: the pattern after it, and where in the path it
    // started matching (moved on a segment at a time when what follows
    // fails).
    var star: ?struct { after: usize, from: usize } = null;
    while (si <= path.len) {
        const s = segment(path, si);
        if (pi <= pattern.len) {
            const p = segment(pattern, pi);
            if (isStars(p)) {
                // A trailing `**` stands for at least one segment.
                if (pi + p.len >= pattern.len) return true;
                star = .{ .after = pi + p.len + 1, .from = si };
                pi = star.?.after;
                continue;
            }
            if (within(p, s)) {
                pi += p.len + 1;
                si += s.len + 1;
                if (si > path.len) break;
                continue;
            }
        }
        const st = star orelse return false;
        // Let the `**` take one more segment, and try again after it.
        const taken = segment(path, st.from);
        star.?.from = st.from + taken.len + 1;
        if (star.?.from > path.len) return false;
        si = star.?.from;
        pi = st.after;
    }
    // The path is done: the pattern must be too.
    return pi > pattern.len;
}

/// The segment of `text` starting at `at`: up to the next `/` or the end.
fn segment(text: []const u8, at: usize) []const u8 {
    const rest = text[@min(at, text.len)..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
}

fn isStars(p: []const u8) bool {
    return std.mem.eql(u8, p, "**");
}

/// Whether segment `s` matches segment pattern `p` (no `/` in either).
fn within(p: []const u8, s: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star: ?struct { after: usize, from: usize } = null;
    while (si < s.len) {
        if (pi < p.len and p[pi] == '*') {
            star = .{ .after = pi + 1, .from = si };
            pi += 1;
            continue;
        }
        const c = utf8.decode(s[si..]);
        if (pi < p.len) if (one(p[pi..], c.cp)) |n| {
            pi += n;
            si += c.len;
            continue;
        };
        const st = star orelse return false;
        // The `*` takes one more character.
        star.?.from = st.from + utf8.decode(s[st.from..]).len;
        si = star.?.from;
        pi = st.after;
    }
    while (pi < p.len and p[pi] == '*') pi += 1;
    return pi == p.len;
}

/// Whether the first token of `p` (not `*`) matches `cp`: its length in
/// bytes, or null.
fn one(p: []const u8, cp: u21) ?usize {
    switch (p[0]) {
        '?' => return utf8.decode(p).len,
        '\\' => {
            if (p.len < 2) return if (cp == '\\') 1 else null;
            const e = utf8.decode(p[1..]);
            return if (e.cp == cp) 1 + e.len else null;
        },
        '[' => return set(p, cp),
        else => {
            const e = utf8.decode(p);
            return if (e.cp == cp) e.len else null;
        },
    }
}

/// A `[...]` set at the start of `p`: its length when it holds `cp`;
/// null when it doesn't, or isn't closed.
fn set(p: []const u8, cp: u21) ?usize {
    var i: usize = 1;
    const negate = i < p.len and (p[i] == '!' or p[i] == '^');
    if (negate) i += 1;
    var hit = false;
    var first = true;
    while (i < p.len) {
        if (p[i] == ']' and !first) {
            return if (hit != negate) i + 1 else null;
        }
        first = false;
        var lo = utf8.decode(p[i..]);
        if (p[i] == '\\' and i + 1 < p.len) {
            i += 1;
            lo = utf8.decode(p[i..]);
        }
        i += lo.len;
        var hi = lo.cp;
        if (i + 1 < p.len and p[i] == '-' and p[i + 1] != ']') {
            const h = utf8.decode(p[i + 1 ..]);
            hi = h.cp;
            i += 1 + h.len;
        }
        if (cp >= lo.cp and cp <= hi) hit = true;
    }
    return null; // not closed
}

const testing = std.testing;

test "stars, question marks and sets stay within a segment" {
    const yes = [_][2][]const u8{
        .{ "*.zig", "main.zig" },
        .{ "*", "x" },
        .{ "a?c", "abc" },
        .{ "[a-c]x", "bx" },
        .{ "[!a-c]x", "dx" },
        .{ "[^a-c]x", "dx" },
        .{ "src/*.zig", "src/a.zig" },
        .{ "\\*", "*" },
        .{ "*a*b*c", "xaxbxc" },
        .{ "[]]", "]" },
    };
    for (yes) |c| if (!match(c[0], c[1])) {
        std.debug.print("{s} should match {s}\n", .{ c[0], c[1] });
        return error.TestExpectedMatch;
    };
    const no = [_][2][]const u8{
        .{ "*.zig", "src/main.zig" },
        .{ "a?c", "a/c" },
        .{ "[!a-c]x", "bx" },
        .{ "src/*.zig", "src/ui/a.zig" },
        .{ "*", "a/b" },
        .{ "\\*", "x" },
        .{ "abc", "ab" },
        .{ "[a-", "a" }, // an unclosed set matches nothing
    };
    for (no) |c| if (match(c[0], c[1])) {
        std.debug.print("{s} shouldn't match {s}\n", .{ c[0], c[1] });
        return error.TestUnexpectedMatch;
    };
}

test "** spans any number of segments, none included" {
    const yes = [_][2][]const u8{
        .{ "**/foo", "foo" },
        .{ "**/foo", "a/b/foo" },
        .{ "a/**/b", "a/b" },
        .{ "a/**/b", "a/x/y/b" },
        .{ "a/**", "a/x" },
        .{ "a/**", "a/x/y" },
        .{ "**", "a/b/c" },
        .{ "**/*.zig", "src/ui/a.zig" },
    };
    for (yes) |c| try testing.expect(match(c[0], c[1]));
    const no = [_][2][]const u8{
        .{ "a/**/b", "a/x/c" },
        .{ "a/**", "a" },
        .{ "**/foo", "foo/x" },
        .{ "a**b", "a/b" }, // not a whole segment: two stars
    };
    for (no) |c| try testing.expect(!match(c[0], c[1]));
}

test "hostile patterns finish quickly" {
    const pat = "*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b";
    var path: [4000]u8 = undefined;
    @memset(&path, 'a');
    try testing.expect(!match(pat, &path));
    var segs: [4000]u8 = undefined;
    for (&segs, 0..) |*c, i| c.* = if (i % 2 == 1) '/' else 'a';
    try testing.expect(!match("**/a/**/a/**/a/**/a/**/b", segs[0 .. segs.len - 1]));
}
