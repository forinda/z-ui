// SPDX-License-Identifier: MIT

//! The Windows clipboard (#72): what the window's `setClipboard`,
//! `setClipboardData`, `readClipboard` and `readClipboardData` do, and
//! the conversions they need, which build everywhere (tested on Linux).
//!
//! zui's formats as Windows' (`kindOf`): text as `CF_UNICODETEXT`
//! (UTF-16, lines ending CR LF, NUL-ended; Windows makes `CF_TEXT` and
//! `CF_OEMTEXT` of it for older apps), HTML as the registered "HTML
//! Format" (CF_HTML: a header of byte offsets, then the document with
//! its fragment marked), PNG as the registered "PNG" (what browsers,
//! Office and the Snipping Tool put); any other MIME type registered
//! under its own name, so zui apps hand each other their own kinds. A
//! PNG asked for that the clipboard holds only as a bitmap (`CF_DIB`: a
//! screenshot from an app that puts nothing else) is made a PNG.
//!
//! A copy is one `EmptyClipboard` and a `SetClipboardData` per format,
//! the data in movable global memory Windows then owns: it outlives the
//! app. What another app put there is untrusted: its size is taken from
//! the memory (`GlobalSize`, at most `max_read`), its text read to its
//! first NUL or its end, its CF_HTML header bounds-checked.
//!
//! The clipboard is one at a time across the desktop: `OpenClipboard`
//! fails while another app has it open, so it's tried `open_tries`
//! times `open_wait_ms` apart (Chromium's `ScopedClipboard`), then the
//! copy or paste fails.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/dataxchg/clipboard
//! https://learn.microsoft.com/en-us/windows/win32/dataxchg/html-clipboard-format
//! https://learn.microsoft.com/en-us/windows/win32/dataxchg/standard-clipboard-formats
// ponytail: copies render every format at once, not on demand
// (delayed rendering, `WM_RENDERFORMAT`); an image is copied as "PNG"
// alone, no `CF_DIB` for apps that read only that (Paint); no
// clipboard history or cloud flags (`ExcludeClipboardContentFromMonitorProcessing`).

const std = @import("std");
const builtin = @import("builtin");
const formats = @import("../formats.zig");
const w32 = @import("api.zig");
const bmp = @import("../../media/bmp.zig");
const png = @import("../../render/png.zig");

const log = std.log.scoped(.win32);

/// A copy or paste that failed: no memory, the clipboard stayed
/// another app's or Windows refused a format (`ClipboardFailed`), or a
/// copy's items aren't valid (`InvalidFormat`).
pub const Error = error{ OutOfMemory, ClipboardFailed, InvalidFormat };

/// The most bytes read of one format another app put on the clipboard
/// (Wayland's and X11's bound).
pub const max_read = 64 << 20;
/// How many times `OpenClipboard` is tried while another app has it.
pub const open_tries = 5;
/// The wait between tries, in ms.
pub const open_wait_ms = 5;

/// A zui format as the Windows clipboard holds it.
pub const Kind = union(enum) {
    /// `CF_UNICODETEXT`.
    unicode_text,
    /// The registered "HTML Format".
    html,
    /// The registered "PNG".
    png,
    /// Registered under the MIME type itself.
    named: []const u8,
};

/// The Windows format a MIME type is put on the clipboard as.
pub fn kindOf(mime: []const u8) Kind {
    if (formats.isText(mime)) return .unicode_text;
    if (std.ascii.eqlIgnoreCase(mime, formats.html)) return .html;
    if (std.ascii.eqlIgnoreCase(mime, formats.png)) return .png;
    return .{ .named = mime };
}

/// UTF-8 text as the NUL-ended UTF-16 `CF_UNICODETEXT` holds: a line
/// feed CR LF (one already after a CR kept), bytes that aren't UTF-8
/// U+FFFD.
pub fn textToWide(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![:0]u16 {
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, text.len + text.len / 8 + 1);
    var i: usize = 0;
    var prev: u21 = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        var cp: u21 = 0xfffd;
        var step: usize = 1;
        if (n > 0 and i + n <= text.len) if (std.unicode.utf8Decode(text[i..][0..n])) |c| {
            cp = c;
            step = n;
        } else |_| {};
        i += step;
        if (cp == '\n' and prev != '\r') try out.append(gpa, '\r');
        if (cp < 0x10000) {
            try out.append(gpa, @intCast(cp));
        } else {
            const v = cp - 0x10000;
            try out.appendSlice(gpa, &.{ @intCast(0xd800 + (v >> 10)), @intCast(0xdc00 + (v & 0x3ff)) });
        }
        prev = cp;
    }
    return out.toOwnedSliceSentinel(gpa, 0);
}

/// `CF_UNICODETEXT`'s units as UTF-8, to its first NUL or its end: CR
/// LF a line feed, a lone surrogate U+FFFD.
pub fn wideToText(gpa: std.mem.Allocator, units: []const u16) error{OutOfMemory}![]u8 {
    const end = std.mem.indexOfScalar(u16, units, 0) orelse units.len;
    const u = units[0..end];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, u.len);
    var i: usize = 0;
    while (i < u.len) : (i += 1) {
        var cp: u21 = u[i];
        if (cp == '\r' and i + 1 < u.len and u[i + 1] == '\n') continue; // its line feed follows
        if (cp >= 0xd800 and cp < 0xdc00 and i + 1 < u.len and u[i + 1] >= 0xdc00 and u[i + 1] < 0xe000) {
            cp = 0x10000 + ((cp - 0xd800) << 10) + (u[i + 1] - 0xdc00);
            i += 1;
        } else if (cp >= 0xd800 and cp < 0xe000) cp = 0xfffd;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable; // no surrogates left
        try out.appendSlice(gpa, buf[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

const html_head = "Version:0.9\r\nStartHTML:{d:0>10}\r\nEndHTML:{d:0>10}\r\nStartFragment:{d:0>10}\r\nEndFragment:{d:0>10}\r\n";
const html_head_len = "Version:0.9\r\nStartHTML:\r\nEndHTML:\r\nStartFragment:\r\nEndFragment:\r\n".len + 40;
const html_open = "<html><body>\r\n<!--StartFragment-->";
const html_close = "<!--EndFragment-->\r\n</body></html>";

/// An HTML fragment as CF_HTML: the header (`Version:0.9`, then
/// `StartHTML`, `EndHTML`, `StartFragment`, `EndFragment` as ten-digit
/// byte offsets), then `<html><body>`, the fragment between its
/// markers, `</body></html>`.
pub fn wrapHtml(gpa: std.mem.Allocator, fragment: []const u8) error{OutOfMemory}![]u8 {
    const start_frag = html_head_len + html_open.len;
    const end_frag = start_frag + fragment.len;
    const end = end_frag + html_close.len;
    const out = try gpa.alloc(u8, end);
    const head = std.fmt.bufPrint(out, html_head, .{ html_head_len, end, start_frag, end_frag }) catch unreachable; // sized for it
    std.debug.assert(head.len == html_head_len);
    @memcpy(out[html_head_len..start_frag], html_open);
    @memcpy(out[start_frag..end_frag], fragment);
    @memcpy(out[end_frag..], html_close);
    return out;
}

/// The fragment of a CF_HTML document another app put, untrusted:
/// `StartFragment` to `EndFragment`, else `StartHTML` to `EndHTML`,
/// each offset digits within the data, start not past end; null when
/// neither pair is there and sound.
pub fn htmlFragment(data: []const u8) ?[]const u8 {
    var start_html: ?usize = null;
    var end_html: ?usize = null;
    var start_frag: ?usize = null;
    var end_frag: ?usize = null;
    // The header: `Name:value` lines before the document; read within
    // its first KiB.
    var lines = std.mem.splitScalar(u8, data[0..@min(data.len, 1024)], '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse break;
        const name = line[0..colon];
        if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) break;
        const value = line[colon + 1 ..];
        const slot: *?usize = if (std.mem.eql(u8, name, "StartHTML")) &start_html else if (std.mem.eql(u8, name, "EndHTML")) &end_html else if (std.mem.eql(u8, name, "StartFragment")) &start_frag else if (std.mem.eql(u8, name, "EndFragment")) &end_frag else continue;
        slot.* = offsetOf(value);
    }
    if (rangeIn(data, start_frag, end_frag)) |r| return r;
    return rangeIn(data, start_html, end_html);
}

/// A CF_HTML offset: 1 to 10 digits; -1 (none) or anything else null.
fn offsetOf(v: []const u8) ?usize {
    if (v.len == 0 or v.len > 10) return null;
    for (v) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(usize, v, 10) catch null;
}

fn rangeIn(data: []const u8, start: ?usize, end: ?usize) ?[]const u8 {
    const s = start orelse return null;
    const e = end orelse return null;
    if (s > e or e > data.len) return null;
    return data[s..e];
}

/// A format as it goes to Windows: its id and bytes (`owned`: made by `render`, freed with `freeRendered`).
pub const Rendered = struct { id: u32, bytes: []const u8, owned: bool };

/// `items` as Windows' formats, into `out` (room for `formats.max_items`): text once under its names, HTML
/// wrapped, PNG as it is, an app's own kind with its length (`packNamed`). The clipboard's and drags' (#1057).
pub fn render(gpa: std.mem.Allocator, items: []const formats.Item, out: []Rendered) error{OutOfMemory}!usize {
    var n: usize = 0;
    errdefer freeRendered(gpa, out[0..n]);
    for (items) |it| {
        const id = formatId(kindOf(it.mime)) orelse continue;
        for (out[0..n]) |r| {
            if (r.id == id) break; // text under its other names: once
        } else {
            if (n == out.len) break;
            out[n] = switch (kindOf(it.mime)) {
                .unicode_text => blk: {
                    const wide = try textToWide(gpa, it.data);
                    defer gpa.free(wide);
                    break :blk .{ .id = id, .bytes = try gpa.dupe(u8, std.mem.sliceAsBytes(wide.ptr[0 .. wide.len + 1])), .owned = true };
                },
                .html => .{ .id = id, .bytes = try wrapHtml(gpa, it.data), .owned = true },
                .png => .{ .id = id, .bytes = it.data, .owned = false },
                .named => .{ .id = id, .bytes = try packNamed(gpa, it.data), .owned = true },
            };
            n += 1;
        }
    }
    return n;
}

/// Frees what `render` made.
pub fn freeRendered(gpa: std.mem.Allocator, rs: []const Rendered) void {
    for (rs) |r| if (r.owned) gpa.free(r.bytes);
}

/// Puts `items` on the clipboard, every one at once, for the window
/// `owner` (Windows only). Items that aren't valid fail before the
/// clipboard is touched (`checkItems`); a format Windows refuses, or the
/// clipboard held by another app, fails the copy (a cut keeps its text).
pub fn set(gpa: std.mem.Allocator, owner: w32.HWND, items: []const formats.Item) Error!void {
    try checkItems(items);
    // Everything made before the clipboard is opened: it's held for as
    // short a time as can be.
    var out: [formats.max_items]Rendered = undefined;
    const n = try render(gpa, items, &out);
    defer freeRendered(gpa, out[0..n]);
    if (!open(owner)) return error.ClipboardFailed;
    defer _ = w32.CloseClipboard();
    if (w32.EmptyClipboard() == 0) return error.ClipboardFailed;
    var refused = false;
    for (out[0..n]) |r| {
        // Zeroed: the block may be bigger than asked, and other apps
        // read all of it (review of #72).
        const mem = w32.GlobalAlloc(w32.GMEM_MOVEABLE | w32.GMEM_ZEROINIT, @max(r.bytes.len, 1)) orelse return error.OutOfMemory;
        const p: [*]u8 = @ptrCast(w32.GlobalLock(mem) orelse {
            _ = w32.GlobalFree(mem);
            return error.OutOfMemory;
        });
        @memcpy(p[0..r.bytes.len], r.bytes);
        _ = w32.GlobalUnlock(mem);
        if (w32.SetClipboardData(r.id, mem) == null) {
            _ = w32.GlobalFree(mem); // still ours: Windows didn't take it
            log.info("the clipboard refused a format ({d})", .{r.id});
            refused = true;
        }
    }
    if (refused) return error.ClipboardFailed;
}

/// The first of `wanted` (best first) the clipboard holds, in a new
/// allocation; null when it holds none of them (Windows only). A PNG
/// wanted and held only as a `CF_DIB` is made one.
pub fn read(gpa: std.mem.Allocator, owner: w32.HWND, wanted: []const []const u8) Error!?formats.Data {
    if (!open(owner)) return error.ClipboardFailed;
    defer _ = w32.CloseClipboard();
    for (wanted) |mime| {
        if (!formats.valid(mime)) continue;
        const kind = kindOf(mime);
        const id = formatId(kind) orelse continue;
        if (w32.IsClipboardFormatAvailable(id) != 0) {
            const bytes = try take(gpa, id) orelse continue;
            defer gpa.free(bytes);
            switch (kind) {
                .unicode_text => {
                    const units = try gpa.alloc(u16, bytes.len / 2);
                    defer gpa.free(units);
                    @memcpy(std.mem.sliceAsBytes(units), bytes[0 .. units.len * 2]);
                    return .{ .mime = mime, .data = try wideToText(gpa, units) };
                },
                // The name as the caller wrote it (review of #72).
                .html => if (htmlFragment(bytes)) |f| return .{ .mime = mime, .data = try gpa.dupe(u8, f) },
                .png => return .{ .mime = mime, .data = try gpa.dupe(u8, bytes) },
                .named => if (unpackNamed(bytes)) |d| return .{ .mime = mime, .data = try gpa.dupe(u8, d) },
            }
        } else if (kind == .png and w32.IsClipboardFormatAvailable(w32.CF_DIB) != 0) {
            const dib = try take(gpa, w32.CF_DIB) orelse continue;
            defer gpa.free(dib);
            if (try pngOfDib(gpa, dib)) |p| return .{ .mime = mime, .data = p };
        }
    }
    return null;
}

/// A `CF_DIB`'s bitmap as a PNG; null when it isn't one zui reads.
pub fn pngOfDib(gpa: std.mem.Allocator, dib: []const u8) error{OutOfMemory}!?[]u8 {
    const img = bmp.decodeDib(gpa, dib, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer img.deinit(gpa);
    return png.encode(gpa, img.bitmap()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// A format's bytes, copied: at most `max_read` (more: none, logged).
fn take(gpa: std.mem.Allocator, id: u32) error{OutOfMemory}!?[]u8 {
    const mem = w32.GetClipboardData(id) orelse return null;
    const size = w32.GlobalSize(mem);
    if (size > max_read) {
        log.info("a clipboard format past {d} bytes ({d}) left out", .{ max_read, size });
        return null;
    }
    const p: [*]const u8 = @ptrCast(w32.GlobalLock(mem) orelse return null);
    defer _ = w32.GlobalUnlock(mem);
    return try gpa.dupe(u8, p[0..size]);
}

fn open(owner: w32.HWND) bool {
    for (0..open_tries) |i| {
        if (w32.OpenClipboard(owner) != 0) return true;
        if (i + 1 < open_tries) w32.Sleep(open_wait_ms);
    }
    log.info("the clipboard is held by another app", .{});
    return false;
}

/// A kind's clipboard format: registered ones by name (null when
/// Windows refuses, or a name past `formats.max_mime_len`).
/// The Windows format id of a kind (registered by name once; the same id every time).
pub fn formatId(kind: Kind) ?u32 {
    const name: []const u8 = switch (kind) {
        .unicode_text => return w32.CF_UNICODETEXT,
        .html => "HTML Format",
        .png => "PNG",
        .named => |m| m,
    };
    if (name.len > formats.max_mime_len) return null;
    var wide: [formats.max_mime_len + 1:0]u16 = undefined;
    for (name, 0..) |c, i| wide[i] = c; // MIME types are ASCII (`formats.valid`)
    wide[name.len] = 0;
    const id = w32.RegisterClipboardFormatW(wide[0..name.len :0]);
    return if (id == 0) null else id;
}

/// A copy's items as `set` takes them (#72 review): at most
/// `formats.max_items`, each a valid MIME type; else `InvalidFormat`,
/// before anything is cleared.
pub fn checkItems(items: []const formats.Item) error{InvalidFormat}!void {
    if (items.len > formats.max_items) return error.InvalidFormat;
    for (items) |it| if (!formats.valid(it.mime)) return error.InvalidFormat;
}

/// An app's own kind as it goes on the clipboard (#72 review): its
/// length first (8 bytes, little-endian), as Windows' memory may be
/// bigger than what was put in it.
pub fn packNamed(gpa: std.mem.Allocator, data: []const u8) error{OutOfMemory}![]u8 {
    const out = try gpa.alloc(u8, 8 + data.len);
    std.mem.writeInt(u64, out[0..8], data.len, .little);
    @memcpy(out[8..], data);
    return out;
}

/// An app's own kind as read back: the bytes its length says, null when
/// the length is past what's there (another app's, untrusted).
pub fn unpackNamed(bytes: []const u8) ?[]const u8 {
    if (bytes.len < 8) return null;
    const n = std.mem.readInt(u64, bytes[0..8], .little);
    if (n > bytes.len - 8) return null;
    return bytes[8..][0..@intCast(n)];
}

const testing = std.testing;

test "#72: MIME types as Windows' clipboard formats" {
    try testing.expectEqual(Kind.unicode_text, kindOf(formats.text));
    try testing.expectEqual(Kind.unicode_text, kindOf("text/plain"));
    try testing.expectEqual(Kind.unicode_text, kindOf("UTF8_STRING"));
    try testing.expectEqual(Kind.html, kindOf("Text/HTML"));
    try testing.expectEqual(Kind.png, kindOf(formats.png));
    try testing.expectEqualStrings("application/x-zui-panel", kindOf("application/x-zui-panel").named);
}

test "#72: text to the clipboard's UTF-16: line feeds CR LF, bad bytes U+FFFD" {
    const w = try textToWide(testing.allocator, "a\nb\r\nc\xffé😀");
    defer testing.allocator.free(w);
    try testing.expectEqualSlices(u16, &.{ 'a', '\r', '\n', 'b', '\r', '\n', 'c', 0xfffd, 0xe9, 0xd83d, 0xde00 }, w);
    try testing.expectEqual(@as(u16, 0), w[w.len]);
}

test "#72: the clipboard's UTF-16 as text: to its first NUL, CR LF a line feed, a lone surrogate U+FFFD" {
    const t = try wideToText(testing.allocator, &.{ 'a', '\r', '\n', 'b', '\r', 'c', 0xd800, 'd', 0xd83d, 0xde00, 0, 'x' });
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("a\nb\rc\u{fffd}d😀", t);
    // No NUL at all (another app's memory): up to its end; a trailing
    // high surrogate U+FFFD.
    const u = try wideToText(testing.allocator, &.{ 'o', 'k', 0xdbff });
    defer testing.allocator.free(u);
    try testing.expectEqualStrings("ok\u{fffd}", u);
}

test "#72: HTML round-trips through CF_HTML, its offsets where they say" {
    const doc = try wrapHtml(testing.allocator, "<b>hi</b>");
    defer testing.allocator.free(doc);
    try testing.expect(std.mem.startsWith(u8, doc, "Version:0.9\r\nStartHTML:"));
    try testing.expectEqualStrings("<b>hi</b>", htmlFragment(doc).?);
    const at = std.mem.indexOf(u8, doc, "StartHTML:").? + "StartHTML:".len;
    const start = try std.fmt.parseInt(usize, doc[at..][0..10], 10);
    try testing.expect(std.mem.startsWith(u8, doc[start..], "<html><body>"));
    const end_at = std.mem.indexOf(u8, doc, "EndHTML:").? + "EndHTML:".len;
    try testing.expectEqual(doc.len, try std.fmt.parseInt(usize, doc[end_at..][0..10], 10));
}

test "#72: another app's CF_HTML, untrusted: bad offsets are no fragment, only HTML offsets the document" {
    const ok = "Version:0.9\r\nStartHTML:-1\r\nEndHTML:-1\r\nStartFragment:76\r\nEndFragment:78\r\n<x>hi</x>";
    try testing.expectEqualStrings("hi", htmlFragment(ok).?);
    const whole = "Version:1.0\r\nStartHTML:39\r\nEndHTML:47\r\n<p>x</p>";
    try testing.expectEqualStrings("<p>x</p>", htmlFragment(whole).?);
    for ([_][]const u8{
        "",
        "Version:0.9\r\n<p>no offsets</p>",
        "Version:0.9\r\nStartFragment:30\r\nEndFragment:9999\r\nshort",
        "Version:0.9\r\nStartFragment:50\r\nEndFragment:40\r\n0123456789012345678901234567890",
        "Version:0.9\r\nStartFragment:4x\r\nEndFragment:45\r\n0123456789",
        "Version:0.9\r\nStartFragment:99999999999999999999999\r\nEndFragment:1\r\n",
    }) |bad| try testing.expectEqual(@as(?[]const u8, null), htmlFragment(bad));
    // Every prefix and byte change of a good one: no panic.
    var buf: [ok.len]u8 = undefined;
    for (0..ok.len + 1) |n| _ = htmlFragment(ok[0..n]);
    for (0..ok.len) |i| {
        @memcpy(&buf, ok);
        buf[i] ^= 0x5a;
        if (htmlFragment(&buf)) |f| try testing.expect(f.len <= buf.len);
    }
}

test "#72 review: a copy with an invalid type or too many items is refused before the clipboard is touched" {
    try checkItems(&.{ .{ .mime = formats.text, .data = "a" }, .{ .mime = "application/x-own", .data = "" } });
    try testing.expectError(error.InvalidFormat, checkItems(&.{.{ .mime = "", .data = "a" }}));
    try testing.expectError(error.InvalidFormat, checkItems(&.{ .{ .mime = formats.text, .data = "a" }, .{ .mime = "bad type\n", .data = "" } }));
    const many: [formats.max_items + 1]formats.Item = @splat(.{ .mime = formats.text, .data = "a" });
    try testing.expectError(error.InvalidFormat, checkItems(&many));
}

test "#72 review: an app's own kind keeps its length, an empty one too; a length past the bytes is none" {
    for ([_][]const u8{ "", "\x00\x01raw\x00" }) |data| {
        const packed_ = try packNamed(testing.allocator, data);
        defer testing.allocator.free(packed_);
        // As Windows may hand it back: bigger than put.
        var padded: [64]u8 = @splat(0xaa);
        @memcpy(padded[0..packed_.len], packed_);
        try testing.expectEqualSlices(u8, data, unpackNamed(padded[0 .. packed_.len + 7]).?);
    }
    try testing.expectEqual(@as(?[]const u8, null), unpackNamed("\x09\x00\x00\x00\x00\x00\x00\x00abc"));
    try testing.expectEqual(@as(?[]const u8, null), unpackNamed("\x01\x00"));
    try testing.expectEqual(@as(?[]const u8, null), unpackNamed("\xff\xff\xff\xff\xff\xff\xff\xff"));
}
