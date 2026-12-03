// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The keyboard side of a Wayland seat (https://wayland.app/protocols/
//! wayland#wl_keyboard), after the wire: Window decodes wl_keyboard
//! events and hands them here, which turns them into `Event`s.
//!
//! - keymap: the layout, as XKB keymap text (`xkb.zig`);
//! - modifiers: which modifiers are down, latched or locked, and the
//!   group (layout) in use;
//! - key: a key went down or up; it becomes a key event named through
//!   the keymap, plus a text event when the key types something (not
//!   with Ctrl or Alt held: those are shortcuts);
//! - enter / leave: keyboard focus;
//! - repeat_info: how fast held keys repeat. Wayland leaves repeating to
//!   the client: `timeout` says when the next repeat is due and `tick`
//!   makes it.

const std = @import("std");
const xkb = @import("xkb.zig");
const keys = @import("../key.zig");
const event = @import("../event.zig");
const Event = event.Event;

const log = std.log.scoped(.wayland);

/// Largest keymap accepted; real ones are ~40 KiB.
pub const max_keymap_size = 4 << 20;

pub const Keyboard = struct {
    gpa: std.mem.Allocator,
    keymap: ?xkb.Keymap = null,
    /// Real modifier bits in effect (down, latched or locked).
    mods: u8 = 0,
    group: u32 = 0,
    /// Repeats per second (0: no repeat) and the wait before the first,
    /// in ms. Defaults until the compositor says (repeat_info).
    rate: i32 = 25,
    delay: i32 = 600,
    /// The key repeating (evdev code) and when it repeats next (ms).
    repeating: ?u32 = null,
    next_repeat: i64 = 0,

    pub fn init(gpa: std.mem.Allocator) Keyboard {
        return .{ .gpa = gpa };
    }

    pub fn deinit(kb: *Keyboard) void {
        if (kb.keymap) |*km| km.deinit();
    }

    /// Takes a new keymap (its text; a trailing NUL is ignored). One that
    /// can't be read leaves no keymap: keys arrive unnamed, without text.
    pub fn setKeymap(kb: *Keyboard, text: []const u8) void {
        const end = std.mem.indexOfScalar(u8, text, 0) orelse text.len;
        const parsed = xkb.Keymap.parse(kb.gpa, text[0..end]) catch |err| {
            if (kb.keymap != null) {
                log.warn("new keymap not read ({t}): keeping the last one", .{err});
            } else {
                log.warn("keymap not read ({t}): keys come without names or text", .{err});
            }
            return;
        };
        if (kb.keymap) |*km| km.deinit();
        kb.keymap = parsed;
    }

    pub fn modifiers(kb: *Keyboard, depressed: u32, latched: u32, locked: u32, group: u32) void {
        kb.mods = @truncate(depressed | latched | locked);
        kb.group = group;
    }

    pub fn repeatInfo(kb: *Keyboard, rate: i32, delay: i32) void {
        kb.rate = std.math.clamp(rate, 0, 1000); // at most one a millisecond
        kb.delay = @max(0, delay);
    }

    pub fn enter(kb: *Keyboard, q: *event.Queue) void {
        kb.repeating = null;
        q.push(.keyboard_enter);
    }

    pub fn leave(kb: *Keyboard, q: *event.Queue) void {
        kb.repeating = null;
        q.push(.keyboard_leave);
    }

    /// Key `code` (evdev) went down or up at `now` (ms, monotonic).
    pub fn key(kb: *Keyboard, q: *event.Queue, code: u32, pressed: bool, now: i64) void {
        kb.emit(q, code, pressed, false);
        if (pressed) {
            if (kb.rate > 0 and !kb.isModifier(code)) {
                kb.repeating = code;
                kb.next_repeat = now + kb.delay;
            }
        } else if (kb.repeating == code) {
            kb.repeating = null;
        }
    }

    /// Milliseconds from `now` until the next repeat, null if none.
    pub fn timeout(kb: *const Keyboard, now: i64) ?i64 {
        if (kb.repeating == null or kb.rate <= 0) return null;
        return @max(0, kb.next_repeat - now);
    }

    /// Makes the repeat due at `now`, if any; true if it did.
    pub fn tick(kb: *Keyboard, q: *event.Queue, now: i64) bool {
        const code = kb.repeating orelse return false;
        if (kb.rate <= 0 or now < kb.next_repeat) return false;
        kb.emit(q, code, true, true);
        // One repeat however late: no burst after a slow frame.
        kb.next_repeat = now + @max(1, @divTrunc(1000, kb.rate));
        return true;
    }

    /// Pushes the key event for `code`, and on a press its text.
    fn emit(kb: *const Keyboard, q: *event.Queue, code: u32, pressed: bool, repeat: bool) void {
        const keycode = code +| 8; // XKB keycodes are evdev's plus 8
        const km = if (kb.keymap) |*m| m else {
            q.push(.{ .key = .{ .code = code, .mods = standardMods(kb.mods), .pressed = pressed, .repeat = repeat } });
            return;
        };
        const mods = km.modsOf(kb.mods);
        q.push(.{ .key = .{ .key = km.keyOf(keycode, kb.group), .code = code, .mods = mods, .pressed = pressed, .repeat = repeat } });
        if (!pressed or mods.ctrl or mods.alt or mods.super) return; // shortcuts
        const cp = km.symbol(keycode, kb.mods, kb.group).cp;
        // Nothing, or a control character (C0, DEL, C1).
        // ponytail: dead keys (dead_acute...) and Compose sequences type
        // nothing: combining them needs a Compose table, or
        // text-input-v3 (IME), which does it for us.
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return; // surrogates
        q.push(.{ .text = .init(buf[0..n]) });
    }

    /// Modifier keys (and AltGr, Caps Lock...) don't repeat.
    // ponytail: XKB marks repeating keys per key (`repeat=`) in xkb_compat
    // and xkb_symbols; this goes by keysym instead.
    fn isModifier(kb: *const Keyboard, code: u32) bool {
        const km = if (kb.keymap) |*m| m else return false;
        const ks = km.symbol(code +| 8, 0, kb.group).keysym;
        return (ks >= 0xffe1 and ks <= 0xffee) or (ks >= 0xfe01 and ks <= 0xfe13) or ks == 0xff7e or ks == 0xff7f or ks == 0xff14;
    }
};

/// Modifier bits as almost every keymap has them, for when there is none.
fn standardMods(mods: u8) keys.Mods {
    return .{
        .shift = mods & 1 != 0,
        .caps_lock = mods & 2 != 0,
        .ctrl = mods & 4 != 0,
        .alt = mods & 8 != 0,
        .num_lock = mods & 16 != 0,
        .super = mods & 64 != 0,
    };
}

const testing = std.testing;
const sample = @embedFile("testdata/us_ru.xkb");

// evdev codes (the keymap's keycodes minus 8).
const code_a = 30;
const code_1 = 2;
const code_shift = 42;

fn keyboard() Keyboard {
    var kb: Keyboard = .init(testing.allocator);
    kb.setKeymap(sample ++ "\x00"); // compositors send a NUL-terminated string
    return kb;
}

fn expectKey(q: *event.Queue, k: keys.Key, code: u32, mods: keys.Mods, pressed: bool, repeat: bool) !void {
    try testing.expectEqual(Event{ .key = .{ .key = k, .code = code, .mods = mods, .pressed = pressed, .repeat = repeat } }, q.pop().?);
}

fn expectText(q: *event.Queue, text: []const u8) !void {
    try testing.expectEqualStrings(text, q.pop().?.text.slice());
}

test "a key press is a named key, then the text it types" {
    var kb = keyboard();
    defer kb.deinit();
    var q: event.Queue = .{};
    kb.key(&q, code_a, true, 0);
    try expectKey(&q, .a, code_a, .{}, true, false);
    try expectText(&q, "a");
    kb.key(&q, code_a, false, 10);
    try expectKey(&q, .a, code_a, .{}, false, false); // no text on release
    try testing.expectEqual(null, q.pop());
}

test "modifiers pick the level and come with the key; shortcuts type nothing" {
    var kb = keyboard();
    defer kb.deinit();
    var q: event.Queue = .{};
    kb.modifiers(1, 0, 0, 0); // Shift down
    kb.key(&q, code_1, true, 0);
    try expectKey(&q, .@"1", code_1, .{ .shift = true }, true, false);
    try expectText(&q, "!");
    kb.modifiers(0, 0, 2, 0); // Caps Lock locked
    kb.key(&q, code_a, true, 0);
    try expectKey(&q, .a, code_a, .{ .caps_lock = true }, true, false);
    try expectText(&q, "A");
    kb.modifiers(4, 0, 0, 0); // Control
    kb.key(&q, code_a, true, 0);
    try expectKey(&q, .a, code_a, .{ .ctrl = true }, true, false);
    kb.modifiers(8, 0, 0, 0); // Mod1: Alt
    kb.key(&q, code_a, true, 0);
    try expectKey(&q, .a, code_a, .{ .alt = true }, true, false);
    try testing.expectEqual(null, q.pop());
}

test "the second layout types its letters, keys keep their names" {
    var kb = keyboard();
    defer kb.deinit();
    var q: event.Queue = .{};
    kb.modifiers(0, 0, 0, 1);
    kb.key(&q, code_a, true, 0);
    try expectKey(&q, .a, code_a, .{}, true, false);
    try expectText(&q, "ф");
}

test "a held key repeats after the delay, at the rate, until released" {
    var kb = keyboard();
    defer kb.deinit();
    var q: event.Queue = .{};
    kb.repeatInfo(25, 600); // every 40 ms after 600
    kb.key(&q, code_a, true, 1000);
    while (q.pop()) |_| {}
    try testing.expectEqual(600, kb.timeout(1000));
    try testing.expect(!kb.tick(&q, 1599));
    try testing.expectEqual(1, kb.timeout(1599));
    try testing.expect(kb.tick(&q, 1600));
    try expectKey(&q, .a, code_a, .{}, true, true);
    try expectText(&q, "a");
    try testing.expectEqual(40, kb.timeout(1600));
    // Late (the app was busy): one repeat, the next a full interval on.
    try testing.expect(kb.tick(&q, 2000));
    try testing.expectEqual(40, kb.timeout(2000));
    kb.key(&q, code_a, false, 2010);
    try testing.expectEqual(null, kb.timeout(2010));
}

test "modifiers don't repeat; a new key takes over; rate 0 turns repeat off" {
    var kb = keyboard();
    defer kb.deinit();
    var q: event.Queue = .{};
    kb.key(&q, code_shift, true, 0);
    try testing.expectEqual(null, kb.timeout(0));
    kb.key(&q, code_a, true, 0);
    kb.key(&q, code_1, true, 100); // now 1 repeats
    kb.key(&q, code_a, false, 200); // releasing a doesn't stop it
    try testing.expectEqual(500, kb.timeout(200));
    kb.repeatInfo(0, 600);
    try testing.expectEqual(null, kb.timeout(200));
}

test "focus: enter and leave are events; leaving stops repeat" {
    var kb = keyboard();
    defer kb.deinit();
    var q: event.Queue = .{};
    kb.enter(&q);
    try testing.expectEqual(Event.keyboard_enter, q.pop().?);
    kb.key(&q, code_a, true, 0);
    while (q.pop()) |_| {}
    kb.leave(&q);
    try testing.expectEqual(Event.keyboard_leave, q.pop().?);
    try testing.expectEqual(null, kb.timeout(0));
}

test "without a keymap keys come unnamed, with standard modifier bits" {
    var kb: Keyboard = .init(testing.allocator);
    defer kb.deinit();
    kb.setKeymap("not a keymap");
    try testing.expectEqual(null, kb.keymap);
    var q: event.Queue = .{};
    kb.modifiers(4 | 1, 0, 0, 0);
    kb.key(&q, code_a, true, 0);
    try expectKey(&q, .unknown, code_a, .{ .ctrl = true, .shift = true }, true, false);
    try testing.expectEqual(null, q.pop());
}

test "a repeat rate above 1000 can't make a busy loop" {
    var kb = keyboard();
    defer kb.deinit();
    var q: event.Queue = .{};
    kb.repeatInfo(5000, 0);
    kb.key(&q, code_a, true, 0);
    try testing.expect(kb.tick(&q, 0));
    try testing.expect(kb.timeout(0).? >= 1);
}

test "Super shortcuts type nothing; a bad keymap update keeps the old one" {
    var kb = keyboard();
    defer kb.deinit();
    var q: event.Queue = .{};
    kb.modifiers(64, 0, 0, 0); // Mod4: Super
    kb.key(&q, code_a, true, 0);
    try expectKey(&q, .a, code_a, .{ .super = true }, true, false);
    try testing.expectEqual(null, q.pop());
    kb.setKeymap("garbage");
    try testing.expect(kb.keymap != null);
}
