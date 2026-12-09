// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! POSIX TZ strings, as a TZif file's footer gives them: the rule for
//! every time after the file's last transition. `EST5EDT,M3.2.0,M11.1.0`
//! is a standard time named EST five hours west of UTC (POSIX counts
//! west positive), a daylight time EDT an hour ahead of it, starting at
//! 02:00 on the second Sunday of March (`M3.2.0`) and ending at 02:00
//! on the first Sunday of November.
//!
//! Names are three or more letters, or anything of letters, digits,
//! `+` and `-` quoted in `<>` (`<+0330>`). Offsets are `[+-]hh[:mm[:ss]]`
//! up to 24 hours; a daylight time without one is an hour ahead.
//! Transition days are `Jn` (1 to 365, 29 February never counted), `n`
//! (0 to 365, counted) or `Mm.w.d` (month, week 1 to 5 where 5 is the
//! last, weekday 0 Sunday); times `/[+-]hh[:mm[:ss]]` from -167 to 167
//! hours (RFC 8536's extension), 02:00 by default. A rule starting on
//! 1 January at 00:00 and ending on 31 December past midnight by the
//! daylight saving is daylight time all year (`EST5EDT4,0/0,J365/25`).
//! A daylight time with no rule follows the US's (`M3.2.0,M11.1.0`),
//! as tzcode does.
//!
//! Text is untrusted: at most `max_text` bytes, anything else
//! `error.Malformed`. A time's offset is worked out from the rule's
//! transitions in the years around it: O(1), nothing allocated.
//!
//! Spec: https://pubs.opengroup.org/onlinepubs/9799919799/basedefs/V1_chap08.html#tag_08_03,
//! https://www.rfc-editor.org/rfc/rfc8536#section-3.3

const std = @import("std");
const calendar = @import("calendar.zig");

/// The longest TZ string read, in bytes.
pub const max_text = 256;
/// The longest zone abbreviation kept, in bytes.
pub const max_abbreviation = 16;

/// A zone abbreviation (`EST`, `+0330`), held in place.
pub const Abbreviation = struct {
    bytes: [max_abbreviation]u8 = undefined,
    len: u8 = 0,

    /// The abbreviation's text; borrows `a`.
    pub fn slice(a: *const Abbreviation) []const u8 {
        return a.bytes[0..@min(a.len, max_abbreviation)];
    }
};

/// A transition's day in a year.
pub const Day = union(enum) {
    /// `Jn`: 1 to 365, 29 February never counted.
    julian: u9,
    /// `n`: 0 to 365, 29 February counted.
    zero_based: u9,
    /// `Mm.w.d`: the `week`th (5: last) `weekday` (0 Sunday) of `month`.
    month: struct { month: u4, week: u3, weekday: u3 },
};

/// When a transition happens: a day and a time of it in seconds, in the
/// local time in effect before it.
pub const When = struct { day: Day, time_s: i32 = 2 * 3600 };

/// A daylight time and when it starts and ends.
pub const Daylight = struct {
    abbreviation: Abbreviation,
    /// Seconds east of UTC.
    offset_s: i32,
    start: When,
    end: When,
};

/// A zone's rule: its standard time, and its daylight time if any.
pub const Rule = struct {
    abbreviation: Abbreviation,
    /// Seconds east of UTC.
    offset_s: i32,
    daylight: ?Daylight = null,

    fn standard(r: *const Rule) Local {
        return .{ .offset_s = r.offset_s, .dst = false, .abbreviation = r.abbreviation.slice() };
    }
};

/// The local time at a moment.
pub const Local = struct {
    /// Seconds east of UTC.
    offset_s: i32,
    dst: bool,
    /// Borrows the rule.
    abbreviation: []const u8,
};

/// Reads a POSIX TZ string. `error.Malformed` for anything else, or
/// text longer than `max_text`.
pub fn parse(text: []const u8) error{Malformed}!Rule {
    if (text.len > max_text) return error.Malformed;
    var s: Scanner = .{ .text = text };
    var rule: Rule = .{ .abbreviation = try s.name(), .offset_s = -try s.clock(24) };
    if (s.done()) return rule;
    const abbreviation = try s.name();
    const offset_s = if (s.done() or s.peek() == ',') rule.offset_s + 3600 else -try s.clock(24);
    var rules: Scanner = if (s.done()) .{ .text = ",M3.2.0,M11.1.0" } else s;
    if (!rules.eat(',')) return error.Malformed;
    const start = try rules.when();
    if (!rules.eat(',')) return error.Malformed;
    const end = try rules.when();
    if (!rules.done()) return error.Malformed;
    rule.daylight = .{ .abbreviation = abbreviation, .offset_s = offset_s, .start = start, .end = end };
    return rule;
}

/// The local time at `t` seconds since 1970-01-01 UTC.
pub fn at(r: *const Rule, t: i64) Local {
    if (r.daylight) |*d| {
        if (inDaylight(r, d.*, t)) return .{ .offset_s = d.offset_s, .dst = true, .abbreviation = d.abbreviation.slice() };
    }
    return r.standard();
}

/// The first moment after `t` (seconds since 1970-01-01 UTC) where the
/// offset or abbreviation changes; null when they never do.
pub fn next(r: *const Rule, t: i64) ?i64 {
    const d = r.daylight orelse return null;
    if (d.offset_s == r.offset_s and std.mem.eql(u8, d.abbreviation.slice(), r.abbreviation.slice())) return null;
    // Each year has one start and one end; the next change is among the
    // next few years' (a rule that flips nothing, as daylight time all
    // year, has none).
    var events: [8]Event = undefined;
    const y = yearOf(t);
    for (0..4) |k| {
        const pair = transitions(r, d, y - 1 + @as(i64, @intCast(k)));
        events[2 * k] = pair[0];
        events[2 * k + 1] = pair[1];
    }
    std.mem.sort(Event, &events, {}, Event.lessThan);
    for (events) |e| {
        if (e.t <= t) continue;
        if (inDaylight(r, d, e.t - 1) != inDaylight(r, d, e.t)) return e.t;
    }
    return null;
}

/// A transition in a year: the start of daylight time or its end.
const Event = struct {
    t: i64,
    year: i64,
    end: bool,

    /// By time; at one moment the later year's first, so daylight time
    /// all year (one year's end at the next one's start) stays daylight,
    /// and a start and end at once leave standard time.
    fn lessThan(_: void, a: Event, b: Event) bool {
        if (a.t != b.t) return a.t < b.t;
        if (a.year != b.year) return a.year < b.year;
        return !a.end and b.end;
    }
};

/// Whether daylight time is in effect at `t`: the latest transition at
/// or before it, among those of the years around it, is a start.
fn inDaylight(r: *const Rule, d: Daylight, t: i64) bool {
    // A transition is at most 167 hours from its year, so the latest one
    // at or before `t` is one of these years'.
    const y = yearOf(t);
    var best: ?Event = null;
    for (0..4) |k| for (transitions(r, d, y - 2 + @as(i64, @intCast(k)))) |e| {
        if (e.t <= t and (best == null or Event.lessThan({}, best.?, e))) best = e;
    };
    return if (best) |b| !b.end else false;
}

/// The UTC year of `t`, kept within `PlainDate`'s range.
fn yearOf(t: i64) i64 {
    const days = std.math.clamp(@divFloor(t, std.time.s_per_day), calendar.min_days, calendar.max_days);
    return calendar.daysToCivil(days).year;
}

/// The start and end of daylight time in year `y`, in seconds since
/// 1970-01-01 UTC: the start in standard time, the end in daylight time.
fn transitions(r: *const Rule, d: Daylight, y: i64) [2]Event {
    return .{
        .{ .t = dayOf(d.start.day, y) * std.time.s_per_day + d.start.time_s - r.offset_s, .year = y, .end = false },
        .{ .t = dayOf(d.end.day, y) * std.time.s_per_day + d.end.time_s - d.offset_s, .year = y, .end = true },
    };
}

/// The day a rule names in year `y`, in days since 1970-01-01. Fields
/// out of range are clamped (a rule's fields are public).
fn dayOf(day: Day, y: i64) i64 {
    const jan1 = calendar.civilToDays(y, 1, 1);
    switch (day) {
        .julian => |n| {
            const k = std.math.clamp(n, 1, 365);
            return jan1 + k - 1 + @intFromBool(calendar.leap(y) and k >= 60);
        },
        .zero_based => |n| return jan1 + @min(n, 365),
        .month => |m| {
            const month: u4 = std.math.clamp(m.month, 1, 12);
            const week: i64 = std.math.clamp(m.week, 1, 5);
            const first = calendar.civilToDays(y, month, 1);
            // 1970-01-01 was a Thursday: day 0 is weekday 4, Sunday 0.
            const weekday: i64 = @min(m.weekday, 6);
            var n = first + @mod(weekday - @mod(first + 4, 7), 7) + (week - 1) * 7;
            while (n >= first + calendar.monthLength(y, month)) n -= 7;
            return n;
        },
    }
}

/// A cursor over a TZ string; every read checks the length.
const Scanner = struct {
    text: []const u8,
    i: usize = 0,

    fn done(s: *const Scanner) bool {
        return s.i >= s.text.len;
    }

    /// The next byte; the caller checked `done`.
    fn peek(s: *const Scanner) u8 {
        return s.text[s.i];
    }

    fn eat(s: *Scanner, c: u8) bool {
        if (s.done() or s.peek() != c) return false;
        s.i += 1;
        return true;
    }

    /// A name: three or more letters, or `<` three or more letters,
    /// digits, `+` or `-`, then `>`.
    fn name(s: *Scanner) error{Malformed}!Abbreviation {
        const quoted = s.eat('<');
        const from = s.i;
        while (!s.done()) : (s.i += 1) {
            const c = s.peek();
            if (!(std.ascii.isAlphabetic(c) or (quoted and (std.ascii.isDigit(c) or c == '+' or c == '-')))) break;
        }
        const text = s.text[from..s.i];
        if (text.len < 3 or text.len > max_abbreviation) return error.Malformed;
        if (quoted and !s.eat('>')) return error.Malformed;
        var out: Abbreviation = .{ .len = @intCast(text.len) };
        @memcpy(out.bytes[0..text.len], text);
        return out;
    }

    /// `[+-]hh[:mm[:ss]]` with hours up to `max_hours`, in seconds.
    fn clock(s: *Scanner, max_hours: u32) error{Malformed}!i32 {
        const negative = s.eat('-');
        if (!negative) _ = s.eat('+');
        const hours = try s.number(3);
        if (hours > max_hours) return error.Malformed;
        var seconds: i32 = @intCast(hours * 3600);
        if (s.eat(':')) {
            const minutes = try s.number(2);
            if (minutes > 59) return error.Malformed;
            seconds += @intCast(minutes * 60);
            if (s.eat(':')) {
                const secs = try s.number(2);
                if (secs > 59) return error.Malformed;
                seconds += @intCast(secs);
            }
        }
        return if (negative) -seconds else seconds;
    }

    /// A transition: `Jn`, `n` or `Mm.w.d`, then `/time`.
    fn when(s: *Scanner) error{Malformed}!When {
        var out: When = .{ .day = undefined };
        if (s.eat('J')) {
            const n = try s.number(3);
            if (n < 1 or n > 365) return error.Malformed;
            out.day = .{ .julian = @intCast(n) };
        } else if (s.eat('M')) {
            const month = try s.number(2);
            if (month < 1 or month > 12 or !s.eat('.')) return error.Malformed;
            const week = try s.number(1);
            if (week < 1 or week > 5 or !s.eat('.')) return error.Malformed;
            const weekday = try s.number(1);
            if (weekday > 6) return error.Malformed;
            out.day = .{ .month = .{ .month = @intCast(month), .week = @intCast(week), .weekday = @intCast(weekday) } };
        } else {
            const n = try s.number(3);
            if (n > 365) return error.Malformed;
            out.day = .{ .zero_based = @intCast(n) };
        }
        if (s.eat('/')) out.time_s = try s.clock(167);
        return out;
    }

    /// One to `max_digits` decimal digits, and no more.
    fn number(s: *Scanner, max_digits: usize) error{Malformed}!u32 {
        var n: u32 = 0;
        var digits: usize = 0;
        while (!s.done() and std.ascii.isDigit(s.peek())) : (s.i += 1) {
            digits += 1;
            if (digits > max_digits) return error.Malformed;
            n = n * 10 + (s.peek() - '0');
        }
        if (digits == 0) return error.Malformed;
        return n;
    }
};

const testing = std.testing;

/// `zdump/posix.txt`: lines of a TZ string, a tab, then `seconds offset
/// abbreviation`, from `zdump -v -c 2037,2041` (glibc 2.43).
const zdump_posix = @embedFile("testdata/zdump/posix.txt");

test "#581: footer strings match zdump for 2037 to 2040" {
    var lines = std.mem.tokenizeScalar(u8, zdump_posix, '\n');
    var checked: usize = 0;
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, '\t');
        const tz = parts.next().?;
        var fields = std.mem.tokenizeScalar(u8, parts.next().?, ' ');
        const t = try std.fmt.parseInt(i64, fields.next().?, 10);
        const offset = try std.fmt.parseInt(i32, fields.next().?, 10);
        const abbreviation = fields.next().?;
        const rule = try parse(tz);
        const got = at(&rule, t);
        testing.expectEqual(offset, got.offset_s) catch |e| {
            std.debug.print("{s} at {d}\n", .{ tz, t });
            return e;
        };
        try testing.expectEqualStrings(abbreviation, got.abbreviation);
        checked += 1;
    }
    try testing.expectEqual(128, checked);
}

test "#581: next gives each transition zdump lists" {
    var lines = std.mem.tokenizeScalar(u8, zdump_posix, '\n');
    var before: ?i64 = null;
    var tz_before: []const u8 = "";
    var found: usize = 0;
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, '\t');
        const tz = parts.next().?;
        var fields = std.mem.tokenizeScalar(u8, parts.next().?, ' ');
        const t = try std.fmt.parseInt(i64, fields.next().?, 10);
        if (!std.mem.eql(u8, tz, tz_before)) before = null;
        tz_before = tz;
        // zdump lists a transition as the second before it and itself.
        if (before) |b| if (b + 1 == t) {
            const rule = try parse(tz);
            try testing.expectEqual(t, next(&rule, b).?);
            try testing.expectEqual(t, next(&rule, t - 3600 * 24 * 20).?);
            found += 1;
        };
        before = t;
    }
    try testing.expectEqual(64, found);
}

test "#581: a fixed offset, and daylight time all year, never change" {
    const fixed = try parse("<+0330>-3:30");
    try testing.expectEqual(12600, at(&fixed, 2_150_000_000).offset_s);
    try testing.expectEqualStrings("+0330", at(&fixed, 0).abbreviation);
    try testing.expectEqual(null, next(&fixed, 0));
    // TZ='EST5EDT4,0/0,J365/25' date -d @2150000000: EDT -0400, and in
    // August too.
    const all_year = try parse("EST5EDT4,0/0,J365/25");
    for ([_]i64{ 2_150_000_000, 2_165_000_000, 1_767_225_600, 1_767_225_600 + 5 * 3600 }) |t| {
        try testing.expectEqual(-4 * 3600, at(&all_year, t).offset_s);
        try testing.expectEqualStrings("EDT", at(&all_year, t).abbreviation);
    }
    try testing.expectEqual(null, next(&all_year, 2_150_000_000));
}

test "#581: rules' parts read as written" {
    const us = try parse("EST5EDT");
    try testing.expectEqual(-5 * 3600, us.offset_s);
    try testing.expectEqual(-4 * 3600, us.daylight.?.offset_s);
    try testing.expectEqual(Day{ .month = .{ .month = 3, .week = 2, .weekday = 0 } }, us.daylight.?.start.day);
    const quoted = try parse("<-03>+3<-02>2:00:00,J1/-167,365/167:00:00");
    try testing.expectEqualStrings("-03", quoted.abbreviation.slice());
    try testing.expectEqual(-3 * 3600, quoted.offset_s);
    try testing.expectEqual(When{ .day = .{ .julian = 1 }, .time_s = -167 * 3600 }, quoted.daylight.?.start);
    try testing.expectEqual(When{ .day = .{ .zero_based = 365 }, .time_s = 167 * 3600 }, quoted.daylight.?.end);
    const seconds = try parse("LMT-0:09:21");
    try testing.expectEqual(561, seconds.offset_s);
}

test "#581: malformed TZ strings are refused" {
    const bad = [_][]const u8{
        "",                            "E",                         "ES5",                     "EST",                        "EST+",
        "EST5:",                       "EST5:60",                   "EST25",                   "EST999",                     "EST5EDT,",
        "EST5EDT,M3.2.0",              "EST5EDT,M3.2.0,",           "EST5EDT,M13.1.0,M11.1.0", "EST5EDT,M3.6.0,M11.1.0",     "EST5EDT,M3.2.7,M11.1.0",
        "EST5EDT,J0,J365",             "EST5EDT,J366,J1",           "EST5EDT,366,1",           "EST5EDT,M3.2.0/168,M11.1.0", "EST5EDT,M3.2.0/-168,M11.1.0",
        "EST5EDT,M3.2.0/1:60,M11.1.0", "<+03",                      "<>3",                     "<+3>3",                      "<+0 3>3",
        "EST5EDT,M3.2.0,M11.1.0 ",     "EST5EDT,M3.2.0,M11.1.0,J1", "EST 5",                   "ABCDEFGHIJKLMNOPQ5",         "EST5EDT4,M3.2.0/999,M11.1.0",
        "EST999:00",                   "EST5EDT999",                "EST5\x00",
    };
    for (bad) |text| {
        testing.expectError(error.Malformed, parse(text)) catch |e| {
            std.debug.print("accepted {s}\n", .{text});
            return e;
        };
    }
    var long: [10_000]u8 = undefined;
    @memset(&long, 'A');
    long[long.len - 1] = '5';
    try testing.expectError(error.Malformed, parse(&long));
}

test "#581: every prefix and byte mutation of footers parses or is Malformed, and works out" {
    const good = [_][]const u8{
        "EST5EDT,M3.2.0,M11.1.0", "<+0330>-3:30",       "IST-1GMT0,M10.5.0,M3.5.0/1",       "AEST-10AEDT,M10.1.0,M4.1.0/3",
        "XXX3YYY,J60/2,J300/2",   "XXX3YYY,59/2,299/2", "<-03>3<-02>,M3.5.0/-2,M10.5.0/-1", "XXX3YYY,M3.2.0/167,M11.1.0/-167",
        "EST5EDT4,0/0,J365/25",
    };
    var buf: [64]u8 = undefined;
    for (good) |text| {
        for (0..text.len + 1) |n| exercise(text[0..n]);
        for (0..text.len) |i| for ([_]u8{ 0x01, 0x10, 0x20, 0x80, 0xff }) |flip| {
            @memcpy(buf[0..text.len], text);
            buf[i] ^= flip;
            exercise(buf[0..text.len]);
        };
    }
}

/// Parses `text` and, if it reads, works out times across the range.
fn exercise(text: []const u8) void {
    const rule = parse(text) catch return;
    for ([_]i64{ std.math.minInt(i64), -8_640_000_000_000, 0, 2_150_000_000, 8_640_000_000_000, std.math.maxInt(i64) }) |t| {
        _ = at(&rule, t);
        _ = next(&rule, t);
    }
}
