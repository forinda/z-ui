// SPDX-License-Identifier: MIT

//! What `zui dev` (#1149) brings back across a restart, beside what the
//! app keeps itself (`Persisted`, `WindowState`): the focused widget and
//! every scroll view's offset, by widget id. An app started with
//! `ZUI_DEBUG=dev` reads `.zui/dev.state` in the folder it runs in (`zui
//! dev`'s project: the app's own folder, no file anywhere else) as it
//! starts and writes it when `zui dev` asks it to quit for a rebuild.
//!
//! The file is text, a line each: `focus <id>`, `scroll <id> <x> <y>`
//! (ids in hex). Untrusted: at most `max_bytes`, `max_scrolls` scrolls;
//! a line that doesn't read passed over.
//!
//! ponytail: no route; an app with a `Router` keeps its own (a deep link
//! through `Route.fromUri` works across restarts too).

const std = @import("std");
const Id = @import("id.zig").Id;
const Scroll = @import("scroll.zig").Scroll;

/// Where, from the folder the app runs in.
pub const path = ".zui/dev.state";

pub const max_bytes = 64 << 10;
pub const max_scrolls = 256;

/// What a file holds.
pub const State = struct {
    focus: ?Id = null,
    scroll_ids: [max_scrolls]Id = undefined,
    scrolls: [max_scrolls][2]f64 = undefined,
    len: usize = 0,
};

/// Reads a dev state's text.
pub fn parse(bytes: []const u8) State {
    var st: State = .{};
    var lines = std.mem.splitScalar(u8, bytes[0..@min(bytes.len, max_bytes)], '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const what = words.next() orelse continue;
        const id = std.fmt.parseInt(u64, words.next() orelse continue, 16) catch continue;
        if (id == 0) continue;
        if (std.mem.eql(u8, what, "focus")) {
            st.focus = @fromBackingInt(@intCast(id));
        } else if (std.mem.eql(u8, what, "scroll") and st.len < max_scrolls) {
            const x = std.fmt.parseFloat(f64, words.next() orelse continue) catch continue;
            const y = std.fmt.parseFloat(f64, words.next() orelse continue) catch continue;
            if (!std.math.isFinite(x) or !std.math.isFinite(y) or @abs(x) > 1e9 or @abs(y) > 1e9) continue;
            st.scroll_ids[st.len] = @fromBackingInt(@intCast(id));
            st.scrolls[st.len] = .{ x, y };
            st.len += 1;
        }
    }
    return st;
}

/// Writes `focus` and `scrolls` as a dev state's text.
pub fn write(w: *std.Io.Writer, focus: Id, ids: []const Id, scrolls: []const Scroll) std.Io.Writer.Error!void {
    if (focus != .none) try w.print("focus {x}\n", .{@backingInt(focus)});
    for (ids, scrolls) |id, sc| try w.print("scroll {x} {d} {d}\n", .{ @backingInt(id), sc.x, sc.y });
}

const testing = std.testing;

test "dev state: written and read back; hostile lines passed over" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try write(&w, @fromBackingInt(@intCast(0xabc)), &.{@fromBackingInt(@intCast(7))}, &.{.{ .x = 1.5, .y = 320 }});
    const st = parse(w.buffered());
    try testing.expectEqual(@as(Id, @fromBackingInt(@intCast(0xabc))), st.focus.?);
    try testing.expectEqual(1, st.len);
    try testing.expectEqual(@as(f64, 320), st.scrolls[0][1]);
    const bad = parse("focus\nfocus zz\nscroll 1 nan 0\nscroll 2 1\nscroll 0 1 1\nscroll 3 1e20 1\nother 4 1 1\nscroll 5 2 3");
    try testing.expect(bad.focus == null);
    try testing.expectEqual(1, bad.len);
    try testing.expectEqual(@as(Id, @fromBackingInt(@intCast(5))), bad.scroll_ids[0]);
}
