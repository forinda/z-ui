// SPDX-License-Identifier: MIT

//! Putting a frame's pixels in an X window: through shared memory with
//! MIT-SHM 1.2 when the server has it
//! (https://www.x.org/releases/X11R7.7/doc/xextproto/shm.html:
//! ShmAttachFd hands it a memfd, ShmPutImage copies a rectangle of it
//! and, asked, sends ShmCompletion once it's read), else with core
//! PutImage (X protocol § PutImage, ZPixmap) in strips, each the rows
//! that fit the server's maximum-request-length, a row too long split
//! in pieces. Only the damaged areas are sent either way.
//!
//! The frame's memory is a memfd mapped here whether or not the server
//! shares it; MIT-SHM failing later (BadAccess on the attach, as for a
//! server on another machine or in another container) leaves the same
//! memory to be sent in strips. Over TCP (#928) MIT-SHM isn't asked at
//! all (`Window.open`): its fd can't cross the network.
//!
//! Linux only.

const std = @import("std");
const linux = std.os.linux;
const wire = @import("wire.zig");
const Connection = @import("Connection.zig");
const log = std.log.scoped(.x11);

/// An area of the frame, in pixels.
pub const Area = struct { x: i32, y: i32, width: i32, height: i32 };

/// PutImage's and ShmPutImage's image format: ZPixmap.
const z_pixmap = 2;
/// ShmPutImage's minor opcode.
pub const shm_put_image = 3;
/// ShmAttachFd's.
pub const shm_attach_fd = 6;

/// The frame's memory: a memfd mapped here, shared with the server
/// through MIT-SHM when it has it.
pub const Memory = struct {
    fd: linux.fd_t = -1,
    mem: []align(std.heap.page_size_min) u8 = &.{},

    /// Room for `bytes`, in a new memfd. `SystemResources` when the
    /// system refuses one.
    pub fn make(bytes: usize) error{ OutOfMemory, SystemResources }!Memory {
        const fd: linux.fd_t = @intCast(try sys(linux.memfd_create("zui-x11", linux.MFD.CLOEXEC)));
        errdefer _ = linux.close(fd);
        _ = try sys(linux.ftruncate(fd, @intCast(bytes)));
        const addr = try sys(linux.mmap(null, bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0));
        return .{ .fd = fd, .mem = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(addr))[0..bytes] };
    }

    pub fn free(m: *Memory) void {
        if (m.mem.len > 0) _ = linux.munmap(m.mem.ptr, m.mem.len);
        if (m.fd >= 0) _ = linux.close(m.fd);
        m.* = .{};
    }
};

fn sys(rc: usize) error{ OutOfMemory, SystemResources }!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .NOMEM => error.OutOfMemory,
        else => error.SystemResources,
    };
}

/// MIT-SHM as the server has it, and the segment shared with it.
pub const Shm = struct {
    major: u8,
    first_event: u8,
    /// The segment's XID, made at the first attach and kept.
    seg: u32 = 0,
    attached: bool = false,
    /// The server refused it: strips from now on.
    broken: bool = false,
    /// ShmPutImages whose completion hasn't come: the memory may still
    /// be read.
    pending: u32 = 0,
    /// When the first of them was sent (`Connection.now`).
    since: i64 = 0,

    /// How long a ShmCompletion may take: past it the next frame goes
    /// whole into new memory (`retire`), as the server may still read
    /// the old.
    pub const completion_ms = 500;

    /// MIT-SHM 1.2 or later (ShmAttachFd), its version asked at startup
    /// of `ext` (`Connection.queryExtensions`' answer); null (and an info
    /// log) without it, when its version is answered with an error, or for
    /// event numbers no extension has.
    // ponytail: no SysV segments (ShmAttach) for servers before 1.2 (2013):
    // they get strips.
    pub fn query(c: *Connection, ext: ?Connection.Extension, deadline: i64) Connection.Error!?Shm {
        var buf: [32]u8 = undefined;
        const e = ext orelse {
            log.info("the X server has no MIT-SHM: frames go in PutImage strips", .{});
            return null;
        };
        // Extensions' events come after the core's (2..63) and below the
        // synthetic bit.
        if (e.first_event < 64 or e.first_event > 127) {
            log.info("the X server's MIT-SHM numbers aren't an extension's ({d}, {d}): frames go in PutImage strips", .{ e.major, e.first_event });
            return null;
        }
        const s: Shm = .{ .major = e.major, .first_event = e.first_event };
        var v = wire.Writer.begin(&buf, s.major, 0); // ShmQueryVersion
        const version = try answer(c, try c.send(try v.finish(c.setup.maximum_request_length), &.{}), deadline) orelse return null;
        const major = std.mem.readInt(u16, version[8..10], .little);
        const minor = std.mem.readInt(u16, version[10..12], .little);
        if (major < 1 or (major == 1 and minor < 2)) {
            log.info("the X server's MIT-SHM is {d}.{d}, before ShmAttachFd (1.2): frames go in PutImage strips", .{ major, minor });
            return null;
        }
        return s;
    }

    /// The reply to `seq`, null (logged) when an error answers it.
    fn answer(c: *Connection, seq: u64, deadline: i64) Connection.Error!?[]const u8 {
        return c.awaitReply(seq, deadline) catch |e| switch (e) {
            error.RequestFailed => {
                log.info("the X server answered MIT-SHM's question with error {d}: frames go in PutImage strips", .{c.last_error});
                return null;
            },
            else => |x| return x,
        };
    }

    /// Whether frames go through shared memory.
    pub fn usable(s: *const ?Shm) bool {
        return if (s.*) |x| !x.broken else false;
    }

    /// Shares `m` with the server as the segment (the last one detached
    /// first). Its answer comes later: an error says it's broken.
    pub fn attach(s: *Shm, c: *Connection, m: *const Memory) Connection.Error!void {
        if (s.seg == 0) s.seg = try c.newId();
        try s.detach(c);
        var buf: [16]u8 = undefined;
        var w = wire.Writer.begin(&buf, s.major, shm_attach_fd);
        w.card32(s.seg);
        w.card8(1); // read-only: the server only reads it
        w.skip(3);
        _ = try c.send(try w.finish(c.setup.maximum_request_length), &.{m.fd});
        s.attached = true;
    }

    /// Lets the server's mapping go.
    pub fn detach(s: *Shm, c: *Connection) Connection.Error!void {
        if (!s.attached) return;
        s.attached = false;
        var buf: [8]u8 = undefined;
        var w = wire.Writer.begin(&buf, s.major, 2); // ShmDetach
        w.card32(s.seg);
        _ = try c.send(try w.finish(c.setup.maximum_request_length), &.{});
    }

    /// Copies `a` of the shared frame (`width` × `height` pixels) into
    /// `drawable`, asking for a completion.
    pub fn put(s: *Shm, c: *Connection, drawable: u32, gc: u32, depth: u8, width: i32, height: i32, a: Area) Connection.Error!void {
        var buf: [40]u8 = undefined;
        var w = wire.Writer.begin(&buf, s.major, shm_put_image);
        w.card32(drawable);
        w.card32(gc);
        w.card16(@intCast(width));
        w.card16(@intCast(height));
        w.card16(@intCast(a.x));
        w.card16(@intCast(a.y));
        w.card16(@intCast(a.width));
        w.card16(@intCast(a.height));
        w.int16(@intCast(a.x));
        w.int16(@intCast(a.y));
        w.card8(depth);
        w.card8(z_pixmap);
        w.card8(1); // send-event: ShmCompletion
        w.skip(1);
        w.card32(s.seg);
        w.card32(0); // offset
        _ = try c.send(try w.finish(c.setup.maximum_request_length), &.{});
        if (s.pending == 0) s.since = Connection.now();
        s.pending += 1;
    }

    /// Lets the segment go with its completions owed: the next `attach`
    /// makes another, so a late completion of this one is nothing
    /// (`event`: another segment's).
    pub fn retire(s: *Shm, c: *Connection) Connection.Error!void {
        try s.detach(c);
        s.seg = 0;
        s.pending = 0;
    }

    /// Whether a completion is owed and its time not up.
    pub fn waiting(s: *const Shm, at: i64) bool {
        return s.pending > 0 and at < s.since + completion_ms;
    }

    /// Takes an event if it's our segment's ShmCompletion.
    pub fn event(s: *Shm, ev: []const u8) bool {
        if (ev[0] != s.first_event) return false; // a synthetic one isn't the server's
        if (std.mem.readInt(u32, ev[12..16], .little) != s.seg) return true; // another segment's: ours to drop
        s.pending -|= 1;
        return true;
    }

    /// Takes an error if it's MIT-SHM's: shared memory is broken from
    /// now on (an attach refused, a segment the server doesn't know); a
    /// put that failed has no completion coming.
    pub fn failed(s: *Shm, err: []const u8) bool {
        if (err[10] != s.major) return false;
        if (!s.broken) log.info("the X server refused shared memory (error {d}): frames go in PutImage strips", .{err[1]});
        s.broken = true;
        if (std.mem.readInt(u16, err[8..10], .little) == shm_put_image) s.pending -|= 1;
        return true;
    }
};

/// The bytes a PutImage's header takes.
const put_header = 24;

// ponytail: requests within the core maximum-request-length (256 KiB),
// no BIG-REQUESTS.
/// Sends `a` of the frame (`pixels`, rows `stride` apart) to `drawable`
/// in PutImage requests, each at most `c.maxRequest()` bytes: whole rows
/// that fit, or pieces of a row too long for one. `scratch` holds a
/// request (`c.maxRequest()` bytes). False when the out buffer had no
/// room left for all of it (`Connection.fits`): what's left isn't sent.
pub fn putStrips(c: *Connection, scratch: []u8, drawable: u32, gc: u32, depth: u8, pixels: []const u32, stride: usize, a: Area) Connection.Error!bool {
    if (a.width <= 0 or a.height <= 0) return true;
    const room = (@min(scratch.len, c.maxRequest()) - put_header) / 4; // pixels a request holds
    const width: usize = @intCast(a.width);
    var y: usize = @intCast(a.y);
    const end: usize = y + @as(usize, @intCast(a.height));
    while (y < end) {
        if (width <= room) {
            const rows = @min(room / width, end - y);
            if (!c.fits(put_header + rows * width * 4)) return false;
            try putOne(c, scratch, drawable, gc, depth, pixels, stride, @intCast(a.x), y, width, rows);
            y += rows;
        } else {
            var x: usize = @intCast(a.x);
            const row_end = x + width;
            if (!c.fits(put_header * (width / room + 1) + width * 4)) return false;
            while (x < row_end) : (x += room) try putOne(c, scratch, drawable, gc, depth, pixels, stride, x, y, @min(room, row_end - x), 1);
            y += 1;
        }
    }
    return true;
}

fn putOne(c: *Connection, scratch: []u8, drawable: u32, gc: u32, depth: u8, pixels: []const u32, stride: usize, x: usize, y: usize, w: usize, h: usize) Connection.Error!void {
    var wr = wire.Writer.begin(scratch, 72, z_pixmap); // PutImage
    wr.card32(drawable);
    wr.card32(gc);
    wr.card16(@intCast(w));
    wr.card16(@intCast(h));
    wr.int16(@intCast(x));
    wr.int16(@intCast(y));
    wr.card8(0); // left-pad
    wr.card8(depth);
    wr.skip(2);
    // Rows as they are in memory: the setup said images are in our byte
    // order, 32 bits a pixel.
    for (0..h) |r| wr.bytes(std.mem.sliceAsBytes(pixels[(y + r) * stride + x ..][0..w]));
    _ = try c.send(try wr.finish(c.setup.maximum_request_length), &.{});
}
