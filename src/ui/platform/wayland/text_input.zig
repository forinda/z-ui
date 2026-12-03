// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Input methods through text-input-v3
//! (https://wayland.app/protocols/text-input-unstable-v3): typing
//! Chinese, Japanese, Korean and other scripts that compose text from
//! several keys, and on-screen keyboards.
//!
//! The compositor relays between the app and the input method. While our
//! surface has keyboard focus it sends `enter`; we `enable` text input
//! when the app has a caret (`Frame.text_area`), tell where the caret is
//! (`set_cursor_rectangle`, so the candidate window opens beside it) and
//! `commit`. The input method then sends, in batches ended by `done`:
//! the text being composed (`preedit_string`, shown at the caret but not
//! yet typed) and the text to type (`commit_string`). Each batch replaces
//! the last one's preedit; one without a preedit clears it.
//!
//! Text is untrusted: carets outside the preedit, or inside a character,
//! are hidden; long commits become several text events.
// ponytail: no surrounding text is sent, so input methods that rewrite
// text before the caret (some Korean and Vietnamese ones) can't, and
// `delete_surrounding_text` is ignored. Content type is left as normal
// text.

const std = @import("std");
const Connection = @import("Connection.zig");
const wire = @import("wire.zig");
const Event = @import("../event.zig").Event;
const Queue = @import("../event.zig").Queue;

pub const Error = Connection.Error || wire.Reader.Error;

const op = struct {
    const manager_get_text_input = 1;
    const destroy = 0;
    const enable = 1;
    const disable = 2;
    const set_cursor_rectangle = 6;
    const commit = 7;
    const enter = 0; // events
    const leave = 1;
    const preedit_string = 2;
    const commit_string = 3;
    const done = 5;
};

/// Logical surface coordinates, as the protocol wants them.
const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

pub const TextInput = struct {
    id: u32 = 0,
    /// Our surface has text input focus (between enter and leave).
    entered: bool = false,
    enabled: bool = false,
    /// Where the app's caret is; null when it has none.
    wanted: ?Rect = null,
    /// The rectangle last sent.
    sent: ?Rect = null,
    /// The preedit last queued: a batch that leaves it as is queues none.
    shown: Event.Preedit = .{},
    /// A batch being received, applied on `done`.
    pending: struct {
        preedit: ?Event.Preedit = null,
        commit: std.ArrayList(u8) = .empty,
    } = .{},

    /// Gets the seat's text input from the bound manager.
    pub fn start(ti: *TextInput, c: *Connection, manager: u32, seat: u32) Error!void {
        ti.id = try c.newObject(.zwp_text_input_v3);
        try c.request(manager, op.manager_get_text_input, .{ ti.id, seat });
    }

    pub fn deinit(ti: *TextInput, c: *Connection, gpa: std.mem.Allocator) void {
        if (ti.id != 0) c.request(ti.id, op.destroy, .{}) catch {};
        ti.pending.commit.deinit(gpa);
        ti.* = undefined;
    }

    /// Sets where the app's caret is (pixels, divided by `scale` for the
    /// protocol), or null when nothing takes text: enables, moves or
    /// disables text input as needed.
    pub fn set(ti: *TextInput, c: *Connection, area: ?Event.Area, scale: f32) Error!void {
        ti.wanted = if (area) |a| .{
            .x = logical(a.x, scale),
            .y = logical(a.y, scale),
            .w = @max(1, logical(a.w, scale)),
            .h = @max(1, logical(a.h, scale)),
        } else null;
        try ti.sync(c);
    }

    fn sync(ti: *TextInput, c: *Connection) Error!void {
        if (ti.id == 0 or !ti.entered) return;
        if (ti.wanted) |r| {
            if (ti.enabled and std.meta.eql(ti.sent, ti.wanted)) return;
            if (!ti.enabled) try c.request(ti.id, op.enable, .{});
            try c.request(ti.id, op.set_cursor_rectangle, .{ r.x, r.y, r.w, r.h });
            try c.request(ti.id, op.commit, .{});
            ti.enabled = true;
            ti.sent = r;
        } else if (ti.enabled) {
            try c.request(ti.id, op.disable, .{});
            try c.request(ti.id, op.commit, .{});
            ti.enabled = false;
            ti.sent = null;
        }
    }

    /// Handles an event for the text input; false when `obj` isn't it.
    /// Text and preedit events go to `events`.
    pub fn handle(ti: *TextInput, c: *Connection, gpa: std.mem.Allocator, obj: u32, opcode: u16, r: *wire.Reader, events: *Queue) (Error || error{OutOfMemory})!bool {
        if (obj == 0 or obj != ti.id) return false;
        switch (opcode) {
            op.enter => {
                ti.entered = true;
                ti.enabled = false; // a new focus: enable again
                ti.sent = null;
                try ti.sync(c);
            },
            op.leave => {
                ti.entered = false;
                ti.enabled = false;
                ti.sent = null;
                if (ti.shown.len > 0) events.push(.{ .preedit = .{} }); // composition is over
                ti.shown = .{};
                ti.pending.preedit = null;
                ti.pending.commit.clearRetainingCapacity();
            },
            op.preedit_string => {
                const text = (try r.string()) orelse "";
                const begin = try r.int();
                const end = try r.int();
                // The caret is at `end` (begin..end may highlight); -1 hides it.
                const cursor: ?usize = if (begin < 0 or end < 0) null else @intCast(end);
                ti.pending.preedit = .init(text, cursor);
            },
            op.commit_string => {
                // Double-buffered: the batch's last one counts; null clears.
                ti.pending.commit.clearRetainingCapacity();
                const text = (try r.string()) orelse "";
                if (text.len <= max_commit) try ti.pending.commit.appendSlice(gpa, text);
            },
            op.done => {
                _ = try r.uint(); // serial: we apply every batch
                // The preedit goes first (committed text replaces it),
                // when it changed or text comes: apps tell the input
                // method's text from a key's by the preedit event before it.
                const preedit = ti.pending.preedit orelse Event.Preedit{};
                if (!std.meta.eql(preedit, ti.shown) or ti.pending.commit.items.len > 0) events.push(.{ .preedit = preedit });
                ti.shown = preedit;
                events.pushText(ti.pending.commit.items);
                ti.pending.preedit = null;
                ti.pending.commit.clearRetainingCapacity();
            },
            else => {}, // delete_surrounding_text: see the ponytail above
        }
        return true;
    }
};

/// Longest text committed in one batch.
const max_commit = 4096;

fn logical(px: f32, scale: f32) i32 {
    const v = px / @max(scale, 0.01);
    return @intFromFloat(std.math.clamp(@round(v), -1e9, 1e9));
}
