// SPDX-License-Identifier: MIT

//! The desktop's settings on Windows as `zui.System` (#1059), the parts
//! that build everywhere: what the window reads (registry values, system
//! parameters) handed to `fromValues`, each checked before it's believed.
//! The window (`Window.zig`) reads them; `Ui.run` follows them.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/apps/desktop/modernize/ui/apply-windows-themes
//! https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-systemparametersinfow
//! https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-getcaretblinktime

const std = @import("std");
const System = @import("../portal/settings.zig").System;
const Color = @import("../../render/color.zig").Color;

/// What the window read; null for what it couldn't (a value missing, of
/// another type, a call refused).
pub const Values = struct {
    /// `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`
    /// `AppsUseLightTheme` (a DWORD: 0 dark, 1 light).
    apps_use_light_theme: ?u32 = null,
    /// `HKCU\Software\Microsoft\Windows\DWM` `AccentColor` (a DWORD,
    /// 0xAABBGGRR).
    accent_color: ?u32 = null,
    /// `DwmGetColorizationColor` (0xAARRGGBB): the accent when the
    /// registry has none.
    colorization: ?u32 = null,
    /// `SPI_GETHIGHCONTRAST`'s `HCF_HIGHCONTRASTON`.
    high_contrast: ?bool = null,
    /// `SPI_GETCLIENTAREAANIMATION`: animations in windows on.
    client_animation: ?bool = null,
    /// `GetCaretBlinkTime` (ms between on and off; `INFINITE`: no blink).
    caret_blink_ms: ?u32 = null,
    /// `GetDoubleClickTime` (ms).
    double_click_ms: ?u32 = null,
};

/// `GetCaretBlinkTime`'s answer for a caret that doesn't blink.
pub const no_blink: u32 = 0xFFFFFFFF;
/// The longest blink and double-click times believed (ms); past them the
/// value says nothing.
pub const max_ms = 10_000;

/// `v` as zui's `System`: each value only when it reads as Windows says
/// it should, else no preference.
pub fn fromValues(v: Values) System {
    var s: System = .{};
    if (v.apps_use_light_theme) |l| s.color_scheme = switch (l) {
        0 => .dark,
        1 => .light,
        else => null,
    };
    if (v.accent_color) |a| {
        s.accent = .{ .r = @truncate(a), .g = @truncate(a >> 8), .b = @truncate(a >> 16) };
    } else if (v.colorization) |c| {
        s.accent = .{ .r = @truncate(c >> 16), .g = @truncate(c >> 8), .b = @truncate(c) };
    }
    if (v.high_contrast) |h| s.contrast = if (h) .high else .normal;
    if (v.client_animation) |on| {
        s.animations = on;
        s.reduced_motion = !on;
    }
    if (v.caret_blink_ms) |ms| {
        if (ms == no_blink or ms == 0) {
            s.caret_blink = false;
        } else if (ms <= max_ms) {
            s.caret_blink = true;
            s.caret_blink_ms = ms * 2; // a whole cycle: on, then off, as GTK's cursor-blink-time
        }
    }
    if (v.double_click_ms) |ms| if (ms > 0 and ms <= max_ms) {
        s.double_click_ms = ms;
    };
    return s;
}

const testing = std.testing;

test "#1059: Windows' values as zui's settings" {
    const s = fromValues(.{ .apps_use_light_theme = 0, .accent_color = 0xff_d4_78_00, .high_contrast = true, .client_animation = false, .caret_blink_ms = 530, .double_click_ms = 500 });
    try testing.expectEqual(System.ColorScheme.dark, s.color_scheme.?);
    try testing.expectEqual(Color{ .r = 0x00, .g = 0x78, .b = 0xd4 }, s.accent.?); // 0xAABBGGRR
    try testing.expectEqual(System.Contrast.high, s.contrast.?);
    try testing.expect(s.reduced_motion.? and !s.animations.?);
    try testing.expect(s.caret_blink.?);
    try testing.expectEqual(1060, s.caret_blink_ms.?);
    try testing.expectEqual(500, s.double_click_ms.?);
    try testing.expectEqual(System.ColorScheme.light, fromValues(.{ .apps_use_light_theme = 1 }).color_scheme.?);
}

test "#1059: the colorization color when the registry has no accent; none of either, none" {
    try testing.expectEqual(Color{ .r = 0x12, .g = 0x34, .b = 0x56 }, fromValues(.{ .colorization = 0xc4_12_34_56 }).accent.?); // 0xAARRGGBB
    try testing.expectEqual(Color{ .r = 1, .g = 2, .b = 3 }, fromValues(.{ .accent_color = 0x00_03_02_01, .colorization = 0xff_ff_ff_ff }).accent.?);
    try testing.expectEqual(null, fromValues(.{}).accent);
}

test "#1059: values that aren't what Windows writes say nothing; a caret that never blinks doesn't" {
    const s = fromValues(.{ .apps_use_light_theme = 7, .caret_blink_ms = max_ms + 1, .double_click_ms = 0 });
    try testing.expectEqual(null, s.color_scheme);
    try testing.expectEqual(null, s.caret_blink);
    try testing.expectEqual(null, s.double_click_ms);
    try testing.expect(!fromValues(.{ .caret_blink_ms = no_blink }).caret_blink.?);
    try testing.expectEqual(null, fromValues(.{ .double_click_ms = max_ms + 1 }).double_click_ms);
    try testing.expectEqual(System{}, fromValues(.{}));
}
