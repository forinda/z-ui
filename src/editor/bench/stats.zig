// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A benchmark's numbers: several runs (after warm-up runs) of one
//! measurement, summed up as their median and spread, and written as
//! one JSON object per result for other programs (CI budgets, #308).
//!
//! The median is what's reported: one slow run (the OS scheduling
//! something else) moves it little. The spread is the median absolute
//! deviation, as a share of the median: how much the runs agree.

const std = @import("std");

/// One result, as written: `value` in `unit` for `metric`, the median
/// of `runs` runs of `iterations` operations each.
pub const Result = struct {
    name: []const u8,
    metric: []const u8,
    value: f64,
    unit: []const u8,
    iterations: usize,
    runs: usize,
    min: f64,
    max: f64,
    /// Median absolute deviation over the median, 0 to 1 and beyond.
    spread: f64,
};

/// What `summarize` makes of runs: their median, extremes and spread.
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
    const mad = median(samples);
    return .{ .median = m, .min = lo, .max = hi, .spread = if (m == 0) 0 else mad / m };
}

fn median(sorted: []const f64) f64 {
    const n = sorted.len;
    return if (n % 2 == 1) sorted[n / 2] else (sorted[n / 2 - 1] + sorted[n / 2]) / 2;
}

/// `r` as one line of JSON.
pub fn write(w: *std.Io.Writer, r: Result) std.Io.Writer.Error!void {
    try w.print("{f}\n", .{std.json.fmt(r, .{})});
}

const testing = std.testing;

test "the median and spread of runs: one slow run moves them little" {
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

test "a result is one line of JSON" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try write(&w, .{ .name = "find_literal_100MB", .metric = "throughput", .value = 1500.5, .unit = "MB/s", .iterations = 1, .runs = 5, .min = 1400, .max = 1600, .spread = 0.02 });
    try testing.expectEqualStrings(
        \\{"name":"find_literal_100MB","metric":"throughput","value":1500.5,"unit":"MB/s","iterations":1,"runs":5,"min":1400,"max":1600,"spread":0.02}
        \\
    , w.buffered());
}

test "the spread counts every sample, however many" {
    // 0 to 99: median 49.5; deviations 0.5 to 49.5, twice each: their
    // median is 25 (the 64 fastest alone would say less).
    var runs: [100]f64 = undefined;
    for (&runs, 0..) |*r, i| r.* = @floatFromInt(99 - i);
    const s = summarize(&runs);
    try testing.expectEqual(49.5, s.median);
    try testing.expectEqual(25.0 / 49.5, s.spread);
}
