// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A small typed settings store: booleans, integers, floats and strings by
//! key, kept in a text file the user can read and edit.
//!
//! The file is `key = value` lines in a subset of TOML (https://toml.io/en/v1.0.0):
//! bare keys (`A-Z a-z 0-9 _ - .`; dotted, each part nonempty, and a key
//! never also the table of another: not `a` and `a.b`), `true`/`false`, decimal integers,
//! floats (`1.5`, `2e3`, `inf`, `nan`), basic strings in double quotes
//! with TOML's escapes; `#` comments and blank lines. So any TOML reader
//! reads it, and a person can fix it in a text editor. JSON would need
//! more punctuation and has no comments.
//!
//! The file is untrusted: reading it has budgets (file size, key count,
//! key and string length) and anything malformed is `error.Malformed`,
//! which an app can take as "start from the defaults" (`init`). A missing
//! file is an empty store: the first launch. Saving writes a temporary
//! file in the same directory, syncs it and renames it over the old one,
//! so a crash leaves the old file or the new one, never half of one.

const std = @import("std");
const paths = @import("../platform/paths.zig");

const Settings = @This();

gpa: std.mem.Allocator,
io: std.Io,
/// The directory the file is in, and its name (owned).
dir: []u8,
name: []u8,
/// Values by key, in the order they were read or first set (owned).
entries: std.StringArrayHashMapUnmanaged(Value) = .empty,

/// A stored value.
pub const Value = union(enum) {
    bool: bool,
    int: i64,
    float: f64,
    /// Valid UTF-8, owned by the store.
    string: []u8,
};

/// Most keys a file may hold, and a store may be given.
pub const max_keys = 256;
/// Longest key, in bytes.
pub const max_key_len = 64;
/// Longest string value, in bytes (as stored, not as escaped in the file).
pub const max_string_len = 1024;
/// Largest file read: room for every key at its longest, each string's
/// bytes all escaped (`\u0001`: 6 bytes), plus comments.
pub const max_file_bytes = max_keys * (max_key_len + 6 * max_string_len + 8) + (64 << 10);

/// Why a file couldn't be read into a store.
pub const ParseError = error{
    /// Not the format above: a bad line, key, value or escape, a key
    /// twice, or not UTF-8.
    Malformed,
    /// Over a budget: more than `max_keys` keys, a key or string too long,
    /// or a file over `max_file_bytes`.
    TooLarge,
    OutOfMemory,
};

/// Why `load` failed. Anything but `OutOfMemory` means the file is
/// unusable; `init` starts from the defaults.
pub const LoadError = ParseError || error{
    /// `name` is empty or not a plain file name (`/`, `.`, `..`).
    InvalidName,
    /// The file is there but couldn't be read (permissions, a directory).
    Unreadable,
};

/// Why a `set*` was refused; the store is unchanged.
pub const SetError = error{
    /// The key is empty, over `max_key_len` or has a character outside
    /// `A-Z a-z 0-9 _ - .`, has an empty dotted part (`a..b`), or is
    /// the table of another key or under one (`a` with `a.b`).
    InvalidKey,
    /// The string is over `max_string_len` bytes or isn't UTF-8.
    InvalidString,
    /// The store already has `max_keys` keys.
    TooMany,
    OutOfMemory,
};

/// An empty store saved to `dir`/`name` (copied). For a first launch
/// `load` gives one too; use this when `load` failed. Caller frees with
/// `deinit`.
pub fn init(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) error{ OutOfMemory, InvalidName }!Settings {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
        std.mem.indexOfAny(u8, name, "/\\") != null) return error.InvalidName;
    const dir_copy = try gpa.dupe(u8, dir);
    errdefer gpa.free(dir_copy);
    return .{ .gpa = gpa, .io = io, .dir = dir_copy, .name = try gpa.dupe(u8, name) };
}

/// The store in `dir`/`name` (copied): empty when there's no file yet
/// (the directory may be missing too). Caller frees with `deinit`.
// ponytail: a FIFO at the path would block the read; it is the app's own
// directory, so not guarded (files.zig opens nonblocking if it matters).
pub fn load(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) LoadError!Settings {
    var s = try init(gpa, io, dir, name);
    errdefer s.deinit();
    var d = std.Io.Dir.cwd().openDir(io, dir, .{}) catch |e| switch (e) {
        error.FileNotFound => return s,
        else => return error.Unreadable,
    };
    defer d.close(io);
    const text = d.readFileAlloc(io, name, gpa, .limited(max_file_bytes)) catch |e| switch (e) {
        error.FileNotFound => return s,
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.TooLarge,
        else => return error.Unreadable,
    };
    defer gpa.free(text);
    try s.parse(text);
    return s;
}

/// Frees the keys, strings and paths.
pub fn deinit(s: *Settings) void {
    var it = s.entries.iterator();
    while (it.next()) |e| s.freeEntry(e.key_ptr.*, e.value_ptr.*);
    s.entries.deinit(s.gpa);
    s.gpa.free(s.dir);
    s.gpa.free(s.name);
    s.* = undefined;
}

/// Reads `text` (a file's bytes) into the store. A key already there is
/// `Malformed`; on an error the store holds the lines before the bad one.
pub fn parse(s: *Settings, text: []const u8) ParseError!void {
    if (text.len > max_file_bytes) return error.TooLarge;
    if (!std.unicode.utf8ValidateSlice(text)) return error.Malformed;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var i: usize = 0;
        while (i < line.len and keyChar(line[i])) i += 1;
        const key = line[0..i];
        if (key.len == 0) return error.Malformed;
        if (key.len > max_key_len) return error.TooLarge;
        if (!s.keyFits(key)) return error.Malformed;
        i = skipSpace(line, i);
        if (i == line.len or line[i] != '=') return error.Malformed;
        i = skipSpace(line, i + 1);
        if (s.entries.contains(key)) return error.Malformed;
        if (s.entries.count() >= max_keys) return error.TooLarge;
        var value: Value = undefined;
        if (i < line.len and line[i] == '"') {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(s.gpa);
            i = try unescape(s.gpa, line, i + 1, &out);
            value = .{ .string = try out.toOwnedSlice(s.gpa) };
        } else {
            const start = i;
            while (i < line.len and line[i] != ' ' and line[i] != '\t' and line[i] != '#') i += 1;
            value = try scalar(line[start..i]);
        }
        errdefer if (value == .string) s.gpa.free(value.string);
        // After the value: only space and a comment.
        i = skipSpace(line, i);
        if (i < line.len and line[i] != '#') return error.Malformed;
        const key_copy = try s.gpa.dupe(u8, key);
        errdefer s.gpa.free(key_copy);
        try s.entries.put(s.gpa, key_copy, value);
    }
}

/// Writes the entries as the file's text, one `key = value` line each.
pub fn write(s: *const Settings, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var it = s.entries.iterator();
    while (it.next()) |e| {
        try w.print("{s} = ", .{e.key_ptr.*});
        switch (e.value_ptr.*) {
            .bool => |b| try w.writeAll(if (b) "true" else "false"),
            .int => |n| try w.print("{d}", .{n}),
            .float => |f| try writeFloat(w, f),
            .string => |str| try writeString(w, str),
        }
        try w.writeByte('\n');
    }
}

/// Why `save` failed; the file on disk is as it was.
pub const SaveError = std.Io.Dir.CreateDirPathOpenError || std.Io.Dir.CreateFileAtomicError ||
    std.Io.File.Writer.Error || std.Io.File.SyncError || std.Io.File.Atomic.ReplaceError || error{OutOfMemory};

/// Saves to the file atomically: a temporary file in the same directory,
/// written, synced and renamed over the old one, mode 0600; the directory
/// is made (0700) if it isn't there. Comments and the layout of a
/// hand-edited file are not kept.
// ponytail: the directory isn't synced after the rename, so a power cut
// right after may bring back the old file (never a torn one); fsync the
// directory if that ever matters.
pub fn save(s: *const Settings) SaveError!void {
    var text: std.Io.Writer.Allocating = .init(s.gpa);
    defer text.deinit();
    s.write(&text.writer) catch return error.OutOfMemory;
    var d = try std.Io.Dir.cwd().createDirPathOpen(s.io, s.dir, .{ .permissions = paths.private_dir });
    defer d.close(s.io);
    var file = try d.createFileAtomic(s.io, s.name, .{ .permissions = private_file, .replace = true });
    defer file.deinit(s.io);
    try file.file.writeStreamingAll(s.io, text.written());
    try file.file.sync(s.io);
    try file.replace(s.io);
}

/// The bool at `key`, or null if there is none or it's another type.
pub fn getBool(s: *const Settings, key: []const u8) ?bool {
    return switch (s.entries.get(key) orelse return null) {
        .bool => |b| b,
        else => null,
    };
}

/// The integer at `key`, or null if there is none or it's another type.
pub fn getInt(s: *const Settings, key: []const u8) ?i64 {
    return switch (s.entries.get(key) orelse return null) {
        .int => |n| n,
        else => null,
    };
}

/// The number at `key` (an integer read as a float too), or null.
pub fn getFloat(s: *const Settings, key: []const u8) ?f64 {
    return switch (s.entries.get(key) orelse return null) {
        .float => |f| f,
        .int => |n| @floatFromInt(n),
        else => null,
    };
}

/// The string at `key`, or null. Borrowed: valid until the key is set or
/// removed, or the store freed.
pub fn getString(s: *const Settings, key: []const u8) ?[]const u8 {
    return switch (s.entries.get(key) orelse return null) {
        .string => |str| str,
        else => null,
    };
}

/// Sets `key` to `value`, replacing what was there (of any type).
pub fn setBool(s: *Settings, key: []const u8, value: bool) SetError!void {
    return s.set(key, .{ .bool = value });
}

/// Sets `key` to `value`, replacing what was there.
pub fn setInt(s: *Settings, key: []const u8, value: i64) SetError!void {
    return s.set(key, .{ .int = value });
}

/// Sets `key` to `value`, replacing what was there.
pub fn setFloat(s: *Settings, key: []const u8, value: f64) SetError!void {
    return s.set(key, .{ .float = value });
}

/// Sets `key` to a copy of `value`, replacing what was there.
pub fn setString(s: *Settings, key: []const u8, value: []const u8) SetError!void {
    if (value.len > max_string_len or !std.unicode.utf8ValidateSlice(value)) return error.InvalidString;
    const copy = try s.gpa.dupe(u8, value);
    errdefer s.gpa.free(copy);
    return s.set(key, .{ .string = copy });
}

/// Removes `key`; nothing if it isn't there.
pub fn remove(s: *Settings, key: []const u8) void {
    const kv = s.entries.fetchOrderedRemove(key) orelse return;
    s.freeEntry(kv.key, kv.value);
}

/// Mode 0600 where files have modes; the default elsewhere (Windows).
const private_file: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode"))
    .fromMode(0o600)
else
    .default_file;

/// Takes `value` (its string owned) under `key`, freeing what it replaces.
fn set(s: *Settings, key: []const u8, value: Value) SetError!void {
    if (key.len == 0 or key.len > max_key_len) return error.InvalidKey;
    for (key) |c| if (!keyChar(c)) return error.InvalidKey;
    if (s.entries.getPtr(key)) |old| {
        if (old.* == .string) s.gpa.free(old.string);
        old.* = value;
        return;
    }
    if (!s.keyFits(key)) return error.InvalidKey;
    if (s.entries.count() >= max_keys) return error.TooMany;
    const key_copy = try s.gpa.dupe(u8, key);
    errdefer s.gpa.free(key_copy);
    try s.entries.put(s.gpa, key_copy, value);
}

/// Whether `key` (of key characters) can join the entries as a TOML
/// dotted key: no empty part (`.`, `a.`, `a..b`), and no key that is a
/// whole-part prefix of another (`a` and `a.b`: a value and a table).
// ponytail: a scan of every key, at most `max_keys`; a set of prefixes if
// that limit grows a lot.
fn keyFits(s: *const Settings, key: []const u8) bool {
    if (key[0] == '.' or key[key.len - 1] == '.' or std.mem.indexOf(u8, key, "..") != null) return false;
    for (s.entries.keys()) |other| {
        const short, const long = if (other.len < key.len) .{ other, key } else .{ key, other };
        if (short.len < long.len and std.mem.startsWith(u8, long, short) and long[short.len] == '.') return false;
    }
    return true;
}

fn freeEntry(s: *Settings, key: []const u8, value: Value) void {
    s.gpa.free(key);
    if (value == .string) s.gpa.free(value.string);
}

fn keyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn skipSpace(line: []const u8, from: usize) usize {
    var i = from;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return i;
}

/// A bare value: a bool, an integer or a float.
fn scalar(token: []const u8) ParseError!Value {
    if (token.len == 0) return error.Malformed;
    if (std.mem.eql(u8, token, "true")) return .{ .bool = true };
    if (std.mem.eql(u8, token, "false")) return .{ .bool = false };
    // Only number characters: parseFloat also takes hex and such.
    const unsigned = std.mem.trimStart(u8, token, "+-");
    if (!std.mem.eql(u8, unsigned, "inf") and !std.mem.eql(u8, unsigned, "nan"))
        for (token) |c| if (!std.ascii.isDigit(c) and std.mem.indexOfScalar(u8, "+-._eE", c) == null)
            return error.Malformed;
    if (std.fmt.parseInt(i64, token, 10)) |n| return .{ .int = n } else |e| switch (e) {
        // A float such as 1e20 written as `100000000000000000000.0`
        // overflows before its point: only a plain integer is malformed.
        error.Overflow => if (std.mem.indexOfAny(u8, token, ".eE") == null) return error.Malformed,
        error.InvalidCharacter => {},
    }
    return .{ .float = std.fmt.parseFloat(f64, token) catch return error.Malformed };
}

/// Decodes a basic string from `line[from..]` (past its opening quote)
/// into `out`; gives the index past the closing quote.
fn unescape(gpa: std.mem.Allocator, line: []const u8, from: usize, out: *std.ArrayList(u8)) ParseError!usize {
    var i = from;
    while (i < line.len) {
        const c = line[i];
        i += 1;
        switch (c) {
            '"' => return i,
            '\\' => {
                if (i == line.len) return error.Malformed;
                const e = line[i];
                i += 1;
                const simple: ?u8 = switch (e) {
                    '"' => '"',
                    '\\' => '\\',
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    'b' => 0x08,
                    'f' => 0x0c,
                    'e' => 0x1b,
                    else => null,
                };
                if (simple) |b| {
                    try out.append(gpa, b);
                } else {
                    const digits: usize = switch (e) {
                        'u' => 4,
                        'U' => 8,
                        else => return error.Malformed,
                    };
                    if (line.len - i < digits) return error.Malformed;
                    const cp = std.fmt.parseInt(u21, line[i..][0..digits], 16) catch return error.Malformed;
                    i += digits;
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch return error.Malformed;
                    try out.appendSlice(gpa, buf[0..n]);
                }
            },
            // TOML: control characters other than tab are escaped.
            0...0x08, 0x0a...0x1f, 0x7f => return error.Malformed,
            else => try out.append(gpa, c),
        }
        if (out.items.len > max_string_len) return error.TooLarge;
    }
    return error.Malformed; // no closing quote
}

fn writeString(w: *std.Io.Writer, str: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (str) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        0...0x08, 0x0b...0x0c, 0x0e...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// A float as TOML writes one: always with a `.`, `e`, `inf` or `nan`,
/// so it reads back as a float, not an integer.
fn writeFloat(w: *std.Io.Writer, f: f64) std.Io.Writer.Error!void {
    if (std.math.isNan(f)) return w.writeAll("nan");
    if (std.math.isInf(f)) return w.writeAll(if (f < 0) "-inf" else "inf");
    // Plain digits where they're short (`1.25`), else an exponent.
    var buf: [32]u8 = undefined;
    const plain = std.fmt.bufPrint(&buf, "{d}", .{f}) catch return w.print("{e}", .{f});
    try w.writeAll(plain);
    if (std.mem.indexOfAny(u8, plain, ".e") == null) try w.writeAll(".0");
}

const testing = std.testing;

fn emptyStore() !Settings {
    return init(testing.allocator, testing.io, "unused", "settings.toml");
}

fn parsed(text: []const u8) !Settings {
    var s = try emptyStore();
    errdefer s.deinit();
    try s.parse(text);
    return s;
}

fn written(s: *const Settings) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try s.write(&out.writer);
    return out.toOwnedSlice();
}

test "values read back as their types" {
    var s = try parsed(
        \\# a comment
        \\wrap = true
        \\
        \\  tab-width = 4   # trailing comment
        \\window.scale=1.25
        \\big = -9223372036854775808
        \\exp = 2e3
        \\font = "JetBrains Mono \"NL\"\t\u00e9\U0001F600"
        \\empty = ""
        \\
    );
    defer s.deinit();
    try testing.expectEqual(true, s.getBool("wrap").?);
    try testing.expectEqual(4, s.getInt("tab-width").?);
    try testing.expectEqual(1.25, s.getFloat("window.scale").?);
    try testing.expectEqual(std.math.minInt(i64), s.getInt("big").?);
    try testing.expectEqual(2000, s.getFloat("exp").?);
    try testing.expectEqualStrings("JetBrains Mono \"NL\"\té😀", s.getString("font").?);
    try testing.expectEqualStrings("", s.getString("empty").?);
    // Another type, or nothing: null.
    try testing.expectEqual(null, s.getInt("wrap"));
    try testing.expectEqual(null, s.getBool("missing"));
    // An integer is a number too.
    try testing.expectEqual(4.0, s.getFloat("tab-width").?);
}

test "set, write, parse: the same values come back" {
    var s = try emptyStore();
    defer s.deinit();
    try s.setBool("wrap", false);
    try s.setInt("width", -1200);
    try s.setFloat("scale", 2.0);
    try s.setFloat("ratio", 0.1);
    try s.setFloat("huge", -1e300);
    try s.setFloat("nan", std.math.nan(f64));
    try s.setFloat("ninf", -std.math.inf(f64));
    try s.setString("name", "a \"quoted\" \\ line\nnext\x01\x7f é");
    try s.setInt("width", 800); // replaced, keeps its place
    const text = try written(&s);
    defer testing.allocator.free(text);
    var back = try parsed(text);
    defer back.deinit();
    try testing.expectEqual(false, back.getBool("wrap").?);
    try testing.expectEqual(800, back.getInt("width").?);
    try testing.expectEqual(2.0, back.getFloat("scale").?);
    try testing.expectEqual(null, back.getInt("scale")); // still a float
    try testing.expectEqual(0.1, back.getFloat("ratio").?);
    try testing.expectEqual(-1e300, back.getFloat("huge").?);
    try testing.expect(std.math.isNan(back.getFloat("nan").?));
    try testing.expectEqual(-std.math.inf(f64), back.getFloat("ninf").?);
    try testing.expectEqualStrings("a \"quoted\" \\ line\nnext\x01\x7f é", back.getString("name").?);
    try testing.expect(std.mem.startsWith(u8, text, "wrap = false\nwidth = 800\nscale = 2.0\n"));
    s.remove("wrap");
    s.remove("missing");
    try testing.expectEqual(null, s.getBool("wrap"));
}

test "large floats read back as floats" {
    var s = try emptyStore();
    defer s.deinit();
    try s.setFloat("large", 1e20);
    try s.setFloat("edge", 9223372036854775808.0);
    const text = try written(&s);
    defer testing.allocator.free(text);
    var back = try parsed(text);
    defer back.deinit();
    try testing.expectEqual(1e20, back.getFloat("large").?);
    try testing.expectEqual(9223372036854775808.0, back.getFloat("edge").?);
}

test "keys that would not be valid TOML are refused" {
    var s = try emptyStore();
    defer s.deinit();
    for ([_][]const u8{ ".", "a.", ".a", "a..b" }) |key|
        try testing.expectError(error.InvalidKey, s.setInt(key, 1));
    try s.setInt("a", 1);
    try testing.expectError(error.InvalidKey, s.setInt("a.b", 1)); // a is a value, not a table
    try s.setInt("x.y", 1);
    try s.setInt("x.z", 1); // siblings in one table are fine
    try testing.expectError(error.InvalidKey, s.setInt("x", 1));
    try testing.expectError(error.InvalidKey, s.setInt("x.y.z", 1));
    try testing.expectEqual(3, s.entries.count());
    try s.setInt("x.y", 2); // replacing is fine
    try s.setInt("ab.c", 1); // "a" is not a prefix of "ab"
}

const long_key: [max_key_len + 1]u8 = @splat('k');
const long_string: [max_string_len + 1]u8 = @splat('s');

test "bad keys and strings are refused, the store unchanged" {
    var s = try emptyStore();
    defer s.deinit();
    try testing.expectError(error.InvalidKey, s.setInt("", 1));
    try testing.expectError(error.InvalidKey, s.setInt("a b", 1));
    try testing.expectError(error.InvalidKey, s.setInt("a=b", 1));
    try testing.expectError(error.InvalidKey, s.setInt(&long_key, 1));
    try testing.expectError(error.InvalidString, s.setString("k", "\xff"));
    try testing.expectError(error.InvalidString, s.setString("k", &long_string));
    try testing.expectEqual(0, s.entries.count());
    var key: [8]u8 = undefined;
    for (0..max_keys) |i| try s.setInt(try std.fmt.bufPrint(&key, "k{d}", .{i}), 1);
    try testing.expectError(error.TooMany, s.setInt("one-more", 1));
    try s.setInt("k0", 2); // replacing is fine at the limit
}

test "malformed files are errors" {
    for ([_][]const u8{
        "novalue",
        "= 1",
        "a = ",
        "a = yes",
        "a = 1 2",
        "a = 1\na = 2",
        "a b = 1",
        "a = \"open",
        "a = \"bad \\q escape\"",
        "a = \"\\uD800\"",
        "a = \"\\U00110000\"",
        "a = \"\\u12\"",
        "a = \"x\" y",
        "a = \"raw\x01control\"",
        "a = \"\xff\"",
        "a = 99999999999999999999",
        "a = [1, 2]",
        "[table]",
        ". = 1",
        "a..b = 1",
        "a = 1\na.b = 2",
        "a.b = 1\na = 2",
    }) |text| {
        var s = try emptyStore();
        defer s.deinit();
        testing.expectError(error.Malformed, s.parse(text)) catch |e| {
            std.debug.print("accepted: {s}\n", .{text});
            return e;
        };
    }
}

test "budgets: too many keys, a long key or string" {
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    for (0..max_keys + 1) |i| try many.print(testing.allocator, "k{d} = 1\n", .{i});
    var s = try emptyStore();
    defer s.deinit();
    try testing.expectError(error.TooLarge, s.parse(many.items));

    var s2 = try emptyStore();
    defer s2.deinit();
    try testing.expectError(error.TooLarge, s2.parse(&long_key ++ " = 1"));

    var s3 = try emptyStore();
    defer s3.deinit();
    try testing.expectError(error.TooLarge, s3.parse("k = \"" ++ &long_string ++ "\""));
}

const sample =
    \\# settings
    \\wrap = true
    \\tab = 4
    \\scale = 1.5e0
    \\font = "Mono \"x\" \\ \n \u00e9 \U0001F600"
    \\neg = -12
    \\
;

test "every prefix of a file parses or is an error" {
    for (0..sample.len + 1) |n| {
        var s = try emptyStore();
        defer s.deinit();
        s.parse(sample[0..n]) catch |e| switch (e) {
            error.Malformed, error.TooLarge => {},
            error.OutOfMemory => return e,
        };
    }
}

test "a flipped byte anywhere parses or is an error, never a crash" {
    var buf: [sample.len]u8 = undefined;
    for (0..sample.len) |i| for ([_]u8{ 0, '"', '\\', '=', '\n', '#', 'u', 0x80, 0xff, ' ', '.' }) |b| {
        @memcpy(&buf, sample);
        buf[i] = b;
        var s = try emptyStore();
        defer s.deinit();
        s.parse(&buf) catch |e| switch (e) {
            error.Malformed, error.TooLarge => continue,
            error.OutOfMemory => return e,
        };
        // What was read writes out and reads back the same.
        const text = try written(&s);
        defer testing.allocator.free(text);
        var back = try parsed(text);
        defer back.deinit();
        try testing.expectEqual(s.entries.count(), back.entries.count());
    };
}

test "random bytes parse or are an error" {
    var prng: std.Random.DefaultPrng = .init(0x5e771265);
    const random = prng.random();
    var buf: [128]u8 = undefined;
    for (0..2000) |_| {
        const n = random.uintAtMost(usize, buf.len);
        // Mostly the format's own characters, so lines get far.
        for (buf[0..n]) |*c| c.* = if (random.boolean()) "ab=\" \\\n#.1eu-"[random.uintLessThan(usize, 14)] else random.int(u8);
        var s = try emptyStore();
        defer s.deinit();
        s.parse(buf[0..n]) catch |e| switch (e) {
            error.Malformed, error.TooLarge => {},
            error.OutOfMemory => return e,
        };
    }
}

test "no file is an empty store; save then load round trips, private" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/config/org.example.App", .{tmp.sub_path});

    var s = try load(testing.allocator, testing.io, dir, "settings.toml");
    defer s.deinit();
    try testing.expectEqual(0, s.entries.count());
    try testing.expectEqual(true, s.getBool("wrap") orelse true); // the default
    try s.setBool("wrap", false);
    try s.setString("theme", "light");
    try s.save();
    try s.setInt("width", 640);
    try s.save(); // over the first

    var back = try load(testing.allocator, testing.io, dir, "settings.toml");
    defer back.deinit();
    try testing.expectEqual(false, back.getBool("wrap").?);
    try testing.expectEqualStrings("light", back.getString("theme").?);
    try testing.expectEqual(640, back.getInt("width").?);

    var d = try std.Io.Dir.cwd().openDir(testing.io, dir, .{ .iterate = true });
    defer d.close(testing.io);
    // Only the file: no temporary left behind.
    var it = d.iterate();
    var files: usize = 0;
    while (try it.next(testing.io)) |entry| : (files += 1)
        try testing.expectEqualStrings("settings.toml", entry.name);
    try testing.expectEqual(1, files);
    if (@hasDecl(std.Io.File.Permissions, "toMode")) {
        const st = try d.statFile(testing.io, "settings.toml", .{});
        try testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    }
}

test "a corrupt file is an error the app falls back from" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "settings.toml", .data = "wrap = maybe\n" });
    var buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try testing.expectError(error.Malformed, load(testing.allocator, testing.io, dir, "settings.toml"));
    var s = load(testing.allocator, testing.io, dir, "settings.toml") catch
        try init(testing.allocator, testing.io, dir, "settings.toml");
    defer s.deinit();
    try testing.expectEqual(true, s.getBool("wrap") orelse true);
    for ([_][]const u8{ "", ".", "..", "a/b" }) |bad|
        try testing.expectError(error.InvalidName, load(testing.allocator, testing.io, dir, bad));
}
