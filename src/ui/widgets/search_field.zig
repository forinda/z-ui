// SPDX-License-Identifier: MIT

//! Search field: a text field for filtering as one types.
//!
//!     const r = try zui.widgets.searchField(f, @src(), rect, gpa, &app.query, .{});
//!     if (r.changed) app.filter(app.query.items);
//!
//! As GTK's `GtkSearchEntry`: a search icon at the start, a clear button
//! at the end while it holds text, and its change told a short while
//! after the last edit (`Options.delay_ms`, GTK's 150 ms, on the frame
//! clock), so a list isn't filtered again at every key; at once on
//! Enter, and when it's emptied (the clear button, Escape, the last
//! character deleted). Escape clears it; a second Escape, with it empty,
//! is left to the caller (closing a search bar, `Frame.escape_taken`
//! false). A `search_input` node (WAI-ARIA's searchbox; AT-SPI's entry,
//! as GTK's). Sending the focus to it (Ctrl+F, typing elsewhere) is the
//! caller's: `Frame.focus` with `Result.id`, `Frame.focusAfter`.
//!
//! Spec: https://docs.gtk.org/gtk4/class.SearchEntry.html,
//! https://www.w3.org/TR/wai-aria-1.2/#searchbox

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const text_input = @import("text_input.zig");
const common = @import("common.zig");
const icon_mod = @import("icon.zig");
const lucide = @import("../icons/lucide.zig");
const Event = @import("../platform/event.zig").Event;

pub const Options = struct {
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    /// Shown while empty, and its name when `label` is empty.
    placeholder: []const u8 = "Search",
    /// What it is called in the semantic tree.
    label: []const u8 = "",
    /// How long after the last edit its change is told (ms).
    delay_ms: u32 = 150,
    /// Shown, but takes no input.
    disabled: bool = false,
};

/// What a search field did this frame.
pub const Result = struct {
    /// The search changed: `delay_ms` after the last edit, or at once on
    /// Enter or when emptied. Filter now.
    changed: bool = false,
    /// Enter was pressed in it.
    submitted: bool = false,
    /// The field's id (`Frame.focus`).
    id: Id = .none,
};

/// Kept per search field.
const State = struct {
    /// When the last edit's change is due (`Frame.time_ms`); null when
    /// nothing is.
    due: ?i64 = null,
};

/// Escape as the field takes it, in event order with its edits
/// (`text_input.Options.on_key`): with text, it clears it.
const Escape = struct {
    f: *Ui.Frame,
    text: *std.ArrayList(u8),
    cleared: bool = false,

    fn onKey(ctx: *anyopaque, _: usize, k: Event.Key) text_input.KeyHook.Error!void {
        const e: *Escape = @ptrCast(@alignCast(ctx));
        if (!k.pressed or k.sym != .escape or e.f.escape_taken or e.text.items.len == 0) return;
        e.text.clearRetainingCapacity();
        e.cleared = true;
        e.f.escape_taken = true;
    }
};

/// A search field in `rect` editing `text` (`gpa` its allocator).
pub fn searchField(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, gpa: std.mem.Allocator, text: *std.ArrayList(u8), opts: Options) !Result {
    const id = f.id(src, opts.key);
    const st = try f.state(State, .of(id, @src(), 0));
    const s = f.scale;
    const c = f.theme.colors;
    const radius = f.theme.radii.md * s;
    const edge = @max(1, @round(s));
    const icon_w = @round(f.theme.text_sizes.body * s);
    const pad = @round(f.theme.spacing.md * s);
    const lead = pad + icon_w; // the icon's room, before the text's own pad
    const clear_w = @min(rect.h, @round(rect.w / 3));
    const clear: Rect = .{ .x = rect.x + rect.w - clear_w, .y = rect.y, .w = clear_w, .h = rect.h };

    // The box (the field draws none: its rect starts after the icon).
    try f.draw(.{ .rect = .{ .bounds = rect, .color = if (opts.disabled) c.surface else c.background, .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = rect, .color = c.border, .width = edge, .radius = .all(radius) } });
    try icon_mod.icon(f, .{ .x = rect.x + pad, .y = rect.y, .w = icon_w, .h = rect.h }, lucide.search, .{ .size = f.theme.text_sizes.body, .color = c.text_muted });

    // The clear button, while there's text: before the field, so a click
    // on it is taken this frame (a click only; not a Tab stop).
    var cleared = false;
    const clear_id: Id = .of(id, @src(), 1);
    if (text.items.len > 0 and !opts.disabled) {
        const ci = try f.interact(clear_id, clear, .{ .click = true });
        try f.describe(.{ .id = clear_id, .role = .button, .label = "Clear", .bounds = clear });
        try icon_mod.icon(f, clear, lucide.x, .{ .size = f.theme.text_sizes.body, .color = if (ci.hovered) c.text else c.text_muted });
        if (ci.clicked) {
            text.clearRetainingCapacity();
            cleared = true;
        }
    }

    var esc: Escape = .{ .f = f, .text = text };
    // The field between the icon and the clear button's room (kept
    // whether it shows or not: the text doesn't move as it comes).
    const field: Rect = .{ .x = rect.x + lead, .y = rect.y, .w = @max(0, rect.w - lead - clear_w), .h = rect.h };
    const r = try text_input.textInput(f, src, field, gpa, text, .{
        .key = opts.key,
        .placeholder = opts.placeholder,
        .label = if (opts.label.len > 0) opts.label else opts.placeholder,
        .disabled = opts.disabled,
        .frame = false,
        .search = true,
        .on_key = if (opts.disabled) null else .{ .ctx = &esc, .call = Escape.onKey },
    });
    if (f.input) |inp| if (inp.focused == id) try common.focusEdge(f, rect, radius);

    // Told after the delay, or at once on Enter or emptied.
    var res: Result = .{ .id = r.id, .submitted = r.submitted };
    if (cleared or esc.cleared or r.submitted or ((r.changed) and text.items.len == 0)) {
        res.changed = true;
        st.due = null;
    } else if (r.changed) {
        st.due = f.time_ms + opts.delay_ms;
    }
    if (st.due) |due| {
        if (f.time_ms >= due) {
            res.changed = true;
            st.due = null;
        } else {
            const left: u32 = @intCast(due - f.time_ms);
            f.redrawIn(left);
        }
    }
    return res;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Node = @import("../core/semantics.zig").Node;
const Role = @import("../core/semantics.zig").Role;
const Theme = @import("../core/theme.zig").Theme;

const at: Rect = .{ .x = 10, .y = 10, .w = 220, .h = 32 };

const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    text: std.ArrayList(u8) = .empty,
    r: Result = .{},
    /// Escape was left for the caller this frame.
    escape_left: bool = false,

    fn deinit(s: *Scene) void {
        s.text.deinit(testing.allocator);
        s.t.deinit();
    }

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(300, 60, 1);
        s.r = try searchField(&s.f, @src(), at, testing.allocator, &s.text, .{});
        s.escape_left = false;
        for (s.f.events) |e| if (e == .key and e.key.pressed and e.key.sym == .escape) {
            s.escape_left = !s.f.escape_taken;
        };
        try s.f.end();
    }

    fn node(s: *const Scene, role: Role) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role) return n;
        return null;
    }

    fn clear(s: *const Scene) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Clear")) return n;
        return null;
    }

    /// Focused, holding "ab", its change already told.
    fn typed(s: *Scene) !void {
        try s.frame();
        t_ui.click(&s.t.ui, at.x + 60, at.y + 10);
        try s.frame();
        t_ui.typeText(&s.t.ui, "ab");
        try s.frame();
        s.t.ui.clock_ms += 200;
        try s.frame();
    }
};

test "#680: a search field is a search_input node, named Search, with a search icon" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    const n = s.node(.search_input).?;
    try testing.expectEqualStrings("Search", n.label);
    try testing.expectEqual(null, s.clear()); // empty: no clear button
    try testing.expect(t_ui.first(&s.f, .path) != null); // the icon
}

test "#680: an edit is told after the delay, once; edits meanwhile push it back" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, at.x + 60, at.y + 10);
    try s.frame();
    t_ui.typeText(&s.t.ui, "a");
    try s.frame();
    try testing.expect(!s.r.changed);
    try testing.expect(s.f.redraw_in.? <= 150); // a frame when it's due
    s.t.ui.clock_ms += 100;
    t_ui.typeText(&s.t.ui, "b");
    try s.frame();
    try testing.expect(!s.r.changed);
    s.t.ui.clock_ms += 100; // 100 after "b"
    try s.frame();
    try testing.expect(!s.r.changed);
    s.t.ui.clock_ms += 50;
    try s.frame();
    try testing.expect(s.r.changed);
    try testing.expectEqualStrings("ab", s.text.items);
    s.t.ui.clock_ms += 500;
    try s.frame();
    try testing.expect(!s.r.changed);
}

test "#680: Enter tells the change at once, with submitted" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, at.x + 60, at.y + 10);
    try s.frame();
    t_ui.typeText(&s.t.ui, "q");
    try s.frame();
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try testing.expect(s.r.changed and s.r.submitted);
    s.t.ui.clock_ms += 500;
    try s.frame();
    try testing.expect(!s.r.changed); // nothing left due
}

test "#680: Escape clears it, told at once; a second Escape is the caller's" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.typed();
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expectEqualStrings("", s.text.items);
    try testing.expect(s.r.changed);
    try testing.expect(!s.escape_left);
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(s.escape_left);
    try testing.expect(!s.r.changed);
}

test "#680: the clear button shows while it holds text; a click empties it, told at once, and the field keeps the focus" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.typed();
    const b = s.clear().?.bounds;
    try testing.expect(b.x > at.x + at.w / 2);
    t_ui.click(&s.t.ui, b.x + b.w / 2, b.y + b.h / 2);
    try s.frame();
    try testing.expectEqualStrings("", s.text.items);
    try testing.expect(s.r.changed);
    try s.frame();
    try testing.expectEqual(null, s.clear());
    try testing.expect(s.node(.search_input).?.state.focused);
    // Not a Tab stop of its own: Tab from the field leaves.
    t_ui.typeText(&s.t.ui, "x");
    try s.frame();
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    if (s.clear()) |c| try testing.expect(!c.state.focused);
}

test "#680: deleting the last character tells the change at once" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.typed();
    t_ui.key(&s.t.ui, .backspace);
    try s.frame();
    try testing.expect(!s.r.changed); // "a": after the delay
    t_ui.key(&s.t.ui, .backspace);
    try s.frame();
    try testing.expect(s.r.changed); // empty: at once
}

test "golden: a search field, empty and with text, dark and light" {
    const themes = [_]Theme{ Theme.dark, Theme.light };
    inline for (.{ "search_field_dark", "search_field_light" }, 0..) |name, k| {
        var t: t_ui.TestUi = undefined;
        try t.init();
        defer t.deinit();
        t.ui.theme = themes[k];
        var empty: std.ArrayList(u8) = .empty;
        var full: std.ArrayList(u8) = .empty;
        defer full.deinit(testing.allocator);
        try full.appendSlice(testing.allocator, "report");
        var f = try t.frame(240, 96, 1);
        _ = try searchField(&f, @src(), .{ .x = 8, .y = 8, .w = 224, .h = 32 }, testing.allocator, &empty, .{});
        _ = try searchField(&f, @src(), .{ .x = 8, .y = 52, .w = 224, .h = 32 }, testing.allocator, &full, .{ .key = 1 });
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "#840: a search field's clear button is a 24 px target at scale 1" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var q: std.ArrayList(u8) = .empty;
    defer q.deinit(testing.allocator);
    try q.appendSlice(testing.allocator, "abc");
    var f = try t.frame(300, 80, 1);
    _ = try searchField(&f, @src(), .{ .x = 10, .y = 10, .w = 240, .h = common.controlHeight(&f) }, testing.allocator, &q, .{});
    try f.end();
    var a = try @import("../core/audit.zig").audit(testing.allocator, .fromFrame(&f, null));
    defer a.deinit();
    try a.expectAccessible(.{});
}
