// SPDX-License-Identifier: MIT

//! Dates and times as people read them: "9 Dec 2026", "Wednesday 9
//! December 2026 at 09:30", "9:30 AM".
//!
//! The caller says *which* fields to show, never their order: a
//! `Style` (`full`, `long`, `medium`, `short`) or a set of `Fields`
//! (the day, the month in words, the year), as `Intl.DateTimeFormat`,
//! ICU's skeletons and Apple's `Date.FormatStyle` do. The order and the
//! punctuation come from `Names`, one table per language, as CLDR
//! patterns; locales (E31, #439) only swap the table. English is
//! day first with no commas ("9 Dec 2026"), as en-GB, with plain ASCII
//! spaces; the text is for people, never parsed back (ISO text is
//! `iso.zig`'s).
//!
//! `formatParts` gives the same text as typed pieces (Intl's
//! `formatToParts`): a label can dim the year, an app can build a
//! description from them. `formatPattern` takes a CLDR pattern
//! (`"d MMM y"`) for what the styles and fields don't cover: the escape
//! hatch, which fixes one language's order into the app, and the form
//! E31's data comes in. A pattern is untrusted text: at most
//! `max_pattern` bytes, read once; a letter zui doesn't know, or a field
//! the value doesn't have, is `error.InvalidPattern`.
//!
//! What a value has is checked when the app is compiled: the options
//! for a `PlainDate` have no time style or time fields, so asking a date
//! for its hour doesn't compile (Temporal throws). Nothing allocates.
//!
//! Zones are shown by their abbreviation only where it is a name
//! (`CET`); tz writes numbers (`+03`) where a zone has none, and those,
//! like a fixed offset, are shown as an offset from UTC (`UTC+3`),
//! never a guess. Zone names ("Central European Time") wait for E31.
//!
//! ponytail: a fixed set of skeletons (`Names.skeletons`: yMd, yMMMd,
//! MMMEd, Hm…), not CLDR's matching of any skeleton to the nearest
//! available format; other sets are `error.UnsupportedFields`. Eras,
//! quarters, week numbers, flexible day periods ("in the afternoon")
//! and zone names are left out too (E31, #439, #442).
//!
//! Spec: https://www.unicode.org/reports/tr35/tr35-dates.html (patterns,
//! skeletons), https://tc39.es/ecma402/#datetimeformat-objects,
//! https://tc39.es/proposal-temporal/

const std = @import("std");
const calendar = @import("calendar.zig");
const zone_mod = @import("zone.zig");
const relative = @import("relative.zig");
const range = @import("range.zig");
const PlainDate = calendar.PlainDate;
const PlainTime = calendar.PlainTime;
const PlainDateTime = calendar.PlainDateTime;
const ZonedDateTime = zone_mod.ZonedDateTime;

/// How much of a date or a time a style shows. Dates: `full`
/// "Wednesday 9 December 2026", `long` "9 December 2026", `medium`
/// "9 Dec 2026", `short` "09/12/2026". Times: `full` and `long` add the
/// zone to `medium` "09:30:00" (a value without one shows `medium`),
/// `short` "09:30".
pub const Style = enum { full, long, medium, short };

/// How a field is written: `numeric` as the language writes the number
/// ("9", or "09" where its pattern pads), `two_digit` ("09", a year's
/// last two "26"), `short` ("Dec", "Wed"), `long` ("December",
/// "Wednesday"). A weekday has no number: `numeric` and `two_digit` are
/// `short` there.
pub const Width = enum { numeric, two_digit, short, long };

/// The 12-hour clock with AM and PM, or the 24-hour clock.
pub const Clock = enum { h12, h23 };

/// How a zone is shown: its offset from UTC (`UTC+3`), or its
/// abbreviation (`CET`) where it is a name and the offset where it is a
/// number or missing.
pub const ZoneStyle = enum { offset, abbreviation };

/// What a field of `Options` or `Fields` is for a value without a date:
/// a `PlainTime` asked for its date doesn't compile.
pub const HasNoDate = struct {};
/// What a field of `Options` or `Fields` is for a value without a time:
/// a `PlainDate` asked for its hour doesn't compile.
pub const HasNoTime = struct {};
/// What `Fields.zone` is for a value without a zone.
pub const HasNoZone = struct {};

/// The longest pattern `formatPattern` takes, in bytes.
pub const max_pattern = 256;

/// One piece of formatted text (Intl's `formatToParts`): which field it
/// shows, or a `literal` between fields.
pub const Part = struct {
    field: Field,
    /// A slice of `formatParts`'s buffer.
    text: []const u8,

    /// What a part shows: a field of the value, or `literal` text.
    pub const Field = enum { weekday, day, month, year, hour, minute, second, fraction, day_period, zone, literal };
};

/// A skeleton (fields, in CLDR's canonical letters) and the pattern a
/// language writes it with.
pub const Skeleton = struct { fields: []const u8, pattern: []const u8 };

/// A language's names and patterns (CLDR's data for it); `english` is
/// zui's. Patterns are CLDR's (`d MMM y`).
pub const Names = struct {
    /// January first.
    months: [12][]const u8,
    months_short: [12][]const u8,
    months_narrow: [12][]const u8,
    /// Monday first, as `Weekday`.
    weekdays: [7][]const u8,
    weekdays_short: [7][]const u8,
    weekdays_narrow: [7][]const u8,
    /// AM and PM.
    day_periods: [2][]const u8,
    day_periods_narrow: [2][]const u8,
    /// What an offset is from: "UTC" in "UTC+3".
    utc: []const u8,
    /// The clock the language uses when nothing else says.
    clock: Clock,
    /// Per `Style`, full first.
    date_patterns: [4][]const u8,
    /// The same without the year (`Options.omit_current_year`).
    date_patterns_no_year: [4][]const u8,
    /// Per `Clock` (h12 first), per `Style`.
    time_patterns: [2][4][]const u8,
    /// A date and a time joined, per the date's `Style`: `{1}` the date,
    /// `{0}` the time.
    date_time_patterns: [4][]const u8,
    /// The field sets `Fields` can ask for.
    skeletons: []const Skeleton,
    /// Relative time's words ("yesterday", "5 minutes ago").
    relative: relative.Words,
    /// Ranges' joiners and durations' units ("1 hour, 30 minutes").
    range: range.Words,
    /// Month names standing alone, for `L` ("декабрь 2026" where `M` says
    /// "9 декабря"): wide, short, narrow. Null: `months` and its widths.
    months_standalone: ?[3][12][]const u8 = null,
    /// #797: the eras for `G`, before and from year 1 ("BC", "AD"; one
    /// name for every width).
    eras: [2][]const u8 = .{ "BC", "AD" },
};

/// English, day first (en-GB's order, no commas), plain ASCII spaces.
pub const english: Names = .{
    .months = .{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" },
    .months_short = .{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" },
    .months_narrow = .{ "J", "F", "M", "A", "M", "J", "J", "A", "S", "O", "N", "D" },
    .weekdays = .{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" },
    .weekdays_short = .{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" },
    .weekdays_narrow = .{ "M", "T", "W", "T", "F", "S", "S" },
    .day_periods = .{ "AM", "PM" },
    .day_periods_narrow = .{ "a", "p" },
    .utc = "UTC",
    .clock = .h23,
    .date_patterns = .{ "EEEE d MMMM y", "d MMMM y", "d MMM y", "dd/MM/y" },
    .date_patterns_no_year = .{ "EEEE d MMMM", "d MMMM", "d MMM", "dd/MM" },
    .time_patterns = .{
        .{ "h:mm:ss a zzzz", "h:mm:ss a z", "h:mm:ss a", "h:mm a" },
        .{ "HH:mm:ss zzzz", "HH:mm:ss z", "HH:mm:ss", "HH:mm" },
    },
    .date_time_patterns = .{ "{1} 'at' {0}", "{1} 'at' {0}", "{1}, {0}", "{1}, {0}" },
    .skeletons = &.{
        .{ .fields = "y", .pattern = "y" },
        .{ .fields = "yM", .pattern = "MM/y" },
        .{ .fields = "yMd", .pattern = "dd/MM/y" },
        .{ .fields = "yMEd", .pattern = "EEE dd/MM/y" },
        .{ .fields = "yMMM", .pattern = "MMM y" },
        .{ .fields = "yMMMd", .pattern = "d MMM y" },
        .{ .fields = "yMMMEd", .pattern = "EEE d MMM y" },
        .{ .fields = "M", .pattern = "M" },
        .{ .fields = "Md", .pattern = "dd/MM" },
        .{ .fields = "MEd", .pattern = "EEE dd/MM" },
        .{ .fields = "MMM", .pattern = "MMM" },
        .{ .fields = "MMMd", .pattern = "d MMM" },
        .{ .fields = "MMMEd", .pattern = "EEE d MMM" },
        .{ .fields = "d", .pattern = "d" },
        .{ .fields = "Ed", .pattern = "EEE d" },
        .{ .fields = "E", .pattern = "EEE" },
        .{ .fields = "h", .pattern = "h a" },
        .{ .fields = "hm", .pattern = "h:mm a" },
        .{ .fields = "hms", .pattern = "h:mm:ss a" },
        .{ .fields = "H", .pattern = "HH" },
        .{ .fields = "Hm", .pattern = "HH:mm" },
        .{ .fields = "Hms", .pattern = "HH:mm:ss" },
        .{ .fields = "ms", .pattern = "mm:ss" },
    },
    .relative = relative.english,
    .range = range.english,
};

/// Which parts a value type has: a date, a time, a zone.
pub const Kind = struct { date: bool = false, time: bool = false, zone: bool = false };

/// The `Kind` of a value type; a compile error for any type `format`
/// doesn't take.
pub fn kindOf(comptime V: type) Kind {
    return switch (V) {
        PlainDate => .{ .date = true },
        PlainTime => .{ .time = true },
        PlainDateTime => .{ .date = true, .time = true },
        ZonedDateTime => .{ .date = true, .time = true, .zone = true },
        else => @compileError("zui.time.format takes a PlainDate, PlainTime, PlainDateTime or ZonedDateTime, not " ++ @typeName(V)),
    };
}

fn If(comptime c: bool, comptime T: type, comptime Else: type) type {
    return if (c) T else Else;
}

/// The fields to show of a value of type `V`, by width; their order and
/// punctuation are the language's. Only the sets in `Names.skeletons`
/// (and a zone, written last) are taken; others are
/// `error.UnsupportedFields`. A field `V` lacks doesn't compile.
pub fn Fields(comptime V: type) type {
    const k = kindOf(V);
    return struct {
        weekday: If(k.date, ?Width, HasNoDate) = if (k.date) null else .{},
        day: If(k.date, ?Width, HasNoDate) = if (k.date) null else .{},
        month: If(k.date, ?Width, HasNoDate) = if (k.date) null else .{},
        year: If(k.date, ?Width, HasNoDate) = if (k.date) null else .{},
        hour: If(k.time, bool, HasNoTime) = if (k.time) false else .{},
        minute: If(k.time, bool, HasNoTime) = if (k.time) false else .{},
        second: If(k.time, bool, HasNoTime) = if (k.time) false else .{},
        zone: If(k.zone, ?ZoneStyle, HasNoZone) = if (k.zone) null else .{},
    };
}

/// How a value of type `V` is formatted. With neither styles nor
/// fields: a date `medium`, a time `short`. Options `V` can't use (a
/// `PlainDate`'s `time`) don't compile.
pub fn Options(comptime V: type) type {
    const k = kindOf(V);
    return struct {
        /// The date's style.
        date: If(k.date, ?Style, HasNoDate) = if (k.date) null else .{},
        /// The time's style.
        time: If(k.time, ?Style, HasNoTime) = if (k.time) null else .{},
        /// Which fields to show; wins over the styles.
        fields: ?Fields(V) = null,
        /// The app's clock. Null: the language's (`names.clock`); the
        /// desktop's (#577) isn't read yet, so an app wanting it reads it
        /// and passes it here.
        clock: If(k.time, ?Clock, HasNoTime) = if (k.time) null else .{},
        /// Today, to leave the year out of a date in this year
        /// (Android's rule): "9 Dec".
        omit_current_year: If(k.date, ?PlainDate, HasNoDate) = if (k.date) null else .{},
        names: *const Names = &english,
    };
}

/// The clock a time is shown with: `app` (the app's choice, else the
/// desktop's: widgets pass `Frame.clock`), then the language's.
pub fn resolveClock(app: ?Clock, names: *const Names) Clock {
    return app orelse names.clock;
}

/// What `format` can fail with: the writer's error, a field set not in
/// `Names.skeletons`, or a broken pattern in the app's own `Names`.
pub const Error = std.Io.Writer.Error || error{ UnsupportedFields, InvalidPattern };

/// `value` (a `PlainDate`, `PlainTime`, `PlainDateTime` or
/// `ZonedDateTime`) as people read it, by `opts`. Nothing allocates.
pub fn format(w: *std.Io.Writer, value: anytype, opts: Options(@TypeOf(value))) Error!void {
    var sink: Sink = .{ .w = w };
    formatTo(&sink, @TypeOf(value), value, opts) catch |e| return switch (e) {
        error.NoSpaceLeft => unreachable, // only parts run out of room
        else => |x| x,
    };
}

/// `format`'s text as typed pieces, the text in `buf`; adjacent
/// literals are one part. Joined, the parts are `format`'s text.
/// `error.NoSpaceLeft` when `parts` or `buf` is too small.
pub fn formatParts(parts: []Part, buf: []u8, value: anytype, opts: Options(@TypeOf(value))) error{ NoSpaceLeft, UnsupportedFields, InvalidPattern }![]Part {
    var sink: Sink = .{ .parts = parts, .buf = buf };
    formatTo(&sink, @TypeOf(value), value, opts) catch |e| return switch (e) {
        error.WriteFailed => unreachable, // no writer
        else => |x| x,
    };
    return parts[0..sink.n];
}

/// `value` by a CLDR pattern (untrusted): letters are fields (`y`, `M`,
/// `L`, `d`, `E`, `a`, `h`, `H`, `K`, `k`, `m`, `s`, `S`, `z`, `O`, `X`,
/// `x`; `u` the signed year at any count, `y` the year as a number too (no eras: -44 is 45 BC)), text in single quotes is as written (`''` a quote),
/// other characters are themselves. `error.InvalidPattern` for a
/// pattern over `max_pattern` bytes, an unclosed quote, a letter zui
/// doesn't know (eras, quarters, weeks…), too many of one, or a field
/// `value` doesn't have. The escape hatch: a pattern fixes one
/// language's order; prefer `format`.
pub fn formatPattern(w: *std.Io.Writer, pattern: []const u8, value: anytype, names: *const Names) (std.Io.Writer.Error || error{InvalidPattern})!void {
    _ = kindOf(@TypeOf(value));
    var sink: Sink = .{ .w = w };
    run(&sink, pattern, valueOf(value), names, .{}) catch |e| return switch (e) {
        error.NoSpaceLeft => unreachable,
        else => |x| x,
    };
}

/// Where text goes: a writer (`w`), or parts in a buffer (`parts` and
/// `buf`, the counters at 0, as a struct literal makes it). Shared with
/// `range.zig`.
pub const Sink = struct {
    w: ?*std.Io.Writer = null,
    parts: []Part = &.{},
    buf: []u8 = &.{},
    n: usize = 0,
    used: usize = 0,
    /// Where the last part's text starts in `buf`.
    last: usize = 0,

    /// What `put` and the formatters writing into a sink fail with.
    pub const Err = std.Io.Writer.Error || error{ NoSpaceLeft, InvalidPattern };

    /// `text` as a part showing `field` (literals next to each other
    /// joined), or written to the writer; empty text puts nothing. On an
    /// error nothing of `text` is kept as a part, but the parts put
    /// before stay (a writer may hold some of it).
    pub fn put(s: *Sink, field: Part.Field, text: []const u8) Err!void {
        if (text.len == 0) return;
        if (s.w) |w| return w.writeAll(text);
        if (text.len > s.buf.len - s.used) return error.NoSpaceLeft;
        const at = s.used;
        @memcpy(s.buf[at..][0..text.len], text);
        s.used += text.len;
        if (field == .literal and s.n > 0 and s.parts[s.n - 1].field == .literal) {
            s.parts[s.n - 1].text = s.buf[s.last..s.used];
            return;
        }
        if (s.n == s.parts.len) return error.NoSpaceLeft;
        s.parts[s.n] = .{ .field = field, .text = s.buf[at..s.used] };
        s.last = at;
        s.n += 1;
    }
};

/// A value's fields, whatever its type; fields past their range kept
/// safe (a date clamped).
pub const Value = struct {
    date: ?PlainDate = null,
    time: ?PlainTime = null,
    zone: ?struct { offset_s: i32, abbreviation: []const u8 } = null,
};

/// The `Value` of a date, time, date-time or zoned value, fields past
/// their range clamped.
pub fn valueOf(v: anytype) Value {
    return switch (@TypeOf(v)) {
        PlainDate => .{ .date = v.clamped() },
        PlainTime => .{ .time = clampedTime(v) },
        PlainDateTime => .{ .date = v.date.clamped(), .time = clampedTime(v.time) },
        ZonedDateTime => blk: {
            const l = v.local();
            break :blk .{ .date = l.date, .time = l.time, .zone = .{ .offset_s = v.offset(), .abbreviation = v.abbreviation() } };
        },
        else => @compileError("zui.time.format takes a PlainDate, PlainTime, PlainDateTime or ZonedDateTime, not " ++ @typeName(@TypeOf(v))),
    };
}

/// Each field within its range: 23:59:59.999999999 at most.
fn clampedTime(t: PlainTime) PlainTime {
    return .{ .hour = @min(t.hour, 23), .minute = @min(t.minute, 59), .second = @min(t.second, 59), .nanosecond = @min(t.nanosecond, 999_999_999) };
}

/// Field widths a skeleton's pattern is written at, overriding the
/// pattern's own (ICU's adjustFieldTypes): counts of letters, 0 keeps.
pub const Adjust = struct {
    weekday: u8 = 0,
    month: u8 = 0,
    day: u8 = 0,
    year: u8 = 0,
    /// Review of #797: the pattern shows an era (`G`): `y` is then the
    /// year of that era (45 for 45 BC, 1 for year 0), as TR35's.
    era: bool = false,
};

/// Whether `p`'s patterns have a `G` field.
fn hasEra(p: Plan) bool {
    var t: Tokens = .init(p);
    while (t.next() catch return false) |tok| switch (tok) {
        .field => |f| if (f.letter == 'G') return true,
        .literal => {},
    };
    return false;
}

fn formatTo(sink: *Sink, comptime V: type, value: V, opts: Options(V)) (Sink.Err || error{UnsupportedFields})!void {
    const v = valueOf(value);
    const this_year = if (comptime kindOf(V).date) (if (opts.omit_current_year) |t| t.clamped().year == v.date.?.year else false) else false;
    const p = try plan(V, opts, this_year);
    var t: Tokens = .init(p);
    while (try t.next()) |tok| try emit(sink, tok, v, opts.names, p.adjust);
}

/// What a value is written by, once its options are read: `top` (a
/// date's or a time's pattern, or the glue joining both, `subs` its
/// `{0}` and `{1}`), then `tail` (a zone asked for by `Fields`).
/// `range.zig` walks it too.
pub const Plan = struct {
    top: []const u8,
    subs: ?[2][]const u8 = null,
    tail: []const u8 = "",
    adjust: Adjust = .{},
};

/// The patterns `opts` asks for; `this_year`: the year is left out.
pub fn plan(comptime V: type, opts: Options(V), this_year: bool) error{UnsupportedFields}!Plan {
    var p = try planOf(V, opts, this_year);
    p.adjust.era = hasEra(p);
    return p;
}

fn planOf(comptime V: type, opts: Options(V), this_year: bool) error{UnsupportedFields}!Plan {
    const k = comptime kindOf(V);
    const names = opts.names;
    const clock: Clock = if (k.time) resolveClock(opts.clock, names) else .h23;
    const ci: usize = if (clock == .h12) 0 else 1;
    if (opts.fields) |f| {
        var date_key: [8]u8 = undefined;
        var dn: usize = 0;
        var adjust: Adjust = .{};
        var glue: usize = 3;
        if (k.date) {
            const show_year = f.year != null and !(this_year and (f.month != null or f.day != null or f.weekday != null));
            if (show_year) {
                date_key[dn] = 'y';
                dn += 1;
                if (f.year.? == .two_digit) adjust.year = 2;
            }
            if (f.month) |m| {
                const text = m == .short or m == .long;
                for (if (text) "MMM" else "M") |c| {
                    date_key[dn] = c;
                    dn += 1;
                }
                adjust.month = switch (m) {
                    .numeric => 0,
                    .two_digit => 2,
                    .short => 3,
                    .long => 4,
                };
                glue = switch (m) {
                    .long => if (f.weekday == .long) 0 else 1,
                    .short => 2,
                    else => 3,
                };
            }
            if (f.weekday) |wd| {
                date_key[dn] = 'E';
                dn += 1;
                adjust.weekday = if (wd == .long) 4 else 3;
            }
            if (f.day) |d| {
                date_key[dn] = 'd';
                dn += 1;
                if (d == .two_digit) adjust.day = 2;
            }
        }
        var time_key: [3]u8 = undefined;
        var tn: usize = 0;
        if (k.time) {
            for ([_]bool{ f.hour, f.minute, f.second }, [_]u8{ if (clock == .h12) 'h' else 'H', 'm', 's' }) |on, c| {
                if (!on) continue;
                time_key[tn] = c;
                tn += 1;
            }
        }
        const zone_style: ?ZoneStyle = if (k.zone) f.zone else null;
        const date_pat = if (dn > 0) try skeleton(names, date_key[0..dn]) else null;
        const time_pat = if (tn > 0) try skeleton(names, time_key[0..tn]) else null;
        if (date_pat == null and time_pat == null) return error.UnsupportedFields;
        var p = joinPatterns(date_pat, time_pat, names.date_time_patterns[glue]);
        p.adjust = adjust;
        if (zone_style) |zs| p.tail = if (zs == .offset) " O" else " z";
        return p;
    }
    var date_style: ?Style = if (k.date) opts.date else null;
    var time_style: ?Style = if (k.time) opts.time else null;
    if (date_style == null and time_style == null) {
        if (k.date) date_style = .medium;
        if (k.time) time_style = .short;
    }
    const date_pat = if (date_style) |s| (if (this_year) names.date_patterns_no_year else names.date_patterns)[@backingInt(s)] else null;
    const time_pat = if (time_style) |s| blk: {
        // Full and long add the zone: without one, medium.
        const t: Style = if (!k.zone and (s == .full or s == .long)) .medium else s;
        break :blk names.time_patterns[ci][@backingInt(t)];
    } else null;
    return joinPatterns(date_pat, time_pat, names.date_time_patterns[@backingInt(date_style orelse .short)]);
}

/// The date's and the time's patterns, joined by `glue` when both.
fn joinPatterns(date_pat: ?[]const u8, time_pat: ?[]const u8, glue: []const u8) Plan {
    if (date_pat != null and time_pat != null) return .{ .top = glue, .subs = .{ time_pat.?, date_pat.? } };
    return .{ .top = date_pat orelse time_pat.? };
}

fn skeleton(names: *const Names, key: []const u8) error{UnsupportedFields}![]const u8 {
    for (names.skeletons) |s| if (std.mem.eql(u8, s.fields, key)) return s.pattern;
    return error.UnsupportedFields;
}

/// A piece of a pattern: text as it is, or a run of one field letter.
pub const Token = union(enum) {
    literal: []const u8,
    field: struct { letter: u8, count: usize },
};

/// A plan's tokens in order: literals and quoted text, each run of a
/// letter a field, a glue's `{0}` and `{1}` walked in place (themselves
/// without subs), then the tail. Each pattern is untrusted: over
/// `max_pattern` bytes or with an unclosed quote it is
/// `error.InvalidPattern`.
pub const Tokens = struct {
    levels: [2]Level,
    depth: usize = 1,
    subs: ?[2][]const u8,
    tail: ?[]const u8,

    const Level = struct {
        p: []const u8,
        i: usize = 0,
        quoted: bool = false,
    };
    const Item = union(enum) { token: Token, sub: u1 };

    /// A walk over `p` from its first token.
    pub fn init(p: Plan) Tokens {
        return .{ .levels = .{ .{ .p = p.top }, undefined }, .subs = p.subs, .tail = p.tail };
    }

    /// The next token, null past the end. After an error the walk is
    /// done with: what it gives next is unspecified.
    pub fn next(t: *Tokens) error{InvalidPattern}!?Token {
        while (true) {
            const l = &t.levels[t.depth - 1];
            const item = try step(l, t.depth == 1 and t.subs != null) orelse {
                if (t.depth == 2) {
                    t.depth = 1;
                    continue;
                }
                const tail = t.tail orelse return null;
                t.tail = null;
                t.subs = null;
                l.* = .{ .p = tail };
                continue;
            };
            switch (item) {
                .token => |tok| return tok,
                .sub => |k| {
                    t.levels[1] = .{ .p = t.subs.?[k] };
                    t.depth = 2;
                },
            }
        }
    }

    fn step(l: *Level, subs: bool) error{InvalidPattern}!?Item {
        const p = l.p;
        if (p.len > max_pattern) return error.InvalidPattern;
        while (true) {
            if (l.i >= p.len) return if (l.quoted) error.InvalidPattern else null;
            const i = l.i;
            if (l.quoted) {
                const end = std.mem.indexOfScalarPos(u8, p, i, '\'') orelse return error.InvalidPattern;
                if (end > i) {
                    l.i = end;
                    return .{ .token = .{ .literal = p[i..end] } };
                }
                // `''` inside quotes is a quote, and the quoting goes on.
                if (i + 1 < p.len and p[i + 1] == '\'') {
                    l.i = i + 2;
                    return .{ .token = .{ .literal = "'" } };
                }
                l.i = i + 1;
                l.quoted = false;
                continue;
            }
            const c = p[i];
            if (c == '\'') {
                if (i + 1 < p.len and p[i + 1] == '\'') {
                    l.i = i + 2;
                    return .{ .token = .{ .literal = "'" } };
                }
                l.i = i + 1;
                l.quoted = true;
                continue;
            }
            if (subs and c == '{' and i + 2 < p.len and p[i + 2] == '}' and (p[i + 1] == '0' or p[i + 1] == '1')) {
                l.i = i + 3;
                return .{ .sub = @intCast(p[i + 1] - '0') };
            }
            if (std.ascii.isAlphabetic(c)) {
                var n: usize = 1;
                while (i + n < p.len and p[i + n] == c) n += 1;
                l.i = i + n;
                return .{ .token = .{ .field = .{ .letter = c, .count = n } } };
            }
            var end = i + 1;
            while (end < p.len and !std.ascii.isAlphabetic(p[end]) and p[end] != '\'' and !(subs and p[end] == '{')) end += 1;
            l.i = end;
            return .{ .token = .{ .literal = p[i..end] } };
        }
    }
};

/// One token into `sink`.
pub fn emit(sink: *Sink, tok: Token, v: Value, names: *const Names, adjust: Adjust) Sink.Err!void {
    switch (tok) {
        .literal => |text| try sink.put(.literal, text),
        .field => |f| try putField(sink, f.letter, f.count, v, names, adjust),
    }
}

/// Runs a pattern into `sink` with no subs.
fn run(sink: *Sink, pattern: []const u8, v: Value, names: *const Names, adjust: Adjust) Sink.Err!void {
    var t: Tokens = .init(.{ .top = pattern });
    var a = adjust;
    a.era = hasEra(.{ .top = pattern });
    while (try t.next()) |tok| try emit(sink, tok, v, names, a);
}

/// One field: `count` of `letter`, as TR35's date field symbol table.
fn putField(sink: *Sink, letter: u8, count_in: usize, v: Value, names: *const Names, adjust: Adjust) Sink.Err!void {
    var count = count_in;
    switch (letter) {
        'y', 'u', 'M', 'L', 'd', 'E', 'G' => {
            const d = v.date orelse return error.InvalidPattern;
            switch (letter) {
                // #797: the era (a part of the year), one name for every
                // width.
                'G' => {
                    if (count > 5) return error.InvalidPattern;
                    return sink.put(.year, names.eras[@intFromBool(d.year > 0)]);
                },
                'y', 'u' => {
                    if (adjust.year != 0) count = adjust.year;
                    if (count > 9) return error.InvalidPattern;
                    // `y` beside an era is the year of that era (TR35);
                    // alone it stays signed, as `u` (-44 for 45 BC).
                    const of_era = letter == 'y' and adjust.era and d.year <= 0;
                    const a: u32 = if (of_era) @intCast(1 - @as(i64, d.year)) else @abs(d.year);
                    if (count == 2 and letter == 'y') return number(sink, .year, a % 100, 2, false);
                    return number(sink, .year, a, count, d.year < 0 and !of_era);
                },
                'M', 'L' => {
                    if (adjust.month != 0) count = adjust.month;
                    const m = d.month - 1;
                    const alone = if (letter == 'L') names.months_standalone else null;
                    return switch (count) {
                        1, 2 => number(sink, .month, d.month, count, false),
                        3 => sink.put(.month, if (alone) |a| a[1][m] else names.months_short[m]),
                        4 => sink.put(.month, if (alone) |a| a[0][m] else names.months[m]),
                        5 => sink.put(.month, if (alone) |a| a[2][m] else names.months_narrow[m]),
                        else => error.InvalidPattern,
                    };
                },
                'd' => {
                    if (adjust.day != 0) count = adjust.day;
                    if (count > 2) return error.InvalidPattern;
                    return number(sink, .day, d.day, count, false);
                },
                else => {
                    if (adjust.weekday != 0) count = adjust.weekday;
                    const wd = @backingInt(d.weekday());
                    return switch (count) {
                        1, 2, 3 => sink.put(.weekday, names.weekdays_short[wd]),
                        4 => sink.put(.weekday, names.weekdays[wd]),
                        5 => sink.put(.weekday, names.weekdays_narrow[wd]),
                        // CLDR's short names (#797): zui keeps the abbreviated.
                        6 => sink.put(.weekday, names.weekdays_short[wd]),
                        else => error.InvalidPattern,
                    };
                },
            }
        },
        'a', 'h', 'H', 'K', 'k', 'm', 's', 'S' => {
            const t = v.time orelse return error.InvalidPattern;
            const h: u64 = t.hour;
            return switch (letter) {
                'a' => switch (count) {
                    1...4 => sink.put(.day_period, names.day_periods[@intFromBool(h >= 12)]),
                    5 => sink.put(.day_period, names.day_periods_narrow[@intFromBool(h >= 12)]),
                    else => error.InvalidPattern,
                },
                'S' => {
                    if (count > 9) return error.InvalidPattern;
                    var buf: [9]u8 = undefined;
                    _ = digits(&buf, @min(t.nanosecond, 999_999_999), 9);
                    return sink.put(.fraction, buf[0..count]);
                },
                else => {
                    if (count > 2) return error.InvalidPattern;
                    const n: u64, const f: Part.Field = switch (letter) {
                        'h' => .{ if (h % 12 == 0) 12 else h % 12, .hour },
                        'H' => .{ h, .hour },
                        'K' => .{ h % 12, .hour },
                        'k' => .{ if (h == 0) 24 else h, .hour },
                        'm' => .{ t.minute, .minute },
                        else => .{ t.second, .second },
                    };
                    return number(sink, f, n, count, false);
                },
            };
        },
        'z', 'O', 'X', 'x' => {
            const z = v.zone orelse return error.InvalidPattern;
            // ISO's X and x can't write seconds: rounded to the minute.
            // A localized GMT offset can: exact, as TR35 allows.
            const off = roundedToMinute(z.offset_s);
            const exact = z.offset_s;
            switch (letter) {
                'z' => switch (count) {
                    1...3 => {
                        // tz writes "+03" where a zone has no name; a name is 3 to
                        // 6 ASCII letters, as tz's own rule (untrusted: a TZif file's).
                        const a = z.abbreviation;
                        if (a.len >= 3 and a.len <= 6 and for (a) |ch| {
                            if (!std.ascii.isAlphabetic(ch)) break false;
                        } else true) return sink.put(.zone, a);
                        return utcOffset(sink, names, exact, false);
                    },
                    4 => return utcOffset(sink, names, exact, true),
                    else => return error.InvalidPattern,
                },
                'O' => return switch (count) {
                    1 => utcOffset(sink, names, exact, false),
                    4 => utcOffset(sink, names, exact, true),
                    else => error.InvalidPattern,
                },
                else => {
                    if (count > 3) return error.InvalidPattern;
                    // Z only for UTC itself, not an offset rounded to 0.
                    if (letter == 'X' and exact == 0) return sink.put(.zone, "Z");
                    const a = @abs(off);
                    var buf: [16]u8 = undefined;
                    buf[0] = if (off < 0) '-' else '+';
                    var len = 1 + digits(buf[1..], a / 3600, 2);
                    // X and x: minutes only when there are some.
                    if (count > 1 or a % 3600 != 0) {
                        if (count == 3) {
                            buf[len] = ':';
                            len += 1;
                        }
                        len += digits(buf[len..], a / 60 % 60, 2);
                    }
                    return sink.put(.zone, buf[0..len]);
                },
            }
        },
        else => return error.InvalidPattern,
    }
}

/// "UTC", "UTC+3", "UTC+5:30", "UTC+0:09:21"; `long`: "UTC+03:00".
fn utcOffset(sink: *Sink, names: *const Names, off: i32, long: bool) Sink.Err!void {
    var buf: [64]u8 = undefined;
    if (names.utc.len > 48) return error.InvalidPattern;
    const u = names.utc;
    @memcpy(buf[0..u.len], u);
    var len = u.len;
    if (off != 0) {
        const a = @abs(off);
        buf[len] = if (off < 0) '-' else '+';
        len += 1;
        len += digits(buf[len..], a / 3600, if (long) 2 else 1);
        if (long or a % 3600 != 0) {
            buf[len] = ':';
            len += 1;
            len += digits(buf[len..], a / 60 % 60, 2);
        }
        if (a % 60 != 0) {
            buf[len] = ':';
            len += 1;
            len += digits(buf[len..], a % 60, 2);
        }
    }
    return sink.put(.zone, buf[0..len]);
}

/// `n` in decimal, at least `width` digits, after a minus when `neg`.
fn number(sink: *Sink, f: Part.Field, n: u64, width: usize, neg: bool) Sink.Err!void {
    var buf: [24]u8 = undefined;
    buf[0] = '-';
    const start: usize = @intFromBool(neg);
    const len = digits(buf[start..], n, width);
    return sink.put(f, buf[0 .. start + len]);
}

/// Writes `n` into `out` zero-padded to `width` (at most 20 digits and
/// `out`'s length); returns how many bytes.
fn digits(out: []u8, n: u64, width: usize) usize {
    var tmp: [20]u8 = undefined;
    var i: usize = tmp.len;
    var x = n;
    while (true) {
        i -= 1;
        tmp[i] = '0' + @as(u8, @intCast(x % 10));
        x /= 10;
        if (x == 0) break;
    }
    while (tmp.len - i < width and i > 0) {
        i -= 1;
        tmp[i] = '0';
    }
    const len = @min(tmp.len - i, out.len);
    @memcpy(out[0..len], tmp[i..][0..len]);
    return len;
}

/// An offset rounded to the minute, as `zone.zig` writes them.
pub fn roundedToMinute(s: i32) i32 {
    const m = @divTrunc(@as(i64, s) + (if (s < 0) @as(i64, -30) else 30), 60);
    return @intCast(std.math.clamp(m * 60, -(24 * 3600 - 60), 24 * 3600 - 60));
}

const testing = std.testing;
const Zone = zone_mod.Zone;

/// Wednesday 9 December 2026.
const dec9: PlainDate = .{ .year = 2026, .month = 12, .day = 9 };
const morning: PlainTime = .{ .hour = 9, .minute = 5, .second = 7 };

fn expectFormat(expected: []const u8, value: anytype, opts: Options(@TypeOf(value))) !void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try format(&w, value, opts);
    try testing.expectEqualStrings(expected, w.buffered());
    // The parts join back to exactly the same text.
    var parts: [32]Part = undefined;
    var text: [256]u8 = undefined;
    const got = try formatParts(&parts, &text, value, opts);
    var joined: [256]u8 = undefined;
    var jw: std.Io.Writer = .fixed(&joined);
    for (got, 0..) |p, i| {
        try testing.expect(p.text.len > 0);
        if (i > 0) try testing.expect(!(p.field == .literal and got[i - 1].field == .literal));
        try jw.writeAll(p.text);
    }
    try testing.expectEqualStrings(expected, jw.buffered());
}

fn expectPattern(expected: []const u8, pattern: []const u8, value: anytype) !void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try formatPattern(&w, pattern, value, &english);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "#442: stand-alone month names for `L` where a language has them (Russian: \"декабрь 2026\", \"9 декабря\"); else `M`'s" {
    var ru = english;
    ru.months = .{ "января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа", "сентября", "октября", "ноября", "декабря" };
    ru.months_standalone = .{
        .{ "январь", "февраль", "март", "апрель", "май", "июнь", "июль", "август", "сентябрь", "октябрь", "ноябрь", "декабрь" },
        .{ "янв.", "февр.", "март", "апр.", "май", "июнь", "июль", "авг.", "сент.", "окт.", "нояб.", "дек." },
        .{ "Я", "Ф", "М", "А", "М", "И", "И", "А", "С", "О", "Н", "Д" },
    };
    const d = PlainDate{ .year = 2026, .month = 12, .day = 9 };
    var buf: [64]u8 = undefined;
    for ([_][2][]const u8{ .{ "LLLL y", "декабрь 2026" }, .{ "d MMMM", "9 декабря" }, .{ "LLL", "дек." }, .{ "LLLLL", "Д" }, .{ "LL", "12" } }) |c| {
        var w: std.Io.Writer = .fixed(&buf);
        try formatPattern(&w, c[0], d, &ru);
        try testing.expectEqualStrings(c[1], w.buffered());
    }
    try expectPattern("December", "LLLL", d);
}

test "#582: date styles, day first with no commas; omit_current_year leaves out this year only" {
    const cases = [_]struct { Style, []const u8, []const u8 }{
        .{ .full, "Wednesday 9 December 2026", "Wednesday 9 December" },
        .{ .long, "9 December 2026", "9 December" },
        .{ .medium, "9 Dec 2026", "9 Dec" },
        .{ .short, "09/12/2026", "09/12" },
    };
    for (cases) |c| {
        try expectFormat(c[1], dec9, .{ .date = c[0] });
        try expectFormat(c[2], dec9, .{ .date = c[0], .omit_current_year = .{ .year = 2026, .month = 1, .day = 1 } });
        try expectFormat(c[1], dec9, .{ .date = c[0], .omit_current_year = .{ .year = 2025, .month = 12, .day = 9 } });
    }
    // No style: medium.
    try expectFormat("9 Dec 2026", dec9, .{});
    try expectFormat("3 Jan -44", PlainDate{ .year = -44, .month = 1, .day = 3 }, .{});
    try expectFormat("1 Jan 10000", PlainDate{ .year = 10000, .month = 1, .day = 1 }, .{});
}

test "#582: time styles on both clocks; full and long add a zone, which plain times don't have" {
    const cases = [_]struct { Style, Clock, PlainTime, []const u8 }{
        .{ .short, .h23, morning, "09:05" },
        .{ .medium, .h23, morning, "09:05:07" },
        .{ .long, .h23, morning, "09:05:07" },
        .{ .full, .h23, morning, "09:05:07" },
        .{ .short, .h12, morning, "9:05 AM" },
        .{ .medium, .h12, morning, "9:05:07 AM" },
        .{ .short, .h12, .{ .hour = 21, .minute = 5 }, "9:05 PM" },
        .{ .short, .h12, .{}, "12:00 AM" },
        .{ .short, .h12, .{ .hour = 12 }, "12:00 PM" },
        .{ .short, .h23, .{}, "00:00" },
    };
    for (cases) |c| try expectFormat(c[3], c[2], .{ .time = c[0], .clock = c[1] });
    try expectFormat("09:05", morning, .{});
}

test "#582: dates with times, joined by 'at' after a full or long date and a comma after the others" {
    const dt: PlainDateTime = .{ .date = dec9, .time = morning };
    try expectFormat("Wednesday 9 December 2026 at 09:05", dt, .{ .date = .full, .time = .short });
    try expectFormat("9 December 2026 at 09:05:07", dt, .{ .date = .long, .time = .medium });
    try expectFormat("9 Dec 2026, 09:05", dt, .{ .date = .medium, .time = .short });
    try expectFormat("09/12/2026, 9:05 AM", dt, .{ .date = .short, .time = .short, .clock = .h12 });
    try expectFormat("9 Dec 2026, 09:05", dt, .{});
    try expectFormat("9 Dec 2026", dt, .{ .date = .medium });
    try expectFormat("09:05", dt, .{ .time = .short });
    try expectFormat("9 Dec, 09:05", dt, .{ .date = .medium, .time = .short, .omit_current_year = dec9 });
}

test "#582: zones: an abbreviation only where it is a name, else the offset from UTC" {
    const plus3 = Zone.fixed(3 * 3600);
    const india = Zone.fixed(5 * 3600 + 30 * 60);
    const newfoundland = Zone.fixed(-(3 * 3600 + 30 * 60));
    const utc = Zone.fixed(0);
    const cet = try Zone.parsePosix("CET-1CEST,M3.5.0,M10.5.0/3");
    const santiago = try Zone.parsePosix("<-04>4<-03>,M9.1.6/24,M4.1.6/24");
    const local: PlainDateTime = .{ .date = dec9, .time = morning };
    const cases = [_]struct { *const Zone, []const u8, []const u8 }{
        .{ &plus3, "09:05:07 UTC+3", "09:05:07 UTC+03:00" },
        .{ &india, "09:05:07 UTC+5:30", "09:05:07 UTC+05:30" },
        .{ &newfoundland, "09:05:07 UTC-3:30", "09:05:07 UTC-03:30" },
        .{ &utc, "09:05:07 UTC", "09:05:07 UTC" },
        .{ &cet, "09:05:07 CET", "09:05:07 UTC+01:00" },
        // tz's "-03" is a number, not a name.
        .{ &santiago, "09:05:07 UTC-3", "09:05:07 UTC-03:00" },
    };
    for (cases) |c| {
        const z = try ZonedDateTime.fromLocal(local, c[0], .compatible);
        try expectFormat(c[1], z, .{ .time = .long });
        try expectFormat(c[2], z, .{ .time = .full });
        try expectFormat("09:05:07", z, .{ .time = .medium });
    }
    const z = try ZonedDateTime.fromLocal(local, &cet, .compatible);
    try expectFormat("09:05 CET", z, .{ .fields = .{ .hour = true, .minute = true, .zone = .abbreviation } });
    try expectFormat("09:05 UTC+1", z, .{ .fields = .{ .hour = true, .minute = true, .zone = .offset } });
    try expectFormat("9 Dec 2026, 09:05 UTC+1", z, .{ .fields = .{ .day = .numeric, .month = .short, .year = .numeric, .hour = true, .minute = true, .zone = .offset } });
}

test "#582: each supported field set, as a table" {
    const dt: PlainDateTime = .{ .date = dec9, .time = morning };
    const F = Fields(PlainDateTime);
    const cases = [_]struct { F, []const u8 }{
        .{ .{ .day = .numeric, .month = .numeric, .year = .numeric }, "09/12/2026" },
        .{ .{ .day = .numeric, .month = .numeric, .year = .two_digit }, "09/12/26" },
        .{ .{ .weekday = .short, .day = .numeric, .month = .numeric, .year = .numeric }, "Wed 09/12/2026" },
        .{ .{ .day = .numeric, .month = .short, .year = .numeric }, "9 Dec 2026" },
        .{ .{ .day = .two_digit, .month = .short, .year = .numeric }, "09 Dec 2026" },
        .{ .{ .day = .numeric, .month = .long, .year = .numeric }, "9 December 2026" },
        .{ .{ .weekday = .short, .day = .numeric, .month = .short, .year = .numeric }, "Wed 9 Dec 2026" },
        .{ .{ .weekday = .long, .day = .numeric, .month = .long, .year = .numeric }, "Wednesday 9 December 2026" },
        .{ .{ .month = .short, .year = .numeric }, "Dec 2026" },
        .{ .{ .month = .numeric, .year = .numeric }, "12/2026" },
        .{ .{ .day = .numeric, .month = .short }, "9 Dec" },
        .{ .{ .weekday = .short, .day = .numeric, .month = .short }, "Wed 9 Dec" },
        .{ .{ .day = .numeric, .month = .numeric }, "09/12" },
        .{ .{ .weekday = .short, .day = .numeric, .month = .numeric }, "Wed 09/12" },
        .{ .{ .month = .long }, "December" },
        .{ .{ .month = .numeric }, "12" },
        .{ .{ .weekday = .short }, "Wed" },
        .{ .{ .weekday = .long }, "Wednesday" },
        .{ .{ .weekday = .numeric }, "Wed" },
        .{ .{ .weekday = .short, .day = .numeric }, "Wed 9" },
        .{ .{ .day = .numeric }, "9" },
        .{ .{ .year = .numeric }, "2026" },
        .{ .{ .hour = true, .minute = true }, "09:05" },
        .{ .{ .hour = true, .minute = true, .second = true }, "09:05:07" },
        .{ .{ .hour = true }, "09" },
        .{ .{ .minute = true, .second = true }, "05:07" },
        .{ .{ .day = .numeric, .month = .short, .year = .numeric, .hour = true, .minute = true }, "9 Dec 2026, 09:05" },
        .{ .{ .day = .numeric, .month = .long, .year = .numeric, .hour = true, .minute = true }, "9 December 2026 at 09:05" },
        .{ .{ .day = .numeric, .month = .numeric, .year = .numeric, .hour = true, .minute = true }, "09/12/2026, 09:05" },
    };
    for (cases) |c| try expectFormat(c[1], dt, .{ .fields = c[0] });
    // Fields win over styles.
    try expectFormat("9 Dec", dt, .{ .date = .full, .time = .full, .fields = .{ .day = .numeric, .month = .short } });
    // The 12-hour clock's sets.
    try expectFormat("9:05 AM", dt, .{ .clock = .h12, .fields = .{ .hour = true, .minute = true } });
    try expectFormat("9:05:07 AM", dt, .{ .clock = .h12, .fields = .{ .hour = true, .minute = true, .second = true } });
    try expectFormat("9 AM", dt, .{ .clock = .h12, .fields = .{ .hour = true } });
    // This year's left out, unless nothing else is shown.
    try expectFormat("Wed 9 Dec", dt, .{ .omit_current_year = dec9, .fields = .{ .weekday = .short, .day = .numeric, .month = .short, .year = .numeric } });
    try expectFormat("2026", dt, .{ .omit_current_year = dec9, .fields = .{ .year = .numeric } });
    // Plain dates and times take theirs.
    try expectFormat("9 Dec", dec9, .{ .fields = .{ .day = .numeric, .month = .short } });
    try expectFormat("09:05", morning, .{ .fields = .{ .hour = true, .minute = true } });
}

test "#582: field sets outside the table are refused" {
    const dt: PlainDateTime = .{ .date = dec9, .time = morning };
    const F = Fields(PlainDateTime);
    const refused = [_]F{
        .{},
        .{ .minute = true },
        .{ .second = true },
        .{ .hour = true, .second = true },
        .{ .weekday = .short, .year = .numeric },
        .{ .day = .numeric, .year = .numeric },
        .{ .weekday = .short, .month = .short },
    };
    var buf: [64]u8 = undefined;
    for (refused) |fields| {
        var w: std.Io.Writer = .fixed(&buf);
        try testing.expectError(error.UnsupportedFields, format(&w, dt, .{ .fields = fields }));
        var parts: [8]Part = undefined;
        try testing.expectError(error.UnsupportedFields, formatParts(&parts, &buf, dt, .{ .fields = fields }));
    }
}

test "#582: the clock: the app's, then the language's (the desktop's is #577)" {
    var twelve = english;
    twelve.clock = .h12;
    try testing.expectEqual(Clock.h12, resolveClock(.h12, &english));
    try testing.expectEqual(Clock.h23, resolveClock(.h23, &twelve));
    try testing.expectEqual(Clock.h23, resolveClock(null, &english));
    try testing.expectEqual(Clock.h12, resolveClock(null, &twelve));
    try expectFormat("09:05", morning, .{ .time = .short, .names = &english });
    try expectFormat("9:05 AM", morning, .{ .time = .short, .names = &twelve });
    try expectFormat("09:05", morning, .{ .time = .short, .clock = .h23, .names = &twelve });
    try expectFormat("9:05 AM", morning, .{ .time = .short, .clock = .h12, .names = &english });
}

test "#582: parts are typed, adjacent literals joined, and too little room is NoSpaceLeft" {
    const dt: PlainDateTime = .{ .date = dec9, .time = morning };
    var parts: [16]Part = undefined;
    var buf: [64]u8 = undefined;
    const got = try formatParts(&parts, &buf, dt, .{ .date = .full, .time = .short, .clock = .h12 });
    const want = [_]struct { Part.Field, []const u8 }{
        .{ .weekday, "Wednesday" }, .{ .literal, " " }, .{ .day, "9" },     .{ .literal, " " },
        .{ .month, "December" },    .{ .literal, " " }, .{ .year, "2026" }, .{ .literal, " at " },
        .{ .hour, "9" },            .{ .literal, ":" }, .{ .minute, "05" }, .{ .literal, " " },
        .{ .day_period, "AM" },
    };
    try testing.expectEqual(want.len, got.len);
    for (want, got) |e, p| {
        try testing.expectEqual(e[0], p.field);
        try testing.expectEqualStrings(e[1], p.text);
    }
    // Every smaller buffer or parts array fails cleanly.
    for (0..want.len) |n| try testing.expectError(error.NoSpaceLeft, formatParts(parts[0..n], &buf, dt, .{ .date = .full, .time = .short, .clock = .h12 }));
    for (0.."Wednesday 9 December 2026 at 9:05 AM".len) |n| try testing.expectError(error.NoSpaceLeft, formatParts(&parts, buf[0..n], dt, .{ .date = .full, .time = .short, .clock = .h12 }));
}

test "#582: each pattern letter, as TR35's table describes it" {
    // Saturday 5 September 2026, 14:07:03.123456789.
    const dt: PlainDateTime = .{ .date = .{ .year = 2026, .month = 9, .day = 5 }, .time = .{ .hour = 14, .minute = 7, .second = 3, .nanosecond = 123_456_789 } };
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "y", "2026" },          .{ "yy", "26" },               .{ "yyy", "2026" },                                                      .{ "yyyy", "2026" },
        .{ "yyyyy", "02026" },     .{ "u", "2026" },              .{ "M", "9" },                                                           .{ "MM", "09" },
        .{ "MMM", "Sep" },         .{ "MMMM", "September" },      .{ "MMMMM", "S" },                                                       .{ "L", "9" },
        .{ "LLLL", "September" },  .{ "d", "5" },                 .{ "dd", "05" },                                                         .{ "E", "Sat" },
        .{ "EEE", "Sat" },         .{ "EEEE", "Saturday" },       .{ "EEEEE", "S" },                                                       .{ "a", "PM" },
        .{ "aaaa", "PM" },         .{ "aaaaa", "p" },             .{ "h", "2" },                                                           .{ "hh", "02" },
        .{ "H", "14" },            .{ "HH", "14" },               .{ "K", "2" },                                                           .{ "KK", "02" },
        .{ "k", "14" },            .{ "kk", "14" },               .{ "m", "7" },                                                           .{ "mm", "07" },
        .{ "s", "3" },             .{ "ss", "03" },               .{ "S", "1" },                                                           .{ "SS", "12" },
        .{ "SSS", "123" },         .{ "SSSSSSSSS", "123456789" }, .{ "'o''clock'", "o'clock" },                                            .{ "''", "'" },
        .{ "h 'h' mm", "2 h 07" }, .{ "d/M/y", "5/9/2026" },      .{ "EEEE, d MMMM y 'at' HH:mm", "Saturday, 5 September 2026 at 14:07" }, .{ "", "" },
        .{ "-- --", "-- --" },
    };
    for (cases) |c| try expectPattern(c[1], c[0], dt);
    // Midnight on each hour letter.
    const midnight: PlainTime = .{};
    try expectPattern("12 0 0 24 AM", "h H K k a", midnight);
    // Before year 1.
    try expectPattern("-44 44", "y yy", PlainDate{ .year = -44, .month = 3, .day = 15 });
    // Zones.
    const plus3 = Zone.fixed(3 * 3600);
    const india = Zone.fixed(5 * 3600 + 30 * 60);
    const utc = Zone.fixed(0);
    const cet = try Zone.parsePosix("CET-1CEST,M3.5.0,M10.5.0/3");
    const zcases = [_]struct { *const Zone, []const u8, []const u8 }{
        .{ &plus3, "z zzzz O OOOO", "UTC+3 UTC+03:00 UTC+3 UTC+03:00" },
        .{ &plus3, "X XX XXX x xx xxx", "+03 +0300 +03:00 +03 +0300 +03:00" },
        .{ &india, "X XX XXX x", "+0530 +0530 +05:30 +0530" },
        .{ &utc, "X XX XXX x xx xxx O", "Z Z Z +00 +0000 +00:00 UTC" },
        .{ &cet, "z zzz O", "CEST CEST UTC+2" },
    };
    for (zcases) |c| try expectPattern(c[2], c[1], try ZonedDateTime.fromLocal(dt, c[0], .compatible));
}

test "#797: G, the era: Before Christ up to year 0, Anno Domini after; a language's names (Thai)" {
    try expectPattern("AD 2026", "G y", PlainDate{ .year = 2026, .month = 9, .day = 5 });
    try expectPattern("BC", "GGGG", PlainDate{ .year = 0, .month = 3, .day = 15 });
    try expectPattern("BC", "GGGGG", PlainDate{ .year = -44, .month = 3, .day = 15 });
    // Review of #797: beside an era, `y` is the year of it; `u` signed.
    try expectPattern("BC 45", "G y", PlainDate{ .year = -44, .month = 3, .day = 15 });
    try expectPattern("BC 1", "G y", PlainDate{ .year = 0, .month = 3, .day = 15 });
    try expectPattern("AD 2026", "G y", PlainDate{ .year = 2026, .month = 3, .day = 15 });
    try expectPattern("BC -44", "G u", PlainDate{ .year = -44, .month = 3, .day = 15 });
    var th = english;
    th.eras = .{ "ก่อน ค.ศ.", "ค.ศ." };
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try formatPattern(&w, "G y", PlainDate{ .year = 2026, .month = 9, .day = 5 }, &th);
    try testing.expectEqualStrings("ค.ศ. 2026", w.buffered());
}

test "#797: EEEEEE, CLDR's short weekday (Nynorsk's skeletons use it), as the abbreviated one" {
    try expectPattern("Sat", "EEEEEE", PlainDate{ .year = 2026, .month = 9, .day = 5 });
}

test "#582: patterns zui doesn't take are InvalidPattern" {
    const dt: PlainDateTime = .{ .date = dec9, .time = morning };
    const z = try ZonedDateTime.fromLocal(dt, &Zone.utc, .compatible);
    var buf: [64]u8 = undefined;
    const bad = [_][]const u8{ "GGGGGG", "Q", "q", "w", "W", "D", "F", "g", "e", "c", "B", "b", "A", "n", "N", "dddd", "ddd", "MMMMMM", "EEEEEEE", "hhh", "mmm", "aaaaaa", "SSSSSSSSSS", "zzzzz", "OO", "XXXX", "yyyyyyyyyy", "'unclosed", "d 'x" };
    for (bad) |p| {
        var w: std.Io.Writer = .fixed(&buf);
        try testing.expectError(error.InvalidPattern, formatPattern(&w, p, z, &english));
    }
    // A field the value doesn't have.
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.InvalidPattern, formatPattern(&w, "d MMM HH", dec9, &english));
    try testing.expectError(error.InvalidPattern, formatPattern(&w, "HH:mm d", morning, &english));
    try testing.expectError(error.InvalidPattern, formatPattern(&w, "HH:mm z", dt, &english));
    // Too long.
    const long = [_]u8{'d'} ++ @as([max_pattern]u8, @splat(' '));
    try testing.expectError(error.InvalidPattern, formatPattern(&w, &long, dec9, &english));
}

test "#582: every prefix and mutation of a pattern is text or InvalidPattern, and any field values give text" {
    const z = try ZonedDateTime.fromLocal(.{ .date = dec9, .time = morning }, &Zone.utc, .compatible);
    const seed = "EEEE d MMMM y 'at' h:mm:ss.SSS a zzzz (O, XXX) ''x'' LLLLL kk:KK";
    var out: [16 * 1024]u8 = undefined;
    for (0..seed.len + 1) |n| {
        var w: std.Io.Writer = .fixed(&out);
        formatPattern(&w, seed[0..n], z, &english) catch |e| try testing.expectEqual(error.InvalidPattern, e);
    }
    var p: [seed.len]u8 = seed.*;
    for (0..seed.len) |i| {
        for (0..256) |b| {
            p[i] = @intCast(b);
            var w: std.Io.Writer = .fixed(&out);
            formatPattern(&w, &p, z, &english) catch |e| try testing.expectEqual(error.InvalidPattern, e);
            formatPattern(&w, &p, dec9, &english) catch |e| try testing.expectEqual(error.InvalidPattern, e);
        }
        p[i] = seed[i];
    }
    // Field values past their range: text, no panic.
    const wild: PlainDateTime = .{
        .date = .{ .year = std.math.maxInt(i32), .month = 15, .day = 31 },
        .time = .{ .hour = 31, .minute = 63, .second = 63, .nanosecond = std.math.maxInt(u30) },
    };
    const all = "y yy yyyyyyyyy M MM MMM MMMM MMMMM d dd E EEEE EEEEE a aaaaa h hh H K k m s SSSSSSSSS";
    var w: std.Io.Writer = .fixed(&out);
    try formatPattern(&w, all, wild, &english);
    try formatPattern(&w, all, PlainDateTime{ .date = .{ .year = std.math.minInt(i32), .month = 0, .day = 0 } }, &english);
    for ([_]Style{ .full, .long, .medium, .short }) |s| {
        try format(&w, wild, .{ .date = s, .time = s, .clock = .h12 });
        try format(&w, wild, .{ .date = s, .time = s, .omit_current_year = wild.date });
    }
}

test "#582 review: u is the signed year at any count; an abbreviation is a name only as 3 to 6 ASCII letters; times past their range clamp" {
    try expectPattern("2026 2026 02026", "u uu uuuuu", PlainDateTime{ .date = .{ .year = 2026, .month = 1, .day = 1 } });
    try expectPattern("-0044", "uuuu", PlainDate{ .year = -44, .month = 1, .day = 1 });
    const local: PlainDateTime = .{ .date = dec9, .time = morning };
    for ([_][]const u8{ "<-00>0", "<A\x1bB>-1", "<ABCDEFG>-1", "<Ab>-1" }) |tz| {
        const zone = Zone.parsePosix(tz) catch continue;
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try formatPattern(&w, "z", try ZonedDateTime.fromLocal(local, &zone, .compatible), &english);
        try testing.expect(std.mem.startsWith(u8, w.buffered(), "UTC"));
    }
    try expectPattern("23:59:59", "HH:mm:ss", PlainTime{ .hour = 31, .minute = 63, .second = 63 });
}

test "review of #589: an offset of seconds is never shown as UTC" {
    // 20 seconds behind UTC: a localized GMT offset writes the seconds,
    // an ISO one rounds to +00 but never says Z.
    const behind = try Zone.parsePosix("ABC0:00:20");
    const z = try ZonedDateTime.fromLocal(.{ .date = dec9, .time = morning }, &behind, .compatible);
    try expectPattern("UTC-0:00:20", "O", z);
    try expectPattern("UTC-00:00:20", "OOOO", z);
    try expectPattern("+00", "X", z);
    try expectPattern("+00:00", "XXX", z);
    const utc_z = try ZonedDateTime.fromLocal(.{ .date = dec9, .time = morning }, &Zone.utc, .compatible);
    try expectPattern("Z", "XXX", utc_z);
    try expectPattern("UTC", "O", utc_z);
}
