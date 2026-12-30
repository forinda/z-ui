// SPDX-License-Identifier: MIT

//! `zui-mcp [socket]`: the MCP adapter (`mcp.zig`) as a program an agent
//! starts. Reads MCP messages from stdin, a line each, and writes the
//! replies to stdout; tool calls go to the app's debug socket: the
//! argument, else `$ZUI_DEBUG_SOCKET`, else the one app running with a
//! socket in `$XDG_RUNTIME_DIR/zui` (Windows: `%LOCALAPPDATA%\\zui`, #1067; #944, `discover.zig`: none or
//! several is an error, listing them). See
//! https://zui.forinda.org/how-it-works/debug-server.

const std = @import("std");
const mcp = @import("debug/mcp.zig");
const discover = @import("debug/discover.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var found: [discover.max_found]discover.Found = undefined;
    const path: []const u8 = if (args.len >= 2) args[1] else init.environ_map.get("ZUI_DEBUG_SOCKET") orelse found: {
        const picked = discover.pick(discover.runtimeDir(init.environ_map), &found);
        switch (picked) {
            .one => |f| break :found f.path(),
            .no_runtime => std.log.err("usage: zui-mcp <debug socket> (or set ZUI_DEBUG_SOCKET; no " ++ discover.runtime_var ++ " to find apps in)", .{}),
            .none => std.log.err("no zui app is running (start one with ZUI_DEBUG=1), or name its socket: zui-mcp <debug socket>", .{}),
            .several => |got| {
                std.log.err("{d} zui apps are running; name one's socket: zui-mcp <debug socket>", .{got.total});
                for (found[0..got.len]) |*f| std.log.err("  {s} (pid {d}): {s}", .{ f.appId(), f.pid, f.path() });
                if (got.total > got.len) std.log.err("  and {d} more", .{got.total - got.len});
                if (got.cut) std.log.err("  (and maybe more: past the {d} entries zui looks at)", .{discover.max_scan});
            },
        }
        std.process.exit(picked.status());
    };
    var socket: mcp.Socket = .{ .path = path };

    try mcp.serveStdio(gpa, &socket, mcp.handle);
}
