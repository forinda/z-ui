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
/// The file saves write: `path` with its links resolved when opened, so
/// a save through a link changes the file it points to and the link
/// stays (a rename over `path` would put a file in its place).
target: []const u8,
editor: Editor,
/// The file on disk as last read or written: a save refuses to overwrite
/// a file that has changed since.
disk: Disk,
/// The local author's history when last saved (or opened).
saved: Buffer.Mark,

/// What tells a file apart from what it was: another program writing it
/// changes size or mtime; one renaming a file over it (`cp -p`, rsync)
/// changes the inode, even with the same size and mtime.
// ponytail: a same-size write within one mtime tick (FAT's 2 s) on the
// same inode goes unseen.
pub const Disk = struct {
    size: u64,
    mtime: std.Io.Timestamp,
    inode: std.Io.File.INode,

    pub fn of(stat: std.Io.File.Stat) Disk {
        return .{ .size = stat.size, .mtime = stat.mtime, .inode = stat.inode };
    }
};

pub const OpenError = Rope.FileError || std.Io.File.OpenError || error{OutOfMemory};

/// Opens `path` in `dir`: mapped, its lines counted in the background.
// ponytail: the file must exist; opening a new file comes with a file
// picker.
pub fn open(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) OpenError!Document {
    return openCounted(gpa, io, dir, path, null);
}

/// `open`, and `counted` is called (from the counting thread) once the
/// lines are counted: the window wakes to show the numbers.
pub fn openCounted(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, counted: ?Rope.Done) OpenError!Document {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const owned = try gpa.dupe(u8, path);
    errdefer gpa.free(owned);
    const target = if (dir.realPathFileAlloc(io, path, gpa)) |r| real: {
        defer gpa.free(r); // with its sentinel
        break :real try gpa.dupe(u8, r);
    } else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try gpa.dupe(u8, path), // opened, so there: kept as written
    };
    errdefer gpa.free(target);
    var editor: Editor = .fromRope(gpa, try Rope.fromFile(gpa, io, file, .{ .background = counted }));
    errdefer editor.deinit();
    const saved = try editor.buffer.mark(Buffer.local);
    return .{
        .gpa = gpa,
        .io = io,
        .dir = dir,
        .path = owned,
        .target = target,
        .editor = editor,
        .disk = .of(stat),
        .saved = saved,
    };
}

pub fn deinit(d: *Document) void {
    d.editor.deinit();
    d.gpa.free(d.path);
    d.gpa.free(d.target);
    d.* = undefined;
}

/// Whether the text differs from what was last saved (undoing back to
/// it makes it the same again).
pub fn modified(d: *Document) bool {
    const now = d.editor.buffer.mark(Buffer.local) catch return true;
    return !std.meta.eql(now, d.saved);
}

pub const SaveError = Rope.SaveError || error{
    OutOfMemory,
    /// The file changed on disk since it was read or saved: not
    /// overwritten.
    ChangedOnDisk,
    /// The file the text was read from was cut short by another program
    /// (found before the save or while writing it): what was past its
    /// end reads as NULs and would be written so. Not saved.
    // ponytail: such a text can't be saved at all; reloading the file
    // or saving the edits elsewhere comes with reload and save-as.
    Truncated,
};

/// Writes the text to the file (temp file, sync, rename: see
/// `Rope.save`), keeping its permissions. A file changed on disk since
/// is left alone (`error.ChangedOnDisk`); on any error the file is as it
/// was and the text stays modified.
// ponytail: reloading or merging a file changed on disk comes later.
pub fn save(d: *Document) SaveError!void {
    var pending = try d.prepareSave();
    defer pending.deinit(d.io);
    try d.finishSave(&pending);
}

/// A save written beside the file, waiting for `finishSave`.
pub const PendingSave = struct {
    file: Rope.Pending,
    mark: Buffer.Mark,
    /// The file as it was when the save was prepared: finishing checks
    /// against this, not `Document.disk`, which another save may have
    /// moved on.
    disk: Disk,

    pub fn deinit(p: *PendingSave, io: std.Io) void {
        p.file.deinit(io);
    }
};

/// The first half of `save`: checks the file is as last read or saved,
/// then writes and syncs the text into a temp file beside it.
pub fn prepareSave(d: *Document) SaveError!PendingSave {
    const stat = try d.dir.statFile(d.io, d.target, .{});
    if (!std.meta.eql(Disk.of(stat), d.disk)) return error.ChangedOnDisk;
    const b = &d.editor.buffer;
    b.endTyping(Buffer.local); // typing after the save is a new step
    const mark = try b.mark(Buffer.local);
    if (b.text.truncated()) return error.Truncated;
    return .{
        .file = try b.text.write(d.io, d.dir, d.target, .{ .permissions = stat.permissions }),
        .mark = mark,
        .disk = d.disk,
    };
}

/// The second half: checks the file again (writing a big file takes a
/// while, another program may have changed it meanwhile), then renames
/// the temp file over it.
// ponytail: a change between this check and the rename is still
// overwritten: rename can't compare and swap. The window is one stat
// and one rename long.
pub fn finishSave(d: *Document, p: *PendingSave) SaveError!void {
    // Reading the text to write it may have found its file cut short
    // (where reads fault: mapped.faults): the temp file holds NULs there.
    if (d.editor.buffer.text.truncated()) return error.Truncated;
    const stat = try d.dir.statFile(d.io, d.target, .{});
    if (!std.meta.eql(Disk.of(stat), p.disk)) return error.ChangedOnDisk;
    // The new file's stat comes from the save itself, before the rename:
    // nothing can fail after the file is replaced (but on Windows, see
    // `Rope.save`).
    d.disk = .of(try p.file.replace(d.io));
    d.saved = p.mark;
}

/// The window title: the file's name, after `●` when modified.
pub fn title(d: *Document, buf: []u8) error{NoSpaceLeft}![]const u8 {
    const dot = if (d.modified()) "● " else "";
    // Another program cut the file short: what was past its end shows as
    // NULs (rope.zig, mapped.zig), and saving refuses (changed on disk).
    const shrank = if (d.editor.buffer.text.truncated()) " (shrank on disk)" else "";
    return std.fmt.bufPrint(buf, "{s}{s}{s} - swala", .{ dot, std.fs.path.basename(d.path), shrank });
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

test "a file renamed over the original, same size and time, is still a change on disk" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "mine" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    // As `cp -p` or `rsync -t` would: other text, same size and mtime.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "them" });
    {
        const b = try tmp.dir.openFile(testing.io, "b.txt", .{ .mode = .read_write });
        defer b.close(testing.io);
        try b.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = d.disk.mtime } });
    }
    try tmp.dir.rename("b.txt", tmp.dir, "a.txt", testing.io);
    try testing.expectError(error.ChangedOnDisk, d.save());
}

const testing = std.testing;
const mapped = @import("mapped.zig");
var title_buf: [256]u8 = undefined;

test "a file truncated by another program says so in the title" {
    // Only where reading past the new end faults (mapped.faults).
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try testing.allocator.alloc(u8, 64 << 10);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "log.txt", .data = big });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "log.txt");
    defer d.deinit();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "log.txt", .data = "" }); // truncated in place
    var buf: [64]u8 = undefined;
    _ = d.editor.buffer.text.copy(60 << 10, &buf); // drawn: past the new end
    try testing.expectEqualStrings("log.txt (shrank on disk) - swala", try d.title(&title_buf));
}

test "a file replaced while the save was being written is not overwritten" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "mine" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    var pending = try d.prepareSave(); // written and synced beside the file
    defer pending.deinit(d.io);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "someone else's, longer" });
    try testing.expectError(error.ChangedOnDisk, d.finishSave(&pending));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("someone else's, longer", try tmp.dir.readFile(testing.io, "a.txt", &buf));
    try testing.expect(d.modified());
}

test "a save prepared before another one finished doesn't replace it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "base" });
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "A" } });
    var first = try d.prepareSave();
    defer first.deinit(d.io);
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "B" } });
    try d.save(); // "ABbase" on disk
    try testing.expectError(error.ChangedOnDisk, d.finishSave(&first));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("ABbase", try tmp.dir.readFile(testing.io, "a.txt", &buf));
}

test "text read from a file cut short while saving isn't saved over the good one" {
    if (!mapped.faults) return error.SkipZigTest; // only seen where reads fault
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try testing.allocator.alloc(u8, 256 << 10);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = big });
    // Another program keeps the file open...
    const other = try tmp.dir.openFile(testing.io, "a.txt", .{ .mode = .read_write });
    defer other.close(testing.io);
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "1" } });
    try d.save(); // a new file in its place; the text still maps the old one
    // ...and cuts it short: the text past its new end reads as NULs.
    try other.setLength(testing.io, 0);
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "2" } });
    try testing.expectError(error.Truncated, d.save());
    const st = try tmp.dir.statFile(testing.io, "a.txt", .{});
    try testing.expectEqual(big.len + 1, st.size);
    var head: [4]u8 = undefined;
    const f = try tmp.dir.openFile(testing.io, "a.txt", .{});
    defer f.close(testing.io);
    _ = try f.readPositionalAll(testing.io, &head, 0);
    try testing.expectEqualStrings("1xxx", &head);
}

test "text already read as cut short isn't saved over the good file either" {
    if (!mapped.faults) return error.SkipZigTest; // only seen where reads fault
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try testing.allocator.alloc(u8, 256 << 10);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = big });
    const other = try tmp.dir.openFile(testing.io, "a.txt", .{ .mode = .read_write });
    defer other.close(testing.io);
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "a.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "1" } });
    try d.save(); // the text still maps the old file
    try other.setLength(testing.io, 0);
    // Drawn before saving: a missing page read, the text marked truncated.
    var page: [64]u8 = undefined;
    _ = d.editor.buffer.text.copy(200 << 10, &page);
    try testing.expect(d.editor.buffer.text.truncated());
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "2" } });
    try testing.expectError(error.Truncated, d.save());
    const st = try tmp.dir.statFile(testing.io, "a.txt", .{});
    try testing.expectEqual(big.len + 1, st.size);
    var head: [4]u8 = undefined;
    const f = try tmp.dir.openFile(testing.io, "a.txt", .{});
    defer f.close(testing.io);
    _ = try f.readPositionalAll(testing.io, &head, 0);
    try testing.expectEqualStrings("1xxx", &head);
}

test "saving through a link writes the file it points to; the link stays a link" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // links need privileges there
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.txt", .data = "one" });
    try tmp.dir.symLink(testing.io, "target.txt", "link.txt", .{});
    var d = try Document.open(testing.allocator, testing.io, tmp.dir, "link.txt");
    defer d.deinit();
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    try d.save();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("target.txt", buf[0..try tmp.dir.readLink(testing.io, "link.txt", &buf)]);
    try testing.expectEqualStrings("xone", try tmp.dir.readFile(testing.io, "target.txt", &buf));
    // Saved again: the file it wrote is the one it checks.
    try d.editor.run(Buffer.local, .{ .insert = .{ .text = "y" } });
    try d.save();
    try testing.expectEqualStrings("xyone", try tmp.dir.readFile(testing.io, "target.txt", &buf));
}
