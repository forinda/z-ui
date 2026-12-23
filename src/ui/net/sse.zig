// SPDX-License-Identifier: MIT

//! Server-Sent Events' wire format, `text/event-stream`, read as it comes
//! (`Parser.feed`): lines ending in CRLF, LF or CR, fields `event`,
//! `data` (lines joined by LF), `id` (kept across events and
//! reconnections), `retry`, comments, an event dispatched at each blank
//! line. No I/O: `Net.listen` feeds it a stream's chunks.
//!
//! Untrusted: every line and every event is bounded (`Parser.max_event`).
//! An event past it is dropped whole (its `id` and `retry` lines still
//! count, so a reconnection resumes after it), a line past it skipped to
//! its end; memory stays within about three times the bound, whatever
//! the server sends. Text is UTF-8, invalid bytes read as U+FFFD.
//!
//! Spec: https://html.spec.whatwg.org/multipage/server-sent-events.html#parsing-an-event-stream
//! (parsing, interpreting, dispatching).

const std = @import("std");
const utf8 = @import("../text/utf8.zig");
const log = std.log.scoped(.net);

/// An event the stream dispatched: its type (`message` unless an
/// `event` field named one), its data (its `data` lines joined by LF),
/// and the last event ID as it stood (empty when none came).
pub const Message = struct {
    event: []const u8,
    data: []const u8,
    id: []const u8,
};

/// The default `Parser.max_event`: 1 MiB.
pub const default_max_event = 1 << 20;

/// The longest last event ID kept: a longer `id` field is ignored
/// (each event carries the ID, and it is sent as a header).
pub const max_id = 1024;

/// The `text/event-stream` parser (WHATWG HTML §9.2.6). Fed bytes in
/// any pieces; owns its buffers (`deinit`).
pub const Parser = struct {
    /// The most bytes an event's `data` and `event` fields hold together,
    /// and the longest line.
    max_event: usize = default_max_event,
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    event: std.ArrayList(u8) = .empty,
    /// The last event ID buffer: kept across events and `restart`.
    last_id: std.ArrayList(u8) = .empty,
    /// The last event ID string: the buffer as the last blank line found
    /// it, what a reconnection sends (`Last-Event-ID`).
    reconnect_id: std.ArrayList(u8) = .empty,
    /// A `retry` field's milliseconds, until the caller takes it.
    retry_ms: ?u32 = null,
    /// Events dropped for their size (or memory) since `init`.
    dropped: u32 = 0,
    /// The line being read passed `max_event`: skipped to its end.
    long_line: bool = false,
    /// The event being read passed `max_event`: its data and type
    /// dropped up to its blank line.
    dropping: bool = false,
    /// The last byte was CR: an LF right after it ends no other line.
    after_cr: bool = false,
    /// How much of a BOM the stream's start matched; 3: past the start.
    bom: u2 = 0,
    /// The last event ID copied into this feed's arena: its events share
    /// it (null when it changed or a new feed began).
    id_copy: ?[]const u8 = null,

    pub fn deinit(p: *Parser, gpa: std.mem.Allocator) void {
        p.line.deinit(gpa);
        p.data.deinit(gpa);
        p.event.deinit(gpa);
        p.last_id.deinit(gpa);
        p.reconnect_id.deinit(gpa);
        p.* = undefined;
    }

    /// A new connection's stream: what was being read is forgotten, the
    /// last event ID kept (sent as `Last-Event-ID`).
    pub fn restart(p: *Parser) void {
        // An ID whose event never ended isn't the stream's (the buffer
        // has held every ID, so room for this one).
        p.last_id.clearRetainingCapacity();
        p.last_id.appendSliceAssumeCapacity(p.reconnect_id.items);
        p.id_copy = null;
        p.line.clearRetainingCapacity();
        p.data.clearRetainingCapacity();
        p.event.clearRetainingCapacity();
        p.long_line = false;
        p.dropping = false;
        p.after_cr = false;
        p.bom = 0;
    }

    /// Reads `bytes`, appending each event dispatched to `out`, its text
    /// copied into `arena`. Out of memory (in `gpa` or `arena`) drops
    /// the event being read, never more: the stream reads on.
    pub fn feed(p: *Parser, gpa: std.mem.Allocator, bytes: []const u8, arena: std.mem.Allocator, out: *std.ArrayList(Message)) error{OutOfMemory}!void {
        var failed = false;
        p.id_copy = null; // another arena, perhaps
        var i: usize = 0;
        while (i < bytes.len) : (i += 1) {
            const c = bytes[i];
            if (p.bom < 3) {
                // A UTF-8 BOM at the start is no text (§9.2.6: one, once).
                const bom = "\xef\xbb\xbf";
                if (c == bom[p.bom]) {
                    p.bom += 1;
                    continue;
                }
                const matched = p.bom;
                p.bom = 3;
                for (bom[0..matched]) |b| p.byte(gpa, b);
            }
            if (p.after_cr) {
                p.after_cr = false;
                if (c == '\n') continue;
            }
            if (c == '\r' or c == '\n') {
                p.after_cr = c == '\r';
                p.endLine(gpa, arena, out) catch {
                    failed = true;
                };
                continue;
            }
            p.byte(gpa, c);
        }
        if (failed) return error.OutOfMemory;
    }

    /// A byte of the line being read, unless the line is too long.
    fn byte(p: *Parser, gpa: std.mem.Allocator, c: u8) void {
        if (p.long_line) return;
        if (p.line.items.len >= p.max_event or (p.line.append(gpa, c) catch null) == null) {
            // A comment too long is still a comment; any other field
            // too long loses its event.
            if (p.line.items.len == 0 or p.line.items[0] != ':') p.dropping = true;
            p.long_line = true;
            p.line.clearRetainingCapacity();
        }
    }

    fn endLine(p: *Parser, gpa: std.mem.Allocator, arena: std.mem.Allocator, out: *std.ArrayList(Message)) error{OutOfMemory}!void {
        defer p.line.clearRetainingCapacity();
        if (p.long_line) {
            p.long_line = false;
            return;
        }
        const line = p.line.items;
        if (line.len == 0) return p.dispatch(arena, out);
        if (line[0] == ':') return; // a comment
        const colon = std.mem.indexOfScalar(u8, line, ':');
        const name = line[0 .. colon orelse line.len];
        var value: []const u8 = if (colon) |at| line[at + 1 ..] else "";
        if (value.len > 0 and value[0] == ' ') value = value[1..];
        if (std.mem.eql(u8, name, "event")) {
            if (p.dropping) return;
            p.event.clearRetainingCapacity();
            p.keep(gpa, &p.event, value, "");
        } else if (std.mem.eql(u8, name, "data")) {
            if (p.dropping) return;
            p.keep(gpa, &p.data, value, "\n");
        } else if (std.mem.eql(u8, name, "id")) {
            // An ID with a NUL in it is ignored (it can't go in a header),
            // and one past `max_id` (every event carries it).
            if (std.mem.indexOfScalar(u8, value, 0) != null or value.len > max_id) return;
            // Room first, for it and the reconnection's copy: without it
            // the event goes and the last ID stays.
            p.last_id.ensureTotalCapacity(gpa, value.len) catch return p.dropFor(error.OutOfMemory);
            p.reconnect_id.ensureTotalCapacity(gpa, value.len) catch return p.dropFor(error.OutOfMemory);
            p.id_copy = null;
            p.last_id.clearRetainingCapacity();
            p.last_id.appendSliceAssumeCapacity(value);
        } else if (std.mem.eql(u8, name, "retry")) {
            if (value.len == 0) return;
            for (value) |d| if (!std.ascii.isDigit(d)) return;
            p.retry_ms = std.fmt.parseInt(u32, value, 10) catch std.math.maxInt(u32);
        }
    }

    /// `value` and `tail` onto `buf` within the event's budget, else the
    /// event dropped.
    fn keep(p: *Parser, gpa: std.mem.Allocator, buf: *std.ArrayList(u8), value: []const u8, tail: []const u8) void {
        const size = p.data.items.len + p.event.items.len + value.len + tail.len;
        if (size > p.max_event) return p.drop();
        buf.ensureUnusedCapacity(gpa, value.len + tail.len) catch return p.drop();
        buf.appendSliceAssumeCapacity(value);
        buf.appendSliceAssumeCapacity(tail);
    }

    fn dropFor(p: *Parser, err: error{OutOfMemory}) error{OutOfMemory} {
        p.drop();
        return err;
    }

    fn drop(p: *Parser) void {
        p.dropping = true;
        p.data.clearRetainingCapacity();
        p.event.clearRetainingCapacity();
    }

    fn dispatch(p: *Parser, arena: std.mem.Allocator, out: *std.ArrayList(Message)) error{OutOfMemory}!void {
        defer {
            p.data.clearRetainingCapacity();
            p.event.clearRetainingCapacity();
        }
        // The ID a reconnection sends, the event dispatched or not
        // (room made when the ID came).
        p.reconnect_id.clearRetainingCapacity();
        p.reconnect_id.appendSliceAssumeCapacity(p.last_id.items);
        if (p.dropping) {
            p.dropping = false;
            p.dropped +|= 1;
            log.info("an event past {d} bytes dropped", .{p.max_event});
            return;
        }
        if (p.data.items.len == 0) return;
        errdefer p.dropped +|= 1; // no memory for it: lost too
        const data = p.data.items[0 .. p.data.items.len - 1]; // its last LF
        const event = if (p.event.items.len == 0) "message" else p.event.items;
        try out.ensureUnusedCapacity(arena, 1);
        const id = p.id_copy orelse try text(arena, p.last_id.items);
        p.id_copy = id;
        out.appendAssumeCapacity(.{
            .event = try text(arena, event),
            .data = try text(arena, data),
            .id = id,
        });
    }
};

/// `bytes` as UTF-8 in `arena`: each invalid sequence U+FFFD.
fn text(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return arena.dupe(u8, bytes);
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, bytes.len * 3);
    var it: utf8.Iterator = .{ .bytes = bytes };
    while (it.next()) |cp| {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable; // decode gives scalars
        out.appendSliceAssumeCapacity(buf[0..n]);
    }
    return out.items;
}

const testing = std.testing;

/// The events of `bytes` fed in pieces of `step` bytes.
fn parse(arena: std.mem.Allocator, p: *Parser, bytes: []const u8, step: usize) ![]const Message {
    var out: std.ArrayList(Message) = .empty;
    var at: usize = 0;
    while (at < bytes.len) {
        const n = @min(step, bytes.len - at);
        try p.feed(testing.allocator, bytes[at..][0..n], arena, &out);
        at += n;
    }
    return out.items;
}

test "fields, multi-line data, ids kept, comments, every line ending, in any pieces" {
    const stream = "\xef\xbb\xbf: hello\r\ndata: one\n\nevent: add\rdata:two\r\ndata:  three\r\nid: 7\n\ndata\n\nid\ndata: x\n\n";
    for (1..stream.len + 1) |step| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var p: Parser = .{};
        defer p.deinit(testing.allocator);
        const got = try parse(arena.allocator(), &p, stream, step);
        try testing.expectEqual(4, got.len);
        try testing.expectEqualStrings("message", got[0].event);
        try testing.expectEqualStrings("one", got[0].data);
        try testing.expectEqualStrings("", got[0].id);
        try testing.expectEqualStrings("add", got[1].event);
        try testing.expectEqualStrings("two\n three", got[1].data);
        try testing.expectEqualStrings("7", got[1].id);
        // `data` alone is an empty line of data; the type is back to message.
        try testing.expectEqualStrings("message", got[2].event);
        try testing.expectEqualStrings("", got[2].data);
        try testing.expectEqualStrings("7", got[2].id);
        // `id` empty resets it.
        try testing.expectEqualStrings("", got[3].id);
    }
}

test "no data, no event; unknown fields, a NUL in an id, a retry that isn't digits ignored; the rest pending" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    const got = try parse(arena.allocator(), &p, "event: x\n\nid: 1\nfoo: bar\nid: a\x00b\nretry: 12a\nretry: 2500\n\ndata: half", 64);
    try testing.expectEqual(0, got.len);
    try testing.expectEqualStrings("1", p.last_id.items);
    try testing.expectEqual(2500, p.retry_ms.?);
    // The end of a connection discards what was being read; the ID stays.
    p.restart();
    const more = try parse(arena.allocator(), &p, "\n", 64);
    try testing.expectEqual(0, more.len);
    try testing.expectEqualStrings("1", p.last_id.items);
    // A retry that isn't digits leaves the last one.
    _ = try parse(arena.allocator(), &p, "retry: 12a\n", 64);
    try testing.expectEqual(2500, p.retry_ms.?);
    // A retry past u32 is the most.
    _ = try parse(arena.allocator(), &p, "retry: 99999999999999999999\n", 64);
    try testing.expectEqual(std.math.maxInt(u32), p.retry_ms.?);
}

test "an event past the bound is dropped whole, its id still counts; a long comment drops nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: Parser = .{ .max_event = 16 };
    defer p.deinit(testing.allocator);
    const ys: [4096]u8 = @splat('y');
    const zs: [4096]u8 = @splat('z');
    const stream = "data: 0123456789\ndata: 0123456789\nid: 5\n\n" ++ // data over the bound
        "data: " ++ ys ++ "\nid: 6\n\n" ++ // a line over it
        ": " ++ zs ++ "\ndata: ok\n\n";
    const got = try parse(arena.allocator(), &p, stream, 7);
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("ok", got[0].data);
    try testing.expectEqualStrings("6", got[0].id);
    try testing.expectEqual(2, p.dropped);
    // Lines of 4 KiB held in a few hundred bytes: the bound, not the line.
    try testing.expect(p.line.capacity < 512 and p.data.capacity < 512);
}

test "review of #803: an id past max_id is ignored; the events of a feed share one copy of their id" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    const long: [max_id + 1]u8 = @splat('i');
    const got = try parse(arena.allocator(), &p, "id: 3\nid: " ++ long ++ "\ndata: a\n\ndata: b\n\n", 1 << 20);
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("3", got[0].id);
    try testing.expectEqual(got[0].id.ptr, got[1].id.ptr);
}

test "a line that never ends stays bounded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: Parser = .{ .max_event = 1024 };
    defer p.deinit(testing.allocator);
    var chunk: [4096]u8 = @splat('d');
    for (0..256) |_| _ = try parse(arena.allocator(), &p, &chunk, chunk.len);
    try testing.expect(p.line.capacity <= 2048);
    chunk[0] = '\n';
    _ = try parse(arena.allocator(), &p, chunk[0..1], 1);
    const got = try parse(arena.allocator(), &p, "\ndata: after\n\n", 64);
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("after", got[0].data);
}

test "invalid UTF-8 reads as U+FFFD" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    const got = try parse(arena.allocator(), &p, "data: a\xffb\xe2\x82\n\n", 64);
    try testing.expectEqualStrings("a\u{fffd}b\u{fffd}", got[0].data);
}

test "every prefix and byte flip of a stream reads, never a panic; memory within the bound" {
    const stream = "\xef\xbb\xbfevent: e\r\ndata: a\ndata: b\rid: 9\nretry: 10\n: c\n\ndata:x\n\n";
    var flipped: [stream.len]u8 = undefined;
    for (0..stream.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |mask| {
        @memcpy(&flipped, stream);
        flipped[i] ^= mask;
        for ([_][]const u8{ stream[0..i], &flipped }) |bytes| {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var p: Parser = .{ .max_event = 8 };
            defer p.deinit(testing.allocator);
            _ = try parse(arena.allocator(), &p, bytes, 3);
            try testing.expect(p.line.items.len <= 8 and p.data.items.len + p.event.items.len <= 8);
        }
    };
}

/// Fails allocation `at` alone (`FailingAllocator` fails every one from
/// its index on): one failure, as a stream meets it.
const OnceFailing = struct {
    child: std.mem.Allocator,
    at: usize,
    n: usize = 0,
    failed: bool = false,

    fn allocator(o: *OnceFailing) std.mem.Allocator {
        return .{ .ptr = o, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const o: *OnceFailing = @ptrCast(@alignCast(ctx));
        defer o.n += 1;
        if (o.n == o.at) {
            o.failed = true;
            return null;
        }
        return o.child.rawAlloc(len, alignment, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const o: *OnceFailing = @ptrCast(@alignCast(ctx));
        return o.child.rawResize(mem, alignment, new_len, ra);
    }
    fn remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const o: *OnceFailing = @ptrCast(@alignCast(ctx));
        return o.child.rawRemap(mem, alignment, new_len, ra);
    }
    fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const o: *OnceFailing = @ptrCast(@alignCast(ctx));
        o.child.rawFree(mem, alignment, ra);
    }
};

test "out of memory drops the event being read, never more, and leaks nothing" {
    const stream = "data: first\nid: 1\n\ndata: second\n\ndata: third\n\n";
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: OnceFailing = .{ .child = testing.allocator, .at = i };
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var p: Parser = .{};
        defer p.deinit(failing.allocator());
        var out: std.ArrayList(Message) = .empty;
        var oom: usize = 0;
        for (stream) |c| p.feed(failing.allocator(), &.{c}, arena.allocator(), &out) catch {
            oom += 1;
        };
        if (!failing.failed) {
            try testing.expectEqual(3, out.items.len);
            break;
        }
        // One failure, said at most once: at most its event lost.
        try testing.expect(oom <= 1);
        try testing.expect(out.items.len >= 2);
        try testing.expectEqualStrings("third", out.items[out.items.len - 1].data);
    }
}

test "#920 review: the ID a reconnection sends is the last dispatched event's, not one whose event never ended" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    _ = try parse(arena.allocator(), &p, "id: 1\ndata: a\n\nid: 2\ndata: partial", 64);
    try testing.expectEqualStrings("1", p.reconnect_id.items);
    p.restart();
    _ = try parse(arena.allocator(), &p, "data: b\n\n", 64);
    try testing.expectEqualStrings("1", p.reconnect_id.items);
    _ = try parse(arena.allocator(), &p, "id: 3\n\n", 64);
    try testing.expectEqualStrings("3", p.reconnect_id.items);
}

test "#920 review: an ID with no memory for it drops its event and keeps the last one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    // Lines and data of 300 bytes held: only the ID needs memory.
    _ = try parse(arena.allocator(), &p, "id: 1\ndata: " ++ @as([300]u8, @splat('d')) ++ "\n\n", 64);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var out: std.ArrayList(Message) = .empty;
    try testing.expectError(error.OutOfMemory, p.feed(failing.allocator(), "data: x\nid: " ++ @as([200]u8, @splat('9')) ++ "\n\n", arena.allocator(), &out));
    try testing.expectEqual(0, out.items.len);
    try testing.expectEqualStrings("1", p.last_id.items);
    try testing.expectEqual(1, p.dropped);
}

test "#920 review: an event the arena has no room for is counted dropped" {
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var out: std.ArrayList(Message) = .empty;
    try testing.expectError(error.OutOfMemory, p.feed(testing.allocator, "data: x\n\n", failing.allocator(), &out));
    try testing.expectEqual(1, p.dropped);
}
