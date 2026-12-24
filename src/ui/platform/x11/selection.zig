// SPDX-License-Identifier: MIT

//! The clipboard and the primary selection on X11 (#792), as the ICCCM
//! says (https://x.org/releases/X11R7.6/doc/xorg-docs/specs/ICCCM/icccm.html
//! § 2 "Peer-to-Peer Communication by Means of Selections"): a copy makes
//! the window the selection's owner at the time of the input that asked
//! for it (§ 2.1, SetSelectionOwner, then GetSelectionOwner to see it
//! took), and answers each SelectionRequest the server passes on (§ 2.2)
//! by writing the target asked for into the requestor's property and
//! sending it a SelectionNotify: TARGETS (§ 2.6.2), TIMESTAMP, each type
//! copied (`formats.Items`), plain text also as STRING (Latin-1, § 2.6.2)
//! and TEXT (answered as UTF8_STRING). Data longer than a request goes
//! by INCR (§ 2.7.2): the size first, then a chunk appended each time
//! the requestor deletes the property, a zero-length one at the end.
//! SelectionClear (§ 2.3) ends ownership. MULTIPLE (§ 2.6.2): the
//! requestor's ATOM_PAIR list read (GetProperty, not waited for), each
//! pair answered as a request of its own, those that weren't None in
//! the list written back, one SelectionNotify.
//!
//! #933: XdndSelection is a selection of its own (`Which.xdnd`): a drag
//! out's data served as a copy's, a drop read as one type straight away
//! (`readAs`, `takeRead`).
//!
//! #932: at exit the copy is handed to a clipboard manager
//! (https://www.freedesktop.org/wiki/ClipboardManager/, `save`): the
//! types in SAVE_TARGETS, ConvertSelection of CLIPBOARD_MANAGER, the
//! manager's requests served until its SelectionNotify, bounded
//! (`saving`); no manager, the server's None ends it at once.
//!
//! A paste asks TARGETS of the owner (ConvertSelection into the window's
//! ZUI_CLIPBOARD or ZUI_PRIMARY property, § 2.4), then the best of the
//! types wanted it lists, reads the property (GetProperty with delete,
//! in steps while bytes remain) or, when it says INCR, each chunk as it
//! is appended (§ 2.7.2), and queues a `paste` event; the read is kept
//! for `reuse_ms` so the paste asked again then gets it, its TARGETS
//! too: a type they lack is null at once, as a Wayland offer's types. An
//! INCR read cut short leaves its owner writing: the next read goes into
//! the other of two properties. MIME names and
//! atoms are kept in `Names`, interned without waiting: their replies
//! come before the events that need them (the server answers requests
//! in order).
//!
//! Nothing waits: requests go into the connection's out buffer, replies
//! are matched by sequence number, a requestor or owner that never
//! answers is given up on (`Selection.tick`), and a server that stops
//! reading leaves a chunk owed, sent when there's room. What another
//! client sends is untrusted: SelectionRequest and SelectionClear only
//! from the server (another client's SendEvent sets the top bit),
//! SelectionNotify either way (§ 2.2: the owner sends it); every type,
//! format and length checked; reads bounded by `max_read`, transfers by
//! `max_transfers`.
//!
//! ponytail: no COMPOUND_TEXT; without XFIXES a
//! read is reused for `reuse_ms`, not until the owner changes; TARGETS
//! refused: UTF8_STRING asked alone; PRIMARY not handed to a clipboard
//! manager; one MULTIPLE read at a time, its INCR pairs within
//! `max_transfers`; INCR answers copy their data, at most
//! `max_transfers`; one read at a time, one read's data kept (an app
//! pasting two offered types each frame reads them in turn); a copy before any input stays in
//! the window; a requestor gone is seen by BadWindow or the timeout;
//! `Names` holds `Names.max` names, then refuses more; one window owns
//! (#929); a small fast INCR read is bounded by `max_read` only.
//!
//! Linux only (through `Connection`).

const std = @import("std");
const wire = @import("wire.zig");
const Connection = @import("Connection.zig");
const atom_names = @import("atoms.zig");
const formats = @import("../formats.zig");
const utf8 = @import("../../text/utf8.zig");
const log = std.log.scoped(.x11);

const p = atom_names.predefined;

/// INCR answers going at once.
pub const max_transfers = 4;
/// The most atoms read of an owner's TARGETS.
pub const max_targets = 256;
/// The 4-byte units a GetProperty asks for at once.
pub const read_units = 65536;
/// How long an owner may take for each step of a paste (ms).
pub const paste_timeout_ms = 2000;
/// How long a requestor may take to delete each INCR chunk (ms).
pub const transfer_timeout_ms = 10_000;
/// How long a finished read answers pastes (ms): without XFIXES zui
/// can't hear the owner change.
pub const reuse_ms = 500;
/// The most bytes a paste reads.
pub const max_read = 64 << 20;
/// The most types a paste asks for.
pub const max_wanted = 16;
/// The most (target, property) pairs a MULTIPLE request is read for.
pub const max_pairs = 64;
/// MULTIPLE requests kept while one's list is read; more refused.
pub const max_multiple_queued = 4;
/// How long `close` waits for a clipboard manager after its last
/// request or chunk (ms), and at most in all: zui's own bounds (the
/// spec names none), so a silent manager holds an exit a second.
pub const save_idle_ms = 1000;
/// See `save_idle_ms`.
pub const save_total_ms = 5000;

/// Where handing the clipboard to a clipboard manager stands (`save`).
pub const Saved = enum { none, waiting, done, refused, timed_out };

/// Which selection.
pub const Which = enum { clipboard, primary, xdnd };

/// PropertyNotify's states: a new value, and deleted.
pub const new_value = 0;
/// See `new_value`.
pub const deleted = 1;

const PropertyChangeMask = 1 << 22;
const BadWindow = 3;

/// `text` (UTF-8) as Latin-1 (ICCCM's STRING), what Latin-1 lacks as
/// `?`. Caller frees.
pub fn toLatin1(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var n: usize = 0;
    var it: utf8.Iterator = .{ .bytes = text };
    while (it.next()) |_| n += 1;
    const out = try gpa.alloc(u8, n);
    it = .{ .bytes = text };
    for (out) |*b| {
        const cp = it.next().?;
        b.* = if (cp <= 0xff) @intCast(cp) else '?';
    }
    return out;
}

/// Latin-1 `bytes` as UTF-8. Caller frees.
pub fn fromLatin1(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]u8 {
    var n = bytes.len;
    for (bytes) |b| n += @intFromBool(b >= 0x80);
    const out = try gpa.alloc(u8, n);
    var at: usize = 0;
    for (bytes) |b| {
        if (b < 0x80) {
            out[at] = b;
            at += 1;
        } else {
            out[at] = 0xc0 | b >> 6;
            out[at + 1] = 0x80 | (b & 0x3f);
            at += 2;
        }
    }
    return out;
}

/// A SelectionRequest's fields.
pub const Request = struct { time: u32, owner: u32, requestor: u32, selection: u32, target: u32, property: u32 };
/// A SelectionNotify's fields.
pub const Notify = struct { time: u32, requestor: u32, selection: u32, target: u32, property: u32 };

/// Whether server time `a` is at or after `b`: times wrap, and the half
/// of the space after `b` is later (X protocol § 2, "TIMESTAMP").
fn atOrAfter(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) >= 0;
}

fn card32(b: *const [32]u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// Reads a SelectionRequest.
pub fn parseRequest(b: *const [32]u8) Request {
    return .{ .time = card32(b, 4), .owner = card32(b, 8), .requestor = card32(b, 12), .selection = card32(b, 16), .target = card32(b, 20), .property = card32(b, 24) };
}

/// Reads a SelectionNotify.
pub fn parseNotify(b: *const [32]u8) Notify {
    return .{ .time = card32(b, 4), .requestor = card32(b, 8), .selection = card32(b, 12), .target = card32(b, 16), .property = card32(b, 20) };
}

/// A SelectionNotify event, for SendEvent.
pub fn notifyEvent(n: Notify) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = 31;
    for ([_]u32{ n.time, n.requestor, n.selection, n.target, n.property }, 0..) |v, i| std.mem.writeInt(u32, b[4 + 4 * i ..][0..4], v, .little);
    return b;
}

/// SendEvent of `ev` to `dest` with `mask` (propagate off).
pub fn sendEvent(buf: *[44]u8, dest: u32, mask: u32, ev: *const [32]u8) []const u8 {
    var r = wire.Writer.begin(buf, 25, 0);
    r.card32(dest);
    r.card32(mask);
    r.bytes(ev);
    return r.finish(0xffff) catch unreachable;
}

/// SetSelectionOwner.
pub fn setOwner(buf: *[16]u8, owner: u32, selection: u32, time: u32) []const u8 {
    var r = wire.Writer.begin(buf, 22, 0);
    r.card32(owner);
    r.card32(selection);
    r.card32(time);
    return r.finish(0xffff) catch unreachable;
}

/// GetSelectionOwner.
pub fn getOwner(buf: *[8]u8, selection: u32) []const u8 {
    var r = wire.Writer.begin(buf, 23, 0);
    r.card32(selection);
    return r.finish(0xffff) catch unreachable;
}

/// ConvertSelection of `selection` to `target` into `property` of
/// `requestor`, at `time` (0: CurrentTime).
pub fn convert(buf: *[24]u8, requestor: u32, selection: u32, target: u32, property: u32, time: u32) []const u8 {
    var r = wire.Writer.begin(buf, 24, 0);
    for ([_]u32{ requestor, selection, target, property, time }) |v| r.card32(v);
    return r.finish(0xffff) catch unreachable;
}

/// GetProperty of any type from `offset` units, `units` at most,
/// deleting it once all of it is read when `delete`.
pub fn getPropertyAt(buf: *[24]u8, window: u32, property: u32, offset: u32, units: u32, delete: bool) []const u8 {
    var r = wire.Writer.begin(buf, 20, @intFromBool(delete));
    for ([_]u32{ window, property, 0, offset, units }) |v| r.card32(v);
    return r.finish(0xffff) catch unreachable;
}

/// DeleteProperty.
pub fn deleteProperty(buf: *[12]u8, window: u32, property: u32) []const u8 {
    var r = wire.Writer.begin(buf, 19, 0);
    r.card32(window);
    r.card32(property);
    return r.finish(0xffff) catch unreachable;
}

/// ChangeWindowAttributes of `window`'s event mask (ours on it).
pub fn eventMask(buf: *[16]u8, window: u32, mask: u32) []const u8 {
    var r = wire.Writer.begin(buf, 2, 0);
    r.card32(window);
    r.values(&.{.{ 0x800, mask }}, false);
    return r.finish(0xffff) catch unreachable;
}

/// ChangeProperty (`append`: Append, else Replace) of `data` in
/// `format`-bit items into `buf`; `TooLarge` past it or `max_units`.
pub fn changeProperty(buf: []u8, max_units: u32, window: u32, property: u32, @"type": u32, format: u8, append: bool, data: []const u8) wire.TooLarge![]const u8 {
    var r = wire.Writer.begin(buf, 18, if (append) 2 else 0);
    r.card32(window);
    r.card32(property);
    r.card32(@"type");
    r.card8(format);
    r.skip(3);
    r.card32(@intCast(data.len / (format / 8)));
    r.bytes(data);
    return r.finish(max_units);
}

/// MIME names and their atoms, interned as they're first needed
/// (InternAtom, not waited for: `reply` takes the answer). MIME types
/// (a name with a `/`) are held and interned lowercased, as they're case
/// aside (`formats.matches`) and X atoms aren't: `TEXT/HTML` is
/// `text/html`'s atom; other names (`UTF8_STRING`) as written.
pub const Names = struct {
    /// The most names held.
    pub const max = 64;

    entries: [max]Entry = undefined,
    len: usize = 0,

    const Entry = struct { name: [formats.max_mime_len]u8, len: u8, atom: u32, seq: u64 };

    /// `name`'s entry, interning it the first time; null for a name
    /// `formats.valid` refuses, and once `max` are held.
    pub fn intern(n: *Names, c: *Connection, text: []const u8) Connection.Error!?usize {
        if (!formats.valid(text)) return null;
        if (n.find(text)) |i| return i;
        if (n.len == max) return null;
        var lower: [formats.max_mime_len]u8 = undefined;
        const name = if (isMime(text)) std.ascii.lowerString(&lower, text) else text;
        var buf: [8 + formats.max_mime_len + 1]u8 = undefined;
        var r = wire.Writer.begin(&buf, 16, 0); // InternAtom, only-if-exists false
        r.card16(@intCast(name.len));
        r.skip(2);
        r.bytes(name);
        const seq = try c.send(r.finish(0xffff) catch unreachable, &.{});
        const e = &n.entries[n.len];
        e.* = .{ .name = undefined, .len = @intCast(name.len), .atom = 0, .seq = seq };
        @memcpy(e.name[0..name.len], name);
        n.len += 1;
        return n.len - 1;
    }

    fn isMime(text: []const u8) bool {
        return std.mem.indexOfScalar(u8, text, '/') != null;
    }

    fn find(n: *const Names, text: []const u8) ?usize {
        const mime = isMime(text);
        for (n.entries[0..n.len], 0..) |*e, i| {
            const held = e.name[0..e.len];
            if (if (mime) std.ascii.eqlIgnoreCase(held, text) else std.mem.eql(u8, held, text)) return i;
        }
        return null;
    }

    /// The bytes `intern(text)` would send: 0 when it's held already,
    /// refused or past `max`.
    pub fn cost(n: *const Names, text: []const u8) usize {
        if (!formats.valid(text) or n.len == max or n.find(text) != null) return 0;
        return 8 + wire.pad4(text.len);
    }

    /// An entry's name.
    pub fn nameAt(n: *const Names, i: usize) []const u8 {
        return n.entries[i].name[0..n.entries[i].len];
    }

    /// An entry's atom, 0 until its reply came (or when it failed).
    pub fn atomAt(n: *const Names, i: usize) u32 {
        return n.entries[i].atom;
    }

    /// The atom of `name` (case aside), 0 when it isn't known.
    pub fn atomOf(n: *const Names, text: []const u8) u32 {
        return if (n.find(text)) |i| n.entries[i].atom else 0;
    }

    /// The name of atom `a`, null when it isn't one held.
    pub fn nameOf(n: *const Names, a: u32) ?[]const u8 {
        if (a == 0) return null;
        for (n.entries[0..n.len]) |*e| if (e.atom == a) return e.name[0..e.len];
        return null;
    }

    /// Takes InternAtom's reply to `seq`; false when it isn't one of
    /// ours.
    pub fn reply(n: *Names, seq: u64, bytes: []const u8) bool {
        const e = n.pending(seq) orelse return false;
        e.seq = 0;
        if (bytes.len >= 12) e.atom = std.mem.readInt(u32, bytes[8..12], .little);
        return true;
    }

    fn pending(n: *Names, seq: u64) ?*Entry {
        if (seq == 0) return null;
        for (n.entries[0..n.len]) |*e| if (e.seq == seq) return e;
        return null;
    }

    /// InternAtom `seq` failed: its name has no atom. False when it
    /// isn't one of ours.
    pub fn failed(n: *Names, seq: u64) bool {
        const e = n.pending(seq) orelse return false;
        e.seq = 0;
        return true;
    }
};

/// What a selection's calls need of the window.
pub const Ctx = struct {
    conn: *Connection,
    /// The window: owner and requestor.
    window: u32,
    /// The screen's root: never a requestor (its event mask is ours).
    root: u32,
    names: *Names,
    atoms: *const atom_names.Atoms,
    /// A request's worth of bytes (the window's `scratch`).
    scratch: []u8,
    /// The latest input's time (0: none yet).
    time: u32,
    /// The monotonic clock (ms).
    now: i64,
    /// Every selection's answers (the clipboard's, the primary's and
    /// #933's XdndSelection's): a requestor's mask goes back only when
    /// none of them still goes to it.
    answers: [3]?*const [max_transfers]Transfer = .{ null, null, null },
};

/// An INCR answer going to a requestor.
const Transfer = struct {
    /// 0: a free slot.
    requestor: u32 = 0,
    property: u32 = 0,
    type: u32 = 0,
    data: []u8 = &.{},
    sent: usize = 0,
    /// The requestor deleted the property and the next chunk didn't fit
    /// the out buffer: sent once there's room.
    owed: bool = false,
    deadline: i64 = 0,
};

const Stage = enum { idle, targets, targets_get, data, data_get, incr, incr_get, done };

/// A paste being read, or the last one read.
const Read = struct {
    stage: Stage = .idle,
    /// The types wanted, as `Names` entries, best first.
    want: [max_wanted]u8 = undefined,
    want_len: usize = 0,
    /// The target asked for, and the wanted entry it stands for.
    target: u32 = 0,
    chosen: usize = 0,
    latin1: bool = false,
    /// The request on its way (ConvertSelection or GetProperty).
    seq: u64 = 0,
    /// Units read of the property so far.
    offset: u32 = 0,
    deadline: i64 = 0,
    bytes: std.ArrayList(u8) = .empty,
    /// The owner's TARGETS, when it answered them (`offered_len`).
    offered: [max_targets]u32 = undefined,
    offered_len: ?usize = null,
    /// Done with data, and when.
    ok: bool = false,
    finished: i64 = 0,
    /// Its `paste` event queued.
    announced: bool = true,
};

/// One selection: CLIPBOARD or PRIMARY.
pub const Selection = struct {
    gpa: std.mem.Allocator,
    which: Which,
    /// The selection's atom, and the window's property pastes come in:
    /// one of `properties`, the other after an INCR read cut short (its
    /// owner may still write the first).
    atom: u32,
    property: u32,
    properties: [2]u32,
    /// What was copied (kept also when it stayed in the window).
    items: ?formats.Items = null,
    /// Whether the window owns the selection (and since when).
    owned: bool = false,
    owned_at: u32 = 0,
    /// `disown`'s SetSelectionOwner None (at this copy's time) owed.
    relinquish: ?u32 = null,
    /// GetSelectionOwner on its way after a copy.
    owner_seq: u64 = 0,
    transfers: [max_transfers]Transfer = @splat(.{}),
    /// Requestors whose event mask is owed back (the out buffer had no
    /// room as their answer ended): sent by `tick` (0: a free slot).
    unmask: [2 * max_transfers]u32 = @splat(0),
    read: Read = .{},
    /// `paste_timeout_ms`, `transfer_timeout_ms`, `reuse_ms`, `max_read`
    /// (tests shorten them).
    read_timeout: i64 = paste_timeout_ms,
    serve_timeout: i64 = transfer_timeout_ms,
    reuse: i64 = reuse_ms,
    read_limit: usize = max_read,
    /// #932: the clipboard handed to a clipboard manager (`save`): since
    /// when, its last request or chunk, and `save_idle_ms`,
    /// `save_total_ms` (tests shorten them).
    saved: Saved = .none,
    save_started: i64 = 0,
    save_heard: i64 = 0,
    /// A request or chunk heard since `save` (the manager at work).
    save_asked: bool = false,
    save_idle: i64 = save_idle_ms,
    save_total: i64 = save_total_ms,
    /// A MULTIPLE request whose pairs' GetProperty is on its way (one at
    /// a time).
    multiple: ?struct { r: Request, seq: u64 } = null,
    /// MULTIPLE requests come while one's list is read, answered after
    /// it in turn.
    multiple_queue: [max_multiple_queued]Request = undefined,
    multiple_queued: usize = 0,

    /// A selection of atom `selection`, its pastes read into the
    /// window's `properties`, in turn.
    pub fn init(gpa: std.mem.Allocator, which: Which, selection: u32, properties: [2]u32) Selection {
        return .{ .gpa = gpa, .which = which, .atom = selection, .property = properties[0], .properties = properties };
    }

    /// Frees it all, putting back the event masks set on requestors
    /// (`cx` null: nothing sent).
    pub fn deinit(s: *Selection, cx: ?Ctx) void {
        for (&s.transfers) |*t| if (t.requestor != 0) {
            if (cx) |c| s.endTransfer(c, t, true) catch {} else s.gpa.free(t.data);
            t.* = .{};
        };
        if (cx) |c| s.unmaskOwed(c) catch {};
        if (s.items) |it| it.deinit(s.gpa);
        s.items = null;
        s.read.bytes.deinit(s.gpa);
    }

    /// Puts `items` on the selection, owning it from the latest input's
    /// time; false (kept in the window, logged) before any input.
    /// `Stalled` (or out of memory) when the out buffer can't take all
    /// its requests: nothing sent, the last copy kept.
    pub fn copy(s: *Selection, cx: Ctx, items: []const formats.Item) (Connection.Error || formats.Error)!bool {
        const owned = try formats.Items.init(s.gpa, items);
        if (cx.time == 0) {
            s.dropItems();
            s.items = owned;
            log.info("{t}: a copy before any input stays in the window (the X server needs an input's time)", .{s.which});
            return false;
        }
        // All of it or none: the server's owner and ours never differ.
        var need: usize = 16 + 8;
        var new: usize = 0;
        var types = owned.types();
        while (types.next()) |t| {
            need += cx.names.cost(t);
            new += @intFromBool(cx.names.find(t) == null);
        }
        // A type `Names` can't hold would be copied but never offered.
        // (Two spellings of one new type count twice: refused a little
        // early at the edge.)
        if (cx.names.len + new > Names.max) {
            owned.deinit(s.gpa);
            log.info("{t}: {d} MIME types named already; a copy of another refused", .{ s.which, Names.max });
            return error.InvalidFormat;
        }
        if (!cx.conn.fits(need)) {
            owned.deinit(s.gpa);
            return error.Stalled;
        }
        cx.conn.reserve(need) catch |e| {
            owned.deinit(s.gpa);
            return e;
        };
        s.dropItems();
        s.items = owned;
        // Each type's atom asked before the server makes us the owner: a
        // request comes after those replies.
        types = owned.types();
        while (types.next()) |t| _ = try cx.names.intern(cx.conn, t);
        var b16: [16]u8 = undefined;
        _ = try cx.conn.send(setOwner(&b16, cx.window, s.atom, cx.time), &.{});
        var b8: [8]u8 = undefined;
        s.owner_seq = try cx.conn.send(getOwner(&b8, s.atom), &.{});
        s.owned = true;
        s.owned_at = cx.time;
        s.relinquish = null;
        return true;
    }

    /// #933 review: gives the selection up (SetSelectionOwner None at
    /// the copy's time, when the out buffer takes it) and forgets the
    /// copy: a drag out ended, no client reads its data after. Answers
    /// under way keep their own copies.
    /// #949 review: one the out buffer can't take now (no room, no
    /// memory) owed (`relinquish`), sent by `tick`.
    pub fn disown(s: *Selection, cx: Ctx) Connection.Error!void {
        if (s.owned) {
            s.relinquish = s.owned_at;
            try s.relinquishOwed(cx);
        }
        s.dropItems();
    }

    fn relinquishOwed(s: *Selection, cx: Ctx) Connection.Error!void {
        const at = s.relinquish orelse return;
        var b16: [16]u8 = undefined;
        if (try put(cx, setOwner(&b16, 0, s.atom, at)) != null) s.relinquish = null;
    }

    fn dropItems(s: *Selection) void {
        if (s.items) |it| it.deinit(s.gpa);
        s.items = null;
        s.owned = false;
    }

    /// The selection's data in the first of `wanted` it has, in a new
    /// allocation: our own copy at once; another owner's once read (null
    /// meanwhile: the first call starts the read, a `paste` event says
    /// it's in, `announce`). Null when there's none.
    pub fn paste(s: *Selection, cx: Ctx, gpa: std.mem.Allocator, wanted: []const []const u8) Connection.Error!?formats.Data {
        if (s.items) |it| {
            const got = it.pick(wanted) orelse return null;
            return .{ .mime = got.mime, .data = try gpa.dupe(u8, got.data) };
        }
        const rd = &s.read;
        switch (rd.stage) {
            .idle => {},
            .done => if (cx.now - rd.finished < s.reuse) {
                // What the owner offered answers, as a Wayland offer's
                // types: none of them, null at once; the best of them
                // the one read, its data (or null when it failed);
                // another, read. TARGETS refused: the read's type if
                // wanted.
                // ponytail: one read's data kept; an app pasting two
                // offered types each frame reads them in turn.
                const list = rd.offered[0 .. rd.offered_len orelse {
                    if (!rd.ok) return null;
                    if (try s.cached(cx, gpa, wanted)) |d| return d;
                    try s.start(cx, wanted);
                    return null;
                }];
                switch (s.best(cx, list, wanted)) {
                    .none => return null,
                    .unknown => {},
                    .atom => |a| if (a == rd.target) {
                        if (!rd.ok) return null;
                        if (try s.cached(cx, gpa, wanted)) |d| return d;
                    },
                }
            },
            // One read at a time.
            else => return null,
        }
        try s.start(cx, wanted);
        return null;
    }

    /// The finished read's data as the first of `wanted` it matches,
    /// null when none.
    fn cached(s: *const Selection, cx: Ctx, gpa: std.mem.Allocator, wanted: []const []const u8) error{OutOfMemory}!?formats.Data {
        const name = cx.names.nameAt(s.read.chosen);
        for (wanted) |w| if (formats.matches(w, name)) return .{ .mime = w, .data = try gpa.dupe(u8, s.read.bytes.items) };
        return null;
    }

    /// Asks the owner for TARGETS, the wanted types' atoms first. When
    /// the out buffer can't take a request now, nothing more: the next
    /// paste tries again.
    fn start(s: *Selection, cx: Ctx, wanted: []const []const u8) Connection.Error!void {
        const rd = &s.read;
        rd.bytes.deinit(s.gpa);
        rd.* = .{};
        var text = false;
        var want_len: usize = 0;
        for (wanted) |name| {
            if (want_len == max_wanted) break;
            const i = try internNow(cx, name) orelse continue;
            if (i == none) return;
            rd.want[want_len] = @intCast(i);
            want_len += 1;
            text = text or formats.isText(name);
        }
        if (want_len == 0) return;
        if (text) for (formats.text_types) |t| {
            if (try internNow(cx, t) == none) return;
        };
        var b24: [24]u8 = undefined;
        rd.seq = try put(cx, convert(&b24, cx.window, s.atom, cx.atoms.targets, s.property, cx.time)) orelse return;
        rd.want_len = want_len;
        rd.stage = .targets;
        rd.deadline = cx.now + s.read_timeout;
    }

    /// #933: reads the owner's data as `target` straight away (a drop:
    /// XDND's type list said what it has), at `cx.time` (the drop's), no
    /// TARGETS asked; STRING widened from Latin-1 (`latin1`). The read's
    /// end as any read's (`announce`, then `takeRead`). False when the
    /// out buffer can't take the request now: nothing asked.
    pub fn readAs(s: *Selection, cx: Ctx, target: u32, latin1: bool) Connection.Error!bool {
        const rd = &s.read;
        rd.bytes.deinit(s.gpa);
        rd.* = .{};
        try s.ask(cx, target, 0, latin1);
        return rd.stage == .data;
    }

    /// #933: a `readAs` read finished: its data (the caller's to free),
    /// or not ok when it failed; the read forgotten. Null while it goes.
    /// (XdndSelection's reads are all `readAs`'s.)
    pub fn takeRead(s: *Selection) ?struct { ok: bool, data: []u8 } {
        const rd = &s.read;
        if (rd.stage != .done) return null;
        const data = rd.bytes.toOwnedSlice(s.gpa) catch {
            rd.bytes.clearAndFree(s.gpa);
            rd.* = .{};
            return .{ .ok = false, .data = &.{} };
        };
        const ok = rd.ok;
        rd.* = .{};
        if (!ok) {
            s.gpa.free(data);
            return .{ .ok = false, .data = &.{} };
        }
        return .{ .ok = true, .data = data };
    }

    /// `internNow`'s answer when the out buffer can't take it now.
    const none = std.math.maxInt(usize);

    /// `Names.intern`, `none` when the out buffer can't take it now (or
    /// has no memory for it).
    fn internNow(cx: Ctx, name: []const u8) Connection.Error!?usize {
        return cx.names.intern(cx.conn, name) catch |e| switch (e) {
            error.Stalled, error.OutOfMemory => none,
            else => e,
        };
    }

    /// Whether a read goes on, or finished without its `paste` event yet.
    pub fn reading(s: *const Selection) bool {
        return switch (s.read.stage) {
            .idle => false,
            .done => !s.read.announced,
            else => true,
        };
    }

    /// Whether a finished read waits for its `paste` event (queued once).
    pub fn announce(s: *Selection) bool {
        if (s.read.stage != .done or s.read.announced) return false;
        s.read.announced = true;
        return true;
    }

    /// `req` through the out buffer; null when it can't take it now (or
    /// has no memory for it): the caller gives up on that step.
    fn put(cx: Ctx, req: []const u8) Connection.Error!?u64 {
        return cx.conn.send(req, &.{}) catch |e| switch (e) {
            error.Stalled, error.OutOfMemory => null,
            else => e,
        };
    }

    /// A SelectionNotify (the server's or the owner's): the step after it.
    /// False when it isn't this selection's to us.
    pub fn notify(s: *Selection, cx: Ctx, b: *const [32]u8) Connection.Error!bool {
        const n = parseNotify(b);
        // The clipboard manager's answer to `save`. None (the server's:
        // no manager; the manager's: it refuses, asked anything or not)
        // at once; a success (§ 2.2: any client can send it) only once
        // the manager asked for something: it can't have saved what it
        // never read, so another client can't fake one.
        if (s.which == .clipboard and n.requestor == cx.window and n.selection == cx.atoms.clipboard_manager) {
            if (n.target == cx.atoms.save_targets and s.saved == .waiting and (s.save_asked or n.property == 0)) {
                s.saved = if (n.property == 0) .refused else .done;
                if (n.property == 0) log.info("clipboard: no clipboard manager took the copy; it goes with the app", .{});
            }
            return true;
        }
        if (n.requestor != cx.window or n.selection != s.atom) return false;
        const rd = &s.read;
        const target = switch (rd.stage) {
            .targets => cx.atoms.targets,
            .data => rd.target,
            else => return true,
        };
        if (n.target != target) return true;
        if (n.property == 0) {
            if (rd.stage == .targets) return s.fallback(cx);
            s.finish(cx, false);
            return true;
        }
        // The property asked for, or nothing: the owner's timeout.
        if (n.property != s.property) return true;
        const was = rd.stage;
        rd.offset = 0;
        try s.get(cx, if (was == .targets) .targets_get else .data_get, if (was == .targets) max_targets else read_units);
        return true;
    }

    /// GetProperty (with delete) of the window's property from
    /// `offset`, as `stage`.
    fn get(s: *Selection, cx: Ctx, stage: Stage, units: u32) Connection.Error!void {
        const rd = &s.read;
        var b24: [24]u8 = undefined;
        rd.seq = try put(cx, getPropertyAt(&b24, cx.window, s.property, rd.offset, units, true)) orelse return s.cut(cx, "the X server can't take a request now");
        rd.stage = stage;
        rd.deadline = cx.now + s.read_timeout;
    }

    /// TARGETS refused (an old owner): UTF8_STRING asked alone, when text
    /// is wanted.
    fn fallback(s: *Selection, cx: Ctx) Connection.Error!bool {
        const rd = &s.read;
        for (rd.want[0..rd.want_len]) |i| if (formats.isText(cx.names.nameAt(i))) {
            try s.ask(cx, cx.atoms.utf8_string, i, false);
            return true;
        };
        s.finish(cx, false);
        return true;
    }

    /// ConvertSelection to `target`.
    fn ask(s: *Selection, cx: Ctx, target: u32, chosen: usize, latin1: bool) Connection.Error!void {
        const rd = &s.read;
        var b24: [24]u8 = undefined;
        rd.seq = try put(cx, convert(&b24, cx.window, s.atom, target, s.property, cx.time)) orelse return s.finish(cx, false);
        rd.stage = .data;
        rd.target = target;
        rd.chosen = chosen;
        rd.latin1 = latin1;
        rd.deadline = cx.now + s.read_timeout;
    }

    /// The first wanted type `offered` (TARGETS' atoms) lists: plain text
    /// as UTF8_STRING, text/plain;charset=utf-8, text/plain, then STRING.
    fn pick(s: *const Selection, cx: Ctx, offered: []const u8) ?struct { target: u32, chosen: usize, latin1: bool } {
        const rd = &s.read;
        for (rd.want[0..rd.want_len]) |i| {
            if (formats.isText(cx.names.nameAt(i))) {
                const order = [_]u32{ cx.atoms.utf8_string, cx.names.atomOf(formats.text), cx.names.atomOf("text/plain") };
                for (order) |a| if (has(offered, a)) return .{ .target = a, .chosen = i, .latin1 = false };
                if (has(offered, p.string)) return .{ .target = p.string, .chosen = i, .latin1 = true };
            } else if (has(offered, cx.names.atomAt(i))) return .{ .target = cx.names.atomAt(i), .chosen = i, .latin1 = false };
        }
        return null;
    }

    /// The target `pick` would ask of `offered` (atoms) for `wanted`:
    /// none, or unknown while a wanted name has no atom yet.
    fn best(s: *const Selection, cx: Ctx, offered: []const u32, wanted: []const []const u8) union(enum) { none, unknown, atom: u32 } {
        _ = s;
        const bytes = std.mem.sliceAsBytes(offered);
        for (wanted) |name| {
            if (formats.isText(name)) {
                const order = [_]u32{ cx.atoms.utf8_string, cx.names.atomOf(formats.text), cx.names.atomOf("text/plain"), p.string };
                for (order) |a| if (has(bytes, a)) return .{ .atom = a };
                for (order) |a| if (a == 0) return .unknown;
            } else {
                const a = cx.names.atomOf(name);
                if (a == 0) return .unknown;
                if (has(bytes, a)) return .{ .atom = a };
            }
        }
        return .none;
    }

    fn has(offered: []const u8, a: u32) bool {
        if (a == 0) return false;
        var i: usize = 0;
        while (i + 4 <= offered.len) : (i += 4) if (std.mem.readInt(u32, offered[i..][0..4], .little) == a) return true;
        return false;
    }

    /// A reply to one of ours (a GetProperty, GetSelectionOwner); false
    /// when `seq` isn't ours.
    pub fn reply(s: *Selection, cx: Ctx, seq: u64, bytes: []const u8) Connection.Error!bool {
        if (seq == s.owner_seq and s.owner_seq != 0) {
            s.owner_seq = 0;
            if (bytes.len >= 12 and std.mem.readInt(u32, bytes[8..12], .little) != cx.window and s.owned) {
                log.info("{t}: another client owns it since before our copy; the copy is dropped", .{s.which});
                s.dropItems();
            }
            return true;
        }
        if (s.multiple) |m| if (seq == m.seq) {
            s.multiple = null;
            try s.multiplePairs(cx, m.r, bytes);
            try s.nextMultiple(cx);
            return true;
        };
        const rd = &s.read;
        if (seq != rd.seq or rd.seq == 0) return false;
        rd.seq = 0;
        switch (rd.stage) {
            .targets_get, .data_get, .incr_get => {},
            else => return true,
        }
        const v = wire.propertyValue(bytes) catch {
            s.cut(cx, "a malformed property");
            return true;
        };
        switch (rd.stage) {
            .targets_get => {
                if (v.bytes_after != 0) try s.deleteOurs(cx);
                if (v.format != 32 or (v.type != p.atom and v.type != cx.atoms.targets)) {
                    log.info("{t}: the owner's TARGETS aren't atoms; nothing pasted", .{s.which});
                    s.finish(cx, false);
                    return true;
                }
                const offered = v.value[0 .. @as(usize, @min(v.value.len / 4, max_targets)) * 4];
                for (rd.offered[0 .. offered.len / 4], 0..) |*a, i| a.* = std.mem.readInt(u32, offered[4 * i ..][0..4], .little);
                rd.offered_len = offered.len / 4;
                const got = s.pick(cx, offered) orelse {
                    s.finish(cx, false);
                    return true;
                };
                try s.ask(cx, got.target, got.chosen, got.latin1);
            },
            .data_get => {
                if (v.type == cx.atoms.incr) {
                    if (rd.offset != 0 or v.format != 32 or v.value.len < 4) {
                        s.cut(cx, "a malformed INCR");
                        return true;
                    }
                    if (v.bytes_after != 0) try s.deleteOurs(cx);
                    rd.stage = .incr;
                    rd.deadline = cx.now + s.read_timeout;
                    return true;
                }
                try s.take(cx, v, .data_get);
            },
            .incr_get => {
                if (v.value.len == 0 and v.bytes_after == 0) {
                    s.finish(cx, true);
                    return true;
                }
                try s.take(cx, v, .incr_get);
            },
            else => unreachable,
        }
        return true;
    }

    /// A piece of the data: kept (within `read_limit`), then the rest of
    /// the property asked, or the next chunk waited for, or done.
    fn take(s: *Selection, cx: Ctx, v: wire.Property, stage: Stage) Connection.Error!void {
        const rd = &s.read;
        if (v.type != rd.target or v.format != 8) {
            if (v.bytes_after != 0) try s.deleteOurs(cx);
            return s.cut(cx, "a property of another type");
        }
        const room = s.read_limit - rd.bytes.items.len;
        rd.bytes.appendSlice(s.gpa, v.value[0..@min(v.value.len, room)]) catch {
            if (v.bytes_after != 0) try s.deleteOurs(cx);
            return s.cut(cx, "out of memory");
        };
        if (v.value.len > room or (v.bytes_after != 0 and v.bytes_after > s.read_limit - rd.bytes.items.len)) {
            if (v.bytes_after != 0) try s.deleteOurs(cx);
            return s.cut(cx, "more than max_read");
        }
        if (v.bytes_after == 0) {
            if (stage == .data_get) return s.finish(cx, true);
            rd.offset = 0;
            rd.stage = .incr;
            rd.deadline = cx.now + s.read_timeout;
            return;
        }
        // The rest of the property: whole units came, or it's malformed.
        if (v.value.len == 0 or v.value.len % 4 != 0) {
            try s.deleteOurs(cx);
            return s.cut(cx, "a malformed property");
        }
        rd.offset += @intCast(v.value.len / 4);
        try s.get(cx, stage, read_units);
    }

    /// DeleteProperty of ours: what's left of a property not read whole.
    fn deleteOurs(s: *Selection, cx: Ctx) Connection.Error!void {
        var b12: [12]u8 = undefined;
        _ = try put(cx, deleteProperty(&b12, cx.window, s.property));
    }

    /// The read cut short: what came is pasted (logged); a drop's
    /// (XdndSelection's) fails: part of a dropped file list or image is
    /// no drop.
    fn cut(s: *Selection, cx: Ctx, why: []const u8) void {
        if (s.which == .xdnd) {
            log.info("drag and drop: the drop's data cut short ({s}); refused", .{why});
        } else log.warn("{t}: pasting what came of the owner's data ({s})", .{ s.which, why });
        // An INCR owner left mid-way may append to our property still:
        // the next read goes into the other.
        switch (s.read.stage) {
            .incr, .incr_get => s.property = if (s.property == s.properties[0]) s.properties[1] else s.properties[0],
            else => {},
        }
        s.finish(cx, s.which != .xdnd and s.read.bytes.items.len > 0);
    }

    fn finish(s: *Selection, cx: Ctx, ok: bool) void {
        const rd = &s.read;
        rd.ok = ok;
        if (ok and rd.latin1) {
            const wide = fromLatin1(s.gpa, rd.bytes.items) catch blk: {
                log.warn("{t}: out of memory pasting; nothing pasted", .{s.which});
                rd.ok = false;
                break :blk null;
            };
            if (wide) |bytes| {
                rd.bytes.deinit(s.gpa);
                rd.bytes = .fromOwnedSlice(bytes);
            }
        }
        if (!rd.ok) rd.bytes.clearAndFree(s.gpa);
        rd.stage = .done;
        rd.seq = 0;
        rd.finished = cx.now;
        rd.announced = false;
    }

    /// A PropertyNotify from the server: our property's new value in an
    /// INCR read, a requestor's deleted in an INCR answer. False when it
    /// isn't one of ours.
    pub fn propertyChanged(s: *Selection, cx: Ctx, window: u32, property: u32, state: u8) Connection.Error!bool {
        if (window == cx.window and (property == s.properties[0] or property == s.properties[1])) {
            // The other one's: an old INCR owner's, nothing to read.
            if (property != s.property) return true;
            // While a GetProperty is on its way a new value is stray: it
            // reads what's there.
            if (state == new_value and s.read.stage == .incr) {
                s.read.offset = 0;
                try s.get(cx, .incr_get, read_units);
            }
            return true;
        }
        for (&s.transfers) |*t| if (t.requestor != 0 and t.requestor == window and t.property == property) {
            if (state == deleted) {
                s.heard(cx);
                try s.step(cx, t);
            }
            return true;
        };
        return false;
    }

    /// A SelectionRequest from the server: answered, or refused. False
    /// when it isn't this selection's.
    pub fn request(s: *Selection, cx: Ctx, b: *const [32]u8) Connection.Error!bool {
        const r = parseRequest(b);
        if (r.selection != s.atom) return false;
        s.heard(cx);
        try s.answer(cx, r);
        return true;
    }

    /// A request or chunk while `save` waits: the manager at work.
    fn heard(s: *Selection, cx: Ctx) void {
        if (s.saved != .waiting) return;
        s.save_heard = cx.now;
        s.save_asked = true;
    }

    fn answer(s: *Selection, cx: Ctx, r: Request) Connection.Error!void {
        // An obsolete requestor's None: the target's name (§ 2.2).
        const prop = if (r.property == 0) r.target else r.property;
        // One of our own windows (the main one, a popup's...) or the root
        // as requestor: answering would write its properties and, for
        // INCR, set then clear its event mask, which is ours: any client
        // could deafen us so. Dropped unanswered.
        if (cx.conn.owns(r.requestor) or r.requestor == cx.root) return;
        if (r.target == cx.atoms.multiple) return s.startMultiple(cx, r);
        if (try s.convertInto(cx, r, r.target, prop)) return s.notifyRequestor(cx, r, prop);
        return s.refuse(cx, r);
    }

    /// Whether `r` is ours to answer: we own the selection, as of a time
    /// at or after our copy.
    fn mayAnswer(s: *const Selection, cx: Ctx, r: Request) bool {
        return s.items != null and r.owner == cx.window and s.owned and (r.time == 0 or atOrAfter(r.time, s.owned_at));
    }

    /// `target` written into `prop` of `r`'s requestor (or its INCR
    /// begun), no notify; false when it isn't (refused, no room).
    fn convertInto(s: *Selection, cx: Ctx, r: Request, target: u32, prop: u32) Connection.Error!bool {
        // A new request for a property an answer still goes to: that
        // answer is over (the requestor asked again).
        for (&s.transfers) |*t| if (t.requestor == r.requestor and t.property == prop) try s.endTransfer(cx, t, true);
        if (!s.mayAnswer(cx, r)) return false;
        const it = s.items.?;
        const a = cx.atoms;
        if (target == a.targets) {
            var list: [max_targets]u32 = undefined;
            return s.respond(cx, r.requestor, prop, p.atom, 32, std.mem.sliceAsBytes(s.targetList(cx, &list, true)), null);
        }
        if (target == a.timestamp) return s.respond(cx, r.requestor, prop, p.integer, 32, std.mem.asBytes(&s.owned_at), null);
        if (target == p.string) {
            const text = it.find(formats.text) orelse return false;
            const latin = toLatin1(s.gpa, text) catch return false;
            return s.respond(cx, r.requestor, prop, p.string, 8, latin, latin);
        }
        // TEXT as UTF8_STRING; UTF8_STRING known from startup.
        if (target == a.text or target == a.utf8_string) {
            const text = it.find(formats.text) orelse return false;
            return s.respond(cx, r.requestor, prop, a.utf8_string, 8, text, null);
        }
        const name = cx.names.nameOf(target) orelse return false;
        const data = it.find(name) orelse return false;
        return s.respond(cx, r.requestor, prop, target, 8, data, null);
    }

    /// The targets the copy is offered as (TARGETS' answer); `meta`:
    /// TARGETS, TIMESTAMP and MULTIPLE too, else the data's alone
    /// (SAVE_TARGETS').
    pub fn targetList(s: *const Selection, cx: Ctx, list: *[max_targets]u32, meta: bool) []const u32 {
        const a = cx.atoms;
        var n: usize = 0;
        if (meta) for ([_]u32{ a.targets, a.timestamp, a.multiple }) |x| add(list, &n, x);
        // #933 review: nothing copied (the selection lost): no types.
        const items = s.items orelse return list[0..n];
        var types = items.types();
        while (types.next()) |t| add(list, &n, cx.names.atomOf(t));
        if (items.find(formats.text) != null) {
            add(list, &n, p.string);
            add(list, &n, a.text);
        }
        return list[0..n];
    }

    /// MULTIPLE (§ 2.6.2): its (target, property) pairs read from the
    /// requestor's property, answered once they come (`multiplePairs`).
    /// One read at a time: those come meanwhile queued, so answers keep
    /// the order asked (§ 2.2).
    // ponytail: past `max_multiple_queued` refused at once, ahead of the
    // queued ones' answers (a requestor flooding us).
    fn startMultiple(s: *Selection, cx: Ctx, r: Request) Connection.Error!void {
        if (s.multiple != null) {
            if (s.multiple_queued == max_multiple_queued) return s.refuse(cx, r);
            s.multiple_queue[s.multiple_queued] = r;
            s.multiple_queued += 1;
            return;
        }
        if (r.property == 0 or !s.mayAnswer(cx, r)) return s.refuse(cx, r);
        var b24: [24]u8 = undefined;
        const seq = try put(cx, getPropertyAt(&b24, r.requestor, r.property, 0, 2 * max_pairs, false)) orelse return s.refuse(cx, r);
        s.multiple = .{ .r = r, .seq = seq };
    }

    /// The first MULTIPLE queued started, once the one before is done.
    fn nextMultiple(s: *Selection, cx: Ctx) Connection.Error!void {
        while (s.multiple == null and s.multiple_queued > 0) {
            const r = s.multiple_queue[0];
            std.mem.copyForwards(Request, s.multiple_queue[0 .. s.multiple_queued - 1], s.multiple_queue[1..s.multiple_queued]);
            s.multiple_queued -= 1;
            try s.startMultiple(cx, r);
        }
    }

    /// The pairs of a MULTIPLE request (GetProperty's reply): each
    /// converted, those that weren't None in the list written back, then
    /// one notify. A list that isn't ATOM_PAIR pairs within `max_pairs`
    /// is refused whole.
    fn multiplePairs(s: *Selection, cx: Ctx, r: Request, bytes: []const u8) Connection.Error!void {
        const a = cx.atoms;
        // The copy lost (or another made) while the list was read.
        if (!s.mayAnswer(cx, r)) return s.refuse(cx, r);
        const v = wire.propertyValue(bytes) catch return s.refuse(cx, r);
        var list: [2 * max_pairs]u32 = undefined;
        // ATOM_PAIR as § 2.6.2 says; ATOM too, as GTK takes it.
        if ((v.type != a.atom_pair and v.type != p.atom) or v.format != 32 or v.bytes_after != 0 or v.value.len == 0 or v.value.len % 8 != 0 or v.value.len > 4 * list.len) {
            log.info("{t}: a MULTIPLE request's pairs aren't atom pairs within {d}; refused", .{ s.which, max_pairs });
            return s.refuse(cx, r);
        }
        const pairs = list[0 .. v.value.len / 4];
        for (pairs, 0..) |*x, i| x.* = std.mem.readInt(u32, v.value[4 * i ..][0..4], .little);
        var changed = false;
        var i: usize = 0;
        while (i < pairs.len) : (i += 2) {
            // A pair without a property not done, nor a nested MULTIPLE
            // (`convertInto` has no answer for it).
            const done = pairs[i + 1] != 0 and try s.convertInto(cx, r, pairs[i], pairs[i + 1]);
            if (!done) {
                pairs[i + 1] = 0;
                changed = true;
            }
        }
        // ponytail: a pair is done once its ChangeProperty is queued; a
        // BadAlloc for it (ICCCM § 2.5) isn't tied back to the pair, so
        // the notify still names it (single conversions alike). The
        // notify after a round trip (GetInputFocus) would catch it.
        // The list and the notify, or neither: refused, the INCR
        // answers its pairs began ended (nothing would read them).
        if (!cx.conn.fits(@as(usize, if (changed) 24 + 4 * pairs.len else 0) + 44)) return s.refuseMultiple(cx, r, pairs);
        if (changed) {
            const req = changeProperty(cx.scratch, cx.conn.setup.maximum_request_length, r.requestor, r.property, a.atom_pair, 32, false, std.mem.sliceAsBytes(pairs)) catch return s.refuseMultiple(cx, r, pairs);
            _ = try put(cx, req) orelse return s.refuseMultiple(cx, r, pairs);
        }
        try s.notifyRequestor(cx, r, r.property);
    }

    /// A MULTIPLE refused after its pairs were converted: the answers
    /// they began by INCR ended.
    fn refuseMultiple(s: *Selection, cx: Ctx, r: Request, pairs: []const u32) Connection.Error!void {
        try s.refuse(cx, r);
        var i: usize = 1;
        while (i < pairs.len) : (i += 2) if (pairs[i] != 0) {
            for (&s.transfers) |*t| if (t.requestor == r.requestor and t.property == pairs[i]) try s.endTransfer(cx, t, true);
        };
    }

    fn add(list: *[max_targets]u32, n: *usize, a: u32) void {
        if (a == 0 or n.* == list.len) return;
        for (list[0..n.*]) |x| if (x == a) return;
        list[n.*] = a;
        n.* += 1;
    }

    /// The largest chunk a request carries.
    fn chunk(cx: Ctx) usize {
        return (cx.scratch.len - 24) & ~@as(usize, 3);
    }

    /// `data` into `requestor`'s `prop`, INCR when it's longer than a
    /// request (its size written, the chunks after); false when the out
    /// buffer, the transfers or memory can't take it. `made`: data
    /// allocated for it, owned from here.
    fn respond(s: *Selection, cx: Ctx, requestor: u32, prop: u32, @"type": u32, format: u8, data: []const u8, made: ?[]u8) Connection.Error!bool {
        const c = cx.conn;
        const units = c.setup.maximum_request_length;
        if (data.len <= chunk(cx)) {
            defer if (made) |m| s.gpa.free(m);
            if (!c.fits(24 + wire.pad4(data.len) + 44)) return false;
            const req = changeProperty(cx.scratch, units, requestor, prop, @"type", format, false, data) catch unreachable;
            return try put(cx, req) != null;
        }
        const slot = for (&s.transfers) |*t| {
            if (t.requestor == 0) break t;
        } else {
            if (made) |m| s.gpa.free(m);
            log.info("{t}: {d} answers going already; one more refused", .{ s.which, max_transfers });
            return false;
        };
        const own = made orelse s.gpa.dupe(u8, data) catch {
            log.warn("{t}: out of memory answering a paste; refused", .{s.which});
            return false;
        };
        if (!c.fits(16 + 28 + 44)) {
            s.gpa.free(own);
            return false;
        }
        // The requestor's deletes heard before the size is written (§ 2.7.2).
        var b16: [16]u8 = undefined;
        _ = try put(cx, eventMask(&b16, requestor, PropertyChangeMask)) orelse {
            s.gpa.free(own);
            return false;
        };
        for (&s.unmask) |*u| if (u.* == requestor) {
            u.* = 0;
        };
        var b28: [28]u8 = undefined;
        const size: u32 = @intCast(@min(own.len, std.math.maxInt(u32)));
        _ = try put(cx, changeProperty(&b28, units, requestor, prop, cx.atoms.incr, 32, false, std.mem.asBytes(&size)) catch unreachable) orelse {
            s.gpa.free(own);
            return false;
        };
        slot.* = .{ .requestor = requestor, .property = prop, .type = @"type", .data = own, .deadline = cx.now + s.serve_timeout };
        return true;
    }

    fn notifyRequestor(s: *Selection, cx: Ctx, r: Request, prop: u32) Connection.Error!void {
        _ = s;
        var b44: [44]u8 = undefined;
        const ev = notifyEvent(.{ .time = r.time, .requestor = r.requestor, .selection = r.selection, .target = r.target, .property = prop });
        _ = try put(cx, sendEvent(&b44, r.requestor, 0, &ev));
    }

    /// SelectionNotify with property None.
    fn refuse(s: *Selection, cx: Ctx, r: Request) Connection.Error!void {
        _ = s;
        var b44: [44]u8 = undefined;
        const ev = notifyEvent(.{ .time = r.time, .requestor = r.requestor, .selection = r.selection, .target = r.target, .property = 0 });
        _ = try put(cx, sendEvent(&b44, r.requestor, 0, &ev));
    }

    /// The next chunk of `t` (after the requestor deleted the last), a
    /// zero-length one after the data, which ends it.
    fn step(s: *Selection, cx: Ctx, t: *Transfer) Connection.Error!void {
        const n = @min(chunk(cx), t.data.len - t.sent);
        t.owed = true;
        if (!cx.conn.fits(24 + wire.pad4(n))) return;
        const req = changeProperty(cx.scratch, cx.conn.setup.maximum_request_length, t.requestor, t.property, t.type, 8, true, t.data[t.sent..][0..n]) catch unreachable;
        _ = try put(cx, req) orelse return;
        t.owed = false;
        t.deadline = cx.now + s.serve_timeout;
        if (n == 0) return s.endTransfer(cx, t, true);
        t.sent += n;
    }

    /// Ends `t`; `restore`: our event mask on the requestor taken back
    /// when no other answer goes to it.
    fn endTransfer(s: *Selection, cx: Ctx, t: *Transfer, restore: bool) Connection.Error!void {
        const window = t.requestor;
        s.gpa.free(t.data);
        t.* = .{};
        if (!restore) return;
        if (s.answering(cx, window)) return;
        var b16: [16]u8 = undefined;
        if (try put(cx, eventMask(&b16, window, 0)) != null) return;
        for (&s.unmask) |*u| if (u.* == 0 or u.* == window) {
            u.* = window;
            return;
        };
        // ponytail: past 2 * max_transfers owed, the mask stays on that
        // requestor (we hear its property changes, nothing more).
        log.info("{t}: too many requestors' masks owed; one left", .{s.which});
    }

    /// Whether an answer of either selection still goes to `window`.
    fn answering(s: *const Selection, cx: Ctx, window: u32) bool {
        for (s.transfers) |o| if (o.requestor == window) return true;
        for (cx.answers) |list| if (list) |l| for (l) |o| if (o.requestor == window) return true;
        return false;
    }

    /// The masks owed back, as the out buffer takes them; those a new
    /// answer goes to meanwhile dropped (it puts its mask back).
    fn unmaskOwed(s: *Selection, cx: Ctx) Connection.Error!void {
        for (&s.unmask) |*u| if (u.* != 0) {
            if (!s.answering(cx, u.*)) {
                var b16: [16]u8 = undefined;
                _ = try put(cx, eventMask(&b16, u.*, 0)) orelse return;
            }
            u.* = 0;
        };
    }

    /// A SelectionClear from the server: another client owns it since
    /// `time` (at or after ours: an older one is for an earlier copy).
    pub fn clear(s: *Selection, cx: Ctx, b: *const [32]u8) bool {
        if (card32(b, 12) != s.atom) return false;
        if (card32(b, 8) == cx.window and s.owned and atOrAfter(card32(b, 4), s.owned_at)) {
            s.dropItems();
            // While `save` waits, nothing left to hand over: done when
            // the manager asked (managers own the clipboard once they
            // have it), else refused.
            if (s.saved == .waiting) s.saved = if (s.save_asked) .done else .refused;
        }
        return true;
    }

    /// An error for one of ours: a read's request ends it; BadWindow for
    /// a requestor's window (gone) ends its answers, logged at info. False
    /// when it isn't ours.
    pub fn failed(s: *Selection, cx: Ctx, seq: u64, b: []const u8) Connection.Error!bool {
        if (s.read.seq != 0 and seq == s.read.seq) {
            s.read.seq = 0;
            s.cut(cx, "the X server refused a request");
            return true;
        }
        if (seq == s.owner_seq and s.owner_seq != 0) {
            s.owner_seq = 0;
            return true;
        }
        // A MULTIPLE request's list unread: its requestor gone (BadWindow,
        // nothing sent to it), else refused.
        if (s.multiple) |m| if (seq == m.seq) {
            s.multiple = null;
            if (b.len < 2 or b[1] != BadWindow) try s.refuse(cx, m.r);
            try s.nextMultiple(cx);
            return true;
        };
        if (b.len < 11 or b[1] != BadWindow) return false;
        const window = std.mem.readInt(u32, b[4..8], .little);
        if (window == cx.window or window == 0) return false;
        switch (b[10]) {
            2, 18, 19, 25 => {},
            else => return false,
        }
        // #933 review: logged only when it was a requestor of ours (an
        // XDND peer's window gone comes here too).
        var hit = false;
        for (&s.transfers) |*t| if (t.requestor == window) {
            hit = true;
            try s.endTransfer(cx, t, false);
        };
        for (&s.unmask) |*u| if (u.* == window) {
            hit = true;
            u.* = 0;
        };
        if (hit) log.info("{t}: a requestor's window is gone", .{s.which});
        return true;
    }

    /// Gives up on a read or answer past its time, and sends owed chunks
    /// the out buffer now takes.
    pub fn tick(s: *Selection, cx: Ctx) Connection.Error!void {
        const rd = &s.read;
        switch (rd.stage) {
            .idle, .done => {},
            else => if (cx.now >= rd.deadline) {
                log.warn("{t}: the owner sent nothing for {d} ms", .{ s.which, s.read_timeout });
                try s.deleteOurs(cx);
                s.cut(cx, "timed out");
            },
        }
        for (&s.transfers) |*t| if (t.requestor != 0) {
            if (t.owed) try s.step(cx, t);
            if (t.requestor != 0 and cx.now >= t.deadline) {
                log.info("{t}: a requestor took nothing for {d} ms; giving up on it", .{ s.which, s.serve_timeout });
                try s.endTransfer(cx, t, true);
            }
        };
        try s.unmaskOwed(cx);
        try s.relinquishOwed(cx);
    }

    /// Hands the copy to a clipboard manager, so it outlives the app
    /// (https://www.freedesktop.org/wiki/ClipboardManager/): the types
    /// copied in the window's SAVE_TARGETS (ATOM), then ConvertSelection
    /// of CLIPBOARD_MANAGER to SAVE_TARGETS at the copy's input time; the
    /// manager asks for each (often by MULTIPLE) and answers with a
    /// SelectionNotify (`notify`); no manager, the server's None. False
    /// with nothing owned or no room in the out buffer: nothing sent.
    pub fn save(s: *Selection, cx: Ctx) Connection.Error!bool {
        if (!s.owned or s.items == null or cx.time == 0) return false;
        var list: [max_targets]u32 = undefined;
        const data = std.mem.sliceAsBytes(s.targetList(cx, &list, false));
        if (!cx.conn.fits(24 + data.len + 24)) return false;
        const a = cx.atoms;
        const req = changeProperty(cx.scratch, cx.conn.setup.maximum_request_length, cx.window, a.save_targets, p.atom, 32, false, data) catch return false;
        cx.conn.reserve(24 + data.len + 24) catch return false;
        _ = try cx.conn.send(req, &.{});
        var b24: [24]u8 = undefined;
        _ = try cx.conn.send(convert(&b24, cx.window, a.clipboard_manager, a.save_targets, a.save_targets, cx.time), &.{});
        s.saved = .waiting;
        s.save_started = cx.now;
        s.save_heard = cx.now;
        s.save_asked = false;
        return true;
    }

    /// Milliseconds left of waiting for the clipboard manager `save`
    /// asked: `save_idle` after its last request or chunk, `save_total`
    /// in all; null once it answered or the time is up (logged).
    pub fn saving(s: *Selection, now: i64) ?i64 {
        if (s.saved != .waiting) return null;
        const left = @min(s.save_heard + s.save_idle, s.save_started + s.save_total) - now;
        if (left > 0) return left;
        s.saved = .timed_out;
        log.info("clipboard: the clipboard manager didn't finish; the copy goes with the app", .{});
        return null;
    }

    /// Milliseconds until `tick` gives up on something, if anything waits.
    pub fn timeout(s: *const Selection, now: i64) ?i64 {
        var due: ?i64 = switch (s.read.stage) {
            .idle, .done => null,
            else => s.read.deadline,
        };
        for (s.transfers) |t| if (t.requestor != 0) {
            due = if (due) |d| @min(d, t.deadline) else t.deadline;
        };
        return if (due) |d| @max(0, d - now) else null;
    }
};

const testing = std.testing;
const Fake = @import("test_server.zig").Fake;

test "x11 selection: Latin-1 both ways: what it lacks as ?, invalid UTF-8 too, bytes past 0x7f as two" {
    const gpa = testing.allocator;
    const l = try toLatin1(gpa, "caf\u{e9} \u{20ac}5 \xff!");
    defer gpa.free(l);
    try testing.expectEqualSlices(u8, "caf\xe9 ?5 ?!", l);
    const u = try fromLatin1(gpa, "caf\xe9 \xff\x7f");
    defer gpa.free(u);
    try testing.expectEqualStrings("caf\u{e9} \u{ff}\x7f", u);
    const empty = try toLatin1(gpa, "");
    defer gpa.free(empty);
    try testing.expectEqual(0, empty.len);
    // Every byte back through UTF-8 and again.
    var all: [256]u8 = undefined;
    for (&all, 0..) |*b, i| b.* = @intCast(i);
    const wide = try fromLatin1(gpa, &all);
    defer gpa.free(wide);
    try testing.expect(std.unicode.utf8ValidateSlice(wide));
    const back = try toLatin1(gpa, wide);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, &all, back);
    try testing.checkAllAllocationFailures(gpa, struct {
        fn f(a: std.mem.Allocator) !void {
            a.free(try toLatin1(a, "h\u{e9}"));
            a.free(try fromLatin1(a, "h\xe9"));
        }
    }.f, .{});
}

test "x11 selection: requests and events encoded and read as the protocol lays them out" {
    var b44: [44]u8 = undefined;
    const ev = notifyEvent(.{ .time = 7, .requestor = 0x77, .selection = 1, .target = 0x105, .property = 0x106 });
    try testing.expectEqual(31, ev[0]);
    try testing.expectEqual(Notify{ .time = 7, .requestor = 0x77, .selection = 1, .target = 0x105, .property = 0x106 }, parseNotify(&ev));
    const se = sendEvent(&b44, 0x77, 0, &ev);
    try testing.expectEqualSlices(u8, &.{ 25, 0, 11, 0, 0x77, 0, 0, 0, 0, 0, 0, 0 }, se[0..12]);
    try testing.expectEqualSlices(u8, &ev, se[12..44]);
    var rq: [32]u8 = @splat(0);
    rq[0] = 30;
    for ([_]u32{ 9, 0x400001, 0x77, 1, 0x105, 0x106 }, 0..) |v, i| std.mem.writeInt(u32, rq[4 + 4 * i ..][0..4], v, .little);
    try testing.expectEqual(Request{ .time = 9, .owner = 0x400001, .requestor = 0x77, .selection = 1, .target = 0x105, .property = 0x106 }, parseRequest(&rq));
    var b16: [16]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 22, 0, 4, 0, 1, 0, 0x40, 0, 1, 0, 0, 0, 5, 0, 0, 0 }, setOwner(&b16, 0x400001, 1, 5));
    var b8: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 23, 0, 2, 0, 1, 0, 0, 0 }, getOwner(&b8, 1));
    var b24: [24]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 24, 0, 6, 0, 1, 0, 0x40, 0, 1, 0, 0, 0, 2, 1, 0, 0, 3, 1, 0, 0, 0, 0, 0, 0 }, convert(&b24, 0x400001, 1, 0x102, 0x103, 0));
    try testing.expectEqualSlices(u8, &.{ 20, 1, 6, 0, 1, 0, 0x40, 0, 3, 1, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 1, 0 }, getPropertyAt(&b24, 0x400001, 0x103, 2, 65536, true));
    try testing.expectEqual(0, getPropertyAt(&b24, 1, 2, 0, 1, false)[1]);
    var b12: [12]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 19, 0, 3, 0, 0x77, 0, 0, 0, 3, 1, 0, 0 }, deleteProperty(&b12, 0x77, 0x103));
    var b16m: [16]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 2, 0, 4, 0, 0x77, 0, 0, 0, 0, 8, 0, 0, 0, 0, 0x40, 0 }, eventMask(&b16m, 0x77, 1 << 22));
    var big: [64]u8 = undefined;
    const cp = try changeProperty(&big, 0xffff, 0x77, 0x103, 31, 8, true, "abcde");
    try testing.expectEqualSlices(u8, &.{ 18, 2, 8, 0, 0x77, 0, 0, 0, 3, 1, 0, 0, 31, 0, 0, 0, 8, 0, 0, 0, 5, 0, 0, 0, 'a', 'b', 'c', 'd', 'e', 0, 0, 0 }, cp);
    const cp32 = try changeProperty(&big, 0xffff, 0x77, 0x103, 4, 32, false, std.mem.asBytes(&@as(u32, 9)));
    try testing.expectEqual(0, cp32[1]);
    try testing.expectEqual(1, std.mem.readInt(u32, cp32[20..24], .little)); // one 32-bit item
    try testing.expectError(error.TooLarge, changeProperty(&big, 0xffff, 0x77, 0x103, 31, 8, false, &@as([48]u8, @splat(0))));
    try testing.expectError(error.TooLarge, changeProperty(&big, 7, 0x77, 0x103, 31, 8, false, "abcde"));
}

test "x11 selection: Names intern a name once, refuse invalid ones and past max, take replies by sequence" {
    const f = try Fake.start(.{});
    defer f.stop();
    var c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    defer c.close();
    f.flusher = &c;
    var n: Names = .{};
    const html = (try n.intern(&c, "text/html")).?;
    try testing.expectEqual(html, (try n.intern(&c, "text/html")).?);
    const png = (try n.intern(&c, "image/png")).?;
    try testing.expect(png != html);
    try testing.expectEqual(null, try n.intern(&c, ""));
    try testing.expectEqual(null, try n.intern(&c, "bad\ntype"));
    try f.waitSeq(c.sent);
    try testing.expectEqual(2, f.count(16, null)); // once each
    try testing.expectEqual(0, n.atomAt(html)); // until its reply
    try testing.expectEqualStrings("text/html", n.nameAt(html));
    // The replies, in any order the test takes them.
    var replies: usize = 0;
    for (0..200) |_| {
        try f.waitSeq(c.sent);
        _ = try c.receive();
        while (try c.next()) |m| {
            if (m.kind == .reply and n.reply(m.seq, m.bytes)) replies += 1;
        }
        if (replies == 2) break;
    }
    try testing.expectEqual(2, replies);
    try testing.expectEqual(f.atom("text/html"), n.atomAt(html));
    try testing.expectEqual(f.atom("image/png"), n.atomOf("image/png"));
    try testing.expectEqual(0, n.atomOf("text/plain"));
    try testing.expectEqualStrings("image/png", n.nameOf(f.atom("image/png")).?);
    try testing.expectEqual(null, n.nameOf(0));
    try testing.expectEqual(null, n.nameOf(0x12345));
    try testing.expect(!n.reply(9999, &@as([32]u8, @splat(0))));
    // A failed one has no atom; past max, nothing more is held.
    const x = (try n.intern(&c, "x/failed")).?;
    try testing.expect(n.failed(c.sent));
    try testing.expectEqual(0, n.atomAt(x));
    try testing.expect(!n.failed(c.sent));
    var name_buf: [16]u8 = undefined;
    while (n.len < Names.max) _ = try n.intern(&c, try std.fmt.bufPrint(&name_buf, "x/{d}", .{n.len}));
    try testing.expectEqual(null, try n.intern(&c, "x/more"));
    try testing.expectEqual(html, (try n.intern(&c, "text/html")).?);
}

const Window = @import("Window.zig");
const test_server = @import("test_server.zig");

/// Another client's window (test-only).
const other = 0x777;

/// A window on the fake, its requests flushed as the fake waits.
fn openOn(f: *Fake) !Window {
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    var w = try Window.open(testing.allocator, c, "Hello");
    errdefer w.close();
    f.flusher = w.conn;
    try turns(f, &w, 5);
    return w;
}

/// The fake reads all the window sent, then the window reads what came.
fn turn(f: *Fake, w: *Window) !void {
    try f.waitSeq(w.conn.sent);
    // A large reply is read as it's written.
    for (0..5000) |_| {
        _ = try w.wait(0);
        if (f.answeredUpTo(w.conn.sent)) break;
    }
    _ = try w.wait(0);
}

fn turns(f: *Fake, w: *Window, n: usize) !void {
    for (0..n) |_| try turn(f, w);
}

/// How many `paste` events the window has (the others dropped).
fn pastes(w: *Window) usize {
    var n: usize = 0;
    while (w.nextEvent()) |e| n += @intFromBool(e == .paste);
    return n;
}

/// The SelectionNotify events the window sent to `dest`, in order.
fn notifies(f: *Fake, dest: u32, out: []Notify) []Notify {
    var reqs: [1024]test_server.Request = undefined;
    var n: usize = 0;
    for (f.requests(&reqs)) |r| if (r.opcode == 25 and r.card32(4) == dest and r.bytes[12] == 31 and n < out.len) {
        out[n] = parseNotify(r.bytes[12..44]);
        n += 1;
    };
    return out[0..n];
}

/// A SelectionRequest of the clipboard from `other` (test-only).
fn ask_(w: *const Window, target: u32, prop: u32, time: u32) [32]u8 {
    return test_server.selectionRequest(time, w.window, other, w.atoms.clipboard, target, prop);
}

/// The atoms of a property's value.
fn atomsOf(v: []const u8, out: []u32) []u32 {
    const n = @min(v.len / 4, out.len);
    for (out[0..n], 0..) |*a, i| a.* = std.mem.readInt(u32, v[4 * i ..][0..4], .little);
    return out[0..n];
}

fn hasAtom(list: []const u32, a: u32) bool {
    return std.mem.indexOfScalar(u32, list, a) != null;
}

/// The requests with `opcode` on `window` (their first CARD32).
fn countOn(f: *Fake, opcode: u8, window: u32) usize {
    var reqs: [1024]test_server.Request = undefined;
    var n: usize = 0;
    for (f.requests(&reqs)) |r| n += @intFromBool(r.opcode == opcode and r.card32(4) == window);
    return n;
}

test "x11 clipboard: a copy owns CLIPBOARD at the latest input's time, its types interned first; before any input it stays in the window" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    const gpa = testing.allocator;
    try testing.expect(!try w.setClipboard("early"));
    const early = (try w.readClipboard(gpa)).?;
    defer gpa.free(early);
    try testing.expectEqualStrings("early", early);
    try turns(f, &w, 2);
    try testing.expectEqual(0, f.count(22, null));
    w.input_time = 1234;
    try testing.expect(try w.setClipboard("hello"));
    try turns(f, &w, 3);
    const so = f.nth(22, null, -1).?;
    try testing.expectEqual([3]u32{ w.window, f.atom("CLIPBOARD"), 1234 }, [3]u32{ so.card32(4), so.card32(8), so.card32(12) });
    try testing.expectEqual(2, f.count(23, null)); // GetSelectionOwner: _NET_WM_CM_S0 at open, then it took
    try testing.expect(w.clipboard.owned);
    const own = (try w.readClipboard(gpa)).?;
    defer gpa.free(own);
    try testing.expectEqualStrings("hello", own);
    try testing.expectEqual(0, f.count(24, null)); // our own: no ConvertSelection
    // Plain text's names interned before the server made us the owner.
    var reqs: [1024]test_server.Request = undefined;
    var interned: usize = 0;
    for (f.requests(&reqs)) |r| if (r.opcode == 16 and r.seq < so.seq) {
        const name = r.bytes[8..][0..r.card16(4)];
        for (formats.text_types) |t| interned += @intFromBool(std.mem.eql(u8, name, t));
    };
    try testing.expect(interned >= 1);
    try testing.expect(f.atom(formats.text) != 0 and f.atom("text/plain") != 0);
    // Several formats; an invalid type refused, the last copy kept.
    try testing.expect(try w.setClipboardData(&.{ .{ .mime = "text/html", .data = "<b>hi</b>" }, .{ .mime = formats.text, .data = "hi" } }));
    try testing.expectError(error.InvalidFormat, w.setClipboardData(&.{.{ .mime = "bad\n", .data = "x" }}));
    const html = (try w.readClipboardData(gpa, &.{"text/html"})).?;
    defer gpa.free(html.data);
    try testing.expectEqualStrings("<b>hi</b>", html.data);
    try testing.expectEqual(null, try w.readClipboardData(gpa, &.{"image/png"}));
}

test "x11 clipboard: a copy another client owns meanwhile (GetSelectionOwner says so) is dropped" {
    const f = try Fake.start(.{ .steal_selection = true });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 5;
    try testing.expect(try w.setClipboard("lost"));
    try turns(f, &w, 3);
    try testing.expect(!w.clipboard.owned);
    try testing.expectEqual(null, w.clipboard.items);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator)); // the owner's, read
    try turns(f, &w, 1);
    try testing.expectEqual(1, f.count(24, null));
}

test "x11 clipboard: TARGETS lists every type, plain text's names, STRING and TEXT; TIMESTAMP the time it was copied" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    _ = try w.setClipboardData(&.{ .{ .mime = "text/html", .data = "<i>x</i>" }, .{ .mime = formats.text, .data = "x" } });
    try turns(f, &w, 3);
    f.send(&ask_(&w, w.atoms.targets, 0x500, 60));
    try turns(f, &w, 2);
    var buf: [1024]u8 = undefined;
    const t = f.property(other, 0x500, &buf).?;
    try testing.expectEqual([2]u32{ p.atom, 32 }, [2]u32{ t.type, t.format });
    var list: [64]u32 = undefined;
    const got = atomsOf(t.data, &list);
    for ([_]u32{ w.atoms.targets, w.atoms.timestamp, w.atoms.multiple, f.atom("text/html"), f.atom(formats.text), f.atom("UTF8_STRING"), f.atom("text/plain"), p.string, w.atoms.text }) |a| try testing.expect(hasAtom(got, a));
    try testing.expectEqual(9, got.len); // each once, MULTIPLE too
    var ns: [8]Notify = undefined;
    try testing.expectEqualSlices(Notify, &.{.{ .time = 60, .requestor = other, .selection = w.atoms.clipboard, .target = w.atoms.targets, .property = 0x500 }}, notifies(f, other, &ns));
    f.send(&ask_(&w, w.atoms.timestamp, 0x501, 0));
    try turns(f, &w, 2);
    const ts = f.property(other, 0x501, &buf).?;
    try testing.expectEqual([2]u32{ p.integer, 32 }, [2]u32{ ts.type, ts.format });
    try testing.expectEqual(50, std.mem.readInt(u32, ts.data[0..4], .little));
}

test "x11 clipboard: each target answered as its type; unknown ones, before the copy, another owner's and a sent request refused or passed over" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    _ = try w.setClipboardData(&.{ .{ .mime = formats.text, .data = "h\u{e9}llo \u{20ac}" }, .{ .mime = "text/html", .data = "<p>" } });
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    const cases = [_]struct { target: u32, type: u32, data: []const u8 }{
        .{ .target = utf8_string, .type = utf8_string, .data = "h\u{e9}llo \u{20ac}" },
        .{ .target = f.atom("text/plain"), .type = f.atom("text/plain"), .data = "h\u{e9}llo \u{20ac}" },
        .{ .target = f.atom(formats.text), .type = f.atom(formats.text), .data = "h\u{e9}llo \u{20ac}" },
        .{ .target = p.string, .type = p.string, .data = "h\xe9llo ?" },
        .{ .target = w.atoms.text, .type = utf8_string, .data = "h\u{e9}llo \u{20ac}" },
        .{ .target = f.atom("text/html"), .type = f.atom("text/html"), .data = "<p>" },
    };
    var buf: [256]u8 = undefined;
    for (cases, 0..) |c, i| {
        const prop: u32 = @intCast(0x600 + i);
        f.send(&ask_(&w, c.target, prop, 60));
        try turns(f, &w, 2);
        const got = f.property(other, prop, &buf) orelse return error.TestUnexpectedResult;
        try testing.expectEqual([2]u32{ c.type, 8 }, [2]u32{ got.type, got.format });
        try testing.expectEqualSlices(u8, c.data, got.data);
    }
    var ns: [16]Notify = undefined;
    try testing.expectEqual(cases.len, notifies(f, other, &ns).len);
    // Refused: a type not copied (or not interned), a time before the
    // copy, a request naming another owner, MULTIPLE.
    var refused = [_][32]u8{
        ask_(&w, f.atom("image/png") | 0x9000, 0x700, 60),
        ask_(&w, utf8_string, 0x701, 40),
        test_server.selectionRequest(60, 0x888, other, w.atoms.clipboard, utf8_string, 0x702),
        ask_(&w, 0x9998, 0x703, 60),
    };
    for (&refused) |*r| f.send(r);
    try turns(f, &w, 2);
    const all = notifies(f, other, &ns);
    try testing.expectEqual(cases.len + refused.len, all.len);
    for (all[cases.len..]) |n| try testing.expectEqual(0, n.property);
    for (0x700..0x704) |prop| try testing.expectEqual(null, f.property(other, @intCast(prop), &buf));
    // Another client's SendEvent of one: not the server's, not answered.
    var sent = ask_(&w, utf8_string, 0x704, 60);
    sent[0] |= 0x80;
    f.send(&sent);
    try turns(f, &w, 2);
    try testing.expectEqual(all.len, notifies(f, other, &ns).len);
    // A PRIMARY request isn't the clipboard's: nothing copied there.
    f.send(&test_server.selectionRequest(60, w.window, other, p.primary, utf8_string, 0x705));
    try turns(f, &w, 2);
    try testing.expectEqual(0, notifies(f, other, &ns)[all.len].property);
}

test "x11 clipboard: a request with property None is answered in the target's own name" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    _ = try w.setClipboard("old client");
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    f.send(&ask_(&w, utf8_string, 0, 60));
    try turns(f, &w, 2);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("old client", f.property(other, utf8_string, &buf).?.data);
    var ns: [2]Notify = undefined;
    try testing.expectEqual(utf8_string, notifies(f, other, &ns)[0].property);
}

/// `n` bytes of a pattern (test-only).
fn pattern(buf: []u8) []u8 {
    for (buf, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
    return buf;
}

test "x11 clipboard: INCR answers: the size, a chunk after each delete, a zero-length end, our mask on the requestor put back" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    f.send(&ask_(&w, utf8_string, 0x500, 60));
    try turns(f, &w, 2);
    const mask = f.nth(2, null, -1).?;
    try testing.expectEqual([3]u32{ other, 0x800, 1 << 22 }, [3]u32{ mask.card32(4), mask.card32(8), mask.card32(12) });
    var buf: [8192]u8 = undefined;
    const incr = f.property(other, 0x500, &buf).?;
    try testing.expectEqual([2]u32{ w.atoms.incr, 32 }, [2]u32{ incr.type, incr.format });
    try testing.expectEqual(10_000, std.mem.readInt(u32, incr.data[0..4], .little));
    var ns: [2]Notify = undefined;
    try testing.expectEqual(0x500, notifies(f, other, &ns)[0].property);
    // The requestor reads and deletes each piece.
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    var chunks: usize = 0;
    while (true) {
        f.deleteProperty(other, 0x500, true);
        try turns(f, &w, 2);
        const c = f.property(other, 0x500, &buf) orelse return error.TestUnexpectedResult;
        try testing.expectEqual([2]u32{ utf8_string, 8 }, [2]u32{ c.type, c.format });
        if (c.len == 0) break;
        try testing.expect(c.len <= 4096 - 24);
        try got.appendSlice(testing.allocator, c.data);
        chunks += 1;
    }
    try testing.expectEqual(3, chunks);
    try testing.expectEqualSlices(u8, &big, got.items);
    const back = f.nth(2, null, -1).?;
    try testing.expectEqual([3]u32{ other, 0x800, 0 }, [3]u32{ back.card32(4), back.card32(8), back.card32(12) });
    for (w.clipboard.transfers) |t| try testing.expectEqual(0, t.requestor);
    // A delete after the end is nothing.
    const sent = w.conn.sent;
    f.deleteProperty(other, 0x500, true);
    try turns(f, &w, 2);
    try testing.expectEqual(sent, w.conn.sent);
}

test "x11 clipboard: a request naming our own window or the root as requestor is refused, their event masks never touched" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    for ([_]u32{ w.window, w.root }) |who| {
        const before = f.count(2, null); // ChangeWindowAttributes
        f.send(&test_server.selectionRequest(60, w.window, who, w.atoms.clipboard, utf8_string, 0x500));
        try turns(f, &w, 2);
        try testing.expectEqual(before, f.count(2, null));
        var buf: [64]u8 = undefined;
        try testing.expect(f.property(who, 0x500, &buf) == null);
        for (w.clipboard.transfers) |t| try testing.expectEqual(0, t.requestor);
    }
}

test "x11 clipboard: INCR answers end when the requestor is gone (BadWindow, quiet), never deletes (timeout, mask back), or one too many come" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    // Gone between two chunks.
    f.send(&ask_(&w, utf8_string, 0x500, 60));
    try turns(f, &w, 2);
    f.goneWindow(other);
    f.deleteProperty(other, 0x500, true);
    try turns(f, &w, 3);
    for (w.clipboard.transfers) |t| try testing.expectEqual(0, t.requestor);
    try testing.expectEqual(1, countOn(f, 2, other)); // no mask put back on a window gone
    try testing.expect(!w.logged.isSet(3)); // BadWindow not warned of
    // Never deletes: given up on, our mask taken back.
    w.clipboard.serve_timeout = 20;
    f.send(&test_server.selectionRequest(60, w.window, 0x778, w.atoms.clipboard, utf8_string, 0x500));
    try turns(f, &w, 2);
    try testing.expectEqual(1, countOn(f, 2, 0x778));
    std.Io.sleep(testing.io, .fromMilliseconds(40), .awake) catch {};
    try turns(f, &w, 2);
    try testing.expectEqual(2, countOn(f, 2, 0x778));
    try testing.expectEqual(0, f.nth(2, null, -1).?.card32(12));
    for (w.clipboard.transfers) |t| try testing.expectEqual(0, t.requestor);
    // max_transfers at once, then refused.
    w.clipboard.serve_timeout = 10_000;
    for (0..max_transfers + 1) |i| f.send(&test_server.selectionRequest(60, w.window, @intCast(0x780 + i), w.atoms.clipboard, utf8_string, 0x500));
    try turns(f, &w, 3);
    var ns: [2]Notify = undefined;
    for (0..max_transfers) |i| try testing.expectEqual(0x500, notifies(f, @intCast(0x780 + i), &ns)[0].property);
    try testing.expectEqual(0, notifies(f, 0x780 + max_transfers, &ns)[0].property);
}

test "x11 clipboard: SelectionClear from the server at or after our time drops the copy; an older or another client's doesn't" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    _ = try w.setClipboard("mine");
    try turns(f, &w, 3);
    f.send(&test_server.selectionClear(40, w.window, w.atoms.clipboard)); // an earlier copy's
    var sent = test_server.selectionClear(70, w.window, w.atoms.clipboard);
    sent[0] |= 0x80;
    f.send(&sent);
    f.send(&test_server.selectionClear(70, w.window, p.primary));
    try turns(f, &w, 2);
    try testing.expect(w.clipboard.owned);
    f.send(&test_server.selectionClear(70, w.window, w.atoms.clipboard));
    try turns(f, &w, 2);
    try testing.expect(!w.clipboard.owned);
    try testing.expectEqual(null, w.clipboard.items);
    // Then a request isn't ours to answer.
    f.send(&ask_(&w, f.atom("UTF8_STRING"), 0x500, 80));
    try turns(f, &w, 2);
    var ns: [2]Notify = undefined;
    try testing.expectEqual(0, notifies(f, other, &ns)[0].property);
}

/// The owner's (the test's) answer: `data` into the window's property
/// and a SelectionNotify sent (test-only).
fn offer(f: *Fake, w: *const Window, target: u32, @"type": u32, format: u8, data: []const u8) void {
    f.setProperty(w.window, w.clipboard.property, @"type", format, data, false);
    f.send(&test_server.selectionNotify(70, w.window, w.atoms.clipboard, target, w.clipboard.property, true));
}

/// TARGETS as an owner sends them (test-only).
fn targetsOf(comptime n: usize, atoms: [n]u32) [n * 4]u8 {
    var b: [n * 4]u8 = undefined;
    for (atoms, 0..) |a, i| std.mem.writeInt(u32, b[4 * i ..][0..4], a, .little);
    return b;
}

test "x11 clipboard: a paste from another owner: TARGETS, the best type wanted, its property read and deleted, a paste event; one read at a time" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    const gpa = testing.allocator;
    f.setOwner(w.atoms.clipboard, 0x888);
    w.input_time = 70;
    try testing.expectEqual(null, try w.readClipboardData(gpa, &.{ "text/html", formats.text }));
    try turns(f, &w, 2);
    const cs = f.nth(24, null, -1).?;
    try testing.expectEqual([5]u32{ w.window, w.atoms.clipboard, w.atoms.targets, w.atoms.zui_clipboard, 70 }, [5]u32{ cs.card32(4), cs.card32(8), cs.card32(12), cs.card32(16), cs.card32(20) });
    try testing.expectEqual(null, try w.readClipboard(gpa)); // the read goes on
    try turns(f, &w, 1);
    try testing.expectEqual(1, f.count(24, null));
    const utf8_string = f.atom("UTF8_STRING");
    offer(f, &w, w.atoms.targets, p.atom, 32, &targetsOf(4, .{ w.atoms.targets, p.string, utf8_string, f.atom("text/html") }));
    try turns(f, &w, 3);
    try testing.expectEqual(f.atom("text/html"), f.nth(24, null, -1).?.card32(12)); // the best wanted
    try testing.expectEqual(0, pastes(&w));
    offer(f, &w, f.atom("text/html"), f.atom("text/html"), 8, "<b>pasted</b>");
    try turns(f, &w, 3);
    const gp = f.nth(20, null, -1).?;
    try testing.expectEqual([3]u32{ 1, w.window, w.atoms.zui_clipboard }, [3]u32{ gp.data, gp.card32(4), gp.card32(8) }); // with delete
    var buf: [8]u8 = undefined;
    try testing.expectEqual(null, f.property(w.window, w.atoms.zui_clipboard, &buf));
    try testing.expectEqual(1, pastes(&w));
    const got = (try w.readClipboardData(gpa, &.{ "text/html", formats.text })).?;
    defer gpa.free(got.data);
    try testing.expectEqualStrings("text/html", got.mime);
    try testing.expectEqualStrings("<b>pasted</b>", got.data);
    try testing.expectEqual(2, f.count(24, null));
}

/// A window whose clipboard reads from the test's owner, its reads never
/// reused (test-only).
fn openPasting(f: *Fake) !Window {
    var w = try openOn(f);
    f.setOwner(w.atoms.clipboard, 0x888);
    w.input_time = 70;
    w.clipboard.reuse = 0;
    return w;
}

/// Starts a read of text and answers TARGETS with `targets` (test-only).
fn startText(f: *Fake, w: *Window, comptime n: usize, targets: [n]u32) !void {
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, w, 2);
    offer(f, w, w.atoms.targets, p.atom, 32, &targetsOf(n, targets));
    try turns(f, w, 3);
}

/// What a finished read pastes as text (test-only).
fn pastedText(w: *Window, buf: []u8) ![]const u8 {
    w.clipboard.reuse = reuse_ms;
    defer w.clipboard.reuse = 0;
    const got = try w.readClipboard(testing.allocator) orelse return "(none)";
    defer testing.allocator.free(got);
    @memcpy(buf[0..got.len], got);
    return buf[0..got.len];
}

test "x11 clipboard: STRING alone is read as Latin-1, widened to UTF-8; TARGETS refused asks UTF8_STRING" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openPasting(f);
    defer w.close();
    try startText(f, &w, 2, .{ w.atoms.targets, p.string });
    try testing.expectEqual(p.string, f.nth(24, null, -1).?.card32(12));
    offer(f, &w, p.string, p.string, 8, "caf\xe9");
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("caf\u{e9}", try pastedText(&w, &buf));
    // An old owner without TARGETS.
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, &w, 2);
    f.send(&test_server.selectionNotify(70, w.window, w.atoms.clipboard, w.atoms.targets, 0, true));
    try turns(f, &w, 2);
    const utf8_string = f.atom("UTF8_STRING");
    try testing.expectEqual(utf8_string, f.nth(24, null, -1).?.card32(12));
    offer(f, &w, utf8_string, utf8_string, 8, "plain");
    try turns(f, &w, 3);
    try testing.expectEqualStrings("plain", try pastedText(&w, &buf));
}

test "x11 clipboard: a property longer than a GetProperty is read in steps, deleted at the last" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openPasting(f);
    defer w.close();
    const utf8_string = f.atom("UTF8_STRING");
    try startText(f, &w, 1, .{utf8_string});
    const big = try testing.allocator.alloc(u8, read_units * 4 + 1000);
    defer testing.allocator.free(big);
    offer(f, &w, utf8_string, utf8_string, 8, pattern(big));
    try turns(f, &w, 6);
    try testing.expectEqual(1, pastes(&w));
    try testing.expectEqual(read_units, f.nth(20, null, -1).?.card32(16)); // the second step's offset
    var buf: [8]u8 = undefined;
    try testing.expectEqual(null, f.property(w.window, w.atoms.zui_clipboard, &buf));
    w.clipboard.reuse = reuse_ms;
    const got = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, big, got);
}

test "x11 clipboard: INCR reads: each chunk as it's appended, a zero-length end; a stray new value asks once; past max_read cut" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openPasting(f);
    defer w.close();
    const utf8_string = f.atom("UTF8_STRING");
    const prop = w.atoms.zui_clipboard;
    try startText(f, &w, 1, .{utf8_string});
    offer(f, &w, utf8_string, w.atoms.incr, 32, std.mem.asBytes(&@as(u32, 12)));
    try turns(f, &w, 3);
    const gets = f.count(20, null);
    f.appendProperty(w.window, prop, utf8_string, 8, "chunk1", false);
    // Two notifies in one read: one GetProperty.
    f.send(&(test_server.propertyNotify(w.window, prop, false) ++ test_server.propertyNotify(w.window, prop, false)));
    try turns(f, &w, 3);
    try testing.expectEqual(gets + 1, f.count(20, null));
    // A deleted notify (our own delete) is nothing.
    f.send(&test_server.propertyNotify(w.window, prop, true));
    try turns(f, &w, 2);
    try testing.expectEqual(gets + 1, f.count(20, null));
    f.appendProperty(w.window, prop, utf8_string, 8, "chunk2", true);
    try turns(f, &w, 3);
    try testing.expectEqual(0, pastes(&w));
    f.setProperty(w.window, prop, utf8_string, 8, "", true);
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("chunk1chunk2", try pastedText(&w, &buf));
    // An owner sending more than max_read: what fits is pasted.
    w.clipboard.read_limit = 8;
    try startText(f, &w, 1, .{utf8_string});
    offer(f, &w, utf8_string, w.atoms.incr, 32, std.mem.asBytes(&@as(u32, 1)));
    try turns(f, &w, 3);
    f.appendProperty(w.window, prop, utf8_string, 8, "chunk1", true);
    try turns(f, &w, 3);
    f.appendProperty(w.window, prop, utf8_string, 8, "chunk2", true);
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    try testing.expectEqualStrings("chunk1ch", try pastedText(&w, &buf));
    // Further chunks are nothing.
    const sent = w.conn.sent;
    f.appendProperty(w.window, prop, utf8_string, 8, "chunk3", true);
    try turns(f, &w, 2);
    try testing.expectEqual(sent, w.conn.sent);
}

test "x11 clipboard: hostile owners: TARGETS not atoms or too many, data of another type or format, a notify for another property or selection, silence" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openPasting(f);
    defer w.close();
    w.clipboard.read_timeout = 20;
    const utf8_string = f.atom("UTF8_STRING");
    var buf: [64]u8 = undefined;
    // TARGETS as a STRING, or 8-bit: nothing pasted.
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, &w, 2);
    offer(f, &w, w.atoms.targets, p.string, 32, &targetsOf(1, .{utf8_string}));
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    try testing.expectEqualStrings("(none)", try pastedText(&w, &buf));
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, &w, 2);
    offer(f, &w, w.atoms.targets, p.atom, 8, &targetsOf(1, .{utf8_string}));
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    try testing.expectEqualStrings("(none)", try pastedText(&w, &buf));
    // Overlong TARGETS: the first max_targets read, the rest deleted.
    var many: [max_targets + 1]u32 = @splat(0x9999);
    many[max_targets] = utf8_string;
    var many_bytes: [(max_targets + 1) * 4]u8 = undefined;
    for (many, 0..) |a, i| std.mem.writeInt(u32, many_bytes[4 * i ..][0..4], a, .little);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, &w, 2);
    const deletes = f.count(19, null);
    offer(f, &w, w.atoms.targets, p.atom, 32, &many_bytes);
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    try testing.expectEqualStrings("(none)", try pastedText(&w, &buf));
    try testing.expectEqual(deletes + 1, f.count(19, null));
    // Data of another type than asked, or 32-bit.
    for ([_][2]u32{ .{ p.string, 8 }, .{ utf8_string, 32 } }) |tf| {
        try startText(f, &w, 1, .{utf8_string});
        offer(f, &w, utf8_string, tf[0], @intCast(tf[1]), "abcd");
        try turns(f, &w, 3);
        try testing.expectEqual(1, pastes(&w));
        try testing.expectEqualStrings("(none)", try pastedText(&w, &buf));
    }
    // A notify for another property, another selection, another
    // requestor or another target: passed over, then the timeout.
    try startText(f, &w, 1, .{utf8_string});
    f.setProperty(w.window, 0x555, utf8_string, 8, "wrong", false);
    f.send(&test_server.selectionNotify(70, w.window, w.atoms.clipboard, utf8_string, 0x555, true));
    f.send(&test_server.selectionNotify(70, w.window, p.primary, utf8_string, w.atoms.zui_clipboard, true));
    f.send(&test_server.selectionNotify(70, 0x123, w.atoms.clipboard, utf8_string, w.atoms.zui_clipboard, true));
    f.send(&test_server.selectionNotify(70, w.window, w.atoms.clipboard, p.string, w.atoms.zui_clipboard, true));
    const gets = f.count(20, null);
    try turns(f, &w, 3);
    try testing.expectEqual(gets, f.count(20, null));
    try testing.expectEqual(0, pastes(&w));
    std.Io.sleep(testing.io, .fromMilliseconds(30), .awake) catch {};
    try turns(f, &w, 2);
    try testing.expectEqual(1, pastes(&w));
    try testing.expectEqualStrings("(none)", try pastedText(&w, &buf));
    // An owner that never answers TARGETS: the timeout too.
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, &w, 2);
    std.Io.sleep(testing.io, .fromMilliseconds(30), .awake) catch {};
    try turns(f, &w, 2);
    try testing.expectEqual(1, pastes(&w));
    // A GetProperty the server refuses ends the read at once.
    w.clipboard.read_timeout = 10_000;
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, &w, 2);
    f.goneWindow(w.window);
    offer(f, &w, w.atoms.targets, p.atom, 32, &targetsOf(1, .{utf8_string}));
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    try testing.expect(!w.logged.isSet(3)); // not warned of as a stray error
    // Our own window's BadWindow isn't a requestor's: warned of.
    try w.setTitle("gone");
    try turns(f, &w, 2);
    try testing.expect(w.logged.isSet(3));
}

test "x11 clipboard: a finished read answers pastes for reuse_ms, then it's read again" {
    const f = try Fake.start(.{ .offer = "from the owner" });
    defer f.stop();
    var w = try openPasting(f);
    defer w.close();
    w.clipboard.reuse = 30;
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, &w, 6);
    try testing.expectEqual(1, pastes(&w));
    for (0..2) |_| {
        const got = (try w.readClipboard(testing.allocator)).?;
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("from the owner", got);
    }
    try testing.expectEqual(2, f.count(24, null)); // TARGETS, UTF8_STRING
    std.Io.sleep(testing.io, .fromMilliseconds(40), .awake) catch {};
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, &w, 2);
    try testing.expectEqual(4, f.count(24, null)); // both again
}

test "x11 clipboard: no owner: the server's None, a paste event, nothing pasted, not asked again at once" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, &w, 4);
    try testing.expectEqual(0, f.nth(24, null, -1).?.card32(20)); // no input yet: CurrentTime
    try testing.expectEqual(1, pastes(&w));
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    const asked = f.count(24, null);
    try turns(f, &w, 2);
    try testing.expectEqual(asked, f.count(24, null));
    try testing.expectEqual(0, pastes(&w));
}

test "x11 clipboard: two events in one read: two requests both answered; a clear before a request refuses it; a notify twice reads once; the owner check with a clear" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    _ = try w.setClipboard("both");
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    f.send(&(ask_(&w, utf8_string, 0x500, 60) ++ ask_(&w, w.atoms.targets, 0x501, 60)));
    try turns(f, &w, 2);
    var ns: [4]Notify = undefined;
    const two = notifies(f, other, &ns);
    try testing.expectEqual(2, two.len);
    try testing.expectEqual([2]u32{ 0x500, 0x501 }, [2]u32{ two[0].property, two[1].property });
    f.send(&(test_server.selectionClear(70, w.window, w.atoms.clipboard) ++ ask_(&w, utf8_string, 0x502, 80)));
    try turns(f, &w, 2);
    try testing.expectEqual(0, notifies(f, other, &ns)[2].property);
    // A notify twice: one GetProperty.
    f.setOwner(w.atoms.clipboard, 0x888);
    w.clipboard.reuse = 0;
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, &w, 2);
    f.setProperty(w.window, w.atoms.zui_clipboard, p.atom, 32, &targetsOf(1, .{utf8_string}), false);
    const n = test_server.selectionNotify(70, w.window, w.atoms.clipboard, w.atoms.targets, w.atoms.zui_clipboard, true);
    const gets = f.count(20, null);
    f.send(&(n ++ n));
    try turns(f, &w, 2);
    try testing.expectEqual(gets + 1, f.count(20, null));
    // A copy, and a clear coming with the owner check's reply.
    w.input_time = 90;
    _ = try w.setClipboard("again");
    f.send(&test_server.selectionClear(95, w.window, w.atoms.clipboard));
    try turns(f, &w, 3);
    try testing.expect(!w.clipboard.owned);
}

test "x11 clipboard: the primary selection: PRIMARY owned and answered apart from the clipboard, read into ZUI_PRIMARY" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    const gpa = testing.allocator;
    w.input_time = 50;
    try testing.expect(try w.setPrimary("selected"));
    try turns(f, &w, 3);
    const so = f.nth(22, null, -1).?;
    try testing.expectEqual([2]u32{ w.window, p.primary }, [2]u32{ so.card32(4), so.card32(8) });
    const own = (try w.readPrimary(gpa)).?;
    defer gpa.free(own);
    try testing.expectEqualStrings("selected", own);
    try testing.expectEqual(null, w.clipboard.items);
    const utf8_string = f.atom("UTF8_STRING");
    f.send(&test_server.selectionRequest(60, w.window, other, p.primary, utf8_string, 0x500));
    f.send(&ask_(&w, utf8_string, 0x501, 60)); // the clipboard: nothing copied
    try turns(f, &w, 2);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("selected", f.property(other, 0x500, &buf).?.data);
    var ns: [2]Notify = undefined;
    try testing.expectEqual(0, notifies(f, other, &ns)[1].property);
    // Another's primary.
    f.send(&test_server.selectionClear(70, w.window, p.primary));
    f.setOwner(p.primary, 0x888);
    try turns(f, &w, 2);
    try testing.expectEqual(null, try w.readPrimary(gpa));
    try turns(f, &w, 2);
    const cs = f.nth(24, null, -1).?;
    try testing.expectEqual([3]u32{ p.primary, w.atoms.targets, w.atoms.zui_primary }, [3]u32{ cs.card32(8), cs.card32(12), cs.card32(16) });
    f.setProperty(w.window, w.atoms.zui_primary, p.atom, 32, &targetsOf(1, .{utf8_string}), false);
    f.send(&test_server.selectionNotify(70, w.window, p.primary, w.atoms.targets, w.atoms.zui_primary, true));
    try turns(f, &w, 3);
    f.setProperty(w.window, w.atoms.zui_primary, utf8_string, 8, "theirs", false);
    f.send(&test_server.selectionNotify(70, w.window, p.primary, utf8_string, w.atoms.zui_primary, true));
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    const theirs = (try w.readPrimary(gpa)).?;
    defer gpa.free(theirs);
    try testing.expectEqualStrings("theirs", theirs);
}

test "x11 clipboard: out of memory: a copy refused keeps the last, an INCR answer refused, a read in steps pastes what came" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    try turns(f, &w, 3);
    var fa: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    w.clipboard.gpa = fa.allocator();
    try testing.expectError(error.OutOfMemory, w.setClipboard("new"));
    try testing.expectEqual(10_000, w.clipboard.items.?.list[0].data.len);
    const utf8_string = f.atom("UTF8_STRING");
    f.send(&ask_(&w, utf8_string, 0x500, 60));
    try turns(f, &w, 2);
    var ns: [2]Notify = undefined;
    try testing.expectEqual(0, notifies(f, other, &ns)[0].property);
    for (w.clipboard.transfers) |t| try testing.expectEqual(0, t.requestor);
    // A read: its first step kept, the second has no room.
    w.clipboard.gpa = testing.allocator;
    f.send(&test_server.selectionClear(70, w.window, w.atoms.clipboard));
    f.setOwner(w.atoms.clipboard, 0x888);
    try turns(f, &w, 2);
    w.input_time = 70;
    try startText(f, &w, 1, .{utf8_string});
    fa = .init(testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    w.clipboard.gpa = fa.allocator();
    const data = try testing.allocator.alloc(u8, read_units * 8);
    defer testing.allocator.free(data);
    offer(f, &w, utf8_string, utf8_string, 8, pattern(data));
    try turns(f, &w, 6);
    try testing.expectEqual(1, pastes(&w));
    const got = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, data[0 .. read_units * 4], got);
    w.clipboard.gpa = testing.allocator;
    w.clipboard.read.bytes.deinit(fa.allocator());
    w.clipboard.read.bytes = .empty;
}

test "x11 clipboard: a server that stops reading: an INCR chunk waits for room, then goes; nothing fails" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    f.send(&ask_(&w, utf8_string, 0x500, 60));
    try turns(f, &w, 2);
    // The server stops reading; the out buffer has no room for a chunk.
    f.pause(true);
    w.conn.out_limit = w.conn.queued() + 100;
    f.deleteProperty(other, 0x500, true);
    for (0..3) |_| _ = try w.wait(5);
    try testing.expect(w.clipboard.transfers[0].owed);
    w.conn.out_limit = Connection.default_out_limit;
    f.pause(false);
    for (0..3) |_| _ = try w.wait(5);
    try turns(f, &w, 2);
    try testing.expect(!w.clipboard.transfers[0].owed);
    var buf: [8192]u8 = undefined;
    try testing.expectEqual(4096 - 24, f.property(other, 0x500, &buf).?.len);
    // An answer that doesn't fit is a refusal, not silence.
    w.conn.out_limit = w.conn.queued() + 60;
    f.send(&ask_(&w, w.atoms.targets, 0x501, 60));
    try turns(f, &w, 2);
    w.conn.out_limit = Connection.default_out_limit;
    var ns: [4]Notify = undefined;
    const all = notifies(f, other, &ns);
    try testing.expectEqual([2]u32{ w.atoms.targets, 0 }, [2]u32{ all[all.len - 1].target, all[all.len - 1].property });
    // So is an INCR answer.
    w.conn.out_limit = w.conn.queued() + 60;
    f.send(&test_server.selectionRequest(60, w.window, 0x778, w.atoms.clipboard, utf8_string, 0x502));
    try turns(f, &w, 2);
    w.conn.out_limit = Connection.default_out_limit;
    try testing.expectEqual(0, notifies(f, 0x778, &ns)[0].property);
    try testing.expectEqual(0, countOn(f, 2, 0x778));
}

test "x11 clipboard: closed mid-INCR: our mask on the requestor put back, everything freed" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    try turns(f, &w, 3);
    f.send(&ask_(&w, f.atom("UTF8_STRING"), 0x500, 60));
    try turns(f, &w, 2);
    f.deleteProperty(other, 0x500, true);
    try turns(f, &w, 2);
    // A paste on its way too.
    f.setOwner(p.primary, 0x888);
    try testing.expectEqual(null, try w.readPrimary(testing.allocator));
    f.flusher = null;
    w.close();
    try f.waitCount(4, null, 1); // DestroyWindow
    try testing.expectEqual(2, countOn(f, 2, other));
    try testing.expectEqual(0, f.nth(2, null, -1).?.card32(12));
}

/// Stops the fake reading and fills the socket until requests wait in
/// the out buffer (test-only): the out buffer's room is the test's to
/// set from `queued()`.
fn fill(f: *Fake, w: *Window) !void {
    f.pause(true);
    var buf: [16 << 10]u8 = undefined;
    const size = @min(buf.len, @as(usize, w.conn.setup.maximum_request_length) * 4);
    var r = wire.Writer.begin(&buf, 127, 0); // NoOperation
    r.skip(size - 4);
    const noop = try r.finish(w.conn.setup.maximum_request_length);
    // The fake may be in one last read as it pauses: filled until the
    // socket stays full.
    while (true) {
        while (w.conn.queued() == 0) _ = try w.conn.send(noop, &.{});
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
        try w.conn.flush();
        if (w.conn.queued() > 0) return;
    }
}

/// Lets the fake read again, the out buffer's room back (test-only).
fn drain(f: *Fake, w: *Window) !void {
    w.conn.out_limit = Connection.default_out_limit;
    f.pause(false);
    for (0..50) |_| {
        _ = try w.wait(5);
        if (!w.conn.wantsWrite()) break;
    }
    try turns(f, w, 2);
}

/// Reads INCR chunks of `prop` on `other` until the zero-length end
/// (test-only).
fn readIncr(f: *Fake, w: *Window, prop: u32, out: *std.ArrayList(u8)) !void {
    var buf: [8192]u8 = undefined;
    while (true) {
        f.deleteProperty(other, prop, true);
        try turns(f, w, 2);
        const c = f.property(other, prop, &buf) orelse return error.TestUnexpectedResult;
        if (c.len == 0) return;
        try out.appendSlice(testing.allocator, c.data);
    }
}

test "x11 clipboard: INCR answers to one requestor from both selections: our mask on it stays until both are done" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    _ = try w.setPrimary(pattern(&big));
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    f.send(&ask_(&w, utf8_string, 0x500, 60));
    f.send(&test_server.selectionRequest(60, w.window, other, p.primary, utf8_string, 0x501));
    try turns(f, &w, 2);
    const sets = countOn(f, 2, other);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try readIncr(f, &w, 0x500, &got);
    try testing.expectEqualSlices(u8, &big, got.items);
    // The clipboard's done; the primary's still going: the mask stays.
    try testing.expectEqual(sets, countOn(f, 2, other));
    got.clearRetainingCapacity();
    try readIncr(f, &w, 0x501, &got);
    try testing.expectEqualSlices(u8, &big, got.items);
    try testing.expectEqual(sets + 1, countOn(f, 2, other));
    try testing.expectEqual(0, f.nth(2, null, -1).?.card32(12));
}

test "x11 clipboard: a second INCR request for the same requestor and property ends the first; one answer, whole" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    f.send(&ask_(&w, utf8_string, 0x500, 60));
    try turns(f, &w, 2);
    f.deleteProperty(other, 0x500, true); // a chunk of the first sent
    try turns(f, &w, 2);
    f.send(&ask_(&w, utf8_string, 0x500, 61));
    try turns(f, &w, 2);
    var n: usize = 0;
    for (w.clipboard.transfers) |t| n += @intFromBool(t.requestor == other);
    try testing.expectEqual(1, n);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try readIncr(f, &w, 0x500, &got);
    try testing.expectEqualSlices(u8, &big, got.items);
    for (w.clipboard.transfers) |t| try testing.expectEqual(0, t.requestor);
    try testing.expectEqual(0, f.nth(2, null, -1).?.card32(12));
}

test "x11 clipboard: a type the last TARGETS lacked is null at once; a type it had but wasn't read starts a read" {
    const f = try Fake.start(.{ .offer = "text only" });
    defer f.stop();
    var w = try openPasting(f);
    defer w.close();
    w.clipboard.reuse = reuse_ms;
    const gpa = testing.allocator;
    // One frame: an image, then text.
    try testing.expectEqual(null, try w.readClipboardData(gpa, &.{"image/png"}));
    try testing.expectEqual(null, try w.readClipboard(gpa));
    try turns(f, &w, 6);
    try testing.expect(pastes(&w) >= 1);
    // The next frame: the image null without asking; the text read.
    const asked = f.count(24, null);
    try testing.expectEqual(null, try w.readClipboardData(gpa, &.{"image/png"}));
    try turns(f, &w, 1);
    try testing.expectEqual(asked, f.count(24, null));
    var text = try w.readClipboard(gpa);
    if (text == null) {
        try turns(f, &w, 6);
        try testing.expectEqual(1, pastes(&w));
        text = try w.readClipboard(gpa);
    }
    defer if (text) |t| gpa.free(t);
    try testing.expectEqualStrings("text only", text orelse "(none)");
    // The image still null at once.
    try testing.expectEqual(null, try w.readClipboardData(gpa, &.{"image/png"}));
}

test "x11 clipboard: a copy the out buffer can't take whole is refused before anything is sent; the last copy kept" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    try testing.expect(try w.setClipboard("first"));
    try turns(f, &w, 3);
    const owners = f.count(22, null);
    try fill(f, &w);
    const gpa = testing.allocator;
    // Room for SetSelectionOwner, not GetSelectionOwner.
    w.input_time = 60;
    w.conn.out_limit = w.conn.queued() + 16;
    const sent = w.conn.sent;
    try testing.expectError(error.Stalled, w.setClipboard("second"));
    try testing.expectEqual(sent, w.conn.sent);
    // Room for those two, not a new type's InternAtom.
    w.conn.out_limit = w.conn.queued() + 24;
    try testing.expectError(error.Stalled, w.setClipboardData(&.{.{ .mime = "text/x-new", .data = "third" }}));
    try testing.expectEqual(sent, w.conn.sent);
    try testing.expect(w.clipboard.owned);
    try testing.expectEqual(50, w.clipboard.owned_at);
    const kept = (try w.readClipboard(gpa)).?;
    defer gpa.free(kept);
    try testing.expectEqualStrings("first", kept);
    try drain(f, &w);
    try testing.expectEqual(owners, f.count(22, null));
}

test "x11 clipboard: #949 review: given up with no room in the out buffer: SetSelectionOwner None owed, sent once there's room" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    defer f.flusher = null;
    w.input_time = 50;
    try testing.expect(try w.setClipboard("gone"));
    try turns(f, &w, 3);
    const owners = f.count(22, null);
    try fill(f, &w);
    w.conn.out_limit = w.conn.queued();
    try w.clipboard.disown(ctxOf(&w));
    try testing.expect(!w.clipboard.owned);
    try testing.expectEqual(null, w.clipboard.items);
    try drain(f, &w);
    try testing.expectEqual(owners + 1, f.count(22, null));
    const so = f.nth(22, null, -1).?;
    try testing.expectEqual([3]u32{ 0, f.atom("CLIPBOARD"), 50 }, [3]u32{ so.card32(4), so.card32(8), so.card32(12) });
    // Once.
    try turns(f, &w, 3);
    try testing.expectEqual(owners + 1, f.count(22, null));
}

test "x11 clipboard: a paste the out buffer can't take now is null, no error; it goes once there's room" {
    const f = try Fake.start(.{ .offer = "later" });
    defer f.stop();
    var w = try openPasting(f);
    defer w.close();
    try fill(f, &w);
    w.conn.out_limit = w.conn.queued() + 4;
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    // Room for one type's InternAtom and a ConvertSelection, not the
    // next type's: no read of a part of what's wanted.
    w.conn.out_limit = w.conn.queued() + 12 + 24;
    try testing.expectEqual(null, try w.readClipboardData(testing.allocator, &.{ "a/b", "image/x-a-much-longer-name" }));
    try drain(f, &w);
    try testing.expectEqual(0, f.count(24, null));
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try turns(f, &w, 6);
    try testing.expectEqual(1, pastes(&w));
    try testing.expect(f.count(24, null) >= 1);
}

test "x11 clipboard: after an INCR read cut short the next reads into another property; the old owner's late chunk never reaches it" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openPasting(f);
    defer w.close();
    w.clipboard.read_timeout = 20;
    const utf8_string = f.atom("UTF8_STRING");
    try startText(f, &w, 1, .{utf8_string});
    offer(f, &w, utf8_string, w.atoms.incr, 32, std.mem.asBytes(&@as(u32, 100)));
    try turns(f, &w, 3);
    const old = w.clipboard.property;
    std.Io.sleep(testing.io, .fromMilliseconds(30), .awake) catch {};
    try turns(f, &w, 2);
    try testing.expectEqual(1, pastes(&w));
    w.clipboard.read_timeout = 10_000;
    try startText(f, &w, 1, .{utf8_string});
    const now = w.clipboard.property;
    try testing.expect(now != old);
    try testing.expectEqual(now, f.nth(24, null, -1).?.card32(16));
    // The new owner's INCR, and the old one's next chunk where it wrote:
    // nothing read for that.
    offer(f, &w, utf8_string, w.atoms.incr, 32, std.mem.asBytes(&@as(u32, 5)));
    try turns(f, &w, 3);
    const gets = f.count(20, null);
    f.appendProperty(w.window, old, utf8_string, 8, "stale", true);
    try turns(f, &w, 2);
    try testing.expectEqual(gets, f.count(20, null));
    f.appendProperty(w.window, now, utf8_string, 8, "fresh", true);
    try turns(f, &w, 3);
    f.setProperty(w.window, now, utf8_string, 8, "", true);
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("fresh", try pastedText(&w, &buf));
}

test "x11 clipboard: the last TARGETS: a text name the window doesn't know yet is read; the type a read failed on null at once" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openPasting(f);
    defer w.close();
    w.clipboard.reuse = reuse_ms;
    const gpa = testing.allocator;
    const tp = f.intern("text/plain");
    // An image wanted; the owner offers text/plain alone.
    try testing.expectEqual(null, try w.readClipboardData(gpa, &.{"image/png"}));
    try turns(f, &w, 2);
    offer(f, &w, w.atoms.targets, p.atom, 32, &targetsOf(1, .{tp}));
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    // Text: text/plain has no atom here yet; read.
    try startText(f, &w, 1, .{tp});
    try testing.expectEqual(tp, f.nth(24, null, -1).?.card32(12));
    // Refused by the owner: text null at once, not asked again.
    f.send(&test_server.selectionNotify(70, w.window, w.atoms.clipboard, tp, 0, true));
    try turns(f, &w, 2);
    try testing.expectEqual(1, pastes(&w));
    const asked = f.count(24, null);
    try testing.expectEqual(null, try w.readClipboard(gpa));
    try turns(f, &w, 2);
    try testing.expectEqual(asked, f.count(24, null));
}

test "x11 clipboard: a copy of a type the names table has no room for is refused; the last copy kept and answered" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    try testing.expect(try w.setClipboard("first"));
    try turns(f, &w, 3);
    var name_buf: [16]u8 = undefined;
    while (w.names.len < Names.max) _ = try w.names.intern(w.conn, try std.fmt.bufPrint(&name_buf, "x/{d}", .{w.names.len}));
    try turns(f, &w, 2);
    const owners = f.count(22, null);
    w.input_time = 60;
    try testing.expectError(error.InvalidFormat, w.setClipboardData(&.{.{ .mime = "text/x-new", .data = "second" }}));
    try turns(f, &w, 2);
    try testing.expectEqual(owners, f.count(22, null));
    try testing.expect(w.clipboard.owned);
    try testing.expectEqual(50, w.clipboard.owned_at);
    const kept = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("first", kept);
    // Types it holds already still go.
    try testing.expect(try w.setClipboard("third"));
}

test "x11 clipboard: a finished read answers only when it's the best wanted type the owner offered; a better one is read" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openPasting(f);
    defer w.close();
    const gpa = testing.allocator;
    _ = try w.names.intern(w.conn, "text/html");
    try turns(f, &w, 2);
    const html = f.atom("text/html");
    const utf8_string = f.atom("UTF8_STRING");
    try startText(f, &w, 2, .{ utf8_string, html });
    offer(f, &w, utf8_string, utf8_string, 8, "plain");
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    w.clipboard.reuse = reuse_ms;
    // Text alone: the read's.
    const text = (try w.readClipboard(gpa)).?;
    defer gpa.free(text);
    try testing.expectEqualStrings("plain", text);
    // HTML first: offered, so read, not the text.
    const asked = f.count(24, null);
    try testing.expectEqual(null, try w.readClipboardData(gpa, &.{ "text/html", formats.text }));
    try turns(f, &w, 2);
    try testing.expectEqual(asked + 1, f.count(24, null));
}

test "x11 clipboard: MIME names case aside: a wanted TEXT/HTML reads the owner's text/html; a copied one is offered as text/html" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openPasting(f);
    defer w.close();
    const gpa = testing.allocator;
    const html = f.intern("text/html");
    try testing.expectEqual(null, try w.readClipboardData(gpa, &.{"TEXT/HTML"}));
    try turns(f, &w, 2);
    offer(f, &w, w.atoms.targets, p.atom, 32, &targetsOf(1, .{html}));
    try turns(f, &w, 3);
    try testing.expectEqual(html, f.nth(24, null, -1).?.card32(12));
    offer(f, &w, html, html, 8, "<b>x</b>");
    try turns(f, &w, 3);
    try testing.expectEqual(1, pastes(&w));
    w.clipboard.reuse = reuse_ms;
    const got = (try w.readClipboardData(gpa, &.{"text/HTML"})).?;
    defer gpa.free(got.data);
    try testing.expectEqualStrings("<b>x</b>", got.data);
    try testing.expectEqualStrings("text/HTML", got.mime);
    // Ours: TARGETS lists text/html, and it's answered.
    w.input_time = 80;
    try testing.expect(try w.setClipboardData(&.{.{ .mime = "TEXT/HTML", .data = "<i>y</i>" }}));
    try turns(f, &w, 3);
    f.send(&ask_(&w, w.atoms.targets, 0x500, 90));
    f.send(&ask_(&w, html, 0x501, 90));
    try turns(f, &w, 2);
    var buf: [1024]u8 = undefined;
    var list: [64]u32 = undefined;
    try testing.expect(hasAtom(atomsOf(f.property(other, 0x500, &buf).?.data, &list), html));
    try testing.expectEqualStrings("<i>y</i>", f.property(other, 0x501, &buf).?.data);
}

test "x11 clipboard: a request naming any of our own resources (a popup's window) as requestor is refused, nothing touched" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    try turns(f, &w, 3);
    const ours = w.conn.setup.resource_id_base | 0x7777;
    try testing.expect(ours != w.window);
    const before = f.count(2, null);
    f.send(&test_server.selectionRequest(60, w.window, ours, w.atoms.clipboard, f.atom("UTF8_STRING"), 0x500));
    try turns(f, &w, 2);
    try testing.expectEqual(before, f.count(2, null));
    var buf: [64]u8 = undefined;
    try testing.expect(f.property(ours, 0x500, &buf) == null);
    for (w.clipboard.transfers) |t| try testing.expectEqual(0, t.requestor);
}

test "x11 clipboard: an INCR answer given up on while the out buffer is full puts our mask on the requestor back once there's room" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    try turns(f, &w, 3);
    w.clipboard.serve_timeout = 20;
    f.send(&ask_(&w, f.atom("UTF8_STRING"), 0x500, 60));
    try turns(f, &w, 2);
    try testing.expectEqual(1, countOn(f, 2, other));
    try fill(f, &w);
    w.conn.out_limit = w.conn.queued();
    std.Io.sleep(testing.io, .fromMilliseconds(40), .awake) catch {};
    for (0..3) |_| _ = try w.wait(0);
    for (w.clipboard.transfers) |t| try testing.expectEqual(0, t.requestor);
    try drain(f, &w);
    try turns(f, &w, 2);
    try testing.expectEqual(2, countOn(f, 2, other));
    try testing.expectEqual(0, f.nth(2, null, -1).?.card32(12));
}

test "x11 clipboard: server times wrap: a request and a clear just past 0xffffffff are after a copy just before it" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 0xfffffff0;
    _ = try w.setClipboard("mine");
    try turns(f, &w, 3);
    f.send(&ask_(&w, f.atom("UTF8_STRING"), 0x500, 0x10));
    try turns(f, &w, 2);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("mine", f.property(other, 0x500, &buf).?.data);
    // One before ours (wrapped the other way) changes nothing.
    f.send(&test_server.selectionClear(0xffffff00, w.window, w.atoms.clipboard));
    try turns(f, &w, 2);
    try testing.expect(w.clipboard.owned);
    f.send(&test_server.selectionClear(0x10, w.window, w.atoms.clipboard));
    try turns(f, &w, 2);
    try testing.expect(!w.clipboard.owned);
}

/// The window's selection context, as its own `selCtx` (test-only).
fn ctxOf(w: *Window) Ctx {
    return .{ .conn = w.conn, .window = w.window, .root = w.root, .names = &w.names, .atoms = &w.atoms, .scratch = w.scratch, .time = w.input_time, .now = Connection.now(), .answers = .{ &w.clipboard.transfers, &w.primary.transfers, &w.dnd.transfers } };
}

/// A MULTIPLE request of the clipboard from `who`, its pairs set in its
/// `prop` first (test-only).
fn askMultiple(f: *Fake, w: *const Window, who: u32, prop: u32, pairs: []const u8, time: u32) void {
    f.setProperty(who, prop, w.atoms.atom_pair, 32, pairs, false);
    f.send(&test_server.selectionRequest(time, w.window, who, w.atoms.clipboard, w.atoms.multiple, prop));
}

test "x11 clipboard: #932: MULTIPLE: each pair answered into its property, one not copied None in the list written back, one notify; TARGETS lists MULTIPLE" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    _ = try w.setClipboard("both ways");
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    const plain = f.atom(formats.text);
    const png = f.intern("image/png");
    askMultiple(f, &w, other, 0x600, &targetsOf(6, .{ utf8_string, 0x601, plain, 0x602, png, 0x603 }), 60);
    try turns(f, &w, 3);
    var buf: [256]u8 = undefined;
    for ([_]u32{ 0x601, 0x602 }, [_]u32{ utf8_string, plain }) |prop, t| {
        const got = f.property(other, prop, &buf).?;
        try testing.expectEqual([2]u32{ t, 8 }, [2]u32{ got.type, got.format });
        try testing.expectEqualStrings("both ways", got.data);
    }
    try testing.expectEqual(null, f.property(other, 0x603, &buf));
    const back = f.property(other, 0x600, &buf).?;
    try testing.expectEqual([2]u32{ w.atoms.atom_pair, 32 }, [2]u32{ back.type, back.format });
    var list: [8]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ utf8_string, 0x601, plain, 0x602, png, 0 }, atomsOf(back.data, &list));
    var ns: [4]Notify = undefined;
    try testing.expectEqualSlices(Notify, &.{.{ .time = 60, .requestor = other, .selection = w.atoms.clipboard, .target = w.atoms.multiple, .property = 0x600 }}, notifies(f, other, &ns));
    // All of them converted: the list left as it was (not written).
    const writes = countOn(f, 18, other);
    askMultiple(f, &w, 0x778, 0x610, &targetsOf(2, .{ utf8_string, 0x611 }), 60);
    try turns(f, &w, 3);
    try testing.expectEqual(writes, countOn(f, 18, other));
    try testing.expectEqual(1, countOn(f, 18, 0x778)); // 0x611 alone
    try testing.expectEqual(0x610, notifies(f, 0x778, &ns)[0].property);
    f.send(&ask_(&w, w.atoms.targets, 0x620, 60));
    try turns(f, &w, 2);
    try testing.expect(hasAtom(atomsOf(f.property(other, 0x620, &buf).?.data, &list), w.atoms.multiple));
}

test "x11 clipboard: #932: MULTIPLE refused or cut: no property, not atom pairs, odd, past max_pairs, a second while one is read answered after it, past the queue refused, the copy lost meanwhile; a nested MULTIPLE pair None; BadWindow quiet" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    _ = try w.setClipboard("x");
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    var ns: [max_multiple_queued + 2]Notify = undefined;
    var buf: [1024]u8 = undefined;
    // Property None.
    f.send(&ask_(&w, w.atoms.multiple, 0, 60));
    try turns(f, &w, 2);
    try testing.expectEqual(0, notifies(f, other, &ns)[0].property);
    try testing.expectEqual(null, f.property(other, w.atoms.multiple, &buf));
    // Hostile lists: INTEGER, an odd count, too many pairs; each refused,
    // nothing converted.
    var many: [2 * max_pairs + 2]u32 = undefined;
    for (&many, 0..) |*a, i| a.* = if (i % 2 == 0) utf8_string else @intCast(0x700 + i);
    const lists = [_]struct { type: u32, data: []const u8, who: u32 }{
        .{ .type = p.integer, .data = &targetsOf(2, .{ utf8_string, 0x701 }), .who = 0x780 },
        .{ .type = w.atoms.atom_pair, .data = &targetsOf(3, .{ utf8_string, 0x701, utf8_string }), .who = 0x781 },
        .{ .type = w.atoms.atom_pair, .data = std.mem.sliceAsBytes(&many), .who = 0x782 },
        .{ .type = w.atoms.atom_pair, .data = "", .who = 0x783 },
    };
    for (lists) |l| {
        f.setProperty(l.who, 0x700, l.type, 32, l.data, false);
        f.send(&test_server.selectionRequest(60, w.window, l.who, w.atoms.clipboard, w.atoms.multiple, 0x700));
        try turns(f, &w, 3);
        try testing.expectEqual(0, notifies(f, l.who, &ns)[0].property);
        try testing.expectEqual(0, countOn(f, 18, l.who));
    }
    // Two in one read: each answered in turn, the second once the
    // first's list came (ICCCM § 2.2: answers in the order asked); a
    // pair naming MULTIPLE None.
    f.setProperty(0x784, 0x700, w.atoms.atom_pair, 32, &targetsOf(4, .{ utf8_string, 0x701, w.atoms.multiple, 0x702 }), false);
    f.setProperty(0x785, 0x700, w.atoms.atom_pair, 32, &targetsOf(2, .{ utf8_string, 0x701 }), false);
    f.send(&(test_server.selectionRequest(60, w.window, 0x784, w.atoms.clipboard, w.atoms.multiple, 0x700) ++
        test_server.selectionRequest(60, w.window, 0x785, w.atoms.clipboard, w.atoms.multiple, 0x700)));
    try turns(f, &w, 4);
    try testing.expectEqual(0x700, notifies(f, 0x784, &ns)[0].property);
    try testing.expectEqual(0x700, notifies(f, 0x785, &ns)[0].property);
    // The same requestor twice, then past the queue: those queued
    // answered in order, one more refused at once.
    f.setProperty(0x78a, 0x700, w.atoms.atom_pair, 32, &targetsOf(2, .{ utf8_string, 0x701 }), false);
    var many_asks: [(max_multiple_queued + 2) * 32]u8 = undefined;
    for (0..max_multiple_queued + 2) |k| many_asks[32 * k ..][0..32].* = test_server.selectionRequest(60, w.window, 0x78a, w.atoms.clipboard, w.atoms.multiple, 0x700);
    f.send(&many_asks);
    try turns(f, &w, 3 + 2 * max_multiple_queued);
    const got = notifies(f, 0x78a, &ns);
    try testing.expectEqual(max_multiple_queued + 2, got.len);
    try testing.expectEqual(0, got[0].property); // past the queue: at once
    for (got[1..]) |g| try testing.expectEqual(0x700, g.property);
    var list: [8]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ utf8_string, 0x701, w.atoms.multiple, 0 }, atomsOf(f.property(0x784, 0x700, &buf).?.data, &list));
    try testing.expectEqual(null, f.property(0x784, 0x702, &buf));
    // The requestor gone before its list is read: nothing sent to it;
    // the next MULTIPLE answered.
    f.goneWindow(0x786);
    f.send(&test_server.selectionRequest(60, w.window, 0x786, w.atoms.clipboard, w.atoms.multiple, 0x700));
    try turns(f, &w, 3);
    try testing.expectEqual(0, notifies(f, 0x786, &ns).len);
    try testing.expect(!w.logged.isSet(3));
    askMultiple(f, &w, 0x787, 0x700, &targetsOf(2, .{ utf8_string, 0x701 }), 60);
    try turns(f, &w, 3);
    try testing.expectEqual(0x700, notifies(f, 0x787, &ns)[0].property);
    // Another error for its GetProperty (BadAtom): refused, the one
    // queued behind it answered next.
    w.clipboard.multiple = .{ .r = parseRequest(&test_server.selectionRequest(60, w.window, 0x789, w.atoms.clipboard, w.atoms.multiple, 0x700)), .seq = 12345 };
    f.setProperty(0x78b, 0x700, w.atoms.atom_pair, 32, &targetsOf(2, .{ utf8_string, 0x701 }), false);
    w.clipboard.multiple_queue[0] = parseRequest(&test_server.selectionRequest(60, w.window, 0x78b, w.atoms.clipboard, w.atoms.multiple, 0x700));
    w.clipboard.multiple_queued = 1;
    var bad_atom: [32]u8 = @splat(0);
    bad_atom[1] = 5;
    try testing.expect(try w.clipboard.failed(ctxOf(&w), 12345, &bad_atom));
    try testing.expectEqual(0, w.clipboard.multiple_queued);
    try turns(f, &w, 3);
    try testing.expectEqual(0, notifies(f, 0x789, &ns)[0].property);
    try testing.expectEqual(0x700, notifies(f, 0x78b, &ns)[0].property);
    // The copy lost while its list is read: refused.
    f.setProperty(0x788, 0x700, w.atoms.atom_pair, 32, &targetsOf(2, .{ utf8_string, 0x701 }), false);
    f.send(&(test_server.selectionRequest(60, w.window, 0x788, w.atoms.clipboard, w.atoms.multiple, 0x700) ++
        test_server.selectionClear(70, w.window, w.atoms.clipboard)));
    try turns(f, &w, 3);
    try testing.expectEqual(0, notifies(f, 0x788, &ns)[0].property);
    try testing.expectEqual(null, f.property(0x788, 0x701, &buf));
}

test "x11 clipboard: #932: a MULTIPLE pair longer than a request goes by INCR: its size before the notify, chunks after each delete" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    try turns(f, &w, 3);
    const utf8_string = f.atom("UTF8_STRING");
    askMultiple(f, &w, other, 0x600, &targetsOf(4, .{ utf8_string, 0x500, w.atoms.timestamp, 0x601 }), 60);
    try turns(f, &w, 3);
    var buf: [64]u8 = undefined;
    const incr = f.property(other, 0x500, &buf).?;
    try testing.expectEqual(w.atoms.incr, incr.type);
    try testing.expectEqual(10_000, std.mem.readInt(u32, incr.data[0..4], .little));
    try testing.expectEqual(50, std.mem.readInt(u32, f.property(other, 0x601, &buf).?.data[0..4], .little));
    // The size written before the notify.
    var reqs: [1024]test_server.Request = undefined;
    var size_at: u64 = 0;
    var notify_at: u64 = 0;
    for (f.requests(&reqs)) |r| {
        if (r.opcode == 18 and r.card32(4) == other and r.card32(8) == 0x500) size_at = r.seq;
        if (r.opcode == 25 and r.card32(4) == other) notify_at = r.seq;
    }
    try testing.expect(size_at != 0 and size_at < notify_at);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try readIncr(f, &w, 0x500, &got);
    try testing.expectEqualSlices(u8, &big, got.items);
}

test "x11 clipboard: #932: save: SAVE_TARGETS (the types copied) on the window, CLIPBOARD_MANAGER converted at the input's time; the manager's requests answered, its notify done or refused; quiet past the bounds" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    const manager = 0x888;
    f.setOwner(w.atoms.clipboard_manager, manager);
    w.input_time = 50;
    _ = try w.setClipboardData(&.{ .{ .mime = formats.text, .data = "kept" }, .{ .mime = "text/html", .data = "<b>kept</b>" } });
    try turns(f, &w, 3);
    try testing.expect(try w.clipboard.save(ctxOf(&w)));
    try testing.expectEqual(Saved.waiting, w.clipboard.saved);
    try turns(f, &w, 2);
    const cs = f.nth(24, null, -1).?;
    try testing.expectEqual([5]u32{ w.window, w.atoms.clipboard_manager, w.atoms.save_targets, w.atoms.save_targets, 50 }, [5]u32{ cs.card32(4), cs.card32(8), cs.card32(12), cs.card32(16), cs.card32(20) });
    var reqs: [1024]test_server.Request = undefined;
    var listed: ?test_server.Request = null;
    for (f.requests(&reqs)) |r| if (r.opcode == 18 and r.card32(4) == w.window and r.card32(8) == w.atoms.save_targets) {
        listed = r;
    };
    const st = listed.?;
    try testing.expect(st.seq < cs.seq);
    try testing.expectEqual([2]u32{ p.atom, 32 }, [2]u32{ st.card32(12), st.bytes[16] });
    var list: [32]u32 = undefined;
    const saved = atomsOf(st.bytes[24..][0 .. 4 * st.card32(20)], &list);
    for ([_]u32{ f.atom("text/html"), f.atom(formats.text), f.atom("UTF8_STRING"), f.atom("text/plain"), p.string, w.atoms.text }) |a| try testing.expect(hasAtom(saved, a));
    for ([_]u32{ w.atoms.targets, w.atoms.timestamp, w.atoms.multiple }) |a| try testing.expect(!hasAtom(saved, a));
    // The manager asks (and another client pastes, in the same read):
    // both answered, the wait from its last request.
    const heard = w.clipboard.save_heard;
    std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    f.setProperty(manager, 0x600, w.atoms.atom_pair, 32, &targetsOf(2, .{ f.atom("text/html"), 0x601 }), false);
    f.send(&(test_server.selectionRequest(60, w.window, manager, w.atoms.clipboard, w.atoms.multiple, 0x600) ++ ask_(&w, f.atom("UTF8_STRING"), 0x500, 60)));
    try turns(f, &w, 3);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("<b>kept</b>", f.property(manager, 0x601, &buf).?.data);
    try testing.expectEqualStrings("kept", f.property(other, 0x500, &buf).?.data);
    try testing.expect(w.clipboard.save_heard > heard);
    const c = &w.clipboard;
    try testing.expect(c.saving(c.save_heard + c.save_idle - 1) != null);
    // A notify for another target or from before is passed over; the
    // manager's done.
    f.send(&test_server.selectionNotify(70, w.window, w.atoms.clipboard_manager, w.atoms.targets, w.atoms.save_targets, true));
    try turns(f, &w, 2);
    try testing.expectEqual(Saved.waiting, c.saved);
    f.send(&test_server.selectionNotify(70, w.window, w.atoms.clipboard_manager, w.atoms.save_targets, w.atoms.save_targets, true));
    try turns(f, &w, 2);
    try testing.expectEqual(Saved.done, c.saved);
    try testing.expectEqual(null, c.saving(Connection.now()));
    // Refused (the server's None): refused.
    try testing.expect(try c.save(ctxOf(&w)));
    f.send(&test_server.selectionNotify(70, w.window, w.atoms.clipboard_manager, w.atoms.save_targets, 0, false));
    try turns(f, &w, 2);
    try testing.expectEqual(Saved.refused, c.saved);
    // Silent: past the idle bound, or the total one however busy.
    try testing.expect(try c.save(ctxOf(&w)));
    try testing.expectEqual(null, c.saving(c.save_heard + c.save_idle));
    try testing.expectEqual(Saved.timed_out, c.saved);
    try testing.expect(try c.save(ctxOf(&w)));
    c.save_heard = c.save_started + c.save_total;
    try testing.expectEqual(null, c.saving(c.save_started + c.save_total));
}

test "x11 clipboard: #932: save with nothing owned, a copy before any input or another client's: nothing sent, false" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    try testing.expect(!try w.clipboard.save(ctxOf(&w)));
    _ = try w.setClipboard("early");
    try testing.expect(!try w.clipboard.save(ctxOf(&w)));
    w.input_time = 50;
    _ = try w.setClipboard("mine");
    try turns(f, &w, 3);
    f.send(&test_server.selectionClear(70, w.window, w.atoms.clipboard));
    try turns(f, &w, 2);
    try testing.expect(!try w.clipboard.save(ctxOf(&w)));
    try turns(f, &w, 2);
    try testing.expectEqual(0, f.count(24, null));
    try testing.expectEqual(Saved.none, w.clipboard.saved);
}

/// Closes a window owning the clipboard; how long it took (ms).
fn closeOwning(f: *Fake, idle_ms: i64) !i64 {
    var w = try openOn(f);
    w.input_time = 50;
    _ = try w.setClipboard("keep me");
    try w.present(try w.frame(), null); // mapped
    try turns(f, &w, 3);
    w.clipboard.save_idle = idle_ms;
    f.flusher = null;
    const t = Connection.now();
    w.close();
    const took = Connection.now() - t;
    try f.waitCount(4, null, 1); // DestroyWindow
    return took;
}

/// The seq of the first request with `opcode` on `window` (test-only).
fn firstOn(f: *Fake, opcode: u8, window: u32) u64 {
    var reqs: [1024]test_server.Request = undefined;
    for (f.requests(&reqs)) |r| if (r.opcode == opcode and r.card32(4) == window) return r.seq;
    return 0;
}

test "x11 clipboard: #932: close hands the clipboard over: no manager at once, one that saves when it answers, a silent one within the bound; unmapped first" {
    {
        // No manager: the server's None.
        const f = try Fake.start(.{});
        defer f.stop();
        try testing.expect(try closeOwning(f, 10_000) < 1000);
        const cs = f.nth(24, null, -1).?;
        try testing.expectEqual(f.atom("SAVE_TARGETS"), cs.card32(12));
        try testing.expect(cs.seq < f.nth(4, null, -1).?.seq);
    }
    {
        const f = try Fake.start(.{ .save_answer = true });
        defer f.stop();
        f.setOwner(f.intern("CLIPBOARD_MANAGER"), 0x888);
        try testing.expect(try closeOwning(f, 10_000) < 1000);
        try testing.expectEqual(1, f.count(24, null));
    }
    {
        // Silent: given up on after its idle bound.
        const f = try Fake.start(.{});
        defer f.stop();
        f.setOwner(f.intern("CLIPBOARD_MANAGER"), 0x888);
        const took = try closeOwning(f, 50);
        try testing.expect(took >= 50 and took < 1000);
        const window = f.nth(4, null, -1).?.card32(4);
        const unmap = firstOn(f, 10, window);
        try testing.expect(unmap != 0 and unmap < f.nth(24, null, -1).?.seq);
    }
    {
        // Nothing copied: nothing asked.
        const f = try Fake.start(.{});
        defer f.stop();
        var w = try openOn(f);
        f.flusher = null;
        w.close();
        try f.waitCount(4, null, 1);
        try testing.expectEqual(0, f.count(24, null));
    }
}

test "x11 clipboard: #932: close's hand-over waits on the server alone: a wake or a closed watched fd doesn't end its wait" {
    const linux = std.os.linux;
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    const wake: linux.fd_t = @intCast(linux.eventfd(1, linux.EFD.CLOEXEC));
    defer _ = linux.close(wake);
    const closed: linux.fd_t = @intCast(linux.eventfd(0, linux.EFD.CLOEXEC));
    _ = linux.close(closed);
    w.wake_fd = wake;
    w.watch_fds[0] = closed;
    defer {
        w.wake_fd = -1;
        w.watch_fds[0] = -1;
    }
    const t = Connection.now();
    try w.waitServer(80);
    try testing.expect(Connection.now() - t >= 70);
}

/// `close` on a thread of its own, the test playing the clipboard
/// manager meanwhile (test-only).
const Closer = struct {
    w: *Window,
    took: i64 = 0,
    thread: std.Thread = undefined,

    fn run(c: *Closer) void {
        const t = Connection.now();
        c.w.close();
        c.took = Connection.now() - t;
    }

    fn start(c: *Closer) !void {
        c.thread = try std.Thread.spawn(.{}, run, .{c});
    }
};

/// Waits (5 s at most) until `n` requests with `opcode` went to `window`.
fn waitOn(f: *Fake, opcode: u8, window: u32, n: usize) !void {
    for (0..5000) |_| {
        if (countOn(f, opcode, window) >= n) return;
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    return error.Timeout;
}

/// A window owning the clipboard (10,000 bytes of text, a little HTML)
/// on `f`, max_request 1024, its manager `manager`; closing on a
/// thread, the manager's MULTIPLE (UTF8_STRING into 0x601, text/html
/// into 0x602) answered. Its atoms copied (test-only).
fn closeToManager(f: *Fake, c: *Closer, w: *Window, big: []u8, idle_ms: i64) !atom_names.Atoms {
    const manager = 0x888;
    f.setOwner(f.intern("CLIPBOARD_MANAGER"), manager);
    w.input_time = 50;
    _ = try w.setClipboardData(&.{ .{ .mime = formats.text, .data = pattern(big) }, .{ .mime = "text/html", .data = "<b>kept</b>" } });
    try turns(f, w, 3);
    const a = w.atoms;
    const win = w.window;
    w.clipboard.save_idle = idle_ms;
    f.flusher = null;
    c.* = .{ .w = w };
    try c.start();
    // The manager: CLIPBOARD_MANAGER converted, SAVE_TARGETS read (what
    // the window wrote on itself), then MULTIPLE of what it lists.
    try f.waitCount(24, null, 1);
    const cs = f.nth(24, null, -1).?;
    try testing.expectEqual([3]u32{ win, a.clipboard_manager, a.save_targets }, [3]u32{ cs.card32(4), cs.card32(8), cs.card32(12) });
    var reqs: [1024]test_server.Request = undefined;
    var listed: [32]u32 = undefined;
    var saved: []u32 = &.{};
    for (f.requests(&reqs)) |r| if (r.opcode == 18 and r.card32(4) == win and r.card32(8) == a.save_targets) {
        saved = atomsOf(r.bytes[24..][0 .. 4 * r.card32(20)], &listed);
    };
    const utf8_string = f.atom("UTF8_STRING");
    const html = f.atom("text/html");
    try testing.expect(hasAtom(saved, utf8_string) and hasAtom(saved, html));
    f.setProperty(manager, 0x600, a.atom_pair, 32, &targetsOf(4, .{ utf8_string, 0x601, html, 0x602 }), false);
    f.send(&test_server.selectionRequest(60, win, manager, a.clipboard, a.multiple, 0x600));
    try waitOn(f, 25, manager, 1);
    var ns: [2]Notify = undefined;
    try testing.expectEqual(0x600, notifies(f, manager, &ns)[0].property);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("<b>kept</b>", f.property(manager, 0x602, &buf).?.data);
    const incr = f.property(manager, 0x601, &buf).?;
    try testing.expectEqual(a.incr, incr.type);
    try testing.expectEqual(big.len, std.mem.readInt(u32, incr.data[0..4], .little));
    return a;
}

/// The manager's next INCR chunk of 0x601: its delete, the chunk after
/// (test-only).
fn nextChunk(f: *Fake, out: *std.ArrayList(u8)) !usize {
    const manager = 0x888;
    const before = countOn(f, 18, manager);
    f.deleteProperty(manager, 0x601, true);
    try waitOn(f, 18, manager, before + 1);
    var buf: [8192]u8 = undefined;
    const got = f.property(manager, 0x601, &buf) orelse return error.TestUnexpectedResult;
    try out.appendSlice(testing.allocator, got.data);
    return got.len;
}

test "x11 clipboard: #932: close with a clipboard manager: SAVE_TARGETS, MULTIPLE of ATOM_PAIR, a pair by INCR chunk by chunk past the idle bound (each delete heard), then its notify ends the wait" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    var c: Closer = undefined;
    var big: [10_000]u8 = undefined;
    const win = w.window;
    const a = try closeToManager(f, &c, &w, &big, 300);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    // Slower than the idle bound in all, each chunk within it.
    while (true) {
        std.Io.sleep(testing.io, .fromMilliseconds(120), .awake) catch {};
        if (try nextChunk(f, &got) == 0) break;
    }
    try testing.expectEqualSlices(u8, &big, got.items);
    try testing.expectEqual(0, f.count(4, null)); // still waiting
    const t = Connection.now();
    f.send(&test_server.selectionNotify(70, win, a.clipboard_manager, a.save_targets, a.save_targets, true));
    c.thread.join();
    try testing.expect(Connection.now() - t < 250); // the notify, not the bound
    try testing.expect(c.took >= 400);
    try testing.expectEqual(1, f.count(4, null));
}

test "x11 clipboard: #932: close with a clipboard manager that dies mid-INCR: BadWindow ends its answer, the idle bound the wait" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    var c: Closer = undefined;
    var big: [10_000]u8 = undefined;
    _ = try closeToManager(f, &c, &w, &big, 200);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try testing.expect(try nextChunk(f, &got) > 0);
    // Gone: the next chunk's ChangeProperty a BadWindow, nothing more to it.
    f.goneWindow(0x888);
    const t = Connection.now();
    const before = countOn(f, 18, 0x888);
    f.deleteProperty(0x888, 0x601, true);
    try waitOn(f, 18, 0x888, before + 1);
    c.thread.join();
    const after = Connection.now() - t;
    try testing.expect(after >= 150 and after < 1500);
    try testing.expectEqual(before + 1, countOn(f, 18, 0x888));
    try testing.expectEqual(1, countOn(f, 2, 0x888)); // its mask not put back on a window gone
    try testing.expectEqual(1, f.count(4, null));
}

test "x11 clipboard: #932: a MULTIPLE list typed ATOM answered as ATOM_PAIR's" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    _ = try w.setClipboard("atoms");
    try turns(f, &w, 3);
    f.setProperty(other, 0x600, p.atom, 32, &targetsOf(2, .{ f.atom("UTF8_STRING"), 0x601 }), false);
    f.send(&test_server.selectionRequest(60, w.window, other, w.atoms.clipboard, w.atoms.multiple, 0x600));
    try turns(f, &w, 3);
    var ns: [2]Notify = undefined;
    try testing.expectEqual(0x600, notifies(f, other, &ns)[0].property);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("atoms", f.property(other, 0x601, &buf).?.data);
}

test "x11 clipboard: #932: a MULTIPLE whose list and notify no longer fit after its pairs: refused, the INCR answers it began ended" {
    const f = try Fake.start(.{ .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = undefined;
    _ = try w.setClipboard(pattern(&big));
    try turns(f, &w, 3);
    const r = parseRequest(&test_server.selectionRequest(60, w.window, other, w.atoms.clipboard, w.atoms.multiple, 0x600));
    var reply: [64]u8 = undefined;
    // UTF8_STRING by INCR (its mask and size: 44 bytes, room for 88
    // asked), a type not copied (None: the list written back, 84 bytes).
    const bytes = wire.testProperty(&reply, 0, w.atoms.atom_pair, 32, &targetsOf(4, .{ f.atom("UTF8_STRING"), 0x601, f.intern("image/png"), 0x602 }), 0);
    // The server stops reading: requests wait in the out buffer.
    f.pause(true);
    var noop: [128 << 10]u8 = undefined;
    var nw = wire.Writer.begin(&noop, 127, 0); // NoOperation
    nw.skip(noop.len - 4);
    const filler = try nw.finish(1 << 20);
    // Until the fake's reader has stopped, what's queued may still drain
    // (and room open up): fill, flush, until it holds and bytes wait.
    for (0..5000) |_| {
        while (!w.conn.wantsWrite()) _ = try w.conn.send(filler, &.{});
        if (f.isHeld()) {
            w.conn.flush() catch {};
            if (w.conn.wantsWrite()) break;
        }
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    } else return error.Timeout;
    w.conn.out_limit = w.conn.queued() + 88 + 20;
    try w.clipboard.multiplePairs(ctxOf(&w), r, bytes);
    w.conn.out_limit = Connection.default_out_limit;
    for (w.clipboard.transfers) |t| try testing.expectEqual(0, t.requestor);
    f.pause(false);
    try turns(f, &w, 3);
    var ns: [2]Notify = undefined;
    try testing.expectEqualSlices(Notify, &.{.{ .time = 60, .requestor = other, .selection = w.atoms.clipboard, .target = w.atoms.multiple, .property = 0 }}, notifies(f, other, &ns));
}

test "x11 clipboard: #932: save: the copy taken by another client while waiting ends it; a client's success counts only once the manager asked, a None (the server's or a client's) at once" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.setOwner(w.atoms.clipboard_manager, 0x888);
    const c = &w.clipboard;
    const a = w.atoms;
    w.input_time = 50;
    _ = try w.setClipboard("kept");
    try turns(f, &w, 3);
    // A client's success before the manager asked anything: passed
    // over (it can't have saved what it never read).
    try testing.expect(try c.save(ctxOf(&w)));
    f.send(&test_server.selectionNotify(70, w.window, a.clipboard_manager, a.save_targets, a.save_targets, true));
    try turns(f, &w, 2);
    try testing.expectEqual(Saved.waiting, c.saved);
    // Its None, though, is a refusal before asking (a manager may refuse
    // without reading): refused at once, not at the bound.
    f.send(&test_server.selectionNotify(70, w.window, a.clipboard_manager, a.save_targets, 0, true));
    try turns(f, &w, 2);
    try testing.expectEqual(Saved.refused, c.saved);
    // The server's None (no owner): refused at once.
    try testing.expect(try c.save(ctxOf(&w)));
    f.send(&test_server.selectionNotify(70, w.window, a.clipboard_manager, a.save_targets, 0, false));
    try turns(f, &w, 2);
    try testing.expectEqual(Saved.refused, c.saved);
    // Once it asked, its None refuses too.
    try testing.expect(try c.save(ctxOf(&w)));
    f.send(&test_server.selectionRequest(60, w.window, 0x888, a.clipboard, f.atom("UTF8_STRING"), 0x500));
    f.send(&test_server.selectionNotify(70, w.window, a.clipboard_manager, a.save_targets, 0, true));
    try turns(f, &w, 3);
    try testing.expectEqual(Saved.refused, c.saved);
    // The copy taken meanwhile: nothing left to hand over, the wait ends
    // (refused before the manager asked, done after: managers take the
    // clipboard once they have it).
    try testing.expect(try c.save(ctxOf(&w)));
    f.send(&test_server.selectionClear(80, w.window, a.clipboard));
    try turns(f, &w, 2);
    try testing.expectEqual(Saved.refused, c.saved);
    w.input_time = 90;
    _ = try w.setClipboard("again");
    try turns(f, &w, 3);
    try testing.expect(try c.save(ctxOf(&w)));
    f.send(&test_server.selectionRequest(95, w.window, 0x888, a.clipboard, f.atom("UTF8_STRING"), 0x500));
    f.send(&test_server.selectionClear(100, w.window, a.clipboard));
    try turns(f, &w, 3);
    try testing.expectEqual(Saved.done, c.saved);
}
