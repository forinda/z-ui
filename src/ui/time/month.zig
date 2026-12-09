// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Months and weeks: a month laid out in weeks (`Month.weeks`, Python's
//! `calendar.monthcalendar`) and as text (`Month.format`, the layout of
//! `cal` and Python's `TextCalendar.formatmonth`), dates stepped through
//! (`days`: each one the start and a whole number of steps, as
//! dateutil's `start + relativedelta(months=+i)`, not the last one
//! stepped again; `rrule` skips months without the day instead), the nth weekday of a month (`nthWeekday`, dateutil's
//! `relativedelta(weekday=FR(3))`) and the day of an ISO 8601 week date
//! (`fromWeek`, Python's `date.fromisocalendar`).
//!
//! ponytail: names are English only; #582 and E31's locales (#439) lift
//! it. Nothing here allocates; no function panics on any field values.
//!
//! Spec: https://docs.python.org/3/library/calendar.html,
//! https://dateutil.readthedocs.io/en/stable/relativedelta.html,
//! https://www.iso.org/iso-8601-date-and-time-format.html (week dates)

const std = @import("std");
const calendar = @import("calendar.zig");
const PlainDate = calendar.PlainDate;
const Weekday = calendar.Weekday;
const Duration = calendar.Duration;

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const day_abbrs = [_][]const u8{ "Mo", "Tu", "We", "Th", "Fr", "Sa", "Su" };

/// A month of a year: what a month view shows.
///
/// Its fields are public; a month past 1..12 is taken as the nearest
/// (0 as January, 15 as December) and a year past `PlainDate`'s range
/// as its nearest end.
pub const Month = struct {
    /// -271821 to 275760; 0 is 1 BC.
    year: i32,
    /// 1 to 12.
    month: u4,

    /// A month in weeks: `days[row][column]`, `rows` of them used (4 to
    /// 6); a cell outside the month, or outside `PlainDate`'s range, is
    /// null, and so is every cell of the rows past `rows`.
    pub const Weeks = struct {
        days: [6][7]?PlainDate,
        rows: u3,
    };

    /// The month's weeks, each starting on `first`: the first row holds
    /// its 1st, the last its last day.
    pub fn weeks(m: Month, first: Weekday) Weeks {
        const y = std.math.clamp(m.year, PlainDate.min.year, PlainDate.max.year);
        const mo = std.math.clamp(m.month, 1, 12);
        const one: PlainDate = .{ .year = y, .month = mo, .day = 1 };
        const off: usize = @intCast(@mod(@as(i8, @backingInt(one.weekday())) - @backingInt(first), 7));
        const len = one.daysInMonth();
        var out: Weeks = .{ .days = @splat(@splat(null)), .rows = @intCast((off + len + 6) / 7) };
        for (1..@as(usize, len) + 1) |day| {
            const d: PlainDate = .{ .year = y, .month = mo, .day = @intCast(day) };
            const k = off + day - 1;
            if (d.valid()) out.days[k / 7][k % 7] = d;
        }
        return out;
    }

    /// The month as `cal` and Python's `TextCalendar(0).formatmonth`
    /// write it, Monday first: its name and year centred over the
    /// weeks, "Mo Tu We Th Fr Sa Su", then a line per week, days right
    /// aligned in two columns, trailing spaces cut. For `{f}`.
    pub fn format(m: Month, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return m.formatFrom(w, .monday);
    }

    /// `format` with weeks starting on `first`. Years 1 to 9999 are
    /// written as numbers ("January 5"), others as `PlainDate`'s `{f}`
    /// writes them ("0000", "-000001", "+010000").
    pub fn formatFrom(m: Month, w: *std.Io.Writer, first: Weekday) std.Io.Writer.Error!void {
        const width = 7 * 3 - 1;
        const mo = std.math.clamp(m.month, 1, 12);
        const year = std.math.clamp(m.year, PlainDate.min.year, PlainDate.max.year);
        // "September -271821" is the longest title: 17 bytes.
        var title_buf: [32]u8 = undefined;
        var title: std.Io.Writer = .fixed(&title_buf);
        title.print("{s} ", .{month_names[mo - 1]}) catch unreachable; // fits: 10 bytes
        if (year >= 1 and year <= 9999) {
            title.print("{d}", .{year}) catch unreachable; // fits: 4 more
        } else {
            // Only the year of the date is written.
            var date_buf: [24]u8 = undefined;
            const date = std.fmt.bufPrint(&date_buf, "{f}", .{PlainDate{ .year = year, .month = 1, .day = 1 }}) catch unreachable; // 17 bytes at most
            title.writeAll(date[0 .. date.len - "-01-01".len]) catch unreachable; // fits: 12 more
        }
        // Centred as Python's str.center: the odd space to the right.
        const t = title.buffered();
        try w.splatByteAll(' ', (width -| t.len) / 2);
        try w.print("{s}\n", .{t});
        for (0..7) |k| {
            try w.writeAll(day_abbrs[(k + @backingInt(first)) % 7]);
            try w.writeAll(if (k == 6) "\n" else " ");
        }
        const ws = m.weeks(first);
        for (ws.days[0..ws.rows]) |row| {
            var line: [width]u8 = @splat(' ');
            var end: usize = 0;
            for (row, 0..) |cell, k| if (cell) |d| {
                _ = std.fmt.bufPrint(line[k * 3 ..][0..2], "{d:>2}", .{d.day}) catch unreachable; // two digits
                end = k * 3 + 2;
            };
            try w.print("{s}\n", .{line[0..end]});
        }
    }
};

/// Dates from `start` to `end`, both included, `step` apart; made by
/// `days`.
pub const Days = struct {
    start: PlainDate,
    end: PlainDate,
    step: Duration,
    /// How many steps from `start` the next date is.
    i: i64 = 0,
    done: bool = false,

    /// The next date, or null once past `end` or the range.
    pub fn next(it: *Days) ?PlainDate {
        if (it.done) return null;
        // `days` checked the step; a `Days` built by hand may not be.
        const sign = it.step.sign() catch 0;
        const time_free = it.step.hours == 0 and it.step.minutes == 0 and it.step.seconds == 0 and it.step.nanoseconds == 0;
        const d = (if (sign != 0 and time_free) it.at() else null) orelse {
            it.done = true;
            return null;
        };
        if (d.compare(it.end) == (if (sign > 0) std.math.Order.gt else .lt)) {
            it.done = true;
            return null;
        }
        it.i += 1;
        return d;
    }

    /// `start` and `i` steps; null past the range or `i32`.
    fn at(it: *const Days) ?PlainDate {
        const i = std.math.cast(i32, it.i) orelse return null;
        var by: Duration = .{};
        inline for (.{ "years", "months", "weeks", "days" }) |name| {
            @field(by, name) = std.math.mul(i32, @field(it.step, name), i) catch return null;
        }
        return it.start.add(by, .constrain) catch null;
    }
};

/// Dates from `start` to `end` (both included), `step` apart, either
/// way: forward for a positive step, back for a negative one, none when
/// `end` is on the other side. Each date is `start` and a whole number
/// of steps (`.constrain`), so P1M from 31 January gives 31 January,
/// 28 February, 31 March. Both ends are clamped first (`clamped`): 30
/// February 2026 as `start` starts on 28 February, and dates are checked
/// against the clamped `end`. `error.InvalidStep` for a step that is zero or
/// has hours or smaller, `error.MixedSigns` for one of both signs.
pub fn days(start: PlainDate, end: PlainDate, step: Duration) error{ InvalidStep, MixedSigns }!Days {
    const sign = try step.sign();
    if (sign == 0 or step.hours != 0 or step.minutes != 0 or step.seconds != 0 or step.nanoseconds != 0) return error.InvalidStep;
    return .{ .start = start.clamped(), .end = end.clamped(), .step = step };
}

/// The `n`th `weekday` of `month` (1 to 12) of `year`: n 1 to 5 counts
/// from the month's start, -1 to -5 from its end (-1 the last). Null
/// when the month has no such day, for any other `n` or month, and
/// outside `PlainDate`'s range.
pub fn nthWeekday(year: i32, month: u4, weekday: Weekday, n: i8) ?PlainDate {
    if (month < 1 or month > 12 or n == 0 or n > 5 or n < -5) return null;
    if (year < PlainDate.min.year or year > PlainDate.max.year) return null;
    const len: i8 = (PlainDate{ .year = year, .month = month, .day = 1 }).daysInMonth();
    const wd: i8 = @backingInt(weekday);
    const day: i8 = if (n > 0)
        1 + @mod(wd - @backingInt((PlainDate{ .year = year, .month = month, .day = 1 }).weekday()), 7) + (n - 1) * 7
    else
        len - @mod(@as(i8, @backingInt((PlainDate{ .year = year, .month = month, .day = @intCast(len) }).weekday())) - wd, 7) + (n + 1) * 7;
    if (day < 1 or day > len) return null;
    const d: PlainDate = .{ .year = year, .month = month, .day = @intCast(day) };
    return if (d.valid()) d else null;
}

/// The day of the ISO 8601 week date `year`-W`week`-`weekday`, as
/// `PlainDate.weekOfYear` counts weeks (2025-W01-1 is 2024-12-30).
/// `error.OutOfRange` for week 0, a week past the year's last (52 or
/// 53), and outside `PlainDate`'s range.
pub fn fromWeek(year: i32, week: u6, weekday: Weekday) error{OutOfRange}!PlainDate {
    if (week < 1 or week > 53 or year < PlainDate.min.year or year > PlainDate.max.year) return error.OutOfRange;
    // Week 1 holds 4 January.
    const jan4: PlainDate = .{ .year = year, .month = 1, .day = 4 };
    const n = jan4.epochDays() - @as(i32, @backingInt(jan4.weekday())) + (@as(i32, week) - 1) * 7 + @backingInt(weekday);
    const d = try PlainDate.fromEpochDays(n);
    const w = d.weekOfYear();
    if (w.year != year or w.week != week) return error.OutOfRange;
    return d;
}

const testing = std.testing;

fn ymd(y: i32, m: u4, d: u5) PlainDate {
    return .{ .year = y, .month = m, .day = d };
}

/// The weeks walked a day at a time from the week holding the 1st.
fn walkedWeeks(m: Month, first: Weekday) Month.Weeks {
    var out: Month.Weeks = .{ .days = @splat(@splat(null)), .rows = 0 };
    const n0 = ymd(m.year, m.month, 1).startOfWeek(first).epochDays();
    for (0..42) |k| {
        const d = PlainDate.fromEpochDays(n0 + @as(i32, @intCast(k))) catch continue;
        if (d.month != m.month) continue;
        out.days[k / 7][k % 7] = d;
        out.rows = @intCast(k / 7 + 1);
    }
    return out;
}

test "#590: every month of 1970 to 2100 in weeks, Monday and Sunday first, as walked a day at a time" {
    var y: i32 = 1970;
    while (y <= 2100) : (y += 1) for (1..13) |mo| for ([_]Weekday{ .monday, .sunday }) |first| {
        const m: Month = .{ .year = y, .month = @intCast(mo) };
        try testing.expectEqual(walkedWeeks(m, first), m.weeks(first));
    };
    try testing.expectEqual(4, (Month{ .year = 2021, .month = 2 }).weeks(.monday).rows);
    try testing.expectEqual(6, (Month{ .year = 2026, .month = 8 }).weeks(.monday).rows);
}

test "#590: weeks as Python's calendar.monthcalendar gives them" {
    const cases = [_]struct { first: Weekday, y: i32, m: u4, rows: []const [7]u5 }{
        .{ .first = .monday, .y = 2021, .m = 2, .rows = &.{ .{ 1, 2, 3, 4, 5, 6, 7 }, .{ 8, 9, 10, 11, 12, 13, 14 }, .{ 15, 16, 17, 18, 19, 20, 21 }, .{ 22, 23, 24, 25, 26, 27, 28 } } },
        .{ .first = .monday, .y = 2024, .m = 2, .rows = &.{ .{ 0, 0, 0, 1, 2, 3, 4 }, .{ 5, 6, 7, 8, 9, 10, 11 }, .{ 12, 13, 14, 15, 16, 17, 18 }, .{ 19, 20, 21, 22, 23, 24, 25 }, .{ 26, 27, 28, 29, 0, 0, 0 } } },
        .{ .first = .monday, .y = 2026, .m = 8, .rows = &.{ .{ 0, 0, 0, 0, 0, 1, 2 }, .{ 3, 4, 5, 6, 7, 8, 9 }, .{ 10, 11, 12, 13, 14, 15, 16 }, .{ 17, 18, 19, 20, 21, 22, 23 }, .{ 24, 25, 26, 27, 28, 29, 30 }, .{ 31, 0, 0, 0, 0, 0, 0 } } },
        .{ .first = .sunday, .y = 2026, .m = 12, .rows = &.{ .{ 0, 0, 1, 2, 3, 4, 5 }, .{ 6, 7, 8, 9, 10, 11, 12 }, .{ 13, 14, 15, 16, 17, 18, 19 }, .{ 20, 21, 22, 23, 24, 25, 26 }, .{ 27, 28, 29, 30, 31, 0, 0 } } },
        .{ .first = .sunday, .y = 2015, .m = 2, .rows = &.{ .{ 1, 2, 3, 4, 5, 6, 7 }, .{ 8, 9, 10, 11, 12, 13, 14 }, .{ 15, 16, 17, 18, 19, 20, 21 }, .{ 22, 23, 24, 25, 26, 27, 28 } } },
        .{ .first = .monday, .y = 1970, .m = 1, .rows = &.{ .{ 0, 0, 0, 1, 2, 3, 4 }, .{ 5, 6, 7, 8, 9, 10, 11 }, .{ 12, 13, 14, 15, 16, 17, 18 }, .{ 19, 20, 21, 22, 23, 24, 25 }, .{ 26, 27, 28, 29, 30, 31, 0 } } },
        .{ .first = .wednesday, .y = 2100, .m = 12, .rows = &.{ .{ 1, 2, 3, 4, 5, 6, 7 }, .{ 8, 9, 10, 11, 12, 13, 14 }, .{ 15, 16, 17, 18, 19, 20, 21 }, .{ 22, 23, 24, 25, 26, 27, 28 }, .{ 29, 30, 31, 0, 0, 0, 0 } } },
    };
    for (cases) |c| {
        const got = (Month{ .year = c.y, .month = c.m }).weeks(c.first);
        try testing.expectEqual(c.rows.len, got.rows);
        for (0..6) |r| for (0..7) |k| {
            const want: ?PlainDate = if (r < c.rows.len and c.rows[r][k] != 0) ymd(c.y, c.m, c.rows[r][k]) else null;
            try testing.expectEqual(want, got.days[r][k]);
        };
    }
}

test "#590: weeks at the range's ends leave the days outside it null; any fields give weeks, never a panic" {
    const first = (Month{ .year = PlainDate.min.year, .month = 4 }).weeks(.monday);
    const last = (Month{ .year = PlainDate.max.year, .month = 9 }).weeks(.monday);
    var seen: u32 = 0;
    for (first.days) |row| for (row) |cell| if (cell) |d| {
        try testing.expect(d.valid() and d.day >= 19);
        seen += 1;
    };
    for (last.days) |row| for (row) |cell| if (cell) |d| {
        try testing.expect(d.valid() and d.day <= 13);
        seen += 1;
    };
    try testing.expectEqual(12 + 13, seen);
    for ([_]i32{ std.math.minInt(i32), -271822, 0, 275761, std.math.maxInt(i32) }) |y| for ([_]u4{ 0, 1, 2, 12, 13, 15 }) |mo| {
        const w = (Month{ .year = y, .month = mo }).weeks(.sunday);
        try testing.expect(w.rows >= 4 and w.rows <= 6);
        for (w.days) |row| for (row) |cell| if (cell) |d| try testing.expect(d.valid());
    };
    // Month 0 is January, 15 December.
    try testing.expectEqual(ymd(2026, 1, 1), (Month{ .year = 2026, .month = 0 }).weeks(.monday).days[0][3]);
    try testing.expectEqual(ymd(2026, 12, 31), (Month{ .year = 2026, .month = 15 }).weeks(.monday).days[4][3]);
}

fn expectText(want: []const u8, m: Month, first: Weekday) !void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try m.formatFrom(&w, first);
    try testing.expectEqualStrings(want, w.buffered());
}

test "#590: format writes a month as cal and Python's TextCalendar do, byte for byte" {
    try expectText("   December 2026\nMo Tu We Th Fr Sa Su\n    1  2  3  4  5  6\n 7  8  9 10 11 12 13\n14 15 16 17 18 19 20\n21 22 23 24 25 26 27\n28 29 30 31\n", .{ .year = 2026, .month = 12 }, .monday);
    try expectText("   February 2021\nMo Tu We Th Fr Sa Su\n 1  2  3  4  5  6  7\n 8  9 10 11 12 13 14\n15 16 17 18 19 20 21\n22 23 24 25 26 27 28\n", .{ .year = 2021, .month = 2 }, .monday);
    try expectText("   December 2026\nSu Mo Tu We Th Fr Sa\n       1  2  3  4  5\n 6  7  8  9 10 11 12\n13 14 15 16 17 18 19\n20 21 22 23 24 25 26\n27 28 29 30 31\n", .{ .year = 2026, .month = 12 }, .sunday);
    try expectText("     January 5\nMo Tu We Th Fr Sa Su\n                1  2\n 3  4  5  6  7  8  9\n10 11 12 13 14 15 16\n17 18 19 20 21 22 23\n24 25 26 27 28 29 30\n31\n", .{ .year = 5, .month = 1 }, .monday);
    var buf: [256]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{f}", .{Month{ .year = 2026, .month = 12 }});
    try testing.expect(std.mem.startsWith(u8, s, "   December 2026\nMo Tu"));
}

test "#590: format writes years outside 1 to 9999 as {f} does, and the range's ends' missing days blank" {
    var buf: [256]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, try std.fmt.bufPrint(&buf, "{f}", .{Month{ .year = 0, .month = 3 }}), "     March 0000\n"));
    try testing.expect(std.mem.startsWith(u8, try std.fmt.bufPrint(&buf, "{f}", .{Month{ .year = -1, .month = 3 }}), "   March -000001\n"));
    try testing.expect(std.mem.startsWith(u8, try std.fmt.bufPrint(&buf, "{f}", .{Month{ .year = 10000, .month = 3 }}), "   March +010000\n"));
    // -271821-04-19 is a Monday: the first row with a day is its week.
    try expectText("   April -271821\nMo Tu We Th Fr Sa Su\n\n\n\n19 20 21 22 23 24 25\n26 27 28 29 30\n", .{ .year = PlainDate.min.year, .month = 4 }, .monday);
    // A year past the range is its end's, in the title as in the weeks.
    try testing.expect(std.mem.startsWith(u8, try std.fmt.bufPrint(&buf, "{f}", .{Month{ .year = std.math.maxInt(i32), .month = 3 }}), "   March +275760\n"));
    try testing.expect(std.mem.startsWith(u8, try std.fmt.bufPrint(&buf, "{f}", .{Month{ .year = std.math.minInt(i32), .month = 9 }}), " September -271821\n"));
    // A writer too small fails, it doesn't panic.
    var small: [10]u8 = undefined;
    var w: std.Io.Writer = .fixed(&small);
    try testing.expectError(error.WriteFailed, (Month{ .year = 2026, .month = 12 }).format(&w));
}

fn collect(it: *Days, out: []PlainDate) []PlainDate {
    var n: usize = 0;
    while (it.next()) |d| : (n += 1) out[n] = d;
    return out[0..n];
}

test "#590: days steps a day over a leap February, a week, and a month from the start, not compounded" {
    var buf: [64]PlainDate = undefined;
    var it = try days(ymd(2024, 2, 27), ymd(2024, 3, 2), .{ .days = 1 });
    try testing.expectEqualSlices(PlainDate, &.{ ymd(2024, 2, 27), ymd(2024, 2, 28), ymd(2024, 2, 29), ymd(2024, 3, 1), ymd(2024, 3, 2) }, collect(&it, &buf));
    it = try days(ymd(2026, 12, 1), ymd(2026, 12, 31), .{ .weeks = 1 });
    try testing.expectEqualSlices(PlainDate, &.{ ymd(2026, 12, 1), ymd(2026, 12, 8), ymd(2026, 12, 15), ymd(2026, 12, 22), ymd(2026, 12, 29) }, collect(&it, &buf));
    it = try days(ymd(2027, 1, 31), ymd(2027, 5, 1), .{ .months = 1 });
    try testing.expectEqualSlices(PlainDate, &.{ ymd(2027, 1, 31), ymd(2027, 2, 28), ymd(2027, 3, 31), ymd(2027, 4, 30) }, collect(&it, &buf));
    // Backwards.
    it = try days(ymd(2027, 3, 31), ymd(2027, 1, 1), .{ .months = -1 });
    try testing.expectEqualSlices(PlainDate, &.{ ymd(2027, 3, 31), ymd(2027, 2, 28), ymd(2027, 1, 31) }, collect(&it, &buf));
    it = try days(ymd(2026, 12, 3), ymd(2026, 12, 1), .{ .days = -1 });
    try testing.expectEqualSlices(PlainDate, &.{ ymd(2026, 12, 3), ymd(2026, 12, 2), ymd(2026, 12, 1) }, collect(&it, &buf));
    // One date when start is end; none when end is on the other side.
    it = try days(ymd(2026, 12, 9), ymd(2026, 12, 9), .{ .years = 1 });
    try testing.expectEqualSlices(PlainDate, &.{ymd(2026, 12, 9)}, collect(&it, &buf));
    it = try days(ymd(2026, 12, 9), ymd(2026, 12, 8), .{ .days = 1 });
    try testing.expectEqual(null, it.next());
    try testing.expectEqual(null, it.next());
    it = try days(ymd(2026, 12, 9), ymd(2026, 12, 10), .{ .days = -1 });
    try testing.expectEqual(null, it.next());
}

test "#590: days refuses a zero, sub-day or mixed-sign step, and stops at the range's ends" {
    try testing.expectError(error.InvalidStep, days(ymd(2026, 1, 1), ymd(2027, 1, 1), .{}));
    try testing.expectError(error.InvalidStep, days(ymd(2026, 1, 1), ymd(2027, 1, 1), .{ .hours = 24 }));
    try testing.expectError(error.InvalidStep, days(ymd(2026, 1, 1), ymd(2027, 1, 1), .{ .days = 1, .nanoseconds = 1 }));
    try testing.expectError(error.MixedSigns, days(ymd(2026, 1, 1), ymd(2027, 1, 1), .{ .months = 1, .days = -1 }));
    var buf: [8]PlainDate = undefined;
    var it = try days(ymd(275760, 9, 11), ymd(std.math.maxInt(i32), 12, 31), .{ .days = 1 });
    try testing.expectEqualSlices(PlainDate, &.{ ymd(275760, 9, 11), ymd(275760, 9, 12), PlainDate.max }, collect(&it, &buf));
    it = try days(PlainDate.min, ymd(std.math.minInt(i32), 1, 1), .{ .years = -1 });
    try testing.expectEqualSlices(PlainDate, &.{PlainDate.min}, collect(&it, &buf));
    it = try days(ymd(2026, 1, 1), PlainDate.max, .{ .years = std.math.maxInt(i32) });
    try testing.expectEqualSlices(PlainDate, &.{ymd(2026, 1, 1)}, collect(&it, &buf));
    it = try days(ymd(2026, 1, 1), PlainDate.max, .{ .days = std.math.maxInt(i32) });
    try testing.expectEqualSlices(PlainDate, &.{ymd(2026, 1, 1)}, collect(&it, &buf));
    // Built by hand with a step `days` refuses: no dates, not an endless loop.
    for ([_]Duration{ .{}, .{ .days = 1, .months = -1 }, .{ .hours = 48 } }) |step| {
        it = .{ .start = ymd(2026, 1, 1), .end = PlainDate.max, .step = step };
        try testing.expectEqual(null, it.next());
    }
}

test "#590: nthWeekday: Thanksgiving and Memorial Day 2000 to 2030, a fifth weekday or none, n out of range" {
    var y: i32 = 2000;
    while (y <= 2030) : (y += 1) {
        // Thanksgiving is the Thursday of 22 to 28 November, Memorial
        // Day the Monday of 25 to 31 May.
        var thanksgiving: ?PlainDate = null;
        var memorial: ?PlainDate = null;
        for (22..29) |d| if (ymd(y, 11, @intCast(d)).weekday() == .thursday) {
            thanksgiving = ymd(y, 11, @intCast(d));
        };
        for (25..32) |d| if (ymd(y, 5, @intCast(d)).weekday() == .monday) {
            memorial = ymd(y, 5, @intCast(d));
        };
        try testing.expectEqual(thanksgiving, nthWeekday(y, 11, .thursday, 4));
        try testing.expectEqual(memorial, nthWeekday(y, 5, .monday, -1));
    }
    try testing.expectEqual(ymd(2026, 11, 26), nthWeekday(2026, 11, .thursday, 4));
    try testing.expectEqual(ymd(2026, 5, 25), nthWeekday(2026, 5, .monday, -1));
    // December 2026 has five Tuesdays, Wednesdays and Thursdays.
    try testing.expectEqual(ymd(2026, 12, 29), nthWeekday(2026, 12, .tuesday, 5));
    try testing.expectEqual(ymd(2026, 12, 1), nthWeekday(2026, 12, .tuesday, -5));
    try testing.expectEqual(ymd(2026, 12, 22), nthWeekday(2026, 12, .tuesday, -2));
    try testing.expectEqual(null, nthWeekday(2026, 12, .friday, 5));
    try testing.expectEqual(null, nthWeekday(2026, 12, .friday, -5));
    try testing.expectEqual(ymd(2026, 12, 4), nthWeekday(2026, 12, .friday, 1));
    for ([_]i8{ 0, 6, -6, std.math.minInt(i8), std.math.maxInt(i8) }) |n| try testing.expectEqual(null, nthWeekday(2026, 12, .friday, n));
    try testing.expectEqual(null, nthWeekday(2026, 0, .friday, 1));
    try testing.expectEqual(null, nthWeekday(2026, 13, .friday, 1));
    try testing.expectEqual(null, nthWeekday(std.math.maxInt(i32), 1, .friday, 1));
    // -271821-04-19 is a Monday; the Sunday before it isn't a day.
    try testing.expectEqual(PlainDate.min, nthWeekday(PlainDate.min.year, 4, .monday, 3));
    try testing.expectEqual(null, nthWeekday(PlainDate.min.year, 4, .sunday, 1));
    try testing.expectEqual(null, nthWeekday(PlainDate.max.year, 9, .monday, -1));
}

test "#590: fromWeek gives back every day of 1970 to 9999 from its ISO week; week 53 only when the year has it" {
    var n = ymd(1970, 1, 1).epochDays();
    while (n <= ymd(9999, 12, 31).epochDays()) : (n += 1) {
        const d = try PlainDate.fromEpochDays(n);
        const w = d.weekOfYear();
        try testing.expectEqual(d, try fromWeek(w.year, w.week, d.weekday()));
    }
    try testing.expectEqual(ymd(2020, 12, 31), try fromWeek(2020, 53, .thursday));
    try testing.expectEqual(ymd(2024, 12, 30), try fromWeek(2025, 1, .monday));
    // 2026 starts on a Thursday: it has a week 53, 2025 and 2027 don't.
    try testing.expectEqual(ymd(2026, 12, 28), try fromWeek(2026, 53, .monday));
    try testing.expectError(error.OutOfRange, fromWeek(2025, 53, .monday));
    try testing.expectError(error.OutOfRange, fromWeek(2027, 53, .monday));
    try testing.expectError(error.OutOfRange, fromWeek(2026, 0, .monday));
    try testing.expectError(error.OutOfRange, fromWeek(2026, 54, .monday));
    try testing.expectError(error.OutOfRange, fromWeek(2026, 63, .monday));
    try testing.expectEqual(PlainDate.min, try fromWeek(PlainDate.min.year, 16, .monday));
    try testing.expectError(error.OutOfRange, fromWeek(PlainDate.min.year, 15, .sunday));
    try testing.expectEqual(PlainDate.max, try fromWeek(PlainDate.max.year, 37, .saturday));
    try testing.expectError(error.OutOfRange, fromWeek(PlainDate.max.year, 37, .sunday));
    for ([_]i32{ std.math.minInt(i32), -271822, 275761, std.math.maxInt(i32) }) |y| try testing.expectError(error.OutOfRange, fromWeek(y, 1, .monday));
}
