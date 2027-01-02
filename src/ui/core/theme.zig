// SPDX-License-Identifier: MIT

//! Theme tokens: the named colors, spacings, corner radii and text sizes
//! widgets draw with, instead of numbers in each widget. An app picks a
//! theme (`Ui.theme`, `Theme.dark` or `Theme.light`, or its own) and every
//! frame carries it (`Frame.theme`); switching themes is setting another.
//! With the desktop connected (`Ui.connectDesktop`) the theme follows its
//! dark or light style and its accent color (`withAccent`, made readable)
//! unless the app turns that off (`Ui.follow_system`).
//!
//! Colors are named by role (background, text, accent...), not by hue,
//! so a light theme is the same names with other values. Both presets
//! keep text readable: WCAG 2.2 contrast of at least 4.5:1 for text (and
//! the accent: links are text) on the backgrounds it's drawn on, 3:1 for
//! the caret and for borders that show a control's edge (WCAG's non-text
//! contrast). Those rules are one table (`Theme.pairs`: every pair
//! zui's widgets draw, its minimum and WCAG criterion) that any theme
//! is checked against: `audit` lists what falls short, `expectReadable`
//! fails a theme pack's test, `assertReadable` a build, and `Ui` warns
//! once when it's given a theme that fails. The palettes are Catppuccin's
//! (MIT): Mocha for dark, Latte for light, a few steps adjusted for that
//! contrast.
//!
//! One widget or one region can differ (`Style`, `Frame.pushStyle`,
//! `Frame.pushTheme`): a style overrides some tokens of the theme in
//! effect, a scoped theme replaces it; both are audited as the theme
//! they make, and warned of once per pair in debug builds (`Warned`).
//!
//! Code is colored by what each token is (`Syntax`: keyword, string,
//! comment...), with bold and italic; every color reads at 4.5:1 on the
//! background (not on a selection: see `syntax`).
//!
//! Sizes are logical pixels: the frame's scale turns them into pixels.
//!
//! Spec: https://www.w3.org/TR/WCAG22/#contrast-minimum (contrast ratio,
//! relative luminance), https://www.w3.org/TR/WCAG22/#non-text-contrast;
//! https://catppuccin.com/palette

const std = @import("std");
const color = @import("../render/color.zig");
const Color = color.Color;
const Scroll = @import("scroll.zig").Scroll;
const Weight = @import("../text/measure.zig").Weight;
const path = @import("../render/path.zig");
const animate = @import("animate.zig");
const log = std.log.scoped(.core);

/// The tokens a frame draws with: colors by role, spacing, radii, text
/// sizes. `dark` and `light` are ready; an app can build its own.
pub const Theme = struct {
    scheme: Scheme,
    colors: Colors,
    spacing: Spacing = .{},
    radii: Radii = .{},
    text_sizes: TextSizes = .{},
    /// A control's height in logical pixels: buttons, fields, rows of
    /// menus and lists (`widgets.controlHeight`). 0, the default, is the
    /// body text's line and `spacing.sm` above and below (about 25 px,
    /// compact); never shorter than that. GNOME's controls are 34 (#841).
    control_height: f32 = 0,
    /// Lines of text this many times their size apart (CSS's unitless
    /// `line-height`, #959); null, the default, the font's own line.
    /// Inherited: a style's `line_height` sets it for what it holds.
    line_height: ?f32 = null,
    /// #1151: letter spacing by size (`Tracking`); `none`, the default,
    /// the font's own.
    tracking: Tracking = .none,
    /// How code is colored, by what each token is (`Syntax`). The
    /// presets' colors are held to 4.5:1 on `colors.background` only.
    // ponytail: selected code keeps its colors, some under 4.5:1 on
    // `selection` (dark comments 3.2, most light colors 3.5-4.4). Drawing
    // selected text in `colors.text`, or lighter selections, would fix it.
    syntax: SyntaxStyles,
    /// Pairs held below their minimum on purpose (a decorative color, a
    /// selection that's knowingly 4:1): `audit` leaves them out. Listed
    /// in the theme so every exception is visible where it's made.
    exempt: []const Exempt = &.{},
    /// How much contrast `audit` asks of each pair: WCAG AA (the
    /// presets), or more (`highContrast`).
    level: Level = .aa,

    /// The contrast a theme is held to (`Theme.level`).
    pub const Level = enum {
        /// WCAG AA: 4.5:1 for text (1.4.3), 3:1 for edges and marks
        /// (1.4.11).
        aa,
        /// For high contrast: WCAG AAA's 7:1 for text (1.4.6), and 4.5:1
        /// for edges and marks, zui's own bar (WCAG has no enhanced
        /// non-text level; 4.5:1 is what 1.4.11's 3:1 is to 1.4.3's).
        aaa,
    };

    /// Whether a theme is dark (light text on dark backgrounds) or light.
    pub const Scheme = enum { dark, light };

    /// Colors by role.
    pub const Colors = struct {
        /// Behind everything: the window, an editor's text.
        background: Color,
        /// Panels set apart from the background: sidebars, gutters, bars.
        surface: Color,
        /// Body text, and anything drawn to be read.
        text: Color,
        /// Text that matters less: line numbers, hints, placeholders.
        text_muted: Color,
        /// What is active or wants attention: focus rings, links, an
        /// input method's composing underline.
        accent: Color,
        /// The text cursor.
        caret: Color,
        /// Behind selected text in a focused window.
        selection: Color,
        /// Behind selected text in a window that isn't focused.
        selection_unfocused: Color,
        /// The edges of controls and the lines between groups: a text
        /// field's outline, an unchecked checkbox, a separator.
        border: Color,
        /// Behind a button, a switch that's off, a slider's track.
        control: Color,
        /// Behind a button under the pointer or held.
        control_hover: Color,
        /// Text and marks drawn on the accent: a primary button's label,
        /// a checked box's tick, a switch's knob.
        on_accent: Color,
        /// Scrollbar thumbs, at rest and under the pointer or dragged;
        /// their tracks are transparent.
        scrollbar: Color,
        scrollbar_hot: Color,
        /// What is wrong: the outline of a field holding text it can't
        /// take, an error's message. At 4.5:1 on the background and
        /// surface in the presets; the default is the light preset's (Latte
        /// red darkened to 5.5:1 on its surface), so a dark theme of its
        /// own names one: on Mocha's background it is 2.5:1.
        invalid: Color = .hex(0xb80d32),
        /// What needs care but isn't wrong: a warning's icon and edge
        /// (an info bar). At 3:1 on the background and surface in the
        /// presets. Null (a theme that names none) is the accent, already
        /// audited: read it with `warningColor`.
        warning: ?Color = null,
        /// The resting line between regions (a split's divider): quieter
        /// than a control's edge, as Zed and VS Code draw them. Null is
        /// the border at half opacity: read it with `dividerColor`. Not
        /// audited: a divider that moves shows its focus in the accent.
        divider: ?Color = null,

        /// The warning color: `warning`, else the accent.
        pub fn warningColor(c: Colors) Color {
            return c.warning orelse c.accent;
        }

        /// The divider color: `divider`, else the border at half opacity.
        pub fn dividerColor(c: Colors) Color {
            return c.divider orelse c.border.fade(0.5);
        }
    };

    /// Space between and inside things, smallest to largest.
    pub const Spacing = struct { xs: f32 = 2, sm: f32 = 4, md: f32 = 8, lg: f32 = 12, xl: f32 = 16, xxl: f32 = 24 };

    /// Corner radii: small controls, cards and menus, dialogs; `full`
    /// rounds a short side completely (pills, round buttons).
    pub const Radii = struct { sm: f32 = 2, md: f32 = 4, lg: f32 = 8, full: f32 = 9999 };

    /// Text sizes: captions, body text, code, section headings, titles.
    /// #1151: the scale's eight steps, largest first: display 36,
    /// headline 28, title 20, subtitle 17, heading 15, body 14, caption
    /// 12, overline 11 (and code 14).
    pub const TextSizes = struct { overline: f32 = 11, caption: f32 = 12, body: f32 = 14, code: f32 = 14, heading: f32 = 15, subtitle: f32 = 17, title: f32 = 20, headline: f32 = 28, display: f32 = 36 };

    /// #1151: how letters are spaced by size: `none` (the font's), or
    /// `inter`: Inter's dynamic metrics (rsms.me/inter/dynmetrics:
    /// -0.0223 + 0.185·e^(-0.1745·size) em), tighter as text grows, for
    /// the bundled sans.
    pub const Tracking = enum { none, inter };

    /// The type scale: what a piece of text is, for its size, weight and
    /// color (`textStyle`; `widgets.label`'s `role`).
    pub const TextRole = enum {
        /// #1151: the largest: a hero number, a welcome.
        display,
        /// #1151: a screen's big title: a profile's name, a page's banner.
        headline,
        /// A page's or dialog's title.
        title,
        /// #1151: under a title, larger than body: a card's title.
        subtitle,
        /// A section's heading: a group of settings, a sidebar's part.
        heading,
        body,
        /// Secondary text under or beside something: a hint, a subtitle.
        caption,
        /// #1151: small capitals over a heading (an eyebrow): uppercase,
        /// spaced out.
        overline,
    };

    /// #1151: how a role's text is transformed before shaping.
    pub const TextTransform = enum { none, uppercase };

    /// A role's text: size in logical pixels, weight and color, and its
    /// lines' spacing as a multiple of its size (`Theme.line_height`; null
    /// the font's line).
    pub const TextStyle = struct {
        size: f32,
        weight: Weight,
        color: Color,
        line_height: ?f32 = null,
        /// #1151: letter spacing in ems (`text_run.Shaping.tracking`).
        tracking: f32 = 0,
        transform: TextTransform = .none,
    };

    /// `role`'s style in this theme: a title bold at `text_sizes.title`, a
    /// heading semibold at `text_sizes.heading`, body text regular, a caption
    /// at `text_sizes.caption` in `text_muted` (libadwaita's `.title-2`,
    /// `.heading`, `.caption`).
    pub fn textStyle(t: Theme, role: TextRole) TextStyle {
        var st: TextStyle = switch (role) {
            .display => .{ .size = t.text_sizes.display, .weight = .bold, .color = t.colors.text, .line_height = t.line_height },
            .headline => .{ .size = t.text_sizes.headline, .weight = .bold, .color = t.colors.text, .line_height = t.line_height },
            .title => .{ .size = t.text_sizes.title, .weight = .bold, .color = t.colors.text, .line_height = t.line_height },
            .subtitle => .{ .size = t.text_sizes.subtitle, .weight = .semibold, .color = t.colors.text, .line_height = t.line_height },
            .heading => .{ .size = t.text_sizes.heading, .weight = .semibold, .color = t.colors.text, .line_height = t.line_height },
            .body => .{ .size = t.text_sizes.body, .weight = .regular, .color = t.colors.text, .line_height = t.line_height },
            .caption => .{ .size = t.text_sizes.caption, .weight = .regular, .color = t.colors.text_muted, .line_height = t.line_height },
            .overline => .{ .size = t.text_sizes.overline, .weight = .semibold, .color = t.colors.text_muted, .line_height = t.line_height, .tracking = 0.08, .transform = .uppercase },
        };
        st.tracking += trackingAt(t.tracking, st.size);
        return st;
    }

    /// #1151: `tracking`'s spacing at `size` px, in ems.
    pub fn trackingAt(tracking: Tracking, size: f32) f32 {
        return switch (tracking) {
            .none => 0,
            .inter => -0.0223 + 0.185 * @exp(-0.1745 * size),
        };
    }

    /// What a token of code is, for any code view to color it: a
    /// keyword, a string... and in prose markup, a heading or a link.
    /// Generic on purpose: a highlighter (tree-sitter's capture names,
    /// a lexer) maps its own names to these.
    pub const Syntax = enum {
        keyword,
        function,
        type,
        /// Plain names; the presets draw them as text.
        variable,
        constant,
        string,
        number,
        comment,
        operator,
        punctuation,
        /// Fields, members, object keys.
        property,
        tag,
        attribute,
        /// Modules, packages, imports.
        namespace,
        macro,
        /// Escapes in strings (`\n`).
        escape,
        label,
        /// Code the parser couldn't read.
        @"error",
        heading,
        emphasis,
        strong,
        link,
        /// Code and verbatim text inside prose.
        literal,
    };

    /// How one kind of token is drawn. `bold` and `italic` take effect
    /// in a run shaped with them (`Frame.textRunStyled`, a span's
    /// `style`): the family's own bold or italic face, else one made up.
    pub const TokenStyle = struct {
        color: Color,
        bold: bool = false,
        italic: bool = false,
    };

    /// A style for every `Syntax`.
    pub const SyntaxStyles = std.EnumArray(Syntax, TokenStyle);

    /// Catppuccin Mocha, text_muted raised past Overlay 2 (0x9399b2) to
    /// 4.5:1 on control, the scrollbar thumb at rest made more opaque for
    /// 3:1.
    pub const dark: Theme = .{
        .scheme = .dark,
        .colors = .{
            .background = .hex(0x1e1e2e),
            .surface = .hex(0x181825),
            .text = .hex(0xcdd6f4),
            .text_muted = .hex(0x959bb3), // Overlay 2 0x9399b2, raised to 4.5:1 on control
            .accent = .hex(0x89b4fa),
            .caret = .hex(0xf5e0dc),
            .selection = .hex(0x434c68), // surface0 0x313244 a fifth of the way to the accent (5.9:1 for text)
            .selection_unfocused = .hex(0x313244),
            .border = .hex(0x7f849c),
            .control = .hex(0x313244),
            .control_hover = .hex(0x45475a),
            .on_accent = .hex(0x11111b),
            .scrollbar = .hexa(0x6c7086d9), // was 0x60 alpha: raised to 3:1
            .scrollbar_hot = .hexa(0x9399b2a0),
            .invalid = .hex(0xf38ba8), // Mocha red
            .warning = .hex(0xf9e2af), // Mocha yellow
        },
        .syntax = .init(.{
            .keyword = .{ .color = .hex(0xcba6f7) }, // mauve
            .function = .{ .color = .hex(0x89b4fa) }, // blue
            .type = .{ .color = .hex(0xf9e2af) }, // yellow
            .variable = .{ .color = .hex(0xcdd6f4) }, // text
            .constant = .{ .color = .hex(0xf38ba8) }, // red
            .string = .{ .color = .hex(0xa6e3a1) }, // green
            .number = .{ .color = .hex(0xfab387) }, // peach
            .comment = .{ .color = .hex(0x9399b2), .italic = true }, // overlay 2
            .operator = .{ .color = .hex(0x89dceb) }, // sky
            .punctuation = .{ .color = .hex(0x9399b2) }, // overlay 2
            .property = .{ .color = .hex(0xb4befe) }, // lavender
            .tag = .{ .color = .hex(0xcba6f7) }, // mauve
            .attribute = .{ .color = .hex(0xf9e2af) }, // yellow
            .namespace = .{ .color = .hex(0xb4befe) }, // lavender
            .macro = .{ .color = .hex(0x94e2d5) }, // teal
            .escape = .{ .color = .hex(0xf5c2e7) }, // pink
            .label = .{ .color = .hex(0x74c7ec) }, // sapphire
            .@"error" = .{ .color = .hex(0xf38ba8) }, // red
            .heading = .{ .color = .hex(0xf38ba8), .bold = true }, // red
            .emphasis = .{ .color = .hex(0xf5c2e7), .italic = true }, // pink
            .strong = .{ .color = .hex(0xfab387), .bold = true }, // peach
            .link = .{ .color = .hex(0x74c7ec) }, // sapphire
            .literal = .{ .color = .hex(0xa6e3a1) }, // green
        }),
    };

    /// Catppuccin Latte, text_muted (Subtext 1), accent, caret (Text),
    /// selections and the scrollbar thumbs adjusted for contrast.
    pub const light: Theme = .{
        .scheme = .light,
        .colors = .{
            .background = .hex(0xeff1f5),
            .surface = .hex(0xe6e9ef),
            .text = .hex(0x4c4f69),
            .text_muted = .hex(0x53546b), // Subtext 1 0x5c5f77, darkened past 4.5:1 on control (4.78:1, a margin for other checkers' rounding)
            .accent = .hex(0x164fba), // Latte blue 0x1e66f5, darkened past 4.5:1 on control (4.75:1; matched letters)
            .caret = .hex(0x4c4f69),
            .selection = .hex(0xbecae1), // mantle 0xdce0e8 15% of the way to the accent (4.8:1 for text)
            .selection_unfocused = .hex(0xdce0e8),
            .border = .hex(0x7c7f93),
            .control = .hex(0xccd0da),
            .control_hover = .hex(0xc2c6d0), // Latte surface1 0xbcc0cc, lightened to 4.7:1 for text
            .on_accent = .hex(0xffffff),
            .scrollbar = .hexa(0x7c7f93f6), // was 0x60 alpha: raised to 3:1
            .scrollbar_hot = .hexa(0x5c5f77ff), // was 0xa0: opaque, to stay darker than at rest
            .invalid = .hex(0xb80d32), // Latte red 0xd20f39, darkened past 4.5:1 (5.5:1 on surface)
            .warning = .hex(0x8a5a0b), // Latte yellow 0xdf8e1d, darkened past 3:1 (4.6:1 on surface)
        },
        // Latte's hues, darkened where needed to 4.5:1 on the background.
        .syntax = .init(.{
            .keyword = .{ .color = .hex(0x7a2bd9) }, // mauve 0x8839ef
            .function = .{ .color = .hex(0x1e57d6) }, // blue 0x1e66f5
            .type = .{ .color = .hex(0x8a5a0b) }, // yellow 0xdf8e1d
            .variable = .{ .color = .hex(0x4c4f69) }, // text
            .constant = .{ .color = .hex(0xb80d32) }, // red 0xd20f39
            .string = .{ .color = .hex(0x2f7a1f) }, // green 0x40a02b
            .number = .{ .color = .hex(0xb04a08) }, // peach 0xfe640b
            .comment = .{ .color = .hex(0x5c5f77), .italic = true }, // subtext 1
            .operator = .{ .color = .hex(0x0b6e7a) }, // sky 0x04a5e5
            .punctuation = .{ .color = .hex(0x5c5f77) }, // subtext 1
            .property = .{ .color = .hex(0x5a4fc4) }, // lavender 0x7287fd
            .tag = .{ .color = .hex(0x7a2bd9) }, // mauve
            .attribute = .{ .color = .hex(0x8a5a0b) }, // yellow
            .namespace = .{ .color = .hex(0x5a4fc4) }, // lavender
            .macro = .{ .color = .hex(0x0f6b70) }, // teal 0x179299
            .escape = .{ .color = .hex(0xa8327f) }, // pink 0xea76cb
            .label = .{ .color = .hex(0x166e98) }, // sapphire 0x209fb5
            .@"error" = .{ .color = .hex(0xb80d32) }, // red
            .heading = .{ .color = .hex(0xb80d32), .bold = true }, // red
            .emphasis = .{ .color = .hex(0xa8327f), .italic = true }, // pink
            .strong = .{ .color = .hex(0xb04a08), .bold = true }, // peach
            .link = .{ .color = .hex(0x166e98) }, // sapphire
            .literal = .{ .color = .hex(0x2f7a1f) }, // green
        }),
    };

    /// WCAG contrast ratio of two opaque colors: 1 (same) to 21 (black on
    /// white). 4.5 is the least for text (AA), 3 for other things seen.
    pub fn contrast(a: Color, b: Color) f32 {
        const la = luminance(a);
        const lb = luminance(b);
        return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
    }

    /// The contrast of `fg` over the opaque `bg`, a translucent `fg`
    /// mixed over it first in linear light, as `audit` judges each pair.
    pub const contrastOver = mixedContrast;

    /// A color role: a field of `Colors`.
    pub const Role = std.meta.FieldEnum(Colors);

    /// What is drawn in front: a color role, or a kind of code token's
    /// color (`syntax`).
    pub const Ink = union(enum) {
        color: Role,
        syntax: Syntax,

        /// The role's name: `text_muted`, `syntax.comment`.
        pub fn name(ink: Ink) []const u8 {
            return switch (ink) {
                .color => |r| @tagName(r),
                .syntax => |k| switch (k) {
                    inline else => |c| "syntax." ++ @tagName(c),
                },
            };
        }
    };

    /// Which WCAG 2.2 success criterion a pair answers to.
    pub const Criterion = enum {
        /// 1.4.3 Contrast (Minimum): text, 4.5:1.
        text,
        /// 1.4.11 Non-text Contrast: edges, marks, the caret, 3:1.
        non_text,
        /// 1.4.6 Contrast (Enhanced): text, 7:1 (a theme at `.aaa`).
        text_enhanced,

        /// The criterion's number: "1.4.3", "1.4.11" or "1.4.6".
        pub fn number(c: Criterion) []const u8 {
            return switch (c) {
                .text => "1.4.3",
                .text_enhanced => "1.4.6",
                .non_text => "1.4.11",
            };
        }
    };

    /// One thing zui draws on another, and the least contrast it needs.
    pub const Pair = struct {
        /// What is drawn: text, a mark, an edge.
        fg: Ink,
        /// What it is drawn on.
        bg: Role,
        /// The least contrast ratio: 4.5 for text, 3 for non-text.
        min: f32,
        criterion: Criterion,
    };

    /// A pair `exempt` leaves out of the audit.
    pub const Exempt = struct { fg: Ink, bg: Role };

    /// A pair under its minimum in a theme.
    pub const Finding = struct {
        pair: Pair,
        ratio: f32,
    };

    /// Every pair zui's widgets draw, the rules `audit` checks. Disabled
    /// controls are left out: WCAG exempts inactive components.
    // ponytail: pairs between one theme's colors. A style or scoped
    // theme is audited as the whole theme it makes (`Warned.check`):
    // its text on its own `background`, though a style that sets the
    // background of a widget that paints none is seen over the
    // enclosing theme's. Audit a scope against what's under it if that
    // misleads.
    pub const pairs: []const Pair = &pair_table;

    /// Findings `audit` can return at most: one per pair.
    pub const max_findings = pair_table.len;

    /// Checks every pair in `pairs` that `t.exempt` doesn't list (a
    /// translucent foreground as it shows over its background), and
    /// writes those under their minimum into `buf`, in table order.
    /// Returns the part of `buf` written; stops when `buf` is full
    /// (`max_findings` always holds them all). Works at comptime.
    pub fn audit(t: *const Theme, buf: []Finding) []Finding {
        var n: usize = 0;
        for (pairs) |pair| {
            if (n == buf.len) break;
            if (t.exempts(pair)) continue;
            const p = t.atLevel(pair);
            const ratio = mixedContrast(t.inkColor(p.fg), t.roleColor(p.bg));
            if (ratio < p.min) {
                buf[n] = .{ .pair = p, .ratio = ratio };
                n += 1;
            }
        }
        return buf[0..n];
    }

    /// For a theme pack's tests: fails if any pair is under its minimum,
    /// after logging every one as a `core` warning (roles, ratio,
    /// criterion, both colors).
    pub fn expectReadable(t: *const Theme) error{TestUnexpectedResult}!void {
        var buf: [max_findings]Finding = undefined;
        const found = t.audit(&buf);
        for (found) |x| log.warn("{f}", .{t.describe(x)});
        if (found.len > 0) return error.TestUnexpectedResult;
    }

    /// A state a style gives a look for (#953).
    pub const StateName = std.meta.FieldEnum(Style.States);

    /// What a widget draws with a style, for `auditStyle` (#952).
    pub const StyleUse = struct {
        /// The roles of the text it draws on its paints: `text`,
        /// `on_accent` on a filled primary button, `accent` on an outline
        /// or flat one; a tab strip's chosen and other tabs both.
        text: []const Role = &.{.text},
        /// What lies beneath its box: a translucent paint is read over
        /// it, its border and focus ring against it. A popup's, a
        /// dialog's or a panel's `surface`.
        beneath: Role = .background,
        /// A mark it draws over its paint in this role (a tab's accent
        /// underline, a chosen segment's accent fill), read on the paint
        /// at 3:1 (4.5:1 at `.aaa`).
        mark: ?Role = null,
        /// The checked variant's background is the mark (a chosen
        /// segment's or toggle's fill, in the accent's place): read
        /// against the style's own paint (or what's beneath) at 3:1, and
        /// `mark` not read on it.
        checked_mark: bool = false,
        /// The widget's own fill where the style paints none (a filled
        /// button's `control` or `accent`): its text read on it under a
        /// state's opacity. Null: none drawn, nothing read.
        paint: ?Role = null,
    };

    /// Where a style's look falls under its minimum (`auditStyle`).
    pub const StyleFinding = struct {
        /// The state whose look it is (#953); null the style's own. Of
        /// several at once (`with`), the last `Style.resolve` lays.
        state: ?StateName = null,
        /// Every state of the look read (checked and hovered...).
        with: Style.State = .{},
        /// Its text or a mark on its paint, its border on what's beneath,
        /// or its focus ring on what it is drawn over.
        what: enum { text, outline, border, mark } = .text,
        /// The foreground's color, and the color it is read on: a
        /// paint's least contrasting stop over what's beneath.
        fg: Color,
        bg: Color,
        ratio: f32,
        min: f32,

        /// One line: `text on a style's own background is 2.01:1, under
        /// 4.5:1 (WCAG 1.4.3; #777777 on #ffffff)`.
        pub fn format(x: StyleFinding, w: *std.Io.Writer) std.Io.Writer.Error!void {
            var names: [48]u8 = undefined;
            var n: usize = 0;
            inline for (.{ "checked", "focused", "hover", "pressed" }) |name| if (@field(x.with, name)) {
                if (n > 0) {
                    names[n] = '+';
                    n += 1;
                }
                @memcpy(names[n..][0..name.len], name);
                n += name.len;
            };
            const state = if (n > 0) names[0..n] else if (x.state) |st| @tagName(st) else "own";
            switch (x.what) {
                .text => try w.print("text on a style's {s} background is {d:.2}:1, under {d}:1 (WCAG {s}; ", .{ state, x.ratio, x.min, if (x.min > 4.5) "1.4.6" else "1.4.3" }),
                .mark => try w.print("an accent mark on a style's {s} background is {d:.2}:1, under {d}:1 (WCAG 1.4.11; ", .{ state, x.ratio, x.min }),
                .border => try w.print("a style's {s} border on what's beneath is {d:.2}:1, under {d}:1 (WCAG 1.4.11; ", .{ state, x.ratio, x.min }),
                .outline => try w.print("a style's {s} focus ring is {d:.2}:1, under {d}:1 (WCAG 1.4.11; ", .{ state, x.ratio, x.min }),
            }
            try w.print("#{x:0>2}{x:0>2}{x:0>2} on #{x:0>2}{x:0>2}{x:0>2})", .{ x.fg.r, x.fg.g, x.fg.b, x.bg.r, x.bg.g, x.bg.b });
        }
    };

    /// Checks what a widget draws with style `s` as `use` says (#952,
    /// #953), its own look and each look its states make, alone and
    /// together as `Style.resolve` lays them (checked and hovered,
    /// hovered and focused...), but disabled (WCAG 1.4.3 exempts what
    /// can't be used): its text on each paint, 4.5:1 (7:1 at `.aaa`);
    /// its mark on each paint, its border on what's beneath and its focus
    /// ring, 3:1 (4.5:1 at `.aaa`). A gradient is read by its least
    /// contrasting stop, a translucent paint over what's beneath
    /// (`use.beneath`; with a `backdrop`, anything may be: over black and
    /// over white), a state's opacity as the box drawn over what's
    /// beneath at it. A ring drawn inside the box (a negative offset) is
    /// read on the paint, one outside it on what's beneath (with a color
    /// of its own: the accent's is the theme's pair). `t` is the theme
    /// the widget is in (`s`'s colors are laid over it). Writes those
    /// under into `buf`, each once; returns the part written.
    pub fn auditStyle(t: *const Theme, s: Style, use: StyleUse, buf: []StyleFinding) []StyleFinding {
        var a: StyleAudit = .{
            .out = buf,
            .beneath = t.roleColor(use.beneath),
            .text_min = if (t.level == .aaa) 7 else 4.5,
            .edge_min = if (t.level == .aaa) 4.5 else 3,
        };
        const beneaths: []const Color = if (s.backdrop != null) &.{ .hex(0x000000), .hex(0xffffff) } else &.{a.beneath};
        for (beneaths) |under| {
            a.beneath = under;
            // Every state but disabled, alone and together: bits 0..63
            // over checked, group hover, group focus, focused, hover,
            // pressed.
            for (0..64) |bits| {
                const st: Style.State = .{ .checked = bits & 1 != 0, .group_hover = bits & 2 != 0, .group_focus = bits & 4 != 0, .focused = bits & 8 != 0, .hover = bits & 16 != 0, .pressed = bits & 32 != 0 };
                // The last state set that has a variant: a look of its
                // own, else one already read.
                var last: ?StateName = null;
                inline for (.{ "checked", "group_hover", "group_focus", "focused", "hover", "pressed" }) |name| if (@field(st, name) and @field(s.states, name) != null) {
                    last = @field(StateName, name);
                };
                if (bits != 0 and last == null) continue;
                const r = s.resolve(st);
                const th = t.styled(.{ .colors = r.style.colors });
                a.state = last;
                a.with = if (bits == 0) .{} else st;
                a.opacity = r.opacity;
                const own_mark = use.checked_mark and r.background_from == .checked;
                // Checked with no paint of its own, a later state's
                // background gave way: the widget's own selection shows,
                // which isn't the style's to read.
                var gave_way = false;
                if (st.checked and r.background_from != .checked) inline for (.{ "group_hover", "group_focus", "focused", "hover", "pressed" }) |name| {
                    if (@field(st, name)) if (@field(s.states, name)) |v| if (v.background != null) {
                        gave_way = true;
                    };
                };
                a.look(&th, use, .{ .background = if (gave_way) null else r.style.background, .border = r.style.border, .outline = r.style.outline }, own_mark);
                // A chosen fill in the accent's place is the mark: told
                // apart from the paint it replaces.
                if (own_mark) a.paintOnPaint(r.style.background.?, s.background);
                // Layers drawn over the background: text read on each.
                for (r.style.layers) |layer| a.look(&th, use, .{ .background = layer, .border = null, .outline = null }, false);
            }
        }
        return buf[0..a.n];
    }

    /// `auditStyle`'s findings as they come.
    const StyleAudit = struct {
        out: []StyleFinding,
        n: usize = 0,
        beneath: Color,
        text_min: f32,
        edge_min: f32,
        /// The look being read: its state, all its states, its opacity.
        state: ?StateName = null,
        with: Style.State = .{},
        opacity: f32 = 1,

        const Parts = struct { background: ?Style.Paint, border: ?Style.Border, outline: ?Style.Outline };

        fn look(a: *StyleAudit, th: *const Theme, use: StyleUse, p: Parts, no_mark: bool) void {
            if (p.background) |bg| {
                for (use.text) |r| a.onPaint(.text, th.roleColor(r), bg, a.text_min);
                if (!no_mark) if (use.mark) |m| a.onPaint(.mark, th.roleColor(m), bg, a.edge_min);
            } else if (use.paint) |fill| if (a.opacity < 1) {
                // The widget's own fill, faded with its text (at full
                // opacity the theme's pairs say it).
                for (use.text) |r| a.onPaint(.text, th.roleColor(r), .{ .solid = th.roleColor(fill) }, a.text_min);
            };
            if (p.border) |b| a.paintOn(b.paint);
            if (p.outline) |o| {
                const ring = o.color orelse th.colors.accent;
                if (o.offset < 0) {
                    if (p.background) |bg| a.onPaint(.outline, ring, bg, a.edge_min);
                } else if (o.color != null) a.pair(.outline, ring, a.beneath, a.edge_min);
            }
        }

        fn stopsOf(p: Style.Paint) []const path.Stop {
            return switch (p) {
                .solid => &.{},
                .linear => |g| g.stops[0..@min(g.stops.len, Style.max_stops)],
                .conic => |g| g.stops[0..@min(g.stops.len, Style.max_stops)],
                .radial => |g| g.stops[0..@min(g.stops.len, Style.max_stops)],
            };
        }

        /// `p`'s colors over what's beneath: its stops', or its own.
        fn colorsOf(a: *const StyleAudit, p: Style.Paint, out: *[Style.max_stops]Color) []const Color {
            if (p == .solid) {
                out[0] = a.over(p.solid);
                return out[0..1];
            }
            const stops = stopsOf(p);
            for (stops, out[0..stops.len]) |stop, *o| o.* = a.over(stop.color);
            return out[0..stops.len];
        }

        /// `c` (straight, maybe translucent) over what's beneath.
        fn over(a: *const StyleAudit, c: Color) Color {
            return a.beneath.mix(.{ .r = c.r, .g = c.g, .b = c.b }, @as(f32, @floatFromInt(c.a)) / 255);
        }

        /// `ink` on paint `p` (over what's beneath), by its least
        /// contrasting stop.
        fn onPaint(a: *StyleAudit, what: @FieldType(StyleFinding, "what"), ink: Color, p: Style.Paint, m: f32) void {
            var buf: [Style.max_stops]Color = undefined;
            var worst: ?StyleFinding = null;
            for (a.colorsOf(p, &buf)) |bg| {
                const x = a.finding(what, ink, bg, m);
                if (worst == null or x.ratio < worst.?.ratio) worst = x;
            }
            if (worst) |x| a.add(x);
        }

        /// A border's paint on what's beneath, by its least contrasting
        /// stop.
        fn paintOn(a: *StyleAudit, p: Style.Paint) void {
            const solid = [_]path.Stop{.{ .offset = 0, .color = if (p == .solid) p.solid else .hex(0) }};
            var worst: ?StyleFinding = null;
            for (if (p == .solid) &solid else stopsOf(p)) |stop| {
                const x = a.finding(.border, stop.color, a.beneath, a.edge_min);
                if (worst == null or x.ratio < worst.?.ratio) worst = x;
            }
            if (worst) |x| a.add(x);
        }

        /// A chosen paint `p` against `base` (the style's own paint, else
        /// what's beneath), by their least contrasting stops, as a mark.
        fn paintOnPaint(a: *StyleAudit, p: Style.Paint, base: ?Style.Paint) void {
            var pb: [Style.max_stops]Color = undefined;
            var bb: [Style.max_stops]Color = undefined;
            const under: []const Color = if (base) |b| a.colorsOf(b, &bb) else &.{a.beneath};
            var worst: ?StyleFinding = null;
            for (a.colorsOf(p, &pb)) |fg| for (under) |bg| {
                const x = a.finding(.mark, fg, bg, a.edge_min);
                if (worst == null or x.ratio < worst.?.ratio) worst = x;
            };
            if (worst) |x| a.add(x);
        }

        /// `fg` read on `bg` in the look being read: both, under a
        /// state's opacity, mixed toward what's beneath.
        fn finding(a: *const StyleAudit, what: @FieldType(StyleFinding, "what"), fg: Color, bg: Color, m: f32) StyleFinding {
            var f = fg;
            var b = bg;
            if (a.opacity < 1) {
                // The ink on its paint first, then the layer faded over
                // what's beneath, as the renderer puts a group back.
                const inked = bg.mix(.{ .r = fg.r, .g = fg.g, .b = fg.b }, @as(f32, @floatFromInt(fg.a)) / 255);
                f = a.beneath.mix(inked, a.opacity);
                b = a.beneath.mix(bg, a.opacity);
            }
            return .{ .state = a.state, .with = a.with, .what = what, .fg = fg, .bg = bg, .ratio = mixedContrast(f, b), .min = m };
        }

        fn pair(a: *StyleAudit, what: @FieldType(StyleFinding, "what"), fg: Color, bg: Color, m: f32) void {
            a.add(a.finding(what, fg, bg, m));
        }

        /// Kept when under its minimum and not found already (the same
        /// colors read in another look).
        fn add(a: *StyleAudit, x: StyleFinding) void {
            if (x.ratio >= x.min or a.n == a.out.len) return;
            for (a.out[0..a.n]) |y| if (y.what == x.what and std.meta.eql(y.fg, x.fg) and std.meta.eql(y.bg, x.bg) and y.ratio == x.ratio) return;
            a.out[a.n] = x;
            a.n += 1;
        }
    };

    /// `comptime Theme.assertReadable(my_theme)`: a compile error naming
    /// the first pair under its minimum, with its ratio.
    pub fn assertReadable(comptime t: Theme) void {
        @setEvalBranchQuota(100_000);
        var buf: [max_findings]Finding = undefined;
        const found = t.audit(&buf);
        if (found.len > 0) {
            const x = found[0];
            @compileError(std.fmt.comptimePrint("theme: {s} on {t} is {d:.2}:1, under {d}:1 (WCAG {s}; {d} pairs fail)", .{
                x.pair.fg.name(), x.pair.bg, x.ratio, x.pair.min, x.pair.criterion.number(), found.len,
            }));
        }
    }

    /// A finding as one line: `text_muted on background is 4.48:1, under
    /// 4.5:1 (WCAG 1.4.3; #777777 on #ffffff)`; print it with `{f}`.
    pub fn describe(t: *const Theme, x: Finding) Described {
        return .{ .finding = x, .fg = t.inkColor(x.pair.fg), .bg = t.roleColor(x.pair.bg) };
    }

    /// A finding with its colors, for `{f}` (`describe`).
    pub const Described = struct {
        finding: Finding,
        fg: Color,
        bg: Color,

        /// Writes the finding as one line (see `describe`).
        pub fn format(d: Described, w: *std.Io.Writer) std.Io.Writer.Error!void {
            const p = d.finding.pair;
            try w.print("{s} on {t} is {d:.2}:1, under {d}:1 (WCAG {s}; #{x:0>2}{x:0>2}{x:0>2} on #{x:0>2}{x:0>2}{x:0>2})", .{
                p.fg.name(), p.bg,   d.finding.ratio, p.min,  p.criterion.number(),
                d.fg.r,      d.fg.g, d.fg.b,          d.bg.r, d.bg.g,
                d.bg.b,
            });
        }
    };

    fn exempts(t: *const Theme, p: Pair) bool {
        for (t.exempt) |e| if (std.meta.eql(e.fg, p.fg) and e.bg == p.bg) return true;
        return false;
    }

    fn roleColor(t: *const Theme, r: Role) Color {
        return switch (r) {
            .warning => t.colors.warningColor(),
            .divider => t.colors.dividerColor(),
            inline else => |k| @field(t.colors, @tagName(k)),
        };
    }

    /// The color of `ink` in this theme (a role's, or a syntax kind's).
    pub fn inkColor(t: *const Theme, ink: Ink) Color {
        return switch (ink) {
            .color => |r| t.roleColor(r),
            .syntax => |k| t.syntax.get(k).color,
        };
    }

    /// This theme with `accent` (opaque; the desktop's, `Ui.system`) as
    /// its accent color, made readable: if a pair with the accent in it
    /// (`pairs`, less `exempt`) falls under its minimum, the accent is
    /// mixed toward white (a dark theme) or black (a light one) in sRGB,
    /// in steps of 1/64, and the first mix that passes them all is
    /// taken. That moves only its lightness: the hue stays, so the
    /// desktop's orange is still orange, lighter or darker. If nothing
    /// that way passes, the other way (darker on dark) is tried; if that
    /// fails too, the theme keeps its own accent.
    pub fn withAccent(t: Theme, accent: Color) Theme {
        const toward: u8 = if (t.scheme == .dark) 255 else 0;
        var out = t;
        for ([_]u8{ toward, 255 - toward }) |to| {
            var k: u16 = 0;
            while (k <= 64) : (k += 1) {
                out.colors.accent = mix(accent, to, k);
                if (out.accentReads()) return out;
            }
        }
        return t;
    }

    fn accentReads(t: *const Theme) bool {
        for (pairs) |pair| {
            const has = pair.bg == .accent or std.meta.eql(pair.fg, Ink{ .color = .accent });
            if (!has or t.exempts(pair)) continue;
            const p = t.atLevel(pair);
            if (mixedContrast(t.inkColor(p.fg), t.roleColor(p.bg)) < p.min) return false;
        }
        return true;
    }

    /// `c` mixed `k`/64 of the way to the gray `toward`, opaque.
    fn mix(c: Color, toward: u8, k: u16) Color {
        const ch = struct {
            fn f(v: u8, to: u8, n: u16) u8 {
                const a: i32 = v;
                return @intCast(a + @divTrunc((@as(i32, to) - a) * n, 64));
            }
        }.f;
        return .{ .r = ch(c.r, toward, k), .g = ch(c.g, toward, k), .b = ch(c.b, toward, k), .a = 255 };
    }

    /// This theme for high contrast (`Ui.high_contrast`, the desktop's
    /// `System.contrast`), held to `.aaa` (7:1 text, 4.5:1 edges and
    /// marks), as Windows' contrast themes and GNOME's high contrast do
    /// it: pure black (dark) or white (light) behind, text the opposite,
    /// muted text and edges near it, opaque scrollbar thumbs, nothing
    /// exempt. The neutrals are zui's; the theme's accent, error and warning colors
    /// and syntax colors keep their hues, lightened (dark) or darkened
    /// (light) until they read at 7:1 (the accent through `withAccent`).
    /// Spacing, radii, text sizes and the scheme stay; applying it twice
    /// changes nothing more.
    // ponytail: colors only. Widths stay: Windows draws 2 px focus
    // rings and borders in its contrast themes. Styles (#416) didn't
    // bring line widths: borders are drawn by 9 widgets with widths of
    // their own; a `lines` token they all read would let a style and
    // high contrast thicken them.
    pub fn highContrast(t: Theme) Theme {
        const is_dark = t.scheme == .dark;
        const to: u8 = if (is_dark) 255 else 0;
        var out = t;
        out.level = .aaa;
        out.exempt = &.{};
        out.colors = if (is_dark) high_contrast_dark else high_contrast_light;
        const bgs = [_]Color{ out.colors.background, out.colors.surface };
        out.colors.invalid = raise(t.colors.invalid, &bgs, to, 7);
        // None named: it follows the accent, raised below.
        out.colors.warning = if (t.colors.warning) |w| raise(w, &bgs, to, 7) else null;
        // Lines between regions at the border's full 4.5:1.
        out.colors.divider = out.colors.border;
        for (std.enums.values(Syntax)) |k| {
            const s = out.syntax.getPtr(k);
            s.color = if (std.meta.eql(s.color, t.colors.text)) out.colors.text else raise(s.color, bgs[0..1], to, 7);
        }
        return out.withAccent(t.colors.accent);
    }

    /// `highContrast`'s neutrals; its accent is kept when the theme's
    /// own can't be made to read.
    const high_contrast_dark: Colors = .{
        .background = .hex(0x000000),
        .surface = .hex(0x121212),
        .text = .hex(0xffffff),
        .text_muted = .hex(0xc8c8c8),
        .accent = .hex(0x8cc8ff),
        .caret = .hex(0xffffff),
        .selection = .hex(0x1f3f73),
        .selection_unfocused = .hex(0x2e2e2e),
        .border = .hex(0xb4b4b4),
        .control = .hex(0x262626),
        .control_hover = .hex(0x3d3d3d),
        .on_accent = .hex(0x000000),
        .scrollbar = .hex(0xa6a6a6),
        .scrollbar_hot = .hex(0xffffff),
    };
    const high_contrast_light: Colors = .{
        .background = .hex(0xffffff),
        .surface = .hex(0xf2f2f2),
        .text = .hex(0x000000),
        .text_muted = .hex(0x3d3d3d),
        .accent = .hex(0x0b3d91),
        .caret = .hex(0x000000),
        .selection = .hex(0xb3d1ff),
        .selection_unfocused = .hex(0xe6e6e6),
        .border = .hex(0x4d4d4d),
        .control = .hex(0xe0e0e0),
        .control_hover = .hex(0xcccccc),
        .on_accent = .hex(0xffffff),
        .scrollbar = .hex(0x575757),
        .scrollbar_hot = .hex(0x000000),
    };

    /// `p` as this theme's `level` holds it: at `.aaa`, 7:1 for text
    /// (WCAG 1.4.6) and 4.5:1 for the rest.
    fn atLevel(t: *const Theme, p: Pair) Pair {
        if (t.level == .aa) return p;
        var q = p;
        if (p.criterion == .text) {
            q.min = 7;
            q.criterion = .text_enhanced;
        } else q.min = 4.5;
        return q;
    }

    /// `c` mixed toward the gray `to` in steps of 1/64 until it reads at
    /// `min` on every one of `bgs`; `to` itself if nothing short of it does.
    fn raise(c: Color, bgs: []const Color, to: u8, min: f32) Color {
        var k: u16 = 0;
        while (k < 64) : (k += 1) {
            const m = mix(c, to, k);
            for (bgs) |b| {
                if (mixedContrast(m, b) < min) break;
            } else return m;
        }
        return mix(c, to, 64);
    }

    /// This theme with `s`'s overrides laid over it (`Style`).
    /// Colors `s` names replace the theme's; its radius and text size
    /// set the medium token of their scale and the other steps keep
    /// their ratio to it. Negative sizes are 0. Its `padding` isn't a
    /// token (#1158): the widget given the style reads it, so what a
    /// card holds keeps the theme's spacing.
    pub fn styled(t: Theme, s: Style) Theme {
        var out = t;
        inline for (@typeInfo(ColorOverrides).@"struct".field_names) |name|
            if (@field(s.colors, name)) |c| {
                @field(out.colors, name) = c;
            };
        if (s.radius) |r| scaleTo(&out.radii, "md", r, &.{ "sm", "md", "lg" });
        if (s.text_size) |z| scaleTo(&out.text_sizes, "body", z, &.{ "overline", "caption", "body", "code", "subtitle", "heading", "title", "headline", "display" });
        if (s.control_height) |h| out.control_height = @max(0, h);
        if (s.line_height) |l| out.line_height = l;
        return out;
    }

    /// Sets `scale`'s `mid` step to `v` (at least 0) and each of `steps`
    /// in proportion; all of them `v` when `mid` was 0.
    fn scaleTo(scale: anytype, comptime mid: []const u8, v: f32, comptime steps: []const []const u8) void {
        const to = @max(0, v);
        const from = @field(scale, mid);
        inline for (steps) |name| {
            @field(scale, name) = if (from > 0) @field(scale, name) * to / from else to;
        }
    }

    /// The scrollbar style for `Scroll.bars`: the theme's thumbs on a
    /// transparent track.
    pub fn scrollbar(t: *const Theme) Scroll.BarStyle {
        return .{ .track = .transparent, .thumb = t.colors.scrollbar, .thumb_hot = t.colors.scrollbar_hot };
    }
};

/// Some of a theme's tokens set apart for one widget or a region
/// (`Options.style`, `Frame.pushStyle`), laid over the theme in effect
/// (`Theme.styled`): what's left null stays the theme's. Tokens, not
/// rules: a style names the same roles and sizes a theme does, and
/// nothing cascades but the theme it ends up as.
///
/// Its look (#951: `background`, `border`, `shadows`, `outline`,
/// `states`, `transform`, `transition`, `backdrop`) is the widget's own:
/// read from the style a widget is given, never from a region's
/// (`Frame.pushStyle` lays only the tokens over the theme), as CSS's
/// box properties don't inherit. Lengths are logical pixels.
pub const Style = struct {
    /// Colors by role (`Theme.Colors`); null keeps the theme's.
    colors: ColorOverrides = .{},
    /// Corner radius in logical pixels: the theme's medium radius
    /// (`radii.md`, buttons, fields, panels) becomes this, its small and
    /// large ones scaled with it (`full` stays).
    radius: ?f32 = null,
    /// The widget's own padding in logical pixels (a panel's inside its
    /// edge; `paddingOr`), in place of the theme's `spacing.md`. Only
    /// the widget given the style reads it: the spacing of what it holds
    /// stays the theme's (#1158: a card of `padding = 0` once zeroed
    /// every gap inside it).
    padding: ?f32 = null,

    /// Text size in logical pixels: the theme's body size
    /// (`text_sizes.body`) becomes this, the caption, code and title sizes
    /// scaled with it.
    text_size: ?f32 = null,
    /// A control's height in logical pixels (`Theme.control_height`).
    control_height: ?f32 = null,
    /// Lines of text this many times their size apart
    /// (`Theme.line_height`, #959): a token, inherited.
    line_height: ?f32 = null,

    /// What fills the widget's box (#952); null the theme's fill.
    background: ?Paint = null,
    /// #1156: paints over `background`, first lowest (CSS's several
    /// background layers, listed top first there); at most `max_layers`.
    layers: []const Paint = &.{},
    /// The box's edge (#952); null the theme's.
    border: ?Border = null,
    /// Shadows under (or, `inset`, inside) the box, first on top as CSS
    /// lists them (#952); at most `max_shadows` drawn.
    shadows: []const Shadow = &.{},
    /// The ring a keyboard focus draws (#952); null the theme's.
    outline: ?Outline = null,
    /// The look while hovered, pressed, focused, disabled or checked
    /// (#953), laid over the rest.
    states: States = .{},
    /// The box drawn moved, scaled, turned or sheared (#954); layout
    /// and the room it takes stay.
    transform: ?Transform = null,
    /// How the look eases from one state to the next (#955); null at
    /// once.
    transition: ?Transition = null,
    /// What's behind the box blurred and tinted through it (#956).
    backdrop: ?Backdrop = null,
    /// #1154: the whole box's opacity (0..1) before any state's: 0 with
    /// a `group_hover` of 1 is an overlay shown on its group's hover.
    opacity: ?f32 = null,

    /// Gradient stops a paint draws at most; past it left out.
    pub const max_stops = 8;
    /// Shadows a style draws at most; past it left out.
    pub const max_shadows = 4;

    /// A paint laid on the widget's box, in fractions of it (#952).
    pub const Paint = union(enum) {
        solid: Color,
        /// Along `angle` degrees as CSS's `linear-gradient`: 180 top to
        /// bottom, 90 left to right; the line long enough that the
        /// corners take the end stops.
        /// #1150: `space` where its stops mix (CSS's `in oklab`).
        linear: struct { angle: f32 = 180, stops: []const path.Stop, space: path.Space = .srgb },
        /// Out from `center` (0..1 of the box) to `radius` (a fraction of
        /// half its diagonal): a circle.
        radial: struct { center: Point = .{ .x = 0.5, .y = 0.5 }, radius: f32 = 1, stops: []const path.Stop, space: path.Space = .srgb },
        /// #1156: round `center` from `angle` degrees, clockwise, as
        /// CSS's `conic-gradient(from <angle>)`: 0 up.
        conic: struct { center: Point = .{ .x = 0.5, .y = 0.5 }, angle: f32 = 0, stops: []const path.Stop, space: path.Space = .srgb },
    };

    /// A point in fractions of a box: 0,0 its top left, 1,1 its bottom
    /// right.
    pub const Point = struct { x: f32, y: f32 };

    /// #1156: at most this many `layers` drawn.
    pub const max_layers = 4;

    /// #1156: elevation presets (Material's levels, two shadows each:
    /// a tight key and a soft ambient one), black; 0 none, past 5 the
    /// fifth. ponytail: black only; a tinted set when a design asks.
    pub fn elevation(level: u8) []const Shadow {
        const Lvl = [2]Shadow;
        const levels = comptime [5]Lvl{
            .{ .{ .y = 1, .blur = 2, .color = .hexa(0x0000004d) }, .{ .y = 1, .blur = 3, .spread = 1, .color = .hexa(0x00000026) } },
            .{ .{ .y = 1, .blur = 2, .color = .hexa(0x0000004d) }, .{ .y = 2, .blur = 6, .spread = 2, .color = .hexa(0x00000026) } },
            .{ .{ .y = 1, .blur = 3, .color = .hexa(0x0000004d) }, .{ .y = 4, .blur = 8, .spread = 3, .color = .hexa(0x00000026) } },
            .{ .{ .y = 2, .blur = 3, .color = .hexa(0x0000004d) }, .{ .y = 6, .blur = 10, .spread = 4, .color = .hexa(0x00000026) } },
            .{ .{ .y = 4, .blur = 4, .color = .hexa(0x0000004d) }, .{ .y = 8, .blur = 12, .spread = 6, .color = .hexa(0x00000026) } },
        };
        if (level == 0) return &.{};
        return &levels[@min(level, 5) - 1];
    }

    /// #1156: an inner radius concentric with `outer` inset by `inset`
    /// (a button inside a card): `outer − inset`, never under 0.
    pub fn concentric(outer: f32, inset: f32) f32 {
        if (!std.math.isFinite(outer) or !std.math.isFinite(inset)) return 0;
        return @max(0, outer - inset);
    }

    /// The box's edge: `width` on every side unless `sides` gives each
    /// (top, right, bottom, left), in `paint`.
    pub const Border = struct { width: f32 = 1, sides: ?[4]f32 = null, paint: Paint };

    /// CSS's `box-shadow`: offset `x`, `y`, blurred by `blur` (its blur
    /// radius), grown by `spread`; `inset` inside the box instead.
    pub const Shadow = struct { x: f32 = 0, y: f32 = 0, blur: f32 = 0, spread: f32 = 0, color: Color, inset: bool = false };

    /// The focus ring: `width` wide, `offset` out from the box (negative
    /// inside), in `color` (null the accent).
    pub const Outline = struct { width: f32 = 2, offset: f32 = 0, color: ?Color = null };

    /// What a state changes (#953): a style's look less its states, so
    /// a state holds no state of its own.
    /// #1152: `top` laid over `base`, field by field (what `top` sets
    /// wins; nested fields and state variants merged the same way; a
    /// list it gives in place of `base`'s): named styles composed left
    /// to right, `"card activatable"`.
    pub fn over(base: Style, top: Style) Style {
        return overlayOf(Style, base, top);
    }

    pub const Variant = struct {
        colors: ColorOverrides = .{},
        background: ?Paint = null,
        border: ?Border = null,
        /// Replace the style's shadows when not null.
        shadows: ?[]const Shadow = null,
        outline: ?Outline = null,
        transform: ?Transform = null,
        /// The whole box's opacity, 0 to 1.
        opacity: ?f32 = null,
    };

    /// The look per state; laid checked, focused (by the keyboard),
    /// hover, pressed, disabled, the later winning.
    pub const States = struct {
        hover: ?Variant = null,
        pressed: ?Variant = null,
        focused: ?Variant = null,
        disabled: ?Variant = null,
        /// Checked, chosen, selected: a tab shown, a row picked, a
        /// segment on.
        checked: ?Variant = null,
        /// #1154: while the group around it (a card, a tile) is hovered
        /// (Tailwind's `group-hover`): a tile's overlay shown.
        group_hover: ?Variant = null,
        /// #1154: while the keyboard's focus is anywhere in its group
        /// (CSS's `:focus-within` on the group): the same shown by keys.
        group_focus: ?Variant = null,
    };

    /// CSS's transform as one shape (#954): about `origin` (fractions of
    /// the box), scaled by `scale`, sheared by `skew` (degrees), turned
    /// by `rotate` (degrees, clockwise), moved by `translate` (logical
    /// px), in that order.
    pub const Transform = struct {
        scale: [2]f32 = .{ 1, 1 },
        rotate: f32 = 0,
        skew: [2]f32 = .{ 0, 0 },
        translate: [2]f32 = .{ 0, 0 },
        origin: [2]f32 = .{ 0.5, 0.5 },
    };

    /// What a widget is in this frame, for `resolve` (#953).
    pub const State = packed struct(u8) {
        hover: bool = false,
        /// Held: the button went down on it and hasn't come up.
        pressed: bool = false,
        /// Focused by the keyboard (`Frame.focusVisible`): a click's
        /// focus isn't.
        focused: bool = false,
        disabled: bool = false,
        /// Checked, chosen, selected, on.
        checked: bool = false,
        /// #1154: the group it's in (`Frame.beginGroup`) is hovered.
        group_hover: bool = false,
        /// #1154: the keyboard's focus is in its group (focus within).
        group_focus: bool = false,
        _: u1 = 0,
    };

    /// A style in a state (`resolve`).
    pub const Resolved = struct {
        /// The style with its state's variants laid over it, `states`
        /// empty.
        style: Style,
        /// The whole box's opacity, 0 to 1.
        opacity: f32 = 1,
        /// A variant set the background: the widget's own fill for that
        /// state (a hovered row's, a selected one's) gives way to it.
        background_by_state: bool = false,
        /// The state whose variant gave the background, when one did.
        background_from: ?std.meta.FieldEnum(States) = null,
    };

    /// `s` in state `st` (#953): the variants `st` has laid over it in
    /// the order checked, focused, hover, pressed, disabled, each field
    /// a variant sets replacing what's below it (pressed beats hover,
    /// disabled beats all); a state without a variant changes nothing
    /// (the widget's own rule shows it). Focused by the keyboard, an
    /// outline under 1 px is 2 and the box is opaque: no state hides the
    /// focus ring. A NaN opacity is 1.
    ///
    /// Checked, no later state's background replaces the chosen one (a
    /// hovered or held chosen row keeps its selection, the widget's
    /// theme hover shown over it; disabled, it keeps its mark): the
    /// checked variant's, else none, so the widget's own selection fill
    /// shows.
    pub fn resolve(s: Style, st: State) Resolved {
        var out: Resolved = .{ .style = s, .opacity = s.opacity orelse 1 };
        out.style.states = .{};
        inline for (.{ "checked", "group_hover", "group_focus", "focused", "hover", "pressed", "disabled" }) |name| if (@field(st, name)) if (@field(s.states, name)) |v| {
            inline for (@typeInfo(ColorOverrides).@"struct".field_names) |c|
                if (@field(v.colors, c)) |col| {
                    @field(out.style.colors, c) = col;
                };
            if (v.background) |b| if (!st.checked or comptime std.mem.eql(u8, name, "checked")) {
                out.style.background = b;
                out.background_by_state = true;
                out.background_from = @field(std.meta.FieldEnum(States), name);
            };
            if (v.border) |b| out.style.border = b;
            if (v.shadows) |sh| out.style.shadows = sh;
            if (v.outline) |o| out.style.outline = o;
            if (v.transform) |t| out.style.transform = t;
            if (v.opacity) |o| out.opacity = o;
        };
        out.opacity = if (out.opacity >= 0) @min(out.opacity, 1) else if (std.math.isNan(out.opacity)) 1 else 0;
        if (st.focused) {
            out.opacity = 1;
            if (out.style.outline) |*o| if (!(o.width >= 1)) {
                o.width = 2;
            };
        }
        return out;
    }

    /// What eases between states and how (#955); each off as false.
    pub const Transition = struct {
        curve: animate.Curve = animate.transition,
        colors: bool = true,
        paints: bool = true,
        radius: bool = true,
        shadows: bool = true,
        transform: bool = true,
        opacity: bool = true,
    };

    /// What's behind the box (#956): blurred by `blur` logical px,
    /// saturated (0 gray, 1 as it is) and brightened (1 as it is).
    pub const Backdrop = struct { blur: f32 = 0, saturate: f32 = 1, brightness: f32 = 1 };

    /// `padding` (at least 0), else `fallback`.
    pub fn paddingOr(s: Style, fallback: f32) f32 {
        return if (s.padding) |p| (if (std.math.isFinite(p)) @max(0, p) else fallback) else fallback;
    }

    /// Whether `s` sets any of the theme's tokens (`Theme.styled`): what
    /// `Frame.pushStyle` lays over the theme.
    pub fn hasTokens(s: Style) bool {
        inline for (@typeInfo(ColorOverrides).@"struct".field_names) |name|
            if (@field(s.colors, name) != null) return true;
        return s.radius != null or s.text_size != null or s.control_height != null or s.line_height != null;
    }

    /// Whether `s` overrides nothing: no token and no look. By hand, as
    /// `std.meta.eql` compares slices by their address.
    pub fn isEmpty(s: Style) bool {
        if (s.hasTokens() or s.shadows.len > 0) return false;
        if (s.layers.len > 0 or s.padding != null) return false;
        if (s.background != null or s.border != null or s.outline != null or s.transform != null or s.transition != null or s.backdrop != null or s.opacity != null) return false;
        inline for (@typeInfo(States).@"struct".field_names) |name|
            if (@field(s.states, name) != null) return false;
        return true;
    }
};

/// Contrast findings already warned of, so each is warned of once and
/// not every frame: a pair and its two colors. `Ui` keeps one for the
/// themes and styles frames push (`Frame.pushTheme`, `pushStyle`).
pub const Warned = struct {
    seen: [max]u64 = undefined,
    len: usize = 0,

    /// Findings remembered at most; past it, no more are warned of.
    // ponytail: 64 findings, then silence. A hash set if apps with many
    // failing styles need every one named.
    pub const max = 64;

    /// Audits `t` (`Theme.audit`) and warns (`std.log`, scope `core`) of
    /// each finding whose two colors `enclosing` doesn't draw that pair
    /// with (the enclosing theme's own were warned of with it) and that
    /// wasn't warned of before. Returns how many it warned of.
    pub fn check(w: *Warned, t: *const Theme, enclosing: *const Theme) usize {
        var buf: [Theme.max_findings]Theme.Finding = undefined;
        var n: usize = 0;
        for (t.audit(&buf)) |x| {
            const fg = t.inkColor(x.pair.fg);
            const bg = t.roleColor(x.pair.bg);
            if (std.meta.eql(fg, enclosing.inkColor(x.pair.fg)) and std.meta.eql(bg, enclosing.roleColor(x.pair.bg))) continue;
            var h = std.hash.Wyhash.init(0);
            h.update(x.pair.fg.name());
            h.update(@tagName(x.pair.bg));
            h.update(&.{ fg.r, fg.g, fg.b, fg.a, bg.r, bg.g, bg.b, bg.a });
            const key = h.final();
            if (std.mem.indexOfScalar(u64, w.seen[0..w.len], key) != null or w.len == max) continue;
            w.seen[w.len] = key;
            w.len += 1;
            n += 1;
            log.warn("style contrast: {f}", .{t.describe(x)});
        }
        return n;
    }

    /// Audits a widget's own look (`Theme.auditStyle`, #952) and warns
    /// of each finding not warned of before, by its state and colors.
    /// Returns how many it warned of.
    pub fn checkStyle(w: *Warned, t: *const Theme, s: Style, use: Theme.StyleUse) usize {
        var buf: [64]Theme.StyleFinding = undefined;
        var n: usize = 0;
        for (t.auditStyle(s, use, &buf)) |x| {
            var h = std.hash.Wyhash.init(1);
            h.update(if (x.state) |st| @tagName(st) else "own");
            h.update(@tagName(x.what));
            h.update(&.{ x.fg.r, x.fg.g, x.fg.b, x.fg.a, x.bg.r, x.bg.g, x.bg.b, x.bg.a });
            const key = h.final();
            if (std.mem.indexOfScalar(u64, w.seen[0..w.len], key) != null or w.len == max) continue;
            w.seen[w.len] = key;
            w.len += 1;
            n += 1;
            log.warn("style contrast: {f}", .{x});
        }
        return n;
    }
};

/// `Theme.Colors` with every role optional: a `Style`'s colors.
fn overlayOf(comptime T: type, base: T, top: T) T {
    var out = base;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const F = @FieldType(T, name);
        const a = @field(base, name);
        const b = @field(top, name);
        @field(out, name) = switch (@typeInfo(F)) {
            .optional => |o| blk: {
                const bv = b orelse break :blk a;
                const av = a orelse break :blk bv;
                // Nested records merged (a state's variant); values whole.
                break :blk if (comptime mergeable(o.child)) overlayOf(o.child, av, bv) else bv;
            },
            .pointer => if (b.len > 0) b else a,
            .@"struct" => if (comptime mergeable(F)) overlayOf(F, a, b) else b,
            else => b,
        };
    }
    return out;
}

/// Records whose fields are all optionals, lists or such records:
/// merged field by field; anything else (a color, a paint) replaced whole.
fn mergeable(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const F = @FieldType(T, name);
        switch (@typeInfo(F)) {
            .optional, .pointer => {},
            .@"struct" => if (!mergeable(F)) return false,
            else => return false,
        }
    }
    return true;
}

test "#1154: a group's hover and focus-within variants; a base opacity" {
    const tile: Style = .{ .opacity = 0, .states = .{ .group_hover = .{ .opacity = 1 }, .group_focus = .{ .opacity = 1 } } };
    try std.testing.expectEqual(@as(f32, 0), tile.resolve(.{}).opacity);
    try std.testing.expectEqual(@as(f32, 1), tile.resolve(.{ .group_hover = true }).opacity);
    try std.testing.expectEqual(@as(f32, 1), tile.resolve(.{ .group_focus = true }).opacity);
    // A state of its own over the group's.
    const own: Style = .{ .states = .{ .group_hover = .{ .opacity = 0.5 }, .hover = .{ .opacity = 0.8 } } };
    try std.testing.expectEqual(@as(f32, 0.8), own.resolve(.{ .group_hover = true, .hover = true }).opacity);
}

test "#1152: a style laid over another: what the top sets wins, variants merged" {
    const red = Color.hex(0xff0000);
    const blue = Color.hex(0x0000ff);
    const card: Style = .{ .radius = 12, .colors = .{ .surface = red }, .states = .{ .hover = .{ .opacity = 0.5 } } };
    const act: Style = .{ .colors = .{ .text = blue }, .states = .{ .hover = .{ .colors = .{ .surface = blue } } } };
    const both = card.over(act);
    try std.testing.expectEqual(@as(?f32, 12), both.radius);
    try std.testing.expectEqual(red, both.colors.surface.?);
    try std.testing.expectEqual(blue, both.colors.text.?);
    try std.testing.expectEqual(@as(?f32, 0.5), both.states.hover.?.opacity);
    try std.testing.expectEqual(blue, both.states.hover.?.colors.surface.?);
}

pub const ColorOverrides = struct {
    background: ?Color = null,
    surface: ?Color = null,
    text: ?Color = null,
    text_muted: ?Color = null,
    accent: ?Color = null,
    caret: ?Color = null,
    selection: ?Color = null,
    selection_unfocused: ?Color = null,
    border: ?Color = null,
    control: ?Color = null,
    control_hover: ?Color = null,
    on_accent: ?Color = null,
    scrollbar: ?Color = null,
    scrollbar_hot: ?Color = null,
    invalid: ?Color = null,
    warning: ?Color = null,
    divider: ?Color = null,
};

fn textPair(fg: Theme.Role, bg: Theme.Role) Theme.Pair {
    return .{ .fg = .{ .color = fg }, .bg = bg, .min = 4.5, .criterion = .text };
}

fn markPair(fg: Theme.Role, bg: Theme.Role) Theme.Pair {
    return .{ .fg = .{ .color = fg }, .bg = bg, .min = 3, .criterion = .non_text };
}

/// `Theme.pairs`: what each widget draws on what. One row per pair; a
/// pair drawn both as text and as a mark is held to the text minimum.
const pair_table = blk: {
    const base = [_]Theme.Pair{
        // Body text: labels, fields, list and table rows (on a hovered
        // row: control; a chosen one: a selection), buttons, menu bars,
        // window controls. The tooltip draws background on text: the
        // same ratio.
        textPair(.text, .background),
        textPair(.text, .surface),
        textPair(.text, .selection),
        textPair(.text, .selection_unfocused),
        textPair(.text, .control),
        textPair(.text, .control_hover),
        // Muted text: hints, placeholders, title and status bars, table
        // headers, menu shortcuts; a hovered tab's title and a palette
        // row's detail (on control or the list's unfocused selection).
        textPair(.text_muted, .background),
        textPair(.text_muted, .surface),
        textPair(.text_muted, .control),
        textPair(.text_muted, .selection_unfocused),
        // A tree row's chevron on a chosen row in a focused list.
        markPair(.text_muted, .selection),
        // The accent as text: links, a palette's matched letters (also
        // on hovered and chosen rows), focus rings, tab underlines; on
        // control it is also a slider's fill on its track and a chosen
        // segment's or pressed toggle's fill on its group's track. A dot
        // badge is the accent on whatever it sits on.
        textPair(.accent, .background),
        textPair(.accent, .surface),
        textPair(.accent, .control),
        textPair(.accent, .selection_unfocused),
        // A primary button's label, a lit menu row, a checked box's tick,
        // a chosen segment's and a pressed toggle's label, a badge's
        // count (a dot badge on the accent too). The chosen segment's fill
        // on its track is accent on control, above.
        textPair(.on_accent, .accent),
        // A badge over the accent (on a chosen segment, a primary
        // button): drawn the other way round, its count in the accent.
        textPair(.accent, .on_accent),
        // What's wrong: an error's message, an invalid field's outline.
        textPair(.invalid, .background),
        textPair(.invalid, .surface),
        // What needs care: a warning's icon and edge (an info bar), on
        // the bar and on what's around it.
        markPair(.warning, .background),
        markPair(.warning, .surface),
        // The caret at the end of text on any background.
        markPair(.caret, .background),
        markPair(.caret, .surface),
        markPair(.caret, .selection),
        markPair(.caret, .selection_unfocused),
        // Control edges: fields, unchecked boxes, panels, separators.
        markPair(.border, .background),
        markPair(.border, .surface),
        // Scrollbar thumbs, translucent: seen over what they scroll.
        markPair(.scrollbar, .background),
        markPair(.scrollbar, .surface),
        markPair(.scrollbar_hot, .background),
        markPair(.scrollbar_hot, .surface),
    };
    const kinds = std.enums.values(Theme.Syntax);
    var all: [base.len + kinds.len]Theme.Pair = undefined;
    @memcpy(all[0..base.len], &base);
    for (kinds, all[base.len..]) |k, *p| p.* = .{ .fg = .{ .syntax = k }, .bg = .background, .min = 4.5, .criterion = .text };
    const final = all;
    break :blk final;
};

/// `Theme.contrast` of `fg` as it shows over an opaque `bg`: mixed by
/// its alpha in linear light, as the renderer blends, so the mix's
/// luminance is the luminances mixed.
fn mixedContrast(fg: Color, bg: Color) f32 {
    const a = @as(f32, @floatFromInt(fg.a)) / 255;
    const lb = luminance(bg);
    const lf = a * luminance(fg) + (1 - a) * lb;
    return (@max(lf, lb) + 0.05) / (@min(lf, lb) + 0.05);
}

/// Relative luminance: linear-light channels weighted by how bright the
/// eye sees each.
fn luminance(c: Color) f32 {
    const max: f32 = @floatFromInt(color.linear_max);
    const r: f32 = @floatFromInt(color.decode(c.r));
    const g: f32 = @floatFromInt(color.decode(c.g));
    const b: f32 = @floatFromInt(color.decode(c.b));
    return (0.2126 * r + 0.7152 * g + 0.0722 * b) / max;
}

const testing = std.testing;

test "#697: a selected row is tinted toward the accent, still readable" {
    for ([_]Theme{ .dark, .light }) |t| {
        const sel = t.colors.selection;
        const off = t.colors.selection_unfocused;
        // Nearer the accent's blue than the unfocused selection is.
        try testing.expect(@as(i32, sel.b) - sel.r > @as(i32, off.b) - off.r + 8);
        try testing.expect(Theme.contrast(t.colors.text, sel) >= 4.5);
    }
}

test "#697: the type scale: titles bold, headings semibold, captions small and muted, scaled with the text size" {
    const t = Theme.dark;
    try testing.expectEqual(Theme.TextStyle{ .size = 20, .weight = .bold, .color = t.colors.text }, t.textStyle(.title));
    try testing.expectEqual(Theme.TextStyle{ .size = 15, .weight = .semibold, .color = t.colors.text }, t.textStyle(.heading));
    try testing.expectEqual(Theme.TextStyle{ .size = 14, .weight = .regular, .color = t.colors.text }, t.textStyle(.body));
    try testing.expectEqual(Theme.TextStyle{ .size = 12, .weight = .regular, .color = t.colors.text_muted }, t.textStyle(.caption));
    try testing.expectEqual(30, t.styled(.{ .text_size = 21 }).textStyle(.title).size);
}

test "contrast: black on white is 21, a color on itself 1" {
    try testing.expectApproxEqAbs(21, Theme.contrast(.hex(0x000000), .hex(0xffffff)), 0.05);
    try testing.expectApproxEqAbs(1, Theme.contrast(.hex(0x336699), .hex(0x336699)), 0.001);
    // A known pair: #767676 on white is just over 4.5.
    try testing.expectApproxEqAbs(4.54, Theme.contrast(.hex(0x767676), .hex(0xffffff)), 0.03);
}

/// A light theme on plain white, where grays have known ratios:
/// #777777 is 4.48:1, #8a8a8a 3.45:1, #a0a0a0 2.63:1.
fn onWhite() Theme {
    var t = Theme.light;
    t.colors.background = .hex(0xffffff);
    t.colors.surface = .hex(0xffffff);
    return t;
}

fn findingFor(found: []const Theme.Finding, fg: Theme.Ink, bg: Theme.Role) ?Theme.Finding {
    for (found) |x| if (std.meta.eql(x.pair.fg, fg) and x.pair.bg == bg) return x;
    return null;
}

test "audit catches text just under 4.5:1, naming its roles, ratio and criterion" {
    testing.log_level = .err; // its warnings are expected (#606)
    var t = onWhite();
    t.colors.text_muted = .hex(0x777777);
    var buf: [Theme.max_findings]Theme.Finding = undefined;
    const found = Theme.audit(&t, &buf);
    const x = findingFor(found, .{ .color = .text_muted }, .background) orelse return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(4.48, x.ratio, 0.03);
    try testing.expectEqual(4.5, x.pair.min);
    try testing.expectEqual(.text, x.pair.criterion);
    try testing.expectEqualStrings("1.4.3", x.pair.criterion.number());
    try testing.expectError(error.TestUnexpectedResult, Theme.expectReadable(&t));
}

test "audit holds borders and the caret to 3:1, not 4.5:1" {
    var t = onWhite();
    t.colors.border = .hex(0x8a8a8a); // 3.45: fine for an edge
    var buf: [Theme.max_findings]Theme.Finding = undefined;
    try testing.expect(findingFor(Theme.audit(&t, &buf), .{ .color = .border }, .background) == null);
    t.colors.border = .hex(0xa0a0a0); // 2.63: too faint
    const x = findingFor(Theme.audit(&t, &buf), .{ .color = .border }, .background) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(3, x.pair.min);
    try testing.expectEqual(.non_text, x.pair.criterion);
    try testing.expectEqualStrings("1.4.11", x.pair.criterion.number());
}

test "audit leaves out a pair the theme exempts, and only that pair" {
    var t = onWhite();
    t.colors.text_muted = .hex(0x777777);
    t.exempt = &.{.{ .fg = .{ .color = .text_muted }, .bg = .background }};
    var buf: [Theme.max_findings]Theme.Finding = undefined;
    const found = Theme.audit(&t, &buf);
    try testing.expect(findingFor(found, .{ .color = .text_muted }, .background) == null);
    try testing.expect(findingFor(found, .{ .color = .text_muted }, .surface) != null);
}

test "audit checks every syntax color on the background" {
    var t = onWhite();
    t.syntax.set(.comment, .{ .color = .hex(0xa0a0a0) });
    var buf: [Theme.max_findings]Theme.Finding = undefined;
    try testing.expect(findingFor(Theme.audit(&t, &buf), .{ .syntax = .comment }, .background) != null);
}

test "audit sees a translucent scrollbar thumb as it shows over the background" {
    var t = onWhite();
    var buf: [Theme.max_findings]Theme.Finding = undefined;
    t.colors.scrollbar = .hexa(0x00000020); // black, but faint: 1.4:1
    const x = findingFor(Theme.audit(&t, &buf), .{ .color = .scrollbar }, .background) orelse return error.TestUnexpectedResult;
    try testing.expect(x.ratio < 1.5);
    t.colors.scrollbar = .hexa(0x000000c0); // 3/4 black in linear light: 3.5:1
    try testing.expect(findingFor(Theme.audit(&t, &buf), .{ .color = .scrollbar }, .background) == null);
}

test "both presets pass the audit" {
    var buf: [Theme.max_findings]Theme.Finding = undefined;
    for ([_]Theme{ .dark, .light }) |t| {
        try Theme.expectReadable(&t);
        try testing.expectEqual(0, Theme.audit(&t, &buf).len);
    }
    try testing.expect(Theme.dark.scheme == .dark and Theme.light.scheme == .light);
}

test "assertReadable passes a readable theme at compile time" {
    comptime Theme.assertReadable(Theme.dark);
    comptime Theme.assertReadable(Theme.light);
    // An unreadable one is a compile error naming the pair, for example
    // (onWhite with text_muted #777777):
    //   theme: text_muted on background is 4.48:1, under 4.5:1 (WCAG 1.4.3; 1 pairs fail)
    // A test can't expect a compile error, so that case is checked by hand.
}

test "syntax styles: variables are plain text; comments and emphasis italic, headings and strong bold" {
    for ([_]Theme{ .dark, .light }) |t| {
        try testing.expectEqual(t.colors.text, t.syntax.get(.variable).color);
        try testing.expect(t.syntax.get(.comment).italic and t.syntax.get(.emphasis).italic);
        try testing.expect(t.syntax.get(.heading).bold and t.syntax.get(.strong).bold);
        try testing.expect(!t.syntax.get(.keyword).bold and !t.syntax.get(.keyword).italic);
    }
}

test "a desktop accent that reads well is kept as it is" {
    const t = Theme.light.withAccent(.hex(0x1a4fa0));
    try testing.expectEqual(Color.hex(0x1a4fa0), t.colors.accent);
}

test "a desktop accent under its minimum is lightened (dark) or darkened (light), hue kept, until the audit passes" {
    const orange: Color = .hex(0xed5b00); // GNOME's orange: 3.6:1 on Mocha's control
    var buf: [Theme.max_findings]Theme.Finding = undefined;
    for ([_]Theme{ .dark, .light }) |base| {
        const t = base.withAccent(orange);
        try testing.expect(!std.meta.eql(orange, t.colors.accent));
        try testing.expectEqual(0, Theme.audit(&t, &buf).len);
        const a = t.colors.accent;
        // Lighter on dark, darker on light; still orange (red > green > blue).
        if (base.scheme == .dark) try testing.expect(a.g > orange.g) else try testing.expect(a.r < orange.r);
        try testing.expect(a.r > a.g and a.g > a.b);
    }
}

test "an accent that reads neither way mixed keeps a readable one, never one that fails" {
    // Black behind everything, a mid gray accent with white on it: both
    // directions just over 4.5:1. White as the desktop's accent can't be
    // lightened into reading on black.
    var base: Theme = .dark;
    inline for (.{ "background", "surface", "control", "control_hover", "selection", "selection_unfocused" }) |r|
        @field(base.colors, r) = .hex(0x000000);
    base.colors.accent = .hex(0x757575);
    base.colors.on_accent = .hex(0xffffff);
    try testing.expect(base.accentReads());
    const t = base.withAccent(.hex(0xffffff));
    try testing.expect(t.accentReads());
}

test "audit at aaa holds text to 7:1 (WCAG 1.4.6) and edges to 4.5:1" {
    var t = onWhite();
    t.level = .aaa;
    t.colors.text = .hex(0x000000);
    t.colors.text_muted = .hex(0x767676); // 4.54: AA, not AAA
    t.colors.border = .hex(0x8a8a8a); // 3.45: AA, not 4.5
    var buf: [Theme.max_findings]Theme.Finding = undefined;
    const found = Theme.audit(&t, &buf);
    const m = findingFor(found, .{ .color = .text_muted }, .background) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(7, m.pair.min);
    try testing.expectEqual(.text_enhanced, m.pair.criterion);
    try testing.expectEqualStrings("1.4.6", m.pair.criterion.number());
    const b = findingFor(found, .{ .color = .border }, .background) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(4.5, b.pair.min);
    try testing.expectEqual(.non_text, b.pair.criterion);
    try testing.expect(findingFor(found, .{ .color = .text }, .background) == null);
    t.colors.text_muted = .hex(0x595959); // 7.0
    t.colors.border = .hex(0x767676);
    const again = Theme.audit(&t, &buf);
    try testing.expect(findingFor(again, .{ .color = .text_muted }, .background) == null);
    try testing.expect(findingFor(again, .{ .color = .border }, .background) == null);
}

/// Every pair of `t`, measured here rather than by `audit`, at least 7:1
/// for text and 4.5:1 for the rest.
fn expectAaa(t: *const Theme) !void {
    for (Theme.pairs) |p| {
        const ratio = mixedContrast(t.inkColor(p.fg), t.roleColor(p.bg));
        const min: f32 = if (p.criterion == .text) 7 else 4.5;
        if (ratio < min) {
            std.debug.print("{s} on {t}: {d:.2}\n", .{ p.fg.name(), p.bg, ratio });
            return error.TestUnexpectedResult;
        }
    }
}

test "high contrast of both presets: every pair at 7:1 for text, 4.5:1 for edges; the audit agrees" {
    var buf: [Theme.max_findings]Theme.Finding = undefined;
    for ([_]Theme{ .dark, .light }) |base| {
        const t = base.highContrast();
        try testing.expectEqual(.aaa, t.level);
        try testing.expectEqual(base.scheme, t.scheme);
        try expectAaa(&t);
        try testing.expectEqual(0, Theme.audit(&t, &buf).len);
        // Pure black or white behind, opaque scrollbar thumbs.
        const bg: u8 = if (base.scheme == .dark) 0 else 255;
        try testing.expectEqual(Color{ .r = bg, .g = bg, .b = bg, .a = 255 }, t.colors.background);
        try testing.expectEqual(255, t.colors.scrollbar.a);
    }
}

test "high contrast keeps a theme's accent and syntax hues, raised to 7:1, and its sizes" {
    const orange: Color = .hex(0xed5b00);
    for ([_]Theme{ .dark, .light }) |base| {
        var own = base.withAccent(orange);
        own.text_sizes.body = 16;
        own.exempt = &.{.{ .fg = .{ .color = .text_muted }, .bg = .background }};
        const t = own.highContrast();
        try expectAaa(&t);
        try testing.expectEqual(16, t.text_sizes.body);
        try testing.expectEqual(0, t.exempt.len); // nothing below the bar on purpose
        const a = t.colors.accent;
        try testing.expect(a.r > a.g and a.g > a.b); // still orange
        const s = t.syntax.get(.string).color; // green stays green
        try testing.expect(s.g > s.r and s.g > s.b);
    }
}

test "high contrast twice is high contrast once" {
    for ([_]Theme{ .dark, .light }) |base| {
        const once = base.highContrast();
        try testing.expectEqual(once, once.highContrast());
    }
}

test "withAccent on a high-contrast theme holds the accent to 7:1" {
    const t = Theme.dark.highContrast().withAccent(.hex(0x3584e4)); // GNOME's blue: 5.0:1 on black
    try expectAaa(&t);
    try testing.expect(t.colors.accent.b > t.colors.accent.r); // still blue
}

test "a finding's line names the bar it missed and the WCAG criterion behind it" {
    var t = onWhite();
    t.level = .aaa;
    t.colors.border = .hex(0x8a8a8a);
    var buf: [Theme.max_findings]Theme.Finding = undefined;
    const x = findingFor(Theme.audit(&t, &buf), .{ .color = .border }, .background) orelse return error.TestUnexpectedResult;
    var out: [160]u8 = undefined;
    const line = try std.fmt.bufPrint(&out, "{f}", .{t.describe(x)});
    try testing.expectEqualStrings("border on background is 3.45:1, under 4.5:1 (WCAG 1.4.11; #8a8a8a on #ffffff)", line);
}

test "#426: a badge over the accent (the accent on on_accent) is an audited text pair" {
    var found = false;
    for (Theme.pairs) |p| {
        if (std.meta.eql(p.fg, Theme.Ink{ .color = .accent }) and p.bg == .on_accent) found = p.criterion == .text and p.min == 4.5;
    }
    try testing.expect(found);
}

test "#425: the warning color is audited at 3:1 on background and surface, and the presets' is not the error color" {
    var seen: usize = 0;
    for (Theme.pairs) |p| if (std.meta.eql(p.fg, Theme.Ink{ .color = .warning })) {
        try testing.expect(p.bg == .background or p.bg == .surface);
        try testing.expectEqual(.non_text, p.criterion);
        try testing.expectEqual(3, p.min);
        seen += 1;
    };
    try testing.expectEqual(2, seen);
    for ([_]Theme{ .dark, .light }) |t| {
        try testing.expect(!std.meta.eql(t.colors.warningColor(), t.colors.invalid));
        try testing.expect(!std.meta.eql(t.colors.warningColor(), t.colors.accent));
    }
}

test "#425: a theme literal that names no warning color stays readable: its warnings take the accent" {
    const l = Theme.light.colors;
    var t = Theme.light;
    t.colors = .{
        .background = l.background,
        .surface = l.surface,
        .text = l.text,
        .text_muted = l.text_muted,
        .accent = l.accent,
        .caret = l.caret,
        .selection = l.selection,
        .selection_unfocused = l.selection_unfocused,
        .border = l.border,
        .control = l.control,
        .control_hover = l.control_hover,
        .on_accent = l.on_accent,
        .scrollbar = l.scrollbar,
        .scrollbar_hot = l.scrollbar_hot,
        .invalid = l.invalid,
    };
    try t.expectReadable();
    try testing.expectEqual(l.accent, t.colors.warningColor());
    // High contrast: still the accent, as raised.
    const hc = t.highContrast();
    try testing.expectEqual(hc.colors.accent, hc.colors.warningColor());
    try hc.expectReadable();
}

test "#546: a light theme literal that names no invalid color stays readable: the default passes 4.5:1" {
    const l = Theme.light.colors;
    var t = Theme.light;
    t.colors = .{
        .background = l.background,
        .surface = l.surface,
        .text = l.text,
        .text_muted = l.text_muted,
        .accent = l.accent,
        .caret = l.caret,
        .selection = l.selection,
        .selection_unfocused = l.selection_unfocused,
        .border = l.border,
        .control = l.control,
        .control_hover = l.control_hover,
        .on_accent = l.on_accent,
        .scrollbar = l.scrollbar,
        .scrollbar_hot = l.scrollbar_hot,
    };
    try t.expectReadable();
    try testing.expect(Theme.contrast(t.colors.invalid, l.background) >= 4.5);
    try testing.expect(Theme.contrast(t.colors.invalid, l.surface) >= 4.5);
    // High contrast raises it to 7:1.
    const hc = t.highContrast();
    try testing.expect(Theme.contrast(hc.colors.invalid, hc.colors.background) >= 7);
    try testing.expect(Theme.contrast(hc.colors.invalid, hc.colors.surface) >= 7);
    try hc.expectReadable();
}

test "a style's tokens and its look: hasTokens and isEmpty, slices by their length" {
    try testing.expect(!(Style{}).hasTokens());
    try testing.expect((Style{ .line_height = 1.5 }).hasTokens());
    try testing.expect((Style{ .colors = .{ .scrollbar_hot = .hex(0) } }).hasTokens());
    const shadows = [_]Style.Shadow{.{ .y = 2, .blur = 4, .color = .hex(0) }};
    const stops = [_]path.Stop{ .{ .offset = 0, .color = .hex(0) }, .{ .offset = 1, .color = .hex(0xffffff) } };
    const looks = [_]Style{
        .{ .shadows = &shadows },
        .{ .background = .{ .linear = .{ .stops = &stops } } },
        .{ .border = .{ .paint = .{ .solid = .hex(0) } } },
        .{ .outline = .{} },
        .{ .states = .{ .disabled = .{ .opacity = 0.5 } } },
        .{ .transform = .{} },
        .{ .transition = .{} },
        .{ .backdrop = .{ .blur = 8 } },
    };
    for (looks) |l| {
        try testing.expect(!l.hasTokens());
        try testing.expect(!l.isEmpty());
    }
    // An empty slice anywhere is as empty as the default one.
    const none: []const Style.Shadow = shadows[0..0];
    try testing.expect((Style{ .shadows = none }).isEmpty());
    // A line height is a token styled into the theme and its text styles.
    try testing.expectEqual(null, Theme.dark.line_height);
    try testing.expectEqual(null, Theme.dark.textStyle(.body).line_height);
    try testing.expectEqual(1.5, Theme.dark.styled(.{ .line_height = 1.5 }).textStyle(.caption).line_height);
    try testing.expectEqual(Theme.dark, Theme.dark.styled(.{ .shadows = &shadows, .transform = .{ .rotate = 3 } }));
}

test "#952: auditStyle reads a gradient by its least contrasting stop, each state's background too, and warns of each once" {
    testing.log_level = .err; // its warnings are expected
    // Dark text (light theme's) on a stop of #767676 is about 4.5:1 to
    // white, far less to near-black: #303030 under #1e1e1e text is ~1.4.
    const t = Theme.light;
    const stops = [_]path.Stop{ .{ .offset = 0, .color = .hex(0xffffff) }, .{ .offset = 1, .color = .hex(0x303030) }, .{ .offset = 0.5, .color = .hex(0xeeeeee) } };
    var buf: [8]Theme.StyleFinding = undefined;
    const found = t.auditStyle(.{ .background = .{ .linear = .{ .stops = &stops } } }, .{}, &buf);
    try testing.expectEqual(1, found.len);
    try testing.expectEqual(null, found[0].state);
    try testing.expectEqual(Color.hex(0x303030), found[0].bg);
    try testing.expect(found[0].ratio < 2 and found[0].min == 4.5);
    // A readable paint: nothing; at .aaa, 7:1 asked.
    try testing.expectEqual(0, t.auditStyle(.{ .background = .{ .solid = .hex(0xffffff) } }, .{}, &buf).len);
    const mid: Style = .{ .background = .{ .solid = .hex(0x8a8a8a) } };
    // #8a8a8a under high contrast's black text is about 6:1: past 4.5,
    // short of the 7 asked there.
    try testing.expectEqual(0x00, t.highContrast().colors.text.r);
    const hc = t.highContrast().auditStyle(mid, .{}, &buf);
    try testing.expectEqual(1, hc.len);
    try testing.expectEqual(7, hc[0].min);
    try testing.expect(hc[0].ratio > 4.5);
    // A state's background, or a state's colors over the style's.
    const st: Style = .{ .background = .{ .solid = .hex(0xffffff) }, .states = .{ .hover = .{ .background = .{ .solid = .hex(0x202020) } }, .pressed = .{ .colors = .{ .text = .hex(0xf0f0f0) } } } };
    const sf = t.auditStyle(st, .{}, &buf);
    try testing.expectEqual(2, sf.len);
    try testing.expectEqual(.hover, sf[0].state.?);
    try testing.expectEqual(.pressed, sf[1].state.?);
    // A translucent paint is read over the theme's background: half
    // black over white is mid gray.
    const half = t.auditStyle(.{ .background = .{ .solid = .hexa(0x00000080) } }, .{}, &buf);
    try testing.expectEqual(1, half.len);
    try testing.expect(half[0].bg.r > 0x60 and half[0].bg.r < 0xd0);
    // Stops past `max_stops` aren't drawn, so aren't read.
    var many: [Style.max_stops + 1]path.Stop = @splat(.{ .offset = 0, .color = .hex(0xffffff) });
    many[Style.max_stops].color = .hex(0x000000);
    try testing.expectEqual(0, t.auditStyle(.{ .background = .{ .radial = .{ .stops = &many } } }, .{}, &buf).len);
    // An outline's own color against the background, 3:1.
    const ring = t.auditStyle(.{ .outline = .{ .color = .hex(0xdddddd) } }, .{}, &buf);
    try testing.expectEqual(1, ring.len);
    try testing.expect(ring[0].what == .outline and ring[0].min == 3);
    try testing.expectEqual(0, t.auditStyle(.{ .outline = .{ .color = .hex(0x1e66f5) } }, .{}, &buf).len);
    // Warned once a finding, not every frame; a full buffer stops.
    var w: Warned = .{};
    try testing.expectEqual(2, w.checkStyle(&t, st, .{}));
    try testing.expectEqual(0, w.checkStyle(&t, st, .{}));
    try testing.expectEqual(1, t.auditStyle(st, .{}, buf[0..1]).len);
}

test "#952 review: auditStyle reads every text role, a border on what's beneath, a mark on the paint, over the color beneath, and skips the disabled state" {
    const t = Theme.light;
    var buf: [16]Theme.StyleFinding = undefined;
    // Text black, muted white, on black: the muted passes, the text
    // fails; both roles read, the text's found.
    const dark_bg: Style = .{ .background = .{ .solid = .hex(0x000000) }, .colors = .{ .text_muted = .hex(0xffffff) } };
    try testing.expectEqual(0, t.auditStyle(dark_bg, .{ .text = &.{.text_muted} }, &buf).len);
    const both = t.auditStyle(dark_bg, .{ .text = &.{ .text, .text_muted } }, &buf);
    try testing.expectEqual(1, both.len);
    try testing.expectEqual(t.colors.text, both[0].fg);
    // A border by its least contrasting stop on what's beneath, 3:1;
    // 4.5:1 at .aaa.
    const pale: Style = .{ .border = .{ .paint = .{ .linear = .{ .stops = &.{ .{ .offset = 0, .color = .hex(0x000000) }, .{ .offset = 1, .color = .hex(0xdddddd) } } } } } };
    const b = t.auditStyle(pale, .{}, &buf);
    try testing.expectEqual(1, b.len);
    try testing.expect(b[0].what == .border and b[0].min == 3);
    try testing.expectEqual(Color.hex(0xdddddd), b[0].fg);
    try testing.expectEqual(t.colors.background, b[0].bg);
    const mid: Style = .{ .border = .{ .paint = .{ .solid = .hex(0x8a8a8a) } } }; // ~3.5:1 on white
    try testing.expectEqual(0, t.auditStyle(mid, .{}, &buf).len);
    try testing.expectEqual(4.5, t.highContrast().auditStyle(mid, .{}, &buf)[0].min);
    // A mark (the accent) on a paint near it: found, 3:1.
    const blue: Style = .{ .background = .{ .solid = t.colors.accent.mix(.hex(0xffffff), 0.2) }, .colors = .{ .text = .hex(0x000000) } };
    try testing.expectEqual(0, t.auditStyle(blue, .{}, &buf).len);
    const m = t.auditStyle(blue, .{ .mark = .accent }, &buf);
    try testing.expectEqual(1, m.len);
    try testing.expect(m[0].what == .mark and m[0].min == 3);
    // A translucent paint over what's beneath: half black over a black
    // surface is black, under white text; over white it would be gray.
    const half: Style = .{ .background = .{ .solid = .hexa(0x00000080) }, .colors = .{ .text = .hex(0x000000) } };
    var dark_under = t;
    dark_under.colors.surface = .hex(0x000000);
    try testing.expectEqual(0, dark_under.auditStyle(half, .{}, &buf).len);
    const on_surface = dark_under.auditStyle(half, .{ .beneath = .surface }, &buf);
    try testing.expectEqual(1, on_surface.len);
    try testing.expectEqual(Color.hex(0x000000), on_surface[0].bg);
    // A border and a ring against the surface too.
    try testing.expectEqual(1, dark_under.auditStyle(.{ .border = .{ .paint = .{ .solid = .hex(0x202020) } } }, .{ .beneath = .surface }, &buf).len);
    // The disabled state's look isn't read (WCAG 1.4.3 exempts it).
    const off: Style = .{ .states = .{ .disabled = .{ .background = .{ .solid = .hex(0x000000) } } } };
    try testing.expectEqual(0, t.auditStyle(off, .{}, &buf).len);
    const hover: Style = .{ .states = .{ .hover = .{ .background = .{ .solid = .hex(0x000000) } } } };
    try testing.expectEqual(1, t.auditStyle(hover, .{}, &buf).len);
}

test "#952 review: a focus ring inside the box is read on the style's paint; outside it, on what's beneath" {
    const t = Theme.light;
    var buf: [8]Theme.StyleFinding = undefined;
    // A white ring: on the white beneath it fails; inside a black paint
    // it reads.
    const inside: Style = .{ .background = .{ .solid = .hex(0x000000) }, .colors = .{ .text = .hex(0xffffff) }, .outline = .{ .offset = -3, .color = .hex(0xffffff) } };
    try testing.expectEqual(0, t.auditStyle(inside, .{}, &buf).len);
    var out = inside;
    out.outline.?.offset = 2;
    const o = t.auditStyle(out, .{}, &buf);
    try testing.expectEqual(1, o.len);
    try testing.expect(o[0].what == .outline);
    // The accent's ring inside a paint near the accent: found.
    const near: Style = .{ .background = .{ .solid = t.colors.accent }, .colors = .{ .text = t.colors.on_accent }, .outline = .{ .offset = -2 } };
    const n = t.auditStyle(near, .{}, &buf);
    try testing.expectEqual(1, n.len);
    try testing.expect(n[0].what == .outline);
    try testing.expectEqual(t.colors.accent, n[0].fg);
}

test "a style overrides only the colors it names" {
    const red: Color = .hex(0xc01c28);
    const t = Theme.dark.styled(.{ .colors = .{ .control = red, .on_accent = .hex(0xffffff) } });
    try testing.expectEqual(red, t.colors.control);
    try testing.expectEqual(Color.hex(0xffffff), t.colors.on_accent);
    var rest = t;
    rest.colors.control = Theme.dark.colors.control;
    rest.colors.on_accent = Theme.dark.colors.on_accent;
    try testing.expectEqual(Theme.dark, rest);
    // An empty style is the theme itself.
    try testing.expect((Style{}).isEmpty());
    try testing.expectEqual(Theme.light, Theme.light.styled(.{}));
}

test "a style's radius and text size set the medium token and scale the rest with it" {
    const t = Theme.dark.styled(.{ .radius = 8, .padding = 4, .text_size = 21 });
    try testing.expectEqual(Theme.Radii{ .sm = 4, .md = 8, .lg = 16, .full = 9999 }, t.radii);
    // #1158: padding is the widget's own, not a token: spacing stays.
    try testing.expectEqual(Theme.dark.spacing, t.spacing);
    try testing.expectEqual(4, (Style{ .padding = 4 }).paddingOr(8));
    try testing.expectEqual(0, (Style{ .padding = -5 }).paddingOr(8));
    try testing.expectEqual(8, (Style{ .padding = std.math.nan(f32) }).paddingOr(8));
    try testing.expectEqual(8, (Style{}).paddingOr(8));
    try testing.expectEqual(Theme.TextSizes{ .overline = 16.5, .caption = 18, .body = 21, .code = 21, .subtitle = 25.5, .heading = 22.5, .title = 30, .headline = 42, .display = 54 }, t.text_sizes);
    // A theme whose medium token is 0 takes the value for every step;
    // a negative one is 0.
    var flat = Theme.dark;
    flat.radii = .{ .sm = 0, .md = 0, .lg = 0 };
    try testing.expectEqual(Theme.Radii{ .sm = 3, .md = 3, .lg = 3, .full = 9999 }, flat.styled(.{ .radius = 3 }).radii);
}

test "ColorOverrides names every color role, in Colors' order" {
    const a = std.meta.fieldNames(Theme.Colors);
    const b = std.meta.fieldNames(ColorOverrides);
    try testing.expectEqual(a.len, b.len);
    for (a, b) |x, y| try testing.expectEqualStrings(x, y);
}

test "Warned: a finding is warned of once; one the enclosing theme draws the same isn't; full, it goes quiet" {
    testing.log_level = .err; // its warnings are expected (#606)
    var w: Warned = .{};
    var t = onWhite();
    t.colors.border = .hex(0xa0a0a0); // 2.63:1 on background and surface
    const base = onWhite();
    try testing.expectEqual(2, w.check(&t, &base));
    try testing.expectEqual(0, w.check(&t, &base)); // again: quiet
    try testing.expectEqual(0, w.check(&t, &t)); // the enclosing theme's own
    t.colors.border = .hex(0xa8a8a8); // other colors: other findings
    w.len = Warned.max - 1;
    try testing.expectEqual(1, w.check(&t, &base));
    try testing.expectEqual(Warned.max, w.len);
}

test "#953: resolve lays a state's variants checked, focused, hover, pressed, disabled: every one of the 32 states" {
    const order = [_][]const u8{ "checked", "focused", "hover", "pressed", "disabled" };
    var s: Style = .{ .background = .{ .solid = .hex(0x000000) }, .colors = .{ .text = .hex(0x101010) } };
    inline for (order, 0..) |name, k| @field(s.states, name) = .{ .background = .{ .solid = .hex(@intCast(k + 1)) } };
    // Hover also changes the text, which a later state's background
    // leaves.
    s.states.hover.?.colors.text = .hex(0xababab);
    for (0..32) |bits| {
        var st: Style.State = .{};
        inline for (order, 0..) |name, k| @field(st, name) = bits & (1 << k) != 0;
        const r = s.resolve(st);
        // The last of the order set wins; checked, its background stays
        // (review of #953: a chosen row hovered keeps its selection).
        var want: u24 = 0;
        for (0..5) |k| if (bits & (@as(usize, 1) << @intCast(k)) != 0) {
            want = @intCast(k + 1);
        };
        if (st.checked) want = 1;
        try testing.expectEqual(Color.hex(want), r.style.background.?.solid);
        try testing.expectEqual(want != 0, r.background_by_state);
        try testing.expectEqual(want != 0, r.background_from != null);
        if (want != 0) try testing.expectEqualStrings(order[want - 1], @tagName(r.background_from.?));
        try testing.expectEqual(Color.hex(if (st.hover) 0xababab else 0x101010), r.style.colors.text.?);
        try testing.expectEqual(Style.States{}, r.style.states);
    }
    // Pressed beats hover, disabled beats all but checked's background.
    try testing.expectEqual(Color.hex(4), s.resolve(.{ .hover = true, .pressed = true }).style.background.?.solid);
    try testing.expectEqual(Color.hex(5), s.resolve(.{ .hover = true, .pressed = true, .focused = true, .disabled = true }).style.background.?.solid);
    try testing.expectEqual(Color.hex(1), s.resolve(.{ .hover = true, .pressed = true, .focused = true, .checked = true, .disabled = true }).style.background.?.solid);
    // Checked with no checked variant: a hover's background gives way
    // too, so the widget's own selection shows.
    var no_checked = s;
    no_checked.states.checked = null;
    const sel = no_checked.resolve(.{ .checked = true, .hover = true });
    try testing.expectEqual(Color.hex(0x000000), sel.style.background.?.solid);
    try testing.expect(!sel.background_by_state);
    try testing.expectEqual(Color.hex(0xababab), sel.style.colors.text.?);
    // A state without a variant changes nothing.
    const plain: Style = .{ .background = .{ .solid = .hex(0x222222) } };
    const r = plain.resolve(.{ .hover = true, .pressed = true });
    try testing.expectEqual(Color.hex(0x222222), r.style.background.?.solid);
    try testing.expect(!r.background_by_state);
}

test "#953: resolve: a focused outline under 1 px is 2, a keyboard focus is opaque; opacity held to 0..1" {
    const s: Style = .{ .states = .{
        .focused = .{ .outline = .{ .width = 0, .offset = 1 } },
        .hover = .{ .opacity = 0.25, .transform = .{ .scale = .{ 1.04, 1.04 } }, .shadows = &.{} },
        .disabled = .{ .opacity = std.math.nan(f32) },
    } };
    const f = s.resolve(.{ .focused = true, .hover = true });
    try testing.expectEqual(2, f.style.outline.?.width);
    try testing.expectEqual(1, f.style.outline.?.offset);
    try testing.expectEqual(1, f.opacity);
    const h = s.resolve(.{ .hover = true });
    try testing.expectEqual(0.25, h.opacity);
    try testing.expectEqual(1.04, h.style.transform.?.scale[0]);
    try testing.expectEqual(1, s.resolve(.{ .disabled = true }).opacity);
    const big: Style = .{ .states = .{ .hover = .{ .opacity = 7 } } };
    try testing.expectEqual(1, big.resolve(.{ .hover = true }).opacity);
    const neg: Style = .{ .states = .{ .hover = .{ .opacity = -1 } } };
    try testing.expectEqual(0, neg.resolve(.{ .hover = true }).opacity);
    // Not focused, an outline of 0 stays: it's only drawn focused.
    const base: Style = .{ .outline = .{ .width = 0 } };
    try testing.expectEqual(0, base.resolve(.{}).style.outline.?.width);
}

test "review of #953: auditStyle reads looks states make together: checked and hovered, hovered and focused" {
    const t = Theme.light;
    var buf: [16]Theme.StyleFinding = undefined;
    // Each alone reads; checked and hovered at once, the hover's black
    // text on the checked black paint doesn't.
    const s: Style = .{ .background = .{ .solid = .hex(0xffffff) }, .states = .{
        .checked = .{ .background = .{ .solid = .hex(0x000000) }, .colors = .{ .text = .hex(0xffffff) } },
        .hover = .{ .colors = .{ .text = .hex(0x000000) } },
    } };
    const found = t.auditStyle(s, .{}, &buf);
    try testing.expectEqual(1, found.len);
    try testing.expect(found[0].with.checked and found[0].with.hover);
    try testing.expectEqual(.hover, found[0].state.?);
    var line: [160]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    try found[0].format(&w);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "checked+hover") != null);
    // Hovered and focused: the focus's paint under the hover's text.
    const hf: Style = .{ .background = .{ .solid = .hex(0xffffff) }, .states = .{
        .focused = .{ .background = .{ .solid = .hex(0x101010) }, .colors = .{ .text = .hex(0xffffff) } },
        .hover = .{ .colors = .{ .text = .hex(0x202020) } },
    } };
    const both = t.auditStyle(hf, .{}, &buf);
    try testing.expectEqual(1, both.len);
    try testing.expect(both[0].with.focused and both[0].with.hover);
}

test "review of #953: auditStyle reads a state's opacity, and a backdrop's translucent paint over black and over white" {
    const t = Theme.light;
    var buf: [16]Theme.StyleFinding = undefined;
    // Readable at rest; hovered at a fifth opacity, the box is near the
    // white beneath and its text washes out.
    const s: Style = .{ .background = .{ .solid = .hex(0x000000) }, .colors = .{ .text = .hex(0xffffff) }, .states = .{ .hover = .{ .opacity = 0.2 } } };
    const faded = t.auditStyle(s, .{}, &buf);
    try testing.expectEqual(1, faded.len);
    try testing.expectEqual(.hover, faded[0].state.?);
    // Half white with the light theme's dark text: over the white
    // background it reads; a backdrop may put black beneath.
    const glass: Style = .{ .background = .{ .solid = .hexa(0xffffff20) } };
    try testing.expectEqual(0, t.auditStyle(glass, .{}, &buf).len);
    var frosted = glass;
    frosted.backdrop = .{ .blur = 8 };
    const dark = t.auditStyle(frosted, .{}, &buf);
    try testing.expect(dark.len >= 1);
    try testing.expect(dark[0].bg.r < 0x80);
}

test "review of #997: a state's opacity reads the widget's own fill when the style paints none" {
    const t = Theme.light;
    var buf: [16]Theme.StyleFinding = undefined;
    const s: Style = .{ .states = .{ .hover = .{ .opacity = 0 } } };
    // Without a fill said, nothing to read text on.
    try testing.expectEqual(0, t.auditStyle(s, .{}, &buf).len);
    // On the button's control fill, hovered it's gone.
    const gone = t.auditStyle(s, .{ .paint = .control }, &buf);
    try testing.expectEqual(1, gone.len);
    try testing.expectEqual(.hover, gone[0].state.?);
    // At rest it reads.
    try testing.expectEqual(0, t.auditStyle(.{}, .{ .paint = .control }, &buf).len);
}

test "review of #997: translucent ink is laid over its paint before the state's opacity fades both" {
    var a: Theme.StyleAudit = .{ .out = &.{}, .beneath = .hex(0x000000), .text_min = 4.5, .edge_min = 3, .opacity = 0.2 };
    // Black at 90% on white, faded to a fifth over black: under 4.5:1.
    try testing.expect(a.finding(.text, .hexa(0x000000e6), .hex(0xffffff), 4.5).ratio < 4.5);
    a.opacity = 1;
    try testing.expect(a.finding(.text, .hexa(0x000000e6), .hex(0xffffff), 4.5).ratio >= 4.5);
}

test "review of #953: a checked paint that's the mark is read against the paint it replaces, not under the accent" {
    const t = Theme.light;
    var buf: [16]Theme.StyleFinding = undefined;
    const near: Style = .{ .background = .{ .solid = .hex(0xf0f0f0) }, .states = .{ .checked = .{ .background = .{ .solid = .hex(0xe8e8e8) } } } };
    // As a mark: hardly told apart from the rest.
    const m = t.auditStyle(near, .{ .checked_mark = true }, &buf);
    try testing.expectEqual(1, m.len);
    try testing.expect(m[0].what == .mark and m[0].state.? == .checked);
    try testing.expectEqual(Color.hex(0xe8e8e8), m[0].fg);
    // A distinct chosen paint: nothing; the accent isn't read on it.
    const far: Style = .{ .background = .{ .solid = .hex(0xffffff) }, .colors = .{ .text = .hex(0x000000) }, .states = .{ .checked = .{ .background = .{ .solid = t.colors.accent }, .colors = .{ .text = t.colors.on_accent } } } };
    try testing.expectEqual(0, t.auditStyle(far, .{ .mark = .accent, .checked_mark = true }, &buf).len);
    try testing.expectEqual(1, t.auditStyle(far, .{ .mark = .accent }, &buf).len);
}

test "#1151: eight roles, largest first; Inter's tracking tighter as text grows; an overline uppercase and spaced" {
    const t = Theme.dark;
    const order = [_]Theme.TextRole{ .display, .headline, .title, .subtitle, .heading, .body, .caption, .overline };
    for (order[0 .. order.len - 1], order[1..]) |a, b| try std.testing.expect(t.textStyle(a).size > t.textStyle(b).size);
    try std.testing.expectEqual(Theme.TextTransform.uppercase, t.textStyle(.overline).transform);
    try std.testing.expectEqual(@as(f32, 0), t.textStyle(.body).tracking);
    var i = t;
    i.tracking = .inter;
    try std.testing.expect(i.textStyle(.display).tracking < i.textStyle(.body).tracking);
    try std.testing.expectApproxEqAbs(@as(f32, -0.0223 + 0.185 * @exp(-0.1745 * 14.0)), i.textStyle(.body).tracking, 1e-5);
}
