// SPDX-License-Identifier: MIT

//! A profile of the frames shown while one runs (#1144): spans for each
//! frame's phases (build, layout, render, present) and the builder's
//! nodes inside the build, counters for the caches, written as Chrome's
//! trace event format, which Perfetto (ui.perfetto.dev) and
//! chrome://tracing open, and a summary for CI: average and worst frame,
//! frames over a budget.
//!
//! Trace Event Format:
//! https://docs.google.com/document/d/1CvAClvFfyA5R-PhYUmn5OOQtYMH4h6I0nXsKchNAySU
//!
//! Off it costs a branch a node and a frame. On, spans go into one list
//! of at most `max_spans` (past it `dropped`): nothing is written until
//! it stops.

const std = @import("std");

/// What a span is.
pub const Span = struct {
    /// Its name: a phase's, a builder kind's (static text).
    name: []const u8,
    /// `phase` (a frame's), `node` (a builder node) or `counter`.
    cat: Cat,
    /// The window (as a thread in the trace).
    window: u32,
    /// Start, ns on the awake clock; for a counter, when it was read.
    ts_ns: i96,
    /// Length in ns; a counter's value.
    dur_ns: u64,

    /// What a span is: a frame, one of its phases, a builder node, or
    /// a counter's reading.
    pub const Cat = enum { frame, phase, node, counter };
};

/// Spans kept at most: a minute at 60 Hz with a hundred nodes a frame.
pub const max_spans = 1 << 19;

/// A budget's default, ms: 60 Hz.
pub const default_budget_ms = 16.7;

/// The profile being taken.
pub const Profile = struct {
    gpa: std.mem.Allocator,
    on: bool = false,
    spans: std.ArrayList(Span) = .empty,
    /// Spans not kept (past `max_spans` or out of memory).
    dropped: u64 = 0,
    /// When it started, ns on the awake clock.
    started_ns: i96 = 0,

    /// A profile not started; `gpa` holds its spans until `deinit`.
    pub fn init(gpa: std.mem.Allocator) Profile {
        return .{ .gpa = gpa };
    }

    /// Frees its spans.
    pub fn deinit(p: *Profile) void {
        p.spans.deinit(p.gpa);
    }

    /// Starts one, dropping what a last one kept; times count from
    /// `now_ns`, or with 0 from its first span.
    pub fn start(p: *Profile, now_ns: i96) void {
        p.spans.clearRetainingCapacity();
        p.dropped = 0;
        p.started_ns = now_ns;
        p.on = true;
    }

    /// Stops it; what it kept stays for `write` and `summary`.
    pub fn stop(p: *Profile) void {
        p.on = false;
    }

    /// Keeps `s`, while on.
    pub fn add(p: *Profile, s: Span) void {
        if (!p.on) return;
        if (p.started_ns == 0) p.started_ns = s.ts_ns;
        if (p.spans.items.len >= max_spans) {
            p.dropped += 1;
            return;
        }
        p.spans.append(p.gpa, s) catch {
            p.dropped += 1;
        };
    }

    /// The frames' numbers: how many, their average and worst in ms,
    /// how many took past `budget_ms`.
    pub fn summary(p: *const Profile, budget_ms: f64) Summary {
        var out: Summary = .{ .budget_ms = budget_ms, .dropped = p.dropped };
        var sum: f64 = 0;
        for (p.spans.items) |s| if (s.cat == .frame) {
            const ms = @as(f64, @floatFromInt(s.dur_ns)) / std.time.ns_per_ms;
            out.frames += 1;
            sum += ms;
            out.worst_ms = @max(out.worst_ms, ms);
            if (ms > budget_ms) out.over_budget += 1;
        };
        if (out.frames > 0) out.average_ms = sum / @as(f64, @floatFromInt(out.frames));
        return out;
    }

    /// The spans as a Chrome trace: `{"traceEvents":[...],
    /// "displayTimeUnit":"ms"}`, times in µs from the start.
    pub fn write(p: *const Profile, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("{\"displayTimeUnit\":\"ms\",\"traceEvents\":[");
        try w.writeAll("{\"name\":\"process_name\",\"ph\":\"M\",\"pid\":1,\"args\":{\"name\":\"zui\"}}");
        for (p.spans.items) |s| {
            const ts = us(s.ts_ns - p.started_ns);
            try w.writeAll(",{\"name\":");
            try std.json.Stringify.encodeJsonString(s.name, .{}, w);
            switch (s.cat) {
                .counter => try w.print(",\"cat\":\"counter\",\"ph\":\"C\",\"ts\":{d:.3},\"pid\":1,\"tid\":{d},\"args\":{{\"value\":{d}}}}}", .{ ts, s.window, s.dur_ns }),
                else => try w.print(",\"cat\":\"{t}\",\"ph\":\"X\",\"ts\":{d:.3},\"dur\":{d:.3},\"pid\":1,\"tid\":{d}}}", .{ s.cat, ts, us(s.dur_ns), s.window }),
            }
        }
        try w.writeAll("]}");
    }
};

fn us(ns: anytype) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_us;
}

/// What `summary` gives.
pub const Summary = struct {
    frames: u64 = 0,
    average_ms: f64 = 0,
    worst_ms: f64 = 0,
    budget_ms: f64 = default_budget_ms,
    over_budget: u64 = 0,
    dropped: u64 = 0,
};

const testing = std.testing;

test "profile: spans kept only while on; a Chrome trace that parses; the summary" {
    var p: Profile = .init(testing.allocator);
    defer p.deinit();
    p.add(.{ .name = "frame", .cat = .frame, .window = 0, .ts_ns = 0, .dur_ns = 1 });
    try testing.expectEqual(0, p.spans.items.len);
    p.start(1_000);
    p.add(.{ .name = "frame", .cat = .frame, .window = 0, .ts_ns = 1_000, .dur_ns = 10 * std.time.ns_per_ms });
    p.add(.{ .name = "build", .cat = .phase, .window = 0, .ts_ns = 1_000, .dur_ns = 4 * std.time.ns_per_ms });
    p.add(.{ .name = "label \"x\"", .cat = .node, .window = 0, .ts_ns = 2_000, .dur_ns = 500 });
    p.add(.{ .name = "frame", .cat = .frame, .window = 1, .ts_ns = 30_000_000, .dur_ns = 20 * std.time.ns_per_ms });
    p.add(.{ .name = "glyphs", .cat = .counter, .window = 0, .ts_ns = 30_000_000, .dur_ns = 42 });
    p.stop();
    p.add(.{ .name = "late", .cat = .node, .window = 0, .ts_ns = 0, .dur_ns = 1 });
    const s = p.summary(16.7);
    try testing.expectEqual(2, s.frames);
    try testing.expectApproxEqAbs(15, s.average_ms, 1e-9);
    try testing.expectApproxEqAbs(20, s.worst_ms, 1e-9);
    try testing.expectEqual(1, s.over_budget);
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    try p.write(&buf.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, buf.written(), .{});
    defer parsed.deinit();
    const evs = parsed.value.object.get("traceEvents").?.array.items;
    try testing.expectEqual(6, evs.len); // the name, then five
    try testing.expectEqualStrings("X", evs[1].object.get("ph").?.string);
    try testing.expectEqualStrings("label \"x\"", evs[3].object.get("name").?.string);
    try testing.expectEqualStrings("C", evs[5].object.get("ph").?.string);
    // A start drops the last one's.
    p.start(0);
    try testing.expectEqual(0, p.spans.items.len);
}

test "profile: past max_spans and out of memory dropped, never failing" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var p: Profile = .init(failing.allocator());
    defer p.deinit();
    p.start(0);
    p.add(.{ .name = "x", .cat = .node, .window = 0, .ts_ns = 0, .dur_ns = 0 });
    try testing.expectEqual(1, p.dropped);
}
