// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! swala's logger: which zui and swala messages are shown, and where.
//!
//! zui only emits messages, each with a scope naming its layer
//! (`std.log.scoped(.wayland)`, `.font`, `.text`, `.render`, `.core`;
//! swala's own messages use `.swala`);
//! the app decides what to show. swala hooks `logFn` in through
//! `std_options` and reads two environment variables at startup:
//!
//! - `SWALA_LOG`: a level for every scope (`debug`), levels per scope
//!   (`wayland:debug,font:info`), or both (`warn,font:debug`). Levels are
//!   `off`, `error`, `warn`, `info`, `debug`. Default: `info` in debug
//!   builds, `warn` otherwise.
//! - `SWALA_LOG_FILE`: write here instead of stderr (replaced each run).
//!
//! Each line: seconds since start, level, scope, message:
//! `   0.012345 warning(font): /nope.ttf: FileNotFound`. Messages logged
//! without a scope (`std.log.warn`) belong to the scope `default`.
//!
//! All messages are compiled in (`std_options.log_level = .debug`); a
//! message that is filtered out costs one level check.
//!
//! ponytail: environment variables until swala has a settings file.

const std = @import("std");
const builtin = @import("builtin");
const Level = std.log.Level;

/// The level shown when `SWALA_LOG` doesn't say.
pub const default_level: Level = if (builtin.mode == .debug) .info else .warn;

/// Most per-scope entries `SWALA_LOG` may hold; more are reported as bad.
const max_scopes = 16;
/// Most bad entries remembered for the startup warning.
const max_bad = 8;

/// Which messages to show. `null` level means off.
pub const Filter = struct {
    default: ?Level,
    scopes: [max_scopes]Scope = undefined,
    len: usize = 0,

    const Scope = struct { name: []const u8, level: ?Level };

    /// Whether a message at `level` from `scope` is shown.
    pub fn enabled(f: *const Filter, level: Level, scope: []const u8) bool {
        var limit = f.default;
        for (f.scopes[0..f.len]) |s| {
            if (std.mem.eql(u8, s.name, scope)) limit = s.level;
        }
        const l = limit orelse return false;
        return @backingInt(level) <= @backingInt(l);
    }
};

/// A parsed `SWALA_LOG`: the filter, and entries that could not be read
/// (to warn about once logging is set up). Slices borrow the setting.
pub const Parsed = struct {
    filter: Filter,
    bad: [max_bad][]const u8 = undefined,
    bad_len: usize = 0,

    fn addBad(p: *Parsed, entry: []const u8) void {
        if (p.bad_len == max_bad) return;
        p.bad[p.bad_len] = entry;
        p.bad_len += 1;
    }
};

/// Scopes `SWALA_LOG` may name: zui's layers, swala's own, and `default`
/// for messages logged without a scope.
pub const scopes = [_][]const u8{ "wayland", "font", "text", "render", "core", "swala", "default" };

/// Opens `path` (relative to `dir`) as the log file, emptied, unless it
/// is the file being edited (`edited`): then null, and nothing is touched.
/// The check compares file identity, not paths, so hard links and
/// symlinks to the edited file are caught too.
pub fn openLog(io: std.Io, dir: std.Io.Dir, path: []const u8, edited: ?[]const u8) !?std.Io.File {
    // Read access too: Windows refuses to stat a write-only handle.
    const file = try dir.createFile(io, path, .{ .truncate = false, .read = true });
    errdefer file.close(io);
    if (edited) |e| {
        if (dir.statFile(io, e, .{})) |a| {
            const b = try file.stat(io);
            // ponytail: std's Stat has no device id, so size and mtime
            // stand in for it; files on two disks would need all three to
            // match to be mistaken (and then swala just logs to stderr).
            if (a.inode == b.inode and a.size == b.size and a.mtime.nanoseconds == b.mtime.nanoseconds) {
                file.close(io);
                return null;
            }
        } else |_| {} // the edited file can't be read: nothing to protect
    }
    try file.setLength(io, 0);
    return file;
}

/// Parses a `SWALA_LOG` value. Never fails: bad entries are skipped and
/// listed in `bad`.
pub fn parse(setting: []const u8, default: Level) Parsed {
    var p: Parsed = .{ .filter = .{ .default = default } };
    var it = std.mem.splitScalar(u8, setting, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " \t");
        if (entry.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, entry, ':');
        const name = if (colon) |c| std.mem.trim(u8, entry[0..c], " \t") else "";
        const level_text = if (colon) |c| std.mem.trim(u8, entry[c + 1 ..], " \t") else entry;
        const level = parseLevel(level_text) orelse {
            p.addBad(entry);
            continue;
        };
        if (colon == null) {
            p.filter.default = level;
        } else if (!known(name) or p.filter.len == max_scopes) {
            p.addBad(entry);
        } else {
            p.filter.scopes[p.filter.len] = .{ .name = name, .level = level };
            p.filter.len += 1;
        }
    }
    return p;
}

fn known(name: []const u8) bool {
    for (scopes) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

/// A level name; `off` is a level of null. Null (outer) if unknown.
fn parseLevel(text: []const u8) ??Level {
    const names = [_]struct { []const u8, ?Level }{
        .{ "off", null },   .{ "error", .err }, .{ "err", .err },     .{ "warning", .warn },
        .{ "warn", .warn }, .{ "info", .info }, .{ "debug", .debug },
    };
    for (names) |n| if (std.ascii.eqlIgnoreCase(text, n[0])) return n[1];
    return null;
}

/// Writes one log line to `w`: seconds since start (from `elapsed_ns`),
/// level, scope, then the formatted message and a newline.
pub fn writeLine(w: *std.Io.Writer, elapsed_ns: u64, comptime level: Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) std.Io.Writer.Error!void {
    const prefix = comptime if (scope == .default) level.asText() ++ ": " else level.asText() ++ "(" ++ @tagName(scope) ++ "): ";
    try w.print("{d:>4}.{d:0>6} " ++ prefix, .{ elapsed_ns / std.time.ns_per_s, elapsed_ns % std.time.ns_per_s / std.time.ns_per_us });
    try w.print(format ++ "\n", args);
}

/// What `logFn` reads. std.log gives `logFn` no context, so this is the
/// one mutable global: written by `init` before anything else logs, then
/// only read.
var state: struct {
    filter: Filter = .{ .default = default_level },
    io: ?std.Io = null,
    start: std.Io.Timestamp = .zero,
    file: ?std.Io.File = null,
} = .{};

/// Longest line written; longer ones end in "...".
// ponytail: fixed buffer per line; switch to a streaming writer if long
// messages (wire dumps) need to come out whole.
const max_line = 1024;

/// Sets up logging from `SWALA_LOG` and `SWALA_LOG_FILE`. Call first in
/// main. Problems (bad entries, unopenable file) are logged as warnings
/// and logging carries on with what could be read. A `SWALA_LOG_FILE`
/// that is the file being edited (`edited`) is never replaced: logs go to
/// stderr instead.
pub fn init(io: std.Io, env: *const std.process.Environ.Map, edited: ?[]const u8) void {
    state.io = io;
    state.start = .now(io, .awake);
    const app = std.log.scoped(.swala);
    if (env.get("SWALA_LOG_FILE")) |path| {
        state.file = openLog(io, .cwd(), path, edited) catch |err| blk: {
            app.warn("SWALA_LOG_FILE {s}: {s}; logging to stderr", .{ path, @errorName(err) });
            break :blk null;
        } orelse blk: {
            app.warn("SWALA_LOG_FILE {s} is the file being edited; logging to stderr", .{path});
            break :blk null;
        };
    }
    // Warn under the default filter, before installing the parsed one, so
    // a setting can't silence the warning about its own typo.
    const parsed = parse(env.get("SWALA_LOG") orelse "", default_level);
    for (parsed.bad[0..parsed.bad_len]) |entry| app.warn("SWALA_LOG: ignoring \"{s}\"", .{entry});
    state.filter = parsed.filter;
}

/// Closes the log file, if any.
pub fn deinit() void {
    if (state.file) |f| f.close(state.io.?);
    state.file = null;
}

/// `std_options.logFn`: filters by `SWALA_LOG`, then writes one line.
pub fn logFn(comptime level: Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (!state.filter.enabled(level, @tagName(scope))) return;
    const io = state.io orelse std.Options.debug_io;
    const elapsed: u64 = if (state.io != null) @intCast(@max(0, state.start.durationTo(.now(io, .awake)).toNanoseconds())) else 0;

    var buf: [max_line]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    writeLine(&w, elapsed, level, scope, format, args) catch {
        buf[buf.len - 4 ..].* = "...\n".*;
        w.end = buf.len;
    };
    const line = w.buffered();

    // The stderr lock also serializes writes to the log file, so lines
    // from different threads never interleave.
    const stderr = std.debug.lockStderr(&.{});
    defer std.debug.unlockStderr();
    // Like std.log.defaultLog: a cancel must not cut a line short.
    const out_io = if (state.file != null) io else std.Options.debug_io;
    const prev = out_io.swapCancelProtection(.blocked);
    defer _ = out_io.swapCancelProtection(prev);
    if (state.file) |f| {
        f.writeStreamingAll(io, line) catch {};
    } else {
        stderr.terminal().writer.writeAll(line) catch {};
    }
}

const testing = std.testing;

test "a bare level applies to every scope" {
    const p = parse("debug", .warn);
    try testing.expect(p.filter.enabled(.debug, "wayland"));
    try testing.expect(p.filter.enabled(.err, "font"));
    try testing.expectEqual(0, p.bad_len);
}

test "per-scope levels override the default, which stays when not given" {
    const p = parse("wayland:debug, font:error", .warn);
    try testing.expect(p.filter.enabled(.debug, "wayland"));
    try testing.expect(!p.filter.enabled(.warn, "font"));
    try testing.expect(p.filter.enabled(.err, "font"));
    try testing.expect(p.filter.enabled(.warn, "core")); // default warn
    try testing.expect(!p.filter.enabled(.info, "core"));
}

test "a bare level and scopes mix, in any order; off silences" {
    const p = parse("font:debug,off", .info);
    try testing.expect(!p.filter.enabled(.err, "wayland"));
    try testing.expect(p.filter.enabled(.debug, "font"));
    const q = parse("info,wayland:off", .warn);
    try testing.expect(!q.filter.enabled(.err, "wayland"));
    try testing.expect(q.filter.enabled(.info, "text"));
}

test "long level names and case are accepted" {
    const p = parse("ERROR,font:Warning", .debug);
    try testing.expect(!p.filter.enabled(.warn, "core"));
    try testing.expect(p.filter.enabled(.warn, "font"));
}

test "bad entries are skipped and reported, the rest still applies" {
    const p = parse("font:loud, :debug, wayland:, chatty, core:debug", .warn);
    try testing.expectEqual(4, p.bad_len);
    try testing.expectEqualStrings("font:loud", p.bad[0]);
    try testing.expectEqualStrings("chatty", p.bad[3]);
    try testing.expect(p.filter.enabled(.debug, "core"));
    try testing.expect(!p.filter.enabled(.info, "font"));
}

test "unknown scope names are reported, known ones kept" {
    const p = parse("off,fonnt:debug,swala:info,default:warn", .warn);
    try testing.expectEqual(1, p.bad_len);
    try testing.expectEqualStrings("fonnt:debug", p.bad[0]);
    try testing.expect(p.filter.enabled(.info, "swala"));
    try testing.expect(p.filter.enabled(.warn, "default"));
}

fn expectContents(dir: std.Io.Dir, path: []const u8, want: []const u8) !void {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(want, try dir.readFile(testing.io, path, &buf));
}

test "openLog never empties the edited file, by any name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "keep" });
    try testing.expectEqual(null, try openLog(io, tmp.dir, "./notes.txt", "notes.txt"));
    try expectContents(tmp.dir, "notes.txt", "keep");
    tmp.dir.hardLink("notes.txt", tmp.dir, "link.txt", io, .{}) catch return error.SkipZigTest;
    try testing.expectEqual(null, try openLog(io, tmp.dir, "link.txt", "notes.txt"));
    try expectContents(tmp.dir, "notes.txt", "keep");
}

test "openLog empties any other file, and creates a missing one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "keep" });
    try tmp.dir.writeFile(io, .{ .sub_path = "old.log", .data = "last run" });
    const f = (try openLog(io, tmp.dir, "old.log", "notes.txt")).?;
    f.close(io);
    try expectContents(tmp.dir, "old.log", "");
    const g = (try openLog(io, tmp.dir, "new.log", null)).?;
    g.close(io);
    try expectContents(tmp.dir, "new.log", "");
}

test "an empty setting keeps the default" {
    const p = parse(" ", .warn);
    try testing.expectEqual(0, p.bad_len);
    try testing.expect(p.filter.enabled(.warn, "core"));
    try testing.expect(!p.filter.enabled(.info, "core"));
}

test "lines carry time, level, scope and message" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeLine(&w, 1_234_567_891, .warn, .font, "{s}: {d}", .{ "x", 3 });
    try writeLine(&w, 5_000, .debug, .default, "plain", .{});
    try testing.expectEqualStrings(
        "   1.234567 warning(font): x: 3\n" ++
            "   0.000005 debug: plain\n",
        w.buffered(),
    );
}
