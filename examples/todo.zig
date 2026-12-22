// SPDX-License-Identifier: MIT

//! A to-do list on zui: a text field to type into, a button and Enter
//! to add, a checkbox per item, and a count in a status bar. Shows the
//! app owning its data (the list, the text being typed) while widgets
//! keep only what they need between frames. It follows the desktop's
//! dark or light style and accent color (`Ui.connectDesktop`), and is
//! laid out by `zui.layout`: a padded column over a status bar.
//!
//! `zig build todo` runs it (Linux, Wayland).

const std = @import("std");
const zui = @import("zui");

/// zui logs every Wayland message at `debug`; keep the terminal quiet.
pub const std_options: std.Options = .{ .log_level = .info };

const Item = struct { text: []u8, done: bool = false };

/// The app's state; `build` draws a frame from it. Public so zui's
/// benchmarks (tools/bench) build its frames.
pub const App = struct {
    gpa: std.mem.Allocator,
    /// What's typed in the field: the app's, edited by `textInput`.
    draft: std.ArrayList(u8) = .empty,
    items: std.ArrayList(Item) = .empty,

    /// Frees what the app holds.
    pub fn deinit(app: *App) void {
        for (app.items.items) |it| app.gpa.free(it.text);
        app.items.deinit(app.gpa);
        app.draft.deinit(app.gpa);
    }

    /// Adds what's typed as an item, unless it's only spaces.
    fn add(app: *App) !void {
        const text = std.mem.trim(u8, app.draft.items, " \t");
        if (text.len == 0) return;
        const owned = try app.gpa.dupe(u8, text);
        errdefer app.gpa.free(owned);
        try app.items.append(app.gpa, .{ .text = owned });
        app.draft.clearRetainingCapacity();
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "todo";
        const w = zui.widgets;
        const L = zui.layout;
        const s = f.scale;
        const pad = @round(f.theme.spacing.lg * s);
        const gap = @round(f.theme.spacing.sm * s);
        const h = w.controlHeight(f);
        // zui draws only what's built: the window's background first.
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });

        // The window: a padded column over the status bar. In it, a
        // title, the field and the Add button on a row, then a row per
        // item. The
        // column and the list may shrink past their items (`min = 0`):
        // the status bar stays in the window, and items that don't fit
        // are cut below.
        const shrinks: L.Size = .{ .kind = .grow, .min = 0 };
        var l: L.Layout = .init(f.arena);
        const window = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow });
        const body = try l.node(window, .{ .dir = .column, .width = .grow, .height = shrinks, .padding = .all(pad), .gap = pad });
        const heading = try l.node(body, .{ .content = try w.labelContent(f, "Tasks", .{ .role = .title }) });
        const top = try l.node(body, .{ .width = .grow, .gap = gap });
        const field = try l.node(top, .{ .width = .grow, .height = .fixed(h) });
        const add_button = try l.node(top, .{ .width = .fixed(@round(80 * s)), .height = .fixed(h) });
        const list = try l.node(body, .{ .dir = .column, .width = .grow, .height = shrinks, .gap = gap });
        const rows = try f.arena.alloc(L.Node, app.items.items.len);
        for (rows) |*row| row.* = try l.node(list, .{ .width = .grow, .height = .fixed(h) });
        const status = try l.node(window, .{ .width = .grow, .height = .fixed(@round(f.theme.text_sizes.caption * s * 2)) });
        // In the window less its title bar, when zui draws one.
        l.solve(f.client);

        try w.label(f, l.rect(heading), "Tasks", .{ .role = .title });

        // Enter in the field adds too.
        const typed = try w.textInput(f, @src(), l.rect(field), app.gpa, &app.draft, .{ .placeholder = "What needs doing?", .max_len = 200 });
        const pressed = try w.button(f, @src(), l.rect(add_button), "Add", .{ .kind = .primary });
        if (typed.submitted or pressed) try app.add();

        // One checkbox per item laid out; one just added shows in the
        // next frame (zui builds a frame that took input again before
        // showing it). A key per item tells their IDs apart.
        const end = l.rect(list).y + l.rect(list).h;
        var done: usize = 0;
        for (app.items.items[0..rows.len], rows, 0..) |*it, row, i| {
            done += @intFromBool(it.done);
            const r = l.rect(row);
            if (r.y + r.h > end) continue; // ponytail: no scrolling; a long list is cut
            _ = try w.checkbox(f, @src(), r, it.text, &it.done, .{ .key = i });
        }

        const count = try std.fmt.allocPrint(f.arena, "{d} of {d} done", .{ done, rows.len });
        try w.statusBar(f, l.rect(status), &.{count}, &.{});
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);

    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "todo", null);
    defer window.close();
    // Dark or light, and the accent, as the desktop has them, live.
    try ui.connectDesktop(init.environ_map);

    var app: App = .{ .gpa = gpa };
    defer app.deinit();
    try ui.run(init.io, &window, &app, App.build);
}

const testing = std.testing;

/// The first node with `role` (and `label`, unless empty) in the last
/// frame's semantic tree.
fn find(ui: *const zui.Ui, role: zui.semantics.Role, label: []const u8) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == role and (label.len == 0 or std.mem.eql(u8, n.label, label))) return n;
    return null;
}

fn click(w: *zui.headless.Window, r: zui.DrawList.Rect) void {
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
}

test "todo: type, add with Enter and the button, check one off" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = .{ .gpa = gpa };
    defer app.deinit();

    var w: zui.headless.Window = try .open(gpa, 480, 320, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
    const field = (find(&ui, .text_input, "") orelse return error.NoField).bounds;

    // Click the field, type, press Enter.
    var w2: zui.headless.Window = try .open(gpa, 480, 320, 1);
    defer w2.close();
    click(&w2, field);
    w2.inject(.{ .text = .init("Buy milk") });
    w2.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(1, app.items.items.len);
    try testing.expectEqualStrings("Buy milk", app.items.items[0].text);
    try testing.expectEqual(0, app.draft.items.len);

    // Type again and press the button; check the first item.
    const add = (find(&ui, .button, "Add") orelse return error.NoButton).bounds;
    const first = (find(&ui, .checkbox, "Buy milk") orelse return error.NoItem).bounds;
    var w3: zui.headless.Window = try .open(gpa, 480, 320, 1);
    defer w3.close();
    click(&w3, field);
    w3.inject(.{ .text = .init("Write docs") });
    click(&w3, add);
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expectEqual(2, app.items.items.len);
    // One click a frame: zui keeps a single clicked widget per frame.
    var w4: zui.headless.Window = try .open(gpa, 480, 320, 1);
    defer w4.close();
    click(&w4, first);
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expect(app.items.items[0].done and !app.items.items[1].done);
    try testing.expectEqualStrings("1 of 2 done", (find(&ui, .status, "") orelse return error.NoStatus).label);
}

test "todo: the title, then the field taking the row less Add, the items going down it until the status bar, at any size" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = .{ .gpa = gpa };
    defer app.deinit();
    for (0..12) |_| {
        try app.draft.appendSlice(gpa, "Another thing");
        try app.add();
    }

    for ([_]struct { w: i32, h: i32, scale: f32 }{ .{ .w = 480, .h = 320, .scale = 1 }, .{ .w = 960, .h = 640, .scale = 2 }, .{ .w = 700, .h = 200, .scale = 1 } }) |size| {
        var w: zui.headless.Window = try .open(gpa, size.w, size.h, size.scale);
        defer w.close();
        try ui.run(testing.io, &w, &app, App.build);
        const width: f32 = @floatFromInt(size.w);
        const height: f32 = @floatFromInt(size.h);
        const pad = zui.Theme.dark.spacing.lg * size.scale;
        const gap = zui.Theme.dark.spacing.sm * size.scale;
        const title = find(&ui, .label, "Tasks").?.bounds;
        try testing.expectEqual(pad, title.y);
        const top = title.y + title.h + pad;
        const field = find(&ui, .text_input, "").?.bounds;
        const add = find(&ui, .button, "Add").?.bounds;
        const status = find(&ui, .status, "").?.bounds;
        try testing.expectEqual(zui.DrawList.Rect{ .x = pad, .y = top, .w = width - 2 * pad - gap - add.w, .h = field.h }, field);
        try testing.expectEqual(zui.DrawList.Rect{ .x = width - pad - add.w, .y = top, .w = 80 * size.scale, .h = field.h }, add);
        try testing.expectEqual(zui.DrawList.Rect{ .x = 0, .y = height - status.h, .w = width, .h = @round(zui.Theme.dark.text_sizes.caption * size.scale * 2) }, status);
        // The items: one under the other, the first a padding below the
        // field, the last above the status bar (the rest cut).
        var y = field.y + field.h + pad;
        var shown: usize = 0;
        for (ui.semantics) |n| if (n.role == .checkbox) {
            try testing.expectEqual(zui.DrawList.Rect{ .x = pad, .y = y, .w = width - 2 * pad, .h = field.h }, n.bounds);
            try testing.expect(n.bounds.y + n.bounds.h <= status.y);
            y += field.h + gap;
            shown += 1;
        };
        try testing.expect(shown > 0 and shown < 12);
    }

    // Too narrow for anything: nothing is less than empty.
    var w: zui.headless.Window = try .open(gpa, 20, 320, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    for (ui.semantics) |n| try testing.expect(n.bounds.w >= 0 and n.bounds.h >= 0);
}

test "todo: its window and tree as they were drawn, dark and light, more items than fit (the builder's bar, #848)" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = .{ .gpa = gpa };
    defer app.deinit();
    try app.draft.appendSlice(gpa, "Call the bank");
    for ([_][]const u8{ "Buy milk", "Write docs", "Water the plants", "Fix the bike", "Book the train", "Read a chapter", "Back up photos" }, 0..) |t, i| {
        try app.items.append(gpa, .{ .text = try gpa.dupe(u8, t), .done = i == 1 });
    }
    for ([_]zui.Theme{ .dark, .light }, [_][]const u8{ "todo", "todo_light" }) |theme, name| {
        ui.theme = theme;
        var w: zui.headless.Window = try .open(gpa, 480, 320, 1);
        defer w.close();
        try ui.run(testing.io, &w, &app, App.build);
        var path: [64]u8 = undefined;
        try zui.testing.golden.expectMatchesFile(w.bitmap(), try std.fmt.bufPrint(&path, "examples/testdata/golden/{s}.png", .{name}));
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try zui.semantics.write(ui.semantics, &out.writer);
        try zui.testing.golden.expectTextMatchesFile(out.written(), try std.fmt.bufPrint(&path, "examples/testdata/{s}.tree.txt", .{name}));
    }
}
