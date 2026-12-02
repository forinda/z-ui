// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! zui: the UI framework. Must never import editor code: swala moves to
//! its own repo once ready and zui stays here as a standalone package.

test {
    @import("std").testing.refAllDecls(@This());
}

test {
    _ = @import("platform/wayland/wire.zig");
    // Socket and window tests make Linux syscalls; wire format is portable.
    if (@import("builtin").os.tag == .linux) {
        _ = @import("platform/wayland/Connection.zig");
        _ = @import("platform/wayland/Window.zig");
    }
    _ = @import("render/color.zig");
    _ = @import("render/Bitmap.zig");
    _ = @import("render/Rasterizer.zig");
    _ = @import("render/DrawList.zig");
    _ = @import("render/software.zig");
    _ = @import("font/Font.zig");
    _ = @import("font/rasterize.zig");
    _ = @import("font/GlyphCache.zig");
    _ = @import("text/utf8.zig");
    _ = @import("text/grapheme.zig");
    _ = @import("text/measure.zig");
    _ = @import("core/Ui.zig");
}
