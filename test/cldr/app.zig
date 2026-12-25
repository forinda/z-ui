// SPDX-License-Identifier: MIT

//! #797: an app writing a date in the locale it's given, for the size
//! check: built with every CLDR locale and with `-Dcldr-locales=en`.
//! Prints December's name in that locale.

const std = @import("std");
const zui = @import("zui");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const tag = if (args.len > 1) args[1] else "de";
    const l = zui.locale.parse(tag) orelse return error.Usage;
    var buf: [128]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    try out.interface.print("{s}\n", .{zui.cldr.datesFor(l).months[11]});
    try out.interface.flush();
}
