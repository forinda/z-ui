// SPDX-License-Identifier: MIT

//! #797: the app built with every CLDR locale is bigger than the one
//! built with `-Dcldr-locales=en` by at least the other locales' tables:
//! naming locales leaves the rest out of the binary.
//!
//!   check <all locales> <en only>

const std = @import("std");

/// Well under the 419 other locales' names and patterns (about 3.9 MB).
const tables_bytes = 1_500_000;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.Usage;
    var sizes: [2]u64 = undefined;
    for (&sizes, args[1..3]) |*s, a| s.* = (try std.Io.Dir.cwd().statFile(init.io, a, .{})).size;
    if (sizes[0] < sizes[1] + tables_bytes) {
        std.debug.print("every locale {d} bytes, en only {d}\n", .{ sizes[0], sizes[1] });
        return error.LocalesNotLeftOut;
    }
}
