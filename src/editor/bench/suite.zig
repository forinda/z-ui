// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! swala's benchmarks, run headless (#307): the window with no screen
//! (`zui.headless`), the editor core, find, project search and syntax
//! parsing, on generated files of a few sizes. `main.zig` runs them at
//! full size in a release build (`zig build bench`); the tests run them
//! tiny, so they keep working.
//!
//! Each benchmark takes several samples after warm-up ones and records
//! their median (`stats.zig`). Frames are timed as the frame loop times
//! them (`Ui.last_frame`), with the file's lines already counted:
//!
//! - `type_<size>`, `scroll_<size>`: a frame after typing a character,
//!   after the wheel scrolls a page (milliseconds; the frame lays out, draws and
//!   renders the window).
//! - `startup_1MB`: the font read, a 1 MB file opened, the first frame.
//! - `memory_open_<size>`, `memory_edited_<size>`: heap bytes for an
//!   open file (mapped, its lines counted) and after 1000 edits.
//! - `find_literal_<size>`, `find_regex_<size>`: find's search over the
//!   text (MB/s).
//! - `project_search`: a search over a generated tree (ms to done).
//! - `highlight_edit_1MB`: a 1 MB Zig file reparsed after an edit (ms).
// ponytail: frames are timed in the window's 1920×1080 at scale 1; the
// 4K budget is #310's.

const std = @import("std");
const zui = @import("zui");
const stats = @import("stats.zig");
const Document = @import("../Document.zig");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const Rope = @import("../rope.zig").Rope;
const Regex = @import("../regex/Regex.zig");
const find = @import("../find.zig");
const search = @import("../project/search.zig");
const Background = @import("../syntax/Background.zig");

/// How big the inputs are: `full` for numbers, `tiny` for tests.
pub const Scale = enum {
    full,
    tiny,

    /// The file sizes frames and find run on.
    fn sizes(s: Scale) []const usize {
        return switch (s) {
            .full => &.{ 1 << 20, 100 << 20, 1 << 30 },
            .tiny => &.{64 << 10},
        };
    }
};

pub const Bench = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Where generated files go (kept between runs: made once per size),
    /// and its path from the working folder (project search takes one).
    dir: std.Io.Dir,
    dir_path: []const u8,
    scale: Scale = .full,
    /// Samples taken, after `warmup` untimed ones.
    samples: usize = 20,
    warmup: usize = 3,
    /// Only benchmarks whose name contains this.
    filter: ?[]const u8 = null,
    /// Each result as a line of JSON (flushed after each).
    out: *std.Io.Writer,
    /// Told of each result too (a table for people).
    on_result: ?*const fn (stats.Result) void = null,
    /// How many results were written.
    count: usize = 0,
    /// Paths made for generated files (`pathFor`).
    paths: std.ArrayList([]const u8) = .empty,

    /// Runs every benchmark (`filter` permitting).
    pub fn all(b: *Bench) !void {
        for (b.scale.sizes()) |size| {
            try b.frames(size);
            try b.memory(size);
            // Throughput doesn't hang on the size: not 1 GB (minutes).
            if (size <= 100 << 20) try b.findThroughput(size);
        }
        try b.startup();
        try b.projectSearch();
        try b.highlightEdit();
    }

    fn wants(b: *const Bench, name: []const u8) bool {
        const f = b.filter orelse return true;
        return std.mem.indexOf(u8, name, f) != null;
    }

    fn record(b: *Bench, name: []const u8, metric: []const u8, unit: []const u8, samples: []f64) !void {
        const s = stats.summarize(samples);
        const r: stats.Result = .{ .name = name, .metric = metric, .value = s.median, .unit = unit, .iterations = 1, .runs = samples.len, .min = s.min, .max = s.max, .spread = s.spread };
        try stats.write(b.out, r);
        try b.out.flush();
        if (b.on_result) |f| f(r);
        b.count += 1;
    }

    fn now(b: *const Bench) std.Io.Timestamp {
        return .now(b.io, .awake);
    }

    fn ms(b: *const Bench, since: std.Io.Timestamp) f64 {
        const ns: f64 = @floatFromInt(since.durationTo(b.now()).toNanoseconds());
        return ns / std.time.ns_per_ms;
    }

    // Frames: type a character, scroll a page.
    fn frames(b: *Bench, size: usize) !void {
        var name_buf: [2][64]u8 = undefined;
        const typing = try std.fmt.bufPrint(&name_buf[0], "type_{f}", .{Size{ .bytes = size }});
        const scrolling = try std.fmt.bufPrint(&name_buf[1], "scroll_{f}", .{Size{ .bytes = size }});
        if (!b.wants(typing) and !b.wants(scrolling)) return;
        const path = try b.textFile(size);
        var s: Screen = undefined;
        try s.init(b.gpa, b.io, b.dir, path, .counted);
        defer s.deinit();
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        if (b.wants(typing)) {
            for (0..b.warmup + b.samples) |i| {
                s.w.inject(.{ .text = .init("x") });
                const took = try s.oneFrame();
                if (i >= b.warmup) samples[i - b.warmup] = took;
            }
            // Self-check: the characters went in.
            if (s.doc.editor.buffer.text.len() != size + b.warmup + b.samples) return error.NothingTyped;
            try b.record(typing, "frame", "ms", samples);
        }
        if (b.wants(scrolling)) {
            // The wheel, a page at a time, over the text.
            s.w.inject(.{ .pointer_enter = .{ .x = 960, .y = 540 } });
            const before = s.view.rows_first;
            for (0..b.warmup + b.samples) |i| {
                s.w.inject(.{ .scroll = .{ .x = 0, .y = 1000 } });
                const took = try s.oneFrame();
                if (i >= b.warmup) samples[i - b.warmup] = took;
            }
            // Self-check: the pages went by.
            if (s.view.rows_first <= before) return error.NothingScrolled;
            try b.record(scrolling, "frame", "ms", samples);
        }
    }

    fn startup(b: *Bench) !void {
        const size: usize = if (b.scale == .tiny) 64 << 10 else 1 << 20;
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "startup_{f}", .{Size{ .bytes = size }});
        if (!b.wants(name)) return;
        const path = try b.textFile(size);
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        for (0..b.warmup + n) |i| {
            const t = b.now();
            var s: Screen = undefined;
            try s.init(b.gpa, b.io, b.dir, path, .uncounted); // swala counts lines later
            // Up to the first frame drawn (not the run's closing build).
            const took = between(t, s.ready) + nsToMs(s.ui.last_frame.total());
            s.deinit();
            if (i >= b.warmup) samples[i - b.warmup] = took;
        }
        try b.record(name, "first_frame", "ms", samples);
    }

    fn memory(b: *Bench, size: usize) !void {
        var name_buf: [2][64]u8 = undefined;
        const opened = try std.fmt.bufPrint(&name_buf[0], "memory_open_{f}", .{Size{ .bytes = size }});
        const edited = try std.fmt.bufPrint(&name_buf[1], "memory_edited_{f}", .{Size{ .bytes = size }});
        if (!b.wants(opened) and !b.wants(edited)) return;
        const path = try b.textFile(size);
        var counting: Counting = .{ .child = b.gpa };
        var doc = try Document.open(counting.allocator(), b.io, b.dir, path);
        defer doc.deinit();
        // Lines counted (a background thread), so their index is in.
        try waitCounted(b.io, &doc.editor.buffer.text);
        var one = [_]f64{@floatFromInt(counting.in_use)};
        if (b.wants(opened)) try b.record(opened, "heap", "bytes", &one);
        if (!b.wants(edited)) return;
        // 1000 one-character edits spread over the text.
        var at: usize = 0;
        const step = @max(1, size / 1000);
        for (0..1000) |_| {
            try doc.editor.buffer.edit(Buffer.local, &.{.{ .from = at, .to = at, .text = "x" }});
            at += step + 1;
        }
        one[0] = @floatFromInt(counting.in_use);
        try b.record(edited, "heap", "bytes", &one);
    }

    fn findThroughput(b: *Bench, size: usize) !void {
        var name_buf: [2][64]u8 = undefined;
        const literal = try std.fmt.bufPrint(&name_buf[0], "find_literal_{f}", .{Size{ .bytes = size }});
        const regex = try std.fmt.bufPrint(&name_buf[1], "find_regex_{f}", .{Size{ .bytes = size }});
        if (!b.wants(literal) and !b.wants(regex)) return;
        const path = try b.textFile(size);
        var doc = try Document.open(b.gpa, b.io, b.dir, path);
        defer doc.deinit();
        const text = &doc.editor.buffer.text;
        try waitCounted(b.io, text); // not scanned by two threads at once
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        const mb = @as(f64, @floatFromInt(size)) / (1 << 20);
        const warmup = @min(b.warmup, 1); // a whole pass each
        // Not in the text: the whole of it is read.
        inline for (.{ .{ literal, find.Query{ .pattern = "not in the text" } }, .{ regex, find.Query{ .pattern = "compute\\(\\d+7, ", .regex = true } } }) |q| if (b.wants(q[0])) {
            var re = try find.compile(b.gpa, q[1], null);
            defer re.deinit(b.gpa);
            var m = try Regex.Matcher.init(b.gpa, &re, .{ .captures = false });
            defer m.deinit();
            for (0..warmup + n) |i| {
                const t = b.now();
                var it = m.iterator(text, 0);
                var found: usize = 0;
                while (try it.next()) |_| found += 1;
                std.mem.doNotOptimizeAway(found);
                const took = b.ms(t);
                if (i >= warmup) samples[i - warmup] = mb / (took / std.time.ms_per_s);
            }
            try b.record(q[0], "throughput", "MB/s", samples);
        };
    }

    fn projectSearch(b: *Bench) !void {
        const files: usize, const each: usize = if (b.scale == .tiny) .{ 20, 4 << 10 } else .{ 5000, 20 << 10 };
        var name_buf: [64]u8 = undefined;
        const result = try std.fmt.bufPrint(&name_buf, "project_search_{d}_files", .{files});
        if (!b.wants(result)) return;
        const name = try b.tree(files, each);
        const root = try std.fs.path.join(b.gpa, &.{ b.dir_path, name });
        defer b.gpa.free(root);
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        const nothing: Rope.Done = .{ .ctx = b, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call };
        var got: std.ArrayList(search.FileMatches) = .empty;
        defer got.deinit(b.gpa);
        for (0..b.warmup + n) |i| {
            const t = b.now();
            const s = try search.Search.start(b.gpa, b.io, root, .{ .query = .{ .pattern = "compute\\(\\d+7, ", .regex = true }, .max_matches = std.math.maxInt(usize) }, &.{}, nothing);
            defer s.stop();
            while (!(try s.poll(b.gpa, &got)).done) try b.io.sleep(.fromMicroseconds(100), .awake);
            if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
            // Every file has matches: fewer means the tree wasn't searched.
            if (got.items.len != files) return error.SearchedTheWrongTree;
            got.clearRetainingCapacity();
        }
        try b.record(result, "done", "ms", samples);
    }

    fn highlightEdit(b: *Bench) !void {
        const size: usize = if (b.scale == .tiny) 64 << 10 else 1 << 20;
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "highlight_edit_{f}", .{Size{ .bytes = size }});
        if (!b.wants(name)) return;
        const code = try b.gpa.alloc(u8, size);
        defer b.gpa.free(code);
        fillZig(code);
        var buf = try Buffer.init(b.gpa, 1, code);
        defer buf.deinit();
        const bg = try Background.startOptions(b.gpa, b.io, .zig(), &buf, null, .{ .budget_ms = null, .max_bytes = 1 << 30 });
        defer bg.stop();
        try bg.waitIdle();
        var first = bg.take() orelse return error.NotParsed;
        first.deinit(b.gpa);
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        for (0..b.warmup + b.samples) |i| {
            // A character typed in the middle, then the reparse.
            try buf.edit(Buffer.local, &.{.{ .from = size / 2, .to = size / 2, .text = " " }});
            const t = b.now();
            bg.submit(&buf);
            try bg.waitIdle();
            const took = b.ms(t);
            // Self-check: a tree came of it.
            var p = bg.take() orelse return error.NotParsed;
            p.deinit(b.gpa);
            if (i >= b.warmup) samples[i - b.warmup] = took;
        }
        try b.record(name, "reparse", "ms", samples);
    }

    /// A text file of `size` bytes in `dir` (made if it isn't there):
    /// lines like code, about 60 bytes each.
    fn textFile(b: *Bench, size: usize) ![]const u8 {
        // The generator's version in the name: a change to `lineOf` makes
        // new files, never compares numbers over different texts.
        const name = try std.fmt.allocPrint(b.gpa, "text-v{d}-{d}.txt", .{ generator, size });
        defer b.gpa.free(name);
        const path = try b.pathFor(name);
        if (b.dir.statFile(b.io, path, .{})) |st| {
            if (st.size == size) return path;
        } else |_| {}
        const file = try b.dir.createFile(b.io, path, .{});
        defer file.close(b.io);
        var chunk: [1 << 16]u8 = undefined;
        var w = file.writer(b.io, &chunk);
        var line: usize = 0;
        var left = size;
        var one: [128]u8 = undefined;
        while (left > 0) : (line += 1) {
            const l = lineOf(&one, line);
            const n = @min(l.len, left);
            try w.interface.writeAll(l[0..n]);
            left -= n;
        }
        try w.interface.flush();
        return path;
    }

    /// `files` files of `each` bytes under a folder in `dir` (made once).
    fn tree(b: *Bench, files: usize, each: usize) ![]const u8 {
        const name = try std.fmt.allocPrint(b.gpa, "tree-v{d}-{d}x{d}", .{ generator, files, each });
        defer b.gpa.free(name);
        const root = try b.pathFor(name);
        // Written last: a tree cut short by a killed run is made again.
        var marker_buf: [128]u8 = undefined;
        const marker = try std.fmt.bufPrint(&marker_buf, "{s}/.done", .{root});
        if (b.dir.statFile(b.io, marker, .{})) |_| return root else |_| {}
        const data = try b.gpa.alloc(u8, each);
        defer b.gpa.free(data);
        var at: usize = 0;
        var line: usize = 0;
        var one: [128]u8 = undefined;
        while (at < each) : (line += 1) {
            const l = lineOf(&one, line);
            const n = @min(l.len, each - at);
            @memcpy(data[at..][0..n], l[0..n]);
            at += n;
        }
        for (0..files) |i| {
            var p: [128]u8 = undefined;
            const sub = try std.fmt.bufPrint(&p, "{s}/d{d}", .{ root, i / 100 });
            try b.dir.createDirPath(b.io, sub);
            try b.dir.writeFile(b.io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/d{d}/f{d}.txt", .{ root, i / 100, i }), .data = data });
        }
        try b.dir.writeFile(b.io, .{ .sub_path = marker, .data = "" });
        return root;
    }

    /// `name` under `dir`; lives as long as the bench (interned).
    fn pathFor(b: *Bench, name: []const u8) ![]const u8 {
        for (b.paths.items) |p| if (std.mem.eql(u8, p, name)) return p;
        const p = try b.gpa.dupe(u8, name);
        try b.paths.append(b.gpa, p);
        return p;
    }

    pub fn deinit(b: *Bench) void {
        for (b.paths.items) |p| b.gpa.free(p);
        b.paths.deinit(b.gpa);
    }
};

/// The generated inputs' version: raise it when `lineOf` or the tree
/// changes.
const generator = 1;

fn waitCounted(io: std.Io, text: *const Rope) !void {
    while (text.lineCount() == null) try io.sleep(.fromMilliseconds(1), .awake);
}

fn between(from: std.Io.Timestamp, to: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(from.durationTo(to).toNanoseconds())) / std.time.ns_per_ms;
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// Line `n` of the generated text.
fn lineOf(buf: []u8, n: usize) []const u8 {
    return std.fmt.bufPrint(buf, "    const value_{d} = compute({d}, \"text {d}\"); // a comment\n", .{ n, n * 7 % 1000, n }) catch unreachable;
}

/// `out` filled with Zig code: functions of a few statements.
fn fillZig(out: []u8) void {
    var at: usize = 0;
    var n: usize = 0;
    var one: [160]u8 = undefined;
    while (at < out.len) : (n += 1) {
        const l = std.fmt.bufPrint(&one, "fn f{d}(x: u32) u32 {{\n    const y = x * {d} + 1;\n    return y >> 2;\n}}\n\n", .{ n, n % 97 }) catch unreachable;
        const k = @min(l.len, out.len - at);
        @memcpy(out[at..][0..k], l[0..k]);
        at += k;
    }
}

/// A size for names: 64KB, 1MB, 100MB, 1GB.
const Size = struct {
    bytes: usize,
    pub fn format(s: Size, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (s.bytes >= 1 << 30 and s.bytes % (1 << 30) == 0) return w.print("{d}GB", .{s.bytes >> 30});
        if (s.bytes >= 1 << 20 and s.bytes % (1 << 20) == 0) return w.print("{d}MB", .{s.bytes >> 20});
        return w.print("{d}KB", .{s.bytes >> 10});
    }
};

/// The editor's window with no screen, showing a file.
const Screen = struct {
    io: std.Io,
    font: zui.Font,
    ui: zui.Ui,
    faces: [1]zui.text.Face,
    doc: Document,
    view: View,
    w: zui.headless.Window,
    /// When everything was set up, just before the first frame.
    ready: std.Io.Timestamp,

    fn init(s: *Screen, gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, lines: enum { counted, uncounted }) !void {
        s.io = io;
        s.font = try zui.Font.parse(zui.fonts.mono);
        s.ui = zui.Ui.init(gpa);
        errdefer s.ui.deinit();
        s.faces = .{.{ .font = &s.font, .id = try s.ui.glyphs.addFont(s.font) }};
        s.ui.faces = &s.faces;
        s.doc = try Document.open(gpa, io, dir, path);
        errdefer s.doc.deinit();
        // Frames timed with the lines known: one code path per number,
        // no counting thread beside them.
        if (lines == .counted) try waitCounted(io, &s.doc.editor.buffer.text);
        s.view = try View.init(gpa, &s.faces, &s.doc.editor);
        errdefer s.view.deinit();
        s.view.document = &s.doc;
        s.w = try .open(gpa, 1920, 1080, 1);
        s.ready = .now(io, .awake);
        try s.frame();
    }

    /// Runs the input given and returns the one frame it made, in ms
    /// (as the frame loop times it: build, render, present; not the
    /// run's closing build).
    fn oneFrame(s: *Screen) !f64 {
        const before = s.ui.frames_shown;
        try s.frame();
        if (s.ui.frames_shown != before + 1) return error.NotOneFrame;
        return nsToMs(s.ui.last_frame.total());
    }

    fn deinit(s: *Screen) void {
        s.w.close();
        s.view.deinit();
        s.doc.deinit();
        s.ui.deinit();
    }

    fn frame(s: *Screen) !void {
        try s.ui.run(s.io, &s.w, &s.view, View.build);
    }
};

/// An allocator counting the bytes its child holds for it.
const Counting = struct {
    child: std.mem.Allocator,
    in_use: usize = 0,

    fn allocator(c: *Counting) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const p = c.child.rawAlloc(len, a, ra) orelse return null;
        _ = @atomicRmw(usize, &c.in_use, .Add, len, .monotonic);
        return p;
    }

    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        if (!c.child.rawResize(m, a, n, ra)) return false;
        c.moved(m.len, n);
        return true;
    }

    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const p = c.child.rawRemap(m, a, n, ra) orelse return null;
        c.moved(m.len, n);
        return p;
    }

    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        c.child.rawFree(m, a, ra);
        _ = @atomicRmw(usize, &c.in_use, .Sub, m.len, .monotonic);
    }

    fn moved(c: *Counting, from: usize, to: usize) void {
        if (to > from) _ = @atomicRmw(usize, &c.in_use, .Add, to - from, .monotonic) else _ = @atomicRmw(usize, &c.in_use, .Sub, from - to, .monotonic);
    }
};

const testing = std.testing;

/// A test's temporary folder, from the working folder.
fn tmpPath(tmp: *const testing.TmpDir) [".zig-cache/tmp/".len + tmp.sub_path.len]u8 {
    var p: [".zig-cache/tmp/".len + tmp.sub_path.len]u8 = undefined;
    @memcpy(p[0..".zig-cache/tmp/".len], ".zig-cache/tmp/");
    @memcpy(p[".zig-cache/tmp/".len..], &tmp.sub_path);
    return p;
}

test "every benchmark runs, tiny: one JSON line each, numbers above zero" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    const dir_path = tmpPath(&tmp);
    var b: Bench = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .dir_path = &dir_path, .scale = .tiny, .samples = 3, .warmup = 1, .out = &buf.writer };
    defer b.deinit();
    try b.all();
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var lines = std.mem.tokenizeScalar(u8, buf.written(), '\n');
    while (lines.next()) |l| {
        const r = try std.json.parseFromSliceLeaky(stats.Result, arena.allocator(), l, .{});
        try testing.expect(r.value > 0);
        try names.append(testing.allocator, r.name);
    }
    try testing.expectEqual(b.count, names.items.len);
    for ([_][]const u8{ "type_64KB", "scroll_64KB", "memory_open_64KB", "memory_edited_64KB", "find_literal_64KB", "find_regex_64KB", "startup_64KB", "project_search_20_files", "highlight_edit_64KB" }) |want| {
        for (names.items) |n| {
            if (std.mem.eql(u8, n, want)) break;
        } else {
            std.debug.print("missing {s}\n", .{want});
            return error.TestExpectedEqual;
        }
    }
}

test "a filter keeps only the benchmarks it names" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    const dir_path = tmpPath(&tmp);
    var b: Bench = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .dir_path = &dir_path, .scale = .tiny, .samples = 3, .warmup = 0, .out = &buf.writer, .filter = "find_" };
    defer b.deinit();
    try b.all();
    try testing.expectEqual(2, b.count);
}

test "every result a filter lets through has its name in it, the full names included" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir_path = tmpPath(&tmp);
    for ([_][]const u8{ "memory_open_", "memory_edited_", "project_search_20_files" }) |filter| {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        var b: Bench = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .dir_path = &dir_path, .scale = .tiny, .samples = 3, .warmup = 0, .out = &buf.writer, .filter = filter };
        defer b.deinit();
        try b.all();
        try testing.expect(b.count > 0);
        var lines = std.mem.tokenizeScalar(u8, buf.written(), '\n');
        while (lines.next()) |line| {
            const r = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
            defer r.deinit();
            try testing.expect(std.mem.indexOf(u8, r.value.object.get("name").?.string, filter) != null);
        }
    }
}
