// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! swala's settings (#263): `config.json` in `$XDG_CONFIG_HOME/swala/`
//! (else `~/.config/swala/`), lenient JSON (`jsonc.zig`: comments and
//! trailing commas). Everything is optional:
//!
//! ```json
//! {
//!   "font": "JetBrains Mono, monospace", // as $SWALA_FONT
//!   "theme": "light",                   // dark, light, or a theme file
//!   "tab_width": 4,                      // 1 to 16
//!   "line_numbers": true,
//!   "languages": { "markdown": { "tab_width": 2 } },
//!   "file_types": { ".jsonl": "json", "Zonfile": "zig" },
//! }
//! ```
//!
//! The file is untrusted input: a syntax error is reported by line and
//! column and the defaults are used; a wrong value is reported by its
//! place (`languages.markdown.tab_width`) and its default kept.
//! `tab_width` and `line_numbers` are `Options`, which can also change
//! while swala runs: the file is watched and reloaded, and the view's
//! `set_option` command sets one.

const std = @import("std");
const Io = std.Io;
const jsonc = @import("jsonc.zig");
const languages = @import("syntax/languages.zig");

const log = std.log.scoped(.swala);

/// What `set_option` changes while swala runs.
pub const Options = struct {
    /// Columns between tab stops, 1 to 16.
    tab_width: u8 = 4,
    /// Line numbers in a gutter left of the text.
    line_numbers: bool = true,

    pub const SetError = error{ UnknownOption, BadValue };

    /// Sets option `name` to `value`.
    pub fn set(o: *Options, name: []const u8, value: std.json.Value) SetError!void {
        if (std.mem.eql(u8, name, "tab_width")) {
            o.tab_width = tabWidth(value) orelse return error.BadValue;
        } else if (std.mem.eql(u8, name, "line_numbers")) {
            if (value != .bool) return error.BadValue;
            o.line_numbers = value.bool;
        } else return error.UnknownOption;
    }

    /// `value` as a tab width, if it is one.
    fn tabWidth(value: std.json.Value) ?u8 {
        if (value != .integer or value.integer < 1 or value.integer > max_tab_width) return null;
        return @intCast(value.integer);
    }

    pub const max_tab_width = 16;
};

/// One language's own settings.
pub const Language = struct { name: []const u8, tab_width: ?u8 = null };

/// Files named `pattern` (an extension with its dot, else a whole file
/// name; `.eslintrc` is both) are in `language`.
pub const FileType = struct { pattern: []const u8, language: []const u8 };

pub const Config = struct {
    /// Holds the strings; null for the defaults.
    arena: ?std.heap.ArenaAllocator = null,
    /// Fonts, as `$SWALA_FONT` (which wins over it).
    font: []const u8 = "monospace",
    /// dark, light, or a theme file's name.
    theme: []const u8 = "dark",
    options: Options = .{},
    languages: []const Language = &.{},
    file_types: []const FileType = &.{},
    /// False when the file was there but couldn't be read as settings
    /// (not JSON, not an object, unreadable): a reload keeps what's in use.
    usable: bool = true,

    pub fn deinit(c: *Config) void {
        if (c.arena) |*a| a.deinit();
        c.* = .{};
    }

    /// `text`, read from `file` (for messages); problems are logged and
    /// the defaults kept for what they touch.
    pub fn parse(gpa: std.mem.Allocator, text: []const u8, file: []const u8) error{OutOfMemory}!Config {
        var c: Config = .{ .arena = .init(gpa) };
        errdefer c.deinit();
        const a = c.arena.?.allocator();
        var place: jsonc.Place = undefined;
        const root = jsonc.parse(a, text, &place) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => {
                log.warn("{s}:{d}:{d}: not JSON; using the defaults", .{ file, place.line, place.column });
                c.usable = false;
                return c;
            },
        };
        if (root != .object) {
            log.warn("{s}: not a JSON object; using the defaults", .{file});
            c.usable = false;
            return c;
        }
        var it = root.object.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            const v = e.value_ptr.*;
            if (std.mem.eql(u8, key, "font") or std.mem.eql(u8, key, "theme")) {
                if (v != .string) {
                    log.warn("{s}: {s}: not a string; left out", .{ file, key });
                    continue;
                }
                if (key[0] == 'f') c.font = v.string else c.theme = v.string;
            } else if (std.mem.eql(u8, key, "tab_width") or std.mem.eql(u8, key, "line_numbers")) {
                c.options.set(key, v) catch log.warn("{s}: {s}: {s}; left out", .{ file, key, if (key[0] == 't') "not a whole number from 1 to 16" else "not true or false" });
            } else if (std.mem.eql(u8, key, "languages")) {
                c.languages = try parseLanguages(a, v, file);
            } else if (std.mem.eql(u8, key, "file_types")) {
                c.file_types = try parseFileTypes(a, v, file);
            } else log.warn("{s}: {s}: not a setting; left out", .{ file, key });
        }
        return c;
    }

    fn parseLanguages(a: std.mem.Allocator, v: std.json.Value, file: []const u8) error{OutOfMemory}![]const Language {
        if (v != .object) {
            log.warn("{s}: languages: not an object; left out", .{file});
            return &.{};
        }
        var out: std.ArrayList(Language) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| {
            const name = e.key_ptr.*;
            const lang = languages.byName(name) orelse {
                log.warn("{s}: languages.{s}: not a language swala knows; left out", .{ file, name });
                continue;
            };
            if (e.value_ptr.* != .object) {
                log.warn("{s}: languages.{s}: not an object; left out", .{ file, name });
                continue;
            }
            var l: Language = .{ .name = lang.names[0] };
            var fit = e.value_ptr.object.iterator();
            while (fit.next()) |f| {
                if (std.mem.eql(u8, f.key_ptr.*, "tab_width")) {
                    l.tab_width = Options.tabWidth(f.value_ptr.*) orelse blk: {
                        log.warn("{s}: languages.{s}.tab_width: not a whole number from 1 to 16; left out", .{ file, name });
                        break :blk null;
                    };
                } else log.warn("{s}: languages.{s}.{s}: not a setting; left out", .{ file, name, f.key_ptr.* });
            }
            try out.append(a, l);
        }
        return out.items;
    }

    fn parseFileTypes(a: std.mem.Allocator, v: std.json.Value, file: []const u8) error{OutOfMemory}![]const FileType {
        if (v != .object) {
            log.warn("{s}: file_types: not an object; left out", .{file});
            return &.{};
        }
        var out: std.ArrayList(FileType) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| {
            const pattern = e.key_ptr.*;
            const lang = if (e.value_ptr.* == .string) languages.byName(e.value_ptr.string) else null;
            if (lang == null or pattern.len == 0) {
                log.warn("{s}: file_types.{s}: not the name of a language swala knows; left out", .{ file, pattern });
                continue;
            }
            try out.append(a, .{ .pattern = pattern, .language = lang.?.names[0] });
        }
        return out.items;
    }

    /// `config.json` in `dir`; the defaults when there's none (or no
    /// `dir`), or when it can't be read (logged).
    pub fn load(gpa: std.mem.Allocator, io: Io, dir: ?Io.Dir) error{OutOfMemory}!Config {
        const d = dir orelse return .{};
        const text = d.readFileAlloc(io, file_name, gpa, .limited(max_size)) catch |e| switch (e) {
            error.FileNotFound => return .{},
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => {
                log.warn("{s}: over {d} bytes; using the defaults", .{ file_name, max_size });
                return .{ .usable = false };
            },
            else => {
                log.warn("{s}: {t}; using the defaults", .{ file_name, e });
                return .{ .usable = false };
            },
        };
        defer gpa.free(text);
        return parse(gpa, text, file_name);
    }

    const max_size = 1 << 20;

    /// The tab width for files in `language` (null: none known).
    pub fn tabWidthFor(c: *const Config, language: ?[]const u8) u8 {
        const lang = languages.byName(language orelse return c.options.tab_width) orelse return c.options.tab_width;
        for (c.languages) |l| if (std.mem.eql(u8, l.name, lang.names[0])) return l.tab_width orelse c.options.tab_width;
        return c.options.tab_width;
    }

    /// The language `file_types` gives a file at `path`, if any.
    pub fn languageFor(c: *const Config, path: []const u8) ?*const languages.Language {
        const base = std.fs.path.basename(path);
        for (c.file_types) |t| {
            const hit = if (t.pattern[0] == '.')
                std.ascii.endsWithIgnoreCase(base, t.pattern)
            else
                std.mem.eql(u8, base, t.pattern);
            if (hit) return languages.byName(t.language);
        }
        return null;
    }
};

/// The file's name in the config directory.
pub const file_name = "config.json";

/// swala's config directory: `$XDG_CONFIG_HOME/swala`, else
/// `$HOME/.config/swala`; null without either. Spec:
/// https://specifications.freedesktop.org/basedir-spec/latest/
pub fn configDir(buf: []u8, xdg_config_home: ?[]const u8, home: ?[]const u8) ?[]const u8 {
    if (xdg_config_home) |x| if (std.fs.path.isAbsolute(x))
        return std.fmt.bufPrint(buf, "{s}/swala", .{x}) catch null;
    const h = home orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.config/swala", .{h}) catch null;
}

const testing = std.testing;

test "no file, or an empty one: the defaults" {
    var c = try Config.parse(testing.allocator, "{}", "config.json");
    defer c.deinit();
    try testing.expectEqualStrings("monospace", c.font);
    try testing.expectEqualStrings("dark", c.theme);
    try testing.expectEqual(Options{}, c.options);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var none = try Config.load(testing.allocator, testing.io, tmp.dir);
    defer none.deinit();
    try testing.expectEqual(Options{}, none.options);
}

test "every setting, with comments and trailing commas" {
    const text =
        \\{
        \\  "font": "JetBrains Mono, monospace", // as $SWALA_FONT
        \\  "theme": "light",
        \\  "tab_width": 8,
        \\  "line_numbers": false,
        \\  "languages": { "markdown": { "tab_width": 2 }, },
        \\  /* where files go */
        \\  "file_types": { ".jsonl": "json", "Zonfile": "zig" },
        \\}
    ;
    var c = try Config.parse(testing.allocator, text, "config.json");
    defer c.deinit();
    try testing.expectEqualStrings("JetBrains Mono, monospace", c.font);
    try testing.expectEqualStrings("light", c.theme);
    try testing.expectEqual(Options{ .tab_width = 8, .line_numbers = false }, c.options);
    try testing.expectEqual(2, c.tabWidthFor("markdown"));
    try testing.expectEqual(2, c.tabWidthFor("md")); // its other name
    try testing.expectEqual(8, c.tabWidthFor("zig"));
    try testing.expectEqual(8, c.tabWidthFor(null));
    try testing.expectEqual(&languages.json, c.languageFor("/logs/today.jsonl").?);
    try testing.expectEqual(&languages.json, c.languageFor("TODAY.JSONL").?);
    try testing.expectEqual(&languages.zig, c.languageFor("/x/Zonfile").?);
    try testing.expectEqual(null, c.languageFor("/x/Zonfile.txt"));
}

test "wrong values keep their defaults; a syntax error keeps them all" {
    const text =
        \\{
        \\  "tab_width": 0,
        \\  "line_numbers": "yes",
        \\  "theme": 3,
        \\  "languages": { "markdown": { "tab_width": 99 }, "klingon": {} },
        \\  "file_types": { ".x": "klingon", ".y": 1 },
        \\  "unknown": true
        \\}
    ;
    var c = try Config.parse(testing.allocator, text, "config.json");
    defer c.deinit();
    try testing.expectEqual(Options{}, c.options);
    try testing.expectEqualStrings("dark", c.theme);
    try testing.expectEqual(4, c.tabWidthFor("markdown"));
    try testing.expectEqual(null, c.languageFor("a.x"));
    try testing.expectEqual(null, c.languageFor("a.y"));
    // Not JSON at all, or not an object: the defaults.
    for ([_][]const u8{ "{ \"tab_width\": 2 \"theme\": \"light\" }", "[1, 2]", "", "\"x\"" }) |bad| {
        var d = try Config.parse(testing.allocator, bad, "config.json");
        defer d.deinit();
        try testing.expectEqual(Options{}, d.options);
        try testing.expectEqualStrings("dark", d.theme);
    }
}

test "set_option changes an option while swala runs; bad ones are refused" {
    var o: Options = .{};
    try o.set("tab_width", .{ .integer = 2 });
    try o.set("line_numbers", .{ .bool = false });
    try testing.expectEqual(Options{ .tab_width = 2, .line_numbers = false }, o);
    try testing.expectError(error.BadValue, o.set("tab_width", .{ .integer = 17 }));
    try testing.expectError(error.BadValue, o.set("tab_width", .{ .bool = true }));
    try testing.expectError(error.BadValue, o.set("line_numbers", .{ .integer = 1 }));
    try testing.expectError(error.UnknownOption, o.set("theme", .{ .string = "light" }));
    try testing.expectEqual(Options{ .tab_width = 2, .line_numbers = false }, o);
}

test "load reads config.json from the config directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = "{ \"tab_width\": 3 }" });
    var c = try Config.load(testing.allocator, testing.io, tmp.dir);
    defer c.deinit();
    try testing.expectEqual(3, c.options.tab_width);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("/c/swala", configDir(&buf, "/c", "/home/u").?);
    try testing.expectEqualStrings("/home/u/.config/swala", configDir(&buf, null, "/home/u").?);
    try testing.expectEqual(null, configDir(&buf, null, null));
}

test "a file that can't be read as settings says so, so a reload keeps what's in use" {
    var bad = try Config.parse(testing.allocator, "{ \"tab_width\": 2,, }", "config.json");
    defer bad.deinit();
    try testing.expect(!bad.usable);
    var good = try Config.parse(testing.allocator, "{ \"tab_width\": 2, \"oops\": 1 }", "config.json");
    defer good.deinit();
    try testing.expect(good.usable); // a wrong key isn't the whole file
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var none = try Config.load(testing.allocator, testing.io, tmp.dir);
    defer none.deinit();
    try testing.expect(none.usable); // no file: the defaults, on purpose
}

test "file types: a dotfile pattern also matches the file of that name; duplicate keys: the last wins" {
    var c = try Config.parse(testing.allocator, "{ \"file_types\": { \".eslintrc\": \"json\" }, \"tab_width\": 2, \"tab_width\": 6 }", "config.json");
    defer c.deinit();
    try testing.expectEqual(&languages.json, c.languageFor("/p/.eslintrc").?);
    try testing.expectEqual(&languages.json, c.languageFor("/p/x.eslintrc").?);
    try testing.expectEqual(6, c.options.tab_width);
}
