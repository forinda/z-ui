// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Character classes: sets of code points as sorted ranges, what `[a-z]`,
//! `\d`, `\p{L}` and `.` compile to. Built up with `add`, then made
//! canonical (sorted, overlapping and touching ranges merged) before they
//! are negated, closed under case or matched against.
//!
//! The Perl classes are Unicode-aware, after UTS #18 (Unicode regular
//! expressions) annex C: `\d` is Nd, `\w` letters, marks, decimal and
//! letter numbers, connector punctuation and the joiners, `\s` White_Space.
// ponytail: annex C makes `\w` Alphabetic, not the letter categories:
// Other_Alphabetic symbols (circled letters, Ⓐ) are missed. The upgrade
// is a table from PropList.txt, with `\p{Alphabetic}`.
//!
//! Spec: https://www.unicode.org/reports/tr18/#Compatibility_Properties

const std = @import("std");
const zui = @import("zui");
const Category = zui.category.Category;

/// The last Unicode code point.
pub const max_cp: u21 = 0x10FFFF;

/// Code points `lo` to `hi`, both included.
pub const Range = struct { lo: u21, hi: u21 };

/// A set of code points. Canonical after `canonical`: sorted, no two
/// ranges overlapping or touching.
pub const Set = struct {
    ranges: std.ArrayList(Range) = .empty,

    /// Frees the ranges.
    pub fn deinit(s: *Set, gpa: std.mem.Allocator) void {
        s.ranges.deinit(gpa);
    }

    /// Adds `lo`..`hi`; the set is canonical again only after `canonical`.
    pub fn add(s: *Set, gpa: std.mem.Allocator, lo: u21, hi: u21) error{OutOfMemory}!void {
        try s.ranges.append(gpa, .{ .lo = @min(lo, hi), .hi = @max(lo, hi) });
    }

    /// Adds every range of `other`; canonical again only after `canonical`.
    pub fn addSet(s: *Set, gpa: std.mem.Allocator, other: []const Range) error{OutOfMemory}!void {
        try s.ranges.appendSlice(gpa, other);
    }

    /// Sorts the ranges and merges those that overlap or touch.
    pub fn canonical(s: *Set) void {
        const rs = s.ranges.items;
        std.mem.sort(Range, rs, {}, struct {
            fn lt(_: void, a: Range, b: Range) bool {
                return a.lo < b.lo;
            }
        }.lt);
        var n: usize = 0;
        for (rs) |r| {
            if (n > 0 and @as(u32, r.lo) <= @as(u32, rs[n - 1].hi) + 1) {
                rs[n - 1].hi = @max(rs[n - 1].hi, r.hi);
            } else {
                rs[n] = r;
                n += 1;
            }
        }
        s.ranges.shrinkRetainingCapacity(n);
    }

    /// Every code point not in the (canonical) set.
    pub fn negate(s: *Set, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        var out: std.ArrayList(Range) = .empty;
        errdefer out.deinit(gpa);
        var next: u32 = 0;
        for (s.ranges.items) |r| {
            if (r.lo > next) try out.append(gpa, .{ .lo = @intCast(next), .hi = r.lo - 1 });
            next = @as(u32, r.hi) + 1;
        }
        if (next <= max_cp) try out.append(gpa, .{ .lo = @intCast(next), .hi = max_cp });
        s.ranges.deinit(gpa);
        s.ranges = out;
    }

    /// Adds the simple case mappings of everything in the (canonical)
    /// set, both ways, until nothing more is added: `k` brings `K` and
    /// the Kelvin sign, `s` brings `S` and the long s (`ſ`). The result
    /// is what simple case folding (CaseFolding.txt, statuses C and S)
    /// puts together, as Rust's regex crate and RE2 do: the dotted
    /// capital I (U+0130) and dotless small i (U+0131) fold only under
    /// Turkish rules (T) or full folding (F), so they are left alone.
    pub fn caseClose(s: *Set, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        for (0..4) |_| { // a chain is at most three steps long
            const before = s.ranges.items.len;
            var added = false;
            for ([_][]const zui.case.Run{ zui.case.upper_runs, zui.case.lower_runs }) |runs| for (runs) |run| {
                var cp: u32 = run.lo;
                while (cp <= run.hi) : (cp += run.stride) {
                    const to: u21 = @intCast(@as(i64, cp) + run.delta);
                    const from: u21 = @intCast(cp);
                    if (isTurkishI(from) or isTurkishI(to)) continue;
                    const has_from = contains(s.ranges.items[0..before], from);
                    const has_to = contains(s.ranges.items[0..before], to);
                    if (has_from and !has_to) {
                        try s.add(gpa, to, to);
                        added = true;
                    } else if (has_to and !has_from) {
                        try s.add(gpa, from, from);
                        added = true;
                    }
                }
            };
            s.canonical();
            if (!added) return;
        }
    }

    /// Adds every code point whose category `pick` accepts.
    pub fn addCategories(s: *Set, gpa: std.mem.Allocator, pick: *const fn (Category) bool) error{OutOfMemory}!void {
        var next: u32 = 0; // code points before the next range are Cn
        for (zui.category.ranges) |r| {
            if (r.lo > next and pick(.cn)) try s.add(gpa, @intCast(next), r.lo - 1);
            if (pick(r.cat)) try s.add(gpa, r.lo, r.hi);
            next = @as(u32, r.hi) + 1;
        }
        if (next <= max_cp and pick(.cn)) try s.add(gpa, @intCast(next), max_cp);
        s.canonical();
    }
};

fn isTurkishI(cp: u21) bool {
    return cp == 0x130 or cp == 0x131;
}

/// Whether canonical `ranges` hold `cp`.
pub fn contains(ranges: []const Range, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < ranges[mid].lo) hi = mid else if (cp > ranges[mid].hi) lo = mid + 1 else return true;
    }
    return false;
}

/// `\d`: decimal digits (Nd).
pub fn isDigit(c: Category) bool {
    return c == .nd;
}

/// `\w` without the joiners (added by `perl`): letters, marks, decimal
/// and letter numbers, connector punctuation.
pub fn isWordCategory(c: Category) bool {
    return switch (c) {
        .lu, .ll, .lt, .lm, .lo, .mn, .mc, .me, .nd, .nl, .pc => true,
        else => false,
    };
}

/// Whether `cp` is a word character (`\w`, and the sides of `\b`).
pub fn isWord(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_';
    return cp == 0x200C or cp == 0x200D or isWordCategory(zui.category.of(cp));
}

/// White_Space (PropList.txt): `\s`.
pub const space = [_]Range{
    .{ .lo = 0x09, .hi = 0x0D },     .{ .lo = 0x20, .hi = 0x20 },     .{ .lo = 0x85, .hi = 0x85 },
    .{ .lo = 0xA0, .hi = 0xA0 },     .{ .lo = 0x1680, .hi = 0x1680 }, .{ .lo = 0x2000, .hi = 0x200A },
    .{ .lo = 0x2028, .hi = 0x2029 }, .{ .lo = 0x202F, .hi = 0x202F }, .{ .lo = 0x205F, .hi = 0x205F },
    .{ .lo = 0x3000, .hi = 0x3000 },
};

/// A Perl class: `d`, `w` or `s`.
pub fn perl(s: *Set, gpa: std.mem.Allocator, which: u8) error{OutOfMemory}!void {
    switch (which) {
        'd' => try s.addCategories(gpa, &isDigit),
        'w' => {
            try s.addCategories(gpa, &isWordCategory);
            try s.add(gpa, 0x200C, 0x200D);
        },
        's' => try s.addSet(gpa, &space),
        else => unreachable,
    }
    s.canonical();
}

const testing = std.testing;

fn expectRanges(want: []const Range, s: Set) !void {
    try testing.expectEqualSlices(Range, want, s.ranges.items);
}

test "canonical sorts and merges ranges that overlap or touch" {
    var s: Set = .{};
    defer s.deinit(testing.allocator);
    try s.add(testing.allocator, 'x', 'z');
    try s.add(testing.allocator, 'a', 'c');
    try s.add(testing.allocator, 'd', 'f'); // touches a-c
    try s.add(testing.allocator, 'b', 'b');
    s.canonical();
    try expectRanges(&.{ .{ .lo = 'a', .hi = 'f' }, .{ .lo = 'x', .hi = 'z' } }, s);
    try testing.expect(contains(s.ranges.items, 'e'));
    try testing.expect(!contains(s.ranges.items, 'g'));
}

test "negating covers everything else, to U+10FFFF" {
    var s: Set = .{};
    defer s.deinit(testing.allocator);
    try s.add(testing.allocator, 0, 'a' - 1);
    try s.add(testing.allocator, 'c', 'c');
    s.canonical();
    try s.negate(testing.allocator);
    try expectRanges(&.{ .{ .lo = 'a', .hi = 'b' }, .{ .lo = 'd', .hi = max_cp } }, s);
    try s.negate(testing.allocator);
    try expectRanges(&.{ .{ .lo = 0, .hi = 'a' - 1 }, .{ .lo = 'c', .hi = 'c' } }, s);
}

test "closing under case adds capitals, small letters and the odd ones out" {
    var s: Set = .{};
    defer s.deinit(testing.allocator);
    try s.add(testing.allocator, 'k', 'k');
    try s.add(testing.allocator, 's', 's');
    s.canonical();
    try s.caseClose(testing.allocator);
    for ([_]u21{ 'k', 'K', 0x212A, 's', 'S', 0x17F }) |c| try testing.expect(contains(s.ranges.items, c));
    try testing.expect(!contains(s.ranges.items, 't'));
}

test "the Turkish dotted and dotless i stay out of i's case" {
    var s: Set = .{};
    defer s.deinit(testing.allocator);
    try s.add(testing.allocator, 'i', 'i');
    s.canonical();
    try s.caseClose(testing.allocator);
    try expectRanges(&.{ .{ .lo = 'I', .hi = 'I' }, .{ .lo = 'i', .hi = 'i' } }, s);
}

test "Perl classes are Unicode: digits, words, spaces" {
    const gpa = testing.allocator;
    var d: Set = .{};
    defer d.deinit(gpa);
    try perl(&d, gpa, 'd');
    try testing.expect(contains(d.ranges.items, '7') and contains(d.ranges.items, 0x0663));
    try testing.expect(!contains(d.ranges.items, 'a'));
    var w: Set = .{};
    defer w.deinit(gpa);
    try perl(&w, gpa, 'w');
    for ([_]u21{ 'a', 'Z', '_', '5', 0xE9, 0x05D0, 0x0301 }) |c| try testing.expect(contains(w.ranges.items, c));
    try testing.expect(!contains(w.ranges.items, '-'));
    try testing.expectEqual(isWord(0x05D0), contains(w.ranges.items, 0x05D0));
    var sp: Set = .{};
    defer sp.deinit(gpa);
    try perl(&sp, gpa, 's');
    try testing.expect(contains(sp.ranges.items, '\t') and contains(sp.ranges.items, 0x3000));
    try testing.expect(!contains(sp.ranges.items, 'x'));
}
