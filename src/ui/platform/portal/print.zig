// SPDX-License-Identifier: MIT

//! Printing through the Print portal: the desktop's own print dialog
//! (GTK's, KDE's), which also works in a sandbox. Two calls, each
//! answered by its Request's `Response`: `PreparePrint` shows the dialog
//! and answers with the user's settings, page setup and a token; the
//! app then draws its pages at that page size and sends them as a PDF
//! (an fd) to `Print` with the token, which prints them without asking
//! again. This part builds and is tested everywhere: what the app asks
//! (`Options`, `writePrepare`, `writePrint`) and what it hears back
//! (`readPrepared`, `Prepared`, `Printed`). The calls are in
//! `portal/Desktop.zig` (`preparePrint`, `printPdf`), as the FileChooser
//! portal's are.
//!
//! The answer is untrusted: anything with the portal's name could send
//! it. Only `settings` (`a{sv}`: GtkPrintSettings' keys, string values
//! only, at most `max_settings`, keys to `max_key` and values to
//! `max_value` bytes; others left out), `page-setup` (`a{sv}`: the paper's
//! size and margins in millimetres, its names, the orientation) and
//! `token` (`u`) are read. A page size that isn't one (NaN, 0, negative,
//! past `max_mm`) is A4; margins are held to 0..45% of their side; an
//! orientation it doesn't know is portrait. Orientations are GTK's
//! nicks ("reverse-landscape"), read with the enum's names too; a
//! `PPDName` is sent only when there is one.
//!
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Print.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Request.html;
//! GtkPrintSettings and GtkPageSetup's keys: https://docs.gtk.org/gtk4/class.PrintSettings.html.

const std = @import("std");
const wire = @import("../dbus/wire.zig");

/// The portal's interface.
pub const interface = "org.freedesktop.portal.Print";

/// Most settings an answer keeps; more are left out.
pub const max_settings = 64;
/// Longest setting key kept (bytes); a longer one is left out.
pub const max_key = 64;
/// Longest setting value (and page setup name) kept (bytes).
pub const max_value = 1024;
/// Largest paper side taken, in millimetres (10 m: past any roll).
pub const max_mm = 10_000;

/// How the page is turned on the paper (GtkPageOrientation's names).
pub const Orientation = enum {
    portrait,
    landscape,
    reverse_portrait,
    reverse_landscape,

    /// Its name as GTK writes it in a page setup (the enum's nick:
    /// "reverse-landscape").
    pub fn nick(o: Orientation) []const u8 {
        return switch (o) {
            .portrait => "portrait",
            .landscape => "landscape",
            .reverse_portrait => "reverse-portrait",
            .reverse_landscape => "reverse-landscape",
        };
    }

    /// GTK's nick, or the enum's name; null for anything else.
    pub fn parse(text: []const u8) ?Orientation {
        for (std.enums.values(Orientation)) |o| if (std.mem.eql(u8, text, o.nick()) or std.mem.eql(u8, text, @tagName(o))) return o;
        return null;
    }

    /// Whether the page is wider than the paper is: landscape either way.
    pub fn turned(o: Orientation) bool {
        return o == .landscape or o == .reverse_landscape;
    }
};

/// A size in pixels at 96 to the inch (`Frame.beginPage`'s).
pub const Size = struct { width: f32, height: f32 };

/// A rect in pixels at 96 to the inch.
pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

/// The paper and its margins, as the dialog's page setup says
/// (GtkPageSetup): sizes in millimetres, the paper's as it stands
/// (portrait), the margins on the page as turned. A4 by default.
/// Strings borrowed (an answer's: in its arena).
pub const PageSetup = struct {
    /// The paper's name ("iso_a4", "na_letter"), PWG 5101.1.
    name: []const u8 = "iso_a4",
    /// The PPD's name for it, when the printer has one.
    ppd_name: []const u8 = "",
    /// Its name as shown ("A4").
    display_name: []const u8 = "A4",
    width: f64 = 210,
    height: f64 = 297,
    margin_top: f64 = 6.35,
    margin_bottom: f64 = 6.35,
    margin_left: f64 = 6.35,
    margin_right: f64 = 6.35,
    orientation: Orientation = .portrait,

    /// The page's size in pixels at 96 to the inch, turned for
    /// landscape: what `Frame.beginPage` takes.
    pub fn pageSize(p: PageSetup) Size {
        const w = px(p.width);
        const h = px(p.height);
        return if (p.orientation.turned()) .{ .width = h, .height = w } else .{ .width = w, .height = h };
    }

    /// The part of the page inside the margins, in pixels at 96 to the
    /// inch, from the page's top left.
    pub fn printable(p: PageSetup) Rect {
        const page = p.pageSize();
        const x = px(p.margin_left);
        const y = px(p.margin_top);
        return .{ .x = x, .y = y, .w = @max(0, page.width - x - px(p.margin_right)), .h = @max(0, page.height - y - px(p.margin_bottom)) };
    }
};

/// Millimetres in pixels at 96 to the inch.
fn px(mm: f64) f32 {
    return @floatCast(mm * 96.0 / 25.4);
}

/// One print setting: a GtkPrintSettings key ("n-copies", "page-ranges",
/// "printer") and its value, as text.
pub const Setting = struct { key: []const u8, value: []const u8 };

/// What the print dialog shows (`Frame.print`). Strings borrowed, UTF-8
/// without NULs (else `InvalidOptions`).
pub const Options = struct {
    /// The job's title, shown in the dialog and the printer's queue.
    title: []const u8 = "",
    /// The label of its print button; empty: the desktop's.
    accept_label: []const u8 = "",
    /// Whether the dialog blocks the window it belongs to.
    modal: bool = true,
    /// What the user chose last time, to open the dialog on it. A
    /// `Frame.print_setups` entry lives in its frame's arena: keep one
    /// for later as a `Prepared.dupe` into memory of your own.
    last: ?*const Prepared = null,
};

/// How a print dialog went: the user chose to print, cancelled, or it
/// failed (no portal, the bus went away, an answer that can't be read).
pub const Result = enum { prepared, cancelled, failed };

/// One answer to `Frame.print` (`Frame.print_setups`): the id the call
/// returned, how it went and, prepared, what the user chose: the token
/// `Frame.printPages` passes on, the settings and the page setup.
pub const Prepared = struct {
    id: u32,
    result: Result,
    token: u32 = 0,
    settings: []const Setting = &.{},
    page_setup: PageSetup = .{},

    /// A deep copy in `arena`.
    pub fn dupe(p: Prepared, arena: std.mem.Allocator) error{OutOfMemory}!Prepared {
        var c = p;
        const s = try arena.alloc(Setting, p.settings.len);
        for (s, p.settings) |*to, from| to.* = .{ .key = try arena.dupe(u8, from.key), .value = try arena.dupe(u8, from.value) };
        c.settings = s;
        c.page_setup.name = try arena.dupe(u8, p.page_setup.name);
        c.page_setup.ppd_name = try arena.dupe(u8, p.page_setup.ppd_name);
        c.page_setup.display_name = try arena.dupe(u8, p.page_setup.display_name);
        return c;
    }
};

/// How sending pages to print went (`Frame.printed`): printed (handed to
/// the printer), cancelled (the dialog `Print` showed without a token),
/// or failed.
pub const Printed = struct {
    id: u32,
    result: enum { printed, cancelled, failed },
};

/// What printing fails with before anything is sent: an option that
/// isn't a D-Bus string, or no portal to ask (no session bus,
/// `Ui.connectDesktop` not called, a bus that can't pass fds, or not
/// Linux).
pub const Error = error{ OutOfMemory, InvalidOptions, NoPortal };

/// What reading an answer fails with: `NoToken` when it has no `token`.
pub const ReadError = wire.Error || error{ OutOfMemory, NoToken };

/// What `readPrepared` gives.
pub const Answer = struct {
    token: u32,
    settings: []const Setting = &.{},
    page_setup: PageSetup = .{},
};

/// Writes `PreparePrint`'s body (`ssa{sv}a{sv}a{sv}`): the parent window,
/// the title, the settings and page setup (`last`'s, else none), the
/// options (`modal`, `accept_label`). `Invalid` for a string that isn't a
/// D-Bus string.
pub fn writePrepare(w: *wire.Writer, parent_window: []const u8, options: Options) wire.Writer.Error!void {
    try w.string(parent_window);
    try w.string(options.title);
    const settings = try w.beginArray('{');
    if (options.last) |last| for (last.settings) |e| {
        try option(w, e.key, "s");
        try w.string(e.value);
    };
    try w.endArray(settings);
    const setup = try w.beginArray('{');
    if (options.last) |last| {
        const p = last.page_setup;
        for ([_][]const u8{ "Name", "PPDName", "DisplayName", "Orientation" }, [_][]const u8{ p.name, p.ppd_name, p.display_name, p.orientation.nick() }) |k, v| {
            // GTK takes a PPD's paper over the name when one is named.
            if (v.len == 0 and std.mem.eql(u8, k, "PPDName")) continue;
            try option(w, k, "s");
            try w.string(v);
        }
        for (mm_keys, [_]f64{ p.width, p.height, p.margin_top, p.margin_bottom, p.margin_left, p.margin_right }) |k, v| {
            try option(w, k, "d");
            try w.double(v);
        }
    }
    try w.endArray(setup);
    const opts = try w.beginArray('{');
    try option(w, "modal", "b");
    try w.boolean(options.modal);
    if (options.accept_label.len > 0) {
        try option(w, "accept_label", "s");
        try w.string(options.accept_label);
    }
    try pdfOnly(w);
    try w.endArray(opts);
}

/// The page setup's sizes, in `PageSetup`'s field order from `width`.
const mm_keys = [_][]const u8{ "Width", "Height", "MarginTop", "MarginBottom", "MarginLeft", "MarginRight" };

/// A dict entry's key and the variant's type; its value next.
fn option(w: *wire.Writer, key: []const u8, sig: []const u8) wire.Writer.Error!void {
    try w.structure();
    try w.string(key);
    try w.variant(sig);
}

/// Writes `Print`'s body (`ssha{sv}`): the parent window, the title, the
/// fd (the message's first), the options (`modal`, `token` when given).
pub fn writePrint(w: *wire.Writer, parent_window: []const u8, title: []const u8, token: ?u32, modal: bool) wire.Writer.Error!void {
    try w.string(parent_window);
    try w.string(title);
    try w.unixFd(0);
    const opts = try w.beginArray('{');
    try option(w, "modal", "b");
    try w.boolean(modal);
    if (token) |t| {
        try option(w, "token", "u");
        try w.uint32(t);
    }
    try pdfOnly(w);
    try w.endArray(opts);
}

/// `supported_output_file_formats` (v3; older portals ignore it): a
/// file printed to is the PDF we send, never PostScript or SVG.
fn pdfOnly(w: *wire.Writer) wire.Writer.Error!void {
    try option(w, "supported_output_file_formats", "as");
    const formats = try w.beginArray('s');
    try w.string("pdf");
    try w.endArray(formats);
}

/// What a `PreparePrint` `Response`'s results (`a{sv}`) say, strings
/// copied into `arena`. `Malformed` when they aren't `a{sv}`, `NoToken`
/// without a `token` of type `u`.
pub fn readPrepared(arena: std.mem.Allocator, results: *wire.Reader) ReadError!Answer {
    var dict = try results.array();
    if (!std.mem.eql(u8, dict.elem, "{sv}")) return error.Malformed;
    var token: ?u32 = null;
    var settings: []const Setting = &.{};
    var setup: PageSetup = .{};
    while (dict.peek() != null) {
        var e = try dict.structure();
        const key = try e.string();
        var v = try e.variant();
        if (std.mem.eql(u8, key, "token")) {
            if (std.mem.eql(u8, v.sig, "u")) token = try v.uint32();
        } else if (std.mem.eql(u8, key, "settings")) {
            if (std.mem.eql(u8, v.sig, "a{sv}")) settings = try readSettings(arena, &v);
        } else if (std.mem.eql(u8, key, "page-setup")) {
            if (std.mem.eql(u8, v.sig, "a{sv}")) setup = try readSetup(arena, &v);
        }
    }
    return .{ .token = token orelse return error.NoToken, .settings = settings, .page_setup = setup };
}

/// The string settings in `v` (`a{sv}`), within the bounds.
fn readSettings(arena: std.mem.Allocator, v: *wire.Reader) ReadError![]const Setting {
    var list: std.ArrayList(Setting) = .empty;
    var a = try v.array();
    while (a.peek() != null) {
        var e = try a.structure();
        const key = try e.string();
        var value = try e.variant();
        if (!std.mem.eql(u8, value.sig, "s")) continue;
        const text = try value.string();
        if (list.items.len == max_settings or key.len > max_key or text.len > max_value) continue;
        try list.append(arena, .{ .key = try arena.dupe(u8, key), .value = try arena.dupe(u8, text) });
    }
    return list.items;
}

/// The page setup in `v` (`a{sv}`): A4 for a size that isn't one,
/// margins held to 0..45% of their side.
fn readSetup(arena: std.mem.Allocator, v: *wire.Reader) ReadError!PageSetup {
    var p: PageSetup = .{};
    var mm: [6]?f64 = @splat(null);
    var a = try v.array();
    while (a.peek() != null) {
        var e = try a.structure();
        const key = try e.string();
        var value = try e.variant();
        if (std.mem.eql(u8, value.sig, "d")) {
            const d = try value.double();
            for (mm_keys, &mm) |k, *m| if (std.mem.eql(u8, key, k)) {
                m.* = d;
            };
        } else if (std.mem.eql(u8, value.sig, "s")) {
            const text = try value.string();
            if (text.len > max_value) continue;
            if (std.mem.eql(u8, key, "Orientation")) {
                p.orientation = Orientation.parse(text) orelse .portrait;
            } else for ([_][]const u8{ "Name", "PPDName", "DisplayName" }, [_]*[]const u8{ &p.name, &p.ppd_name, &p.display_name }) |k, to| {
                if (std.mem.eql(u8, key, k)) to.* = try arena.dupe(u8, text);
            }
        }
    }
    const side = struct {
        fn ok(d: ?f64) bool {
            const x = d orelse return false;
            return std.math.isFinite(x) and x > 0 and x <= max_mm;
        }
    };
    if (side.ok(mm[0]) and side.ok(mm[1])) {
        p.width = mm[0].?;
        p.height = mm[1].?;
    } else {
        const a4: PageSetup = .{};
        p.width = a4.width;
        p.height = a4.height;
        p.name = a4.name;
        p.display_name = a4.display_name;
        p.ppd_name = "";
    }
    const page = if (p.orientation.turned()) [2]f64{ p.height, p.width } else [2]f64{ p.width, p.height };
    // Top and bottom on the page's height, left and right on its width.
    const of = [4]f64{ page[1], page[1], page[0], page[0] };
    for ([_]*f64{ &p.margin_top, &p.margin_bottom, &p.margin_left, &p.margin_right }, mm[2..], of) |to, m, s| {
        const x = m orelse to.*;
        to.* = if (std.math.isFinite(x) and x > 0) @min(x, s * 0.45) else 0;
    }
    return p;
}

const testing = std.testing;

/// A `PreparePrint` answer's results: `settings` (string values, but one
/// `u`), `page-setup` with `ps`, `token` unless null, and a key ignored.
fn answer(buf: *std.ArrayList(u8), settings: []const Setting, ps: PageSetup, orientation: []const u8, token: ?u32) !wire.Reader {
    var w: wire.Writer = .init(testing.allocator, buf);
    const a = try w.beginArray('{');
    try w.structure();
    try w.string("other");
    try w.variant("s");
    try w.string("ignored");
    try w.structure();
    try w.string("settings");
    try w.variant("a{sv}");
    const s = try w.beginArray('{');
    for (settings) |e| {
        try w.structure();
        try w.string(e.key);
        try w.variant("s");
        try w.string(e.value);
    }
    try w.structure();
    try w.string("resolution");
    try w.variant("u");
    try w.uint32(300);
    try w.endArray(s);
    try w.structure();
    try w.string("page-setup");
    try w.variant("a{sv}");
    const p = try w.beginArray('{');
    for ([_][]const u8{ "Name", "PPDName", "DisplayName", "Orientation" }, [_][]const u8{ ps.name, ps.ppd_name, ps.display_name, orientation }) |k, v| {
        try w.structure();
        try w.string(k);
        try w.variant("s");
        try w.string(v);
    }
    for ([_][]const u8{ "Width", "Height", "MarginTop", "MarginBottom", "MarginLeft", "MarginRight" }, [_]f64{ ps.width, ps.height, ps.margin_top, ps.margin_bottom, ps.margin_left, ps.margin_right }) |k, v| {
        try w.structure();
        try w.string(k);
        try w.variant("d");
        try w.double(v);
    }
    try w.endArray(p);
    if (token) |t| {
        try w.structure();
        try w.string("token");
        try w.variant("u");
        try w.uint32(t);
    }
    try w.endArray(a);
    return .init(buf.items, "a{sv}", .little);
}

const letter: PageSetup = .{ .name = "na_letter", .ppd_name = "Letter", .display_name = "US Letter", .width = 215.9, .height = 279.4, .margin_top = 10, .margin_bottom = 12, .margin_left = 8, .margin_right = 9, .orientation = .landscape };

test "#812: the answer's settings, page setup and token are read; values that aren't strings left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var r = try answer(&buf, &.{ .{ .key = "n-copies", .value = "2" }, .{ .key = "printer", .value = "Office" } }, letter, "landscape", 7);
    const got = try readPrepared(arena_state.allocator(), &r);
    try testing.expectEqual(7, got.token);
    try testing.expectEqual(2, got.settings.len);
    try testing.expectEqualStrings("n-copies", got.settings[0].key);
    try testing.expectEqualStrings("2", got.settings[0].value);
    try testing.expectEqualStrings("Office", got.settings[1].value);
    try testing.expectEqualStrings("na_letter", got.page_setup.name);
    try testing.expectEqualStrings("Letter", got.page_setup.ppd_name);
    try testing.expectEqualStrings("US Letter", got.page_setup.display_name);
    try testing.expectEqual(215.9, got.page_setup.width);
    try testing.expectEqual(279.4, got.page_setup.height);
    try testing.expectEqual(10, got.page_setup.margin_top);
    try testing.expectEqual(12, got.page_setup.margin_bottom);
    try testing.expectEqual(8, got.page_setup.margin_left);
    try testing.expectEqual(9, got.page_setup.margin_right);
    try testing.expectEqual(.landscape, got.page_setup.orientation);
    // Copied: the message may go.
    @memset(buf.items, 0);
    try testing.expectEqualStrings("Office", got.settings[1].value);
}

test "#812: hostile page setups: sizes that aren't A4, margins held, an unknown orientation portrait" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const bad = [_]f64{ std.math.nan(f64), 0, -1, max_mm + 1, std.math.inf(f64) };
    for (bad) |v| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        var ps = letter;
        ps.width = v;
        var r = try answer(&buf, &.{}, ps, "sideways", 1);
        const got = try readPrepared(arena_state.allocator(), &r);
        try testing.expectEqual(210, got.page_setup.width);
        try testing.expectEqual(297, got.page_setup.height);
        try testing.expectEqual(.portrait, got.page_setup.orientation);
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var ps = letter;
    ps.margin_top = 1000;
    ps.margin_left = -3;
    ps.margin_right = std.math.nan(f64);
    // Turned: the page is as high as the paper is wide.
    var r = try answer(&buf, &.{}, ps, "reverse-landscape", 1);
    const got = try readPrepared(arena_state.allocator(), &r);
    try testing.expectApproxEqAbs(215.9 * 0.45, got.page_setup.margin_top, 1e-9);
    try testing.expectEqual(0, got.page_setup.margin_left);
    try testing.expectEqual(0, got.page_setup.margin_right);
    try testing.expectEqual(.reverse_landscape, got.page_setup.orientation);
}

test "#812: GTK's orientation nicks are read (hyphens, and the enum's names too) and written as GTK spells them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ "portrait", "landscape", "reverse-portrait", "reverse-landscape" }, [_]Orientation{ .portrait, .landscape, .reverse_portrait, .reverse_landscape }) |text, o| {
        for ([_][]const u8{ text, @tagName(o) }) |spelled| {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(testing.allocator);
            var r = try answer(&buf, &.{}, letter, spelled, 1);
            try testing.expectEqual(o, (try readPrepared(arena_state.allocator(), &r)).page_setup.orientation);
        }
        var ps = letter;
        ps.orientation = o;
        const last: Prepared = .{ .id = 1, .result = .prepared, .page_setup = ps };
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &buf);
        try writePrepare(&w, "", .{ .last = &last });
        var r: wire.Reader = .init(buf.items, "ssa{sv}a{sv}a{sv}", .little);
        _ = try r.string();
        _ = try r.string();
        _ = try r.array();
        var p = try r.array();
        var got: ?[]const u8 = null;
        while (p.peek() != null) {
            var pe = try p.structure();
            const k = try pe.string();
            var pv = try pe.variant();
            if (std.mem.eql(u8, k, "Orientation")) got = try pv.string();
        }
        try testing.expectEqualStrings(text, got.?);
    }
}

test "#812: PPDName sent only when the page setup has one (GTK takes a PPD paper when it's there)" {
    for ([_][]const u8{ "", "Letter" }) |ppd| {
        var ps = letter;
        ps.ppd_name = ppd;
        const last: Prepared = .{ .id = 1, .result = .prepared, .page_setup = ps };
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &buf);
        try writePrepare(&w, "", .{ .last = &last });
        var r: wire.Reader = .init(buf.items, "ssa{sv}a{sv}a{sv}", .little);
        _ = try r.string();
        _ = try r.string();
        _ = try r.array();
        var p = try r.array();
        var seen = false;
        while (p.peek() != null) {
            var pe = try p.structure();
            const k = try pe.string();
            var pv = try pe.variant();
            if (std.mem.eql(u8, k, "PPDName")) {
                seen = true;
                try testing.expectEqualStrings(ppd, try pv.string());
            }
        }
        try testing.expectEqual(ppd.len > 0, seen);
    }
}

test "#812: no token is NoToken, not a{sv} Malformed; long keys and values and settings past the most left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var r = try answer(&buf, &.{}, .{}, "portrait", null);
    try testing.expectError(error.NoToken, readPrepared(arena, &r));
    r = .init(&.{ 0, 0, 0, 0 }, "as", .little);
    try testing.expectError(error.Malformed, readPrepared(arena, &r));
    var many: [max_settings + 5]Setting = undefined;
    var names: [max_settings + 5][8]u8 = undefined;
    for (&many, &names, 0..) |*s, *n, i| s.* = .{ .key = try std.fmt.bufPrint(n, "k{d}", .{i}), .value = "v" };
    const long_key: [max_key + 1]u8 = @splat('k');
    const long_value: [max_value + 1]u8 = @splat('v');
    many[0] = .{ .key = &long_key, .value = "v" };
    many[1] = .{ .key = "k", .value = &long_value };
    buf.clearRetainingCapacity();
    r = try answer(&buf, &many, .{}, "portrait", 3);
    const got = try readPrepared(arena, &r);
    try testing.expectEqual(max_settings, got.settings.len);
    try testing.expectEqualStrings("k2", got.settings[0].key);
}

test "#812: every prefix and byte flip of an answer is an error or an answer, never a panic; out of memory leaks nothing" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    _ = try answer(&buf, &.{.{ .key = "n-copies", .value = "2" }}, letter, "landscape", 9);
    for (0..buf.items.len) |n| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var r: wire.Reader = .init(buf.items[0..n], "a{sv}", .little);
        if (readPrepared(arena_state.allocator(), &r)) |_| return error.TestUnexpectedResult else |_| {}
    }
    const copy = try testing.allocator.dupe(u8, buf.items);
    defer testing.allocator.free(copy);
    for (0..copy.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        copy[i] ^= x;
        defer copy[i] ^= x;
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var r: wire.Reader = .init(copy, "a{sv}", .little);
        if (readPrepared(arena_state.allocator(), &r)) |got| {
            const s = got.page_setup.pageSize();
            try testing.expect(s.width > 0 and s.height > 0);
        } else |_| {}
    };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn read(gpa: std.mem.Allocator, bytes: []const u8) !void {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            var r: wire.Reader = .init(bytes, "a{sv}", .little);
            _ = try readPrepared(arena_state.allocator(), &r);
        }
    }.read, .{buf.items});
}

test "#812: A4 is 793.7 by 1122.5 pixels at 96 to the inch, turned for landscape; printable inside the margins" {
    const a4: PageSetup = .{};
    try testing.expectApproxEqAbs(793.7, a4.pageSize().width, 0.05);
    try testing.expectApproxEqAbs(1122.5, a4.pageSize().height, 0.05);
    var turned = a4;
    turned.orientation = .landscape;
    try testing.expectApproxEqAbs(1122.5, turned.pageSize().width, 0.05);
    try testing.expectApproxEqAbs(793.7, turned.pageSize().height, 0.05);
    const p = letter.printable();
    const mm = 96.0 / 25.4;
    try testing.expectApproxEqAbs(8 * mm, p.x, 1e-3);
    try testing.expectApproxEqAbs(10 * mm, p.y, 1e-3);
    try testing.expectApproxEqAbs((279.4 - 8 - 9) * mm, p.w, 1e-3);
    try testing.expectApproxEqAbs((215.9 - 10 - 12) * mm, p.h, 1e-3);
}

test "#812: PreparePrint's body: parent, title, the last answer's settings and page setup, modal and the accept label" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const last: Prepared = .{ .id = 1, .result = .prepared, .token = 4, .settings = &.{.{ .key = "n-copies", .value = "3" }}, .page_setup = letter };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &buf);
    try writePrepare(&w, "wayland:abc", .{ .title = "Report", .accept_label = "_Print", .modal = false, .last = &last });
    var r: wire.Reader = .init(buf.items, "ssa{sv}a{sv}a{sv}", .little);
    try testing.expectEqualStrings("wayland:abc", try r.string());
    try testing.expectEqualStrings("Report", try r.string());
    // The settings and page setup read back as an answer would be.
    var s = try r.array();
    var e = try s.structure();
    try testing.expectEqualStrings("n-copies", try e.string());
    var v = try e.variant();
    try testing.expectEqualStrings("3", try v.string());
    try testing.expect(s.peek() == null);
    var p = try r.array();
    var seen: usize = 0;
    while (p.peek() != null) {
        var pe = try p.structure();
        const k = try pe.string();
        var pv = try pe.variant();
        if (std.mem.eql(u8, k, "Width")) try testing.expectEqual(215.9, try pv.double());
        if (std.mem.eql(u8, k, "Orientation")) try testing.expectEqualStrings("landscape", try pv.string());
        if (std.mem.eql(u8, k, "Name")) try testing.expectEqualStrings("na_letter", try pv.string());
        seen += 1;
    }
    try testing.expectEqual(10, seen);
    var o = try r.array();
    var got_modal: ?bool = null;
    var label: []const u8 = "";
    var formats = false;
    while (o.peek() != null) {
        var oe = try o.structure();
        const k = try oe.string();
        var ov = try oe.variant();
        if (std.mem.eql(u8, k, "modal")) got_modal = try ov.boolean();
        if (std.mem.eql(u8, k, "accept_label")) label = try ov.string();
        if (std.mem.eql(u8, k, "supported_output_file_formats")) formats = try onlyPdf(&ov);
    }
    try testing.expectEqual(false, got_modal.?);
    try testing.expectEqualStrings("_Print", label);
    try testing.expect(formats); // print to file: PDF, what we send
    // No last answer: empty settings and page setup.
    buf.clearRetainingCapacity();
    w = .init(testing.allocator, &buf);
    try writePrepare(&w, "", .{});
    r = .init(buf.items, "ssa{sv}a{sv}a{sv}", .little);
    _ = try r.string();
    try testing.expectEqualStrings("", try r.string());
    s = try r.array();
    try testing.expect(s.peek() == null);
    p = try r.array();
    try testing.expect(p.peek() == null);
}

test "#812: strings that aren't D-Bus strings are Invalid" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &buf);
    try testing.expectError(error.Invalid, writePrepare(&w, "", .{ .title = "a\x00b" }));
    try testing.expectError(error.Invalid, writePrepare(&w, "", .{ .accept_label = "\xff" }));
    try testing.expectError(error.Invalid, writePrint(&w, "", "a\x00b", null, true));
}

test "#812: Print's body: parent, title, the fd, modal and the token when there is one" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &buf);
    try writePrint(&w, "x11:4a", "Report", 42, true);
    var r: wire.Reader = .init(buf.items, "ssha{sv}", .little);
    try testing.expectEqualStrings("x11:4a", try r.string());
    try testing.expectEqualStrings("Report", try r.string());
    try testing.expectEqual(0, try r.unixFd());
    var o = try r.array();
    var token: ?u32 = null;
    var modal: ?bool = null;
    while (o.peek() != null) {
        var e = try o.structure();
        const k = try e.string();
        var v = try e.variant();
        if (std.mem.eql(u8, k, "token")) token = try v.uint32();
        if (std.mem.eql(u8, k, "modal")) modal = try v.boolean();
        if (std.mem.eql(u8, k, "supported_output_file_formats")) try testing.expect(try onlyPdf(&v));
    }
    try testing.expectEqual(42, token.?);
    try testing.expectEqual(true, modal.?);
    buf.clearRetainingCapacity();
    w = .init(testing.allocator, &buf);
    try writePrint(&w, "", "", null, false);
    r = .init(buf.items, "ssha{sv}", .little);
    _ = try r.string();
    _ = try r.string();
    _ = try r.unixFd();
    o = try r.array();
    var e = try o.structure();
    try testing.expectEqualStrings("modal", try e.string());
    var mv = try e.variant();
    _ = try mv.boolean();
    // Without a token too: the dialog it shows prints to PDF files only.
    e = try o.structure();
    try testing.expectEqualStrings("supported_output_file_formats", try e.string());
    var fv = try e.variant();
    try testing.expect(try onlyPdf(&fv));
    try testing.expect(o.peek() == null);
}

/// Whether `v` is the `as` ["pdf"].
fn onlyPdf(v: *wire.Reader) !bool {
    if (!std.mem.eql(u8, v.sig, "as")) return false;
    var a = try v.array();
    if (!std.mem.eql(u8, try a.string(), "pdf")) return false;
    return a.peek() == null;
}

test "#812: a Prepared's copy is its own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var key = "printer".*;
    var name = "na_letter".*;
    var ps = letter;
    ps.name = &name;
    const p: Prepared = .{ .id = 1, .result = .prepared, .token = 2, .settings = &.{.{ .key = &key, .value = "x" }}, .page_setup = ps };
    const c = try p.dupe(arena_state.allocator());
    key[0] = 'X';
    name[0] = 'X';
    try testing.expectEqualStrings("printer", c.settings[0].key);
    try testing.expectEqualStrings("na_letter", c.page_setup.name);
    try testing.expectEqual(2, c.token);
}
