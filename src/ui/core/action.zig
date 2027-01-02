// SPDX-License-Identifier: MIT

//! Actions: one command the app can run, however the user asks for it.
//! An `Action` is plain data the app builds each frame: a name, a
//! label, a shortcut, whether it is enabled or checked now, an icon.
//! Surfaces take it as it is: a menu item (`menu.Item.action`), a
//! palette item (`palette.Item.action`), any widget the app builds
//! (`Frame.fire`). Each surface fires the action's name into the frame
//! when chosen; `dispatch`, once a frame after the widgets are built,
//! adds the shortcuts pressed and the desktop's activations, drops
//! disabled actions, and gives the app each trigger once, whichever way
//! it came:
//!
//!     const acts = [_]zui.Action{
//!         .{ .name = "save", .label = "Save", .shortcut = .ctrl(.s), .enabled = app.dirty },
//!     };
//!     _ = try zui.widgets.contextMenu(f, @src(), area, &.{.{ .action = &acts[0] }}, .{});
//!     for (try zui.action.dispatch(f, &acts)) |i| app.run(acts[i].name);
//!
//! A shortcut fires on its key going down with exactly its modifiers
//! (Shift, Ctrl, Alt, Super; locks ignored), not on repeats, and not
//! when the key went to a focused text field that uses it: typing (any
//! key without Ctrl, Alt or Super, but Escape and the function keys)
//! and the fields' own Ctrl keys (select all, clipboard, undo, word
//! moves; Page Up and Down in a text area). Ctrl+S in a field still
//! saves; Ctrl+C there copies.
//!
//! Shortcut text follows the keys' names on Linux desktops ("Ctrl+S",
//! "Ctrl+Shift+Z", "F3"); screen readers hear it through the semantic
//! tree (`Node.shortcut`, AT-SPI's Action.GetKeyBinding).
//! Spec: https://www.w3.org/TR/wai-aria-1.2/#aria-keyshortcuts

const std = @import("std");
const Ui = @import("Ui.zig");
const Id = @import("id.zig").Id;
const semantics = @import("semantics.zig");
const keys = @import("../platform/key.zig");
const Key = keys.Key;
const builtin = @import("builtin");
const Mods = keys.Mods;
const Event = @import("../platform/event.zig").Event;

/// A key with the modifiers held for it: an action's shortcut.
pub const Shortcut = struct {
    /// The key, by what the layout puts on it (`Key`): Ctrl+Shift+S is
    /// `.s` with Shift, not a capital.
    key: Key,
    /// Compared on Shift, Ctrl, Alt and Super only.
    mods: Mods = .{},
    /// #1138: the platform's main modifier too: Ctrl, Cmd on macOS
    /// (Ctrl+S everywhere but there, Cmd+S there).
    primary: bool = false,
    /// #1138: fires again as the key repeats (a zoom, a step); off, once
    /// a press.
    repeat: bool = false,

    /// Ctrl and `key`.
    pub fn ctrl(key: Key) Shortcut {
        return .{ .key = key, .mods = .{ .ctrl = true } };
    }

    /// Whether `e` is this shortcut going down (repeats aren't).
    pub fn matches(s: Shortcut, e: Event.Key) bool {
        if (!e.pressed or (e.repeat and !s.repeat)) return false;
        if (held(e.mods) != held(s.effective())) return false;
        if (e.sym == s.key) return true;
        // #1138: a layout putting no Latin letter on the key (Russian,
        // Greek): the physical key that carries it on a US layout.
        return e.sym == .unknown and physical(s.key) != null and physical(s.key).? == e.code;
    }

    /// Its modifiers, `primary` as the platform's: Ctrl, Cmd on macOS.
    pub fn effective(s: Shortcut) Mods {
        var m = s.mods;
        if (s.primary) {
            if (builtin.os.tag == .macos) m.super = true else m.ctrl = true;
        }
        return m;
    }

    /// Writes it as menus show it: "Ctrl+Shift+S", "F3", "Alt+Enter".
    pub fn format(s_: Shortcut, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var s = s_;
        s.mods = s_.effective();
        if (s.mods.ctrl) try w.writeAll("Ctrl+");
        if (s.mods.alt) try w.writeAll("Alt+");
        if (s.mods.shift) try w.writeAll("Shift+");
        if (s.mods.super) try w.writeAll("Super+");
        try w.writeAll(keyName(s.key));
    }
};

/// A command the app can run, as it stands this frame. Plain data,
/// borrowed by the surfaces that show it for the frame.
pub const Action = struct {
    /// What the app knows it by ("file.save"); what a surface fires and
    /// the desktop's activations name (a desktop file's `Actions=`).
    name: []const u8,
    /// What the user reads: a menu item's text, a palette row.
    label: []const u8,
    /// The keys that run it from anywhere in the window; null for none.
    shortcut: ?Shortcut = null,
    /// Set per frame: a disabled action shows (muted in menus, left out
    /// of the palette) but never runs.
    enabled: bool = true,
    /// Set per frame: true or false for an action that toggles (a check
    /// mark in menus, a pressed toolbar button); null for one that
    /// doesn't.
    checked: ?bool = null,
    /// An icon's name, for surfaces that draw one (a toolbar button);
    /// empty for none.
    // ponytail: a name only, drawn by nothing yet; icons come with #418.
    icon: []const u8 = "",
    /// #1037: a line saying more, or why it's disabled ("Open a project
    /// first"): a tooltip where a toolbar, a menu or the palette shows
    /// it, and its node's description; empty for none.
    tooltip: []const u8 = "",
};

/// The actions triggered this frame, as indices into `actions`, in the
/// order they came: shortcuts pressed, then what surfaces fired
/// (`Frame.fire`), then tray menu entries chosen (`Frame.tray_events`), system-wide
/// shortcuts pressed (`Frame.global_shortcuts`),
/// then the desktop's activations naming one. Disabled
/// actions and unknown names are left out. Call it once a frame, after
/// the widgets are built (a text field focused this frame keeps its
/// keys); a second call gives only what fired since the first. The
/// slice is in the frame's arena.
// ponytail: shortcuts fire under a modal dialog too (the app sees its
// dialog open); skip keys when `Input.topTrap` is set if apps want them
// held there. A held key fires once: an `Action.repeat` when one should
// repeat (zoom in).
pub fn dispatch(f: *Ui.Frame, actions: []const Action) error{OutOfMemory}![]const usize {
    const heard = try dispatchAt(f, actions);
    const out = try f.arena.alloc(usize, heard.len);
    for (out, heard) |*o, h| o.* = h.action;
    return out;
}

/// An action heard: its index, and the frame event behind it (a
/// shortcut's key; null for what fired, the tray, a system-wide
/// shortcut, an activation).
pub const Heard = struct { action: usize, event: ?usize };

/// `dispatch`, each action with the event behind it: for a caller
/// ordering actions among the frame's other input (`zui.builder`).
pub fn dispatchAt(f: *Ui.Frame, actions: []const Action) error{OutOfMemory}![]const Heard {
    var out: std.ArrayList(Heard) = .empty;
    // Keys and activations once a frame; what fires after, each call.
    const events = if (f.dispatched) &.{} else f.events;
    const activations = if (f.dispatched) &.{} else f.activations;
    const tray = if (f.dispatched) &.{} else f.tray_events;
    const global = if (f.dispatched) &.{} else f.global_shortcuts;
    for (events, 0..) |e, n| if (e == .key and !fieldKeeps(f, n, e.key) and !f.keysKept(n) and std.mem.indexOfScalar(usize, f.taken_keys.items, n) == null and !composingAt(f, n)) {
        for (actions, 0..) |a, k| if (a.enabled) if (a.shortcut) |s| if (s.matches(e.key)) {
            try out.append(f.arena, .{ .action = k, .event = n });
        };
    };
    for (f.fired.items) |name| if (named(actions, name)) |k| try out.append(f.arena, .{ .action = k, .event = null });
    for (tray) |*e| if (e.* == .chosen) if (named(actions, e.chosen.action())) |k| try out.append(f.arena, .{ .action = k, .event = null });
    for (global) |name| if (named(actions, name)) |k| try out.append(f.arena, .{ .action = k, .event = null });
    for (activations) |a| if (a.kind == .action) if (named(actions, a.action)) |k| try out.append(f.arena, .{ .action = k, .event = null });
    f.fired.clearRetainingCapacity();
    f.dispatched = true;
    // The debug server hears each (#943) and keeps the list (#946).
    if (f.debug) |d| d.seeActions(@backingInt(f.window_id), f.serial, actions);
    if (f.debug) |d| for (out.items) |h| d.note(.{ .action = .{ .window = @backingInt(f.window_id), .name = actions[h.action].name } });
    return out.items;
}

/// #1134: the actions of a part of the frame (a component's): the
/// shortcuts pressed while the key went to a widget among `nodes` (the
/// part's semantic nodes, built already), and those fired by name
/// (`Frame.fire`: a menu, the palette). Each is taken: a key from the
/// app's later `dispatch` (`Frame.taken_keys`), a fire from `fired`, so
/// the nearest scope hears it alone. A part built inside another takes
/// first: its dispatch runs before the outer's.
pub fn dispatchWithin(f: *Ui.Frame, actions: []const Action, nodes: []const semantics.Node) error{OutOfMemory}![]const Heard {
    var out: std.ArrayList(Heard) = .empty;
    if (f.dispatched) return out.items;
    for (f.events, 0..) |e, n| if (e == .key and !fieldKeeps(f, n, e.key) and !f.keysKept(n) and std.mem.indexOfScalar(usize, f.taken_keys.items, n) == null and !composingAt(f, n)) {
        const to = if (f.targets.len == f.events.len) f.targets[n] else if (f.input) |i| i.focused else Id.none;
        if (to == .none) continue;
        const inside = for (nodes) |node| {
            if (node.id == to) break true;
        } else false;
        if (!inside) continue;
        for (actions, 0..) |a, k| if (a.enabled) if (a.shortcut) |s| if (s.matches(e.key)) {
            try out.append(f.arena, .{ .action = k, .event = n });
            try f.taken_keys.append(f.arena, n);
            break;
        };
    };
    var i: usize = 0;
    while (i < f.fired.items.len) {
        if (named(actions, f.fired.items[i])) |k| {
            try out.append(f.arena, .{ .action = k, .event = null });
            _ = f.fired.orderedRemove(i);
        } else i += 1;
    }
    return out.items;
}

/// #1138: whether an input method was composing when event `n` came:
/// its keys are the preedit's, no shortcut's.
fn composingAt(f: *const Ui.Frame, n: usize) bool {
    var on = f.composing;
    for (f.events[0..n]) |e| switch (e) {
        .preedit => |p| on = p.len > 0,
        .text => on = false,
        else => {},
    };
    return on;
}

/// The enabled action named `name`; null for none.
fn named(actions: []const Action, name: []const u8) ?usize {
    for (actions, 0..) |a, k| if (a.enabled and std.mem.eql(u8, a.name, name)) return k;
    return null;
}

/// #1138: the key carrying `k` on a US layout, by the code key events
/// carry: evdev's on Linux, a scancode (set 1, the same numbers) on
/// Windows. Letters and digits only.
// ponytail: macOS's virtual key codes differ; a table of theirs with E9.
fn physical(k: Key) ?u32 {
    const letters = [26]u8{ 30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44 };
    const i = @backingInt(k);
    const a = @backingInt(Key.a);
    const zero = @backingInt(Key.@"0");
    if (i >= a and i < a + 26) return letters[i - a];
    if (i == zero) return 11;
    if (i > zero and i <= zero + 9) return 1 + (i - zero) + 0;
    return null;
}

/// The modifiers a shortcut is told apart by: locks aside.
fn held(m: Mods) Mods {
    return .{ .shift = m.shift, .ctrl = m.ctrl, .alt = m.alt, .super = m.super };
}

/// Whether key event `n` went to a text field that uses it: typing and
/// editing keys (text_input.zig, text_area.zig, number.zig).
fn fieldKeeps(f: *const Ui.Frame, n: usize, e: Event.Key) bool {
    const to = if (f.targets.len == f.events.len) f.targets[n] else if (f.input) |i| i.focused else Id.none;
    if (to == .none) return false;
    const node = for (f.semantics.nodes.items) |node| {
        if (node.id == to) break node;
    } else return false;
    switch (node.role) {
        .text_input, .password_input, .search_input, .document, .spinbutton => {},
        else => return false,
    }
    const m = e.mods;
    if (m.alt or m.super) return false;
    if (m.ctrl) return switch (e.sym) {
        .a, .c, .x, .v, .left, .right, .up, .down, .home, .end, .backspace, .delete, .enter => true,
        // Undo and redo only where it can edit: a read-only text leaves
        // them to the app's own history.
        .z, .y => !node.state.read_only,
        // A text area moves by pages with Ctrl held too; one-line fields leave them.
        .page_up, .page_down => node.state.multiline,
        else => false,
    };
    return switch (e.sym) {
        .escape, .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => false,
        .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20, .f21, .f22, .f23, .f24 => false,
        else => true,
    };
}

/// A key as menus name it: "S", "F3", "Page Down", "Num +".
pub fn keyName(k: Key) []const u8 {
    return switch (k) {
        .unknown => "?",
        .escape => "Esc",
        .alt_gr => "AltGr",
        .enter => "Enter",
        .tab => "Tab",
        .backspace => "Backspace",
        .insert => "Insert",
        .delete => "Delete",
        .home => "Home",
        .end => "End",
        .page_up => "Page Up",
        .page_down => "Page Down",
        .left => "Left",
        .right => "Right",
        .up => "Up",
        .down => "Down",
        .space => "Space",
        .minus => "-",
        .equal => "=",
        .bracket_left => "[",
        .bracket_right => "]",
        .backslash => "\\",
        .semicolon => ";",
        .apostrophe => "'",
        .grave => "`",
        .comma => ",",
        .period => ".",
        .slash => "/",
        .menu => "Menu",
        .print => "Print",
        .pause => "Pause",
        .kp_add => "Num +",
        .kp_subtract => "Num -",
        .kp_multiply => "Num *",
        .kp_divide => "Num /",
        .kp_decimal => "Num .",
        .kp_enter => "Num Enter",
        .kp_equal => "Num =",
        inline .kp_0, .kp_1, .kp_2, .kp_3, .kp_4, .kp_5, .kp_6, .kp_7, .kp_8, .kp_9 => |d| "Num " ++ @tagName(d)[3..],
        inline else => |c| comptime upper(@tagName(c)),
    };
}

/// `name` with its first letter a capital ("f3" is "F3"; modifier and
/// lock keys keep their names, as a shortcut never ends in one).
fn upper(comptime name: []const u8) []const u8 {
    comptime {
        var b: [name.len]u8 = name[0..name.len].*;
        b[0] = std.ascii.toUpper(b[0]);
        const out = b;
        return &out;
    }
}

const testing = std.testing;
const t_ui = @import("../widgets/test_ui.zig");
const widgets = @import("../widgets/widgets.zig");

fn expectText(want: []const u8, s: Shortcut) !void {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(want, try std.fmt.bufPrint(&buf, "{f}", .{s}));
}

test "shortcuts read as menus show them" {
    try expectText("Ctrl+S", .ctrl(.s));
    try expectText("Ctrl+Shift+Z", .{ .key = .z, .mods = .{ .ctrl = true, .shift = true } });
    try expectText("F3", .{ .key = .f3 });
    try expectText("Alt+Enter", .{ .key = .enter, .mods = .{ .alt = true } });
    try expectText("Ctrl+Alt+Shift+Super+Page Down", .{ .key = .page_down, .mods = .{ .ctrl = true, .alt = true, .shift = true, .super = true } });
    try expectText("Ctrl+=", .ctrl(.equal));
    try expectText("Ctrl+1", .ctrl(.@"1"));
    try expectText("Num +", .{ .key = .kp_add });
    try expectText("Esc", .{ .key = .escape, .mods = .{ .caps_lock = true } }); // locks aren't keys
}

test "a shortcut matches its key with exactly its modifiers, locks aside, and not repeats" {
    const s: Shortcut = .ctrl(.s);
    try testing.expect(s.matches(.{ .sym = .s, .code = 0, .pressed = true, .mods = .{ .ctrl = true } }));
    try testing.expect(s.matches(.{ .sym = .s, .code = 0, .pressed = true, .mods = .{ .ctrl = true, .caps_lock = true, .num_lock = true } }));
    try testing.expect(!s.matches(.{ .sym = .s, .code = 0, .pressed = true, .mods = .{ .ctrl = true, .shift = true } }));
    try testing.expect(!s.matches(.{ .sym = .s, .code = 0, .pressed = true }));
    try testing.expect(!s.matches(.{ .sym = .s, .code = 0, .pressed = false, .mods = .{ .ctrl = true } }));
    try testing.expect(!s.matches(.{ .sym = .s, .code = 0, .pressed = true, .repeat = true, .mods = .{ .ctrl = true } }));
    try testing.expect(!s.matches(.{ .sym = .d, .code = 0, .pressed = true, .mods = .{ .ctrl = true } }));
}

const save = 0;
const bold = 1;
const find = 2;

fn testActions(dirty: bool) [3]Action {
    return .{
        .{ .name = "save", .label = "Save", .shortcut = .ctrl(.s), .enabled = dirty },
        .{ .name = "bold", .label = "Bold", .shortcut = .ctrl(.b), .checked = false },
        .{ .name = "find", .label = "Find Next", .shortcut = .{ .key = .f3 } },
    };
}

/// One frame with nothing but `dispatch`: the indices it gave.
fn shortcutsOnly(t: *t_ui.TestUi, acts: []const Action, out: *std.ArrayList(usize)) !void {
    var f = try t.frame(200, 100, 1);
    out.clearRetainingCapacity();
    try out.appendSlice(testing.allocator, try dispatch(&f, acts));
    try f.end();
}

test "a shortcut triggers its action once, a held key doesn't again, and a disabled action never" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var got: std.ArrayList(usize) = .empty;
    defer got.deinit(testing.allocator);
    var acts = testActions(true);

    t_ui.keyWith(&t.ui, .s, .{ .ctrl = true });
    t.ui.addEvent(.{ .key = .{ .sym = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = true, .repeat = true } });
    try shortcutsOnly(&t, &acts, &got);
    try testing.expectEqualSlices(usize, &.{save}, got.items);
    try shortcutsOnly(&t, &acts, &got);
    try testing.expectEqual(0, got.items.len);

    acts = testActions(false); // nothing to save
    t_ui.keyWith(&t.ui, .s, .{ .ctrl = true });
    t_ui.key(&t.ui, .f3);
    try shortcutsOnly(&t, &acts, &got);
    try testing.expectEqualSlices(usize, &.{find}, got.items);
}

test "dispatch gives what fired once: a second call gives nothing more" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const acts = testActions(true);
    t_ui.key(&t.ui, .f3);
    var f = try t.frame(200, 100, 1);
    try f.fire("bold");
    try f.fire("nothing by that name");
    try testing.expectEqualSlices(usize, &.{ find, bold }, try dispatch(&f, &acts));
    try testing.expectEqual(0, (try dispatch(&f, &acts)).len);
    try f.end();
}

const TextApp = struct {
    t: t_ui.TestUi = undefined,
    text: std.ArrayList(u8) = .empty,
    got: std.ArrayList(usize) = .empty,
    acts: []const Action,
    password: bool = false,
    area: bool = false,
    read_only: bool = false,

    fn frame(a: *TextApp) !void {
        var f = try a.t.frame(300, 100, 1);
        const r: @import("../render/DrawList.zig").Rect = .{ .x = 0, .y = 0, .w = 300, .h = 30 };
        if (a.area)
            _ = try widgets.textArea(&f, @src(), r, testing.allocator, &a.text, .{ .read_only = a.read_only })
        else
            _ = try widgets.textInput(&f, @src(), r, testing.allocator, &a.text, .{ .password = a.password });
        a.got.clearRetainingCapacity();
        try a.got.appendSlice(testing.allocator, try dispatch(&f, a.acts));
        try f.end();
    }

    fn deinit(a: *TextApp) void {
        a.text.deinit(testing.allocator);
        a.got.deinit(testing.allocator);
        a.t.deinit();
    }
};

test "a focused text field keeps the keys it uses; other shortcuts still fire" {
    const acts = [_]Action{
        .{ .name = "plain", .label = "Plain S", .shortcut = .{ .key = .s } },
        .{ .name = "copy", .label = "Copy", .shortcut = .ctrl(.c) },
        .{ .name = "save", .label = "Save", .shortcut = .ctrl(.s) },
        .{ .name = "find", .label = "Find Next", .shortcut = .{ .key = .f3 } },
        .{ .name = "left", .label = "Back", .shortcut = .{ .key = .left } },
    };
    var a: TextApp = .{ .acts = &acts };
    try a.t.init();
    defer a.deinit();
    try a.frame();
    t_ui.click(&a.t.ui, 10, 10); // focus the field
    try a.frame();
    try a.frame();

    t_ui.key(&a.t.ui, .s);
    t_ui.typeText(&a.t.ui, "s");
    t_ui.keyWith(&a.t.ui, .c, .{ .ctrl = true });
    t_ui.key(&a.t.ui, .left);
    try a.frame();
    try testing.expectEqualStrings("s", a.text.items);
    try testing.expectEqual(0, a.got.items.len);

    t_ui.keyWith(&a.t.ui, .s, .{ .ctrl = true });
    t_ui.key(&a.t.ui, .f3);
    try a.frame();
    try testing.expectEqualSlices(usize, &.{ 2, 3 }, a.got.items);

    // Focus gone from the field: the plain key is the action's again.
    a.t.ui.input.focused = .none;
    t_ui.key(&a.t.ui, .s);
    try a.frame();
    try testing.expectEqualSlices(usize, &.{0}, a.got.items);
}

test "a password field keeps the keys a text field keeps" {
    const acts = [_]Action{
        .{ .name = "plain", .label = "Plain S", .shortcut = .{ .key = .s } },
        .{ .name = "undo", .label = "Undo", .shortcut = .ctrl(.z) },
    };
    var a: TextApp = .{ .acts = &acts, .password = true };
    try a.t.init();
    defer a.deinit();
    try a.frame();
    t_ui.click(&a.t.ui, 10, 10);
    try a.frame();
    t_ui.key(&a.t.ui, .s);
    t_ui.typeText(&a.t.ui, "s");
    t_ui.keyWith(&a.t.ui, .z, .{ .ctrl = true });
    try a.frame();
    try testing.expectEqualStrings("s", a.text.items);
    try testing.expectEqual(0, a.got.items.len);
}

test "#837 review: Ctrl+Z and Ctrl+Shift+Z on a read-only text area reach the app's actions" {
    const acts = [_]Action{
        .{ .name = "undo", .label = "Undo", .shortcut = .ctrl(.z) },
        .{ .name = "redo", .label = "Redo", .shortcut = .{ .key = .z, .mods = .{ .ctrl = true, .shift = true } } },
    };
    for ([_]bool{ true, false }) |read_only| {
        var a: TextApp = .{ .acts = &acts, .area = true, .read_only = read_only };
        try a.t.init();
        defer a.deinit();
        try a.text.appendSlice(testing.allocator, "text");
        try a.frame();
        t_ui.click(&a.t.ui, 10, 10);
        try a.frame();
        t_ui.keyWith(&a.t.ui, .z, .{ .ctrl = true });
        t_ui.keyWith(&a.t.ui, .z, .{ .ctrl = true, .shift = true });
        try a.frame();
        if (read_only)
            try testing.expectEqualSlices(usize, &.{ 0, 1 }, a.got.items)
        else
            try testing.expectEqual(0, a.got.items.len);
    }
}

test "Ctrl+Page Up and Down stay in a text area, which moves by them, and not in a one-line field" {
    const acts = [_]Action{
        .{ .name = "prev", .label = "Previous Tab", .shortcut = .ctrl(.page_up) },
        .{ .name = "next", .label = "Next Tab", .shortcut = .ctrl(.page_down) },
    };
    for ([_]bool{ true, false }) |area| {
        var a: TextApp = .{ .acts = &acts, .area = area };
        try a.t.init();
        defer a.deinit();
        try a.frame();
        t_ui.click(&a.t.ui, 10, 10);
        try a.frame();
        t_ui.keyWith(&a.t.ui, .page_up, .{ .ctrl = true });
        t_ui.keyWith(&a.t.ui, .page_down, .{ .ctrl = true });
        try a.frame();
        if (area)
            try testing.expectEqual(0, a.got.items.len)
        else
            try testing.expectEqualSlices(usize, &.{ 0, 1 }, a.got.items);
    }
}

test "the desktop's activation of an action by name runs it, unless disabled" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    f.activations = &.{
        .{ .kind = .action, .action = "find" },
        .{ .kind = .action, .action = "save" },
        .{ .kind = .activate },
    };
    const acts = testActions(false);
    try testing.expectEqualSlices(usize, &.{find}, try dispatch(&f, &acts));
    try f.end();
}

test "#809: a system-wide shortcut pressed runs its action by name, once a frame, unless disabled" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    f.global_shortcuts = &.{ "find", "save", "nope" };
    const acts = testActions(false);
    try testing.expectEqualSlices(usize, &.{find}, try dispatch(&f, &acts));
    try testing.expectEqual(0, (try dispatch(&f, &acts)).len);
    try f.end();
}

test "dispatch out of memory fails without firing or losing what fired" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const acts = testActions(true);
    var f = try t.frame(200, 100, 1);
    try f.fire("bold");
    const arena = f.arena;
    var failing: std.testing.FailingAllocator = .init(arena, .{ .fail_index = 0 });
    f.arena = failing.allocator();
    try testing.expectError(error.OutOfMemory, dispatch(&f, &acts));
    f.arena = arena;
    try testing.expectEqualSlices(usize, &.{bold}, try dispatch(&f, &acts));
    try f.end();
}

test "#1138: a primary modifier, a Russian layout's key by where it is, repeats only when asked, none while composing" {
    const save_key: Shortcut = .{ .key = .s, .primary = true };
    const ctrl: Mods = .{ .ctrl = true };
    if (builtin.os.tag != .macos) try std.testing.expect(save_key.matches(.{ .sym = .s, .code = 31, .mods = ctrl, .pressed = true }));
    // Cyrillic ы on the S key (evdev 31): Ctrl+S still.
    try std.testing.expect(save_key.matches(.{ .sym = .unknown, .code = 31, .mods = save_key.effective(), .pressed = true }));
    try std.testing.expect(!save_key.matches(.{ .sym = .unknown, .code = 32, .mods = save_key.effective(), .pressed = true }));
    // AltGr typing (no Ctrl or Alt said) never fires Ctrl+Alt+E.
    const euro: Shortcut = .{ .key = .e, .mods = .{ .ctrl = true, .alt = true } };
    try std.testing.expect(!euro.matches(.{ .sym = .e, .code = 18, .mods = .{}, .pressed = true }));
    // Repeats.
    const held_key: Event.Key = .{ .sym = .equal, .code = 13, .mods = ctrl, .pressed = true, .repeat = true };
    try std.testing.expect(!(Shortcut{ .key = .equal, .mods = ctrl }).matches(held_key));
    try std.testing.expect((Shortcut{ .key = .equal, .mods = ctrl, .repeat = true }).matches(held_key));
    // Composing: the key is the input method's.
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(10, 10, 1);
    defer f.end() catch {};
    var pe: Event.Preedit = .{ .len = 1 };
    pe.bytes[0] = 'k';
    const evs = [_]Event{ .{ .preedit = pe }, .{ .key = .{ .sym = .s, .code = 31, .mods = save_key.effective(), .pressed = true } } };
    f.events = &evs;
    const acts = [_]Action{.{ .name = "save", .label = "Save", .shortcut = save_key }};
    try std.testing.expectEqual(0, (try dispatchAt(&f, &acts)).len);
}
