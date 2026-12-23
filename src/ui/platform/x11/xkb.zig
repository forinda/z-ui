// SPDX-License-Identifier: MIT

//! The X Keyboard Extension as an X11 window uses it (The X Keyboard
//! Extension: Protocol Specification, version 1.0:
//! https://www.x.org/releases/X11R7.7/doc/kbproto/xkbproto.html, its
//! encoding in "Appendix C"), after xkbcommon's keymap-x11.c: the
//! requests a window sends (`useExtension`, `perClientFlags` asking for
//! detectable autorepeat, `selectEvents`, `getControls`, `getMap`) and
//! what it makes of the answers: GetMap's key types, keysyms and
//! modifier map read into the same `xkb.Keymap` Wayland's keymap text
//! gives (`parseMap`), GetControls' repeat delay, rate and per-key
//! repeat bits (`parseControls`), a StateNotify's modifiers and group
//! (`stateOf`).
//!
//! Everything the server sends is untrusted: every count and length is
//! checked against the reply before it's read, and what can't be read is
//! `Malformed` (the window then keeps the keymap it had).
//!
//! ponytail: actions, behaviours, explicit components and virtual
//! modifier maps aren't asked for (the server does what actions do);
//! virtual modifiers are bound by the modifier map's keysyms
//! (`xkb.bindModifiers`), as for Wayland's keymaps; group wrapping is
//! always wrap.
//!
//! Portable: no syscalls, so its tests run everywhere.

const std = @import("std");
const wire = @import("wire.zig");
const xkb = @import("../wayland/xkb.zig");
const key = @import("../key.zig");

/// XKB's minor opcodes zui sends.
pub const op = struct {
    pub const use_extension = 0;
    pub const select_events = 1;
    pub const get_controls = 6;
    pub const get_map = 8;
    pub const per_client_flags = 21;
};

/// XKB's event kinds (an XKB event's second byte).
pub const Kind = enum(u8) { new_keyboard = 0, map = 1, state = 2, controls = 3, _ };

/// The core keyboard, as XKB requests name it.
const use_core_kbd = 0x100;
/// GetMap's parts zui asks for: key types, keysyms, modifier map.
const map_parts = 0x7;
/// The XKB protocol version zui speaks.
pub const version = .{ 1, 0 };

/// What reading a reply fails with.
pub const Error = error{ Malformed, OutOfMemory };

/// UseExtension: 1.0, before any other XKB request.
pub fn useExtension(buf: *[8]u8, major: u8) []const u8 {
    var w = wire.Writer.begin(buf, major, op.use_extension);
    w.card16(version[0]);
    w.card16(version[1]);
    return w.finish(2) catch unreachable;
}

/// PerClientFlags asking for detectable autorepeat: a held key sends
/// presses without releases between, so zui repeats it itself.
pub fn perClientFlags(buf: *[28]u8, major: u8) []const u8 {
    var w = wire.Writer.begin(buf, major, op.per_client_flags);
    w.card16(use_core_kbd);
    w.skip(2);
    w.card32(1); // change: DetectableAutoRepeat
    w.card32(1); // value
    w.skip(12); // ctrlsToChange, autoCtrls, autoCtrlValues
    return w.finish(7) catch unreachable;
}

/// SelectEvents on the core keyboard: NewKeyboardNotify and MapNotify
/// (the keymap to read again), StateNotify for its modifiers and group
/// only, ControlsNotify for the repeat controls.
pub fn selectEvents(buf: *[32]u8, major: u8) []const u8 {
    var w = wire.Writer.begin(buf, major, op.select_events);
    w.card16(use_core_kbd);
    w.card16(0xf); // affectWhich: NewKeyboard, Map, State, Controls
    w.card16(0); // clear
    w.card16(0); // selectAll
    w.card16(map_parts); // affectMap
    w.card16(map_parts); // map
    // Details in the order of their bits.
    w.card16(0x7); // NewKeyboardNotify: keycodes, geometry, device id
    w.card16(0x7);
    w.card16(0xff); // StateNotify: the modifiers' and group's state, base, latch, lock
    w.card16(0xff);
    const ctrls = 1 | 1 << 30 | 1 << 31; // RepeatKeys, PerKeyRepeat, ControlsEnabled
    w.card32(ctrls);
    w.card32(ctrls);
    return w.finish(8) catch unreachable;
}

/// GetControls of the core keyboard.
pub fn getControls(buf: *[8]u8, major: u8) []const u8 {
    var w = wire.Writer.begin(buf, major, op.get_controls);
    w.card16(use_core_kbd);
    w.skip(2);
    return w.finish(2) catch unreachable;
}

/// GetMap of the core keyboard: every key type, keysym and modifier map
/// entry.
pub fn getMap(buf: *[28]u8, major: u8) []const u8 {
    var w = wire.Writer.begin(buf, major, op.get_map);
    w.card16(use_core_kbd);
    w.card16(map_parts); // full
    w.skip(20); // partial, and the ranges a partial map would name
    return w.finish(7) catch unreachable;
}

/// A reply's bytes, read in order; past the end is `Malformed`.
const Reader = struct {
    b: []const u8,
    at: usize,

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (r.b.len - r.at < n) return error.Malformed;
        defer r.at += n;
        return r.b[r.at..][0..n];
    }
    fn card8(r: *Reader) Error!u8 {
        return (try r.take(1))[0];
    }
    fn card16(r: *Reader) Error!u16 {
        return std.mem.readInt(u16, (try r.take(2))[0..2], .little);
    }
    fn card32(r: *Reader) Error!u32 {
        return std.mem.readInt(u32, (try r.take(4))[0..4], .little);
    }
    fn pad(r: *Reader) Error!void {
        _ = try r.take(wire.pad4(r.at) - r.at);
    }
};

/// The most key types a map may have (the format's own limit).
const max_types = 255;

/// Reads a GetMap reply (the whole of it) into a keymap: key types, each
/// key's keysyms and types per group, and the modifier map binding Alt,
/// Super and NumLock. `Malformed` for counts the bytes don't hold, parts
/// zui didn't ask for, more than 4 groups, a type index past the types,
/// keysyms not groups × width. Free it with `deinit`.
pub fn parseMap(gpa: std.mem.Allocator, reply: []const u8) Error!xkb.Keymap {
    if (reply.len < 40 or reply[0] != 1) return error.Malformed;
    const h = reply[0..40];
    const present = std.mem.readInt(u16, h[12..14], .little);
    const first_type = h[14];
    const n_types = h[15];
    const total_types = h[16];
    const first_sym = h[17];
    const total_syms = std.mem.readInt(u16, h[18..20], .little);
    const n_syms = h[20];
    const total_modmap = h[33];
    if (present != map_parts or first_type != 0 or n_types != total_types) return error.Malformed;
    if (@as(usize, first_sym) + n_syms > 256) return error.Malformed;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var r: Reader = .{ .b = reply, .at = 40 };

    const types = try a.alloc(xkb.Keymap.Type, n_types);
    var levels: [max_types]u8 = undefined;
    for (types, levels[0..n_types]) |*t, *lv| {
        const mask = try r.card8();
        _ = try r.take(3); // realMods, virtualMods: `mask` is their sum
        lv.* = try r.card8();
        const n_entries = try r.card8();
        const preserve = try r.card8() != 0;
        _ = try r.take(1);
        const entries = try r.take(@as(usize, n_entries) * 8);
        const kept = if (preserve) try r.take(@as(usize, n_entries) * 4) else &.{};
        const maps = try a.alloc(xkb.Keymap.Map, n_entries);
        var n: usize = 0;
        for (0..n_entries) |i| {
            const e = entries[i * 8 ..][0..8];
            // An inactive entry names an unbound virtual modifier; a level
            // past the type's is none it has.
            if (e[0] == 0 or e[2] >= lv.*) continue;
            maps[n] = .{ .mask = e[1] & mask, .level = e[2], .preserve = if (preserve) kept[i * 4] & mask else 0 };
            n += 1;
        }
        t.* = .{ .mask = mask, .maps = maps[0..n] };
    }

    const keys = try a.alloc(xkb.Keymap.KeyDef, xkb.max_keycode + 1);
    @memset(keys, .{});
    var syms_seen: usize = 0;
    for (0..n_syms) |i| {
        const k = &keys[first_sym + i];
        const kt = try r.take(4);
        const groups = (try r.card8()) & 0x0f;
        const width = try r.card8();
        const count = try r.card16();
        if (groups > xkb.max_groups or count != @as(u16, groups) * width) return error.Malformed;
        const values = try r.take(@as(usize, count) * 4);
        syms_seen += count;
        k.groups = groups;
        for (0..groups) |g| {
            if (kt[g] >= n_types) return error.Malformed;
            k.types[g] = kt[g];
            const shown = @min(width, levels[kt[g]], xkb.max_levels);
            k.widths[g] = shown;
            for (0..shown) |l| k.syms[g][l] = key.symOf(std.mem.readInt(u32, values[(g * width + l) * 4 ..][0..4], .little));
        }
    }
    if (syms_seen != total_syms) return error.Malformed;

    const modmap = try a.alloc(xkb.ModMapEntry, @as(usize, total_modmap) * 8);
    var n_mod: usize = 0;
    const pairs = try r.take(@as(usize, total_modmap) * 2);
    try r.pad();
    for (0..total_modmap) |i| {
        const code = pairs[i * 2];
        const mods = pairs[i * 2 + 1];
        for (0..8) |bit| if (mods & (@as(u8, 1) << @intCast(bit)) != 0) {
            modmap[n_mod] = .{ .real = @intCast(bit), .keycode = code };
            n_mod += 1;
        };
    }
    const bound = modmap[0..n_mod];
    return .{
        .arena = arena,
        .keys = keys,
        .types = types,
        .alt = xkb.bindModifiers(keys, bound, "Alt"),
        .super = xkb.bindModifiers(keys, bound, "Super"),
        .num_lock = xkb.bindModifiers(keys, bound, "NumLock"),
    };
}

/// The repeat controls of GetControls' reply.
pub const Controls = struct {
    /// Before a held key repeats, and between repeats, in ms.
    delay: u16,
    interval: u16,
    /// RepeatKeys on: held keys repeat at all.
    repeat_keys: bool,
    /// Which keys repeat, a bit per keycode.
    per_key: [32]u8,

    /// Repeats a second (0: none).
    pub fn rate(c: Controls) i32 {
        if (!c.repeat_keys or c.interval == 0) return 0;
        return @intCast(@max(1, 1000 / @as(u32, c.interval)));
    }

    /// Whether `keycode` repeats.
    pub fn repeats(c: *const Controls, keycode: u8) bool {
        return c.per_key[keycode / 8] & (@as(u8, 1) << @intCast(keycode % 8)) != 0;
    }
};

/// Reads GetControls' reply (92 bytes at least). `Malformed` when short.
pub fn parseControls(reply: []const u8) error{Malformed}!Controls {
    if (reply.len < 92 or reply[0] != 1) return error.Malformed;
    return .{
        .delay = std.mem.readInt(u16, reply[20..22], .little),
        .interval = std.mem.readInt(u16, reply[22..24], .little),
        .repeat_keys = std.mem.readInt(u32, reply[56..60], .little) & 1 != 0,
        .per_key = reply[60..92].*,
    };
}

/// Marks each key of `km` repeating or not as the controls say.
pub fn applyRepeats(km: *xkb.Keymap, c: *const Controls) void {
    for (km.keys[0..256], 0..) |*k, code| k.repeat = c.repeats(@intCast(code));
}

/// Whether PerClientFlags' reply granted detectable autorepeat.
pub fn detectable(reply: []const u8) bool {
    return reply.len >= 16 and std.mem.readInt(u32, reply[12..16], .little) & 1 != 0;
}

/// A StateNotify's effective modifiers and group.
pub const State = struct { mods: u8, group: u8 };

pub fn stateOf(ev: *const [32]u8) State {
    return .{ .mods = ev[9], .group = ev[13] };
}

// Test-only (and the fake server's): a GetMap reply for a small "us,ru"
// keymap.

/// Keycodes of `testMap`'s keys (evdev's plus 8).
pub const test_keys = struct {
    pub const one = 10;
    pub const q = 24;
    pub const e = 26;
    pub const control = 37;
    pub const a = 38;
    pub const shift = 50;
    pub const alt = 64;
    pub const caps = 66;
    pub const num_lock = 77;
    pub const level3 = 108;
    pub const super = 133;
    pub const compose = 135;
};

const TestKey = struct { code: u8, types: []const u8, syms: []const []const u32, mods: u8 = 0 };

const test_map_keys = [_]TestKey{
    .{ .code = test_keys.one, .types = &.{1}, .syms = &.{&.{ '1', '!' }} },
    .{ .code = test_keys.q, .types = &.{ 2, 2 }, .syms = &.{ &.{ 'q', 'Q' }, &.{ 0x6ca, 0x6ea } } },
    .{ .code = test_keys.e, .types = &.{3}, .syms = &.{&.{ 'e', 'E', 0x20ac, 0xa2 }} },
    .{ .code = test_keys.control, .types = &.{0}, .syms = &.{&.{0xffe3}}, .mods = 1 << 2 },
    .{ .code = test_keys.a, .types = &.{ 2, 2 }, .syms = &.{ &.{ 'a', 'A' }, &.{ 0x6c6, 0x6e6 } } },
    .{ .code = test_keys.shift, .types = &.{0}, .syms = &.{&.{0xffe1}}, .mods = 1 },
    .{ .code = test_keys.alt, .types = &.{0}, .syms = &.{&.{0xffe9}}, .mods = 1 << 3 },
    .{ .code = test_keys.caps, .types = &.{0}, .syms = &.{&.{0xffe5}}, .mods = 1 << 1 },
    .{ .code = test_keys.num_lock, .types = &.{0}, .syms = &.{&.{0xff7f}}, .mods = 1 << 4 },
    .{ .code = test_keys.level3, .types = &.{0}, .syms = &.{&.{0xfe03}}, .mods = 1 << 7 },
    .{ .code = test_keys.super, .types = &.{0}, .syms = &.{&.{0xffeb}}, .mods = 1 << 6 },
    .{ .code = test_keys.compose, .types = &.{0}, .syms = &.{&.{0xff20}} },
};

/// A GetMap reply (sequence number `seq`) for `test_keys`: types
/// ONE_LEVEL, TWO_LEVEL, ALPHABETIC and FOUR_LEVEL (Shift and Mod5, with
/// a preserve list), the second group Russian, the modifier map binding
/// Lock, Control, Mod1 (Alt), Mod2 (NumLock), Mod4 (Super), Mod5.
pub fn testMap(buf: []u8, seq: u16) []const u8 {
    var w: wire.Writer = .{ .buf = buf };
    w.card8(1);
    w.card8(3); // device
    w.card16(seq);
    w.card32(0); // length, below
    w.skip(2);
    w.card8(8); // min keycode
    w.card8(255);
    w.card16(map_parts);
    w.card8(0); // first type
    w.card8(4);
    w.card8(4);
    const first = 8;
    const last = test_keys.compose;
    w.card8(first); // first keysym
    var total: u16 = 0;
    for (test_map_keys) |k| total += @intCast(k.syms.len * k.syms[0].len);
    w.card16(total);
    w.card8(last - first + 1);
    w.skip(10); // actions, behaviours, explicit: none
    var n_mod: u8 = 0;
    for (test_map_keys) |k| n_mod += @intFromBool(k.mods != 0);
    w.card8(8); // first modmap key
    w.card8(last - 8 + 1);
    w.card8(n_mod);
    w.skip(6); // vmod map; pad; virtual mods
    // Types: mask, real mods, vmods, levels, entries, preserve.
    const shift = 1;
    const lock = 2;
    const mod5 = 0x80;
    for ([_][4]u8{ .{ 0, 1, 0, 0 }, .{ shift, 2, 1, 0 }, .{ shift | lock, 2, 2, 0 }, .{ shift | mod5, 4, 3, 1 } }, 0..) |t, i| {
        w.card8(t[0]);
        w.card8(t[0]);
        w.card16(0);
        w.card8(t[1]);
        w.card8(t[2]);
        w.card8(t[3]);
        w.skip(1);
        const entries: []const [2]u8 = switch (i) {
            0 => &.{},
            1 => &.{.{ shift, 1 }},
            2 => &.{ .{ shift, 1 }, .{ lock, 1 } },
            else => &.{ .{ shift, 1 }, .{ mod5, 2 }, .{ shift | mod5, 3 } },
        };
        for (entries) |e| {
            w.card8(1);
            w.card8(e[0]);
            w.card8(e[1]);
            w.card8(e[0]);
            w.skip(4);
        }
        if (t[3] != 0) for (entries) |_| w.skip(4);
    }
    for (first..last + 1) |code| {
        const k = for (test_map_keys) |k| {
            if (k.code == code) break k;
        } else {
            w.skip(8);
            continue;
        };
        for (0..4) |g| w.card8(if (g < k.types.len) k.types[g] else 0);
        w.card8(@intCast(k.syms.len));
        w.card8(@intCast(k.syms[0].len));
        w.card16(@intCast(k.syms.len * k.syms[0].len));
        for (k.syms) |group| for (group) |s| w.card32(s);
    }
    for (test_map_keys) |k| if (k.mods != 0) {
        w.card8(k.code);
        w.card8(k.mods);
    };
    w.skip(wire.pad4(w.len) - w.len);
    std.mem.writeInt(u32, buf[4..8], @intCast((w.len - 32) / 4), .little);
    return buf[0..w.len];
}

/// A GetControls reply (test-only): `delay` and `interval` ms, RepeatKeys
/// on, every key repeating but `no_repeat`.
pub fn testControls(buf: *[92]u8, seq: u16, delay: u16, interval: u16, no_repeat: []const u8) []const u8 {
    @memset(buf, 0);
    buf[0] = 1;
    std.mem.writeInt(u16, buf[2..4], seq, .little);
    std.mem.writeInt(u32, buf[4..8], 15, .little);
    std.mem.writeInt(u16, buf[20..22], delay, .little);
    std.mem.writeInt(u16, buf[22..24], interval, .little);
    std.mem.writeInt(u32, buf[56..60], 1, .little);
    @memset(buf[60..92], 0xff);
    for (no_repeat) |c| buf[60 + c / 8] &= ~(@as(u8, 1) << @intCast(c % 8));
    return buf;
}

const testing = std.testing;

fn testKeymap() !xkb.Keymap {
    var buf: [4096]u8 = undefined;
    return parseMap(testing.allocator, testMap(&buf, 1));
}

test "x11: XKB GetMap: keysyms by level and group, key types, the modifier map binding Alt, Super, NumLock" {
    var km = try testKeymap();
    defer km.deinit();
    const k = test_keys;
    try testing.expectEqual('a', km.symbol(k.a, 0, 0).cp);
    try testing.expectEqual('A', km.symbol(k.a, 1, 0).cp); // Shift
    try testing.expectEqual('A', km.symbol(k.a, 2, 0).cp); // Lock: alphabetic
    try testing.expectEqual(0x444, km.symbol(k.a, 0, 1).cp); // ф
    try testing.expectEqual(0x424, km.symbol(k.a, 1, 1).cp); // Ф
    try testing.expectEqual('!', km.symbol(k.one, 1, 0).cp);
    try testing.expectEqual('1', km.symbol(k.one, 2, 0).cp); // two levels: Lock ignored
    try testing.expectEqual('1', km.symbol(k.one, 0, 1).cp); // one group: wraps
    try testing.expectEqual(0x20ac, km.symbol(k.e, 0x80, 0).cp); // Mod5: level 3
    try testing.expectEqual(0xa2, km.symbol(k.e, 0x81, 0).cp);
    try testing.expectEqual(0xff20, km.symbol(k.compose, 0, 0).keysym);
    try testing.expectEqual(key.Key.a, km.keyOf(k.a, 1)); // named in the first group
    try testing.expectEqual(1 << 3, km.alt);
    try testing.expectEqual(1 << 6, km.super);
    try testing.expectEqual(1 << 4, km.num_lock);
    try testing.expectEqual(0, km.symbol(200, 0, 0).keysym); // no key there
}

test "x11: XKB GetMap untrusted: every prefix, byte flips and lying counts are errors, never a crash; out of memory leaks nothing" {
    var buf: [4096]u8 = undefined;
    const good = testMap(&buf, 1);
    for (0..good.len) |n| {
        if (parseMap(testing.allocator, good[0..n])) |km| {
            var m = km;
            m.deinit();
        } else |e| try testing.expectEqual(error.Malformed, e);
    }
    var bad: [4096]u8 = undefined;
    for (0..good.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        @memcpy(bad[0..good.len], good);
        bad[i] ^= x;
        if (parseMap(testing.allocator, bad[0..good.len])) |km| {
            var m = km;
            m.deinit();
        } else |e| try testing.expectEqual(error.Malformed, e);
    };
    // Parts not asked for, a type past the types, too many groups,
    // keysyms that aren't groups × width, the wrong total.
    const cases = [_]struct { at: usize, v: u8 }{
        .{ .at = 12, .v = 0x17 }, // present: actions too
        .{ .at = 15, .v = 3 }, // nTypes under totalTypes
    };
    for (cases) |c| {
        @memcpy(bad[0..good.len], good);
        bad[c.at] = c.v;
        try testing.expectError(error.Malformed, parseMap(testing.allocator, bad[0..good.len]));
    }
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, bytes: []const u8) !void {
            var km = try parseMap(gpa, bytes);
            km.deinit();
        }
    }.run, .{good});
}

test "x11: XKB key symbol maps that lie about their groups, width or types are Malformed" {
    var buf: [4096]u8 = undefined;
    const good = testMap(&buf, 1);
    // The first key's symbol map, after the types.
    var at: usize = 40;
    for ([_][2]usize{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 1 } }) |t| at += 8 + 8 * (t[0]) + 4 * t[0] * t[1];
    var bad: [4096]u8 = undefined;
    for ([_]struct { off: usize, v: u8 }{
        .{ .off = 0, .v = 4 }, // a type past the types
        .{ .off = 4, .v = 5 }, // five groups
        .{ .off = 5, .v = 9 }, // a width the keysyms don't fill
    }) |c| {
        @memcpy(bad[0..good.len], good);
        // Key 8 has no groups; give it one to lie with.
        bad[at + 4] = 1;
        bad[at + 5] = 0;
        bad[at + c.off] = c.v;
        try testing.expectError(error.Malformed, parseMap(testing.allocator, bad[0..good.len]));
    }
}

test "x11: XKB GetControls: repeat delay, rate and the keys that repeat" {
    var buf: [92]u8 = undefined;
    const c = try parseControls(testControls(&buf, 1, 300, 40, &.{test_keys.shift}));
    try testing.expectEqual(300, c.delay);
    try testing.expectEqual(25, c.rate());
    try testing.expect(c.repeats(test_keys.a));
    try testing.expect(!c.repeats(test_keys.shift));
    var off = c;
    off.repeat_keys = false;
    try testing.expectEqual(0, off.rate());
    off = c;
    off.interval = 0;
    try testing.expectEqual(0, off.rate());
    try testing.expectError(error.Malformed, parseControls(buf[0..91]));
    var km = try testKeymap();
    defer km.deinit();
    applyRepeats(&km, &c);
    try testing.expectEqual(true, km.repeats(test_keys.a));
    try testing.expectEqual(false, km.repeats(test_keys.shift));
}

test "x11: XKB requests: UseExtension 1.0, detectable autorepeat, events, the whole map" {
    var b8: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 135, 0, 2, 0, 1, 0, 0, 0 }, useExtension(&b8, 135));
    var b28: [28]u8 = undefined;
    const pcf = perClientFlags(&b28, 135);
    try testing.expectEqual(21, pcf[1]);
    try testing.expectEqual(1, std.mem.readInt(u32, pcf[8..12], .little));
    var b32: [32]u8 = undefined;
    const sel = selectEvents(&b32, 135);
    try testing.expectEqual(32, sel.len);
    try testing.expectEqual(0xf, std.mem.readInt(u16, sel[6..8], .little));
    try testing.expectEqual(0xff, std.mem.readInt(u16, sel[20..22], .little));
    const map = getMap(&b28, 135);
    try testing.expectEqual(map_parts, std.mem.readInt(u16, map[6..8], .little));
}
