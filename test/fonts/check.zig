// SPDX-License-Identifier: MIT

//! #888: the app built without zui's bundled sans is smaller than the
//! one with it by at least the fonts' size (Inter's three weights, about
//! 1.2 MB): turning `bundled_sans` off leaves them out of the binary.
//!
//!   check <with sans> <without sans>

const std = @import("std");

/// A little under Inter Regular, SemiBold and Bold together.
const fonts_bytes = 1_200_000;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.Usage;
    var sizes: [2]u64 = undefined;
    for (&sizes, args[1..3]) |*s, a| s.* = (try std.Io.Dir.cwd().statFile(init.io, a, .{})).size;
    if (sizes[0] < sizes[1] + fonts_bytes) {
        std.debug.print("with sans {d} bytes, without {d}\n", .{ sizes[0], sizes[1] });
        return error.BundledFontsNotLeftOut;
    }
}
