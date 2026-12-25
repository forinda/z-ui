// SPDX-License-Identifier: MIT

//! Keys and modifiers, the same on every platform. A key event names the
//! key by what the keyboard layout puts on it without modifiers (`z` is
//! the key that types "z", wherever it is), so shortcuts follow the
//! layout; the text a key types comes separately, as a text event.
//!
//! Keysyms: X11's names for what keys produce (https://www.x.org/releases/
//! current/doc/xproto/x11protocol.html#keysym_encoding), used by XKB
//! keymaps; `keysym` resolves their names (keysym_table.zig, generated).

const std = @import("std");
const table = @import("keysym_table.zig");

/// A named key. Keys a layout has no name for here are `unknown` (their
/// text still arrives as text events).
pub const Key = enum {
    unknown,
    // zig fmt: off
    a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t, u, v, w, x, y, z,
    @"0", @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9",
    f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12,
    f13, f14, f15, f16, f17, f18, f19, f20, f21, f22, f23, f24,
    // zig fmt: on
    escape,
    enter,
    tab,
    backspace,
    insert,
    delete,
    home,
    end,
    page_up,
    page_down,
    left,
    right,
    up,
    down,
    space,
    minus,
    equal,
    bracket_left,
    bracket_right,
    backslash,
    semicolon,
    apostrophe,
    grave,
    comma,
    period,
    slash,
    shift_left,
    shift_right,
    control_left,
    control_right,
    alt_left,
    alt_right,
    super_left,
    super_right,
    /// AltGr: ISO_Level3_Shift, ISO_Level5_Shift or Mode_switch, a
    /// modifier choosing a key's other characters.
    alt_gr,
    caps_lock,
    num_lock,
    scroll_lock,
    menu,
    print,
    pause,
    // zig fmt: off
    kp_0, kp_1, kp_2, kp_3, kp_4, kp_5, kp_6, kp_7, kp_8, kp_9,
    // zig fmt: on
    kp_add,
    kp_subtract,
    kp_multiply,
    kp_divide,
    kp_decimal,
    kp_enter,
    kp_equal,
};

/// Modifier keys held (or locked) when a key event happened.
pub const Mods = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,
    _: u2 = 0,
};

/// Key names as shortcuts show them (`Shortcut.format`) whose keysym
/// name, which GTK accelerators use, differs. The rest (digits, F1–F24,
/// Tab, Home, Left...) are their own.
pub const shortcut_keysyms = [_][2][]const u8{
    .{ "Esc", "Escape" },      .{ "Enter", "Return" },        .{ "Backspace", "BackSpace" },
    .{ "Page Up", "Page_Up" }, .{ "Page Down", "Page_Down" }, .{ "Space", "space" },
    .{ "+", "plus" },          .{ "-", "minus" },             .{ "=", "equal" },
    .{ "[", "bracketleft" },   .{ "]", "bracketright" },      .{ "\\", "backslash" },
    .{ ";", "semicolon" },     .{ "'", "apostrophe" },        .{ "`", "grave" },
    .{ ",", "comma" },         .{ ".", "period" },            .{ "/", "slash" },
    .{ "Num +", "KP_Add" },    .{ "Num -", "KP_Subtract" },   .{ "Num *", "KP_Multiply" },
    .{ "Num /", "KP_Divide" }, .{ "Num .", "KP_Decimal" },    .{ "Num Enter", "KP_Enter" },
    .{ "Num =", "KP_Equal" },  .{ "Num 0", "KP_0" },          .{ "Num 1", "KP_1" },
    .{ "Num 2", "KP_2" },      .{ "Num 3", "KP_3" },          .{ "Num 4", "KP_4" },
    .{ "Num 5", "KP_5" },      .{ "Num 6", "KP_6" },          .{ "Num 7", "KP_7" },
    .{ "Num 8", "KP_8" },      .{ "Num 9", "KP_9" },
};

/// What a keysym name stands for: its value and Unicode code point. Keys
/// that type nothing (Shift_L) have 0; Return, Tab, BackSpace, Escape and
/// Delete have their control characters, which text events leave out.
pub const Sym = struct { keysym: u32 = 0, cp: u21 = 0 };

/// Resolves a keysym name as XKB keymaps write it: a name from X11's list
/// (`a`, `exclam`, `Cyrillic_a`), `U` + hex code point (`U0430`), or a
/// hex value (`0x1000430`). Null for unknown names.
pub fn keysym(name: []const u8) ?Sym {
    if (name.len == 0) return null;
    // Named keysyms; a few names ("U", digits) are also in the table.
    const i = std.sort.binarySearch(table.Entry, &table.entries, name, struct {
        fn order(n: []const u8, e: table.Entry) std.math.Order {
            return std.mem.order(u8, n, e.name);
        }
    }.order);
    if (i) |at| return .{ .keysym = table.entries[at].keysym, .cp = table.entries[at].cp };
    if (name[0] == 'U' and name.len > 1) {
        const cp = std.fmt.parseInt(u21, name[1..], 16) catch return null;
        if (cp > 0x10ffff) return null;
        return .{ .keysym = unicode_keysyms + @as(u32, cp), .cp = cp };
    }
    if (std.mem.startsWith(u8, name, "0x")) {
        const v = std.fmt.parseInt(u32, name[2..], 16) catch return null;
        return .{ .keysym = v, .cp = codepoint(v) };
    }
    return null;
}

/// Keysym value `v` with the code point it types (0 for none): what an
/// X server's keymap (XKB GetMap) gives, as numbers.
pub fn symOf(v: u32) Sym {
    return .{ .keysym = v, .cp = codepoint(v) };
}

/// Keysyms from here on are Unicode code points plus this.
const unicode_keysyms = 0x1000000;

/// The code point keysym `v` types, 0 for none.
fn codepoint(v: u32) u21 {
    if (v >= unicode_keysyms and v <= unicode_keysyms + 0x10ffff) return @intCast(v - unicode_keysyms);
    for (table.entries) |e| if (e.keysym == v) return e.cp;
    return 0;
}

/// The key a keysym names, `unknown` if none here.
pub fn fromKeysym(ks: u32) Key {
    return switch (ks) {
        'a'...'z' => @fromBackingInt(@intCast(@backingInt(Key.a) + (ks - 'a'))),
        'A'...'Z' => @fromBackingInt(@intCast(@backingInt(Key.a) + (ks - 'A'))),
        '0'...'9' => @fromBackingInt(@intCast(@backingInt(Key.@"0") + (ks - '0'))),
        0xffbe...0xffd5 => @fromBackingInt(@intCast(@backingInt(Key.f1) + (ks - 0xffbe))), // F1..F24
        0xffb0...0xffb9 => @fromBackingInt(@intCast(@backingInt(Key.kp_0) + (ks - 0xffb0))), // KP_0..KP_9
        ' ' => .space,
        '-' => .minus,
        '=' => .equal,
        '[' => .bracket_left,
        ']' => .bracket_right,
        '\\' => .backslash,
        ';' => .semicolon,
        '\'' => .apostrophe,
        '`' => .grave,
        ',' => .comma,
        '.' => .period,
        '/' => .slash,
        0xff1b => .escape,
        0xff0d => .enter,
        0xff09, 0xfe20 => .tab, // Tab, ISO_Left_Tab (Shift+Tab)
        0xff08 => .backspace,
        0xff63 => .insert,
        0xffff => .delete,
        0xff50 => .home,
        0xff57 => .end,
        0xff55 => .page_up, // Prior
        0xff56 => .page_down, // Next
        0xff51 => .left,
        0xff52 => .up,
        0xff53 => .right,
        0xff54 => .down,
        0xffe1 => .shift_left,
        0xffe2 => .shift_right,
        0xffe3 => .control_left,
        0xffe4 => .control_right,
        0xffe9 => .alt_left,
        0xffea => .alt_right,
        0xffeb => .super_left,
        0xffec => .super_right,
        0xfe03, 0xfe11, 0xff7e => .alt_gr, // ISO_Level3_Shift, ISO_Level5_Shift, Mode_switch
        0xffe5 => .caps_lock,
        0xff7f => .num_lock,
        0xff14 => .scroll_lock,
        0xff67 => .menu,
        0xff61 => .print,
        0xff13 => .pause,
        // Keypad keys without NumLock name the same keys.
        0xff9e => .kp_0, // KP_Insert
        0xff9c => .kp_1, // KP_End
        0xff99 => .kp_2, // KP_Down
        0xff9b => .kp_3, // KP_Next
        0xff96 => .kp_4, // KP_Left
        0xff9d => .kp_5, // KP_Begin
        0xff98 => .kp_6, // KP_Right
        0xff95 => .kp_7, // KP_Home
        0xff97 => .kp_8, // KP_Up
        0xff9a => .kp_9, // KP_Prior
        0xff9f, 0xffae => .kp_decimal, // KP_Delete, KP_Decimal
        0xffab => .kp_add,
        0xffad => .kp_subtract,
        0xffaa => .kp_multiply,
        0xffaf => .kp_divide,
        0xff8d => .kp_enter,
        0xffbd => .kp_equal,
        else => .unknown,
    };
}

const testing = std.testing;

test "keysym names resolve to values and code points" {
    try testing.expectEqual(Sym{ .keysym = 0x61, .cp = 'a' }, keysym("a").?);
    try testing.expectEqual(Sym{ .keysym = 0x21, .cp = '!' }, keysym("exclam").?);
    try testing.expectEqual(Sym{ .keysym = 0x31, .cp = '1' }, keysym("1").?);
    try testing.expectEqual(Sym{ .keysym = 0x6c1, .cp = 0x430 }, keysym("Cyrillic_a").?);
    try testing.expectEqual(Sym{ .keysym = 0xff0d, .cp = 0xd }, keysym("Return").?);
    try testing.expectEqual(Sym{ .keysym = 0xffe1, .cp = 0 }, keysym("Shift_L").?);
    try testing.expectEqual(Sym{ .keysym = 0x1000430, .cp = 0x430 }, keysym("U0430").?);
    try testing.expectEqual(Sym{ .keysym = 0x1000430, .cp = 0x430 }, keysym("0x1000430").?);
    try testing.expectEqual(Sym{ .keysym = 0x6c1, .cp = 0x430 }, keysym("0x6c1").?); // a value in the table
    try testing.expectEqual(null, keysym("NotAKeysym"));
    try testing.expectEqual(null, keysym("U110000")); // past Unicode
    try testing.expectEqual(null, keysym("Uzz"));
    try testing.expectEqual(null, keysym(""));
}

test "keysyms name keys: letters either case, digits, specials" {
    try testing.expectEqual(Key.z, fromKeysym(keysym("z").?.keysym));
    try testing.expectEqual(Key.z, fromKeysym(keysym("Z").?.keysym));
    try testing.expectEqual(Key.@"7", fromKeysym(keysym("7").?.keysym));
    try testing.expectEqual(Key.tab, fromKeysym(keysym("Tab").?.keysym));
    try testing.expectEqual(Key.tab, fromKeysym(keysym("ISO_Left_Tab").?.keysym)); // Shift+Tab
    try testing.expectEqual(Key.enter, fromKeysym(keysym("Return").?.keysym));
    try testing.expectEqual(Key.alt_gr, fromKeysym(keysym("ISO_Level3_Shift").?.keysym)); // AltGr
    try testing.expectEqual(Key.alt_gr, fromKeysym(keysym("ISO_Level5_Shift").?.keysym));
    try testing.expectEqual(Key.alt_gr, fromKeysym(keysym("Mode_switch").?.keysym));
    try testing.expectEqual(Key.page_down, fromKeysym(keysym("Next").?.keysym));
    try testing.expectEqual(Key.f12, fromKeysym(keysym("F12").?.keysym));
    try testing.expectEqual(Key.shift_left, fromKeysym(keysym("Shift_L").?.keysym));
    try testing.expectEqual(Key.kp_7, fromKeysym(keysym("KP_7").?.keysym));
    try testing.expectEqual(Key.kp_7, fromKeysym(keysym("KP_Home").?.keysym)); // the key, without NumLock
    try testing.expectEqual(Key.bracket_left, fromKeysym(keysym("bracketleft").?.keysym));
    try testing.expectEqual(Key.unknown, fromKeysym(keysym("Cyrillic_a").?.keysym));
}

test "aliases without a code point in the header get their twin's" {
    try testing.expectEqual(0xd8, keysym("Ooblique").?.cp); // = Oslash, Ø
    try testing.expectEqual(0xd8, keysym("0xd8").?.cp);
    try testing.expectEqual(0x39b, keysym("Greek_LAMBDA").?.cp); // = Greek_LAMDA
}
