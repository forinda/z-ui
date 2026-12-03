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
//! pipe to the paster). Another client copying cancels our source.
//!
//! Pasting: the compositor announces every offer (`data_offer`, then one
//! `offer(mime)` per type), then says which is the selection
//! (`selection`). To read it we pass the write end of a pipe in
//! `receive(mime, fd)` and read the other end until the source closes it.
//! When the selection is our own source, the text comes straight from
//! memory (writing into a pipe we're reading ourselves would deadlock).
//!
//! Everything from the compositor is untrusted: unknown ids, missing fds
//! and odd MIME types are ignored, and pasted text is cut at `max_paste`.
// ponytail: drag and drop isn't taken: offers announced for a drag are
// destroyed on enter. Writing to a paster blocks until it reads; a stuck
// paster stalls us (write from the event loop when the fd is writable).

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("Connection.zig");
const wire = @import("wire.zig");

const log = std.log.scoped(.wayland);

pub const version = 3;

const op = struct {
    const manager_create_data_source = 0;
    const manager_get_data_device = 1;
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
/// How long a paste waits for the source to write, in ms, each time.
const paste_timeout_ms = 2000;

pub const Error = Connection.Error || wire.Reader.Error || error{ OutOfMemory, SystemResources };

/// An offer announced by the compositor, and the best text type it has.
const Offer = struct { id: u32, text: ?u8 = null };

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
    /// Sources we destroyed: a `send` the compositor sent before it saw
    /// the destroy still carries an fd, which must be taken and closed
    /// (else the next fd-carrying event gets it). Client ids are never
    /// reused, so the last few are enough.
    dead: [4]u32 = @splat(0),
    dead_next: usize = 0,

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
    /// or it has no text.
    pub fn paste(cb: *Clipboard, c: *Connection, gpa: std.mem.Allocator) Error!?[]u8 {
        if (cb.text) |t| return try gpa.dupe(u8, t);
        const offer = cb.find(cb.selection) orelse return null;
        const t = offer.text orelse return null;
        var p: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return error.SystemResources;
        defer _ = linux.close(p[0]);
        c.request(offer.id, op.offer_receive, .{ text_types[t], Connection.Fd{ .fd = p[1] } }) catch |err| {
            _ = linux.close(p[1]);
            return err;
        };
        _ = linux.close(p[1]); // the source has its own copy: EOF when it closes it
        return try readAll(gpa, p[0]);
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
        if (std.mem.indexOfScalar(u32, &cb.dead, obj) != null) {
            if (opcode == op.source_send) if (c.takeFd()) |fd| {
                _ = linux.close(fd);
            };
            return true;
        }
        if (obj == cb.source) {
            switch (opcode) {
                op.source_send => {
                    _ = try r.string(); // mime: all ours are the same text
                    // ponytail: fds aren't tied to their message; a send
                    // without one (malformed) takes the next event's.
                    const fd = c.takeFd() orelse return true;
                    defer _ = linux.close(fd);
                    if (cb.text) |t| writeAll(fd, t);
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
            cb.offers[i] = cb.offers[cb.offers_len - 1];
            cb.offers_len -= 1;
            if (cb.selection == id) cb.selection = 0;
            return;
        };
    }

    fn dropSource(cb: *Clipboard, c: *Connection) void {
        if (cb.source != 0) {
            c.request(cb.source, op.source_destroy, .{}) catch {};
            cb.dead[cb.dead_next] = cb.source;
            cb.dead_next = (cb.dead_next + 1) % cb.dead.len;
        }
        cb.source = 0;
        if (cb.text) |t| cb.gpa.free(t);
        cb.text = null;
    }
};

/// Writes all of `bytes` to `fd`, giving up on an error (the paster went
/// away: EPIPE).
// ponytail: relies on SIGPIPE being ignored, as std.Io.Threaded does;
// an app that keeps it dies when a paster closes early.
fn writeAll(fd: linux.fd_t, bytes: []const u8) void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = linux.write(fd, bytes[done..].ptr, bytes.len - done);
        switch (linux.errno(n)) {
            .SUCCESS => done += n,
            .INTR => {},
            else => |e| {
                log.info("clipboard: paster stopped reading ({t})", .{e});
                return;
            },
        }
    }
}

/// Reads `fd` to its end (at most `max_paste` bytes, waiting at most
/// `paste_timeout_ms` for each part).
fn readAll(gpa: std.mem.Allocator, fd: linux.fd_t) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [16 << 10]u8 = undefined;
    while (out.items.len < max_paste) {
        var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.poll(&pfd, 1, paste_timeout_ms);
        if (linux.errno(ready) == .INTR) continue;
        if (linux.errno(ready) != .SUCCESS) return error.SystemResources;
        if (ready == 0) {
            log.warn("clipboard: the source sent nothing for {d} ms; pasting what came", .{paste_timeout_ms});
            break;
        }
        const n = linux.read(fd, &buf, @min(buf.len, max_paste - out.items.len));
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) break else try out.appendSlice(gpa, buf[0..n]),
            .INTR => {},
            else => return error.SystemResources,
        }
    }
    return out.toOwnedSlice(gpa);
}
