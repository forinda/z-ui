//! `zui.net.h2` (#806): an HTTP/2 client connection, RFC 9113, without
//! I/O: bytes from the server go in (`feed`), events come out (`next`),
//! bytes for the server are queued (`output`, `consume`). Frames framed
//! and checked, SETTINGS, PING and their acknowledgements, streams opened
//! with HEADERS (and CONTINUATION past the server's frame size), DATA
//! under both flow-control windows, WINDOW_UPDATE as the app consumes,
//! RST_STREAM, GOAWAY; headers through `hpack`.
//!
//! The server is untrusted: a frame past our frame size, a header block
//! past `Options.max_header_block` or spread over more than
//! `max_continuations` CONTINUATION frames (a CONTINUATION flood), another
//! frame inside a header block, a window past 2^31 − 1, a push (we never
//! enable it), settings out of range, more control frames unanswered than
//! `max_pending_acks`: each a connection error, GOAWAY queued with its
//! code and `feed` returns `error.Protocol`.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc9113

const Conn = @This();
const std = @import("std");
const hpack = @import("hpack.zig");

// ponytail: not wired into `Net` yet: std's TLS client can't negotiate
// ALPN `h2` (RFC 7301), and prior knowledge over cleartext (h2c) is for
// servers that ask for it. One connection per origin, multiplexed, comes
// with that. No priorities (RFC 9218), no server push, no extended
// CONNECT; the encoder's table stays empty (`hpack`).

/// The client connection preface (§3.4).
pub const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

pub const FrameType = enum(u8) {
    data = 0,
    headers = 1,
    priority = 2,
    rst_stream = 3,
    settings = 4,
    push_promise = 5,
    ping = 6,
    goaway = 7,
    window_update = 8,
    continuation = 9,
    _,
};

/// Error codes (§7).
pub const Code = enum(u32) {
    no_error = 0,
    protocol_error = 1,
    internal_error = 2,
    flow_control_error = 3,
    settings_timeout = 4,
    stream_closed = 5,
    frame_size_error = 6,
    refused_stream = 7,
    cancel = 8,
    compression_error = 9,
    connect_error = 10,
    enhance_your_calm = 11,
    inadequate_security = 12,
    http_1_1_required = 13,
    _,
};

const flag_end_stream = 0x1;
const flag_ack = 0x1;
const flag_end_headers = 0x4;
const flag_padded = 0x8;
const flag_priority = 0x20;

/// The largest window (§6.9.1).
pub const max_window = (1 << 31) - 1;
/// The frame size every peer takes (§4.2).
pub const default_frame_size = 16384;

/// What a connection holds the server to.
pub const Options = struct {
    /// SETTINGS_HEADER_TABLE_SIZE we send: the server's encoder's table.
    header_table: u32 = 4096,
    /// A header block's bytes, all its frames joined; past it the
    /// connection ends (ENHANCE_YOUR_CALM).
    max_header_block: usize = 64 * 1024,
    /// SETTINGS_MAX_HEADER_LIST_SIZE: decoded headers (`hpack.Limits`).
    max_header_list: u32 = 64 * 1024,
    /// SETTINGS_INITIAL_WINDOW_SIZE we send: how much of a stream's body
    /// the server may send before we `consume` it.
    window: u31 = 1 << 20,
    /// Most streams open at once from our side.
    max_streams: u32 = 100,
};

/// CONTINUATION frames one header block may take (empty ones count).
pub const max_continuations = 64;
/// Frames we answer (SETTINGS, PING, a stream's reset) while nothing of
/// the output is written before calling it a flood (ENHANCE_YOUR_CALM).
pub const max_pending_acks = 32;
/// Bytes queued for the server before `feed` refuses to answer more.
pub const max_output = 1 << 20;
/// Header bytes one `feed` may decode, every block together (HPACK's
/// indexed entries make a small block decode large).
pub const max_decoded_per_feed = 1 << 20;
/// Informational (1xx) responses one stream may have.
pub const max_informational = 8;

/// What the server said, for the app.
pub const Event = union(enum) {
    /// A stream's response headers (or trailers once data came); in the
    /// connection's event arena until the next `feed`.
    headers: struct { stream: u31, headers: []const hpack.Header, end_stream: bool },
    /// Body bytes: hand them on, then `consume` them to let more come.
    data: struct { stream: u31, bytes: []const u8, end_stream: bool },
    /// The server ended a stream.
    reset: struct { stream: u31, code: Code },
    /// The server is closing the connection: streams past `last_stream`
    /// weren't seen and may be sent again elsewhere.
    goaway: struct { last_stream: u31, code: Code },
};

/// A connection error: GOAWAY with `code` queued, nothing more read.
pub const Error = error{ OutOfMemory, Protocol };

const Stream = struct {
    id: u31,
    /// What we may still send (the server's window for it).
    send_window: i64,
    /// What the server may still send.
    recv_window: i64,
    /// Received but not consumed yet.
    unconsumed: u64 = 0,
    local_closed: bool = false,
    remote_closed: bool = false,
    got_headers: bool = false,
    informational: u8 = 0,
};

gpa: std.mem.Allocator,
opts: Options,
/// Bytes for the server, in order.
out: std.ArrayList(u8) = .empty,
/// Bytes from the server not yet a whole frame.
in: std.ArrayList(u8) = .empty,
/// Events since the last `feed`, their slices in `arena`.
events: std.ArrayList(Event) = .empty,
event_at: usize = 0,
arena: std.heap.ArenaAllocator,
decoder: hpack.Decoder,
streams: std.AutoArrayHashMapUnmanaged(u31, Stream) = .empty,
next_id: u31 = 1,
/// The server's settings.
peer_frame_size: u32 = default_frame_size,
peer_initial_window: i64 = 65535,
peer_max_streams: u32 = std.math.maxInt(u32),
/// Connection-level windows.
send_window: i64 = 65535,
recv_window: i64 = 65535,
recv_unconsumed: u64 = 0,
/// A header block being read: its stream, flags, bytes and frames.
block: ?struct { stream: u31, end_stream: bool, frames: u32 } = null,
block_bytes: std.ArrayList(u8) = .empty,
/// Our SETTINGS not yet acknowledged, and answers we owe.
settings_unacked: u32 = 1,
pending_acks: u32 = 0,
/// Where each answer still unwritten ends in `out`, oldest first.
ack_ends: [max_pending_acks]usize = undefined,
/// Header bytes the current `feed` decoded.
decoded: usize = 0,
/// Set by a connection error or the server's GOAWAY.
failed: ?Code = null,
goaway_seen: bool = false,

/// A connection, its preface and SETTINGS queued (§3.4): send `output`
/// first.
pub fn init(gpa: std.mem.Allocator, opts: Options) error{OutOfMemory}!Conn {
    var c: Conn = .{ .gpa = gpa, .opts = opts, .arena = .init(gpa), .decoder = .init(gpa, opts.header_table, .{ .list_bytes = opts.max_header_list }) };
    errdefer c.deinit();
    try c.out.appendSlice(gpa, preface);
    var p: [6 * 5]u8 = undefined;
    var n: usize = 0;
    for ([_][2]u32{
        .{ 0x1, opts.header_table },
        .{ 0x2, 0 }, // ENABLE_PUSH off
        .{ 0x3, opts.max_streams },
        .{ 0x4, opts.window },
        .{ 0x6, opts.max_header_list },
    }) |kv| {
        std.mem.writeInt(u16, p[n..][0..2], @intCast(kv[0]), .big);
        std.mem.writeInt(u32, p[n + 2 ..][0..4], kv[1], .big);
        n += 6;
    }
    try c.frame(.settings, 0, 0, p[0..n]);
    // The connection's own window opened to ours too.
    if (opts.window > 65535) try c.windowUpdate(0, @intCast(@min(opts.window - 65535, max_window)));
    c.recv_window = @max(65535, opts.window);
    return c;
}

pub fn deinit(c: *Conn) void {
    c.out.deinit(c.gpa);
    c.in.deinit(c.gpa);
    c.events.deinit(c.gpa);
    c.arena.deinit();
    c.decoder.deinit();
    c.streams.deinit(c.gpa);
    c.block_bytes.deinit(c.gpa);
    c.* = undefined;
}

/// Bytes to write to the server; tell `sent` how many went.
pub fn output(c: *const Conn) []const u8 {
    return c.out.items;
}

/// `n` bytes of `output` were written.
pub fn sent(c: *Conn, n: usize) void {
    c.out.replaceRangeAssumeCapacity(0, n, &.{});
    // Answers wholly written are done; the rest move up.
    var k: u32 = 0;
    for (c.ack_ends[0..c.pending_acks]) |end| if (end > n) {
        c.ack_ends[k] = end - n;
        k += 1;
    };
    c.pending_acks = k;
}

/// Opens a stream with request `headers` (pseudo-headers first,
/// lowercase names: the caller's to see to); `end_stream` when there's no
/// body. Its id, or `error.Protocol` when the connection is over or the
/// server's stream limit is reached.
pub fn request(c: *Conn, headers: []const hpack.Header, end_stream: bool) Error!u31 {
    if (c.failed != null or c.goaway_seen) return error.Protocol;
    if (c.openStreams() >= @min(c.peer_max_streams, c.opts.max_streams)) return error.Protocol;
    if (c.next_id > std.math.maxInt(u31) - 2) return error.Protocol;
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(c.gpa);
    try hpack.Encoder.encode(c.gpa, &block, headers);
    try c.streams.ensureUnusedCapacity(c.gpa, 1);
    const id = c.next_id;
    // HEADERS then CONTINUATIONs, each within the server's frame size.
    const size = c.peer_frame_size;
    const mark = c.out.items.len;
    errdefer c.out.shrinkRetainingCapacity(mark);
    var rest = block.items;
    var first = true;
    while (true) {
        const piece = rest[0..@min(rest.len, size)];
        rest = rest[piece.len..];
        var flags: u8 = if (rest.len == 0) flag_end_headers else 0;
        if (first and end_stream) flags |= flag_end_stream;
        try c.frame(if (first) .headers else .continuation, flags, id, piece);
        first = false;
        if (rest.len == 0) break;
    }
    c.streams.putAssumeCapacity(id, .{ .id = id, .send_window = c.peer_initial_window, .recv_window = c.opts.window, .local_closed = end_stream });
    c.next_id += 2;
    return id;
}

/// Sends as much of `bytes` on `stream` as both windows and the frame
/// size allow; `end_stream` with the last of it. How many bytes went: send
/// the rest once a window opens (after a `feed`).
pub fn send(c: *Conn, stream: u31, bytes: []const u8, end_stream: bool) Error!usize {
    if (c.failed != null) return error.Protocol;
    const s = c.streams.getPtr(stream) orelse return error.Protocol;
    if (s.local_closed) return error.Protocol;
    var done: usize = 0;
    while (true) {
        const room: usize = @intCast(@max(0, @min(c.send_window, s.send_window)));
        const n = @min(bytes.len - done, room, c.peer_frame_size);
        const last = done + n == bytes.len;
        if (n == 0 and !(last and end_stream)) break;
        // Out of memory with part of the body queued: the connection's
        // end (the caller can't know how much went).
        c.frame(.data, if (last and end_stream) flag_end_stream else 0, stream, bytes[done..][0..n]) catch |e| return c.failWith(e);
        c.send_window -= @intCast(n);
        s.send_window -= @intCast(n);
        done += n;
        if (last) {
            if (end_stream) s.local_closed = true;
            break;
        }
    }
    c.reap(stream);
    return done;
}

/// Ends a stream from our side (RST_STREAM CANCEL).
pub fn cancel(c: *Conn, stream: u31) error{OutOfMemory}!void {
    if (c.streams.fetchSwapRemove(stream) == null) return;
    var p: [4]u8 = undefined;
    std.mem.writeInt(u32, &p, @backingInt(Code.cancel), .big);
    try c.frame(.rst_stream, 0, stream, &p);
}

/// The app took `n` bytes of `stream`'s body: the windows open again
/// (WINDOW_UPDATE once half of a window is consumed).
pub fn consume(c: *Conn, stream: u31, n: usize) error{OutOfMemory}!void {
    c.recv_unconsumed += n;
    if (c.recv_unconsumed > 0 and c.recv_unconsumed >= @max(65535, c.opts.window) / 2) {
        try c.windowUpdate(0, @intCast(c.recv_unconsumed));
        c.recv_window += @intCast(c.recv_unconsumed);
        c.recv_unconsumed = 0;
    }
    const s = c.streams.getPtr(stream) orelse return;
    s.unconsumed += n;
    if (!s.remote_closed and s.unconsumed > 0 and s.unconsumed >= c.opts.window / 2) {
        try c.windowUpdate(stream, @intCast(s.unconsumed));
        s.recv_window += @intCast(s.unconsumed);
        s.unconsumed = 0;
    }
}

/// The next event the last `feed` read; null when none is left.
pub fn next(c: *Conn) ?Event {
    if (c.event_at >= c.events.items.len) return null;
    defer c.event_at += 1;
    return c.events.items[c.event_at];
}

/// Takes bytes from the server: whole frames are read, the rest kept for
/// the next call. The events of the last call go (their slices too).
/// A connection error queues GOAWAY and returns `error.Protocol`
/// (`failed` its code); nothing is read after it.
pub fn feed(c: *Conn, bytes: []const u8) Error!void {
    if (c.failed != null) return error.Protocol;
    c.events.clearRetainingCapacity();
    c.event_at = 0;
    c.decoded = 0;
    _ = c.arena.reset(.{ .retain_with_limit = 64 * 1024 });
    c.in.appendSlice(c.gpa, bytes) catch |e| return c.failWith(e);
    var pos: usize = 0;
    defer c.in.replaceRangeAssumeCapacity(0, pos, &.{});
    while (c.in.items.len - pos >= 9) {
        const h = c.in.items[pos..][0..9];
        const len = std.mem.readInt(u24, h[0..3], .big);
        // Our SETTINGS_MAX_FRAME_SIZE is the default (§4.2).
        if (len > default_frame_size) return c.fail(.frame_size_error);
        if (c.in.items.len - pos < 9 + len) break;
        const kind: FrameType = @fromBackingInt(@intCast(h[3]));
        const flags = h[4];
        const id: u31 = @truncate(std.mem.readInt(u32, h[5..9], .big));
        const payload = c.in.items[pos + 9 ..][0..len];
        pos += 9 + len;
        // Any error is the connection's end: a frame half taken (out of
        // memory midway) leaves its state unknown.
        c.onFrame(kind, flags, id, payload) catch |e| return c.failWith(e);
    }
}

fn onFrame(c: *Conn, kind: FrameType, flags: u8, id: u31, payload: []const u8) Error!void {
    // Inside a header block only its CONTINUATIONs (§6.10).
    if (c.block) |b| if (kind != .continuation or id != b.stream) return c.fail(.protocol_error);
    switch (kind) {
        .settings => {
            if (id != 0) return c.fail(.protocol_error);
            if (flags & flag_ack != 0) {
                if (payload.len != 0) return c.fail(.frame_size_error);
                if (c.settings_unacked == 0) return c.fail(.protocol_error);
                c.settings_unacked -= 1;
                return;
            }
            if (payload.len % 6 != 0) return c.fail(.frame_size_error);
            var i: usize = 0;
            while (i < payload.len) : (i += 6) {
                const key = std.mem.readInt(u16, payload[i..][0..2], .big);
                const v = std.mem.readInt(u32, payload[i + 2 ..][0..4], .big);
                switch (key) {
                    0x2 => if (v > 1) return c.fail(.protocol_error),
                    0x3 => c.peer_max_streams = v,
                    0x4 => {
                        if (v > max_window) return c.fail(.flow_control_error);
                        const delta = @as(i64, v) - c.peer_initial_window;
                        for (c.streams.values()) |*s| {
                            s.send_window += delta;
                            if (s.send_window > max_window) return c.fail(.flow_control_error);
                        }
                        c.peer_initial_window = v;
                    },
                    0x5 => {
                        if (v < default_frame_size or v > (1 << 24) - 1) return c.fail(.protocol_error);
                        c.peer_frame_size = v;
                    },
                    else => {}, // header table (our encoder keeps none), list size, unknown
                }
            }
            try c.ack();
            try c.frame(.settings, flag_ack, 0, &.{});
            c.acked();
        },
        .ping => {
            if (id != 0) return c.fail(.protocol_error);
            if (payload.len != 8) return c.fail(.frame_size_error);
            if (flags & flag_ack != 0) return;
            try c.ack();
            try c.frame(.ping, flag_ack, 0, payload);
            c.acked();
        },
        .goaway => {
            if (id != 0) return c.fail(.protocol_error);
            if (payload.len < 8) return c.fail(.frame_size_error);
            c.goaway_seen = true;
            const last: u31 = @truncate(std.mem.readInt(u32, payload[0..4], .big));
            try c.events.append(c.gpa, .{ .goaway = .{ .last_stream = last, .code = @fromBackingInt(@intCast(std.mem.readInt(u32, payload[4..8], .big))) } });
        },
        .window_update => {
            if (payload.len != 4) return c.fail(.frame_size_error);
            const inc = std.mem.readInt(u32, payload[0..4], .big) & max_window;
            if (id == 0) {
                if (inc == 0) return c.fail(.protocol_error);
                c.send_window += inc;
                if (c.send_window > max_window) return c.fail(.flow_control_error);
            } else if (c.streams.getPtr(id)) |s| {
                // A stream error in the spec (§6.9); a reset of it here.
                if (inc == 0) return c.resetStream(id, .protocol_error);
                s.send_window += inc;
                if (s.send_window > max_window) return c.resetStream(id, .flow_control_error);
            } else if (id >= c.next_id) return c.fail(.protocol_error);
        },
        .rst_stream => {
            if (id == 0) return c.fail(.protocol_error);
            if (payload.len != 4) return c.fail(.frame_size_error);
            if (id >= c.next_id) return c.fail(.protocol_error); // idle
            if (c.streams.fetchSwapRemove(id) != null)
                try c.events.append(c.gpa, .{ .reset = .{ .stream = id, .code = @fromBackingInt(@intCast(std.mem.readInt(u32, payload[0..4], .big))) } });
        },
        .push_promise => return c.fail(.protocol_error), // push was never enabled
        .priority => {
            if (id == 0) return c.fail(.protocol_error);
            if (payload.len != 5) return c.fail(.frame_size_error);
        },
        .headers => {
            if (id == 0 or id % 2 == 0) return c.fail(.protocol_error);
            if (id >= c.next_id) return c.fail(.protocol_error);
            var body = try unpad(c, flags, payload);
            if (flags & flag_priority != 0) {
                if (body.len < 5) return c.fail(.frame_size_error);
                body = body[5..];
            }
            c.block = .{ .stream = id, .end_stream = flags & flag_end_stream != 0, .frames = 0 };
            c.block_bytes.clearRetainingCapacity();
            try c.blockAdd(body);
            if (flags & flag_end_headers != 0) try c.blockEnd();
        },
        .continuation => {
            const b = &(c.block orelse return c.fail(.protocol_error));
            b.frames += 1;
            if (b.frames > max_continuations) return c.fail(.enhance_your_calm);
            try c.blockAdd(payload);
            if (flags & flag_end_headers != 0) try c.blockEnd();
        },
        .data => {
            if (id == 0) return c.fail(.protocol_error);
            // Flow control counts the whole payload, padding too (§6.9.1).
            c.recv_window -= @intCast(payload.len);
            if (c.recv_window < 0) return c.fail(.flow_control_error);
            const body = try unpad(c, flags, payload);
            const s = c.streams.getPtr(id) orelse {
                if (id >= c.next_id) return c.fail(.protocol_error);
                // Closed: its bytes still count, and are given back at once.
                try c.consume(0, payload.len);
                return c.resetStream(id, .stream_closed);
            };
            // Discarded by a stream error: its connection credit given back.
            if (s.remote_closed or !s.got_headers) {
                try c.consume(0, payload.len);
                return c.resetStream(id, .protocol_error);
            }
            s.recv_window -= @intCast(payload.len);
            if (s.recv_window < 0) {
                try c.consume(0, payload.len);
                return c.resetStream(id, .flow_control_error);
            }
            // Padding is consumed at once; the body when the app says.
            if (payload.len > body.len) try c.consume(id, payload.len - body.len);
            const end = flags & flag_end_stream != 0;
            if (end) s.remote_closed = true;
            try c.events.append(c.gpa, .{ .data = .{ .stream = id, .bytes = try c.arena.allocator().dupe(u8, body), .end_stream = end } });
            c.reap(id);
        },
        _ => {}, // unknown frame types are ignored (§5.5)
    }
}

/// A header block's bytes, held to `max_header_block`.
fn blockAdd(c: *Conn, bytes: []const u8) Error!void {
    if (c.block_bytes.items.len + bytes.len > c.opts.max_header_block) return c.fail(.enhance_your_calm);
    try c.block_bytes.appendSlice(c.gpa, bytes);
}

fn blockEnd(c: *Conn) Error!void {
    const b = c.block.?;
    c.block = null;
    // Decoded even for a stream we've let go: the table must stay in step.
    const headers = c.decoder.decode(c.arena.allocator(), c.block_bytes.items) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return c.fail(.compression_error),
        error.TooLarge => return c.fail(.enhance_your_calm),
    };
    for (headers) |h| c.decoded += hpack.entrySize(h.name, h.value);
    if (c.decoded > max_decoded_per_feed) return c.fail(.enhance_your_calm);
    const s = c.streams.getPtr(b.stream) orelse return;
    if (s.remote_closed) return c.resetStream(b.stream, .stream_closed);
    // An informational (1xx) response is followed by the real one; a
    // block after it is trailers, which end the stream (§8.1).
    const informational = s.got_headers == false and headers.len > 0 and std.mem.eql(u8, headers[0].name, ":status") and headers[0].value.len == 3 and headers[0].value[0] == '1';
    if (informational) {
        // A 1xx is never the last word (§8.1).
        if (b.end_stream) return c.resetStream(b.stream, .protocol_error);
        s.informational += 1;
        if (s.informational > max_informational) return c.resetStream(b.stream, .protocol_error);
    } else if (s.got_headers and !b.end_stream) return c.resetStream(b.stream, .protocol_error);
    if (!informational) s.got_headers = true;
    if (b.end_stream) s.remote_closed = true;
    try c.events.append(c.gpa, .{ .headers = .{ .stream = b.stream, .headers = headers, .end_stream = b.end_stream } });
    c.reap(b.stream);
}

/// A frame's payload less its padding (§6.1).
fn unpad(c: *Conn, flags: u8, payload: []const u8) Error![]const u8 {
    if (flags & flag_padded == 0) return payload;
    if (payload.len < 1 or payload[0] >= payload.len) {
        c.fail(.protocol_error) catch {};
        return error.Protocol;
    }
    return payload[1 .. payload.len - payload[0]];
}

/// A stream both sides closed goes.
fn reap(c: *Conn, id: u31) void {
    const s = c.streams.get(id) orelse return;
    if (s.local_closed and s.remote_closed) _ = c.streams.swapRemove(id);
}

fn openStreams(c: *const Conn) u32 {
    var n: u32 = 0;
    for (c.streams.values()) |s| if (!s.local_closed or !s.remote_closed) {
        n += 1;
    };
    return n;
}

/// Before a frame we answer with: past `max_pending_acks` answers not yet
/// written, a flood. `acked` after it's queued.
fn ack(c: *Conn) Error!void {
    if (c.out.items.len > max_output) return c.fail(.enhance_your_calm);
    // Answers pile up only while the output isn't written (`sent`).
    if (c.pending_acks >= max_pending_acks) return c.fail(.enhance_your_calm);
}

/// The answer just queued: it ends where the output does.
fn acked(c: *Conn) void {
    c.ack_ends[c.pending_acks] = c.out.items.len;
    c.pending_acks += 1;
}

/// A stream error: RST_STREAM sent, the stream gone, an event for the app.
fn resetStream(c: *Conn, id: u31, code: Code) Error!void {
    // An answer of ours: frames that draw resets count as a flood would.
    try c.ack();
    var p: [4]u8 = undefined;
    std.mem.writeInt(u32, &p, @backingInt(code), .big);
    try c.frame(.rst_stream, 0, id, &p);
    c.acked();
    if (c.streams.fetchSwapRemove(id) != null)
        try c.events.append(c.gpa, .{ .reset = .{ .stream = id, .code = code } });
}

/// An error from reading a frame: out of memory ends the connection too.
fn failWith(c: *Conn, e: Error) Error {
    if (c.failed == null) c.fail(.internal_error) catch {};
    return e;
}

/// A connection error (§5.4.1): GOAWAY queued, the connection over.
fn fail(c: *Conn, code: Code) Error!void {
    c.failed = code;
    var p: [8]u8 = undefined;
    const last: u32 = 0; // we accept no streams from the server
    std.mem.writeInt(u32, p[0..4], last, .big);
    std.mem.writeInt(u32, p[4..8], @backingInt(code), .big);
    c.frame(.goaway, 0, 0, &p) catch {};
    return error.Protocol;
}

fn windowUpdate(c: *Conn, id: u31, n: u31) error{OutOfMemory}!void {
    var p: [4]u8 = undefined;
    std.mem.writeInt(u32, &p, n, .big);
    try c.frame(.window_update, 0, id, &p);
}

fn frame(c: *Conn, kind: FrameType, flags: u8, id: u31, payload: []const u8) error{OutOfMemory}!void {
    try c.out.ensureUnusedCapacity(c.gpa, 9 + payload.len);
    var h: [9]u8 = undefined;
    std.mem.writeInt(u24, h[0..3], @intCast(payload.len), .big);
    h[3] = @backingInt(kind);
    h[4] = flags;
    std.mem.writeInt(u32, h[5..9], id, .big);
    c.out.appendSliceAssumeCapacity(&h);
    c.out.appendSliceAssumeCapacity(payload);
}

const testing = std.testing;

/// Test-only: a server's frames, written by hand.
const Server = struct {
    buf: std.ArrayList(u8) = .empty,
    /// What `take` gave, kept to the end of the test.
    taken: std.heap.ArenaAllocator = .init(testing.allocator),

    fn deinit(s: *Server) void {
        s.buf.deinit(testing.allocator);
        s.taken.deinit();
    }

    fn frame(s: *Server, kind: FrameType, flags: u8, id: u31, payload: []const u8) !void {
        var h: [9]u8 = undefined;
        std.mem.writeInt(u24, h[0..3], @intCast(payload.len), .big);
        h[3] = @backingInt(kind);
        h[4] = flags;
        std.mem.writeInt(u32, h[5..9], id, .big);
        try s.buf.appendSlice(testing.allocator, &h);
        try s.buf.appendSlice(testing.allocator, payload);
    }

    fn headers(s: *Server, id: u31, hs: []const hpack.Header, flags: u8) !void {
        var block: std.ArrayList(u8) = .empty;
        defer block.deinit(testing.allocator);
        try hpack.Encoder.encode(testing.allocator, &block, hs);
        try s.frame(.headers, flags | flag_end_headers, id, block.items);
    }

    fn take(s: *Server) []const u8 {
        defer s.buf.clearRetainingCapacity();
        return s.taken.allocator().dupe(u8, s.buf.items) catch @panic("out of memory");
    }
};

/// The frames in `bytes` (after the preface when it starts with it).
fn framesOf(bytes: []const u8, out: []struct { FrameType, u8, u31, []const u8 }) usize {
    var b = bytes;
    if (std.mem.startsWith(u8, b, preface)) b = b[preface.len..];
    var n: usize = 0;
    while (b.len >= 9 and n < out.len) : (n += 1) {
        const len = std.mem.readInt(u24, b[0..3], .big);
        out[n] = .{ @fromBackingInt(@intCast(b[3])), b[4], @truncate(std.mem.readInt(u32, b[5..9], .big)), b[9..][0..len] };
        b = b[9 + len ..];
    }
    return n;
}

const get = [_]hpack.Header{
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":authority", .value = "example.com" },
    .{ .name = ":path", .value = "/" },
};

test "#806: the preface and SETTINGS first; the server's SETTINGS and PING answered" {
    var c: Conn = try .init(testing.allocator, .{});
    defer c.deinit();
    try testing.expect(std.mem.startsWith(u8, c.output(), preface));
    var fs: [8]struct { FrameType, u8, u31, []const u8 } = undefined;
    const n = framesOf(c.output(), &fs);
    try testing.expectEqual(2, n);
    try testing.expectEqual(FrameType.settings, fs[0][0]);
    try testing.expectEqual(30, fs[0][3].len);
    try testing.expectEqual(FrameType.window_update, fs[1][0]);
    c.sent(c.output().len);
    var s: Server = .{};
    defer s.deinit();
    try s.frame(.settings, 0, 0, &.{ 0, 5, 0, 0, 0x80, 0 }); // MAX_FRAME_SIZE 32768
    try s.frame(.settings, flag_ack, 0, &.{});
    try s.frame(.ping, 0, 0, "12345678");
    try s.frame(.ping, flag_ack, 0, "abcdefgh"); // an answer: nothing back
    try s.frame(@fromBackingInt(@intCast(0xfa)), 0, 0, "unknown"); // ignored
    try c.feed(s.take());
    try testing.expectEqual(32768, c.peer_frame_size);
    try testing.expectEqual(0, c.settings_unacked);
    const m = framesOf(c.output(), &fs);
    try testing.expectEqual(2, m);
    try testing.expect(fs[0][0] == .settings and fs[0][1] == flag_ack);
    try testing.expect(fs[1][0] == .ping and fs[1][1] == flag_ack);
    try testing.expectEqualStrings("12345678", fs[1][3]);
}

test "#806: a request answered: headers, data in pieces, end of stream; the stream gone after" {
    var c: Conn = try .init(testing.allocator, .{});
    defer c.deinit();
    c.sent(c.output().len);
    const id = try c.request(&get, true);
    try testing.expectEqual(1, id);
    var fs: [8]struct { FrameType, u8, u31, []const u8 } = undefined;
    try testing.expectEqual(1, framesOf(c.output(), &fs));
    try testing.expect(fs[0][0] == .headers and fs[0][1] == flag_end_headers | flag_end_stream);
    c.sent(c.output().len);
    var s: Server = .{};
    defer s.deinit();
    try s.headers(1, &.{.{ .name = ":status", .value = "103" }}, 0);
    try s.headers(1, &.{ .{ .name = ":status", .value = "200" }, .{ .name = "content-type", .value = "text/plain" } }, 0);
    try s.frame(.data, flag_padded, 1, "\x03helXXX");
    try s.frame(.data, flag_end_stream, 1, "lo");
    const bytes = s.take();
    // In pieces, cut inside frames; each piece's events read before the next.
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    var statuses: [2][]const u8 = undefined;
    var n_status: usize = 0;
    var at: usize = 0;
    while (at < bytes.len) {
        const end = @min(bytes.len, at + 7);
        try c.feed(bytes[at..end]);
        at = end;
        while (c.next()) |e| switch (e) {
            .headers => |h| {
                statuses[n_status] = try s.taken.allocator().dupe(u8, h.headers[0].value);
                n_status += 1;
            },
            .data => |d| try got.appendSlice(testing.allocator, d.bytes),
            else => return error.TestUnexpectedResult,
        };
    }
    try testing.expectEqual(2, n_status);
    try testing.expectEqualStrings("103", statuses[0]);
    try testing.expectEqualStrings("200", statuses[1]);
    try testing.expectEqualStrings("hello", got.items);
    try testing.expectEqual(0, c.streams.count());
}

test "#806: CONTINUATION: our header block split at the server's frame size; theirs joined" {
    var c: Conn = try .init(testing.allocator, .{});
    defer c.deinit();
    c.sent(c.output().len);
    var big: [40000]u8 = @splat('v');
    var hs = get ++ [_]hpack.Header{.{ .name = "x-big", .value = &big }};
    _ = &hs;
    _ = try c.request(&hs, true);
    var fs: [8]struct { FrameType, u8, u31, []const u8 } = undefined;
    const n = framesOf(c.output(), &fs);
    try testing.expectEqual(3, n);
    try testing.expect(fs[0][0] == .headers and fs[0][1] & flag_end_headers == 0);
    try testing.expect(fs[1][0] == .continuation and fs[2][0] == .continuation and fs[2][1] & flag_end_headers != 0);
    try testing.expectEqual(default_frame_size, fs[0][3].len);
    c.sent(c.output().len);
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(testing.allocator);
    try hpack.Encoder.encode(testing.allocator, &block, &.{ .{ .name = ":status", .value = "200" }, .{ .name = "x-a", .value = "b" } });
    var s: Server = .{};
    defer s.deinit();
    try s.frame(.headers, 0, 1, block.items[0..2]);
    try s.frame(.continuation, 0, 1, block.items[2..3]);
    try s.frame(.continuation, flag_end_headers | 0, 1, block.items[3..]);
    try c.feed(s.take());
    try testing.expectEqualStrings("b", c.next().?.headers.headers[1].value);
}

test "#806: flow control: DATA held to the server's windows, sent again as WINDOW_UPDATE opens them; ours opened as consumed" {
    var c: Conn = try .init(testing.allocator, .{ .window = 65535 });
    defer c.deinit();
    c.sent(c.output().len);
    const id = try c.request(&get, false);
    c.sent(c.output().len);
    var s: Server = .{};
    defer s.deinit();
    try s.frame(.settings, 0, 0, &.{ 0, 4, 0, 0, 0, 10 }); // initial window 10
    try c.feed(s.take());
    c.sent(c.output().len);
    try testing.expectEqual(10, try c.send(id, "0123456789abcdef", true));
    try testing.expectEqual(0, try c.send(id, "abcdef", true));
    try s.frame(.window_update, 0, id, &.{ 0, 0, 0, 100 });
    try c.feed(s.take());
    try testing.expectEqual(6, try c.send(id, "abcdef", true));
    c.sent(c.output().len);
    // Theirs: past half our window consumed, a WINDOW_UPDATE each.
    try s.headers(id, &.{.{ .name = ":status", .value = "200" }}, 0);
    var chunk: [16000]u8 = @splat('d');
    for (0..3) |_| try s.frame(.data, 0, id, &chunk);
    try c.feed(s.take());
    try testing.expectEqual(0, c.output().len);
    try c.consume(id, 48000);
    var fs: [8]struct { FrameType, u8, u31, []const u8 } = undefined;
    const n = framesOf(c.output(), &fs);
    try testing.expectEqual(2, n);
    try testing.expect(fs[0][0] == .window_update and fs[0][2] == 0);
    try testing.expect(fs[1][0] == .window_update and fs[1][2] == id);
    c.sent(c.output().len);
    // Past the window: a flow-control error.
    for (0..2) |_| try s.frame(.data, 0, id, &chunk);
    for (0..3) |_| try s.frame(.data, 0, id, &chunk);
    try testing.expectError(error.Protocol, c.feed(s.take()));
    try testing.expectEqual(Code.flow_control_error, c.failed.?);
}

/// A connection after a request on stream 1, the server's bytes `bytes`
/// fed: the error, if any, and its code.
fn feedHostile(bytes: []const u8) !?Code {
    var c: Conn = try .init(testing.allocator, .{ .max_header_block = 1024 });
    defer c.deinit();
    _ = try c.request(&get, true);
    c.sent(c.output().len);
    c.feed(bytes) catch |e| switch (e) {
        error.Protocol => {
            var fs: [64]struct { FrameType, u8, u31, []const u8 } = undefined;
            const n = framesOf(c.output(), &fs);
            try testing.expect(n > 0 and fs[n - 1][0] == .goaway);
            return c.failed.?;
        },
        else => return e,
    };
    return null;
}

test "#806: hostile servers end the connection with GOAWAY: floods, oversize blocks, interleaving, pushes, bad settings" {
    var s: Server = .{};
    defer s.deinit();
    // A CONTINUATION flood: empty frames, never ending the block.
    try s.frame(.headers, 0, 1, &.{0x88});
    for (0..max_continuations + 1) |_| try s.frame(.continuation, 0, 1, &.{});
    try testing.expectEqual(Code.enhance_your_calm, (try feedHostile(s.take())).?);
    // A header block past its bound.
    try s.frame(.headers, 0, 1, &.{0x88});
    var big: [600]u8 = @splat(0x88);
    try s.frame(.continuation, 0, 1, &big);
    try s.frame(.continuation, 0, 1, &big);
    try testing.expectEqual(Code.enhance_your_calm, (try feedHostile(s.take())).?);
    // Another frame inside a block.
    try s.frame(.headers, 0, 1, &.{0x88});
    try s.frame(.ping, 0, 0, "12345678");
    try testing.expectEqual(Code.protocol_error, (try feedHostile(s.take())).?);
    // A frame past our frame size.
    var huge: [default_frame_size + 1]u8 = @splat(0);
    try s.frame(.data, 0, 1, &huge);
    try testing.expectEqual(Code.frame_size_error, (try feedHostile(s.take())).?);
    // A push.
    try s.frame(.push_promise, flag_end_headers, 1, &.{ 0, 0, 0, 2, 0x82 });
    try testing.expectEqual(Code.protocol_error, (try feedHostile(s.take())).?);
    // Settings out of range.
    try s.frame(.settings, 0, 0, &.{ 0, 5, 0, 0, 0, 1 });
    try testing.expectEqual(Code.protocol_error, (try feedHostile(s.take())).?);
    try s.frame(.settings, 0, 0, &.{ 0, 4, 0x80, 0, 0, 0 });
    try testing.expectEqual(Code.flow_control_error, (try feedHostile(s.take())).?);
    try s.frame(.settings, 0, 0, &.{ 0, 4, 0 });
    try testing.expectEqual(Code.frame_size_error, (try feedHostile(s.take())).?);
    // A window past 2^31 - 1.
    try s.frame(.window_update, 0, 0, &.{ 0x7f, 0xff, 0xff, 0xff });
    try testing.expectEqual(Code.flow_control_error, (try feedHostile(s.take())).?);
    // A ping flood, never read back.
    for (0..max_pending_acks + 1) |_| try s.frame(.ping, 0, 0, "12345678");
    try testing.expectEqual(Code.enhance_your_calm, (try feedHostile(s.take())).?);
    // A header block HPACK refuses.
    try s.frame(.headers, flag_end_headers, 1, &.{0x80});
    try testing.expectEqual(Code.compression_error, (try feedHostile(s.take())).?);
    // Padding longer than the frame.
    try s.frame(.headers, flag_end_headers | flag_padded, 1, &.{ 9, 0x88 });
    try testing.expectEqual(Code.protocol_error, (try feedHostile(s.take())).?);
    // A stream we never opened.
    try s.frame(.headers, flag_end_headers, 3, &.{0x88});
    try testing.expectEqual(Code.protocol_error, (try feedHostile(s.take())).?);
    // A reset flood: data on a stream already closed, again and again.
    for (0..max_pending_acks + 1) |_| try s.frame(.data, 0, 1, "x");
    try testing.expectEqual(Code.enhance_your_calm, (try feedHostile(s.take())).?);
    // A small block decoding large: an indexed entry repeated.
    {
        var block: std.ArrayList(u8) = .empty;
        defer block.deinit(testing.allocator);
        var v: [1000]u8 = @splat('v');
        try block.appendSlice(testing.allocator, &.{ 0x40, 0x01, 'k' });
        try block.append(testing.allocator, 0x7f);
        try block.appendSlice(testing.allocator, &.{ 0xe9, 0x06 }); // 1000
        try block.appendSlice(testing.allocator, &v);
        try s.frame(.headers, flag_end_headers, 1, block.items);
        // Each block within the header list's limit; together past the
        // feed's.
        var again: [60]u8 = @splat(0xbe); // index 62, again and again
        for (0..20) |_| try s.frame(.headers, flag_end_headers, 1, &again);
    }
    try testing.expectEqual(Code.enhance_your_calm, (try feedHostile(s.take())).?);
    // A CONTINUATION with no block.
    try s.frame(.continuation, flag_end_headers, 1, &.{0x88});
    try testing.expectEqual(Code.protocol_error, (try feedHostile(s.take())).?);
}

test "#806: stream errors reset the stream alone; RST_STREAM and GOAWAY told; no requests after GOAWAY" {
    var c: Conn = try .init(testing.allocator, .{});
    defer c.deinit();
    const a = try c.request(&get, true);
    const b = try c.request(&get, true);
    c.sent(c.output().len);
    var s: Server = .{};
    defer s.deinit();
    try s.frame(.data, 0, a, "early"); // data before headers
    try s.frame(.rst_stream, 0, b, &.{ 0, 0, 0, 7 });
    try s.frame(.goaway, 0, 0, &.{ 0, 0, 0, 1, 0, 0, 0, 0 });
    try c.feed(s.take());
    try testing.expectEqual(Code.protocol_error, c.next().?.reset.code);
    const r = c.next().?.reset;
    try testing.expect(r.stream == b and r.code == .refused_stream);
    try testing.expectEqual(1, c.next().?.goaway.last_stream);
    try testing.expectError(error.Protocol, c.request(&get, true));
    try testing.expect(c.failed == null);
}

test "#806: every prefix and byte flip of a server's bytes never panics; out of memory leaks nothing" {
    var s: Server = .{};
    defer s.deinit();
    try s.frame(.settings, 0, 0, &.{ 0, 4, 0, 0, 0, 100 });
    try s.headers(1, &.{ .{ .name = ":status", .value = "200" }, .{ .name = "x-a", .value = "bcd" } }, 0);
    try s.frame(.data, flag_padded, 1, "\x01ab_");
    try s.frame(.window_update, 0, 0, &.{ 0, 0, 1, 0 });
    try s.frame(.data, flag_end_stream, 1, "c");
    const bytes = s.take();
    for (0..bytes.len + 1) |n| _ = try feedHostile(bytes[0..n]);
    const buf = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(buf);
    for (0..bytes.len) |i| for (0..8) |bit| {
        @memcpy(buf, bytes);
        buf[i] ^= @as(u8, 1) << @intCast(bit);
        _ = feedHostile(buf) catch {};
    };
    const Run = struct {
        fn run(gpa: std.mem.Allocator, in: []const u8) !void {
            var c: Conn = try .init(gpa, .{});
            defer c.deinit();
            _ = try c.request(&get, true);
            c.feed(in) catch |e| if (e == error.OutOfMemory) return e;
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{bytes});
}

test "#806 review: answers written retire even with other output queued; a 1xx can't end a stream; discarded DATA gives its credit back" {
    var c: Conn = try .init(testing.allocator, .{ .window = 65535 });
    defer c.deinit();
    c.sent(c.output().len);
    var s: Server = .{};
    defer s.deinit();
    // Many pings, each answer written while a big request body stays
    // queued behind it: never a flood.
    const id = try c.request(&get, false);
    for (0..max_pending_acks * 3) |_| {
        try s.frame(.ping, 0, 0, "12345678");
        try c.feed(s.take());
        // All but the last 9 bytes (a ping's answer is 17) written.
        c.sent(c.output().len - 1);
    }
    try testing.expect(c.failed == null);
    c.sent(c.output().len);
    // A 103 ending the stream: reset, not taken as the response.
    try s.headers(id, &.{.{ .name = ":status", .value = "103" }}, flag_end_stream);
    try c.feed(s.take());
    try testing.expectEqual(Code.protocol_error, c.next().?.reset.code);
    c.sent(c.output().len);
    // DATA on a stream that has no headers yet: reset, its credit back.
    const b = try c.request(&get, true);
    c.sent(c.output().len);
    var chunk: [16000]u8 = @splat('d');
    for (0..3) |_| try s.frame(.data, 0, b, &chunk);
    try c.feed(s.take());
    try testing.expect(c.recv_window + @as(i64, @intCast(c.recv_unconsumed)) == 65535);
}

test "#806 review: consuming nothing sends no WINDOW_UPDATE, even with a window of one byte" {
    var c: Conn = try .init(testing.allocator, .{ .window = 1 });
    defer c.deinit();
    const id = try c.request(&get, true);
    c.sent(c.output().len);
    try c.consume(id, 0);
    try testing.expectEqual(0, c.output().len);
}

test "#806 review: out of memory sending DATA ends the connection" {
    var c: Conn = try .init(testing.allocator, .{});
    defer c.deinit();
    const id = try c.request(&get, false);
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    c.gpa = failing.allocator();
    defer c.gpa = testing.allocator;
    var big: [70000]u8 = @splat('b');
    try testing.expectError(error.OutOfMemory, c.send(id, &big, true));
    try testing.expect(c.failed != null);
}
