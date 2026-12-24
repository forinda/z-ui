// SPDX-License-Identifier: MIT

//! The X resources a window reads from the root window's
//! RESOURCE_MANAGER property (what `xrdb` loads; the resource file
//! format of Xlib's resource manager, "Xlib - C Language X Interface"
//! § 15.1: https://www.x.org/releases/X11R7.7/doc/libX11/libX11/libX11.html#Resource_File_Syntax):
//! one `name: value` a line, `!` comments. zui reads three, by their
//! exact names, as GTK and Qt do: `Xft.dpi` (the scale, `scaleOf`:
//! 96 dpi is 1, 192 is 2), `Xcursor.size` and `Xcursor.theme` (the
//! cursor's, when `XCURSOR_SIZE` and `XCURSOR_THEME` don't say).
//!
//! Another client writes the property, so it's untrusted: at most
//! `max_bytes` read, a line cut short (the property longer than what
//! was read) dropped, numbers only in their plain forms and ranges, a
//! theme only a plain name (no path), the last valid line winning.
//!
//! ponytail: exact names only (no `*dpi` wildcards, classes or
//! continuation lines); no XSETTINGS (Xft/DPI, Gdk/WindowScalingFactor)
//! nor GDK_SCALE or QT_SCALE_FACTOR; one scale for the screen.
//!
//! Portable: no syscalls, so its tests run everywhere.

const std = @import("std");

/// The most of RESOURCE_MANAGER read.
pub const max_bytes = 64 << 10;
/// The longest cursor theme name taken.
pub const max_theme = 64;
/// The dpi range taken; outside it `Xft.dpi` is ignored.
pub const min_dpi = 48;
pub const max_dpi = 960;
/// The largest scale, in 1/120ths (4).
pub const max_scale120 = 480;

/// What the resources say (null: nothing valid).
pub const Resources = struct {
    dpi: ?f64 = null,
    cursor_size: ?u32 = null,
    theme_buf: [max_theme]u8 = undefined,
    theme_len: usize = 0,

    /// `Xcursor.theme`, null when unset.
    pub fn cursorTheme(r: *const Resources) ?[]const u8 {
        return if (r.theme_len == 0) null else r.theme_buf[0..r.theme_len];
    }
};

/// Reads `text` (RESOURCE_MANAGER's value); `cut`: the property is
/// longer than `text`, so its last line may be cut short.
pub fn parse(text: []const u8, cut: bool) Resources {
    var r: Resources = .{};
    var t = text;
    var partial = cut;
    if (t.len > max_bytes) {
        t = t[0..max_bytes];
        partial = true;
    }
    // A cut property's last line may be only part of one.
    if (partial) t = t[0..if (std.mem.lastIndexOfScalar(u8, t, '\n')) |i| i + 1 else 0];
    var lines = std.mem.splitScalar(u8, t, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t");
        if (line.len == 0 or line[0] == '!' or line[0] == '#') continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trimEnd(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        if (std.mem.eql(u8, name, "Xft.dpi")) {
            if (dpiOf(value)) |d| r.dpi = d;
        } else if (std.mem.eql(u8, name, "Xcursor.size")) {
            if (plainInt(value)) |n| if (n >= 1 and n <= 256) {
                r.cursor_size = n;
            };
        } else if (std.mem.eql(u8, name, "Xcursor.theme")) {
            if (plain(value)) {
                @memcpy(r.theme_buf[0..value.len], value);
                r.theme_len = value.len;
            }
        }
    }
    return r;
}

/// A dpi written as digits with at most one point, in range.
fn dpiOf(v: []const u8) ?f64 {
    if (v.len == 0 or v.len > 16) return null;
    var points: usize = 0;
    for (v) |c| switch (c) {
        '0'...'9' => {},
        '.' => points += 1,
        else => return null,
    };
    if (points > 1 or v[0] == '.') return null;
    const d = std.fmt.parseFloat(f64, v) catch return null;
    if (!std.math.isFinite(d) or d < min_dpi or d > max_dpi) return null;
    return d;
}

fn plainInt(v: []const u8) ?u32 {
    if (v.len == 0) return null;
    for (v) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(u32, v, 10) catch null;
}

/// A theme's name: 1 to `max_theme` letters, digits and `-_.+`, not
/// starting with a point (no path, no `..`).
fn plain(v: []const u8) bool {
    if (v.len == 0 or v.len > max_theme or v[0] == '.') return false;
    for (v) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '+' => {},
        else => return false,
    };
    return true;
}

/// The scale `Xft.dpi` gives, in 1/120ths as Wayland's fractional
/// scale: 1 under 96 dpi or none, else dpi / 96 to the nearest 1/120th,
/// at most `max_scale120`.
pub fn scaleOf(dpi: ?f64) u32 {
    const d = dpi orelse return 120;
    if (!std.math.isFinite(d) or d <= 96) return 120;
    const s: u32 = @intFromFloat(@round(@min(d, max_dpi) * 120 / 96));
    return std.math.clamp(s, 120, max_scale120);
}

const testing = std.testing;

test "x11: Xft.dpi and Xcursor's resources: exact names, last valid wins, comments and blanks passed over" {
    const r = parse("! comment\n*background: grey\nXft.antialias:\t1\nXft.dpi:\t120\n\n  Xcursor.size: 32\nXcursor.theme:\tAdwaita  \nXft.dpi: 144\nXft.dpi: nope\n", false);
    try testing.expectEqual(144, r.dpi.?);
    try testing.expectEqual(32, r.cursor_size.?);
    try testing.expectEqualStrings("Adwaita", r.cursorTheme().?);
    // The last line without its newline counts unless the property was
    // cut there.
    try testing.expectEqual(96, parse("Xft.dpi: 96", false).dpi.?);
    try testing.expectEqual(null, parse("Xft.dpi: 96", true).dpi);
    try testing.expectEqual(120, parse("Xft.dpi: 120\nXft.dpi: 19", true).dpi.?);
    try testing.expectEqual(null, parse("", false).dpi);
}

test "x11: hostile resources: numbers out of range or not plain, themes that are paths, huge text" {
    for ([_][]const u8{ "inf", "nan", "-96", "47.9", "961", "1e3", "0x60", "96.5.1", "", " ", "96abc" }) |v| {
        var buf: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "Xft.dpi: {s}\n", .{v});
        try testing.expectEqual(null, parse(line, false).dpi);
    }
    try testing.expectEqual(96.5, parse("Xft.dpi: 96.5\n", false).dpi.?);
    for ([_][]const u8{ "0", "257", "-1", "99999999999999999999", "3x" }) |v| {
        var buf: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "Xcursor.size: {s}\n", .{v});
        try testing.expectEqual(null, parse(line, false).cursor_size);
    }
    for ([_][]const u8{ "../../etc", "a/b", ".hidden", "with space", "tab\there", "\x00x", "é" }) |v| {
        var buf: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "Xcursor.theme: {s}\n", .{v});
        try testing.expectEqual(null, parse(line, false).cursorTheme());
    }
    const long: [max_theme + 1]u8 = @splat('a');
    var buf: [128]u8 = undefined;
    try testing.expectEqual(null, parse(try std.fmt.bufPrint(&buf, "Xcursor.theme: {s}\n", .{&long}), false).cursorTheme());
    try testing.expectEqualStrings(long[0..max_theme], parse(try std.fmt.bufPrint(&buf, "Xcursor.theme: {s}\n", .{long[0..max_theme]}), false).cursorTheme().?);
    // Past `max_bytes`: what's after isn't read, the line there cut.
    const big = try testing.allocator.alloc(u8, max_bytes + 64);
    defer testing.allocator.free(big);
    @memset(big, '!');
    big[0] = '\n';
    const tail = "\nXft.dpi: 192\n";
    @memcpy(big[big.len - tail.len ..], tail);
    try testing.expectEqual(null, parse(big, false).dpi);
    @memcpy(big[max_bytes - tail.len ..][0..tail.len], tail);
    try testing.expectEqual(192, parse(big, false).dpi.?);
    // Any bytes: an answer, never a panic.
    var prng: std.Random.DefaultPrng = .init(7);
    var noise: [256]u8 = undefined;
    for (0..500) |_| {
        prng.random().bytes(&noise);
        for (&noise) |*c| if (c.* % 7 == 0) {
            c.* = '\n';
        };
        _ = parse(&noise, prng.random().boolean());
    }
}

test "x11: the scale from Xft.dpi: 96 is 1, in 1/120 steps, at most 4" {
    try testing.expectEqual(120, scaleOf(null));
    try testing.expectEqual(120, scaleOf(72));
    try testing.expectEqual(120, scaleOf(96));
    try testing.expectEqual(150, scaleOf(120));
    try testing.expectEqual(180, scaleOf(144));
    try testing.expectEqual(240, scaleOf(192));
    try testing.expectEqual(121, scaleOf(96.8));
    try testing.expectEqual(max_scale120, scaleOf(960));
}
