// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! ISO 8601 text: a strict parser for the dates, times, date-times,
//! offsets and durations found in files, JSON and APIs, and the writers
//! that go with it. It takes what RFC 3339 and RFC 9557 take, as
//! Temporal reads them: the ISO 8601 subset Temporal accepts.
//!
//! Not for people. Screen readers read `2026-12-09` as digits and
//! dashes, so ISO text is for files, APIs, sortable columns and export,
//! never the only text a person is shown; people's dates are read by
//! the human-facing parser (#588), which tries ISO first.
//!
//! Text is untrusted: at most `max_text` bytes, each read once (work is
//! linear in its length), anything malformed `error.Invalid`, a value
//! past its type's range `error.OutOfRange`, an annotation zui can't
//! honour `error.Unsupported`. Nothing allocates; a zone annotation is
//! returned as a slice of the text, not resolved.
//!
//! ponytail: two departures from Temporal's subset. An offset's
//! fraction of a second (`+01:00:00.5`) is `error.Invalid`: `offset_s`
//! is whole seconds; an `offset_ns: i64` would lift it. Durations are
//! read up to their fields' types, not IsValidDuration's limits (years,
//! months, weeks under 2^32, the time in all under 2^53 seconds): a
//! check of the total after `parseDuration` would make them Temporal's.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc3339,
//! https://www.rfc-editor.org/rfc/rfc9557 (annotations),
//! https://tc39.es/proposal-temporal/#sec-temporal-iso8601grammar,
//! https://www.iso.org/iso-8601-date-and-time-format.html

const std = @import("std");
const calendar = @import("calendar.zig");
const PlainDate = calendar.PlainDate;
const PlainTime = calendar.PlainTime;
const PlainDateTime = calendar.PlainDateTime;
const Duration = calendar.Duration;

/// The longest text read, in bytes; longer is `error.Invalid`.
pub const max_text = 1024;

/// Why text was refused: not ISO 8601 as Temporal reads it (`Invalid`),
/// a value past its range (`OutOfRange`: 30 February, a year past
/// `PlainDate.max`, a duration field past its type), or something zui
/// doesn't do (`Unsupported`: a calendar other than ISO 8601, an
/// unknown annotation marked critical with `!`).
pub const ParseError = error{ Invalid, OutOfRange, Unsupported };

/// What `parse` read. `zone` borrows the text.
pub const Parsed = struct {
    date: PlainDate,
    /// Null for a date alone.
    time: ?PlainTime = null,
    /// The offset from UTC in seconds, east positive; null when none
    /// was written (or `Z`).
    offset_s: ?i32 = null,
    /// The offset was written with seconds (`+00:09:21`, `+00:09:00`):
    /// Temporal matches one without them to the minute only.
    offset_seconds: bool = false,
    /// `Z` was written: the time is UTC, its local offset unknown.
    utc: bool = false,
    /// The zone annotation's text (`Europe/Paris`, `+01:00`), unresolved.
    zone: ?[]const u8 = null,
};

/// Reads a date, a date and time, either with an offset or `Z`, and
/// annotations: `2026-12-09`, `20261209`, `2026-12-09T09:30:15.5+01:00`,
/// `2026-12-09 09:30Z[Europe/Paris][u-ca=iso8601]`. Extended (`-`, `:`)
/// or basic forms, not mixed within the date or the time; `T`, `t` or a
/// space before the time; years of 4 digits or a sign and 6 (not
/// `-000000`); a second of 60 read as 59; at most one zone annotation,
/// first; the first `u-ca` must be `iso8601` (a second one is
/// `error.Invalid` if either is critical); other annotations ignored
/// unless critical (`error.Unsupported`).
pub fn parse(text: []const u8) ParseError!Parsed {
    if (text.len > max_text) return error.Invalid;
    var s: Scanner = .{ .text = text };
    const written = try readDate(&s);
    var out: Parsed = .{ .date = undefined };
    if (s.eatAny("Tt ") != null) {
        out.time = try readTime(&s);
        if (s.eatAny("Zz") != null) {
            out.utc = true;
        } else if (s.peekAny("+-")) {
            const start = s.i;
            out.offset_s = try readOffset(&s, true);
            // `+HH:MM` and `+HHMM` are at most 6 bytes; `+HHMMSS` 7.
            out.offset_seconds = s.i - start > 6;
        }
    }
    const notes = try readAnnotations(&s);
    if (!s.done()) return error.Invalid;
    out.date = try PlainDate.from(written[0], written[1], written[2], .reject);
    if (notes.unsupported) return error.Unsupported;
    out.zone = notes.zone;
    return out;
}

/// The date of `parse`'s text; a time and offset are read and dropped.
/// `Z` is `error.Invalid`: a UTC instant has no local date (Temporal).
pub fn parseDate(text: []const u8) ParseError!PlainDate {
    const p = try parse(text);
    if (p.utc) return error.Invalid;
    return p.date;
}

/// A time of day: `09:30`, `T0930`, `09:30:15.5-05:00`, or a date and
/// time (its time). Without the `T`, text that also reads as a month
/// and day (`1214`, `12-14`) or a year and month (`202112`, `2021-12`)
/// is `error.Invalid`. `Z` is `error.Invalid`, as for `parseDate`.
pub fn parseTime(text: []const u8) ParseError!PlainTime {
    if (text.len > max_text) return error.Invalid;
    if (parse(text)) |p| {
        if (p.utc) return error.Invalid;
        return p.time orelse error.Invalid;
    } else |e| if (e != error.Invalid) return e;

    var s: Scanner = .{ .text = text };
    const designated = s.eatAny("Tt") != null;
    const time = try readTime(&s);
    if (s.peekAny("+-")) _ = try readOffset(&s, true);
    const core = text[0..s.i];
    const notes = try readAnnotations(&s);
    if (!s.done()) return error.Invalid;
    if (!designated and readsAsDate(core)) return error.Invalid;
    if (notes.unsupported) return error.Unsupported;
    return time;
}

/// A date and time, midnight for a date alone. `Z` is `error.Invalid`.
pub fn parseDateTime(text: []const u8) ParseError!PlainDateTime {
    const p = try parse(text);
    if (p.utc) return error.Invalid;
    return .{ .date = p.date, .time = p.time orelse .{} };
}

/// An offset from UTC, in seconds east: `+01:00`, `-05`, `+0530`,
/// `-03:30:15`; hours 0 to 23.
pub fn parseOffset(text: []const u8) ParseError!i32 {
    if (text.len > max_text) return error.Invalid;
    var s: Scanner = .{ .text = text };
    const v = try readOffset(&s, true);
    if (!s.done()) return error.Invalid;
    return v;
}

/// A duration: `P1Y2M3W4DT5H6M7.5S`, `-P1D`, `PT0S`. Units in that
/// order, each at most once, letters of either case; a fraction (1 to 9
/// digits) only on the last unit, and only hours, minutes or seconds
/// (`PT1.5H` is an hour and 30 minutes). A field past its type is
/// `error.OutOfRange`.
pub fn parseDuration(text: []const u8) ParseError!Duration {
    if (text.len > max_text) return error.Invalid;
    var s: Scanner = .{ .text = text };
    const negative = if (s.eatAny("+-")) |c| c == '-' else false;
    if (s.eatAny("Pp") == null) return error.Invalid;
    var out: Duration = .{};
    var next: usize = 0; // index into "YMWDHMS" of the next unit allowed
    var in_time = false;
    var units: usize = 0; // units read so far (since T once in_time)
    var last = false; // a fraction was read: nothing may follow
    var out_of_range = false;
    while (!s.done()) {
        if (last) return error.Invalid;
        if (!in_time and s.eatAny("Tt") != null) {
            in_time = true;
            units = 0;
            continue;
        }
        // Saturating at 2^64: past any field, and linear in the digits.
        var magnitude: i128 = 0;
        const start = s.i;
        while (s.peekDigit()) |d| : (s.i += 1) magnitude = @min(magnitude * 10 + d, 1 << 64);
        if (s.i == start) return error.Invalid;
        const fraction: ?u32 = if (s.eatAny(".,") != null) try readFraction(&s) else null;
        const letter = s.eatAny(if (in_time) "HhMmSs" else "YyMmWwDd") orelse return error.Invalid;
        const unit = (if (in_time) @as(usize, 4) else 0) + std.mem.indexOfScalar(u8, if (in_time) "HMS" else "YMWD", std.ascii.toUpper(letter)).?; // letter is one of them: eatAny
        if (unit < next) return error.Invalid;
        if (fraction != null and !in_time) return error.Invalid;
        next = unit + 1;
        units += 1;
        const value: i128 = if (negative) -magnitude else magnitude;
        switch (unit) {
            inline 0...6 => |u| {
                const name = @typeInfo(Duration).@"struct".field_names[u];
                const T = @FieldType(Duration, name);
                if (std.math.cast(T, value)) |v| @field(out, name) = v else out_of_range = true;
            },
            else => unreachable, // unit < 7: indexOfScalar in 3 or 4 letters
        }
        if (fraction) |f| {
            last = true;
            // The fraction in nanoseconds of the smaller units.
            const ns: i64 = @as(i64, f) * @as(i64, switch (unit) {
                4 => 3600,
                5 => 60,
                else => 1,
            });
            const sign: i64 = if (negative) -1 else 1;
            if (unit == 4) out.minutes = sign * @divTrunc(ns, 60 * std.time.ns_per_s);
            if (unit <= 5) out.seconds = sign * @mod(@divTrunc(ns, std.time.ns_per_s), 60);
            out.nanoseconds = sign * @mod(ns, std.time.ns_per_s);
        }
    }
    if (units == 0) return error.Invalid;
    if (out_of_range) return error.OutOfRange;
    return out;
}

/// Writes an offset of `seconds` east of UTC: `+01:00`, `-05:30`,
/// `+05:30:15` when there are seconds; `+00:00` for none.
pub fn formatOffset(seconds: i32, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const a = @abs(seconds);
    try w.print("{c}{d:0>2}:{d:0>2}", .{ @as(u8, if (seconds < 0) '-' else '+'), a / 3600, a / 60 % 60 });
    if (a % 60 != 0) try w.print(":{d:0>2}", .{a % 60});
}

/// A cursor over the text; every read checks the length.
const Scanner = struct {
    text: []const u8,
    i: usize = 0,

    fn done(s: *const Scanner) bool {
        return s.i >= s.text.len;
    }

    fn peekAny(s: *const Scanner, set: []const u8) bool {
        return !s.done() and std.mem.indexOfScalar(u8, set, s.text[s.i]) != null;
    }

    /// The next byte if it is one of `set`, taken.
    fn eatAny(s: *Scanner, set: []const u8) ?u8 {
        if (!s.peekAny(set)) return null;
        s.i += 1;
        return s.text[s.i - 1];
    }

    fn peekDigit(s: *const Scanner) ?u8 {
        if (s.done() or !std.ascii.isDigit(s.text[s.i])) return null;
        return s.text[s.i] - '0';
    }

    /// Exactly `n` digits as a number, taken; null (nothing taken) when
    /// fewer are there.
    fn digits(s: *Scanner, n: usize) ?u32 {
        if (s.text.len - s.i < n) return null;
        var v: u32 = 0;
        for (s.text[s.i..][0..n]) |c| {
            if (!std.ascii.isDigit(c)) return null;
            v = v * 10 + (c - '0');
        }
        s.i += n;
        return v;
    }
};

/// Year, month and day as written: checked by the grammar, not yet
/// against the calendar (so a syntax error after them comes first).
fn readDate(s: *Scanner) ParseError!struct { i32, i32, i32 } {
    var year: i32 = undefined;
    if (s.eatAny("+-")) |sign| {
        const v: i32 = @intCast(s.digits(6) orelse return error.Invalid);
        if (sign == '-' and v == 0) return error.Invalid;
        year = if (sign == '-') -v else v;
    } else {
        year = @intCast(s.digits(4) orelse return error.Invalid);
    }
    const extended = s.eatAny("-") != null;
    const month = s.digits(2) orelse return error.Invalid;
    if (extended and s.eatAny("-") == null) return error.Invalid;
    const day = s.digits(2) orelse return error.Invalid;
    if (month < 1 or month > 12 or day < 1 or day > 31) return error.Invalid;
    return .{ year, @intCast(month), @intCast(day) };
}

/// `HH`, `HH:MM`, `HHMM`, `HH:MM:SS[.f]`, `HHMMSS[.f]`.
fn readTime(s: *Scanner) ParseError!PlainTime {
    const hour = s.digits(2) orelse return error.Invalid;
    if (hour > 23) return error.Invalid;
    var t: PlainTime = .{ .hour = @intCast(hour) };
    const extended = s.eatAny(":") != null;
    const minute = s.digits(2) orelse return if (extended) error.Invalid else t;
    if (minute > 59) return error.Invalid;
    t.minute = @intCast(minute);
    if (extended and s.eatAny(":") == null) return t;
    const second = s.digits(2) orelse return if (extended) error.Invalid else t;
    if (second > 60) return error.Invalid;
    t.second = @intCast(@min(second, 59));
    if (s.eatAny(".,") != null) t.nanosecond = @intCast(try readFraction(s));
    return t;
}

/// 1 to 9 digits after the decimal sign, as nanoseconds.
fn readFraction(s: *Scanner) ParseError!u32 {
    var v: u32 = 0;
    var n: usize = 0;
    while (s.peekDigit()) |d| : (s.i += 1) {
        if (n == 9) return error.Invalid;
        v = v * 10 + d;
        n += 1;
    }
    if (n == 0) return error.Invalid;
    while (n < 9) : (n += 1) v *= 10;
    return v;
}

/// `±HH`, `±HH:MM`, `±HHMM`, and with `seconds` `±HH:MM:SS`,
/// `±HHMMSS`; in seconds east.
fn readOffset(s: *Scanner, seconds: bool) ParseError!i32 {
    const sign: i32 = if ((s.eatAny("+-") orelse return error.Invalid) == '-') -1 else 1;
    const hours = s.digits(2) orelse return error.Invalid;
    if (hours > 23) return error.Invalid;
    var total: i32 = @intCast(hours * 3600);
    const extended = s.eatAny(":") != null;
    const minutes = s.digits(2) orelse return if (extended) error.Invalid else sign * total;
    if (minutes > 59) return error.Invalid;
    total += @intCast(minutes * 60);
    if (!seconds or (extended and s.eatAny(":") == null)) return sign * total;
    const secs = s.digits(2) orelse return if (extended) error.Invalid else sign * total;
    if (secs > 59) return error.Invalid;
    return sign * (total + @as(i32, @intCast(secs)));
}

const Notes = struct { zone: ?[]const u8 = null, unsupported: bool = false };

/// RFC 9557's suffixes: `[zone]` first, then `[key=value]`s, each with
/// an optional `!` (critical).
fn readAnnotations(s: *Scanner) ParseError!Notes {
    var notes: Notes = .{};
    var first = true;
    var calendar_seen = false;
    var calendar_critical = false;
    while (s.eatAny("[") != null) : (first = false) {
        const critical = s.eatAny("!") != null;
        const end = std.mem.indexOfScalarPos(u8, s.text, s.i, ']') orelse return error.Invalid;
        const body = s.text[s.i..end];
        s.i = end + 1;
        if (std.mem.indexOfScalar(u8, body, '=')) |eq| {
            const key = body[0..eq];
            const value = body[eq + 1 ..];
            if (!validKey(key) or !validValue(value)) return error.Invalid;
            if (std.mem.eql(u8, key, "u-ca")) {
                // Temporal: the first is used; repeats are an error
                // when any is critical.
                if (calendar_seen) {
                    if (critical or calendar_critical) return error.Invalid;
                } else {
                    calendar_seen = true;
                    calendar_critical = critical;
                    if (!std.ascii.eqlIgnoreCase(value, "iso8601")) notes.unsupported = true;
                }
            } else if (critical) notes.unsupported = true;
        } else {
            if (!first or !validZone(body)) return error.Invalid;
            notes.zone = body;
        }
    }
    return notes;
}

/// `[a-z_][a-z0-9_-]*`.
fn validKey(key: []const u8) bool {
    if (key.len == 0 or !(std.ascii.isLower(key[0]) or key[0] == '_')) return false;
    for (key) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) return false;
    return true;
}

/// Alphanumeric components joined by `-`.
fn validValue(value: []const u8) bool {
    var it = std.mem.splitScalar(u8, value, '-');
    while (it.next()) |part| {
        if (part.len == 0) return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

/// An offset to the minute, or an IANA name: components of
/// `[A-Za-z._][A-Za-z0-9._+-]*` joined by `/`, none `.` or `..`.
fn validZone(zone: []const u8) bool {
    if (zone.len > 0 and (zone[0] == '+' or zone[0] == '-')) {
        var s: Scanner = .{ .text = zone };
        _ = readOffset(&s, false) catch return false;
        return s.done();
    }
    var it = std.mem.splitScalar(u8, zone, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (!(std.ascii.isAlphabetic(part[0]) or part[0] == '.' or part[0] == '_')) return false;
        for (part) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '+' or c == '-')) return false;
    }
    return true;
}

/// Whether a time written without `T` (and its offset) also reads as a
/// month and day (`MM-DD`, `MMDD`) or a year and month (`YYYY-MM`,
/// `YYYYMM`): Temporal refuses those as ambiguous.
fn readsAsDate(core: []const u8) bool {
    var md: Scanner = .{ .text = core };
    if (md.digits(2)) |m| {
        _ = md.eatAny("-");
        if (md.digits(2)) |d| {
            if (md.done() and m >= 1 and m <= 12 and d >= 1 and
                d <= (PlainDate{ .year = 2000, .month = @intCast(m), .day = 1 }).daysInMonth()) return true;
        }
    }
    var ym: Scanner = .{ .text = core };
    if (ym.digits(4) == null) return false;
    _ = ym.eatAny("-");
    const m = ym.digits(2) orelse return false;
    return ym.done() and m >= 1 and m <= 12;
}

const testing = std.testing;

fn ymd(y: i32, m: u4, d: u5) PlainDate {
    return .{ .year = y, .month = m, .day = d };
}

fn hms(h: u5, m: u6, s: u6, ns: u30) PlainTime {
    return .{ .hour = h, .minute = m, .second = s, .nanosecond = ns };
}

test "#580: accepted dates and date-times, as Temporal's test262 reads them" {
    const cases = [_]struct { []const u8, Parsed }{
        .{ "1976-11-18", .{ .date = ymd(1976, 11, 18) } },
        .{ "19761118", .{ .date = ymd(1976, 11, 18) } },
        .{ "+001976-11-18", .{ .date = ymd(1976, 11, 18) } },
        .{ "-000001-12-31", .{ .date = ymd(-1, 12, 31) } },
        .{ "+0019761118", .{ .date = ymd(1976, 11, 18) } },
        .{ "-271821-04-19", .{ .date = PlainDate.min } },
        .{ "+275760-09-13", .{ .date = PlainDate.max } },
        .{ "2020-02-29", .{ .date = ymd(2020, 2, 29) } },
        .{ "1976-11-18T15", .{ .date = ymd(1976, 11, 18), .time = hms(15, 0, 0, 0) } },
        .{ "1976-11-18T15:23", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0) } },
        .{ "1976-11-18t15:23:30", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 30, 0) } },
        .{ "1976-11-18 15:23:30", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 30, 0) } },
        .{ "19761118T152330", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 30, 0) } },
        .{ "1976-11-18T1523", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0) } },
        .{ "1976-11-18T15:23:30.1", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 30, 100_000_000) } },
        .{ "1976-11-18T15:23:30,12", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 30, 120_000_000) } },
        .{ "1976-11-18T15:23:30.123456789", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 30, 123_456_789) } },
        .{ "1976-11-18T152330.000000001", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 30, 1) } },
        .{ "2016-12-31T23:59:60", .{ .date = ymd(2016, 12, 31), .time = hms(23, 59, 59, 0) } },
        .{ "2016-12-31T23:59:60.5", .{ .date = ymd(2016, 12, 31), .time = hms(23, 59, 59, 500_000_000) } },
        .{ "1976-11-18T15:23Z", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0), .utc = true } },
        .{ "1976-11-18T15:23z", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0), .utc = true } },
        .{ "1976-11-18T15:23-08", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0), .offset_s = -8 * 3600 } },
        .{ "1976-11-18T15:23+0530", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0), .offset_s = 5 * 3600 + 30 * 60 } },
        .{ "1976-11-18T15:23-08:00", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0), .offset_s = -8 * 3600 } },
        .{ "1976-11-18T15:23+00:00:01", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0), .offset_s = 1 } },
        .{ "1976-11-18T15:23-000001", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0), .offset_s = -1 } },
        .{ "1976-11-18T15:23+23:59", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0), .offset_s = 23 * 3600 + 59 * 60 } },
        .{ "1976-11-18[u-ca=iso8601]", .{ .date = ymd(1976, 11, 18) } },
        .{ "1976-11-18[!u-ca=iso8601]", .{ .date = ymd(1976, 11, 18) } },
        .{ "1976-11-18[u-ca=ISO8601]", .{ .date = ymd(1976, 11, 18) } },
        .{ "1976-11-18[u-ca=iso8601][u-ca=gregory]", .{ .date = ymd(1976, 11, 18) } },
        .{ "1976-11-18[foo=bar]", .{ .date = ymd(1976, 11, 18) } },
        .{ "1976-11-18[_foo-1=bar-baz-2]", .{ .date = ymd(1976, 11, 18) } },
        .{ "1976-11-18[UTC]", .{ .date = ymd(1976, 11, 18), .zone = "UTC" } },
        .{ "1976-11-18[!Europe/Paris]", .{ .date = ymd(1976, 11, 18), .zone = "Europe/Paris" } },
        .{ "1976-11-18T15:23+01:00[Europe/Paris][u-ca=iso8601]", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0), .offset_s = 3600, .zone = "Europe/Paris" } },
        .{ "1976-11-18T15:23Z[America/Argentina/Buenos_Aires]", .{ .date = ymd(1976, 11, 18), .time = hms(15, 23, 0, 0), .utc = true, .zone = "America/Argentina/Buenos_Aires" } },
        .{ "1976-11-18[Etc/GMT+5]", .{ .date = ymd(1976, 11, 18), .zone = "Etc/GMT+5" } },
        .{ "1976-11-18[+01:00]", .{ .date = ymd(1976, 11, 18), .zone = "+01:00" } },
        .{ "1976-11-18[-0530]", .{ .date = ymd(1976, 11, 18), .zone = "-0530" } },
    };
    for (cases) |c| {
        const got = parse(c[0]) catch |e| {
            std.debug.print("{s}: {t}\n", .{ c[0], e });
            return e;
        };
        try testing.expectEqual(c[1].date, got.date);
        try testing.expectEqual(c[1].time, got.time);
        try testing.expectEqual(c[1].offset_s, got.offset_s);
        try testing.expectEqual(c[1].utc, got.utc);
        if (c[1].zone) |z| try testing.expectEqualStrings(z, got.zone.?) else try testing.expectEqual(null, got.zone);
    }
}

test "#580: refused dates and date-times, each with its error" {
    const cases = [_]struct { []const u8, ParseError }{
        .{ "", error.Invalid },
        .{ "2020", error.Invalid },
        .{ "2020-01", error.Invalid },
        .{ "202001", error.Invalid },
        .{ "20-01-01", error.Invalid },
        .{ "020-01-01", error.Invalid },
        .{ "-000000-01-01", error.Invalid },
        .{ "+2020-01-01", error.Invalid },
        .{ "1976-11-1", error.Invalid },
        .{ "2020-0101", error.Invalid },
        .{ "202001-01", error.Invalid },
        .{ "2020-13-01", error.Invalid },
        .{ "2020-00-01", error.Invalid },
        .{ "2020-01-00", error.Invalid },
        .{ "2020-01-32", error.Invalid },
        .{ "2020-02-30", error.OutOfRange },
        .{ "2019-02-29", error.OutOfRange },
        .{ "-271821-04-18", error.OutOfRange },
        .{ "+275760-09-14", error.OutOfRange },
        .{ "+999999-01-01", error.OutOfRange },
        .{ "2020-01-01T", error.Invalid },
        .{ "2020-01-01 ", error.Invalid },
        .{ "2020-01-01T24:00", error.Invalid },
        .{ "2020-01-01T23:60", error.Invalid },
        .{ "2020-01-01T23:59:61", error.Invalid },
        .{ "2020-01-01T1", error.Invalid },
        .{ "2020-01-01T12:0", error.Invalid },
        .{ "2020-01-01T12:00:0", error.Invalid },
        .{ "2020-01-01T12:0000", error.Invalid },
        .{ "2020-01-01T1200:00", error.Invalid },
        .{ "2020-01-01T12:00.5", error.Invalid },
        .{ "2020-01-01T12:00:00.", error.Invalid },
        .{ "2020-01-01T12:00:00.1234567891", error.Invalid },
        .{ "2020-01-01T12:00:00Z+01:00", error.Invalid },
        .{ "2020-01-01Z", error.Invalid },
        .{ "2020-01-01+01:00", error.Invalid },
        .{ "2020-01-01T12:00+24:00", error.Invalid },
        .{ "2020-01-01T12:00+01:60", error.Invalid },
        .{ "2020-01-01T12:00+01:0", error.Invalid },
        .{ "2020-01-01T12:00+01:00:60", error.Invalid },
        .{ "2020-01-01T12:00+01:0000", error.Invalid },
        .{ "2020-01-01T12:00+0100:00", error.Invalid },
        .{ "2020-01-01T12:00+01:00:00.5", error.Invalid },
        .{ "2020-01-01T12:00\xe2\x88\x9201:00", error.Invalid },
        .{ "2020-01-01[u-ca=gregory]", error.Unsupported },
        .{ "2020-01-01[!u-ca=gregory]", error.Unsupported },
        .{ "2020-01-01[!u-ca=iso8601][u-ca=iso8601]", error.Invalid },
        .{ "2020-01-01[u-ca=iso8601][!u-ca=iso8601]", error.Invalid },
        .{ "2020-01-01[!foo=bar]", error.Unsupported },
        .{ "2020-01-01[FOO=bar]", error.Invalid },
        .{ "2020-01-01[foo=]", error.Invalid },
        .{ "2020-01-01[=bar]", error.Invalid },
        .{ "2020-01-01[foo=bar_baz]", error.Invalid },
        .{ "2020-01-01[foo=bar--baz]", error.Invalid },
        .{ "2020-01-01[]", error.Invalid },
        .{ "2020-01-01[UTC", error.Invalid },
        .{ "2020-01-01[UTC][Europe/Paris]", error.Invalid },
        .{ "2020-01-01[u-ca=iso8601][UTC]", error.Invalid },
        .{ "2020-01-01[Europe/../Paris]", error.Invalid },
        .{ "2020-01-01[./x]", error.Invalid },
        .{ "2020-01-01[Europe//Paris]", error.Invalid },
        .{ "2020-01-01[Europe/]", error.Invalid },
        .{ "2020-01-01[1Europe]", error.Invalid },
        .{ "2020-01-01[+01:00:00]", error.Invalid },
        .{ "2020-01-01[!!UTC]", error.Invalid },
        .{ "2020-01-01[UTC]x", error.Invalid },
        .{ "2020-01-01x", error.Invalid },
        .{ "2020-01-01T12:00x", error.Invalid },
        .{ "2026-343", error.Invalid },
        .{ "2026-W50-3", error.Invalid },
        .{ "2020-01-01/2020-02-01", error.Invalid },
        .{ "R2/2020-01-01/P1D", error.Invalid },
        .{ " 2020-01-01", error.Invalid },
    };
    for (cases) |c| {
        const got = parse(c[0]);
        testing.expectError(c[1], got) catch |e| {
            std.debug.print("{s}: {any}\n", .{ c[0], got });
            return e;
        };
    }
}

test "#580: the Plain parsers take what fits them, refuse Z, and a bare time that reads as a month and day or a year and month" {
    try testing.expectEqual(ymd(2026, 12, 9), try parseDate("2026-12-09"));
    try testing.expectEqual(ymd(2026, 12, 9), try parseDate("2026-12-09T09:30+01:00[Europe/Paris]"));
    try testing.expectError(error.Invalid, parseDate("2026-12-09T09:30Z"));

    try testing.expectEqual(PlainDateTime{ .date = ymd(2026, 12, 9) }, try parseDateTime("2026-12-09"));
    try testing.expectEqual(PlainDateTime{ .date = ymd(2026, 12, 9), .time = hms(9, 30, 0, 0) }, try parseDateTime("20261209T0930-05"));
    try testing.expectError(error.Invalid, parseDateTime("2026-12-09T09:30Z"));
    try testing.expectError(error.OutOfRange, parseDateTime("2026-02-30T09:30"));

    const times = [_]struct { []const u8, PlainTime }{
        .{ "09:30", hms(9, 30, 0, 0) },
        .{ "T09:30", hms(9, 30, 0, 0) },
        .{ "t0930", hms(9, 30, 0, 0) },
        .{ "12", hms(12, 0, 0, 0) },
        .{ "09:30:15.5-05:00", hms(9, 30, 15, 500_000_000) },
        .{ "2026-12-09T09:30", hms(9, 30, 0, 0) },
        .{ "T1214", hms(12, 14, 0, 0) },
        .{ "1232", hms(12, 32, 0, 0) },
        .{ "201213", hms(20, 12, 13, 0) },
        .{ "12:14[u-ca=iso8601]", hms(12, 14, 0, 0) },
        .{ "23:59:60", hms(23, 59, 59, 0) },
    };
    for (times) |c| {
        const got = parseTime(c[0]) catch |e| {
            std.debug.print("{s}: {t}\n", .{ c[0], e });
            return e;
        };
        try testing.expectEqual(c[1], got);
    }
    for ([_][]const u8{ "1214", "12-14", "0229", "202112", "201312", "2021-12", "1214[u-ca=iso8601]", "2026-12-09", "09:30Z", "T09:30z", "T", "", "24:00", "T09:30[Europe/Paris" }) |t| {
        testing.expectError(error.Invalid, parseTime(t)) catch |e| {
            std.debug.print("{s}\n", .{t});
            return e;
        };
    }
}

test "#580: offsets read and written" {
    const cases = [_]struct { []const u8, i32 }{
        .{ "+00:00", 0 },
        .{ "-00:00", 0 },
        .{ "+01", 3600 },
        .{ "-05:30", -(5 * 3600 + 30 * 60) },
        .{ "+0530", 5 * 3600 + 30 * 60 },
        .{ "-03:30:15", -(3 * 3600 + 30 * 60 + 15) },
        .{ "+235959", 86399 },
    };
    for (cases) |c| try testing.expectEqual(c[1], try parseOffset(c[0]));
    for ([_][]const u8{ "", "Z", "01:00", "+1", "+24:00", "+01:60", "+01:00:00.5", "+01:00 ", "+01:0" }) |t| {
        try testing.expectError(error.Invalid, parseOffset(t));
    }

    const written = [_]struct { i32, []const u8 }{
        .{ 0, "+00:00" },
        .{ 3600, "+01:00" },
        .{ -(5 * 3600 + 30 * 60), "-05:30" },
        .{ 5 * 3600 + 30 * 60 + 15, "+05:30:15" },
        .{ -1, "-00:00:01" },
        .{ 86399, "+23:59:59" },
    };
    for (written) |c| {
        var buf: [16]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try formatOffset(c[0], &w);
        try testing.expectEqualStrings(c[1], w.buffered());
    }
}

test "#580: every offset within a day round trips through formatOffset and parseOffset; any i32 is written without a panic" {
    var s: i32 = -86399;
    while (s <= 86399) : (s += 1) {
        var buf: [16]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try formatOffset(s, &w);
        try testing.expectEqual(s, try parseOffset(w.buffered()));
    }
    for ([_]i32{ std.math.minInt(i32), std.math.maxInt(i32), 86400, -86400 }) |v| {
        var buf: [32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try formatOffset(v, &w);
        try testing.expect(w.buffered().len > 0);
        _ = parseOffset(w.buffered()) catch {};
    }
}

test "#580: durations read, each with its value or error" {
    const ok = [_]struct { []const u8, Duration }{
        .{ "P1Y2M3W4DT5H6M7.5S", .{ .years = 1, .months = 2, .weeks = 3, .days = 4, .hours = 5, .minutes = 6, .seconds = 7, .nanoseconds = 500_000_000 } },
        .{ "-P1D", .{ .days = -1 } },
        .{ "+P1D", .{ .days = 1 } },
        .{ "PT0S", .{} },
        .{ "P0D", .{} },
        .{ "p1y2m3w4dt5h6m7s", .{ .years = 1, .months = 2, .weeks = 3, .days = 4, .hours = 5, .minutes = 6, .seconds = 7 } },
        .{ "P1M", .{ .months = 1 } },
        .{ "PT1M", .{ .minutes = 1 } },
        .{ "PT1,5S", .{ .seconds = 1, .nanoseconds = 500_000_000 } },
        .{ "PT0.000000001S", .{ .nanoseconds = 1 } },
        .{ "PT1.5H", .{ .hours = 1, .minutes = 30 } },
        .{ "PT1.123456789H", .{ .hours = 1, .minutes = 7, .seconds = 24, .nanoseconds = 444_440_400 } },
        .{ "-PT0.5M", .{ .seconds = -30 } },
        .{ "P1DT0.5M", .{ .days = 1, .seconds = 30 } },
        .{ "P2147483647Y", .{ .years = std.math.maxInt(i32) } },
        .{ "-P2147483648Y", .{ .years = std.math.minInt(i32) } },
        .{ "PT9223372036854775807S", .{ .seconds = std.math.maxInt(i64) } },
        .{ "P00001D", .{ .days = 1 } },
    };
    for (ok) |c| {
        const got = parseDuration(c[0]) catch |e| {
            std.debug.print("{s}: {t}\n", .{ c[0], e });
            return e;
        };
        try testing.expectEqual(c[1], got);
    }
    const bad = [_]struct { []const u8, ParseError }{
        .{ "", error.Invalid },
        .{ "P", error.Invalid },
        .{ "PT", error.Invalid },
        .{ "P1DT", error.Invalid },
        .{ "-P", error.Invalid },
        .{ "1D", error.Invalid },
        .{ "P1", error.Invalid },
        .{ "P1M1Y", error.Invalid },
        .{ "P1D1D", error.Invalid },
        .{ "PT1S1M", error.Invalid },
        .{ "P1H", error.Invalid },
        .{ "PT1D", error.Invalid },
        .{ "P1.5D", error.Invalid },
        .{ "P1.5Y", error.Invalid },
        .{ "PT1.5H1M", error.Invalid },
        .{ "PT1.5M1S", error.Invalid },
        .{ "PT1.S", error.Invalid },
        .{ "PT.5S", error.Invalid },
        .{ "PT0.0000000001S", error.Invalid },
        .{ "P-1D", error.Invalid },
        .{ "--P1D", error.Invalid },
        .{ "P1D ", error.Invalid },
        .{ "P1W2Y", error.Invalid },
        .{ "P2147483648Y", error.OutOfRange },
        .{ "-P2147483649Y", error.OutOfRange },
        .{ "PT9223372036854775808S", error.OutOfRange },
        .{ "PT9223372036854775808.5H", error.OutOfRange },
    };
    for (bad) |c| {
        const got = parseDuration(c[0]);
        testing.expectError(c[1], got) catch |e| {
            std.debug.print("{s}: {any}\n", .{ c[0], got });
            return e;
        };
    }
}

fn expectFormat(expected: []const u8, value: anytype) !void {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{value});
    try testing.expectEqualStrings(expected, w.buffered());
}

test "#580: Duration.format writes ISO 8601, PT0S when zero" {
    try expectFormat("PT0S", Duration{});
    try expectFormat("P1Y2M3W4DT5H6M7.5S", Duration{ .years = 1, .months = 2, .weeks = 3, .days = 4, .hours = 5, .minutes = 6, .seconds = 7, .nanoseconds = 500_000_000 });
    try expectFormat("-P1D", Duration{ .days = -1 });
    try expectFormat("PT1H", Duration{ .hours = 1 });
    try expectFormat("PT0.000000001S", Duration{ .nanoseconds = 1 });
    try expectFormat("-PT1.25S", Duration{ .seconds = -1, .nanoseconds = -250_000_000 });
    try expectFormat("PT3.5S", Duration{ .nanoseconds = 3_500_000_000 });
    try expectFormat("-P2147483648Y", Duration{ .years = std.math.minInt(i32) });
    try expectFormat("PT9223372036854775807.999999999S", Duration{ .seconds = std.math.maxInt(i64), .nanoseconds = 999_999_999 });
    try expectFormat("-PT9223372036854775808.999999999S", Duration{ .seconds = std.math.minInt(i64), .nanoseconds = -999_999_999 });
    // Seconds past an i64 once nanoseconds are added: written, not read back.
    var past: [64]u8 = undefined;
    var pw: std.Io.Writer = .fixed(&past);
    try pw.print("{f}", .{Duration{ .seconds = std.math.maxInt(i64), .nanoseconds = 1_000_000_000 }});
    try testing.expectEqualStrings("PT9223372036854775808S", pw.buffered());
    try testing.expectError(error.OutOfRange, parseDuration(pw.buffered()));
    // Mixed signs: something, no panic.
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{Duration{ .years = 1, .days = -1, .seconds = std.math.minInt(i64), .nanoseconds = std.math.maxInt(i64) }});
}

test "#580: durations round trip through format and parseDuration, at every field's limits" {
    var prng = std.Random.DefaultPrng.init(580);
    const r = prng.random();
    const edges32 = [_]i32{ 0, 1, 59, std.math.maxInt(i32) };
    const edges64 = [_]i64{ 0, 1, 59, 3600, std.math.maxInt(i64) };
    for (0..5000) |i| {
        var d: Duration = .{
            .years = edges32[r.uintLessThan(usize, 4)],
            .months = if (i % 3 == 0) r.int(i32) & std.math.maxInt(i32) else edges32[r.uintLessThan(usize, 4)],
            .weeks = edges32[r.uintLessThan(usize, 4)],
            .days = r.int(i32) & std.math.maxInt(i32),
            .hours = edges64[r.uintLessThan(usize, 5)],
            .minutes = r.int(i64) & std.math.maxInt(i64),
            .seconds = edges64[r.uintLessThan(usize, 5)],
            .nanoseconds = r.intRangeLessThan(i64, 0, 1_000_000_000),
        };
        if (r.boolean()) {
            d = d.negated();
            if (r.boolean()) d.years = std.math.minInt(i32);
        }
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("{f}", .{d});
        try testing.expectEqual(d, try parseDuration(w.buffered()));
    }
}

test "#580: dates round trip through format and parseDate over the whole range" {
    var n: i32 = PlainDate.min.epochDays();
    while (n <= PlainDate.max.epochDays()) : (n += 997) {
        const d = try PlainDate.fromEpochDays(n);
        var buf: [32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("{f}", .{d});
        try testing.expectEqual(d, try parseDate(w.buffered()));
    }
    for ([_]PlainDate{ PlainDate.min, PlainDate.max, ymd(0, 1, 1), ymd(-1, 12, 31), ymd(9999, 12, 31), ymd(10000, 1, 1) }) |d| {
        var buf: [32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("{f}", .{d});
        try testing.expectEqual(d, try parseDate(w.buffered()));
    }
    const dt: PlainDateTime = .{ .date = ymd(2026, 12, 9), .time = hms(9, 30, 15, 120_000_000) };
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{dt});
    try testing.expectEqual(dt, try parseDateTime(w.buffered()));
}

test "#580: times round trip through format and parseTime: every hour, fractions of 1 to 9 digits" {
    for (0..24) |h| {
        var ns: u32 = 0;
        for (0..10) |digits| {
            // `digits` significant digits of fraction, the last one 7.
            if (digits > 0) ns = ns + 7 * std.math.pow(u32, 10, @intCast(9 - digits));
            const t = hms(@intCast(h), 59, 58, @intCast(ns));
            var buf: [32]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try w.print("{f}", .{t});
            try testing.expectEqual(t, try parseTime(w.buffered()));
        }
    }
}

test "#580: date-times round trip through format and parseDateTime at the range's ends" {
    for ([_]PlainDateTime{
        .{ .date = PlainDate.min, .time = .{} },
        .{ .date = PlainDate.max, .time = hms(23, 59, 59, 999_999_999) },
    }) |dt| {
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("{f}", .{dt});
        try testing.expectEqual(dt, try parseDateTime(w.buffered()));
    }
}

/// Calls every parser on `text`: each gives a value or an error.
fn parseAll(text: []const u8) void {
    _ = parse(text) catch {};
    _ = parseDate(text) catch {};
    _ = parseTime(text) catch {};
    _ = parseDateTime(text) catch {};
    _ = parseDuration(text) catch {};
    _ = parseOffset(text) catch {};
}

test "#580: every prefix of an accepted string, and thousands of byte mutations, give a value or an error" {
    const seeds = [_][]const u8{
        "+001976-11-18T15:23:30.123456789-08:00:00[!Europe/Paris][u-ca=iso8601][foo=bar-1]",
        "19761118T152330,1Z[UTC]",
        "-P1Y2M3W4DT5H6M7.123456789S",
        "PT1.5H",
        "T09:30:60-0530[!u-ca=iso8601]",
        "-03:30:15",
    };
    var prng = std.Random.DefaultPrng.init(0x580);
    const r = prng.random();
    const alphabet = "0123456789+-:.,TtZzPYMWDHS[]!=/_ x\x00\xff";
    for (seeds) |seed| {
        for (0..seed.len + 1) |n| parseAll(seed[0..n]);
        var buf: [128]u8 = undefined;
        for (0..3000) |_| {
            @memcpy(buf[0..seed.len], seed);
            var len = seed.len;
            for (0..1 + r.uintLessThan(usize, 4)) |_| {
                const at = r.uintLessThan(usize, len);
                switch (r.uintLessThan(u3, 4)) {
                    0 => buf[at] = alphabet[r.uintLessThan(usize, alphabet.len)],
                    1 => buf[at] = r.int(u8),
                    2 => if (len < buf.len) {
                        std.mem.copyBackwards(u8, buf[at + 1 .. len + 1], buf[at..len]);
                        buf[at] = alphabet[r.uintLessThan(usize, alphabet.len)];
                        len += 1;
                    },
                    else => len = at + 1,
                }
            }
            parseAll(buf[0..len]);
        }
    }
}

test "#580: 10,000-digit fields, huge durations and text over max_text are refused without a panic" {
    var big: [10_010]u8 = undefined;
    @memset(&big, '9');
    big[0] = 'P';
    big[big.len - 1] = 'D';
    try testing.expectError(error.Invalid, parseDuration(&big));
    big[max_text - 1] = 'D';
    try testing.expectError(error.OutOfRange, parseDuration(big[0..max_text]));
    @memcpy(big[0..2], "PT");
    big[max_text - 1] = 'S';
    try testing.expectError(error.OutOfRange, parseDuration(big[0..max_text]));
    @memset(&big, '1');
    big[4] = '-';
    parseAll(&big);
    try testing.expectError(error.Invalid, parse(big[0 .. max_text + 1]));
    try testing.expectError(error.Invalid, parse(big[0..max_text]));
    var annotations: [max_text]u8 = undefined;
    @memcpy(annotations[0..10], "2020-01-01");
    var i: usize = 10;
    while (i + 9 <= annotations.len) : (i += 9) @memcpy(annotations[i..][0..9], "[foo=bar]");
    try testing.expectEqual(ymd(2020, 1, 1), try parseDate(annotations[0..i]));
}

test "#580: every parser refuses text over max_text, even text whose start it would take" {
    // `09:30` and whole annotations, just past max_text: a time once cut.
    var long: [5 + 9 * (max_text / 9 + 1)]u8 = undefined;
    @memcpy(long[0..5], "09:30");
    for (5..long.len) |i| long[i] = "[foo=bar]"[(i - 5) % 9];
    try testing.expectError(error.Invalid, parseTime(&long));
    try testing.expectError(error.Invalid, parse(&long));
    try testing.expectError(error.Invalid, parseDate(&long));
    try testing.expectError(error.Invalid, parseDateTime(&long));
    try testing.expectError(error.Invalid, parseDuration(&long));
    try testing.expectError(error.Invalid, parseOffset(&long));
}

test "#580: a duration with mixed signs is written as text parseDuration refuses, or as its value" {
    try expectFormat("P1DT-1H", Duration{ .days = 1, .hours = -1 });
    try expectFormat("PT-1.5S", Duration{ .seconds = -2, .nanoseconds = 500_000_000 });
    const mixed = [_]Duration{
        .{ .days = 1, .hours = -1 },
        .{ .seconds = -2, .nanoseconds = 500_000_000 },
        .{ .seconds = 2, .nanoseconds = -500_000_000 },
        .{ .years = -1, .months = 1 },
        .{ .days = 1, .seconds = 1, .nanoseconds = -1_000_000_000 },
        .{ .years = 1, .days = -1, .seconds = std.math.minInt(i64), .nanoseconds = std.math.maxInt(i64) },
        .{ .years = std.math.minInt(i32), .weeks = std.math.maxInt(i32), .minutes = std.math.minInt(i64) },
    };
    for (mixed) |d| {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("{f}", .{d});
        const back = parseDuration(w.buffered()) catch continue;
        // Read back: the same amount, field by field once seconds and
        // nanoseconds are taken together.
        inline for (.{ "years", "months", "weeks", "days", "hours", "minutes" }) |name|
            try testing.expectEqual(@field(d, name), @field(back, name));
        try testing.expectEqual(
            @as(i128, d.seconds) * std.time.ns_per_s + d.nanoseconds,
            @as(i128, back.seconds) * std.time.ns_per_s + back.nanoseconds,
        );
    }
}
