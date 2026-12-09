// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The tray icon (`Frame.tray`): the pieces of a StatusNotifierItem and
//! its dbusmenu that build and are tested everywhere: what the app shows
//! (`Item`: title, status, an icon by name or as pixels, a tooltip, a
//! menu flattened into `Entry`s), its copy kept between frames (`copy`),
//! what changed since the last (`Parts`), and the answers to the calls
//! a tray host makes (`answer`), which also say what the user did
//! (`Event`). The bus side, registering with the watcher and sending the
//! answers, is `portal/TrayItem.zig`.
//!
//! A StatusNotifierItem is an object at `/StatusNotifierItem` on a name
//! of the app's own (`org.kde.StatusNotifierItem-<pid>-1`), registered
//! with the StatusNotifierWatcher; tray hosts (KDE's panel, GNOME's
//! AppIndicator extension, waybar) read its properties and call its
//! methods: `Activate` (a click), `SecondaryActivate` (a middle click),
//! `Scroll`. Its `Menu` property names a `com.canonical.dbusmenu` object
//! at `/MenuBar`: a tree of items by number (0 the root), fetched with
//! `GetLayout`, its clicks sent back as `Event(id, "clicked")`. Ids are
//! an item's place in the flattened menu, plus one; a new menu bumps the
//! layout's revision (`LayoutUpdated`) and the host fetches it again.
//!
//! Anyone on the bus may call these objects, so every call is checked:
//! its signature, its ids, how many it lists. What isn't right is an
//! error reply; nothing is heard from it.
//!
//! Spec: https://www.freedesktop.org/wiki/Specifications/StatusNotifierItem/StatusNotifierItem/;
//! https://www.freedesktop.org/wiki/Specifications/StatusNotifierItem/StatusNotifierWatcher/;
//! https://github.com/AyatanaIndicators/libdbusmenu/blob/master/libdbusmenu-glib/dbus-menu.xml
//! (com.canonical.dbusmenu).

const std = @import("std");
const wire = @import("../dbus/wire.zig");
const log = std.log.scoped(.portal);

/// Where the item is exported.
pub const item_path = "/StatusNotifierItem";
/// Where its menu is exported (the item's `Menu` property).
pub const menu_path = "/MenuBar";
/// The item's interface.
pub const item_interface = "org.kde.StatusNotifierItem";
/// The menu's interface.
pub const menu_interface = "com.canonical.dbusmenu";
const properties_interface = "org.freedesktop.DBus.Properties";
const introspectable_interface = "org.freedesktop.DBus.Introspectable";
/// The most menu entries kept; past it the rest aren't shown.
// ponytail: a tray menu longer than this is cut; a bigger budget if an
// app needs one (hosts show a few dozen at most).
pub const max_entries = 256;
/// The longest action name a click reports (`Chosen.action`); a longer
/// one is chosen without it.
pub const max_action = 128;
/// The most ids one call may list (`GetGroupProperties`,
/// `AboutToShowGroup`, `EventGroup`); more is refused whole.
pub const max_ids = 1024;
/// The most events kept between frames; past it they're dropped.
pub const max_events = 32;
/// The widest and tallest icon pixmap sent, in pixels.
pub const max_icon_side = 256;

/// What the item asks of the user, as the host shows it: `passive`
/// hidden or set aside, `active` shown, `needs_attention` called out.
pub const Status = enum {
    passive,
    active,
    needs_attention,

    /// The spec's word for it.
    pub fn name(s: Status) []const u8 {
        return switch (s) {
            .passive => "Passive",
            .active => "Active",
            .needs_attention => "NeedsAttention",
        };
    }
};

/// What kind of app the item is; hosts may group by it. Read once, when
/// the item registers.
pub const Category = enum {
    application_status,
    communications,
    system_services,
    hardware,

    /// The spec's word for it.
    pub fn name(c: Category) []const u8 {
        return switch (c) {
            .application_status => "ApplicationStatus",
            .communications => "Communications",
            .system_services => "SystemServices",
            .hardware => "Hardware",
        };
    }
};

/// An icon as pixels, as the spec sends them: `width` × `height`, 4
/// bytes a pixel, ARGB32 in network byte order (big-endian), not
/// premultiplied. Borrowed.
pub const Pixmap = struct {
    width: u16,
    height: u16,
    /// `width` × `height` × 4 bytes, rows top to bottom.
    argb: []const u8,
};

/// One menu entry, flattened: entries come in the order the menu shows
/// them, a submenu's entries after it. Its dbusmenu id is its index + 1.
pub const Entry = struct {
    /// The id of the entry it's in (its index + 1); 0 for the menu itself.
    parent: u16 = 0,
    /// What it says; `_` is shown as it is.
    label: []const u8 = "",
    enabled: bool = true,
    /// A check mark: true or false; null for an entry that is never
    /// checked.
    checked: ?bool = null,
    /// A line between groups instead of an entry.
    separator: bool = false,
    /// The action fired when it's chosen (`Action.name`); empty for none.
    action: []const u8 = "",
    /// Where it is among the app's menu items: the item, and the one in
    /// its submenu when it is in one (`Chosen`).
    item: u16 = 0,
    sub: ?u16 = null,
};

/// What the tray shows. Borrowed; `copy` keeps one.
pub const Item = struct {
    /// What the app is known by among tray items (hosts remember which
    /// to hide by it). Read once, when the item registers.
    id: []const u8,
    /// The app's name, for hosts that show it.
    title: []const u8 = "",
    status: Status = .active,
    category: Category = .application_status,
    /// An icon from the icon theme (`mail-unread`), which hosts prefer;
    /// empty for none.
    icon_name: []const u8 = "",
    /// The icon as pixels, at one or more sizes; hosts pick the nearest.
    icons: []const Pixmap = &.{},
    /// The tooltip's title and body; both empty for none.
    tooltip: []const u8 = "",
    tooltip_body: []const u8 = "",
    /// The menu hosts show on a right click; empty for none.
    menu: []const Entry = &.{},
};

/// A position on the screen, in the host's pixels; 0, 0 when the host
/// doesn't say.
pub const Point = struct { x: i32, y: i32 };

/// A scroll over the icon.
pub const Scroll = struct {
    /// Steps, positive down or right; hosts send 120 a notch.
    delta: i32,
    orientation: enum { vertical, horizontal },
};

/// A menu entry chosen: where it is among the app's items, and the
/// action it fires (`action`).
pub const Chosen = struct {
    item: u16,
    /// The entry in `item`'s submenu; null for `item` itself.
    sub: ?u16 = null,
    action_buf: [max_action]u8 = undefined,
    action_len: u8 = 0,

    /// The action's name; empty for none.
    pub fn action(c: *const Chosen) []const u8 {
        return c.action_buf[0..c.action_len];
    }
};

/// What the user did with the tray icon (`Frame.tray_events`).
pub const Event = union(enum) {
    /// Clicked (the primary button), where.
    activate: Point,
    /// Middle-clicked, where.
    secondary_activate: Point,
    scroll: Scroll,
    /// A menu entry chosen; its action fires too (`action.dispatch`).
    chosen: Chosen,
};

/// A copy of `item` in `arena`, made safe to send: strings that aren't
/// D-Bus strings emptied, labels' `_` doubled (dbusmenu's mnemonic
/// mark), pixmaps whose size doesn't add up or past `max_icon_side`
/// dropped, entries past `max_entries` cut, a parent that isn't an
/// earlier top-level entry the menu itself (one level of submenus, as
/// `menu.Item`s have).
pub fn copy(arena: std.mem.Allocator, item: Item) error{OutOfMemory}!Item {
    var icons: std.ArrayList(Pixmap) = .empty;
    for (item.icons) |p| {
        if (p.width == 0 or p.height == 0 or p.width > max_icon_side or p.height > max_icon_side) continue;
        if (p.argb.len != @as(usize, p.width) * p.height * 4) continue;
        try icons.append(arena, .{ .width = p.width, .height = p.height, .argb = try arena.dupe(u8, p.argb) });
    }
    const n = @min(item.menu.len, max_entries);
    const menu = try arena.alloc(Entry, n);
    for (menu, item.menu[0..n], 0..) |*to, from, i| {
        to.* = from;
        // Ids are indices + 1: an earlier entry's is at most `i`.
        if (from.parent > i or (from.parent > 0 and menu[from.parent - 1].parent != 0)) to.parent = 0;
        to.label = try mnemonicSafe(arena, from.label);
        to.action = try arena.dupe(u8, from.action);
    }
    return .{
        .id = try safe(arena, item.id),
        .title = try safe(arena, item.title),
        .status = item.status,
        .category = item.category,
        .icon_name = try safe(arena, item.icon_name),
        .icons = icons.items,
        .tooltip = try safe(arena, item.tooltip),
        .tooltip_body = try safe(arena, item.tooltip_body),
        .menu = menu,
    };
}

/// `s` copied, or empty when it isn't a D-Bus string.
fn safe(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    return if (wire.validString(s)) arena.dupe(u8, s) else "";
}

/// `s` copied with each `_` doubled, so it shows as itself; empty when
/// it isn't a D-Bus string.
fn mnemonicSafe(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    if (!wire.validString(s)) return "";
    const out = try arena.alloc(u8, s.len + std.mem.count(u8, s, "_"));
    var k: usize = 0;
    for (s) |c| {
        out[k] = c;
        k += 1;
        if (c == '_') {
            out[k] = '_';
            k += 1;
        }
    }
    return out;
}

/// Hashes of the parts of an item a host is told about separately: a
/// change in one sends its signal (`NewTitle`, `NewIcon`, `NewToolTip`,
/// `NewStatus`, `LayoutUpdated`).
pub const Parts = struct {
    title: u64 = 0,
    icon: u64 = 0,
    tooltip: u64 = 0,
    status: u64 = 0,
    menu: u64 = 0,
    /// The id and category, read once: a change registers the item
    /// again.
    once: u64 = 0,

    /// The hashes of `item`'s parts.
    pub fn of(item: Item) Parts {
        return .{
            .title = deepHash(item.title),
            .icon = deepHash(.{ item.icon_name, item.icons }),
            .tooltip = deepHash(.{ item.tooltip, item.tooltip_body }),
            .status = deepHash(item.status),
            .menu = deepHash(item.menu),
            .once = deepHash(.{ item.id, item.category }),
        };
    }
};

fn deepHash(v: anytype) u64 {
    var h: std.hash.Wyhash = .init(0);
    std.hash.autoHashStrat(&h, v, .Deep);
    return h.final();
}

/// How to answer a call (`answer`).
pub const Answer = union(enum) {
    /// Reply with the body written, of this signature.
    reply: []const u8,
    /// Reply with this error.
    refuse: struct { name: []const u8, text: []const u8 },
    /// Not one of ours: the connection's default answer (Peer,
    /// UnknownMethod).
    other,
};

/// The answer to a method call `m` on the item's or the menu's path:
/// properties, layouts, introspection; clicks, scrolls and menu choices
/// appended to `events` (at most `max_events`). `item` is the copy the
/// host was told of (`copy`), `revision` its menu's. The reply's body
/// goes in `out`; a refused call adds no events.
pub fn answer(gpa: std.mem.Allocator, item: *const Item, revision: u32, m: wire.Message, out: *std.ArrayList(u8), events: *std.ArrayList(Event)) error{OutOfMemory}!Answer {
    const f = m.header.fields;
    const path = f.path orelse return .other;
    const on_item = std.mem.eql(u8, path, item_path);
    if (!on_item and !std.mem.eql(u8, path, menu_path)) return .other;
    const iface = f.interface orelse "";
    const member = f.member orelse return .other;
    var c: Call = .{ .gpa = gpa, .item = item, .revision = revision, .r = m.reader(), .w = .init(gpa, out), .events = events };
    const result: CallError!Answer = blk: {
        if (std.mem.eql(u8, member, "Introspect") and (iface.len == 0 or std.mem.eql(u8, iface, introspectable_interface))) {
            if (f.signature.len != 0) break :blk error.Malformed;
            c.w.string(if (on_item) item_xml else menu_xml) catch |e| break :blk e;
            break :blk .{ .reply = "s" };
        }
        if (std.mem.eql(u8, iface, properties_interface)) break :blk c.properties(on_item, member, f.signature);
        const own = if (on_item) item_interface else menu_interface;
        if (iface.len != 0 and !std.mem.eql(u8, iface, own)) return .other;
        const methods: []const Method = if (on_item) &item_methods else &menu_methods;
        for (methods) |method| if (std.mem.eql(u8, member, method.name)) {
            if (!std.mem.eql(u8, f.signature, method.signature)) break :blk error.Malformed;
            break :blk method.run(&c);
        };
        return .other;
    };
    return result catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Malformed, error.Invalid => refused("arguments of the wrong types, past the limits, or cut short"),
        error.UnknownId => refused("no menu entry with that id"),
        error.UnknownProperty => refused("no such property"),
    };
}

fn refused(text: []const u8) Answer {
    return .{ .refuse = .{ .name = "org.freedesktop.DBus.Error.InvalidArgs", .text = text } };
}

const CallError = error{ OutOfMemory, Malformed, Invalid, UnknownId, UnknownProperty };

const Method = struct {
    name: []const u8,
    signature: []const u8,
    run: *const fn (c: *Call) CallError!Answer,
};

const item_methods = [_]Method{
    .{ .name = "Activate", .signature = "ii", .run = Call.activate },
    .{ .name = "SecondaryActivate", .signature = "ii", .run = Call.secondaryActivate },
    .{ .name = "Scroll", .signature = "is", .run = Call.scroll },
    // Hosts show the `Menu` themselves; one that asks us is answered.
    .{ .name = "ContextMenu", .signature = "ii", .run = Call.ignore },
    // ponytail: KDE's token for raising a window on the click that
    // follows is dropped; pass it to `Window.activate` once tray apps
    // show their window from a click.
    .{ .name = "ProvideXdgActivationToken", .signature = "s", .run = Call.ignore },
};

const menu_methods = [_]Method{
    .{ .name = "GetLayout", .signature = "iias", .run = Call.getLayout },
    .{ .name = "GetGroupProperties", .signature = "aias", .run = Call.getGroupProperties },
    .{ .name = "GetProperty", .signature = "is", .run = Call.getProperty },
    .{ .name = "Event", .signature = "isvu", .run = Call.event },
    .{ .name = "EventGroup", .signature = "a(isvu)", .run = Call.eventGroup },
    .{ .name = "AboutToShow", .signature = "i", .run = Call.aboutToShow },
    .{ .name = "AboutToShowGroup", .signature = "ai", .run = Call.aboutToShowGroup },
};

/// One call being answered: its arguments (`r`), the reply (`w`).
const Call = struct {
    gpa: std.mem.Allocator,
    item: *const Item,
    revision: u32,
    r: wire.Reader,
    w: wire.Writer,
    events: *std.ArrayList(Event),

    fn activate(c: *Call) CallError!Answer {
        const p = try c.point();
        try c.hear(.{ .activate = p });
        return .{ .reply = "" };
    }

    fn secondaryActivate(c: *Call) CallError!Answer {
        const p = try c.point();
        try c.hear(.{ .secondary_activate = p });
        return .{ .reply = "" };
    }

    fn point(c: *Call) CallError!Point {
        const x = try c.r.int32();
        return .{ .x = x, .y = try c.r.int32() };
    }

    fn scroll(c: *Call) CallError!Answer {
        const delta = try c.r.int32();
        const o = try c.r.string();
        const orientation: @FieldType(Scroll, "orientation") = if (std.ascii.eqlIgnoreCase(o, "vertical"))
            .vertical
        else if (std.ascii.eqlIgnoreCase(o, "horizontal"))
            .horizontal
        else
            return error.Malformed;
        try c.hear(.{ .scroll = .{ .delta = delta, .orientation = orientation } });
        return .{ .reply = "" };
    }

    fn ignore(c: *Call) CallError!Answer {
        while (c.r.peek() != null) try c.r.skip();
        return .{ .reply = "" };
    }

    fn getLayout(c: *Call) CallError!Answer {
        const parent = try c.known(try c.r.int32());
        const depth = try c.r.int32();
        try c.skipNames();
        try c.w.uint32(c.revision);
        try c.node(parent, depth);
        return .{ .reply = "u(ia{sv}av)" };
    }

    fn getGroupProperties(c: *Call) CallError!Answer {
        var buf: [max_ids]i32 = undefined;
        const ids = try c.idList(&buf);
        try c.skipNames();
        const all = try c.w.beginArray('(');
        if (ids.len == 0) {
            for (0..c.item.menu.len + 1) |id| try c.idProps(@intCast(id));
        } else for (ids) |raw| if (c.known(raw)) |id| try c.idProps(id) else |_| {};
        try c.w.endArray(all);
        return .{ .reply = "a(ia{sv})" };
    }

    fn idProps(c: *Call, id: u16) CallError!void {
        try c.w.structure();
        try c.w.int32(id);
        try c.props(id);
    }

    fn getProperty(c: *Call) CallError!Answer {
        const id = try c.known(try c.r.int32());
        const name = try c.r.string();
        var buf: [max_props]Prop = undefined;
        for (entryProps(c.item, id, &buf)) |p| if (std.mem.eql(u8, p.key, name)) {
            try p.write(&c.w);
            return .{ .reply = "v" };
        };
        return error.UnknownProperty;
    }

    fn event(c: *Call) CallError!Answer {
        const id = try c.known(try c.r.int32());
        const kind = try c.r.string();
        _ = try c.r.variant();
        _ = try c.r.uint32();
        if (std.mem.eql(u8, kind, "clicked")) try c.choose(id);
        return .{ .reply = "" };
    }

    fn eventGroup(c: *Call) CallError!Answer {
        // Read whole first: a malformed group is heard as nothing.
        var clicked: [max_ids]i32 = undefined;
        var n: usize = 0;
        var group = try c.r.array();
        while (group.peek() != null) {
            if (n == max_ids) return error.Malformed;
            var e = try group.structure();
            const raw = try e.int32();
            const kind = try e.string();
            _ = try e.variant();
            _ = try e.uint32();
            const valid = if (c.known(raw)) |_| true else |_| false;
            if (valid and !std.mem.eql(u8, kind, "clicked")) continue;
            clicked[n] = raw;
            n += 1;
        }
        const bad = try c.w.beginArray('i');
        for (clicked[0..n]) |raw| if (c.known(raw)) |id| try c.choose(id) else |_| try c.w.int32(raw);
        try c.w.endArray(bad);
        return .{ .reply = "ai" };
    }

    fn aboutToShow(c: *Call) CallError!Answer {
        _ = try c.known(try c.r.int32());
        try c.w.boolean(false); // the menu is always up to date
        return .{ .reply = "b" };
    }

    fn aboutToShowGroup(c: *Call) CallError!Answer {
        var buf: [max_ids]i32 = undefined;
        const ids = try c.idList(&buf);
        const updates = try c.w.beginArray('i');
        try c.w.endArray(updates);
        const bad = try c.w.beginArray('i');
        for (ids) |raw| if (c.known(raw)) |_| {} else |_| try c.w.int32(raw);
        try c.w.endArray(bad);
        return .{ .reply = "aiai" };
    }

    /// The properties interface: Get and GetAll; Set refused (they're
    /// read-only).
    fn properties(c: *Call, on_item: bool, member: []const u8, signature: []const u8) CallError!Answer {
        const own = if (on_item) item_interface else menu_interface;
        if (std.mem.eql(u8, member, "Get")) {
            if (!std.mem.eql(u8, signature, "ss")) return error.Malformed;
            const iface = try c.r.string();
            const name = try c.r.string();
            if (!std.mem.eql(u8, iface, own)) return error.UnknownProperty;
            if (!try c.property(on_item, name)) return error.UnknownProperty;
            return .{ .reply = "v" };
        }
        if (std.mem.eql(u8, member, "GetAll")) {
            if (!std.mem.eql(u8, signature, "s")) return error.Malformed;
            if (!std.mem.eql(u8, try c.r.string(), own)) return error.UnknownProperty;
            const all = try c.w.beginArray('{');
            const names: []const []const u8 = if (on_item) &item_props else &menu_props;
            for (names) |name| {
                try c.w.structure();
                try c.w.string(name);
                _ = try c.property(on_item, name);
            }
            try c.w.endArray(all);
            return .{ .reply = "a{sv}" };
        }
        if (std.mem.eql(u8, member, "Set")) return .{ .refuse = .{ .name = "org.freedesktop.DBus.Error.PropertyReadOnly", .text = "the tray's properties are read-only" } };
        return .other;
    }

    /// Writes property `name` as a variant; false when there's none.
    fn property(c: *Call, on_item: bool, name: []const u8) CallError!bool {
        const w = &c.w;
        const it = c.item;
        const eql = std.mem.eql;
        if (!on_item) {
            if (eql(u8, name, "Version")) {
                try w.variant("u");
                try w.uint32(3);
            } else if (eql(u8, name, "TextDirection")) {
                try w.variant("s");
                try w.string("ltr");
            } else if (eql(u8, name, "Status")) {
                try w.variant("s");
                try w.string("normal");
            } else if (eql(u8, name, "IconThemePath")) {
                try w.variant("as");
                try w.endArray(try w.beginArray('s'));
            } else return false;
            return true;
        }
        const strings = [_]struct { []const u8, []const u8 }{
            .{ "Category", it.category.name() },
            .{ "Id", it.id },
            .{ "Title", it.title },
            .{ "Status", it.status.name() },
            .{ "IconName", it.icon_name },
            .{ "IconThemePath", "" },
            .{ "OverlayIconName", "" },
            .{ "AttentionIconName", "" },
            .{ "AttentionMovieName", "" },
        };
        for (strings) |s| if (eql(u8, name, s[0])) {
            try w.variant("s");
            try w.string(s[1]);
            return true;
        };
        if (eql(u8, name, "IconPixmap")) {
            try w.variant("a(iiay)");
            try writePixmaps(w, it.icons);
        } else if (eql(u8, name, "OverlayIconPixmap") or eql(u8, name, "AttentionIconPixmap")) {
            try w.variant("a(iiay)");
            try writePixmaps(w, &.{});
        } else if (eql(u8, name, "WindowId")) {
            try w.variant("i");
            try w.int32(0);
        } else if (eql(u8, name, "ItemIsMenu")) {
            try w.variant("b");
            try w.boolean(false);
        } else if (eql(u8, name, "Menu")) {
            try w.variant("o");
            try w.objectPath(menu_path);
        } else if (eql(u8, name, "ToolTip")) {
            try w.variant("(sa(iiay)ss)");
            try w.structure();
            try w.string(it.icon_name);
            try writePixmaps(w, &.{});
            try w.string(it.tooltip);
            try w.string(it.tooltip_body);
        } else return false;
        return true;
    }

    /// The menu entry with id `raw`: 0 (the menu) or an entry's.
    fn known(c: *const Call, raw: i32) error{UnknownId}!u16 {
        if (raw < 0 or raw > c.item.menu.len) return error.UnknownId;
        return @intCast(raw);
    }

    /// Reads an `ai` of at most `max_ids` into `buf`.
    fn idList(c: *Call, buf: *[max_ids]i32) CallError![]const i32 {
        var a = try c.r.array();
        var n: usize = 0;
        while (a.peek() != null) : (n += 1) {
            if (n == max_ids) return error.Malformed;
            buf[n] = try a.int32();
        }
        return buf[0..n];
    }

    /// Reads the property names a call asks for (`as`, at most
    /// `max_ids`); every property is sent whatever they say.
    fn skipNames(c: *Call) CallError!void {
        var a = try c.r.array();
        var n: usize = 0;
        while (a.peek() != null) : (n += 1) {
            if (n == max_ids) return error.Malformed;
            _ = try a.string();
        }
    }

    /// Writes entry `id` (`(ia{sv}av)`) and its children `depth` levels
    /// down (-1 all). Two levels at most: `copy` keeps it so.
    fn node(c: *Call, id: u16, depth: i32) CallError!void {
        try c.w.structure();
        try c.w.int32(id);
        try c.props(id);
        const kids = try c.w.beginArray('v');
        if (depth != 0) for (c.item.menu, 1..) |e, k| if (e.parent == id) {
            try c.w.variant("(ia{sv}av)");
            try c.node(@intCast(k), if (depth > 0) depth - 1 else -1);
        };
        try c.w.endArray(kids);
    }

    fn props(c: *Call, id: u16) CallError!void {
        var buf: [max_props]Prop = undefined;
        const all = try c.w.beginArray('{');
        for (entryProps(c.item, id, &buf)) |p| {
            try c.w.structure();
            try c.w.string(p.key);
            try p.write(&c.w);
        }
        try c.w.endArray(all);
    }

    /// Entry `id` clicked: heard when it can be chosen.
    fn choose(c: *Call, id: u16) CallError!void {
        if (id == 0) return;
        const e = c.item.menu[id - 1];
        if (e.separator or !e.enabled or hasChildren(c.item, id)) return;
        var chosen: Chosen = .{ .item = e.item, .sub = e.sub };
        if (e.action.len <= max_action) {
            @memcpy(chosen.action_buf[0..e.action.len], e.action);
            chosen.action_len = @intCast(e.action.len);
        } else log.info("tray: the action of \"{s}\" is too long to fire", .{e.label});
        try c.hear(.{ .chosen = chosen });
    }

    fn hear(c: *Call, e: Event) error{OutOfMemory}!void {
        if (c.events.items.len >= max_events) {
            log.info("tray: {d} events wait for a frame: one dropped", .{c.events.items.len});
            return;
        }
        try c.events.append(c.gpa, e);
    }
};

/// A dbusmenu property of an entry.
const Prop = struct {
    key: []const u8,
    value: union(enum) { s: []const u8, b: bool, i: i32 },

    fn write(p: Prop, w: *wire.Writer) wire.Writer.Error!void {
        switch (p.value) {
            .s => |s| {
                try w.variant("s");
                try w.string(s);
            },
            .b => |b| {
                try w.variant("b");
                try w.boolean(b);
            },
            .i => |i| {
                try w.variant("i");
                try w.int32(i);
            },
        }
    }
};
const max_props = 5;

/// Entry `id`'s properties, the defaults left out (enabled, visible, a
/// standard entry), in `buf`.
fn entryProps(item: *const Item, id: u16, buf: *[max_props]Prop) []const Prop {
    if (id == 0) {
        buf[0] = .{ .key = "children-display", .value = .{ .s = "submenu" } };
        return buf[0..1];
    }
    const e = item.menu[id - 1];
    if (e.separator) {
        buf[0] = .{ .key = "type", .value = .{ .s = "separator" } };
        return buf[0..1];
    }
    var n: usize = 0;
    buf[n] = .{ .key = "label", .value = .{ .s = e.label } };
    n += 1;
    if (!e.enabled) {
        buf[n] = .{ .key = "enabled", .value = .{ .b = false } };
        n += 1;
    }
    if (e.checked) |on| {
        buf[n] = .{ .key = "toggle-type", .value = .{ .s = "checkmark" } };
        buf[n + 1] = .{ .key = "toggle-state", .value = .{ .i = @intFromBool(on) } };
        n += 2;
    }
    if (hasChildren(item, id)) {
        buf[n] = .{ .key = "children-display", .value = .{ .s = "submenu" } };
        n += 1;
    }
    return buf[0..n];
}

fn hasChildren(item: *const Item, id: u16) bool {
    for (item.menu) |e| if (e.parent == id) return true;
    return false;
}

/// Writes `a(iiay)`.
fn writePixmaps(w: *wire.Writer, pixmaps: []const Pixmap) wire.Writer.Error!void {
    const all = try w.beginArray('(');
    for (pixmaps) |p| {
        try w.structure();
        try w.int32(p.width);
        try w.int32(p.height);
        const bytes = try w.beginArray('y');
        try w.out.appendSlice(w.gpa, p.argb);
        try w.endArray(bytes);
    }
    try w.endArray(all);
}

const item_props = [_][]const u8{
    "Category",          "Id",                  "Title",              "Status",     "WindowId",        "IconThemePath",
    "Menu",              "ItemIsMenu",          "IconName",           "IconPixmap", "OverlayIconName", "OverlayIconPixmap",
    "AttentionIconName", "AttentionIconPixmap", "AttentionMovieName", "ToolTip",
};
const menu_props = [_][]const u8{ "Version", "TextDirection", "Status", "IconThemePath" };

const item_xml =
    \\<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
    \\ "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
    \\<node>
    \\  <interface name="org.kde.StatusNotifierItem">
    \\    <property name="Category" type="s" access="read"/>
    \\    <property name="Id" type="s" access="read"/>
    \\    <property name="Title" type="s" access="read"/>
    \\    <property name="Status" type="s" access="read"/>
    \\    <property name="WindowId" type="i" access="read"/>
    \\    <property name="IconThemePath" type="s" access="read"/>
    \\    <property name="Menu" type="o" access="read"/>
    \\    <property name="ItemIsMenu" type="b" access="read"/>
    \\    <property name="IconName" type="s" access="read"/>
    \\    <property name="IconPixmap" type="a(iiay)" access="read"/>
    \\    <property name="OverlayIconName" type="s" access="read"/>
    \\    <property name="OverlayIconPixmap" type="a(iiay)" access="read"/>
    \\    <property name="AttentionIconName" type="s" access="read"/>
    \\    <property name="AttentionIconPixmap" type="a(iiay)" access="read"/>
    \\    <property name="AttentionMovieName" type="s" access="read"/>
    \\    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
    \\    <method name="ContextMenu"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    \\    <method name="Activate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    \\    <method name="SecondaryActivate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    \\    <method name="Scroll"><arg name="delta" type="i" direction="in"/><arg name="orientation" type="s" direction="in"/></method>
    \\    <method name="ProvideXdgActivationToken"><arg name="token" type="s" direction="in"/></method>
    \\    <signal name="NewTitle"/>
    \\    <signal name="NewIcon"/>
    \\    <signal name="NewAttentionIcon"/>
    \\    <signal name="NewOverlayIcon"/>
    \\    <signal name="NewToolTip"/>
    \\    <signal name="NewStatus"><arg name="status" type="s"/></signal>
    \\  </interface>
    \\  <interface name="org.freedesktop.DBus.Properties"/>
    \\  <interface name="org.freedesktop.DBus.Introspectable"/>
    \\  <interface name="org.freedesktop.DBus.Peer"/>
    \\</node>
    \\
;

const menu_xml =
    \\<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
    \\ "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
    \\<node>
    \\  <interface name="com.canonical.dbusmenu">
    \\    <property name="Version" type="u" access="read"/>
    \\    <property name="TextDirection" type="s" access="read"/>
    \\    <property name="Status" type="s" access="read"/>
    \\    <property name="IconThemePath" type="as" access="read"/>
    \\    <method name="GetLayout"><arg type="i" name="parentId" direction="in"/><arg type="i" name="recursionDepth" direction="in"/><arg type="as" name="propertyNames" direction="in"/><arg type="u" name="revision" direction="out"/><arg type="(ia{sv}av)" name="layout" direction="out"/></method>
    \\    <method name="GetGroupProperties"><arg type="ai" name="ids" direction="in"/><arg type="as" name="propertyNames" direction="in"/><arg type="a(ia{sv})" name="properties" direction="out"/></method>
    \\    <method name="GetProperty"><arg type="i" name="id" direction="in"/><arg type="s" name="name" direction="in"/><arg type="v" name="value" direction="out"/></method>
    \\    <method name="Event"><arg type="i" name="id" direction="in"/><arg type="s" name="eventId" direction="in"/><arg type="v" name="data" direction="in"/><arg type="u" name="timestamp" direction="in"/></method>
    \\    <method name="EventGroup"><arg type="a(isvu)" name="events" direction="in"/><arg type="ai" name="idErrors" direction="out"/></method>
    \\    <method name="AboutToShow"><arg type="i" name="id" direction="in"/><arg type="b" name="needUpdate" direction="out"/></method>
    \\    <method name="AboutToShowGroup"><arg type="ai" name="ids" direction="in"/><arg type="ai" name="updatesNeeded" direction="out"/><arg type="ai" name="idErrors" direction="out"/></method>
    \\    <signal name="ItemsPropertiesUpdated"><arg type="a(ia{sv})" name="updatedProps"/><arg type="a(ias)" name="removedProps"/></signal>
    \\    <signal name="LayoutUpdated"><arg type="u" name="revision"/><arg type="i" name="parent"/></signal>
    \\    <signal name="ItemActivationRequested"><arg type="i" name="id"/><arg type="u" name="timestamp"/></signal>
    \\  </interface>
    \\  <interface name="org.freedesktop.DBus.Properties"/>
    \\  <interface name="org.freedesktop.DBus.Introspectable"/>
    \\  <interface name="org.freedesktop.DBus.Peer"/>
    \\</node>
    \\
;

const testing = std.testing;

/// A test item: a menu of Open, a separator, a checked Mute, a disabled
/// Sync, and Recent with two entries.
const test_menu = [_]Entry{
    .{ .label = "Open_File", .action = "app.open", .item = 0 },
    .{ .separator = true, .item = 1 },
    .{ .label = "Mute", .checked = true, .action = "app.mute", .item = 2 },
    .{ .label = "Sync", .enabled = false, .action = "app.sync", .item = 3 },
    .{ .label = "Recent", .item = 4 },
    .{ .parent = 5, .label = "a.txt", .action = "app.recent-a", .item = 4, .sub = 0 },
    .{ .parent = 5, .label = "b.txt", .item = 4, .sub = 1 },
};
const test_pixels: [2 * 1 * 4]u8 = .{ 0xff, 0x10, 0x20, 0x30, 0x80, 0x40, 0x50, 0x60 };
const test_item: Item = .{
    .id = "zui-test",
    .title = "Test",
    .icon_name = "mail-unread",
    .icons = &.{.{ .width = 2, .height = 1, .argb = &test_pixels }},
    .tooltip = "3 new",
    .tooltip_body = "from Ann",
    .menu = &test_menu,
};

/// Answers a call of `member` on `path` (`interface`) with `body`
/// (`signature`) about `test_item`'s copy, writing the reply into `out`
/// and events into `events`.
fn ask(out: *std.ArrayList(u8), events: *std.ArrayList(Event), path: []const u8, interface: ?[]const u8, member: []const u8, signature: []const u8, body: []const u8) !Answer {
    out.clearRetainingCapacity();
    const m: wire.Message = .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .path = path, .interface = interface, .member = member, .signature = signature } }, .body = body };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const kept = try copy(arena.allocator(), test_item); // as the bus side keeps it
    return answer(testing.allocator, &kept, 7, m, out, events);
}

/// Writes `values` (ints, strings) as a body.
fn bodyOf(list: *std.ArrayList(u8), values: anytype) ![]const u8 {
    list.clearRetainingCapacity();
    var w: wire.Writer = .init(testing.allocator, list);
    inline for (values) |v| switch (@TypeOf(v)) {
        i32, comptime_int => try w.int32(v),
        u32 => try w.uint32(v),
        else => try w.string(v),
    };
    return list.items;
}

fn expectReply(a: Answer, signature: []const u8) !void {
    switch (a) {
        .reply => |s| try testing.expectEqualStrings(signature, s),
        else => {
            std.debug.print("got {any}\n", .{a});
            return error.TestExpectedReply;
        },
    }
}

fn expectRefused(a: Answer) !void {
    if (a != .refuse) {
        std.debug.print("got {any}\n", .{a});
        return error.TestExpectedRefusal;
    }
}

/// Reads one `(ia{sv}av)` node: its id, its properties as text
/// ("label=Mute enabled=false"), and its children.
fn readNode(r: *wire.Reader, props: *std.ArrayList(u8), children: *std.ArrayList(i32)) !i32 {
    var node = try r.structure();
    const id = try node.int32();
    var ps = try node.array();
    while (ps.peek() != null) {
        var e = try ps.structure();
        const key = try e.string();
        var v = try e.variant();
        if (props.items.len > 0) try props.append(testing.allocator, ' ');
        try props.appendSlice(testing.allocator, key);
        try props.append(testing.allocator, '=');
        switch (v.peek().?) {
            's' => try props.appendSlice(testing.allocator, try v.string()),
            'b' => try props.appendSlice(testing.allocator, if (try v.boolean()) "true" else "false"),
            'i' => try props.print(testing.allocator, "{d}", .{try v.int32()}),
            else => return error.TestUnexpectedType,
        }
    }
    var kids = try node.array();
    while (kids.peek() != null) {
        var v = try kids.variant();
        var k = try v.structure();
        try children.append(testing.allocator, try k.int32());
    }
    return id;
}

test "GetLayout: the whole menu from the root, labels with _ doubled, separators, checks, disabled, a submenu" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.int32(0);
    try w.int32(-1);
    const names = try w.beginArray('s');
    try w.endArray(names);
    try expectReply(try ask(&out, &events, menu_path, menu_interface, "GetLayout", "iias", body.items), "u(ia{sv}av)");
    var r: wire.Reader = .init(out.items, "u(ia{sv}av)", .little);
    try testing.expectEqual(7, try r.uint32());
    var props: std.ArrayList(u8) = .empty;
    defer props.deinit(testing.allocator);
    var kids: std.ArrayList(i32) = .empty;
    defer kids.deinit(testing.allocator);
    try testing.expectEqual(0, try readNode(&r, &props, &kids));
    try testing.expectEqualStrings("children-display=submenu", props.items);
    try testing.expectEqualSlices(i32, &.{ 1, 2, 3, 4, 5 }, kids.items);

    // Each top entry, read from the layout again (it holds them whole).
    var again: wire.Reader = .init(out.items, "u(ia{sv}av)", .little);
    _ = try again.uint32();
    var root = try again.structure();
    _ = try root.int32();
    _ = try root.array();
    var top = try root.array();
    const want = [_][]const u8{
        "label=Open__File",
        "type=separator",
        "label=Mute toggle-type=checkmark toggle-state=1",
        "label=Sync enabled=false",
        "label=Recent children-display=submenu",
    };
    for (want, 1..) |text, id| {
        props.clearRetainingCapacity();
        kids.clearRetainingCapacity();
        var v = try top.variant();
        try testing.expectEqual(@as(i32, @intCast(id)), try readNode(&v, &props, &kids));
        try testing.expectEqualStrings(text, props.items);
        if (id == 5) try testing.expectEqualSlices(i32, &.{ 6, 7 }, kids.items) else try testing.expectEqual(0, kids.items.len);
    }
}

test "GetLayout: depth 0 is the node alone; a submenu by its id; an unknown id is refused" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var props: std.ArrayList(u8) = .empty;
    defer props.deinit(testing.allocator);
    var kids: std.ArrayList(i32) = .empty;
    defer kids.deinit(testing.allocator);
    for ([_][3]i32{ .{ 0, 0, 0 }, .{ 5, -1, 2 }, .{ 5, 1, 2 } }) |c| {
        body.clearRetainingCapacity();
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.int32(c[0]);
        try w.int32(c[1]);
        const names = try w.beginArray('s');
        try w.string("label");
        try w.endArray(names);
        try expectReply(try ask(&out, &events, menu_path, menu_interface, "GetLayout", "iias", body.items), "u(ia{sv}av)");
        var r: wire.Reader = .init(out.items, "u(ia{sv}av)", .little);
        _ = try r.uint32();
        props.clearRetainingCapacity();
        kids.clearRetainingCapacity();
        try testing.expectEqual(c[0], try readNode(&r, &props, &kids));
        try testing.expectEqual(@as(usize, @intCast(c[2])), kids.items.len);
    }
    for ([_]i32{ 8, -1, 1000 }) |id| {
        body.clearRetainingCapacity();
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.int32(id);
        try w.int32(-1);
        const names = try w.beginArray('s');
        try w.endArray(names);
        try expectRefused(try ask(&out, &events, menu_path, menu_interface, "GetLayout", "iias", body.items));
    }
}

test "GetGroupProperties and GetProperty: known ids only, all of them for an empty list" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    var ids = try w.beginArray('i');
    for ([_]i32{ 3, 99, 4 }) |id| try w.int32(id);
    try w.endArray(ids);
    var names = try w.beginArray('s');
    try w.endArray(names);
    try expectReply(try ask(&out, &events, menu_path, menu_interface, "GetGroupProperties", "aias", body.items), "a(ia{sv})");
    var r: wire.Reader = .init(out.items, "a(ia{sv})", .little);
    var all = try r.array();
    var got: std.ArrayList(i32) = .empty;
    defer got.deinit(testing.allocator);
    while (all.peek() != null) {
        var e = try all.structure();
        try got.append(testing.allocator, try e.int32());
        try e.skip();
    }
    try testing.expectEqualSlices(i32, &.{ 3, 4 }, got.items);

    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    ids = try w.beginArray('i');
    try w.endArray(ids);
    names = try w.beginArray('s');
    try w.endArray(names);
    try expectReply(try ask(&out, &events, menu_path, menu_interface, "GetGroupProperties", "aias", body.items), "a(ia{sv})");
    r = .init(out.items, "a(ia{sv})", .little);
    all = try r.array();
    var n: usize = 0;
    while (all.peek() != null) : (n += 1) try all.skip();
    try testing.expectEqual(test_menu.len + 1, n);

    try expectReply(try ask(&out, &events, menu_path, menu_interface, "GetProperty", "is", try bodyOf(&body, .{ @as(i32, 3), "label" })), "v");
    r = .init(out.items, "v", .little);
    var v = try r.variant();
    try testing.expectEqualStrings("Mute", try v.string());
    try expectRefused(try ask(&out, &events, menu_path, menu_interface, "GetProperty", "is", try bodyOf(&body, .{ @as(i32, 3), "icon-data" })));
    try expectRefused(try ask(&out, &events, menu_path, menu_interface, "GetProperty", "is", try bodyOf(&body, .{ @as(i32, 42), "label" })));
}

test "a click on a menu entry is heard with its action; the menu, disabled, separators and submenus aren't; unknown ids are refused" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    const click = struct {
        fn of(list: *std.ArrayList(u8), id: i32, kind: []const u8) ![]const u8 {
            list.clearRetainingCapacity();
            var w: wire.Writer = .init(testing.allocator, list);
            try w.int32(id);
            try w.string(kind);
            try w.variant("i");
            try w.int32(0);
            try w.uint32(12345);
            return list.items;
        }
    };
    try expectReply(try ask(&out, &events, menu_path, menu_interface, "Event", "isvu", try click.of(&body, 1, "clicked")), "");
    try expectReply(try ask(&out, &events, menu_path, menu_interface, "Event", "isvu", try click.of(&body, 6, "clicked")), "");
    try expectReply(try ask(&out, &events, menu_path, menu_interface, "Event", "isvu", try click.of(&body, 7, "clicked")), "");
    try expectReply(try ask(&out, &events, menu_path, menu_interface, "Event", "isvu", try click.of(&body, 3, "hovered")), "");
    for ([_]i32{ 2, 4, 5 }) |id| try expectReply(try ask(&out, &events, menu_path, menu_interface, "Event", "isvu", try click.of(&body, id, "clicked")), "");
    try expectReply(try ask(&out, &events, menu_path, menu_interface, "Event", "isvu", try click.of(&body, 0, "clicked")), "");
    try expectRefused(try ask(&out, &events, menu_path, menu_interface, "Event", "isvu", try click.of(&body, 8, "clicked")));
    try testing.expectEqual(3, events.items.len);
    try testing.expectEqual(0, events.items[0].chosen.item);
    try testing.expectEqualStrings("app.open", events.items[0].chosen.action());
    try testing.expectEqual(4, events.items[1].chosen.item);
    try testing.expectEqual(0, events.items[1].chosen.sub.?);
    try testing.expectEqualStrings("app.recent-a", events.items[1].chosen.action());
    try testing.expectEqual(1, events.items[2].chosen.sub.?);
    try testing.expectEqualStrings("", events.items[2].chosen.action());
}

test "EventGroup, AboutToShow and AboutToShowGroup: unknown ids come back as errors" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    const group = try w.beginArray('(');
    for ([_]i32{ 3, 50 }) |id| {
        try w.structure();
        try w.int32(id);
        try w.string("clicked");
        try w.variant("s");
        try w.string("");
        try w.uint32(0);
    }
    try w.endArray(group);
    try expectReply(try ask(&out, &events, menu_path, menu_interface, "EventGroup", "a(isvu)", body.items), "ai");
    var r: wire.Reader = .init(out.items, "ai", .little);
    var bad = try r.array();
    try testing.expectEqual(50, try bad.int32());
    try testing.expectEqual(null, bad.peek());
    try testing.expectEqual(1, events.items.len);
    try testing.expectEqualStrings("app.mute", events.items[0].chosen.action());

    try expectReply(try ask(&out, &events, menu_path, menu_interface, "AboutToShow", "i", try bodyOf(&body, .{@as(i32, 5)})), "b");
    r = .init(out.items, "b", .little);
    try testing.expect(!try r.boolean());
    try expectRefused(try ask(&out, &events, menu_path, menu_interface, "AboutToShow", "i", try bodyOf(&body, .{@as(i32, 9)})));

    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    const ids = try w.beginArray('i');
    for ([_]i32{ 0, 9 }) |id| try w.int32(id);
    try w.endArray(ids);
    try expectReply(try ask(&out, &events, menu_path, menu_interface, "AboutToShowGroup", "ai", body.items), "aiai");
    r = .init(out.items, "aiai", .little);
    var updates = try r.array();
    try testing.expectEqual(null, updates.peek());
    var errors = try r.array();
    try testing.expectEqual(9, try errors.int32());
}

test "Activate, SecondaryActivate and Scroll are heard; ContextMenu is answered and left to the host's menu" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try expectReply(try ask(&out, &events, item_path, item_interface, "Activate", "ii", try bodyOf(&body, .{ @as(i32, 10), @as(i32, 20) })), "");
    try expectReply(try ask(&out, &events, item_path, item_interface, "SecondaryActivate", "ii", try bodyOf(&body, .{ @as(i32, 1), @as(i32, 2) })), "");
    try expectReply(try ask(&out, &events, item_path, item_interface, "Scroll", "is", try bodyOf(&body, .{ @as(i32, -120), "Vertical" })), "");
    try expectReply(try ask(&out, &events, item_path, item_interface, "Scroll", "is", try bodyOf(&body, .{ @as(i32, 120), "horizontal" })), "");
    try expectRefused(try ask(&out, &events, item_path, item_interface, "Scroll", "is", try bodyOf(&body, .{ @as(i32, 120), "sideways" })));
    try expectReply(try ask(&out, &events, item_path, item_interface, "ContextMenu", "ii", try bodyOf(&body, .{ @as(i32, 1), @as(i32, 2) })), "");
    try expectReply(try ask(&out, &events, item_path, null, "ProvideXdgActivationToken", "s", try bodyOf(&body, .{"tok"})), "");
    try testing.expectEqual(4, events.items.len);
    try testing.expectEqual(Point{ .x = 10, .y = 20 }, events.items[0].activate);
    try testing.expectEqual(Point{ .x = 1, .y = 2 }, events.items[1].secondary_activate);
    try testing.expectEqual(-120, events.items[2].scroll.delta);
    try testing.expectEqual(.vertical, events.items[2].scroll.orientation);
    try testing.expectEqual(.horizontal, events.items[3].scroll.orientation);
}

test "events past max_events are dropped, not kept" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for (0..max_events + 5) |_| try expectReply(try ask(&out, &events, item_path, item_interface, "Activate", "ii", try bodyOf(&body, .{ @as(i32, 0), @as(i32, 0) })), "");
    try testing.expectEqual(max_events, events.items.len);
}

test "properties: GetAll on the item, Get of one; the icon as pixmaps, the tooltip, the menu's path" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try expectReply(try ask(&out, &events, item_path, properties_interface, "GetAll", "s", try bodyOf(&body, .{item_interface})), "a{sv}");
    var r: wire.Reader = .init(out.items, "a{sv}", .little);
    var all = try r.array();
    var seen: usize = 0;
    while (all.peek() != null) {
        var e = try all.structure();
        const key = try e.string();
        var v = try e.variant();
        if (std.mem.eql(u8, key, "Id")) {
            try testing.expectEqualStrings("zui-test", try v.string());
            seen += 1;
        } else if (std.mem.eql(u8, key, "Status")) {
            try testing.expectEqualStrings("Active", try v.string());
            seen += 1;
        } else if (std.mem.eql(u8, key, "Category")) {
            try testing.expectEqualStrings("ApplicationStatus", try v.string());
            seen += 1;
        } else if (std.mem.eql(u8, key, "Menu")) {
            try testing.expectEqualStrings(menu_path, try v.objectPath());
            seen += 1;
        } else if (std.mem.eql(u8, key, "IconPixmap")) {
            var maps = try v.array();
            var map = try maps.structure();
            try testing.expectEqual(2, try map.int32());
            try testing.expectEqual(1, try map.int32());
            try testing.expectEqualSlices(u8, &test_pixels, try map.bytes());
            try testing.expectEqual(null, maps.peek());
            seen += 1;
        } else if (std.mem.eql(u8, key, "ToolTip")) {
            var tip = try v.structure();
            try testing.expectEqualStrings("mail-unread", try tip.string());
            try tip.skip();
            try testing.expectEqualStrings("3 new", try tip.string());
            try testing.expectEqualStrings("from Ann", try tip.string());
            seen += 1;
        } else try v.skip();
    }
    try testing.expectEqual(6, seen);

    try expectReply(try ask(&out, &events, item_path, properties_interface, "Get", "ss", try bodyOf(&body, .{ item_interface, "Title" })), "v");
    r = .init(out.items, "v", .little);
    var v = try r.variant();
    try testing.expectEqualStrings("Test", try v.string());
    try expectReply(try ask(&out, &events, menu_path, properties_interface, "Get", "ss", try bodyOf(&body, .{ menu_interface, "Version" })), "v");
    r = .init(out.items, "v", .little);
    v = try r.variant();
    try testing.expectEqual(3, try v.uint32());
    try expectRefused(try ask(&out, &events, item_path, properties_interface, "Get", "ss", try bodyOf(&body, .{ item_interface, "Nope" })));
    try expectRefused(try ask(&out, &events, item_path, properties_interface, "Get", "ss", try bodyOf(&body, .{ menu_interface, "Version" })));
    try expectRefused(try ask(&out, &events, item_path, properties_interface, "Set", "ssv", try bodyOf(&body, .{ item_interface, "Title" })));
}

test "introspection names each object's interface; other interfaces are the connection's to answer" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    try expectReply(try ask(&out, &events, item_path, introspectable_interface, "Introspect", "", ""), "s");
    var r: wire.Reader = .init(out.items, "s", .little);
    try testing.expect(std.mem.indexOf(u8, try r.string(), item_interface) != null);
    try expectReply(try ask(&out, &events, menu_path, null, "Introspect", "", ""), "s");
    r = .init(out.items, "s", .little);
    try testing.expect(std.mem.indexOf(u8, try r.string(), menu_interface) != null);
    try testing.expectEqual(.other, try ask(&out, &events, item_path, "org.freedesktop.DBus.Peer", "Ping", "", ""));
    try testing.expectEqual(.other, try ask(&out, &events, item_path, item_interface, "Quit", "", ""));
    try testing.expectEqual(.other, try ask(&out, &events, "/elsewhere", item_interface, "Activate", "ii", ""));
}

test "malformed calls are refused and heard as nothing: wrong signatures, short bodies, too many ids" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    // Signatures other than the method's.
    try expectRefused(try ask(&out, &events, item_path, item_interface, "Activate", "i", try bodyOf(&body, .{@as(i32, 1)})));
    try expectRefused(try ask(&out, &events, menu_path, menu_interface, "Event", "is", try bodyOf(&body, .{ @as(i32, 1), "clicked" })));
    try expectRefused(try ask(&out, &events, menu_path, menu_interface, "GetLayout", "ii", try bodyOf(&body, .{ @as(i32, 0), @as(i32, -1) })));
    // The right signature over a body cut short.
    const full = try bodyOf(&body, .{ @as(i32, 10), @as(i32, 20) });
    for (0..full.len) |n| try expectRefused(try ask(&out, &events, item_path, item_interface, "Activate", "ii", full[0..n]));
    // More ids than max_ids.
    body.clearRetainingCapacity();
    var w: wire.Writer = .init(testing.allocator, &body);
    const ids = try w.beginArray('i');
    for (0..max_ids + 1) |_| try w.int32(1);
    try w.endArray(ids);
    try expectRefused(try ask(&out, &events, menu_path, menu_interface, "AboutToShowGroup", "ai", body.items));
    try testing.expectEqual(0, events.items.len);
}

test "the copy kept: strings that aren't D-Bus strings emptied, bad pixmaps dropped, bad parents at the top, cut at max_entries" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var entries: [max_entries + 3]Entry = @splat(.{ .label = "x" });
    entries[1] = .{ .label = "bad\xff", .parent = 9 };
    entries[2] = .{ .label = "nested", .parent = 1 };
    const short: [3]u8 = @splat(0);
    const c = try copy(arena.allocator(), .{
        .id = "a\x00b",
        .title = "ok",
        .icons = &.{ .{ .width = 2, .height = 1, .argb = &short }, .{ .width = 2, .height = 1, .argb = &test_pixels }, .{ .width = max_icon_side + 1, .height = 0, .argb = "" } },
        .menu = &entries,
    });
    try testing.expectEqualStrings("", c.id);
    try testing.expectEqualStrings("ok", c.title);
    try testing.expectEqual(1, c.icons.len);
    try testing.expectEqualSlices(u8, &test_pixels, c.icons[0].argb);
    try testing.expectEqual(max_entries, c.menu.len);
    try testing.expectEqualStrings("", c.menu[1].label);
    try testing.expectEqual(0, c.menu[1].parent);
    try testing.expectEqual(1, c.menu[2].parent);
}

fn copyAll(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try copy(arena.allocator(), test_item);
}

test "copying runs out of memory cleanly at every allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, copyAll, .{});
}

test "parts: each change shows in its own hash, and nothing else's" {
    const base = Parts.of(test_item);
    var it = test_item;
    it.title = "Other";
    const t = Parts.of(it);
    try testing.expect(t.title != base.title);
    try testing.expectEqual(base.menu, t.menu);
    it = test_item;
    it.status = .needs_attention;
    try testing.expect(Parts.of(it).status != base.status);
    it = test_item;
    it.icon_name = "mail-read";
    try testing.expect(Parts.of(it).icon != base.icon);
    it = test_item;
    it.tooltip_body = "from Bo";
    try testing.expect(Parts.of(it).tooltip != base.tooltip);
    it = test_item;
    var menu2 = test_menu;
    menu2[2].checked = false;
    it.menu = &menu2;
    const m = Parts.of(it);
    try testing.expect(m.menu != base.menu);
    try testing.expectEqual(base.title, m.title);
    try testing.expectEqual(base.icon, m.icon);
    it = test_item;
    it.id = "other";
    try testing.expect(Parts.of(it).once != base.once);
    try testing.expectEqual(base, Parts.of(test_item));
}
