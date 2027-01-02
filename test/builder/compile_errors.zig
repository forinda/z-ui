// SPDX-License-Identifier: MIT

//! The builder's compile-time checks (#848): each case (the build
//! option `case`, set by build.zig) is a screen that must not compile,
//! and build.zig checks the error says why.

const std = @import("std");
const zui = @import("zui");
const case = @import("case").name;
const zb = zui.builder;

const App = struct {
    gpa: std.mem.Allocator,
    on: bool = false,
    count: u32 = 0,
    text: std.ArrayList(u8) = .empty,
    dock: zui.widgets.Dock = .{ .panels = &.{} },
    layout: zui.widgets.DockLayout = .{},
    pub const Msg = enum { go };
    pub fn update(_: *App, _: Msg) void {}
    fn panel(_: *const App, ui: *zb.Ui(App), _: usize) zb.Ui(App).Node {
        return ui.label("x").node();
    }
};

const Slotted = struct {
    on: bool = false,
    pub const Slot = enum { list };
};

const WithAssets = struct {
    pub const assets = struct {
        pub const logo: zui.media.Embedded = .{ .name = "logo", .kind = .png, .bytes = "" };
    };
};

const NoGpa = struct {
    text: std.ArrayList(u8) = .empty,
};

const NoUpdate = struct {
    pub const Msg = enum { go };
};

/// #1133: components, whole and with a piece missing or mistyped.
fn Pane(comptime miss: []const u8) type {
    return struct {
        const Self = @This();
        pub const name = "Pane";
        pub const Msg = enum { go };
        pub const Event = if (std.mem.eql(u8, miss, "event")) void else enum { done };
        pub fn update(_: *Self, _: if (std.mem.eql(u8, miss, "update")) u8 else Msg) ?Event {
            return null;
        }
        pub fn view(_: *const Self, ui: *zb.Ui(Self)) zb.Ui(Self).Node {
            return ui.label("x").node();
        }
    };
}

const NoView = struct {
    pub const name = "NoView";
    pub const Msg = enum { go };
    pub const Event = void;
    pub fn update(_: *NoView, _: Msg) ?Event {
        return null;
    }
};

const NearMiss = struct {
    pub const name = "NearMiss";
    pub const Msg = enum { go };
    pub const Event = void;
    pub fn Update(_: *NearMiss, _: Msg) ?Event {
        return null;
    }
    pub fn update(_: *NearMiss, _: Msg) ?Event {
        return null;
    }
    pub fn view(_: *const NearMiss, ui: *zb.Ui(NearMiss)) zb.Ui(NearMiss).Node {
        return ui.label("x").node();
    }
};

const Host = struct {
    pane: Pane("") = .{},
    no_view: NoView = .{},
    near: NearMiss = .{},
    bad_update: Pane("update") = .{},
    pub const Msg = union(enum) { other: u8 };
    pub fn update(_: *Host, _: Msg) void {}
};

fn host(app: *const Host, ui: *zb.Ui(Host)) void {
    const a: *Host = @constCast(app);
    if (comptime is("component_no_view")) _ = ui.component(&a.no_view, .no_view);
    if (comptime is("component_near_miss")) _ = ui.component(&a.near, .near);
    if (comptime is("component_bad_update")) _ = ui.component(&a.bad_update, .bad_update);
    if (comptime is("component_unheard")) _ = ui.component(&a.pane, .pane);
    if (comptime is("component_not_pointer")) _ = ui.component(a.pane, .pane);
}

fn is(comptime name: []const u8) bool {
    return comptime std.mem.eql(u8, case, name);
}

fn screen(_: *const App, ui: *zb.Ui(App)) void {
    if (comptime is("unknown_prop")) _ = ui.label("x").set(.kind, .primary);
    if (comptime is("wrong_type")) _ = ui.row().set(.gap, true);
    if (comptime is("no_event")) _ = ui.label("x").on(.click, .go);
    if (comptime is("bad_msg")) _ = ui.button("x").on(.click, .nope);
    if (comptime is("bad_bind_name")) _ = ui.checkbox("x", .nope);
    if (comptime is("bad_bind_type")) _ = ui.checkbox("x", .count);
    if (comptime is("mount_non_node")) _ = ui.row().mount(.{3});
    if (comptime is("leaf_mount")) _ = ui.label("x").mount(.{});
    if (comptime is("slider_bind_type")) _ = ui.slider("x", .count);
    if (comptime is("toggle_group_bind_type")) _ = ui.toggleGroup(&.{"x"}, .count);
    if (comptime is("radio_no_bind")) _ = ui.radioGroup(&.{"x"}, .on);
    if (comptime is("form_field_not_form")) _ = ui.formField(.count, "x", .{}, "x");
    if (comptime is("date_bind_type")) _ = ui.dateField("x", .on);
    if (comptime is("actions_without_msg")) ui.actions(&.{});
    if (comptime is("index_on_button")) _ = ui.button("x").onIndex(.go);
    if (comptime is("pdf_view_bind_type")) _ = ui.pdfView("x", .on);
    if (comptime is("dock_bind_type")) _ = ui.dock(.count, App.panel);
    if (comptime is("dock_layout_bind_type")) _ = ui.dockLayout(.on, &.{}, App.panel);
    if (comptime is("index_on_dock")) _ = ui.dock(.dock, App.panel).onIndex(.go);
    if (comptime is("dock_layout_mount")) _ = ui.dockLayout(.layout, &.{}, App.panel).mount(.{});
    if (comptime is("strip_actions_on_layout")) _ = ui.dockLayout(.layout, &.{}, App.panel).stripActions(App.panel);
    if (comptime is("on_button_not_click")) _ = ui.checkbox("x", .on).onWith(.change, .go, .{ .button = .secondary });
    if (comptime is("on_ignore_without_mods")) _ = ui.button("x").onWith(.click, .go, .{ .ignore = .{ .shift = true } });
}

fn noGpa(_: *const NoGpa, ui: *zb.Ui(NoGpa)) void {
    if (comptime is("no_gpa")) _ = ui.textField("x", .text);
    if (comptime is("search_no_gpa")) _ = ui.searchField("x", .text);
}

test {
    _ = &screen;
    _ = &noGpa;
    _ = &host;
    if (comptime is("msg_without_update")) _ = zb.Ui(NoUpdate);
    if (comptime is("zon_unknown_kind")) _ = @as(zb.Screen(App), @import("zon/unknown_kind.zon"));
    if (comptime is("zon_unknown_prop")) _ = @as(zb.Screen(App), @import("zon/unknown_prop.zon"));
    if (comptime is("zon_missing_msg")) _ = @as(zb.Screen(App), @import("zon/missing_msg.zon"));
    if (comptime is("zon_bad_bind")) _ = @as(zb.Screen(App), @import("zon/bad_bind.zon"));
    if (comptime is("zon_unknown_asset")) _ = @as(zb.Screen(WithAssets), @import("zon/unknown_asset.zon"));
    if (comptime is("zon_unfilled_slot")) {
        var f: zui.Ui.Frame = undefined;
        var app: Slotted = .{};
        zb.show(&f, &app, @import("zon/unfilled_slot.zon"), .{}) catch {};
    }
}
