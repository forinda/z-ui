// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A benchmark's numbers, the budgets CI holds them to, and two runs
//! side by side.
//!
//! Each benchmark times one operation several times (after warm-up runs)
//! and is summed up as the median of those samples, their spread (the
//! median absolute deviation over the median) and their fastest, written
//! as one line of JSON (https://jsonlines.org). Its memory is counted
//! too: the peak bytes in use, and allocations per operation.
//!
//! Budgets (`budgets.zon`) are for a noisy machine: CI's shared runners
//! run other jobs beside ours and differ from run to run. So:
//!
//! - time is held to the fastest sample, not the median: noise only ever
//!   adds time, so the fastest of several runs is the steadiest number a
//!   loaded machine gives; and the budgets are generous (several times
//!   what a desktop measures), there to catch a step change (an O(n²), a
//!   cache that stopped hitting), not a few percent;
//! - memory is exact (the same code allocates the same bytes on any
//!   machine), so its budget is close: a change that needs more memory
//!   changes its budget in the same pull request, on purpose.
//!
//! A benchmark with no budget fails the check, as does a budget whose
//! benchmark is gone: the file stays in step with the suite.

const std = @import("std");
const log = std.log.scoped(.bench);

/// What a benchmark measures, for running one area at a time
/// (`--area`): the areas follow zui's layers.
pub const Area = enum { build, render, text, layout, images, damage };

/// One benchmark's numbers, as written (one JSON object per line).
pub const Result = struct {
    name: []const u8,
    area: Area,
    /// The median of the samples: ms per operation.
    ms: f64,
    /// The fastest and slowest samples, ms.
    min_ms: f64,
    max_ms: f64,
    /// Median absolute deviation over the median: how much samples
    /// agree (0.02 is 2%).
    spread: f64,
    /// Samples taken.
    runs: usize,
    /// The most memory in use at once while it ran, KiB.
    peak_kb: u64,
    /// Allocations per operation (the mean over the samples).
    allocs: u64,
};

/// A benchmark's limits: its fastest sample at most `ms`, its peak
/// memory at most `kb` KiB.
pub const Budget = struct { name: []const u8, ms: f64, kb: u64 };

/// Samples summed up.
pub const Summary = struct { median: f64, min: f64, max: f64, spread: f64 };

/// Sums up `samples`, using them as scratch (they're left as their
/// deviations from the median). None: all zeros.
pub fn summarize(samples: []f64) Summary {
    if (samples.len == 0) return .{ .median = 0, .min = 0, .max = 0, .spread = 0 };
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    const m = median(samples);
    const lo = samples[0];
    const hi = samples[samples.len - 1];
    for (samples) |*s| s.* = @abs(s.* - m);
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    return .{ .median = m, .min = lo, .max = hi, .spread = if (m == 0) 0 else median(samples) / m };
}

fn median(sorted: []const f64) f64 {
    const n = sorted.len;
    return if (n % 2 == 1) sorted[n / 2] else (sorted[n / 2 - 1] + sorted[n / 2]) / 2;
}

/// `r` as one line of JSON.
pub fn write(w: *std.Io.Writer, r: Result) std.Io.Writer.Error!void {
    try w.print("{f}\n", .{std.json.fmt(r, .{})});
}

/// Reads results written by `write`, one a line; blank lines skipped.
/// Allocates in `arena`. Malformed lines: `error.Malformed`.
pub fn readResults(arena: std.mem.Allocator, text: []const u8) error{ OutOfMemory, Malformed }![]Result {
    var out: std.ArrayList(Result) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        const r = std.json.parseFromSliceLeaky(Result, arena, line, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };
        try out.append(arena, r);
    }
    return out.items;
}

/// Reads a budgets file: a ZON list of `Budget`s. Allocates in `arena`.
/// Malformed: `error.Malformed`, with what's wrong logged.
pub fn readBudgets(arena: std.mem.Allocator, text: [:0]const u8) error{ OutOfMemory, Malformed }![]const Budget {
    var diag: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice([]const Budget, .{ .gpa = arena, .arena = arena, .source = text, .diagnostics = &diag }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            log.warn("{f}", .{diag.fmt("budgets")});
            return error.Malformed;
        },
    };
}

/// Why a check failed.
pub const Failure = struct {
    name: []const u8,
    kind: Kind,
    /// What was measured and what the budget allows (ms or KiB; 0 for
    /// `unbudgeted` and `unmeasured`).
    measured: f64 = 0,
    limit: f64 = 0,

    pub const Kind = enum {
        /// Its fastest sample took longer than the budget.
        slow,
        /// Its peak memory went past the budget.
        memory,
        /// It has no budget.
        unbudgeted,
        /// Its budget names a benchmark that didn't run, in a full run.
        unmeasured,
    };
};

/// Holds `results` to `budgets`. `full`: every benchmark ran (no
/// `--area` or `--filter`), so a budget without a result is stale. The
/// failures are allocated with `gpa`; none, the check passed.
pub fn check(gpa: std.mem.Allocator, results: []const Result, budgets: []const Budget, full: bool) error{OutOfMemory}![]Failure {
    var out: std.ArrayList(Failure) = .empty;
    errdefer out.deinit(gpa);
    for (results) |r| {
        const b = for (budgets) |b| {
            if (std.mem.eql(u8, b.name, r.name)) break b;
        } else {
            try out.append(gpa, .{ .name = r.name, .kind = .unbudgeted });
            continue;
        };
        if (r.min_ms > b.ms) try out.append(gpa, .{ .name = r.name, .kind = .slow, .measured = r.min_ms, .limit = b.ms });
        if (r.peak_kb > b.kb) try out.append(gpa, .{ .name = r.name, .kind = .memory, .measured = @floatFromInt(r.peak_kb), .limit = @floatFromInt(b.kb) });
    }
    if (full) for (budgets) |b| {
        if (find(results, b.name) == null) try out.append(gpa, .{ .name = b.name, .kind = .unmeasured });
    };
    return out.toOwnedSlice(gpa);
}

fn find(results: []const Result, name: []const u8) ?Result {
    for (results) |r| if (std.mem.eql(u8, r.name, name)) return r;
    return null;
}

/// Writes one line per failure, for people.
pub fn writeFailures(w: *std.Io.Writer, failures: []const Failure) std.Io.Writer.Error!void {
    for (failures) |f| switch (f.kind) {
        .slow => try w.print("{s}: {d:.3} ms, over its budget of {d:.3} ms\n", .{ f.name, f.measured, f.limit }),
        .memory => try w.print("{s}: {d:.0} KiB, over its budget of {d:.0} KiB\n", .{ f.name, f.measured, f.limit }),
        .unbudgeted => try w.print("{s}: no budget in budgets.zon\n", .{f.name}),
        .unmeasured => try w.print("{s}: in budgets.zon, but no such benchmark\n", .{f.name}),
    };
}

/// Writes `before` and `after` side by side, one row per benchmark in
/// both: fastest samples, their ratio (after / before: under 1 is
/// faster), medians and peak memory; those in only one are listed
/// after. The fastest sample is compared, as `check` holds it: on a
/// desktop doing other things it moves least between runs.
pub fn compare(w: *std.Io.Writer, before: []const Result, after: []const Result) std.Io.Writer.Error!void {
    try w.print("{s:<20} {s:>10} {s:>10} {s:>6}  {s:>10} {s:>10}  {s:>10} {s:>10}\n", .{ "benchmark", "min before", "min after", "ratio", "med before", "med after", "KiB before", "KiB after" });
    for (after) |a| {
        const b = find(before, a.name) orelse continue;
        const ratio = if (b.min_ms == 0) 0 else a.min_ms / b.min_ms;
        try w.print("{s:<20} {d:>10.3} {d:>10.3} {d:>6.2}  {d:>10.3} {d:>10.3}  {d:>10} {d:>10}\n", .{ a.name, b.min_ms, a.min_ms, ratio, b.ms, a.ms, b.peak_kb, a.peak_kb });
    }
    for (before) |b| if (find(after, b.name) == null) try w.print("{s:<20} only before\n", .{b.name});
    for (after) |a| if (find(before, a.name) == null) try w.print("{s:<20} only after\n", .{a.name});
}

const testing = std.testing;

fn result(name: []const u8, min_ms: f64, peak_kb: u64) Result {
    return .{ .name = name, .area = .render, .ms = min_ms * 1.1, .min_ms = min_ms, .max_ms = min_ms * 2, .spread = 0.05, .runs = 5, .peak_kb = peak_kb, .allocs = 3 };
}

test "the median and spread of samples: one slow sample moves them little" {
    var runs = [_]f64{ 10, 11, 9, 10, 100 };
    const s = summarize(&runs);
    try testing.expectEqual(10, s.median);
    try testing.expectEqual(9, s.min);
    try testing.expectEqual(100, s.max);
    try testing.expectEqual(0.1, s.spread); // deviations 0 0 1 1 90: median 1
    var even = [_]f64{ 4, 2 };
    try testing.expectEqual(3, summarize(&even).median);
    try testing.expectEqual(Summary{ .median = 0, .min = 0, .max = 0, .spread = 0 }, summarize(&.{}));
}

test "results are read back as they were written" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const a = result("render_widgets", 4.5, 900);
    try write(&w, a);
    try w.writeAll("\n");
    try write(&w, result("shape_latin", 0.25, 12));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try readResults(arena.allocator(), w.buffered());
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("render_widgets", got[0].name);
    try testing.expectEqual(a.min_ms, got[0].min_ms);
    try testing.expectEqual(Area.render, got[0].area);
    try testing.expectEqual(12, got[1].peak_kb);
    try testing.expectError(error.Malformed, readResults(arena.allocator(), "{\"name\":\"x\"}\n"));
    try testing.expectError(error.Malformed, readResults(arena.allocator(), "not json\n"));
}

test "budgets are read from ZON; anything else is malformed" {
    testing.log_level = .err; // its warnings are expected (#606)
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try readBudgets(arena.allocator(),
        \\.{
        \\    .{ .name = "render_widgets", .ms = 40, .kb = 2048 },
        \\    .{ .name = "shape_latin", .ms = 1.5, .kb = 64 },
        \\}
    );
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("shape_latin", got[1].name);
    try testing.expectEqual(1.5, got[1].ms);
    try testing.expectEqual(2048, got[0].kb);
    try testing.expectError(error.Malformed, readBudgets(arena.allocator(), ".{ .{ .name = \"x\" } }"));
    try testing.expectError(error.Malformed, readBudgets(arena.allocator(), "{"));
}

test "the budget check: within passes; slow, over memory, unbudgeted and stale fail" {
    const budgets = [_]Budget{
        .{ .name = "a", .ms = 10, .kb = 100 },
        .{ .name = "b", .ms = 10, .kb = 100 },
        .{ .name = "gone", .ms = 10, .kb = 100 },
    };
    // Within: the median past the budget doesn't matter, the fastest
    // sample does (a noisy runner's slow samples aren't the code's).
    var within = result("a", 9.9, 100);
    within.ms = 30;
    within.max_ms = 80;
    const none = try check(testing.allocator, &.{within}, &budgets, false);
    defer testing.allocator.free(none);
    try testing.expectEqual(0, none.len);

    const got = try check(testing.allocator, &.{ result("a", 10.5, 50), result("b", 1, 101), result("new", 1, 1) }, &budgets, true);
    defer testing.allocator.free(got);
    try testing.expectEqual(4, got.len);
    try testing.expectEqual(Failure{ .name = "a", .kind = .slow, .measured = 10.5, .limit = 10 }, got[0]);
    try testing.expectEqual(Failure.Kind.memory, got[1].kind);
    try testing.expectEqualStrings("b", got[1].name);
    try testing.expectEqual(101, got[1].measured);
    try testing.expectEqual(Failure.Kind.unbudgeted, got[2].kind);
    try testing.expectEqualStrings("new", got[2].name);
    try testing.expectEqual(Failure.Kind.unmeasured, got[3].kind);
    try testing.expectEqualStrings("gone", got[3].name);

    // Only some ran (`--area`): budgets for the rest aren't stale.
    const part = try check(testing.allocator, &.{within}, &budgets, false);
    defer testing.allocator.free(part);
    try testing.expectEqual(0, part.len);
}

test "the budget check doesn't leak when memory runs out" {
    const budgets = [_]Budget{.{ .name = "gone", .ms = 1, .kb = 1 }};
    const results = [_]Result{ result("a", 1, 1), result("b", 1, 1) };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, r: []const Result, b: []const Budget) !void {
            gpa.free(try check(gpa, r, b, true));
        }
    }.run, .{ &results, &budgets });
}

test "two runs side by side: the ratio of the fastest samples, and what's only in one" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var faster = result("render_widgets", 2, 900);
    faster.ms = 9; // a noisy median doesn't make the ratio
    try compare(&w, &.{ result("render_widgets", 4, 900), result("old", 1, 1) }, &.{ faster, result("new", 1, 1) });
    const out = w.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "render_widgets") != null);
    try testing.expect(std.mem.indexOf(u8, out, "0.50") != null);
    try testing.expect(std.mem.indexOf(u8, out, "old") != null);
    try testing.expect(std.mem.indexOf(u8, out, "new") != null);
}
