// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Clipboard formats: one thing copied in several MIME types (RFC 6838
//! names, https://www.rfc-editor.org/rfc/rfc6838), so each app pasting it
//! takes the richest it understands: HTML and plain text from a web page,
//! a PNG and its file name from an image editor. Every backend's
//! clipboard keeps a copy as `Items` and answers pastes by the type asked
//! for; a paste names the types it takes, best first, and gets the first
//! one there is.
//!
//! Plain text goes by three names on Linux desktops
//! (`text/plain;charset=utf-8`, X11's `UTF8_STRING`, `text/plain`;
//! https://www.freedesktop.org/wiki/Specifications/ClipboardsWiki/):
//! any one of them stands for all three, both when copying and when
//! asking. MIME types are compared without regard to case (RFC 2045 §5.1).
//!
//! Types come from apps we don't control (another client's offer), so
//! `valid` keeps out control characters and anything over `max_mime_len`.

const std = @import("std");

/// Plain text in UTF-8, the name zui copies text under.
pub const text = "text/plain;charset=utf-8";
/// HTML (a fragment or a document, as the copying app wrote it).
pub const html = "text/html";
/// A PNG file.
pub const png = "image/png";
/// A JPEG file.
pub const jpeg = "image/jpeg";

/// The names of plain text, most wanted first.
pub const text_types = [_][]const u8{ text, "UTF8_STRING", "text/plain" };

/// The longest MIME type taken, in bytes.
pub const max_mime_len = 255;
/// The most formats one copy holds.
pub const max_items = 16;

/// One format of a copy: its MIME type and its bytes.
pub const Item = struct { mime: []const u8, data: []const u8 };

/// A paste: the type it came as (one of the caller's `wanted`, borrowed)
/// and its bytes (caller owns them).
pub const Data = struct { mime: []const u8, data: []u8 };

/// Why a copy's formats were refused.
pub const Error = error{
    /// A MIME type `valid` refuses, or more than `max_items`.
    InvalidFormat,
} || std.mem.Allocator.Error;

/// Whether `mime` is a type we take: 1 to `max_mime_len` bytes of
/// printable ASCII (spaces allowed, as in `text/plain; charset=utf-8`).
pub fn valid(mime: []const u8) bool {
    if (mime.len == 0 or mime.len > max_mime_len) return false;
    for (mime) |b| if (b < 0x20 or b > 0x7e) return false;
    return true;
}

/// Whether `mime` is one of plain text's names.
pub fn isText(mime: []const u8) bool {
    for (text_types) |t| if (std.ascii.eqlIgnoreCase(mime, t)) return true;
    return false;
}

/// Whether a paste asking for `wanted` takes `offered`: the same type
/// (case aside), or both plain text.
pub fn matches(wanted: []const u8, offered: []const u8) bool {
    return std.ascii.eqlIgnoreCase(wanted, offered) or (isText(wanted) and isText(offered));
}

/// A copy's formats, owned. Caller frees with `deinit`.
pub const Items = struct {
    list: []Owned,
    bytes: []u8,

    const Owned = struct { mime: []const u8, data: []const u8 };

    /// Copies `items`, refusing invalid types and more than `max_items`.
    /// Nothing at all is refused too: a copy has something.
    pub fn init(gpa: std.mem.Allocator, items: []const Item) Error!Items {
        if (items.len == 0 or items.len > max_items) return error.InvalidFormat;
        var total: usize = 0;
        for (items) |i| {
            if (!valid(i.mime)) return error.InvalidFormat;
            total += i.mime.len + i.data.len;
        }
        // One block for every type and every byte: two allocations.
        const bytes = try gpa.alloc(u8, total);
        errdefer gpa.free(bytes);
        const list = try gpa.alloc(Owned, items.len);
        var at: usize = 0;
        for (items, list) |i, *o| {
            @memcpy(bytes[at..][0..i.mime.len], i.mime);
            o.mime = bytes[at..][0..i.mime.len];
            at += i.mime.len;
            @memcpy(bytes[at..][0..i.data.len], i.data);
            o.data = bytes[at..][0..i.data.len];
            at += i.data.len;
        }
        return .{ .list = list, .bytes = bytes };
    }

    /// Frees the copy.
    pub fn deinit(it: Items, gpa: std.mem.Allocator) void {
        gpa.free(it.list);
        gpa.free(it.bytes);
    }

    /// The bytes of the format a paste asking for `wanted` takes
    /// (`matches`); null when there is none.
    pub fn find(it: Items, wanted: []const u8) ?[]const u8 {
        for (it.list) |o| if (matches(wanted, o.mime)) return o.data;
        return null;
    }

    /// The first of `wanted` (best first) the copy has, and its bytes
    /// (borrowed); null when it has none of them.
    pub fn pick(it: Items, wanted: []const []const u8) ?Item {
        for (wanted) |w| if (it.find(w)) |d| return .{ .mime = w, .data = d };
        return null;
    }

    /// Every type the copy goes by: each item's, and for plain text
    /// all three of its names (once, even if copied under two).
    pub fn types(it: *const Items) Types {
        return .{ .items = it };
    }

    /// An iterator over `types`.
    pub const Types = struct {
        items: *const Items,
        item: usize = 0,
        /// Which of text's names comes next, while giving them.
        name: usize = 0,

        /// The next type; null after the last.
        pub fn next(t: *Types) ?[]const u8 {
            while (t.item < t.items.list.len) {
                const mime = t.items.list[t.item].mime;
                if (!isText(mime)) {
                    t.item += 1;
                    return mime;
                }
                const first = for (t.items.list[0..t.item]) |o| {
                    if (isText(o.mime)) break false;
                } else true;
                if (first and t.name < text_types.len) {
                    t.name += 1;
                    return text_types[t.name - 1];
                }
                t.item += 1;
            }
            return null;
        }
    };
};

const testing = std.testing;

test "a MIME type is printable ASCII of a sane length; control characters and empties are not" {
    try testing.expect(valid("text/html"));
    try testing.expect(valid("text/plain; charset=utf-8"));
    try testing.expect(!valid(""));
    try testing.expect(!valid("text/plain\n"));
    try testing.expect(!valid("text/\x00html"));
    try testing.expect(!valid("image/\xffpng"));
    const longest: [max_mime_len]u8 = @splat('x');
    try testing.expect(valid(&longest));
    const too_long: [max_mime_len + 1]u8 = @splat('x');
    try testing.expect(!valid(&too_long));
}

test "plain text's three names stand for each other; other types match only themselves, case aside" {
    for (text_types) |a| for (text_types) |b| try testing.expect(matches(a, b));
    try testing.expect(matches("TEXT/HTML", html));
    try testing.expect(!matches(html, text));
    try testing.expect(!matches(text, html));
    try testing.expect(!matches(png, jpeg));
}

test "a copy keeps its formats and answers the best one a paste asks for" {
    var it = try Items.init(testing.allocator, &.{
        .{ .mime = html, .data = "<b>hi</b>" },
        .{ .mime = text, .data = "hi" },
    });
    defer it.deinit(testing.allocator);
    try testing.expectEqualStrings("<b>hi</b>", it.find("text/HTML").?);
    try testing.expectEqualStrings("hi", it.find("UTF8_STRING").?);
    try testing.expectEqual(null, it.find(png));
    const got = it.pick(&.{ png, html, text }).?;
    try testing.expectEqualStrings(html, got.mime);
    try testing.expectEqualStrings("<b>hi</b>", got.data);
    try testing.expectEqualStrings("hi", it.pick(&.{ png, "text/plain" }).?.data);
    try testing.expectEqual(null, it.pick(&.{ png, jpeg }));
}

test "a copy goes by its types, and plain text by all three names" {
    var it = try Items.init(testing.allocator, &.{
        .{ .mime = png, .data = "\x89PNG" },
        .{ .mime = "text/plain", .data = "a.png" },
        .{ .mime = "UTF8_STRING", .data = "a.png" },
    });
    defer it.deinit(testing.allocator);
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(testing.allocator);
    var types = it.types();
    while (types.next()) |mime| {
        try seen.appendSlice(testing.allocator, mime);
        try seen.append(testing.allocator, ' ');
    }
    try testing.expectEqualStrings("image/png text/plain;charset=utf-8 UTF8_STRING text/plain ", seen.items);
}

test "a copy with a bad type, too many formats, or nothing fails cleanly; out of memory leaks nothing" {
    try testing.expectError(error.InvalidFormat, Items.init(testing.allocator, &.{.{ .mime = "bad\ntype", .data = "" }}));
    const many: [max_items + 1]Item = @splat(.{ .mime = html, .data = "x" });
    try testing.expectError(error.InvalidFormat, Items.init(testing.allocator, &many));
    try testing.expectError(error.InvalidFormat, Items.init(testing.allocator, &.{}));
    const Try = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const it = try Items.init(gpa, &.{ .{ .mime = html, .data = "<p>a</p>" }, .{ .mime = text, .data = "a" } });
            it.deinit(gpa);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Try.run, .{});
}
