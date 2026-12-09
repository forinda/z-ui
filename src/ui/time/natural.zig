// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Dates typed in words, for a date field: "tomorrow", "next fri 3pm",
//! "12 dec", "in 2 weeks", "13/02/2027". `parse` reads a short English
//! text against a fixed reference (`Context.today`, `now`) into a
//! `Reading`: the date, a time when one was typed, what was written and
//! what was filled in, and for a numeric date that reads two ways the
//! other reading (`other`: "Did you mean 2 January?").
//!
//! There is no agreed meaning for "next Friday", a bare weekday, `01/02`
//! or `'27`, so a field shows back what it read, in words, before it is
//! taken (Drupal's Freeform Date, GOV.UK). The rules here:
//! - "next Friday" is next week's Friday, as Todoist and chrono read
//!   it: with weeks from Monday, said Monday to Thursday, the Friday of
//!   next week; said Friday to Sunday, the coming one. "this Friday" is this week's, "last
//!   Friday" last week's; weeks start on `Context.first_weekday`.
//! - What wasn't written is filled in by `Context.prefer`: a bare
//!   weekday, "12 dec", "the 27th", "3rd friday jan" are the next one
//!   (never today for a weekday, as Duckling), the last one, or the
//!   nearer; a time alone is today's, or tomorrow's once it has passed
//!   and `prefer` is `future`.
//! - Numeric dates are day first (`13/02`), and read only when one
//!   reading fits: `1/2` is 1 February with `other` 2 January, unless
//!   the app names the order (`Context.numeric`).
//! - Two-digit years are windowed by `prefer`: `past` the last 100
//!   years (a birth date), `future` 20 years back to 79 ahead,
//!   `nearest` 50 back to 49 ahead.
//! - "end of month" is its last day; "next month" its first.
//!
//! What is read, in one left-to-right pass over lowercased ASCII
//! tokens, each construction looking a few tokens ahead (no regex, no
//! backtracking: chrono's CVE-2021-23371 was a regular expression
//! hang): ISO 8601 first (`iso.parse`); day words (today, tomorrow,
//! yesterday, the day after tomorrow, now); weekdays with this, next or
//! last; offsets (in 3 days, +3d, 2 weeks ago, 3d/2w/1mo/1y, counts in
//! digits or a to twelve); next or last week, month or year; end of
//! week, month or year (eow, eom, eoy); mid January; month-name dates
//! (12 dec, dec 12th, 2027, 12th of December 2027, a weekday before
//! them that must be theirs); nth weekdays (3rd friday jan); ordinals
//! (the 27th); numeric dates (`/`, `.` or `-`); times (3pm, 3:30 pm,
//! 15:00, at 10, noon, midnight), before or after the date. Text is at
//! most `max_text` bytes; nothing is allocated.
//!
//! ponytail: English only (E31, #439); no ranges, recurrence, durations
//! as values, zones, seconds, or dates found inside sentences; hours and
//! minutes aren't offsets ("in 2 hours"); a month alone isn't a date;
//! a weekday before a date only checks it ("friday the 13th" is the
//! next 13th, refused unless a Friday), never searches for one.
//!
//! Spec: https://www.todoist.com/help/articles/introduction-to-dates-and-time-q7VobO,
//! https://github.com/wanasit/chrono,
//! https://github.com/facebook/duckling/blob/main/Duckling/Time/EN/Corpus.hs,
//! https://www.drupal.org/node/3631364,
//! https://design-system.service.gov.uk/components/date-input/

const std = @import("std");
const calendar = @import("calendar.zig");
const iso = @import("iso.zig");
const month_mod = @import("month.zig");

const PlainDate = calendar.PlainDate;
const PlainTime = calendar.PlainTime;
const Weekday = calendar.Weekday;
const Grain = calendar.Grain;

/// The longest text read, in bytes: a field's few words, not a sentence.
pub const max_text = 64;

/// Which way what wasn't written is filled in: the next one (a due
/// date), the last one (a birth date), or the nearer.
pub const Prefer = enum { future, past, nearest };

/// The order of a numeric date's fields.
pub const NumericOrder = enum { dmy, mdy, ymd };

/// What text is read against.
pub const Context = struct {
    /// The day "today" is; a field's frame's (`Frame.today`).
    today: PlainDate,
    /// The time "now" is; null: a time alone is today's.
    now: ?PlainTime = null,
    /// Where weeks start, for this, next and last week.
    first_weekday: Weekday = .monday,
    prefer: Prefer = .future,
    /// The order numeric dates are read in; null: day first, and a
    /// date that reads both ways gives the other in `Reading.other`.
    numeric: ?NumericOrder = null,
    /// A time may be typed; else text with one is `error.Unreadable`.
    allow_time: bool = false,
};

/// Which fields were typed; the rest were filled in (chrono's known
/// and implied values).
pub const Written = packed struct { year: bool = false, month: bool = false, day: bool = false, time: bool = false };

/// What `parse` read.
pub const Reading = struct {
    date: PlainDate,
    /// The time typed (or "now"'s); null for none.
    time: ?PlainTime = null,
    /// `minute` with a time.
    grain: Grain = .day,
    written: Written = .{},
    /// A numeric date's other reading (2 January for `1/2`), when both
    /// fit and differ and the app didn't name the order.
    other: ?PlainDate = null,
};

/// Why text was refused: nothing in it, nothing read, longer than
/// `max_text`, or a date past `PlainDate`'s range.
pub const Error = error{ Empty, Unreadable, TooLong, OutOfRange };

/// Reads `text` (untrusted, any bytes) as a date, and a time with
/// `ctx.allow_time`. Spaces and tabs around and between words; letters
/// in any case; but for ISO 8601 text (read first, as `iso.parse`
/// reads it), anything but ASCII letters, digits, spaces and
/// `/ . - : + ,` is `error.Unreadable`. Seconds are dropped: a time is
/// to the minute.
pub fn parse(text: []const u8, ctx: Context) Error!Reading {
    if (text.len > max_text) return error.TooLong;
    const t = std.mem.trim(u8, text, " \t");
    if (t.len == 0) return error.Empty;
    if (iso.parse(t)) |p| {
        if (p.offset_s != null or p.utc or p.zone != null) return error.Unreadable;
        if (p.time != null and !ctx.allow_time) return error.Unreadable;
        return .{
            .date = p.date,
            .time = if (p.time) |x| .{ .hour = x.hour, .minute = x.minute } else null,
            .grain = if (p.time != null) .minute else .day,
            .written = .{ .year = true, .month = true, .day = true, .time = p.time != null },
        };
    } else |e| {
        // An expanded year (`+275761-01-01`) past the range; a day the
        // month lacks is read on, and refused, below.
        if (e == error.OutOfRange and (t[0] == '+' or t[0] == '-')) return error.OutOfRange;
    }
    var lower: [max_text]u8 = undefined;
    var toks: [max_text]Token = undefined;
    const n = try tokenize(t, &lower, &toks);
    var p: Parser = .{ .toks = toks[0..n], .ctx = ctx, .today = ctx.today.clamped() };
    return p.run();
}

const Kind = enum { word, num, punct };

/// A run of letters (lowercased), of digits (at most 9: `value` fits),
/// or one punctuation mark.
const Token = struct { kind: Kind, text: []const u8, value: u32 = 0 };

fn tokenize(t: []const u8, lower: *[max_text]u8, out: *[max_text]Token) Error!usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < t.len) {
        const c = t[i];
        if (c == ' ' or c == '\t') {
            i += 1;
            continue;
        }
        const start = i;
        if (std.ascii.isAlphabetic(c)) {
            while (i < t.len and std.ascii.isAlphabetic(t[i])) : (i += 1) lower[i] = std.ascii.toLower(t[i]);
            out[n] = .{ .kind = .word, .text = lower[start..i] };
        } else if (std.ascii.isDigit(c)) {
            var v: u32 = 0;
            while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) {
                if (i - start == 9) return error.Unreadable;
                v = v * 10 + (t[i] - '0');
            }
            out[n] = .{ .kind = .num, .text = t[start..i], .value = v };
        } else if (std.mem.indexOfScalar(u8, "/.-:+,", c) != null) {
            i += 1;
            out[n] = .{ .kind = .punct, .text = t[start..i] };
        } else return error.Unreadable;
        n += 1;
    }
    return n;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn among(w: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |x| if (eql(w, x)) return true;
    return false;
}

const month_words = [_][]const u8{ "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december" };
const weekday_words = [_][]const u8{ "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday" };
const count_words = [_][]const u8{ "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve" };

/// A month's name, whole or its first three letters, or "sept".
fn monthOf(w: []const u8) ?u4 {
    if (eql(w, "sept")) return 9;
    for (month_words, 1..) |m, k| if (eql(w, m) or (w.len == 3 and eql(w, m[0..3]))) return @intCast(k);
    return null;
}

/// A weekday's name, whole or its first three letters, "tues", "thur",
/// "thurs".
fn weekdayOf(w: []const u8) ?Weekday {
    if (eql(w, "tues")) return .tuesday;
    if (eql(w, "thur") or eql(w, "thurs")) return .thursday;
    for (weekday_words, 0..) |name, k| if (eql(w, name) or (w.len == 3 and eql(w, name[0..3]))) return @fromBackingInt(@intCast(k));
    return null;
}

/// "a", "an", "one" to "twelve".
fn countOf(w: []const u8) ?u32 {
    if (eql(w, "a") or eql(w, "an")) return 1;
    for (count_words, 1..) |c, k| if (eql(w, c)) return @intCast(k);
    return null;
}

const Unit = enum { day, week, month, year };

fn unitOf(w: []const u8) ?Unit {
    if (among(w, &.{ "d", "day", "days" })) return .day;
    if (among(w, &.{ "w", "wk", "wks", "week", "weeks" })) return .week;
    if (among(w, &.{ "mo", "mos", "month", "months" })) return .month;
    if (among(w, &.{ "y", "yr", "yrs", "year", "years" })) return .year;
    return null;
}

/// AM (false) or PM (true).
fn meridiem(w: []const u8) ?bool {
    if (among(w, &.{ "am", "a" })) return false;
    if (among(w, &.{ "pm", "p" })) return true;
    return null;
}

fn ordinal(w: []const u8) bool {
    return among(w, &.{ "st", "nd", "rd", "th" });
}

/// What a date was read as before the reference fills it in.
const Hit = struct { date: PlainDate, written: Written = .{}, other: ?PlainDate = null, now: bool = false };

/// A day to find near the reference: a month and day, an nth weekday
/// of a month (any year), or a day of any month.
const Pick = union(enum) {
    md: struct { m: u4, d: u5 },
    nth: struct { m: u4, wd: Weekday, n: i8 },
    dom: u5,
};

fn addDays(day: PlainDate, n: i64) Error!PlainDate {
    const k = std.math.cast(i32, @as(i64, day.epochDays()) + n) orelse return error.OutOfRange;
    return PlainDate.fromEpochDays(k) catch error.OutOfRange;
}

const Parser = struct {
    toks: []const Token,
    i: usize = 0,
    ctx: Context,
    today: PlainDate,

    fn tok(p: *const Parser, k: usize) ?Token {
        const j = p.i + k;
        return if (j < p.toks.len) p.toks[j] else null;
    }

    fn word(p: *const Parser, k: usize) ?[]const u8 {
        const t = p.tok(k) orelse return null;
        return if (t.kind == .word) t.text else null;
    }

    fn num(p: *const Parser, k: usize) ?Token {
        const t = p.tok(k) orelse return null;
        return if (t.kind == .num) t else null;
    }

    fn is(p: *const Parser, k: usize, w: []const u8) bool {
        return eql(p.word(k) orelse return false, w);
    }

    fn punct(p: *const Parser, k: usize, c: u8) bool {
        const t = p.tok(k) orelse return false;
        return t.kind == .punct and t.text[0] == c;
    }

    fn run(p: *Parser) Error!Reading {
        var hit: ?Hit = null;
        var at: ?PlainTime = null;
        while (p.i < p.toks.len) {
            // A comma only between two parts.
            if (p.punct(0, ',')) {
                if ((hit == null and at == null) or p.i + 1 == p.toks.len) return error.Unreadable;
                p.i += 1;
            }
            // "on" only before a date.
            const on = p.is(0, "on");
            if (on) p.i += 1;
            if (!on) if (try p.readTime()) |t| {
                if (at != null) return error.Unreadable;
                at = t;
                continue;
            };
            if (try p.readDate()) |h| {
                if (hit != null) return error.Unreadable;
                hit = h;
            } else return error.Unreadable;
        }
        if (hit == null and at == null) return error.Unreadable;
        if (at != null and !p.ctx.allow_time) return error.Unreadable;
        const typed = at != null;
        var r: Reading = undefined;
        if (hit) |h| {
            r = .{ .date = h.date, .written = h.written, .other = h.other };
            if (h.now and typed) return error.Unreadable;
            // "now"'s time, to the minute; a now that is no time isn't.
            if (h.now and p.ctx.allow_time) if (p.ctx.now) |now| if (now.hour <= 23 and now.minute <= 59) {
                at = .{ .hour = now.hour, .minute = now.minute };
            };
        } else {
            // A time alone: today's, or tomorrow's once it has passed.
            const passed = if (p.ctx.now) |now| at.?.compare(now) == .lt else false;
            r = .{ .date = if (p.ctx.prefer == .future and passed) try addDays(p.today, 1) else p.today };
        }
        r.time = at;
        r.written.time = typed;
        r.grain = if (at != null) .minute else .day;
        return r;
    }

    /// noon, midnight, 3pm, 3:30 pm, 15:00, at 10; null when the
    /// tokens here aren't a time.
    fn readTime(p: *Parser) Error!?PlainTime {
        const at = p.is(0, "at");
        const k: usize = @intFromBool(at);
        if (p.is(k, "noon") or p.is(k, "midday")) {
            p.i += k + 1;
            return .{ .hour = 12 };
        }
        if (p.is(k, "midnight")) {
            p.i += k + 1;
            return .{};
        }
        const h = p.num(k) orelse return if (at) error.Unreadable else null;
        if (h.text.len > 2) return if (at) error.Unreadable else null;
        var m: u32 = 0;
        var j = k + 1;
        const colon = p.punct(j, ':');
        if (colon) {
            const mm = p.num(j + 1) orelse return error.Unreadable;
            if (mm.text.len != 2 or mm.value > 59) return error.Unreadable;
            m = mm.value;
            j += 2;
        }
        if (p.word(j)) |w| if (meridiem(w)) |pm| {
            if (h.value < 1 or h.value > 12) return error.Unreadable;
            p.i += j + 1;
            return .{ .hour = @intCast(h.value % 12 + @as(u32, if (pm) 12 else 0)), .minute = @intCast(m) };
        };
        if (!colon and !at) return null;
        if (h.value > 23) return error.Unreadable;
        p.i += j;
        return .{ .hour = @intCast(h.value), .minute = @intCast(m) };
    }

    /// A date construction starting here; null when nothing starts one.
    fn readDate(p: *Parser) Error!?Hit {
        if (p.num(0)) |n| return p.numDate(n);
        if (p.punct(0, '+')) return (try p.offset(1, false)) orelse error.Unreadable;
        const w = p.word(0) orelse return null;
        if (among(w, &.{ "today", "tod", "now" })) {
            p.i += 1;
            return .{ .date = p.today, .now = eql(w, "now") };
        }
        if (among(w, &.{ "tomorrow", "tom", "tmrw" })) return try p.days(1, 1);
        if (eql(w, "yesterday")) return try p.days(-1, 1);
        const the: usize = @intFromBool(eql(w, "the"));
        if (p.is(the, "day")) {
            if (p.is(the + 1, "after") and p.is(the + 2, "tomorrow")) return try p.days(2, the + 3);
            if (p.is(the + 1, "before") and p.is(the + 2, "yesterday")) return try p.days(-2, the + 3);
            return error.Unreadable;
        }
        if (the == 1) {
            // The 27th.
            const n = p.num(1) orelse return error.Unreadable;
            if (!ordinal(p.word(2) orelse return error.Unreadable)) return error.Unreadable;
            p.i += 1;
            return p.numDate(n);
        }
        if (eql(w, "in")) return (try p.offset(1, false)) orelse error.Unreadable;
        if (countOf(w) != null) return (try p.offset(0, true)) orelse error.Unreadable;
        if (among(w, &.{ "eow", "eom", "eoy" })) return try p.endOf(w[2], 1);
        if (eql(w, "end")) {
            if (!p.is(1, "of")) return error.Unreadable;
            const what = p.word(2) orelse return error.Unreadable;
            if (!among(what, &.{ "week", "month", "year" })) return error.Unreadable;
            return try p.endOf(what[0], 3);
        }
        if (eql(w, "mid")) {
            const m = monthOf(p.word(1) orelse return error.Unreadable) orelse return error.Unreadable;
            const y = p.yearAt(2);
            p.i += 2 + if (y) |x| x.used else 0;
            return try p.monthDay(m, 15, if (y) |x| x.year else null, .{ .month = true });
        }
        if (among(w, &.{ "this", "next", "last" })) return try p.relative(w);
        if (weekdayOf(w)) |wd| {
            // A weekday before a date names its day, and must be its.
            p.i += 1;
            const the_nth = p.is(0, "the") and p.num(1) != null;
            if (the_nth or p.num(0) != null or (p.word(0) != null and monthOf(p.word(0).?) != null)) {
                // Null: a time ("fri 7pm"), left for `readTime`.
                if (try p.readDate()) |found| {
                    var h = found;
                    if (!h.written.day) return error.Unreadable;
                    // The weekday picks a numeric date's reading.
                    if (h.date.weekday() != wd) {
                        const o = h.other orelse return error.Unreadable;
                        if (o.weekday() != wd) return error.Unreadable;
                        h.date = o;
                    }
                    h.other = null;
                    return h;
                }
            }
            return .{ .date = try p.bareWeekday(wd) };
        }
        if (monthOf(w)) |m| return try p.monthFirst(m);
        return null;
    }

    fn days(p: *Parser, n: i64, used: usize) Error!Hit {
        p.i += used;
        return .{ .date = try addDays(p.today, n) };
    }

    /// The last day of this week, month or year (`what`'s first letter).
    fn endOf(p: *Parser, what: u8, used: usize) Error!Hit {
        p.i += used;
        const y = p.today.year;
        return .{ .date = switch (what) {
            'w' => try addDays(p.today, 6 - p.intoWeek()),
            'm' => PlainDate.from(y, p.today.month, calendar.monthLength(y, p.today.month), .reject) catch return error.OutOfRange,
            else => PlainDate.from(y, 12, 31, .reject) catch return error.OutOfRange,
        } };
    }

    /// Days since this week's first (`first_weekday`), 0 to 6.
    fn intoWeek(p: *const Parser) i64 {
        return @mod(@as(i64, @backingInt(p.today.weekday())) - @backingInt(p.ctx.first_weekday), 7);
    }

    /// this/next/last and a weekday; next/last week, month or year
    /// (their first day).
    fn relative(p: *Parser, w: []const u8) Error!Hit {
        const shift: i64 = if (eql(w, "next")) 1 else if (eql(w, "last")) -1 else 0;
        const what = p.word(1) orelse return error.Unreadable;
        p.i += 2;
        const first = p.ctx.first_weekday;
        // From today, not a week start clamped at the range's start.
        const back = p.intoWeek();
        if (weekdayOf(what)) |wd| {
            const into = @mod(@as(i64, @backingInt(wd)) - @backingInt(first), 7);
            return .{ .date = try addDays(p.today, -back + 7 * shift + into) };
        }
        if (shift == 0) return error.Unreadable;
        if (eql(what, "week")) return .{ .date = try addDays(p.today, -back + 7 * shift) };
        if (eql(what, "month")) {
            const months = @as(i64, p.today.year) * 12 + p.today.month - 1 + shift;
            const y = std.math.cast(i32, @divFloor(months, 12)) orelse return error.OutOfRange;
            return .{ .date = PlainDate.from(y, @intCast(@mod(months, 12) + 1), 1, .reject) catch return error.OutOfRange };
        }
        if (eql(what, "year")) return .{ .date = PlainDate.from(p.today.year + @as(i32, @intCast(shift)), 1, 1, .reject) catch return error.OutOfRange };
        return error.Unreadable;
    }

    /// A weekday alone: the next one (never today), the last one, or
    /// the nearer.
    fn bareWeekday(p: *Parser, wd: Weekday) Error!PlainDate {
        const c = @mod(@as(i64, @backingInt(wd)) - @backingInt(p.today.weekday()), 7);
        const ahead: i64 = if (c == 0) 7 else c;
        const back: i64 = if (c == 0) 7 else 7 - c;
        return addDays(p.today, switch (p.ctx.prefer) {
            .future => ahead,
            .past => -back,
            .nearest => if (ahead <= back) ahead else -back,
        });
    }

    /// A count (at `k`) and a unit, "ago" after it when `ago` may be.
    fn offset(p: *Parser, k: usize, ago: bool) Error!?Hit {
        const count: u32 = if (p.num(k)) |n| n.value else if (p.word(k)) |w| (countOf(w) orelse return null) else return null;
        const unit = unitOf(p.word(k + 1) orelse return null) orelse return null;
        var used = k + 2;
        var c: i32 = @intCast(count); // at most 9 digits
        if (ago and p.is(used, "ago")) {
            c = -c;
            used += 1;
        }
        const by: calendar.Duration = switch (unit) {
            .day => .{ .days = c },
            .week => .{ .weeks = c },
            .month => .{ .months = c },
            .year => .{ .years = c },
        };
        p.i += used;
        return .{ .date = p.today.add(by, .constrain) catch return error.OutOfRange };
    }

    /// A year at `k` (after a comma): two digits, windowed, or four or
    /// more; not an hour ("dec 12 15:00").
    fn yearAt(p: *const Parser, k: usize) ?struct { year: i32, used: usize } {
        const j = k + @intFromBool(p.punct(k, ','));
        const n = p.num(j) orelse return null;
        if (n.text.len != 2 and n.text.len < 4) return null;
        if (p.punct(j + 1, ':')) return null;
        if (p.word(j + 1)) |w| if (meridiem(w) != null) return null;
        return .{ .year = if (n.text.len == 2) p.window(n.value) else @intCast(n.value), .used = j + 1 - k };
    }

    /// A two-digit year by `prefer`: the last 100 years, 20 back to 79
    /// ahead, or 50 back to 49 ahead.
    fn window(p: *const Parser, yy: u32) i32 {
        const lo: i64 = @as(i64, p.today.year) - @as(i64, switch (p.ctx.prefer) {
            .past => 99,
            .future => 20,
            .nearest => 50,
        });
        return @intCast(lo + @mod(@as(i64, yy) - lo, 100));
    }

    /// `month` and `day`, in `year` or the one `prefer` picks.
    fn monthDay(p: *const Parser, m: u4, day: u32, year: ?i32, w: Written) Error!Hit {
        if (day < 1 or day > 31) return error.Unreadable;
        var written = w;
        const y = year orelse return .{ .date = try p.resolve(.{ .md = .{ .m = m, .d = @intCast(day) } }), .written = written };
        written.year = true;
        return .{ .date = try exact(y, m, day), .written = written };
    }

    /// month, then a day and a year, or a year alone: "dec 12th, 2027",
    /// "dec 2027".
    fn monthFirst(p: *Parser, m: u4) Error!Hit {
        const n = p.num(1) orelse return error.Unreadable;
        if (n.text.len >= 4) {
            p.i += 2;
            return .{ .date = try exact(@intCast(n.value), m, 1), .written = .{ .month = true, .year = true } };
        }
        var k: usize = 2;
        if (p.word(2)) |w| if (ordinal(w)) {
            k += 1;
        };
        const y = p.yearAt(k);
        p.i += k + if (y) |x| x.used else 0;
        return p.monthDay(m, n.value, if (y) |x| x.year else null, .{ .month = true, .day = true });
    }

    /// A number first: a time is left for `readTime` (null); a numeric
    /// date, a day and month, an nth weekday, an offset or an ordinal.
    fn numDate(p: *Parser, n: Token) Error!?Hit {
        if (p.punct(1, ':')) return null;
        if (p.word(1)) |w| if (meridiem(w) != null) return null;
        if (p.punct(1, '/') or p.punct(1, '.') or p.punct(1, '-')) return try p.numeric();
        const ord = if (p.word(1)) |w| ordinal(w) else false;
        var k: usize = if (ord) 2 else 1;
        if (ord and p.is(k, "of")) k += 1;
        if (p.word(k)) |w| {
            if (monthOf(w)) |m| {
                const y = p.yearAt(k + 1);
                p.i += k + 1 + if (y) |x| x.used else 0;
                return try p.monthDay(m, n.value, if (y) |x| x.year else null, .{ .month = true, .day = true });
            }
            if (ord) if (weekdayOf(w)) |wd| {
                if (n.value < 1 or n.value > 5) return error.Unreadable;
                k += 1;
                if (p.is(k, "of")) k += 1;
                const m = monthOf(p.word(k) orelse return error.Unreadable) orelse return error.Unreadable;
                const y = p.yearAt(k + 1);
                p.i += k + 1 + if (y) |x| x.used else 0;
                const nth: i8 = @intCast(n.value);
                if (y) |x| {
                    if (x.year < PlainDate.min.year or x.year > PlainDate.max.year) return error.OutOfRange;
                    return .{ .date = month_mod.nthWeekday(x.year, m, wd, nth) orelse return error.Unreadable, .written = .{ .month = true, .year = true } };
                }
                return .{ .date = try p.resolve(.{ .nth = .{ .m = m, .wd = wd, .n = nth } }), .written = .{ .month = true } };
            };
            if (!ord) return (try p.offset(0, true)) orelse error.Unreadable;
        }
        if (!ord or n.value < 1 or n.value > 31) return error.Unreadable;
        p.i += k;
        return .{ .date = try p.resolve(.{ .dom = @intCast(n.value) }), .written = .{ .day = true } };
    }

    /// Two or three numbers joined by one of `/`, `.`, `-`.
    fn numeric(p: *Parser) Error!Hit {
        const sep = p.toks[p.i + 1].text[0];
        const a = p.num(0).?;
        const b = p.num(2) orelse return error.Unreadable;
        var used: usize = 3;
        var c: ?Token = null;
        if (p.punct(3, sep)) {
            c = p.num(4) orelse return error.Unreadable;
            used = 5;
        }
        if (p.punct(used, '/') or p.punct(used, '.') or p.punct(used, '-')) return error.Unreadable;
        p.i += used;
        if (b.text.len > 2) return error.Unreadable;
        const all: Written = .{ .day = true, .month = true, .year = c != null };
        if (c != null and (a.text.len >= 4 or p.ctx.numeric == .ymd)) {
            // Year first.
            const y = try p.yearOf(a);
            if (c.?.text.len > 2) return error.Unreadable;
            return .{ .date = (try p.pick(b.value, c.?.value, y)) orelse return error.Unreadable, .written = all };
        }
        if (a.text.len > 2) return error.Unreadable;
        const y: ?i32 = if (c) |x| try p.yearOf(x) else null;
        if (p.ctx.numeric == .ymd) return .{ .date = (try p.pick(a.value, b.value, null)) orelse return error.Unreadable, .written = all };
        // Each reading on its own: one past the range doesn't hide the
        // other.
        var past_range = false;
        const dmy = if (p.ctx.numeric != .mdy) p.pick(b.value, a.value, y) catch |e| blk: {
            past_range = true;
            break :blk if (e == error.OutOfRange) null else return e;
        } else null;
        const mdy = if (p.ctx.numeric != .dmy) p.pick(a.value, b.value, y) catch |e| blk: {
            past_range = true;
            break :blk if (e == error.OutOfRange) null else return e;
        } else null;
        if (dmy) |x| return .{ .date = x, .written = all, .other = if (mdy != null and a.value != b.value) mdy else null };
        return .{ .date = mdy orelse return if (past_range) error.OutOfRange else error.Unreadable, .written = all };
    }

    /// A numeric date's year: two digits windowed, or four or more.
    fn yearOf(p: *const Parser, t: Token) Error!i32 {
        if (t.text.len == 2) return p.window(t.value);
        if (t.text.len < 4) return error.Unreadable;
        return @intCast(t.value);
    }

    /// Month `m`, day `day` of `year` or near the reference; null when
    /// there is no such day.
    fn pick(p: *const Parser, m: u32, day: u32, year: ?i32) Error!?PlainDate {
        if (m < 1 or m > 12 or day < 1 or day > 31) return null;
        if (year) |y| return exact(y, @intCast(m), day) catch |e| if (e == error.Unreadable) null else e;
        return p.resolve(.{ .md = .{ .m = @intCast(m), .d = @intCast(day) } }) catch null;
    }

    /// The day `pick` names in the year (or month) `k` from the
    /// reference's.
    fn candidate(p: *const Parser, pk: Pick, k: i32) ?PlainDate {
        switch (pk) {
            .md => |x| return PlainDate.from(p.today.year + k, x.m, x.d, .reject) catch null,
            .nth => |x| return month_mod.nthWeekday(p.today.year + k, x.m, x.wd, x.n),
            .dom => |day| {
                const months = @as(i64, p.today.year) * 12 + p.today.month - 1 + k;
                const y = std.math.cast(i32, @divFloor(months, 12)) orelse return null;
                return PlainDate.from(y, @intCast(@mod(months, 12) + 1), day, .reject) catch null;
            },
        }
    }

    /// The day `pk` names nearest the reference the way `prefer` says:
    /// on or after it, on or before it, or the nearer. Years are looked
    /// for 8 either way (29 February), months 13; a fifth weekday a
    /// whole 400-year cycle (the 5th Tuesday of February can be 28 years
    /// apart, and more across a century).
    fn resolve(p: *const Parser, pk: Pick) Error!PlainDate {
        const span: i32 = switch (pk) {
            .dom => 13,
            .nth => |x| if (x.n == 5 or x.n == -5) 400 else 8,
            .md => 8,
        };
        var next: ?PlainDate = null;
        var prev: ?PlainDate = null;
        // The range ran out before (or after) the reference.
        var below = false;
        var above = false;
        var k = -span;
        while (k <= span) : (k += 1) {
            if (p.candidate(pk, k)) |c| {
                if (next == null and c.compare(p.today) != .lt) next = c;
                if (c.compare(p.today) != .gt) prev = c;
            } else {
                const y: i64 = if (pk == .dom) @divFloor(@as(i64, p.today.year) * 12 + p.today.month - 1 + k, 12) else @as(i64, p.today.year) + k;
                if (y <= PlainDate.min.year) below = true;
                if (y >= PlainDate.max.year) above = true;
            }
        }
        const chosen = switch (p.ctx.prefer) {
            .future => next,
            .past => prev,
            .nearest => if (next != null and prev != null)
                (if (p.today.daysBetween(next.?) <= prev.?.daysBetween(p.today)) next else prev)
            else
                next orelse prev,
        };
        if (chosen) |c| return c;
        const short = switch (p.ctx.prefer) {
            .future => above,
            .past => below,
            .nearest => above or below,
        };
        return if (short) error.OutOfRange else error.Unreadable;
    }
};

/// `year`-`m`-`day` as written: a day the month lacks is
/// `error.Unreadable`, a year past the range `error.OutOfRange`.
fn exact(year: i32, m: u4, day: u32) Error!PlainDate {
    if (year < PlainDate.min.year or year > PlainDate.max.year) return error.OutOfRange;
    if (day < 1 or day > calendar.monthLength(year, m)) return error.Unreadable;
    return PlainDate.from(year, m, @intCast(day), .reject) catch error.OutOfRange;
}

const testing = std.testing;

/// Wednesday 9 December 2026, 10:30: every test's reference.
const ref: Context = .{ .today = .{ .year = 2026, .month = 12, .day = 9 }, .now = .{ .hour = 10, .minute = 30 } };

fn dt(y: i32, m: u4, day: u5) PlainDate {
    return .{ .year = y, .month = m, .day = day };
}

fn expectDate(want: PlainDate, text: []const u8, ctx: Context) !void {
    const r = parse(text, ctx) catch |e| {
        std.debug.print("\"{s}\": {t}, want {f}\n", .{ text, e, want });
        return e;
    };
    if (!std.meta.eql(r.date, want)) {
        std.debug.print("\"{s}\": {f}, want {f}\n", .{ text, r.date, want });
        return error.TestExpectedEqual;
    }
}

test "#588: corpus at Wed 2026-12-09 10:30: day words, weekdays, offsets, periods" {
    const cases = [_]struct { []const u8, PlainDate }{
        .{ "today", dt(2026, 12, 9) },
        .{ "Today", dt(2026, 12, 9) },
        .{ "tod", dt(2026, 12, 9) },
        .{ "now", dt(2026, 12, 9) },
        .{ "tomorrow", dt(2026, 12, 10) },
        .{ "tom", dt(2026, 12, 10) },
        .{ "yesterday", dt(2026, 12, 8) },
        .{ "day after tomorrow", dt(2026, 12, 11) },
        .{ "the day after tomorrow", dt(2026, 12, 11) },
        .{ "day before yesterday", dt(2026, 12, 7) },
        .{ "friday", dt(2026, 12, 11) },
        .{ "fri", dt(2026, 12, 11) },
        .{ "wednesday", dt(2026, 12, 16) },
        .{ "monday", dt(2026, 12, 14) },
        .{ "next fri", dt(2026, 12, 18) },
        .{ "next friday", dt(2026, 12, 18) },
        .{ "next monday", dt(2026, 12, 14) },
        .{ "this fri", dt(2026, 12, 11) },
        .{ "this monday", dt(2026, 12, 7) },
        .{ "last friday", dt(2026, 12, 4) },
        .{ "on thursday", dt(2026, 12, 10) },
        .{ "in 3 days", dt(2026, 12, 12) },
        .{ "in a week", dt(2026, 12, 16) },
        .{ "in twelve days", dt(2026, 12, 21) },
        .{ "in 2 months", dt(2027, 2, 9) },
        .{ "+3d", dt(2026, 12, 12) },
        .{ "+ 3 days", dt(2026, 12, 12) },
        .{ "3d", dt(2026, 12, 12) },
        .{ "2w", dt(2026, 12, 23) },
        .{ "1mo", dt(2027, 1, 9) },
        .{ "1y", dt(2027, 12, 9) },
        .{ "3 days ago", dt(2026, 12, 6) },
        .{ "two weeks ago", dt(2026, 11, 25) },
        .{ "a year ago", dt(2025, 12, 9) },
        .{ "next week", dt(2026, 12, 14) },
        .{ "last week", dt(2026, 11, 30) },
        .{ "next month", dt(2027, 1, 1) },
        .{ "last month", dt(2026, 11, 1) },
        .{ "next year", dt(2027, 1, 1) },
        .{ "end of month", dt(2026, 12, 31) },
        .{ "eom", dt(2026, 12, 31) },
        .{ "end of week", dt(2026, 12, 13) },
        .{ "end of year", dt(2026, 12, 31) },
        .{ "mid january", dt(2027, 1, 15) },
        .{ "mid jan 2028", dt(2028, 1, 15) },
    };
    for (cases) |c| try expectDate(c[1], c[0], ref);
}

test "#588: corpus: month names, ordinals, numeric dates, ISO" {
    const cases = [_]struct { []const u8, PlainDate }{
        .{ "12 dec", dt(2026, 12, 12) },
        .{ "dec 12", dt(2026, 12, 12) },
        .{ "12 December 2027", dt(2027, 12, 12) },
        .{ "december 12th, 2027", dt(2027, 12, 12) },
        .{ "12th of december", dt(2026, 12, 12) },
        .{ "9 dec", dt(2026, 12, 9) },
        .{ "8 dec", dt(2027, 12, 8) },
        .{ "1 jan", dt(2027, 1, 1) },
        .{ "sept 3", dt(2027, 9, 3) },
        .{ "dec 2027", dt(2027, 12, 1) },
        .{ "Friday 11 December 2026", dt(2026, 12, 11) },
        .{ "Sat 12 Dec", dt(2026, 12, 12) },
        .{ "3rd friday jan", dt(2027, 1, 15) },
        .{ "2nd tue of march 2027", dt(2027, 3, 9) },
        .{ "the 27th", dt(2026, 12, 27) },
        .{ "27th", dt(2026, 12, 27) },
        .{ "the 5th", dt(2027, 1, 5) },
        .{ "on the 9th", dt(2026, 12, 9) },
        .{ "13/02", dt(2027, 2, 13) },
        .{ "13/02/2027", dt(2027, 2, 13) },
        .{ "02/13/2027", dt(2027, 2, 13) },
        .{ "13.2.2027", dt(2027, 2, 13) },
        .{ "13-2-2027", dt(2027, 2, 13) },
        .{ "5/5", dt(2027, 5, 5) },
        .{ "2027/2/1", dt(2027, 2, 1) },
        .{ "2026-12-09", dt(2026, 12, 9) },
        .{ "20261209", dt(2026, 12, 9) },
        .{ "2027-2-1", dt(2027, 2, 1) },
    };
    for (cases) |c| try expectDate(c[1], c[0], ref);
}

test "#588: what was written and what was filled in" {
    try testing.expectEqual(Written{ .day = true, .month = true }, (try parse("12 dec", ref)).written);
    try testing.expectEqual(Written{ .day = true, .month = true, .year = true }, (try parse("13/02/2027", ref)).written);
    try testing.expectEqual(Written{ .month = true, .year = true }, (try parse("dec 2027", ref)).written);
    try testing.expectEqual(Written{}, (try parse("tomorrow", ref)).written);
    try testing.expectEqual(Grain.day, (try parse("tomorrow", ref)).grain);
    try testing.expectEqual(@as(?PlainTime, null), (try parse("tomorrow", ref)).time);
}

test "#588: numeric dates read only when one reading fits; else the other is offered" {
    const r = try parse("1/2/2027", ref);
    try testing.expectEqual(dt(2027, 2, 1), r.date);
    try testing.expectEqual(@as(?PlainDate, dt(2027, 1, 2)), r.other);
    const r2 = try parse("1/2", ref);
    try testing.expectEqual(dt(2027, 2, 1), r2.date);
    try testing.expectEqual(@as(?PlainDate, dt(2027, 1, 2)), r2.other);
    // One reading, or the same either way: nothing to offer.
    try testing.expectEqual(@as(?PlainDate, null), (try parse("13/02/2027", ref)).other);
    try testing.expectEqual(@as(?PlainDate, null), (try parse("5/5/2027", ref)).other);
    // 31 is no month, and April has no 31st.
    try testing.expectError(error.Unreadable, parse("31/4/2027", ref));
    // The app's order: that one alone.
    var us = ref;
    us.numeric = .mdy;
    const r3 = try parse("1/2/2027", us);
    try testing.expectEqual(dt(2027, 1, 2), r3.date);
    try testing.expectEqual(@as(?PlainDate, null), r3.other);
    try testing.expectError(error.Unreadable, parse("13/02/2027", us));
    var gb = ref;
    gb.numeric = .dmy;
    try testing.expectEqual(@as(?PlainDate, null), (try parse("1/2/2027", gb)).other);
    var iso_order = ref;
    iso_order.numeric = .ymd;
    try expectDate(dt(2027, 2, 1), "27/2/1", iso_order);
}

test "#588: two-digit years: a window by direction, the year written in full" {
    var past = ref;
    past.prefer = .past;
    try expectDate(dt(1974, 2, 13), "13/02/74", past);
    try expectDate(dt(1927, 2, 13), "13/02/27", past);
    try expectDate(dt(2026, 2, 13), "13/02/26", past);
    // Future: 20 years back to 79 ahead (2006 to 2105).
    try expectDate(dt(2074, 2, 13), "13/02/74", ref);
    try expectDate(dt(2027, 2, 13), "13/02/27", ref);
    try expectDate(dt(2006, 2, 13), "13/02/06", ref);
    try expectDate(dt(2105, 2, 13), "13/02/05", ref);
    try expectDate(dt(2027, 12, 12), "12 dec 27", ref);
    // Nearest: 50 back to 49 ahead (1976 to 2075).
    var near = ref;
    near.prefer = .nearest;
    try expectDate(dt(2075, 2, 13), "13/02/75", near);
    try expectDate(dt(1976, 2, 13), "13/02/76", near);
    try testing.expect((try parse("13/02/74", past)).written.year);
}

test "#588: prefer past and nearest for what wasn't written" {
    var past = ref;
    past.prefer = .past;
    try expectDate(dt(2026, 12, 4), "friday", past);
    try expectDate(dt(2025, 12, 12), "12 dec", past);
    try expectDate(dt(2026, 12, 8), "8 dec", past);
    try expectDate(dt(2026, 11, 27), "the 27th", past);
    var near = ref;
    near.prefer = .nearest;
    try expectDate(dt(2026, 12, 7), "monday", near);
    try expectDate(dt(2026, 12, 11), "friday", near);
    try expectDate(dt(2026, 12, 12), "12 dec", near);
    try expectDate(dt(2026, 7, 1), "1 jul", near);
    try expectDate(dt(2027, 6, 1), "1 jun", near);
}

test "#588: times, a date and a time in either order" {
    var ctx = ref;
    ctx.allow_time = true;
    const cases = [_]struct { []const u8, PlainDate, PlainTime }{
        .{ "3pm", dt(2026, 12, 9), .{ .hour = 15 } },
        .{ "3 pm", dt(2026, 12, 9), .{ .hour = 15 } },
        .{ "3:30pm", dt(2026, 12, 9), .{ .hour = 15, .minute = 30 } },
        .{ "15:00", dt(2026, 12, 9), .{ .hour = 15 } },
        .{ "noon", dt(2026, 12, 9), .{ .hour = 12 } },
        // Gone by 10:30: tomorrow's.
        .{ "9am", dt(2026, 12, 10), .{ .hour = 9 } },
        .{ "midnight", dt(2026, 12, 10), .{} },
        .{ "10:30", dt(2026, 12, 9), .{ .hour = 10, .minute = 30 } },
        .{ "12am", dt(2026, 12, 10), .{} },
        .{ "12pm", dt(2026, 12, 9), .{ .hour = 12 } },
        .{ "next fri 3pm", dt(2026, 12, 18), .{ .hour = 15 } },
        .{ "3pm next fri", dt(2026, 12, 18), .{ .hour = 15 } },
        .{ "next fri at 3pm", dt(2026, 12, 18), .{ .hour = 15 } },
        .{ "tomorrow at 10", dt(2026, 12, 10), .{ .hour = 10 } },
        .{ "fri 7pm", dt(2026, 12, 11), .{ .hour = 19 } },
        .{ "dec 12 15:00", dt(2026, 12, 12), .{ .hour = 15 } },
        .{ "12 dec, 9:05", dt(2026, 12, 12), .{ .hour = 9, .minute = 5 } },
        .{ "2026-12-12T09:30", dt(2026, 12, 12), .{ .hour = 9, .minute = 30 } },
        .{ "now", dt(2026, 12, 9), .{ .hour = 10, .minute = 30 } },
    };
    for (cases) |c| {
        const r = parse(c[0], ctx) catch |e| {
            std.debug.print("\"{s}\": {t}\n", .{ c[0], e });
            return e;
        };
        testing.expectEqual(c[1], r.date) catch |e| {
            std.debug.print("\"{s}\": {f}\n", .{ c[0], r.date });
            return e;
        };
        try testing.expectEqual(@as(?PlainTime, c[2]), r.time);
        try testing.expectEqual(Grain.minute, r.grain);
    }
    // Past: today's.
    ctx.prefer = .past;
    try expectDate(dt(2026, 12, 9), "9am", ctx);
    try testing.expect((try parse("3pm", ctx)).written.time);
    try testing.expect(!(try parse("3pm", ctx)).written.day);
    // A date field takes no time.
    try testing.expectError(error.Unreadable, parse("3pm", ref));
    try testing.expectError(error.Unreadable, parse("next fri 3pm", ref));
    try testing.expectError(error.Unreadable, parse("2026-12-12T09:30", ref));
    try testing.expectEqual(@as(?PlainTime, null), (try parse("now", ref)).time);
}

test "#588: negative corpus" {
    try testing.expectError(error.Empty, parse("", ref));
    try testing.expectError(error.Empty, parse("  \t ", ref));
    const long: [max_text + 1]u8 = @splat('a');
    try testing.expectError(error.TooLong, parse(&long, ref));
    var ctx = ref;
    ctx.allow_time = true;
    const bad = [_][]const u8{
        "foo",              "next",            "the",             "in 3",                "3",          "27",
        "32 dec",           "30 feb 2027",     "29 feb 2027",     "13/13",               "0/1",        "1/0/2027",
        "next next fri",    "tomorrow today",  "fri fri",         "12 dec dec",          "25:00",      "13pm",
        "0am",              "3pm 4pm",         "9:60",            "2026-13-01",          "in -3 days", "on",
        ",",                "at",              "the 32nd",        "5th friday feb 2027", "1/2/3",      "1/2/123",
        "12 dec 2027 2028", "fri 13 dec 2026", "3 days later 2",  "end of",              "mid",        "dec",
        "1/2-2027",         "tomorrow 3",      "2026-12-09Z",     "now 3pm",
        "día",
        "12\x00dec",        "1234567890 days", "in 3 fortnights", "this week",           "last",       "the 0th",
        "12:5",
    };
    for (bad) |s| {
        if (parse(s, ctx)) |r| {
            std.debug.print("\"{s}\" read as {f}\n", .{ s, r.date });
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "#588: out of range" {
    try testing.expectError(error.OutOfRange, parse("in 999999999 years", ref));
    try testing.expectError(error.OutOfRange, parse("1 jan 300000", ref));
    const end: Context = .{ .today = calendar.PlainDate.max };
    try testing.expectError(error.OutOfRange, parse("tomorrow", end));
    try testing.expectEqual(calendar.PlainDate.max, (try parse("today", end)).date);
}

test "#588: every weekday with every modifier, from each of the seven weekdays" {
    // Monday 7 December 2026 to Sunday 13 December.
    for (0..7) |k| {
        var ctx = ref;
        ctx.today = dt(2026, 12, 7 + @as(u5, @intCast(k)));
        const week = ctx.today.startOfWeek(.monday);
        for (std.enums.values(Weekday)) |wd| {
            var buf: [32]u8 = undefined;
            const name = @tagName(wd);
            const bare = (try parse(name, ctx)).date;
            const ahead = ctx.today.daysBetween(bare);
            // A bare weekday looks forward, never today.
            try testing.expectEqual(wd, bare.weekday());
            try testing.expect(ahead >= 1 and ahead <= 7);
            // This: this week's; next: next week's; last: last week's.
            const this = (try parse(try std.fmt.bufPrint(&buf, "this {s}", .{name}), ctx)).date;
            try testing.expectEqual(wd, this.weekday());
            try testing.expectEqual(week, this.startOfWeek(.monday));
            const next = (try parse(try std.fmt.bufPrint(&buf, "next {s}", .{name[0..3]}), ctx)).date;
            try testing.expectEqual(wd, next.weekday());
            try testing.expectEqual(7, week.daysBetween(next.startOfWeek(.monday)));
            const last = (try parse(try std.fmt.bufPrint(&buf, "last {s}", .{name}), ctx)).date;
            try testing.expectEqual(wd, last.weekday());
            try testing.expectEqual(-7, week.daysBetween(last.startOfWeek(.monday)));
        }
    }
    // Weeks from Sunday: "this monday" on a Sunday is tomorrow.
    var us = ref;
    us.today = dt(2026, 12, 13);
    us.first_weekday = .sunday;
    try expectDate(dt(2026, 12, 14), "this monday", us);
    try expectDate(dt(2026, 12, 13), "next week", .{ .today = dt(2026, 12, 9), .first_weekday = .sunday });
}

test "#588: edges: month ends, leap days, the year's end" {
    try expectDate(dt(2027, 2, 28), "in 1 month", .{ .today = dt(2027, 1, 31) });
    try expectDate(dt(2028, 2, 29), "1mo", .{ .today = dt(2028, 1, 31) });
    try expectDate(dt(2028, 2, 29), "29 feb", ref);
    try expectDate(dt(2024, 2, 29), "29 feb", .{ .today = ref.today, .prefer = .past });
    try expectDate(dt(2028, 2, 29), "29/2", ref);
    try expectDate(dt(2027, 2, 28), "end of month", .{ .today = dt(2027, 2, 1) });
    try expectDate(dt(2028, 2, 29), "eom", .{ .today = dt(2028, 2, 10) });
    try expectDate(dt(2027, 1, 1), "tomorrow", .{ .today = dt(2026, 12, 31) });
    try expectDate(dt(2027, 1, 4), "next week", .{ .today = dt(2026, 12, 31) });
    try expectDate(dt(2027, 1, 1), "next month", .{ .today = dt(2026, 12, 31) });
    try expectDate(dt(2027, 1, 1), "1 jan", .{ .today = dt(2026, 12, 31) });
    try expectDate(dt(2026, 12, 31), "31 dec", .{ .today = dt(2026, 12, 31) });
    try expectDate(dt(2027, 3, 31), "the 31st", .{ .today = dt(2027, 2, 1) });
    try expectDate(dt(2026, 12, 31), "the 31st", .{ .today = dt(2026, 12, 1) });
    // 23:59 has passed at 23:59:30.
    try expectDate(dt(2026, 12, 10), "23:59", .{ .today = ref.today, .now = .{ .hour = 23, .minute = 59, .second = 30 }, .allow_time = true });
}

test "#588: hostile text: every prefix and byte mutations of the corpus never panic" {
    var ctx = ref;
    ctx.allow_time = true;
    const corpus = [_][]const u8{
        "day after tomorrow",   "next fri 3pm",     "12 December 2027", "3rd friday jan",
        "the 27th",             "13/02/2027",       "2026-12-09",       "in twelve days",
        "two weeks ago",        "mid jan 2028",     "+3d",              "dec 12, 2027 3:30pm",
        "Saturday 12 Dec 2026", "2nd tue of march", "end of month",     "20261209",
        "2026-12-12T09:30",     "tomorrow at 10",   "1/2/27",           "noon",
    };
    const bytes = [_]u8{ 0, ' ', '\t', '0', '9', 'a', 'z', '/', ':', '.', '-', '+', ',', 0x7f, 0x80, 0xff };
    var buf: [max_text + 8]u8 = undefined;
    for (corpus) |s| {
        _ = try parse(s, ctx);
        for (0..s.len + 1) |n| _ = parse(s[0..n], ctx) catch {};
        for (0..s.len) |at| for (bytes) |b| {
            @memcpy(buf[0..s.len], s);
            buf[at] = b;
            _ = parse(buf[0..s.len], ctx) catch {};
            // Inserted, and the rest repeated.
            @memcpy(buf[0..at], s[0..at]);
            buf[at] = b;
            @memcpy(buf[at + 1 .. s.len + 1], s[at..]);
            _ = parse(buf[0 .. s.len + 1], ctx) catch {};
        };
    }
    // Hostile contexts: fields that aren't a day or a time.
    const odd: Context = .{ .today = .{ .year = std.math.maxInt(i32), .month = 15, .day = 31 }, .now = .{ .hour = 31, .minute = 63 }, .allow_time = true };
    for (corpus) |s| _ = parse(s, odd) catch {};
    // Long runs of what loops look at.
    for ([_][]const u8{ "1/", "next ", "9", "a", "+", "the " }) |unit| {
        var n: usize = 0;
        while (n + unit.len <= max_text) : (n += unit.len) @memcpy(buf[n..][0..unit.len], unit);
        _ = parse(buf[0..n], ctx) catch {};
    }
}

test "review of #588: near the range's ends, weeks and months are counted from today, not a clamped start" {
    const lo = PlainDate.min; // a Monday
    var c: Context = .{ .today = lo, .first_weekday = .tuesday };
    // This week, from Tuesday: lo is its last day but one.
    try testing.expectError(error.OutOfRange, parse("this tuesday", c));
    try testing.expectEqual(Weekday.tuesday, (try parse("next tuesday", c)).date.weekday());
    try testing.expectEqual(@as(u5, 1), (try parse("next month", c)).date.day);
    c = .{ .today = PlainDate.max };
    try testing.expectError(error.OutOfRange, parse("end of month", c));
    try testing.expectError(error.OutOfRange, parse("end of week", c));
    try testing.expectError(error.OutOfRange, parse("1 jan", c));
    try testing.expectError(error.OutOfRange, parse("+275761-01-01", ref));
    // In range at the top: read.
    try expectDate(dt(275760, 1, 1), "1 jan 275760", ref);
    try expectDate(dt(275760, 9, 13), "13/09/275760", ref);
    try expectDate(dt(275760, 9, 15 - 2), "13 sep 275760", ref);
    try testing.expectError(error.OutOfRange, parse("14 sep 275760", ref));
}

test "review of #588: every context at the range's ends: this, next and last give their weekday, next month a first" {
    const days = [_]PlainDate{ PlainDate.min, PlainDate.max, (PlainDate.fromEpochDays(PlainDate.min.epochDays() + 3) catch unreachable), (PlainDate.fromEpochDays(PlainDate.max.epochDays() - 3) catch unreachable), ref.today };
    var buf: [32]u8 = undefined;
    for (days) |today| for (std.enums.values(Prefer)) |prefer| for (std.enums.values(Weekday)) |first| for ([_]?NumericOrder{ null, .dmy, .mdy, .ymd }) |numeric| {
        const c: Context = .{ .today = today, .now = .{ .hour = 12 }, .first_weekday = first, .prefer = prefer, .numeric = numeric, .allow_time = true };
        for (std.enums.values(Weekday)) |wd| for ([_][]const u8{ "this", "next", "last", "" }) |m| {
            const text = try std.fmt.bufPrint(&buf, "{s} {s}", .{ m, @tagName(wd) });
            if (parse(text, c)) |r| try testing.expectEqual(wd, r.date.weekday()) else |e| try testing.expectEqual(error.OutOfRange, e);
        };
        for ([_][]const u8{ "next month", "last month", "next year" }) |text| {
            if (parse(text, c)) |r| try testing.expectEqual(@as(u5, 1), r.date.day) else |e| try testing.expectEqual(error.OutOfRange, e);
        }
        if (parse("end of month", c)) |r| try testing.expectEqual(r.date.daysInMonth(), r.date.day) else |e| try testing.expectEqual(error.OutOfRange, e);
        if (parse("end of week", c)) |r| try testing.expectEqual(@as(Weekday, @fromBackingInt(@intCast((@as(u8, @backingInt(first)) + 6) % 7))), r.date.weekday()) else |e| try testing.expectEqual(error.OutOfRange, e);
        _ = parse("1/2", c) catch {};
        _ = parse("3rd friday jan", c) catch {};
        _ = parse("the 31st", c) catch {};
    };
}

test "review of #588: weeks from Sunday and Saturday: this, next and last are those weeks'" {
    for ([_]Weekday{ .sunday, .saturday }) |first| for (0..7) |k| {
        var c = ref;
        c.first_weekday = first;
        c.today = dt(2026, 12, 7 + @as(u5, @intCast(k)));
        const week = c.today.startOfWeek(first);
        for (std.enums.values(Weekday)) |wd| {
            var buf: [32]u8 = undefined;
            const this = (try parse(try std.fmt.bufPrint(&buf, "this {t}", .{wd}), c)).date;
            try testing.expectEqual(week, this.startOfWeek(first));
            const next = (try parse(try std.fmt.bufPrint(&buf, "next {t}", .{wd}), c)).date;
            try testing.expectEqual(7, week.daysBetween(next.startOfWeek(first)));
            const last = (try parse(try std.fmt.bufPrint(&buf, "last {t}", .{wd}), c)).date;
            try testing.expectEqual(-7, week.daysBetween(last.startOfWeek(first)));
            try testing.expectEqual(wd, last.weekday());
        }
    };
}

test "review of #588: a weekday before a numeric date picks the reading it names" {
    const r = try parse("sat 1/2/2027", ref);
    try testing.expectEqual(dt(2027, 1, 2), r.date);
    try testing.expectEqual(@as(?PlainDate, null), r.other);
    const m = try parse("mon 1/2/2027", ref);
    try testing.expectEqual(dt(2027, 2, 1), m.date);
    try testing.expectEqual(@as(?PlainDate, null), m.other);
    try expectDate(dt(2027, 8, 13), "friday the 13th", .{ .today = dt(2027, 8, 1) });
    try testing.expectError(error.Unreadable, parse("thursday the 13th", .{ .today = dt(2027, 8, 1), .prefer = .future }));
}

test "review of #588: ISO with an offset or a zone is refused; seconds are dropped to the minute" {
    var c = ref;
    c.allow_time = true;
    for ([_][]const u8{ "2026-12-09T10:00Z", "2026-12-09T10:00+01:00", "2026-12-09[Europe/Paris]" }) |s| try testing.expectError(error.Unreadable, parse(s, c));
    const r = try parse("2026-12-12T09:30:15.5", c);
    try testing.expectEqual(@as(?PlainTime, .{ .hour = 9, .minute = 30 }), r.time);
}

test "review of #588: stray words: \"on\" only before a date, a comma only between parts, \"the\" only before an ordinal; now never with a time" {
    var c = ref;
    c.allow_time = true;
    for ([_][]const u8{ "tomorrow ,", "on on friday", ", 12 dec", "tomorrow on", "the 5 days", "the 13/02", "the 3 weeks ago", "on 3pm" }) |s| {
        if (parse(s, c)) |_| {
            std.debug.print("read \"{s}\"\n", .{s});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    try expectDate(dt(2026, 12, 11), "on friday", c);
    try expectDate(dt(2026, 12, 12), "12 dec, 3pm", c);
    c.now = null;
    try testing.expectError(error.Unreadable, parse("now 3pm", c));
    // A hostile now isn't passed on.
    c.now = .{ .hour = 31, .minute = 63 };
    const r = try parse("now", c);
    try testing.expect(r.time == null or r.time.?.hour <= 23);
}

test "review of #589: a fifth weekday of February is looked for over a whole 400-year cycle" {
    // The next 5th Tuesday of February after 2028-03-01 is 29 February 2056.
    try expectDate(dt(2056, 2, 29), "5th tuesday feb", .{ .today = dt(2028, 3, 1), .prefer = .future });
    try expectDate(dt(2028, 2, 29), "5th tuesday feb", .{ .today = dt(2028, 3, 1), .prefer = .past });
}

test "review of #589: each numeric reading is tried before a range error" {
    // 9 October 275760 is past the range, 10 September isn't.
    try expectDate(dt(275760, 9, 10), "9/10/275760", ref);
    try expectDate(dt(275760, 9, 10), "10/9/275760", ref);
    try testing.expectError(error.OutOfRange, parse("10/10/275760", ref));
}
