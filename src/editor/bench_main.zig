// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `zig build bench`: swala's benchmarks (`bench/suite.zig`), always
//! built for release, results as JSON lines on stdout and a table on
//! stderr.
//!
//! ```sh
//! zig build bench                          # everything (about a minute)
//! zig build bench -- --filter find_        # names containing find_
//! zig build bench -- --samples 50 > out.jsonl
//! ```
//!
//! Generated files (up to 1 GB) are kept in `.zig-cache/bench` and made
//! once; `--dir` puts them elsewhere.

const std = @import("std");
const Bench = @import("bench/suite.zig").Bench;
const stats = @import("bench/stats.zig");

const usage =
    \\usage: bench [--filter <text>] [--samples <n>] [--warmup <n>] [--dir <path>] [--tiny]
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = init.minimal.args.vector;
    var filter: ?[]const u8 = null;
    var samples: usize = 20;
    var warmup: usize = 3;
    var dir_path: []const u8 = ".zig-cache/bench";
    var tiny = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = std.mem.span(args[i]);
        if (std.mem.eql(u8, a, "--tiny")) {
            tiny = true;
            continue;
        }
        if (i + 1 >= args.len) return fail(usage);
        const v = std.mem.span(args[i + 1]);
        i += 1;
        if (std.mem.eql(u8, a, "--filter")) {
            filter = v;
        } else if (std.mem.eql(u8, a, "--samples")) {
            samples = std.fmt.parseInt(usize, v, 10) catch return fail(usage);
            if (samples == 0) return fail(usage);
        } else if (std.mem.eql(u8, a, "--warmup")) {
            warmup = std.fmt.parseInt(usize, v, 10) catch return fail(usage);
        } else if (std.mem.eql(u8, a, "--dir")) {
            dir_path = v;
        } else return fail(usage);
    }

    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{});
    defer dir.close(io);

    // JSON lines to stdout; a table, as results come, to stderr.
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    var tee: Tee = .{ .json = &stdout.interface, .io = io };
    var b: Bench = .{ .gpa = gpa, .io = io, .dir = dir, .dir_path = dir_path, .scale = if (tiny) .tiny else .full, .samples = samples, .warmup = warmup, .filter = filter, .out = &tee.writer };
    defer b.deinit();
    std.debug.print("{s:<28} {s:>12} {s:<6} {s:>7}  {s}\n", .{ "benchmark", "median", "unit", "spread", "min .. max" });
    try b.all();
    try tee.writer.flush();
    if (b.count == 0) std.debug.print("no benchmark matches {s}\n", .{filter orelse ""});
}

fn fail(message: []const u8) void {
    std.debug.print("{s}", .{message});
    std.process.exit(2);
}

/// A writer passing JSON lines on, and printing each as a table row.
const Tee = struct {
    json: *std.Io.Writer,
    io: std.Io,
    line: [1024]u8 = undefined,
    /// Bytes of the line so far (past `line.len`: cut).
    fill: usize = 0,
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const t: *Tee = @alignCast(@fieldParentPtr("writer", w));
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try t.pass(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try t.pass(last);
        return n + last.len * splat;
    }

    fn pass(t: *Tee, bytes: []const u8) std.Io.Writer.Error!void {
        try t.json.writeAll(bytes);
        for (bytes) |c| {
            if (c != '\n') {
                if (t.fill < t.line.len) t.line[t.fill] = c;
                t.fill += 1;
                continue;
            }
            row(t.line[0..@min(t.fill, t.line.len)]);
            t.fill = 0;
        }
    }

    fn row(json: []const u8) void {
        var buf: [4096]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const r = std.json.parseFromSliceLeaky(stats.Result, fba.allocator(), json, .{}) catch return;
        std.debug.print("{s:<28} {d:>12.3} {s:<6} {d:>6.1}%  {d:.3} .. {d:.3}\n", .{ r.name, r.value, r.unit, r.spread * 100, r.min, r.max });
    }
};
