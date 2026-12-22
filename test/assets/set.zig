// SPDX-License-Identifier: MIT

//! #881: `assetSet` run on a folder of the media fixtures
//! (src/ui/media/testdata/ico): each file a declaration, its kind as
//! sniffed, its bytes the file's, registered whole by `addEmbedded`.

const std = @import("std");
const zui = @import("zui");
const set = @import("assets");

test "#881: an asset set from a folder: every file, by name, its kind and bytes" {
    try std.testing.expectEqual(zui.media.Kind.png, set.bmp16.kind);
    try std.testing.expectEqual(zui.media.Kind.ico, set.png.kind);
    try std.testing.expectEqualStrings("bmp48", set.bmp48.name);
    var n: usize = 0;
    inline for (comptime std.meta.declarations(set)) |d| {
        if (@TypeOf(@field(set, d)) == zui.media.Embedded) n += 1;
    }
    // png48.png and png.ico share no name; bmp.ico is `bmp`.
    try std.testing.expectEqual(6, n);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    try ui.assets.addEmbedded(set);
    try std.testing.expectEqual(zui.media.Media.Size{ .w = 16, .h = 16 }, ui.assets.get("bmp16", 1, 0).ready.size());
}

const App = struct {
    states: [8]std.meta.Tag(zui.Assets.Asset) = undefined,
    n: usize = 0,
    fn build(app: *App, f: *zui.Ui.Frame) !void {
        const a = f.asset("bmp16");
        if (app.n < app.states.len) {
            app.states[app.n] = a;
            app.n += 1;
        }
        if (a == .ready) {
            const img = a.ready.value.image;
            try zui.widgets.image(f, .{ .x = 0, .y = 0, .w = 16, .h = 16 }, .{ .pixels = img.pixels, .width = img.width, .height = img.height }, .{});
        }
    }
};

test "#881: a built-in picture shown in a window" {
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    try ui.assets.addEmbedded(set);
    var w: zui.headless.Window = try .open(std.testing.allocator, 32, 16, 1);
    defer w.close();
    var app: App = .{};
    w.advance(1000); // frames for a second: the first loading, a later one ready
    try ui.run(std.testing.io, &w, &app, App.build);
    try std.testing.expectEqual(.loading, app.states[0]);
    try std.testing.expectEqual(.ready, app.states[app.n - 1]);
    const bg = w.bitmap().get(31, 8);
    var drawn: usize = 0;
    for (0..16) |y| for (0..16) |x| {
        if (w.bitmap().get(@intCast(x), @intCast(y)) != bg) drawn += 1;
    };
    try std.testing.expect(drawn > 100);
}
