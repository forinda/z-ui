// SPDX-License-Identifier: MIT

//! Copy and paste through the Wayland data device
//! (https://wayland.freedesktop.org/docs/html/apa.html, wl_data_device_manager,
//! wl_data_device, wl_data_source, wl_data_offer).
//!
//! Copying makes a `wl_data_source` that offers each of the copy's
//! formats (`formats.Items`: plain text under its three names, HTML, a
//! PNG...) and sets it as the seat's selection. When someone pastes, the
//! compositor sends `send(mime, fd)`: we write that format into the fd (a
//! pipe to the paster), never blocking: what the pipe won't take yet is
//! written when it can (`pump`, from the window's wait), so a paster that
//! is slow to read stalls nothing. Another client copying cancels our
//! source. A source we destroy is kept until a `wl_display.sync` sent
//! after the destroy comes back: `send`s the compositor sent before it
//! saw the destroy still carry fds, which must be taken and closed.
//!
//! Pasting: the compositor announces every offer (`data_offer`, then one
//! `offer(mime)` per type, kept with it), then says which is the
//! selection (`selection`). A paste names the types it takes, best
//! first; the first the offer has is read: we pass the write end of a
//! pipe in `receive(mime, fd)` and read the other end as the source
//! writes it, in the background; when it closes its end, a `paste` event
//! says the data is there, and pasting again takes it. It is kept until
//! the selection changes or another type is asked for. When the
//! selection is our own source, the data comes straight from memory.
//!
//! Drops from other clients come through the same device: `enter` names
//! the drag's offer (text, a `text/uri-list`, or both), `motion` moves
//! it, `leave` ends it; each is an event for the app. The app's drop
//! targets say whether they would take it (`acceptDrag`: `accept` with
//! the MIME type, copy as the only action); on `drop` its data is read
//! through a pipe like a paste, then a `drop` event says it is in
//! (`dropData`, kept for the window it landed on) and the offer is
//! finished, if all of it came (cut short, it is destroyed unfinished:
//! the source hears it cancelled, not done, and keeps what a move
//! would delete).
//!
//! Drags out to other clients (`startDrag`): a `wl_data_source` of their
//! own offering the payload's formats and actions (`set_actions`: copy,
//! move, ask), then `wl_data_device.start_drag` from the press, with an
//! icon surface if the app gave one. Other clients read it through
//! `send` as they would the selection. The source hears `action` (what
//! the target and the user chose), then `dnd_finished` (a `drag_end`
//! event: copy or move) or `cancelled` (refused, dropped nowhere); either
//! way it is destroyed. Over our own surfaces the drag comes back as an
//! offer like another client's, but it is ours (only one drag goes at a
//! time; copy or move both suit it). Over the surface it started from it
//! is accepted as the first type we offered when the app's targets take
//! it, and its drop is a `drop` event with nothing read (the app has its
//! data) and the offer finished; over another window's it is read like
//! another client's drop, unless it offers no type we read (an app's own
//! kind, #795): then it is ours there too, dropped with nothing read.
//!
//! The primary selection (selected text, pasted by a middle click) is
//! the same machinery over its own objects
//! (https://wayland.app/protocols/primary-selection-unstable-v1,
//! zwp_primary_selection_device_manager_v1, zwp_primary_selection_device_v1,
//! zwp_primary_selection_source_v1, zwp_primary_selection_offer_v1):
//! a `Clipboard` of kind `primary`, with that protocol's opcodes and no
//! drags.
//!
//! Everything from the compositor is untrusted: unknown ids, missing fds
//! and odd MIME types are ignored (`formats.valid`; an offer keeps
//! `max_offer_types` bytes of them), and pasted or dropped data is cut at
//! `max_paste`.
// ponytail: drops from other clients ask for copy only (no move), and
// a drag out needs version 3 (results come only from then). Each paste
// in progress holds its own copy of the
// data (at most `max_writes` at once; more are refused, and a paster that
// takes nothing for `write_timeout_ms` is given up on); share the copy
// (counted) if big images make that show. One paste is read at a time:
// asking for another type waits for the read in progress, then replaces
// it once read; two askers take turns (a read each); a cache per type
// if that shows.

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("Connection.zig");
const trace = @import("trace.zig");
const wire = @import("wire.zig");
const event = @import("../event.zig");
const formats = @import("../formats.zig");
const Queue = event.Queue;
const Event = @import("../event.zig").Event;

const log = std.log.scoped(.wayland);

pub const version = 3;
/// The primary selection protocol's version we speak.
pub const primary_version = 1;

/// Which selection a `Clipboard` is: the clipboard (wl_data_device:
/// copy, paste, drops) or the primary selection
/// (zwp_primary_selection_device_v1: selected text, middle-click paste).
pub const Kind = enum { clipboard, primary };

/// Opcodes both protocols share in shape, numbered per protocol.
const Ops = struct {
    source_send: u16, // event
    source_cancelled: u16, // event
    device_set_selection: u16,
    device_selection: u16, // event
    offer_receive: u16,
    offer_destroy: u16,
    source: trace.Interface,
    device: trace.Interface,
    offer: trace.Interface,
};

const ops = std.EnumArray(Kind, Ops).init(.{
    .clipboard = .{
        .source_send = 1,
        .source_cancelled = 2,
        .device_set_selection = 1,
        .device_selection = 5,
        .offer_receive = 1,
        .offer_destroy = 2,
        .source = .wl_data_source,
        .device = .wl_data_device,
        .offer = .wl_data_offer,
    },
    .primary = .{
        .source_send = 0,
        .source_cancelled = 1,
        .device_set_selection = 0,
        .device_selection = 1,
        .offer_receive = 0,
        .offer_destroy = 1,
        .source = .zwp_primary_selection_source_v1,
        .device = .zwp_primary_selection_device_v1,
        .offer = .zwp_primary_selection_offer_v1,
    },
});

const op = struct {
    // The same in both protocols.
    const manager_create_source = 0;
    const manager_get_device = 1;
    const display_sync = 0;
    const callback_done = 0; // event
    const source_offer = 0;
    const source_destroy = 1;
    const device_data_offer = 0; // event
    const offer_offer = 0; // event
    // The clipboard's only.
    const device_release = 2; // since v2
    const device_enter = 1; // event
    const device_leave = 2; // event
    const device_motion = 3; // event
    const device_drop = 4; // event
    const offer_accept = 0;
    const offer_finish = 3; // since v3
    const offer_set_actions = 4; // since v3
    const action_copy = 1;
    const action_move = 2;
    const device_start_drag = 0;
    const source_set_actions = 2; // since v3
    const source_dnd_finished = 4; // event, since v3
    const source_action = 5; // event, since v3
    const surface_destroy = 0;
    const buffer_destroy = 0;
    // The primary selection's only.
    const primary_manager_destroy = 2;
    const primary_device_destroy = 1;
};

const text_types = formats.text_types;

/// Longest text a paste reads.
pub const max_paste = 64 << 20;
/// How long a paste waits for the source to write, in ms, each time:
/// then what came is pasted.
const paste_timeout_ms = 2000;
/// Most pastes of our text in progress at once.
pub const max_writes = 4;
/// How many fds `pollFds` gives: a paste, a drop, the writes.
pub const poll_len = 2 + max_writes;

pub const Error = Connection.Error || wire.Reader.Error || error{ OutOfMemory, SystemResources };

/// How many bytes of MIME types an offer keeps (a browser offers a
/// dozen); types past them are dropped, but text and URI lists are
/// always known.
pub const max_offer_types = 1024;

/// An offer announced by the compositor: the best text type it has,
/// whether it has a list of URIs (files), and its types.
const Offer = struct {
    id: u32,
    text: ?u8 = null,
    uris: bool = false,
    /// Its types, each ended by a newline (`formats.valid` has none).
    types: [max_offer_types]u8 = undefined,
    types_len: u16 = 0,

    /// Keeps `mime` as one of its types, if it is one we take and
    /// there's room.
    fn add(o: *Offer, mime: []const u8) void {
        for (text_types, 0..) |t, i| if (std.ascii.eqlIgnoreCase(mime, t)) {
            if (o.text == null or i < o.text.?) o.text = @intCast(i);
        };
        if (std.ascii.eqlIgnoreCase(mime, uri_list)) o.uris = true;
        if (!formats.valid(mime) or o.types_len + mime.len + 1 > o.types.len) return;
        @memcpy(o.types[o.types_len..][0..mime.len], mime);
        o.types[o.types_len + mime.len] = '\n';
        o.types_len += @intCast(mime.len + 1);
    }

    /// The type to ask it for, for the first of `wanted` it has (as the
    /// offer names it), and which of `wanted` that was.
    fn pick(o: *const Offer, wanted: []const []const u8) ?struct { mime: []const u8, wanted: usize } {
        for (wanted, 0..) |w, i| {
            if (formats.isText(w)) {
                if (o.text) |t| return .{ .mime = text_types[t], .wanted = i };
                continue;
            }
            var it = std.mem.splitScalar(u8, o.types[0..o.types_len], '\n');
            while (it.next()) |m| if (m.len > 0 and std.ascii.eqlIgnoreCase(m, w)) return .{ .mime = m, .wanted = i };
        }
        return null;
    }
};

/// The MIME type of a list of URIs (RFC 2483).
const uri_list = "text/uri-list";

/// A drag from another client over our surface.
const Drag = struct {
    /// Its offer; 0 for none.
    offer: u32 = 0,
    /// The enter's serial, for `accept`.
    serial: u32 = 0,
    /// Where the pointer is, in surface units (logical); in pixels once
    /// dropped (at the scale then).
    at: Event.Point = .{ .x = 0, .y = 0 },
    /// The MIME type we said we'd take; null for none.
    accepted: ?[]const u8 = null,
    /// It was dropped: its data is being read.
    dropped: bool = false,
    /// It is our own drag out, back over our surface.
    own: bool = false,
};

/// Our drag out to other clients, while it goes.
const Out = struct {
    source: u32 = 0,
    items: ?formats.Items = null,
    /// The surface it started from: a drop there has its data.
    origin: u32 = 0,
    /// Its icon's surface and buffer; 0 for none.
    icon: u32 = 0,
    icon_buffer: u32 = 0,
    /// The action chosen last (`action` event).
    action: u32 = 0,
};

/// Our text being written to a paster.
const Write = struct {
    fd: linux.fd_t = -1,
    text: []u8 = &.{},
    done: usize = 0,
    /// When the paster is given up on, unless it takes more (ms).
    deadline: i64 = 0,
};

/// Another client's selection, being read or read.
const Read = struct {
    /// The pipe's read end; -1 once read (or before).
    fd: linux.fd_t = -1,
    /// The offer read; 0 for none.
    offer: u32 = 0,
    /// The type read, as the offer names it.
    mime: [formats.max_mime_len]u8 = undefined,
    mime_len: usize = 0,
    bytes: std.ArrayList(u8) = .empty,
    /// When the source is given up on, unless it writes more (ms).
    deadline: i64 = 0,
    done: bool = false,
    /// Whether it ended at the source's end of file: not cut short by a
    /// timeout, `max_paste`, a failed read or no memory.
    complete: bool = false,
    /// Whether the `paste` event for it was queued.
    announced: bool = false,
};

/// A source we destroyed, and the sync that says the compositor has seen
/// the destroy.
const Dead = struct { source: u32 = 0, sync: u32 = 0 };

/// wl_data_device.enter's opcode: a drag from another app entered one of
/// our surfaces (its second argument), for the window to route it.
pub const device_enter_opcode = op.device_enter;

pub const Clipboard = struct {
    gpa: std.mem.Allocator,
    kind: Kind = .clipboard,
    manager: u32 = 0,
    device: u32 = 0,
    device_version: u32 = 0,
    /// Our selection, while it is one: the source and its formats.
    source: u32 = 0,
    items: ?formats.Items = null,
    /// Offers alive (announced, not destroyed).
    offers: [max_offers]Offer = undefined,
    offers_len: usize = 0,
    /// The offer that is the selection, 0 for none (or our own).
    selection: u32 = 0,
    /// Sources we destroyed, until the compositor has surely seen it: a
    /// `send` it sent before still carries an fd, which must be taken and
    /// closed (else the next fd-carrying event gets it).
    // ponytail: more than `dead.len` copies before one sync comes back
    // forget the oldest early.
    dead: [32]Dead = @splat(.{}),
    dead_next: usize = 0,
    writes: [max_writes]Write = @splat(.{}),
    read: Read = .{},
    /// A drag from another client in progress, and its drop's data.
    drag: Drag = .{},
    /// Our drag out, while it goes.
    out: Out = .{},
    drop: Read = .{},
    /// Drops read in full, oldest first, until the app takes each
    /// (`takeDrop`): a new drag doesn't lose one the app hasn't seen.
    drops: [event.max_drops]Done = undefined,
    drops_len: usize = 0,
    /// The connection, for finishing a drop when its data is in (set by
    /// `handle`).
    conn: *Connection = undefined,
    /// How long a paster may take nothing before its write is given up
    /// on (ms): one that never reads would hold its slot for good.
    write_timeout_ms: i64 = 10_000,

    const max_offers = 8;
    /// Lowest id a server-created object (an offer) can have.
    const server_ids = 0xff00_0000;

    /// A clipboard of `kind`, with no device until `start`.
    pub fn init(gpa: std.mem.Allocator, kind: Kind) Clipboard {
        return .{ .gpa = gpa, .kind = kind };
    }

    /// The opcodes and interfaces of its protocol.
    fn protocol(cb: *const Clipboard) Ops {
        return ops.get(cb.kind);
    }

    /// Gets the seat's device from the bound manager.
    pub fn start(cb: *Clipboard, c: *Connection, manager: u32, manager_version: u32, seat: u32) Error!void {
        cb.manager = manager;
        cb.device_version = manager_version;
        cb.device = try c.newObject(cb.protocol().device);
        try c.request(manager, op.manager_get_device, .{ cb.device, seat });
    }

    /// Destroys what is left (best effort: the compositor may be gone).
    pub fn deinit(cb: *Clipboard, c: *Connection) void {
        cb.dropSource(c);
        cb.endOut(c);
        for (&cb.writes) |*w| cb.endWrite(w);
        cb.endRead(&cb.read);
        cb.endRead(&cb.drop);
        for (cb.drops[0..cb.drops_len]) |d| cb.gpa.free(d.data);
        for (cb.offers[0..cb.offers_len]) |o| c.request(o.id, cb.protocol().offer_destroy, .{}) catch {};
        switch (cb.kind) {
            .clipboard => if (cb.device != 0 and cb.device_version >= 2) c.request(cb.device, op.device_release, .{}) catch {},
            .primary => {
                if (cb.device != 0) c.request(cb.device, op.primary_device_destroy, .{}) catch {};
                if (cb.manager != 0) c.request(cb.manager, op.primary_manager_destroy, .{}) catch {};
            },
        }
        cb.* = undefined;
    }

    /// Makes `items` (one thing in several formats) the selection, as of
    /// the input event with `serial`; true when it was offered to other
    /// clients. Without a data device, or before any input (serial 0,
    /// which compositors reject), it is kept for pastes within this
    /// window: false. Invalid items leave the selection as it was.
    // ponytail: a selection the compositor rejects for a stale serial
    // sends nothing back; we then keep pasting our own copy.
    pub fn copy(cb: *Clipboard, c: *Connection, items: []const formats.Item, serial: u32) (Error || formats.Error)!bool {
        const owned = try formats.Items.init(cb.gpa, items);
        cb.dropSource(c);
        cb.items = owned;
        if (cb.manager == 0) return false;
        if (serial == 0) {
            log.info("{t}: copied before any input; other apps don't see it", .{cb.kind});
            return false;
        }
        cb.source = try c.newObject(cb.protocol().source);
        try c.request(cb.manager, op.manager_create_source, .{cb.source});
        try offerAll(c, cb.source, &cb.items.?);
        try c.request(cb.device, cb.protocol().device_set_selection, .{ cb.source, serial });
        return true;
    }

    /// Offers every type of `items` on `source` (a selection's or, later,
    /// a drag's: both are wl_data_sources).
    pub fn offerAll(c: *Connection, source: u32, items: *const formats.Items) Error!void {
        var types = items.types();
        while (types.next()) |t| try c.request(source, op.source_offer, .{t});
    }

    /// Starts a drag out from `origin` (our surface) as of the press
    /// with `serial`: a source offering `items` (taken: freed when the
    /// drag ends, also on error) for `actions`, and `icon` (with its
    /// `icon_buffer`, also taken; 0 for none) under the pointer. A drag
    /// out still going is cancelled first. Needs a data device of
    /// version 3 (the caller checks).
    pub fn startDrag(cb: *Clipboard, c: *Connection, items: formats.Items, actions: Event.DragActions, origin: u32, icon: u32, icon_buffer: u32, serial: u32) Error!void {
        cb.endOut(c);
        cb.out = .{ .items = items, .origin = origin, .icon = icon, .icon_buffer = icon_buffer };
        errdefer cb.endOut(c);
        const source = try c.newObject(.wl_data_source);
        try c.request(cb.manager, op.manager_create_source, .{source});
        cb.out.source = source;
        try offerAll(c, source, &cb.out.items.?);
        // The protocol's action bits are copy 1, move 2, ask 4: ours.
        try c.request(source, op.source_set_actions, .{@as(u32, @as(u3, @bitCast(actions)))});
        try c.request(cb.device, op.device_start_drag, .{ source, origin, icon, serial });
    }

    /// Ends our drag out, if one goes: its source destroyed (kept for
    /// late `send`s, as a selection's), its icon too. No event.
    pub fn endOut(cb: *Clipboard, c: *Connection) void {
        if (cb.out.source != 0) cb.bury(c, cb.out.source);
        if (cb.out.icon_buffer != 0) c.request(cb.out.icon_buffer, op.buffer_destroy, .{}) catch {};
        if (cb.out.icon != 0) c.request(cb.out.icon, op.surface_destroy, .{}) catch {};
        if (cb.out.items) |it| it.deinit(cb.gpa);
        cb.out = .{};
    }

    /// The selection's data in the first of `wanted` (best first) it has,
    /// in a new allocation; null when there is none or it has none of
    /// them, and while another client's data is being read (started by
    /// the first call; a `paste` event says when it is in). `now` is the
    /// time in ms.
    pub fn paste(cb: *Clipboard, c: *Connection, gpa: std.mem.Allocator, wanted: []const []const u8, now: i64) Error!?formats.Data {
        if (cb.items) |it| {
            const got = it.pick(wanted) orelse return null;
            return .{ .mime = got.mime, .data = try gpa.dupe(u8, got.data) };
        }
        const offer = cb.find(cb.selection) orelse return null;
        const chosen = offer.pick(wanted) orelse return null;
        const rd = &cb.read;
        if (rd.offer == offer.id) {
            if (std.mem.eql(u8, rd.mime[0..rd.mime_len], chosen.mime))
                return if (rd.done) .{ .mime = wanted[chosen.wanted], .data = try gpa.dupe(u8, rd.bytes.items) } else null;
            // Another type is being read for someone else: wait for its
            // `paste` event and ask again (giving up on it here would
            // have two askers undo each other's reads for ever).
            if (!rd.done) return null;
        }
        cb.endRead(rd);
        var p: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.SystemResources;
        c.request(offer.id, cb.protocol().offer_receive, .{ chosen.mime, Connection.Fd{ .fd = p[1] } }) catch |err| {
            _ = linux.close(p[0]);
            _ = linux.close(p[1]);
            return err;
        };
        _ = linux.close(p[1]); // the source has its own copy: EOF when it closes it
        rd.* = .{ .fd = p[0], .offer = offer.id, .deadline = now + paste_timeout_ms, .mime_len = chosen.mime.len };
        @memcpy(rd.mime[0..chosen.mime.len], chosen.mime);
        return null;
    }

    /// What `pump` waits for: the read in progress and the writes, as
    /// poll entries (fd -1, ignored by poll, where there is none).
    pub fn pollFds(cb: *const Clipboard) [poll_len]linux.pollfd {
        var fds: [poll_len]linux.pollfd = undefined;
        fds[0] = .{ .fd = cb.read.fd, .events = linux.POLL.IN, .revents = 0 };
        fds[1] = .{ .fd = cb.drop.fd, .events = linux.POLL.IN, .revents = 0 };
        for (cb.writes, fds[2..]) |w, *f| f.* = .{ .fd = w.fd, .events = linux.POLL.OUT, .revents = 0 };
        return fds;
    }

    /// Milliseconds until a read or a write in progress is given up on,
    /// if one is.
    pub fn timeout(cb: *const Clipboard, now: i64) ?i64 {
        var due: ?i64 = if (cb.read.fd >= 0) cb.read.deadline else null;
        if (cb.drop.fd >= 0) due = if (due) |d| @min(d, cb.drop.deadline) else cb.drop.deadline;
        for (cb.writes) |w| if (w.fd >= 0) {
            due = if (due) |d| @min(d, w.deadline) else w.deadline;
        };
        return if (due) |d| @max(0, d - now) else null;
    }

    /// Goes on with reads and writes that `fds` (from `pollFds`, polled)
    /// say are ready, and gives up on reads and writes past their
    /// deadlines. A paste read finished queues a `paste` event in
    /// `pastes`, a drop's a `drop` event in `drops` (the window it was
    /// dropped on); true then.
    pub fn pump(cb: *Clipboard, fds: []const linux.pollfd, now: i64, pastes: *Queue, drops: *Queue) bool {
        for (&cb.writes, fds[2..]) |*w, f| {
            if (w.fd >= 0 and f.fd == w.fd and f.revents != 0) cb.writeSome(w, now);
            if (w.fd >= 0 and now >= w.deadline) {
                log.info("{t}: a paster took nothing for {d} ms; giving up on it", .{ cb.kind, cb.write_timeout_ms });
                cb.endWrite(w);
            }
        }
        if (cb.read.fd >= 0 and fds[0].fd == cb.read.fd and fds[0].revents != 0) cb.readSome(&cb.read, now);
        if (cb.read.fd >= 0 and now >= cb.read.deadline) {
            log.warn("{t}: the source sent nothing for {d} ms; pasting what came", .{ cb.kind, paste_timeout_ms });
            finishRead(&cb.read);
        }
        const dropped = cb.pumpDrop(fds[1], now, drops);
        if (!cb.read.done or cb.read.announced) return dropped;
        cb.read.announced = true;
        pastes.push(.paste);
        return true;
    }

    /// Goes on with reading a drop's data; when it is in, the `drop`
    /// event says so, and the offer is finished.
    fn pumpDrop(cb: *Clipboard, fd: linux.pollfd, now: i64, events: *Queue) bool {
        const rd = &cb.drop;
        if (rd.fd >= 0 and fd.fd == rd.fd and fd.revents != 0) cb.readSome(rd, now);
        if (rd.fd >= 0 and now >= rd.deadline) {
            log.warn("drag and drop: the source sent nothing for {d} ms; dropping what came", .{paste_timeout_ms});
            finishRead(rd);
        }
        if (!rd.done or rd.announced) return false;
        rd.announced = true;
        // Kept apart from the read, with the kind it was asked for.
        var complete = rd.complete;
        const data: []u8 = rd.bytes.toOwnedSlice(cb.gpa) catch blk: {
            log.warn("drag and drop: out of memory keeping a drop; dropping nothing", .{});
            complete = false;
            break :blk &[0]u8{};
        };
        if (cb.drops_len == cb.drops.len) cb.removeDrop(0); // ponytail: the oldest goes
        cb.drops[cb.drops_len] = .{ .kind = event.dropKind(cb.drag.accepted orelse ""), .data = data, .to = events };
        cb.drops_len += 1;
        events.push(.{ .drop = cb.drag.at });
        if (cb.drag.offer != 0) {
            // Finished only when all of it came: our own drag may be a
            // move, and a source told it finished deletes its original.
            // Destroyed unfinished, the source hears it cancelled.
            if (complete and cb.device_version >= 3) cb.conn.request(cb.drag.offer, op.offer_finish, .{}) catch {};
            cb.forget(cb.conn, cb.drag.offer);
        }
        cb.drag = .{};
        return true;
    }

    /// Reads what the source has written, until the pipe is empty.
    fn readSome(cb: *Clipboard, rd: *Read, now: i64) void {
        var buf: [16 << 10]u8 = undefined;
        while (rd.bytes.items.len < max_paste) {
            const n = linux.read(rd.fd, &buf, @min(buf.len, max_paste - rd.bytes.items.len));
            switch (linux.errno(n)) {
                .SUCCESS => {
                    if (n == 0) {
                        rd.complete = true;
                        break;
                    }
                    rd.bytes.appendSlice(cb.gpa, buf[0..n]) catch {
                        log.warn("clipboard: out of memory pasting; pasting what came", .{});
                        break;
                    };
                    rd.deadline = now + paste_timeout_ms;
                },
                .INTR => {},
                .AGAIN => return,
                else => |e| {
                    log.warn("clipboard: reading the paste failed ({t}); pasting what came", .{e});
                    break;
                },
            }
        }
        finishRead(rd);
    }

    fn finishRead(rd: *Read) void {
        _ = linux.close(rd.fd);
        rd.fd = -1;
        rd.done = true;
    }

    /// Forgets a read, in progress or done.
    fn endRead(cb: *Clipboard, rd: *Read) void {
        if (rd.fd >= 0) _ = linux.close(rd.fd);
        rd.bytes.deinit(cb.gpa);
        rd.* = .{};
    }

    /// Starts writing `data` (a copy is kept) to `fd` (a paster's),
    /// taking it; null data closes it at once (we have no such type).
    pub fn startWrite(cb: *Clipboard, fd: linux.fd_t, data: ?[]const u8) void {
        const text = data orelse {
            _ = linux.close(fd);
            return;
        };
        const w = for (&cb.writes) |*w| {
            if (w.fd < 0) break w;
        } else {
            log.warn("{t}: {d} pastes in progress; refusing another", .{ cb.kind, max_writes });
            _ = linux.close(fd);
            return;
        };
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
        if (linux.errno(flags) != .SUCCESS or
            linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | nonblock)) != .SUCCESS)
        {
            _ = linux.close(fd);
            return;
        }
        const owned = cb.gpa.dupe(u8, text) catch {
            log.warn("{t}: out of memory for a paste", .{cb.kind});
            _ = linux.close(fd);
            return;
        };
        const now = monotonicMs();
        w.* = .{ .fd = fd, .text = owned, .deadline = now + cb.write_timeout_ms };
        cb.writeSome(w, now);
    }

    /// Writes what the paster's pipe takes; ends the write when all is
    /// written, or the paster went away (EPIPE).
    fn writeSome(cb: *Clipboard, w: *Write, now: i64) void {
        while (w.done < w.text.len) {
            const n = writeNoSignal(w.fd, w.text[w.done..]);
            switch (linux.errno(n)) {
                .SUCCESS => {
                    w.done += n;
                    w.deadline = now + cb.write_timeout_ms;
                },
                .INTR => {},
                .AGAIN => return,
                else => |e| {
                    log.info("{t}: paster stopped reading ({t})", .{ cb.kind, e });
                    break;
                },
            }
        }
        cb.endWrite(w);
    }

    /// `write(2)` to a pipe without SIGPIPE when its reader is gone: the
    /// error comes back as EPIPE whether or not the app ignores the
    /// signal (std.Io.Threaded ignores it only while it lives). SIGPIPE
    /// is blocked for this thread around the write, and one the write
    /// raised is taken before it's unblocked; one already pending is
    /// left alone. Sockets have MSG_NOSIGNAL; pipes don't.
    pub fn writeNoSignal(fd: linux.fd_t, bytes: []const u8) usize {
        var pipe_only = linux.sigemptyset();
        linux.sigaddset(&pipe_only, .PIPE);
        var old: linux.sigset_t = undefined;
        _ = linux.sigprocmask(linux.SIG.BLOCK, &pipe_only, &old);
        defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
        var before: linux.sigset_t = linux.sigemptyset();
        _ = linux.syscall2(.rt_sigpending, @intFromPtr(&before), linux.NSIG / 8);
        const n = linux.write(fd, bytes.ptr, bytes.len);
        if (linux.errno(n) == .PIPE and !linux.sigismember(&before, .PIPE)) {
            const now: linux.timespec = .{ .sec = 0, .nsec = 0 };
            _ = linux.syscall4(.rt_sigtimedwait, @intFromPtr(&pipe_only), 0, @intFromPtr(&now), linux.NSIG / 8);
        }
        return n;
    }

    fn endWrite(cb: *Clipboard, w: *Write) void {
        if (w.fd < 0) return;
        _ = linux.close(w.fd);
        cb.gpa.free(w.text);
        w.* = .{};
    }

    /// Handles an event for one of the data device's objects; false when
    /// `obj` isn't one. Drags come out as events in `events`, their
    /// points in pixels at `scale`; `now` is the time in ms.
    pub fn handle(cb: *Clipboard, c: *Connection, obj: u32, opcode: u16, r: *wire.Reader, events: *Queue, scale: f32, now: i64) Error!bool {
        if (obj == 0) return false;
        cb.conn = c;
        const proto = cb.protocol();
        if (obj == cb.device) {
            if (opcode == op.device_data_offer) {
                try cb.announce(c, try r.uint());
            } else if (opcode == proto.device_selection) {
                const id = try r.uint();
                // Not ours any more, unless it is our source's offer
                // (the compositor announces ours too): keep our text
                // then, else it is someone else's.
                if (cb.selection != 0 and cb.selection != id) cb.forget(c, cb.selection);
                cb.selection = if (cb.find(id) != null) id else 0;
                // Text copied only here (no source: before any input)
                // gives way to a selection someone else made.
                if (cb.source == 0 and cb.selection != 0) cb.dropSource(c);
            } else if (cb.kind == .clipboard) switch (opcode) {
                op.device_enter => {
                    const serial = try r.uint();
                    const surface = try r.uint();
                    const x: f32 = @floatCast((try r.fixed()).toFloat());
                    const y: f32 = @floatCast((try r.fixed()).toFloat());
                    const id = try r.uint();
                    // A drop still being read keeps its drag: a new one
                    // waits (it isn't taken).
                    if (cb.drag.dropped) {
                        if (cb.find(id) != null) cb.forget(c, id);
                        return true;
                    }
                    cb.endDrag(c, events);
                    const o = cb.find(id) orelse return true; // no data, or not announced
                    // While our drag out goes, a drag here is it; over
                    // the surface it started from the app has its data,
                    // over another window's it is read like any other,
                    // unless it is of no type we read: the app's own kind,
                    // whose data the app has too (#795).
                    const ours = cb.out.source != 0;
                    const png = o.pick(&.{formats.png}) != null;
                    const jpeg = o.pick(&.{formats.jpeg}) != null;
                    const readable = o.text != null or o.uris or png or jpeg;
                    const own = ours and (surface == cb.out.origin or !readable);
                    if (!own and !readable) {
                        cb.forget(c, id); // nothing we take
                        return true;
                    }
                    cb.endRead(&cb.drop);
                    cb.drag = .{ .offer = id, .serial = serial, .at = .{ .x = x, .y = y }, .own = own };
                    // Our own may be a move only: either suits a drop here.
                    const actions: u32 = if (ours) op.action_copy | op.action_move else op.action_copy;
                    if (cb.device_version >= 3) try c.request(id, op.offer_set_actions, .{ actions, @as(u32, op.action_copy) });
                    events.push(.{ .drag_enter = .{ .x = x * scale, .y = y * scale, .text = o.text != null, .uris = o.uris, .png = png, .jpeg = jpeg, .own = ours } });
                },
                op.device_motion => {
                    _ = try r.uint(); // time
                    const x: f32 = @floatCast((try r.fixed()).toFloat());
                    const y: f32 = @floatCast((try r.fixed()).toFloat());
                    if (cb.drag.offer == 0 or cb.drag.dropped) return true;
                    cb.drag.at = .{ .x = x, .y = y };
                    events.push(.{ .drag_motion = .{ .x = x * scale, .y = y * scale } });
                },
                op.device_leave => if (!cb.drag.dropped) cb.endDrag(c, events),
                op.device_drop => {
                    if (cb.drag.offer == 0 or cb.drag.dropped) return true;
                    const mime = cb.drag.accepted orelse { // nothing here takes it
                        cb.endDrag(c, events);
                        return true;
                    };
                    if (cb.drag.own) { // the app has its data: nothing to read
                        events.push(.{ .drop = .{ .x = cb.drag.at.x * scale, .y = cb.drag.at.y * scale } });
                        if (cb.device_version >= 3) try c.request(cb.drag.offer, op.offer_finish, .{});
                        cb.forget(c, cb.drag.offer);
                        cb.drag = .{};
                        return true;
                    }
                    var p: [2]linux.fd_t = undefined;
                    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) {
                        log.warn("drag and drop: no pipe for the drop's data; dropping nothing", .{});
                        cb.endDrag(c, events);
                        return true;
                    }
                    c.request(cb.drag.offer, proto.offer_receive, .{ mime, Connection.Fd{ .fd = p[1] } }) catch |err| {
                        _ = linux.close(p[0]);
                        _ = linux.close(p[1]);
                        return err;
                    };
                    _ = linux.close(p[1]);
                    cb.drag.dropped = true;
                    cb.drag.at = .{ .x = cb.drag.at.x * scale, .y = cb.drag.at.y * scale };
                    cb.drop = .{ .fd = p[0], .offer = cb.drag.offer, .deadline = now + paste_timeout_ms };
                },
                else => {},
            };
            return true;
        }
        for (&cb.dead) |*d| {
            if (d.source == 0) continue;
            if (obj == d.source) {
                if (opcode == proto.source_send) if (c.takeFd()) |fd| {
                    _ = linux.close(fd);
                };
                return true;
            }
            if (obj == d.sync) {
                if (opcode == op.callback_done) d.* = .{}; // the compositor saw the destroy
                return true;
            }
        }
        if (obj == cb.out.source) {
            switch (opcode) {
                ops.get(.clipboard).source_send => {
                    const mime = (try r.string()) orelse "";
                    const fd = c.takeFd() orelse return true;
                    cb.startWrite(fd, if (cb.out.items) |it| it.find(mime) else null);
                },
                op.source_action => cb.out.action = try r.uint(),
                op.source_dnd_finished => {
                    events.push(.{ .drag_end = if (cb.out.action == op.action_move) .move else .copy });
                    cb.endOut(c);
                },
                ops.get(.clipboard).source_cancelled => {
                    events.push(.{ .drag_end = .cancelled });
                    cb.endOut(c);
                },
                else => {}, // target, dnd_drop_performed
            }
            return true;
        }
        if (obj == cb.source) {
            if (opcode == proto.source_send) {
                const mime = (try r.string()) orelse "";
                // ponytail: fds aren't tied to their message; a send
                // without one (malformed) takes the next event's.
                const fd = c.takeFd() orelse return true;
                cb.startWrite(fd, if (cb.items) |it| it.find(mime) else null);
            } else if (opcode == proto.source_cancelled) cb.dropSource(c);
            return true;
        }
        if (cb.find(obj)) |o| {
            if (opcode == op.offer_offer) {
                o.add((try r.string()) orelse return true);
            }
            return true;
        }
        return false;
    }

    /// Says whether a drop of the drag in progress would be taken, and
    /// as what: `text/uri-list`, `text/plain` (the offer's best text
    /// type), `image/png` or `image/jpeg`; null for no. Sends `accept` only when it changes.
    pub fn acceptDrag(cb: *Clipboard, c: *Connection, kind: ?[]const u8) Error!void {
        if (cb.drag.offer == 0 or cb.drag.dropped) return;
        const o = cb.find(cb.drag.offer) orelse return;
        const mime: ?[]const u8 = if (kind) |k|
            (if (cb.drag.own) cb.ownType() else if (std.mem.eql(u8, k, uri_list) and o.uris) uri_list else if (std.mem.eql(u8, k, "text/plain") and o.text != null) text_types[o.text.?] else imageType(o, k))
        else
            null;
        const same = if (mime) |m| (if (cb.drag.accepted) |a| std.mem.eql(u8, a, m) else false) else cb.drag.accepted == null;
        if (same) return;
        cb.drag.accepted = mime;
        try c.request(cb.drag.offer, op.offer_accept, .{ cb.drag.serial, mime });
    }

    /// `formats.png` or `formats.jpeg` when `kind` is it and the offer
    /// has it (any case: asked for as named here).
    // ponytail: an offer naming it in other case is asked for it in
    // lower case; GTK and Qt name it so.
    fn imageType(o: *const Offer, kind: []const u8) ?[]const u8 {
        for ([_][]const u8{ formats.png, formats.jpeg }) |m| if (std.mem.eql(u8, kind, m) and o.pick(&.{m}) != null) return m;
        return null;
    }

    /// The first type our drag out offers (it lives as long as the
    /// drag): what a drop of it here is accepted as.
    fn ownType(cb: *const Clipboard) ?[]const u8 {
        const it = if (cb.out.items) |*i| i else return null;
        var types = it.types();
        return types.next();
    }

    /// The oldest drop on the window whose events are `to` (the queue
    /// `pump` was given for drops) the app hasn't taken.
    pub fn dropData(cb: *const Clipboard, to: *const Queue) ?event.Dropped {
        const i = cb.dropFor(to) orelse return null;
        return .{ .kind = cb.drops[i].kind, .data = cb.drops[i].data };
    }

    /// Forgets the oldest drop on the window whose events are `to`: the
    /// app has it.
    pub fn takeDrop(cb: *Clipboard, to: *const Queue) void {
        cb.removeDrop(cb.dropFor(to) orelse return);
    }

    fn dropFor(cb: *const Clipboard, to: *const Queue) ?usize {
        for (cb.drops[0..cb.drops_len], 0..) |d, i| if (d.to == to) return i;
        return null;
    }

    fn removeDrop(cb: *Clipboard, i: usize) void {
        cb.gpa.free(cb.drops[i].data);
        std.mem.copyForwards(Done, cb.drops[i .. cb.drops_len - 1], cb.drops[i + 1 .. cb.drops_len]);
        cb.drops_len -= 1;
    }

    /// A drop read in full: its kind (`event.dropKind`), data and the
    /// events of the window it landed on.
    const Done = struct { kind: []const u8, data: []u8, to: *const Queue };

    /// Ends the drag in progress, unless dropped: its offer destroyed,
    /// a `drag_leave` event.
    fn endDrag(cb: *Clipboard, c: *Connection, events: *Queue) void {
        if (cb.drag.offer == 0 or cb.drag.dropped) return;
        cb.forget(c, cb.drag.offer);
        cb.drag = .{};
        events.push(.drag_leave);
    }

    fn announce(cb: *Clipboard, c: *Connection, id: u32) Error!void {
        if (id < server_ids) return; // not an id the server may create
        // Full: the oldest that isn't the selection goes.
        if (cb.offers_len == max_offers) {
            for (cb.offers[0..cb.offers_len]) |o| if (o.id != cb.selection and o.id != cb.drag.offer) {
                cb.forget(c, o.id);
                break;
            };
        }
        if (cb.offers_len == max_offers) return; // can't happen: the selection and a drag are two
        c.objects.put(id, cb.protocol().offer);
        cb.offers[cb.offers_len] = .{ .id = id };
        cb.offers_len += 1;
    }

    fn find(cb: *Clipboard, id: u32) ?*Offer {
        if (id == 0) return null;
        for (cb.offers[0..cb.offers_len]) |*o| if (o.id == id) return o;
        return null;
    }

    /// Destroys offer `id` and forgets it.
    fn forget(cb: *Clipboard, c: *Connection, id: u32) void {
        for (cb.offers[0..cb.offers_len], 0..) |o, i| if (o.id == id) {
            c.request(id, cb.protocol().offer_destroy, .{}) catch {};
            if (cb.read.offer == id) cb.endRead(&cb.read);
            if (cb.drag.offer == id and !cb.drag.dropped) cb.drag = .{};
            cb.offers[i] = cb.offers[cb.offers_len - 1];
            cb.offers_len -= 1;
            if (cb.selection == id) cb.selection = 0;
            return;
        };
    }

    fn dropSource(cb: *Clipboard, c: *Connection) void {
        if (cb.source != 0) cb.bury(c, cb.source);
        cb.source = 0;
        if (cb.items) |it| it.deinit(cb.gpa);
        cb.items = null;
    }

    /// Destroys `source`, kept as dead until the compositor has seen it.
    fn bury(cb: *Clipboard, c: *Connection, source: u32) void {
        c.request(source, op.source_destroy, .{}) catch {};
        // The sync's callback says the compositor has seen the destroy.
        const sync = c.newObject(.wl_callback) catch 0;
        if (sync != 0) c.request(1, op.display_sync, .{sync}) catch {};
        if (cb.dead[cb.dead_next].source != 0) log.debug("clipboard: forgetting a destroyed source early", .{});
        cb.dead[cb.dead_next] = .{ .source = source, .sync = sync };
        cb.dead_next = (cb.dead_next + 1) % cb.dead.len;
    }
};

/// The monotonic clock, in ms (as the window's).
fn monotonicMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}
