// SPDX-License-Identifier: MIT

//! #1063: printing on Windows (`Frame.print`, `Frame.printPages`): Windows' print dialog (`PrintDlgExW`), its
//! printer and settings kept as a `Chosen` (the DEVMODE's bytes, the printer's name, the page set up from what the
//! printer says of itself), and zui's PDF printed on it: each page read back by `media.pdf`, drawn by the software
//! renderer in bands of rows at the printer's resolution (to `max_dpi`) and put on the printer's DC
//! (`StartDocW`, `StartPage`, `StretchDIBits`). Both run on a thread of their own (`Desktop`'s jobs).
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/api/commdlg/nf-commdlg-printdlgexw
//! https://learn.microsoft.com/en-us/windows/win32/api/wingdi/nf-wingdi-getdevicecaps
//! https://learn.microsoft.com/en-us/windows/win32/printdocs/printing-and-print-spooler-functions
//!
//! ponytail: every page drawn as pixels (no PDF handed to a printer that takes one, no XPS); page ranges and
//! the dialog's "current page" and "selection" left out (every page goes, as on Linux where the printer applies
//! them); a last setup reopens the dialog on Windows' default printer.

const std = @import("std");
const builtin = @import("builtin");
const print = @import("../portal/print.zig");
const pdf = @import("../../media/pdf/pdf.zig");
const DrawList = @import("../../render/DrawList.zig");
const Bitmap = @import("../../render/Bitmap.zig");
const Rasterizer = @import("../../render/Rasterizer.zig");
const GlyphCache = @import("../../font/GlyphCache.zig");
const software = @import("../../render/software.zig");

const log = std.log.scoped(.win32);

/// The finest resolution pages are drawn at; a finer printer gets them scaled up by `StretchDIBits`.
pub const max_dpi = 300;
/// The rows drawn at once: a band's pixels (at A4's width, 300 dpi, about 2.5 MiB).
pub const band_rows = 256;

/// What the printer said of itself, in its own pixels: the page whole, the part it prints and where that starts.
pub const Caps = struct {
    dpi_x: i32,
    dpi_y: i32,
    physical_w: i32,
    physical_h: i32,
    offset_x: i32,
    offset_y: i32,
    printable_w: i32,
    printable_h: i32,
};

/// The page set up as `Frame.print_setups` says it: millimetres, the paper's size untuned and its orientation (the
/// printer's pixels are the page as it prints, turned when landscape), the margins those the printer can't reach.
pub fn pageSetupOf(c: Caps, landscape: bool, paper: u16) print.PageSetup {
    const mm = struct {
        fn of(v: i32, dpi: i32) f64 {
            if (dpi <= 0) return 0;
            return @as(f64, @floatFromInt(@max(v, 0))) * 25.4 / @as(f64, @floatFromInt(dpi));
        }
    }.of;
    const w = mm(c.physical_w, c.dpi_x);
    const h = mm(c.physical_h, c.dpi_y);
    const named = paperName(paper);
    return .{
        .name = named.name,
        .display_name = named.display,
        .width = if (landscape) h else w,
        .height = if (landscape) w else h,
        .margin_left = mm(c.offset_x, c.dpi_x),
        .margin_top = mm(c.offset_y, c.dpi_y),
        .margin_right = mm(c.physical_w - c.offset_x - c.printable_w, c.dpi_x),
        .margin_bottom = mm(c.physical_h - c.offset_y - c.printable_h, c.dpi_y),
        .orientation = if (landscape) .landscape else .portrait,
    };
}

/// A DEVMODE paper size by PWG 5101.1's name and as shown; others "custom".
fn paperName(paper: u16) struct { name: []const u8, display: []const u8 } {
    return switch (paper) {
        1 => .{ .name = "na_letter", .display = "Letter" },
        5 => .{ .name = "na_legal", .display = "Legal" },
        8 => .{ .name = "iso_a3", .display = "A3" },
        9 => .{ .name = "iso_a4", .display = "A4" },
        11 => .{ .name = "iso_a5", .display = "A5" },
        else => .{ .name = "custom", .display = "Custom" },
    };
}

/// What a page is drawn at: the printer's resolution, to `max_dpi`, at least 72.
pub fn rasterDpi(printer_dpi: i32) i32 {
    return std.math.clamp(printer_dpi, 72, max_dpi);
}

/// The raster a page is drawn into: the physical page at one resolution both ways (the smaller axis'
/// `rasterDpi`), so a printer with unequal resolutions still gets the page's own shape.
pub fn rasterSize(c: Caps) struct { w: usize, h: usize } {
    const dpi: i64 = rasterDpi(@min(c.dpi_x, c.dpi_y));
    return .{
        .w = @intCast(@max(1, @divTrunc(@as(i64, c.physical_w) * dpi, @max(1, c.dpi_x)))),
        .h = @intCast(@max(1, @divTrunc(@as(i64, c.physical_h) * dpi, @max(1, c.dpi_y)))),
    };
}

test "#1079 review: a printer of 360 by 180 dpi gets a raster of the page's shape" {
    // 8 × 10 inches.
    const s = rasterSize(.{ .dpi_x = 360, .dpi_y = 180, .physical_w = 2880, .physical_h = 1800, .offset_x = 0, .offset_y = 0, .printable_w = 2880, .printable_h = 1800 });
    try std.testing.expectEqual(@as(usize, 1440), s.w);
    try std.testing.expectEqual(@as(usize, 1800), s.h);
}

test "#1063: the page set up from the printer's pixels: A4 at 600 dpi, its margins, landscape turned back" {
    // A4 at 600 dpi: 4960 × 7016, the printable part 100 px in on each side.
    const c: Caps = .{ .dpi_x = 600, .dpi_y = 600, .physical_w = 4960, .physical_h = 7016, .offset_x = 100, .offset_y = 100, .printable_w = 4760, .printable_h = 6816 };
    const p = pageSetupOf(c, false, 9);
    try std.testing.expectEqualStrings("iso_a4", p.name);
    try std.testing.expectApproxEqAbs(210.0, p.width, 0.1);
    try std.testing.expectApproxEqAbs(297.0, p.height, 0.1);
    try std.testing.expectApproxEqAbs(4.23, p.margin_left, 0.01);
    try std.testing.expectApproxEqAbs(4.23, p.margin_bottom, 0.01);
    const l = pageSetupOf(.{ .dpi_x = 600, .dpi_y = 600, .physical_w = 7016, .physical_h = 4960, .offset_x = 100, .offset_y = 100, .printable_w = 6816, .printable_h = 4760 }, true, 9);
    try std.testing.expectApproxEqAbs(210.0, l.width, 0.1);
    try std.testing.expectEqual(.landscape, l.orientation);
    try std.testing.expectApproxEqAbs(1122.5, l.pageSize().width, 0.5); // 297 mm at 96 dpi: as the printer prints it
    // Hostile caps: nothing negative, no division by zero.
    const z = pageSetupOf(.{ .dpi_x = 0, .dpi_y = 0, .physical_w = -5, .physical_h = 10, .offset_x = 20, .offset_y = 0, .printable_w = 0, .printable_h = 0 }, false, 77);
    try std.testing.expectEqual(0, z.width);
    try std.testing.expectEqualStrings("custom", z.name);
    try std.testing.expectEqual(300, rasterDpi(1200));
    try std.testing.expectEqual(72, rasterDpi(0));
}

/// A DEVMODE's orientation (2: landscape), paper and copies, read from its bytes; defaults past a short one.
pub fn devmodeInfo(bytes: []const u8) struct { landscape: bool, paper: u16, copies: u16 } {
    const at = struct {
        fn u16At(b: []const u8, o: usize) u16 {
            return if (b.len >= o + 2) std.mem.readInt(u16, b[o..][0..2], .little) else 0;
        }
    }.u16At;
    return .{ .landscape = at(bytes, 76) == 2, .paper = at(bytes, 78), .copies = @max(1, at(bytes, 86)) };
}

test "#1063: a DEVMODE's orientation, paper and copies; a short one the defaults" {
    var dm: [220]u8 = @splat(0);
    std.mem.writeInt(u16, dm[76..78], 2, .little);
    std.mem.writeInt(u16, dm[78..80], 1, .little);
    std.mem.writeInt(u16, dm[86..88], 3, .little);
    const i = devmodeInfo(&dm);
    try std.testing.expect(i.landscape);
    try std.testing.expectEqual(1, i.paper);
    try std.testing.expectEqual(3, i.copies);
    const s = devmodeInfo(dm[0..10]);
    try std.testing.expect(!s.landscape);
    try std.testing.expectEqual(1, s.copies);
}

/// A printer and its settings as the dialog left them: what `printPdf` prints on. Its memory `gpa`'s.
pub const Chosen = struct {
    devmode: []u8,
    device: [:0]u16,
    setup: print.PageSetup,
    copies: u16,
    /// The printer's name, UTF-8: `settings`' "printer".
    name: []u8,

    pub fn deinit(c: *Chosen, gpa: std.mem.Allocator) void {
        gpa.free(c.devmode);
        gpa.free(c.device);
        gpa.free(c.name);
    }

    pub fn dupe(c: Chosen, gpa: std.mem.Allocator) error{OutOfMemory}!Chosen {
        const dm = try gpa.dupe(u8, c.devmode);
        errdefer gpa.free(dm);
        const dev = try gpa.dupeSentinel(u16, c.device, 0);
        errdefer gpa.free(dev);
        return .{ .devmode = dm, .device = dev, .setup = c.setup, .copies = c.copies, .name = try gpa.dupe(u8, c.name) };
    }
};

/// How the dialog ended.
pub const Asked = union(enum) { chosen: Chosen, cancelled, failed };

const HWND = *anyopaque;
const HDC = *anyopaque;
const HGLOBAL = *anyopaque;
const PRINTDLGEXW = extern struct {
    lStructSize: u32 = @sizeOf(PRINTDLGEXW),
    hwndOwner: ?HWND = null,
    hDevMode: ?HGLOBAL = null,
    hDevNames: ?HGLOBAL = null,
    hDC: ?HDC = null,
    Flags: u32 = 0,
    Flags2: u32 = 0,
    ExclusionFlags: u32 = 0,
    nPageRanges: u32 = 0,
    nMaxPageRanges: u32 = 0,
    lpPageRanges: ?*anyopaque = null,
    nMinPage: u32 = 0,
    nMaxPage: u32 = 0,
    nCopies: u32 = 1,
    hInstance: ?*anyopaque = null,
    lpPrintTemplateName: ?[*:0]const u16 = null,
    lpCallback: ?*anyopaque = null,
    nPropertyPages: u32 = 0,
    lphPropertyPages: ?*anyopaque = null,
    nStartPage: u32 = 0xFFFFFFFF, // START_PAGE_GENERAL
    dwResultAction: u32 = 0,
};
const PD_RETURNDC = 0x100;
const PD_NOSELECTION = 0x4;
const PD_NOPAGENUMS = 0x8;
const PD_USEDEVMODECOPIESANDCOLLATE = 0x40000;
const PD_NOCURRENTPAGE = 0x800000;
const PD_HIDEPRINTTOFILE = 0x100000;
const PD_RESULT_PRINT = 1;
const PD_RESULT_APPLY = 2;
const HORZRES = 8;
const VERTRES = 10;
const LOGPIXELSX = 88;
const LOGPIXELSY = 90;
const PHYSICALWIDTH = 110;
const PHYSICALHEIGHT = 111;
const PHYSICALOFFSETX = 112;
const PHYSICALOFFSETY = 113;
const DOCINFOW = extern struct {
    cbSize: i32 = @sizeOf(DOCINFOW),
    lpszDocName: ?[*:0]const u16 = null,
    lpszOutput: ?[*:0]const u16 = null,
    lpszDatatype: ?[*:0]const u16 = null,
    fwType: u32 = 0,
};
const BITMAPINFOHEADER = extern struct {
    biSize: u32 = @sizeOf(BITMAPINFOHEADER),
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16 = 1,
    biBitCount: u16 = 32,
    biCompression: u32 = 0,
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};
const ERROR_CANCELLED = 1223;

const api = struct {
    extern "comdlg32" fn PrintDlgExW(*PRINTDLGEXW) callconv(.winapi) i32;
    extern "kernel32" fn GlobalLock(HGLOBAL) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn GlobalUnlock(HGLOBAL) callconv(.winapi) i32;
    extern "kernel32" fn GlobalSize(HGLOBAL) callconv(.winapi) usize;
    extern "kernel32" fn GlobalFree(HGLOBAL) callconv(.winapi) ?HGLOBAL;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "gdi32" fn CreateDCW(driver: ?[*:0]const u16, device: [*:0]const u16, port: ?[*:0]const u16, devmode: ?*const anyopaque) callconv(.winapi) ?HDC;
    extern "gdi32" fn DeleteDC(HDC) callconv(.winapi) i32;
    extern "gdi32" fn GetDeviceCaps(HDC, i32) callconv(.winapi) i32;
    extern "gdi32" fn StartDocW(HDC, *const DOCINFOW) callconv(.winapi) i32;
    extern "gdi32" fn EndDoc(HDC) callconv(.winapi) i32;
    extern "gdi32" fn AbortDoc(HDC) callconv(.winapi) i32;
    extern "gdi32" fn StartPage(HDC) callconv(.winapi) i32;
    extern "gdi32" fn EndPage(HDC) callconv(.winapi) i32;
    extern "gdi32" fn StretchDIBits(HDC, i32, i32, i32, i32, i32, i32, i32, i32, *const anyopaque, *const BITMAPINFOHEADER, u32, u32) callconv(.winapi) i32;
};

/// Rows `y` to `y + px.len / w` of a page drawn `w` × `h` pixels, into `px` over white paper.
pub fn drawBand(gpa: std.mem.Allocator, page: *const pdf.Page, w: usize, h: usize, y: usize, px: []u32, r: *Rasterizer, glyphs: *GlyphCache) !void {
    @memset(px, 0xffffffff);
    var bmp: Bitmap = .{ .pixels = px, .width = @intCast(w), .height = @intCast(px.len / w), .stride = w };
    var list: DrawList = .{};
    defer list.deinit(gpa);
    const Sink = struct {
        list: *DrawList,
        gpa: std.mem.Allocator,
        pub fn draw(s: @This(), cmd: DrawList.Command) !void {
            try s.list.add(s.gpa, cmd);
        }
    };
    try page.draw(.{ .x = 0, .y = -@as(f32, @floatFromInt(y)), .w = @floatFromInt(w), .h = @floatFromInt(h) }, Sink{ .list = &list, .gpa = gpa });
    try software.render(gpa, list.commands.items, &bmp, r, glyphs);
}

test "#1063: a page drawn band by band is the page: its square in the second band, paper elsewhere" {
    const gpa = std.testing.allocator;
    const pdf_writer = @import("../../render/pdf_writer.zig");
    // A 40 × 40 page with a red square at rows 24..32.
    var list: DrawList = .{};
    defer list.deinit(gpa);
    try list.add(gpa, .{ .rect = .{ .bounds = .{ .x = 8, .y = 24, .w = 8, .h = 8 }, .color = .{ .r = 255, .g = 0, .b = 0, .a = 255 } } });
    var glyphs = GlyphCache.init(gpa, 1 << 16);
    defer glyphs.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try pdf_writer.write(gpa, &out.writer, &.{.{ .commands = list.commands.items, .width = 40, .height = 40 }}, &glyphs, .{ .points_per_pixel = 1 });
    var doc = try pdf.Document.open(gpa, out.written(), .{});
    defer doc.deinit();
    var page = try doc.page(gpa, 0);
    defer page.deinit();
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var px: [40 * 20]u32 = undefined;
    try drawBand(gpa, &page, 40, 40, 0, &px, &r, &glyphs);
    for (px) |v| try std.testing.expectEqual(0xffffffff, v); // the top band: paper
    try drawBand(gpa, &page, 40, 40, 20, &px, &r, &glyphs);
    try std.testing.expectEqual(0xffff0000, px[(28 - 20) * 40 + 12]); // the square, row 28
    try std.testing.expectEqual(0xffffffff, px[(28 - 20) * 40 + 30]);
}

fn capsOf(dc: HDC) Caps {
    return .{
        .dpi_x = api.GetDeviceCaps(dc, LOGPIXELSX),
        .dpi_y = api.GetDeviceCaps(dc, LOGPIXELSY),
        .physical_w = api.GetDeviceCaps(dc, PHYSICALWIDTH),
        .physical_h = api.GetDeviceCaps(dc, PHYSICALHEIGHT),
        .offset_x = api.GetDeviceCaps(dc, PHYSICALOFFSETX),
        .offset_y = api.GetDeviceCaps(dc, PHYSICALOFFSETY),
        .printable_w = api.GetDeviceCaps(dc, HORZRES),
        .printable_h = api.GetDeviceCaps(dc, VERTRES),
    };
}

/// Windows' print dialog, owned by `parent` (an HWND, 0 none), on the calling thread (COM initialized there).
pub fn ask(gpa: std.mem.Allocator, parent: usize) Asked {
    var pd: PRINTDLGEXW = .{
        .hwndOwner = @ptrFromInt(parent),
        // ponytail: Print to File hidden: its file isn't asked for; zui's own Export as PDF covers it.
        .Flags = PD_RETURNDC | PD_NOSELECTION | PD_NOPAGENUMS | PD_NOCURRENTPAGE | PD_USEDEVMODECOPIESANDCOLLATE | PD_HIDEPRINTTOFILE,
    };
    const hr = api.PrintDlgExW(&pd);
    defer {
        if (pd.hDC) |dc| _ = api.DeleteDC(dc);
        if (pd.hDevMode) |h| _ = api.GlobalFree(h);
        if (pd.hDevNames) |h| _ = api.GlobalFree(h);
    }
    if (hr < 0) {
        log.info("print dialog: refused ({x})", .{@as(u32, @bitCast(hr))});
        return .failed;
    }
    if (pd.dwResultAction != PD_RESULT_PRINT) return .cancelled;
    const dc = pd.hDC orelse return .failed;
    const dm_h = pd.hDevMode orelse return .failed;
    const dn_h = pd.hDevNames orelse return .failed;
    const dm = api.GlobalLock(dm_h) orelse return .failed;
    defer _ = api.GlobalUnlock(dm_h);
    const dm_size = api.GlobalSize(dm_h);
    const dn = api.GlobalLock(dn_h) orelse return .failed;
    defer _ = api.GlobalUnlock(dn_h);
    const dn_size = api.GlobalSize(dn_h);
    const devmode = gpa.dupe(u8, dm[0..dm_size]) catch return .failed;
    errdefer gpa.free(devmode);
    // DEVNAMES: offsets in characters; the device's name at wDeviceOffset.
    if (dn_size < 8) {
        gpa.free(devmode);
        return .failed;
    }
    const dev_off = std.mem.readInt(u16, dn[2..4], .little);
    const units: [*]align(1) const u16 = @ptrCast(dn);
    const total_units = dn_size / 2;
    if (dev_off >= total_units) {
        gpa.free(devmode);
        return .failed;
    }
    var end: usize = dev_off;
    while (end < total_units and units[end] != 0) end += 1;
    const device = gpa.allocSentinel(u16, end - dev_off, 0) catch {
        gpa.free(devmode);
        return .failed;
    };
    for (device, dev_off..) |*u, i| u.* = units[i];
    const name = std.unicode.utf16LeToUtf8Alloc(gpa, device) catch {
        gpa.free(devmode);
        gpa.free(device);
        return .failed;
    };
    const info = devmodeInfo(devmode);
    return .{ .chosen = .{ .devmode = devmode, .device = device, .setup = pageSetupOf(capsOf(dc), info.landscape, info.paper), .copies = info.copies, .name = name } };
}

/// How printing ended.
pub const Outcome = enum { printed, cancelled, failed };

/// `bytes`, zui's PDF, printed on `chosen` as job `title`: each page drawn in bands and put on the printer's DC.
pub fn printOn(gpa: std.mem.Allocator, chosen: *const Chosen, title: []const u8, bytes: []const u8) Outcome {
    return printTo(gpa, chosen, title, bytes, null);
}

/// `printOn`, the job written to `output` (a file's path) when given: a test's "Microsoft Print to PDF".
fn printTo(gpa: std.mem.Allocator, chosen: *const Chosen, title: []const u8, bytes: []const u8, output: ?[*:0]const u16) Outcome {
    var doc = pdf.Document.open(gpa, bytes, .{}) catch return .failed;
    defer doc.deinit();
    const dc = api.CreateDCW(null, chosen.device.ptr, null, if (chosen.devmode.len > 0) chosen.devmode.ptr else null) orelse return .failed;
    defer _ = api.DeleteDC(dc);
    const c = capsOf(dc);
    if (c.dpi_x <= 0 or c.dpi_y <= 0 or c.physical_w <= 0 or c.physical_h <= 0) return .failed;
    var title_w: [256]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(title_w[0..255], title[0..@min(title.len, 255)]) catch 0;
    title_w[n] = 0;
    const docinfo: DOCINFOW = .{ .lpszDocName = if (n > 0) title_w[0..n :0].ptr else null, .lpszOutput = output };
    if (api.StartDocW(dc, &docinfo) <= 0) return if (api.GetLastError() == ERROR_CANCELLED) .cancelled else .failed;
    var ended = false;
    defer if (!ended) {
        _ = api.AbortDoc(dc);
    };
    var r = Rasterizer.init(gpa, 1, 1) catch return .failed;
    defer r.deinit(gpa);
    var glyphs = GlyphCache.init(gpa, 8 << 20);
    defer glyphs.deinit();
    for (0..doc.pageCount()) |i| {
        if (api.StartPage(dc) <= 0) return .failed;
        drawPage(gpa, &doc, i, dc, c, &r, &glyphs) catch return .failed;
        if (api.EndPage(dc) <= 0) return .failed;
    }
    ended = true;
    if (api.EndDoc(dc) <= 0) return if (api.GetLastError() == ERROR_CANCELLED) .cancelled else .failed;
    return .printed;
}

/// Page `i` across the whole physical page, drawn `band_rows` at a time at `rasterDpi` and stretched to the
/// printer's pixels (the DC's origin is the printable part's corner: the physical page starts at minus the offset).
fn drawPage(gpa: std.mem.Allocator, doc: *pdf.Document, i: usize, dc: HDC, c: Caps, r: *Rasterizer, glyphs: *GlyphCache) !void {
    var page = try doc.page(gpa, i);
    defer page.deinit();
    const size = rasterSize(c);
    const w = size.w;
    const h = size.h;
    const rows = @min(band_rows, h);
    const px = try gpa.alloc(u32, w * rows);
    defer gpa.free(px);
    var y: usize = 0;
    while (y < h) : (y += rows) {
        const band = @min(rows, h - y);
        try drawBand(gpa, &page, w, h, y, px[0 .. w * band], r, glyphs);
        // The band's place on the printer, in its pixels.
        const y0 = @divTrunc(@as(i64, @intCast(y)) * c.physical_h, @as(i64, @intCast(h)));
        const y1 = @divTrunc(@as(i64, @intCast(y + band)) * c.physical_h, @as(i64, @intCast(h)));
        const info: BITMAPINFOHEADER = .{ .biWidth = @intCast(w), .biHeight = -@as(i32, @intCast(band)) };
        if (api.StretchDIBits(dc, -c.offset_x, @intCast(y0 - c.offset_y), c.physical_w, @intCast(y1 - y0), 0, 0, @intCast(w), @intCast(band), px.ptr, &info, 0, 0x00CC0020) == 0) return error.PrintFailed;
    }
}

test "#1063: pages printed on Microsoft Print to PDF, into a file (Windows, where it's installed)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const pdf_writer = @import("../../render/pdf_writer.zig");
    var list: DrawList = .{};
    defer list.deinit(gpa);
    try list.add(gpa, .{ .rect = .{ .bounds = .{ .x = 96, .y = 96, .w = 200, .h = 100 }, .color = .{ .r = 255, .g = 0, .b = 0, .a = 255 } } });
    var glyphs = GlyphCache.init(gpa, 1 << 16);
    defer glyphs.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const page: pdf_writer.Page = .{ .commands = list.commands.items, .width = 794, .height = 1123 };
    try pdf_writer.write(gpa, &out.writer, &.{ page, page }, &glyphs, .{});
    const device = std.unicode.utf8ToUtf16LeStringLiteral("Microsoft Print to PDF");
    var chosen: Chosen = .{ .devmode = &.{}, .device = @constCast(device), .setup = .{}, .copies = 1, .name = &.{} };
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var path_buf: [1024]u8 = undefined;
    const base = path_buf[0..try dir.dir.realPath(std.testing.io, &path_buf)];
    const file = try std.fmt.allocPrint(gpa, "{s}\\printed.pdf", .{base});
    defer gpa.free(file);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(gpa, file);
    defer gpa.free(wide);
    const outcome = printTo(gpa, &chosen, "zui test", out.written(), wide.ptr);
    if (outcome == .failed and api.CreateDCW(null, device, null, null) == null) return error.SkipZigTest; // not installed
    try std.testing.expectEqual(.printed, outcome);
    const got = try dir.dir.readFileAlloc(std.testing.io, "printed.pdf", gpa, .limited(64 << 20));
    defer gpa.free(got);
    try std.testing.expect(std.mem.startsWith(u8, got, "%PDF"));
}
