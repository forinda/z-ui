// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Key bindings: key strokes, alone or in chords ("ctrl+k ctrl+c"), bound
//! to actions. An action is an `Editor.Command` (the named commands every
//! caller uses, the Design page) or something the app does around the editor
//! (save, copy, cut, paste). `Keymap.press` follows a chord across key presses.

const std = @import("std");
const zui = @import("zui");
const Editor = @import("Editor.zig");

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
        return .{ .gpa = gpa };
    }

    pub fn deinit(km: *Keymap) void {
        km.bindings.deinit(km.gpa);
        km.* = undefined;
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

    /// The bindings swala starts with.
    // ponytail: no settings file yet to change them from.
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
