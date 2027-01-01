// SPDX-License-Identifier: MIT

//! `zui.media.Source` (#1099): media's bytes at an offset, from wherever they live, so a reader can take a
//! two-hour film or a 4 GiB document without holding it whole. `memory` is a slice (what every reader takes
//! today, through `bytes`); `file` a local file read with positional reads into a block cache of a fixed
//! budget, the least recently used block given up first, or (`File.Options.map`, an app's own files only) mapped
//! whole: another program truncating a mapped file raises SIGBUS in whoever reads it, so untrusted files are
//! always read, never mapped.
//!
//! A file's length is its size when opened. One that shrinks since reads `Changed` where a read reaches the file
//! and finds its bytes gone, never past them; blocks read before it shrank stay in the cache and read as they
//! were (the file as it was, not a torn mix: checking every read would cost a stat a read). One that grows reads
//! no further than that length. Reads past the length give what's there (0 at or
//! after it). `Pending` is for sources whose bytes come later (HTTP, #1102): a reader that gets it asks again once
//! it's woken.
//!
//! A `File` is read from one thread at a time (a decoder's job): its cache has no lock.
//! ponytail: a file replaced under the same size isn't noticed (no stat per read); growth not followed (a file
//! still being written is read to its size when opened).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const ReadError = error{
    /// Not here yet: asked for, to be read again once the source says so.
    Pending,
    /// The file couldn't be read (an I/O error).
    Unreadable,
    /// The file shrank since it was opened: its bytes at this offset are gone.
    Changed,
    /// No memory for the cache's blocks.
    OutOfMemory,
};

/// Media's bytes at an offset.
pub const Source = union(enum) {
    memory: []const u8,
    file: *File,

    /// Its length in bytes; null for a live stream, which has none.
    pub fn len(s: Source) ?u64 {
        return switch (s) {
            .memory => |m| m.len,
            .file => |f| f.size,
        };
    }

    /// Bytes at `offset` into `buf`: how many, fewer only at the end (0 at or past it).
    pub fn read(s: Source, offset: u64, buf: []u8) ReadError!usize {
        return switch (s) {
            .memory => |m| {
                if (offset >= m.len) return 0;
                const n = @min(buf.len, m.len - offset);
                @memcpy(buf[0..n], m[@intCast(offset)..][0..n]);
                return n;
            },
            .file => |f| f.read(offset, buf),
        };
    }

    /// Asks for `n` bytes at `offset` ahead of reading them: a hint, nothing fails.
    // ponytail: nothing to do for memory and local files (their reads are synchronous); HTTP's (#1102) starts its
    // requests here.
    pub fn prefetch(s: Source, offset: u64, n: u64) void {
        _ = s;
        _ = offset;
        _ = n;
    }

    /// The whole of it as one slice, when it is one (memory, a mapped file): what readers that can't stream yet
    /// take. Null otherwise.
    pub fn bytes(s: Source) ?[]const u8 {
        return switch (s) {
            .memory => |m| m,
            .file => |f| if (f.map) |m| m.memory[0..@intCast(f.size)] else null,
        };
    }
};

/// A local file, read through a block cache or mapped.
pub const File = struct {
    gpa: std.mem.Allocator,
    io: Io,
    file: Io.File,
    /// Its size when opened: the source's length.
    size: u64,
    block_size: u32,
    blocks: []Block,
    /// Each block's memory, `block_size` a block, made as a block is first filled.
    memory: []u8 = &.{},
    tick: u64 = 0,
    map: ?Io.File.MemoryMap = null,
    /// Positional reads made: what a test counts.
    reads: u64 = 0,

    const Block = struct {
        /// Which block of the file it holds; null: none yet.
        index: ?u64 = null,
        /// Its bytes held (the last block's fewer).
        filled: usize = 0,
        used: u64 = 0,
    };

    pub const Options = struct {
        /// A block's bytes: what one positional read takes.
        block_size: u32 = 64 << 10,
        /// The cache's bytes at most (at least one block).
        budget: usize = 4 << 20,
        /// Mapped whole instead of read: only for the app's own files (another program truncating a mapped file
        /// raises SIGBUS). No mapping to be had: read as usual.
        map: bool = false,
    };

    pub const OpenError = error{ FileNotFound, NotAFile, Unreadable, OutOfMemory };

    /// `path` (within `dir`) opened for reading: regular files only (a FIFO never waited on, on Linux), freed
    /// by `close`.
    pub fn open(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8, opts: Options) OpenError!*File {
        const file = try openRegular(io, dir, path);
        errdefer file.close(io);
        const st = file.stat(io) catch return error.Unreadable;
        if (st.kind != .file) return error.NotAFile;
        const block_size = @max(opts.block_size, 512);
        const count: usize = @max(1, opts.budget / block_size);
        const f = try gpa.create(File);
        errdefer gpa.destroy(f);
        f.* = .{ .gpa = gpa, .io = io, .file = file, .size = st.size, .block_size = block_size, .blocks = &.{} };
        if (opts.map and st.size > 0 and st.size <= std.math.maxInt(usize)) {
            f.map = Io.File.MemoryMap.create(io, file, .{
                .len = @intCast(st.size),
                .protection = .{ .read = true, .write = false },
                .populate = false,
            }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (f.map != null) return f;
        }
        f.blocks = try gpa.alloc(Block, count);
        @memset(f.blocks, .{});
        return f;
    }

    /// Lets go of the file, its cache or its mapping.
    pub fn close(f: *File) void {
        if (f.map) |*m| m.destroy(f.io);
        f.gpa.free(f.memory);
        f.gpa.free(f.blocks);
        f.file.close(f.io);
        f.gpa.destroy(f);
    }

    /// The cache's bytes held now (what the budget bounds).
    pub fn held(f: *const File) usize {
        return f.memory.len;
    }

    fn read(f: *File, offset: u64, buf: []u8) ReadError!usize {
        if (offset >= f.size) return 0;
        const want: usize = @intCast(@min(buf.len, f.size - offset));
        if (f.map) |m| {
            @memcpy(buf[0..want], m.memory[@intCast(offset)..][0..want]);
            return want;
        }
        var done: usize = 0;
        while (done < want) {
            const at = offset + done;
            const index = at / f.block_size;
            const within: usize = @intCast(at % f.block_size);
            const b = try f.block(index);
            const have = f.memory[b * f.block_size ..][0..f.blocks[b].filled];
            if (within >= have.len) {
                // Short since it shrank: forgotten, so a later read looks at the file again.
                f.blocks[b].index = null;
                return error.Changed;
            }
            const n = @min(want - done, have.len - within);
            @memcpy(buf[done..][0..n], have[within..][0..n]);
            done += n;
        }
        return want;
    }

    /// The slot holding block `index`, read now when no slot does (the least recently used one given up).
    fn block(f: *File, index: u64) ReadError!usize {
        f.tick += 1;
        // The slot to fill: an empty one, else the least recently used.
        var oldest: usize = 0;
        for (f.blocks, 0..) |*b, i| {
            if (b.index == index) {
                b.used = f.tick;
                return i;
            }
            const o = &f.blocks[oldest];
            if (o.index != null and (b.index == null or b.used < o.used)) oldest = i;
        }
        // Memory made once, as the first block is read: a file never read holds none.
        if (f.memory.len == 0) f.memory = try f.gpa.alloc(u8, f.blocks.len * f.block_size);
        const slot = &f.blocks[oldest];
        slot.index = null;
        const start = index * f.block_size;
        // To the file's end at most: the last block holds fewer.
        const into = f.memory[oldest * f.block_size ..][0..f.block_size];
        f.reads += 1;
        const n = f.file.readPositionalAll(f.io, into, start) catch return error.Unreadable;
        // Fewer than its size said: it shrank (a later read there `Changed`).
        slot.* = .{ .index = index, .filled = n, .used = f.tick };
        return oldest;
    }
};

/// A regular file opened for reading. On Linux without blocking on a FIFO (opened nonblocking, then checked and
/// set back to blocking); elsewhere looked at by name first.
// ponytail: off Linux a file swapped for a FIFO between the look and the open blocks the caller's thread.
fn openRegular(io: Io, dir: Io.Dir, path: []const u8) File.OpenError!Io.File {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var z: [std.fs.max_path_bytes:0]u8 = undefined;
        if (path.len == 0 or path.len >= z.len or std.mem.indexOfScalar(u8, path, 0) != null) return error.FileNotFound;
        @memcpy(z[0..path.len], path);
        z[path.len] = 0;
        const rc = linux.openat(dir.handle, &z, .{ .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOENT, .NOTDIR => return error.FileNotFound,
            .NOMEM => return error.OutOfMemory,
            else => return error.Unreadable,
        }
        const fd: linux.fd_t = @intCast(rc);
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS or !linux.S.ISREG(st.mode)) {
            _ = linux.close(fd);
            return error.NotAFile;
        }
        const fl = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(fl) != .SUCCESS or linux.errno(linux.fcntl(fd, linux.F.SETFL, fl & ~@as(usize, 1 << @bitOffsetOf(linux.O, "NONBLOCK")))) != .SUCCESS) {
            _ = linux.close(fd);
            return error.Unreadable;
        }
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }
    const st = dir.statFile(io, path, .{}) catch return error.FileNotFound;
    if (st.kind != .file) return error.NotAFile;
    return dir.openFile(io, path, .{}) catch error.Unreadable;
}

const testing = std.testing;

fn testBytes(buf: []u8) void {
    var x: u32 = 0x9e3779b9;
    for (buf) |*b| {
        x = x *% 1664525 +% 1013904223;
        b.* = @truncate(x >> 24);
    }
}

test "#1099: a memory source reads what it holds, short and then nothing at its end" {
    const s: Source = .{ .memory = "hello world" };
    try testing.expectEqual(@as(?u64, 11), s.len());
    var buf: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 5), try s.read(6, &buf));
    try testing.expectEqualStrings("world", buf[0..5]);
    try testing.expectEqual(@as(usize, 0), try s.read(11, &buf));
    try testing.expectEqual(@as(usize, 0), try s.read(std.math.maxInt(u64), &buf));
    try testing.expectEqualStrings("hello world", s.bytes().?);
}

test "#1099: a file source reads across every block boundary as the bytes are, within its budget" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var data: [5000]u8 = undefined;
    testBytes(&data);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = &data });
    const f = try File.open(testing.allocator, testing.io, tmp.dir, "f", .{ .block_size = 512, .budget = 2048 });
    defer f.close();
    const s: Source = .{ .file = f };
    try testing.expectEqual(@as(?u64, data.len), s.len());
    try testing.expect(s.bytes() == null);
    var buf: [1100]u8 = undefined;
    // Every offset around every block boundary, reads of several lengths.
    var b: usize = 0;
    while (b <= data.len) : (b += 512) {
        for ([_]usize{ 0, 1, 511, 512, 513, 1100 }) |n| {
            var at: usize = b -| 1;
            while (at <= @min(b + 1, data.len)) : (at += 1) {
                const got = try s.read(at, buf[0..n]);
                try testing.expectEqual(@min(n, data.len - at), got);
                try testing.expectEqualSlices(u8, data[at..][0..got], buf[0..got]);
                try testing.expect(f.held() <= 2048);
            }
        }
    }
    // Random reads, the cache's least recently used block given up.
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..500) |_| {
        const at = r.uintLessThan(usize, data.len + 10);
        const n = r.uintLessThan(usize, buf.len);
        const got = try s.read(at, buf[0..n]);
        const want = if (at >= data.len) 0 else @min(n, data.len - at);
        try testing.expectEqual(want, got);
        try testing.expectEqualSlices(u8, data[@min(at, data.len)..][0..got], buf[0..got]);
    }
    try testing.expectEqual(@as(usize, 2048), f.held());
}

test "#1099: blocks held are read once; the least recently used one goes first" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var data: [4096]u8 = undefined;
    testBytes(&data);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = &data });
    const f = try File.open(testing.allocator, testing.io, tmp.dir, "f", .{ .block_size = 1024, .budget = 2048 });
    defer f.close();
    const s: Source = .{ .file = f };
    var one: [1]u8 = undefined;
    _ = try s.read(0, &one); // block 0
    _ = try s.read(1024, &one); // block 1
    _ = try s.read(1, &one); // 0 again, held
    try testing.expectEqual(@as(u64, 2), f.reads);
    _ = try s.read(2048, &one); // block 2: block 1, the least recently used, goes
    _ = try s.read(2, &one); // 0 still held
    try testing.expectEqual(@as(u64, 3), f.reads);
    _ = try s.read(1025, &one); // 1 read again
    try testing.expectEqual(@as(u64, 4), f.reads);
}

test "#1099: a file that shrinks while read answers Changed where its bytes went; one that grows reads to its old size" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var data: [3000]u8 = undefined;
    testBytes(&data);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = &data });
    const f = try File.open(testing.allocator, testing.io, tmp.dir, "f", .{ .block_size = 1024, .budget = 1024 });
    defer f.close();
    const s: Source = .{ .file = f };
    var buf: [100]u8 = undefined;
    _ = try s.read(0, &buf);
    // Cut to 1500 bytes by another writer.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = data[0..1500] });
    try testing.expectEqual(@as(usize, 100), try s.read(1024, &buf)); // its second block, what's left of it
    try testing.expectError(error.Changed, s.read(1450, &buf)); // runs past what's left
    try testing.expectError(error.Changed, s.read(2100, &buf)); // its third block is gone
    // Grown past its size: read no further than the size it had.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = &(data ++ data) });
    try testing.expectEqual(@as(usize, 100), try s.read(2900, &buf));
    try testing.expectEqualSlices(u8, data[2900..], buf[0..100]);
    try testing.expectEqual(@as(usize, 0), try s.read(3000, &buf));
}

test "#1099: a mapped file is its bytes as one slice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var data: [10000]u8 = undefined;
    testBytes(&data);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = &data });
    const f = try File.open(testing.allocator, testing.io, tmp.dir, "f", .{ .map = true });
    defer f.close();
    const s: Source = .{ .file = f };
    if (f.map == null) return error.SkipZigTest; // no mapping on this Io
    try testing.expectEqualSlices(u8, &data, s.bytes().?);
    var buf: [10]u8 = undefined;
    try testing.expectEqual(@as(usize, 10), try s.read(9990, &buf));
    try testing.expectEqualSlices(u8, data[9990..], &buf);
    try testing.expectEqual(@as(usize, 0), f.held());
}

test "#1099: what isn't a regular file, or isn't there, isn't opened; out of memory leaks nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.FileNotFound, File.open(testing.allocator, testing.io, tmp.dir, "none", .{}));
    try tmp.dir.createDirPath(testing.io, "d");
    try testing.expectError(error.NotAFile, File.open(testing.allocator, testing.io, tmp.dir, "d", .{}));
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(tmp.dir.handle, "fifo", linux.S.IFIFO | 0o600, 0)));
        try testing.expectError(error.NotAFile, File.open(testing.allocator, testing.io, tmp.dir, "fifo", .{}));
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "some bytes" });
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, dir: Io.Dir) !void {
            const f = try File.open(gpa, testing.io, dir, "f", .{ .block_size = 512, .budget = 1024 });
            defer f.close();
            var buf: [4]u8 = undefined;
            // No memory for the cache: the read fails, never a crash.
            _ = try (Source{ .file = f }).read(2, &buf);
            try testing.expectEqualStrings("me b", &buf);
        }
    }.run, .{tmp.dir});
}
