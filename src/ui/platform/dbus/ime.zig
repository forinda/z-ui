// SPDX-License-Identifier: MIT

//! #937: the portable parts of input methods over D-Bus (fcitx5, IBus),
//! what `InputMethod.zig` speaks on Linux: which one the environment
//! names (`pick`: `GTK_IM_MODULE`, then `QT_IM_MODULE`, then
//! `XMODIFIERS`' `@im=`, as GTK and Qt pick their modules), where IBus's
//! own bus is (`ibusBusFile`, `ibusAddressOf`: what `ibus_get_address`
//! reads), and their messages' bodies: fcitx's formatted preedit
//! (`a(si)i`, its caret in bytes), IBus's `IBusText` (a serialized
//! GVariant `(sa{sv}sv)`) and preedit (`vub`, its caret in characters),
//! the X modifiers a forwarded key carries (`modsOf`, `forwarded`).
//!
//! Every body is untrusted: exact signatures, every length checked by
//! `wire.Reader`, counts capped (`max_segments`), text through
//! `xim.cleanText` (controls dropped, cut on a character).
//!
//! Spec: fcitx5's D-Bus frontend (src/frontend/dbusfrontend, the
//! `org.fcitx.Fcitx.InputContext1` interface, as fcitx5-gtk calls it);
//! IBus's `IBusText` and `ibus_get_socket_path` (src/ibusshare.c,
//! src/ibustext.c); https://dbus.freedesktop.org/doc/dbus-specification.html.

const std = @import("std");
const wire = @import("wire.zig");
const xim = @import("../x11/xim.zig");
const utf8 = @import("../../text/utf8.zig");
const keys = @import("../key.zig");
const Event = @import("../event.zig").Event;

/// Which input method framework.
pub const Kind = enum { fcitx, ibus };

/// The variables `pick` reads (borrowed).
pub const Env = struct { gtk_im_module: ?[]const u8 = null, qt_im_module: ?[]const u8 = null, xmodifiers: ?[]const u8 = null };

/// The most preedit segments read.
pub const max_segments = 64;
/// The longest bus address read from IBus's file.
pub const max_address = 1024;
/// The longest machine id taken.
pub const max_machine_id = 64;

/// The framework a module name means: `fcitx`/`fcitx5`, `ibus`.
pub fn kindOf(name: []const u8) ?Kind {
    if (std.mem.eql(u8, name, "fcitx") or std.mem.eql(u8, name, "fcitx5")) return .fcitx;
    if (std.mem.eql(u8, name, "ibus")) return .ibus;
    return null;
}

/// The framework the environment names: the first of `GTK_IM_MODULE`
/// (a `:` list, as GTK 3 reads it), `QT_IM_MODULE` and `XMODIFIERS`'
/// `@im=` that names a module decides (Wayland's modules passed over:
/// not used on X11); fcitx or IBus, else null (`xim`, `uim`, `simple`:
/// XIM, or nothing).
pub fn pick(env: Env) ?Kind {
    for ([_]?[]const u8{ env.gtk_im_module, env.qt_im_module }) |v| {
        var it = std.mem.splitScalar(u8, v orelse continue, ':');
        while (it.next()) |raw| {
            const part = std.mem.trim(u8, raw, " \t");
            if (part.len == 0 or std.mem.eql(u8, part, "wayland") or std.mem.eql(u8, part, "waylandgtk")) continue;
            return kindOf(part);
        }
    }
    return kindOf(xim.serverName(env.xmodifiers) orelse return null);
}

/// What `ibusBusFile` reads (borrowed).
pub const IbusEnv = struct { config_home: ?[]const u8 = null, home: ?[]const u8 = null, display: ?[]const u8 = null };

/// The file IBus's daemon writes its address to, as
/// `ibus_get_socket_path`: `<config>/ibus/bus/<machine id>-<host>-<display
/// number>` (`$XDG_CONFIG_HOME`, else `~/.config`; `$DISPLAY`'s host
/// before its first `:`, `unix` when empty, its number to the `.`, `0`
/// without one), into `buf`. Null without a config dir, a machine id
/// that isn't one line of printable characters, a host or number with a
/// `/` in it, or no room.
pub fn ibusBusFile(buf: []u8, env: IbusEnv, machine_id: []const u8) ?[]const u8 {
    const id = std.mem.trim(u8, machine_id, " \t\r\n");
    if (id.len == 0 or id.len > max_machine_id) return null;
    for (id) |c| if (c <= ' ' or c >= 0x7f or c == '/') return null;
    var host: []const u8 = "unix";
    var number: []const u8 = "0";
    if (env.display) |d| {
        const colon = std.mem.indexOfScalar(u8, d, ':');
        const h = d[0 .. colon orelse d.len];
        if (h.len > 0) host = h;
        if (colon) |c| {
            const rest = d[c + 1 ..];
            number = rest[0 .. std.mem.indexOfScalar(u8, rest, '.') orelse rest.len];
        }
    }
    for ([_][]const u8{ host, number }) |part| {
        for (part) |c| if (c == '/' or c < ' ' or c == 0x7f) return null;
    }
    const config = if (env.config_home) |c| if (c.len > 0 and c[0] == '/') c else null else null;
    if (config) |c| return std.fmt.bufPrint(buf, "{s}/ibus/bus/{s}-{s}-{s}", .{ c, id, host, number }) catch null;
    const home = env.home orelse return null;
    if (home.len == 0 or home[0] != '/') return null;
    return std.fmt.bufPrint(buf, "{s}/.config/ibus/bus/{s}-{s}-{s}", .{ home, id, host, number }) catch null;
}

/// The `IBUS_ADDRESS=` line of IBus's file, trimmed; null when there is
/// none, it is empty or longer than `max_address` (a `#` comment line
/// doesn't start with it).
pub fn ibusAddressOf(text: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "IBUS_ADDRESS=")) continue;
        const v = std.mem.trim(u8, line["IBUS_ADDRESS=".len..], " \t\r");
        if (v.len == 0 or v.len > max_address) return null;
        return v;
    }
    return null;
}

/// The `IBUS_DAEMON_PID=` line of IBus's file: null when there is none;
/// one that isn't a positive decimal pid 0 (never a live process).
pub fn ibusPidOf(text: []const u8) ?i32 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "IBUS_DAEMON_PID=")) continue;
        const v = std.mem.trim(u8, line["IBUS_DAEMON_PID=".len..], " \t\r");
        const pid = std.fmt.parseInt(i32, v, 10) catch return 0;
        return if (pid > 0 and v[0] != '+') pid else 0;
    }
    return null;
}

/// Whether every `guid=` in a D-Bus address is `guid` (the server's, from
/// the handshake): an address naming another server's is refused.
pub fn guidsMatch(address: []const u8, guid: []const u8) bool {
    var entries = std.mem.splitScalar(u8, address, ';');
    while (entries.next()) |entry| {
        const colon = std.mem.indexOfScalar(u8, entry, ':') orelse continue;
        var pairs = std.mem.splitScalar(u8, entry[colon + 1 ..], ',');
        while (pairs.next()) |pair| {
            if (std.mem.startsWith(u8, pair, "guid=") and !std.ascii.eqlIgnoreCase(pair["guid=".len..], guid)) return false;
        }
    }
    return true;
}

/// A preedit read: its text (in the caller's buffer), its caret's byte
/// offset (null: none shown), whether it shows (IBus's `visible`).
pub const Preedit = struct { text: []u8, caret: ?usize, visible: bool = true };

/// fcitx's `UpdateFormattedPreedit` (`a(si)i`): the segments' texts one
/// after the other (their formats unread), the caret in bytes of them
/// (negative, past them or inside a character: hidden), cleaned into
/// `out`. More than `max_segments`, another signature: `Malformed`.
pub fn fcitxPreedit(m: wire.Message, out: []u8) wire.Error!Preedit {
    if (!std.mem.eql(u8, m.header.fields.signature, "a(si)i")) return error.Malformed;
    var r = m.reader();
    var segs = try r.array();
    const cursor = try r.int32();
    var n: usize = 0;
    var raw: usize = 0;
    var count: usize = 0;
    var caret: ?usize = null;
    while (segs.peek() != null) {
        count += 1;
        if (count > max_segments) return error.Malformed;
        var st = try segs.structure();
        const s = try st.string();
        _ = try st.int32();
        if (cursor >= 0 and caret == null) caret = caretIn(s, out, n, raw, @intCast(cursor));
        n += xim.cleanText(s, out[n..]).len;
        raw += s.len;
    }
    if (cursor >= 0 and caret == null and @as(usize, @intCast(cursor)) == raw) caret = n;
    return .{ .text = out[0..n], .caret = caret };
}

/// Where `cursor` (a raw byte offset) lands once cleaned, if it falls
/// within `s` (starting at raw offset `raw`, cleaned at `n`) on a
/// character's start.
fn caretIn(s: []const u8, out: []u8, n: usize, raw: usize, cursor: usize) ?usize {
    if (cursor < raw or cursor >= raw + s.len) return null;
    const k = cursor - raw;
    if (s[k] & 0xc0 == 0x80) return null;
    return n + xim.cleanText(s[0..k], out[n..]).len;
}

/// An `IBusText` in a variant: `(sa{sv}sv)` whose name is `IBusText`;
/// its text (raw, valid UTF-8).
pub fn ibusText(r: *wire.Reader) wire.Error![]const u8 {
    var v = try r.variant();
    if (!std.mem.eql(u8, v.sig, "(sa{sv}sv)")) return error.Malformed;
    var st = try v.structure();
    if (!std.mem.eql(u8, try st.string(), "IBusText")) return error.Malformed;
    try st.skip();
    const text = try st.string();
    try st.skip();
    return text;
}

/// IBus's `CommitText` (`v`): the text, cleaned into `out`.
pub fn ibusCommit(m: wire.Message, out: []u8) wire.Error![]u8 {
    if (!std.mem.eql(u8, m.header.fields.signature, "v")) return error.Malformed;
    var r = m.reader();
    return xim.cleanText(try ibusText(&r), out);
}

/// IBus's `UpdatePreeditText` (`vub`): the text and its caret (in
/// characters, past the end the end) cleaned into `out`, and whether it
/// shows (hidden text is kept: `ShowPreeditText` shows it).
pub fn ibusPreedit(m: wire.Message, out: []u8) wire.Error!Preedit {
    if (!std.mem.eql(u8, m.header.fields.signature, "vub")) return error.Malformed;
    var r = m.reader();
    const text = try ibusText(&r);
    const cursor = try r.uint32();
    const visible = try r.boolean();
    var i: usize = 0;
    var c: usize = 0;
    while (c < cursor and i < text.len) : (c += 1) i += utf8.decode(text[i..]).len;
    const caret = xim.cleanText(text[0..i], out).len;
    const cleaned = xim.cleanText(text, out);
    return .{ .text = cleaned, .caret = @min(caret, cleaned.len), .visible = visible };
}

/// X's core modifier bits (Shift, Lock, Control, Mod1 Alt, Mod2 Num
/// Lock, Mod4 Super) as named modifiers: what a forwarded key carries.
pub fn modsOf(state: u32) keys.Mods {
    return .{
        .shift = state & 1 != 0,
        .caps_lock = state & 2 != 0,
        .ctrl = state & 4 != 0,
        .alt = state & 8 != 0,
        .num_lock = state & 0x10 != 0,
        .super = state & 0x40 != 0,
    };
}

/// A key an input method sends back to the app (fcitx's `ForwardKey`,
/// IBus's `ForwardKeyEvent`): its key event and, pressed without Ctrl,
/// Alt or Super, the text its keysym types.
pub const Forwarded = struct { key: Event.Key, text: ?Event.Text };

pub fn forwarded(keysym: u32, code: u32, state: u32, release: bool) Forwarded {
    const mods = modsOf(state);
    var f: Forwarded = .{ .key = .{ .sym = keys.fromKeysym(keysym), .code = code, .mods = mods, .pressed = !release }, .text = null };
    if (release or mods.ctrl or mods.alt or mods.super) return f;
    const cp = keys.symOf(keysym).cp;
    if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return f;
    var b: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &b) catch return f;
    f.text = .init(b[0..len]);
    return f;
}

const testing = std.testing;

test "ime pick: GTK's module, then Qt's, then XMODIFIERS; fcitx or IBus, else none" {
    try testing.expectEqual(null, pick(.{}));
    try testing.expectEqual(Kind.fcitx, pick(.{ .gtk_im_module = "fcitx" }));
    try testing.expectEqual(Kind.fcitx, pick(.{ .gtk_im_module = "fcitx5", .qt_im_module = "ibus" }));
    try testing.expectEqual(Kind.ibus, pick(.{ .gtk_im_module = "wayland:ibus" }));
    try testing.expectEqual(Kind.ibus, pick(.{ .gtk_im_module = "", .qt_im_module = "ibus" }));
    try testing.expectEqual(Kind.fcitx, pick(.{ .xmodifiers = "@im=fcitx" }));
    // Another module named first decides: XIM, not a later variable's.
    try testing.expectEqual(null, pick(.{ .gtk_im_module = "xim", .qt_im_module = "ibus" }));
    try testing.expectEqual(null, pick(.{ .qt_im_module = "xim", .xmodifiers = "@im=ibus" }));
    try testing.expectEqual(null, pick(.{ .gtk_im_module = "uim", .xmodifiers = "@im=fcitx" }));
    try testing.expectEqual(null, pick(.{ .gtk_im_module = "xim:ibus" }));
    try testing.expectEqual(null, pick(.{ .gtk_im_module = "xim", .xmodifiers = "@im=uim" }));
    try testing.expectEqual(null, pick(.{ .gtk_im_module = "Fcitx", .xmodifiers = "@im=none" }));
}

test "ime ibusBusFile: as ibus_get_socket_path names it" {
    var buf: [256]u8 = undefined;
    const mid = "0123456789abcdef0123456789abcdef\n";
    try testing.expectEqualStrings("/home/a/.config/ibus/bus/0123456789abcdef0123456789abcdef-unix-0", ibusBusFile(&buf, .{ .home = "/home/a", .display = ":0" }, mid).?);
    try testing.expectEqualStrings("/cfg/ibus/bus/0123456789abcdef0123456789abcdef-unix-1", ibusBusFile(&buf, .{ .config_home = "/cfg", .home = "/home/a", .display = ":1.0" }, mid).?);
    try testing.expectEqualStrings("/home/a/.config/ibus/bus/m-localhost-10", ibusBusFile(&buf, .{ .config_home = "rel", .home = "/home/a", .display = "localhost:10.2" }, "m").?);
    try testing.expectEqualStrings("/h/.config/ibus/bus/m-unix-0", ibusBusFile(&buf, .{ .home = "/h" }, "m").?);
    // No config dir, a bad machine id, a slash in the display, no room.
    try testing.expectEqual(null, ibusBusFile(&buf, .{ .display = ":0" }, mid));
    try testing.expectEqual(null, ibusBusFile(&buf, .{ .home = "/h", .display = ":0" }, ""));
    try testing.expectEqual(null, ibusBusFile(&buf, .{ .home = "/h", .display = ":0" }, "a/b"));
    try testing.expectEqual(null, ibusBusFile(&buf, .{ .home = "/h", .display = ":0" }, "a b"));
    try testing.expectEqual(null, ibusBusFile(&buf, .{ .home = "/h", .display = "/tmp/x:0" }, "m"));
    try testing.expectEqual(null, ibusBusFile(&buf, .{ .home = "/h", .display = ":0/../x" }, "m"));
    try testing.expectEqual(null, ibusBusFile(buf[0..10], .{ .home = "/h", .display = ":0" }, "m"));
}

test "ime ibusPidOf and guidsMatch: the daemon's pid, the address's server" {
    try testing.expectEqual(@as(?i32, 1234), ibusPidOf("IBUS_ADDRESS=x\nIBUS_DAEMON_PID=1234\r\n"));
    try testing.expectEqual(null, ibusPidOf("IBUS_ADDRESS=x\n# IBUS_DAEMON_PID=1\n"));
    for ([_][]const u8{ "IBUS_DAEMON_PID=0", "IBUS_DAEMON_PID=-1", "IBUS_DAEMON_PID=+5", "IBUS_DAEMON_PID=", "IBUS_DAEMON_PID=12x", "IBUS_DAEMON_PID=99999999999" }) |t|
        try testing.expectEqual(@as(?i32, 0), ibusPidOf(t));
    const g = "0123456789abcdef0123456789abcdef";
    try testing.expect(guidsMatch("unix:abstract=/tmp/x", g));
    try testing.expect(guidsMatch("unix:abstract=/tmp/x,guid=0123456789ABCDEF0123456789abcdef", g));
    try testing.expect(guidsMatch("unix:path=/a,guid=" ++ g ++ ";unix:path=/b", g));
    try testing.expect(!guidsMatch("unix:abstract=/tmp/x,guid=ffff", g));
    try testing.expect(!guidsMatch("unix:path=/a;unix:path=/b,guid=ffffffffffffffffffffffffffffffff", g));
}

test "ime ibusAddressOf: the IBUS_ADDRESS line" {
    const file =
        \\# This file is created by ibus-daemon, please do not modify it.
        \\# IBUS_ADDRESS=unix:abstract=/tmp/wrong
        \\IBUS_ADDRESS=unix:abstract=/home/a/.cache/ibus/dbus-x,guid=0123
        \\IBUS_DAEMON_PID=1234
        \\
    ;
    try testing.expectEqualStrings("unix:abstract=/home/a/.cache/ibus/dbus-x,guid=0123", ibusAddressOf(file).?);
    try testing.expectEqual(null, ibusAddressOf("IBUS_DAEMON_PID=1\n"));
    try testing.expectEqual(null, ibusAddressOf("IBUS_ADDRESS=  \n"));
    try testing.expectEqualStrings("x", ibusAddressOf("IBUS_ADDRESS=x\r\n").?);
    var long: [13 + max_address + 1]u8 = @splat('a');
    @memcpy(long[0..13], "IBUS_ADDRESS=");
    try testing.expectEqual(null, ibusAddressOf(&long));
}

/// A message holding `body` of `sig`, as a reader takes it.
fn testMessage(sig: []const u8, body: []const u8) wire.Message {
    return .{ .header = .{ .kind = .signal, .serial = 1, .fields = .{ .signature = sig } }, .body = body };
}

fn fcitxBody(gpa: std.mem.Allocator, out: *std.ArrayList(u8), segs: []const []const u8, cursor: i32) !void {
    var w: wire.Writer = .init(gpa, out);
    const a = try w.beginArray('(');
    for (segs) |s| {
        try w.structure();
        try w.string(s);
        try w.int32(8);
    }
    try w.endArray(a);
    try w.int32(cursor);
}

/// An IBusText variant holding `text`.
pub fn writeIbusText(w: *wire.Writer, text: []const u8) !void {
    try w.variant("(sa{sv}sv)");
    try w.structure();
    try w.string("IBusText");
    const att = try w.beginArray('{');
    try w.endArray(att);
    try w.string(text);
    try w.variant("(sa{sv}av)");
    try w.structure();
    try w.string("IBusAttrList");
    const att2 = try w.beginArray('{');
    try w.endArray(att2);
    const list = try w.beginArray('v');
    try w.endArray(list);
}

test "ime fcitxPreedit: segments joined, the caret in bytes" {
    var out: [256]u8 = undefined;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try fcitxBody(testing.allocator, &body, &.{ "ni", "好\x01" }, 5);
    var p = try fcitxPreedit(testMessage("a(si)i", body.items), &out);
    try testing.expectEqualStrings("ni好", p.text);
    try testing.expectEqual(@as(?usize, 5), p.caret);
    // At the very end; inside a character; negative.
    body.clearRetainingCapacity();
    try fcitxBody(testing.allocator, &body, &.{ "ni", "好" }, 5);
    p = try fcitxPreedit(testMessage("a(si)i", body.items), &out);
    try testing.expectEqual(@as(?usize, 5), p.caret);
    body.clearRetainingCapacity();
    try fcitxBody(testing.allocator, &body, &.{ "ni", "好" }, 3);
    try testing.expectEqual(null, (try fcitxPreedit(testMessage("a(si)i", body.items), &out)).caret);
    body.clearRetainingCapacity();
    try fcitxBody(testing.allocator, &body, &.{"ni"}, -1);
    try testing.expectEqual(null, (try fcitxPreedit(testMessage("a(si)i", body.items), &out)).caret);
    // A control before the caret moves it back.
    body.clearRetainingCapacity();
    try fcitxBody(testing.allocator, &body, &.{"\x01ab"}, 2);
    p = try fcitxPreedit(testMessage("a(si)i", body.items), &out);
    try testing.expectEqualStrings("ab", p.text);
    try testing.expectEqual(@as(?usize, 1), p.caret);
    // Empty: no segments.
    body.clearRetainingCapacity();
    try fcitxBody(testing.allocator, &body, &.{}, 0);
    p = try fcitxPreedit(testMessage("a(si)i", body.items), &out);
    try testing.expectEqualStrings("", p.text);
    // Too many segments; the wrong signature.
    body.clearRetainingCapacity();
    const many: [max_segments + 1][]const u8 = @splat("x");
    try fcitxBody(testing.allocator, &body, &many, 0);
    try testing.expectError(error.Malformed, fcitxPreedit(testMessage("a(si)i", body.items), &out));
    try testing.expectError(error.Malformed, fcitxPreedit(testMessage("a(ss)i", body.items), &out));
    // A small out buffer cuts it on a character.
    body.clearRetainingCapacity();
    try fcitxBody(testing.allocator, &body, &.{"a好"}, 4);
    p = try fcitxPreedit(testMessage("a(si)i", body.items), out[0..3]);
    try testing.expectEqualStrings("a", p.text);
}

test "ime ibusPreedit and ibusCommit: an IBusText, the caret in characters" {
    var out: [256]u8 = undefined;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try writeIbusText(&w, "你好a");
    try w.uint32(2);
    try w.boolean(true);
    var p = try ibusPreedit(testMessage("vub", body.items), &out);
    try testing.expectEqualStrings("你好a", p.text);
    try testing.expectEqual(@as(?usize, 6), p.caret);
    try testing.expect(p.visible);
    // Past the end: the end. Hidden: the text kept, not visible.
    body.items[body.items.len - 8] = 9;
    p = try ibusPreedit(testMessage("vub", body.items), &out);
    try testing.expectEqual(@as(?usize, 7), p.caret);
    body.items[body.items.len - 4] = 0;
    p = try ibusPreedit(testMessage("vub", body.items), &out);
    try testing.expectEqualStrings("你好a", p.text);
    try testing.expect(!p.visible);
    try testing.expectError(error.Malformed, ibusPreedit(testMessage("vu", body.items), &out));

    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try writeIbusText(&w, "日本\x07");
    try testing.expectEqualStrings("日本", try ibusCommit(testMessage("v", body.items), &out));
    try testing.expectError(error.Malformed, ibusCommit(testMessage("s", body.items), &out));
    // Another type in the variant; another name.
    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try w.variant("s");
    try w.string("x");
    try testing.expectError(error.Malformed, ibusCommit(testMessage("v", body.items), &out));
    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try w.variant("(sa{sv}sv)");
    try w.structure();
    try w.string("IBusAttribute");
    const a = try w.beginArray('{');
    try w.endArray(a);
    try w.string("x");
    try w.variant("u");
    try w.uint32(1);
    try testing.expectError(error.Malformed, ibusCommit(testMessage("v", body.items), &out));
}

test "ime parsers: every prefix and byte flip of hostile bodies is an error or text, never a crash" {
    var out: [64]u8 = undefined;
    var fb: std.ArrayList(u8) = .empty;
    defer fb.deinit(testing.allocator);
    try fcitxBody(testing.allocator, &fb, &.{ "ab", "好" }, 2);
    var ib: std.ArrayList(u8) = .empty;
    defer ib.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &ib);
    try writeIbusText(&w, "你好");
    try w.uint32(1);
    try w.boolean(true);
    for ([_]struct { []const u8, []const u8 }{ .{ "a(si)i", fb.items }, .{ "vub", ib.items } }) |c| {
        const sig, const good = c;
        var buf: [512]u8 = undefined;
        for (0..good.len) |n| {
            const m = testMessage(sig, good[0..n]);
            if (sig[0] == 'a') _ = fcitxPreedit(m, &out) catch {} else _ = ibusPreedit(m, &out) catch {};
        }
        for (0..good.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
            @memcpy(buf[0..good.len], good);
            buf[i] ^= x;
            const m = testMessage(sig, buf[0..good.len]);
            if (sig[0] == 'a') {
                if (fcitxPreedit(m, &out)) |p| try testing.expect(std.unicode.utf8ValidateSlice(p.text)) else |_| {}
            } else if (ibusPreedit(m, &out)) |p| try testing.expect(std.unicode.utf8ValidateSlice(p.text)) else |_| {}
        };
    }
}

test "ime forwarded: the key, and its text when it types" {
    var f = forwarded('a', 38, 1, false);
    try testing.expectEqual(keys.Key.a, f.key.sym);
    try testing.expect(f.key.mods.shift and f.key.pressed);
    try testing.expectEqualStrings("a", f.text.?.slice());
    f = forwarded('a', 38, 4, false);
    try testing.expect(f.key.mods.ctrl and f.text == null);
    f = forwarded(0xff0d, 36, 0, false); // Return types no text
    try testing.expectEqual(keys.Key.enter, f.key.sym);
    try testing.expect(f.text == null);
    f = forwarded(0x10000e9, 0, 0, true); // é, released
    try testing.expect(!f.key.pressed and f.text == null);
    f = forwarded(0x10000e9, 0, 0x48, false);
    try testing.expect(f.key.mods.alt and f.key.mods.super);
    f = forwarded(0x10000e9, 0, 0, false);
    try testing.expectEqualStrings("é", f.text.?.slice());
}
