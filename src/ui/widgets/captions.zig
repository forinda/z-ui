// SPDX-License-Identifier: MIT

//! Captions (#995): the cues of a `media.subtitles.Track` showing at a time, drawn over a video's rect as WebVTT's
//! rendering rules place them (§7.2, horizontal cues): each cue a box `size`% of the video's width at its computed
//! position and position alignment, its lines aligned in it by its text alignment; a cue with `line` auto stacked
//! from the bottom up (the first lowest), one with a percentage line at that height by its line alignment, one with
//! a line number that many lines from the top (negative: from the bottom). Each line on a backdrop, the theme's
//! text on its background, so it reads over any picture; bold and italic from the cue's tags.
//!
//!     var buf: [8]usize = undefined;
//!     try zui.widgets.captions(f, @src(), video_rect, &track, player.clock.at(now), .{});
//!
//! Screen readers hear the cues through one `status` node (a live region) holding their text: each new cue is read
//! as it shows.
//!
//! ponytail: vertical cues drawn as horizontal ones; regions (and their scrolling) not used; underline and ruby
//! text left out, a voice's name not shown; a cue's lines wrap within its box left-aligned past its first.
//!
//! Spec: https://www.w3.org/TR/webvtt1/#rendering

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const subtitles = @import("../media/subtitles.zig");
const rich_label = @import("rich_label.zig");

/// How captions draw: their key, text size and backdrop.
pub const Options = struct {
    /// Text size in logical pixels; null: 5% of the video's height, 12 to 48.
    size: ?f32 = null,
    /// The backdrop's opacity (high contrast: opaque): at 0.9 the text holds 4.5:1 over light and dark pictures
    /// alike (audited over both).
    backdrop: f32 = 0.9,
    /// Tells captions built by the same call apart.
    key: u64 = 0,
};

/// Cues drawn at once at most; the rest wait their turn.
pub const max_cues = 8;

/// The cues of `track` showing at `t_ns` drawn over `rect` (the video's frame as shown).
pub fn captions(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, track: *const subtitles.Track, t_ns: i64, opts: Options) !void {
    var buf: [max_cues]usize = undefined;
    const showing = track.active(t_ns, &buf);
    if (showing.len == 0 or rect.w <= 0 or rect.h <= 0) return;
    const c = f.theme.colors;
    const logical = opts.size orelse std.math.clamp(rect.h / f.scale * 0.05, 12, 48);
    const pad = @round(logical * 0.25 * f.scale);
    const high_contrast = f.theme.level == .aaa;
    const back = c.background.fade(if (high_contrast) 1 else std.math.clamp(opts.backdrop, 0, 1));
    var spoken: std.ArrayList(u8) = .empty;
    // What auto cues have taken from the bottom.
    var stacked: f32 = @round(rect.h * 0.05);
    var placed: usize = 0;
    var boxes: [max_cues]Rect = undefined;
    // Nothing drawn outside the video, a cue taller than it cut.
    try f.draw(.{ .push_clip = rect });
    for (showing) |ci| {
        const cue = track.cues[ci];
        const lines = try linesOf(f.arena, cue.text);
        if (lines.len == 0) continue;
        // The box across (§7.2 steps 3-6): its width and left edge as percentages of the video's.
        const pos = cue.computedPosition();
        const palign = cue.computedPositionAlign();
        const max_size: f64 = switch (palign) {
            .line_left => 100 - pos,
            .line_right => pos,
            else => if (pos <= 50) 2 * pos else 2 * (100 - pos),
        };
        const size = @min(cue.size, max_size);
        const left: f64 = switch (palign) {
            .line_left => pos,
            .line_right => pos - size,
            else => pos - size / 2,
        };
        const box_w: f32 = @floatCast(rect.w * size / 100);
        const box_x: f32 = rect.x + @as(f32, @floatCast(rect.w * left / 100));
        if (box_w <= 2 * pad) continue;
        // Its lines' sizes.
        var heights: [max_lines]f32 = undefined;
        var widths: [max_lines]f32 = undefined;
        var total: f32 = 0;
        for (lines, 0..) |l, k| {
            const content = try rich_label.content(f, l.text, l.spans, .{ .size = logical });
            widths[k] = @min(@ceil(content.max_width) + 2 * pad, box_w);
            heights[k] = content.height(content.ctx, widths[k] - 2 * pad) + 2 * pad / 2;
            total += heights[k];
        }
        // Up and down.
        var top: f32 = undefined;
        if (cue.line) |n| {
            if (cue.snap) {
                const step = heights[0];
                top = if (n >= 0) rect.y + @as(f32, @floatCast(n)) * step else rect.y + rect.h + @as(f32, @floatCast(n + 1)) * step - total;
            } else {
                const at = rect.y + @as(f32, @floatCast(rect.h * n / 100));
                top = switch (cue.line_align) {
                    .start => at,
                    .center => at - total / 2,
                    .end => at - total,
                };
            }
        } else {
            top = rect.y + rect.h - stacked - total;
            stacked += total + pad;
        }
        top = @round(std.math.clamp(top, rect.y, @max(rect.y, rect.y + rect.h - total)));
        var y = top;
        for (lines, 0..) |l, k| {
            // Lines past the video's bottom left out.
            if (y + @round(heights[k]) > rect.y + rect.h) break;
            const w = widths[k];
            const x = switch (cue.text_align) {
                .start, .left => box_x,
                .end, .right => box_x + box_w - w,
                .center => box_x + (box_w - w) / 2,
            };
            const line_rect: Rect = .{ .x = @round(x), .y = y, .w = @round(w), .h = @round(heights[k]) };
            try f.draw(.{ .rect = .{ .bounds = line_rect, .color = back, .radius = .all(@round(pad / 2)) } });
            const inner: Rect = .{ .x = line_rect.x + pad, .y = line_rect.y + pad / 2, .w = line_rect.w - 2 * pad, .h = line_rect.h - pad };
            _ = try rich_label.richLabel(f, src, inner, l.text, l.spans, .{ .key = opts.key *% 4099 +% ci *% 64 +% k, .size = logical, .inert = true, .style = .{ .colors = .{ .text = c.text } } });
            y += line_rect.h;
        }
        if (y == top) continue;
        boxes[placed] = .{ .x = box_x, .y = top, .w = box_w, .h = y - top };
        placed += 1;
        for (lines) |l| {
            if (spoken.items.len > 0) try spoken.append(f.arena, '\n');
            try spoken.appendSlice(f.arena, l.text);
        }
    }
    try f.draw(.pop_clip);
    if (placed == 0) return;
    var all = boxes[0];
    for (boxes[1..placed]) |b| {
        const x1 = @max(all.x + all.w, b.x + b.w);
        const y1 = @max(all.y + all.h, b.y + b.h);
        all.x = @min(all.x, b.x);
        all.y = @min(all.y, b.y);
        all.w = x1 - all.x;
        all.h = y1 - all.y;
    }
    try f.describe(.{ .role = .status, .label = spoken.items, .bounds = all });
}

/// A cue's lines at most.
const max_lines = 16;

const Line = struct { text: []const u8, spans: []const rich_label.Span };

/// A cue's text as lines of plain text with bold and italic spans (ruby text left out), at most `max_lines`.
fn linesOf(a: std.mem.Allocator, cue_text: []const u8) error{OutOfMemory}![]Line {
    const runs = subtitles.runs(a, cue_text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var lines: std.ArrayList(Line) = .empty;
    var text: std.ArrayList(u8) = .empty;
    var spans: std.ArrayList(rich_label.Span) = .empty;
    for (runs) |r| {
        if (r.ruby_text) continue;
        var rest = r.text;
        while (rest.len > 0) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const piece = rest[0 .. nl orelse rest.len];
            if (piece.len > 0 and (r.bold or r.italic)) try spans.append(a, .{ .start = @intCast(text.items.len), .end = @intCast(text.items.len + piece.len), .style = .{ .bold = r.bold, .italic = r.italic } });
            try text.appendSlice(a, piece);
            if (nl) |k| {
                try endLine(a, &lines, &text, &spans);
                rest = rest[k + 1 ..];
            } else rest = "";
        }
    }
    try endLine(a, &lines, &text, &spans);
    return lines.items[0..@min(lines.items.len, max_lines)];
}

fn endLine(a: std.mem.Allocator, lines: *std.ArrayList(Line), text: *std.ArrayList(u8), spans: *std.ArrayList(rich_label.Span)) error{OutOfMemory}!void {
    if (std.mem.trim(u8, text.items, " \t").len > 0) try lines.append(a, .{ .text = try text.toOwnedSlice(a), .spans = try spans.toOwnedSlice(a) });
    text.* = .empty;
    spans.* = .empty;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const Theme = @import("../core/theme.zig").Theme;
const ms = std.time.ns_per_ms;

const video: Rect = .{ .x = 0, .y = 0, .w = 480, .h = 270 };

fn backdrops(f: *Ui.Frame) ![]Rect {
    var out: std.ArrayList(Rect) = .empty;
    for (f.list.commands.items) |cmd| switch (cmd) {
        .rect => |r| if (r.color.a < 255 and r.color.a > 0) try out.append(f.arena, r.bounds),
        else => {},
    };
    return out.items;
}

test "#995: cues at a time over the video: auto ones stacked from the bottom, centred; a percentage line; nothing between cues" {
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n" ++
        "00:01.000 --> 00:05.000\nFirst <b>cue</b>\n\n" ++
        "00:02.000 --> 00:05.000\nSecond\n\n" ++
        "00:02.000 --> 00:05.000 line:10% align:left position:10% size:30%\nTop left\n", .{});
    defer tr.deinit();
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    {
        var f = try t.frame(480, 270, 1);
        try captions(&f, @src(), video, &tr, 500 * ms, .{});
        try testing.expectEqual(0, (try backdrops(&f)).len);
        try f.end();
    }
    var f = try t.frame(480, 270, 1);
    try captions(&f, @src(), video, &tr, 3000 * ms, .{});
    const b = try backdrops(&f);
    try testing.expectEqual(3, b.len);
    // "First cue" lowest, centred; "Second" over it.
    try testing.expect(@abs(b[0].x + b[0].w / 2 - 240) <= 1);
    try testing.expect(b[0].y + b[0].h <= 270 and b[0].y + b[0].h >= 270 - 270 * 0.05 - 1);
    try testing.expect(b[1].y + b[1].h <= b[0].y);
    // Top left: its line's top at 10% of the height, its box's left edge at 10% of the width.
    try testing.expectEqual(@as(f32, 27), b[2].y);
    try testing.expectEqual(@as(f32, 48), b[2].x);
    // One status node with their text.
    const n = for (f.semantics.nodes.items) |n| {
        if (n.role == .status) break n;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings("First cue\nSecond\nTop left", n.label);
    try f.end();
}

test "#995: a line number from the top or the bottom; two lines in a cue; ruby text and empty cues left out" {
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n" ++
        "00:00.000 --> 00:05.000 line:0\nat the top\n\n" ++
        "00:00.000 --> 00:05.000 line:-1\nat the bottom\n\n" ++
        "00:00.000 --> 00:05.000 line:50%,center\none\n<i>two</i> <ruby>a<rt>b</rt></ruby>\n\n" ++
        "00:00.000 --> 00:05.000\n   \n", .{});
    defer tr.deinit();
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(480, 270, 1);
    try captions(&f, @src(), video, &tr, 1000 * ms, .{});
    const b = try backdrops(&f);
    try testing.expectEqual(4, b.len);
    try testing.expectEqual(@as(f32, 0), b[0].y);
    try testing.expectEqual(@as(f32, 270), b[1].y + b[1].h);
    // The two-line cue centred on the middle.
    try testing.expect(@abs((b[2].y + b[3].y + b[3].h) / 2 - 135) <= 1);
    const n = for (f.semantics.nodes.items) |n| {
        if (n.role == .status) break n;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings("at the top\nat the bottom\none\ntwo a", n.label);
    try f.end();
}

test "#995: a cue taller than the video stays inside it, drawing and node alike" {
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n00:00.000 --> 00:05.000\na\nb\nc\nd\ne\nf\ng\nh\n", .{});
    defer tr.deinit();
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const small: Rect = .{ .x = 10, .y = 20, .w = 200, .h = 60 };
    var f = try t.frame(480, 270, 1);
    try captions(&f, @src(), small, &tr, 1000 * ms, .{ .size = 14 });
    for (try backdrops(&f)) |b| try testing.expect(b.y >= small.y and b.y + b.h <= small.y + small.h);
    const n = for (f.semantics.nodes.items) |n| {
        if (n.role == .status) break n;
    } else return error.TestUnexpectedResult;
    try testing.expect(n.bounds.y >= small.y and n.bounds.y + n.bounds.h <= small.y + small.h);
    try f.end();
}

test "#995: goldens dark, light and high contrast; audited" {
    const golden = @import("../render/golden.zig");
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n00:00.000 --> 00:05.000\nThe <i>quick</i> brown fox\n<b>jumps</b> over\n\n00:00.000 --> 00:05.000 line:0 align:right position:100% size:50%\n[door creaks]\n", .{});
    defer tr.deinit();
    inline for (.{ .{ "dark", Theme.dark }, .{ "light", Theme.light }, .{ "high_contrast", Theme.dark.highContrast() } }) |v| {
        var t: t_ui.TestUi = undefined;
        try t.init();
        defer t.deinit();
        t.ui.theme = v[1];
        var f = try t.frame(320, 180, 1);
        // A picture of stripes, bright and dark, under the captions.
        for (0..8) |k| try f.draw(.{ .rect = .{ .bounds = .{ .x = @floatFromInt(k * 40), .y = 0, .w = 40, .h = 180 }, .color = if (k % 2 == 0) .hex(0xF5E6C8) else .hex(0x1B2838) } });
        try captions(&f, @src(), .{ .x = 0, .y = 0, .w = 320, .h = 180 }, &tr, 1000 * ms, .{});
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, "captions_" ++ v[0]);
        var found = try @import("../core/audit.zig").audit(testing.allocator, .fromFrame(&f, b));
        defer found.deinit();
        try found.expectAccessible(.{});
    }
}

test "#995: out of memory drawing captions leaves nothing behind" {
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n00:00.000 --> 00:05.000\nA <b>b</b>\nc\n", .{});
    defer tr.deinit();
    const Run = struct {
        fn run(gpa: std.mem.Allocator, track: *const subtitles.Track) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var f = try ui.begin(320, 180, 1);
            try captions(&f, @src(), video, track, 1000 * ms, .{});
            try f.end();
        }
    };
    try testing.checkAllAllocationFailures(t_ui.no_growth, Run.run, .{&tr});
}
