// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The text of a buffer: an immutable rope, built for files of any size.
//!
//! A `Rope` is a balanced binary tree (AVL) whose leaves are slices of a
//! `Backing`: bytes the rope owns (text typed or pasted), or a file mapped
//! read-only into memory (`fromFile`). An opened file is one leaf over its
//! mapping: nothing is read until it is looked at, and the OS pages in
//! only what is, so a 56 GB file costs what is on screen plus the edits.
//!
//! Every node knows its subtree's length in bytes and, once counted, its
//! newlines, so an offset or a line is found by walking down the tree:
//! O(log n). Edits don't change a rope: `replace` splits the tree at the
//! edit and joins new pieces in, building O(log n) new nodes and sharing
//! the rest (nodes and backings are reference counted). A snapshot
//! (`clone`) is the same root.
//!
//! Newlines are counted per 1 MiB block of a backing: at once for owned
//! text, by a background thread for a mapped file. Until a file is
//! counted, the line-number queries (`lineCount`, `lineStart`, `lineOf`)
//! return null; the local ones (`lineStartAt`, `lineEndAt`,
//! `nextLineStart`) scan from an offset and always work, so moving a
//! caret never waits for a count.
//!
//! Lines end at '\n'; "\r\n" counts as one line ending (`lineEndAt`
//! leaves the '\r' out of the line).
// ponytail: a mapped file changed by another program while open shows
// through: rewritten in place, lines come out wrong (never read past a
// leaf); truncated, bytes past its new end read as NULs (`mapped.zig`
// catches the faults; `truncated` tells). Saving checks size and mtime
// first (#192). Windows reads the file into memory instead of mapping it.
// ponytail: scanning for a line's start or end is linear in the line's
// length; a 1 GB line takes as long as reading it.

const std = @import("std");
const builtin = @import("builtin");
const mapped = @import("mapped.zig");

/// Bytes per newline-count block of a backing.
pub const block_size = 1 << 20;
/// Owned leaves smaller than this are merged with a small neighbour when
/// joined, so typing doesn't leave one leaf per key.
pub const small_leaf = 1024;

/// Where leaves' bytes live: owned memory or a mapped file, with the
/// newline count of each `block_size` block.
const Backing = struct {
    /// Atomic: snapshots are dropped on other threads (#254).
    refs: std.atomic.Value(u32) = .init(1),
    bytes: []const u8,
    /// Owned bytes, or the mapping to unmap.
    owned: ?[]u8 = null,
    mapping: ?mapped.Mapping = null,
    /// Newlines in each block.
    counts: []u32,
    /// Newlines before each block; one more entry: all of them. Filled in
    /// once every block is counted, then `counted` is set.
    before: []u64,
    counted: std.atomic.Value(bool) = .init(false),
    /// The background counter, joined before the backing goes.
    thread: ?std.Thread = null,
    /// Called by the counter once done (`Counting.background`).
    done: ?Rope.Done = null,
    cancel: std.atomic.Value(bool) = .init(false),

    fn blockCount(len: usize) usize {
        return (len + block_size - 1) / block_size;
    }

    /// Owned copy of `text`, counted now.
    fn initOwned(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!*Backing {
        const owned = try gpa.dupe(u8, text);
        errdefer gpa.free(owned);
        const b = try create(gpa, owned);
        b.owned = owned;
        b.count();
        return b;
    }

    fn create(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!*Backing {
        const n = blockCount(bytes.len);
        const counts = try gpa.alloc(u32, n);
        errdefer gpa.free(counts);
        const before = try gpa.alloc(u64, n + 1);
        errdefer gpa.free(before);
        const b = try gpa.create(Backing);
        b.* = .{ .bytes = bytes, .counts = counts, .before = before };
        return b;
    }

    /// Counts every block's newlines, then publishes the sums. Runs on the
    /// background thread for a mapped file; stops early if cancelled.
    fn count(b: *Backing) void {
        for (b.counts, 0..) |*c, i| {
            if (b.cancel.load(.monotonic)) return;
            const block = b.bytes[i * block_size .. @min(b.bytes.len, (i + 1) * block_size)];
            c.* = @intCast(std.mem.count(u8, block, "\n"));
        }
        b.before[0] = 0;
        for (b.counts, 0..) |c, i| b.before[i + 1] = b.before[i] + c;
        b.counted.store(true, .release);
        if (b.done) |d| d.call(d.ctx);
    }

    fn release(b: *Backing, gpa: std.mem.Allocator) void {
        // acq_rel: the last one sees every other holder's reads done.
        if (b.refs.fetchSub(1, .acq_rel) > 1) return;
        if (b.thread) |t| {
            b.cancel.store(true, .monotonic);
            t.join();
        }
        if (b.owned) |o| gpa.free(o);
        if (builtin.os.tag != .windows) if (b.mapping) |m| m.unmap(); // none there
        gpa.free(b.counts);
        gpa.free(b.before);
        gpa.destroy(b);
    }

    /// Newlines in bytes[start..][0..len]; null until counted.
    fn newlinesIn(b: *const Backing, start: usize, len: usize) ?u64 {
        if (!b.counted.load(.acquire)) return null;
        if (len == 0) return 0;
        const end = start + len;
        const first = start / block_size;
        const last = (end - 1) / block_size;
        if (first == last) return std.mem.count(u8, b.bytes[start..end], "\n");
        // Partial first block, whole blocks between, partial last block.
        var n: u64 = std.mem.count(u8, b.bytes[start .. (first + 1) * block_size], "\n");
        n += b.before[last] - b.before[first + 1];
        n += std.mem.count(u8, b.bytes[last * block_size .. end], "\n");
        return n;
    }

    /// Index (in `bytes`) of the first '\n' in [from, to). Once counted,
    /// blocks without one are skipped by their count, not read: a line
    /// of gigabytes is crossed in a step per megabyte.
    fn nextNewline(b: *const Backing, from: usize, to: usize) ?usize {
        const counted = b.counted.load(.acquire);
        var at = from;
        while (at < to) {
            const blk = at / block_size;
            const blk_end = @min(to, (blk + 1) * block_size);
            if (!(counted and b.counts[blk] == 0)) {
                if (std.mem.indexOfScalar(u8, b.bytes[at..blk_end], '\n')) |i| return at + i;
            }
            at = blk_end;
        }
        return null;
    }

    /// Index (in `bytes`) of the last '\n' in [from, to), skipping
    /// counted blocks without one.
    fn prevNewline(b: *const Backing, from: usize, to: usize) ?usize {
        const counted = b.counted.load(.acquire);
        var end = to;
        while (end > from) {
            const blk = (end - 1) / block_size;
            const blk_start = @max(from, blk * block_size);
            if (!(counted and b.counts[blk] == 0)) {
                if (std.mem.lastIndexOfScalar(u8, b.bytes[blk_start..end], '\n')) |i| return blk_start + i;
            }
            end = blk_start;
        }
        return null;
    }

    /// Offset (in `bytes`) just after the k-th newline (1-based) in
    /// [start, end); null if there are fewer (the file was rewritten in
    /// place since it was counted: the mapping shows other programs'
    /// writes).
    fn afterNewline(b: *const Backing, start: usize, end: usize, k: u64) ?usize {
        var left = k;
        var at = start;
        // Skip whole blocks by their counts.
        const first = start / block_size;
        const head_end = @min(b.bytes.len, (first + 1) * block_size);
        const head = std.mem.count(u8, b.bytes[start..head_end], "\n");
        if (head < left) {
            left -= head;
            at = head_end;
            var blk = first + 1;
            while (blk < b.counts.len and b.counts[blk] < left) : (blk += 1) {
                left -= b.counts[blk];
                at = (blk + 1) * block_size;
            }
        }
        while (at < end) : (at += 1) {
            if (b.bytes[at] == '\n') {
                left -= 1;
                if (left == 0) return at + 1;
            }
        }
        return null;
    }
};

const Node = struct {
    /// Atomic: snapshots are taken and dropped on several threads.
    refs: std.atomic.Value(u32) = .init(1),
    height: u8,
    bytes: usize,
    /// Newlines in the subtree; `unknown` until its backings are counted,
    /// then cached here (the same answer whoever asks).
    newlines: std.atomic.Value(u64) = .init(unknown),
    left: ?*Node = null,
    right: ?*Node = null,
    /// A leaf's bytes: backing.bytes[start..][0..bytes].
    backing: ?*Backing = null,
    start: usize = 0,

    const unknown = std.math.maxInt(u64);

    fn isLeaf(n: *const Node) bool {
        return n.backing != null;
    }

    fn slice(n: *const Node) []const u8 {
        return n.backing.?.bytes[n.start..][0..n.bytes];
    }
};

pub const Rope = struct {
    gpa: std.mem.Allocator,
    /// Null for an empty text.
    root: ?*Node,

    /// A rope holding a copy of `text`.
    pub fn init(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Rope {
        if (text.len == 0) return .{ .gpa = gpa, .root = null };
        const b = try Backing.initOwned(gpa, text);
        defer b.release(gpa);
        return .{ .gpa = gpa, .root = try leaf(gpa, b, 0, text.len) };
    }

    pub const Counting = union(enum) {
        /// On a background thread: the rope is usable at once. `Done`,
        /// if any, is called from that thread once the count is in (not
        /// when cancelled): swala wakes its frame loop with it.
        background: ?Done,
        /// Before returning (tests, small files).
        now,
        /// Not at all: as if the count never finished (tests).
        never,
    };

    /// A call from the counting thread: `call(ctx)`.
    pub const Done = struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque) void };

    pub const FileError = error{ OutOfMemory, FileTooBig, ReadFailed } || std.Io.File.StatError ||
        std.posix.MMapError || std.Thread.SpawnError;

    /// A rope over `file`'s contents, mapped read-only: nothing is read
    /// until looked at. The file can be closed after; the mapping stays.
    pub fn fromFile(gpa: std.mem.Allocator, io: std.Io, file: std.Io.File, counting: Counting) FileError!Rope {
        const stat = try file.stat(io);
        const size = std.math.cast(usize, stat.size) orelse return error.FileTooBig;
        if (size == 0) return .{ .gpa = gpa, .root = null };
        if (builtin.os.tag == .windows) return readWhole(gpa, io, file, size);
        const mapping = mapped.map(file.handle, size) catch |err| switch (err) {
            error.TooManyMappings => return readWhole(gpa, io, file, size),
            else => |e| return e,
        };
        const b = Backing.create(gpa, mapping.bytes) catch |err| {
            mapping.unmap();
            return err;
        };
        b.mapping = mapping;
        defer b.release(gpa);
        switch (counting) {
            .now => b.count(),
            .never => {},
            .background => |done| {
                b.done = done;
                b.thread = try std.Thread.spawn(.{}, Backing.count, .{b});
            },
        }
        return .{ .gpa = gpa, .root = try leaf(gpa, b, 0, size) };
    }

    // ponytail: no mapping on Windows yet (CreateFileMapping); the file
    // is read whole.
    fn readWhole(gpa: std.mem.Allocator, io: std.Io, file: std.Io.File, size: usize) FileError!Rope {
        const text = try gpa.alloc(u8, size);
        defer gpa.free(text);
        var reader = file.reader(io, &.{});
        reader.interface.readSliceAll(text) catch return error.ReadFailed;
        return init(gpa, text);
    }

    /// Whether a file this rope maps was found truncated by another
    /// program: bytes past its new end read as NULs.
    pub fn truncated(r: *const Rope) bool {
        var stack: [96]*const Node = undefined; // AVL height bound for any size
        var top: usize = 0;
        if (r.root) |n| {
            stack[0] = n;
            top = 1;
        }
        while (top > 0) {
            top -= 1;
            const n = stack[top];
            if (n.isLeaf()) {
                if (n.backing.?.mapping) |m| if (m.truncated()) return true;
                continue;
            }
            stack[top] = n.left.?;
            stack[top + 1] = n.right.?;
            top += 2;
        }
        return false;
    }

    pub fn deinit(r: *Rope) void {
        if (r.root) |n| release(r.gpa, n);
        r.* = undefined;
    }

    /// The same text, sharing everything: a snapshot.
    pub fn clone(r: *const Rope) Rope {
        if (r.root) |n| _ = n.refs.fetchAdd(1, .monotonic);
        return r.*;
    }

    /// Length in bytes.
    pub fn len(r: *const Rope) usize {
        return if (r.root) |n| n.bytes else 0;
    }

    /// Whether every newline is counted: the line-number queries answer.
    pub fn linesKnown(r: *const Rope) bool {
        return r.root == null or newlines(r.root.?) != null;
    }

    /// Number of lines (newlines + 1); null until counted.
    pub fn lineCount(r: *const Rope) ?usize {
        const n = r.root orelse return 1;
        return @intCast((newlines(n) orelse return null) + 1);
    }

    /// The leaf holding `offset` (< `len`): its bytes and where they start.
    pub fn leafAt(r: *const Rope, offset: usize) struct { []const u8, usize } {
        const n, const base = r.leafNodeAt(offset);
        return .{ n.slice(), base };
    }

    /// The leaf node holding `offset` (< `len`), and where it starts.
    fn leafNodeAt(r: *const Rope, offset: usize) struct { *const Node, usize } {
        var n: *const Node = r.root.?;
        var base: usize = 0;
        while (!n.isLeaf()) {
            const l = n.left.?;
            if (offset - base < l.bytes) {
                n = l;
            } else {
                base += l.bytes;
                n = n.right.?;
            }
        }
        return .{ n, base };
    }

    /// The byte at `offset` (< `len`).
    pub fn byteAt(r: *const Rope, offset: usize) u8 {
        const bytes, const start = r.leafAt(offset);
        return bytes[offset - start];
    }

    /// Copies the bytes from `from` into `out`, as many as fit or the
    /// text has; returns the part of `out` filled.
    pub fn copy(r: *const Rope, from: usize, out: []u8) []u8 {
        var n: usize = 0;
        while (n < out.len and from + n < r.len()) {
            const bytes, const start = r.leafAt(from + n);
            const part = bytes[from + n - start ..];
            const k = @min(part.len, out.len - n);
            @memcpy(out[n..][0..k], part[0..k]);
            n += k;
        }
        return out[0..n];
    }

    /// The bytes `from`..`to`, in a new allocation.
    pub fn dupe(r: *const Rope, gpa: std.mem.Allocator, from: usize, to: usize) error{OutOfMemory}![]u8 {
        std.debug.assert(from <= to and to <= r.len());
        const out = try gpa.alloc(u8, to - from);
        _ = r.copy(from, out);
        return out;
    }

    /// Start of the line `offset` is on: after the '\n' before it.
    pub fn lineStartAt(r: *const Rope, offset: usize) usize {
        var at = @min(offset, r.len());
        while (at > 0) {
            const n, const base = r.leafNodeAt(at - 1);
            const b = n.backing.?;
            if (b.prevNewline(n.start, n.start + (at - base))) |i| return base + (i - n.start) + 1;
            at = base;
        }
        return 0;
    }

    /// Start of the line after `offset`'s; null on the last line.
    pub fn nextLineStart(r: *const Rope, offset: usize) ?usize {
        return r.nextLineStartBefore(offset, r.len());
    }

    /// Start of the line after `offset`'s if its newline is before
    /// `limit`; null otherwise (the search reads no further).
    pub fn nextLineStartBefore(r: *const Rope, offset: usize, limit: usize) ?usize {
        var at = offset;
        while (at < @min(limit, r.len())) {
            const n, const base = r.leafNodeAt(at);
            const b = n.backing.?;
            const to = @min(n.bytes, limit - base);
            if (b.nextNewline(n.start + (at - base), n.start + to)) |i| return base + (i - n.start) + 1;
            at = base + n.bytes;
        }
        return null;
    }

    /// End of the line `offset` is on: before its "\n" or "\r\n", or `len`.
    pub fn lineEndAt(r: *const Rope, offset: usize) usize {
        const next = r.nextLineStart(offset) orelse return r.len();
        var end = next - 1;
        // A '\r' before the '\n' is on this line (it isn't a '\n').
        if (end > 0 and r.byteAt(end - 1) == '\r') end -= 1;
        return end;
    }

    /// Offset where `line` (0-based) starts, `len` past the last line;
    /// null until counted.
    pub fn lineStart(r: *const Rope, line: usize) ?usize {
        if (line == 0) return 0;
        const total = r.lineCount() orelse return null;
        if (line >= total) return r.len();
        // Walk down to the line-th newline; the start is just after it.
        var n = r.root.?;
        var k: u64 = line;
        var base: usize = 0;
        while (!n.isLeaf()) {
            const l = n.left.?;
            const in_left = newlines(l).?;
            if (k <= in_left) {
                n = l;
            } else {
                k -= in_left;
                base += l.bytes;
                n = n.right.?;
            }
        }
        const after = n.backing.?.afterNewline(n.start, n.start + n.bytes, k) orelse return r.len();
        return base + after - n.start;
    }

    /// Offset where `line`'s text ends (before "\n" or "\r\n"); null until
    /// counted.
    pub fn lineEnd(r: *const Rope, line: usize) ?usize {
        return r.lineEndAt(r.lineStart(line) orelse return null);
    }

    /// The line `offset` is on (an offset at a '\n' is on the line it
    /// ends); null until counted.
    pub fn lineOf(r: *const Rope, offset: usize) ?usize {
        var n = r.root orelse return 0;
        const at = @min(offset, r.len());
        var lines: u64 = 0;
        var base: usize = 0;
        while (!n.isLeaf()) {
            const l = n.left.?;
            if (at - base < l.bytes) {
                n = l;
            } else {
                lines += newlines(l) orelse return null;
                base += l.bytes;
                n = n.right.?;
            }
        }
        lines += n.backing.?.newlinesIn(n.start, @min(at - base, n.bytes)) orelse return null;
        return @intCast(lines);
    }

    /// A new rope with `from`..`to` replaced by `text`, sharing all but the
    /// O(log n) nodes on the edit's path with `r`, which is unchanged.
    /// Allocates with `r`'s allocator: shared nodes are freed by whichever
    /// rope lets go of them last.
    pub fn replace(r: *const Rope, from: usize, to: usize, text: []const u8) error{OutOfMemory}!Rope {
        const gpa = r.gpa;
        std.debug.assert(from <= to and to <= r.len());
        const head, const rest = try split(gpa, r.root, from);
        defer if (rest) |n| release(gpa, n);
        defer if (head) |n| release(gpa, n);
        _, const tail = try splitDrop(gpa, rest, to - from);
        defer if (tail) |n| release(gpa, n);
        var middle: ?*Node = null;
        defer if (middle) |n| release(gpa, n);
        if (text.len > 0) {
            const b = try Backing.initOwned(gpa, text);
            defer b.release(gpa);
            middle = try leaf(gpa, b, 0, text.len);
        }
        const left = try join(gpa, head, middle);
        defer if (left) |n| release(gpa, n);
        return .{ .gpa = gpa, .root = try join(gpa, left, tail) };
    }

    pub const SaveError = std.Io.Dir.CreateFileAtomicError || std.Io.File.Writer.Error || std.Io.File.SyncError ||
        std.Io.File.SetPermissionsError || std.Io.File.StatError || std.Io.Dir.StatFileError ||
        std.Io.File.Atomic.ReplaceError;

    pub const SaveOptions = struct {
        /// The new file's permissions (the old file's, to keep them);
        /// null: the defaults, less the umask.
        permissions: ?std.Io.File.Permissions = null,
    };

    /// Writes the text to `sub_path` in `dir`: into a new temp file beside
    /// it, leaf by leaf (nothing is copied whole), then renamed over it.
    /// A crash or full disk midway leaves the old file as it was, and a
    /// rope mapping the old file keeps reading it (the renamed-over file
    /// lives on while mapped).
    /// Returns the new file's stat (taken before the rename, so a save
    /// that returns has nothing left to fail).
    // ponytail: saving through a symlink replaces the link with a file,
    // hard links keep the old text, and the new file belongs to whoever
    // saved it.
    pub fn save(r: *const Rope, io: std.Io, dir: std.Io.Dir, sub_path: []const u8, options: SaveOptions) SaveError!std.Io.File.Stat {
        var pending = try r.write(io, dir, sub_path, options);
        defer pending.deinit(io);
        return pending.replace(io);
    }

    /// A save written and synced to its temp file, not yet in place:
    /// `replace` renames it over the file, `deinit` without it removes it.
    pub const Pending = struct {
        file: std.Io.File.Atomic,
        dir: std.Io.Dir,
        sub_path: []const u8,
        /// The temp file's stat, when it can be had (not on Windows).
        stat: ?std.Io.File.Stat,

        /// Renames the temp file over the file; returns the new file's
        /// stat.
        pub fn replace(p: *Pending, io: std.Io) SaveError!std.Io.File.Stat {
            try p.file.replace(io);
            return p.stat orelse try p.dir.statFile(io, p.sub_path, .{});
        }

        pub fn deinit(p: *Pending, io: std.Io) void {
            p.file.deinit(io);
        }
    };

    /// The first half of `save`: the text written and synced into a temp
    /// file beside `sub_path`, for the caller to check the file once more
    /// before `Pending.replace`. `sub_path` must outlive the result.
    pub fn write(r: *const Rope, io: std.Io, dir: std.Io.Dir, sub_path: []const u8, options: SaveOptions) SaveError!Pending {
        var file = try dir.createFileAtomic(io, sub_path, .{ .replace = true });
        errdefer file.deinit(io);
        // Through a buffer, not straight from the mapping: a page another
        // program truncated away faults in our own read (mapped.zig turns
        // it into zeros), where in write(2) it would be EFAULT.
        var buf: [64 << 10]u8 = undefined;
        var at: usize = 0;
        while (at < r.len()) {
            const part = r.copy(at, &buf);
            try file.file.writeStreamingAll(io, part);
            at += part.len;
        }
        // On disk before the rename: otherwise a power loss right after
        // can leave the new name on an empty file (XFS, ext4 without
        // auto_da_alloc).
        if (options.permissions) |p| try file.file.setPermissions(io, p);
        try file.file.sync(io);
        // Windows opens the temp file write-only, which can't be asked
        // for its stat: ask the path once it is in place.
        // ponytail: there, a stat failing after the rename reports a
        // failed save of a file that was saved.
        const stat: ?std.Io.File.Stat = file.file.stat(io) catch |err| switch (err) {
            error.AccessDenied => null,
            else => |e| return e,
        };
        return .{ .file = file, .dir = dir, .sub_path = sub_path, .stat = stat };
    }
};

/// Newlines under `n`, cached; null until every backing under it is counted.
fn newlines(n: *Node) ?u64 {
    const cached = n.newlines.load(.monotonic);
    if (cached != Node.unknown) return cached;
    const count = if (n.isLeaf())
        n.backing.?.newlinesIn(n.start, n.bytes) orelse return null
    else
        (newlines(n.left.?) orelse return null) + (newlines(n.right.?) orelse return null);
    n.newlines.store(count, .monotonic);
    return count;
}

fn release(gpa: std.mem.Allocator, n: *Node) void {
    if (n.refs.fetchSub(1, .acq_rel) > 1) return;
    if (n.backing) |b| b.release(gpa);
    if (n.left) |l| release(gpa, l);
    if (n.right) |r| release(gpa, r);
    gpa.destroy(n);
}

fn retain(n: ?*Node) ?*Node {
    if (n) |x| _ = x.refs.fetchAdd(1, .monotonic);
    return n;
}

fn height(n: ?*Node) u8 {
    return if (n) |x| x.height else 0;
}

/// A leaf over backing[start..][0..len]; retains the backing.
fn leaf(gpa: std.mem.Allocator, b: *Backing, start: usize, len: usize) error{OutOfMemory}!*Node {
    const n = try gpa.create(Node);
    _ = b.refs.fetchAdd(1, .monotonic);
    n.* = .{ .height = 1, .bytes = len, .backing = b, .start = start };
    return n;
}

/// An inner node over `l` and `r` (both non-null), retaining them.
fn node(gpa: std.mem.Allocator, l: *Node, r: *Node) error{OutOfMemory}!*Node {
    const n = try gpa.create(Node);
    n.* = .{ .height = @max(l.height, r.height) + 1, .bytes = l.bytes + r.bytes, .left = l, .right = r };
    _ = l.refs.fetchAdd(1, .monotonic);
    _ = r.refs.fetchAdd(1, .monotonic);
    return n;
}

/// `node`, rebalanced when the sides' heights differ by 2 (one rotation
/// or two, AVL). Children are retained, not taken.
fn balanced(gpa: std.mem.Allocator, l: *Node, r: *Node) error{OutOfMemory}!*Node {
    if (l.height > r.height + 1) {
        const ll = l.left.?;
        const lr = l.right.?;
        if (ll.height >= lr.height) {
            const inner = try node(gpa, lr, r);
            defer release(gpa, inner);
            return node(gpa, ll, inner);
        }
        const a = try node(gpa, ll, lr.left.?);
        defer release(gpa, a);
        const b = try node(gpa, lr.right.?, r);
        defer release(gpa, b);
        return node(gpa, a, b);
    }
    if (r.height > l.height + 1) {
        const rl = r.left.?;
        const rr = r.right.?;
        if (rr.height >= rl.height) {
            const inner = try node(gpa, l, rl);
            defer release(gpa, inner);
            return node(gpa, inner, rr);
        }
        const a = try node(gpa, l, rl.left.?);
        defer release(gpa, a);
        const b = try node(gpa, rl.right.?, rr);
        defer release(gpa, b);
        return node(gpa, a, b);
    }
    return node(gpa, l, r);
}

/// The concatenation of `a` and `b` (borrowed); a new reference.
fn join(gpa: std.mem.Allocator, a: ?*Node, b: ?*Node) error{OutOfMemory}!?*Node {
    const l = a orelse return retain(b);
    const r = b orelse return retain(a);
    // Two small owned leaves become one, so typing doesn't grow a leaf
    // per key.
    if (l.isLeaf() and r.isLeaf() and l.backing.?.owned != null and r.backing.?.owned != null and
        l.bytes + r.bytes <= small_leaf)
    {
        const text = try std.mem.concat(gpa, u8, &.{ l.slice(), r.slice() });
        defer gpa.free(text);
        const bk = try Backing.initOwned(gpa, text);
        defer bk.release(gpa);
        return try leaf(gpa, bk, 0, text.len);
    }
    if (l.height > r.height + 1) {
        const right = (try join(gpa, l.right, r)).?;
        defer release(gpa, right);
        return try balanced(gpa, l.left.?, right);
    }
    if (r.height > l.height + 1) {
        const left = (try join(gpa, l, r.left)).?;
        defer release(gpa, left);
        return try balanced(gpa, left, r.right.?);
    }
    return try node(gpa, l, r);
}

/// `n` (borrowed) cut at `at`: two new references (null for empty sides).
fn split(gpa: std.mem.Allocator, n: ?*Node, at: usize) error{OutOfMemory}!struct { ?*Node, ?*Node } {
    const x = n orelse return .{ null, null };
    if (at == 0) return .{ null, retain(x) };
    if (at >= x.bytes) return .{ retain(x), null };
    if (x.isLeaf()) {
        const a = try leaf(gpa, x.backing.?, x.start, at);
        errdefer release(gpa, a);
        return .{ a, try leaf(gpa, x.backing.?, x.start + at, x.bytes - at) };
    }
    const l = x.left.?;
    if (at < l.bytes) {
        const a, const b = try split(gpa, l, at);
        errdefer if (a) |p| release(gpa, p);
        defer if (b) |p| release(gpa, p);
        return .{ a, try join(gpa, b, x.right) };
    }
    const a, const b = try split(gpa, x.right, at - l.bytes);
    errdefer if (b) |p| release(gpa, p);
    defer if (a) |p| release(gpa, p);
    return .{ try join(gpa, l, a), b };
}

/// `split`, dropping the first part.
fn splitDrop(gpa: std.mem.Allocator, n: ?*Node, at: usize) error{OutOfMemory}!struct { void, ?*Node } {
    const a, const b = try split(gpa, n, at);
    if (a) |p| release(gpa, p);
    return .{ {}, b };
}

/// Test-only: makes `r`'s newlines uncounted, as a mapped file's are
/// while its background count runs.
pub fn forgetCounts(r: *Rope) void {
    if (r.root) |n| forget(n);
}

fn forget(n: *Node) void {
    n.newlines.store(Node.unknown, .monotonic);
    if (n.backing) |b| b.counted.store(false, .release);
    if (n.left) |l| forget(l);
    if (n.right) |r| forget(r);
}

const testing = std.testing;

/// The rope's text, for comparing with a reference.
fn testText(r: *const Rope) ![]u8 {
    return r.dupe(testing.allocator, 0, r.len());
}

/// Checks the AVL shape and cached sums of every node.
fn expectValid(n: ?*Node) !void {
    const x = n orelse return;
    if (x.isLeaf()) {
        try testing.expectEqual(1, x.height);
        try testing.expect(x.bytes > 0);
        return;
    }
    try expectValid(x.left);
    try expectValid(x.right);
    try testing.expectEqual(x.left.?.bytes + x.right.?.bytes, x.bytes);
    try testing.expectEqual(@max(x.left.?.height, x.right.?.height) + 1, x.height);
    try testing.expect(@abs(@as(i16, x.left.?.height) - x.right.?.height) <= 1);
}

test "a rope holds its text; lines are counted" {
    var text: [5000]u8 = undefined;
    for (&text, 0..) |*c, i| c.* = if (i % 50 == 49) '\n' else 'a' + @as(u8, @intCast(i % 26));
    var r = try Rope.init(testing.allocator, &text);
    defer r.deinit();
    try testing.expectEqual(5000, r.len());
    try testing.expectEqual(101, r.lineCount());
    const got = try testText(&r);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, &text, got);

    var empty = try Rope.init(testing.allocator, "");
    defer empty.deinit();
    try testing.expectEqual(0, empty.len());
    try testing.expectEqual(1, empty.lineCount());
    try testing.expectEqual(0, empty.lineStart(0));
    try testing.expectEqual(0, empty.lineEnd(0));
    try testing.expectEqual(0, empty.lineOf(0));
    try testing.expectEqual(0, empty.lineStartAt(0));
    try testing.expectEqual(null, empty.nextLineStart(0));
}

test "lines: starts, ends without \\r\\n, and the line of an offset" {
    var r = try Rope.init(testing.allocator, "ab\r\n\ncd\nlast");
    defer r.deinit();
    try testing.expectEqual(4, r.lineCount());
    for ([_]usize{ 0, 4, 5, 8 }, [_]usize{ 2, 4, 7, 12 }, 0..) |start, end, line| {
        try testing.expectEqual(start, r.lineStart(line));
        try testing.expectEqual(end, r.lineEnd(line));
        try testing.expectEqual(start, r.lineStartAt(start));
        try testing.expectEqual(end, r.lineEndAt(start));
    }
    try testing.expectEqual(12, r.lineStart(4)); // past the last line
    for ([_]usize{ 0, 0, 0, 0, 1, 2, 2, 2, 3, 3, 3, 3, 3 }, 0..) |line, offset| {
        try testing.expectEqual(line, r.lineOf(offset));
    }
    try testing.expectEqual(4, r.nextLineStart(0));
    try testing.expectEqual(5, r.nextLineStart(4));
    try testing.expectEqual(null, r.nextLineStart(9));
}

test "replace returns a new rope and leaves the old one as it was" {
    var r = try Rope.init(testing.allocator, "hello world");
    defer r.deinit();
    var r2 = try r.replace(6, 11, "rope\nlines");
    defer r2.deinit();
    const a = try testText(&r);
    defer testing.allocator.free(a);
    const b = try testText(&r2);
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("hello world", a);
    try testing.expectEqualStrings("hello rope\nlines", b);
    try testing.expectEqual(2, r2.lineCount());
    try testing.expectEqual(11, r2.lineStart(1));
}

test "an edit shares what it doesn't touch, and builds O(log n) nodes" {
    var r = try Rope.init(testing.allocator, "");
    defer r.deinit();
    // 2000 separate edits make a tree of many leaves.
    var big: [2000]u8 = undefined;
    @memset(&big, 'x');
    for (0..64) |i| {
        const next = try r.replace(r.len(), r.len(), big[0 .. 1500 + i]);
        r.deinit();
        r = next;
    }
    try expectValid(r.root);
    var snap = r.clone();
    defer snap.deinit();
    var r2 = try r.replace(50_000, 50_001, "y");
    defer r2.deinit();
    try expectValid(r2.root);
    // Nodes of r2 that aren't r's: those on the edit's path.
    var fresh: usize = 0;
    try countFresh(r2.root.?, r.root.?, &fresh);
    try testing.expect(fresh <= 4 * r.root.?.height);
    try testing.expectEqual('y', r2.byteAt(50_000));
    try testing.expectEqual('x', snap.byteAt(50_000));
}

fn countFresh(n: *Node, old: *Node, fresh: *usize) !void {
    if (isIn(n, old)) return;
    fresh.* += 1;
    if (n.left) |l| try countFresh(l, old, fresh);
    if (n.right) |r| try countFresh(r, old, fresh);
}

fn isIn(n: *Node, tree: *Node) bool {
    if (n == tree) return true;
    if (tree.left) |l| if (isIn(n, l)) return true;
    if (tree.right) |r| if (isIn(n, r)) return true;
    return false;
}

test "typing one byte at a time doesn't leave one leaf per byte" {
    var r = try Rope.init(testing.allocator, "");
    defer r.deinit();
    for (0..3000) |i| {
        const next = try r.replace(i, i, "k");
        r.deinit();
        r = next;
    }
    var leaves: usize = 0;
    countLeaves(r.root.?, &leaves);
    try testing.expect(leaves <= 3000 / (small_leaf / 2));
}

fn countLeaves(n: *Node, out: *usize) void {
    if (n.isLeaf()) {
        out.* += 1;
        return;
    }
    countLeaves(n.left.?, out);
    countLeaves(n.right.?, out);
}

test "random edits agree with a plain byte array" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    var r = try Rope.init(testing.allocator, "");
    defer r.deinit();
    var insert: [3000]u8 = undefined;
    for (0..400) |_| {
        const from = rand.uintAtMost(usize, want.items.len);
        const to = from + rand.uintAtMost(usize, @min(want.items.len - from, 2500));
        const n = rand.uintAtMost(usize, if (rand.boolean()) 5 else insert.len);
        for (insert[0..n]) |*c| c.* = if (rand.uintLessThan(u8, 10) == 0) '\n' else 'a' + rand.uintLessThan(u8, 26);
        try want.replaceRange(testing.allocator, from, to - from, insert[0..n]);
        const next = try r.replace(from, to, insert[0..n]);
        r.deinit();
        r = next;

        try expectValid(r.root);
        try testing.expectEqual(want.items.len, r.len());
        const lines = std.mem.count(u8, want.items, "\n") + 1;
        try testing.expectEqual(lines, r.lineCount());
        const line = rand.uintLessThan(usize, lines);
        var start: usize = 0;
        for (0..line) |_| start = std.mem.indexOfScalarPos(u8, want.items, start, '\n').? + 1;
        try testing.expectEqual(start, r.lineStart(line));
        try testing.expectEqual(line, r.lineOf(start));
        if (want.items.len > 0) {
            const at = rand.uintLessThan(usize, want.items.len);
            const want_start = if (std.mem.lastIndexOfScalar(u8, want.items[0..at], '\n')) |i| i + 1 else 0;
            try testing.expectEqual(want_start, r.lineStartAt(at));
        }
    }
    const got = try testText(&r);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, want.items, got);
}

test "running out of memory in replace leaks nothing and keeps the rope" {
    try std.testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator) !void {
            var r = try Rope.init(gpa, "one\ntwo\nthree\n");
            defer r.deinit();
            var r2 = try r.replace(4, 7, "2");
            defer r2.deinit();
            var r3 = try r2.replace(0, 0, "zero\n");
            defer r3.deinit();
            try testing.expectEqual(5, r3.lineCount());
        }
    }.f, .{});
}

/// A temp file holding `text`, opened for reading.
fn testFile(tmp: *std.testing.TmpDir, text: []const u8) !std.Io.File {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = text });
    return tmp.dir.openFile(testing.io, "f", .{});
}

test "a file is mapped, not read: one leaf over it, lines counted per block" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 3.5 blocks of lines, so counts cross block edges.
    const size = 3 * block_size + block_size / 2;
    const text = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(text);
    for (text, 0..) |*c, i| c.* = if (i % 97 == 96) '\n' else 'q';
    const file = try testFile(&tmp, text);
    var r = try Rope.fromFile(testing.allocator, testing.io, file, .now);
    defer r.deinit();
    file.close(testing.io);
    try testing.expect(r.root.?.isLeaf());
    try testing.expect(r.root.?.backing.?.mapping != null);
    try testing.expectEqual(size, r.len());
    try testing.expectEqual(std.mem.count(u8, text, "\n") + 1, r.lineCount());
    const line = 2 * block_size / 97 + 3; // in block 2
    try testing.expectEqual(line * 97, r.lineStart(line));
    try testing.expectEqual(line, r.lineOf(line * 97 + 5));
    // An edit in the middle shares the mapping on both sides.
    var r2 = try r.replace(block_size, block_size + 10, "EDIT\n");
    defer r2.deinit();
    try testing.expectEqual(std.mem.count(u8, text, "\n") + 1 - std.mem.count(u8, text[block_size..][0..10], "\n") + 1, r2.lineCount());
    try testing.expectEqual('E', r2.byteAt(block_size));
}

test "lines counted in the background: unknown, then known; local moves work before" {
    if (builtin.os.tag == .windows or builtin.single_threaded) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = "first\nsecond\r\nthird";
    const file = try testFile(&tmp, text);
    defer file.close(testing.io);
    var r = try Rope.fromFile(testing.allocator, testing.io, file, .{ .background = null });
    defer r.deinit();
    // Whether counted yet or not, the local queries answer.
    try testing.expectEqual(6, r.lineStartAt(9));
    try testing.expectEqual(12, r.lineEndAt(9));
    try testing.expectEqual(14, r.nextLineStart(9));
    r.root.?.backing.?.thread.?.join();
    r.root.?.backing.?.thread = null;
    try testing.expect(r.linesKnown());
    try testing.expectEqual(3, r.lineCount());
    try testing.expectEqual(2, r.lineOf(15));
}

test "the background count says when it's done (to wake the frame loop), once, with the count published" {
    if (builtin.os.tag == .windows or builtin.single_threaded) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try testFile(&tmp, "a\nb\nc");
    defer file.close(testing.io);
    const Seen = struct {
        calls: std.atomic.Value(u32) = .init(0),
        fn done(ctx: *anyopaque) void {
            const seen: *@This() = @ptrCast(@alignCast(ctx));
            _ = seen.calls.fetchAdd(1, .acq_rel);
        }
    };
    var seen: Seen = .{};
    var r = try Rope.fromFile(testing.allocator, testing.io, file, .{ .background = .{ .ctx = &seen, .call = Seen.done } });
    defer r.deinit();
    r.root.?.backing.?.thread.?.join();
    r.root.?.backing.?.thread = null;
    try testing.expectEqual(1, seen.calls.load(.acquire));
    try testing.expect(r.linesKnown());
}

test "lines unknown until counted" {
    // A backing not yet counted, as a mapped file is while its thread runs.
    var r = try Rope.init(testing.allocator, "a\nb");
    defer r.deinit();
    forgetCounts(&r);
    try testing.expect(!r.linesKnown());
    try testing.expectEqual(null, r.lineCount());
    try testing.expectEqual(null, r.lineStart(1));
    try testing.expectEqual(null, r.lineOf(2));
    try testing.expectEqual(2, r.lineStartAt(2));
    r.root.?.backing.?.counted.store(true, .release);
    try testing.expectEqual(2, r.lineCount());
}

test "save writes the text to a temp file and renames it over the original" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try testFile(&tmp, "one\ntwo\nthree\n");
    var r = try Rope.fromFile(testing.allocator, testing.io, file, .now);
    defer r.deinit();
    file.close(testing.io);
    var r2 = try r.replace(4, 7, "2");
    defer r2.deinit();
    _ = try r2.save(testing.io, tmp.dir, "f", .{});
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("one\n2\nthree\n", try tmp.dir.readFile(testing.io, "f", &buf));
    // The old mapping is of the replaced file, which lives on while
    // mapped: the ropes over it still read right.
    try testing.expectEqual('t', r.byteAt(4));
    try testing.expectEqual('t', r2.byteAt(6));
}

test "a multi-GB file opens with memory for its block counts only" {
    if (builtin.os.tag == .windows or builtin.single_threaded) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A sparse file: 3 GiB of zeros that take no disk, one line at the end.
    const size: u64 = 3 << 30;
    {
        const f = try tmp.dir.createFile(testing.io, "big", .{});
        defer f.close(testing.io);
        try f.setLength(testing.io, size);
        try f.writePositionalAll(testing.io, "\nlast line", size - 10);
    }
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    const file = try tmp.dir.openFile(testing.io, "big", .{});
    var r = try Rope.fromFile(counting.allocator(), testing.io, file, .{ .background = null });
    defer r.deinit(); // stops the count if still running
    file.close(testing.io);
    try testing.expectEqual(size, r.len());
    // Block counts: 3072 blocks × 12 bytes, plus a node and a backing.
    try testing.expect(counting.allocated_bytes < 64 << 10);
    // The end reads at once, whether or not the count is done.
    try testing.expectEqual(size - 9, r.lineStartAt(size - 1));
    var end: [9]u8 = undefined;
    try testing.expectEqualStrings("last line", r.copy(size - 9, &end));
    // An edit at the end shares the mapping: memory stays small.
    var r2 = try r.replace(size - 4, size, "LINE");
    defer r2.deinit();
    try testing.expect(counting.allocated_bytes < 64 << 10);
}

test "a file rewritten in place after counting gives wrong lines, never a read past the leaf" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try testFile(&tmp, "a\nb\nc\nd\n");
    var r = try Rope.fromFile(testing.allocator, testing.io, file, .now);
    defer r.deinit();
    file.close(testing.io);
    try testing.expectEqual(5, r.lineCount()); // cached
    // Another program overwrites it in place: the mapping shows it.
    const w = try tmp.dir.openFile(testing.io, "f", .{ .mode = .read_write });
    defer w.close(testing.io);
    try w.writePositionalAll(testing.io, "abcdefgh", 0);
    try testing.expect(r.lineStart(3).? <= r.len());
}

test "save keeps the permissions it is given" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try testFile(&tmp, "x");
    file.close(testing.io);
    try tmp.dir.setFilePermissions(testing.io, "f", .fromMode(0o640), .{});
    const before = try tmp.dir.statFile(testing.io, "f", .{});
    var r = try Rope.init(testing.allocator, "y");
    defer r.deinit();
    _ = try r.save(testing.io, tmp.dir, "f", .{ .permissions = before.permissions });
    const after = try tmp.dir.statFile(testing.io, "f", .{});
    try testing.expectEqual(0o640, after.permissions.toMode() & 0o777);
}

test "a file truncated by another program reads as NULs past its new end, never a crash" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // read whole there
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const size = 3 * block_size;
    {
        const f = try tmp.dir.createFile(testing.io, "f", .{});
        defer f.close(testing.io);
        try f.setLength(testing.io, size);
        try f.writePositionalAll(testing.io, "first\n", 0);
    }
    const file = try tmp.dir.openFile(testing.io, "f", .{});
    var r = try Rope.fromFile(testing.allocator, testing.io, file, .{ .background = null });
    defer r.deinit();
    file.close(testing.io);
    try testing.expect(!r.truncated());
    {
        const f = try tmp.dir.openFile(testing.io, "f", .{ .mode = .read_write });
        defer f.close(testing.io);
        try f.setLength(testing.io, 3); // "fir"
    }
    // Every byte, foreground; and the background count finishes.
    var buf: [4096]u8 = undefined;
    var at: usize = 0;
    while (at < r.len()) : (at += buf.len) _ = r.copy(at, &buf);
    try testing.expectEqualStrings("fir", r.copy(0, buf[0..3]));
    if (mapped.faults) try testing.expectEqual(0, r.copy(size - 1, buf[0..1])[0]);
    while (r.lineCount() == null) try std.Thread.yield();
    if (mapped.faults) try testing.expect(r.truncated());
}

test "saving a file truncated by another program writes NULs for what's gone, never a crash" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // read whole there
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const size = 3 * block_size;
    {
        const f = try tmp.dir.createFile(testing.io, "f", .{});
        defer f.close(testing.io);
        try f.setLength(testing.io, size);
        try f.writePositionalAll(testing.io, "abc", 0);
    }
    const file = try tmp.dir.openFile(testing.io, "f", .{});
    var r = try Rope.fromFile(testing.allocator, testing.io, file, .now);
    defer r.deinit();
    file.close(testing.io);
    {
        const f = try tmp.dir.openFile(testing.io, "f", .{ .mode = .read_write });
        defer f.close(testing.io);
        try f.setLength(testing.io, 3);
    }
    _ = try r.save(testing.io, tmp.dir, "g", .{});
    const st = try tmp.dir.statFile(testing.io, "g", .{});
    try testing.expectEqual(size, st.size);
    if (mapped.faults) try testing.expect(r.truncated());
}

test "once counted, line scans skip blocks without newlines" {
    const text = try testing.allocator.alloc(u8, 3 * block_size);
    defer testing.allocator.free(text);
    @memset(text, 'x');
    text[block_size + 5] = '\n'; // in block 1
    text[2 * block_size + 7] = '\n'; // in block 2
    var r = try Rope.init(testing.allocator, text);
    defer r.deinit();
    // Pretend block 1 was counted without its newline: a scan that trusts
    // the counts never looks at its bytes.
    r.root.?.backing.?.counts[1] = 0;
    try testing.expectEqual(2 * block_size + 8, r.nextLineStart(0));
    try testing.expectEqual(2 * block_size + 8, r.lineStartAt(3 * block_size - 1));
    try testing.expectEqual(0, r.lineStartAt(2 * block_size)); // block 1 skipped back to the start
    try testing.expectEqual(2 * block_size + 7, r.lineEndAt(10));
}

test "snapshots are taken and dropped from several threads at once" {
    // Background parsing (#254) drops snapshots on its own thread while
    // the UI thread takes and drops others: the shared counts must not
    // lose a change (a leak, or a node freed while still in use).
    var r = try Rope.init(testing.allocator, "shared text");
    defer r.deinit();
    const Churn = struct {
        fn run(rope: *const Rope) void {
            for (0..20_000) |_| {
                var a = rope.clone();
                var b = a.clone();
                a.deinit();
                b.deinit();
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Churn.run, .{&r});
    for (threads) |t| t.join();
    try testing.expectEqual(@as(u32, 1), r.root.?.refs.load(.monotonic));
}
