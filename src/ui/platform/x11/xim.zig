// SPDX-License-Identifier: MIT

//! #794: input methods on X11 through XIM, the client side, as Xlib
//! speaks it to ibus, fcitx and the rest: "The Input Method Protocol"
//! version 1.0 (https://www.x.org/releases/X11R7.7/doc/libX11/XIM/xim.html)
//! over its X transport, "XIM Transport Specification" revision 0.1
//! (https://www.x.org/releases/X11R7.7/doc/libX11/XIM/xtransport.html).
//!
//! `XMODIFIERS=@im=<name>` names the server; it runs where the root's
//! XIM_SERVERS lists `@server=<name>` and someone owns that selection.
//! We make an InputOnly window, send its owner `_XIM_XCONNECT`, and talk
//! to the window it answers with: messages of up to 20 bytes in a
//! ClientMessage, longer ones in one of our four properties on its
//! window (`ZUI_XIM_0`..`3`, taken again once it deletes them); its
//! messages come in ClientMessages, `_XIM_MOREDATA` chunks or our
//! window's properties. Then XIM_CONNECT, OPEN (the locale),
//! ENCODING_NEGOTIATION (UTF-8, then COMPOUND_TEXT) with GET_IM_VALUES
//! (the input styles: zui's preedit on the spot, then the IM's at the
//! caret, then its own window, then none), CREATE_IC. While the IC has
//! the focus (a caret and the keyboard) the keys XIM_SET_EVENT_MASK asks
//! for are forwarded; a synchronous one holds those after it, an
//! asynchronous one is followed by XIM_SYNC; one the IM gives back is the
//! app's; COMMIT is text, PREEDIT_* the preedit.
//!
//! Nothing is waited for: every request goes through the out buffer when
//! all of a step fits, else on a later turn; replies and errors by
//! sequence. The IM's messages are untrusted: each length, count and id
//! checked, sizes capped (`max_message`, `max_held`...); one that
//! doesn't read leaves the IM. ClientMessages are only heard on our own
//! window while a step waits for them, but any client can send one there
//! (SendEvent, as it can type keys through XTEST): what such a client
//! could do is what the IM could. An IM that doesn't answer a key within
//! `answer_ms` has its keys handed to the app, in order, until it sends
//! anything again (a key it gives back later dropped once); after an
//! XIM_SYNC that went unanswered asynchronous keys go without one, each
//! waiting for anything the IM says; an XIM_ERROR answers the first
//! request owed an answer; a handshake step unanswered for `setup_ms` is given
//! up, the server looked for again at most `max_retries` times in a row
//! (until XIM_SERVERS changes). Its window gone (DestroyNotify, a
//! BadWindow): the preedit cleared, keys the app's, looked for again.
//!
//! ponytail: what fcitx5 and IBus offer over D-Bus is preferred (#937,
//! `dbus/InputMethod.zig`), XIM the fallback; COMPOUND_TEXT read as
//! ASCII, Latin-1 and its UTF-8 segment only; transport major 0 alone,
//! no TRANSPORT or LOCALES conversions, no trigger keys, QUERY_EXTENSION,
//! string conversion, geometry, status, RESET_IC or authentication;
//! preedit feedback ignored; a keysym-only commit types only a printable
//! character; one IC, for the main window (#929); a key the app was
//! handed after `answer_ms` and the IM commits text for later is typed
//! twice.

const std = @import("std");
const builtin = @import("builtin");
const event = @import("../event.zig");
const Event = event.Event;
const utf8 = @import("../../text/utf8.zig");
const keys = @import("../key.zig");
const wire = @import("wire.zig");
const Connection = @import("Connection.zig");
const atom_names = @import("atoms.zig");
const selection = @import("selection.zig");
const log = std.log.scoped(.x11);

/// The longest server name (`@im=`) taken.
pub const max_name = 64;
/// The longest locale XIM_OPEN asks for.
pub const max_locale = 64;
/// The longest message read from the IM (its pieces put together).
pub const max_message = 16 << 10;
/// The most UTF-8 a commit gives the app.
pub const max_commit = 4096;
/// The most UTF-8 a preedit holds.
pub const max_preedit_bytes = 1024;
/// The most input styles read.
pub const max_styles = 32;
/// The most XIM_SERVERS entries read.
pub const max_servers = 64;
/// The most keys the IM has or waits to have.
pub const max_held = 64;
/// Properties of ours for long messages (`ZUI_XIM_0`..`3`).
pub const slots = 4;
/// How long a handshake step waits for its answer.
pub const setup_ms = 2000;
/// How long a key waits for the IM before it is the app's.
pub const answer_ms = 1000;
/// Handshakes failed in a row before waiting for XIM_SERVERS to change.
pub const max_retries = 3;
/// The bytes of a message one ClientMessage holds.
pub const cm_data = 20;

/// What a message that doesn't read as the protocol says fails with.
pub const Malformed = error{Malformed};

/// The environment an input method is picked by (`Window.setImEnv`):
/// `XMODIFIERS` names the server (`@im=<name>`, as Xlib reads it), the
/// locale variables the locale `XIM_OPEN` asks for.
pub const Env = struct { modifiers: ?[]const u8 = null, lc_all: ?[]const u8 = null, lc_ctype: ?[]const u8 = null, lang: ?[]const u8 = null };

/// The server `XMODIFIERS` names (`@im=<name>`, its other modifiers
/// passed over), null for none: unset, empty, `none`, longer than
/// `max_name` or not printable ASCII.
pub fn serverName(modifiers: ?[]const u8) ?[]const u8 {
    const m = modifiers orelse return null;
    var it = std.mem.splitScalar(u8, m, '@');
    while (it.next()) |part| {
        if (!std.mem.startsWith(u8, part, "im=")) continue;
        const name = part[3..];
        if (name.len == 0 or name.len > max_name or std.mem.eql(u8, name, "none")) return null;
        for (name) |c| if (c <= ' ' or c >= 0x7f) return null;
        return name;
    }
    return null;
}

/// The locale `XIM_OPEN` asks for: `LC_ALL`, else `LC_CTYPE`, else
/// `LANG`, the first set and not empty; "C" for none, or one longer
/// than `max_locale` or not printable ASCII.
pub fn localeOf(env: Env) []const u8 {
    for ([_]?[]const u8{ env.lc_all, env.lc_ctype, env.lang }) |v| {
        const text = v orelse continue;
        if (text.len == 0) continue;
        if (text.len > max_locale) return "C";
        for (text) |c| if (c <= ' ' or c >= 0x7f) return "C";
        return text;
    }
    return "C";
}

/// Input styles (XIMStyle, X11's Xlib.h): how the preedit and the status
/// are shown.
pub const style = struct {
    pub const preedit_callbacks = 0x0002;
    pub const preedit_position = 0x0004;
    pub const preedit_nothing = 0x0008;
    pub const preedit_none = 0x0010;
    pub const status_nothing = 0x0400;
    pub const status_none = 0x0800;
};

/// The styles zui takes, best first: the preedit zui draws (on the
/// spot), the IM's at the caret, the IM's own window, none.
pub const style_order = [_]u32{
    style.preedit_callbacks | style.status_nothing,
    style.preedit_position | style.status_nothing,
    style.preedit_nothing | style.status_nothing,
    style.preedit_none | style.status_none,
};

/// The first of `style_order` the server lists, null for none.
pub fn pickStyle(styles: []const u32) ?u32 {
    for (style_order) |want| if (std.mem.indexOfScalar(u32, styles, want) != null) return want;
    return null;
}

/// Whether `s` places the IM's windows at the caret (spotLocation).
pub fn spotted(s: u32) bool {
    return s & (style.preedit_callbacks | style.preedit_position) != 0;
}

/// Major opcodes (xim.txt § 7 "Protocol Number Values").
pub const op = struct {
    pub const connect = 1;
    pub const connect_reply = 2;
    pub const disconnect = 3;
    pub const @"error" = 20;
    pub const open = 30;
    pub const open_reply = 31;
    pub const register_triggerkeys = 34;
    pub const set_event_mask = 37;
    pub const encoding_negotiation = 38;
    pub const encoding_negotiation_reply = 39;
    pub const get_im_values = 44;
    pub const get_im_values_reply = 45;
    pub const create_ic = 50;
    pub const create_ic_reply = 51;
    pub const set_ic_values = 54;
    pub const set_ic_values_reply = 55;
    pub const set_ic_focus = 58;
    pub const unset_ic_focus = 59;
    pub const forward_event = 60;
    pub const sync = 61;
    pub const sync_reply = 62;
    pub const commit = 63;
    pub const preedit_start = 73;
    pub const preedit_start_reply = 74;
    pub const preedit_draw = 75;
    pub const preedit_caret = 76;
    pub const preedit_caret_reply = 77;
    pub const preedit_done = 78;
};

/// An XIM message: its opcodes and body (the header's length of it).
pub const Message = struct { major: u8, minor: u8, body: []const u8 };

/// Reads a message's header (xim.txt § 3.3: major, minor, length in
/// 4-byte units); bytes past it (a ClientMessage's padding) left out.
/// `Malformed` when the length passes the bytes or `max_message`.
pub fn parse(bytes: []const u8) Malformed!Message {
    if (bytes.len < 4) return error.Malformed;
    const n = @as(usize, std.mem.readInt(u16, bytes[2..4], .little)) * 4;
    if (4 + n > bytes.len or 4 + n > max_message) return error.Malformed;
    return .{ .major = bytes[0], .minor = bytes[1], .body = bytes[4..][0..n] };
}

/// A message being written, little-endian (the byte order XIM_CONNECT
/// says), its header patched by `finish`.
const Out = struct {
    buf: []u8,
    len: usize = 4,

    fn c8(o: *Out, v: u8) void {
        o.buf[o.len] = v;
        o.len += 1;
    }
    fn c16(o: *Out, v: u16) void {
        std.mem.writeInt(u16, o.buf[o.len..][0..2], v, .little);
        o.len += 2;
    }
    fn i16_(o: *Out, v: i16) void {
        o.c16(@bitCast(v));
    }
    fn c32(o: *Out, v: u32) void {
        std.mem.writeInt(u32, o.buf[o.len..][0..4], v, .little);
        o.len += 4;
    }
    fn raw(o: *Out, b: []const u8) void {
        @memcpy(o.buf[o.len..][0..b.len], b);
        o.len += b.len;
    }
    fn pad(o: *Out) void {
        while (o.len % 4 != 0) o.c8(0);
    }
    /// An attribute's header (id, value length) and its value's start.
    fn attrAt(o: *Out, id: u16) usize {
        o.c16(id);
        o.c16(0);
        return o.len;
    }
    fn endAttr(o: *Out, at: usize) void {
        std.mem.writeInt(u16, o.buf[at - 2 ..][0..2], @intCast(o.len - at), .little);
        o.pad();
    }
    fn finish(o: *Out, major: u8) []const u8 {
        o.pad();
        o.buf[0] = major;
        o.buf[1] = 0;
        std.mem.writeInt(u16, o.buf[2..4], @intCast((o.len - 4) / 4), .little);
        return o.buf[0..o.len];
    }
};

/// A message's body read in order; every read checked.
const In = struct {
    b: []const u8,
    i: usize = 0,

    fn take(r: *In, n: usize) Malformed![]const u8 {
        if (n > r.b.len - r.i) return error.Malformed;
        defer r.i += n;
        return r.b[r.i..][0..n];
    }
    fn c16(r: *In) Malformed!u16 {
        return std.mem.readInt(u16, (try r.take(2))[0..2], .little);
    }
    fn c32(r: *In) Malformed!u32 {
        return std.mem.readInt(u32, (try r.take(4))[0..4], .little);
    }
    fn i32_(r: *In) Malformed!i32 {
        return @bitCast(try r.c32());
    }
    /// Skips padding to a 4-byte boundary from `from`; padding cut
    /// short at the end is no error.
    fn align4(r: *In, from: usize) void {
        r.i = @min(r.b.len, r.i + (4 - (r.i - from) % 4) % 4);
    }
};

/// XIM_CONNECT: little-endian, protocol 1.0, no authentication.
pub fn writeConnect(buf: *[12]u8) []const u8 {
    var o: Out = .{ .buf = buf };
    o.c8(0x6c); // 'l'
    o.c8(0);
    o.c16(1);
    o.c16(0);
    o.c16(0);
    return o.finish(op.connect);
}

/// The longest message we send: XIM_OPEN with the longest locale (the
/// others are shorter: CREATE_IC's 64 bytes).
const max_out = 4 + 4 + max_locale;

/// XIM_OPEN of `locale` (at most `max_locale` bytes).
pub fn writeOpen(buf: *[4 + 4 + max_locale]u8, locale: []const u8) []const u8 {
    var o: Out = .{ .buf = buf };
    o.c8(@intCast(locale.len));
    o.raw(locale);
    return o.finish(op.open);
}

/// XIM_ENCODING_NEGOTIATION: UTF-8 first, then COMPOUND_TEXT.
pub fn writeEncodingNegotiation(buf: *[32]u8, im: u16) []const u8 {
    var o: Out = .{ .buf = buf };
    o.c16(im);
    o.c16(20);
    for ([_][]const u8{ "UTF-8", "COMPOUND_TEXT" }) |name| {
        o.c8(@intCast(name.len));
        o.raw(name);
    }
    o.c16(0);
    o.c16(0);
    return o.finish(op.encoding_negotiation);
}

/// XIM_GET_IM_VALUES of one attribute.
pub fn writeGetImValues(buf: *[12]u8, im: u16, id: u16) []const u8 {
    var o: Out = .{ .buf = buf };
    o.c16(im);
    o.c16(2);
    o.c16(id);
    return o.finish(op.get_im_values);
}

/// The attribute ids zui uses, by name (`parseOpenReply`); null where
/// the server lists none of that name and type.
pub const Attrs = struct { query_input_style: ?u16 = null, input_style: ?u16 = null, client_window: ?u16 = null, focus_window: ?u16 = null, preedit_attributes: ?u16 = null, spot_location: ?u16 = null };
/// XIM_OPEN_REPLY: the input method's id and the attributes.
pub const OpenReply = struct { im: u16, attrs: Attrs };

/// Reads XIM_OPEN_REPLY (xim.txt § 4.2): the IM's attributes (XIMATTR:
/// id, type, name) then the IC's, each list within its length, each
/// name within its entry.
pub fn parseOpenReply(body: []const u8) Malformed!OpenReply {
    var r: In = .{ .b = body };
    const im = try r.c16();
    var a: Attrs = .{};
    const im_list = try r.take(try r.c16());
    try readAttrs(im_list, &a, &.{.{ "queryInputStyle", 10, "query_input_style" }});
    const ic_len = try r.c16();
    _ = try r.c16();
    try readAttrs(try r.take(ic_len), &a, &.{
        .{ "inputStyle", 3, "input_style" },
        .{ "clientWindow", 5, "client_window" },
        .{ "focusWindow", 5, "focus_window" },
        .{ "preeditAttributes", 0x7fff, "preedit_attributes" },
        .{ "spotLocation", 12, "spot_location" },
    });
    return .{ .im = im, .attrs = a };
}

fn readAttrs(list: []const u8, a: *Attrs, comptime wanted: []const struct { []const u8, u16, []const u8 }) Malformed!void {
    var r: In = .{ .b = list };
    while (r.i < list.len) {
        const from = r.i;
        const id = try r.c16();
        const t = try r.c16();
        const name = try r.take(try r.c16());
        r.align4(from);
        inline for (wanted) |w| if (t == w[1] and std.mem.eql(u8, name, w[0])) {
            @field(a, w[2]) = id;
        };
    }
}

/// Input styles a server lists (at most `max_styles`).
pub const Styles = struct {
    list: [max_styles]u32 = undefined,
    len: usize = 0,
    pub fn slice(s: *const Styles) []const u32 {
        return s.list[0..s.len];
    }
};

/// Reads XIM_GET_IM_VALUES_REPLY's queryInputStyle (`query`) value
/// (XIMStyles: a count, then the styles); none when it lacks it,
/// `Malformed` for another IM's or a count past its value.
pub fn parseStyles(body: []const u8, im: u16, query: u16) Malformed!Styles {
    var r: In = .{ .b = body };
    if (try r.c16() != im) return error.Malformed;
    var list: In = .{ .b = try r.take(try r.c16()) };
    var out: Styles = .{};
    while (list.i < list.b.len) {
        const from = list.i;
        const id = try list.c16();
        var v: In = .{ .b = try list.take(try list.c16()) };
        list.align4(from);
        if (id != query) continue;
        const n = try v.c16();
        _ = try v.c16();
        const values = try v.take(@as(usize, n) * 4);
        out.len = @min(n, max_styles);
        for (out.list[0..out.len], 0..) |*s, i| s.* = std.mem.readInt(u32, values[4 * i ..][0..4], .little);
    }
    return out;
}

/// Where the IM's windows go for caret `area` (pixels): its left edge,
/// under it (spotLocation is a baseline), in INT16s.
pub fn spotOf(area: Event.Area) [2]i16 {
    return .{ toI16(area.x), toI16(area.y + area.h) };
}

fn toI16(v: f32) i16 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), -32768, 32767));
}

/// The preeditAttributes nested list holding spotLocation.
fn nestedSpot(o: *Out, attrs: Attrs, spot: [2]i16) void {
    const at = o.attrAt(attrs.preedit_attributes.?);
    const in = o.attrAt(attrs.spot_location.?);
    o.i16_(spot[0]);
    o.i16_(spot[1]);
    o.endAttr(in);
    o.endAttr(at);
}

/// XIM_CREATE_IC: the style, the client and focus window, and with a
/// spot (and the server's attributes for it) its spotLocation.
pub fn writeCreateIc(buf: *[64]u8, im: u16, attrs: Attrs, input_style: u32, window: u32, spot: ?[2]i16) []const u8 {
    var o: Out = .{ .buf = buf };
    o.c16(im);
    o.c16(0);
    const from = o.len;
    for ([_]struct { ?u16, u32 }{ .{ attrs.input_style, input_style }, .{ attrs.client_window, window }, .{ attrs.focus_window, window } }) |x| if (x[0]) |id| {
        const at = o.attrAt(id);
        o.c32(x[1]);
        o.endAttr(at);
    };
    if (spot) |s| if (attrs.preedit_attributes != null and attrs.spot_location != null) nestedSpot(&o, attrs, s);
    std.mem.writeInt(u16, buf[6..8], @intCast(o.len - from), .little);
    return o.finish(op.create_ic);
}

/// XIM_SET_IC_VALUES of the spot; null when the server has no
/// attributes for it.
pub fn writeSetIcValues(buf: *[32]u8, im: u16, ic: u16, attrs: Attrs, spot: [2]i16) ?[]const u8 {
    if (attrs.preedit_attributes == null or attrs.spot_location == null) return null;
    var o: Out = .{ .buf = buf };
    o.c16(im);
    o.c16(ic);
    o.c16(0);
    o.c16(0);
    nestedSpot(&o, attrs, spot);
    std.mem.writeInt(u16, buf[8..10], @intCast(o.len - 12), .little);
    return o.finish(op.set_ic_values);
}

/// A message of just the input method and context ids.
fn writeIds(buf: *[8]u8, major: u8, im: u16, ic: u16) []const u8 {
    var o: Out = .{ .buf = buf };
    o.c16(im);
    o.c16(ic);
    return o.finish(major);
}

/// XIM_SET_IC_FOCUS, or XIM_UNSET_IC_FOCUS.
pub fn writeIcFocus(buf: *[8]u8, im: u16, ic: u16, on: bool) []const u8 {
    return writeIds(buf, if (on) op.set_ic_focus else op.unset_ic_focus, im, ic);
}

/// XIM_SYNC.
pub fn writeSync(buf: *[8]u8, im: u16, ic: u16) []const u8 {
    return writeIds(buf, op.sync, im, ic);
}

/// XIM_SYNC_REPLY.
pub fn writeSyncReply(buf: *[8]u8, im: u16, ic: u16) []const u8 {
    return writeIds(buf, op.sync_reply, im, ic);
}

/// XIM_FORWARD_EVENT of a key event as the X server sent it, `serial`
/// its sequence number's high 16 bits.
pub fn writeForwardEvent(buf: *[44]u8, im: u16, ic: u16, sync: bool, serial: u16, ev: *const [32]u8) []const u8 {
    var o: Out = .{ .buf = buf };
    o.c16(im);
    o.c16(ic);
    o.c16(@intFromBool(sync));
    o.c16(serial);
    o.raw(ev);
    return o.finish(op.forward_event);
}

/// XIM_PREEDIT_START_REPLY: no limit on the preedit's length.
pub fn writePreeditStartReply(buf: *[12]u8, im: u16, ic: u16) []const u8 {
    var o: Out = .{ .buf = buf };
    o.c16(im);
    o.c16(ic);
    o.c32(@bitCast(@as(i32, -1)));
    return o.finish(op.preedit_start_reply);
}

/// XIM_PREEDIT_CARET_REPLY: the caret where it is now.
pub fn writePreeditCaretReply(buf: *[12]u8, im: u16, ic: u16, position: u32) []const u8 {
    var o: Out = .{ .buf = buf };
    o.c16(im);
    o.c16(ic);
    o.c32(position);
    return o.finish(op.preedit_caret_reply);
}

/// XIM_DISCONNECT.
pub fn writeDisconnect(buf: *[4]u8) []const u8 {
    var o: Out = .{ .buf = buf };
    return o.finish(op.disconnect);
}

/// The text a preedit holds (`max_preedit_bytes` of UTF-8) and its caret,
/// in characters as XIM counts them.
pub const Preedit = struct {
    bytes: [max_preedit_bytes]u8 = undefined,
    len: usize = 0,
    chars: usize = 0,
    caret: usize = 0,

    /// XIM_PREEDIT_DRAW: `length` characters from `first` replaced by
    /// `text` (valid UTF-8; cut on a character where it doesn't fit),
    /// the caret at `caret`; each number clamped to the text.
    pub fn draw(p: *Preedit, caret: i32, first: i32, length: i32, text: []const u8) void {
        const f = clampTo(first, p.chars);
        const l = clampTo(length, p.chars - f);
        const a = p.byteOf(f);
        const b = p.byteOf(f + l);
        const tail = p.len - b;
        var n = @min(text.len, p.bytes.len - a - tail);
        while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
        if (a + n <= b) {
            std.mem.copyForwards(u8, p.bytes[a + n ..][0..tail], p.bytes[b..][0..tail]);
        } else std.mem.copyBackwards(u8, p.bytes[a + n ..][0..tail], p.bytes[b..][0..tail]);
        @memcpy(p.bytes[a..][0..n], text[0..n]);
        p.len = a + n + tail;
        p.chars = count(p.bytes[0..p.len]);
        p.caret = clampTo(caret, p.chars);
    }

    /// XIM_PREEDIT_CARET: the caret moved by `direction` (XIMCaretDirection),
    /// to `position` when absolute; where it is now.
    // ponytail: word, line and vertical moves leave the caret.
    pub fn moveCaret(p: *Preedit, direction: u32, position: i32) u32 {
        switch (direction) {
            0 => p.caret = @min(p.caret + 1, p.chars),
            1 => p.caret -|= 1,
            8 => p.caret = 0,
            9 => p.caret = p.chars,
            10 => p.caret = clampTo(position, p.chars),
            else => {},
        }
        return @intCast(p.caret);
    }

    /// The preedit event: its text (cut at `Event.Preedit.max_preedit`)
    /// and the caret's byte offset.
    pub fn event(p: *const Preedit) Event.Preedit {
        return .init(p.bytes[0..p.len], p.byteOf(p.caret));
    }

    pub fn slice(p: *const Preedit) []const u8 {
        return p.bytes[0..p.len];
    }

    fn byteOf(p: *const Preedit, char: usize) usize {
        var i: usize = 0;
        var c: usize = 0;
        while (c < char and i < p.len) : (c += 1) i += utf8.decode(p.bytes[i..p.len]).len;
        return i;
    }
};

fn clampTo(v: i32, most: usize) usize {
    return @min(@as(usize, @intCast(@max(v, 0))), most);
}

fn count(text: []const u8) usize {
    var i: usize = 0;
    var c: usize = 0;
    while (i < text.len) : (c += 1) i += utf8.decode(text[i..]).len;
    return c;
}

/// XIM_COMMIT: its ids, whether the server waits for XIM_SYNC_REPLY,
/// and a keysym, text (in the negotiated encoding) or both.
pub const Commit = struct { im: u16, ic: u16, sync: bool, keysym: ?u32, text: []const u8 };

/// Reads XIM_COMMIT (xim.txt § 4.8): by its flag (#0002 chars, #0004
/// a keysym, both) the keysym and then the text, each within the body.
pub fn parseCommit(body: []const u8) Malformed!Commit {
    var r: In = .{ .b = body };
    const im = try r.c16();
    const ic = try r.c16();
    const flag = try r.c16();
    var c: Commit = .{ .im = im, .ic = ic, .sync = flag & 1 != 0, .keysym = null, .text = "" };
    if (flag & 4 != 0) {
        _ = try r.c16();
        c.keysym = try r.c32();
    }
    if (flag & 2 != 0) c.text = try r.take(try r.c16());
    return c;
}

/// XIM_PREEDIT_DRAW (xim.txt § 6.2.4): caret, the change, its text (in
/// the negotiated encoding; none when the status says so).
pub const Draw = struct { im: u16, ic: u16, caret: i32, first: i32, length: i32, text: []const u8 };

pub fn parseDraw(body: []const u8) Malformed!Draw {
    var r: In = .{ .b = body };
    var d: Draw = .{ .im = try r.c16(), .ic = try r.c16(), .caret = try r.i32_(), .first = try r.i32_(), .length = try r.i32_(), .text = "" };
    const status = try r.c32();
    const text = try r.take(try r.c16());
    if (status & 1 == 0) d.text = text;
    return d;
}

/// UTF-8 into `out`: invalid bytes as U+FFFD, controls but tab and
/// newline dropped, cut on a character where `out` ends.
pub fn cleanText(bytes: []const u8, out: []u8) []u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const d = utf8.decode(bytes[i..]);
        i += d.len;
        if (!emit(out, &n, d.cp)) break;
    }
    return out[0..n];
}

/// Appends `cp` as UTF-8 unless it's a control (tab and newline kept);
/// false once `out` is full.
fn emit(out: []u8, n: *usize, cp: u21) bool {
    if ((cp < 0x20 and cp != '\t' and cp != '\n') or (cp >= 0x7f and cp < 0xa0)) return true;
    var b: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &b) catch std.unicode.utf8Encode(utf8.replacement, &b) catch unreachable;
    if (n.* + len > out.len) return false;
    @memcpy(out[n.*..][0..len], b[0..len]);
    n.* += len;
    return true;
}

/// Text decoded from COMPOUND_TEXT; `unknown` when a character set
/// zui doesn't read came (as U+FFFD).
pub const Decoded = struct { text: []u8, unknown: bool };

const Set = enum { ascii, latin1, one, two };

/// COMPOUND_TEXT (X11's "Compound Text Encoding", version 1.1) as UTF-8
/// into `out`: GL in ASCII and GR in Latin-1's right half unless
/// designated otherwise (ESC ( F, ESC - F, ESC $ ( F, ESC $ ) F...), the
/// UTF-8 segment between ESC % G and ESC % @; other sets' characters a
/// U+FFFD each, extended segments one; directions (CSI ... ]) passed over.
// ponytail: only ASCII, Latin-1 and UTF-8 are read; CJK sets (what
// older IMs send) come as U+FFFD until a table for them is wanted.
pub fn decodeCompoundText(bytes: []const u8, out: []u8) Decoded {
    var n: usize = 0;
    var gl: Set = .ascii;
    var gr: Set = .latin1;
    var unknown = false;
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b == 0x1b) {
            var j = i + 1;
            while (j < bytes.len and bytes[j] >= 0x20 and bytes[j] <= 0x2f) j += 1;
            if (j >= bytes.len or bytes[j] < 0x30 or bytes[j] > 0x7e) break; // cut short or no escape
            const mid = bytes[i + 1 .. j];
            const final = bytes[j];
            i = j + 1;
            if (std.mem.eql(u8, mid, "%") and final == 'G') {
                // The UTF-8 segment, to ESC % @.
                const end = std.mem.indexOfPos(u8, bytes, i, "\x1b%@") orelse bytes.len;
                var k = i;
                while (k < end) {
                    const d = utf8.decode(bytes[k..end]);
                    k += d.len;
                    if (!emit(out, &n, d.cp)) return .{ .text = out[0..n], .unknown = unknown };
                }
                i = @min(bytes.len, end + 3);
            } else if (std.mem.eql(u8, mid, "%/")) {
                // An extended segment: M L its length, then that many bytes.
                if (i + 2 > bytes.len) break;
                const len = (@as(usize, bytes[i] & 0x7f) << 7) | (bytes[i + 1] & 0x7f);
                i = @min(bytes.len, i + 2 + len);
                unknown = true;
                if (!emit(out, &n, utf8.replacement)) break;
            } else if (std.mem.eql(u8, mid, "(")) {
                gl = if (final == 'B') .ascii else .one;
            } else if (std.mem.eql(u8, mid, ")")) {
                gr = .one;
            } else if (std.mem.eql(u8, mid, "-")) {
                gr = if (final == 'A') .latin1 else .one;
            } else if (std.mem.eql(u8, mid, "$(") or std.mem.eql(u8, mid, "$")) {
                gl = .two;
            } else if (std.mem.eql(u8, mid, "$)")) {
                gr = .two;
            }
            continue;
        }
        if (b == 0x9b) {
            // A direction (CSI 1 ], CSI 2 ], CSI ]): to its final byte.
            i += 1;
            while (i < bytes.len and (bytes[i] < 0x40 or bytes[i] > 0x7e)) i += 1;
            i += 1;
            continue;
        }
        const set: Set = if (b >= 0x21 and b <= 0x7e) gl else if (b >= 0xa0) gr else {
            // Space, tab and newline; other controls dropped.
            if (b == ' ' or b == '\t' or b == '\n') if (!emit(out, &n, b)) break;
            i += 1;
            continue;
        };
        const cp: u21, const width: usize = switch (set) {
            .ascii => .{ b, 1 },
            .latin1 => .{ b, 1 },
            .one => .{ utf8.replacement, 1 },
            .two => .{ utf8.replacement, 2 },
        };
        if (set == .one or set == .two) unknown = true;
        i += width;
        if (!emit(out, &n, cp)) break;
    }
    return .{ .text = out[0..n], .unknown = unknown };
}

/// What an input method's calls need of the window (as `selection.Ctx`).
pub const Ctx = struct {
    conn: *Connection,
    root: u32,
    /// The client and focus window.
    window: u32,
    atoms: *const atom_names.Atoms,
    /// The monotonic clock (ms).
    now: i64,
    /// The sequence number of the event being handled.
    event_seq: u64 = 0,
    /// The window, for `local` and `push`.
    owner: *anyopaque,
    /// A key event handled as if no input method took it.
    local: *const fn (*anyopaque, *const [32]u8) void,
    /// A preedit or text event for the app.
    push: *const fn (*anyopaque, Event) void,
};

pub const Error = Connection.Error;

/// Where the connection to the input method is: `off` (none named, or
/// no memory for it), `idle` (none found, or given up: waiting for
/// XIM_SERVERS to change), the server looked for (`locate`: its atom,
/// `servers`: XIM_SERVERS, `owner`: the selection's owner), the
/// handshake (`xconnect` to `create`, each step within `setup_ms`),
/// `ready` (an input context made).
pub const State = enum { off, idle, locate, servers, owner, xconnect, connect, open, negotiate, create, ready };

/// A key the input method has or will have (`Im.keys`): `held` waits
/// its turn; `sync` was forwarded synchronously and `probe`
/// asynchronously with an XIM_SYNC after it, each waiting for its
/// XIM_SYNC_REPLY.
/// A key on its way through the IM: `held` not sent yet, `sync` sent
/// synchronously, `probe` sent with an XIM_SYNC after it, `sent` sent
/// with neither (its wait ended by anything the IM says); `seq` the
/// server's sequence it came with.
/// `given`: the IM gave it back (the app has it) before its answer.
const Key = struct { ev: [32]u8, at: i64, seq: u64, kind: enum { held, sync, probe, sent }, given: bool = false };

/// A key `bypass` gave the app that the IM has: its type, keycode and
/// time, dropped once when the IM gives it back.
const Given = struct { kind: u8, code: u8, time: u32 };

/// What an answer owed to us is for (`Im.waits`).
const Wait = enum(u1) { key, set };

/// A short message owed to the server (a reply the out buffer had no
/// room for).
const Small = struct { bytes: [cm_data]u8, len: u8 };

/// Messages owed at most; past it the IM is left.
const max_owed = 16;
/// ClientMessages waiting behind a property read at most.
const max_inbound = 64;

const client_message = 33;
const structure_notify_mask = 1 << 17;
const property_change_mask = 1 << 22;
const bad_window = 3;
/// XIM_SET_EVENT_MASK's bits for key presses and releases (X's masks).
const key_press_mask = 1 << 0;
const key_release_mask = 1 << 1;

/// The client side of XIM over X's transport, for one window: started
/// by `start`, the window's events and replies handed to it, keys
/// through `key`, the caret through `want`; `tick` each turn.
pub const Im = struct {
    gpa: std.mem.Allocator,
    state: State = .off,
    /// The current state's requests are out (else sent once there's room).
    sent: bool = false,
    /// When the current handshake step gives up.
    deadline: i64 = 0,
    /// Handshakes failed in a row (`max_retries`).
    retries: u8 = 0,
    name: [max_name]u8 = undefined,
    name_len: u8 = 0,
    locale: [max_locale]u8 = undefined,
    locale_len: u8 = 0,
    /// The app's caret, and whether the window has the keyboard.
    area: ?Event.Area = null,
    active: bool = false,

    /// The request being answered while looking for the server.
    ask: u64 = 0,
    server_atom: u32 = 0,
    owner: u32 = 0,
    /// Our communication window, and the IM's.
    comm: u32 = 0,
    im_window: u32 = 0,
    /// The IM's window last left, and our window then (their late
    /// errors quiet).
    gone_window: u32 = 0,
    gone_comm: u32 = 0,
    /// XIM_SERVERS changed while busy: looked at again once idle.
    servers_changed: bool = false,
    /// A DestroyWindow of a communication window owed for room.
    owed_destroy: u32 = 0,
    im_id: u16 = 0,
    ic_id: u16 = 0,
    attrs: Attrs = .{},
    input_style: u32 = 0,
    /// Text from the IM in UTF-8 (else COMPOUND_TEXT).
    utf8_text: bool = false,
    got_encoding: bool = false,
    got_styles: bool = false,
    /// Text in a character set zui doesn't read was logged.
    warned_ct: bool = false,

    /// XIM_SET_EVENT_MASK's forward and synchronous masks, once it came.
    mask: ?[2]u32 = null,
    focus_sent: bool = false,
    spot_sent: ?[2]i16 = null,
    /// Answers owed to us in the order asked, bit i the i-th: 1 a
    /// SET_IC_VALUES', 0 a key's (XIM_SYNC_REPLY); an XIM_ERROR answers
    /// the first. At most 128, the oldest forgotten past them.
    waits: u128 = 0,
    waits_len: u8 = 0,
    /// Key answers owed for keys `bypass` gave the app: dropped as they
    /// come.
    stale_keys: u8 = 0,
    /// The IM refused a spot: not sent again.
    spot_off: bool = false,
    /// The IM didn't answer within `answer_ms`: keys the app's until it
    /// sends anything.
    stalled: bool = false,
    /// XIM_SYNC sent after asynchronous forwards (off once one went
    /// unanswered; those keys then wait for anything the IM says).
    probing: bool = true,
    /// Keys `bypass` gave the app that the IM may still give back.
    given: [max_held]Given = undefined,
    given_len: usize = 0,
    keys: [max_held]Key = undefined,
    keys_len: usize = 0,
    slot_busy: [slots]bool = @splat(false),
    /// Each slot's ChangeProperty (its error frees the slot).
    slot_seq: [slots]u64 = @splat(0),
    owed: [max_owed]Small = undefined,
    owed_len: usize = 0,

    /// A message coming in pieces (`max_message`), allocated by `start`.
    buf: []u8 = &.{},
    buf_len: usize = 0,
    inbound: [max_inbound][32]u8 = undefined,
    in_head: usize = 0,
    in_len: usize = 0,
    /// A property read on its way, and the length its message said.
    prop_seq: u64 = 0,
    prop_len: u32 = 0,
    preedit: Preedit = .{},
    preedit_shown: bool = false,
    /// Events handed to the app (`tick`'s answer).
    pushed: u32 = 0,

    pub fn init(gpa: std.mem.Allocator) Im {
        return .{ .gpa = gpa };
    }

    /// Starts on `env`'s server (`XMODIFIERS`' `@im=`), the one running
    /// torn down first; none named: off, nothing asked. Out of memory:
    /// off, logged at info.
    pub fn start(im: *Im, cx: Ctx, env: Env) Error!void {
        im.stop(cx);
        const name = serverName(env.modifiers) orelse {
            im.name_len = 0;
            return;
        };
        try im.begin(cx, name, localeOf(env));
    }

    /// Starts on the server and locale `from` was started on (#929:
    /// another window's), nothing when it was started on none.
    pub fn startLike(im: *Im, cx: Ctx, from: *const Im) Error!void {
        im.stop(cx);
        if (from.name_len == 0) return;
        try im.begin(cx, from.name[0..from.name_len], from.locale[0..from.locale_len]);
    }

    fn begin(im: *Im, cx: Ctx, name: []const u8, locale: []const u8) Error!void {
        // Kept first: out of memory, windows opened later still start
        // on the server asked for (`startLike`).
        @memcpy(im.name[0..name.len], name);
        im.name_len = @intCast(name.len);
        @memcpy(im.locale[0..locale.len], locale);
        im.locale_len = @intCast(locale.len);
        im.buf = im.gpa.alloc(u8, max_message) catch {
            log.info("no memory for the input method", .{});
            return;
        };
        im.retries = 0;
        im.goto(.locate);
        im.advance(cx) catch |err| switch (err) {
            error.OutOfMemory => {
                log.info("no memory for the input method", .{});
                im.stop(cx);
            },
            else => |e| return e,
        };
    }

    /// Leaves the input method (XIM_DISCONNECT, our window destroyed),
    /// nothing waited for. Its server's name and locale stay, for
    /// `startLike` (#929: a window opened after the first retired).
    pub fn stop(im: *Im, cx: Ctx) void {
        if (im.state == .off) return;
        im.teardown(cx, false) catch {};
        im.gpa.free(im.buf);
        const kept = im.*;
        im.* = .init(im.gpa);
        im.area = kept.area;
        im.active = kept.active;
        im.owed_destroy = kept.owed_destroy;
        im.name = kept.name;
        im.name_len = kept.name_len;
        im.locale = kept.locale;
        im.locale_len = kept.locale_len;
    }

    /// Whether keys go through the input method now.
    pub fn focused(im: *const Im) bool {
        return im.state == .ready and im.focus_sent and !im.stalled and im.area != null and im.active;
    }

    /// The caret (null: nothing takes text) and whether the window has
    /// the keyboard: the IC focused when both, its spot the caret's.
    pub fn want(im: *Im, cx: Ctx, area: ?Event.Area, active: bool) Error!void {
        im.area = area;
        im.active = active;
        try im.apply(cx);
    }

    /// A ClientMessage: true when it was the input method's.
    pub fn clientMessage(im: *Im, cx: Ctx, b: *const [32]u8) Error!bool {
        if (im.comm == 0 or card32(b, 4) != im.comm) return false;
        const format = b[1];
        const kind = card32(b, 8);
        switch (im.state) {
            .xconnect => if (kind == cx.atoms.xim_xconnect and format == 32) {
                const window = card32(b, 12);
                if (window == 0 or card32(b, 16) != 0) {
                    try im.fail(cx, "an input method speaking another transport", false);
                    return true;
                }
                // Our own windows or the root: we'd put our mask on them.
                if (window == cx.root or cx.conn.owns(window)) {
                    try im.fail(cx, "an input method naming a window of ours", false);
                    return true;
                }
                im.im_window = window;
                im.goto(.connect);
                try im.advance(cx);
            },
            .connect, .open, .negotiate, .create, .ready => {
                const ok = (kind == cx.atoms.xim_protocol and (format == 8 or format == 32)) or
                    (kind == cx.atoms.xim_moredata and format == 8);
                if (!ok) return true;
                if (im.in_len == max_inbound) {
                    try im.fail(cx, "an input method sending too much", true);
                    return true;
                }
                im.inbound[(im.in_head + im.in_len) % max_inbound] = b.*;
                im.in_len += 1;
                try im.drainIn(cx);
            },
            else => {},
        }
        return true;
    }

    /// A reply: true when it answered the input method's request.
    pub fn reply(im: *Im, cx: Ctx, seq: u64, bytes: []const u8) Error!bool {
        if (seq == 0 or im.state == .off) return false;
        if (seq == im.prop_seq) {
            im.prop_seq = 0;
            const p = wire.propertyValue(bytes) catch {
                try im.fail(cx, "a message that doesn't read", true);
                return true;
            };
            if (p.format != 8 or p.value.len < im.prop_len) {
                try im.fail(cx, "a message shorter than it said", true);
                return true;
            }
            try im.feed(cx, p.value[0..im.prop_len], true);
            try im.drainIn(cx);
            return true;
        }
        if (seq != im.ask) return false;
        im.ask = 0;
        if (bytes.len < 32) return im.idle("a reply that doesn't read");
        switch (im.state) {
            .locate => {
                im.server_atom = card32(bytes, 8);
                if (im.server_atom == 0) return im.idle("no input method named so");
                im.goto(.servers);
            },
            .servers => {
                const p = wire.propertyValue(bytes) catch return im.idle("XIM_SERVERS doesn't read");
                var listed = false;
                if (p.type == 4 and p.format == 32) {
                    var i: usize = 0;
                    while (i + 4 <= p.value.len and i < max_servers * 4) : (i += 4) {
                        listed = listed or card32(p.value, i) == im.server_atom;
                    }
                }
                if (!listed) return im.idle("XIM_SERVERS doesn't list it");
                im.goto(.owner);
            },
            .owner => {
                im.owner = card32(bytes, 8);
                if (im.owner == 0) return im.idle("nobody runs it");
                im.goto(.xconnect);
            },
            else => return true,
        }
        try im.advance(cx);
        return true;
    }

    fn idle(im: *Im, why: []const u8) bool {
        log.info("input method {s}: {s}", .{ im.name[0..im.name_len], why });
        im.goto(.idle);
        return true;
    }

    /// An X error: true when it answered the input method's request.
    pub fn failed(im: *Im, cx: Ctx, seq: u64, b: []const u8) Error!bool {
        if (im.state == .off or b.len < 8) return false;
        if (seq != 0 and seq == im.ask) {
            im.ask = 0;
            return im.idle("the server refused looking for it");
        }
        if (seq != 0 and seq == im.prop_seq) {
            im.prop_seq = 0;
            try im.fail(cx, "its message can't be read", true);
            return true;
        }
        if (seq != 0) for (&im.slot_seq, 0..) |*s, i| if (s.* == seq) {
            // That message lost: the IM reads nothing there.
            log.info("input method {s}: a message's property refused", .{im.name[0..im.name_len]});
            s.* = 0;
            im.slot_busy[i] = false;
            try im.retry(cx);
            return true;
        };
        if (b[1] != bad_window) return false;
        const resource = card32(b, 4);
        if (resource == 0) return false;
        if (resource == im.im_window or resource == im.owner) {
            try im.leave(cx, "gone");
            return true;
        }
        return resource == im.gone_window or resource == im.gone_comm or resource == im.comm;
    }

    /// A DestroyNotify (the server's): true when it was the IM's window.
    pub fn destroyed(im: *Im, cx: Ctx, b: *const [32]u8) Error!bool {
        if (im.im_window == 0 or card32(b, 8) != im.im_window) return false;
        try im.leave(cx, "gone");
        return true;
    }

    /// A PropertyNotify (the server's): our messages' properties deleted
    /// by the IM, the root's XIM_SERVERS changed.
    pub fn propertyChanged(im: *Im, cx: Ctx, window: u32, atom: u32, state: u8) Error!bool {
        if (im.state == .off) return false;
        if (window == cx.root and atom == cx.atoms.xim_servers) {
            if (im.state == .idle) {
                im.retries = 0;
                im.goto(.locate);
                try im.advance(cx);
            } else im.servers_changed = true;
            return true;
        }
        if (im.im_window == 0 or window != im.im_window) return false;
        if (state == 1) for (0..slots) |i| if (atom == slotAtom(cx, i)) {
            im.slot_busy[i] = false;
            im.slot_seq[i] = 0;
        };
        try im.retry(cx);
        return true;
    }

    /// A key event from the server: true when the input method has it
    /// (the app gets it when it's given back, or kept from the IM).
    pub fn key(im: *Im, cx: Ctx, b: *const [32]u8) Error!bool {
        if (!im.focused()) return false;
        if (im.keys_len == 0 and !im.wants(b)) return false;
        if (im.keys_len == max_held) {
            im.bypass(cx, false);
            return false;
        }
        // Nothing ahead of it and no room now: the app's at once.
        if (im.keys_len == 0 and im.owed_len == 0 and im.freeSlot() != null and !cx.conn.fits(forward_cost + 44)) return false;
        im.keys[im.keys_len] = .{ .ev = b.*, .at = cx.now, .seq = cx.event_seq, .kind = .held };
        im.keys_len += 1;
        try im.sendHeld(cx);
        return true;
    }

    fn wants(im: *const Im, b: *const [32]u8) bool {
        const m = im.mask orelse return false;
        return m[0] & maskOf(b) != 0;
    }

    /// Each turn: deadlines, then what waited for room. True when the
    /// app got events.
    pub fn tick(im: *Im, cx: Ctx) Error!bool {
        if (im.state == .off) {
            // A window `stop` couldn't destroy for room.
            if (im.owed_destroy != 0 and cx.conn.fits(8)) {
                try destroyWindow(cx, im.owed_destroy);
                im.owed_destroy = 0;
            }
            return false;
        }
        const before = im.pushed;
        if (im.handshaking() and im.sent and cx.now >= im.deadline) {
            try im.fail(cx, "no answer", true);
        }
        if (im.keys_len > 0 and cx.now >= im.keys[0].at + answer_ms) {
            log.info("input method {s}: no answer, keys typed without it", .{im.name[0..im.name_len]});
            im.bypass(cx, true);
        }
        try im.retry(cx);
        return im.pushed != before;
    }

    /// When `tick` has work (ms from `now`), null for none.
    pub fn timeout(im: *const Im, now: i64) ?i64 {
        var due: ?i64 = null;
        if (im.handshaking() and im.sent) due = im.deadline;
        if (im.keys_len > 0) {
            const k = im.keys[0].at + answer_ms;
            due = if (due) |d| @min(d, k) else k;
        }
        return if (due) |d| @max(0, d - now) else null;
    }

    fn handshaking(im: *const Im) bool {
        return switch (im.state) {
            .xconnect, .connect, .open, .negotiate, .create => true,
            else => false,
        };
    }

    /// What waited for room or a slot, in order.
    fn retry(im: *Im, cx: Ctx) Error!void {
        if (im.state == .idle and im.servers_changed) {
            im.servers_changed = false;
            im.retries = 0;
            im.goto(.locate);
        }
        if (im.owed_destroy != 0 and cx.conn.fits(8)) {
            try destroyWindow(cx, im.owed_destroy);
            im.owed_destroy = 0;
        }
        try im.flushOwed(cx);
        try im.advance(cx);
        try im.apply(cx);
        try im.sendHeld(cx);
        try im.drainIn(cx);
    }

    fn goto(im: *Im, s: State) void {
        im.state = s;
        im.sent = false;
    }

    /// Sends the current state's requests once they all fit.
    fn advance(im: *Im, cx: Ctx) Error!void {
        if (im.sent) return;
        const c = cx.conn;
        switch (im.state) {
            .locate => {
                if (!c.fits(8 + 8 + max_name)) return;
                var b: [8 + 8 + max_name]u8 = undefined;
                var full: [8 + max_name]u8 = undefined;
                const text = std.fmt.bufPrint(&full, "@server={s}", .{im.name[0..im.name_len]}) catch unreachable;
                var r = wire.Writer.begin(&b, 16, 1); // InternAtom, only if it exists
                r.card16(@intCast(text.len));
                r.card16(0);
                r.bytes(text);
                im.ask = try c.send(r.finish(0xffff) catch unreachable, &.{});
            },
            .servers => {
                if (!c.fits(24)) return;
                var g: [24]u8 = undefined;
                im.ask = try c.send(selection.getPropertyAt(&g, cx.root, cx.atoms.xim_servers, 0, max_servers, false), &.{});
            },
            .owner => {
                if (!c.fits(8)) return;
                var g: [8]u8 = undefined;
                im.ask = try c.send(selection.getOwner(&g, im.server_atom), &.{});
            },
            .xconnect => {
                if (!c.fits(32 + 44)) return;
                const comm = c.newId() catch {
                    _ = im.idle("out of window ids");
                    return;
                };
                try c.reserve(32 + 44);
                var b: [32]u8 = undefined;
                var r = wire.Writer.begin(&b, 1, 0); // CreateWindow, depth from the parent
                r.card32(comm);
                r.card32(cx.root);
                r.int16(-1);
                r.int16(-1);
                r.card16(1);
                r.card16(1);
                r.card16(0);
                r.card16(2); // InputOnly
                r.card32(0);
                r.values(&.{}, false);
                _ = try c.send(r.finish(0xffff) catch unreachable, &.{});
                im.comm = comm;
                var ev = clientEvent(im.owner, cx.atoms.xim_xconnect, 32);
                std.mem.writeInt(u32, ev[12..16], comm, .little);
                var se: [44]u8 = undefined;
                _ = try c.send(selection.sendEvent(&se, im.owner, 0, &ev), &.{});
            },
            .connect => {
                if (!c.fits(16 + 44)) return;
                try c.reserve(16 + 44);
                var m: [16]u8 = undefined;
                _ = try c.send(selection.eventMask(&m, im.im_window, structure_notify_mask | property_change_mask), &.{});
                var w: [12]u8 = undefined;
                if (!try im.sendMsg(cx, writeConnect(&w))) unreachable;
            },
            .open => {
                var o: [4 + 4 + max_locale]u8 = undefined;
                if (!try im.sendMsg(cx, writeOpen(&o, im.locale[0..im.locale_len]))) return;
            },
            .negotiate => {
                var e: [32]u8 = undefined;
                var g: [12]u8 = undefined;
                const enc = writeEncodingNegotiation(&e, im.im_id);
                const get = writeGetImValues(&g, im.im_id, im.attrs.query_input_style.?);
                const n = msgCost(enc.len) + msgCost(get.len);
                if (im.freeSlot() == null or !c.fits(n)) return;
                try c.reserve(n);
                if (!try im.sendMsg(cx, enc) or !try im.sendMsg(cx, get)) unreachable;
            },
            .create => {
                var m: [64]u8 = undefined;
                const spot: ?[2]i16 = if (!spotted(im.input_style)) null else if (im.area) |a| spotOf(a) else null;
                if (!try im.sendMsg(cx, writeCreateIc(&m, im.im_id, im.attrs, im.input_style, cx.window, spot))) return;
                im.spot_sent = spot;
            },
            .off, .idle, .ready => return,
        }
        im.sent = true;
        im.deadline = cx.now + setup_ms;
    }

    /// The IC's spot and focus as `want` says, spot first, each once
    /// there's room.
    fn apply(im: *Im, cx: Ctx) Error!void {
        if (im.state != .ready) return;
        const on = im.area != null and im.active;
        // Keys back to the app before the leave, whatever waits.
        if (!on and im.focus_sent) im.bypass(cx, false);
        // Replies owed go first.
        if (im.owed_len > 0) return;
        if (spotted(im.input_style) and !im.spot_off) if (im.area) |a| {
            const spot = spotOf(a);
            const same = if (im.spot_sent) |s| s[0] == spot[0] and s[1] == spot[1] else false;
            if (!same) {
                var m: [32]u8 = undefined;
                if (writeSetIcValues(&m, im.im_id, im.ic_id, im.attrs, spot)) |msg| {
                    if (!try im.sendMsg(cx, msg)) return;
                    im.expect(.set);
                }
                im.spot_sent = spot;
            }
        };
        if (on == im.focus_sent) return;
        var m: [8]u8 = undefined;
        if (!try im.sendMsg(cx, writeIcFocus(&m, im.im_id, im.ic_id, on))) return;
        im.focus_sent = on;
    }

    /// Forwards held keys in order while nothing synchronous is on its
    /// way; those the IM's mask leaves out the app's at their turn, once
    /// no key ahead is with the IM.
    fn sendHeld(im: *Im, cx: Ctx) Error!void {
        if (im.state != .ready) return;
        while (true) {
            var i: usize = 0;
            while (i < im.keys_len and im.keys[i].kind != .held) : (i += 1) {
                if (im.keys[i].kind == .sync) return;
            }
            if (i == im.keys_len) return;
            const k = &im.keys[i];
            if (!im.wants(&k.ev)) {
                if (i > 0) return;
                const ev = k.ev;
                im.remove(i);
                im.local(cx, &ev);
                continue;
            }
            const sync = im.mask.?[1] & maskOf(&k.ev) != 0;
            const probe = !sync and im.probing;
            const n = forward_cost + if (probe) @as(usize, 44) else 0;
            if (im.owed_len > 0 or im.freeSlot() == null or !cx.conn.fits(n)) return;
            try cx.conn.reserve(n);
            var f: [44]u8 = undefined;
            const serial: u16 = @truncate(k.seq >> 16);
            if (!try im.sendMsg(cx, writeForwardEvent(&f, im.im_id, im.ic_id, sync, serial, &k.ev))) unreachable;
            k.at = cx.now;
            if (sync) {
                k.kind = .sync;
                im.expect(.key);
                return;
            }
            if (probe) {
                var s: [8]u8 = undefined;
                if (!try im.sendMsg(cx, writeSync(&s, im.im_id, im.ic_id))) unreachable;
                k.kind = .probe;
                im.expect(.key);
            } else k.kind = .sent;
        }
    }

    fn remove(im: *Im, i: usize) void {
        std.mem.copyForwards(Key, im.keys[i .. im.keys_len - 1], im.keys[i + 1 .. im.keys_len]);
        im.keys_len -= 1;
    }

    /// Every key the IM has or would have: the app's, in order; those it
    /// may still give back dropped, once each, when they come (`given`),
    /// their answers too (`stale_keys`). With `stall`, keys stay the
    /// app's until the IM sends anything.
    fn bypass(im: *Im, cx: Ctx, stall: bool) void {
        const n = im.keys_len;
        im.keys_len = 0;
        for (im.keys[0..n]) |*k| {
            if (k.given) {
                // The app has it: only its answer is still owed.
                if (k.kind != .sent) im.stale_keys +|= 1;
                if (k.kind == .probe and stall) im.probing = false;
                continue;
            }
            if (k.kind != .held) {
                im.remember(&k.ev);
                if (k.kind != .sent) im.stale_keys +|= 1;
                if (k.kind == .probe and stall) im.probing = false;
            }
            im.local(cx, &k.ev);
        }
        if (stall and n > 0) im.stalled = true;
    }

    /// `ev`, a key the IM has, is the app's now: one given back later is
    /// dropped (`wasGiven`).
    fn remember(im: *Im, ev: *const [32]u8) void {
        if (im.given_len == max_held) {
            std.mem.copyForwards(Given, im.given[0 .. max_held - 1], im.given[1..max_held]);
            im.given_len -= 1;
        }
        im.given[im.given_len] = .{ .kind = ev[0] & 0x7f, .code = ev[1], .time = card32(ev, 4) };
        im.given_len += 1;
    }

    /// The IM gave back `ev`, a key it has whose answer is owed: the
    /// app's now, so `bypass` doesn't give it again.
    fn gaveBack(im: *Im, ev: *const [32]u8) void {
        for (im.keys[0..im.keys_len]) |*k| {
            if (k.kind == .held or k.given) continue;
            if (k.ev[0] & 0x7f != ev[0] & 0x7f or k.ev[1] != ev[1] or card32(&k.ev, 4) != card32(ev, 4)) continue;
            k.given = true;
            return;
        }
    }

    /// Whether the IM gave back a key `bypass` gave the app (then
    /// forgotten).
    fn wasGiven(im: *Im, ev: *const [32]u8) bool {
        for (im.given[0..im.given_len], 0..) |g, i| {
            if (g.kind != ev[0] & 0x7f or g.code != ev[1] or g.time != card32(ev, 4)) continue;
            std.mem.copyForwards(Given, im.given[i .. im.given_len - 1], im.given[i + 1 .. im.given_len]);
            im.given_len -= 1;
            return true;
        }
        return false;
    }

    /// An answer now owed to us.
    fn expect(im: *Im, w: Wait) void {
        if (im.waits_len == 128) {
            im.waits >>= 1;
            im.waits_len -= 1;
        }
        im.waits |= @as(u128, @backingInt(w)) << @intCast(im.waits_len);
        im.waits_len += 1;
    }

    /// Takes the first answer owed of `w` (any: null): what it was for.
    fn answered(im: *Im, w: ?Wait) ?Wait {
        for (0..im.waits_len) |i| {
            const kind: Wait = @fromBackingInt(@intCast(@as(u1, @truncate(im.waits >> @intCast(i)))));
            if (w != null and kind != w.?) continue;
            const low = im.waits & ((@as(u128, 1) << @intCast(i)) - 1);
            const high = if (i == 127) 0 else (im.waits >> @intCast(i + 1)) << @intCast(i);
            im.waits = low | high;
            im.waits_len -= 1;
            return kind;
        }
        return null;
    }

    /// A key's answer: the first key the IM has done with (the next
    /// sent), unless it was for one `bypass` gave the app.
    fn keyAnswered(im: *Im) void {
        if (im.stale_keys > 0) {
            im.stale_keys -= 1;
        } else if (im.keys_len > 0 and im.keys[0].kind != .held) im.remove(0);
    }

    /// An XIM_ERROR answering a key: the IM didn't take it, so a key it
    /// never gave back is the app's (not lost), once.
    fn keyRefused(im: *Im, cx: Ctx) void {
        if (im.stale_keys > 0) {
            im.stale_keys -= 1;
            return;
        }
        if (im.keys_len == 0 or im.keys[0].kind == .held) return;
        const k = im.keys[0];
        im.remove(0);
        if (k.given) return;
        im.remember(&k.ev);
        im.local(cx, &k.ev);
    }

    /// The IM said something for our IC: not stalled, and keys sent
    /// without an answer to wait for done with.
    fn heard(im: *Im) void {
        im.stalled = false;
        var n: usize = 0;
        for (im.keys[0..im.keys_len]) |k| if (k.kind != .sent) {
            im.keys[n] = k;
            n += 1;
        };
        im.keys_len = n;
    }

    fn local(im: *Im, cx: Ctx, ev: *const [32]u8) void {
        im.pushed +%= 1;
        cx.local(cx.owner, ev);
    }

    fn push(im: *Im, cx: Ctx, e: Event) void {
        im.pushed +%= 1;
        cx.push(cx.owner, e);
    }

    /// ClientMessages in the order they came, each behind the property
    /// read before it.
    fn drainIn(im: *Im, cx: Ctx) Error!void {
        while (im.in_len > 0 and im.prop_seq == 0 and im.comm != 0) {
            const b = im.inbound[im.in_head];
            if (b[1] == 32) {
                const len = card32(&b, 12);
                if (len < 4 or len > max_message) return im.fail(cx, "a message past max_message", true);
                if (!cx.conn.fits(24)) return;
                im.pop();
                var g: [24]u8 = undefined;
                im.prop_seq = try cx.conn.send(selection.getPropertyAt(&g, im.comm, card32(&b, 16), 0, max_message / 4, true), &.{});
                im.prop_len = len;
                return;
            }
            im.pop();
            try im.feed(cx, b[12..32], card32(&b, 8) == cx.atoms.xim_protocol);
        }
    }

    fn pop(im: *Im) void {
        im.in_head = (im.in_head + 1) % max_inbound;
        im.in_len -= 1;
    }

    /// A piece of a message; the last ends it.
    fn feed(im: *Im, cx: Ctx, data: []const u8, last: bool) Error!void {
        if (data.len > im.buf.len - im.buf_len) return im.fail(cx, "a message past max_message", true);
        @memcpy(im.buf[im.buf_len..][0..data.len], data);
        im.buf_len += data.len;
        if (!last) return;
        const n = im.buf_len;
        im.buf_len = 0;
        try im.message(cx, im.buf[0..n]);
    }

    /// One whole message from the input method (tests call it too).
    pub fn message(im: *Im, cx: Ctx, bytes: []const u8) Error!void {
        const m = parse(bytes) catch return im.fail(cx, "a message that doesn't read", true);
        im.handle(cx, m) catch |err| switch (err) {
            error.Malformed => return im.fail(cx, "a message that doesn't read", true),
            else => |e| return e,
        };
    }

    fn handle(im: *Im, cx: Ctx, m: Message) Error!void {
        if (m.major == op.@"error") {
            if (im.state != .ready) return im.fail(cx, "refused", false);
            var r: In = .{ .b = m.body };
            const im_id = try r.c16();
            const ic_id = try r.c16();
            const flag = try r.c16();
            if ((flag & 1 != 0 and im_id != im.im_id) or (flag & 2 != 0 and ic_id != im.ic_id)) return;
            im.heard();
            // It answers what was asked first: a spot refused isn't sent
            // again, a key's wait ends (as Xlib's _XimSyncCheck) and the key,
            // unless given back, is the app's.
            if (im.answered(null)) |w| switch (w) {
                .set => im.spot_off = true,
                .key => im.keyRefused(cx),
            };
            return im.sendHeld(cx);
        }
        switch (im.state) {
            .connect => if (m.major == op.connect_reply) {
                im.goto(.open);
                try im.advance(cx);
            },
            .open => if (m.major == op.open_reply) {
                const r = try parseOpenReply(m.body);
                if (r.attrs.query_input_style == null or r.attrs.input_style == null or r.attrs.client_window == null) {
                    return im.fail(cx, "no input styles to ask for", false);
                }
                im.im_id = r.im;
                im.attrs = r.attrs;
                im.got_encoding = false;
                im.got_styles = false;
                im.goto(.negotiate);
                try im.advance(cx);
            },
            .negotiate => switch (m.major) {
                op.set_event_mask => try im.setMask(m.body, false),
                op.encoding_negotiation_reply => {
                    var r: In = .{ .b = m.body };
                    if (try r.c16() != im.im_id) return;
                    _ = try r.c16();
                    const index: i16 = @bitCast(try r.c16());
                    im.utf8_text = index == 0;
                    im.got_encoding = true;
                    try im.negotiated(cx);
                },
                op.get_im_values_reply => {
                    const s = try parseStyles(m.body, im.im_id, im.attrs.query_input_style.?);
                    im.input_style = pickStyle(s.slice()) orelse return im.fail(cx, "no input style zui takes", false);
                    im.got_styles = true;
                    try im.negotiated(cx);
                },
                else => {},
            },
            .create => switch (m.major) {
                op.create_ic_reply => {
                    var r: In = .{ .b = m.body };
                    if (try r.c16() != im.im_id) return;
                    im.ic_id = try r.c16();
                    im.goto(.ready);
                    im.retries = 0;
                    im.servers_changed = false;
                    try im.retry(cx);
                },
                op.set_event_mask => try im.setMask(m.body, true),
                else => {},
            },
            .ready => try im.ready(cx, m),
            else => {},
        }
    }

    fn negotiated(im: *Im, cx: Ctx) Error!void {
        if (!im.got_encoding or !im.got_styles) return;
        im.goto(.create);
        try im.advance(cx);
    }

    fn setMask(im: *Im, body: []const u8, any_ic: bool) Malformed!void {
        var r: In = .{ .b = body };
        if (try r.c16() != im.im_id) return;
        const ic = try r.c16();
        if (!any_ic and ic != im.ic_id and ic != 0) return;
        im.mask = .{ try r.c32(), try r.c32() };
    }

    /// A message while the IC is there: any of its own ends a stall.
    fn ready(im: *Im, cx: Ctx, m: Message) Error!void {
        if (m.major == op.set_event_mask) return im.setMask(m.body, false);
        var r: In = .{ .b = m.body };
        if (try r.c16() != im.im_id or try r.c16() != im.ic_id) return;
        im.heard();
        try im.fromIc(cx, m, &r);
        // Keys behind those it's done with.
        try im.sendHeld(cx);
    }

    fn fromIc(im: *Im, cx: Ctx, m: Message, r: *In) Error!void {
        switch (m.major) {
            op.set_ic_values_reply => _ = im.answered(.set),
            op.sync_reply => if (im.answered(.key) != null) im.keyAnswered(),
            op.sync => try im.sendSmall(cx, op.sync_reply, null),
            op.forward_event => {
                const flag = try r.c16();
                _ = try r.c16();
                const ev = (try r.take(32))[0..32];
                if (flag & 1 != 0) try im.sendSmall(cx, op.sync_reply, null);
                const kind = ev[0] & 0x7f;
                if (kind != 2 and kind != 3) return;
                if (im.wasGiven(ev)) return;
                im.gaveBack(ev);
                im.local(cx, ev);
            },
            op.commit => {
                const c = try parseCommit(m.body);
                if (c.sync) try im.sendSmall(cx, op.sync_reply, null);
                var out: [max_commit]u8 = undefined;
                var text: []const u8 = "";
                if (c.text.len > 0) {
                    text = im.decode(c.text, &out);
                } else if (c.keysym) |ks| {
                    // A keysym alone: its character when it types one.
                    const cp = keys.symOf(ks).cp;
                    var n: usize = 0;
                    if (cp >= 0x20) _ = emit(&out, &n, cp);
                    text = out[0..n];
                }
                if (text.len == 0) return;
                im.preedit = .{};
                im.preedit_shown = false;
                im.push(cx, .{ .preedit = .{} });
                var i: usize = 0;
                while (i < text.len) {
                    var n = @min(text.len - i, Event.Text.max_text);
                    while (i + n < text.len and text[i + n] & 0xc0 == 0x80) n -= 1;
                    im.push(cx, .{ .text = .init(text[i..][0..n]) });
                    i += n;
                }
            },
            op.preedit_start => {
                im.preedit = .{};
                try im.sendSmall(cx, op.preedit_start_reply, null);
            },
            op.preedit_draw => {
                const d = try parseDraw(m.body);
                var out: [max_preedit_bytes]u8 = undefined;
                im.preedit.draw(d.caret, d.first, d.length, im.decode(d.text, &out));
                im.preedit_shown = true;
                im.push(cx, .{ .preedit = im.preedit.event() });
            },
            op.preedit_caret => {
                const position = try r.i32_();
                const direction = try r.c32();
                const at = im.preedit.moveCaret(direction, position);
                try im.sendSmall(cx, op.preedit_caret_reply, at);
                if (im.preedit_shown) im.push(cx, .{ .preedit = im.preedit.event() });
            },
            op.preedit_done => {
                const shown = im.preedit_shown or im.preedit.len > 0;
                im.preedit = .{};
                im.preedit_shown = false;
                if (shown) im.push(cx, .{ .preedit = .{} });
            },
            else => {},
        }
    }

    /// Text from the IM as UTF-8: UTF-8 when agreed and it has no
    /// escapes, else COMPOUND_TEXT.
    fn decode(im: *Im, text: []const u8, out: []u8) []const u8 {
        if (im.utf8_text and std.mem.indexOfScalar(u8, text, 0x1b) == null) return cleanText(text, out);
        const d = decodeCompoundText(text, out);
        if (d.unknown and !im.warned_ct) {
            im.warned_ct = true;
            log.info("input method {s}: text in a character set zui doesn't read", .{im.name[0..im.name_len]});
        }
        return d.text;
    }

    /// A short reply (XIM_SYNC_REPLY, XIM_PREEDIT_START_REPLY,
    /// XIM_PREEDIT_CARET_REPLY with `arg`), owed while there's no room.
    fn sendSmall(im: *Im, cx: Ctx, major: u8, arg: ?u32) Error!void {
        var b: [12]u8 = undefined;
        const msg = switch (major) {
            op.sync_reply => writeSyncReply(b[0..8], im.im_id, im.ic_id),
            op.preedit_start_reply => writePreeditStartReply(&b, im.im_id, im.ic_id),
            else => writePreeditCaretReply(&b, im.im_id, im.ic_id, arg.?),
        };
        if (im.owed_len == 0 and try im.sendMsg(cx, msg)) return;
        if (im.owed_len == max_owed) return im.fail(cx, "the out buffer stays full", true);
        im.owed[im.owed_len] = .{ .bytes = undefined, .len = @intCast(msg.len) };
        @memcpy(im.owed[im.owed_len].bytes[0..msg.len], msg);
        im.owed_len += 1;
    }

    fn flushOwed(im: *Im, cx: Ctx) Error!void {
        var i: usize = 0;
        while (i < im.owed_len) : (i += 1) {
            const s = &im.owed[i];
            if (!try im.sendMsg(cx, s.bytes[0..s.len])) break;
        }
        std.mem.copyForwards(Small, im.owed[0 .. im.owed_len - i], im.owed[i..im.owed_len]);
        im.owed_len -= i;
    }

    fn freeSlot(im: *const Im) ?usize {
        return std.mem.indexOfScalar(bool, &im.slot_busy, false);
    }

    /// Sends a message to the IM's window: up to 20 bytes in one
    /// ClientMessage, longer in a free ZUI_XIM_n property and a
    /// ClientMessage naming it, both or neither. False when there's no
    /// room or slot now.
    fn sendMsg(im: *Im, cx: Ctx, msg: []const u8) Error!bool {
        const c = cx.conn;
        if (!c.fits(msgCost(msg.len))) return false;
        var se: [44]u8 = undefined;
        if (msg.len <= cm_data) {
            var ev = clientEvent(im.im_window, cx.atoms.xim_protocol, 8);
            @memcpy(ev[12..][0..msg.len], msg);
            _ = try c.send(selection.sendEvent(&se, im.im_window, 0, &ev), &.{});
            return true;
        }
        const slot = im.freeSlot() orelse return false;
        var p: [24 + max_out]u8 = undefined;
        const atom = slotAtom(cx, slot);
        const change = selection.changeProperty(&p, @intCast(c.maxRequest() / 4), im.im_window, atom, 31, 8, false, msg) catch return false;
        try c.reserve(msgCost(msg.len));
        im.slot_seq[slot] = try c.send(change, &.{});
        var ev = clientEvent(im.im_window, cx.atoms.xim_protocol, 32);
        std.mem.writeInt(u32, ev[12..16], @intCast(msg.len), .little);
        std.mem.writeInt(u32, ev[16..20], atom, .little);
        _ = try c.send(selection.sendEvent(&se, im.im_window, 0, &ev), &.{});
        im.slot_busy[slot] = true;
        return true;
    }

    /// Leaves the input method (`teardown`), then looks for it again
    /// (`again`, at most `max_retries` in a row) or waits for
    /// XIM_SERVERS to change.
    fn fail(im: *Im, cx: Ctx, why: []const u8, again: bool) Error!void {
        log.info("input method {s}: {s}", .{ im.name[0..im.name_len], why });
        try im.teardown(cx, false);
        try im.relocate(cx, again);
    }

    /// The IM's window gone: nothing more sent to it, looked for again.
    fn leave(im: *Im, cx: Ctx, why: []const u8) Error!void {
        log.info("input method {s}: {s}", .{ im.name[0..im.name_len], why });
        try im.teardown(cx, true);
        try im.relocate(cx, true);
    }

    fn relocate(im: *Im, cx: Ctx, again: bool) Error!void {
        im.retries +|= 1;
        if (again and im.retries < max_retries) {
            im.goto(.locate);
            try im.advance(cx);
        }
    }

    /// The preedit cleared, the IM's keys the app's, XIM_DISCONNECT and
    /// our mask off its window (when there's room), our window destroyed
    /// (now or once there's room), everything else forgotten: idle.
    fn teardown(im: *Im, cx: Ctx, gone: bool) Error!void {
        if (im.preedit_shown or im.preedit.len > 0) im.push(cx, .{ .preedit = .{} });
        im.bypass(cx, false);
        const c = cx.conn;
        if (im.im_window != 0 and !gone) {
            var d: [4]u8 = undefined;
            if (im.owed_len == 0) _ = try im.sendMsg(cx, writeDisconnect(&d));
            if (c.fits(16)) {
                var m: [16]u8 = undefined;
                _ = try c.send(selection.eventMask(&m, im.im_window, 0), &.{});
            }
        }
        if (im.im_window != 0) im.gone_window = im.im_window;
        if (im.comm != 0) im.gone_comm = im.comm;
        if (im.owed_destroy != 0 and c.fits(8)) {
            try destroyWindow(cx, im.owed_destroy);
            im.owed_destroy = 0;
        }
        if (im.comm != 0) {
            // ponytail: one destroy owed at most; an older one still owed
            // goes with the connection.
            if (c.fits(8)) try destroyWindow(cx, im.comm) else im.owed_destroy = im.comm;
        }
        var fresh: Im = .init(im.gpa);
        fresh.buf = im.buf;
        fresh.name = im.name;
        fresh.name_len = im.name_len;
        fresh.locale = im.locale;
        fresh.locale_len = im.locale_len;
        fresh.area = im.area;
        fresh.active = im.active;
        fresh.retries = im.retries;
        fresh.gone_window = im.gone_window;
        fresh.gone_comm = im.gone_comm;
        fresh.servers_changed = im.servers_changed;
        fresh.owed_destroy = im.owed_destroy;
        fresh.warned_ct = im.warned_ct;
        fresh.pushed = im.pushed;
        fresh.state = .idle;
        im.* = fresh;
    }
};

/// A forward's bytes in the out buffer: its property and ClientMessage.
const forward_cost = msgCost(44);

/// What a message takes in the out buffer.
fn msgCost(len: usize) usize {
    return if (len <= cm_data) 44 else 24 + wire.pad4(len) + 44;
}

/// The XIM_SET_EVENT_MASK bit of a key event.
fn maskOf(ev: *const [32]u8) u32 {
    return if (ev[0] & 0x7f == 2) key_press_mask else key_release_mask;
}

fn slotAtom(cx: Ctx, i: usize) u32 {
    const a = cx.atoms;
    return switch (i) {
        0 => a.zui_xim_0,
        1 => a.zui_xim_1,
        2 => a.zui_xim_2,
        else => a.zui_xim_3,
    };
}

fn destroyWindow(cx: Ctx, window: u32) Error!void {
    var b: [8]u8 = undefined;
    var r = wire.Writer.begin(&b, 4, 0);
    r.card32(window);
    _ = try cx.conn.send(r.finish(0xffff) catch unreachable, &.{});
}

/// A ClientMessage of `kind` and `format` to `window`, its data zero.
fn clientEvent(window: u32, kind: u32, format: u8) [32]u8 {
    var ev: [32]u8 = @splat(0);
    ev[0] = client_message;
    ev[1] = format;
    std.mem.writeInt(u32, ev[4..8], window, .little);
    std.mem.writeInt(u32, ev[8..12], kind, .little);
    return ev;
}

fn card32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

const testing = std.testing;

test "xim: serverName reads XMODIFIERS' @im=; localeOf the first locale variable set" {
    try testing.expectEqualStrings("ibus", serverName("@im=ibus").?);
    try testing.expectEqualStrings("fcitx", serverName("@im=fcitx@foo=bar").?);
    try testing.expectEqualStrings("x", serverName("@foo=bar@im=x").?);
    for ([_]?[]const u8{ null, "", "@im=", "@im=none", "ibus", "@im=a b", "@im=\x01" }) |m| try testing.expectEqual(null, serverName(m));
    const long: [max_name + 1]u8 = @splat('a');
    try testing.expectEqual(null, serverName("@im=" ++ long));
    try testing.expectEqualStrings(long[0..max_name], serverName("@im=" ++ long[0..max_name]).?);
    try testing.expectEqualStrings("ja_JP.UTF-8", localeOf(.{ .lc_all = "ja_JP.UTF-8", .lc_ctype = "de_DE.UTF-8", .lang = "en_US.UTF-8" }));
    try testing.expectEqualStrings("de_DE.UTF-8", localeOf(.{ .lc_all = "", .lc_ctype = "de_DE.UTF-8", .lang = "en_US.UTF-8" }));
    try testing.expectEqualStrings("en_US.UTF-8", localeOf(.{ .lang = "en_US.UTF-8" }));
    try testing.expectEqualStrings("C", localeOf(.{}));
    try testing.expectEqualStrings("C", localeOf(.{ .lang = "x\x01" }));
    const wide: [max_locale + 1]u8 = @splat('a');
    try testing.expectEqualStrings("C", localeOf(.{ .lang = &wide }));
}

test "xim: a start out of memory is off, its server and locale kept for windows opened later" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // `start` reaches the X connection
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var im: Im = .init(failing.allocator());
    // Off and out of memory before anything is asked: the Ctx isn't read.
    try im.start(undefined, .{ .modifiers = "@im=b", .lang = "ja_JP.UTF-8" });
    try testing.expectEqual(State.off, im.state);
    try testing.expectEqualStrings("b", im.name[0..im.name_len]);
    try testing.expectEqualStrings("ja_JP.UTF-8", im.locale[0..im.locale_len]);
}

test "xim: XIM_CONNECT and XIM_OPEN as the spec lays them out; parse refuses a length past the bytes" {
    var b12: [12]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 1, 0, 2, 0, 0x6c, 0, 1, 0, 0, 0, 0, 0 }, writeConnect(&b12));
    var bo: [4 + 4 + max_locale]u8 = undefined;
    try testing.expectEqualSlices(u8, &[_]u8{ 30, 0, 3, 0, 11 } ++ "en_US.UTF-8", writeOpen(&bo, "en_US.UTF-8"));
    try testing.expectEqualSlices(u8, &[_]u8{ 30, 0, 1, 0, 1, 'C', 0, 0 }, writeOpen(&bo, "C"));
    const m = try parse(&.{ 2, 0, 1, 0, 1, 0, 0, 0 });
    try testing.expectEqual(2, m.major);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0 }, m.body);
    // Padding past the message (a ClientMessage's 20 bytes) is left out.
    try testing.expectEqual(4, (try parse(&.{ 2, 0, 1, 0, 1, 0, 0, 0, 9, 9, 9, 9 })).body.len);
    try testing.expectError(error.Malformed, parse(&.{ 1, 0, 2, 0, 1, 2, 3, 4 }));
    try testing.expectError(error.Malformed, parse(&.{ 1, 0, 0 }));
    var big: [max_message + 8]u8 = @splat(0);
    std.mem.writeInt(u16, big[2..4], (max_message + 4) / 4, .little);
    try testing.expectError(error.Malformed, parse(&big));
}

/// An XIMATTR list entry (test-only).
fn attr(out: []u8, at: *usize, id: u16, @"type": u16, name: []const u8) void {
    std.mem.writeInt(u16, out[at.*..][0..2], id, .little);
    std.mem.writeInt(u16, out[at.* + 2 ..][0..2], @"type", .little);
    std.mem.writeInt(u16, out[at.* + 4 ..][0..2], @intCast(name.len), .little);
    @memcpy(out[at.* + 6 ..][0..name.len], name);
    const end = at.* + 6 + name.len;
    at.* = std.mem.alignForward(usize, end, 4);
    @memset(out[end..at.*], 0);
}

/// An XIM_OPEN_REPLY's body with the attributes a server lists (test-only).
pub fn testOpenReply(buf: []u8, im: u16) []u8 {
    std.mem.writeInt(u16, buf[0..2], im, .little);
    var at: usize = 4;
    attr(buf, &at, 1, 10, "queryInputStyle");
    attr(buf, &at, 9, 3, "filterEvents");
    std.mem.writeInt(u16, buf[2..4], @intCast(at - 4), .little);
    const ic = at;
    at += 4;
    attr(buf, &at, 2, 3, "inputStyle");
    attr(buf, &at, 3, 5, "clientWindow");
    attr(buf, &at, 4, 5, "focusWindow");
    attr(buf, &at, 5, 0x7fff, "preeditAttributes");
    attr(buf, &at, 6, 12, "spotLocation");
    std.mem.writeInt(u16, buf[ic..][0..2], @intCast(at - ic - 4), .little);
    std.mem.writeInt(u16, buf[ic + 2 ..][0..2], 0, .little);
    return buf[0..at];
}

test "xim: XIM_OPEN_REPLY's attributes found by name and type; every cut or a lying length Malformed" {
    var buf: [256]u8 = undefined;
    const body = testOpenReply(&buf, 7);
    const r = try parseOpenReply(body);
    try testing.expectEqual(7, r.im);
    try testing.expectEqual(Attrs{ .query_input_style = 1, .input_style = 2, .client_window = 3, .focus_window = 4, .preedit_attributes = 5, .spot_location = 6 }, r.attrs);
    for (0..body.len) |n| try testing.expectError(error.Malformed, parseOpenReply(body[0..n]));
    // An attribute of another type is no attribute.
    var copy = buf;
    const typed = copy[0..body.len];
    typed[6] = 3; // queryInputStyle's type: CARD32
    try testing.expectEqual(null, (try parseOpenReply(typed)).attrs.query_input_style);
    // The IM list's length past the bytes.
    copy = buf;
    std.mem.writeInt(u16, copy[2..4], 0xfff0, .little);
    try testing.expectError(error.Malformed, parseOpenReply(copy[0..body.len]));
    // A name longer than its entry.
    copy = buf;
    std.mem.writeInt(u16, copy[8..10], 200, .little);
    try testing.expectError(error.Malformed, parseOpenReply(copy[0..body.len]));
    // Every byte flipped: an answer or Malformed, never a panic.
    for (0..body.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        copy = buf;
        copy[i] ^= x;
        _ = parseOpenReply(copy[0..body.len]) catch {};
    };
}

/// A GET_IM_VALUES_REPLY's body with queryInputStyle `id`'s styles (test-only).
pub fn testStyles(buf: []u8, im: u16, id: u16, list: []const u32) []u8 {
    const vlen = 4 + 4 * list.len;
    std.mem.writeInt(u16, buf[0..2], im, .little);
    std.mem.writeInt(u16, buf[2..4], @intCast(4 + vlen), .little);
    std.mem.writeInt(u16, buf[4..6], id, .little);
    std.mem.writeInt(u16, buf[6..8], @intCast(vlen), .little);
    std.mem.writeInt(u16, buf[8..10], @intCast(list.len), .little);
    std.mem.writeInt(u16, buf[10..12], 0, .little);
    for (list, 0..) |s, i| std.mem.writeInt(u32, buf[12 + 4 * i ..][0..4], s, .little);
    return buf[0 .. 12 + 4 * list.len];
}

test "xim: the input styles listed, and the one zui takes in its order; none it draws is null" {
    var buf: [256]u8 = undefined;
    const pos = style.preedit_position | style.status_nothing;
    const cb = style.preedit_callbacks | style.status_nothing;
    const nothing = style.preedit_nothing | style.status_nothing;
    const none = style.preedit_none | style.status_none;
    const s = try parseStyles(testStyles(&buf, 7, 1, &.{ nothing, pos, 0x0101 }), 7, 1);
    try testing.expectEqualSlices(u32, &.{ nothing, pos, 0x0101 }, s.slice());
    try testing.expectEqual(pos, pickStyle(s.slice()).?);
    try testing.expectEqual(cb, pickStyle(&.{ none, nothing, pos, cb }).?);
    try testing.expectEqual(nothing, pickStyle(&.{ none, nothing }).?);
    try testing.expectEqual(none, pickStyle(&.{none}).?);
    try testing.expectEqual(null, pickStyle(&.{ 0x0101, style.preedit_position | 0x0100 }));
    try testing.expectEqual(null, pickStyle(&.{}));
    // Another attribute, or another IM's reply: none.
    try testing.expectEqual(0, (try parseStyles(testStyles(&buf, 7, 2, &.{pos}), 7, 1)).len);
    try testing.expectError(error.Malformed, parseStyles(testStyles(&buf, 8, 1, &.{pos}), 7, 1));
    // A count past its value, every cut.
    const body = testStyles(&buf, 7, 1, &.{ pos, cb });
    std.mem.writeInt(u16, body[8..10], 3, .little);
    try testing.expectError(error.Malformed, parseStyles(body, 7, 1));
    std.mem.writeInt(u16, body[8..10], 2, .little);
    for (0..body.len) |n| try testing.expectError(error.Malformed, parseStyles(body[0..n], 7, 1));
    // More than max_styles: the first max_styles.
    var many: [max_styles + 8]u32 = @splat(pos);
    var big: [8 + 4 + 4 * many.len]u8 = undefined;
    try testing.expectEqual(max_styles, (try parseStyles(testStyles(&big, 7, 1, &many), 7, 1)).len);
}

test "xim: XIM_CREATE_IC and XIM_SET_IC_VALUES nest spotLocation in preeditAttributes; the spot under the caret, an i16" {
    const attrs: Attrs = .{ .query_input_style = 1, .input_style = 2, .client_window = 3, .focus_window = 4, .preedit_attributes = 5, .spot_location = 6 };
    var b: [64]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{
        50, 0, 10, 0, // XIM_CREATE_IC, 40 bytes
        7, 0, 36, 0, // im 7, 36 bytes of attributes
        2, 0, 4, 0, 0x04, 0x04, 0, 0, // inputStyle
        3, 0, 4, 0, 1, 0, 0x40, 0, // clientWindow
        4, 0, 4, 0, 1, 0, 0x40, 0, // focusWindow
        5, 0, 8, 0, 6, 0, 4, 0, 10, 0, 0xec, 0xff, // preeditAttributes { spotLocation 10, -20 }
    }, writeCreateIc(&b, 7, attrs, 0x404, 0x400001, .{ 10, -20 }));
    // Without a spot (or the attributes), none.
    try testing.expectEqual(4 + 4 + 24, writeCreateIc(&b, 7, attrs, 0x408, 0x400001, null).len);
    var no_focus = attrs;
    no_focus.focus_window = null;
    try testing.expectEqual(4 + 4 + 16, writeCreateIc(&b, 7, no_focus, 0x408, 0x400001, null).len);
    var s: [32]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 54, 0, 5, 0, 7, 0, 3, 0, 12, 0, 0, 0, 5, 0, 8, 0, 6, 0, 4, 0, 1, 0, 2, 0 }, writeSetIcValues(&s, 7, 3, attrs, .{ 1, 2 }).?);
    var bare = attrs;
    bare.spot_location = null;
    try testing.expectEqual(null, writeSetIcValues(&s, 7, 3, bare, .{ 1, 2 }));
    try testing.expectEqual([2]i16{ 10, 36 }, spotOf(.{ .x = 10.4, .y = 20, .w = 2, .h = 16 }));
    try testing.expectEqual([2]i16{ 32767, -32768 }, spotOf(.{ .x = 1e9, .y = -1e9, .w = 1, .h = 1 }));
    try testing.expectEqual([2]i16{ 0, 0 }, spotOf(.{ .x = std.math.nan(f32), .y = std.math.inf(f32), .w = 0, .h = 0 }));
}

test "xim: a preedit drawn and its caret moved by characters, every number clamped, cut on a character" {
    var p: Preedit = .{};
    p.draw(2, 0, 0, "日本");
    try testing.expectEqualStrings("日本", p.slice());
    try testing.expectEqual(6, p.event().cursor.?);
    p.draw(1, 1, 1, "x");
    try testing.expectEqualStrings("日x", p.slice());
    try testing.expectEqual(3, p.event().cursor.?);
    p.draw(-5, 10, 99, "y");
    try testing.expectEqualStrings("日xy", p.slice());
    try testing.expectEqual(0, p.caret);
    try testing.expectEqual(1, p.moveCaret(0, 0)); // forward a character
    try testing.expectEqual(3, p.moveCaret(9, 0)); // to the end
    try testing.expectEqual(3, p.moveCaret(0, 0)); // not past it
    try testing.expectEqual(2, p.moveCaret(1, 0)); // back one
    try testing.expectEqual(0, p.moveCaret(8, 0)); // to the start
    try testing.expectEqual(0, p.moveCaret(1, 0));
    try testing.expectEqual(3, p.moveCaret(10, 99)); // absolute, clamped
    try testing.expectEqual(1, p.moveCaret(10, 1));
    try testing.expectEqual(1, p.moveCaret(11, 0)); // don't change
    p.draw(0, 0, 3, "");
    try testing.expectEqualStrings("", p.slice());
    try testing.expectEqual(Event.Preedit{ .cursor = 0 }, p.event());
    // Past the room, cut on a character.
    var accents: [max_preedit_bytes + 6]u8 = undefined;
    for (0..accents.len / 2) |i| accents[2 * i ..][0..2].* = "é".*;
    p.draw(0, 0, 0, &accents);
    try testing.expectEqual(max_preedit_bytes, p.len);
    p.draw(0, 0, 0, "日");
    try testing.expectEqual(max_preedit_bytes, p.len);
    p.draw(0, 0, 1, "日");
    try testing.expect(p.len <= max_preedit_bytes and std.unicode.utf8ValidateSlice(p.slice()));
    try testing.expectEqual(max_preedit_bytes / 2 - 1, p.chars); // one taken, 日 no room
}

test "xim: XIM_COMMIT's text, keysym or both; cut short Malformed" {
    const chars = [_]u8{ 7, 0, 3, 0, 3, 0, 5, 0 } ++ "hello".* ++ [_]u8{0};
    const c = try parseCommit(&chars);
    try testing.expectEqual(Commit{ .im = 7, .ic = 3, .sync = true, .keysym = null, .text = c.text }, c);
    try testing.expectEqualStrings("hello", c.text);
    const sym = [_]u8{ 7, 0, 3, 0, 4, 0, 0, 0, 0x61, 0, 0, 0 };
    const k = try parseCommit(&sym);
    try testing.expectEqual(0x61, k.keysym.?);
    try testing.expectEqualStrings("", k.text);
    try testing.expect(!k.sync);
    const both = [_]u8{ 7, 0, 3, 0, 6, 0, 0, 0, 0x61, 0, 0, 0, 2, 0 } ++ "hi".*;
    const bt = try parseCommit(&both);
    try testing.expectEqual(0x61, bt.keysym.?);
    try testing.expectEqualStrings("hi", bt.text);
    for ([_][]const u8{ &chars, &sym, &both }, 0..) |m, which| for (0..m.len - 1) |n| {
        if (which == 0 and n >= 8 + 5) continue; // its padding
        try testing.expectError(error.Malformed, parseCommit(m[0..n]));
    };
}

test "xim: COMPOUND_TEXT: ASCII, Latin-1 and the UTF-8 segment read, other sets U+FFFD; cut on a character" {
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("abc", decodeCompoundText("abc", &out).text);
    try testing.expectEqualStrings("café", decodeCompoundText("caf\xe9", &out).text);
    try testing.expectEqualStrings("café", decodeCompoundText("caf\x1b-A\xe9", &out).text);
    const seg = decodeCompoundText("\x1b%G日本\x1b%@x", &out);
    try testing.expectEqualStrings("日本x", seg.text);
    try testing.expect(!seg.unknown);
    const jis = decodeCompoundText("a\x1b$(B\x30\x21\x30\x22\x1b(Bb", &out);
    try testing.expectEqualStrings("a\u{FFFD}\u{FFFD}b", jis.text);
    try testing.expect(jis.unknown);
    try testing.expectEqualStrings("\u{FFFD}", decodeCompoundText("\x1b-B\xe9", &out).text); // Latin-2
    try testing.expectEqualStrings("a\nb", decodeCompoundText("a\x01\nb\x7f", &out).text); // controls but newline and tab dropped
    try testing.expectEqualStrings("ab", decodeCompoundText("a\x9b1]b", &out).text); // a direction
    try testing.expectEqualStrings("a", decodeCompoundText("a\x1b", &out).text); // an escape cut short
    var small: [4]u8 = undefined;
    try testing.expectEqualStrings("ab", decodeCompoundText("ab\x1b%G日", &small).text);
    // Hostile bytes: valid UTF-8 out, never a panic.
    var prng: std.Random.DefaultPrng = .init(794);
    for (0..500) |_| {
        var in: [32]u8 = undefined;
        prng.random().bytes(&in);
        for (0..in.len) |i| if (prng.random().boolean()) {
            in[i] = 0x1b;
        };
        try testing.expect(std.unicode.utf8ValidateSlice(decodeCompoundText(&in, &out).text));
    }
}
