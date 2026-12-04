// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! swala's theme: zui's `Theme` (the window's colors and a style per kind
//! of code token, `zui.Theme.Syntax`) plus styles for capture names a
//! theme file names (`keyword.control.import`), and the way a
//! highlighter's capture names find their style.
//!
//! A capture name is dotted, most general first. Its style is that of
//! the longest prefix the theme knows, whole components only:
//! `keyword.control.import` takes `keyword.control` if the theme styles
//! it, else `keyword`. The theme knows its file's names, the
//! `zui.Theme.Syntax` names, and aliases for the names grammars' queries
//! use (`boolean` is a constant, `text.title` a heading); on a tie the
//! file's name wins. A name it doesn't know at all (`spell`) paints
//! nothing. Highlighters resolve each capture once (`resolve`), so
//! drawing is a table lookup (`style`).
//!
//! Theme files are JSON, in `$XDG_CONFIG_HOME/swala/themes/<name>.json`
//! (`~/.config` without it), picked with `"theme": "<name>"` in
//! config.json (`config.zig`):
//!
//! ```json
//! {
//!   "inherits": "dark",
//!   "palette": { "pink": "#f5c2e7" },
//!   "ui": { "background": "#11111b", "accent": "pink" },
//!   "syntax": {
//!     "keyword": "pink",
//!     "comment": { "italic": false },
//!     "keyword.control.import": { "color": "#cba6f7", "bold": true }
//!   }
//! }
//! ```
//!
//! - `inherits`: `dark`, `light` (the presets) or another theme file's
//!   name; `dark` when left out.
//! - `palette`: names for colors, used anywhere a color goes.
//! - `ui`: the window's colors, by `zui.Theme.Colors` field.
//! - `syntax`: a color, or `color`, `bold`, `italic`; what's left out
//!   comes from the name's nearest parent in this theme, the file's own
//!   settings included (`keyword.control.import` from `keyword.control`
//!   if the file sets it, else from `keyword`). At most `max_rules`
//!   names.
//!
//! Colors are `#rrggbb` or `#rrggbbaa`. Files are read defensively: a
//! key swala doesn't know, a bad color or a value of the wrong kind is
//! logged with its place (`syntax.string`) and left out, the rest of the
//! file applies; a file that isn't JSON, too big, or inheriting in a
//! circle is an error.
//!
//! Prefix matching as Helix and Neovim do it:
//! https://docs.helix-editor.com/themes.html#scopes

const std = @import("std");
const zui = @import("zui");

const log = std.log.scoped(.swala);

const TokenStyle = zui.Theme.TokenStyle;
const Role = zui.Theme.Syntax;

/// What a capture is drawn as: an index into the theme's styles.
/// `plain` is the text color, over whatever was beneath.
pub const Style = u16;
pub const plain: Style = 0;

/// The styles of the roles come first, after `plain`.
const roles = std.enums.values(Role);

/// Capture names grammars' queries use that aren't a role's name, and
/// the role they're drawn as. Both of nvim-treesitter's schemes: the
/// older `text.*` (Markdown's queries) and the `markup.*` replacing it.
const aliases = [_]struct { []const u8, Role }{
    .{ "boolean", .constant },
    .{ "character", .string },
    .{ "constant.macro", .macro },
    .{ "constructor", .type },
    .{ "function.macro", .macro },
    .{ "markup.heading", .heading },
    .{ "markup.italic", .emphasis },
    .{ "markup.link", .link },
    .{ "markup.raw", .literal },
    .{ "markup.strong", .strong },
    .{ "module", .namespace },
    .{ "string.escape", .escape },
    .{ "string.special.key", .property },
    .{ "text.emphasis", .emphasis },
    .{ "text.literal", .literal },
    .{ "text.reference", .link },
    .{ "text.strong", .strong },
    .{ "text.title", .heading },
    .{ "text.uri", .link },
    .{ "variable.member", .property },
};

/// A capture name a theme file styles, beyond the roles.
pub const Rule = struct { name: []const u8, style: TokenStyle };

pub const Theme = struct {
    /// The window's colors and the roles' styles.
    ui: zui.Theme,
    /// From the theme file, in its order.
    rules: []const Rule = &.{},
    /// Owns `rules` and their names, for a loaded theme.
    arena: ?*std.heap.ArenaAllocator = null,

    pub const dark: Theme = .{ .ui = .dark };
    pub const light: Theme = .{ .ui = .light };

    pub fn deinit(t: *Theme) void {
        if (t.arena) |a| {
            const gpa = a.child_allocator;
            a.deinit();
            gpa.destroy(a);
        }
        t.* = undefined;
    }

    /// The style of capture `name`: its longest known prefix; null
    /// when the theme knows none of it (`spell`, `_hidden`).
    pub fn resolve(t: *const Theme, name: []const u8) ?Style {
        var best: ?Style = null;
        var best_len: usize = 0;
        const Find = struct {
            fn check(n: []const u8, prefix: []const u8, s: Style, wins_tie: bool, b: *?Style, len: *usize) void {
                if (!std.mem.startsWith(u8, n, prefix)) return;
                if (n.len > prefix.len and n[prefix.len] != '.') return;
                const longer = prefix.len > len.* or b.* == null;
                if (!longer and !(prefix.len == len.* and wins_tie)) return;
                b.* = s;
                len.* = prefix.len;
            }
        };
        Find.check(name, "none", plain, false, &best, &best_len);
        for (roles, 0..) |r, i| Find.check(name, @tagName(r), roleStyle(i), false, &best, &best_len);
        for (aliases) |a| Find.check(name, a[0], roleStyle(@backingInt(a[1])), false, &best, &best_len);
        // Last: the file's names, which win ties.
        for (t.rules, 0..) |r, i| Find.check(name, r.name, @intCast(1 + roles.len + i), true, &best, &best_len);
        return best;
    }

    fn roleStyle(i: usize) Style {
        return @intCast(1 + i);
    }

    /// How `s` is drawn; null for `plain`.
    pub fn style(t: *const Theme, s: Style) ?TokenStyle {
        if (s == plain) return null;
        if (s <= roles.len) return t.ui.syntax.get(roles[s - 1]);
        return t.rules[s - 1 - roles.len].style;
    }

    /// The name `s` was found by: a role's, a rule's, or "none".
    pub fn nameOf(t: *const Theme, s: Style) []const u8 {
        if (s == plain) return "none";
        if (s <= roles.len) return @tagName(roles[s - 1]);
        return t.rules[s - 1 - roles.len].name;
    }

    pub const LoadError = error{ OutOfMemory, BadTheme, TooBig } || std.Io.Dir.ReadFileAllocError;

    /// Theme `name`: a preset (`dark`, `light`) or `<name>.json` in
    /// `dir`, and the files it inherits from.
    pub fn load(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) LoadError!Theme {
        if (preset(name)) |p| return p;
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        var chain: std.ArrayList([]const u8) = .empty;
        var t = try loadFile(arena.allocator(), io, dir, name, &chain);
        t.arena = arena;
        return t;
    }
};

/// Where theme files are: `$XDG_CONFIG_HOME/swala/themes`, else
/// `$HOME/.config/swala/themes`; null without either. Spec:
/// https://specifications.freedesktop.org/basedir-spec/latest/
pub fn themesDir(buf: []u8, xdg_config_home: ?[]const u8, home: ?[]const u8) ?[]const u8 {
    if (xdg_config_home) |x| if (std.fs.path.isAbsolute(x))
        return std.fmt.bufPrint(buf, "{s}/swala/themes", .{x}) catch null;
    const h = home orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.config/swala/themes", .{h}) catch null;
}

/// The theme named `name` (config.json's `theme`): a preset or a file in `dir`;
/// dark, with a warning, when it can't be used.
pub fn pick(gpa: std.mem.Allocator, io: std.Io, dir: ?std.Io.Dir, name: []const u8) Theme {
    if (preset(name)) |p| return p;
    const d = dir orelse {
        log.warn("theme {s}: no config directory to find it in; using dark", .{name});
        return .dark;
    };
    return Theme.load(gpa, io, d, name) catch |e| {
        log.warn("theme {s}: {t}; using dark", .{ name, e });
        return .dark;
    };
}

/// Capture names a theme (with what it inherits) styles, at most: far
/// more than any needs, and few enough that loading stays quick.
pub const max_rules = 1024;

/// Files a theme may inherit through, at most.
const max_depth = 16;
/// The biggest theme file read.
const max_size = 1 << 20;

fn preset(name: []const u8) ?Theme {
    if (std.mem.eql(u8, name, "dark")) return .dark;
    if (std.mem.eql(u8, name, "light")) return .light;
    return null;
}

/// `<name>.json` in `dir` over what it inherits, in `a`; `chain` holds
/// the files being read, to catch a circle.
fn loadFile(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, chain: *std.ArrayList([]const u8)) Theme.LoadError!Theme {
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\") != null or std.mem.startsWith(u8, name, ".")) {
        log.warn("theme \"{s}\": not a theme name", .{name});
        return error.BadTheme;
    }
    for (chain.items) |n| if (std.mem.eql(u8, n, name)) {
        log.warn("theme {s}: inherits from itself", .{name});
        return error.BadTheme;
    };
    if (chain.items.len >= max_depth) {
        log.warn("theme {s}: inherits through more than {d} files", .{ name, max_depth });
        return error.BadTheme;
    }
    try chain.append(a, name);
    defer _ = chain.pop();

    const file = try std.fmt.allocPrint(a, "{s}.json", .{name});
    const text = dir.readFileAlloc(io, file, a, .limited(max_size)) catch |e| switch (e) {
        error.StreamTooLong => {
            log.warn("theme {s}: over {d} bytes", .{ file, max_size });
            return error.TooBig;
        },
        else => |other| return other,
    };
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |e| {
        log.warn("theme {s}: not JSON: {t}", .{ file, e });
        return error.BadTheme;
    };
    if (root != .object) {
        log.warn("theme {s}: not a JSON object", .{file});
        return error.BadTheme;
    }
    const obj = root.object;

    var t: Theme = .dark;
    if (obj.get("inherits")) |v| switch (v) {
        .string => |base| t = preset(base) orelse try loadFile(a, io, dir, base, chain),
        else => log.warn("theme {s}: inherits: not a name; inheriting dark", .{file}),
    };
    var rules: std.ArrayList(Rule) = .empty;
    try rules.appendSlice(a, t.rules);

    var palette: std.StringHashMapUnmanaged(zui.Color) = .empty;
    const place: Place = .{ .file = file };
    var it = obj.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "inherits")) continue;
        if (std.mem.eql(u8, key, "palette")) {
            const p = place.at("palette");
            const entries = p.object(v) orelse continue;
            var pit = entries.iterator();
            while (pit.next()) |e| {
                const c = p.at(e.key_ptr.*).hexColor(e.value_ptr.*) orelse continue;
                try palette.put(a, e.key_ptr.*, c);
            }
        } else if (!std.mem.eql(u8, key, "ui") and !std.mem.eql(u8, key, "syntax")) {
            log.warn("theme {s}: {s}: not a theme key; left out", .{ file, key });
        }
    }
    if (obj.get("ui")) |v| ui: {
        const p = place.at("ui");
        const entries = p.object(v) orelse break :ui;
        var uit = entries.iterator();
        next: while (uit.next()) |e| {
            const field = e.key_ptr.*;
            inline for (comptime std.meta.fieldNames(zui.Theme.Colors)) |f_name| if (std.mem.eql(u8, field, f_name)) {
                if (p.at(field).color(e.value_ptr.*, &palette)) |c| @field(t.ui.colors, f_name) = c;
                continue :next;
            };
            log.warn("theme {s}: ui.{s}: not a window color; left out", .{ file, field });
        }
    }
    if (obj.get("syntax")) |v| syntax: {
        const p = place.at("syntax");
        const entries = p.object(v) orelse break :syntax;
        // Roles first: names the file adds start from what their prefix
        // is in this theme.
        var sit = entries.iterator();
        while (sit.next()) |e| if (std.meta.stringToEnum(Role, e.key_ptr.*)) |role| {
            if (p.at(e.key_ptr.*).tokenStyle(e.value_ptr.*, t.ui.syntax.get(role), &palette)) |st| t.ui.syntax.set(role, st);
        };
        // Then the other names, parents before children whatever the
        // file's order: `keyword.control.import` starts from what
        // `keyword.control` is in this theme, the file's own included.
        var names: std.ArrayList([]const u8) = .empty;
        for (entries.keys()) |k| if (std.meta.stringToEnum(Role, k) == null) try names.append(a, k);
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.count(u8, x, ".") < std.mem.count(u8, y, ".");
            }
        }.less);
        var index: std.StringHashMapUnmanaged(usize) = .empty;
        for (rules.items, 0..) |r, i| try index.put(a, r.name, i);
        var capped = false;
        for (names.items) |rule| {
            const own = index.get(rule);
            t.rules = rules.items;
            const plain_style: TokenStyle = .{ .color = t.ui.colors.text };
            const base: TokenStyle = if (own) |i| rules.items[i].style else if (t.resolve(rule)) |st| t.style(st) orelse plain_style else plain_style;
            const st = p.at(rule).tokenStyle(entries.get(rule).?, base, &palette) orelse continue;
            if (own) |i| {
                rules.items[i].style = st;
            } else if (rules.items.len >= max_rules) {
                if (!capped) log.warn("theme {s}: syntax: over {d} names; the rest left out", .{ file, max_rules });
                capped = true;
            } else {
                try index.put(a, rule, rules.items.len);
                try rules.append(a, .{ .name = rule, .style = st });
            }
        }
    }
    t.rules = rules.items;
    t.arena = null;
    return t;
}

/// Where a value is in a theme file, for messages: `syntax.string`.
const Place = struct {
    file: []const u8,
    parent: []const u8 = "",
    key: []const u8 = "",

    /// Two levels are all a theme file has: `syntax`, `syntax.string`.
    fn at(p: Place, key: []const u8) Place {
        if (p.parent.len == 0) return .{ .file = p.file, .parent = key };
        return .{ .file = p.file, .parent = p.parent, .key = key };
    }

    fn warn(p: Place, comptime what: []const u8, args: anytype) void {
        if (p.key.len == 0) {
            log.warn("theme {s}: {s}: " ++ what ++ "; left out", .{ p.file, p.parent } ++ args);
        } else log.warn("theme {s}: {s}.{s}: " ++ what ++ "; left out", .{ p.file, p.parent, p.key } ++ args);
    }

    fn object(p: Place, v: std.json.Value) ?std.json.ObjectMap {
        if (v == .object) return v.object;
        p.warn("not an object", .{});
        return null;
    }

    /// `#rrggbb` or `#rrggbbaa`.
    fn hexColor(p: Place, v: std.json.Value) ?zui.Color {
        if (v == .string) if (parseHex(v.string)) |c| return c;
        p.warn("not a color (#rrggbb or #rrggbbaa)", .{});
        return null;
    }

    /// A hex color or a palette name.
    fn color(p: Place, v: std.json.Value, palette: *const std.StringHashMapUnmanaged(zui.Color)) ?zui.Color {
        if (v == .string) {
            if (parseHex(v.string)) |c| return c;
            if (palette.get(v.string)) |c| return c;
        }
        p.warn("not a color (#rrggbb, #rrggbbaa or a palette name)", .{});
        return null;
    }

    /// A color, or `color`/`bold`/`italic`, over `base`; null when none
    /// of it could be used.
    fn tokenStyle(p: Place, v: std.json.Value, base: TokenStyle, palette: *const std.StringHashMapUnmanaged(zui.Color)) ?TokenStyle {
        var st = base;
        var used = false;
        switch (v) {
            .string => if (p.color(v, palette)) |c| {
                st.color = c;
                used = true;
            },
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |e| {
                    const k = e.key_ptr.*;
                    const val = e.value_ptr.*;
                    if (std.mem.eql(u8, k, "color")) {
                        if (p.color(val, palette)) |c| {
                            st.color = c;
                            used = true;
                        }
                    } else if (std.mem.eql(u8, k, "bold") or std.mem.eql(u8, k, "italic")) {
                        if (val != .bool) {
                            p.warn("{s}: not true or false", .{k});
                            continue;
                        }
                        if (k[0] == 'b') st.bold = val.bool else st.italic = val.bool;
                        used = true;
                    } else p.warn("{s}: not color, bold or italic", .{k});
                }
            },
            else => p.warn("not a color or an object", .{}),
        }
        return if (used) st else null;
    }
};

fn parseHex(s: []const u8) ?zui.Color {
    if (s.len != 7 and s.len != 9 or s[0] != '#') return null;
    for (s[1..]) |ch| if (!std.ascii.isHex(ch)) return null;
    const n = std.fmt.parseInt(u32, s[1..], 16) catch return null;
    return if (s.len == 7) .hex(@intCast(n)) else .hexa(n);
}

const testing = std.testing;

fn roleOf(t: *const Theme, name: []const u8) ?[]const u8 {
    return t.nameOf(t.resolve(name) orelse return null);
}

test "capture names find the role of their longest known prefix, whole components only" {
    const t = &Theme.dark;
    try testing.expectEqualStrings("keyword", roleOf(t, "keyword").?);
    try testing.expectEqualStrings("keyword", roleOf(t, "keyword.control.import").?);
    try testing.expectEqualStrings("constant", roleOf(t, "boolean").?);
    try testing.expectEqualStrings("property", roleOf(t, "string.special.key").?);
    try testing.expectEqualStrings("string", roleOf(t, "string.special.url").?);
    try testing.expectEqualStrings("heading", roleOf(t, "text.title").?);
    try testing.expectEqualStrings("heading", roleOf(t, "markup.heading.1").?);
    try testing.expectEqualStrings("literal", roleOf(t, "markup.raw.block").?);
    try testing.expectEqualStrings("macro", roleOf(t, "function.macro").?);
    try testing.expectEqualStrings("function", roleOf(t, "function.call").?);
    try testing.expectEqual(plain, t.resolve("none").?);
    try testing.expectEqual(null, t.resolve("spell"));
    try testing.expectEqual(null, t.resolve("_hidden"));
    try testing.expectEqual(null, t.resolve("keywords"));
    // Drawn in the role's style.
    try testing.expectEqual(t.ui.syntax.get(.constant), t.style(t.resolve("boolean").?).?);
    try testing.expectEqual(null, t.style(plain));
}

test "a theme's own names: the longest prefix wins, and on a tie over the aliases" {
    const red: TokenStyle = .{ .color = .hex(0xff0000) };
    const blue: TokenStyle = .{ .color = .hex(0x0000ff), .bold = true };
    const t: Theme = .{ .ui = .dark, .rules = &.{
        .{ .name = "keyword.control", .style = red },
        .{ .name = "string.special.key", .style = blue },
    } };
    try testing.expectEqualStrings("keyword.control", roleOf(&t, "keyword.control.import").?);
    try testing.expectEqual(red, t.style(t.resolve("keyword.control.import").?).?);
    try testing.expectEqualStrings("keyword", roleOf(&t, "keyword.function").?);
    try testing.expectEqual(blue, t.style(t.resolve("string.special.key").?).?);
}

fn writeFiles(dir: std.Io.Dir, files: []const [2][]const u8) !void {
    for (files) |f| try dir.writeFile(testing.io, .{ .sub_path = f[0], .data = f[1] });
}

test "a theme file: inherits a preset, names colors, sets the window's and the code's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{.{
        "mine.json",
        \\{
        \\  "inherits": "light",
        \\  "palette": { "red": "#ff0000" },
        \\  "ui": { "background": "#101010", "accent": "red" },
        \\  "syntax": {
        \\    "keyword": "red",
        \\    "comment": { "italic": false },
        \\    "keyword.control": { "bold": true },
        \\    "string.special.url": { "color": "#00ff0080", "italic": true }
        \\  }
        \\}
    }});
    var t = try Theme.load(testing.allocator, testing.io, tmp.dir, "mine");
    defer t.deinit();
    try testing.expectEqual(.light, t.ui.scheme);
    try testing.expectEqual(zui.Color.hex(0x101010), t.ui.colors.background);
    try testing.expectEqual(zui.Color.hex(0xff0000), t.ui.colors.accent);
    try testing.expectEqual(zui.Color.hex(0xff0000), t.ui.syntax.get(.keyword).color);
    // What's left out is kept from what the name had.
    try testing.expectEqual(zui.Theme.light.syntax.get(.comment).color, t.ui.syntax.get(.comment).color);
    try testing.expect(!t.ui.syntax.get(.comment).italic);
    const control = t.style(t.resolve("keyword.control.flow").?).?;
    try testing.expectEqual(zui.Color.hex(0xff0000), control.color); // keyword's, as this file set it
    try testing.expect(control.bold);
    const url = t.style(t.resolve("string.special.url").?).?;
    try testing.expectEqual(zui.Color.hexa(0x00ff0080), url.color);
    try testing.expect(url.italic);
    // Untouched: the preset's.
    try testing.expectEqual(zui.Theme.light.syntax.get(.string), t.ui.syntax.get(.string));
    try testing.expectEqual(zui.Theme.light.colors.text, t.ui.colors.text);
}

test "a theme file is read defensively: unknown keys, bad colors and wrong kinds are left out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{.{
        "odd.json",
        \\{
        \\  "inherits": 5,
        \\  "colour": "#ffffff",
        \\  "palette": { "ok": "#123456", "bad": "#12345", "num": 3 },
        \\  "ui": { "background": "nope", "text": "ok", "glow": "#ffffff" },
        \\  "syntax": {
        \\    "string": "#zzzzzz",
        \\    "number": "bad",
        \\    "keyword": { "color": "ok", "bold": "yes" },
        \\    "comment": [1, 2],
        \\    "type": "ok"
        \\  }
        \\}
    }});
    var t = try Theme.load(testing.allocator, testing.io, tmp.dir, "odd");
    defer t.deinit();
    const base = zui.Theme.dark; // `inherits` wasn't a name
    try testing.expectEqual(base.colors.background, t.ui.colors.background);
    try testing.expectEqual(zui.Color.hex(0x123456), t.ui.colors.text);
    try testing.expectEqual(base.syntax.get(.string), t.ui.syntax.get(.string));
    try testing.expectEqual(base.syntax.get(.number), t.ui.syntax.get(.number));
    try testing.expectEqual(base.syntax.get(.comment), t.ui.syntax.get(.comment));
    try testing.expectEqual(zui.Color.hex(0x123456), t.ui.syntax.get(.keyword).color);
    try testing.expect(!t.ui.syntax.get(.keyword).bold);
    try testing.expectEqual(zui.Color.hex(0x123456), t.ui.syntax.get(.type).color);
}

test "theme files inherit from each other; a circle, broken JSON or a missing file is an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{
        .{ "base.json", "{\"inherits\": \"light\", \"syntax\": {\"keyword\": \"#111111\"}}" },
        .{ "child.json", "{\"inherits\": \"base\", \"syntax\": {\"string\": \"#222222\"}}" },
        .{ "a.json", "{\"inherits\": \"b\"}" },
        .{ "b.json", "{\"inherits\": \"a\"}" },
        .{ "broken.json", "{\"syntax\": {" },
        .{ "list.json", "[1, 2]" },
    });
    const gpa = testing.allocator;
    var t = try Theme.load(gpa, testing.io, tmp.dir, "child");
    defer t.deinit();
    try testing.expectEqual(.light, t.ui.scheme);
    try testing.expectEqual(zui.Color.hex(0x111111), t.ui.syntax.get(.keyword).color);
    try testing.expectEqual(zui.Color.hex(0x222222), t.ui.syntax.get(.string).color);
    try testing.expectError(error.BadTheme, Theme.load(gpa, testing.io, tmp.dir, "a"));
    try testing.expectError(error.BadTheme, Theme.load(gpa, testing.io, tmp.dir, "broken"));
    try testing.expectError(error.BadTheme, Theme.load(gpa, testing.io, tmp.dir, "list"));
    try testing.expectError(error.FileNotFound, Theme.load(gpa, testing.io, tmp.dir, "none"));
    // The presets, by name; and names that would leave the directory aren't read.
    var d = try Theme.load(gpa, testing.io, tmp.dir, "dark");
    defer d.deinit();
    try testing.expectEqual(.dark, d.ui.scheme);
    try testing.expectError(error.BadTheme, Theme.load(gpa, testing.io, tmp.dir, "../x"));
}

test "theme files live in the config directory: $XDG_CONFIG_HOME, else ~/.config" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("/x/swala/themes", themesDir(&buf, "/x", "/home/u").?);
    try testing.expectEqualStrings("/home/u/.config/swala/themes", themesDir(&buf, null, "/home/u").?);
    // A relative XDG_CONFIG_HOME is ignored, as the spec says.
    try testing.expectEqualStrings("/home/u/.config/swala/themes", themesDir(&buf, "rel", "/home/u").?);
    try testing.expectEqual(null, themesDir(&buf, null, null));
}

test "pick: a preset, a file, or dark with a warning when the file can't be used" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{ .{ "mine.json", "{\"inherits\": \"light\"}" }, .{ "bad.json", "{" } });
    const gpa = testing.allocator;
    var a = pick(gpa, testing.io, tmp.dir, "mine");
    defer a.deinit();
    try testing.expectEqual(.light, a.ui.scheme);
    var b = pick(gpa, testing.io, tmp.dir, "bad");
    defer b.deinit();
    try testing.expectEqual(.dark, b.ui.scheme);
    var c = pick(gpa, testing.io, null, "light");
    defer c.deinit();
    try testing.expectEqual(.light, c.ui.scheme);
    var d = pick(gpa, testing.io, null, "mine");
    defer d.deinit();
    try testing.expectEqual(.dark, d.ui.scheme);
}

test "a value's place in a theme file, for messages" {
    const p: Place = .{ .file = "t.json" };
    try testing.expectEqualStrings("syntax", p.at("syntax").parent);
    try testing.expectEqualStrings("", p.at("syntax").key);
    try testing.expectEqualStrings("syntax", p.at("syntax").at("string").parent);
    try testing.expectEqualStrings("string", p.at("syntax").at("string").key);
}

test "the example in this file's doc (and the website's) loads as described" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{.{
        "mine.json",
        \\{
        \\  "inherits": "dark",
        \\  "palette": { "pink": "#f5c2e7" },
        \\  "ui": { "background": "#11111b", "accent": "pink" },
        \\  "syntax": {
        \\    "keyword": "pink",
        \\    "comment": { "italic": false },
        \\    "keyword.control.import": { "color": "#cba6f7", "bold": true }
        \\  }
        \\}
    }});
    var t = try Theme.load(testing.allocator, testing.io, tmp.dir, "mine");
    defer t.deinit();
    try testing.expectEqual(zui.Color.hex(0xf5c2e7), t.ui.colors.accent);
    try testing.expectEqual(zui.Color.hex(0xf5c2e7), t.ui.syntax.get(.keyword).color);
    try testing.expectEqual(TokenStyle{ .color = .hex(0xcba6f7), .bold = true }, t.style(t.resolve("keyword.control.import").?).?);
    try testing.expectEqual(1, t.rules.len);
}

test "a theme file's own names: parents first whatever the key order, and no more than max_rules" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The child is written first; it still starts from its parent's red.
    try writeFiles(tmp.dir, &.{.{
        "order.json",
        \\{"syntax": {"keyword.control.import": {"bold": true}, "keyword.control": "#ff0000", "string.x": 3}}
    }});
    const gpa = testing.allocator;
    var t = try Theme.load(gpa, testing.io, tmp.dir, "order");
    defer t.deinit();
    const import = t.style(t.resolve("keyword.control.import").?).?;
    try testing.expectEqual(zui.Color.hex(0xff0000), import.color);
    try testing.expect(import.bold);
    // A value with nothing usable adds no name.
    try testing.expectEqual(2, t.rules.len);

    // Hostile: far more names than a theme needs. Loads, capped, quickly.
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    try big.appendSlice(gpa, "{\"syntax\": {");
    for (0..50_000) |i| try big.print(gpa, "{s}\"r{d}\": \"#123456\"", .{ if (i > 0) "," else "", i });
    try big.appendSlice(gpa, "}}");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.json", .data = big.items });
    var b = try Theme.load(gpa, testing.io, tmp.dir, "big");
    defer b.deinit();
    try testing.expectEqual(max_rules, b.rules.len);
    try testing.expect(b.resolve("r0") != null);
}
