// SPDX-License-Identifier: MIT

//! Input as data: every platform backend turns what the OS reports
//! (pointer, keys, text, resize, close) into one `Event` type, and puts it
//! in its window's `Queue`. Events injected by tests or the debug server go
//! into the same queue, so the UI can't tell them apart from real input.
//! See https://zui.forinda.org/design ("Input as data").
//!
//! Positions and sizes are in pixels, like the draw list: a backend
//! multiplies the OS's logical coordinates by the window scale.

const std = @import("std");
const keys = @import("key.zig");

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
    /// A finger went down on a touchscreen, moved, or lifted (`Ui` turns
    /// the first finger's into taps and scrolling).
    touch: Touch,
    /// A touchpad gesture of several fingers: a swipe or a pinch, a step
    /// at a time.
    gesture: Gesture,
    /// A tablet's pen (or eraser, brush...) came near, moved, touched,
    /// lifted, pressed a button or went away, with its pressure and tilt.
    /// `Ui` follows each with the pointer event it means (`Pen.pointer`),
    /// so widgets work with a pen as with a mouse.
    pen: Pen,
    /// The window got keyboard focus: keys go to it from now on.
    keyboard_enter,
    /// The window lost keyboard focus (keys held stop repeating).
    keyboard_leave,
    /// A key went down, up, or repeated. Text typed comes separately as
    /// `text`.
    key: Key,
    /// Text typed (after keyboard layout and input method).
    text: Text,
    /// Text an input method is composing, not yet typed (shown at the
    /// caret, underlined); empty when composition ends. Replaces the last.
    preedit: Preedit,
    /// The window's size or scale changed; the next frame has this size.
    resize: Size,
    /// The user asked to close the window.
    close,
    /// The clipboard (or primary selection) data a paste asked for has
    /// been read (from another app, in the background): paste again to
    /// take it.
    paste,
    /// A drag from another app came over the window, at a point, offering
    /// text, a list of URIs (files), or both.
    drag_enter: DragEnter,
    /// It moved, still over the window.
    drag_motion: Point,
    /// It left, or was cancelled.
    drag_leave,
    /// It was dropped at a point, and its data has been read (the app
    /// gets it through its drop target).
    drop: Point,
    /// The app's drag out to other apps (`Window.startDrag`) ended: how
    /// the app it was dropped on took it, or cancelled (refused, dropped
    /// nowhere, Escape).
    drag_end: DragEnd,

    /// A point in pixels.
    pub const Point = struct { x: f32, y: f32 };

    /// Where a drag from another app came in, and what it offers.
    /// What it offers: text, a URI list (files), a PNG or JPEG image
    /// (#883: a picture dragged from a browser).
    pub const DragEnter = struct {
        x: f32,
        y: f32,
        text: bool = false,
        uris: bool = false,
        png: bool = false,
        jpeg: bool = false,
        /// Review of #795: the app's own drag (from one of its windows),
        /// not another app's.
        own: bool = false,
    };

    /// How a drag out to other apps ended (`drag_end`).
    pub const DragEnd = enum { cancelled, copy, move };

    /// What another app may do with a drag out (`Window.startDrag`):
    /// copy it, move it (the app deletes its own after a `move` end), or
    /// ask the user which (the compositor's menu; the answer is a copy or
    /// a move).
    pub const DragActions = packed struct(u3) { copy: bool = true, move: bool = false, ask: bool = false };

    /// A pointer button pressed or released at a point.
    pub const Button = struct {
        button: MouseButton,
        pressed: bool,
        /// Pointer position when it happened.
        x: f32,
        y: f32,
        /// When it happened, in milliseconds from an arbitrary start (the
        /// system's clock): for double clicks. 0 when unknown.
        time: u32 = 0,
        /// Modifiers held when it happened (Shift+click extends a
        /// selection).
        mods: keys.Mods = .{},
    };

    /// Which pointer button.
    pub const MouseButton = enum { left, right, middle, back, forward, other };

    /// Scrolling: pixels moved and, for wheels, notches.
    pub const Scroll = struct {
        /// Distance in pixels; positive y scrolls down, positive x right.
        x: f32,
        y: f32,
        /// Wheel notches (fractions for high-resolution wheels); 0 when
        /// the source has no notches, like a touchpad.
        steps_x: f32 = 0,
        steps_y: f32 = 0,
        source: Source = .unknown,
        /// The modifiers held as it scrolled (#1019: Ctrl+wheel zooms).
        mods: keys.Mods = .{},

        /// What scrolled: a wheel, fingers on a touchpad, a knob.
        pub const Source = enum { unknown, wheel, finger, continuous, wheel_tilt };
    };

    /// A touch: one finger, the same `id` from its `down` to its `up`.
    pub const Touch = struct {
        /// The finger, as the system numbers it (another finger down at
        /// the same time has another).
        id: i32,
        phase: Phase,
        /// Where the finger is (for `up`, where it last was).
        x: f32 = 0,
        y: f32 = 0,
        /// When it happened, in milliseconds from an arbitrary start (the
        /// system's clock). 0 when unknown.
        time: u32 = 0,

        /// `cancel`: the system took every finger down for itself (a
        /// gesture of its own); none of them lift.
        pub const Phase = enum { down, motion, up, cancel };
    };

    /// A touchpad gesture's step (zwp_pointer_gestures_v1).
    pub const Gesture = struct {
        kind: Kind,
        phase: Phase,
        /// Fingers on the touchpad.
        fingers: u32 = 0,
        /// How far the fingers' centre moved since the last step, in
        /// pixels.
        dx: f32 = 0,
        dy: f32 = 0,
        /// A pinch's scale since it began: 1 at first, 2 twice as far
        /// apart.
        scale: f32 = 1,
        /// A pinch's turn since the last step, in degrees, clockwise.
        rotation: f32 = 0,

        pub const Kind = enum { swipe, pinch };
        /// `cancel`: it ended without being finished (a finger lifted
        /// early): undo what it did.
        pub const Phase = enum { begin, update, end, cancel };
    };

    /// A tablet tool's state at one step: what changed (`phase`) and all
    /// it senses, as the system last said (tablet-v2's frame).
    pub const Pen = struct {
        tool: Tool,
        phase: Phase,
        /// Where it is, in pixels.
        x: f32 = 0,
        y: f32 = 0,
        /// How hard it presses, 0 to 1; 0 for a tool that can't tell.
        pressure: f32 = 0,
        /// How far it is from the tablet, 0 (touching) to 1 (as far as
        /// the tablet senses).
        distance: f32 = 0,
        /// Its tilt from upright, in degrees: positive x leans right,
        /// positive y toward the user.
        tilt_x: f32 = 0,
        tilt_y: f32 = 0,
        /// Its turn about its own axis, in degrees, clockwise.
        rotation: f32 = 0,
        /// A slider's place (an airbrush's finger wheel), -1 to 1.
        slider: f32 = 0,
        /// Touching the tablet.
        down: bool = false,
        /// `button`: which (its evdev code: BTN_STYLUS 0x14b, BTN_STYLUS2
        /// 0x14c, BTN_STYLUS3 0x149), pressed or released.
        button: u32 = 0,
        pressed: bool = false,
        /// When it happened, in milliseconds from an arbitrary start (the
        /// system's clock). 0 when unknown.
        time: u32 = 0,
        /// Modifiers held (Shift and a touch extends a selection).
        mods: keys.Mods = .{},

        pub const Tool = enum { pen, eraser, brush, pencil, airbrush, finger, mouse, lens };
        /// `enter`: it came near the window; `leave`: it went away.
        pub const Phase = enum { enter, motion, down, up, button, leave };

        /// The pointer event this step means: touching is the left
        /// button; the stylus's first button the right one, its second the
        /// middle one.
        pub fn pointer(p: Pen) Event {
            const at: Point = .{ .x = p.x, .y = p.y };
            return switch (p.phase) {
                .enter => .{ .pointer_enter = at },
                .motion => .{ .pointer_motion = at },
                .leave => .pointer_leave,
                .down, .up => .{ .pointer_button = .{ .button = .left, .pressed = p.phase == .down, .x = p.x, .y = p.y, .time = p.time, .mods = p.mods } },
                .button => .{ .pointer_button = .{ .button = switch (p.button) {
                    0x14b => .right,
                    0x14c => .middle,
                    else => .other,
                }, .pressed = p.pressed, .x = p.x, .y = p.y, .time = p.time, .mods = p.mods } },
            };
        }
    };

    /// A key pressed or released, with the modifiers held.
    pub const Key = struct {
        /// Which key, by what the layout puts on it (see `key.zig`).
        sym: keys.Key = .unknown,
        /// The platform's code for the physical key (evdev on Linux).
        code: u32,
        /// Modifiers held when it happened.
        mods: keys.Mods = .{},
        pressed: bool,
        /// Generated by holding the key down (`pressed` is true).
        repeat: bool = false,
    };

    /// Text typed, as UTF-8 (one key's or an input method's commit).
    pub const Text = struct {
        /// Zero past `len`, so equal texts are equal events.
        bytes: [max_text]u8 = @splat(0),
        len: u8 = 0,

        /// As much as fits in the room a `Preedit` already gives every
        /// event: an input method's commit (up to 4 KiB) takes ~33
        /// events, so a few fit the queue whole.
        // ponytail: more commits than that, unread, still drop the
        // oldest events (counted in `Queue.dropped`); keeping commits in
        // the window until there is room would never drop them.
        pub const max_text = 127;

        /// Text event holding `s`, cut at `max_text` bytes (on a UTF-8
        /// boundary).
        pub fn init(s: []const u8) Text {
            var n = @min(s.len, max_text);
            while (n > 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
            var t: Text = .{ .len = @intCast(n) };
            @memcpy(t.bytes[0..n], s[0..n]);
            return t;
        }

        /// The text's bytes.
        pub fn slice(t: *const Text) []const u8 {
            return t.bytes[0..t.len];
        }
    };

    /// Text an input method is composing, shown at the caret until committed.
    pub const Preedit = struct {
        /// Zero past `len`, so equal preedits are equal events.
        bytes: [max_preedit]u8 = @splat(0),
        len: u8 = 0,
        /// The caret, as a byte offset into the text; null to hide it.
        cursor: ?u8 = null,

        /// Most bytes of a preedit; longer ones are cut on a character boundary.
        pub const max_preedit = 125;

        /// Preedit holding `s`, cut at `max_preedit` bytes (on a UTF-8
        /// boundary), with the caret at byte `cursor` when it lies on a
        /// character boundary within what is kept.
        // ponytail: compositions over 41 CJK characters are cut; hold
        // them in the window if that shows.
        pub fn init(s: []const u8, cursor: ?usize) Preedit {
            var n = @min(s.len, max_preedit);
            while (n > 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
            var p: Preedit = .{ .len = @intCast(n) };
            @memcpy(p.bytes[0..n], s[0..n]);
            if (cursor) |c| if (c <= n and (c == n or s[c] & 0xc0 != 0x80)) {
                p.cursor = @intCast(c);
            };
            return p;
        }

        /// The preedit's bytes.
        pub fn slice(p: *const Preedit) []const u8 {
            return p.bytes[0..p.len];
        }
    };

    /// A window's size in pixels and its scale.
    pub const Size = struct { width: i32, height: i32, scale: f32 };

    /// Where text is being typed (the caret), in pixels: input methods
    /// put their candidate window beside it.
    pub const Area = struct { x: f32, y: f32, w: f32, h: f32 };

    /// Prints the event for logs: its name, then its fields.
    pub fn format(e: Event, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (e) {
            .text => |t| try w.print("text \"{s}\"", .{t.slice()}),
            .preedit => |p| try w.print("preedit \"{s}\" cursor {?d}", .{ p.slice(), p.cursor }),
            .key => |k| {
                try w.print("key {t} ({d}) {s}", .{ k.sym, k.code, if (k.repeat) "repeat" else if (k.pressed) "down" else "up" });
                var sep: []const u8 = " ";
                const info = @typeInfo(keys.Mods).@"struct";
                inline for (info.field_names, info.field_types) |name, T| {
                    if (T == bool and @field(k.mods, name)) {
                        try w.print("{s}{s}", .{ sep, name });
                        sep = "+";
                    }
                }
            },
            inline else => |v, tag| if (@TypeOf(v) == void)
                try w.writeAll(@tagName(tag))
            else
                try w.print("{s} {any}", .{ @tagName(tag), v }),
        }
    }
};

/// What another app dropped on the window: its data, read as `kind`
/// (`text/uri-list`, `text/plain`, `image/png` or `image/jpeg`). A window keeps the drops whose
/// `drop` event it gave until the app takes each (`takeDrop`), oldest
/// first.
pub const Dropped = struct { kind: []const u8, data: []const u8 };

/// The kind a drop was read as, from the MIME type asked for: a URI
/// list, text (of any of its types), a PNG or a JPEG, case aside (RFC
/// 2045 § 5.1); "" for anything else.
pub fn dropKind(mime: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(mime, "text/uri-list")) return "text/uri-list";
    if (std.ascii.eqlIgnoreCase(mime, "image/png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(mime, "image/jpeg")) return "image/jpeg";
    if (std.ascii.startsWithIgnoreCase(mime, "text/plain") or std.ascii.eqlIgnoreCase(mime, "UTF8_STRING")) return "text/plain";
    return "";
}

/// Most drops a window keeps for the app; past that the oldest goes.
pub const max_drops = 4;

/// Events waiting to be handled, oldest first. Fixed size: a window that
/// isn't read for a long time drops its oldest events, never allocates.
pub const Queue = struct {
    items: [capacity]Event = undefined,
    head: usize = 0,
    len: usize = 0,
    /// Events dropped because the queue was full.
    dropped: usize = 0,

    /// Most events a queue holds; a full queue drops its oldest (`dropped`).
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

    /// Adds `s` as text events, as many as it takes (`Text.max_text`
    /// bytes each, split on UTF-8 boundaries).
    pub fn pushText(q: *Queue, s: []const u8) void {
        var rest = s;
        while (rest.len > 0) {
            const t: Event.Text = .init(rest);
            if (t.len == 0) return; // a character longer than a text: malformed
            q.push(.{ .text = t });
            rest = rest[t.len..];
        }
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

test "a pen step means a pointer event: touching the left button, the stylus buttons right and middle" {
    const pen: Event.Pen = .{ .tool = .pen, .phase = .enter, .x = 3, .y = 4, .time = 9 };
    var p = pen;
    try testing.expectEqual(Event{ .pointer_enter = .{ .x = 3, .y = 4 } }, p.pointer());
    p.phase = .motion;
    try testing.expectEqual(Event{ .pointer_motion = .{ .x = 3, .y = 4 } }, p.pointer());
    p.phase = .down;
    try testing.expectEqual(Event{ .pointer_button = .{ .button = .left, .pressed = true, .x = 3, .y = 4, .time = 9 } }, p.pointer());
    p.phase = .up;
    try testing.expectEqual(Event{ .pointer_button = .{ .button = .left, .pressed = false, .x = 3, .y = 4, .time = 9 } }, p.pointer());
    p.phase = .button;
    p.pressed = true;
    for ([_]u32{ 0x14b, 0x14c, 0x149 }, [_]Event.MouseButton{ .right, .middle, .other }) |code, b| {
        p.button = code;
        try testing.expectEqual(Event{ .pointer_button = .{ .button = b, .pressed = true, .x = 3, .y = 4, .time = 9 } }, p.pointer());
    }
    p.phase = .leave;
    try testing.expectEqual(Event.pointer_leave, p.pointer());
    // The keys held go with its buttons: Shift and the pen extends.
    p.phase = .down;
    p.mods = .{ .shift = true };
    try testing.expect(p.pointer().pointer_button.mods.shift);
}

test "dropKind: MIME types case aside (#949 review)" {
    try std.testing.expectEqualStrings("text/plain", dropKind("TEXT/PLAIN;charset=utf-8"));
    try std.testing.expectEqualStrings("text/plain", dropKind("utf8_string"));
    try std.testing.expectEqualStrings("text/uri-list", dropKind("Text/URI-List"));
    try std.testing.expectEqualStrings("image/png", dropKind("IMAGE/PNG"));
    try std.testing.expectEqualStrings("", dropKind("text/html"));
}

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
    var s: [128]u8 = undefined; // "ab", then 42 × "€" (3 bytes)
    s[0..2].* = "ab".*;
    for (0..42) |i| s[2 + 3 * i ..][0..3].* = "\u{20AC}".*;
    const t = Event.Text.init(&s);
    try testing.expectEqualStrings(s[0 .. 2 + 3 * 41], t.slice());
    try testing.expectEqualStrings("hi", Event.Text.init("hi").slice());
}

test "events print readably, text as text" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}|{f}|{f}", .{ @as(Event, .close), Event{ .text = .init("hé") }, Event{ .pointer_motion = .{ .x = 1, .y = 2.5 } } });
    try testing.expectEqualStrings("close|text \"hé\"|pointer_motion .{ .x = 1, .y = 2.5 }", w.buffered());
}

test "keys print compactly: name, code, state, modifiers" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}|{f}", .{
        Event{ .key = .{ .sym = .o, .code = 24, .pressed = true } },
        Event{ .key = .{ .sym = .tab, .code = 15, .mods = .{ .shift = true, .ctrl = true }, .pressed = true, .repeat = true } },
    });
    try testing.expectEqualStrings("key o (24) down|key tab (15) repeat shift+ctrl", w.buffered());
}

test "long text is queued as several text events, split on UTF-8 boundaries" {
    var q: Queue = .{};
    const part = "日本語の文章を入力するとこうなります"; // 3-byte characters, 54 bytes
    const s = part ++ part ++ part;
    q.pushText(s);
    var got: [256]u8 = undefined;
    var n: usize = 0;
    var events: usize = 0;
    while (q.pop()) |e| {
        @memcpy(got[n..][0..e.text.len], e.text.slice());
        n += e.text.len;
        events += 1;
        try testing.expect(std.unicode.utf8ValidateSlice(e.text.slice()));
    }
    try testing.expectEqualStrings(s, got[0..n]);
    try testing.expectEqual(2, events);
}

test "a preedit holds its text and caret, cut on a UTF-8 boundary" {
    const p: Event.Preedit = .init("にほん", 3);
    try testing.expectEqualStrings("にほん", p.slice());
    try testing.expectEqual(3, p.cursor.?);
    const long: Event.Preedit = .init("ああああああああああああああああああああああああああああああああああああああああああああ", 132); // 132 bytes
    try testing.expectEqual(123, long.len);
    try testing.expectEqual(null, long.cursor); // past what is kept: hidden
    try testing.expectEqual(null, Event.Preedit.init("x", 2).cursor); // past the end, or inside a character
}

test "two of the longest input method commits fit in the queue whole" {
    var q: Queue = .{};
    var commit: [4096]u8 = undefined; // text_input's max_commit
    for (&commit, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    q.pushText(&commit);
    q.pushText(&commit);
    q.push(.{ .key = .{ .code = 1, .pressed = true } }); // and the keys around them
    try testing.expectEqual(0, q.dropped);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    while (q.pop()) |e| if (e == .text) try got.appendSlice(testing.allocator, e.text.slice());
    try testing.expectEqual(2 * commit.len, got.items.len);
}

test "text events are no bigger than the events already are" {
    try testing.expect(@sizeOf(Event.Text) <= @sizeOf(Event.Preedit));
}
