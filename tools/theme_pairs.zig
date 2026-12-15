// SPDX-License-Identifier: MIT

//! `zig build theme-pairs`: writes docs/theme-pairs.json, every
//! foreground and background pair zui's widgets draw (`Theme.pairs`)
//! with its minimum and WCAG criterion, so tools outside Zig (the
//! website's theme builder) judge a theme as zui does. `zig build test`
//! fails while the committed file differs from what this writes.
//!
//! Spec: https://www.w3.org/TR/WCAG22/#contrast-minimum

const std = @import("std");
const zui = @import("zui");

/// Writes the JSON to the file named by the one argument.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.Usage;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try zui.theme_pairs.write(&out.writer);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = out.written() });
}

const testing = std.testing;

test "docs/theme-pairs.json is what zig build theme-pairs writes" {
    const gpa = testing.allocator;
    const committed = std.Io.Dir.cwd().readFileAlloc(testing.io, "docs/theme-pairs.json", gpa, .limited(1 << 20)) catch |err| {
        std.debug.print("docs/theme-pairs.json: {t}; run `zig build theme-pairs`\n", .{err});
        return err;
    };
    defer gpa.free(committed);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try zui.theme_pairs.write(&out.writer);
    if (!std.mem.eql(u8, committed, out.written())) {
        std.debug.print("docs/theme-pairs.json is out of step with Theme.pairs; run `zig build theme-pairs`\n", .{});
        return error.TestUnexpectedResult;
    }
}
