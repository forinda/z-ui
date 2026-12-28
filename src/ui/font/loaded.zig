// SPDX-License-Identifier: MIT

//! Fonts an app loads while it runs (#1026): a TTF, OTF or a face of a
//! TTC from bytes (`load`) or a file (`loadFile`), a designer's project
//! fonts or one the user imports. The bytes are copied and checked by
//! `Font.parse` (untrusted: every table bounds-checked, a font that lies
//! about its tables an error), registered in the `Ui`'s glyph cache, its
//! family and style read from its `name` table, and given as a `Face`
//! whose fallbacks are the app's (`face`, `faces`): labels and the
//! builder draw with it as with the bundled fonts. A family's other
//! files go in `styles` (bold, italic), so styled text uses them.
//!
//!     var sans: zui.fonts.Sans = undefined; // the bundled fonts, kept
//!     try sans.init(&ui);                   // registered, so unloading works
//!     const brand = try zui.fonts.loadFile(&ui, gpa, io, "Brand.ttf", .{ .fallbacks = ui.faces });
//!     defer brand.unload(&ui) catch unreachable;
//!     ui.faces = brand.faces();
//!
//! `unload` takes it out of the glyph cache and frees it: call it once
//! no frame still to be drawn uses it, and once no face still in use
//! holds it: `ui.faces` and `styles` borrow it, so those go first. One
//! another loaded font holds among its `fallbacks` refuses (`InUse`)
//! until that one is unloaded; the only font registered can't be
//! unloaded (`error.LastFont`). A face on bytes the app keeps (the
//! bundled fonts, embedded) is never unloaded or dropped
//! (`GlyphCache.dropFont`): its bytes aren't freed, and dropping moves
//! every font on them, a new face set's copy too.
//!
//! Spec: https://learn.microsoft.com/en-us/typography/opentype/spec/name

const std = @import("std");
const Font = @import("Font.zig");
const names = @import("names.zig");
const text = @import("../text/text.zig");
const Ui = @import("../core/Ui.zig");
const Assets = @import("../core/Assets.zig");

/// The largest font file read: 32 MiB (a CJK collection is near that).
pub const max_bytes = 32 << 20;
/// The most fallbacks a loaded face carries.
pub const max_fallbacks = 8;

pub const Options = struct {
    /// The face of a collection (`.ttc`), from 0; a single font's is 0.
    index: u32 = 0,
    /// Faces after it, for characters it lacks: the app's (`ui.faces`).
    fallbacks: []const text.Face = &.{},
};

pub const Error = Font.Error || error{ OutOfMemory, TooLarge, TooManyFallbacks, TooManyFonts };

/// Why `unload` refused.
pub const UnloadError = error{
    /// The only font registered.
    LastFont,
    /// Another loaded font's `fallbacks` still holds it: unload that first.
    InUse,
};

/// A font loaded at run time; at a fixed address (`load` gives a
/// pointer) while the `Ui` draws with it.
pub const Loaded = struct {
    gpa: std.mem.Allocator,
    bytes: []u8,
    font: Font,
    id: u16,
    /// The family's bold, italic and bold italic faces when the app has
    /// them (other loaded fonts' `face`), for styled text.
    styles: text.Styles = .{},
    list: [1 + max_fallbacks]text.Face = undefined,
    list_len: usize = 0,
    name_buf: [256]u8 = undefined,
    family_len: usize = 0,
    style_buf: [128]u8 = undefined,
    style_len: usize = 0,

    /// Its family's name ("Brand Sans"); empty when its name table has none.
    pub fn family(l: *const Loaded) []const u8 {
        return l.name_buf[0..l.family_len];
    }

    /// Its style within the family ("Bold Italic"); empty when unnamed.
    pub fn style(l: *const Loaded) []const u8 {
        return l.style_buf[0..l.style_len];
    }

    /// The face to draw with, its styles `styles`.
    pub fn face(l: *const Loaded) text.Face {
        return .{ .font = &l.font, .id = l.id, .styles = &l.styles };
    }

    /// The face then its fallbacks: what `ui.faces` takes.
    pub fn faces(l: *Loaded) []const text.Face {
        l.list[0] = l.face();
        return l.list[0..l.list_len];
    }

    /// Takes it out of `ui`'s glyph cache and frees it. Glyphs a draw
    /// list still names draw as another registered font's (never past
    /// its memory); `error.LastFont` when it is the only font there.
    /// Faces borrowing it (`face`, `faces`, `styles`, `ui.faces`) must
    /// be let go of first; another loaded font holding it among its
    /// `fallbacks` makes it `error.InUse` until that one is unloaded.
    pub fn unload(l: *Loaded, ui: *Ui) UnloadError!void {
        if (ui.glyphs.borrows.get(l.id) != null) return error.InUse;
        try ui.glyphs.dropFont(l.id);
        for (l.list[1..l.list_len]) |fb| release(ui, fb.id);
        const gpa = l.gpa;
        gpa.free(l.bytes);
        gpa.destroy(l);
    }
};

/// Loads the font in `bytes` (copied) into `ui`; see the file's header.
pub fn load(ui: *Ui, gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!*Loaded {
    if (bytes.len > max_bytes) return error.TooLarge;
    if (opts.fallbacks.len > max_fallbacks) return error.TooManyFallbacks;
    const l = try gpa.create(Loaded);
    errdefer gpa.destroy(l);
    l.* = .{ .gpa = gpa, .bytes = try gpa.dupe(u8, bytes), .font = undefined, .id = 0 };
    errdefer gpa.free(l.bytes);
    l.font = if (opts.index == 0) try Font.parse(l.bytes) else try Font.parseFace(l.bytes, opts.index);
    if (l.font.tables.name) |t| {
        if (names.family(t, &l.name_buf)) |n| l.family_len = n.len;
        if (names.style(t, &l.style_buf)) |n| l.style_len = n.len;
    }
    // Ids aren't reused (a draw list may still name an unloaded one):
    // past the last one, no more (review of #1026).
    if (ui.glyphs.fonts.items.len > std.math.maxInt(u16)) return error.TooManyFonts;
    // Room for every borrow first, so none is counted half.
    try ui.glyphs.borrows.ensureUnusedCapacity(ui.glyphs.gpa, @intCast(opts.fallbacks.len));
    l.id = try ui.glyphs.addFont(l.font);
    l.list_len = 1 + opts.fallbacks.len;
    for (opts.fallbacks, 1..) |fb, k| {
        l.list[k] = fb;
        const e = ui.glyphs.borrows.getOrPutAssumeCapacity(fb.id);
        e.value_ptr.* = if (e.found_existing) e.value_ptr.* +| 1 else 1;
    }
    return l;
}

/// One borrow of font `id` let go of.
fn release(ui: *Ui, id: u16) void {
    const e = ui.glyphs.borrows.getPtr(id) orelse return;
    e.* -= 1;
    if (e.* == 0) _ = ui.glyphs.borrows.remove(id);
}

/// `load`, of the file at `path` (a regular file, at most `max_bytes`,
/// read without blocking on Linux). `error.FileNotFound` when it can't
/// be read.
pub fn loadFile(ui: *Ui, gpa: std.mem.Allocator, io: std.Io, path: [:0]const u8, opts: Options) (Error || error{FileNotFound})!*Loaded {
    const bytes = try Assets.readWhole(gpa, io, path, max_bytes + 1) orelse return error.FileNotFound;
    defer gpa.free(bytes);
    return load(ui, gpa, bytes, opts);
}

const testing = std.testing;
const TestFont = @import("test_font.zig").TestFont;
const bundled = @import("bundled.zig");

test "#1026: a font loaded from bytes is registered, named, and drawn as a face with the app's fallbacks" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var sans = try Font.parse(bundled.sans);
    const fallback: text.Face = .{ .font = &sans, .id = try ui.glyphs.addFont(sans) };
    const l = try load(&ui, testing.allocator, bundled.mono, .{ .fallbacks = &.{fallback} });
    defer l.unload(&ui) catch unreachable;
    try testing.expectEqualStrings("JetBrains Mono", l.family());
    try testing.expectEqualStrings("Regular", l.style());
    const fs = l.faces();
    try testing.expectEqual(2, fs.len);
    try testing.expectEqual(l.id, fs[0].id);
    try testing.expectEqual(fallback.id, fs[1].id);
    // Its glyphs rasterize from the copy it owns.
    try testing.expect((try ui.glyphs.get(l.id, l.font.glyphIndex('M'), 16, 0)) != null);
}

test "#1026: unloaded, its masks go and its id draws another font's glyphs; the only font can't be unloaded" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const only = try load(&ui, testing.allocator, bundled.mono, .{});
    try testing.expectError(error.LastFont, only.unload(&ui));
    const second = try load(&ui, testing.allocator, bundled.mono, .{});
    const id = second.id;
    _ = try ui.glyphs.get(id, second.font.glyphIndex('M'), 16, 0);
    try second.unload(&ui);
    try testing.expectEqual(0, ui.glyphs.count());
    // A stale glyph command still draws, from memory zui owns.
    _ = try ui.glyphs.get(id, 36, 16, 0);
    dropForTest(&ui, only);
}

/// Frees `l` without unloading it (the cache's last font).
fn dropForTest(ui: *Ui, l: *Loaded) void {
    _ = ui;
    testing.allocator.free(l.bytes);
    testing.allocator.destroy(l);
}

test "#1026: untrusted bytes: every prefix and byte flips are an error or a font, never a crash" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var tf: TestFont = .{};
    defer tf.deinit();
    const bytes = try tf.build(false);
    var n: usize = 0;
    while (n < bytes.len) : (n += 7) {
        if (load(&ui, testing.allocator, bytes[0..n], .{})) |l| {
            ui.glyphs.fonts.items.len -= 1; // keep the cache from naming it
            testing.allocator.free(l.bytes);
            testing.allocator.destroy(l);
        } else |_| {}
    }
    var copy = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(copy);
    for (0..copy.len) |k| {
        copy[k] ^= 0xa5;
        if (load(&ui, testing.allocator, copy, .{})) |l| {
            _ = l.font.glyphIndex('A');
            ui.glyphs.fonts.items.len -= 1;
            testing.allocator.free(l.bytes);
            testing.allocator.destroy(l);
        } else |_| {}
        copy[k] ^= 0xa5;
    }
    // Past the limit, refused before a byte is read or copied.
    try testing.expectError(error.TooLarge, load(&ui, testing.allocator, bundled.mono.ptr[0 .. max_bytes + 1], .{}));
}

test "#1026: out of memory loading leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const l = try load(&ui, gpa, bundled.mono, .{});
            gpa.free(l.bytes);
            gpa.destroy(l);
        }
    }.run, .{});
}

test "#1026: a file that isn't there is FileNotFound" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try testing.expectError(error.FileNotFound, loadFile(&ui, testing.allocator, testing.io, "/nonexistent/zui-font.ttf", .{}));
}

test "#1026 golden: a label drawn in a loaded font" {
    const t_ui = @import("../widgets/test_ui.zig");
    const label = @import("../widgets/label.zig");
    const golden = @import("../render/golden.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const l = try load(&t.ui, testing.allocator, bundled.mono, .{ .fallbacks = t.ui.faces });
    defer l.unload(&t.ui) catch unreachable;
    t.ui.faces = l.faces();
    var f = try t.frame(220, 40, 1);
    try label.label(&f, .{ .x = 10, .y = 10, .w = 200, .h = 20 }, "fn main() => 42;", .{});
    const b = try t.render(&f);
    defer testing.allocator.free(b.pixels);
    try golden.expectMatches(b, "font_loaded_label");
}

test "#1026 review: unloading two in turn leaves no slot on freed memory" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const a = try load(&ui, testing.allocator, bundled.mono, .{});
    const b = try load(&ui, testing.allocator, bundled.mono, .{});
    const c = try load(&ui, testing.allocator, bundled.mono, .{});
    const ids = [_]u16{ a.id, b.id, c.id };
    const c_data = c.font.data.ptr;
    try a.unload(&ui);
    try b.unload(&ui);
    // Every slot now reads the font still loaded.
    for (ids) |id| try testing.expectEqual(c_data, ui.glyphs.fonts.items[id].data.ptr);
    for (ids) |id| _ = try ui.glyphs.get(id, 36, 16, 0);
    try testing.expectError(error.LastFont, c.unload(&ui));
    dropForTest(&ui, c);
}

test "#1026 review: a font another loaded font falls back on is in use until that one is unloaded" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    _ = try ui.glyphs.addFont(try Font.parse(bundled.sans)); // kept: neither is the last font
    const a = try load(&ui, testing.allocator, bundled.mono, .{});
    const b = try load(&ui, testing.allocator, bundled.mono_bold, .{ .fallbacks = a.faces() });
    try testing.expectError(error.InUse, a.unload(&ui));
    try b.unload(&ui);
    try a.unload(&ui);
    try testing.expectEqual(0, ui.glyphs.borrows.count());
}
