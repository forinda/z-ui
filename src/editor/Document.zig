// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A file being edited: an `Editor` over the file's text, where it came
//! from, and whether it changed since it was last saved.

const Document = @This();
const std = @import("std");
const Editor = @import("Editor.zig");
const Buffer = Editor.Buffer;
const Rope = Buffer.Rope;

gpa: std.mem.Allocator,
io: std.Io,
/// The directory `path` is relative to.
dir: std.Io.Dir,
path: []const u8,
editor: Editor,
/// The file on disk as last read or written: a save refuses to overwrite
/// a file that has changed since.
disk: Disk,
/// The local author's history when last saved (or opened).
saved: Buffer.Mark,

const Disk = struct { size: u64, mtime: std.Io.Timestamp };

pub const OpenError = Rope.FileError || std.Io.File.OpenError || error{OutOfMemory};

/// Opens `path` in `dir`: mapped, its lines counted in the background.
// ponytail: the file must exist; opening a new file comes with a file
// picker.
pub fn open(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) OpenError!Document {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const owned = try gpa.dupe(u8, path);
    errdefer gpa.free(owned);
    var editor: Editor = .fromRope(gpa, try Rope.fromFile(gpa, io, file, .background));
    errdefer editor.deinit();
    const saved = try editor.buffer.mark(Buffer.local);
    return .{
        .gpa = gpa,
        .io = io,
        .dir = dir,
        .path = owned,
        .editor = editor,
        .disk = .{ .size = stat.size, .mtime = stat.mtime },
        .saved = saved,
    };
}

pub fn deinit(d: *Document) void {
    d.editor.deinit();
    d.gpa.free(d.path);
    d.* = undefined;
}

/// Whether the text differs from what was last saved (undoing back to
/// it makes it the same again).
pub fn modified(d: *Document) bool {
    const now = d.editor.buffer.mark(Buffer.local) catch return true;
    return !std.meta.eql(now, d.saved);
}

pub const SaveError = Rope.SaveError || std.Io.Dir.StatFileError || error{
    OutOfMemory,
    /// The file changed on disk since it was read or saved: not
    /// overwritten.
    ChangedOnDisk,
};

/// Writes the text to the file (temp file, sync, rename: see
/// `Rope.save`), keeping its permissions. A file changed on disk since
/// is left alone (`error.ChangedOnDisk`); on any error the file is as it
/// was and the text stays modified.
// ponytail: reloading or merging a file changed on disk comes later.
pub fn save(d: *Document) SaveError!void {
    const stat = try d.dir.statFile(d.io, d.path, .{});
    if (stat.size != d.disk.size or !std.meta.eql(stat.mtime, d.disk.mtime)) return error.ChangedOnDisk;
    const b = &d.editor.buffer;
    b.endTyping(Buffer.local); // typing after the save is a new step
    const mark = try b.mark(Buffer.local);
    try b.text.save(d.io, d.dir, d.path, .{ .permissions = stat.permissions });
    const now = try d.dir.statFile(d.io, d.path, .{});
    d.disk = .{ .size = now.size, .mtime = now.mtime };
    d.saved = mark;
}

/// The window title: the file's name, after `●` when modified.
pub fn title(d: *Document, buf: []u8) error{NoSpaceLeft}![]const u8 {
    const dot = if (d.modified()) "● " else "";
    return std.fmt.bufPrint(buf, "{s}{s} - swala", .{ dot, std.fs.path.basename(d.path) });
}

test "saving writes exactly the buffer; modified follows edits and undo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try testing.expect(!d.modified());
    try testing.expectEqualStrings("a.txt - swala", try d.title(&title_buf));

    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "zero\n" } });
    try testing.expect(d.modified());
    try testing.expectEqualStrings("● a.txt - swala", try d.title(&title_buf));
    try d.save();
    try testing.expect(!d.modified());
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("zero\none\ntwo\n", try tmp.dir.readFile(testing.io, "a.txt", &buf));

    // Typing right after a save is a change, not part of the saved step.
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "!" } });
    try testing.expect(d.modified());
    try d.editor.run(Buffer.local, .{ .undo = .{} });
    try testing.expect(!d.modified());
    try d.save(); // a second save after the first: the disk state was updated
}

test "a file changed on disk since it was read is not overwritten" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "mine" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "someone else's, longer" });
    try testing.expectError(error.ChangedOnDisk, d.save());
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("someone else's, longer", try tmp.dir.readFile(testing.io, "a.txt", &buf));
    try testing.expect(d.modified());
}

test "a save that fails leaves the file as it was and the buffer modified" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "ro", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ro/a.txt", .data = "old" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "ro/a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "new " } });
    // No room for a temp file beside it.
    try tmp.dir.setFilePermissions(testing.io, "ro", .fromMode(0o500), .{});
    defer tmp.dir.setFilePermissions(testing.io, "ro", .fromMode(0o700), .{}) catch {};
    if (d.save()) |_| return error.SkipZigTest else |_| {} // running as root: writable anyway
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("old", try tmp.dir.readFile(testing.io, "ro/a.txt", &buf));
    try testing.expect(d.modified());
}

const testing = std.testing;
var title_buf: [256]u8 = undefined;
