// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Input as data: every platform backend turns what the OS reports
//! (pointer, keys, text, resize, close) into one `Event` type, and puts it
//! in its window's `Queue`. Events injected by tests or the debug server go
//! into the same queue, so the UI can't tell them apart from real input.
//! See docs/design.md, "Input as data".
//!
//! Positions and sizes are in pixels, like the draw list: a backend
//! multiplies the OS's logical coordinates by the window scale.

const std = @import("std");

/// One thing that happened to a window.
pub const Event = union(enum) {
    /// The pointer moved onto the window, at this position.
    pointer_enter: Point,
    /// The pointer left the window.
    pointer_leave,
    /// The pointer moved within the window.
    pointer_motion: Point,
    /// A pointer button went down or up.
    pointer_button: Button,
    /// The user scrolled (wheel, touchpad, ...).
    scroll: Scroll,
    /// A key went down or up. Text typed comes separately as `text`.
    key: Key,
    /// Text typed (after keyboard layout and input method).
    text: Text,
    /// The window's size or scale changed; the next frame has this size.
    resize: Size,
    /// The user asked to close the window.
    close,

    pub const Point = struct { x: f32, y: f32 };

    pub const Button = struct {
        button: MouseButton,
        pressed: bool,
        /// Pointer position when it happened.
        x: f32,
        y: f32,
    };

    pub const MouseButton = enum { left, right, middle, back, forward, other };

    pub const Scroll = struct {
        /// Distance in pixels; positive y scrolls down, positive x right.
        x: f32,
        y: f32,
        /// Wheel notches (fractions for high-resolution wheels); 0 when
        /// the source has no notches, like a touchpad.
        steps_x: f32 = 0,
        steps_y: f32 = 0,
        source: Source = .unknown,

        pub const Source = enum { unknown, wheel, finger, continuous, wheel_tilt };
    };

    // ponytail: key codes are the platform's (evdev on Linux) and carry no
    // modifiers until keyboard input (#12) defines its own key names.
    pub const Key = struct { code: u32, pressed: bool };

    pub const Text = struct {
        bytes: [max_text]u8 = undefined,
        len: u8 = 0,

        pub const max_text = 30;

        /// Text event holding `s`, cut at `max_text` bytes (on a UTF-8
        /// boundary).
        pub fn init(s: []const u8) Text {
            var n = @min(s.len, max_text);
            while (n > 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
            var t: Text = .{ .len = @intCast(n) };
            @memcpy(t.bytes[0..n], s[0..n]);
            return t;
        }

        pub fn slice(t: *const Text) []const u8 {
            return t.bytes[0..t.len];
        }
    };

    pub const Size = struct { width: i32, height: i32, scale: f32 };

    /// Prints the event for logs: its name, then its fields.
    pub fn format(e: Event, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (e) {
            .text => |t| try w.print("text \"{s}\"", .{t.slice()}),
            inline else => |v, tag| if (@TypeOf(v) == void)
                try w.writeAll(@tagName(tag))
            else
                try w.print("{s} {any}", .{ @tagName(tag), v }),
        }
    }
};

/// Events waiting to be handled, oldest first. Fixed size: a window that
/// isn't read for a long time drops its oldest events, never allocates.
pub const Queue = struct {
    items: [capacity]Event = undefined,
    head: usize = 0,
    len: usize = 0,
    /// Events dropped because the queue was full.
    dropped: usize = 0,

    pub const capacity = 256;

    /// Adds `e` at the end. Motion right after motion (with nothing
    /// queued between them) replaces it: only the latest position matters.
    pub fn push(q: *Queue, e: Event) void {
        if (e == .pointer_motion and q.len > 0) {
            const last = &q.items[(q.head + q.len - 1) % capacity];
            if (last.* == .pointer_motion) {
                last.* = e;
                return;
            }
        }
        if (q.len == capacity) {
            q.head = (q.head + 1) % capacity;
            q.len -= 1;
            q.dropped += 1;
        }
        q.items[(q.head + q.len) % capacity] = e;
        q.len += 1;
    }

    /// Takes the oldest event, if any.
    pub fn pop(q: *Queue) ?Event {
        if (q.len == 0) return null;
        const e = q.items[q.head];
        q.head = (q.head + 1) % capacity;
        q.len -= 1;
        return e;
    }
};

const testing = std.testing;

test "events come out in order" {
    var q: Queue = .{};
    q.push(.close);
    q.push(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 1, .y = 2 } });
    try testing.expectEqual(Event.close, q.pop().?);
    try testing.expectEqual(Event.MouseButton.left, q.pop().?.pointer_button.button);
    try testing.expectEqual(null, q.pop());
}

test "consecutive motion collapses to the latest position" {
    var q: Queue = .{};
    q.push(.{ .pointer_motion = .{ .x = 1, .y = 1 } });
    q.push(.{ .pointer_motion = .{ .x = 5, .y = 6 } });
    q.push(.pointer_leave);
    q.push(.{ .pointer_motion = .{ .x = 7, .y = 7 } });
    try testing.expectEqual(Event.Point{ .x = 5, .y = 6 }, q.pop().?.pointer_motion);
    try testing.expectEqual(Event.pointer_leave, q.pop().?);
    try testing.expectEqual(Event.Point{ .x = 7, .y = 7 }, q.pop().?.pointer_motion);
    try testing.expectEqual(null, q.pop());
}

test "a full queue drops the oldest events and counts them" {
    var q: Queue = .{};
    for (0..Queue.capacity + 3) |i| q.push(.{ .key = .{ .code = @intCast(i), .pressed = true } });
    try testing.expectEqual(3, q.dropped);
    try testing.expectEqual(3, q.pop().?.key.code);
    var n: usize = 1;
    while (q.pop()) |_| n += 1;
    try testing.expectEqual(Queue.capacity, n);
}

test "text is cut on a UTF-8 boundary" {
    const t = Event.Text.init("a€€€€€€€€€€"); // 1 + 10 × 3 bytes
    try testing.expectEqualStrings("a€€€€€€€€€", t.slice());
    try testing.expectEqualStrings("hi", Event.Text.init("hi").slice());
}

test "events print readably, text as text" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}|{f}|{f}", .{ @as(Event, .close), Event{ .text = .init("hé") }, Event{ .pointer_motion = .{ .x = 1, .y = 2.5 } } });
    try testing.expectEqualStrings("close|text \"hé\"|pointer_motion .{ .x = 1, .y = 2.5 }", w.buffered());
}
