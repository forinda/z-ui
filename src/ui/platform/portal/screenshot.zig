// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Picking a color from anywhere on screen through the Screenshot
//! portal's `PickColor` (an eyedropper): what the app hears back
//! (`Picked`, `readColor`: the `color` of the Request's `Response`) and
//! whether the portal can (`readVersion`: `PickColor` came with the
//! interface's version 2). This part builds and is tested everywhere;
//! the calls are in `portal/Desktop.zig` (`pickColor`, `canPickColor`),
//! as the FileChooser portal's are.
//!
//! The answer is untrusted: anything with the portal's name could send
//! it. Only `color` of type `(ddd)` is read, each channel a finite
//! number in 0..1, which the desktop measured in sRGB; anything else, or
//! no `color`, is a failure.
//!
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Screenshot.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Request.html.

const std = @import("std");
const wire = @import("../dbus/wire.zig");
const settings = @import("settings.zig");
const Color = @import("../../render/color.zig").Color;

/// The portal's interface.
pub const interface = "org.freedesktop.portal.Screenshot";
/// The interface version that has `PickColor`.
pub const min_version = 2;

/// How a pick went: the user picked a color, closed the picker
/// (Escape), or it failed (no portal, an answer that can't be read, the
/// bus went away).
pub const Result = enum { picked, cancelled, failed };

/// One answer to `Frame.pickColor` (`Frame.picked_colors`): the id the
/// call returned, how it went and, picked, the color (opaque).
pub const Picked = struct {
    id: u32,
    result: Result,
    color: Color = .transparent,
};

/// What reading an answer fails with.
pub const Error = wire.Error || error{NoColor};

/// The color in a `Response`'s results (`a{sv}`): its `color`, a `(ddd)`
/// of channels in 0..1. `NoColor` when there's none, it has another
/// type or a channel is out of range (NaN too); `Malformed` when the
/// results aren't `a{sv}`.
pub fn readColor(results: *wire.Reader) Error!Color {
    var dict = try results.array();
    if (!std.mem.eql(u8, dict.elem, "{sv}")) return error.Malformed;
    while (dict.peek() != null) {
        var e = try dict.structure();
        if (!std.mem.eql(u8, try e.string(), "color")) continue;
        var v = try e.variant();
        if (!std.mem.eql(u8, v.sig, "(ddd)")) return error.NoColor;
        return settings.colorOf(&v) orelse error.NoColor;
    }
    return error.NoColor;
}

/// The interface's version from `Properties.Get`'s reply (`v` holding a
/// `u`); `Malformed` for anything else.
pub fn readVersion(reply: *wire.Reader) wire.Error!u32 {
    var v = try reply.variant();
    return v.uint32();
}

const testing = std.testing;

/// A `Response`'s results: `a{sv}` with `key` → a variant of `sig`
/// holding `ds` as doubles (or, for "u", one uint32).
fn answer(buf: *std.ArrayList(u8), key: []const u8, sig: []const u8, ds: []const f64) !wire.Reader {
    var w: wire.Writer = .init(testing.allocator, buf);
    const a = try w.beginArray('{');
    try w.structure();
    try w.string("other");
    try w.variant("s");
    try w.string("ignored");
    try w.structure();
    try w.string(key);
    try w.variant(sig);
    if (std.mem.eql(u8, sig, "s")) {
        try w.string("red");
    } else if (std.mem.eql(u8, sig, "u")) {
        try w.uint32(1);
    } else {
        try w.structure();
        for (ds) |d| try w.double(d);
    }
    try w.endArray(a);
    return .init(buf.items, "a{sv}", .little);
}

test "#569: a picked color is read from `color`, (ddd) in 0..1, rounded to sRGB bytes" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var r = try answer(&buf, "color", "(ddd)", &.{ 1, 0.5, 0 });
    try testing.expectEqual(Color{ .r = 255, .g = 128, .b = 0, .a = 255 }, try readColor(&r));
}

test "#569: no color, another type or a channel out of range is NoColor; not a{sv} is Malformed" {
    const Case = struct { key: []const u8, sig: []const u8, ds: []const f64 };
    const cases = [_]Case{
        .{ .key = "colour", .sig = "(ddd)", .ds = &.{ 1, 0, 0 } },
        .{ .key = "color", .sig = "(dd)", .ds = &.{ 1, 0 } },
        .{ .key = "color", .sig = "(dddd)", .ds = &.{ 1, 0, 0, 1 } },
        .{ .key = "color", .sig = "s", .ds = &.{} },
        .{ .key = "color", .sig = "u", .ds = &.{} },
        .{ .key = "color", .sig = "(ddd)", .ds = &.{ 1.5, 0, 0 } },
        .{ .key = "color", .sig = "(ddd)", .ds = &.{ 0, -0.01, 0 } },
        .{ .key = "color", .sig = "(ddd)", .ds = &.{ 0, 0, std.math.nan(f64) } },
        .{ .key = "color", .sig = "(ddd)", .ds = &.{ 0, 0, std.math.inf(f64) } },
    };
    for (cases) |c| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        var r = try answer(&buf, c.key, c.sig, c.ds);
        try testing.expectError(error.NoColor, readColor(&r));
    }
    var r: wire.Reader = .init(&.{ 0, 0, 0, 0 }, "as", .little);
    try testing.expectError(error.Malformed, readColor(&r));
}

test "#569: every truncation of an answer is an error, never a panic" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    _ = try answer(&buf, "color", "(ddd)", &.{ 0.2, 0.4, 0.6 });
    for (0..buf.items.len) |n| {
        var r: wire.Reader = .init(buf.items[0..n], "a{sv}", .little);
        if (readColor(&r)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "#569: the version is a u in a variant; anything else is Malformed" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &buf);
    try w.variant("u");
    try w.uint32(2);
    var r: wire.Reader = .init(buf.items, "v", .little);
    try testing.expectEqual(2, try readVersion(&r));
    buf.clearRetainingCapacity();
    try w.variant("s");
    try w.string("2");
    r = .init(buf.items, "v", .little);
    try testing.expectError(error.Malformed, readVersion(&r));
    r = .init(buf.items, "u", .little);
    try testing.expectError(error.Malformed, readVersion(&r));
}
