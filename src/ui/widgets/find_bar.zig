// SPDX-License-Identifier: MIT

//! Find bar: the strip above a text that asks what to look for, says how
//! many there are and steps through them, with an optional row to
//! replace them. The search is the app's: the bar gathers the query and
//! the options and reports what the user asked for; the caller finds the
//! matches and passes back how many there are.
//!
//!     if (open_find) app.find.show(false); // Ctrl+F
//!     const r = try zui.widgets.findBar(f, @src(), rect, gpa, &app.find, .{
//!         .count = .{ .current = app.hit, .total = app.hits.len },
//!     });
//!     for (r.changes) |c| switch (c) {
//!         .query, .options => app.search(), // app.find.query, .match_case...
//!         .next => app.step(1),
//!         .previous => app.step(-1),
//!         .replace => |t| app.replaceOne(t.query, t.replacement),
//!         .replace_all => |t| app.replaceAll(t.query, t.replacement),
//!         .closed => {},
//!     };
//!
//! Modelled on GTK 4's `GtkSearchBar` and the find bars of GNOME Text
//! Editor and VS Code. A find row: a chevron that shows the replace row
//! (VS Code's), the field, with toggles at its end for match case, whole
//! word and regular expression (Lucide's icons; toggle buttons, pressed
//! while on), the count ("3 of 12"), previous and next, close. A replace
//! row under it while `Find.replacing`: a field, Replace and Replace
//! All. The caller keeps the texts and the options in a `Find`. In a
//! narrow bar what doesn't fit is left out, its keys still working: the
//! count first (as GNOME Text Editor's), then the toggles, previous and
//! next, the chevron, close; Replace All, then Replace. The fields stay,
//! and a focused control left out hands the focus to the find field.
//!
//! Keys, to anything in the bar:
//! - in the field Enter is next, Shift+Enter previous, Alt+Enter
//!   selects every match with `Options.select_all` (VS Code's; the
//!   field's description says so), Ctrl+Alt+Enter replaces all while
//!   the replace row shows;
//! - F3 and Ctrl+G next, with Shift previous;
//! - Alt+C, Alt+W, Alt+R flip the options (VS Code's; the toggles'
//!   tooltips and nodes say so);
//! - in the replace field Enter replaces one, Ctrl+Alt+Enter all;
//! - Escape closes the bar.
//! F3 and Ctrl+G elsewhere are the app's to route (`Result.focused`
//! says whether the bar took them). An app routing the frame's keys to
//! its own shortcuts before the bar is built asks `owns` whether a
//! key's target is the bar's (and where) and `takes` whether the bar
//! acts on the key there: the same table the bar reads. `fieldOf` gives
//! the find field's id before the bar's first frame; `showAt` opens the
//! bar at a shortcut's event, keeping the widget focused then for the
//! focus to go back to and sending what's typed after it to the field.
//!
//! `Result.changes` lists what happened, in the order of the events that
//! made it: typing then Enter is `query` then `next`, so the caller
//! searches before it steps. The fields take all of a frame's typing
//! before the bar hears its keys, so a replace carries the query and
//! the replacement as they were when it was asked (`Texts`): Enter in
//! the replace field, then more typed in either field, replaces what
//! was there at the Enter, whatever was typed before it. Next, previous and the replaces come only
//! when there is something to go to: a query, no error, and matches, or
//! a query changed earlier in the frame (the count passed in is for the
//! query before it). What comes after a close in the same frame is
//! dropped. Closing, by Escape or the close button, or the caller
//! setting `revealed` false, gives the focus back to the widget that had
//! it before the bar (the text area).
//!
//! The count is a `status` node whose name changes ("3 of 12", "No
//! results"; AT-SPI sends the name change); with no match for a
//! non-empty query, or the caller's error (`Options.problem`: a regular
//! expression that doesn't compile), the field is marked `invalid`, as
//! GNOME Text Editor does, and the error shows in the count's place.
//!
//! Showing and hiding: it slides in and out as the info bar does
//! (`info_bar.reveal`, GtkRevealer's slide-down), `Result.height` the
//! part shown; while it slides nothing in it takes a click or Tab (a
//! field focused by `Find.show` still takes typing: while revealed at
//! least a pixel shows, so the field is built from the frame `show`
//! opens it in, and typing sent to it at once lands there). `content` sizes it
//! for a layout. Where it goes, above or over the text, is the caller's,
//! and so is showing the matches (a text area's spans and `select`).
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/button/ (toggle
//! buttons), https://www.w3.org/TR/wai-aria-1.2/#status; GTK 4's
//! gtk/gtksearchbar.c, GNOME Text Editor's editor-search-bar.ui.
// ponytail: the bar is a `group`; ARIA's `search` landmark (GTK 4's
// GTK_ACCESSIBLE_ROLE_SEARCH) needs a role and its AT-SPI mapping.
// ponytail: Escape on a toggle whose tooltip shows closes the bar too
// (the tooltip is built after the bar's keys); WAI-ARIA would hide the
// tooltip first. Order the tooltips' Escape first if anyone minds.
// ponytail: no history of past queries (VS Code's Up/Down in the field);
// add with `TextHistory`-like storage the caller keeps.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const Interaction = @import("../core/input.zig").Interaction;
const Key = @import("../platform/key.zig").Key;
const Event = @import("../platform/event.zig").Event;
const Node = @import("../core/semantics.zig").Node;
const layout = @import("../core/layout.zig");
const measure = @import("../text/measure.zig");
const icons = @import("../icons/icons.zig");
const lucide = @import("../icons/lucide.zig");
const common = @import("common.zig");
const icon = @import("icon.zig");
const label = @import("label.zig");
const segmented = @import("segmented.zig");
const text_input = @import("text_input.zig");
const tooltip = @import("tooltip.zig");
const info_bar = @import("info_bar.zig");

/// What a find bar edits, kept by the caller across frames: the texts
/// (grown with the `gpa` given to `findBar`), the options, and whether
/// it shows.
pub const Find = struct {
    /// What to look for.
    query: std.ArrayList(u8) = .empty,
    /// What to put in its place.
    replacement: std.ArrayList(u8) = .empty,
    match_case: bool = false,
    whole_word: bool = false,
    /// The query is a regular expression (the app's to compile).
    regex: bool = false,
    /// The bar shows; set false when it closes.
    revealed: bool = false,
    /// The replace row shows (the chevron flips it).
    replacing: bool = false,
    /// The field takes the focus, its text selected, the next time the
    /// bar is built (`show`).
    focus_field: bool = false,
    /// The bar's own: the frame it was last built in (`Frame.serial`),
    /// `replacing` as that frame began and the event its chevron flipped
    /// it at, so `takes` after the bar answers as before it.
    built: struct { serial: ?u64 = null, replacing: bool = false, flip: ?usize = null } = .{},

    /// Frees the texts; `gpa` is the one given to `findBar`.
    pub fn deinit(s: *Find, gpa: std.mem.Allocator) void {
        s.query.deinit(gpa);
        s.replacement.deinit(gpa);
    }

    /// Shows the bar (Ctrl+F; with `replace`, Ctrl+H: the replace row
    /// too) with the focus in its field, the query selected so typing
    /// replaces it.
    pub fn show(s: *Find, replace: bool) void {
        s.revealed = true;
        if (replace) s.replacing = true;
        s.focus_field = true;
    }
};

/// The matches the caller found for the query.
pub const Count = struct {
    /// The one the caller is at, from 0; null for none (shown as "12
    /// results"). One past the total counts as none.
    current: ?usize = null,
    total: usize = 0,
    /// The search is still running (in the background): `total` is what
    /// it found so far. Read "Searching" while none, "3 of at least 120"
    /// once some; never a field marked invalid for no match yet.
    searching: bool = false,
};

/// How a find bar is built.
pub const Options = struct {
    /// Tells apart bars built by the same call (in a loop).
    key: u64 = 0,
    /// The matches for `Find.query` with its options.
    count: Count = .{},
    /// Why the caller couldn't search ("Unclosed group"): shown and
    /// announced in the count's place, the field invalid. Borrowed for
    /// the call.
    problem: []const u8 = "",
    /// Offers the replace row (the chevron).
    replace: bool = true,
    /// Alt+Enter in the field asks `Change.select_all`, and the field
    /// tells screen readers so. Off, Alt+Enter is the app's.
    select_all: bool = false,
    /// Ctrl+G and Shift+Ctrl+G step to the next and previous match, as
    /// GNOME's. Off, they're the app's (Go to Line): the bar leaves them
    /// and `takes` says so; F3 and Enter still step.
    ctrl_g: bool = true,
};

/// The texts a replace was asked with: a field edited later in the same
/// frame doesn't change them. In the frame's arena.
pub const Texts = struct {
    /// What to look for.
    query: []const u8,
    /// What to put in its place.
    replacement: []const u8,
};

/// Something the user did in the bar.
pub const Change = union(enum) {
    /// `Find.query` changed: search again.
    query,
    /// An option (`match_case`, `whole_word`, `regex`) flipped.
    options,
    /// Go to the next match.
    next,
    /// Go to the previous match.
    previous,
    /// Replace the current match of `query` with `replacement`.
    replace: Texts,
    /// Replace every match of `query` with `replacement`.
    replace_all: Texts,
    /// Select every match of `query` (Alt+Enter in the find field, VS
    /// Code's): many carets, say.
    select_all: Texts,
    /// The bar closed: `Find.revealed` is false now.
    closed,
};

/// What happened to a find bar this frame.
pub const Result = struct {
    /// What the user did, in the order of the events; empty for nothing.
    /// In the frame's arena.
    changes: []const Change = &.{},
    /// The keyboard focus is in the bar.
    focused: bool = false,
    /// How much of the bar shows (pixels): what follows goes this far
    /// below `rect`'s top. 0 while hidden.
    height: f32 = 0,
    /// The find field's id (`Frame.focusAfter`).
    field: Id = .none,
    /// The bar's id.
    id: Id = .none,
};

/// The bar's controls, each an id under the bar's.
const Part = enum(u8) { chevron, match_case, whole_word, regex, previous, next, close, replace, replace_all, select_all };

fn partId(bar: Id, p: Part) Id {
    return .of(bar, @src(), @backingInt(p));
}

/// An option's toggle: what it flips and how it's named.
const Toggle = struct {
    part: Part,
    name: []const u8,
    keys: []const u8,
    key: Key,
    what: icons.Icon,
    tip: []const u8,
};

const toggles = [_]Toggle{
    .{ .part = .match_case, .name = "Match Case", .keys = "Alt+C", .key = .c, .what = lucide.case_sensitive, .tip = "Match Case (Alt+C)" },
    .{ .part = .whole_word, .name = "Match Whole Word", .keys = "Alt+W", .key = .w, .what = lucide.whole_word, .tip = "Match Whole Word (Alt+W)" },
    .{ .part = .regex, .name = "Use Regular Expression", .keys = "Alt+R", .key = .r, .what = lucide.regex, .tip = "Use Regular Expression (Alt+R)" },
};

fn flag(find: *Find, p: Part) *bool {
    return switch (p) {
        .match_case => &find.match_case,
        .whole_word => &find.whole_word,
        else => &find.regex,
    };
}

/// Widget state: the widget focused before the bar, for the focus to go
/// back to.
const State = struct {
    outside: Id = .none,
};

/// A find bar across `rect`'s width from its top, editing `find` (its
/// texts grown with `gpa`); its height is its own (`Result.height`,
/// `content`). See the file's header for keys and changes.
pub fn findBar(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, gpa: std.mem.Allocator, find: *Find, opts: Options) !Result {
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    try f.pushId(id);
    defer f.popId();
    const ids = idsOf(id);
    // Where the focus goes back to: the last widget outside the bar.
    if (f.input) |in| if (in.focused != .none and !ids.has(in.focused)) {
        st.outside = in.focused;
    };
    try giveBack(f, st, ids, find.revealed);

    // The chevron flips the replace row before the bar's height is known
    // (last frame's routing: it's where it was).
    const chev = partId(id, .chevron);
    const was_replacing = find.replacing;
    const flip = chevronAt(f, id, find, opts);
    if (flip != null) find.replacing = !find.replacing;
    find.built = .{ .serial = f.serial, .replacing = was_replacing, .flip = flip };
    const replacing = opts.replace and find.replacing;

    const count_text = try countText(f.arena, find.query.items.len == 0, opts);
    const g = geometry(f, opts, count_text);
    const full = g.fullHeight(replacing);
    const shown = shownOf(full, find.revealed, try info_bar.reveal(f, id, find.revealed));
    // Gone: nothing drawn, no nodes.
    if (shown <= 0) return .{ .id = id, .field = ids.field };
    if (find.focus_field and find.revealed) {
        find.focus_field = false;
        f.focus(ids.field);
        try text_input.selectAll(f, ids.field);
    }

    const s = f.scale;
    const c = f.theme.colors;
    const radius = f.theme.radii.md * s;
    // Slid down as GtkRevealer's slide-down: its bottom shows first.
    const bar: Rect = .{ .x = rect.x, .y = rect.y + shown - full, .w = rect.w, .h = full };
    const visible: Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = shown };
    // Sliding, or going: nothing in it takes a click or Tab.
    const sliding = !find.revealed or shown < full;
    const regions_from = if (f.input) |in| in.next.items.len else 0;
    if (sliding) try f.draw(.{ .push_clip = visible });
    try f.draw(.{ .rect = .{ .bounds = bar, .color = c.surface, .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = bar, .color = c.border, .width = @max(1, @round(s)), .radius = .all(radius) } });
    try f.beginNode(.{ .id = id, .role = .group, .label = "Find", .bounds = visible });

    // The find row, from the left: chevron, field (toggles at its end);
    // from the right: close, next, previous, count. What doesn't fit is
    // left out (`Fit`); its keys still work.
    const edge = @max(1, @round(s));
    const tsz = g.ctl - 2 * edge;
    const fit = g.fit(bar.w, opts.replace, replacing, tsz);
    // A focused control left out hands the focus to the find field, so
    // the bar's keys (Escape) still reach it.
    if (f.input) |in| if (ids.part(in.focused)) |p| if (!fit.keeps(p)) f.focus(ids.field);
    const pad = @min(g.pad, @floor(bar.w / 2));
    const row0 = bar.y + g.pad;
    var x = bar.x + pad;
    var right = bar.x + bar.w - pad;
    const chev_rect: Rect = .{ .x = x, .y = row0, .w = g.chevron, .h = g.ctl };
    if (fit.chevron) x += g.chevron + g.gap;
    if (fit.close) right -= g.ctl;
    const close_rect: Rect = .{ .x = right, .y = row0, .w = g.ctl, .h = g.ctl };
    if (fit.close) right -= g.gap;
    if (fit.steps) right -= g.ctl;
    const next_rect: Rect = .{ .x = right, .y = row0, .w = g.ctl, .h = g.ctl };
    if (fit.steps) right -= g.ctl + g.gap;
    const prev_rect: Rect = .{ .x = right + g.gap, .y = row0, .w = g.ctl, .h = g.ctl };
    if (fit.count) right -= fit.count_w;
    const count_rect: Rect = .{ .x = right, .y = row0, .w = fit.count_w, .h = g.ctl };
    if (fit.count) right -= g.gap;
    const field: Rect = .{ .x = x, .y = row0, .w = @max(0, right - x), .h = g.ctl };
    var toggle_rects: [toggles.len]Rect = undefined;
    for (&toggle_rects, 0..) |*r, k| r.* = .{ .x = field.x + field.w - edge - tsz * @as(f32, @floatFromInt(toggles.len - k)), .y = row0 + edge, .w = tsz, .h = tsz };
    // The replace row: its field under the find field, its buttons at the end.
    const row1 = row0 + g.ctl + g.gap;
    var end = bar.x + bar.w - pad;
    if (fit.replace_all) end -= g.buttons[1];
    const all_rect: Rect = .{ .x = end, .y = row1, .w = g.buttons[1], .h = g.ctl };
    if (fit.replace_all) end -= g.gap;
    if (fit.replace_one) end -= g.buttons[0];
    const one_rect: Rect = .{ .x = end, .y = row1, .w = g.buttons[0], .h = g.ctl };
    if (fit.replace_one) end -= g.gap;
    const replace_field: Rect = .{ .x = field.x, .y = row1, .w = @max(0, end - field.x), .h = g.ctl };

    // Matches to go to (else previous, next and the replaces are off).
    const can_go = opts.problem.len == 0 and opts.count.total > 0;
    // Built in the order Tab goes: left to right, row by row.
    var ins: [std.enums.values(Part).len]Interaction = @splat(.{});
    if (fit.chevron) {
        ins[@backingInt(Part.chevron)] = try f.interact(chev, chev_rect, .{ .click = true, .focus = true });
        try f.describe(.{ .id = chev, .role = .button, .label = "Toggle Replace", .bounds = chev_rect, .expandable = true, .expanded = replacing, .controls = if (replacing) ids.replace else .none });
        try iconFace(f, chev, chev_rect, ins[@backingInt(Part.chevron)], null, false);
        const turn = try common.transition(f, .of(chev, @src(), 0), replacing);
        try common.chevron(f, chev_rect.x + chev_rect.w / 2, chev_rect.y + chev_rect.h / 2, turn, c.text);
    }
    const trailing = if (fit.toggles) (field.x + field.w - toggle_rects[0].x) / s else 0;
    // The fields say their texts at each event (`texts`): a replace
    // carries them as they were at its key or click.
    const fr = try text_input.textInput(f, field_src, field, gpa, &find.query, .{ .label = "Find", .placeholder = "Find", .trailing = trailing, .texts = true });
    if (opts.select_all) if (nodeOf(f, ids.field)) |n| {
        n.description = "Alt+Enter selects every match";
    };
    if (fit.toggles) for (toggles) |tg| {
        ins[@backingInt(tg.part)] = try f.interact(partId(id, tg.part), toggle_rects[@backingInt(tg.part) - 1], .{ .click = true, .focus = true });
    };
    inline for (.{ Part.previous, Part.next }, .{ prev_rect, next_rect }) |p, r| {
        if (can_go and fit.steps) ins[@backingInt(p)] = try f.interact(partId(id, p), r, .{ .click = true, .focus = true });
    }
    if (fit.close) ins[@backingInt(Part.close)] = try f.interact(partId(id, .close), close_rect, .{ .click = true, .focus = true });
    // Without the row, the replacement as it is all frame.
    var replacements: []const []const u8 = try f.arena.dupe([]const u8, &.{try f.arena.dupe(u8, find.replacement.items)});
    if (replacing) {
        replacements = (try text_input.textInput(f, replace_src, replace_field, gpa, &find.replacement, .{ .label = "Replace", .placeholder = "Replace", .texts = true })).texts;
        inline for (.{ Part.replace, Part.replace_all }, .{ one_rect, all_rect }, .{ fit.replace_one, fit.replace_all }) |p, r, shown_| {
            if (can_go and shown_) ins[@backingInt(p)] = try f.interact(partId(id, p), r, .{ .click = true, .focus = true });
        }
    }

    // Input, in event order, before the nodes that show its effects.
    const query_at: usize = if (fr.changed) firstEdit(f, ids.field) else std.math.maxInt(usize);
    var changes: std.ArrayList(Change) = .empty;
    if (find.revealed) {
        var in_frame: Events = .{ .f = f, .find = find, .ids = ids, .changes = &changes, .can_go = can_go, .query_at = query_at, .queries = fr.texts, .replacements = replacements, .replace = opts.replace, .replacing_was = was_replacing, .flip = flip, .select_all = opts.select_all, .ctrl_g = opts.ctrl_g };
        try in_frame.run(&ins);
    }
    if (changes.items.len > 0 and changes.items[changes.items.len - 1] == .closed) {
        find.revealed = false;
        // The slide out starts now, not next frame.
        _ = try info_bar.reveal(f, id, false);
    }
    try giveBack(f, st, ids, find.revealed);

    if (fit.toggles) for (toggles, toggle_rects) |tg, r| {
        const tid = partId(id, tg.part);
        const on = flag(find, tg.part).*;
        try f.describe(.{ .id = tid, .role = .toggle_button, .label = tg.name, .bounds = r, .pressed = on, .shortcut = tg.keys });
        try segmented.face(f, tid, r, "", on, ins[@backingInt(tg.part)], false, false);
        const ink = try common.transition(f, .of(tid, @src(), 0), on);
        try icon.icon(f, r, tg.what, .{ .size = icon_size, .weight = toggle_weight, .color = c.text.mix(c.on_accent, ink) });
    };
    if (fit.count) {
        try f.describe(.{ .role = .status, .label = count_text, .bounds = count_rect });
        try label.draw(f, count_rect, count_text, .{ .@"align" = .center, .color = if (opts.problem.len > 0) c.invalid else c.text_muted });
    }
    if (fit.steps) {
        try f.describe(.{ .id = if (can_go) partId(id, .previous) else .none, .role = .button, .label = "Previous Match", .bounds = prev_rect, .disabled = !can_go, .shortcut = "Shift+Enter" });
        try iconFace(f, partId(id, .previous), prev_rect, ins[@backingInt(Part.previous)], lucide.arrow_up, !can_go);
        try f.describe(.{ .id = if (can_go) partId(id, .next) else .none, .role = .button, .label = "Next Match", .bounds = next_rect, .disabled = !can_go, .shortcut = "Enter" });
        try iconFace(f, partId(id, .next), next_rect, ins[@backingInt(Part.next)], lucide.arrow_down, !can_go);
    }
    if (fit.close) {
        try f.describe(.{ .id = partId(id, .close), .role = .button, .label = "Close", .bounds = close_rect, .shortcut = "Escape" });
        try iconFace(f, partId(id, .close), close_rect, ins[@backingInt(Part.close)], lucide.x, false);
    }
    if (replacing) inline for (.{ Part.replace, Part.replace_all }, .{ one_rect, all_rect }, .{ "Replace", "Replace All" }, .{ "Enter", "Ctrl+Alt+Enter" }, .{ fit.replace_one, fit.replace_all }) |p, r, name, keys, shown_| if (shown_) {
        const pid = partId(id, p);
        try f.describe(.{ .id = if (can_go) pid else .none, .role = .button, .label = name, .bounds = r, .disabled = !can_go, .shortcut = keys });
        try segmented.face(f, pid, r, name, false, ins[@backingInt(p)], !can_go, true);
    };
    // No match for a query, or the caller's error: the field is invalid.
    const invalid = find.query.items.len > 0 and (opts.problem.len > 0 or (opts.count.total == 0 and !opts.count.searching));
    if (invalid) {
        markInvalid(f, ids.field);
        try f.draw(.{ .border = .{ .bounds = field, .color = c.invalid, .width = edge, .radius = .all(radius) } });
    }
    if (fit.chevron) try tooltip.tooltip(f, @src(), chev_rect, "Toggle Replace", .{});
    if (fit.toggles) for (toggles, toggle_rects, 0..) |tg, r, k| try tooltip.tooltip(f, @src(), r, tg.tip, .{ .key = k });
    if (fit.steps) {
        try tooltip.tooltip(f, @src(), prev_rect, "Previous Match (Shift+Enter)", .{});
        try tooltip.tooltip(f, @src(), next_rect, "Next Match (Enter)", .{});
    }
    if (fit.close) try tooltip.tooltip(f, @src(), close_rect, "Close (Escape)", .{});
    if (replacing and fit.replace_one) try tooltip.tooltip(f, @src(), one_rect, "Replace (Enter)", .{});
    if (replacing and fit.replace_all) try tooltip.tooltip(f, @src(), all_rect, "Replace All (Ctrl+Alt+Enter)", .{});
    f.endNode();
    if (sliding) {
        try f.draw(.pop_clip);
        // Nothing in it is a Tab stop, and a region over it takes the
        // clicks (input isn't clipped with drawing).
        if (f.input) |in| for (in.next.items[@min(regions_from, in.next.items.len)..]) |*reg| {
            reg.tab_stop = false;
        };
        _ = try f.interact(.of(id, @src(), 0), visible, .{ .block = true });
    }
    const focused = if (f.input) |in| ids.has(in.focused) else false;
    return .{ .changes = changes.items, .focused = focused, .height = shown, .field = ids.field, .id = id };
}

/// The ids of a bar's parts.
/// Where the bar's fields are made: their ids, known before the bar is
/// built (`fieldOf`, `owns`).
const sites = struct {
    fn field() std.builtin.SourceLocation {
        return @src();
    }
    fn replace() std.builtin.SourceLocation {
        return @src();
    }
};
const field_src = sites.field();
const replace_src = sites.replace();

fn idsOf(bar: Id) Ids {
    return .{ .bar = bar, .field = .of(bar, field_src, 0), .replace = .of(bar, replace_src, 0) };
}

/// Where in a find bar a widget is (`owns`), for the keys it takes
/// there (`takes`).
pub const Place = enum {
    /// The find field.
    field,
    /// The replace field.
    replace,
    /// The bar itself or one of its buttons and toggles.
    control,
};

/// The find field's id of the bar `findBar(f, src, ...)` builds with
/// `opts` (the same `src` and `opts.key`, at the same place in the id
/// scopes): known before the bar is built, even before its first frame
/// (`Frame.focusAfter`).
pub fn fieldOf(f: *const Ui.Frame, comptime src: std.builtin.SourceLocation, opts: Options) Id {
    return idsOf(f.id(src, opts.key)).field;
}

/// Opens the bar `findBar(f, src, ...)` builds with `opts` at a
/// shortcut's event `k` (Ctrl+F; with `replace`, Ctrl+H), before the
/// bar is built this frame, even before its first: `Find.show`, the
/// widget focused now kept for the focus to go back to on close, and
/// the frame's keys and typing after `k` sent to the find field
/// (`Frame.focusAfter`), so what's typed right after the shortcut
/// lands in the query.
pub fn showAt(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, opts: Options, find: *Find, replace: bool, k: usize) error{ OutOfMemory, StateTypeMismatch }!void {
    const id = f.id(src, opts.key);
    const ids = idsOf(id);
    // The widget focused at the shortcut, not after the frame's events.
    const before = if (f.targets.len == f.events.len and k < f.events.len and f.events[k] == .key) f.targets[k] else if (f.input) |in| in.focused else Id.none;
    if (before != .none and !ids.has(before)) (try f.state(State, id)).outside = before;
    find.show(replace);
    f.focusAfter(ids.field, k);
    // The focus moved on later in the frame (a Tab): it stays there.
    if (f.input) |in| if (in.focused != ids.field) {
        find.focus_field = false;
    };
}

/// Whether widget `which` is part of the bar `findBar(f, src, ...)`
/// builds with `opts`, and where: for an app routing the frame's keys
/// to its own shortcuts before the bar is built (with `takes`). Null:
/// not the bar's.
pub fn owns(f: *const Ui.Frame, comptime src: std.builtin.SourceLocation, opts: Options, which: Id) ?Place {
    if (which == .none) return null;
    const ids = idsOf(f.id(src, opts.key));
    if (which == ids.field) return .field;
    if (which == ids.replace) return .replace;
    if (ids.part(which) != null) return .control;
    return null;
}

/// Whether the find bar at `src` acts on the frame's event `n`: a key
/// sent to one of its parts (`owns`) that the table `findBar` itself
/// reads takes there (Enter, Shift+Enter, F3, Ctrl+G, Alt+C/W/R,
/// Ctrl+Alt+Enter, Escape, Space and Enter on its buttons): Alt+Enter
/// only with `Options.select_all`, Ctrl+Alt+Enter only while the replace
/// row shows at `n` (before or after the frame's chevron, as the bar
/// has it). The same answer before or after `findBar` in the frame.
/// What it takes, an app's own shortcut on the same key leaves alone.
pub fn takes(f: *const Ui.Frame, comptime src: std.builtin.SourceLocation, opts: Options, find: *const Find, n: usize) bool {
    if (n >= f.events.len or f.events[n] != .key) return false;
    const to = if (f.targets.len == f.events.len) f.targets[n] else if (f.input) |in| in.focused else Id.none;
    const place = owns(f, src, opts, to) orelse return false;
    // Built this frame already: as the frame began, with its flip.
    const built = find.built.serial == f.serial;
    const flip = if (built) find.built.flip else chevronAt(f, f.id(src, opts.key), find, opts);
    const was = if (built) find.built.replacing else find.replacing;
    var offers = offersOf(find, opts);
    offers.replacing = opts.replace and (was != (flip != null and n >= flip.?));
    return actOn(f.events[n].key, place, offers) != null;
}

fn offersOf(find: *const Find, opts: Options) Offers {
    return .{ .replacing = opts.replace and find.replacing, .select_all = opts.select_all, .ctrl_g = opts.ctrl_g };
}

/// What the bar offers this frame, for `actOn`.
const Offers = struct {
    /// The replace row shows.
    replacing: bool,
    /// `Options.select_all`.
    select_all: bool,
    /// `Options.ctrl_g`.
    ctrl_g: bool,
};

/// What key `k` at `place` does in the bar.
const Act = union(enum) {
    part: Part,
    /// Space or Enter on the control it's sent to.
    press,
};

fn actOn(k: Event.Key, place: Place, offers: Offers) ?Act {
    if (!k.pressed) return null;
    const m = k.mods;
    const plain = !m.ctrl and !m.alt and !m.super;
    const step: Act = .{ .part = if (m.shift) .previous else .next };
    return switch (k.sym) {
        .escape => if (plain and !k.repeat) .{ .part = .close } else null,
        .f3 => if (plain) step else null,
        .g => if (offers.ctrl_g and m.ctrl and !m.alt and !m.super) step else null,
        .c, .w, .r => if (m.alt and !m.ctrl and !m.super and !k.repeat) for (toggles) |tg| {
            if (tg.key == k.sym) break .{ .part = tg.part };
        } else null else null,
        .enter => switch (place) {
            .field => if (plain) step else if (offers.select_all and m.alt and !m.ctrl and !m.super and !m.shift) .{ .part = .select_all } else if (offers.replacing and m.ctrl and m.alt and !m.super) .{ .part = .replace_all } else null,
            .replace => if (m.ctrl and m.alt and !m.super) .{ .part = .replace_all } else if (plain and !m.shift) .{ .part = .replace } else null,
            .control => if (plain and !k.repeat) .press else null,
        },
        .space => if (place == .control and plain and !k.repeat) .press else null,
        else => null,
    };
}

const Ids = struct {
    bar: Id,
    field: Id,
    replace: Id,

    fn has(ids: Ids, which: Id) bool {
        return which != .none and (which == ids.field or which == ids.replace or ids.part(which) != null);
    }

    fn part(ids: Ids, which: Id) ?Part {
        for (std.enums.values(Part)) |p| if (partId(ids.bar, p) == which) return p;
        return null;
    }
};

/// Whether bar `id`'s chevron was clicked, or Space or Enter pressed on
/// it, this frame: the replace row flips.
/// The event at which the chevron flips the replace row this frame: its
/// click's release, or the Space or Enter sent to it; null when it
/// doesn't. Before it the row is as it was, from it on the other way:
/// the bar's keys and an app's routing (`takes`) agree on each.
fn chevronAt(f: *const Ui.Frame, id: Id, find: *const Find, opts: Options) ?usize {
    if (!chevronUsed(f, id, find, opts)) return null;
    const chev = partId(id, .chevron);
    const i = f.interaction(chev);
    if (i.clicked) return releaseAt(f);
    // As `common.keyPressed` has it: no repeats, no Ctrl, Alt or Super.
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and !e.key.repeat and (e.key.sym == .space or e.key.sym == .enter) and common.sentTo(f, n, chev, i)) {
        const m = e.key.mods;
        if (!(m.ctrl or m.alt or m.super)) return n;
    };
    unreachable; // `chevronUsed` found one
}

fn chevronUsed(f: *const Ui.Frame, id: Id, find: *const Find, opts: Options) bool {
    const chev = partId(id, .chevron);
    return opts.replace and find.revealed and common.activated(f, chev, f.interaction(chev));
}

/// A hidden bar with the focus in it gives it back to the widget that
/// had it before.
fn giveBack(f: *Ui.Frame, st: *State, ids: Ids, revealed: bool) error{OutOfMemory}!void {
    if (revealed) return;
    const in = f.input orelse return;
    if (ids.has(in.focused)) f.focus(st.outside);
}

/// One frame's events, applied to the bar in order.
const Events = struct {
    f: *Ui.Frame,
    find: *Find,
    ids: Ids,
    changes: *std.ArrayList(Change),
    can_go: bool,
    /// The event that first edited the query; max for none.
    query_at: usize,
    /// The fields' texts before each event (`text_input.Result.texts`;
    /// one for a field not built).
    queries: []const []const u8,
    replacements: []const []const u8,
    /// `Options.replace`, `Find.replacing` as the frame began, and the
    /// event the chevron flipped it at (`chevronAt`): `replacingAt`.
    replace: bool,
    replacing_was: bool,
    flip: ?usize,
    /// `Options.select_all`.
    select_all: bool,
    /// `Options.ctrl_g`.
    ctrl_g: bool,
    closed: bool = false,

    /// Whether the replace row shows at event `n`: replaces are asked
    /// only then.
    fn replacingAt(fr: *const Events, n: usize) bool {
        const flipped = fr.flip != null and n >= fr.flip.?;
        return fr.replace and fr.replacing_was != flipped;
    }

    /// The texts as they were at event `n`.
    fn textsAt(fr: *const Events, n: usize) Texts {
        return .{
            .query = fr.queries[@min(n, fr.queries.len - 1)],
            .replacement = fr.replacements[@min(n, fr.replacements.len - 1)],
        };
    }

    fn run(fr: *Events, ins: []const Interaction) error{OutOfMemory}!void {
        const f = fr.f;
        // One click a frame (`Ui.begin` gives each its own, #534): at
        // the last left release.
        var clicked: ?Part = null;
        for (std.enums.values(Part)) |p| if (ins[@backingInt(p)].clicked) {
            clicked = p;
        };
        const release = releaseAt(f);
        for (f.events, 0..) |e, n| {
            if (fr.closed) break;
            if (n == fr.query_at) try fr.add(.query);
            if (n == release) if (clicked) |p| try fr.apply(p, n);
            if (e != .key) continue;
            const to = if (f.targets.len == f.events.len) f.targets[n] else if (f.input) |in| in.focused else Id.none;
            if (!fr.ids.has(to)) continue;
            const place: Place = if (to == fr.ids.field) .field else if (to == fr.ids.replace) .replace else .control;
            switch (actOn(e.key, place, .{ .replacing = fr.replacingAt(n), .select_all = fr.select_all, .ctrl_g = fr.ctrl_g }) orelse continue) {
                .press => try fr.press(to, n),
                .part => |p| if (p != .close) try fr.apply(p, n) else if (!f.escape_taken) {
                    f.escape_taken = true;
                    try fr.apply(.close, n);
                },
            }
        }
    }

    /// Space or Enter on control `to`.
    fn press(fr: *Events, to: Id, n: usize) error{OutOfMemory}!void {
        const p = fr.ids.part(to) orelse return;
        if (p != .chevron) try fr.apply(p, n); // flipped before the layout
    }

    /// Control `p` used by event `n`.
    fn apply(fr: *Events, p: Part, n: usize) error{OutOfMemory}!void {
        switch (p) {
            .chevron => {},
            .match_case, .whole_word, .regex => {
                const v = flag(fr.find, p);
                v.* = !v.*;
                try fr.add(.options);
            },
            .previous, .next, .replace, .replace_all, .select_all => {
                if ((p == .replace or p == .replace_all) and !fr.replacingAt(n)) return;
                // Something to go to: matches for the query the count is
                // for, or a query changed before this (searched first).
                const texts = fr.textsAt(n);
                if (texts.query.len == 0 or !(fr.can_go or fr.query_at < n)) return;
                try fr.add(switch (p) {
                    .previous => .previous,
                    .next => .next,
                    .replace => .{ .replace = texts },
                    .select_all => .{ .select_all = texts },
                    else => .{ .replace_all = texts },
                });
            },
            .close => {
                fr.closed = true;
                try fr.add(.closed);
            },
        }
    }

    fn add(fr: *Events, c: Change) error{OutOfMemory}!void {
        try fr.changes.append(fr.f.arena, c);
    }
};

/// The event a click this frame came with: the last left release (one
/// click a frame: `Ui.begin` gives each its own, #534).
fn releaseAt(f: *const Ui.Frame) usize {
    var at_event = f.events.len;
    for (f.events, 0..) |e, k| if (e == .pointer_button and e.pointer_button.button == .left and !e.pointer_button.pressed) {
        at_event = k;
    };
    return at_event;
}

/// The first event that could have edited field `field`: text, a paste,
/// an editing key, a middle-click paste sent to it. The field said it
/// changed; this says when.
fn firstEdit(f: *const Ui.Frame, field: Id) usize {
    for (f.events, 0..) |e, n| {
        const to = if (f.targets.len == f.events.len) f.targets[n] else if (f.input) |in| in.focused else Id.none;
        if (to != field) continue;
        switch (e) {
            .text, .paste => return n,
            .pointer_button => |b| if (b.button == .middle and b.pressed) return n,
            .key => |k| if (k.pressed) switch (k.sym) {
                .backspace, .delete => return n,
                .x, .v, .z, .y => if (k.mods.ctrl) return n,
                else => {},
            },
            else => {},
        }
    }
    return 0;
}

/// Marks field `field`'s node (described this frame) invalid.
fn markInvalid(f: *Ui.Frame, field: Id) void {
    if (nodeOf(f, field)) |n| n.state.invalid = true;
}

/// The node of widget `which` described this frame, the latest.
fn nodeOf(f: *Ui.Frame, which: Id) ?*Node {
    var k = f.semantics.nodes.items.len;
    while (k > 0) {
        k -= 1;
        const n = &f.semantics.nodes.items[k];
        if (n.id == which) return n;
    }
    return null;
}

/// A square control showing `what` (null for nothing: the chevron draws
/// its own): hover fill, focus ring, muted while disabled.
fn iconFace(f: *Ui.Frame, id: Id, r: Rect, i: Interaction, what: ?icons.Icon, disabled: bool) error{OutOfMemory}!void {
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    const hot = try common.transition(f, .of(id, @src(), 0), !disabled and (i.hovered or i.active));
    if (hot > 0) try f.draw(.{ .rect = .{ .bounds = r, .color = c.control_hover.fade(hot), .radius = .all(radius) } });
    if (i.focused) try common.focusRing(f, r, radius);
    if (what) |w| try icon.icon(f, r, w, .{ .size = icon_size, .weight = icon_weight, .color = if (disabled) c.text_muted else c.text });
}

/// What the count says: the caller's error, nothing for no query, "No
/// results", "3 of 12", "12 results". In `arena`.
fn countText(arena: std.mem.Allocator, empty_query: bool, opts: Options) error{OutOfMemory}![]const u8 {
    if (opts.problem.len > 0) return opts.problem;
    if (empty_query) return "";
    const n = opts.count;
    if (n.total == 0) return if (n.searching) "Searching" else "No results";
    const least = if (n.searching) "at least " else "";
    if (n.current) |cur| if (cur < n.total) return std.fmt.allocPrint(arena, "{d} of {s}{d}", .{ cur + 1, least, n.total });
    const plural = if (n.total == 1) "" else "s";
    if (n.searching) return std.fmt.allocPrint(arena, "At least {d} result{s}", .{ n.total, plural });
    return std.fmt.allocPrint(arena, "{d} result{s}", .{ n.total, plural });
}

/// A find bar's size for layout (`layout.Content`): as wide as it likes,
/// and its height as `findBar` will show it this frame (one row or two,
/// times how far it is revealed; the chevron's click this frame
/// counted). Give it the same `src`, `find` and
/// options as the bar, at the same place in the id scopes. Valid for the
/// frame.
pub fn content(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, find: *const Find, opts: Options) error{OutOfMemory}!layout.Content {
    const id = f.id(src, opts.key);
    const g = geometry(f, opts, try countText(f.arena, find.query.items.len == 0, opts));
    // The chevron used this frame flips the row in the bar: so here.
    const full = g.fullHeight(opts.replace and (find.replacing != chevronUsed(f, id, find, opts)));
    const t = try info_bar.reveal(f, id, find.revealed);
    const min = g.fixed + @round(120 * f.scale);
    return common.fixedContent(f, min, shownOf(full, find.revealed, t));
}

/// The pixels of a bar `full` high shown at reveal progress `t`. While
/// revealed at least one, so the field is built from the frame `show`
/// opens it in: typing sent to it right after the shortcut
/// (`Frame.focusAfter`) lands there, though the slide starts at 0.
fn shownOf(full: f32, revealed: bool, t: f32) f32 {
    const px = @round(full * t);
    return if (revealed) @max(@min(1, full), px) else px;
}

/// The icons' size, logical pixels, and their strokes' weight, as the
/// info bar's.
const icon_size = 16;
const icon_weight = 1.5;
/// The option toggles' weight: Lucide's own. Theirs are letters with
/// counters and gaps a grid unit wide (whole_word's "ab"), which a
/// heavier stroke fills in at 16 px.
const toggle_weight = 1;

/// Where a bar's parts go (pixels).
const Geometry = struct {
    pad: f32,
    gap: f32,
    ctl: f32,
    chevron: f32,
    count: f32,
    /// The count's width for most counts: a longer text (an error) is
    /// cut to it before the count is left out.
    count_min: f32,
    /// Replace's and Replace All's widths.
    buttons: [2]f32,
    /// The find row's width less the field's.
    fixed: f32,

    fn fullHeight(g: Geometry, replacing: bool) f32 {
        return 2 * g.pad + g.ctl + if (replacing) g.gap + g.ctl else 0;
    }

    /// The parts a bar `width` wide has room for. Left out, one at a
    /// time, until each field keeps room for some text (`min_text`): the
    /// count first (a long one, an error, cut to most counts' width
    /// before), as GNOME Text Editor's bar, then the option
    /// toggles, previous and next, the chevron, close; in the replace
    /// row Replace All, then Replace. The field is always there, and
    /// what's left out still answers its keys.
    fn fit(g: Geometry, width: f32, replace: bool, replacing: bool, toggle: f32) Fit {
        const min_text = 2 * g.ctl;
        var k: Fit = .{ .chevron = replace, .count_w = g.count, .replace_one = replacing, .replace_all = replacing };
        const avail = width - 2 * g.pad;
        while (true) {
            const used = (if (k.chevron) g.chevron + g.gap else 0) + (if (k.close) g.ctl + g.gap else 0) +
                (if (k.steps) 2 * g.ctl + g.gap else 0) + (if (k.count) k.count_w + g.gap else 0);
            const need = min_text + if (k.toggles) toggles.len * toggle else 0;
            if (avail - used >= need) break;
            if (k.count and k.count_w > g.count_min) {
                k.count_w = @max(g.count_min, k.count_w - (need - (avail - used)));
            } else if (k.count) k.count = false else if (k.toggles) k.toggles = false else if (k.steps) k.steps = false else if (k.chevron) k.chevron = false else if (k.close) k.close = false else break;
        }
        while (k.replace_one or k.replace_all) {
            const field_x = if (k.chevron) g.chevron + g.gap else 0;
            const used = field_x + (if (k.replace_all) g.buttons[1] + g.gap else 0) + (if (k.replace_one) g.buttons[0] + g.gap else 0);
            if (avail - used >= min_text) break;
            if (k.replace_all) k.replace_all = false else k.replace_one = false;
        }
        return k;
    }
};

/// What a find bar has room for (`Geometry.fit`).
const Fit = struct {
    chevron: bool,
    toggles: bool = true,
    count: bool = true,
    /// The count's width while it's there.
    count_w: f32,
    steps: bool = true,
    close: bool = true,
    replace_one: bool,
    replace_all: bool,

    /// Whether control `p` has room.
    fn keeps(k: Fit, p: Part) bool {
        return switch (p) {
            .chevron => k.chevron,
            .match_case, .whole_word, .regex => k.toggles,
            .previous, .next => k.steps,
            .close => k.close,
            .replace => k.replace_one,
            .replace_all => k.replace_all,
            .select_all => false,
        };
    }
};

fn geometry(f: *const Ui.Frame, opts: Options, count_text: []const u8) Geometry {
    const s = f.scale;
    const pad = @round(f.theme.spacing.sm * s);
    const gap = @round(f.theme.spacing.xs * s);
    const ctl = common.controlHeight(f);
    const size = f.theme.text_sizes.body * s;
    const inner = @round(f.theme.spacing.lg * s);
    const widthOf = struct {
        fn of(fr: *const Ui.Frame, text: []const u8, z: f32) f32 {
            return if (fr.faces.len > 0) @ceil(measure.width(fr.faces, text, z)) else 0;
        }
    }.of;
    // Wide enough for most counts, so it doesn't jump as it changes; an
    // error gets its own width, up to a limit (then an ellipsis).
    const count_min = widthOf(f, "000 of 000", size);
    const count = @min(@max(count_min, widthOf(f, count_text, size)), @round(240 * s));
    const chevron = if (opts.replace) @round(ctl * 0.75) else 0;
    const fixed = 2 * pad + (if (opts.replace) chevron + gap else 0) + count + gap + 3 * ctl + 2 * gap;
    return .{
        .pad = pad,
        .gap = gap,
        .ctl = ctl,
        .chevron = chevron,
        .count = count,
        .count_min = @min(count_min, count),
        .buttons = .{ widthOf(f, "Replace", size) + 2 * inner, widthOf(f, "Replace All", size) + 2 * inner },
        .fixed = fixed,
    };
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Role = @import("../core/semantics.zig").Role;
const Theme = @import("../core/theme.zig").Theme;

const at: Rect = .{ .x = 10, .y = 10, .w = 460, .h = 0 };
/// Where the scene's "Elsewhere" button is built: one id in every frame.
const elsewhere_src = struct {
    fn site() std.builtin.SourceLocation {
        return @src();
    }
}.site();
/// Where the scene's bar is built: its id, for tests asking before.
const bar_src = struct {
    fn site() std.builtin.SourceLocation {
        return @src();
    }
}.site();

/// A find bar in a test Ui, under a button standing for the text it
/// searches (where the focus comes from and goes back to).
const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    find: Find = .{},
    opts: Options = .{ .count = .{ .current = 2, .total = 12 } },
    last: Result = .{},
    /// `content`'s height at the bar's width, asked before the bar.
    measured: f32 = 0,
    /// Where the bar goes.
    rect: Rect = at,

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(480, 200, 1);
        _ = try @import("button.zig").button(&s.f, elsewhere_src, .{ .x = 10, .y = 160, .w = 80, .h = 24 }, "Elsewhere", .{});
        const here = bar_src;
        const c = try content(&s.f, here, &s.find, s.opts);
        s.measured = c.height(c.ctx, s.rect.w);
        try testing.expect(c.min_width > 0 and c.max_width >= c.min_width);
        s.last = try findBar(&s.f, here, s.rect, testing.allocator, &s.find, s.opts);
        try s.f.end();
    }

    /// A frame long after the last: any slide is over.
    fn settle(s: *Scene) !void {
        s.t.ui.clock_ms += 1000;
        try s.frame();
    }

    fn node(s: *const Scene, role: Role, name: []const u8) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and (name.len == 0 or std.mem.eql(u8, n.label, name))) return n;
        return null;
    }

    fn focusedLabel(s: *const Scene) []const u8 {
        for (s.f.semantics.nodes.items) |n| if (n.state.focused) return n.label;
        return "";
    }

    fn press(s: *Scene, role: Role, name: []const u8) void {
        const b = s.node(role, name).?.bounds;
        t_ui.click(&s.t.ui, b.x + b.w / 2, b.y + b.h / 2);
    }

    /// Opens the bar from "Elsewhere" (focused), the field focused.
    fn open(s: *Scene, replace: bool) !void {
        try s.frame();
        s.press(.button, "Elsewhere");
        try s.frame();
        s.find.show(replace);
        try s.frame();
        try s.frame();
    }

    fn expectChanges(s: *const Scene, want: []const std.meta.Tag(Change)) !void {
        try testing.expectEqual(want.len, s.last.changes.len);
        for (want, s.last.changes) |w, c| try testing.expectEqual(w, std.meta.activeTag(c));
    }

    fn deinit(s: *Scene) void {
        s.find.deinit(testing.allocator);
        s.t.deinit();
    }
};

fn scene(s: *Scene) !void {
    s.* = .{};
    try s.t.init();
    s.t.ui.reduced_motion = true;
}

test "#455: the bar is a group: the field, toggles with their keys, the count as a status, previous, next, close; the replace row only when replacing" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "w");
    try s.open(false);
    const bar = s.node(.group, "Find").?;
    try testing.expectEqual(s.last.height, bar.bounds.h);
    try testing.expect(s.last.height > 0);
    try testing.expect(s.node(.text_input, "Find") != null);
    inline for (.{ "Match Case", "Match Whole Word", "Use Regular Expression" }, .{ "Alt+C", "Alt+W", "Alt+R" }) |name, keys| {
        const n = s.node(.toggle_button, name).?;
        try testing.expectEqualStrings(keys, n.shortcut);
        try testing.expect(!n.state.pressed);
    }
    try testing.expectEqualStrings("3 of 12", s.node(.status, "").?.label);
    try testing.expectEqualStrings("Shift+Enter", s.node(.button, "Previous Match").?.shortcut);
    try testing.expectEqualStrings("Enter", s.node(.button, "Next Match").?.shortcut);
    try testing.expect(s.node(.button, "Close") != null);
    const chev = s.node(.button, "Toggle Replace").?;
    try testing.expect(chev.state.expandable and !chev.state.expanded);
    try testing.expect(s.node(.text_input, "Replace") == null);
    // Everything in it is under the group.
    for (s.f.semantics.nodes.items) |n| if (!std.mem.eql(u8, n.label, "Elsewhere") and n.role != .window and !std.mem.eql(u8, n.label, "Find")) {
        try testing.expect(n.parent != null);
    };
    // Replacing: its field and buttons; the bar taller.
    const short = s.last.height;
    s.find.replacing = true;
    try s.frame();
    try testing.expect(s.node(.text_input, "Replace") != null);
    try testing.expect(s.node(.button, "Replace") != null and s.node(.button, "Replace All") != null);
    try testing.expect(s.node(.button, "Toggle Replace").?.state.expanded);
    try testing.expect(s.last.height > short);
    // Not offered: no chevron, no replace row.
    s.opts.replace = false;
    try s.frame();
    try testing.expect(s.node(.button, "Toggle Replace") == null and s.node(.text_input, "Replace") == null);
}

test "#627: at any width every control the bar builds lies inside its rect, the field always there" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "w");
    try s.open(false);
    for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ true, true } }) |mode| {
        s.opts.replace = mode[0];
        s.find.replacing = mode[1];
        var w: f32 = 2;
        while (w <= 600) : (w += 1) {
            const r: Rect = .{ .x = 10, .y = 10, .w = w, .h = 0 };
            s.f = try s.t.frame(640, 200, 1);
            const regions_from = s.f.input.?.next.items.len;
            const nodes_from = s.f.semantics.nodes.items.len;
            s.last = try findBar(&s.f, @src(), r, testing.allocator, &s.find, s.opts);
            const inside = struct {
                fn of(b: Rect, in: Rect) bool {
                    return b.x >= in.x - 0.01 and b.x + b.w <= in.x + in.w + 0.01 and b.w >= 0;
                }
            }.of;
            for (s.f.semantics.nodes.items[nodes_from..]) |n| if (!inside(n.bounds, r)) {
                std.debug.print("width {d} (replace {}, replacing {}): node {t} \"{s}\" at x {d} w {d}\n", .{ w, mode[0], mode[1], n.role, n.label, n.bounds.x, n.bounds.w });
                return error.OutsideTheBar;
            };
            for (s.f.input.?.next.items[regions_from..]) |reg| if (!inside(reg.rect, r)) {
                std.debug.print("width {d} (replace {}, replacing {}): region at x {d} w {d}\n", .{ w, mode[0], mode[1], reg.rect.x, reg.rect.w });
                return error.OutsideTheBar;
            };
            var field = false;
            for (s.f.semantics.nodes.items[nodes_from..]) |n| field = field or (n.role == .text_input and std.mem.eql(u8, n.label, "Find"));
            try testing.expect(field);
            try s.f.end();
        }
    }
    // Wide enough, nothing is left out.
    try testing.expect(s.node(.status, "") != null and s.node(.button, "Replace All") != null and s.node(.toggle_button, "Match Case") != null);
}

test "#629: an app's own F3 and Alt+C, routed before the bar is built, skip the keys the bar takes and run elsewhere" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "x");
    try s.open(false);
    const App = struct {
        /// Runs the app's bindings for the frame's keys the bar won't take.
        fn route(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, find: *const Find, opts: Options) usize {
            var ran: usize = 0;
            for (f.events, 0..) |e, n| {
                if (e != .key or !e.key.pressed) continue;
                if (takes(f, src, opts, find, n)) continue;
                if (e.key.sym == .f3 or (e.key.sym == .c and e.key.mods.alt)) ran += 1;
            }
            return ran;
        }
    };
    // To the bar's field: the bar's, not the app's.
    t_ui.key(&s.t.ui, .f3);
    t_ui.keyWith(&s.t.ui, .c, .{ .alt = true });
    s.f = try s.t.frame(480, 200, 1);
    const here = bar_src;
    try testing.expectEqual(0, App.route(&s.f, here, &s.find, s.opts));
    try testing.expectEqual(Place.field, owns(&s.f, here, s.opts, s.last.field).?);
    s.last = try findBar(&s.f, here, at, testing.allocator, &s.find, s.opts);
    try s.f.end();
    try testing.expect(s.find.match_case); // the bar took Alt+C
    // Elsewhere: the app's.
    try s.frame();
    s.press(.button, "Elsewhere");
    try s.frame();
    t_ui.key(&s.t.ui, .f3);
    t_ui.keyWith(&s.t.ui, .c, .{ .alt = true });
    s.f = try s.t.frame(480, 200, 1);
    try testing.expectEqual(2, App.route(&s.f, here, &s.find, s.opts));
    try s.f.end();
}

test "#629: the field's id is known before the bar's first frame, and is the one it builds" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    s.f = try s.t.frame(480, 200, 1);
    const here = bar_src;
    const field = fieldOf(&s.f, here, s.opts);
    try testing.expectEqual(Place.field, owns(&s.f, here, s.opts, field).?);
    try testing.expectEqual(null, owns(&s.f, here, s.opts, s.f.id(@src(), 0)));
    s.last = try findBar(&s.f, here, at, testing.allocator, &s.find, s.opts);
    try s.f.end();
    try testing.expectEqual(field, s.last.field);
    // Every key the bar acts on is in the table, nothing else.
    const k = struct {
        fn of(key: Key, mods: @import("../platform/key.zig").Mods) Event.Key {
            return .{ .sym = key, .code = 0, .mods = mods, .pressed = true };
        }
    }.of;
    try testing.expect((actOn(k(.enter, .{}), .field, offersOf(&s.find, s.opts)) != null) and (actOn(k(.enter, .{ .shift = true }), .field, offersOf(&s.find, s.opts)) != null));
    try testing.expect((actOn(k(.enter, .{ .ctrl = true, .alt = true }), .replace, offersOf(&s.find, s.opts)) != null));
    try testing.expect((actOn(k(.g, .{ .ctrl = true }), .control, offersOf(&s.find, s.opts)) != null) and (actOn(k(.f3, .{ .shift = true }), .replace, offersOf(&s.find, s.opts)) != null));
    try testing.expect((actOn(k(.r, .{ .alt = true }), .field, offersOf(&s.find, s.opts)) != null) and (actOn(k(.escape, .{}), .control, offersOf(&s.find, s.opts)) != null));
    try testing.expect(!(actOn(k(.a, .{}), .field, offersOf(&s.find, s.opts)) != null) and !(actOn(k(.c, .{ .ctrl = true }), .field, offersOf(&s.find, s.opts)) != null) and !(actOn(k(.enter, .{ .ctrl = true }), .field, offersOf(&s.find, s.opts)) != null));
}

test "#627: a focused control the bar narrows out of room hands the focus to the find field; Escape still closes" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "x");
    try s.open(true);
    for ([_][]const u8{ "Match Case", "Next Match", "Replace All" }, [_]f32{ 150, 110, 150 }) |name, w| {
        s.rect = at;
        try s.frame();
        s.press(if (std.mem.eql(u8, name, "Match Case")) .toggle_button else .button, name);
        try s.frame();
        if (std.mem.eql(u8, name, "Match Case")) s.find.match_case = false; // the click flipped it
        try testing.expectEqualStrings(name, s.focusedLabel());
        s.rect.w = w;
        try s.frame();
        try testing.expect(s.node(.toggle_button, name) == null and s.node(.button, name) == null);
        try s.frame();
        try testing.expectEqualStrings("Find", s.focusedLabel());
    }
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try s.expectChanges(&.{.closed});
}

test "#455: show focuses the field, its text selected; Escape closes and gives the focus back to where it came from" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.frame();
    try testing.expect(s.node(.group, "Find") == null);
    try s.find.query.appendSlice(testing.allocator, "old");
    try s.open(false);
    try testing.expectEqualStrings("Find", s.focusedLabel());
    try testing.expect(s.last.focused);
    const field = s.node(.text_input, "Find").?;
    try testing.expectEqual(3, field.caret.?.at);
    try testing.expectEqual(0, field.caret.?.anchor);
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try s.expectChanges(&.{.closed});
    try testing.expect(!s.find.revealed);
    try s.frame();
    try testing.expectEqualStrings("Elsewhere", s.focusedLabel());
    try testing.expect(s.node(.group, "Find") == null);
    // The close button: the same.
    try s.open(false);
    s.press(.button, "Close");
    try s.frame();
    try s.expectChanges(&.{.closed});
    try s.frame();
    try testing.expectEqualStrings("Elsewhere", s.focusedLabel());
    // Hidden by the caller while the field has focus: the focus goes back too.
    try s.open(false);
    s.find.revealed = false;
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("Elsewhere", s.focusedLabel());
}

test "#455: typing and Enter in one frame: the query, then next, in event order; Shift+Enter is previous" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.open(false);
    t_ui.typeText(&s.t.ui, "ab");
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try s.expectChanges(&.{ .query, .next });
    try testing.expectEqualStrings("ab", s.find.query.items);
    t_ui.keyWith(&s.t.ui, .enter, .{ .shift = true });
    try s.frame();
    try s.expectChanges(&.{.previous});
    // Enter, then typing: that order.
    t_ui.key(&s.t.ui, .enter);
    t_ui.typeText(&s.t.ui, "c");
    try s.frame();
    try s.expectChanges(&.{ .next, .query });
    try s.frame();
    try s.expectChanges(&.{});
}

test "#455: next with no matches: Enter and the buttons give nothing, they're disabled, the count says No results and the field is invalid" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "zz");
    s.opts.count = .{ .total = 0 };
    try s.open(true);
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try s.expectChanges(&.{});
    for ([_][]const u8{ "Previous Match", "Next Match", "Replace", "Replace All" }) |name| try testing.expect(s.node(.button, name).?.state.disabled);
    try testing.expectEqualStrings("No results", s.node(.status, "").?.label);
    try testing.expect(s.node(.text_input, "Find").?.state.invalid);
    s.press(.button, "Next Match");
    try s.frame();
    try s.expectChanges(&.{});
    s.press(.text_input, "Find");
    try s.frame();
    // The count is for the query before this frame's typing: Enter
    // after typing still goes next (the caller searches first).
    t_ui.typeText(&s.t.ui, "a");
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try s.expectChanges(&.{ .query, .next });
    // An empty query is no search: nothing said, nothing invalid.
    s.find.query.clearRetainingCapacity();
    try s.frame();
    try testing.expectEqualStrings("", s.node(.status, "").?.label);
    try testing.expect(!s.node(.text_input, "Find").?.state.invalid);
}

test "#455: the count reads as the caller gives it: 3 of 12, 12 results, 1 result, No results" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "x");
    try s.open(false);
    const cases = [_]struct { Count, []const u8 }{
        .{ .{ .current = 2, .total = 12 }, "3 of 12" },
        .{ .{ .total = 12 }, "12 results" },
        .{ .{ .total = 1 }, "1 result" },
        .{ .{ .total = 0 }, "No results" },
        // A current past the total is the caller's slip: counted as none.
        .{ .{ .current = 12, .total = 12 }, "12 results" },
    };
    for (cases) |c| {
        s.opts.count = c[0];
        try s.frame();
        try testing.expectEqualStrings(c[1], s.node(.status, "").?.label);
    }
}

test "#628: a search still running: Searching with nothing found, the field not invalid; at least the total found so far" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "x");
    try s.open(false);
    const cases = [_]struct { Count, []const u8, bool }{
        .{ .{ .total = 0, .searching = true }, "Searching", false },
        .{ .{ .current = 2, .total = 120, .searching = true }, "3 of at least 120", true },
        .{ .{ .total = 120, .searching = true }, "At least 120 results", true },
        .{ .{ .total = 1, .searching = true }, "At least 1 result", true },
        // Done: the counts as before.
        .{ .{ .total = 0 }, "No results", false },
    };
    for (cases) |c| {
        s.opts.count = c[0];
        try s.frame();
        try testing.expectEqualStrings(c[1], s.node(.status, "").?.label);
        const field = s.node(.text_input, "Find").?;
        try testing.expectEqual(!c[0].searching and c[0].total == 0, field.state.invalid);
        try testing.expectEqual(c[2], !s.node(.button, "Next Match").?.state.disabled);
    }
}

test "#455: the caller's error is shown and announced in the count's place, the field invalid, Enter going nowhere" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "(a");
    s.opts.problem = "Unclosed group";
    s.opts.count = .{};
    try s.open(false);
    try testing.expectEqualStrings("Unclosed group", s.node(.status, "").?.label);
    try testing.expect(s.node(.text_input, "Find").?.state.invalid);
    var red = false;
    for (s.f.list.commands.items) |c| if (c == .glyph) {
        red = red or std.meta.eql(c.glyph.color, s.f.theme.colors.invalid);
    };
    try testing.expect(red);
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try s.expectChanges(&.{});
}

test "#455: Alt+C, Alt+W, Alt+R and clicks flip the options, each an options change; the toggles show it" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.open(false);
    t_ui.keyWith(&s.t.ui, .c, .{ .alt = true });
    try s.frame();
    try s.expectChanges(&.{.options});
    try testing.expect(s.find.match_case);
    try testing.expect(s.node(.toggle_button, "Match Case").?.state.pressed);
    t_ui.keyWith(&s.t.ui, .w, .{ .alt = true });
    t_ui.keyWith(&s.t.ui, .r, .{ .alt = true });
    try s.frame();
    try s.expectChanges(&.{ .options, .options });
    try testing.expect(s.find.whole_word and s.find.regex);
    try testing.expect(s.node(.toggle_button, "Use Regular Expression").?.state.pressed);
    s.press(.toggle_button, "Match Case");
    try s.frame();
    try s.expectChanges(&.{.options});
    try testing.expect(!s.find.match_case);
    try testing.expect(!s.node(.toggle_button, "Match Case").?.state.pressed);
    // Space on the focused toggle (the click focused it).
    t_ui.key(&s.t.ui, .space);
    try s.frame();
    try s.expectChanges(&.{.options});
    try testing.expect(s.find.match_case);
}

test "#455: a key and a click in one frame come in the order they came" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.open(false);
    t_ui.keyWith(&s.t.ui, .c, .{ .alt = true });
    s.press(.button, "Next Match");
    try s.frame();
    try s.expectChanges(&.{ .options, .next });
    s.press(.text_input, "Find");
    try s.frame();
    s.press(.button, "Previous Match");
    t_ui.keyWith(&s.t.ui, .w, .{ .alt = true }); // to the button the click focused: still the bar
    try s.frame();
    try s.expectChanges(&.{ .previous, .options });
    try testing.expect(s.find.match_case and s.find.whole_word);
}

test "#455: F3 and Ctrl+G go next, with Shift previous, while the bar has focus; not elsewhere" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.open(false);
    t_ui.key(&s.t.ui, .f3);
    t_ui.keyWith(&s.t.ui, .f3, .{ .shift = true });
    t_ui.keyWith(&s.t.ui, .g, .{ .ctrl = true });
    t_ui.keyWith(&s.t.ui, .g, .{ .ctrl = true, .shift = true });
    try s.frame();
    try s.expectChanges(&.{ .next, .previous, .next, .previous });
    s.press(.button, "Next Match");
    try s.frame();
    try s.expectChanges(&.{.next});
    s.press(.button, "Elsewhere");
    try s.frame();
    try testing.expect(!s.last.focused);
    t_ui.key(&s.t.ui, .f3);
    try s.frame();
    try s.expectChanges(&.{});
}

test "#923: with ctrl_g off, Ctrl+G and Shift+Ctrl+G are the app's: the bar neither steps nor says it takes them; F3 and Enter still step" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    s.opts.ctrl_g = false;
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.open(false);
    t_ui.keyWith(&s.t.ui, .g, .{ .ctrl = true });
    t_ui.keyWith(&s.t.ui, .g, .{ .ctrl = true, .shift = true });
    t_ui.key(&s.t.ui, .f3);
    t_ui.key(&s.t.ui, .enter);
    s.f = try s.t.frame(480, 200, 1);
    try testing.expect(!takes(&s.f, bar_src, s.opts, &s.find, 0));
    try testing.expect(!takes(&s.f, bar_src, s.opts, &s.find, 1));
    try testing.expect(takes(&s.f, bar_src, s.opts, &s.find, 2));
    try testing.expect(takes(&s.f, bar_src, s.opts, &s.find, 3));
    s.last = try findBar(&s.f, bar_src, at, testing.allocator, &s.find, s.opts);
    try s.f.end();
    try s.expectChanges(&.{ .next, .next });
}

test "#455: in the replace field Enter replaces one and Ctrl+Alt+Enter all; the buttons do the same" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.open(true);
    s.press(.text_input, "Replace");
    try s.frame();
    t_ui.typeText(&s.t.ui, "b");
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try s.expectChanges(&.{.replace});
    try testing.expectEqualStrings("b", s.find.replacement.items);
    t_ui.keyWith(&s.t.ui, .enter, .{ .ctrl = true, .alt = true });
    try s.frame();
    try s.expectChanges(&.{.replace_all});
    s.press(.button, "Replace");
    try s.frame();
    try s.expectChanges(&.{.replace});
    s.press(.button, "Replace All");
    try s.frame();
    try s.expectChanges(&.{.replace_all});
}

test "review of #658: Ctrl+Alt+Enter in the find field, then a click opening the replace row, in one frame: the key is the app's, the bar replaces nothing" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.open(false);
    t_ui.keyWith(&s.t.ui, .enter, .{ .ctrl = true, .alt = true });
    s.press(.button, "Toggle Replace");
    s.f = try s.t.frame(480, 200, 1);
    try testing.expect(!takes(&s.f, bar_src, s.opts, &s.find, 0));
    s.last = try findBar(&s.f, bar_src, at, testing.allocator, &s.find, s.opts);
    try s.f.end();
    try testing.expect(s.find.replacing); // the click opened it
    try s.expectChanges(&.{});
}

test "review of #658 on main: takes after the bar is built answers as before it: the chevron's flip isn't counted twice" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.open(false);
    t_ui.keyWith(&s.t.ui, .enter, .{ .ctrl = true, .alt = true });
    s.press(.button, "Toggle Replace");
    s.f = try s.t.frame(480, 200, 1);
    const before = takes(&s.f, bar_src, s.opts, &s.find, 0);
    s.last = try findBar(&s.f, bar_src, at, testing.allocator, &s.find, s.opts);
    try testing.expect(s.find.replacing);
    try testing.expectEqual(before, takes(&s.f, bar_src, s.opts, &s.find, 0));
    try testing.expect(!takes(&s.f, bar_src, s.opts, &s.find, 0));
    try s.f.end();
}

test "review of #658 on main: the chevron flips at the Enter that presses it, not at a Ctrl+Enter before" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.open(false);
    s.press(.button, "Toggle Replace"); // focus on the chevron, the row open
    try s.frame();
    try testing.expect(s.find.replacing);
    t_ui.keyWith(&s.t.ui, .enter, .{ .ctrl = true });
    t_ui.key(&s.t.ui, .enter);
    s.f = try s.t.frame(480, 200, 1);
    try testing.expectEqual(@as(?usize, 1), chevronAt(&s.f, s.f.id(bar_src, s.opts.key), &s.find, s.opts));
    s.last = try findBar(&s.f, bar_src, at, testing.allocator, &s.find, s.opts);
    try s.f.end();
}

test "review of #650: without Options.select_all, Alt+Enter is the app's and the field doesn't offer it" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.open(false);
    t_ui.keyWith(&s.t.ui, .enter, .{ .alt = true });
    try s.frame();
    try s.expectChanges(&.{});
    try testing.expect(std.mem.indexOf(u8, s.node(.text_input, "Find").?.description, "Alt+Enter") == null);
    const alt_enter: Event.Key = .{ .sym = .enter, .code = 0, .mods = .{ .alt = true }, .pressed = true };
    try testing.expect(!(actOn(alt_enter, .field, offersOf(&s.find, s.opts)) != null));
    s.opts.select_all = true;
    try testing.expect((actOn(alt_enter, .field, offersOf(&s.find, s.opts)) != null));
}

test "review of #650: Ctrl+Alt+Enter in the find field is the bar's only while the replace row shows; the bar's own background takes nothing" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    const all: Event.Key = .{ .sym = .enter, .code = 0, .mods = .{ .ctrl = true, .alt = true }, .pressed = true };
    try testing.expect(!(actOn(all, .field, offersOf(&s.find, s.opts)) != null));
    s.find.replacing = true;
    try testing.expect((actOn(all, .field, offersOf(&s.find, s.opts)) != null));
    s.opts.replace = false;
    try testing.expect(!(actOn(all, .field, offersOf(&s.find, s.opts)) != null));
    s.f = try s.t.frame(480, 200, 1);
    try testing.expectEqual(null, owns(&s.f, bar_src, s.opts, s.f.id(bar_src, s.opts.key)));
    s.last = try findBar(&s.f, bar_src, at, testing.allocator, &s.find, s.opts);
    try s.f.end();
}

test "#630: Alt+Enter in the find field selects every match, with the query as it was at the key; only with matches" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    s.opts.select_all = true;
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.open(false);
    t_ui.keyWith(&s.t.ui, .enter, .{ .alt = true });
    t_ui.typeText(&s.t.ui, "b");
    try s.frame();
    try s.expectChanges(&.{ .select_all, .query });
    try testing.expectEqualStrings("a", s.last.changes[0].select_all.query);
    try testing.expectEqualStrings("b", s.find.query.items); // show selected "a": typing replaced it
    // Nothing to go to: nothing.
    s.opts.count = .{ .total = 0 };
    try s.frame();
    t_ui.keyWith(&s.t.ui, .enter, .{ .alt = true });
    try s.frame();
    try s.expectChanges(&.{});
    // The field names the key to screen readers.
    try testing.expect(std.mem.indexOf(u8, s.node(.text_input, "Find").?.description, "Alt+Enter") != null);
}

test "#630: Ctrl+Alt+Enter in the find field replaces all while replacing, else nothing" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.find.replacement.appendSlice(testing.allocator, "b");
    try s.open(true);
    t_ui.keyWith(&s.t.ui, .enter, .{ .ctrl = true, .alt = true });
    t_ui.typeText(&s.t.ui, "c");
    try s.frame();
    try s.expectChanges(&.{ .replace_all, .query });
    try testing.expectEqualStrings("a", s.last.changes[0].replace_all.query);
    try testing.expectEqualStrings("b", s.last.changes[0].replace_all.replacement);
    // Its tooltip and node say so.
    try testing.expectEqualStrings("Ctrl+Alt+Enter", s.node(.button, "Replace All").?.shortcut);
    s.find.replacing = false;
    try s.frame();
    t_ui.keyWith(&s.t.ui, .enter, .{ .ctrl = true, .alt = true });
    try s.frame();
    try s.expectChanges(&.{});
}

test "#455: a replace carries the texts it was asked with: typing after Enter in either field, in the same frame, doesn't change them" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.find.replacement.appendSlice(testing.allocator, "x");
    try s.open(true);
    s.press(.text_input, "Replace");
    try s.frame();
    // Enter, then more in the replacement.
    t_ui.key(&s.t.ui, .enter);
    t_ui.typeText(&s.t.ui, "y");
    try s.frame();
    try s.expectChanges(&.{.replace});
    try testing.expectEqualStrings("a", s.last.changes[0].replace.query);
    try testing.expectEqualStrings("x", s.last.changes[0].replace.replacement);
    try testing.expectEqualStrings("xy", s.find.replacement.items);
    // Ctrl+Alt+Enter, then a click on Find and more typed there: the
    // query is the one before, and its change comes after.
    t_ui.keyWith(&s.t.ui, .enter, .{ .ctrl = true, .alt = true });
    s.press(.text_input, "Find");
    t_ui.key(&s.t.ui, .end);
    t_ui.typeText(&s.t.ui, "bc");
    try s.frame();
    try s.expectChanges(&.{ .replace_all, .query });
    try testing.expectEqualStrings("a", s.last.changes[0].replace_all.query);
    try testing.expectEqualStrings("xy", s.last.changes[0].replace_all.replacement);
    try testing.expectEqualStrings("abc", s.find.query.items);
    // Typed first, then Enter: the new texts.
    s.press(.text_input, "Replace");
    try s.frame();
    t_ui.typeText(&s.t.ui, "z");
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try s.expectChanges(&.{.replace});
    try testing.expectEqualStrings("abc", s.last.changes[0].replace.query);
    try testing.expectEqualStrings("xyz", s.last.changes[0].replace.replacement);
}

test "#521: a field typed in both before and after a replace in one frame: the replace has the text at its key" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.find.replacement.appendSlice(testing.allocator, "x");
    try s.open(true);
    s.press(.text_input, "Replace");
    try s.frame();
    // y, Enter, z, Enter, w: "xy", then "xyz".
    t_ui.typeText(&s.t.ui, "y");
    t_ui.key(&s.t.ui, .enter);
    t_ui.typeText(&s.t.ui, "z");
    t_ui.key(&s.t.ui, .enter);
    t_ui.typeText(&s.t.ui, "w");
    try s.frame();
    try s.expectChanges(&.{ .replace, .replace });
    try testing.expectEqualStrings("xy", s.last.changes[0].replace.replacement);
    try testing.expectEqualStrings("xyz", s.last.changes[1].replace.replacement);
    try testing.expectEqualStrings("xyzw", s.find.replacement.items);
}

test "#455: closed while a replace is pending: the replace, then closed; what comes after the close is dropped" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.find.query.appendSlice(testing.allocator, "a");
    try s.open(true);
    s.press(.text_input, "Replace");
    try s.frame();
    t_ui.key(&s.t.ui, .enter);
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try s.expectChanges(&.{ .replace, .closed });
    try testing.expect(!s.find.revealed);
    try s.open(true);
    s.press(.text_input, "Replace");
    try s.frame();
    t_ui.key(&s.t.ui, .escape);
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try s.expectChanges(&.{.closed});
}

test "#455: the chevron shows and hides the replace row; content's height follows" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.open(false);
    const short = s.last.height;
    try testing.expectEqual(short, s.measured);
    s.press(.button, "Toggle Replace");
    try s.frame();
    try testing.expect(s.find.replacing);
    try testing.expect(s.node(.text_input, "Replace") != null);
    try s.expectChanges(&.{});
    try testing.expect(s.last.height > short);
    try testing.expectEqual(s.last.height, s.measured);
    // Space on it (focused by the click) hides the row again.
    t_ui.key(&s.t.ui, .space);
    try s.frame();
    try testing.expect(!s.find.replacing);
    try testing.expectEqual(short, s.last.height);
}

test "#631: with motion on, the shortcut and a letter in one frame and another in the next land in the query" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    s.t.ui.reduced_motion = false;
    try s.frame();
    s.press(.button, "Elsewhere");
    try s.frame();
    // Ctrl+F then "c" in one frame: the app opens the bar at the key and
    // sends what follows to its field, before the bar is built.
    t_ui.keyWith(&s.t.ui, .f, .{ .ctrl = true });
    t_ui.typeText(&s.t.ui, "c");
    s.f = try s.t.frame(480, 200, 1);
    for (s.f.events, 0..) |e, k| if (e == .key and e.key.sym == .f and e.key.mods.ctrl) {
        s.find.show(false);
        s.f.focusAfter(fieldOf(&s.f, bar_src, s.opts), k);
    };
    s.last = try findBar(&s.f, bar_src, at, testing.allocator, &s.find, s.opts);
    try s.f.end();
    s.t.ui.clock_ms += 16;
    t_ui.typeText(&s.t.ui, "a");
    try s.frame();
    try testing.expectEqualStrings("ca", s.find.query.items);
    try testing.expectEqualStrings("Find", s.focusedLabel());
}

test "#631: showAt opens the bar at the shortcut's event before its first frame; Escape gives the focus back to where it came from" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    s.t.ui.reduced_motion = false;
    // The app's text alone, focused; no bar built yet.
    const text = struct {
        fn frame(sc: *Scene) !void {
            sc.f = try sc.t.frame(480, 200, 1);
            _ = try @import("button.zig").button(&sc.f, elsewhere_src, .{ .x = 10, .y = 160, .w = 80, .h = 24 }, "Elsewhere", .{});
        }
    }.frame;
    try text(&s);
    try s.f.end();
    t_ui.click(&s.t.ui, 50, 172);
    try text(&s);
    try s.f.end();
    try testing.expectEqualStrings("Elsewhere", s.focusedLabel());
    t_ui.keyWith(&s.t.ui, .f, .{ .ctrl = true });
    t_ui.typeText(&s.t.ui, "c");
    try text(&s);
    for (s.f.events, 0..) |e, k| if (e == .key and e.key.sym == .f and e.key.mods.ctrl) {
        try showAt(&s.f, bar_src, s.opts, &s.find, false, k);
    };
    s.last = try findBar(&s.f, bar_src, at, testing.allocator, &s.find, s.opts);
    try s.f.end();
    s.t.ui.clock_ms += 1000;
    try s.frame();
    try testing.expectEqualStrings("c", s.find.query.items);
    try testing.expectEqualStrings("Find", s.focusedLabel());
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("Elsewhere", s.focusedLabel());
}

test "#650: showAt with a Tab after the shortcut in the same frame: the typing before it is the query's, the Tab's move kept" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    const two = struct {
        fn frame(sc: *Scene) !void {
            sc.f = try sc.t.frame(480, 200, 1);
            _ = try @import("button.zig").button(&sc.f, elsewhere_src, .{ .x = 10, .y = 160, .w = 80, .h = 24 }, "Elsewhere", .{});
            _ = try @import("button.zig").button(&sc.f, @src(), .{ .x = 100, .y = 160, .w = 80, .h = 24 }, "Other", .{});
        }
    }.frame;
    try two(&s);
    try s.f.end();
    t_ui.click(&s.t.ui, 50, 172);
    try two(&s);
    try s.f.end();
    t_ui.keyWith(&s.t.ui, .f, .{ .ctrl = true });
    t_ui.typeText(&s.t.ui, "c");
    t_ui.key(&s.t.ui, .tab);
    try two(&s);
    for (s.f.events, 0..) |e, k| if (e == .key and e.key.sym == .f and e.key.mods.ctrl) {
        try showAt(&s.f, bar_src, s.opts, &s.find, false, k);
    };
    s.last = try findBar(&s.f, bar_src, at, testing.allocator, &s.find, s.opts);
    try s.f.end();
    try testing.expectEqualStrings("c", s.find.query.items);
    try testing.expectEqualStrings("Other", s.focusedLabel());
    try testing.expect(s.find.revealed);
}

test "#455: it slides in; typing after show lands in the field, but no click or Tab while it slides; closing slides out, taking nothing" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    s.t.ui.reduced_motion = false;
    try s.frame();
    s.press(.button, "Elsewhere");
    try s.frame();
    s.find.show(false);
    try s.frame(); // starts at 0: one pixel shows, its field built (#631)
    try testing.expectEqual(1, s.last.height);
    try testing.expect(s.f.redraw);
    s.t.ui.clock_ms += 16;
    try s.frame(); // a sliver: the field built, and focused
    s.t.ui.clock_ms += 84;
    t_ui.typeText(&s.t.ui, "q");
    try s.frame();
    try testing.expectEqualStrings("q", s.find.query.items);
    const part = s.last.height;
    try testing.expect(part > 0);
    s.press(.toggle_button, "Match Case");
    s.t.ui.clock_ms += 10;
    try s.frame();
    try testing.expect(!s.find.match_case);
    t_ui.key(&s.t.ui, .tab);
    s.t.ui.clock_ms += 10;
    try s.frame();
    try testing.expectEqualStrings("Elsewhere", s.focusedLabel());
    try s.settle();
    try testing.expect(s.last.height > part);
    try testing.expect(!s.f.redraw);
    // Shown: Tab comes into it, at the chevron, then the field.
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try testing.expectEqualStrings("Toggle Replace", s.focusedLabel());
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try testing.expectEqualStrings("Find", s.focusedLabel());
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    s.t.ui.clock_ms += 100;
    try s.frame();
    try testing.expect(s.last.height > 0);
    s.press(.toggle_button, "Match Case");
    s.t.ui.clock_ms += 10;
    try s.frame();
    try testing.expect(!s.find.match_case);
    try s.settle();
    try testing.expectEqual(0, s.last.height);
    try testing.expect(s.node(.group, "Find") == null);
}

test "#455: out of memory building the bar with typing and a slide comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var find: Find = .{ .replacing = true };
            defer find.deinit(gpa);
            try find.query.appendSlice(gpa, "ab");
            find.show(true);
            for (0..3) |k| {
                ui.clock_ms = @intCast(k * 100);
                if (k == 1) ui.addEvent(.{ .text = .init("c") });
                var f = try ui.begin(300, 200, 1);
                _ = try findBar(&f, @src(), .{ .x = 0, .y = 0, .w = 300, .h = 0 }, gpa, &find, .{ .count = .{ .total = 0 }, .problem = "x" });
                try f.end();
            }
        }
    }.run, .{});
}

test "the whole word toggle's a and b don't run together at 16 px" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    t.ui.theme = Theme.dark;
    var fd: Find = .{ .revealed = true };
    defer fd.deinit(testing.allocator);
    var f = try t.frame(440, 60, 1);
    try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 440, .h = 60 }, .color = f.theme.colors.background } });
    _ = try findBar(&f, @src(), .{ .x = 8, .y = 8, .w = 424, .h = 0 }, testing.allocator, &fd, .{});
    var r: ?@TypeOf(f.semantics.nodes.items[0].bounds) = null;
    for (f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, "Match Whole Word")) {
        r = n.bounds;
    };
    const b = try t.render(&f);
    defer testing.allocator.free(b.pixels);
    // The icon's 16 px, centered. Ink as a share of the way from the
    // field's background (beside the icon) to the text color, by a
    // pixel's green.
    const ix: i32 = @intFromFloat(@round(r.?.x + (r.?.w - icon_size) / 2));
    const iy: i32 = @intFromFloat(@round(r.?.y + (r.?.h - icon_size) / 2));
    const bg: f32 = @floatFromInt(@as(u8, @truncate(b.get(ix - 1, iy + 4) >> 8)));
    const ink: f32 = @floatFromInt(f.theme.colors.text.g);
    const Px = struct {
        fn share(bm: anytype, x: i32, y: i32, lo: f32, hi: f32) f32 {
            return (@as(f32, @floatFromInt(@as(u8, @truncate(bm.get(x, y) >> 8)))) - lo) / (hi - lo);
        }
    };
    // Between the a's stem (x = 10 on Lucide's 24-unit grid) and the
    // b's (x = 14) some column is never solid ink: the letters don't run
    // together (at weight 1.5 they're solid).
    var gap: f32 = 1;
    var x = ix + 6;
    while (x <= ix + 9) : (x += 1) {
        var most: f32 = 0;
        var y = iy + 6;
        while (y <= iy + 9) : (y += 1) most = @max(most, Px.share(&b, x, y, bg, ink));
        gap = @min(gap, most);
    }
    try testing.expect(gap < 0.85);
    // The a's and b's counters, around (7, 12) and (17, 12), are open.
    for ([_]i32{ ix + 4, ix + 11 }) |cx| {
        var least: f32 = 1;
        for ([_]i32{ cx, cx + 1 }) |px| least = @min(least, Px.share(&b, px, iy + 7, bg, ink));
        try testing.expect(least < 0.1);
    }
}

test "golden: find bars: find only, find and replace, no results; dark, light and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast() };
    inline for (.{ "find_bar_dark", "find_bar_light", "find_bar_high_contrast" }, 0..) |name, k| {
        t.ui.theme = themes[k];
        var finds = [3]Find{ .{ .revealed = true }, .{ .revealed = true, .replacing = true, .match_case = true }, .{ .revealed = true, .regex = true } };
        defer for (&finds) |*fd| fd.deinit(testing.allocator);
        try finds[0].query.appendSlice(testing.allocator, "area");
        try finds[1].query.appendSlice(testing.allocator, "width");
        try finds[1].replacement.appendSlice(testing.allocator, "size");
        try finds[2].query.appendSlice(testing.allocator, "zz+");
        const counts = [_]Count{ .{ .current = 0, .total = 2 }, .{ .current = 4, .total = 12 }, .{} };
        var f = try t.frame(440, 190, 1);
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 440, .h = 190 }, .color = f.theme.colors.background } });
        var y: f32 = 8;
        for (&finds, counts, 0..) |*fd, c, n| {
            const r = try findBar(&f, @src(), .{ .x = 8, .y = y, .w = 424, .h = 0 }, testing.allocator, fd, .{ .key = n, .count = c });
            y += r.height + 8;
        }
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}
