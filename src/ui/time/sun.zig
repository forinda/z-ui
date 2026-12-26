// SPDX-License-Identifier: MIT

//! `zui.time.sun` (#1005): sunrise, sunset, solar noon and the three
//! twilights at a place on a day, by NOAA's solar calculator's
//! equations (Meeus's low-precision solar position: the sun's mean
//! longitude and anomaly, its equation of centre, apparent longitude,
//! the obliquity, the declination and the equation of time), each event
//! worked out at the time it happens (two passes, as NOAA's calculator
//! does). Sunrise and sunset are the sun's centre 0.833° below the
//! horizon (refraction and its radius); twilights 6°, 12°, 18°.
//!
//! The day is the solar day whose noon is nearest noon on the wall
//! clock in the place's zone, so a place far from its zone's meridian
//! (the Line Islands, at UTC+14 and 157° W) gets the sunrise and sunset
//! of its own date. Times are `Instant`s, shown in any zone. Where the
//! sun never reaches an altitude that day (polar night, midnight sun,
//! summer nights with no astronomical darkness) the event says so
//! (`always_above`, `always_below`) instead of a time.
//!
//! ponytail: NOAA's accuracy, about a minute between ±72° from 1800 to
//! 2100, worse nearer the poles and further in time; refraction is the
//! standard 34′ at sea level, not by the place's altitude or the air.
//!
//! Spec: https://gml.noaa.gov/grad/solcalc/calcdetails.html, Meeus,
//! "Astronomical Algorithms" (2nd ed.), ch. 25 and 28.

const std = @import("std");
const calendar = @import("calendar.zig");
const zone = @import("zone.zig");
const PlainDate = calendar.PlainDate;
const Instant = zone.Instant;
const Zone = zone.Zone;

/// When the sun crosses an altitude, or that it doesn't that day.
pub const Event = union(enum) {
    at: Instant,
    /// Above the altitude all day: midnight sun, or no darkness.
    always_above,
    /// Below it all day: polar night.
    always_below,
};

/// A day of the sun at a place.
pub const Day = struct {
    /// The sun at its highest (transit).
    noon: Instant,
    sunrise: Event,
    sunset: Event,
    /// The sun at 6° below the horizon, morning and evening.
    civil_dawn: Event,
    civil_dusk: Event,
    /// At 12°.
    nautical_dawn: Event,
    nautical_dusk: Event,
    /// At 18°.
    astronomical_dawn: Event,
    astronomical_dusk: Event,

    /// Seconds from sunrise to sunset: 0 in polar night, a day's in
    /// midnight sun. A sunrise with no sunset after it (the sun up from
    /// then on) counts to twelve hours after noon, a sunset with none
    /// before it from twelve hours before.
    pub fn daylightSeconds(d: Day) i64 {
        if (d.sunrise == .always_below or d.sunset == .always_below) return 0;
        if (d.sunrise != .at and d.sunset != .at) return std.time.s_per_day;
        const half: i96 = 12 * std.time.ns_per_hour;
        const from = if (d.sunrise == .at) d.sunrise.at.ns else d.noon.ns - half;
        const to = if (d.sunset == .at) d.sunset.at.ns else d.noon.ns + half;
        return @intCast(@divFloor(@max(to - from, 0), std.time.ns_per_s));
    }
};

/// The altitudes, in degrees.
pub const sunrise_altitude = -0.833;
pub const civil_altitude = -6.0;
pub const nautical_altitude = -12.0;
pub const astronomical_altitude = -18.0;

/// The sun at `latitude` degrees north and `longitude` east on `date`,
/// the date being the wall clock's in `place_zone` (the zone the place
/// keeps). `error.InvalidPlace` for a latitude past ±90 or a longitude
/// past ±180, or either not finite.
pub fn day(date: PlainDate, latitude: f64, longitude: f64, place_zone: *const Zone) error{InvalidPlace}!Day {
    if (!std.math.isFinite(latitude) or !std.math.isFinite(longitude) or @abs(latitude) > 90 or @abs(longitude) > 180) return error.InvalidPlace;
    const d = date.clamped();
    // Noon on the wall clock, else (outside the range) noon in UTC.
    const wall_noon: i128 = if (place_zone.instantOf(.{ .date = d, .time = .{ .hour = 12 } }, .compatible)) |i|
        i.ns
    else |_|
        @as(i128, d.epochDays()) * std.time.ns_per_day + 12 * std.time.ns_per_hour;
    // The UTC day whose solar noon (about 720 − 4 × longitude minutes)
    // is nearest it: that guess and the days either side, each noon
    // corrected by the equation of time, the nearest taken.
    const approx_min = @as(f64, @floatFromInt(@divFloor(wall_noon, std.time.ns_per_min)));
    const guess = @round((approx_min - 720 + 4 * longitude) / 1440);
    const wall_f: f64 = @floatFromInt(wall_noon);
    var p: Place = undefined;
    var noon_min: f64 = 0;
    var best = std.math.inf(f64);
    for ([_]f64{ guess - 1, guess, guess + 1 }) |day_n| {
        var c: Place = .{ .lat = latitude, .lon = longitude, .jd0 = day_n + unix_jd, .day_ns = day_n * ns_per_day_f };
        const m = c.noon();
        const off = @abs(c.day_ns + m * std.time.ns_per_min - wall_f);
        if (off < best) {
            best = off;
            p = c;
            noon_min = m;
        }
    }
    return .{
        .noon = p.instant(noon_min),
        .sunrise = p.event(sunrise_altitude, true, noon_min),
        .sunset = p.event(sunrise_altitude, false, noon_min),
        .civil_dawn = p.event(civil_altitude, true, noon_min),
        .civil_dusk = p.event(civil_altitude, false, noon_min),
        .nautical_dawn = p.event(nautical_altitude, true, noon_min),
        .nautical_dusk = p.event(nautical_altitude, false, noon_min),
        .astronomical_dawn = p.event(astronomical_altitude, true, noon_min),
        .astronomical_dusk = p.event(astronomical_altitude, false, noon_min),
    };
}

/// The Julian day of 1970-01-01 0h UT.
const unix_jd = 2440587.5;
const ns_per_day_f: f64 = std.time.ns_per_day;

const Place = struct {
    lat: f64,
    lon: f64,
    /// The Julian day at 0h UT of the day worked out.
    jd0: f64,
    /// That day's start, in ns since 1970 (as a float).
    day_ns: f64,

    /// Solar noon, in minutes after the day's 0h UT.
    fn noon(p: *Place) f64 {
        var t = 720 - 4 * p.lon;
        for (0..2) |_| t = 720 - 4 * p.lon - solar(p.jd0 + t / 1440).eq_time;
        return t;
    }

    /// When the sun crosses `altitude` rising (or setting), in minutes
    /// after the day's 0h UT, from noon out, worked again at that time.
    /// Above the altitude at noon's declination, the sun may still dip
    /// under it by the midnight on the event's side (the declination
    /// moves through the day): looked at there before saying it never
    /// crosses.
    fn event(p: *Place, altitude: f64, rising: bool, noon_min: f64) Event {
        var t = noon_min;
        var at_midnight = false;
        var i: usize = 0;
        while (i < 3) {
            const s = solar(p.jd0 + t / 1440);
            const lat = rad(p.lat);
            const c = (@sin(rad(altitude)) - @sin(lat) * @sin(s.decl)) / (@cos(lat) * @cos(s.decl));
            if (!(c <= 1)) return .always_below; // NaN too: at a pole
            if (c < -1) {
                if (at_midnight) return .always_above;
                at_midnight = true;
                t = if (rising) noon_min - 720 else noon_min + 720;
                continue;
            }
            i += 1;
            const ha = deg(std.math.acos(c));
            const transit = 720 - 4 * p.lon - s.eq_time;
            t = if (rising) transit - 4 * ha else transit + 4 * ha;
        }
        return .{ .at = p.instant(t) };
    }

    fn instant(p: *const Place, minutes: f64) Instant {
        const ns = p.day_ns + minutes * std.time.ns_per_min;
        const clamped = std.math.clamp(ns, @as(f64, @floatFromInt(Instant.min.ns)), @as(f64, @floatFromInt(Instant.max.ns)));
        return .{ .ns = @intFromFloat(clamped) };
    }
};

const Solar = struct {
    /// Declination, radians.
    decl: f64,
    /// The equation of time, minutes.
    eq_time: f64,
};

/// The sun's declination and the equation of time at Julian day `jd`,
/// NOAA's spreadsheet's columns G to V.
fn solar(jd: f64) Solar {
    const t = (jd - 2451545) / 36525; // Julian centuries from J2000
    const l0 = @mod(280.46646 + t * (36000.76983 + t * 0.0003032), 360);
    const m = 357.52911 + t * (35999.05029 - 0.0001537 * t);
    const e = 0.016708634 - t * (0.000042037 + 0.0000001267 * t);
    const c = @sin(rad(m)) * (1.914602 - t * (0.004817 + 0.000014 * t)) +
        @sin(rad(2 * m)) * (0.019993 - 0.000101 * t) + @sin(rad(3 * m)) * 0.000289;
    const omega = 125.04 - 1934.136 * t;
    const app_long = l0 + c - 0.00569 - 0.00478 * @sin(rad(omega));
    const mean_obliq = 23 + (26 + (21.448 - t * (46.815 + t * (0.00059 - t * 0.001813))) / 60) / 60;
    const obliq = rad(mean_obliq + 0.00256 * @cos(rad(omega)));
    const decl = std.math.asin(@sin(obliq) * @sin(rad(app_long)));
    const y = std.math.pow(f64, @tan(obliq / 2), 2);
    const eq = y * @sin(2 * rad(l0)) - 2 * e * @sin(rad(m)) + 4 * e * y * @sin(rad(m)) * @cos(2 * rad(l0)) -
        0.5 * y * y * @sin(4 * rad(l0)) - 1.25 * e * e * @sin(2 * rad(m));
    return .{ .decl = decl, .eq_time = 4 * deg(eq) };
}

fn rad(d: f64) f64 {
    return d * std.math.pi / 180;
}

fn deg(r: f64) f64 {
    return r * 180 / std.math.pi;
}

const testing = std.testing;
const tzif = @import("tzif.zig");

/// `e`'s time in `z` as minutes after local midnight of `date` (a time
/// the next day past 1440).
fn localMinutes(e: Event, z: *const Zone, date: PlainDate) !f64 {
    if (e != .at) return error.NoTime;
    const midnight = try z.instantOf(.{ .date = date }, .compatible);
    return @as(f64, @floatFromInt(e.at.ns - midnight.ns)) / std.time.ns_per_min;
}

/// Within a minute of `hh:mm` local, given to the minute (half a minute
/// more for its rounding).
fn expectAt(e: Event, z: *const Zone, date: PlainDate, hh: f64, mm: f64) !void {
    const got = try localMinutes(e, z, date);
    try testing.expectApproxEqAbs(hh * 60 + mm, got, 1.5);
}

test "#1005: hostile places refused; the poles and the date range never panic" {
    const utc = Zone.utc;
    const d: PlainDate = .{ .year = 2026, .month = 6, .day = 21 };
    for ([_][2]f64{ .{ 91, 0 }, .{ 0, 181 }, .{ std.math.nan(f64), 0 }, .{ 0, std.math.inf(f64) } }) |at| {
        try testing.expectError(error.InvalidPlace, day(d, at[0], at[1], &utc));
    }
    const north = try day(d, 90, 0, &utc);
    try testing.expectEqual(Event.always_above, north.sunrise);
    const south = try day(d, -90, 0, &utc);
    try testing.expectEqual(Event.always_below, south.sunset);
    for ([_]PlainDate{ PlainDate.min, PlainDate.max, .{ .year = 2026, .month = 13, .day = 31 } }) |date| {
        _ = try day(date, 51.5, -0.1, &utc);
    }
}

/// A reference day: the place, its zone's offset, and timeanddate.com's
/// times (HH:MM local; null where the sun doesn't cross that altitude).
const Ref = struct {
    lat: f64,
    lon: f64,
    offset_h: i32,
    date: PlainDate,
    noon: [2]f64,
    rise: ?[2]f64,
    set: ?[2]f64,
    civil: ?[2][2]f64,
    nautical: ?[2][2]f64,
    astronomical: ?[2][2]f64,
};

fn expectEvent(e: Event, z: *const Zone, date: PlainDate, want: ?[2]f64, missing: Event) !void {
    if (want) |w| return expectAt(e, z, date, w[0], w[1]);
    try testing.expectEqual(missing, e);
}

test "#1005: sunrise, sunset, noon and twilights within a minute of timeanddate.com's" {
    // timeanddate.com's tables for 2026 (NOAA's equations give the same
    // within its rounding), at its cities' coordinates.
    const refs = [_]struct { name: []const u8, r: Ref, polar: Event = .always_above }{
        // The equator.
        .{ .name = "Nairobi", .r = .{ .lat = -1.283, .lon = 36.817, .offset_h = 3, .date = .{ .year = 2026, .month = 3, .day = 20 }, .noon = .{ 12, 40 }, .rise = .{ 6, 36 }, .set = .{ 18, 43 }, .civil = .{ .{ 6, 16 }, .{ 19, 4 } }, .nautical = .{ .{ 5, 52 }, .{ 19, 28 } }, .astronomical = .{ .{ 5, 28 }, .{ 19, 52 } } } },
        // Polar night: no sunrise, the twilights still.
        .{ .name = "Tromsø December", .polar = .always_below, .r = .{ .lat = 69.649, .lon = 18.955, .offset_h = 1, .date = .{ .year = 2026, .month = 12, .day = 15 }, .noon = .{ 11, 39 }, .rise = null, .set = null, .civil = .{ .{ 9, 24 }, .{ 13, 53 } }, .nautical = .{ .{ 7, 41 }, .{ 15, 36 } }, .astronomical = .{ .{ 6, 23 }, .{ 16, 54 } } } },
        // Midnight sun.
        .{ .name = "Tromsø June", .r = .{ .lat = 69.649, .lon = 18.955, .offset_h = 2, .date = .{ .year = 2026, .month = 6, .day = 21 }, .noon = .{ 12, 45 }, .rise = null, .set = null, .civil = null, .nautical = null, .astronomical = null } },
        .{ .name = "Tromsø March", .r = .{ .lat = 69.649, .lon = 18.955, .offset_h = 1, .date = .{ .year = 2026, .month = 3, .day = 20 }, .noon = .{ 11, 51 }, .rise = .{ 5, 43 }, .set = .{ 18, 1 }, .civil = .{ .{ 4, 43 }, .{ 19, 2 } }, .nautical = .{ .{ 3, 27 }, .{ 20, 19 } }, .astronomical = .{ .{ 1, 46 }, .{ 22, 4 } } } },
        // The date line: UTC+14 at 157° W, its own date's sun.
        .{ .name = "Kiritimati", .r = .{ .lat = 1.872, .lon = -157.43, .offset_h = 14, .date = .{ .year = 2026, .month = 6, .day = 21 }, .noon = .{ 12, 31 }, .rise = .{ 6, 24 }, .set = .{ 18, 37 }, .civil = .{ .{ 6, 1 }, .{ 19, 0 } }, .nautical = .{ .{ 5, 35 }, .{ 19, 26 } }, .astronomical = .{ .{ 5, 8 }, .{ 19, 53 } } } },
        // No astronomical darkness.
        .{ .name = "London", .r = .{ .lat = 51.508, .lon = -0.126, .offset_h = 1, .date = .{ .year = 2026, .month = 6, .day = 21 }, .noon = .{ 13, 2 }, .rise = .{ 4, 43 }, .set = .{ 21, 21 }, .civil = .{ .{ 3, 55 }, .{ 22, 9 } }, .nautical = .{ .{ 2, 40 }, .{ 23, 23 } }, .astronomical = null } },
        .{ .name = "Sydney", .r = .{ .lat = -33.868, .lon = 151.207, .offset_h = 11, .date = .{ .year = 2026, .month = 12, .day = 21 }, .noon = .{ 12, 53 }, .rise = .{ 5, 40 }, .set = .{ 20, 5 }, .civil = .{ .{ 5, 11 }, .{ 20, 34 } }, .nautical = .{ .{ 4, 35 }, .{ 21, 10 } }, .astronomical = .{ .{ 3, 56 }, .{ 21, 49 } } } },
    };
    for (refs) |ref| {
        errdefer std.debug.print("{s}\n", .{ref.name});
        const r = ref.r;
        const z = Zone.fixed(r.offset_h * 3600);
        const d = try day(r.date, r.lat, r.lon, &z);
        try expectAt(.{ .at = d.noon }, &z, r.date, r.noon[0], r.noon[1]);
        try expectEvent(d.sunrise, &z, r.date, r.rise, ref.polar);
        try expectEvent(d.sunset, &z, r.date, r.set, ref.polar);
        const pairs = [_]struct { e: [2]Event, want: ?[2][2]f64 }{
            .{ .e = .{ d.civil_dawn, d.civil_dusk }, .want = r.civil },
            .{ .e = .{ d.nautical_dawn, d.nautical_dusk }, .want = r.nautical },
            .{ .e = .{ d.astronomical_dawn, d.astronomical_dusk }, .want = r.astronomical },
        };
        for (pairs) |p| for (0..2) |i| {
            try expectEvent(p.e[i], &z, r.date, if (p.want) |w| w[i] else null, .always_above);
        };
    }
    const london = try day(.{ .year = 2026, .month = 6, .day = 21 }, 51.508, -0.126, &Zone.fixed(3600));
    try testing.expectApproxEqAbs(@as(f64, 16 * 3600 + 38 * 60 + 22), @as(f64, @floatFromInt(london.daylightSeconds())), 60);
}

/// The sun's altitude, degrees, at `lat`, `lon` at instant `i` (NOAA's
/// hour angle from true solar time).
fn altitudeAt(lat: f64, lon: f64, i: Instant) f64 {
    const ns: f64 = @floatFromInt(i.ns);
    const jd = ns / ns_per_day_f + unix_jd;
    const s = solar(jd);
    const ut_min = @mod(ns / std.time.ns_per_min, 1440);
    const ha = rad(@mod(ut_min + s.eq_time + 4 * lon, 1440) / 4 - 180);
    return deg(std.math.asin(@sin(rad(lat)) * @sin(s.decl) + @cos(rad(lat)) * @cos(s.decl) * @cos(ha)));
}

test "#1005 review: the solar day is the one whose corrected noon is nearest the wall clock's" {
    const utc = Zone.utc;
    const date: PlainDate = .{ .year = 2026, .month = 11, .day = 3 };
    const d = try day(date, 0, 178, &utc);
    const wall = try utc.instantOf(.{ .date = date, .time = .{ .hour = 12 } }, .compatible);
    try testing.expect(@abs(d.noon.ns - wall.ns) <= 12 * std.time.ns_per_hour);
}

test "#1005 review: a short night beside midnight sun keeps its sunrise and sunset" {
    // Tromsø, UTC+2: the 17th's sun sets at 00:29 on the 18th and the
    // 18th's rises at 00:51; the 18th's then never sets, nor the next.
    const z = Zone.fixed(2 * 3600);
    const lat = 69.649;
    const lon = 18.955;
    const d17 = try day(.{ .year = 2026, .month = 5, .day = 17 }, lat, lon, &z);
    try testing.expect(d17.sunset == .at);
    try testing.expectApproxEqAbs(sunrise_altitude, altitudeAt(lat, lon, d17.sunset.at), 0.05);
    const date: PlainDate = .{ .year = 2026, .month = 5, .day = 18 };
    const d = try day(date, lat, lon, &z);
    try testing.expect(d.sunrise == .at);
    try testing.expectEqual(Event.always_above, d.sunset);
    try testing.expectApproxEqAbs(sunrise_altitude, altitudeAt(lat, lon, d.sunrise.at), 0.05);
    try expectAt(d.sunrise, &z, date, 0, 51);
    // From the sunrise to noon's twelve hours after.
    const daylight = d.daylightSeconds();
    try testing.expect(daylight > 22 * 3600 and daylight < std.time.s_per_day);
    const later = try day(.{ .year = 2026, .month = 5, .day = 22 }, 69.649, 18.955, &z);
    try testing.expectEqual(Event.always_above, later.sunrise);
}

test "#1005 review: the day before the guess when its noon is nearer" {
    // 178° W in February: the equation of time puts the guessed day's
    // noon past midnight, the day before's just after the date begins.
    const utc = Zone.utc;
    const date: PlainDate = .{ .year = 2026, .month = 2, .day = 11 };
    const d = try day(date, 0, -178, &utc);
    const wall = try utc.instantOf(.{ .date = date, .time = .{ .hour = 12 } }, .compatible);
    try testing.expect(@abs(d.noon.ns - wall.ns) <= 12 * std.time.ns_per_hour);
}

test "#1005 review: the midnight sun's first sunset, after midnight, with no sunrise before it" {
    // Tromsø, 25 July 2026, UTC+2: the sun sets for the first time since
    // May, in the small hours of the 26th.
    const z = Zone.fixed(2 * 3600);
    const d = try day(.{ .year = 2026, .month = 7, .day = 25 }, 69.649, 18.955, &z);
    try testing.expectEqual(Event.always_above, d.sunrise);
    try testing.expect(d.sunset == .at);
    try testing.expectApproxEqAbs(sunrise_altitude, altitudeAt(69.649, 18.955, d.sunset.at), 0.05);
    const daylight = d.daylightSeconds();
    try testing.expect(daylight > 22 * 3600 and daylight < std.time.s_per_day);
}
