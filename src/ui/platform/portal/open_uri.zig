// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Opening a link or a file in the app the user picked for it, through
//! the OpenURI portal: which links zui passes on (`check`), and what the
//! app hears back (`Opened`). The calls themselves are in
//! `portal/Desktop.zig`; this part builds and is tested everywhere.
//!
//! The rule: a link opens only when its scheme is `http`, `https`,
//! `mailto` or `file`. Whatever handles a scheme is whatever app
//! registered for it, and some run code from the link itself
//! (`javascript:`, `data:`, an IDE's or a game launcher's own scheme,
//! Windows' `ms-msdt:`); a link in a document or a chat message is
//! someone else's text, so it gets the schemes that only show a page,
//! write a mail or open a file. A link with a control character or a
//! space in it is refused too (a URI has none: RFC 3986 escapes them).
//!
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.OpenURI.html;
//! https://www.rfc-editor.org/rfc/rfc3986#section-3.1 (schemes).

const std = @import("std");

/// How an open went, as the portal's `Response` says: the app opened
/// it, the user closed the app chooser, or it failed (no app for it, no
/// portal, the bus went away).
pub const Result = enum { opened, cancelled, failed };

/// One answer to `Frame.openUri`, `openFile` or `openDirectory`
/// (`Frame.opened`): the id the call returned and how it went.
pub const Opened = struct { id: u32, result: Result };

/// What a link is, once `check` lets it through.
pub const Kind = enum {
    /// Goes to the portal as a URI (`OpenURI`).
    uri,
    /// A `file:` URI: opened as the file it names (`OpenFile`).
    file,
};

/// What opening a link or a file fails with before anything is sent:
/// a link `check` refuses, a file that can't be opened here, or no
/// portal to ask (no session bus, `Ui.connectDesktop` not called, or not
/// Linux).
pub const Error = error{ OutOfMemory, UnsafeUri, CantOpenFile, NoPortal };

/// The schemes a link may have (compared ignoring case).
pub const allowed_schemes = [_][]const u8{ "http", "https", "mailto", "file" };

/// Whether `uri` may be opened, and how; `UnsafeUri` for any scheme
/// outside `allowed_schemes`, none at all, a control character or a
/// space anywhere, or bytes that aren't UTF-8.
// ponytail: a fixed list of schemes; an app that opens its own (a
// `myapp:` deep link it trusts) needs a way to add to it.
pub fn check(uri: []const u8) error{UnsafeUri}!Kind {
    if (!cleanText(uri)) return error.UnsafeUri;

    const colon = std.mem.indexOfScalar(u8, uri, ':') orelse return error.UnsafeUri;
    if (colon + 1 == uri.len) return error.UnsafeUri; // nothing after the scheme
    const scheme = uri[0..colon];
    for (allowed_schemes) |s| if (std.ascii.eqlIgnoreCase(scheme, s)) {
        return if (std.ascii.eqlIgnoreCase(s, "file")) .file else .uri;
    };
    return error.UnsafeUri;
}

/// Whether `uri` has no control character or space and is UTF-8: what
/// any URI zui passes on must be (an IRI may have UTF-8; nothing else).
pub fn cleanText(uri: []const u8) bool {
    for (uri) |c| if (c <= ' ' or c == 0x7f) return false;
    return std.unicode.utf8ValidateSlice(uri);
}

/// A `file:` URI's path, percent-decoded into `buf`; null if it isn't
/// a local file, has a bad escape or a NUL, or doesn't fit. Local is
/// `file:///path`, `file://localhost/path` or, with no authority at all,
/// `file:/path` (RFC 8089).
pub fn filePath(uri: []const u8, buf: []u8) ?[]const u8 {
    const prefix = "file:";
    if (!std.ascii.startsWithIgnoreCase(uri, prefix)) return null;
    var path = uri[prefix.len..];
    if (std.mem.startsWith(u8, path, "//")) {
        const rest = path[2..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        const host = rest[0..slash];
        if (host.len != 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) return null;
        path = rest[slash..];
    } else if (path.len == 0 or path[0] != '/') return null;
    // The path ends at a fragment or a query (an escaped `%23` is a `#`
    // in the name).
    const enc = path[0 .. std.mem.indexOfAny(u8, path, "#?") orelse path.len];
    var n: usize = 0;
    var i: usize = 0;
    while (i < enc.len) : (n += 1) {
        if (n >= buf.len) return null;
        var c = enc[i];
        if (c == '%') {
            if (enc.len - i < 3 or !std.ascii.isHex(enc[i + 1]) or !std.ascii.isHex(enc[i + 2])) return null;
            c = std.fmt.parseInt(u8, enc[i + 1 .. i + 3], 16) catch return null;
            i += 3;
        } else i += 1;
        if (c == 0) return null;
        buf[n] = c;
    }
    return buf[0..n];
}

const testing = std.testing;

test "web, mail and file links pass; file links open as files" {
    try testing.expectEqual(.uri, try check("https://example.org/a?b=c#d"));
    try testing.expectEqual(.uri, try check("HTTP://example.org"));
    try testing.expectEqual(.uri, try check("mailto:someone@example.org"));
    try testing.expectEqual(.file, try check("file:///home/me/a%20b.txt"));
    try testing.expectEqual(.file, try check("File:///tmp"));
}

test "other schemes, no scheme, and control characters are refused" {
    for ([_][]const u8{
        "javascript:alert(1)",
        "data:text/html,<script>",
        "vscode://open?x",
        "ms-msdt:/id",
        "httpx://example.org",
        "http",
        "https//example.org",
        ":https",
        "",
        "/home/me/a.txt",
        "https://example.org/a b",
        "https://example.org/\nfile:///etc",
        "https://example.org/\x00",
        "https://example.org/\x7f",
        "http:",
        "https://example.org/\xff",
    }) |u| try testing.expectError(error.UnsafeUri, check(u));
}

test "file URIs: with an empty or local host, or none at all (file:/path); others aren't local" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/tmp/a b", filePath("file:///tmp/a%20b", &buf).?);
    try testing.expectEqualStrings("/tmp/x", filePath("file://localhost/tmp/x", &buf).?);
    try testing.expectEqualStrings("/tmp/report", filePath("file:/tmp/report", &buf).?);
    try testing.expectEqualStrings("/tmp/r#1", filePath("FILE:/tmp/r%231#frag", &buf).?);
    for ([_][]const u8{ "file://elsewhere/x", "file:tmp/x", "file:", "file:/a%00", "file:/a%2", "https:/tmp/x" }) |u|
        try testing.expectEqual(null, filePath(u, &buf));
    const long: [64]u8 = @splat('a');
    try testing.expectEqual(null, filePath("file:/" ++ long, &buf));
}
