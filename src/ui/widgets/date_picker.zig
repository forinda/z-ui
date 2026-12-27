// SPDX-License-Identifier: MIT

//! Date and time picker: a month calendar, inline (`calendar`) or in a
//! popup dialog from a date field (`dateField`), and a time field of
//! hours and minutes (`timeField`).
//!
//!     _ = try zui.widgets.dateField(f, @src(), rect, &app.due, .{ .label = "Due" });
//!     _ = try zui.widgets.timeField(f, @src(), rect2, &app.at, .{});
//!
//! The calendar is a grid of the month's weeks (APG's date picker
//! dialog): one Tab stop, the keyboard's day. The arrows move it a day
//! or a week, Home and End to the week's first and last day, Page
//! Up/Down a month and Shift+Page Up/Down a year (31 January and a month
//! is the last of February); the month shown follows it. Moving picks
//! nothing: Enter, Space or a click picks the day. Days outside `min` to
//! `max` are dimmed, disabled and passed over; the header's buttons
//! (previous and next year and month) are disabled when all of their
//! month is outside. Today (the frame's, `Frame.today`, unless the app
//! gives its own) has a two-tone ring, as the color picker's chosen
//! swatch, moving at local midnight. The month's title is a button
//! opening a grid of 20 years in the days' place (the arrows a year or
//! a row of 4, Page Up/Down 20, Enter or a click picks the year: its
//! same month; Escape goes back unchanged): a far year is
//! a few presses away.
//!
//! A date field reads what is typed in words or numbers
//! (`zui.time.natural`: "tomorrow", "next fri", "12 dec", "13/02/2027",
//! `2026-12-09`) against today, and tells what it reads as it is typed,
//! in words ("Friday 18 December 2026"): in its node's description and,
//! built in a `beginField` given as `Options.field`, on the field's
//! message line (Drupal's Freeform Date, GOV.UK: a wrong reading is a
//! visible typo, not a stored error). The value is taken on Enter or
//! when the field is left: a date in range, or empty for none; text it
//! can't read, or a date out of range, stays, marked invalid (a 2 px
//! edge and the alert icon, the field's error saying why: "On or after
//! 3 December 2026"), and changes nothing. A numeric date that reads
//! two ways (1/2/2027) is read day first, and the other reading is
//! offered as a link ("Did you mean 2 Jan 2027?") until the value
//! changes. The text taken shows as `YYYY-MM-DD`. Alt+Down or the
//! button at its end opens the calendar in a popup dialog on the
//! field's date: Tab stays inside it, a pick closes it, Escape or a
//! press outside closes it with nothing changed, and the focus goes
//! back to the button unless the press put it on another control.
//!
//! Values are `zui.time`'s `PlainDate` and `PlainTime` (no time zones);
//! the picker keeps to years 1 to 9999, so a year fits its four digits.
//! A time field shows hours and minutes and keeps the value's seconds.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/dialog-modal/examples/datepicker-dialog/,
//! https://www.w3.org/WAI/ARIA/apg/patterns/grid/,
//! https://www.iso.org/iso-8601-date-and-time-format.html,
//! https://howardhinnant.github.io/date_algorithms.html
// ponytail: English month and day names, Monday first and ISO text only
// (locales are E31, #439); the grid not mirrored nor its arrows swapped
// in a right-to-left frame; no seconds shown (12 or 24 hours the
// app's, else the desktop's clock, #577); no range selection, week
// numbers or per-day callback;
// the other reading's link shares the field's one message line: a
// narrow field cuts it (a second line would move what is below);
// hours and minutes clamp, not wrap.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const layout = @import("../core/layout.zig");
const common = @import("common.zig");
const label = @import("label.zig");
const button = @import("button.zig");
const tooltip = @import("tooltip.zig");
const field_mod = @import("field.zig");
const text_input = @import("text_input.zig");
const number = @import("number.zig");
const popup = @import("popup.zig");
const icon = @import("icon.zig");
const lucide = @import("../icons/lucide.zig");
const measure = @import("../text/measure.zig");

const civil = @import("../time/calendar.zig");
const civil_month = @import("../time/month.zig");
const time = @import("../time/time.zig");
const natural = @import("../time/natural.zig");
const PlainDate = civil.PlainDate;
const PlainTime = civil.PlainTime;
const Weekday = civil.Weekday;

/// The first and last days the picker takes: years 1 to 9999, its own
/// limit (`PlainDate` goes further), so years fit four digits.
const first_day: PlainDate = .{ .year = 1, .month = 1, .day = 1 };
const last_day: PlainDate = .{ .year = 9999, .month = 12, .day = 31 };

/// The day `n` days after 1970-01-01, clamped to `first_day`..`last_day`.
fn fromDays(n: i32) PlainDate {
    const k = std.math.clamp(n, first_day.epochDays(), last_day.epochDays());
    return PlainDate.fromEpochDays(k) catch unreachable; // clamped into range above
}

/// `n` months later (earlier when negative), the day cut to the
/// month's length (31 January and a month: 28 or 29 February),
/// stopping at `first_day`'s and `last_day`'s months.
fn addMonths(d: PlainDate, n: i32) PlainDate {
    const m0 = @as(i64, d.year) * 12 + d.month - 1;
    const m = std.math.clamp(m0 + n, 12, 9999 * 12 + 11);
    return PlainDate.from(@intCast(@divFloor(m, 12)), @intCast(@mod(m, 12) + 1), d.day, .constrain) catch unreachable; // years 1 to 9999 are in range
}

/// How a calendar or date field is built.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`).
    style: Ui.Style = .{},
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    /// What the date is for ("Due"), for the semantic tree; "Date"
    /// when empty.
    label: []const u8 = "",
    /// The first and last days that can be picked: days outside are
    /// shown dimmed and disabled, typed ones are invalid.
    min: ?PlainDate = null,
    max: ?PlainDate = null,
    /// Today: its day gets a ring and "Today", and a fresh calendar with
    /// no value starts on it. Null: the frame's (`Frame.today`: the
    /// system's clock in the local zone, `Ui.local_zone`, else UTC),
    /// and a shown calendar asks a frame at the next local midnight
    /// (`Frame.nextLocalMidnight`, by `Frame.redrawAt`: through a
    /// suspend, and when the clock is set or the zone changes), so the
    /// ring moves overnight.
    today: ?PlainDate = null,
    /// The day weeks start on (ISO 8601: Monday).
    first_weekday: Weekday = .monday,
    /// Shown, but takes no pointer, keys or focus.
    disabled: bool = false,
    /// How a date field reads what is typed without a year, a week or
    /// a day (`zui.time.natural`): the next one (a due date), the last
    /// one (a birth date: two-digit years in the last 100), or the
    /// nearer.
    prefer: natural.Prefer = .future,
    /// The order a date field reads numeric dates in; null: day first,
    /// and a date that reads both ways (1/2/2027) offers the other.
    numeric: ?natural.NumericOrder = null,
    /// The `beginField` a date field is built in: its message line
    /// shows what the text reads as, in words, or why it was refused
    /// (as the field's error), and a link to a numeric date's other
    /// reading ("Did you mean 2 Jan 2027?"). Give the field
    /// `date_field_hint` as its hint, so the line has its room.
    field: ?*field_mod.Field = null,
};

/// A date field's hint (GOV.UK's): what it reads, by example.
pub const date_field_hint = "For example, 27 March 2027, tomorrow or next Friday";

/// What happened to a calendar or date field this frame.
pub const Result = struct {
    /// The date changed (written to the caller's value).
    changed: bool = false,
    /// The widget's id (a date field's: its text field's scope).
    id: Id = .none,
};

/// A calendar's state: the day the keyboard is on (its month shown),
/// and the value it last saw, to tell the app's changes apart.
const State = struct {
    focus: PlainDate = .{ .year = 2000, .month = 1, .day = 1 },
    last: ?PlainDate = null,
    seen: bool = false,
    /// The year grid shows in place of the days, the keyboard on
    /// `year`.
    years: bool = false,
    year: u16 = 2000,
    /// The header buttons' and the title's ids, for `holds`.
    heads: [5]Id = @splat(.none),
};

/// A date field's state: the text while it is the user's, and its popup.
const FieldState = struct {
    buf: [max_len]u8 = undefined,
    len: usize = 0,
    /// The text is the user's (typed), not the value formatted.
    editing: bool = false,
    /// Enter or leaving found no date in range in it: marked invalid,
    /// and why.
    refused: Refusal = .none,
    /// The text was checked (Enter or leaving) and not typed in since:
    /// limits that move check it again, so a limit that let it pass
    /// for a frame refuses it again when it comes back.
    checked: bool = false,
    last: ?PlainDate = null,
    seen: bool = false,
    open: bool = false,
    /// The other reading of the text last taken (`taken`), offered
    /// while the value is still that.
    other: ?PlainDate = null,
    taken: ?PlainDate = null,
    /// The date last told in the description, kept while typed text
    /// doesn't read; the focus was in the field (text, button, offer).
    said: ?PlainDate = null,
    inside: bool = false,
    /// A pick closed the popup after its trap was in this frame's
    /// regions: the next frame's routing drops the focus the trap held,
    /// so the button takes it again then.
    refocus: bool = false,
};

/// Why typed text was refused.
const Refusal = enum { none, format, before, after };

/// Longest text a date field holds, in bytes.
const max_len = 32;
/// The invalid field's alert icon, logical pixels (as the color picker's).
const alert_size = 14;

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const day_names = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };
const head_names = [_][]const u8{ "Previous Year", "Previous Month", "Next Month", "Next Year" };
const head_months = [_]i32{ -12, -1, 1, 12 };
/// The header buttons in the year grid: a page of 20 years, or five.
const year_head_names = [_][]const u8{ "Previous 100 Years", "Previous 20 Years", "Next 20 Years", "Next 100 Years" };
const head_years = [_]i32{ -100, -20, 20, 100 };
/// The keys doing what each header button does, for its tooltip.
const head_keys = [_][]const u8{ "Shift+Page Up", "Page Up", "Page Down", "Shift+Page Down" };
/// Years in the year grid: 4 columns of 5 rows.
const page_years = 20;
const year_cols = 4;

/// The heights and widths a calendar is made of (pixels): cells sized
/// by the text's line, the header as wide as the widest month's title.
fn metrics(f: *const Ui.Frame) struct { ch: f32, gap: f32, xs: f32, cell_w: f32, cell_h: f32, title_w: f32 } {
    const s = f.scale;
    const ch = common.controlHeight(f);
    const cell_h = @max(@round(32 * s), ch);
    var title_w: f32 = 0;
    if (f.faces.len > 0) {
        const size = f.theme.text_sizes.body * s;
        for (month_names) |m| title_w = @max(title_w, measure.width(f.faces, m, size));
        title_w += measure.width(f.faces, " 8888", size);
    }
    // The chevron and the room around the text.
    title_w = @ceil(title_w + chevron_size * s + 3 * f.theme.spacing.sm * s);
    return .{ .ch = ch, .gap = @round(f.theme.spacing.sm * s), .xs = @round(f.theme.spacing.xs * s), .cell_w = @max(@round(36 * s), @round(cell_h * 9 / 8)), .cell_h = cell_h, .title_w = title_w };
}

/// The title button's chevron, logical pixels.
const chevron_size = 14;

/// The size a calendar wants, for layout: seven columns of cells and
/// the header over seven rows, all growing with the text size.
pub fn calendarContent(f: *Ui.Frame, opts: Options) error{OutOfMemory}!layout.Content {
    try f.pushStyle(opts.style);
    defer f.pop();
    const w, const h = calendarSize(f);
    return common.fixedContent(f, w, h);
}

fn calendarSize(f: *const Ui.Frame) [2]f32 {
    const m = metrics(f);
    return .{ @max(7 * m.cell_w, 4 * m.ch + 4 * m.xs + m.title_w), m.ch + m.gap + 7 * m.cell_h };
}

/// An inline calendar over `rect` (pixels), a month at a time, editing
/// `value`. The arrows, Home, End and Page Up/Down move the keyboard's
/// day; Enter, Space or a click picks it. The month's title opens a
/// grid of years.
pub fn calendar(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, value: *?PlainDate, app_opts: Options) !Result {
    const opts = regulated(app_opts);
    try f.pushStyle(opts.style);
    defer f.pop();
    const id = f.id(src, opts.key);
    const r = try body(f, id, rect, value, opts, false, false);
    return .{ .changed = r.changed, .id = id };
}

/// `opts` with `min`, `max` and `today` made days (an app's struct
/// literal may hold month 0 or 31 February): the nearest day each.
fn regulated(opts: Options) Options {
    var o = opts;
    inline for (.{ "min", "max", "today" }) |name| {
        if (@field(o, name)) |d| @field(o, name) = d.clamped();
    }
    return o;
}

/// What `body` did.
const Body = struct { changed: bool = false, picked: bool = false };

fn eql(a: ?PlainDate, b: ?PlainDate) bool {
    return std.meta.eql(a, b);
}

/// Why `d` is out of `opts`' range (within the picker's years), or
/// `.none` when it isn't.
fn refusalOf(d: PlainDate, opts: Options) Refusal {
    if (d.epochDays() < lowest(opts).epochDays()) return .before;
    if (d.epochDays() > highest(opts).epochDays()) return .after;
    return .none;
}

fn inRange(d: PlainDate, opts: Options) bool {
    const n = d.epochDays();
    if (opts.min) |m| if (n < m.epochDays()) return false;
    if (opts.max) |m| if (n > m.epochDays()) return false;
    return true;
}

fn clampTo(d: PlainDate, opts: Options) PlainDate {
    var n = d.epochDays();
    if (opts.min) |m| n = @max(n, m.epochDays());
    if (opts.max) |m| n = @min(n, m.epochDays());
    return fromDays(n);
}

/// The first and last years with a day in range.
fn yearRange(opts: Options) [2]u16 {
    return .{ if (opts.min) |m| @intCast(std.math.clamp(m.year, 1, 9999)) else 1, if (opts.max) |m| @intCast(std.math.clamp(m.year, 1, 9999)) else 9999 };
}

fn clampYear(y: i32, opts: Options) u16 {
    const lo, const hi = yearRange(opts);
    return @intCast(std.math.clamp(y, lo, hi));
}

/// The first year of `y`'s page of the year grid (0 for the first,
/// which has no year 0).
fn pageOf(y: i32) i32 {
    return y - @mod(y, page_years);
}

/// Day cell `n` (days since 1970) of grid `gid`: one call site.
fn dayId(gid: Id, n: i32) Id {
    return .of(gid, @src(), @as(u32, @bitCast(n)));
}

/// Year cell `y` of grid `gid`.
fn yearId(gid: Id, y: u16) Id {
    return .of(gid, @src(), y);
}

fn gridId(pid: Id) Id {
    return .of(pid, @src(), 0);
}

fn headSrc() std.builtin.SourceLocation {
    return @src();
}

fn titleSrc() std.builtin.SourceLocation {
    return @src();
}

/// `d` in words: "Wednesday 9 December 2026".
fn words(arena: std.mem.Allocator, date: PlainDate) error{OutOfMemory}![]const u8 {
    // The app's value may be no day at all (month 0): its nearest.
    const d = date.clamped();
    return std.fmt.allocPrint(arena, "{s} {d} {s} {d}", .{ day_names[@backingInt(d.weekday())], d.day, month_names[d.month - 1], d.year });
}

/// The index of the last left button release this frame (a click's).
fn lastRelease(f: *const Ui.Frame) usize {
    var at: usize = 0;
    for (f.events, 0..) |e, n| if (e == .pointer_button and e.pointer_button.button == .left and !e.pointer_button.pressed) {
        at = n;
    };
    return at;
}

/// The id the keyboard is on: the day, or the year in the year grid.
fn current(st: *const State, gid: Id) Id {
    return if (st.years) yearId(gid, st.year) else dayId(gid, st.focus.epochDays());
}

/// Header button `k` as the state is: where it goes, and whether it is
/// disabled (it would go nowhere, or all of where it goes is outside
/// `min` to `max`).
fn head(st: *const State, k: usize, opts: Options) struct { target: PlainDate, year: u16, off: bool } {
    if (st.years) {
        const y = std.math.clamp(@as(i32, st.year) + head_years[k], 1, 9999);
        const lo, const hi = yearRange(opts);
        const p = pageOf(y);
        const off = pageOf(st.year) == p or p + page_years - 1 < lo or p > hi;
        return .{ .target = st.focus, .year = clampYear(y, opts), .off = off };
    }
    const target = addMonths(st.focus, head_months[k]);
    const same = target.year == st.focus.year and target.month == st.focus.month;
    const outside = if (head_months[k] < 0)
        (if (opts.min) |mn| target.endOfMonth().epochDays() < mn.epochDays() else false)
    else
        (if (opts.max) |mx| (PlainDate{ .year = target.year, .month = target.month, .day = 1 }).epochDays() > mx.epochDays() else false);
    return .{ .target = clampTo(target, opts), .year = st.year, .off = same or outside };
}

/// The calendar `pid` over `rect`. `in_popup`: the dialog around it has
/// the name. `grab`: the popup just opened: start on the value and take
/// the focus.
fn body(f: *Ui.Frame, pid: Id, rect: Rect, value: *?PlainDate, app_opts: Options, in_popup: bool, grab: bool) !Body {
    var opts = app_opts;
    if (opts.today == null) {
        // The wall clock's: a frame at the next midnight moves the ring,
        // none at the end of the range (no next midnight).
        opts.today = f.today();
        // On the wall clock: through a suspend, and again when the clock
        // is set.
        const next = f.nextLocalMidnight();
        if (next.ns > f.now().ns and next.ns < time.Instant.max.ns) f.redrawAt(next);
    }
    const st = try f.state(State, pid);
    const gid = gridId(pid);
    const in = f.input.?;
    const before = value.*;
    var out: Body = .{};
    // A day or year other than the keyboard's, focused from outside (a
    // screen reader's GrabFocus): the keyboard's from now on.
    if (!opts.disabled and in.focused != .none) {
        if (st.years) {
            const p = pageOf(st.year);
            for (0..page_years) |k| {
                const y = p + @as(i32, @intCast(k));
                if (y < 1 or y > 9999) continue;
                if (in.focused == yearId(gid, @intCast(y))) st.year = clampYear(y, opts);
            }
        } else {
            const weeks = monthOf(st.focus).weeks(opts.first_weekday);
            for (weeks.days) |row| for (row) |day| if (day) |d| {
                if (inRange(d, opts) and in.focused == dayId(gid, d.epochDays())) st.focus = d;
            };
        }
    }
    // The app's value (or a fresh popup) puts the keyboard's day on it.
    const had_focus = !opts.disabled and in.focused == current(st, gid);
    if (!st.seen or grab or !eql(st.last, value.*)) {
        if (value.*) |v| {
            // A value that is no day: its nearest, as `words` tells it.
            st.focus = v.clamped();
        } else if (opts.today) |t| {
            st.focus = t;
        } else st.focus = .{ .year = st.focus.year, .month = 1, .day = 1 };
        st.seen = true;
        st.last = value.*;
        st.years = false;
    }
    st.focus = clampTo(st.focus, opts);
    st.year = clampYear(st.year, opts);
    if (had_focus or (grab and !opts.disabled)) f.focus(current(st, gid));

    const m = metrics(f);
    const dim: ?common.Fade = if (opts.disabled) try common.beginFade(f, rect, 0.5) else null;
    const c = f.theme.colors;

    // Laid out: a header row (two buttons, the month, two buttons) over
    // a 7 × 7 grid (weekdays, then six weeks).
    var l: layout.Layout = .init(f.arena);
    const col = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .gap = m.gap });
    const hrow = try l.node(col, .{ .width = .grow, .height = .fixed(m.ch), .gap = m.xs });
    var heads: [4]layout.Node = undefined;
    for (0..2) |k| heads[k] = try l.node(hrow, .{ .width = .fixed(m.ch), .height = .fixed(m.ch) });
    const title = try l.node(hrow, .{ .width = .grow, .height = .fixed(m.ch) });
    for (2..4) |k| heads[k] = try l.node(hrow, .{ .width = .fixed(m.ch), .height = .fixed(m.ch) });
    const cols: [7]layout.Track = @splat(.fr(1));
    const rows = try f.arena.dupe(layout.Track, &(@as([7]layout.Track, @splat(.fixed(m.cell_h)))));
    const grid = try l.node(col, .{ .width = .grow, .grid = .{ .columns = &cols, .rows = rows } });
    var cells: [49]layout.Node = undefined;
    for (&cells, 0..) |*n, k| n.* = try l.node(grid, .{ .cell = .{ .column = @intCast(k % 7), .row = @intCast(k / 7) } });
    l.solve(rect);

    // The header's buttons move the month shown (not the value), or in
    // the year grid a page of years.
    try f.pushId(pid);
    try f.beginNode(.{ .role = .group, .label = if (in_popup) "" else nameOf(opts), .bounds = rect, .disabled = opts.disabled });
    const icons = [_]@TypeOf(lucide.chevron_left){ lucide.chevrons_left, lucide.chevron_left, lucide.chevron_right, lucide.chevrons_right };
    var title_node: usize = 0;
    var title_i: @import("../core/input.zig").Interaction = .{};
    const tid = f.id(comptime titleSrc(), 0);
    st.heads[4] = tid;
    for (0..4) |k| {
        if (k == 2) {
            // The title: a button opening and closing the year grid; its
            // label and look come once the keys have moved the month.
            const tr = l.rect(title);
            if (!opts.disabled) title_i = try f.interact(tid, tr, .{ .click = true, .focus = true });
            title_node = f.semantics.nodes.items.len;
            try f.describe(.{ .id = if (opts.disabled) .none else tid, .role = .button, .bounds = tr, .disabled = opts.disabled, .expandable = true, .expanded = st.years });
            try tooltip.tooltip(f, @src(), tr, "Choose Year", .{});
            if (!opts.disabled and common.activated(f, tid, title_i)) {
                st.years = !st.years;
                st.year = clampYear(st.focus.year, opts);
                f.focus(current(st, gid));
            }
        }
        const h = head(st, k, opts);
        const r = l.rect(heads[k]);
        const name = if (st.years) year_head_names[k] else head_names[k];
        st.heads[k] = f.id(comptime headSrc(), k);
        if (try button.iconButton(f, comptime headSrc(), r, icons[k], name, .{ .key = k, .disabled = opts.disabled or h.off })) {
            st.focus = h.target;
            st.year = h.year;
            // Disabled by its own press (the end of the range): its
            // region goes, so the focus goes to the grid.
            if (head(st, k, opts).off and in.focused == st.heads[k]) f.focus(current(st, gid));
        }
        try tooltip.tooltip(f, @src(), r, try std.fmt.allocPrint(f.arena, "{s} ({s})", .{ name, head_keys[k] }), .{ .key = k });
    }
    f.popId();

    // Clicks on last frame's days or years, then keys, in the order
    // they came.
    var click: ?PlainDate = null;
    var click_year: ?u16 = null;
    if (!opts.disabled) {
        if (st.years) {
            const p = pageOf(st.year);
            for (0..page_years) |k| {
                const y = p + @as(i32, @intCast(k));
                if (y < 1 or y > 9999 or clampYear(y, opts) != y) continue;
                if (f.interaction(yearId(gid, @intCast(y))).clicked) click_year = @intCast(y);
            }
        } else {
            const shown = st.focus;
            const weeks = monthOf(shown).weeks(opts.first_weekday);
            for (weeks.days) |row| for (row) |day| if (day) |d| {
                if (inRange(d, opts) and f.interaction(dayId(gid, d.epochDays())).clicked) click = d;
            };
        }
    }
    const click_at = lastRelease(f);
    var cur = current(st, gid);
    if (!opts.disabled) for (f.events, 0..) |e, n| {
        if (n == click_at) {
            if (click) |d| {
                st.focus = d;
                value.* = d;
                out.picked = true;
                cur = dayId(gid, d.epochDays());
                f.focusAfter(cur, n);
                continue;
            }
            if (click_year) |y| if (st.years) {
                pickYear(st, y, opts);
                cur = current(st, gid);
                f.focusAfter(cur, n);
                continue;
            };
        }
        if (e != .key or !e.key.pressed) continue;
        const to_title = common.sentTo(f, n, tid, title_i);
        if (!common.sentTo(f, n, cur, in.interaction(cur)) and !(st.years and to_title)) continue;
        const mods = e.key.mods;
        if (mods.ctrl or mods.alt or mods.super) continue;
        if (st.years) {
            // Escape goes back to the days, unchanged.
            if (e.key.sym == .escape) {
                if (f.escape_taken) continue;
                f.escape_taken = true;
                st.years = false;
                cur = current(st, gid);
                f.focusAfter(cur, n);
                continue;
            }
            if (to_title) continue;
            const y: i32 = st.year;
            const col_at = @mod(y, year_cols);
            const next: i32 = switch (e.key.sym) {
                .right => y + 1,
                .left => y - 1,
                .down => y + year_cols,
                .up => y - year_cols,
                .home => y - col_at,
                .end => y - col_at + year_cols - 1,
                .page_up => y - @as(i32, if (mods.shift) 100 else page_years),
                .page_down => y + @as(i32, if (mods.shift) 100 else page_years),
                .enter, .space => {
                    if (!e.key.repeat) {
                        pickYear(st, st.year, opts);
                        cur = current(st, gid);
                        f.focusAfter(cur, n);
                    }
                    continue;
                },
                else => continue,
            };
            st.year = clampYear(next, opts);
        } else {
            const d = st.focus;
            const wd: i32 = @mod(@as(i32, @backingInt(d.weekday())) - @backingInt(opts.first_weekday), 7);
            const next: PlainDate = switch (e.key.sym) {
                .right => fromDays(d.epochDays() + 1),
                .left => fromDays(d.epochDays() - 1),
                .down => fromDays(d.epochDays() + 7),
                .up => fromDays(d.epochDays() - 7),
                .home => fromDays(d.epochDays() - wd),
                .end => fromDays(d.epochDays() + 6 - wd),
                .page_up => addMonths(d, if (mods.shift) -12 else -1),
                .page_down => addMonths(d, if (mods.shift) 12 else 1),
                .enter, .space => {
                    // As a click: only a day in range (none when min > max).
                    if (!e.key.repeat and inRange(d, opts)) {
                        value.* = d;
                        out.picked = true;
                    }
                    continue;
                },
                else => continue,
            };
            st.focus = clampTo(next, opts);
        }
        const id = current(st, gid);
        if (id != cur) {
            f.focusAfter(id, n);
            cur = id;
        }
    };
    st.last = value.*;

    // The title, as the month now is: a new month a new status node,
    // announced as it comes.
    const month = st.focus;
    const title_text = try std.fmt.allocPrint(f.arena, "{s} {d}", .{ month_names[month.month - 1], month.year });
    const tr = l.rect(title);
    {
        const tn = &f.semantics.nodes.items[title_node];
        tn.label = title_text;
        tn.state.expanded = st.years;
        const radius = f.theme.radii.md * f.scale;
        if (!opts.disabled) try f.draw(.{ .rect = .{ .bounds = tr, .color = try common.hoverFill(f, tid, title_i), .radius = .all(radius) } });
        if (title_i.focused) try common.focusRing(f, tr, radius);
        const cs = chevron_size * f.scale;
        const tw = if (f.faces.len > 0) measure.width(f.faces, title_text, f.theme.text_sizes.body * f.scale) else 0;
        const gap = @round(f.theme.spacing.xs * f.scale);
        const x0 = @round(tr.x + (tr.w - tw - gap - cs) / 2);
        try label.draw(f, .{ .x = x0, .y = tr.y, .w = tw + 1, .h = tr.h }, title_text, .{});
        const ic: Rect = .{ .x = x0 + tw + gap, .y = @round(tr.y + (tr.h - cs) / 2), .w = cs, .h = cs };
        try icon.icon(f, ic, if (st.years) lucide.chevron_up else lucide.chevron_down, .{ .size = chevron_size, .color = c.text });
    }
    try f.describe(.{ .id = .of(pid, @src(), @as(u32, @intCast(month.year)) * 12 + month.month), .role = .status, .label = title_text, .bounds = tr });

    if (st.years) {
        try yearGrid(f, st, gid, l.rect(grid), value.*, opts);
    } else {
        try f.beginNode(.{ .role = .grid, .label = title_text, .bounds = l.rect(grid), .disabled = opts.disabled });
        try f.beginNode(.{ .role = .row, .bounds = l.rect(cells[0]) });
        for (0..7) |k| {
            const r = l.rect(cells[k]);
            const wd = (k + @backingInt(opts.first_weekday)) % 7;
            try f.describe(.{ .role = .columnheader, .label = day_names[wd], .bounds = r });
            try label.draw(f, r, day_names[wd][0..2], .{ .@"align" = .center, .color = c.text_muted });
        }
        f.endNode();
        // Six rows, the month's 4 to 6 and empty ones after: the grid
        // keeps its height from month to month.
        const weeks = monthOf(month).weeks(opts.first_weekday);
        for (weeks.days, 0..) |week, row| {
            try f.beginNode(.{ .role = .row, .bounds = l.rect(cells[7 + row * 7]) });
            for (0..7) |k| {
                const r = l.rect(cells[7 + row * 7 + k]);
                const d = week[k] orelse {
                    // Another month's day: an empty cell.
                    try f.describe(.{ .role = .gridcell, .bounds = r, .disabled = opts.disabled });
                    continue;
                };
                const live = !opts.disabled and inRange(d, opts);
                var num: [2]u8 = undefined;
                const txt = std.fmt.bufPrint(&num, "{d}", .{d.day}) catch unreachable;
                try cell(f, dayId(gid, d.epochDays()), r, try words(f.arena, d), txt, .{
                    .live = live,
                    .current = std.meta.eql(d, month),
                    .selected = eql(value.*, d),
                    .today = eql(opts.today, d),
                    .today_word = "Today",
                    .disabled = opts.disabled,
                });
            }
            f.endNode();
        }
        f.endNode();
    }
    f.endNode();
    if (dim) |d| try d.end();
    out.changed = !eql(before, value.*);
    return out;
}

/// Year `y` picked in the year grid: back to the days, the same month of
/// that year (the day cut to it, kept within `min` to `max`).
fn pickYear(st: *State, y: u16, opts: Options) void {
    st.focus = clampTo(addMonths(st.focus, (@as(i32, y) - st.focus.year) * 12), opts);
    st.years = false;
}

/// The year grid in `rect`: 4 columns of 5 rows, the page holding the
/// keyboard's year.
fn yearGrid(f: *Ui.Frame, st: *const State, gid: Id, rect: Rect, value: ?PlainDate, opts: Options) !void {
    _ = value;
    const p = pageOf(st.year);
    const first_y: i32 = @max(1, p);
    const last_y: i32 = @min(9999, p + page_years - 1);
    const name = try std.fmt.allocPrint(f.arena, "Years {d}–{d}", .{ first_y, last_y });
    try f.beginNode(.{ .role = .grid, .label = name, .bounds = rect, .disabled = opts.disabled });
    const rows = page_years / year_cols;
    for (0..rows) |row| {
        const y0 = @round(rect.y + rect.h * @as(f32, @floatFromInt(row)) / rows);
        const y1 = @round(rect.y + rect.h * @as(f32, @floatFromInt(row + 1)) / rows);
        try f.beginNode(.{ .role = .row, .bounds = .{ .x = rect.x, .y = y0, .w = rect.w, .h = y1 - y0 } });
        for (0..year_cols) |k| {
            const x0 = @round(rect.x + rect.w * @as(f32, @floatFromInt(k)) / year_cols);
            const x1 = @round(rect.x + rect.w * @as(f32, @floatFromInt(k + 1)) / year_cols);
            const r: Rect = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
            const y = p + @as(i32, @intCast(row * year_cols + k));
            if (y < 1 or y > 9999) {
                try f.describe(.{ .role = .gridcell, .bounds = r, .disabled = opts.disabled });
                continue;
            }
            const yy: u16 = @intCast(y);
            const txt = try std.fmt.allocPrint(f.arena, "{d}", .{yy});
            try cell(f, yearId(gid, yy), r, txt, txt, .{
                .live = !opts.disabled and clampYear(y, opts) == y,
                .current = yy == st.year,
                .selected = yy == st.focus.year,
                .today = if (opts.today) |t| t.year == yy else false,
                .today_word = "This year",
                .disabled = opts.disabled,
            });
        }
        f.endNode();
    }
    f.endNode();
}

/// How a day or year cell shows.
const Cell = struct {
    /// Can be picked: in range, the calendar enabled.
    live: bool,
    /// The keyboard's: the grid's one Tab stop.
    current: bool,
    selected: bool,
    today: bool,
    today_word: []const u8,
    disabled: bool,
};

/// A day or year cell `id` over `r`, read as `name`, showing `txt`.
fn cell(f: *Ui.Frame, id: Id, r: Rect, name: []const u8, txt: []const u8, k: Cell) !void {
    const c = f.theme.colors;
    const w = @max(1, @round(f.scale));
    const radius = f.theme.radii.md * f.scale;
    const i = if (k.live) try f.interact(id, r, .{ .click = true, .focus = k.current }) else @import("../core/input.zig").Interaction{};
    try f.describe(.{ .id = if (k.live) id else .none, .role = .gridcell, .label = name, .bounds = r, .selected = k.selected, .disabled = !k.live });
    if (k.today) f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = k.today_word;
    // Drawn 4 px inside the cell: the focus ring, in the 2 px band at
    // the cell's edge, stands apart from the selected cell's fill.
    const in_r = common.grow(r, -4 * w);
    if (k.selected) {
        try f.draw(.{ .rect = .{ .bounds = in_r, .color = c.accent, .radius = .all(radius) } });
    } else if (i.hovered) {
        try f.draw(.{ .rect = .{ .bounds = in_r, .color = c.control_hover, .radius = .all(radius) } });
    }
    if (k.today) {
        if (k.selected) {
            // On the accent: a ring in its text color, inside the fill.
            try f.draw(.{ .border = .{ .bounds = common.grow(in_r, -2 * w), .color = c.on_accent, .width = w, .radius = .all(@max(0, radius - 2 * w)) } });
        } else {
            // The color picker's two tones.
            try f.draw(.{ .border = .{ .bounds = in_r, .color = c.text, .width = 2 * w, .radius = .all(radius) } });
            try f.draw(.{ .border = .{ .bounds = common.grow(in_r, -2 * w), .color = c.surface, .width = w, .radius = .all(@max(0, radius - 2 * w)) } });
        }
    }
    if (i.focused) try common.focusRing(f, common.grow(r, -2 * w), radius);
    try label.draw(f, r, txt, .{ .@"align" = .center, .color = if (k.selected) c.on_accent else if (k.live or k.disabled) c.text else c.text_muted });
}

/// The month `d` is in.
fn monthOf(d: PlainDate) civil_month.Month {
    return .{ .year = d.year, .month = d.month };
}

/// What the date is for: its label, else "Date".
fn nameOf(opts: Options) []const u8 {
    return if (opts.label.len > 0) opts.label else "Date";
}

/// Whether `id` is one of calendar `pid`'s focusable parts.
fn holds(f: *Ui.Frame, pid: Id, id: Id) !bool {
    const st = try f.state(State, pid);
    if (id == current(st, gridId(pid))) return true;
    for (st.heads) |h| if (h == id) return true;
    return false;
}

fn fieldSrc() std.builtin.SourceLocation {
    return @src();
}

fn buttonSrc() std.builtin.SourceLocation {
    return @src();
}

fn setText(st: *FieldState, v: ?PlainDate) void {
    if (v) |d| {
        // The app's value as given, any year: 17 bytes at most
        // ("-2147483648-15-31"), under max_len.
        const s = std.fmt.bufPrint(&st.buf, "{f}", .{d}) catch unreachable; // 17 of max_len's 32 bytes at most
        st.len = s.len;
    } else st.len = 0;
}

/// A text field over `rect` (pixels) holding `value`, reading dates
/// typed in words or numbers, shown back as `YYYY-MM-DD`,
/// with a calendar button at its end opening a calendar in a popup
/// dialog. Typed text is taken on Enter or when the field is left: a
/// date in range, or nothing for no date; other text stays, marked
/// invalid, and changes nothing. In the popup a pick closes it; Escape
/// or a press outside closes it with nothing changed. A value outside
/// years 1 to 9999 is shown as given, but the calendar keeps to them.
pub fn dateField(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, value: *?PlainDate, app_opts: Options) !Result {
    const opts = regulated(app_opts);
    try f.pushStyle(opts.style);
    defer f.pop();
    const id = f.id(src, opts.key);
    const st = try f.state(FieldState, id);
    const name = nameOf(opts);
    const today = opts.today orelse f.today();
    const before = value.*;
    if (!st.seen or !eql(st.last, value.*)) {
        st.editing = false;
        st.seen = true;
    }
    if (!st.editing) setText(st, value.*);

    const inset = @round(3 * f.scale);
    // At least WCAG 2.5.8's 24 px target, reaching the field's edges
    // when it must (#840).
    // Never wider than the field, the inset at its end given up first.
    const bs = @max(0, @min(@max(0, rect.w), @max(rect.h - 2 * inset, @min(rect.h, @round(common.min_target * f.scale)))));
    const end_inset = @max(0, @min(inset, rect.w - bs));
    const brect: Rect = .{ .x = rect.x + rect.w - end_inset - bs, .y = rect.y + @round((rect.h - bs) / 2), .w = bs, .h = bs };
    try f.pushId(id);
    const tid = f.id(comptime fieldSrc(), 0);
    const bid = f.id(comptime buttonSrc(), 0);
    if (st.refocus) {
        st.refocus = false;
        if (f.input.?.focused == .none and !opts.disabled) f.focus(bid);
    }
    const fi = f.interaction(tid);
    const tnode = f.semantics.nodes.items.len;
    var text: std.ArrayList(u8) = .initBuffer(&st.buf);
    text.items.len = st.len;
    // Alt+Down opens the calendar, as a combobox's list.
    var alt_down = false;
    const r = try text_input.textInput(f, comptime fieldSrc(), rect, std.mem.Allocator.failing, &text, .{
        .label = name,
        .placeholder = if (opts.field == null) "tomorrow, 27 Mar" else "",
        .max_len = max_len,
        .disabled = opts.disabled,
        .trailing = (bs + inset) / f.scale + alert_size + 4,
        .on_key = if (opts.disabled) null else .{ .ctx = &alt_down, .call = altDown },
    });
    st.len = text.items.len;
    if (r.changed) {
        st.editing = true;
        st.refused = .none;
        st.checked = false;
    }
    // Enter, or leaving the field: a date in range, or none.
    if (st.editing and (r.submitted or !fi.focused or !f.interaction(tid).focused)) {
        st.checked = true;
        if (std.mem.trim(u8, st.buf[0..st.len], " \t").len == 0) {
            value.* = null;
            st.editing = false;
        } else if (readText(st, opts, today)) |rd| {
            st.refused = refusalOf(rd.date, opts);
            if (st.refused == .none) {
                value.* = rd.date;
                st.editing = false;
                st.other = if (rd.other) |o| (if (refusalOf(o, opts) == .none) o else null) else null;
                st.taken = rd.date;
            }
        } else |_| st.refused = .format;
    }

    // The calendar button.
    const bnode = f.semantics.nodes.items.len;
    const was_open = st.open;
    var grab = false;
    if (try button.iconButton(f, comptime buttonSrc(), brect, lucide.calendar, button_label, .{ .disabled = opts.disabled })) {
        st.open = !st.open;
        grab = st.open;
    }
    try tooltip.tooltip(f, @src(), brect, button_label ++ " (Alt+Down)", .{});
    if (alt_down and !st.open) {
        st.open = true;
        grab = true;
    }
    if (opts.disabled) st.open = false;
    const pid: Id = .of(id, @src(), 0);
    // Escape in the year grid goes back to the days, before the popup
    // would take it and close.
    var back = false;
    if (st.open and !grab) {
        const cs = try f.state(State, pid);
        if (cs.years) for (f.events) |e| if (e == .key and e.key.pressed and e.key.sym == .escape and !f.escape_taken) {
            f.escape_taken = true;
            cs.years = false;
            back = true;
        };
    }
    const cw, const chh = calendarSize(f);
    const pad2 = 2 * @round(f.theme.spacing.sm * f.scale);
    if (try popup.beginPopup(f, @src(), &st.open, rect, cw + pad2, chh + pad2, .{ .role = .dialog, .label = name })) |pop| {
        const inner = pop.rect;
        // A dialog: Tab and Shift+Tab stay inside and wrap.
        _ = try f.interact(.of(pid, @src(), 0), common.grow(inner, pad2 / 2), .{ .block = true, .trap = true });
        const b = try body(f, pid, inner, value, opts, true, grab);
        if (back) f.focus(current(try f.state(State, pid), gridId(pid)));
        try pop.end();
        if (b.picked) {
            st.open = false;
            st.refocus = true;
        }
    }
    f.popId();
    if (was_open and !st.open) {
        // The focus back, unless a press outside put it on another
        // control.
        const now = f.input.?.focused;
        if (!opts.disabled and (now == .none or try holds(f, pid, now))) f.focus(bid);
    }
    // A pick replaces stale text, shown at once.
    if (!eql(before, value.*)) {
        st.editing = false;
        st.refused = .none;
        setText(st, value.*);
        f.semantics.nodes.items[tnode].value = try f.arena.dupe(u8, st.buf[0..st.len]);
    }
    st.last = value.*;
    // Checked text: told by this frame's limits, which may have moved.
    if (st.editing and st.checked and st.refused != .format) {
        st.refused = if (readText(st, opts, today)) |rd| refusalOf(rd.date, opts) else |_| .format;
    }
    const invalid = st.editing and st.refused != .none;
    // The other reading is offered until the focus leaves the field,
    // its button and the offer.
    const oid: Id = .of(id, comptime offerSrc(), 0);
    const focused = f.input.?.focused;
    const inside = focused != .none and (focused == tid or focused == bid or focused == oid or try holds(f, pid, focused));
    if (st.inside and !inside) st.other = null;
    st.inside = inside;
    // What the text reads as, in words: the node's description and the
    // field's message line. While typing, text that doesn't read (yet)
    // or reads out of range leaves the last reading said, so a screen
    // reader isn't told of each half-typed date; a refusal comes on
    // Enter or leaving.
    var other: ?PlainDate = null;
    if (!st.editing) {
        st.said = value.*;
        // Kept from the text taken: offered while this frame's limits
        // take it, as they may have moved.
        if (st.other) |o| if (eql(value.*, st.taken) and refusalOf(o, opts) == .none) {
            other = o;
        };
    } else if (!invalid and st.len > 0) {
        if (readText(st, opts, today)) |rd| {
            if (refusalOf(rd.date, opts) == .none) {
                st.said = rd.date;
                if (rd.other) |o| if (refusalOf(o, opts) == .none) {
                    other = o;
                };
            }
        } else |_| {}
    }
    if (opts.disabled) other = null;
    const reading: ?[]const u8 = if (invalid) switch (st.refused) {
        .before => try std.fmt.allocPrint(f.arena, "Must be on or after {f}", .{longWords(lowest(opts))}),
        .after => try std.fmt.allocPrint(f.arena, "Must be on or before {f}", .{longWords(highest(opts))}),
        else => not_a_date,
    } else if (st.said) |d| (if (other) |o| try std.fmt.allocPrint(f.arena, "{f}, or {f}", .{ wordsOf(d), wordsOf(o) }) else try words(f.arena, d)) else null;
    const tn = &f.semantics.nodes.items[tnode];
    tn.state.invalid = invalid;
    tn.description = reading orelse if (opts.field) |fld| fld.opts.hint else date_field_hint;
    if (invalid) {
        // Not by colour alone: a 2 px edge and the alert icon.
        const c = f.theme.colors;
        try f.draw(.{ .border = .{ .bounds = rect, .color = c.invalid, .width = @round(2 * f.scale), .radius = .all(f.theme.radii.md * f.scale) } });
        const sz = alert_size * f.scale;
        const ic: Rect = .{ .x = brect.x - sz - @round(4 * f.scale), .y = @round(rect.y + (rect.h - sz) / 2), .w = sz, .h = sz };
        try icon.icon(f, ic, lucide.circle_alert, .{ .size = alert_size, .weight = 1.5, .color = c.invalid });
    }
    const bn = &f.semantics.nodes.items[bnode];
    bn.state.has_popup = true;
    bn.state.expanded = st.open;
    bn.description = if (value.*) |d| try words(f.arena, d) else "No date";
    // The field's message line, where it has room (a hint or an error).
    const fld = opts.field orelse return .{ .changed = !eql(before, value.*), .id = id };
    if (fld.opts.hint.len == 0 and fld.opts.@"error" == null) return .{ .changed = !eql(before, value.*), .id = id };
    if (reading) |m| fld.opts.hint = m;
    if (invalid and fld.shown_error == null) fld.shown_error = reading;
    if (other == null or fld.shown_error != null) return .{ .changed = !eql(before, value.*), .id = id };
    // The other reading: a button drawn as a link after the date shown
    // short, "1 Feb 2027  Did you mean 2 Jan 2027?".
    const o = other.?;
    fld.opts.hint = try std.fmt.allocPrint(f.arena, "{f}", .{shortWords(st.said.?)});
    const offer = try std.fmt.allocPrint(f.arena, "Did you mean {f}?", .{shortWords(o)});
    const m = fld.message_rect;
    const small = f.theme.text_sizes.caption;
    const tw = if (f.faces.len > 0) measure.width(f.faces, fld.opts.hint, small * f.scale) else 0;
    const ow = if (f.faces.len > 0) measure.width(f.faces, offer, small * f.scale) else 0;
    const x = @min(m.x + m.w, m.x + tw + @round(f.theme.spacing.sm * f.scale));
    const orect: Rect = .{ .x = x, .y = m.y, .w = @max(0, @min(ow, m.x + m.w - x)), .h = m.h };
    const oi = try f.interact(oid, orect, .{ .click = true, .focus = true });
    try f.describe(.{ .id = oid, .role = .button, .label = offer, .bounds = orect });
    f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = try words(f.arena, o);
    const c = f.theme.colors;
    try label.draw(f, orect, offer, .{ .size = small, .color = c.accent });
    try f.draw(.{ .rect = .{ .bounds = .{ .x = orect.x, .y = orect.y + orect.h - @max(1, @round(f.scale)), .w = orect.w, .h = @max(1, @round(f.scale)) }, .color = c.accent } });
    if (oi.focused) try common.focusRing(f, orect, f.theme.radii.sm * f.scale);
    if (common.activated(f, oid, oi)) {
        // Taken: the value, and the focus back on the text showing it.
        value.* = o;
        st.editing = false;
        st.refused = .none;
        st.other = null;
        st.last = o;
        st.said = o;
        setText(st, o);
        // By index: the offer's node may have moved the list.
        const said = try words(f.arena, o);
        const text_node = &f.semantics.nodes.items[tnode];
        text_node.value = try f.arena.dupe(u8, st.buf[0..st.len]);
        text_node.description = said;
        f.semantics.nodes.items[bnode].description = said;
        fld.opts.hint = said;
        f.focus(tid);
    }
    return .{ .changed = !eql(before, value.*), .id = id };
}

fn offerSrc() std.builtin.SourceLocation {
    return @src();
}

/// A refusal of text that reads as no date.
const not_a_date = "Not a date: try 27 March 2027 or tomorrow";

/// What `st`'s text reads as.
fn readText(st: *const FieldState, opts: Options, today: PlainDate) natural.Error!natural.Reading {
    return natural.parse(st.buf[0..st.len], .{ .today = today, .first_weekday = opts.first_weekday, .prefer = opts.prefer, .numeric = opts.numeric });
}

/// The first and last days a date field takes: its limits, within the
/// picker's years.
fn lowest(opts: Options) PlainDate {
    const m = opts.min orelse return first_day;
    return if (m.epochDays() < first_day.epochDays()) first_day else m;
}

fn highest(opts: Options) PlainDate {
    const m = opts.max orelse return last_day;
    return if (m.epochDays() > last_day.epochDays()) last_day else m;
}

/// A date as "3 December 2026" (`long`) or "3 Dec 2026", for `{f}`.
const Spelled = struct {
    d: PlainDate,
    long: bool,
    pub fn format(s: Spelled, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const d = s.d.clamped();
        const m = month_names[d.month - 1];
        try w.print("{d} {s} {d}", .{ d.day, if (s.long) m else m[0..3], d.year });
    }
};

fn wordsOf(d: PlainDate) Words {
    return .{ .d = d };
}

/// "Wednesday 9 December 2026", for `{f}`.
const Words = struct {
    d: PlainDate,
    pub fn format(s: Words, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const d = s.d.clamped();
        try w.print("{s} {d} {s} {d}", .{ day_names[@backingInt(d.weekday())], d.day, month_names[d.month - 1], d.year });
    }
};

fn longWords(d: PlainDate) Spelled {
    return .{ .d = d, .long = true };
}

fn shortWords(d: PlainDate) Spelled {
    return .{ .d = d, .long = false };
}

fn altDown(ctx: *anyopaque, _: usize, k: @import("../platform/event.zig").Event.Key) text_input.KeyHook.Error!void {
    if (k.sym == .down and k.mods.alt and !k.mods.ctrl and !k.mods.shift) @as(*bool, @ptrCast(ctx)).* = true;
}

/// The date field's button's name.
const button_label = "Choose Date";

/// The size a date field wants, for layout: a date's text, the alert
/// icon's room and the calendar button, a control high; at most as
/// wide as its hint on a field's message line (`date_field_hint`), at
/// least as wide as what that line says: a date in words, the other
/// reading offered, a refusal.
pub fn dateFieldContent(f: *Ui.Frame, opts: Options) error{OutOfMemory}!layout.Content {
    try f.pushStyle(opts.style);
    defer f.pop();
    const s = f.scale;
    const ch = common.controlHeight(f);
    const tw = if (f.faces.len > 0) measure.width(f.faces, "8888-88-88", f.theme.text_sizes.body * s) else 0;
    const boxed = @ceil(tw + 2 * f.theme.spacing.md * s + (alert_size + 4) * s + ch);
    const small = f.theme.text_sizes.caption * s;
    // The widest of what the message line says: a reading, the other
    // reading offered after one shown short, a refusal after the icon.
    var said: f32 = 0;
    if (f.faces.len > 0) {
        const gap = @round(f.theme.spacing.sm * s);
        said = @max(
            measure.width(f.faces, "Wednesday 30 September 2026", small),
            measure.width(f.faces, "22 Sep 2027", small) + gap + measure.width(f.faces, "Did you mean 22 Sep 2027?", small),
            @round(14 * s) + gap + measure.width(f.faces, "Must be on or before 30 September 2026", small),
            @round(14 * s) + gap + measure.width(f.faces, not_a_date, small),
        );
    }
    const hint = if (f.faces.len > 0) measure.width(f.faces, date_field_hint, small) else 0;
    var c = try common.fixedContent(f, @ceil(@max(boxed, said)), ch);
    c.max_width = @ceil(@max(boxed, said, hint));
    return c;
}

/// How a time field is built.
pub const TimeOptions = struct {
    /// Overrides for the theme's tokens (`Ui.Style`).
    style: Ui.Style = .{},
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    /// What the time is for, for the semantic tree; "Time" when empty.
    label: []const u8 = "",
    /// Hours 1 to 12 and an AM/PM part after the minutes; the value
    /// stays 24 hours (12 AM is 0). Null: the desktop's clock
    /// (`Frame.clock`), else the language's (`time.resolveClock`).
    hour12: ?bool = null,
    /// Shown, but takes no focus or keys.
    disabled: bool = false,
};

/// The width of a part showing `text` (pixels): its text and a text
/// field's padding.
fn partWidth(f: *const Ui.Frame, text: []const u8) f32 {
    const tw = if (f.faces.len > 0) measure.width(f.faces, text, f.theme.text_sizes.body * f.scale) else 0;
    return @ceil(tw + 2 * f.theme.spacing.md * f.scale);
}

/// The size a time field wants, for layout: two digits each for hours
/// and minutes, the colon, and AM/PM with `hour12`.
pub fn timeFieldContent(f: *Ui.Frame, opts: TimeOptions) error{OutOfMemory}!layout.Content {
    try f.pushStyle(opts.style);
    defer f.pop();
    const gap = @round(f.theme.spacing.xs * f.scale);
    var w = 2 * partWidth(f, "88") + @round(6 * f.scale) + 2 * gap;
    if (hour12Of(f, opts)) w += gap + partWidth(f, "PM");
    return common.fixedContent(f, w, common.controlHeight(f));
}

/// A time field over `rect` (pixels): hours (0 to 23, or 1 to 12 and
/// AM/PM) and minutes (0 to 59) as two number fields with a colon
/// between, two digits each, a group for screen readers reading the
/// time ("09:30", "9:30 AM"). True when it changed `value`.
pub fn timeField(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, value: *PlainTime, opts: TimeOptions) !bool {
    const hour12 = hour12Of(f, opts);
    try f.pushStyle(opts.style);
    defer f.pop();
    const id = f.id(src, opts.key);
    const gap = @round(f.theme.spacing.xs * f.scale);
    var l: layout.Layout = .init(f.arena);
    const row = try l.node(.none, .{ .width = .grow, .height = .grow, .gap = gap });
    const hn = try l.node(row, .{ .width = .grow, .height = .grow });
    const cn = try l.node(row, .{ .width = .fixed(@round(6 * f.scale)), .height = .grow });
    const mn = try l.node(row, .{ .width = .grow, .height = .grow });
    const pn = if (hour12) try l.node(row, .{ .width = .fixed(partWidth(f, "PM")), .height = .grow }) else null;
    l.solve(rect);
    const group = f.semantics.nodes.items.len;
    try f.beginNode(.{ .role = .group, .label = if (opts.label.len > 0) opts.label else "Time", .bounds = rect, .disabled = opts.disabled });
    try f.pushId(id);
    var pm = value.hour >= 12;
    const h12: u5 = if (value.hour % 12 == 0) 12 else value.hour % 12;
    var h: f64 = @floatFromInt(if (hour12) h12 else value.hour);
    var m: f64 = @floatFromInt(value.minute);
    const lo: f64, const hi: f64 = if (hour12) .{ 1, 12 } else .{ 0, 23 };
    const a = try number.numberField(f, @src(), l.rect(hn), &h, .{ .label = "Hours", .min = lo, .max = hi, .min_digits = 2, .disabled = opts.disabled });
    try label.draw(f, l.rect(cn), ":", .{ .@"align" = .center });
    const b = try number.numberField(f, @src(), l.rect(mn), &m, .{ .label = "Minutes", .min = 0, .max = 59, .min_digits = 2, .disabled = opts.disabled });
    var flipped = false;
    if (pn) |n| flipped = try amPm(f, l.rect(n), &pm, opts.disabled);
    f.popId();
    f.endNode();
    const hh: u5 = @intFromFloat(std.math.clamp(@round(h), lo, hi));
    const out: PlainTime = .{
        .hour = if (hour12) hh % 12 + @as(u5, if (pm) 12 else 0) else hh,
        .minute = @intFromFloat(std.math.clamp(@round(m), 0, 59)),
        // Not shown, but the app's: kept.
        .second = value.second,
        .nanosecond = value.nanosecond,
    };
    const changed = (a or b or flipped) and !std.meta.eql(out, value.*);
    value.* = out;
    // The time as read: "09:30", or "9:30 AM".
    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    time.format(&w, out, .{ .fields = .{ .hour = true, .minute = true }, .clock = if (hour12) .h12 else .h23 }) catch unreachable; // English's hm and Hm fit
    f.semantics.nodes.items[group].description = try f.arena.dupe(u8, w.buffered());
    return changed;
}

/// Whether a time field shows the 12-hour clock: the app's choice,
/// else the desktop's, else `time.resolveClock`'s.
fn hour12Of(f: *const Ui.Frame, opts: TimeOptions) bool {
    return opts.hour12 orelse (time.resolveClock(f.clock(), &time.english) == .h12);
}

/// The AM/PM part over `rect`: a spin button of two values. Up, Down,
/// Space or a click flips it, A and P set it. True when it changed.
fn amPm(f: *Ui.Frame, rect: Rect, pm: *bool, disabled: bool) !bool {
    const id = f.id(@src(), 0);
    const i = if (disabled) @import("../core/input.zig").Interaction{} else try f.interact(id, rect, .{ .click = true, .focus = true });
    const was = pm.*;
    if (!disabled) {
        if (i.clicked) pm.* = !pm.*;
        for (f.events, 0..) |e, n| {
            if (e != .key or !e.key.pressed or !common.sentTo(f, n, id, i)) continue;
            const mods = e.key.mods;
            if (mods.ctrl or mods.alt or mods.super) continue;
            switch (e.key.sym) {
                .up, .down, .space => pm.* = !pm.*,
                .a => pm.* = false,
                .p => pm.* = true,
                else => {},
            }
        }
    }
    const text = if (pm.*) "PM" else "AM";
    try f.describe(.{ .id = if (disabled) .none else id, .role = .spinbutton, .label = "AM/PM", .value = text, .bounds = rect, .disabled = disabled });
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    // Framed as the number fields beside it.
    try f.draw(.{ .rect = .{ .bounds = rect, .color = if (disabled) c.surface else c.background, .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = rect, .color = c.border, .width = @max(1, @round(f.scale)), .radius = .all(radius) } });
    if (i.focused) try common.focusRing(f, rect, radius);
    try label.draw(f, rect, text, .{ .@"align" = .center, .color = if (disabled) c.text_muted else c.text });
    return pm.* != was;
}

const testing = std.testing;

test "#579: the picker keeps to years 1 to 9999: days and months clamp there" {
    try testing.expectEqual(first_day, fromDays(first_day.epochDays() - 5));
    try testing.expectEqual(last_day, fromDays(std.math.maxInt(i32)));
    try testing.expectEqual(first_day, fromDays(std.math.minInt(i32)));
    const d = PlainDate{ .year = 2027, .month = 1, .day = 31 };
    try testing.expectEqual(PlainDate{ .year = 2027, .month = 2, .day = 28 }, addMonths(d, 1));
    try testing.expectEqual(PlainDate{ .year = 1, .month = 1, .day = 31 }, addMonths(d, -100_000));
    try testing.expectEqual(PlainDate{ .year = 9999, .month = 12, .day = 31 }, addMonths(d, std.math.maxInt(i32)));
    try testing.expectEqual(PlainDate{ .year = 1, .month = 1, .day = 31 }, addMonths(d, std.math.minInt(i32)));
}

test "#579: a date written with {f} (the field's text) reads back, years 1 to 9999" {
    var n = first_day.epochDays();
    while (n <= last_day.epochDays()) : (n += 1009) {
        const d = fromDays(n);
        var st: FieldState = .{};
        setText(&st, d);
        try testing.expectEqual(d, (try readText(&st, .{}, d)).date);
    }
}

const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Key = @import("../platform/key.zig").Key;
const Node = @import("../core/semantics.zig").Node;
const Theme = @import("../core/theme.zig").Theme;

fn ymd(y: u16, m: u4, d: u5) PlainDate {
    return .{ .year = y, .month = m, .day = d };
}

const box: Rect = .{ .x = 10, .y = 10, .w = 252, .h = 264 };

/// A calendar over `box` and a button "After" below it.
fn cal(t: *t_ui.TestUi, v: *?PlainDate, opts: Options) !struct { Ui.Frame, Result } {
    var f = try t.frame(300, 340, 1);
    const r = try calendar(&f, @src(), box, v, opts);
    _ = try @import("button.zig").button(&f, @src(), .{ .x = 10, .y = 300, .w = 80, .h = 30 }, "After", .{});
    return .{ f, r };
}

const field_rect: Rect = .{ .x = 10, .y = 10, .w = 200, .h = 30 };

/// A date field, a slider "Other" beside it; the frame ended.
fn field(t: *t_ui.TestUi, v: *?PlainDate, opts: Options) !struct { Ui.Frame, Result } {
    var f = try t.frame(400, 420, 1);
    const r = try dateField(&f, @src(), field_rect, v, opts);
    var other: f32 = 5;
    _ = try @import("slider.zig").slider(&f, @src(), .{ .x = 300, .y = 10, .w = 90, .h = 20 }, "Other", &other, 0, 10, .{});
    try f.end();
    return .{ f, r };
}

fn nodeNamed(f: *const Ui.Frame, name: []const u8) ?Node {
    for (f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, name)) return n;
    return null;
}

fn focusedLabel(f: *const Ui.Frame) []const u8 {
    for (f.semantics.nodes.items) |n| if (n.state.focused) return n.label;
    return "";
}

fn clickNode(t: *t_ui.TestUi, f: *const Ui.Frame, name: []const u8) !void {
    const n = nodeNamed(f, name) orelse return error.TestUnexpectedResult;
    t_ui.click(&t.ui, n.bounds.x + n.bounds.w / 2, n.bounds.y + n.bounds.h / 2);
}

/// The field's calendar button.
const button_name = button_label;

test "#431: a calendar says its month, weekdays and days to screen readers" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    const opts: Options = .{ .today = ymd(2026, 12, 15), .min = ymd(2026, 12, 3), .max = ymd(2026, 12, 28) };
    var got = try cal(&t, &v, opts);
    const f = &got[0];
    const grid = nodeOf(f, .grid, "December 2026") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(.grid, grid.role);
    var heads: usize = 0;
    var cells: std.ArrayList(Node) = .empty;
    defer cells.deinit(testing.allocator);
    var first_head: []const u8 = "";
    for (f.semantics.nodes.items) |n| switch (n.role) {
        .columnheader => {
            if (heads == 0) first_head = n.label;
            heads += 1;
        },
        .gridcell => try cells.append(testing.allocator, n),
        else => {},
    };
    try testing.expectEqual(7, heads);
    try testing.expectEqualStrings("Monday", first_head);
    try testing.expectEqual(42, cells.items.len);
    // 1 December 2026 is a Tuesday: the second column; the Monday before empty.
    try testing.expectEqualStrings("", cells.items[0].label);
    try testing.expectEqualStrings("Tuesday 1 December 2026", cells.items[1].label);
    const sel = nodeNamed(f, "Wednesday 9 December 2026").?;
    try testing.expect(sel.state.selected and !sel.state.disabled);
    try testing.expectEqualStrings("Today", nodeNamed(f, "Tuesday 15 December 2026").?.description);
    try testing.expect(nodeNamed(f, "Wednesday 2 December 2026").?.state.disabled);
    try testing.expect(nodeNamed(f, "Tuesday 29 December 2026").?.state.disabled);
    try testing.expect(!nodeNamed(f, "Thursday 10 December 2026").?.state.selected);
    for ([_][]const u8{ "Previous Year", "Previous Month", "Next Month", "Next Year" }) |b|
        try testing.expectEqual(.button, nodeNamed(f, b).?.role);
    got = try cal(&t, &v, .{ .first_weekday = .sunday });
    for (got[0].semantics.nodes.items) |n| if (n.role == .columnheader) {
        try testing.expectEqualStrings("Sunday", n.label);
        break;
    };
}

test "#590: the first and last months shown hold each of their days once, other cells empty" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    // 0001-01-01 is a Monday: with Sunday first a cell comes before it;
    // 9999-12-31 is a Friday: two cells come after it.
    for ([_]struct { PlainDate, Weekday, []const u8 }{
        .{ ymd(1, 1, 1), .sunday, "Monday 1 January 1" },
        .{ ymd(9999, 12, 31), .monday, "Friday 31 December 9999" },
    }) |c| {
        var v: ?PlainDate = c[0];
        const got = try cal(&t, &v, .{ .first_weekday = c[1] });
        var n: usize = 0;
        for (got[0].semantics.nodes.items) |node| if (std.mem.eql(u8, node.label, c[2])) {
            n += 1;
        };
        try testing.expectEqual(1, n);
    }
}

test "#431: keyboard only: one Tab stop, arrows, Home, End and pages move the focus; Enter picks; Tab goes on" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    _ = try cal(&t, &v, .{});
    // Header buttons and the title first, then the grid's one stop.
    for (0..6) |_| {
        t_ui.key(&t.ui, .tab);
        _ = try cal(&t, &v, .{});
    }
    var got = try cal(&t, &v, .{});
    try testing.expectEqualStrings("Wednesday 9 December 2026", focusedLabel(&got[0]));
    const steps = [_]struct { Key, bool, []const u8 }{
        .{ .right, false, "Thursday 10 December 2026" },
        .{ .down, false, "Thursday 17 December 2026" },
        .{ .home, false, "Monday 14 December 2026" },
        .{ .end, false, "Sunday 20 December 2026" },
        .{ .left, false, "Saturday 19 December 2026" },
        .{ .up, false, "Saturday 12 December 2026" },
        .{ .page_down, false, "Tuesday 12 January 2027" },
        .{ .page_up, true, "Monday 12 January 2026" },
    };
    for (steps) |s| {
        t_ui.keyWith(&t.ui, s[0], .{ .shift = s[1] });
        got = try cal(&t, &v, .{});
        try testing.expectEqualStrings(s[2], focusedLabel(&got[0]));
        try testing.expect(!got[1].changed);
    }
    try testing.expect(nodeNamed(&got[0], "January 2026") != null);
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 9)), v);
    t_ui.key(&t.ui, .enter);
    got = try cal(&t, &v, .{});
    try testing.expect(got[1].changed);
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 1, 12)), v);
    try testing.expect(nodeNamed(&got[0], "Monday 12 January 2026").?.state.selected);
    t_ui.key(&t.ui, .tab);
    got = try cal(&t, &v, .{});
    try testing.expectEqualStrings("After", focusedLabel(&got[0]));
    // 31 January and a month: the last of February.
    v = ymd(2027, 1, 31);
    _ = try cal(&t, &v, .{});
    for (0..6) |_| t_ui.key(&t.ui, .tab);
    _ = try cal(&t, &v, .{});
    t_ui.key(&t.ui, .page_down);
    got = try cal(&t, &v, .{});
    try testing.expectEqualStrings("Sunday 28 February 2027", focusedLabel(&got[0]));
}

test "#431: two events in one frame go in order: Right then Enter picks the next day; a click then Enter picks the clicked day once" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    _ = try cal(&t, &v, .{});
    for (0..6) |_| t_ui.key(&t.ui, .tab);
    var got = try cal(&t, &v, .{});
    t_ui.key(&t.ui, .right);
    t_ui.key(&t.ui, .enter);
    got = try cal(&t, &v, .{});
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 10)), v);
    try clickNode(&t, &got[0], "Monday 21 December 2026");
    t_ui.key(&t.ui, .enter);
    got = try cal(&t, &v, .{});
    try testing.expect(got[1].changed);
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 21)), v);
    got = try cal(&t, &v, .{});
    try testing.expectEqualStrings("Monday 21 December 2026", focusedLabel(&got[0]));
}

test "#431: min and max: arrows stop at the ends, clicks outside do nothing, month buttons past them disabled" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .min = ymd(2026, 12, 3), .max = ymd(2027, 1, 10) };
    var v: ?PlainDate = ymd(2026, 12, 3);
    var got = try cal(&t, &v, opts);
    try testing.expect(nodeNamed(&got[0], "Previous Month").?.state.disabled);
    try testing.expect(nodeNamed(&got[0], "Previous Year").?.state.disabled);
    try testing.expect(nodeNamed(&got[0], "Next Year").?.state.disabled);
    try testing.expect(!nodeNamed(&got[0], "Next Month").?.state.disabled);
    try clickNode(&t, &got[0], "Wednesday 2 December 2026");
    got = try cal(&t, &v, opts);
    try testing.expect(!got[1].changed);
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 3)), v);
    for (0..3) |_| t_ui.key(&t.ui, .tab); // the title, Next Month, then the grid: disabled buttons take no Tab
    got = try cal(&t, &v, opts);
    try testing.expectEqualStrings("Thursday 3 December 2026", focusedLabel(&got[0]));
    t_ui.key(&t.ui, .left);
    t_ui.key(&t.ui, .page_up);
    got = try cal(&t, &v, opts);
    try testing.expectEqualStrings("Thursday 3 December 2026", focusedLabel(&got[0]));
    t_ui.keyWith(&t.ui, .page_down, .{ .shift = true });
    got = try cal(&t, &v, opts);
    try testing.expectEqualStrings("Sunday 10 January 2027", focusedLabel(&got[0]));
}

fn typeInField(t: *t_ui.TestUi, v: *?PlainDate, opts: Options, text: []const u8) !void {
    t_ui.click(&t.ui, field_rect.x + 4, field_rect.y + 4);
    _ = try field(t, v, opts);
    t_ui.keyWith(&t.ui, .a, .{ .ctrl = true });
    t_ui.typeText(&t.ui, text);
}

test "#431: the field takes a date on Enter or when left; other text is marked invalid with the icon and changes nothing; empty is no date" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due", .min = ymd(2026, 12, 3) };
    var v: ?PlainDate = ymd(2026, 12, 9);
    var got = try field(&t, &v, opts);
    try testing.expectEqualStrings("2026-12-09", nodeNamed(&got[0], "Due").?.value);
    try typeInField(&t, &v, opts, " 2026-12-24 ");
    t_ui.key(&t.ui, .enter);
    got = try field(&t, &v, opts);
    try testing.expect(got[1].changed);
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 24)), v);
    try typeInField(&t, &v, opts, "2026-12-25");
    t_ui.key(&t.ui, .tab);
    got = try field(&t, &v, opts);
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 25)), v);
    for ([_][]const u8{ "zz", "2026-12-01" }) |bad| {
        try typeInField(&t, &v, opts, bad);
        t_ui.key(&t.ui, .enter);
        got = try field(&t, &v, opts);
        try testing.expect(!got[1].changed);
        try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 25)), v);
        try testing.expect(nodeNamed(&got[0], "Due").?.state.invalid);
        try testing.expectEqualStrings(bad, nodeNamed(&got[0], "Due").?.value);
        var icon_red = false;
        for (got[0].list.commands.items) |cmd| if (cmd == .path and cmd.path.paint == .solid and std.meta.eql(cmd.path.paint.solid, got[0].theme.colors.invalid)) {
            icon_red = true;
        };
        try testing.expect(icon_red);
    }
    try typeInField(&t, &v, opts, "");
    t_ui.key(&t.ui, .backspace);
    t_ui.key(&t.ui, .enter);
    got = try field(&t, &v, opts);
    try testing.expectEqual(@as(?PlainDate, null), v);
    try testing.expect(!nodeNamed(&got[0], "Due").?.state.invalid);
    try testing.expectEqualStrings("No date", nodeNamed(&got[0], button_name).?.description);
}

/// Clicks the field's calendar button, at its end.
fn clickButton(t: *t_ui.TestUi) void {
    t_ui.click(&t.ui, field_rect.x + field_rect.w - 15, field_rect.y + 15);
}

/// Opens the field's popup: Tab to the field, Tab to its button, Space.
fn openField(t: *t_ui.TestUi, v: *?PlainDate, opts: Options) !void {
    _ = try field(t, v, opts);
    t_ui.key(&t.ui, .tab);
    _ = try field(t, v, opts);
    t_ui.key(&t.ui, .tab);
    _ = try field(t, v, opts);
    t_ui.key(&t.ui, .space);
    _ = try field(t, v, opts);
    _ = try field(t, v, opts);
}

test "#431: the popup opens on Space with the date focused; Tab wraps inside; Escape closes with nothing changed and the focus back" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due" };
    var v: ?PlainDate = ymd(2026, 12, 9);
    var got = try field(&t, &v, opts);
    var b = nodeNamed(&got[0], button_name).?;
    try testing.expect(b.state.has_popup and !b.state.expanded);
    try testing.expectEqualStrings("Wednesday 9 December 2026", b.description);
    try openField(&t, &v, opts);
    got = try field(&t, &v, opts);
    try testing.expect(nodeNamed(&got[0], button_name).?.state.expanded);
    try testing.expectEqualStrings("Wednesday 9 December 2026", focusedLabel(&got[0]));
    // Only the dialog has the name inside the popup.
    var named: usize = 0;
    for (got[0].semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, "Due")) {
        named += 1;
        try testing.expect(n.role == .dialog or n.role == .text_input);
    };
    try testing.expectEqual(2, named);
    // Four header buttons, the title and the grid: six stops, round again.
    t_ui.key(&t.ui, .tab);
    got = try field(&t, &v, opts);
    try testing.expectEqualStrings("Previous Year", focusedLabel(&got[0]));
    for (0..5) |_| t_ui.key(&t.ui, .tab);
    got = try field(&t, &v, opts);
    try testing.expectEqualStrings("Wednesday 9 December 2026", focusedLabel(&got[0]));
    t_ui.keyWith(&t.ui, .tab, .{ .shift = true });
    got = try field(&t, &v, opts);
    try testing.expectEqualStrings("Next Year", focusedLabel(&got[0]));
    t_ui.keyWith(&t.ui, .tab, .{ .shift = false });
    t_ui.key(&t.ui, .right);
    got = try field(&t, &v, opts);
    t_ui.key(&t.ui, .escape);
    got = try field(&t, &v, opts);
    b = nodeNamed(&got[0], button_name).?;
    try testing.expect(!b.state.expanded);
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 9)), v);
    got = try field(&t, &v, opts);
    try testing.expectEqualStrings(button_name, focusedLabel(&got[0]));
}

test "#431: a pick closes the popup, the field shows it the same frame, stale text goes, the focus back on the button" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{};
    var v: ?PlainDate = ymd(2026, 12, 9);
    _ = try field(&t, &v, opts);
    try typeInField(&t, &v, opts, "zz");
    t_ui.key(&t.ui, .enter);
    var got = try field(&t, &v, opts);
    try testing.expect(nodeNamed(&got[0], "Date").?.state.invalid);
    clickButton(&t);
    _ = try field(&t, &v, opts);
    got = try field(&t, &v, opts);
    var dialog = false;
    for (got[0].semantics.nodes.items) |n| dialog = dialog or (n.role == .dialog and std.mem.eql(u8, n.label, "Date"));
    try testing.expect(dialog);
    t_ui.key(&t.ui, .right);
    t_ui.key(&t.ui, .enter);
    got = try field(&t, &v, opts);
    try testing.expect(got[1].changed);
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 10)), v);
    const fld = nodeNamed(&got[0], "Date").?; // the field's node comes first
    try testing.expectEqual(.text_input, fld.role);
    try testing.expectEqualStrings("2026-12-10", fld.value);
    try testing.expect(!fld.state.invalid);
    try testing.expect(!nodeNamed(&got[0], button_name).?.state.expanded);
    got = try field(&t, &v, opts);
    try testing.expectEqualStrings(button_name, focusedLabel(&got[0]));
}

test "#431: Enter on typed text then a click on the button, one frame: the typed date stands and the popup opens on it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    var got = try field(&t, &v, .{});
    try typeInField(&t, &v, .{}, "2027-03-14");
    t_ui.key(&t.ui, .enter);
    clickButton(&t);
    _ = try field(&t, &v, .{});
    try testing.expectEqual(@as(?PlainDate, ymd(2027, 3, 14)), v);
    got = try field(&t, &v, .{});
    try testing.expectEqualStrings("Sunday 14 March 2027", focusedLabel(&got[0]));
}

test "#431: a press outside on another control keeps the focus there" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    try openField(&t, &v, .{});
    t_ui.click(&t.ui, 340, 20);
    _ = try field(&t, &v, .{});
    const got = try field(&t, &v, .{});
    try testing.expectEqualStrings("Other", focusedLabel(&got[0]));
    try testing.expect(!nodeNamed(&got[0], button_name).?.state.expanded);
}

/// Whether a border in `color` lies within `r`.
fn borderIn(f: *const Ui.Frame, r: Rect, color: @import("../render/color.zig").Color) bool {
    for (f.list.commands.items) |cmd| if (cmd == .border and std.meta.eql(cmd.border.color, color) and
        cmd.border.bounds.x >= r.x - 0.5 and cmd.border.bounds.x + cmd.border.bounds.w <= r.x + r.w + 0.5 and
        cmd.border.bounds.y >= r.y - 0.5 and cmd.border.bounds.y + cmd.border.bounds.h <= r.y + r.h + 0.5)
    {
        return true;
    };
    return false;
}

fn rectIn(f: *const Ui.Frame, r: Rect, color: @import("../render/color.zig").Color) bool {
    for (f.list.commands.items) |cmd| if (cmd == .rect and std.meta.eql(cmd.rect.color, color) and
        cmd.rect.bounds.x >= r.x - 0.5 and cmd.rect.bounds.x + cmd.rect.bounds.w <= r.x + r.w + 0.5)
    {
        if (cmd.rect.bounds.y >= r.y - 0.5 and cmd.rect.bounds.y + cmd.rect.bounds.h <= r.y + r.h + 0.5) return true;
    };
    return false;
}

test "#431: today's cell has the two-tone ring, light and dark" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]Theme{ Theme.light, Theme.dark }) |theme| {
        t.ui.theme = theme;
        for ([_]u5{ 15, 9 }) |today| {
            var v: ?PlainDate = ymd(2026, 12, 9);
            const got = try cal(&t, &v, .{ .today = ymd(2026, 12, today) });
            const c = got[0].theme.colors;
            const name = if (today == 9) "Wednesday 9 December 2026" else "Tuesday 15 December 2026";
            const r = nodeNamed(&got[0], name).?.bounds;
            // On the accent fill the ring is on_accent (fix 6's test).
            if (today == 15) {
                try testing.expect(borderIn(&got[0], r, c.text));
                try testing.expect(borderIn(&got[0], r, c.surface));
            }
            try testing.expect(rectIn(&got[0], nodeNamed(&got[0], "Wednesday 9 December 2026").?.bounds, c.accent));
            // No ring elsewhere.
            try testing.expect(!borderIn(&got[0], nodeNamed(&got[0], "Thursday 10 December 2026").?.bounds, c.text));
        }
    }
}

test "#431: a cell under the pointer takes the hover fill" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    // No value: the month of today, the test Ui's wall clock's 1970-01-01.
    var v: ?PlainDate = null;
    var got = try cal(&t, &v, .{});
    const r = nodeNamed(&got[0], "Monday 12 January 1970").?.bounds;
    t.ui.addEvent(.{ .pointer_motion = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 } });
    _ = try cal(&t, &v, .{});
    got = try cal(&t, &v, .{});
    try testing.expect(rectIn(&got[0], r, got[0].theme.colors.control_hover));
}

test "#431: a disabled calendar and field take nothing, are disabled in the tree and dimmed" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    var got = try cal(&t, &v, .{ .disabled = true });
    try testing.expect(t_ui.first(&got[0], .push_group).?.opacity < 255);
    try testing.expect(nodeNamed(&got[0], "Wednesday 9 December 2026").?.state.disabled);
    try testing.expect(nodeNamed(&got[0], "Previous Month").?.state.disabled);
    try clickNode(&t, &got[0], "Thursday 10 December 2026");
    t_ui.key(&t.ui, .tab);
    got = try cal(&t, &v, .{ .disabled = true });
    try testing.expectEqualStrings("After", focusedLabel(&got[0]));
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 9)), v);
    var g2 = try field(&t, &v, .{ .disabled = true });
    try testing.expect(nodeNamed(&g2[0], button_name).?.state.disabled);
    try clickNode(&t, &g2[0], button_name);
    g2 = try field(&t, &v, .{ .disabled = true });
    try testing.expect(!nodeNamed(&g2[0], button_name).?.state.expanded);
}

test "#431: under reduced motion an open popup asks for no frames but the one at midnight (#572)" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var v: ?PlainDate = ymd(2026, 12, 9);
    try openField(&t, &v, .{});
    const got = try field(&t, &v, .{});
    try testing.expect(nodeNamed(&got[0], button_name).?.state.expanded);
    // Midnight is a day away: a frame then, on the wall clock.
    try testing.expectEqual(@as(?time.Instant, got[0].nextLocalMidnight()), got[0].redraw_at);
    try testing.expectEqual(null, got[0].redraw_in);
    try testing.expect(!got[0].redraw);
}

fn timeFrame(t: *t_ui.TestUi, v: *PlainTime) !struct { Ui.Frame, bool } {
    var f = try t.frame(300, 100, 1);
    const r = try timeField(&f, @src(), .{ .x = 10, .y = 10, .w = 160, .h = 30 }, v, .{});
    return .{ f, r };
}

test "#431: a time field is a group of two spin buttons, hours 0 to 23 and minutes 0 to 59, typed values clamped" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: PlainTime = .{ .hour = 9, .minute = 30 };
    var got = try timeFrame(&t, &v);
    try testing.expectEqual(.group, nodeNamed(&got[0], "Time").?.role);
    const h = nodeNamed(&got[0], "Hours").?;
    try testing.expectEqual(.spinbutton, h.role);
    try testing.expectEqual(23, h.range.?.max);
    try testing.expectEqual(59, nodeNamed(&got[0], "Minutes").?.range.?.max);
    t_ui.key(&t.ui, .tab);
    _ = try timeFrame(&t, &v);
    t_ui.key(&t.ui, .up);
    got = try timeFrame(&t, &v);
    try testing.expect(got[1]);
    try testing.expectEqual(PlainTime{ .hour = 10, .minute = 30 }, v);
    t_ui.key(&t.ui, .tab);
    _ = try timeFrame(&t, &v);
    t_ui.keyWith(&t.ui, .a, .{ .ctrl = true });
    t_ui.typeText(&t.ui, "75");
    got = try timeFrame(&t, &v);
    try testing.expectEqual(PlainTime{ .hour = 10, .minute = 59 }, v);
}

test "#579: a time field keeps the value's seconds and nanoseconds, which it doesn't show" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: PlainTime = .{ .hour = 9, .minute = 30, .second = 15, .nanosecond = 500 };
    _ = try timeFrame(&t, &v);
    try testing.expectEqual(PlainTime{ .hour = 9, .minute = 30, .second = 15, .nanosecond = 500 }, v);
    t_ui.key(&t.ui, .tab);
    _ = try timeFrame(&t, &v);
    t_ui.key(&t.ui, .up);
    _ = try timeFrame(&t, &v);
    try testing.expectEqual(PlainTime{ .hour = 10, .minute = 30, .second = 15, .nanosecond = 500 }, v);
}

fn nodeOf(f: *const Ui.Frame, role: @import("../core/semantics.zig").Role, name: []const u8) ?Node {
    for (f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, name)) return n;
    return null;
}

fn focusNode(t: *t_ui.TestUi, f: *const Ui.Frame, name: []const u8) !void {
    t.ui.input.focused = (nodeNamed(f, name) orelse return error.TestUnexpectedResult).id;
}

test "#431 fix 1: Enter on the last enabled Next Year, which then disables itself, leaves the focus on the current day; arrows go on" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .max = ymd(2027, 12, 31) };
    var v: ?PlainDate = ymd(2026, 12, 9);
    var got = try cal(&t, &v, opts);
    try testing.expect(!nodeNamed(&got[0], "Next Year").?.state.disabled);
    try focusNode(&t, &got[0], "Next Year");
    t_ui.key(&t.ui, .enter);
    got = try cal(&t, &v, opts);
    got = try cal(&t, &v, opts);
    try testing.expect(nodeNamed(&got[0], "Next Year").?.state.disabled);
    try testing.expectEqualStrings("Thursday 9 December 2027", focusedLabel(&got[0]));
    t_ui.key(&t.ui, .right);
    got = try cal(&t, &v, opts);
    try testing.expectEqualStrings("Friday 10 December 2027", focusedLabel(&got[0]));
    // The popup's calendar too.
    var w: ?PlainDate = ymd(2026, 12, 9);
    try openField(&t, &w, opts);
    var g2 = try field(&t, &w, opts);
    try focusNode(&t, &g2[0], "Next Year");
    t_ui.key(&t.ui, .enter);
    _ = try field(&t, &w, opts);
    g2 = try field(&t, &w, opts);
    try testing.expectEqualStrings("Thursday 9 December 2027", focusedLabel(&g2[0]));
}

test "#431 fix 2: a day other than the keyboard's focused from outside (a screen reader's GrabFocus) takes the keys" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    const got0 = try cal(&t, &v, .{});
    try focusNode(&t, &got0[0], "Monday 14 December 2026");
    t_ui.key(&t.ui, .right);
    var got = try cal(&t, &v, .{});
    got = try cal(&t, &v, .{});
    try testing.expectEqualStrings("Tuesday 15 December 2026", focusedLabel(&got[0]));
}

test "#431 fix 4: a month changed by a header button is a new status node, announced" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    var got = try cal(&t, &v, .{});
    const before = nodeOf(&got[0], .status, "December 2026") orelse return error.TestUnexpectedResult;
    try focusNode(&t, &got[0], "Next Month");
    t_ui.key(&t.ui, .enter);
    got = try cal(&t, &v, .{});
    const after = nodeOf(&got[0], .status, "January 2027") orelse return error.TestUnexpectedResult;
    try testing.expect(after.id != before.id and after.id != .none);
}

test "#431 fix 5: the date field's node tells the format, and why text was refused" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due", .min = ymd(2026, 12, 3), .max = ymd(2027, 1, 31) };
    var v: ?PlainDate = ymd(2026, 12, 9);
    var got = try field(&t, &v, opts);
    try testing.expectEqualStrings("Wednesday 9 December 2026", nodeOf(&got[0], .text_input, "Due").?.description);
    const cases = [_][2][]const u8{
        .{ "zz", not_a_date },
        .{ "2026-12-01", "Must be on or after 3 December 2026" },
        .{ "2027-02-01", "Must be on or before 31 January 2027" },
    };
    for (cases) |c| {
        try typeInField(&t, &v, opts, c[0]);
        t_ui.key(&t.ui, .enter);
        got = try field(&t, &v, opts);
        try testing.expectEqualStrings(c[1], nodeOf(&got[0], .text_input, "Due").?.description);
    }
}

/// A date field in a `beginField` "Due" with the date hint; the frame
/// ended.
fn inField(t: *t_ui.TestUi, v: *?PlainDate, opts: Options) !struct { Ui.Frame, Result } {
    var got = try inFieldFrame(t, v, opts);
    try got[0].end();
    return got;
}

/// `inField`, the frame not ended.
fn inFieldFrame(t: *t_ui.TestUi, v: *?PlainDate, opts: Options) !struct { Ui.Frame, Result } {
    var f = try t.frame(400, 100, 1);
    var fld = try field_mod.beginField(&f, @src(), .{ .x = 10, .y = 10, .w = 380, .h = 80 }, "Due", .{ .hint = date_field_hint });
    var o = opts;
    o.field = &fld;
    const r = try dateField(&f, @src(), fld.control, v, o);
    try fld.end();
    return .{ f, r };
}

/// Clicks `inField`'s text, selects it all and types `text`.
fn typeInto(t: *t_ui.TestUi, v: *?PlainDate, opts: Options, text: []const u8) !void {
    const got = try inField(t, v, opts);
    try clickNode(t, &got[0], "Due");
    _ = try inField(t, v, opts);
    t_ui.keyWith(&t.ui, .a, .{ .ctrl = true });
    t_ui.typeText(&t.ui, text);
}

test "#588: the field reads words as they are typed, tells the reading in its description, and takes it on Enter" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due", .today = ymd(2026, 12, 9) };
    var v: ?PlainDate = null;
    var got = try field(&t, &v, opts);
    try testing.expectEqualStrings(date_field_hint, nodeOf(&got[0], .text_input, "Due").?.description);
    try typeInField(&t, &v, opts, "next fri");
    got = try field(&t, &v, opts);
    try testing.expectEqual(@as(?PlainDate, null), v);
    try testing.expectEqualStrings("Friday 18 December 2026", nodeOf(&got[0], .text_input, "Due").?.description);
    try testing.expect(!nodeOf(&got[0], .text_input, "Due").?.state.invalid);
    // Not a date yet: the last reading stays said, no error, nothing
    // told for each key.
    try typeInField(&t, &v, opts, "next f");
    got = try field(&t, &v, opts);
    try testing.expectEqualStrings("Friday 18 December 2026", nodeOf(&got[0], .text_input, "Due").?.description);
    try testing.expect(!nodeOf(&got[0], .text_input, "Due").?.state.invalid);
    try typeInField(&t, &v, opts, "12 Dec 2027");
    t_ui.key(&t.ui, .enter);
    got = try field(&t, &v, opts);
    try testing.expect(got[1].changed);
    try testing.expectEqual(@as(?PlainDate, ymd(2027, 12, 12)), v);
    try testing.expectEqualStrings("Sunday 12 December 2027", nodeOf(&got[0], .text_input, "Due").?.description);
    // A birth date: the past, two-digit years in the last 100.
    var past = opts;
    past.prefer = .past;
    try typeInField(&t, &v, past, "13/02/74");
    t_ui.key(&t.ui, .enter);
    _ = try field(&t, &v, past);
    try testing.expectEqual(@as(?PlainDate, ymd(1974, 2, 13)), v);
    // Past the picker's years: refused.
    try typeInField(&t, &v, opts, "1 jan 10000");
    t_ui.key(&t.ui, .enter);
    got = try field(&t, &v, opts);
    try testing.expectEqual(@as(?PlainDate, ymd(1974, 2, 13)), v);
    try testing.expectEqualStrings("Must be on or before 31 December 9999", nodeOf(&got[0], .text_input, "Due").?.description);
}

test "#588: in a form field the reading is the message line, the control's described_by; a refusal is its error" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due", .today = ymd(2026, 12, 9) };
    var v: ?PlainDate = ymd(2026, 12, 9);
    var got = try inField(&t, &v, opts);
    const msg = nodeOf(&got[0], .label, "Wednesday 9 December 2026") orelse return error.TestUnexpectedResult;
    const ctl = nodeOf(&got[0], .text_input, "Due").?;
    try testing.expectEqual(msg.id, ctl.described_by);
    try testing.expectEqualStrings("Wednesday 9 December 2026", ctl.description);
    try typeInto(&t, &v, opts, "tomorrow");
    got = try inField(&t, &v, opts);
    try testing.expect(nodeOf(&got[0], .label, "Thursday 10 December 2026") != null);
    try typeInto(&t, &v, opts, "zz");
    t_ui.key(&t.ui, .enter);
    got = try inField(&t, &v, opts);
    try testing.expect(nodeOf(&got[0], .alert, not_a_date) != null);
    try testing.expect(nodeOf(&got[0], .text_input, "Due").?.state.invalid);
    v = null;
    got = try inField(&t, &v, opts);
    try testing.expect(nodeOf(&got[0], .label, date_field_hint) != null);
}

test "#588: a numeric date that reads two ways offers the other, taken by a click and by keys" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due", .today = ymd(2026, 12, 9) };
    var v: ?PlainDate = null;
    _ = try inField(&t, &v, opts);
    try typeInto(&t, &v, opts, "1/2/2027");
    var got = try inField(&t, &v, opts);
    try testing.expectEqualStrings("Monday 1 February 2027, or Saturday 2 January 2027", nodeOf(&got[0], .text_input, "Due").?.description);
    const offer = nodeOf(&got[0], .button, "Did you mean 2 Jan 2027?") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Saturday 2 January 2027", offer.description);
    t_ui.key(&t.ui, .enter);
    got = try inField(&t, &v, opts);
    try testing.expectEqual(@as(?PlainDate, ymd(2027, 2, 1)), v);
    const link = nodeOf(&got[0], .button, "Did you mean 2 Jan 2027?").?.bounds;
    t_ui.click(&t.ui, link.x + link.w / 2, link.y + link.h / 2);
    got = try inField(&t, &v, opts);
    got = try inField(&t, &v, opts);
    try testing.expectEqual(@as(?PlainDate, ymd(2027, 1, 2)), v);
    try testing.expect(!offered(&got[0]));
    try testing.expectEqualStrings("Saturday 2 January 2027", nodeOf(&got[0], .text_input, "Due").?.description);
    // The focus back on the text, which shows the date taken.
    try testing.expectEqualStrings("Due", focusedLabel(&got[0]));

    // By keys: Tab takes the text, Tab again past the calendar button
    // to the link, Enter.
    try typeInto(&t, &v, opts, "3/4/2027");
    t_ui.key(&t.ui, .tab);
    got = try inField(&t, &v, opts);
    try testing.expectEqual(@as(?PlainDate, ymd(2027, 4, 3)), v);
    t_ui.key(&t.ui, .tab);
    got = try inField(&t, &v, opts);
    try testing.expectEqualStrings("Did you mean 4 Mar 2027?", focusedLabel(&got[0]));
    t_ui.key(&t.ui, .enter);
    got = try inField(&t, &v, opts);
    try testing.expectEqual(@as(?PlainDate, ymd(2027, 3, 4)), v);
    got = try inField(&t, &v, opts);
    try testing.expectEqualStrings("Due", focusedLabel(&got[0]));

    // One reading, or the app's order: nothing offered.
    try typeInto(&t, &v, opts, "13/02/2027");
    got = try inField(&t, &v, opts);
    try testing.expect(!offered(&got[0]));
    var us = opts;
    us.numeric = .mdy;
    try typeInto(&t, &v, us, "1/2/2027");
    t_ui.key(&t.ui, .enter);
    got = try inField(&t, &v, us);
    try testing.expectEqual(@as(?PlainDate, ymd(2027, 1, 2)), v);
    try testing.expect(!offered(&got[0]));
}

test "review of #589: the other reading taken: the calendar button and the text say it in that frame" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due", .today = ymd(2026, 12, 9) };
    var v: ?PlainDate = null;
    _ = try inField(&t, &v, opts);
    try typeInto(&t, &v, opts, "1/2/2027");
    t_ui.key(&t.ui, .enter);
    var got = try inField(&t, &v, opts);
    const link = nodeOf(&got[0], .button, "Did you mean 2 Jan 2027?").?.bounds;
    t_ui.click(&t.ui, link.x + link.w / 2, link.y + link.h / 2);
    got = try inField(&t, &v, opts);
    try testing.expectEqual(@as(?PlainDate, ymd(2027, 1, 2)), v);
    try testing.expectEqualStrings("Saturday 2 January 2027", nodeOf(&got[0], .button, button_label).?.description);
    try testing.expectEqualStrings("Saturday 2 January 2027", nodeOf(&got[0], .text_input, "Due").?.description);
    try testing.expectEqualStrings("2027-01-02", nodeOf(&got[0], .text_input, "Due").?.value);
}

test "review of #589: the other reading kept is offered only while the limits take it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due", .today = ymd(2026, 12, 9) };
    var v: ?PlainDate = null;
    _ = try inField(&t, &v, opts);
    try typeInto(&t, &v, opts, "1/2/2027");
    t_ui.key(&t.ui, .enter);
    var got = try inField(&t, &v, opts);
    try testing.expect(offered(&got[0]));
    var later = opts;
    later.min = ymd(2027, 1, 15);
    got = try inField(&t, &v, later);
    try testing.expect(!offered(&got[0]));
    got = try inField(&t, &v, opts);
    try testing.expect(offered(&got[0]));
}

fn offered(f: *const Ui.Frame) bool {
    for (f.semantics.nodes.items) |n| if (std.mem.startsWith(u8, n.label, "Did you mean")) return true;
    return false;
}

test "review of #588: the other reading goes once the focus leaves the field, and isn't offered while disabled" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due", .today = ymd(2026, 12, 9) };
    var v: ?PlainDate = null;
    _ = try inField(&t, &v, opts);
    try typeInto(&t, &v, opts, "1/2/2027");
    t_ui.key(&t.ui, .enter);
    var got = try inField(&t, &v, opts);
    try testing.expect(offered(&got[0]));
    // Elsewhere: gone, and not back when the focus returns.
    t.ui.input.focused = .none;
    _ = try inField(&t, &v, opts);
    got = try inField(&t, &v, opts);
    try testing.expect(!offered(&got[0]));
    try clickNode(&t, &got[0], "Due");
    got = try inField(&t, &v, opts);
    try testing.expect(!offered(&got[0]));
    // Disabled: none.
    try typeInto(&t, &v, opts, "3/4/2027");
    t_ui.key(&t.ui, .enter);
    got = try inField(&t, &v, opts);
    try testing.expect(offered(&got[0]));
    var off = opts;
    off.disabled = true;
    got = try inField(&t, &v, off);
    try testing.expect(!offered(&got[0]));
}

test "review of #588: typing a date tells a screen reader its reading once, not a half-typed date or error per key" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due", .today = ymd(2026, 12, 9), .min = ymd(2026, 12, 9) };
    var v: ?PlainDate = null;
    _ = try field(&t, &v, opts);
    try typeInField(&t, &v, opts, "");
    var said: [8][]const u8 = undefined;
    var n: usize = 0;
    var last: []const u8 = "";
    const typed = "13/02/2027";
    for (0..typed.len) |k| {
        t_ui.typeText(&t.ui, typed[k .. k + 1]);
        const got = try field(&t, &v, opts);
        const d = nodeOf(&got[0], .text_input, "Due").?.description;
        try testing.expect(!nodeOf(&got[0], .text_input, "Due").?.state.invalid);
        if (!std.mem.eql(u8, d, last)) {
            said[n] = try testing.allocator.dupe(u8, d);
            n += 1;
            last = said[n - 1];
        }
    }
    defer for (said[0..n]) |x| testing.allocator.free(x);
    // The hint, then the date once it reads ("13/02/20" is 2020, before
    // the first day: not said).
    try testing.expectEqual(2, n);
    try testing.expectEqualStrings(date_field_hint, said[0]);
    try testing.expectEqualStrings("Saturday 13 February 2027", said[1]);
}

test "golden: a date field's message line offering the other reading, light, dark and high contrast dark" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const names = .{ "date_field_offer_light", "date_field_offer_dark", "date_field_offer_high_contrast_dark" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k == 0) Theme.light else Theme.dark;
        t.ui.high_contrast = k == 2;
        var v: ?PlainDate = null;
        const opts: Options = .{ .label = "Due", .today = ymd(2026, 12, 9), .key = k };
        try typeInto(&t, &v, opts, "1/2/2027");
        t_ui.key(&t.ui, .enter);
        _ = try inField(&t, &v, opts);
        var got = try inFieldFrame(&t, &v, opts);
        const b = try t.render(&got[0]);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
        t.ui.input.focused = .none;
    }
}

test "review of #588: a field with no hint has no message line: the reading is only the description" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    var f = try t.frame(400, 420, 1);
    var fld = try field_mod.beginField(&f, @src(), .{ .x = 10, .y = 10, .w = 380, .h = 60 }, "Due", .{});
    _ = try dateField(&f, @src(), fld.control, &v, .{ .label = "Due", .field = &fld });
    try fld.end();
    try f.end();
    try testing.expect(nodeOf(&f, .label, "Wednesday 9 December 2026") == null);
    try testing.expectEqualStrings("Wednesday 9 December 2026", nodeOf(&f, .text_input, "Due").?.description);
}

test "review of #548: limits changed after a refusal: the reason follows them, a limit gone no longer refuses" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due", .min = ymd(2026, 12, 3), .max = ymd(2027, 1, 31) };
    var v: ?PlainDate = ymd(2026, 12, 9);
    _ = try field(&t, &v, opts);
    try typeInField(&t, &v, opts, "2026-12-01");
    t_ui.key(&t.ui, .enter);
    var got = try field(&t, &v, opts);
    try testing.expectEqualStrings("Must be on or after 3 December 2026", nodeOf(&got[0], .text_input, "Due").?.description);
    var o2 = opts;
    o2.min = ymd(2026, 12, 2);
    got = try field(&t, &v, o2);
    try testing.expectEqualStrings("Must be on or after 2 December 2026", nodeOf(&got[0], .text_input, "Due").?.description);
    o2.min = null; // past dates allowed now
    got = try field(&t, &v, o2);
    const n = nodeOf(&got[0], .text_input, "Due").?;
    // Taken once it is sent again; until then, what it reads as.
    try testing.expectEqualStrings("Tuesday 1 December 2026", n.description);
    try testing.expect(!n.state.invalid);
    // The limit back: the submitted text is refused again, at once.
    got = try field(&t, &v, opts);
    try testing.expectEqualStrings("Must be on or after 3 December 2026", nodeOf(&got[0], .text_input, "Due").?.description);
    try testing.expect(nodeOf(&got[0], .text_input, "Due").?.state.invalid);
    try testing.expectEqual(ymd(2026, 12, 9), v);

    try typeInField(&t, &v, opts, "2027-02-01");
    t_ui.key(&t.ui, .enter);
    got = try field(&t, &v, opts);
    try testing.expectEqualStrings("Must be on or before 31 January 2027", nodeOf(&got[0], .text_input, "Due").?.description);
    o2 = opts;
    o2.max = null;
    got = try field(&t, &v, o2);
    try testing.expectEqualStrings("Monday 1 February 2027", nodeOf(&got[0], .text_input, "Due").?.description);
}

test "#431 fix 6: today chosen: its ring on the accent fill is on_accent, no unaudited pair" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]Theme{ Theme.light, Theme.dark }) |theme| {
        t.ui.theme = theme;
        var v: ?PlainDate = ymd(2026, 12, 9);
        const got = try cal(&t, &v, .{ .today = ymd(2026, 12, 9) });
        const c = got[0].theme.colors;
        const r = nodeNamed(&got[0], "Wednesday 9 December 2026").?.bounds;
        try testing.expect(borderIn(&got[0], r, c.on_accent));
        try testing.expect(!borderIn(&got[0], r, c.text));
        try testing.expect(!borderIn(&got[0], r, c.surface));
    }
}

test "#431 fix 7, 8: tooltips carry the keys: header buttons and the calendar button" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    _ = try cal(&t, &v, .{});
    var got = try cal(&t, &v, .{});
    const want = [_][2][]const u8{
        .{ "Previous Year", "Previous Year (Shift+Page Up)" },
        .{ "Previous Month", "Previous Month (Page Up)" },
        .{ "Next Month", "Next Month (Page Down)" },
        .{ "Next Year", "Next Year (Shift+Page Down)" },
    };
    for (want) |w| try testing.expectEqualStrings(w[1], nodeNamed(&got[0], w[0]).?.description);
    // The calendar button's, shown once the keyboard is on it.
    t.ui.input.focused = .none;
    _ = try field(&t, &v, .{});
    for (0..2) |_| t_ui.key(&t.ui, .tab);
    _ = try field(&t, &v, .{});
    t.ui.clock_ms = 5000;
    _ = try field(&t, &v, .{});
    const g2 = try field(&t, &v, .{});
    try testing.expect(nodeOf(&g2[0], .tooltip, "Choose Date (Alt+Down)") != null);
    _ = &got;
}

test "#431 fix 9: the calendar grows with the text, the widest month's title unclipped" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(800, 800, 1);
    const small = try calendarContent(&f, .{});
    const opts: Options = .{ .style = .{ .text_size = 24 } };
    const big = try calendarContent(&f, opts);
    try testing.expect(big.max_width > small.max_width);
    try testing.expect(big.height(big.ctx, big.max_width) > small.height(small.ctx, small.max_width));
    try f.end();
    var v: ?PlainDate = ymd(2026, 9, 9);
    f = try t.frame(800, 800, 1);
    const r: Rect = .{ .x = 0, .y = 0, .w = big.max_width, .h = big.height(big.ctx, big.max_width) };
    _ = try calendar(&f, @src(), r, &v, opts);
    const title = nodeOf(&f, .button, "September 2026") orelse return error.TestUnexpectedResult;
    const tw = @import("../text/measure.zig").width(f.faces, "September 2026", 24);
    try testing.expect(title.bounds.w >= tw + 16);
    try f.end();
}

test "#431 fix 10: Alt+Down in the date field opens its calendar" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    _ = try field(&t, &v, .{});
    t_ui.click(&t.ui, field_rect.x + 4, field_rect.y + 4);
    _ = try field(&t, &v, .{});
    t_ui.keyWith(&t.ui, .down, .{ .alt = true });
    _ = try field(&t, &v, .{});
    const got = try field(&t, &v, .{});
    try testing.expect(nodeNamed(&got[0], button_name).?.state.expanded);
    try testing.expectEqualStrings("Wednesday 9 December 2026", focusedLabel(&got[0]));
}

test "#579: dates outside years 1 to 9999 or not days at all, as value, min, max or today: no panic; the field shows the value, the keyboard's day stays in 1 to 9999" {
    const odd = [_]PlainDate{
        ymd(0, 6, 15),                            ymd(10000, 1, 1),
        .{ .year = -5, .month = 3, .day = 1 },    .{ .year = 2026, .month = 0, .day = 9 },
        .{ .year = 2026, .month = 15, .day = 0 }, .{ .year = 2026, .month = 2, .day = 31 },
    };
    for (odd) |d| {
        for (0..4) |slot| {
            var t: t_ui.TestUi = undefined;
            try t.init();
            defer t.deinit();
            var v: ?PlainDate = if (slot == 0) d else ymd(2026, 12, 9);
            const opts: Options = switch (slot) {
                0 => .{ .label = "Due" },
                1 => .{ .label = "Due", .min = d },
                2 => .{ .label = "Due", .max = d },
                else => .{ .label = "Due", .today = d },
            };
            _ = try cal(&t, &v, opts);
            _ = try cal(&t, &v, opts);
            var t2: t_ui.TestUi = undefined;
            try t2.init();
            defer t2.deinit();
            var v2 = v;
            _ = try field(&t2, &v2, opts);
            t_ui.click(&t2.ui, field_rect.x + 4, field_rect.y + 4);
            _ = try field(&t2, &v2, opts);
            t_ui.keyWith(&t2.ui, .down, .{ .alt = true });
            _ = try field(&t2, &v2, opts);
            const got = try field(&t2, &v2, opts);
            if (slot == 0 and d.valid()) {
                var buf: [16]u8 = undefined;
                try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{f}", .{d}), nodeNamed(&got[0], "Due").?.value);
            }
            if (slot == 0 and d.year == 0) try testing.expectEqualStrings("Monday 1 January 1", focusedLabel(&got[0]));
            if (slot == 0 and d.year == 10000) try testing.expectEqualStrings("Friday 31 December 9999", focusedLabel(&got[0]));
        }
    }
}

test "review of #589: min after max: Enter and Space on the popup's day pick nothing, the popup stays" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due", .min = ymd(2026, 12, 20), .max = ymd(2026, 12, 10) };
    var v: ?PlainDate = null;
    try openField(&t, &v, opts);
    // The keyboard's day (max, the nearest it can be to min) has the
    // keys, though no day is live to show it.
    for ([_]Key{ .enter, .space }) |k| {
        t_ui.key(&t.ui, k);
        const got = try field(&t, &v, opts);
        try testing.expect(!got[1].changed);
        try testing.expect(nodeNamed(&got[0], button_name).?.state.expanded);
        try testing.expectEqual(@as(?PlainDate, null), v);
    }
}

test "review of #589: a value that is no day (31 February) is told and focused as the same day, its month's last" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .label = "Due" };
    var v: ?PlainDate = ymd(2026, 2, 31);
    const got = try field(&t, &v, opts);
    try testing.expectEqualStrings("Saturday 28 February 2026", nodeNamed(&got[0], button_name).?.description);
    try openField(&t, &v, opts);
    const open = try field(&t, &v, opts);
    try testing.expectEqualStrings("Saturday 28 February 2026", focusedLabel(&open[0]));
}

test "#431 fix 11: hours show two digits (09:30)" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: PlainTime = .{ .hour = 9, .minute = 5 };
    const got = try timeFrame(&t, &v);
    try testing.expectEqualStrings("09", nodeNamed(&got[0], "Hours").?.value);
    try testing.expectEqualStrings("05", nodeNamed(&got[0], "Minutes").?.value);
}

/// Opens the inline calendar's year view by Tab to its title and Enter.
fn openYears(t: *t_ui.TestUi, v: *?PlainDate, opts: Options) !struct { Ui.Frame, Result } {
    const got = try cal(t, v, opts);
    try focusNode(t, &got[0], "December 2026");
    t_ui.key(&t.ui, .enter);
    _ = try cal(t, v, opts);
    return cal(t, v, opts);
}

test "#431 fix 16: the month title opens a year grid by key and click; the title says so" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    var got = try cal(&t, &v, .{ .today = ymd(2025, 3, 1) });
    _ = try cal(&t, &v, .{});
    got = try cal(&t, &v, .{});
    const title = nodeOf(&got[0], .button, "December 2026") orelse return error.TestUnexpectedResult;
    try testing.expect(title.state.expandable and !title.state.expanded);
    try testing.expectEqualStrings("Choose Year", title.description);
    // Tab: the title is a stop between the month buttons.
    t.ui.input.focused = .none;
    for (0..3) |_| t_ui.key(&t.ui, .tab);
    got = try cal(&t, &v, .{});
    try testing.expectEqualStrings("December 2026", focusedLabel(&got[0]));
    t_ui.key(&t.ui, .enter);
    _ = try cal(&t, &v, .{});
    got = try cal(&t, &v, .{});
    const grid = nodeOf(&got[0], .grid, "Years 2020–2039") orelse return error.TestUnexpectedResult;
    _ = grid;
    try testing.expectEqualStrings("2026", focusedLabel(&got[0]));
    try testing.expect(nodeOf(&got[0], .gridcell, "2026").?.state.selected);
    try testing.expect(nodeOf(&got[0], .gridcell, "2026").?.id != .none);
    try testing.expect(nodeOf(&got[0], .button, "December 2026").?.state.expanded);
    // A click on the title goes back, another opens again.
    try clickNode(&t, &got[0], "December 2026");
    got = try cal(&t, &v, .{});
    try testing.expect(nodeOf(&got[0], .grid, "December 2026") != null);
    try clickNode(&t, &got[0], "December 2026");
    got = try cal(&t, &v, .{});
    try testing.expect(nodeOf(&got[0], .grid, "Years 2020–2039") != null);
}

test "#431 fix 16: in the year grid arrows move by 1 and 4, Page by 20, Home and End to the row's ends, header buttons page" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2026, 12, 9);
    var got = try openYears(&t, &v, .{});
    const steps = [_]struct { Key, bool, []const u8 }{
        .{ .right, false, "2027" },
        .{ .down, false, "2031" },
        .{ .left, false, "2030" },
        .{ .up, false, "2026" },
        .{ .page_up, false, "2006" },
        .{ .home, false, "2004" },
        .{ .end, false, "2007" },
        .{ .page_down, false, "2027" },
        .{ .page_up, true, "1927" },
    };
    for (steps) |s| {
        t_ui.keyWith(&t.ui, s[0], .{ .shift = s[1] });
        got = try cal(&t, &v, .{});
        try testing.expectEqualStrings(s[2], focusedLabel(&got[0]));
    }
    try testing.expect(nodeOf(&got[0], .grid, "Years 1920–1939") != null);
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 9)), v);
    try testing.expectEqualStrings("Next 20 Years (Page Down)", nodeNamed(&got[0], "Next 20 Years").?.description);
    try clickNode(&t, &got[0], "Next 20 Years");
    got = try cal(&t, &v, .{});
    try testing.expect(nodeOf(&got[0], .grid, "Years 1940–1959") != null);
}

test "#431 fix 16: a year far back picked by Page Up lands on its same month, the focus on the day" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = ymd(2028, 2, 29);
    var got = try cal(&t, &v, .{});
    try focusNode(&t, &got[0], "February 2028");
    t_ui.key(&t.ui, .enter);
    _ = try cal(&t, &v, .{});
    for (0..3) |_| t_ui.key(&t.ui, .page_up);
    t_ui.key(&t.ui, .left);
    t_ui.key(&t.ui, .enter);
    _ = try cal(&t, &v, .{});
    got = try cal(&t, &v, .{});
    try testing.expect(nodeOf(&got[0], .grid, "February 1967") != null);
    try testing.expectEqualStrings("Tuesday 28 February 1967", focusedLabel(&got[0]));
    try testing.expectEqual(@as(?PlainDate, ymd(2028, 2, 29)), v);
    // A click on a year too.
    try focusNode(&t, &got[0], "February 1967");
    t_ui.key(&t.ui, .enter);
    _ = try cal(&t, &v, .{});
    got = try cal(&t, &v, .{});
    try clickNode(&t, &got[0], "1975");
    _ = try cal(&t, &v, .{});
    got = try cal(&t, &v, .{});
    try testing.expect(nodeOf(&got[0], .grid, "February 1975") != null);
}

test "#431 fix 16: min and max disable years; Escape goes back to the days unchanged, inline and in the popup" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const opts: Options = .{ .min = ymd(2021, 6, 1), .max = ymd(2030, 1, 31) };
    var v: ?PlainDate = ymd(2026, 12, 9);
    var got = try openYears(&t, &v, opts);
    try testing.expect(nodeOf(&got[0], .gridcell, "2020").?.state.disabled);
    try testing.expect(!nodeOf(&got[0], .gridcell, "2021").?.state.disabled);
    try testing.expect(!nodeOf(&got[0], .gridcell, "2030").?.state.disabled);
    try testing.expect(nodeOf(&got[0], .gridcell, "2031").?.state.disabled);
    try testing.expect(nodeNamed(&got[0], "Next 20 Years").?.state.disabled);
    t_ui.key(&t.ui, .right);
    t_ui.key(&t.ui, .escape);
    _ = try cal(&t, &v, opts);
    got = try cal(&t, &v, opts);
    try testing.expect(nodeOf(&got[0], .grid, "December 2026") != null);
    try testing.expectEqualStrings("Wednesday 9 December 2026", focusedLabel(&got[0]));
    // The popup: Escape leaves the years, the popup stays.
    var w: ?PlainDate = ymd(2026, 12, 9);
    try openField(&t, &w, .{});
    var g2 = try field(&t, &w, .{});
    try focusNode(&t, &g2[0], "December 2026");
    t_ui.key(&t.ui, .enter);
    _ = try field(&t, &w, .{});
    g2 = try field(&t, &w, .{});
    try testing.expect(nodeOf(&g2[0], .grid, "Years 2020–2039") != null);
    t_ui.key(&t.ui, .escape);
    _ = try field(&t, &w, .{});
    g2 = try field(&t, &w, .{});
    try testing.expect(nodeNamed(&g2[0], button_name).?.state.expanded);
    try testing.expectEqualStrings("Wednesday 9 December 2026", focusedLabel(&g2[0]));
    // A year picked in the popup doesn't close it.
    try focusNode(&t, &g2[0], "December 2026");
    t_ui.key(&t.ui, .enter);
    _ = try field(&t, &w, .{});
    t_ui.key(&t.ui, .left);
    t_ui.key(&t.ui, .enter);
    _ = try field(&t, &w, .{});
    g2 = try field(&t, &w, .{});
    try testing.expect(nodeNamed(&g2[0], button_name).?.state.expanded);
    try testing.expectEqualStrings("Tuesday 9 December 2025", focusedLabel(&g2[0]));
    try testing.expectEqual(@as(?PlainDate, ymd(2026, 12, 9)), w);
}

test "#431 fix 13: date and time fields' content fits their text, the digits unclipped" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 400, 1);
    defer f.end() catch {};
    const size = f.theme.text_sizes.body;
    const pad = 2 * f.theme.spacing.sm;
    const dc = try dateFieldContent(&f, .{});
    try testing.expect(dc.max_width >= measure.width(f.faces, "2026-12-09", size) + pad + common.controlHeight(&f));
    try testing.expectEqual(common.controlHeight(&f), dc.height(dc.ctx, dc.max_width));
    const tc = try timeFieldContent(&f, .{});
    const digits_w = measure.width(f.faces, "23", size);
    // Two fields, each its digits and padding.
    try testing.expect(tc.max_width >= 2 * (digits_w + pad));
    const t12 = try timeFieldContent(&f, .{ .hour12 = true });
    try testing.expect(t12.max_width >= tc.max_width + measure.width(f.faces, "PM", size) + pad);
    // Built at that width, the hours' text isn't clipped.
    var v: PlainTime = .{ .hour = 23, .minute = 59 };
    _ = try timeField(&f, @src(), .{ .x = 0, .y = 0, .w = tc.max_width, .h = common.controlHeight(&f) }, &v, .{});
    const clip = t_ui.first(&f, .push_clip).?;
    try testing.expect(clip.w >= digits_w);
}

fn time12(t: *t_ui.TestUi, v: *PlainTime) !struct { Ui.Frame, bool } {
    var f = try t.frame(300, 100, 1);
    const r = try timeField(&f, @src(), .{ .x = 10, .y = 10, .w = 220, .h = 30 }, v, .{ .hour12 = true });
    try f.end();
    return .{ f, r };
}

test "#431 fix 17: a 12-hour time field shows 12:15 AM, 12:00 PM, 11:59 PM, the group reading it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const cases = [_]struct { PlainTime, []const u8, []const u8, []const u8 }{
        .{ .{ .hour = 0, .minute = 15 }, "12", "AM", "12:15 AM" },
        .{ .{ .hour = 12, .minute = 0 }, "12", "PM", "12:00 PM" },
        .{ .{ .hour = 23, .minute = 59 }, "11", "PM", "11:59 PM" },
        .{ .{ .hour = 9, .minute = 30 }, "09", "AM", "9:30 AM" },
    };
    for (cases) |c| {
        var v = c[0];
        const got = try time12(&t, &v);
        try testing.expectEqualStrings(c[1], nodeOf(&got[0], .spinbutton, "Hours").?.value);
        try testing.expectEqualStrings(c[2], nodeOf(&got[0], .spinbutton, "AM/PM").?.value);
        try testing.expectEqualStrings(c[3], nodeOf(&got[0], .group, "Time").?.description);
        try testing.expectEqual(c[0], v);
    }
    var v: PlainTime = .{ .hour = 9, .minute = 30 };
    const got = try timeFrame(&t, &v);
    try testing.expectEqualStrings("09:30", nodeOf(&got[0], .group, "Time").?.description);
}

test "#577: a time field follows the desktop's clock unless the app says" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: PlainTime = .{ .hour = 9, .minute = 30 };
    t.ui.system.clock_24h = false;
    var got = try timeFrame(&t, &v);
    try got[0].end();
    try testing.expectEqualStrings("9:30 AM", nodeOf(&got[0], .group, "Time").?.description);
    try testing.expect(nodeOf(&got[0], .spinbutton, "AM/PM") != null);
    t.ui.system.clock_24h = true;
    got = try time12(&t, &v); // the app's 12 hours win
    try testing.expectEqualStrings("9:30 AM", nodeOf(&got[0], .group, "Time").?.description);
    got = try timeFrame(&t, &v);
    try got[0].end();
    try testing.expectEqualStrings("09:30", nodeOf(&got[0], .group, "Time").?.description);
    // Its content makes room for AM/PM only when shown.
    var f = try t.frame(300, 100, 1);
    const w24 = (try timeFieldContent(&f, .{})).min_width;
    try f.end();
    t.ui.system.clock_24h = false;
    f = try t.frame(300, 100, 1);
    try testing.expect((try timeFieldContent(&f, .{})).min_width > w24);
    try f.end();
}

test "#431 fix 17: AM/PM flips by Up, Down, Space, a click, A and P; Tab goes hours, minutes, AM/PM; typed 12 AM is 0" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: PlainTime = .{ .hour = 9, .minute = 30 };
    _ = try time12(&t, &v);
    for ([_][]const u8{ "Hours", "Minutes", "AM/PM" }) |want| {
        t_ui.key(&t.ui, .tab);
        const got = try time12(&t, &v);
        try testing.expectEqualStrings(want, focusedLabel(&got[0]));
    }
    const steps = [_]struct { Key, u5 }{ .{ .up, 21 }, .{ .down, 9 }, .{ .space, 21 }, .{ .a, 9 }, .{ .a, 9 }, .{ .p, 21 } };
    for (steps) |s| {
        t_ui.key(&t.ui, s[0]);
        const got = try time12(&t, &v);
        try testing.expectEqual(s[1], v.hour);
        _ = got;
    }
    var got = try time12(&t, &v);
    try clickNode(&t, &got[0], "AM/PM");
    got = try time12(&t, &v);
    try testing.expect(got[1]);
    try testing.expectEqual(9, v.hour);
    // Typed 12 with AM: midnight; 13 clamps to 12.
    const hours = nodeOf(&got[0], .spinbutton, "Hours").?;
    t_ui.click(&t.ui, hours.bounds.x + 4, hours.bounds.y + 4);
    _ = try time12(&t, &v);
    t_ui.keyWith(&t.ui, .a, .{ .ctrl = true });
    t_ui.typeText(&t.ui, "12");
    _ = try time12(&t, &v);
    try testing.expectEqual(PlainTime{ .hour = 0, .minute = 30 }, v);
    t_ui.keyWith(&t.ui, .a, .{ .ctrl = true });
    t_ui.typeText(&t.ui, "13");
    _ = try time12(&t, &v);
    try testing.expectEqual(PlainTime{ .hour = 0, .minute = 30 }, v);
}

test "#431 fix 17: out of memory anywhere in frames of a 12-hour time field comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").sans);
            var faces = [_]@import("../text/measure.zig").Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            var v: PlainTime = .{ .hour = 9, .minute = 30 };
            for (0..3) |k| {
                if (k == 1) t_ui.click(&ui, 200, 25);
                if (k == 2) t_ui.key(&ui, .up);
                var f = try ui.begin(300, 100, 1);
                _ = try timeField(&f, @src(), .{ .x = 10, .y = 10, .w = 220, .h = 30 }, &v, .{ .hour12 = true });
                try f.end();
            }
        }
    }.run, .{});
}

/// A calendar and an open date field, for goldens and the memory test.
fn showcase(f: *Ui.Frame) !void {
    var v: ?PlainDate = ymd(2026, 12, 9);
    _ = try calendar(f, @src(), box, &v, .{ .today = ymd(2026, 12, 15), .min = ymd(2026, 12, 3), .max = ymd(2026, 12, 28) });
    var w: ?PlainDate = ymd(2026, 12, 9);
    _ = try dateField(f, @src(), .{ .x = 280, .y = 10, .w = 160, .h = 30 }, &w, .{ .today = ymd(2026, 12, 9), .label = "Due" });
    var tm: PlainTime = .{ .hour = 9, .minute = 30 };
    _ = try timeField(f, @src(), .{ .x = 280, .y = 50, .w = 160, .h = 30 }, &tm, .{});
}

test "golden: date picker, dark, light and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const names = .{ "date_picker_dark", "date_picker_light", "date_picker_high_contrast_dark", "date_picker_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        t.ui.high_contrast = k >= 2;
        for (0..3) |frame| {
            // The calendar's grid focused: its header's buttons are all
            // disabled (min and max in one month), so the title and the
            // grid: two Tabs.
            if (frame == 1) for (0..2) |_| t_ui.key(&t.ui, .tab);
            var f = try t.frame(460, 280, 1);
            try showcase(&f);
            if (frame < 2) {
                try f.end();
                continue;
            }
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
        t.ui.input.focused = .none;
    }
}

test "golden: the date field's popup open, today the day chosen, light, dark and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const names = .{ "date_picker_popup_light", "date_picker_popup_dark", "date_picker_popup_high_contrast_light", "date_picker_popup_high_contrast_dark" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.light else Theme.dark;
        t.ui.high_contrast = k >= 2;
        var v: ?PlainDate = ymd(2026, 12, 9);
        const opts: Options = .{ .today = ymd(2026, 12, 9), .label = "Due", .key = k };
        for (0..3) |frame| {
            if (frame == 1) clickButton(&t);
            t.ui.clock_ms = @intCast(frame * 1000); // past the popup's fade
            var f = try t.frame(300, 330, 1);
            _ = try dateField(&f, @src(), field_rect, &v, opts);
            if (frame < 2) {
                try f.end();
                continue;
            }
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
        t.ui.input.focused = .none;
    }
}

test "golden: the year grid, light, dark and high contrast dark" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const names = .{ "date_picker_years_light", "date_picker_years_dark", "date_picker_years_high_contrast_dark" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k == 0) Theme.light else Theme.dark;
        t.ui.high_contrast = k == 2;
        var v: ?PlainDate = ymd(2026, 12, 9);
        const opts: Options = .{ .today = ymd(2025, 6, 1), .min = ymd(2012, 1, 1), .max = ymd(2036, 12, 31), .key = k };
        for (0..3) |frame| {
            // The title clicked: the years, the keyboard on 2026.
            if (frame == 1) t_ui.click(&t.ui, box.x + box.w / 2, box.y + 15);
            var f = try t.frame(280, 290, 1);
            _ = try calendar(&f, @src(), box, &v, opts);
            if (frame < 2) {
                try f.end();
                continue;
            }
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
        t.ui.input.focused = .none;
    }
}

test "golden: a 12-hour time field, light and dark" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const names = .{ "date_picker_time12_light", "date_picker_time12_dark" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k == 0) Theme.light else Theme.dark;
        var v: PlainTime = .{ .hour = 21, .minute = 5 };
        var f = try t.frame(240, 50, 1);
        _ = try timeField(&f, @src(), .{ .x = 10, .y = 10, .w = 160, .h = 30 }, &v, .{ .hour12 = true, .key = k });
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "#431: out of memory anywhere in two frames of a calendar, an open date field and a time field comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").sans);
            var faces = [_]@import("../text/measure.zig").Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            for (0..2) |k| {
                if (k == 1) t_ui.click(&ui, 430, 25);
                var f = try ui.begin(460, 420, 1);
                try showcase(&f);
                try f.end();
            }
        }
    }.run, .{});
}

test "#431 fix 16: out of memory anywhere over frames opening and moving in the year grid comes back as an error, leaking nothing" {
    // Not `checkAllAllocationFailures`: the days' text runs dropped when
    // the years show compact the run cache, and a failure there is
    // swallowed on purpose (the cache works as it is).
    const R = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").sans);
            var faces = [_]@import("../text/measure.zig").Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            for (0..4) |k| {
                if (k == 1) t_ui.click(&ui, box.x + box.w / 2, box.y + 15);
                if (k == 2) t_ui.key(&ui, .right);
                if (k == 3) t_ui.key(&ui, .enter);
                var f = try ui.begin(300, 340, 1);
                var v: ?PlainDate = ymd(2026, 12, 9);
                _ = try calendar(&f, @src(), box, &v, .{ .today = ymd(2026, 12, 9) });
                try f.end();
            }
        }
    };
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(t_ui.no_growth, .{ .fail_index = i });
        R.run(fa.allocator()) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        if (!fa.has_induced_failure) break;
    }
    try testing.expect(i > 100);
}

/// Midnight in Paris after `date`, in winter (UTC+1): 23:00 UTC on
/// `date`, in ns since 1970.
fn parisMidnight(date: PlainDate) i96 {
    return (@as(i96, date.epochDays()) * 86_400 + 23 * 3600) * std.time.ns_per_s;
}

/// `t`'s Ui in Paris (the tz tests' fixture) at `date` `hour`:`minute`
/// UTC.
fn wallInParis(t: *t_ui.TestUi, date: PlainDate, hour: i64, minute: i64) !void {
    if (t.ui.local_zone == null) t.ui.local_zone = .{
        .zone = try time.Zone.parseTzif(testing.allocator, "Europe/Paris", @embedFile("../time/testdata/zoneinfo/Europe_Paris")),
    };
    t.ui.wall = .{ .ns = (@as(i96, date.epochDays()) * 86_400 + hour * 3600 + minute * 60) * std.time.ns_per_s };
}

test "#572: today by default is the frame's; across midnight in Paris the ring moves, a frame asked for it only while shown" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    // 23:30 in Paris on the 9th.
    try wallInParis(&t, ymd(2026, 12, 9), 22, 30);
    var v: ?PlainDate = null;
    var got = try cal(&t, &v, .{});
    try testing.expectEqualStrings("Today", nodeNamed(&got[0], "Wednesday 9 December 2026").?.description);
    // Midnight in 30 minutes: a frame then, on the wall clock (23:00 UTC).
    try testing.expectEqual(@as(?time.Instant, .{ .ns = parisMidnight(ymd(2026, 12, 9)) }), got[0].redraw_at);
    try testing.expectEqual(null, got[0].redraw_in);
    try got[0].end();
    // Past midnight: the 10th.
    try wallInParis(&t, ymd(2026, 12, 9), 23, 0);
    got = try cal(&t, &v, .{});
    try testing.expectEqualStrings("Today", nodeNamed(&got[0], "Thursday 10 December 2026").?.description);
    try testing.expect(!std.mem.eql(u8, "Today", nodeNamed(&got[0], "Wednesday 9 December 2026").?.description));
    try testing.expectEqual(@as(?time.Instant, .{ .ns = parisMidnight(ymd(2026, 12, 10)) }), got[0].redraw_at);
    try got[0].end();
    // Thirty seconds before midnight: a frame at midnight.
    try wallInParis(&t, ymd(2026, 12, 10), 22, 59);
    t.ui.wall.ns += 30 * std.time.ns_per_s;
    got = try cal(&t, &v, .{});
    try testing.expectEqual(@as(?time.Instant, .{ .ns = parisMidnight(ymd(2026, 12, 10)) }), got[0].redraw_at);
    try got[0].end();
    // A closed date field shows no calendar: no frame at midnight.
    const closed = try field(&t, &v, .{});
    try testing.expectEqual(null, closed[0].redraw_at);
    // The app's own today: its own, no frame asked.
    got = try cal(&t, &v, .{ .today = ymd(2026, 12, 15) });
    try testing.expectEqualStrings("Today", nodeNamed(&got[0], "Tuesday 15 December 2026").?.description);
    try testing.expectEqual(null, got[0].redraw_at);
    try got[0].end();
}

test "#594: a wall clock stepped past midnight (a suspend) moves today at once, no awake time passing" {
    const Headless = @import("../platform/headless/Window.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    try wallInParis(&t, ymd(2026, 12, 9), 21, 0);
    var w: Headless = try .open(testing.allocator, 300, 340, 1);
    defer w.close();
    // 22:00 in Paris on the 9th, two hours before midnight.
    w.wall_ns = t.ui.wall.ns;
    const App = struct {
        w: *Headless,
        v: ?PlainDate = null,
        // Today and the frame clock in the second frame.
        today: ?PlainDate = null,
        clock: i64 = 0,
        frames: usize = 0,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            app.frames += 1;
            _ = try calendar(f, @src(), box, &app.v, .{});
            if (app.frames == 2) {
                app.today = f.today();
                app.clock = f.time_ms;
            }
            // The machine sleeps three hours: the wall clock jumps, the
            // frame clock doesn't.
            if (app.frames == 1) app.w.wall_ns += 3 * 3600 * std.time.ns_per_s;
        }
    };
    var app: App = .{ .w = &w };
    w.advance(90 * 1000);
    try t.ui.run(testing.io, &w, &app, App.build);
    try testing.expectEqual(ymd(2026, 12, 10), app.today);
    try testing.expect(app.clock < 1000);
    try testing.expectEqual(3, app.frames); // the second, then the close
}

test "#572: at the end of the range there is no next midnight: no frame asked" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.wall = time.Instant.max;
    var v: ?PlainDate = null;
    var got = try cal(&t, &v, .{});
    try testing.expectEqual(null, got[0].redraw_at);
    try got[0].end();
}

test "golden: today from the wall clock, dark, light and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    // Noon in Paris on 9 December 2026; 20 December chosen.
    try wallInParis(&t, ymd(2026, 12, 9), 11, 0);
    const names = .{ "date_picker_wall_today_dark", "date_picker_wall_today_light", "date_picker_wall_today_high_contrast_dark" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k == 1) Theme.light else Theme.dark;
        t.ui.high_contrast = k == 2;
        var v: ?PlainDate = ymd(2026, 12, 20);
        var f = try t.frame(272, 284, 1);
        _ = try calendar(&f, @src(), box, &v, .{});
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "#840: a date field's calendar button is a 24 px target at scale 1, its first frame passing the audit" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = null;
    var f = try t.frame(300, 80, 1);
    const h = common.controlHeight(&f);
    _ = try dateField(&f, @src(), .{ .x = 10, .y = 10, .w = 240, .h = h }, &v, .{ .label = "Due", .today = ymd(2026, 12, 9) });
    try f.end();
    var a = try @import("../core/audit.zig").audit(testing.allocator, .fromFrame(&f, null));
    defer a.deinit();
    try a.expectAccessible(.{});
}

test "#840 review: in a field narrower than its target the calendar button stays inside the field" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: ?PlainDate = null;
    var f = try t.frame(300, 80, 1);
    const narrow: Rect = .{ .x = 10, .y = 10, .w = 24, .h = 26 };
    _ = try dateField(&f, @src(), narrow, &v, .{ .label = "Due", .today = ymd(2026, 12, 9) });
    const b = for (f.semantics.nodes.items) |n| {
        if (n.role == .button) break n.bounds;
    } else return error.TestUnexpectedResult;
    try testing.expect(b.x >= narrow.x and b.x + b.w <= narrow.x + narrow.w);
    try f.end();
}
