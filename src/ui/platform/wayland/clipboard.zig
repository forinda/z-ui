// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Copy and paste of text through the Wayland data device
//! (https://wayland.freedesktop.org/docs/html/apa.html, wl_data_device_manager,
//! wl_data_device, wl_data_source, wl_data_offer).
//!
//! Copying makes a `wl_data_source` that offers text in three MIME types
//! and sets it as the seat's selection. When someone pastes, the
//! compositor sends `send(mime, fd)`: we write the text into the fd (a
//! pipe to the paster), never blocking: what the pipe won't take yet is
//! written when it can (`pump`, from the window's wait), so a paster that
//! is slow to read stalls nothing. Another client copying cancels our
//! source. A source we destroy is kept until a `wl_display.sync` sent
//! after the destroy comes back: `send`s the compositor sent before it
//! saw the destroy still carry fds, which must be taken and closed.
//!
//! Pasting: the compositor announces every offer (`data_offer`, then one
//! `offer(mime)` per type), then says which is the selection
//! (`selection`). To read it we pass the write end of a pipe in
//! `receive(mime, fd)` and read the other end as the source writes it,
//! in the background; when it closes its end, a `paste` event says the
//! text is there, and pasting again takes it. The text is kept until the
//! selection changes. When the selection is our own source, the text
//! comes straight from memory.
//!
//! Everything from the compositor is untrusted: unknown ids, missing fds
//! and odd MIME types are ignored, and pasted text is cut at `max_paste`.
// ponytail: drag and drop isn't taken: offers announced for a drag are
// destroyed on enter. Each paste in progress holds its own copy of the
// text (at most `max_writes` at once; more are refused, and a paster that
// takes nothing for `write_timeout_ms` is given up on).

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("Connection.zig");
const wire = @import("wire.zig");
const Queue = @import("../event.zig").Queue;

const log = std.log.scoped(.wayland);

pub const version = 3;

const op = struct {
    const manager_create_data_source = 0;
    const manager_get_data_device = 1;
    const display_sync = 0;
    const callback_done = 0; // event
    const source_offer = 0;
    const source_destroy = 1;
    const source_send = 1; // event
    const source_cancelled = 2; // event
    const device_set_selection = 1;
    const device_release = 2; // since v2
    const device_data_offer = 0; // event
    const device_enter = 1; // event
    const device_selection = 5; // event
    const offer_receive = 1;
    const offer_destroy = 2;
    const offer_offer = 0; // event
};

/// MIME types for text, most wanted first.
const text_types = [_][]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain" };

/// Longest text a paste reads.
pub const max_paste = 64 << 20;
/// How long a paste waits for the source to write, in ms, each time:
/// then what came is pasted.
const paste_timeout_ms = 2000;
/// Most pastes of our text in progress at once.
pub const max_writes = 4;

pub const Error = Connection.Error || wire.Reader.Error || error{ OutOfMemory, SystemResources };

/// An offer announced by the compositor, and the best text type it has.
const Offer = struct { id: u32, text: ?u8 = null };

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
    bytes: std.ArrayList(u8) = .empty,
    /// When the source is given up on, unless it writes more (ms).
    deadline: i64 = 0,
    done: bool = false,
    /// Whether the `paste` event for it was queued.
    announced: bool = false,
};

/// A source we destroyed, and the sync that says the compositor has seen
/// the destroy.
const Dead = struct { source: u32 = 0, sync: u32 = 0 };

pub const Clipboard = struct {
    gpa: std.mem.Allocator,
    manager: u32 = 0,
    device: u32 = 0,
    device_version: u32 = 0,
    /// Our selection, while it is one: the source and its text.
    source: u32 = 0,
    text: ?[]u8 = null,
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
    /// How long a paster may take nothing before its write is given up
    /// on (ms): one that never reads would hold its slot for good.
    write_timeout_ms: i64 = 10_000,

    const max_offers = 8;
    /// Lowest id a server-created object (an offer) can have.
    const server_ids = 0xff00_0000;

    pub fn init(gpa: std.mem.Allocator) Clipboard {
        return .{ .gpa = gpa };
    }

    /// Gets the seat's data device from the bound manager.
    pub fn start(cb: *Clipboard, c: *Connection, manager: u32, manager_version: u32, seat: u32) Error!void {
        cb.manager = manager;
        cb.device_version = manager_version;
        cb.device = try c.newObject(.wl_data_device);
        try c.request(manager, op.manager_get_data_device, .{ cb.device, seat });
    }

    /// Destroys what is left (best effort: the compositor may be gone).
    pub fn deinit(cb: *Clipboard, c: *Connection) void {
        cb.dropSource(c);
        for (&cb.writes) |*w| cb.endWrite(w);
        cb.endRead();
        for (cb.offers[0..cb.offers_len]) |o| c.request(o.id, op.offer_destroy, .{}) catch {};
        if (cb.device != 0 and cb.device_version >= 2) c.request(cb.device, op.device_release, .{}) catch {};
        cb.* = undefined;
    }

    /// Makes `text` the selection, as of the input event with `serial`;
    /// true when it was offered to other clients. Without a data device,
    /// or before any input (serial 0, which compositors reject), it is
    /// kept for pastes within this window: false.
    // ponytail: a selection the compositor rejects for a stale serial
    // sends nothing back; we then keep pasting our own text.
    pub fn copy(cb: *Clipboard, c: *Connection, text: []const u8, serial: u32) Error!bool {
        const owned = try cb.gpa.dupe(u8, text);
        cb.dropSource(c);
        cb.text = owned;
        if (cb.manager == 0) return false;
        if (serial == 0) {
            log.info("clipboard: copied before any input; other apps don't see it", .{});
            return false;
        }
        cb.source = try c.newObject(.wl_data_source);
        try c.request(cb.manager, op.manager_create_data_source, .{cb.source});
        for (text_types) |t| try c.request(cb.source, op.source_offer, .{t});
        try c.request(cb.device, op.device_set_selection, .{ cb.source, serial });
        return true;
    }

    /// The selection's text, in a new allocation; null when there is none
    /// or it has no text, and while another client's text is being read
    /// (started by the first call; a `paste` event says when it is in).
    /// `now` is the time in ms.
    pub fn paste(cb: *Clipboard, c: *Connection, gpa: std.mem.Allocator, now: i64) Error!?[]u8 {
        if (cb.text) |t| return try gpa.dupe(u8, t);
        const offer = cb.find(cb.selection) orelse return null;
        const t = offer.text orelse return null;
        if (cb.read.offer == offer.id) return if (cb.read.done) try gpa.dupe(u8, cb.read.bytes.items) else null;
        cb.endRead();
        var p: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.SystemResources;
        c.request(offer.id, op.offer_receive, .{ text_types[t], Connection.Fd{ .fd = p[1] } }) catch |err| {
            _ = linux.close(p[0]);
            _ = linux.close(p[1]);
            return err;
        };
        _ = linux.close(p[1]); // the source has its own copy: EOF when it closes it
        cb.read = .{ .fd = p[0], .offer = offer.id, .deadline = now + paste_timeout_ms };
        return null;
    }

    /// What `pump` waits for: the read in progress and the writes, as
    /// poll entries (fd -1, ignored by poll, where there is none).
    pub fn pollFds(cb: *const Clipboard) [1 + max_writes]linux.pollfd {
        var fds: [1 + max_writes]linux.pollfd = undefined;
        fds[0] = .{ .fd = cb.read.fd, .events = linux.POLL.IN, .revents = 0 };
        for (cb.writes, fds[1..]) |w, *f| f.* = .{ .fd = w.fd, .events = linux.POLL.OUT, .revents = 0 };
        return fds;
    }

    /// Milliseconds until a read or a write in progress is given up on,
    /// if one is.
    pub fn timeout(cb: *const Clipboard, now: i64) ?i64 {
        var due: ?i64 = if (cb.read.fd >= 0) cb.read.deadline else null;
        for (cb.writes) |w| if (w.fd >= 0) {
            due = if (due) |d| @min(d, w.deadline) else w.deadline;
        };
        return if (due) |d| @max(0, d - now) else null;
    }

    /// Goes on with reads and writes that `fds` (from `pollFds`, polled)
    /// say are ready, and gives up on reads and writes past their
    /// deadlines. A read finished queues a `paste` event; true then.
    pub fn pump(cb: *Clipboard, fds: []const linux.pollfd, now: i64, events: *Queue) bool {
        for (&cb.writes, fds[1..]) |*w, f| {
            if (w.fd >= 0 and f.fd == w.fd and f.revents != 0) cb.writeSome(w, now);
            if (w.fd >= 0 and now >= w.deadline) {
                log.info("clipboard: a paster took nothing for {d} ms; giving up on it", .{cb.write_timeout_ms});
                cb.endWrite(w);
            }
        }
        if (cb.read.fd >= 0 and fds[0].fd == cb.read.fd and fds[0].revents != 0) cb.readSome(now);
        if (cb.read.fd >= 0 and now >= cb.read.deadline) {
            log.warn("clipboard: the source sent nothing for {d} ms; pasting what came", .{paste_timeout_ms});
            cb.finishRead();
        }
        if (!cb.read.done or cb.read.announced) return false;
        cb.read.announced = true;
        events.push(.paste);
        return true;
    }

    /// Reads what the source has written, until the pipe is empty.
    fn readSome(cb: *Clipboard, now: i64) void {
        var buf: [16 << 10]u8 = undefined;
        while (cb.read.bytes.items.len < max_paste) {
            const n = linux.read(cb.read.fd, &buf, @min(buf.len, max_paste - cb.read.bytes.items.len));
            switch (linux.errno(n)) {
                .SUCCESS => {
                    if (n == 0) break;
                    cb.read.bytes.appendSlice(cb.gpa, buf[0..n]) catch {
                        log.warn("clipboard: out of memory pasting; pasting what came", .{});
                        break;
                    };
                    cb.read.deadline = now + paste_timeout_ms;
                },
                .INTR => {},
                .AGAIN => return,
                else => |e| {
                    log.warn("clipboard: reading the paste failed ({t}); pasting what came", .{e});
                    break;
                },
            }
        }
        cb.finishRead();
    }

    fn finishRead(cb: *Clipboard) void {
        _ = linux.close(cb.read.fd);
        cb.read.fd = -1;
        cb.read.done = true;
    }

    /// Forgets the read, in progress or done.
    fn endRead(cb: *Clipboard) void {
        if (cb.read.fd >= 0) _ = linux.close(cb.read.fd);
        cb.read.bytes.deinit(cb.gpa);
        cb.read = .{};
    }

    /// Starts writing our text to `fd` (a paster's), taking it.
    fn startWrite(cb: *Clipboard, fd: linux.fd_t) void {
        const text = cb.text orelse {
            _ = linux.close(fd);
            return;
        };
        const w = for (&cb.writes) |*w| {
            if (w.fd < 0) break w;
        } else {
            log.warn("clipboard: {d} pastes in progress; refusing another", .{max_writes});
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
            log.warn("clipboard: out of memory for a paste", .{});
            _ = linux.close(fd);
            return;
        };
        const now = monotonicMs();
        w.* = .{ .fd = fd, .text = owned, .deadline = now + cb.write_timeout_ms };
        cb.writeSome(w, now);
    }

    /// Writes what the paster's pipe takes; ends the write when all is
    /// written, or the paster went away (EPIPE).
    // ponytail: relies on SIGPIPE being ignored, as std.Io.Threaded does;
    // an app that keeps it dies when a paster closes early.
    fn writeSome(cb: *Clipboard, w: *Write, now: i64) void {
        while (w.done < w.text.len) {
            const n = linux.write(w.fd, w.text[w.done..].ptr, w.text.len - w.done);
            switch (linux.errno(n)) {
                .SUCCESS => {
                    w.done += n;
                    w.deadline = now + cb.write_timeout_ms;
                },
                .INTR => {},
                .AGAIN => return,
                else => |e| {
                    log.info("clipboard: paster stopped reading ({t})", .{e});
                    break;
                },
            }
        }
        cb.endWrite(w);
    }

    fn endWrite(cb: *Clipboard, w: *Write) void {
        if (w.fd < 0) return;
        _ = linux.close(w.fd);
        cb.gpa.free(w.text);
        w.* = .{};
    }

    /// Handles an event for one of the clipboard's objects; false when
    /// `obj` isn't one.
    pub fn handle(cb: *Clipboard, c: *Connection, obj: u32, opcode: u16, r: *wire.Reader) Error!bool {
        if (obj == 0) return false;
        if (obj == cb.device) {
            switch (opcode) {
                op.device_data_offer => try cb.announce(c, try r.uint()),
                op.device_enter => { // a drag: not taken
                    _ = try r.uint(); // serial
                    _ = try r.uint(); // surface
                    _ = try r.int(); // x
                    _ = try r.int(); // y
                    const id = try r.uint();
                    if (cb.find(id) != null) cb.forget(c, id);
                },
                op.device_selection => {
                    const id = try r.uint();
                    // Not ours any more, unless it is our source's offer
                    // (the compositor announces ours too): keep our text
                    // then, else it is someone else's.
                    if (cb.selection != 0 and cb.selection != id) cb.forget(c, cb.selection);
                    cb.selection = if (cb.find(id) != null) id else 0;
                    // Text copied only here (no source: before any input)
                    // gives way to a selection someone else made.
                    if (cb.source == 0 and cb.selection != 0) cb.dropSource(c);
                },
                else => {},
            }
            return true;
        }
        for (&cb.dead) |*d| {
            if (d.source == 0) continue;
            if (obj == d.source) {
                if (opcode == op.source_send) if (c.takeFd()) |fd| {
                    _ = linux.close(fd);
                };
                return true;
            }
            if (obj == d.sync) {
                if (opcode == op.callback_done) d.* = .{}; // the compositor saw the destroy
                return true;
            }
        }
        if (obj == cb.source) {
            switch (opcode) {
                op.source_send => {
                    _ = try r.string(); // mime: all ours are the same text
                    // ponytail: fds aren't tied to their message; a send
                    // without one (malformed) takes the next event's.
                    const fd = c.takeFd() orelse return true;
                    cb.startWrite(fd);
                },
                op.source_cancelled => cb.dropSource(c),
                else => {},
            }
            return true;
        }
        if (cb.find(obj)) |o| {
            if (opcode == op.offer_offer) {
                const mime = (try r.string()) orelse return true;
                for (text_types, 0..) |t, i| if (std.mem.eql(u8, mime, t)) {
                    if (o.text == null or i < o.text.?) o.text = @intCast(i);
                };
            }
            return true;
        }
        return false;
    }

    fn announce(cb: *Clipboard, c: *Connection, id: u32) Error!void {
        if (id < server_ids) return; // not an id the server may create
        // Full: the oldest that isn't the selection goes.
        if (cb.offers_len == max_offers) {
            for (cb.offers[0..cb.offers_len]) |o| if (o.id != cb.selection) {
                cb.forget(c, o.id);
                break;
            };
        }
        if (cb.offers_len == max_offers) return; // can't happen: one at most is the selection
        c.objects.put(id, .wl_data_offer);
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
            c.request(id, op.offer_destroy, .{}) catch {};
            if (cb.read.offer == id) cb.endRead();
            cb.offers[i] = cb.offers[cb.offers_len - 1];
            cb.offers_len -= 1;
            if (cb.selection == id) cb.selection = 0;
            return;
        };
    }

    fn dropSource(cb: *Clipboard, c: *Connection) void {
        if (cb.source != 0) {
            c.request(cb.source, op.source_destroy, .{}) catch {};
            // The sync's callback says the compositor has seen the destroy.
            const sync = c.newObject(.wl_callback) catch 0;
            if (sync != 0) c.request(1, op.display_sync, .{sync}) catch {};
            if (cb.dead[cb.dead_next].source != 0) log.debug("clipboard: forgetting a destroyed source early", .{});
            cb.dead[cb.dead_next] = .{ .source = cb.source, .sync = sync };
            cb.dead_next = (cb.dead_next + 1) % cb.dead.len;
        }
        cb.source = 0;
        if (cb.text) |t| cb.gpa.free(t);
        cb.text = null;
    }
};

/// The monotonic clock, in ms (as the window's).
fn monotonicMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}
