// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Theme tokens: the named colors, spacings, corner radii and text sizes
//! widgets draw with, instead of numbers in each widget. An app picks a
//! theme (`Ui.theme`, `Theme.dark` or `Theme.light`, or its own) and every
//! frame carries it (`Frame.theme`); switching themes is setting another.
//!
//! Colors are named by role (background, text, accent...), not by hue,
//! so a light theme is the same names with other values. Both presets
//! keep text readable: WCAG 2.2 contrast of at least 4.5:1 for text (and
//! the accent: links are text) on the backgrounds it's drawn on, 3:1 for
//! the caret and for borders that show a control's edge (WCAG's non-text
//! contrast; checked by the tests below). The palettes are Catppuccin's
//! (MIT): Mocha for dark, Latte for light, a few steps adjusted for that
//! contrast.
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
// ponytail: the app picks dark or light; following the desktop's choice
// (xdg-desktop-portal's color-scheme setting, over D-Bus) comes with a
// D-Bus client.

const std = @import("std");
const color = @import("../render/color.zig");
const Color = color.Color;
const Scroll = @import("scroll.zig").Scroll;

/// The tokens a frame draws with: colors by role, spacing, radii, text
/// sizes. `dark` and `light` are ready; an app can build its own.
pub const Theme = struct {
    scheme: Scheme,
    colors: Colors,
    spacing: Spacing = .{},
    radii: Radii = .{},
    text: TextSizes = .{},
    /// How code is colored, by what each token is (`Syntax`). The
    /// presets' colors are held to 4.5:1 on `colors.background` only.
    // ponytail: selected code keeps its colors, some under 4.5:1 on
    // `selection` (dark comments 3.2, most light colors 3.5-4.4). Drawing
    // selected text in `colors.text`, or lighter selections, would fix it.
    syntax: SyntaxStyles,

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
        /// take, an error's message. At 4.5:1 on the background in the
        /// presets; a theme of its own picks one to match.
        invalid: Color = .hex(0xd20f39),
    };

    /// Space between and inside things, smallest to largest.
    pub const Spacing = struct { xs: f32 = 2, sm: f32 = 4, md: f32 = 8, lg: f32 = 12, xl: f32 = 16, xxl: f32 = 24 };

    /// Corner radii: small controls, cards and menus, dialogs; `full`
    /// rounds a short side completely (pills, round buttons).
    pub const Radii = struct { sm: f32 = 2, md: f32 = 4, lg: f32 = 8, full: f32 = 9999 };

    /// Text sizes: captions, body text, code, headings.
    pub const TextSizes = struct { small: f32 = 12, body: f32 = 14, code: f32 = 14, title: f32 = 20 };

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

    /// How one kind of token is drawn.
    pub const TokenStyle = struct {
        color: Color,
        bold: bool = false,
        italic: bool = false,
    };

    /// A style for every `Syntax`.
    pub const SyntaxStyles = std.EnumArray(Syntax, TokenStyle);

    /// Catppuccin Mocha, text_muted raised to Overlay 2 for 4.5:1.
    pub const dark: Theme = .{
        .scheme = .dark,
        .colors = .{
            .background = .hex(0x1e1e2e),
            .surface = .hex(0x181825),
            .text = .hex(0xcdd6f4),
            .text_muted = .hex(0x9399b2),
            .accent = .hex(0x89b4fa),
            .caret = .hex(0xf5e0dc),
            .selection = .hex(0x45475a),
            .selection_unfocused = .hex(0x313244),
            .border = .hex(0x7f849c),
            .control = .hex(0x313244),
            .control_hover = .hex(0x45475a),
            .on_accent = .hex(0x11111b),
            .scrollbar = .hexa(0x6c708660),
            .scrollbar_hot = .hexa(0x9399b2a0),
            .invalid = .hex(0xf38ba8), // Mocha red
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

    /// Catppuccin Latte, text_muted (Subtext 1), accent, caret (Text) and
    /// selections adjusted for contrast.
    pub const light: Theme = .{
        .scheme = .light,
        .colors = .{
            .background = .hex(0xeff1f5),
            .surface = .hex(0xe6e9ef),
            .text = .hex(0x4c4f69),
            .text_muted = .hex(0x5c5f77),
            .accent = .hex(0x1a5fe0), // Latte blue 0x1e66f5, darkened to 4.6:1 for links
            .caret = .hex(0x4c4f69),
            .selection = .hex(0xccd0da),
            .selection_unfocused = .hex(0xdce0e8),
            .border = .hex(0x7c7f93),
            .control = .hex(0xccd0da),
            .control_hover = .hex(0xc2c6d0), // Latte surface1 0xbcc0cc, lightened to 4.7:1 for text
            .on_accent = .hex(0xffffff),
            .scrollbar = .hexa(0x7c7f9360),
            .scrollbar_hot = .hexa(0x5c5f77a0),
            .invalid = .hex(0xb80d32), // Latte red 0xd20f39, darkened to 4.5:1 on surface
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

    /// The scrollbar style for `Scroll.bars`: the theme's thumbs on a
    /// transparent track.
    pub fn scrollbar(t: *const Theme) Scroll.BarStyle {
        return .{ .track = .transparent, .thumb = t.colors.scrollbar, .thumb_hot = t.colors.scrollbar_hot };
    }
};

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

test "contrast: black on white is 21, a color on itself 1" {
    try testing.expectApproxEqAbs(21, Theme.contrast(.hex(0x000000), .hex(0xffffff)), 0.05);
    try testing.expectApproxEqAbs(1, Theme.contrast(.hex(0x336699), .hex(0x336699)), 0.001);
    // A known pair: #767676 on white is just over 4.5.
    try testing.expectApproxEqAbs(4.54, Theme.contrast(.hex(0x767676), .hex(0xffffff)), 0.03);
}

test "both presets keep text readable on every background it's drawn on" {
    for ([_]Theme{ .dark, .light }) |t| {
        const c = t.colors;
        // Text, and the caret at its end, over any background.
        for ([_]Color{ c.background, c.surface, c.selection, c.selection_unfocused }) |back| {
            try testing.expect(Theme.contrast(c.text, back) >= 4.5);
            try testing.expect(Theme.contrast(c.caret, back) >= 3);
        }
        // Muted text and the accent (links are text) on plain backgrounds.
        for ([_]Color{ c.background, c.surface }) |back| {
            try testing.expect(Theme.contrast(c.text_muted, back) >= 4.5);
            try testing.expect(Theme.contrast(c.accent, back) >= 4.5);
        }
    }
    try testing.expect(Theme.dark.scheme == .dark and Theme.light.scheme == .light);
}

test "both presets keep controls readable: text on buttons, on hovered ones, on the accent" {
    for ([_]Theme{ .dark, .light }) |t| {
        const c = t.colors;
        try testing.expect(Theme.contrast(c.text, c.control) >= 4.5);
        try testing.expect(Theme.contrast(c.text, c.control_hover) >= 4.5);
        try testing.expect(Theme.contrast(c.on_accent, c.accent) >= 4.5);
        // A slider's thumb and fill against its track (non-text, 3:1).
        try testing.expect(Theme.contrast(c.accent, c.control) >= 3);
    }
}

test "both presets show what's invalid readably: 4.5:1 on the background and surface" {
    for ([_]Theme{ .dark, .light }) |t| {
        for ([_]Color{ t.colors.background, t.colors.surface }) |back| {
            try testing.expect(Theme.contrast(t.colors.invalid, back) >= 4.5);
        }
    }
}

test "both presets draw control edges visibly: borders at 3:1" {
    for ([_]Theme{ .dark, .light }) |t| {
        for ([_]Color{ t.colors.background, t.colors.surface }) |back| {
            try testing.expect(Theme.contrast(t.colors.border, back) >= 3);
        }
    }
}

test "both presets color every kind of code token readably on the background (4.5:1)" {
    for ([_]Theme{ .dark, .light }) |t| {
        for (std.enums.values(Theme.Syntax)) |role| {
            const ratio = Theme.contrast(t.syntax.get(role).color, t.colors.background);
            if (ratio < 4.5) {
                std.debug.print("{t} on {t}: {d:.2}\n", .{ role, t.scheme, ratio });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "syntax styles: variables are plain text; comments and emphasis italic, headings and strong bold" {
    for ([_]Theme{ .dark, .light }) |t| {
        try testing.expectEqual(t.colors.text, t.syntax.get(.variable).color);
        try testing.expect(t.syntax.get(.comment).italic and t.syntax.get(.emphasis).italic);
        try testing.expect(t.syntax.get(.heading).bold and t.syntax.get(.strong).bold);
        try testing.expect(!t.syntax.get(.keyword).bold and !t.syntax.get(.keyword).italic);
    }
}
