// SPDX-License-Identifier: MIT

//! `zui-mcp [socket]`: the MCP adapter (`mcp.zig`) as a program an agent
//! starts. Reads MCP messages from stdin, a line each, and writes the
//! replies to stdout; tool calls go to the app's debug socket: the
//! argument, else `$ZUI_DEBUG_SOCKET`, else the one app running with a
//! socket in `$XDG_RUNTIME_DIR/zui` (#944, `discover.zig`: none or
//! several is an error, listing them). See
//! https://zui.forinda.org/how-it-works/debug-server.

const std = @import("std");
const mcp = @import("mcp.zig");
const discover = @import("discover.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = init.minimal.args.vector;
    var found: [discover.max_found]discover.Found = undefined;
    const path: []const u8 = if (args.len >= 2) std.mem.span(args[1]) else init.environ_map.get("ZUI_DEBUG_SOCKET") orelse found: {
        const runtime = discover.runtimeDir(init.environ_map) orelse {
            std.log.err("usage: zui-mcp <debug socket> (or set ZUI_DEBUG_SOCKET; no XDG_RUNTIME_DIR to find apps in)", .{});
            std.process.exit(2);
        };
        const n = discover.list(runtime, &found);
        if (n == 1) break :found found[0].path();
        if (n == 0) {
            std.log.err("no zui app is running (start one with ZUI_DEBUG=1), or name its socket: zui-mcp <debug socket>", .{});
        } else {
            std.log.err("{d} zui apps are running; name one's socket: zui-mcp <debug socket>", .{n});
            for (found[0..n]) |*f| std.log.err("  {s} (pid {d}): {s}", .{ f.appId(), f.pid, f.path() });
        }
        std.process.exit(3);
    };
    var socket: mcp.Socket = .{ .path = path };

    try mcp.serveStdio(gpa, &socket, mcp.handle);
}
