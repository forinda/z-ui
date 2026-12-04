// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Literals a match must have, found by a plain scan before the automaton
//! runs (what makes ripgrep fast):
//!
//! - `Prefilter`: the strings every match starts with (`fn foo|fn bar`:
//!   "fn foo", "fn bar"). When no thread is running, the VM skips to the
//!   next place one of them is.
//! - `required`: the longest string every match contains (`\w+Error`:
//!   "Error"). Not in the rest of the text: no match, without running the
//!   VM at all.
//!
//! Both are sound, never complete: a pattern with no useful literal (`.*`,
//! `\w+`) gets none, and the VM reads everything.
// ponytail: inner literals only rule a search out; running the VM only
// near them needs a reverse automaton to find where a match starts.

const std = @import("std");
const syntax = @import("syntax.zig");
const Node = syntax.Node;

/// Strings at most this many bytes, sets at most this many strings.
const max_len = 32;
const max_count = 16;
/// Classes up to this many code points are expanded into their members.
const max_class = 8;

/// Strings every match starts with.
pub const Prefilter = struct {
    needles: []const []const u8,
    /// First bytes of the needles.
    first: [256]bool,

    /// Frees the needles.
    pub fn deinit(p: *Prefilter, gpa: std.mem.Allocator) void {
        for (p.needles) |n| gpa.free(n);
        gpa.free(p.needles);
    }

    /// The first position at or after `from` where a needle is.
    pub fn find(p: *const Prefilter, cursor: anytype, from: usize) ?usize {
        if (p.needles.len == 1) return cursor.find(from, p.needles[0]);
        var pos = from;
        while (pos < cursor.len) {
            if (cursor.stop) |s| if (s.load(.monotonic)) return null; // see Cursor.stop
            const piece = cursor.scanChunk(pos);
            for (piece, 0..) |b, i| if (p.first[b]) {
                for (p.needles) |n| if (cursor.startsWith(pos + i, n)) return pos + i;
            };
            pos += piece.len;
        }
        return null;
    }
};

const Seq = struct {
    items: std.ArrayList([]const u8) = .empty,
    /// Each item is a whole match's text up to here, not just its start.
    complete: bool = true,
};

/// The prefilter for `node`, owned by `gpa`; null when some match could
/// start anywhere.
pub fn prefilter(gpa: std.mem.Allocator, node: Node) error{OutOfMemory}!?Prefilter {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const seq = try seqOf(arena.allocator(), node) orelse return null;
    if (seq.items.items.len == 0) return null;
    for (seq.items.items) |s| if (s.len == 0) return null;
    var needles: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (needles.items) |n| gpa.free(n);
        needles.deinit(gpa);
    }
    var first: [256]bool = @splat(false);
    outer: for (seq.items.items) |s| {
        for (needles.items) |n| if (std.mem.eql(u8, n, s)) continue :outer;
        try needles.ensureUnusedCapacity(gpa, 1);
        needles.appendAssumeCapacity(try gpa.dupe(u8, s));
        first[s[0]] = true;
    }
    return .{ .needles = try needles.toOwnedSlice(gpa), .first = first };
}

/// What every match of `n` starts with, null when unknown.
fn seqOf(a: std.mem.Allocator, n: Node) error{OutOfMemory}!?Seq {
    switch (n) {
        .empty, .look => {
            var s: Seq = .{};
            try s.items.append(a, "");
            return s;
        },
        .char => |c| {
            var s: Seq = .{};
            try s.items.append(a, try utf8(a, c));
            return s;
        },
        .class => |rs| {
            var size: usize = 0;
            for (rs) |r| size += @as(usize, r.hi - r.lo) + 1;
            if (size > max_class) return null;
            var s: Seq = .{};
            for (rs) |r| {
                var c: u21 = r.lo;
                while (true) : (c += 1) {
                    try s.items.append(a, try utf8(a, c));
                    if (c == r.hi) break;
                }
            }
            return s;
        },
        .group => |g| return seqOf(a, g.node.*),
        .concat => |items| {
            var acc: Seq = .{};
            try acc.items.append(a, "");
            for (items) |item| {
                if (!acc.complete) break;
                const s = try seqOf(a, item) orelse {
                    acc.complete = false;
                    break;
                };
                if (acc.items.items.len * s.items.items.len > max_count) {
                    acc.complete = false;
                    break;
                }
                var next: Seq = .{ .complete = s.complete };
                for (acc.items.items) |x| for (s.items.items) |y| {
                    const xy = try std.mem.concat(a, u8, &.{ x, y });
                    try next.items.append(a, xy[0..@min(xy.len, max_len)]);
                    if (xy.len > max_len) next.complete = false;
                };
                acc = next;
            }
            return acc;
        },
        .alt => |alts| {
            var acc: Seq = .{};
            for (alts) |alt| {
                const s = try seqOf(a, alt) orelse return null;
                try acc.items.appendSlice(a, s.items.items);
                if (!s.complete) acc.complete = false;
                if (acc.items.items.len > max_count) return null;
            }
            return acc;
        },
        .repeat => |r| {
            if (r.min == 0) return null; // could match nothing
            var s = try seqOf(a, r.node.*) orelse return null;
            if (!(r.min == 1 and r.max == 1)) s.complete = false;
            return s;
        },
    }
}

/// The longest string every match of `node` contains, owned by `gpa`;
/// null when none is known.
pub fn required(gpa: std.mem.Allocator, node: Node) error{OutOfMemory}!?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const s = try requiredOf(arena.allocator(), node) orelse return null;
    return try gpa.dupe(u8, s);
}

fn requiredOf(a: std.mem.Allocator, n: Node) error{OutOfMemory}!?[]const u8 {
    switch (n) {
        .char => |c| return try utf8(a, c),
        .group => |g| return requiredOf(a, g.node.*),
        .repeat => |r| return if (r.min > 0) requiredOf(a, r.node.*) else null,
        .concat => |items| {
            var best: ?[]const u8 = null;
            var run: std.ArrayList(u8) = .empty;
            for (items) |item| {
                if (item == .char) {
                    var buf: [4]u8 = undefined;
                    const k = std.unicode.utf8Encode(item.char, &buf) catch unreachable; // parsed: a scalar value
                    try run.appendSlice(a, buf[0..k]);
                    continue;
                }
                // Zero-width items don't break a run of literals.
                if (item == .look) continue;
                best = longer(best, run.items);
                run = .empty;
                best = longer(best, try requiredOf(a, item));
            }
            return longer(best, run.items);
        },
        else => return null,
    }
}

fn longer(a: ?[]const u8, b: ?[]const u8) ?[]const u8 {
    const x = a orelse return if (b != null and b.?.len > 0) b else null;
    const y = b orelse return x;
    return if (y.len > x.len) y else x;
}

fn utf8(a: std.mem.Allocator, c: u21) error{OutOfMemory}![]const u8 {
    var buf: [4]u8 = undefined;
    const k = std.unicode.utf8Encode(c, &buf) catch unreachable; // parsed: a scalar value
    return a.dupe(u8, buf[0..k]);
}

const testing = std.testing;

fn prefixesOf(pattern: []const u8) !?Prefilter {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    return prefilter(testing.allocator, (try syntax.parse(a.allocator(), pattern, null)).node);
}

fn expectPrefixes(pattern: []const u8, want: []const []const u8) !void {
    var p = try prefixesOf(pattern) orelse return error.TestExpectedPrefixes;
    defer p.deinit(testing.allocator);
    try testing.expectEqual(want.len, p.needles.len);
    for (want, p.needles) |w, n| try testing.expectEqualStrings(w, n);
}

test "prefixes: literals, alternatives, small classes, repetitions" {
    try expectPrefixes("foo\\d+", &.{"foo"});
    try expectPrefixes("fn (foo|bar)", &.{ "fn foo", "fn bar" });
    try expectPrefixes("[ab]c", &.{ "ac", "bc" });
    try expectPrefixes("(?i)ab", &.{ "AB", "Ab", "aB", "ab" });
    try expectPrefixes("\\bx+y", &.{"x"});
    try expectPrefixes("^foo", &.{"foo"});
}

test "no prefixes when a match can start anywhere" {
    for ([_][]const u8{ "\\w+", "a*b", "a|", ".x", "(a|b*)c" }) |p| try testing.expectEqual(null, try prefixesOf(p));
}

fn requiredIn(pattern: []const u8) !?[]const u8 {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    return required(testing.allocator, (try syntax.parse(a.allocator(), pattern, null)).node);
}

test "the required literal is the longest every match has" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "\\w+Error", "Error" },
        .{ "ab\\d+cdef", "cdef" },
        .{ "x(needle)+y", "needle" },
        .{ "a|b", null },
        .{ "(foo)?bar", "bar" },
    };
    for (cases) |c| {
        const got = try requiredIn(c[0]);
        defer if (got) |g| testing.allocator.free(g);
        if (c[1]) |w| try testing.expectEqualStrings(w, got.?) else try testing.expectEqual(null, got);
    }
}

test "a stop flag raised mid-scan ends the prefilter within one long piece" {
    const input = @import("input.zig");
    const big = try input.testing_long_piece.text();
    defer testing.allocator.free(big);
    var p = (try prefixesOf("(?i)needle")).?;
    defer p.deinit(testing.allocator);
    try testing.expect(p.needles.len > 1); // the several-needle scan
    var stop: std.atomic.Value(bool) = .init(false);
    const h: input.testing_long_piece.Haystack = .{ .text = big, .stop = &stop };
    var c = input.Cursor(input.testing_long_piece.Haystack).init(&h);
    c.stop = &stop;
    try testing.expectEqual(null, p.find(&c, 0));
}
