// SPDX-License-Identifier: MIT

//! The compositor's outputs (monitors): for surfaces placed on one,
//! layer surfaces (#807) and lock surfaces (#808), and listed for the
//! app (#924, `Frame.outputs`). Each `wl_output` global is recorded as
//! it's announced, bound once something needs outputs (`bindAll`, or
//! `watch` when a frame first lists them; later ones at once), and known
//! by its connector name ("DP-1", the v4 `name` event). Its description,
//! current mode, scale and transform are double-buffered until its
//! `done` (below v2, which has no `done`, taken at once), and listed
//! from its first. Listed, each gets a zxdg_output_v1 where
//! xdg-output-unstable-v1 is offered: its logical size (and from v2 its
//! name and description, for a wl_output below v4 without them), held
//! for its own `done` below v3, else for wl_output's. Changes count only
//! while listed. A global removed is released, its xdg_output destroyed
//! first.
//!
//! Untrusted: names cut at `max_name` and descriptions at
//! `max_description` on a character, empty when not UTF-8; sizes under
//! 0 are 0, a scale under 1 is 1, a transform not one of the 8 none;
//! at most `max_outputs` outputs (more ignored, logged once).
//!
//! Spec: https://wayland.app/protocols/wayland#wl_output,
//! https://wayland.app/protocols/xdg-output-unstable-v1
// ponytail: no position, make, model or refresh rate, and `primary`
// unknown (kde_primary_output_v1 would say). Outputs below v4 have no
// name, so are never matched, until listed with xdg-output v2's. Outputs past `max_outputs` are left out
// for good, even once one goes. xdg_output ids aren't named in the wire
// trace. A wl_output below v2 (no done) beside xdg-output v3 (none of
// its own) takes its logical size with its next event.

const std = @import("std");
const Connection = @import("Connection.zig");
const wire = @import("wire.zig");
const keep = @import("foreign.zig").keep;
const Listed = @import("../frame.zig").Output;
const log = std.log.scoped(.wayland);

pub const max_outputs = 16;
pub const max_name = Listed.max_name;
pub const max_description = Listed.max_description;
/// zxdg_output_manager_v1's version bound at most.
pub const xdg_version = 3;

const op = struct {
    const registry_bind = 0;
    const release = 0; // v3
    const geometry = 0; // events
    const mode = 1;
    const done = 2; // v2
    const scale = 3; // v2
    const name = 4; // v4
    const description = 5; // v4
    const get_xdg_output = 1; // zxdg_output_manager_v1
    const xdg_destroy = 0; // zxdg_output_v1
    const xdg_logical_size = 1; // event
    const xdg_done = 2; // event, below v3
    const xdg_name = 3; // event, v2
    const xdg_description = 4; // event, v2
};

/// What an output's xdg_output says.
const Xdg = struct {
    /// Its logical size; 0 none.
    width: i32 = 0,
    height: i32 = 0,
    /// Its description (v2): listed when wl_output gives none.
    description_buf: [max_description]u8 = undefined,
    description_len: u16 = 0,
};

/// What an output's events say; double-buffered until its `done`.
const State = struct {
    description_buf: [max_description]u8 = undefined,
    description_len: u16 = 0,
    /// The current mode, in pixels.
    mode_width: i32 = 0,
    mode_height: i32 = 0,
    scale: i32 = 1,
    transform: u32 = 0,
    /// Its xdg_output's, as last applied.
    xdg: Xdg = .{},
};

pub const Output = struct {
    /// The registry's name for the global.
    global: u32,
    version: u32,
    /// Bound object; 0 until `bindAll`.
    id: u32 = 0,
    /// Its zxdg_output_v1; 0 none.
    xdg: u32 = 0,
    name_buf: [max_name]u8 = undefined,
    name_len: u8 = 0,
    pending: State = .{},
    current: State = .{},
    /// Its xdg_output's events until they're applied: by its own `done`
    /// below v3, else by wl_output's.
    xdg_pending: Xdg = .{},
    /// Its first `done` came (below v2: its first event).
    listed: bool = false,

    pub fn name(o: *const Output) []const u8 {
        return o.name_buf[0..o.name_len];
    }

    /// As `Frame.outputs` lists it, its strings `o`'s.
    pub fn listing(o: *const Output) Listed {
        const s = &o.current;
        const x = &s.xdg;
        const turned = s.transform % 2 == 1; // 90 and 270, flipped or not
        const mode_w = if (turned) s.mode_height else s.mode_width;
        const mode_h = if (turned) s.mode_width else s.mode_height;
        var out: Listed = .{
            .name = o.name(),
            .description = if (s.description_len > 0) s.description_buf[0..s.description_len] else x.description_buf[0..x.description_len],
            .width = @divTrunc(mode_w, s.scale),
            .height = @divTrunc(mode_h, s.scale),
            .scale = @floatFromInt(s.scale),
        };
        if (x.width > 0 and x.height > 0) {
            out.width = x.width;
            out.height = x.height;
            // In 1/120 steps, as fractional-scale-v1's.
            if (mode_w > 0) {
                const steps = @round(@as(f32, @floatFromInt(mode_w)) / @as(f32, @floatFromInt(x.width)) * 120);
                if (steps >= 1) out.scale = steps / 120;
            }
        }
        return out;
    }
};

pub const Outputs = struct {
    items: [max_outputs]Output = undefined,
    len: usize = 0,
    /// Bound as they come (`bindAll` was called).
    bound: bool = false,
    warned: bool = false,
    /// A frame lists them (`watch`); the zxdg_output_manager_v1 bound
    /// then, 0 none, and its version.
    watching: bool = false,
    xdg_manager: u32 = 0,
    xdg_version: u32 = 0,
    /// Bumped while watching at each `done` and removal of a listed
    /// output: a frame.
    changes: u32 = 0,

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
        o.items[o.len] = .{ .global = global, .version = @min(version, 4) };
        o.len += 1;
        if (o.bound) try o.bind(&o.items[o.len - 1], c, registry);
    }

    /// Binds every output, and those announced later as they come.
    pub fn bindAll(o: *Outputs, c: *Connection, registry: u32) Connection.Error!void {
        o.bound = true;
        for (o.slice()) |*out| if (out.id == 0) try o.bind(out, c, registry);
    }

    /// Lists them from now on (`Frame.outputs`): every output bound, each
    /// with an xdg_output from `xdg_manager` (0 none, a
    /// zxdg_output_manager_v1 bound at `version`).
    pub fn watch(o: *Outputs, c: *Connection, registry: u32, xdg_manager: u32, version: u32) Connection.Error!void {
        if (o.watching) return;
        o.watching = true;
        o.xdg_manager = xdg_manager;
        o.xdg_version = version;
        // Outputs already listed (bound for layer or lock surfaces) show
        // at once: no event may come to say so.
        for (o.slice()) |out| if (out.listed) {
            o.changed();
            break;
        };
        for (o.slice()) |*out| if (out.id != 0) try o.getXdg(out, c);
        try o.bindAll(c, registry);
    }

    fn bind(o: *Outputs, out: *Output, c: *Connection, registry: u32) Connection.Error!void {
        out.id = try c.newObject(.wl_output);
        try c.request(registry, op.registry_bind, .{ out.global, "wl_output", out.version, out.id });
        try o.getXdg(out, c);
    }

    fn getXdg(o: *Outputs, out: *Output, c: *Connection) Connection.Error!void {
        if (o.xdg_manager == 0) return;
        out.xdg = try c.newId();
        try c.request(o.xdg_manager, op.get_xdg_output, .{ out.xdg, out.id });
    }

    /// Takes an output's or its xdg_output's event: whether it was one.
    pub fn handle(o: *Outputs, obj: u32, opcode: u16, r: *wire.Reader) wire.Reader.Error!bool {
        if (obj == 0) return false;
        for (o.slice()) |*out| {
            const p = &out.pending;
            if (out.id == obj) {
                switch (opcode) {
                    op.geometry => {
                        for (0..5) |_| _ = try r.int(); // x, y, mm, subpixel
                        _ = try r.string(); // make
                        _ = try r.string(); // model
                        const t = try r.int();
                        p.transform = if (t >= 0 and t <= 7) @intCast(t) else 0;
                    },
                    op.mode => {
                        const flags = try r.uint();
                        const mw = try r.int();
                        const mh = try r.int();
                        if (flags & 1 != 0) { // current
                            p.mode_width = @max(mw, 0);
                            p.mode_height = @max(mh, 0);
                        }
                    },
                    op.done => {
                        o.commit(out);
                        return true;
                    },
                    op.scale => p.scale = @max(try r.int(), 1),
                    op.name => out.name_len = @intCast(keep(&out.name_buf, try r.string())),
                    op.description => p.description_len = @intCast(keep(&p.description_buf, try r.string())),
                    else => return true,
                }
                // Below v2 there's no done: each event is the state.
                if (out.version < 2) o.commit(out);
                return true;
            }
            if (out.xdg == obj) {
                const x = &out.xdg_pending;
                switch (opcode) {
                    op.xdg_logical_size => {
                        const lw = try r.int();
                        const lh = try r.int();
                        x.width = @max(lw, 0);
                        x.height = @max(lh, 0);
                    },
                    // Below v3 (v3 has wl_output's): its own state alone,
                    // not wl_output's still pending.
                    op.xdg_done => if (o.xdg_version < 3) {
                        out.current.xdg = x.*;
                        p.xdg = x.*;
                        if (out.listed) o.changed();
                    },
                    // Sent once, as it's made; wl_output's from v4.
                    op.xdg_name => {
                        const named = try r.string();
                        if (out.version < 4) out.name_len = @intCast(keep(&out.name_buf, named));
                    },
                    op.xdg_description => x.description_len = @intCast(keep(&x.description_buf, try r.string())),
                    else => {},
                }
                return true;
            }
        }
        return false;
    }

    fn commit(o: *Outputs, out: *Output) void {
        if (o.xdg_version >= 3) out.pending.xdg = out.xdg_pending;
        out.current = out.pending;
        out.listed = true;
        o.changed();
    }

    fn changed(o: *Outputs) void {
        if (o.watching) o.changes +%= 1;
    }

    /// A global gone: if it was an output, released and forgotten; its
    /// object id (0 if never bound), else null.
    pub fn remove(o: *Outputs, c: *Connection, global: u32) Connection.Error!?u32 {
        for (o.slice(), 0..) |out, i| if (out.global == global) {
            if (out.xdg != 0) try c.request(out.xdg, op.xdg_destroy, .{});
            if (out.id != 0 and out.version >= 3) try c.request(out.id, op.release, .{});
            if (out.listed) o.changed();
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

    /// The outputs listed (`watch`, each from its first `done`), their
    /// strings in `arena` too; none before `watch`.
    pub fn list(o: *const Outputs, arena: std.mem.Allocator) error{OutOfMemory}![]Listed {
        if (!o.watching) return &.{};
        var n: usize = 0;
        var bytes: usize = 0;
        for (o.items[0..o.len]) |*out| if (out.listed) {
            const l = out.listing();
            n += 1;
            bytes += l.name.len + l.description.len;
        };
        const items = try arena.alloc(Listed, n);
        errdefer arena.free(items);
        const text = try arena.alloc(u8, bytes);
        var i: usize = 0;
        var at: usize = 0;
        for (o.items[0..o.len]) |*out| if (out.listed) {
            var l = out.listing();
            l.name = copyInto(text, &at, l.name);
            l.description = copyInto(text, &at, l.description);
            items[i] = l;
            i += 1;
        };
        return items;
    }
};

fn copyInto(text: []u8, at: *usize, s: []const u8) []const u8 {
    const d = text[at.*..][0..s.len];
    @memcpy(d, s);
    at.* += s.len;
    return d;
}

test "#924: an output listed by its xdg logical size, a scale in 1/120 steps; else its mode over its scale, turned" {
    var o: Output = .{ .global = 1, .version = 4, .listed = true };
    o.current.mode_width = 2560;
    o.current.mode_height = 1440;
    o.current.xdg.width = 1707;
    o.current.xdg.height = 960;
    var l = o.listing();
    try std.testing.expectEqual(1707, l.width);
    try std.testing.expectEqual(960, l.height);
    try std.testing.expectEqual(1.5, l.scale);
    o.current.xdg.width = 0;
    o.current.scale = 2;
    o.current.transform = 1; // 90°
    l = o.listing();
    try std.testing.expectEqual(720, l.width);
    try std.testing.expectEqual(1280, l.height);
    try std.testing.expectEqual(2, l.scale);
    o.current.transform = 6; // flipped 180°: not turned
    try std.testing.expectEqual(1280, o.listing().width);
}

test "review of #924: watching outputs already listed (bound for layer shell, done) counts a change, once" {
    var o: Outputs = .{ .bound = true };
    o.items[0] = .{ .global = 1, .version = 4, .id = 5, .listed = true };
    o.len = 1;
    // Without xdg-output nothing is asked, so no event would come.
    var c: Connection = undefined; // nothing is sent: every output bound, no xdg manager
    try o.watch(&c, 2, 0, 0);
    try std.testing.expectEqual(1, o.changes);
    try o.watch(&c, 2, 0, 0);
    try std.testing.expectEqual(1, o.changes);
    // None listed yet: their first done counts it.
    var none: Outputs = .{ .bound = true };
    none.items[0] = .{ .global = 1, .version = 4, .id = 5 };
    none.len = 1;
    try none.watch(&c, 2, 0, 0);
    try std.testing.expectEqual(0, none.changes);
}

test "review of #924: xdg_output.done from v3 is ignored: wl_output.done applies its state, never half of it" {
    var o: Outputs = .{ .bound = true, .watching = true, .xdg_manager = 9, .xdg_version = 3 };
    o.items[0] = .{ .global = 1, .version = 4, .id = 5, .xdg = 6, .listed = true };
    o.len = 1;
    const out = &o.items[0];
    out.current.mode_width = 1920;
    out.current.xdg.width = 1920;
    out.pending = out.current;
    out.pending.mode_width = 2560;
    out.xdg_pending.width = 1280;
    out.xdg_pending.height = 720;
    var r: wire.Reader = .init(&.{});
    try std.testing.expect(try o.handle(6, op.xdg_done, &r));
    try std.testing.expectEqual(1920, out.current.xdg.width);
    try std.testing.expectEqual(0, o.changes);
    try std.testing.expect(try o.handle(5, op.done, &r));
    try std.testing.expectEqual(1280, out.current.xdg.width);
    try std.testing.expectEqual(2560, out.current.mode_width);
    try std.testing.expectEqual(2, out.listing().scale);
    try std.testing.expectEqual(1, o.changes);
    // Below v3 its own done applies it.
    o.xdg_version = 2;
    out.xdg_pending.width = 640;
    try std.testing.expect(try o.handle(6, op.xdg_done, &r));
    try std.testing.expectEqual(640, out.current.xdg.width);
}
