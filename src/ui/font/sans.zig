// SPDX-License-Identifier: MIT

//! zui's bundled sans as a `Ui`'s widget font: Inter Regular, with
//! SemiBold and Bold as its `text.Styles`, so headings and titles
//! (`Theme.TextRole`) and bold text draw in real weights. `Ui.run` sets
//! one up when the app sets no `ui.faces` (#888); an app may still set
//! it up itself:
//!
//!     var sans: zui.fonts.Sans = undefined;
//!     try sans.init(&ui);

const Ui = @import("../core/Ui.zig");
const Font = @import("Font.zig");
const bundled = @import("bundled.zig");
const text = @import("../text/text.zig");

/// The three faces, at a fixed address while the `Ui` draws with them
/// (`ui.faces` points into it).
pub const Sans = struct {
    regular: Font,
    semibold: Font,
    bold: Font,
    styles: text.Styles,
    faces: [1]text.Face,

    /// Parses the three faces, registers them in `ui.glyphs` and sets
    /// `ui.faces` to them.
    pub fn init(s: *Sans, ui: *Ui) !void {
        s.regular = try Font.parse(bundled.sans);
        s.semibold = try Font.parse(bundled.sans_semibold);
        s.bold = try Font.parse(bundled.sans_bold);
        s.styles = .{
            .semibold = .{ .font = &s.semibold, .id = try ui.glyphs.addFont(s.semibold) },
            .bold = .{ .font = &s.bold, .id = try ui.glyphs.addFont(s.bold) },
        };
        s.faces = .{.{ .font = &s.regular, .id = try ui.glyphs.addFont(s.regular), .styles = &s.styles }};
        ui.faces = &s.faces;
    }
};
