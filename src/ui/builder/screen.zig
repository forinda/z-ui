// SPDX-License-Identifier: MIT

//! Screens as files (#850): the builder's nodes (`builder.zig`) written
//! in ZON (https://ziglang.org/documentation/master/#ZON), Zig's own
//! data syntax, for a design tool to read and write and an app to show:
//!
//! ```zig
//! // home.zon
//! .{ .column = .{ .padding = .xl, .gap = .lg, .children = .{
//!     .{ .label = .{ .text = "Projects", .role = .title } },
//!     .{ .checkbox = .{ .text = "Save automatically", .bind = .autosave } },
//!     .{ .button = .{ .text = "Settings", .on_click = .open_settings } },
//!     .{ .slot = .projects },
//! } } }
//! ```
//!
//! `Screen(App)` is the file's type: a node is one kind (the layouts,
//! controls, fields, pickers, containers, preference rows and tab
//! bars whose props and bindings ZON spells: `spec` lists them, #867)
//! holding the props `.set` takes, by the same names, a `style`
//! among them, or a `slot` the app fills with a chain (lists, tables,
//! menus, conditions: what a file can't say). Icons by name (`.icon =
//! .save`): `App.icons`' declarations, so only those are compiled in.
//! Its text (`text`, `title`, `labels`), its binding (`bind`: a field of `App` of the
//! type the kind binds, so a wrong one is an unknown name), its
//! messages (`on_click`, `on_change`, `on_submit`, `on_close`: values
//! of `App.Msg`) and its `children`. Values a chain writes with a
//! function are spelled out: sizes `.grow`, `.{ .fixed = 80 }`, tracks
//! `.{ .fr = 1 }`, padding `.xl` or `.{ .sides = .{ .left = .sm } }`,
//! spacing `.md` or `.{ .pixels = 6 }`.
//!
//! `@import("home.zon")` checks it all at compile time; `load` reads
//! the same format at run time (untrusted: bounded, every error a
//! `std.zon.parse.Diagnostics` naming where), `write` writes it back.
//! `show` draws either through `builder.render`.

const std = @import("std");
const builder = @import("builder.zig");
const layout = @import("../core/layout.zig");
const Frame = @import("../core/Ui.zig").Frame;

const Kind = builder.Kind;
const Props = builder.Props;

// ponytail: customs, lists, tables, menus, docks and the standard
// dialogs aren't in files (a slot builds them: they take functions or
// pointers). A file read again when it changes: `live.zig` (#725).

/// A size in a file: `.fit`, `.grow`, `.{ .fixed = 80 }`, `.{ .percent
/// = 50 }`, or any `layout.Size` as `.{ .size = .{ ... } }`.
pub const Size = union(enum) {
    fit,
    grow,
    fixed: f32,
    percent: f32,
    size: layout.Size,

    fn of(s: Size) layout.Size {
        return switch (s) {
            .fit => .fit,
            .grow => .grow,
            .fixed => |v| .fixed(v),
            .percent => |v| .{ .kind = .percent, .value = v },
            .size => |v| v,
        };
    }
};

/// A grid track in a file: `.fit`, `.{ .fr = 1 }`, `.{ .fixed = 60 }`,
/// or any `layout.Track` as `.{ .track = .{ ... } }`.
pub const Track = union(enum) {
    fit,
    fr: f32,
    fixed: f32,
    track: layout.Track,

    fn of(t: Track) layout.Track {
        return switch (t) {
            .fit => .fit,
            .fr => |v| .fr(v),
            .fixed => |v| .fixed(v),
            .track => |v| v,
        };
    }
};

/// Padding in a file: one `Space` on every side (`.xl`, `.{ .pixels =
/// 6 }`), or each side as `.{ .sides = .{ .left = .sm, ... } }`.
pub const Padding = union(enum) {
    xs,
    sm,
    md,
    lg,
    xl,
    xxl,
    pixels: f32,
    sides: builder.Padding,

    fn of(p: Padding) builder.Padding {
        return switch (p) {
            .sides => |v| v,
            .pixels => |v| .all(.px(v)),
            inline else => |_, tag| .all(@unionInit(builder.Space, @tagName(tag), {})),
        };
    }
};

/// A screen file's type for `App`: one node, the screen's root (it
/// fills the window's client area, as `Ui.root` does). Its kinds are
/// those whose props and bindings ZON spells (#850, #867).
pub fn Screen(comptime App: type) type {
    return union(enum) {
        const This = @This();
        row: Node(App, .row, This),
        column: Node(App, .column, This),
        grid: Node(App, .grid, This),
        label: Node(App, .label, This),
        button: Node(App, .button, This),
        icon_button: Node(App, .icon_button, This),
        icon: Node(App, .icon, This),
        checkbox: Node(App, .checkbox, This),
        @"switch": Node(App, .@"switch", This),
        segmented: Node(App, .segmented, This),
        text_field: Node(App, .text_field, This),
        dialog: Node(App, .dialog, This),
        tabs: Node(App, .tabs, This),
        radio_group: Node(App, .radio_group, This),
        toggle_button: Node(App, .toggle_button, This),
        slider: Node(App, .slider, This),
        number_field: Node(App, .number_field, This),
        search_field: Node(App, .search_field, This),
        progress: Node(App, .progress, This),
        progress_ring: Node(App, .progress_ring, This),
        spinner: Node(App, .spinner, This),
        separator: Node(App, .separator, This),
        field: Node(App, .field, This),
        combobox: Node(App, .combobox, This),
        dropdown: Node(App, .dropdown, This),
        date_field: Node(App, .date_field, This),
        time_field: Node(App, .time_field, This),
        calendar: Node(App, .calendar, This),
        color_button: Node(App, .color_button, This),
        color_picker: Node(App, .color_picker, This),
        text_area: Node(App, .text_area, This),
        scroll: Node(App, .scroll, This),
        panel: Node(App, .panel, This),
        split: Node(App, .split, This),
        expander: Node(App, .expander, This),
        view_stack: Node(App, .view_stack, This),
        info_bar: Node(App, .info_bar, This),
        status_bar: Node(App, .status_bar, This),
        preferences_group: Node(App, .preferences_group, This),
        action_row: Node(App, .action_row, This),
        switch_row: Node(App, .switch_row, This),
        combo_row: Node(App, .combo_row, This),
        entry_row: Node(App, .entry_row, This),
        spin_row: Node(App, .spin_row, This),
        button_row: Node(App, .button_row, This),
        tab_bar: Node(App, .tab_bar, This),
        picture: Node(App, .picture, This),
        image_view: Node(App, .image_view, This),
        pdf_view: Node(App, .pdf_view, This),
        preview: Node(App, .preview, This),
        /// Filled by the app's function of that name (`App.Slot`).
        slot: SlotOf(App),
    };
}

/// What a file's node of a kind holds besides its props: its text
/// (under `text`'s name), labels, binding, icon, children.
const Spec = struct {
    text: ?[:0]const u8 = null,
    labels: bool = false,
    bind: ?type = null,
    /// A binding that may be left out (a check showing `.checked`).
    optional: bool = false,
    icon: bool = false,
    /// An asset by name (#882): `App.assets`' when it has them.
    asset: bool = false,
    children: bool = false,
};

fn spec(comptime k: Kind) Spec {
    const Date = @import("../time/calendar.zig").PlainDate;
    const Time = @import("../time/calendar.zig").PlainTime;
    const Color = @import("../render/color.zig").Color;
    const List = std.ArrayList(u8);
    return switch (k) {
        .row, .column, .grid, .scroll => .{ .children = true },
        .label, .button, .action_row, .button_row => .{ .text = "text" },
        .icon_button => .{ .text = "text", .icon = true },
        .icon => .{ .icon = true },
        .checkbox, .@"switch", .toggle_button => .{ .text = "text", .bind = bool, .optional = true },
        .segmented, .tabs, .radio_group, .tab_bar => .{ .labels = true, .bind = usize },
        .view_stack => .{ .labels = true, .bind = usize, .children = true },
        .dropdown, .combo_row => .{ .text = "text", .labels = true, .bind = usize },
        .text_field, .search_field, .text_area => .{ .bind = List },
        .combobox => .{ .labels = true, .bind = List },
        .slider => .{ .text = "text", .bind = f32 },
        .number_field => .{ .bind = f64 },
        .spin_row => .{ .text = "text", .bind = f64 },
        .entry_row => .{ .text = "text", .bind = List },
        .switch_row => .{ .text = "text", .bind = bool },
        .info_bar => .{ .text = "text", .bind = bool },
        .dialog, .expander => .{ .text = "title", .bind = bool, .children = true },
        .panel, .preferences_group => .{ .text = "title", .children = true },
        .field => .{ .text = "text", .children = true },
        .split => .{ .bind = f32, .children = true },
        .date_field, .calendar => .{ .bind = ?Date },
        .time_field => .{ .bind = Time },
        .color_button, .color_picker => .{ .bind = Color },
        .progress, .progress_ring, .spinner, .separator, .status_bar => .{},
        .picture, .image_view => .{ .asset = true },
        .pdf_view => .{ .asset = true, .bind = ?@import("../widgets/widgets.zig").PdfView },
        .preview => .{ .asset = true, .bind = ?@import("../widgets/widgets.zig").Preview },
        else => @compileError("builder: no file holds a " ++ @tagName(k)),
    };
}

fn ownRoom(comptime k: Kind) bool {
    return switch (k) {
        .scroll, .panel, .split, .expander, .view_stack, .preferences_group => true,
        else => false,
    };
}

fn usable(comptime App: type, comptime k: Kind) bool {
    const sp = spec(k);
    if (sp.icon and @typeInfo(Icons(App)).@"enum".field_names.len == 0) return false;
    if (sp.bind) |B| if (!sp.optional and @typeInfo(Bound(App, B)).@"enum".field_names.len == 0) return false;
    return true;
}

/// The icons a file names: `App.icons`' declarations (`pub const
/// icons = struct { pub const save = zui.icons.lucide.save; }`), so
/// only those are compiled in.
pub fn Icons(comptime App: type) type {
    comptime {
        if (!@hasDecl(App, "icons")) return enum {};
        const decls = std.meta.declarations(App.icons);
        if (decls.len == 0) return enum {};
        var names: [decls.len][:0]const u8 = undefined;
        for (&names, decls) |*n, d| n.* = d;
        const I = std.math.IntFittingRange(0, decls.len - 1);
        var values: [decls.len]I = undefined;
        for (&values, 0..) |*v, i| v.* = i;
        return @Enum(I, .exhaustive, &names, &values);
    }
}

/// An asset a file names (#882): one of `App.assets`' `zui.media.Embedded`
/// declarations (a set `assetSet` made, registered by `addEmbedded`)
/// when App has them, so a name it lacks doesn't compile; else any name.
pub fn AssetName(comptime App: type) type {
    comptime {
        if (!@hasDecl(App, "assets")) return []const u8;
        const Embedded = @import("../media/load.zig").Embedded;
        var names: []const [:0]const u8 = &.{};
        for (std.meta.declarations(App.assets)) |d| {
            if (@TypeOf(@field(App.assets, d)) == Embedded) names = names ++ .{d};
        }
        if (names.len == 0) return []const u8;
        const I = std.math.IntFittingRange(0, names.len - 1);
        var values: [names.len]I = undefined;
        for (&values, 0..) |*v, i| v.* = i;
        return @Enum(I, .exhaustive, names, &values);
    }
}

fn assetName(comptime App: type, a: AssetName(App)) []const u8 {
    if (AssetName(App) == []const u8) return a;
    return switch (a) {
        inline else => |t| @field(App.assets, @tagName(t)).name,
    };
}

/// An optional asset's name, empty for none (#1130: its `.src` used).
fn assetOr(comptime App: type, a: ?AssetName(App)) []const u8 {
    return if (a) |x| assetName(App, x) else "";
}

fn iconOf(comptime App: type, i: Icons(App)) @import("../icons/icons.zig").Icon {
    return switch (i) {
        inline else => |t| @field(App.icons, @tagName(t)),
    };
}

fn SlotOf(comptime App: type) type {
    // An app without slots: `void` (ZON can't parse an empty enum), a
    // `.slot` refused by `load` and by `show`.
    return if (@hasDecl(App, "Slot")) App.Slot else void;
}

/// The fields of `App` of type `T`, as an enum: what a kind binding a
/// `T` takes.
pub fn Bound(comptime App: type, comptime T: type) type {
    comptime {
        const info = @typeInfo(App).@"struct";
        var names: []const [:0]const u8 = &.{};
        for (info.field_names, info.field_types) |n, F| {
            if (F == T) names = names ++ .{n};
        }
        if (names.len == 0) return enum {};
        const I = std.math.IntFittingRange(0, names.len - 1);
        var values: [names.len]I = undefined;
        for (&values, 0..) |*v, i| v.* = i;
        return @Enum(I, .exhaustive, names, &values);
    }
}

/// A node of kind `k` in a file: `k`'s props a file can hold, then its
/// text, binding, messages and children.
fn Node(comptime App: type, comptime k: Kind, comptime N: type) type {
    comptime {
        // A kind `App` can't bind (no field of its type, no icons): a
        // node of it names what's missing and builds nothing.
        if (!usable(App, k)) return struct { @"App has no field (or icon) this kind needs": bool };
        var names: []const [:0]const u8 = &.{};
        var types: []const type = &.{};
        var attrs: []const std.lang.Type.Struct.FieldAttributes = &.{};
        @setEvalBranchQuota(50_000);
        const info = @typeInfo(Props(k)).@"struct";
        for (info.field_names, info.field_types, info.field_attrs) |n, T, a| {
            // A slider's or number field's bounds are numbers a file
            // holds; a date's are left out.
            const bounds = (std.mem.eql(u8, n, "min") or std.mem.eql(u8, n, "max")) and (T == f32 or T == f64);
            if (left_out(n) and !bounds) continue;
            const F = FileType(T) orelse continue;
            names = names ++ .{n};
            types = types ++ .{F};
            const fa: std.lang.Type.Struct.FieldAttributes = if (F == T) a else .{ .default_value_ptr = fileDefault(k, n, F) };
            attrs = attrs ++ .{fa};
        }
        const sp = spec(k);
        if (sp.icon) {
            names = names ++ .{"icon"};
            types = types ++ .{Icons(App)};
            attrs = attrs ++ .{none};
        }
        if (sp.asset) {
            // #1130: optional, a `.src` (a path or a URL) standing for it.
            names = names ++ .{"asset"};
            types = types ++ .{?AssetName(App)};
            attrs = attrs ++ .{withDefault(?AssetName(App), null)};
        }
        if (sp.text) |t| {
            names = names ++ .{t};
            types = types ++ .{[]const u8};
            attrs = attrs ++ .{if (k == .dialog or k == .panel) withDefault([]const u8, "") else none};
        }
        if (sp.labels) {
            names = names ++ .{"labels"};
            types = types ++ .{[]const []const u8};
            attrs = attrs ++ .{none};
        }
        if (sp.bind) |B| {
            names = names ++ .{"bind"};
            if (sp.optional) {
                types = types ++ .{?Bound(App, B)};
                attrs = attrs ++ .{withDefault(?Bound(App, B), null)};
            } else {
                types = types ++ .{Bound(App, B)};
                attrs = attrs ++ .{none};
            }
        }
        if (@hasDecl(App, "Msg")) for (@typeInfo(builder.Event(k)).@"enum".field_names) |e| {
            names = names ++ .{"on_" ++ e};
            types = types ++ .{?App.Msg};
            attrs = attrs ++ .{withDefault(?App.Msg, null)};
        };
        switch (k) {
            .row, .column, .grid, .dialog, .tabs, .field, .scroll, .panel, .split, .expander, .view_stack, .preferences_group => {
                names = names ++ .{"children"};
                types = types ++ .{[]const N};
                // Always written (`.{}` for none): a default would need
                // the screen's type before it's made.
                attrs = attrs ++ .{none};
            },
            else => {},
        }
        for (names, 0..) |n, i| for (names[0..i]) |m| if (std.mem.eql(u8, n, m)) @compileError("builder: a file's " ++ @tagName(k) ++ " has two fields named " ++ n);
        return @Struct(.auto, null, names, types[0..types.len], attrs[0..attrs.len]);
    }
}

const Attrs = std.lang.Type.Struct.FieldAttributes;
const none: Attrs = .{};

fn withDefault(comptime T: type, comptime v: T) Attrs {
    return .{ .default_value_ptr = valuePtr(T, v) };
}

fn valuePtr(comptime T: type, comptime v: T) *const anyopaque {
    return @ptrCast(&struct {
        const x: T = v;
    }.x);
}

fn styleEmpty(v: anytype) bool {
    return if (@hasDecl(@TypeOf(v), "isEmpty")) v.isEmpty() else false;
}

/// Props a file doesn't hold: a style (a theme's work, and more types
/// than std.zon's checks take), a label's highlight spans, a tab's icons.
fn left_out(comptime name: []const u8) bool {
    for ([_][]const u8{ "highlight", "icons", "spans", "shortcuts", "at", "pixels", "badge", "suffix", "icon", "actions", "select", "folds", "swatches", "min", "max", "today", "names", "spin", "asset", "media", "fallback", "features" }) |o| if (std.mem.eql(u8, name, o)) return true;
    return false;
}

/// A prop's type in a file: its own if ZON can hold it, the file's
/// spelling of a size, track or padding, else none (left out).
fn FileType(comptime T: type) ?type {
    if (T == layout.Size) return Size;
    if (T == []const layout.Track) return []const Track;
    if (T == builder.Padding) return Padding;
    return if (zonable(T)) T else null;
}

fn fileDefault(comptime k: Kind, comptime n: []const u8, comptime F: type) *const anyopaque {
    // A status bar's maker sizes it: a line high, the whole width.
    if (F == Size and k == .status_bar) {
        if (comptime std.mem.eql(u8, n, "width")) return valuePtr(Size, .grow);
        if (comptime std.mem.eql(u8, n, "height")) return valuePtr(Size, .{ .fixed = 24 });
    }
    if (F == Size) return valuePtr(Size, .fit);
    if (F == []const Track) return valuePtr([]const Track, &.{});
    if (F == Padding) return valuePtr(Padding, .{ .pixels = 0 });
    unreachable;
}

/// Whether ZON holds a `T`: plain data, no pointers but slices.
fn zonable(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .void => true,
        // An id's `_`: ZON writes no value of a non-exhaustive enum.
        .@"enum" => |e| e.mode == .exhaustive,
        .optional => |o| zonable(o.child),
        .array => |a| zonable(a.child),
        .pointer => |p| p.size == .slice and p.attrs.@"const" and zonable(p.child),
        .@"struct" => |s| for (s.field_types) |F| {
            if (!zonable(F)) break false;
        } else true,
        .@"union" => |u| u.tag_type != null and for (u.field_types) |F| {
            if (!zonable(F)) break false;
        } else true,
        else => false,
    };
}

/// Draws `screen` (a file's, imported or `load`ed) for `app` as
/// `builder.render` draws a chain: `slots` holds a function
/// `fn (*const App, *builder.Ui(App)) builder.Ui(App).Node` for each
/// of `App.Slot`'s names.
pub fn show(f: *Frame, app: anytype, screen: Screen(@TypeOf(app.*)), slots: anytype) !void {
    var origin: builder.Origin = .screen;
    return showFrom(f, app, screen, slots, &origin);
}

/// `show`, telling where an error came from (`builder.renderFrom`).
pub fn showFrom(f: *Frame, app: anytype, screen: Screen(@TypeOf(app.*)), slots: anytype, origin: *builder.Origin) !void {
    const App = @TypeOf(app.*);
    if (@hasDecl(App, "Slot")) inline for (@typeInfo(App.Slot).@"enum".field_names) |n| {
        if (!@hasField(@TypeOf(slots), n)) @compileError("builder: slot " ++ n ++ " has no function in show's slots");
    };
    // A dialog is built over a screen, not as one.
    if (screen == .dialog) return error.DialogRoot;
    const Ctx = struct { screen: *const Screen(App), slots: @TypeOf(slots) };
    return builder.renderFrom(f, app, Ctx{ .screen = &screen, .slots = slots }, struct {
        fn call(c: Ctx, a: *const App, ui: *builder.Ui(App)) void {
            // The root fills the client area, as `Ui.root`'s does.
            const top = make(App, ui, a, c.slots, c.screen.*).set(.width, .grow).set(.height, .grow);
            // A slot at the root may give a dialog too.
            if (top.any.kind == .dialog) {
                ui.failed = ui.failed orelse error.DialogRoot;
                return;
            }
            if (!top.any.dead) ui.top = top.any;
        }
    }.call, origin);
}

/// The builder's node for a file's node `n`, its children under it.
fn make(comptime App: type, ui: *builder.Ui(App), app: *const App, slots: anytype, n: Screen(App)) builder.Ui(App).Node {
    const Field = std.meta.FieldEnum(App);
    switch (n) {
        .slot => |s| if (comptime SlotOf(App) == void) {
            ui.failed = ui.failed orelse error.NoSlots;
            return ui.row().node();
        } else switch (s) {
            inline else => |tag| return @field(slots, @tagName(tag))(app, ui),
        },
        inline else => |fp, tag| {
            const k = comptime @field(Kind, @tagName(tag));
            if (comptime !usable(App, k)) {
                ui.failed = ui.failed orelse error.KindUnavailable;
                return ui.row().node();
            }
            var node = try_make: {
                const sp = comptime spec(k);
                if (comptime sp.bind == null) break :try_make makeKind(App, ui, k, fp, {});
                if (comptime sp.optional) {
                    if (fp.bind) |b| switch (b) {
                        inline else => |t| break :try_make makeKind(App, ui, k, fp, @field(Field, @tagName(t))),
                    };
                    break :try_make makeKind(App, ui, k, fp, null);
                }
                switch (fp.bind) {
                    inline else => |t| break :try_make makeKind(App, ui, k, fp, @field(Field, @tagName(t))),
                }
            };
            const info = @typeInfo(Props(k)).@"struct";
            inline for (info.field_names) |name| {
                if (comptime @hasField(@TypeOf(fp), name) and !std.mem.eql(u8, name, "asset")) {
                    const v = toProp(ui, @field(fp, name));
                    // An empty style leaves the kind's default (`.kinds`) in place.
                    const keep = comptime std.mem.eql(u8, name, "style");
                    if (!keep or !styleEmpty(v)) node = node.set(@field(std.meta.FieldEnum(Props(k)), name), v);
                }
            }
            if (comptime @hasDecl(App, "Msg")) inline for (@typeInfo(builder.Event(k)).@"enum".field_names) |e| {
                if (@field(fp, "on_" ++ e)) |m| node = node.on(@field(builder.Event(k), e), m);
            };
            if (comptime @hasField(@TypeOf(fp), "children")) for (fp.children) |c| {
                node = node.mount(.{make(App, ui, app, slots, c)});
            };
            return node.node();
        },
    }
}

/// A file's node of kind `k` from its maker, `b` its binding (a field
/// of `App`, null, or none: `{}`).
fn makeKind(comptime App: type, ui: *builder.Ui(App), comptime k: Kind, fp: anytype, comptime b: anytype) builder.Ui(App).Of(k) {
    return switch (k) {
        .row => ui.row(),
        .column => ui.column(),
        .grid => ui.grid(),
        .scroll => ui.scroll(),
        .label => ui.label(fp.text),
        .button => ui.button(fp.text),
        .icon_button => ui.iconButton(iconOf(App, fp.icon), fp.text),
        .icon => ui.icon(iconOf(App, fp.icon)),
        .checkbox => ui.checkbox(fp.text, b),
        .@"switch" => ui.switch_(fp.text, b),
        .toggle_button => ui.toggleButton(fp.text, b),
        .segmented => ui.segmented(fp.labels, b),
        .tabs => ui.tabs(fp.labels, b),
        .radio_group => ui.radioGroup(fp.labels, b),
        .tab_bar => ui.tabBar(fp.labels, b),
        .view_stack => ui.viewStack(fp.labels, b),
        .dropdown => ui.dropdown(fp.text, fp.labels, b),
        .combo_row => ui.comboRow(fp.text, fp.labels, b),
        .text_field => ui.textField(fp.label, b),
        .search_field => ui.searchField(fp.label, b),
        .text_area => ui.textArea(fp.label, b, null),
        .combobox => ui.combobox(fp.label, fp.labels, b),
        .slider => ui.slider(fp.text, b),
        .number_field => ui.numberField(fp.label, b),
        .spin_row => ui.spinRow(fp.text, b),
        .entry_row => ui.entryRow(fp.text, b),
        .switch_row => ui.switchRow(fp.text, b),
        .action_row => ui.actionRow(fp.text),
        .button_row => ui.buttonRow(fp.text),
        .info_bar => ui.infoBar(fp.text, b),
        .dialog => ui.dialog(fp.title, b),
        .expander => ui.expander(fp.title, b),
        .panel => ui.panel(fp.title),
        .preferences_group => ui.preferencesGroup(fp.title),
        .field => ui.field(fp.text),
        .split => ui.split(b),
        .date_field => ui.dateField(fp.label, b),
        .calendar => ui.calendar(b),
        .time_field => ui.timeField(fp.label, b),
        .color_button => ui.colorButton(fp.label, b),
        .color_picker => ui.colorPicker(fp.label, b),
        .progress => ui.progress(fp.value),
        .progress_ring => ui.progressRing(fp.value),
        .spinner => ui.spinner(),
        .separator => ui.separator(),
        .status_bar => ui.statusBar(),
        .picture => ui.picture(assetOr(App, fp.asset)),
        .image_view => ui.imageView(assetOr(App, fp.asset)),
        .pdf_view => ui.pdfView(assetOr(App, fp.asset), b),
        .preview => ui.preview(assetOr(App, fp.asset), b),
        else => comptime unreachable,
    };
}

/// A file's value as the prop `set` takes.
fn toProp(ui: anytype, v: anytype) switch (@TypeOf(v)) {
    Size => layout.Size,
    []const Track => []const layout.Track,
    Padding => builder.Padding,
    else => @TypeOf(v),
} {
    return switch (@TypeOf(v)) {
        Size, Padding => v.of(),
        []const Track => {
            const out = ui.f.arena.alloc(layout.Track, v.len) catch {
                ui.failed = ui.failed orelse error.OutOfMemory;
                return &.{};
            };
            for (out, v) |*o, t| o.* = t.of();
            return out;
        },
        else => v,
    };
}

/// The most bytes `load` reads.
pub const max_bytes = 1 << 20;
/// The deepest a loaded screen's nodes nest.
pub const max_depth = 32;
/// The most nodes a loaded screen has; a grid's tracks and a segmented
/// control's or tab strip's labels count as nodes too.
pub const max_nodes = 4096;
/// The deepest containers that lay out their own children (scroll,
/// panel, split, expander, view stack, preferences group) nest: each
/// measures what's inside it again.
pub const max_rooms = 8;
/// The most errors a refused file reports.
pub const max_errors = 16;
/// The longest number in a file, in bytes.
pub const max_number = 64;

/// A screen `load` read, in an arena of its own.
pub fn Loaded(comptime App: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        screen: Screen(App),

        pub fn deinit(l: *@This()) void {
            l.arena.deinit();
        }
    };
}

pub const LoadError = error{ TooLarge, TooDeep, TooManyNodes, Malformed, ParseZon, OutOfMemory };

/// What was wrong with a file `load` refused as `ParseZon`, and where:
/// `format` writes `path:line:column: error: ...` for each. `deinit`
/// once read.
pub const Problem = struct {
    arena: ?std.heap.ArenaAllocator = null,
    diag: std.zon.parse.Diagnostics = .{ .errors = &.{} },

    pub fn deinit(p: *Problem) void {
        if (p.arena) |*a| a.deinit();
        p.* = .{};
    }

    /// The errors, as `path:line:column: error: ...` lines.
    pub fn fmt(p: *const Problem, path: []const u8) std.zon.parse.Diagnostics.Formatter {
        return p.diag.fmt(path);
    }
};

/// Reads a screen file's `bytes` (untrusted) for `App`: kinds, props,
/// messages, bindings and slots checked as the compiler checks an
/// imported one. A malformed file is `ParseZon`, with `problem` (when
/// given) saying what and where; anything ZON doesn't have (brackets,
/// operators, keywords) `Malformed`; past `max_bytes`, or a grid of
/// more than `layout.max_tracks` tracks a side, `TooLarge`; nested past
/// `max_depth` `TooDeep`, past `max_nodes` `TooManyNodes`.
pub fn load(comptime App: type, gpa: std.mem.Allocator, bytes: []const u8, problem: ?*Problem) LoadError!Loaded(App) {
    @setEvalBranchQuota(1_000_000); // std.zon's checks of the screen's type
    if (bytes.len > max_bytes) return error.TooLarge;
    var l: Loaded(App) = .{ .arena = .init(gpa), .screen = undefined };
    var kept = false;
    errdefer if (!kept) l.arena.deinit();
    const a = l.arena.allocator();
    const source = try a.dupeSentinel(u8, bytes, 0);
    // A node is three braces deep.
    try shallow(source, 3 * max_depth + 3);
    var ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
    defer ast.deinit(gpa);
    var zoir = try std.zig.ZonGen.generate(gpa, ast, .{ .parse_str_lits = false });
    defer zoir.deinit(gpa);
    // Each error's place is found from the file's start: only the first
    // few, so a file of errors costs no more than one.
    var shown = zoir;
    shown.compile_errors = zoir.compile_errors[0..@min(zoir.compile_errors.len, max_errors)];
    var diag: std.zon.parse.Diagnostics = .{ .errors = &.{} };
    l.screen = std.zon.parse.fromZoir(Screen(App), .{
        .arena = a,
        .ast = &ast,
        .zoir = &shown,
        .diagnostics = &diag,
    }) catch |e| {
        // The errors live in the arena: it goes to the problem.
        if (e == error.ParseZon) if (problem) |p| {
            p.deinit();
            p.* = .{ .arena = l.arena, .diag = diag };
            kept = true;
        };
        return e;
    };
    var count: usize = 0;
    try walk(App, l.screen, 1, 0, 1, &count);
    return l;
}

/// Whether `src` holds only ZON's tokens (by `std.zig.Tokenizer`, the
/// lexer Zig's parser reads), braces nested at most `limit` deep and a
/// `-` only before a number: what the parser recurses on, bounded
/// before it runs. `zui.Styles.load` reads its files through it too.
pub fn shallow(src: [:0]const u8, limit: usize) error{ TooDeep, Malformed }!void {
    var tokens: std.zig.Tokenizer = .init(src);
    var depth: usize = 0;
    var minus = false;
    var period = false;
    while (true) {
        const t = tokens.next();
        const text = src[t.loc.start..t.loc.end];
        if (minus and t.tag != .number_literal and !(t.tag == .identifier and std.mem.eql(u8, text, "inf"))) return error.Malformed;
        // A name after a period; else only ZON's values.
        if (t.tag == .identifier and !period) {
            for ([_][]const u8{ "true", "false", "null", "inf", "nan" }) |v| {
                if (std.mem.eql(u8, text, v)) break;
            } else return error.Malformed;
        }
        // Long numbers cost the parser quadratic time.
        if (t.tag == .number_literal and text.len > max_number) return error.Malformed;
        minus = false;
        period = t.tag == .period;
        switch (t.tag) {
            .eof => return,
            .l_brace => {
                depth += 1;
                if (depth > limit) return error.TooDeep;
            },
            .r_brace => depth -|= 1,
            .minus => minus = true,
            .period, .equal, .comma, .identifier, .string_literal, .multiline_string_literal_line, .char_literal, .number_literal, .doc_comment, .container_doc_comment => {},
            else => return error.Malformed,
        }
    }
}

/// Counts `n`'s nodes into `count`, each by its `weight`: what laying
/// it out costs. A container laying out its own children measures them
/// again at each level above, so its children weigh twice what it does.
fn walk(comptime App: type, n: Screen(App), depth: usize, rooms: usize, weight: usize, count: *usize) LoadError!void {
    if (depth > max_depth or rooms > max_rooms) return error.TooDeep;
    count.* += weight;
    if (count.* > max_nodes) return error.TooManyNodes;
    switch (n) {
        .slot => if (comptime SlotOf(App) == void) return error.Malformed,
        inline else => |fp, tag| {
            const F = @TypeOf(fp);
            if (@hasField(F, "columns") and (fp.columns.len > layout.max_tracks or fp.rows.len > layout.max_tracks)) return error.TooLarge;
            // What a frame lays out or builds once each: in the budget.
            if (@hasField(F, "columns")) count.* += weight * (fp.columns.len + fp.rows.len);
            if (@hasField(F, "labels")) count.* += weight * fp.labels.len;
            if (count.* > max_nodes) return error.TooManyNodes;
            inline for (@typeInfo(F).@"struct".field_names) |name| {
                if (comptime !std.mem.eql(u8, name, "children")) if (!known(@field(fp, name), comptime std.mem.eql(u8, name, "max"))) return error.Malformed;
            }
            const room = comptime ownRoom(@field(Kind, @tagName(tag)));
            if (@hasField(F, "children")) for (fp.children) |c| try walk(App, c, depth + 1, rooms + @intFromBool(room), if (room) 2 * weight else weight, count);
        },
    }
}

/// Whether no number in `v` is NaN (a size, a track, spacing; a
/// maximum may be infinite, as `layout.Size`'s is by default).
/// The largest a loaded number is, either way: logical pixels, a
/// share, a step. Past it widgets would turn sizes into integers that
/// don't fit.
pub const max_magnitude = 1e6;

/// Whether `v` holds only numbers a frame can lay out: no NaN, none
/// past `max_magnitude`; infinity only as a `max` (a size's "none").
fn known(v: anytype, comptime inf_ok: bool) bool {
    const V = @TypeOf(v);
    return switch (@typeInfo(V)) {
        .float => !std.math.isNan(v) and (@abs(v) <= max_magnitude or (inf_ok and v == std.math.inf(V))),
        .optional => if (v) |x| known(x, inf_ok) else true,
        .pointer => |p| if (p.child == u8) true else for (v) |x| {
            if (!known(x, false)) break false;
        } else true,
        .@"struct" => |st| blk: {
            inline for (st.field_names) |n| if (!known(@field(v, n), comptime std.mem.eql(u8, n, "max"))) break :blk false;
            break :blk true;
        },
        .@"union" => switch (v) {
            inline else => |x| known(x, false),
        },
        else => true,
    };
}

/// Writes `screen` as a file, fields in a fixed order, those at their
/// defaults left out: what `load` reads back.
pub fn write(screen: anytype, w: *std.Io.Writer) std.Io.Writer.Error!void {
    @setEvalBranchQuota(1_000_000); // std.zon's checks of the screen's type
    // Recursive: as deep as it is (`load` bounds it).
    // ponytail: a loaded screen near `max_bytes` may write out past it
    // (floats as all their digits); a tool writing screens that size
    // needs a bigger `max_bytes`.
    try std.zon.stringify.serializeArbitraryDepth(screen, .{ .whitespace = false, .emit_default_optional_fields = false }, w);
    try w.writeByte('\n');
}

const testing = std.testing;
const t_ui = @import("../widgets/test_ui.zig");
const semantics = @import("../core/semantics.zig");

const All = struct {
    gpa: std.mem.Allocator = testing.allocator,
    agree: bool = false,
    autosave: bool = true,
    pick: usize = 0,
    tab: usize = 0,
    name: std.ArrayList(u8) = .empty,
    open: bool = false,
    clicks: u32 = 7,
    log: std.ArrayList(Msg) = .empty,

    pub const Msg = union(enum) { go, toggled, named, picked, closed };
    pub const Slot = enum { total };
    pub fn update(app: *All, m: Msg) !void {
        try app.log.append(app.gpa, m);
    }
    fn deinit(app: *All) void {
        app.name.deinit(app.gpa);
        app.log.deinit(app.gpa);
    }

    const Ui = builder.Ui(All);
    fn total(app: *const All, ui: *Ui) Ui.Node {
        return ui.label(ui.fmt("{d} clicks", .{app.clicks})).node();
    }
    const slots = .{ .total = total };

    /// The chain building `testdata/all.zon`'s nodes.
    fn chain(app: *const All, ui: *Ui) void {
        _ = ui.root().set(.padding, .all(.lg)).set(.gap, .md).mount(.{
            ui.row().set(.gap, .sm).set(.cross_align, .center).mount(.{
                ui.label("Projects").set(.role, .title).set(.width, .grow),
                ui.button("Go").set(.kind, .primary).on(.click, .go),
            }),
            ui.checkbox("Agree", .agree).on(.change, .toggled),
            ui.switch_("Save automatically", .autosave),
            ui.segmented(&.{ "One", "Two" }, .pick).set(.label, "Pick").on(.change, .picked),
            ui.textField("Name", .name).set(.placeholder, "Your name").set(.width, .fixed(240)).on(.submit, .named),
            ui.grid().set(.columns, &.{ .fit, .fr(1) }).set(.gap, .sm).mount(.{ ui.label("Key"), ui.label("Value") }),
            ui.tabs(&.{ "First", "Second" }, .tab).mount(.{ ui.label("First page"), ui.label("Second page") }),
            total(app, ui),
            ui.dialog("Settings", .open).on(.close, .closed).mount(.{ui.button("OK")}),
        });
    }
};

const all_file: Screen(All) = @import("testdata/all.zon");
const all_bytes = @embedFile("testdata/all.zon");

/// The frame's tree and draw list, as text and a count.
fn drawn(t: *t_ui.TestUi, app: *All, from_file: ?Screen(All)) !struct { tree: []u8, commands: usize } {
    var f = try t.frame(560, 480, 1);
    if (from_file) |s| try show(&f, app, s, All.slots) else try builder.render(&f, app, All.chain);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try semantics.write(f.semantics.nodes.items, &out.writer);
    return .{ .tree = try out.toOwnedSlice(), .commands = f.list.commands.items.len };
}

test "#951: a style is plain data a file holds: every look field ZON spells" {
    // A pointer in `Style` (a state holding a style) would leave every
    // node's `style` prop out of files without a word.
    const holds = comptime blk: {
        @setEvalBranchQuota(20_000);
        break :blk zonable(@import("../core/theme.zig").Style);
    };
    try testing.expect(holds);
}

test "#850: a screen file draws what the chain building the same nodes draws, open dialog too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]bool{ false, true }) |open| {
        var app: All = .{ .open = open };
        defer app.deinit();
        const want = try drawn(&t, &app, null);
        defer testing.allocator.free(want.tree);
        const got = try drawn(&t, &app, all_file);
        defer testing.allocator.free(got.tree);
        try testing.expectEqualStrings(want.tree, got.tree);
        try testing.expectEqual(want.commands, got.commands);
        try testing.expect(std.mem.indexOf(u8, got.tree, "7 clicks") != null); // the slot
    }
}

test "#850: load reads at run time what the compiler imports, and write gives it back byte for byte" {
    var l = try load(All, testing.allocator, all_bytes, null);
    defer l.deinit();
    try testing.expectEqualDeep(all_file, l.screen);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(l.screen, &out.writer);
    var again = try load(All, testing.allocator, out.written(), null);
    defer again.deinit();
    try testing.expectEqualDeep(all_file, again.screen);
    var out2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    try write(again.screen, &out2.writer);
    try testing.expectEqualStrings(out.written(), out2.written());
}

test "#850: load refuses a file too large, too deep, with too many nodes, or naming what App lacks, saying where" {
    const big = try testing.allocator.alloc(u8, max_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try testing.expectError(error.TooLarge, load(All, testing.allocator, big, null));
    // Nested past `max_depth`.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    for (0..max_depth + 1) |_| try deep.appendSlice(testing.allocator, ".{ .column = .{ .children = .{ ");
    try deep.appendSlice(testing.allocator, ".{ .label = .{ .text = \"x\" } }");
    for (0..max_depth + 1) |_| try deep.appendSlice(testing.allocator, " } } }");
    try testing.expectError(error.TooDeep, load(All, testing.allocator, deep.items, null));
    // Brackets alone, never a node, nested far past what any file needs.
    const runs = try testing.allocator.alloc(u8, 100_001);
    defer testing.allocator.free(runs);
    @memset(runs, '{');
    try testing.expectError(error.TooDeep, load(All, testing.allocator, runs, null));
    // What ZON doesn't have, which Zig's parser recurses on: refused
    // before it runs.
    for ([_][]const u8{ "[", "(", "-", "!", "~", "&", "*", "?", "try ", "if(a)", "[]" }) |unit| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        while (text.items.len < 100_000) try text.appendSlice(testing.allocator, unit);
        try text.append(testing.allocator, '1');
        try testing.expectError(error.Malformed, load(All, testing.allocator, text.items, null));
    }
    // A string's backslash doesn't hide a brace from the count.
    try testing.expectError(error.Malformed, load(All, testing.allocator, ".{ .label = .{ .text = \"\\\n\" ++ [[[", null));
    var tracks: std.ArrayList(u8) = .empty;
    defer tracks.deinit(testing.allocator);
    try tracks.appendSlice(testing.allocator, ".{ .grid = .{ .columns = .{ ");
    for (0..layout.max_tracks + 1) |_| try tracks.appendSlice(testing.allocator, ".fit, ");
    try tracks.appendSlice(testing.allocator, "}, .children = .{} } }");
    try testing.expectError(error.TooLarge, load(All, testing.allocator, tracks.items, null));
    // Past `max_nodes`, flat.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    try many.appendSlice(testing.allocator, ".{ .column = .{ .children = .{ ");
    for (0..max_nodes) |_| try many.appendSlice(testing.allocator, ".{ .label = .{ .text = \"x\" } }, ");
    try many.appendSlice(testing.allocator, "} } }");
    try testing.expectError(error.TooManyNodes, load(All, testing.allocator, many.items, null));
    // A binding of the wrong type: an unknown name, with its line.
    var problem: Problem = .{};
    defer problem.deinit();
    try testing.expectError(error.ParseZon, load(All, testing.allocator, ".{ .column = .{ .children = .{\n .{ .segmented = .{ .labels = .{\"a\"}, .bind = .agree } } } } }", &problem));
    var msg: std.Io.Writer.Allocating = .init(testing.allocator);
    defer msg.deinit();
    try msg.writer.print("{f}", .{problem.fmt("x.zon")});
    try testing.expect(std.mem.indexOf(u8, msg.written(), "x.zon:2:") != null);
}

test "#850: every prefix of a screen file, and the file with any byte changed, loads or is an error" {
    for (0..all_bytes.len) |n| {
        if (load(All, testing.allocator, all_bytes[0..n], null)) |l| {
            var ok = l;
            ok.deinit();
        } else |_| {}
    }
    var copy = all_bytes.*;
    for (0..copy.len) |i| {
        const was = copy[i];
        for ([_]u8{ 0xff, '{', '}', '"', '\\', 0 }) |b| {
            copy[i] = b;
            if (load(All, testing.allocator, &copy, null)) |l| {
                var ok = l;
                ok.deinit();
            } else |_| {}
        }
        copy[i] = was;
    }
}

test "#850: out of memory while loading is an error, nothing leaked" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var l = load(All, gpa, all_bytes, null) catch |e| return if (e == error.ParseZon) error.OutOfMemory else e;
            l.deinit();
        }
    }.run, .{});
}

test "#850 review: ZON's own tokens only, short numbers, budgets for tracks and labels, few errors, no NaN" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "?", "[]", "*const ", "comptime ", "try ", "if (a) " }) |unit| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        while (text.items.len < 200_000) try text.appendSlice(gpa, unit);
        try text.appendSlice(gpa, "u8");
        try testing.expectError(error.Malformed, load(All, gpa, text.items, null));
    }
    // A stray name, not after a period.
    try testing.expectError(error.Malformed, load(All, gpa, ".{ .label = .{ .text = x } }", null));
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(gpa);
    try long.appendSlice(gpa, ".{ .label = .{ .text = \"\", .key = ");
    for (0..max_number + 1) |_| try long.append(gpa, '9');
    try long.appendSlice(gpa, " } }");
    try testing.expectError(error.Malformed, load(All, gpa, long.items, null));
    // Labels count toward the nodes.
    var labels: std.ArrayList(u8) = .empty;
    defer labels.deinit(gpa);
    try labels.appendSlice(gpa, ".{ .segmented = .{ .bind = .pick, .labels = .{ ");
    for (0..max_nodes) |_| try labels.appendSlice(gpa, "\"\", ");
    try labels.appendSlice(gpa, "} } }");
    try testing.expectError(error.TooManyNodes, load(All, gpa, labels.items, null));
    // A file of errors reports the first few, quickly.
    var errs: std.ArrayList(u8) = .empty;
    defer errs.deinit(gpa);
    try errs.appendSlice(gpa, ".{ .grid = .{ .children = .{}, .columns = .{ ");
    for (0..50_000) |_| try errs.appendSlice(gpa, ".{ .fr = 'xx' }, "); // each an error of its own
    try errs.appendSlice(gpa, "} } }");
    var problem: Problem = .{};
    defer problem.deinit();
    try testing.expectError(error.ParseZon, load(All, gpa, errs.items, &problem));
    try testing.expect(problem.diag.errors.len <= max_errors);
    // Reused: the first problem's memory freed (the testing allocator says).
    try testing.expectError(error.ParseZon, load(All, gpa, ".{ .nope = 1 }", &problem));
    // NaN refused; an infinite maximum is a size's default.
    try testing.expectError(error.Malformed, load(All, gpa, ".{ .label = .{ .text = \"\", .width = .{ .fixed = nan } } }", null));
    var ok = try load(All, gpa, ".{ .label = .{ .text = \"\", .width = .{ .size = .{ .kind = .grow, .max = inf } } } }", null);
    ok.deinit();
    // A fresh problem formats as nothing.
    var fresh: Problem = .{};
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.writer.print("{f}", .{fresh.fmt("x.zon")});
    fresh.deinit();
}

test "#850 review: a dialog as a screen's root is an error, not a dialog built twice" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: All = .{ .open = true };
    defer app.deinit();
    var l = try load(All, testing.allocator, ".{ .dialog = .{ .bind = .open, .children = .{} } }", null);
    defer l.deinit();
    var f = try t.frame(300, 200, 1);
    try testing.expectError(error.DialogRoot, show(&f, &app, l.screen, All.slots));
}

test "#858 review: a dialog a root slot gives is an error too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: All = .{ .open = true };
    defer app.deinit();
    var l = try load(All, testing.allocator, ".{ .slot = .total }", null);
    defer l.deinit();
    const dialog = struct {
        fn total(_: *const All, ui: *All.Ui) All.Ui.Node {
            return ui.dialog("Slotted", .open).node();
        }
    };
    var f = try t.frame(300, 200, 1);
    try testing.expectError(error.DialogRoot, show(&f, &app, l.screen, .{ .total = dialog.total }));
}

/// #867: an app for the kinds files gained.
const More = struct {
    gpa: std.mem.Allocator = testing.allocator,
    on: bool = false,
    vol: f32 = 0.25,
    num: f64 = 3,
    page: usize = 0,
    opened: bool = true,
    name: std.ArrayList(u8) = .empty,

    pub const icons = struct {
        pub const save = @import("../icons/lucide.zig").save;
    };
    fn deinit(app: *More) void {
        app.name.deinit(app.gpa);
    }

    const Ui = builder.Ui(More);
    fn chain(_: *const More, ui: *Ui) void {
        _ = ui.root().set(.padding, .all(.md)).set(.gap, .sm).mount(.{
            ui.row().set(.gap, .sm).mount(.{
                ui.iconButton(icons.save, "Save"),
                ui.icon(icons.save),
                ui.toggleButton("Bold", .on),
            }),
            ui.slider("Volume", .vol),
            ui.radioGroup(&.{ "Small", "Large" }, .page),
            ui.progress(0.5),
            ui.separator(),
            ui.field("Name").mount(.{ui.textField("Name", .name)}),
            ui.panel("Box").set(.style, .{ .radius = 13 }).mount(.{ui.label("Inside")}),
            ui.expander("More", .opened).mount(.{ui.label("Hidden")}),
            ui.preferencesGroup("General").mount(.{
                ui.switchRow("Sync", .on),
                ui.spinRow("Count", .num),
            }),
        });
    }
};

const more_file: Screen(More) = @import("testdata/more.zon");
const more_bytes = @embedFile("testdata/more.zon");

fn drawnMore(t: *t_ui.TestUi, app: *More, from_file: ?Screen(More)) !struct { tree: []u8, commands: usize, styled: usize } {
    var f = try t.frame(560, 720, 1);
    if (from_file) |s| try show(&f, app, s, .{}) else try builder.render(&f, app, More.chain);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try semantics.write(f.semantics.nodes.items, &out.writer);
    // The panel's style: its box rounded at 13 px.
    var styled: usize = 0;
    for (f.list.commands.items) |c| if (c == .rect and c.rect.radius.top_left == 13) {
        styled += 1;
    };
    return .{ .tree = try out.toOwnedSlice(), .commands = f.list.commands.items.len, .styled = styled };
}

test "#867: a file of the new kinds, an icon by name and a style draws what the chain draws" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: More = .{};
    defer app.deinit();
    const want = try drawnMore(&t, &app, null);
    defer testing.allocator.free(want.tree);
    const got = try drawnMore(&t, &app, more_file);
    defer testing.allocator.free(got.tree);
    try testing.expectEqualStrings(want.tree, got.tree);
    try testing.expectEqual(want.commands, got.commands);
    try testing.expect(std.mem.indexOf(u8, got.tree, "Hidden") != null); // the open expander
    try testing.expectEqual(want.styled, got.styled);
    try testing.expect(got.styled > 0);
}

test "#867: load reads the new kinds, and write gives them back" {
    var l = try load(More, testing.allocator, more_bytes, null);
    defer l.deinit();
    try testing.expectEqualDeep(more_file, l.screen);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(l.screen, &out.writer);
    var again = try load(More, testing.allocator, out.written(), null);
    defer again.deinit();
    try testing.expectEqualDeep(more_file, again.screen);
}

test "#867: a file naming an icon App doesn't list is refused, saying where" {
    var p: Problem = .{};
    defer p.deinit();
    try testing.expectError(error.ParseZon, load(More, testing.allocator, ".{ .icon = .{ .icon = .trash } }", &p));
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try out.writer.print("{f}", .{p.fmt("x.zon")});
    try testing.expect(std.mem.indexOf(u8, out.written(), "x.zon:1:") != null);
}

test "#867 review: sizes past max_magnitude, infinities but a max, and containers measuring their own nested past max_rooms are refused" {
    for ([_][]const u8{
        ".{ .split = .{ .bind = .vol, .width = .{ .fixed = 1e300 }, .children = .{} } }",
        ".{ .column = .{ .gap = .{ .pixels = -1e9 }, .children = .{} } }",
        ".{ .column = .{ .width = .{ .fixed = inf }, .children = .{} } }",
    }) |bytes| try testing.expectError(error.Malformed, load(More, testing.allocator, bytes, null));
    var ok = try load(More, testing.allocator, ".{ .column = .{ .width = .{ .size = .{ .kind = .grow, .max = inf } }, .children = .{} } }", null);
    ok.deinit();
    // 9 panels inside each other: refused; 8: read.
    var buf: [2048]u8 = undefined;
    for ([_]usize{ 8, 9 }) |n| {
        var w: std.Io.Writer = .fixed(&buf);
        for (0..n) |_| try w.writeAll(".{ .panel = .{ .children = .{ ");
        try w.writeAll(".{ .label = .{ .text = \"x\" } }");
        for (0..n) |_| try w.writeAll(" } } }");
        if (n > max_rooms) {
            try testing.expectError(error.TooDeep, load(More, testing.allocator, w.buffered(), null));
        } else {
            var l = try load(More, testing.allocator, w.buffered(), null);
            l.deinit();
        }
    }
}

test "#867 review: nodes inside containers that lay out their own weigh twice per level, so wide nesting can't pass the budget" {
    // 8 panels deep, then 32 labels: 32 × 2^8 = 8192 past max_nodes.
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (0..8) |_| try w.writeAll(".{ .panel = .{ .children = .{ ");
    for (0..32) |_| try w.writeAll(".{ .label = .{ .text = \"x\" } }, ");
    for (0..8) |_| try w.writeAll(" } } }");
    try testing.expectError(error.TooManyNodes, load(More, testing.allocator, w.buffered(), null));
}

test "#858 review: a slider's bounds are held in a file; a status bar keeps its maker's size" {
    var l = try load(More, testing.allocator, ".{ .column = .{ .children = .{ .{ .slider = .{ .text = \"Volume\", .bind = .vol, .min = 0, .max = 1 } }, .{ .status_bar = .{} } } } }", null);
    defer l.deinit();
    const kids = l.screen.column.children;
    try testing.expectEqual(1, kids[0].slider.max);
    try testing.expectEqual(Size.grow, kids[1].status_bar.width);
    try testing.expectEqual(Size{ .fixed = 24 }, kids[1].status_bar.height);
    // Out-of-range bounds are refused as other numbers are.
    try testing.expectError(error.Malformed, load(More, testing.allocator, ".{ .slider = .{ .text = \"V\", .bind = .vol, .min = 1e300 } }", null));
}

test "#882 review: a file's slider bounds reach the slider drawn" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var l = try load(More, testing.allocator, ".{ .slider = .{ .text = \"Volume\", .bind = .vol, .min = 0, .max = 1 } }", null);
    defer l.deinit();
    var app: More = .{};
    defer app.deinit();
    var f = try t.frame(300, 100, 1);
    try show(&f, &app, l.screen, .{});
    const n = for (f.semantics.nodes.items) |n| {
        if (n.role == .slider) break n;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(1, n.range.?.max);
    try f.end();
}

/// #882: pictures by asset name, checked against `App.assets`.
const Pictured = struct {
    gpa: std.mem.Allocator = testing.allocator,
    doc: ?@import("../widgets/widgets.zig").PdfView = null,
    pv: ?@import("../widgets/widgets.zig").Preview = null,
    // ponytail: std.zon can't parse an App with no bool field (a check's
    // empty enum of bindings); one here until `Bound` makes that void.
    shown: bool = false,
    pub const assets = struct {
        pub const logo: @import("../media/load.zig").Embedded = .{ .name = "logo", .kind = .png, .bytes = @embedFile("../media/testdata/bmp/bgr24.png") };
        pub const report: @import("../media/load.zig").Embedded = .{ .name = "report", .kind = .pdf, .bytes = @embedFile("../media/testdata/pdf/aes128.pdf") };
    };
    const Ui = builder.Ui(Pictured);
    fn chain(_: *const Pictured, ui: *Ui) void {
        _ = ui.root().set(.gap, .sm).mount(.{
            ui.picture("logo").set(.label, "Logo").set(.fit, .cover),
            ui.imageView("logo").set(.label, "Zoom").set(.height, .fixed(80)),
            ui.pdfView("report", .doc).set(.label, "Report").set(.height, .fixed(120)),
            ui.preview("report", .pv).set(.label, "Report").set(.height, .fixed(120)),
        });
    }
};

const pictured_bytes =
    \\.{ .column = .{ .gap = .sm, .children = .{
    \\    .{ .picture = .{ .fit = .cover, .label = "Logo", .asset = .logo } },
    \\    .{ .image_view = .{ .height = .{ .fixed = 80 }, .label = "Zoom", .asset = .logo } },
    \\    .{ .pdf_view = .{ .height = .{ .fixed = 120 }, .label = "Report", .asset = .report, .bind = .doc } },
    \\    .{ .preview = .{ .height = .{ .fixed = 120 }, .label = "Report", .asset = .report, .bind = .pv } },
    \\} } }
;

test "#882: a file's pictures by asset name draw what the chain draws; load and write round trip" {
    var l = try load(Pictured, testing.allocator, pictured_bytes, null);
    defer l.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(l.screen, &out.writer);
    var again = try load(Pictured, testing.allocator, out.written(), null);
    defer again.deinit();
    try testing.expectEqualDeep(l.screen, again.screen);

    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    try t.ui.assets.addEmbedded(Pictured.assets);
    var trees: [2][]u8 = undefined;
    for (0..2) |i| {
        var app: Pictured = .{};
        defer if (app.doc) |*d| d.deinit();
        defer if (app.pv) |*d| d.deinit();
        var f = try t.frame(400, 320, 1);
        if (i == 0) try builder.render(&f, &app, Pictured.chain) else try show(&f, &app, l.screen, .{});
        var tree: std.Io.Writer.Allocating = .init(testing.allocator);
        try semantics.write(f.semantics.nodes.items, &tree.writer);
        trees[i] = try tree.toOwnedSlice();
        try f.end();
    }
    defer for (trees) |x| testing.allocator.free(x);
    try testing.expectEqualStrings(trees[0], trees[1]);
    try testing.expect(std.mem.indexOf(u8, trees[1], "Report") != null);
}

test "#957: a file names a style (`.style_name = \"card\"`): the app's, drawn as the chain naming it draws" {
    const Card = struct {
        on: bool = false,
        const Ui = builder.Ui(@This());
        fn chain(_: *const @This(), ui: *Ui) void {
            _ = ui.root().mount(.{ui.panel("Box").set(.style_name, "card").mount(.{ui.label("Inside")})});
        }
    };
    const bytes =
        \\.{ .column = .{ .children = .{ .{ .panel = .{ .title = "Box", .style_name = "card", .children = .{ .{ .label = .{ .text = "Inside" } } } } } } } }
    ;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var set: @import("../core/styles.zig").Styles = .{ .arena = .init(testing.allocator), .names = &.{"card"}, .styles = &.{.{ .radius = 13 }} };
    defer set.deinit();
    t.ui.styles = &set;
    var l = try load(Card, testing.allocator, bytes, null);
    defer l.deinit();
    var app: Card = .{};
    var counts: [2]usize = undefined;
    for (&counts, 0..) |*c, i| {
        var f = try t.frame(300, 200, 1);
        if (i == 0) try builder.render(&f, &app, Card.chain) else try show(&f, &app, l.screen, .{});
        c.* = 0;
        for (f.list.commands.items) |cmd| if (cmd == .rect and cmd.rect.radius.top_left == 13) {
            c.* += 1;
        };
        try f.end();
    }
    try testing.expect(counts[0] > 0);
    try testing.expectEqual(counts[0], counts[1]);
    // And written back as it was read.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(l.screen, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), ".style_name=\"card\"") != null);
}
