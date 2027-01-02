// SPDX-License-Identifier: MIT

//! `zui`, the command line for a running app's debug server (#945), as
//! `adb` is for Android: `zui devices`, `zui tree`, `zui tap Save`,
//! `zui logs`... Each command is a JSON-RPC call to the app's socket
//! (`Server.zig`'s methods; `mcp.Socket` forwards it), its reply printed
//! in words, or as it came with `--json`. `logs` and `events` follow:
//! one connection, the reply's backlog then each notification, until
//! the app goes away. The app is the one running (`discover.zig`), or
//! the one `-a` names by app id or pid. See
//! https://zui.forinda.org/guide/debugging.
//!
//! Exit codes, for scripts: 0 done, 1 the app refused (a JSON-RPC
//! error, its message on stderr) or answered nonsense (a screenshot that
//! isn't a PNG), 2 usage, 3 no app running, several and none named, or
//! the app not answering or gone, 4 `tap`/`scroll`'s node not in the
//! tree or not the only one.
//!
//! `run` is the program, with the forwarding passed in (`fwd`: `call`,
//! `follow`, `save`; tests use a fake); `Real` forwards to a socket and
//! saves into the working directory.

const std = @import("std");
const sock = @import("sock.zig");
const mcp = @import("mcp.zig");
const discover = @import("discover.zig");
const png = @import("../media/png.zig");
const Key = @import("../platform/key.zig").Key;
const semantics = @import("../core/semantics.zig");

const Forward = mcp.Forward;
const Writer = std.Io.Writer;

/// How long `devices` waits for each app's `about`.
pub const devices_timeout_ms = 500;
/// How long any other call may take (`wait` waits for the app).
pub const call_timeout_ms = 30_000;

pub const usage =
    \\usage: zui [-a <app id|pid>] [--json] <command> [arguments]
    \\
    \\  devices                       the apps running: app id, pid, title
    \\  about                         the app: id, pid, zui version, title
    \\  windows                       its windows: id, size, focus, title
    \\  tree [-w id]                  its semantic tree
    \\  audit [-w id]                 accessibility findings of its next frame
    \\  stats                         performance numbers
    \\  shot [-w id] <out.png>        a screenshot
    \\  wait                          until it has handled everything
    \\  tap [-w id] <target>          a click at the target's centre
    \\  scroll [-w id] [-m ctrl+..] <target> <dy> [dx]
    \\  type [-w id] <text>           text, as typed
    \\  key [-w id] <ctrl+shift+s>    a key and its modifiers
    \\  logs [-l level] [-s scope,..] its log, followed
    \\  events [--kinds k,..] [-w id] what it hears and does, followed
    \\  frames [-w id]                each frame's times by phase and why, followed
    \\  counts [on|off|reset]         builds per node: built, skipped, time
    \\  overlay <damage|widgets|all|off>  outlines over each frame shown
    \\  profile start, profile stop <out.json> [--budget ms]
    \\  perf [--budget ms]            why the last frames are slow
    \\  inspect <on|off|x,y> [-w id]  pick mode; what's at a point: node, style, state
    \\  record [-w id]                its input from now on, as JSON lines (> session.jsonl)
    \\  replay <file>                 a recorded session's input sent again
    \\  tap and scroll wait for their target (in view, enabled, still, on top): --timeout ms
    \\                                a Chrome trace (Perfetto); past the budget exits 1
    \\  action [-w id] <name>         fires one of its actions
    \\  get <name>, set <name> <value>  its values
    \\  methods                       its own methods: name, writes, what
    \\  call <app.name> [json]        one of them, with its params
    \\
    \\A target is a label in the tree, role:label (button:Save) or x,y.
    \\Exit: 0 done, 1 refused or a bad reply, 2 usage, 3 no app (or
    \\several, or gone), 4 the target not found or not the only one.
    \\
;

/// The apps running, as `discover.listing` found them.
pub const Apps = struct {
    /// Those listed (at most `discover.max_found`).
    found: []const discover.Found = &.{},
    /// How many it saw in all: past `found.len`, some weren't listed.
    total: usize = 0,
    /// No `XDG_RUNTIME_DIR` to look in (exit 2, as zui-mcp's).
    no_runtime: bool = false,
    /// The listing stopped at `discover.max_scan` entries: others may run.
    cut: bool = false,

    fn unlisted(a: Apps) usize {
        return a.total -| a.found.len;
    }
};

/// The command line, without the program's name: what `zui` does, its
/// exit code. `apps`: those running, as `discover.listing` found them.
pub fn run(gpa: std.mem.Allocator, args: []const []const u8, apps: Apps, fwd: anytype, out: *Writer, err: *Writer) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var c: Cli(@TypeOf(fwd)) = .{ .arena = arena_state.allocator(), .gpa = gpa, .fwd = fwd, .out = out, .err = err };
    const code = c.main(args, apps) catch |e| switch (e) {
        error.OutOfMemory => blk: {
            c.err.writeAll("zui: out of memory\n") catch {};
            break :blk 1;
        },
        error.WriteFailed => 1,
    };
    // Both flushed; either failing (a full disk) fails the run.
    const out_ok = if (out.flush()) true else |_| false;
    const err_ok = if (err.flush()) true else |_| false;
    return if (out_ok and err_ok) code else @max(code, 1);
}

const Error = error{ OutOfMemory, WriteFailed };

/// What the command line said.
const Opts = struct {
    app: ?[]const u8 = null,
    json: bool = false,
    window: ?i64 = null,
    level: ?[]const u8 = null,
    scopes: ?[]const []const u8 = null,
    kinds: ?[]const []const u8 = null,
    /// `-m ctrl+shift`: the modifiers a scroll is held with.
    mods: ?[]const []const u8 = null,
    /// `--budget ms`: `profile stop` exits 1 when a frame took longer.
    budget: ?f64 = null,
    /// `--timeout ms` (#1147): how long `tap` and `scroll` wait for their
    /// target; 0 looks once.
    timeout_ms: ?i64 = null,
    help: bool = false,
    pos: []const []const u8 = &.{},
};

const Command = enum { devices, about, windows, tree, audit, stats, shot, wait, tap, scroll, type, key, logs, events, frames, counts, overlay, profile, perf, inspect, record, replay, action, get, set, methods, call };

fn Cli(comptime Fwd: type) type {
    return struct {
        arena: std.mem.Allocator,
        gpa: std.mem.Allocator,
        fwd: Fwd,
        out: *Writer,
        err: *Writer,
        o: Opts = .{},
        path: []const u8 = "",
        name: []const u8 = "",
        /// The target's place in the tree last read, and that tree.
        found_index: ?usize = null,
        found_tree: ?[]const std.json.Value = null,
        /// Each request's timeout: `call_timeout_ms`, or what's left of a
        /// `tap`'s deadline (`deadline`, on the forwarder's clock),
        /// worked out at each call.
        call_ms: i64 = call_timeout_ms,
        deadline: ?i64 = null,

        const C = @This();

        fn main(c: *C, args: []const []const u8, apps: Apps) Error!u8 {
            if (!try c.parse(args)) return 2;
            if (c.o.help) {
                try c.out.writeAll(usage);
                return 0;
            }
            if (c.o.pos.len == 0) return c.usageError("no command", .{});
            const cmd = std.meta.stringToEnum(Command, c.o.pos[0]) orelse return c.usageError("unknown command {s}", .{c.o.pos[0]});
            const rest = c.o.pos[1..];
            const want: [2]usize = switch (cmd) {
                .devices, .about, .windows, .tree, .audit, .stats, .wait, .logs, .events, .frames, .perf, .record, .methods => .{ 0, 0 },
                .call => .{ 1, 2 },
                .counts => .{ 0, 1 },
                .overlay => .{ 1, 1 },
                .inspect => .{ 1, 1 },
                .replay => .{ 1, 1 },
                .profile => .{ 1, 2 },
                .shot, .tap, .key, .action, .get => .{ 1, 1 },
                .scroll => .{ 2, 3 },
                .set => .{ 2, 2 },
                .type => .{ 1, std.math.maxInt(usize) },
            };
            if (rest.len < want[0] or rest.len > want[1]) return c.usageError("{s}: {s} arguments", .{ @tagName(cmd), if (rest.len < want[0]) "too few" else "too many" });
            if (apps.no_runtime) {
                try c.err.writeAll("zui: " ++ discover.runtime_var ++ " isn't set (or isn't absolute): nowhere to find apps\n");
                return 2;
            }
            if (cmd == .devices) return c.devices(apps);
            // What a command needs checked before an app is looked for.
            switch (cmd) {
                .key => if (try c.keyParams(rest[0]) == null) return 2,
                .scroll => for (rest[1..]) |d| if (number(d) == null) return c.usageError("scroll: not a number of pixels: {s}", .{d}),
                .call => if (try c.callParams(rest) == null) return 2,
                .counts => if (rest.len == 1 and countsParams(rest[0]) == null) return c.usageError("counts: on, off or reset, not {s}", .{rest[0]}),
                .inspect => if (!std.mem.eql(u8, rest[0], "on") and !std.mem.eql(u8, rest[0], "off") and point(rest[0]) == null) return c.usageError("inspect: on, off or x,y, not {s}", .{rest[0]}),
                .profile => if (!(std.mem.eql(u8, rest[0], "start") and rest.len == 1) and !(std.mem.eql(u8, rest[0], "stop") and rest.len == 2)) return c.usageError("profile: start, or stop <out.json>", .{}),
                .overlay => if (overlayParams(rest[0]) == null) return c.usageError("overlay: damage, widgets, all or off, not {s}", .{rest[0]}),
                else => {},
            }
            if (!try c.pick(apps)) return 3;
            return switch (cmd) {
                .devices => unreachable,
                .about => c.show("about", "{}", showAbout),
                .windows => c.show("windows", "{}", showWindows),
                .tree => c.show("tree", try c.windowOnly(), showTree),
                .audit => c.show("audit", try c.windowOnly(), showAudit),
                .stats => c.show("stats", "{}", showPretty),
                .wait => c.quiet("wait_idle", "{}"),
                .shot => c.shot(rest[0]),
                .tap => c.tap(rest[0]),
                .scroll => c.scroll(rest),
                .type => c.quiet("type", try c.json(.{ .text = try std.mem.join(c.arena, " ", rest), .window = c.o.window })),
                .key => c.quiet("key", (try c.keyParams(rest[0])).?),
                .action => c.quiet("fire", try c.json(.{ .name = rest[0], .window = c.o.window })),
                .get => c.show("get", try c.json(.{ .name = rest[0] }), showValue),
                .set => c.set(rest[0], rest[1]),
                .methods => c.show("methods", "{}", showMethods),
                .call => c.callApp(rest[0], (try c.callParams(rest)).?),
                .counts => c.show("counts", if (rest.len == 0) "{}" else countsParams(rest[0]).?, showPretty),
                .overlay => c.show("overlay", overlayParams(rest[0]).?, showPretty),
                .inspect => c.show("inspect", if (std.mem.eql(u8, rest[0], "on") or std.mem.eql(u8, rest[0], "off"))
                    try c.json(.{ .on = std.mem.eql(u8, rest[0], "on"), .window = c.o.window })
                else
                    try c.json(.{ .x = point(rest[0]).?[0], .y = point(rest[0]).?[1], .window = c.o.window }), showPretty),
                .perf => c.show("perf", if (c.o.budget) |b| try c.json(.{ .budget_ms = b }) else "{}", showPretty),
                .profile => if (rest.len == 1) c.quiet("profile", "{\"action\":\"start\"}") else c.profileStop(rest[1]),
                .logs, .events, .frames, .record => c.follow(cmd),
                .replay => c.replay(rest[0]),
            };
        }

        /// Reads the flags (anywhere) and the words; false after a usage
        /// error.
        fn parse(c: *C, args: []const []const u8) Error!bool {
            var pos: std.ArrayList([]const u8) = .empty;
            var i: usize = 0;
            while (i < args.len) : (i += 1) {
                const a = args[i];
                const flag = a.len > 1 and a[0] == '-' and !std.ascii.isDigit(a[1]) and a[1] != '.';
                if (!flag) {
                    try pos.append(c.arena, a);
                    continue;
                }
                if (std.mem.eql(u8, a, "--")) {
                    try pos.appendSlice(c.arena, args[i + 1 ..]);
                    break;
                }
                if (std.mem.eql(u8, a, "--json")) {
                    c.o.json = true;
                    continue;
                }
                if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
                    c.o.help = true;
                    continue;
                }
                const valued = [_][]const u8{ "-a", "-w", "-l", "-s", "-m", "--kinds", "--budget", "--timeout" };
                for (valued) |v| {
                    if (std.mem.eql(u8, a, v)) break;
                } else {
                    _ = try c.usageError("unknown option {s}", .{a});
                    return false;
                }
                if (i + 1 == args.len) {
                    _ = try c.usageError("{s} needs a value", .{a});
                    return false;
                }
                i += 1;
                const v = args[i];
                if (std.mem.eql(u8, a, "--timeout")) {
                    const ms = std.fmt.parseInt(i64, v, 10) catch -1;
                    if (ms < 0 or ms > 600_000) {
                        _ = try c.usageError("--timeout: ms from 0 to 600000, not {s}", .{v});
                        return false;
                    }
                    c.o.timeout_ms = ms;
                    continue;
                }
                if (std.mem.eql(u8, a, "--budget")) {
                    const ms = finite(v) orelse 0;
                    if (!(ms >= 1 and ms <= 10_000)) {
                        _ = try c.usageError("--budget: ms from 1 to 10000, not {s}", .{v});
                        return false;
                    }
                    c.o.budget = ms;
                    continue;
                }
                switch (a[1]) {
                    'a' => c.o.app = v,
                    'w' => c.o.window = std.fmt.parseInt(i64, v, 10) catch {
                        _ = try c.usageError("-w: not a window id: {s}", .{v});
                        return false;
                    },
                    'l' => {
                        const levels = [_][]const u8{ "error", "warning", "warn", "info", "debug" };
                        for (levels) |l| {
                            if (std.mem.eql(u8, v, l)) break;
                        } else {
                            _ = try c.usageError("-l: a level is error, warn, info or debug, not {s}", .{v});
                            return false;
                        }
                        c.o.level = if (std.mem.eql(u8, v, "warn")) "warning" else v;
                    },
                    's' => c.o.scopes = try list(c.arena, v),
                    'm' => {
                        var mods: std.ArrayList([]const u8) = .empty;
                        var parts = std.mem.splitScalar(u8, try std.ascii.allocLowerString(c.arena, v), '+');
                        while (parts.next()) |m| {
                            const known = [_][]const u8{ "ctrl", "shift", "alt", "super" };
                            for (known) |k| {
                                if (std.mem.eql(u8, m, k)) break;
                            } else {
                                _ = try c.usageError("-m: not a modifier: {s} (ctrl, shift, alt, super)", .{m});
                                return false;
                            }
                            try mods.append(c.arena, m);
                        }
                        c.o.mods = mods.items;
                    },
                    else => c.o.kinds = try list(c.arena, v), // --kinds
                }
            }
            c.o.pos = pos.items;
            return true;
        }

        fn usageError(c: *C, comptime fmt: []const u8, args: anytype) Error!u8 {
            try c.err.print("zui: " ++ fmt ++ "\n", args);
            try c.err.writeAll("Try zui --help.\n");
            return 2;
        }

        /// The app to talk to; false (exit 3) when there's none or no
        /// way to tell which.
        fn pick(c: *C, apps: Apps) Error!bool {
            // A number is a pid, else (no pid has it) an app id of digits.
            var by_pid = if (c.o.app) |want| std.fmt.parseInt(i32, want, 10) catch null else null;
            if (by_pid) |p| for (apps.found) |a| {
                if (a.pid == p) break;
            } else {
                by_pid = null;
            };
            var chosen: ?*const discover.Found = null;
            var count: usize = 0;
            for (apps.found) |*a| if (c.names(a, by_pid)) {
                chosen = a;
                count += 1;
            };
            // Unnamed, one listed of several running isn't the one.
            if (count == 1 and (c.o.app != null or (apps.unlisted() == 0 and !apps.cut))) {
                c.path = chosen.?.path();
                c.name = try std.fmt.allocPrint(c.arena, "{s} (pid {d})", .{ chosen.?.appId(), chosen.?.pid });
                return true;
            }
            if (count == 0) {
                if (c.o.app) |want| {
                    try c.err.writeAll("zui: no zui app ");
                    try writeClean(c.err, want);
                    try c.err.writeAll(" is running");
                    if (apps.unlisted() > 0) try c.err.print(" among the {d} listed ({d} running)", .{ apps.found.len, apps.total });
                    try c.err.writeByte('\n');
                } else try c.err.writeAll("zui: no zui app is running (start one with ZUI_DEBUG=1)\n");
                return false;
            }
            try c.err.print("zui: {d} zui apps are running; name one with -a <app id|pid>:\n", .{if (c.o.app == null) @max(apps.total, count) else count});
            for (apps.found) |*a| if (c.names(a, by_pid)) try c.err.print("  {s}\t{d}\n", .{ a.appId(), a.pid });
            if (c.o.app == null and apps.unlisted() > 0) try c.err.print("  ({d} more not listed)\n", .{apps.unlisted()});
            if (c.o.app == null and apps.cut) try c.err.print("  (and maybe more: past the {d} entries zui looks at)\n", .{discover.max_scan});
            return false;
        }

        /// Whether `-a` names `a` (by pid when `by_pid`, else by id).
        fn names(c: *C, a: *const discover.Found, by_pid: ?i32) bool {
            const want = c.o.app orelse return true;
            return if (by_pid) |p| p == a.pid else std.mem.eql(u8, want, a.appId());
        }

        fn json(c: *C, v: anytype) Error![]const u8 {
            return std.json.Stringify.valueAlloc(c.arena, v, .{ .emit_null_optional_fields = false }) catch error.OutOfMemory;
        }

        fn windowOnly(c: *C) Error![]const u8 {
            return c.json(.{ .window = c.o.window });
        }

        /// The call's result (its JSON), or null once its failure was
        /// told (`code`: what to exit with).
        fn call(c: *C, method: []const u8, params: []const u8, code: *u8) Error!?[]const u8 {
            var t = c.call_ms;
            if (c.deadline) |d| if (@hasDecl(@TypeOf(c.fwd.*), "nowMs")) {
                t = @max(1, @min(t, d - c.fwd.nowMs()));
            };
            const reply = c.fwd.call(c.arena, c.path, method, params, t) catch |e| {
                code.* = try c.forwardFailed(e);
                return null;
            };
            switch (reply) {
                .result => |r| return r,
                .failed => |m| {
                    try c.err.print("zui: {s}: ", .{method});
                    try writeClean(c.err, m);
                    try c.err.writeByte('\n');
                    code.* = 1;
                    return null;
                },
            }
        }

        fn forwardFailed(c: *C, e: anyerror) Error!u8 {
            switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.DebugServerGone => try c.err.print("zui: {s} isn't answering on {s}\n", .{ c.name, c.path }),
                error.TimedOut => try c.err.print("zui: {s} didn't answer in time\n", .{c.name}),
                error.BadReply => {
                    try c.err.print("zui: {s} answered something that isn't JSON-RPC\n", .{c.name});
                    return 1;
                },
                else => try c.err.print("zui: {s}: {s}\n", .{ c.name, @errorName(e) }),
            }
            return 3;
        }

        fn parsed(c: *C, text: []const u8) Error!?std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, c.arena, text, .{}) catch |e| switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => null,
            };
        }

        /// A call whose result is printed: as it came with `--json`, else
        /// by `words`.
        fn show(c: *C, method: []const u8, params: []const u8, comptime words: fn (*Writer, std.json.Value) Writer.Error!bool) Error!u8 {
            var code: u8 = 0;
            const result = try c.call(method, params, &code) orelse return code;
            if (c.o.json) {
                try writeJson(c.out, result);
                return 0;
            }
            const v = try c.parsed(result) orelse return c.nonsense(method);
            if (!try words(c.out, v)) return c.nonsense(method);
            return 0;
        }

        fn nonsense(c: *C, method: []const u8) Error!u8 {
            try c.err.print("zui: {s}: an answer zui can't read\n", .{method});
            return 1;
        }

        /// A call answering `true`: nothing printed.
        fn quiet(c: *C, method: []const u8, params: []const u8) Error!u8 {
            var code: u8 = 0;
            const result = try c.call(method, params, &code) orelse return code;
            if (c.o.json) try writeJson(c.out, result);
            return 0;
        }

        fn devices(c: *C, apps: Apps) Error!u8 {
            if (apps.unlisted() > 0) try c.err.print("zui: {d} apps running, the first {d} listed ({d} more)\n", .{ apps.total, apps.found.len, apps.unlisted() });
            // `--json`: one array, each app with its `about` (null when
            // it doesn't answer).
            const Device = struct { app_id: []const u8, pid: i64, path: []const u8, about: ?std.json.Value };
            var listed: std.ArrayList(Device) = .empty;
            for (apps.found) |*a| {
                const reply = c.fwd.call(c.arena, a.path(), "about", "{}", devices_timeout_ms) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    if (c.o.json) {
                        try listed.append(c.arena, .{ .app_id = a.appId(), .pid = a.pid, .path = a.path(), .about = null });
                    } else try c.out.print("{s}\t{d}\t(not answering)\n", .{ a.appId(), a.pid });
                    continue;
                };
                if (c.o.json) {
                    const about = switch (reply) {
                        .result => |r| try c.parsed(r),
                        .failed => null,
                    };
                    try listed.append(c.arena, .{ .app_id = a.appId(), .pid = a.pid, .path = a.path(), .about = about });
                    continue;
                }
                try c.out.print("{s}\t{d}\t", .{ a.appId(), a.pid });
                const title = switch (reply) {
                    .result => |r| if (try c.parsed(r)) |v| field(v, "title", .string) orelse "" else "",
                    .failed => "",
                };
                try writeClean(c.out, title);
                try c.out.writeByte('\n');
            }
            if (c.o.json) {
                try c.out.writeByte('[');
                for (listed.items, 0..) |d, i| {
                    if (i > 0) try c.out.writeByte(',');
                    try c.out.writeAll("{\"app_id\":");
                    try writeString(c.out, d.app_id);
                    try c.out.print(",\"pid\":{d},\"path\":", .{d.pid});
                    try writeString(c.out, d.path);
                    try c.out.writeAll(",\"about\":");
                    if (d.about) |v| try writeValue(c.out, v, max_shown_depth) else try c.out.writeAll("null");
                    try c.out.writeByte('}');
                }
                try c.out.writeAll("]\n");
            }
            return 0;
        }

        fn shot(c: *C, file: []const u8) Error!u8 {
            var code: u8 = 0;
            const result = try c.call("screenshot", try c.windowOnly(), &code) orelse return code;
            const v = try c.parsed(result) orelse return c.nonsense("screenshot");
            const b64 = field(v, "png", .string) orelse return c.nonsense("screenshot");
            const dec = std.base64.standard.Decoder;
            const size = dec.calcSizeForSlice(b64) catch return c.badPng();
            const bytes = try c.arena.alloc(u8, size);
            dec.decode(bytes, b64) catch return c.badPng();
            const img = png.decode(c.gpa, bytes, .{}) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return c.badPng(),
            };
            defer img.deinit(c.gpa);
            c.fwd.save(file, bytes) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                try c.err.print("zui: can't write {s}: {s}\n", .{ file, @errorName(e) });
                return 1;
            };
            if (c.o.json) {
                try c.out.print("{s}\n", .{try c.json(.{ .file = file, .width = img.width, .height = img.height })});
            } else try c.out.print("{s}: {d}x{d}\n", .{ file, img.width, img.height });
            return 0;
        }

        /// `profile stop <file>`: the trace saved, the summary said;
        /// with `--budget`, 1 when a frame took longer (#1144).
        fn profileStop(c: *C, file: []const u8) Error!u8 {
            var code: u8 = 0;
            const result = try c.call("profile", try c.json(.{ .action = "stop", .budget_ms = c.o.budget orelse 16.7 }), &code) orelse return code;
            const v = try c.parsed(result) orelse return c.nonsense("profile");
            if (v != .object) return c.nonsense("profile");
            const trace = v.object.get("trace") orelse return c.nonsense("profile");
            const summary = v.object.get("summary") orelse return c.nonsense("profile");
            var out: std.Io.Writer.Allocating = .init(c.arena);
            std.json.Stringify.value(trace, .{}, &out.writer) catch return error.OutOfMemory;
            c.fwd.save(file, out.written()) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                try c.err.print("zui: can't write {s}: {s}\n", .{ file, @errorName(e) });
                return 1;
            };
            const frames = field(summary, "frames", .integer) orelse 0;
            const over = field(summary, "over_budget", .integer) orelse 0;
            if (c.o.json) {
                try writeJson(c.out, try c.json(.{ .file = file, .summary = summary }));
            } else try c.out.print("{s}: {d} frames, average {d:.2} ms, worst {d:.2} ms, {d} over {d:.1} ms\n", .{ file, frames, numberOf(summary, "average_ms"), numberOf(summary, "worst_ms"), over, c.o.budget orelse 16.7 });
            return if (c.o.budget != null and over > 0) 1 else 0;
        }

        /// #1147: `replay <file>`: a `record`ed session's input sent
        /// again as the debug server's requests in order (a release a
        /// click where it was, a wheel where the pointer last was, a key
        /// press, text), a frame's wait after each. Lines that aren't
        /// recorded input are passed over.
        fn replay(c: *C, file: []const u8) Error!u8 {
            if (!@hasDecl(@TypeOf(c.fwd.*), "load")) return c.usageError("replay: no files here", .{});
            const bytes = c.fwd.load(c.arena, file) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                try c.err.print("zui: can't read {s}: {s}\n", .{ file, @errorName(e) });
                return 1;
            };
            var sent: usize = 0;
            var x: f64 = 0;
            var y: f64 = 0;
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |line| {
                const step = replayStep(c.arena, line, &x, &y) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                } orelse continue;
                var code: u8 = 0;
                _ = try c.call(step.method, step.params, &code) orelse return code;
                sent += 1;
                const settled = try c.settle();
                if (settled != 0) return settled;
            }
            if (c.o.json) {
                try c.out.print("{s}\n", .{try c.json(.{ .file = file, .sent = sent })});
            } else try c.out.print("{s}: {d} steps replayed\n", .{ file, sent });
            return 0;
        }

        fn badPng(c: *C) Error!u8 {
            try c.err.writeAll("zui: screenshot: the app sent something that isn't a PNG\n");
            return 1;
        }

        /// Where a target is: its own x,y, else the centre of the one
        /// node it names in the tree; null once exiting is told.
        fn locate(c: *C, target: []const u8, code: *u8) Error!?[2]f64 {
            return c.locateAs(target, code, false);
        }

        /// #1147: `locate`, waiting (Playwright's actionability): the one
        /// node named, in view, enabled, at the same place on two looks a
        /// frame apart and on top at its centre, looked for again until
        /// `--timeout` (ms, 5000 by default; 0 once) runs out; what
        /// stopped it said once then.
        fn locateWaiting(c: *C, target: []const u8, code: *u8) Error!?[2]f64 {
            if (point(target)) |p| return p;
            const timeout: i64 = c.o.timeout_ms orelse default_timeout_ms;
            if (timeout <= 0) return c.locate(target, code);
            // One deadline on the forwarder's clock, where it has one:
            // each call held to what's left of it.
            const F = @TypeOf(c.fwd.*);
            const timed = @hasDecl(F, "nowMs");
            const deadline: i64 = if (timed) c.fwd.nowMs() + timeout else 0;
            if (timed) c.deadline = deadline;
            defer c.deadline = null;
            const tries: usize = @intCast(@max(1, @divTrunc(timeout, retry_ms)));
            var last: ?[2]f64 = null;
            for (0..tries) |i| {
                var final = i + 1 == tries;
                if (timed and deadline - c.fwd.nowMs() <= retry_ms) final = true;
                code.* = 0;
                const at = try c.locateAs(target, code, !final) orelse {
                    if (code.* != 4 or final) return null; // the app gone, or out of time
                    last = null;
                    const settled = try c.settle();
                    if (settled != 0) {
                        code.* = settled;
                        return null;
                    }
                    continue;
                };
                if (last) |l| if (l[0] == at[0] and l[1] == at[1]) {
                    if (try c.onTop(target, at)) return at;
                    if (final) {
                        try c.err.writeAll("zui: ");
                        try writeString(c.err, target);
                        try c.err.writeAll(" is covered at its centre\n");
                        code.* = 4;
                        return null;
                    }
                };
                last = at;
                if (final) {
                    try c.err.writeAll("zui: ");
                    try writeString(c.err, target);
                    try c.err.writeAll(" kept moving\n");
                    code.* = 4;
                    return null;
                }
                const settled = try c.settle();
                if (settled != 0) {
                    code.* = settled;
                    return null;
                }
            }
            return null;
        }

        /// A frame's wait between looks: `wait_idle`, then the
        /// forwarder's pause where it has one; 0, or the exit code of a
        /// wait that failed (told already).
        fn settle(c: *C) Error!u8 {
            var code: u8 = 0;
            _ = try c.call("wait_idle", "{}", &code) orelse return if (code != 0) code else 1;
            if (@hasDecl(@TypeOf(c.fwd.*), "sleepMs")) c.fwd.sleepMs(retry_ms);
            return 0;
        }

        /// Whether the node at `at` (the topmost, the deepest) is the one
        /// named: nothing lies over it.
        fn onTop(c: *C, target: []const u8, at: [2]f64) Error!bool {
            var code: u8 = 0;
            const result = try c.call("inspect", try c.json(.{ .x = at[0], .y = at[1], .window = c.o.window }), &code) orelse return true;
            const v = try c.parsed(result) orelse return true;
            const sem = if (v == .object) v.object.get("semantic") orelse return true else return true;
            if (sem != .object) return true;
            const label = if (std.mem.indexOfScalar(u8, target, ':')) |colon| if (std.meta.stringToEnum(semantics.Role, target[0..colon]) != null) target[colon + 1 ..] else target else target;
            _ = label;
            // The node itself, or one inside it: its ancestors by the
            // tree's `parent` reach the target (an overlay's don't).
            const target_at = c.found_index orelse return true;
            const tree = c.found_tree orelse return true;
            var i: usize = switch (sem.object.get("index") orelse return true) {
                .integer => |n| if (n >= 0) @intCast(n) else return false,
                else => return true, // a server that doesn't say: taken
            };
            var steps: usize = 0;
            while (steps <= tree.len) : (steps += 1) {
                if (i == target_at) return true;
                if (i >= tree.len) return false;
                i = switch (if (tree[i] == .object) tree[i].object.get("parent") orelse .null else .null) {
                    .integer => |n| if (n >= 0) @intCast(n) else return false,
                    else => return false, // the root: not inside it
                };
            }
            return false;
        }

        fn locateAs(c: *C, target: []const u8, code: *u8, quiet_: bool) Error!?[2]f64 {
            if (point(target)) |p| return p;
            var role: ?[]const u8 = null;
            var label = target;
            if (std.mem.indexOfScalar(u8, target, ':')) |colon| if (std.meta.stringToEnum(semantics.Role, target[0..colon]) != null) {
                role = target[0..colon];
                label = target[colon + 1 ..];
            };
            const result = try c.call("tree", try c.windowOnly(), code) orelse return null;
            const v = try c.parsed(result) orelse {
                code.* = try c.nonsense("tree");
                return null;
            };
            if (v != .array) {
                code.* = try c.nonsense("tree");
                return null;
            }
            var found: ?[2]f64 = null;
            var count: usize = 0;
            var hidden: usize = 0;
            var disabled = false;
            c.found_tree = v.array.items;
            for (v.array.items, 0..) |n, at| if (c.matches(n, role, label)) {
                if (!shown(n)) {
                    hidden += 1;
                    continue;
                }
                count += 1;
                found = centre(n);
                c.found_index = at;
                // Never a disabled one, the last look too.
                if (field(n.object.get("state") orelse .null, "disabled", .bool) orelse false) {
                    found = null;
                    disabled = true;
                }
            };
            if (count == 1 and found != null) return found;
            code.* = 4;
            if (quiet_) return null;
            if (count == 1 and disabled) {
                try c.err.writeAll("zui: ");
                try writeString(c.err, target);
                try c.err.writeAll(" is disabled\n");
                return null;
            }
            if (count == 0) {
                try c.err.print("zui: no node in view is {s}{s}", .{ role orelse "", if (role != null) " " else "" });
                try writeString(c.err, label);
                if (hidden > 0) try c.err.print(" ({d} out of view: clipped or empty)", .{hidden});
                try c.err.writeByte('\n');
                return null;
            }
            try c.err.print("zui: {d} nodes are ", .{count});
            try writeString(c.err, label);
            try c.err.writeAll("; name one by role:label or x,y:\n");
            for (v.array.items) |n| if (c.matches(n, role, label) and shown(n)) {
                try c.err.writeAll("  ");
                _ = try writeNode(c.err, n);
            };
            return null;
        }

        fn matches(_: *C, n: std.json.Value, role: ?[]const u8, label: []const u8) bool {
            const l = field(n, "label", .string) orelse return false;
            if (!std.mem.eql(u8, l, label)) return false;
            const r = role orelse return true;
            return std.mem.eql(u8, field(n, "role", .string) orelse "", r);
        }

        fn tap(c: *C, target: []const u8) Error!u8 {
            var code: u8 = 0;
            const at = try c.locateWaiting(target, &code) orelse return code;
            return c.quiet("click", try c.json(.{ .x = at[0], .y = at[1], .window = c.o.window }));
        }

        fn scroll(c: *C, rest: []const []const u8) Error!u8 {
            var code: u8 = 0;
            const at = try c.locateWaiting(rest[0], &code) orelse return code;
            const dy = number(rest[1]).?;
            const dx = if (rest.len > 2) number(rest[2]).? else 0;
            return c.quiet("scroll", try c.json(.{ .x = at[0], .y = at[1], .dx = dx, .dy = dy, .mods = c.o.mods, .window = c.o.window }));
        }

        /// #1027: an app's method called; its result printed as the
        /// JSON it is (one line, the app's text escaped as the rest).
        fn callApp(c: *C, method: []const u8, params: []const u8) Error!u8 {
            var code: u8 = 0;
            const result = try c.call(method, params, &code) orelse return code;
            try writeJson(c.out, result);
            return 0;
        }

        /// #1027: `call`'s method (an app's, `app.`) and its params (a
        /// JSON object, `{}` when none given); null after a usage error.
        fn callParams(c: *C, rest: []const []const u8) Error!?[]const u8 {
            if (!std.mem.startsWith(u8, rest[0], "app.") or rest[0].len == 4) {
                _ = try c.usageError("call: an app's method is named app.<name>, not {s}", .{rest[0]});
                return null;
            }
            if (rest.len < 2) return "{}";
            const v = std.json.parseFromSliceLeaky(std.json.Value, c.arena, rest[1], .{}) catch {
                _ = try c.usageError("call: its params are a JSON object, not {s}", .{rest[1]});
                return null;
            };
            if (v != .object or deeper(v, max_depth)) {
                _ = try c.usageError("call: its params are a JSON object, not {s}", .{rest[1]});
                return null;
            }
            // One line: the request is framed by newlines (#1027 review).
            return try std.json.Stringify.valueAlloc(c.arena, v, .{});
        }

        /// `ctrl+shift+s` as the key method's params; null after a usage
        /// error.
        fn keyParams(c: *C, combo: []const u8) Error!?[]const u8 {
            var mods: std.ArrayList([]const u8) = .empty;
            const lower = try std.ascii.allocLowerString(c.arena, combo);
            var parts = std.mem.splitScalar(u8, lower, '+');
            var key: []const u8 = parts.first();
            while (parts.next()) |next| {
                const known = [_][]const u8{ "ctrl", "shift", "alt", "super" };
                for (known) |m| {
                    if (std.mem.eql(u8, key, m)) break;
                } else {
                    _ = try c.usageError("key: not a modifier: {s} (ctrl, shift, alt, super)", .{key});
                    return null;
                }
                try mods.append(c.arena, key);
                key = next;
            }
            if (std.meta.stringToEnum(Key, key) == null or std.mem.eql(u8, key, "unknown")) {
                _ = try c.usageError("key: not a key: \"{s}\" (names like enter, tab, page_down, a, f5)", .{key});
                return null;
            }
            return try c.json(.{ .key = key, .mods = mods.items, .window = c.o.window });
        }

        /// `set`: the value as the kind `get` says it is (`kind`; a
        /// reply without one, by its value's JSON type).
        fn set(c: *C, name: []const u8, given: []const u8) Error!u8 {
            var code: u8 = 0;
            const result = try c.call("get", try c.json(.{ .name = name }), &code) orelse return code;
            const got = try c.parsed(result) orelse return c.nonsense("get");
            const Kind = enum { bool, int, float, text };
            const kind: Kind = if (field(got, "kind", .string)) |k| std.meta.stringToEnum(Kind, k) orelse return c.nonsense("get") else switch (if (got == .object) got.object.get("value") orelse return c.nonsense("get") else got) {
                .bool => .bool,
                .integer => .int,
                .float => .float,
                .string => .text,
                else => return c.nonsense("get"),
            };
            const value: std.json.Value = switch (kind) {
                .bool => .{ .bool = boolOf(given) orelse return c.usageError("set: {s} is true or false, not {s}", .{ name, given }) },
                .int => .{ .integer = std.fmt.parseInt(i64, given, 10) catch return c.usageError("set: {s} is a whole number, not {s}", .{ name, given }) },
                .float => .{ .float = finite(given) orelse return c.usageError("set: {s} is a number, not {s}", .{ name, given }) },
                .text => .{ .string = given },
            };
            return c.quiet("set", try c.json(.{ .name = name, .value = value }));
        }

        /// `logs`, `events` or `frames`, followed until the app goes away.
        fn follow(c: *C, cmd: Command) Error!u8 {
            const params = if (cmd == .logs)
                try c.json(.{ .follow = true, .level = c.o.level, .scopes = c.o.scopes })
            else if (cmd == .frames)
                try c.json(.{ .follow = true, .window = c.o.window })
            else if (cmd == .record)
                try c.json(.{ .follow = true, .kinds = &[_][]const u8{ "pointer", "scroll", "key", "text" }, .window = c.o.window })
            else
                try c.json(.{ .follow = true, .kinds = c.o.kinds, .window = c.o.window });
            var sink: Sink = .{ .gpa = c.gpa, .out = c.out, .err = c.err, .json = c.o.json or cmd == .record, .events = cmd != .logs, .live_only = cmd == .record };
            c.fwd.follow(c.path, if (cmd == .record) "events" else @tagName(cmd), params, &sink) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.WriteFailed => return error.WriteFailed,
                error.Refused => {
                    try c.err.print("zui: {s}: ", .{@tagName(cmd)});
                    try writeClean(c.err, sink.refusal[0..sink.refusal_len]);
                    try c.err.writeByte('\n');
                    return 1;
                },
                error.DebugServerGone => if (sink.started) {
                    try c.err.print("zui: {s} went away\n", .{c.name});
                    return 3;
                } else return c.forwardFailed(e),
                else => return c.forwardFailed(e),
            };
            return 0;
        }
    };
}

/// The lines a follow gets: the reply (its backlog), then notifications.
const Sink = struct {
    gpa: std.mem.Allocator,
    out: *Writer,
    err: *Writer,
    json: bool,
    events: bool,
    /// #1147 (`record`): what comes from now on, the backlog left out.
    live_only: bool = false,
    started: bool = false,
    refusal: [256]u8 = undefined,
    refusal_len: usize = 0,

    pub const Error = error{ OutOfMemory, WriteFailed, Refused };

    pub fn line(s: *Sink, text: []const u8) Sink.Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const first = !s.started;
        s.started = true;
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return, // not a message: passed over
        };
        if (v != .object) return;
        if (first) if (v.object.get("error")) |e| {
            const m = field(e, "message", .string) orelse "refused";
            s.refusal_len = @min(m.len, s.refusal.len);
            @memcpy(s.refusal[0..s.refusal_len], m[0..s.refusal_len]);
            return error.Refused;
        };
        if (s.json) {
            if (s.live_only and v.object.get("result") != null) return;
            try writeJson(s.out, text);
            return s.out.flush();
        }
        if (v.object.get("result")) |r| {
            if (r == .array) for (r.array.items) |item| try s.record(item);
        } else if (field(v, "method", .string)) |m| {
            const params = v.object.get("params") orelse return;
            if (std.mem.eql(u8, m, if (s.events) "event" else "log")) {
                try s.record(params);
            } else if (std.mem.eql(u8, m, "dropped")) {
                const n = field(params, "count", .integer) orelse 0;
                try s.err.print("zui: {d} {s} dropped (zui fell behind)\n", .{ n, if (s.events) "events" else "log lines" });
                try s.err.flush();
            }
        }
        try s.out.flush();
    }

    /// A log line as std's log writes it, or an event's members.
    fn record(s: *Sink, r: std.json.Value) Writer.Error!void {
        if (r != .object) return;
        try writeTime(s.out, field(r, "time", .integer) orelse 0);
        if (!s.events) {
            try s.out.writeByte(' ');
            try writeClean(s.out, field(r, "level", .string) orelse "");
            try s.out.writeByte('(');
            try writeClean(s.out, field(r, "scope", .string) orelse "");
            try s.out.writeAll("): ");
            try writeClean(s.out, field(r, "text", .string) orelse "");
            try s.out.writeByte('\n');
            return;
        }
        try s.out.writeByte(' ');
        try writeClean(s.out, field(r, "kind", .string) orelse "");
        try s.out.print(" w{d}", .{field(r, "window", .integer) orelse 0});
        var it = r.object.iterator();
        while (it.next()) |e| {
            const skip = [_][]const u8{ "seq", "time", "kind", "window" };
            for (skip) |k| {
                if (std.mem.eql(u8, e.key_ptr.*, k)) break;
            } else {
                try s.out.writeByte(' ');
                try writeClean(s.out, e.key_ptr.*);
                try s.out.writeByte('=');
                try writeValue(s.out, e.value_ptr.*, max_shown_depth);
            }
        }
        try s.out.writeByte('\n');
    }
};

/// `counts`' words as its params (#1143).
fn countsParams(word: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, word, "on")) return "{\"on\":true}";
    if (std.mem.eql(u8, word, "off")) return "{\"on\":false}";
    if (std.mem.eql(u8, word, "reset")) return "{\"reset\":true}";
    return null;
}

/// `overlay`'s words as its params (#1143).
fn overlayParams(word: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, word, "damage")) return "{\"damage\":true,\"widgets\":false}";
    if (std.mem.eql(u8, word, "widgets")) return "{\"damage\":false,\"widgets\":true}";
    if (std.mem.eql(u8, word, "all")) return "{\"damage\":true,\"widgets\":true}";
    if (std.mem.eql(u8, word, "off")) return "{\"damage\":false,\"widgets\":false}";
    return null;
}

/// #1147: a `record`ed line as the request replaying it, or null: a
/// notification `{"method":"event","params":{kind, type, ...}}`. A
/// pointer's place is kept in `x`, `y` for the wheel.
fn replayStep(arena: std.mem.Allocator, line: []const u8, x: *f64, y: *f64) error{OutOfMemory}!?struct { method: []const u8, params: []const u8 } {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!std.mem.eql(u8, field(v, "method", .string) orelse "", "event")) return null;
    const p = if (v == .object) v.object.get("params") orelse return null else return null;
    const kind = field(p, "kind", .string) orelse return null;
    const typ = field(p, "type", .string) orelse "";
    const window = field(p, "window", .integer) orelse 0;
    const mods = if (p == .object) p.object.get("mods") orelse std.json.Value{ .array = .init(arena) } else return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    var w: std.json.Stringify = .{ .writer = &out.writer };
    if (std.mem.eql(u8, kind, "pointer")) {
        if (p.object.get("x")) |_| {
            x.* = numberOf(p, "x");
            y.* = numberOf(p, "y");
        }
        if (!std.mem.eql(u8, typ, "pointer_button") or (field(p, "pressed", .bool) orelse true)) return null;
        w.write(.{ .x = x.*, .y = y.*, .button = field(p, "button", .string) orelse "left", .mods = mods, .window = window }) catch return error.OutOfMemory;
        return .{ .method = "click", .params = out.written() };
    }
    if (std.mem.eql(u8, kind, "scroll")) {
        w.write(.{ .x = x.*, .y = y.*, .dx = numberOf(p, "dx"), .dy = numberOf(p, "dy"), .mods = mods, .window = window }) catch return error.OutOfMemory;
        return .{ .method = "scroll", .params = out.written() };
    }
    if (std.mem.eql(u8, kind, "key") or (std.mem.eql(u8, kind, "text") and std.mem.eql(u8, typ, "key"))) {
        if (!(field(p, "pressed", .bool) orelse false)) return null;
        w.write(.{ .key = field(p, "key", .string) orelse return null, .mods = mods, .window = window }) catch return error.OutOfMemory;
        return .{ .method = "key", .params = out.written() };
    }
    if (std.mem.eql(u8, kind, "text") and std.mem.eql(u8, typ, "text")) {
        w.write(.{ .text = field(p, "text", .string) orelse return null, .window = window }) catch return error.OutOfMemory;
        return .{ .method = "type", .params = out.written() };
    }
    return null;
}

/// At most what `replay` reads.
pub const max_replay = 16 << 20;

/// #1147: how long `tap` waits for its target by default, and between
/// looks.
const default_timeout_ms = 5000;
const retry_ms = 50;

/// How deep a reply `stats` or `get` pretty-prints may nest (std.json's
/// writer asserts 256 levels at most).
const max_depth = 64;
/// How deep an event's member is shown before `...`.
const max_shown_depth = 8;

/// Text from the app as it is, but control characters (C0 but tab, DEL,
/// C1 in UTF-8) as `\xNN`: a log line can't move the terminal's cursor,
/// clear it, set its title or pass for another line.
fn writeClean(w: *Writer, text: []const u8) Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        const c1 = ch == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] < 0xa0;
        if ((ch < 0x20 and ch != '\t') or ch == 0x7f) {
            try w.print("\\x{x:0>2}", .{ch});
        } else if (c1) {
            try w.print("\\xc2\\x{x:0>2}", .{text[i + 1]});
            i += 1;
        } else try w.writeByte(ch);
    }
}

/// `v` as JSON, what nests past `depth` as `...`.
fn writeValue(w: *Writer, v: std.json.Value, depth: u8) Writer.Error!void {
    switch (v) {
        .array => |a| {
            if (depth == 0) return w.writeAll("...");
            try w.writeByte('[');
            for (a.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeValue(w, item, depth - 1);
            }
            try w.writeByte(']');
        },
        .object => |o| {
            if (depth == 0) return w.writeAll("...");
            try w.writeByte('{');
            var it = o.iterator();
            var first = true;
            while (it.next()) |e| {
                if (!first) try w.writeByte(',');
                first = false;
                try writeString(w, e.key_ptr.*);
                try w.writeByte(':');
                try writeValue(w, e.value_ptr.*, depth - 1);
            }
            try w.writeByte('}');
        },
        .string => |t| try writeString(w, t),
        else => std.json.Stringify.value(v, .{}, w) catch return error.WriteFailed,
    }
}

/// Whether `v` nests deeper than `depth`.
fn deeper(v: std.json.Value, depth: u8) bool {
    const kids: []const std.json.Value = switch (v) {
        .array => |a| a.items,
        .object => |o| o.values(),
        else => return false,
    };
    if (depth == 0) return true;
    for (kids) |k| if (deeper(k, depth - 1)) return true;
    return false;
}

/// ms since 1970 as UTC `HH:MM:SS.mmm`.
fn writeTime(w: *Writer, ms: i64) Writer.Error!void {
    const day: u64 = @intCast(@mod(ms, std.time.ms_per_day));
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}", .{ day / std.time.ms_per_hour, day / std.time.ms_per_min % 60, day / std.time.ms_per_s % 60, day % 1000 });
}

fn showTree(w: *Writer, v: std.json.Value) Writer.Error!bool {
    if (v != .array) return false;
    for (v.array.items) |n| {
        const depth: usize = @intCast(std.math.clamp(field(n, "depth", .integer) orelse 0, 0, 64));
        try w.splatByteAll(' ', depth * 2);
        if (!try writeNode(w, n)) return false;
    }
    return true;
}

/// `role "label" x,y wxh`, and `= "value"` when it has one.
fn writeNode(w: *Writer, n: std.json.Value) Writer.Error!bool {
    if (n != .object) return false;
    try writeClean(w, field(n, "role", .string) orelse "?");
    try w.writeByte(' ');
    try writeString(w, field(n, "label", .string) orelse "");
    try writeBounds(w, n);
    if (field(n, "value", .string)) |value| if (value.len > 0) {
        try w.writeAll(" = ");
        try writeString(w, value);
    };
    try w.writeByte('\n');
    return true;
}

/// `s` as a JSON string as std.json escapes it, DEL and C1 (in UTF-8)
/// as `\u00XX` too, which JSON leaves as they are.
fn writeString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\t' => try w.writeAll("\\t"),
            '\r' => try w.writeAll("\\r"),
            0...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => try w.print("\\u00{x:0>2}", .{ch}),
            else => if (ch == 0xc2 and i + 1 < s.len and s[i + 1] >= 0x80 and s[i + 1] < 0xa0) {
                try w.print("\\u00{x:0>2}", .{s[i + 1]});
                i += 1;
            } else try w.writeByte(ch),
        }
    }
    try w.writeByte('"');
}

/// JSON text with DEL and C1 (in UTF-8) as `\u00XX`: in valid JSON they
/// can only be in strings, where the escape means the same.
fn writeJsonText(w: *Writer, text: []const u8) Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (ch == 0x7f) {
            try w.writeAll("\\u007f");
        } else if (ch == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] < 0xa0) {
            try w.print("\\u00{x:0>2}", .{text[i + 1]});
            i += 1;
        } else try w.writeByte(ch);
    }
}

/// A reply as it came (`--json`), a line, DEL and C1 escaped.
fn writeJson(w: *Writer, text: []const u8) Writer.Error!void {
    try writeJsonText(w, text);
    try w.writeByte('\n');
}

fn writeBounds(w: *Writer, n: std.json.Value) Writer.Error!void {
    const b = if (n == .object) n.object.get("bounds") orelse return else return;
    try w.print(" {d},{d} {d}x{d}", .{ numberOf(b, "x"), numberOf(b, "y"), numberOf(b, "w"), numberOf(b, "h") });
}

fn showWindows(w: *Writer, v: std.json.Value) Writer.Error!bool {
    if (v != .array) return false;
    for (v.array.items) |win| {
        try w.print("{d} {d}x{d}{s} ", .{ field(win, "id", .integer) orelse 0, field(win, "width", .integer) orelse 0, field(win, "height", .integer) orelse 0, if (field(win, "focused", .bool) orelse false) " focused" else "" });
        try writeClean(w, field(win, "title", .string) orelse "");
        try w.writeByte('\n');
    }
    return true;
}

fn showAbout(w: *Writer, v: std.json.Value) Writer.Error!bool {
    if (v != .object) return false;
    try w.writeAll("app id   ");
    try writeClean(w, field(v, "app_id", .string) orelse "");
    try w.print("\npid      {d}\nzui      ", .{field(v, "pid", .integer) orelse 0});
    try writeClean(w, field(v, "version", .string) orelse "");
    try w.writeAll("\ntitle    ");
    try writeClean(w, field(v, "title", .string) orelse "");
    try w.print("\nwindows  {d}\n", .{field(v, "windows", .integer) orelse 0});
    return true;
}

fn showAudit(w: *Writer, v: std.json.Value) Writer.Error!bool {
    if (v != .array) return false;
    if (v.array.items.len == 0) try w.writeAll("no findings\n");
    for (v.array.items) |f| {
        try writeClean(w, field(f, "rule", .string) orelse "");
        try w.writeAll(" (");
        try writeClean(w, field(f, "criterion", .string) orelse "");
        try w.writeAll(") ");
        try writeClean(w, field(f, "role", .string) orelse "");
        try w.writeByte(' ');
        try writeString(w, field(f, "label", .string) orelse "");
        try writeBounds(w, f);
        try w.writeAll(": ");
        try writeClean(w, field(f, "detail", .string) orelse "");
        try w.writeByte('\n');
    }
    return true;
}

fn showPretty(w: *Writer, v: std.json.Value) Writer.Error!bool {
    if (deeper(v, max_depth)) return false;
    std.json.Stringify.value(v, .{ .whitespace = .indent_2 }, w) catch return error.WriteFailed;
    try w.writeByte('\n');
    return true;
}

/// `methods` (#1027): a line each, its name, "writes" for one that
/// changes the app, and its description.
fn showMethods(w: *Writer, v: std.json.Value) Writer.Error!bool {
    if (v != .array) return false;
    for (v.array.items) |m| {
        const name = field(m, "name", .string) orelse return false;
        try writeClean(w, name);
        if (field(m, "writes", .bool) orelse false) try w.writeAll("  (writes)");
        if (field(m, "description", .string)) |d| if (d.len > 0) {
            try w.writeAll("  ");
            try writeClean(w, d);
        };
        try w.writeByte('\n');
    }
    return true;
}

/// `get`'s value: text as it is, the rest as JSON.
fn showValue(w: *Writer, v: std.json.Value) Writer.Error!bool {
    const value = if (v == .object) v.object.get("value") orelse return false else v;
    if (deeper(value, max_depth)) return false;
    if (value == .string) try writeClean(w, value.string) else std.json.Stringify.value(value, .{}, w) catch return error.WriteFailed;
    try w.writeByte('\n');
    return true;
}

/// An object's member of one JSON type, else null.
fn field(v: std.json.Value, name: []const u8, comptime tag: std.meta.Tag(std.json.Value)) ?@FieldType(std.json.Value, @tagName(tag)) {
    if (v != .object) return null;
    const m = v.object.get(name) orelse return null;
    return if (m == tag) @field(m, @tagName(tag)) else null;
}

fn numberOf(v: std.json.Value, name: []const u8) f64 {
    const m = if (v == .object) v.object.get(name) orelse return 0 else return 0;
    return switch (m) {
        .integer => |i| @floatFromInt(i),
        .float => |f| if (std.math.isFinite(f)) f else 0,
        else => 0,
    };
}

/// Whether a node can be clicked: not clipped out, of some size.
fn shown(n: std.json.Value) bool {
    const state = if (n == .object) n.object.get("state") orelse .null else .null;
    if (field(state, "clipped", .bool) orelse false) return false;
    const b = if (n == .object) n.object.get("bounds") orelse return false else return false;
    return numberOf(b, "w") > 0 and numberOf(b, "h") > 0;
}

fn centre(n: std.json.Value) ?[2]f64 {
    const b = if (n == .object) n.object.get("bounds") orelse return null else return null;
    return .{ numberOf(b, "x") + numberOf(b, "w") / 2, numberOf(b, "y") + numberOf(b, "h") / 2 };
}

/// A finite number of pixels, as the debug server takes (|n| ≤ 1e7).
fn number(text: []const u8) ?f64 {
    const f = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(f) and @abs(f) <= 1e7) f else null;
}

/// Any finite number (a value `set` sends).
fn finite(text: []const u8) ?f64 {
    const f = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(f)) f else null;
}

/// `x,y`.
fn point(text: []const u8) ?[2]f64 {
    const comma = std.mem.indexOfScalar(u8, text, ',') orelse return null;
    return .{ number(text[0..comma]) orelse return null, number(text[comma + 1 ..]) orelse return null };
}

fn boolOf(text: []const u8) ?bool {
    const yes = [_][]const u8{ "true", "1", "on", "yes" };
    const no = [_][]const u8{ "false", "0", "off", "no" };
    for (yes) |y| if (std.ascii.eqlIgnoreCase(text, y)) return true;
    for (no) |n| if (std.ascii.eqlIgnoreCase(text, n)) return false;
    return null;
}

/// `a,b`: its non-empty parts.
fn list(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, ',');
    while (it.next()) |p| try parts.append(arena, p);
    return parts.items;
}

/// Forwards to a debug server's socket (`mcp.Socket` for calls, a
/// connection of its own for a follow), and saves into the working
/// directory.
// ponytail: apps are found by discovery only (no socket argument or
// `ZUI_DEBUG_SOCKET`, as zui-mcp takes), and a follow ends with the
// connection (no reconnecting to a restarted app): add either when a
// script needs it.
pub const Real = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    /// How long a follow waits for its reply (connecting and sending
    /// included).
    reply_ms: i64 = call_timeout_ms,

    /// The longest line a follow reads: a reply's backlog (a 256 KiB
    /// ring's records as JSON, escaped).
    pub const max_line = 16 << 20;

    pub fn call(_: *Real, arena: std.mem.Allocator, path: []const u8, method: []const u8, params: []const u8, timeout_ms: i64) Forward.Error!Forward.Reply {
        var socket: mcp.Socket = .{ .path = path, .timeout_ms = timeout_ms };
        return socket.call(arena, method, params);
    }

    /// Sends `method` once, then hands `sink.line` each line that comes
    /// (the reply, then notifications) until the app hangs up
    /// (`DebugServerGone`). Connecting, sending and the reply within
    /// `reply_ms` (else `TimedOut`: an app stopped or stuck), then it
    /// blocks: the command line waits for what comes.
    pub fn follow(r: *Real, path: []const u8, method: []const u8, params: []const u8, sink: anytype) !void {
        const deadline = sock.nowMs() + r.reply_ms;
        const c = try sock.Client.connect(path, deadline);
        defer c.close();
        var request: std.Io.Writer.Allocating = .init(r.gpa);
        defer request.deinit();
        request.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{s}}}\n", .{ method, params }) catch return error.OutOfMemory;
        try c.writeAll(request.written(), deadline);
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(r.gpa);
        // Where the search for the next line's end goes on from.
        var scanned: usize = 0;
        var replied = false;
        var buf: [64 << 10]u8 = undefined;
        while (true) {
            const n = try c.read(&buf, if (replied) null else deadline);
            if (n == 0) return error.DebugServerGone;
            try pending.appendSlice(r.gpa, buf[0..n]);
            var start: usize = 0;
            while (std.mem.indexOfScalarPos(u8, pending.items, scanned, '\n')) |end| {
                const text = std.mem.trimEnd(u8, pending.items[start..end], "\r");
                start = end + 1;
                scanned = start;
                // The deadline holds until the reply itself (not a blank
                // line, a notification or nonsense) has come.
                if (!replied) replied = try isReply(r.gpa, text);
                if (text.len > 0) try sink.line(text);
            }
            pending.replaceRangeAssumeCapacity(0, start, &.{});
            scanned = pending.items.len;
            if (pending.items.len > max_line) return error.BadReply;
        }
    }

    /// Whether `text` is the JSON-RPC reply to the request (id 1).
    fn isReply(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool {
        if (text.len == 0) return false;
        const v = std.json.parseFromSlice(std.json.Value, gpa, text, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer v.deinit();
        if (v.value != .object) return false;
        const id = v.value.object.get("id") orelse return false;
        if (id != .integer or id.integer != 1) return false;
        return v.value.object.contains("result") or v.value.object.contains("error");
    }

    /// #1147: a file `replay` reads, at most `max_replay` bytes.
    pub fn load(r: *Real, arena: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(r.io, path, arena, .limited(max_replay));
    }

    /// #1147: the clock `tap`'s deadline is on.
    pub fn nowMs(_: *Real) i64 {
        return sock.nowMs();
    }

    /// #1147: a pause between `tap`'s looks.
    pub fn sleepMs(r: *Real, ms: i64) void {
        r.io.sleep(.fromMilliseconds(ms), .awake) catch {};
    }

    pub fn save(r: *Real, path: []const u8, bytes: []const u8) !void {
        try std.Io.Dir.cwd().writeFile(r.io, .{ .sub_path = path, .data = bytes });
    }
};

test "#1147: a recorded session's lines as the requests replaying them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var x: f64 = 0;
    var y: f64 = 0;
    const press = "{\"method\":\"event\",\"params\":{\"kind\":\"pointer\",\"window\":0,\"type\":\"pointer_button\",\"button\":\"left\",\"pressed\":true,\"x\":10,\"y\":20,\"mods\":[]}}";
    const release = "{\"method\":\"event\",\"params\":{\"kind\":\"pointer\",\"window\":0,\"type\":\"pointer_button\",\"button\":\"left\",\"pressed\":false,\"x\":10,\"y\":20,\"mods\":[]}}";
    try std.testing.expect(try replayStep(arena, press, &x, &y) == null);
    const click = (try replayStep(arena, release, &x, &y)).?;
    try std.testing.expectEqualStrings("click", click.method);
    try std.testing.expect(std.mem.indexOf(u8, click.params, "\"x\":10") != null);
    const wheel = (try replayStep(arena, "{\"method\":\"event\",\"params\":{\"kind\":\"scroll\",\"window\":0,\"type\":\"scroll\",\"dx\":0,\"dy\":15,\"mods\":[\"shift\"]}}", &x, &y)).?;
    try std.testing.expectEqualStrings("scroll", wheel.method);
    try std.testing.expect(std.mem.indexOf(u8, wheel.params, "\"y\":20") != null and std.mem.indexOf(u8, wheel.params, "shift") != null);
    const key = (try replayStep(arena, "{\"method\":\"event\",\"params\":{\"kind\":\"key\",\"window\":0,\"type\":\"key\",\"key\":\"enter\",\"pressed\":true,\"mods\":[\"ctrl\"]}}", &x, &y)).?;
    try std.testing.expectEqualStrings("key", key.method);
    try std.testing.expect(try replayStep(arena, "{\"method\":\"event\",\"params\":{\"kind\":\"key\",\"type\":\"key\",\"key\":\"enter\",\"pressed\":false}}", &x, &y) == null);
    const typed = (try replayStep(arena, "{\"method\":\"event\",\"params\":{\"kind\":\"text\",\"window\":0,\"type\":\"text\",\"text\":\"hi\"}}", &x, &y)).?;
    try std.testing.expectEqualStrings("type", typed.method);
    // Not recorded input: passed over.
    for ([_][]const u8{ "", "not json", "{\"result\":[]}", "{\"method\":\"event\",\"params\":{\"kind\":\"frame\"}}", "{\"method\":\"event\",\"params\":3}" }) |l| {
        try std.testing.expect(try replayStep(arena, l, &x, &y) == null);
    }
}
