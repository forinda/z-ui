// SPDX-License-Identifier: MIT

//! What the app hears and does, for debug clients (#943): each `Note` the
//! frame loop makes (the input a frame takes, frames shown, focus moving,
//! windows opening and closing, actions fired, the builder's messages,
//! portal answers) as one JSON object's members, kept in the debug
//! server's events ring (`log.zig`'s `Ring`: the kind as the record's
//! scope, these members as its text) and streamed as `event`
//! notifications (`Server.zig`).
//!
//! Privacy: nothing here carries clipboard or drop data (a paste or a
//! drop is its kind alone, a drag its types), a portal answer its kind
//! and outcome only. Typed text and preedits are written, and so are keys
//! that type (no Ctrl, Alt or Super held; a letter, digit, space,
//! punctuation or a key with no name: `kindOf`), as kind `text`: the
//! server keeps them only while a client asked for `text`, and `Ui` notes
//! nothing routed to a password field. Strings are cut at `max_string`
//! bytes on a character and made valid UTF-8, so a note always fits a
//! ring record (`log.max_text`) as valid JSON.
//! Spec: JSON (RFC 8259); JSON-RPC 2.0 notifications.

const std = @import("std");
const Event = @import("../platform/event.zig").Event;
const keys = @import("../platform/key.zig");
const semantics = @import("../core/semantics.zig");
const Log = @import("log.zig");

/// What a client can ask `events` for, by `kinds`.
/// `stats.Reasons`' names by bit, `FrameTime.Phase`'s by number (#1142).
const reason_names = [_][]const u8{ "first", "input", "window", "state", "source", "redraw", "net", "portal" };
const phase_names = [_][]const u8{ "build", "layout", "render", "present" };

pub const Kind = enum { pointer, scroll, key, text, touch, pen, gesture, resize, close, drag, paste, frame, focus, window, action, message, portal, app };

/// Longest name an app's event has (#1028, `appEvent`).
pub const max_app_name = 64;
/// Most bytes of an app's event's JSON (#1028): with its name and window
/// it stays within a record (`Log.max_text`).
pub const max_app_data = 768;

/// Longest string a note writes (labels, titles, names, text typed):
/// escaped six bytes a byte at worst, a note stays within a record.
pub const max_string = 120;

/// The kind an input event is. A key that types (no Ctrl, Alt or Super
/// held, a key `types`) is `text`: its name says what was typed.
pub fn kindOf(e: Event) Kind {
    return switch (e) {
        .pointer_enter, .pointer_leave, .pointer_motion, .pointer_button => .pointer,
        .scroll => .scroll,
        .keyboard_enter, .keyboard_leave => .key,
        .key => |k| if (!k.mods.ctrl and !k.mods.alt and !k.mods.super and types(k.sym)) .text else .key,
        .text, .preedit => .text,
        .touch => .touch,
        .pen => .pen,
        .gesture => .gesture,
        .resize => .resize,
        .close => .close,
        .paste => .paste,
        .drag_enter, .drag_motion, .drag_leave, .drop, .drag_end => .drag,
    };
}

/// Whether `sym` types something: letters, digits, space, punctuation,
/// the keypad's, and a key with no name here (`unknown`: a dead key, a
/// letter of another script). Enter, Tab, Escape, editing and moving
/// keys, F-keys and modifiers type nothing.
fn types(sym: keys.Key) bool {
    return switch (sym) {
        .unknown, .space, .minus, .equal, .bracket_left, .bracket_right, .backslash, .semicolon, .apostrophe, .grave, .comma, .period, .slash => true,
        .kp_add, .kp_subtract, .kp_multiply, .kp_divide, .kp_decimal, .kp_equal => true,
        else => {
            const t = @tagName(sym);
            return t.len == 1 or (t.len == 4 and std.mem.startsWith(u8, t, "kp_"));
        },
    };
}

/// One thing the app heard or did. `window` is `Ui.WindowId`'s number,
/// the main window 0. Strings are borrowed for the call.
pub const Note = union(enum) {
    /// An input event a frame took (`Frame.events`).
    input: struct { window: u32, event: Event },
    /// A frame shown: its times and the pixels it changed.
    /// #1142: its layout time, why it was built (`stats.Reasons`'s bits)
    /// and its slowest phase (`FrameTime.Phase`'s number).
    frame: struct { window: u32, build_ns: u64 = 0, layout_ns: u64 = 0, render_ns: u64 = 0, present_ns: u64 = 0, damage_px: u64 = 0, areas: u32 = 0, reasons: u16 = 0, slowest: u8 = 0 },
    /// The keyboard focus moved to a widget: its node's role and label
    /// (null role: none, or a widget with no node).
    focus: struct { window: u32, role: ?semantics.Role, label: []const u8 = "" },
    /// A window opened or closed; or (`active` set) one of the app's
    /// windows got the keyboard (true) or lost it (false).
    window: struct { window: u32, open: bool, active: ?bool = null, title: []const u8 = "" },
    /// An action fired (`action.dispatch`): its name.
    action: struct { window: u32, name: []const u8 },
    /// A message the builder's screen sent `App.update`: its tag.
    message: struct { window: u32, tag: []const u8 },
    /// A desktop portal answered: what was asked and how it went, never
    /// what came with it (paths, colors, secrets).
    portal: struct { window: u32, what: []const u8, outcome: []const u8 },
    /// An app's own event (#1028, `Frame.debugEvent`): its name and its
    /// JSON, checked by `appEvent` before it is noted.
    app: struct { window: u32, name: []const u8, data: []const u8 },

    /// The kind a client filters it by.
    pub fn kind(n: Note) Kind {
        return switch (n) {
            .input => |i| kindOf(i.event),
            inline else => |_, tag| @field(Kind, @tagName(tag)),
        };
    }

    /// The window it is of.
    pub fn windowOf(n: Note) u32 {
        return switch (n) {
            inline else => |x| x.window,
        };
    }
};

/// Writes `n`'s members, `"window":N` first, with no braces around them
/// (`Server.zig` adds seq, time and kind).
pub fn write(w: *std.Io.Writer, n: Note) std.Io.Writer.Error!void {
    try w.print("\"window\":{d}", .{n.windowOf()});
    switch (n) {
        .input => |i| try input(w, i.event),
        .frame => |f| {
            try w.print(",\"build_ns\":{d},\"layout_ns\":{d},\"render_ns\":{d},\"present_ns\":{d},\"damage_px\":{d},\"areas\":{d},\"reasons\":[", .{ f.build_ns, f.layout_ns, f.render_ns, f.present_ns, f.damage_px, f.areas });
            var any = false;
            for (reason_names, 0..) |name, i| if (f.reasons & (@as(u16, 1) << @intCast(i)) != 0) {
                try w.print("{s}\"{s}\"", .{ if (any) "," else "", name });
                any = true;
            };
            if (!any) try w.writeAll("\"other\"");
            try w.print("],\"slowest\":\"{s}\"", .{phase_names[@min(f.slowest, phase_names.len - 1)]});
        },
        .focus => |f| {
            try w.writeAll(",\"role\":");
            if (f.role) |r| try str(w, @tagName(r)) else try w.writeAll("null");
            try field(w, "label", f.label);
        },
        .window => |x| {
            try w.print(",\"open\":{}", .{x.open});
            if (x.active) |a| try w.print(",\"active\":{}", .{a});
            try field(w, "title", x.title);
        },
        .action => |a| try field(w, "name", a.name),
        .message => |m| try field(w, "tag", m.tag),
        .portal => |p| {
            try field(w, "what", p.what);
            try field(w, "outcome", p.outcome);
        },
        .app => |a| {
            try field(w, "name", a.name);
            try w.writeAll(",\"data\":");
            // Line breaks only stand between tokens in valid JSON: as
            // spaces, so the stream's lines hold (a pretty-printed value).
            for (a.data) |c| try w.writeByte(if (c == '\n' or c == '\r') ' ' else c);
        },
    }
}

/// Whether an app's event may be noted (#1028): its name 1 to
/// `max_app_name` of `[A-Za-z0-9_.-]`, its data one JSON value of at most
/// `max_app_data` bytes. Allocates nothing: the parser's nesting stack in
/// a buffer here (`max_app_data` bytes can't nest deeper than it holds).
pub fn appEvent(name: []const u8, data: []const u8) bool {
    if (name.len == 0 or name.len > max_app_name) return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => {},
        else => return false,
    };
    if (data.len == 0 or data.len > max_app_data) return false;
    var stack: [max_app_data / 4 + 64]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&stack);
    return std.json.validate(fba.allocator(), data) catch false;
}

fn input(w: *std.Io.Writer, e: Event) std.Io.Writer.Error!void {
    try field(w, "type", @tagName(e));
    switch (e) {
        .pointer_leave, .keyboard_enter, .keyboard_leave, .close, .paste, .drag_leave => {},
        .pointer_enter, .pointer_motion, .drag_motion, .drop => |p| try point(w, p.x, p.y),
        .pointer_button => |b| {
            try field(w, "button", @tagName(b.button));
            try w.print(",\"pressed\":{}", .{b.pressed});
            try point(w, b.x, b.y);
            try mods(w, b.mods);
        },
        .scroll => |s| {
            try num(w, "dx", s.x);
            try num(w, "dy", s.y);
            try field(w, "source", @tagName(s.source));
            try mods(w, s.mods);
        },
        .touch => |t| {
            try w.print(",\"id\":{d}", .{t.id});
            try field(w, "phase", @tagName(t.phase));
            try point(w, t.x, t.y);
        },
        .gesture => |g| {
            try field(w, "gesture", @tagName(g.kind));
            try field(w, "phase", @tagName(g.phase));
            try w.print(",\"fingers\":{d}", .{g.fingers});
            try num(w, "dx", g.dx);
            try num(w, "dy", g.dy);
            try num(w, "scale", g.scale);
            try num(w, "rotation", g.rotation);
        },
        .pen => |p| {
            try field(w, "tool", @tagName(p.tool));
            try field(w, "phase", @tagName(p.phase));
            try point(w, p.x, p.y);
            try num(w, "pressure", p.pressure);
            try num(w, "tilt_x", p.tilt_x);
            try num(w, "tilt_y", p.tilt_y);
            try w.print(",\"down\":{}", .{p.down});
        },
        .key => |k| {
            try field(w, "key", @tagName(k.sym));
            try w.print(",\"code\":{d},\"pressed\":{},\"repeat\":{}", .{ k.code, k.pressed, k.repeat });
            try mods(w, k.mods);
        },
        .text => |t| try field(w, "text", t.slice()),
        .preedit => |p| {
            try field(w, "text", p.slice());
            if (p.cursor) |c| try w.print(",\"cursor\":{d}", .{c}) else try w.writeAll(",\"cursor\":null");
        },
        .resize => |r| {
            try w.print(",\"width\":{d},\"height\":{d}", .{ r.width, r.height });
            try num(w, "scale", r.scale);
        },
        // What is offered, never what it holds.
        .drag_enter => |d| {
            try point(w, d.x, d.y);
            try w.writeAll(",\"types\":[");
            var first = true;
            inline for (.{ "text", "uris", "png", "jpeg" }) |t| if (@field(d, t)) {
                if (!first) try w.writeAll(",");
                first = false;
                try w.writeAll("\"" ++ t ++ "\"");
            };
            try w.writeAll("]");
        },
        .drag_end => |d| try field(w, "outcome", @tagName(d)),
    }
}

fn point(w: *std.Io.Writer, x: f32, y: f32) std.Io.Writer.Error!void {
    try num(w, "x", x);
    try num(w, "y", y);
}

/// A number; one that isn't finite (a hostile compositor's) as 0, so the
/// JSON stays valid.
fn num(w: *std.Io.Writer, comptime name: []const u8, v: f32) std.Io.Writer.Error!void {
    try w.print(",\"" ++ name ++ "\":{d}", .{if (std.math.isFinite(v)) v else 0});
}

fn mods(w: *std.Io.Writer, m: keys.Mods) std.Io.Writer.Error!void {
    try w.writeAll(",\"mods\":[");
    var first = true;
    inline for (.{ "ctrl", "shift", "alt", "super" }) |name| if (@field(m, name)) {
        if (!first) try w.writeAll(",");
        first = false;
        try w.writeAll("\"" ++ name ++ "\"");
    };
    try w.writeAll("]");
}

fn field(w: *std.Io.Writer, comptime name: []const u8, s: []const u8) std.Io.Writer.Error!void {
    try w.writeAll(",\"" ++ name ++ "\":");
    try str(w, s);
}

/// `s` cut at `max_string` on a character, bad bytes as U+FFFD, as a
/// JSON string.
fn str(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    var buf: [max_string]u8 = undefined;
    std.json.Stringify.encodeJsonString(Log.sanitize(&buf, s), .{}, w) catch return error.WriteFailed;
}

/// `n` as one record's text: what `write` writes, in `buf`.
pub fn text(buf: *[Log.max_text]u8, n: Note) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    // ponytail: can't happen (strings are cut to fit); a note that
    // didn't fit would go with only its window.
    write(&w, n) catch return std.fmt.bufPrint(buf, "\"window\":{d}", .{n.windowOf()}) catch unreachable;
    return w.buffered();
}

/// The window a record's text names (`write` puts it first).
pub fn windowOfText(t: []const u8) ?u32 {
    const prefix = "\"window\":";
    if (!std.mem.startsWith(u8, t, prefix)) return null;
    var end: usize = prefix.len;
    while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
    return std.fmt.parseInt(u32, t[prefix.len..end], 10) catch null;
}

const testing = std.testing;

test "#1028: an app's event: its name and JSON as members; names and data checked" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const o = try parsed(arena_state.allocator(), .{ .app = .{ .window = 2, .name = "node.changed", .data = "{\"id\":7,\"text\":\"Save\"}" } });
    try testing.expectEqual(2, o.get("window").?.integer);
    try testing.expectEqualStrings("node.changed", o.get("name").?.string);
    try testing.expectEqual(7, o.get("data").?.object.get("id").?.integer);
    var lines: [Log.max_text]u8 = undefined;
    const pretty = text(&lines, .{ .app = .{ .window = 0, .name = "x", .data = "{\n  \"a\": 1\r\n}" } });
    try testing.expect(std.mem.indexOfAny(u8, pretty, "\r\n") == null);
    try testing.expectEqual(Kind.app, (Note{ .app = .{ .window = 0, .name = "x", .data = "1" } }).kind());
    try testing.expect(appEvent("saved", "null"));
    try testing.expect(appEvent("a", "[1,2,{\"b\":true}]"));
    try testing.expect(!appEvent("", "1"));
    try testing.expect(!appEvent("a b", "1"));
    try testing.expect(!appEvent("a\"", "1"));
    const long_name: [max_app_name + 1]u8 = @splat('x');
    try testing.expect(!appEvent(&long_name, "1"));
    try testing.expect(!appEvent("a", ""));
    try testing.expect(!appEvent("a", "{"));
    try testing.expect(!appEvent("a", "1 2"));
    try testing.expect(!appEvent("a", "\"\xff\""));
    var big: [max_app_data + 2]u8 = @splat('x');
    big[0] = '"';
    big[big.len - 1] = '"';
    try testing.expect(!appEvent("a", &big));
    var deep: [max_app_data]u8 = @splat('[');
    @memset(deep[max_app_data / 2 ..], ']');
    try testing.expect(appEvent("a", &deep)); // as deep as it fits: no allocation fails it
    // At its largest it still fits a record.
    var buf: [Log.max_text]u8 = undefined;
    var most: [max_app_data]u8 = @splat('x');
    most[0] = '"';
    most[most.len - 1] = '"';
    const name: [max_app_name]u8 = @splat('x');
    try testing.expect(appEvent(&name, &most));
    const t = text(&buf, .{ .app = .{ .window = std.math.maxInt(u32), .name = &name, .data = &most } });
    try testing.expect(std.mem.endsWith(u8, t, &most));
}

fn parsed(arena: std.mem.Allocator, n: Note) !std.json.ObjectMap {
    var buf: [Log.max_text]u8 = undefined;
    const t = text(&buf, n);
    const whole = try std.fmt.allocPrint(arena, "{{{s}}}", .{t});
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, whole, .{})).object;
}

test "#943: every event tag has a kind and writes valid JSON, data left out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = [_]Event{
        .{ .pointer_enter = .{ .x = 1, .y = 2 } },
        .pointer_leave,
        .{ .pointer_motion = .{ .x = std.math.nan(f32), .y = std.math.inf(f32) } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 3, .y = 4, .mods = .{ .ctrl = true, .shift = true } } },
        .{ .scroll = .{ .x = 0, .y = 30, .source = .wheel } },
        .{ .touch = .{ .id = 2, .phase = .down, .x = 5, .y = 6 } },
        .{ .gesture = .{ .kind = .pinch, .phase = .update, .fingers = 2, .scale = 1.5 } },
        .{ .pen = .{ .tool = .eraser, .phase = .down, .pressure = 0.5, .down = true } },
        .keyboard_enter,
        .keyboard_leave,
        .{ .key = .{ .sym = .s, .code = 31, .mods = .{ .ctrl = true }, .pressed = true } },
        .{ .text = .init("hé \"quoted\"\n") },
        .{ .preedit = .init("にほ", 3) },
        .{ .resize = .{ .width = 640, .height = 480, .scale = 2 } },
        .close,
        .paste,
        .{ .drag_enter = .{ .x = 1, .y = 1, .text = true, .uris = true } },
        .{ .drag_motion = .{ .x = 2, .y = 2 } },
        .drag_leave,
        .{ .drop = .{ .x = 3, .y = 3 } },
        .{ .drag_end = .move },
    };
    // Every tag once.
    try testing.expectEqual(@typeInfo(Event).@"union".field_names.len, all.len);
    for (all) |e| {
        const o = try parsed(arena, .{ .input = .{ .window = 3, .event = e } });
        try testing.expectEqual(3, o.get("window").?.integer);
        try testing.expectEqualStrings(@tagName(e), o.get("type").?.string);
    }
    const button = try parsed(arena, .{ .input = .{ .window = 0, .event = all[3] } });
    try testing.expectEqualStrings("left", button.get("button").?.string);
    try testing.expectEqual(true, button.get("pressed").?.bool);
    try testing.expectEqual(2, button.get("mods").?.array.items.len);
    const motion = try parsed(arena, .{ .input = .{ .window = 0, .event = all[2] } });
    try testing.expectEqual(0, motion.get("x").?.integer);
    const key = try parsed(arena, .{ .input = .{ .window = 0, .event = all[10] } });
    try testing.expectEqualStrings("s", key.get("key").?.string);
    try testing.expectEqualStrings("ctrl", key.get("mods").?.array.items[0].string);
    const typed = try parsed(arena, .{ .input = .{ .window = 0, .event = all[11] } });
    try testing.expectEqualStrings("hé \"quoted\"\n", typed.get("text").?.string);
    const drag = try parsed(arena, .{ .input = .{ .window = 0, .event = all[16] } });
    try testing.expectEqual(2, drag.get("types").?.array.items.len);
    // A paste and a drop: their kind, no data.
    const paste = try parsed(arena, .{ .input = .{ .window = 0, .event = .paste } });
    try testing.expectEqual(2, paste.count());
    try testing.expectEqual(.pointer, kindOf(all[0]));
    try testing.expectEqual(.text, kindOf(all[12]));
    try testing.expectEqual(.key, kindOf(.keyboard_enter));
    try testing.expectEqual(.drag, kindOf(.{ .drag_end = .copy }));
}

test "#943: a key that types is text, a shortcut or a key that types nothing a key" {
    const k = struct {
        fn of(sym: keys.Key, m: keys.Mods) Kind {
            return kindOf(.{ .key = .{ .sym = sym, .code = 30, .mods = m, .pressed = true } });
        }
    };
    // What types: letters plain or shifted, digits, space, punctuation,
    // the keypad's, a key with no name here (a dead key, a letter of
    // another script); Caps Lock and Num Lock change nothing.
    for ([_]keys.Key{ .a, .z, .@"0", .@"9", .space, .minus, .slash, .grave, .kp_5, .kp_decimal, .kp_add, .unknown }) |sym| {
        try testing.expectEqual(.text, k.of(sym, .{}));
        try testing.expectEqual(.text, k.of(sym, .{ .shift = true, .caps_lock = true, .num_lock = true }));
    }
    // A shortcut, whatever its key.
    for ([_]keys.Mods{ .{ .ctrl = true }, .{ .alt = true }, .{ .super = true }, .{ .ctrl = true, .shift = true } }) |m| {
        try testing.expectEqual(.key, k.of(.s, m));
        try testing.expectEqual(.key, k.of(.unknown, m));
    }
    // Keys that type nothing.
    for ([_]keys.Key{ .enter, .kp_enter, .escape, .tab, .backspace, .delete, .insert, .left, .up, .home, .end, .page_up, .page_down, .f1, .f24, .shift_left, .control_right, .alt_left, .super_left, .caps_lock, .num_lock, .menu, .print, .pause, .scroll_lock }) |sym| {
        try testing.expectEqual(.key, k.of(sym, .{}));
        try testing.expectEqual(.key, k.of(sym, .{ .shift = true }));
    }
}

test "#943: the other notes write their members; long and broken strings are cut, still JSON" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const f = try parsed(arena, .{ .frame = .{ .window = 1, .build_ns = 10, .render_ns = 20, .present_ns = 30, .damage_px = 400, .areas = 2 } });
    try testing.expectEqual(400, f.get("damage_px").?.integer);
    try testing.expectEqualStrings("other", f.get("reasons").?.array.items[0].string);
    // #1142: why it was built, its slowest phase.
    const why = try parsed(arena, .{ .frame = .{ .window = 0, .reasons = 0b1010, .slowest = 2 } });
    try testing.expectEqual(2, why.get("reasons").?.array.items.len);
    try testing.expectEqualStrings("input", why.get("reasons").?.array.items[0].string);
    try testing.expectEqualStrings("state", why.get("reasons").?.array.items[1].string);
    try testing.expectEqualStrings("render", why.get("slowest").?.string);
    try testing.expectEqual(.frame, (Note{ .frame = .{ .window = 1 } }).kind());
    const focus = try parsed(arena, .{ .focus = .{ .window = 0, .role = .button, .label = "Save" } });
    try testing.expectEqualStrings("button", focus.get("role").?.string);
    try testing.expectEqualStrings("Save", focus.get("label").?.string);
    const none = try parsed(arena, .{ .focus = .{ .window = 0, .role = null } });
    try testing.expect(none.get("role").? == .null);
    // Every byte a control character: escaped six bytes each, cut first.
    const hostile: [Log.max_text]u8 = @splat(0x01);
    const w = try parsed(arena, .{ .window = .{ .window = 2, .open = true, .title = &hostile } });
    try testing.expectEqual(max_string, w.get("title").?.string.len);
    const bad = try parsed(arena, .{ .action = .{ .window = 0, .name = "a\xffb" } });
    try testing.expectEqualStrings("a\u{FFFD}b", bad.get("name").?.string);
    const p = try parsed(arena, .{ .portal = .{ .window = 0, .what = "secret_lookup", .outcome = "Locked" } });
    try testing.expectEqualStrings("Locked", p.get("outcome").?.string);
    try testing.expectEqual(.portal, (Note{ .portal = .{ .window = 0, .what = "", .outcome = "" } }).kind());
    const m = try parsed(arena, .{ .message = .{ .window = 4, .tag = "add" } });
    try testing.expectEqualStrings("add", m.get("tag").?.string);
    var buf: [Log.max_text]u8 = undefined;
    try testing.expectEqual(4, windowOfText(text(&buf, .{ .message = .{ .window = 4, .tag = "add" } })));
    try testing.expectEqual(null, windowOfText("\"kind\":1"));
    try testing.expectEqual(null, windowOfText("\"window\":"));
}
