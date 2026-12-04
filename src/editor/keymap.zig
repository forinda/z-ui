// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Key bindings: key strokes, alone or in chords ("ctrl+k ctrl+c"), bound
//! to actions. An action is an `Editor.Command` (the named commands every
//! caller uses, the Design page) or something the app does around the editor
//! (save, copy, cut, paste) or a setting (`set_option`). `Keymap.press`
//! follows a chord across key presses.
//!
//! keymap.json in swala's config directory (#264) layers bindings over
//! the defaults, lenient JSON (`jsonc.zig`):
//!
//! ```json
//! {
//!   "ctrl+d": { "add_cursor": {} },     // an editor command, as JSON
//!   "ctrl+shift+s": "save",             // save, copy, cut, paste
//!   "ctrl+k ctrl+l": { "set_option": { "name": "line_numbers", "value": false } },
//!   "ctrl+y": null                      // unbind
//! }
//! ```
//!
//! It is untrusted input: bad keys, unknown commands and wrong arguments
//! are reported by their keys and left out; a binding that can never run
//! (`ctrl+k` with `ctrl+k ctrl+c` bound) is reported too.

const std = @import("std");
const zui = @import("zui");
const Editor = @import("Editor.zig");
const jsonc = @import("jsonc.zig");
const Options = @import("config.zig").Options;

const log = std.log.scoped(.swala);

/// What a binding does.
pub const Action = union(enum) {
    /// Run an editor command as the local user.
    command: Editor.Command,
    /// Save the file.
    save,
    /// Put the selected text on the clipboard.
    copy,
    /// Copy, then delete the selected text.
    cut,
    /// Insert the clipboard's text at each selection.
    paste,
    /// Set an option (`Options.set`).
    option: struct { name: []const u8, value: std.json.Value },
    /// Open the find bar, its query field focused.
    open_find,
    /// Open the find bar with its replacement field.
    open_replace,
    /// Open the command palette.
    open_palette,
    /// Open the project search panel.
    open_project_search,
};

/// One key with the modifiers held, as bound. Caps Lock and Num Lock
/// are not part of it.
pub const Stroke = struct {
    key: zui.Key,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,

    pub fn of(k: zui.Event.Key) Stroke {
        return .{ .key = k.key, .ctrl = k.mods.ctrl, .shift = k.mods.shift, .alt = k.mods.alt, .super = k.mods.super };
    }

    /// Parses "ctrl+shift+z": modifiers (ctrl, shift, alt, super), then a
    /// key named as `zui.Key` names it; case and '_' don't matter
    /// ("PageDown" is `page_down`).
    pub fn parse(text: []const u8) error{InvalidBinding}!Stroke {
        var s: Stroke = .{ .key = .unknown };
        var it = std.mem.splitScalar(u8, text, '+');
        while (it.next()) |part| {
            if (it.peek() == null) {
                s.key = keyNamed(part) orelse return error.InvalidBinding;
            } else if (std.ascii.eqlIgnoreCase(part, "ctrl")) {
                s.ctrl = true;
            } else if (std.ascii.eqlIgnoreCase(part, "shift")) {
                s.shift = true;
            } else if (std.ascii.eqlIgnoreCase(part, "alt")) {
                s.alt = true;
            } else if (std.ascii.eqlIgnoreCase(part, "super")) {
                s.super = true;
            } else return error.InvalidBinding;
        }
        return s;
    }
};

/// Whether `cmd` has its arguments' defaults (as run with none given).
fn withoutArgs(cmd: Editor.Command) bool {
    switch (cmd) {
        inline else => |args| {
            const T = @TypeOf(args);
            const defaults = comptime for (@typeInfo(T).@"struct".field_attrs) |a| {
                if (a.default_value_ptr == null) break false;
            } else true;
            if (comptime !defaults) return false;
            return std.meta.eql(args, T{});
        },
    }
}

/// "Ctrl+Shift+PageDown": modifiers, then the key, its name's words
/// capitalized; after a space when `space`.
fn writeStroke(w: *std.Io.Writer, st: Stroke, space: bool) std.Io.Writer.Error!void {
    if (space) try w.writeByte(' ');
    if (st.ctrl) try w.writeAll("Ctrl+");
    if (st.shift) try w.writeAll("Shift+");
    if (st.alt) try w.writeAll("Alt+");
    if (st.super) try w.writeAll("Super+");
    var up = true;
    for (@tagName(st.key)) |c| {
        if (c == '_') {
            up = true;
            continue;
        }
        try w.writeByte(if (up) std.ascii.toUpper(c) else c);
        up = false;
    }
}

/// The key called `name`, ignoring case and '_'; null for keys that
/// can't be bound (modifiers, locks, `unknown`: `press` never matches them).
fn keyNamed(name: []const u8) ?zui.Key {
    if (name.len == 0) return null;
    inline for (@typeInfo(zui.Key).@"enum".field_names) |field| {
        if (sameName(field, name)) {
            const k = @field(zui.Key, field);
            return if (isModifier(k) or k == .unknown) null else k;
        }
    }
    return null;
}

fn sameName(field: []const u8, name: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < field.len and field[i] == '_') i += 1;
        while (j < name.len and name[j] == '_') j += 1;
        if (i == field.len or j == name.len) return i == field.len and j == name.len;
        if (std.ascii.toLower(field[i]) != std.ascii.toLower(name[j])) return false;
        i += 1;
        j += 1;
    }
}

/// Key bindings, and the chord being typed.
pub const Keymap = struct {
    gpa: std.mem.Allocator,
    /// Holds the text of bindings read from keymap.json.
    arena: std.heap.ArenaAllocator,
    /// False when keymap.json was there but couldn't be read as bindings
    /// (not JSON, not an object, unreadable): a reload keeps the keys in use.
    usable: bool = true,
    bindings: std.ArrayList(Binding) = .empty,
    /// Strokes of a chord typed so far.
    pending: Strokes = .{},
    /// The last key of the chord that ran last: its repeats are taken
    /// (they'd type it), until another key is pressed.
    chord_end: ?zui.Key = null,

    /// Longest chord.
    pub const max_strokes = 4;

    const Binding = struct {
        strokes: Strokes,
        action: Action,
    };

    pub const Result = union(enum) {
        /// Run this.
        action: Action,
        /// The start of a chord: wait for the next stroke.
        pending,
        /// Not bound: the key does what it does unbound (types its text).
        none,
    };

    pub fn init(gpa: std.mem.Allocator) Keymap {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(km: *Keymap) void {
        km.bindings.deinit(km.gpa);
        km.arena.deinit();
        km.* = undefined;
    }

    /// The file's name in the config directory.
    pub const file_name = "keymap.json";

    /// The defaults with keymap.json in `dir` over them (none, or no
    /// `dir`: the defaults).
    pub fn load(gpa: std.mem.Allocator, io: std.Io, dir: ?std.Io.Dir) error{OutOfMemory}!Keymap {
        var km: Keymap = try .default(gpa);
        errdefer km.deinit();
        const d = dir orelse return km;
        const text = d.readFileAlloc(io, file_name, gpa, .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => return km,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("{s}: {t}; using the default keys", .{ file_name, e });
                km.usable = false;
                return km;
            },
        };
        defer gpa.free(text);
        _ = try km.apply(text, file_name);
        return km;
    }

    /// Layers keymap.json's `text` (from `file`, for messages) over the
    /// bindings; returns how many problems were reported (and left out).
    pub fn apply(km: *Keymap, text: []const u8, file: []const u8) error{OutOfMemory}!usize {
        const a = km.arena.allocator();
        var place: jsonc.Place = undefined;
        const root = jsonc.parse(a, text, &place) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => {
                log.warn("{s}:{d}:{d}: not JSON; using the default keys", .{ file, place.line, place.column });
                km.usable = false;
                return 1;
            },
        };
        if (root != .object) {
            log.warn("{s}: not a JSON object of keys to commands; using the default keys", .{file});
            km.usable = false;
            return 1;
        }
        var problems: usize = 0;
        // The file's bindings, once each however their keys are spelled.
        const Mine = struct { keys: []const u8, strokes: Strokes };
        var mine: std.ArrayList(Mine) = .empty;
        var it = root.object.iterator();
        while (it.next()) |e| {
            const keys = e.key_ptr.*;
            const strokes = parseKeys(keys) catch {
                log.warn("{s}: \"{s}\": not keys swala knows (\"ctrl+shift+z\", \"ctrl+k ctrl+c\"); left out", .{ file, keys });
                problems += 1;
                continue;
            };
            for (mine.items, 0..) |m, i| if (sameStrokes(m.strokes.slice(), strokes.slice())) {
                _ = mine.orderedRemove(i);
                break;
            };
            if (e.value_ptr.* == .null) {
                km.unbind(keys) catch unreachable; // parsed above
                continue;
            }
            const action = actionOf(a, e.value_ptr.*) catch |err| {
                log.warn("{s}: \"{s}\": {s}; left out", .{ file, keys, switch (err) {
                    error.UnknownCommand => "not a command swala knows",
                    error.BadArguments => "wrong arguments for its command",
                    error.UnknownOption => "set_option: not an option (tab_width, line_numbers) or not a value it takes",
                } });
                problems += 1;
                continue;
            };
            km.bind(keys, action) catch |err| switch (err) {
                error.InvalidBinding => unreachable, // parsed above
                else => |x| return x,
            };
            try mine.append(a, .{ .keys = keys, .strokes = strokes });
        }
        // A binding that's the start of a longer one never runs (it stays
        // bound, harmless).
        for (mine.items) |m| for (km.bindings.items) |b| {
            const bs = b.strokes.slice();
            const ms = m.strokes.slice();
            if (ms.len == bs.len) continue;
            const short, const long = if (ms.len < bs.len) .{ ms, bs } else .{ bs, ms };
            if (!sameStrokes(long[0..short.len], short)) continue;
            if (ms.len < bs.len) {
                log.warn("{s}: \"{s}\" never runs: a longer binding starts with it", .{ file, m.keys });
            } else {
                // Each pair once: from its shorter side when both are the file's.
                const theirs = for (mine.items) |x| {
                    if (sameStrokes(x.strokes.slice(), bs)) break true;
                } else false;
                if (theirs) continue;
                log.warn("{s}: \"{s}\" stops the default binding of its first {d} key(s) from running", .{ file, m.keys, bs.len });
            }
            problems += 1;
        };
        return problems;
    }

    /// The action `v` names: "save", "copy", "cut", "paste", or a
    /// command as JSON (`{"insert": {"text": "x"}}`, `{"set_option": ...}`).
    fn actionOf(a: std.mem.Allocator, v: std.json.Value) error{ UnknownCommand, BadArguments, UnknownOption }!Action {
        switch (v) {
            .string => |name| {
                inline for (.{ "save", "copy", "cut", "paste", "open_find", "open_replace", "open_palette", "open_project_search" }) |n| if (std.mem.eql(u8, name, n)) return @field(Action, n);
                return error.UnknownCommand;
            },
            .object => |o| {
                if (o.count() != 1) return error.UnknownCommand;
                const name = o.keys()[0];
                const args = o.values()[0];
                if (std.mem.eql(u8, name, "set_option")) {
                    if (args != .object or args.object.count() != 2) return error.BadArguments;
                    const n = args.object.get("name") orelse return error.BadArguments;
                    const to = args.object.get("value") orelse return error.BadArguments;
                    if (n != .string) return error.BadArguments;
                    var scratch: Options = .{};
                    scratch.set(n.string, to) catch return error.UnknownOption;
                    return .{ .option = .{ .name = n.string, .value = to } };
                }
                const known = for (std.meta.fieldNames(Editor.Command)) |f| {
                    if (std.mem.eql(u8, f, name)) break true;
                } else false;
                if (!known) return error.UnknownCommand;
                const cmd = Editor.commandFrom(a, v) catch return error.BadArguments;
                return .{ .command = cmd };
            },
            else => return error.UnknownCommand,
        }
    }

    /// Binds `keys` ("ctrl+z", or a chord "ctrl+k ctrl+c") to `action`,
    /// replacing what they were bound to. Text in `action` (an insert's)
    /// is not copied: it must outlive the keymap.
    pub fn bind(km: *Keymap, keys: []const u8, action: Action) (error{InvalidBinding} || std.mem.Allocator.Error)!void {
        const strokes = try parseKeys(keys);
        for (km.bindings.items) |*b| if (sameStrokes(b.strokes.slice(), strokes.slice())) {
            b.action = action;
            return;
        };
        try km.bindings.append(km.gpa, .{ .strokes = strokes, .action = action });
    }

    /// Removes the binding of `keys`, if any.
    pub fn unbind(km: *Keymap, keys: []const u8) error{InvalidBinding}!void {
        const strokes = try parseKeys(keys);
        for (km.bindings.items, 0..) |b, i| if (sameStrokes(b.strokes.slice(), strokes.slice())) {
            _ = km.bindings.orderedRemove(i);
            return;
        };
    }

    /// The keys bound to the command `name` run with no arguments (or to
    /// the view's `save`), written as "Ctrl+Shift+Z" ("Ctrl+K Ctrl+U" for
    /// a chord) into `buf`: the first such binding. Null when none is
    /// bound, or it doesn't fit.
    pub fn shortcut(km: *const Keymap, buf: []u8, name: []const u8) ?[]const u8 {
        for (km.bindings.items) |b| {
            const bound = switch (b.action) {
                .command => |cmd| std.mem.eql(u8, @tagName(cmd), name) and withoutArgs(cmd),
                .save => std.mem.eql(u8, name, "save"),
                else => false,
            };
            if (!bound or km.shadowed(b.strokes.slice())) continue;
            var w: std.Io.Writer = .fixed(buf);
            for (b.strokes.slice(), 0..) |st, i| writeStroke(&w, st, i > 0) catch return null;
            return w.buffered();
        }
        return null;
    }

    /// Whether a longer binding starts with `strokes`: they then wait for
    /// it (`follow`), so a binding of them alone never runs.
    fn shadowed(km: *const Keymap, strokes: []const Stroke) bool {
        for (km.bindings.items) |o| {
            const os = o.strokes.slice();
            if (os.len > strokes.len and sameStrokes(os[0..strokes.len], strokes)) return true;
        }
        return false;
    }

    /// Forgets the chord being typed (the window lost focus).
    pub fn reset(km: *Keymap) void {
        km.pending = .{};
        km.chord_end = null;
    }

    /// Follows a key press: an action when it completes a binding,
    /// `pending` when it (with the strokes before) starts a longer one,
    /// or when it is taken but does nothing (a repeat inside a chord).
    /// A chord is longest-first: with "ctrl+k ctrl+c" bound, Ctrl+K waits,
    /// and "ctrl+k" bound alone never runs (as in other editors). A stroke
    /// that breaks a chord counts on its own. Modifier and lock keys
    /// pressed alone change nothing.
    pub fn press(km: *Keymap, k: zui.Event.Key) Result {
        if (isModifier(k.key)) return if (km.pending.len > 0) .pending else .none;
        if (k.repeat) {
            if (km.pending.len > 0) return .pending; // the held first stroke
            if (km.chord_end == k.key) return .pending;
        } else km.chord_end = null;
        if (km.pending.len > 0) {
            const result = km.follow(k);
            if (result != .none) return result;
        }
        return km.follow(k);
    }

    /// `press` for the strokes pending, then `k`; pending is cleared,
    /// or holds them all when a longer binding starts with them.
    fn follow(km: *Keymap, k: zui.Event.Key) Result {
        var typed = km.pending;
        typed.append(.of(k)) catch return .none; // pending is never full
        km.pending = .{};
        var exact: ?Action = null;
        var longer = false;
        for (km.bindings.items) |b| {
            const bs = b.strokes.slice();
            if (bs.len < typed.len or !sameStrokes(bs[0..typed.len], typed.slice())) continue;
            if (bs.len == typed.len) exact = b.action else longer = true;
        }
        if (longer and typed.len < max_strokes) {
            km.pending = typed;
            return .pending;
        }
        const a = exact orelse return .none;
        if (typed.len > 1) km.chord_end = k.key;
        return .{ .action = a };
    }

    /// The bindings swala starts with (keymap.json changes them).
    pub fn default(gpa: std.mem.Allocator) error{OutOfMemory}!Keymap {
        var km: Keymap = .init(gpa);
        errdefer km.deinit();
        const moves = [_]struct { []const u8, Editor.Motion }{
            .{ "left", .left },             .{ "right", .right },  .{ "ctrl+left", .word_left },
            .{ "ctrl+right", .word_right }, .{ "up", .up },        .{ "down", .down },
            .{ "home", .line_start },       .{ "end", .line_end }, .{ "ctrl+home", .doc_start },
            .{ "ctrl+end", .doc_end },
        };
        var buf: [32]u8 = undefined;
        for (moves) |m| {
            try bindKnown(&km, m[0], .{ .command = .{ .move = .{ .motion = m[1] } } });
            const shifted = std.fmt.bufPrint(&buf, "shift+{s}", .{m[0]}) catch unreachable;
            try bindKnown(&km, shifted, .{ .command = .{ .move = .{ .motion = m[1], .extend = true } } });
        }
        const others = [_]struct { []const u8, Action }{
            .{ "backspace", .{ .command = .{ .delete = .{} } } },
            .{ "delete", .{ .command = .{ .delete = .{ .forward = true } } } },
            // ponytail: by character; by word once there is a command.
            .{ "ctrl+backspace", .{ .command = .{ .delete = .{} } } },
            .{ "ctrl+delete", .{ .command = .{ .delete = .{ .forward = true } } } },
            .{ "enter", .{ .command = .{ .insert = .{ .text = "\n" } } } },
            .{ "shift+enter", .{ .command = .{ .insert = .{ .text = "\n" } } } },
            .{ "shift+backspace", .{ .command = .{ .delete = .{} } } },
            .{ "tab", .{ .command = .{ .insert = .{ .text = "\t" } } } },
            // ponytail: a tab, until there is an outdent command.
            .{ "shift+tab", .{ .command = .{ .insert = .{ .text = "\t" } } } },
            .{ "escape", .{ .command = .{ .collapse = .{} } } },
            .{ "ctrl+a", .{ .command = .{ .select_all = .{} } } },
            .{ "ctrl+z", .{ .command = .{ .undo = .{} } } },
            .{ "ctrl+shift+z", .{ .command = .{ .redo = .{} } } },
            .{ "ctrl+y", .{ .command = .{ .redo = .{} } } },
            .{ "ctrl+alt+up", .{ .command = .{ .add_cursor = .{ .up = true } } } },
            .{ "ctrl+alt+down", .{ .command = .{ .add_cursor = .{} } } },
            .{ "ctrl+s", .save },
            .{ "ctrl+f", .open_find },
            .{ "ctrl+h", .open_replace },
            .{ "ctrl+shift+p", .open_palette },
            .{ "ctrl+shift+f", .open_project_search },
            .{ "f3", .{ .command = .{ .find_next = .{} } } },
            .{ "shift+f3", .{ .command = .{ .find_previous = .{} } } },
            .{ "ctrl+shift+l", .{ .command = .{ .select_all_matches = .{} } } },
            .{ "ctrl+c", .copy },
            .{ "ctrl+insert", .copy },
            .{ "ctrl+x", .cut },
            .{ "shift+delete", .cut },
            .{ "ctrl+v", .paste },
            .{ "shift+insert", .paste },
        };
        for (others) |o| try bindKnown(&km, o[0], o[1]);
        return km;
    }

    fn bindKnown(km: *Keymap, keys: []const u8, action: Action) error{OutOfMemory}!void {
        km.bind(keys, action) catch |err| switch (err) {
            error.InvalidBinding => unreachable, // the defaults parse
            else => |e| return e,
        };
    }
};

/// Up to `Keymap.max_strokes` strokes.
const Strokes = struct {
    items: [Keymap.max_strokes]Stroke = undefined,
    len: usize = 0,

    fn slice(s: *const Strokes) []const Stroke {
        return s.items[0..s.len];
    }

    fn append(s: *Strokes, x: Stroke) error{Full}!void {
        if (s.len == s.items.len) return error.Full;
        s.items[s.len] = x;
        s.len += 1;
    }
};

fn parseKeys(keys: []const u8) error{InvalidBinding}!Strokes {
    var out: Strokes = .{};
    var it = std.mem.tokenizeScalar(u8, keys, ' ');
    while (it.next()) |part| out.append(try Stroke.parse(part)) catch return error.InvalidBinding;
    if (out.len == 0) return error.InvalidBinding;
    return out;
}

fn sameStrokes(a: []const Stroke, b: []const Stroke) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

fn isModifier(k: zui.Key) bool {
    return switch (k) {
        .shift_left, .shift_right, .control_left, .control_right, .alt_left, .alt_right, .super_left, .super_right => true,
        .caps_lock, .num_lock, .scroll_lock => true,
        else => false,
    };
}

const testing = std.testing;

fn stroke(k: zui.Key, mods: zui.Mods) zui.Event.Key {
    return .{ .key = k, .code = 0, .mods = mods, .pressed = true };
}

test "strokes parse from text: modifiers, then a key name" {
    try testing.expectEqual(Stroke{ .key = .z, .ctrl = true, .shift = true }, try Stroke.parse("ctrl+shift+z"));
    try testing.expectEqual(Stroke{ .key = .left }, try Stroke.parse("left"));
    try testing.expectEqual(Stroke{ .key = .page_down, .alt = true }, try Stroke.parse("Alt+PageDown"));
    try testing.expectEqual(Stroke{ .key = .@"1", .super = true }, try Stroke.parse("super+1"));
    try testing.expectError(error.InvalidBinding, Stroke.parse("ctrl+"));
    try testing.expectError(error.InvalidBinding, Stroke.parse("hyper+a"));
    try testing.expectError(error.InvalidBinding, Stroke.parse("ctrl+nosuchkey"));
}

test "a bound key runs its action; modifiers must match exactly" {
    var km: Keymap = .init(testing.allocator);
    defer km.deinit();
    try km.bind("ctrl+z", .{ .command = .{ .undo = .{} } });
    try km.bind("ctrl+shift+z", .{ .command = .{ .redo = .{} } });
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .undo = .{} } } }, km.press(stroke(.z, .{ .ctrl = true })));
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .redo = .{} } } }, km.press(stroke(.z, .{ .ctrl = true, .shift = true })));
    try testing.expectEqual(Keymap.Result.none, km.press(stroke(.z, .{})));
    // Caps and Num Lock don't count.
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .undo = .{} } } }, km.press(stroke(.z, .{ .ctrl = true, .caps_lock = true })));
}

test "a chord waits for its next stroke; a wrong one ends it" {
    var km: Keymap = .init(testing.allocator);
    defer km.deinit();
    try km.bind("ctrl+k ctrl+c", .{ .command = .{ .collapse = .{} } });
    try km.bind("ctrl+k", .save); // a prefix of a chord: the chord wins
    try testing.expectEqual(Keymap.Result.pending, km.press(stroke(.k, .{ .ctrl = true })));
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .collapse = .{} } } }, km.press(stroke(.c, .{ .ctrl = true })));
    try testing.expectEqual(Keymap.Result.pending, km.press(stroke(.k, .{ .ctrl = true })));
    try testing.expectEqual(Keymap.Result.none, km.press(stroke(.x, .{})));
    try testing.expectEqual(Keymap.Result.none, km.press(stroke(.c, .{ .ctrl = true }))); // the chord is over
    // Modifier keys alone don't end a chord: Ctrl is pressed again.
    _ = km.press(stroke(.k, .{ .ctrl = true }));
    try testing.expectEqual(Keymap.Result.pending, km.press(stroke(.control_left, .{})));
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .collapse = .{} } } }, km.press(stroke(.c, .{ .ctrl = true })));
}

test "binding again replaces; a binding can be removed" {
    var km: Keymap = .init(testing.allocator);
    defer km.deinit();
    try km.bind("ctrl+s", .save);
    try km.bind("ctrl+s", .{ .command = .{ .select_all = .{} } });
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .select_all = .{} } } }, km.press(stroke(.s, .{ .ctrl = true })));
    try km.unbind("ctrl+s");
    try testing.expectEqual(Keymap.Result.none, km.press(stroke(.s, .{ .ctrl = true })));
    try testing.expectError(error.InvalidBinding, km.bind("ctrl+a ctrl+b ctrl+c ctrl+d ctrl+e", .save));
}

test "the default keymap binds the editor's keys" {
    var km = try Keymap.default(testing.allocator);
    defer km.deinit();
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .move = .{ .motion = .word_left, .extend = true } } } }, km.press(stroke(.left, .{ .ctrl = true, .shift = true })));
    try testing.expectEqual(Keymap.Result{ .action = .save }, km.press(stroke(.s, .{ .ctrl = true })));
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .insert = .{ .text = "\n" } } } }, km.press(stroke(.enter, .{})));
}

test "holding a chord's first stroke keeps the chord; holding its last types nothing more" {
    var km: Keymap = .init(testing.allocator);
    defer km.deinit();
    try km.bind("ctrl+k x", .save);
    try testing.expectEqual(Keymap.Result.pending, km.press(stroke(.k, .{ .ctrl = true })));
    var again = stroke(.k, .{ .ctrl = true });
    again.repeat = true;
    try testing.expectEqual(Keymap.Result.pending, km.press(again));
    try testing.expectEqual(Keymap.Result{ .action = .save }, km.press(stroke(.x, .{})));
    var x = stroke(.x, .{});
    x.repeat = true;
    try testing.expectEqual(Keymap.Result.pending, km.press(x)); // taken: its text is dropped
    try testing.expectEqual(Keymap.Result.none, km.press(stroke(.x, .{}))); // a new press types
}

test "a stroke that breaks a chord counts on its own; lock keys and reset" {
    var km: Keymap = .init(testing.allocator);
    defer km.deinit();
    try km.bind("ctrl+k ctrl+c", .save);
    try km.bind("ctrl+z", .{ .command = .{ .undo = .{} } });
    _ = km.press(stroke(.k, .{ .ctrl = true }));
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .undo = .{} } } }, km.press(stroke(.z, .{ .ctrl = true })));

    _ = km.press(stroke(.k, .{ .ctrl = true }));
    try testing.expectEqual(Keymap.Result.pending, km.press(stroke(.caps_lock, .{})));
    try testing.expectEqual(Keymap.Result{ .action = .save }, km.press(stroke(.c, .{ .ctrl = true })));

    _ = km.press(stroke(.k, .{ .ctrl = true }));
    km.reset(); // focus lost
    try testing.expectEqual(Keymap.Result.none, km.press(stroke(.c, .{ .ctrl = true })));
}

test "modifier keys, lock keys and unknown keys can't be bound" {
    var km: Keymap = .init(testing.allocator);
    defer km.deinit();
    try testing.expectError(error.InvalidBinding, km.bind("ctrl+shift_left", .save));
    try testing.expectError(error.InvalidBinding, km.bind("ctrl+unknown", .save));
    try testing.expectError(error.InvalidBinding, km.bind("caps_lock", .save));
}

test "defaults: Shift+Tab, Ctrl+Backspace and Ctrl+Delete do what their plain keys do" {
    var km: Keymap = try .default(testing.allocator);
    defer km.deinit();
    try testing.expectEqualStrings("\t", km.press(stroke(.tab, .{ .shift = true })).action.command.insert.text);
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .delete = .{} } } }, km.press(stroke(.backspace, .{ .ctrl = true })));
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .delete = .{ .forward = true } } } }, km.press(stroke(.delete, .{ .ctrl = true })));
}

test "keymap.json layers over the defaults: add, override, unbind" {
    var km: Keymap = try .default(testing.allocator);
    defer km.deinit();
    const text =
        \\{
        \\  // an editor command, with its arguments
        \\  "ctrl+d": { "add_cursor": {} },
        \\  "ctrl+shift+s": "save",
        \\  "ctrl+k ctrl+l": { "set_option": { "name": "line_numbers", "value": false } },
        \\  "alt+t": { "insert": { "text": "TODO" } },
        \\  "ctrl+s": "copy", // overrides save
        \\  "ctrl+y": null,   // unbinds redo
        \\}
    ;
    try testing.expectEqual(0, try km.apply(text, "keymap.json"));
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .add_cursor = .{} } } }, km.press(stroke(.d, .{ .ctrl = true })));
    try testing.expectEqual(Keymap.Result{ .action = .save }, km.press(stroke(.s, .{ .ctrl = true, .shift = true })));
    try testing.expectEqual(Keymap.Result{ .action = .copy }, km.press(stroke(.s, .{ .ctrl = true })));
    try testing.expectEqual(Keymap.Result.none, km.press(stroke(.y, .{ .ctrl = true })));
    try testing.expectEqual(Keymap.Result.pending, km.press(stroke(.k, .{ .ctrl = true })));
    const opt = km.press(stroke(.l, .{ .ctrl = true })).action.option;
    try testing.expectEqualStrings("line_numbers", opt.name);
    try testing.expectEqual(false, opt.value.bool);
    const ins = km.press(stroke(.t, .{ .alt = true })).action.command.insert;
    try testing.expectEqualStrings("TODO", ins.text);
    // Defaults not named stay.
    try testing.expectEqual(Keymap.Result{ .action = .{ .command = .{ .undo = .{} } } }, km.press(stroke(.z, .{ .ctrl = true })));
}

test "keymap.json: mistakes are reported and left out, the rest applies" {
    var km: Keymap = try .default(testing.allocator);
    defer km.deinit();
    const text =
        \\{
        \\  "ctrl+bogus": "save",
        \\  "ctrl+q": "launch_rockets",
        \\  "ctrl+w": { "move": { "motion": "sideways" } },
        \\  "ctrl+e": { "set_option": { "name": "colour", "value": 1 } },
        \\  "ctrl+r": 42,
        \\  "ctrl+t": { "undo": {}, "redo": {} },
        \\  "ctrl+k": "save",
        \\  "ctrl+k ctrl+c": "copy",
        \\  "ctrl+u": "paste"
        \\}
    ;
    // Six bad bindings, and ctrl+k shadowed by the chord after it.
    try testing.expectEqual(7, try km.apply(text, "keymap.json"));
    try testing.expectEqual(Keymap.Result{ .action = .paste }, km.press(stroke(.u, .{ .ctrl = true })));
    try testing.expectEqual(Keymap.Result.none, km.press(stroke(.q, .{ .ctrl = true })));
    // Not JSON, or not an object: nothing changes, one problem.
    for ([_][]const u8{ "{ \"ctrl+u\": \"save\" \"x\": 1 }", "[]", "" }) |bad| {
        try testing.expectEqual(1, try km.apply(bad, "keymap.json"));
        try testing.expectEqual(Keymap.Result{ .action = .paste }, km.press(stroke(.u, .{ .ctrl = true })));
    }
}

test "load: the defaults with keymap.json from the config directory over them" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var none = try Keymap.load(testing.allocator, testing.io, tmp.dir);
    defer none.deinit();
    try testing.expectEqual(Keymap.Result{ .action = .save }, none.press(stroke(.s, .{ .ctrl = true })));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = Keymap.file_name, .data = "{ \"ctrl+s\": null }" });
    var km = try Keymap.load(testing.allocator, testing.io, tmp.dir);
    defer km.deinit();
    try testing.expectEqual(Keymap.Result.none, km.press(stroke(.s, .{ .ctrl = true })));
}

test "keymap.json: a float for a whole-number argument is a bad binding, not a crash" {
    var km: Keymap = try .default(testing.allocator);
    defer km.deinit();
    try testing.expectEqual(1, try km.apply("{ \"ctrl+q\": { \"add_cursor_at\": { \"at\": 1.8446744073709552e19 } } }", "keymap.json"));
}

test "load says whether keymap.json was usable, so a reload keeps the keys in use" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = Keymap.file_name, .data = "{ \"ctrl+s\": " });
    var km = try Keymap.load(testing.allocator, testing.io, tmp.dir);
    defer km.deinit();
    try testing.expect(!km.usable);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = Keymap.file_name, .data = "{ \"ctrl+s\": null, \"ctrl+bogus\": \"save\" }" });
    var ok = try Keymap.load(testing.allocator, testing.io, tmp.dir);
    defer ok.deinit();
    try testing.expect(ok.usable); // a bad binding isn't the whole file
}

test "keymap.json: keys spelled two ways are one binding; set_option takes only name and value" {
    var km: Keymap = try .default(testing.allocator);
    defer km.deinit();
    try testing.expectEqual(0, try km.apply("{ \"ctrl+k\": \"save\", \"Ctrl+K\": null }", "keymap.json"));
    try testing.expectEqual(1, try km.apply("{ \"ctrl+j\": { \"set_option\": { \"name\": \"line_numbers\", \"value\": true, \"bogus\": 1 } } }", "keymap.json"));
}

test "a command's shortcut, as the palette shows it; none when unbound" {
    var km = try Keymap.default(testing.allocator);
    defer km.deinit();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Ctrl+Shift+Z", km.shortcut(&buf, "redo").?);
    try testing.expectEqualStrings("F3", km.shortcut(&buf, "find_next").?);
    try testing.expectEqualStrings("Ctrl+S", km.shortcut(&buf, "save").?);
    try testing.expectEqualStrings("Ctrl+Alt+Down", km.shortcut(&buf, "add_cursor").?); // the one with no arguments
    try testing.expectEqual(null, km.shortcut(&buf, "collapse_nothing"));
    try km.bind("ctrl+k ctrl+u", .{ .command = .{ .undo = .{} } });
    km.unbind("ctrl+z") catch {};
    try testing.expectEqualStrings("Ctrl+K Ctrl+U", km.shortcut(&buf, "undo").?);
    var small: [4]u8 = undefined;
    try testing.expectEqual(null, km.shortcut(&small, "redo")); // doesn't fit
    // A longer chord starting with Ctrl+Shift+Z makes it wait: not shown.
    try km.bind("ctrl+shift+z x", .{ .command = .{ .undo = .{} } });
    try testing.expectEqualStrings("Ctrl+Y", km.shortcut(&buf, "redo").?);
}
