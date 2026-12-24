// SPDX-License-Identifier: MIT

//! The pointer through the X Input Extension 2 (XI2 protocol, version
//! 2.4: https://gitlab.freedesktop.org/xorg/proto/xorgproto/-/blob/master/specs/XI2proto.txt):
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
//! #930: XI 2.2's touch events (a touch is a device event, its detail
//! the touch id: `deviceEvent`), a device's TouchClass (direct: a
//! touchscreen; dependent: a touchpad's fingers) and its valuators'
//! labels (`Labels`: a pen is a slave pointer with an "Abs Pressure"
//! valuator and no touch; `Pen`, `penValues`), XI 2.4's pinch and
//! swipe gestures (`gestureEvent`). `selectWindow` asks for what the
//! version the server agreed has.
//!
//! ponytail: a touchpad is told by its name (touchpad, trackpad,
//! synaptics, glidepoint), scrolling with fingers: X has no source
//! axis; an eraser by its name ("eraser"), every other tool a pen; no
//! pen distance, rotation or slider; at most `max_devices` devices and
//! `max_axes` scroll valuators each.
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
    // #930: XI 2.2's touches, XI 2.4's gestures.
    pub const touch_begin = 18;
    pub const touch_update = 19;
    pub const touch_end = 20;
    pub const pinch_begin = 27;
    pub const pinch_update = 28;
    pub const pinch_end = 29;
    pub const swipe_begin = 30;
    pub const swipe_update = 31;
    pub const swipe_end = 32;
};

/// XI 2.4: smooth scrolling (2.1), touch (2.2), gestures (2.4).
pub const version = .{ 2, 4 };
/// A gesture's end flag: cancelled (XIGesturePinchEventCancelled,
/// XIGestureSwipeEventCancelled).
pub const gesture_cancelled = 1;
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

/// XIQueryVersion, asking for 2.4.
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
/// crossings and device changes; at 2.`minor` (the version the server
/// agreed) 2.2's touches and 2.4's gestures too.
pub fn selectWindow(buf: *[24]u8, major: u8, window: u32, minor: u16) []const u8 {
    var mask: u64 = pointer_mask;
    if (minor >= 2) mask |= touch_mask;
    if (minor >= 4) mask |= gesture_mask;
    return select(buf, major, window, 1, mask);
}

/// A touch's three events (selected together or not at all, XI 2.2),
/// and the gestures'.
const touch_mask = 1 << ev.touch_begin | 1 << ev.touch_update | 1 << ev.touch_end;
const gesture_mask: u64 = 0x3f << ev.pinch_begin;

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
pub fn selectRoot(buf: *[24]u8, major: u8, root: u32) []const u8 {
    return select(buf, major, root, 0, 1 << ev.hierarchy);
}

/// One mask of 4 bytes, or 8 when it has a bit past 31.
fn select(buf: *[24]u8, major: u8, window: u32, device: u16, mask: u64) []const u8 {
    const units: u16 = if (mask >> 32 != 0) 2 else 1;
    var w = wire.Writer.begin(buf, major, op.select_events);
    w.card32(window);
    w.card16(1); // one mask
    w.skip(2);
    w.card16(device);
    w.card16(units);
    w.card32(@truncate(mask));
    if (units == 2) w.card32(@intCast(mask >> 32));
    return w.finish(@intCast(4 + units)) catch unreachable;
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
/// its scroll valuators; #930: its touch mode, and a pen's valuators.
pub const Device = struct {
    id: u16,
    touchpad: bool = false,
    axes: [max_axes]Axis = undefined,
    n_axes: u8 = 0,
    touch: Touch = .none,
    pen: ?Pen = null,

    /// A TouchClass's mode: direct (a touchscreen: the touch is where it
    /// is), dependent (a touchpad: the pointer moves).
    pub const Touch = enum { none, direct, dependent };
};

/// The atoms valuators are labelled with that zui reads (the X server's
/// XI_PROP's names: "Abs Pressure", "Abs Tilt X", "Abs Tilt Y"; 0: not
/// interned, never matched).
pub const Labels = struct { pressure: u32 = 0, tilt_x: u32 = 0, tilt_y: u32 = 0 };

/// A valuator: its number, its range.
pub const Range = struct { number: u16, min: f64, max: f64 };

/// A pen's valuators (a tablet tool's slave device), and whether it's an
/// eraser.
pub const Pen = struct {
    eraser: bool = false,
    pressure: ?Range = null,
    tilt_x: ?Range = null,
    tilt_y: ?Range = null,
};

/// What a pen senses, as the last event said it.
pub const PenValues = struct { pressure: f32 = 0, tilt_x: f32 = 0, tilt_y: f32 = 0 };

/// `last` with what `p` says of `pen`'s valuators: the pressure over its
/// range, 0 to 1 (a range of no width says nothing), the tilts in
/// degrees, within ±90. A valuator `p` doesn't hold keeps its value.
pub fn penValues(pen: *const Pen, p: *const Pointer, last: PenValues) PenValues {
    var out = last;
    if (pen.pressure) |r| if (p.valuator(r.number)) |v| {
        const span = r.max - r.min;
        const f = (v - r.min) / span;
        if (std.math.isFinite(f) and span > 0) out.pressure = @floatCast(std.math.clamp(f, 0, 1));
    };
    if (pen.tilt_x) |r| if (p.valuator(r.number)) |v| if (std.math.isFinite(v)) {
        out.tilt_x = @floatCast(std.math.clamp(v, -90, 90));
    };
    if (pen.tilt_y) |r| if (p.valuator(r.number)) |v| if (std.math.isFinite(v)) {
        out.tilt_y = @floatCast(std.math.clamp(v, -90, 90));
    };
    return out;
}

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

/// Reads XIQueryDevice's reply, valuators by `labels`. `Malformed` when
/// a device, its name or a class runs past the reply, or a class is
/// shorter than its header; a class shorter than its kind's is passed
/// over.
pub fn parseDevices(reply: []const u8, labels: Labels) error{Malformed}!Devices {
    if (reply.len < 32 or reply[0] != 1) return error.Malformed;
    const n = std.mem.readInt(u16, reply[8..10], .little);
    var out: Devices = .{};
    var at: usize = 32;
    for (0..n) |_| {
        if (reply.len - at < 12) return error.Malformed;
        const id = std.mem.readInt(u16, reply[at..][0..2], .little);
        const use = std.mem.readInt(u16, reply[at + 2 ..][0..2], .little);
        if (out.pointer == null and use == 1) out.pointer = id;
        const n_classes = std.mem.readInt(u16, reply[at + 6 ..][0..2], .little);
        const name_len = std.mem.readInt(u16, reply[at + 8 ..][0..2], .little);
        at += 12;
        if (reply.len - at < wire.pad4(name_len)) return error.Malformed;
        const name = reply[at..][0..name_len];
        at += wire.pad4(name_len);
        var d: Device = .{ .id = id, .touchpad = isTouchpad(name) };
        var pen: Pen = .{ .eraser = std.ascii.findIgnoreCase(name, "eraser") != null };
        for (0..n_classes) |_| {
            if (reply.len - at < 8) return error.Malformed;
            const kind = std.mem.readInt(u16, reply[at..][0..2], .little);
            const len = @as(usize, std.mem.readInt(u16, reply[at + 2 ..][0..2], .little)) * 4;
            if (len < 8 or reply.len - at < len) return error.Malformed;
            const c = reply[at..][0..len];
            at += len;
            switch (kind) {
                2 => if (len >= 44) { // XIValuatorClass: its label and range
                    const label = std.mem.readInt(u32, c[8..12], .little);
                    const r: Range = .{ .number = std.mem.readInt(u16, c[6..8], .little), .min = fp3232(c[12..20]), .max = fp3232(c[20..28]) };
                    if (label == 0) {} else if (label == labels.pressure) {
                        pen.pressure = r;
                    } else if (label == labels.tilt_x) {
                        pen.tilt_x = r;
                    } else if (label == labels.tilt_y) pen.tilt_y = r;
                    continue;
                },
                8 => if (len >= 8) { // XITouchClass: its mode
                    d.touch = switch (c[6]) {
                        1 => .direct,
                        2 => .dependent,
                        else => d.touch,
                    };
                    continue;
                },
                else => {},
            }
            if (kind != 3 or len < 24) continue; // XIScrollClass
            const kind_of = std.mem.readInt(u16, c[8..10], .little);
            const increment = fp3232(c[16..24]);
            if (kind_of < 1 or kind_of > 2 or increment == 0 or d.n_axes == max_axes) continue;
            d.axes[d.n_axes] = .{ .number = std.mem.readInt(u16, c[6..8], .little), .vertical = kind_of == 1, .increment = increment };
            d.n_axes += 1;
        }
        // A tablet's tool: a slave pointer that senses pressure.
        if (use == 3 and pen.pressure != null and d.touch == .none and !d.touchpad) d.pen = pen;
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

/// #930: a pinch's or swipe's step (xXIGesturePinchEvent,
/// xXIGestureSwipeEvent, XI 2.4).
pub const Gesture = struct {
    evtype: u16,
    sourceid: u16,
    time: u32,
    /// The fingers on the touchpad.
    fingers: u32,
    event: u32,
    x: f32,
    y: f32,
    /// The fingers' centre's move since the last step, in pixels
    /// (accelerated, as the pointer).
    dx: f32,
    dy: f32,
    /// A pinch's scale since it began, and its turn since the last step
    /// (degrees, clockwise); a swipe's 1 and 0.
    scale: f32 = 1,
    angle: f32 = 0,
    flags: u32,

    pub fn pinch(g: *const Gesture) bool {
        return g.evtype >= ev.pinch_begin and g.evtype <= ev.pinch_end;
    }
};

/// Decodes a pinch (100 bytes) or a swipe (92); null when it's short or
/// neither.
pub fn gestureEvent(b: []const u8) ?Gesture {
    const evtype = evtypeOf(b) orelse return null;
    const pinch = evtype >= ev.pinch_begin and evtype <= ev.pinch_end;
    if (!pinch and (evtype < ev.swipe_begin or evtype > ev.swipe_end)) return null;
    // After the deltas and their unaccelerated twins, a pinch's scale
    // and angle, then the source, the modifiers (16), the group (4),
    // the flags.
    const tail: usize = if (pinch) 72 else 64;
    if (b.len < tail + 28) return null;
    var g: Gesture = .{
        .evtype = evtype,
        .time = std.mem.readInt(u32, b[12..16], .little),
        .fingers = std.mem.readInt(u32, b[16..20], .little),
        .event = std.mem.readInt(u32, b[24..28], .little),
        .x = fp1616(b[40..44]),
        .y = fp1616(b[44..48]),
        .dx = fp1616(b[48..52]),
        .dy = fp1616(b[52..56]),
        .sourceid = std.mem.readInt(u16, b[tail..][0..2], .little),
        .flags = std.mem.readInt(u32, b[tail + 24 ..][0..4], .little),
    };
    if (pinch) {
        g.scale = fp1616(b[64..68]);
        g.angle = fp1616(b[68..72]);
    }
    return g;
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
/// increment 50, the other way round, and dependent touch; #930: a
/// touchscreen (8, direct touch), a pen (9) and an eraser (10), their
/// valuators 2 pressure (0 to 65535), 3 and 4 tilt (-64 to 63), labelled
/// `labels`; and a master keyboard (3).
pub fn testDevices(buf: []u8, seq: u16, labels: Labels) []const u8 {
    var w: wire.Writer = .{ .buf = buf };
    w.card8(1);
    w.card8(op.query_device);
    w.card16(seq);
    w.card32(0);
    w.card16(7);
    w.skip(22);
    const pen_axes: []const [4]i32 = &.{ .{ 2, @bitCast(labels.pressure), 0, 65535 }, .{ 3, @bitCast(labels.tilt_x), -64, 63 }, .{ 4, @bitCast(labels.tilt_y), -64, 63 } };
    const devs = [_]struct { id: u16, use: u16, name: []const u8, axes: []const [2]u16 = &.{}, inc: i32 = 0, touch: u8 = 0, valuators: []const [4]i32 = &.{} }{
        .{ .id = 2, .use = 1, .name = "Virtual core pointer" },
        .{ .id = 3, .use = 2, .name = "Virtual core keyboard" },
        .{ .id = 6, .use = 3, .name = "Logitech USB Mouse", .axes = &.{ .{ 2, 1 }, .{ 3, 2 } }, .inc = 1 },
        .{ .id = 7, .use = 3, .name = "SynPS/2 Synaptics TouchPad", .axes = &.{ .{ 3, 1 }, .{ 2, 2 } }, .inc = 50, .touch = 2 },
        .{ .id = 8, .use = 3, .name = "ELAN Touchscreen", .touch = 1 },
        .{ .id = 9, .use = 3, .name = "Wacom Intuos S Pen stylus", .valuators = pen_axes },
        .{ .id = 10, .use = 3, .name = "Wacom Intuos S Pen eraser", .valuators = pen_axes },
    };
    for (devs) |d| {
        w.card16(d.id);
        w.card16(d.use);
        w.card16(if (d.use == 3) 2 else 0);
        w.card16(@intCast(1 + d.axes.len + d.valuators.len + @intFromBool(d.touch != 0))); // a button class, then the others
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
        for (d.valuators) |v| { // XIValuatorClass
            w.card16(2);
            w.card16(11);
            w.card16(d.id);
            w.card16(@intCast(v[0]));
            w.card32(@bitCast(v[1]));
            w.card32(@bitCast(v[2])); // min, FP3232
            w.card32(0);
            w.card32(@bitCast(v[3])); // max
            w.card32(0);
            w.skip(8); // value
            w.card32(1); // resolution
            w.card8(1); // absolute
            w.skip(3);
        }
        if (d.touch != 0) { // XITouchClass
            w.card16(8);
            w.card16(2);
            w.card16(d.id);
            w.card8(d.touch);
            w.card8(10);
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

/// Fields of a test gesture.
pub const TestGesture = struct {
    evtype: u16 = ev.pinch_update,
    source: u16 = 7,
    time: u32 = 0,
    fingers: u32 = 2,
    window: u32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    dx: f32 = 0,
    dy: f32 = 0,
    scale: f32 = 1,
    angle: f32 = 0,
    flags: u32 = 0,
};

/// An xXIGesturePinchEvent or xXIGestureSwipeEvent (test-only).
pub fn testGesture(buf: []u8, major: u8, g: TestGesture) []const u8 {
    const fixed = struct {
        fn of(v: f32) u32 {
            return @bitCast(@as(i32, @intFromFloat(v * 65536)));
        }
    }.of;
    var w: wire.Writer = .{ .buf = buf };
    w.card8(wire.generic_event);
    w.card8(major);
    w.card16(0);
    w.card32(0);
    w.card16(g.evtype);
    w.card16(2);
    w.card32(g.time);
    w.card32(g.fingers);
    w.card32(0); // root
    w.card32(g.window);
    w.card32(0); // child
    for ([_]f32{ g.x, g.y, g.x, g.y, g.dx, g.dy, g.dx, g.dy }) |v| w.card32(fixed(v));
    if (g.evtype >= ev.pinch_begin and g.evtype <= ev.pinch_end) {
        w.card32(fixed(g.scale));
        w.card32(fixed(g.angle));
    }
    w.card16(g.source);
    w.skip(2);
    w.skip(20); // the modifiers and the group
    w.card32(g.flags);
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

test "x11: XI2 requests: version 2.4, masters' pointer events on the window (#930: touches from 2.2, gestures from 2.4), the hierarchy on the root" {
    var b8: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 131, 47, 2, 0, 2, 0, 4, 0 }, queryVersion(&b8, 131));
    var b24: [24]u8 = undefined;
    for ([_]u16{ 0, 1 }) |minor| {
        const win = selectWindow(&b24, 131, 0x400001, minor);
        try testing.expectEqual(20, win.len);
        try testing.expectEqual(5, std.mem.readInt(u16, win[2..4], .little));
        try testing.expectEqual(1, std.mem.readInt(u16, win[12..14], .little)); // XIAllMasterDevices
        try testing.expectEqual(1, std.mem.readInt(u16, win[14..16], .little));
        try testing.expectEqual(0x1f2, std.mem.readInt(u32, win[16..20], .little));
    }
    for ([_]u16{ 2, 3 }) |minor| {
        const win = selectWindow(&b24, 131, 0x400001, minor);
        try testing.expectEqual(20, win.len);
        try testing.expectEqual(0x1c01f2, std.mem.readInt(u32, win[16..20], .little));
    }
    // Bit 32 (XI_GestureSwipeEnd): a mask of two units.
    const all = selectWindow(&b24, 131, 0x400001, 4);
    try testing.expectEqual(24, all.len);
    try testing.expectEqual(6, std.mem.readInt(u16, all[2..4], .little));
    try testing.expectEqual(2, std.mem.readInt(u16, all[14..16], .little));
    try testing.expectEqual(0xf81c01f2, std.mem.readInt(u32, all[16..20], .little));
    try testing.expectEqual(1, std.mem.readInt(u32, all[20..24], .little));
    const root = selectRoot(&b24, 131, 0x100);
    try testing.expectEqual(20, root.len);
    try testing.expectEqual(0, std.mem.readInt(u16, root[12..14], .little));
    try testing.expectEqual(1 << 11, std.mem.readInt(u32, root[16..20], .little));
}

test "x11: XIQueryDevice: scroll valuators and touchpads by name, the master pointer (#936); lying lengths are Malformed" {
    var buf: [2048]u8 = undefined;
    const good = testDevices(&buf, 1, test_labels);
    const d = try parseDevices(good, test_labels);
    try testing.expectEqual(7, d.len);
    const mouse = d.find(6).?;
    try testing.expect(!mouse.touchpad);
    try testing.expectEqual(2, mouse.n_axes);
    try testing.expectEqual(Axis{ .number = 2, .vertical = true, .increment = 1 }, mouse.axes[0]);
    const pad = d.find(7).?;
    try testing.expect(pad.touchpad);
    try testing.expectEqual(Axis{ .number = 3, .vertical = true, .increment = 50 }, pad.axes[0]);
    try testing.expectEqual(null, d.find(11));
    // #936: the master pointer, the first listed of its use; none.
    try testing.expectEqual(2, d.pointer);
    var slave: [2048]u8 = undefined;
    @memcpy(slave[0..good.len], good);
    std.mem.writeInt(u16, slave[34..36], 3, .little);
    try testing.expectEqual(null, (try parseDevices(slave[0..good.len], test_labels)).pointer);
    for (0..good.len) |n| {
        _ = parseDevices(good[0..n], test_labels) catch |e| try testing.expectEqual(error.Malformed, e);
    }
    var bad: [2048]u8 = undefined;
    for (0..good.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        @memcpy(bad[0..good.len], good);
        bad[i] ^= x;
        _ = parseDevices(bad[0..good.len], test_labels) catch |e| try testing.expectEqual(error.Malformed, e);
    };
    // A class shorter than its header would never end.
    @memcpy(bad[0..good.len], good);
    const first_class = 32 + 12 + wire.pad4("Virtual core pointer".len);
    std.mem.writeInt(u16, bad[first_class + 2 ..][0..2], 0, .little);
    try testing.expectError(error.Malformed, parseDevices(bad[0..good.len], test_labels));
}

const test_labels: Labels = .{ .pressure = 0x300, .tilt_x = 0x301, .tilt_y = 0x302 };

test "#930: XIQueryDevice: touch modes, pens by their pressure's label and erasers by name; short classes passed over" {
    var buf: [2048]u8 = undefined;
    const good = testDevices(&buf, 1, test_labels);
    const d = try parseDevices(good, test_labels);
    try testing.expectEqual(.dependent, d.find(7).?.touch);
    try testing.expectEqual(.direct, d.find(8).?.touch);
    try testing.expectEqual(.none, d.find(6).?.touch);
    for ([_]u16{ 2, 3, 6, 7, 8 }) |id| try testing.expectEqual(null, d.find(id).?.pen);
    const pen = d.find(9).?.pen.?;
    try testing.expect(!pen.eraser);
    try testing.expectEqual(Range{ .number = 2, .min = 0, .max = 65535 }, pen.pressure.?);
    try testing.expectEqual(Range{ .number = 3, .min = -64, .max = 63 }, pen.tilt_x.?);
    try testing.expectEqual(Range{ .number = 4, .min = -64, .max = 63 }, pen.tilt_y.?);
    try testing.expect(d.find(10).?.pen.?.eraser);
    // A master pointer's classes are its last slave's: never a pen.
    var master: [2048]u8 = undefined;
    @memcpy(master[0..good.len], good);
    var at: usize = 32;
    while (std.mem.readInt(u16, master[at..][0..2], .little) != 9) {
        const classes = std.mem.readInt(u16, master[at + 6 ..][0..2], .little);
        at += 12 + wire.pad4(std.mem.readInt(u16, master[at + 8 ..][0..2], .little));
        for (0..classes) |_| at += @as(usize, std.mem.readInt(u16, master[at + 2 ..][0..2], .little)) * 4;
    }
    std.mem.writeInt(u16, master[at + 2 ..][0..2], 1, .little);
    try testing.expectEqual(null, (try parseDevices(master[0..good.len], test_labels)).find(9).?.pen);
    // Labels the window doesn't know (another server's atoms): no pens.
    const other = try parseDevices(good, .{ .pressure = 0x999 });
    try testing.expectEqual(null, other.find(9).?.pen);
    // Unlabelled valuators (None) never match a label not interned.
    const none = try parseDevices(testDevices(&buf, 1, .{}), .{});
    try testing.expectEqual(null, none.find(9).?.pen);
    // A valuator class too short for its label and range: passed over.
    var short: [52]u8 = @splat(0);
    short[0] = 1;
    std.mem.writeInt(u16, short[8..10], 1, .little);
    std.mem.writeInt(u32, short[4..8], 5, .little);
    std.mem.writeInt(u16, short[32..34], 9, .little);
    std.mem.writeInt(u16, short[34..36], 3, .little);
    std.mem.writeInt(u16, short[38..40], 1, .little); // one class, no name
    std.mem.writeInt(u16, short[44..46], 2, .little);
    std.mem.writeInt(u16, short[46..48], 2, .little); // 8 bytes
    std.mem.writeInt(u16, short[50..52], 2, .little); // its number
    try testing.expectEqual(null, (try parseDevices(&short, .{ .pressure = 0x300 })).find(9).?.pen);
}

test "#930: a pen's values: pressure over its range, clamped; tilts in degrees within ±90; missing ones kept" {
    const pen: Pen = .{ .pressure = .{ .number = 2, .min = 0, .max = 1000 }, .tilt_x = .{ .number = 3, .min = -64, .max = 63 }, .tilt_y = .{ .number = 4, .min = -64, .max = 63 } };
    var b: [256]u8 = undefined;
    const at = struct {
        fn ptr(buf: []u8, v: []const struct { u16, f64 }) Pointer {
            return deviceEvent(testPointer(buf, 131, .{ .source = 9, .valuators = v })).?;
        }
    };
    const v = penValues(&pen, &at.ptr(&b, &.{ .{ 2, 250 }, .{ 3, -20 }, .{ 4, 30.5 } }), .{});
    try testing.expectEqual(PenValues{ .pressure = 0.25, .tilt_x = -20, .tilt_y = 30.5 }, v);
    // Only the pressure: the tilts kept.
    try testing.expectEqual(PenValues{ .pressure = 1, .tilt_x = -20, .tilt_y = 30.5 }, penValues(&pen, &at.ptr(&b, &.{.{ 2, 5000 }}), v));
    try testing.expectEqual(PenValues{ .pressure = 0, .tilt_x = 90, .tilt_y = -90 }, penValues(&pen, &at.ptr(&b, &.{ .{ 2, -5 }, .{ 3, 1e6 }, .{ 4, -1e6 } }), v));
    // A range of no width, or backwards: the pressure says nothing.
    for ([_][2]f64{ .{ 5, 5 }, .{ 10, 0 } }) |r| {
        const flat: Pen = .{ .pressure = .{ .number = 2, .min = r[0], .max = r[1] } };
        try testing.expectEqual(v, penValues(&flat, &at.ptr(&b, &.{.{ 2, 7 }}), v));
    }
}

test "#930: XI 2.4 gestures: a pinch's and a swipe's fields where XI2proto.h puts them; short or other events none" {
    var buf: [128]u8 = undefined;
    const p = testGesture(&buf, 131, .{ .evtype = ev.pinch_update, .source = 7, .time = 55, .fingers = 3, .window = 9, .x = 10.5, .y = 20, .dx = -1.5, .dy = 2.25, .scale = 1.75, .angle = -4.5, .flags = 0 });
    try testing.expectEqual(100, p.len);
    try testing.expectEqual(17, std.mem.readInt(u32, p[4..8], .little));
    const g = gestureEvent(p).?;
    try testing.expect(g.pinch());
    try testing.expectEqual(Gesture{ .evtype = ev.pinch_update, .sourceid = 7, .time = 55, .fingers = 3, .event = 9, .x = 10.5, .y = 20, .dx = -1.5, .dy = 2.25, .scale = 1.75, .angle = -4.5, .flags = 0 }, g);
    // The source at 72, the flags at 96 (XI2proto.h's offsets).
    try testing.expectEqual(7, std.mem.readInt(u16, p[72..74], .little));
    for (0..p.len) |n| try testing.expectEqual(null, gestureEvent(p[0..n]));
    const s = testGesture(&buf, 131, .{ .evtype = ev.swipe_end, .source = 7, .fingers = 4, .window = 9, .dx = 3, .flags = gesture_cancelled });
    try testing.expectEqual(92, s.len);
    try testing.expectEqual(7, std.mem.readInt(u16, s[64..66], .little));
    try testing.expectEqual(gesture_cancelled, std.mem.readInt(u32, s[88..92], .little));
    const sg = gestureEvent(s).?;
    try testing.expect(!sg.pinch());
    try testing.expectEqual(Gesture{ .evtype = ev.swipe_end, .sourceid = 7, .time = 0, .fingers = 4, .event = 9, .x = 0, .y = 0, .dx = 3, .dy = 0, .flags = gesture_cancelled }, sg);
    for (0..s.len) |n| try testing.expectEqual(null, gestureEvent(s[0..n]));
    // A touch (a device event) isn't a gesture.
    var tb: [256]u8 = undefined;
    try testing.expectEqual(null, gestureEvent(testPointer(&tb, 131, .{ .evtype = ev.touch_begin })));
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
    var buf: [2048]u8 = undefined;
    const devs = try parseDevices(testDevices(&buf, 1, .{}), .{});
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
