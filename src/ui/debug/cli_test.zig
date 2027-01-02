// SPDX-License-Identifier: MIT

//! Tests of `zui`, the command line (`cli.zig`, #945): every command
//! against a fake forwarder (what the debug server answers, what it was
//! asked), and `cli.Real` against a socket played by the test's thread.

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const cli = @import("cli.zig");
const mcp = @import("mcp.zig");
const discover = @import("discover.zig");
const Bitmap = @import("../render/Bitmap.zig");
const png_writer = @import("../render/png.zig");

const Forward = mcp.Forward;

/// A call the fake was asked.
const Call = struct { path: []const u8, method: []const u8, params: []const u8, timeout_ms: i64 };

/// Answers as the debug server would, and remembers what it was asked.
const Fake = struct {
    gpa: std.mem.Allocator,
    calls: std.ArrayList(Call) = .empty,
    /// Answers by method: a result's JSON, a failure's message, or an
    /// error forwarding.
    answers: []const Answer = &.{},
    /// What a follow gets, a line each, then `follow_end`.
    lines: []const []const u8 = &.{},
    follow_end: Forward.Error = error.DebugServerGone,
    saved_path: []const u8 = "",
    saved: []const u8 = "",

    const Answer = struct { method: []const u8, path: ?[]const u8 = null, reply: union(enum) { result: []const u8, failed: []const u8, err: Forward.Error } };

    fn deinit(f: *Fake) void {
        for (f.calls.items) |c| {
            f.gpa.free(c.path);
            f.gpa.free(c.method);
            f.gpa.free(c.params);
        }
        f.calls.deinit(f.gpa);
        f.gpa.free(f.saved);
        f.gpa.free(f.saved_path);
    }

    fn note(f: *Fake, path: []const u8, method: []const u8, params: []const u8, timeout_ms: i64) !void {
        const p = try f.gpa.dupe(u8, path);
        errdefer f.gpa.free(p);
        const m = try f.gpa.dupe(u8, method);
        errdefer f.gpa.free(m);
        const q = try f.gpa.dupe(u8, params);
        errdefer f.gpa.free(q);
        try f.calls.append(f.gpa, .{ .path = p, .method = m, .params = q, .timeout_ms = timeout_ms });
    }

    pub fn call(f: *Fake, arena: std.mem.Allocator, path: []const u8, method: []const u8, params: []const u8, timeout_ms: i64) Forward.Error!Forward.Reply {
        _ = arena;
        try f.note(path, method, params, timeout_ms);
        for (f.answers) |a| if (std.mem.eql(u8, a.method, method) and (a.path == null or std.mem.eql(u8, a.path.?, path))) return switch (a.reply) {
            .result => |r| .{ .result = r },
            .failed => |m| .{ .failed = m },
            .err => |e| e,
        };
        return .{ .result = "true" };
    }

    pub fn follow(f: *Fake, path: []const u8, method: []const u8, params: []const u8, sink: anytype) !void {
        try f.note(path, method, params, 0);
        for (f.lines) |l| try sink.line(l);
        return f.follow_end;
    }

    pub fn save(f: *Fake, path: []const u8, bytes: []const u8) !void {
        f.gpa.free(f.saved);
        f.gpa.free(f.saved_path);
        f.saved = "";
        f.saved_path = "";
        f.saved = try f.gpa.dupe(u8, bytes);
        f.saved_path = try f.gpa.dupe(u8, path);
    }

    fn only(f: *const Fake, method: []const u8) ?Call {
        var found: ?Call = null;
        for (f.calls.items) |c| if (std.mem.eql(u8, c.method, method)) {
            found = c;
        };
        return found;
    }
};

fn app(path: []const u8, id: []const u8, pid: i32) discover.Found {
    var f: discover.Found = .{ .pid = pid, .path_len = path.len, .app_id_len = id.len };
    @memcpy(f.path_buf[0..path.len], path);
    @memcpy(f.app_id_buf[0..id.len], id);
    return f;
}

const one = [_]discover.Found{app("/run/zui/org.ex.App-42.sock", "org.ex.App", 42)};

/// One run's exit code and output.
const Ran = struct {
    code: u8,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,

    fn deinit(r: *Ran) void {
        r.out.deinit();
        r.err.deinit();
    }
    fn stdout(r: *Ran) []const u8 {
        return r.out.written();
    }
    fn stderr(r: *Ran) []const u8 {
        return r.err.written();
    }
};

fn runIn(fake: *Fake, apps: []const discover.Found, args: []const []const u8) Ran {
    return runApps(fake, .{ .found = apps, .total = apps.len }, args);
}

fn runApps(fake: *Fake, apps: cli.Apps, args: []const []const u8) Ran {
    var r: Ran = .{ .code = 0, .out = .init(testing.allocator), .err = .init(testing.allocator) };
    r.code = cli.run(testing.allocator, args, apps, fake, &r.out.writer, &r.err.writer);
    return r;
}

fn has(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("expected [{s}] in [{s}]\n", .{ part, text });
        return error.TestExpectedEqual;
    }
}

const tree_reply =
    \\[{"role":"window","label":"Ex","value":"","description":"","state":{},"bounds":{"x":0,"y":0,"w":200,"h":100},"parent":null,"depth":0},
    \\{"role":"label","label":"Save","value":"","description":"","state":{},"bounds":{"x":0,"y":0,"w":10,"h":10},"parent":0,"depth":1},
    \\{"role":"button","label":"Save","value":"","description":"","state":{},"bounds":{"x":20,"y":25,"w":20,"h":10},"parent":0,"depth":1},
    \\{"role":"button","label":"Open","value":"","description":"","state":{},"bounds":{"x":50.5,"y":25,"w":20,"h":10},"parent":0,"depth":1},
    \\{"role":"button","label":"Open","value":"","description":"","state":{},"bounds":{"x":80,"y":25,"w":20,"h":10},"parent":0,"depth":1}]
;

test "#945 usage: none, an unknown command or flag, missing arguments exit 2; help exits 0" {
    var fake: Fake = .{ .gpa = testing.allocator };
    defer fake.deinit();
    inline for (.{
        &[_][]const u8{},
        &[_][]const u8{"frob"},
        &[_][]const u8{ "--frob", "tree" },
        &[_][]const u8{"tap"},
        &[_][]const u8{"shot"},
        &[_][]const u8{ "scroll", "Save" },
        &[_][]const u8{ "scroll", "Save", "far" },
        &[_][]const u8{"-a"},
        &[_][]const u8{ "-w", "x", "tree" },
        &[_][]const u8{ "logs", "-l", "loud" },
        &[_][]const u8{ "set", "zoom" },
        &[_][]const u8{ "tree", "extra" },
    }) |args| {
        var r = runIn(&fake, &one, args);
        defer r.deinit();
        try testing.expectEqual(@as(u8, 2), r.code);
        try has(r.stderr(), "zui");
    }
    try testing.expectEqual(@as(usize, 0), fake.calls.items.len);
    var r = runIn(&fake, &one, &.{"--help"});
    defer r.deinit();
    try testing.expectEqual(@as(u8, 0), r.code);
    try has(r.stdout(), "usage: zui");
}

test "#945 the app: the one running, -a by id or pid, none or several exit 3 naming them" {
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "windows", .reply = .{ .result = "[]" } }} };
    defer fake.deinit();
    {
        var r = runIn(&fake, &.{}, &.{"windows"});
        defer r.deinit();
        try testing.expectEqual(@as(u8, 3), r.code);
        try has(r.stderr(), "no zui app is running (start one with ZUI_DEBUG=1)");
    }
    const two = [_]discover.Found{ app("/r/zui/a.A-1.sock", "a.A", 1), app("/r/zui/b.B-2.sock", "b.B", 2) };
    {
        var r = runIn(&fake, &two, &.{"windows"});
        defer r.deinit();
        try testing.expectEqual(@as(u8, 3), r.code);
        try has(r.stderr(), "a.A");
        try has(r.stderr(), "b.B");
        try has(r.stderr(), "-a");
    }
    {
        var r = runIn(&fake, &two, &.{ "-a", "b.B", "windows" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
    }
    {
        var r = runIn(&fake, &two, &.{ "windows", "-a", "1" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
    }
    {
        var r = runIn(&fake, &two, &.{ "-a", "c.C", "windows" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 3), r.code);
        try has(r.stderr(), "c.C");
    }
    try testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    try testing.expectEqualStrings("/r/zui/b.B-2.sock", fake.calls.items[0].path);
    try testing.expectEqualStrings("/r/zui/a.A-1.sock", fake.calls.items[1].path);
}

test "#945 tap: by label, role:label or x,y at the node's centre; none or several exit 4" {
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "tree", .reply = .{ .result = tree_reply } }} };
    defer fake.deinit();
    {
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "tap", "button:Save" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("{\"x\":30,\"y\":30}", fake.only("click").?.params);
    }
    {
        // "Save" alone names a label and a button.
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "tap", "Save" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 4), r.code);
        try has(r.stderr(), "2 nodes");
        try has(r.stderr(), "button");
    }
    {
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "-w", "1", "tap", "Open" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 4), r.code);
    }
    {
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "tap", "Close" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 4), r.code);
        try has(r.stderr(), "Close");
    }
    {
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "tap", "-w", "2", "5,6.5" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("{\"x\":5,\"y\":6.5,\"window\":2}", fake.calls.items[fake.calls.items.len - 1].params);
    }
    // The tree asked of the window named.
    var trees: usize = 0;
    for (fake.calls.items) |c| if (std.mem.eql(u8, c.method, "tree")) {
        trees += 1;
    };
    try testing.expectEqual(@as(usize, 4), trees);
    try testing.expectEqualStrings("{\"window\":1}", fake.calls.items[3].params);
}

test "#945 scroll: a target and dy, dx after" {
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "tree", .reply = .{ .result = tree_reply } }} };
    defer fake.deinit();
    {
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "scroll", "button:Save", "-40" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("{\"x\":30,\"y\":30,\"dx\":0,\"dy\":-40}", fake.only("scroll").?.params);
    }
    {
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "scroll", "1,2", "3", "4" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("{\"x\":1,\"y\":2,\"dx\":4,\"dy\":3}", fake.only("scroll").?.params);
    }
    {
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "scroll", "1,2", "-.5" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("{\"x\":1,\"y\":2,\"dx\":0,\"dy\":-0.5}", fake.only("scroll").?.params);
    }
}

test "scroll -m: modifiers held as it scrolls (Ctrl+wheel); one it doesn't know a usage error" {
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{} };
    defer fake.deinit();
    {
        var r = runIn(&fake, &one, &.{ "scroll", "-m", "ctrl+shift", "1,2", "-40" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("{\"x\":1,\"y\":2,\"dx\":0,\"dy\":-40,\"mods\":[\"ctrl\",\"shift\"]}", fake.only("scroll").?.params);
    }
    {
        var r = runIn(&fake, &one, &.{ "scroll", "-m", "hyper", "1,2", "-40" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 2), r.code);
    }
}

test "#945 key, type, action, wait: their params" {
    var fake: Fake = .{ .gpa = testing.allocator };
    defer fake.deinit();
    {
        var r = runIn(&fake, &one, &.{ "key", "Ctrl+Shift+S" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("{\"key\":\"s\",\"mods\":[\"ctrl\",\"shift\"]}", fake.only("key").?.params);
    }
    {
        var r = runIn(&fake, &one, &.{ "key", "page_down" });
        defer r.deinit();
        try testing.expectEqualStrings("{\"key\":\"page_down\",\"mods\":[]}", fake.only("key").?.params);
    }
    for ([_][]const u8{ "ctrl+nope", "ctrl+", "+s", "" }) |bad| {
        var r = runIn(&fake, &one, &.{ "key", bad });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 2), r.code);
    }
    {
        var r = runIn(&fake, &one, &.{ "type", "hello", "\"world\"" });
        defer r.deinit();
        try testing.expectEqualStrings("{\"text\":\"hello \\\"world\\\"\"}", fake.only("type").?.params);
    }
    {
        var r = runIn(&fake, &one, &.{ "action", "-w", "1", "save" });
        defer r.deinit();
        try testing.expectEqualStrings("{\"name\":\"save\",\"window\":1}", fake.only("fire").?.params);
    }
    {
        var r = runIn(&fake, &one, &.{"wait"});
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("{}", fake.only("wait_idle").?.params);
        try testing.expectEqual(@as(i64, 30_000), fake.only("wait_idle").?.timeout_ms);
    }
}

test "#945 a server's error exits 1 with its message; an app gone exits 3" {
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{
        .{ .method = "tree", .reply = .{ .failed = "invalid params" } },
        .{ .method = "stats", .reply = .{ .err = error.DebugServerGone } },
        .{ .method = "audit", .reply = .{ .err = error.BadReply } },
        .{ .method = "windows", .reply = .{ .err = error.TimedOut } },
    } };
    defer fake.deinit();
    {
        var r = runIn(&fake, &one, &.{ "tree", "-w", "9" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 1), r.code);
        try has(r.stderr(), "invalid params");
    }
    {
        var r = runIn(&fake, &one, &.{"stats"});
        defer r.deinit();
        try testing.expectEqual(@as(u8, 3), r.code);
        try has(r.stderr(), "org.ex.App");
    }
    {
        var r = runIn(&fake, &one, &.{"audit"});
        defer r.deinit();
        try testing.expectEqual(@as(u8, 1), r.code);
    }
    {
        var r = runIn(&fake, &one, &.{"windows"});
        defer r.deinit();
        try testing.expectEqual(@as(u8, 3), r.code);
        try has(r.stderr(), "in time");
    }
}

test "#945 tree, windows, about, audit in words; --json the reply as it came" {
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{
        .{ .method = "tree", .reply = .{ .result = tree_reply } },
        .{ .method = "windows", .reply = .{ .result = "[{\"id\":0,\"title\":\"Ex\\u001b]0;pwned\\u0007\",\"width\":640,\"height\":480,\"focused\":true}]" } },
        .{ .method = "about", .reply = .{ .result = "{\"app_id\":\"org.ex.App\",\"pid\":42,\"version\":\"0.14.0\",\"title\":\"Ex\",\"windows\":1}" } },
        .{ .method = "audit", .reply = .{ .result = "[{\"rule\":\"name\",\"criterion\":\"4.1.2\",\"role\":\"button\",\"label\":\"\",\"bounds\":{\"x\":1,\"y\":2,\"w\":3,\"h\":4},\"detail\":\"no name\"}]" } },
        .{ .method = "stats", .reply = .{ .result = "{\"frames\":3}" } },
    } };
    defer fake.deinit();
    {
        var r = runIn(&fake, &one, &.{"tree"});
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try has(r.stdout(), "window \"Ex\" 0,0 200x100\n  label \"Save\"");
        try has(r.stdout(), "button \"Open\" 50.5,25 20x10");
    }
    {
        var r = runIn(&fake, &one, &.{ "--json", "tree" });
        defer r.deinit();
        try testing.expectEqualStrings(tree_reply ++ "\n", r.stdout());
    }
    {
        var r = runIn(&fake, &one, &.{"windows"});
        defer r.deinit();
        try has(r.stdout(), "0 640x480 focused Ex\\x1b]0;pwned\\x07\n");
    }
    {
        var r = runIn(&fake, &one, &.{"about"});
        defer r.deinit();
        try has(r.stdout(), "org.ex.App");
        try has(r.stdout(), "42");
        try has(r.stdout(), "0.14.0");
    }
    {
        var r = runIn(&fake, &one, &.{"audit"});
        defer r.deinit();
        try has(r.stdout(), "name (4.1.2) button \"\" 1,2 3x4: no name");
    }
    {
        var r = runIn(&fake, &one, &.{"stats"});
        defer r.deinit();
        try has(r.stdout(), "\"frames\": 3");
    }
}

fn testPng(gpa: std.mem.Allocator) ![]u8 {
    var pixels = [_]u32{ 0xff102030, 0xff405060, 0x80000000, 0 };
    return png_writer.encode(gpa, .{ .pixels = &pixels, .width = 2, .height = 2, .stride = 2 });
}

test "#945 shot: the PNG decoded and saved; bad base64 or not a PNG exits 1, nothing saved" {
    const png = try testPng(testing.allocator);
    defer testing.allocator.free(png);
    const b64 = try testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer testing.allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, png);
    const good = try std.fmt.allocPrint(testing.allocator, "{{\"png\":\"{s}\",\"width\":2,\"height\":2}}", .{b64});
    defer testing.allocator.free(good);
    {
        var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "screenshot", .reply = .{ .result = good } }} };
        defer fake.deinit();
        var r = runIn(&fake, &one, &.{ "shot", "-w", "1", "out.png" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("out.png", fake.saved_path);
        try testing.expectEqualSlices(u8, png, fake.saved);
        try testing.expectEqualStrings("{\"window\":1}", fake.only("screenshot").?.params);
        try has(r.stdout(), "out.png: 2x2");
    }
    for ([_][]const u8{
        "{\"png\":\"!!notbase64\",\"width\":2,\"height\":2}",
        "{\"png\":\"!!!!\",\"width\":2,\"height\":2}",
        "{\"png\":\"aGVsbG8=\",\"width\":2,\"height\":2}", // "hello"
        "{\"width\":2}",
        "[1]",
    }) |bad| {
        var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "screenshot", .reply = .{ .result = bad } }} };
        defer fake.deinit();
        var r = runIn(&fake, &one, &.{ "shot", "out.png" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 1), r.code);
        try testing.expectEqualStrings("", fake.saved);
    }
}

const log_lines = [_][]const u8{
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"seq\":0,\"time\":3723004,\"level\":\"info\",\"scope\":\"core\",\"text\":\"hello\"}]}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"log\",\"params\":{\"seq\":1,\"time\":86400000,\"level\":\"warning\",\"scope\":\"x11\",\"text\":\"a\\nb\"}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"dropped\",\"params\":{\"stream\":\"logs\",\"count\":12}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"something_else\",\"params\":{}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"log\",\"params\":{\"seq\":2,\"time\":0,\"level\":\"info\",\"scope\":\"c\\u001b\",\"text\":\"\\u001b[2Jx\\u009b\\u0007\\t\"}}",
};

test "#945 logs: its filters, each line as std's log writes it, dropped lines on stderr; the app going away exits 3" {
    var fake: Fake = .{ .gpa = testing.allocator, .lines = &log_lines };
    defer fake.deinit();
    {
        var r = runIn(&fake, &one, &.{ "logs", "-l", "warn", "-s", "x11,core" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 3), r.code);
        try testing.expectEqualStrings("{\"follow\":true,\"level\":\"warning\",\"scopes\":[\"x11\",\"core\"]}", fake.only("logs").?.params);
        try testing.expectEqualStrings("01:02:03.004 info(core): hello\n00:00:00.000 warning(x11): a\\x0ab\n00:00:00.000 info(c\\x1b): \\x1b[2Jx\\xc2\\x9b\\x07\t\n", r.stdout());
        try has(r.stderr(), "12 log lines dropped");
        try has(r.stderr(), "went away");
    }
    {
        var r = runIn(&fake, &one, &.{ "logs", "--json" });
        defer r.deinit();
        try testing.expectEqualStrings("{\"follow\":true}", fake.calls.items[1].params);
        try testing.expectEqualStrings(log_lines[0] ++ "\n" ++ log_lines[1] ++ "\n" ++ log_lines[2] ++ "\n" ++ log_lines[3] ++ "\n" ++ log_lines[4] ++ "\n", r.stdout());
    }
    {
        // The server refusing the filter.
        var refusing: Fake = .{ .gpa = testing.allocator, .lines = &.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"invalid params\"}}"}, .follow_end = error.TimedOut };
        defer refusing.deinit();
        var r = runIn(&refusing, &one, &.{ "logs", "-s", "a,,b" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 1), r.code);
        try has(r.stderr(), "invalid params");
        try testing.expectEqualStrings("{\"follow\":true,\"scopes\":[\"a\",\"b\"]}", refusing.only("logs").?.params);
    }
}

test "#945 events: kinds and window, each event a line" {
    var fake: Fake = .{ .gpa = testing.allocator, .lines = &.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[]}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":4,\"time\":1000,\"kind\":\"key\",\"window\":1,\"type\":\"key\",\"sym\":\"s\",\"pressed\":true}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"dropped\",\"params\":{\"stream\":\"events\",\"count\":2}}",
    } };
    defer fake.deinit();
    var r = runIn(&fake, &one, &.{ "events", "--kinds", "key,frame", "-w", "1" });
    defer r.deinit();
    try testing.expectEqualStrings("{\"follow\":true,\"kinds\":[\"key\",\"frame\"],\"window\":1}", fake.only("events").?.params);
    try testing.expectEqualStrings("00:00:01.000 key w1 type=\"key\" sym=\"s\" pressed=true\n", r.stdout());
    try has(r.stderr(), "2 events dropped");
}

test "#945 a reply or event nested deeper than JSON's writer takes is cut, not a crash" {
    const depth = 400;
    const deep = try testing.allocator.alloc(u8, 2 * depth);
    defer testing.allocator.free(deep);
    @memset(deep[0..depth], '[');
    @memset(deep[depth..], ']');
    const line = try std.fmt.allocPrint(testing.allocator, "{{\"method\":\"event\",\"params\":{{\"seq\":0,\"time\":0,\"kind\":\"key\",\"window\":0,\"deep\":{s},\"type\":\"key\"}}}}", .{deep});
    defer testing.allocator.free(line);
    var fake: Fake = .{ .gpa = testing.allocator, .lines = &.{ "{\"id\":1,\"result\":[]}", line }, .answers = &.{
        .{ .method = "stats", .reply = .{ .result = deep } },
        .{ .method = "get", .reply = .{ .result = deep } },
    } };
    defer fake.deinit();
    var r = runIn(&fake, &one, &.{"events"});
    defer r.deinit();
    try testing.expectEqualStrings("00:00:00.000 key w0 deep=[[[[[[[[...]]]]]]]] type=\"key\"\n", r.stdout());
    for ([_][]const []const u8{ &.{"stats"}, &.{ "get", "x" } }) |args| {
        var shown = runIn(&fake, &one, args);
        defer shown.deinit();
        try testing.expectEqual(@as(u8, 1), shown.code);
    }
}

test "#945 get prints the value; set sends it as the kind get gives" {
    const Case = struct { got: []const u8, given: []const u8, sent: ?[]const u8 };
    for ([_]Case{
        .{ .got = "3", .given = "4", .sent = "4" },
        .{ .got = "{\"name\":\"n\",\"value\":-3}", .given = "-9", .sent = "-9" },
        .{ .got = "1.5", .given = "2", .sent = "2" },
        .{ .got = "{\"value\":1.5,\"kind\":\"float\"}", .given = "0.25", .sent = "0.25" },
        .{ .got = "true", .given = "off", .sent = "false" },
        .{ .got = "false", .given = "1", .sent = "true" },
        .{ .got = "\"abc\"", .given = "4", .sent = "\"4\"" },
        .{ .got = "{\"value\":\"abc\",\"cut\":true}", .given = "x y", .sent = "\"x y\"" },
        .{ .got = "3", .given = "x", .sent = null },
        .{ .got = "3", .given = "99999999999999999999", .sent = null },
        .{ .got = "1.5", .given = "nan", .sent = null },
        .{ .got = "true", .given = "maybe", .sent = null },
        .{ .got = "[1]", .given = "1", .sent = null },
    }) |c| {
        var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "get", .reply = .{ .result = c.got } }} };
        defer fake.deinit();
        var r = runIn(&fake, &one, &.{ "set", "n", c.given });
        defer r.deinit();
        try testing.expectEqualStrings("{\"name\":\"n\"}", fake.only("get").?.params);
        if (c.sent) |s| {
            try testing.expectEqual(@as(u8, 0), r.code);
            const want = try std.fmt.allocPrint(testing.allocator, "{{\"name\":\"n\",\"value\":{s}}}", .{s});
            defer testing.allocator.free(want);
            try testing.expectEqualStrings(want, fake.only("set").?.params);
        } else {
            try testing.expect(r.code != 0);
            try testing.expect(fake.only("set") == null);
        }
    }
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "get", .reply = .{ .result = "{\"name\":\"t\",\"value\":\"hi there\"}" } }} };
    defer fake.deinit();
    var r = runIn(&fake, &one, &.{ "get", "t" });
    defer r.deinit();
    try testing.expectEqualStrings("hi there\n", r.stdout());
    var unknown: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "get", .reply = .{ .failed = "no value named zoom" } }} };
    defer unknown.deinit();
    var u = runIn(&unknown, &one, &.{ "set", "zoom", "2" });
    defer u.deinit();
    try testing.expectEqual(@as(u8, 1), u.code);
    try has(u.stderr(), "no value named zoom");
}

test "#945 devices: every app's about within 500 ms, one not answering still listed" {
    const two = [_]discover.Found{ app("/r/zui/a.A-1.sock", "a.A", 1), app("/r/zui/b.B-2.sock", "b.B", 2) };
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{
        .{ .method = "about", .path = "/r/zui/a.A-1.sock", .reply = .{ .err = error.TimedOut } },
        .{ .method = "about", .path = "/r/zui/b.B-2.sock", .reply = .{ .result = "{\"app_id\":\"b.B\",\"pid\":2,\"version\":\"0.14.0\",\"title\":\"Bee\",\"windows\":2}" } },
    } };
    defer fake.deinit();
    var r = runIn(&fake, &two, &.{"devices"});
    defer r.deinit();
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings("a.A\t1\t(not answering)\nb.B\t2\tBee\n", r.stdout());
    for (fake.calls.items) |c| try testing.expectEqual(@as(i64, 500), c.timeout_ms);
    var none = runIn(&fake, &.{}, &.{"devices"});
    defer none.deinit();
    try testing.expectEqual(@as(u8, 0), none.code);
    try testing.expectEqualStrings("", none.stdout());
}

test "#945 review: devices --json: one array, each app's about or null" {
    const two = [_]discover.Found{ app("/r/zui/a.A-1.sock", "a.A", 1), app("/r/zui/b.B-2.sock", "b.B", 2) };
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{
        .{ .method = "about", .path = "/r/zui/a.A-1.sock", .reply = .{ .err = error.TimedOut } },
        .{ .method = "about", .path = "/r/zui/b.B-2.sock", .reply = .{ .result = "{\"title\":\"Bee\"}" } },
    } };
    defer fake.deinit();
    var r = runIn(&fake, &two, &.{ "--json", "devices" });
    defer r.deinit();
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings("[{\"app_id\":\"a.A\",\"pid\":1,\"path\":\"/r/zui/a.A-1.sock\",\"about\":null},{\"app_id\":\"b.B\",\"pid\":2,\"path\":\"/r/zui/b.B-2.sock\",\"about\":{\"title\":\"Bee\"}}]\n", r.stdout());
    var none = runIn(&fake, &.{}, &.{ "--json", "devices" });
    defer none.deinit();
    try testing.expectEqualStrings("[]\n", none.stdout());
}

/// A buffered writer whose flush fails (a full disk).
fn fullDisk(buf: []u8) std.Io.Writer {
    return .{ .buffer = buf, .vtable = &.{ .drain = std.Io.Writer.failingDrain } };
}

test "#945 review: output that can't be flushed exits 1, help too" {
    var fake: Fake = .{ .gpa = testing.allocator };
    defer fake.deinit();
    var out_buf: [16 << 10]u8 = undefined;
    var err_buf: [4 << 10]u8 = undefined;
    var out = fullDisk(&out_buf);
    var err = fullDisk(&err_buf);
    try testing.expectEqual(@as(u8, 1), cli.run(testing.allocator, &.{"--help"}, .{}, &fake, &out, &err));
    var good: std.Io.Writer.Allocating = .init(testing.allocator);
    defer good.deinit();
    var err2 = fullDisk(&err_buf);
    // Usage (2) written to a stderr that fails stays 2.
    try testing.expectEqual(@as(u8, 2), cli.run(testing.allocator, &.{"nonsense"}, .{}, &fake, &good.writer, &err2));
}

test "#945 out of memory anywhere exits 1, nothing leaked" {
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "tree", .reply = .{ .result = tree_reply } }} };
    defer fake.deinit();
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        const code = cli.run(failing.allocator(), &.{ "--timeout", "0", "tap", "button:Save" }, .{ .found = &one, .total = 1 }, &fake, &out.writer, &err.writer);
        if (!failing.has_induced_failure) {
            try testing.expectEqual(@as(u8, 0), code);
            break;
        }
        try testing.expectEqual(@as(u8, 1), code);
    }
}

// cli.Real against a socket the test's thread plays.

const Peer = struct {
    fd: linux.fd_t,
    /// What it answers each connection's request with, then closes;
    /// null: reads it and never answers.
    answer: ?[]const u8,
    /// After answering, read until the client hangs up instead of closing.
    hold: bool = false,
    got: [256]u8 = undefined,
    got_len: usize = 0,

    fn serve(p: *Peer) void {
        const rc = linux.accept4(p.fd, null, null, linux.SOCK.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return;
        const c: linux.fd_t = @intCast(rc);
        defer _ = linux.close(c);
        while (std.mem.indexOfScalar(u8, p.got[0..p.got_len], '\n') == null and p.got_len < p.got.len) {
            const n = linux.read(c, p.got[p.got_len..].ptr, p.got.len - p.got_len);
            if (linux.errno(n) != .SUCCESS or n == 0) return;
            p.got_len += n;
        }
        const a = p.answer orelse {
            var b: [16]u8 = undefined;
            _ = linux.read(c, &b, b.len); // until the client hangs up
            return;
        };
        // In two writes, so the client reads it in pieces.
        const half = a.len / 2;
        _ = linux.write(c, a.ptr, half);
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 20 * std.time.ns_per_ms }, null);
        _ = linux.write(c, a[half..].ptr, a.len - half);
        if (p.hold) {
            var b: [16]u8 = undefined;
            _ = linux.read(c, &b, b.len);
        }
    }
};

fn listenAt(path: [:0]const u8) !linux.fd_t {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const fd: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.TestUnexpectedResult;
    _ = linux.listen(fd, 1);
    return fd;
}

const Lines = struct {
    gpa: std.mem.Allocator,
    got: std.ArrayList([]u8) = .empty,
    pub fn line(l: *Lines, text: []const u8) !void {
        const copy = try l.gpa.dupe(u8, text);
        errdefer l.gpa.free(copy);
        try l.got.append(l.gpa, copy);
    }
    fn deinit(l: *Lines) void {
        for (l.got.items) |t| l.gpa.free(t);
        l.got.deinit(l.gpa);
    }
};

test "#945 cli.Real: a follow's reply and notifications a line each, then the app gone; a call that never answers times out" {
    var rt: discover.TestRuntime = .{};
    try rt.init();
    defer rt.deinit();
    var buf: [discover.max_path]u8 = undefined;
    const path = try rt.sub(&buf, "app.sock");
    const fd = try listenAt(path);
    defer _ = linux.close(fd);
    var real: cli.Real = .{ .io = testing.io, .gpa = testing.allocator };

    var peer: Peer = .{ .fd = fd, .answer = "{\"id\":1,\"result\":[]}\r\n{\"method\":\"log\"}\n\n{\"method\":\"dropped\"}\n{\"cut" };
    {
        const t = try std.Thread.spawn(.{}, Peer.serve, .{&peer});
        var lines: Lines = .{ .gpa = testing.allocator };
        defer lines.deinit();
        const got = real.follow(path, "logs", "{\"follow\":true}", &lines);
        _ = linux.shutdown(fd, linux.SHUT.RDWR); // a peer never reached stops waiting
        t.join();
        try testing.expectError(error.DebugServerGone, got);
        try testing.expectEqual(@as(usize, 3), lines.got.items.len);
        try testing.expectEqualStrings("{\"id\":1,\"result\":[]}", lines.got.items[0]);
        try testing.expectEqualStrings("{\"method\":\"dropped\"}", lines.got.items[2]);
    }
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"follow\":true}}\n", peer.got[0..peer.got_len]);

    var buf2: [discover.max_path]u8 = undefined;
    const path2 = try rt.sub(&buf2, "silent.sock");
    const fd2 = try listenAt(path2);
    defer _ = linux.close(fd2);
    var silent: Peer = .{ .fd = fd2, .answer = null };
    {
        const t = try std.Thread.spawn(.{}, Peer.serve, .{&silent});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const got = real.call(arena.allocator(), path2, "about", "{}", 50);
        _ = linux.shutdown(fd2, linux.SHUT.RDWR);
        t.join();
        try testing.expectError(error.TimedOut, got);
    }

    // #945 review: empty lines and a line that isn't the reply keep the
    // reply's deadline.
    var buf3: [discover.max_path]u8 = undefined;
    const path3 = try rt.sub(&buf3, "blank.sock");
    const fd3 = try listenAt(path3);
    defer _ = linux.close(fd3);
    var blank: Peer = .{ .fd = fd3, .answer = "\n{\"method\":\"log\"}\nnot json\n", .hold = true };
    {
        const t = try std.Thread.spawn(.{}, Peer.serve, .{&blank});
        var quick: cli.Real = .{ .io = testing.io, .gpa = testing.allocator, .reply_ms = 200 };
        var got_lines: Lines = .{ .gpa = testing.allocator };
        defer got_lines.deinit();
        const got = quick.follow(path3, "logs", "{\"follow\":true}", &got_lines);
        _ = linux.shutdown(fd3, linux.SHUT.RDWR);
        t.join();
        try testing.expectError(error.TimedOut, got);
    }

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var lines: Lines = .{ .gpa = testing.allocator };
    defer lines.deinit();
    try testing.expectError(error.DebugServerGone, real.call(arena.allocator(), "/nonexistent/zui.sock", "about", "{}", 50));
    try testing.expectError(error.DebugServerGone, real.follow("/nonexistent/zui.sock", "logs", "{}", &lines));
}

// `zui` against a real debug server and app (headless), the app run on
// the test's thread while the command line waits on another.

const Server = @import("Server.zig");
const Ui = @import("../core/Ui.zig");
const Headless = @import("../platform/headless/Window.zig");
const Log = @import("log.zig");

const OkApp = struct {
    clicks: u32 = 0,
    zoom: f64 = 1,

    fn zoomOf(a: *OkApp) f64 {
        return a.zoom;
    }
    fn setZoom(a: *OkApp, z: f64) !void {
        a.zoom = z;
    }

    fn build(a: *OkApp, f: *Ui.Frame) !void {
        const id = f.id(@src(), 0);
        try f.describe(.{ .id = id, .role = .button, .label = "OK", .bounds = .{ .x = 2, .y = 2, .w = 10, .h = 10 } });
        if ((try f.interact(id, .{ .x = 2, .y = 2, .w = 10, .h = 10 }, .{ .click = true })).clicked) a.clicks += 1;
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .color = .hex(0xff0000) } });
    }
};

const Live = struct {
    args: []const []const u8,
    apps: []const discover.Found,
    out: std.Io.Writer.Allocating = .init(testing.allocator),
    err: std.Io.Writer.Allocating = .init(testing.allocator),
    code: u8 = 255,
    done: std.atomic.Value(bool) = .init(false),

    fn go(l: *Live) void {
        var real: cli.Real = .{ .io = testing.io, .gpa = testing.allocator };
        l.code = cli.run(testing.allocator, l.args, .{ .found = l.apps, .total = l.apps.len }, &real, &l.out.writer, &l.err.writer);
        l.done.store(true, .release);
    }

    fn deinit(l: *Live) void {
        l.out.deinit();
        l.err.deinit();
    }
};

test "#945 against a real debug server: tap by label clicks the app, shot saves its PNG, logs follows until it goes" {
    var rt: discover.TestRuntime = .{};
    try rt.init();
    defer rt.deinit();
    var buf: [discover.max_path]u8 = undefined;
    const path = try rt.sub(&buf, "ok.App-7.sock");
    var ring_buf: [16 << 10]u8 = undefined;
    var ring: Log.Ring = .init(&ring_buf);
    var server = try Server.listen(testing.allocator, path);
    var server_open = true;
    defer if (server_open) server.deinit();
    server.log_ring = &ring;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.debug = &server;
    var w: Headless = try .open(testing.allocator, 16, 16, 1);
    defer w.close();
    var a: OkApp = .{};
    try ui.values.add("zoom", &a, OkApp.zoomOf, OkApp.setZoom);
    w.advance(16);
    try ui.run(testing.io, &w, &a, OkApp.build); // a first frame: the tree

    const apps = [_]discover.Found{app(path, "ok.App", 7)};
    var shot_buf: [discover.max_path]u8 = undefined;
    const shot_path = try rt.sub(&shot_buf, "s.png");
    for ([_][]const []const u8{ &.{ "tap", "OK" }, &.{ "shot", shot_path }, &.{ "set", "zoom", "1.5" } }) |args| {
        var live: Live = .{ .args = args, .apps = &apps };
        defer live.deinit();
        const t = try std.Thread.spawn(.{}, Live.go, .{&live});
        var turns: usize = 0;
        while (!live.done.load(.acquire) and turns < 5000) : (turns += 1) {
            w.advance(16);
            try ui.run(testing.io, &w, &a, OkApp.build);
            _ = linux.nanosleep(&.{ .sec = 0, .nsec = std.time.ns_per_ms }, null);
        }
        t.join();
        try testing.expectEqual(@as(u8, 0), live.code);
    }
    w.advance(16);
    try ui.run(testing.io, &w, &a, OkApp.build); // the click heard
    try testing.expectEqual(@as(u32, 1), a.clicks);
    try testing.expectEqual(@as(f64, 1.5), a.zoom);
    var file_buf: [4096]u8 = undefined;
    const saved = try std.Io.Dir.cwd().readFile(testing.io, shot_path, &file_buf);
    try testing.expectEqualSlices(u8, "\x89PNG", saved[0..4]);

    ring.push(.warn, "core", "kept");
    var live: Live = .{ .args = &.{ "logs", "-l", "warn" }, .apps = &apps };
    defer live.deinit();
    const t = try std.Thread.spawn(.{}, Live.go, .{&live});
    // Time for it to connect and follow, then a line that only a
    // notification brings.
    for (0..2) |round| {
        for (0..100) |_| {
            w.advance(16);
            try ui.run(testing.io, &w, &a, OkApp.build);
            _ = linux.nanosleep(&.{ .sec = 0, .nsec = 2 * std.time.ns_per_ms }, null);
        }
        if (round == 0) ring.push(.err, "x11", "later");
    }
    ui.debug = null;
    server.deinit(); // the app gone: the follow ends
    server_open = false;
    t.join();
    try testing.expectEqual(@as(u8, 3), live.code);
    try has(live.out.written(), " warning(core): kept\n");
    try has(live.out.written(), " error(x11): later\n");
    try has(live.err.written(), "went away");
}

test "#945 review: set by the kind get names, not the value's JSON type; a float any finite number" {
    const Case = struct { got: []const u8, given: []const u8, sent: ?[]const u8 };
    for ([_]Case{
        // The server writes a float of 2.0 as `2`.
        .{ .got = "{\"name\":\"zoom\",\"kind\":\"float\",\"value\":2,\"writable\":true}", .given = "1.5", .sent = "1.5" },
        // A float that isn't finite comes as null.
        .{ .got = "{\"name\":\"zoom\",\"kind\":\"float\",\"value\":null,\"writable\":true}", .given = "0.5", .sent = "0.5" },
        // Past the debug server's pixel limit.
        .{ .got = "{\"name\":\"zoom\",\"kind\":\"float\",\"value\":1.5,\"writable\":true}", .given = "2.5e7", .sent = "25000000" },
        .{ .got = "{\"name\":\"zoom\",\"kind\":\"float\",\"value\":1.5,\"writable\":true}", .given = "inf", .sent = null },
        .{ .got = "{\"name\":\"n\",\"kind\":\"int\",\"value\":3,\"writable\":true}", .given = "1.5", .sent = null },
        .{ .got = "{\"name\":\"t\",\"kind\":\"text\",\"value\":\"\",\"writable\":true}", .given = "4", .sent = "\"4\"" },
        .{ .got = "{\"name\":\"b\",\"kind\":\"bool\",\"value\":false,\"writable\":true}", .given = "on", .sent = "true" },
        .{ .got = "{\"name\":\"b\",\"kind\":\"colour\",\"value\":false,\"writable\":true}", .given = "on", .sent = null },
    }) |c| {
        var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "get", .reply = .{ .result = c.got } }} };
        defer fake.deinit();
        var r = runIn(&fake, &one, &.{ "set", "n", c.given });
        defer r.deinit();
        if (c.sent) |s| {
            try testing.expectEqual(@as(u8, 0), r.code);
            const want = try std.fmt.allocPrint(testing.allocator, "{{\"name\":\"n\",\"value\":{s}}}", .{s});
            defer testing.allocator.free(want);
            try testing.expectEqualStrings(want, fake.only("set").?.params);
        } else {
            try testing.expect(r.code != 0);
            try testing.expect(fake.only("set") == null);
        }
    }
}

const hidden_tree =
    \\[{"role":"window","label":"Ex","value":"","description":"","state":{},"bounds":{"x":0,"y":0,"w":200,"h":100},"parent":null,"depth":0},
    \\{"role":"button","label":"Save","value":"","description":"","state":{"clipped":true},"bounds":{"x":0,"y":0,"w":10,"h":10},"parent":0,"depth":1},
    \\{"role":"button","label":"Save","value":"","description":"","state":{"clipped":false},"bounds":{"x":20,"y":25,"w":0,"h":10},"parent":0,"depth":1},
    \\{"role":"button","label":"Save","value":"","description":"","state":{"clipped":false},"bounds":{"x":40,"y":20,"w":20,"h":10},"parent":0,"depth":1},
    \\{"role":"button","label":"Gone","value":"","description":"","state":{"clipped":true},"bounds":{"x":0,"y":0,"w":10,"h":10},"parent":0,"depth":1},
    \\{"role":"label","label":"note: unsaved","value":"","description":"","state":{},"bounds":{"x":0,"y":50,"w":10,"h":10},"parent":0,"depth":1}]
;

test "#945 review: tap and scroll pass over clipped and empty nodes, telling how many; a prefix only a role's name is a role" {
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "tree", .reply = .{ .result = hidden_tree } }} };
    defer fake.deinit();
    {
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "tap", "Save" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("{\"x\":50,\"y\":25}", fake.only("click").?.params);
    }
    {
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "scroll", "button:Save", "5" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("{\"x\":50,\"y\":25,\"dx\":0,\"dy\":5}", fake.only("scroll").?.params);
    }
    {
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "tap", "Gone" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 4), r.code);
        try has(r.stderr(), "1 out of view");
    }
    {
        var r = runIn(&fake, &one, &.{ "--timeout", "0", "tap", "note: unsaved" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("{\"x\":5,\"y\":55}", fake.only("click").?.params);
    }
}

test "#945 review: DEL and C1 from the app escaped in words and in --json; a newline in an event's member name too" {
    const tree = "[{\"role\":\"button\",\"label\":\"a\x7fb\xc2\x9bc\",\"value\":\"\",\"description\":\"\",\"state\":{},\"bounds\":{\"x\":0,\"y\":0,\"w\":2,\"h\":2},\"parent\":null,\"depth\":0}]";
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "tree", .reply = .{ .result = tree } }}, .lines = &.{
        "{\"id\":1,\"result\":[]}",
        "{\"method\":\"event\",\"params\":{\"seq\":0,\"time\":0,\"kind\":\"key\",\"window\":0,\"x\\ny\":\"\x7f\"}}",
    } };
    defer fake.deinit();
    {
        var r = runIn(&fake, &one, &.{"tree"});
        defer r.deinit();
        try testing.expectEqualStrings("button \"a\\u007fb\\u009bc\" 0,0 2x2\n", r.stdout());
    }
    {
        var r = runIn(&fake, &one, &.{ "--json", "tree" });
        defer r.deinit();
        try has(r.stdout(), "\"a\\u007fb\\u009bc\"");
        try testing.expect(std.mem.indexOfAny(u8, r.stdout(), "\x7f\xc2") == null);
    }
    {
        var r = runIn(&fake, &one, &.{"events"});
        defer r.deinit();
        try testing.expectEqualStrings("00:00:00.000 key w0 x\\x0ay=\"\\u007f\"\n", r.stdout());
    }
    {
        var r = runIn(&fake, &one, &.{ "--json", "events" });
        defer r.deinit();
        try testing.expect(std.mem.indexOfScalar(u8, r.stdout(), 0x7f) == null);
        try has(r.stdout(), "\\u007f");
    }
}

test "#945 review: no runtime directory exits 2; apps past the listing told; several lists the matches; a number no pid has names an id" {
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{.{ .method = "windows", .reply = .{ .result = "[]" } }} };
    defer fake.deinit();
    for ([_][]const u8{ "windows", "devices" }) |cmd| {
        var r = runApps(&fake, .{ .no_runtime = true }, &.{cmd});
        defer r.deinit();
        try testing.expectEqual(@as(u8, 2), r.code);
        try has(r.stderr(), "XDG_RUNTIME_DIR");
    }
    const three = [_]discover.Found{ app("/r/zui/1234-1.sock", "1234", 1), app("/r/zui/a.A-2.sock", "a.A", 2), app("/r/zui/a.A-3.sock", "a.A", 3) };
    {
        var r = runApps(&fake, .{ .found = three[0..1], .total = 70 }, &.{"windows"});
        defer r.deinit();
        try testing.expectEqual(@as(u8, 3), r.code);
        try has(r.stderr(), "70");
    }
    {
        var r = runApps(&fake, .{ .found = three[0..1], .total = 70 }, &.{"devices"});
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try has(r.stderr(), "69 more");
    }
    {
        var r = runIn(&fake, &three, &.{ "-a", "a.A", "windows" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 3), r.code);
        try has(r.stderr(), "2 zui apps");
        try testing.expect(std.mem.indexOf(u8, r.stderr(), "1234") == null);
    }
    {
        var r = runIn(&fake, &three, &.{ "-a", "1234", "windows" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("/r/zui/1234-1.sock", fake.calls.items[fake.calls.items.len - 1].path);
    }
    {
        var r = runIn(&fake, &three, &.{ "-a", "3", "windows" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("/r/zui/a.A-3.sock", fake.calls.items[fake.calls.items.len - 1].path);
    }
}

test "#945 review: cli.Real's follow times out when the app never answers its request" {
    var rt: discover.TestRuntime = .{};
    try rt.init();
    defer rt.deinit();
    var buf: [discover.max_path]u8 = undefined;
    const path = try rt.sub(&buf, "stopped.sock");
    const fd = try listenAt(path);
    defer _ = linux.close(fd);
    var real: cli.Real = .{ .io = testing.io, .gpa = testing.allocator, .reply_ms = 50 };
    var silent: Peer = .{ .fd = fd, .answer = null };
    const t = try std.Thread.spawn(.{}, Peer.serve, .{&silent});
    var lines: Lines = .{ .gpa = testing.allocator };
    defer lines.deinit();
    const got = real.follow(path, "logs", "{\"follow\":true}", &lines);
    _ = linux.shutdown(fd, linux.SHUT.RDWR);
    t.join();
    try testing.expectError(error.TimedOut, got);
}

test "#1027 methods lists an app's own, call sends one its params and prints its JSON; a bad name or params is usage" {
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{
        .{ .method = "methods", .reply = .{ .result = "[{\"name\":\"app.document\",\"description\":\"The document.\",\"params\":{},\"writes\":false},{\"name\":\"app.rename\",\"description\":\"\",\"params\":{},\"writes\":true}]" } },
        .{ .method = "app.document", .reply = .{ .result = "{\"title\":\"Doc\"}" } },
        .{ .method = "app.rename", .reply = .{ .failed = "give a \"title\"" } },
    } };
    defer fake.deinit();
    var l = runIn(&fake, &one, &.{"methods"});
    defer l.deinit();
    try testing.expectEqual(@as(u8, 0), l.code);
    try testing.expectEqualStrings("app.document  The document.\napp.rename  (writes)\n", l.stdout());
    var c = runIn(&fake, &one, &.{ "call", "app.document" });
    defer c.deinit();
    try testing.expectEqual(@as(u8, 0), c.code);
    try testing.expectEqualStrings("{}", fake.only("app.document").?.params);
    try testing.expectEqualStrings("{\"title\":\"Doc\"}\n", c.stdout());
    var e = runIn(&fake, &one, &.{ "call", "app.rename", "{\"name\":\"x\"}" });
    defer e.deinit();
    try testing.expectEqual(@as(u8, 1), e.code);
    try testing.expectEqualStrings("{\"name\":\"x\"}", fake.only("app.rename").?.params);
    try has(e.stderr(), "give a \"title\"");
    for ([_][]const []const u8{ &.{ "call", "tree" }, &.{ "call", "app." }, &.{ "call", "app.x", "[1]" }, &.{ "call", "app.x", "{" }, &.{"call"} }) |args| {
        var u = runIn(&fake, &one, args);
        defer u.deinit();
        try testing.expectEqual(@as(u8, 2), u.code);
    }
}

test "#1027 review: call's params on several lines sent on one" {
    var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{
        .{ .method = "app.rename", .reply = .{ .result = "null" } },
    } };
    defer fake.deinit();
    var c = runIn(&fake, &one, &.{ "call", "app.rename", "{\n  \"title\": \"a\\nb\"\n}" });
    defer c.deinit();
    try testing.expectEqual(@as(u8, 0), c.code);
    try testing.expectEqualStrings("{\"title\":\"a\\nb\"}", fake.only("app.rename").?.params);
}

test "#1147 review: tap waits for its target on top: an unnamed overlay over it, not inside it, refuses; a child of it takes (by ancestry in one snapshot); a failed look clicks nothing" {
    const tree = "[{\"role\":\"button\",\"label\":\"Save\",\"value\":\"\",\"description\":\"\",\"state\":{},\"bounds\":{\"x\":0,\"y\":0,\"w\":40,\"h\":20},\"parent\":null,\"depth\":0}," ++
        "{\"role\":\"label\",\"label\":\"\",\"value\":\"\",\"description\":\"\",\"state\":{},\"bounds\":{\"x\":5,\"y\":5,\"w\":10,\"h\":10},\"parent\":0,\"depth\":1}," ++
        "{\"role\":\"group\",\"label\":\"\",\"value\":\"\",\"description\":\"\",\"state\":{},\"bounds\":{\"x\":5,\"y\":5,\"w\":10,\"h\":10},\"parent\":null,\"depth\":0}]";
    {
        // The overlay (index 2, no parent) at the centre: covered.
        var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{
            .{ .method = "tree", .reply = .{ .result = tree } },
            .{ .method = "wait_idle", .reply = .{ .result = "true" } },
            .{ .method = "inspect", .reply = .{ .result = "{\"semantic\":{\"role\":\"group\",\"label\":\"\",\"index\":2,\"ancestors\":[]}}" } },
        } };
        defer fake.deinit();
        var r = runIn(&fake, &one, &.{ "--timeout", "150", "tap", "Save" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 4), r.code);
        try testing.expect(fake.only("click") == null);
    }
    {
        // The look fails: nothing is clicked.
        var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{
            .{ .method = "tree", .reply = .{ .result = tree } },
            .{ .method = "wait_idle", .reply = .{ .result = "true" } },
            .{ .method = "inspect", .reply = .{ .err = error.TimedOut } },
        } };
        defer fake.deinit();
        var r = runIn(&fake, &one, &.{ "--timeout", "150", "tap", "Save" });
        defer r.deinit();
        try testing.expect(r.code != 0);
        try testing.expect(fake.only("click") == null);
    }
    {
        // Its own unnamed child (index 1, parent 0): on top.
        var fake: Fake = .{ .gpa = testing.allocator, .answers = &.{
            .{ .method = "tree", .reply = .{ .result = tree } },
            .{ .method = "wait_idle", .reply = .{ .result = "true" } },
            .{ .method = "inspect", .reply = .{ .result = "{\"semantic\":{\"role\":\"label\",\"label\":\"\",\"index\":1,\"ancestors\":[{\"role\":\"button\",\"label\":\"Save\"}]}}" } },
        } };
        defer fake.deinit();
        var r = runIn(&fake, &one, &.{ "--timeout", "150", "tap", "Save" });
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expect(fake.only("click") != null);
    }
}
