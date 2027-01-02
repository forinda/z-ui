// SPDX-License-Identifier: MIT

//! Components (#1133): self-contained pieces of a builder screen, each a
//! struct holding its own state, with its own messages and the events
//! its parent hears. What `zui.builder.Ui(App).component` mounts.
//!
//!     const Explorer = struct {
//!         selected: ?u32 = null,
//!         pub const name = "Explorer";
//!         pub const Msg = union(enum) { select: u32 };
//!         pub const Event = union(enum) { opened: u32 };
//!         pub fn update(self: *Explorer, msg: Msg) ?Event { ... }
//!         pub fn view(self: *const Explorer, ui: *zui.builder.Ui(Explorer)) zui.builder.Ui(Explorer).Node { ... }
//!     };
//!
//!     // In the app: a field for it, a message hearing it.
//!     explorer: Explorer = .{},
//!     pub const Msg = union(enum) { explorer: Explorer.Event, ... };
//!     ... ui.component(&app.explorer, .explorer) ...
//!
//! Its `Msg` goes to its own `update` (no prop drilling: the parent never
//! sees it); what `update` returns, an `Event`, reaches the parent's
//! `update` as the parent's `Msg` variant of the name it was mounted
//! with. `Event` may be `void` (a component the parent never hears).
//! Optional: `deinit(self, gpa)`, and (#1134) `actions(self) []const
//! zui.Action`: live while the focus is inside it (the nearest component
//! around the focus first, then the app's), heard as its `Msg`'s
//! `.action` with the action's name.
// ponytail: the menu bar and palette list the app's actions, not those
// in scope; a frame's scoped actions kept for the next one's lists would
// do it.
//!
//! The contract is checked at compile time (`Component`); each piece
//! missing or of the wrong shape is an error naming the type, the piece
//! and the declaration to add; a near miss (`Update`, `Actions`) is an
//! error too, never an optional piece silently left out.

const std = @import("std");
const Action = @import("../core/action.zig").Action;

/// Checks `C` against the component contract (`Ui` is the builder's
/// `Ui` function, so `view`'s type can be named) and gives what the
/// builder calls. Every missing or mistyped piece is a compile error.
pub fn Component(comptime C: type, comptime Ui: fn (type) type) type {
    comptime {
        const name = @typeName(C);
        if (@typeInfo(C) != .@"struct") @compileError(name ++ ": a component is a struct (its fields are its state)");
        nearMisses(C);
        need(C, "Msg", "pub const Msg = union(enum) { ... }: the messages it handles itself");
        need(C, "Event", "pub const Event = union(enum) { ... } (or void): what its parent hears");
        need(C, "name", "pub const name: []const u8 = \"...\": what screen readers call it");
        need(C, "update", "pub fn update(self: *" ++ name ++ ", msg: Msg) ?Event");
        need(C, "view", "pub fn view(self: *const " ++ name ++ ", ui: *zui.builder.Ui(" ++ name ++ ")) zui.builder.Ui(" ++ name ++ ").Node");
        switch (@typeInfo(C.Msg)) {
            .@"union", .@"enum" => {},
            else => @compileError(name ++ ".Msg must be a union(enum) or an enum, not " ++ @typeName(C.Msg)),
        }
        if (C.Event != void) switch (@typeInfo(C.Event)) {
            .@"union", .@"enum" => {},
            else => @compileError(name ++ ".Event must be a union(enum), an enum or void, not " ++ @typeName(C.Event)),
        };
        if (@TypeOf(C.name) != []const u8 and !isString(@TypeOf(C.name))) @compileError(name ++ ".name must be a string: pub const name = \"...\"");
        signature(C, "update", fn (*C, C.Msg) ?C.Event);
        signature(C, "view", fn (*const C, *Ui(C)) Ui(C).Node);
        if (@hasDecl(C, "deinit")) signature(C, "deinit", fn (*C, std.mem.Allocator) void);
        if (@hasDecl(C, "actions")) {
            signature(C, "actions", fn (*const C) []const Action);
            if (@typeInfo(C.Msg) != .@"union" or !@hasField(C.Msg, "action") or @FieldType(C.Msg, "action") != []const u8)
                @compileError(name ++ " has actions: its Msg needs action: []const u8, the name of the one chosen (pub const Msg = union(enum) { action: []const u8, ... })");
        }
    }
    return struct {
        pub const Msg = C.Msg;
        pub const Event = C.Event;
        pub const name: []const u8 = C.name;
        /// `update`, its error passed on.
        pub fn update(c: *C, msg: C.Msg) !?C.Event {
            return c.update(msg);
        }
        pub fn deinit(c: *C, gpa: std.mem.Allocator) void {
            if (@hasDecl(C, "deinit")) c.deinit(gpa);
        }
    };
}

fn isString(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8,
        else => false,
    };
}

fn need(comptime C: type, comptime decl: []const u8, comptime how: []const u8) void {
    if (!@hasDecl(C, decl)) @compileError(@typeName(C) ++ " is not a component: it has no " ++ decl ++ ". Add " ++ how);
}

fn signature(comptime C: type, comptime decl: []const u8, comptime Want: type) void {
    const have = @typeInfo(@TypeOf(@field(C, decl)));
    const want = @typeInfo(Want).@"fn";
    const shape = @typeName(Want);
    if (have != .@"fn") @compileError(@typeName(C) ++ "." ++ decl ++ " is not a function; a component's is " ++ shape);
    const h = have.@"fn";
    if (h.param_types.len != want.param_types.len) @compileError(@typeName(C) ++ "." ++ decl ++ " takes " ++ std.fmt.comptimePrint("{d}", .{h.param_types.len}) ++ " parameters; a component's is " ++ shape);
    for (h.param_types, want.param_types, 0..) |hp, wp, i| if (hp != wp)
        @compileError(@typeName(C) ++ "." ++ decl ++ "'s parameter " ++ std.fmt.comptimePrint("{d}", .{i + 1}) ++ " is " ++ @typeName(hp orelse anyopaque) ++ ", not " ++ @typeName(wp.?) ++ "; a component's is " ++ shape);
    // It may fail: `!?Event` is as good as `?Event`, the builder returns the error.
    const ret = h.return_type orelse @compileError(@typeName(C) ++ "." ++ decl ++ "'s return type can't be generic");
    const payload = switch (@typeInfo(ret)) {
        .error_union => |eu| eu.payload,
        else => ret,
    };
    if (payload != want.return_type.?) @compileError(@typeName(C) ++ "." ++ decl ++ " returns " ++ @typeName(ret) ++ ", not " ++ @typeName(want.return_type.?) ++ "; a component's is " ++ shape);
}

/// Every name the contract knows, so a near miss (`Update`, `Actions`)
/// is an error, not an optional piece left out unseen.
const known = [_][]const u8{ "Msg", "Event", "name", "update", "view", "actions", "deinit" };

fn nearMisses(comptime C: type) void {
    for (@typeInfo(C).@"struct".decl_names) |d| for (known) |k| {
        if (!std.mem.eql(u8, d, k) and std.ascii.eqlIgnoreCase(d, k))
            @compileError(@typeName(C) ++ "." ++ d ++ ": did you mean " ++ k ++ "? A component's names are case-sensitive");
    };
}

/// A parent mounting `C` as `tag`: the parent's `Msg` needs a variant
/// `tag` carrying `C.Event`, so `C`'s events reach the parent's `update`
/// as its own. Checked where it's mounted.
pub fn hear(comptime Parent: type, comptime C: type, comptime tag: @EnumLiteral(), ev: C.Event) Parent.Msg {
    comptime check(Parent, C, tag);
    return @unionInit(Parent.Msg, @tagName(tag), ev);
}

/// `hear`'s check alone.
pub fn check(comptime Parent: type, comptime C: type, comptime tag: @EnumLiteral()) void {
    if (C.Event == void) return;
    const field = @tagName(tag);
    if (!@hasDecl(Parent, "Msg") or @typeInfo(Parent.Msg) != .@"union")
        @compileError(@typeName(Parent) ++ " mounts " ++ @typeName(C) ++ ", whose events it hears: give it pub const Msg = union(enum) { " ++ field ++ ": " ++ @typeName(C) ++ ".Event, ... }");
    if (!@hasField(Parent.Msg, field)) @compileError(@typeName(Parent) ++ ".Msg has no ." ++ field ++ " to hear " ++ @typeName(C) ++ "'s events: add " ++ field ++ ": " ++ @typeName(C) ++ ".Event");
    const Payload = @FieldType(Parent.Msg, field);
    if (Payload != C.Event) @compileError(@typeName(Parent) ++ ".Msg." ++ field ++ " carries " ++ @typeName(Payload) ++ ", not " ++ @typeName(C) ++ ".Event");
}
