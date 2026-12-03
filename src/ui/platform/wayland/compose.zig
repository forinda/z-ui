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
//! Which file (`Env`, from the app), as xkbcommon picks it: the first of
//! `$XCOMPOSEFILE`, `$XDG_CONFIG_HOME/XCompose` (`~/.config/XCompose`),
//! `~/.XCompose` that can be read, else the locale's (locale from
//! `LC_ALL`, `LC_CTYPE`, `LANG`; its file from `compose.dir`). Of the
//! same sequence, the later line wins; a sequence that starts a longer
//! one gives way to it. `include "%L"` pulls in the locale's file;
//! other includes are skipped.
//!
//! The files are untrusted text: lines that don't parse are skipped, and
//! sizes are bounded.

const std = @import("std");
const builtin = @import("builtin");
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

    /// Most times one file expands `include "%L"`: each reparses
    /// thousands of lines. Later ones are skipped.
    pub const max_includes = 4;

    /// Adds the sequences in Compose file `source`. `locale_file` is
    /// what `include "%L"` reads (null skips it), in place: later lines
    /// win, so an include after an override restores the locale's rule.
    pub fn parse(t: *Table, gpa: std.mem.Allocator, source: []const u8, locale_file: ?[]const u8) error{OutOfMemory}!void {
        var includes: usize = 0;
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, line, "include")) {
                const arg = std.mem.trim(u8, line["include".len..], " \t");
                if (std.mem.startsWith(u8, arg, "\"%L\"")) if (locale_file) |l| {
                    if (includes == max_includes) {
                        log.info("compose: include \"%L\" asked over {d} times; skipping the rest", .{max_includes});
                    } else {
                        includes += 1;
                        try t.parse(gpa, l, null);
                    }
                };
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
            var sym = keys.keysym(line[i + 1 .. close]) orelse return error.Skip;
            // Keymaps type Latin-1 characters as their Latin-1 keysyms
            // (eacute, 0xe9), never as U00E9 (0x10000e9).
            // ponytail: the keymap parser (key.keysym) could do this too.
            if ((sym.keysym >= 0x1000020 and sym.keysym <= 0x100007e) or (sym.keysym >= 0x10000a0 and sym.keysym <= 0x10000ff)) sym.keysym -= 0x1000000;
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
        if (n == 0 or std.mem.indexOfScalar(u8, buf[0..n], 0) != null or !std.unicode.utf8ValidateSlice(buf[0..n])) return error.Skip;
        if (t.text.items.len + n > std.math.maxInt(u32)) return error.Skip;
        // Conflicts, as xkbcommon resolves them: the same sequence again
        // replaces it; a sequence that a longer one starts with gives way.
        const seq = e.keysyms[0..e.len];
        var i_old: usize = 0;
        while (i_old < t.entries.items.len) {
            const old = t.entries.items[i_old].keysyms[0..t.entries.items[i_old].len];
            const shared = @min(old.len, seq.len);
            if (std.mem.eql(u32, old[0..shared], seq[0..shared])) {
                if (seq.len < old.len) return error.Skip; // the new one is a prefix
                _ = t.entries.orderedRemove(i_old); // the same, or a prefix of the new
                continue;
            }
            i_old += 1;
        }
        // ponytail: replaced entries' text stays in `text`.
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
    xdg_config_home: ?[]const u8 = null,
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
    const locale = try localeFile(gpa, &locale_path, env);
    const locale_text = if (locale) |p| try readFile(gpa, p) else null;
    defer if (locale_text) |l| gpa.free(l);

    // The user's file: the first of these that can be read.
    var paths: [3][512]u8 = undefined;
    var candidates: [3]?[:0]const u8 = @splat(null);
    if (nonEmpty(env.xcomposefile)) |p| candidates[0] = std.fmt.bufPrintSentinel(&paths[0], "{s}", .{p}, 0) catch null;
    if (nonEmpty(env.xdg_config_home)) |c| {
        candidates[1] = std.fmt.bufPrintSentinel(&paths[1], "{s}/XCompose", .{c}, 0) catch null;
    } else if (nonEmpty(env.home)) |h| {
        candidates[1] = std.fmt.bufPrintSentinel(&paths[1], "{s}/.config/XCompose", .{h}, 0) catch null;
    }
    if (nonEmpty(env.home)) |h| candidates[2] = std.fmt.bufPrintSentinel(&paths[2], "{s}/.XCompose", .{h}, 0) catch null;
    for (candidates) |candidate| if (candidate) |p| if (try readFile(gpa, p)) |text| {
        defer gpa.free(text);
        try t.parse(gpa, text, locale_text);
        log.debug("compose: {d} sequences from {s}", .{ t.entries.items.len, p });
        return t;
    };
    if (locale_text) |l| try t.parse(gpa, l, null);
    log.debug("compose: {d} sequences from {s}", .{ t.entries.items.len, locale orelse "nowhere" });
    return t;
}

/// The locale's Compose file, as `compose.dir` maps it.
fn localeFile(gpa: std.mem.Allocator, buf: []u8, env: Env) error{OutOfMemory}!?[:0]const u8 {
    const name = nonEmpty(env.lc_all) orelse nonEmpty(env.lc_ctype) orelse nonEmpty(env.lang) orelse "en_US.UTF-8";
    const dir = try readFile(gpa, locale_root ++ "/compose.dir");
    defer if (dir) |d| gpa.free(d);
    return localeFileFrom(buf, name, dir orelse "");
}

const locale_root = "/usr/share/X11/locale";

/// The Compose file of locale `name`, looked up in `compose_dir` (lines
/// of "<file>: <locale>") after normalizing the name as libX11 does
/// (`de_DE.utf8@euro` is `de_DE.UTF-8`); UTF-8 locales not listed use
/// en_US's.
fn localeFileFrom(buf: []u8, name: []const u8, compose_dir: []const u8) ?[:0]const u8 {
    if (std.mem.indexOfAny(u8, name, "/ \t") != null) return null; // not a locale name
    var norm: [64]u8 = undefined;
    const at = std.mem.indexOfScalar(u8, name, '@') orelse name.len;
    var l = name[0..at];
    // "C" and "POSIX" have no Compose file; theirs is en_US's.
    if (l.len == 0 or std.mem.eql(u8, l, "C") or std.mem.eql(u8, l, "POSIX") or std.mem.startsWith(u8, l, "C.")) l = "en_US.UTF-8";
    var utf8 = false;
    if (std.mem.indexOfScalar(u8, l, '.')) |dot| {
        const codeset = l[dot + 1 ..];
        if (std.ascii.eqlIgnoreCase(codeset, "utf8") or std.ascii.eqlIgnoreCase(codeset, "utf-8")) {
            utf8 = true;
            l = std.fmt.bufPrint(&norm, "{s}.UTF-8", .{l[0..dot]}) catch return null;
        }
    }
    var lines = std.mem.splitScalar(u8, compose_dir, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const locale = std.mem.trim(u8, line[colon + 1 ..], " \t");
        const file = line[0..colon];
        if (!std.mem.eql(u8, locale, l)) continue;
        if (std.mem.indexOf(u8, file, "..") != null) return null;
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ locale_root, file }, 0) catch null;
    }
    if (!utf8) return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/en_US.UTF-8/Compose", .{locale_root}, 0) catch null;
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

/// The whole file at `path`, or null when it can't be read.
// ponytail: blocking reads on first use of Compose (a few hundred KiB).
fn readFile(gpa: std.mem.Allocator, path: [:0]const u8) error{OutOfMemory}!?[]u8 {
    // Compose files are an X11/Wayland thing: elsewhere there are none
    // (and these are Linux syscalls).
    if (builtin.os.tag != .linux) return null;
    // Non-blocking: a FIFO with no writer reads as empty, never hangs.
    const rc = linux.open(path, .{ .CLOEXEC = true, .NONBLOCK = true }, 0);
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

test "conflicts resolve as xkbcommon does: later wins, a prefix gives way to the longer" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    try t.parse(testing.allocator,
        \\include "%L"
        \\<Multi_key> <o> <c> : "(c)"
        \\<Multi_key> <o> : "X"
        \\<Multi_key> <e> <e> <e> : "ə"
    , "<Multi_key> <o> <c> : \"©\"\n<Multi_key> <e> <e> : \"ē\"\n");
    const o = keys.keysym("o").?.keysym;
    const c = keys.keysym("c").?.keysym;
    const e = keys.keysym("e").?.keysym;
    try testing.expectEqualStrings("(c)", t.lookup(&.{ o, c }).text); // the user's
    try testing.expectEqual(Table.Match.prefix, t.lookup(&.{o})); // "o" alone: skipped
    try testing.expectEqual(Table.Match.prefix, t.lookup(&.{ e, e })); // "e e" gave way
    try testing.expectEqualStrings("ə", t.lookup(&.{ e, e, e }).text);
}

test "U names of Latin-1 characters are their Latin-1 keysyms; NUL results are skipped" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    try t.parse(testing.allocator,
        \\<Multi_key> <U0065> <U00E9> : "x"
        \\<Multi_key> <a> <b> : "\0"
    , null);
    try testing.expectEqualStrings("x", t.lookup(&.{ keys.keysym("e").?.keysym, keys.keysym("eacute").?.keysym }).text);
    try testing.expectEqual(1, t.entries.items.len);
}

test "locale names find their Compose file through compose.dir" {
    const dir =
        \\# comment
        \\en_US.UTF-8/Compose:  en_US.UTF-8
        \\en_US.UTF-8/Compose:  de_DE.UTF-8
        \\pt_BR.UTF-8/Compose:  pt_BR.UTF-8
        \\iso8859-1/Compose:  en_US.ISO8859-1
    ;
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("/usr/share/X11/locale/en_US.UTF-8/Compose", localeFileFrom(&buf, "de_DE.utf8@euro", dir).?);
    try testing.expectEqualStrings("/usr/share/X11/locale/pt_BR.UTF-8/Compose", localeFileFrom(&buf, "pt_BR.UTF-8", dir).?);
    try testing.expectEqualStrings("/usr/share/X11/locale/en_US.UTF-8/Compose", localeFileFrom(&buf, "xx_YY.UTF-8", dir).?); // unlisted UTF-8
    try testing.expectEqual(null, localeFileFrom(&buf, "../../etc", dir));
}

test "the locale's file is included a few times at most, however often asked" {
    const locale = "<Multi_key> <o> <c> : \"©\"\n<Multi_key> <e> <e> : \"ē\"\n";
    var once: Table = .{};
    defer once.deinit(testing.allocator);
    try once.parse(testing.allocator, "include \"%L\"\n", locale);
    var many: Table = .{};
    defer many.deinit(testing.allocator);
    var asks: std.ArrayList(u8) = .empty;
    defer asks.deinit(testing.allocator);
    for (0..100) |_| try asks.appendSlice(testing.allocator, "include \"%L\"\n");
    try many.parse(testing.allocator, asks.items, locale);
    try testing.expect(many.text.items.len <= Table.max_includes * once.text.items.len);
    try testing.expectEqual(once.entries.items.len, many.entries.items.len);
}

test "a later include of the locale's file still wins over what came before" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    try t.parse(testing.allocator,
        \\include "%L"
        \\<Multi_key> <o> <c> : "(c)"
        \\include "%L"
    , "<Multi_key> <o> <c> : \"©\"\n");
    const o = keys.keysym("o").?.keysym;
    const c = keys.keysym("c").?.keysym;
    try testing.expectEqualStrings("©", t.lookup(&.{ o, c }).text);
}
