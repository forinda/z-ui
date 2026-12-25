// SPDX-License-Identifier: MIT

//! A styles file shown live (#957): `LiveStyles` reads a `zui.Styles`
//! file (a theme and named styles) from a path and reads it again when
//! it changes on disk, as `builder.Live` does a screen file (`watch.zig`:
//! looked at every `recheck_ms`, the last good set kept while a save
//! doesn't load, why in an error bar, shown once a second look agrees).
//!
//!     var look: zui.LiveStyles = try .init(gpa, "ui/look.zon");
//!     defer look.deinit();
//!     // each frame, after the app's widgets:
//!     try look.show(f);
//!     // the app's widgets, from the next frame on:
//!     const card = f.style("card") orelse .{};
//!
//! What it read is the app's (`Ui.styles`): its theme the frames', its
//! styles what `Frame.style` names.
//!
//! Spec: https://ziglang.org/documentation/master/#Zig-Object-Notation
// ponytail: the error bar is drawn over the top of the app's client area
// (the app has drawn its own by then), not laid out above it as `Live`'s
// screen is; it shows only while a file in the making doesn't load.

const std = @import("std");
const styles = @import("../core/styles.zig");
const Frame = @import("../core/Ui.zig").Frame;
const Watch = @import("watch.zig").Watch;

/// A styles file read again when it changes: a `Watch` of `Styles`
/// (`current`, `recheck_ms`, `problem`, `revealed`...).
pub const LiveStyles = Watch(Sets);

const Sets = struct {
    /// A styles file, loaded.
    pub const Loaded = styles.Styles;
    /// The largest file read.
    pub const max_bytes = styles.max_bytes;

    /// Loads the set from the file's bytes (`Styles.load`).
    pub fn load(gpa: std.mem.Allocator, bytes: []const u8, problem: *styles.Problem) styles.LoadError!Loaded {
        return styles.Styles.load(gpa, bytes, problem);
    }

    /// Why a file didn't load, in words (when it has no place to say).
    pub fn reason(err: styles.LoadError) []const u8 {
        return switch (err) {
            error.TooLarge => "too large",
            error.TooDeep => "nested too deep",
            error.TooMany => "too many styles",
            error.Malformed => "not a styles file (something ZON doesn't have)",
            error.InvalidStyle, error.ParseZon, error.OutOfMemory => @errorName(err),
        };
    }

    /// Looks at the file again when it's time and, while it doesn't
    /// load, draws why across the top of the frame's client area (an
    /// `alert`, with a Close). Call it after the app's widgets; what it
    /// read is `current()`'s from then on.
    /// The set it read is the app's from the next frame on
    /// (`Ui.styles`; before one has, the app's own stays): one read now
    /// asks for that frame at once.
    pub fn show(l: *LiveStyles, f: *Frame) !void {
        const reads = l.reads;
        // The frame's theme may be the set's, which a read replaces in
        // place: a copy for the rest of the frame.
        try keepTheme(f);
        const bar = try l.beginBar(f);
        try l.drawBar(f, bar);
        if (f.styles_slot) |slot| if (l.current()) |c| {
            slot.* = c;
        };
        if (l.reads != reads and l.current() != null) f.redrawIn(0);
    }

    /// `f.theme` and `theme_source` copied into the frame's arena (the
    /// made theme still told apart by pointer).
    fn keepTheme(f: *Frame) error{OutOfMemory}!void {
        const made = f.theme_made != null and f.theme == f.theme_made.?;
        const t = try f.arena.create(@TypeOf(f.theme.*));
        t.* = f.theme.*;
        f.theme = t;
        if (made) f.theme_made = t;
        if (f.theme_source) |src| {
            const c = try f.arena.create(@TypeOf(src.*));
            c.* = src.*;
            f.theme_source = c;
        }
    }
};

const testing = std.testing;
const t_ui = @import("../widgets/test_ui.zig");
const Color = @import("../render/color.zig").Color;
const Theme = @import("../core/theme.zig").Theme;

const good =
    \\.{ .styles = .{
    \\    .card = .{ .radius = 8, .background = .{ .solid = "#112233" } },
    \\} }
;
const better =
    \\.{ .styles = .{
    \\    .card = .{ .radius = 12, .background = .{ .solid = "#445566" } },
    \\    .button = .{ .padding = 6 },
    \\} }
;
const broken =
    \\.{ .styles = .{
    \\    .card = .{ .radius = 12, .background = .{ .solid = "#44556" } },
    \\} }
;

const Run = struct {
    t: t_ui.TestUi = undefined,
    f: Frame = undefined,

    /// A frame at `ms`: the app's background, then the look's bar.
    fn frame(r: *Run, look: *LiveStyles, ms: i64) !void {
        r.f = try r.t.frame(400, 300, 1);
        r.f.time_ms = ms;
        try r.f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = r.f.width, .h = r.f.height }, .color = r.f.theme.colors.background } });
        try look.show(&r.f);
    }

    fn alert(r: *Run) ?[]const u8 {
        for (r.f.semantics.nodes.items) |n| if (n.role == .alert) return n.label;
        return null;
    }
};

fn fill(look: *const LiveStyles) ?Color {
    const s = look.current() orelse return null;
    const card = s.get("card") orelse return null;
    return card.background.?.solid;
}

test "#957: a styles file is read, read again once it changes within recheck_ms; a broken save keeps the last good set and shows why after a second look; fixed, the bar goes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "look.zon", .data = good });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/look.zon", .{tmp.sub_path});
    var look: LiveStyles = try .init(testing.allocator, path);
    defer look.deinit();
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    r.t.ui.reduced_motion = true; // the bar at once
    try r.frame(&look, 0);
    try testing.expectEqual(Color.hex(0x112233), fill(&look).?);
    try testing.expect(r.alert() == null);
    try testing.expect(r.f.redraw_in.? <= 500); // keeps looking
    try r.f.end();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "look.zon", .data = better });
    try r.frame(&look, 300); // not looked at yet
    try testing.expectEqual(Color.hex(0x112233), fill(&look).?);
    try r.f.end();
    try r.frame(&look, 500);
    try testing.expectEqual(Color.hex(0x445566), fill(&look).?);
    try testing.expectEqual(@as(f32, 6), look.current().?.get("button").?.padding.?);
    try r.f.end();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "look.zon", .data = broken });
    try r.frame(&look, 1000); // doubted: a save caught halfway, perhaps
    try testing.expect(r.alert() == null);
    try testing.expect(r.f.redraw_in.? <= LiveStyles.doubt_ms);
    try r.f.end();
    try r.frame(&look, 1000 + LiveStyles.doubt_ms);
    try testing.expectEqual(Color.hex(0x445566), fill(&look).?); // the last good set
    const why = r.alert() orelse return error.TestExpectedAlert;
    try testing.expect(std.mem.indexOf(u8, why, "look.zon:2:") != null);
    try testing.expect(std.mem.indexOf(u8, why, "expected a color") != null);
    var close = false;
    for (r.f.semantics.nodes.items) |n| close = close or (n.role == .button and std.mem.eql(u8, n.label, "Close"));
    try testing.expect(close);
    try r.f.end();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "look.zon", .data = good });
    try r.frame(&look, 1600);
    try testing.expectEqual(Color.hex(0x112233), fill(&look).?);
    try testing.expect(!look.revealed);
    try r.f.end();
    try r.frame(&look, 1610); // slid out
    try testing.expect(r.alert() == null);
    try r.f.end();
}

test "#957: a styles file missing at first says so; one that's too deep says why in words" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/look.zon", .{tmp.sub_path});
    var look: LiveStyles = try .init(testing.allocator, path);
    defer look.deinit();
    try look.check(0);
    try testing.expect(look.current() == null);
    try testing.expect(std.mem.endsWith(u8, look.problem.?, "can't be read"));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "look.zon", .data = ".{.{.{.{.{.{.{.{.{.{.{.{.{.{.{.{.{}}}}}}}}}}}}}}}}}" });
    try look.check(1000);
    try testing.expect(std.mem.endsWith(u8, look.problem.?, "nested too deep"));
}

test "#957: out of memory while reading or loading a styles file leaks nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "look.zon", .data = good });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/look.zon", .{tmp.sub_path});
    const S = struct {
        fn run(gpa: std.mem.Allocator, p: []const u8) !void {
            var look: LiveStyles = try .init(gpa, p);
            defer look.deinit();
            try look.check(0);
            try testing.expect(look.current() != null);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, S.run, .{path});
}

test "#957: the set read is the app's (`Ui.styles`): the frame after a change draws with it, asked for at once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "look.zon", .data = good });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/look.zon", .{tmp.sub_path});
    var look: LiveStyles = try .init(testing.allocator, path);
    defer look.deinit();
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    try r.frame(&look, 0);
    try testing.expect(r.t.ui.styles == look.current().?);
    try testing.expect(r.f.redraw_in.? == 0); // read: a frame with it
    try r.f.end();
    try r.frame(&look, 16);
    try testing.expectEqual(Color.hex(0x112233), r.f.style("card").?.background.?.solid);
    try testing.expect(r.f.redraw_in.? > 0); // nothing new
    try r.f.end();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "look.zon", .data = better });
    try r.frame(&look, 600);
    try testing.expect(r.f.redraw_in.? == 0);
    try r.f.end();
    try r.frame(&look, 616);
    try testing.expectEqual(Color.hex(0x445566), r.f.style("card").?.background.?.solid);
    try r.f.end();
}

test "review of #997: a reload dropping the theme leaves the frame's theme where it was, a copy of the one it drew with" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var lit = Theme.light;
    lit.colors.background = .hex(0x123456);
    var made: styles.Styles = .{ .arena = .init(testing.allocator), .theme = lit, .names = &.{}, .styles = &.{} };
    defer made.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try made.write(&out.writer);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "look.zon", .data = out.written() });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/look.zon", .{tmp.sub_path});
    var look: LiveStyles = try .init(testing.allocator, path);
    defer look.deinit();
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    try r.frame(&look, 0);
    try r.f.end();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "look.zon", .data = good });
    r.f = try r.t.frame(400, 300, 1);
    r.f.time_ms = 600;
    try testing.expectEqual(Color.hex(0x123456), r.f.theme.colors.background); // the file's
    try look.show(&r.f);
    try testing.expect(look.current().?.theme == null); // read again
    const at = @intFromPtr(r.f.theme);
    const set = @intFromPtr(look.current().?);
    try testing.expect(at < set or at >= set + @sizeOf(styles.Styles));
    try testing.expectEqual(Color.hex(0x123456), r.f.theme.colors.background);
    try r.f.end();
}

test "review of #997: two watchers' error bars have ids of their own" {
    var a: LiveStyles = try .init(testing.allocator, "no/such/a.zon");
    defer a.deinit();
    var b: LiveStyles = try .init(testing.allocator, "no/such/b.zon");
    defer b.deinit();
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    r.t.ui.reduced_motion = true;
    try r.frame(&a, 0);
    try b.show(&r.f);
    var ids: [2]u64 = undefined;
    var n: usize = 0;
    for (r.f.semantics.nodes.items) |x| if (x.role == .button and std.mem.eql(u8, x.label, "Close")) {
        if (n < 2) ids[n] = @backingInt(x.id);
        n += 1;
    };
    try r.f.end();
    try testing.expectEqual(2, n);
    try testing.expect(ids[0] != ids[1]);
}
