// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! TZif files, the tz database's compiled zones (`/usr/share/zoneinfo`):
//! a list of transitions (moments the local time changes), the local
//! time types they switch to (offset from UTC, daylight or not,
//! abbreviation), and a POSIX TZ string for the times after the last
//! transition (`posix_tz.zig`).
//!
//! A file has a version 1 part with 32-bit times and, from version 2
//! on, a second part with 64-bit times and the footer; the second is
//! the one read, the first only stepped over. Versions 1 to 4 are read;
//! version 3's footer extensions (hours to 167, daylight time all year)
//! are taken from any version, as tzcode does.
//!
//! Files are untrusted. `parse` checks the whole file once: at most
//! `max_bytes`; every count checked against the length before anything
//! is read; transitions strictly ascending, type indexes in range,
//! offsets other than -2^31, abbreviations NUL-terminated, the isstd and
//! isut counts 0 or the type count; the footer a TZ string; nothing
//! after it. Anything else is `error.Malformed`. Then `at` and `next`
//! read times and types straight from the bytes, by binary search.
//! zui's times ignore leap seconds, as POSIX and Temporal do: in a file
//! with leap-second records (`right/` zones) transition times count
//! them, so each is read less the correction of the last leap second at
//! or before it (RFC 9636 section 3.2), and is POSIX time again.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc9636 (TZif version 4),
//! https://www.rfc-editor.org/rfc/rfc8536

const std = @import("std");
const posix_tz = @import("posix_tz.zig");

/// The largest file read, in bytes (the biggest zone is under 4 KiB).
pub const max_bytes = 256 * 1024;

/// A TZif file, checked; borrows its bytes. Made by `parse`; fields
/// written afterwards that don't fit the bytes give UTC with no
/// abbreviation, never a panic.
pub const Tzif = struct {
    bytes: []const u8,
    /// 4 in a version 1 file, else 8.
    time_size: u8,
    time_count: u32,
    type_count: u32,
    char_count: u32,
    /// Where each array starts in `bytes`.
    times: usize,
    indexes: usize,
    types: usize,
    chars: usize,
    /// The rule after the last transition; null when none is given.
    footer: ?posix_tz.Rule,
    /// Where the leap-second records start, and how many.
    leaps: usize = 0,
    leap_count: u32 = 0,

    /// Checks `bytes` as a TZif file. `error.Malformed` for anything
    /// that isn't one, or one over `max_bytes`. Borrows `bytes`.
    pub fn parse(bytes: []const u8) error{Malformed}!Tzif {
        if (bytes.len > max_bytes) return error.Malformed;
        const first = try Header.read(bytes, 0);
        if (first.version == 0) {
            const z = try checkData(bytes, first, 4);
            if (z.end != bytes.len) return error.Malformed;
            return z.tzif;
        }
        // Step over the version 1 part; the second header follows it.
        const second = try Header.read(bytes, first.end + try first.dataSize(4, bytes.len - first.end));
        if (second.version != first.version) return error.Malformed;
        var z = try checkData(bytes, second, 8);
        // The footer: a newline, a TZ string (maybe empty), a newline,
        // the end of the file.
        const rest = bytes[z.end..];
        if (rest.len < 2 or rest[0] != '\n' or rest[rest.len - 1] != '\n') return error.Malformed;
        const text = rest[1 .. rest.len - 1];
        if (std.mem.indexOfScalar(u8, text, '\n') != null) return error.Malformed;
        if (text.len > 0) z.tzif.footer = try posix_tz.parse(text);
        return z.tzif;
    }

    /// The local time at `t` seconds since 1970-01-01 UTC. Borrows `z`.
    pub fn at(z: *const Tzif, t: i64) posix_tz.Local {
        if (!z.fits()) return .{ .offset_s = 0, .dst = false, .abbreviation = "" };
        // RFC 8536 section 3.2: type 0 before the first transition; the
        // footer, else the last transition's type, after the last.
        if (z.time_count == 0 or t >= z.time(z.time_count - 1)) {
            if (z.footer) |*f| return posix_tz.at(f, t);
        }
        const n = z.transitionsUpTo(t);
        return z.localType(if (n == 0) 0 else z.index(n - 1));
    }

    /// The first moment after `t` (seconds since 1970-01-01 UTC) where
    /// the offset or abbreviation changes; null when they never do.
    pub fn next(z: *const Tzif, t: i64) ?i64 {
        if (!z.fits()) return null;
        // ponytail: transitions that change nothing are walked one by
        // one, at most a 256 KiB file's (~29k); mark the ones that
        // change something at parse time if that is ever slow.
        var i = z.transitionsUpTo(t);
        var before = z.localType(if (i == 0) 0 else z.index(i - 1));
        while (i < z.time_count) : (i += 1) {
            const after = z.localType(z.index(i));
            if (after.offset_s != before.offset_s or !std.mem.eql(u8, after.abbreviation, before.abbreviation)) return z.time(i);
            before = after;
        }
        const f = &(z.footer orelse return null);
        const from = if (z.time_count == 0) t else @max(t, z.time(z.time_count - 1));
        return posix_tz.next(f, from);
    }

    /// Whether the arrays the fields say are within `bytes` (they are
    /// after `parse`; the fields are public).
    fn fits(z: *const Tzif) bool {
        if (z.time_size != 4 and z.time_size != 8) return false;
        if (z.type_count == 0 or z.char_count == 0) return false;
        const end = struct {
            fn of(from: usize, count: u64, size: u64) u128 {
                return @as(u128, from) + @as(u128, count) * size;
            }
        }.of;
        const len = z.bytes.len;
        return end(z.times, z.time_count, z.time_size) <= len and end(z.indexes, z.time_count, 1) <= len and
            end(z.types, z.type_count, 6) <= len and end(z.chars, z.char_count, 1) <= len and
            end(z.leaps, z.leap_count, @as(u64, z.time_size) + 4) <= len;
    }

    /// How many transitions are at or before `t`, by binary search.
    fn transitionsUpTo(z: *const Tzif, t: i64) u32 {
        var lo: u32 = 0;
        var hi: u32 = z.time_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (z.time(mid) <= t) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Transition `i`'s time in POSIX seconds; `i` under `time_count`.
    fn time(z: *const Tzif, i: u32) i64 {
        const t = z.rawTime(z.times + @as(usize, i) * z.time_size);
        return t -| z.correction(t);
    }

    /// The time at `at_byte`, as written.
    fn rawTime(z: *const Tzif, at_byte: usize) i64 {
        return if (z.time_size == 4)
            std.mem.readInt(i32, z.bytes[at_byte..][0..4], .big)
        else
            std.mem.readInt(i64, z.bytes[at_byte..][0..8], .big);
    }

    /// The leap seconds counted in `t` as written: the correction of the
    /// last leap-second record at or before it, by binary search; 0 with
    /// none.
    fn correction(z: *const Tzif, t: i64) i64 {
        const size = @as(usize, z.time_size) + 4;
        var lo: u32 = 0;
        var hi: u32 = z.leap_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (z.rawTime(z.leaps + mid * size) <= t) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return 0;
        const at_byte = z.leaps + (lo - 1) * size + z.time_size;
        return std.mem.readInt(i32, z.bytes[at_byte..][0..4], .big);
    }

    /// The type transition `i` switches to; checked under `type_count`.
    fn index(z: *const Tzif, i: u32) u32 {
        return z.bytes[z.indexes + i];
    }

    /// Local time type `i`, `z` fitting its bytes.
    fn localType(z: *const Tzif, i: u32) posix_tz.Local {
        // `parse` checked the index and abbreviation; kept in bounds
        // anyway, the fields being public.
        const record = z.bytes[z.types + @as(usize, @min(i, z.type_count - 1)) * 6 ..][0..6];
        const chars = z.bytes[z.chars..][0..z.char_count];
        const rest = chars[@min(record[5], chars.len)..];
        return .{
            .offset_s = std.mem.readInt(i32, record[0..4], .big),
            .dst = record[4] == 1,
            .abbreviation = rest[0 .. std.mem.indexOfScalar(u8, rest, 0) orelse rest.len],
        };
    }
};

/// A TZif header: the version and the counts.
const Header = struct {
    /// 0 for version 1, else the version's ASCII digit.
    version: u8,
    isut: u32,
    isstd: u32,
    leap: u32,
    time: u32,
    type: u32,
    char: u32,
    /// Where the data after the header starts.
    end: usize,

    const size = 44;

    fn read(bytes: []const u8, from: usize) error{Malformed}!Header {
        if (from > bytes.len or bytes.len - from < size) return error.Malformed;
        const h = bytes[from..][0..size];
        if (!std.mem.eql(u8, h[0..4], "TZif")) return error.Malformed;
        if (h[4] != 0 and (h[4] < '2' or h[4] > '4')) return error.Malformed;
        const count = struct {
            fn at(b: *const [size]u8, k: usize) u32 {
                return std.mem.readInt(u32, b[20 + 4 * k ..][0..4], .big);
            }
        }.at;
        return .{
            .version = h[4],
            .isut = count(h, 0),
            .isstd = count(h, 1),
            .leap = count(h, 2),
            .time = count(h, 3),
            .type = count(h, 4),
            .char = count(h, 5),
            .end = from + size,
        };
    }

    /// The data's size with `time_size`-byte times, if it fits in
    /// `room` bytes; worked out in `u64`, so no count overflows it.
    fn dataSize(h: Header, time_size: u64, room: usize) error{Malformed}!usize {
        const n = @as(u64, h.time) * (time_size + 1) + @as(u64, h.type) * 6 + h.char +
            @as(u64, h.leap) * (time_size + 4) + @as(u64, h.isstd) + h.isut;
        if (n > room) return error.Malformed;
        return @intCast(n);
    }
};

/// Checks the data after header `h`, with `time_size`-byte times.
fn checkData(bytes: []const u8, h: Header, time_size: u8) error{Malformed}!struct { tzif: Tzif, end: usize } {
    if (h.type == 0 or h.char == 0) return error.Malformed;
    if (h.isstd != 0 and h.isstd != h.type) return error.Malformed;
    if (h.isut != 0 and h.isut != h.type) return error.Malformed;
    // Indexes are one byte: more types than 256 can't all be used.
    if (h.type > 256) return error.Malformed;
    const size = try h.dataSize(time_size, bytes.len - h.end);
    const z: Tzif = .{
        .bytes = bytes,
        .time_size = time_size,
        .time_count = h.time,
        .type_count = h.type,
        .char_count = h.char,
        .times = h.end,
        .indexes = h.end + @as(usize, h.time) * time_size,
        .types = h.end + @as(usize, h.time) * (time_size + 1),
        .chars = h.end + @as(usize, h.time) * (time_size + 1) + @as(usize, h.type) * 6,
        .footer = null,
        .leaps = h.end + @as(usize, h.time) * (time_size + 1) + @as(usize, h.type) * 6 + h.char,
        .leap_count = h.leap,
    };
    for (0..h.time) |i| {
        if (i > 0 and z.rawTime(z.times + i * time_size) <= z.rawTime(z.times + (i - 1) * time_size)) return error.Malformed;
        if (z.index(@intCast(i)) >= h.type) return error.Malformed;
    }
    const chars = bytes[z.chars..][0..h.char];
    for (0..h.type) |i| {
        const record = bytes[z.types + i * 6 ..][0..6];
        if (std.mem.readInt(i32, record[0..4], .big) == std.math.minInt(i32)) return error.Malformed;
        if (record[4] > 1 or record[5] >= h.char) return error.Malformed;
        if (std.mem.indexOfScalar(u8, chars[record[5]..], 0) == null) return error.Malformed;
    }
    // The isstd and isut flags 0 or 1.
    const flags = z.chars + h.char + @as(usize, h.leap) * (time_size + 4);
    for (bytes[flags..][0 .. h.isstd + h.isut]) |b| if (b > 1) return error.Malformed;
    return .{ .tzif = z, .end = h.end + size };
}

const testing = std.testing;

/// The tz database's files (tzdata 2026f) and `zdump -v -c 1800,2041`'s
/// listing of each, as `seconds offset abbreviation` lines.
pub const test_zones = [_]struct { name: []const u8, file: []const u8, zdump: []const u8 }{
    .{ .name = "UTC", .file = @embedFile("testdata/zoneinfo/UTC"), .zdump = "" },
    .{ .name = "Europe/Paris", .file = @embedFile("testdata/zoneinfo/Europe_Paris"), .zdump = @embedFile("testdata/zdump/Europe_Paris.txt") },
    .{ .name = "America/New_York", .file = @embedFile("testdata/zoneinfo/America_New_York"), .zdump = @embedFile("testdata/zdump/America_New_York.txt") },
    .{ .name = "Asia/Kolkata", .file = @embedFile("testdata/zoneinfo/Asia_Kolkata"), .zdump = @embedFile("testdata/zdump/Asia_Kolkata.txt") },
    .{ .name = "America/St_Johns", .file = @embedFile("testdata/zoneinfo/America_St_Johns"), .zdump = @embedFile("testdata/zdump/America_St_Johns.txt") },
    .{ .name = "Australia/Lord_Howe", .file = @embedFile("testdata/zoneinfo/Australia_Lord_Howe"), .zdump = @embedFile("testdata/zdump/Australia_Lord_Howe.txt") },
    .{ .name = "Pacific/Apia", .file = @embedFile("testdata/zoneinfo/Pacific_Apia"), .zdump = @embedFile("testdata/zdump/Pacific_Apia.txt") },
    .{ .name = "Europe/Dublin", .file = @embedFile("testdata/zoneinfo/Europe_Dublin"), .zdump = @embedFile("testdata/zdump/Europe_Dublin.txt") },
};

/// One line of a zdump listing.
const Listed = struct { t: i64, offset_s: i32, abbreviation: []const u8 };

fn listed(line: []const u8) !Listed {
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    return .{
        .t = try std.fmt.parseInt(i64, fields.next().?, 10),
        .offset_s = try std.fmt.parseInt(i32, fields.next().?, 10),
        .abbreviation = fields.next().?,
    };
}

test "#581: offsets and abbreviations at every transition and a second either side match zdump" {
    var checked: usize = 0;
    for (test_zones) |zone| {
        const z = try Tzif.parse(zone.file);
        var lines = std.mem.tokenizeScalar(u8, zone.zdump, '\n');
        var before: ?Listed = null;
        while (lines.next()) |line| {
            const l = try listed(line);
            const times = [_]i64{ l.t, l.t + 1 };
            // The second after a transition is its type's too.
            const n: usize = if (before != null and before.?.t + 1 == l.t) 2 else 1;
            for (times[0..n]) |t| {
                const got = z.at(t);
                testing.expectEqual(l.offset_s, got.offset_s) catch |e| {
                    std.debug.print("{s} at {d}\n", .{ zone.name, t });
                    return e;
                };
                try testing.expectEqualStrings(l.abbreviation, got.abbreviation);
            }
            before = l;
            checked += 1;
        }
    }
    try testing.expect(checked > 2000);
}

test "#581: next walks a zone's transitions as zdump lists them" {
    for (test_zones) |zone| {
        const z = try Tzif.parse(zone.file);
        var lines = std.mem.tokenizeScalar(u8, zone.zdump, '\n');
        var before: ?Listed = null;
        var walked: usize = 0;
        while (lines.next()) |line| {
            const l = try listed(line);
            if (before) |b| if (b.t + 1 == l.t and (b.offset_s != l.offset_s or !std.mem.eql(u8, b.abbreviation, l.abbreviation))) {
                testing.expectEqual(l.t, z.next(b.t).?) catch |e| {
                    std.debug.print("{s} after {d}\n", .{ zone.name, b.t });
                    return e;
                };
                walked += 1;
            };
            before = l;
        }
        if (zone.zdump.len > 0) try testing.expect(walked > 0);
    }
}

test "#581: UTC, and a zone of no transitions, never change" {
    const z = try Tzif.parse(test_zones[0].file);
    for ([_]i64{ std.math.minInt(i64), 0, 2_000_000_000, std.math.maxInt(i64) }) |t| {
        try testing.expectEqual(0, z.at(t).offset_s);
        try testing.expectEqualStrings("UTC", z.at(t).abbreviation);
        try testing.expectEqual(null, z.next(t));
    }
    const kolkata = try Tzif.parse(test_zones[3].file);
    try testing.expectEqual(19800, kolkata.at(4_000_000_000).offset_s);
    try testing.expectEqual(null, kolkata.next(0));
}

/// What a test file holds.
const Spec = struct {
    version: u8 = '2',
    times: []const i64 = &.{},
    indexes: []const u8 = &.{},
    types: []const struct { i32, u8, u8 } = &.{.{ 3600, 0, 0 }},
    chars: []const u8 = "ABC\x00",
    /// Leap-second records: occurrence, correction.
    leaps: []const struct { i64, i32 } = &.{},
    isstd: u32 = 0,
    isut: u32 = 0,
    footer: []const u8 = "",
    /// Counts written in place of the arrays' own.
    time_count: ?u32 = null,
    type_count: ?u32 = null,
};

/// A TZif file as `spec` says: an empty version 1 part (or, for version
/// 1, the only part, 32-bit), then the data and the footer.
fn build(gpa: std.mem.Allocator, spec: Spec) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    const parts: []const u8 = if (spec.version == 0) &.{4} else &.{ 0, 8 };
    for (parts) |size| {
        try w.writeAll("TZif");
        try w.writeByte(spec.version);
        try w.splatByteAll(0, 15);
        if (size == 0) {
            // An empty version 1 part: no types, no abbreviations.
            for (0..6) |_| try w.writeInt(u32, 0, .big);
            continue;
        }
        try w.writeInt(u32, spec.isut, .big);
        try w.writeInt(u32, spec.isstd, .big);
        try w.writeInt(u32, @intCast(spec.leaps.len), .big);
        try w.writeInt(u32, spec.time_count orelse @intCast(spec.times.len), .big);
        try w.writeInt(u32, spec.type_count orelse @intCast(spec.types.len), .big);
        try w.writeInt(u32, @intCast(spec.chars.len), .big);
        for (spec.times) |t| if (size == 8) try w.writeInt(i64, t, .big) else try w.writeInt(i32, @intCast(t), .big);
        try w.writeAll(spec.indexes);
        for (spec.types) |t| {
            try w.writeInt(i32, t[0], .big);
            try w.writeByte(t[1]);
            try w.writeByte(t[2]);
        }
        try w.writeAll(spec.chars);
        for (spec.leaps) |l| {
            if (size == 8) try w.writeInt(i64, l[0], .big) else try w.writeInt(i32, @intCast(l[0]), .big);
            try w.writeInt(i32, l[1], .big);
        }
        try w.splatByteAll(0, spec.isstd + spec.isut);
    }
    if (spec.version != 0) try w.print("\n{s}\n", .{spec.footer});
    return out.toOwnedSlice();
}

test "#581: built files of each version read" {
    const gpa = testing.allocator;
    for ([_]u8{ 0, '2', '3', '4' }) |version| {
        const bytes = try build(gpa, .{
            .version = version,
            .times = &.{ -100, 100 },
            .indexes = &.{ 1, 0 },
            .types = &.{ .{ 3600, 0, 0 }, .{ 7200, 1, 4 } },
            .chars = "ABC\x00DEF\x00",
            .leaps = &.{ .{ 0, 0 }, .{ 0, 0 } },
            .isstd = 2,
            .isut = 2,
            .footer = if (version == 0) "" else "ABC-1",
        });
        defer gpa.free(bytes);
        const z = try Tzif.parse(bytes);
        try testing.expectEqual(3600, z.at(-101).offset_s);
        try testing.expectEqualStrings("DEF", z.at(-100).abbreviation);
        try testing.expectEqual(3600, z.at(100).offset_s);
        try testing.expectEqual(-100, z.next(-200).?);
        try testing.expectEqual(100, z.next(-100).?);
        try testing.expectEqual(null, z.next(100));
    }
}

test "#581: malformed files are refused" {
    const gpa = testing.allocator;
    const huge = std.math.maxInt(u32);
    const specs = [_]Spec{
        .{ .version = '1' },
        .{ .version = '5' },
        .{ .types = &.{} },
        .{ .chars = "" },
        .{ .times = &.{ 5, 5 }, .indexes = &.{ 0, 0 } },
        .{ .times = &.{ 6, 5 }, .indexes = &.{ 0, 0 } },
        .{ .times = &.{5}, .indexes = &.{1} },
        .{ .types = &.{.{ std.math.minInt(i32), 0, 0 }} },
        .{ .types = &.{.{ 0, 2, 0 }} },
        .{ .types = &.{.{ 0, 0, 4 }} },
        .{ .chars = "ABC" },
        .{ .isstd = 2 },
        .{ .isut = 3 },
        .{ .footer = "junk" },
        .{ .footer = "EST5\nEDT" },
        .{ .time_count = huge },
        .{ .type_count = huge },
        .{ .time_count = huge / 9 + 1 },
    };
    for (specs, 0..) |spec, i| {
        const bytes = try build(gpa, spec);
        defer gpa.free(bytes);
        testing.expectError(error.Malformed, Tzif.parse(bytes)) catch |e| {
            std.debug.print("spec {d} accepted\n", .{i});
            return e;
        };
    }
    const good = try build(gpa, .{});
    defer gpa.free(good);
    _ = try Tzif.parse(good);
    // Bytes after the footer, a missing final newline, bad magic.
    const extra = try std.mem.concat(gpa, u8, &.{ good, "x" });
    defer gpa.free(extra);
    try testing.expectError(error.Malformed, Tzif.parse(extra));
    try testing.expectError(error.Malformed, Tzif.parse(good[0 .. good.len - 1]));
    var magic = try gpa.dupe(u8, good);
    defer gpa.free(magic);
    magic[0] = 'X';
    try testing.expectError(error.Malformed, Tzif.parse(magic));
    // Over the size limit, however well formed it starts.
    const big = try gpa.alloc(u8, max_bytes + 1);
    defer gpa.free(big);
    @memset(big, 0);
    @memcpy(big[0..good.len], good);
    try testing.expectError(error.Malformed, Tzif.parse(big));
}

test "#581: every prefix of the real files is Malformed, and mutations parse or are Malformed and work out" {
    var buf: [4096]u8 = undefined;
    for (test_zones) |zone| {
        for (0..zone.file.len) |n| try testing.expectError(error.Malformed, Tzif.parse(zone.file[0..n]));
        for (0..zone.file.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |flip| {
            @memcpy(buf[0..zone.file.len], zone.file);
            buf[i] ^= flip;
            const z = Tzif.parse(buf[0..zone.file.len]) catch continue;
            for ([_]i64{ std.math.minInt(i64), -5_000_000_000, 0, 1_800_000_000, std.math.maxInt(i64) }) |t| {
                _ = z.at(t);
                _ = z.next(t);
            }
        };
    }
}

test "review of #589: a file with leap seconds (right/) has its transitions in POSIX seconds" {
    const gpa = testing.allocator;
    for ([_]u8{ 0, '2' }) |version| {
        // A leap second at 50: transitions after it are a second later
        // in the file than in POSIX time.
        const bytes = try build(gpa, .{
            .version = version,
            .times = &.{ -100, 100 },
            .indexes = &.{ 1, 0 },
            .types = &.{ .{ 3600, 0, 0 }, .{ 7200, 1, 4 } },
            .chars = "ABC\x00DEF\x00",
            .leaps = &.{.{ 50, 1 }},
        });
        defer gpa.free(bytes);
        const z = try Tzif.parse(bytes);
        try testing.expectEqual(-100, z.next(-200).?);
        try testing.expectEqual(99, z.next(-100).?);
        try testing.expectEqual(7200, z.at(98).offset_s);
        try testing.expectEqual(3600, z.at(99).offset_s);
    }
}
