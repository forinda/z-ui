// SPDX-License-Identifier: MIT

//! `zui.pdf_writer`: draw lists written as PDF pages. Each page is a
//! draw list and its size in pixels; `points_per_pixel` sizes it in
//! points (0.75: 96 pixels to the inch). What a list draws stays vector:
//! rects, borders and lines as paths, paths with their strokes, clips,
//! groups as transparency groups (opacity, a clip path, a blend mode, a
//! luminance or alpha mask as a soft mask), gradients as shadings, images
//! Flate-compressed (alpha as a soft mask), and glyphs as text in their
//! own font, embedded as a subset with a ToUnicode map, so the text
//! stays selectable and searchable.
//!
//! Spec: ISO 32000-1 (PDF 1.7): 7.5 File structure, 8.4–8.5 Graphics
//! state and paths, 8.7 Shading patterns, 8.9 Images, 8.10 Form
//! XObjects, 9.7 Composite fonts (Type0, CIDFontType2), 9.9 Embedded
//! font programs, 9.10.3 ToUnicode CMaps, 11 Transparency (groups, soft
//! masks, blend modes). TrueType tables: https://learn.microsoft.com/typography/opentype/spec/glyf
//!
//! A TrueType font is subset keeping glyph ids: glyphs the pages don't
//! use (nor the composites they're made of) are left empty, so no id
//! changes and the CIDs are the glyph ids (CIDToGIDMap Identity).
//!
//! What PDF can't say is drawn by the software renderer into an image
//! over its area (at a pixel per draw-list pixel), in place: shadows,
//! filtered groups, color glyphs, variable font instances, gradients
//! that repeat, reflect or fade, and glyphs of fonts it can't embed.
//!
//! Untrusted fonts: a TrueType face is embedded only when its directory
//! is the parsed face's (glyf, loca, hmtx the same, head, hhea, maxp
//! there) and its glyphs don't overlap in glyf, so a subset is never
//! bigger than its font; else, like a CID-keyed CFF font, its glyphs
//! are drawn as images. Fallback images share `Options.max_raster_total`.
//!
//! ponytail: a CFF font is embedded whole (FontFile3 OpenType), not
//! subset, and one in a collection or CID-keyed is drawn as an image; ToUnicode comes
//! from the font's cmap reversed (code points below U+20000), so a
//! ligature or an alternate the cmap doesn't name copies as nothing;
//! each glyph is its own text object; images aren't shared between
//! commands that draw the same pixels; an image fallback over
//! `max_raster_pixels` is left out; a group's blend mode inside a
//! fallback image blends with nothing beneath.

const std = @import("std");
const DrawList = @import("DrawList.zig");
const path = @import("path.zig");
const Color = @import("color.zig").Color;
const Bitmap = @import("Bitmap.zig");
const Rasterizer = @import("Rasterizer.zig");
const software = @import("software.zig");
const damage = @import("damage.zig");
const GlyphCache = @import("../font/GlyphCache.zig");
const Font = @import("../font/Font.zig");

const Command = DrawList.Command;
const Rect = DrawList.Rect;
const Transform = path.Transform;
const subtree = @import("transform.zig");

/// A page to write: what it draws and its size in pixels (the list's).
pub const Page = struct {
    commands: []const Command,
    width: f32,
    height: f32,
};

/// How pages are written.
pub const Options = struct {
    /// A pixel's size in points (1/72 inch): 0.75 is 96 pixels to the
    /// inch. Pages are at most 14,400 points a side (PDF's limit);
    /// values are clamped to 1e-3..1e3, others (NaN, 0, negative) 0.75.
    points_per_pixel: f32 = 0.75,
    /// Pixels the whole document's fallback images may hold together;
    /// past it a command needing one is left out.
    max_raster_total: usize = 4 * max_raster_pixels,
};

/// What writing fails with: memory, the writer, or the software
/// renderer drawing a fallback image.
pub const Error = error{ OutOfMemory, WriteFailed } || software.Error;

/// Largest image a fallback draws, in pixels.
pub const max_raster_pixels = 4096 * 4096;

/// PDF's largest page side, in points.
const max_side_pt = 14400;

/// Writes `pages` to `out` as one PDF document. Glyph commands' fonts
/// are `glyphs`' (`GlyphCache.addFont`); `glyphs` also draws the
/// fallback images. `gpa` holds the document until it is written.
pub fn write(gpa: std.mem.Allocator, out: *std.Io.Writer, pages: []const Page, glyphs: *GlyphCache, opts: Options) Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var d: Doc = .{ .a = arena.allocator(), .gpa = gpa, .glyphs = glyphs, .raster_left = opts.max_raster_total };
    defer if (d.rasterizer) |*r| r.deinit(gpa);
    _ = try d.reserve(); // 1: the catalog
    _ = try d.reserve(); // 2: the page tree
    d.resources = try d.reserve();
    var kids: std.ArrayList(u8) = .empty;
    for (pages) |p| {
        const n = try d.page(p, opts.points_per_pixel);
        try kids.print(d.a, "{d} 0 R ", .{n});
    }
    try d.finishFonts();
    d.objects.items[0] = "<< /Type /Catalog /Pages 2 0 R >>";
    d.objects.items[1] = try std.fmt.allocPrint(d.a, "<< /Type /Pages /Kids [{s}] /Count {d} >>", .{ kids.items, pages.len });
    d.objects.items[d.resources - 1] = try d.resourceDict();

    try out.writeAll("%PDF-1.7\n%\xe2\xe3\xcf\xd3\n");
    var offsets = try d.a.alloc(usize, d.objects.items.len);
    var at: usize = 15;
    for (d.objects.items, 0..) |body, i| {
        offsets[i] = at;
        var head: [32]u8 = undefined;
        const h = std.fmt.bufPrint(&head, "{d} 0 obj\n", .{i + 1}) catch unreachable;
        try out.writeAll(h);
        try out.writeAll(body);
        try out.writeAll("\nendobj\n");
        at += h.len + body.len + 8;
    }
    try out.print("xref\n0 {d}\n0000000000 65535 f \n", .{d.objects.items.len + 1});
    for (offsets) |o| try out.print("{d:0>10} 00000 n \n", .{o});
    try out.print("trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ d.objects.items.len + 1, at });
}

/// What `save` fails with; the file at its path is then as it was.
pub const SaveError = Error || std.Io.Dir.CreateFileAtomicError || std.Io.File.Writer.Error ||
    std.Io.File.SyncError || std.Io.File.Atomic.ReplaceError || std.Io.Dir.StatFileError ||
    std.Io.Dir.ReadLinkError || std.Io.File.SetPermissionsError;

/// How many symlinks `save` follows to the file it replaces (Linux's
/// MAXSYMLINKS); past it `SymLinkLoop`.
pub const max_links = 40;

/// Writes `pages` as `write` does, as the file at `path` (a file
/// dialog's, `Frame.exportPdf`), atomically, as GLib's
/// `g_file_replace`: the whole document first, then a temporary file
/// beside the file replaced, synced and renamed over it. A symlink at
/// `path` is followed (up to `max_links`) and the file it names
/// replaced, the link kept; one naming nothing is `FileNotFound`. On
/// Linux a link in a sticky, world-writable folder (/tmp) is followed
/// only when it is ours or the folder owner's (the kernel's
/// `protected_symlinks`), else `AccessDenied`, nothing written. The file
/// replaced keeps its permission bits (never setuid, setgid or sticky;
/// the group's only when the new file is in its group; the temporary
/// file made with them, so never more open meanwhile); one that isn't
/// ours, and a new one, get the default (0666 less the umask). Its
/// folder must be there.
// ponytail: the folder isn't synced after the rename (as
// `Settings.save`): a power cut right after may bring back the old file,
// never a torn one. The owner and group aren't kept (a file of another
// user's saved over becomes ours), nor extended attributes. Links are
// checked and followed by path, not through a folder fd held open (a
// folder swapped between the check and the rename isn't caught; a sticky
// folder's links can't be swapped by others); off Linux the mode's bits
// are kept without the owner checks.
pub fn save(io: std.Io, gpa: std.mem.Allocator, file_path: []const u8, pages: []const Page, glyphs: *GlyphCache, opts: Options) SaveError!void {
    var doc: std.Io.Writer.Allocating = .init(gpa);
    defer doc.deinit();
    write(gpa, &doc.writer, pages, glyphs, opts) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory, // an Allocating writer fails only for memory
        else => |e| e,
    };
    const cwd = std.Io.Dir.cwd();
    var bufs: [2][std.fs.max_path_bytes]u8 = undefined;
    var at = file_path;
    var mode: ?std.Io.File.Permissions = null;
    var old: ?Owner = null; // the file replaced, on Linux
    var links: usize = 0;
    while (true) {
        const st = cwd.statFile(io, at, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => if (links == 0) break else return error.FileNotFound, // a dangling link
            else => |e| return e,
        };
        if (st.kind != .sym_link) {
            if (is_linux) {
                // Another's file isn't copied from; a new one of ours gets
                // the default. Group bits off until the new file's group is
                // known.
                old = ownerOf(at);
                const o = old orelse break;
                if (o.uid == std.os.linux.geteuid()) mode = .fromMode(o.mode & 0o707);
            } else if (@hasDecl(std.Io.File.Permissions, "fromMode")) {
                mode = .fromMode(st.permissions.toMode() & 0o777);
            } else mode = st.permissions;
            break;
        }
        if (links == max_links) return error.SymLinkLoop;
        const dir = std.fs.path.dirname(at);
        if (is_linux) {
            const link = ownerOf(at) orelse return error.AccessDenied;
            const folder = folderOwner(dir orelse ".") orelse return error.AccessDenied;
            if (!followAllowed(folder.mode, folder.uid, link.uid, std.os.linux.geteuid())) return error.AccessDenied;
        }
        const into = &bufs[links % 2];
        var target: [std.fs.max_path_bytes]u8 = undefined;
        const to = target[0..try cwd.readLink(io, at, &target)];
        // A relative target is from the link's folder.
        at = if (std.fs.path.isAbsolute(to) or dir == null)
            into[0..(std.fmt.bufPrint(into, "{s}", .{to}) catch return error.NameTooLong).len]
        else
            std.fmt.bufPrint(into, "{s}/{s}", .{ dir.?, to }) catch return error.NameTooLong;
        links += 1;
    }
    var file = try cwd.createFileAtomic(io, at, .{ .replace = true, .permissions = mode orelse .default_file });
    defer file.deinit(io);
    if (is_linux) {
        if (mode != null) {
            const o = old.?;
            // Our group's bits only when the new file is in its group.
            const temp_gid = if (fdOwner(file.file.handle)) |t| t.gid else o.gid +% 1;
            mode = .fromMode(keptMode(o.mode, o.uid, o.gid, std.os.linux.geteuid(), temp_gid).?);
        }
    }
    if (mode) |m| try file.file.setPermissions(io, m); // the umask narrowed it
    try file.file.writeStreamingAll(io, doc.written());
    try file.file.sync(io);
    try file.replace(io);
}

const is_linux = @import("builtin").os.tag == .linux;

/// A file's owner, group and mode, as `statx` gives them.
const Owner = struct { uid: u32, gid: u32, mode: u32 };

/// `at`'s own (a link's, not what it names); null when it can't be read.
fn ownerOf(at: []const u8) ?Owner {
    return pathOwner(at, std.os.linux.AT.SYMLINK_NOFOLLOW);
}

fn pathOwner(at: []const u8, flags: u32) ?Owner {
    const linux = std.os.linux;
    var z: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (at.len >= z.len) return null;
    @memcpy(z[0..at.len], at);
    z[at.len] = 0;
    return statOwner(linux.AT.FDCWD, z[0..at.len :0], flags);
}

/// A folder's, through the links naming it: the folder itself is judged.
fn folderOwner(at: []const u8) ?Owner {
    return pathOwner(at, 0);
}

/// An open file's.
fn fdOwner(fd: std.os.linux.fd_t) ?Owner {
    return statOwner(fd, "", std.os.linux.AT.EMPTY_PATH);
}

fn statOwner(fd: std.os.linux.fd_t, at: [*:0]const u8, flags: u32) ?Owner {
    const linux = std.os.linux;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, at, flags, .{ .UID = true, .GID = true, .MODE = true }, &st)) != .SUCCESS) return null;
    return .{ .uid = st.uid, .gid = st.gid, .mode = st.mode };
}

/// Linux's `protected_symlinks` rule (fs.protected_symlinks = 1): a link
/// in a sticky, world-writable folder (/tmp) is followed only when its
/// owner is the follower or the folder's owner.
fn followAllowed(dir_mode: u32, dir_uid: u32, link_uid: u32, euid: u32) bool {
    if (dir_mode & 0o1002 != 0o1002) return true;
    return link_uid == euid or link_uid == dir_uid;
}

/// The mode a file saved over hands the new one: its permission bits
/// (never setuid, setgid or sticky), less the group's when the new file's
/// group isn't its; null (the default) when it isn't ours.
fn keptMode(mode: u32, file_uid: u32, file_gid: u32, euid: u32, temp_gid: u32) ?u32 {
    if (file_uid != euid) return null;
    return if (file_gid == temp_gid) mode & 0o777 else mode & 0o707;
}

/// A number as PDF writes it: finite, within ±10^7, to 1/10000.
const N = struct {
    v: f32,
    pub fn format(x: N, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const v: f64 = if (std.math.isFinite(x.v)) std.math.clamp(x.v, -1e7, 1e7) else 0;
        const i: i64 = @intFromFloat(@round(v * 10000));
        const mag = @abs(i);
        if (i < 0) try w.writeByte('-');
        try w.print("{d}", .{mag / 10000});
        var frac = mag % 10000;
        if (frac == 0) return;
        var digits: [4]u8 = undefined;
        var len: usize = 4;
        var k: usize = 4;
        while (k > 0) : (k -= 1) {
            digits[k - 1] = '0' + @as(u8, @intCast(frac % 10));
            frac /= 10;
        }
        while (digits[len - 1] == '0') len -= 1;
        try w.print(".{s}", .{digits[0..len]});
    }
};

fn num(v: f32) N {
    return .{ .v = v };
}

/// A font the pages use: its objects, numbered when first used, and its glyphs.
const UsedFont = struct {
    type0: u32,
    used: std.AutoArrayHashMapUnmanaged(u16, void) = .empty,
};

/// A group being written: its own content, put on its parent's at its end.
const Group = struct {
    bounds: Rect,
    clip: ?path.Path,
    opacity: u8,
    blend: DrawList.Blend,
    mask: DrawList.Mask,
    /// #954: what's inside drawn through it (`cm` before the form).
    transform: ?Transform = null,
    /// The mask's form, once its commands ended.
    mask_form: ?u32 = null,
    /// What the group draws (the mask's commands until `end_mask`).
    buf: std.ArrayList(u8) = .empty,
    clips: u32 = 0,
};

const Doc = struct {
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    glyphs: *GlyphCache,
    rasterizer: ?Rasterizer = null,
    /// Each object's body, object `i + 1` at `i`.
    objects: std.ArrayList([]const u8) = .empty,
    resources: u32 = 0,
    ext_g: std.ArrayList(u32) = .empty,
    xobjects: std.ArrayList(u32) = .empty,
    patterns: std.ArrayList(u32) = .empty,
    fonts: std.AutoArrayHashMapUnmanaged(u16, UsedFont) = .empty,
    /// Whether each font seen can be embedded (`embeddable`).
    checked: std.AutoHashMapUnmanaged(u16, bool) = .empty,
    /// Fallback image pixels the document may still hold.
    raster_left: usize = 0,
    alphas: std.AutoHashMapUnmanaged(u8, u32) = .empty,
    window: ?[]u8 = null,
    // The page being written.
    page_buf: std.ArrayList(u8) = .empty,
    page_clips: u32 = 0,
    groups: std.ArrayList(Group) = .empty,
    width: f32 = 0,
    height: f32 = 0,
    base: Transform = .identity,

    fn reserve(d: *Doc) error{OutOfMemory}!u32 {
        try d.objects.append(d.a, "null");
        return @intCast(d.objects.items.len);
    }

    fn add(d: *Doc, body: []const u8) error{OutOfMemory}!u32 {
        try d.objects.append(d.a, body);
        return @intCast(d.objects.items.len);
    }

    /// A stream object: `dict` (without its Length and Filter) over `data`, Flate-compressed.
    fn stream(d: *Doc, dict: []const u8, data: []const u8) error{OutOfMemory}!u32 {
        const z = try d.deflate(data);
        return d.add(try std.fmt.allocPrint(d.a, "<< {s} /Filter /FlateDecode /Length {d} >>\nstream\n{s}\nendstream", .{ dict, z.len, z }));
    }

    fn deflate(d: *Doc, data: []const u8) error{OutOfMemory}![]const u8 {
        const window = d.window orelse w: {
            d.window = try d.a.alloc(u8, std.compress.flate.max_window_len);
            break :w d.window.?;
        };
        var z: std.Io.Writer.Allocating = try .initCapacity(d.a, @max(64, data.len / 2));
        var c = std.compress.flate.Compress.init(&z.writer, window, .zlib, .default) catch return error.OutOfMemory;
        c.writer.writeAll(data) catch return error.OutOfMemory;
        c.finish() catch return error.OutOfMemory;
        return z.written();
    }

    fn buf(d: *Doc) *std.ArrayList(u8) {
        return if (d.groups.items.len > 0) &d.groups.items[d.groups.items.len - 1].buf else &d.page_buf;
    }

    fn clips(d: *Doc) *u32 {
        return if (d.groups.items.len > 0) &d.groups.items[d.groups.items.len - 1].clips else &d.page_clips;
    }

    fn emit(d: *Doc, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try d.buf().print(d.a, fmt, args);
    }

    fn page(d: *Doc, p: Page, ppp_in: f32) Error!u32 {
        const ppp = if (std.math.isFinite(ppp_in) and ppp_in > 0) std.math.clamp(ppp_in, 1e-3, 1e3) else 0.75;
        d.width = if (std.math.isFinite(p.width)) std.math.clamp(p.width, 1, max_side_pt / ppp) else 1;
        d.height = if (std.math.isFinite(p.height)) std.math.clamp(p.height, 1, max_side_pt / ppp) else 1;
        d.page_buf = .empty;
        d.page_clips = 0;
        d.groups.clearRetainingCapacity();
        // Pixels, y down, to points, y up.
        d.base = .{ .a = ppp, .d = -ppp, .f = d.height * ppp };
        try d.emit("{f} 0 0 {f} 0 {f} cm\n", .{ num(ppp), num(-ppp), num(d.height * ppp) });
        var i: usize = 0;
        while (i < p.commands.len) : (i += 1) i = try d.command(p.commands, i);
        while (d.groups.items.len > 0) try d.popGroup();
        while (d.page_clips > 0) : (d.page_clips -= 1) try d.emit("Q\n", .{});
        const contents = try d.stream("", d.page_buf.items);
        return d.add(try std.fmt.allocPrint(d.a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {f} {f}] /Resources {d} 0 R /Contents {d} 0 R >>", .{ num(d.width * ppp), num(d.height * ppp), d.resources, contents }));
    }

    /// Writes command `i`; the index of the last one it took.
    fn command(d: *Doc, cmds: []const Command, i: usize) Error!usize {
        switch (cmds[i]) {
            .rect => |r| {
                try d.fill(r.color);
                try d.roundRect(r.bounds, r.radius);
                try d.emit("f Q\n", .{});
            },
            .border => |b| {
                try d.fill(b.color);
                try d.roundRect(b.bounds, b.radius);
                const w = if (std.math.isFinite(b.width)) @max(0, b.width) else 0;
                const inner: Rect = .{ .x = b.bounds.x + w, .y = b.bounds.y + w, .w = b.bounds.w - 2 * w, .h = b.bounds.h - 2 * w };
                // Inside the outer corners as they fit, as the renderer.
                const outer = software.fitRadii(b.bounds, b.radius);
                if (inner.w > 0 and inner.h > 0) try d.roundRect(inner, .{
                    .top_left = @max(0, outer.top_left - w),
                    .top_right = @max(0, outer.top_right - w),
                    .bottom_right = @max(0, outer.bottom_right - w),
                    .bottom_left = @max(0, outer.bottom_left - w),
                });
                try d.emit("f* Q\n", .{});
            },
            .line => |l| {
                // No width draws nothing (PDF's 0 is a hairline).
                if (!(l.width > 0 and std.math.isFinite(l.width))) return i;
                try d.stroke(l.color);
                try d.emit("{f} w 0 J {f} {f} m {f} {f} l S Q\n", .{ num(l.width), num(l.from.x), num(l.from.y), num(l.to.x), num(l.to.y) });
            },
            .shadow => |s| {
                const g = @max(0, if (std.math.isFinite(s.blur)) s.blur else 0) * 1.5 + @max(0, if (std.math.isFinite(s.spread)) s.spread else 0) + 1;
                try d.raster(cmds[i .. i + 1], .{ .x = s.bounds.x - g, .y = s.bounds.y - g, .w = s.bounds.w + 2 * g, .h = s.bounds.h + 2 * g });
            },
            .image => |img| try d.image(img),
            .path => |p| try d.pathCmd(cmds, i, p),
            .glyph => |g| try d.glyph(cmds, i, g),
            .push_clip => |r| {
                try d.emit("q {f} {f} {f} {f} re W n\n", .{ num(r.x), num(r.y), num(r.w), num(r.h) });
                d.clips().* += 1;
            },
            .pop_clip => {
                const c = d.clips();
                if (c.* > 0) {
                    c.* -= 1;
                    try d.emit("Q\n", .{});
                }
            },
            .push_group => |g| {
                // #954: through a transform that can't be drawn through,
                // with those around it, nothing of it.
                if (g.transform) |t| {
                    const m = if (d.around()) |o| t.then(o) else t;
                    // Its own too, as the renderer: a stretch the groups
                    // around it undo isn't drawn there either.
                    if (!subtree.usable(t) or !subtree.usable(m)) return matchingPop(cmds, i);
                }
                // A stroke clipping (its coverage, which PDF's `W` can't
                // say) drawn as an image too.
                const stroked = if (g.clip) |c| c.stroke != null else false;
                if (g.filter.len > 0 or stroked) {
                    const end = matchingPop(cmds, i);
                    try d.raster(cmds[i .. end + 1], g.bounds);
                    return end;
                }
                try d.groups.append(d.a, .{ .bounds = g.bounds, .clip = g.clip, .opacity = g.opacity, .blend = g.blend, .mask = g.mask, .transform = g.transform });
            },
            .end_mask => if (d.groups.items.len > 0) {
                const g = &d.groups.items[d.groups.items.len - 1];
                if (g.mask != .none and g.mask_form == null) {
                    while (g.clips > 0) : (g.clips -= 1) try g.buf.appendSlice(d.a, "Q\n");
                    const inv = if (g.transform) |t| t.inverse() else null;
                    g.mask_form = try d.form(if (inv) |t| subtree.rectThrough(t, g.bounds) else g.bounds, g.buf.items, true);
                    g.buf = .empty;
                }
            },
            .pop_group => if (d.groups.items.len > 0) try d.popGroup(),
        }
        return i;
    }

    /// The open groups' transforms composed: from the current space to
    /// the page's; null when none turns it.
    fn around(d: *const Doc) ?Transform {
        var m: ?Transform = null;
        var k = d.groups.items.len;
        while (k > 0) {
            k -= 1;
            if (d.groups.items[k].transform) |o| m = if (m) |n| n.then(o) else o;
        }
        return m;
    }

    /// The pop_group matching the push_group at `i`, else the list's end.
    fn matchingPop(cmds: []const Command, i: usize) usize {
        var depth: usize = 0;
        var j = i;
        while (j < cmds.len) : (j += 1) switch (cmds[j]) {
            .push_group => depth += 1,
            .pop_group => {
                depth -= 1;
                if (depth == 0) break;
            },
            else => {},
        };
        return @min(j, cmds.len - 1);
    }

    fn popGroup(d: *Doc) Error!void {
        var g = d.groups.pop().?;
        while (g.clips > 0) : (g.clips -= 1) try g.buf.appendSlice(d.a, "Q\n");
        // Through a transform its form is in its own space: the bounds
        // (the enclosing space's) taken back through it.
        const inv = if (g.transform) |t| t.inverse() else null;
        const f = try d.form(if (inv) |t| subtree.rectThrough(t, g.bounds) else g.bounds, g.buf.items, false);
        var gs: std.ArrayList(u8) = .empty;
        try gs.print(d.a, "<< /Type /ExtGState /ca {f} /CA {f} /BM /{s}", .{ num(@as(f32, @floatFromInt(g.opacity)) / 255), num(@as(f32, @floatFromInt(g.opacity)) / 255), blendName(g.blend) });
        // A mask that never ended masks nothing.
        if (g.mask_form) |m| try gs.print(d.a, " /SMask << /Type /Mask /S /{s} /G {d} 0 R >>", .{ if (g.mask == .alpha) "Alpha" else "Luminosity", m });
        try gs.appendSlice(d.a, " >>");
        const state = try d.add(gs.items);
        try d.ext_g.append(d.a, state);
        try d.emit("q ", .{});
        if (g.clip) |c| {
            // An empty clip path clips everything, as zui draws it.
            if (c.segments.len == 0) try d.emit("0 0 0 0 re ", .{}) else try d.segments(c.segments, c.transform);
            try d.emit("{s} n ", .{if (c.rule == .even_odd) "W*" else "W"});
        }
        if (g.transform) |t| if (inv != null) {
            // Clipped to its bounds where they are, as the renderer
            // clips it: the form's box through a turn holds more.
            try d.emit("{f} {f} {f} {f} re W n ", .{ num(g.bounds.x), num(g.bounds.y), num(g.bounds.w), num(g.bounds.h) });
            try d.emit("{f} {f} {f} {f} {f} {f} cm ", .{ num(t.a), num(t.b), num(t.c), num(t.d), num(t.e), num(t.f) });
        };
        try d.emit("/R{d} gs /R{d} Do Q\n", .{ state, f });
    }

    /// A form XObject over `bounds` drawing `data`: a transparency group
    /// (with a color space, for a soft mask's).
    fn form(d: *Doc, bounds: Rect, data: []const u8, mask: bool) error{OutOfMemory}!u32 {
        const dict = try std.fmt.allocPrint(d.a, "/Type /XObject /Subtype /Form /BBox [{f} {f} {f} {f}] /Group << /S /Transparency /I true{s} >> /Resources {d} 0 R", .{ num(bounds.x), num(bounds.y), num(bounds.x + bounds.w), num(bounds.y + bounds.h), if (mask) " /CS /DeviceRGB" else "", d.resources });
        const f = try d.stream(dict, data);
        try d.xobjects.append(d.a, f);
        return f;
    }

    /// Opens a state filling with `c`.
    fn fill(d: *Doc, c: Color) error{OutOfMemory}!void {
        try d.emit("q ", .{});
        try d.alpha(c.a);
        try d.emit("{f} {f} {f} rg ", .{ ch(c.r), ch(c.g), ch(c.b) });
    }

    /// Opens a state stroking with `c`.
    fn stroke(d: *Doc, c: Color) error{OutOfMemory}!void {
        try d.emit("q ", .{});
        try d.alpha(c.a);
        try d.emit("{f} {f} {f} RG ", .{ ch(c.r), ch(c.g), ch(c.b) });
    }

    fn alpha(d: *Doc, a: u8) error{OutOfMemory}!void {
        if (a == 255) return;
        const e = try d.alphas.getOrPut(d.a, a);
        if (!e.found_existing) {
            const v = num(@as(f32, @floatFromInt(a)) / 255);
            e.value_ptr.* = try d.add(try std.fmt.allocPrint(d.a, "<< /Type /ExtGState /ca {f} /CA {f} >>", .{ v, v }));
            try d.ext_g.append(d.a, e.value_ptr.*);
        }
        try d.emit("/R{d} gs ", .{e.value_ptr.*});
    }

    /// A rectangle with rounded corners, shrunk together as CSS does.
    fn roundRect(d: *Doc, r: Rect, radii: DrawList.Radii) error{OutOfMemory}!void {
        if (radii.isZero()) return d.emit("{f} {f} {f} {f} re ", .{ num(r.x), num(r.y), num(r.w), num(r.h) });
        // As the software renderer fits them.
        const fit = software.fitRadii(r, radii);
        const tl = fit.top_left;
        const tr = fit.top_right;
        const br = fit.bottom_right;
        const bl = fit.bottom_left;
        const k = 1 - 0.5522848; // how far in from a corner its handles go
        const x0 = r.x;
        const y0 = r.y;
        const x1 = r.x + r.w;
        const y1 = r.y + r.h;
        try d.emit("{f} {f} m {f} {f} l ", .{ num(x0 + tl), num(y0), num(x1 - tr), num(y0) });
        try d.emit("{f} {f} {f} {f} {f} {f} c ", .{ num(x1 - tr * k), num(y0), num(x1), num(y0 + tr * k), num(x1), num(y0 + tr) });
        try d.emit("{f} {f} l {f} {f} {f} {f} {f} {f} c ", .{ num(x1), num(y1 - br), num(x1), num(y1 - br * k), num(x1 - br * k), num(y1), num(x1 - br), num(y1) });
        try d.emit("{f} {f} l {f} {f} {f} {f} {f} {f} c ", .{ num(x0 + bl), num(y1), num(x0 + bl * k), num(y1), num(x0), num(y1 - bl * k), num(x0), num(y1 - bl) });
        try d.emit("{f} {f} l {f} {f} {f} {f} {f} {f} c h ", .{ num(x0), num(y0 + tl), num(x0), num(y0 + tl * k), num(x0 + tl * k), num(y0), num(x0 + tl), num(y0) });
    }

    /// A path's segments through `t` (quadratics as cubics).
    fn segments(d: *Doc, segs: []const path.Segment, t: Transform) error{OutOfMemory}!void {
        var cur: path.Point = .{ .x = 0, .y = 0 };
        var start = cur;
        var open = false;
        for (segs) |s| switch (s) {
            .move => |p| {
                const q = t.apply(p);
                try d.emit("{f} {f} m ", .{ num(q.x), num(q.y) });
                cur = p;
                start = p;
                open = true;
            },
            .line => |p| {
                if (!open) try d.moveTo(t, cur);
                open = true;
                const q = t.apply(p);
                try d.emit("{f} {f} l ", .{ num(q.x), num(q.y) });
                cur = p;
            },
            .quad => |c| {
                if (!open) try d.moveTo(t, cur);
                open = true;
                const c1: path.Point = .{ .x = cur.x + 2.0 / 3.0 * (c.c.x - cur.x), .y = cur.y + 2.0 / 3.0 * (c.c.y - cur.y) };
                const c2: path.Point = .{ .x = c.to.x + 2.0 / 3.0 * (c.c.x - c.to.x), .y = c.to.y + 2.0 / 3.0 * (c.c.y - c.to.y) };
                try d.curve(t, c1, c2, c.to);
                cur = c.to;
            },
            .cubic => |c| {
                if (!open) try d.moveTo(t, cur);
                open = true;
                try d.curve(t, c.c1, c.c2, c.to);
                cur = c.to;
            },
            .close => if (open) {
                try d.emit("h ", .{});
                cur = start;
                open = false;
            },
        };
    }

    fn moveTo(d: *Doc, t: Transform, p: path.Point) error{OutOfMemory}!void {
        const q = t.apply(p);
        try d.emit("{f} {f} m ", .{ num(q.x), num(q.y) });
    }

    fn curve(d: *Doc, t: Transform, c1: path.Point, c2: path.Point, to: path.Point) error{OutOfMemory}!void {
        const a = t.apply(c1);
        const b = t.apply(c2);
        const c = t.apply(to);
        try d.emit("{f} {f} {f} {f} {f} {f} c ", .{ num(a.x), num(a.y), num(b.x), num(b.y), num(c.x), num(c.y) });
    }

    fn pathCmd(d: *Doc, cmds: []const Command, i: usize, p: path.Path) Error!void {
        if (p.segments.len == 0) return;
        // No width draws nothing (PDF's 0 is a hairline).
        if (p.stroke) |st| if (!(st.width > 0 and std.math.isFinite(st.width))) return;
        const op: []const u8 = if (p.stroke != null) "S" else if (p.rule == .even_odd) "f*" else "f";
        // A gradient with no length or circle, or through a transform
        // with no inverse: its last stop, as drawn (`path.paintAt`).
        const degenerate = switch (p.paint) {
            .linear => |l| !((l.to.x - l.from.x) * (l.to.x - l.from.x) + (l.to.y - l.from.y) * (l.to.y - l.from.y) > 0) or l.gradient.transform.inverse() == null,
            .radial => |r| !(r.radius > 0) or r.gradient.transform.inverse() == null,
            .solid, .conic => false,
        };
        if (degenerate) {
            var q = p;
            q.paint = .{ .solid = path.lastStop(switch (p.paint) {
                .linear => |l| l.gradient,
                .radial => |r| r.gradient,
                .solid, .conic => unreachable,
            }) };
            return d.pathCmd(cmds, i, q);
        }
        switch (p.paint) {
            .solid => |c| if (p.stroke != null) try d.stroke(c) else try d.fill(c),
            // #1156: PDF has no conic shading: drawn as an image.
            .conic => return d.raster(cmds[i .. i + 1], pathBounds(p)),
            .linear, .radial => {
                const g = switch (p.paint) {
                    .linear => |l| l.gradient,
                    .radial => |r| r.gradient,
                    .solid, .conic => unreachable,
                };
                if (g.stops.len == 0) return;
                const a = g.stops[0].color.a;
                var same = g.spread == .pad and g.space == .srgb; // #1150: OKLab drawn as an image
                for (g.stops) |s| same = same and s.color.a == a;
                if (!same) return d.raster(cmds[i .. i + 1], pathBounds(p));
                const pat = try d.pattern(p);
                try d.emit("q ", .{});
                try d.alpha(a);
                try d.emit("/Pattern {s} /R{d} {s} ", .{ if (p.stroke != null) "CS" else "cs", pat, if (p.stroke != null) "SCN" else "scn" });
            },
        }
        const t = p.transform;
        try d.emit("{f} {f} {f} {f} {f} {f} cm ", .{ num(t.a), num(t.b), num(t.c), num(t.d), num(t.e), num(t.f) });
        if (p.stroke) |s| {
            const joins = [_][]const u8{ "0", "1", "2" };
            const caps = [_][]const u8{ "0", "1", "2" };
            try d.emit("{f} w {s} j {s} J {f} M ", .{ num(s.width), joins[@backingInt(s.join)], caps[@backingInt(s.cap)], num(@max(1, s.miter_limit)) });
            var solid = true;
            for (s.dashes) |x| if (x > 0) {
                solid = false;
            };
            for (s.dashes) |x| if (x < 0 or !std.math.isFinite(x)) {
                solid = true;
            };
            if (!solid) {
                try d.emit("[", .{});
                for (s.dashes) |x| try d.emit("{f} ", .{num(x)});
                try d.emit("] {f} d ", .{num(s.dash_offset)});
            }
        }
        try d.segments(p.segments, .identity);
        try d.emit("{s} Q\n", .{op});
    }

    /// A shading pattern for a path's gradient, in the space of the
    /// stream it's drawn in.
    fn pattern(d: *Doc, p: path.Path) error{OutOfMemory}!u32 {
        var sh: std.ArrayList(u8) = .empty;
        const g = switch (p.paint) {
            .linear => |l| l: {
                try sh.print(d.a, "<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [{f} {f} {f} {f}]", .{ num(l.from.x), num(l.from.y), num(l.to.x), num(l.to.y) });
                break :l l.gradient;
            },
            .radial => |r| r: {
                // Pulled inside the circle, as `path.paintAt` does.
                var f = r.focus orelse r.center;
                const fd = @sqrt((f.x - r.center.x) * (f.x - r.center.x) + (f.y - r.center.y) * (f.y - r.center.y));
                if (fd >= r.radius and fd > 0) {
                    const k = 0.99 * r.radius / fd;
                    f = .{ .x = r.center.x + (f.x - r.center.x) * k, .y = r.center.y + (f.y - r.center.y) * k };
                }
                try sh.print(d.a, "<< /ShadingType 3 /ColorSpace /DeviceRGB /Coords [{f} {f} 0 {f} {f} {f}]", .{ num(f.x), num(f.y), num(r.center.x), num(r.center.y), num(@max(0, r.radius)) });
                break :r r.gradient;
            },
            .solid, .conic => unreachable,
        };
        try sh.appendSlice(d.a, " /Extend [true true] /Function ");
        // Stops ordered, from 0 to 1.
        var stops: std.ArrayList(path.Stop) = .empty;
        var last: f32 = 0;
        for (g.stops) |s| {
            const o = if (std.math.isFinite(s.offset)) std.math.clamp(s.offset, last, 1) else last;
            last = o;
            try stops.append(d.a, .{ .offset = o, .color = s.color });
        }
        if (stops.items[0].offset > 0) try stops.insert(d.a, 0, .{ .offset = 0, .color = stops.items[0].color });
        if (stops.items[stops.items.len - 1].offset < 1) try stops.append(d.a, .{ .offset = 1, .color = stops.items[stops.items.len - 1].color });
        const ss = stops.items;
        if (ss.len == 1) {
            try exponential(d.a, &sh, ss[0].color, ss[0].color);
        } else {
            try sh.appendSlice(d.a, "<< /FunctionType 3 /Domain [0 1] /Functions [");
            for (ss[0 .. ss.len - 1], ss[1..]) |s, e| try exponential(d.a, &sh, s.color, e.color);
            try sh.appendSlice(d.a, "] /Bounds [");
            for (ss[1 .. ss.len - 1]) |s| try sh.print(d.a, "{f} ", .{num(s.offset)});
            try sh.appendSlice(d.a, "] /Encode [");
            for (1..ss.len) |_| try sh.appendSlice(d.a, "0 1 ");
            try sh.appendSlice(d.a, "] >>");
        }
        try sh.appendSlice(d.a, " >>");
        var m = g.transform.then(p.transform);
        if (d.groups.items.len == 0) m = m.then(d.base);
        const pat = try d.add(try std.fmt.allocPrint(d.a, "<< /Type /Pattern /PatternType 2 /Shading {s} /Matrix [{f} {f} {f} {f} {f} {f}] >>", .{ sh.items, num(m.a), num(m.b), num(m.c), num(m.d), num(m.e), num(m.f) }));
        try d.patterns.append(d.a, pat);
        return pat;
    }

    fn image(d: *Doc, img: anytype) Error!void {
        const w = img.pixel_width;
        const h = img.pixel_height;
        if (w == 0 or h == 0 or w > 1 << 16 or h > 1 << 16 or w * h > img.pixels.len) return;
        const x = try d.imageObject(img.pixels, w, h, w, img.filter == .linear);
        const t: Transform = if (img.transform) |t| (Transform{ .d = -1, .f = 1 }).then(t) else .{ .a = img.bounds.w, .d = -img.bounds.h, .e = img.bounds.x, .f = img.bounds.y + img.bounds.h };
        try d.emit("q {f} {f} {f} {f} {f} {f} cm /R{d} Do Q\n", .{ num(t.a), num(t.b), num(t.c), num(t.d), num(t.e), num(t.f), x });
    }

    /// An image XObject of premultiplied ARGB pixels, its alpha a soft mask.
    fn imageObject(d: *Doc, pixels: []const u32, w: usize, h: usize, stride: usize, smooth: bool) error{OutOfMemory}!u32 {
        // Only the deflated bytes are kept.
        const rgb = try d.gpa.alloc(u8, w * h * 3);
        defer d.gpa.free(rgb);
        const al = try d.gpa.alloc(u8, w * h);
        defer d.gpa.free(al);
        var opaque_all = true;
        for (0..h) |y| for (0..w) |x| {
            const p = pixels[y * stride + x];
            const a: u32 = p >> 24;
            const k = y * w + x;
            al[k] = @intCast(a);
            opaque_all = opaque_all and a == 255;
            inline for (0..3) |c| {
                const v: u32 = (p >> @intCast(16 - 8 * c)) & 0xff;
                rgb[3 * k + c] = if (a == 0) 0 else @intCast(@min(255, (v * 255 + a / 2) / a));
            }
        };
        const interp = if (smooth) " /Interpolate true" else "";
        const mask = if (opaque_all) "" else try std.fmt.allocPrint(d.a, " /SMask {d} 0 R", .{try d.stream(try std.fmt.allocPrint(d.a, "/Type /XObject /Subtype /Image /Width {d} /Height {d} /ColorSpace /DeviceGray /BitsPerComponent 8{s}", .{ w, h, interp }), al)});
        const x = try d.stream(try std.fmt.allocPrint(d.a, "/Type /XObject /Subtype /Image /Width {d} /Height {d} /ColorSpace /DeviceRGB /BitsPerComponent 8{s}{s}", .{ w, h, interp, mask }), rgb);
        try d.xobjects.append(d.a, x);
        return x;
    }

    /// Draws `cmds` with the software renderer into an image over `area`
    /// (within the page), put there.
    fn raster(d: *Doc, cmds: []const Command, area: Rect) Error!void {
        if (!(std.math.isFinite(area.x) and std.math.isFinite(area.y) and std.math.isFinite(area.w) and std.math.isFinite(area.h))) return;
        // The page in the current space: inside groups through a
        // transform, the page taken back through it.
        const paper: Rect = .{ .x = 0, .y = 0, .w = d.width, .h = d.height };
        const sheet = if (d.around()) |m| (if (m.inverse()) |inv| subtree.rectThrough(inv, paper) else return) else paper;
        const x0 = @max(@floor(sheet.x), @floor(area.x));
        const y0 = @max(@floor(sheet.y), @floor(area.y));
        const x1 = @min(@ceil(sheet.x + sheet.w), @ceil(area.x + area.w));
        const y1 = @min(@ceil(sheet.y + sheet.h), @ceil(area.y + area.h));
        if (x1 <= x0 or y1 <= y0) return;
        if ((x1 - x0) * (y1 - y0) > max_raster_pixels) return;
        const w: usize = @intFromFloat(x1 - x0);
        const h: usize = @intFromFloat(y1 - y0);
        if (w * h > max_raster_pixels or w * h > d.raster_left) return;
        d.raster_left -= w * h;
        const moved = try d.gpa.alloc(Command, cmds.len);
        defer d.gpa.free(moved);
        for (moved, cmds) |*m, c| m.* = DrawList.translated(c, -x0, -y0);
        const px = try d.gpa.alloc(u32, w * h);
        defer d.gpa.free(px);
        @memset(px, 0);
        var b: Bitmap = .{ .pixels = px, .width = @intCast(w), .height = @intCast(h), .stride = w };
        if (d.rasterizer == null) d.rasterizer = try Rasterizer.init(d.gpa, 1, 1);
        software.render(d.gpa, moved, &b, &d.rasterizer.?, d.glyphs) catch |e| switch (e) {
            error.UnbalancedClip => {}, // what it drew stays
            else => return e,
        };
        const x = try d.imageObject(px, w, h, w, false);
        try d.emit("q {d} 0 0 {d} {f} {f} cm /R{d} Do Q\n", .{ w, -@as(i64, @intCast(h)), num(x0), num(y1), x });
    }

    fn glyph(d: *Doc, cmds: []const Command, i: usize, g: anytype) Error!void {
        const fonts = d.glyphs.fonts.items;
        if (g.font >= fonts.len) return;
        const f = &fonts[g.font];
        if (g.id >= f.num_glyphs) return;
        // Checked once a font: `subsetFits` reads every glyph's loca entry.
        const ok = d.checked.get(g.font) orelse ok: {
            const v = embeddable(f);
            try d.checked.put(d.a, g.font, v);
            break :ok v;
        };
        if (!ok) {
            // Where its outline reaches, synthetic styles too, as the
            // renderer damages it.
            const r = damage.bounds(cmds[i], fonts) orelse return;
            return d.raster(cmds[i .. i + 1], .{ .x = @floatFromInt(r.x0), .y = @floatFromInt(r.y0), .w = @floatFromInt(r.x1 - r.x0), .h = @floatFromInt(r.y1 - r.y0) });
        }
        const e = try d.fonts.getOrPut(d.a, g.font);
        if (!e.found_existing) e.value_ptr.* = .{ .type0 = try d.reserve() };
        try e.value_ptr.used.put(d.a, g.id, {});
        try d.fill(g.color);
        if (g.synthetic.bold) try d.emit("{f} {f} {f} RG 2 Tr {f} w ", .{ ch(g.color.r), ch(g.color.g), ch(g.color.b), num(g.size / 24) });
        // Glyph space is y up: flipped back on the page's y down.
        const slant: f32 = if (g.synthetic.italic) g.size * @tan(12.0 * std.math.pi / 180.0) else 0;
        try d.emit("BT /R{d} 1 Tf {f} 0 {f} {f} {f} {f} Tm <{X:0>4}> Tj ET Q\n", .{ e.value_ptr.type0, num(g.size), num(slant), num(-g.size), num(g.x), num(g.y), g.id });
    }

    fn resourceDict(d: *Doc) error{OutOfMemory}![]const u8 {
        var r: std.ArrayList(u8) = .empty;
        const kinds = [_]struct { []const u8, []const u32 }{ .{ "ExtGState", d.ext_g.items }, .{ "XObject", d.xobjects.items }, .{ "Pattern", d.patterns.items } };
        try r.appendSlice(d.a, "<<");
        for (kinds) |k| {
            if (k[1].len == 0) continue;
            try r.print(d.a, " /{s} <<", .{k[0]});
            for (k[1]) |o| try r.print(d.a, " /R{d} {d} 0 R", .{ o, o });
            try r.appendSlice(d.a, " >>");
        }
        if (d.fonts.count() > 0) {
            try r.appendSlice(d.a, " /Font <<");
            for (d.fonts.values()) |u| try r.print(d.a, " /R{d} {d} 0 R", .{ u.type0, u.type0 });
            try r.appendSlice(d.a, " >>");
        }
        try r.appendSlice(d.a, " >>");
        return r.items;
    }

    /// Each font used: Type0 over a CID font, its program and its ToUnicode map.
    fn finishFonts(d: *Doc) error{OutOfMemory}!void {
        for (d.fonts.keys(), d.fonts.values(), 0..) |id, *u, k| {
            const f = &d.glyphs.fonts.items[id];
            const upem: f32 = @floatFromInt(f.units_per_em);
            const em = 1000 / upem;
            var tag: [6]u8 = undefined;
            var v = k;
            for (&tag) |*c| {
                c.* = 'A' + @as(u8, @intCast(v % 26));
                v /= 26;
            }
            const name = try std.fmt.allocPrint(d.a, "{s}+ZuiFont{d}", .{ &tag, k });
            const truetype = trueType(f);
            // A subset that can't be made (`embeddable` checked it can)
            // leaves the font unembedded: viewers put one in its place.
            const program: ?u32 = if (truetype) p: {
                const bytes = try subset(d.a, f, u.used.keys()) orelse break :p null;
                break :p try d.stream(try std.fmt.allocPrint(d.a, "/Length1 {d}", .{bytes.len}), bytes);
            } else try d.stream("/Subtype /OpenType", f.data);
            const file = if (program) |o| try std.fmt.allocPrint(d.a, " /{s} {d} 0 R", .{ if (truetype) "FontFile2" else "FontFile3", o }) else "";
            const b = f.bbox;
            const fd = try d.add(try std.fmt.allocPrint(d.a, "<< /Type /FontDescriptor /FontName /{s} /Flags 4 /FontBBox [{f} {f} {f} {f}] /ItalicAngle 0 /Ascent {f} /Descent {f} /CapHeight {f} /StemV 80{s} >>", .{
                name,                                       num(@as(f32, @floatFromInt(b.x_min)) * em),    num(@as(f32, @floatFromInt(b.y_min)) * em),     num(@as(f32, @floatFromInt(b.x_max)) * em),
                num(@as(f32, @floatFromInt(b.y_max)) * em), num(@as(f32, @floatFromInt(f.ascender)) * em), num(@as(f32, @floatFromInt(f.descender)) * em), num(@as(f32, @floatFromInt(f.ascender)) * em),
                file,
            }));
            var widths: std.ArrayList(u8) = .empty;
            for (u.used.keys()) |gid| try widths.print(d.a, "{d} [{f}] ", .{ gid, num(@as(f32, @floatFromInt(f.hMetric(gid).advance)) * em) });
            const cid = try d.add(try std.fmt.allocPrint(d.a, "<< /Type /Font /Subtype /{s} /BaseFont /{s} /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor {d} 0 R /DW 0 /W [{s}]{s} >>", .{ if (truetype) "CIDFontType2" else "CIDFontType0", name, fd, widths.items, if (truetype) " /CIDToGIDMap /Identity" else "" }));
            const tu = try d.stream("", try toUnicode(d.a, f, u.used.keys()));
            d.objects.items[u.type0 - 1] = try std.fmt.allocPrint(d.a, "<< /Type /Font /Subtype /Type0 /BaseFont /{s} /Encoding /Identity-H /DescendantFonts [{d} 0 R] /ToUnicode {d} 0 R >>", .{ name, cid, tu });
        }
    }
};

fn ch(v: u8) N {
    return num(@as(f32, @floatFromInt(v)) / 255);
}

fn blendName(b: DrawList.Blend) []const u8 {
    return switch (b) {
        inline else => |t| comptime pascal: {
            const s = @tagName(t);
            var out: []const u8 = "";
            var up = true;
            for (s) |c| {
                if (c == '_') {
                    up = true;
                    continue;
                }
                out = out ++ &[_]u8{if (up) std.ascii.toUpper(c) else c};
                up = false;
            }
            break :pascal out;
        },
    };
}

fn exponential(a: std.mem.Allocator, out: *std.ArrayList(u8), c0: Color, c1: Color) error{OutOfMemory}!void {
    try out.print(a, "<< /FunctionType 2 /Domain [0 1] /C0 [{f} {f} {f}] /C1 [{f} {f} {f}] /N 1 >>", .{ ch(c0.r), ch(c0.g), ch(c0.b), ch(c1.r), ch(c1.g), ch(c1.b) });
}

/// Where a path may draw, in pixels: its points' box through its
/// transform, grown by its stroke.
fn pathBounds(p: path.Path) Rect {
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    // Where the pen is: a path not starting with a move draws from the
    // origin (`path.Flat.build`).
    var start: path.Point = .{ .x = 0, .y = 0 };
    var cur = start;
    for (p.segments) |s| {
        const from: ?path.Point = if (s == .move or s == .close) null else cur;
        const pts: [4]?path.Point = switch (s) {
            .move, .line => |q| .{ from, q, null, null },
            .quad => |q| .{ from, q.c, q.to, null },
            .cubic => |q| .{ from, q.c1, q.c2, q.to },
            .close => .{ null, null, null, null },
        };
        switch (s) {
            .move => |q| {
                start = q;
                cur = q;
            },
            .line => |q| cur = q,
            .quad => |q| cur = q.to,
            .cubic => |q| cur = q.to,
            .close => cur = start,
        }
        for (pts) |o| if (o) |q| {
            const t = p.transform.apply(q);
            x0 = @min(x0, t.x);
            y0 = @min(y0, t.y);
            x1 = @max(x1, t.x);
            y1 = @max(y1, t.y);
        };
    }
    if (x1 < x0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const t = p.transform;
    // The most it stretches a length: no more than its Frobenius norm.
    const stretch = @sqrt(t.a * t.a + t.b * t.b + t.c * t.c + t.d * t.d);
    const g = if (p.stroke) |s| s.width * stretch * @max(1, s.miter_limit) / 2 + 1 else 1;
    return .{ .x = x0 - g, .y = y0 - g, .w = x1 - x0 + 2 * g, .h = y1 - y0 + 2 * g };
}

/// Whether a font's outlines are TrueType's, what a subset is made of.
fn trueType(f: *const Font) bool {
    return f.tables.glyf != null and f.tables.loca != null;
}

/// Whether a font's glyphs can be written as text in it: a TrueType
/// face whose directory is found and whose glyphs don't overlap
/// (`subsetFits`), or a CFF font, not CID-keyed, outside a collection.
fn embeddable(f: *const Font) bool {
    if (f.varied or f.hasColor()) return false;
    if (trueType(f)) return tableDirectory(f) != null and subsetFits(f);
    // ponytail: a CID-keyed CFF font (a ROS) is drawn as images: its
    // codes would have to be the charset's CIDs, not glyph ids, with W,
    // ToUnicode and CIDSystemInfo keyed to match.
    const cff = f.cff orelse return false;
    return f.tables.cff != null and !cff.cid and !std.mem.startsWith(u8, f.data, "ttcf");
}

fn be16(b: []const u8, at: usize) ?u16 {
    if (at + 2 > b.len) return null;
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

fn be32(b: []const u8, at: usize) ?u32 {
    if (at + 4 > b.len) return null;
    return std.mem.readInt(u32, b[at..][0..4], .big);
}

/// The face's table records (16 bytes each), the parsed face's own
/// (`Font.directory`); null when the subset's tables aren't all there.
fn tableDirectory(f: *const Font) ?[]const u8 {
    const dir = f.directory;
    const data = f.data;
    const glyf = tableIn(data, dir, "glyf") orelse return null;
    const loca = tableIn(data, dir, "loca") orelse return null;
    if (glyf.ptr != (f.tables.glyf orelse return null).ptr or loca.ptr != (f.tables.loca orelse return null).ptr) return null;
    if ((tableIn(data, dir, "head") orelse return null).len < 54) return null;
    if (tableIn(data, dir, "hhea") == null or tableIn(data, dir, "maxp") == null) return null;
    return dir;
}

fn tableIn(data: []const u8, dir: []const u8, tag: *const [4]u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 16 <= dir.len) : (i += 16) {
        if (!std.mem.eql(u8, dir[i..][0..4], tag)) continue;
        const off = be32(dir, i + 8).?;
        const len = be32(dir, i + 12).?;
        if (@as(u64, off) + len > data.len) return null;
        return data[off..][0..len];
    }
    return null;
}

/// Glyph `g`'s bytes in glyf, empty when the font's loca is off.
fn glyphData(f: *const Font, g: u16) []const u8 {
    const loca = f.tables.loca orelse return &.{};
    const glyf = f.tables.glyf orelse return &.{};
    const at: usize = g;
    const s: usize, const e: usize = if (f.long_loca)
        .{ be32(loca, 4 * at) orelse return &.{}, be32(loca, 4 * at + 4) orelse return &.{} }
    else
        .{ @as(usize, be16(loca, 2 * at) orelse return &.{}) * 2, @as(usize, be16(loca, 2 * at + 2) orelse return &.{}) * 2 };
    if (s >= e or e > glyf.len) return &.{};
    return glyf[s..e];
}

/// Whether every glyph's bytes, padded, come to no more than glyf with
/// a glyph's padding each: true of any font whose glyphs don't overlap.
/// A subset is then never bigger than its font (its loca, a hostile
/// font's every entry at one big glyph, can't make it so).
fn subsetFits(f: *const Font) bool {
    const glyf = f.tables.glyf orelse return false;
    var total: u64 = 0;
    for (0..f.num_glyphs) |g| total += (glyphData(f, @intCast(g)).len + 3) / 4 * 4;
    return total <= glyf.len + 3 * @as(u64, f.num_glyphs) and total + f.data.len <= std.math.maxInt(u32);
}

/// A TrueType font holding only `used` glyphs (and glyph 0, and the
/// glyphs composites are made of), every glyph id kept: head, hhea,
/// maxp, hmtx and the hinting tables copied, glyf and loca (long) made
/// anew; null when the font has no such face or the subset's offsets
/// don't fit (`embeddable` checks they do).
fn subset(a: std.mem.Allocator, f: *const Font, used: []const u16) error{OutOfMemory}!?[]const u8 {
    const dir = tableDirectory(f) orelse return null;
    const keep = try a.alloc(bool, f.num_glyphs);
    @memset(keep, false);
    // Each glyph queued once, when first kept: at most num_glyphs.
    var todo: std.ArrayList(u16) = .empty;
    try queue(a, &todo, keep, 0);
    for (used) |g| try queue(a, &todo, keep, g);
    while (todo.pop()) |g| {
        const b = glyphData(f, g);
        if (b.len < 10 or (std.mem.readInt(i16, b[0..2], .big) >= 0)) continue;
        // A composite: its components, each once (`keep`), so bounded.
        var at: usize = 10;
        while (true) {
            const flags = be16(b, at) orelse break;
            const comp = be16(b, at + 2) orelse break;
            try queue(a, &todo, keep, comp);
            at += 4 + @as(usize, if (flags & 1 != 0) 4 else 2) + @as(usize, if (flags & 8 != 0) 2 else if (flags & 0x40 != 0) 4 else if (flags & 0x80 != 0) 8 else 0);
            if (flags & 0x20 == 0) break;
        }
    }
    var glyf: std.ArrayList(u8) = .empty;
    var loca: std.ArrayList(u8) = .empty;
    for (0..f.num_glyphs) |g| {
        try appendBe32(a, &loca, std.math.cast(u32, glyf.items.len) orelse return null);
        if (!keep[g]) continue;
        try glyf.appendSlice(a, glyphData(f, @intCast(g)));
        while (glyf.items.len % 4 != 0) try glyf.append(a, 0);
    }
    try appendBe32(a, &loca, std.math.cast(u32, glyf.items.len) orelse return null);
    const head = try a.dupe(u8, tableIn(f.data, dir, "head") orelse return null);
    if (head.len >= 54) {
        @memset(head[8..12], 0); // checkSumAdjustment, set below
        std.mem.writeInt(i16, head[50..52], 1, .big); // long loca
    }
    const Table = struct { tag: *const [4]u8, data: []const u8 };
    var tables: std.ArrayList(Table) = .empty;
    // Sorted by tag, as the directory must be.
    for ([_]*const [4]u8{ "cvt ", "fpgm", "glyf", "head", "hhea", "hmtx", "loca", "maxp", "prep" }) |tag| {
        const t: []const u8 = if (std.mem.eql(u8, tag, "glyf")) glyf.items else if (std.mem.eql(u8, tag, "loca")) loca.items else if (std.mem.eql(u8, tag, "head")) head else tableIn(f.data, dir, tag) orelse continue;
        try tables.append(a, .{ .tag = tag, .data = t });
    }
    const count: u16 = @intCast(tables.items.len);
    var out: std.ArrayList(u8) = .empty;
    var pow: u16 = 1;
    var log2: u16 = 0;
    while (pow * 2 <= count) : (log2 += 1) pow *= 2;
    try appendBe32(a, &out, 0x00010000);
    for ([_]u16{ count, pow * 16, log2, count * 16 - pow * 16 }) |v| try appendBe16(a, &out, v);
    var offset: u64 = 12 + 16 * @as(u64, count);
    for (tables.items) |t| {
        try out.appendSlice(a, t.tag);
        try appendBe32(a, &out, checksum(t.data));
        try appendBe32(a, &out, std.math.cast(u32, offset) orelse return null);
        try appendBe32(a, &out, std.math.cast(u32, t.data.len) orelse return null);
        offset += (t.data.len + 3) / 4 * 4;
    }
    var head_at: usize = 0;
    for (tables.items) |t| {
        if (t.data.ptr == head.ptr) head_at = out.items.len;
        try out.appendSlice(a, t.data);
        while (out.items.len % 4 != 0) try out.append(a, 0);
    }
    if (head.len >= 12) std.mem.writeInt(u32, out.items[head_at + 8 ..][0..4], 0xB1B0AFBA -% checksum(out.items), .big);
    return out.items;
}

fn queue(a: std.mem.Allocator, todo: *std.ArrayList(u16), keep: []bool, g: u16) error{OutOfMemory}!void {
    if (g >= keep.len or keep[g]) return;
    keep[g] = true;
    try todo.append(a, g);
}

fn checksum(b: []const u8) u32 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i < b.len) : (i += 4) {
        var word: [4]u8 = @splat(0);
        const k = @min(4, b.len - i);
        @memcpy(word[0..k], b[i..][0..k]);
        sum +%= std.mem.readInt(u32, &word, .big);
    }
    return sum;
}

fn appendBe16(a: std.mem.Allocator, out: *std.ArrayList(u8), v: u16) error{OutOfMemory}!void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .big);
    try out.appendSlice(a, &b);
}

fn appendBe32(a: std.mem.Allocator, out: *std.ArrayList(u8), v: u32) error{OutOfMemory}!void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .big);
    try out.appendSlice(a, &b);
}

/// A ToUnicode CMap for `used` glyphs: the first code point the font's
/// cmap maps to each.
fn toUnicode(a: std.mem.Allocator, f: *const Font, used: []const u16) error{OutOfMemory}![]const u8 {
    var map: std.AutoArrayHashMapUnmanaged(u16, u21) = .empty;
    var want: std.AutoHashMapUnmanaged(u16, void) = .empty;
    for (used) |g| if (g != 0) try want.put(a, g, {});
    var cp: u21 = 1;
    while (cp < 0x20000 and map.count() < want.count()) : (cp += 1) {
        if (cp >= 0xD800 and cp < 0xE000) continue;
        const g = f.glyphIndex(cp);
        if (g == 0 or !want.contains(g)) continue;
        const e = try map.getOrPut(a, g);
        if (!e.found_existing) e.value_ptr.* = cp;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n/CMapName /Adobe-Identity-UCS def\n/CMapType 2 def\n1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n");
    const keys = map.keys();
    var i: usize = 0;
    while (i < keys.len) : (i += 100) {
        const part = keys[i..@min(keys.len, i + 100)];
        try out.print(a, "{d} beginbfchar\n", .{part.len});
        for (part, map.values()[i..][0..part.len]) |g, c| {
            var units: [2]u16 = undefined;
            const len: usize = if (c < 0x10000) one: {
                units[0] = @intCast(c);
                break :one 1;
            } else two: {
                const v = c - 0x10000;
                units = .{ @intCast(0xD800 + (v >> 10)), @intCast(0xDC00 + (v & 0x3FF)) };
                break :two 2;
            };
            try out.print(a, "<{X:0>4}> <", .{g});
            for (units[0..len]) |u| try out.print(a, "{X:0>4}", .{u});
            try out.appendSlice(a, ">\n");
        }
        try out.appendSlice(a, "endbfchar\n");
    }
    try out.appendSlice(a, "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n");
    return out.items;
}

const testing = std.testing;
const pdf = @import("../media/pdf/pdf.zig");
const bundled = @import("../font/bundled.zig");
const inflate = @import("../media/inflate.zig");
const TestFont = @import("../font/test_font.zig").TestFont;

const Sink = struct {
    list: *std.ArrayList(Command),
    pub fn draw(s: Sink, c: Command) !void {
        try s.list.append(testing.allocator, c);
    }
};

/// `cmds` drawn by the software renderer on white, `w` × `h`.
fn rendered(cmds: []const Command, w: usize, h: usize, glyphs: *GlyphCache) ![]u32 {
    const px = try testing.allocator.alloc(u32, w * h);
    errdefer testing.allocator.free(px);
    @memset(px, 0xffffffff);
    var b: Bitmap = .{ .pixels = px, .width = @intCast(w), .height = @intCast(h), .stride = w };
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    try software.render(testing.allocator, cmds, &b, &r, glyphs);
    return px;
}

/// `cmds` written as a PDF page and read back by `zui.media.pdf`, drawn
/// as above; and the page's text.
fn roundTrip(cmds: []const Command, w: usize, h: usize, glyphs: *GlyphCache, text_out: ?*[]u8) ![]u32 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    try write(testing.allocator, &out.writer, &.{.{ .commands = cmds, .width = fw, .height = fh }}, glyphs, .{});
    var d = try pdf.Document.open(testing.allocator, out.written(), .{});
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    if (text_out) |t| t.* = try p.text(testing.allocator);
    var list: std.ArrayList(Command) = .empty;
    defer list.deinit(testing.allocator);
    try p.draw(.{ .x = 0, .y = 0, .w = fw, .h = fh }, Sink{ .list = &list });
    return rendered(list.items, w, h, glyphs);
}

/// How dark `px` are, all told (green channel).
fn ink(px: []const u32) u64 {
    var sum: u64 = 0;
    for (px) |p| sum += 255 - ((p >> 8) & 0xff);
    return sum;
}

/// How many pixels differ by more than `tol` in a channel.
fn differing(a: []const u32, b: []const u32, tol: u8) usize {
    var count: usize = 0;
    for (a, b) |x, y| {
        inline for (0..4) |c| {
            const u: i32 = @intCast((x >> (8 * c)) & 0xff);
            const v: i32 = @intCast((y >> (8 * c)) & 0xff);
            if (@abs(u - v) > tol) {
                count += 1;
                break;
            }
        }
    }
    return count;
}

fn expectRoundTrip(cmds: []const Command, w: usize, h: usize, glyphs: *GlyphCache, tol: u8, max_off: usize) !void {
    const want = try rendered(cmds, w, h, glyphs);
    defer testing.allocator.free(want);
    const got = try roundTrip(cmds, w, h, glyphs, null);
    defer testing.allocator.free(got);
    const off = differing(want, got, tol);
    if (off > max_off) {
        std.debug.print("{d} of {d} pixels differ by more than {d}\n", .{ off, w * h, tol });
        return error.TestExpectedEqual;
    }
}

test "shapes round-trip through zui's PDF reader as the software renderer draws them" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const circle = [_]path.Segment{
        .{ .move = .{ .x = 70, .y = 10 } },                                                                       .{ .cubic = .{ .c1 = .{ .x = 81, .y = 10 }, .c2 = .{ .x = 90, .y = 19 }, .to = .{ .x = 90, .y = 30 } } },
        .{ .cubic = .{ .c1 = .{ .x = 90, .y = 41 }, .c2 = .{ .x = 81, .y = 50 }, .to = .{ .x = 70, .y = 50 } } }, .{ .cubic = .{ .c1 = .{ .x = 59, .y = 50 }, .c2 = .{ .x = 50, .y = 41 }, .to = .{ .x = 50, .y = 30 } } },
        .{ .quad = .{ .c = .{ .x = 50, .y = 10 }, .to = .{ .x = 70, .y = 10 } } },                                .close,
    };
    const stops = [_]path.Stop{ .{ .offset = 0, .color = .hex(0xff0000) }, .{ .offset = 0.5, .color = .hex(0x00ff00) }, .{ .offset = 1, .color = .hex(0x0000ff) } };
    const zig = [_]path.Segment{ .{ .move = .{ .x = 5, .y = 75 } }, .{ .line = .{ .x = 25, .y = 60 } }, .{ .line = .{ .x = 45, .y = 75 } } };
    const cmds = [_]Command{
        .{ .rect = .{ .bounds = .{ .x = 4, .y = 4, .w = 40, .h = 24 }, .color = .hex(0x3366cc), .radius = .all(6) } },
        .{ .border = .{ .bounds = .{ .x = 4, .y = 32, .w = 40, .h = 20 }, .color = .hexa(0x22aa44c0), .width = 3, .radius = .{ .top_left = 8 } } },
        .{ .line = .{ .from = .{ .x = 50, .y = 56 }, .to = .{ .x = 95, .y = 56 }, .width = 2, .color = .hex(0x000000) } },
        .{ .path = .{ .segments = &circle, .paint = .{ .linear = .{ .from = .{ .x = 50, .y = 0 }, .to = .{ .x = 90, .y = 0 }, .gradient = .{ .stops = &stops } } } } },
        .{ .path = .{ .segments = &zig, .paint = .{ .solid = .hex(0x884400) }, .stroke = .{ .width = 3, .join = .round, .cap = .round } } },
        .{ .push_clip = .{ .x = 50, .y = 60, .w = 20, .h = 30 } },
        .{ .path = .{ .segments = &circle, .paint = .{ .radial = .{ .center = .{ .x = 70, .y = 30 }, .radius = 20, .gradient = .{ .stops = &stops } } }, .transform = .translation(0, 45) } },
        .pop_clip,
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .clip = .{ .segments = &circle, .paint = .{ .solid = .hex(0) }, .transform = .translation(-20, 40) }, .opacity = 128 } },
        .{ .rect = .{ .bounds = .{ .x = 20, .y = 50, .w = 60, .h = 40 }, .color = .hex(0xcc00cc) } },
        .pop_group,
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .blend = .multiply } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 80, .w = 100, .h = 18 }, .color = .hex(0x40ffff) } },
        .pop_group,
    };
    try expectRoundTrip(&cmds, 100, 100, &glyphs, 24, 150);
}

test "#920 review: a stroke's bounds hold it however its transform stretches it" {
    const line = [_]path.Segment{ .{ .move = .{ .x = 10, .y = 100 } }, .{ .line = .{ .x = 10, .y = 500 } } };
    const b = pathBounds(.{ .segments = &line, .paint = .{ .solid = .hex(0) }, .stroke = .{ .width = 10 }, .transform = .{ .a = 10, .b = 0, .c = 0, .d = 0.1, .e = 50, .f = 50 } });
    try testing.expect(b.x <= 100 and b.x + b.w >= 200);
}

test "#920 review: a border's inner corners from its fitted outer ones" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    try expectRoundTrip(&.{.{ .border = .{ .bounds = .{ .x = 10, .y = 10, .w = 80, .h = 80 }, .color = .hex(0x000000), .width = 10, .radius = .{ .top_left = 120, .top_right = 40 } } }}, 100, 100, &glyphs, 24, 100); // 60 off as for radii given fitted: big arcs; 179 unfitted
}

test "#920 review: a stroke of no width draws nothing, a line's too" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const zig = [_]path.Segment{ .{ .move = .{ .x = 5, .y = 75 } }, .{ .line = .{ .x = 25, .y = 60 } }, .{ .line = .{ .x = 45, .y = 75 } } };
    const doc = try writeOne(&.{
        .{ .path = .{ .segments = &zig, .paint = .{ .solid = .hex(0) }, .stroke = .{ .width = 0 } } },
        .{ .line = .{ .from = .{ .x = 0, .y = 5 }, .to = .{ .x = 50, .y = 5 }, .width = 0, .color = .hex(0) } },
    }, &glyphs, .{});
    defer testing.allocator.free(doc);
    const content = try contentOf(doc);
    defer testing.allocator.free(content);
    try testing.expect(std.mem.indexOf(u8, content, " S") == null);
}

test "#920 review: a group clipped by a stroke is clipped to the stroke's strip" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const across = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 50 } }, .{ .line = .{ .x = 100, .y = 50 } } };
    try expectRoundTrip(&.{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .clip = .{ .segments = &across, .paint = .{ .solid = .hex(0) }, .stroke = .{ .width = 10 } } } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .color = .hex(0xcc00cc) } },
        .pop_group,
    }, 100, 100, &glyphs, 24, 150);
}

test "#920 review: groups are isolated, as the renderer's layers start transparent" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const doc = try writeOne(&.{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .opacity = 128 } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .color = .hex(0) } },
        .pop_group,
    }, &glyphs, .{});
    defer testing.allocator.free(doc);
    try testing.expect(std.mem.indexOf(u8, doc, "/S /Transparency /I true") != null);
}

test "#920 review: degenerate gradients fill with their last stop; a radial focus outside its circle is pulled in" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const stops = [_]path.Stop{ .{ .offset = 0, .color = .hex(0xff0000) }, .{ .offset = 1, .color = .hex(0x0000ff) } };
    const box = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 100, .y = 0 } }, .{ .line = .{ .x = 100, .y = 50 } }, .{ .line = .{ .x = 0, .y = 50 } }, .close };
    const low = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 50 } }, .{ .line = .{ .x = 100, .y = 50 } }, .{ .line = .{ .x = 100, .y = 100 } }, .{ .line = .{ .x = 0, .y = 100 } }, .close };
    try expectRoundTrip(&.{
        .{ .path = .{ .segments = &box, .paint = .{ .linear = .{ .from = .{ .x = 50, .y = 25 }, .to = .{ .x = 50, .y = 25 }, .gradient = .{ .stops = &stops } } } } },
        .{ .path = .{ .segments = &low, .paint = .{ .radial = .{ .center = .{ .x = 50, .y = 75 }, .radius = 0, .gradient = .{ .stops = &stops } } } } },
    }, 100, 100, &glyphs, 24, 40);
    try expectRoundTrip(&.{
        .{ .path = .{ .segments = &box, .paint = .{ .radial = .{ .center = .{ .x = 50, .y = 25 }, .radius = 20, .focus = .{ .x = 90, .y = 25 }, .gradient = .{ .stops = &stops } } } } },
    }, 100, 100, &glyphs, 24, 150); // Written: no shading for the degenerate ones, the focus inside.
    const doc = try writeOne(&.{
        .{ .path = .{ .segments = &box, .paint = .{ .linear = .{ .from = .{ .x = 50, .y = 25 }, .to = .{ .x = 50, .y = 25 }, .gradient = .{ .stops = &stops } } } } },
        .{ .path = .{ .segments = &low, .paint = .{ .radial = .{ .center = .{ .x = 50, .y = 75 }, .radius = 0, .gradient = .{ .stops = &stops } } } } },
    }, &glyphs, .{});
    defer testing.allocator.free(doc);
    try testing.expect(std.mem.indexOf(u8, doc, "/ShadingType") == null);
    const focus = try writeOne(&.{
        .{ .path = .{ .segments = &box, .paint = .{ .radial = .{ .center = .{ .x = 50, .y = 25 }, .radius = 20, .focus = .{ .x = 90, .y = 25 }, .gradient = .{ .stops = &stops } } } } },
    }, &glyphs, .{});
    defer testing.allocator.free(focus);
    try testing.expect(std.mem.indexOf(u8, focus, "/Coords [90 ") == null);
}

test "#920 review: a gradient through a transform with no inverse fills with its last stop, as drawn" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const stops = [_]path.Stop{ .{ .offset = 0, .color = .hex(0xff0000) }, .{ .offset = 1, .color = .hex(0x0000ff) } };
    const box = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 100, .y = 0 } }, .{ .line = .{ .x = 100, .y = 50 } }, .{ .line = .{ .x = 0, .y = 50 } }, .close };
    const flat: Transform = .{ .a = 0, .b = 0, .c = 0, .d = 1, .e = 0, .f = 0 };
    const doc = try writeOne(&.{
        .{ .path = .{ .segments = &box, .paint = .{ .linear = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 100, .y = 0 }, .gradient = .{ .stops = &stops, .transform = flat } } } } },
        .{ .path = .{ .segments = &box, .paint = .{ .radial = .{ .center = .{ .x = 50, .y = 25 }, .radius = 20, .gradient = .{ .stops = &stops, .transform = flat } } } } },
    }, &glyphs, .{});
    defer testing.allocator.free(doc);
    try testing.expect(std.mem.indexOf(u8, doc, "/ShadingType") == null);
}

test "#920 review: a fallback's bounds hold a path's implicit start, the origin" {
    const tri = [_]path.Segment{ .{ .line = .{ .x = 80, .y = 0 } }, .{ .line = .{ .x = 80, .y = 80 } }, .close };
    const b = pathBounds(.{ .segments = &tri, .paint = .{ .solid = .hex(0) } });
    try testing.expect(b.x <= 0 and b.x + b.w >= 80 and b.y <= 0 and b.y + b.h >= 80);
}

test "images round-trip: alpha as a soft mask, scaled, turned through a transform (the reader draws them smooth)" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var px: [16]u32 = undefined;
    for (&px, 0..) |*p, i| p.* = Bitmap.pack(Color.hexa(@as(u32, @intCast(i * 0x0f0a05)) << 8 | @as(u32, if (i % 3 == 0) 0x80 else 0xff)));
    const cmds = [_]Command{
        .{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 40, .h = 40 }, .pixel_width = 4, .pixel_height = 4, .pixels = &px } },
        .{ .image = .{ .bounds = .{ .x = 44, .y = 0, .w = 40, .h = 40 }, .pixel_width = 4, .pixel_height = 4, .pixels = &px, .transform = .{ .a = 0, .b = 40, .c = -40, .d = 0, .e = 84, .f = 0 } } },
    };
    try expectRoundTrip(&cmds, 90, 90, &glyphs, 8, 90);
}

test "masks, shadows and filters: a soft mask, the rest drawn as images in place" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const blur = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 2, .y = 2 } } }};
    const stops = [_]path.Stop{ .{ .offset = 0, .color = .hexa(0xff000000) }, .{ .offset = 1, .color = .hex(0x0000ff) } };
    const sq = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 70 } }, .{ .line = .{ .x = 60, .y = 70 } }, .{ .line = .{ .x = 60, .y = 90 } }, .{ .line = .{ .x = 0, .y = 90 } }, .close };
    const cmds = [_]Command{
        .{ .shadow = .{ .bounds = .{ .x = 10, .y = 10, .w = 30, .h = 20 }, .color = .hexa(0x00000080), .blur = 6, .radius = .all(4) } },
        .{ .push_group = .{ .bounds = .{ .x = 50, .y = 0, .w = 50, .h = 60 }, .mask = .luminance } },
        .{ .rect = .{ .bounds = .{ .x = 50, .y = 0, .w = 25, .h = 60 }, .color = .hex(0xffffff) } },
        .{ .rect = .{ .bounds = .{ .x = 75, .y = 0, .w = 25, .h = 60 }, .color = .hex(0x404040) } },
        .end_mask,
        .{ .rect = .{ .bounds = .{ .x = 50, .y = 0, .w = 50, .h = 60 }, .color = .hex(0xcc2200) } },
        .pop_group,
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 40, .w = 50, .h = 30 }, .filter = &blur } },
        .{ .rect = .{ .bounds = .{ .x = 10, .y = 50, .w = 30, .h = 10 }, .color = .hex(0x008800) } },
        .pop_group,
        // A gradient that fades: drawn as an image.
        .{ .path = .{ .segments = &sq, .paint = .{ .linear = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 60, .y = 0 }, .gradient = .{ .stops = &stops } } } } },
    };
    try expectRoundTrip(&cmds, 100, 100, &glyphs, 24, 150);
}

/// Glyph commands for `s` in `font` (one glyph a byte), from `x`.
fn glyphRun(out: []Command, glyphs: *GlyphCache, font: u16, s: []const u8, x0: f32, y: f32, size: f32, style: DrawList.FontStyle) []Command {
    const f = &glyphs.fonts.items[font];
    var x = x0;
    for (s, 0..) |c, i| {
        const g = f.glyphIndex(c);
        out[i] = .{ .glyph = .{ .font = font, .id = g, .size = size, .x = x, .y = y, .color = .hex(0x101010), .synthetic = style } };
        x += @as(f32, @floatFromInt(f.hMetric(g).advance)) * size / @as(f32, @floatFromInt(f.units_per_em));
    }
    return out[0..s.len];
}

test "text: drawn in an embedded subset of its font, and read back as text" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 22);
    defer glyphs.deinit();
    const sans = try glyphs.addFont(try Font.parse(bundled.sans));
    const mono = try glyphs.addFont(try Font.parse(bundled.mono));
    var buf: [64]Command = undefined;
    var cmds: std.ArrayList(Command) = .empty;
    defer cmds.deinit(testing.allocator);
    try cmds.append(testing.allocator, .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 200, .h = 60 }, .color = .hex(0xffffff) } });
    try cmds.appendSlice(testing.allocator, glyphRun(&buf, &glyphs, sans, "Hello, zui!", 4, 20, 16, .{}));
    try cmds.appendSlice(testing.allocator, glyphRun(&buf, &glyphs, mono, "fn x()", 4, 44, 14, .{}));
    const want = try rendered(cmds.items, 200, 60, &glyphs);
    defer testing.allocator.free(want);
    var text: []u8 = &.{};
    defer testing.allocator.free(text);
    const got = try roundTrip(cmds.items, 200, 60, &glyphs, &text);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("Hello, zui!\nfn x()", text);
    // The reader draws glyphs as paths: unhinted, without the glyph
    // cache's contrast, so lighter. Each in its place: a loose match.
    try testing.expect(differing(want, got, 160) < 20);
    try testing.expect(ink(got) * 3 > ink(want));

    // The subset is far smaller than the fonts.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(testing.allocator, &out.writer, &.{.{ .commands = cmds.items, .width = 200, .height = 60 }}, &glyphs, .{});
    try testing.expect(out.written().len < (bundled.sans.len + bundled.mono.len) / 20);
    try testing.expect(std.mem.indexOf(u8, out.written(), "/FontFile2") != null);
}

test "a subset keeps every glyph id, the used ones' outlines and composites' parts, and nothing else" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try Font.parse(bundled.sans);
    const a_ = f.glyphIndex('a');
    const s = (try subset(arena.allocator(), &f, &.{a_})).?;
    const sub = try Font.parse(s);
    try testing.expectEqual(f.num_glyphs, sub.num_glyphs);
    try testing.expect(glyphData(&sub, a_).len > 0);
    try testing.expectEqualSlices(u8, glyphData(&f, a_), glyphData(&sub, a_)[0..glyphData(&f, a_).len]);
    try testing.expectEqual(0, glyphData(&sub, f.glyphIndex('b')).len);
    // A composite's components come along.
    var composite: ?u16 = null;
    for (1..f.num_glyphs) |g| {
        const b = glyphData(&f, @intCast(g));
        if (b.len >= 14 and std.mem.readInt(i16, b[0..2], .big) < 0) {
            composite = @intCast(g);
            break;
        }
    }
    const c = composite.?;
    const comp = be16(glyphData(&f, c), 12).?;
    const s2 = (try subset(arena.allocator(), &f, &.{c})).?;
    const sub2 = try Font.parse(s2);
    try testing.expect(glyphData(&sub2, comp).len > 0);
    // The whole file's checksum is what head says it is.
    try testing.expectEqual(0xB1B0AFBA, checksum(s2));
}

test "pages sized in points; synthetic styles; hostile commands written as a document that opens" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const sans = try glyphs.addFont(try Font.parse(bundled.sans));
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const bad = [_]Command{
        .{ .rect = .{ .bounds = .{ .x = nan, .y = inf, .w = -inf, .h = 1e30 }, .color = .hex(0) } },
        .{ .glyph = .{ .font = sans, .id = 40, .size = nan, .x = inf, .y = 0, .color = .hex(0), .synthetic = .{ .bold = true, .italic = true } } },
        .{ .glyph = .{ .font = 99, .id = 1, .size = 12, .x = 0, .y = 0, .color = .hex(0) } },
        .{ .glyph = .{ .font = sans, .id = 65535, .size = 12, .x = 0, .y = 0, .color = .hex(0) } },
        .{ .line = .{ .from = .{ .x = nan, .y = 0 }, .to = .{ .x = 1, .y = 1 }, .width = nan, .color = .hex(0) } },
        .{ .shadow = .{ .bounds = .{ .x = nan, .y = 0, .w = 1, .h = 1 }, .color = .hex(0), .blur = inf } },
        // Too few pixels for its size: left out.
        .{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 40, .h = 40 }, .pixel_width = 5, .pixel_height = 4, .pixels = &.{ 0, 0 } } },
        .{ .path = .{ .segments = &.{}, .paint = .{ .linear = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 1, .y = 0 }, .gradient = .{ .stops = &.{} } } } } },
        .{ .path = .{ .segments = &.{ .close, .{ .line = .{ .x = 3, .y = 3 } } }, .paint = .{ .solid = .hex(0) }, .stroke = .{ .dashes = &.{ 1, -2 } } } },
        .pop_clip,
        .pop_group,
        .end_mask,
        .{ .push_clip = .{ .x = 0, .y = 0, .w = 5, .h = 5 } },
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 5, .h = 5 }, .mask = .alpha } },
        .{ .push_clip = .{ .x = 0, .y = 0, .w = 5, .h = 5 } },
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(testing.allocator, &out.writer, &.{
        .{ .commands = &bad, .width = 200, .height = 100 },
        .{ .commands = &.{}, .width = nan, .height = 1e9 },
    }, &glyphs, .{});
    var d = try pdf.Document.open(testing.allocator, out.written(), .{});
    defer d.deinit();
    try testing.expectEqual(2, d.pageCount());
    try testing.expectEqual(pdf.Size{ .w = 150, .h = 75 }, d.pageSize(0));
    try testing.expectEqual(pdf.Size{ .w = 0.75, .h = 14400 }, d.pageSize(1));
    for (0..2) |i| {
        var p = try d.page(testing.allocator, i);
        p.deinit();
    }
    try testing.expect(std.mem.indexOf(u8, out.written(), "nan") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "inf") == null);
}

/// Where `tag`'s record is in a font's (not a collection's) directory.
fn recordOf(data: []const u8, tag: *const [4]u8) usize {
    const count = be16(data, 4).?;
    for (0..count) |i| {
        if (std.mem.eql(u8, data[12 + 16 * i ..][0..4], tag)) return 12 + 16 * i;
    }
    unreachable;
}

/// A page of glyphs `ids` in `font`, written; the caller frees it.
fn writeGlyphs(glyphs: *GlyphCache, font: u16, ids: []const u16) ![]u8 {
    var cmds: std.ArrayList(Command) = .empty;
    defer cmds.deinit(testing.allocator);
    for (ids, 0..) |id, i| try cmds.append(testing.allocator, .{ .glyph = .{ .font = font, .id = id, .size = 12, .x = @floatFromInt(4 + 8 * (i % 20)), .y = @floatFromInt(14 + 14 * (i / 20)), .color = .hex(0) } });
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try write(testing.allocator, &out.writer, &.{.{ .commands = cmds.items, .width = 200, .height = 100 }}, glyphs, .{});
    var d = try pdf.Document.open(testing.allocator, out.written(), .{});
    d.deinit();
    return out.toOwnedSlice();
}

test "#920 review: a glyph drawn as an image is drawn whole, however far its ink reaches from its pen" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 22);
    defer glyphs.deinit();
    // COLR makes it no font to embed; glyph 3's square moved 3 em right.
    const colr = try @import("../font/test_font.zig").colrTable(testing.allocator, &.{.{ .glyph = 7, .layers = &.{.{ .glyph = 1, .palette = 0 }} }});
    defer testing.allocator.free(colr);
    var t: TestFont = .{ .extra = &.{.{ .tag = "COLR", .data = colr }} };
    defer t.deinit();
    const bytes = try t.build(false);
    const at = std.mem.indexOf(u8, bytes, &.{ 0, 0x23, 0, 1, 0, 100, 0, 50 }).?;
    std.mem.writeInt(i16, bytes[at + 4 ..][0..2], 3000, .big);
    for ([_]i16{ 0, 0, 3100, 150 }, 0..) |v, k| std.mem.writeInt(i16, bytes[at - 8 + 2 * k ..][0..2], v, .big); // its box, as a real font's says
    const f = try glyphs.addFont(try Font.parse(bytes));
    try expectRoundTrip(&.{.{ .glyph = .{ .font = f, .id = 3, .size = 20, .x = 10, .y = 50, .color = .hex(0) } }}, 100, 100, &glyphs, 24, 0);
}

test "a font with glyf and a CFF table but no loca is not taken for TrueType" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 22);
    defer glyphs.deinit();
    var t: TestFont = .{ .cff = true, .extra = &.{.{ .tag = "glyf", .data = "glyf data" }} };
    defer t.deinit();
    const f = try glyphs.addFont(try Font.parse(try t.build(false)));
    const cff = try writeGlyphs(&glyphs, f, &.{1});
    defer testing.allocator.free(cff);
    try testing.expect(std.mem.indexOf(u8, cff, "/FontFile3") != null);

    const a_ = (try Font.parse(bundled.sans)).glyphIndex('a');
    const no_loca = try testing.allocator.dupe(u8, bundled.sans);
    defer testing.allocator.free(no_loca);
    @memcpy(no_loca[recordOf(no_loca, "loca")..][0..4], "CFF ");
    const f1 = try glyphs.addFont(try Font.parse(no_loca));
    const one = try writeGlyphs(&glyphs, f1, &.{a_});
    defer testing.allocator.free(one);
    try testing.expect(std.mem.indexOf(u8, one, "/FontFile2") == null);
}

test "in a collection, a decoy face holding another's glyf, hmtx and loca but no head is not the face embedded" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 22);
    defer glyphs.deinit();
    const a_ = (try Font.parse(bundled.sans)).glyphIndex('a');
    const shift = 12 + 8 + 12 + 3 * 16;
    const ttc = try testing.allocator.alloc(u8, shift + bundled.sans.len);
    defer testing.allocator.free(ttc);
    @memset(ttc[0..shift], 0);
    @memcpy(ttc[shift..], bundled.sans);
    @memcpy(ttc[0..4], "ttcf");
    std.mem.writeInt(u32, ttc[4..8], 0x00010000, .big);
    std.mem.writeInt(u32, ttc[8..12], 2, .big);
    std.mem.writeInt(u32, ttc[12..16], 20, .big);
    std.mem.writeInt(u32, ttc[16..20], shift, .big);
    std.mem.writeInt(u32, ttc[20..24], 0x00010000, .big);
    std.mem.writeInt(u16, ttc[24..26], 3, .big);
    const count = be16(bundled.sans, 4).?;
    for (0..count) |i| {
        const at = shift + 12 + 16 * i + 8;
        std.mem.writeInt(u32, ttc[at..][0..4], be32(ttc, at).? + shift, .big);
    }
    for ([_]*const [4]u8{ "glyf", "hmtx", "loca" }, 0..) |tag, i| @memcpy(ttc[32 + 16 * i ..][0..16], ttc[shift + recordOf(bundled.sans, tag) ..][0..16]);
    const f2 = try glyphs.addFont(try Font.parseFace(ttc, 1));
    const two = try writeGlyphs(&glyphs, f2, &.{a_});
    defer testing.allocator.free(two);
    try testing.expect(std.mem.indexOf(u8, two, "/FontFile2") != null);
}

test "#920 review: in a collection, an earlier face sharing the glyphs but not the metrics isn't the one embedded" {
    // Face 0: sans's glyf, loca, hmtx and head, its hhea and maxp empty;
    // face 1: sans whole.
    const shift = 12 + 8 + 12 + 6 * 16;
    const ttc = try testing.allocator.alloc(u8, shift + bundled.sans.len);
    defer testing.allocator.free(ttc);
    @memset(ttc[0..shift], 0);
    @memcpy(ttc[shift..], bundled.sans);
    @memcpy(ttc[0..4], "ttcf");
    std.mem.writeInt(u32, ttc[4..8], 0x00010000, .big);
    std.mem.writeInt(u32, ttc[8..12], 2, .big);
    std.mem.writeInt(u32, ttc[12..16], 20, .big);
    std.mem.writeInt(u32, ttc[16..20], shift, .big);
    std.mem.writeInt(u32, ttc[20..24], 0x00010000, .big);
    std.mem.writeInt(u16, ttc[24..26], 6, .big);
    const count = be16(bundled.sans, 4).?;
    for (0..count) |i| {
        const at = shift + 12 + 16 * i + 8;
        std.mem.writeInt(u32, ttc[at..][0..4], be32(ttc, at).? + shift, .big);
    }
    for ([_]*const [4]u8{ "glyf", "head", "hhea", "hmtx", "loca", "maxp" }, 0..) |tag, i| {
        const rec = ttc[32 + 16 * i ..][0..16];
        @memcpy(rec, ttc[shift + recordOf(bundled.sans, tag) ..][0..16]);
        if (std.mem.eql(u8, tag, "hhea") or std.mem.eql(u8, tag, "maxp")) std.mem.writeInt(u32, rec[12..16], 0, .big);
    }
    const f = try Font.parseFace(ttc, 1);
    try testing.expectEqual(ttc.ptr + shift + 12, tableDirectory(&f).?.ptr);
}

test "glyphs overlapping in glyf (every other loca entry its end) are drawn as images, the file bounded" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 22);
    defer glyphs.deinit();
    const overlap = try testing.allocator.dupe(u8, bundled.sans);
    defer testing.allocator.free(overlap);
    const sans = try Font.parse(bundled.sans);
    const loca_at = be32(overlap, recordOf(overlap, "loca") + 8).?;
    const glyf_len = sans.tables.glyf.?.len;
    for (0..@as(usize, sans.num_glyphs) + 1) |k| {
        const v: u32 = if (k % 2 == 0) 0 else @intCast(glyf_len);
        if (sans.long_loca)
            std.mem.writeInt(u32, overlap[loca_at + 4 * k ..][0..4], v, .big)
        else
            std.mem.writeInt(u16, overlap[loca_at + 2 * k ..][0..2], @intCast(@min(v / 2, 0xffff)), .big);
    }
    const f3 = try glyphs.addFont(try Font.parse(overlap));
    var ids: [60]u16 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(2 * i + 2);
    const three = try writeGlyphs(&glyphs, f3, &ids);
    defer testing.allocator.free(three);
    try testing.expect(three.len < bundled.sans.len);
}

/// Page 1's content stream, inflated; the caller frees it.
fn contentOf(doc: []const u8) ![]u8 {
    const at = std.mem.indexOf(u8, doc, "/Contents ").? + "/Contents ".len;
    const end = std.mem.indexOfScalarPos(u8, doc, at, ' ').?;
    const head = try std.fmt.allocPrint(testing.allocator, "\n{s} 0 obj", .{doc[at..end]});
    defer testing.allocator.free(head);
    const obj = std.mem.indexOf(u8, doc, head).?;
    const s = std.mem.indexOfPos(u8, doc, obj, "stream\n").? + "stream\n".len;
    const e = std.mem.indexOfPos(u8, doc, s, "\nendstream").?;
    return inflate.zlib(testing.allocator, doc[s..e], 1 << 24);
}

fn writeOne(cmds: []const Command, glyphs: *GlyphCache, opts: Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try write(testing.allocator, &out.writer, &.{.{ .commands = cmds, .width = 100, .height = 100 }}, glyphs, opts);
    var d = try pdf.Document.open(testing.allocator, out.written(), .{});
    d.deinit();
    return out.toOwnedSlice();
}

test "points_per_pixel past its range is clamped: pages of 1e-3 to 1e3 points a pixel" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const blur = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 1, .y = 1 } } }};
    const cmds = [_]Command{
        .{ .rect = .{ .bounds = .{ .x = 1, .y = 1, .w = 8, .h = 8 }, .color = .hex(0xff0000) } },
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .filter = &blur } },
        .{ .rect = .{ .bounds = .{ .x = 2, .y = 2, .w = 4, .h = 4 }, .color = .hex(0) } },
        .pop_group,
    };
    for ([_]f32{ 1e5, 1e-30, 1e30 }) |ppp| {
        const doc = try writeOne(&cmds, &glyphs, .{ .points_per_pixel = ppp });
        defer testing.allocator.free(doc);
        var d = try pdf.Document.open(testing.allocator, doc, .{});
        defer d.deinit();
        const size = d.pageSize(0);
        try testing.expect(size.w >= 100 * 1e-3 * 0.99 and size.w <= max_side_pt);
    }
}

test "fallback images stop at the document's budget; the rest are left out" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var cmds: [10]Command = undefined;
    for (&cmds) |*c| c.* = .{ .shadow = .{ .bounds = .{ .x = 10, .y = 10, .w = 40, .h = 40 }, .color = .hexa(0x00000080), .blur = 4 } };
    const doc = try writeOne(&cmds, &glyphs, .{ .max_raster_total = 10_000 });
    defer testing.allocator.free(doc);
    const images = std.mem.count(u8, doc, "/ColorSpace /DeviceRGB");
    try testing.expect(images >= 1 and images <= 4);
    // The budget is the document's, not each page's.
    var two: std.Io.Writer.Allocating = .init(testing.allocator);
    defer two.deinit();
    try write(testing.allocator, &two.writer, &.{ .{ .commands = &cmds, .width = 100, .height = 100 }, .{ .commands = &cmds, .width = 100, .height = 100 } }, &glyphs, .{ .max_raster_total = 10_000 });
    try testing.expectEqual(images, std.mem.count(u8, two.written(), "/ColorSpace /DeviceRGB"));
    const all = try writeOne(&cmds, &glyphs, .{});
    defer testing.allocator.free(all);
    try testing.expectEqual(10, std.mem.count(u8, all, "/ColorSpace /DeviceRGB"));
}

test "a CFF font is embedded whole; a CID-keyed one, whose codes would be CIDs, is drawn as images" {
    var t: TestFont = .{ .cff = true };
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const plain = try glyphs.addFont(f);
    var keyed = f;
    keyed.cff.?.cid = true;
    const cid = try glyphs.addFont(keyed);
    const one = try writeOne(&.{.{ .glyph = .{ .font = plain, .id = 1, .size = 40, .x = 10, .y = 60, .color = .hex(0) } }}, &glyphs, .{});
    defer testing.allocator.free(one);
    try testing.expect(std.mem.indexOf(u8, one, "/FontFile3") != null);
    try testing.expect(std.mem.indexOf(u8, one, "/CIDFontType0") != null);
    const two = try writeOne(&.{.{ .glyph = .{ .font = cid, .id = 1, .size = 40, .x = 10, .y = 60, .color = .hex(0) } }}, &glyphs, .{});
    defer testing.allocator.free(two);
    try testing.expect(std.mem.indexOf(u8, two, "/FontFile3") == null);
    try testing.expect(std.mem.indexOf(u8, two, "/Subtype /Image") != null);
}

test "a group clipped to an empty path clips everything; an empty path draws nothing" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const doc = try writeOne(&.{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 50, .h = 50 }, .clip = .{ .segments = &.{}, .paint = .{ .solid = .hex(0) } }, .opacity = 128 } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 50, .h = 50 }, .color = .hex(0) } },
        .pop_group,
        .{ .path = .{ .segments = &.{}, .paint = .{ .solid = .hex(0) } } },
    }, &glyphs, .{});
    defer testing.allocator.free(doc);
    const content = try contentOf(doc);
    defer testing.allocator.free(content);
    try testing.expect(std.mem.indexOf(u8, content, "q W n") == null);
    try testing.expect(std.mem.indexOf(u8, content, "0 0 0 0 re W n") != null);
    try testing.expect(std.mem.indexOf(u8, content, "cm f Q") == null);
}

test "out of memory anywhere leaks nothing" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const sans = try glyphs.addFont(try Font.parse(bundled.sans));
    const px = [_]u32{ 0x80402010, 0xffffffff, 0, 0xff00ff00 };
    const blur = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 1, .y = 1 } } }};
    const cmds = [_]Command{
        .{ .rect = .{ .bounds = .{ .x = 1, .y = 1, .w = 8, .h = 8 }, .color = .hexa(0xff000080), .radius = .all(2) } },
        .{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .pixel_width = 2, .pixel_height = 2, .pixels = &px } },
        .{ .glyph = .{ .font = sans, .id = Font.glyphIndex(&glyphs.fonts.items[sans], 'a'), .size = 10, .x = 2, .y = 10, .color = .hex(0) } },
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .filter = &blur } },
        .{ .rect = .{ .bounds = .{ .x = 2, .y = 2, .w = 4, .h = 4 }, .color = .hex(0) } },
        .pop_group,
    };
    // Every resize refused: whether the test allocator grows a block in
    // place hangs on what ran before (16 KiB pages on macOS), and a
    // resize refused falls back to an allocation, so the count would
    // change from run to run (NondeterministicMemoryUsage).
    var no_resize: std.testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn run(gpa: std.mem.Allocator, c: []const Command, g: *GlyphCache) !void {
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            write(gpa, &out.writer, &.{.{ .commands = c, .width = 12, .height = 12 }}, g, .{}) catch |e| return if (e == error.WriteFailed) error.OutOfMemory else e;
        }
    }.run, .{ &cmds, &glyphs });
}

/// A saved file's bytes (`file_path` from the working directory).
fn readSaved(file_path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, file_path, testing.allocator, .limited(1 << 24));
}

/// The names in `dir`, each followed by a space.
fn listed(dir: std.Io.Dir, buf: []u8) ![]const u8 {
    var it = dir.iterate();
    var w: std.Io.Writer = .fixed(buf);
    while (try it.next(testing.io)) |e| try w.print("{s} ", .{e.name});
    return w.buffered();
}

test "#813: pages saved as a PDF file: read back with their sizes and text; saved again, replaced" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 22);
    defer glyphs.deinit();
    const sans = try glyphs.addFont(try Font.parse(bundled.sans));
    var b1: [16]Command = undefined;
    var b2: [16]Command = undefined;
    const one = glyphRun(&b1, &glyphs, sans, "First", 10, 30, 16, .{});
    const two = glyphRun(&b2, &glyphs, sans, "Second", 10, 30, 16, .{});
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const at = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/out.pdf", .{tmp.sub_path});
    try save(testing.io, testing.allocator, at, &.{
        .{ .commands = one, .width = 400, .height = 300 },
        .{ .commands = two, .width = 300, .height = 400 },
    }, &glyphs, .{});
    {
        const bytes = try readSaved(at);
        defer testing.allocator.free(bytes);
        var d = try pdf.Document.open(testing.allocator, bytes, .{});
        defer d.deinit();
        try testing.expectEqual(2, d.pageCount());
        try testing.expectApproxEqAbs(300, d.pageSize(0).w, 0.01); // 400 px at 0.75 pt
        try testing.expectApproxEqAbs(300, d.pageSize(1).h, 0.01);
        const t0 = try d.textOf(testing.allocator, 0);
        defer testing.allocator.free(t0);
        try testing.expectEqualStrings("First", t0);
        const t1 = try d.textOf(testing.allocator, 1);
        defer testing.allocator.free(t1);
        try testing.expectEqualStrings("Second", t1);
    }
    try save(testing.io, testing.allocator, at, &.{.{ .commands = two, .width = 100, .height = 100 }}, &glyphs, .{});
    const bytes = try readSaved(at);
    defer testing.allocator.free(bytes);
    var d = try pdf.Document.open(testing.allocator, bytes, .{});
    defer d.deinit();
    try testing.expectEqual(1, d.pageCount());
    var names: [256]u8 = undefined;
    try testing.expectEqualStrings("out.pdf ", try listed(tmp.dir, &names)); // no temporary file left
}

test "#813: a PDF saved into a folder that isn't there fails and makes nothing" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const at = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/gone/out.pdf", .{tmp.sub_path});
    try testing.expectError(error.FileNotFound, save(testing.io, testing.allocator, at, &.{.{ .commands = &.{}, .width = 10, .height = 10 }}, &glyphs, .{}));
    var names: [256]u8 = undefined;
    try testing.expectEqualStrings("", try listed(tmp.dir, &names));
}

test "#813: out of memory saving a PDF leaves the old file as it was and nothing beside it" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 22);
    defer glyphs.deinit();
    const sans = try glyphs.addFont(try Font.parse(bundled.sans));
    var b1: [16]Command = undefined;
    const one = glyphRun(&b1, &glyphs, sans, "Kept", 10, 30, 16, .{});
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out.pdf", .data = "old" });
    var buf: [256]u8 = undefined;
    const at = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/out.pdf", .{tmp.sub_path});
    var fail: usize = 0;
    while (true) : (fail += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail });
        save(testing.io, failing.allocator(), at, &.{.{ .commands = one, .width = 100, .height = 50 }}, &glyphs, .{}) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            const bytes = try readSaved(at);
            defer testing.allocator.free(bytes);
            try testing.expectEqualStrings("old", bytes);
            var names: [256]u8 = undefined;
            try testing.expectEqualStrings("out.pdf ", try listed(tmp.dir, &names));
            continue;
        };
        break;
    }
    try testing.expect(fail > 0);
    const bytes = try readSaved(at);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "%PDF-1.7"));
}

/// `save` of one blank page at `sub` in `tmp`.
fn saveIn(tmp: testing.TmpDir, sub: []const u8, glyphs: *GlyphCache) SaveError!void {
    var buf: [256]u8 = undefined;
    const at = std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, sub }) catch unreachable;
    return save(testing.io, testing.allocator, at, &.{.{ .commands = &.{}, .width = 10, .height = 10 }}, glyphs, .{});
}

test "#813 review: saved over a file, the file keeps its mode (0600 stays 0600)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out.pdf", .data = "old" });
    try tmp.dir.setFilePermissions(testing.io, "out.pdf", .fromMode(0o600), .{});
    try saveIn(tmp, "out.pdf", &glyphs);
    const st = try tmp.dir.statFile(testing.io, "out.pdf", .{});
    try testing.expectEqual(0o600, st.permissions.toMode() & 0o7777);
    const bytes = try tmp.dir.readFileAlloc(testing.io, "out.pdf", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "%PDF-1.7"));
    // One the umask would narrow (0666 under 022) set back exactly.
    try tmp.dir.setFilePermissions(testing.io, "out.pdf", .fromMode(0o666), .{});
    try saveIn(tmp, "out.pdf", &glyphs);
    try testing.expectEqual(0o666, (try tmp.dir.statFile(testing.io, "out.pdf", .{})).permissions.toMode() & 0o7777);
}

test "#813 review: saved through `max_links` symlinks; one more is a loop" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "l0", .data = "old" });
    var name: [16]u8 = undefined;
    var to: [16]u8 = undefined;
    for (1..max_links + 2) |i| try tmp.dir.symLink(testing.io, try std.fmt.bufPrint(&to, "l{d}", .{i - 1}), try std.fmt.bufPrint(&name, "l{d}", .{i}), .{});
    try saveIn(tmp, try std.fmt.bufPrint(&name, "l{d}", .{max_links}), &glyphs);
    try testing.expectError(error.SymLinkLoop, saveIn(tmp, try std.fmt.bufPrint(&name, "l{d}", .{max_links + 1}), &glyphs));
}

test "#813 review: saved at a symlink, the file it names is replaced and the link kept, through links to links in other folders" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "sub", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real.pdf", .data = "old" });
    try tmp.dir.symLink(testing.io, "sub/b.pdf", "a.pdf", .{});
    try tmp.dir.symLink(testing.io, "../real.pdf", "sub/b.pdf", .{});
    try saveIn(tmp, "a.pdf", &glyphs);
    try testing.expectEqual(.sym_link, (try tmp.dir.statFile(testing.io, "a.pdf", .{ .follow_symlinks = false })).kind);
    try testing.expectEqual(.sym_link, (try tmp.dir.statFile(testing.io, "sub/b.pdf", .{ .follow_symlinks = false })).kind);
    const bytes = try tmp.dir.readFileAlloc(testing.io, "real.pdf", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "%PDF-1.7"));
    var names: [256]u8 = undefined;
    try testing.expectEqualStrings("a.pdf real.pdf sub ", try sortedListing(tmp.dir, &names));
}

test "#813 review: a symlink loop or a dangling link is an error, nothing written" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.symLink(testing.io, "y.pdf", "x.pdf", .{});
    try tmp.dir.symLink(testing.io, "x.pdf", "y.pdf", .{});
    try tmp.dir.symLink(testing.io, "gone.pdf", "d.pdf", .{});
    try testing.expectError(error.SymLinkLoop, saveIn(tmp, "x.pdf", &glyphs));
    try testing.expectError(error.FileNotFound, saveIn(tmp, "d.pdf", &glyphs));
    var names: [256]u8 = undefined;
    try testing.expectEqualStrings("d.pdf x.pdf y.pdf ", try sortedListing(tmp.dir, &names));
}

test "#813 review: a save failing after its temporary file was made (renamed over a folder) leaves what was there and nothing beside it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "out.pdf", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out.pdf/keep", .data = "old" });
    try testing.expectError(error.IsDir, saveIn(tmp, "out.pdf", &glyphs));
    var names: [256]u8 = undefined;
    try testing.expectEqualStrings("out.pdf ", try listed(tmp.dir, &names));
    const bytes = try tmp.dir.readFileAlloc(testing.io, "out.pdf/keep", testing.allocator, .limited(64));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("old", bytes);
}

/// `listed`, sorted.
fn sortedListing(dir: std.Io.Dir, buf: []u8) ![]const u8 {
    var names: [16][]const u8 = undefined;
    var count: usize = 0;
    var store: [256]u8 = undefined;
    var used: usize = 0;
    var it = dir.iterate();
    while (try it.next(testing.io)) |e| {
        @memcpy(store[used..][0..e.name.len], e.name);
        names[count] = store[used..][0..e.name.len];
        used += e.name.len;
        count += 1;
    }
    std.mem.sort([]const u8, names[0..count], {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    var w: std.Io.Writer = .fixed(buf);
    for (names[0..count]) |n| try w.print("{s} ", .{n});
    return w.buffered();
}

test "#813 security: a link in a sticky world-writable folder is followed only when ours or the folder owner's" {
    // Not made for real: a link owned by another user needs root.
    try testing.expect(followAllowed(0o1777, 0, 1000, 1000)); // ours in /tmp
    try testing.expect(followAllowed(0o1777, 0, 0, 1000)); // /tmp's owner's
    try testing.expect(!followAllowed(0o1777, 0, 1001, 1000)); // another's in /tmp
    try testing.expect(!followAllowed(0o41777, 2000, 1001, 1000));
    try testing.expect(followAllowed(0o1775, 0, 1001, 1000)); // not world-writable
    try testing.expect(followAllowed(0o0777, 0, 1001, 1000)); // not sticky
}

test "#813 security: the mode kept is its permission bits, less the group's under another group; none for another's file" {
    try testing.expectEqual(@as(?u32, 0o755), keptMode(0o104755, 1000, 1000, 1000, 1000));
    try testing.expectEqual(@as(?u32, 0o755), keptMode(0o102755, 1000, 1000, 1000, 1000));
    try testing.expectEqual(@as(?u32, 0o777), keptMode(0o101777, 1000, 1000, 1000, 1000));
    try testing.expectEqual(@as(?u32, 0o604), keptMode(0o100664, 1000, 100, 1000, 1000));
    try testing.expectEqual(@as(?u32, null), keptMode(0o100644, 1001, 1000, 1000, 1000));
}

test "#813 security: a setuid, setgid or sticky file saved over comes out without them" {
    if (comptime !is_linux) return error.SkipZigTest;
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A write clears setuid (and setgid with group execute) itself; the
    // sticky bit and a setgid without it stay unless not copied.
    for ([_]u32{ 0o4755, 0o2755, 0o1755, 0o2745 }) |m| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "out.pdf", .data = "old" });
        try tmp.dir.setFilePermissions(testing.io, "out.pdf", .fromMode(m), .{});
        try testing.expectEqual(m, (try tmp.dir.statFile(testing.io, "out.pdf", .{})).permissions.toMode() & 0o7777);
        try saveIn(tmp, "out.pdf", &glyphs);
        try testing.expectEqual(m & 0o777, (try tmp.dir.statFile(testing.io, "out.pdf", .{})).permissions.toMode() & 0o7777);
    }
}

test "#813 security: saved over a file of another of our groups, its group's bits are dropped" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out.pdf", .data = "old" });
    try tmp.dir.setFilePermissions(testing.io, "out.pdf", .fromMode(0o660), .{});
    // A supplementary group of ours other than the one new files get.
    var groups: [64]linux.gid_t = undefined;
    const n_groups = linux.getgroups(groups.len, &groups);
    if (linux.errno(n_groups) != .SUCCESS) return error.SkipZigTest;
    const egid = linux.getegid();
    const other = for (groups[0..n_groups]) |g| {
        if (g != egid) break g;
    } else return error.SkipZigTest;
    if (linux.errno(linux.fchownat(tmp.dir.handle, "out.pdf", std.math.maxInt(linux.uid_t), other, 0)) != .SUCCESS) return error.SkipZigTest;
    try saveIn(tmp, "out.pdf", &glyphs);
    try testing.expectEqual(0o600, (try tmp.dir.statFile(testing.io, "out.pdf", .{})).permissions.toMode() & 0o7777);
}

test "#813 security: a link's folder named through a symlink is judged by the folder, not the link" {
    if (!is_linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "st", .default_dir);
    try tmp.dir.setFilePermissions(testing.io, "st", .fromMode(0o1777), .{});
    try tmp.dir.symLink(testing.io, "st", "sl", .{});
    var buf: [256]u8 = undefined;
    const at = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/sl", .{tmp.sub_path});
    try testing.expectEqual(0o1002, folderOwner(at).?.mode & 0o1002);
}

test "#954: a turned group's text stays text: written through `cm`, read back, drawn where the renderer draws it" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 22);
    defer glyphs.deinit();
    const sans = try glyphs.addFont(try Font.parse(bundled.sans));
    var buf: [64]Command = undefined;
    var cmds: std.ArrayList(Command) = .empty;
    defer cmds.deinit(testing.allocator);
    const turn = Transform.translation(-100, -50).then(.rotation(-15.0 * std.math.pi / 180.0)).then(.translation(100, 50));
    try cmds.append(testing.allocator, .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 200, .h = 100 }, .color = .hex(0xffffff) } });
    try cmds.append(testing.allocator, .{ .push_group = .{ .bounds = .{ .x = 20, .y = 10, .w = 160, .h = 80 }, .transform = turn } });
    try cmds.append(testing.allocator, .{ .rect = .{ .bounds = .{ .x = 50, .y = 30, .w = 100, .h = 40 }, .color = .hex(0x88aaee), .radius = .all(4) } });
    try cmds.appendSlice(testing.allocator, glyphRun(&buf, &glyphs, sans, "Turned", 70, 56, 18, .{}));
    try cmds.append(testing.allocator, .pop_group);
    const want = try rendered(cmds.items, 200, 100, &glyphs);
    defer testing.allocator.free(want);
    var text: []u8 = &.{};
    defer testing.allocator.free(text);
    const got = try roundTrip(cmds.items, 200, 100, &glyphs, &text);
    defer testing.allocator.free(got);
    // Read back as text (its lines split where the turned baseline
    // crosses the reader's rows).
    for ("Turned") |letter| try testing.expect(std.mem.indexOfScalar(u8, text, letter) != null);
    try testing.expect(differing(want, got, 96) < 120);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(testing.allocator, &out.writer, &.{.{ .commands = cmds.items, .width = 200, .height = 100 }}, &glyphs, .{});
    // Text and shapes as they are, through the turn: no image of them.
    try testing.expect(std.mem.indexOf(u8, out.written(), "/Subtype /Image") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "/FontFile2") != null);
}

test "#954: a group through a transform that can't be drawn through writes nothing of it; the page still opens" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    for ([_]Transform{ .{ .a = std.math.nan(f32) }, .scaling(0, 0), .scaling(1e30, 1e30) }) |t| {
        const cmds = [_]Command{
            .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .transform = t } },
            .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .color = .hex(0x000000) } },
            .pop_group,
            .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .color = .hex(0x000000) } },
        };
        const got = try roundTrip(&cmds, 100, 100, &glyphs, null);
        defer testing.allocator.free(got);
        try testing.expectEqual(0xffffffff, got[50 * 100 + 50]);
        try testing.expect(got[5 * 100 + 5] != 0xffffffff);
    }
}

test "#956: a backdrop isn't drawn: the group is written as without one (its translucent fill kept)" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const blur = [_]DrawList.FilterStep{ .{ .op = .{ .blur = .{ .x = 8, .y = 8 } } }, .{ .op = .{ .saturate = 1.8 } } };
    var cmds = [_]Command{
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 50, .h = 100 }, .color = .hex(0xcc2200) } },
        .{ .push_group = .{ .bounds = .{ .x = 20, .y = 20, .w = 60, .h = 40 }, .backdrop = &blur } },
        .{ .rect = .{ .bounds = .{ .x = 20, .y = 20, .w = 60, .h = 40 }, .color = .hexa(0xffffff60), .radius = .all(8) } },
        .pop_group,
    };
    const with = try writeOne(&cmds, &glyphs, .{});
    defer testing.allocator.free(with);
    cmds[1].push_group.backdrop = &.{};
    const without = try writeOne(&cmds, &glyphs, .{});
    defer testing.allocator.free(without);
    try testing.expectEqualStrings(without, with);
    try testing.expect(std.mem.indexOf(u8, with, "/Image") == null);
}

test "review of #954: nested transforms each drawn through but not together write nothing inside" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    // 1e3 each, 1e6 together: past `max_stretch`.
    const deep = [_]Command{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .transform = .scaling(1e3, 1e3) } },
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .transform = .scaling(1e3, 1e3) } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1e-6, .h = 1e-6 }, .color = .hex(0x000000) } },
        .pop_group,
        .pop_group,
    };
    const with = try writeOne(&deep, &glyphs, .{});
    defer testing.allocator.free(with);
    // The inner group (1e6 composed) left out: one form, not two.
    try testing.expectEqual(1, std.mem.count(u8, with, "/Subtype /Form"));
}

test "review of #997: a group whose own transform can't be drawn through writes nothing, however those around it compose" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    // 1e-3 then 1e5: 100 together, but 1e5 alone is past `max_stretch`.
    const deep = [_]Command{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .transform = .scaling(1e-3, 1e-3) } },
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 1e5, .h = 1e5 }, .transform = .scaling(1e5, 1e5) } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1e-3, .h = 1e-3 }, .color = .hex(0x000000) } },
        .pop_group,
        .pop_group,
    };
    const with = try writeOne(&deep, &glyphs, .{});
    defer testing.allocator.free(with);
    try testing.expectEqual(1, std.mem.count(u8, with, "/Subtype /Form"));
}

test "review of #997: a shadow inside a moved group is drawn where the group puts it on the page" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const cmds = [_]Command{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .transform = .translation(-200, 0) } },
        .{ .shadow = .{ .bounds = .{ .x = 220, .y = 40, .w = 20, .h = 20 }, .color = .hex(0x000000), .blur = 0 } },
        .pop_group,
    };
    const want = try rendered(&cmds, 100, 100, &glyphs);
    defer testing.allocator.free(want);
    try testing.expect(want[50 * 100 + 30] != 0xffffffff);
    const got = try roundTrip(&cmds, 100, 100, &glyphs, null);
    defer testing.allocator.free(got);
    try testing.expect(got[50 * 100 + 30] != 0xffffffff);
}

test "review of #997: a turned group is clipped to its bounds on the page, not the box its form holds" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const turn = Transform.translation(-30, -30).then(.rotation(std.math.pi / 4.0)).then(.translation(30, 30));
    const cmds = [_]Command{
        .{ .push_group = .{ .bounds = .{ .x = 20, .y = 20, .w = 20, .h = 20 }, .opacity = 128, .transform = turn } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 60, .h = 60 }, .color = .hex(0x000000) } },
        .pop_group,
    };
    const want = try rendered(&cmds, 60, 60, &glyphs);
    defer testing.allocator.free(want);
    const got = try roundTrip(&cmds, 60, 60, &glyphs, null);
    defer testing.allocator.free(got);
    // Outside the bounds, inside the turned box: paper.
    try testing.expectEqual(0xffffffff, want[30 * 60 + 12]);
    try testing.expectEqual(0xffffffff, got[30 * 60 + 12]);
    // Inside: shaded.
    try testing.expect(got[30 * 60 + 30] != 0xffffffff);
}
