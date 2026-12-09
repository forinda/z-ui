// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Calendar values: a day (`PlainDate`), a time of day (`PlainTime`),
//! the two together (`PlainDateTime`) and an amount of calendar time
//! (`Duration`), with no time zone, after TC39's Temporal.
//!
//! Dates are the proleptic Gregorian calendar of ISO 8601 (year 0 is
//! 1 BC, -1 is 2 BC), over Temporal's range: -271821-04-19 to
//! +275760-09-13, 100,000,000 days either side of 1970-01-01 and one
//! more before. They are counted in days from 1970-01-01 by Howard
//! Hinnant's `days_from_civil` and `civil_from_days`, with no loops.
//!
//! Arithmetic is Temporal's: `add` steps years and months first, the
//! day cut to the month's length (`.constrain`) or refused (`.reject`),
//! then weeks and days; `until` counts whole years or months while the
//! date stepped to doesn't pass the other (its day not cut), then days.
//! So 31 January and P1M is the end of February, and adding back what
//! `until` gave returns the other date with `.constrain`.
//!
//! Nothing here allocates or logs.
//!
//! Spec: https://tc39.es/proposal-temporal/ (PlainDate, PlainTime,
//! PlainDateTime, Duration; DifferenceISODate, AddISODate),
//! https://www.iso.org/iso-8601-date-and-time-format.html,
//! https://howardhinnant.github.io/date_algorithms.html
// ponytail: ISO calendar only, English; no Duration balancing, rounding,
// `total` or `relativeTo` comparison; no PlainYearMonth or
// PlainMonthDay; no PlainTime.until or checked PlainTime.from; start and
// end of week and month clamp at the range's ends; PlainDateTime's
// first instant is one nanosecond before Temporal's (its date's
// midnight). Lifted as calendars, locales and E37's later stories need.

const std = @import("std");

/// A day of the week, Monday first as ISO 8601 counts them.
pub const Weekday = enum(u3) { monday, tuesday, wednesday, thursday, friday, saturday, sunday };

/// What a date that doesn't exist becomes (31 April, or 31 January and
/// a month): the month's last day (`constrain`), or an error
/// (`reject`).
pub const Overflow = enum { constrain, reject };

/// The units of a `Duration`, largest first: what `until` counts in.
pub const Unit = enum { year, month, week, day, hour, minute, second, nanosecond };

/// How fine a calendar value is shown or parsed: to the day or to the
/// minute (calendar labels and the date parser share it).
pub const Grain = enum { day, minute };

const ns_per_second: i64 = std.time.ns_per_s;
const ns_per_minute: i64 = 60 * ns_per_second;
const ns_per_hour: i64 = 60 * ns_per_minute;
const ns_per_day: i64 = 24 * ns_per_hour;

const min_year = -271821;
const max_year = 275760;
/// `PlainDate.min` in days since 1970-01-01.
pub const min_days = -100_000_001;
/// `PlainDate.max` in days since 1970-01-01.
pub const max_days = 100_000_000;

/// A day of the proleptic Gregorian calendar, with no time zone.
///
/// Its fields are public, so it can hold a day that isn't one (month 0,
/// 31 February, a year past the range). No method panics on any field
/// values; what one gives for a date that isn't `valid` is unspecified
/// (beyond what `epochDays` says), but always a value or an error.
pub const PlainDate = struct {
    /// -271821 to 275760; 0 is 1 BC.
    year: i32,
    /// 1 to 12.
    month: u4,
    /// 1 to the month's length.
    day: u5,

    /// The first and last days there are (Temporal's range).
    pub const min: PlainDate = .{ .year = min_year, .month = 4, .day = 19 };
    pub const max: PlainDate = .{ .year = max_year, .month = 9, .day = 13 };

    /// The day `year`-`month`-`day`. A month past 12 is December and a
    /// day past the month's end its last day with `.constrain`, an
    /// error with `.reject`. `error.OutOfRange` for a month or day
    /// under 1, or a day outside `min` to `max`.
    pub fn from(year: i32, month: i32, day: i32, overflow: Overflow) error{OutOfRange}!PlainDate {
        if (month < 1 or day < 1 or year < min_year or year > max_year) return error.OutOfRange;
        return regulate(year, month, day, overflow);
    }

    /// Whether it is a day of the calendar within `min` to `max`.
    pub fn valid(d: PlainDate) bool {
        if (d.year < min_year or d.year > max_year) return false;
        if (d.month < 1 or d.month > 12 or d.day < 1 or d.day > monthLength(d.year, d.month)) return false;
        const n = civilToDays(d.year, d.month, d.day);
        return n >= min_days and n <= max_days;
    }

    /// Days since 1970-01-01 (negative before). For a date that isn't
    /// `valid`, its fields counted as if they were (clamped to `i32`).
    pub fn epochDays(d: PlainDate) i32 {
        const n = civilToDays(d.year, d.month, d.day);
        return @intCast(std.math.clamp(n, std.math.minInt(i32), std.math.maxInt(i32)));
    }

    /// The day `n` days after 1970-01-01; `error.OutOfRange` outside
    /// `min` to `max`.
    pub fn fromEpochDays(n: i32) error{OutOfRange}!PlainDate {
        if (n < min_days or n > max_days) return error.OutOfRange;
        return daysToCivil(n);
    }

    /// Its day of the week.
    pub fn weekday(d: PlainDate) Weekday {
        // 1970-01-01 was a Thursday.
        return @fromBackingInt(@intCast(@mod(civilToDays(d.year, d.month, d.day) + 3, 7)));
    }

    /// 1 for 1 January to 365 or 366 for 31 December.
    pub fn dayOfYear(date: PlainDate) u9 {
        const d = date.clamped();
        return @intCast(civilToDays(d.year, d.month, d.day) - civilToDays(d.year, 1, 1) + 1);
    }

    /// An ISO 8601 week: its year (which can differ from the date's)
    /// and number, 1 to 53.
    pub const Week = struct { year: i32, week: u6 };

    /// Its ISO 8601 week: weeks start on Monday, week 1 holds the
    /// year's first Thursday, so a day at the start or end of a year
    /// can be in the other year's week (2021-01-03: week 53 of 2020).
    pub fn weekOfYear(date: PlainDate) Week {
        const d = date.clamped();
        const n = civilToDays(d.year, d.month, d.day);
        // The week's Thursday decides its year.
        const thursday = n - @backingInt(d.weekday()) + 3;
        const t = daysToCivil(thursday);
        const doy = thursday - civilToDays(t.year, 1, 1);
        return .{ .year = t.year, .week = @intCast(@divFloor(doy, 7) + 1) };
    }

    /// The days in its month, 28 to 31.
    pub fn daysInMonth(d: PlainDate) u5 {
        return monthLength(d.year, d.month);
    }

    /// Whether its year has 29 February.
    pub fn inLeapYear(d: PlainDate) bool {
        return leap(d.year);
    }

    /// `by` later (earlier when negative): years and months first, the
    /// day cut to the month (`.constrain`) or `error.OutOfRange`
    /// (`.reject`), then weeks and days, then hours and smaller as
    /// whole days, cut toward zero (PT23H adds nothing). Only the
    /// result must be in range. `error.MixedSigns` when `by` has
    /// positive and negative fields.
    pub fn add(d: PlainDate, by: Duration, overflow: Overflow) error{ OutOfRange, MixedSigns }!PlainDate {
        _ = try by.sign();
        const time_days = @divTrunc(timeNanoseconds(by), ns_per_day);
        return addParts(d, by, time_days, overflow);
    }

    /// The time from `d` to `other` (negative when `other` is earlier),
    /// in units no larger than `largest`: whole years, then months,
    /// while the date stepped to doesn't pass `other`, then days; or
    /// weeks and days; or days (also for hours and smaller).
    /// `d.add(d.until(other, u), .constrain)` is `other`.
    pub fn until(date: PlainDate, other_date: PlainDate, largest: Unit) Duration {
        const d = date.clamped();
        const other = other_date.clamped();
        const a = civilToDays(d.year, d.month, d.day);
        const b = civilToDays(other.year, other.month, other.day);
        switch (largest) {
            .year, .month => {
                const sign: i64 = switch (d.compare(other)) {
                    .lt => 1,
                    .gt => -1,
                    .eq => return .{},
                };
                // Temporal steps a month at a time while the date
                // stepped to (its day not cut) doesn't pass `other`. The
                // month count that lands in `other`'s month is the most
                // that can; one less when the day passes it.
                var k: i64 = (@as(i64, other.year) * 12 + other.month) - (@as(i64, d.year) * 12 + d.month);
                const y, const m = stepMonths(d.year, d.month, k);
                if (k != 0 and sign * @as(i64, cmpYmd(y, m, d.day, other)) > 0) k -= sign;
                const y2, const m2 = stepMonths(d.year, d.month, k);
                const at = civilToDays(y2, m2, @min(d.day, monthLength(y2, m2)));
                const days: i32 = @intCast(b - at);
                if (largest == .year) return .{ .years = @intCast(@divTrunc(k, 12)), .months = @intCast(@rem(k, 12)), .days = days };
                return .{ .months = @intCast(k), .days = days };
            },
            .week => return .{ .weeks = @intCast(@divTrunc(b - a, 7)), .days = @intCast(@rem(b - a, 7)) },
            else => return .{ .days = @intCast(b - a) },
        }
    }

    /// `until` negated: the time from `other` back to `d`, counted
    /// from `d` (as Temporal's `since`, not `other.until(d)`, which can
    /// differ by month ends).
    pub fn since(d: PlainDate, other: PlainDate, largest: Unit) Duration {
        return d.until(other, largest).negated();
    }

    /// The calendar days from `a` to `b`, negative when `b` is earlier.
    pub fn daysBetween(a: PlainDate, b: PlainDate) i32 {
        return @intCast(std.math.clamp(civilToDays(b.year, b.month, b.day) - civilToDays(a.year, a.month, a.day), std.math.minInt(i32), std.math.maxInt(i32)));
    }

    /// Which comes first.
    pub fn compare(a: PlainDate, b: PlainDate) std.math.Order {
        return switch (cmpYmd(a.year, a.month, a.day, b)) {
            -1 => .lt,
            0 => .eq,
            else => .gt,
        };
    }

    /// The first day of its week, weeks starting on `first`; `min` if
    /// that is before it.
    pub fn startOfWeek(date: PlainDate, first: Weekday) PlainDate {
        const d = date.clamped();
        const back = @mod(@as(i64, @backingInt(d.weekday())) - @backingInt(first), 7);
        return daysToCivil(@max(min_days, civilToDays(d.year, d.month, d.day) - back));
    }

    /// The last day of its week, weeks starting on `first`; `max` if
    /// that is after it.
    pub fn endOfWeek(date: PlainDate, first: Weekday) PlainDate {
        const d = date.clamped();
        const back = @mod(@as(i64, @backingInt(d.weekday())) - @backingInt(first), 7);
        return daysToCivil(@min(max_days, civilToDays(d.year, d.month, d.day) - back + 6));
    }

    /// The first of its month; `min` in `min`'s month.
    pub fn startOfMonth(date: PlainDate) PlainDate {
        const d = date.clamped();
        return daysToCivil(@max(min_days, civilToDays(d.year, d.month, 1)));
    }

    /// The last of its month; `max` in `max`'s month.
    pub fn endOfMonth(date: PlainDate) PlainDate {
        const d = date.clamped();
        return daysToCivil(@min(max_days, civilToDays(d.year, d.month, d.daysInMonth())));
    }

    /// The nearest day that is one: month to 1..12, day to its month,
    /// then into `min`..`max`. A `valid` date is itself.
    pub fn clamped(d: PlainDate) PlainDate {
        const y = std.math.clamp(d.year, min_year, max_year);
        const m: u4 = std.math.clamp(d.month, 1, 12);
        const day: u5 = std.math.clamp(d.day, 1, monthLength(y, m));
        return daysToCivil(std.math.clamp(civilToDays(y, m, day), min_days, max_days));
    }

    /// ISO 8601: `YYYY-MM-DD`, years outside 0 to 9999 with a sign and
    /// six digits (`-000001-12-31`, `+010000-01-01`). For `{f}`.
    pub fn format(d: PlainDate, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (d.year >= 0 and d.year <= 9999) {
            try w.print("{d:0>4}", .{@as(u32, @intCast(d.year))});
        } else {
            try w.print("{c}{d:0>6}", .{ @as(u8, if (d.year < 0) '-' else '+'), @abs(d.year) });
        }
        try w.print("-{d:0>2}-{d:0>2}", .{ d.month, d.day });
    }
};

/// A time of day, 24 hours, to the nanosecond; no time zone.
///
/// As `PlainDate`, no method panics on fields past their range (hour
/// 31, a nanosecond field over 999,999,999); what they give is
/// unspecified.
pub const PlainTime = struct {
    /// 0 to 23.
    hour: u5 = 0,
    /// 0 to 59.
    minute: u6 = 0,
    /// 0 to 59 (no leap seconds).
    second: u6 = 0,
    /// 0 to 999,999,999.
    nanosecond: u30 = 0,

    /// Which comes first in a day.
    pub fn compare(a: PlainTime, b: PlainTime) std.math.Order {
        return std.math.order(a.ofDay(), b.ofDay());
    }

    /// `by`'s hours and smaller later, round the clock: the time and
    /// the days it went past midnight (negative going back). Years to
    /// days are ignored. `error.MixedSigns` when `by` has positive and
    /// negative fields.
    pub fn add(t: PlainTime, by: Duration) error{MixedSigns}!struct { time: PlainTime, days: i64 } {
        _ = try by.sign();
        const total = @as(i128, t.ofDay()) + timeNanoseconds(by);
        return .{ .time = fromNanoseconds(@intCast(@mod(total, ns_per_day))), .days = @intCast(@divFloor(total, ns_per_day)) };
    }

    /// ISO 8601: `HH:MM:SS`, and a fraction of a second when there is
    /// one, its trailing zeros cut (`09:30:00.5`). For `{f}`.
    pub fn format(t: PlainTime, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ t.hour, t.minute, t.second });
        if (t.nanosecond == 0) return;
        // Ten digits: a u30 past 999,999,999 is written whole.
        var buf: [10]u8 = undefined;
        const digits = std.fmt.bufPrint(&buf, "{d:0>9}", .{t.nanosecond}) catch unreachable; // a u30 has 10 digits at most
        try w.print(".{s}", .{std.mem.trimEnd(u8, digits, "0")});
    }

    /// Nanoseconds since midnight.
    fn ofDay(t: PlainTime) i64 {
        return @as(i64, t.hour) * ns_per_hour + @as(i64, t.minute) * ns_per_minute + @as(i64, t.second) * ns_per_second + t.nanosecond;
    }

    /// The time `n` nanoseconds after midnight, `n` within a day.
    fn fromNanoseconds(n: i64) PlainTime {
        return .{
            .hour = @intCast(@divFloor(n, ns_per_hour)),
            .minute = @intCast(@mod(@divFloor(n, ns_per_minute), 60)),
            .second = @intCast(@mod(@divFloor(n, ns_per_second), 60)),
            .nanosecond = @intCast(@mod(n, ns_per_second)),
        };
    }
};

/// A date and a time of day, with no time zone.
pub const PlainDateTime = struct {
    date: PlainDate,
    time: PlainTime = .{},

    /// Which comes first.
    pub fn compare(a: PlainDateTime, b: PlainDateTime) std.math.Order {
        const o = a.date.compare(b.date);
        return if (o != .eq) o else a.time.compare(b.time);
    }

    /// `by` later: its hours and smaller on the time first, the days
    /// that carries over then added to the date with the rest, as
    /// `PlainDate.add`. `error.OutOfRange` when the date leaves
    /// `PlainDate`'s range, `error.MixedSigns` as `PlainDate.add`.
    pub fn add(dt: PlainDateTime, by: Duration, overflow: Overflow) error{ OutOfRange, MixedSigns }!PlainDateTime {
        const t = try dt.time.add(by);
        return .{ .date = try addParts(dt.date, by, t.days, overflow), .time = t.time };
    }

    /// The time from `dt` to `other`, in units no larger than
    /// `largest`: the dates' difference as `PlainDate.until` (a day
    /// borrowed when the times go the other way), then hours, minutes,
    /// seconds and nanoseconds; with `largest` an hour or smaller the
    /// days are counted in it too. Nanoseconds past `maxInt(i64)` either
    /// way (`largest` `.nanosecond` over 292 years) go to seconds.
    /// `dt.add(dt.until(other, u), .constrain)` is `other`.
    pub fn until(dt: PlainDateTime, other: PlainDateTime, largest: Unit) Duration {
        // Temporal's DifferenceISODateTime.
        var time: i128 = other.time.ofDay() - dt.time.ofDay();
        const time_sign = std.math.sign(time);
        const from = dt.date.clamped();
        const to = other.date.clamped();
        const date_sign: i128 = switch (to.compare(from)) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        };
        var end = civilToDays(to.year, to.month, to.day);
        if (time_sign != 0 and time_sign == -date_sign) {
            end -= @intCast(date_sign);
            time += date_sign * ns_per_day;
        }
        const date_largest: Unit = if (@backingInt(largest) > @backingInt(Unit.day)) .day else largest;
        var out = from.until(daysToCivil(end), date_largest);
        if (@backingInt(largest) > @backingInt(Unit.day)) {
            time += @as(i128, out.days) * ns_per_day;
            out.days = 0;
        }
        spread(&out, time, largest);
        return out;
    }

    /// `until` negated, as `PlainDate.since`.
    pub fn since(dt: PlainDateTime, other: PlainDateTime, largest: Unit) Duration {
        return dt.until(other, largest).negated();
    }

    /// ISO 8601: the date, `T`, the time (`2026-12-09T09:30:00`). For
    /// `{f}`.
    pub fn format(dt: PlainDateTime, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{f}T{f}", .{ dt.date, dt.time });
    }
};

/// An amount of calendar time, each unit on its own (P1M is a month,
/// however long; nothing is balanced into larger units). Its fields
/// share one sign; one with mixed signs is refused where it's used
/// (`error.MixedSigns`).
pub const Duration = struct {
    years: i32 = 0,
    months: i32 = 0,
    weeks: i32 = 0,
    days: i32 = 0,
    hours: i64 = 0,
    minutes: i64 = 0,
    seconds: i64 = 0,
    nanoseconds: i64 = 0,

    /// 1 when any field is positive, -1 when any is negative, 0 when
    /// all are zero; `error.MixedSigns` for both.
    pub fn sign(d: Duration) error{MixedSigns}!i2 {
        var pos = false;
        var neg = false;
        inline for (@typeInfo(Duration).@"struct".field_names) |name| {
            pos = pos or @field(d, name) > 0;
            neg = neg or @field(d, name) < 0;
        }
        if (pos and neg) return error.MixedSigns;
        return if (pos) 1 else if (neg) -1 else 0;
    }

    /// ISO 8601: `P1Y2M3W4DT5H6M7.5S`, `-P1D`, `PT0S` when zero; units
    /// that are zero left out, nanoseconds written as seconds' fraction
    /// (its trailing zeros cut), so `.{ .nanoseconds = 3_500_000_000 }`
    /// is `PT3.5S`. For `{f}`; read back by `iso.parseDuration`.
    /// Mixed signs write each field with its own sign (`P1DT-1H`),
    /// seconds and nanoseconds as their sum (`PT-1.5S`): text
    /// `parseDuration` refuses unless every sign written agrees.
    /// Seconds and nanoseconds summing past an `i64` of seconds are
    /// written but read back `error.OutOfRange`.
    pub fn format(d: Duration, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const sign_ = d.sign() catch null;
        if ((sign_ orelse 0) < 0) try w.writeByte('-');
        try w.writeByte('P');
        const date = [_]struct { i32, u8 }{ .{ d.years, 'Y' }, .{ d.months, 'M' }, .{ d.weeks, 'W' }, .{ d.days, 'D' } };
        var dated = false;
        for (date) |f| if (f[0] != 0) {
            try writeField(w, sign_, f[0], f[1]);
            dated = true;
        };
        // Seconds and nanoseconds together: nanoseconds needn't be
        // under a second.
        const total = @as(i128, d.seconds) * ns_per_second + d.nanoseconds;
        const ns = @abs(total);
        const second: u128 = ns_per_second;
        if (d.hours == 0 and d.minutes == 0 and ns == 0 and dated) return;
        try w.writeByte('T');
        if (d.hours != 0) try writeField(w, sign_, d.hours, 'H');
        if (d.minutes != 0) try writeField(w, sign_, d.minutes, 'M');
        if (ns == 0 and (d.hours != 0 or d.minutes != 0)) return;
        if (sign_ == null and total < 0) try w.writeByte('-');
        try w.print("{d}", .{ns / second});
        if (ns % second != 0) {
            var buf: [9]u8 = undefined;
            const digits = std.fmt.bufPrint(&buf, "{d:0>9}", .{ns % second}) catch unreachable; // under 10^9: 9 digits
            try w.print(".{s}", .{std.mem.trimEnd(u8, digits, "0")});
        }
        try w.writeByte('S');
    }

    /// One field: its size after a sign written in front (`sign_` known),
    /// else with its own sign.
    fn writeField(w: *std.Io.Writer, sign_: ?i2, value: anytype, unit: u8) std.Io.Writer.Error!void {
        if (sign_ == null) try w.print("{d}{c}", .{ value, unit }) else try w.print("{d}{c}", .{ @abs(value), unit });
    }

    /// Every field negated (a field at its type's minimum becomes its
    /// maximum).
    pub fn negated(d: Duration) Duration {
        var out = d;
        inline for (@typeInfo(Duration).@"struct".field_names) |name| @field(out, name) = 0 -| @field(d, name);
        return out;
    }
};

/// Whether `year` has 29 February.
pub fn leap(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

/// The days in `month` (1 to 12) of `year`.
pub fn monthLength(year: i64, month: u4) u5 {
    return switch (month) {
        2 => if (leap(year)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// Days since 1970-01-01, Hinnant's `days_from_civil`, in `i64` so any
/// `i32` year fits; floor division keeps it right before year 0.
pub fn civilToDays(year: i64, month: u4, day: u5) i64 {
    const m: i64 = month;
    const y = year - @intFromBool(m <= 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + @as(i64, day) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// The day `n` days after 1970-01-01, Hinnant's `civil_from_days`; `n`
/// within the range, or a week either side (ISO weeks at its ends).
pub fn daysToCivil(n: i64) PlainDate {
    const z = n + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    const year = yoe + era * 400 + @intFromBool(month <= 2);
    return .{ .year = @intCast(year), .month = @intCast(month), .day = @intCast(day) };
}

/// `year`-`month` stepped `k` months.
fn stepMonths(year: i64, month: u4, k: i64) struct { i64, u4 } {
    const m = year * 12 + (month - 1) + k;
    return .{ @divFloor(m, 12), @intCast(@mod(m, 12) + 1) };
}

/// -1, 0 or 1 as `y`-`m`-`d` (its day not cut to the month) is before,
/// on or after `b`.
fn cmpYmd(y: i64, m: u4, d: u5, b: PlainDate) i2 {
    const o = std.math.order(y, b.year).differ() orelse std.math.order(m, b.month).differ() orelse std.math.order(d, b.day);
    return switch (o) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

/// A date from fields in range for their kind: the month cut to 12 and
/// the day to the month with `.constrain`, refused with `.reject`; the
/// result checked against the range.
fn regulate(year: i64, month: i64, day: i64, overflow: Overflow) error{OutOfRange}!PlainDate {
    if (overflow == .reject and month > 12) return error.OutOfRange;
    const m: u4 = @intCast(@min(month, 12));
    const len = monthLength(year, m);
    if (overflow == .reject and day > len) return error.OutOfRange;
    const n = civilToDays(year, m, @intCast(@min(day, len)));
    if (n < min_days or n > max_days) return error.OutOfRange;
    return daysToCivil(n);
}

/// `by`'s hours and smaller in nanoseconds (no `i64` field overflows
/// an `i128` sum).
pub fn timeNanoseconds(by: Duration) i128 {
    return @as(i128, by.hours) * ns_per_hour + @as(i128, by.minutes) * ns_per_minute + @as(i128, by.seconds) * ns_per_second + by.nanoseconds;
}

/// Temporal's AddISODate: `by`'s years and months (the day regulated),
/// then its weeks, days and `extra_days`; only the result checked.
fn addParts(date: PlainDate, by: Duration, extra_days: i128, overflow: Overflow) error{OutOfRange}!PlainDate {
    const d = date.clamped();
    const y, const m = stepMonths(d.year, d.month, @as(i64, by.years) * 12 + by.months);
    const len = monthLength(y, m);
    if (overflow == .reject and d.day > len) return error.OutOfRange;
    const n = @as(i128, civilToDays(y, m, @min(d.day, len))) + @as(i128, by.weeks) * 7 + by.days + extra_days;
    if (n < min_days or n > max_days) return error.OutOfRange;
    return daysToCivil(@intCast(n));
}

/// `ns` spread over hours, minutes, seconds and nanoseconds from
/// `largest` down (hours for a day or larger), all of one sign.
pub fn spread(out: *Duration, ns: i128, largest: Unit) void {
    var rest = ns;
    if (@backingInt(largest) <= @backingInt(Unit.hour)) {
        out.hours = @intCast(@divTrunc(rest, ns_per_hour));
        rest = @rem(rest, ns_per_hour);
    }
    if (@backingInt(largest) <= @backingInt(Unit.minute)) {
        out.minutes = @intCast(@divTrunc(rest, ns_per_minute));
        rest = @rem(rest, ns_per_minute);
    }
    // Nanoseconds alone hold 292 years; past that, whole seconds. By
    // magnitude: -2^63 too, so every result negates (`since`).
    if (largest != .nanosecond or @abs(rest) > std.math.maxInt(i64)) {
        out.seconds = @intCast(@divTrunc(rest, ns_per_second));
        rest = @rem(rest, ns_per_second);
    }
    out.nanoseconds = @intCast(rest);
}

const testing = std.testing;

fn ymd(y: i32, m: u4, d: u5) PlainDate {
    return .{ .year = y, .month = m, .day = d };
}

test "#579: epoch days: 1970-01-01 is 0, and the range is 100,000,000 days either side and one more" {
    try testing.expectEqual(0, ymd(1970, 1, 1).epochDays());
    try testing.expectEqual(11017, ymd(2000, 3, 1).epochDays());
    try testing.expectEqual(-25508, ymd(1900, 3, 1).epochDays());
    try testing.expectEqual(-100_000_001, PlainDate.min.epochDays());
    try testing.expectEqual(100_000_000, PlainDate.max.epochDays());
}

test "#579: every day from 1970 to 9999 counts as std.time.epoch counts it" {
    const epoch = std.time.epoch;
    var n: i32 = 0;
    var y: u16 = 1970;
    while (y <= 9999) : (y += 1) {
        // std's EpochDay loops from 1970 on every call (0.65 s in Debug
        // for every year): 1 January of every 16th year and the last.
        if (y % 16 == 2 or y == 9999) {
            const yd = (epoch.EpochDay{ .day = @intCast(n) }).calculateYearDay();
            const md = yd.calculateMonthDay();
            try testing.expectEqual(y, yd.year);
            try testing.expectEqual(.jan, md.month);
            try testing.expectEqual(0, md.day_index);
        }
        try testing.expectEqual(n, (try PlainDate.from(y, 1, 1, .reject)).epochDays());
        for (1..13) |m| {
            const days = epoch.getDaysInMonth(y, @fromBackingInt(@intCast(m)));
            for (1..@as(usize, days) + 1) |d| {
                const want = ymd(y, @intCast(m), @intCast(d));
                try testing.expectEqual(n, want.epochDays());
                try testing.expectEqual(want, try PlainDate.fromEpochDays(n));
                n += 1;
            }
        }
    }
}

test "#579: epoch days round trip over the whole range, both ends; a day past either end is out of range" {
    const lo = PlainDate.min.epochDays();
    const hi = PlainDate.max.epochDays();
    var n = lo;
    while (n <= hi) : (n += 997) try testing.expectEqual(n, (try PlainDate.fromEpochDays(n)).epochDays());
    for (0..1000) |k| {
        const a = lo + @as(i32, @intCast(k));
        const b = hi - @as(i32, @intCast(k));
        try testing.expectEqual(a, (try PlainDate.fromEpochDays(a)).epochDays());
        try testing.expectEqual(b, (try PlainDate.fromEpochDays(b)).epochDays());
        try testing.expect((try PlainDate.fromEpochDays(a)).valid());
    }
    try testing.expectEqual(PlainDate.min, try PlainDate.fromEpochDays(lo));
    try testing.expectEqual(PlainDate.max, try PlainDate.fromEpochDays(hi));
    for ([_]i32{ lo - 1, hi + 1, std.math.minInt(i32), std.math.maxInt(i32) }) |bad| {
        try testing.expectError(error.OutOfRange, PlainDate.fromEpochDays(bad));
    }
}

test "#579: from constrains or rejects a month or day past the end, and refuses what's under 1 or out of range" {
    try testing.expectEqual(ymd(2026, 12, 5), try PlainDate.from(2026, 13, 5, .constrain));
    try testing.expectEqual(ymd(2026, 4, 30), try PlainDate.from(2026, 4, 31, .constrain));
    try testing.expectEqual(ymd(1900, 2, 28), try PlainDate.from(1900, 2, 29, .constrain));
    try testing.expectEqual(ymd(2000, 2, 29), try PlainDate.from(2000, 2, 29, .reject));
    try testing.expectError(error.OutOfRange, PlainDate.from(2026, 13, 5, .reject));
    try testing.expectError(error.OutOfRange, PlainDate.from(2026, 4, 31, .reject));
    try testing.expectError(error.OutOfRange, PlainDate.from(1900, 2, 29, .reject));
    for ([_]Overflow{ .constrain, .reject }) |o| {
        try testing.expectError(error.OutOfRange, PlainDate.from(2026, 0, 1, o));
        try testing.expectError(error.OutOfRange, PlainDate.from(2026, -1, 1, o));
        try testing.expectError(error.OutOfRange, PlainDate.from(2026, 1, 0, o));
        try testing.expectError(error.OutOfRange, PlainDate.from(2026, 1, std.math.minInt(i32), o));
        try testing.expectError(error.OutOfRange, PlainDate.from(std.math.maxInt(i32), 1, 1, o));
        try testing.expectError(error.OutOfRange, PlainDate.from(std.math.minInt(i32), 1, 1, o));
        try testing.expectError(error.OutOfRange, PlainDate.from(-271821, 4, 18, o));
        try testing.expectError(error.OutOfRange, PlainDate.from(275760, 9, 14, o));
        try testing.expectEqual(PlainDate.min, try PlainDate.from(-271821, 4, 19, o));
        try testing.expectEqual(PlainDate.max, try PlainDate.from(275760, 9, 13, o));
    }
    // Huge months and days constrain, never overflow.
    try testing.expectEqual(ymd(2026, 12, 31), try PlainDate.from(2026, std.math.maxInt(i32), std.math.maxInt(i32), .constrain));
    try testing.expect(!ymd(1900, 2, 29).valid());
    try testing.expect(ymd(2000, 2, 29).valid());
    try testing.expect(ymd(2024, 2, 29).valid());
    try testing.expect(!ymd(2026, 4, 31).valid());
    try testing.expect(ymd(0, 1, 1).valid());
    try testing.expect(!ymd(2026, 13, 1).valid());
    try testing.expect(!ymd(2026, 0, 1).valid());
    try testing.expect(!ymd(2026, 1, 0).valid());
    try testing.expect(!ymd(-271821, 4, 18).valid());
    try testing.expect(!ymd(275760, 9, 14).valid());
    try testing.expect(!ymd(std.math.maxInt(i32), 1, 1).valid());
}

test "#579: weekdays and leap years, before year 1 too" {
    try testing.expectEqual(.wednesday, ymd(2026, 12, 9).weekday());
    try testing.expectEqual(.monday, ymd(1, 1, 1).weekday());
    try testing.expectEqual(.thursday, ymd(1970, 1, 1).weekday());
    try testing.expectEqual(.monday, PlainDate.min.weekday());
    try testing.expectEqual(.saturday, PlainDate.max.weekday());
    try testing.expect(ymd(0, 1, 1).inLeapYear());
    try testing.expect(ymd(-4, 6, 1).inLeapYear());
    try testing.expect(!ymd(-100, 6, 1).inLeapYear());
    try testing.expect(ymd(-400, 6, 1).inLeapYear());
    try testing.expect(!ymd(-1, 6, 1).inLeapYear());
    try testing.expect(ymd(2000, 1, 1).inLeapYear());
    try testing.expect(!ymd(1900, 1, 1).inLeapYear());
    try testing.expectEqual(29, ymd(-4, 2, 1).daysInMonth());
    try testing.expectEqual(28, ymd(-100, 2, 1).daysInMonth());
}

test "#579: day of the year, month lengths, and the start and end of weeks and months, clamped at the range's ends" {
    try testing.expectEqual(1, ymd(2026, 1, 1).dayOfYear());
    try testing.expectEqual(365, ymd(2026, 12, 31).dayOfYear());
    try testing.expectEqual(366, ymd(2024, 12, 31).dayOfYear());
    try testing.expectEqual(60, ymd(2024, 2, 29).dayOfYear());
    try testing.expectEqual(31, ymd(2026, 12, 1).daysInMonth());
    try testing.expectEqual(30, ymd(2026, 4, 1).daysInMonth());
    try testing.expectEqual(29, ymd(2024, 2, 1).daysInMonth());
    try testing.expectEqual(28, ymd(2026, 2, 1).daysInMonth());
    // 2026-12-09 is a Wednesday.
    const d = ymd(2026, 12, 9);
    try testing.expectEqual(ymd(2026, 12, 7), d.startOfWeek(.monday));
    try testing.expectEqual(ymd(2026, 12, 13), d.endOfWeek(.monday));
    try testing.expectEqual(ymd(2026, 12, 6), d.startOfWeek(.sunday));
    try testing.expectEqual(ymd(2026, 12, 12), d.endOfWeek(.sunday));
    try testing.expectEqual(d, d.startOfWeek(.wednesday));
    try testing.expectEqual(ymd(2026, 12, 9), d.endOfWeek(.thursday));
    try testing.expectEqual(ymd(2026, 12, 3), d.startOfWeek(.thursday));
    try testing.expectEqual(ymd(2026, 12, 1), d.startOfMonth());
    try testing.expectEqual(ymd(2026, 12, 31), d.endOfMonth());
    try testing.expectEqual(ymd(2024, 2, 29), ymd(2024, 2, 3).endOfMonth());
    try testing.expectEqual(PlainDate.min, PlainDate.min.startOfMonth());
    try testing.expectEqual(PlainDate.min, PlainDate.min.startOfWeek(.tuesday));
    try testing.expectEqual(PlainDate.max, PlainDate.max.endOfMonth());
    try testing.expectEqual(PlainDate.max, PlainDate.max.endOfWeek(.monday));
    try testing.expectEqual(ymd(-271821, 4, 30), PlainDate.min.endOfMonth());
    try testing.expectEqual(ymd(275760, 9, 1), PlainDate.max.startOfMonth());
}

test "#579: ISO weeks at the year's edges, and week 1 and the last week of every year from 1970 to 9999" {
    try testing.expectEqual(PlainDate.Week{ .year = 2020, .week = 53 }, ymd(2020, 12, 31).weekOfYear());
    try testing.expectEqual(PlainDate.Week{ .year = 2020, .week = 53 }, ymd(2021, 1, 3).weekOfYear());
    try testing.expectEqual(PlainDate.Week{ .year = 2021, .week = 1 }, ymd(2021, 1, 4).weekOfYear());
    try testing.expectEqual(PlainDate.Week{ .year = 2025, .week = 1 }, ymd(2024, 12, 30).weekOfYear());
    try testing.expectEqual(PlainDate.Week{ .year = 2026, .week = 50 }, ymd(2026, 12, 9).weekOfYear());
    // At the range's ends: the week of -271821-04-22 and of
    // +275760-09-11, their Thursdays (day 112 of a common year, day 255
    // of a leap one).
    try testing.expectEqual(PlainDate.Week{ .year = -271821, .week = 16 }, PlainDate.min.weekOfYear());
    try testing.expectEqual(PlainDate.Week{ .year = 275760, .week = 37 }, PlainDate.max.weekOfYear());
    var y: i32 = 1970;
    while (y <= 9999) : (y += 1) {
        try testing.expectEqual(PlainDate.Week{ .year = y, .week = 1 }, ymd(y, 1, 4).weekOfYear());
        const jan1 = ymd(y, 1, 1).weekday();
        const long = jan1 == .thursday or (ymd(y, 1, 1).inLeapYear() and jan1 == .wednesday);
        try testing.expectEqual(PlainDate.Week{ .year = y, .week = if (long) 53 else 52 }, ymd(y, 12, 28).weekOfYear());
    }
}

test "#579: compare and daysBetween" {
    try testing.expectEqual(.lt, ymd(2026, 12, 9).compare(ymd(2026, 12, 10)));
    try testing.expectEqual(.gt, ymd(2027, 1, 1).compare(ymd(2026, 12, 31)));
    try testing.expectEqual(.gt, ymd(2026, 2, 1).compare(ymd(2026, 1, 31)));
    try testing.expectEqual(.eq, ymd(2026, 12, 9).compare(ymd(2026, 12, 9)));
    try testing.expectEqual(.lt, ymd(-1, 12, 31).compare(ymd(0, 1, 1)));
    try testing.expectEqual(1, PlainDate.daysBetween(ymd(2026, 12, 31), ymd(2027, 1, 1)));
    try testing.expectEqual(-366, PlainDate.daysBetween(ymd(2025, 2, 28), ymd(2024, 2, 28)));
    try testing.expectEqual(200_000_001, PlainDate.daysBetween(PlainDate.min, PlainDate.max));
}

test "#579: 31 January and a month is the end of February with constrain, and out of range with reject" {
    const d = ymd(2027, 1, 31);
    try testing.expectEqual(ymd(2027, 2, 28), try d.add(.{ .months = 1 }, .constrain));
    try testing.expectError(error.OutOfRange, d.add(.{ .months = 1 }, .reject));
    try testing.expectEqual(ymd(2028, 2, 29), try d.add(.{ .months = 13 }, .constrain));
    try testing.expectEqual(ymd(2026, 12, 31), try d.add(.{ .months = -1 }, .constrain));
    try testing.expectEqual(ymd(2027, 12, 31), try ymd(2026, 12, 31).add(.{ .months = 12 }, .constrain));
    try testing.expectEqual(ymd(2025, 2, 28), try ymd(2024, 2, 29).add(.{ .years = 1 }, .constrain));
    try testing.expectError(error.OutOfRange, ymd(2024, 2, 29).add(.{ .years = 1 }, .reject));
    try testing.expectEqual(ymd(2028, 2, 29), try ymd(2024, 2, 29).add(.{ .years = 4 }, .reject));
    // Months first, then days: 31 January, P1M1D is 1 March.
    try testing.expectEqual(ymd(2027, 3, 1), try d.add(.{ .months = 1, .days = 1 }, .constrain));
}

test "#579: add weeks, days and whole days of hours; mixed signs refused; years and months up to the range's edges and past them" {
    const d = ymd(2026, 12, 9);
    try testing.expectEqual(ymd(2026, 12, 30), try d.add(.{ .weeks = 3 }, .reject));
    try testing.expectEqual(ymd(2027, 1, 1), try d.add(.{ .days = 23 }, .reject));
    try testing.expectEqual(ymd(2026, 11, 25), try d.add(.{ .weeks = -2 }, .reject));
    try testing.expectEqual(ymd(2026, 12, 10), try d.add(.{ .hours = 24 }, .reject));
    try testing.expectEqual(d, try d.add(.{ .hours = 23, .minutes = 59 }, .reject));
    try testing.expectEqual(d, try d.add(.{ .hours = -23 }, .reject));
    try testing.expectEqual(ymd(2026, 12, 8), try d.add(.{ .hours = -24 }, .reject));
    try testing.expectEqual(ymd(2026, 12, 11), try d.add(.{ .minutes = 2 * 24 * 60, .nanoseconds = 5 }, .reject));
    try testing.expectEqual(ymd(2026, 12, 10), try d.add(.{ .days = 0, .hours = 12, .minutes = 12 * 60 }, .reject));
    try testing.expectError(error.MixedSigns, d.add(.{ .months = 1, .days = -1 }, .constrain));
    try testing.expectError(error.MixedSigns, d.add(.{ .hours = 1, .nanoseconds = -1 }, .constrain));
    // Years and months onto the range's edges, and a month past them.
    try testing.expectEqual(ymd(275760, 9, 1), try ymd(275759, 9, 1).add(.{ .years = 1 }, .reject));
    try testing.expectError(error.OutOfRange, ymd(275760, 9, 1).add(.{ .months = 1 }, .reject));
    try testing.expectEqual(PlainDate.min, try ymd(-271821, 5, 19).add(.{ .months = -1 }, .reject));
    try testing.expectEqual(ymd(-271821, 4, 19), try ymd(-271820, 4, 19).add(.{ .years = -1 }, .reject));
    try testing.expectError(error.OutOfRange, ymd(-271821, 5, 18).add(.{ .months = -1 }, .reject));
    // Only the result is checked, but a year stepped out of range and
    // days bringing it back in take mixed signs, refused first.
    try testing.expectError(error.MixedSigns, ymd(275759, 9, 20).add(.{ .years = 1, .days = -10 }, .reject));
}

test "#579: add at the range's ends with any field at its limits gives a date or out of range, never a panic" {
    const fields = [_][]const u8{ "years", "months", "weeks", "days", "hours", "minutes", "seconds", "nanoseconds" };
    inline for (fields) |name| {
        const T = @FieldType(Duration, name);
        for ([_]PlainDate{ PlainDate.min, PlainDate.max, ymd(1970, 1, 1) }) |from_date| {
            for ([_]T{ std.math.minInt(T), std.math.maxInt(T), -1, 1 }) |v| {
                var by: Duration = .{};
                @field(by, name) = v;
                for ([_]Overflow{ .constrain, .reject }) |o| {
                    if (from_date.add(by, o)) |got| {
                        try testing.expect(got.valid());
                    } else |e| try testing.expectEqual(error.OutOfRange, e);
                }
            }
        }
    }
    try testing.expectEqual(ymd(275760, 9, 12), try PlainDate.max.add(.{ .days = -1 }, .reject));
    try testing.expectEqual(ymd(-271821, 4, 20), try PlainDate.min.add(.{ .days = 1 }, .reject));
    try testing.expectError(error.OutOfRange, PlainDate.max.add(.{ .days = 1 }, .reject));
    try testing.expectError(error.OutOfRange, PlainDate.min.add(.{ .days = -1 }, .reject));
}

test "#579: until counts as Temporal does, for each largest unit; since is until negated" {
    const P = struct {
        fn ex(a: PlainDate, b: PlainDate, u: Unit, want: Duration) !void {
            try testing.expectEqual(want, a.until(b, u));
            try testing.expectEqual(want.negated(), a.since(b, u));
        }
    };
    try P.ex(ymd(2020, 1, 31), ymd(2020, 2, 29), .month, .{ .days = 29 });
    try P.ex(ymd(2019, 1, 31), ymd(2019, 3, 1), .month, .{ .months = 1, .days = 1 });
    try P.ex(ymd(2024, 2, 29), ymd(2025, 2, 28), .year, .{ .months = 11, .days = 30 });
    try P.ex(ymd(2024, 2, 29), ymd(2028, 2, 29), .year, .{ .years = 4 });
    try P.ex(ymd(2020, 3, 31), ymd(2020, 2, 29), .month, .{ .months = -1 });
    try P.ex(ymd(2026, 12, 9), ymd(2028, 3, 1), .year, .{ .years = 1, .months = 2, .days = 21 });
    try P.ex(ymd(2026, 12, 9), ymd(2028, 3, 1), .month, .{ .months = 14, .days = 21 });
    try P.ex(ymd(2026, 12, 9), ymd(2027, 1, 1), .week, .{ .weeks = 3, .days = 2 });
    try P.ex(ymd(2027, 1, 1), ymd(2026, 12, 9), .week, .{ .weeks = -3, .days = -2 });
    try P.ex(ymd(2026, 12, 9), ymd(2027, 1, 1), .day, .{ .days = 23 });
    try P.ex(ymd(2026, 12, 9), ymd(2027, 1, 1), .hour, .{ .days = 23 });
    try P.ex(ymd(2028, 3, 1), ymd(2026, 12, 9), .year, .{ .years = -1, .months = -2, .days = -23 });
    try P.ex(PlainDate.min, PlainDate.max, .day, .{ .days = 200_000_001 });
    // The whole range: +275760-04-19 is 547,581 years on, 08-19 four
    // months more, then 25 days to 09-13.
    try P.ex(PlainDate.min, PlainDate.max, .year, .{ .years = 547_581, .months = 4, .days = 25 });
    try P.ex(PlainDate.min, PlainDate.max, .month, .{ .months = 547_581 * 12 + 4, .days = 25 });
    try testing.expectEqual(PlainDate.max, try PlainDate.min.add(PlainDate.min.until(PlainDate.max, .year), .reject));
    try testing.expectEqual(PlainDate.max, try PlainDate.min.add(PlainDate.min.until(PlainDate.max, .month), .reject));
    // since isn't other.until(d): from 31 March back to 29 February is
    // -P1M, from 29 February on to 31 March is P1M2D.
    try testing.expectEqual(Duration{ .months = 1, .days = 2 }, ymd(2020, 2, 29).until(ymd(2020, 3, 31), .month));
    try testing.expectEqual(Duration{ .months = 1 }, ymd(2020, 3, 31).since(ymd(2020, 2, 29), .month));
    for (std.enums.values(Unit)) |u| try P.ex(ymd(2026, 12, 9), ymd(2026, 12, 9), u, .{});
}

test "#579: until then add gives back the date, for each largest unit, over month ends and leap days" {
    const spans = [_][2]PlainDate{ .{ ymd(2023, 12, 1), ymd(2024, 3, 31) }, .{ ymd(2027, 1, 25), ymd(2027, 3, 5) } };
    for (spans) |span| {
        var i = span[0].epochDays();
        while (i <= span[1].epochDays()) : (i += 1) {
            const a = try PlainDate.fromEpochDays(i);
            var j = span[0].epochDays();
            while (j <= span[1].epochDays()) : (j += 1) {
                const b = try PlainDate.fromEpochDays(j);
                for ([_]Unit{ .year, .month, .week, .day }) |u| {
                    const by = a.until(b, u);
                    // Largest: one more month the same way (the day not
                    // cut) passes b (Temporal's ISODateSurpasses); fewer
                    // than 7 days left over weeks.
                    const sign: i64 = switch (a.compare(b)) {
                        .lt => 1,
                        .gt => -1,
                        .eq => 0,
                    };
                    if (sign != 0 and (u == .year or u == .month)) {
                        const y, const m = stepMonths(a.year, a.month, @as(i64, by.years) * 12 + by.months + sign);
                        try testing.expect(sign * @as(i64, cmpYmd(y, m, a.day, b)) > 0);
                    }
                    if (u == .week) try testing.expect(@abs(by.days) < 7);
                    const back = try a.add(by, .constrain);
                    if (!std.meta.eql(back, b)) {
                        std.debug.print("{f} until {f} ({t}) = {any}, added back {f}\n", .{ a, b, u, by, back });
                        return error.TestUnexpectedResult;
                    }
                }
            }
        }
    }
}

test "#579: format writes ISO 8601, six digits and a sign outside 0 to 9999" {
    const cases = [_]struct { PlainDate, []const u8 }{
        .{ ymd(2026, 12, 9), "2026-12-09" },
        .{ ymd(1, 1, 5), "0001-01-05" },
        .{ ymd(0, 1, 1), "0000-01-01" },
        .{ ymd(9999, 12, 31), "9999-12-31" },
        .{ ymd(-1, 12, 31), "-000001-12-31" },
        .{ ymd(10000, 1, 1), "+010000-01-01" },
        .{ PlainDate.min, "-271821-04-19" },
        .{ PlainDate.max, "+275760-09-13" },
    };
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("{f}", .{c[0]});
        try testing.expectEqualStrings(c[1], w.buffered());
    }
    var small: [4]u8 = undefined;
    var w: std.Io.Writer = .fixed(&small);
    try testing.expectError(error.WriteFailed, w.print("{f}", .{ymd(2026, 12, 9)}));
}

test "#579: PlainTime adds round the clock and says how many days it went past midnight" {
    const r1 = try (PlainTime{ .hour = 23, .minute = 30 }).add(.{ .hours = 1 });
    try testing.expectEqual(PlainTime{ .hour = 0, .minute = 30 }, r1.time);
    try testing.expectEqual(1, r1.days);
    const r2 = try (PlainTime{}).add(.{ .nanoseconds = -1 });
    try testing.expectEqual(PlainTime{ .hour = 23, .minute = 59, .second = 59, .nanosecond = 999_999_999 }, r2.time);
    try testing.expectEqual(-1, r2.days);
    const r3 = try (PlainTime{ .hour = 9 }).add(.{ .years = 5, .days = 3, .minutes = 90 });
    try testing.expectEqual(PlainTime{ .hour = 10, .minute = 30 }, r3.time);
    try testing.expectEqual(0, r3.days);
    const r4 = try (PlainTime{ .hour = 12 }).add(.{ .hours = -36 });
    try testing.expectEqual(PlainTime{ .hour = 0 }, r4.time);
    try testing.expectEqual(-1, r4.days);
    try testing.expectError(error.MixedSigns, (PlainTime{}).add(.{ .hours = 1, .seconds = -1 }));
    try testing.expectError(error.MixedSigns, (PlainTime{}).add(.{ .days = -1, .seconds = 1 }));
    const top = PlainTime{ .hour = 23, .minute = 59, .second = 59, .nanosecond = 999_999_999 };
    for ([_]i64{ std.math.minInt(i64), std.math.maxInt(i64) }) |v| {
        _ = try top.add(.{ .hours = v, .minutes = 0 });
        _ = try top.add(.{ .hours = v, .minutes = v, .seconds = v, .nanoseconds = v });
        _ = try (PlainTime{}).add(.{ .hours = v, .minutes = v, .seconds = v, .nanoseconds = v });
    }
    // 9,223,372,036,854,775,807 ns is 106,751 days, 23:47:16.854775807.
    const far = try (PlainTime{}).add(.{ .nanoseconds = std.math.maxInt(i64) });
    try testing.expectEqual(106_751, far.days);
    try testing.expectEqual(PlainTime{ .hour = 23, .minute = 47, .second = 16, .nanosecond = 854_775_807 }, far.time);
    try testing.expectEqual(.lt, (PlainTime{ .hour = 9, .minute = 30 }).compare(.{ .hour = 9, .minute = 30, .nanosecond = 1 }));
    try testing.expectEqual(.gt, (PlainTime{ .hour = 10 }).compare(.{ .hour = 9, .minute = 59 }));
    try testing.expectEqual(.eq, (PlainTime{ .hour = 10 }).compare(.{ .hour = 10 }));
    const fmts = [_]struct { PlainTime, []const u8 }{
        .{ .{ .hour = 9, .minute = 30 }, "09:30:00" },
        .{ .{ .hour = 9, .minute = 30, .nanosecond = 500_000_000 }, "09:30:00.5" },
        .{ .{ .hour = 23, .minute = 5, .second = 7, .nanosecond = 1 }, "23:05:07.000000001" },
        .{ top, "23:59:59.999999999" },
    };
    for (fmts) |c| {
        var buf: [32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("{f}", .{c[0]});
        try testing.expectEqualStrings(c[1], w.buffered());
    }
}

test "#579: PlainDateTime adds with the time's carry, until borrows a day, and add gives back what until counted" {
    const at = PlainDateTime{ .date = ymd(2026, 12, 31), .time = .{ .hour = 23, .minute = 30 } };
    try testing.expectEqual(PlainDateTime{ .date = ymd(2027, 1, 1), .time = .{ .minute = 30 } }, try at.add(.{ .hours = 1 }, .reject));
    try testing.expectEqual(PlainDateTime{ .date = ymd(2027, 2, 1), .time = .{ .minute = 30 } }, try at.add(.{ .months = 1, .hours = 1 }, .reject));
    try testing.expectEqual(PlainDateTime{ .date = ymd(2027, 2, 28), .time = .{ .hour = 23, .minute = 30 } }, try (PlainDateTime{ .date = ymd(2027, 1, 31), .time = at.time }).add(.{ .months = 1 }, .constrain));
    try testing.expectError(error.OutOfRange, (PlainDateTime{ .date = PlainDate.max, .time = at.time }).add(.{ .hours = 1 }, .reject));
    try testing.expectError(error.MixedSigns, at.add(.{ .days = 1, .hours = -1 }, .reject));

    const a = PlainDateTime{ .date = ymd(2026, 1, 1), .time = .{ .hour = 23 } };
    const b = PlainDateTime{ .date = ymd(2026, 1, 2), .time = .{ .hour = 1 } };
    try testing.expectEqual(Duration{ .hours = 2 }, a.until(b, .day));
    try testing.expectEqual(Duration{ .hours = 2 }, a.until(b, .year));
    try testing.expectEqual(Duration{ .hours = -2 }, b.until(a, .day));
    try testing.expectEqual(Duration{ .hours = -2 }, a.since(b, .day));
    try testing.expectEqual(Duration{ .minutes = 120 }, a.until(b, .minute));
    try testing.expectEqual(Duration{ .nanoseconds = 2 * ns_per_hour }, a.until(b, .nanosecond));
    const c = PlainDateTime{ .date = ymd(2026, 1, 3), .time = .{ .hour = 23 } };
    try testing.expectEqual(Duration{ .hours = 48 }, a.until(c, .hour));
    try testing.expectEqual(Duration{ .days = 2 }, a.until(c, .day));
    const d = PlainDateTime{ .date = ymd(2026, 3, 4), .time = .{ .hour = 1, .minute = 2, .second = 3, .nanosecond = 4 } };
    try testing.expectEqual(Duration{ .months = 2, .days = 2, .hours = 2, .minutes = 2, .seconds = 3, .nanoseconds = 4 }, a.until(d, .month));
    // Over 292 years, nanoseconds spill into seconds.
    const far = PlainDateTime.until(.{ .date = PlainDate.min }, .{ .date = PlainDate.max, .time = .{ .nanosecond = 7 } }, .nanosecond);
    try testing.expectEqual(Duration{ .seconds = 200_000_001 * 86400, .nanoseconds = 7 }, far);

    const times = [_]PlainTime{ .{}, .{ .hour = 1 }, .{ .hour = 12, .minute = 30, .nanosecond = 9 }, .{ .hour = 23, .minute = 59, .second = 59, .nanosecond = 999_999_999 } };
    const dates = [_]PlainDate{ ymd(2024, 1, 31), ymd(2024, 2, 29), ymd(2024, 3, 1), ymd(2025, 2, 28), ymd(2025, 3, 31) };
    for (dates) |d1| for (times) |t1| for (dates) |d2| for (times) |t2| {
        const x = PlainDateTime{ .date = d1, .time = t1 };
        const y = PlainDateTime{ .date = d2, .time = t2 };
        for (std.enums.values(Unit)) |u| {
            const by = x.until(y, u);
            const back = try x.add(by, .constrain);
            if (!std.meta.eql(back, y)) {
                std.debug.print("{f} until {f} ({t}) = {any}, added back {f}\n", .{ x, y, u, by, back });
                return error.TestUnexpectedResult;
            }
        }
    };
    try testing.expectEqual(.lt, a.compare(b));
    try testing.expectEqual(.gt, b.compare(a));
    try testing.expectEqual(.lt, a.compare(.{ .date = a.date, .time = .{ .hour = 23, .nanosecond = 1 } }));
    var buf: [40]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{d});
    try testing.expectEqualStrings("2026-03-04T01:02:03.000000004", w.buffered());
}

test "review of #589: 2^63 ns either way goes to seconds, so since is until negated and gives back the later time" {
    const earlier = PlainDateTime{ .date = daysToCivil(0) };
    const later = PlainDateTime{ .date = daysToCivil(106751), .time = .{ .hour = 23, .minute = 47, .second = 16, .nanosecond = 854_775_808 } };
    try testing.expectEqual(Duration{ .seconds = -9_223_372_036, .nanoseconds = -854_775_808 }, later.until(earlier, .nanosecond));
    try testing.expectEqual(later, try earlier.add(later.since(earlier, .nanosecond), .constrain));
    try testing.expectEqual(earlier, try later.add(later.until(earlier, .nanosecond), .constrain));
    const times = [_]PlainTime{ .{}, .{ .hour = 13, .nanosecond = 5 }, later.time };
    const dates = [_]PlainDate{ daysToCivil(0), daysToCivil(106751), ymd(2024, 2, 29), PlainDate.min, PlainDate.max };
    for (dates) |d1| for (times) |t1| for (dates) |d2| for (times) |t2| {
        const x = PlainDateTime{ .date = d1, .time = t1 };
        const y = PlainDateTime{ .date = d2, .time = t2 };
        for (std.enums.values(Unit)) |u| try testing.expectEqual(x.until(y, u).negated(), x.since(y, u));
    };
}

test "#579: any field values, valid or not, never panic: dates with month 0 or 15, day 0 or 31 February, years at i32's ends" {
    const years = [_]i32{ std.math.minInt(i32), -271822, 0, 2026, 275761, std.math.maxInt(i32) };
    const months = [_]u4{ 0, 1, 2, 12, 15 };
    const days = [_]u5{ 0, 1, 29, 31 };
    var dates: [years.len * months.len * days.len]PlainDate = undefined;
    var n: usize = 0;
    for (years) |y| for (months) |m| for (days) |d| {
        dates[n] = .{ .year = y, .month = m, .day = d };
        n += 1;
    };
    const top = PlainTime{ .hour = 31, .minute = 63, .second = 63, .nanosecond = std.math.maxInt(u30) };
    var buf: [64]u8 = undefined;
    for (dates) |d| {
        _ = .{ d.valid(), d.epochDays(), d.weekday(), d.dayOfYear(), d.weekOfYear(), d.daysInMonth(), d.inLeapYear() };
        _ = .{ d.startOfMonth(), d.endOfMonth() };
        for (std.enums.values(Weekday)) |wd| _ = .{ d.startOfWeek(wd), d.endOfWeek(wd) };
        for ([_]Duration{ .{}, .{ .months = 1 }, .{ .years = -1, .days = -40 }, .{ .hours = std.math.maxInt(i64) } }) |by| {
            for ([_]Overflow{ .constrain, .reject }) |o| {
                _ = d.add(by, o) catch {};
                _ = (PlainDateTime{ .date = d, .time = top }).add(by, o) catch {};
            }
        }
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("{f} {f}", .{ d, PlainDateTime{ .date = d, .time = top } });
        for (dates) |e| {
            _ = .{ d.daysBetween(e), d.compare(e) };
            for (std.enums.values(Unit)) |u| {
                _ = .{ d.until(e, u), d.since(e, u) };
                _ = (PlainDateTime{ .date = d, .time = top }).until(.{ .date = e }, u);
            }
        }
    }
    _ = .{ top.compare(.{}), try top.add(.{ .nanoseconds = std.math.maxInt(i64) }) };
    // A nanosecond field past 999,999,999 is written in full, never cut.
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{PlainTime{ .hour = 31, .minute = 63, .nanosecond = 1_000_000_000 }});
    try testing.expectEqualStrings("31:63:00.1", w.buffered());
}

test "#579: a duration's sign, and negated" {
    try testing.expectEqual(0, try (Duration{}).sign());
    try testing.expectEqual(1, try (Duration{ .nanoseconds = 1 }).sign());
    try testing.expectEqual(-1, try (Duration{ .years = -1, .days = -3 }).sign());
    try testing.expectError(error.MixedSigns, (Duration{ .years = 1, .nanoseconds = -1 }).sign());
    try testing.expectEqual(Duration{ .years = -1, .hours = 2 }, (Duration{ .years = 1, .hours = -2 }).negated());
    try testing.expectEqual(std.math.maxInt(i32), (Duration{ .days = std.math.minInt(i32) }).negated().days);
}
