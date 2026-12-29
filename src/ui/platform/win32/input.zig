// SPDX-License-Identifier: MIT

//! Win32 input as zui's events (#70, #71), the parts that build
//! everywhere: virtual-key codes to `Key`s, a key message's scancode, the
//! modifiers held, wheel deltas to scrolling, UTF-16 `WM_CHAR` units to
//! code points, a mouse message's point. The window (`Window.zig`) feeds
//! them what its window procedure is given.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/inputdev/virtual-key-codes
//! https://learn.microsoft.com/en-us/windows/win32/inputdev/about-keyboard-input#keystroke-message-flags
//! https://learn.microsoft.com/en-us/windows/win32/inputdev/wm-mousewheel

const std = @import("std");
const keys = @import("../key.zig");
const Key = keys.Key;
const Cursor = @import("../cursor.zig").Cursor;
const Preedit = @import("../event.zig").Event.Preedit;

/// What a key message's lParam says (`keystroke message flags`).
pub const Stroke = struct {
    /// The scancode, with 0xE000 for an extended key (the right Ctrl and
    /// Alt, the arrows and their block, the keypad's Enter and /): what
    /// `Event.Key.code` holds on Windows.
    code: u32,
    extended: bool,
    /// The key was already down: a repeat.
    repeat: bool,
};

/// A key message's lParam.
pub fn strokeOf(lparam: isize) Stroke {
    const l: u32 = @truncate(@as(usize, @bitCast(lparam)));
    const scan = (l >> 16) & 0xff;
    const extended = l & (1 << 24) != 0;
    return .{ .code = if (extended) 0xe000 | scan else scan, .extended = extended, .repeat = l & (1 << 30) != 0 };
}

/// A virtual-key code as a `Key`, by the layout's meaning of it (letters
/// and digits as typed on it; `VK_OEM_*` by the US layout's).
// ponytail: the punctuation keys' names are the US layout's (VK_OEM_1 is
// `semicolon`); map them through the layout's characters if a shortcut on
// another layout ever needs it.
pub fn keyOf(vk: u32, stroke: Stroke) Key {
    switch (vk) {
        0x41...0x5a => return @fromBackingInt(@intCast(@backingInt(Key.a) + (vk - 0x41))),
        0x30...0x39 => return @fromBackingInt(@intCast(@backingInt(Key.@"0") + (vk - 0x30))),
        0x70...0x87 => return @fromBackingInt(@intCast(@backingInt(Key.f1) + (vk - 0x70))),
        0x60...0x69 => return @fromBackingInt(@intCast(@backingInt(Key.kp_0) + (vk - 0x60))),
        else => {},
    }
    // Without Num Lock the keypad sends the navigation keys' codes; the
    // dedicated keys are extended, the keypad's aren't: still the keypad,
    // as X11's KP_Home is `kp_7`.
    if (!stroke.extended) switch (vk) {
        0x2d => return .kp_0,
        0x23 => return .kp_1,
        0x28 => return .kp_2,
        0x22 => return .kp_3,
        0x25 => return .kp_4,
        0x0c => return .kp_5, // VK_CLEAR
        0x27 => return .kp_6,
        0x24 => return .kp_7,
        0x26 => return .kp_8,
        0x21 => return .kp_9,
        0x2e => return .kp_decimal,
        else => {},
    };
    return switch (vk) {
        0x08 => .backspace,
        0x09 => .tab,
        0x0d => if (stroke.extended) .kp_enter else .enter,
        0x10 => if (stroke.code == 0x36) .shift_right else .shift_left, // VK_SHIFT: the right one's scancode
        0x11 => if (stroke.extended) .control_right else .control_left,
        0x12 => if (stroke.extended) .alt_right else .alt_left,
        0x13 => .pause,
        0x14 => .caps_lock,
        0x1b => .escape,
        0x20 => .space,
        0x21 => .page_up,
        0x22 => .page_down,
        0x23 => .end,
        0x24 => .home,
        0x25 => .left,
        0x26 => .up,
        0x27 => .right,
        0x28 => .down,
        0x2c => .print,
        0x2d => .insert,
        0x2e => .delete,
        0x5b => .super_left,
        0x5c => .super_right,
        0x5d => .menu,
        0x6a => .kp_multiply,
        0x6b => .kp_add,
        0x6d => .kp_subtract,
        0x6e => .kp_decimal,
        0x6f => .kp_divide,
        0x90 => .num_lock,
        0x91 => .scroll_lock,
        0xa0 => .shift_left,
        0xa1 => .shift_right,
        0xa2 => .control_left,
        0xa3 => .control_right,
        0xa4 => .alt_left,
        0xa5 => .alt_right,
        0xba => .semicolon,
        0xbb => .equal,
        0xbc => .comma,
        0xbd => .minus,
        0xbe => .period,
        0xbf => .slash,
        0xc0 => .grave,
        0xdb => .bracket_left,
        0xdc => .backslash,
        0xdd => .bracket_right,
        0xde => .apostrophe,
        else => .unknown,
    };
}

/// The keys `GetKeyState` says are down or locked.
pub const Held = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,
    /// AltGr is down: Windows reports it as Ctrl and Alt together (the
    /// right Alt, with a left Ctrl it sends itself); neither is a
    /// modifier then, so AltGr+Q types @ and isn't Ctrl+Alt+Q.
    alt_gr: bool = false,
};

/// The modifiers `h` holds as zui's: AltGr is neither Ctrl nor Alt.
pub fn modsOf(h: Held) keys.Mods {
    return .{
        .shift = h.shift,
        .ctrl = h.ctrl and !h.alt_gr,
        .alt = h.alt and !h.alt_gr,
        .super = h.super,
        .caps_lock = h.caps_lock,
        .num_lock = h.num_lock,
    };
}

/// One wheel notch's delta (`WHEEL_DELTA`).
pub const wheel_delta = 120;
/// Pixels a notch scrolls, at scale 1 (X11's core notch too).
pub const notch_px = 15;

/// What `WM_MOUSEWHEEL` (`horizontal` false) or `WM_MOUSEHWHEEL` says,
/// as zui's scroll: positive y down, positive x right. A wheel forward
/// (away from the user) is a positive delta, scrolling up.
pub fn scrollOf(delta: i16, horizontal: bool, scale: f32) struct { px: f32, steps: f32 } {
    const steps = @as(f32, @floatFromInt(delta)) / wheel_delta;
    const signed = if (horizontal) steps else -steps;
    return .{ .px = signed * notch_px * scale, .steps = signed };
}

/// A mouse message's lParam as a point (signed: a captured pointer
/// outside the window has negative coordinates).
pub fn pointOf(lparam: isize) struct { x: f32, y: f32 } {
    const l: u32 = @truncate(@as(usize, @bitCast(lparam)));
    const x: i16 = @bitCast(@as(u16, @truncate(l)));
    const y: i16 = @bitCast(@as(u16, @truncate(l >> 16)));
    return .{ .x = @floatFromInt(x), .y = @floatFromInt(y) };
}

/// `WM_CHAR`'s UTF-16 units into code points: a high surrogate waits for
/// its low one; a lone surrogate is U+FFFD.
pub const Utf16 = struct {
    high: ?u16 = null,

    /// The code point `unit` ends, if any (two when a high surrogate is
    /// followed by something else: the U+FFFD for it, then that).
    pub fn feed(u: *Utf16, unit: u16, out: *[2]u21) []const u21 {
        var n: usize = 0;
        if (u.high) |h| {
            u.high = null;
            if (unit >= 0xdc00 and unit <= 0xdfff) {
                out[0] = 0x10000 + ((@as(u21, h) - 0xd800) << 10) + (@as(u21, unit) - 0xdc00);
                return out[0..1];
            }
            out[n] = 0xfffd;
            n += 1;
        }
        switch (unit) {
            0xd800...0xdbff => u.high = unit,
            0xdc00...0xdfff => {
                out[n] = 0xfffd;
                n += 1;
            },
            else => {
                out[n] = unit;
                n += 1;
            },
        }
        return out[0..n];
    }
};

/// Whether a typed code point is text (not a control character: Enter,
/// Tab, Backspace and Escape come as keys, Ctrl+letters as their codes).
pub fn isText(cp: u21) bool {
    return cp >= 0x20 and cp != 0x7f and !(cp >= 0x80 and cp < 0xa0);
}

/// The system cursor (`IDC_*`, `LoadCursorW`) a cursor shape is shown
/// as (#72): the nearest Windows has.
// ponytail: alias, copy, zoom, the drag-and-drop ask and the context
// menu are the arrow (Windows has none of them built in); grab and
// grabbing the hand.
pub fn cursorId(c: Cursor) usize {
    return switch (c) {
        .default, .context_menu, .alias, .copy, .zoom_in, .zoom_out, .dnd_ask => 32512, // IDC_ARROW
        .text, .vertical_text => 32513, // IDC_IBEAM
        .wait => 32514, // IDC_WAIT
        .cell, .crosshair => 32515, // IDC_CROSS
        .nw_resize, .se_resize, .nwse_resize => 32642, // IDC_SIZENWSE
        .ne_resize, .sw_resize, .nesw_resize => 32643, // IDC_SIZENESW
        .e_resize, .w_resize, .ew_resize, .col_resize => 32644, // IDC_SIZEWE
        .n_resize, .s_resize, .ns_resize, .row_resize => 32645, // IDC_SIZENS
        .move, .all_scroll, .all_resize => 32646, // IDC_SIZEALL
        .no_drop, .not_allowed => 32648, // IDC_NO
        .pointer, .grab, .grabbing => 32649, // IDC_HAND
        .progress => 32650, // IDC_APPSTARTING
        .help => 32651, // IDC_HELP
    };
}

/// An input method's result (`GCS_RESULTSTR`) as UTF-8 in `out`, control
/// characters left out, a lone surrogate U+FFFD; cut on a character where
/// `out` ends. Pushed as one text, so a long commit takes few events
/// (review of #72).
pub fn resultText(units: []const u16, out: []u8) []const u8 {
    var n: usize = 0;
    var cps: [2]u21 = undefined;
    var u: Utf16 = .{};
    for (0..units.len + 1) |i| {
        // A high surrogate left at the end is fed a zero, and the U+FFFD
        // it gives kept (the zero itself is a control character).
        const got = u.feed(if (i < units.len) units[i] else 0, &cps);
        for (got) |cp| {
            if (!isText(cp)) continue;
            var b: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &b) catch continue;
            if (n + len > out.len) return out[0..n];
            @memcpy(out[n..][0..len], b[0..len]);
            n += len;
        }
    }
    return out[0..n];
}

/// An input method's composition (`GCS_COMPSTR`, UTF-16) as a preedit,
/// its caret (`GCS_CURSORPOS`, in UTF-16 units) as a byte offset; cut at
/// `Preedit.max_preedit` bytes on a character, a lone surrogate U+FFFD
/// (#72).
pub fn preeditOf(units: []const u16, cursor: ?usize) Preedit {
    var buf: [Preedit.max_preedit]u8 = undefined;
    var len: usize = 0;
    var caret: ?usize = if (cursor == 0) 0 else null;
    var i: usize = 0;
    while (i < units.len) {
        var cp: u21 = units[i];
        var step: usize = 1;
        if (cp >= 0xd800 and cp < 0xdc00 and i + 1 < units.len and units[i + 1] >= 0xdc00 and units[i + 1] < 0xe000) {
            cp = 0x10000 + ((cp - 0xd800) << 10) + (units[i + 1] - 0xdc00);
            step = 2;
        } else if (cp >= 0xd800 and cp < 0xe000) cp = 0xfffd;
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc) catch unreachable; // no surrogates left
        if (len + n > buf.len) break;
        @memcpy(buf[len..][0..n], enc[0..n]);
        len += n;
        i += step;
        if (cursor == i) caret = len;
    }
    return .init(buf[0..len], caret);
}

const testing = std.testing;

fn lparamOf(scan: u32, extended: bool, repeat: bool) isize {
    var l: u32 = 1 | (scan << 16);
    if (extended) l |= 1 << 24;
    if (repeat) l |= 1 << 30;
    return @intCast(l);
}

test "#70: a key message's scancode, extended flag and repeat" {
    const s = strokeOf(lparamOf(0x1d, true, true));
    try testing.expectEqual(@as(u32, 0xe01d), s.code);
    try testing.expect(s.extended and s.repeat);
    const p = strokeOf(@bitCast(@as(usize, 0xc01c0001))); // Enter let go: bit 31 set
    try testing.expectEqual(@as(u32, 0x1c), p.code);
    try testing.expect(!p.extended);
}

test "#71: virtual keys as zui's keys; left and right told apart" {
    const plain = strokeOf(lparamOf(0x1e, false, false));
    try testing.expectEqual(Key.a, keyOf(0x41, plain));
    try testing.expectEqual(Key.z, keyOf(0x5a, plain));
    try testing.expectEqual(Key.@"7", keyOf(0x37, plain));
    try testing.expectEqual(Key.f12, keyOf(0x7b, plain));
    try testing.expectEqual(Key.f24, keyOf(0x87, plain));
    try testing.expectEqual(Key.kp_5, keyOf(0x65, plain));
    try testing.expectEqual(Key.enter, keyOf(0x0d, strokeOf(lparamOf(0x1c, false, false))));
    try testing.expectEqual(Key.kp_enter, keyOf(0x0d, strokeOf(lparamOf(0x1c, true, false))));
    try testing.expectEqual(Key.control_right, keyOf(0x11, strokeOf(lparamOf(0x1d, true, false))));
    try testing.expectEqual(Key.control_left, keyOf(0x11, strokeOf(lparamOf(0x1d, false, false))));
    try testing.expectEqual(Key.alt_right, keyOf(0x12, strokeOf(lparamOf(0x38, true, false))));
    try testing.expectEqual(Key.shift_right, keyOf(0x10, strokeOf(lparamOf(0x36, false, false))));
    try testing.expectEqual(Key.shift_left, keyOf(0x10, strokeOf(lparamOf(0x2a, false, false))));
    try testing.expectEqual(Key.page_down, keyOf(0x22, strokeOf(lparamOf(0x51, true, false))));
    try testing.expectEqual(Key.bracket_left, keyOf(0xdb, plain));
    try testing.expectEqual(Key.grave, keyOf(0xc0, plain));
    try testing.expectEqual(Key.unknown, keyOf(0xff, plain));
}

test "#71 review: the keypad without Num Lock is still the keypad; the dedicated keys (extended) aren't" {
    for ([_][3]u32{
        .{ 0x2d, 0x52, @backingInt(Key.kp_0) }, .{ 0x23, 0x4f, @backingInt(Key.kp_1) },       .{ 0x28, 0x50, @backingInt(Key.kp_2) },
        .{ 0x22, 0x51, @backingInt(Key.kp_3) }, .{ 0x25, 0x4b, @backingInt(Key.kp_4) },       .{ 0x0c, 0x4c, @backingInt(Key.kp_5) },
        .{ 0x27, 0x4d, @backingInt(Key.kp_6) }, .{ 0x24, 0x47, @backingInt(Key.kp_7) },       .{ 0x26, 0x48, @backingInt(Key.kp_8) },
        .{ 0x21, 0x49, @backingInt(Key.kp_9) }, .{ 0x2e, 0x53, @backingInt(Key.kp_decimal) },
    }) |c| try testing.expectEqual(@as(Key, @fromBackingInt(@intCast(c[2]))), keyOf(c[0], strokeOf(lparamOf(c[1], false, false))));
    try testing.expectEqual(Key.insert, keyOf(0x2d, strokeOf(lparamOf(0x52, true, false))));
    try testing.expectEqual(Key.home, keyOf(0x24, strokeOf(lparamOf(0x47, true, false))));
    try testing.expectEqual(Key.delete, keyOf(0x2e, strokeOf(lparamOf(0x53, true, false))));
    try testing.expectEqual(Key.left, keyOf(0x25, strokeOf(lparamOf(0x4b, true, false))));
}

test "#71: modifiers; AltGr is neither Ctrl nor Alt" {
    try testing.expectEqual(keys.Mods{ .ctrl = true, .shift = true }, modsOf(.{ .ctrl = true, .shift = true }));
    try testing.expectEqual(keys.Mods{}, modsOf(.{ .ctrl = true, .alt = true, .alt_gr = true }));
    try testing.expectEqual(keys.Mods{ .super = true, .caps_lock = true }, modsOf(.{ .super = true, .caps_lock = true }));
}

test "#71: the wheel: a notch forward scrolls up 15 px at 1x; tilt right is positive x; scaled" {
    const up = scrollOf(120, false, 1);
    try testing.expectEqual(@as(f32, -15), up.px);
    try testing.expectEqual(@as(f32, -1), up.steps);
    const fine = scrollOf(-30, false, 2); // a high-resolution wheel's quarter notch, at 2x
    try testing.expectEqual(@as(f32, 7.5), fine.px);
    try testing.expectEqual(@as(f32, 0.25), fine.steps);
    try testing.expectEqual(@as(f32, 15), scrollOf(120, true, 1).px);
}

test "#70: a mouse message's point, negative outside the window" {
    const p = pointOf(@intCast((@as(u32, 40) << 16) | 25));
    try testing.expectEqual(@as(f32, 25), p.x);
    try testing.expectEqual(@as(f32, 40), p.y);
    const q = pointOf(@intCast((@as(u32, 0xfffe) << 16) | 0xfff6));
    try testing.expectEqual(@as(f32, -10), q.x);
    try testing.expectEqual(@as(f32, -2), q.y);
}

test "#71: UTF-16 units: pairs joined, lone surrogates U+FFFD" {
    var u: Utf16 = .{};
    var out: [2]u21 = undefined;
    try testing.expectEqualSlices(u21, &.{'a'}, u.feed('a', &out));
    try testing.expectEqualSlices(u21, &.{}, u.feed(0xd83d, &out));
    try testing.expectEqualSlices(u21, &.{0x1f600}, u.feed(0xde00, &out)); // 😀
    try testing.expectEqualSlices(u21, &.{0xfffd}, u.feed(0xde00, &out)); // a low one alone
    _ = u.feed(0xd83d, &out);
    try testing.expectEqualSlices(u21, &.{ 0xfffd, 'b' }, u.feed('b', &out)); // a high one alone
    try testing.expect(isText('a') and isText(0x1f600) and !isText(0x08) and !isText(0x7f) and !isText(0x85) and !isText(0x01));
}

test "#72: cursor shapes as Windows' system cursors" {
    try testing.expectEqual(@as(usize, 32512), cursorId(.default)); // IDC_ARROW
    try testing.expectEqual(@as(usize, 32513), cursorId(.text)); // IDC_IBEAM
    try testing.expectEqual(@as(usize, 32649), cursorId(.pointer)); // IDC_HAND
    try testing.expectEqual(@as(usize, 32514), cursorId(.wait));
    try testing.expectEqual(@as(usize, 32650), cursorId(.progress)); // IDC_APPSTARTING
    try testing.expectEqual(@as(usize, 32515), cursorId(.crosshair)); // IDC_CROSS
    try testing.expectEqual(@as(usize, 32644), cursorId(.ew_resize)); // IDC_SIZEWE
    try testing.expectEqual(@as(usize, 32644), cursorId(.col_resize));
    try testing.expectEqual(@as(usize, 32645), cursorId(.ns_resize)); // IDC_SIZENS
    try testing.expectEqual(@as(usize, 32642), cursorId(.nwse_resize)); // IDC_SIZENWSE
    try testing.expectEqual(@as(usize, 32643), cursorId(.sw_resize)); // IDC_SIZENESW
    try testing.expectEqual(@as(usize, 32646), cursorId(.move)); // IDC_SIZEALL
    try testing.expectEqual(@as(usize, 32648), cursorId(.not_allowed)); // IDC_NO
    try testing.expectEqual(@as(usize, 32651), cursorId(.help));
}

test "#72: an input method's composition as a preedit, its caret in bytes" {
    const jp = std.unicode.utf8ToUtf16LeStringLiteral("日本");
    const a = preeditOf(jp, 1);
    try testing.expectEqualStrings("日本", a.slice());
    try testing.expectEqual(@as(?u8, 3), a.cursor);
    try testing.expectEqual(@as(?u8, 6), preeditOf(jp, 2).cursor);
    try testing.expectEqual(@as(?u8, null), preeditOf(jp, null).cursor);
    // Inside a surrogate pair or past the end: no caret; a lone one U+FFFD.
    const emoji = std.unicode.utf8ToUtf16LeStringLiteral("😀");
    try testing.expectEqual(@as(?u8, null), preeditOf(emoji, 1).cursor);
    try testing.expectEqual(@as(?u8, null), preeditOf(jp, 9).cursor);
    try testing.expectEqualStrings("a\u{fffd}", preeditOf(&.{ 'a', 0xdc00 }, 2).slice());
    // Longer than a preedit: cut on a character, the caret past it gone.
    var long: [60]u16 = @splat(0x65e5); // 日, 3 bytes each
    const cut = preeditOf(&long, 60);
    try testing.expectEqual(@as(usize, 123), cut.slice().len);
    try testing.expectEqual(@as(?u8, null), cut.cursor);
}

test "#72 review: an input method's result as one text, control characters out, cut on a character" {
    var out: [16]u8 = undefined;
    const units = [_]u16{ 'a', 0x65e5, 0x0a, 0xd83d, 0xde00, 0xd800, 'b' };
    try testing.expectEqualStrings("a\u{65e5}\u{1f600}\u{fffd}b", resultText(&units, &out));
    var small: [5]u8 = undefined;
    try testing.expectEqualStrings("a\u{65e5}", resultText(&units, &small));
}
