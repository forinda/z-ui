// SPDX-License-Identifier: MIT

//! `zui`: the command line for running zui apps' debug servers
//! (`debug/cli.zig`, #945), as `adb` is for Android. The apps are those
//! with a socket in `$XDG_RUNTIME_DIR/zui` (Windows: `%LOCALAPPDATA%\\zui`, #1067) (`debug/discover.zig`; an app
//! starts one with `ZUI_DEBUG=1`). `zui --help` lists the commands. See
//! https://zui.forinda.org/guide/debugging.

const std = @import("std");
const cli = @import("debug/cli.zig");
const discover = @import("debug/discover.zig");

pub fn main(init: std.process.Init) void {
    const gpa = init.gpa;
    const io = init.io;
    // #1067: Windows' arguments are UTF-16: std's conversion.
    const argv = init.minimal.args.toSlice(init.arena.allocator()) catch std.process.exit(1);
    const args = gpa.alloc([]const u8, argv.len -| 1) catch std.process.exit(1);
    for (args, argv[@min(1, argv.len)..]) |*a, v| a.* = v;

    var found: [discover.max_found]discover.Found = undefined;
    const apps: cli.Apps = if (discover.runtimeDir(init.environ_map)) |runtime| blk: {
        const got = discover.listing(runtime, &found);
        break :blk .{ .found = found[0..got.len], .total = got.total, .cut = got.cut };
    } else .{ .no_runtime = true };

    var out_buf: [16 << 10]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &out_buf);
    var err_buf: [4 << 10]u8 = undefined;
    var err = std.Io.File.stderr().writer(io, &err_buf);
    var real: cli.Real = .{ .io = io, .gpa = gpa };
    std.process.exit(cli.run(gpa, args, apps, &real, &out.interface, &err.interface));
}
