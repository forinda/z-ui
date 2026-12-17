// SPDX-License-Identifier: MIT

//! `zui-docs-mcp [--site <url>]`: the z-ui docs as MCP tools
//! (`debug/docs_mcp.zig`), on stdio, for AI tools. Reads the published
//! site (https://forinda.github.io/z-ui-website/, or `--site` /
//! `$ZUI_DOCS_SITE`) over HTTPS; the examples' sources are embedded when
//! built (`zig build docs-mcp`). See
//! https://forinda.github.io/z-ui-website/guide/getting-started.

const std = @import("std");
const mcp = @import("debug/mcp.zig");
const docs_mcp = @import("debug/docs_mcp.zig");
const Net = @import("net/Net.zig");
const embedded = @import("docs_examples");

/// The examples, as `zig build` embedded them.
const examples = blk: {
    var all: [embedded.names.len]docs_mcp.Example = undefined;
    for (&all, embedded.names, embedded.sources) |*e, name, source| e.* = .{ .name = name, .source = source };
    const out = all;
    break :blk out;
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = init.minimal.args.vector;
    var site: []const u8 = init.environ_map.get("ZUI_DOCS_SITE") orelse docs_mcp.default_site;
    if (args.len >= 3 and std.mem.eql(u8, std.mem.span(args[1]), "--site")) site = std.mem.span(args[2]) else if (args.len > 1) {
        std.log.err("usage: zui-docs-mcp [--site <url>] (or set ZUI_DOCS_SITE)", .{});
        std.process.exit(2);
    }
    site = std.mem.trimEnd(u8, site, "/");
    if (!std.mem.startsWith(u8, site, "https://") and !std.mem.startsWith(u8, site, "http://")) {
        std.log.err("the site must be an http or https URL: {s}", .{site});
        std.process.exit(2);
    }

    var net: Net = .init(gpa);
    defer net.deinit();
    net.io = init.io;
    var http: docs_mcp.Http = .{ .net = &net, .io = init.io };
    var docs = docs_mcp.Docs(*docs_mcp.Http).init(gpa, &http, site, &examples);
    defer docs.deinit();
    try mcp.serveStdio(gpa, &docs, docs_mcp.handle);
}
