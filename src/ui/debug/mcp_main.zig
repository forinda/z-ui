// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `zui-mcp <socket>`: the MCP adapter (`mcp.zig`) as a program an agent
//! starts. Reads MCP messages from stdin, a line each, and writes the
//! replies to stdout; tool calls go to the app's debug socket (the
//! argument, or `$ZUI_DEBUG_SOCKET`). See
//! https://forinda.github.io/z-ui-website/how-it-works/debug-server.

const std = @import("std");
const linux = std.os.linux;
const mcp = @import("mcp.zig");

/// Longest message read from the agent.
const max_line = 1 << 20;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = init.minimal.args.vector;
    const path: []const u8 = if (args.len >= 2) std.mem.span(args[1]) else init.environ_map.get("ZUI_DEBUG_SOCKET") orelse {
        std.log.err("usage: zui-mcp <debug socket> (or set ZUI_DEBUG_SOCKET)", .{});
        std.process.exit(2);
    };
    var socket: mcp.Socket = .{ .path = path };

    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(gpa);
    var buf: [64 << 10]u8 = undefined;
    while (true) {
        while (std.mem.indexOfScalar(u8, pending.items, '\n')) |end| {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const line = std.mem.trim(u8, pending.items[0..end], " \t\r");
            if (line.len > 0) if (try mcp.handle(arena.allocator(), line, &socket)) |reply| {
                writeAll(reply);
                writeAll("\n");
            };
            pending.replaceRangeAssumeCapacity(0, end + 1, &.{});
        }
        if (pending.items.len > max_line) {
            std.log.err("a message over {d} bytes; stopping", .{max_line});
            return;
        }
        const n = linux.read(0, &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) { // EOF: the agent is done; a last line without newline still counts
                if (pending.items.len == 0 or pending.items[pending.items.len - 1] == '\n') return;
                try pending.append(gpa, '\n');
            } else try pending.appendSlice(gpa, buf[0..n]),
            .INTR => {},
            else => return error.ReadFailed,
        }
    }
}

fn writeAll(bytes: []const u8) void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = linux.write(1, bytes[done..].ptr, bytes.len - done);
        switch (linux.errno(n)) {
            .SUCCESS => done += n,
            .INTR => {},
            else => std.process.exit(1), // the agent went away
        }
    }
}
