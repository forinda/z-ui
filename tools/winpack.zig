//! Windows packages for a zui app (#470), made with no tool but zui: a `.zip` holding the program and the
//! licenses it ships (`<name>/<name>.exe`, `<name>/licenses/`), and an MSIX layout (the folder
//! `makeappx pack` makes a package of): `AppxManifest.xml` for a full-trust desktop app, its logos drawn
//! from the app's icon at the sizes the manifest names, the program and the licenses. Run by `build.zig`'s
//! `windowsZip` and `msixLayout` for the host.
//!
//! ZIP: APPNOTE 6.3.10, https://pkware.cachefly.net/webdocs/casestudies/APPNOTE.TXT (each entry deflated,
//! or stored when that is no smaller; no ZIP64: entries and the archive under 4 GiB). MSIX:
//! https://learn.microsoft.com/en-us/uwp/schemas/appxpackage/uapmanifestschema/schema-root and
//! https://learn.microsoft.com/en-us/windows/msix/desktop/desktop-to-uwp-manual-conversion.
//! Signing is the app's: `signtool sign` with a certificate whose subject is the manifest's publisher.
// ponytail: one language (en-us) and the three logos at scale 100; a scale-200 set and wide tiles when an
// app asks for them.

const std = @import("std");
const log = std.log.scoped(.winpack);
const zui = @import("zui");

/// One file of a package, a `/`-separated path below its root.
pub const File = struct { path: []const u8, data: []const u8 };

/// What a package says of the app.
pub const App = struct {
    /// The program's name (`<name>.exe`).
    name: []const u8,
    /// Reverse DNS (`zui.app_id.valid`), MSIX's identity name: letters, digits, `.` and `-`, 3 to 50.
    app_id: []const u8,
    title: []const u8,
    description: []const u8 = "",
    /// The X.500 name of who signs it (`CN=Example, O=Example`), the certificate's subject.
    publisher: []const u8 = "",
    /// Who people see as its publisher.
    publisher_name: []const u8 = "",
    /// `major.minor.patch`, or four parts; each 0 to 65535.
    version: []const u8 = "0.0.0",
    /// The program's processor, as MSIX names it: x64, arm64, x86.
    arch: []const u8 = "x64",
    binary: []const u8,
    /// A PNG or an SVG (`zui.media.load`), drawn square for the logos.
    icon: []const u8 = "",
    /// The licenses shipped: file name and text.
    licenses: []const struct { []const u8, []const u8 } = &.{},
};

pub const Error = error{ InvalidApp, OutOfMemory };

/// The `.zip`'s files: the program and its licenses under a folder of its name.
pub fn zipFiles(arena: std.mem.Allocator, app: App) Error![]File {
    if (!plainName(app.name)) return error.InvalidApp;
    var out: std.ArrayList(File) = .empty;
    try out.append(arena, .{ .path = try std.fmt.allocPrint(arena, "{s}/{s}.exe", .{ app.name, app.name }), .data = app.binary });
    for (app.licenses) |l| {
        if (!plainName(l[0])) return error.InvalidApp;
        try out.append(arena, .{ .path = try std.fmt.allocPrint(arena, "{s}/licenses/{s}", .{ app.name, l[0] }), .data = l[1] });
    }
    return out.items;
}

/// `files` as a ZIP archive: each deflated, or stored when that is no smaller; times 1980-01-01.
pub fn zip(arena: std.mem.Allocator, files: []const File) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var central: std.ArrayList(u8) = .empty;
    for (files) |f| {
        if (f.path.len == 0 or f.path.len > 0xffff or f.data.len > 0xfffffffe) return error.InvalidApp;
        const deflated = try deflate(arena, f.data);
        const store = deflated.len >= f.data.len;
        const body = if (store) f.data else deflated;
        const method: u16 = if (store) 0 else 8;
        const crc = std.hash.Crc32.hash(f.data);
        const offset = out.items.len;
        if (offset + 30 + f.path.len + body.len > 0xfffffffe) return error.InvalidApp;
        // Local header: version 20, UTF-8 names (bit 11), the method, DOS date 1980-01-01 (0x21).
        try put(arena, &out, u32, 0x04034b50);
        try put(arena, &out, u16, 20);
        try put(arena, &out, u16, 1 << 11);
        try put(arena, &out, u16, method);
        try put(arena, &out, u16, 0);
        try put(arena, &out, u16, 0x21);
        try put(arena, &out, u32, crc);
        try put(arena, &out, u32, @intCast(body.len));
        try put(arena, &out, u32, @intCast(f.data.len));
        try put(arena, &out, u16, @intCast(f.path.len));
        try put(arena, &out, u16, 0);
        try out.appendSlice(arena, f.path);
        try out.appendSlice(arena, body);
        // Its central directory record.
        try put(arena, &central, u32, 0x02014b50);
        try put(arena, &central, u16, 20);
        try put(arena, &central, u16, 20);
        try put(arena, &central, u16, 1 << 11);
        try put(arena, &central, u16, method);
        try put(arena, &central, u16, 0);
        try put(arena, &central, u16, 0x21);
        try put(arena, &central, u32, crc);
        try put(arena, &central, u32, @intCast(body.len));
        try put(arena, &central, u32, @intCast(f.data.len));
        try put(arena, &central, u16, @intCast(f.path.len));
        try put(arena, &central, u16, 0); // extra
        try put(arena, &central, u16, 0); // comment
        try put(arena, &central, u16, 0); // disk
        try put(arena, &central, u16, 0); // internal attributes
        try put(arena, &central, u32, 0); // external attributes
        try put(arena, &central, u32, @intCast(offset));
        try central.appendSlice(arena, f.path);
    }
    if (files.len > 0xffff) return error.InvalidApp;
    const dir_at = out.items.len;
    if (dir_at + central.items.len > 0xfffffffe) return error.InvalidApp;
    try out.appendSlice(arena, central.items);
    try put(arena, &out, u32, 0x06054b50);
    try put(arena, &out, u16, 0);
    try put(arena, &out, u16, 0);
    try put(arena, &out, u16, @intCast(files.len));
    try put(arena, &out, u16, @intCast(files.len));
    try put(arena, &out, u32, @intCast(central.items.len));
    try put(arena, &out, u32, @intCast(dir_at));
    try put(arena, &out, u16, 0);
    return out.items;
}

fn put(arena: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) Error!void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .little);
    try out.appendSlice(arena, &b);
}

fn deflate(arena: std.mem.Allocator, data: []const u8) Error![]u8 {
    var z: std.Io.Writer.Allocating = try .initCapacity(arena, 1 << 12);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var c = std.compress.flate.Compress.init(&z.writer, window, .raw, .best) catch return error.OutOfMemory;
    c.writer.writeAll(data) catch return error.OutOfMemory;
    c.finish() catch return error.OutOfMemory;
    return z.written();
}

/// A file name without folders, controls or Windows' reserved characters.
fn plainName(s: []const u8) bool {
    if (s.len == 0 or s.len > 255 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| if (c < 0x20 or std.mem.indexOfScalar(u8, "<>:\"/\\|?*", c) != null) return false;
    if (s[s.len - 1] == ' ' or s[s.len - 1] == '.') return false;
    // Windows' device names, whatever follows their first period: CON, PRN, AUX, NUL, COM1–9, LPT1–9, COM¹–³, LPT¹–³.
    const stem = s[0 .. std.mem.indexOfScalar(u8, s, '.') orelse s.len];
    for ([_][]const u8{ "con", "prn", "aux", "nul" }) |d| if (std.ascii.eqlIgnoreCase(stem, d)) return false;
    if (stem.len >= 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "com") or std.ascii.eqlIgnoreCase(stem[0..3], "lpt"))) {
        const digit = stem[3..];
        if (digit.len == 1 and digit[0] >= '1' and digit[0] <= '9') return false;
        for ([_][]const u8{ "\u{b9}", "\u{b2}", "\u{b3}" }) |sup| if (std.mem.eql(u8, digit, sup)) return false;
    }
    return true;
}

/// The logos the manifest names, at their sizes.
const logos = [_]struct { name: []const u8, side: u32 }{
    .{ .name = "Square44x44Logo.png", .side = 44 },
    .{ .name = "Square150x150Logo.png", .side = 150 },
    .{ .name = "StoreLogo.png", .side = 50 },
};

/// The MSIX layout's files: `AppxManifest.xml`, `Assets/` logos, the program, its licenses.
pub fn msixFiles(arena: std.mem.Allocator, app: App) (Error || error{InvalidIcon})![]File {
    var out: std.ArrayList(File) = .empty;
    try out.append(arena, .{ .path = "AppxManifest.xml", .data = try manifest(arena, app) });
    var media = zui.media.load(arena, app.icon, .{}) catch return error.InvalidIcon;
    defer media.deinit(arena);
    for (logos) |l| {
        const img = zui.media.iconAt(arena, &media, l.side) catch return error.InvalidIcon;
        const png = zui.png.encodeCompressed(arena, .{ .pixels = img.pixels, .width = @intCast(img.width), .height = @intCast(img.height), .stride = img.width }) catch return error.InvalidIcon;
        try out.append(arena, .{ .path = try std.fmt.allocPrint(arena, "Assets/{s}", .{l.name}), .data = png });
    }
    try out.append(arena, .{ .path = try std.fmt.allocPrint(arena, "{s}.exe", .{app.name}), .data = app.binary });
    for (app.licenses) |l| {
        if (!plainName(l[0])) return error.InvalidApp;
        try out.append(arena, .{ .path = try std.fmt.allocPrint(arena, "licenses/{s}", .{l[0]}), .data = l[1] });
    }
    return out.items;
}

/// MSIX's identity name: 3 to 50 of letters, digits, `.` and `-`.
fn identityName(s: []const u8) bool {
    if (s.len < 3 or s.len > 50) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-')) return false;
    return true;
}

/// `major.minor.patch[.revision]` as MSIX's four parts, each 0 to 65535; a prerelease (`-dev`) dropped.
pub fn msixVersion(buf: []u8, v: []const u8) ?[]const u8 {
    const core = v[0 .. std.mem.indexOfAny(u8, v, "-+") orelse v.len];
    var parts: [4]u16 = @splat(0);
    var it = std.mem.splitScalar(u8, core, '.');
    var n: usize = 0;
    while (it.next()) |p| : (n += 1) {
        if (n == 4) return null;
        parts[n] = std.fmt.parseInt(u16, p, 10) catch return null;
    }
    if (n < 3) return null;
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ parts[0], parts[1], parts[2], parts[3] }) catch null;
}

/// `AppxManifest.xml` for a full-trust desktop app: Windows 10 1809 and later (AF_UNIX sockets: 1803).
pub fn manifest(arena: std.mem.Allocator, app: App) Error![]u8 {
    if (!zui.app_id.valid(app.app_id) or !identityName(app.app_id) or !plainName(app.name)) return error.InvalidApp;
    if (app.publisher.len == 0 or app.title.len == 0) return error.InvalidApp;
    if (!(std.mem.eql(u8, app.arch, "x64") or std.mem.eql(u8, app.arch, "arm64") or std.mem.eql(u8, app.arch, "x86"))) return error.InvalidApp;
    var vbuf: [32]u8 = undefined;
    const version = msixVersion(&vbuf, app.version) orelse return error.InvalidApp;
    var w: std.Io.Writer.Allocating = .init(arena);
    const o = &w.writer;
    const e = struct {
        fn esc(x: []const u8) Esc {
            return .{ .s = x };
        }
    }.esc;
    o.print(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
        \\  xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
        \\  xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"
        \\  IgnorableNamespaces="uap rescap">
        \\  <Identity Name="{f}" Publisher="{f}" Version="{s}" ProcessorArchitecture="{s}"/>
        \\  <Properties>
        \\    <DisplayName>{f}</DisplayName>
        \\    <PublisherDisplayName>{f}</PublisherDisplayName>
        \\    <Logo>Assets\StoreLogo.png</Logo>
        \\  </Properties>
        \\  <Dependencies>
        \\    <TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.17763.0" MaxVersionTested="10.0.26100.0"/>
        \\  </Dependencies>
        \\  <Resources>
        \\    <Resource Language="en-us"/>
        \\  </Resources>
        \\  <Applications>
        \\    <Application Id="App" Executable="{f}.exe" EntryPoint="Windows.FullTrustApplication">
        \\      <uap:VisualElements DisplayName="{f}" Description="{f}" BackgroundColor="transparent"
        \\        Square150x150Logo="Assets\Square150x150Logo.png" Square44x44Logo="Assets\Square44x44Logo.png"/>
        \\    </Application>
        \\  </Applications>
        \\  <Capabilities>
        \\    <rescap:Capability Name="runFullTrust"/>
        \\  </Capabilities>
        \\</Package>
        \\
    , .{
        e(app.app_id),
        e(app.publisher),
        version,
        app.arch,
        e(app.title),
        e(if (app.publisher_name.len > 0) app.publisher_name else app.publisher),
        e(app.name),
        e(app.title),
        e(if (app.description.len > 0) app.description else app.title),
    }) catch return error.OutOfMemory;
    return w.written();
}

/// Text escaped for XML, control characters but tab and newline left out.
const Esc = struct {
    s: []const u8,
    pub fn format(x: Esc, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (x.s) |c| switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\t', '\n' => try w.writeByte(c),
            0...8, 11...31 => {},
            else => try w.writeByte(c),
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var opt: std.StringHashMapUnmanaged([]const u8) = .empty;
    var k: usize = 1;
    while (k + 1 < args.len) : (k += 2) {
        if (!std.mem.startsWith(u8, args[k], "--")) return usage();
        try opt.put(arena, args[k][2..], args[k + 1]);
    }
    if (k != args.len) return usage();
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(1 << 30);
    var lic: std.ArrayList(struct { []const u8, []const u8 }) = .empty;
    if (opt.get("licenses")) |dir_path| {
        var dir = try cwd.openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| if (e.kind == .file)
            try lic.append(arena, .{ try arena.dupe(u8, e.name), try dir.readFileAlloc(io, e.name, arena, limit) });
        std.mem.sort(@TypeOf(lic.items[0]), lic.items, {}, struct {
            fn less(_: void, x: @TypeOf(lic.items[0]), y: @TypeOf(lic.items[0])) bool {
                return std.mem.order(u8, x[0], y[0]) == .lt;
            }
        }.less);
    }
    const binary = opt.get("binary") orelse return usage();
    const app: App = .{
        .name = opt.get("name") orelse return usage(),
        .app_id = opt.get("id") orelse "",
        .title = opt.get("title") orelse "",
        .description = opt.get("description") orelse "",
        .publisher = opt.get("publisher") orelse "",
        .publisher_name = opt.get("publisher-name") orelse "",
        .version = opt.get("version") orelse "0.0.0",
        .arch = opt.get("arch") orelse "x64",
        .binary = try cwd.readFileAlloc(io, binary, arena, limit),
        .icon = if (opt.get("icon")) |p| try cwd.readFileAlloc(io, p, arena, limit) else "",
        .licenses = lic.items,
    };
    if (opt.get("zip")) |out| {
        const bytes = try zip(arena, try zipFiles(arena, app));
        try cwd.writeFile(io, .{ .sub_path = out, .data = bytes });
    }
    if (opt.get("msix")) |out| {
        const files = msixFiles(arena, app) catch |err| {
            log.err("the MSIX layout: {t} (an app id of letters, digits, `.` and `-`, a publisher, a version, a PNG or SVG icon)", .{err});
            return err;
        };
        var dir = try cwd.createDirPathOpen(io, out, .{});
        defer dir.close(io);
        for (files) |f| {
            if (std.fs.path.dirname(f.path)) |d| try dir.createDirPath(io, d);
            try dir.writeFile(io, .{ .sub_path = f.path, .data = f.data });
        }
    }
}

fn usage() error{Usage} {
    log.err("usage: winpack --binary B --name N [--zip OUT] [--msix DIR --id ID --title T --publisher P --version V --icon I] [--publisher-name N] [--description D] [--licenses DIR]", .{});
    return error.Usage;
}

const testing = std.testing;

fn zeros(comptime head: []const u8, comptime n: usize) []const u8 {
    comptime {
        var b: [head.len + n]u8 = @splat(0);
        @memcpy(b[0..head.len], head);
        const out = b;
        return &out;
    }
}

const hello: App = .{
    .name = "hello",
    .app_id = "org.example.Hello",
    .title = "Hello & co",
    .publisher = "CN=Example",
    .version = "0.25.1",
    .binary = zeros("MZ", 2000),
    .icon = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 8 8'><rect width='8' height='8' fill='#38f'/></svg>",
    .licenses = &.{ .{ "unicode.txt", "Unicode" }, .{ "lucide.txt", "ISC" } },
};

test "#470: the zip holds the program and its licenses, read back as written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try zip(a, try zipFiles(a, hello));
    var archive = try zui.media.zip.Archive.open(a, bytes, .{});
    defer archive.deinit(a);
    const exe = archive.find("hello/hello.exe") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(8, exe.method); // deflated: smaller
    try testing.expectEqualSlices(u8, hello.binary, try archive.read(a, exe, 1 << 20));
    try testing.expectEqualStrings("ISC", try archive.read(a, archive.find("hello/licenses/lucide.txt").?, 100));
    // Stored when deflate is no smaller.
    const tiny = try zip(a, &.{.{ .path = "x", .data = "a" }});
    var t = try zui.media.zip.Archive.open(a, tiny, .{});
    defer t.deinit(a);
    try testing.expectEqual(0, t.find("x").?.method);
    try testing.expectError(error.InvalidApp, zipFiles(a, .{ .name = "..", .app_id = "", .title = "", .binary = "" }));
    try testing.expectError(error.InvalidApp, zipFiles(a, .{ .name = "a", .app_id = "", .title = "", .binary = "", .licenses = &.{.{ "../x", "" }} }));
}

test "#470: the MSIX layout: its manifest, the logos at their sizes, the program" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = try msixFiles(a, hello);
    try testing.expectEqualStrings("AppxManifest.xml", files[0].path);
    const m = files[0].data;
    try testing.expect(std.mem.indexOf(u8, m, "Name=\"org.example.Hello\" Publisher=\"CN=Example\" Version=\"0.25.1.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, m, "<DisplayName>Hello &amp; co</DisplayName>") != null);
    try testing.expect(std.mem.indexOf(u8, m, "Executable=\"hello.exe\"") != null);
    for (logos, files[1..4]) |l, f| {
        const img = try zui.media.png.decode(a, f.data, .{});
        try testing.expectEqual(l.side, img.width);
        try testing.expectEqual(l.side, img.height);
    }
    try testing.expectEqualStrings("hello.exe", files[4].path);
    try testing.expectEqualStrings("licenses/unicode.txt", files[5].path);
    // The manifest is well formed XML.
    var doc = try zui.media.xml.parse(a, m, .{});
    defer doc.deinit();
}

test "#470: MSIX refuses what Windows would: ids, versions, no publisher, no icon" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("1.2.3.0", msixVersion(&buf, "1.2.3-dev").?);
    try testing.expectEqualStrings("1.2.3.4", msixVersion(&buf, "1.2.3.4").?);
    try testing.expect(msixVersion(&buf, "1.2") == null);
    try testing.expect(msixVersion(&buf, "1.2.70000") == null);
    var bad = hello;
    bad.app_id = "org.example.under_score";
    try testing.expectError(error.InvalidApp, manifest(a, bad));
    bad = hello;
    bad.publisher = "";
    try testing.expectError(error.InvalidApp, manifest(a, bad));
    bad = hello;
    bad.icon = "not an image";
    try testing.expectError(error.InvalidIcon, msixFiles(a, bad));
    // Controls dropped, markup escaped.
    bad = hello;
    bad.title = "a\x01<b>";
    try testing.expect(std.mem.indexOf(u8, try manifest(a, bad), "<DisplayName>a&lt;b&gt;</DisplayName>") != null);
}

test "#1079 review: names Windows reserves, or ending in a space or a period, refused" {
    for ([_][]const u8{ "CON", "con.txt", "Nul", "COM1", "lpt9.exe", "COM\u{b9}", "LPT\u{b3}.log", "app.", "app " }) |n| try std.testing.expect(!plainName(n));
    for ([_][]const u8{ "CONSOLE", "COM0", "COM10", "notes", "aux1", "my.app" }) |n| try std.testing.expect(plainName(n));
}
