// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The about dialog: what an app is, who made it and under what terms,
//! after libadwaita's `AdwAboutDialog`.
//!
//!     const r = try zui.widgets.aboutDialog(f, @src(), &app.about_open, .{
//!         .name = "Swala",
//!         .icon = zui.icons.lucide.code,
//!         .version = "0.3.0",
//!         .developer = "Ada Lovelace",
//!         .website = "https://example.org",
//!         .copyright = "© 2026 Ada Lovelace",
//!         .license = "MPL-2.0",
//!         .license_text = mpl_text,
//!         .developers = &.{ "Ada Lovelace", "Charles Babbage" },
//!         .release_notes = "Faster start-up.",
//!     }, .{});
//!     if (r.website) _ = f.openUri(website) catch {};
//!
//! Its main page is the app's icon, name, developer and version, then a
//! group of rows (`preferences.zig`): the website (a link the app opens,
//! as a rich label's followed links are: `AboutResult.website`), and
//! What's New, Credits and Legal, each leading to a page, those with
//! nothing to show left out. A page has a back button over its content;
//! the focus goes to it, and back on the row the page came from.
//!
//! Pages:
//! - Credits: a group per kind (developers, designers, artists,
//!   translators), a row per name;
//! - Legal: the app's copyright and license (its name and text), then
//!   zui's own third-party notices (`notices`: the Unicode data, Lucide's
//!   icons, X11's keysyms, the bundled fonts' OFL), embedded at compile
//!   time from the files `build.zig` gathers as the named path
//!   `licenses`: an app showing this dialog ships them in its binary;
//! - What's New: the release notes, as text.
//! A page taller than the dialog scrolls (wheel, bar); a control the
//! focus comes to (Tab, Shift+Tab) is scrolled into view.
//!
//! libadwaita slides sub-pages in on a navigation view; here a page
//! replaces the main one at once, a stack of two levels.
//!
//! Spec: https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.AboutDialog.html
// ponytail: credits are names, without links or e-mail addresses
// (`AdwAboutDialog` parses "Name url" and "Name <mail>"); add a rich
// label per row when an app needs them.
// ponytail: the app's icon is a vector `Icon`, not an icon theme's name:
// zui has no icon theme lookup yet (`icons.fromSvg` loads one).
// ponytail: wrapped text (the license, notices, release notes) is laid
// out whole each frame, though most of it is scrolled out; cache it by
// width if long licenses show in profiles.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const Icon = @import("../icons/icons.zig").Icon;
const lucide = @import("../icons/lucide.zig");
const measure = @import("../text/measure.zig");
const Scroll = @import("../core/scroll.zig").Scroll;
const label = @import("label.zig");
const icon_mod = @import("icon.zig");
const button = @import("button.zig");
const dialog = @import("dialog.zig");
const common = @import("common.zig");
const preferences = @import("preferences.zig");

/// What the about dialog says of an app. Strings are borrowed for the
/// call.
pub const About = struct {
    /// The app's name, shown as a title.
    name: []const u8,
    /// Drawn above the name, 64 logical pixels.
    icon: ?Icon = null,
    version: []const u8 = "",
    /// Who makes it: a person or an organization.
    developer: []const u8 = "",
    /// Its website: a row the app opens (`AboutResult.website`); empty
    /// for none.
    website: []const u8 = "",
    /// "© 2026 Ada Lovelace", on the legal page.
    copyright: []const u8 = "",
    /// The license's name ("MPL-2.0"), and its text, on the legal page.
    license: []const u8 = "",
    license_text: []const u8 = "",
    /// Names in the credits, by kind; an empty kind isn't shown.
    developers: []const []const u8 = &.{},
    designers: []const []const u8 = &.{},
    artists: []const []const u8 = &.{},
    translators: []const []const u8 = &.{},
    /// What changed in this version, on the What's New page; empty for
    /// none.
    release_notes: []const u8 = "",
};

/// How the about dialog is built.
pub const AboutOptions = struct {
    /// Tells apart about dialogs built by the same call (in a loop).
    key: u64 = 0,
    /// zui's own notices on the legal page (`notices`). Off only for an
    /// app that shows them elsewhere: they must reach its users.
    notices: bool = true,
};

/// What happened in the about dialog this frame.
pub const AboutResult = struct {
    /// The website row was activated: open `About.website`
    /// (`Frame.openUri`).
    website: bool = false,
};

/// A third-party notice: what it covers, and its text.
pub const Notice = struct {
    name: []const u8,
    text: []const u8,
};

/// zui's third-party notices, as the named path `licenses` gives them to
/// install (licenses/README.md): what zui compiles into an app.
pub const notices = [_]Notice{
    .{ .name = "Unicode data", .text = @embedFile("notice/unicode.txt") },
    .{ .name = "Lucide icons", .text = @embedFile("notice/lucide.txt") },
    .{ .name = "X11 keysyms", .text = @embedFile("notice/x11-keysyms.txt") },
    .{ .name = "Inter", .text = @embedFile("notice/Inter-OFL.txt") },
    .{ .name = "JetBrains Mono", .text = @embedFile("notice/JetBrainsMono-OFL.txt") },
};

/// A page of the dialog.
const Page = enum { main, notes, credits, legal };

/// Kept per about dialog.
const State = struct {
    page: Page = .main,
    /// The page shown last frame: the scroll starts over on another.
    shown: Page = .main,
    /// The focus goes to the back button, or back on the row of `from`.
    refocus: bool = false,
    from: Page = .main,
    /// The main page's rows' ids, by the page each leads to.
    rows: [4]Id = @splat(.none),
    /// The page's height last frame (pixels): how far it scrolls.
    content_h: f32 = 0,
    /// Shown last frame.
    was_open: bool = false,
    /// The widget focused last frame: one newly focused is scrolled
    /// into view.
    focused: Id = .none,
};

/// While `open.*`, the about dialog for `about`, modal; Escape or its
/// close button closes it (`open` false). Opened again, it starts on its
/// main page.
pub fn aboutDialog(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, open: *bool, about: About, opts: AboutOptions) !AboutResult {
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    // Opened (again): on its main page.
    if (!open.* or !st.was_open) st.* = .{};
    var res: AboutResult = .{};
    try f.pushId(id);
    defer f.popId();
    const s = f.scale;
    const title = try std.fmt.allocPrint(f.arena, "About {s}", .{about.name});
    const in = try dialog.beginDialog(f, @src(), open, @round(dialog_w * s), @round(dialog_h * s), .{ .label = title }) orelse return res;
    const bar_h = common.controlHeight(f);
    const gap = @round(f.theme.spacing.md * s);

    // The bar: back (on a page) and close buttons, the page's title.
    const page = st.page;
    if (try button.iconButton(f, @src(), .{ .x = in.x + in.w - bar_h, .y = in.y, .w = bar_h, .h = bar_h }, lucide.x, "Close", .{})) open.* = false;
    if (page != .main) {
        const back_src = @src();
        if (st.refocus) {
            st.refocus = false;
            f.focus(f.id(back_src, 0));
        }
        if (try button.iconButton(f, back_src, .{ .x = in.x, .y = in.y, .w = bar_h, .h = bar_h }, lucide.chevron_left, "Back", .{})) {
            st.page = .main;
            st.refocus = true;
        }
        try label.label(f, .{ .x = in.x + bar_h, .y = in.y, .w = @max(0, in.w - 2 * bar_h), .h = bar_h }, pageTitle(page), .{ .@"align" = .center });
    }

    // The page, scrolled in the room under the bar.
    const view: Rect = .{ .x = in.x, .y = in.y + bar_h + gap, .w = in.w, .h = @max(0, in.h - bar_h - gap) };
    const bar = @round(8 * s);
    const sid = f.id(@src(), 0);
    const sc = try f.state(Scroll, sid);
    if (st.shown != page) {
        sc.* = .{};
        st.content_h = 0;
    }
    st.shown = page;
    const bounds: Scroll.Bounds = .{ .hit = view, .view = view, .content_w = view.w, .content_h = st.content_h, .step = 3 * lineHeight(f, f.theme.text.body), .bar = bar };
    try sc.update(f, sid, bounds);
    const regions = if (f.input) |inp| inp.next.items.len else 0;
    try sc.begin(f, view);
    const at: Rect = .{ .x = view.x, .y = view.y - @as(f32, @floatCast(sc.y)), .w = @max(0, view.w - bar), .h = 0 };
    st.content_h = switch (page) {
        .main => try mainPage(f, st, at, about, opts, &res),
        .credits => try creditsPage(f, at, about),
        .legal => try legalPage(f, at, about, opts),
        .notes => try textSection(f, at, if (about.version.len > 0) try std.fmt.allocPrint(f.arena, "Version {s}", .{about.version}) else "What's New", about.release_notes),
    };
    try sc.end(f);
    // What's scrolled out takes no pointer: input isn't clipped with
    // drawing. It stays a Tab stop, and a control the focus comes to
    // (Tab, Shift+Tab, Back) is scrolled into view, from the next frame.
    if (f.input) |inp| {
        for (inp.next.items[@min(regions, inp.next.items.len)..]) |*r| {
            if (r.id == inp.focused and r.id != st.focused) {
                const top: f64 = r.rect.y - view.y;
                const below: f64 = r.rect.y + r.rect.h - (view.y + view.h);
                const y = if (top < 0) sc.y + top else if (below > 0) sc.y + @min(below, top) else sc.y;
                if (y != sc.y) {
                    sc.y = std.math.clamp(y, 0, @max(0, st.content_h - view.h));
                    f.redraw = true;
                }
            }
            r.rect = cut(r.rect, view);
        }
        st.focused = inp.focused;
    }
    try sc.bars(f, sid, bounds, f.theme.scrollbar());
    try dialog.endDialog(f);
    st.was_open = open.*;
    return res;
}

/// The dialog's size, logical pixels (within the window).
const dialog_w = 360;
const dialog_h = 540;
/// The app's icon, logical pixels.
const icon_size = 64;

fn pageTitle(p: Page) []const u8 {
    return switch (p) {
        .main => "",
        .notes => "What's New",
        .credits => "Credits",
        .legal => "Legal",
    };
}

/// The main page at `at`'s top-left, as wide: icon, name, developer,
/// version, then the rows. Returns its height (pixels).
fn mainPage(f: *Ui.Frame, st: *State, at: Rect, about: About, opts: AboutOptions, res: *AboutResult) !f32 {
    const s = f.scale;
    const c = f.theme.colors;
    const gap = @round(f.theme.spacing.md * s);
    // Back from a page: the focus on the row that led there, known from
    // the last frame that built them.
    if (st.refocus) {
        st.refocus = false;
        f.focus(st.rows[@backingInt(st.from)]);
    }
    var y = at.y;
    if (about.icon) |ic| {
        const side = @round(icon_size * s);
        try icon_mod.icon(f, .{ .x = @round(at.x + (at.w - side) / 2), .y = y, .w = side, .h = side }, ic, .{ .size = icon_size });
        y += side + gap;
    }
    const title_h = lineHeight(f, f.theme.text.title);
    try label.label(f, .{ .x = at.x, .y = y, .w = at.w, .h = title_h }, about.name, .{ .size = f.theme.text.title, .@"align" = .center });
    y += title_h;
    const body_h = lineHeight(f, f.theme.text.body);
    if (about.developer.len > 0) {
        try label.label(f, .{ .x = at.x, .y = y, .w = at.w, .h = body_h }, about.developer, .{ .color = c.text_muted, .@"align" = .center });
        y += body_h;
    }
    if (about.version.len > 0) {
        // A pill in the accent, as `AdwAboutDialog`'s version.
        y += gap;
        const pad = @round(f.theme.spacing.md * s);
        const tw = if (f.faces.len > 0) @ceil(measure.width(f.faces, about.version, f.theme.text.body * s)) else 0;
        const w = @min(tw + 2 * pad, at.w);
        const pill: Rect = .{ .x = @round(at.x + (at.w - w) / 2), .y = y, .w = w, .h = body_h + 2 * @round(f.theme.spacing.xs * s) };
        try f.add(.{ .border = .{ .rect = pill, .color = c.accent, .width = @max(1, @round(s)), .radius = .all(pill.h / 2) } });
        try label.label(f, pill, about.version, .{ .color = c.accent, .@"align" = .center });
        y += pill.h;
    }
    y += 2 * gap;

    const credits = about.developers.len + about.designers.len + about.artists.len + about.translators.len > 0;
    const legal = about.copyright.len > 0 or about.license.len > 0 or about.license_text.len > 0 or opts.notices;
    var g = try preferences.beginPreferencesGroup(f, @src(), .{ .x = at.x, .y = y, .w = at.w, .h = 0 }, "", "", .{});
    if (about.website.len > 0 and try g.actionRow(@src(), "Website", .{ .end_icon = lucide.external_link })) res.website = true;
    const leads = [_]struct { Page, []const u8, bool }{
        .{ .notes, "What's New", about.release_notes.len > 0 },
        .{ .credits, "Credits", credits },
        .{ .legal, "Legal", legal },
    };
    for (leads) |lead| if (lead[2]) {
        const go = try g.actionRow(@src(), lead[1], .{ .key = @backingInt(lead[0]), .end_icon = lucide.chevron_right });
        st.rows[@backingInt(lead[0])] = g.last;
        if (go) {
            st.page = lead[0];
            st.from = lead[0];
            st.refocus = true;
        }
    };
    y += try g.end();
    return y - at.y;
}

/// The credits: a group per kind, a row per name. Returns its height.
fn creditsPage(f: *Ui.Frame, at: Rect, about: About) !f32 {
    const gap = @round(f.theme.spacing.xl * f.scale);
    const kinds = [_]struct { []const u8, []const []const u8 }{
        .{ "Developers", about.developers },
        .{ "Designers", about.designers },
        .{ "Artists", about.artists },
        .{ "Translators", about.translators },
    };
    var y = at.y;
    for (kinds, 0..) |kind, k| if (kind[1].len > 0) {
        if (y > at.y) y += gap;
        var g = try preferences.beginPreferencesGroup(f, @src(), .{ .x = at.x, .y = y, .w = at.w, .h = 0 }, kind[0], "", .{ .key = k });
        for (kind[1], 0..) |name, i| _ = try g.actionRow(@src(), name, .{ .key = i, .activatable = false });
        y += try g.end();
    };
    return y - at.y;
}

/// The app's copyright and license, then zui's notices. Returns its
/// height.
fn legalPage(f: *Ui.Frame, at: Rect, about: About, opts: AboutOptions) !f32 {
    const gap = @round(f.theme.spacing.xl * f.scale);
    var y = at.y;
    var parts: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ about.copyright, about.license, about.license_text }) |p| if (p.len > 0) try parts.append(f.arena, p);
    if (parts.items.len > 0) {
        y += try textSection(f, .{ .x = at.x, .y = y, .w = at.w, .h = 0 }, about.name, try std.mem.join(f.arena, "\n\n", parts.items));
        y += gap;
    }
    if (opts.notices) {
        const intro = "Built with zui, which includes:";
        const h = lineHeight(f, f.theme.text.body);
        try label.label(f, .{ .x = at.x, .y = y, .w = at.w, .h = h }, intro, .{ .color = f.theme.colors.text_muted });
        y += h + @round(f.theme.spacing.md * f.scale);
        for (notices) |n| {
            y += try textSection(f, .{ .x = at.x, .y = y, .w = at.w, .h = 0 }, n.name, n.text);
            y += gap;
        }
    }
    return y - at.y;
}

/// `heading` over `text` wrapped to `at`'s width, a group named by the
/// heading. Returns its height (pixels).
fn textSection(f: *Ui.Frame, at: Rect, heading: []const u8, text: []const u8) !f32 {
    const head_h = lineHeight(f, f.theme.text.body);
    const opts: label.Options = .{ .size = f.theme.text.small, .wrap = true, .color = f.theme.colors.text_muted };
    const content = try label.content(f, text, opts);
    const text_h = @ceil(content.height(content.ctx, at.w));
    const gap = @round(f.theme.spacing.sm * f.scale);
    const h = head_h + gap + text_h;
    try f.beginNode(.{ .role = .group, .label = heading, .bounds = .{ .x = at.x, .y = at.y, .w = at.w, .h = h } });
    try label.draw(f, .{ .x = at.x, .y = at.y, .w = at.w, .h = head_h }, heading, .{});
    try label.label(f, .{ .x = at.x, .y = at.y + head_h + gap, .w = at.w, .h = text_h }, text, opts);
    f.endNode();
    return h;
}

fn lineHeight(f: *const Ui.Frame, size: f32) f32 {
    if (f.faces.len == 0) return @ceil(size * f.scale * 1.25);
    return @ceil(measure.lineMetrics(f.faces[0].font, size * f.scale).height);
}

/// `r` cut to `to`; empty (0 wide or high) when they don't meet.
fn cut(r: Rect, to: Rect) Rect {
    const x = @max(r.x, to.x);
    const y = @max(r.y, to.y);
    return .{ .x = x, .y = y, .w = @max(0, @min(r.x + r.w, to.x + to.w) - x), .h = @max(0, @min(r.y + r.h, to.y + to.h) - y) };
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Theme = @import("../core/theme.zig").Theme;
const Node = @import("../core/semantics.zig").Node;
const Role = @import("../core/semantics.zig").Role;

const demo: About = .{
    .name = "Demo",
    .icon = lucide.box,
    .version = "1.0.0",
    .developer = "Ada Lovelace",
    .website = "https://example.org",
    .copyright = "© 2026 Ada Lovelace",
    .license = "MPL-2.0",
    .license_text = "This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.",
    .developers = &.{ "Ada Lovelace", "Charles Babbage" },
    .translators = &.{"Grace Hopper"},
    .release_notes = "Faster start-up. Fewer crashes.",
};

/// An about dialog in a window; what it returned.
const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    open: bool = true,
    about: About = demo,
    r: AboutResult = .{},
    w: f32 = 500,
    h: f32 = 600,

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(s.w, s.h, 1);
        s.r = try aboutDialog(&s.f, @src(), &s.open, s.about, .{});
        try s.f.end();
    }

    fn node(s: *const Scene, role: Role, name: []const u8) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, name)) return n;
        return null;
    }

    fn has(s: *const Scene, text: []const u8) bool {
        for (s.f.semantics.nodes.items) |n| if (std.mem.indexOf(u8, n.label, text) != null) return true;
        return false;
    }

    fn clickOn(s: *Scene, role: Role, name: []const u8) !void {
        const n = s.node(role, name) orelse return error.NoSuchNode;
        t_ui.click(&s.t.ui, n.bounds.x + n.bounds.w / 2, n.bounds.y + n.bounds.h / 2);
        try s.frame();
    }

    fn focused(s: *const Scene) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.state.focused) return n;
        return null;
    }
};

test "#429: the about dialog shows the app's name, version and developer, and rows to its pages" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try testing.expect(s.node(.dialog, "About Demo") != null);
    for ([_][]const u8{ "Demo", "1.0.0", "Ada Lovelace" }) |l| try testing.expect(s.node(.label, l) != null);
    for ([_][]const u8{ "Website", "What's New", "Credits", "Legal" }) |l| try testing.expect(s.node(.button, l) != null);
    try testing.expect(s.node(.button, "Close") != null);
    // Rows with nothing behind them are left out.
    s.about = .{ .name = "Bare" };
    try s.frame();
    try testing.expect(s.node(.button, "Website") == null and s.node(.button, "What's New") == null and s.node(.button, "Credits") == null);
    try testing.expect(s.node(.button, "Legal") != null); // zui's notices
}

test "#429: Credits leads to a group per kind of credit; Back returns, the focus on the Credits row" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try s.clickOn(.button, "Credits");
    try s.frame();
    try testing.expect(s.node(.group, "Developers") != null);
    try testing.expect(s.node(.group, "Translators") != null);
    try testing.expect(s.node(.group, "Designers") == null);
    try testing.expect(s.node(.label, "Charles Babbage") != null);
    try testing.expect(s.node(.button, "Credits") == null);
    try testing.expectEqualStrings("Back", s.focused().?.label);
    try s.clickOn(.button, "Back");
    try s.frame();
    try testing.expect(s.node(.group, "Developers") == null);
    try testing.expectEqualStrings("Credits", s.focused().?.label);
}

test "#429: the keyboard walks it: Tab to a row, Enter opens its page, Enter on Back returns" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try s.frame();
    var tabs: usize = 0;
    while (if (s.focused()) |n| !std.mem.eql(u8, n.label, "Legal") else true) : (tabs += 1) {
        if (tabs > 8) return error.LegalNotReached;
        t_ui.key(&s.t.ui, .tab);
        try s.frame();
    }
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try s.frame();
    try testing.expect(s.has("UNICODE LICENSE V3"));
    try testing.expectEqualStrings("Back", s.focused().?.label);
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("Legal", s.focused().?.label);
}

test "#429: in a short window Tab reaches the rows below the view, each scrolled into view as it gets the focus" {
    var s: Scene = .{ .h = 200 };
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.button, "Legal").?.state.clipped);
    var tabs: usize = 0;
    while (if (s.focused()) |n| !std.mem.eql(u8, n.label, "Legal") else true) : (tabs += 1) {
        if (tabs > 8) return error.LegalNotReached;
        t_ui.key(&s.t.ui, .tab);
        try s.frame();
    }
    try s.frame();
    const legal = s.node(.button, "Legal").?;
    const view = s.node(.dialog, "About Demo").?.bounds;
    try testing.expect(!legal.state.clipped);
    try testing.expect(legal.bounds.y >= view.y and legal.bounds.y + legal.bounds.h <= view.y + view.h);
    // Shift+Tab back up: the row above comes back into view too.
    t_ui.keyWith(&s.t.ui, .tab, .{ .shift = true });
    try s.frame();
    try s.frame();
    const up = s.focused().?;
    try testing.expectEqualStrings("Credits", up.label);
    try testing.expect(!up.state.clipped);
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.group, "Developers") != null);
}

test "#429: the website row asks the app to open the website" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try testing.expect(!s.r.website);
    try s.clickOn(.button, "Website");
    try testing.expect(s.r.website);
    try s.frame();
    try testing.expect(!s.r.website);
}

test "#429: the legal page has the app's copyright and license, and zui's notices" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try s.clickOn(.button, "Legal");
    try s.frame();
    try testing.expect(s.has("© 2026 Ada Lovelace"));
    try testing.expect(s.has("MPL-2.0"));
    try testing.expect(s.has("Mozilla Public License, v. 2.0"));
    for (notices) |n| {
        try testing.expect(s.node(.group, n.name) != null);
        try testing.expect(s.has(n.text[0..20]));
    }
}

test "#429: a page taller than the dialog scrolls with the wheel" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try s.clickOn(.button, "Legal");
    try s.frame();
    const before = s.node(.group, "Lucide icons").?.bounds.y;
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = 250, .y = 300 } });
    s.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 0, .steps_y = 3, .source = .wheel } });
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.group, "Lucide icons").?.bounds.y < before);
    try testing.expect(s.node(.scrollbar, "vertical") != null); // its bar
}

test "#429: What's New shows the release notes" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try s.clickOn(.button, "What's New");
    try s.frame();
    try testing.expect(s.has("Faster start-up. Fewer crashes."));
}

test "#429: Escape closes it; opened again, it is on its main page" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try s.clickOn(.button, "Credits");
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(!s.open);
    try testing.expectEqual(null, s.node(.dialog, "About Demo"));
    s.open = true;
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.button, "Credits") != null);
}

test "#429: the close button closes it" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try s.clickOn(.button, "Close");
    try testing.expect(!s.open);
}

test "#429: out of memory building the about dialog's pages comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var open = true;
            for (0..3) |k| {
                var f = try ui.begin(500, 600, 1);
                _ = try aboutDialog(&f, @src(), &open, demo, .{});
                try f.end();
                // The Credits row, then Back: each page built once.
                if (k < 2) for (f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, if (k == 0) "Credits" else "Back")) {
                    t_ui.click(&ui, n.bounds.x + n.bounds.w / 2, n.bounds.y + n.bounds.h / 2);
                };
            }
        }
    }.run, .{});
}

test "golden: the about dialog, dark, light and high contrast; its credits page" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast(), Theme.dark };
    inline for (.{ "about_dark", "about_light", "about_high_contrast", "about_credits_dark" }, 0..) |name, k| {
        t.ui.theme = themes[k];
        var open = true;
        for (0..3) |frame| {
            var f = try t.frame(420, 560, 1);
            _ = try aboutDialog(&f, @src(), &open, demo, .{ .key = k });
            if (frame < 2) {
                try f.end();
                if (k == 3 and frame == 0) for (f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, "Credits")) {
                    t_ui.click(&t.ui, n.bounds.x + 4, n.bounds.y + 4);
                };
                continue;
            }
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
    }
}
