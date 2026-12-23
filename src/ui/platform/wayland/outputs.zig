// SPDX-License-Identifier: MIT

//! The compositor's outputs (monitors), for surfaces placed on one:
//! layer surfaces (#807) and lock surfaces (#808). Each `wl_output`
//! global is recorded as it's announced, bound once something needs
//! outputs (`bindAll`; later ones at once), and known by its connector
//! name ("DP-1", the v4 `name` event). A global removed is released.
//!
//! Untrusted: names cut at `max_name` on a character, empty when not
//! UTF-8; at most `max_outputs` outputs (more ignored, logged once).
//!
//! Spec: https://wayland.app/protocols/wayland#wl_output
// ponytail: names only (no geometry, modes or scale): enough to pick
// one. Outputs below v4 have no name and are never matched. Outputs
// past `max_outputs` are left out for good, even once one goes.

const std = @import("std");
const Connection = @import("Connection.zig");
const wire = @import("wire.zig");
const keep = @import("foreign.zig").keep;
const log = std.log.scoped(.wayland);

pub const max_outputs = 16;
pub const max_name = 64;

const op = struct {
    const registry_bind = 0;
    const release = 0; // v3
    const name = 4; // event, v4
};

pub const Output = struct {
    /// The registry's name for the global.
    global: u32,
    version: u32,
    /// Bound object; 0 until `bindAll`.
    id: u32 = 0,
    name_buf: [max_name]u8 = undefined,
    name_len: u8 = 0,

    pub fn name(o: *const Output) []const u8 {
        return o.name_buf[0..o.name_len];
    }
};

pub const Outputs = struct {
    items: [max_outputs]Output = undefined,
    len: usize = 0,
    /// Bound as they come (`bindAll` was called).
    bound: bool = false,
    warned: bool = false,

    pub fn slice(o: *Outputs) []Output {
        return o.items[0..o.len];
    }

    /// A `wl_output` global announced.
    pub fn add(o: *Outputs, c: *Connection, registry: u32, global: u32, version: u32) Connection.Error!void {
        if (version == 0) return; // no such version: binding it ends the connection
        if (o.len == max_outputs) {
            if (!o.warned) log.info("over {d} outputs: the rest ignored", .{max_outputs});
            o.warned = true;
            return;
        }
        o.items[o.len] = .{ .global = global, .version = version };
        o.len += 1;
        if (o.bound) try bind(&o.items[o.len - 1], c, registry);
    }

    /// Binds every output, and those announced later as they come.
    pub fn bindAll(o: *Outputs, c: *Connection, registry: u32) Connection.Error!void {
        o.bound = true;
        for (o.slice()) |*out| if (out.id == 0) try bind(out, c, registry);
    }

    fn bind(out: *Output, c: *Connection, registry: u32) Connection.Error!void {
        const v: u32 = @min(out.version, 4);
        out.id = try c.newObject(.wl_output);
        try c.request(registry, op.registry_bind, .{ out.global, "wl_output", v, out.id });
    }

    /// Takes an output's event: whether it was one.
    pub fn handle(o: *Outputs, obj: u32, opcode: u16, r: *wire.Reader) wire.Reader.Error!bool {
        if (obj == 0) return false;
        for (o.slice()) |*out| if (out.id == obj) {
            if (opcode == op.name) out.name_len = @intCast(keep(&out.name_buf, try r.string()));
            return true;
        };
        return false;
    }

    /// A global gone: if it was an output, released and forgotten; its
    /// object id (0 if never bound), else null.
    pub fn remove(o: *Outputs, c: *Connection, global: u32) Connection.Error!?u32 {
        for (o.slice(), 0..) |out, i| if (out.global == global) {
            if (out.id != 0 and out.version >= 3) try c.request(out.id, op.release, .{});
            std.mem.copyForwards(Output, o.items[i .. o.len - 1], o.items[i + 1 .. o.len]);
            o.len -= 1;
            return out.id;
        };
        return null;
    }

    /// The bound output named `name`, else null.
    pub fn find(o: *Outputs, name: []const u8) ?u32 {
        if (name.len == 0) return null;
        for (o.slice()) |*out| if (out.id != 0 and std.mem.eql(u8, out.name(), name)) return out.id;
        return null;
    }
};
