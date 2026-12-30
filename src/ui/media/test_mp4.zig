// SPDX-License-Identifier: MIT

//! Test-only (#983): MP4 files written from samples, for `mp4.zig`'s and `video.zig`'s tests: an `ftyp`, an `mdat`
//! of every track's chunks in turn, then the `moov` with each track's sample tables (ISO/IEC 14496-12 § 8.6–8.7),
//! in the variants a reader must take alike: 32- or 64-bit chunk offsets, full or compact sizes, chunks of any
//! number of samples, composition offsets, sync samples, an edit list.

const std = @import("std");

/// A sample to write: its bytes, duration, offset and whether it's a sync sample.
pub const Sample = struct {
    data: []const u8,
    /// Until the next sample, media units.
    duration: u32,
    /// Composition offset, media units.
    offset: i32 = 0,
    key: bool = true,
};

/// An edit list: an empty edit's delay and the media edit's start.
pub const Edit = struct {
    /// An empty edit first, movie units (1000 a second); 0 none.
    delay: u32 = 0,
    /// The delay as two empty edits of half each.
    split: bool = false,
    /// The media edit's start, media units.
    start: i64 = 0,
};

/// A track to write and its samples.
pub const Track = struct {
    id: u32 = 1,
    handler: *const [4]u8 = "vide",
    format: *const [4]u8 = "vp08",
    timescale: u32 = 1000,
    width: u16 = 64,
    height: u16 = 48,
    samples: []const Sample,
    /// Samples a chunk (the last chunk the rest).
    per_chunk: u32 = 2,
    edit: ?Edit = null,
    /// stsz's one size for all samples (the first's) in place of a table.
    fixed: bool = false,
};

/// How the file is written: offsets, sizes, ctts.
pub const Options = struct {
    co64: bool = false,
    /// stz2's field size (4, 8 or 16) in place of stsz.
    compact: ?u8 = null,
    /// ctts version 1 (signed offsets).
    ctts_v1: bool = false,
};

const List = std.ArrayList(u8);

fn be(out: *List, gpa: std.mem.Allocator, comptime T: type, v: T) !void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .big);
    try out.appendSlice(gpa, &b);
}

/// A box around what `body` writes.
fn box(out: *List, gpa: std.mem.Allocator, kind: *const [4]u8, body: []const u8) !void {
    try be(out, gpa, u32, @intCast(8 + body.len));
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, body);
}

/// A full box's version and flags, then `body`.
fn fullBox(out: *List, gpa: std.mem.Allocator, kind: *const [4]u8, version: u8, body: []const u8) !void {
    var b: List = .empty;
    defer b.deinit(gpa);
    try b.appendSlice(gpa, &.{ version, 0, 0, 0 });
    try b.appendSlice(gpa, body);
    try box(out, gpa, kind, b.items);
}

/// An MP4 of `tracks`, the caller freeing it.
pub fn write(gpa: std.mem.Allocator, tracks: []const Track, opts: Options) ![]u8 {
    var out: List = .empty;
    errdefer out.deinit(gpa);
    try box(&out, gpa, "ftyp", "isom\x00\x00\x00\x00isom");
    // The mdat: each track's chunks in turn, their offsets kept.
    var mdat: List = .empty;
    defer mdat.deinit(gpa);
    var offsets: std.ArrayList(std.ArrayList(u64)) = .empty;
    defer {
        for (offsets.items) |*o| o.deinit(gpa);
        offsets.deinit(gpa);
    }
    const data_start = out.items.len + 8;
    for (tracks) |t| {
        var o: std.ArrayList(u64) = .empty;
        errdefer o.deinit(gpa);
        for (t.samples, 0..) |s, i| {
            if (i % t.per_chunk == 0) try o.append(gpa, data_start + mdat.items.len);
            try mdat.appendSlice(gpa, s.data);
        }
        try offsets.append(gpa, o);
    }
    try box(&out, gpa, "mdat", mdat.items);

    var moov: List = .empty;
    defer moov.deinit(gpa);
    var mvhd: List = .empty;
    defer mvhd.deinit(gpa);
    try be(&mvhd, gpa, u64, 0); // times
    try be(&mvhd, gpa, u32, 1000);
    try be(&mvhd, gpa, u32, 1000); // duration
    try mvhd.appendNTimes(gpa, 0, 80);
    try fullBox(&moov, gpa, "mvhd", 0, mvhd.items);
    for (tracks, offsets.items) |t, o| try trak(&moov, gpa, t, o.items, opts);
    try box(&out, gpa, "moov", moov.items);
    return out.toOwnedSlice(gpa);
}

fn trak(moov: *List, gpa: std.mem.Allocator, t: Track, chunks: []const u64, opts: Options) !void {
    var tr: List = .empty;
    defer tr.deinit(gpa);
    var tkhd: List = .empty;
    defer tkhd.deinit(gpa);
    try be(&tkhd, gpa, u64, 0);
    try be(&tkhd, gpa, u32, t.id);
    try tkhd.appendNTimes(gpa, 0, 4 + 4 + 8 + 4 + 4);
    for ([9]u32{ 0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000 }) |m| try be(&tkhd, gpa, u32, m);
    try be(&tkhd, gpa, u32, @as(u32, t.width) << 16);
    try be(&tkhd, gpa, u32, @as(u32, t.height) << 16);
    try fullBox(&tr, gpa, "tkhd", 0, tkhd.items);
    if (t.edit) |e| {
        var elst: List = .empty;
        defer elst.deinit(gpa);
        const empties: u32 = if (e.delay == 0) 0 else if (e.split) 2 else 1;
        try be(&elst, gpa, u32, empties + 1);
        for (0..empties) |k| {
            // The remainder with the first, so they sum to the delay.
            try be(&elst, gpa, u64, e.delay / empties + if (k == 0) e.delay % empties else 0);
            try be(&elst, gpa, i64, -1);
            try be(&elst, gpa, u32, 0x10000);
        }
        try be(&elst, gpa, u64, 1000);
        try be(&elst, gpa, i64, e.start);
        try be(&elst, gpa, u32, 0x10000);
        var edts: List = .empty;
        defer edts.deinit(gpa);
        try fullBox(&edts, gpa, "elst", 1, elst.items);
        try box(&tr, gpa, "edts", edts.items);
    }
    var mdia: List = .empty;
    defer mdia.deinit(gpa);
    var mdhd: List = .empty;
    defer mdhd.deinit(gpa);
    try be(&mdhd, gpa, u64, 0);
    try be(&mdhd, gpa, u32, t.timescale);
    try be(&mdhd, gpa, u32, 0);
    try be(&mdhd, gpa, u32, 0);
    try fullBox(&mdia, gpa, "mdhd", 0, mdhd.items);
    var hdlr: List = .empty;
    defer hdlr.deinit(gpa);
    try be(&hdlr, gpa, u32, 0);
    try hdlr.appendSlice(gpa, t.handler);
    try hdlr.appendNTimes(gpa, 0, 13);
    try fullBox(&mdia, gpa, "hdlr", 0, hdlr.items);
    var stbl: List = .empty;
    defer stbl.deinit(gpa);
    try tables(&stbl, gpa, t, chunks, opts);
    var minf: List = .empty;
    defer minf.deinit(gpa);
    try box(&minf, gpa, "stbl", stbl.items);
    try box(&mdia, gpa, "minf", minf.items);
    try box(&tr, gpa, "mdia", mdia.items);
    try box(moov, gpa, "trak", tr.items);
}

fn tables(stbl: *List, gpa: std.mem.Allocator, t: Track, chunks: []const u64, opts: Options) !void {
    var b: List = .empty;
    defer b.deinit(gpa);
    // stsd: one visual or audio entry.
    var entry: List = .empty;
    defer entry.deinit(gpa);
    try entry.appendNTimes(gpa, 0, 6);
    try be(&entry, gpa, u16, 1);
    if (std.mem.eql(u8, t.handler, "vide")) {
        try entry.appendNTimes(gpa, 0, 16);
        try be(&entry, gpa, u16, t.width);
        try be(&entry, gpa, u16, t.height);
        try entry.appendNTimes(gpa, 0, 50);
    } else {
        try entry.appendNTimes(gpa, 0, 8);
        try be(&entry, gpa, u16, 1); // channels
        try be(&entry, gpa, u16, 16);
        try be(&entry, gpa, u32, 0);
        try be(&entry, gpa, u32, t.timescale << 16);
    }
    try be(&b, gpa, u32, 1);
    try box(&b, gpa, t.format, entry.items);
    try fullBox(stbl, gpa, "stsd", 0, b.items);
    // stts: runs of equal durations.
    b.clearRetainingCapacity();
    var runs: std.ArrayList([2]u32) = .empty;
    defer runs.deinit(gpa);
    for (t.samples) |s| {
        if (runs.items.len > 0 and runs.items[runs.items.len - 1][1] == s.duration) runs.items[runs.items.len - 1][0] += 1 else try runs.append(gpa, .{ 1, s.duration });
    }
    try be(&b, gpa, u32, @intCast(runs.items.len));
    for (runs.items) |r| for (r) |x| try be(&b, gpa, u32, x);
    try fullBox(stbl, gpa, "stts", 0, b.items);
    // ctts when any sample has an offset.
    for (t.samples) |s| if (s.offset != 0) {
        b.clearRetainingCapacity();
        try be(&b, gpa, u32, @intCast(t.samples.len));
        for (t.samples) |x| {
            try be(&b, gpa, u32, 1);
            try be(&b, gpa, u32, @bitCast(x.offset));
        }
        try fullBox(stbl, gpa, "ctts", if (opts.ctts_v1) 1 else 0, b.items);
        break;
    };
    // stsc: the chunks of `per_chunk`, then the last's rest.
    b.clearRetainingCapacity();
    const rest: u32 = @intCast(t.samples.len % t.per_chunk);
    const full_chunks: u32 = @intCast(t.samples.len / t.per_chunk);
    try be(&b, gpa, u32, if (rest != 0 and full_chunks > 0) 2 else 1);
    if (full_chunks > 0) for ([3]u32{ 1, t.per_chunk, 1 }) |x| try be(&b, gpa, u32, x);
    if (rest != 0) for ([3]u32{ full_chunks + 1, rest, 1 }) |x| try be(&b, gpa, u32, x);
    try fullBox(stbl, gpa, "stsc", 0, b.items);
    // Sizes.
    b.clearRetainingCapacity();
    if (opts.compact) |field| {
        try be(&b, gpa, u32, field);
        try be(&b, gpa, u32, @intCast(t.samples.len));
        var i: usize = 0;
        while (i < t.samples.len) : (i += 1) switch (field) {
            16 => try be(&b, gpa, u16, @intCast(t.samples[i].data.len)),
            8 => try b.append(gpa, @intCast(t.samples[i].data.len)),
            else => {
                const hi: u8 = @intCast(t.samples[i].data.len);
                const lo: u8 = if (i + 1 < t.samples.len) @intCast(t.samples[i + 1].data.len) else 0;
                try b.append(gpa, hi << 4 | lo);
                i += 1;
            },
        };
        try fullBox(stbl, gpa, "stz2", 0, b.items);
    } else if (t.fixed) {
        try be(&b, gpa, u32, @intCast(t.samples[0].data.len));
        try be(&b, gpa, u32, @intCast(t.samples.len));
        try fullBox(stbl, gpa, "stsz", 0, b.items);
    } else {
        try be(&b, gpa, u32, 0);
        try be(&b, gpa, u32, @intCast(t.samples.len));
        for (t.samples) |s| try be(&b, gpa, u32, @intCast(s.data.len));
        try fullBox(stbl, gpa, "stsz", 0, b.items);
    }
    // Chunk offsets.
    b.clearRetainingCapacity();
    try be(&b, gpa, u32, @intCast(chunks.len));
    for (chunks) |c| if (opts.co64) try be(&b, gpa, u64, c) else try be(&b, gpa, u32, @intCast(c));
    try fullBox(stbl, gpa, if (opts.co64) "co64" else "stco", 0, b.items);
    // Sync samples, when some aren't.
    for (t.samples) |s| if (!s.key) {
        b.clearRetainingCapacity();
        var n: u32 = 0;
        for (t.samples) |x| n += @intFromBool(x.key);
        try be(&b, gpa, u32, n);
        for (t.samples, 1..) |x, i| if (x.key) try be(&b, gpa, u32, @intCast(i));
        try fullBox(stbl, gpa, "stss", 0, b.items);
        break;
    };
}
