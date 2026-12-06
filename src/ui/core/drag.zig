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
//!
//! Drags from other apps (`drag_enter`, `drag_motion`, `drag_leave`,
//! `drop` events from the platform) are drags like the app's own, of
//! kind `text/uri-list` (files: `uris` reads them) or `text/plain`; their
//! data comes with the drop. The platform tells the other app whether
//! the target under the pointer takes it (`Drags.accepted`).
// ponytail: no drag image (the cursor shows the drag); overlapping
// targets all see it (the app nests them apart); drags from the app to
// others aren't offered.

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
    /// A target took the drag in the frame being built, as `chosen`.
    over: bool = false,
    chosen: ?[]const u8 = null,
    /// A drag from another app: the kind a target under it would take
    /// (the platform tells the other app), or null.
    accepted: ?[]const u8 = null,

    /// `source` is `.none` for a drag from another app, whose data comes
    /// when it is dropped (`dropData`), and which offers text, a URI
    /// list or both (`kind` empty: a target picks, `kindFor`).
    /// `received`: the kind another app's data was read as, once it's
    /// in; only targets taking that kind get it.
    pub const Active = struct { source: Id, kind: []u8, data: []u8, outside: bool = false, text: bool = false, uris: bool = false, received: ?[]const u8 = null };

    /// The kinds a drag from another app comes as.
    pub const uri_kind = "text/uri-list";
    pub const text_kind = "text/plain";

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

    /// Starts a drag from another app offering `kind` (its data comes
    /// at the drop).
    pub fn startOutside(d: *Drags, text: bool, uri_list: bool) error{OutOfMemory}!void {
        try d.start(.none, .{ .kind = "", .data = "" });
        const a = &d.active.?;
        a.outside = true;
        a.text = text;
        a.uris = uri_list;
    }

    /// The kind of `kinds` (a target's) the drag in progress comes as,
    /// if any: the app's own drag's kind, or the first of `text/uri-list`
    /// and `text/plain` another app's offers (it holds both until a
    /// target picks).
    pub fn kindFor(d: *const Drags, kinds: []const []const u8) ?[]const u8 {
        const a = d.active orelse return null;
        for (kinds) |k| {
            if (a.received) |r| {
                if (std.mem.eql(u8, k, r)) return r;
            } else if (!a.outside) {
                if (std.mem.eql(u8, k, a.kind)) return a.kind;
            } else if (a.uris and std.mem.eql(u8, k, uri_kind)) {
                return uri_kind;
            } else if (a.text and std.mem.eql(u8, k, text_kind)) {
                return text_kind;
            }
        }
        return null;
    }

    /// The data of a drag from another app, read as `kind` once it was
    /// dropped: from then on, only targets taking `kind` get it.
    pub fn dropData(d: *Drags, kind: []const u8, data: []const u8) error{OutOfMemory}!void {
        const a = if (d.active) |*p| p else return;
        if (!a.outside) return;
        const copy = try d.gpa.dupe(u8, data);
        d.gpa.free(a.data);
        a.data = copy;
        a.received = if (std.mem.eql(u8, kind, uri_kind)) uri_kind else if (std.mem.eql(u8, kind, text_kind)) text_kind else "";
    }

    /// Ends the drag in progress, if any.
    pub fn stop(d: *Drags) void {
        if (d.active) |a| {
            d.gpa.free(a.kind);
            d.gpa.free(a.data);
        }
        d.active = null;
        d.armed = null;
        d.accepted = null;
    }

    /// The payload of the drag in progress.
    pub fn payload(d: *const Drags) ?Payload {
        const a = d.active orelse return null;
        const kind: []const u8 = if (!a.outside) a.kind else a.received orelse if (a.uris) uri_kind else text_kind;
        return .{ .kind = kind, .data = a.data };
    }
};

/// One entry of a `text/uri-list` (RFC 2483 §5): the URI, and for a
/// local file (`file:` with no host or `localhost`) its path,
/// percent-decoded.
pub const Uri = struct { uri: []const u8, path: ?[]const u8 };

/// The entries of a dropped `text/uri-list` (untrusted: lines that
/// aren't sound give no path).
pub fn uris(data: []const u8) UriIterator {
    return .{ .lines = std.mem.splitScalar(u8, data, '\n') };
}

/// See `uris`.
pub const UriIterator = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    /// The next entry; its path is decoded into `buf` (none when it
    /// doesn't fit).
    pub fn next(it: *UriIterator, buf: []u8) error{}!?Uri {
        while (it.lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            return .{ .uri = line, .path = filePath(line, buf) };
        }
        return null;
    }
};

/// A `file:` URI's path, percent-decoded into `buf`; null if it isn't
/// a local file, has a bad escape or a NUL, or doesn't fit.
fn filePath(uri: []const u8, buf: []u8) ?[]const u8 {
    const prefix = "file://";
    if (!std.ascii.startsWithIgnoreCase(uri, prefix)) return null;
    const rest = uri[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const host = rest[0..slash];
    if (host.len != 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) return null;
    // The path ends at a fragment or a query (an escaped `%23` is a `#`
    // in the name).
    const path = rest[slash..];
    const enc = path[0 .. std.mem.indexOfAny(u8, path, "#?") orelse path.len];
    var n: usize = 0;
    var i: usize = 0;
    while (i < enc.len) : (n += 1) {
        if (n >= buf.len) return null;
        var c = enc[i];
        if (c == '%') {
            if (enc.len - i < 3 or !std.ascii.isHex(enc[i + 1]) or !std.ascii.isHex(enc[i + 2])) return null;
            c = std.fmt.parseInt(u8, enc[i + 1 .. i + 3], 16) catch return null;
            i += 3;
        } else i += 1;
        if (c == 0) return null;
        buf[n] = c;
    }
    return buf[0..n];
}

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

test "a drag from another app: entering, over a target that takes its kind, dropped with its data" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const files = [_][]const u8{"text/uri-list"};
    ui.addEvent(.{ .drag_enter = .{ .x = 10, .y = 10, .uris = true, .text = true } });
    const entered = try frame(&ui, &files, &got);
    try testing.expectEqual(null, entered.drop); // not over the target yet
    try testing.expectEqual(null, ui.drags.accepted);
    ui.addEvent(.{ .drag_motion = .{ .x = 120, .y = 10 } });
    const over = try frame(&ui, &files, &got);
    try testing.expect(over.drop != null);
    // The platform is told which kind the app would take.
    try testing.expectEqualStrings("text/uri-list", ui.drags.accepted.?);
    ui.addEvent(.{ .drop = .{ .x = 120, .y = 10 } });
    try ui.drags.dropData("text/uri-list", "file:///tmp/a%20b.txt\r\n");
    const dropped = try frame(&ui, &files, &got);
    try testing.expect(dropped.drop.?.dropped);
    try testing.expectEqualStrings("file:///tmp/a%20b.txt\r\n", got.items);
    try testing.expectEqual(null, ui.drags.payload());
}

test "a drag from another app that leaves is gone; text alone is offered as text" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const text = [_][]const u8{"text/plain"};
    ui.addEvent(.{ .drag_enter = .{ .x = 120, .y = 10, .text = true } });
    const over = try frame(&ui, &text, &got);
    try testing.expectEqualStrings("text/plain", over.drop.?.payload.kind);
    ui.addEvent(.drag_leave);
    const left = try frame(&ui, &text, &got);
    try testing.expectEqual(null, left.drop);
    try testing.expectEqual(null, ui.drags.payload());
    try testing.expectEqual(null, ui.drags.accepted);
}

test "uri lists: comments and blank lines skipped, file URIs to paths, percent-decoded" {
    var buf: [256]u8 = undefined;
    var it = uris("# a comment\r\nfile:///home/me/a%20b.txt\r\n\r\nhttps://example.org/x\nfile://localhost/etc/hosts\nfile:///bad%zz\n");
    try testing.expectEqualStrings("/home/me/a b.txt", (try it.next(&buf)).?.path.?);
    const web = (try it.next(&buf)).?;
    try testing.expectEqual(null, web.path);
    try testing.expectEqualStrings("https://example.org/x", web.uri);
    try testing.expectEqualStrings("/etc/hosts", (try it.next(&buf)).?.path.?);
    try testing.expectEqual(null, (try it.next(&buf)).?.path); // bad escape: no path
    try testing.expectEqual(null, try it.next(&buf));
}

test "a drag whose release never comes (the pointer left: a grab broke) ends; the next click drops nothing" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const text = [_][]const u8{"text/plain"};
    _ = try frame(&ui, &text, &got);
    button(&ui, true, 10, 10);
    _ = try frame(&ui, &text, &got);
    ui.addEvent(.{ .pointer_motion = .{ .x = 120, .y = 10 } });
    try testing.expect((try frame(&ui, &text, &got)).dragging);
    ui.addEvent(.pointer_leave);
    try testing.expect(!(try frame(&ui, &text, &got)).dragging);
    ui.addEvent(.{ .pointer_enter = .{ .x = 120, .y = 10 } });
    button(&ui, true, 120, 10);
    button(&ui, false, 120, 10);
    const click = try frame(&ui, &text, &got);
    try testing.expectEqual(null, click.drop);
    try testing.expectEqual(0, got.items.len);
}

test "while another app's drop is read, a click isn't its drop; the drop event is" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const text = [_][]const u8{"text/plain"};
    ui.addEvent(.{ .drag_enter = .{ .x = 120, .y = 10, .text = true } });
    _ = try frame(&ui, &text, &got);
    button(&ui, true, 120, 10);
    button(&ui, false, 120, 10);
    const click = try frame(&ui, &text, &got);
    try testing.expect(click.drop == null or !click.drop.?.dropped);
    ui.addEvent(.{ .drop = .{ .x = 120, .y = 10 } });
    try ui.drags.dropData("text/plain", "dropped");
    try testing.expect((try frame(&ui, &text, &got)).drop.?.dropped);
    try testing.expectEqualStrings("dropped", got.items);
}

test "uri escapes take two hex digits, no sign" {
    var buf: [64]u8 = undefined;
    var it = uris("file:///a%+f\nfile:///b%2F\n");
    try testing.expectEqual(null, (try it.next(&buf)).?.path);
    try testing.expectEqualStrings("/b/", (try it.next(&buf)).?.path.?);
}

test "a press then a scale change, the pointer unmoved: no drag" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const S = struct {
        fn source(u: *Ui, w: f32, h: f32, scale: f32) !bool {
            var f = try u.begin(w, h, scale);
            const id = f.id(@src(), 0);
            const i = try f.interact(id, .{ .x = 0, .y = 0, .w = 50 * scale, .h = 50 * scale }, .{ .click = true });
            const dragging = try f.dragSource(id, i, .{ .kind = "text/plain", .data = "hello" });
            try f.end();
            return dragging;
        }
    };
    _ = try S.source(&ui, 200, 100, 1);
    button(&ui, true, 10, 10);
    try testing.expect(!try S.source(&ui, 200, 100, 1));
    ui.addEvent(.{ .resize = .{ .width = 400, .height = 200, .scale = 2 } });
    try testing.expect(!try S.source(&ui, 400, 200, 2));
}

test "another app offering files and text: a target taking text gets text" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const text = [_][]const u8{"text/plain"};
    ui.addEvent(.{ .drag_enter = .{ .x = 120, .y = 10, .text = true, .uris = true } });
    const over = try frame(&ui, &text, &got);
    try testing.expectEqualStrings("text/plain", over.drop.?.payload.kind);
    try testing.expectEqualStrings("text/plain", ui.drags.accepted.?);
    const files = [_][]const u8{"text/uri-list"};
    _ = try frame(&ui, &files, &got);
    try testing.expectEqualStrings("text/uri-list", ui.drags.accepted.?);
}

test "a release over the target then the pointer leaving, in one frame: it drops" {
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
    button(&ui, false, 120, 10);
    ui.addEvent(.pointer_leave);
    _ = try frame(&ui, &text, &got);
    try testing.expectEqualStrings("hello", got.items);
}

test "a file URI's fragment and query aren't part of its path; an escaped # is" {
    var buf: [64]u8 = undefined;
    var it = uris("file:///tmp/report.txt#page=2\nfile:///tmp/a?x=1\nfile:///tmp/b%23c\n");
    try testing.expectEqualStrings("/tmp/report.txt", (try it.next(&buf)).?.path.?);
    try testing.expectEqualStrings("/tmp/a", (try it.next(&buf)).?.path.?);
    try testing.expectEqualStrings("/tmp/b#c", (try it.next(&buf)).?.path.?);
}

test "moved past the threshold and let go in one batch, a source still drops" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const text = [_][]const u8{"text/plain"};
    _ = try frame(&ui, &text, &got);
    button(&ui, true, 10, 10);
    _ = try frame(&ui, &text, &got);
    ui.addEvent(.{ .pointer_motion = .{ .x = 120, .y = 10 } });
    button(&ui, false, 120, 10);
    _ = try frame(&ui, &text, &got);
    try testing.expectEqualStrings("hello", got.items);
}

test "a release over the target then Escape, in one batch: it drops; Escape first cancels" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const text = [_][]const u8{"text/plain"};
    const escape: Event = .{ .key = .{ .key = .escape, .code = 1, .pressed = true } };
    for ([_]bool{ true, false }) |release_first| {
        got.clearRetainingCapacity();
        _ = try frame(&ui, &text, &got);
        button(&ui, true, 10, 10);
        _ = try frame(&ui, &text, &got);
        ui.addEvent(.{ .pointer_motion = .{ .x = 120, .y = 10 } });
        _ = try frame(&ui, &text, &got);
        if (!release_first) ui.addEvent(escape);
        button(&ui, false, 120, 10);
        if (release_first) ui.addEvent(escape);
        _ = try frame(&ui, &text, &got);
        try testing.expectEqualStrings(if (release_first) "hello" else "", got.items);
    }
}
