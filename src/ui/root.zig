// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! zui: the UI framework, a standalone package. Apps (such as swala, the
//! editor in forinda/swala) depend on it; it depends on nothing.
//!
//! Logging: zui logs through `std.log` with one scope per layer
//! (`wayland`, `font`, `text`, `render`, `core`) and never picks levels
//! or output. Debug logs are chatty (`wayland` traces every message,
//! `font` every glyph rasterized, `core` every frame), and std's default
//! level in Debug builds is `debug`, so an app should set levels, e.g.:
//!
//!     pub const std_options: std.Options = .{ .log_scope_levels = &.{
//!         .{ .scope = .wayland, .level = .info },
//!         .{ .scope = .font, .level = .info },
//!         .{ .scope = .core, .level = .info },
//!     } };
//!
//! or filter at run time in its own `logFn`, as swala does.

pub const Ui = @import("core/Ui.zig");
pub const Event = @import("platform/event.zig").Event;
pub const Cursor = @import("platform/cursor.zig").Cursor;
/// A named key (`Event.key.key`).
pub const Key = @import("platform/key.zig").Key;
/// Modifiers held with a key (`Event.key.mods`).
pub const Mods = @import("platform/key.zig").Mods;
pub const Scroll = @import("core/scroll.zig").Scroll;
/// Theme tokens: colors by role, spacing, radii, text sizes; `Theme.dark`, `Theme.light`.
pub const Theme = @import("core/theme.zig").Theme;
/// A widget ID (`Ui.Frame.id`).
pub const Id = @import("core/id.zig").Id;
/// What an interactive region responds to (`Ui.Frame.interact`).
pub const Sense = @import("core/input.zig").Sense;
/// How a widget is being interacted with this frame (`Ui.Frame.interact`).
pub const Interaction = @import("core/input.zig").Interaction;
/// Rows and columns of boxes: build nodes, `solve`, draw at `rect`.
pub const layout = @import("core/layout.zig");
/// Widgets: label, icon, image, separator, spacer, button, checkbox,
/// switch, radio, slider, progress, text input, text area, popup, menus (context,
/// dropdown, menu bar), dialog, tooltip, split, panel, tabs, status bar,
/// list, palette, the window's title bar (`widgets/widgets.zig`).
pub const widgets = @import("widgets/widgets.zig");
/// The semantic tree: what each widget is, says, how it is and where;
/// built with `Frame.describe`, kept in `Ui.semantics`, printed by `write`.
pub const semantics = @import("core/semantics.zig");
pub const DrawList = @import("render/DrawList.zig");
pub const Color = @import("render/color.zig").Color;
/// CPU pixel buffer, premultiplied ARGB8888 (`pack` turns a `Color` into
/// a pixel); what a headless window's frames are drawn into.
pub const Bitmap = @import("render/Bitmap.zig");
pub const Font = @import("font/Font.zig");
/// Bundled fonts, system font discovery and font names.
pub const fonts = struct {
    const bundled = @import("font/bundled.zig");
    /// JetBrains Mono Regular, OFL 1.1.
    pub const mono = bundled.mono;
    /// Inter Regular, OFL 1.1.
    pub const sans = bundled.sans;
    pub const discovery = @import("font/discovery.zig");
    pub const names = @import("font/names.zig");
};
/// Text measurement and placing text into a draw list.
pub const text = @import("text/measure.zig");
/// Shaped runs: text laid out once (glyphs with positions and bytes),
/// drawn with `run.draw`, cached across frames by `Frame.textRun`.
pub const run = @import("text/run.zig");
/// Hit testing on a run: caret x for a byte, byte for a click, selection
/// spans; places at grapheme cluster boundaries.
pub const hit = @import("text/hit.zig");
/// Wrapping a shaped run into lines no wider than a width.
pub const wrap = @import("text/wrap.zig");
/// Never-failing UTF-8 decoding, the way text is drawn.
pub const utf8 = @import("text/utf8.zig");
/// Grapheme clusters (UAX #29): what a caret steps over.
pub const grapheme = @import("text/grapheme.zig");
/// Bidirectional text (UAX #9): embedding levels and visual order.
pub const bidi = @import("text/bidi.zig");
/// General categories of code points (UAX #44): `category.of(cp)`.
pub const category = @import("text/category.zig");
/// Line break opportunities (UAX #14): where wrapped text may end a line.
pub const linebreak = @import("text/linebreak.zig");
/// Fuzzy matching: subsequence scores and match positions (palettes, finders).
pub const fuzzy = @import("text/fuzzy.zig");
/// Linux windowing. Win32 and Cocoa backends join in M6.
/// A window with no screen: frames drawn into memory, input injected.
/// For tests and agents; `Ui.run` takes it like a real window.
pub const headless = struct {
    pub const Window = @import("platform/headless/Window.zig");
};

/// The debug server: JSON-RPC over a Unix socket for tests and agents
/// (set `Ui.debug`).
pub const DebugServer = @import("debug/Server.zig");

pub const wayland = struct {
    pub const Connection = @import("platform/wayland/Connection.zig");
    pub const Window = @import("platform/wayland/Window.zig");
};

test {
    @import("std").testing.refAllDecls(@This());
}

test {
    _ = @import("platform/wayland/wire.zig");
    _ = @import("platform/wayland/trace.zig");
    _ = @import("platform/event.zig");
    _ = @import("platform/headless/Window.zig");
    _ = @import("platform/cursor.zig");
    _ = @import("platform/frame.zig");
    _ = @import("core/wake.zig");
    _ = @import("core/theme.zig");
    _ = @import("core/scroll.zig");
    _ = @import("core/id.zig");
    _ = @import("core/store.zig");
    _ = @import("core/input.zig");
    _ = @import("platform/key.zig");
    _ = @import("platform/wayland/xkb.zig");
    _ = @import("platform/wayland/keyboard.zig");
    _ = @import("platform/wayland/dead_keys.zig");
    // Socket and window tests make Linux syscalls; wire format is portable.
    if (@import("builtin").os.tag == .linux) {
        _ = @import("debug/server_test.zig"); // Unix socket and epoll: Linux only
        _ = @import("debug/mcp_test.zig");
        _ = @import("platform/wayland/Connection.zig");
        _ = @import("platform/wayland/Window.zig");
    }
    _ = @import("render/color.zig");
    _ = @import("render/Bitmap.zig");
    _ = @import("render/Rasterizer.zig");
    _ = @import("render/DrawList.zig");
    _ = @import("render/software.zig");
    _ = @import("render/png.zig");
    _ = @import("render/golden.zig");
    _ = @import("font/Font.zig");
    _ = @import("font/kern.zig");
    _ = @import("font/otl.zig");
    _ = @import("font/gsub.zig");
    _ = @import("font/cff.zig");
    _ = @import("font/rasterize.zig");
    _ = @import("font/GlyphCache.zig");
    _ = @import("font/bundled.zig");
    _ = @import("font/names.zig");
    _ = @import("font/discovery.zig");
    _ = @import("text/utf8.zig");
    _ = @import("text/grapheme.zig");
    _ = @import("text/bidi.zig");
    _ = @import("text/linebreak.zig");
    _ = @import("text/case.zig");
    _ = @import("text/category.zig");
    _ = @import("text/measure.zig");
    _ = @import("text/run.zig");
    _ = @import("text/hit.zig");
    _ = @import("text/wrap.zig");
    _ = @import("text/fuzzy.zig");
    _ = @import("core/Ui.zig");
    _ = @import("core/layout.zig");
    _ = @import("core/semantics.zig");
    _ = @import("widgets/label.zig");
    _ = @import("widgets/list.zig");
    _ = @import("widgets/palette.zig");
    _ = @import("widgets/icon.zig");
    _ = @import("widgets/image.zig");
    _ = @import("widgets/separator.zig");
    _ = @import("widgets/widgets.zig");
    _ = @import("widgets/common.zig");
    _ = @import("widgets/button.zig");
    _ = @import("widgets/check.zig");
    _ = @import("widgets/slider.zig");
    _ = @import("widgets/text_input.zig");
    _ = @import("widgets/popup.zig");
    _ = @import("widgets/pane.zig");
    _ = @import("widgets/tabs.zig");
    _ = @import("widgets/window.zig");
    _ = @import("widgets/menu.zig");
    _ = @import("widgets/dialog.zig");
    _ = @import("widgets/tooltip.zig");
    _ = @import("widgets/edit.zig");
    _ = @import("widgets/text_area.zig");
    _ = @import("hash_map.zig");
    _ = @import("render/damage.zig");
}
