// SPDX-License-Identifier: MIT

//! Exact time and time zones, after Temporal: an `Instant` is a point on
//! the UTC time line (nanoseconds since 1970-01-01, leap seconds
//! ignored); a `Zone` says what the clock on the wall reads at each
//! instant; a `ZonedDateTime` is both, an instant seen in a zone.
//!
//! A zone comes from a TZif file (`tzif.zig`: the tz database's
//! `/usr/share/zoneinfo/Europe/Paris`), a POSIX TZ string
//! (`posix_tz.zig`), or a fixed offset. Going from the wall clock to an
//! instant isn't always one answer: when clocks go forward a wall time
//! is skipped (Paris, 29 March 2026, 02:00 to 03:00: no 02:30), and when
//! they go back one is repeated (25 October 2026, 02:00 to 03:00 twice).
//! `Disambiguation` says which instant to take, as Temporal's option
//! does.
//!
//! Arithmetic follows Temporal too: a `Duration`'s years to days move
//! the wall clock (a day after 12:00 the day before a change is 12:00,
//! 23 or 25 hours later), its hours and smaller move exact time (24
//! hours is 24 hours). `until` counts back the same way: days and
//! larger on the wall clock (12:00 to 12:00 the next day is P1D, though
//! 23 hours), the rest in exact time.
//!
//! Spec: https://tc39.es/proposal-temporal/#sec-temporal-zoneddatetime-objects,
//! https://www.rfc-editor.org/rfc/rfc9557 (`[Zone]` in text)

const std = @import("std");
const calendar = @import("calendar.zig");
const iso = @import("iso.zig");
const posix_tz = @import("posix_tz.zig");
const tzif = @import("tzif.zig");
const PlainDate = calendar.PlainDate;
const PlainTime = calendar.PlainTime;
const PlainDateTime = calendar.PlainDateTime;
const Duration = calendar.Duration;
const Unit = calendar.Unit;
const Overflow = calendar.Overflow;

const ns_per_s = std.time.ns_per_s;
const s_per_day = std.time.s_per_day;
const ns_per_day: i128 = @as(i128, s_per_day) * ns_per_s;

/// Which instant a wall time stands for when the clock skipped it (a
/// gap) or showed it twice (an overlap), as Temporal's option.
pub const Disambiguation = enum {
    /// The later instant in a gap (the time moved forward by the gap),
    /// the earlier in an overlap: what most systems do.
    compatible,
    /// The earlier instant: in a gap, the time moved back by the gap.
    earlier,
    /// The later instant: in a gap, the time moved forward by the gap.
    later,
    /// `error.Skipped` in a gap, `error.Ambiguous` in an overlap.
    reject,
};

/// A point on the UTC time line, to the nanosecond, leap seconds
/// ignored; Temporal's range, 100,000,000 days either side of
/// 1970-01-01.
///
/// Its field is public: an `ns` past the range is taken as the range's
/// end where an instant is read.
pub const Instant = struct {
    /// Nanoseconds since 1970-01-01T00:00:00Z.
    ns: i96,

    /// The first and last instants there are.
    pub const min: Instant = .{ .ns = -max_ns };
    pub const max: Instant = .{ .ns = max_ns };

    const max_ns: i96 = 100_000_000 * @as(i96, ns_per_day);

    /// `ns` nanoseconds since 1970-01-01; `error.OutOfRange` past
    /// `min` or `max`.
    pub fn fromEpochNanoseconds(ns: i128) error{OutOfRange}!Instant {
        if (ns < -max_ns or ns > max_ns) return error.OutOfRange;
        return .{ .ns = @intCast(ns) };
    }

    /// `s` seconds since 1970-01-01; `error.OutOfRange` past `min` or
    /// `max`.
    pub fn fromEpochSeconds(s: i64) error{OutOfRange}!Instant {
        return fromEpochNanoseconds(@as(i128, s) * ns_per_s);
    }

    /// Whole seconds since 1970-01-01, rounded down.
    pub fn epochSeconds(i: Instant) i64 {
        return @intCast(@divFloor(i.clamped(), ns_per_s));
    }

    /// The instant of a `std.Io.Timestamp` of the real clock
    /// (`std.Io.Clock.real`); `error.OutOfRange` past `min` or `max`.
    pub fn fromTimestamp(t: std.Io.Timestamp) error{OutOfRange}!Instant {
        return fromEpochNanoseconds(t.nanoseconds);
    }

    /// Now, by the system's real-time clock (`std.Io.Clock.real`: the
    /// wall clock, which NTP and the user may move either way).
    pub fn now(io: std.Io) Instant {
        const ns = std.Io.Clock.real.now(io).nanoseconds;
        // A clock set past Temporal's range (±10^8 days) is held at its
        // end.
        return .{ .ns = std.math.clamp(ns, -max_ns, max_ns) };
    }

    /// As a `std.Io.Timestamp` of the real clock.
    pub fn toTimestamp(i: Instant) std.Io.Timestamp {
        return .{ .nanoseconds = i.ns };
    }

    /// Which comes first.
    pub fn compare(a: Instant, b: Instant) std.math.Order {
        return std.math.order(a.ns, b.ns);
    }

    /// `ns` kept within the range.
    fn clamped(i: Instant) i96 {
        return std.math.clamp(i.ns, -max_ns, max_ns);
    }
};

/// A time zone: what the wall clock reads at each instant. Made by
/// `utc`, `fixed`, `parseTzif` (owns memory: `deinit`) or `parsePosix`.
pub const Zone = struct {
    rule: Rule,
    /// The zone's name (`Europe/Paris`); empty for a fixed offset, whose
    /// `id` is the offset.
    name: []const u8,
    /// A fixed offset's id, `+01:00`.
    offset_id: [16]u8 = undefined,
    offset_id_len: u8 = 0,

    /// Where the zone's local times come from.
    pub const Rule = union(enum) {
        /// Seconds east of UTC.
        fixed: i32,
        posix: posix_tz.Rule,
        /// Owns its bytes.
        tzif: tzif.Tzif,
    };

    /// Coordinated Universal Time, `UTC`.
    pub const utc: Zone = .{ .rule = .{ .fixed = 0 }, .name = "UTC" };

    /// A zone always `offset_s` seconds east of UTC, rounded to the
    /// minute and kept under a day either way, as Temporal's offset
    /// zones; its `id` and abbreviation are the offset, `+05:30`.
    pub fn fixed(offset_s: i32) Zone {
        const offset = std.math.clamp(roundedToMinute(offset_s), -(s_per_day - 60), s_per_day - 60);
        var z: Zone = .{ .rule = .{ .fixed = offset }, .name = "" };
        var w: std.Io.Writer = .fixed(&z.offset_id);
        iso.formatOffset(offset, &w) catch unreachable; // at most "+23:59:59"
        z.offset_id_len = @intCast(w.end);
        return z;
    }

    /// The zone of a TZif file's `bytes` (`/usr/share/zoneinfo/<name>`),
    /// named `name`. Copies both; the caller frees with `deinit`.
    /// `error.Malformed` for a file that isn't TZif (`tzif.zig` says
    /// what's checked), before anything is allocated.
    pub fn parseTzif(gpa: std.mem.Allocator, name: []const u8, bytes: []const u8) error{ Malformed, OutOfMemory }!Zone {
        var file = try tzif.Tzif.parse(bytes);
        file.bytes = try gpa.dupe(u8, bytes);
        errdefer gpa.free(file.bytes);
        return .{ .rule = .{ .tzif = file }, .name = try gpa.dupe(u8, name) };
    }

    /// The zone of a POSIX TZ string (`EST5EDT,M3.2.0,M11.1.0`), named
    /// by it; borrows `text`.
    pub fn parsePosix(text: []const u8) error{Malformed}!Zone {
        return .{ .rule = .{ .posix = try posix_tz.parse(text) }, .name = text };
    }

    /// Where `load` looks: the environment's `$TZDIR` (null: none),
    /// else `zoneinfo`.
    pub const LoadOptions = struct {
        env: ?*const std.process.Environ.Map = null,
        zoneinfo: []const u8 = "/usr/share/zoneinfo",
    };

    /// #1005: the zone the tz database names `name` (`Europe/Paris`),
    /// from `$TZDIR` else `opts.zoneinfo`; the caller frees with
    /// `deinit`. Untrusted names: empty, absolute, with `..` or a NUL,
    /// or past `local.max_name` bytes are `NotFound` before any file is
    /// opened, so is a name with no regular TZif file (the tree's
    /// `zone1970.tab` too). Linux only (else `NotFound`).
    pub fn load(gpa: std.mem.Allocator, name: []const u8, opts: LoadOptions) error{ NotFound, OutOfMemory }!Zone {
        return @import("local.zig").loadNamed(gpa, name, opts);
    }

    /// Frees what `parseTzif` allocated; nothing for other zones.
    pub fn deinit(z: *Zone, gpa: std.mem.Allocator) void {
        if (z.rule == .tzif) {
            gpa.free(z.rule.tzif.bytes);
            gpa.free(z.name);
        }
        z.* = undefined;
    }

    /// The zone's name (`Europe/Paris`, `UTC`) or, for a fixed offset,
    /// the offset (`+05:30`). Borrows `z`.
    pub fn id(z: *const Zone) []const u8 {
        if (z.rule == .fixed and z.name.len == 0) return z.offset_id[0..@min(z.offset_id_len, z.offset_id.len)];
        return z.name;
    }

    /// The offset from UTC at `at`, in seconds east.
    pub fn offsetAt(z: *const Zone, at: Instant) i32 {
        return z.localAt(at.epochSeconds()).offset_s;
    }

    /// The abbreviation in use at `at` (`CET`, `EST`; tz writes `+03`
    /// where a zone has none in use); a fixed offset's is its `id`.
    /// Borrows `z`.
    pub fn abbreviationAt(z: *const Zone, at: Instant) []const u8 {
        return z.localAt(at.epochSeconds()).abbreviation;
    }

    /// The instant the wall clock reads `local`, `how` saying which in
    /// a gap or an overlap. `error.OutOfRange` past `Instant`'s range,
    /// `error.Skipped` for a skipped time and `error.Ambiguous` for a
    /// repeated one with `.reject`.
    pub fn instantOf(z: *const Zone, local: PlainDateTime, how: Disambiguation) error{ OutOfRange, Skipped, Ambiguous }!Instant {
        const ns = localNanoseconds(local);
        const s: i64 = @intCast(@divFloor(ns, ns_per_s));
        const p = z.possible(s);
        const t = switch (p.count) {
            1 => p.times[0],
            2 => switch (how) {
                .compatible, .earlier => p.times[0],
                .later => p.times[1],
                .reject => return error.Ambiguous,
            },
            // A gap: the wall time read with the offset before it lands
            // past it (later), with the offset after it before it.
            else => switch (how) {
                .compatible, .later => s - p.before,
                .earlier => s - p.after,
                .reject => return error.Skipped,
            },
        };
        return Instant.fromEpochNanoseconds(@as(i128, t) * ns_per_s + @mod(ns, ns_per_s));
    }

    /// The first instant of `date` on this zone's wall clock: midnight,
    /// or the end of a gap midnight falls in; a date skipped whole
    /// starts where the next one does. `error.OutOfRange` past the
    /// range.
    pub fn startOfDay(z: *const Zone, date: PlainDate) error{OutOfRange}!Instant {
        const midnight = @as(i64, date.clamped().epochDays()) * s_per_day;
        const p = z.possible(midnight);
        var t = p.times[0];
        if (p.count == 0) {
            // Midnight skipped: the day starts at the transition, which
            // is past midnight read with the offset after it and not
            // past it read with the one before.
            t = midnight - p.before;
            const from = Instant.fromEpochSeconds(midnight - p.after) catch return error.OutOfRange;
            if (z.nextTransition(from)) |tr| t = @min(t, tr.epochSeconds());
        }
        return Instant.fromEpochSeconds(t);
    }

    /// The first instant after `after` where the offset or abbreviation
    /// changes; null when it never does (or not within `Instant`'s
    /// range).
    pub fn nextTransition(z: *const Zone, after: Instant) ?Instant {
        const s = after.epochSeconds();
        const t = switch (z.rule) {
            .fixed => return null,
            .posix => |*r| posix_tz.next(r, s),
            .tzif => |*f| f.next(s),
        } orelse return null;
        return Instant.fromEpochSeconds(t) catch null;
    }

    /// The local time at `t` seconds since 1970-01-01 UTC.
    fn localAt(z: *const Zone, t: i64) posix_tz.Local {
        return switch (z.rule) {
            .fixed => |offset| .{ .offset_s = offset, .dst = false, .abbreviation = z.id() },
            .posix => |*r| posix_tz.at(r, t),
            .tzif => |*f| f.at(t),
        };
    }

    /// The instants (seconds) whose wall clock reads `s` seconds since
    /// 1970-01-01 as if UTC: none in a gap, two in an overlap; and the
    /// offsets either side, as Temporal finds them a day either side,
    /// here 26 hours: past any offset a zone can have (POSIX's 24:59:59
    /// and an hour of daylight time, RFC 9636's under 26 hours), so a
    /// zone a day or more ahead or behind still sees both.
    /// ponytail: two transitions within that of a wall time see only
    /// the first and last offsets; no zone has had that since 1970 that
    /// zui knows of. Walk `nextTransition` if one does.
    fn possible(z: *const Zone, s: i64) Possible {
        const probe = s_per_day + 2 * 3600;
        var p: Possible = .{
            .before = z.localAt(s - probe).offset_s,
            .after = z.localAt(s + probe).offset_s,
        };
        for ([_]i32{ p.before, p.after }) |offset| {
            const t = s - offset;
            if (z.localAt(t).offset_s != offset) continue;
            if (p.count == 1 and p.times[0] == t) continue;
            p.times[p.count] = t;
            p.count += 1;
        }
        if (p.count == 2 and p.times[1] < p.times[0]) std.mem.swap(i64, &p.times[0], &p.times[1]);
        return p;
    }

    const Possible = struct { times: [2]i64 = undefined, count: u2 = 0, before: i32, after: i32 };
};

/// An instant in a zone: exact time and its wall clock reading. Borrows
/// `zone`, which must outlive it.
pub const ZonedDateTime = struct {
    instant: Instant,
    zone: *const Zone,

    /// What `parse` refuses beyond `iso.parse`'s errors: a zone
    /// annotation naming another zone, or an offset the zone doesn't
    /// have at that wall time.
    pub const ParseError = iso.ParseError || error{ZoneMismatch};

    /// The instant the wall clock in `zone` reads `local`, as
    /// `Zone.instantOf`.
    pub fn fromLocal(local_time: PlainDateTime, zone: *const Zone, how: Disambiguation) error{ OutOfRange, Skipped, Ambiguous }!ZonedDateTime {
        return .{ .instant = try zone.instantOf(local_time, how), .zone = zone };
    }

    /// The offset from UTC, in seconds east.
    pub fn offset(z: ZonedDateTime) i32 {
        return z.zone.offsetAt(z.instant);
    }

    /// The zone's abbreviation then (`CEST`). Borrows the zone.
    pub fn abbreviation(z: ZonedDateTime) []const u8 {
        return z.zone.abbreviationAt(z.instant);
    }

    /// The wall clock's reading.
    pub fn local(z: ZonedDateTime) PlainDateTime {
        const ns = @as(i128, z.instant.clamped()) + @as(i128, z.offset()) * ns_per_s;
        // A hostile zone's offset can carry it past the dates there
        // are: kept at the range's ends.
        const days = std.math.clamp(@divFloor(ns, ns_per_day), calendar.min_days, calendar.max_days);
        const of_day = std.math.clamp(ns - days * ns_per_day, 0, ns_per_day - 1);
        return .{ .date = calendar.daysToCivil(@intCast(days)), .time = timeOfDay(@intCast(of_day)) };
    }

    /// `by` later (earlier when negative): its years, months, weeks and
    /// days on the wall clock (`overflow` for a day the month lacks; a
    /// wall time that falls in a gap or overlap taken as `.compatible`),
    /// then its hours and smaller in exact time. `error.OutOfRange`
    /// past the range, `error.MixedSigns` for mixed signs.
    pub fn add(z: ZonedDateTime, by: Duration, overflow: Overflow) error{ OutOfRange, MixedSigns }!ZonedDateTime {
        _ = try by.sign();
        var start = z.instant.clamped();
        if (by.years != 0 or by.months != 0 or by.weeks != 0 or by.days != 0) {
            const wall = z.local();
            const date = try wall.date.add(.{ .years = by.years, .months = by.months, .weeks = by.weeks, .days = by.days }, overflow);
            start = (z.zone.instantOf(.{ .date = date, .time = wall.time }, .compatible) catch return error.OutOfRange).ns;
        }
        return .{ .instant = try Instant.fromEpochNanoseconds(@as(i128, start) + calendar.timeNanoseconds(by)), .zone = z.zone };
    }

    /// The time from `z` to `other` (negative when `other` is earlier),
    /// as Temporal's `ZonedDateTime.until` without rounding. With
    /// `largest` a day or larger, on `z`'s zone's wall clock: whole
    /// years, months, weeks and days as `PlainDate.until` counts them
    /// (a day across a DST change is 23 or 25 hours), to the last date
    /// whose wall time of `z` (`.compatible`; on `z`'s own date `z`
    /// itself) doesn't pass `other`, then
    /// the exact time left in hours and smaller. With `largest` an hour
    /// or smaller, exact time. `z.add(z.until(other, u), .constrain)` is
    /// `other`. Where the wall clock would leave the range, exact time
    /// in hours.
    pub fn until(z: ZonedDateTime, other: ZonedDateTime, largest: Unit) Duration {
        const ns1 = z.instant.clamped();
        const ns2 = other.instant.clamped();
        var out: Duration = .{};
        if (@backingInt(largest) >= @backingInt(Unit.hour) or ns1 == ns2) {
            calendar.spread(&out, @as(i128, ns2) - ns1, largest);
            return out;
        }
        // Temporal's DifferenceZonedDateTime.
        const from = z.local();
        const to: ZonedDateTime = .{ .instant = other.instant, .zone = z.zone };
        const end = to.local();
        var rest: i128 = @as(i128, ns2) - ns1;
        if (from.date.compare(end.date) != .eq) {
            const sign: i64 = if (ns2 > ns1) 1 else -1;
            const time_sign: i64 = switch (end.time.compare(from.time)) {
                .lt => -1,
                .eq => 0,
                .gt => 1,
            };
            var correction: i64 = if (time_sign == -sign) 1 else 0;
            const max_correction: i64 = if (sign == 1) 2 else 1;
            while (correction <= max_correction) : (correction += 1) {
                const days = @as(i64, end.date.epochDays()) - correction * sign;
                if (days < calendar.min_days or days > calendar.max_days) break;
                const date = calendar.daysToCivil(@intCast(days));
                // `from`'s own date is `z` itself, not its wall time
                // resolved again (the other of a repeated time).
                const at_ns: i128 = if (date.compare(from.date) == .eq) ns1 else (z.zone.instantOf(.{ .date = date, .time = from.time }, .compatible) catch break).ns;
                const left = @as(i128, ns2) - at_ns;
                if (std.math.sign(left) == -sign) continue;
                out = from.date.until(date, largest);
                rest = left;
                break;
            }
        }
        calendar.spread(&out, rest, .hour);
        return out;
    }

    /// `until` negated.
    pub fn since(z: ZonedDateTime, other: ZonedDateTime, largest: Unit) Duration {
        return z.until(other, largest).negated();
    }

    /// The first instant of its day on the wall clock: midnight, or the
    /// end of a gap that midnight falls in (Santiago, 6 September 2026:
    /// 01:00). `error.OutOfRange` past the range.
    pub fn startOfDay(z: ZonedDateTime) error{OutOfRange}!ZonedDateTime {
        return .{ .instant = try z.zone.startOfDay(z.local().date), .zone = z.zone };
    }

    /// Which comes first (the zones aside).
    pub fn compare(a: ZonedDateTime, b: ZonedDateTime) std.math.Order {
        return a.instant.compare(b.instant);
    }

    /// RFC 9557: the wall time, the offset rounded to the minute (as
    /// Temporal and RFC 3339 write it: Paris's 1891 LMT, +00:09:21, is
    /// `+00:09`), the zone's id, `2026-03-29T03:30:00+02:00[Europe/Paris]`.
    /// For `{f}`; read back by `parse`, but for a `parsePosix` zone,
    /// whose id (the TZ string) isn't an annotation RFC 9557 takes.
    pub fn format(z: ZonedDateTime, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{f}", .{z.local()});
        try iso.formatOffset(roundedToMinute(z.offset()), w);
        try w.print("[{s}]", .{z.zone.id()});
    }

    /// Reads `format`'s text in `zone`: an ISO 8601 date or date-time
    /// (`iso.parse`) with a zone annotation naming `zone` (case aside;
    /// an offset annotation the fixed zone of that offset). An offset
    /// written must be the zone's at that wall time (Temporal's offset
    /// option `reject`; one without seconds matched to the minute, as
    /// `format` writes it), which also picks between a repeated time's
    /// two; `Z` is that instant whatever the wall time; with neither,
    /// `.compatible`. A date alone is its `startOfDay`. No annotation is
    /// `error.Invalid`; one naming another zone, or an offset the zone
    /// doesn't have then, `error.ZoneMismatch`.
    pub fn parse(text: []const u8, zone: *const Zone) ParseError!ZonedDateTime {
        const p = try iso.parse(text);
        const named = p.zone orelse return error.Invalid;
        if (!names(zone, named)) return error.ZoneMismatch;
        const time = p.time orelse return .{ .instant = try zone.startOfDay(p.date), .zone = zone };
        const ns = localNanoseconds(.{ .date = p.date, .time = time });
        if (p.utc) return .{ .instant = try Instant.fromEpochNanoseconds(ns), .zone = zone };
        if (p.offset_s) |written_offset| {
            // Temporal's match-minutes: an offset without seconds is
            // the zone's rounded; one with them (`+00:09:00`) exact.
            const s: i64 = @intCast(@divFloor(ns, ns_per_s));
            const p2 = zone.possible(s);
            for (p2.times[0..p2.count]) |t| {
                const o = s - t;
                if (o == written_offset or (!p.offset_seconds and roundedToMinute(@intCast(o)) == written_offset))
                    return .{ .instant = try Instant.fromEpochNanoseconds(@as(i128, t) * ns_per_s + @mod(ns, ns_per_s)), .zone = zone };
            }
            return error.ZoneMismatch;
        }
        return .{ .instant = zone.instantOf(.{ .date = p.date, .time = time }, .compatible) catch return error.OutOfRange, .zone = zone };
    }
};

/// Whether an annotation's text names `zone`: its name, case aside,
/// or for a fixed zone its offset.
fn names(zone: *const Zone, annotation: []const u8) bool {
    if (annotation.len > 0 and (annotation[0] == '+' or annotation[0] == '-')) {
        const offset = iso.parseOffset(annotation) catch return false;
        return zone.rule == .fixed and zone.rule.fixed == offset;
    }
    return std.ascii.eqlIgnoreCase(annotation, zone.id());
}

/// `offset_s` rounded to the minute, halves away from zero (Temporal's
/// half-expand).
fn roundedToMinute(offset_s: i32) i32 {
    const m = @divTrunc(@as(i64, offset_s) + (if (offset_s < 0) @as(i64, -30) else 30), 60);
    return @intCast(std.math.clamp(m * 60, std.math.minInt(i32) + 60, std.math.maxInt(i32) - 7));
}

/// A wall time in nanoseconds since 1970-01-01 as if UTC; any fields
/// (out of range ones counted as they are).
fn localNanoseconds(t: PlainDateTime) i128 {
    const c = t.time;
    return @as(i128, t.date.epochDays()) * ns_per_day +
        ((@as(i128, c.hour) * 60 + c.minute) * 60 + c.second) * ns_per_s + c.nanosecond;
}

/// The time `ns` nanoseconds after midnight, `ns` within a day.
fn timeOfDay(ns: u64) PlainTime {
    const s = ns / ns_per_s;
    return .{ .hour = @intCast(s / 3600), .minute = @intCast(s / 60 % 60), .second = @intCast(s % 60), .nanosecond = @intCast(ns % ns_per_s) };
}

const testing = std.testing;

fn dt(y: i32, mo: u4, d: u5, h: u5, mi: u6) PlainDateTime {
    return .{ .date = .{ .year = y, .month = mo, .day = d }, .time = .{ .hour = h, .minute = mi } };
}

/// `z` written by `format`.
fn written(z: ZonedDateTime, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try z.format(&w);
    return w.buffered();
}

fn testZone(name: []const u8) !Zone {
    for (tzif.test_zones) |z| if (std.mem.eql(u8, z.name, name)) return Zone.parseTzif(testing.allocator, z.name, z.file);
    unreachable; // a zone the tests have
}

/// The zoned date-time `local` resolves to in `zone`, written out.
fn resolve(zone: *const Zone, local: PlainDateTime, how: Disambiguation, buf: []u8) ![]const u8 {
    return written(try ZonedDateTime.fromLocal(local, zone, how), buf);
}

test "#581: Paris 2026-03-29 02:30 is in a gap: compatible and later move it forward, earlier back, reject refuses" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    var buf: [64]u8 = undefined;
    const t = dt(2026, 3, 29, 2, 30);
    try testing.expectEqualStrings("2026-03-29T03:30:00+02:00[Europe/Paris]", try resolve(&paris, t, .compatible, &buf));
    try testing.expectEqualStrings("2026-03-29T03:30:00+02:00[Europe/Paris]", try resolve(&paris, t, .later, &buf));
    try testing.expectEqualStrings("2026-03-29T01:30:00+01:00[Europe/Paris]", try resolve(&paris, t, .earlier, &buf));
    try testing.expectError(error.Skipped, paris.instantOf(t, .reject));
}

test "#581: Paris 2026-10-25 02:30 is in an overlap: compatible and earlier take summer time, later winter" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    var buf: [64]u8 = undefined;
    const t = dt(2026, 10, 25, 2, 30);
    try testing.expectEqualStrings("2026-10-25T02:30:00+02:00[Europe/Paris]", try resolve(&paris, t, .compatible, &buf));
    try testing.expectEqualStrings("2026-10-25T02:30:00+02:00[Europe/Paris]", try resolve(&paris, t, .earlier, &buf));
    try testing.expectEqualStrings("2026-10-25T02:30:00+01:00[Europe/Paris]", try resolve(&paris, t, .later, &buf));
    try testing.expectError(error.Ambiguous, paris.instantOf(t, .reject));
    // A wall time that is neither has one instant whatever is asked.
    try testing.expectEqualStrings("2026-07-14T12:00:00+02:00[Europe/Paris]", try resolve(&paris, dt(2026, 7, 14, 12, 0), .reject, &buf));
}

test "#581: Apia skipped 30 December 2011, and Lord Howe moves by half an hour" {
    var apia = try testZone("Pacific/Apia");
    defer apia.deinit(testing.allocator);
    var buf: [64]u8 = undefined;
    const t = dt(2011, 12, 30, 12, 0);
    try testing.expectError(error.Skipped, apia.instantOf(t, .reject));
    try testing.expectEqualStrings("2011-12-31T12:00:00+14:00[Pacific/Apia]", try resolve(&apia, t, .compatible, &buf));
    try testing.expectEqualStrings("2011-12-29T12:00:00-10:00[Pacific/Apia]", try resolve(&apia, t, .earlier, &buf));
    var howe = try testZone("Australia/Lord_Howe");
    defer howe.deinit(testing.allocator);
    const gap = dt(2026, 10, 4, 2, 15);
    try testing.expectEqualStrings("2026-10-04T02:45:00+11:00[Australia/Lord_Howe]", try resolve(&howe, gap, .compatible, &buf));
    try testing.expectEqualStrings("2026-10-04T01:45:00+10:30[Australia/Lord_Howe]", try resolve(&howe, gap, .earlier, &buf));
    const overlap = dt(2026, 4, 5, 1, 45);
    try testing.expectEqualStrings("2026-04-05T01:45:00+11:00[Australia/Lord_Howe]", try resolve(&howe, overlap, .earlier, &buf));
    try testing.expectEqualStrings("2026-04-05T01:45:00+10:30[Australia/Lord_Howe]", try resolve(&howe, overlap, .later, &buf));
}

test "#581: a day across a DST change keeps the wall time, 24 hours doesn't; until counts exact hours" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    var buf: [64]u8 = undefined;
    const noon = try ZonedDateTime.fromLocal(dt(2026, 3, 28, 12, 0), &paris, .reject);
    const day = try noon.add(.{ .days = 1 }, .constrain);
    try testing.expectEqualStrings("2026-03-29T12:00:00+02:00[Europe/Paris]", try written(day, &buf));
    const hours = try noon.add(.{ .hours = 24 }, .constrain);
    try testing.expectEqualStrings("2026-03-29T13:00:00+02:00[Europe/Paris]", try written(hours, &buf));
    try testing.expectEqual(Duration{ .minutes = -23 * 60 }, noon.since(day, .minute));
    try testing.expectEqual(Duration{ .hours = -23 }, day.until(noon, .hour));
    // A month back from the gap's wall time lands in it: compatible.
    const april = try ZonedDateTime.fromLocal(dt(2026, 4, 29, 2, 30), &paris, .reject);
    try testing.expectEqualStrings("2026-03-29T03:30:00+02:00[Europe/Paris]", try written(try april.add(.{ .months = -1 }, .constrain), &buf));
    // Days then hours: the hour lands after the day.
    try testing.expectEqualStrings("2026-03-29T13:00:00+02:00[Europe/Paris]", try written(try noon.add(.{ .days = 1, .hours = 1 }, .constrain), &buf));
    try testing.expectError(error.MixedSigns, noon.add(.{ .days = 1, .hours = -1 }, .constrain));
    try testing.expectError(error.OutOfRange, noon.add(.{ .years = 300_000 }, .constrain));
    try testing.expectError(error.OutOfRange, noon.add(.{ .hours = std.math.maxInt(i64) }, .constrain));
}

/// `a.until(b, largest)` is `want`, and adding it to `a` gives `b`.
fn expectUntil(a: ZonedDateTime, b: ZonedDateTime, largest: Unit, want: Duration) !void {
    const d = a.until(b, largest);
    try testing.expectEqual(want, d);
    try testing.expectEqual(b.instant, (try a.add(d, .constrain)).instant);
}

test "#581: until counts wall-clock days and larger, as Temporal: a day across a change is 23 or 25 hours" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    const at = struct {
        fn f(zone: *const Zone, local: PlainDateTime, how: Disambiguation) !ZonedDateTime {
            return ZonedDateTime.fromLocal(local, zone, how);
        }
    }.f;
    const noon = try at(&paris, dt(2026, 3, 28, 12, 0), .reject);
    const next = try at(&paris, dt(2026, 3, 29, 12, 0), .reject);
    try expectUntil(noon, next, .day, .{ .days = 1 });
    try expectUntil(noon, next, .week, .{ .days = 1 });
    try expectUntil(noon, next, .year, .{ .days = 1 });
    try expectUntil(noon, next, .hour, .{ .hours = 23 });
    try expectUntil(next, noon, .day, .{ .days = -1 });
    try testing.expectEqual(Duration{ .days = -1 }, noon.since(next, .day));
    // An hour short of the wall time: no day, 22 hours.
    try expectUntil(noon, try at(&paris, dt(2026, 3, 29, 11, 0), .reject), .day, .{ .hours = 22 });
    // Fall back: the day is 25 hours.
    const fall = try at(&paris, dt(2026, 10, 24, 12, 0), .reject);
    try expectUntil(fall, try at(&paris, dt(2026, 10, 25, 12, 0), .reject), .day, .{ .days = 1 });
    try expectUntil(fall, try at(&paris, dt(2026, 10, 25, 12, 0), .reject), .hour, .{ .hours = 25 });
    // Across the overlap: the repeated 02:30's second is a day and an
    // hour on, its first a day; the two an hour apart on the same day.
    const before = try at(&paris, dt(2026, 10, 24, 2, 30), .reject);
    const first = try at(&paris, dt(2026, 10, 25, 2, 30), .earlier);
    const second = try at(&paris, dt(2026, 10, 25, 2, 30), .later);
    try expectUntil(before, first, .day, .{ .days = 1 });
    try expectUntil(before, second, .day, .{ .days = 1, .hours = 1 });
    try expectUntil(first, second, .day, .{ .hours = 1 });
    // Back from the second: a day back at its wall time is `before`,
    // so a day (25 hours), not the day and hour forward was.
    try expectUntil(second, before, .day, .{ .days = -1 });
    // Months across the gap: 02:30 a month on is 03:30; 03:00 is short
    // of it, so a month and 23.5 hours.
    const feb = try at(&paris, dt(2026, 2, 28, 2, 30), .reject);
    try expectUntil(feb, try at(&paris, dt(2026, 3, 29, 3, 30), .reject), .month, .{ .months = 1, .days = 1 });
    try expectUntil(feb, try at(&paris, dt(2026, 3, 29, 3, 0), .reject), .month, .{ .months = 1, .hours = 23, .minutes = 30 });
    try expectUntil(feb, try at(&paris, dt(2027, 3, 29, 3, 30), .reject), .year, .{ .years = 1, .months = 1, .days = 1, .hours = 1 });
    try expectUntil(feb, try at(&paris, dt(2026, 3, 29, 3, 30), .reject), .week, .{ .weeks = 4, .days = 1 });
}

test "#581: until and add round trip in every unit over many pairs, in zones with gaps, overlaps and a skipped day" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    var apia = try testZone("Pacific/Apia");
    defer apia.deinit(testing.allocator);
    var howe = try testZone("Australia/Lord_Howe");
    defer howe.deinit(testing.allocator);
    const zones = [_]*const Zone{ &paris, &apia, &howe, &Zone.utc };
    // Pairs around changes (Paris spring and fall, Apia's skipped day,
    // Lord Howe's half hours), near each other or a year or so apart.
    const centres = [_]i64{ 1_774_746_000, 1_792_890_000, 1_325_239_200, 1_791_043_200, 1_775_350_800 };
    var prng: std.Random.DefaultPrng = .init(581);
    const r = prng.random();
    for (zones) |zone| for (0..400) |_| {
        const c = centres[r.uintLessThan(usize, centres.len)];
        const a: ZonedDateTime = .{ .instant = try Instant.fromEpochSeconds(c + r.intRangeAtMost(i64, -3 * s_per_day, 3 * s_per_day)), .zone = zone };
        const reach: i64 = if (r.boolean()) 2 * s_per_day else 400 * s_per_day;
        const b: ZonedDateTime = .{ .instant = try Instant.fromEpochSeconds(c + r.intRangeAtMost(i64, -reach, reach)), .zone = zone };
        for (std.enums.values(Unit)) |u| {
            const d = a.until(b, u);
            try testing.expectEqual(b.instant, (try a.add(d, .constrain)).instant);
            const back = a.since(b, u);
            try testing.expectEqual(d, back.negated());
            _ = try d.sign();
        }
    };
}

test "#581: startOfDay is midnight, or the end of a gap midnight falls in" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    var buf: [64]u8 = undefined;
    const t = try ZonedDateTime.fromLocal(dt(2026, 3, 29, 15, 0), &paris, .reject);
    try testing.expectEqualStrings("2026-03-29T00:00:00+01:00[Europe/Paris]", try written(try t.startOfDay(), &buf));
    const santiago = try Zone.parsePosix("<-04>4<-03>,M9.1.6/24,M4.1.6/24");
    const s = try ZonedDateTime.fromLocal(dt(2026, 9, 6, 12, 0), &santiago, .reject);
    try testing.expectEqualStrings("2026-09-06T01:00:00-03:00[<-04>4<-03>,M9.1.6/24,M4.1.6/24]", try written(try s.startOfDay(), &buf));
    // A day whose last hour repeats (Santiago, 4 April 2026: midnight
    // back to 23:00) still starts at its own midnight.
    const back = try ZonedDateTime.fromLocal(dt(2026, 4, 4, 23, 30), &santiago, .earlier);
    try testing.expectEqualStrings("2026-04-04T00:00:00-03:00[<-04>4<-03>,M9.1.6/24,M4.1.6/24]", try written(try back.startOfDay(), &buf));
}

test "#581: format and parse round trip; offsets pick between a repeated time's two, and must be the zone's" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    var buf: [64]u8 = undefined;
    for ([_][]const u8{
        "2026-10-25T02:30:00+01:00[Europe/Paris]",
        "2026-10-25T02:30:00+02:00[Europe/Paris]",
        "2026-12-09T09:30:00.5+01:00[Europe/Paris]",
        "1800-01-01T00:00:00+00:09[Europe/Paris]",
    }) |source| {
        const z = try ZonedDateTime.parse(source, &paris);
        try testing.expectEqualStrings(source, try written(z, &buf));
    }
    const read = [_][2][]const u8{
        .{ "2026-10-25T02:30[europe/paris]", "2026-10-25T02:30:00+02:00[Europe/Paris]" },
        .{ "2026-03-29T02:30[Europe/Paris]", "2026-03-29T03:30:00+02:00[Europe/Paris]" },
        .{ "2026-03-29T00:30Z[Europe/Paris]", "2026-03-29T01:30:00+01:00[Europe/Paris]" },
        .{ "2026-03-29[Europe/Paris]", "2026-03-29T00:00:00+01:00[Europe/Paris]" },
    };
    for (read) |c| try testing.expectEqualStrings(c[1], try written(try ZonedDateTime.parse(c[0], &paris), &buf));
    // An offset with seconds is matched exactly, one without to the
    // minute (Temporal's match-minutes); written rounded to the minute.
    try testing.expectEqualStrings("1800-01-01T00:00:00+00:09[Europe/Paris]", try written(try ZonedDateTime.parse("1800-01-01T00:00:00+00:09:21[Europe/Paris]", &paris), &buf));
    try testing.expectError(error.ZoneMismatch, ZonedDateTime.parse("1800-01-01T00:00:00+00:09:20[Europe/Paris]", &paris));
    try testing.expectError(error.ZoneMismatch, ZonedDateTime.parse("2026-07-14T12:00+01:00[Europe/Paris]", &paris));
    try testing.expectError(error.ZoneMismatch, ZonedDateTime.parse("2026-03-29T02:30+01:00[Europe/Paris]", &paris));
    try testing.expectError(error.ZoneMismatch, ZonedDateTime.parse("2026-07-14T12:00[Europe/London]", &paris));
    try testing.expectError(error.Invalid, ZonedDateTime.parse("2026-07-14T12:00+02:00", &paris));
    try testing.expectError(error.Invalid, ZonedDateTime.parse("2026-07-14T12:00[Europe/Paris", &paris));
    const five = Zone.fixed(5 * 3600 + 30 * 60);
    const z = try ZonedDateTime.parse("2026-07-14T12:00+05:30[+0530]", &five);
    try testing.expectEqualStrings("2026-07-14T12:00:00+05:30[+05:30]", try written(z, &buf));
    try testing.expectEqualStrings("2026-07-14T06:30:00+00:00[UTC]", try written(.{ .instant = z.instant, .zone = &Zone.utc }, &buf));
}

test "#581: instants, timestamps and the range" {
    const i = try Instant.fromEpochSeconds(1_800_000_000);
    try testing.expectEqual(1_800_000_000, i.epochSeconds());
    try testing.expectEqual(i, try Instant.fromTimestamp(i.toTimestamp()));
    try testing.expectEqual(-1, (try Instant.fromEpochNanoseconds(-1)).epochSeconds());
    try testing.expectEqual(Instant.max, try Instant.fromEpochSeconds(8_640_000_000_000));
    try testing.expectError(error.OutOfRange, Instant.fromEpochSeconds(8_640_000_000_001));
    try testing.expectError(error.OutOfRange, Instant.fromEpochNanoseconds(-8_640_000_000_000_000_000_001));
    try testing.expectError(error.OutOfRange, Instant.fromTimestamp(.{ .nanoseconds = std.math.maxInt(i96) }));
    try testing.expectEqual(.lt, Instant.min.compare(Instant.max));
}

test "#581: ids, abbreviations and transitions of each kind of zone" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    const jan = try Instant.fromEpochSeconds(1_767_225_600); // 2026-01-01
    try testing.expectEqualStrings("Europe/Paris", paris.id());
    try testing.expectEqual(3600, paris.offsetAt(jan));
    try testing.expectEqualStrings("CET", paris.abbreviationAt(jan));
    const spring = paris.nextTransition(jan).?;
    try testing.expectEqual(1_774_746_000, spring.epochSeconds()); // 2026-03-29T01:00Z
    try testing.expectEqualStrings("CEST", paris.abbreviationAt(spring));
    try testing.expectEqual(1_792_890_000, paris.nextTransition(spring).?.epochSeconds()); // 2026-10-25T01:00Z
    try testing.expectEqual(null, paris.nextTransition(Instant.max));

    try testing.expectEqualStrings("UTC", Zone.utc.id());
    try testing.expectEqualStrings("UTC", Zone.utc.abbreviationAt(jan));
    try testing.expectEqual(null, Zone.utc.nextTransition(jan));
    const minus = Zone.fixed(-(3 * 3600 + 30 * 60));
    try testing.expectEqualStrings("-03:30", minus.id());
    try testing.expectEqualStrings("-03:30", minus.abbreviationAt(jan));
    try testing.expectEqual(-12600, minus.offsetAt(jan));
    try testing.expectEqualStrings("+00:00", Zone.fixed(0).id());
    // Rounded to the minute, as Temporal's offset zones.
    try testing.expectEqualStrings("+23:59", Zone.fixed(std.math.maxInt(i32)).id());
    try testing.expectEqualStrings("+05:30", Zone.fixed(19815).id());
    try testing.expectEqualStrings("-05:31", Zone.fixed(-19830).id());

    const ny = try Zone.parsePosix("EST5EDT,M3.2.0,M11.1.0");
    try testing.expectEqualStrings("EST5EDT,M3.2.0,M11.1.0", ny.id());
    try testing.expectEqualStrings("EST", ny.abbreviationAt(jan));
    try testing.expectEqual(1_772_953_200, ny.nextTransition(jan).?.epochSeconds()); // 2026-03-08T07:00Z
    try testing.expectError(error.Malformed, Zone.parsePosix("EST"));
}

test "#581: parseTzif frees what it took on every allocation failure, and refuses huge counts before allocating" {
    const paris = tzif.test_zones[1];
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, name: []const u8, bytes: []const u8) !void {
            var z = try Zone.parseTzif(gpa, name, bytes);
            z.deinit(gpa);
        }
    }.run, .{ paris.name, paris.file });
    // timecnt 2^32 - 1 in the second header: Malformed, nothing taken.
    var bytes: [4096]u8 = undefined;
    @memcpy(bytes[0..paris.file.len], paris.file);
    const second = std.mem.indexOfPos(u8, paris.file, 4, "TZif").?;
    std.mem.writeInt(u32, bytes[second + 32 ..][0..4], std.math.maxInt(u32), .big);
    try testing.expectError(error.Malformed, Zone.parseTzif(testing.failing_allocator, "x", bytes[0..paris.file.len]));
}

test "#581: a TZif zone's fields written after parse never panic" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    const f = paris.rule.tzif;
    var copies: [6]Zone = @splat(paris);
    copies[0].rule.tzif.time_count +%= 1;
    copies[1].rule.tzif.chars = std.math.maxInt(usize);
    copies[2].rule.tzif.type_count = std.math.maxInt(u32);
    copies[3].rule.tzif.bytes = f.bytes[0..100];
    copies[4].rule.tzif.char_count = 0;
    copies[5].rule.tzif.time_size = 3;
    for (&copies) |*z| for ([_]i64{ std.math.minInt(i64), 0, 1_800_000_000, std.math.maxInt(i64) }) |t| {
        const i: Instant = .{ .ns = @as(i96, t) * ns_per_s };
        _ = z.offsetAt(i);
        _ = z.abbreviationAt(i);
        _ = z.nextTransition(i);
    };
}

test "#581: any field values never panic" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    const far = [_]Instant{ .{ .ns = std.math.minInt(i96) }, Instant.min, .{ .ns = 0 }, Instant.max, .{ .ns = std.math.maxInt(i96) } };
    const zones = [_]Zone{ paris, Zone.utc, Zone.fixed(std.math.minInt(i32)), Zone.fixed(std.math.maxInt(i32)) };
    var buf: [128]u8 = undefined;
    for (&zones) |*zone| for (far) |i| {
        _ = i.epochSeconds();
        _ = zone.offsetAt(i);
        _ = zone.abbreviationAt(i);
        _ = zone.nextTransition(i);
        const z: ZonedDateTime = .{ .instant = i, .zone = zone };
        _ = z.local();
        _ = try written(z, &buf);
        _ = z.add(.{ .days = 1 }, .constrain) catch {};
        _ = z.add(.{ .years = std.math.minInt(i32), .hours = std.math.minInt(i64) }, .constrain) catch {};
        _ = z.startOfDay() catch {};
        for (far) |j| for (std.enums.values(Unit)) |u| {
            _ = z.until(.{ .instant = j, .zone = zone }, u);
            _ = z.since(.{ .instant = j, .zone = zone }, u);
        };
        for ([_]PlainDateTime{
            .{ .date = .{ .year = std.math.maxInt(i32), .month = 15, .day = 31 }, .time = .{ .hour = 31, .minute = 63, .nanosecond = std.math.maxInt(u30) } },
            .{ .date = .{ .year = std.math.minInt(i32), .month = 0, .day = 0 } },
            .{ .date = PlainDate.max, .time = .{ .hour = 23 } },
            .{ .date = PlainDate.min },
        }) |local| for (std.enums.values(Disambiguation)) |how| {
            _ = zone.instantOf(local, how) catch {};
        };
    };
}

test "#572: Instant.now reads the real clock" {
    const before = std.Io.Clock.real.now(testing.io).nanoseconds;
    const got = Instant.now(testing.io);
    const after = std.Io.Clock.real.now(testing.io).nanoseconds;
    try testing.expect(before <= got.ns and got.ns <= after);
}

test "review of #589: an offset written with seconds must be the zone's to the second" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    _ = try ZonedDateTime.parse("1800-01-01T12:00+00:09[Europe/Paris]", &paris);
    _ = try ZonedDateTime.parse("1800-01-01T12:00+00:09:21[Europe/Paris]", &paris);
    try testing.expectError(error.ZoneMismatch, ZonedDateTime.parse("1800-01-01T12:00+00:09:00[Europe/Paris]", &paris));
    try testing.expectError(error.ZoneMismatch, ZonedDateTime.parse("1800-01-01T12:00+000900[Europe/Paris]", &paris));
}

test "review of #589: until from the second of a repeated time, within its day, counts from it" {
    var paris = try testZone("Europe/Paris");
    defer paris.deinit(testing.allocator);
    const from = try ZonedDateTime.parse("2026-10-25T02:30+01:00[Europe/Paris]", &paris);
    const to = try ZonedDateTime.parse("2026-10-26T02:00+01:00[Europe/Paris]", &paris);
    const d = from.until(to, .day);
    try testing.expectEqual(Duration{ .hours = 23, .minutes = 30 }, d);
    try testing.expectEqual(to.instant, (try from.add(d, .constrain)).instant);
}

test "review of #589: a gap is found in a zone 24 hours or more ahead of UTC" {
    const far = try Zone.parsePosix("STD-24DST,M3.2.0,M11.1.0");
    const z = try ZonedDateTime.fromLocal(.{ .date = .{ .year = 2026, .month = 3, .day = 8 }, .time = .{ .hour = 2, .minute = 30 } }, &far, .compatible);
    try testing.expectEqual(PlainTime{ .hour = 3, .minute = 30 }, z.local().time);
    try testing.expectError(error.Skipped, far.instantOf(.{ .date = .{ .year = 2026, .month = 3, .day = 8 }, .time = .{ .hour = 2, .minute = 30 } }, .reject));
}
