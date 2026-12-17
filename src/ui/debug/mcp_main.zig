// SPDX-License-Identifier: MIT

//! `zui-mcp <socket>`: the MCP adapter (`mcp.zig`) as a program an agent
//! starts. Reads MCP messages from stdin, a line each, and writes the
//! replies to stdout; tool calls go to the app's debug socket (the
//! argument, or `$ZUI_DEBUG_SOCKET`). See
//! https://forinda.github.io/z-ui-website/how-it-works/debug-server.

const std = @import("std");
const mcp = @import("mcp.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = init.minimal.args.vector;
    const path: []const u8 = if (args.len >= 2) std.mem.span(args[1]) else init.environ_map.get("ZUI_DEBUG_SOCKET") orelse {
        std.log.err("usage: zui-mcp <debug socket> (or set ZUI_DEBUG_SOCKET)", .{});
        std.process.exit(2);
    };
    var socket: mcp.Socket = .{ .path = path };

    try mcp.serveStdio(gpa, &socket, mcp.handle);
}
