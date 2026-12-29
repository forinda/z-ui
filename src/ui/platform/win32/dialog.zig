// SPDX-License-Identifier: MIT

//! #1058: a file dialog's options as Windows' `IFileOpenDialog` and `IFileSaveDialog` take them, portable (tested
//! everywhere; shown by `win32/Desktop.zig`): the title, accept label, file name and starting folder as NUL-ended
//! UTF-16, each filter a name and a `;`-joined glob pattern (`COMDLG_FILTERSPEC`), and the dialog's `FOS_` flags.
//! Strings are checked as the portal's are (UTF-8 without NULs); the folder must be absolute, a drive's (`C:\`) or a
//! share's (`\\server\share`). A filter of MIME types only has nothing Windows reads and is left out.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/api/shobjidl_core/nn-shobjidl_core-ifiledialog,
//! https://learn.microsoft.com/en-us/windows/win32/api/shobjidl_core/ne-shobjidl_core-_fileopendialogoptions

const std = @import("std");
const file_chooser = @import("../portal/file_chooser.zig");
const open_uri = @import("../portal/open_uri.zig");

/// `FILEOPENDIALOGOPTIONS` used.
pub const fos = struct {
    /// Save: ask before replacing a file that's there.
    pub const overwrite_prompt: u32 = 0x2;
    /// Choose a folder, not a file.
    pub const pick_folders: u32 = 0x20;
    /// Only what's on a file system (a path), never a virtual item.
    pub const force_file_system: u32 = 0x40;
    /// Open: several files at once.
    pub const allow_multiselect: u32 = 0x200;
    /// The folder typed must exist.
    pub const path_must_exist: u32 = 0x800;
    /// Open: the file typed must exist.
    pub const file_must_exist: u32 = 0x1000;
};

/// The most filters a dialog shows.
pub const max_filters = 64;

/// One filter: its name and pattern (`*.png;*.jpg`), NUL-ended UTF-16.
pub const Filter = struct { name: [:0]u16, spec: [:0]u16 };

/// A dialog ready to show; owns its strings.
pub const Spec = struct {
    mode: file_chooser.Mode,
    /// `FOS_` flags to set beside the dialog's own.
    flags: u32,
    title: ?[:0]u16 = null,
    accept: ?[:0]u16 = null,
    name: ?[:0]u16 = null,
    folder: ?[:0]u16 = null,
    filters: []Filter = &.{},

    /// Frees its strings, with the allocator `build` was given; the `Spec` is unusable after.
    pub fn deinit(s: *Spec, gpa: std.mem.Allocator) void {
        for ([_]?[:0]u16{ s.title, s.accept, s.name, s.folder }) |w| if (w) |x| gpa.free(x);
        for (s.filters) |f| {
            gpa.free(f.name);
            gpa.free(f.spec);
        }
        gpa.free(s.filters);
        s.* = undefined;
    }
};

/// Whether `path` is an absolute Windows path: `C:\` or `C:/`, or a share's `\\server\share` (either slash).
pub fn isAbsolute(path: []const u8) bool {
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) return true;
    return path.len >= 3 and (path[0] == '\\' or path[0] == '/') and (path[1] == '\\' or path[1] == '/') and path[2] != '\\' and path[2] != '/';
}

fn wide(gpa: std.mem.Allocator, s: []const u8) error{ OutOfMemory, InvalidOptions }!?[:0]u16 {
    if (s.len == 0) return null;
    if (std.mem.indexOfScalar(u8, s, 0) != null or !std.unicode.utf8ValidateSlice(s)) return error.InvalidOptions;
    return std.unicode.utf8ToUtf16LeAllocZ(gpa, s) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidOptions,
    };
}

/// What `mode` and `opts` show, as Windows takes it. `InvalidOptions` for a string that isn't UTF-8 without NULs,
/// a glob with `;` or a NUL (it would split the pattern), or a folder that isn't absolute; nothing is left allocated
/// on any error.
pub fn build(gpa: std.mem.Allocator, mode: file_chooser.Mode, opts: file_chooser.Options) error{ OutOfMemory, InvalidOptions }!Spec {
    if (opts.current_folder.len > 0 and !isAbsolute(opts.current_folder)) return error.InvalidOptions;
    var s: Spec = .{ .mode = mode, .flags = fos.force_file_system | fos.path_must_exist };
    errdefer s.deinit(gpa);
    switch (mode) {
        .open => {
            s.flags |= fos.file_must_exist;
            if (opts.multiple) s.flags |= fos.allow_multiselect;
        },
        .folder => {
            s.flags |= fos.pick_folders;
            if (opts.multiple) s.flags |= fos.allow_multiselect;
        },
        .save => s.flags |= fos.overwrite_prompt,
    }
    s.title = try wide(gpa, opts.title);
    s.accept = try wide(gpa, std.mem.trimStart(u8, opts.accept_label, "_")); // GTK's mnemonic underscore
    if (mode == .save) s.name = try wide(gpa, opts.current_name);
    s.folder = try wide(gpa, opts.current_folder);
    if (mode == .folder) return s; // a folder dialog shows no file types
    var list: std.ArrayList(Filter) = .empty;
    errdefer {
        for (list.items) |f| {
            gpa.free(f.name);
            gpa.free(f.spec);
        }
        list.deinit(gpa);
    }
    for (opts.filters) |f| {
        if (list.items.len == max_filters) break;
        if (f.globs.len == 0) continue; // MIME types only: nothing Windows reads
        var pattern: std.ArrayList(u8) = .empty;
        defer pattern.deinit(gpa);
        for (f.globs, 0..) |g, i| {
            if (g.len == 0 or std.mem.indexOfAny(u8, g, ";\x00") != null) return error.InvalidOptions;
            if (i > 0) try pattern.append(gpa, ';');
            try pattern.appendSlice(gpa, g);
        }
        const name = try wide(gpa, if (f.name.len > 0) f.name else pattern.items) orelse return error.InvalidOptions;
        errdefer gpa.free(name);
        const spec = (try wide(gpa, pattern.items)).?;
        errdefer gpa.free(spec);
        try list.append(gpa, .{ .name = name, .spec = spec });
    }
    s.filters = try list.toOwnedSlice(gpa);
    return s;
}

/// A `file:` link's Windows path, local drives only: `file:///C:/Users/ada/a.txt` is `C:\Users\ada\a.txt`.
/// Null for anything else: another host, a share (`file:////server/share`, `\\server` however escaped, which
/// Windows would reach over SMB, sending the user's credentials), a device or long path (`\\?\`, `\\.\`), a
/// relative or drive-relative path, `..` segments. Untrusted (a link in an app's text): #1058 review.
pub fn localPathOf(uri: []const u8, buf: []u8) ?[]u8 {
    return drivePath(buf[0..(open_uri.filePath(uri, buf) orelse return null).len]);
}

/// A `file:` URI's decoded path (`/C:/Users/a.txt`, as `open_uri.filePath` gives it) as a local drive's Windows
/// path, in place (`C:\Users\a.txt`); null for anything `localPathOf` refuses. #1060: a hand-off's files too.
pub fn drivePath(decoded: []u8) ?[]u8 {
    // `/C:/...`: the drive after the path's leading slash.
    if (decoded.len < 4 or decoded[0] != '/' or !std.ascii.isAlphabetic(decoded[1]) or decoded[2] != ':' or (decoded[3] != '/' and decoded[3] != '\\')) return null;
    const path = decoded[1..];
    for (path) |*c| {
        if (c.* == '/') c.* = '\\';
    }
    if (std.mem.indexOf(u8, path, "\\\\") != null) return null; // an empty segment: never a share's start
    if (std.mem.indexOfScalarPos(u8, path, 2, ':') != null) return null; // an alternate data stream
    var parts = std.mem.splitScalar(u8, path[3..], '\\');
    // Windows drops a name's trailing dots and spaces (`a.exe.` is `a.exe`): refused, so what's checked is opened.
    while (parts.next()) |part| if (part.len > 0 and (part[part.len - 1] == '.' or part[part.len - 1] == ' ')) return null;
    return path;
}

/// Where a path's extension starts (its last dot, in its last name), or null: no extension, or a name ending in a
/// dot or space (which Windows would drop). Either separator counts. Review of #1058: `dangerous`'s.
pub fn extensionAt(path: []const u16) ?usize {
    const name_start = if (std.mem.lastIndexOfAny(u16, path, &.{ '\\', '/' })) |i| i + 1 else 0;
    const name = path[name_start..];
    if (name.len == 0 or name[name.len - 1] == '.' or name[name.len - 1] == ' ') return null;
    const dot = std.mem.lastIndexOfScalar(u16, name, '.') orelse return null;
    if (dot + 1 == name.len) return null;
    return name_start + dot;
}

const testing = std.testing;

fn eqlWide(want: []const u8, got: ?[:0]u16) !void {
    var buf: [256]u8 = undefined;
    const n = try std.unicode.utf16LeToUtf8(&buf, got.?);
    try testing.expectEqualStrings(want, buf[0..n]);
}

test "#1058: an open dialog: its strings as UTF-16, filters by glob joined with ';', MIME-only ones left out, its flags" {
    var s = try build(testing.allocator, .open, .{
        .title = "Open Image",
        .accept_label = "_Open",
        .multiple = true,
        .filters = &.{
            .{ .name = "Images", .globs = &.{ "*.png", "*.jpg" }, .mimes = &.{"image/png"} },
            .{ .name = "By type", .mimes = &.{"text/plain"} },
            .{ .name = "", .globs = &.{"*.txt"} },
        },
        .current_folder = "C:\\Users\\ada\\Pictures",
        .current_name = "ignored when opening",
    });
    defer s.deinit(testing.allocator);
    try eqlWide("Open Image", s.title);
    try eqlWide("Open", s.accept);
    try testing.expectEqual(@as(?[:0]u16, null), s.name);
    try eqlWide("C:\\Users\\ada\\Pictures", s.folder);
    try testing.expectEqual(@as(usize, 2), s.filters.len);
    try eqlWide("Images", s.filters[0].name);
    try eqlWide("*.png;*.jpg", s.filters[0].spec);
    try eqlWide("*.txt", s.filters[1].name); // unnamed: named by its pattern
    try testing.expectEqual(fos.force_file_system | fos.path_must_exist | fos.file_must_exist | fos.allow_multiselect, s.flags);
}

test "#1058: save and folder dialogs: the name kept for save, no file types for a folder, their flags" {
    var save = try build(testing.allocator, .save, .{ .current_name = "Untitled.pdf", .filters = &.{.{ .name = "PDF", .globs = &.{"*.pdf"} }} });
    defer save.deinit(testing.allocator);
    try eqlWide("Untitled.pdf", save.name);
    try testing.expect(save.flags & fos.overwrite_prompt != 0 and save.flags & fos.file_must_exist == 0);
    try testing.expectEqual(@as(usize, 1), save.filters.len);
    var folder = try build(testing.allocator, .folder, .{ .filters = &.{.{ .name = "PDF", .globs = &.{"*.pdf"} }} });
    defer folder.deinit(testing.allocator);
    try testing.expect(folder.flags & fos.pick_folders != 0);
    try testing.expectEqual(@as(usize, 0), folder.filters.len);
}

test "#1058: refused before anything is shown: a relative folder, a NUL or bad UTF-8, a glob with ';'; nothing leaks" {
    const bad = [_]file_chooser.Options{
        .{ .current_folder = "Pictures" },
        .{ .current_folder = "/home/ada" },
        .{ .title = "a\x00b" },
        .{ .title = "\xff" },
        .{ .filters = &.{.{ .name = "x", .globs = &.{"*.a;*.b"} }} },
        .{ .filters = &.{.{ .name = "x", .globs = &.{""} }} },
        .{ .filters = &.{ .{ .name = "ok", .globs = &.{"*.a"} }, .{ .name = "\xc3", .globs = &.{"*.b"} } } },
    };
    for (bad) |o| try testing.expectError(error.InvalidOptions, build(testing.allocator, .open, o));
    try testing.expect(isAbsolute("\\\\server\\share"));
    try testing.expect(isAbsolute("d:/x"));
    try testing.expect(!isAbsolute("\\\\\\x"));
    try testing.expect(!isAbsolute("C:x"));
}

test "#1058: out of memory anywhere: an error, nothing left allocated" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var s = try build(gpa, .open, .{ .title = "T", .accept_label = "A", .current_folder = "C:\\x", .filters = &.{
                .{ .name = "Images", .globs = &.{ "*.png", "*.jpg" } },
                .{ .name = "Text", .globs = &.{"*.txt"} },
            } });
            s.deinit(gpa);
        }
    }.run, .{});
}

test "#1058 review: a file: link opens only a local drive's path; shares, devices and escapes of them refused" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("C:\\Users\\ada\\a b.txt", localPathOf("file:///C:/Users/ada/a%20b.txt", &buf).?);
    try testing.expectEqualStrings("d:\\x", localPathOf("file:/d:/x", &buf).?);
    for ([_][]const u8{
        "file:////host/share/x",
        "file://host/share/x",
        "file:/%5Chost%5Cshare%5Cx",
        "file:///%5C%5Chost/share",
        "file:///C:%5C%5Chost",
        "file:///%5C%5C%3F%5CC:%5Cx",
        "file:///C:x",
        "file:///x/y",
        "file:///C:/a/../../Windows",
        "file:///C:/a/./b",
        "file:///C:",
        "https://example.com/a.exe",
    }) |u| try testing.expectEqual(@as(?[]u8, null), localPathOf(u, &buf));
}

test "#1058 review: trailing dots and spaces, streams refused; an extension found past either separator" {
    var buf: [256]u8 = undefined;
    for ([_][]const u8{ "file:///C:/a.exe.", "file:///C:/a.exe%20", "file:///C:/dir./a.txt", "file:///C:/a.txt:evil.exe" }) |u|
        try testing.expectEqual(@as(?[]u8, null), localPathOf(u, &buf));
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    try testing.expectEqual(@as(?usize, 6), extensionAt(L("C:\\a\\b.exe")));
    try testing.expectEqual(@as(?usize, 9), extensionAt(L("C:\\x.y/ab.exe")));
    try testing.expectEqual(@as(?usize, null), extensionAt(L("C:\\a.b\\noext")));
    try testing.expectEqual(@as(?usize, null), extensionAt(L("C:\\x/a.exe.")));
    try testing.expectEqual(@as(?usize, null), extensionAt(L("C:\\a.exe ")));
    try testing.expectEqual(@as(?usize, null), extensionAt(L("C:\\a.")));
}
