// SPDX-License-Identifier: MIT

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
//! - dead keys (dead_keys.zig): a dead key types nothing and waits; the
//!   next key that types puts the accent on its letter (é), or types the
//!   accent alone after space or the dead key again, or the accent and
//!   then its own text when no such letter exists. Modifier keys keep it
//!   waiting; shortcuts and keys that type nothing (arrows) drop it.
//! - Compose (compose.zig): the `Multi_key` key, then keys that name a
//!   character in the user's Compose file (`o` `c` types ©); an unknown
//!   sequence types nothing. The file is read the first time Compose is
//!   pressed. Modifier keys keep it going; shortcuts and keys that type
//!   nothing (arrows) end it.
//! - repeat_info: how fast held keys repeat. Wayland leaves repeating to
//!   the client: `timeout` says when the next repeat is due and `tick`
//!   makes it.

const std = @import("std");
const xkb = @import("xkb.zig");
const dead_keys = @import("dead_keys.zig");
const compose_file = @import("compose.zig");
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
    /// A dead key pressed, waiting for the next key that types.
    dead: ?*const dead_keys.DeadKey = null,
    /// Compose sequences; null until Compose is first pressed.
    compose: ?compose_file.Table = null,
    /// Where they are read from (set by the app; see `Window.setComposeEnv`).
    compose_env: compose_file.Env = .{},
    /// Keysyms typed since Compose, while composing.
    composing: ?struct { keysyms: [compose_file.max_keys]u32 = undefined, len: usize = 0 } = null,

    pub fn init(gpa: std.mem.Allocator) Keyboard {
        return .{ .gpa = gpa };
    }

    pub fn deinit(kb: *Keyboard) void {
        if (kb.keymap) |*km| km.deinit();
        if (kb.compose) |*t| t.deinit(kb.gpa);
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

    /// Takes a keymap read elsewhere (X11's, `x11/xkb.zig`), the last one
    /// freed.
    pub fn useKeymap(kb: *Keyboard, km: xkb.Keymap) void {
        if (kb.keymap) |*old| old.deinit();
        kb.keymap = km;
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
        kb.dead = null;
        kb.composing = null;
        q.push(.keyboard_enter);
    }

    pub fn leave(kb: *Keyboard, q: *event.Queue) void {
        kb.repeating = null;
        kb.dead = null;
        kb.composing = null;
        // Released elsewhere, maybe: a button on the way back mustn't
        // carry them before the compositor says again.
        kb.mods = 0;
        q.push(.keyboard_leave);
    }

    /// Key `code` (evdev) went down or up at `now` (ms, monotonic).
    pub fn key(kb: *Keyboard, q: *event.Queue, code: u32, pressed: bool, now: i64) void {
        kb.emit(q, code, pressed, false);
        if (pressed) {
            if (kb.rate > 0 and kb.repeats(code)) {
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

    /// The modifiers held now, as key events carry them: for pointer
    /// buttons, which come without.
    pub fn currentMods(kb: *const Keyboard) keys.Mods {
        return kb.modsOf(kb.mods);
    }

    /// Real modifier bits `mods` (an X11 pointer event's) as named
    /// modifiers, through the keymap.
    pub fn modsOf(kb: *const Keyboard, mods: u8) keys.Mods {
        return if (kb.keymap) |*m| m.modsOf(mods) else standardMods(mods);
    }

    /// The keysym evdev `code` gives with real modifier bits `mods` in
    /// `group` (an X key event's state: input methods over D-Bus take
    /// keysyms, #937); 0 without a keymap or for none.
    pub fn keysymOf(kb: *const Keyboard, code: u32, mods: u8, group: u32) u32 {
        const km = if (kb.keymap) |*m| m else return 0;
        return km.symbol(code +| 8, mods, group).keysym;
    }

    /// Pushes the key event for `code`, and on a press its text.
    fn emit(kb: *Keyboard, q: *event.Queue, code: u32, pressed: bool, repeat: bool) void {
        const keycode = code +| 8; // XKB keycodes are evdev's plus 8
        const km = if (kb.keymap) |*m| m else {
            q.push(.{ .key = .{ .code = code, .mods = standardMods(kb.mods), .pressed = pressed, .repeat = repeat } });
            return;
        };
        const mods = km.modsOf(kb.mods);
        q.push(.{ .key = .{ .sym = km.keyOf(keycode, kb.group), .code = code, .mods = mods, .pressed = pressed, .repeat = repeat } });
        if (!pressed) return;
        if (mods.ctrl or mods.alt or mods.super) { // shortcuts
            kb.dead = null;
            kb.composing = null;
            return;
        }
        const sym = km.symbol(keycode, kb.mods, kb.group);
        if (sym.keysym == compose_file.multi_key) {
            kb.dead = null;
            kb.composing = .{};
            if (kb.compose == null) kb.compose = compose_file.load(kb.gpa, kb.compose_env) catch |err| {
                log.warn("compose: sequences not read ({t})", .{err});
                kb.composing = null;
                return;
            };
            // No sequences (no Compose file found): the next key types.
            if (kb.compose.?.entries.items.len == 0) kb.composing = null;
            return;
        }
        if (kb.composing != null) return kb.composeWith(q, code, sym);
        if (dead_keys.find(sym.keysym)) |d| {
            if (kb.dead) |waiting| { // the same dead key twice, or another
                kb.dead = if (waiting == d) null else d;
                typeText(q, &.{waiting.spacing});
            } else kb.dead = d;
            return;
        }
        const cp = sym.cp;
        // Nothing, or a control character (C0, DEL, C1).
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) {
            if (!kb.isModifier(code)) kb.dead = null; // Shift keeps it waiting
            return;
        }
        const waiting = kb.dead orelse return typeText(q, &.{cp});
        kb.dead = null;
        if (cp == ' ') return typeText(q, &.{waiting.spacing});
        if (dead_keys.compose(waiting, cp)) |accented| return typeText(q, &.{accented});
        typeText(q, &.{ waiting.spacing, cp });
    }

    /// Adds a key to the sequence being composed: types its text when it
    /// completes one, waits when it may, ends it otherwise.
    fn composeWith(kb: *Keyboard, q: *event.Queue, code: u32, sym: keys.Sym) void {
        const seq = &kb.composing.?;
        const is_dead = sym.keysym >= 0xfe50 and sym.keysym <= 0xfe8f;
        if (sym.cp < 0x20 or (sym.cp >= 0x7f and sym.cp <= 0x9f)) if (!is_dead) {
            if (!kb.isModifier(code)) kb.composing = null; // an arrow, Escape...
            return;
        };
        if (seq.len == seq.keysyms.len) {
            kb.composing = null;
            return;
        }
        seq.keysyms[seq.len] = sym.keysym;
        seq.len += 1;
        switch (kb.compose.?.lookup(seq.keysyms[0..seq.len])) {
            .prefix => {},
            .text => |t| {
                kb.composing = null;
                q.pushText(t);
            },
            .none => {
                log.debug("compose: no sequence for {d} keys", .{seq.len});
                kb.composing = null;
            },
        }
    }

    /// Whether `code` repeats when held: as the keymap says (`repeat=`),
    /// else every key but modifiers.
    fn repeats(kb: *const Keyboard, code: u32) bool {
        if (kb.keymap) |*km| if (km.repeats(code +| 8)) |r| return r;
        return !kb.isModifier(code);
    }

    /// Modifier keys (Shift, AltGr, Caps Lock...), by keysym: they don't
    /// drop a waiting dead key, and repeat only if the keymap says so.
    fn isModifier(kb: *const Keyboard, code: u32) bool {
        const km = if (kb.keymap) |*m| m else return false;
        const ks = km.symbol(code +| 8, 0, kb.group).keysym;
        return (ks >= 0xffe1 and ks <= 0xffee) or (ks >= 0xfe01 and ks <= 0xfe13) or ks == 0xff7e or ks == 0xff7f or ks == 0xff14;
    }
};

/// Pushes `cps` as one text event (surrogates are skipped).
fn typeText(q: *event.Queue, cps: []const u21) void {
    var buf: [8]u8 = undefined;
    var n: usize = 0;
    for (cps) |cp| n += std.unicode.utf8Encode(cp, buf[n..]) catch 0;
    if (n > 0) q.push(.{ .text = .init(buf[0..n]) });
}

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
    try testing.expectEqual(Event{ .key = .{ .sym = k, .code = code, .mods = mods, .pressed = pressed, .repeat = repeat } }, q.pop().?);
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

test "keysymOf: a key's keysym at its modifiers, without a keymap none" {
    var kb = keyboard();
    defer kb.deinit();
    try testing.expectEqual(@as(u32, 'a'), kb.keysymOf(code_a, 0, 0));
    try testing.expectEqual(@as(u32, 'A'), kb.keysymOf(code_a, 1, 0));
    try testing.expectEqual(@as(u32, '!'), kb.keysymOf(code_1, 1, 0));
    var none: Keyboard = .init(testing.allocator);
    try testing.expectEqual(@as(u32, 0), none.keysymOf(code_a, 0, 0));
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

test "leaving forgets the modifiers held: a click after coming back has none" {
    var kb = keyboard();
    defer kb.deinit();
    var q: event.Queue = .{};
    kb.modifiers(1, 0, 0, 0); // Shift
    try testing.expect(kb.currentMods().shift);
    kb.leave(&q);
    try testing.expect(!kb.currentMods().shift);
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
    testing.log_level = .err; // its warnings are expected (#606)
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
    testing.log_level = .err; // its warnings are expected (#606)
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

// The dead-key keymap (testdata/us_intl.xkb), evdev codes.
const intl_6 = 7; // 6, Shift: dead_circumflex
const intl_q = 16;
const intl_e = 18;
const intl_a = 30;
const intl_quote = 40; // dead_acute, Shift: dead_diaeresis
const intl_space = 57;
const intl_left = 105;

fn intlKeyboard() Keyboard {
    var kb: Keyboard = .init(testing.allocator);
    kb.setKeymap(@embedFile("testdata/us_intl.xkb"));
    return kb;
}

/// Presses and releases `code`; returns the text it typed (into `buf`).
fn typed(kb: *Keyboard, code: u32, buf: []u8) []const u8 {
    var q: event.Queue = .{};
    kb.key(&q, code, true, 0);
    kb.key(&q, code, false, 0);
    var n: usize = 0;
    while (q.pop()) |e| if (e == .text) {
        const t = e.text.slice();
        @memcpy(buf[n..][0..t.len], t);
        n += t.len;
    };
    return buf[0..n];
}

test "a dead key types nothing, then the letter with its accent" {
    var kb = intlKeyboard();
    defer kb.deinit();
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("", typed(&kb, intl_quote, &buf));
    try testing.expectEqualStrings("\u{e9}", typed(&kb, intl_e, &buf)); // é
    try testing.expectEqualStrings("e", typed(&kb, intl_e, &buf)); // used up
    kb.modifiers(1, 0, 0, 0); // Shift: dead_circumflex, then capitals
    try testing.expectEqualStrings("", typed(&kb, intl_6, &buf));
    try testing.expectEqualStrings("\u{ca}", typed(&kb, intl_e, &buf)); // Ê
    try testing.expectEqualStrings("", typed(&kb, intl_quote, &buf)); // dead_diaeresis
    kb.modifiers(0, 0, 0, 0);
    try testing.expectEqualStrings("\u{e4}", typed(&kb, intl_a, &buf)); // ä
}

test "a dead key then space, or itself again, types the accent" {
    var kb = intlKeyboard();
    defer kb.deinit();
    var buf: [16]u8 = undefined;
    _ = typed(&kb, intl_quote, &buf);
    try testing.expectEqualStrings("\u{b4}", typed(&kb, intl_space, &buf)); // ´
    _ = typed(&kb, intl_quote, &buf);
    try testing.expectEqualStrings("\u{b4}", typed(&kb, intl_quote, &buf));
    try testing.expectEqualStrings("a", typed(&kb, intl_a, &buf)); // nothing pending
}

test "a letter the accent doesn't go on types both; keys that type nothing cancel" {
    var kb = intlKeyboard();
    defer kb.deinit();
    var buf: [16]u8 = undefined;
    _ = typed(&kb, intl_quote, &buf);
    try testing.expectEqualStrings("\u{b4}q", typed(&kb, intl_q, &buf));
    _ = typed(&kb, intl_quote, &buf);
    _ = typed(&kb, intl_left, &buf);
    try testing.expectEqualStrings("e", typed(&kb, intl_e, &buf));
    // A modifier pressed in between keeps it pending (Shift for capitals).
    _ = typed(&kb, intl_quote, &buf);
    var q: event.Queue = .{};
    kb.key(&q, 42, true, 0); // Shift_L
    kb.modifiers(1, 0, 0, 0);
    try testing.expectEqualStrings("\u{c9}", typed(&kb, intl_e, &buf)); // É
    kb.modifiers(0, 0, 0, 0);
    // A shortcut in between cancels it, and types nothing itself.
    _ = typed(&kb, intl_quote, &buf);
    kb.modifiers(4, 0, 0, 0); // Control
    try testing.expectEqualStrings("", typed(&kb, intl_a, &buf));
    kb.modifiers(0, 0, 0, 0);
    try testing.expectEqualStrings("e", typed(&kb, intl_e, &buf));
}

test "losing focus forgets a pending dead key" {
    var kb = intlKeyboard();
    defer kb.deinit();
    var buf: [16]u8 = undefined;
    var q: event.Queue = .{};
    _ = typed(&kb, intl_quote, &buf);
    kb.leave(&q);
    kb.enter(&q);
    try testing.expectEqualStrings("e", typed(&kb, intl_e, &buf));
}

test "the keymap says which keys repeat; without a word, modifiers don't" {
    var kb: Keyboard = .init(testing.allocator);
    defer kb.deinit();
    kb.setKeymap(@embedFile("testdata/repeat.xkb"));
    var q: event.Queue = .{};
    kb.key(&q, 16, true, 0); // q: repeat= No
    try testing.expectEqual(null, kb.timeout(0));
    kb.key(&q, 16, false, 0);
    kb.key(&q, 58, true, 0); // Caps_Lock: its interpretation says repeat= True
    try testing.expect(kb.timeout(0) != null);
    kb.key(&q, 58, false, 0);
    kb.key(&q, 2, true, 0); // 1: nothing said, not a modifier
    try testing.expect(kb.timeout(0) != null);
}

const intl_o = 24;
const intl_c = 46;
const intl_compose = 100; // Multi_key

fn composeKeyboard() !Keyboard {
    var kb = intlKeyboard();
    kb.compose = .{};
    try kb.compose.?.parse(testing.allocator,
        \\<Multi_key> <o> <c> : "©"
        \\<Multi_key> <e> <e> <e> : "ə"
    , null);
    return kb;
}

test "Compose then a known sequence types its result; an unknown one types nothing" {
    var kb = try composeKeyboard();
    defer kb.deinit();
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("", typed(&kb, intl_compose, &buf));
    try testing.expectEqualStrings("", typed(&kb, intl_o, &buf));
    try testing.expectEqualStrings("©", typed(&kb, intl_c, &buf));
    try testing.expectEqualStrings("o", typed(&kb, intl_o, &buf)); // composing is over

    _ = typed(&kb, intl_compose, &buf);
    try testing.expectEqualStrings("", typed(&kb, intl_o, &buf));
    try testing.expectEqualStrings("", typed(&kb, intl_o, &buf)); // "o o": no such sequence
    try testing.expectEqualStrings("a", typed(&kb, intl_a, &buf));

    // Shift doesn't end it; a key that types nothing (an arrow) does.
    _ = typed(&kb, intl_compose, &buf);
    _ = typed(&kb, intl_e, &buf);
    try testing.expectEqualStrings("", typed(&kb, 42, &buf)); // Shift_L
    _ = typed(&kb, intl_left, &buf);
    try testing.expectEqualStrings("e", typed(&kb, intl_e, &buf));
}

test "losing focus forgets a sequence being composed" {
    var kb = try composeKeyboard();
    defer kb.deinit();
    var buf: [16]u8 = undefined;
    var q: event.Queue = .{};
    _ = typed(&kb, intl_compose, &buf);
    _ = typed(&kb, intl_o, &buf);
    kb.leave(&q);
    kb.enter(&q);
    try testing.expectEqualStrings("c", typed(&kb, intl_c, &buf));
}

test "with no sequences, Compose doesn't swallow the next key" {
    var kb = intlKeyboard();
    defer kb.deinit();
    kb.compose = .{};
    var buf: [16]u8 = undefined;
    _ = typed(&kb, intl_compose, &buf);
    try testing.expectEqualStrings("a", typed(&kb, intl_a, &buf));
}
