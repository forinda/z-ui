// SPDX-License-Identifier: MIT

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
//!
//! Drags out to other apps: a drag whose kind other apps know
//! (`exportable`: files as a `text/uri-list`, `fileUris` makes one; text;
//! a PNG or JPEG image; HTML) that leaves the window is handed to the
//! platform (`Window.startDrag`, Wayland's `wl_data_device.start_drag`),
//! with what the other app may do (`Payload.actions`: copy, move, ask)
//! and a picture under the pointer (`Payload.icon`). The source hears
//! how it ended in a later frame (`Frame.dragEnded`: copied, moved, or
//! cancelled). Brought back over the window, it is still the app's own
//! drag: its targets see it and a drop on one is an in-app drop. Escape
//! cancels it.
// ponytail: overlapping targets all see it (the app nests them apart);
// a drag out offers one format (its kind), and its icon is drawn at
// buffer scale 1 with its corner at the pointer; more formats, a
// hotspot and HiDPI icons when an app needs them.

const std = @import("std");
const Id = @import("id.zig").Id;
const Event = @import("../platform/event.zig").Event;
const open_uri = @import("../platform/portal/open_uri.zig");
const formats = @import("../platform/formats.zig");
const application = @import("../platform/portal/application.zig");
const Bitmap = @import("../render/Bitmap.zig");

/// What a drag carries.
pub const Payload = struct {
    /// What the data is: a MIME type (`text/plain`, `text/uri-list`) or
    /// a name of the app's own.
    kind: []const u8,
    data: []const u8,
    /// What another app may do with it, if it leaves the window (only
    /// `exportable` kinds do): a `move` tells the source to delete its
    /// own (`Frame.dragEnded`).
    actions: Actions = .{},
    /// A picture shown under the pointer while it is over other apps
    /// (copied when the drag starts); null for the cursor alone.
    icon: ?Bitmap = null,
};

/// What another app may do with a drag out (`Payload.actions`).
pub const Actions = Event.DragActions;

/// How a drag out to other apps ended: copied, moved (the source deletes
/// its own), or cancelled (refused, dropped nowhere, Escape).
pub const Outcome = Event.DragEnd;

/// A drag out that ended, for the widget it started from
/// (`Frame.dragEnded`).
pub const Ended = struct { source: Id, outcome: Outcome };

/// Whether a drag of `kind` may go out to other apps: kinds every
/// desktop app knows (a `text/uri-list` of files, plain text, HTML, PNG
/// and JPEG images). An app's own kinds (`zui/tab`) stay in the app.
pub fn exportable(kind: []const u8) bool {
    if (formats.isText(kind)) return true;
    for ([_][]const u8{ "text/uri-list", formats.html, formats.png, formats.jpeg }) |k| {
        if (std.ascii.eqlIgnoreCase(kind, k)) return true;
    }
    return false;
}

/// A `text/uri-list` (RFC 2483) of `paths` (absolute), each a `file://`
/// URI with every byte but letters, digits and `-._~/` percent-encoded,
/// ended by CRLF: a drag of files, for file managers. Caller frees.
pub fn fileUris(gpa: std.mem.Allocator, paths: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (paths) |p| {
        // ponytail: a relative path is taken from the root; resolve it
        // against the cwd here if an app needs that.
        try out.appendSlice(gpa, if (p.len > 0 and p[0] == '/') "file://" else "file:///");
        try application.encodePath(gpa, &out, p);
        try out.appendSlice(gpa, "\r\n");
    }
    return out.toOwnedSlice(gpa);
}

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
    /// A drag from another app, or the app's own back over the window
    /// from outside: the kind a target under it would take (the platform
    /// tells the compositor), or null.
    accepted: ?[]const u8 = null,
    /// A drag out ended in the frame being built (a `drag_end` event).
    ended: ?Ended = null,
    /// Escape cancelled a drag out: the platform is to be told
    /// (`Window.cancelDrag`).
    cancel_out: bool = false,

    /// `source` is `.none` for a drag from another app, whose data comes
    /// when it is dropped (`dropData`), and which offers text, a URI
    /// list or both (`kind` empty: a target picks, `kindFor`).
    /// `received`: the kind another app's data was read as, once it's
    /// in; only targets taking that kind get it.
    /// `exported`: the app's own drag, handed to the platform when it
    /// left the window (other apps see it; its drop comes as a `drop`
    /// event if it lands back here); `tried`: handing it over was tried
    /// (once a drag). `icon`: owned pixels, `stride` = `width`.
    /// Another kind a drop was read as, and its data (owned).
    pub const Alt = struct { kind: []const u8, data: []u8 };

    pub const Active = struct {
        source: Id,
        kind: []u8,
        data: []u8,
        outside: bool = false,
        text: bool = false,
        uris: bool = false,
        png: bool = false,
        jpeg: bool = false,
        received: ?[]const u8 = null,
        /// #1057 review: other kinds the same drop was read as (a platform reading every kind offered when no
        /// target had chosen yet), each owned; targets taking one get it.
        alts: [3]Alt = undefined,
        alts_len: u8 = 0,
        actions: Event.DragActions = .{},
        icon: ?Bitmap = null,
        exported: bool = false,
        tried: bool = false,
        /// #795: the app's own drag from another of its windows (that
        /// window's id), handed to the platform there: a copy of its
        /// payload, let go by the `drop` event the platform sends here.
        from: ?u32 = null,

        /// Whether it is let go by a `drop` event (another app's, the
        /// app's own out and back, or from another of its windows), not
        /// a button release.
        pub fn byDrop(a: Active) bool {
            return a.outside or a.exported or a.from != null;
        }
    };

    /// The kinds a drag from another app comes as.
    pub const uri_kind = "text/uri-list";
    pub const text_kind = "text/plain";
    pub const png_kind = "image/png";
    pub const jpeg_kind = "image/jpeg";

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
        errdefer d.gpa.free(data);
        const icon: ?Bitmap = if (p.icon) |b| try copyIcon(d.gpa, b) else null;
        d.stop();
        d.active = .{ .source = source, .kind = kind, .data = data, .actions = p.actions, .icon = icon };
    }

    fn copyIcon(gpa: std.mem.Allocator, b: Bitmap) error{OutOfMemory}!?Bitmap {
        if (b.width <= 0 or b.height <= 0) return null;
        const w: usize = @intCast(b.width);
        const pixels = try gpa.alloc(u32, w * @as(usize, @intCast(b.height)));
        for (0..@intCast(b.height)) |y| @memcpy(pixels[y * w ..][0..w], b.pixels[y * b.stride ..][0..w]);
        return .{ .pixels = pixels, .width = b.width, .height = b.height, .stride = w };
    }

    /// #795: starts the drag another of the app's windows (`window`)
    /// handed out, now over this one: a copy of its payload.
    pub fn startFrom(d: *Drags, window: u32, p: Payload) error{OutOfMemory}!void {
        try d.start(.none, p);
        d.active.?.from = window;
    }

    /// Starts a drag from another app offering what `e` says (its data
    /// comes at the drop).
    pub fn startOutside(d: *Drags, e: Event.DragEnter) error{OutOfMemory}!void {
        try d.start(.none, .{ .kind = "", .data = "" });
        const a = &d.active.?;
        a.outside = true;
        a.text = e.text;
        a.uris = e.uris;
        a.png = e.png;
        a.jpeg = e.jpeg;
    }

    /// The kind of `kinds` (a target's) the drag in progress comes as,
    /// if any: the app's own drag's kind, or the first of `text/uri-list`,
    /// `text/plain`, `image/png` and `image/jpeg` another app's offers
    /// (it holds them all until a target picks).
    pub fn kindFor(d: *const Drags, kinds: []const []const u8) ?[]const u8 {
        const a = d.active orelse return null;
        for (kinds) |k| {
            if (a.received) |r| {
                if (std.mem.eql(u8, k, r)) return r;
                for (a.alts[0..a.alts_len]) |alt| if (std.mem.eql(u8, k, alt.kind)) return alt.kind;
            } else if (!a.outside) {
                // Review of #795: from another window, a kind others know
                // matches as the platform would (text's names, case aside).
                const same = if (a.from != null and exportable(a.kind)) formats.matches(k, a.kind) else std.mem.eql(u8, k, a.kind);
                if (same) return a.kind;
            } else if (a.uris and std.mem.eql(u8, k, uri_kind)) {
                return uri_kind;
            } else if (a.text and std.mem.eql(u8, k, text_kind)) {
                return text_kind;
            } else if (a.png and std.mem.eql(u8, k, png_kind)) {
                return png_kind;
            } else if (a.jpeg and std.mem.eql(u8, k, jpeg_kind)) {
                return jpeg_kind;
            }
        }
        return null;
    }

    /// The data of a drag from another app, read as `kind` once it was
    /// dropped: from then on, only targets taking `kind` get it.
    pub fn dropData(d: *Drags, kind: []const u8, data: []const u8) error{OutOfMemory}!void {
        const a = if (d.active) |*p| p else return;
        if (!a.outside) return;
        const known = for ([_][]const u8{ uri_kind, text_kind, png_kind, jpeg_kind }) |k| {
            if (std.mem.eql(u8, kind, k)) break k;
        } else "";
        // #1057 review: a second kind of the same drop kept beside the first.
        if (a.received) |r| if (known.len > 0 and !std.mem.eql(u8, r, known)) {
            for (a.alts[0..a.alts_len]) |alt| if (std.mem.eql(u8, alt.kind, known)) return;
            if (a.alts_len == a.alts.len) return;
            a.alts[a.alts_len] = .{ .kind = known, .data = try d.gpa.dupe(u8, data) };
            a.alts_len += 1;
            return;
        };
        const copy = try d.gpa.dupe(u8, data);
        d.gpa.free(a.data);
        a.data = copy;
        a.received = known;
    }

    /// Ends the drag in progress, if any.
    pub fn stop(d: *Drags) void {
        if (d.active) |a| {
            d.gpa.free(a.kind);
            d.gpa.free(a.data);
            for (a.alts[0..a.alts_len]) |alt| d.gpa.free(alt.data);
            if (a.icon) |b| d.gpa.free(b.pixels);
        }
        d.active = null;
        d.armed = null;
        d.accepted = null;
    }

    /// The payload of the drag in progress as `kind` (one of `kindFor`'s): a drop read as several kinds gives that
    /// kind's data.
    pub fn payloadAs(d: *const Drags, kind: []const u8) ?Payload {
        var p = d.payload() orelse return null;
        const a = d.active.?;
        for (a.alts[0..a.alts_len]) |alt| if (std.mem.eql(u8, alt.kind, kind)) {
            p.data = alt.data;
        };
        p.kind = kind;
        return p;
    }

    /// The payload of the drag in progress.
    pub fn payload(d: *const Drags) ?Payload {
        const a = d.active orelse return null;
        const kind: []const u8 = if (!a.outside) a.kind else a.received orelse if (a.uris) uri_kind else text_kind;
        return .{ .kind = kind, .data = a.data, .actions = a.actions, .icon = a.icon };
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
            return .{ .uri = line, .path = open_uri.filePath(line, buf) };
        }
        return null;
    }
};

const testing = std.testing;
const Ui = @import("Ui.zig");

test "#1057 review: a drop read as several kinds gives each target its own" {
    var d: Drags = .init(testing.allocator);
    defer d.deinit();
    try d.startOutside(.{ .x = 0, .y = 0, .uris = true, .text = true });
    try d.dropData(Drags.uri_kind, "file:///C:/a.txt\r\n");
    try d.dropData(Drags.text_kind, "hello");
    try testing.expectEqualStrings(Drags.text_kind, d.kindFor(&.{Drags.text_kind}).?);
    try testing.expectEqualStrings("hello", d.payloadAs(Drags.text_kind).?.data);
    try testing.expectEqualStrings("file:///C:/a.txt\r\n", d.payloadAs(Drags.uri_kind).?.data);
    try testing.expectEqual(@as(?[]const u8, null), d.kindFor(&.{Drags.png_kind}));
}

test "review of #795: a drag from another of the app's windows offering text matches text's other names, case aside; an app's kind only exactly" {
    var d: Drags = .init(testing.allocator);
    defer d.deinit();
    try d.startFrom(1, .{ .kind = "text/plain;charset=utf-8", .data = "hi" });
    try testing.expect(d.kindFor(&.{"text/plain"}) != null);
    try testing.expect(d.kindFor(&.{"TEXT/PLAIN;charset=utf-8"}) != null);
    try d.startFrom(1, .{ .kind = "application/x-zui-tab", .data = "" });
    try testing.expectEqual(null, d.kindFor(&.{"APPLICATION/X-ZUI-TAB"}));
    try testing.expect(d.kindFor(&.{"application/x-zui-tab"}) != null);
}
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
    ui.addEvent(.{ .key = .{ .sym = .escape, .code = 1, .pressed = true } });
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
    const escape: Event = .{ .key = .{ .sym = .escape, .code = 1, .pressed = true } };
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

test "files go out as a uri list: file URIs, percent-encoded, CRLF; read back to the same paths" {
    const list = try fileUris(testing.allocator, &.{ "/home/me/a b.txt", "/tmp/50%#?é", "rel" });
    defer testing.allocator.free(list);
    try testing.expectEqualStrings("file:///home/me/a%20b.txt\r\nfile:///tmp/50%25%23%3F%C3%A9\r\nfile:///rel\r\n", list);
    var buf: [64]u8 = undefined;
    var it = uris(list);
    try testing.expectEqualStrings("/home/me/a b.txt", (try it.next(&buf)).?.path.?);
    try testing.expectEqualStrings("/tmp/50%#?é", (try it.next(&buf)).?.path.?);
    const Try = struct {
        fn run(gpa: std.mem.Allocator) !void {
            gpa.free(try fileUris(gpa, &.{ "/a", "/b c" }));
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Try.run, .{});
}

test "only kinds other apps know go out: files, text, HTML, images; an app's own stay in" {
    for ([_][]const u8{ "text/uri-list", "text/plain", "UTF8_STRING", "text/plain;charset=utf-8", "text/html", "image/png", "IMAGE/JPEG" }) |k| try testing.expect(exportable(k));
    for ([_][]const u8{ "zui/tab", "zui/list-row", "", "image/x-app" }) |k| try testing.expect(!exportable(k));
}

test "a drag's icon is copied when it starts (stride dropped); out of memory leaks nothing" {
    var px = [_]u32{ 1, 2, 9, 3, 4, 9 }; // 2×2 in a stride of 3
    const icon: Bitmap = .{ .pixels = &px, .width = 2, .height = 2, .stride = 3 };
    var d: Drags = .init(testing.allocator);
    defer d.deinit();
    try d.start(.none, .{ .kind = "image/png", .data = "png", .icon = icon, .actions = .{ .move = true } });
    px[0] = 7;
    const got = d.active.?.icon.?;
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, got.pixels);
    try testing.expectEqual(2, got.stride);
    try testing.expect(d.active.?.actions.move);
    const Try = struct {
        fn run(gpa: std.mem.Allocator, b: Bitmap) !void {
            var dd: Drags = .init(gpa);
            defer dd.deinit();
            try dd.start(.none, .{ .kind = "a", .data = "b", .icon = b });
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Try.run, .{icon});
}

test "review of #548: the drag in progress's payload keeps its actions and icon" {
    var px = [_]u32{ 1, 2, 3, 4 };
    var d: Drags = .init(testing.allocator);
    defer d.deinit();
    try d.start(.none, .{ .kind = "image/png", .data = "png", .icon = .{ .pixels = &px, .width = 2, .height = 2, .stride = 2 }, .actions = .{ .copy = false, .move = true } });
    const p = d.payload().?;
    try testing.expectEqual(Actions{ .copy = false, .move = true }, p.actions);
    try testing.expectEqualSlices(u32, &px, p.icon.?.pixels);
}
