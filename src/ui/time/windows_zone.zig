// SPDX-License-Identifier: MIT

//! #584: a Windows time zone as a `zui.time` zone, portable (tested everywhere; read on Windows by
//! `local.zig`). Windows names its zones by registry key (`W. Europe Standard Time`); CLDR's windowsZones.xml maps
//! each to an IANA name (`Europe/Berlin`), generated into `windows_zones_table.zig` by tools/gen_windows_zones.zig.
//! The zone's rules come from `GetDynamicTimeZoneInformation`, the year's: a bias and, with daylight time, the days
//! it starts and ends (the `week`th weekday of a month at a time), which is what a POSIX TZ rule says, so the zone is
//! a `posix_tz.Rule` named by its IANA name. Abbreviations are the offsets (`+01`, `-0330`), as tz writes zones with
//! none: Windows' names ("W. Europe Daylight Time") aren't abbreviations.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/api/timezoneapi/ns-timezoneapi-dynamic_time_zone_information,
//! https://github.com/unicode-org/cldr/blob/main/common/supplemental/windowsZones.xml
//!
//! ponytail: the registry's rule for this year only (zones whose rules changed in other years, `HKLM\...\Dynamic
//! DST`, are read as this year's); CLDR's world zone for each key, not the user's territory's; a key CLDR doesn't
//! map keeps its Windows name.

const std = @import("std");
const posix_tz = @import("posix_tz.zig");
const table = @import("windows_zones_table.zig");

/// A `SYSTEMTIME` as `DYNAMIC_TIME_ZONE_INFORMATION` uses it for a transition: `year` 0 and `day` the week (1 to
/// 5, 5 the last) of `day_of_week` (0 Sunday) in `month`; else an absolute date. `month` 0: no transition.
pub const SystemTime = struct {
    year: u16 = 0,
    month: u16 = 0,
    day_of_week: u16 = 0,
    day: u16 = 0,
    hour: u16 = 0,
    minute: u16 = 0,
    second: u16 = 0,
    milliseconds: u16 = 0,
};

/// What Windows says of the local zone (`DYNAMIC_TIME_ZONE_INFORMATION`): biases in minutes west of UTC.
pub const Info = struct {
    bias: i32 = 0,
    standard_bias: i32 = 0,
    daylight_bias: i32 = 0,
    standard_date: SystemTime = .{},
    daylight_date: SystemTime = .{},
    /// `TimeZoneKeyName`, as UTF-8.
    key: []const u8 = "",
    /// "Adjust for daylight saving time automatically" off: the fixed transitions given are used, not the year's
    /// dynamic ones (review: daylight time off is both dates cleared, not this flag).
    dynamic_daylight_disabled: bool = false,
};

/// The IANA zone CLDR gives Windows' `key` (`W. Europe Standard Time` is `Europe/Berlin`), or null.
pub fn ianaOf(key: []const u8) ?[]const u8 {
    var lo: usize = 0;
    var hi: usize = table.zones.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, table.zones[mid].windows, key)) {
            .eq => return table.zones[mid].iana,
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return null;
}

/// A bias in minutes west, held to a day: seconds east.
fn eastOf(minutes_west: i64) i32 {
    return @intCast(-std.math.clamp(minutes_west, -24 * 60 + 1, 24 * 60 - 1) * 60);
}

/// tz's abbreviation for a zone with none: `+01`, `-0330`, `+0545`.
fn abbreviationOf(offset_s: i32) posix_tz.Abbreviation {
    var a: posix_tz.Abbreviation = .{};
    const m: u32 = @abs(offset_s) / 60;
    const sign: u8 = if (offset_s < 0) '-' else '+';
    const text = if (m % 60 == 0)
        std.fmt.bufPrint(&a.bytes, "{c}{d:0>2}", .{ sign, m / 60 }) catch unreachable
    else
        std.fmt.bufPrint(&a.bytes, "{c}{d:0>2}{d:0>2}", .{ sign, m / 60, m % 60 }) catch unreachable;
    a.len = @intCast(text.len);
    return a;
}

/// A transition's `SYSTEMTIME` as a rule's `When`, or null when it isn't one (month 0 or past 12, fields out of
/// range).
fn whenOf(t: SystemTime) ?posix_tz.When {
    if (t.month < 1 or t.month > 12 or t.hour > 24 or t.minute > 59 or t.second > 59) return null;
    const time_s: i32 = @as(i32, t.hour) * 3600 + @as(i32, t.minute) * 60 + t.second;
    if (t.year == 0) {
        if (t.day < 1 or t.day > 5 or t.day_of_week > 6) return null;
        return .{ .day = .{ .month = .{ .month = @intCast(t.month), .week = @intCast(t.day), .weekday = @intCast(t.day_of_week) } }, .time_s = time_s };
    }
    // An absolute date (a zone that changes once): the same day each year, 29 February never counted.
    const days_before = [_]u16{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
    const in_month = [_]u16{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    const day = @min(@max(t.day, 1), in_month[t.month - 1]);
    return .{ .day = .{ .julian = @intCast(days_before[t.month - 1] + day) }, .time_s = time_s };
}

/// `info`'s rule: standard time, and daylight time when it has both its transitions. `StandardBias` only counts
/// with a standard transition, as Windows reads it (review).
pub fn ruleOf(info: Info) posix_tz.Rule {
    const standard_bias: i64 = if (info.standard_date.month != 0) info.standard_bias else 0;
    const standard = eastOf(@as(i64, info.bias) + standard_bias);
    var rule: posix_tz.Rule = .{ .abbreviation = abbreviationOf(standard), .offset_s = standard };
    const start = whenOf(info.daylight_date) orelse return rule;
    const end = whenOf(info.standard_date) orelse return rule;
    const daylight = eastOf(@as(i64, info.bias) + info.daylight_bias);
    if (daylight == standard) return rule;
    rule.daylight = .{ .abbreviation = abbreviationOf(daylight), .offset_s = daylight, .start = start, .end = end };
    return rule;
}

const testing = std.testing;
const zone = @import("zone.zig");
const calendar = @import("calendar.zig");

test "#584: Windows key names to IANA zones, from CLDR's table, sorted for the search" {
    try testing.expectEqualStrings("Europe/Berlin", ianaOf("W. Europe Standard Time").?);
    try testing.expectEqualStrings("Africa/Nairobi", ianaOf("E. Africa Standard Time").?);
    try testing.expectEqualStrings("America/New_York", ianaOf("Eastern Standard Time").?);
    try testing.expectEqualStrings("Asia/Calcutta", ianaOf("India Standard Time").?);
    try testing.expectEqualStrings("Etc/UTC", ianaOf("UTC").?);
    try testing.expectEqual(@as(?[]const u8, null), ianaOf("Nowhere Standard Time"));
    try testing.expectEqual(@as(?[]const u8, null), ianaOf(""));
    for (table.zones[1..], table.zones[0 .. table.zones.len - 1]) |b, a| try testing.expect(std.mem.lessThan(u8, a.windows, b.windows));
    for (table.zones) |e| try testing.expectEqualStrings(e.iana, ianaOf(e.windows).?);
}

/// Seconds since 1970 of a UTC date and time.
fn at(y: i32, m: u4, d: u5, h: i64) i64 {
    const days = (calendar.PlainDate{ .year = y, .month = m, .day = d }).epochDays();
    return @as(i64, days) * 86400 + h * 3600;
}

test "#584: Berlin's information as Windows gives it: the same offsets all year as tz's CET-1CEST,M3.5.0,M10.5.0/3" {
    const berlin = ruleOf(.{
        .bias = -60,
        .daylight_bias = -60,
        .standard_date = .{ .month = 10, .day = 5, .day_of_week = 0, .hour = 3 },
        .daylight_date = .{ .month = 3, .day = 5, .day_of_week = 0, .hour = 2 },
        .key = "W. Europe Standard Time",
    });
    const tz = try posix_tz.parse("CET-1CEST,M3.5.0,M10.5.0/3");
    var t = at(2026, 1, 1, 0);
    while (t < at(2028, 1, 1, 0)) : (t += 1800) try testing.expectEqual(posix_tz.at(&tz, t).offset_s, posix_tz.at(&berlin, t).offset_s);
    try testing.expectEqualStrings("+01", posix_tz.at(&berlin, at(2026, 1, 15, 12)).abbreviation);
    try testing.expectEqualStrings("+02", posix_tz.at(&berlin, at(2026, 7, 15, 12)).abbreviation);
}

test "#584: New York, Kolkata, Nepal and Newfoundland: offsets and tz-style abbreviations" {
    const ny = ruleOf(.{ .bias = 300, .daylight_bias = -60, .standard_date = .{ .month = 11, .day = 1, .hour = 2 }, .daylight_date = .{ .month = 3, .day = 2, .hour = 2 } });
    const tz = try posix_tz.parse("EST5EDT,M3.2.0,M11.1.0");
    var t = at(2026, 1, 1, 0);
    while (t < at(2027, 1, 1, 0)) : (t += 3600) try testing.expectEqual(posix_tz.at(&tz, t).offset_s, posix_tz.at(&ny, t).offset_s);
    try testing.expectEqualStrings("-05", posix_tz.at(&ny, at(2026, 1, 1, 0)).abbreviation);
    const india = ruleOf(.{ .bias = -330 });
    try testing.expectEqual(@as(i32, 19800), india.offset_s);
    try testing.expectEqualStrings("+0530", india.abbreviation.slice());
    try testing.expectEqual(@as(?posix_tz.Daylight, null), india.daylight);
    try testing.expectEqualStrings("+0545", ruleOf(.{ .bias = -345 }).abbreviation.slice());
    try testing.expectEqualStrings("-0330", ruleOf(.{ .bias = 210 }).abbreviation.slice());
}

test "#584: daylight time off, a transition missing or out of range, an absolute date, hostile biases" {
    const dst: Info = .{ .bias = 300, .daylight_bias = -60, .standard_date = .{ .month = 11, .day = 1, .hour = 2 }, .daylight_date = .{ .month = 3, .day = 2, .hour = 2 } };
    // Review: the flag keeps the fixed transitions; cleared dates are what turns daylight time off.
    var fixed_dates = dst;
    fixed_dates.dynamic_daylight_disabled = true;
    try testing.expect(ruleOf(fixed_dates).daylight != null);
    var off = dst;
    off.dynamic_daylight_disabled = true;
    off.standard_date = .{};
    off.daylight_date = .{};
    try testing.expectEqual(@as(?posix_tz.Daylight, null), ruleOf(off).daylight);
    // Review: no standard transition, its bias unread.
    try testing.expectEqualStrings("+0530", ruleOf(.{ .bias = -330, .standard_bias = 60 }).abbreviation.slice());
    var half = dst;
    half.standard_date = .{};
    try testing.expectEqual(@as(?posix_tz.Daylight, null), ruleOf(half).daylight);
    var bad = dst;
    bad.daylight_date.day = 9;
    try testing.expectEqual(@as(?posix_tz.Daylight, null), ruleOf(bad).daylight);
    bad = dst;
    bad.daylight_date.month = 13;
    try testing.expectEqual(@as(?posix_tz.Daylight, null), ruleOf(bad).daylight);
    var fixed = dst;
    fixed.daylight_date = .{ .year = 2026, .month = 3, .day = 31, .hour = 2 };
    fixed.standard_date = .{ .year = 2026, .month = 2, .day = 30, .hour = 2 }; // held to 28
    const r = ruleOf(fixed);
    try testing.expectEqual(posix_tz.Day{ .julian = 90 }, r.daylight.?.start.day);
    try testing.expectEqual(posix_tz.Day{ .julian = 59 }, r.daylight.?.end.day);
    for ([_]i32{ std.math.minInt(i32), std.math.maxInt(i32), -100000, 100000 }) |b| {
        const h = ruleOf(.{ .bias = b, .standard_bias = b, .daylight_bias = b });
        try testing.expect(@abs(h.offset_s) < 86400);
        _ = posix_tz.at(&h, at(2026, 6, 1, 0));
    }
    // A zone made of it is named by its IANA name.
    const z: zone.Zone = .{ .rule = .{ .posix = ruleOf(dst) }, .name = ianaOf("Eastern Standard Time").? };
    try testing.expectEqualStrings("America/New_York", z.id());
}
