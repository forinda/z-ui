// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Open, save and folder dialogs through the FileChooser portal: the
//! desktop's own dialog (GTK's, KDE's), which also works in a sandbox.
//! This part builds and is tested everywhere: what the app asks for
//! (`Mode`, `Options`, `write`: the call's body) and what it hears back
//! (`readPaths`: the `uris` of the Request's `Response`, `Chosen`). The
//! calls themselves are in `portal/Desktop.zig` (`chooseFile`), as the
//! OpenURI portal's are.
//!
//! The answer is untrusted: anything with the portal's name could send
//! it. Only `uris` of type `as` is read, at most `max_paths` of them (one
//! unless the app asked for several), and only `file:` URIs on this host
//! are taken, decoded to absolute paths (`open_uri.filePath`); a sandboxed
//! app gets document portal paths (`/run/user/<uid>/doc/...`), which are
//! local paths too. Anything else is left out, and an answer with nothing
//! left is a failure.
//!
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.FileChooser.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Request.html;
//! https://www.rfc-editor.org/rfc/rfc8089 (file URIs).

const std = @import("std");
const wire = @import("../dbus/wire.zig");
const open_uri = @import("open_uri.zig");
const log = std.log.scoped(.portal);

/// What the dialog chooses.
pub const Mode = enum {
    /// Existing files (`OpenFile`).
    open,
    /// Where to write a file (`SaveFile`): one path, which may not exist yet.
    save,
    /// Existing folders (`OpenFile` with `directory`, portal version 3).
    folder,
};

/// A filter the user may pick in the dialog: a name ("Images") and the
/// files it shows, by glob ("*.png", case-sensitive) or MIME type
/// ("image/png"). Borrowed.
pub const Filter = struct {
    name: []const u8,
    globs: []const []const u8 = &.{},
    mimes: []const []const u8 = &.{},
};

/// What the dialog shows. Every string is borrowed and must be UTF-8
/// without NULs (else `InvalidOptions`); empty ones are left to the
/// desktop.
pub const Options = struct {
    /// The dialog's title.
    title: []const u8 = "",
    /// The label of its accept button ("_Open", "_Export").
    accept_label: []const u8 = "",
    /// Several files or folders may be chosen (not `save`).
    multiple: bool = false,
    /// The filters, the first picked at the start.
    filters: []const Filter = &.{},
    /// The folder the dialog starts in: an absolute path.
    current_folder: []const u8 = "",
    /// For `save`: the name suggested ("Untitled.txt").
    current_name: []const u8 = "",
};

/// How a dialog went: something was chosen, the user cancelled, or it
/// failed (no portal, the bus went away, an answer we can't take).
pub const Result = enum { chosen, cancelled, failed };

/// One answer to `Frame.chooseFile` (`Frame.chosen`): the id the call
/// returned, how it went and, when chosen, the absolute paths (at least
/// one; one unless `multiple`).
pub const Chosen = struct {
    id: u32,
    result: Result,
    paths: []const []const u8 = &.{},

    /// A deep copy in `gpa`. On `OutOfMemory` nothing is left allocated.
    pub fn dupe(c: Chosen, gpa: std.mem.Allocator) error{OutOfMemory}!Chosen {
        return .{ .id = c.id, .result = c.result, .paths = try dupePaths(gpa, c.paths) };
    }
};

/// What choosing fails with before anything is sent: an option that
/// isn't a D-Bus string (or a folder that isn't an absolute path), or no
/// portal to ask (no session bus, `Ui.connectDesktop` not called, or not
/// Linux).
pub const Error = error{ OutOfMemory, InvalidOptions, NoPortal };

/// The most paths one answer gives; more are left out (logged at info).
// ponytail: a user who picks more than this many files gets the first
// ones; raise it if an app takes whole folders' worth.
pub const max_paths = 1024;

/// The longest path taken (bytes): Linux's PATH_MAX.
const max_path = 4096;

/// The portal method for `mode`.
pub fn member(mode: Mode) []const u8 {
    return if (mode == .save) "SaveFile" else "OpenFile";
}

/// Writes the call's body (`ssa{sv}`): the parent window, the title, the
/// options. `Invalid` for a string that isn't a D-Bus string or a
/// `current_folder` that isn't an absolute path.
pub fn write(w: *wire.Writer, parent_window: []const u8, mode: Mode, options: Options) wire.Writer.Error!void {
    try w.string(parent_window);
    try w.string(options.title);
    const dict = try w.beginArray('{');
    if (options.accept_label.len > 0) {
        try option(w, "accept_label", "s");
        try w.string(options.accept_label);
    }
    if (options.multiple and mode != .save) {
        try option(w, "multiple", "b");
        try w.boolean(true);
    }
    if (mode == .folder) {
        try option(w, "directory", "b");
        try w.boolean(true);
    }
    if (options.filters.len > 0) {
        try option(w, "filters", "a(sa(us))");
        const filters = try w.beginArray('(');
        for (options.filters) |f| {
            try w.structure();
            try w.string(f.name);
            const patterns = try w.beginArray('(');
            for (f.globs) |g| try pattern(w, 0, g);
            for (f.mimes) |m| try pattern(w, 1, m);
            try w.endArray(patterns);
        }
        try w.endArray(filters);
    }
    if (mode == .save and options.current_name.len > 0) {
        try option(w, "current_name", "s");
        try w.string(options.current_name);
    }
    if (options.current_folder.len > 0) {
        const folder = options.current_folder;
        if (folder[0] != '/' or std.mem.indexOfScalar(u8, folder, 0) != null) return error.Invalid;
        try option(w, "current_folder", "ay"); // bytes, NUL-terminated
        const bytes = try w.beginArray('y');
        for (folder) |c| try w.byte(c);
        try w.byte(0);
        try w.endArray(bytes);
    }
    try w.endArray(dict);
}

/// Starts an option: its key and a variant of type `sig`.
fn option(w: *wire.Writer, key: []const u8, sig: []const u8) wire.Writer.Error!void {
    try w.structure();
    try w.string(key);
    try w.variant(sig);
}

/// A filter's pattern: `kind` 0 a glob, 1 a MIME type.
fn pattern(w: *wire.Writer, kind: u32, text: []const u8) wire.Writer.Error!void {
    try w.structure();
    try w.uint32(kind);
    try w.string(text);
}

/// Reads a `Response`'s results (`a{sv}`, `results` before it): the
/// local paths in `uris`, at most `max` (1 for one file). Caller owns
/// the slice and each path (`freePaths`). `Malformed` when `results`
/// isn't `a{sv}` or `uris` isn't `as`; URIs that aren't local files are
/// left out (logged at info), so the slice may be empty.
pub fn readPaths(gpa: std.mem.Allocator, results: *wire.Reader, max: usize) (wire.Error || error{OutOfMemory})![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (paths.items) |p| gpa.free(p);
        paths.deinit(gpa);
    }
    var dict = try results.array();
    if (!std.mem.startsWith(u8, dict.elem, "{s")) return error.Malformed;
    while (dict.peek() != null) {
        var e = try dict.structure();
        if (!std.mem.eql(u8, try e.string(), "uris")) continue;
        var v = try e.variant();
        var uris = try v.array();
        while (uris.peek() != null) {
            const uri = try uris.string(); // `Malformed` unless `as`
            if (paths.items.len >= max) {
                log.info("the file chooser gave more than {d} files: the rest left out", .{max});
                break;
            }
            var buf: [max_path]u8 = undefined;
            const path = open_uri.filePath(uri, &buf) orelse {
                log.info("the file chooser gave a URI that isn't a local file: left out", .{});
                continue;
            };
            try paths.ensureUnusedCapacity(gpa, 1);
            paths.appendAssumeCapacity(try gpa.dupe(u8, path));
        }
        break; // one `uris`: a second is ignored
    }
    return paths.toOwnedSlice(gpa);
}

/// Frees what `readPaths` or `Chosen.dupe` allocated.
pub fn freePaths(gpa: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

fn dupePaths(gpa: std.mem.Allocator, paths: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const out = try gpa.alloc([]const u8, paths.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |p| gpa.free(p);
        gpa.free(out);
    }
    for (out, paths) |*to, from| {
        to.* = try gpa.dupe(u8, from);
        n += 1;
    }
    return out;
}

const testing = std.testing;

/// The options of a body `write` made, after the parent window and the
/// title (checked), as (key, variant) pairs in order.
fn expectBody(body: []const u8, title: []const u8) !wire.Reader {
    var r: wire.Reader = .init(body, "ssa{sv}", .little);
    try testing.expectEqualStrings("", try r.string());
    try testing.expectEqualStrings(title, try r.string());
    return r.array();
}

fn nextOption(options: *wire.Reader, key: []const u8) !wire.Reader {
    var entry = try options.structure();
    try testing.expectEqualStrings(key, try entry.string());
    return entry.variant();
}

test "open: the title, accept label, several files, filters and the folder go in the options" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try write(&w, "", .open, .{
        .title = "Open image",
        .accept_label = "_Open",
        .multiple = true,
        .filters = &.{ .{ .name = "Images", .globs = &.{"*.png"}, .mimes = &.{"image/jpeg"} }, .{ .name = "All", .globs = &.{"*"} } },
        .current_folder = "/home/me",
    });
    var options = try expectBody(body.items, "Open image");
    var v = try nextOption(&options, "accept_label");
    try testing.expectEqualStrings("_Open", try v.string());
    v = try nextOption(&options, "multiple");
    try testing.expect(try v.boolean());
    v = try nextOption(&options, "filters");
    var filters = try v.array();
    var images = try filters.structure();
    try testing.expectEqualStrings("Images", try images.string());
    var patterns = try images.array();
    var p = try patterns.structure();
    try testing.expectEqual(0, try p.uint32()); // a glob
    try testing.expectEqualStrings("*.png", try p.string());
    p = try patterns.structure();
    try testing.expectEqual(1, try p.uint32()); // a MIME type
    try testing.expectEqualStrings("image/jpeg", try p.string());
    try testing.expect(patterns.peek() == null);
    var all = try filters.structure();
    try testing.expectEqualStrings("All", try all.string());
    try testing.expect(filters.peek() == null);
    v = try nextOption(&options, "current_folder");
    try testing.expectEqualSlices(u8, "/home/me\x00", try v.bytes()); // ay, NUL-terminated
    try testing.expect(options.peek() == null);
}

test "folder: OpenFile asked for directories; save: the name and folder, never several" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try testing.expectEqualStrings("OpenFile", member(.folder));
    try write(&w, "", .folder, .{});
    var options = try expectBody(body.items, "");
    var v = try nextOption(&options, "directory");
    try testing.expect(try v.boolean());
    try testing.expect(options.peek() == null);

    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try testing.expectEqualStrings("SaveFile", member(.save));
    try write(&w, "", .save, .{ .title = "Save", .multiple = true, .current_name = "Untitled.txt", .current_folder = "/tmp" });
    options = try expectBody(body.items, "Save");
    v = try nextOption(&options, "current_name");
    try testing.expectEqualStrings("Untitled.txt", try v.string());
    v = try nextOption(&options, "current_folder");
    try testing.expectEqualSlices(u8, "/tmp\x00", try v.bytes());
    try testing.expect(options.peek() == null);
}

test "options that aren't D-Bus strings, or a folder that isn't absolute, are Invalid" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for ([_]Options{
        .{ .title = "a\x00b" },
        .{ .accept_label = "\xff" },
        .{ .filters = &.{.{ .name = "x", .globs = &.{"*\x00"} }} },
        .{ .current_folder = "relative/dir" },
        .{ .current_folder = "/a\x00b" },
        .{ .current_name = "\xc0" },
    }) |o| {
        body.clearRetainingCapacity();
        var w: wire.Writer = .init(testing.allocator, &body);
        try testing.expectError(error.Invalid, write(&w, "", .save, o));
    }
}

/// A Response's results with `uris` (or under another `key`, of type
/// `sig`: "as" or "s") holding `uris`.
fn resultsBody(body: *std.ArrayList(u8), key: []const u8, sig: []const u8, uris: []const []const u8) ![]const u8 {
    body.clearRetainingCapacity();
    var w: wire.Writer = .init(testing.allocator, body);
    const dict = try w.beginArray('{');
    try w.structure();
    try w.string("choices"); // another key first: skipped
    try w.variant("a(ss)");
    try w.endArray(try w.beginArray('('));
    try w.structure();
    try w.string(key);
    try w.variant(sig);
    if (std.mem.eql(u8, sig, "s")) try w.string(uris[0]) else {
        const a = try w.beginArray('s');
        for (uris) |u| try w.string(u);
        try w.endArray(a);
    }
    try w.endArray(dict);
    return body.items;
}

fn readFrom(body: []const u8, max: usize) ![]const []const u8 {
    var r: wire.Reader = .init(body, "a{sv}", .little);
    return readPaths(testing.allocator, &r, max);
}

test "uris become local paths; other schemes, hosts and bad escapes are left out" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    const paths = try readFrom(try resultsBody(&body, "uris", "as", &.{
        "file:///home/me/a%20b.txt",
        "https://example.org/x",
        "file://elsewhere/etc/passwd",
        "file:///run/user/1000/doc/1a2b/c.png",
        "file:///bad%2",
        "file:///nul%00",
    }), max_paths);
    defer freePaths(testing.allocator, paths);
    try testing.expectEqual(2, paths.len);
    try testing.expectEqualStrings("/home/me/a b.txt", paths[0]);
    try testing.expectEqualStrings("/run/user/1000/doc/1a2b/c.png", paths[1]);
}

test "one path unless several were asked for; none at all is an empty answer" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    const one = try readFrom(try resultsBody(&body, "uris", "as", &.{ "file:///a", "file:///b" }), 1);
    defer freePaths(testing.allocator, one);
    try testing.expectEqual(1, one.len);
    try testing.expectEqualStrings("/a", one[0]);
    const none = try readFrom(try resultsBody(&body, "current_filter", "as", &.{"file:///a"}), 1);
    defer freePaths(testing.allocator, none);
    try testing.expectEqual(0, none.len);
}

test "uris of another type, or results that aren't a{sv}, are Malformed" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try testing.expectError(error.Malformed, readFrom(try resultsBody(&body, "uris", "s", &.{"file:///a"}), 1));
    var r: wire.Reader = .init("\x00\x00\x00\x00", "u", .little);
    try testing.expectError(error.Malformed, readPaths(testing.allocator, &r, 1));
}

test "every truncated answer is an error or fewer paths, never a crash or a leak" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    const full = try resultsBody(&body, "uris", "as", &.{ "file:///a", "file:///b/c" });
    for (0..full.len) |n| {
        var r: wire.Reader = .init(full[0..n], "a{sv}", .little);
        const got = readPaths(testing.allocator, &r, max_paths) catch continue;
        freePaths(testing.allocator, got);
    }
}

fn readAll(gpa: std.mem.Allocator, body: []const u8) !void {
    var r: wire.Reader = .init(body, "a{sv}", .little);
    const paths = try readPaths(gpa, &r, max_paths);
    defer freePaths(gpa, paths);
    const c: Chosen = .{ .id = 1, .result = .chosen, .paths = paths };
    const copy = try c.dupe(gpa);
    freePaths(gpa, copy.paths);
}

test "out of memory anywhere in reading or copying an answer leaks nothing" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    const full = try resultsBody(&body, "uris", "as", &.{ "file:///a", "file:///b/c", "file:///d" });
    try testing.checkAllAllocationFailures(testing.allocator, readAll, .{full});
}
