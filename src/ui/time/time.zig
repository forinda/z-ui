// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Dates and times, as `zui.time`: plain calendar values with no time
//! zone (`PlainDate`, `PlainTime`, `PlainDateTime`) and the `Duration`s
//! between them, after TC39's Temporal; ISO 8601's proleptic Gregorian
//! calendar, counted by Howard Hinnant's day algorithms. Names are
//! English and text is ISO's (locales are E31, #439).
//!
//! Spec: https://tc39.es/proposal-temporal/,
//! https://www.iso.org/iso-8601-date-and-time-format.html,
//! https://howardhinnant.github.io/date_algorithms.html

const calendar = @import("calendar.zig");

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

test {
    _ = calendar;
}
