// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Compose key sequences: Compose (the `Multi_key` keysym), then keys
//! that name a character (`o` `c` types ©). The sequences come from the
//! X11 Compose file format (Compose(5),
//! https://www.x.org/releases/current/doc/man/man5/Compose.5.xhtml), as
//! xkbcommon reads it:
//!
//!     <Multi_key> <o> <c> : "©" copyright # COPYRIGHT SIGN
//!
//! A line is keysyms in angle brackets, a colon, then the text in quotes
//! (and optionally a keysym name, ignored). Only sequences starting with
//! `<Multi_key>` are kept: dead keys are `dead_keys.zig`'s.
//!
//! Which file (`Env`, from the app): `$XCOMPOSEFILE`, else `~/.XCompose`,
//! else the locale's (`/usr/share/X11/locale/<locale>/Compose`, locale
//! from `LC_ALL`, `LC_CTYPE`, `LANG`). `include "%L"` pulls in the locale's file;
//! other includes are skipped.
//!
//! The files are untrusted text: lines that don't parse are skipped, and
//! sizes are bounded.

const std = @import("std");
const linux = std.os.linux;
const keys = @import("../key.zig");

const log = std.log.scoped(.wayland);

/// The Compose key's keysym.
pub const multi_key = 0xff20;
/// Longest sequence kept (after Compose).
pub const max_keys = 6;
/// Largest Compose file read.
const max_file = 2 << 20;

/// Compose sequences, looked up a key at a time.
pub const Table = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// The text of every entry, one after another.
    text: std.ArrayList(u8) = .empty,

    const Entry = struct {
        keysyms: [max_keys]u32,
        len: u8,
        text_start: u32,
        text_len: u8,
    };

    pub fn deinit(t: *Table, gpa: std.mem.Allocator) void {
        t.entries.deinit(gpa);
        t.text.deinit(gpa);
        t.* = undefined;
    }

    /// What typing `typed` (the keysyms after Compose) gives so far.
    pub const Match = union(enum) {
        /// A sequence: type this.
        text: []const u8,
        /// The start of one or more sequences: wait for more.
        prefix,
        /// No sequence starts this way.
        none,
    };

    pub fn lookup(t: *const Table, typed: []const u32) Match {
        var prefix = false;
        for (t.entries.items) |e| {
            const ks = e.keysyms[0..e.len];
            if (ks.len < typed.len or !std.mem.eql(u32, ks[0..typed.len], typed)) continue;
            if (ks.len == typed.len) return .{ .text = t.text.items[e.text_start..][0..e.text_len] };
            prefix = true;
        }
        return if (prefix) .prefix else .none;
    }

    /// Adds the sequences in Compose file `source`. `locale_file` is
    /// what `include "%L"` reads (null skips it).
    pub fn parse(t: *Table, gpa: std.mem.Allocator, source: []const u8, locale_file: ?[]const u8) error{OutOfMemory}!void {
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, line, "include")) {
                const arg = std.mem.trim(u8, line["include".len..], " \t");
                if (std.mem.startsWith(u8, arg, "\"%L\"")) if (locale_file) |l| try t.parse(gpa, l, null);
                continue;
            }
            t.parseLine(gpa, line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Skip => {},
            };
        }
    }

    fn parseLine(t: *Table, gpa: std.mem.Allocator, line: []const u8) error{ OutOfMemory, Skip }!void {
        if (line.len == 0 or line[0] == '#') return error.Skip;
        var e: Entry = .{ .keysyms = undefined, .len = 0, .text_start = 0, .text_len = 0 };
        var i: usize = 0;
        var first = true;
        // Keysyms: <name> ...
        while (true) {
            while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
            if (i >= line.len or line[i] != '<') break;
            const close = std.mem.indexOfScalarPos(u8, line, i, '>') orelse return error.Skip;
            const sym = keys.keysym(line[i + 1 .. close]) orelse return error.Skip;
            i = close + 1;
            if (first) {
                if (sym.keysym != multi_key) return error.Skip; // dead keys and such: not ours
                first = false;
                continue;
            }
            if (e.len == max_keys) return error.Skip;
            e.keysyms[e.len] = sym.keysym;
            e.len += 1;
        }
        if (e.len == 0 or i >= line.len or line[i] != ':') return error.Skip;
        i += 1;
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i >= line.len or line[i] != '"') return error.Skip; // keysym-only results: not taken
        i += 1;
        // The text, with \" \\ \n and octal/hex escapes.
        var buf: [64]u8 = undefined;
        var n: usize = 0;
        while (true) {
            if (i >= line.len) return error.Skip; // unterminated
            var c = line[i];
            i += 1;
            if (c == '"') break;
            if (c == '\\') {
                if (i >= line.len) return error.Skip;
                c = line[i];
                i += 1;
                switch (c) {
                    'n' => c = '\n',
                    'x', 'X' => {
                        const end = hexEnd(line, i);
                        c = std.fmt.parseInt(u8, line[i..end], 16) catch return error.Skip;
                        i = end;
                    },
                    '0'...'7' => {
                        var end = i;
                        while (end < line.len and end < i + 2 and line[end] >= '0' and line[end] <= '7') end += 1;
                        c = std.fmt.parseInt(u8, line[i - 1 .. end], 8) catch return error.Skip;
                        i = end;
                    },
                    else => {}, // \" \\ and anything else: itself
                }
            }
            if (n == buf.len) return error.Skip;
            buf[n] = c;
            n += 1;
        }
        if (n == 0 or !std.unicode.utf8ValidateSlice(buf[0..n])) return error.Skip;
        if (t.text.items.len + n > std.math.maxInt(u32)) return error.Skip;
        e.text_start = @intCast(t.text.items.len);
        e.text_len = @intCast(n);
        try t.text.appendSlice(gpa, buf[0..n]);
        errdefer t.text.shrinkRetainingCapacity(e.text_start);
        try t.entries.append(gpa, e);
    }
};

fn hexEnd(line: []const u8, from: usize) usize {
    var end = from;
    while (end < line.len and end < from + 2 and std.ascii.isHex(line[end])) end += 1;
    return end;
}

/// The environment variables that say which Compose file to read (the
/// app has them).
pub const Env = struct {
    xcomposefile: ?[]const u8 = null,
    home: ?[]const u8 = null,
    lc_all: ?[]const u8 = null,
    lc_ctype: ?[]const u8 = null,
    lang: ?[]const u8 = null,
};

/// Reads the user's Compose sequences (see the file header); an empty
/// table when there are none.
pub fn load(gpa: std.mem.Allocator, env: Env) error{OutOfMemory}!Table {
    var t: Table = .{};
    errdefer t.deinit(gpa);
    var locale_path: [256]u8 = undefined;
    const locale = localeFile(&locale_path, env);
    const locale_text = if (locale) |p| try readFile(gpa, p) else null;
    defer if (locale_text) |l| gpa.free(l);

    var user_path: [512]u8 = undefined;
    const user: ?[:0]const u8 = if (nonEmpty(env.xcomposefile)) |p|
        std.fmt.bufPrintSentinel(&user_path, "{s}", .{p}, 0) catch null
    else if (nonEmpty(env.home)) |h|
        std.fmt.bufPrintSentinel(&user_path, "{s}/.XCompose", .{h}, 0) catch null
    else
        null;
    if (user) |p| if (try readFile(gpa, p)) |text| {
        defer gpa.free(text);
        try t.parse(gpa, text, locale_text);
        log.debug("compose: {d} sequences from {s}", .{ t.entries.items.len, p });
        return t;
    };
    if (locale_text) |l| try t.parse(gpa, l, null);
    log.debug("compose: {d} sequences from {s}", .{ t.entries.items.len, locale orelse "nowhere" });
    return t;
}

fn localeFile(buf: []u8, env: Env) ?[:0]const u8 {
    const name = nonEmpty(env.lc_all) orelse nonEmpty(env.lc_ctype) orelse nonEmpty(env.lang) orelse "en_US.UTF-8";
    // "C" and "POSIX" have no Compose file; theirs is en_US's.
    const l = if (name.len == 0 or std.mem.eql(u8, name, "C") or std.mem.eql(u8, name, "POSIX") or std.mem.startsWith(u8, name, "C.")) "en_US.UTF-8" else name;
    if (std.mem.indexOfAny(u8, l, "/") != null) return null; // not a path
    return std.fmt.bufPrintSentinel(buf, "/usr/share/X11/locale/{s}/Compose", .{l}, 0) catch null;
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

/// The whole file at `path`, or null when it can't be read.
// ponytail: blocking reads on first use of Compose (a few hundred KiB).
fn readFile(gpa: std.mem.Allocator, path: [:0]const u8) error{OutOfMemory}!?[]u8 {
    const rc = linux.open(path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [16 << 10]u8 = undefined;
    while (out.items.len < max_file) {
        const n = linux.read(fd, &buf, @min(buf.len, max_file - out.items.len));
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) break else try out.appendSlice(gpa, buf[0..n]),
            .INTR => {},
            else => {
                out.deinit(gpa);
                return null;
            },
        }
    }
    return try out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "Compose lines: keysyms after Multi_key, then the text; others skipped" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    try t.parse(testing.allocator,
        \\# a comment
        \\<Multi_key> <o> <c> : "©" copyright # COPYRIGHT SIGN
        \\<Multi_key> <minus> <minus> <minus> : "—" emdash
        \\<Multi_key> <quotedbl> <a> : "\"a\\"
        \\<Multi_key> <x> <U263A> : "\342\230\272"
        \\<dead_acute> <e> : "é" eacute
        \\<Multi_key> <nosuchkey> : "x"
        \\<Multi_key> <a> : "unterminated
        \\<Multi_key> <a> <b> : eacute
        \\garbage <<< :: """
    , null);
    try testing.expectEqual(4, t.entries.items.len);
    const o = keys.keysym("o").?.keysym;
    const c = keys.keysym("c").?.keysym;
    const minus = keys.keysym("minus").?.keysym;
    try testing.expectEqual(Table.Match.prefix, t.lookup(&.{o}));
    try testing.expectEqualStrings("©", t.lookup(&.{ o, c }).text);
    try testing.expectEqual(Table.Match.none, t.lookup(&.{ o, o }));
    try testing.expectEqual(Table.Match.prefix, t.lookup(&.{ minus, minus }));
    try testing.expectEqualStrings("—", t.lookup(&.{ minus, minus, minus }).text);
    try testing.expectEqualStrings("\"a\\", t.lookup(&.{ keys.keysym("quotedbl").?.keysym, keys.keysym("a").?.keysym }).text);
    try testing.expectEqualStrings("☺", t.lookup(&.{ keys.keysym("x").?.keysym, keys.keysym("U263A").?.keysym }).text);
}

test "include \"%L\" reads the locale's file; other includes are skipped" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    try t.parse(testing.allocator,
        \\include "%L"
        \\include "/etc/elsewhere"
        \\<Multi_key> <o> <c> : "(c)"
    , "<Multi_key> <a> <a> : \"å\"\n");
    try testing.expectEqual(2, t.entries.items.len);
    const a = keys.keysym("a").?.keysym;
    try testing.expectEqualStrings("å", t.lookup(&.{ a, a }).text);
}

test "the system's Compose file, when there is one, parses" {
    var t = try load(testing.allocator, .{ .lang = "en_US.UTF-8" });
    defer t.deinit(testing.allocator);
    if (t.entries.items.len == 0) return error.SkipZigTest; // no X11 locale data here
    try testing.expect(t.entries.items.len > 1000);
    const o = keys.keysym("o").?.keysym;
    const c = keys.keysym("c").?.keysym;
    try testing.expectEqualStrings("©", t.lookup(&.{ o, c }).text);
}
