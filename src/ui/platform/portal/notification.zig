// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Notifications outside the window (`Frame.notify`): what an app says
//! (`Notification`), the limits it's held to (`check`), the two bodies it
//! is sent as, and what comes back when the user picks an action
//! (`Action`, `Frame.notification_actions`). The calls are in
//! `portal/Desktop.zig`; this part builds and is tested everywhere.
//!
//! Two services take notifications. A sandboxed app (Flatpak) goes
//! through the Notification portal: the portal knows its app id. An app
//! on the host talks to the notification server itself
//! (`org.freedesktop.Notifications`): the portal can't tell which app a
//! host process is, and GNOME drops what it sends for one (gnome-shell
//! answers the backend `InvalidApp` for the empty app id, after the
//! portal has already said yes to us).
//!
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Notification.html;
//! https://specifications.freedesktop.org/notification-spec/latest/ (Notify, hints, markup).

const std = @import("std");
const wire = @import("../dbus/wire.zig");

/// How much a notification asks for attention. The portal takes the
/// names; the notification server an urgency (low 0, normal 1, else 2).
pub const Priority = enum { low, normal, high, urgent };

/// A button under a notification: what it says and the action a click
/// reports (`Action.name`).
pub const Button = struct {
    label: []const u8,
    action: []const u8,
};

/// A notification: an id of the app's choosing (sending the same id
/// again replaces it; `Frame.withdraw` takes it away), what it says, and
/// what clicking it or one of its buttons reports.
pub const Notification = struct {
    /// The app's name for it, 1 to `max_name` bytes.
    id: []const u8,
    /// One short line, up to `max_title` bytes.
    title: []const u8,
    /// Plain text, up to `max_body` bytes; the desktop may wrap or cut it.
    body: []const u8 = "",
    /// An icon theme name ("dialog-information"), or none: the app's.
    icon: []const u8 = "",
    priority: Priority = .normal,
    /// The action a click on the notification itself reports; none, no
    /// action.
    default_action: []const u8 = "",
    /// Up to `max_buttons`.
    buttons: []const Button = &.{},
    /// The app's name, shown with it by the notification server (an app
    /// on the host; the portal knows the app).
    app_name: []const u8 = "",
};

/// The longest id, action or button label.
pub const max_name = 64;
/// The longest title.
pub const max_title = 256;
/// The longest body.
pub const max_body = 4096;
/// The most buttons (GNOME shows 3).
pub const max_buttons = 3;

/// What notifying fails with before anything is sent: a notification
/// `check` refuses, or no service to send it to (no session bus,
/// `Ui.connectDesktop` not called, or not Linux).
pub const Error = error{ OutOfMemory, InvalidNotification, NoPortal };

/// The action the notification server reports for a click on the
/// notification itself; no button may have it.
pub const fdo_default = "default";

/// A user picked an action (`Frame.notification_actions`): the
/// notification's id and the action's name, `default_action` for a
/// click on the notification itself.
pub const Action = struct {
    id_buf: [max_name]u8 = undefined,
    id_len: u8 = 0,
    name_buf: [max_name]u8 = undefined,
    name_len: u8 = 0,

    /// `id` and `name` copied in; null if either is empty or too long.
    pub fn init(id_: []const u8, name_: []const u8) ?Action {
        if (id_.len == 0 or id_.len > max_name or name_.len == 0 or name_.len > max_name) return null;
        var a: Action = .{ .id_len = @intCast(id_.len), .name_len = @intCast(name_.len) };
        @memcpy(a.id_buf[0..id_.len], id_);
        @memcpy(a.name_buf[0..name_.len], name_);
        return a;
    }

    /// The notification's id.
    pub fn id(a: *const Action) []const u8 {
        return a.id_buf[0..a.id_len];
    }

    /// The action's name.
    pub fn name(a: *const Action) []const u8 {
        return a.name_buf[0..a.name_len];
    }
};

/// Whether `n` may be sent: an id and every action 1 to `max_name`
/// bytes, labels up to `max_name`, the title and body within theirs, at
/// most `max_buttons`, no button named `fdo_default`, no action starting
/// with `exported_prefix`, and all of it UTF-8 without NULs.
/// `InvalidNotification` otherwise.
pub fn check(n: Notification) error{InvalidNotification}!void {
    if (n.id.len == 0 or n.buttons.len > max_buttons) return error.InvalidNotification;
    try text(n.id, max_name);
    try text(n.title, max_title);
    try text(n.body, max_body);
    try text(n.icon, max_name);
    try action(n.default_action);
    try text(n.app_name, max_name);
    for (n.buttons) |b| {
        if (b.action.len == 0 or std.mem.eql(u8, b.action, fdo_default)) return error.InvalidNotification;
        try action(b.action);
        try text(b.label, max_name);
    }
}

/// The portal activates an action named `app.<name>` through the app's
/// `org.freedesktop.Application.ActivateAction("<name>")`, not the
/// `ActionInvoked` signal `Frame.notification_actions` hears, so no
/// action may start with it.
// ponytail: no exported actions from notifications; an app that wants
// one run by the portal (launching it if need be) needs a way to ask.
pub const exported_prefix = "app.";

fn action(name: []const u8) error{InvalidNotification}!void {
    if (std.mem.startsWith(u8, name, exported_prefix)) return error.InvalidNotification;
    try text(name, max_name);
}

fn text(s: []const u8, max: usize) error{InvalidNotification}!void {
    if (s.len > max or !wire.validString(s)) return error.InvalidNotification;
}

/// The portal's `AddNotification(s id, a{sv} notification)` body.
pub fn writePortal(w: *wire.Writer, n: Notification) wire.Writer.Error!void {
    try w.string(n.id);
    const dict = try w.beginArray('{');
    try entry(w, "title", n.title);
    if (n.body.len > 0) try entry(w, "body", n.body);
    try entry(w, "priority", @tagName(n.priority));
    if (n.icon.len > 0) {
        try w.structure();
        try w.string("icon");
        try w.variant("(sv)");
        try w.structure();
        try w.string("themed");
        try w.variant("as");
        const names = try w.beginArray('s');
        try w.string(n.icon);
        try w.endArray(names);
    }
    if (n.default_action.len > 0) try entry(w, "default-action", n.default_action);
    if (n.buttons.len > 0) {
        try w.structure();
        try w.string("buttons");
        try w.variant("aa{sv}");
        const list = try w.beginArray('a');
        for (n.buttons) |b| {
            const button = try w.beginArray('{');
            try entry(w, "label", b.label);
            try entry(w, "action", b.action);
            try w.endArray(button);
        }
        try w.endArray(list);
    }
    try w.endArray(dict);
}

/// A `{sv}` entry holding a string.
fn entry(w: *wire.Writer, key: []const u8, value: []const u8) wire.Writer.Error!void {
    try w.structure();
    try w.string(key);
    try w.variant("s");
    try w.string(value);
}

/// The notification server's `Notify(s app_name, u replaces_id,
/// s app_icon, s summary, s body, as actions, a{sv} hints,
/// i expire_timeout)` body; `replaces` is the server's id for the one it
/// replaces, or 0. The body's `&`, `<` and `>` are escaped: servers read
/// it as markup.
// ponytail: escaped for every server; one without `body-markup`
// (GetCapabilities) may show the entities. Ask it once if one does.
pub fn writeFdo(w: *wire.Writer, n: Notification, replaces: u32) wire.Writer.Error!void {
    try w.string(n.app_name);
    try w.uint32(replaces);
    try w.string(n.icon);
    try w.string(n.title);
    try escaped(w, n.body);
    const actions = try w.beginArray('s');
    if (n.default_action.len > 0) {
        try w.string(fdo_default);
        try w.string("");
    }
    for (n.buttons) |b| {
        try w.string(b.action);
        try w.string(b.label);
    }
    try w.endArray(actions);
    const hints = try w.beginArray('{');
    try w.structure();
    try w.string("urgency");
    try w.variant("y");
    try w.byte(switch (n.priority) {
        .low => 0,
        .normal => 1,
        .high, .urgent => 2,
    });
    try w.endArray(hints);
    try w.int32(-1); // the server's own timeout
}

/// Writes `s` as a string with `&`, `<` and `>` as entities.
fn escaped(w: *wire.Writer, s: []const u8) wire.Writer.Error!void {
    var buf: [max_body * 5]u8 = undefined; // "&amp;" at most 5 bytes per byte
    var n: usize = 0;
    for (s) |c| {
        const rep: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            else => &.{c},
        };
        if (n + rep.len > buf.len) return error.Invalid;
        @memcpy(buf[n..][0..rep.len], rep);
        n += rep.len;
    }
    try w.string(buf[0..n]);
}

const testing = std.testing;

test "check: ids, actions and labels bounded, at most 3 buttons, no NULs" {
    const ok: Notification = .{ .id = "build-done", .title = "Build done", .body = "3 warnings", .buttons = &.{
        .{ .label = "Open", .action = "open" },
        .{ .label = "Dismiss", .action = "dismiss" },
    } };
    try check(ok);
    var bad = ok;
    bad.id = "";
    try testing.expectError(error.InvalidNotification, check(bad));
    bad = ok;
    bad.id = "x";
    try check(bad);
    const long: [max_name + 1]u8 = @splat('x');
    bad.id = &long;
    try testing.expectError(error.InvalidNotification, check(bad));
    bad = ok;
    bad.title = "a\x00b";
    try testing.expectError(error.InvalidNotification, check(bad));
    bad = ok;
    bad.body = "\xff";
    try testing.expectError(error.InvalidNotification, check(bad));
    bad = ok;
    bad.buttons = &.{ ok.buttons[0], ok.buttons[0], ok.buttons[0], ok.buttons[0] };
    try testing.expectError(error.InvalidNotification, check(bad));
    bad = ok;
    bad.buttons = &.{.{ .label = "Click", .action = "default" }};
    try testing.expectError(error.InvalidNotification, check(bad));
    bad = ok;
    bad.buttons = &.{.{ .label = "No action", .action = "" }};
    try testing.expectError(error.InvalidNotification, check(bad));
    const body: [max_body]u8 = @splat('<');
    bad = ok;
    bad.body = &body;
    try check(bad);
}

test "an action keeps its id and name; too long or empty is none" {
    const a = Action.init("build-done", "open").?;
    try testing.expectEqualStrings("build-done", a.id());
    try testing.expectEqualStrings("open", a.name());
    try testing.expectEqual(null, Action.init("", "open"));
    const long: [max_name + 1]u8 = @splat('x');
    try testing.expectEqual(null, Action.init("x", &long));
}

test "the portal's body: id, then title, body, priority, icon, default action, buttons" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try writePortal(&w, .{ .id = "n1", .title = "T", .body = "B", .icon = "dialog-information", .priority = .urgent, .default_action = "show", .buttons = &.{.{ .label = "Open", .action = "open" }} });
    var r: wire.Reader = .init(body.items, "sa{sv}", .little);
    try testing.expectEqualStrings("n1", try r.string());
    var dict = try r.array();
    const want = [_][]const u8{ "title", "body", "priority", "icon", "default-action", "buttons" };
    for (want) |key| {
        var e = try dict.structure();
        try testing.expectEqualStrings(key, try e.string());
        var v = try e.variant();
        if (std.mem.eql(u8, key, "icon")) {
            var icon = try v.structure();
            try testing.expectEqualStrings("themed", try icon.string());
            var names_v = try icon.variant();
            var names = try names_v.array();
            try testing.expectEqualStrings("dialog-information", try names.string());
        } else if (std.mem.eql(u8, key, "buttons")) {
            var list = try v.array();
            var b = try list.array();
            for ([_][2][]const u8{ .{ "label", "Open" }, .{ "action", "open" } }) |kv| {
                var be = try b.structure();
                try testing.expectEqualStrings(kv[0], try be.string());
                var bv = try be.variant();
                try testing.expectEqualStrings(kv[1], try bv.string());
            }
            try testing.expect(list.peek() == null);
        } else {
            const s = try v.string();
            if (std.mem.eql(u8, key, "priority")) try testing.expectEqualStrings("urgent", s);
        }
    }
    try testing.expect(dict.peek() == null);
}

test "the notification server's body: escaped body, default then buttons as actions, urgency" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try writeFdo(&w, .{ .id = "n1", .title = "a<b", .body = "x < y & z", .priority = .low, .default_action = "show", .buttons = &.{.{ .label = "Open", .action = "open" }}, .app_name = "Todo" }, 7);
    var r: wire.Reader = .init(body.items, "susssasa{sv}i", .little);
    try testing.expectEqualStrings("Todo", try r.string());
    try testing.expectEqual(7, try r.uint32());
    try testing.expectEqualStrings("", try r.string());
    try testing.expectEqualStrings("a<b", try r.string()); // the summary is plain text
    try testing.expectEqualStrings("x &lt; y &amp; z", try r.string());
    var actions = try r.array();
    for ([_][]const u8{ "default", "", "open", "Open" }) |s| try testing.expectEqualStrings(s, try actions.string());
    try testing.expect(actions.peek() == null);
    var hints = try r.array();
    var e = try hints.structure();
    try testing.expectEqualStrings("urgency", try e.string());
    var v = try e.variant();
    try testing.expectEqual(0, try v.byte());
    try testing.expectEqual(-1, try r.int32());
}

test "check: action names starting with app. are refused (the portal would activate them as exported actions)" {
    const ok: Notification = .{ .id = "n", .title = "T", .default_action = "show", .buttons = &.{.{ .label = "Open", .action = "open" }} };
    try check(ok);
    var bad = ok;
    bad.default_action = "app.show";
    try testing.expectError(error.InvalidNotification, check(bad));
    bad = ok;
    bad.buttons = &.{.{ .label = "Open", .action = "app.open" }};
    try testing.expectError(error.InvalidNotification, check(bad));
}
