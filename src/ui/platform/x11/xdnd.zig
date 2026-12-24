// SPDX-License-Identifier: MIT

//! #933: drag and drop between X clients, XDND version 5
//! (https://freedesktop.org/wiki/Specifications/XDND/, read from the
//! spec as it stands; GTK's and Qt's sources agree with it): the
//! messages (ClientMessages of format 32, `parse` and `message`), the
//! properties (XdndAware, XdndProxy, XdndTypeList) and what zui makes
//! of them: the kinds a drag offers (`Kinds`), the action a drag out
//! asks for from the modifiers held (`chooseAction`), how a drag out
//! ended (`ending`). `Window.zig` drives both directions: a target's
//! XdndEnter, XdndPosition, XdndLeave and XdndDrop answered with
//! XdndStatus and XdndFinished, the data read through XdndSelection
//! (`selection.zig`); a source's target found under the pointer, the
//! same messages sent to it, XdndSelection served.
//!
//! What a peer sends is untrusted: every message's format and type
//! checked, versions bounded (`min_version` to `version`), type lists at
//! most `max_types` atoms of ATOM/32, None left out.
//!
//! XDND has no sender check: any client can SendEvent any message to a
//! window. zui takes a Status or Finished only from the window it sent
//! to, for its own drag (a Finished only after its Drop), holds the
//! action named to what the drag allows (`allowedAction`: a spoofed
//! move never deletes what was only lent as a copy), and gives up
//! XdndSelection and its copy as the drag ends; a client faking an
//! early Finished can still end a drag, which is as far as the protocol
//! lets a source hold it.
//!
//! Portable: no syscalls, so its tests run everywhere.

const std = @import("std");
const wire = @import("wire.zig");
const atom_names = @import("atoms.zig");
const Event = @import("../event.zig").Event;
const Mods = @import("../key.zig").Mods;

/// The version zui speaks (XdndAware's value), and the oldest it takes
/// (before 3 the messages differ: no XdndTypeList, no time).
pub const version = 5;
pub const min_version = 3;
/// The most types a drag's offer is read as.
pub const max_types = 64;
/// How deep a drag out looks for its target under the pointer (the
/// root's child, a window manager's frame, the client's window...).
pub const max_depth = 8;
/// How long a drag out waits for a target's XdndStatus, and after its
/// drop for XdndFinished (ms).
pub const status_timeout_ms = 1000;
pub const finish_timeout_ms = 5000;
/// How long a drag over one of the app's windows lasts after the
/// pointer's ungrab Enter (its source let go of the pointer) without an
/// XdndDrop (ms): GTK ungrabs before it sends the drop; a source that
/// died sends neither.
pub const ungrab_timeout_ms = 300;

/// The source starts a drag over `target`: its version and its first
/// three types (`more`: the rest in its XdndTypeList).
pub const Enter = struct { source: u32, target: u32, version: u32, more: bool, types: [3]u32 };
/// The pointer at `x`, `y` on the root, at `time`, asking `action`.
pub const Position = struct { source: u32, target: u32, x: u16, y: u16, time: u32, action: u32 };
/// The target's answer (`to` the source): it would take the drop as
/// `action` (None when it wouldn't).
pub const Status = struct { target: u32, to: u32, accept: bool, action: u32 };
/// Dropped at `time`.
pub const Drop = struct { source: u32, target: u32, time: u32 };
/// The target is done with the drop (version 5: whether it took it, and
/// as what).
pub const Finished = struct { target: u32, to: u32, accepted: bool, action: u32 };

/// One XDND message.
pub const Message = union(enum) {
    enter: Enter,
    position: Position,
    status: Status,
    leave: struct { source: u32, target: u32 },
    drop: Drop,
    finished: Finished,
};

fn card32(b: *const [32]u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// The XDND message `b` (a ClientMessage, the server's or another
/// client's SendEvent) is; null for another ClientMessage or one not of
/// format 32.
pub fn parse(b: *const [32]u8, a: *const atom_names.Atoms) ?Message {
    if (b[0] & 0x7f != 33 or b[1] != 32) return null;
    const window = card32(b, 4);
    const t = card32(b, 8);
    var l: [5]u32 = undefined;
    for (&l, 0..) |*x, i| x.* = card32(b, 12 + 4 * i);
    if (t == a.xdnd_enter) return .{ .enter = .{ .source = l[0], .target = window, .version = l[1] >> 24, .more = l[1] & 1 != 0, .types = l[2..5].* } };
    if (t == a.xdnd_position) return .{ .position = .{ .source = l[0], .target = window, .x = @truncate(l[2] >> 16), .y = @truncate(l[2]), .time = l[3], .action = l[4] } };
    if (t == a.xdnd_status) return .{ .status = .{ .target = l[0], .to = window, .accept = l[1] & 1 != 0, .action = l[4] } };
    if (t == a.xdnd_leave) return .{ .leave = .{ .source = l[0], .target = window } };
    if (t == a.xdnd_drop) return .{ .drop = .{ .source = l[0], .target = window, .time = l[2] } };
    if (t == a.xdnd_finished) return .{ .finished = .{ .target = l[0], .to = window, .accepted = l[1] & 1 != 0, .action = l[2] } };
    return null;
}

/// SendEvent of an XDND message to `dest` (no event mask: to the
/// client that made the window, as the spec asks), its window field
/// `window`, of `type` with `data`.
pub fn message(buf: *[44]u8, dest: u32, window: u32, @"type": u32, data: [5]u32) []const u8 {
    var ev: [32]u8 = @splat(0);
    ev[0] = 33; // ClientMessage
    ev[1] = 32;
    std.mem.writeInt(u32, ev[4..8], window, .little);
    std.mem.writeInt(u32, ev[8..12], @"type", .little);
    for (data, 0..) |x, i| std.mem.writeInt(u32, ev[12 + 4 * i ..][0..4], x, .little);
    var w = wire.Writer.begin(buf, 25, 0); // SendEvent, propagate no
    w.card32(dest);
    w.card32(0); // no event mask
    w.bytes(&ev);
    return w.finish(11) catch unreachable;
}

/// TranslateCoordinates of `x`, `y` on `src` into `dst`: where the
/// point is in `dst`, and `dst`'s child holding it (a drag out's look for
/// its target, a drop's place in the window).
pub fn translate(buf: *[16]u8, src: u32, dst: u32, x: i32, y: i32) []const u8 {
    var w = wire.Writer.begin(buf, 40, 0);
    w.card32(src);
    w.card32(dst);
    w.int16(@intCast(std.math.clamp(x, -32768, 32767)));
    w.int16(@intCast(std.math.clamp(y, -32768, 32767)));
    return w.finish(4) catch unreachable;
}

/// A TranslateCoordinates reply: the child (0: none) and the point in
/// the window; null when it's short or on another screen.
pub fn translated(reply: []const u8) ?struct { child: u32, x: i16, y: i16 } {
    if (reply.len < 32 or reply[1] == 0) return null;
    return .{
        .child = std.mem.readInt(u32, reply[8..12], .little),
        .x = std.mem.readInt(i16, reply[12..14], .little),
        .y = std.mem.readInt(i16, reply[14..16], .little),
    };
}

/// A position as XdndPosition packs it.
pub fn packPoint(x: i32, y: i32) u32 {
    const px: u32 = @intCast(std.math.clamp(x, 0, 0xffff));
    const py: u32 = @intCast(std.math.clamp(y, 0, 0xffff));
    return px << 16 | py;
}

/// An XdndTypeList's atoms (ATOM of format 32), None left out, at most
/// `max_types`; none for anything else.
pub fn typeList(v: wire.Property, out: *[max_types]u32) []const u32 {
    if (v.type != atom_names.predefined.atom or v.format != 32) return out[0..0];
    var n: usize = 0;
    var i: usize = 0;
    while (i + 4 <= v.value.len and n < max_types) : (i += 4) {
        const a = std.mem.readInt(u32, v.value[i..][0..4], .little);
        if (a != 0) {
            out[n] = a;
            n += 1;
        }
    }
    return out[0..n];
}

/// XdndAware's version (ATOM of format 32: its first item); null when
/// the window isn't aware.
pub fn awareVersion(v: wire.Property) ?u32 {
    if (v.type != atom_names.predefined.atom or v.format != 32 or v.value.len < 4) return null;
    return std.mem.readInt(u32, v.value[0..4], .little);
}

/// XdndProxy's window (WINDOW of format 32, not None); null for none.
pub fn proxyOf(v: wire.Property) ?u32 {
    if (v.type != atom_names.predefined.window or v.format != 32 or v.value.len < 4) return null;
    const x = std.mem.readInt(u32, v.value[0..4], .little);
    return if (x == 0) null else x;
}

/// The kinds of data a drag offers that zui takes, and the type asked
/// for each: a URI list, text (the best of UTF8_STRING,
/// text/plain;charset=utf-8, text/plain, else STRING as Latin-1), a PNG,
/// a JPEG. 0: not offered.
pub const Kinds = struct {
    uris: u32 = 0,
    text: u32 = 0,
    latin1: bool = false,
    png: u32 = 0,
    jpeg: u32 = 0,

    pub fn of(types: []const u32, a: *const atom_names.Atoms) Kinds {
        var k: Kinds = .{};
        const has = struct {
            fn f(list: []const u32, x: u32) bool {
                return x != 0 and std.mem.indexOfScalar(u32, list, x) != null;
            }
        }.f;
        if (has(types, a.mime_uri_list)) k.uris = a.mime_uri_list;
        if (has(types, a.mime_png)) k.png = a.mime_png;
        if (has(types, a.mime_jpeg)) k.jpeg = a.mime_jpeg;
        for ([_]u32{ a.utf8_string, a.mime_text_utf8, a.mime_text }) |t| {
            if (has(types, t)) {
                k.text = t;
                return k;
            }
        }
        if (has(types, atom_names.predefined.string)) {
            k.text = atom_names.predefined.string;
            k.latin1 = true;
        }
        return k;
    }

    /// Whether zui takes any of it.
    pub fn any(k: Kinds) bool {
        return k.uris != 0 or k.text != 0 or k.png != 0 or k.jpeg != 0;
    }

    /// The drag's `drag_enter` at `x`, `y`.
    pub fn enter(k: Kinds, x: f32, y: f32) Event.DragEnter {
        return .{ .x = x, .y = y, .text = k.text != 0, .uris = k.uris != 0, .png = k.png != 0, .jpeg = k.jpeg != 0 };
    }

    /// The type a drop the app takes as `kind` (`text/uri-list`,
    /// `text/plain`, `image/png`, `image/jpeg`) is read as; null when the
    /// drag doesn't offer it.
    pub fn typeFor(k: Kinds, kind: []const u8) ?struct { atom: u32, latin1: bool, kind: []const u8 } {
        const pick: struct { u32, bool, []const u8 } = if (std.mem.eql(u8, kind, "text/uri-list"))
            .{ k.uris, false, "text/uri-list" }
        else if (std.mem.eql(u8, kind, "text/plain"))
            .{ k.text, k.latin1, "text/plain" }
        else if (std.mem.eql(u8, kind, "image/png"))
            .{ k.png, false, "image/png" }
        else if (std.mem.eql(u8, kind, "image/jpeg"))
            .{ k.jpeg, false, "image/jpeg" }
        else
            return null;
        if (pick[0] == 0) return null;
        return .{ .atom = pick[0], .latin1 = pick[1], .kind = pick[2] };
    }
};

/// What a drag out asks of its target.
pub const Action = enum { copy, move, ask };

/// The action asked with `mods` held, as GTK and Qt pick it: Shift a
/// move, Ctrl a copy, both an ask, each only when `allowed`; else the
/// first allowed of copy, move, ask.
pub fn chooseAction(allowed: Event.DragActions, mods: Mods) Action {
    if (mods.ctrl and mods.shift and allowed.ask) return .ask;
    if (mods.shift and !mods.ctrl and allowed.move) return .move;
    if (mods.ctrl and !mods.shift and allowed.copy) return .copy;
    if (allowed.copy) return .copy;
    if (allowed.move) return .move;
    if (allowed.ask) return .ask;
    return .copy;
}

/// `act`'s atom.
pub fn actionAtom(act: Action, a: *const atom_names.Atoms) u32 {
    return switch (act) {
        .copy => a.xdnd_action_copy,
        .move => a.xdnd_action_move,
        .ask => a.xdnd_action_ask,
    };
}

/// The action a target named (`atom`: its XdndStatus's or
/// XdndFinished's) held to what the drag out allows: a move only when
/// `allowed.move`, an ask only when `allowed.ask`, else a copy when
/// `allowed.copy`; null when none of it is (the drop refused). A target
/// can't make the app delete data it only let it copy.
pub fn allowedAction(atom: u32, allowed: Event.DragActions, a: *const atom_names.Atoms) ?Action {
    if (atom == a.xdnd_action_move and allowed.move) return .move;
    if (atom == a.xdnd_action_ask and allowed.ask) return .ask;
    if (allowed.copy) return .copy;
    return null;
}

/// How a drag out dropped on a target of `peer_version` ended by its
/// XdndFinished: version 5 says whether it took it and as what; before
/// 5 nothing, so the last XdndStatus's action says. Either way held to
/// `allowed` (`allowedAction`: an ask's answer a copy; nothing allowed,
/// cancelled). A copy answering an Ask the target agreed to (the user's
/// choice) is a copy, though the drag allows only the ask.
pub fn ending(peer_version: u32, f: Finished, last_action: u32, allowed: Event.DragActions, a: *const atom_names.Atoms) Event.DragEnd {
    if (peer_version >= 5 and !f.accepted) return .cancelled;
    if (peer_version >= 5 and allowed.ask and last_action == a.xdnd_action_ask and f.action == a.xdnd_action_copy) return .copy;
    const atom = if (peer_version >= 5) f.action else last_action;
    return switch (allowedAction(atom, allowed, a) orelse return .cancelled) {
        .move => .move,
        .copy, .ask => .copy,
    };
}

const testing = std.testing;

fn testAtoms() atom_names.Atoms {
    var a: atom_names.Atoms = undefined;
    inline for (@typeInfo(atom_names.Atoms).@"struct".field_names, 0..) |f, i| @field(a, f) = 0x200 + i;
    return a;
}

fn clientMessage(window: u32, t: u32, l: [5]u32, format: u8, sent: bool) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = if (sent) 33 | 0x80 else 33;
    b[1] = format;
    std.mem.writeInt(u32, b[4..8], window, .little);
    std.mem.writeInt(u32, b[8..12], t, .little);
    for (l, 0..) |x, i| std.mem.writeInt(u32, b[12 + 4 * i ..][0..4], x, .little);
    return b;
}

test "xdnd: messages read as the spec lays them out; other types, formats and events none" {
    const a = testAtoms();
    const e = parse(&clientMessage(0x10, a.xdnd_enter, .{ 0x20, 5 << 24 | 1, 7, 8, 0 }, 32, true), &a).?.enter;
    try testing.expectEqual(0x20, e.source);
    try testing.expectEqual(0x10, e.target);
    try testing.expectEqual(5, e.version);
    try testing.expect(e.more);
    try testing.expectEqual([3]u32{ 7, 8, 0 }, e.types);
    const p = parse(&clientMessage(0x10, a.xdnd_position, .{ 0x20, 0, 300 << 16 | 40, 99, a.xdnd_action_move }, 32, true), &a).?.position;
    try testing.expectEqual(300, p.x);
    try testing.expectEqual(40, p.y);
    try testing.expectEqual(99, p.time);
    try testing.expectEqual(a.xdnd_action_move, p.action);
    const s = parse(&clientMessage(0x20, a.xdnd_status, .{ 0x10, 3, 0, 0, a.xdnd_action_copy }, 32, true), &a).?.status;
    try testing.expect(s.accept);
    try testing.expectEqual(0x10, s.target);
    try testing.expectEqual(0x20, s.to);
    try testing.expectEqual(a.xdnd_action_copy, s.action);
    try testing.expectEqual(77, parse(&clientMessage(0x10, a.xdnd_drop, .{ 0x20, 0, 77, 0, 0 }, 32, false), &a).?.drop.time);
    try testing.expectEqual(0x20, parse(&clientMessage(0x10, a.xdnd_leave, .{ 0x20, 0, 0, 0, 0 }, 32, true), &a).?.leave.source);
    const f = parse(&clientMessage(0x20, a.xdnd_finished, .{ 0x10, 1, a.xdnd_action_move, 0, 0 }, 32, true), &a).?.finished;
    try testing.expect(f.accepted);
    try testing.expectEqual(a.xdnd_action_move, f.action);
    // Another message, another format, another event.
    try testing.expectEqual(null, parse(&clientMessage(0x10, a.wm_protocols, .{ 0, 0, 0, 0, 0 }, 32, true), &a));
    try testing.expectEqual(null, parse(&clientMessage(0x10, a.xdnd_enter, .{ 0, 0, 0, 0, 0 }, 8, true), &a));
    var other = clientMessage(0x10, a.xdnd_enter, .{ 0, 0, 0, 0, 0 }, 32, true);
    other[0] = 28;
    try testing.expectEqual(null, parse(&other, &a));
    // Every byte flipped: a message or none, never a panic.
    const base = clientMessage(0x10, a.xdnd_position, .{ 0x20, 0, 1, 2, 3 }, 32, true);
    for (0..32) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        var b = base;
        b[i] ^= x;
        _ = parse(&b, &a);
    };
}

test "xdnd: SendEvent of a message: no mask, no propagation, its fields in place" {
    const a = testAtoms();
    var buf: [44]u8 = undefined;
    const r = message(&buf, 0x30, 0x40, a.xdnd_status, .{ 1, 2, 3, 4, 5 });
    try testing.expectEqual(44, r.len);
    try testing.expectEqual(25, r[0]);
    try testing.expectEqual(0, r[1]);
    try testing.expectEqual(11, std.mem.readInt(u16, r[2..4], .little));
    try testing.expectEqual(0x30, std.mem.readInt(u32, r[4..8], .little));
    try testing.expectEqual(0, std.mem.readInt(u32, r[8..12], .little));
    const ev = r[12..44];
    try testing.expectEqual(33, ev[0]);
    try testing.expectEqual(32, ev[1]);
    try testing.expectEqual(0x40, std.mem.readInt(u32, ev[4..8], .little));
    try testing.expectEqual(5, std.mem.readInt(u32, ev[28..32], .little));
    try testing.expectEqual(0x00140010, packPoint(20, 16));
    var t: [16]u8 = undefined;
    const tr = translate(&t, 1, 2, -40000, 7);
    try testing.expectEqual(40, tr[0]);
    try testing.expectEqual(-32768, std.mem.readInt(i16, tr[12..14], .little));
    var reply: [32]u8 = @splat(0);
    reply[1] = 1;
    std.mem.writeInt(u32, reply[8..12], 0x55, .little);
    std.mem.writeInt(i16, reply[12..14], -3, .little);
    try testing.expectEqual(0x55, translated(&reply).?.child);
    try testing.expectEqual(-3, translated(&reply).?.x);
    try testing.expectEqual(null, translated(reply[0..31]));
    reply[1] = 0; // another screen
    try testing.expectEqual(null, translated(&reply));
    try testing.expectEqual(0x0000ffff, packPoint(-5, 70000));
}

fn prop(t: u32, format: u8, value: []const u8) wire.Property {
    return .{ .type = t, .format = format, .value = value, .bytes_after = 0 };
}

test "xdnd: XdndTypeList as ATOM/32 only, None left out, cut at max_types; XdndAware and XdndProxy by their types" {
    var out: [max_types]u32 = undefined;
    const atoms = [_]u32{ 5, 0, 9 };
    try testing.expectEqualSlices(u32, &.{ 5, 9 }, typeList(prop(4, 32, std.mem.sliceAsBytes(&atoms)), &out));
    try testing.expectEqual(0, typeList(prop(31, 32, std.mem.sliceAsBytes(&atoms)), &out).len);
    try testing.expectEqual(0, typeList(prop(4, 8, std.mem.sliceAsBytes(&atoms)), &out).len);
    // A ragged tail is left out.
    try testing.expectEqualSlices(u32, &.{5}, typeList(prop(4, 32, std.mem.sliceAsBytes(&atoms)[0..7]), &out));
    var many: [max_types + 10]u32 = undefined;
    for (&many, 1..) |*x, i| x.* = @intCast(i);
    try testing.expectEqual(max_types, typeList(prop(4, 32, std.mem.sliceAsBytes(&many)), &out).len);
    try testing.expectEqual(5, awareVersion(prop(4, 32, std.mem.asBytes(&@as(u32, 5)))).?);
    try testing.expectEqual(null, awareVersion(prop(0, 0, "")));
    try testing.expectEqual(null, awareVersion(prop(6, 32, std.mem.asBytes(&@as(u32, 5)))));
    try testing.expectEqual(0x99, proxyOf(prop(33, 32, std.mem.asBytes(&@as(u32, 0x99)))).?);
    try testing.expectEqual(null, proxyOf(prop(33, 32, std.mem.asBytes(&@as(u32, 0)))));
    try testing.expectEqual(null, proxyOf(prop(4, 32, std.mem.asBytes(&@as(u32, 0x99)))));
}

test "xdnd: the kinds a drag offers: the best text type, STRING as Latin-1, URIs, images; the type a kind is read as" {
    const a = testAtoms();
    const k = Kinds.of(&.{ atom_names.predefined.string, a.mime_text, a.mime_uri_list, a.mime_png }, &a);
    try testing.expectEqual(a.mime_text, k.text);
    try testing.expect(!k.latin1);
    try testing.expect(k.any());
    const e = k.enter(3, 4);
    try testing.expect(e.text and e.uris and e.png and !e.jpeg);
    try testing.expectEqual(a.mime_uri_list, k.typeFor("text/uri-list").?.atom);
    try testing.expectEqual(null, k.typeFor("image/jpeg"));
    try testing.expectEqual(null, k.typeFor("text/html"));
    const old = Kinds.of(&.{atom_names.predefined.string}, &a);
    try testing.expect(old.typeFor("text/plain").?.latin1);
    try testing.expectEqual(a.utf8_string, Kinds.of(&.{ a.mime_text_utf8, a.utf8_string }, &a).text);
    try testing.expect(!Kinds.of(&.{ 0x9999, 0 }, &a).any());
}

test "xdnd: a drag out's action by the modifiers held, each only when allowed; how it ended by version" {
    const all: Event.DragActions = .{ .copy = true, .move = true, .ask = true };
    try testing.expectEqual(.copy, chooseAction(all, .{}));
    try testing.expectEqual(.move, chooseAction(all, .{ .shift = true }));
    try testing.expectEqual(.copy, chooseAction(all, .{ .ctrl = true }));
    try testing.expectEqual(.ask, chooseAction(all, .{ .ctrl = true, .shift = true }));
    try testing.expectEqual(.copy, chooseAction(.{}, .{ .shift = true }));
    try testing.expectEqual(.move, chooseAction(.{ .copy = false, .move = true }, .{ .ctrl = true }));
    try testing.expectEqual(.ask, chooseAction(.{ .copy = false, .ask = true }, .{}));
    const a = testAtoms();
    const both: Event.DragActions = .{ .copy = true, .move = true };
    try testing.expectEqual(.move, ending(5, .{ .target = 0, .to = 0, .accepted = true, .action = a.xdnd_action_move }, 0, both, &a));
    try testing.expectEqual(.copy, ending(5, .{ .target = 0, .to = 0, .accepted = true, .action = a.xdnd_action_copy }, 0, both, &a));
    try testing.expectEqual(.cancelled, ending(5, .{ .target = 0, .to = 0, .accepted = false, .action = a.xdnd_action_move }, 0, both, &a));
    // Version 4: the last status's action.
    try testing.expectEqual(.move, ending(4, .{ .target = 0, .to = 0, .accepted = false, .action = 0 }, a.xdnd_action_move, both, &a));
    try testing.expectEqual(.copy, ending(4, .{ .target = 0, .to = 0, .accepted = false, .action = 0 }, a.xdnd_action_copy, both, &a));
    // Held to what's allowed: a move the drag doesn't allow a copy, or
    // cancelled when a copy isn't allowed either; an ask's answer a copy.
    try testing.expectEqual(.copy, ending(5, .{ .target = 0, .to = 0, .accepted = true, .action = a.xdnd_action_move }, 0, .{}, &a));
    try testing.expectEqual(.copy, ending(4, .{ .target = 0, .to = 0, .accepted = false, .action = 0 }, a.xdnd_action_move, .{}, &a));
    try testing.expectEqual(.cancelled, ending(5, .{ .target = 0, .to = 0, .accepted = true, .action = a.xdnd_action_copy }, 0, .{ .copy = false, .move = true }, &a));
    try testing.expectEqual(.copy, ending(5, .{ .target = 0, .to = 0, .accepted = true, .action = a.xdnd_action_ask }, 0, .{ .ask = true }, &a));
    // A v5 Finished copy after a negotiated Ask on an ask-only drag:
    // the user chose Copy; a move still not allowed.
    const ask_only: Event.DragActions = .{ .copy = false, .ask = true };
    try testing.expectEqual(.copy, ending(5, .{ .target = 0, .to = 0, .accepted = true, .action = a.xdnd_action_copy }, a.xdnd_action_ask, ask_only, &a));
    try testing.expectEqual(.cancelled, ending(5, .{ .target = 0, .to = 0, .accepted = true, .action = a.xdnd_action_move }, a.xdnd_action_ask, ask_only, &a));
    try testing.expectEqual(.cancelled, ending(5, .{ .target = 0, .to = 0, .accepted = true, .action = a.xdnd_action_copy }, a.xdnd_action_copy, ask_only, &a));
    try testing.expectEqual(.move, allowedAction(a.xdnd_action_move, both, &a).?);
    try testing.expectEqual(.copy, allowedAction(a.xdnd_action_ask, both, &a).?);
    try testing.expectEqual(.ask, allowedAction(a.xdnd_action_ask, .{ .ask = true }, &a).?);
    try testing.expectEqual(.copy, allowedAction(0x9999, .{}, &a).?);
    try testing.expectEqual(null, allowedAction(a.xdnd_action_copy, .{ .copy = false, .move = true }, &a));
}
