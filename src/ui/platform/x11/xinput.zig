// SPDX-License-Identifier: MIT

//! The pointer through the X Input Extension 2 (XI2 protocol, version
//! 2.2: https://gitlab.freedesktop.org/xorg/proto/xorgproto/-/blob/master/specs/XI2proto.txt):
//! the requests an X11 window sends (`queryVersion`, `selectWindow`:
//! buttons, motion, crossings and device changes of the master devices;
//! `selectRoot`: the device hierarchy; `queryDevice`), the devices'
//! scroll valuators read from XIQueryDevice (`parseDevices`), XI2's
//! GenericEvents decoded (`deviceEvent`, `crossingEvent`), and smooth
//! scrolling (XI 2.1 § "Smooth scrolling"): a scroll valuator's change
//! since the last event, over its increment, is a scroll of that many
//! units, 15 pixels each (`Scroller`). A device's first event after the
//! pointer comes in, or after another device took over, only sets the
//! baseline.
//!
//! Buttons 4 to 7 are the core protocol's wheel (`press`); XI 2.1 sends
//! them as well, marked emulated, for devices with scroll valuators: the
//! window passes those over.
//!
//! Every length and count the server sends is checked before it's read:
//! an event that doesn't hold what it says is none (null), a device
//! list that doesn't is `Malformed`.
//!
//! ponytail: a touchpad is told by its name (touchpad, trackpad,
//! synaptics, glidepoint), scrolling with fingers: X has no source
//! axis; touch, pens and gestures (XI 2.2's touch events, 2.4's
//! gestures) are #930's; at most `max_devices` devices and `max_axes`
//! scroll valuators each.
//!
//! Portable: no syscalls, so its tests run everywhere.

const std = @import("std");
const wire = @import("wire.zig");
const Event = @import("../event.zig").Event;

/// XI2's minor opcodes zui sends.
pub const op = struct {
    pub const select_events = 46;
    pub const grab_device = 51;
    pub const ungrab_device = 52;
    pub const query_version = 47;
    pub const query_device = 48;
};

/// XI2 event types (a GenericEvent's `evtype`).
pub const ev = struct {
    pub const device_changed = 1;
    pub const button_press = 4;
    pub const button_release = 5;
    pub const motion = 6;
    pub const enter = 7;
    pub const leave = 8;
    pub const hierarchy = 11;
};

/// XI2.2: smooth scrolling (2.1) and what zui reads of 2.2.
pub const version = .{ 2, 2 };
/// A ButtonPress's flag: the server made it from a scroll valuator.
pub const pointer_emulated = 1 << 16;
/// A crossing's detail for the pointer moving into a child window.
pub const notify_inferior = 2;
/// The most devices kept from XIQueryDevice, and scroll valuators a
/// device.
pub const max_devices = 64;
pub const max_axes = 4;
/// Pixels a scroll unit (a wheel's notch) moves.
pub const pixels_per_unit = 15;

/// XIQueryVersion, asking for 2.2.
pub fn queryVersion(buf: *[8]u8, major: u8) []const u8 {
    var w = wire.Writer.begin(buf, major, op.query_version);
    w.card16(version[0]);
    w.card16(version[1]);
    return w.finish(2) catch unreachable;
}

/// The version XIQueryVersion's reply says, null when it's short.
pub fn versionOf(reply: []const u8) ?[2]u16 {
    if (reply.len < 12) return null;
    return .{ std.mem.readInt(u16, reply[8..10], .little), std.mem.readInt(u16, reply[10..12], .little) };
}

/// XISelectEvents on `window` for the master devices' buttons, motion,
/// crossings and device changes.
pub fn selectWindow(buf: *[20]u8, major: u8, window: u32) []const u8 {
    return select(buf, major, window, 1, pointer_mask);
}

/// The pointer's events a window selects and a grab takes.
const pointer_mask = 1 << ev.device_changed | 1 << ev.button_press | 1 << ev.button_release | 1 << ev.motion | 1 << ev.enter | 1 << ev.leave;

/// #793: XIGrabDevice of the master pointer `device` on `window` at
/// `time` (0: CurrentTime), as a menu takes the pointer: its events as
/// `selectWindow`'s, owner events on (over the client's own windows,
/// reported there; elsewhere to `window`), both devices asynchronous.
pub fn grabDevice(buf: *[28]u8, major: u8, window: u32, time: u32, device: u16) []const u8 {
    var w = wire.Writer.begin(buf, major, op.grab_device);
    w.card32(window);
    w.card32(time);
    w.card32(0); // cursor: the window's
    w.card16(device);
    w.card8(1); // grab mode Async
    w.card8(1); // paired device mode Async
    w.card8(1); // owner events
    w.skip(1);
    w.card16(1); // a 4-byte mask
    w.card32(pointer_mask);
    return w.finish(7) catch unreachable;
}

/// XIGrabDevice's reply's status: 0 Success; AlreadyGrabbed,
/// InvalidTime, NotViewable, Frozen; 255 for a reply too short to say.
pub fn grabStatus(reply: []const u8) u8 {
    return if (reply.len < 9) 255 else reply[8];
}

/// XIUngrabDevice of `device` at `time`: a button press's implicit grab
/// let go before the window manager takes the pointer (a move).
pub fn ungrabDevice(buf: *[12]u8, major: u8, device: u16, time: u32) []const u8 {
    var w = wire.Writer.begin(buf, major, op.ungrab_device);
    w.card32(time);
    w.card16(device);
    w.skip(2);
    return w.finish(3) catch unreachable;
}

/// XISelectEvents on the root for every device's hierarchy changes.
pub fn selectRoot(buf: *[20]u8, major: u8, root: u32) []const u8 {
    return select(buf, major, root, 0, 1 << ev.hierarchy);
}

fn select(buf: *[20]u8, major: u8, window: u32, device: u16, mask: u32) []const u8 {
    var w = wire.Writer.begin(buf, major, op.select_events);
    w.card32(window);
    w.card16(1); // one mask
    w.skip(2);
    w.card16(device);
    w.card16(1); // a 4-byte mask
    w.card32(mask);
    return w.finish(5) catch unreachable;
}

/// XIQueryDevice of every device.
pub fn queryDevice(buf: *[8]u8, major: u8) []const u8 {
    var w = wire.Writer.begin(buf, major, op.query_device);
    w.card16(0); // XIAllDevices
    w.skip(2);
    return w.finish(2) catch unreachable;
}

/// A scroll valuator: its number, its direction, how much of it is one
/// unit.
pub const Axis = struct { number: u16, vertical: bool, increment: f64 };

/// What zui keeps of a device: whether it's a touchpad (by name), and
/// its scroll valuators.
pub const Device = struct {
    id: u16,
    touchpad: bool = false,
    axes: [max_axes]Axis = undefined,
    n_axes: u8 = 0,
};

/// The devices XIQueryDevice listed (the first `max_devices`).
pub const Devices = struct {
    list: [max_devices]Device = undefined,
    len: usize = 0,
    /// #936: the first master pointer listed (its use MasterPointer),
    /// listed past `max_devices` too: the one a menu's grab takes
    /// before any XI2 event named one.
    pointer: ?u16 = null,

    pub fn find(d: *const Devices, id: u16) ?*const Device {
        for (d.list[0..d.len]) |*x| if (x.id == id) return x;
        return null;
    }
};

/// Reads XIQueryDevice's reply. `Malformed` when a device, its name or
/// a class runs past the reply, or a class is shorter than its header.
pub fn parseDevices(reply: []const u8) error{Malformed}!Devices {
    if (reply.len < 32 or reply[0] != 1) return error.Malformed;
    const n = std.mem.readInt(u16, reply[8..10], .little);
    var out: Devices = .{};
    var at: usize = 32;
    for (0..n) |_| {
        if (reply.len - at < 12) return error.Malformed;
        const id = std.mem.readInt(u16, reply[at..][0..2], .little);
        if (out.pointer == null and std.mem.readInt(u16, reply[at + 2 ..][0..2], .little) == 1) out.pointer = id;
        const n_classes = std.mem.readInt(u16, reply[at + 6 ..][0..2], .little);
        const name_len = std.mem.readInt(u16, reply[at + 8 ..][0..2], .little);
        at += 12;
        if (reply.len - at < wire.pad4(name_len)) return error.Malformed;
        const name = reply[at..][0..name_len];
        at += wire.pad4(name_len);
        var d: Device = .{ .id = id, .touchpad = isTouchpad(name) };
        for (0..n_classes) |_| {
            if (reply.len - at < 8) return error.Malformed;
            const kind = std.mem.readInt(u16, reply[at..][0..2], .little);
            const len = @as(usize, std.mem.readInt(u16, reply[at + 2 ..][0..2], .little)) * 4;
            if (len < 8 or reply.len - at < len) return error.Malformed;
            const c = reply[at..][0..len];
            at += len;
            if (kind != 3 or len < 24) continue; // XIScrollClass
            const kind_of = std.mem.readInt(u16, c[8..10], .little);
            const increment = fp3232(c[16..24]);
            if (kind_of < 1 or kind_of > 2 or increment == 0 or d.n_axes == max_axes) continue;
            d.axes[d.n_axes] = .{ .number = std.mem.readInt(u16, c[6..8], .little), .vertical = kind_of == 1, .increment = increment };
            d.n_axes += 1;
        }
        if (out.len < max_devices) {
            out.list[out.len] = d;
            out.len += 1;
        }
    }
    return out;
}

fn isTouchpad(name: []const u8) bool {
    for ([_][]const u8{ "touchpad", "trackpad", "synaptics", "glidepoint" }) |w| {
        if (std.ascii.findIgnoreCase(name, w) != null) return true;
    }
    return false;
}

/// An FP3232 (integral, then fraction of 2^32).
fn fp3232(b: *const [8]u8) f64 {
    const int: f64 = @floatFromInt(std.mem.readInt(i32, b[0..4], .little));
    const frac: f64 = @floatFromInt(std.mem.readInt(u32, b[4..8], .little));
    return int + frac / 4294967296.0;
}

/// An FP1616 as a float.
fn fp1616(b: *const [4]u8) f32 {
    return @as(f32, @floatFromInt(std.mem.readInt(i32, b, .little))) / 65536.0;
}

/// A GenericEvent's XI2 type, when it is long enough to say.
pub fn evtypeOf(b: []const u8) ?u16 {
    if (b.len < 32) return null;
    return std.mem.readInt(u16, b[8..10], .little);
}

/// A button press or release, or a motion (xXIDeviceEvent).
pub const Pointer = struct {
    evtype: u16,
    deviceid: u16,
    sourceid: u16,
    /// The server's time, in ms.
    time: u32,
    /// The button.
    detail: u32,
    /// The window it's for.
    event: u32,
    /// Where on the root window, and on the event's window.
    root_x: f32 = 0,
    root_y: f32 = 0,
    x: f32,
    y: f32,
    flags: u32,
    /// The effective real modifiers.
    mods: u8,
    /// The valuator mask, and the values of those set, in order.
    mask: []const u8,
    values: []const u8,

    /// Valuator `n`'s value in this event, null when it has none.
    pub fn valuator(p: *const Pointer, n: u16) ?f64 {
        const byte = n / 8;
        if (byte >= p.mask.len) return null;
        const bit: u3 = @intCast(n % 8);
        if (p.mask[byte] & (@as(u8, 1) << bit) == 0) return null;
        var i: usize = 0;
        for (p.mask[0..byte]) |m| i += @popCount(m);
        i += @popCount(p.mask[byte] & ((@as(u8, 1) << bit) - 1));
        return fp3232(p.values[i * 8 ..][0..8]);
    }
};

/// Decodes a button or motion event; null when it doesn't hold its
/// masks and values.
pub fn deviceEvent(b: []const u8) ?Pointer {
    if (b.len < 80) return null;
    const buttons: usize = @as(usize, std.mem.readInt(u16, b[48..50], .little)) * 4;
    const valuators: usize = @as(usize, std.mem.readInt(u16, b[50..52], .little)) * 4;
    if (b.len - 80 < buttons + valuators) return null;
    const mask = b[80 + buttons ..][0..valuators];
    const values = b[80 + buttons + valuators ..];
    var count: usize = 0;
    for (mask) |m| count += @popCount(m);
    if (values.len / 8 < count) return null;
    return .{
        .evtype = std.mem.readInt(u16, b[8..10], .little),
        .deviceid = std.mem.readInt(u16, b[10..12], .little),
        .time = std.mem.readInt(u32, b[12..16], .little),
        .detail = std.mem.readInt(u32, b[16..20], .little),
        .event = std.mem.readInt(u32, b[24..28], .little),
        .root_x = fp1616(b[32..36]),
        .root_y = fp1616(b[36..40]),
        .x = fp1616(b[40..44]),
        .y = fp1616(b[44..48]),
        .sourceid = std.mem.readInt(u16, b[52..54], .little),
        .flags = std.mem.readInt(u32, b[56..60], .little),
        .mods = b[72],
        .mask = mask,
        .values = values,
    };
}

/// The pointer coming in or going out (xXIEnterEvent).
pub const Crossing = struct {
    evtype: u16,
    sourceid: u16,
    /// Normal (0), or a grab's or ungrab's crossing.
    mode: u8 = 0,
    detail: u8,
    event: u32,
    x: f32,
    y: f32,
};

/// Decodes an enter or leave; null when it's short.
pub fn crossingEvent(b: []const u8) ?Crossing {
    if (b.len < 72) return null;
    const buttons: usize = @as(usize, std.mem.readInt(u16, b[50..52], .little)) * 4;
    if (b.len - 72 < buttons) return null;
    return .{
        .evtype = std.mem.readInt(u16, b[8..10], .little),
        .sourceid = std.mem.readInt(u16, b[16..18], .little),
        .mode = b[18],
        .detail = b[19],
        .event = std.mem.readInt(u32, b[24..28], .little),
        .x = fp1616(b[40..44]),
        .y = fp1616(b[44..48]),
    };
}

/// What a core or XI2 button number means: a button, or a wheel's notch
/// (4 up, 5 down, 6 left, 7 right).
pub const Press = union(enum) { button: Event.MouseButton, wheel: [2]f32 };

pub fn press(detail: u32) Press {
    return switch (detail) {
        1 => .{ .button = .left },
        2 => .{ .button = .middle },
        3 => .{ .button = .right },
        4 => .{ .wheel = .{ 0, -1 } },
        5 => .{ .wheel = .{ 0, 1 } },
        6 => .{ .wheel = .{ -1, 0 } },
        7 => .{ .wheel = .{ 1, 0 } },
        8 => .{ .button = .back },
        9 => .{ .button = .forward },
        else => .{ .button = .other },
    };
}

/// A wheel's notch as a scroll.
pub fn notch(d: [2]f32) Event.Scroll {
    return .{ .x = d[0] * pixels_per_unit, .y = d[1] * pixels_per_unit, .steps_x = d[0], .steps_y = d[1], .source = .wheel };
}

/// Smooth scrolling: each scroll valuator's last value, for the device
/// that sent it.
pub const Scroller = struct {
    source: u16 = 0,
    last: [max_axes]?f64 = @splat(null),
    /// The last motion of a wheel only set a baseline: the emulated
    /// buttons the server sends after it (`seeded`) are its notches.
    fresh: bool = false,

    /// The next value of each valuator only sets its baseline (the
    /// pointer came in).
    pub fn reset(s: *Scroller) void {
        s.last = @splat(null);
        s.fresh = false;
    }

    /// Whether an emulated wheel button from `source` stands for a notch
    /// its motion didn't give: the motion before it, the first after
    /// `reset` (the pointer came in), only set the baseline.
    pub fn seeded(s: *const Scroller, source: u16) bool {
        return s.fresh and s.source == source;
    }

    /// The scroll `p` makes on `dev` (its source device), null for none.
    pub fn scroll(s: *Scroller, dev: ?*const Device, p: *const Pointer) ?Event.Scroll {
        if (p.sourceid != s.source) {
            s.reset();
            s.source = p.sourceid;
        }
        s.fresh = false;
        const d = dev orelse return null;
        var units: [2]f64 = .{ 0, 0 };
        var baseline = false;
        for (d.axes[0..d.n_axes], s.last[0..d.n_axes]) |a, *last| {
            const v = p.valuator(a.number) orelse continue;
            if (!std.math.isFinite(v)) continue;
            if (last.*) |was| units[@intFromBool(a.vertical)] += (v - was) / a.increment else baseline = true;
            last.* = v;
        }
        if (units[0] == 0 and units[1] == 0) {
            s.fresh = baseline and !d.touchpad;
            return null;
        }
        const ux: f32 = @floatCast(std.math.clamp(units[0], -1e4, 1e4));
        const uy: f32 = @floatCast(std.math.clamp(units[1], -1e4, 1e4));
        var out: Event.Scroll = .{ .x = ux * pixels_per_unit, .y = uy * pixels_per_unit, .source = if (d.touchpad) .finger else .wheel };
        if (!d.touchpad) {
            out.steps_x = ux;
            out.steps_y = uy;
        }
        return out;
    }
};

// Test-only (and the fake server's): XI2 messages.

/// An XIQueryDevice reply (test-only): a master pointer (2) and its
/// slaves, a mouse (6) with a vertical wheel valuator 2 and a horizontal
/// one 3 (increment 1), a touchpad (7) with valuators 2 and 3 at
/// increment 50, the other way round, and a master keyboard (3).
pub fn testDevices(buf: []u8, seq: u16) []const u8 {
    var w: wire.Writer = .{ .buf = buf };
    w.card8(1);
    w.card8(op.query_device);
    w.card16(seq);
    w.card32(0);
    w.card16(4);
    w.skip(22);
    const devs = [_]struct { id: u16, use: u16, name: []const u8, axes: []const [2]u16, inc: i32 }{
        .{ .id = 2, .use = 1, .name = "Virtual core pointer", .axes = &.{}, .inc = 0 },
        .{ .id = 3, .use = 2, .name = "Virtual core keyboard", .axes = &.{}, .inc = 0 },
        .{ .id = 6, .use = 3, .name = "Logitech USB Mouse", .axes = &.{ .{ 2, 1 }, .{ 3, 2 } }, .inc = 1 },
        .{ .id = 7, .use = 3, .name = "SynPS/2 Synaptics TouchPad", .axes = &.{ .{ 3, 1 }, .{ 2, 2 } }, .inc = 50 },
    };
    for (devs) |d| {
        w.card16(d.id);
        w.card16(d.use);
        w.card16(if (d.use == 3) 2 else 0);
        w.card16(@intCast(1 + d.axes.len)); // a button class, then scroll ones
        w.card16(@intCast(d.name.len));
        w.card8(1);
        w.skip(1);
        w.bytes(d.name);
        w.card16(1); // ButtonClass, 7 buttons, no labels kept here
        w.card16(3);
        w.card16(d.id);
        w.card16(7);
        w.skip(4); // the state mask
        for (d.axes) |a| {
            w.card16(3);
            w.card16(6);
            w.card16(d.id);
            w.card16(a[0]);
            w.card16(a[1]);
            w.skip(2);
            w.card32(0);
            w.card32(@bitCast(d.inc));
            w.card32(0);
        }
    }
    std.mem.writeInt(u32, buf[4..8], @intCast((w.len - 32) / 4), .little);
    return buf[0..w.len];
}

/// Fields of a test event.
pub const TestPointer = struct {
    evtype: u16 = ev.motion,
    device: u16 = 2,
    source: u16 = 6,
    time: u32 = 0,
    detail: u32 = 0,
    window: u32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    flags: u32 = 0,
    mods: u8 = 0,
    /// Where on the root, when not where on the window.
    root: ?[2]f32 = null,
    /// Valuators set (number, value).
    valuators: []const struct { u16, f64 } = &.{},
};

/// An xXIDeviceEvent with extension opcode `major` (test-only).
pub fn testPointer(buf: []u8, major: u8, p: TestPointer) []const u8 {
    var w: wire.Writer = .{ .buf = buf };
    w.card8(wire.generic_event);
    w.card8(major);
    w.card16(0);
    w.card32(0);
    w.card16(p.evtype);
    w.card16(p.device);
    w.card32(p.time);
    w.card32(p.detail);
    w.card32(0); // root
    w.card32(p.window);
    w.card32(0); // child
    const root = p.root orelse .{ p.x, p.y };
    w.card32(@bitCast(@as(i32, @intFromFloat(root[0] * 65536))));
    w.card32(@bitCast(@as(i32, @intFromFloat(root[1] * 65536))));
    w.card32(@bitCast(@as(i32, @intFromFloat(p.x * 65536))));
    w.card32(@bitCast(@as(i32, @intFromFloat(p.y * 65536))));
    w.card16(1); // buttons
    w.card16(1); // valuators: 32 of them
    w.card16(p.source);
    w.skip(2);
    w.card32(p.flags);
    for (0..3) |_| w.card32(0);
    w.card32(p.mods);
    w.skip(4);
    w.card32(0); // buttons down
    var mask: u32 = 0;
    for (p.valuators) |v| mask |= @as(u32, 1) << @intCast(v[0]);
    w.card32(mask);
    for (0..32) |n| for (p.valuators) |v| if (v[0] == n) {
        const int = @floor(v[1]);
        w.card32(@bitCast(@as(i32, @intFromFloat(int))));
        w.card32(@intFromFloat((v[1] - int) * 4294967296.0));
    };
    std.mem.writeInt(u32, buf[4..8], @intCast((w.len - 32) / 4), .little);
    return buf[0..w.len];
}

/// An xXIEnterEvent (test-only).
pub fn testCrossing(buf: []u8, major: u8, evtype: u16, window: u32, x: f32, y: f32, detail: u8) []const u8 {
    var w: wire.Writer = .{ .buf = buf };
    w.card8(wire.generic_event);
    w.card8(major);
    w.card16(0);
    w.card32(0);
    w.card16(evtype);
    w.card16(2);
    w.card32(0);
    w.card16(6);
    w.card8(0);
    w.card8(detail);
    w.card32(0);
    w.card32(window);
    w.card32(0);
    for (0..2) |_| {
        w.card32(@bitCast(@as(i32, @intFromFloat(x * 65536))));
        w.card32(@bitCast(@as(i32, @intFromFloat(y * 65536))));
    }
    w.card8(1);
    w.card8(1);
    w.card16(0); // no buttons mask
    w.skip(20);
    std.mem.writeInt(u32, buf[4..8], @intCast((w.len - 32) / 4), .little);
    return buf[0..w.len];
}

const testing = std.testing;

test "#793: XIGrabDevice: the window, the time, the device, asynchronous with owner events, the pointer's mask; its status" {
    var buf: [28]u8 = undefined;
    const r = grabDevice(&buf, 131, 0x400001, 1234, 2);
    try testing.expectEqual(28, r.len);
    try testing.expectEqualSlices(u8, &.{ 131, op.grab_device, 7, 0 }, r[0..4]);
    try testing.expectEqual(0x400001, std.mem.readInt(u32, r[4..8], .little));
    try testing.expectEqual(1234, std.mem.readInt(u32, r[8..12], .little));
    try testing.expectEqual(0, std.mem.readInt(u32, r[12..16], .little)); // no cursor of its own
    try testing.expectEqual(2, std.mem.readInt(u16, r[16..18], .little));
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1 }, r[18..21]); // async, async, owner events
    try testing.expectEqual(1, std.mem.readInt(u16, r[22..24], .little));
    try testing.expectEqual(pointer_mask, std.mem.readInt(u32, r[24..28], .little));
    var reply: [32]u8 = @splat(0);
    reply[8] = 1;
    try testing.expectEqual(1, grabStatus(&reply));
    try testing.expectEqual(255, grabStatus(reply[0..8]));
}

test "x11: XI2 requests: version 2.2, masters' pointer events on the window, the hierarchy on the root" {
    var b8: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 131, 47, 2, 0, 2, 0, 2, 0 }, queryVersion(&b8, 131));
    var b20: [20]u8 = undefined;
    const win = selectWindow(&b20, 131, 0x400001);
    try testing.expectEqual(1, std.mem.readInt(u16, win[12..14], .little)); // XIAllMasterDevices
    try testing.expectEqual(0x1f2, std.mem.readInt(u32, win[16..20], .little));
    const root = selectRoot(&b20, 131, 0x100);
    try testing.expectEqual(0, std.mem.readInt(u16, root[12..14], .little));
    try testing.expectEqual(1 << 11, std.mem.readInt(u32, root[16..20], .little));
}

test "x11: XIQueryDevice: scroll valuators and touchpads by name, the master pointer (#936); lying lengths are Malformed" {
    var buf: [1024]u8 = undefined;
    const good = testDevices(&buf, 1);
    const d = try parseDevices(good);
    try testing.expectEqual(4, d.len);
    const mouse = d.find(6).?;
    try testing.expect(!mouse.touchpad);
    try testing.expectEqual(2, mouse.n_axes);
    try testing.expectEqual(Axis{ .number = 2, .vertical = true, .increment = 1 }, mouse.axes[0]);
    const pad = d.find(7).?;
    try testing.expect(pad.touchpad);
    try testing.expectEqual(Axis{ .number = 3, .vertical = true, .increment = 50 }, pad.axes[0]);
    try testing.expectEqual(null, d.find(9));
    // #936: the master pointer, the first listed of its use; none.
    try testing.expectEqual(2, d.pointer);
    var slave: [1024]u8 = undefined;
    @memcpy(slave[0..good.len], good);
    std.mem.writeInt(u16, slave[34..36], 3, .little);
    try testing.expectEqual(null, (try parseDevices(slave[0..good.len])).pointer);
    for (0..good.len) |n| {
        _ = parseDevices(good[0..n]) catch |e| try testing.expectEqual(error.Malformed, e);
    }
    var bad: [1024]u8 = undefined;
    for (0..good.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        @memcpy(bad[0..good.len], good);
        bad[i] ^= x;
        _ = parseDevices(bad[0..good.len]) catch |e| try testing.expectEqual(error.Malformed, e);
    };
    // A class shorter than its header would never end.
    @memcpy(bad[0..good.len], good);
    const first_class = 32 + 12 + wire.pad4("Virtual core pointer".len);
    std.mem.writeInt(u16, bad[first_class + 2 ..][0..2], 0, .little);
    try testing.expectError(error.Malformed, parseDevices(bad[0..good.len]));
}

test "x11: XI2 events: positions in 16.16, valuators by their mask; short ones are none" {
    var buf: [256]u8 = undefined;
    const b = testPointer(&buf, 131, .{ .evtype = ev.button_press, .detail = 3, .window = 9, .x = 10.5, .y = -2.25, .mods = 5, .valuators = &.{ .{ 0, 10.5 }, .{ 3, -7.25 } } });
    const p = deviceEvent(b).?;
    try testing.expectEqual(ev.button_press, p.evtype);
    try testing.expectEqual(3, p.detail);
    try testing.expectEqual(9, p.event);
    try testing.expectEqual(10.5, p.x);
    try testing.expectEqual(-2.25, p.y);
    try testing.expectEqual(5, p.mods);
    try testing.expectEqual(-7.25, p.valuator(3).?);
    try testing.expectEqual(10.5, p.valuator(0).?);
    try testing.expectEqual(null, p.valuator(2));
    try testing.expectEqual(null, p.valuator(4000));
    for (0..b.len) |n| if (deviceEvent(b[0..n])) |q| {
        // A prefix may still hold what it says (the last value cut is
        // then not claimed): never past it.
        _ = q.valuator(3);
    };
    // A valuator mask claiming more values than there are.
    var lie: [256]u8 = undefined;
    @memcpy(lie[0..b.len], b);
    lie[84] = 0xff;
    try testing.expectEqual(null, deviceEvent(lie[0..b.len]));
    std.mem.writeInt(u16, lie[48..50], 0xffff, .little);
    try testing.expectEqual(null, deviceEvent(lie[0..b.len]));
    const c = testCrossing(&buf, 131, ev.enter, 9, 4, 5, 0);
    try testing.expectEqual(Crossing{ .evtype = ev.enter, .sourceid = 6, .detail = 0, .event = 9, .x = 4, .y = 5 }, crossingEvent(c).?);
    try testing.expectEqual(null, crossingEvent(c[0..71]));
}

test "x11: smooth scrolling: a valuator's change over its increment, 15 px a unit; the first event sets the baseline" {
    var buf: [1024]u8 = undefined;
    const devs = try parseDevices(testDevices(&buf, 1));
    var s: Scroller = .{};
    var eb: [256]u8 = undefined;
    const at = struct {
        fn ptr(b: []u8, source: u16, v: []const struct { u16, f64 }) Pointer {
            return deviceEvent(testPointer(b, 131, .{ .source = source, .valuators = v })).?;
        }
    };
    try testing.expectEqual(null, s.scroll(devs.find(6), &at.ptr(&eb, 6, &.{.{ 2, 100 }})));
    const down = s.scroll(devs.find(6), &at.ptr(&eb, 6, &.{.{ 2, 101.5 }})).?;
    try testing.expectEqual(Event.Scroll{ .x = 0, .y = 22.5, .steps_y = 1.5, .source = .wheel }, down);
    // The horizontal axis's first value: its baseline only.
    try testing.expectEqual(null, s.scroll(devs.find(6), &at.ptr(&eb, 6, &.{.{ 3, -1 }})));
    try testing.expectEqual(Event.Scroll{ .x = -15, .y = 0, .steps_x = -1, .source = .wheel }, s.scroll(devs.find(6), &at.ptr(&eb, 6, &.{.{ 3, -2 }})).?);
    // The touchpad takes over: a new baseline, then fingers.
    try testing.expectEqual(null, s.scroll(devs.find(7), &at.ptr(&eb, 7, &.{.{ 3, 500 }})));
    try testing.expectEqual(Event.Scroll{ .x = 0, .y = -15, .source = .finger }, s.scroll(devs.find(7), &at.ptr(&eb, 7, &.{.{ 3, 450 }})).?);
    // Back on the mouse: its old baseline is gone.
    try testing.expectEqual(null, s.scroll(devs.find(6), &at.ptr(&eb, 6, &.{.{ 2, 300 }})));
    s.reset();
    try testing.expectEqual(null, s.scroll(devs.find(6), &at.ptr(&eb, 6, &.{.{ 2, 301 }})));
    try testing.expectEqual(null, s.scroll(null, &at.ptr(&eb, 9, &.{.{ 2, 400 }})));
    try testing.expectEqual(Press{ .wheel = .{ 0, 1 } }, press(5));
    try testing.expectEqual(Press{ .button = .back }, press(8));
    try testing.expectEqual(Press{ .button = .other }, press(12));
}
