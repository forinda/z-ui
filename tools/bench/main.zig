// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `zig build bench`: zui's benchmarks (`suite.zig`), always built for
//! release; results as JSON lines on stdout, a table on stderr.
//!
//! ```sh
//! zig build bench                                # everything (a minute)
//! zig build bench -- --area render               # build, render, text, layout, images, damage
//! zig build bench -- --filter widgets            # names holding "widgets"
//! zig build bench -- --area render > before.jsonl
//! zig build bench -- --area render --compare before.jsonl   # after a change
//! zig build bench -- --check tools/bench/budgets.zon        # what CI runs
//! ```
//!
//! `--compare` prints each benchmark's median before and after and their
//! ratio (under 1 is faster). `--check` holds the results to the budgets
//! (`budget.zig` says how) and exits with 1 past any, naming them.

const std = @import("std");
const budget = @import("budget.zig");
const Bench = @import("suite.zig").Bench;

const usage =
    \\usage: bench [--area <build|render|text|layout|images|damage>] [--filter <text>]
    \\             [--samples <n>] [--warmup <n>] [--compare <results.jsonl>] [--check <budgets.zon>]
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = init.minimal.args.vector;
    var b: Bench = .{ .gpa = gpa, .io = io, .on_result = row };
    defer b.deinit();
    var compare_path: ?[]const u8 = null;
    var check_path: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        const a = std.mem.span(args[i]);
        if (i + 1 >= args.len) return fail(usage);
        const v = std.mem.span(args[i + 1]);
        if (std.mem.eql(u8, a, "--area")) {
            b.area = std.meta.stringToEnum(budget.Area, v) orelse return fail(usage);
        } else if (std.mem.eql(u8, a, "--filter")) {
            b.filter = v;
        } else if (std.mem.eql(u8, a, "--samples")) {
            b.samples = std.fmt.parseInt(usize, v, 10) catch return fail(usage);
            if (b.samples == 0) return fail(usage);
        } else if (std.mem.eql(u8, a, "--warmup")) {
            b.warmup = std.fmt.parseInt(usize, v, 10) catch return fail(usage);
        } else if (std.mem.eql(u8, a, "--compare")) {
            compare_path = v;
        } else if (std.mem.eql(u8, a, "--check")) {
            check_path = v;
        } else return fail(usage);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const cwd = std.Io.Dir.cwd();
    // Read before running: a wrong path shouldn't cost a minute.
    const before = if (compare_path) |p| try budget.readResults(arena.allocator(), try cwd.readFileAlloc(io, p, arena.allocator(), .limited(16 << 20))) else null;
    const budgets = if (check_path) |p| try budget.readBudgets(arena.allocator(), try cwd.readFileAllocOptions(io, p, arena.allocator(), .limited(1 << 20), .of(u8), 0)) else null;

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    b.out = &stdout.interface;
    std.debug.print("{s:<20} {s:<7} {s:>10} {s:>10} {s:>7} {s:>9} {s:>7}\n", .{ "benchmark", "area", "median ms", "min ms", "spread", "peak KiB", "allocs" });
    try b.all();
    if (b.results.items.len == 0) return fail("no benchmark matches\n");

    var err_buf: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &err_buf);
    const w = &stderr.interface;
    if (before) |prev| {
        try w.writeAll("\n");
        try budget.compare(w, prev, b.results.items);
    }
    if (budgets) |all| {
        const full = b.area == null and b.filter == null;
        const failures = try budget.check(gpa, b.results.items, all, full);
        defer gpa.free(failures);
        try w.print("\n{d} benchmarks checked against {s}: ", .{ b.results.items.len, check_path.? });
        if (failures.len == 0) {
            try w.writeAll("all within budget\n");
        } else {
            try w.print("{d} past it\n", .{failures.len});
            try budget.writeFailures(w, failures);
        }
        try w.flush();
        if (failures.len != 0) std.process.exit(1);
    }
    try w.flush();
}

fn row(r: budget.Result) void {
    std.debug.print("{s:<20} {t:<7} {d:>10.3} {d:>10.3} {d:>6.1}% {d:>9} {d:>7}\n", .{ r.name, r.area, r.ms, r.min_ms, r.spread * 100, r.peak_kb, r.allocs });
}

fn fail(message: []const u8) void {
    std.debug.print("{s}", .{message});
    std.process.exit(2);
}

test {
    _ = @import("budget.zig");
    _ = @import("suite.zig");
}
