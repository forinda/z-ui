// SPDX-License-Identifier: MIT

//! Ranges and durations as people read them: "3 – 5 Jan 2026",
//! "9:00 – 11:30 AM", "1 hour, 30 minutes", "1:30:00".
//!
//! `formatRange` writes two values of one type once, by CLDR's interval
//! rule: find the greatest field that differs at the precision shown
//! (year, month, day, AM/PM, then the time) and write the fields above
//! it once, those at or below it for each end: "3 – 5 Jan 2026",
//! "3 Jan – 5 Feb 2026", "30 Dec 2025 – 5 Jan 2026", "3 Jan 2026,
//! 09:00 – 11:30". The fields of a pattern decide it, so any style or
//! `Fields` works, in any order a language writes. Two values equal at
//! the precision shown are written once. Three rules after ICU's
//! English data: the hours, minutes and seconds go together ("09:00 –
//! 09:30", never "09:00 – 30"); a numeric date is written whole at both
//! ends ("03/01/2026 – 05/01/2026"); a weekday keeps its month ("Saturday
//! 3 January – Monday 5 January 2026"), as Node 26's en-GB `formatRange`
//! writes them. An end at midnight, shown
//! without its time, is exclusive and counts as the day before
//! (Android's `formatDateRange`): 10 Nov 00:00 to 12 Nov 00:00 is "10 –
//! 11 Nov". The ends are written as given, the later first if so.
//!
//! The joiner is an en dash with spaces (`.dash`, the GNOME HIG's
//! ranges) where text is drawn, and " to " (`.to`) in a node's
//! description: screen readers may read a dash as "hyphen" or nothing
//! (Atlassian, GOV.UK's "10am to 11am"). The words are `Names.range`.
//!
//! `formatDuration` writes a `Duration` as `Intl.DurationFormat` does
//! in English: "1 hour, 30 minutes" (`long`), "1 hr, 30 min" (`short`),
//! "1h 30m" (`narrow`), "1:30:00" (`digital`, days and longer in short
//! words before it: "1 day, 1:30:00"); units that are zero left out of
//! the word styles, a negative duration with one minus in front ("-1
//! hr, 30 min"). Nothing is balanced: 90 minutes is "90 minutes". A
//! duration's nanoseconds are written as milliseconds, microseconds and
//! nanoseconds in words, as seconds' fraction in `digital`. Nothing
//! allocates.
//!
//! #798: a locale's words (`zui.cldr`): its interval fallback as the
//! joiner, its duration units by plural category (`zui.plural`), joined
//! by its unit lists (the pair's own, and the end's: "und" before the
//! last unit).
//!
//! ponytail: no parts (`formatRangeToParts`), no digit grouping ("1000
//! hours"); ranges join by the language's fallback alone, not CLDR's
//! interval patterns per field ("3.–5. Dez."), and `to` is that dash too
//! outside English.
//!
//! Spec: https://www.unicode.org/reports/tr35/tr35-dates.html#intervalFormats,
//! https://tc39.es/proposal-intl-duration-format/,
//! https://developer.android.com/reference/android/text/format/DateUtils,
//! https://developer.gnome.org/hig/guidelines/typography.html

const std = @import("std");
const calendar = @import("calendar.zig");
const fmt = @import("format.zig");
const plural = @import("../core/plural.zig");
const Duration = calendar.Duration;
const Names = fmt.Names;
const Value = fmt.Value;
const Token = fmt.Token;
const PlainDate = calendar.PlainDate;
const PlainTime = calendar.PlainTime;

/// What joins a range's ends: an en dash where drawn, "to" for screen
/// readers (a node's description).
pub const Joiner = enum { dash, to };

/// How a `Duration` is written: "1 hour, 30 minutes", "1 hr, 30 min",
/// "1h 30m", "1:30:00".
pub const DurationStyle = enum { long, short, narrow, digital };

/// A duration unit's written forms: `{0}` is the count.
pub const UnitForms = struct {
    one: []const u8,
    other: []const u8,
    /// #798: the other plural categories a language has (null: `other`'s).
    zero: ?[]const u8 = null,
    two: ?[]const u8 = null,
    few: ?[]const u8 = null,
    many: ?[]const u8 = null,

    /// The form for `category`.
    pub fn of(f: UnitForms, category: plural.Category) []const u8 {
        return switch (category) {
            .one => f.one,
            .zero => f.zero orelse f.other,
            .two => f.two orelse f.other,
            .few => f.few orelse f.other,
            .many => f.many orelse f.other,
            .other => f.other,
        };
    }
};

/// The units words are written in, years first.
pub const DurationUnit = enum { years, months, weeks, days, hours, minutes, seconds, milliseconds, microseconds, nanoseconds };

/// A language's words for ranges and durations (CLDR's interval
/// fallback and `durationUnit`/`unit` data), in `Names.range`.
pub const Words = struct {
    /// Per `Joiner`: " – " and " to ".
    joiners: [2][]const u8,
    /// Per `DurationUnit`, per style (long, short, narrow).
    units: [10][3]UnitForms,
    /// Between units, per style (long, short, narrow).
    lists: [3][]const u8,
    /// #798: between two units alone, and before the last of more, per
    /// style (CLDR's unit lists' `2` and `end`); null: `lists`.
    lists_two: ?[3][]const u8 = null,
    lists_end: ?[3][]const u8 = null,
    /// #798: the language's plural rules (`zui.plural`); null: English's.
    plural: ?[]const plural.Rule = null,
    /// Between a digital duration's hours, minutes and seconds.
    time_separator: []const u8,
    /// Before seconds' fraction.
    decimal: []const u8,
};

/// English (CLDR's en, as `Intl.DurationFormat` writes it).
pub const english: Words = .{
    .joiners = .{ " \u{2013} ", " to " },
    .units = .{
        .{ .{ .one = "{0} year", .other = "{0} years" }, .{ .one = "{0} yr", .other = "{0} yrs" }, .{ .one = "{0}y", .other = "{0}y" } },
        .{ .{ .one = "{0} month", .other = "{0} months" }, .{ .one = "{0} mth", .other = "{0} mths" }, .{ .one = "{0}m", .other = "{0}m" } },
        .{ .{ .one = "{0} week", .other = "{0} weeks" }, .{ .one = "{0} wk", .other = "{0} wks" }, .{ .one = "{0}w", .other = "{0}w" } },
        .{ .{ .one = "{0} day", .other = "{0} days" }, .{ .one = "{0} day", .other = "{0} days" }, .{ .one = "{0}d", .other = "{0}d" } },
        .{ .{ .one = "{0} hour", .other = "{0} hours" }, .{ .one = "{0} hr", .other = "{0} hr" }, .{ .one = "{0}h", .other = "{0}h" } },
        .{ .{ .one = "{0} minute", .other = "{0} minutes" }, .{ .one = "{0} min", .other = "{0} min" }, .{ .one = "{0}m", .other = "{0}m" } },
        .{ .{ .one = "{0} second", .other = "{0} seconds" }, .{ .one = "{0} sec", .other = "{0} sec" }, .{ .one = "{0}s", .other = "{0}s" } },
        .{ .{ .one = "{0} millisecond", .other = "{0} milliseconds" }, .{ .one = "{0} ms", .other = "{0} ms" }, .{ .one = "{0}ms", .other = "{0}ms" } },
        .{ .{ .one = "{0} microsecond", .other = "{0} microseconds" }, .{ .one = "{0} \u{3bc}s", .other = "{0} \u{3bc}s" }, .{ .one = "{0}\u{3bc}s", .other = "{0}\u{3bc}s" } },
        .{ .{ .one = "{0} nanosecond", .other = "{0} nanoseconds" }, .{ .one = "{0} ns", .other = "{0} ns" }, .{ .one = "{0}ns", .other = "{0}ns" } },
    },
    .lists = .{ ", ", ", ", " " },
    .time_separator = ":",
    .decimal = ".",
};

/// `a` to `b` (both a `PlainDate`, `PlainTime`, `PlainDateTime` or
/// `ZonedDateTime`, of one type), their shared fields written once, by
/// `opts` as `format` takes them; `joiner` between the ends. Equal at
/// the precision shown: `a` alone. Nothing allocates.
pub fn formatRange(w: *std.Io.Writer, a: anytype, b: @TypeOf(a), opts: fmt.Options(@TypeOf(a)), joiner: Joiner) fmt.Error!void {
    const V = @TypeOf(a);
    const k = comptime fmt.kindOf(V);
    const names = opts.names;
    const va = fmt.valueOf(a);
    var vb = fmt.valueOf(b);

    // What the pattern shows; the time letters don't depend on the year.
    var shows_time = false;
    var weekday = false;
    var numeric_month = false;
    var p = try fmt.plan(V, opts, false);
    var t: fmt.Tokens = .init(p);
    while (try t.next()) |tok| switch (tok) {
        .literal => {},
        .field => |f| switch (level(f.letter)) {
            2, 3 => shows_time = true,
            else => {},
        },
    };
    // An end at midnight shown without its time is exclusive: the day
    // before (Android).
    // ponytail: midnight, not the zone's start of day: an end at 01:00
    // where a zone's day starts then (a change at midnight, Santiago)
    // isn't taken as exclusive; compare with `startOfDay` if it matters.
    if (k.date and k.time and !shows_time) {
        const ad = va.date.?;
        const bd = vb.date.?;
        if (std.meta.eql(vb.time.?, PlainTime{}) and bd.epochDays() > ad.epochDays())
            vb.date = PlainDate.fromEpochDays(bd.epochDays() - 1) catch bd;
    }
    // This year left out only when both ends are in it.
    if (k.date) if (opts.omit_current_year) |today| {
        const y = today.clamped().year;
        if (va.date.?.year == y and vb.date.?.year == y) p = try fmt.plan(V, opts, true);
    };
    t = .init(p);
    while (try t.next()) |tok| switch (tok) {
        .literal => {},
        .field => |f| if (f.letter == 'E') {
            weekday = true;
        } else if (f.letter == 'M' or f.letter == 'L') {
            numeric_month = (if (p.adjust.month != 0) p.adjust.month else f.count) <= 2;
        },
    };

    // The greatest field that differs, at the precision shown.
    var greatest: u8 = 0;
    t = .init(p);
    while (try t.next()) |tok| switch (tok) {
        .literal => {},
        .field => |f| if (differs(f.letter, f.count, va, vb)) {
            greatest = @max(greatest, level(f.letter));
        },
    };
    var sink: fmt.Sink = .{ .w = w };
    if (greatest == 0) {
        t = .init(p);
        while (try t.next()) |tok| try emitTo(&sink, tok, va, names, p.adjust);
        return;
    }
    // A weekday keeps its month; a numeric date is written whole (as
    // Node 26's en-GB `formatRange`).
    if (greatest == day_level and weekday) greatest = month_level;
    if (greatest >= day_level and greatest < year_level and numeric_month) greatest = year_level;

    // The span from the first field at or below it to the last is
    // written for each end; what's around it once.
    var first: usize = std.math.maxInt(usize);
    var last: usize = 0;
    var n: usize = 0;
    t = .init(p);
    while (try t.next()) |tok| : (n += 1) switch (tok) {
        .literal => {},
        .field => |f| if (level(f.letter) <= greatest) {
            first = @min(first, n);
            last = n;
        },
    };
    t = .init(p);
    n = 0;
    while (try t.next()) |tok| : (n += 1) {
        if (n > last) break;
        try emitTo(&sink, tok, va, names, p.adjust);
    }
    try w.writeAll(names.range.joiners[@backingInt(joiner)]);
    t = .init(p);
    n = 0;
    while (try t.next()) |tok| : (n += 1) {
        if (n >= first) try emitTo(&sink, tok, vb, names, p.adjust);
    }
}

const year_level = 6;
const month_level = 5;
const day_level = 4;

/// A field letter's place in CLDR's order of greatest difference: the
/// zone (7) above the year, then month, day, AM/PM, and the time (2) as
/// one; 0 for a letter that isn't a field (the pattern then fails).
fn level(letter: u8) u8 {
    return switch (letter) {
        'z', 'O', 'X', 'x' => 7,
        'y', 'u' => year_level,
        'M', 'L' => month_level,
        'd', 'E' => day_level,
        'a' => 3,
        'h', 'H', 'K', 'k', 'm', 's', 'S' => 2,
        else => 0,
    };
}

/// Whether the two values differ in what `count` of `letter` shows.
fn differs(letter: u8, count: usize, a: Value, b: Value) bool {
    switch (level(letter)) {
        7 => {
            const za = a.zone orelse return false;
            const zb = b.zone orelse return false;
            // Offsets are written to the minute; `z` may write the name.
            if (fmt.roundedToMinute(za.offset_s) != fmt.roundedToMinute(zb.offset_s)) return true;
            return letter == 'z' and count <= 3 and !std.mem.eql(u8, za.abbreviation, zb.abbreviation);
        },
        year_level, month_level, day_level => {
            const da = a.date orelse return false;
            const db = b.date orelse return false;
            return switch (letter) {
                'y', 'u' => da.year != db.year,
                'M', 'L' => da.month != db.month,
                'd' => da.day != db.day,
                else => da.weekday() != db.weekday(),
            };
        },
        2, 3 => {
            const ta = a.time orelse return false;
            const tb = b.time orelse return false;
            return switch (letter) {
                'a' => (ta.hour >= 12) != (tb.hour >= 12),
                'h', 'H', 'K', 'k' => ta.hour != tb.hour,
                'm' => ta.minute != tb.minute,
                's' => ta.second != tb.second,
                else => blk: {
                    // The first `count` digits, as written.
                    const step = std.math.pow(u32, 10, @intCast(9 - @min(count, 9)));
                    break :blk ta.nanosecond / step != tb.nanosecond / step;
                },
            };
        },
        else => return false,
    }
}

fn emitTo(sink: *fmt.Sink, tok: Token, v: Value, names: *const Names, adjust: fmt.Adjust) fmt.Error!void {
    fmt.emit(sink, tok, v, names, adjust) catch |e| return switch (e) {
        error.NoSpaceLeft => unreachable, // a writer, not parts
        else => |x| x,
    };
}

/// `d` in `style`'s words (or digits, `digital`); `error.MixedSigns`
/// for a duration whose fields don't share a sign. Nothing allocates.
pub fn formatDuration(w: *std.Io.Writer, d: Duration, style: DurationStyle, names: *const Names) (std.Io.Writer.Error || error{MixedSigns})!void {
    const words = &names.range;
    const negative = try d.sign() < 0;
    const ns = @abs(d.nanoseconds);
    const counts = [10]u64{ @abs(d.years), @abs(d.months), @abs(d.weeks), @abs(d.days), @abs(d.hours), @abs(d.minutes), @abs(d.seconds), ns / 1_000_000, ns / 1000 % 1000, ns % 1000 };
    // Digital: days and longer in short words, then the clock.
    const worded: usize = if (style == .digital) 4 else counts.len;
    const s: usize = switch (style) {
        .long => 0,
        .short, .digital => 1,
        .narrow => 2,
    };
    var written = false;
    // #798: how many units are written, for the list's two and end.
    var shown: usize = 0;
    for (counts[0..worded]) |n| shown += @intFromBool(n != 0);
    if (style == .digital) shown += 1; // the clock is the last
    var place: usize = 0;
    for (counts[0..worded], 0..) |n, u| {
        if (n == 0) continue;
        if (written) try w.writeAll(separator(words, s, place, shown)) else if (negative) try w.writeAll("-");
        try unit(w, words.units[u][s], n, words.plural);
        written = true;
        place += 1;
    }
    if (style == .digital) {
        if (written) try w.writeAll(separator(words, s, place, shown)) else if (negative) try w.writeAll("-");
        // Seconds and nanoseconds together: nanoseconds needn't be under
        // a second.
        const total: u128 = @as(u128, counts[6]) * std.time.ns_per_s + ns;
        try w.print("{d}{s}{d:0>2}{s}{d:0>2}", .{ counts[4], words.time_separator, counts[5], words.time_separator, total / std.time.ns_per_s });
        const frac = total % std.time.ns_per_s;
        if (frac != 0) {
            var buf: [9]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d:0>9}", .{frac}) catch unreachable; // under 10^9
            try w.print("{s}{s}", .{ words.decimal, std.mem.trimEnd(u8, text, "0") });
        }
        return;
    }
    // Zero: the smallest unit a person reads, seconds.
    if (!written) try unit(w, words.units[@backingInt(DurationUnit.seconds)][s], 0, words.plural);
}

/// What goes before the unit at `place` (from 1) of `shown`: the pair's
/// own between two, the end's before the last of more, else the middle.
fn separator(words: *const Words, s: usize, place: usize, shown: usize) []const u8 {
    // Two units: the pair's own, else the middle's (never the end's).
    if (shown == 2) return if (words.lists_two) |t| t[s] else words.lists[s];
    if (place + 1 == shown) if (words.lists_end) |e| return e[s];
    return words.lists[s];
}

/// `n` in a unit's form; `{0}` is the count, a form without one is
/// written as it is.
fn unit(w: *std.Io.Writer, forms: UnitForms, n: u64, rules: ?[]const plural.Rule) std.Io.Writer.Error!void {
    const pattern = forms.of(@import("relative.zig").categoryOf(rules, n));
    const i = std.mem.indexOf(u8, pattern, "{0}") orelse return w.writeAll(pattern);
    try w.writeAll(pattern[0..i]);
    try w.print("{d}", .{n});
    try w.writeAll(pattern[i + 3 ..]);
}

const testing = std.testing;
const PlainDateTime = calendar.PlainDateTime;
const ZonedDateTime = @import("zone.zig").ZonedDateTime;
const Zone = @import("zone.zig").Zone;

fn ymd(y: i32, m: u4, d: u5) PlainDate {
    return .{ .year = y, .month = m, .day = d };
}

fn hm(h: u5, m: u6) PlainTime {
    return .{ .hour = h, .minute = m };
}

fn at(date: PlainDate, h: u5, m: u6) PlainDateTime {
    return .{ .date = date, .time = hm(h, m) };
}

fn expectRange(expected: []const u8, a: anytype, b: @TypeOf(a), opts: fmt.Options(@TypeOf(a)), joiner: Joiner) !void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try formatRange(&w, a, b, opts, joiner);
    try testing.expectEqualStrings(expected, w.buffered());
}

fn expectDuration(expected: []const u8, d: Duration, style: DurationStyle) !void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try formatDuration(&w, d, style, &fmt.english);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "#587: date ranges by the greatest differing field, as a table (checked against Node 26's en-GB formatRange)" {
    const D = fmt.Options(PlainDate);
    const cases = [_]struct { PlainDate, PlainDate, D, []const u8 }{
        // Day, month, year, at medium.
        .{ ymd(2026, 1, 3), ymd(2026, 1, 5), .{}, "3 \u{2013} 5 Jan 2026" },
        .{ ymd(2026, 1, 3), ymd(2026, 2, 5), .{}, "3 Jan \u{2013} 5 Feb 2026" },
        .{ ymd(2025, 12, 30), ymd(2026, 1, 5), .{}, "30 Dec 2025 \u{2013} 5 Jan 2026" },
        // Equal: one date.
        .{ ymd(2026, 1, 3), ymd(2026, 1, 3), .{}, "3 Jan 2026" },
        // Long: the month in words.
        .{ ymd(2026, 1, 3), ymd(2026, 1, 5), .{ .date = .long }, "3 \u{2013} 5 January 2026" },
        // A weekday keeps its month.
        .{ ymd(2026, 1, 3), ymd(2026, 1, 5), .{ .date = .full }, "Saturday 3 January \u{2013} Monday 5 January 2026" },
        .{ ymd(2026, 1, 3), ymd(2026, 2, 5), .{ .date = .full }, "Saturday 3 January \u{2013} Thursday 5 February 2026" },
        // Numeric dates whole at both ends.
        .{ ymd(2026, 1, 3), ymd(2026, 1, 5), .{ .date = .short }, "03/01/2026 \u{2013} 05/01/2026" },
        .{ ymd(2026, 1, 3), ymd(2026, 1, 3), .{ .date = .short }, "03/01/2026" },
        // Equal at the precision shown: a month.
        .{ ymd(2026, 1, 3), ymd(2026, 1, 25), .{ .fields = .{ .month = .short, .year = .numeric } }, "Jan 2026" },
        .{ ymd(2026, 1, 3), ymd(2026, 3, 25), .{ .fields = .{ .month = .short, .year = .numeric } }, "Jan \u{2013} Mar 2026" },
        .{ ymd(2025, 1, 3), ymd(2026, 3, 25), .{ .fields = .{ .year = .numeric } }, "2025 \u{2013} 2026" },
        // This year left out only when both ends are in it.
        .{ ymd(2026, 1, 3), ymd(2026, 1, 5), .{ .omit_current_year = ymd(2026, 12, 9) }, "3 \u{2013} 5 Jan" },
        .{ ymd(2026, 12, 30), ymd(2027, 1, 5), .{ .omit_current_year = ymd(2026, 12, 9) }, "30 Dec 2026 \u{2013} 5 Jan 2027" },
        // Written as given, the later first too.
        .{ ymd(2026, 1, 5), ymd(2026, 1, 3), .{}, "5 \u{2013} 3 Jan 2026" },
    };
    for (cases) |c| try expectRange(c[3], c[0], c[1], c[2], .dash);
}

test "#587: the joiner is an en dash where drawn and \"to\" for screen readers" {
    try expectRange("3 to 5 Jan 2026", ymd(2026, 1, 3), ymd(2026, 1, 5), .{}, .to);
    try expectRange("3 Jan to 5 Feb 2026", ymd(2026, 1, 3), ymd(2026, 2, 5), .{}, .to);
    try expectRange("09:00 to 11:30", hm(9, 0), hm(11, 30), .{}, .to);
    try expectRange("3 Jan 2026", ymd(2026, 1, 3), ymd(2026, 1, 3), .{}, .to);
    try expectRange("9:00 AM to 1:30 PM", hm(9, 0), hm(13, 30), .{ .clock = .h12 }, .to);
    try expectRange("3 Jan 2026, 09:00 to 5 Jan 2026, 11:30", at(ymd(2026, 1, 3), 9, 0), at(ymd(2026, 1, 5), 11, 30), .{ .date = .medium, .time = .short }, .to);
}

test "#587: time ranges: hours, minutes and seconds together, AM/PM once when shared" {
    const T = fmt.Options(PlainTime);
    const cases = [_]struct { PlainTime, PlainTime, T, []const u8 }{
        .{ hm(9, 0), hm(11, 30), .{}, "09:00 \u{2013} 11:30" },
        .{ hm(9, 0), hm(9, 30), .{}, "09:00 \u{2013} 09:30" },
        .{ hm(9, 0), hm(9, 0), .{}, "09:00" },
        // Seconds not shown: equal.
        .{ .{ .hour = 9, .second = 5 }, .{ .hour = 9, .second = 40 }, .{}, "09:00" },
        .{ .{ .hour = 9, .second = 5 }, .{ .hour = 9, .second = 40 }, .{ .time = .medium }, "09:00:05 \u{2013} 09:00:40" },
        .{ hm(9, 0), hm(11, 30), .{ .clock = .h12 }, "9:00 \u{2013} 11:30 AM" },
        .{ hm(9, 0), hm(13, 30), .{ .clock = .h12 }, "9:00 AM \u{2013} 1:30 PM" },
        // 9 AM and 9 PM differ by AM/PM alone.
        .{ hm(9, 0), hm(21, 0), .{ .clock = .h12 }, "9:00 AM \u{2013} 9:00 PM" },
        .{ hm(9, 0), hm(9, 40), .{ .fields = .{ .hour = true } }, "09" },
    };
    for (cases) |c| try expectRange(c[3], c[0], c[1], c[2], .dash);
}

test "#587: date and time ranges; an exclusive end at midnight, shown without its time, is the day before" {
    const DT = fmt.Options(PlainDateTime);
    const nov = ymd(2026, 11, 10);
    const cases = [_]struct { PlainDateTime, PlainDateTime, DT, []const u8 }{
        .{ at(ymd(2026, 1, 3), 9, 0), at(ymd(2026, 1, 3), 11, 30), .{ .date = .medium, .time = .short }, "3 Jan 2026, 09:00 \u{2013} 11:30" },
        .{ at(ymd(2026, 1, 3), 9, 0), at(ymd(2026, 1, 5), 11, 30), .{ .date = .medium, .time = .short }, "3 Jan 2026, 09:00 \u{2013} 5 Jan 2026, 11:30" },
        .{ at(ymd(2026, 1, 3), 9, 0), at(ymd(2026, 1, 3), 9, 0), .{ .date = .medium, .time = .short }, "3 Jan 2026, 09:00" },
        .{ at(ymd(2026, 1, 3), 9, 0), at(ymd(2026, 1, 3), 11, 30), .{ .date = .long, .time = .short }, "3 January 2026 at 09:00 \u{2013} 11:30" },
        // Midnight ends, the time not shown: exclusive.
        .{ at(nov, 0, 0), at(ymd(2026, 11, 12), 0, 0), .{ .date = .medium }, "10 \u{2013} 11 Nov 2026" },
        .{ at(nov, 0, 0), at(ymd(2026, 11, 11), 0, 0), .{ .date = .medium }, "10 Nov 2026" },
        .{ at(ymd(2026, 12, 30), 0, 0), at(ymd(2027, 1, 1), 0, 0), .{ .date = .medium }, "30 \u{2013} 31 Dec 2026" },
        .{ at(nov, 0, 0), at(ymd(2026, 12, 1), 0, 0), .{ .fields = .{ .month = .long, .year = .numeric } }, "November 2026" },
        // Not midnight, or the time shown, or the same day: as they are.
        .{ at(nov, 0, 0), at(ymd(2026, 11, 12), 0, 1), .{ .date = .medium }, "10 \u{2013} 12 Nov 2026" },
        .{ at(nov, 0, 0), at(ymd(2026, 11, 12), 0, 0), .{ .date = .medium, .time = .short }, "10 Nov 2026, 00:00 \u{2013} 12 Nov 2026, 00:00" },
        .{ at(nov, 0, 0), at(nov, 0, 0), .{ .date = .medium }, "10 Nov 2026" },
        // This year left out once the end is the day before.
        .{ at(ymd(2026, 12, 30), 0, 0), at(ymd(2027, 1, 1), 0, 0), .{ .date = .medium, .omit_current_year = ymd(2026, 12, 9) }, "30 \u{2013} 31 Dec" },
        // An end before its start isn't moved.
        .{ at(ymd(2026, 11, 12), 9, 0), at(nov, 0, 0), .{ .date = .medium }, "12 \u{2013} 10 Nov 2026" },
    };
    for (cases) |c| try expectRange(c[3], c[0], c[1], c[2], .dash);
}

test "#587: zoned ranges: the zone written once when shared, both ends whole when it differs" {
    const utc = Zone.fixed(0);
    const plus3 = Zone.fixed(3 * 3600);
    const a = try ZonedDateTime.fromLocal(at(ymd(2026, 1, 3), 9, 0), &utc, .compatible);
    const b = try ZonedDateTime.fromLocal(at(ymd(2026, 1, 3), 11, 30), &utc, .compatible);
    const c = try ZonedDateTime.fromLocal(at(ymd(2026, 1, 3), 11, 30), &plus3, .compatible);
    const f: fmt.Fields(ZonedDateTime) = .{ .hour = true, .minute = true, .zone = .offset };
    try expectRange("09:00 \u{2013} 11:30 UTC", a, b, .{ .fields = f }, .dash);
    try expectRange("09:00 UTC \u{2013} 11:30 UTC+3", a, c, .{ .fields = f }, .dash);
}

test "#587: field values that aren't a date or time are written safely" {
    const bad: PlainDate = .{ .year = std.math.maxInt(i32), .month = 15, .day = 0 };
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try formatRange(&w, bad, ymd(2026, 1, 5), .{}, .dash);
    try formatRange(&w, at(bad, 0, 0), .{ .date = bad, .time = .{ .hour = 31, .minute = 63, .second = 63, .nanosecond = std.math.maxInt(u30) } }, .{ .date = .medium }, .to);
    try formatRange(&w, PlainTime{ .hour = 31 }, PlainTime{}, .{ .clock = .h12 }, .dash);
    // A broken pattern in the app's own names is an error, never a panic.
    var names = fmt.english;
    for ([_][]const u8{ "'x'", "d", "", "y" }) |pat| {
        names.time_patterns[1][3] = pat;
        w = .fixed(&buf);
        formatRange(&w, PlainTime{}, PlainTime{ .hour = 3 }, .{ .names = &names }, .dash) catch {};
    }
    names = fmt.english;
    names.date_patterns[2] = "d 'MMM";
    w = .fixed(&buf);
    try testing.expectError(error.InvalidPattern, formatRange(&w, ymd(2026, 1, 3), ymd(2026, 1, 5), .{ .names = &names }, .dash));
    // The writer running out of room is its error.
    var small: [4]u8 = undefined;
    w = .fixed(&small);
    try testing.expectError(error.WriteFailed, formatRange(&w, ymd(2026, 1, 3), ymd(2026, 1, 5), .{}, .dash));
}

test "#587: durations in every style, zero units left out (checked against Node 26's Intl.DurationFormat)" {
    const all: Duration = .{ .years = 1, .months = 2, .weeks = 3, .days = 4, .hours = 1, .minutes = 30, .seconds = 5, .nanoseconds = 10_004_003 };
    const twos: Duration = .{ .years = 2, .months = 2, .weeks = 2, .days = 2, .hours = 2, .minutes = 2, .seconds = 2, .nanoseconds = 2_002_002 };
    const cases = [_]struct { Duration, DurationStyle, []const u8 }{
        .{ all, .long, "1 year, 2 months, 3 weeks, 4 days, 1 hour, 30 minutes, 5 seconds, 10 milliseconds, 4 microseconds, 3 nanoseconds" },
        .{ twos, .long, "2 years, 2 months, 2 weeks, 2 days, 2 hours, 2 minutes, 2 seconds, 2 milliseconds, 2 microseconds, 2 nanoseconds" },
        .{ all, .short, "1 yr, 2 mths, 3 wks, 4 days, 1 hr, 30 min, 5 sec, 10 ms, 4 \u{3bc}s, 3 ns" },
        .{ twos, .short, "2 yrs, 2 mths, 2 wks, 2 days, 2 hr, 2 min, 2 sec, 2 ms, 2 \u{3bc}s, 2 ns" },
        .{ all, .narrow, "1y 2m 3w 4d 1h 30m 5s 10ms 4\u{3bc}s 3ns" },
        .{ all, .digital, "1 yr, 2 mths, 3 wks, 4 days, 1:30:05.010004003" },
        .{ twos, .digital, "2 yrs, 2 mths, 2 wks, 2 days, 2:02:02.002002002" },
        .{ .{ .hours = 1, .minutes = 30 }, .long, "1 hour, 30 minutes" },
        .{ .{ .hours = 1, .minutes = 30 }, .short, "1 hr, 30 min" },
        .{ .{ .hours = 1, .minutes = 30 }, .narrow, "1h 30m" },
        .{ .{ .hours = 1, .minutes = 30 }, .digital, "1:30:00" },
        .{ .{ .days = 1, .hours = 1, .minutes = 30 }, .long, "1 day, 1 hour, 30 minutes" },
        .{ .{ .days = 1, .hours = 1, .minutes = 30 }, .digital, "1 day, 1:30:00" },
        .{ .{ .days = 1 }, .digital, "1 day, 0:00:00" },
        .{ .{ .minutes = 5, .seconds = 3, .nanoseconds = 120_000_000 }, .long, "5 minutes, 3 seconds, 120 milliseconds" },
        .{ .{ .minutes = 5, .seconds = 3, .nanoseconds = 120_000_000 }, .digital, "0:05:03.12" },
        // Nothing balanced.
        .{ .{ .minutes = 90 }, .long, "90 minutes" },
        .{ .{ .minutes = 90 }, .digital, "0:90:00" },
        .{ .{ .hours = 1000 }, .digital, "1000:00:00" },
        .{ .{ .seconds = 1, .nanoseconds = 1_500_000_000 }, .digital, "0:00:02.5" },
        // Zero: the smallest unit (Intl writes nothing in words).
        .{ .{}, .long, "0 seconds" },
        .{ .{}, .short, "0 sec" },
        .{ .{}, .narrow, "0s" },
        .{ .{}, .digital, "0:00:00" },
    };
    for (cases) |c| try expectDuration(c[2], c[0], c[1]);
}

test "#587: negative durations: one minus in front; mixed signs refused" {
    const cases = [_]struct { Duration, DurationStyle, []const u8 }{
        .{ .{ .hours = -1, .minutes = -30 }, .long, "-1 hour, 30 minutes" },
        .{ .{ .hours = -1, .minutes = -30 }, .short, "-1 hr, 30 min" },
        .{ .{ .hours = -1, .minutes = -30 }, .narrow, "-1h 30m" },
        .{ .{ .hours = -1, .minutes = -30 }, .digital, "-1:30:00" },
        .{ .{ .days = -2 }, .digital, "-2 days, 0:00:00" },
        .{ .{ .nanoseconds = -5 }, .long, "-5 nanoseconds" },
        .{ .{ .seconds = -1, .nanoseconds = -500_000_000 }, .digital, "-0:00:01.5" },
        // The most negative of each field.
        .{ .{ .years = std.math.minInt(i32) }, .narrow, "-2147483648y" },
        .{ .{ .years = std.math.minInt(i32), .hours = std.math.minInt(i64) }, .long, "-2147483648 years, 9223372036854775808 hours" },
        .{ .{ .weeks = std.math.minInt(i32), .nanoseconds = std.math.minInt(i64) }, .short, "-2147483648 wks, 9223372036854 ms, 775 \u{3bc}s, 808 ns" },
        .{ .{ .hours = std.math.minInt(i64), .seconds = std.math.minInt(i64), .nanoseconds = std.math.minInt(i64) }, .digital, "-9223372036854775808:00:9223372046078147844.854775808" },
    };
    for (cases) |c| try expectDuration(c[2], c[0], c[1]);
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.MixedSigns, formatDuration(&w, .{ .hours = 1, .minutes = -30 }, .long, &fmt.english));
    try testing.expectEqual(0, w.end);
}

test "#587: every byte mutation of an app's patterns gives text or an error, never a panic" {
    var prng: std.Random.DefaultPrng = .init(587);
    const r = prng.random();
    const alphabet = "dMyEahHmsSzO'{}01 ,/:x";
    const a = try ZonedDateTime.fromLocal(at(ymd(2026, 1, 3), 9, 0), &Zone.fixed(0), .compatible);
    const b = try ZonedDateTime.fromLocal(at(ymd(2026, 2, 5), 21, 30), &Zone.fixed(3600), .compatible);
    var names = fmt.english;
    var pat: [16]u8 = undefined;
    var glue: [16]u8 = undefined;
    for (0..2000) |_| {
        for (&pat) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        for (&glue) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        const len = r.uintLessThan(usize, pat.len + 1);
        names.date_patterns[2] = pat[0..len];
        names.time_patterns[1][3] = pat[len / 2 .. len];
        names.date_time_patterns[2] = glue[0..r.uintLessThan(usize, glue.len + 1)];
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        formatRange(&w, a, b, .{ .date = .medium, .time = .short, .names = &names }, .dash) catch {};
        w = .fixed(&buf);
        formatRange(&w, a.local().date, b.local().date, .{ .names = &names }, .to) catch {};
        w = .fixed(&buf);
        formatRange(&w, a.local().time, b.local().time, .{ .names = &names }, .to) catch {};
        w = .fixed(&buf);
        formatRange(&w, a.local(), b.local(), .{ .date = .medium, .names = &names }, .to) catch {};
    }
}

test "#587: equal at the precision shown: fractions to their digits, offsets to the minute" {
    var names = fmt.english;
    names.time_patterns[1][3] = "HH:mm:ss.SS";
    const a: PlainTime = .{ .hour = 9, .second = 5, .nanosecond = 120_000_000 };
    try expectRange("09:00:05.12", a, .{ .hour = 9, .second = 5, .nanosecond = 125_000_000 }, .{ .names = &names }, .dash);
    try expectRange("09:00:05.12 \u{2013} 09:00:05.13", a, .{ .hour = 9, .second = 5, .nanosecond = 130_000_000 }, .{ .names = &names }, .dash);
    const z1 = Zone.fixed(3600);
    const z2 = Zone.fixed(3610);
    const x = try ZonedDateTime.fromLocal(at(ymd(2026, 1, 3), 9, 0), &z1, .compatible);
    const y = try ZonedDateTime.fromLocal(at(ymd(2026, 1, 3), 11, 0), &z2, .compatible);
    try expectRange("09:00 \u{2013} 11:00 UTC+1", x, y, .{ .fields = .{ .hour = true, .minute = true, .zone = .offset } }, .dash);
}

test "review of #798: two units without a pair's own separator take the middle's, not the end's" {
    var words = english;
    words.lists_end = .{ " and ", " & ", " " };
    var names = fmt.english;
    names.range = words;
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try formatDuration(&w, .{ .hours = 1, .minutes = 30 }, .long, &names);
    try std.testing.expectEqualStrings("1 hour, 30 minutes", w.buffered());
    w = .fixed(&buf);
    try formatDuration(&w, .{ .hours = 1, .minutes = 30, .seconds = 5 }, .long, &names);
    try std.testing.expectEqualStrings("1 hour, 30 minutes and 5 seconds", w.buffered());
}
