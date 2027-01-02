// SPDX-License-Identifier: MIT

//! `zui.builder` (#848): screens composed as chains on one node model.
//! An app's `screen` function makes nodes (`ui.row()`, `ui.button("Save")`),
//! sets their props with one generic `set` checked at compile time
//! against the kind's props, sends messages on events (`.on(.click,
//! .save)`) to `App.update`, binds widgets to the app's fields by name,
//! and mounts children; `render` lays the tree out with `zui.layout`
//! (grid children placed automatically, `grid.zig`), builds each widget
//! at its rect, and then sends the frame's messages in event order.
//!
//! ```zig
//! const zb = zui.builder;
//! const Ui = zb.Ui(App);
//! fn screen(app: *const App, ui: *Ui) void {
//!     ui.root().set(.padding, .all(.xl)).set(.gap, .xl).mount(.{
//!         ui.label(ui.fmt("Clicked {d} times.", .{app.clicks})).set(.role, .title),
//!         ui.button("Click me").set(.kind, .primary).on(.click, .clicked),
//!     });
//! }
//! // in build: try zb.render(f, app, screen);
//! ```
//!
//! Sizes and spacing are logical pixels, multiplied by the frame's
//! scale. Text is borrowed until `render` returns: literals and the
//! app's data live long enough; text made for the frame goes through
//! `ui.fmt` (the frame's arena). A bound text field's list may grow (and
//! move) while the frame is built: show its text elsewhere through
//! `ui.fmt`, never as `app.draft.items`. Chains take no `try`: the first
//! error is kept and `render` returns it.
//!
//! Elm's architecture (https://guide.elm-lang.org/architecture/) for
//! messages; React's keys (https://react.dev/learn/rendering-lists) for
//! ids.
// ponytail: messages only, no callbacks; what the builder doesn't wrap
// (the navigation view, popups) goes through `custom`. Slots by name come with
// ZON screens (#850). A container doesn't scroll or clip: `cut` leaves
// out children past its end until a list kind comes, and a dialog
// taller than the window isn't cut. A text field has no visible label
// (its `label` is its name for screen readers; `beginField` through
// `custom`). The window's minimum size isn't set from the screen's.

const std = @import("std");
const builtin = @import("builtin");
const comp_contract = @import("component.zig");
const Ui_ = @import("../core/Ui.zig");
const Frame = Ui_.Frame;
const layout = @import("../core/layout.zig");
const vpath = @import("../render/path.zig");

/// `l.solve(r)`, its time added to the frame's `layout_ns` (#1142)
/// while `run`'s Io is there to read the clock.
fn timedSolve(f: *Frame, l: *layout.Layout, r: Rect) void {
    const io = f.io orelse return l.solve(r);
    const t0: std.Io.Timestamp = .now(io, .awake);
    l.solve(r);
    const t1: std.Io.Timestamp = .now(io, .awake);
    const spent: u64 = @intCast(@max(0, t0.durationTo(t1).toNanoseconds()));
    f.layout_ns +|= spent;
    if (f.profile) |p| p.add(.{ .name = "layout", .cat = .phase, .window = @backingInt(f.window_id), .ts_ns = t0.nanoseconds, .dur_ns = spent });
}
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const Icon = @import("../icons/icons.zig").Icon;
const Media = @import("../media/load.zig").Media;
const Asset = @import("../core/Assets.zig").Asset;
const Color = @import("../render/color.zig").Color;
const Scroll = @import("../core/scroll.zig").Scroll;
const PlainDate = @import("../time/calendar.zig").PlainDate;
const PlainTime = @import("../time/calendar.zig").PlainTime;

/// The most row indexes a form field's path takes.
const max_rows = 4;

/// A tuple of `n` row indexes, for `zui.Form.field`.
fn Rows(comptime n: usize) type {
    var types: [n]type = undefined;
    for (&types) |*t| t.* = usize;
    return @Tuple(&types);
}
const w = @import("../widgets/widgets.zig");
const placement = @import("grid.zig");
const file = @import("screen.zig");

/// A screen as a file (#850): `screen.zig`.
pub const Screen = file.Screen;
pub const show = file.show;
pub const load = file.load;
pub const write = file.write;
pub const Loaded = file.Loaded;
pub const Problem = file.Problem;
pub const LoadError = file.LoadError;
/// The token check screens and styles files pass before Zig's parser
/// runs (#1032): an app reading its own ZON from untrusted bytes runs it
/// too, then `std.zon`.
pub const shallow = file.shallow;
/// A screen file read again when it changes (#725): `live.zig`.
pub const Live = @import("live.zig").Live;
/// #1133: the component contract `Ui(App).component` checks (`Component`), and `hear`.
pub const component = @import("component.zig");
pub const Component = component.Component;

/// Spacing: a theme step (`Theme.Spacing`) or logical pixels.
pub const Space = union(enum) {
    xs,
    sm,
    md,
    lg,
    xl,
    xxl,
    pixels: f32,

    /// `v` logical pixels.
    pub fn px(v: f32) Space {
        return .{ .pixels = v };
    }

    /// In the frame's pixels.
    fn of(s: Space, f: *const Frame) f32 {
        const sp = f.theme.spacing;
        return @round(f.scale * switch (s) {
            .xs => sp.xs,
            .sm => sp.sm,
            .md => sp.md,
            .lg => sp.lg,
            .xl => sp.xl,
            .xxl => sp.xxl,
            .pixels => |v| v,
        });
    }
};

/// Space inside a container's edges.
pub const Padding = struct {
    left: Space = .{ .pixels = 0 },
    top: Space = .{ .pixels = 0 },
    right: Space = .{ .pixels = 0 },
    bottom: Space = .{ .pixels = 0 },

    /// The same on every side.
    pub fn all(s: Space) Padding {
        return .{ .left = s, .top = s, .right = s, .bottom = s };
    }

    /// `x` left and right, `y` top and bottom.
    pub fn xy(x: Space, y: Space) Padding {
        return .{ .left = x, .top = y, .right = x, .bottom = y };
    }
};

/// The kinds of node.
pub const Kind = enum {
    row,
    column,
    grid,
    label,
    button,
    icon_button,
    checkbox,
    @"switch",
    segmented,
    text_field,
    dialog,
    tabs,
    custom,
    component,
    navigation,
    navigation_split,
    // #862: simple controls.
    radio_group,
    toggle_button,
    toggle_group,
    slider,
    number_field,
    search_field,
    progress,
    progress_ring,
    spinner,
    icon,
    separator,
    rich_label,
    shortcut_label,
    time_label,
    image,
    // #882: media from assets.
    picture,
    image_view,
    pdf_view,
    preview,
    media_player,
    // #863: fields and pickers.
    field,
    form_field,
    form_label,
    form_errors,
    combobox,
    multi_select,
    dropdown,
    date_field,
    time_field,
    calendar,
    color_button,
    color_picker,
    text_area,
    // #864: containers that lay out their children in a room of their own.
    scroll,
    panel,
    split,
    expander,
    view_stack,
    info_bar,
    status_bar,
    preferences_group,
    action_row,
    switch_row,
    combo_row,
    entry_row,
    spin_row,
    button_row,
    // #865: collections.
    list,
    table,
    tab_bar,
    // #866: actions, menus and the app's standard dialogs.
    toolbar,
    menu_bar,
    menu_button,
    split_button,
    context_menu,
    palette,
    toasts,
    shortcuts_dialog,
    about_dialog,
    preferences_dialog,
    // #935: docks.
    dock,
    dock_layout,
};

/// What every node has: its size, its key among its siblings (in place
/// of its position, so it keeps its state when they're reordered), and
/// in a grid its cell (`column` or `row` set only to leave the flow).
pub const Common = struct {
    width: layout.Size = .fit,
    height: layout.Size = .fit,
    /// A row's own id (a database id, a hash of what it is), never its
    /// index: an index is what no key gives already.
    key: ?u64 = null,
    column: ?u32 = null,
    row: ?u32 = null,
    column_span: u32 = 1,
    row_span: u32 = 1,
    cell_main_align: layout.Align = .stretch,
    cell_cross_align: layout.Align = .stretch,
    /// Shown by the node's widget on hover or focus (`widgets.tooltip`).
    tooltip: []const u8 = "",
    /// #1153: space outside it, logical px (negative overlaps what's
    /// beside it).
    margin: layout.Padding = .{},
    /// #1153: over its parent, out of its flow (`layout.Overlay`; offsets
    /// logical px): an avatar over a cover, a badge over a tile.
    overlay: ?layout.Overlay = null,
    /// #1153: its height its width over this (16.0 / 9.0).
    aspect: ?f32 = null,
    /// #1154: a group: while it's hovered, or the keyboard's focus is in
    /// it, the styles of what's inside take their `group_hover` and
    /// `group_focus` variants (a tile's overlay shown).
    group: bool = false,
};

/// What every container has. `cut`: children not wholly inside it
/// aren't built (a list longer than its room).
pub const Container = struct {
    padding: Padding = .{},
    gap: Space = .{ .pixels = 0 },
    cut: bool = false,
    /// #1157: what's inside drawn and pointed at only within it (CSS's
    /// `overflow: hidden`): a panel's rounded box (its radius), a row's or
    /// column's rect. An avatar's square picture in a round ring.
    clip: bool = false,
};

/// #1136: a split navigation's own.
pub const SplitNav = struct {
    /// The sidebar's width, logical px.
    sidebar_width: f32 = 240,
    /// Narrower than this (logical px), sidebar and detail fold into one
    /// stack: libadwaita's AdwNavigationSplitView's 400 sp break.
    fold_width: f32 = 600,
};

/// Rows' own.
pub const Flex = struct {
    main_align: layout.Align = .start,
    cross_align: layout.Align = .start,
    /// #1153: children of one length, sharing it (tabs).
    equal: bool = false,
    /// #1153: narrower than this (logical px), stacked as a column.
    switch_below: ?f32 = null,
};

/// Columns' own (and what lays its children in one: scroll views,
/// panels, context menus): children stretch across by default (#1158),
/// so a child of a fixed-width column fills it unless it says otherwise,
/// as CSS's flex columns' `align-items: stretch`.
pub const ColumnFlex = struct {
    main_align: layout.Align = .start,
    cross_align: layout.Align = .stretch,
};

/// A row's: children on as many lines as they need.
pub const Wrap = struct { wrap: bool = false };

/// A grid's: its tracks (`layout.Track`: `.fit`, `.fr(n)`, `.fixed(px)`),
/// rows added as its children need them.
pub const Grid = struct {
    columns: []const layout.Track = &.{},
    rows: []const layout.Track = &.{},
    row_gap: ?Space = null,
};

/// A checkbox's or switch's value when it isn't bound to a field.
pub const Checked = struct { checked: bool = false };

/// A badge over a button's end (`widgets.badge`): a count, a word, a dot.
pub const Badged = struct {
    badge: ?w.Badge = null,
    /// What the badge counts, read with it ("3 presses").
    badge_label: []const u8 = "",
};

/// A radio group's own: what it chooses, its radios side by side.
pub const RadioGroup = struct {
    style: Ui_.Style = .{},
    label: []const u8 = "",
    disabled: bool = false,
    horizontal: bool = false,
};

/// A slider's range.
pub const Range = struct { min: f32 = 0, max: f32 = 100 };

/// A progress bar's fraction, 0 to 1; null: of unknown length.
pub const Fraction = struct { value: ?f32 = null };

/// A progress ring's fraction, 0 to 1.
pub const RingFraction = struct { value: f32 = 0 };

/// A rich label's spans (`widgets.RichLabelSpan`).
pub const Spans = struct { spans: []const w.RichSpan = &.{} };

/// A shortcut label's shortcuts.
pub const Shortcuts = struct { shortcuts: []const @import("../core/action.zig").Shortcut = &.{} };

/// When a time label's time is.
pub const At = struct { at: @import("../time/zone.zig").Instant = .{ .ns = 0 } };

/// A form field's own (`zui.Form`): the control made for its value's
/// type, and what that control takes.
pub const FormField = struct {
    /// Its label beside it, not above: in the `formLabel` built before
    /// it (a grid's first column).
    beside: bool = false,
    /// While its async check waits: the spinner's name, and a `status`
    /// node saying it with an ellipsis ("Checking the username…").
    checking: []const u8 = "",
    hint: []const u8 = "",
    /// Text: a password, many lines; a `bool`: a switch.
    control: FormControl = .auto,
    /// Text: a combobox of these; a `usize`: a dropdown of these.
    options: []const []const u8 = &.{},
    placeholder: []const u8 = "",
    max_len: usize = std.math.maxInt(usize),
};

/// The control a form field makes, where its value's type allows more
/// than one.
/// `segmented`: a `usize` or an enum as a segmented control (an
/// enum's labels its `options`, in its order), not a dropdown.
pub const FormControl = enum { auto, password, text_area, @"switch", segmented };

/// A dropdown's, a combobox's options.
pub const Options = struct { options: []const []const u8 = &.{} };

/// A split's: which way, and the first pane's share.
pub const SplitProps = struct { dir: layout.Dir = .row };

/// An expander's content height when the node isn't sized: its
/// content's fit height, measured each frame.
pub const ExpanderProps = struct {};

/// A view stack's: how its pages change, and the switcher over them.
pub const ViewStackProps = struct {
    transition: w.ViewStackTransition = .crossfade,
    /// The pages' titles over them, or none: the app's own switcher.
    switcher: ?w.SwitcherKind = .tabs,
};

/// A status bar's texts.
pub const StatusBarProps = struct {
    left: []const []const u8 = &.{},
    right: []const []const u8 = &.{},
};

/// A preferences group's description.
pub const GroupProps = struct { description: []const u8 = "" };

/// A spin row's range.
pub const SpinProps = struct { spin: w.SpinRange = .{} };

/// A tab bar's own: what a strip without pages may do, its closes
/// and moves sent as messages (`onIndex`, `onMove`).
pub const TabBarFlags = struct {
    pub const keep_all = true;
    closable: bool = false,
    reorder: bool = false,
};

/// A palette's own (its `Options` but `width`, a layout prop here).
pub const PaletteProps = struct {
    label: []const u8 = "Command palette",
    placeholder: []const u8 = "",
    /// Its width, logical pixels.
    palette_width: f32 = 560,
    rows: usize = 10,
};

/// A row moved: `from` its index now, `to` its index once moved.
pub const Move = w.ListMove;

/// An image's pixels.
pub const Picture = struct { pixels: w.Pixels = .{ .pixels = &.{}, .width = 0, .height = 0 } };

/// Where a picture's media comes from (#882): an asset by name
/// (`Frame.asset`, `zui.Assets`), else media the app holds: borrowed
/// until the frame is rendered, and by a PDF view's bound state for as
/// long as it's kept. Media loaded again into the same place has
/// another `Media.id` (`media.load` numbers each), which a PDF view
/// sees.
pub const AssetRef = struct {
    asset: []const u8 = "",
    media: ?*const Media = null,
    /// #1130: a file path or an `http`/`https` URL, local and remote the
    /// same way (`Frame.assetAt`); over `asset` when set.
    src: []const u8 = "",
};

/// A picture's own (#882): a PDF's page shown, and what's drawn when
/// its media failed (nothing when null).
pub const PictureProps = struct {
    page: usize = 0,
    fallback: ?Icon = null,
};

/// Options fields the builder sets itself, or whose results no message
/// carries yet (a tab strip's closes and moves).
// ponytail: a `tabs` node's tabs neither close nor move; `tabBar`
// (#865) carries both as messages (`onIndex`, `onMove`).
const dropped = [_][]const u8{ "key", "history", "on_key", "texts", "panel", "title", "closable", "reorder", "field", "strip_actions" };

/// A kind's props: `Common`, then its container's or widget's own
/// (its `Options` but `key`, `history`, `on_key`, `texts`, `panel` and
/// `title`, which the builder sets, and a tab strip's `closable` and
/// `reorder`).
pub fn Props(comptime k: Kind) type {
    return switch (k) {
        .row => Merge(&.{ Common, Container, Flex, Wrap }),
        .column => Merge(&.{ Common, Container, ColumnFlex }),
        .grid => Merge(&.{ Common, Container, Grid }),
        .label => Merge(&.{ Common, w.LabelOptions }),
        .button, .icon_button => Merge(&.{ Common, w.ButtonOptions, Badged }),
        .checkbox, .@"switch" => Merge(&.{ Common, w.CheckOptions, Checked }),
        .segmented => Merge(&.{ Common, w.SegmentedOptions }),
        .text_field => Merge(&.{ Common, w.TextInputOptions }),
        .dialog => Merge(&.{ Common, Container, w.DialogOptions }),
        .tabs => Merge(&.{ Common, w.TabsOptions }),
        .custom => Common,
        .component => Common,
        .navigation => Common,
        .navigation_split => Merge(&.{ Common, SplitNav }),
        .radio_group => Merge(&.{ Common, RadioGroup }),
        .toggle_button => Merge(&.{ Common, w.ToggleOptions, Checked, Badged }),
        .toggle_group => Merge(&.{ Common, w.SegmentedOptions }),
        .slider => Merge(&.{ Common, w.SliderOptions, Range }),
        .number_field => Merge(&.{ Common, w.NumberOptions }),
        .search_field => Merge(&.{ Common, w.SearchFieldOptions }),
        .progress => Merge(&.{ Common, w.ProgressOptions, Fraction }),
        .progress_ring => Merge(&.{ Common, w.ProgressOptions, RingFraction }),
        .spinner => Merge(&.{ Common, w.ProgressOptions }),
        .icon => Merge(&.{ Common, w.IconOptions }),
        .separator => Merge(&.{ Common, w.SeparatorOptions }),
        .rich_label => Merge(&.{ Common, w.RichLabelOptions, Spans }),
        .shortcut_label => Merge(&.{ Common, w.ShortcutLabelOptions, Shortcuts }),
        .time_label => Merge(&.{ Common, w.TimeLabelOptions, At }),
        .image => Merge(&.{ Common, w.ImageOptions, Picture }),
        .picture => Merge(&.{ Common, w.ImageOptions, AssetRef, PictureProps }),
        .image_view => Merge(&.{ Common, w.ImageViewOptions, AssetRef }),
        .pdf_view => Merge(&.{ Common, w.PdfViewOptions, AssetRef }),
        .preview => Merge(&.{ Common, w.PreviewOptions, AssetRef }),
        .media_player => Merge(&.{ Common, w.MediaPlayerOptions, AssetRef }),
        .field => Merge(&.{ Common, w.FieldOptions }),
        .form_field => Merge(&.{ Common, FormField }),
        .form_label, .form_errors => Common,
        .combobox, .multi_select => Merge(&.{ Common, w.ComboboxOptions }),
        .dropdown => Merge(&.{ Common, w.MenuOptions }),
        .date_field, .calendar => Merge(&.{ Common, w.DateOptions }),
        .time_field => Merge(&.{ Common, w.TimeOptions }),
        .color_button, .color_picker => Merge(&.{ Common, w.ColorPickerOptions }),
        .text_area => Merge(&.{ Common, w.TextAreaOptions }),
        .scroll => Merge(&.{ Common, Container, ColumnFlex }),
        .panel => Merge(&.{ Common, Container, ColumnFlex, w.PanelOptions }),
        .split => Merge(&.{ Common, w.SplitOptions, SplitProps }),
        .expander => Merge(&.{ Common, ExpanderProps }),
        .view_stack => Merge(&.{ Common, ViewStackProps }),
        .info_bar => Merge(&.{ Common, w.InfoBarOptions }),
        .status_bar => Merge(&.{ Common, StatusBarProps }),
        .preferences_group => Merge(&.{ Common, GroupProps }),
        .action_row, .switch_row, .combo_row, .entry_row, .button_row => Merge(&.{ Common, w.PreferenceRowOptions }),
        .spin_row => Merge(&.{ Common, w.PreferenceRowOptions, SpinProps }),
        .list => Merge(&.{ Common, w.ListOptions }),
        .table => Merge(&.{ Common, w.TableOptions }),
        .tab_bar => Merge(&.{ Common, w.TabsOptions, TabBarFlags }),
        .toolbar => Merge(&.{ Common, w.ToolbarOptions }),
        .menu_bar => Merge(&.{ Common, w.MenuOptions }),
        .context_menu => Merge(&.{ Common, Container, ColumnFlex, w.MenuOptions }),
        .menu_button, .split_button => Merge(&.{ Common, w.MenuButtonOptions }),
        .palette => Merge(&.{ Common, PaletteProps }),
        .toasts, .about_dialog => Common,
        .shortcuts_dialog => Merge(&.{ Common, w.ShortcutsDialogOptions }),
        .preferences_dialog => Common,
        .dock => Merge(&.{ Common, w.DockOptions }),
        .dock_layout => Merge(&.{ Common, w.DockLayoutOptions }),
    };
}

/// The fields of `parts` in one struct, defaults kept, `dropped` left out.
fn Merge(comptime parts: []const type) type {
    comptime {
        var names: []const [:0]const u8 = &.{};
        var types: []const type = &.{};
        var attrs: []const std.lang.Type.Struct.FieldAttributes = &.{};
        @setEvalBranchQuota(2_000_000);
        for (parts, 0..) |P, i| {
            const info = @typeInfo(P).@"struct";
            next: for (info.field_names, info.field_types, info.field_attrs) |n, T, a| {
                // Widgets' Options lose what the builder sets; `Common`'s `key` stays.
                if (i > 0 and !@hasDecl(P, "keep_all")) for (dropped) |d| if (std.mem.eql(u8, n, d)) continue :next;
                for (names) |seen| if (std.mem.eql(u8, n, seen)) @compileError("builder: two props named " ++ n);
                names = names ++ .{n};
                types = types ++ .{T};
                attrs = attrs ++ .{a};
            }
        }
        // A kind with a style takes one by name too (#957).
        for (names) |n| if (std.mem.eql(u8, n, "style")) {
            names = names ++ .{"style_name"};
            types = types ++ .{[]const u8};
            attrs = attrs ++ .{std.lang.Type.Struct.FieldAttributes{ .default_value_ptr = @ptrCast(&@as([]const u8, "")) }};
            break;
        };
        return @Struct(.auto, null, names, types[0..types.len], attrs[0..attrs.len]);
    }
}

/// A kind's events: what `on` takes.
pub fn Event(comptime k: Kind) type {
    return switch (k) {
        .button, .icon_button => enum { click },
        .checkbox, .@"switch", .segmented, .tabs, .radio_group, .toggle_button, .toggle_group, .slider, .number_field => enum { change },
        .text_field, .search_field, .text_area => enum { change, submit },
        .form_field => enum { change, submit },
        .combobox, .multi_select, .dropdown, .date_field, .time_field, .calendar, .color_button, .color_picker => enum { change },
        .split, .expander, .view_stack, .switch_row, .combo_row, .entry_row, .spin_row => enum { change },
        .info_bar => enum { close },
        .list, .tab_bar => enum { change },
        .table => enum { change, sort },
        .split_button => enum { click },
        .about_dialog => enum { website },
        .action_row, .button_row => enum { click },
        .rich_label => enum { link },
        .dialog => enum { close },
        else => enum {},
    };
}

/// #1138: what `onWith` holds an event's message to.
pub const On = struct {
    /// The pointer button that clicks: `secondary` (right) and `middle`
    /// are caught over the node by the builder (a button's own click is
    /// the primary's).
    button: enum { primary, secondary, middle } = .primary,
    /// The modifiers held with the event (its key's or its click's);
    /// null, any.
    mods: ?@import("../platform/key.zig").Mods = null,
    /// `exact`: those and no other (Shift, Ctrl, Alt, Super; locks
    /// aside); `at_least`: those, others too.
    match: enum { exact, at_least } = .exact,
    /// Modifiers never compared (`exact` with Shift ignored).
    ignore: @import("../platform/key.zig").Mods = .{},
    /// Sent the first time only, while the node stays built.
    once: bool = false,
    // ponytail: no `.self_only`: builder events don't bubble (each comes
    // from its own widget), so every `.on` is already its node's own.
};

/// A builder for screens of `App`: `const Ui = zui.builder.Ui(App);`.
/// `App.Msg` (any type, usually a tagged union) is what `on` sends, to
/// `App.update(*App, Msg) void` (or `!void`) after the frame's widgets;
/// `App.update(*App, *Frame, Msg)` also gets the frame.
pub fn Ui(comptime App: type) type {
    const has_msg = @hasDecl(App, "Msg");
    if (has_msg and !@hasDecl(App, "update")) @compileError("builder: App.Msg needs App.update(app: *App, msg: App.Msg)");
    return struct {
        const Self = @This();
        /// What `on` sends. An app with no messages yet (`enum {}`) sends
        /// none: a stand-in nothing uses, as the queue can't hold a type
        /// with no values (#1119).
        pub const Msg = if (sends) App.Msg else enum { @"declare App.Msg and App.update to send messages" };
        /// `App.Msg` there and with a value: messages are queued and sent.
        const sends = has_msg and switch (@typeInfo(App.Msg)) {
            .@"enum" => |e| e.field_names.len > 0,
            .@"union" => |u| u.field_names.len > 0,
            else => true,
        };
        const Field = std.meta.FieldEnum(App);

        f: *Frame,
        app: *App,
        /// Actions the frame's widgets may fire, heard after them (`actions`).
        heard: std.ArrayList(@import("../core/action.zig").Action) = .empty,
        /// The field being built: a date field puts its reading in it.
        in_field: ?*w.Field = null,
        /// The last `formLabel`'s rect: where the next form field with
        /// `beside` draws its label.
        beside_label: ?Rect = null,
        /// The first error a call hit.
        failed: ?anyerror = null,
        /// Where its dialogs' ids start: the screen's, or a mounted
        /// component's own path (two mounted copies, two dialogs).
        base: u64 = root_path,
        /// A dock's or dock layout's panel being placed (`buildOne`'s
        /// `fill`): left at its fit height, it grows to the panel's (#1017).
        filling: ?*const Any = null,
        top: ?*Any = null,
        /// A navigation node's page maker, while it's built.
        top_make: ?*const fn (*const App, *Self, usize) Node = null,
        /// A navigation split's node, while it's built.
        split_node: ?*Any = null,
        /// Set by `render`: messages sent, dialogs to build last.
        sent: std.ArrayList(Sent) = .empty,
        dialogs: std.ArrayList(*Any) = .empty,

        /// `ack`: a dock layout's detach, heard once `update` took it.
        /// `from_action`: an action `action.dispatchAt` heard, which
        /// notes it to the debug server itself (#943).
        const Sent = struct { at: usize, msg: Msg, ack: ?struct { heard: *?u16, value: u16 } = null, from_action: bool = false };

        const Any = struct {
            kind: Kind,
            props: *anyopaque,
            text: []const u8 = "",
            labels: []const []const u8 = &.{},
            icon: ?Icon = null,
            flag: ?*bool = null,
            index: ?*usize = null,
            list: ?*std.ArrayList(u8) = null,
            /// A slider's, a number field's, a toggle group's bindings.
            real: ?*f32 = null,
            number: ?*f64 = null,
            flags: ?[]bool = null,
            /// Other bindings, by kind: a date's, a time's, a colour's,
            /// a multi-select's picks and query, a text area's history.
            bound: ?*anyopaque = null,
            bound2: ?*anyopaque = null,
            /// A form field's control, made for its form and path.
            form: ?*const fn (ui: *Self, a: *Any, r: Rect) anyerror!void = null,
            form_content: ?*const fn (ui: *Self, a: *Any) anyerror!layout.Content = null,
            rows: [max_rows]usize = @splat(0),
            /// A list's or table's row count, columns and how to build them.
            count: usize = 0,
            columns: []const w.Column = &.{},
            row_fn: ?*const fn (*const App, *Self, usize) Node = null,
            cell_fn: ?*const fn (*const App, *Self, usize, usize) Node = null,
            /// A dock's strip actions: the node for a panel's index.
            strip_fn: ?*const fn (*const App, *Self, usize) Node = null,
            /// Messages carrying a row's index, or a move.
            at_msg: ?*const fn (usize) Msg = null,
            move_msg: ?*const fn (Move) Msg = null,
            /// A toolbar's, a menu's, a palette's, a dialog's own.
            items: ?*const anyopaque = null,
            /// An enum binding's: its choice written back from `index`.
            write_back: ?*const fn (a: *const Any) void = null,
            msgs: [2]?Msg = .{ null, null },
            /// #1138: `onWith`'s options for each message.
            on: [2]?On = .{ null, null },
            kids: std.ArrayList(*Any) = .empty,
            custom: ?Custom = null,
            /// A component's (#1133): its state and how it's built.
            comp: ?Comp = null,
            dead: bool = false,
            /// Set by `render`.
            node: layout.Node = .none,
            path: u64 = 0,
            /// A tab strip's own row.
            strip: layout.Node = .none,
            /// Its cell in a grid: grid children are built in cell order.
            cell: [2]u32 = .{ 0, 0 },
        };

        const Custom = struct {
            ctx: *const anyopaque,
            draw: *const fn (*const anyopaque, *Frame, Rect) anyerror!void,
        };

        const Comp = struct {
            ctx: *anyopaque,
            build: *const fn (*anyopaque, *Self, Rect, u64) anyerror!void,
        };

        /// A node of any kind: what components return and `mount` takes.
        /// `set` sets the props every node has.
        pub const Node = struct {
            ui: *Self,
            any: *Any,

            pub fn set(n: Node, comptime p: std.meta.FieldEnum(Common), v: @FieldType(Common, @tagName(p))) Node {
                switch (n.any.kind) {
                    inline else => |k| @field(Of(k).propsOf(n.any), @tagName(p)) = v,
                }
                return n;
            }
        };

        /// A node of kind `k`, as its maker returns it.
        pub fn Of(comptime k: Kind) type {
            return struct {
                const This = @This();
                ui: *Self,
                any: *Any,

                /// Where a node goes when out of memory: chains go on, writing here.
                var dead_props: Props(k) = .{};
                var dead_any: Any = .{ .kind = k, .props = &dead_props, .dead = true };

                fn propsOf(a: *Any) *Props(k) {
                    return @ptrCast(@alignCast(a.props));
                }

                fn make(ui: *Self) This {
                    const a = ui.f.arena.create(Any) catch return ui.dead(k);
                    const p = ui.f.arena.create(Props(k)) catch return ui.dead(k);
                    p.* = .{};
                    // #1152: the kind's default style, the node's own over it.
                    if (comptime @hasField(Props(k), "style")) if (ui.f.kindStyle(@tagName(k))) |ks| {
                        p.style = ks;
                    };
                    a.* = .{ .kind = k, .props = p };
                    return .{ .ui = ui, .any = a };
                }

                /// Sets prop `p` (one of `Props(k)`'s fields) to `v`.
                pub fn set(n: This, comptime p: std.meta.FieldEnum(Props(k)), v: @FieldType(Props(k), @tagName(p))) This {
                    @field(propsOf(n.any), @tagName(p)) = n.ui.kept(v);
                    // A style by name: the app's (`Frame.style`), else none.
                    if (comptime std.mem.eql(u8, @tagName(p), "style_name")) if (v.len > 0) {
                        const base: @import("../core/theme.zig").Style = n.ui.f.kindStyle(@tagName(k)) orelse .{};
                        propsOf(n.any).style = if (n.ui.f.style(v)) |st| base.over(st) else base;
                    };
                    return n;
                }

                /// Sends `msg` to `App.update` when `e` happens.
                pub fn on(n: This, comptime e: Event(k), msg: Msg) This {
                    if (!has_msg) @compileError("builder: declare App.Msg and App.update to send messages");
                    if (!n.any.dead) n.any.msgs[@backingInt(e)] = msg;
                    return n;
                }

                /// #1138: `on`, held to `m`: a button, modifiers (exact or
                /// at least, some ignored), the first time only. Checked
                /// at compile time: a button other than the primary for a
                /// click only, `ignore` and `match` with `mods`.
                pub fn onWith(n: This, comptime e: Event(k), msg: Msg, comptime m: On) This {
                    comptime {
                        if (m.button != .primary and !std.mem.eql(u8, @tagName(e), "click")) @compileError("builder: .button is a click's; a " ++ @tagName(k) ++ "'s ." ++ @tagName(e) ++ " has none");
                        if (m.mods == null and (m.match != .exact or @as(u8, @bitCast(m.ignore)) != 0)) @compileError("builder: .match and .ignore say how .mods is compared: give .mods");
                    }
                    const out = n.on(e, msg);
                    if (!n.any.dead) n.any.on[@backingInt(e)] = m;
                    return out;
                }

                /// Sends `App.Msg`'s `tag` with the row's index when a row
                /// is activated (a list's, a table's: Enter, a double
                /// click), a tab closed (a tab bar's) or a panel detached
                /// (a dock layout's: `DockLayout.detached`).
                pub fn onIndex(n: This, comptime tag: @EnumLiteral()) This {
                    if (comptime k != .list and k != .table and k != .tab_bar and k != .dock_layout) @compileError("builder: a " ++ @tagName(k) ++ " sends no index");
                    if (!has_msg) @compileError("builder: declare App.Msg and App.update to send messages");
                    if (!n.any.dead) n.any.at_msg = struct {
                        fn m(i: usize) Msg {
                            return @unionInit(Msg, @tagName(tag), i);
                        }
                    }.m;
                    return n;
                }

                /// A dock's strip actions (`DockOptions.strip_actions`):
                /// the node `make_actions` makes for the shown panel's index in
                /// `Dock.panels`, built at its strip's end before the menu,
                /// `Panel.actions_width` wide, its widgets' state kept by
                /// the panel's id wherever it's docked.
                pub fn stripActions(n: This, comptime make_actions: fn (*const App, *Self, usize) Node) This {
                    if (comptime k != .dock) @compileError("builder: a " ++ @tagName(k) ++ " has no strip actions");
                    if (!n.any.dead) n.any.strip_fn = make_actions;
                    return n;
                }

                /// Sends `App.Msg`'s `tag` with a `Move` when a row or a
                /// tab is dragged to a new place (`.reorder`); the app
                /// moves it.
                pub fn onMove(n: This, comptime tag: @EnumLiteral()) This {
                    if (comptime k != .list and k != .tab_bar) @compileError("builder: a " ++ @tagName(k) ++ " sends no move");
                    if (!has_msg) @compileError("builder: declare App.Msg and App.update to send messages");
                    if (!n.any.dead) n.any.move_msg = struct {
                        fn m(mv: Move) Msg {
                            return @unionInit(Msg, @tagName(tag), mv);
                        }
                    }.m;
                    return n;
                }

                /// Adds `children` (a tuple of nodes) under it, in order.
                pub fn mount(n: This, children: anytype) This {
                    if (comptime !isContainer(k)) @compileError("builder: a " ++ @tagName(k) ++ " has no children");
                    inline for (children) |c| {
                        const C = @TypeOf(c);
                        if (comptime @typeInfo(C) != .@"struct" or !@hasField(C, "any") or @FieldType(C, "any") != *Any) @compileError("builder: mount takes nodes; got " ++ @typeName(C));
                        if (!n.any.dead and !c.any.dead) n.any.kids.append(n.ui.f.arena, c.any) catch n.ui.fail(error.OutOfMemory);
                    }
                    return n;
                }

                /// As a node of any kind.
                pub fn node(n: This) Node {
                    return .{ .ui = n.ui, .any = n.any };
                }
            };
        }

        /// Containers whose children are laid out in a room the widget
        /// gives (a pane, a scrolled column, a page) when it's built.
        fn ownRoom(k: Kind) bool {
            return switch (k) {
                .scroll, .panel, .split, .expander, .view_stack, .preferences_group, .preferences_dialog, .dock => true,
                else => false,
            };
        }

        /// `kids` (all of `a`'s unless given) laid out in a column at
        /// `r` as `a` lays out its children: at `r`'s height, or at their
        /// fit height (`fit_h`), or as wide as they fit (`fit_w`).
        fn room(ui: *Self, a: *Any, kids: []const *Any, r: Rect, fit_w: bool, fit_h: bool) anyerror!struct { layout.Layout, layout.Node } {
            const f = ui.f;
            var l: layout.Layout = .init(f.arena);
            l.direction = f.direction;
            var st: layout.Style = .{
                .dir = .column,
                .cross_align = .stretch,
                .width = if (fit_w) .fit else .fixed(r.w),
                .height = if (fit_h) .fit else .fixed(r.h),
            };
            switch (a.kind) {
                inline else => |k| if (comptime @hasField(Props(k), "padding")) {
                    const p = Of(k).propsOf(a);
                    st.padding = .{ .left = p.padding.left.of(f), .top = p.padding.top.of(f), .right = p.padding.right.of(f), .bottom = p.padding.bottom.of(f) };
                    st.gap = p.gap.of(f);
                    if (comptime @hasField(Props(k), "main_align")) {
                        st.main_align = p.main_align;
                        st.cross_align = p.cross_align;
                    }
                },
            }
            const top = try l.node(.none, st);
            var count = std.EnumArray(Kind, usize).initFill(0);
            for (a.kids.items) |kid| {
                const n = count.get(kid.kind);
                count.set(kid.kind, n + 1);
                if (std.mem.indexOfScalar(*Any, kids, kid) == null) continue;
                try ui.place(&l, kid, top, childPath(a.path, keyOf(kid), kid.kind, n), .{});
            }
            timedSolve(f, &l, r);
            return .{ l, top };
        }

        /// `kids` built in a room at `r`; their height.
        fn buildRoom(ui: *Self, a: *Any, kids: []const *Any, r: Rect, fit_h: bool) anyerror!f32 {
            const l, const top = try ui.room(a, kids, r, false, fit_h);
            for (kids) |kid| try ui.build(&l, kid);
            return l.rect(top).h;
        }

        const Measure = struct { ui: *Self, a: *Any, extra: f32, side: f32 = 0, style: Ui_.Style = .{} };

        /// `a`'s children's size in a column, `extra` added above them:
        /// what an own-room container takes when not sized.
        fn measured(ui: *Self, a: *Any, extra: f32) anyerror!layout.Content {
            return ui.measuredIn(a, extra, 0, .{});
        }

        /// `measured`, the children `side` in from either edge too (a
        /// panel's padding), in `style`'s tokens (its line height...):
        /// layout asks their height after `place` popped it.
        fn measuredIn(ui: *Self, a: *Any, extra: f32, side: f32, style: Ui_.Style) anyerror!layout.Content {
            const m = try ui.f.arena.create(Measure);
            m.* = .{ .ui = ui, .a = a, .extra = extra, .side = side, .style = style };
            const shown = shownKids(a);
            const l, const top = try ui.room(a, shown, .{ .x = 0, .y = 0, .w = 1e6, .h = 1e6 }, true, true);
            return .{ .ctx = m, .max_width = l.rect(top).w + 2 * side, .min_width = 0, .height = struct {
                fn height(ctx: *const anyopaque, width: f32) f32 {
                    const mm: *const Measure = @ptrCast(@alignCast(ctx));
                    mm.ui.f.pushStyle(mm.style) catch |e| {
                        mm.ui.fail(e);
                        return mm.extra;
                    };
                    defer mm.ui.f.pop();
                    const ll, const t = mm.ui.room(mm.a, shownKids(mm.a), .{ .x = 0, .y = 0, .w = @max(0, width - 2 * mm.side), .h = 1e6 }, false, true) catch |e| {
                        mm.ui.fail(e);
                        return mm.extra;
                    };
                    return mm.extra + ll.rect(t).h;
                }
            }.height };
        }

        /// The children an own-room container shows: a view stack's
        /// page, a closed expander's none.
        fn shownKids(a: *Any) []const *Any {
            const kids = a.kids.items;
            return switch (a.kind) {
                .view_stack => if (kids.len == 0) kids else kids[@min(a.index.?.*, kids.len - 1)..][0..1],
                .expander => if (a.flag.?.*) kids else kids[0..0],
                else => kids,
            };
        }

        fn isContainer(k: Kind) bool {
            return switch (k) {
                .row, .column, .grid, .dialog, .tabs, .field, .scroll, .panel, .split, .expander, .view_stack, .preferences_group, .context_menu, .preferences_dialog, .dock => true,
                else => false,
            };
        }

        /// `v`, a slice other than text copied into the frame's arena: a
        /// literal like `&.{ .fixed(60), .fr(1) }` is on the screen
        /// function's stack, gone before `render` reads it.
        ///
        /// Deep: slices inside the elements (a menu's items, a submenu's,
        /// a shortcuts section's actions) are copied too, as a literal
        /// holding runtime values is a temporary of the screen function.
        // ponytail: pointers (`*const Action`) aren't followed: they name
        // the app's data; text (`[]const u8`) is the app's or a literal's.
        fn kept(ui: *Self, v: anytype) @TypeOf(v) {
            const V = @TypeOf(v);
            const info = @typeInfo(V);
            if (info != .pointer or info.pointer.size != .slice or info.pointer.child == u8) return v;
            const out = ui.f.arena.dupe(info.pointer.child, v) catch {
                ui.fail(error.OutOfMemory);
                return &.{};
            };
            for (out) |*e| ui.keptIn(e);
            return out;
        }

        /// `kept` for the slices inside `e`.
        fn keptIn(ui: *Self, e: anytype) void {
            const E = @typeInfo(@TypeOf(e)).pointer.child;
            switch (@typeInfo(E)) {
                .@"struct" => |st| inline for (st.field_names) |n| ui.keptField(&@field(e.*, n)),
                .@"union" => |u| if (u.tag_type != null) switch (e.*) {
                    inline else => |*payload| ui.keptField(payload),
                },
                else => {},
            }
        }

        fn keptField(ui: *Self, fp: anytype) void {
            const F = @typeInfo(@TypeOf(fp)).pointer.child;
            switch (@typeInfo(F)) {
                .pointer => |pt| if (pt.size == .slice and pt.child != u8) {
                    fp.* = ui.kept(fp.*);
                },
                .optional => |o| if (@typeInfo(o.child) == .pointer and @typeInfo(o.child).pointer.size == .slice and @typeInfo(o.child).pointer.child != u8) {
                    if (fp.*) |x| fp.* = ui.kept(x);
                },
                .@"struct", .@"union" => ui.keptIn(fp),
                else => {},
            }
        }

        fn fail(ui: *Self, err: anyerror) void {
            if (ui.failed == null) ui.failed = err;
        }

        fn dead(ui: *Self, comptime k: Kind) Of(k) {
            ui.fail(error.OutOfMemory);
            return .{ .ui = ui, .any = &Of(k).dead_any };
        }

        fn bound(comptime T: type, comptime what: []const u8, comptime b: Field) *T {
            if (@FieldType(App, @tagName(b)) != T) @compileError("builder: a " ++ what ++ " binds a " ++ @typeName(T) ++ " field; " ++ @tagName(b) ++ " is " ++ @typeName(@FieldType(App, @tagName(b))));
            return undefined;
        }

        fn ptr(ui: *Self, comptime T: type, comptime what: []const u8, comptime b: Field) *T {
            _ = bound(T, what, b);
            return &@field(ui.app, @tagName(b));
        }

        /// The screen's root: a column filling the window's client area.
        pub fn root(ui: *Self) Of(.column) {
            const n = Of(.column).make(ui);
            if (!n.any.dead) {
                Of(.column).propsOf(n.any).width = .grow;
                Of(.column).propsOf(n.any).height = .grow;
                ui.top = n.any;
            }
            return n;
        }

        /// Children side by side.
        pub fn row(ui: *Self) Of(.row) {
            return Of(.row).make(ui);
        }

        /// Children one above the other.
        pub fn column(ui: *Self) Of(.column) {
            return Of(.column).make(ui);
        }

        /// Children on a grid's cells, in order, row by row.
        pub fn grid(ui: *Self) Of(.grid) {
            return Of(.grid).make(ui);
        }

        /// A line of text (`widgets.label`).
        pub fn label(ui: *Self, text: []const u8) Of(.label) {
            const n = Of(.label).make(ui);
            n.any.text = text;
            return n;
        }

        /// A button (`widgets.button`); `.on(.click, msg)`.
        pub fn button(ui: *Self, text: []const u8) Of(.button) {
            const n = Of(.button).make(ui);
            n.any.text = text;
            return n;
        }

        /// A square button showing `what`, named `text` (`widgets.iconButton`).
        pub fn iconButton(ui: *Self, what: Icon, text: []const u8) Of(.icon_button) {
            const n = Of(.icon_button).make(ui);
            n.any.text = text;
            n.any.icon = what;
            return n;
        }

        /// A checkbox bound to the app's `bool` field `bind`, or showing
        /// `.checked` when null (rows in a loop: a value and a message).
        pub fn checkbox(ui: *Self, text: []const u8, comptime bind: ?Field) Of(.checkbox) {
            const n = Of(.checkbox).make(ui);
            n.any.text = text;
            if (bind) |b| n.any.flag = ui.ptr(bool, "checkbox", b);
            return n;
        }

        /// A switch, as `checkbox`.
        pub fn switch_(ui: *Self, text: []const u8, comptime bind: ?Field) Of(.@"switch") {
            const n = Of(.@"switch").make(ui);
            n.any.text = text;
            if (bind) |b| n.any.flag = ui.ptr(bool, "switch", b);
            return n;
        }

        /// One of `labels`, the chosen one's index in the app's `usize` field `bind`.
        pub fn segmented(ui: *Self, labels: []const []const u8, comptime bind: Field) Of(.segmented) {
            const n = Of(.segmented).make(ui);
            n.any.labels = ui.kept(labels);
            n.any.index = ui.ptr(usize, "segmented control", bind);
            return n;
        }

        /// A single-line text field editing the app's `std.ArrayList(u8)`
        /// field `bind`, grown with `App.gpa`. `label` names it for
        /// screen readers.
        pub fn textField(ui: *Self, label_: []const u8, comptime bind: Field) Of(.text_field) {
            if (!@hasField(App, "gpa")) @compileError("builder: a text field needs App.gpa, the allocator its text grows with");
            const n = Of(.text_field).make(ui);
            n.any.list = ui.ptr(std.ArrayList(u8), "text field", bind);
            Of(.text_field).propsOf(n.any).label = label_;
            return n;
        }

        /// A modal dialog titled `title`, shown while the app's `bool`
        /// field `open` is true; Escape sets it false (`.on(.close, msg)`).
        /// Mount it always: built closed, it gives the focus back.
        pub fn dialog(ui: *Self, title: []const u8, comptime open: Field) Of(.dialog) {
            const n = Of(.dialog).make(ui);
            n.any.text = title;
            n.any.flag = ui.ptr(bool, "dialog", open);
            // Its state by the field it's bound to, wherever it's mounted.
            n.any.path = std.hash.Wyhash.hash(ui.base, @tagName(open));
            return n;
        }

        /// A tab strip over its children, a page per label: only the
        /// chosen one (the app's `usize` field `bind`) is built.
        pub fn tabs(ui: *Self, labels: []const []const u8, comptime bind: Field) Of(.tabs) {
            const n = Of(.tabs).make(ui);
            n.any.labels = ui.kept(labels);
            n.any.index = ui.ptr(usize, "tab strip", bind);
            return n;
        }

        /// Radio buttons, one per label, the chosen one's index in the
        /// app's `usize` field `bind`: one Tab stop, the arrows choose.
        pub fn radioGroup(ui: *Self, labels: []const []const u8, comptime bind: Field) Of(.radio_group) {
            const n = Of(.radio_group).make(ui);
            n.any.labels = ui.kept(labels);
            const T = @FieldType(App, @tagName(bind));
            if (comptime @typeInfo(T) == .@"enum") {
                // An enum: chosen by its fields' order, written back
                // once the radios are built.
                const e = ui.ptr(T, "radio group", bind);
                const slot = ui.f.arena.create(usize) catch return ui.dead(.radio_group);
                slot.* = enumIndex(T, e.*);
                n.any.index = slot;
                n.any.bound = @ptrCast(e);
                n.any.write_back = struct {
                    fn back(a: *const Any) void {
                        const v: *T = @ptrCast(@alignCast(a.bound.?));
                        inline for (@typeInfo(T).@"enum".field_names, 0..) |name, k| {
                            if (k == a.index.?.*) v.* = @field(T, name);
                        }
                    }
                }.back;
            } else n.any.index = ui.ptr(usize, "radio group", bind);
            return n;
        }

        /// A button that stays in while the app's `bool` field `bind`
        /// is true, or shows `.checked` when null.
        pub fn toggleButton(ui: *Self, text: []const u8, comptime bind: ?Field) Of(.toggle_button) {
            const n = Of(.toggle_button).make(ui);
            n.any.text = text;
            if (bind) |b| n.any.flag = ui.ptr(bool, "toggle button", b);
            return n;
        }

        /// Toggle buttons, one per label, each on or off in the app's
        /// field `bind`: an array or slice of `bool` as long as `labels`.
        pub fn toggleGroup(ui: *Self, labels: []const []const u8, comptime bind: Field) Of(.toggle_group) {
            const T = @FieldType(App, @tagName(bind));
            const ok = switch (@typeInfo(T)) {
                .array => |a| a.child == bool,
                .pointer => |pt| pt.size == .slice and pt.child == bool and !pt.attrs.@"const",
                else => false,
            };
            if (!ok) @compileError("builder: a toggle group binds an array or slice of bool; " ++ @tagName(bind) ++ " is " ++ @typeName(T));
            const n = Of(.toggle_group).make(ui);
            n.any.labels = ui.kept(labels);
            n.any.flags = if (@typeInfo(T) == .array) &@field(ui.app, @tagName(bind)) else @field(ui.app, @tagName(bind));
            return n;
        }

        /// A slider named `text` setting the app's `f32` field `bind`
        /// between `.min` and `.max` (0 and 100).
        pub fn slider(ui: *Self, text: []const u8, comptime bind: Field) Of(.slider) {
            const n = Of(.slider).make(ui);
            n.any.text = text;
            n.any.real = ui.ptr(f32, "slider", bind);
            return n;
        }

        /// A number field named `label_` editing the app's `f64` field `bind`.
        pub fn numberField(ui: *Self, label_: []const u8, comptime bind: Field) Of(.number_field) {
            const n = Of(.number_field).make(ui);
            n.any.number = ui.ptr(f64, "number field", bind);
            Of(.number_field).propsOf(n.any).label = label_;
            return n;
        }

        /// A search field editing the app's `std.ArrayList(u8)` field
        /// `bind` (grown with `App.gpa`): `change` a moment after the last
        /// edit, `submit` on Enter.
        pub fn searchField(ui: *Self, label_: []const u8, comptime bind: Field) Of(.search_field) {
            if (!@hasField(App, "gpa")) @compileError("builder: a search field needs App.gpa, the allocator its text grows with");
            const n = Of(.search_field).make(ui);
            n.any.list = ui.ptr(std.ArrayList(u8), "search field", bind);
            Of(.search_field).propsOf(n.any).label = label_;
            return n;
        }

        /// A progress bar filled to `value` (0 to 1); null: of unknown
        /// length. `.label` says what is in progress.
        pub fn progress(ui: *Self, value: ?f32) Of(.progress) {
            const n = Of(.progress).make(ui);
            Of(.progress).propsOf(n.any).value = value;
            return n;
        }

        /// A ring filled clockwise to `value` (0 to 1).
        pub fn progressRing(ui: *Self, value: f32) Of(.progress_ring) {
            const n = Of(.progress_ring).make(ui);
            Of(.progress_ring).propsOf(n.any).value = value;
            return n;
        }

        /// A spinner: work of unknown length.
        pub fn spinner(ui: *Self) Of(.spinner) {
            return Of(.spinner).make(ui);
        }

        /// An icon (`zui.icons.lucide.folder`, or the app's), 16 logical
        /// pixels unless `.size`; presentational unless `.label`.
        pub fn icon(ui: *Self, what: Icon) Of(.icon) {
            const n = Of(.icon).make(ui);
            n.any.icon = what;
            return n;
        }

        /// A line between things: across its parent unless sized
        /// (`.axis = .vertical` for one between a row's children).
        pub fn separator(ui: *Self) Of(.separator) {
            return Of(.separator).make(ui);
        }

        /// Wrapped text with `.spans` (bold, italic, colour, links). A
        /// link opens with the desktop's default app (`Frame.openUri`),
        /// or sends `.on(.link, msg)` instead.
        pub fn richLabel(ui: *Self, text: []const u8) Of(.rich_label) {
            const n = Of(.rich_label).make(ui);
            n.any.text = text;
            return n;
        }

        /// Shortcuts as key caps (`widgets.shortcutLabel`).
        pub fn shortcutLabel(ui: *Self, shortcuts: []const @import("../core/action.zig").Shortcut) Of(.shortcut_label) {
            const n = Of(.shortcut_label).make(ui);
            Of(.shortcut_label).propsOf(n.any).shortcuts = ui.kept(shortcuts);
            return n;
        }

        /// When `at` was, in words ("5 min. ago"), redrawn as it changes.
        pub fn timeLabel(ui: *Self, at: @import("../time/zone.zig").Instant) Of(.time_label) {
            const n = Of(.time_label).make(ui);
            Of(.time_label).propsOf(n.any).at = at;
            return n;
        }

        /// An image of `pixels` (borrowed until `render` returns), its
        /// pixel size unless sized.
        pub fn image(ui: *Self, pixels: w.Pixels) Of(.image) {
            const n = Of(.image).make(ui);
            Of(.image).propsOf(n.any).pixels = pixels;
            return n;
        }

        /// Media fitted in its rect (#882, `.fit` contain, cover, fill):
        /// an image drawn, an animation played, an SVG drawn sharp at
        /// any size, a PDF's page (`.page`), its fit size the media's.
        /// `what` names an asset (`Frame.asset`), is a `*const Media`, or
        /// `.{ .src = ... }`: a file path or a URL (#1130, `Frame.assetAt`).
        /// While loading nothing is drawn and its node is busy; failed,
        /// its `.fallback` icon is drawn and its node describes the
        /// error. Without a `.label` a ready picture is decoration.
        pub fn picture(ui: *Self, what: anytype) Of(.picture) {
            const n = Of(.picture).make(ui);
            setSource(Of(.picture).propsOf(n.any), what);
            return n;
        }

        /// An image to zoom and pan (`widgets.imageView`) from an asset
        /// or a `*const Media`; growing unless sized. An SVG or a PDF is
        /// shown as `picture` shows it.
        pub fn imageView(ui: *Self, what: anytype) Of(.image_view) {
            const n = Of(.image_view).make(ui);
            setSource(Of(.image_view).propsOf(n.any), what);
            return n;
        }

        /// A PDF's pages to scroll and zoom (`widgets.pdfView`) from an
        /// asset or a `*const Media`, its state the app's
        /// `?zui.widgets.PdfView` field `bind`: made (with `App.gpa`)
        /// for the document, and made again when the document changes
        /// (its asset reloaded); the app frees it. Growing unless sized.
        pub fn pdfView(ui: *Self, what: anytype, comptime bind: Field) Of(.pdf_view) {
            const n = Of(.pdf_view).make(ui);
            if (!@hasField(App, "gpa")) @compileError("builder: a PDF view needs App.gpa, the allocator its pages are read with");
            setSource(Of(.pdf_view).propsOf(n.any), what);
            n.any.bound = ui.ptr(?w.PdfView, "PDF view", bind);
            return n;
        }

        /// The viewer for whatever an asset (or a `*const Media`) turned
        /// out to be (`widgets.preview`): an image, an animation or an SVG
        /// to zoom, a PDF's pages, or a quiet "Can't Preview This File";
        /// its state the app's `?zui.widgets.Preview` field `bind`, made
        /// with `App.gpa`; the app frees it. Growing unless sized.
        pub fn preview(ui: *Self, what: anytype, comptime bind: Field) Of(.preview) {
            const n = Of(.preview).make(ui);
            if (!@hasField(App, "gpa")) @compileError("builder: a preview needs App.gpa, the allocator its PDF pages are read with");
            setSource(Of(.preview).propsOf(n.any), what);
            n.any.bound = ui.ptr(?w.Preview, "preview", bind);
            return n;
        }

        fn setSource(p: anytype, what: anytype) void {
            switch (@typeInfo(@TypeOf(what))) {
                .pointer => |pi| if (pi.child == Media) {
                    p.media = what;
                } else {
                    p.asset = what;
                },
                // #1130: `.{ .src = "https://..." }` or a path.
                .@"struct" => p.src = what.src,
                else => p.asset = what,
            }
        }

        /// #1131, #1132: plays whatever an asset turned out to be
        /// (`widgets.mediaPlayer`), from a path or a URL alike
        /// (`.{ .src = ... }`): a video, a sound; loading and failures
        /// shown. Its state the app's `?zui.widgets.MediaPlayer` field
        /// `bind`, made with `App.gpa` and, when App has one, its
        /// `audio: ?*zui.Audio` output; the app frees it. Growing unless
        /// sized.
        pub fn mediaPlayer(ui: *Self, what: anytype, comptime bind: Field) Of(.media_player) {
            const n = Of(.media_player).make(ui);
            if (!@hasField(App, "gpa")) @compileError("builder: a media player needs App.gpa, the allocator its views are made with");
            setSource(Of(.media_player).propsOf(n.any), what);
            n.any.bound = ui.ptr(?w.MediaPlayer, "mediaPlayer", bind);
            return n;
        }

        /// A label, a hint or an error under it (`.hint`, `.@"error"`,
        /// `.required`) around one control, mounted in it: the field's
        /// label names the control, its message describes it.
        pub fn field(ui: *Self, label_: []const u8) Of(.field) {
            const n = Of(.field).make(ui);
            n.any.text = label_;
            return n;
        }

        /// A field of the app's `zui.Form` field `form` at `path` (row
        /// indexes `rows`, a tuple, for `[]` steps), labelled `label_`:
        /// the form's rules, its errors when they show, its value
        /// edited by a control made for the value's type: text (a text
        /// field; `.control` a password or many lines; `.options` a
        /// combobox), `bool` (a checkbox; a switch), `f64` (a number
        /// field), `usize` with `.options` (a dropdown), `?PlainDate`,
        /// `PlainTime`, `Color`.
        pub fn formField(ui: *Self, comptime form: Field, comptime path: []const u8, rows: anytype, label_: []const u8) Of(.form_field) {
            const F = @FieldType(App, @tagName(form));
            if (comptime @typeInfo(F) != .@"struct" or !@hasDecl(F, "Bound") or !@hasField(F, "values")) @compileError("builder: a form field binds a zui.Form field; " ++ @tagName(form) ++ " is " ++ @typeName(F));
            const n = Of(.form_field).make(ui);
            n.any.text = label_;
            const R = @TypeOf(rows);
            const count = @typeInfo(R).@"struct".field_names.len;
            if (count > max_rows) @compileError("builder: a form field's path takes at most 4 row indexes");
            inline for (0..count) |k| n.any.rows[k] = @intCast(rows[k]);
            const Glue = FormGlue(F, form, path, count);
            n.any.form = Glue.build;
            n.any.form_content = Glue.content;
            return n;
        }

        /// A form field's label in a cell of its own (a grid's first
        /// column, as wide as the longest): the next form field with
        /// `.beside` draws it there.
        pub fn formLabel(ui: *Self, comptime form: Field, comptime path: []const u8, text: []const u8) Of(.form_label) {
            const n = Of(.form_label).make(ui);
            n.any.text = text;
            const G = struct {
                fn content(u: *Self, a: *Any) anyerror!layout.Content {
                    const fm = &@field(u.app, @tagName(form));
                    return w.fieldLabelContent(u.f, a.text, .{ .label_rect = zero_rect, .required = fm.requires(path) });
                }
                fn build(u: *Self, _: *Any, r: Rect) anyerror!void {
                    u.beside_label = r;
                }
            };
            n.any.form = G.build;
            n.any.form_content = G.content;
            return n;
        }

        /// `form`'s error summary (`widgets.formErrors`): every problem,
        /// each a link to its field.
        pub fn formErrors(ui: *Self, comptime form: Field) Of(.form_errors) {
            const n = Of(.form_errors).make(ui);
            const G = struct {
                fn content(u: *Self, _: *Any) anyerror!layout.Content {
                    return w.formErrorsContent(u.f, &@field(u.app, @tagName(form)));
                }
                fn build(u: *Self, _: *Any, r: Rect) anyerror!void {
                    try w.formErrors(u.f, @src(), r, &@field(u.app, @tagName(form)), .{});
                }
            };
            n.any.form = G.build;
            n.any.form_content = G.content;
            return n;
        }

        fn enumIndex(comptime E: type, v: E) usize {
            inline for (@typeInfo(E).@"enum".field_names, 0..) |n, k| if (v == @field(E, n)) return k;
            return 0;
        }

        fn FormGlue(comptime F: type, comptime form: Field, comptime path: []const u8, comptime count: usize) type {
            return struct {
                fn indexes(a: *const Any) Rows(count) {
                    var t: Rows(count) = undefined;
                    inline for (0..count) |k| t[k] = a.rows[k];
                    return t;
                }
                fn V() type {
                    // `field`'s indexes are `anytype`: its type from a call never run.
                    const fm: *F = undefined;
                    const fr: *Frame = undefined;
                    const B = @typeInfo(@TypeOf(fm.field(fr, path, @as(Rows(count), undefined), undefined, "", .{}))).error_union.payload;
                    return @typeInfo(@FieldType(B, "value")).pointer.child;
                }
                fn content(ui: *Self, a: *Any) anyerror!layout.Content {
                    const f = ui.f;
                    const p = Of(.form_field).propsOf(a);
                    const s = f.scale;
                    const ch = w.controlHeight(f);
                    const T = V();
                    // Beside its label, in a grid's `fr` column: as wide as
                    // the column gives, no minimum of its own.
                    const fit_w: f32 = if (p.beside) 0 else @round(200 * s);
                    // A check with nothing to say under it: no message line.
                    if (comptime plain(T)) if (p.hint.len == 0 and !@field(ui.app, @tagName(form)).requires(path))
                        return w.checkContent(f, a.text, if (p.control == .@"switch") .@"switch" else .checkbox);
                    const control: layout.Content = if (T == std.ArrayList(u8))
                        (if (p.control == .text_area) try w.fixedContent(f, fit_w, 4 * ch) else try w.fixedContent(f, fit_w, ch))
                    else if (T == bool)
                        try w.checkContent(f, a.text, if (p.control == .@"switch") .@"switch" else .checkbox)
                    else if (T == ?PlainDate)
                        try w.dateFieldContent(f, .{})
                    else if (T == PlainTime)
                        try w.timeFieldContent(f, .{})
                    else if ((T == usize or @typeInfo(T) == .@"enum") and p.control == .segmented)
                        try w.segmentedContent(f, p.options)
                    else if (T == usize)
                        try w.fixedContent(f, @round(200 * s), ch)
                    else
                        try w.fixedContent(f, @round(120 * s), ch);
                    // A check carries its label itself: the field shows none.
                    return F.fieldContent(f, if (T == bool) "" else a.text, control, .{ .hint = p.hint, .label_rect = if (p.beside) zero_rect else null });
                }
                /// A `bool` at a plain path (no rows, no nesting): with
                /// nothing to say under it, a checkbox alone, no field.
                fn plain(comptime T: type) bool {
                    return T == bool and std.mem.indexOfAny(u8, path, ".[") == null;
                }
                fn build(ui: *Self, a: *Any, r: Rect) anyerror!void {
                    const f = ui.f;
                    const p = Of(.form_field).propsOf(a);
                    const fm = &@field(ui.app, @tagName(form));
                    const T = V();
                    if (comptime plain(T)) if (p.hint.len == 0 and !fm.requires(path)) {
                        const from = f.semantics.nodes.items.len;
                        const v = &@field(fm.values, path);
                        const changed = if (p.control == .@"switch")
                            try w.toggle(f, @src(), r, a.text, v, .{ .key = a.path })
                        else
                            try w.checkbox(f, @src(), r, a.text, v, .{ .key = a.path });
                        if (changed) try ui.sendOn(a, 0, eventAt(f, from, .activate));
                        return;
                    };
                    const src = @src();
                    const beside: ?Rect = if (p.beside) ui.beside_label orelse zero_rect else null;
                    if (p.beside) ui.beside_label = null;
                    const fld = try fm.field(f, path, indexes(a), r, if (T == bool) "" else a.text, .{ .key = p.key, .hint = p.hint, .label_rect = beside });
                    const from = f.semantics.nodes.items.len;
                    const c = fld.control;
                    const key = a.path;
                    var changed = false;
                    var submitted = false;
                    var act: Act = .any;
                    if (T == std.ArrayList(u8)) {
                        if (p.options.len > 0) {
                            changed = (try w.combobox(f, src, c, fm.gpa, fld.value, p.options, .{ .key = key, .label = a.text, .placeholder = p.placeholder })).changed;
                        } else if (p.control == .text_area) {
                            changed = (try w.textArea(f, src, c, fm.gpa, fld.value, .{ .key = key, .label = a.text, .placeholder = p.placeholder, .max_len = p.max_len })).changed;
                            act = .edit;
                        } else {
                            const res = try w.textInput(f, src, c, fm.gpa, fld.value, .{ .key = key, .placeholder = p.placeholder, .max_len = p.max_len, .password = p.control == .password, .trailing = if (fld.pending) c.h else 0 });
                            changed = res.changed;
                            act = .edit;
                            if (res.submitted) submitted = true;
                        }
                    } else if (T == bool) {
                        changed = if (p.control == .@"switch")
                            try w.toggle(f, src, c, a.text, fld.value, .{ .key = key })
                        else
                            try w.checkbox(f, src, c, a.text, fld.value, .{ .key = key });
                        act = .activate;
                    } else if (T == f64) {
                        changed = try w.numberField(f, src, c, fld.value, .{ .key = key, .label = a.text });
                    } else if (T == usize or @typeInfo(T) == .@"enum") {
                        if (p.options.len == 0) return error.DropdownWithoutOptions;
                        // An enum by its fields' order, not their values.
                        var i: usize = if (T == usize) fld.value.* else enumIndex(T, fld.value.*);
                        changed = if (p.control == .segmented)
                            try w.segmented(f, src, c, p.options, &i, .{ .key = key, .label = a.text })
                        else
                            try w.dropdown(f, src, c, p.options, &i, .{ .key = key, .label = a.text });
                        act = .choose;
                        if (T == usize) {
                            fld.value.* = i;
                        } else inline for (@typeInfo(T).@"enum".field_names, 0..) |n, k| {
                            if (k == i) fld.value.* = @field(T, n);
                        }
                    } else if (T == ?PlainDate) {
                        var inner = fld.field;
                        changed = (try w.dateField(f, src, c, fld.value, .{ .key = key, .label = a.text, .field = &inner })).changed;
                        var b = fld;
                        b.field = inner;
                        try fm.endField(f, b);
                        if (changed) try ui.sendOn(a, 0, eventAt(f, from, act));
                        return;
                    } else if (T == PlainTime) {
                        changed = try w.timeField(f, src, c, fld.value, .{ .key = key, .label = a.text });
                    } else if (T == Color) {
                        changed = (try w.colorButton(f, src, c, fld.value, .{ .key = key, .label = a.text })).changed;
                    } else @compileError("builder: a form field makes no control for a " ++ @typeName(T) ++ "; build it in a custom node");
                    try fm.endField(f, fld);
                    if (fld.pending) {
                        const in = @round(c.h / 4);
                        const at: Rect = .{ .x = c.x + c.w - c.h + in, .y = c.y + in, .w = c.h - 2 * in, .h = c.h - 2 * in };
                        try w.spinner(f, at, .{ .label = if (p.checking.len > 0) p.checking else "Checking" });
                        // Said as it appears (a busy button alone isn't).
                        try f.describe(.{ .role = .status, .label = try std.fmt.allocPrint(f.arena, "{s}…", .{if (p.checking.len > 0) p.checking else "Checking"}), .bounds = at });
                    }
                    if (changed) try ui.sendOn(a, 0, eventAt(f, from, act));
                    if (submitted) try ui.sendOn(a, 1, eventAt(f, from, .submit));
                }
            };
        }

        /// Children in a column that scrolls (the wheel, a bar) when
        /// taller than the node: size the node (`.height`).
        pub fn scroll(ui: *Self) Of(.scroll) {
            return Of(.scroll).make(ui);
        }

        /// Children in a column on a raised surface, `title` above them
        /// (empty for none).
        pub fn panel(ui: *Self, title: []const u8) Of(.panel) {
            const n = Of(.panel).make(ui);
            n.any.text = title;
            return n;
        }

        /// Two children side by side (`.dir = .column`: one above the
        /// other) and a divider between them, the first's share of the
        /// room in the app's `f32` field `bind` (0 to 1).
        pub fn split(ui: *Self, comptime bind: Field) Of(.split) {
            const n = Of(.split).make(ui);
            n.any.real = ui.ptr(f32, "split", bind);
            return n;
        }

        /// A header button titled `title` over its child, shown while
        /// the app's `bool` field `open` is true.
        pub fn expander(ui: *Self, title: []const u8, comptime open: Field) Of(.expander) {
            const n = Of(.expander).make(ui);
            n.any.text = title;
            n.any.flag = ui.ptr(bool, "expander", open);
            return n;
        }

        /// Pages taking turns in one place, a child per title: the
        /// shown one's index in the app's `usize` field `bind`, its
        /// titles as tabs over it (`.switcher`).
        pub fn viewStack(ui: *Self, titles: []const []const u8, comptime bind: Field) Of(.view_stack) {
            const n = Of(.view_stack).make(ui);
            n.any.labels = ui.kept(titles);
            n.any.index = ui.ptr(usize, "view stack", bind);
            return n;
        }

        /// A message over content (`.severity`, `.actions`, fired as
        /// actions), shown while the app's `bool` field `revealed` is
        /// true; its close button sets it false (`.on(.close, msg)`).
        pub fn infoBar(ui: *Self, message: []const u8, comptime revealed: Field) Of(.info_bar) {
            const n = Of(.info_bar).make(ui);
            n.any.text = message;
            n.any.flag = ui.ptr(bool, "info bar", revealed);
            return n;
        }

        /// A window's status line: `.left` and `.right` texts.
        pub fn statusBar(ui: *Self) Of(.status_bar) {
            const n = Of(.status_bar).make(ui);
            Of(.status_bar).propsOf(n.any).height = .{ .kind = .fixed, .value = 24 };
            Of(.status_bar).propsOf(n.any).width = .grow;
            return n;
        }

        /// A titled box of preference rows (its children: `actionRow`,
        /// `switchRow`, `comboRow`, `entryRow`, `spinRow`, `buttonRow`).
        pub fn preferencesGroup(ui: *Self, title: []const u8) Of(.preferences_group) {
            const n = Of(.preferences_group).make(ui);
            n.any.text = title;
            return n;
        }

        /// A row that's a button (`.subtitle`, `.value`, `.icon`); `.on(.click, msg)`.
        pub fn actionRow(ui: *Self, title: []const u8) Of(.action_row) {
            const n = Of(.action_row).make(ui);
            n.any.text = title;
            return n;
        }

        /// A row that's a switch, the app's `bool` field `bind`.
        pub fn switchRow(ui: *Self, title: []const u8, comptime bind: Field) Of(.switch_row) {
            const n = Of(.switch_row).make(ui);
            n.any.text = title;
            n.any.flag = ui.ptr(bool, "switch row", bind);
            return n;
        }

        /// A row choosing one of `options`, the app's `usize` field `bind`.
        pub fn comboRow(ui: *Self, title: []const u8, options: []const []const u8, comptime bind: Field) Of(.combo_row) {
            const n = Of(.combo_row).make(ui);
            n.any.text = title;
            n.any.labels = ui.kept(options);
            n.any.index = ui.ptr(usize, "combo row", bind);
            return n;
        }

        /// A row with a text field, the app's `std.ArrayList(u8)` field `bind`.
        pub fn entryRow(ui: *Self, title: []const u8, comptime bind: Field) Of(.entry_row) {
            if (!@hasField(App, "gpa")) @compileError("builder: an entry row needs App.gpa, the allocator its text grows with");
            const n = Of(.entry_row).make(ui);
            n.any.text = title;
            n.any.list = ui.ptr(std.ArrayList(u8), "entry row", bind);
            return n;
        }

        /// A row with a number field, the app's `f64` field `bind` (`.spin`: its range).
        pub fn spinRow(ui: *Self, title: []const u8, comptime bind: Field) Of(.spin_row) {
            const n = Of(.spin_row).make(ui);
            n.any.text = title;
            n.any.number = ui.ptr(f64, "spin row", bind);
            return n;
        }

        /// A row that's a centred button; `.on(.click, msg)`.
        pub fn buttonRow(ui: *Self, title: []const u8) Of(.button_row) {
            const n = Of(.button_row).make(ui);
            n.any.text = title;
            return n;
        }

        /// `list` (borrowed until `render` returns: the app's) heard
        /// this frame: their shortcuts, and every widget firing them
        /// (toolbars, menus, the palette, buttons with an `action`),
        /// each sent to `update` as `App.Msg{ .action = name }` after
        /// the widgets' messages. Call it once per list, anywhere.
        pub fn actions(ui: *Self, list_: []const @import("../core/action.zig").Action) void {
            if (comptime !has_msg or @typeInfo(Msg) != .@"union" or !@hasField(Msg, "action") or @FieldType(Msg, "action") != []const u8)
                @compileError("builder: actions are sent as App.Msg{ .action = name }: give App.Msg an `action: []const u8`");
            ui.heard.appendSlice(ui.f.arena, list_) catch ui.fail(error.OutOfMemory);
        }

        fn itemsOf(ui: *Self, comptime T: type, v: []const T) *const anyopaque {
            const copy = ui.f.arena.create([]const T) catch {
                ui.fail(error.OutOfMemory);
                return @ptrCast(&@as([]const T, &.{}));
            };
            copy.* = ui.kept(v);
            return @ptrCast(copy);
        }

        fn itemsAt(comptime T: type, a: *const Any) []const T {
            return @as(*const []const T, @ptrCast(@alignCast(a.items.?))).*;
        }

        /// A row of `items` (actions as buttons, separators, spacers),
        /// those that don't fit in an overflow menu; each fires its action.
        pub fn toolbar(ui: *Self, items: []const w.ToolbarItem) Of(.toolbar) {
            const n = Of(.toolbar).make(ui);
            if (!n.any.dead) n.any.items = ui.itemsOf(w.ToolbarItem, items);
            return n;
        }

        /// A window's menus; an item with an `action` fires it.
        pub fn menuBar(ui: *Self, menus: []const w.Menu) Of(.menu_bar) {
            const n = Of(.menu_bar).make(ui);
            if (!n.any.dead) n.any.items = ui.itemsOf(w.Menu, menus);
            return n;
        }

        /// A button opening a menu of `items` under it.
        pub fn menuButton(ui: *Self, text: []const u8, items: []const w.MenuItem) Of(.menu_button) {
            const n = Of(.menu_button).make(ui);
            n.any.text = text;
            if (!n.any.dead) n.any.items = ui.itemsOf(w.MenuItem, items);
            return n;
        }

        /// A button (`.on(.click, msg)`) and an arrow opening a menu of `items`.
        pub fn splitButton(ui: *Self, text: []const u8, items: []const w.MenuItem) Of(.split_button) {
            const n = Of(.split_button).make(ui);
            n.any.text = text;
            if (!n.any.dead) n.any.items = ui.itemsOf(w.MenuItem, items);
            return n;
        }

        /// Its children in a column, a right click (or the Menu key)
        /// on them opening a menu of `items`.
        pub fn contextMenu(ui: *Self, items: []const w.MenuItem) Of(.context_menu) {
            const n = Of(.context_menu).make(ui);
            if (!n.any.dead) n.any.items = ui.itemsOf(w.MenuItem, items);
            return n;
        }

        /// The command palette over `items`, shown while the app's
        /// `bool` field `open` is true, its query the app's
        /// `std.ArrayList(u8)` field `query`; a chosen item fires its action.
        pub fn palette(ui: *Self, items: []const w.PaletteItem, comptime open: Field, comptime query: Field) Of(.palette) {
            if (!@hasField(App, "gpa")) @compileError("builder: a palette needs App.gpa, the allocator its query grows with");
            const n = Of(.palette).make(ui);
            if (!n.any.dead) n.any.items = ui.itemsOf(w.PaletteItem, items);
            n.any.flag = ui.ptr(bool, "palette", open);
            n.any.list = ui.ptr(std.ArrayList(u8), "palette's query", query);
            return n;
        }

        /// The app's `zui.widgets.Toasts` field `bind` over the window's corner.
        pub fn toasts(ui: *Self, comptime bind: Field) Of(.toasts) {
            const n = Of(.toasts).make(ui);
            n.any.bound = ui.ptr(w.Toasts, "toasts", bind);
            return n;
        }

        /// The keyboard shortcuts of `sections`' actions in a dialog,
        /// shown while the app's `bool` field `open` is true, searched
        /// with its `std.ArrayList(u8)` field `query`.
        pub fn shortcutsDialog(ui: *Self, sections: []const w.ShortcutsSection, comptime open: Field, comptime query: Field) Of(.shortcuts_dialog) {
            if (!@hasField(App, "gpa")) @compileError("builder: a shortcuts dialog needs App.gpa, the allocator its query grows with");
            const n = Of(.shortcuts_dialog).make(ui);
            if (!n.any.dead) n.any.items = ui.itemsOf(w.ShortcutsSection, sections);
            n.any.flag = ui.ptr(bool, "shortcuts dialog", open);
            n.any.list = ui.ptr(std.ArrayList(u8), "shortcuts dialog's query", query);
            return n;
        }

        /// The app's About dialog, shown while its `bool` field `open`
        /// is true; `.on(.website, msg)` when its website row is chosen.
        pub fn aboutDialog(ui: *Self, about: w.About, comptime open: Field) Of(.about_dialog) {
            const n = Of(.about_dialog).make(ui);
            if (!n.any.dead) {
                const copy = ui.f.arena.create(w.About) catch return ui.dead(.about_dialog);
                copy.* = about;
                // The credits' lists may be the screen's temporaries; the
                // dialog is built after it returns. Their strings are text.
                inline for (.{ "developers", "designers", "artists", "translators" }) |c|
                    @field(copy, c) = ui.f.arena.dupe([]const u8, @field(about, c)) catch return ui.dead(.about_dialog);
                n.any.items = @ptrCast(copy);
            }
            n.any.flag = ui.ptr(bool, "about dialog", open);
            return n;
        }

        /// The app's preferences in a dialog of `pages`, a child per
        /// page, shown while its `bool` field `open` is true, its
        /// `zui.widgets.Preferences` field `prefs` (page, search).
        pub fn preferencesDialog(ui: *Self, pages: []const w.PreferencesPage, comptime open: Field, comptime prefs: Field) Of(.preferences_dialog) {
            if (!@hasField(App, "gpa")) @compileError("builder: a preferences dialog needs App.gpa, the allocator its search grows with");
            const n = Of(.preferences_dialog).make(ui);
            if (!n.any.dead) n.any.items = ui.itemsOf(w.PreferencesPage, pages);
            n.any.flag = ui.ptr(bool, "preferences dialog", open);
            n.any.bound = ui.ptr(w.Preferences, "preferences dialog", prefs);
            return n;
        }

        /// `count` rows, only those in view built, each the node `row`
        /// makes (`make_row`) for its index; the selected one's index in the app's
        /// `usize` field `bind`. `.onIndex(.open)` on activation,
        /// `.onMove(.moved)` with `.reorder`.
        pub fn list(ui: *Self, count: usize, comptime bind: Field, comptime make_row: fn (*const App, *Self, usize) Node) Of(.list) {
            const n = Of(.list).make(ui);
            n.any.count = count;
            n.any.index = ui.ptr(usize, "list", bind);
            n.any.row_fn = make_row;
            return n;
        }

        /// A table of `columns` over `count` rows, only those in view
        /// built, each cell the node `cell` makes for its row and
        /// column; the selection in the app's `zui.widgets.Selection`
        /// field `selection`, the sort (the app sorts) in its
        /// `?zui.widgets.Sort` field `sort`.
        pub fn table(ui: *Self, columns: []const w.Column, count: usize, comptime selection: Field, comptime sort: Field, comptime make_cell: fn (*const App, *Self, usize, usize) Node) Of(.table) {
            const n = Of(.table).make(ui);
            n.any.columns = ui.kept(columns);
            n.any.count = count;
            n.any.bound = ui.ptr(w.Selection, "table", selection);
            n.any.bound2 = ui.ptr(?w.Sort, "table's sort", sort);
            n.any.cell_fn = make_cell;
            return n;
        }

        /// Dock areas (`widgets.beginDock`) around its one child, the
        /// center: the app's `zui.widgets.Dock` field `bind`, each area
        /// shown building its shown panel, the node `make_panel` makes
        /// for its index in `Dock.panels`. A tab dragged moves its panel
        /// in `Dock.panels`, so the index isn't the panel's: branch on
        /// `panels[i].id`. A panel's widgets keep their state by its id,
        /// wherever it's docked (an id shown twice: by its index).
        // ponytail: a panel not shown (a tab behind, an area hidden) isn't
        // built, so its widgets' own state goes, and so the center's while
        // an area is maximized; a dialog made in a panel
        // isn't built (dialogs are found before panels are made); a
        // detached panel's window and its content are the app's; no
        // message when areas or stacks change.
        pub fn dock(ui: *Self, comptime bind: Field, comptime make_panel: fn (*const App, *Self, usize) Node) Of(.dock) {
            const n = Of(.dock).make(ui);
            n.any.bound = ui.ptr(w.Dock, "dock", bind);
            n.any.row_fn = make_panel;
            return n;
        }

        /// A tree of splits and tab stacks (`widgets.beginDockLayout`):
        /// the app's `zui.widgets.DockLayout` field `bind` over `panels`
        /// (copied), each stack building its shown panel, the node
        /// `make_panel` makes for its index in `panels` (indexes that
        /// stay), its state kept by the panel's id wherever it's docked. `.onIndex(.detached)`
        /// when a panel leaves the layout (`DockLayout.detached` set
        /// this frame): `update` opens a window for it, or docks it
        /// back, and sets `detached` to null.
        pub fn dockLayout(ui: *Self, comptime bind: Field, panels: []const w.DockPanel, comptime make_panel: fn (*const App, *Self, usize) Node) Of(.dock_layout) {
            const n = Of(.dock_layout).make(ui);
            n.any.bound = ui.ptr(w.DockLayout, "dock layout", bind);
            if (!n.any.dead) n.any.items = ui.itemsOf(w.DockPanel, panels);
            n.any.row_fn = make_panel;
            return n;
        }

        /// A tab strip without pages (a document's tabs): the chosen
        /// one's index in the app's `usize` field `bind`; `.closable`
        /// sends `.onIndex(.close_tab)`, `.reorder` `.onMove(.moved)`.
        pub fn tabBar(ui: *Self, labels: []const []const u8, comptime bind: Field) Of(.tab_bar) {
            const n = Of(.tab_bar).make(ui);
            n.any.labels = ui.kept(labels);
            n.any.index = ui.ptr(usize, "tab bar", bind);
            return n;
        }

        /// A combobox: a text field editing the app's `std.ArrayList(u8)`
        /// field `bind` over a list of `options` filtered as one types.
        pub fn combobox(ui: *Self, label_: []const u8, options: []const []const u8, comptime bind: Field) Of(.combobox) {
            if (!@hasField(App, "gpa")) @compileError("builder: a combobox needs App.gpa, the allocator its text grows with");
            const n = Of(.combobox).make(ui);
            n.any.labels = ui.kept(options);
            n.any.list = ui.ptr(std.ArrayList(u8), "combobox", bind);
            Of(.combobox).propsOf(n.any).label = label_;
            return n;
        }

        /// Several of `options` picked, as chips: the app's
        /// `std.ArrayList(std.ArrayList(u8))` field `picked`, what's
        /// typed its `std.ArrayList(u8)` field `query`.
        pub fn multiSelect(ui: *Self, label_: []const u8, options: []const []const u8, comptime picked: Field, comptime query: Field) Of(.multi_select) {
            if (!@hasField(App, "gpa")) @compileError("builder: a multi-select needs App.gpa, the allocator its text grows with");
            const n = Of(.multi_select).make(ui);
            n.any.labels = ui.kept(options);
            n.any.bound = ui.ptr(std.ArrayList(std.ArrayList(u8)), "multi-select", picked);
            n.any.list = ui.ptr(std.ArrayList(u8), "multi-select's query", query);
            Of(.multi_select).propsOf(n.any).label = label_;
            return n;
        }

        /// One of `options` from a menu, its index in the app's `usize` field `bind`.
        pub fn dropdown(ui: *Self, label_: []const u8, options: []const []const u8, comptime bind: Field) Of(.dropdown) {
            const n = Of(.dropdown).make(ui);
            n.any.labels = ui.kept(options);
            n.any.index = ui.ptr(usize, "dropdown", bind);
            Of(.dropdown).propsOf(n.any).label = label_;
            return n;
        }

        /// A date typed in words or picked, the app's `?zui.time.PlainDate` field `bind`.
        pub fn dateField(ui: *Self, label_: []const u8, comptime bind: Field) Of(.date_field) {
            const n = Of(.date_field).make(ui);
            n.any.bound = ui.ptr(?PlainDate, "date field", bind);
            Of(.date_field).propsOf(n.any).label = label_;
            return n;
        }

        /// Hours and minutes, the app's `zui.time.PlainTime` field `bind`.
        pub fn timeField(ui: *Self, label_: []const u8, comptime bind: Field) Of(.time_field) {
            const n = Of(.time_field).make(ui);
            n.any.bound = ui.ptr(PlainTime, "time field", bind);
            Of(.time_field).propsOf(n.any).label = label_;
            return n;
        }

        /// A month to pick a day in, the app's `?zui.time.PlainDate` field `bind`.
        pub fn calendar(ui: *Self, comptime bind: Field) Of(.calendar) {
            const n = Of(.calendar).make(ui);
            n.any.bound = ui.ptr(?PlainDate, "calendar", bind);
            return n;
        }

        /// A swatch opening a colour picker, the app's `zui.Color` field `bind`.
        pub fn colorButton(ui: *Self, label_: []const u8, comptime bind: Field) Of(.color_button) {
            const n = Of(.color_button).make(ui);
            n.any.bound = ui.ptr(Color, "colour button", bind);
            Of(.color_button).propsOf(n.any).label = label_;
            return n;
        }

        /// A colour picker shown inline, the app's `zui.Color` field `bind`.
        pub fn colorPicker(ui: *Self, label_: []const u8, comptime bind: Field) Of(.color_picker) {
            const n = Of(.color_picker).make(ui);
            n.any.bound = ui.ptr(Color, "colour picker", bind);
            Of(.color_picker).propsOf(n.any).label = label_;
            return n;
        }

        /// Text on many lines, the app's `std.ArrayList(u8)` field `bind`
        /// (grown with `App.gpa`); undo and redo through its
        /// `zui.widgets.TextHistory` field `history` when given.
        pub fn textArea(ui: *Self, label_: []const u8, comptime bind: Field, comptime history: ?Field) Of(.text_area) {
            if (!@hasField(App, "gpa")) @compileError("builder: a text area needs App.gpa, the allocator its text grows with");
            const n = Of(.text_area).make(ui);
            n.any.list = ui.ptr(std.ArrayList(u8), "text area", bind);
            if (history) |h| n.any.bound = ui.ptr(w.TextHistory, "text area's history", h);
            Of(.text_area).propsOf(n.any).label = label_;
            return n;
        }

        /// `draw(ctx, f, rect)` at the node's rect (0 × 0 unless sized);
        /// `ctx` is copied.
        pub fn custom(ui: *Self, ctx: anytype, comptime draw: fn (@TypeOf(ctx), *Frame, Rect) anyerror!void) Of(.custom) {
            const C = @TypeOf(ctx);
            const n = Of(.custom).make(ui);
            if (n.any.dead) return n;
            const copy = ui.f.arena.create(C) catch return ui.dead(.custom);
            copy.* = ctx;
            n.any.custom = .{ .ctx = @ptrCast(copy), .draw = struct {
                fn call(p: *const anyopaque, f: *Frame, r: Rect) anyerror!void {
                    const c: *const C = @ptrCast(@alignCast(p));
                    return draw(c.*, f, r);
                }
            }.call };
            return n;
        }

        /// #1133: mounts the component in the app's field `field` (its type
        /// a struct with `name`, `Msg`, `Event`, `update` and `view`,
        /// `component.zig`), growing unless sized: its `view` built in its
        /// rect, its widgets' ids under this node's, its messages to its
        /// own `update`, and the events that returns to `App.update` as
        /// `App.Msg`'s variant of the same name (checked at compile time;
        /// none needed when its `Event` is `void`). Two components of one
        /// type are two fields, kept apart.
        pub fn component(ui: *Self, comptime which: Field) Of(.component) {
            const tag = @tagName(which);
            const c = &@field(ui.app, tag);
            const C = @TypeOf(c.*);
            if (@typeInfo(C) != .@"struct") @compileError("builder: " ++ @typeName(App) ++ "." ++ tag ++ " is a " ++ @typeName(C) ++ ", not a component");
            const K = comp_contract.Component(C, Ui);
            comptime comp_contract.check(App, C, tag);
            if (C.Event != void and !sends) @compileError("builder: " ++ @typeName(App) ++ " hears " ++ @typeName(C) ++ "'s events: declare App.Msg and App.update");
            const n = Of(.component).make(ui);
            if (n.any.dead) return n;
            n.any.text = K.name;
            n.any.comp = .{
                .ctx = @ptrCast(c),
                .build = struct {
                    fn build(ctx: *anyopaque, parent: *Self, r: Rect, path: u64) anyerror!void {
                        const state: *C = @ptrCast(@alignCast(ctx));
                        const f = parent.f;
                        var sub: Ui(C) = .{ .f = f, .app = state, .base = path };
                        const top = C.view(state, &sub);
                        if (sub.failed) |e| return e;
                        if (top.any.dead) return;
                        const group_at = f.semantics.nodes.items.len;
                        try f.beginNode(.{ .role = .group, .label = K.name, .bounds = r });
                        defer f.endNode();
                        try sub.collect(top.any, false);
                        var l: layout.Layout = .init(f.arena);
                        l.direction = f.direction;
                        const room_node = try l.node(.none, .{ .dir = .column, .cross_align = .stretch, .width = .fixed(r.w), .height = .fixed(r.h) });
                        try sub.place(&l, top.any, room_node, childPath(path, null, .component, 0), .{});
                        timedSolve(f, &l, r);
                        if (sub.failed) |e| return e;
                        try sub.build(&l, top.any);
                        for (sub.dialogs.items) |d| try sub.buildDialog(d);
                        if (sub.failed) |e| return e;
                        // #1134: its actions, while the focus is in it (what
                        // it built); those inside it took theirs already.
                        if (comptime @hasDecl(C, "actions")) {
                            const own_actions = state.actions();
                            for (try @import("../core/action.zig").dispatchWithin(f, own_actions, f.semantics.nodes.items[group_at..])) |h|
                                try sub.sent.append(f.arena, .{ .at = h.event orelse f.events.len, .msg = .{ .action = own_actions[h.action].name } });
                        }
                        // Its messages to its own update, in the order of the
                        // events behind them; its events on to the parent's at
                        // the same place.
                        std.sort.insertion(Ui(C).Sent, sub.sent.items, {}, struct {
                            fn lt(_: void, x: Ui(C).Sent, y: Ui(C).Sent) bool {
                                return x.at < y.at;
                            }
                        }.lt);
                        // A component with no messages (`Msg = enum {}`) has
                        // nothing to hear.
                        if (comptime Ui(C).sends) for (sub.sent.items) |m| {
                            const ev = try K.update(state, m.msg);
                            // Heard: a message sent once (a detach) isn't again.
                            if (m.ack) |k| k.heard.* = k.value;
                            if (comptime C.Event != void and sends) if (ev) |e| try parent.sent.append(f.arena, .{ .at = m.at, .msg = comp_contract.hear(App, C, tag, e) });
                        };
                    }
                }.build,
            };
            return n;
        }

        /// #1135: the navigation view over the app's `zui.Router` field
        /// `bind`: a header (Back below the root, the top route's title)
        /// over the page `make_page(app, ui, depth)` makes for the route
        /// at `depth` (`router.at(depth)`), sliding as routes are pushed
        /// and popped, the focus given back on a pop. Back, Alt+Left,
        /// Escape and the mouse's back button pop only a route that lets
        /// go (`canLeave`); the window closes (`Ui.confirm_close`) only
        /// when every route does. Pages under the top keep their widget
        /// state. Growing unless sized.
        pub fn navigation(ui: *Self, comptime bind: Field, comptime make_page: fn (*const App, *Self, usize) Node) Of(.navigation) {
            const T = @FieldType(App, @tagName(bind));
            if (comptime !@hasDecl(T, "Routes_") or !@hasField(T, "nav")) @compileError("builder: a navigation binds a zui.Router field; " ++ @tagName(bind) ++ " is " ++ @typeName(T));
            const n = Of(.navigation).make(ui);
            if (n.any.dead) return n;
            n.any.row_fn = make_page;
            n.any.comp = .{
                .ctx = @ptrCast(&@field(ui.app, @tagName(bind))),
                .build = struct {
                    fn build(ctx: *anyopaque, u: *Self, r: Rect, path: u64) anyerror!void {
                        const router: *T = @ptrCast(@alignCast(ctx));
                        const f = u.f;
                        // The routes a message pushed since in step (the
                        // guard of the one shown), a close let through
                        // once every route lets go.
                        router.flushFor(f.serial);
                        router.sync();
                        if (f.close_requested and router.canLeaveAll()) f.closeWindow();
                        var v = try w.beginNavigationView(f, @src(), r, &router.nav, .{ .key = path });
                        const top_depth = router.nav.len -| 1;
                        // Pages under the top keep their state while covered.
                        for (0..top_depth) |d| try f.retain(pageScope(path, d));
                        while (try v.next()) |b| {
                            const depth = std.fmt.parseInt(usize, b.name["route".len..], 10) catch continue;
                            if (depth >= router.len) continue; // popped: nothing left to draw it from
                            const page = u.top_make.?(u.app, u, depth);
                            if (u.failed) |e| return e;
                            // Its dialogs built with the screen's, last.
                            try u.collect(page.any, false);
                            try f.beginRetained(pageScope(path, depth));
                            defer f.endRetained();
                            try u.buildOne(page.any, childPath(path, depth, .navigation, 0), b.rect, true);
                        }
                        try v.end();
                        router.sync();
                    }
                }.build,
            };
            return n;
        }

        /// #1136: a sidebar (`make_sidebar(app, ui)`, a list of places as
        /// a rule) beside the navigation view over the `zui.Router` field
        /// `bind` (`make_page` as `navigation`'s), folding into one
        /// stack narrower than `.fold_width`: the sidebar first, the
        /// detail over it once the router moves (a choice there), Back,
        /// Alt+Left and Escape at the detail's root going back to the
        /// sidebar. Widgets keep their ids either way, so the focus
        /// stays across the fold. Growing unless sized.
        pub fn navigationSplit(ui: *Self, comptime bind: Field, comptime make_sidebar: fn (*const App, *Self) Node, comptime make_page: fn (*const App, *Self, usize) Node) Of(.navigation_split) {
            const T = @FieldType(App, @tagName(bind));
            if (comptime !@hasDecl(T, "Routes_") or !@hasField(T, "nav")) @compileError("builder: a navigation split binds a zui.Router field; " ++ @tagName(bind) ++ " is " ++ @typeName(T));
            const n = Of(.navigation_split).make(ui);
            if (n.any.dead) return n;
            n.any.row_fn = make_page;
            n.any.bound = @ptrCast(@constCast(&make_sidebar));
            n.any.comp = .{
                .ctx = @ptrCast(&@field(ui.app, @tagName(bind))),
                .build = struct {
                    fn build(ctx: *anyopaque, u: *Self, r: Rect, path: u64) anyerror!void {
                        const router: *T = @ptrCast(@alignCast(ctx));
                        const f = u.f;
                        const a = u.split_node.?;
                        const p = Of(.navigation_split).propsOf(a);
                        const sidebar_fn: *const fn (*const App, *Self) Node = @ptrCast(@alignCast(a.bound.?));
                        const Fold = struct { detail: bool = false, gen: u32 = 0, seen: bool = false };
                        const st = try f.state(Fold, f.id(@src(), path));
                        if (!st.seen) {
                            st.* = .{ .seen = true, .gen = router.generation };
                        } else if (st.gen != router.generation) {
                            st.detail = true;
                            st.gen = router.generation;
                        }
                        // Every layout: the router in step, a close let
                        // through once every route lets go.
                        router.flushFor(f.serial);
                        router.sync();
                        if (f.close_requested and router.canLeaveAll()) f.closeWindow();
                        const narrow = r.w < p.fold_width * f.scale;
                        const side_path = childPath(path, null, .navigation_split, 1);
                        const detail_path = childPath(path, null, .navigation_split, 2);
                        if (!narrow) {
                            const sw = @min(@round(p.sidebar_width * f.scale), r.w);
                            const side: Rect = .{ .x = if (f.direction == .rtl) r.x + r.w - sw else r.x, .y = r.y, .w = sw, .h = r.h };
                            const detail: Rect = .{ .x = if (f.direction == .rtl) r.x else r.x + sw, .y = r.y, .w = r.w - sw, .h = r.h };
                            try f.draw(.{ .rect = .{ .bounds = side, .color = f.theme.colors.surface } });
                            try buildSide(u, sidebar_fn, side_path, side);
                            try buildDetail(u, router, detail_path, detail);
                            return;
                        }
                        if (!st.detail) return buildSide(u, sidebar_fn, side_path, r);
                        // Folded, the detail shown: at its at_root a Back of its
                        // own to the sidebar (the router has none to pop).
                        const at_root = router.nav.len <= 1;
                        const back_src = @src();
                        const focused_in = w.navigationWithinBelow(f, if (f.input) |in| in.focused else .none, r, f.id(back_src, path));
                        var back = false;
                        if (at_root) {
                            const bar_h = w.controlHeight(f);
                            const bx = if (f.direction == .rtl) r.x + r.w - bar_h else r.x;
                            back = try w.iconButton(f, back_src, .{ .x = bx, .y = r.y, .w = bar_h, .h = bar_h }, @import("../icons/lucide.zig").chevron_left, "Back", .{ .key = path, .directional = true });
                            if (focused_in) for (f.events) |e| if (e == .key and e.key.pressed and !e.key.repeat and e.key.sym == .left and e.key.mods.alt) {
                                back = true;
                            };
                        }
                        try buildDetail(u, router, detail_path, r);
                        // Escape after the detail's own widgets: a popup
                        // inside takes it first.
                        if (at_root and focused_in and !f.escape_taken) for (f.events) |e| if (e == .key and e.key.pressed and !e.key.repeat and e.key.sym == .escape) {
                            back = true;
                            f.escape_taken = true;
                        };
                        if (back) st.detail = false;
                    }

                    fn buildSide(u: *Self, make: *const fn (*const App, *Self) Node, at: u64, r: Rect) anyerror!void {
                        const node_ = make(u.app, u);
                        if (u.failed) |e| return e;
                        try u.collect(node_.any, false);
                        try u.buildOne(node_.any, at, r, true);
                    }

                    fn buildDetail(u: *Self, router: *T, at: u64, r: Rect) anyerror!void {
                        const f = u.f;
                        router.flushFor(f.serial);
                        router.sync();
                        if (f.close_requested and router.canLeaveAll()) f.closeWindow();
                        var v = try w.beginNavigationView(f, @src(), r, &router.nav, .{ .key = at });
                        for (0..router.nav.len -| 1) |d| try f.retain(pageScope(at, d));
                        while (try v.next()) |b| {
                            const depth = std.fmt.parseInt(usize, b.name["route".len..], 10) catch continue;
                            if (depth >= router.len) continue;
                            const page = u.top_make.?(u.app, u, depth);
                            if (u.failed) |e| return e;
                            // Its dialogs built with the screen's, last.
                            try u.collect(page.any, false);
                            try f.beginRetained(pageScope(at, depth));
                            defer f.endRetained();
                            try u.buildOne(page.any, childPath(at, depth, .navigation, 0), b.rect, true);
                        }
                        try v.end();
                        router.sync();
                    }
                }.build,
            };
            return n;
        }

        /// `format` with `args` in the frame's arena.
        pub fn fmt(ui: *Self, comptime format: []const u8, args: anytype) []const u8 {
            return std.fmt.allocPrint(ui.f.arena, format, args) catch {
                ui.fail(error.OutOfMemory);
                return "";
            };
        }

        /// #1138: `a`'s message `i` at event `at`, held to its `onWith`.
        fn sendOn(ui: *Self, a: *Any, comptime i: usize, at: usize) !void {
            const msg = a.msgs[i] orelse return;
            const m = a.on[i] orelse return ui.send(msg, at);
            if (m.button != .primary) return; // the builder's own catch (`otherClicks`)
            if (!ui.modsFit(m, at)) return;
            if (m.once and !try ui.firstTime(a, i)) return;
            return ui.send(msg, at);
        }

        fn modsFit(ui: *Self, m: On, at: usize) bool {
            const want = m.mods orelse return true;
            const f = ui.f;
            const have = if (at < f.events.len) switch (f.events[at]) {
                .key => |k| k.mods,
                .pointer_button => |b| b.mods,
                else => @import("../platform/key.zig").Mods{},
            } else @import("../platform/key.zig").Mods{};
            const mask: u8 = 0b1111 & ~@as(u8, @bitCast(m.ignore));
            const h = @as(u8, @bitCast(have)) & mask;
            const w_ = @as(u8, @bitCast(want)) & mask;
            return switch (m.match) {
                .exact => h == w_,
                .at_least => h & w_ == w_,
            };
        }

        const OnceState = struct { sent: bool = false };

        /// `.once`'s state for `a`'s message `i`: one id, one type.
        fn onceState(f: *Frame, a: *const Any, i: usize) !*OnceState {
            return f.state(OnceState, f.id(@src(), a.path ^ (i + 0x6f6e6365)));
        }

        /// Whether `a`'s message `i` wasn't sent yet while it's built
        /// (kept in its widget state); marks it sent.
        fn firstTime(ui: *Self, a: *Any, comptime i: usize) !bool {
            const st = try onceState(ui.f, a, i);
            if (st.sent) return false;
            st.sent = true;
            return true;
        }

        const OtherDown = struct { down: bool = false };

        /// Whether the pointer at `p` is on what `a` built at `r`: the
        /// topmost region of last frame there (clips, transforms and
        /// overlays as the primary button's routing sees them) is one of
        /// `r`'s. Never inert or disabled.
        fn pointOurs(f: *Frame, a: *Any, r: Rect, p: @import("../platform/event.zig").Event.Point) bool {
            if (f.inert) return false;
            switch (a.kind) {
                inline else => |k| if (comptime @hasField(Props(k), "disabled")) {
                    if (Of(k).propsOf(a).disabled) return false;
                },
            }
            const inside = struct {
                fn in(q: Rect, x: f32, y: f32) bool {
                    return x >= q.x and y >= q.y and x < q.x + q.w and y < q.y + q.h;
                }
            }.in;
            // No input routing (a frame built by hand): its rect.
            const in = f.input orelse return inside(r, p.x, p.y);
            // The topmost region at the point as input hits it (through
            // clips and transforms: where it's drawn), laid out in `r`:
            // one of `a`'s. None there: nothing of it shows there.
            var i = in.regions.items.len;
            while (i > 0) {
                i -= 1;
                const reg = in.regions.items[i];
                if (reg.sense.within or !reg.hits(p)) continue;
                return inside(r, reg.rect.x + reg.rect.w / 2, reg.rect.y + reg.rect.h / 2);
            }
            return false;
        }

        /// #1138: a secondary or middle click over `a` (`onWith`'s
        /// `.button`): pressed and let go on it, frames apart or not.
        fn otherClicks(ui: *Self, a: *Any, r: Rect) !void {
            const f = ui.f;
            inline for (0..2) |i| if (a.on[i]) |m| if (m.button != .primary) if (a.msgs[i]) |msg| {
                // Kept alive while built, so `.once` holds.
                if (m.once) _ = try onceState(f, a, i);
                const want: @import("../platform/event.zig").Event.MouseButton = if (m.button == .secondary) .right else .middle;
                const st = try f.state(OtherDown, f.id(@src(), a.path ^ (i + 0x646f776e)));
                for (f.events, 0..) |e, at| switch (e) {
                    .pointer_button => |b| if (b.button == want) {
                        const ours = pointOurs(f, a, r, .{ .x = b.x, .y = b.y });
                        if (b.pressed) st.down = ours else if (st.down) {
                            st.down = false;
                            if (!ours or !ui.modsFit(m, at)) continue;
                            if (m.once and !try ui.firstTime(a, i)) continue;
                            try ui.send(msg, at);
                        }
                    },
                    .pointer_leave => st.down = false,
                    else => {},
                };
            };
        }

        fn send(ui: *Self, msg: ?Msg, at: usize) !void {
            if (msg) |m| try ui.sent.append(ui.f.arena, .{ .at = at, .msg = m });
        }

        /// Adds `a` and what's under it to `l`, under `parent`.
        fn place(ui: *Self, l: *layout.Layout, a: *Any, parent: layout.Node, path: u64, cell: layout.Cell) !void {
            const f = ui.f;
            const s = f.scale;
            if (a.kind == .dialog) {
                if (parent != .none) return; // built last (`collect`)
            } else a.path = path;
            switch (a.kind) {
                inline else => |k| {
                    const p = Of(k).propsOf(a);
                    if (k == .tabs and a.labels.len != a.kids.items.len) return error.TabsWithoutPages;
                    if (comptime @hasField(Props(k), "style")) try f.pushStyle(p.style);
                    defer if (comptime @hasField(Props(k), "style")) f.pop();
                    var st: layout.Style = .{ .width = scaled(p.width, s), .height = scaled(p.height, s), .cell = cell, .aspect = p.aspect };
                    st.margin = .{ .left = p.margin.left * s, .top = p.margin.top * s, .right = p.margin.right * s, .bottom = p.margin.bottom * s };
                    if (p.overlay) |o| st.overlay = .{ .h = o.h, .v = o.v, .x = o.x * s, .y = o.y * s };
                    st.cell.main_align = p.cell_main_align;
                    st.cell.cross_align = p.cell_cross_align;
                    const ch = w.controlHeight(f);
                    var placed: ?[]layout.Cell = null;
                    if (comptime isContainer(k) and k != .tabs and k != .field and !ownRoom(k)) {
                        st.padding = .{ .left = p.padding.left.of(f), .top = p.padding.top.of(f), .right = p.padding.right.of(f), .bottom = p.padding.bottom.of(f) };
                        st.gap = p.gap.of(f);
                    }
                    switch (k) {
                        .row, .column => {
                            st.dir = if (k == .row) .row else .column;
                            st.main_align = p.main_align;
                            st.cross_align = p.cross_align;
                            if (k == .row) {
                                st.wrap = p.wrap;
                                st.equal = p.equal;
                                if (p.switch_below) |b| st.switch_below = b * s;
                            }
                        },
                        .dialog, .tabs => st.dir = .column,
                        .field => {
                            // The control laid out between the label's line and the message's.
                            if (a.kids.items.len != 1) return error.FieldWithoutOneControl;
                            const m = w.fieldMargins(f, a.text, optsOf(w.FieldOptions, p, 0));
                            st.dir = .column;
                            st.cross_align = .stretch;
                            st.padding = .{ .top = m.top, .bottom = m.bottom };
                        },
                        .form_field, .form_label, .form_errors => st.content = try a.form_content.?(ui, a),
                        .scroll => st.content = try ui.measured(a, 0),
                        .panel => {
                            // Its padding all round and its title over
                            // the children, as `widgets.beginPanel` lays
                            // them (in its style's tokens, pushed above).
                            // ponytail: beginPanel's insets repeated; a
                            // `widgets.panelInsets` once pane.zig has one.
                            const pad = @round(p.style.paddingOr(f.theme.spacing.md) * s);
                            const title = if (a.text.len > 0) @round(f.theme.text_sizes.body * s * 1.5) + @round(f.theme.spacing.sm * s) else 0;
                            st.content = try ui.measuredIn(a, 2 * pad + title, pad, p.style);
                        },
                        .split => {
                            if (a.kids.items.len != 2) return error.SplitWithoutTwoPanes;
                            if (p.width.kind == .fit) st.width = .grow;
                            if (p.height.kind == .fit) st.height = .grow;
                        },
                        .expander => {
                            if (a.kids.items.len != 1) return error.ExpanderWithoutOneChild;
                            st.content = try ui.measured(a, ch);
                        },
                        .view_stack => {
                            if (a.labels.len != a.kids.items.len) return error.PagesWithoutTitles;
                            st.content = try ui.measured(a, if (p.switcher != null) ch else 0);
                        },
                        .info_bar => st.content = try w.infoBarContent(f, comptime infoSrc(), a.text, a.flag.?.*, optsOf(w.InfoBarOptions, p, a.path)),
                        .status_bar => {},
                        .preferences_group => st.content = try w.preferencesGroupContent(f, a.text, p.description, a.kids.items.len),
                        .action_row, .switch_row, .combo_row, .entry_row, .spin_row, .button_row => return error.RowOutsideGroup,
                        .list, .table, .dock, .dock_layout => {
                            if (p.width.kind == .fit) st.width = .grow;
                            if (p.height.kind == .fit) st.height = .grow;
                        },
                        .tab_bar => {
                            st.height = .fixed(ch);
                            if (p.width.kind == .fit) st.width = .grow;
                        },
                        .toolbar, .menu_bar => {
                            // A hidden menu bar (#1043) takes no room: shown,
                            // it lies over what's below at its rect.
                            st.height = .fixed(if (a.kind == .menu_bar and hiddenBar(p)) 0 else ch);
                            if (p.width.kind == .fit) st.width = .grow;
                        },
                        .menu_button, .split_button => {
                            const b = try w.buttonContent(f, a.text);
                            st.content = try w.fixedContent(f, b.max_width + ch, ch);
                        },
                        .context_menu => {
                            st.dir = .column;
                            st.main_align = p.main_align;
                            st.cross_align = p.cross_align;
                        },
                        .palette, .toasts, .shortcuts_dialog, .about_dialog, .preferences_dialog => {},
                        .combobox => st.content = try w.fixedContent(f, @round(200 * s), ch),
                        .multi_select => st.content = try w.multiSelectContent(f, @as(*std.ArrayList(std.ArrayList(u8)), @ptrCast(@alignCast(a.bound.?))).items),
                        .dropdown => st.content = try w.fixedContent(f, @round(200 * s), ch),
                        .date_field => st.content = try w.dateFieldContent(f, optsOf(w.DateOptions, p, 0)),
                        .time_field => st.content = try w.timeFieldContent(f, optsOf(w.TimeOptions, p, 0)),
                        .calendar => st.content = try w.calendarContent(f, optsOf(w.DateOptions, p, 0)),
                        .color_button => st.content = try w.fixedContent(f, 2 * ch, ch),
                        .color_picker => st.content = try w.colorPickerContent(f, optsOf(w.ColorPickerOptions, p, 0)),
                        .text_area => st.content = try w.fixedContent(f, @round(200 * s), 4 * ch),
                        .grid => {
                            // Dialogs take no cell: they're built over the rest.
                            var wants: std.ArrayList(placement.Want) = .empty;
                            for (a.kids.items) |kid| if (kid.kind != .dialog) try wants.append(f.arena, switch (kid.kind) {
                                inline else => |kk| blk: {
                                    const kp = Of(kk).propsOf(kid);
                                    break :blk .{ .column = kp.column, .row = kp.row, .column_span = kp.column_span, .row_span = kp.row_span };
                                },
                            });
                            const cols: u32 = @intCast(std.math.clamp(p.columns.len, 1, layout.max_tracks));
                            const got = try placement.autoPlace(f.arena, cols, @intCast(@min(p.rows.len, layout.max_tracks)), wants.items);
                            placed = got.cells;
                            st.grid = .{
                                .columns = try scaledTracks(f.arena, p.columns, 1, s),
                                .rows = try scaledTracks(f.arena, p.rows, got.rows, s),
                                .row_gap = if (p.row_gap) |g| g.of(f) else null,
                            };
                        },
                        .label => st.content = try w.labelContent(f, a.text, optsOf(w.LabelOptions, p, 0)),
                        .button => st.content = try w.buttonContent(f, a.text),
                        .icon_button => st.content = try w.fixedContent(f, ch, ch),
                        .checkbox => st.content = try w.checkContent(f, a.text, .checkbox),
                        .@"switch" => st.content = try w.checkContent(f, a.text, .@"switch"),
                        .segmented => st.content = try w.segmentedContent(f, a.labels),
                        // ponytail: a field's fit width is fixed; size it with `width`.
                        .text_field => st.content = try w.fixedContent(f, @round(200 * s), ch),
                        .custom => {},
                        .component, .navigation, .navigation_split => {
                            if (p.width.kind == .fit) st.width = .grow;
                            if (p.height.kind == .fit) st.height = .grow;
                        },
                        .radio_group => {
                            var wide: f32 = 0;
                            var sum: f32 = 0;
                            const gap = @round(f.theme.spacing.md * s);
                            for (a.labels) |t| {
                                const c = (try w.checkContent(f, t, .checkbox)).max_width;
                                wide = @max(wide, c);
                                sum += c + gap;
                            }
                            const n: f32 = @floatFromInt(a.labels.len);
                            st.content = if (p.horizontal)
                                try w.fixedContent(f, @max(0, sum - gap), ch)
                            else
                                try w.fixedContent(f, wide, n * ch);
                        },
                        .toggle_button => st.content = try w.buttonContent(f, a.text),
                        .toggle_group => st.content = try w.segmentedContent(f, a.labels),
                        // ponytail: fit widths fixed, as a text field's; size them with `width`.
                        .slider, .search_field => st.content = try w.fixedContent(f, @round(200 * s), ch),
                        .number_field => st.content = try w.fixedContent(f, @round(120 * s), ch),
                        .progress => st.content = try w.fixedContent(f, @round(200 * s), @round(8 * s)),
                        .progress_ring, .spinner => st.content = try w.fixedContent(f, ch, ch),
                        .icon => {
                            const side = @round((p.size orelse 16) * s);
                            st.content = try w.fixedContent(f, side, side);
                        },
                        .separator => {
                            const t = @max(1, @round(p.thickness * s));
                            // Across its parent unless sized.
                            if (p.axis == .horizontal) {
                                if (p.width.kind == .fit) st.width = .grow;
                                st.content = try w.fixedContent(f, 0, t);
                            } else {
                                if (p.height.kind == .fit) st.height = .grow;
                                st.content = try w.fixedContent(f, t, 0);
                            }
                        },
                        .rich_label => st.content = try w.richLabelContent(f, a.text, p.spans, optsOf(w.RichLabelOptions, p, 0)),
                        .shortcut_label => st.content = try w.shortcutLabelContent(f, p.shortcuts),
                        .time_label => st.content = try w.timeLabelContent(f, p.at, optsOf(w.TimeLabelOptions, p, 0)),
                        .image => st.content = try w.fixedContent(f, @round(@as(f32, @floatFromInt(p.pixels.width)) * s), @round(@as(f32, @floatFromInt(p.pixels.height)) * s)),
                        .picture => {
                            const size: Media.Size = if (mediaOf(f, p) == .ready) mediaSize(mediaOf(f, p).ready, p.page) else .{ .w = 0, .h = 0 };
                            st.content = try w.fixedContent(f, @round(size.w * s), @round(size.h * s));
                        },
                        .image_view, .pdf_view, .preview, .media_player => {
                            if (p.width.kind == .fit) st.width = .grow;
                            if (p.height.kind == .fit) st.height = .grow;
                        },
                    }
                    // A panel's content fills it down too, its height unset:
                    // a custom node's fit height is none (#1017).
                    if (ui.filling == a and p.height.kind == .fit and st.height.kind == .fit) st.height = .grow;
                    a.node = try l.node(parent, st);
                    // Laid out in their own room when built.
                    if (comptime ownRoom(k)) return;
                    if (k == .tabs) {
                        a.strip = try l.node(a.node, .{ .width = .grow, .height = .fixed(ch) });
                        if (a.kids.items.len == 0) return;
                        const at = @min(a.index.?.*, a.kids.items.len - 1);
                        const kid = a.kids.items[at];
                        return ui.place(l, kid, a.node, childPath(a.path, keyOf(kid), kid.kind, at), .{});
                    }
                    // Unkeyed children by their place among those of their
                    // kind: a label shown above a field doesn't move its id.
                    var count = std.EnumArray(Kind, usize).initFill(0);
                    var cells: usize = 0;
                    for (a.kids.items) |kid| {
                        const n = count.get(kid.kind);
                        count.set(kid.kind, n + 1);
                        var at_cell: layout.Cell = .{};
                        if (placed) |c| if (kid.kind != .dialog) {
                            at_cell = c[cells];
                            cells += 1;
                            kid.cell = .{ at_cell.row, at_cell.column };
                        };
                        try ui.place(l, kid, a.node, childPath(a.path, keyOf(kid), kid.kind, n), at_cell);
                    }
                },
            }
        }

        /// Finds the dialogs anywhere under `a`, pages not shown too.
        fn collect(ui: *Self, a: *Any, in_dialog: bool) !void {
            if (a.kind == .dialog) {
                if (in_dialog) return error.NestedDialog;
                try ui.dialogs.append(ui.f.arena, a);
            }
            try check(a);
            for (a.kids.items) |kid| try ui.collect(kid, in_dialog or a.kind == .dialog);
        }

        /// What `a` and what's under it get wrong, found before any of it
        /// is built: an error once containers are open would leave them so.
        fn checkTree(a: *const Any) !void {
            try check(a);
            for (a.kids.items) |kid| try checkTree(kid);
        }

        fn check(a: *const Any) !void {
            const n = a.kids.items.len;
            switch (a.kind) {
                .tabs => if (a.labels.len != n) return error.TabsWithoutPages,
                .field => if (n != 1) return error.FieldWithoutOneControl,
                .split => if (n != 2) return error.SplitWithoutTwoPanes,
                .expander => if (n != 1) return error.ExpanderWithoutOneChild,
                .view_stack => if (a.labels.len != n) return error.PagesWithoutTitles,
                .dock => if (n != 1) return error.DockWithoutCenter,
                .checkbox, .@"switch", .toggle_button => if (a.flag == null and a.msgs[0] == null) return error.UnboundCheck,
                .toggle_group => if (a.flags.?.len != a.labels.len) return error.TogglesWithoutValues,
                else => {},
            }
            for (a.kids.items) |kid| {
                const is_row = isRow(kid.kind);
                if (a.kind == .preferences_group and !is_row) return error.NotARow;
                if (a.kind != .preferences_group and is_row) return error.RowOutsideGroup;
            }
        }

        /// #1157: a container's inside clipped to `r` with corners `radius`
        /// (pixels): drawn through a group clipped by the rounded box, the
        /// pointer by an input clip.
        fn beginClip(f: *Frame, r: @import("../render/DrawList.zig").Rect, radius: f32) !void {
            const buf = try f.arena.create([18]vpath.Segment);
            const rr = @max(0, @min(radius, @min(r.w, r.h) / 2));
            try f.draw(.{ .push_group = .{ .bounds = r, .clip = .{ .segments = vpath.roundedRect(buf, r, .all(rr)), .paint = .{ .solid = .hex(0xffffff) } } } });
            f.pushInputClip(r) catch |e| {
                try f.draw(.pop_group);
                return e;
            };
        }

        fn endClip(f: *Frame) void {
            f.popInputClip();
            f.draw(.pop_group) catch {
                f.out_of_memory = true;
            };
        }

        fn isRow(k: Kind) bool {
            return switch (k) {
                .action_row, .switch_row, .combo_row, .entry_row, .spin_row, .button_row => true,
                else => false,
            };
        }

        fn keyOf(a: *Any) ?u64 {
            return switch (a.kind) {
                inline else => |k| Of(k).propsOf(a).key,
            };
        }

        /// A list's rows in view, each from the app's function.
        fn listRows(ui: *Self, a: *Any, lst: anytype) anyerror!void {
            while (try lst.next()) |row_| {
                const node_ = a.row_fn.?(ui.app, ui, row_.index);
                if (ui.failed) |e| return e;
                try ui.buildOne(node_.any, childPath(a.path, keyOf(node_.any) orelse row_.index, .list, 0), row_.inner(), false);
            }
        }

        /// A dock's center, then each area's shown panel from the app's function.
        fn dockPanels(ui: *Self, a: *Any, v: *w.DockView) anyerror!void {
            // An area maximized leaves the center no room: not built.
            if (v.center.w > 0 and v.center.h > 0) _ = try ui.buildRoom(a, a.kids.items, v.center, false);
            var seen: PanelPaths = .{};
            while (try v.next()) |s| {
                const node_ = a.row_fn.?(ui.app, ui, s.panel);
                if (ui.failed) |e| return e;
                try ui.buildOne(node_.any, seen.of(a.path, v.d.panels[s.panel].id, s.panel), s.rect, true);
            }
        }

        /// A dock's strip actions: the node the app's function makes for
        /// the shown panel, laid out in its strip, by the panel's path.
        const StripCtx = struct {
            ui: *Self,
            a: *Any,

            fn build(ctx: *anyopaque, _: *Frame, i: usize, r: Rect) anyerror!void {
                const c: *StripCtx = @ptrCast(@alignCast(ctx));
                const d: *w.Dock = @ptrCast(@alignCast(c.a.bound.?));
                const node_ = c.a.strip_fn.?(c.ui.app, c.ui, i);
                if (c.ui.failed) |e| return e;
                try c.ui.buildOne(node_.any, childPath(panelPath(c.a.path, d.panels[i].id), null, .dock, 3), r, false);
            }
        };

        /// A dock layout's stacks' shown panels, each from the app's function.
        fn layoutPanels(ui: *Self, a: *Any, v: anytype) anyerror!void {
            var seen: PanelPaths = .{};
            while (try v.next()) |b| {
                const node_ = a.row_fn.?(ui.app, ui, b.panel);
                if (ui.failed) |e| return e;
                try ui.buildOne(node_.any, seen.of(a.path, v.panels[b.panel].id, b.panel), b.rect, true);
            }
        }

        /// A table's rows in view, their cells each from the app's function.
        fn tableRows(ui: *Self, a: *Any, tbl: anytype) anyerror!void {
            while (try tbl.next()) |row_| for (0..a.columns.len) |c| {
                const at = try row_.cell(c);
                const node_ = a.cell_fn.?(ui.app, ui, row_.index, c);
                if (ui.failed) |e| return e;
                try ui.buildOne(node_.any, childPath(childPath(a.path, row_.index, .table, 0), null, .table, c), at, false);
            };
        }

        /// `kid` alone laid out in `r` and built: a list's row, a
        /// table's cell (centred across), a dock's panel (`fill`: as wide
        /// as `r` and, its height left unset, as high).
        fn buildOne(ui: *Self, kid: *Any, path: u64, r: Rect, fill: bool) anyerror!void {
            var l: layout.Layout = .init(ui.f.arena);
            l.direction = ui.f.direction;
            // Checked first: the list or table it's in is open.
            try checkTree(kid);
            const top = try l.node(.none, .{ .dir = if (fill) .column else .row, .cross_align = if (fill) .stretch else .center, .width = .fixed(r.w), .height = .fixed(r.h) });
            const was = ui.filling;
            ui.filling = if (fill) kid else null;
            defer ui.filling = was;
            try ui.place(&l, kid, top, path, .{});
            timedSolve(ui.f, &l, r);
            try ui.build(&l, kid);
        }

        /// A preferences group's row.
        fn buildRow(ui: *Self, g: anytype, a: *Any) !void {
            const f = ui.f;
            const from = f.semantics.nodes.items.len;
            const y0 = g.y;
            // `.once` kept while built, as `buildKind` keeps it.
            inline for (0..2) |i| if (a.on[i]) |m| if (m.once and m.button == .primary) {
                _ = try onceState(f, a, i);
            };
            defer if (g.y > y0) ui.otherClicks(a, .{ .x = g.rect.x, .y = y0, .w = g.rect.w, .h = g.y - y0 }) catch |e| ui.fail(e);
            switch (a.kind) {
                inline .action_row, .switch_row, .combo_row, .entry_row, .spin_row, .button_row => |k| {
                    const p = Of(k).propsOf(a);
                    const o = optsOf(w.PreferenceRowOptions, p, a.path);
                    const src = @src();
                    const act: Act, const did = switch (k) {
                        .action_row => .{ .activate, try g.actionRow(src, a.text, o) },
                        .button_row => .{ .activate, try g.buttonRow(src, a.text, o) },
                        .switch_row => .{ .activate, try g.switchRow(src, a.text, a.flag.?, o) },
                        .combo_row => .{ .any, try g.comboRow(src, a.text, a.labels, a.index.?, o) },
                        .entry_row => .{ .edit, if (comptime @hasField(App, "gpa")) (try g.entryRow(src, a.text, ui.app.gpa, a.list.?, o)).changed else false },
                        .spin_row => .{ .any, try g.spinRow(src, a.text, a.number.?, p.spin, o) },
                        else => unreachable,
                    };
                    if (did) try ui.sendOn(a, 0, eventAt(f, from, act));
                },
                else => return error.NotARow,
            }
        }

        /// Builds `a`'s widget at its rect, then what's under it, then
        /// its tooltip.
        fn build(ui: *Self, l: *const layout.Layout, a: *Any) anyerror!void {
            // #1143: counted, with its time (its children's in it), while asked.
            // #1144: and a span of the profile, while one's taken.
            // #1154: a group around what it builds.
            const grouped = a.node != .none and switch (a.kind) {
                inline else => |k| if (comptime @hasField(Props(k), "group")) Of(k).propsOf(a).group else false,
            };
            if (grouped) _ = try ui.f.beginGroup(ui.f.id(@src(), a.path), l.rect(a.node));
            defer if (grouped) ui.f.endGroup();
            if (ui.f.counts != null or ui.f.profile != null) {
                const t0: ?std.Io.Timestamp = if (ui.f.io) |io| .now(io, .awake) else null;
                try ui.buildKind(l, a);
                const spent: u64 = if (t0) |t| @intCast(@max(0, t.durationTo(.now(ui.f.io.?, .awake)).toNanoseconds())) else 0;
                if (ui.f.counts) |counts| counts.built(a.path, @tagName(a.kind), a.text, spent);
                if (ui.f.profile) |p| if (t0) |t| p.add(.{ .name = @tagName(a.kind), .cat = .node, .window = @backingInt(ui.f.window_id), .ts_ns = t.nanoseconds, .dur_ns = spent });
            } else try ui.buildKind(l, a);
            if (a.kind == .dialog and a.node == .none) return;
            switch (a.kind) {
                inline else => |k| {
                    const p = Of(k).propsOf(a);
                    if (p.tooltip.len > 0) try w.tooltip(ui.f, @src(), l.rect(a.node), p.tooltip, .{ .key = a.path });
                },
            }
        }

        fn buildKind(ui: *Self, l: *const layout.Layout, a: *Any) anyerror!void {
            const f = ui.f;
            if (a.kind == .dialog and a.node == .none) return; // built last
            const r = l.rect(a.node);
            try ui.otherClicks(a, r);
            // `.once` kept while built (its state asked every frame).
            inline for (0..2) |i| if (a.on[i]) |m| if (m.once and m.button == .primary) {
                _ = try onceState(f, a, i);
            };
            // A window the user made tiny leaves widgets no room: that's
            // its size, not the screen's doing.
            const roomy = f.client.w >= 200 * f.scale and f.client.h >= 100 * f.scale;
            if (builtin.mode == .debug and roomy and (r.w < 1 or r.h < 1)) switch (a.kind) {
                // #1141: a widget its parent left no room: drawn nowhere,
                // taking no click, with nothing said of why.
                .row, .column, .grid, .dialog, .separator, .custom, .component, .navigation, .navigation_split => {},
                // No room of their own by design: dialogs and toasts over
                // the window, a hidden menu bar, a summary with nothing to
                // say, a bar not revealed.
                .about_dialog, .preferences_dialog, .shortcuts_dialog, .palette, .toasts, .menu_bar, .form_errors, .info_bar => {},
                .label => if (a.text.len > 0) f.devWarn(.no_room, a.path, a.text, "a label {d}x{d} px", .{ r.w, r.h }),
                else => f.devWarn(.no_room, a.path, a.text, "a {t} {d}x{d} px", .{ a.kind, r.w, r.h }),
            };
            switch (a.kind) {
                inline else => |k| {
                    const p = Of(k).propsOf(a);
                    // #1146: what the inspector picks from.
                    if (f.inspector) |ins| ins.add(r, @tagName(k), if (comptime @hasField(Props(k), "style_name")) p.style_name else "", a.text, a.path);
                    switch (k) {
                        .row, .column, .grid, .dialog => {
                            var kids = a.kids.items;
                            if (k == .grid) {
                                // In the order of their cells: Tab follows the layout.
                                kids = try f.arena.dupe(*Any, kids);
                                std.sort.insertion(*Any, kids, {}, struct {
                                    fn lt(_: void, x: *Any, y: *Any) bool {
                                        return x.cell[0] < y.cell[0] or (x.cell[0] == y.cell[0] and x.cell[1] < y.cell[1]);
                                    }
                                }.lt);
                            }
                            if (p.clip) try beginClip(f, r, 0);
                            defer if (p.clip) endClip(f);
                            for (kids) |kid| {
                                if (kid.kind == .dialog) continue; // built last
                                const kr = l.rect(kid.node);
                                // Cut along its main axis only: wider than a column, a child still shows (ellipsized).
                                const past = if (k == .row) kr.x < r.x or kr.x + kr.w > r.x + r.w else kr.y < r.y or kr.y + kr.h > r.y + r.h;
                                if (p.cut and past) continue;
                                try ui.build(l, kid);
                            }
                        },
                        .label => try w.label(f, r, a.text, optsOf(w.LabelOptions, p, 0)),
                        .button, .icon_button => {
                            const src = @src();
                            const o = optsOf(w.ButtonOptions, p, a.path);
                            const from = f.semantics.nodes.items.len;
                            const clicked = if (k == .button) try w.button(f, src, r, a.text, o) else try w.iconButton(f, src, r, a.icon.?, a.text, o);
                            // An icon alone: its name as a tooltip too.
                            if (k == .icon_button) try w.tooltip(f, @src(), r, a.text, .{ .key = a.path, .widget = f.id(src, a.path) });
                            if (p.badge) |b| _ = try w.badge(f, badgeRect(f, r), b, .{ .label = p.badge_label });
                            if (clicked) try ui.sendOn(a, 0, eventAt(f, from, .activate));
                        },
                        .checkbox, .@"switch" => {
                            const src = @src();
                            // Neither bound nor heard: a toggle would go nowhere.
                            if (a.flag == null and a.msgs[0] == null) return error.UnboundCheck;
                            var v = if (a.flag) |b| b.* else p.checked;
                            const o = optsOf(w.CheckOptions, p, a.path);
                            const from = f.semantics.nodes.items.len;
                            const changed = if (k == .checkbox) try w.checkbox(f, src, r, a.text, &v, o) else try w.toggle(f, src, r, a.text, &v, o);
                            if (a.flag) |b| b.* = v;
                            if (changed) try ui.sendOn(a, 0, eventAt(f, from, .activate));
                        },
                        .segmented => {
                            const from = f.semantics.nodes.items.len;
                            if (try w.segmented(f, @src(), r, a.labels, a.index.?, optsOf(w.SegmentedOptions, p, a.path)))
                                try ui.sendOn(a, 0, eventAt(f, from, .choose));
                        },
                        .text_field => if (comptime @hasField(App, "gpa")) {
                            const from = f.semantics.nodes.items.len;
                            const res = try w.textInput(f, @src(), r, ui.app.gpa, a.list.?, optsOf(w.TextInputOptions, p, a.path));
                            if (res.changed) try ui.sendOn(a, 0, eventAt(f, from, .edit));
                            if (res.submitted) try ui.sendOn(a, 1, eventAt(f, from, .submit));
                        },
                        .tabs => {
                            const src = @src();
                            const panel_id = f.id(src, a.path ^ 1);
                            var o = optsOf(w.TabsOptions, p, a.path);
                            if (a.kids.items.len > 0) o.panel = panel_id; // only a panel that's built
                            const from = f.semantics.nodes.items.len;
                            if (try w.tabs(f, src, l.rect(a.strip), a.labels, a.index.?, o))
                                try ui.sendOn(a, 0, eventAt(f, from, .choose));
                            if (a.kids.items.len == 0) return;
                            // The page laid out is the one chosen before the strip's input.
                            const page = for (a.kids.items) |kid| {
                                if (kid.node != .none) break kid;
                            } else return;
                            const shown = @min(a.index.?.*, a.labels.len -| 1);
                            // #1134: the pages not shown keep their widgets'
                            // state (scroll, selection) until shown again.
                            // A keyed page by its key, as its widgets' ids: a
                            // reorder keeps its state.
                            for (a.kids.items, 0..) |kid, i| if (kid != page) try f.retain(pageScope(a.path, if (keyOf(kid)) |pk| pk ^ (1 << 63) else i));
                            const at = std.mem.indexOfScalar(*Any, a.kids.items, page).?;
                            try f.beginRetained(pageScope(a.path, if (keyOf(page)) |pk| pk ^ (1 << 63) else at));
                            defer f.endRetained();
                            try f.beginNode(.{ .id = panel_id, .role = .tab_panel, .label = if (shown < a.labels.len) a.labels[shown] else "", .bounds = l.rect(page.node) });
                            defer f.endNode();
                            try ui.build(l, page);
                        },
                        .component => if (a.comp) |c| try c.build(c.ctx, ui, r, a.path),
                        .navigation_split => if (a.comp) |c| {
                            const was = ui.top_make;
                            const was_node = ui.split_node;
                            ui.top_make = a.row_fn;
                            ui.split_node = a;
                            defer ui.top_make = was;
                            defer ui.split_node = was_node;
                            try c.build(c.ctx, ui, r, a.path);
                        },
                        .navigation => if (a.comp) |c| {
                            const was = ui.top_make;
                            ui.top_make = a.row_fn;
                            defer ui.top_make = was;
                            try c.build(c.ctx, ui, r, a.path);
                        },
                        .custom => if (a.custom) |c| {
                            // Its widgets' ids under its own: one draw function, many nodes.
                            try f.pushId(f.id(@src(), a.path));
                            defer f.popId();
                            try c.draw(c.ctx, f, r);
                        },
                        .radio_group => {
                            const gid = f.id(@src(), a.path);
                            const from = f.semantics.nodes.items.len;
                            try f.beginFocusGroup(gid, .{ .role = .radio_group, .label = p.label, .orientation = .both });
                            const ch = w.controlHeight(f);
                            const gap = @round(f.theme.spacing.md * f.scale);
                            var x = r.x;
                            var changed = false;
                            for (a.labels, 0..) |t, i| {
                                const cw = (try w.checkContent(f, t, .checkbox)).max_width;
                                const at: Rect = if (p.horizontal) .{ .x = x, .y = r.y, .w = cw, .h = ch } else .{ .x = r.x, .y = r.y + @as(f32, @floatFromInt(i)) * ch, .w = r.w, .h = ch };
                                x += cw + gap;
                                if (try w.radio(f, @src(), at, t, a.index.?, i, .{ .key = a.path +% i, .style = p.style, .disabled = p.disabled })) changed = true;
                            }
                            f.endFocusGroup();
                            if (a.write_back) |back| back(a);
                            if (changed) try ui.sendOn(a, 0, eventAt(f, from, .choose));
                        },
                        .toggle_button => {
                            const src = @src();
                            if (a.flag == null and a.msgs[0] == null) return error.UnboundCheck;
                            var v = if (a.flag) |b| b.* else p.checked;
                            const from = f.semantics.nodes.items.len;
                            const changed = try w.toggleButton(f, src, r, a.text, &v, optsOf(w.ToggleOptions, p, a.path));
                            if (a.flag) |b| b.* = v;
                            if (p.badge) |b| _ = try w.badge(f, badgeRect(f, r), b, .{ .label = p.badge_label, .on_accent = v });
                            if (changed) try ui.sendOn(a, 0, eventAt(f, from, .activate));
                        },
                        .toggle_group => {
                            if (a.flags.?.len != a.labels.len) return error.TogglesWithoutValues;
                            const from = f.semantics.nodes.items.len;
                            if (try w.toggleGroup(f, @src(), r, a.labels, a.flags.?, optsOf(w.SegmentedOptions, p, a.path)))
                                try ui.sendOn(a, 0, eventAt(f, from, .activate));
                        },
                        .slider => {
                            const from = f.semantics.nodes.items.len;
                            if (try w.slider(f, @src(), r, a.text, a.real.?, p.min, p.max, optsOf(w.SliderOptions, p, a.path)))
                                try ui.sendOn(a, 0, eventAt(f, from, .any));
                        },
                        .number_field => {
                            const from = f.semantics.nodes.items.len;
                            if (try w.numberField(f, @src(), r, a.number.?, optsOf(w.NumberOptions, p, a.path)))
                                try ui.sendOn(a, 0, eventAt(f, from, .any));
                        },
                        .search_field => if (comptime @hasField(App, "gpa")) {
                            const from = f.semantics.nodes.items.len;
                            const res = try w.searchField(f, @src(), r, ui.app.gpa, a.list.?, optsOf(w.SearchFieldOptions, p, a.path));
                            if (res.changed) try ui.sendOn(a, 0, eventAt(f, from, .edit));
                            if (res.submitted) try ui.sendOn(a, 1, eventAt(f, from, .submit));
                        },
                        .progress => try w.progress(f, r, p.value, optsOf(w.ProgressOptions, p, 0)),
                        .progress_ring => try w.progressRing(f, r, p.value, optsOf(w.ProgressOptions, p, 0)),
                        .spinner => try w.spinner(f, r, optsOf(w.ProgressOptions, p, 0)),
                        .icon => try w.icon(f, r, a.icon.?, optsOf(w.IconOptions, p, 0)),
                        .separator => try w.separator(f, r, optsOf(w.SeparatorOptions, p, 0)),
                        .rich_label => {
                            const from = f.semantics.nodes.items.len;
                            const res = try w.richLabel(f, @src(), r, a.text, p.spans, optsOf(w.RichLabelOptions, p, a.path));
                            if (res.activated.len > 0) {
                                if (a.msgs[0] != null) {
                                    try ui.sendOn(a, 0, eventAt(f, from, .activate));
                                } else for (res.activated) |i| if (i < p.spans.len) if (p.spans[i].link) |uri| {
                                    // Not opened (no portal, not a web link): nothing to do but say so.
                                    _ = f.openUri(uri) catch |err| switch (err) {
                                        error.OutOfMemory => return err,
                                        else => std.log.scoped(.core).info("builder: a link didn't open: {t}", .{err}),
                                    };
                                };
                            }
                        },
                        .shortcut_label => try w.shortcutLabel(f, r, p.shortcuts, optsOf(w.ShortcutLabelOptions, p, 0)),
                        .time_label => try w.timeLabel(f, @src(), r, p.at, optsOf(w.TimeLabelOptions, p, a.path)),
                        .image => if (p.pixels.pixels.len > 0) try w.image(f, r, p.pixels, optsOf(w.ImageOptions, p, a.path)),
                        .picture => try drawPicture(f, r, mediaOf(f, p), p, a.path),
                        .image_view => switch (mediaOf(f, p)) {
                            .ready => |m| switch (m.value) {
                                .image => |img| _ = try w.imageView(f, @src(), r, .{ .still = .{ .pixels = img.pixels, .width = img.width, .height = img.height } }, optsOf(w.ImageViewOptions, p, a.path)),
                                .animation => |*an| _ = try w.imageView(f, @src(), r, .{ .animated = an }, optsOf(w.ImageViewOptions, p, a.path)),
                                .video => |*v| _ = try w.imageView(f, @src(), r, .{ .still = .{ .pixels = v.poster.pixels, .width = v.poster.width, .height = v.poster.height } }, optsOf(w.ImageViewOptions, p, a.path)),
                                else => try drawPicture(f, r, .{ .ready = m }, .{ .label = p.label }, a.path),
                            },
                            else => |st| try drawPicture(f, r, st, .{ .label = p.label }, a.path),
                        },
                        .pdf_view => if (comptime @hasField(App, "gpa")) switch (mediaOf(f, p)) {
                            .ready => |m| switch (m.value) {
                                .document => |*doc| {
                                    const view: *?w.PdfView = @ptrCast(@alignCast(a.bound.?));
                                    // Shared media: its pages read here or on `run`'s Io,
                                    // in turn (the document's lock, #741).
                                    // ponytail: a reload makes the view again, so its pages
                                    // show blank (a spinner each) until read anew; keeping the
                                    // old ones drawn until then needs two documents at once.
                                    const d: *@TypeOf(doc.*) = @constCast(doc);
                                    // A reload lands in the same place: told by its id,
                                    // kept with the view (so views sharing a binding agree).
                                    if (view.*) |*v| if (v.doc != d or v.source != m.id) {
                                        // Its pages this frame drew stay borrowed by the draw list.
                                        if (v.drawnIn(f.serial)) return error.PdfViewShared;
                                        const zoom = v.zoom;
                                        v.deinit();
                                        view.* = w.PdfView.init(ui.app.gpa, d);
                                        view.*.?.zoom = zoom;
                                    };
                                    if (view.* == null) view.* = w.PdfView.init(ui.app.gpa, d);
                                    view.*.?.source = m.id;
                                    _ = try w.pdfView(f, @src(), r, &view.*.?, optsOf(w.PdfViewOptions, p, a.path));
                                },
                                else => try drawPicture(f, r, .{ .ready = m }, .{ .label = p.label }, a.path),
                            },
                            else => |st| try drawPicture(f, r, st, .{ .label = p.label }, a.path),
                        },
                        .preview => if (comptime @hasField(App, "gpa")) {
                            const pv: *?w.Preview = @ptrCast(@alignCast(a.bound.?));
                            if (pv.* == null) pv.* = .init(ui.app.gpa);
                            _ = try w.preview(f, @src(), r, mediaOf(f, p), &pv.*.?, optsOf(w.PreviewOptions, p, a.path));
                        },
                        .media_player => if (comptime @hasField(App, "gpa")) {
                            const mp: *?w.MediaPlayer = @ptrCast(@alignCast(a.bound.?));
                            if (mp.* == null) mp.* = .init(ui.app.gpa, if (comptime @hasField(App, "audio")) ui.app.audio else null);
                            _ = try w.mediaPlayer(f, @src(), r, mediaOf(f, p), &mp.*.?, optsOf(w.MediaPlayerOptions, p, a.path));
                        },
                        .field => {
                            var fld = try w.beginField(f, @src(), r, a.text, optsOf(w.FieldOptions, p, a.path));
                            const was = ui.in_field;
                            ui.in_field = &fld;
                            defer ui.in_field = was;
                            try ui.build(l, a.kids.items[0]);
                            try fld.end();
                        },
                        .form_field, .form_label, .form_errors => try a.form.?(ui, a, r),
                        .scroll => {
                            const bar = @round(8 * f.scale);
                            const sid = f.id(@src(), a.path);
                            const sc = try f.state(Scroll, sid);
                            const content_h = try f.state(f32, .of(sid, @src(), 0));
                            const bounds: Scroll.Bounds = .{ .hit = r, .view = r, .content_w = r.w, .content_h = content_h.*, .step = 3 * w.controlHeight(f), .bar = bar };
                            try sc.update(f, sid, bounds);
                            try sc.begin(f, r);
                            content_h.* = try ui.buildRoom(a, a.kids.items, .{ .x = r.x, .y = r.y - @as(f32, @floatCast(sc.y)), .w = @max(0, r.w - bar), .h = 0 }, true);
                            try sc.end(f);
                            try sc.bars(f, sid, bounds, f.theme.scrollbar());
                        },
                        .panel => {
                            var o = optsOf(w.PanelOptions, p, 0);
                            o.title = a.text;
                            // A card (a style with a hover look) needs an id.
                            if (o.id == .none and o.style.states.hover != null) o.id = f.id(@src(), a.path);
                            const v = try w.beginPanel(f, r, o);
                            // Its inside failing: its node and style closed.
                            errdefer v.end();
                            // Within the box it drew (its style's radius, pushed).
                            if (p.clip) try beginClip(f, r, f.theme.radii.md * f.scale);
                            errdefer if (p.clip) endClip(f);
                            _ = try ui.buildRoom(a, a.kids.items, v.rect, false);
                            if (p.clip) endClip(f);
                            v.end();
                        },
                        .split => {
                            const from = f.semantics.nodes.items.len;
                            const was = a.real.?.*;
                            const panes = try w.split(f, @src(), r, p.dir, a.real.?, optsOf(w.SplitOptions, p, a.path));
                            for (a.kids.items, panes) |kid, pane| _ = try ui.buildRoom(a, &.{kid}, pane, false);
                            if (a.real.?.* != was) try ui.sendOn(a, 0, eventAt(f, from, .any));
                        },
                        .expander => {
                            const ch = w.controlHeight(f);
                            const was = a.flag.?.*;
                            const from = f.semantics.nodes.items.len;
                            // Its content's height at its width, open or not: it slides open to it.
                            const l2, const t2 = try ui.room(a, a.kids.items, .{ .x = 0, .y = 0, .w = r.w, .h = 1e6 }, false, true);
                            const e = try w.beginExpander(f, @src(), r, a.text, a.flag.?, .{ .key = a.path, .content_height = l2.rect(t2).h });
                            if (e.content) |c| _ = try ui.buildRoom(a, a.kids.items, .{ .x = c.x, .y = c.y, .w = c.w, .h = @max(c.h, r.h - ch) }, true);
                            try e.end();
                            if (a.flag.?.* != was) try ui.sendOn(a, 0, eventAt(f, from, .activate));
                        },
                        .view_stack => {
                            const src = @src();
                            const id = f.id(src, a.path);
                            const pages = try f.arena.alloc(w.ViewStackPage, a.labels.len);
                            for (pages, a.labels, 0..) |*pg, t, i| pg.* = .{ .name = try std.fmt.allocPrint(f.arena, "{d}", .{i}), .title = t };
                            const at = @min(a.index.?.*, pages.len -| 1);
                            var rest = r;
                            const from = f.semantics.nodes.items.len;
                            if (p.switcher) |kind| if (pages.len > 0) {
                                const ch = w.controlHeight(f);
                                var shown: []const u8 = pages[at].name;
                                if (try w.viewSwitcher(f, src, .{ .x = r.x, .y = r.y, .w = r.w, .h = ch }, pages, &shown, .{ .kind = kind, .stack = id })) {
                                    for (pages, 0..) |pg, i| if (std.mem.eql(u8, pg.name, shown)) {
                                        a.index.?.* = i;
                                    };
                                    try ui.sendOn(a, 0, eventAt(f, from, .choose));
                                }
                                rest = .{ .x = r.x, .y = r.y + ch, .w = r.w, .h = @max(0, r.h - ch) };
                            };
                            if (pages.len == 0) return;
                            var vs = try w.beginViewStack(f, id, rest, pages, pages[@min(a.index.?.*, pages.len - 1)].name, .{ .transition = p.transition });
                            while (try vs.next()) |b| {
                                const i = std.fmt.parseInt(usize, b.name, 10) catch continue;
                                _ = try ui.buildRoom(a, a.kids.items[i..][0..1], b.rect, false);
                            }
                            try vs.end();
                        },
                        .info_bar => {
                            const res = try w.infoBar(f, comptime infoSrc(), r, a.text, a.flag.?, optsOf(w.InfoBarOptions, p, a.path));
                            if (res.closed) try ui.sendOn(a, 0, escapeAt(f));
                        },
                        .status_bar => try w.statusBar(f, r, p.left, p.right),
                        .preferences_group => {
                            var g = try w.beginPreferencesGroup(f, @src(), r, a.text, p.description, .{ .key = a.path });
                            var count = std.EnumArray(Kind, usize).initFill(0);
                            for (a.kids.items) |kid| {
                                const n = count.get(kid.kind);
                                count.set(kid.kind, n + 1);
                                kid.path = childPath(a.path, keyOf(kid), kid.kind, n);
                                try ui.buildRow(&g, kid);
                            }
                            _ = try g.end();
                        },
                        .action_row, .switch_row, .combo_row, .entry_row, .spin_row, .button_row => return error.RowOutsideGroup,
                        .list => {
                            const from = f.semantics.nodes.items.len;
                            var lst = try w.beginList(f, @src(), r, a.count, a.index.?, optsOf(w.ListOptions, p, a.path));
                            // A row that fails ends the list first: none left open.
                            ui.listRows(a, &lst) catch |e| {
                                _ = lst.end() catch {};
                                return e;
                            };
                            const res = try lst.end();
                            if (res.changed) try ui.sendOn(a, 0, eventAt(f, from, .choose));
                            if (res.activated) |i| if (a.at_msg) |m| try ui.send(m(i), eventAt(f, from, .submit));
                            if (res.moved) |mv| if (a.move_msg) |m| try ui.send(m(mv), eventAt(f, from, .choose));
                        },
                        .table => {
                            const from = f.semantics.nodes.items.len;
                            var tbl = try w.beginTable(f, @src(), r, a.columns, a.count, @ptrCast(@alignCast(a.bound.?)), @ptrCast(@alignCast(a.bound2.?)), optsOf(w.TableOptions, p, a.path));
                            ui.tableRows(a, &tbl) catch |e| {
                                _ = tbl.end() catch {};
                                return e;
                            };
                            const res = try tbl.end();
                            if (res.changed) try ui.sendOn(a, 0, eventAt(f, from, .choose));
                            if (res.sorted) try ui.sendOn(a, 1, eventAt(f, from, .activate));
                            if (res.activated) |i| if (a.at_msg) |m| try ui.send(m(i), eventAt(f, from, .submit));
                        },
                        .tab_bar => {
                            const from = f.semantics.nodes.items.len;
                            var o = optsOf(w.TabsOptions, p, a.path);
                            o.closable = p.closable;
                            o.reorder = p.reorder;
                            const res = try w.tabBar(f, @src(), r, a.labels, a.index.?, o);
                            if (res.changed) try ui.sendOn(a, 0, eventAt(f, from, .choose));
                            if (a.at_msg) |m| for (res.closed) |i| try ui.send(m(i), eventAt(f, from, .any));
                            if (res.moved) |mv| if (a.move_msg) |m| try ui.send(m(mv), eventAt(f, from, .any));
                        },
                        .dock => {
                            var o = optsOf(w.DockOptions, p, a.path);
                            var sc: StripCtx = .{ .ui = ui, .a = a };
                            if (a.strip_fn != null) o.strip_actions = .{ .ctx = &sc, .build = StripCtx.build };
                            var v = try w.beginDock(f, @src(), r, @ptrCast(@alignCast(a.bound.?)), o);
                            // A panel that fails ends the dock first: none left
                            // open, no more strip actions asked for.
                            ui.dockPanels(a, &v) catch |e| {
                                v.actions = null;
                                v.end() catch {};
                                return e;
                            };
                            try v.end();
                        },
                        .dock_layout => {
                            const lay: *w.DockLayout = @ptrCast(@alignCast(a.bound.?));
                            // The panel detached `update` last heard of:
                            // one set since (a command or a tab let go
                            // outside), a second while the first is
                            // still set too, is heard once. Cleared by
                            // the app, the next is new, the same panel
                            // too. A frame that fails drops its
                            // messages: heard the next (`Sent.ack`).
                            const heard = try f.state(?u16, f.id(@src(), a.path));
                            if (lay.detached == null) heard.* = null;
                            var v = try w.beginDockLayout(f, @src(), r, lay, itemsAt(w.DockPanel, a), optsOf(w.DockLayoutOptions, p, a.path));
                            ui.layoutPanels(a, &v) catch |e| {
                                v.end() catch {};
                                return e;
                            };
                            try v.end();
                            if (lay.detached != heard.*) if (lay.detached) |d| if (a.at_msg) |m|
                                try ui.sent.append(f.arena, .{ .at = f.events.len, .msg = m(d), .ack = .{ .heard = heard, .value = d } });
                        },
                        .toolbar => try w.toolbar(f, @src(), r, itemsAt(w.ToolbarItem, a), optsOf(w.ToolbarOptions, p, a.path)),
                        .menu_bar => {
                            var at = r;
                            if (hiddenBar(p)) at.h = w.controlHeight(f);
                            _ = try w.menuBar(f, @src(), at, itemsAt(w.Menu, a), optsOf(w.MenuOptions, p, a.path));
                        },
                        .menu_button => _ = try w.menuButton(f, @src(), r, a.text, itemsAt(w.MenuItem, a), optsOf(w.MenuButtonOptions, p, a.path)),
                        .split_button => {
                            const from = f.semantics.nodes.items.len;
                            const res = try w.splitButton(f, @src(), r, a.text, itemsAt(w.MenuItem, a), optsOf(w.MenuButtonOptions, p, a.path));
                            if (res.pressed) try ui.sendOn(a, 0, eventAt(f, from, .activate));
                        },
                        .context_menu => {
                            if (p.clip) try beginClip(f, r, 0);
                            defer if (p.clip) endClip(f);
                            for (a.kids.items) |kid| {
                                if (kid.kind == .dialog) continue; // built last
                                try ui.build(l, kid);
                            }
                            _ = try w.contextMenu(f, @src(), r, itemsAt(w.MenuItem, a), optsOf(w.MenuOptions, p, a.path));
                        },
                        .palette => if (comptime @hasField(App, "gpa")) {
                            _ = try w.palette(f, @src(), a.flag.?, ui.app.gpa, a.list.?, itemsAt(w.PaletteItem, a), .{ .key = a.path, .label = p.label, .placeholder = p.placeholder, .width = p.palette_width, .rows = p.rows });
                        },
                        .toasts => _ = try w.toasts(f, @src(), @ptrCast(@alignCast(a.bound.?))),
                        .shortcuts_dialog => if (comptime @hasField(App, "gpa")) {
                            try w.shortcutsDialog(f, @src(), a.flag.?, ui.app.gpa, a.list.?, itemsAt(w.ShortcutsSection, a), optsOf(w.ShortcutsDialogOptions, p, a.path));
                        },
                        .about_dialog => {
                            const res = try w.aboutDialog(f, @src(), a.flag.?, @as(*const w.About, @ptrCast(@alignCast(a.items.?))).*, .{ .key = a.path });
                            if (res.website) try ui.sendOn(a, 0, f.events.len);
                        },
                        .preferences_dialog => if (comptime @hasField(App, "gpa")) {
                            const pages = itemsAt(w.PreferencesPage, a);
                            if (try w.beginPreferencesDialog(f, @src(), a.flag.?, ui.app.gpa, @ptrCast(@alignCast(a.bound.?)), pages, .{ .key = a.path })) |dlg| {
                                var d = dlg;
                                while (try d.next()) |b| {
                                    for (pages, 0..) |pg, i| if (std.mem.eql(u8, pg.name, b.name) and i < a.kids.items.len) {
                                        _ = try ui.buildRoom(a, a.kids.items[i..][0..1], b.rect, false);
                                    };
                                }
                                try d.end();
                            }
                        },
                        .combobox => if (comptime @hasField(App, "gpa")) {
                            const from = f.semantics.nodes.items.len;
                            if ((try w.combobox(f, @src(), r, ui.app.gpa, a.list.?, a.labels, optsOf(w.ComboboxOptions, p, a.path))).changed)
                                try ui.sendOn(a, 0, eventAt(f, from, .any));
                        },
                        .multi_select => if (comptime @hasField(App, "gpa")) {
                            const from = f.semantics.nodes.items.len;
                            const picked: *std.ArrayList(std.ArrayList(u8)) = @ptrCast(@alignCast(a.bound.?));
                            if ((try w.multiSelect(f, @src(), r, ui.app.gpa, picked, a.list.?, a.labels, optsOf(w.ComboboxOptions, p, a.path))).changed)
                                try ui.sendOn(a, 0, eventAt(f, from, .any));
                        },
                        .dropdown => {
                            const from = f.semantics.nodes.items.len;
                            if (try w.dropdown(f, @src(), r, a.labels, a.index.?, optsOf(w.MenuOptions, p, a.path)))
                                try ui.sendOn(a, 0, eventAt(f, from, .any));
                        },
                        .date_field => {
                            const from = f.semantics.nodes.items.len;
                            var o = optsOf(w.DateOptions, p, a.path);
                            o.field = ui.in_field;
                            if ((try w.dateField(f, @src(), r, @ptrCast(@alignCast(a.bound.?)), o)).changed)
                                try ui.sendOn(a, 0, eventAt(f, from, .any));
                        },
                        .time_field => {
                            const from = f.semantics.nodes.items.len;
                            if (try w.timeField(f, @src(), r, @ptrCast(@alignCast(a.bound.?)), optsOf(w.TimeOptions, p, a.path)))
                                try ui.sendOn(a, 0, eventAt(f, from, .any));
                        },
                        .calendar => {
                            const from = f.semantics.nodes.items.len;
                            if ((try w.calendar(f, @src(), r, @ptrCast(@alignCast(a.bound.?)), optsOf(w.DateOptions, p, a.path))).changed)
                                try ui.sendOn(a, 0, eventAt(f, from, .any));
                        },
                        .color_button, .color_picker => {
                            const from = f.semantics.nodes.items.len;
                            const v: *Color = @ptrCast(@alignCast(a.bound.?));
                            const o = optsOf(w.ColorPickerOptions, p, a.path);
                            const res = if (k == .color_button) try w.colorButton(f, @src(), r, v, o) else try w.colorPicker(f, @src(), r, v, o);
                            if (res.changed) try ui.sendOn(a, 0, eventAt(f, from, .any));
                        },
                        .text_area => if (comptime @hasField(App, "gpa")) {
                            const from = f.semantics.nodes.items.len;
                            var o = optsOf(w.TextAreaOptions, p, a.path);
                            if (a.bound) |h| o.history = @ptrCast(@alignCast(h));
                            const res = try w.textArea(f, @src(), r, ui.app.gpa, a.list.?, o);
                            if (res.changed) try ui.sendOn(a, 0, eventAt(f, from, .edit));
                            if (res.submitted) try ui.sendOn(a, 1, eventAt(f, from, .submit));
                        },
                    }
                },
            }
        }

        /// A dialog: its content laid out at its fit height, then built
        /// in the dialog's room, over the rest.
        fn buildDialog(ui: *Self, a: *Any) !void {
            const f = ui.f;
            const s = f.scale;
            const p = Of(.dialog).propsOf(a);
            const was = a.flag.?.*;
            const src = @src();
            if (!was) {
                // Closed: nothing to measure; built so the focus goes back.
                if (try w.beginDialog(f, src, a.flag.?, 0, 0, .{ .key = a.path })) |dlg| try dlg.end();
                return;
            }
            const width = @min(f.client.w, if (p.width.kind == .fixed) @round(p.width.value * s) else @round(400 * s));
            const pad = @round(f.theme.spacing.lg * s);
            const title_h = if (a.text.len > 0) w.controlHeight(f) + @round(f.theme.spacing.sm * s) else 0;
            var fit: layout.Layout = .init(f.arena);
            fit.direction = f.direction;
            const saved = p.*;
            p.width = .grow;
            p.height = .fit;
            try ui.place(&fit, a, .none, a.path, .{});
            timedSolve(f, &fit, .{ .x = 0, .y = 0, .w = @max(0, width - 2 * pad), .h = 1e6 });
            const height = if (saved.height.kind == .fixed) saved.height.value * s else fit.rect(a.node).h + 2 * pad + title_h;
            if (try w.beginDialog(f, src, a.flag.?, width, @round(height), .{ .key = a.path, .title = a.text, .label = p.label })) |dlg| {
                var l: layout.Layout = .init(f.arena);
                l.direction = f.direction;
                p.height = .grow;
                try ui.place(&l, a, .none, a.path, .{});
                timedSolve(f, &l, dlg.rect);
                try ui.build(&l, a);
                p.* = saved;
                try dlg.end();
            }
            p.* = saved;
            if (was and !a.flag.?.*) try ui.sendOn(a, 0, escapeAt(f));
        }
    };
}

/// Runs `screen` for `app`, lays its tree out in `f.client`, builds its
/// widgets, then sends the frame's messages to `App.update` in the order
/// of the events behind them. Returns the first error.
pub fn render(f: *Frame, app: anytype, comptime screen: fn (*const @TypeOf(app.*), *Ui(@TypeOf(app.*))) void) !void {
    return renderWith(f, app, {}, struct {
        fn call(_: void, a: *const @TypeOf(app.*), ui: *Ui(@TypeOf(app.*))) void {
            screen(a, ui);
        }
    }.call);
}

/// `render` with a context `screen` is called with first: a screen read
/// from a file (`show`).
pub fn renderWith(f: *Frame, app: anytype, ctx: anytype, comptime screen: fn (@TypeOf(ctx), *const @TypeOf(app.*), *Ui(@TypeOf(app.*))) void) !void {
    var origin: Origin = .screen;
    return renderFrom(f, app, ctx, screen, &origin);
}

/// Where an error `renderFrom` returned came from: the screen (its tree,
/// out of memory building it) or `App.update`.
pub const Origin = enum { screen, update };

/// `renderWith`, setting `origin` to `.update` when the error it returns
/// is `App.update`'s (`builder.Live` puts the last good screen back only
/// for the screen's own).
pub fn renderFrom(f: *Frame, app: anytype, ctx: anytype, comptime screen: fn (@TypeOf(ctx), *const @TypeOf(app.*), *Ui(@TypeOf(app.*))) void, origin: *Origin) !void {
    const App = @TypeOf(app.*);
    var ui: Ui(App) = .{ .f = f, .app = app };
    // zui draws only what's built: the window's background first.
    try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });
    screen(ctx, app, &ui);
    if (ui.failed) |e| return e;
    const top = ui.top orelse return;
    try ui.collect(top, false);
    var l: layout.Layout = .init(f.arena);
    l.direction = f.direction;
    try ui.place(&l, top, .none, root_path, .{});
    timedSolve(f, &l, f.client);
    // A measurement that failed in the solve (out of memory) is kept.
    if (ui.failed) |e| return e;
    try ui.build(&l, top);
    for (ui.dialogs.items) |d| try ui.buildDialog(d);
    if (ui.failed) |e| return e;
    if (comptime Ui(App).sends and @typeInfo(App.Msg) == .@"union" and @hasField(App.Msg, "action")) if (ui.heard.items.len > 0) {
        // After the widgets: the actions they fired, and shortcuts.
        // A shortcut at its key's place among the frame's events; what
        // fired without one (a toolbar, a menu) after them.
        for (try @import("../core/action.zig").dispatchAt(f, ui.heard.items)) |t|
            try ui.sent.append(f.arena, .{ .at = t.event orelse f.events.len, .msg = .{ .action = ui.heard.items[t.action].name }, .from_action = true });
    };
    if (comptime Ui(App).sends) {
        // In the order of the events behind them; a frame's own order
        // (the tree's) where they share one.
        std.sort.insertion(Ui(App).Sent, ui.sent.items, {}, struct {
            fn lt(_: void, a: Ui(App).Sent, b: Ui(App).Sent) bool {
                return a.at < b.at;
            }
        }.lt);
        const U = @typeInfo(@TypeOf(App.update)).@"fn";
        const R = U.return_type.?;
        for (ui.sent.items) |m| {
            // The debug server hears its tag (#943), never its payload;
            // an action once, as dispatchAt noted it.
            if (f.debug) |d| if (!m.from_action) d.note(.{
                .message = .{
                    .window = @backingInt(f.window_id),
                    .tag = switch (@typeInfo(App.Msg)) {
                        .@"enum" => @tagName(m.msg),
                        // An untagged union has no tag to name.
                        .@"union" => |u| if (u.tag_type != null) @tagName(m.msg) else @typeName(App.Msg),
                        else => @typeName(App.Msg),
                    },
                },
            });
            // `update(app, f, msg)`: the frame too, for what acts on it
            // (a form's `next` and `submit`, focus, the clipboard).
            const r = if (comptime U.param_types.len == 3) App.update(app, f, m.msg) else App.update(app, m.msg);
            if (@typeInfo(R) == .error_union) r catch |e| {
                origin.* = .update;
                return e;
            };
            if (m.ack) |k| k.heard.* = k.value;
        }
    }
}

const root_path: u64 = 0x7a75692d62756c64; // "zui-buld"
const zero_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

/// A child's path: its parent's and its key, else its kind and its
/// place among its parent's children of that kind.
fn childPath(parent: u64, key: ?u64, kind: Kind, index: usize) u64 {
    const parts: [3]u64 = if (key) |k| .{ 1, k, 0 } else .{ 0, @backingInt(kind), index };
    return std.hash.Wyhash.hash(parent, std.mem.asBytes(&parts));
}

/// #1134: the scope a page's state is kept under (`Frame.retain`).
fn pageScope(parent: u64, index: usize) u64 {
    return std.hash.Wyhash.hash(parent ^ 0x7061676573636f70, std.mem.asBytes(&index)) | 1;
}

/// A dock's panel's path: by its id, wherever it's docked.
fn panelPath(dock: u64, id: []const u8) u64 {
    return childPath(childPath(dock, null, .dock, 1), std.hash.Wyhash.hash(0, id), .dock, 0);
}

/// The paths of a frame's shown panels: by id, an id shown twice by its
/// index the second time, so two panels never share their widgets.
const PanelPaths = struct {
    paths: [@import("../widgets/dock_layout.zig").max_nodes]u64 = undefined,
    n: usize = 0,

    fn of(pp: *PanelPaths, dock: u64, id: []const u8, index: usize) u64 {
        var path = panelPath(dock, id);
        if (std.mem.indexOfScalar(u64, pp.paths[0..pp.n], path) != null)
            path = childPath(childPath(dock, null, .dock, 2), index, .dock, 0);
        if (pp.n < pp.paths.len) {
            pp.paths[pp.n] = path;
            pp.n += 1;
        }
        return path;
    }
};

fn scaled(sz: layout.Size, s: f32) layout.Size {
    var o = sz;
    if (o.kind == .fixed) o.value = @round(o.value * s);
    if (o.min) |m| o.min = @round(m * s);
    if (std.math.isFinite(o.max)) o.max = @round(o.max * s);
    return o;
}

fn scaledTracks(arena: std.mem.Allocator, given: []const layout.Track, n: usize, s: f32) ![]layout.Track {
    const out = try arena.alloc(layout.Track, @max(given.len, n));
    for (out, 0..) |*t, k| {
        t.* = if (k < given.len) given[k] else .fit;
        if (t.kind == .fixed) t.value = @round(t.value * s);
        t.min = @round(t.min * s);
        if (std.math.isFinite(t.max)) t.max = @round(t.max * s);
    }
    return out;
}

/// `O` (a widget's Options) from `p`'s fields of the same names.
/// Whether a node's props hide it as a menu bar does (#1043).
fn hiddenBar(p: anytype) bool {
    const T = @typeInfo(@TypeOf(p)).pointer.child;
    return if (comptime @hasField(T, "hidden")) p.hidden else false;
}

fn optsOf(comptime O: type, p: anytype, key: u64) O {
    var o: O = .{};
    inline for (@typeInfo(O).@"struct".field_names) |n| {
        if (comptime @hasField(@TypeOf(p.*), n) and !std.mem.eql(u8, n, "key")) @field(o, n) = @field(p.*, n);
    }
    if (@hasField(O, "key")) o.key = key;
    return o;
}

/// What kind of event a widget's message comes from: a button's or
/// check's activation, a choice moved by keys, a text field's edit or
/// its Enter, any key (a slider's, a number field's).
const Act = enum { activate, choose, edit, submit, any };

/// The frame's event behind something a widget did: the first key,
/// text or paste sent to one of the nodes it described (from node
/// `from` on: a segmented control's segments, a strip's tabs) that
/// could have done it (`acts`), else the frame's last left release (a
/// click; one a frame, #534), else after them all.
fn eventAt(f: *const Frame, from: usize, act: Act) usize {
    if (f.targets.len == f.events.len) for (f.events, f.targets, 0..) |e, t, k| {
        if (t == .none or !acts(e, act)) continue;
        for (f.semantics.nodes.items[from..]) |n| if (n.id == t) return k;
    };
    var last: ?usize = null;
    for (f.events, 0..) |e, k| {
        if (e == .pointer_button and e.pointer_button.button == .left and !e.pointer_button.pressed) last = k;
    }
    return last orelse f.events.len;
}

/// Whether `e`, sent to a widget, is what could have made it send a
/// message of `act`: a key going down that does that, or text.
fn acts(e: @import("../platform/event.zig").Event, act: Act) bool {
    return switch (e) {
        .key => |key| key.pressed and (act == .any or switch (key.sym) {
            .enter => act != .edit,
            .space => act == .activate or act == .choose,
            .left, .right, .up, .down, .home, .end, .page_up, .page_down => act == .choose,
            .tab, .escape => false,
            else => act == .edit,
        }),
        .text, .paste => act == .edit or act == .any,
        else => false,
    };
}

/// A picture's media this frame: what the app gave, else its asset.
fn mediaOf(f: *Frame, p: anytype) Asset {
    if (p.media) |m| return .{ .ready = m };
    if (p.src.len > 0) return f.assetAt(p.src);
    return f.asset(p.asset);
}

/// Media's size in logical pixels: a PDF's by its page.
fn mediaSize(m: *const Media, page: usize) Media.Size {
    if (m.value == .document) {
        const doc = &m.value.document;
        if (page >= doc.pageCount()) return .{ .w = 0, .h = 0 };
        const sz = doc.pageSize(page);
        return .{ .w = sz.w, .h = sz.h };
    }
    return m.size();
}

/// A picture as #882 draws it, `st` its media's state.
fn drawPicture(f: *Frame, r: Rect, st: Asset, p: anytype, path: u64) !void {
    const P = switch (@typeInfo(@TypeOf(p))) {
        .pointer => |pi| pi.child,
        else => @TypeOf(p),
    };
    const label_: []const u8 = p.label;
    switch (st) {
        .loading => try f.describe(.{ .role = .image, .label = label_, .bounds = r, .busy = true }),
        .failed => |fl| {
            const fallback: ?Icon = if (@hasField(P, "fallback")) p.fallback else null;
            if (fallback) |ic| try w.icon(f, r, ic, .{});
            try f.describe(.{ .role = .image, .label = label_, .bounds = r });
            f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = try std.fmt.allocPrint(f.arena, "{f}", .{fl});
        },
        .ready => |m| {
            const fit: w.Fit = if (@hasField(P, "fit")) p.fit else .contain;
            const opts: w.ImageOptions = .{ .fit = fit, .label = label_, .key = path, .filter = if (@hasField(P, "filter")) p.filter else .linear, .radius = if (@hasField(P, "radius")) p.radius else 0 };
            switch (m.value) {
                .image => |img| try w.image(f, r, .{ .pixels = img.pixels, .width = img.width, .height = img.height }, opts),
                .animation => |*an| try w.animation(f, @src(), r, an, opts),
                // #982: a video's poster, its first frame.
                .video => |*v| try w.image(f, r, .{ .pixels = v.poster.pixels, .width = v.poster.width, .height = v.poster.height }, opts),
                // A sound isn't a picture: nothing drawn, named if labelled (#815).
                .sound => if (label_.len > 0) try f.describe(.{ .role = .image, .label = label_, .bounds = r }),
                .vector, .document => {
                    const page: usize = if (@hasField(P, "page")) p.page else 0;
                    const size = mediaSize(m, page);
                    const to = w.fitImage(r, size.w, size.h, fit);
                    if (fit == .cover) try f.draw(.{ .push_clip = r });
                    switch (m.value) {
                        .vector => |*doc| try doc.draw(to, f),
                        .document => |*doc| draw: {
                            // ponytail: a PDF page is read every frame it's drawn;
                            // `pdfView` keeps the pages it shows.
                            var pg = @constCast(doc).page(f.arena, page) catch |err| switch (err) {
                                error.OutOfMemory => return err,
                                else => break :draw,
                            };
                            // Never freed here: the draw list borrows its paths
                            // until the frame is rendered; the frame's arena
                            // holds it.
                            try pg.draw(to, f);
                        },
                        else => unreachable,
                    }
                    if (fit == .cover) try f.draw(.pop_clip);
                    if (label_.len > 0) try f.describe(.{ .role = .image, .label = label_, .bounds = r });
                },
            }
        },
    }
}

fn infoSrc() std.builtin.SourceLocation {
    return @src();
}

/// Where a badge goes over a button: inside its end by a small step.
fn badgeRect(f: *const Frame, r: Rect) Rect {
    return .{ .x = r.x, .y = r.y, .w = r.w - @round(f.theme.spacing.sm * f.scale), .h = r.h };
}

fn escapeAt(f: *const Frame) usize {
    for (f.events, 0..) |e, k| if (e == .key and e.key.pressed and e.key.sym == .escape) return k;
    return f.events.len;
}

const testing = std.testing;
const t_ui = @import("../widgets/test_ui.zig");

fn nodeOf(f: *const Frame, role: @import("../core/semantics.zig").Role, label_: []const u8) ?@import("../core/semantics.zig").Node {
    for (f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, label_)) return n;
    return null;
}

fn center(r: Rect) [2]f32 {
    return .{ r.x + r.w / 2, r.y + r.h / 2 };
}

const Counter = struct {
    clicks: u32 = 0,
    pub const Msg = enum { clicked };
    pub fn update(app: *Counter, msg: Msg) void {
        switch (msg) {
            .clicked => app.clicks += 1,
        }
    }
    fn screen(app: *const Counter, ui: *Ui(Counter)) void {
        _ = ui.root().set(.padding, .all(.xl)).set(.gap, .xl).set(.cross_align, .start).mount(.{
            ui.label(ui.fmt("Clicked {d} times.", .{app.clicks})).set(.role, .title),
            ui.button("Click me").set(.kind, .primary).on(.click, .clicked),
        });
    }
};

test "builder: a label over a button in a padded column, each its content's size; a click sends its message" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Counter = .{};
    for ([_]f32{ 1, 2 }) |s| {
        var f = try t.frame(400 * s, 200 * s, s);
        try render(&f, &app, Counter.screen);
        const lbl = nodeOf(&f, .heading, "Clicked 0 times.") orelse return error.NoLabel;
        const btn = nodeOf(&f, .button, "Click me") orelse return error.NoButton;
        const pad = 16 * s;
        try testing.expectEqual(pad, lbl.bounds.x);
        try testing.expectEqual(pad, lbl.bounds.y);
        try testing.expectEqual(lbl.bounds.y + lbl.bounds.h + pad, btn.bounds.y);
        try testing.expectEqual((try w.buttonContent(&f, "Click me")).max_width, btn.bounds.w);
        // the background first
        try testing.expectEqual(f.theme.colors.background, t_ui.first(&f, .rect).?.color);
    }
    var f = try t.frame(400, 200, 1);
    try render(&f, &app, Counter.screen);
    const c = center((nodeOf(&f, .button, "Click me") orelse return error.NoButton).bounds);
    t_ui.click(&t.ui, c[0], c[1]);
    f = try t.frame(400, 200, 1);
    try render(&f, &app, Counter.screen);
    try testing.expectEqual(1, app.clicks);
    f = try t.frame(400, 200, 1);
    try render(&f, &app, Counter.screen);
    _ = nodeOf(&f, .heading, "Clicked 1 times.") orelse return error.NoLabel;
}

test "#1046: a label's role makes it a heading, its level set or the role's" {
    const App = struct {
        pub const Msg = enum { none };
        pub fn update(_: *@This(), _: Msg) void {}
        fn screen(_: *const @This(), ui: *Ui(@This())) void {
            _ = ui.root().mount(.{
                ui.label("Tasks").set(.role, .title),
                ui.label("Network").set(.role, .heading).set(.level, 3),
            });
        }
    };
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: App = .{};
    var f = try t.frame(400, 200, 1);
    try render(&f, &app, App.screen);
    try testing.expectEqual(1, (nodeOf(&f, .heading, "Tasks") orelse return error.NoHeading).level);
    try testing.expectEqual(3, (nodeOf(&f, .heading, "Network") orelse return error.NoHeading).level);
}

test "#1119: an app with no messages yet (an empty enum or union Msg) builds, draws and takes input" {
    inline for (.{ enum {}, union(enum) {} }) |M| {
        const App = struct {
            pub const Msg = M;
            pub fn update(_: *@This(), msg: Msg) void {
                switch (msg) {}
            }
            fn screen(_: *const @This(), ui: *Ui(@This())) void {
                _ = ui.root().mount(.{ ui.label("melocal").set(.role, .title), ui.button("Nothing yet") });
            }
        };
        var t: t_ui.TestUi = undefined;
        try t.init();
        defer t.deinit();
        var app: App = .{};
        var f = try t.frame(400, 200, 1);
        try render(&f, &app, App.screen);
        const c = center((nodeOf(&f, .button, "Nothing yet") orelse return error.NoButton).bounds);
        t_ui.click(&t.ui, c[0], c[1]);
        f = try t.frame(400, 200, 1);
        try render(&f, &app, App.screen);
        _ = nodeOf(&f, .heading, "melocal") orelse return error.NoLabel;
    }
}

test "#1024: a builder screen drawn off any window into a bitmap of its own, at 2x, and encoded as PNG" {
    var ui = Ui_.init(testing.allocator);
    defer ui.deinit();
    var sans: @import("../font/sans.zig").Sans = undefined;
    try sans.init(&ui);
    var app: Counter = .{};
    var f = try ui.begin(200, 100, 2);
    try render(&f, &app, Counter.screen);
    const b = try ui.toBitmap(&f, testing.allocator);
    defer testing.allocator.free(b.pixels);
    try testing.expectEqual(@as(i32, 200), b.width);
    try testing.expectEqual(@import("../render/Bitmap.zig").pack(ui.theme.colors.background), b.pixels[0]);
    const bytes = try @import("../render/png.zig").encode(testing.allocator, b);
    defer testing.allocator.free(bytes);
    const back = try @import("../media/png.zig").decode(testing.allocator, bytes, .{});
    defer back.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 200), back.width);
    // Something drawn on it: the label and the button.
    var differs = false;
    for (b.pixels) |px| differs = differs or px != b.pixels[0];
    try testing.expect(differs);
}

test "#943: the debug server hears each message's tag" {
    const Server = @import("../debug/Server.zig");
    var buf: [8 << 10]u8 = undefined;
    var server: Server = .{ .gpa = testing.allocator, .path = undefined, .event_ring = .init(&buf) };
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.debug = &server;
    var app: Counter = .{};
    var f = try t.frame(400, 200, 1);
    try render(&f, &app, Counter.screen);
    const c = center((nodeOf(&f, .button, "Click me") orelse return error.NoButton).bounds);
    t_ui.click(&t.ui, c[0], c[1]);
    f = try t.frame(400, 200, 1);
    try render(&f, &app, Counter.screen);
    try testing.expectEqual(1, app.clicks);
    var out: [8 << 10]u8 = undefined;
    var rd = server.event_ring.read(.{}, &out);
    var heard: usize = 0;
    while (rd.record()) |r| if (std.mem.eql(u8, r.scope, "message")) {
        try testing.expect(std.mem.indexOf(u8, r.text, "\"tag\":\"clicked\"") != null);
        heard += 1;
    };
    try testing.expectEqual(1, heard);
}

const Untagged = struct {
    clicks: u32 = 0,
    pub const Msg = union { clicked: u32 };
    pub fn update(app: *Untagged, msg: Msg) void {
        app.clicks += msg.clicked;
    }
    fn screen(_: *const Untagged, ui: *Ui(Untagged)) void {
        _ = ui.root().mount(.{ui.button("Click me").on(.click, Msg{ .clicked = 1 })});
    }
};

test "#943 review: an untagged union's message heard by its type's name" {
    const Server = @import("../debug/Server.zig");
    var buf: [8 << 10]u8 = undefined;
    var server: Server = .{ .gpa = testing.allocator, .path = undefined, .event_ring = .init(&buf) };
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.debug = &server;
    var app: Untagged = .{};
    var f = try t.frame(400, 200, 1);
    try render(&f, &app, Untagged.screen);
    const c = center((nodeOf(&f, .button, "Click me") orelse return error.NoButton).bounds);
    t_ui.click(&t.ui, c[0], c[1]);
    f = try t.frame(400, 200, 1);
    try render(&f, &app, Untagged.screen);
    try testing.expectEqual(1, app.clicks);
    var out: [8 << 10]u8 = undefined;
    var rd = server.event_ring.read(.{}, &out);
    var heard: usize = 0;
    while (rd.record()) |r| if (std.mem.eql(u8, r.scope, "message")) {
        try testing.expect(std.mem.indexOf(u8, r.text, "Untagged.Msg") != null);
        heard += 1;
    };
    try testing.expectEqual(1, heard);
}

const Props_ = struct {
    fn screen(_: *const Props_, ui: *Ui(Props_)) void {
        _ = ui.root().mount(.{
            ui.row().set(.padding, .{ .left = .px(10), .top = .px(6) }).set(.gap, .px(4)).set(.main_align, .end).set(.width, .fixed(300)).mount(.{
                ui.button("A").set(.width, .fixed(50)).set(.height, .fixed(20)),
                ui.button("B").set(.width, .fixed(50)).set(.height, .fixed(20)),
            }),
            ui.grid().set(.columns, &.{ .fixed(60), .fr(1) }).set(.gap, .md).set(.row_gap, .sm).set(.width, .fixed(300)).mount(.{
                ui.button("C").set(.height, .fixed(20)),
                ui.button("D").set(.height, .fixed(20)),
                ui.button("E").set(.height, .fixed(20)).set(.column_span, 2),
                ui.button("F").set(.height, .fixed(20)).set(.column, 1).set(.width, .fixed(40)).set(.cell_main_align, .end),
            }),
        });
    }
};

test "builder: flex and grid props set the layout: padding, gap, alignment, sizes, tracks, spans, cells; logical values scaled" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Props_ = .{};
    for ([_]f32{ 1, 2 }) |s| {
        var f = try t.frame(400 * s, 400 * s, s);
        try render(&f, &app, Props_.screen);
        const a = (nodeOf(&f, .button, "A") orelse return error.NoNode).bounds;
        const b = (nodeOf(&f, .button, "B") orelse return error.NoNode).bounds;
        // right-aligned in 300: 300 - 50 - 4 - 50 = 196 past the padding's 10
        try testing.expectEqual(Rect{ .x = 196 * s, .y = 6 * s, .w = 50 * s, .h = 20 * s }, a);
        try testing.expectEqual(Rect{ .x = 250 * s, .y = 6 * s, .w = 50 * s, .h = 20 * s }, b);
        const top = 26 * s; // the row: 6 + 20, no bottom padding
        const gap = 8 * s;
        const row_gap = 4 * s;
        const c = (nodeOf(&f, .button, "C") orelse return error.NoNode).bounds;
        const d = (nodeOf(&f, .button, "D") orelse return error.NoNode).bounds;
        const e = (nodeOf(&f, .button, "E") orelse return error.NoNode).bounds;
        const g = (nodeOf(&f, .button, "F") orelse return error.NoNode).bounds;
        try testing.expectEqual(Rect{ .x = 0, .y = top, .w = 60 * s, .h = 20 * s }, c);
        try testing.expectEqual(Rect{ .x = 60 * s + gap, .y = top, .w = 300 * s - 60 * s - gap, .h = 20 * s }, d);
        try testing.expectEqual(Rect{ .x = 0, .y = top + 20 * s + row_gap, .w = 300 * s, .h = 20 * s }, e);
        // column 1 only: the next row, at its column's end
        try testing.expectEqual(Rect{ .x = 300 * s - 40 * s, .y = top + 2 * (20 * s + row_gap), .w = 40 * s, .h = 20 * s }, g);
    }
}

const Headless = @import("../platform/headless/Window.zig");

/// A form: a field and a button sending messages, a checkbox bound to a
/// field, keyed rows, a tab strip and a dialog.
const Form = struct {
    gpa: std.mem.Allocator,
    draft: std.ArrayList(u8) = .empty,
    agree: bool = false,
    tab: usize = 0,
    settings_open: bool = false,
    rows: [3][]const u8 = .{ "One", "Two", "Three" },
    checked: [3]bool = .{ false, true, false },
    /// What `update` saw, in order.
    log: std.ArrayList(Msg) = .empty,
    agree_seen: ?bool = null,
    draft_seen: usize = 0,

    pub const Msg = union(enum) { submit, click, agreed, toggle: usize, tab, closed, open };
    pub fn update(app: *Form, msg: Msg) !void {
        try app.log.append(app.gpa, msg);
        switch (msg) {
            .agreed => {
                app.agree_seen = app.agree;
                app.draft_seen = app.draft.items.len;
            },
            .toggle => |i| app.checked[i] = !app.checked[i],
            .open => app.settings_open = true,
            else => {},
        }
    }
    fn deinit(app: *Form) void {
        app.draft.deinit(app.gpa);
        app.log.deinit(app.gpa);
    }
    fn screen(app: *const Form, ui: *Ui(Form)) void {
        const rows = ui.column();
        for (app.rows, app.checked, 0..) |text, on, i| {
            const key = std.hash.Wyhash.hash(0, text);
            _ = rows.mount(.{ui.checkbox(text, null).set(.checked, on).set(.key, key).on(.change, .{ .toggle = i })});
        }
        _ = ui.root().set(.padding, .all(.lg)).set(.gap, .sm).mount(.{
            ui.button("Send").on(.click, .click),
            ui.textField("Name", .draft).set(.width, .grow).on(.submit, .submit),
            ui.checkbox("Agree", .agree).on(.change, .agreed),
            rows,
            ui.tabs(&.{ "General", "Advanced" }, .tab).set(.width, .fixed(300)).set(.height, .fixed(80)).on(.change, .tab).mount(.{
                ui.label("General page"),
                ui.textField("Advanced field", .draft),
            }),
            ui.button("Settings").on(.click, .open),
            ui.dialog("Settings", .settings_open).set(.width, .fixed(240)).on(.close, .closed).mount(.{
                ui.switch_("Dark", .agree),
                ui.button("Done"),
            }),
        });
    }
    fn build(app: *Form, f: *Frame) !void {
        try render(f, app, screen);
    }
};

fn nodeIn(nodes: []const @import("../core/semantics.zig").Node, role: @import("../core/semantics.zig").Role, label_: []const u8) !@import("../core/semantics.zig").Node {
    for (nodes) |n| if (n.role == role and std.mem.eql(u8, n.label, label_)) return n;
    return error.NoNode;
}

fn clickOn(win: *Headless, r: Rect) void {
    const c = center(r);
    win.inject(.{ .pointer_motion = .{ .x = c[0], .y = c[1] } });
    win.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = c[0], .y = c[1] } });
    win.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = c[0], .y = c[1] } });
}

fn press(win: *Headless, k: @import("../platform/key.zig").Key) void {
    win.inject(.{ .key = .{ .sym = k, .code = 0, .pressed = true } });
}

/// Runs `app` on a new headless window with the events `inject` puts in.
fn runWith(t: *t_ui.TestUi, app: *Form, inject: anytype) !void {
    var win: Headless = try .open(testing.allocator, 480, 400, 1);
    defer win.close();
    inject.put(&win, t.ui.semantics);
    try t.ui.run(testing.io, &win, app, Form.build);
}

const Nothing = struct {
    fn put(_: Nothing, _: *Headless, _: []const @import("../core/semantics.zig").Node) void {}
};

test "builder: messages reach update once each, in the order of their events, even against the tree's" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Form = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runWith(&t, &app, Nothing{});
    try runWith(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .text_input, "Name") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqual(0, app.log.items.len);
    // Enter in the field, then a click on Send, which comes first in the
    // tree: one frame (built twice by `run`), two messages.
    try runWith(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            press(win, .enter);
            clickOn(win, (nodeIn(nodes, .button, "Send") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqualSlices(Form.Msg, &.{ .submit, .click }, app.log.items);
}

test "builder: a bound checkbox writes the app's field before update runs" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Form = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runWith(&t, &app, Nothing{});
    try runWith(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .checkbox, "Agree") catch unreachable).bounds);
        }
    }{});
    try testing.expect(app.agree);
    try testing.expectEqual(true, app.agree_seen);
    try testing.expectEqualSlices(Form.Msg, &.{.agreed}, app.log.items);
}

test "builder: a keyed row keeps its focus and state when the rows are reordered; unkeyed ids stay put" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Form = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runWith(&t, &app, Nothing{});
    const two = try nodeIn(t.ui.semantics, .checkbox, "Two");
    const send = try nodeIn(t.ui.semantics, .button, "Send");
    @import("../core/finder.zig").focus(&t.ui, two);
    std.mem.rotate([]const u8, &app.rows, 1); // Two first
    std.mem.rotate(bool, &app.checked, 1);
    try runWith(&t, &app, Nothing{});
    const moved = try nodeIn(t.ui.semantics, .checkbox, "Two");
    try testing.expectEqual(two.id, moved.id);
    try testing.expect(moved.state.focused and moved.state.checked);
    try testing.expectEqual(send.id, (try nodeIn(t.ui.semantics, .button, "Send")).id);
}

test "builder: tabs build only the chosen page; another tab shows its page and sends change" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Form = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runWith(&t, &app, Nothing{});
    _ = try nodeIn(t.ui.semantics, .label, "General page");
    try testing.expectError(error.NoNode, nodeIn(t.ui.semantics, .text_input, "Advanced field"));
    const panel = try nodeIn(t.ui.semantics, .tab_panel, "General");
    try testing.expectEqual(panel.id, (try nodeIn(t.ui.semantics, .tab, "General")).controls);
    try runWith(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .tab, "Advanced") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqual(1, app.tab);
    try testing.expectEqualSlices(Form.Msg, &.{.tab}, app.log.items);
    try runWith(&t, &app, Nothing{});
    _ = try nodeIn(t.ui.semantics, .text_input, "Advanced field");
    try testing.expectError(error.NoNode, nodeIn(t.ui.semantics, .label, "General page"));
}

test "builder: a bound dialog opens with its first control focused, traps Tab, closes on Escape with its message and gives the focus back" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Form = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runWith(&t, &app, Nothing{});
    try testing.expectError(error.NoNode, nodeIn(t.ui.semantics, .dialog, "Settings"));
    try runWith(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .button, "Settings") catch unreachable).bounds);
        }
    }{});
    try testing.expect(app.settings_open);
    try runWith(&t, &app, Nothing{});
    const dlg = try nodeIn(t.ui.semantics, .dialog, "Settings");
    const dark = try nodeIn(t.ui.semantics, .@"switch", "Dark");
    try testing.expect(dark.state.focused);
    try testing.expectEqual(@as(f32, 240), dlg.bounds.w);
    // inside the panel, below its title
    try testing.expect(dark.bounds.y > dlg.bounds.y and dark.bounds.y + dark.bounds.h <= dlg.bounds.y + dlg.bounds.h);
    const done = try nodeIn(t.ui.semantics, .button, "Done");
    try testing.expect(done.bounds.y + done.bounds.h <= dlg.bounds.y + dlg.bounds.h);
    try runWith(&t, &app, struct {
        fn put(_: @This(), win: *Headless, _: anytype) void {
            press(win, .tab);
            press(win, .tab); // round to the switch: Tab stays inside
        }
    }{});
    try testing.expect((try nodeIn(t.ui.semantics, .@"switch", "Dark")).state.focused);
    try runWith(&t, &app, struct {
        fn put(_: @This(), win: *Headless, _: anytype) void {
            press(win, .escape);
        }
    }{});
    try testing.expect(!app.settings_open);
    try testing.expectEqualSlices(Form.Msg, &.{ .open, .closed }, app.log.items);
    try runWith(&t, &app, Nothing{});
    try testing.expectError(error.NoNode, nodeIn(t.ui.semantics, .dialog, "Settings"));
    try testing.expect((try nodeIn(t.ui.semantics, .button, "Settings")).state.focused);
}

const Cut = struct {
    drawn: ?Rect = null,
    fn screen(app: *const Cut, ui: *Ui(Cut)) void {
        _ = ui.root().mount(.{
            ui.column().set(.height, .{ .kind = .fixed, .value = 60, .min = 0 }).set(.cut, true).mount(.{
                ui.button("In").set(.height, .fixed(40)),
                ui.button("Out").set(.height, .fixed(40)),
            }),
            ui.custom(@constCast(app), struct {
                fn draw(c: *Cut, _: *Frame, r: Rect) anyerror!void {
                    c.drawn = r;
                }
            }.draw).set(.width, .fixed(30)).set(.height, .fixed(10)),
        });
    }
};

test "builder: custom draws at its rect; cut leaves out children past the container's end" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Cut = .{};
    var f = try t.frame(200, 200, 2);
    try render(&f, &app, Cut.screen);
    try testing.expectEqual(Rect{ .x = 0, .y = 120, .w = 60, .h = 20 }, app.drawn.?);
    _ = nodeOf(&f, .button, "In") orelse return error.NoNode;
    try testing.expect(nodeOf(&f, .button, "Out") == null);
}

test "builder: out of memory is an error from render, never a panic" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, tu: *t_ui.TestUi) !void {
            var app: Form = .{ .gpa = gpa };
            defer app.deinit();
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var f = try tu.frame(480, 400, 1);
            f.arena = arena.allocator();
            try render(&f, &app, Form.screen);
        }
    }.run, .{&t});
}

/// Screens for the review's cases (#848), one per `mode`.
const Edge = struct {
    mode: enum { hint, customs, cut, dialog_height, dialog_in_tab, nested, tabs_mismatch, grid_order, icon, unbound } = .hint,
    hint: bool = false,
    open: bool = false,
    inner: bool = false,
    tab: usize = 1,
    pick: usize = 0,
    log: std.ArrayList(Msg) = .empty,
    gpa: std.mem.Allocator = testing.allocator,
    text: std.ArrayList(u8) = .empty,

    pub const Msg = enum { pick, go };
    pub fn update(app: *Edge, msg: Msg) !void {
        try app.log.append(app.gpa, msg);
    }
    fn deinit(app: *Edge) void {
        app.log.deinit(app.gpa);
        app.text.deinit(app.gpa);
    }
    fn screen(app: *const Edge, ui: *Ui(Edge)) void {
        const root = ui.root();
        switch (app.mode) {
            .hint => {
                if (app.hint) _ = root.mount(.{ui.label("A hint")});
                _ = root.mount(.{ui.textField("Name", .text)});
            },
            .customs => for (0..2) |i| {
                _ = root.mount(.{ui.custom(i, struct {
                    fn draw(_: usize, f: *Frame, r: Rect) anyerror!void {
                        _ = try w.button(f, @src(), r, "Row", .{});
                    }
                }.draw).set(.width, .fixed(50)).set(.height, .fixed(20))});
            },
            .cut => _ = root.mount(.{ui.column().set(.width, .fixed(100)).set(.cut, true).mount(.{
                ui.button("A wide button, wider than its column"),
            })}),
            .dialog_height => _ = root.mount(.{ui.dialog("Tall", .open).set(.height, .fixed(300)).mount(.{ui.button("OK")})}),
            .dialog_in_tab => _ = root.mount(.{ui.tabs(&.{ "One", "Two" }, .tab).mount(.{
                ui.column().mount(.{ui.dialog("Hidden page's", .open).mount(.{ui.button("OK")})}),
                ui.label("Two's page"),
            })}),
            .nested => _ = root.mount(.{ui.dialog("Outer", .open).mount(.{ui.dialog("Inner", .inner)})}),
            .tabs_mismatch => _ = root.mount(.{ui.tabs(&.{ "One", "Two" }, .tab).mount(.{ui.label("One's page")})}),
            .grid_order => _ = root.mount(.{ui.grid().set(.columns, &.{ .fit, .fit }).mount(.{
                ui.button("Second"),
                ui.button("First").set(.row, 0).set(.column, 0),
            })}),
            .icon => _ = root.mount(.{ui.iconButton(.{ .width = 24, .height = 24, .shapes = &.{} }, "Settings")}),
            .unbound => _ = root.mount(.{ui.checkbox("Lost", null)}),
        }
    }
};

fn edgeFrame(t: *t_ui.TestUi, app: *Edge) !Frame {
    var f = try t.frame(480, 400, 1);
    try render(&f, app, Edge.screen);
    return f;
}

test "builder: a node mounted before another of another kind leaves the later one's id (and focus) alone" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Edge = .{};
    defer app.deinit();
    var f = try edgeFrame(&t, &app);
    const before = (nodeOf(&f, .text_input, "Name") orelse return error.NoNode).id;
    app.hint = true;
    f = try edgeFrame(&t, &app);
    try testing.expectEqual(before, (nodeOf(&f, .text_input, "Name") orelse return error.NoNode).id);
}

test "builder: widgets two customs draw with one function have ids of their own" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Edge = .{ .mode = .customs };
    defer app.deinit();
    const f = try edgeFrame(&t, &app);
    var ids: [2]Id = undefined;
    var n: usize = 0;
    for (f.semantics.nodes.items) |node| if (node.role == .button) {
        ids[n] = node.id;
        n += 1;
    };
    try testing.expectEqual(2, n);
    try testing.expect(ids[0] != ids[1]);
}

test "builder: cut leaves out only what passes a column's end, not what's wider than it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Edge = .{ .mode = .cut };
    defer app.deinit();
    var f = try edgeFrame(&t, &app);
    _ = nodeOf(&f, .button, "A wide button, wider than its column") orelse return error.NoNode;
}

test "builder: a dialog's fixed height is kept" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Edge = .{ .mode = .dialog_height, .open = true };
    defer app.deinit();
    var f = try edgeFrame(&t, &app);
    try testing.expectEqual(@as(f32, 300), (nodeOf(&f, .dialog, "Tall") orelse return error.NoNode).bounds.h);
}

test "builder: a dialog under a page not shown still opens, and isn't a grid cell" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Edge = .{ .mode = .dialog_in_tab, .open = true };
    defer app.deinit();
    var f = try edgeFrame(&t, &app);
    _ = nodeOf(&f, .dialog, "Hidden page's") orelse return error.NoNode;
}

test "builder: a dialog in a dialog, or tabs with more labels than pages, is an error" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Edge = .{ .mode = .nested, .open = true };
    defer app.deinit();
    var f = try t.frame(480, 400, 1);
    try testing.expectError(error.NestedDialog, render(&f, &app, Edge.screen));
    app.mode = .tabs_mismatch;
    f = try t.frame(480, 400, 1);
    try testing.expectError(error.TabsWithoutPages, render(&f, &app, Edge.screen));
}

test "builder: an unbound checkbox without a change message is an error: its toggle would go nowhere" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Edge = .{ .mode = .unbound };
    defer app.deinit();
    var f = try t.frame(480, 400, 1);
    try testing.expectError(error.UnboundCheck, render(&f, &app, Edge.screen));
}

test "builder: a message's event is the first key, text or paste sent to any node its widget described (a segment, a tab), else the click" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    const member: Id = @fromBackingInt(@intCast(42));
    const events = [_]@import("../platform/event.zig").Event{
        .{ .pointer_button = .{ .button = .left, .pressed = false, .x = 0, .y = 0 } },
        .{ .key = .{ .sym = .right, .code = 0, .pressed = true } },
        .{ .pointer_button = .{ .button = .left, .pressed = false, .x = 0, .y = 0 } },
    };
    f.events = &events;
    f.targets = &.{ .none, member, .none };
    try f.describe(.{ .id = @fromBackingInt(@intCast(7)), .role = .radio_group, .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 } });
    try testing.expectEqual(2, eventAt(&f, 0, .choose)); // nothing sent to it: the last click
    const from = f.semantics.nodes.items.len;
    try f.describe(.{ .id = member, .role = .radio, .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 } });
    try testing.expectEqual(1, eventAt(&f, from, .choose));
}

test "builder: a message's event is the key that acted, not a release or another key sent to the widget; a text field's edit and Enter apart (#858 review)" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    const b: Id = @fromBackingInt(@intCast(42));
    const Ev = @import("../platform/event.zig").Event;
    // B had the focus: a release, then an arrow; Enter later presses it.
    const events = [_]Ev{
        .{ .key = .{ .sym = .a, .code = 0, .pressed = false } },
        .{ .key = .{ .sym = .down, .code = 0, .pressed = true } },
        .{ .key = .{ .sym = .tab, .code = 0, .pressed = true } },
        .{ .key = .{ .sym = .enter, .code = 0, .pressed = true } },
        .{ .text = .{ .len = 1 } },
    };
    f.events = &events;
    f.targets = &.{ b, b, .none, b, b };
    try f.describe(.{ .id = b, .role = .button, .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 } });
    try testing.expectEqual(3, eventAt(&f, 0, .activate));
    try testing.expectEqual(1, eventAt(&f, 0, .choose));
    // A field: Enter, then typing: its submit before its change.
    try testing.expectEqual(3, eventAt(&f, 0, .submit));
    try testing.expectEqual(4, eventAt(&f, 0, .edit));
}

test "builder: tabs take no closable or reorder, whose closes and moves no message carries (#858 review)" {
    try testing.expect(!@hasField(Props(.tabs), "closable"));
    try testing.expect(!@hasField(Props(.tabs), "reorder"));
    try testing.expect(@hasField(Props(.tabs), "modified"));
}

test "builder: a grid's children are built (and take Tab) in the order of their cells" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Edge = .{ .mode = .grid_order };
    defer app.deinit();
    const f = try edgeFrame(&t, &app);
    var order: [2][]const u8 = undefined;
    var n: usize = 0;
    for (f.semantics.nodes.items) |node| if (node.role == .button) {
        order[n] = node.label;
        n += 1;
    };
    try testing.expectEqualStrings("First", order[0]);
    try testing.expectEqualStrings("Second", order[1]);
}

test "builder: an icon button has a tooltip of its name" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Edge = .{ .mode = .icon };
    defer app.deinit();
    var f = try edgeFrame(&t, &app);
    try testing.expectEqualStrings("Settings", (nodeOf(&f, .button, "Settings") orelse return error.NoNode).description);
}

/// #862: the simple controls, each bound or sending a message.
const Controls = struct {
    gpa: std.mem.Allocator,
    size: usize = 0,
    bold: bool = false,
    marks: [2]bool = .{ false, false },
    volume: f32 = 50,
    count: f64 = 3,
    query: std.ArrayList(u8) = .empty,
    log: std.ArrayList(Msg) = .empty,
    pixels: [4]u32 = @splat(0xff336699),

    pub const Msg = enum { size, bold, marks, volume, count, query, find, link };
    pub fn update(app: *Controls, msg: Msg) !void {
        try app.log.append(app.gpa, msg);
    }
    fn deinit(app: *Controls) void {
        app.query.deinit(app.gpa);
        app.log.deinit(app.gpa);
    }
    fn screen(app: *const Controls, ui: *Ui(Controls)) void {
        _ = ui.root().set(.padding, .all(.lg)).set(.gap, .sm).mount(.{
            ui.radioGroup(&.{ "Small", "Large" }, .size).set(.label, "Size").on(.change, .size),
            ui.row().set(.gap, .sm).mount(.{
                ui.toggleButton("Bold", .bold).set(.badge, .{ .count = 3 }).on(.change, .bold),
                ui.toggleGroup(&.{ "Left", "Right" }, .marks).set(.label, "Marks").on(.change, .marks),
                ui.icon(@import("../icons/lucide.zig").folder).set(.label, "Folder"),
            }),
            ui.slider("Volume", .volume).set(.min, 0).set(.max, 100).on(.change, .volume),
            ui.numberField("Count", .count).on(.change, .count),
            ui.searchField("Find", .query).on(.change, .query).on(.submit, .find),
            ui.separator(),
            ui.row().set(.gap, .sm).mount(.{
                ui.progress(0.5).set(.label, "Copying"),
                ui.progressRing(0.25).set(.label, "Upload"),
                ui.spinner().set(.label, "Loading"),
                ui.image(.{ .pixels = &app.pixels, .width = 2, .height = 2 }).set(.label, "Swatch"),
            }),
            ui.richLabel("Read the docs.").set(.spans, &.{.{ .start = 9, .end = 13, .link = "https://zui.forinda.org/" }}).on(.link, .link),
            ui.shortcutLabel(&.{.{ .key = .s, .mods = .{ .ctrl = true } }}),
        });
    }
    fn build(app: *Controls, f: *Frame) !void {
        try render(f, app, screen);
    }
};

fn runControls(t: *t_ui.TestUi, app: *Controls, inject: anytype) !void {
    var win: Headless = try .open(testing.allocator, 520, 520, 1);
    defer win.close();
    inject.put(&win, t.ui.semantics);
    try t.ui.run(testing.io, &win, app, Controls.build);
}

test "builder #862: every simple control is built at its rect and described" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Controls = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runControls(&t, &app, Nothing{});
    const nodes = t.ui.semantics;
    const Role = @import("../core/semantics.zig").Role;
    for ([_]struct { Role, []const u8 }{
        .{ .radio_group, "Size" },    .{ .radio, "Small" },         .{ .radio, "Large" },
        .{ .toggle_button, "Bold" },  .{ .toolbar, "Marks" },       .{ .toggle_button, "Left" },
        .{ .image, "Folder" },        .{ .slider, "Volume" },       .{ .spinbutton, "Count" },
        .{ .search_input, "Find" },   .{ .progressbar, "Copying" }, .{ .progressbar, "Upload" },
        .{ .progressbar, "Loading" }, .{ .image, "Swatch" },        .{ .link, "docs" },
    }) |want| {
        const n = nodeIn(nodes, want[0], want[1]) catch |err| {
            std.debug.print("missing {t} {s}\n", .{ want[0], want[1] });
            return err;
        };
        try testing.expect(n.bounds.w > 0 and n.bounds.h > 0);
    }
    // The radios one above the other, inside their group.
    const small = try nodeIn(nodes, .radio, "Small");
    const large = try nodeIn(nodes, .radio, "Large");
    try testing.expect(large.bounds.y >= small.bounds.y + small.bounds.h);
    try testing.expectEqual(0, app.log.items.len);
}

test "builder #862: bound controls write the app's fields, their messages in event order" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Controls = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runControls(&t, &app, Nothing{});
    try runControls(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .radio, "Large") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqual(1, app.size);
    try runControls(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .toggle_button, "Bold") catch unreachable).bounds);
        }
    }{});
    try testing.expect(app.bold);
    try runControls(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .toggle_button, "Right") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqualSlices(bool, &.{ false, true }, &app.marks);
    // A key on the focused slider, then Enter in the search field after
    // typing: three messages in the order of their keys.
    try runControls(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .slider, "Volume") catch unreachable).bounds);
        }
    }{});
    const before = app.log.items.len;
    const v = app.volume;
    try runControls(&t, &app, struct {
        fn put(_: @This(), win: *Headless, _: anytype) void {
            press(win, .right);
        }
    }{});
    try testing.expect(app.volume > v);
    try runControls(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .search_input, "Find") catch unreachable).bounds);
            win.inject(.{ .text = .init("zig") });
            press(win, .enter);
        }
    }{});
    try testing.expectEqualStrings("zig", app.query.items);
    const got = app.log.items[before..];
    try testing.expectEqual(Controls.Msg.volume, got[got.len - 3 + 0 ..][0]);
    try testing.expectEqualSlices(Controls.Msg, &.{ .query, .find }, got[got.len - 2 ..]);
    try testing.expectEqualSlices(Controls.Msg, &.{ .size, .bold, .marks }, app.log.items[0..3]);
}

test "builder #862: a rich label's link sends its message, a badge reads with its button" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Controls = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runControls(&t, &app, Nothing{});
    try testing.expect(std.mem.indexOf(u8, (try nodeIn(t.ui.semantics, .toggle_button, "Bold")).description, "3") != null);
    try runControls(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .link, "docs") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqualSlices(Controls.Msg, &.{.link}, app.log.items);
}

/// #863: a `zui.Form`'s fields, and the pickers bound to the app.
const Fields = struct {
    const Values = struct {
        email: std.ArrayList(u8) = .empty,
        news: bool = false,
        seats: f64 = 1,
    };
    const FormOf = @import("../widgets/form.zig").Form(Values);
    const rules = [_]FormOf.PathRules{FormOf.rule("email", &.{ .required, .email })};

    gpa: std.mem.Allocator,
    form: FormOf,
    name: std.ArrayList(u8) = .empty,
    country: std.ArrayList(u8) = .empty,
    tags: std.ArrayList(std.ArrayList(u8)) = .empty,
    tag_query: std.ArrayList(u8) = .empty,
    size: usize = 0,
    when: PlainTime = .{ .hour = 9, .minute = 30 },
    tint: Color = .hex(0x3584e4),
    notes: std.ArrayList(u8) = .empty,
    history: w.TextHistory,
    log: std.ArrayList(Msg) = .empty,

    pub const Msg = enum { email, news, size, notes };
    pub fn update(app: *Fields, msg: Msg) !void {
        try app.log.append(app.gpa, msg);
    }
    fn init(gpa: std.mem.Allocator) !Fields {
        return .{ .gpa = gpa, .form = try .init(gpa, .{}, .{ .rules = &rules, .show = .input }), .history = .init(gpa) };
    }
    fn deinit(app: *Fields) void {
        app.form.deinit();
        for ([_]*std.ArrayList(u8){ &app.name, &app.country, &app.tag_query, &app.notes }) |l| l.deinit(app.gpa);
        for (app.tags.items) |*t| t.deinit(app.gpa);
        app.tags.deinit(app.gpa);
        app.history.deinit();
        app.log.deinit(app.gpa);
    }
    fn screen(_: *const Fields, ui: *Ui(Fields)) void {
        _ = ui.root().set(.padding, .all(.lg)).set(.gap, .sm).mount(.{
            ui.field("Name").set(.hint, "As on your card").mount(.{ui.textField("Name", .name)}),
            ui.formField(.form, "email", .{}, "Email").set(.width, .fixed(260)).on(.change, .email),
            ui.formField(.form, "news", .{}, "Send me news").set(.control, .@"switch").on(.change, .news),
            ui.formField(.form, "seats", .{}, "Seats"),
            ui.row().set(.gap, .sm).mount(.{
                ui.combobox("Country", &.{ "Kenya", "Ghana", "Peru" }, .country),
                ui.dropdown("Size", &.{ "Small", "Large" }, .size).on(.change, .size),
            }),
            ui.multiSelect("Tags", &.{ "red", "blue" }, .tags, .tag_query).set(.width, .fixed(260)),
            ui.row().set(.gap, .sm).mount(.{
                ui.timeField("Time", .when),
                ui.colorButton("Tint", .tint),
            }),
            ui.textArea("Notes", .notes, .history).set(.width, .fixed(260)).on(.change, .notes),
        });
    }
    fn build(app: *Fields, f: *Frame) !void {
        try render(f, app, screen);
    }
};

fn runFields(t: *t_ui.TestUi, app: *Fields, inject: anytype) !void {
    var win: Headless = try .open(testing.allocator, 560, 900, 1);
    defer win.close();
    inject.put(&win, t.ui.semantics);
    try t.ui.run(testing.io, &win, app, Fields.build);
}

test "builder #863: fields, form fields and pickers are built, labelled and described" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Fields = try .init(testing.allocator);
    defer app.deinit();
    try runFields(&t, &app, Nothing{});
    const nodes = t.ui.semantics;
    const Role = @import("../core/semantics.zig").Role;
    for ([_]struct { Role, []const u8 }{
        .{ .text_input, "Name" },  .{ .text_input, "Email" }, .{ .@"switch", "Send me news" },
        .{ .spinbutton, "Seats" }, .{ .combobox, "Country" }, .{ .combobox, "Size" },
        .{ .combobox, "Tags" },    .{ .group, "Time" },       .{ .button, "Tint" },
        .{ .text_input, "Notes" },
    }) |want| {
        const n = nodeIn(nodes, want[0], want[1]) catch |err| {
            std.debug.print("missing {t} {s}\n", .{ want[0], want[1] });
            return err;
        };
        try testing.expect(n.bounds.w > 0 and n.bounds.h > 0);
    }
    // A field's label above its control, its hint describing it.
    const name = try nodeIn(nodes, .text_input, "Name");
    const label_ = try nodeIn(nodes, .label, "Name");
    try testing.expect(label_.bounds.y + label_.bounds.h <= name.bounds.y);
    try testing.expect(std.mem.indexOf(u8, name.description, "As on your card") != null);
    // The form's rule marks Email required.
    try testing.expect((try nodeIn(nodes, .text_input, "Email")).state.required);
}

test "builder #863: a form field edits the form's value, shows its error, and sends its message" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Fields = try .init(testing.allocator);
    defer app.deinit();
    try runFields(&t, &app, Nothing{});
    try runFields(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .text_input, "Email") catch unreachable).bounds);
            win.inject(.{ .text = .init("ada") });
        }
    }{});
    try testing.expectEqualStrings("ada", app.form.values.email.items);
    try testing.expectEqualSlices(Fields.Msg, &.{.email}, app.log.items);
    try runFields(&t, &app, Nothing{});
    try testing.expect((try nodeIn(t.ui.semantics, .text_input, "Email")).state.invalid);
    try runFields(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .@"switch", "Send me news") catch unreachable).bounds);
        }
    }{});
    try testing.expect(app.form.values.news);
    try testing.expectEqualSlices(Fields.Msg, &.{ .email, .news }, app.log.items);
}

test "builder #863: a text area edits its field with undo through the app's history" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Fields = try .init(testing.allocator);
    defer app.deinit();
    try runFields(&t, &app, Nothing{});
    try runFields(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .text_input, "Notes") catch unreachable).bounds);
            win.inject(.{ .text = .init("hi") });
        }
    }{});
    try testing.expectEqualStrings("hi", app.notes.items);
    try runFields(&t, &app, struct {
        fn put(_: @This(), win: *Headless, _: anytype) void {
            win.inject(.{ .key = .{ .sym = .z, .code = 0, .pressed = true, .mods = .{ .ctrl = true } } });
        }
    }{});
    try testing.expectEqualStrings("", app.notes.items);
}

/// #864: containers laying out their children in a room of their own.
const Rooms = struct {
    gpa: std.mem.Allocator,
    share: f32 = 0.5,
    more: bool = false,
    page: usize = 0,
    notice: bool = true,
    dark: bool = false,
    name: std.ArrayList(u8) = .empty,
    log: std.ArrayList(Msg) = .empty,

    pub const Msg = enum { more, page, dark, closed, reset };
    pub fn update(app: *Rooms, msg: Msg) !void {
        try app.log.append(app.gpa, msg);
    }
    fn deinit(app: *Rooms) void {
        app.name.deinit(app.gpa);
        app.log.deinit(app.gpa);
    }
    fn screen(_: *const Rooms, ui: *Ui(Rooms)) void {
        var many = ui.scroll().set(.height, .fixed(120)).set(.width, .fixed(200)).set(.gap, .sm);
        for (0..12) |i| _ = many.mount(.{ui.button(ui.fmt("Item {d}", .{i})).set(.key, i)});
        _ = ui.root().set(.padding, .all(.md)).set(.gap, .sm).mount(.{
            ui.infoBar("Saved", .notice).on(.close, .closed),
            ui.split(.share).set(.height, .fixed(140)).set(.label, "Sides").mount(.{
                many,
                ui.panel("Detail").set(.padding, .all(.sm)).mount(.{ui.label("Right side")}),
            }),
            ui.expander("More", .more).set(.width, .fixed(300)).on(.change, .more).mount(.{ui.label("Hidden text")}),
            ui.viewStack(&.{ "One", "Two" }, .page).set(.width, .fixed(300)).set(.height, .fixed(80)).on(.change, .page).mount(.{
                ui.label("First page"),
                ui.label("Second page"),
            }),
            ui.preferencesGroup("Look").set(.width, .fixed(400)).mount(.{
                ui.switchRow("Dark", .dark).on(.change, .dark),
                ui.entryRow("Name", .name),
                ui.buttonRow("Reset").on(.click, .reset),
            }),
            ui.statusBar().set(.left, &.{"Ready"}),
        });
    }
    fn build(app: *Rooms, f: *Frame) !void {
        try render(f, app, screen);
    }
};

fn runRooms(t: *t_ui.TestUi, app: *Rooms, inject: anytype) !void {
    var win: Headless = try .open(testing.allocator, 520, 900, 1);
    defer win.close();
    inject.put(&win, t.ui.semantics);
    try t.ui.run(testing.io, &win, app, Rooms.build);
}

test "builder #864: containers lay their children out in their own room" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Rooms = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runRooms(&t, &app, Nothing{});
    const nodes = t.ui.semantics;
    // The split's two panes side by side.
    const item = try nodeIn(nodes, .button, "Item 0");
    const right = try nodeIn(nodes, .label, "Right side");
    try testing.expect(right.bounds.x > item.bounds.x + item.bounds.w);
    try testing.expect((try nodeIn(nodes, .separator, "Sides")).bounds.h > 0);
    // The scroll: later items clipped, and a scrollbar.
    try testing.expect((try nodeIn(nodes, .button, "Item 11")).state.clipped);
    try testing.expect(!item.state.clipped);
    // A closed expander builds no content; the shown page only.
    try testing.expectError(error.NoNode, nodeIn(nodes, .label, "Hidden text"));
    _ = try nodeIn(nodes, .label, "First page");
    try testing.expectError(error.NoNode, nodeIn(nodes, .label, "Second page"));
    _ = try nodeIn(nodes, .tab, "Two");
    _ = try nodeIn(nodes, .@"switch", "Dark");
    _ = try nodeIn(nodes, .text_input, "Name");
    _ = try nodeIn(nodes, .button, "Reset");
}

test "builder #864: containers' bindings and messages" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Rooms = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runRooms(&t, &app, Nothing{});
    try runRooms(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .button, "More") catch unreachable).bounds);
        }
    }{});
    try testing.expect(app.more);
    try runRooms(&t, &app, Nothing{});
    _ = try nodeIn(t.ui.semantics, .label, "Hidden text");
    try runRooms(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .tab, "Two") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqual(1, app.page);
    try runRooms(&t, &app, Nothing{});
    _ = try nodeIn(t.ui.semantics, .label, "Second page");
    try runRooms(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .@"switch", "Dark") catch unreachable).bounds);
        }
    }{});
    try testing.expect(app.dark);
    try runRooms(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .button, "Close") catch unreachable).bounds);
        }
    }{});
    try testing.expect(!app.notice);
    try testing.expectEqualSlices(Rooms.Msg, &.{ .more, .page, .dark, .closed }, app.log.items);
}

test "builder #864: a row outside a preferences group is an error" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Lone = struct {
        fn screen(_: *const Rooms, ui: *Ui(Rooms)) void {
            _ = ui.root().mount(.{ui.buttonRow("Stray")});
        }
        fn build(app: *Rooms, f: *Frame) !void {
            try render(f, app, screen);
        }
    };
    var app: Rooms = .{ .gpa = testing.allocator };
    defer app.deinit();
    var win: Headless = try .open(testing.allocator, 200, 200, 1);
    defer win.close();
    try testing.expectError(error.RowOutsideGroup, t.ui.run(testing.io, &win, &app, Lone.build));
}

/// #865: a list, a table and a tab bar, their rows' indexes in messages.
const Rows_ = struct {
    gpa: std.mem.Allocator,
    names: [40][]const u8 = blk: {
        var n: [40][]const u8 = undefined;
        for (&n, 0..) |*x, i| x.* = std.fmt.comptimePrint("Row {d}", .{i});
        break :blk n;
    },
    picked: usize = 0,
    selection: w.Selection = .{},
    sort: ?w.Sort = null,
    tab: usize = 0,
    tabs: [3][]const u8 = .{ "a.zig", "b.zig", "c.zig" },
    log: std.ArrayList(Msg) = .empty,

    pub const Msg = union(enum) { open: usize, close_tab: usize, moved: Move, pick, sorted };
    pub fn update(app: *Rows_, msg: Msg) !void {
        try app.log.append(app.gpa, msg);
    }
    fn deinit(app: *Rows_) void {
        app.log.deinit(app.gpa);
    }
    fn row(app: *const Rows_, ui: *Ui(Rows_), i: usize) Ui(Rows_).Node {
        return ui.label(app.names[i]).node();
    }
    fn cell(app: *const Rows_, ui: *Ui(Rows_), i: usize, c: usize) Ui(Rows_).Node {
        return ui.label(if (c == 0) app.names[i] else ui.fmt("{d}", .{i * 10})).node();
    }
    fn screen(app: *const Rows_, ui: *Ui(Rows_)) void {
        _ = ui.root().set(.padding, .all(.md)).set(.gap, .sm).mount(.{
            ui.tabBar(&app.tabs, .tab).set(.closable, true).set(.reorder, true).set(.label, "Files").onIndex(.close_tab).onMove(.moved),
            ui.list(app.names.len, .picked, row).set(.label, "Names").set(.height, .fixed(120)).on(.change, .pick).onIndex(.open),
            ui.table(&.{ .{ .label = "Name" }, .{ .label = "Size" } }, app.names.len, .selection, .sort, cell).set(.label, "Files").set(.height, .fixed(120)).on(.sort, .sorted),
        });
    }
    fn build(app: *Rows_, f: *Frame) !void {
        try render(f, app, screen);
    }
};

fn runRows(t: *t_ui.TestUi, app: *Rows_, inject: anytype) !void {
    var win: Headless = try .open(testing.allocator, 480, 420, 1);
    defer win.close();
    inject.put(&win, t.ui.semantics);
    try t.ui.run(testing.io, &win, app, Rows_.build);
}

test "builder #865: a list and a table build only the rows in view, each from the app's function" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Rows_ = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runRows(&t, &app, Nothing{});
    const nodes = t.ui.semantics;
    _ = try nodeIn(nodes, .label, "Row 0");
    _ = try nodeIn(nodes, .label, "10");
    try testing.expectError(error.NoNode, nodeIn(nodes, .label, "Row 39"));
    _ = try nodeIn(nodes, .columnheader, "Size");
    _ = try nodeIn(nodes, .tab, "b.zig");
}

test "builder #865: rows, tabs and headers send messages carrying their index" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Rows_ = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runRows(&t, &app, Nothing{});
    try runRows(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .label, "Row 2") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqual(2, app.picked);
    try runRows(&t, &app, struct {
        fn put(_: @This(), win: *Headless, _: anytype) void {
            press(win, .enter);
        }
    }{});
    try runRows(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .button, "Close a.zig") catch unreachable).bounds);
        }
    }{});
    try runRows(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .columnheader, "Size") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqualDeep(&[_]Rows_.Msg{ .pick, .{ .open = 2 }, .{ .close_tab = 0 }, .sorted }, app.log.items);
}

/// #866: actions heard from toolbars, menus and shortcuts.
const Acts = struct {
    const Action = @import("../core/action.zig").Action;
    gpa: std.mem.Allocator,
    acts: [2]Action = .{
        .{ .name = "save", .label = "Save", .shortcut = .{ .key = .s, .mods = .{ .ctrl = true } } },
        .{ .name = "open", .label = "Open" },
    },
    palette_open: bool = false,
    query: std.ArrayList(u8) = .empty,
    keys_open: bool = false,
    keys_query: std.ArrayList(u8) = .empty,
    toasts: w.Toasts = .{},
    log: std.ArrayList(Msg) = .empty,
    names: std.ArrayList(u8) = .empty,

    pub const Msg = union(enum) { action: []const u8, main };
    pub fn update(app: *Acts, msg: Msg) !void {
        try app.log.append(app.gpa, msg);
        if (msg == .action) {
            try app.names.appendSlice(app.gpa, msg.action);
            try app.names.append(app.gpa, ' ');
        }
    }
    fn deinit(app: *Acts) void {
        for ([_]*std.ArrayList(u8){ &app.query, &app.keys_query, &app.names }) |l| l.deinit(app.gpa);
        app.log.deinit(app.gpa);
    }
    fn screen(app: *const Acts, ui: *Ui(Acts)) void {
        ui.actions(&app.acts);
        _ = ui.root().set(.padding, .all(.md)).set(.gap, .sm).mount(.{
            ui.menuBar(&.{.{ .label = "File", .items = &.{.{ .action = &app.acts[1] }} }}),
            ui.toolbar(&.{ .{ .action = &app.acts[0] }, .separator, .{ .action = &app.acts[1] } }).set(.label, "Tools"),
            ui.row().set(.gap, .sm).mount(.{
                ui.splitButton("Run", &.{.{ .action = &app.acts[1] }}).on(.click, .main),
                ui.menuButton("More", &.{.{ .action = &app.acts[0] }}),
                ui.button("Hint").set(.tooltip, "Says more"),
            }),
            ui.contextMenu(&.{.{ .action = &app.acts[0] }}).mount(.{ui.label("Right click here")}),
            ui.palette(&.{.{ .action = &app.acts[1] }}, .palette_open, .query),
            ui.shortcutsDialog(&.{.{ .title = "File", .actions = &app.acts }}, .keys_open, .keys_query),
            ui.toasts(.toasts),
        });
    }
    fn build(app: *Acts, f: *Frame) !void {
        try render(f, app, screen);
    }
};

fn runActs(t: *t_ui.TestUi, app: *Acts, inject: anytype) !void {
    var win: Headless = try .open(testing.allocator, 520, 400, 1);
    defer win.close();
    inject.put(&win, t.ui.semantics);
    try t.ui.run(testing.io, &win, app, Acts.build);
}

test "builder #866: toolbars, menus and buttons are built; actions they fire reach update by name" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Acts = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runActs(&t, &app, Nothing{});
    const nodes = t.ui.semantics;
    _ = try nodeIn(nodes, .toolbar, "Tools");
    _ = try nodeIn(nodes, .menuitem, "File");
    _ = try nodeIn(nodes, .button, "More");
    try runActs(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes_: anytype) void {
            clickOn(win, (nodeIn(nodes_, .button, "Save") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqualStrings("save ", app.names.items);
    // A shortcut is heard too.
    try runActs(&t, &app, struct {
        fn put(_: @This(), win: *Headless, _: anytype) void {
            win.inject(.{ .key = .{ .sym = .s, .code = 0, .pressed = true, .mods = .{ .ctrl = true } } });
        }
    }{});
    try testing.expectEqualStrings("save save ", app.names.items);
    try runActs(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes_: anytype) void {
            clickOn(win, (nodeIn(nodes_, .button, "Run") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqual(Acts.Msg.main, app.log.items[app.log.items.len - 1]);
}

test "#943 review: an action a builder app hears is noted once, as an action; its other messages as messages" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const Server = @import("../debug/Server.zig");
    var buf: [16 << 10]u8 = undefined;
    var server: Server = .{ .gpa = testing.allocator, .path = try testing.allocator.dupeSentinel(u8, "", 0), .event_ring = .init(&buf) };
    defer server.deinit();
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    t.ui.debug = &server;
    var app: Acts = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runActs(&t, &app, Nothing{});
    // Ctrl+S (save) and a click on Run (`main`) in one frame.
    try runActs(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes_: anytype) void {
            win.inject(.{ .key = .{ .sym = .s, .code = 0, .pressed = true, .mods = .{ .ctrl = true } } });
            clickOn(win, (nodeIn(nodes_, .button, "Run") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqualStrings("save ", app.names.items);
    var out: [16 << 10]u8 = undefined;
    var rd = server.event_ring.read(.{}, &out);
    var actions: usize = 0;
    var mains: usize = 0;
    while (rd.record()) |r| {
        if (std.mem.eql(u8, r.scope, "action")) {
            try testing.expect(std.mem.indexOf(u8, r.text, "\"name\":\"save\"") != null);
            actions += 1;
        }
        if (std.mem.eql(u8, r.scope, "message")) {
            try testing.expect(std.mem.indexOf(u8, r.text, "\"tag\":\"main\"") != null);
            mains += 1;
        }
    }
    try testing.expectEqual(1, actions);
    try testing.expectEqual(1, mains);
}

test "builder #866: a node's tooltip describes its widget" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Acts = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runActs(&t, &app, Nothing{});
    try testing.expectEqualStrings("Says more", (try nodeIn(t.ui.semantics, .button, "Hint")).description);
}

test "builder #866 review: a menu's items given as a literal of runtime values outlive the screen function" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Acts = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runActs(&t, &app, Nothing{});
    // The menu's items: copied into the frame's arena, not read from
    // where the screen function built them.
    try runActs(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes_: anytype) void {
            clickOn(win, (nodeIn(nodes_, .menuitem, "File") catch unreachable).bounds);
        }
    }{});
    try runActs(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes_: anytype) void {
            clickOn(win, (nodeIn(nodes_, .menuitem, "Open") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqualStrings("open ", app.names.items);
}

/// #868: an update taking the frame.
const WithFrame = struct {
    serial: u64 = 0,
    pub const Msg = enum { go };
    pub fn update(app: *WithFrame, f: *Frame, _: Msg) void {
        app.serial = f.serial;
    }
    fn screen(_: *const WithFrame, ui: *Ui(WithFrame)) void {
        _ = ui.root().mount(.{ui.button("Go").on(.click, .go)});
    }
    fn build(app: *WithFrame, f: *Frame) !void {
        try render(f, app, screen);
    }
};

test "builder #868: update(app, f, msg) gets the frame its message came in" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: WithFrame = .{};
    var win: Headless = try .open(testing.allocator, 200, 100, 1);
    try t.ui.run(testing.io, &win, &app, WithFrame.build);
    win.close();
    var win2: Headless = try .open(testing.allocator, 200, 100, 1);
    defer win2.close();
    clickOn(&win2, (try nodeIn(t.ui.semantics, .button, "Go")).bounds);
    try t.ui.run(testing.io, &win2, &app, WithFrame.build);
    try testing.expect(app.serial != 0);
}

/// #868: a radio group bound to an enum.
const Sized = struct {
    size: enum { small, medium, large } = .small,
    fn screen(_: *const Sized, ui: *Ui(Sized)) void {
        _ = ui.root().mount(.{ui.radioGroup(&.{ "Small", "Medium", "Large" }, .size).set(.label, "Size")});
    }
    fn build(app: *Sized, f: *Frame) !void {
        try render(f, app, screen);
    }
};

test "builder #868: a radio group bound to an enum chooses by the enum's order" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Sized = .{};
    var win: Headless = try .open(testing.allocator, 300, 200, 1);
    try t.ui.run(testing.io, &win, &app, Sized.build);
    win.close();
    var win2: Headless = try .open(testing.allocator, 300, 200, 1);
    defer win2.close();
    clickOn(&win2, (try nodeIn(t.ui.semantics, .radio, "Large")).bounds);
    try t.ui.run(testing.io, &win2, &app, Sized.build);
    try testing.expectEqual(.large, app.size);
}

test "builder #868 review: Right moves a radio group to the next radio, whatever its layout" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Sized = .{};
    var win: Headless = try .open(testing.allocator, 300, 200, 1);
    try t.ui.run(testing.io, &win, &app, Sized.build);
    win.close();
    var win2: Headless = try .open(testing.allocator, 300, 200, 1);
    defer win2.close();
    clickOn(&win2, (try nodeIn(t.ui.semantics, .radio, "Small")).bounds);
    try t.ui.run(testing.io, &win2, &app, Sized.build);
    var win3: Headless = try .open(testing.allocator, 300, 200, 1);
    defer win3.close();
    win3.inject(.{ .key = .{ .sym = .right, .code = 0, .pressed = true } });
    try t.ui.run(testing.io, &win3, &app, Sized.build);
    try testing.expectEqual(.medium, app.size);
}

/// #858 review: buttons in a table's cells.
const Cells = struct {
    gpa: std.mem.Allocator,
    selection: w.Selection = .{},
    sort: ?w.Sort = null,
    log: std.ArrayList(Msg) = .empty,
    pub const Msg = enum { a, b };
    pub fn update(app: *Cells, msg: Msg) !void {
        try app.log.append(app.gpa, msg);
    }
    fn cell(_: *const Cells, ui: *Ui(Cells), i: usize, c: usize) Ui(Cells).Node {
        return ui.button(ui.fmt("{s}{d}", .{ if (c == 0) "A" else "B", i })).on(.click, if (c == 0) .a else .b).node();
    }
    fn screen(_: *const Cells, ui: *Ui(Cells)) void {
        _ = ui.root().mount(.{ui.table(&.{ .{ .label = "A" }, .{ .label = "B" } }, 2, .selection, .sort, cell).set(.label, "T").set(.height, .fixed(120))});
    }
    fn build(app: *Cells, f: *Frame) !void {
        try render(f, app, screen);
    }
};

test "builder #858 review: two buttons in one table row are told apart" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Cells = .{ .gpa = testing.allocator };
    defer app.log.deinit(app.gpa);
    var win: Headless = try .open(testing.allocator, 400, 300, 1);
    try t.ui.run(testing.io, &win, &app, Cells.build);
    win.close();
    var win2: Headless = try .open(testing.allocator, 400, 300, 1);
    defer win2.close();
    clickOn(&win2, (try nodeIn(t.ui.semantics, .button, "B0")).bounds);
    try t.ui.run(testing.io, &win2, &app, Cells.build);
    try testing.expectEqualSlices(Cells.Msg, &.{.b}, app.log.items);
}

test "builder #858 review: a shortcut pressed before a click reaches update before the click's message" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Acts = .{ .gpa = testing.allocator };
    defer app.deinit();
    try runActs(&t, &app, Nothing{});
    try runActs(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes_: anytype) void {
            win.inject(.{ .key = .{ .sym = .s, .code = 0, .pressed = true, .mods = .{ .ctrl = true } } });
            clickOn(win, (nodeIn(nodes_, .button, "Run") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqual(2, app.log.items.len);
    try testing.expect(app.log.items[0] == .action);
    try testing.expectEqual(Acts.Msg.main, app.log.items[1]);
}

/// #882: pictures, an image view and a PDF view from assets.
const Pictures = struct {
    gpa: std.mem.Allocator,
    doc: ?w.PdfView = null,
    pub const fixtures = struct {
        const png = @embedFile("../media/testdata/bmp/bgr24.png");
        const gif = @embedFile("../media/testdata/gif/anim.gif");
        const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"10\"><rect width=\"20\" height=\"10\" fill=\"#36c\"/></svg>";
        const pdf = @embedFile("../media/testdata/pdf/aes128.pdf");
    };
    fn add(a: *@import("../core/Assets.zig")) !void {
        try a.addBytes("photo", fixtures.png);
        try a.addBytes("clip", fixtures.gif);
        try a.addBytes("drawing", fixtures.svg);
        try a.addBytes("report", fixtures.pdf);
        try a.addFile("gone", "/nonexistent/zui-882.png");
    }
    fn deinit(app: *Pictures) void {
        if (app.doc) |*d| d.deinit();
    }
    fn screen(_: *const Pictures, ui: *Ui(Pictures)) void {
        _ = ui.root().set(.padding, .all(.sm)).set(.gap, .sm).mount(.{
            ui.row().set(.gap, .sm).mount(.{
                ui.picture("photo").set(.label, "Photo"),
                ui.picture("clip").set(.label, "Clip"),
                ui.picture("drawing").set(.label, "Drawing"),
                ui.picture("report").set(.label, "Report").set(.width, .fixed(40)).set(.height, .fixed(50)),
                ui.picture("gone").set(.label, "Gone").set(.fallback, @import("../icons/lucide.zig").image_off).set(.width, .fixed(16)).set(.height, .fixed(16)),
                ui.picture("photo"), // decoration
            }),
            ui.row().set(.gap, .sm).set(.width, .grow).set(.height, .fixed(120)).mount(.{
                ui.imageView("photo").set(.label, "Photo view").set(.width, .grow).set(.height, .grow),
                ui.pdfView("report", .doc).set(.label, "Report view").set(.width, .grow).set(.height, .grow),
            }),
        });
    }
};

test "builder #882: a picture of each kind at its media's size; loading busy, failed its fallback and error; decoration has no node" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    try Pictures.add(&t.ui.assets);
    t.ui.assets.io = testing.io;
    var app: Pictures = .{ .gpa = testing.allocator };
    defer app.deinit();
    const Role = @import("../core/semantics.zig").Role;
    {
        var f = try t.frame(480, 320, 1);
        try render(&f, &app, Pictures.screen);
        const photo = nodeOf(&f, .image, "Photo") orelse return error.TestExpectedNode;
        try testing.expect(photo.state.busy);
        try f.end();
    }
    t.ui.assets.settle();
    _ = t.ui.assets.poll();
    var f = try t.frame(480, 320, 1);
    try render(&f, &app, Pictures.screen);
    const photo = nodeOf(&f, .image, "Photo") orelse return error.TestExpectedNode;
    try testing.expect(!photo.state.busy);
    try testing.expectEqual(Rect{ .x = 4, .y = 4, .w = 13, .h = 7 }, photo.bounds); // padding .sm
    const drawing = nodeOf(&f, .image, "Drawing") orelse return error.TestExpectedNode;
    try testing.expectEqual(@as(f32, 20), drawing.bounds.w);
    try testing.expectEqual(@as(f32, 10), drawing.bounds.h);
    try testing.expect(nodeOf(&f, .image, "Clip") != null);
    try testing.expect(nodeOf(&f, .image, "Report") != null);
    const gone = nodeOf(&f, .image, "Gone") orelse return error.TestExpectedNode;
    try testing.expectEqualStrings("The file can't be read.", gone.description);
    var images: usize = 0;
    for (f.semantics.nodes.items) |n| if (n.role == Role.image and n.label.len == 0) {
        images += 1;
    };
    try testing.expectEqual(0, images); // the decorative one
    try testing.expect(nodeOf(&f, .image, "Photo view") != null);
    try testing.expect(nodeOf(&f, .document, "Report view") != null);
    try testing.expect(app.doc != null); // bound: made from the asset
    try f.end();
}

/// #884: previews of whatever a file turned out to be.
const Previews = struct {
    gpa: std.mem.Allocator,
    a: ?w.Preview = null,
    b: ?w.Preview = null,
    c: ?w.Preview = null,
    fn deinit(app: *Previews) void {
        inline for (.{ &app.a, &app.b, &app.c }) |pv| if (pv.*) |*x| x.deinit();
    }
    fn screen(_: *const Previews, ui: *Ui(Previews)) void {
        _ = ui.root().mount(.{
            ui.preview("photo", .a).set(.label, "photo.png").set(.height, .fixed(80)),
            ui.preview("report", .b).set(.label, "report.pdf").set(.height, .fixed(80)),
            ui.preview("gone", .c).set(.label, "gone.png").set(.file_type, "PNG image").set(.height, .fixed(80)),
        });
    }
};

test "builder #884: a preview of each asset, its state the bound Preview made with App.gpa" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    try Pictures.add(&t.ui.assets);
    t.ui.assets.io = testing.io;
    var app: Previews = .{ .gpa = testing.allocator };
    defer app.deinit();
    {
        var f = try t.frame(480, 320, 1);
        try render(&f, &app, Previews.screen);
        try testing.expect((nodeOf(&f, .image, "photo.png") orelse return error.TestExpectedNode).state.busy);
        try f.end();
    }
    t.ui.assets.settle();
    _ = t.ui.assets.poll();
    var f = try t.frame(480, 320, 1);
    try render(&f, &app, Previews.screen);
    const photo = nodeOf(&f, .image, "photo.png") orelse return error.TestExpectedNode;
    try testing.expect(std.mem.startsWith(u8, photo.description, "Image, "));
    try testing.expect(nodeOf(&f, .document, "report.pdf") != null);
    const gone = nodeOf(&f, .image, "gone.png") orelse return error.TestExpectedNode;
    try testing.expectEqualStrings("Can't Preview This File. PNG image", gone.description);
    try testing.expect(app.b.?.pdf != null);
    try f.end();
}

test "builder #882: a PDF view's state is made again when its asset's document changes" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    try Pictures.add(&t.ui.assets);
    var app: Pictures = .{ .gpa = testing.allocator };
    defer app.deinit();
    {
        var f = try t.frame(480, 320, 1);
        try render(&f, &app, Pictures.screen);
        try f.end();
    }
    const first = app.doc.?.doc;
    try t.ui.assets.addBytes("report", Pictures.fixtures.pdf); // replaced: a new document
    var f = try t.frame(480, 320, 1);
    try render(&f, &app, Pictures.screen);
    try f.end();
    try testing.expect(app.doc.?.doc != first);
    try testing.expect(app.doc.?.doc == &t.ui.assets.entries.get("report").?.media.?.value.document);
}

test "builder #882: pictures, an image view and a PDF view drawn, dark and light, and audited" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    try Pictures.add(&t.ui.assets); // no io: decoded as asked, ready at once
    const golden = @import("../render/golden.zig");
    const themes = [_]@import("../core/theme.zig").Theme{ .dark, .light };
    inline for (.{ "builder_pictures_dark", "builder_pictures_light" }, 0..) |name, k| {
        t.ui.theme = themes[k];
        var app: Pictures = .{ .gpa = testing.allocator };
        defer app.deinit();
        {
            var f0 = try t.frame(360, 200, 1);
            try render(&f0, &app, Pictures.screen);
            try f0.end();
        }
        var f = try t.frame(360, 200, 1);
        try render(&f, &app, Pictures.screen);
        try f.end();
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
        var a = try @import("../core/audit.zig").audit(testing.allocator, .fromFrame(&f, b));
        defer a.deinit();
        try a.expectAccessible(.{});
    }
}

test "builder #882 review: a file's PDF reloaded in place (same address) makes the view's state again" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "r.pdf", .data = Pictures.fixtures.pdf });
    var buf: [256]u8 = undefined;
    try Pictures.add(&t.ui.assets);
    try t.ui.assets.addFile("report", try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/r.pdf", .{tmp.sub_path}));
    t.ui.assets.recheck_ms = 0;
    var app: Pictures = .{ .gpa = testing.allocator };
    defer app.deinit();
    {
        var f = try t.frame(480, 320, 1);
        try render(&f, &app, Pictures.screen);
        try f.end();
    }
    const doc = app.doc.?.doc;
    app.doc.?.max_kept = 3; // a mark: a view made again has the default
    // The same bytes written again: a new mtime, so a reload, landing in
    // the same entry (the same address) as the first.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "r.pdf", .data = Pictures.fixtures.pdf ++ "\n" });
    for (0..2) |_| {
        var f = try t.frame(480, 320, 1);
        try render(&f, &app, Pictures.screen);
        try f.end();
    }
    try testing.expectEqual(doc, app.doc.?.doc); // same address...
    try testing.expectEqual(16, app.doc.?.max_kept); // ...yet made again
}

test "builder #882 review: a PDF picture's page lives as long as the frame drawing it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    t.ui.theme = .dark;
    try Pictures.add(&t.ui.assets);
    var app: Pictures = .{ .gpa = testing.allocator };
    defer app.deinit();
    {
        var f0 = try t.frame(360, 200, 1);
        try render(&f0, &app, Pictures.screen);
        try f0.end();
    }
    var f = try t.frame(360, 200, 1);
    try render(&f, &app, Pictures.screen);
    // The frame's arena used again after the widgets: what they drew
    // must still be there. (Not red before the fix: this arena happened
    // not to reuse what the page freed; the guard stays.)
    for (0..64) |_| @memset(try f.arena.alloc(u8, 4096), 0xAA);
    try f.end();
    const b = try t.render(&f);
    defer testing.allocator.free(b.pixels);
    try @import("../render/golden.zig").expectMatches(b, "builder_pictures_dark");
}

const SharedPdf = struct {
    gpa: std.mem.Allocator,
    doc: ?w.PdfView = null,
    other: ?*const Media = null,
    fn deinit(app: *SharedPdf) void {
        if (app.doc) |*d| d.deinit();
    }
    fn twice(_: *const SharedPdf, ui: *Ui(SharedPdf)) void {
        _ = ui.root().set(.gap, .sm).mount(.{
            ui.pdfView("report", .doc).set(.label, "One").set(.height, .fixed(80)),
            ui.pdfView("report", .doc).set(.label, "Two").set(.height, .fixed(80)),
        });
    }
    fn apart(app: *const SharedPdf, ui: *Ui(SharedPdf)) void {
        _ = ui.root().set(.gap, .sm).mount(.{
            ui.pdfView("report", .doc).set(.label, "One").set(.height, .fixed(80)),
            ui.pdfView(app.other.?, .doc).set(.label, "Two").set(.height, .fixed(80)),
        });
    }
};

test "builder #882 review: two PDF views of one document sharing a binding keep its state; of two documents, an error" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    try t.ui.assets.addBytes("report", Pictures.fixtures.pdf);
    var app: SharedPdf = .{ .gpa = testing.allocator };
    defer app.deinit();
    for (0..2) |i| {
        var f = try t.frame(300, 200, 1);
        try render(&f, &app, SharedPdf.twice);
        try f.end();
        if (i == 0) app.doc.?.max_kept = 3; // a mark: a view made again has the default
    }
    try testing.expectEqual(3, app.doc.?.max_kept);
    var other = try @import("../media/load.zig").load(testing.allocator, Pictures.fixtures.pdf, .{});
    defer other.deinit(testing.allocator);
    app.other = &other;
    var f = try t.frame(300, 200, 1);
    try testing.expectError(error.PdfViewShared, render(&f, &app, SharedPdf.apart));
    try f.end();
}

const OwnPdf = struct {
    gpa: std.mem.Allocator,
    doc: ?w.PdfView = null,
    media: Media,
    fn deinit(app: *OwnPdf) void {
        if (app.doc) |*d| d.deinit();
        app.media.deinit(app.gpa);
    }
    fn screen(app: *const OwnPdf, ui: *Ui(OwnPdf)) void {
        _ = ui.root().mount(.{ui.pdfView(&app.media, .doc).set(.label, "Mine")});
    }
};

test "builder #882 review: an app's own PDF replaced at the same address makes the view again" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: OwnPdf = .{ .gpa = testing.allocator, .media = try @import("../media/load.zig").load(testing.allocator, Pictures.fixtures.pdf, .{}) };
    defer app.deinit();
    {
        var f = try t.frame(300, 200, 1);
        try render(&f, &app, OwnPdf.screen);
        try f.end();
    }
    app.doc.?.max_kept = 3; // a mark: a view made again has the default
    app.media.deinit(testing.allocator);
    app.media = try @import("../media/load.zig").load(testing.allocator, Pictures.fixtures.pdf, .{}); // the same place
    var f = try t.frame(300, 200, 1);
    try render(&f, &app, OwnPdf.screen);
    try f.end();
    try testing.expectEqual(16, app.doc.?.max_kept);
}

test "builder #741: an asset PDF reloaded while its pages are read off the frame's thread: freed once the read is done, the view made again" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "r.pdf", .data = Pictures.fixtures.pdf });
    var buf: [256]u8 = undefined;
    try Pictures.add(&t.ui.assets);
    try t.ui.assets.addFile("report", try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/r.pdf", .{tmp.sub_path}));
    t.ui.assets.recheck_ms = 0;
    t.ui.assets.io = testing.io;
    var app: Pictures = .{ .gpa = testing.allocator };
    defer app.deinit();
    var first: u64 = 0;
    for (0..12) |k| {
        if (k == 4) try tmp.dir.writeFile(testing.io, .{ .sub_path = "r.pdf", .data = Pictures.fixtures.pdf ++ "\n" });
        var f = try t.frame(480, 320, 1);
        f.io = testing.io;
        f.waker = &t.ui.waker;
        try render(&f, &app, Pictures.screen);
        try f.end();
        if (k == 3) first = app.doc.?.source;
        // The reload lands whatever the reader is doing: the old
        // document's free waits for it.
        t.ui.assets.settle();
        _ = t.ui.assets.poll();
        if (k % 2 == 0) t.ui.waker.settle(testing.io);
    }
    try testing.expect(first != 0 and app.doc.?.source != first);
    try testing.expect(app.doc.?.pages_read > 0);
}

test "#920 review: a list row or a table cell the tree gets wrong is refused before it's built: the list and table aren't left open" {
    const Bad = struct {
        gpa: std.mem.Allocator,
        picked: usize = 0,
        ratio: f32 = 0.5,
        selection: w.Selection = .{},
        sort: ?w.Sort = null,
        fn row(_: *const @This(), ui: *Ui(@This()), _: usize) Ui(@This()).Node {
            return ui.field("Two").mount(.{ ui.label("a"), ui.label("b") }).node();
        }
        fn cell(_: *const @This(), ui: *Ui(@This()), _: usize, _: usize) Ui(@This()).Node {
            return ui.split(.ratio).mount(.{ui.label("one")}).node();
        }
        fn listed(_: *const @This(), ui: *Ui(@This())) void {
            _ = ui.root().mount(.{ui.list(3, .picked, row).set(.label, "Rows").set(.height, .fixed(120))});
        }
        fn tabled(_: *const @This(), ui: *Ui(@This())) void {
            _ = ui.root().mount(.{ui.table(&.{.{ .label = "A" }}, 3, .selection, .sort, cell).set(.label, "T").set(.height, .fixed(120))});
        }
    };
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Bad = .{ .gpa = testing.allocator };
    var f = try t.frame(300, 200, 1);
    try testing.expectError(error.FieldWithoutOneControl, render(&f, &app, Bad.listed));
    try f.end(); // nothing left open
    f = try t.frame(300, 200, 1);
    try testing.expectError(error.SplitWithoutTwoPanes, render(&f, &app, Bad.tabled));
    try f.end();
}

/// #935: a dock and a dock layout, each panel the app's function's node.
const Docks = struct {
    gpa: std.mem.Allocator,
    mode: enum { dock, layout, no_center, two_centers, bad_dock, bad_layout, tall, dup, fail_after, actions, bad_actions, failing_actions, canvas } = .dock,
    /// `fail_after`: the node after the layout fails.
    fail: bool = false,
    dock_panels: [3]w.DockPanel = .{
        .{ .id = "terminal", .title = "Terminal" },
        .{ .id = "problems", .title = "Problems" },
        .{ .id = "files", .title = "Files", .edge = .left },
    },
    dock: w.Dock = .{ .panels = &.{} },
    lay_panels: [3]w.DockPanel = .{
        .{ .id = "a", .title = "A" },
        .{ .id = "b", .title = "B" },
        .{ .id = "c", .title = "C" },
    },
    layout: w.DockLayout = .{},
    note: std.ArrayList(u8) = .empty,
    low: std.ArrayList(u8) = .empty,
    log: std.ArrayList(Msg) = .empty,

    pub const Msg = union(enum) { detached: usize, cleared };
    pub fn update(app: *Docks, msg: Msg) !void {
        try app.log.append(app.gpa, msg);
    }
    /// Its dock's panels are its own: call once it's where it stays.
    fn init(app: *Docks) !void {
        app.dock = .{ .panels = &app.dock_panels };
        app.dock.areas.getPtr(.bottom).* = .{ .shown = true };
        app.layout = try .parse(if (app.mode == .tall) "(column 1 (stack 0 a) 1 (stack 0 c))" else "(row 1 (stack 0 a b) 1 (stack 0 c))", &app.lay_panels);
        if (app.mode == .dup) app.lay_panels[2].id = "a";
    }
    fn deinit(app: *Docks) void {
        app.note.deinit(app.gpa);
        app.low.deinit(app.gpa);
        app.log.deinit(app.gpa);
    }
    fn panel(app: *const Docks, ui: *Ui(Docks), i: usize) Ui(Docks).Node {
        if (app.mode == .bad_dock or app.mode == .bad_layout) return ui.field("Two").mount(.{ ui.label("a"), ui.label("b") }).node();
        // By id: a dock's indexes move with its tabs.
        const p = if (app.mode == .dock or app.mode == .bad_dock or app.mode == .no_center or app.mode == .two_centers or app.mode == .actions or app.mode == .bad_actions or app.mode == .failing_actions) app.dock_panels[i] else app.lay_panels[i];
        const body = ui.label(ui.fmt("{s} body", .{p.title}));
        // #1017: a custom node alone, no size set: it fills its panel.
        if (app.mode == .canvas) return ui.custom({}, struct {
            fn draw(_: void, _: *Frame, r: Rect) !void {
                docks_canvas = r;
            }
        }.draw).node();
        // Taller than its stack: what's past it is clipped.
        if (app.mode == .tall and std.mem.eql(u8, p.id, "a")) return ui.column().set(.cross_align, .stretch).mount(.{ ui.column().set(.height, .fixed(320)), ui.textField("Deep", .note) }).node();
        if (app.mode == .tall and std.mem.eql(u8, p.id, "c")) return ui.column().set(.cross_align, .stretch).mount(.{ body, ui.textField("Low", .low) }).node();
        if (!std.mem.eql(u8, p.id, "terminal") and !std.mem.eql(u8, p.id, "a")) return body.node();
        return ui.column().set(.cross_align, .stretch).mount(.{ body, ui.textField("Note", .note) }).node();
    }
    /// #947: the terminal's strip action.
    fn actions(app: *const Docks, ui: *Ui(Docks), i: usize) Ui(Docks).Node {
        if (app.mode == .bad_actions) return ui.field("Two").mount(.{ ui.label("a"), ui.label("b") }).node();
        // A panel whose inside fails as it's built (review of #949).
        if (app.mode == .failing_actions) return ui.panel("Strip").mount(.{ui.custom(true, struct {
            fn draw(fail: bool, _: *Frame, _: Rect) !void {
                if (fail) return error.TestFailed;
            }
        }.draw)}).node();
        if (!std.mem.eql(u8, app.dock_panels[i].id, "terminal")) return ui.row().node();
        return ui.row().mount(.{ui.button("Clear").on(.click, .cleared)}).node();
    }
    fn screen(app: *const Docks, ui: *Ui(Docks)) void {
        const root = ui.root();
        _ = switch (app.mode) {
            .dock, .bad_dock => root.mount(.{ui.dock(.dock, panel).mount(.{ui.label("Editor")})}),
            .actions, .bad_actions, .failing_actions => root.mount(.{ui.dock(.dock, panel).stripActions(actions).mount(.{ui.label("Editor")})}),
            .layout, .bad_layout, .tall, .dup, .canvas => root.mount(.{ui.dockLayout(.layout, &app.lay_panels, panel).onIndex(.detached)}),
            .no_center => root.mount(.{ui.dock(.dock, panel)}),
            .two_centers => root.mount(.{ui.dock(.dock, panel).mount(.{ ui.label("One"), ui.label("Two") })}),
            .fail_after => root.mount(.{ ui.dockLayout(.layout, &app.lay_panels, panel).onIndex(.detached), ui.custom(app.fail, struct {
                fn draw(fail: bool, _: *Frame, _: Rect) !void {
                    if (fail) return error.TestFailed;
                }
            }.draw) }),
        };
    }
    fn build(app: *Docks, f: *Frame) !void {
        try render(f, app, screen);
    }
};

fn runDocks(t: *t_ui.TestUi, app: *Docks, inject: anytype) !void {
    var win: Headless = try .open(testing.allocator, 640, 400, 1);
    defer win.close();
    inject.put(&win, t.ui.semantics);
    try t.ui.run(testing.io, &win, app, Docks.build);
}

test "builder #935: a dock builds its center and each shown area's shown panel only; a panel moved keeps its widgets' ids and focus" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator };
    defer app.deinit();
    try app.init();
    try runDocks(&t, &app, Nothing{});
    _ = try nodeIn(t.ui.semantics, .label, "Editor");
    _ = try nodeIn(t.ui.semantics, .label, "Terminal body");
    // Problems is a tab not shown, Files in an area hidden.
    try testing.expectError(error.NoNode, nodeIn(t.ui.semantics, .label, "Problems body"));
    try testing.expectError(error.NoNode, nodeIn(t.ui.semantics, .label, "Files body"));
    const note = try nodeIn(t.ui.semantics, .text_input, "Note");
    // A panel's column fills its area across.
    try testing.expect(note.bounds.w > 400);
    @import("../core/finder.zig").focus(&t.ui, note);
    // A frame with it focused, so the dock knows the area held it.
    try runDocks(&t, &app, Nothing{});
    // Moved to the right edge: the same widget, focused, now there.
    app.dock_panels[0].edge = .right;
    app.dock.areas.getPtr(.right).* = .{ .shown = true };
    try runDocks(&t, &app, Nothing{});
    const moved = try nodeIn(t.ui.semantics, .text_input, "Note");
    try testing.expectEqual(note.id, moved.id);
    try testing.expect(moved.state.focused);
    try testing.expect(moved.bounds.x > note.bounds.x);
    _ = try nodeIn(t.ui.semantics, .label, "Problems body");
    // Closed: built nowhere.
    app.dock_panels[0].closed = true;
    try runDocks(&t, &app, Nothing{});
    try testing.expectError(error.NoNode, nodeIn(t.ui.semantics, .label, "Terminal body"));
}

/// #1017: where the canvas panel's custom node was drawn.
var docks_canvas: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

test "builder #1017: a custom node alone in a dock layout's panel fills it both ways, its height unset" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator, .mode = .canvas };
    defer app.deinit();
    try app.init();
    docks_canvas = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    try runDocks(&t, &app, Nothing{});
    // The window is 400 high; the panel below its tab strip.
    try testing.expect(docks_canvas.h > 300);
    try testing.expect(docks_canvas.w > 200);
}

test "builder #935: a dock layout builds each stack's shown panel only; a panel docked elsewhere keeps its widgets' ids and focus" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator, .mode = .layout };
    defer app.deinit();
    try app.init();
    try runDocks(&t, &app, Nothing{});
    _ = try nodeIn(t.ui.semantics, .label, "A body");
    _ = try nodeIn(t.ui.semantics, .label, "C body");
    try testing.expectError(error.NoNode, nodeIn(t.ui.semantics, .label, "B body"));
    const note = try nodeIn(t.ui.semantics, .text_input, "Note");
    @import("../core/finder.zig").focus(&t.ui, note);
    try app.layout.dock(0, app.layout.stackOf(2).?, .center);
    try runDocks(&t, &app, Nothing{});
    const moved = try nodeIn(t.ui.semantics, .text_input, "Note");
    try testing.expectEqual(note.id, moved.id);
    try testing.expect(moved.state.focused);
    try testing.expect(moved.bounds.x > note.bounds.x);
    _ = try nodeIn(t.ui.semantics, .label, "B body");
    try testing.expectError(error.NoNode, nodeIn(t.ui.semantics, .label, "C body"));
}

test "builder #935: a panel detached reaches update once, with its index" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator, .mode = .layout };
    defer app.deinit();
    try app.init();
    try runDocks(&t, &app, Nothing{});
    @import("../core/finder.zig").focus(&t.ui, try nodeIn(t.ui.semantics, .text_input, "Note"));
    try runDocks(&t, &app, Nothing{});
    app.layout.command = .detach;
    try runDocks(&t, &app, Nothing{});
    try testing.expectEqual(0, app.layout.detached);
    try testing.expectEqual(null, app.layout.stackOf(0));
    // Still detached (the app hasn't opened its window): not sent again.
    try runDocks(&t, &app, Nothing{});
    try testing.expectEqualDeep(&[_]Docks.Msg{.{ .detached = 0 }}, app.log.items);
}

test "review of #940: a detach the app cleared, the same panel detached in the next frame, is heard again" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator, .mode = .layout };
    defer app.deinit();
    try app.init();
    try runDocks(&t, &app, Nothing{});
    @import("../core/finder.zig").focus(&t.ui, try nodeIn(t.ui.semantics, .text_input, "Note"));
    try runDocks(&t, &app, Nothing{});
    app.layout.command = .detach;
    try runDocks(&t, &app, Nothing{});
    try testing.expectEqual(0, app.layout.detached);
    // The app docks it back and clears it; in the next frame, detached
    // again.
    app.layout.detached = null;
    try app.layout.dockBack(0);
    app.layout.command = .detach;
    try runDocks(&t, &app, Nothing{});
    try testing.expectEqualDeep(&[_]Docks.Msg{ .{ .detached = 0 }, .{ .detached = 0 } }, app.log.items);
}

test "review of #940: a detach in a frame that fails after it reaches update the next" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator, .mode = .fail_after };
    defer app.deinit();
    try app.init();
    try runDocks(&t, &app, Nothing{});
    @import("../core/finder.zig").focus(&t.ui, try nodeIn(t.ui.semantics, .text_input, "Note"));
    try runDocks(&t, &app, Nothing{});
    app.layout.command = .detach;
    app.fail = true;
    try testing.expectError(error.TestFailed, runDocks(&t, &app, Nothing{}));
    try testing.expectEqual(0, app.layout.detached);
    try testing.expectEqual(0, app.log.items.len);
    app.fail = false;
    try runDocks(&t, &app, Nothing{});
    try testing.expectEqualDeep(&[_]Docks.Msg{.{ .detached = 0 }}, app.log.items);
}

test "review of #935: a panel moved to another area by the app keeps the focus, from an area left with others or left empty" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    for ([_]w.DockEdge{ .left, .bottom }) |from| {
        var app: Docks = .{ .gpa = testing.allocator };
        defer app.deinit();
        try app.init();
        app.dock_panels[0].edge = from;
        // From the left: Files stays there. From the bottom: Problems
        // is elsewhere (hidden), the bottom left empty.
        if (from == .bottom) app.dock_panels[1].edge = .left;
        app.dock.areas.getPtr(from).* = .{ .shown = true };
        try runDocks(&t, &app, Nothing{});
        const note = try nodeIn(t.ui.semantics, .text_input, "Note");
        @import("../core/finder.zig").focus(&t.ui, note);
        try runDocks(&t, &app, Nothing{});
        try testing.expect((try nodeIn(t.ui.semantics, .text_input, "Note")).state.focused);
        app.dock_panels[0].edge = .right;
        app.dock.areas.getPtr(.right).* = .{ .shown = true };
        try runDocks(&t, &app, Nothing{});
        try runDocks(&t, &app, Nothing{});
        const moved = try nodeIn(t.ui.semantics, .text_input, "Note");
        try testing.expectEqual(note.id, moved.id);
        try testing.expect(moved.state.focused);
    }
}

test "review of #935: an area maximized: the center isn't built, so takes no Tab and has no node" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator };
    defer app.deinit();
    try app.init();
    app.dock.areas.getPtr(.bottom).maximized = true;
    try runDocks(&t, &app, Nothing{});
    _ = try nodeIn(t.ui.semantics, .label, "Terminal body");
    try testing.expectError(error.NoNode, nodeIn(t.ui.semantics, .label, "Editor"));
}

test "review of #935: a panel taller than its stack is clipped: what's past it takes no click and no Tab" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator, .mode = .tall };
    defer app.deinit();
    try app.init();
    try runDocks(&t, &app, Nothing{});
    const deep = try nodeIn(t.ui.semantics, .text_input, "Deep");
    const low = try nodeIn(t.ui.semantics, .text_input, "Low");
    // Drawn over the lower stack's empty space, below its field.
    try testing.expect(deep.bounds.y > low.bounds.y + low.bounds.h);
    try runDocks(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .text_input, "Deep") catch unreachable).bounds);
        }
    }{});
    try runDocks(&t, &app, Nothing{});
    try testing.expect(!(try nodeIn(t.ui.semantics, .text_input, "Deep")).state.focused);
    for (0..8) |_| {
        try runDocks(&t, &app, struct {
            fn put(_: @This(), win: *Headless, _: anytype) void {
                press(win, .tab);
            }
        }{});
        try testing.expect(!(try nodeIn(t.ui.semantics, .text_input, "Deep")).state.focused);
    }
}

test "review of #935: panels sharing an id in one frame are told apart" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator, .mode = .dup };
    defer app.deinit();
    try app.init();
    try runDocks(&t, &app, Nothing{});
    var ids: [2]Id = undefined;
    var n: usize = 0;
    for (t.ui.semantics) |node| if (node.role == .text_input and std.mem.eql(u8, node.label, "Note")) {
        ids[n] = node.id;
        n += 1;
    };
    try testing.expectEqual(2, n);
    try testing.expect(ids[0] != ids[1]);
}

test "review of #935: a second panel detached while the first is still set reaches update too, and one detached in a frame that fails is heard the next" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator, .mode = .layout };
    defer app.deinit();
    try app.init();
    try runDocks(&t, &app, Nothing{});
    @import("../core/finder.zig").focus(&t.ui, try nodeIn(t.ui.semantics, .text_input, "Note"));
    try runDocks(&t, &app, Nothing{});
    app.layout.command = .detach;
    try runDocks(&t, &app, Nothing{});
    try runDocks(&t, &app, Nothing{});
    // The focus went to the stack a left: its tabs (B has no control).
    const strip = for (t.ui.semantics) |nd| {
        if (nd.state.focused) break nd;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(.tab_list, strip.role);
    try testing.expect(strip.bounds.x < (try nodeIn(t.ui.semantics, .tab, "C")).bounds.x);
    app.layout.command = .detach;
    try runDocks(&t, &app, Nothing{});
    try testing.expectEqual(1, app.layout.detached);
    try testing.expectEqualDeep(&[_]Docks.Msg{ .{ .detached = 0 }, .{ .detached = 1 } }, app.log.items);
}

test "review of #935: a panel detached in a frame that fails is heard by update once a frame works" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator, .mode = .layout };
    defer app.deinit();
    try app.init();
    try runDocks(&t, &app, Nothing{});
    @import("../core/finder.zig").focus(&t.ui, try nodeIn(t.ui.semantics, .text_input, "Note"));
    try runDocks(&t, &app, Nothing{});
    app.mode = .bad_layout;
    app.layout.command = .detach;
    try testing.expectError(error.FieldWithoutOneControl, runDocks(&t, &app, Nothing{}));
    try testing.expectEqual(0, app.layout.detached);
    try testing.expectEqual(0, app.log.items.len);
    app.mode = .layout;
    try runDocks(&t, &app, Nothing{});
    try runDocks(&t, &app, Nothing{});
    try testing.expectEqualDeep(&[_]Docks.Msg{.{ .detached = 0 }}, app.log.items);
}

test "builder #947: a dock's strip actions: the shown panel's node in its strip, its widgets' ids kept when it moves edge, its messages heard" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Docks = .{ .gpa = testing.allocator, .mode = .actions };
    defer app.deinit();
    try app.init();
    app.dock_panels[0].actions_width = 80;
    try runDocks(&t, &app, Nothing{});
    const clear = try nodeIn(t.ui.semantics, .button, "Clear");
    const bar = try nodeIn(t.ui.semantics, .tab_list, "Panels");
    try testing.expectEqual(bar.bounds.x + bar.bounds.w, clear.bounds.x);
    try testing.expect(clear.bounds.y < bar.bounds.y + bar.bounds.h);
    app.dock_panels[0].edge = .right;
    // Wide enough for its tab and the actions (review of #947: else they're left out).
    app.dock.areas.getPtr(.right).* = .{ .shown = true, .size = 0.5 };
    try runDocks(&t, &app, Nothing{});
    const moved = try nodeIn(t.ui.semantics, .button, "Clear");
    try testing.expectEqual(clear.id, moved.id);
    try testing.expect(moved.bounds.y < clear.bounds.y); // the right area's strip, at the top
    try runDocks(&t, &app, struct {
        fn put(_: @This(), win: *Headless, nodes: anytype) void {
            clickOn(win, (nodeIn(nodes, .button, "Clear") catch unreachable).bounds);
        }
    }{});
    try testing.expectEqualDeep(&[_]Docks.Msg{.cleared}, app.log.items);
}

test "builder #947: a strip action the tree gets wrong ends the dock without building another area's: nothing left open" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    // The tree wrong, or a panel in the strip failing as it's built:
    // its node and style closed too (review of #949).
    for ([_]@FieldType(Docks, "mode"){ .bad_actions, .failing_actions }) |m| {
        var app: Docks = .{ .gpa = testing.allocator, .mode = m };
        defer app.deinit();
        try app.init();
        // Two areas with room for their actions: the first fails, the
        // second's never asked for (review of #949).
        for (&app.dock_panels) |*p| p.actions_width = 40;
        app.dock.areas.getPtr(.left).* = .{ .shown = true, .size = 0.5 };
        var f = try t.frame(900, 400, 1);
        const styles = f.themes.items.len;
        if (m == .bad_actions) {
            try testing.expectError(error.FieldWithoutOneControl, render(&f, &app, Docks.screen));
        } else try testing.expectError(error.TestFailed, render(&f, &app, Docks.screen));
        try testing.expectEqual(0, f.semantics.open.items.len);
        try testing.expectEqual(styles, f.themes.items.len);
        try f.end();
    }
}

test "builder #935: a dock without one center is an error before it's built: nothing left open" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]@FieldType(Docks, "mode"){ .no_center, .two_centers }) |m| {
        var app: Docks = .{ .gpa = testing.allocator, .mode = m };
        defer app.deinit();
        try app.init();
        var f = try t.frame(480, 300, 1);
        try testing.expectError(error.DockWithoutCenter, render(&f, &app, Docks.screen));
        try f.end();
    }
}

test "builder #935: a panel the tree gets wrong is an error that ends the dock or the layout first" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]@FieldType(Docks, "mode"){ .bad_dock, .bad_layout }) |m| {
        var app: Docks = .{ .gpa = testing.allocator, .mode = m };
        defer app.deinit();
        try app.init();
        var f = try t.frame(480, 300, 1);
        try testing.expectError(error.FieldWithoutOneControl, render(&f, &app, Docks.screen));
        // Its area's region node (the layout's tab panel) closed.
        try testing.expectEqual(0, f.semantics.open.items.len);
        try f.end();
    }
}

test "builder #935: out of memory in a dock or a dock layout is an error from render, never a panic" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    // The test allocator grows or shrinks in place only at its bucket's
    // tip, so a remap's success (and an allocation more or fewer)
    // depends on what came before: refused here, every run allocates
    // alike.
    var fixed: std.testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
    for ([_]@FieldType(Docks, "mode"){ .dock, .layout, .actions }) |m| try testing.checkAllAllocationFailures(fixed.allocator(), struct {
        fn run(gpa: std.mem.Allocator, tu: *t_ui.TestUi, mode: @FieldType(Docks, "mode")) !void {
            var app: Docks = .{ .gpa = gpa, .mode = mode };
            defer app.deinit();
            try app.init();
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var f = try tu.frame(480, 300, 1);
            f.arena = arena.allocator();
            try render(&f, &app, Docks.screen);
        }
    }.run, .{ &t, m });
}

const Named = struct {
    name: []const u8 = "card",
    fn screen(app: *const Named, ui: *Ui(Named)) void {
        _ = ui.root().mount(.{
            ui.panel("Box").set(.style_name, app.name).mount(.{ui.label("Inside")}),
            ui.button("Go").set(.style_name, app.name),
        });
    }
};

/// Rects and borders drawn rounded at `r` px.
fn roundedAt(f: *const Frame, r: f32) usize {
    var n: usize = 0;
    for (f.list.commands.items) |c| switch (c) {
        .rect => |x| n += @intFromBool(x.radius.top_left == r),
        .border => |x| n += @intFromBool(x.radius.top_left == r),
        else => {},
    };
    return n;
}

test "#957: a style by name: the app's styles file's, as the style itself would draw; one it lacks draws unstyled, warned of once" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var set: @import("../core/styles.zig").Styles = .{ .arena = .init(testing.allocator), .names = &.{"card"}, .styles = &.{.{ .radius = 13, .states = .{ .hover = .{ .opacity = 0.9 } } }} };
    defer set.deinit();
    t.ui.styles = &set;
    var app: Named = .{};
    var f = try t.frame(400, 300, 1);
    try render(&f, &app, Named.screen);
    // The panel's box and the button's, each with its edge.
    try testing.expect(roundedAt(&f, 13) >= 2);
    // A card: the panel with a hover look has an id.
    const box = nodeOf(&f, .group, "Box") orelse return error.NoPanel;
    try testing.expect(box.id != .none);
    try f.end();
    app.name = "missing";
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        try render(&f, &app, Named.screen);
        try testing.expectEqual(0, roundedAt(&f, 13));
        try testing.expect((nodeOf(&f, .group, "Box") orelse return error.NoPanel).id == .none);
        try f.end();
    }
    try testing.expectEqual(@as(usize, if (@import("builtin").mode == .debug) 1 else 0), t.ui.style_missing.len);
}

const Stacked = struct {
    fn screen(_: *const Stacked, ui: *Ui(Stacked)) void {
        _ = ui.root().set(.gap, .sm).mount(.{
            ui.panel("Box").set(.width, .grow).mount(.{ ui.label("One"), ui.button("Two") }),
            ui.panel("Snug").mount(.{ui.button("A rather long label")}),
            ui.button("After"),
        });
    }
};

test "#957: a panel sized by its content holds its title, padding and children: what follows comes after it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Stacked = .{};
    var f = try t.frame(400, 300, 1);
    try render(&f, &app, Stacked.screen);
    const box = (nodeOf(&f, .group, "Box") orelse return error.NoPanel).bounds;
    const two = (nodeOf(&f, .button, "Two") orelse return error.NoButton).bounds;
    const after = (nodeOf(&f, .button, "After") orelse return error.NoButton).bounds;
    try testing.expect(two.y + two.h <= box.y + box.h);
    try testing.expect(two.x + two.w <= box.x + box.w);
    const snug = (nodeOf(&f, .group, "Snug") orelse return error.NoPanel).bounds;
    const long = (nodeOf(&f, .button, "A rather long label") orelse return error.NoButton).bounds;
    try testing.expect(long.x + long.w <= snug.x + snug.w); // its width holds its padding too
    try testing.expect(after.y >= snug.y + snug.h);
    try f.end();
}

const Airy = struct {
    fn screen(_: *const Airy, ui: *Ui(Airy)) void {
        _ = ui.root().mount(.{
            ui.panel("Box").set(.width, .grow).set(.style, .{ .line_height = 2 }).mount(.{
                ui.label("one two three four five six seven eight nine ten eleven twelve").set(.wrap, true),
            }),
        });
    }
};

test "#957: a panel sized by its content measures it in its style's tokens: a line height's lines fit inside" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Airy = .{};
    var f = try t.frame(160, 400, 1);
    try render(&f, &app, Airy.screen);
    const box = (nodeOf(&f, .group, "Box") orelse return error.NoPanel).bounds;
    const words = (nodeOf(&f, .label, "one two three four five six seven eight nine ten eleven twelve") orelse return error.NoLabel).bounds;
    try testing.expect(words.h > 3 * 2 * f.theme.text_sizes.body - 1); // lines 2× apart, wrapped
    try testing.expect(words.y + words.h <= box.y + box.h);
    try f.end();
}

const Spill = struct {
    gpa: std.mem.Allocator,
    picked: usize = 0,
    pub const Msg = union(enum) { none };
    pub fn update(_: *Spill, _: Msg) void {}
    fn row(_: *const Spill, ui: *Ui(Spill), i: usize) Ui(Spill).Node {
        return ui.label(ui.fmt("row {d}", .{i})).node();
    }
    fn screen(_: *const Spill, ui: *Ui(Spill)) void {
        _ = ui.root().set(.padding, .all(.md)).set(.gap, .sm).mount(.{
            ui.list(200, .picked, row).set(.label, "the list").set(.height, .grow),
            ui.separator(),
            ui.label("under the list"),
        });
    }
    fn build(app: *Spill, f: *Frame) !void {
        try render(f, app, screen);
    }
};

test "#1124: a list's last row, partly in view, is drawn, described and hit only inside the list" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Spill = .{ .gpa = testing.allocator };
    // A list ending halfway down a row's label (the fifteenth, from 358).
    var win: Headless = try .open(testing.allocator, 400, 404, 1);
    defer win.close();
    try t.ui.run(testing.io, &win, &app, Spill.build);
    const nodes = t.ui.semantics;
    const list = try nodeIn(nodes, .list, "the list");
    const bottom = list.bounds.y + list.bounds.h;
    const last = try nodeIn(nodes, .list_item, "row 14");
    try testing.expect(last.bounds.y < bottom and last.bounds.y + last.bounds.h > bottom);
    // What screen readers are told of it: its part inside the list.
    for (nodes) |n| if (n.role == .list_item or std.mem.startsWith(u8, n.label, "row ")) {
        const r = n.shown orelse n.bounds;
        try testing.expect(r.y + r.h <= bottom);
    };
    // Nothing of it drawn below the list: the gap above the separator is the background.
    const bg = t.ui.theme.colors.background;
    const bm = win.bitmap();
    const y0: usize = @intFromFloat(bottom);
    for (y0..y0 + 3) |y| for (8..60) |x| {
        const px = bm.pixels[y * @as(usize, @intCast(bm.width)) + x];
        try testing.expectEqual(@as(u32, 0xff000000) | (@as(u32, bg.r) << 16) | (@as(u32, bg.g) << 8) | bg.b, px);
    };
    // Nor does it take the pointer there: the row's region is cut at the list's edge.
    const in = t.ui.input.regions.items;
    for (in) |r| if (r.rect.y < bottom and r.rect.y + r.rect.h > bottom and r.rect.y >= list.bounds.y) return error.RowRegionPastTheList;
}

test "#1141: a builder widget its parent leaves no room is warned of in Debug, once" {
    if (builtin.mode != .debug) return;
    const Cramped = struct {
        pub const Msg = enum { none };
        pub fn update(_: *@This(), _: Msg) void {}
        fn screen(_: *const @This(), ui: *Ui(@This())) void {
            // A row of no width: the label in it gets none.
            _ = ui.root().mount(.{ui.row().set(.width, .fixed(0)).mount(.{ui.label("Hidden").set(.width, .{ .kind = .grow, .min = 0 })})});
        }
    };
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Cramped = .{};
    for (0..2) |_| {
        var f = try t.frame(400, 300, 1);
        try render(&f, &app, Cramped.screen);
        try f.end();
    }
    try testing.expectEqual(1, t.ui.dev_warnings);
}

test "#1143: each node built counted while counting is on, frames that skip it too" {
    const App = struct {
        show: bool = true,
        pub const Msg = enum { none };
        pub fn update(_: *@This(), _: Msg) void {}
        fn screen(app: *const @This(), ui: *Ui(@This())) void {
            if (app.show) {
                _ = ui.root().mount(.{ ui.label("Hello"), ui.label("There") });
            } else _ = ui.root().mount(.{ui.label("Hello")});
        }
    };
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: App = .{};
    t.ui.counts.set(true);
    for (0..3) |i| {
        app.show = i != 1;
        var f = try t.frame(200, 100, 1);
        try render(&f, &app, App.screen);
        try f.end();
    }
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const got = try t.ui.counts.list(arena_state.allocator());
    var there: ?@import("../core/counts.zig").Entry = null;
    var hello: u64 = 0;
    for (got) |l| {
        const text = l.entry.text[0..l.entry.text_len];
        if (std.mem.eql(u8, text, "There")) there = l.entry;
        if (std.mem.eql(u8, text, "Hello")) hello = l.entry.built;
    }
    try testing.expectEqual(3, hello);
    try testing.expectEqual(2, there.?.built);
    try testing.expectEqual(1, there.?.skipped);
    // Off: nothing counted, nothing kept.
    t.ui.counts.set(false);
    var f = try t.frame(200, 100, 1);
    try render(&f, &app, App.screen);
    try f.end();
    try testing.expectEqual(0, t.ui.counts.map.count());
}

const semantics = @import("../core/semantics.zig");

/// #1133: a component of its own state, messages and events.
const Counter1133 = struct {
    count: u32 = 0,
    pub const name = "Counter";
    pub const Msg = enum { add, reset };
    pub const Event = union(enum) { reached: u32 };
    pub fn update(self: *Counter1133, msg: Counter1133.Msg) ?Counter1133.Event {
        switch (msg) {
            .add => {
                self.count += 1;
                if (self.count == 2) return .{ .reached = 2 };
            },
            .reset => self.count = 0,
        }
        return null;
    }
    pub fn view(self: *const Counter1133, ui: *Ui(Counter1133)) Ui(Counter1133).Node {
        return ui.column().mount(.{
            ui.label(ui.fmt("{d}", .{self.count})),
            ui.button("Add").on(.click, .add),
        }).node();
    }
};

const Host1133 = struct {
    left: Counter1133 = .{},
    right: Counter1133 = .{},
    heard: std.ArrayList(u32) = .empty,
    pub const Msg = union(enum) { left: Counter1133.Event, right: Counter1133.Event };
    pub fn update(app: *Host1133, msg: Msg) !void {
        switch (msg) {
            .left => |e| try app.heard.append(testing.allocator, e.reached),
            .right => |e| try app.heard.append(testing.allocator, e.reached + 100),
        }
    }
    fn screen(_: *const Host1133, ui: *Ui(Host1133)) void {
        _ = ui.root().mount(.{ui.row().set(.width, .grow).set(.height, .grow).mount(.{
            ui.component(.left),
            ui.component(.right),
        })});
    }
};

fn buttonsNamed(f: *Frame, label: []const u8, out: []semantics.Node) usize {
    var n: usize = 0;
    for (f.semantics.nodes.items) |x| if (x.role == .button and std.mem.eql(u8, x.label, label) and n < out.len) {
        out[n] = x;
        n += 1;
    };
    return n;
}

test "#1133: components keep their own state and ids; their messages go to their own update, their events to the parent's" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Host1133 = .{};
    defer app.heard.deinit(testing.allocator);
    var f = try t.frame(400, 200, 1);
    try render(&f, &app, Host1133.screen);
    var adds: [2]semantics.Node = undefined;
    try testing.expectEqual(2, buttonsNamed(&f, "Add", &adds));
    try testing.expect(adds[0].id != adds[1].id); // two instances, two ids
    try testing.expect(nodeOf(&f, .group, "Counter") != null); // named for screen readers
    // The right one clicked twice: its count only, its event heard as .right.
    for (0..2) |_| {
        const c = center(adds[1].bounds);
        t_ui.click(&t.ui, c[0], c[1]);
        f = try t.frame(400, 200, 1);
        try render(&f, &app, Host1133.screen);
    }
    try testing.expectEqual(0, app.left.count);
    try testing.expectEqual(2, app.right.count);
    try testing.expectEqualSlices(u32, &.{102}, app.heard.items);
}

/// #1134: a component with an action of the same shortcut as the app's.
const Pane1134 = struct {
    heard: u32 = 0,
    pub const name = "Pane";
    pub const Msg = union(enum) { action: []const u8, noop };
    pub const Event = void;
    const own = [_]@import("../core/action.zig").Action{.{ .name = "pane.refresh", .label = "Refresh", .shortcut = .{ .key = .r, .mods = .{ .ctrl = true } } }};
    pub fn actions(_: *const Pane1134) []const @import("../core/action.zig").Action {
        return &own;
    }
    pub fn update(p: *Pane1134, msg: Pane1134.Msg) ?void {
        if (msg == .action) p.heard += 1;
        return null;
    }
    pub fn view(_: *const Pane1134, ui: *Ui(Pane1134)) Ui(Pane1134).Node {
        return ui.button("Here").on(.click, .noop).node();
    }
};

const Scoped1134 = struct {
    a: Pane1134 = .{},
    b: Pane1134 = .{},
    app_heard: u32 = 0,
    pub const Msg = union(enum) { action: []const u8, noop };
    const app_actions = [_]@import("../core/action.zig").Action{.{ .name = "app.refresh", .label = "Refresh All", .shortcut = .{ .key = .r, .mods = .{ .ctrl = true } } }};
    pub fn update(app: *Scoped1134, msg: Msg) void {
        if (msg == .action) app.app_heard += 1;
    }
    fn screen(_: *const Scoped1134, ui: *Ui(Scoped1134)) void {
        ui.actions(&app_actions);
        _ = ui.root().mount(.{
            ui.button("Outside").on(.click, .noop),
            ui.row().set(.height, .fixed(60)).mount(.{ ui.component(.a), ui.component(.b) }),
        });
    }
};

test "#1134: a component's shortcut fires only while the focus is inside it; outside, the app's" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Scoped1134 = .{};
    var f = try t.frame(400, 200, 1);
    try render(&f, &app, Scoped1134.screen);
    var heres: [2]semantics.Node = undefined;
    try testing.expectEqual(2, buttonsNamed(&f, "Here", &heres));
    // Focus on the second pane's button, then Ctrl+R.
    f.focus(heres[1].id);
    try f.end();
    t_ui.keyWith(&t.ui, .r, .{ .ctrl = true });
    f = try t.frame(400, 200, 1);
    try render(&f, &app, Scoped1134.screen);
    try testing.expectEqual(0, app.a.heard);
    try testing.expectEqual(1, app.b.heard);
    try testing.expectEqual(0, app.app_heard); // taken by the nearest
    try f.end();
    // Focus outside both: the app's.
    f = try t.frame(400, 200, 1);
    try render(&f, &app, Scoped1134.screen);
    f.focus((nodeOf(&f, .button, "Outside") orelse return error.NoButton).id);
    try f.end();
    t_ui.keyWith(&t.ui, .r, .{ .ctrl = true });
    f = try t.frame(400, 200, 1);
    try render(&f, &app, Scoped1134.screen);
    try testing.expectEqual(1, app.b.heard);
    try testing.expectEqual(1, app.app_heard);
    try f.end();
}

const Tabs1134 = struct {
    tab: usize = 0,
    pub const Msg = enum { noop };
    pub fn update(_: *Tabs1134, _: Msg) void {}
    fn screen(_: *const Tabs1134, ui: *Ui(Tabs1134)) void {
        _ = ui.root().mount(.{ui.tabs(&.{ "One", "Two" }, .tab).mount(.{
            ui.scroll().set(.height, .fixed(50)).mount(.{ui.label("Long page")}),
            ui.label("Other"),
        })});
    }
};

test "#1134: a tab not shown keeps its widgets' state until shown again" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Tabs1134 = .{};
    var f = try t.frame(300, 200, 1);
    try render(&f, &app, Tabs1134.screen);
    try f.end();
    const with_one = t.ui.store.entries.count();
    // Page two shown for a few frames: page one's state stays.
    app.tab = 1;
    for (0..3) |_| {
        f = try t.frame(300, 200, 1);
        try render(&f, &app, Tabs1134.screen);
        try f.end();
    }
    try testing.expect(with_one > 0);
    try testing.expect(t.ui.store.entries.count() >= with_one);
}

const Nav1135 = struct {
    const Home = struct {
        pub fn title(_: *const Home) []const u8 {
            return "Home";
        }
    };
    const FormPage = struct {
        dirty: bool = false,
        pub fn title(_: *const FormPage) []const u8 {
            return "Form";
        }
        pub fn canLeave(f: *const FormPage) bool {
            return !f.dirty;
        }
    };
    const Route = union(enum) { home: Home, form: FormPage };
    router: @import("../core/router.zig").Router(Route, 4) = .init(testing.allocator, .{ .home = .{} }),
    pub const Msg = enum { open };
    pub fn update(app: *Nav1135, f: *Frame, msg: Msg) !void {
        switch (msg) {
            .open => try app.router.push(f, .{ .form = .{ .dirty = true } }),
        }
    }
    fn page(app: *const Nav1135, ui: *Ui(Nav1135), depth: usize) Ui(Nav1135).Node {
        const r: *@TypeOf(@constCast(app).router) = @constCast(&app.router);
        return switch (r.at(depth).*) {
            .home => ui.button("Open").on(.click, .open).node(),
            .form => ui.label("Editing").node(),
        };
    }
    fn screen(_: *const Nav1135, ui: *Ui(Nav1135)) void {
        _ = ui.root().mount(.{ui.navigation(.router, page)});
    }
};

test "#1135: a navigation node over a router: a page pushed by a message, Back refused while its route won't leave, then popped" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Nav1135 = .{};
    defer app.router.deinit();
    var f = try t.frame(400, 300, 1);
    try render(&f, &app, Nav1135.screen);
    const open = center((nodeOf(&f, .button, "Open") orelse return error.NoButton).bounds);
    try f.end();
    t_ui.click(&t.ui, open[0], open[1]);
    f = try t.frame(400, 300, 1);
    try render(&f, &app, Nav1135.screen);
    try f.end();
    try testing.expectEqual(2, app.router.len);
    // The form is dirty: Back is there but disabled, Alt+Left does nothing.
    f = try t.frame(400, 300, 1);
    try render(&f, &app, Nav1135.screen);
    const back = nodeOf(&f, .button, "Back") orelse return error.NoBack;
    try testing.expect(back.state.disabled);
    try f.end();
    app.router.top().form.dirty = false;
    // A frame with Back enabled, then its click.
    f = try t.frame(400, 300, 1);
    try render(&f, &app, Nav1135.screen);
    try f.end();
    t_ui.click(&t.ui, center(back.bounds)[0], center(back.bounds)[1]);
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        try render(&f, &app, Nav1135.screen);
        try f.end();
    }
    try testing.expectEqual(1, app.router.len);
}

test "#1133 review: a component with no messages (Msg = enum {}, Event = void) mounts and draws" {
    const Quiet = struct {
        pub const name = "Quiet";
        pub const Msg = enum {};
        pub const Event = void;
        pub fn update(_: *@This(), m: Msg) ?void {
            switch (m) {}
        }
        pub fn view(_: *const @This(), ui: *Ui(@This())) Ui(@This()).Node {
            return ui.label("Read only").node();
        }
    };
    const Host = struct {
        quiet: Quiet = .{},
        pub const Msg = enum { none };
        pub fn update(_: *@This(), _: Msg) void {}
        fn screen(_: *const @This(), ui: *Ui(@This())) void {
            _ = ui.root().mount(.{ui.component(.quiet)});
        }
    };
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Host = .{};
    var f = try t.frame(200, 100, 1);
    try render(&f, &app, Host.screen);
    try testing.expect(nodeOf(&f, .label, "Read only") != null);
    try f.end();
}

const Split1136 = struct {
    const Place = struct {
        name: []const u8,
        pub fn title(p: *const Place) []const u8 {
            return p.name;
        }
    };
    const Route = union(enum) { place: Place };
    router: @import("../core/router.zig").Router(Route, 4) = .init(testing.allocator, .{ .place = .{ .name = "Inbox" } }),
    pub const Msg = enum { work };
    pub fn update(app: *Split1136, msg: Msg) void {
        switch (msg) {
            .work => app.router.reset(.{ .place = .{ .name = "Work" } }),
        }
    }
    fn sidebar(_: *const Split1136, ui: *Ui(Split1136)) Ui(Split1136).Node {
        return ui.column().mount(.{ui.button("Go to Work").on(.click, .work)}).node();
    }
    fn page(app: *const Split1136, ui: *Ui(Split1136), depth: usize) Ui(Split1136).Node {
        const r = @constCast(&app.router);
        return ui.label(ui.fmt("Page {s}", .{r.at(depth).place.name})).node();
    }
    fn screen(_: *const Split1136, ui: *Ui(Split1136)) void {
        _ = ui.root().mount(.{ui.navigationSplit(.router, sidebar, page)});
    }
};

test "#1136: a split navigation side by side when wide; folded when narrow, the detail over the sidebar once chosen, Back to it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Split1136 = .{};
    defer app.router.deinit();
    var f = try t.frame(800, 300, 1);
    try render(&f, &app, Split1136.screen);
    try testing.expect(nodeOf(&f, .button, "Go to Work") != null);
    try testing.expect(nodeOf(&f, .label, "Page Inbox") != null);
    try f.end();
    // Narrow: the sidebar alone.
    f = try t.frame(400, 300, 1);
    try render(&f, &app, Split1136.screen);
    const go = center((nodeOf(&f, .button, "Go to Work") orelse return error.NoButton).bounds);
    try testing.expect(nodeOf(&f, .label, "Page Inbox") == null);
    try f.end();
    t_ui.click(&t.ui, go[0], go[1]);
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        try render(&f, &app, Split1136.screen);
        try f.end();
    }
    f = try t.frame(400, 300, 1);
    try render(&f, &app, Split1136.screen);
    try testing.expect(nodeOf(&f, .label, "Page Work") != null);
    try testing.expect(nodeOf(&f, .button, "Go to Work") == null);
    const back = center((nodeOf(&f, .button, "Back") orelse return error.NoBack).bounds);
    try f.end();
    t_ui.click(&t.ui, back[0], back[1]);
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        try render(&f, &app, Split1136.screen);
        try f.end();
    }
    f = try t.frame(400, 300, 1);
    try render(&f, &app, Split1136.screen);
    try testing.expect(nodeOf(&f, .button, "Go to Work") != null);
    try f.end();
}

const Mods1138 = struct {
    plain: u32 = 0,
    shifted: u32 = 0,
    right: u32 = 0,
    first: u32 = 0,
    pub const Msg = enum { plain, shifted, right, first };
    pub fn update(app: *Mods1138, msg: Msg) void {
        switch (msg) {
            .plain => app.plain += 1,
            .shifted => app.shifted += 1,
            .right => app.right += 1,
            .first => app.first += 1,
        }
    }
    fn screen(_: *const Mods1138, ui: *Ui(Mods1138)) void {
        _ = ui.root().mount(.{
            ui.button("Plain").onWith(.click, .plain, .{ .mods = .{} }),
            ui.button("Shifted").onWith(.click, .shifted, .{ .mods = .{ .shift = true }, .match = .at_least }),
            ui.button("Menu").onWith(.click, .right, .{ .button = .secondary }),
            ui.button("Once").onWith(.click, .first, .{ .once = true }),
        });
    }
};

fn clickMods(ui: *Ui_, x: f32, y: f32, b: @import("../platform/event.zig").Event.MouseButton, mods: @import("../platform/key.zig").Mods) void {
    ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    ui.addEvent(.{ .pointer_button = .{ .button = b, .pressed = true, .x = x, .y = y, .mods = mods } });
    ui.addEvent(.{ .pointer_button = .{ .button = b, .pressed = false, .x = x, .y = y, .mods = mods } });
}

test "#1138: .onWith holds a message to its modifiers, exact or at least; a right click over a button; once only" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: Mods1138 = .{};
    var f = try t.frame(300, 300, 1);
    try render(&f, &app, Mods1138.screen);
    const plain = center((nodeOf(&f, .button, "Plain") orelse return error.No).bounds);
    const shifted = center((nodeOf(&f, .button, "Shifted") orelse return error.No).bounds);
    const menu = center((nodeOf(&f, .button, "Menu") orelse return error.No).bounds);
    const once = center((nodeOf(&f, .button, "Once") orelse return error.No).bounds);
    try f.end();
    // A Shift+click on each of the first two: Plain (exact, none) not
    // sent, Shifted (at least Shift) sent. Clicks in later frames alone.
    const shift: @import("../platform/key.zig").Mods = .{ .shift = true, .ctrl = true };
    for ([_][2]f32{ plain, shifted }) |c| {
        clickMods(&t.ui, c[0], c[1], .left, shift);
        f = try t.frame(300, 300, 1);
        try render(&f, &app, Mods1138.screen);
        try f.end();
    }
    try testing.expectEqual(0, app.plain);
    try testing.expectEqual(1, app.shifted);
    // A left click on Menu sends nothing; a right one does.
    for ([_]@import("../platform/event.zig").Event.MouseButton{ .left, .right }) |b| {
        clickMods(&t.ui, menu[0], menu[1], b, .{});
        f = try t.frame(300, 300, 1);
        try render(&f, &app, Mods1138.screen);
        try f.end();
    }
    try testing.expectEqual(1, app.right);
    for (0..3) |_| {
        t_ui.click(&t.ui, once[0], once[1]);
        f = try t.frame(300, 300, 1);
        try render(&f, &app, Mods1138.screen);
        try f.end();
    }
    try testing.expectEqual(1, app.first);
}

test "builder #1157: a container's clip: its inside drawn in a group clipped to its box and pointed at only within it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const App = struct {
        pub const Msg = enum { hit };
        hits: u32 = 0,
        pub fn update(app: *@This(), msg: Msg) void {
            _ = msg;
            app.hits += 1;
        }
        fn screen(_: *const @This(), ui: *Ui(@This())) void {
            _ = ui.root().mount(.{
                ui.column().set(.clip, true).set(.width, .fixed(40)).set(.height, .fixed(20)).mount(.{
                    ui.button("Wide").set(.width, .fixed(120)).set(.height, .fixed(20)).on(.click, .hit),
                }),
            });
        }
    };
    var app: App = .{};
    var f = try t.frame(200, 100, 1);
    try render(&f, &app, App.screen);
    var groups: usize = 0;
    for (f.list.commands.items) |c| groups += @intFromBool(c == .push_group and c.push_group.clip != null);
    try testing.expect(groups >= 1);
    const in = f.input.?;
    for (in.next.items) |r| try testing.expect(r.rect.x + r.rect.w <= 40 + 0.5);
    try f.end();
}
