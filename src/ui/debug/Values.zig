// SPDX-License-Identifier: MIT

//! `zui.debug.Values` (#946): values an app shows a debug client by name,
//! for the debug server's console (`values`, `get`, `set`). The app
//! registers each with a getter and, if it wants it set from outside, a
//! setter: nothing else of the app is reachable (no memory, no code).
//!
//!     try ui.values.add("zoom", app, App.zoomOf, App.setZoom);
//!     try ui.values.add("frames", app, App.framesOf, null); // read-only
//!
//! A getter returns `bool`, `i64`, `f64` or `[]const u8` (the value's
//! kind, fixed when it is added); a setter takes the same and may refuse
//! (any error: the client is told its name). The server calls them on
//! the frame thread, between frames (`Ui.run` polls it): a value set
//! is seen by the next frame.
//!
//! Untrusted values from a client are checked before a setter sees
//! them: the kind (an `int` within `i64`, a `float` finite), text valid
//! UTF-8 of at most `max_text` bytes.

const Values = @This();
const std = @import("std");

/// A value's kind: what its getter returns and its setter takes.
pub const Kind = enum { bool, int, float, text };

/// A value as a getter gives it or a setter takes it.
pub const Value = union(Kind) {
    bool: bool,
    int: i64,
    float: f64,
    /// Borrowed: the app's, until the next frame.
    text: []const u8,
};

/// Most values registered.
pub const max_values = 256;
/// Longest name, in bytes.
pub const max_name = 64;
/// Longest text a client sets, and a getter's shown (cut past it).
pub const max_text = 4096;

/// Why `add` refused.
pub const AddError = error{
    OutOfMemory,
    /// Empty, past `max_name`, or not printable ASCII without spaces.
    InvalidName,
    /// A value of that name is registered already.
    DuplicateValue,
    /// `max_values` registered already.
    TooMany,
};

/// Why `set` refused before the app's setter ran.
pub const SetError = error{
    /// No value of that name.
    UnknownValue,
    /// It has no setter.
    ReadOnly,
    /// Another kind than the value's.
    WrongType,
    /// A float not finite, text past `max_text` or not UTF-8.
    InvalidValue,
};

/// One registered value.
pub const Entry = struct {
    name_buf: [max_name]u8,
    name_len: u8,
    kind: Kind,
    ctx: *anyopaque,
    getter: *const fn (*anyopaque) Value,
    setter: ?*const fn (*anyopaque, Value) anyerror!void,

    /// Its name.
    pub fn name(e: *const Entry) []const u8 {
        return e.name_buf[0..e.name_len];
    }

    /// Whether a client may set it.
    pub fn writable(e: *const Entry) bool {
        return e.setter != null;
    }

    /// Its value now, from the app's getter.
    pub fn read(e: *const Entry) Value {
        return e.getter(e.ctx);
    }
};

gpa: std.mem.Allocator,
entries: std.ArrayList(Entry) = .empty,

/// No values yet.
pub fn init(gpa: std.mem.Allocator) Values {
    return .{ .gpa = gpa };
}

pub fn deinit(v: *Values) void {
    v.entries.deinit(v.gpa);
    v.* = undefined;
}

/// The value's kind for a getter returning `T`.
fn kindOf(comptime T: type) Kind {
    return switch (T) {
        bool => .bool,
        i64 => .int,
        f64 => .float,
        []const u8 => .text,
        else => @compileError("a value's getter returns bool, i64, f64 or []const u8, not " ++ @typeName(T)),
    };
}

/// Registers `name`: `getter(ctx)` gives its value, `setter(ctx, x)` (or
/// null: read-only) takes one from a client. `ctx` is a pointer the
/// app keeps alive while the value is registered. All or nothing.
pub fn add(v: *Values, name: []const u8, ctx: anytype, comptime getter: anytype, comptime setter: anytype) AddError!void {
    const Ctx = @TypeOf(ctx);
    if (@typeInfo(Ctx) != .pointer) @compileError("a value's ctx is a pointer");
    const T = @typeInfo(@TypeOf(getter)).@"fn".return_type.?;
    const kind = comptime kindOf(T);
    const W = struct {
        fn g(p: *anyopaque) Value {
            return @unionInit(Value, @tagName(kind), getter(@as(Ctx, @ptrCast(@alignCast(p)))));
        }
        fn s(p: *anyopaque, x: Value) anyerror!void {
            return setter(@as(Ctx, @ptrCast(@alignCast(p))), @field(x, @tagName(kind)));
        }
    };
    if (!validName(name)) return error.InvalidName;
    if (v.find(name) != null) return error.DuplicateValue;
    if (v.entries.items.len >= max_values) return error.TooMany;
    var e: Entry = .{
        .name_buf = undefined,
        .name_len = @intCast(name.len),
        .kind = kind,
        .ctx = @ptrCast(@constCast(ctx)),
        .getter = &W.g,
        .setter = if (@TypeOf(setter) == @TypeOf(null)) null else &W.s,
    };
    @memcpy(e.name_buf[0..name.len], name);
    try v.entries.append(v.gpa, e);
}

/// 1 to `max_name` printable ASCII bytes, no space.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    for (name) |c| if (c <= ' ' or c > '~') return false;
    return true;
}

/// Removes every value registered with `ctx` (a `State` going).
pub fn removeCtx(v: *Values, ctx: *anyopaque) void {
    var i: usize = 0;
    while (i < v.entries.items.len) {
        if (v.entries.items[i].ctx == ctx) _ = v.entries.orderedRemove(i) else i += 1;
    }
}

/// Unregisters `name`; false when there was none.
pub fn remove(v: *Values, name: []const u8) bool {
    for (v.entries.items, 0..) |*e, i| if (std.mem.eql(u8, e.name(), name)) {
        _ = v.entries.orderedRemove(i);
        return true;
    };
    return false;
}

/// The value registered as `name`; null for none.
pub fn find(v: *const Values, name: []const u8) ?*const Entry {
    for (v.entries.items) |*e| if (std.mem.eql(u8, e.name(), name)) return e;
    return null;
}

/// Sets `name` to `x` through the app's setter, once `x` is checked:
/// `SetError`, or the setter's own error. Text is borrowed for the
/// call: a setter keeping it copies it.
pub fn set(v: *const Values, name: []const u8, x: Value) anyerror!void {
    const e = v.find(name) orelse return error.UnknownValue;
    const setter = e.setter orelse return error.ReadOnly;
    if (@as(Kind, x) != e.kind) return error.WrongType;
    switch (x) {
        .float => |f| if (!std.math.isFinite(f)) return error.InvalidValue,
        .text => |t| if (t.len > max_text or !std.unicode.utf8ValidateSlice(t)) return error.InvalidValue,
        .bool, .int => {},
    }
    return setter(e.ctx, x);
}

const testing = std.testing;

const TestApp = struct {
    on: bool = false,
    n: i64 = 3,
    zoom: f64 = 1,
    title: []const u8 = "hi",
    fn getOn(a: *TestApp) bool {
        return a.on;
    }
    fn setOn(a: *TestApp, x: bool) !void {
        a.on = x;
    }
    fn getN(a: *TestApp) i64 {
        return a.n;
    }
    fn setN(a: *TestApp, x: i64) error{Negative}!void {
        if (x < 0) return error.Negative;
        a.n = x;
    }
    fn getZoom(a: *const TestApp) f64 {
        return a.zoom;
    }
    fn getTitle(a: *TestApp) []const u8 {
        return a.title;
    }
};

test "#946: values registered by name and kind, read and set through the app's functions" {
    var app: TestApp = .{};
    var v: Values = .init(testing.allocator);
    defer v.deinit();
    try v.add("on", &app, TestApp.getOn, TestApp.setOn);
    try v.add("n", &app, TestApp.getN, TestApp.setN);
    try v.add("zoom", @as(*const TestApp, &app), TestApp.getZoom, null);
    try v.add("title", &app, TestApp.getTitle, null);
    try testing.expectEqual(4, v.entries.items.len);
    try testing.expectEqual(Kind.int, v.find("n").?.kind);
    try testing.expectEqual(@as(i64, 3), v.find("n").?.read().int);
    try testing.expect(!v.find("zoom").?.writable());
    try testing.expectEqualStrings("hi", v.find("title").?.read().text);
    try v.set("n", .{ .int = 9 });
    try testing.expectEqual(9, app.n);
    try v.set("on", .{ .bool = true });
    try testing.expect(app.on);
    try testing.expectError(error.Negative, v.set("n", .{ .int = -1 }));
    try testing.expectError(error.WrongType, v.set("n", .{ .float = 1 }));
    try testing.expectError(error.ReadOnly, v.set("zoom", .{ .float = 2 }));
    try testing.expectError(error.UnknownValue, v.set("nope", .{ .int = 1 }));
    try testing.expect(v.remove("n"));
    try testing.expect(!v.remove("n"));
    try testing.expect(v.find("n") == null);
}

test "#946: add refuses bad names, a second of a name, past max_values" {
    var app: TestApp = .{};
    var v: Values = .init(testing.allocator);
    defer v.deinit();
    try testing.expectError(error.InvalidName, v.add("", &app, TestApp.getN, null));
    try testing.expectError(error.InvalidName, v.add("a b", &app, TestApp.getN, null));
    try testing.expectError(error.InvalidName, v.add("caf\xc3\xa9", &app, TestApp.getN, null));
    try testing.expectError(error.InvalidName, v.add(&@as([max_name + 1]u8, @splat('x')), &app, TestApp.getN, null));
    try v.add(&@as([max_name]u8, @splat('x')), &app, TestApp.getN, null);
    try testing.expectError(error.DuplicateValue, v.add(&@as([max_name]u8, @splat('x')), &app, TestApp.getOn, null));
    var buf: [8]u8 = undefined;
    for (1..max_values) |i| try v.add(try std.fmt.bufPrint(&buf, "v{d}", .{i}), &app, TestApp.getN, null);
    try testing.expectError(error.TooMany, v.add("last", &app, TestApp.getN, null));
    try testing.expectEqual(max_values, v.entries.items.len);
}

test "#946: set checks the value: floats finite, text UTF-8 within max_text" {
    const A = struct {
        f: f64 = 0,
        t: [max_text]u8 = undefined,
        len: usize = 0,
        fn getF(a: *@This()) f64 {
            return a.f;
        }
        fn setF(a: *@This(), x: f64) !void {
            a.f = x;
        }
        fn getT(a: *@This()) []const u8 {
            return a.t[0..a.len];
        }
        fn setT(a: *@This(), x: []const u8) !void {
            @memcpy(a.t[0..x.len], x);
            a.len = x.len;
        }
    };
    var app: A = .{};
    var v: Values = .init(testing.allocator);
    defer v.deinit();
    try v.add("f", &app, A.getF, A.setF);
    try v.add("t", &app, A.getT, A.setT);
    try testing.expectError(error.InvalidValue, v.set("f", .{ .float = std.math.inf(f64) }));
    try testing.expectError(error.InvalidValue, v.set("f", .{ .float = std.math.nan(f64) }));
    try testing.expectError(error.InvalidValue, v.set("t", .{ .text = "a\xff" }));
    try testing.expectError(error.InvalidValue, v.set("t", .{ .text = &@as([max_text + 1]u8, @splat('x')) }));
    try v.set("t", .{ .text = &@as([max_text]u8, @splat('x')) });
    try testing.expectEqual(max_text, app.len);
    try v.set("f", .{ .float = 2.5 });
    try testing.expectEqual(2.5, app.f);
}

test "#946: add out of memory leaves nothing registered" {
    const Run = struct {
        fn go(gpa: std.mem.Allocator) !void {
            var app: TestApp = .{};
            var v: Values = .init(gpa);
            defer v.deinit();
            try v.add("a", &app, TestApp.getN, null);
            v.add("b", &app, TestApp.getOn, TestApp.setOn) catch |e| {
                try testing.expectEqual(1, v.entries.items.len);
                return e;
            };
            try testing.expectEqual(2, v.entries.items.len);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.go, .{});
}
