// SPDX-License-Identifier: MIT

//! Remote assets kept on disk (#1130, `Assets.cache_dir`): each URL's
//! body and what its server said about keeping it, so a later launch
//! draws it at once and asks the server only whether it changed
//! (RFC 9111: `Cache-Control` `max-age`, `no-store`, `no-cache`;
//! validators `ETag` and `Last-Modified` for `If-None-Match` and
//! `If-Modified-Since`, RFC 9110 §13).
//!
//! Files are named by the SHA-256 of the URL (`<hex>.body`, `<hex>.meta`),
//! never by the URL itself. The meta file is untrusted on read: a
//! version line, then the ETag, Last-Modified and the time it stays
//! fresh until, each line bounded; anything else is a miss. Written
//! atomically (a temporary file renamed over), the body before its meta,
//! so a crash leaves a miss, never a meta naming another body.
// ponytail: no eviction; the folder grows with the URLs an app shows.
// An LRU by size when an app shows unbounded URLs (a feed).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// What a server said about keeping a response.
pub const Meta = struct {
    /// Its `ETag`, as sent (quotes kept), empty none.
    etag: []const u8 = "",
    /// Its `Last-Modified`, as sent, empty none.
    modified: []const u8 = "",
    /// Seconds since 1970 it may be used without asking (`max-age`);
    /// 0: ask every time (`no-cache`, or no `max-age`).
    fresh_until: i64 = 0,
    /// False: not kept at all (`no-store`).
    store: bool = true,
};

/// Longest a validator is kept (longer: not kept, so the URL is fetched
/// whole next time).
pub const max_validator = 256;
const version = "zui-asset 2";

/// What a response says about keeping it, at `now_s` (seconds since 1970).
pub fn metaOf(etag: ?[]const u8, modified: ?[]const u8, cache_control: ?[]const u8, now_s: i64) Meta {
    var m: Meta = .{ .etag = clean(etag), .modified = clean(modified) };
    var no_cache = false;
    var it: Directives = .{ .text = cache_control orelse "" };
    while (it.next()) |d| {
        // A directive by its exact name (`no-cache="field"` too); an
        // extension's quoted value is never one.
        const name = d[0 .. std.mem.indexOfScalar(u8, d, '=') orelse d.len];
        if (std.ascii.eqlIgnoreCase(name, "no-store")) m.store = false;
        if (std.ascii.eqlIgnoreCase(name, "no-cache")) no_cache = true;
        if (std.ascii.eqlIgnoreCase(name, "max-age") and name.len < d.len) {
            const s = std.fmt.parseInt(u32, d[name.len + 1 ..], 10) catch continue; // a bad one: none
            m.fresh_until = now_s +| s;
        }
    }
    // `no-cache` wins wherever it is in the list.
    if (no_cache) m.fresh_until = 0;
    return m;
}

/// `Cache-Control`'s directives, split at commas outside quoted values
/// (RFC 9110 § 5.6: a quoted string may hold commas and `\` escapes),
/// each trimmed.
const Directives = struct {
    text: []const u8,
    at: usize = 0,

    fn next(d: *Directives) ?[]const u8 {
        while (d.at < d.text.len) {
            const start = d.at;
            var quoted = false;
            while (d.at < d.text.len) : (d.at += 1) {
                const ch = d.text[d.at];
                if (quoted and ch == '\\') {
                    d.at += 1; // the escaped byte, whatever it is
                } else if (ch == '"') {
                    quoted = !quoted;
                } else if (ch == ',' and !quoted) break;
            }
            const one = std.mem.trim(u8, d.text[start..@min(d.at, d.text.len)], " \t");
            if (d.at < d.text.len) d.at += 1; // past the comma
            if (one.len > 0) return one;
        }
        return null;
    }
};

/// A validator kept only when it is printable ASCII within `max_validator`.
fn clean(v: ?[]const u8) []const u8 {
    const s = v orelse return "";
    if (s.len > max_validator) return "";
    for (s) |c| if (c < 0x20 or c > 0x7e) return "";
    return s;
}

/// The files' base name for `url`: its SHA-256 in hex.
pub fn key(url: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(url, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// A kept response: its body and meta, owned (`deinit`).
pub const Cached = struct {
    body: []u8,
    meta: Meta,
    /// The meta's strings live here.
    text: []u8,

    pub fn deinit(c: *Cached, gpa: std.mem.Allocator) void {
        gpa.free(c.body);
        gpa.free(c.text);
    }
};

/// `url`'s kept response in `dir`, at most `max` bytes of body; null: none,
/// or one that doesn't read (a miss, never an error).
pub fn read(gpa: std.mem.Allocator, io: Io, dir: []const u8, url: []const u8, max: usize) error{OutOfMemory}!?Cached {
    const k = key(url);
    var d = std.Io.Dir.cwd().openDir(io, dir, .{}) catch return null;
    defer d.close(io);
    const readIn = @import("Assets.zig").readIn;
    const text = (try readIn(gpa, io, d, &(k ++ ".meta".*), 4 * max_validator)) orelse return null;
    errdefer gpa.free(text);
    const parsed = parse(text) orelse {
        gpa.free(text);
        return null;
    };
    const meta = parsed.meta;
    const body = (try readIn(gpa, io, d, &(k ++ ".body".*), max +| 1)) orelse {
        gpa.free(text);
        return null;
    };
    // A body and meta of different responses (a write cut between the
    // two, two writers at once): a miss.
    if (body.len > max or !std.mem.eql(u8, &bodyHash(body), &parsed.hash)) {
        gpa.free(body);
        gpa.free(text);
        return null;
    }
    return .{ .body = body, .meta = meta, .text = text };
}

/// The body's SHA-256 in hex: its meta names the body it goes with.
fn bodyHash(body: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// A meta file's lines, or null when they aren't what `write` writes.
fn parse(text: []const u8) ?struct { meta: Meta, hash: [64]u8 } {
    var it = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, it.next() orelse return null, version)) return null;
    const etag = it.next() orelse return null;
    const modified = it.next() orelse return null;
    const fresh = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    const hash = it.next() orelse return null;
    if (hash.len != 64) return null;
    if (clean(etag).len != etag.len or clean(modified).len != modified.len) return null;
    return .{ .meta = .{ .etag = etag, .modified = modified, .fresh_until = fresh }, .hash = hash[0..64].* };
}

/// Keeps `body` and `meta` for `url` in `dir` (made, 0700, if missing);
/// failures are logged and forgotten: the cache is only ever a help.
pub fn write(gpa: std.mem.Allocator, io: Io, dir: []const u8, url: []const u8, body: []const u8, meta: Meta) void {
    if (!meta.store) return;
    writeOrFail(gpa, io, dir, url, body, meta) catch |err| {
        std.log.scoped(.core).info("asset cache: not kept ({t})", .{err});
    };
}

fn writeOrFail(gpa: std.mem.Allocator, io: Io, dir: []const u8, url: []const u8, body: []const u8, meta: Meta) !void {
    // Private to the user: 0700 (paths.zig; Windows: the user alone).
    var d = try @import("../platform/paths.zig").createOpen(io, dir);
    defer d.close(io);
    const k = key(url);
    const text = try std.fmt.allocPrint(gpa, version ++ "\n{s}\n{s}\n{d}\n{s}\n", .{ clean(meta.etag), clean(meta.modified), meta.fresh_until, &bodyHash(body) });
    defer gpa.free(text);
    try atomic(io, d, &(k ++ ".body".*), body);
    try atomic(io, d, &(k ++ ".meta".*), text);
}

fn atomic(io: Io, d: std.Io.Dir, name: []const u8, data: []const u8) !void {
    var f = try d.createFileAtomic(io, name, .{ .permissions = private_file, .replace = true });
    defer f.deinit(io);
    try f.file.writeStreamingAll(io, data);
    try f.replace(io);
}

/// Mode 0600 where files have modes; the default elsewhere (Windows,
/// where the folder's ACL is the user's alone).
const private_file: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode"))
    .fromMode(0o600)
else
    .default_file;

/// Seconds since 1970 now.
pub fn nowSeconds(io: Io) i64 {
    return @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

const testing = std.testing;

test "#1130 asset cache: max-age gives a time it's fresh until; no-cache asks every time; no-store keeps nothing; validators kept only when clean" {
    const m = metaOf("\"v1\"", "Wed, 21 Oct 2026 07:28:00 GMT", "public, max-age=60", 1000);
    try testing.expectEqualStrings("\"v1\"", m.etag);
    try testing.expectEqual(1060, m.fresh_until);
    try testing.expect(m.store);
    try testing.expectEqual(0, metaOf(null, null, "max-age=60, no-cache", 1000).fresh_until);
    try testing.expectEqual(0, metaOf(null, null, "max-age=oops", 1000).fresh_until);
    try testing.expectEqual(1060, metaOf(null, null, "max-age=60, x-note=\"no-cache\"", 1000).fresh_until);
    // Commas inside a quoted value aren't directives.
    try testing.expect(metaOf(null, null, "max-age=60, x-note=\"one, no-store=foo, two\"", 1000).store);
    try testing.expectEqual(1000, metaOf(null, null, "max-age=0, x-note=\"one, max-age=604800, \\\"two\"", 1000).fresh_until);
    try testing.expect(!metaOf(null, null, "no-store", 0).store);
    try testing.expectEqualStrings("", metaOf("\"a\nb\"", null, null, 0).etag);
    const long: [max_validator + 1]u8 = @splat('x');
    try testing.expectEqualStrings("", metaOf(&long, null, null, 0).etag);
}

test "#1130 asset cache: a body and its meta kept and read back; another URL a miss; a damaged meta or a body past the limit a miss" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/assets", .{tmp.sub_path});
    const url = "https://example.org/a.png";
    write(testing.allocator, testing.io, dir, url, "pixels", .{ .etag = "\"v1\"", .fresh_until = 42 });
    var c = (try read(testing.allocator, testing.io, dir, url, 64)).?;
    defer c.deinit(testing.allocator);
    try testing.expectEqualStrings("pixels", c.body);
    try testing.expectEqualStrings("\"v1\"", c.meta.etag);
    try testing.expectEqual(42, c.meta.fresh_until);
    try testing.expect((try read(testing.allocator, testing.io, dir, "https://example.org/b.png", 64)) == null);
    // Private to the user.
    var st: std.os.linux.Statx = undefined;
    var pb: [300]u8 = undefined;
    const body_path = try std.fmt.bufPrintSentinel(&pb, "{s}/{s}.body", .{ dir, key(url) }, 0);
    try testing.expectEqual(0, std.os.linux.statx(std.os.linux.AT.FDCWD, body_path, 0, .{ .MODE = true }, &st));
    try testing.expectEqual(0o600, st.mode & 0o777);
    const dir_z = try std.fmt.bufPrintSentinel(&pb, "{s}", .{dir}, 0);
    try testing.expectEqual(0, std.os.linux.statx(std.os.linux.AT.FDCWD, dir_z, 0, .{ .MODE = true }, &st));
    try testing.expectEqual(0o700, st.mode & 0o777);
    try testing.expect((try read(testing.allocator, testing.io, dir, url, 3)) == null);
    // Nothing kept for no-store.
    write(testing.allocator, testing.io, dir, "https://example.org/c", "x", .{ .store = false });
    try testing.expect((try read(testing.allocator, testing.io, dir, "https://example.org/c", 64)) == null);
    var sub = try tmp.dir.openDir(testing.io, "assets", .{});
    defer sub.close(testing.io);
    // A body another response's meta doesn't name: a miss.
    try sub.writeFile(testing.io, .{ .sub_path = &(key(url) ++ ".body".*), .data = "newer" });
    try testing.expect((try read(testing.allocator, testing.io, dir, url, 64)) == null);
    // A meta file that isn't ours: a miss.
    try sub.writeFile(testing.io, .{ .sub_path = &(key(url) ++ ".meta".*), .data = "zui-asset 1\n\"v1\"\n" });
    try testing.expect((try read(testing.allocator, testing.io, dir, url, 64)) == null);
}

test "#1130 asset cache: every prefix of a meta file reads or misses, never fails" {
    const hash: [64]u8 = @splat('a');
    const whole = version ++ "\n\"v\"\nWed\n12\n" ++ hash ++ "\n";
    for (0..whole.len + 1) |n| _ = parse(whole[0..n]);
    try testing.expect(parse(whole) != null);
}
