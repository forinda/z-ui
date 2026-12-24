// SPDX-License-Identifier: MIT

//! Test-only (#794): an XIM server on the fake X server (`FakeIm`), the
//! test's thread playing it as the "XIM Transport Specification"'s X
//! transport says (https://www.x.org/releases/X11R7.7/doc/libX11/XIM/xtransport.html):
//! it lists itself in the root's XIM_SERVERS, owns `@server=<name>`,
//! answers `_XIM_XCONNECT` with its window, reads what the client sends
//! it (ClientMessages and properties on its window, deleting each with
//! a PropertyNotify) and sends messages back whole in a ClientMessage,
//! in `_XIM_MOREDATA` chunks or in a property. The messages are
//! "The Input Method Protocol"'s (xim.txt); the tests drive a
//! `Window` against it.
//!
//! Linux only.

const std = @import("std");
const testing = std.testing;
const xim = @import("xim.zig");
const op = xim.op;
const Window = @import("Window.zig");
const Connection = @import("Connection.zig");
const test_server = @import("test_server.zig");
const Fake = test_server.Fake;
const Event = @import("../event.zig").Event;
const tk = @import("xkb.zig").test_keys;

/// The IM's selection owner window and its communication window.
pub const owner_window = 0x600001;
pub const im_window = 0x600002;
const root = 0x100;
const key_press = 1;
const key_release = 2;
const pos_style = xim.style.preedit_position | xim.style.status_nothing;
const cb_style = xim.style.preedit_callbacks | xim.style.status_nothing;
const nothing_style = xim.style.preedit_nothing | xim.style.status_nothing;
const caret: Event.Area = .{ .x = 30, .y = 40, .w = 2, .h = 16 };

fn openOn(f: *Fake) !Window {
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    var w = try Window.open(testing.allocator, c, "Hello");
    errdefer w.close();
    for (0..200) |_| {
        if (w.pending_len == 0) break;
        _ = try w.wait(10);
    }
    return w;
}

/// A message: header and body padded (test-only).
fn message(buf: []u8, major: u8, body: []const u8) []u8 {
    const n = std.mem.alignForward(usize, body.len, 4);
    buf[0] = major;
    buf[1] = 0;
    std.mem.writeInt(u16, buf[2..4], @intCast(n / 4), .little);
    @memcpy(buf[4..][0..body.len], body);
    @memset(buf[4 + body.len .. 4 + n], 0);
    return buf[0 .. 4 + n];
}

/// Little-endian fields (test-only).
const Body = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    fn c16(b: *Body, v: u16) *Body {
        std.mem.writeInt(u16, b.buf[b.len..][0..2], v, .little);
        b.len += 2;
        return b;
    }
    fn c32(b: *Body, v: u32) *Body {
        std.mem.writeInt(u32, b.buf[b.len..][0..4], v, .little);
        b.len += 4;
        return b;
    }
    fn raw(b: *Body, v: []const u8) *Body {
        @memcpy(b.buf[b.len..][0..v.len], v);
        b.len += v.len;
        return b;
    }
    fn pad(b: *Body) *Body {
        while (b.len % 4 != 0) : (b.len += 1) b.buf[b.len] = 0;
        return b;
    }
    fn bytes(b: *const Body) []const u8 {
        return b.buf[0..b.len];
    }
};

/// How a message goes to the client.
const How = enum { auto, cm, moredata, property };

/// What the client sent the IM.
const Taken = struct { bytes: [512]u8 = undefined, len: usize = 0, atom: u32 = 0, major: u8 = 0, seq: u64 = 0 };

const FakeIm = struct {
    f: *Fake,
    w: *Window,
    /// The client's communication window (its _XIM_XCONNECT's).
    comm: u32 = 0,
    /// The last SendEvent taken, by destination.
    seen_owner: u64 = 0,
    seen_im: u64 = 0,
    props: usize = 0,
    im_id: u16 = 7,
    ic_id: u16 = 3,

    /// Lists `@server=test` in XIM_SERVERS (with a PropertyNotify to
    /// the root when `notify`), owned by `owner_window`.
    fn serve(fi: *FakeIm, notify: bool) void {
        const a = fi.f.intern("@server=test");
        fi.f.setOwner(a, owner_window);
        fi.f.setProperty(root, fi.f.intern("XIM_SERVERS"), 4, 32, std.mem.asBytes(&a), notify);
    }

    /// The next SendEvent to `dest` after `seen` (turning the window
    /// meanwhile); null when none comes.
    fn nextTo(fi: *FakeIm, dest: u32, seen: *u64, turns: usize) !?test_server.Request {
        for (0..turns) |turn| {
            if (turn > 0) _ = try fi.w.wait(2);
            if (fi.f.flusher) |c| c.flush() catch {};
            // The earliest after `seen`, scanning back from the latest.
            var best: ?test_server.Request = null;
            var i: isize = -1;
            while (fi.f.nth(25, null, i)) |r| : (i -= 1) {
                if (r.seq <= seen.*) break;
                if (r.card32(4) == dest) best = r;
            }
            if (best) |r| {
                seen.* = r.seq;
                return r;
            }
        }
        return null;
    }

    /// Takes the client's _XIM_XCONNECT: its window.
    fn takeConnect(fi: *FakeIm) !void {
        const r = (try fi.nextTo(owner_window, &fi.seen_owner, 2000)) orelse return error.NoConnect;
        try testing.expectEqual(33, r.bytes[12]);
        try testing.expectEqual(32, r.bytes[13]);
        try testing.expectEqual(fi.f.atom("_XIM_XCONNECT"), r.card32(20));
        try testing.expectEqual(0, r.card32(28)); // transport major 0
        fi.comm = r.card32(24);
        try testing.expect(fi.comm & ~@as(u32, 0x1fffff) == 0x400000); // the client's
    }

    /// Answers it: the IM's window, transport 0.2, 20-byte messages.
    fn sendConnect(fi: *FakeIm) void {
        fi.f.send(&fi.cm(32, fi.f.atom("_XIM_XCONNECT"), std.mem.asBytes(&[5]u32{ im_window, 0, 2, 20, 0 })));
    }

    fn cm(fi: *const FakeIm, format: u8, @"type": u32, data: []const u8) [32]u8 {
        var b: [32]u8 = @splat(0);
        b[0] = 33;
        b[1] = format;
        std.mem.writeInt(u32, b[4..8], fi.comm, .little);
        std.mem.writeInt(u32, b[8..12], @"type", .little);
        @memcpy(b[12..][0..data.len], data);
        return b;
    }

    /// The next message the client sent the IM; a property read is
    /// deleted (a PropertyNotify Deleted) unless `keep`.
    fn takeAs(fi: *FakeIm, keep: bool) !Taken {
        return (try fi.tryTake(keep, 2000)) orelse error.NothingSent;
    }

    fn take(fi: *FakeIm) !Taken {
        return fi.takeAs(false);
    }

    fn tryTake(fi: *FakeIm, keep: bool, turns: usize) !?Taken {
        const r = (try fi.nextTo(im_window, &fi.seen_im, turns)) orelse return null;
        var t: Taken = .{ .seq = r.seq };
        try testing.expectEqual(fi.f.atom("_XIM_PROTOCOL"), r.card32(20));
        try testing.expectEqual(im_window, r.card32(16));
        if (r.bytes[13] == 8) {
            @memcpy(t.bytes[0..20], r.bytes[24..44]);
            t.len = 20;
        } else {
            try testing.expectEqual(32, r.bytes[13]);
            t.atom = r.card32(28);
            const p = fi.f.property(im_window, t.atom, &t.bytes) orelse return error.NoProperty;
            try testing.expectEqual(r.card32(24), p.len);
            t.len = p.len;
            if (!keep) fi.f.deleteProperty(im_window, t.atom, true);
        }
        const m = try xim.parse(t.bytes[0..t.len]);
        t.len = 4 + m.body.len;
        t.major = m.major;
        return t;
    }

    /// The next message, which must be `major`.
    fn expect(fi: *FakeIm, major: u8) !Taken {
        const t = try fi.take();
        if (t.major != major) std.debug.print("expected XIM message {d}, got {d}\n", .{ major, t.major });
        try testing.expectEqual(major, t.major);
        return t;
    }

    /// Nothing more sent to the IM within a few turns.
    fn expectNothing(fi: *FakeIm) !void {
        if (try fi.tryTake(false, 20)) |t| {
            std.debug.print("unexpected XIM message {d}\n", .{t.major});
            return error.TestUnexpected;
        }
    }

    /// Sends message `major` with `body` to the client.
    fn send(fi: *FakeIm, major: u8, body: []const u8, how: How) void {
        var buf: [600]u8 = undefined;
        fi.sendRaw(message(&buf, major, body), how);
    }

    fn sendRaw(fi: *FakeIm, m: []const u8, how: How) void {
        var all: [64 * 32]u8 = undefined;
        fi.f.send(fi.encode(&all, m, how));
    }

    /// `m` as the events that carry it, in `out`.
    fn encode(fi: *FakeIm, out: []u8, m: []const u8, how: How) []u8 {
        const h: How = if (how == .auto) (if (m.len <= 20) .cm else .property) else how;
        const proto = fi.f.atom("_XIM_PROTOCOL");
        switch (h) {
            .cm, .moredata => {
                var n: usize = 0;
                var i: usize = 0;
                while (true) {
                    const end = @min(m.len, i + 20);
                    const last = end == m.len;
                    var data: [20]u8 = @splat(0);
                    @memcpy(data[0 .. end - i], m[i..end]);
                    out[n..][0..32].* = fi.cm(8, if (last) proto else fi.f.atom("_XIM_MOREDATA"), &data);
                    n += 32;
                    i = end;
                    if (last) return out[0..n];
                }
            },
            .property, .auto => {
                var name: [16]u8 = undefined;
                const a = fi.f.intern(std.fmt.bufPrint(&name, "IM_{d}", .{fi.props}) catch unreachable);
                fi.props += 1;
                fi.f.setProperty(fi.comm, a, 31, 8, m, false);
                out[0..32].* = fi.cm(32, proto, std.mem.asBytes(&[5]u32{ @intCast(m.len), a, 0, 0, 0 }));
                return out[0..32];
            },
        }
    }

    fn ids(fi: *const FakeIm, b: *Body) *Body {
        return b.c16(fi.im_id).c16(fi.ic_id);
    }

    fn sendCommit(fi: *FakeIm, text: []const u8, sync: bool, how: How) void {
        var b: Body = .{};
        fi.send(op.commit, fi.ids(&b).c16(2 | @as(u16, @intFromBool(sync))).c16(@intCast(text.len)).raw(text).bytes(), how);
    }

    fn sendForward(fi: *FakeIm, ev: *const [32]u8, sync: bool) void {
        var b: Body = .{};
        fi.send(op.forward_event, fi.ids(&b).c16(@intFromBool(sync)).c16(0).raw(ev).bytes(), .auto);
    }

    fn sendIds(fi: *FakeIm, major: u8) void {
        var b: Body = .{};
        fi.send(major, fi.ids(&b).bytes(), .auto);
    }

    fn sendMask(fi: *FakeIm, forward: u32, sync: u32) void {
        var b: Body = .{};
        fi.send(op.set_event_mask, fi.ids(&b).c32(forward).c32(sync).bytes(), .auto);
    }

    fn sendDraw(fi: *FakeIm, at: i32, first: i32, length: i32, text: []const u8) void {
        var b: Body = .{};
        _ = fi.ids(&b).c32(@bitCast(at)).c32(@bitCast(first)).c32(@bitCast(length)).c32(@intFromBool(text.len == 0)).c16(@intCast(text.len)).raw(text);
        // Pad(2 + n), then the feedback (none).
        const p = (4 - (2 + text.len) % 4) % 4;
        @memset(b.buf[b.len..][0..p], 0);
        b.len += p;
        fi.send(op.preedit_draw, b.c16(0).c16(0).bytes(), .auto);
    }

    fn sendError(fi: *FakeIm) void {
        var b: Body = .{};
        fi.send(op.@"error", fi.ids(&b).c16(3).c16(1).c16(0).c16(0).bytes(), .auto);
    }

    const Handshake = struct {
        styles: []const u32 = &.{pos_style},
        /// The encoding the server picks: 0 UTF-8, 1 COMPOUND_TEXT.
        index: i16 = 0,
        /// XIM_SET_EVENT_MASK's forward and synchronous masks.
        mask: ?[2]u32 = .{ key_press | key_release, 0 },
        serve: bool = true,
        /// The client's _XIM_XCONNECT already taken.
        xconnect_taken: bool = false,
        /// XIM_SET_EVENT_MASK for the whole IM (ic 0) right after
        /// XIM_OPEN_REPLY.
        early_mask: ?[2]u32 = null,
    };

    /// Connects the window to the IM, each step answered.
    fn handshake(fi: *FakeIm, o: Handshake) !void {
        if (o.serve) fi.serve(false);
        if (fi.w.xim.state == .off) try fi.w.setImEnv(.{ .modifiers = "@im=test", .lang = "en_US.UTF-8" });
        if (!o.xconnect_taken) try fi.takeConnect();
        fi.sendConnect();
        _ = try fi.expect(op.connect);
        fi.send(op.connect_reply, &.{ 1, 0, 0, 0 }, .cm);
        _ = try fi.expect(op.open);
        var ob: [256]u8 = undefined;
        fi.send(op.open_reply, xim.testOpenReply(&ob, fi.im_id), .moredata);
        if (o.early_mask) |m| {
            var e: Body = .{};
            fi.send(op.set_event_mask, e.c16(fi.im_id).c16(0).c32(m[0]).c32(m[1]).bytes(), .auto);
        }
        _ = try fi.expect(op.encoding_negotiation);
        _ = try fi.expect(op.get_im_values);
        var b: Body = .{};
        fi.send(op.encoding_negotiation_reply, b.c16(fi.im_id).c16(0).c16(@bitCast(o.index)).c16(0).bytes(), .cm);
        fi.send(op.get_im_values_reply, xim.testStyles(&ob, fi.im_id, 1, o.styles), .property);
        _ = try fi.expect(op.create_ic);
        var c: Body = .{};
        fi.send(op.create_ic_reply, fi.ids(&c).bytes(), .property);
        if (o.mask) |m| fi.sendMask(m[0], m[1]);
        try fi.until(struct {
            fn ready(w: *Window) bool {
                return w.xim.state == .ready;
            }
        }.ready);
    }

    /// Turns the window until `cond` holds (2 s at most).
    fn until(fi: *FakeIm, comptime cond: fn (*Window) bool) !void {
        for (0..1000) |_| {
            if (cond(fi.w)) return;
            _ = try fi.w.wait(2);
        }
        return error.Timeout;
    }

    /// The keyboard focus and a caret: the IC focused.
    fn focusIn(fi: *FakeIm) !void {
        fi.f.send(&focusEv(fi.w, true));
        _ = try fi.w.wait(100);
        try fi.w.setTextInput(caret);
        while (true) if ((try fi.take()).major == op.set_ic_focus) break;
    }
};

fn focusEv(w: *const Window, in: bool) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = if (in) 9 else 10;
    b[1] = 3;
    std.mem.writeInt(u32, b[4..8], w.window, .little);
    return b;
}

fn keyEv(w: *const Window, pressed: bool, code: u8, time: u32) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = if (pressed) 2 else 3;
    b[1] = code;
    std.mem.writeInt(u32, b[4..8], time, .little);
    std.mem.writeInt(u32, b[8..12], root, .little);
    std.mem.writeInt(u32, b[12..16], w.window, .little);
    return b;
}

/// What the window pushed, without resizes (test-only).
const Got = struct {
    events: [64]Event = undefined,
    len: usize = 0,
    fn of(w: *Window) Got {
        var g: Got = .{};
        while (w.nextEvent()) |e| {
            if (e == .resize or e == .keyboard_enter or e == .keyboard_leave) continue;
            if (g.len < g.events.len) g.events[g.len] = e;
            g.len += 1;
        }
        return g;
    }
    fn slice(g: *const Got) []const Event {
        return g.events[0..@min(g.len, g.events.len)];
    }
    /// The events as a line: "k+a t:a p:にほ|3 k-a".
    fn line(g: *const Got, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        for (g.slice()) |e| switch (e) {
            .key => |k| w.print("k{s}{d} ", .{ if (k.pressed) "+" else "-", k.code }) catch {},
            .text => |t| w.print("t:{s} ", .{t.slice()}) catch {},
            .preedit => |p| w.print("p:{s}|{?d} ", .{ p.slice(), p.cursor }) catch {},
            else => w.print("{t} ", .{e}) catch {},
        };
        return std.mem.trimEnd(u8, w.buffered(), " ");
    }
};

/// Turns the window until 10 turns (and at least 50 ms) pass with no
/// event, 2 s at most, then what it pushed as a line.
fn lineOf(w: *Window, buf: []u8) ![]const u8 {
    var g: Got = .{};
    var quiet: usize = 0;
    const t0 = Connection.now();
    while (quiet < 10 and Connection.now() - t0 < 2000) {
        _ = try w.wait(5);
        const more = Got.of(w);
        for (more.slice()) |e| {
            if (g.len < g.events.len) g.events[g.len] = e;
            g.len += 1;
        }
        quiet = if (more.len > 0) 0 else quiet + 1;
    }
    return g.line(buf);
}

/// The server's answers read and the window's events dropped, so
/// neither side's socket fills.
fn drain(w: *Window) !void {
    _ = try w.wait(0);
    while (w.nextEvent()) |_| {}
}

test "xim: without XMODIFIERS naming a server, no XIM request; @im=test looks for its server" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const before = w.conn.sent;
    try w.setImEnv(.{});
    try w.setImEnv(.{ .modifiers = "@im=none", .lang = "ja_JP.UTF-8" });
    try w.setImEnv(.{ .modifiers = "@foo=bar" });
    _ = try w.wait(10);
    try testing.expectEqual(before, w.conn.sent);
    // Keys as they are.
    f.send(&keyEv(&w, true, tk.a, 1));
    var lb: [256]u8 = undefined;
    try testing.expectEqualStrings("k+30 t:a", try lineOf(&w, &lb));
    try w.setImEnv(.{ .modifiers = "@im=test" });
    try f.waitSeq(w.conn.sent);
    const r = f.nth(16, null, -1).?; // InternAtom, only if it exists
    try testing.expectEqual(1, r.data);
    try testing.expectEqualStrings("@server=test", r.bytes[8..][0..r.card16(4)]);
}

test "xim: an _XIM_XCONNECT answer naming one of our own windows (the main one, our comm window, the root) is refused, their event masks never touched" {
    for ([_]u8{ 0, 1, 2 }) |which| {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        var fi: FakeIm = .{ .f = f, .w = &w };
        fi.serve(false);
        try w.setImEnv(.{ .modifiers = "@im=test", .lang = "en_US.UTF-8" });
        try fi.takeConnect();
        const named: u32 = switch (which) {
            0 => w.window,
            1 => fi.comm,
            else => root,
        };
        const before = f.count(2, null); // ChangeWindowAttributes
        f.send(&fi.cm(32, f.atom("_XIM_XCONNECT"), std.mem.asBytes(&[5]u32{ named, 0, 2, 20, 0 })));
        var lb: [64]u8 = undefined;
        _ = try lineOf(&w, &lb);
        try f.waitSeq(w.conn.sent);
        try testing.expect(w.xim.state != .connect);
        for (before..f.count(2, null)) |i| try testing.expect(f.nth(2, null, @intCast(i)).?.card32(4) != named);
    }
}

test "xim: the server looked for: XIM_SERVERS must list it and someone own @server=; a change to XIM_SERVERS looks again" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try w.setImEnv(.{ .modifiers = "@im=test" });
    // Nobody interned it: no server, nothing more asked.
    try testing.expectEqual(null, try fi.nextTo(owner_window, &fi.seen_owner, 30));
    try testing.expectEqual(.idle, w.xim.state);
    try f.waitSeq(w.conn.sent);
    for (0..f.count(20, null)) |i| try testing.expect(f.nth(20, null, @intCast(i)).?.card32(8) != f.atom("XIM_SERVERS"));
    // Owned, but XIM_SERVERS doesn't list it.
    const a = f.intern("@server=test");
    f.setOwner(a, owner_window);
    f.setProperty(root, f.intern("XIM_SERVERS"), 4, 32, std.mem.asBytes(&@as(u32, a + 1000)), true);
    try testing.expectEqual(null, try fi.nextTo(owner_window, &fi.seen_owner, 30));
    // Listed and owned: _XIM_XCONNECT to the owner, from an InputOnly window.
    fi.serve(true);
    try fi.takeConnect();
    const cw = f.nth(1, null, -1).?;
    try testing.expectEqual(fi.comm, cw.card32(4));
    try testing.expectEqual(2, cw.card16(22)); // InputOnly
    try testing.expectEqual(.xconnect, w.xim.state);
}

test "xim: messages taken whole from a ClientMessage, _XIM_MOREDATA chunks or a property, in the order they came" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    try fi.focusIn();
    // A property (its read on its way), then a ClientMessage and chunks
    // behind it, in one read.
    var all: [64 * 32]u8 = undefined;
    var n: usize = 0;
    var mb: [600]u8 = undefined;
    var b: Body = .{};
    const long = "a commit too long for one message!";
    for ([_]struct { []const u8, How }{ .{ "one", .property }, .{ "two", .cm }, .{ long, .moredata } }) |x| {
        b = .{};
        const m = message(&mb, op.commit, fi.ids(&b).c16(2).c16(@intCast(x[0].len)).raw(x[0]).bytes());
        n += fi.encode(all[n..], m, x[1]).len;
    }
    f.send(all[0..n]);
    var lb: [512]u8 = undefined;
    try testing.expectEqualStrings("p:|null t:one p:|null t:two p:|null t:" ++ long, try lineOf(&w, &lb));
}

test "xim: the handshake: CONNECT, OPEN, ENCODING_NEGOTIATION and GET_IM_VALUES, CREATE_IC; long ones in our properties, a slot taken again once the IM deleted it" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    fi.serve(false);
    try w.setTextInput(caret);
    try w.setImEnv(.{ .modifiers = "@im=test", .lc_ctype = "en_US.UTF-8", .lang = "C" });
    try fi.takeConnect();
    fi.sendConnect();
    const c = try fi.expect(op.connect);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 2, 0, 0x6c, 0, 1, 0, 0, 0, 0, 0 }, c.bytes[0..c.len]);
    try testing.expectEqual(0, c.atom); // a ClientMessage
    // The IM's window watched for its end and our properties' deletes.
    const sel = f.nth(2, null, -1).?;
    try testing.expectEqual(im_window, sel.card32(4));
    try testing.expectEqual(1 << 17 | 1 << 22, sel.card32(12));
    fi.send(op.connect_reply, &.{ 1, 0, 0, 0 }, .cm);
    const o = try fi.expect(op.open);
    try testing.expectEqualStrings("en_US.UTF-8", o.bytes[5..][0..o.bytes[4]]);
    var ob: [256]u8 = undefined;
    fi.send(op.open_reply, xim.testOpenReply(&ob, fi.im_id), .moredata);
    const enc = try fi.takeAs(true); // its property kept: the slot stays taken
    try testing.expectEqual(op.encoding_negotiation, enc.major);
    try testing.expectEqual(f.atom("ZUI_XIM_0"), enc.atom);
    try testing.expectEqualStrings("\x05UTF-8\x0dCOMPOUND_TEXT", enc.bytes[8..28]);
    const q = try fi.expect(op.get_im_values);
    try testing.expectEqual(1, std.mem.readInt(u16, q.bytes[8..10], .little));
    var b: Body = .{};
    fi.send(op.encoding_negotiation_reply, b.c16(fi.im_id).c16(0).c16(0).c16(0).bytes(), .cm);
    fi.send(op.get_im_values_reply, xim.testStyles(&ob, fi.im_id, 1, &.{ nothing_style, pos_style }), .property);
    const ic = try fi.expect(op.create_ic);
    try testing.expectEqual(f.atom("ZUI_XIM_1"), ic.atom);
    var want: [64]u8 = undefined;
    try testing.expectEqualSlices(u8, xim.writeCreateIc(&want, fi.im_id, .{ .query_input_style = 1, .input_style = 2, .client_window = 3, .focus_window = 4, .preedit_attributes = 5, .spot_location = 6 }, pos_style, w.window, xim.spotOf(caret)), ic.bytes[0..ic.len]);
    var c2: Body = .{};
    fi.send(op.create_ic_reply, fi.ids(&c2).bytes(), .property);
    fi.sendMask(key_press | key_release, 0);
    try fi.until(struct {
        fn ready(x: *Window) bool {
            return x.xim.state == .ready;
        }
    }.ready);
    // Slot 0 deleted: the next long message takes it again.
    f.deleteProperty(im_window, enc.atom, true);
    f.send(&focusEv(&w, true));
    _ = try w.wait(100);
    try testing.expectEqual(op.set_ic_focus, (try fi.take()).major);
    f.send(&keyEv(&w, true, tk.a, 5));
    const fwd = try fi.expect(op.forward_event);
    try testing.expectEqual(f.atom("ZUI_XIM_0"), fwd.atom);
}

test "xim: setTextInput: the IC focused only with a caret and the keyboard focus; its spot sent as the caret moves, once" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    // A caret without the keyboard: the spot, no focus.
    try w.setTextInput(caret);
    var b: [32]u8 = undefined;
    const spot = try fi.expect(op.set_ic_values);
    try testing.expectEqualSlices(u8, xim.writeSetIcValues(&b, fi.im_id, fi.ic_id, .{ .preedit_attributes = 5, .spot_location = 6 }, xim.spotOf(caret)).?, spot.bytes[0..spot.len]);
    try fi.expectNothing();
    try testing.expect(!w.xim.focused());
    // The keyboard too: focused.
    f.send(&focusEv(&w, true));
    _ = try w.wait(100);
    _ = try fi.expect(op.set_ic_focus);
    try testing.expect(w.xim.focused());
    // The same caret: nothing; a moved one: its spot.
    try w.setTextInput(caret);
    try fi.expectNothing();
    try w.setTextInput(.{ .x = 50, .y = 40, .w = 2, .h = 16 });
    _ = try fi.expect(op.set_ic_values);
    // No caret: unfocused; the keyboard gone and back with no caret: nothing.
    try w.setTextInput(null);
    _ = try fi.expect(op.unset_ic_focus);
    f.send(&focusEv(&w, false));
    f.send(&focusEv(&w, true));
    _ = try w.wait(100);
    try fi.expectNothing();
    try w.setTextInput(caret);
    var x = try fi.take();
    if (x.major == op.set_ic_values) x = try fi.take();
    try testing.expectEqual(op.set_ic_focus, x.major);
    // The keyboard gone: unfocused.
    f.send(&focusEv(&w, false));
    _ = try w.wait(100);
    _ = try fi.expect(op.unset_ic_focus);
}

test "xim: keys: none forwarded before XIM_SET_EVENT_MASK; then those in it, a synchronous one waiting for SYNC_REPLY; given back they're the app's; a synchronous commit answered" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{ .mask = null });
    try fi.focusIn();
    var lb: [512]u8 = undefined;
    f.send(&keyEv(&w, true, tk.a, 10));
    try testing.expectEqualStrings("k+30 t:a", try lineOf(&w, &lb));
    try fi.expectNothing();
    f.send(&keyEv(&w, false, tk.a, 11));
    _ = try lineOf(&w, &lb);
    fi.sendMask(key_press | key_release, key_press);
    _ = try w.wait(100);
    // The press: synchronous, the IM has it; the release held behind it.
    const press = keyEv(&w, true, tk.a, 12);
    f.send(&press);
    const fwd = try fi.expect(op.forward_event);
    try testing.expectEqual(1, std.mem.readInt(u16, fwd.bytes[8..10], .little));
    try testing.expectEqualSlices(u8, press[4..], fwd.bytes[12 + 4 .. 44]);
    try testing.expectEqual(2, fwd.bytes[12]);
    f.send(&keyEv(&w, false, tk.a, 13));
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
    try fi.expectNothing();
    // Answered: the release goes, asynchronous, a SYNC after it.
    fi.sendIds(op.sync_reply);
    const rel = try fi.expect(op.forward_event);
    try testing.expectEqual(0, std.mem.readInt(u16, rel.bytes[8..10], .little));
    try testing.expectEqual(3, rel.bytes[12]);
    _ = try fi.expect(op.sync);
    fi.sendIds(op.sync_reply);
    // The press given back: the app's, a SYNC_REPLY for it.
    fi.sendForward(&press, true);
    try testing.expectEqualStrings("k+30 t:a", try lineOf(&w, &lb));
    _ = try fi.expect(op.sync_reply);
    // A synchronous commit: its text, then SYNC_REPLY.
    fi.sendCommit("x", true, .cm);
    try testing.expectEqualStrings("p:|null t:x", try lineOf(&w, &lb));
    _ = try fi.expect(op.sync_reply);
}

test "xim: two in one read keep their order: a key given back then SYNC_REPLY; a commit then a key back; a key and a commit; a key back for another window is nothing" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{ .mask = .{ key_press, key_press } });
    try fi.focusIn();
    var lb: [512]u8 = undefined;
    const a = keyEv(&w, true, tk.a, 20);
    const s = keyEv(&w, true, tk.q, 21);
    f.send(&a);
    _ = try fi.expect(op.forward_event);
    f.send(&s); // held behind a
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
    var all: [8 * 32]u8 = undefined;
    var mb: [128]u8 = undefined;
    var b: Body = .{};
    var n = fi.encode(&all, message(&mb, op.forward_event, fi.ids(&b).c16(1).c16(0).raw(&a).bytes()), .auto).len;
    b = .{};
    n += fi.encode(all[n..], message(&mb, op.sync_reply, fi.ids(&b).bytes()), .auto).len;
    f.send(all[0..n]);
    try testing.expectEqualStrings("k+30 t:a", try lineOf(&w, &lb));
    _ = try fi.expect(op.sync_reply); // for the given-back a
    const fs = try fi.expect(op.forward_event); // then s
    try testing.expectEqual(tk.q, fs.bytes[13]);
    // A commit for it, then s given back, in one read.
    b = .{};
    n = fi.encode(&all, message(&mb, op.commit, fi.ids(&b).c16(2).c16(3).raw("あ").bytes()), .auto).len;
    b = .{};
    n += fi.encode(all[n..], message(&mb, op.forward_event, fi.ids(&b).c16(0).c16(0).raw(&s).bytes()), .auto).len;
    b = .{};
    n += fi.encode(all[n..], message(&mb, op.sync_reply, fi.ids(&b).bytes()), .auto).len;
    f.send(all[0..n]);
    try testing.expectEqualStrings("p:|null t:あ k+16 t:q", try lineOf(&w, &lb));
    // A key from the server and a commit in one read: the key the IM's,
    // the commit's text the app's.
    const d = keyEv(&w, true, tk.e, 22);
    @memcpy(all[0..32], &d);
    b = .{};
    n = 32 + fi.encode(all[32..], message(&mb, op.commit, fi.ids(&b).c16(2).c16(1).raw("z").bytes()), .auto).len;
    f.send(all[0..n]);
    try testing.expectEqualStrings("p:|null t:z", try lineOf(&w, &lb));
    _ = try fi.expect(op.forward_event);
    fi.sendIds(op.sync_reply);
    // A key given back for another window: nothing.
    var other = keyEv(&w, true, tk.a, 23);
    std.mem.writeInt(u32, other[12..16], 0x777, .little);
    fi.sendForward(&other, false);
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
    // Unfocused with a key the IM has: the app's at once.
    f.send(&keyEv(&w, true, tk.one, 24));
    _ = try fi.expect(op.forward_event);
    try w.setTextInput(null);
    _ = try fi.expect(op.unset_ic_focus);
    try testing.expectEqualStrings("k+2 t:1", try lineOf(&w, &lb));
}

test "xim: the preedit: START answered, DRAW and CARET as preedit events (CARET answered), DONE clears it; a commit clears it first; COMPOUND_TEXT read" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{ .styles = &.{ pos_style, cb_style } });
    try fi.focusIn();
    var lb: [512]u8 = undefined;
    fi.sendIds(op.preedit_start);
    const r = try fi.expect(op.preedit_start_reply);
    try testing.expectEqual(-1, std.mem.readInt(i32, r.bytes[8..12], .little));
    fi.sendDraw(1, 0, 0, "にほ");
    try testing.expectEqualStrings("p:にほ|3", try lineOf(&w, &lb));
    var b: Body = .{};
    fi.send(op.preedit_caret, fi.ids(&b).c32(0).c32(9).c32(1).bytes(), .auto);
    try testing.expectEqualStrings("p:にほ|6", try lineOf(&w, &lb));
    const cr = try fi.expect(op.preedit_caret_reply);
    try testing.expectEqual(2, std.mem.readInt(u32, cr.bytes[8..12], .little));
    fi.sendDraw(2, 0, 2, "日本");
    try testing.expectEqualStrings("p:日本|6", try lineOf(&w, &lb));
    fi.sendCommit("日本", false, .auto);
    try testing.expectEqualStrings("p:|null t:日本", try lineOf(&w, &lb));
    fi.sendDraw(1, 0, 0, "x");
    _ = try lineOf(&w, &lb);
    fi.sendIds(op.preedit_done);
    try testing.expectEqualStrings("p:|null", try lineOf(&w, &lb));
    fi.sendIds(op.preedit_done);
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
    // Text with escapes is COMPOUND_TEXT, whatever was agreed.
    fi.sendCommit("caf\x1b-A\xe9\x1b%G日\x1b%@", false, .auto);
    try testing.expectEqualStrings("p:|null t:café日", try lineOf(&w, &lb));
}

test "xim: COMPOUND_TEXT agreed: commits and preedits read as it" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{ .index = 1, .styles = &.{nothing_style} });
    try fi.focusIn();
    var lb: [512]u8 = undefined;
    fi.sendDraw(1, 0, 0, "\xe9");
    try testing.expectEqualStrings("p:é|2", try lineOf(&w, &lb));
    fi.sendCommit("caf\xe9", false, .auto);
    try testing.expectEqualStrings("p:|null t:café", try lineOf(&w, &lb));
    // A keysym alone: its character.
    var b: Body = .{};
    fi.send(op.commit, fi.ids(&b).c16(4).c16(0).c32(0x6c3).bytes(), .auto); // Cyrillic_tse
    try testing.expectEqualStrings("p:|null t:ц", try lineOf(&w, &lb));
    b = .{};
    fi.send(op.commit, fi.ids(&b).c16(4).c16(0).c32(0xff0d).bytes(), .auto); // Return: nothing to type
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
}

test "xim: an IM that never answers: after answer_ms the keys are the app's in order, stalled until it says anything; a key given back that the app had dropped once, others not; a second hang and a kill lose none" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    try fi.focusIn();
    var lb: [512]u8 = undefined;
    const a = keyEv(&w, true, tk.a, 30);
    const t0 = Connection.now();
    f.send(&a);
    _ = try fi.expect(op.forward_event);
    _ = try fi.expect(op.sync);
    f.send(&keyEv(&w, true, tk.q, 31));
    _ = try fi.expect(op.forward_event);
    _ = try fi.expect(op.sync);
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
    // No answer: within answer_ms the wait wakes for it.
    var got: Got = .{};
    while (got.len == 0 and Connection.now() - t0 < 3 * xim.answer_ms) {
        _ = try w.wait(null);
        got = Got.of(&w);
    }
    try testing.expect(Connection.now() - t0 >= xim.answer_ms - 50);
    try testing.expectEqualStrings("k+30 t:a k+16 t:q", got.line(&lb));
    try testing.expect(!w.xim.focused());
    // Stalled: keys the app's at once.
    f.send(&keyEv(&w, true, tk.e, 32));
    try testing.expectEqualStrings("k+18 t:e", try lineOf(&w, &lb));
    try fi.expectNothing();
    f.send(&(keyEv(&w, false, tk.a, 32) ++ keyEv(&w, false, tk.q, 32)));
    try testing.expectEqualStrings("k-30 k-16", try lineOf(&w, &lb));
    // A late a given back: dropped, once; but the IM spoke: keys go to it.
    fi.sendForward(&a, false);
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
    try testing.expect(w.xim.focused());
    // Its own keys, at CurrentTime or earlier than those it kept, the app's.
    // (Each let go too, so nothing repeats.)
    fi.sendForward(&keyEv(&w, true, tk.e, 0), false);
    fi.sendForward(&keyEv(&w, false, tk.e, 0), false);
    try testing.expectEqualStrings("k+18 t:e k-18", try lineOf(&w, &lb));
    fi.sendForward(&keyEv(&w, true, tk.q, 5), false);
    fi.sendForward(&keyEv(&w, false, tk.q, 5), false);
    try testing.expectEqualStrings("k+16 t:q k-16", try lineOf(&w, &lb));
    fi.sendForward(&a, false);
    fi.sendForward(&keyEv(&w, false, tk.a, 5), false);
    try testing.expectEqualStrings("k+30 t:a k-30", try lineOf(&w, &lb));
    // A second hang: no probe since the first went unanswered, but the
    // key still the app's after answer_ms.
    const t1 = Connection.now();
    f.send(&keyEv(&w, true, tk.one, 33));
    _ = try fi.expect(op.forward_event);
    got = .{};
    while (got.len == 0 and Connection.now() - t1 < 3 * xim.answer_ms) {
        _ = try w.wait(null);
        got = Got.of(&w);
    }
    try testing.expect(Connection.now() - t1 >= xim.answer_ms - 50);
    try testing.expectEqualStrings("k+2 t:1", got.line(&lb));
    // It speaks again, then dies with a key: the key the app's.
    fi.sendIds(op.sync_reply);
    _ = try lineOf(&w, &lb);
    try testing.expect(w.xim.focused());
    // A key it takes into text: done with once it says anything, never
    // the app's too.
    f.send(&keyEv(&w, true, tk.e, 35));
    _ = try fi.expect(op.forward_event);
    fi.sendCommit("x", false, .cm);
    try testing.expectEqualStrings("p:|null t:x", try lineOf(&w, &lb));
    const t2 = Connection.now();
    while (Connection.now() - t2 < xim.answer_ms + 200) _ = try w.wait(50);
    try testing.expectEqualStrings("", Got.of(&w).line(&lb));
    f.send(&keyEv(&w, false, tk.one, 34));
    _ = try fi.expect(op.forward_event);
    var destroy: [32]u8 = @splat(0);
    destroy[0] = 17;
    std.mem.writeInt(u32, destroy[4..8], im_window, .little);
    std.mem.writeInt(u32, destroy[8..12], im_window, .little);
    f.send(&destroy);
    try testing.expectEqualStrings("k-2", try lineOf(&w, &lb));
}

test "xim: an answer for a key the app was given doesn't end a later key's wait" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{ .mask = .{ key_press, key_press } });
    try fi.focusIn();
    var lb: [512]u8 = undefined;
    f.send(&keyEv(&w, true, tk.a, 80));
    _ = try fi.expect(op.forward_event);
    const t0 = Connection.now();
    var got: Got = .{};
    while (got.len == 0 and Connection.now() - t0 < 3 * xim.answer_ms) {
        _ = try w.wait(null);
        got = Got.of(&w);
    }
    try testing.expectEqualStrings("k+30 t:a", got.line(&lb));
    // It speaks again; q goes, e waits behind it.
    fi.sendCommit("", false, .cm);
    _ = try lineOf(&w, &lb);
    f.send(&keyEv(&w, true, tk.q, 81));
    _ = try fi.expect(op.forward_event);
    f.send(&keyEv(&w, true, tk.e, 82));
    try fi.expectNothing();
    // a's late answer: e still waits; q's: e goes.
    fi.sendIds(op.sync_reply);
    try fi.expectNothing();
    fi.sendIds(op.sync_reply);
    _ = try fi.expect(op.forward_event);
}

test "xim: a reply to a locating request that's cut short: idle; a late BadWindow for our old window quiet" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    const old = w.xim.comm;
    // A message that doesn't read: left, and looked for again.
    try w.xim.message(w.imCtx(), &.{ 1, 2 });
    try testing.expectEqual(.locate, w.xim.state);
    var e: [32]u8 = @splat(0);
    e[1] = 3;
    std.mem.writeInt(u32, e[4..8], old, .little);
    try testing.expect(try w.xim.failed(w.imCtx(), 0, &e));
    // A short reply to its InternAtom.
    try testing.expect(w.xim.ask != 0);
    try testing.expect(try w.xim.reply(w.imCtx(), w.xim.ask, &@as([8]u8, @splat(1))));
    try testing.expectEqual(.idle, w.xim.state);
}

test "xim: a key the mask leaves out waits behind one the IM has: a release never overtakes its press" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{ .mask = .{ key_press, 0 } });
    try fi.focusIn();
    var lb: [512]u8 = undefined;
    const a = keyEv(&w, true, tk.a, 40);
    f.send(&a);
    _ = try fi.expect(op.forward_event);
    _ = try fi.expect(op.sync);
    f.send(&keyEv(&w, false, tk.a, 41));
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
    fi.sendForward(&a, false);
    fi.sendIds(op.sync_reply);
    try testing.expectEqualStrings("k+30 t:a k-30", try lineOf(&w, &lb));
}

test "xim: XIM_ERROR answers what it comes in turn for: a key's wait ended, a spot refused not sent again; another IC's nothing" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{ .mask = .{ key_press | key_release, key_press } });
    try fi.focusIn();
    // The spot set by focusIn answered.
    fi.sendIds(op.set_ic_values_reply);
    var lb: [512]u8 = undefined;
    f.send(&keyEv(&w, true, tk.a, 50));
    _ = try fi.expect(op.forward_event);
    f.send(&keyEv(&w, false, tk.a, 51));
    try fi.expectNothing();
    // Another IC's error: nothing; ours ends the press's wait.
    fi.ic_id = 9;
    fi.sendError();
    fi.ic_id = 3;
    try fi.expectNothing();
    fi.sendError();
    _ = try fi.expect(op.forward_event);
    _ = try fi.expect(op.sync);
    fi.sendIds(op.sync_reply);
    // The spot still sent; refused, not again.
    try w.setTextInput(.{ .x = 70, .y = 40, .w = 2, .h = 16 });
    _ = try fi.expect(op.set_ic_values);
    fi.sendError();
    _ = try lineOf(&w, &lb);
    try w.setTextInput(.{ .x = 90, .y = 40, .w = 2, .h = 16 });
    try fi.expectNothing();
}

test "xim: XIM_SERVERS changing during a handshake that then gives up: looked for again" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    fi.serve(false);
    try w.setImEnv(.{ .modifiers = "@im=test" });
    try fi.takeConnect();
    fi.serve(true); // changed while connecting
    _ = try w.wait(50);
    // Another transport: given up, then looked for again.
    fi.f.send(&fi.cm(32, f.atom("_XIM_XCONNECT"), std.mem.asBytes(&[5]u32{ im_window, 1, 0, 20, 0 })));
    try fi.takeConnect();
}

test "xim: a key given back takes its own modifiers, then the keyboard's are as they were" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{ .mask = .{ key_press, 0 } });
    try fi.focusIn();
    var lb: [512]u8 = undefined;
    var a = keyEv(&w, true, tk.a, 60);
    std.mem.writeInt(u16, a[28..30], 1, .little); // Shift
    f.send(&a);
    _ = try fi.expect(op.forward_event);
    w.keys.mods = 0; // Shift let go meanwhile (XKB's StateNotify)
    fi.sendForward(&a, false);
    try testing.expectEqualStrings("k+30 t:A", try lineOf(&w, &lb));
    try testing.expectEqual(0, w.keys.mods);
}

test "xim: XIM_SET_EVENT_MASK for the whole IM before the IC is made counts for it" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{ .mask = null, .early_mask = .{ key_press, 0 } });
    try fi.focusIn();
    f.send(&keyEv(&w, true, tk.a, 70));
    _ = try fi.expect(op.forward_event);
}

test "xim: a refused property frees its slot" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    f.refuseProperty(f.atom("ZUI_XIM_0"));
    try f.waitSeq(w.conn.sent);
    const before = f.count(18, null);
    // Never deleted by the IM: only refusals free a slot.
    for (0..slots_plus) |i| {
        try w.setTextInput(.{ .x = @floatFromInt(100 + i), .y = 40, .w = 2, .h = 16 });
        for (0..10) |_| _ = try w.wait(5);
    }
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(slots_plus, f.count(18, null) - before);
}

const slots_plus = xim.slots + 2;

test "xim: the IM gone: DestroyNotify (not another client's) or BadWindow: the preedit cleared, keys the app's, connected anew with the caret kept; XIM_SERVERS changing looks again after max_retries" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    try fi.focusIn();
    var lb: [512]u8 = undefined;
    fi.sendDraw(1, 0, 0, "x");
    _ = try lineOf(&w, &lb);
    var destroy: [32]u8 = @splat(0);
    destroy[0] = 17 | 0x80; // sent by another client: nothing
    std.mem.writeInt(u32, destroy[4..8], im_window, .little);
    std.mem.writeInt(u32, destroy[8..12], im_window, .little);
    f.send(&destroy);
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
    try testing.expectEqual(.ready, w.xim.state);
    destroy[0] = 17;
    f.send(&destroy);
    try testing.expectEqualStrings("p:|null", try lineOf(&w, &lb));
    try testing.expect(!w.xim.focused());
    // Looked for again: the same server answers; the caret kept.
    try fi.handshake(.{ .serve = false });
    while (true) if ((try fi.take()).major == op.set_ic_focus) break;
    try testing.expect(w.xim.focused());
    // Its window gone under a forward: BadWindow, the key the app's.
    f.goneWindow(im_window);
    f.send(&keyEv(&w, true, tk.a, 40));
    try testing.expectEqualStrings("k+30 t:a", try lineOf(&w, &lb));
    try testing.expect(w.xim.state != .ready);
}

test "xim: a server sending what doesn't read is left, at most max_retries times in a row; a change to XIM_SERVERS looks again" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    fi.serve(false);
    try w.setImEnv(.{ .modifiers = "@im=test" });
    const bad = fi.cm(8, f.atom("_XIM_PROTOCOL"), &([_]u8{ 2, 0, 0xff, 0xff } ++ @as([16]u8, @splat(0))));
    for (0..xim.max_retries - 1) |_| {
        try fi.takeConnect();
        fi.sendConnect();
        _ = try fi.expect(op.connect);
        fi.f.send(&bad);
        _ = try fi.expect(op.disconnect);
    }
    // One that works starts the count again.
    try fi.handshake(.{ .serve = false });
    fi.f.send(&fi.cm(8, f.atom("_XIM_PROTOCOL"), &bad[12..32].*));
    _ = try fi.expect(op.disconnect);
    for (0..xim.max_retries - 1) |_| {
        try fi.takeConnect();
        fi.sendConnect();
        _ = try fi.expect(op.connect);
        fi.f.send(&bad);
        _ = try fi.expect(op.disconnect);
    }
    try testing.expectEqual(null, try fi.nextTo(owner_window, &fi.seen_owner, 30));
    try testing.expectEqual(.idle, w.xim.state);
    fi.serve(true);
    try fi.takeConnect();
}

test "xim: strangers: ClientMessages to other windows, before connecting or of other types; another IM's or IC's ids; a SYNC_REPLY nothing waits for; a button given back" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    fi.serve(false);
    try w.setImEnv(.{ .modifiers = "@im=test" });
    try fi.takeConnect();
    // A protocol message before the IM said its window; an XCONNECT to
    // the app's window.
    var mb: [64]u8 = undefined;
    var all: [4 * 32]u8 = undefined;
    _ = fi.encode(&all, message(&mb, op.connect_reply, &.{ 1, 0, 0, 0 }), .cm);
    f.send(all[0..32]);
    var x = fi.cm(32, f.atom("_XIM_XCONNECT"), std.mem.asBytes(&[5]u32{ 0x600099, 0, 0, 0, 0 }));
    std.mem.writeInt(u32, x[4..8], w.window, .little);
    f.send(&x);
    _ = try w.wait(50);
    try testing.expectEqual(.xconnect, w.xim.state);
    try fi.handshake(.{ .serve = false, .xconnect_taken = true });
    try fi.focusIn();
    var lb: [512]u8 = undefined;
    fi.ic_id = 9;
    fi.sendCommit("no", false, .auto);
    fi.ic_id = 3;
    fi.im_id = 8;
    fi.sendCommit("no", false, .auto);
    fi.im_id = 7;
    fi.sendIds(op.sync_reply);
    var button = keyEv(&w, true, tk.a, 50);
    button[0] = 4;
    fi.sendForward(&button, false);
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
    try testing.expectEqual(.ready, w.xim.state);
    fi.sendCommit("yes", false, .auto);
    try testing.expectEqualStrings("p:|null t:yes", try lineOf(&w, &lb));
    // More than it may wait behind a property read, in one read: left.
    var many: [72 * 32]u8 = undefined;
    var n: usize = 0;
    var b: Body = .{};
    const ids = fi.ids(&b).bytes();
    n += fi.encode(many[n..], message(&mb, op.sync_reply, ids), .property).len;
    for (0..70) |_| n += fi.encode(many[n..], message(&mb, op.sync_reply, ids), .cm).len;
    f.send(many[0..n]);
    _ = try lineOf(&w, &lb);
    try testing.expect(w.xim.state != .ready);
}

/// After a hostile message: still connected, or left and looking for it
/// again (or not), with no key kept from the app.
fn expectSettled(w: *const Window) !void {
    try testing.expectEqual(0, w.xim.keys_len);
    switch (w.xim.state) {
        .ready, .idle, .locate, .servers, .owner, .xconnect => {},
        else => |s| {
            std.debug.print("left in {t}\n", .{s});
            return error.TestUnexpected;
        },
    }
}

test "xim: hostile messages: every prefix and byte flip of each, never a panic; one past max_message or a property longer than it said" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    try fi.focusIn();
    const ready = w.xim;
    var mb: [256]u8 = undefined;
    var ob: [256]u8 = undefined;
    var b: Body = .{};
    var list: [12][]const u8 = undefined;
    var bodies: [12][256]u8 = undefined;
    var n: usize = 0;
    for ([_]struct { u8, []const u8 }{
        .{ op.commit, fi.ids(&b).c16(6).c16(0).c32(0x61).c16(2).raw("hi").bytes() },
        .{ op.preedit_draw, blk: {
            b = .{};
            break :blk fi.ids(&b).c32(1).c32(0).c32(0).c32(0).c16(2).raw("ab").c16(0).c16(0).bytes();
        } },
        .{ op.preedit_caret, blk: {
            b = .{};
            break :blk fi.ids(&b).c32(1).c32(10).c32(1).bytes();
        } },
        .{ op.set_event_mask, blk: {
            b = .{};
            break :blk fi.ids(&b).c32(3).c32(1).bytes();
        } },
        .{ op.forward_event, blk: {
            b = .{};
            const k = keyEv(&w, true, tk.a, 1);
            break :blk fi.ids(&b).c16(1).c16(0).raw(&k).bytes();
        } },
        .{ op.open_reply, xim.testOpenReply(&ob, 7) },
        .{ op.get_im_values_reply, xim.testStyles(&ob, 7, 1, &.{pos_style}) },
        .{ op.@"error", blk: {
            b = .{};
            break :blk fi.ids(&b).c16(3).c16(1).c16(2).c16(0).raw("no").bytes();
        } },
    }) |x| {
        const m = message(&mb, x[0], x[1]);
        @memcpy(bodies[n][0..m.len], m);
        list[n] = bodies[n][0..m.len];
        n += 1;
    }
    const cx = w.imCtx();
    for (list[0..n]) |m| {
        for (0..m.len + 1) |cut| {
            w.xim = ready;
            try w.xim.message(cx, m[0..cut]);
            try drain(&w);
            try expectSettled(&w);
        }
        for (0..m.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |flip| {
            var copy = bodies[0];
            @memcpy(copy[0..m.len], m);
            copy[i] ^= flip;
            w.xim = ready;
            try w.xim.message(cx, copy[0..m.len]);
            try drain(&w);
            try expectSettled(&w);
        };
    }
    w.xim = ready;
    for (0..50) |_| _ = try w.wait(2);
    while (w.nextEvent()) |_| {}
    try f.waitSeq(w.conn.sent);
    f.forget();
    // Chunks past max_message: left.
    var chunk = fi.cm(8, f.atom("_XIM_MOREDATA"), &@as([20]u8, @splat(0xaa)));
    for (0..xim.max_message / 20 + 2) |i| {
        f.send(&chunk);
        if (i % 64 == 0) _ = try w.wait(0);
    }
    for (0..50) |_| _ = try w.wait(5);
    try testing.expect(w.xim.state != .ready);
    _ = try fi.expect(op.disconnect);
    // Connected again: a property longer than its message said is read
    // to what it said.
    try fi.handshake(.{ .serve = false });
    while (true) if ((try fi.take()).major == op.set_ic_focus) break;
    b = .{};
    const m = message(&mb, op.commit, fi.ids(&b).c16(2).c16(4).raw("abcd").bytes());
    var longer: [64]u8 = undefined;
    @memcpy(longer[0..m.len], m);
    @memcpy(longer[m.len..][0..8], "JUNKJUNK");
    const a = f.intern("IM_LONG");
    f.setProperty(fi.comm, a, 31, 8, longer[0 .. m.len + 8], false);
    f.send(&fi.cm(32, f.atom("_XIM_PROTOCOL"), std.mem.asBytes(&[5]u32{ @intCast(m.len), a, 0, 0, 0 })));
    var lb: [256]u8 = undefined;
    try testing.expectEqualStrings("p:|null t:abcd", try lineOf(&w, &lb));
    try testing.expectEqual(.ready, w.xim.state);
    // A message the property holds whole but the length cuts: it
    // doesn't read, nothing typed.
    b = .{};
    const cut = message(&mb, op.commit, fi.ids(&b).c16(2).c16(12).raw("abcdJUNKJUNK").bytes());
    f.setProperty(fi.comm, a, 31, 8, cut, false);
    f.send(&fi.cm(32, f.atom("_XIM_PROTOCOL"), std.mem.asBytes(&[5]u32{ @intCast(cut.len - 8), a, 0, 0, 0 })));
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
    try testing.expect(w.xim.state != .ready);
}

test "xim: a server that never finishes the handshake is left after setup_ms, its window destroyed; keys the app's meanwhile" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    fi.serve(false);
    try w.setImEnv(.{ .modifiers = "@im=test" });
    try fi.takeConnect();
    const first = fi.comm;
    // Before XIM_CONNECT is sent: its deadline later.
    const t0 = Connection.now();
    fi.sendConnect();
    _ = try fi.expect(op.connect);
    var lb: [256]u8 = undefined;
    f.send(&keyEv(&w, true, tk.a, 60));
    try testing.expectEqualStrings("k+30 t:a", try lineOf(&w, &lb));
    while (fi.comm == first and Connection.now() - t0 < 3 * xim.setup_ms) {
        _ = try w.wait(null);
        if (try fi.nextTo(owner_window, &fi.seen_owner, 1)) |r| fi.comm = r.card32(24);
    }
    try testing.expect(Connection.now() - t0 >= xim.setup_ms - 50);
    try testing.expect(fi.comm != first);
    try f.waitSeq(w.conn.sent);
    const dw = f.nth(4, null, -1).?; // DestroyWindow
    try testing.expectEqual(first, dw.card32(4));
}

test "xim: the out buffer full: a key the app's at once; a message and its property go together or not at all, later when there's room" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    try fi.focusIn();
    try f.waitSeq(w.conn.sent);
    const limit = w.conn.out_limit;
    f.pause(true);
    w.conn.out_limit = w.conn.queued() + 60;
    var lb: [256]u8 = undefined;
    f.send(&keyEv(&w, true, tk.a, 70));
    _ = try w.wait(100);
    try testing.expectEqualStrings("k+30 t:a", Got.of(&w).line(&lb));
    const props = f.count(18, null);
    const sends = f.count(25, null);
    try w.setTextInput(.{ .x = 90, .y = 40, .w = 2, .h = 16 });
    _ = try w.wait(10);
    try testing.expectEqual(props, f.count(18, null));
    try testing.expectEqual(sends, f.count(25, null));
    w.conn.out_limit = limit;
    f.pause(false);
    _ = try w.wait(10);
    _ = try fi.expect(op.set_ic_values);
}

test "xim: out of memory starting: XIM off, keys as they are; never a leak" {
    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        const c = Connection.open(fa.allocator(), f.takeClient(), null, 0, 1000) catch continue;
        var w = Window.open(fa.allocator(), c, "t") catch continue;
        f.flusher = w.conn;
        defer w.close();
        try w.setImEnv(.{ .modifiers = "@im=test" });
        if (!fa.has_induced_failure) {
            try testing.expect(w.xim.state != .off);
            break;
        }
        if (w.xim.state == .off) {
            try testing.expectEqual(false, w.xim.focused());
        }
    }
}

test "xim: while the IC has focus the server's repeats go through the IM and zui's repeat is off; back once it isn't" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    try testing.expect(w.keys.rate > 0);
    try fi.focusIn();
    try testing.expectEqual(0, w.keys.rate);
    const a1 = keyEv(&w, true, tk.a, 80);
    const a2 = keyEv(&w, true, tk.a, 81); // the server's repeat
    f.send(&a1);
    _ = try fi.expect(op.forward_event);
    _ = try fi.expect(op.sync);
    f.send(&a2);
    _ = try fi.expect(op.forward_event);
    _ = try fi.expect(op.sync);
    fi.sendIds(op.sync_reply);
    fi.sendIds(op.sync_reply);
    fi.sendForward(&a1, false);
    fi.sendForward(&a2, false);
    var lb: [256]u8 = undefined;
    try testing.expectEqualStrings("k+30 t:a k+30 t:a", try lineOf(&w, &lb));
    try w.setTextInput(null);
    try testing.expect(w.keys.rate > 0);
}

test "xim: close with a key forwarded: XIM_DISCONNECT and the comm window destroyed, nothing waited for" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{ .mask = .{ key_press, key_press } });
    try fi.focusIn();
    f.send(&keyEv(&w, true, tk.a, 90));
    _ = try fi.expect(op.forward_event);
    const comm = fi.comm;
    const t0 = Connection.now();
    f.flusher = null;
    w.close();
    try testing.expect(Connection.now() - t0 < 100);
    try f.waitCount(4, null, 1);
    var found = false;
    for (0..f.count(4, null)) |i| found = found or f.nth(4, null, @intCast(i)).?.card32(4) == comm;
    try testing.expect(found);
    // XIM_DISCONNECT before it.
    const last = f.nth(25, null, -1).?;
    try testing.expectEqual(im_window, last.card32(4));
    try testing.expectEqual(op.disconnect, last.bytes[24]);
}

test "xim: Ui.run: 日本 committed in UTF-8 reaches the app as text; the caret it set goes as the IC's spot" {
    const Ui = @import("../../core/Ui.zig");
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fi: *FakeIm,
        frames: usize = 0,
        typed: bool = false,
        spot: ?[2]i16 = null,
        committed: bool = false,
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            app.frames += 1;
            fr.text_area = .{ .x = 12, .y = 8, .w = 1, .h = 20 };
            for (fr.events) |e| if (e == .text and std.mem.eql(u8, e.text.slice(), "日本")) {
                app.typed = true;
            };
            if (app.frames == 1) app.fi.f.send(&focusEv(app.fi.w, true));
            if (!app.committed) if (try app.fi.tryTake(false, 1)) |t| {
                if (t.major == op.set_ic_values) app.spot = .{ std.mem.readInt(i16, t.bytes[20..22], .little), std.mem.readInt(i16, t.bytes[22..24], .little) };
                if (t.major == op.set_ic_focus) {
                    app.committed = true;
                    app.fi.sendCommit("日本", false, .property);
                }
            };
            if (app.typed or app.frames > 300) fr.closeWindow();
            fr.redrawIn(5);
        }
    };
    var app: App = .{ .fi = &fi };
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.typed);
    try testing.expectEqual([2]i16{ 12, 28 }, app.spot.?);
}

test "xim: review of #938: a key the IM gave back, its answer never coming, isn't the app's twice" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    try fi.focusIn();
    var lb: [512]u8 = undefined;
    const a = keyEv(&w, true, tk.a, 30);
    f.send(&a);
    _ = try fi.expect(op.forward_event);
    _ = try fi.expect(op.sync);
    fi.sendForward(&a, false);
    try testing.expectEqualStrings("k+30 t:a", try lineOf(&w, &lb));
    // No SYNC_REPLY: past answer_ms nothing more.
    const t0 = Connection.now();
    while (Connection.now() - t0 < xim.answer_ms + 200) _ = try w.wait(50);
    try testing.expectEqualStrings("", Got.of(&w).line(&lb));
}

test "xim: review of #938: the longest locale's XIM_OPEN goes in a property" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    fi.serve(false);
    const long = "en_US.UTF-8@xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    comptime std.debug.assert(long.len == xim.max_locale);
    try w.setImEnv(.{ .modifiers = "@im=test", .lang = long });
    try fi.takeConnect();
    fi.sendConnect();
    _ = try fi.expect(op.connect);
    fi.send(op.connect_reply, &.{ 1, 0, 0, 0 }, .cm);
    const o = try fi.expect(op.open);
    try testing.expectEqualStrings(long, o.bytes[5..][0..o.bytes[4]]);
}

test "xim: review of #938: a key the IM answers with XIM_ERROR is the app's, once" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    try fi.focusIn();
    fi.sendIds(op.set_ic_values_reply);
    var lb: [512]u8 = undefined;
    const a = keyEv(&w, true, tk.a, 40);
    f.send(&a);
    _ = try fi.expect(op.forward_event);
    _ = try fi.expect(op.sync);
    fi.sendError();
    try testing.expectEqualStrings("k+30 t:a", try lineOf(&w, &lb));
    // Given back after all: not the app's again.
    fi.sendForward(&a, false);
    _ = try w.wait(50);
    try testing.expectEqualStrings("", Got.of(&w).line(&lb));
}

test "xim: #929: a second window has an IM connection of its own: its handshake, its IC focused with its keyboard focus, its keys forwarded and given back to it" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    const o = try w.openWindow("Two", 40, 30);
    defer o.close();
    try testing.expect(o.xim.state != .off); // started as the first's
    var fo: FakeIm = .{ .f = f, .w = o, .seen_owner = fi.seen_owner, .seen_im = fi.seen_im, .im_id = 8, .ic_id = 4 };
    try fo.handshake(.{ .serve = false });
    try testing.expect(fo.comm != fi.comm);
    try fo.focusIn();
    try testing.expect(o.xim.focused() and !w.xim.focused());
    var lb: [256]u8 = undefined;
    const press = keyEv(o, true, tk.a, 10);
    f.send(&press);
    const fwd = try fo.expect(op.forward_event);
    try testing.expectEqual(8, std.mem.readInt(u16, fwd.bytes[4..6], .little)); // its own IM
    try testing.expectEqualStrings("", try lineOf(o, &lb));
    fo.sendForward(&press, false);
    try testing.expectEqualStrings("k+30 t:a", try lineOf(o, &lb));
    try testing.expectEqualStrings("", try lineOf(&w, &lb));
    // A commit to it.
    fo.sendCommit("x", false, .cm);
    try testing.expectEqualStrings("p:|null t:x", try lineOf(o, &lb));
}

test "xim: #929 review: the first window retired, a window opened after it has an IM connection of its own" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    w.retire();
    try testing.expectEqual(.off, w.xim.state);
    _ = try fi.expect(op.disconnect);
    const o = try w.openWindow("Two", 40, 30);
    defer o.close();
    try testing.expect(o.xim.state != .off); // started on the first's server
    var fo: FakeIm = .{ .f = f, .w = o, .seen_owner = fi.seen_owner, .seen_im = fi.seen_im, .im_id = 8, .ic_id = 4 };
    try fo.handshake(.{ .serve = false });
}

test "xim: #929 review: a BadWindow naming the IM server's owner is every window's: each leaves it" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fi: FakeIm = .{ .f = f, .w = &w };
    try fi.handshake(.{});
    const o = try w.openWindow("Two", 40, 30);
    defer o.close();
    var fo: FakeIm = .{ .f = f, .w = o, .seen_owner = fi.seen_owner, .seen_im = fi.seen_im, .im_id = 8, .ic_id = 4 };
    try fo.handshake(.{ .serve = false });
    var e: [32]u8 = @splat(0);
    e[1] = 3; // BadWindow
    std.mem.writeInt(u32, e[4..8], owner_window, .little);
    e[10] = 25; // SendEvent
    f.send(&e);
    _ = try w.wait(100);
    try testing.expect(w.xim.state != .ready);
    try testing.expect(o.xim.state != .ready);
}
