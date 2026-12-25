// SPDX-License-Identifier: MIT

//! Relative time: "5 minutes ago", "yesterday", "Yesterday at 14:05".
//!
//! Two problems, kept apart. `phrase` only words a signed count of a
//! unit ("in 2 hours", "yesterday"), as `Intl.RelativeTimeFormat` and
//! CLDR's `<relativeTime>` data do; it never picks the unit. `ago` and
//! `calendar` pick it, and pick days by the calendar, not by elapsed
//! time: a file saved at 23:50 and seen at 00:10 is "20 minutes ago"
//! and "Yesterday at 23:50", never "a day ago" (Moment) nor "in 23
//! hours" for tomorrow (Luxon).
//!
//! - `ago`, for an activity feed: "now" under a minute, then whole
//!   minutes, then hours (both rounded, never seconds), then calendar
//!   days ("yesterday", "3 days ago") up to 6, then the date ("3 Dec",
//!   "3 Dec 2024"). Ahead: "in 5 minutes", "in 3 hours", "tomorrow",
//!   then the date (Primer: no relative text for a future date past
//!   tomorrow).
//! - `calendar`, for a file list, changes at most once a day (date-fns'
//!   `formatRelative`, Nautilus): the time for today, "Yesterday at
//!   14:05", "Tomorrow at 09:00", the weekday within 6 days, "3 Dec"
//!   this year, "3 Dec 2024" older.
//!
//! Each returns `Relative.next`, the instant its text next changes,
//! days ending at the zone's local midnight (Temporal's start of day,
//! across DST changes): a list of labels asks one frame at the earliest
//! (`widgets.timeLabel`). The text is a function of the instants alone,
//! so it changes only at those boundaries: every change of a label's
//! text is an AT-SPI event.
//!
//! Words come from `Names.relative` (CLDR's English, or a locale's from
//! `zui.cldr`, #798: its plural forms picked by `zui.plural`). Nothing
//! allocates.
//!
//! ponytail: no seconds, no "about"/"almost" (CLDR has no data for
//! them), no narrow forms ("5m" reads as five metres); counts in Latin
//! digits, ungrouped.
//!
//! Spec: https://www.unicode.org/reports/tr35/tr35-dates.html#Calendar_Fields,
//! https://tc39.es/ecma402/#relativetimeformat-objects,
//! https://primer.style/product/components/relative-time/guidelines

const std = @import("std");
const calendar_mod = @import("calendar.zig");
const zone_mod = @import("zone.zig");
const fmt = @import("format.zig");
const plural = @import("../core/plural.zig");
const PlainDate = calendar_mod.PlainDate;
const PlainTime = calendar_mod.PlainTime;
const Grain = calendar_mod.Grain;
const Instant = zone_mod.Instant;
const Zone = zone_mod.Zone;
const ZonedDateTime = zone_mod.ZonedDateTime;
const Names = fmt.Names;
const Clock = fmt.Clock;

/// What `ago` and `calendar` give besides their text.
pub const Relative = struct {
    /// When the text next changes; null when it never does (a date in
    /// another year, or past the range).
    next: ?Instant,
};

/// The units a relative time is counted in.
pub const Unit = enum { second, minute, hour, day, week, month, year };

/// "5 minutes ago" (`long`) or "5 min. ago" (`short`).
pub const Width = enum { long, short };

/// A unit's counted forms; `{0}` is the count.
pub const Forms = struct {
    past_one: []const u8,
    past_other: []const u8,
    future_one: []const u8,
    future_other: []const u8,
    /// #798: the other plural categories a language has (null: `other`'s).
    past_zero: ?[]const u8 = null,
    past_two: ?[]const u8 = null,
    past_few: ?[]const u8 = null,
    past_many: ?[]const u8 = null,
    future_zero: ?[]const u8 = null,
    future_two: ?[]const u8 = null,
    future_few: ?[]const u8 = null,
    future_many: ?[]const u8 = null,

    /// The form for `category`, past or not.
    pub fn of(f: Forms, past: bool, category: plural.Category) []const u8 {
        if (past) return switch (category) {
            .one => f.past_one,
            .zero => f.past_zero orelse f.past_other,
            .two => f.past_two orelse f.past_other,
            .few => f.past_few orelse f.past_other,
            .many => f.past_many orelse f.past_other,
            .other => f.past_other,
        };
        return switch (category) {
            .one => f.future_one,
            .zero => f.future_zero orelse f.future_other,
            .two => f.future_two orelse f.future_other,
            .few => f.future_few orelse f.future_other,
            .many => f.future_many orelse f.future_other,
            .other => f.future_other,
        };
    }
};

/// #798: a count's plural category under `rules`; null: English's (one
/// for 1, else other).
pub fn categoryOf(rules: ?[]const plural.Rule, n: u64) plural.Category {
    const r = rules orelse return if (n == 1) .one else .other;
    return plural.select(r, .of(n));
}

/// A language's relative words (CLDR's `<field>` data), in
/// `Names.relative`.
pub const Words = struct {
    /// Per `Unit`, second first.
    long: [7]Forms,
    short: [7]Forms,
    /// Per `Unit`, the names of -1, 0 and +1 ("yesterday", "today",
    /// "tomorrow"); empty where the count is said.
    named_long: [7][3][]const u8,
    named_short: [7][3][]const u8,
    /// `calendar`'s days, standing alone at the start of a label.
    today: []const u8,
    yesterday: []const u8,
    tomorrow: []const u8,
    /// #798: the language's plural rules (`zui.plural`); null: English's.
    plural: ?[]const plural.Rule = null,
};

/// English (CLDR's en).
pub const english: Words = .{
    .long = .{
        .{ .past_one = "{0} second ago", .past_other = "{0} seconds ago", .future_one = "in {0} second", .future_other = "in {0} seconds" },
        .{ .past_one = "{0} minute ago", .past_other = "{0} minutes ago", .future_one = "in {0} minute", .future_other = "in {0} minutes" },
        .{ .past_one = "{0} hour ago", .past_other = "{0} hours ago", .future_one = "in {0} hour", .future_other = "in {0} hours" },
        .{ .past_one = "{0} day ago", .past_other = "{0} days ago", .future_one = "in {0} day", .future_other = "in {0} days" },
        .{ .past_one = "{0} week ago", .past_other = "{0} weeks ago", .future_one = "in {0} week", .future_other = "in {0} weeks" },
        .{ .past_one = "{0} month ago", .past_other = "{0} months ago", .future_one = "in {0} month", .future_other = "in {0} months" },
        .{ .past_one = "{0} year ago", .past_other = "{0} years ago", .future_one = "in {0} year", .future_other = "in {0} years" },
    },
    .short = .{
        .{ .past_one = "{0} sec. ago", .past_other = "{0} sec. ago", .future_one = "in {0} sec.", .future_other = "in {0} sec." },
        .{ .past_one = "{0} min. ago", .past_other = "{0} min. ago", .future_one = "in {0} min.", .future_other = "in {0} min." },
        .{ .past_one = "{0} hr. ago", .past_other = "{0} hr. ago", .future_one = "in {0} hr.", .future_other = "in {0} hr." },
        .{ .past_one = "{0} day ago", .past_other = "{0} days ago", .future_one = "in {0} day", .future_other = "in {0} days" },
        .{ .past_one = "{0} wk. ago", .past_other = "{0} wk. ago", .future_one = "in {0} wk.", .future_other = "in {0} wk." },
        .{ .past_one = "{0} mo. ago", .past_other = "{0} mo. ago", .future_one = "in {0} mo.", .future_other = "in {0} mo." },
        .{ .past_one = "{0} yr. ago", .past_other = "{0} yr. ago", .future_one = "in {0} yr.", .future_other = "in {0} yr." },
    },
    .named_long = .{
        .{ "", "now", "" },
        .{ "", "this minute", "" },
        .{ "", "this hour", "" },
        .{ "yesterday", "today", "tomorrow" },
        .{ "last week", "this week", "next week" },
        .{ "last month", "this month", "next month" },
        .{ "last year", "this year", "next year" },
    },
    .named_short = .{
        .{ "", "now", "" },
        .{ "", "this minute", "" },
        .{ "", "this hour", "" },
        .{ "yesterday", "today", "tomorrow" },
        .{ "last wk.", "this wk.", "next wk." },
        .{ "last mo.", "this mo.", "next mo." },
        .{ "last yr.", "this yr.", "next yr." },
    },
    .today = "Today",
    .yesterday = "Yesterday",
    .tomorrow = "Tomorrow",
};

/// How `ago` and `calendar` write.
pub const Options = struct {
    /// `ago`'s and `phrase`'s units: "5 minutes ago" or "5 min. ago".
    width: Width = .long,
    /// `calendar`: `minute` shows the time today ("14:05") and with
    /// yesterday and tomorrow ("Yesterday at 14:05"); `day` names the
    /// day alone ("Today", "Yesterday").
    grain: Grain = .minute,
    /// The app's clock; null: `names`'.
    clock: ?Clock = null,
    names: *const Names = &fmt.english,
};

/// What `ago` and `calendar` fail with: the writer's error, or a broken
/// pattern in the app's own `Names`.
pub const Error = fmt.Error;

/// `value` of `unit` as words: negative is past. -1, 0 and +1 by name
/// where the language has one ("yesterday", "now", "next week"), else
/// counted ("in 2 hours", "5 min. ago"). The unit is the caller's:
/// `ago` and `calendar` pick it.
pub fn phrase(w: *std.Io.Writer, value: i32, unit: Unit, width: Width, names: *const Names) std.Io.Writer.Error!void {
    const u = @backingInt(unit);
    const words = &names.relative;
    if (value >= -1 and value <= 1) {
        const named = (if (width == .long) words.named_long else words.named_short)[u][@intCast(value + 1)];
        if (named.len > 0) return w.writeAll(named);
    }
    const forms = (if (width == .long) words.long else words.short)[u];
    const n = @abs(value);
    const pattern = forms.of(value < 0, categoryOf(words.plural, n));
    // `{0}` is the count; a pattern without one is written as it is.
    const at = std.mem.indexOf(u8, pattern, "{0}") orelse return w.writeAll(pattern);
    try w.writeAll(pattern[0..at]);
    try w.print("{d}", .{n});
    try w.writeAll(pattern[at + 3 ..]);
}

/// When `at` was (or will be), seen at `now` in `zone`, for an activity
/// feed: "now", "5 minutes ago", "3 hours ago", "yesterday", "3 days
/// ago", then "3 Dec" ("3 Dec 2024" in another year); ahead "in 5
/// minutes", "in 3 hours", "tomorrow", then the date. Minutes and hours
/// are rounded ("1 minute" from 60 to 89 seconds); a day is counted by
/// the calendar once 23 and a half hours have passed.
pub fn ago(w: *std.Io.Writer, at: Instant, now: Instant, zone: *const Zone, opts: Options) Error!Relative {
    return ahead(now, try agoText(w, at, now, zone, opts));
}

fn agoText(w: *std.Io.Writer, at: Instant, now: Instant, zone: *const Zone, opts: Options) Error!Relative {
    const a = clamped(at);
    const s = clamped(now) - a;
    const abs: i96 = @intCast(@abs(s));
    const past = s > 0;
    const v = view(at, now, zone);
    const b = bucket(abs);
    if (b.unit == .second) {
        try phrase(w, 0, .second, opts.width, opts.names);
        return .{ .next = instant(a + min_ns) };
    }
    // Hours until 23.5 of them, or while the day is the same (a 25-hour
    // day, as clocks go back).
    if (b.unit == .minute or b.n < 24 or v.days == 0) {
        const n: i32 = @intCast(@min(b.n, std.math.maxInt(i32)));
        try phrase(w, if (past) -n else n, b.unit, opts.width, opts.names);
        if (!past) return .{ .next = instant(a - b.lo + 1) };
        var next = instant(a + b.hi);
        // Past 23.5 hours on the same day: days from its end.
        if (abs >= day_from) next = earlier(next, v.midnight());
        return .{ .next = next };
    }
    if (past and v.days <= 6) {
        try phrase(w, @intCast(-v.days), .day, opts.width, opts.names);
        return .{ .next = v.midnight() };
    }
    if (!past and v.days == -1) {
        try phrase(w, 1, .day, opts.width, opts.names);
        // Hours once 23.5 of them away, or today.
        return .{ .next = earlier(instant(a - day_from + 1), v.midnight()) };
    }
    var r = try dateLabel(w, v, opts);
    // Two dates on but 23.5 hours away (a 23-hour day between): hours.
    if (!past) r.next = earlier(r.next, instant(a - day_from + 1));
    return r;
}

/// `at` seen at `now` in `zone`, for a list of files: the time today
/// ("14:05"), "Yesterday at 14:05", "Tomorrow at 09:00", the weekday
/// within 6 days ("Tuesday"), "3 Dec" this year, "3 Dec 2024" in
/// another. Changes at most once a day.
pub fn calendar(w: *std.Io.Writer, at: Instant, now: Instant, zone: *const Zone, opts: Options) Error!Relative {
    return ahead(now, try calendarText(w, at, now, zone, opts));
}

fn calendarText(w: *std.Io.Writer, at: Instant, now: Instant, zone: *const Zone, opts: Options) Error!Relative {
    const v = view(at, now, zone);
    const words = &opts.names.relative;
    switch (v.days) {
        -1, 0, 1 => {
            const word = switch (v.days) {
                0 => words.today,
                1 => words.yesterday,
                else => words.tomorrow,
            };
            if (opts.grain == .day) {
                try w.writeAll(word);
            } else if (v.days == 0) {
                try fmt.format(w, v.at.time, .{ .time = .short, .clock = opts.clock, .names = opts.names });
            } else {
                // "{1} 'at' {0}": the day, then its time.
                try glue(w, opts.names.date_time_patterns[@backingInt(fmt.Style.long)], word, v.at.time, opts);
            }
            return .{ .next = v.midnight() };
        },
        2...6 => {
            try w.writeAll(opts.names.weekdays[@backingInt(v.at.date.weekday())]);
            // The weekday stays until it is a week back: then the date.
            return .{ .next = dayStart(v.zone, v.at.date.add(.{ .days = 7 }, .constrain) catch return .{ .next = null }) };
        },
        else => return dateLabel(w, v, opts),
    }
}

const s_ns: i96 = std.time.ns_per_s;
const min_ns: i96 = 60 * s_ns;
const h_ns: i96 = 60 * min_ns;
/// Where `ago` counts days: 23.5 hours, where hours would round to 24.
const day_from: i96 = 23 * h_ns + 30 * min_ns;

/// `at` and `now` on the wall clock.
const View = struct {
    zone: *const Zone,
    at: calendar_mod.PlainDateTime,
    today: PlainDate,
    /// Calendar days from `at`'s date to today: 1 is yesterday.
    days: i64,

    /// The start of tomorrow.
    fn midnight(v: View) ?Instant {
        return dayStart(v.zone, v.today.add(.{ .days = 1 }, .constrain) catch return null);
    }
};

fn view(at: Instant, now: Instant, zone: *const Zone) View {
    const here: ZonedDateTime = .{ .instant = .{ .ns = clamped(at) }, .zone = zone };
    const then: ZonedDateTime = .{ .instant = .{ .ns = clamped(now) }, .zone = zone };
    const local = here.local();
    const today = then.local().date;
    var days = @as(i64, today.epochDays()) - local.date.epochDays();
    // A zone whose date went back (Sitka's 1867 change, a hostile one)
    // can put a past instant on a later date: the same day, never
    // "tomorrow" for what has passed.
    if ((here.instant.ns <= then.instant.ns) != (days >= 0)) days = 0;
    return .{ .zone = zone, .at = local, .today = today, .days = days };
}

/// "3 Dec" in today's year, "3 Dec 2024" in another; it changes when
/// the year turns (or, ahead, when it is tomorrow).
fn dateLabel(w: *std.Io.Writer, v: View, opts: Options) Error!Relative {
    const date = v.at.date;
    try fmt.format(w, date, .{ .date = .medium, .omit_current_year = v.today, .names = opts.names });
    if (v.days > 0) {
        // Behind: the year is added on 1 January, then nothing changes.
        if (date.year != v.today.year) return .{ .next = null };
        return .{ .next = dayStart(v.zone, .{ .year = v.today.year +| 1, .month = 1, .day = 1 }) };
    }
    // Ahead: tomorrow the day before, the year dropped on 1 January.
    var next = dayStart(v.zone, date.add(.{ .days = -1 }, .constrain) catch return .{ .next = null });
    if (date.year > v.today.year) next = earlier(next, dayStart(v.zone, .{ .year = date.year, .month = 1, .day = 1 }));
    return .{ .next = next };
}

/// A pattern joining a day's word (`{1}`) and a time (`{0}`), with
/// quoted literals (`'at'`, `''` a quote), as CLDR's dateTimeFormat.
fn glue(w: *std.Io.Writer, pattern: []const u8, word: []const u8, t: PlainTime, opts: Options) Error!void {
    var i: usize = 0;
    var quoted = false;
    while (i < pattern.len) : (i += 1) {
        const c = pattern[i];
        if (c == '\'') {
            if (i + 1 < pattern.len and pattern[i + 1] == '\'') {
                try w.writeByte('\'');
                i += 1;
            } else quoted = !quoted;
        } else if (!quoted and c == '{' and i + 2 < pattern.len and pattern[i + 2] == '}' and (pattern[i + 1] == '0' or pattern[i + 1] == '1')) {
            if (pattern[i + 1] == '1') {
                try w.writeAll(word);
            } else {
                try fmt.format(w, t, .{ .time = .short, .clock = opts.clock, .names = opts.names });
            }
            i += 2;
        } else try w.writeByte(c);
    }
    if (quoted) return error.InvalidPattern;
}

fn bucket(abs: i96) Bucket {
    if (abs < min_ns) return .{ .unit = .second, .n = 0, .lo = 0, .hi = min_ns };
    const hour_from = 59 * min_ns + 30 * s_ns;
    if (abs < hour_from) {
        const m = @divFloor(abs + 30 * s_ns, min_ns);
        return .{ .unit = .minute, .n = m, .lo = @max(min_ns, m * min_ns - 30 * s_ns), .hi = m * min_ns + 30 * s_ns };
    }
    const h = @divFloor(abs + 30 * min_ns, h_ns);
    return .{ .unit = .hour, .n = h, .lo = @max(hour_from, h * h_ns - 30 * min_ns), .hi = h * h_ns + 30 * min_ns };
}

/// A rounded count of minutes or hours, and the distances from `at`
/// it is shown over: from `lo` (included) to `hi`.
const Bucket = struct { unit: Unit, n: i96, lo: i96, hi: i96 };

/// The first instant of `date` in `zone` (Temporal's start of day:
/// midnight, or the end of a gap it falls in); null past the range.
fn dayStart(zone: *const Zone, date: PlainDate) ?Instant {
    // Midnight, or past a gap it is in (the transition found from
    // there), or the next day's when the whole day is skipped (Apia,
    // 30 December 2011); the earlier of two in an overlap.
    const midnight = zone.instantOf(.{ .date = date, .time = .{} }, .compatible) catch return null;
    const day: ZonedDateTime = .{ .instant = midnight, .zone = zone };
    return (day.startOfDay() catch return null).instant;
}

/// `r` with a `next` after `now`. A zone whose dates repeat (a whole
/// day put back) has its next midnight behind it.
// ponytail: there, a minute on, which may change nothing; only hostile
// or 19th-century zones get it.
fn ahead(now: Instant, r: Relative) Relative {
    const n = clamped(now);
    const next = r.next orelse return r;
    return if (next.ns > n) r else .{ .next = instant(n + min_ns) };
}

fn clamped(i: Instant) i96 {
    return std.math.clamp(i.ns, Instant.min.ns, Instant.max.ns);
}

/// `ns` as an instant; null past the range.
fn instant(ns: i96) ?Instant {
    return if (ns < Instant.min.ns or ns > Instant.max.ns) null else .{ .ns = ns };
}

fn earlier(a: ?Instant, b: ?Instant) ?Instant {
    const x = a orelse return b;
    const y = b orelse return a;
    return if (y.ns < x.ns) y else x;
}

const testing = std.testing;
const tzif = @import("tzif.zig");

fn testZone(name: []const u8) !Zone {
    for (tzif.test_zones) |z| if (std.mem.eql(u8, z.name, name)) return Zone.parseTzif(testing.allocator, z.name, z.file);
    unreachable; // a zone the tests have
}

/// `date` at `h`:`m` UTC.
fn utc(y: i32, mo: u4, d: u5, h: i96, m: i96) Instant {
    const date: PlainDate = .{ .year = y, .month = mo, .day = d };
    return .{ .ns = @as(i96, date.epochDays()) * 24 * h_ns + h * h_ns + m * min_ns };
}

fn expectPhrase(want: []const u8, value: i32, unit: Unit, width: Width) !void {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try phrase(&w, value, unit, width, &fmt.english);
    try testing.expectEqualStrings(want, w.buffered());
}

const Fn = fn (*std.Io.Writer, Instant, Instant, *const Zone, Options) Error!Relative;

fn expectRel(comptime f: Fn, want: []const u8, next: ?Instant, at: Instant, now: Instant, zone: *const Zone, opts: Options) !void {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const r = try f(&w, at, now, zone, opts);
    try testing.expectEqualStrings(want, w.buffered());
    try testing.expectEqual(next, r.next);
}

test "#586: phrase words a count of a unit, -1, 0 and +1 by name where English has one" {
    try expectPhrase("now", 0, .second, .long);
    try expectPhrase("yesterday", -1, .day, .long);
    try expectPhrase("today", 0, .day, .short);
    try expectPhrase("tomorrow", 1, .day, .long);
    try expectPhrase("in 2 hours", 2, .hour, .long);
    try expectPhrase("1 hour ago", -1, .hour, .long);
    try expectPhrase("in 1 minute", 1, .minute, .long);
    try expectPhrase("5 min. ago", -5, .minute, .short);
    try expectPhrase("2 days ago", -2, .day, .long);
    try expectPhrase("last week", -1, .week, .long);
    try expectPhrase("in 3 wk.", 3, .week, .short);
    try expectPhrase("next yr.", 1, .year, .short);
    try expectPhrase("2147483648 years ago", std.math.minInt(i32), .year, .long);
}

test "#586: ago at the edge of every threshold, and when its text next changes" {
    const z = Zone.utc;
    const now = utc(2026, 12, 9, 12, 0);
    const o: Options = .{};
    // Under a minute, either way: now, until a minute has passed.
    var at: Instant = .{ .ns = now.ns - min_ns + 1 };
    try expectRel(ago, "now", .{ .ns = at.ns + min_ns }, at, now, &z, o);
    at = .{ .ns = now.ns + 30 * s_ns };
    try expectRel(ago, "now", .{ .ns = at.ns + min_ns }, at, now, &z, o);
    // Minutes, rounded: 1 from 60 to 89 s.
    at = .{ .ns = now.ns - min_ns };
    try expectRel(ago, "1 minute ago", .{ .ns = at.ns + 90 * s_ns }, at, now, &z, o);
    at = .{ .ns = now.ns - 90 * s_ns };
    try expectRel(ago, "2 minutes ago", .{ .ns = at.ns + 150 * s_ns }, at, now, &z, o);
    at = .{ .ns = now.ns - 59 * min_ns - 29 * s_ns };
    try expectRel(ago, "59 minutes ago", .{ .ns = at.ns + 59 * min_ns + 30 * s_ns }, at, now, &z, o);
    try expectRel(ago, "59 min. ago", .{ .ns = at.ns + 59 * min_ns + 30 * s_ns }, at, now, &z, .{ .width = .short });
    // Hours from 59.5 minutes, rounded.
    at = .{ .ns = now.ns - 59 * min_ns - 30 * s_ns };
    try expectRel(ago, "1 hour ago", .{ .ns = at.ns + 90 * min_ns }, at, now, &z, o);
    at = .{ .ns = now.ns - 23 * h_ns - 29 * min_ns };
    try expectRel(ago, "23 hours ago", .{ .ns = at.ns + 23 * h_ns + 30 * min_ns }, at, now, &z, o);
    // Days by the calendar from 23.5 hours, turning at midnight.
    const midnight = utc(2026, 12, 10, 0, 0);
    at = .{ .ns = now.ns - 23 * h_ns - 30 * min_ns };
    try expectRel(ago, "yesterday", midnight, at, now, &z, o);
    try expectRel(ago, "6 days ago", midnight, utc(2026, 12, 3, 0, 0), now, &z, o);
    // A week back: the date, without the year this year, changing on 1
    // January; with it in another year, never.
    try expectRel(ago, "2 Dec", utc(2027, 1, 1, 0, 0), utc(2026, 12, 2, 23, 59), now, &z, o);
    try expectRel(ago, "2 Dec 2025", null, utc(2025, 12, 2, 23, 59), now, &z, o);
    // Ahead: a minute away, "now" from the next nanosecond.
    at = .{ .ns = now.ns + min_ns };
    try expectRel(ago, "in 1 minute", .{ .ns = now.ns + 1 }, at, now, &z, o);
    at = .{ .ns = now.ns + 3 * h_ns };
    try expectRel(ago, "in 3 hours", .{ .ns = at.ns - 150 * min_ns + 1 }, at, now, &z, o);
    try expectRel(ago, "in 3 hr.", .{ .ns = at.ns - 150 * min_ns + 1 }, at, now, &z, .{ .width = .short });
    // A day ahead is tomorrow, not "in 24 hours", until it is 23.5
    // hours away or today.
    at = .{ .ns = now.ns + 24 * h_ns };
    try expectRel(ago, "tomorrow", .{ .ns = at.ns - 23 * h_ns - 30 * min_ns + 1 }, at, now, &z, o);
    at = utc(2026, 12, 10, 23, 59);
    try expectRel(ago, "tomorrow", midnight, at, now, &z, o);
    // Today, 23 h 59 min away: hours, though they round to 24.
    try expectRel(ago, "in 24 hours", .{ .ns = at.ns - 23 * h_ns - 30 * min_ns + 1 }, at, midnight, &z, o);
    // Past tomorrow: the date, until it is tomorrow (or its year this
    // year).
    try expectRel(ago, "11 Dec", midnight, utc(2026, 12, 11, 9, 0), now, &z, o);
    try expectRel(ago, "13 Dec", utc(2026, 12, 12, 0, 0), utc(2026, 12, 13, 9, 0), now, &z, o);
    try expectRel(ago, "5 Jan 2027", utc(2027, 1, 1, 0, 0), utc(2027, 1, 5, 9, 0), now, &z, o);
}

test "#586: 23:50 seen at 00:10 is 20 minutes ago, and Yesterday at 23:50 on the calendar" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    // Paris is UTC+1 in December.
    const at = utc(2026, 12, 9, 22, 50);
    const now = utc(2026, 12, 9, 23, 10);
    try expectRel(ago, "20 minutes ago", .{ .ns = at.ns + 20 * min_ns + 30 * s_ns }, at, now, &paris, .{});
    try expectRel(calendar, "Yesterday at 23:50", utc(2026, 12, 10, 23, 0), at, now, &paris, .{});
}

test "#586: calendar: the time today, yesterday and tomorrow at a time, the weekday within 6 days, then the date" {
    const z = Zone.utc;
    const now = utc(2026, 12, 9, 12, 0); // a Wednesday
    const midnight = utc(2026, 12, 10, 0, 0);
    const o: Options = .{};
    try expectRel(calendar, "14:05", midnight, utc(2026, 12, 9, 14, 5), now, &z, o);
    try expectRel(calendar, "2:05 PM", midnight, utc(2026, 12, 9, 14, 5), now, &z, .{ .clock = .h12 });
    try expectRel(calendar, "Today", midnight, utc(2026, 12, 9, 0, 0), now, &z, .{ .grain = .day });
    try expectRel(calendar, "Yesterday at 00:00", midnight, utc(2026, 12, 8, 0, 0), now, &z, o);
    try expectRel(calendar, "Yesterday", midnight, utc(2026, 12, 8, 23, 59), now, &z, .{ .grain = .day });
    try expectRel(calendar, "Tomorrow at 09:00", midnight, utc(2026, 12, 10, 9, 0), now, &z, o);
    // A weekday until it is a week back.
    try expectRel(calendar, "Monday", utc(2026, 12, 14, 0, 0), utc(2026, 12, 7, 9, 0), now, &z, o);
    try expectRel(calendar, "Thursday", midnight, utc(2026, 12, 3, 9, 0), now, &z, o);
    try expectRel(calendar, "2 Dec", utc(2027, 1, 1, 0, 0), utc(2026, 12, 2, 9, 0), now, &z, o);
    try expectRel(calendar, "3 Dec 2024", null, utc(2024, 12, 3, 9, 0), now, &z, o);
    // Ahead past tomorrow: the date (Primer), until it is tomorrow.
    try expectRel(calendar, "11 Dec", midnight, utc(2026, 12, 11, 9, 0), now, &z, o);
    try expectRel(calendar, "5 Jan 2027", utc(2027, 1, 1, 0, 0), utc(2027, 1, 5, 9, 0), now, &z, o);
}

test "#586: across a DST change, yesterday still turns at local midnight" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    // Paris's clocks go forward at 02:00 on 29 March 2026: the 30th
    // starts at 22:00 UTC (CEST), not 23:00.
    const at = utc(2026, 3, 28, 21, 0); // 22:00 CET on the 28th
    const now = utc(2026, 3, 29, 8, 0); // 10:00 CEST on the 29th
    try expectRel(calendar, "Yesterday at 22:00", utc(2026, 3, 29, 22, 0), at, now, &paris, .{});
    try expectRel(ago, "yesterday", utc(2026, 3, 29, 22, 0), utc(2026, 3, 28, 8, 0), now, &paris, .{});
    // And back on 25 October: the 26th starts at 23:00 UTC (CET).
    try expectRel(calendar, "Yesterday at 12:00", utc(2026, 10, 25, 23, 0), utc(2026, 10, 24, 10, 0), utc(2026, 10, 25, 12, 0), &paris, .{});
}

test "#586: instants past the range, either way, give text and never panic" {
    const z = Zone.utc;
    const big: Instant = .{ .ns = std.math.maxInt(i96) };
    const small: Instant = .{ .ns = std.math.minInt(i96) };
    var buf: [128]u8 = undefined;
    for ([_]Instant{ big, small, Instant.max, Instant.min, utc(2026, 12, 9, 0, 0) }) |a| {
        for ([_]Instant{ big, small, Instant.max, Instant.min, utc(2026, 12, 9, 0, 0) }) |b| {
            inline for (.{ ago, calendar }) |f| {
                var w: std.Io.Writer = .fixed(&buf);
                const r = try f(&w, a, b, &z, .{});
                try testing.expect(w.buffered().len > 0);
                if (r.next) |n| try testing.expect(n.ns > @max(b.ns, Instant.min.ns) and n.ns <= Instant.max.ns);
            }
        }
    }
}

test "#586: next is exact: the text holds until the nanosecond before it and changes at it, across Paris's DST changes" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(586);
    const rand = prng.random();
    var a: [128]u8 = undefined;
    var b: [128]u8 = undefined;
    const spans = [_]i96{ 2 * min_ns, 3 * h_ns, 30 * h_ns, 10 * 24 * h_ns, 400 * 24 * h_ns };
    for (0..4000) |k| {
        // Around both of 2026's changes and New Year.
        const base = ([_]Instant{ utc(2026, 3, 29, 1, 0), utc(2026, 10, 25, 1, 0), utc(2026, 12, 31, 23, 0) })[k % 3];
        const span = spans[k % spans.len];
        const at: Instant = .{ .ns = base.ns + rand.intRangeAtMost(i96, -span, span) };
        const now: Instant = .{ .ns = base.ns + rand.intRangeAtMost(i96, -span, span) };
        inline for (.{ ago, calendar }, 0..) |f, fi| {
            const o: Options = if (fi == 1 and k % 2 == 0) .{ .grain = .day } else .{};
            var w: std.Io.Writer = .fixed(&a);
            const r = try f(&w, at, now, &paris, o);
            const text = w.buffered();
            if (r.next) |next| {
                try testing.expect(next.ns > now.ns);
                var v: std.Io.Writer = .fixed(&b);
                _ = try f(&v, at, .{ .ns = next.ns - 1 }, &paris, o);
                try testing.expectEqualStrings(text, v.buffered());
                v = .fixed(&b);
                _ = try f(&v, at, next, &paris, o);
                if (std.mem.eql(u8, text, v.buffered())) {
                    std.debug.print("unchanged at next: {s} at={d} now={d}\n", .{ text, at.ns, now.ns });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "review of #586: before a 23-hour day, a date two days ahead turns to hours when 23.5 hours away, not at midnight" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    // 23:30 CET on 28 March; 00:10 CEST on 30 March, 23 h 40 min on.
    const now = utc(2026, 3, 28, 22, 30);
    const at = utc(2026, 3, 29, 22, 10);
    try expectRel(ago, "30 Mar", .{ .ns = at.ns - 23 * h_ns - 30 * min_ns + 1 }, at, now, &paris, .{});
}

test "review of #586: a past time where the zone's date went back reads in hours, never \"tomorrow\"" {
    // Clocks put back a whole day at 06:00 on 25 October (hostile, as
    // Sitka's 1867 change): the local date runs backwards.
    const z = try Zone.parsePosix("AAA+12BBB-12,M3.5.0/0,M10.5.0/6");
    var buf: [128]u8 = undefined;
    var k: i96 = 0;
    while (k < 48 * 4) : (k += 1) {
        const at: Instant = .{ .ns = utc(2026, 10, 23, 12, 0).ns + k * 15 * min_ns };
        for ([_]i96{ 1, 6, 12, 20, 24, 26, 30 }) |hours| {
            inline for (.{ ago, calendar }) |f| {
                var w: std.Io.Writer = .fixed(&buf);
                const now: Instant = .{ .ns = at.ns + hours * h_ns };
                const r = try f(&w, at, now, &z, .{});
                try testing.expect(std.mem.indexOf(u8, w.buffered(), "omorrow") == null);
                try testing.expect(std.mem.indexOf(u8, w.buffered(), "in ") == null);
                if (r.next) |n| try testing.expect(n.ns > now.ns);
            }
        }
    }
}

test "review of #586: the last day there is starts at Instant.max: today's time turns to yesterday there" {
    const z = Zone.utc;
    const at = utc(275760, 9, 12, 10, 0);
    try expectRel(calendar, "10:00", Instant.max, at, .{ .ns = Instant.max.ns - 1 }, &z, .{});
}

test "review of #586: an unterminated quote in the app's own date-time glue is InvalidPattern" {
    var names = fmt.english;
    names.date_time_patterns[1] = "{1} 'at {0}";
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.InvalidPattern, calendar(&w, utc(2026, 12, 8, 9, 0), utc(2026, 12, 9, 9, 0), &Zone.utc, .{ .names = &names }));
}
