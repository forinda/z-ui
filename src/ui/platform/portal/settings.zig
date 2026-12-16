// SPDX-License-Identifier: MIT

//! The desktop's settings an app follows (`System`, `Ui.system`): color
//! scheme, accent color, contrast, reduced motion, the caret's blink and
//! the double-click time; read from the Settings portal's replies.
//!
//! The portal answers `ReadAll(as namespaces)` with `a{sa{sv}}` (every
//! key of each namespace asked) and says what changes later with the
//! `SettingChanged(s namespace, s key, v value)` signal. Both come from
//! another process, so they're untrusted: `readAll` and `apply` take
//! what they know at the type they expect and leave the rest; a value of
//! another type or out of range leaves the field as it was (unless the
//! spec says what it means: `apply`). Nothing here
//! talks to the bus (`portal/Desktop.zig` does), so it builds and is
//! tested everywhere.
//!
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Settings.html
//! (`org.freedesktop.appearance`: color-scheme, accent-color, contrast,
//! reduced-motion); GNOME's schemas for the rest:
//! https://gitlab.gnome.org/GNOME/gsettings-desktop-schemas
//! (`org.gnome.desktop.interface`, `org.gnome.desktop.peripherals.mouse`,
//! `org.gnome.desktop.wm.preferences` `button-layout`).

const std = @import("std");
const wire = @import("../dbus/wire.zig");
const Color = @import("../../render/color.zig").Color;

/// What the desktop says about how apps should look and behave. Every
/// field is null until the desktop says it (no portal, an older one, or
/// another desktop that doesn't have the key): then the app's own choice
/// stands.
pub const System = struct {
    /// Dark or light, or no preference.
    color_scheme: ?ColorScheme = null,
    /// The user's accent color, opaque.
    accent: ?Color = null,
    /// Whether the user asked for more contrast.
    contrast: ?Contrast = null,
    /// The desktop-wide "reduce motion" (`org.freedesktop.appearance`).
    reduced_motion: ?bool = null,
    /// GNOME's "animations" switch (`enable-animations`): off means
    /// reduce motion too. `reduceMotion` reads both.
    animations: ?bool = null,
    /// Whether the text caret blinks.
    caret_blink: ?bool = null,
    /// How long one blink takes, on and off, in ms.
    caret_blink_ms: ?u32 = null,
    /// Two clicks closer than this (ms) are a double click.
    double_click_ms: ?u32 = null,
    /// Where the window's buttons go and in what order
    /// (`org.gnome.desktop.wm.preferences` `button-layout`, what GTK
    /// calls `gtk-decoration-layout`).
    button_layout: ?ButtonLayout = null,
    /// A 24-hour clock (true) or a 12-hour one (GNOME's
    /// `clock-format`; KDE follows the locale, read with #440).
    /// `Frame.clock` gives it to widgets showing times.
    clock_24h: ?bool = null,

    /// The color schemes the portal names.
    pub const ColorScheme = enum { no_preference, dark, light };
    /// The contrast levels the portal names.
    pub const Contrast = enum { normal, high };

    /// A window button a title bar can show.
    pub const Button = enum { minimize, maximize, close };

    /// The window buttons at each end of a title bar, in order, from the
    /// start (left) and the end (right); null past the last.
    pub const ButtonLayout = struct {
        start: [3]?Button = .{ null, null, null },
        end: [3]?Button = .{ null, null, null },

        /// The layout without a desktop's: all three at the end.
        pub const default: ButtonLayout = .{ .end = .{ .minimize, .maximize, .close } };

        /// Longest `button-layout` text read; longer is no layout.
        pub const max_text = 256;

        /// Reads GNOME's `button-layout`: names before the colon go at
        /// the start, after it at the end (no colon: all at the start, as
        /// GTK reads it), separated by commas. Names other than
        /// minimize, maximize and close (`appmenu`, `icon`, `spacer`) are
        /// skipped, a button named twice is kept where it came first.
        /// Null past `max_text` bytes.
        pub fn parse(text: []const u8) ?ButtonLayout {
            if (text.len > max_text) return null;
            var l: ButtonLayout = .{};
            var seen: [3]bool = .{ false, false, false };
            const colon = std.mem.indexOfScalar(u8, text, ':');
            const sides = [2][]const u8{ text[0 .. colon orelse text.len], if (colon) |c| text[c + 1 ..] else "" };
            for (sides, [2]*[3]?Button{ &l.start, &l.end }) |side, out| {
                var n: usize = 0;
                var it = std.mem.splitScalar(u8, side, ',');
                while (it.next()) |raw| {
                    const b = std.meta.stringToEnum(Button, std.mem.trim(u8, raw, " ")) orelse continue;
                    if (seen[@backingInt(b)]) continue;
                    seen[@backingInt(b)] = true;
                    out[n] = b;
                    n += 1;
                }
            }
            return l;
        }
    };

    /// Whether motion should be cut down: the desktop asked to reduce
    /// it, or turned animations off. False when it said neither.
    pub fn reduceMotion(s: System) bool {
        return (s.reduced_motion orelse false) or !(s.animations orelse true);
    }
};

/// The namespaces `ReadAll` is asked for: the ones `apply` reads.
pub const namespaces = [_][]const u8{
    "org.freedesktop.appearance",
    "org.gnome.desktop.interface",
    "org.gnome.desktop.peripherals.mouse",
    "org.gnome.desktop.wm.preferences",
};

/// Keys `readAll` looks at, at most, over every namespace: a reply
/// past that is read that far.
pub const max_keys = 4096;

/// Longest time (ms) taken for a blink or a double click; longer is
/// left out as nonsense.
const max_ms = 10_000;

/// Reads a `ReadAll` reply (`a{sa{sv}}`, `r` at its start) into `s`,
/// at most `max_keys` keys. `Malformed` if the body isn't that; what was
/// read before stays in `s`.
pub fn readAll(s: *System, r: *wire.Reader) wire.Error!void {
    var groups = try r.array();
    var budget: usize = max_keys;
    while (groups.peek() != null) {
        var group = try groups.structure();
        const namespace = try group.string();
        var entries = try group.array();
        while (entries.peek() != null) {
            if (budget == 0) return;
            budget -= 1;
            var entry = try entries.structure();
            const key = try entry.string();
            var value = try entry.variant();
            _ = apply(s, namespace, key, &value);
        }
    }
}

/// Reads a `SettingChanged` signal's body (`ssv`) into `s`; returns
/// whether a field changed. `Malformed` if the body isn't that.
pub fn readChange(s: *System, r: *wire.Reader) wire.Error!bool {
    const namespace = try r.string();
    const key = try r.string();
    var value = try r.variant();
    return apply(s, namespace, key, &value);
}

/// Sets the field `namespace`/`key` names from `value` (a reader of the
/// variant's contents). Unknown keys, other types and values out of
/// range leave `s` as it was, except where the spec gives them a
/// meaning: an unknown color scheme, contrast or reduced-motion number is
/// no preference, an accent out of range unsets it. Returns whether a
/// field changed.
pub fn apply(s: *System, namespace: []const u8, key: []const u8, value: *wire.Reader) bool {
    const before = s.*;
    const eql = std.mem.eql;
    if (eql(u8, namespace, "org.freedesktop.appearance")) {
        if (eql(u8, key, "color-scheme")) {
            if (value.uint32()) |v| s.color_scheme = switch (v) {
                1 => .dark,
                2 => .light,
                else => .no_preference,
            } else |_| {}
        } else if (eql(u8, key, "accent-color")) {
            // Out of range is the desktop unsetting it; another type is no accent at all.
            if (eql(u8, value.sig, "(ddd)")) s.accent = colorOf(value);
        } else if (eql(u8, key, "contrast")) {
            // Unknown numbers are no preference, as the spec says.
            if (value.uint32()) |v| s.contrast = if (v == 1) .high else .normal else |_| {}
        } else if (eql(u8, key, "reduced-motion")) {
            if (value.uint32()) |v| s.reduced_motion = v == 1 else |_| {}
        }
    } else if (eql(u8, namespace, "org.gnome.desktop.interface")) {
        if (eql(u8, key, "enable-animations")) {
            if (value.boolean()) |v| s.animations = v else |_| {}
        } else if (eql(u8, key, "cursor-blink")) {
            if (value.boolean()) |v| s.caret_blink = v else |_| {}
        } else if (eql(u8, key, "cursor-blink-time")) {
            if (msOf(value)) |v| s.caret_blink_ms = v;
        } else if (eql(u8, key, "clock-format")) {
            if (value.string()) |v| {
                if (eql(u8, v, "24h")) s.clock_24h = true else if (eql(u8, v, "12h")) s.clock_24h = false;
            } else |_| {}
        }
    } else if (eql(u8, namespace, "org.gnome.desktop.peripherals.mouse")) {
        if (eql(u8, key, "double-click")) {
            if (msOf(value)) |v| s.double_click_ms = v;
        }
    } else if (eql(u8, namespace, "org.gnome.desktop.wm.preferences")) {
        if (eql(u8, key, "button-layout")) {
            if (value.string()) |v| {
                if (System.ButtonLayout.parse(v)) |l| s.button_layout = l;
            } else |_| {}
        }
    }
    return !std.meta.eql(before, s.*);
}

/// A color from a `(ddd)`, each channel in 0..1 (an accent, a color
/// picked from the screen); null when one is outside (NaN too): for an
/// accent "unset", as the spec says.
pub fn colorOf(value: *wire.Reader) ?Color {
    var rgb = value.structure() catch return null;
    var c: [3]u8 = undefined;
    for (&c) |*ch| {
        const v = rgb.double() catch return null;
        if (!(v >= 0 and v <= 1)) return null; // NaN too
        ch.* = @intFromFloat(@round(v * 255));
    }
    return .{ .r = c[0], .g = c[1], .b = c[2], .a = 255 };
}

/// A time in ms (`i`), 1 to `max_ms`.
fn msOf(value: *wire.Reader) ?u32 {
    const v = value.int32() catch return null;
    return if (v > 0 and v <= max_ms) @intCast(v) else null;
}

const testing = std.testing;

/// One setting for `replyOf`.
const Entry = struct {
    ns: []const u8,
    key: []const u8,
    sig: []const u8,
    value: union(enum) { u: u32, i: i32, b: bool, s: []const u8, ddd: [3]f64 },
};

fn writeValue(w: *wire.Writer, e: Entry) !void {
    try w.variant(e.sig);
    switch (e.value) {
        .u => |v| try w.uint32(v),
        .i => |v| try w.int32(v),
        .b => |v| try w.boolean(v),
        .s => |v| try w.string(v),
        .ddd => |v| {
            try w.structure();
            for (v) |x| try w.double(x);
        },
    }
}

/// A `ReadAll` reply body holding `entries`, grouped by namespace in
/// the order they come.
fn replyOf(out: *std.ArrayList(u8), entries: []const Entry) !void {
    var w: wire.Writer = .init(testing.allocator, out);
    const outer = try w.beginArray('{');
    var i: usize = 0;
    while (i < entries.len) {
        const ns = entries[i].ns;
        try w.structure();
        try w.string(ns);
        const inner = try w.beginArray('{');
        while (i < entries.len and std.mem.eql(u8, entries[i].ns, ns)) : (i += 1) {
            try w.structure();
            try w.string(entries[i].key);
            try writeValue(&w, entries[i]);
        }
        try w.endArray(inner);
    }
    try w.endArray(outer);
}

const gnome_reply = [_]Entry{
    .{ .ns = "org.gnome.desktop.interface", .key = "enable-animations", .sig = "b", .value = .{ .b = false } },
    .{ .ns = "org.gnome.desktop.interface", .key = "cursor-blink", .sig = "b", .value = .{ .b = true } },
    .{ .ns = "org.gnome.desktop.interface", .key = "gtk-theme", .sig = "s", .value = .{ .s = "Yaru-dark" } },
    .{ .ns = "org.gnome.desktop.interface", .key = "cursor-blink-time", .sig = "i", .value = .{ .i = 1200 } },
    .{ .ns = "org.gnome.desktop.interface", .key = "clock-format", .sig = "s", .value = .{ .s = "12h" } },
    .{ .ns = "org.gnome.desktop.peripherals.mouse", .key = "double-click", .sig = "i", .value = .{ .i = 400 } },
    .{ .ns = "org.freedesktop.appearance", .key = "contrast", .sig = "u", .value = .{ .u = 1 } },
    .{ .ns = "org.freedesktop.appearance", .key = "color-scheme", .sig = "u", .value = .{ .u = 1 } },
    .{ .ns = "org.freedesktop.appearance", .key = "reduced-motion", .sig = "u", .value = .{ .u = 0 } },
    .{ .ns = "org.freedesktop.appearance", .key = "accent-color", .sig = "(ddd)", .value = .{ .ddd = .{ 0.92941176891326904, 0.35686275362968445, 0.0 } } },
};

test "a ReadAll reply as GNOME sends it fills every field" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try replyOf(&body, &gnome_reply);
    var s: System = .{};
    var r: wire.Reader = .init(body.items, "a{sa{sv}}", .little);
    try readAll(&s, &r);
    try testing.expectEqual(.dark, s.color_scheme.?);
    try testing.expectEqual(Color.hex(0xed5b00), s.accent.?);
    try testing.expectEqual(.high, s.contrast.?);
    try testing.expectEqual(false, s.reduced_motion.?);
    try testing.expectEqual(false, s.animations.?);
    try testing.expect(s.reduceMotion()); // animations off
    try testing.expectEqual(true, s.caret_blink.?);
    try testing.expectEqual(1200, s.caret_blink_ms.?);
    try testing.expectEqual(400, s.double_click_ms.?);
    try testing.expectEqual(false, s.clock_24h.?);
}

test "#577: GNOME's clock format: 24h and 12h; anything else or another type leaves it" {
    var s: System = .{};
    const cases = [_]struct { Entry, ?bool }{
        .{ .{ .ns = "org.gnome.desktop.interface", .key = "clock-format", .sig = "s", .value = .{ .s = "24h" } }, true },
        .{ .{ .ns = "org.gnome.desktop.interface", .key = "clock-format", .sig = "s", .value = .{ .s = "13h" } }, true },
        .{ .{ .ns = "org.gnome.desktop.interface", .key = "clock-format", .sig = "s", .value = .{ .s = "12h" } }, false },
        .{ .{ .ns = "org.gnome.desktop.interface", .key = "clock-format", .sig = "u", .value = .{ .u = 24 } }, false },
    };
    for (cases) |c| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        try replyOf(&body, &.{c[0]});
        var r: wire.Reader = .init(body.items, "a{sa{sv}}", .little);
        try readAll(&s, &r);
        try testing.expectEqual(c[1], s.clock_24h);
    }
}

test "values of the wrong type or out of range leave the field alone" {
    const bad = [_]Entry{
        .{ .ns = "org.freedesktop.appearance", .key = "color-scheme", .sig = "s", .value = .{ .s = "dark" } },
        .{ .ns = "org.freedesktop.appearance", .key = "contrast", .sig = "i", .value = .{ .i = 1 } },
        .{ .ns = "org.gnome.desktop.interface", .key = "cursor-blink-time", .sig = "i", .value = .{ .i = -5 } },
        .{ .ns = "org.gnome.desktop.peripherals.mouse", .key = "double-click", .sig = "i", .value = .{ .i = 1_000_000 } },
        // A key of ours in a namespace that isn't.
        .{ .ns = "org.example", .key = "color-scheme", .sig = "u", .value = .{ .u = 2 } },
    };
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try replyOf(&body, &bad);
    var s: System = .{ .contrast = .normal };
    var r: wire.Reader = .init(body.items, "a{sa{sv}}", .little);
    try readAll(&s, &r);
    try testing.expectEqual(System{ .contrast = .normal }, s);
    // An unknown color scheme number is no preference, as the spec says
    // ("other values should be treated as no preference").
    var one: std.ArrayList(u8) = .empty;
    defer one.deinit(testing.allocator);
    try replyOf(&one, &.{.{ .ns = "org.freedesktop.appearance", .key = "color-scheme", .sig = "u", .value = .{ .u = 9 } }});
    r = .init(one.items, "a{sa{sv}}", .little);
    try readAll(&s, &r);
    try testing.expectEqual(.no_preference, s.color_scheme.?);
}

test "a SettingChanged changes one field and says so; the same value again changes nothing" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.string("org.freedesktop.appearance");
    try w.string("color-scheme");
    try w.variant("u");
    try w.uint32(2);
    var s: System = .{ .color_scheme = .dark };
    var r: wire.Reader = .init(body.items, "ssv", .little);
    try testing.expect(try readChange(&s, &r));
    try testing.expectEqual(.light, s.color_scheme.?);
    r = .init(body.items, "ssv", .little);
    try testing.expect(!try readChange(&s, &r));
    // Another signature is malformed.
    r = .init(body.items, "ss", .little);
    try testing.expectError(error.Malformed, readChange(&s, &r));
}

test "a ReadAll reply cut anywhere is an error or a partial read, never a crash" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try replyOf(&body, &gnome_reply);
    for (0..body.items.len) |n| {
        var s: System = .{};
        var r: wire.Reader = .init(body.items[0..n], "a{sa{sv}}", .little);
        readAll(&s, &r) catch continue;
    }
}

/// A `SettingChanged` body for `e`.
fn changeOf(out: *std.ArrayList(u8), e: Entry) !wire.Reader {
    var w: wire.Writer = .init(testing.allocator, out);
    try w.string(e.ns);
    try w.string(e.key);
    try writeValue(&w, e);
    return .init(out.items, "ssv", .little);
}

test "unknown contrast and reduced-motion numbers are no preference, as the spec says" {
    var s: System = .{ .contrast = .high, .reduced_motion = true, .animations = true };
    for ([_][]const u8{ "contrast", "reduced-motion" }) |key| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var r = try changeOf(&body, .{ .ns = "org.freedesktop.appearance", .key = key, .sig = "u", .value = .{ .u = 7 } });
        try testing.expect(try readChange(&s, &r));
    }
    try testing.expectEqual(.normal, s.contrast.?);
    try testing.expectEqual(false, s.reduced_motion.?);
    try testing.expect(!s.reduceMotion()); // GNOME's animations still on
}

test "an accent out of range unsets it; another type, even (dddd), leaves it" {
    var s: System = .{ .accent = .hex(0xed5b00) };
    // (dddd): the first three doubles would read as an accent.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.string("org.freedesktop.appearance");
    try w.string("accent-color");
    try w.variant("(dddd)");
    try w.structure();
    for ([_]f64{ 0, 0, 1, 0 }) |x| try w.double(x);
    var r: wire.Reader = .init(body.items, "ssv", .little);
    try testing.expect(!try readChange(&s, &r));
    try testing.expectEqual(Color.hex(0xed5b00), s.accent.?);
    // A string: left alone.
    body.clearRetainingCapacity();
    r = try changeOf(&body, .{ .ns = "org.freedesktop.appearance", .key = "accent-color", .sig = "s", .value = .{ .s = "blue" } });
    try testing.expect(!try readChange(&s, &r));
    try testing.expectEqual(Color.hex(0xed5b00), s.accent.?);
    // (ddd) out of [0, 1]: the desktop unset it.
    body.clearRetainingCapacity();
    r = try changeOf(&body, .{ .ns = "org.freedesktop.appearance", .key = "accent-color", .sig = "(ddd)", .value = .{ .ddd = .{ -1, -1, -1 } } });
    try testing.expect(try readChange(&s, &r));
    try testing.expectEqual(null, s.accent);
}

test "a button layout puts each button on the side and in the order it names" {
    const B = System.Button;
    const L = System.ButtonLayout;
    try testing.expectEqual(L{ .start = .{ .close, .minimize, .maximize } }, L.parse("close,minimize,maximize:").?);
    try testing.expectEqual(L{ .end = .{ .minimize, .maximize, .close } }, L.parse("appmenu:minimize,maximize,close").?);
    try testing.expectEqual(L{ .end = .{ .close, null, null } }, L.parse(":close").?);
    try testing.expectEqual(L{ .start = .{ .close, null, null }, .end = .{ .maximize, null, null } }, L.parse("close:maximize").?);
    // No colon: everything on the start side, as GTK reads it.
    try testing.expectEqual(L{ .start = .{ .minimize, .close, null } }, L.parse("minimize,close").?);
    // Names it doesn't know are skipped, a button named twice kept where it first came.
    try testing.expectEqual(L{ .end = .{ .close, null, null } }, L.parse("icon,spacer:spacer,close,close").?);
    try testing.expectEqual(L{ .start = .{ .close, null, null } }, L.parse("close:close").?);
    try testing.expectEqual(L{}, L.parse("").?);
    // Split at the first colon only, as GTK does: ":close" names nothing.
    try testing.expectEqual(L{}, L.parse("a,,b::close").?);
    try testing.expectEqual(B.close, L.default.end[2].?);
}

test "a button layout too long to be real is no layout" {
    var buf: [System.ButtonLayout.max_text + 1]u8 = undefined;
    @memset(&buf, ',');
    @memcpy(buf[0..6], "close:");
    try testing.expectEqual(null, System.ButtonLayout.parse(&buf));
}

test "the desktop's button layout comes through the portal; another type leaves it" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try replyOf(&body, &.{
        .{ .ns = "org.gnome.desktop.wm.preferences", .key = "button-layout", .sig = "s", .value = .{ .s = "close,maximize:" } },
    });
    var s: System = .{};
    var r: wire.Reader = .init(body.items, "a{sa{sv}}", .little);
    try readAll(&s, &r);
    try testing.expectEqual(System.ButtonLayout{ .start = .{ .close, .maximize, null } }, s.button_layout.?);
    body.clearRetainingCapacity();
    try replyOf(&body, &.{
        .{ .ns = "org.gnome.desktop.wm.preferences", .key = "button-layout", .sig = "u", .value = .{ .u = 3 } },
    });
    r = .init(body.items, "a{sa{sv}}", .little);
    try readAll(&s, &r);
    try testing.expectEqual(System.ButtonLayout{ .start = .{ .close, .maximize, null } }, s.button_layout.?);
}

test "ReadAll asks for every namespace apply reads" {
    for ([_][]const u8{ "org.freedesktop.appearance", "org.gnome.desktop.interface", "org.gnome.desktop.peripherals.mouse", "org.gnome.desktop.wm.preferences" }) |want| {
        for (namespaces) |n| {
            if (std.mem.eql(u8, n, want)) break;
        } else return error.TestExpectedEqual;
    }
}
