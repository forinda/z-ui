// SPDX-License-Identifier: MIT

//! `zui.time.zones` (#1005): the tz database's list of zones with the
//! place each is named for, from its `zone1970.tab`: a line a zone,
//! tab-separated, the countries' ISO 3166 codes (`AE,OM,RE`), the
//! principal place's latitude and longitude (`±DDMM±DDDMM` or
//! `±DDMMSS±DDDMMSS`), the zone's name, then an optional comment;
//! `#` lines are comments.
//!
//! The file is untrusted: at most `max_bytes`, each line checked
//! (codes two capital letters, coordinates within range, a name of the
//! characters tz names use with no `..`, a comment of UTF-8 without
//! controls) and one that isn't left out and counted (`skipped`), never
//! an error; at most `max_places`.
//!
//! Spec: https://data.iana.org/time-zones/tzdb/zone1970.tab (its
//! header), https://data.iana.org/time-zones/tz-link.html

const std = @import("std");
const builtin = @import("builtin");
const files = @import("../platform/wayland/files.zig");

/// The longest file read, in bytes (the real one is about 18 KiB).
pub const max_bytes = 1 << 20;
/// The most places kept (the real file lists about 310).
pub const max_places = 4096;
/// The longest zone name, in bytes (`NAME_MAX`, as `$TZ`'s).
pub const max_name = 255;

/// A zone and the place it's named for.
pub const Place = struct {
    /// Its countries' ISO 3166-1 alpha-2 codes, comma-separated, the
    /// most populous first (`AE,OM,RE,SC,TF`).
    codes: []const u8,
    /// Degrees north (negative: south), -90 to 90.
    latitude: f64,
    /// Degrees east (negative: west), -180 to 180.
    longitude: f64,
    /// The zone's name (`Asia/Dubai`), for `Zone.load`.
    name: []const u8,
    /// The comment (`Crozet`), empty when none.
    comment: []const u8,

    /// Whether `code` (`OM`) is one of its countries.
    pub fn inCountry(p: Place, code: []const u8) bool {
        var it = std.mem.splitScalar(u8, p.codes, ',');
        while (it.next()) |c| if (std.mem.eql(u8, c, code)) return true;
        return false;
    }
};

/// The places of a `zone1970.tab`'s text, in its order, borrowed from
/// it; malformed lines left out and counted in `skipped`.
pub const Iterator = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    skipped: usize = 0,

    /// The next place, or null at the end.
    pub fn next(it: *Iterator) ?Place {
        while (it.lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (placeOf(line)) |p| return p;
            it.skipped += 1;
        }
        return null;
    }
};

/// The places of `bytes`, a `zone1970.tab`'s text.
pub fn iterate(bytes: []const u8) Iterator {
    return .{ .lines = std.mem.splitScalar(u8, bytes, '\n') };
}

/// A zone list: its text copied and its places. Caller frees with
/// `deinit`.
pub const Zones = struct {
    bytes: []u8,
    places: []Place,
    /// Lines left out as malformed (or past `max_places`).
    skipped: usize,

    /// The place of zone `name`, or null.
    pub fn find(z: *const Zones, name: []const u8) ?Place {
        for (z.places) |p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }

    pub fn deinit(z: *Zones, gpa: std.mem.Allocator) void {
        gpa.free(z.places);
        gpa.free(z.bytes);
        z.* = undefined;
    }
};

/// The zone list of `bytes` (a `zone1970.tab`'s text), copied.
/// `error.TooLarge` past `max_bytes`.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) error{ TooLarge, OutOfMemory }!Zones {
    if (bytes.len > max_bytes) return error.TooLarge;
    const copy = try gpa.dupe(u8, bytes);
    errdefer gpa.free(copy);
    var list: std.ArrayList(Place) = .empty;
    errdefer list.deinit(gpa);
    var it = iterate(copy);
    var skipped: usize = 0;
    while (it.next()) |p| {
        if (list.items.len == max_places) {
            skipped += 1;
            continue;
        }
        try list.append(gpa, p);
    }
    return .{ .bytes = copy, .places = try list.toOwnedSlice(gpa), .skipped = skipped + it.skipped };
}

/// Where `load` looks: `$TZDIR` in `env` (null: none), else `zoneinfo`.
pub const LoadOptions = struct {
    env: ?*const std.process.Environ.Map = null,
    zoneinfo: []const u8 = "/usr/share/zoneinfo",
};

/// The system's zone list, `zone1970.tab` in the tz database's folder;
/// `NotFound` when it can't be read (not a regular file, missing, past
/// `max_bytes`). Linux only (else `NotFound`).
/// ponytail: read once, when called; a tzdata update meanwhile needs a
/// call again.
pub fn load(gpa: std.mem.Allocator, opts: LoadOptions) error{ NotFound, OutOfMemory }!Zones {
    if (builtin.os.tag != .linux) return error.NotFound;
    const tzdir = if (opts.env) |e| e.get("TZDIR") orelse "" else "";
    const dir = if (tzdir.len > 0) tzdir else opts.zoneinfo;
    var buf: [4096]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/zone1970.tab", .{dir}, 0) catch return error.NotFound;
    if (std.mem.indexOfScalar(u8, dir, 0) != null or !files.isRegular(path)) return error.NotFound;
    const bytes = try files.read(gpa, path, max_bytes + 1) orelse return error.NotFound;
    defer gpa.free(bytes);
    return parse(gpa, bytes) catch |e| switch (e) {
        error.TooLarge => error.NotFound,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// One line's place, or null when it isn't one.
fn placeOf(line: []const u8) ?Place {
    var fields = std.mem.splitScalar(u8, line, '\t');
    const codes = fields.next() orelse return null;
    const coords = fields.next() orelse return null;
    const name = fields.next() orelse return null;
    const comment = fields.next() orelse "";
    if (fields.next() != null) return null;
    if (!validCodes(codes) or !validName(name) or !validComment(comment)) return null;
    const at = coordinates(coords) orelse return null;
    return .{ .codes = codes, .latitude = at[0], .longitude = at[1], .name = name, .comment = comment };
}

fn validCodes(codes: []const u8) bool {
    if (codes.len == 0) return false;
    var it = std.mem.splitScalar(u8, codes, ',');
    while (it.next()) |c| {
        if (c.len != 2 or !std.ascii.isUpper(c[0]) or !std.ascii.isUpper(c[1])) return false;
    }
    return true;
}

/// A tz name: `A-Za-z0-9/_-+`, no `/` at either end, no `..`, no empty
/// part (Theory: "Use only valid POSIX file name components").
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    if (name[0] == '/' or name[name.len - 1] == '/') return false;
    if (std.mem.indexOf(u8, name, "..") != null or std.mem.indexOf(u8, name, "//") != null) return false;
    for (name) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '/', '_', '-', '+', '.' => {},
        else => return false,
    };
    return true;
}

fn validComment(text: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// `±DDMM±DDDMM` or `±DDMMSS±DDDMMSS` as degrees.
fn coordinates(text: []const u8) ?[2]f64 {
    const seconds = switch (text.len) {
        11 => false,
        15 => true,
        else => return null,
    };
    const lat_len: usize = if (seconds) 7 else 5;
    const lat = angle(text[0..lat_len], 2, 90) orelse return null;
    const lon = angle(text[lat_len..], 3, 180) orelse return null;
    return .{ lat, lon };
}

/// A signed angle of `deg` digits of degrees, two of minutes and maybe
/// two of seconds, at most `max` degrees.
fn angle(text: []const u8, deg: usize, max: u32) ?f64 {
    if (text.len != 1 + deg + 2 and text.len != 1 + deg + 4) return null;
    const sign: f64 = switch (text[0]) {
        '+' => 1,
        '-' => -1,
        else => return null,
    };
    for (text[1..]) |c| if (!std.ascii.isDigit(c)) return null;
    const d = std.fmt.parseInt(u32, text[1..][0..deg], 10) catch return null;
    const m = std.fmt.parseInt(u32, text[1 + deg ..][0..2], 10) catch return null;
    const s = if (text.len > 1 + deg + 2) std.fmt.parseInt(u32, text[1 + deg + 2 ..][0..2], 10) catch return null else 0;
    if (m >= 60 or s >= 60) return null;
    const total = @as(f64, @floatFromInt(d)) + @as(f64, @floatFromInt(m)) / 60 + @as(f64, @floatFromInt(s)) / 3600;
    if (total > @as(f64, @floatFromInt(max))) return null;
    return sign * total;
}

const testing = std.testing;
const real = @embedFile("testdata/zoneinfo/zone1970.tab");

fn expectNear(want: f64, got: f64) !void {
    try testing.expectApproxEqAbs(want, got, 1e-9);
}

test "#1005: the real zone1970.tab: every zone, its places and coordinates" {
    var z = try parse(testing.allocator, real);
    defer z.deinit(testing.allocator);
    try testing.expectEqual(312, z.places.len);
    try testing.expectEqual(0, z.skipped);
    const dubai = z.find("Asia/Dubai").?;
    try testing.expectEqualStrings("AE,OM,RE,SC,TF", dubai.codes);
    try testing.expectEqualStrings("Crozet", dubai.comment);
    try expectNear(25 + 18.0 / 60.0, dubai.latitude);
    try expectNear(55 + 18.0 / 60.0, dubai.longitude);
    try testing.expect(dubai.inCountry("OM") and !dubai.inCountry("O") and !dubai.inCountry("FR"));
    // Seconds, south and west.
    const troll = z.find("Antarctica/Troll").?;
    try expectNear(-(72 + 0.0 / 60.0 + 41.0 / 3600.0), troll.latitude);
    try expectNear(2 + 32.0 / 60.0 + 6.0 / 3600.0, troll.longitude);
    const kiritimati = z.find("Pacific/Kiritimati").?;
    try expectNear(-(157 + 20.0 / 60.0), kiritimati.longitude);
    try testing.expectEqualStrings("", z.find("Asia/Kolkata").?.comment);
    try testing.expectEqual(null, z.find("Europe/Nowhere"));
}

test "#1005: malformed lines left out and counted, never an error" {
    const text =
        "# a comment\n" ++
        "FR\t+4852+00220\tEurope/Paris\n" ++
        "fr\t+4852+00220\tEurope/Lower\n" ++ // lower-case code
        "FR,\t+4852+00220\tEurope/Comma\n" ++
        "FR\t+4860+00220\tEurope/Minutes\n" ++ // 60 minutes
        "FR\t+9100+00220\tEurope/North\n" ++ // past 90
        "FR\t+4852+18100\tEurope/East\n" ++ // past 180
        "FR\t+4852+0022\tEurope/Short\n" ++
        "FR\t4852+00220\tEurope/NoSign\n" ++
        "FR\t+4852+00220\t../etc/passwd\n" ++
        "FR\t+4852+00220\t/Europe/Abs\n" ++
        "FR\t+4852+00220\tEurope/Sp ace\n" ++
        "FR\t+4852+00220\tEurope/Ctl\tbad\x01\n" ++
        "FR\t+4852+00220\tEurope/Utf\t\xff\n" ++
        "FR\t+4852+00220\tEurope/Many\ta\tb\n" ++
        "FR\t+4852+00220\n" ++
        "US\t+404251-0740023\tAmerica/New_York\tEastern (most areas)\r\n" ++
        "\n";
    var z = try parse(testing.allocator, text);
    defer z.deinit(testing.allocator);
    try testing.expectEqual(2, z.places.len);
    try testing.expectEqual(14, z.skipped);
    try testing.expectEqualStrings("Eastern (most areas)", z.find("America/New_York").?.comment);
    try expectNear(-(74 + 0.0 / 60.0 + 23.0 / 3600.0), z.places[1].longitude);
    try testing.expectError(error.TooLarge, parse(testing.allocator, &@as([max_bytes + 1]u8, @splat('#'))));
}

test "#1005: every prefix and byte flips of the real file never crash; out of memory cleanly" {
    var i: usize = 0;
    while (i <= real.len) : (i += 97) {
        var z = try parse(testing.allocator, real[0..i]);
        z.deinit(testing.allocator);
    }
    var buf: [real.len]u8 = real.*;
    var k: usize = 0;
    while (k < real.len) : (k += 31) {
        const old = buf[k];
        buf[k] ^= 0x5a;
        var z = try parse(testing.allocator, &buf);
        for (z.places) |p| {
            try testing.expect(@abs(p.latitude) <= 90 and @abs(p.longitude) <= 180);
            try testing.expect(validName(p.name));
        }
        z.deinit(testing.allocator);
        buf[k] = old;
    }
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator) !void {
            var z = try parse(gpa, real[0..2000]);
            z.deinit(gpa);
        }
    }.f, .{});
}

test "#1005: load reads the tree's zone1970.tab, TZDIR first" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zone1970.tab", .data = real });
    var dir_buf: [512]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var z = try load(testing.allocator, .{ .zoneinfo = dir });
    defer z.deinit(testing.allocator);
    try testing.expectEqual(312, z.places.len);
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TZDIR", dir);
    var z2 = try load(testing.allocator, .{ .env = &env, .zoneinfo = "/nonexistent-zui" });
    defer z2.deinit(testing.allocator);
    try testing.expectError(error.NotFound, load(testing.allocator, .{ .zoneinfo = "/nonexistent-zui" }));
}
