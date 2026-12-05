// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Drag and drop inside the app, routed like the rest of input.
//!
//!     // The source: a widget held and moved past a few pixels starts it.
//!     const i = try f.interact(id, rect, .{ .click = true });
//!     _ = try f.dragSource(id, i, .{ .kind = "text/plain", .data = name });
//!     // A target: says whether it takes the drag, shows where it would
//!     // land, and gets the drop.
//!     if (f.dropTarget(folder_rect, &.{"text/plain"})) |d| {
//!         try drawHighlight(f, folder_rect);
//!         if (d.dropped) try app.move(d.payload.data, folder);
//!     }
//!
//! A drag carries a payload: a kind (a MIME type, or a name of the app's
//! own) and bytes, copied when it starts. Targets name the kinds they
//! take; the cursor says whether the one under the pointer takes it.
//! Releasing the button drops it on that target, or nowhere; Escape
//! cancels it.
// ponytail: no drag image (the cursor shows the drag); overlapping
// targets all see it (the app nests them apart); drags to and from other
// apps come through the platform (see `Event`).

const std = @import("std");
const Id = @import("id.zig").Id;
const Event = @import("../platform/event.zig").Event;

/// What a drag carries.
pub const Payload = struct {
    /// What the data is: a MIME type (`text/plain`, `text/uri-list`) or
    /// a name of the app's own.
    kind: []const u8,
    data: []const u8,
};

/// A drag over a target that takes it (`Frame.dropTarget`).
pub const Drop = struct {
    payload: Payload,
    /// The pointer, or where the button came up.
    at: Event.Point,
    /// The button came up here this frame: the payload is the target's.
    dropped: bool = false,
};

/// How far (logical pixels) a held press moves before it is a drag, not
/// a click.
pub const threshold = 4;

/// The drag in progress, kept across frames by `Ui`.
pub const Drags = struct {
    gpa: std.mem.Allocator,
    /// A press on a source, not yet moved far enough.
    armed: ?struct { id: Id, at: Event.Point } = null,
    active: ?Active = null,
    /// A target took the drag in the frame being built.
    over: bool = false,

    pub const Active = struct { source: Id, kind: []u8, data: []u8 };

    /// No drag yet.
    pub fn init(gpa: std.mem.Allocator) Drags {
        return .{ .gpa = gpa };
    }

    /// Frees the payload of a drag in progress.
    pub fn deinit(d: *Drags) void {
        d.stop();
    }

    /// Starts a drag from `source`, keeping a copy of `p`.
    pub fn start(d: *Drags, source: Id, p: Payload) error{OutOfMemory}!void {
        const kind = try d.gpa.dupe(u8, p.kind);
        errdefer d.gpa.free(kind);
        const data = try d.gpa.dupe(u8, p.data);
        d.stop();
        d.active = .{ .source = source, .kind = kind, .data = data };
    }

    /// Ends the drag in progress, if any.
    pub fn stop(d: *Drags) void {
        if (d.active) |a| {
            d.gpa.free(a.kind);
            d.gpa.free(a.data);
        }
        d.active = null;
        d.armed = null;
    }

    /// The payload of the drag in progress.
    pub fn payload(d: *const Drags) ?Payload {
        const a = d.active orelse return null;
        return .{ .kind = a.kind, .data = a.data };
    }
};

const testing = std.testing;
const Ui = @import("Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;

const source_rect: Rect = .{ .x = 0, .y = 0, .w = 50, .h = 50 };
const target_rect: Rect = .{ .x = 100, .y = 0, .w = 50, .h = 50 };

/// A frame of a source and a target taking `kinds`; what the target saw.
const Seen = struct { dragging: bool, drop: ?Drop, cursor: @import("../platform/cursor.zig").Cursor, escape_taken: bool };

fn frame(ui: *Ui, kinds: []const []const u8, dropped_data: *std.ArrayList(u8)) !Seen {
    var f = try ui.begin(200, 100, 1);
    const id = f.id(@src(), 0);
    const i = try f.interact(id, source_rect, .{ .click = true });
    const dragging = try f.dragSource(id, i, .{ .kind = "text/plain", .data = "hello" });
    const drop = f.dropTarget(target_rect, kinds);
    if (drop) |d| if (d.dropped) try dropped_data.appendSlice(testing.allocator, d.payload.data);
    const escape = f.escape_taken;
    try f.end();
    return .{ .dragging = dragging, .drop = drop, .cursor = f.cursor, .escape_taken = escape };
}

fn button(ui: *Ui, pressed: bool, x: f32, y: f32) void {
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = pressed, .x = x, .y = y } });
}

test "held and moved past the threshold, a source drags; released over a target, it drops there" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const text = [_][]const u8{"text/plain"};
    _ = try frame(&ui, &text, &got);
    button(&ui, true, 10, 10);
    try testing.expect(!(try frame(&ui, &text, &got)).dragging);
    ui.addEvent(.{ .pointer_motion = .{ .x = 12, .y = 11 } }); // a wobble: still a click
    try testing.expect(!(try frame(&ui, &text, &got)).dragging);
    ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 10 } });
    const away = try frame(&ui, &text, &got);
    try testing.expect(away.dragging);
    try testing.expectEqual(null, away.drop);
    try testing.expectEqual(.no_drop, away.cursor);
    ui.addEvent(.{ .pointer_motion = .{ .x = 120, .y = 10 } });
    const over = try frame(&ui, &text, &got);
    try testing.expect(over.drop != null and !over.drop.?.dropped);
    try testing.expectEqualStrings("hello", over.drop.?.payload.data);
    try testing.expectEqual(.grabbing, over.cursor);
    button(&ui, false, 120, 10);
    const done = try frame(&ui, &text, &got);
    try testing.expect(done.drop.?.dropped);
    try testing.expectEqualStrings("hello", got.items);
    // Over: nothing drags, nothing drops again.
    const after = try frame(&ui, &text, &got);
    try testing.expect(!after.dragging);
    try testing.expectEqual(null, after.drop);
    try testing.expectEqual(.default, after.cursor);
}

test "released away from targets, or of a kind they don't take, nothing drops" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const files = [_][]const u8{"text/uri-list"};
    _ = try frame(&ui, &files, &got);
    button(&ui, true, 10, 10);
    _ = try frame(&ui, &files, &got);
    ui.addEvent(.{ .pointer_motion = .{ .x = 120, .y = 10 } });
    const over = try frame(&ui, &files, &got);
    try testing.expect(over.dragging);
    try testing.expectEqual(null, over.drop); // not text it takes
    button(&ui, false, 120, 10);
    _ = try frame(&ui, &files, &got);
    try testing.expect(!(try frame(&ui, &files, &got)).dragging);
    try testing.expectEqual(0, got.items.len);
}

test "Escape cancels a drag, and is taken (no dialog closes with it)" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const text = [_][]const u8{"text/plain"};
    _ = try frame(&ui, &text, &got);
    button(&ui, true, 10, 10);
    _ = try frame(&ui, &text, &got);
    ui.addEvent(.{ .pointer_motion = .{ .x = 120, .y = 10 } });
    _ = try frame(&ui, &text, &got);
    ui.addEvent(.{ .key = .{ .key = .escape, .code = 1, .pressed = true } });
    const cancelled = try frame(&ui, &text, &got);
    try testing.expect(!cancelled.dragging);
    try testing.expect(cancelled.escape_taken);
    button(&ui, false, 120, 10);
    const released = try frame(&ui, &text, &got);
    try testing.expectEqual(null, released.drop);
    try testing.expectEqual(0, got.items.len);
}
