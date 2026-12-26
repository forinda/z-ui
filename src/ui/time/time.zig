// SPDX-License-Identifier: MIT

//! Dates and times, as `zui.time`: plain calendar values with no time
//! zone (`PlainDate`, `PlainTime`, `PlainDateTime`) and the `Duration`s
//! between them, and exact time in time zones (`Instant`, `Zone`,
//! `ZonedDateTime`, zones from the tz database's TZif files), after
//! TC39's Temporal; ISO 8601's proleptic Gregorian
//! calendar, counted by Howard Hinnant's day algorithms. Text for
//! people comes from `format` ("9 Dec 2026", `format.zig`) and
//! `relative` ("5 minutes ago", "Yesterday at 14:05"), ranges and
//! durations from `formatRange` and `formatDuration` ("3 – 5 Jan 2026",
//! "1 hour, 30 minutes", `range.zig`), for files from
//! `iso`; text people type ("tomorrow", "next fri 3pm", "12 dec") is
//! read by `natural`; names are English (locales are E31, #439).
//!
//! Which calendar. The Gregorian calendar began on 15 October 1582,
//! when Pope Gregory XIII's bull *Inter gravissimas* replaced the Julian
//! calendar: Thursday 4 October 1582 (Julian) was followed by Friday
//! 15 October, ten days skipped, and century years became leap years
//! only when divisible by 400. Countries took it up one by one (Catholic
//! Europe 1582, Britain and its colonies 1752, Japan 1873, Russia 1918,
//! Greece 1923, Turkey 1926), so the same written date meant different
//! days in different places until then. Years counted from the birth of
//! Christ (Dionysius Exiguus, 525) have no year 0: 1 BC is followed by
//! AD 1.
//!
//! zui uses the proleptic Gregorian calendar, Gregory's rules carried
//! back before 1582, as ISO 8601 does and as Temporal, JavaScript's
//! `Date`, Java's `java.time`, Python's `datetime` and SQL do; years are
//! numbered astronomically, year 0 being 1 BC and -1 being 2 BC, so 0
//! and -4 are leap years. A date before 1582 (or before a country's
//! switch) is therefore computed, not the day its documents give: those
//! are usually Julian. Shakespeare died on 23 April 1616 in England's
//! Julian calendar, which is 3 May 1616 here: the two were ten days
//! apart from 1582 to 1700.
//! ISO 8601 asks that years before 1583 be exchanged only by mutual
//! agreement.
//! ponytail: no Julian or other historical calendars; an app of
//! historical dates needs one, with E31's calendars (#439).
//!
//! Spec: https://tc39.es/proposal-temporal/,
//! https://www.iso.org/iso-8601-date-and-time-format.html,
//! https://howardhinnant.github.io/date_algorithms.html

const calendar = @import("calendar.zig");
const month = @import("month.zig");
const zone = @import("zone.zig");

/// ISO 8601 text: `parse`, `parseDate`, `parseTime`, `parseDateTime`,
/// `parseDuration`, `parseOffset`, `formatOffset`. For files and APIs,
/// not people.
pub const iso = @import("iso.zig");
/// Dates typed in words (`natural.parse`): "tomorrow", "next fri 3pm",
/// "12 dec", "13/02/2027", against a reference day; for people, not
/// files.
pub const natural = @import("natural.zig");

/// A day of the week, Monday first.
pub const Weekday = calendar.Weekday;
/// What a date that doesn't exist becomes: `constrain` or `reject`.
pub const Overflow = calendar.Overflow;
/// The units of a `Duration`, largest first.
pub const Unit = calendar.Unit;
/// To the day or to the minute (calendar labels, the date parser).
pub const Grain = calendar.Grain;
/// A day, -271821-04-19 to +275760-09-13.
pub const PlainDate = calendar.PlainDate;
/// A time of day, to the nanosecond.
pub const PlainTime = calendar.PlainTime;
/// A date and a time of day.
pub const PlainDateTime = calendar.PlainDateTime;
/// An amount of calendar time, its fields of one sign.
pub const Duration = calendar.Duration;
/// A month of a year: its weeks (`weeks`) and `cal`'s text (`{f}`).
pub const Month = month.Month;
/// Dates `start` to `end`, a step apart: made by `days`.
pub const Days = month.Days;
/// Dates from `start` to `end`, both included, each `start` and a whole
/// number of steps; both ends clamped to real dates first.
pub const days = month.days;
/// The nth weekday of a month (n 1 to 5), or counted from its end (-1
/// the last); null when it has none.
pub const nthWeekday = month.nthWeekday;
/// The day of an ISO 8601 week date.
pub const fromWeek = month.fromWeek;
/// A point on the UTC time line, to the nanosecond.
pub const Instant = zone.Instant;
/// A time zone: from a TZif file, a POSIX TZ string or a fixed offset.
pub const Zone = zone.Zone;
/// An instant seen in a zone: exact time and its wall clock reading.
pub const ZonedDateTime = zone.ZonedDateTime;
/// Which instant a skipped or repeated wall time stands for.
pub const Disambiguation = zone.Disambiguation;
/// TZif files (the tz database's compiled zones), read defensively.
pub const tzif = @import("tzif.zig");
/// POSIX TZ strings (`EST5EDT,M3.2.0,M11.1.0`).
pub const posix_tz = @import("posix_tz.zig");
/// The system's time zone (`loadLocal`): `$TZ`, `/etc/localtime`.
pub const local = @import("local.zig");
/// The system's time zone, found from `TZ` and `TZDIR`; UTC when it
/// can't be read. Caller frees with `Local.deinit`.
pub const loadLocal = local.loadLocal;
/// #1005: the tz database's zones with their places (`zone1970.tab`).
pub const zones = @import("zones.zig");
/// #1005: sunrise, sunset, solar noon and twilights at a place.
pub const sun = @import("sun.zig");

const fmt = @import("format.zig");
/// A value as people read it ("9 Dec 2026"), by a style or a set of
/// fields; the order and punctuation are `Names`'.
pub const format = fmt.format;
/// `format`'s text as typed `Part`s.
pub const formatParts = fmt.formatParts;
/// A value by a CLDR pattern (`"d MMM y"`), untrusted: the escape hatch.
pub const formatPattern = fmt.formatPattern;
/// The clock a time is shown with: the app's, then the language's.
pub const resolveClock = fmt.resolveClock;
/// How much of a date or time a style shows: full, long, medium, short.
pub const Style = fmt.Style;
/// How a field is written: numeric, two digits, short or long words.
pub const Width = fmt.Width;
/// The 12-hour or the 24-hour clock.
pub const Clock = fmt.Clock;
/// A zone as an offset (`UTC+3`) or its abbreviation where it's a name.
pub const ZoneStyle = fmt.ZoneStyle;
/// The fields to show of a value of a type.
pub const Fields = fmt.Fields;
/// How a value of a type is formatted.
pub const FormatOptions = fmt.Options;
/// A typed piece of formatted text.
pub const Part = fmt.Part;
/// A language's names and patterns; `english` is zui's.
pub const Names = fmt.Names;
/// English, day first: "9 Dec 2026".
pub const english = fmt.english;
/// What `format` fails with.
pub const FormatError = fmt.Error;
/// Relative time: `phrase` ("in 2 hours"), `ago` ("5 minutes ago") and
/// `calendar` ("Yesterday at 14:05"), each saying when its text next
/// changes.
pub const relative = @import("relative.zig");
const range = @import("range.zig");
/// Two values written once, their shared fields once: "3 – 5 Jan
/// 2026", "09:00 – 11:30"; "to" in place of the dash for screen readers.
pub const formatRange = range.formatRange;
/// A `Duration` as "1 hour, 30 minutes", "1 hr, 30 min", "1h 30m" or
/// "1:30:00".
pub const formatDuration = range.formatDuration;
/// What joins a range's ends: `dash` where drawn, `to` in descriptions.
pub const RangeJoiner = range.Joiner;
/// How `formatDuration` writes: long, short, narrow, digital.
pub const DurationStyle = range.DurationStyle;

test {
    _ = calendar;
    _ = month;
    _ = iso;
    _ = natural;
    _ = zone;
    _ = tzif;
    _ = posix_tz;
    _ = local;
    _ = zones;
    _ = sun;
    _ = fmt;
    _ = relative;
    _ = range;
}
