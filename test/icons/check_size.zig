// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Checks that an unused icon adds nothing to a binary: size.zig built
//! (ReleaseSmall, stripped) naming `house` of all of Lucide, `house` of
//! a set holding only it, and `house` and `folder` of all of Lucide.
//! The first two must be the same, byte for byte: the 2,000-odd icons
//! not named left no trace. The third must differ (folder's data is
//! in it, so the check would see an icon that went missing).
//!
//!   check_size <one of all> <one of one> <two of all>

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.Usage;
    var bins: [3][]u8 = undefined;
    for (&bins, args[1..4]) |*b, a| b.* = try std.Io.Dir.cwd().readFileAlloc(io, a, gpa, .limited(64 << 20));
    defer for (bins) |b| gpa.free(b);
    if (!std.mem.eql(u8, bins[0], bins[1]) or std.mem.eql(u8, bins[0], bins[2])) {
        std.debug.print("icon binaries: one of all {d} bytes, one of one {d}, two of all {d}\n", .{ bins[0].len, bins[1].len, bins[2].len });
        return error.UnusedIconsAddToTheBinary;
    }
}
