// SPDX-License-Identifier: MIT

//! One call for any file zui's decoders read (#879): `sniff` tells the
//! format from the bytes' signature, never from a file name, and `load`
//! decodes it into a `Media`: pixels (PNG, JPEG, BMP, ICO and CUR, a
//! still GIF or WebP, JPEG 2000), frames (an animated GIF or WebP),
//! vector paths (SVG) or a document (PDF). One `Options` budget goes to
//! every decoder.
//!
//! Signatures: PNG (RFC 2083 §3.1), JPEG's SOI marker (ITU T.81 B.1.1.2),
//! GIF87a/GIF89a, RIFF....WEBP (RFC 9649 §2.4), BMP's "BM", ICO and CUR's
//! reserved 0 and type 1 or 2, PDF's `%PDF-` within its first 1024 bytes
//! (ISO 32000-1 §7.5.2; readers allow junk before it), JPEG 2000's
//! signature box or a codestream's SOC then SIZ (T.800 I.5.1, A.4.1),
//! and an SVG's `<svg` root after a byte order mark, an XML declaration,
//! comments, processing instructions and a doctype.

const std = @import("std");
const builtin = @import("builtin");
const png = @import("png.zig");
const jpeg = @import("jpeg.zig");
const gif = @import("gif.zig");
const webp = @import("webp.zig");
const bmp = @import("bmp.zig");
const ico = @import("ico.zig");
const icns = @import("icns.zig");
const heif = @import("heif.zig");
const xps = @import("xps/xps.zig");
const djvu = @import("djvu/djvu.zig");
const ps = @import("ps/ps.zig");
const qoi = @import("qoi.zig");
const wav = @import("wav.zig");
const opus_file = @import("opus/file.zig");
const ogg = @import("ogg.zig");
const source = @import("source.zig");
const flac = @import("flac.zig");
const vorbis_file = @import("vorbis/file.zig");
const mp3 = @import("mp3/mp3.zig");
const aac = @import("aac/aac.zig");
const video = @import("video.zig");
const test_video = @import("test_video.zig");
const mkv = @import("mkv.zig");
const mp4 = @import("mp4.zig");
const jxl = @import("jxl/jxl.zig");
const hdr = @import("hdr.zig");
const dds = @import("dds.zig");
const psd = @import("psd.zig");
const exr = @import("exr.zig");
const pnm = @import("pnm.zig");
const tga = @import("tga.zig");
const xpm = @import("xpm.zig");
const tiff = @import("tiff.zig");
const svg = @import("svg.zig");
const pdf = @import("pdf/pdf.zig");
const jpeg2000 = @import("jpeg2000/jpeg2000.zig");
const Animation = @import("animation.zig").Animation;

/// A format `sniff` tells and `load` reads.
pub const Kind = enum {
    png,
    jpeg,
    gif,
    webp,
    bmp,
    ico,
    svg,
    pdf,
    jpeg2000,
    /// #965: the Quite OK Image format.
    qoi,
    /// #967: Netpbm's PBM, PGM, PPM and PAM.
    pnm,
    /// #966: Truevision TGA.
    tga,
    /// #973: X PixMap 3.
    xpm,
    /// #973: X BitMap.
    xbm,
    /// #963: TIFF's first image.
    tiff,
    /// #972: Radiance RGBE.
    hdr,
    /// #970: DirectDraw Surface.
    dds,
    /// #968: Photoshop's merged image.
    psd,
    /// #971: OpenEXR.
    exr,
    /// #969: Apple icon images.
    icns,
    /// #975: HEIF images (JPEG and AV1 coded; HEIC sniffed, not read yet).
    heif,
    /// #976: AVIF: HEIF whose brands name AV1 (`avif`, `avis`).
    avif,
    /// #979: XPS and OpenXPS documents, paged as a PDF's (`document`).
    xps,
    /// #980: DjVu documents, a page or a bundle, paged as a PDF's (`document`).
    djvu,
    /// #978: EPS: its preview (a DOS EPS's TIFF, an EPSI's) an `image`, else
    /// its program run onto a page (`document`).
    eps,
    /// #978: PostScript: its first page (`document`).
    postscript,
    /// #974: JPEG XL, a bare codestream or in its container.
    jxl,
    /// #815: a WAV sound (`sound`): what `zui.audio` plays.
    wav,
    /// #990: Ogg, a sound when it holds Opus (`opus/file.zig`), (#1095) FLAC or (#991) Vorbis and no video;
    /// with Theora `Unsupported`.
    ogg,
    /// #1095: a native FLAC stream (`fLaC`, after an ID3v2 tag too): a sound.
    flac,
    /// #1096: MP3 (MPEG Audio Layer III): a sound.
    mp3,
    /// #992: an ADTS stream of AAC: a sound.
    aac,
    /// #982: zui's test video (`test_video.zig`), sniffed in test builds only: the playback core's stand-in until
    /// the real containers come (#983, #984).
    test_video,
    /// #984: WebM and Matroska, by their EBML DocType: a video read once its codec decodes (VP8, #985), until
    /// then `Unsupported`.
    webm,
    matroska,
    /// #983: MP4 and QuickTime, by their `ftyp` brands (or an old movie's first box): a video once its codec
    /// decodes, until then `Unsupported`.
    mp4,
    quicktime,

    /// Its name as people write it ("PNG", "WebP"), for messages.
    pub fn name(k: Kind) []const u8 {
        return switch (k) {
            .png => "PNG",
            .jpeg => "JPEG",
            .gif => "GIF",
            .webp => "WebP",
            .bmp => "BMP",
            .ico => "ICO",
            .svg => "SVG",
            .pdf => "PDF",
            .jpeg2000 => "JPEG 2000",
            .qoi => "QOI",
            .pnm => "Netpbm",
            .tga => "TGA",
            .xpm => "XPM",
            .xbm => "XBM",
            .tiff => "TIFF",
            .hdr => "Radiance HDR",
            .dds => "DDS",
            .psd => "PSD",
            .exr => "OpenEXR",
            .icns => "ICNS",
            .heif => "HEIF",
            .avif => "AVIF",
            .xps => "XPS",
            .djvu => "DjVu",
            .eps => "EPS",
            .postscript => "PostScript",
            .jxl => "JPEG XL",
            .wav => "WAV",
            .ogg => "Ogg",
            .flac => "FLAC",
            .mp3 => "MP3",
            .aac => "AAC",
            .test_video => "Test video",
            .webm => "WebM",
            .matroska => "Matroska",
            .mp4 => "MP4",
            .quicktime => "QuickTime",
        };
    }
};

/// The MIME types of what `load` reads (#883: a file dialog's filter,
/// what a drop or paste is taken as), the common names of each.
pub const mimes = [_][]const u8{
    "image/png",               "image/jpeg",               "image/gif",                 "image/webp",                     "image/bmp",
    "image/x-bmp",             "image/vnd.microsoft.icon", "image/x-icon",              "image/svg+xml",                  "application/pdf",
    "image/jp2",               "image/jpx",                "image/j2k",                 "image/qoi",                      "image/x-portable-anymap",
    "image/x-portable-bitmap", "image/x-portable-graymap", "image/x-portable-pixmap",   "image/x-portable-arbitrarymap",  "image/x-tga",
    "image/x-targa",           "image/tga",                "image/x-xpixmap",           "image/x-xpm",                    "image/x-xbitmap",
    "image/x-xbm",             "image/apng",               "image/tiff",                "image/vnd.radiance",             "image/x-hdr",
    "image/vnd-ms.dds",        "image/x-dds",              "image/vnd.adobe.photoshop", "image/x-photoshop",              "image/x-exr",
    "image/icns",              "image/x-icns",             "image/heif",                "application/vnd.ms-xpsdocument", "application/oxps",
    "image/avif",              "image/jxl",                "image/heic",                "image/vnd.djvu",                 "image/x-djvu",
    "application/postscript",  "image/x-eps",              "application/eps",           "image/eps",                      "application/x-eps",
};

/// The file names of what `load` reads, as globs: a file dialog's filter
/// (#883). Lower and upper case, as globs match case and all.
/// Sounds (`wav`) are left out: these filter a dialog opening pictures.
pub const globs = [_][]const u8{
    "*.png",  "*.jpg",  "*.jpeg", "*.gif",  "*.webp", "*.bmp",  "*.ico",  "*.cur",  "*.svg",  "*.pdf",
    "*.PNG",  "*.JPG",  "*.JPEG", "*.GIF",  "*.WEBP", "*.BMP",  "*.ICO",  "*.CUR",  "*.SVG",  "*.PDF",
    "*.jp2",  "*.j2k",  "*.j2c",  "*.jpx",  "*.jpf",  "*.JP2",  "*.J2K",  "*.J2C",  "*.JPX",  "*.JPF",
    "*.qoi",  "*.QOI",  "*.pbm",  "*.pgm",  "*.ppm",  "*.pnm",  "*.pam",  "*.PBM",  "*.PGM",  "*.PPM",
    "*.PNM",  "*.PAM",  "*.tga",  "*.TGA",  "*.xpm",  "*.xbm",  "*.XPM",  "*.XBM",  "*.apng", "*.APNG",
    "*.tif",  "*.tiff", "*.TIF",  "*.TIFF", "*.hdr",  "*.pic",  "*.HDR",  "*.PIC",  "*.dds",  "*.DDS",
    "*.psd",  "*.psb",  "*.PSD",  "*.PSB",  "*.exr",  "*.EXR",  "*.icns", "*.ICNS", "*.heif", "*.hif",
    "*.HEIF", "*.HIF",  "*.xps",  "*.oxps", "*.XPS",  "*.OXPS", "*.avif", "*.AVIF", "*.jxl",  "*.JXL",
    "*.heic", "*.HEIC", "*.djvu", "*.djv",  "*.DJVU", "*.DJV",  "*.ps",   "*.eps",  "*.epsf", "*.epsi",
    "*.PS",   "*.EPS",  "*.EPSF", "*.EPSI",
};

/// Decoded pixels: premultiplied 0xAARRGGBB, rows top first.
pub const Image = png.Image;

/// What `load` gives back.
pub const Error = error{
    /// No format `sniff` knows.
    Unsupported,
    /// The format its signature says, broken (or a signature that lies).
    Malformed,
    /// Over `Options`' budget.
    TooLarge,
} || std.mem.Allocator.Error;

/// How much `load` takes on: one budget for every decoder.
/// A file built into an app (`assetSet` in zui's build.zig, #881): its
/// name in the set, its kind as sniffed at build time and its bytes.
pub const Embedded = struct {
    name: []const u8,
    kind: Kind,
    bytes: []const u8,
};

pub const Options = struct {
    /// The most pixels an image or an animation's canvas may have; an
    /// animation's frames and working copies together twice that (each
    /// 4 bytes).
    max_pixels: u64 = 1 << 26,
    /// The most bytes taken in.
    max_bytes: u64 = 256 << 20,
    /// The most a PDF keeps decoded: its cross-references, object
    /// streams and fonts (`pdf.File.Options.max_kept`).
    max_kept: u64 = 256 << 20,
    /// An ICO or CUR's entry nearest this size (pixels); 0: the largest.
    icon_size: u32 = 0,
    /// A document (PDF or XPS, #979: its pages are read from them as
    /// they're shown) keeps the caller's bytes, which must then outlive
    /// the `Media`; off, it keeps a copy of its own.
    borrow: bool = false,
    /// The file's name or path, a hint (#966): a TGA without its footer
    /// has no signature and is read only when this ends in `.tga`.
    name: []const u8 = "",
    /// SVG's own budgets, its `currentColor` and fonts for its text.
    svg: svg.Options = .{},
};

/// A decoded file. Free it with `deinit`.
pub const Media = struct {
    /// The format it was read as.
    kind: Kind,
    value: Value,
    /// Which load this is: `load` numbers each it returns, from 1, in
    /// the whole process (0: made otherwise). Media loaded again into the
    /// same place has another, so what was made for the last (a PDF
    /// view's pages) can tell.
    id: u64 = 0,

    pub const Value = union(enum) {
        /// A still picture.
        image: Image,
        /// Frames with delays (an animated GIF or WebP).
        animation: Animation,
        /// Vector paths, sharp at any size (SVG).
        vector: svg.Document,
        /// Pages (PDF, XPS), its bytes kept as `Options.borrow` says.
        document: pdf.Document,
        /// A sound (WAV, #815): its samples, for `zui.audio`.
        sound: wav.Pcm,
        /// A video (#982): its tracks and poster, played by `video.Player`.
        video: video.Video,
    };

    /// Width and height: an image's or animation's in pixels, an SVG's
    /// as it asks, a PDF's first page in points (0 × 0 with no pages).
    pub const Size = struct { w: f32, h: f32 };

    pub fn size(m: *const Media) Size {
        return switch (m.value) {
            .image => |i| .{ .w = @floatFromInt(i.width), .h = @floatFromInt(i.height) },
            .animation => |a| .{ .w = @floatFromInt(a.width), .h = @floatFromInt(a.height) },
            .vector => |v| .{ .w = v.width, .h = v.height },
            .sound => .{ .w = 0, .h = 0 },
            .video => |v| .{ .w = @floatFromInt(v.width), .h = @floatFromInt(v.height) },
            .document => |*d| if (d.pageCount() == 0) .{ .w = 0, .h = 0 } else blk: {
                const p = d.pageSize(0);
                break :blk .{ .w = p.w, .h = p.h };
            },
        };
    }

    /// Frees what it holds; `gpa` is the allocator `load` was given.
    pub fn deinit(m: *Media, gpa: std.mem.Allocator) void {
        switch (m.value) {
            .image => |i| i.deinit(gpa),
            .animation => |a| a.deinit(gpa),
            .vector => |*v| v.deinit(),
            .document => |*d| d.deinit(),
            .sound => |*p| p.deinit(gpa),
            .video => |*v| v.deinit(),
        }
        m.* = undefined;
    }
};

/// The format `bytes` are in, by their signature; null: none known.
pub fn sniff(bytes: []const u8) ?Kind {
    return sniffNamed(bytes, "");
}

/// `sniff`, with the file's name as a hint (#966): a TGA without its
/// footer has no signature, and is taken only when `name` ends in
/// `.tga` (any case) and its header reads.
pub fn sniffNamed(bytes: []const u8, name: []const u8) ?Kind {
    const starts = std.mem.startsWith;
    if (starts(u8, bytes, "\x89PNG\r\n\x1a\n")) return .png;
    if (starts(u8, bytes, "\xFF\xD8\xFF")) return .jpeg;
    if (jxl.isJxl(bytes)) return .jxl;
    if (starts(u8, bytes, "GIF87a") or starts(u8, bytes, "GIF89a")) return .gif;
    if (bytes.len >= 12 and starts(u8, bytes, "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    if (wav.isWav(bytes)) return .wav;
    if (ogg.sniff(bytes)) return .ogg;
    if (flac.isFlac(bytes)) return .flac;
    if (builtin.is_test and test_video.isTestVideo(bytes)) return .test_video;
    if (mkv.sniff(bytes)) |d| return switch (d) {
        .webm => .webm,
        .matroska => .matroska,
    };
    if (starts(u8, bytes, "BM")) return .bmp;
    if (starts(u8, bytes, qoi.signature)) return .qoi;
    if (tiff.isTiff(bytes)) return .tiff;
    if (hdr.isHdr(bytes)) return .hdr;
    if (dds.isDds(bytes)) return .dds;
    if (psd.isPsd(bytes)) return .psd;
    if (exr.isExr(bytes)) return .exr;
    if (icns.isIcns(bytes)) return .icns;
    if (heif.isAvif(bytes)) return .avif;
    if (heif.isHeif(bytes)) return .heif;
    if (xps.isXps(bytes)) return .xps;
    if (djvu.isDjvu(bytes)) return .djvu;
    if (ps.sniff(bytes)) |k| return switch (k) {
        .eps => .eps,
        .postscript => .postscript,
    };
    // After HEIF: its brands are an ISOBMFF file's too.
    if (mp4.sniff(bytes)) |f| return switch (f) {
        .mp4 => .mp4,
        .quicktime => .quicktime,
    };
    if (pnm.sniff(bytes)) return .pnm;
    if (tga.hasFooter(bytes) and tga.headerOk(bytes)) return .tga;
    if (xpm.isXpm(bytes)) return .xpm;
    if (xpm.isXbm(bytes)) return .xbm;
    if (starts(u8, bytes, jpeg2000.jp2_signature) or starts(u8, bytes, jpeg2000.codestream_signature)) return .jpeg2000;
    // Reserved 0, type 1 (ICO) or 2 (CUR), at least one image.
    if (bytes.len >= 6 and bytes[0] == 0 and bytes[1] == 0 and (bytes[2] == 1 or bytes[2] == 2) and bytes[3] == 0 and (bytes[4] | bytes[5]) != 0) return .ico;
    if (svgRoot(bytes)) return .svg;
    // MP3 has no signature but its frames' sync: an ID3v2 tag, or a frame header and three more of its stream.
    if (mp3.isMp3(bytes)) return .mp3;
    // ADTS neither: a header and the next frame's of the same stream (layer 0: never an MP3 frame).
    if (aac.isAdts(bytes)) return .aac;
    // By name only after every signature: a TGA's header is loose.
    if (std.ascii.endsWithIgnoreCase(name, ".tga") and tga.headerOk(bytes)) return .tga;
    // Last: the loosest match (readers allow junk before the header).
    if (std.mem.indexOf(u8, bytes[0..@min(bytes.len, 1024)], "%PDF-") != null) return .pdf;
    return null;
}

/// Whether the first element is `<svg`: past a byte order mark, white
/// space, an XML declaration, processing instructions, comments and a
/// doctype (its internal subset's brackets matched), within 4 KiB; the
/// root named `svg` or `prefix:svg` (SVG 2 §5.1).
// ponytail: brackets and `>` inside a doctype's quoted literals, and a
// prolog past 4 KiB, read as no SVG (never as another format).
fn svgRoot(bytes: []const u8) bool {
    const head = bytes[0..@min(bytes.len, 4096)];
    var i: usize = if (std.mem.startsWith(u8, head, "\xEF\xBB\xBF")) 3 else 0;
    while (true) {
        while (i < head.len and std.ascii.isWhitespace(head[i])) i += 1;
        const rest = head[i..];
        if (std.mem.startsWith(u8, rest, "<?")) {
            i += 2 + (std.mem.indexOf(u8, rest[2..], "?>") orelse return false) + 2;
        } else if (std.mem.startsWith(u8, rest, "<!--")) {
            i += 4 + (std.mem.indexOf(u8, rest[4..], "-->") orelse return false) + 3;
        } else if (std.mem.startsWith(u8, rest, "<!DOCTYPE")) {
            var depth: usize = 0;
            var k: usize = 9;
            while (k < rest.len) : (k += 1) switch (rest[k]) {
                '[' => depth += 1,
                ']' => depth -|= 1,
                '>' => if (depth == 0) break,
                else => {},
            };
            if (k >= rest.len) return false;
            i += k + 1;
        } else {
            if (rest.len < 2 or rest[0] != '<') return false;
            var end: usize = 1;
            while (end < rest.len and !(std.ascii.isWhitespace(rest[end]) or rest[end] == '>' or rest[end] == '/')) end += 1;
            if (end == rest.len) return false; // the name not ended
            const name = rest[1..end];
            return std.mem.eql(u8, name, "svg") or (std.mem.endsWith(u8, name, ":svg") and name.len > 4);
        }
    }
}

/// #1099: `load` over a `Source`: its slice as it is (memory, a mapped file), else read whole when it fits
/// `max_bytes`, else `TooLarge` (readers that stream come with #1100). A read that fails: its error.
pub fn loadSource(gpa: std.mem.Allocator, src: source.Source, opts: Options) (Error || source.ReadError)!Media {
    if (src.bytes()) |b| return load(gpa, b, opts);
    const n = src.len() orelse return error.Unsupported;
    if (n > opts.max_bytes) return error.TooLarge;
    const buf = try gpa.alloc(u8, @intCast(n));
    defer gpa.free(buf);
    if (try src.read(0, buf) != buf.len) return error.Changed;
    var o = opts;
    o.borrow = false; // the bytes go when this returns
    return load(gpa, buf, o);
}

/// Decodes `bytes` as the format `sniff` says. Nothing is borrowed after
/// it returns, but a document's (PDF or XPS) bytes with `Options.borrow`.
pub fn load(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Media {
    const kind = sniffNamed(bytes, opts.name) orelse return error.Unsupported;
    if (bytes.len > opts.max_bytes) return error.TooLarge;
    const total = opts.max_pixels *| 2;
    const value: Media.Value = switch (kind) {
        // #964: an APNG an animation, any other PNG its image; one whose
        // animation doesn't fit the budget or doesn't read, its default
        // image, as before animations were read.
        .png => if (png.decodeAnimation(gpa, bytes, .{ .max_pixels = opts.max_pixels, .max_total_pixels = total })) |a|
            stillOrAnimated(gpa, a)
        else |err| switch (err) {
            error.TooLarge, error.Malformed => .{ .image = try png.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
            else => return err,
        },
        .jpeg => .{ .image = try jpeg.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        .bmp => .{ .image = try bmp.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        // ponytail: a cursor's hotspot isn't kept; `ico.decode` has it.
        .ico => .{ .image = (try ico.decode(gpa, bytes, .{ .size = opts.icon_size, .max_pixels = opts.max_pixels })).image },
        .gif => stillOrAnimated(gpa, try gif.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels, .max_total_pixels = total })),
        .webp => stillOrAnimated(gpa, try webp.decodeAnimation(gpa, bytes, .{ .max_pixels = opts.max_pixels, .max_total_pixels = total })),
        .svg => .{ .vector = try svg.parse(gpa, bytes, opts.svg) },
        .pdf => .{ .document = try openPdf(gpa, bytes, opts) },
        .xps => .{ .document = try openXps(gpa, bytes, opts) },
        .djvu => .{ .document = try openDjvu(gpa, bytes, opts) },
        .eps => try loadEps(gpa, bytes, opts),
        .postscript => .{ .document = try openPs(gpa, bytes, opts) },
        .jpeg2000 => .{ .image = try jpeg2000.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels, .max_bytes = jpeg2000Bytes(opts.max_pixels) }) },
        .qoi => .{ .image = try qoi.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        .pnm => .{ .image = try pnm.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        .tga => .{ .image = try tga.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        .xpm => .{ .image = try xpm.decodeXpm(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        .xbm => .{ .image = try xpm.decodeXbm(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        .tiff => .{ .image = try tiff.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        .hdr => .{ .image = try hdr.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        .dds => .{ .image = try dds.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        // Saved without "Maximize Compatibility": nothing to show.
        .psd => .{ .image = psd.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) catch |e| return switch (e) {
            error.NoComposite => error.Unsupported,
            inline else => |x| x,
        } },
        .exr => .{ .image = try exr.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        .icns => .{ .image = try icns.decode(gpa, bytes, .{ .size = opts.icon_size, .max_pixels = opts.max_pixels }) },
        // ponytail: HEVC items (HEIC) Unsupported: no HEVC decoder yet.
        .heif, .avif => .{ .image = try heif.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        .jxl => .{ .image = try jxl.decode(gpa, bytes, .{ .max_pixels = opts.max_pixels }) },
        .test_video => .{ .video = try video.Video.open(gpa, bytes, .{ .max_pixels = opts.max_pixels, .borrow = opts.borrow }) },
        // A video, else (#990) a sound when it holds Opus or (#1095) FLAC and no video track.
        .webm, .matroska, .mp4, .quicktime => if (video.Video.open(gpa, bytes, .{ .max_pixels = opts.max_pixels, .borrow = opts.borrow })) |v|
            .{ .video = v }
        else |err| switch (err) {
            error.Unsupported => .{ .sound = try containerSound(gpa, bytes) },
            else => |e| return e,
        },
        .ogg => .{ .sound = try containerSound(gpa, bytes) },
        .flac => .{ .sound = try flac.decode(gpa, bytes, .{}) },
        .mp3 => .{ .sound = try mp3.decode(gpa, bytes, .{}) },
        .aac => .{ .sound = try aac.decode(gpa, bytes, .{}) },
        .wav => .{ .sound = wav.decode(gpa, bytes, .{}) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.TooLarge,
            error.Unsupported => error.Unsupported,
            error.Malformed => error.Malformed,
        } },
    };
    return .{ .kind = kind, .value = value, .id = next_id.fetchAdd(1, .monotonic) };
}

/// What a JPEG 2000 decode may hold at once for images of at most
/// `max_pixels`: four components' samples and a tile's coefficients,
/// the pixels, and room for small images' fixed records (the tier-1
/// state, packet records).
fn jpeg2000Bytes(max_pixels: u64) usize {
    return @intCast(@min(max_pixels *| 40 +| (1 << 20), std.math.maxInt(usize)));
}

/// The id the next load gets (`Media.id`): loads run on any thread.
var next_id: std.atomic.Value(u64) = .init(1);

/// One frame is an image, its delay dropped; more an animation.
fn stillOrAnimated(gpa: std.mem.Allocator, a: Animation) Media.Value {
    if (a.frames.len != 1) return .{ .animation = a };
    const pixels = a.frames[0].pixels;
    gpa.free(a.frames);
    return .{ .image = .{ .width = a.width, .height = a.height, .pixels = pixels } };
}

fn openPdf(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!pdf.Document {
    const kept = if (opts.borrow) bytes else try gpa.dupe(u8, bytes);
    errdefer if (!opts.borrow) gpa.free(kept);
    var doc = pdf.Document.open(gpa, kept, .{ .file = .{ .max_kept = @intCast(@min(opts.max_kept, std.math.maxInt(usize))) } }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        error.Encrypted, error.Unsupported => error.Unsupported,
        else => error.Malformed,
    };
    if (!opts.borrow) doc.owned = kept;
    return doc;
}

fn openXps(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!pdf.Document {
    const kept = if (opts.borrow) bytes else try gpa.dupe(u8, bytes);
    errdefer if (!opts.borrow) gpa.free(kept);
    var doc = pdf.Document.openXps(gpa, kept, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        error.Unsupported => error.Unsupported,
        else => error.Malformed,
    };
    if (!opts.borrow) doc.owned = kept;
    return doc;
}

/// An EPS's preview first (a DOS header's TIFF, an EPSI's), else its program.
fn loadEps(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Media.Value {
    const p = ps.parts(bytes) catch return error.Malformed;
    if (p.tiff) |t| if (tiff.decode(gpa, t, .{ .max_pixels = opts.max_pixels })) |img| return .{ .image = img } else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
    if (ps.epsiPreview(gpa, p.program, opts.max_pixels)) |img| {
        if (img) |i| return .{ .image = i };
    } else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    return .{ .document = try openPs(gpa, bytes, opts) };
}

fn openPs(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!pdf.Document {
    const kept = if (opts.borrow) bytes else try gpa.dupe(u8, bytes);
    errdefer if (!opts.borrow) gpa.free(kept);
    var doc = pdf.Document.openPs(gpa, kept, .{ .limits = .{ .image = .{ .max_pixels = opts.max_pixels } } }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
    if (!opts.borrow) doc.owned = kept;
    return doc;
}

fn openDjvu(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!pdf.Document {
    const kept = if (opts.borrow) bytes else try gpa.dupe(u8, bytes);
    errdefer if (!opts.borrow) gpa.free(kept);
    var doc = pdf.Document.openDjvu(gpa, kept, .{ .limits = .{ .image = .{ .max_pixels = opts.max_pixels } } }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        error.Unsupported => error.Unsupported,
        else => error.Malformed,
    };
    if (!opts.borrow) doc.owned = kept;
    return doc;
}

test "load (#980): a DjVu page or bundle a document, its pages a PDF's; sniffed by its FORM, not its name" {
    const gpa = testing.allocator;
    const file = @embedFile("testdata/djvu/bundle.djvu");
    try testing.expectEqual(Kind.djvu, sniff(file).?);
    try testing.expectEqual(Kind.djvu, sniff(@embedFile("testdata/djvu/photo.djvu")).?);
    try testing.expectEqualStrings("DjVu", Kind.djvu.name());
    var m = try load(gpa, file, .{});
    defer m.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), m.value.document.pageCount());
    var page = try m.value.document.page(gpa, 1);
    defer page.deinit();
    try testing.expect(page.items.len == 1 and page.items[0] == .image);
    // A FORM:DJVI alone (a shared dictionary) is no document; an indirect bundle is unsupported.
    try testing.expect(sniff("AT&TFORM\x00\x00\x00\x0cDJVIDjbz\x00\x00\x00\x00") != .djvu);
    const ind = try gpa.dupe(u8, file);
    defer gpa.free(ind);
    ind[std.mem.indexOf(u8, ind, "DIRM").? + 8] &= 0x7f;
    try testing.expectError(error.Unsupported, load(gpa, ind, .{}));
    // Past the caller's pixel cap: a page asked for is TooLarge.
    var small = try load(gpa, file, .{ .max_pixels = 96 * 64 - 1 });
    defer small.deinit(gpa);
    try testing.expectError(error.TooLarge, small.value.document.page(gpa, 1));
}

test "load (#979): an XPS package a document, its pages a PDF's; a plain ZIP not one" {
    const gpa = testing.allocator;
    const file = @embedFile("testdata/xps/oxps.oxps");
    try testing.expectEqual(Kind.xps, sniff(file).?);
    try testing.expect(sniff(@embedFile("testdata/zip/plain.zip")) == null);
    var m = try load(gpa, file, .{});
    defer m.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), m.value.document.pageCount());
    try testing.expectError(error.Malformed, load(gpa, @embedFile("testdata/xps/cycle.xps"), .{}));
}

const testing = std.testing;

const fixtures = struct {
    const png_file = @embedFile("testdata/bmp/bgr24.png");
    const jpeg_file = @embedFile("testdata/jpeg/g420.jpg");
    const gif_file = @embedFile("testdata/gif/anim.gif");
    const webp_still = @embedFile("testdata/webp/grad.webp");
    const webp_anim = @embedFile("testdata/webp/anim.webp");
    const bmp_file = @embedFile("testdata/bmp/bgr24.bmp");
    const ico_file = @embedFile("testdata/ico/png.ico");
    const pdf_file = @embedFile("testdata/pdf/aes128.pdf");
    const jp2_file = @embedFile("testdata/jpeg2000/rgb_lossy.jp2");
    const j2k_file = @embedFile("testdata/jpeg2000/gray_r1.j2k");
    const qoi_file = @embedFile("testdata/qoi/rgba.qoi");
    const pnm_file = @embedFile("testdata/pnm/rgb.ppm");
    const tga_file = @embedFile("testdata/tga/rgba32_rle.tga");
    const tga_old = @embedFile("testdata/tga/old24.tga");
    const xpm_file = @embedFile("testdata/xpm/hex2.xpm");
    const xbm_file = @embedFile("testdata/xpm/x10.xbm");
    const apng_file = @embedFile("testdata/apng/dispose.png");
    const tiff_file = @embedFile("testdata/tiff/lzw.tif");
    const hdr_file = @embedFile("testdata/hdr/grad.hdr");
    const dds_file = @embedFile("testdata/dds/bc7odd.dds");
    const psd_file = @embedFile("testdata/psd/rgba.psd");
    const exr_file = @embedFile("testdata/exr/piz_smooth_half.exr");
    const icns_file = @embedFile("testdata/icns/png.icns");
    const heif_file = @embedFile("testdata/heif/grid.heif");
    const svg_file =
        "\xEF\xBB\xBF<?xml version=\"1.0\"?>\n<!-- drawn by hand -->\n" ++
        "<!DOCTYPE svg PUBLIC \"-//W3C//DTD SVG 1.1//EN\" \"http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd\">\n" ++
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"10\"><rect width=\"20\" height=\"10\"/></svg>";
};

test "#964: an APNG whose animation doesn't fit, or doesn't read, loads as its default image" {
    const apng_file = @embedFile("testdata/apng/dispose.png");
    const still = try png.decode(std.testing.allocator, apng_file, .{});
    defer still.deinit(std.testing.allocator);
    // A canvas's worth of pixels: the frames don't fit twice it.
    var m = try load(std.testing.allocator, apng_file, .{ .max_pixels = @as(u64, still.width) * still.height });
    defer m.deinit(std.testing.allocator);
    try std.testing.expect(m.value == .image);
    try std.testing.expectEqualSlices(u32, still.pixels, m.value.image.pixels);
}

test "#966: a name ending in .tga never outranks a signature: a cursor whose header also reads as a TGA's" {
    // A CUR (reserved 0, type 2, one image) whose entry's hotspot and
    // size read as a 1 × 1, 24-bit true colour TGA header.
    const cur = [_]u8{ 0, 0, 2, 0, 1, 0, 2, 2, 0, 0, 0, 0, 1, 0, 0x01, 0x00, 0x18, 0x00, 22, 0, 0, 0, 0, 0, 0 };
    try std.testing.expect(tga.headerOk(&cur));
    try std.testing.expectEqual(Kind.ico, sniffNamed(&cur, "x.tga").?);
}

test "#966: a TGA without its footer only by its name, never by its content alone" {
    try testing.expectEqual(@as(?Kind, null), sniff(fixtures.tga_old));
    try testing.expectEqual(Kind.tga, sniffNamed(fixtures.tga_old, "pics/OLD.TGA").?);
    try testing.expectEqual(@as(?Kind, null), sniffNamed(fixtures.tga_old, "old.tga.png"));
    try testing.expectEqual(@as(?Kind, null), sniffNamed("hello, world: not a header", "x.tga"));
    try testing.expectError(error.Unsupported, load(testing.allocator, fixtures.tga_old, .{}));
    var m = try load(testing.allocator, fixtures.tga_old, .{ .name = "old.tga" });
    defer m.deinit(testing.allocator);
    try testing.expectEqual(Kind.tga, m.kind);
    // A footer's TGA with another format's signature in front: that format.
    try testing.expectEqual(Kind.png, sniffNamed(fixtures.png_file, "x.tga").?);
}

test "#879: sniff tells each format by its signature, and nothing else" {
    try testing.expectEqual(Kind.png, sniff(fixtures.png_file).?);
    try testing.expectEqual(Kind.jpeg, sniff(fixtures.jpeg_file).?);
    try testing.expectEqual(Kind.gif, sniff(fixtures.gif_file).?);
    try testing.expectEqual(Kind.webp, sniff(fixtures.webp_still).?);
    try testing.expectEqual(Kind.wav, sniff("RIFF\x00\x00\x00\x00WAVE").?); // #815
    try testing.expectEqual(Kind.bmp, sniff(fixtures.bmp_file).?);
    try testing.expectEqual(Kind.ico, sniff(fixtures.ico_file).?);
    try testing.expectEqual(Kind.pdf, sniff(fixtures.pdf_file).?);
    try testing.expectEqual(Kind.svg, sniff(fixtures.svg_file).?);
    try testing.expectEqual(Kind.svg, sniff("<svg/>").?);
    try testing.expectEqual(Kind.pdf, sniff("junk\n%PDF-1.4\n").?);
    try testing.expectEqual(Kind.ico, sniff(&.{ 0, 0, 2, 0, 1, 0 }).?); // a CUR
    try testing.expectEqual(Kind.qoi, sniff(fixtures.qoi_file).?);
    try testing.expectEqual(Kind.pnm, sniff(fixtures.pnm_file).?);
    try testing.expectEqual(Kind.tga, sniff(fixtures.tga_file).?);
    try testing.expectEqual(Kind.xpm, sniff(fixtures.xpm_file).?);
    try testing.expectEqual(Kind.xbm, sniff(fixtures.xbm_file).?);
    try testing.expectEqual(Kind.tiff, sniff(fixtures.tiff_file).?);
    try testing.expectEqual(Kind.hdr, sniff(fixtures.hdr_file).?);
    try testing.expectEqual(Kind.dds, sniff(fixtures.dds_file).?);
    try testing.expectEqual(Kind.psd, sniff(fixtures.psd_file).?);
    try testing.expectEqual(Kind.exr, sniff(fixtures.exr_file).?);
    try testing.expectEqual(Kind.icns, sniff(fixtures.icns_file).?);
    try testing.expectEqual(Kind.heif, sniff(fixtures.heif_file).?);
    try testing.expectEqual(Kind.avif, sniff(@embedFile("testdata/heif/av1.heif")).?);
    try testing.expectEqual(Kind.avif, sniff(@embedFile("testdata/heif/basic.avif")).?);
    try testing.expectEqual(Kind.jxl, sniff(@embedFile("testdata/jxl/lossless_rgb.jxl")).?);
    // Its "bitstream" is four bytes, no frame.
    try testing.expectError(error.Malformed, load(testing.allocator, @embedFile("testdata/heif/av1.heif"), .{}));
    try testing.expectError(error.Unsupported, load(testing.allocator, @embedFile("testdata/psd/no_composite.psd"), .{}));
    // Not one: text, an svg not at the root, a longer name, an open
    // comment, another RIFF, an ICO of no images, a GIF version unknown.
    for ([_][]const u8{ "", "hello", "<html><svg></svg></html>", "<svgs/>", "<!-- open", "RIFF\x00\x00\x00\x00AVI ", "\x00\x00\x01\x00\x00\x00", "GIF90a" }) |b| {
        try testing.expectEqual(@as(?Kind, null), sniff(b));
    }
}

fn expectSamePixels(want: Image, got: Image) !void {
    try testing.expectEqual(want.width, got.width);
    try testing.expectEqual(want.height, got.height);
    try testing.expectEqualSlices(u32, want.pixels, got.pixels);
}

test "#879: load gives each format's own decoder's pixels; a still GIF or WebP is an image, an animated one an animation" {
    const gpa = testing.allocator;
    inline for (.{
        .{ fixtures.png_file, Kind.png },
        .{ fixtures.jpeg_file, Kind.jpeg },
        .{ fixtures.bmp_file, Kind.bmp },
        .{ fixtures.webp_still, Kind.webp },
        .{ fixtures.qoi_file, Kind.qoi },
        .{ fixtures.pnm_file, Kind.pnm },
        .{ fixtures.tga_file, Kind.tga },
        .{ fixtures.xpm_file, Kind.xpm },
        .{ fixtures.xbm_file, Kind.xbm },
        .{ fixtures.tiff_file, Kind.tiff },
        .{ fixtures.hdr_file, Kind.hdr },
        .{ fixtures.dds_file, Kind.dds },
        .{ fixtures.psd_file, Kind.psd },
        .{ fixtures.exr_file, Kind.exr },
        .{ fixtures.icns_file, Kind.icns },
        .{ fixtures.heif_file, Kind.heif },
        .{ @as([]const u8, @embedFile("testdata/heif/alpha_av1.avif")), Kind.avif },
        .{ @as([]const u8, @embedFile("testdata/jxl/lossless_rgba.jxl")), Kind.jxl },
    }) |c| {
        var m = try load(gpa, c[0], .{});
        defer m.deinit(gpa);
        try testing.expectEqual(c[1], m.kind);
        const want = switch (c[1]) {
            .png => try png.decode(gpa, c[0], .{}),
            .jpeg => try jpeg.decode(gpa, c[0], .{}),
            .bmp => try bmp.decode(gpa, c[0], .{}),
            .webp => try webp.decode(gpa, c[0], .{}),
            .qoi => try qoi.decode(gpa, c[0], .{}),
            .pnm => try pnm.decode(gpa, c[0], .{}),
            .tga => try tga.decode(gpa, c[0], .{}),
            .xpm => try xpm.decodeXpm(gpa, c[0], .{}),
            .xbm => try xpm.decodeXbm(gpa, c[0], .{}),
            .tiff => try tiff.decode(gpa, c[0], .{}),
            .hdr => try hdr.decode(gpa, c[0], .{}),
            .dds => try dds.decode(gpa, c[0], .{}),
            .psd => try psd.decode(gpa, c[0], .{}),
            .exr => try exr.decode(gpa, c[0], .{}),
            .icns => try icns.decode(gpa, c[0], .{ .size = (Options{}).icon_size }),
            .heif, .avif => try heif.decode(gpa, c[0], .{}),
            .jxl => try jxl.decode(gpa, c[0], .{}),
            else => unreachable,
        };
        defer want.deinit(gpa);
        try expectSamePixels(want, m.value.image);
        try testing.expectEqual(@as(f32, @floatFromInt(want.width)), m.size().w);
    }
    {
        var m = try load(gpa, fixtures.ico_file, .{ .icon_size = 16 });
        defer m.deinit(gpa);
        const want = try ico.decode(gpa, fixtures.ico_file, .{ .size = 16 });
        defer want.deinit(gpa);
        try expectSamePixels(want.image, m.value.image);
    }
    inline for (.{ .{ fixtures.gif_file, Kind.gif }, .{ fixtures.webp_anim, Kind.webp }, .{ fixtures.apng_file, Kind.png } }) |c| {
        var m = try load(gpa, c[0], .{});
        defer m.deinit(gpa);
        try testing.expectEqual(c[1], m.kind);
        const want = switch (c[1]) {
            .gif => try gif.decode(gpa, c[0], .{}),
            .png => try png.decodeAnimation(gpa, c[0], .{}),
            else => try webp.decodeAnimation(gpa, c[0], .{}),
        };
        defer want.deinit(gpa);
        const got = m.value.animation;
        try testing.expect(want.frames.len > 1);
        try testing.expectEqual(want.frames.len, got.frames.len);
        for (want.frames, got.frames) |w, g| {
            try testing.expectEqual(w.delay_ms, g.delay_ms);
            try testing.expectEqualSlices(u32, w.pixels, g.pixels);
        }
    }
    {
        const still = try @import("test_gif.zig").encode(gpa, .{ .width = 2, .height = 1, .palette = &.{ .{ 255, 0, 0 }, .{ 0, 0, 255 } }, .frames = &.{.{ .w = 2, .h = 1, .indices = &.{ 0, 1 } }} });
        defer gpa.free(still);
        var m = try load(gpa, still, .{});
        defer m.deinit(gpa);
        try testing.expectEqual(Kind.gif, m.kind);
        try testing.expectEqual(2, m.value.image.width);
    }
}

test "#879: an SVG is vector paths at the size it asks; a PDF a document that keeps a copy of its bytes, or the caller's with borrow" {
    const gpa = testing.allocator;
    {
        var m = try load(gpa, fixtures.svg_file, .{});
        defer m.deinit(gpa);
        try testing.expectEqual(Kind.svg, m.kind);
        try testing.expectEqual(Media.Size{ .w = 20, .h = 10 }, m.size());
        try testing.expect(m.value.vector.items.len > 0);
    }
    {
        const copy = try gpa.dupe(u8, fixtures.pdf_file);
        var m = load(gpa, copy, .{}) catch |e| {
            gpa.free(copy);
            return e;
        };
        defer m.deinit(gpa);
        @memset(copy, 0); // the caller's bytes gone: the document has its own
        gpa.free(copy);
        try testing.expectEqual(Kind.pdf, m.kind);
        try testing.expect(m.value.document.pageCount() > 0);
        try testing.expect(m.size().w > 0);
        var page = try m.value.document.page(gpa, 0);
        page.deinit();
    }
    {
        var m = try load(gpa, fixtures.pdf_file, .{ .borrow = true });
        defer m.deinit(gpa);
        try testing.expectEqual(@as(?[]const u8, null), m.value.document.owned);
    }
}

test "#879: unknown, empty, lying, too large and cut short bytes are errors, never a panic" {
    const gpa = testing.allocator;
    try testing.expectError(error.Unsupported, load(gpa, "", .{}));
    try testing.expectError(error.Unsupported, load(gpa, "hello", .{}));
    // A JPEG's signature, a PNG after it: read as a JPEG, and broken.
    const lying = "\xFF\xD8\xFF" ++ fixtures.png_file;
    try testing.expectEqual(Kind.jpeg, sniff(lying).?);
    try testing.expectError(error.Malformed, load(gpa, lying, .{}));
    try testing.expectError(error.TooLarge, load(gpa, fixtures.png_file, .{ .max_pixels = 4 }));
    try testing.expectError(error.TooLarge, load(gpa, fixtures.png_file, .{ .max_bytes = 16 }));
    try testing.expectError(error.TooLarge, load(gpa, fixtures.gif_file, .{ .max_pixels = 4 }));
    inline for (.{ fixtures.png_file, fixtures.jpeg_file, fixtures.gif_file, fixtures.webp_still, fixtures.webp_anim, fixtures.bmp_file, fixtures.ico_file, fixtures.svg_file, fixtures.pdf_file }) |file| {
        for (0..file.len) |n| {
            if (load(gpa, file[0..n], .{})) |m| {
                var mm = m;
                mm.deinit(gpa);
            } else |_| {}
        }
    }
}

/// `checkAllAllocationFailures` over an allocator that refuses every
/// resize: it counts allocations, not resizes, and the test allocator
/// grows a block in place only while its bucket has room (more so in a
/// release build), so with resizes allowed how many allocations a load
/// makes would hang on what ran before it (NondeterministicMemoryUsage).
fn checkOom(bytes: []const u8) !void {
    var no_resize: std.testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(no_resize.allocator(), loadAndFree, .{bytes});
}

fn loadAndFree(gpa: std.mem.Allocator, bytes: []const u8) !void {
    var m = try load(gpa, bytes, .{});
    m.deinit(gpa);
}

// One test a format, each through `checkOom`.
test "#879: out of memory at every allocation leaks nothing: PNG" {
    try checkOom(fixtures.png_file);
}
test "#879: out of memory at every allocation leaks nothing: GIF" {
    try checkOom(fixtures.gif_file);
}
test "#879: out of memory at every allocation leaks nothing: WebP" {
    try checkOom(fixtures.webp_still);
}
test "#879: out of memory at every allocation leaks nothing: ICO" {
    try checkOom(fixtures.ico_file);
}
test "#879: out of memory at every allocation leaks nothing: SVG" {
    try checkOom(fixtures.svg_file);
}
test "#879: out of memory at every allocation leaks nothing: PDF" {
    try checkOom(fixtures.pdf_file);
}

test "#879 review: an SVG naming %PDF- early is an SVG; a prefixed svg root too" {
    try testing.expectEqual(Kind.svg, sniff("<!-- exported from %PDF-1.4 --><svg/>").?);
    try testing.expectEqual(Kind.svg, sniff("<s:svg xmlns:s=\"http://www.w3.org/2000/svg\"/>").?);
    try testing.expectEqual(@as(?Kind, null), sniff("<s:svgs/>"));
}

test "#879 review: a PDF's decoded budget is its own, not max_bytes" {
    // Taken in at its own size, it still decodes with the default kept.
    var m = try load(testing.allocator, fixtures.pdf_file, .{ .max_bytes = fixtures.pdf_file.len });
    defer m.deinit(testing.allocator);
    try testing.expect(m.value.document.file.kept_left > 1 << 20);
    var small = try load(testing.allocator, fixtures.pdf_file, .{ .max_kept = 12345 });
    defer small.deinit(testing.allocator);
    try testing.expect(small.value.document.file.kept_left <= 12345);
}

test "#879: out of memory at every allocation leaks nothing: JPEG" {
    try checkOom(fixtures.jpeg_file);
}
test "#879: out of memory at every allocation leaks nothing: BMP" {
    try checkOom(fixtures.bmp_file);
}
test "#879: out of memory at every allocation leaks nothing: an animated WebP" {
    try checkOom(fixtures.webp_anim);
}
test "#800: out of memory at every allocation leaks nothing: JPEG 2000" {
    try checkOom(fixtures.jp2_file);
}

test "#800: a JP2 file and a raw codestream are JPEG 2000, read by its decoder; the file dialog offers them" {
    const gpa = testing.allocator;
    try testing.expectEqual(Kind.jpeg2000, sniff(fixtures.jp2_file).?);
    try testing.expectEqual(Kind.jpeg2000, sniff(fixtures.j2k_file).?);
    try testing.expectEqualStrings("JPEG 2000", Kind.jpeg2000.name());
    // SOC alone, or a JP2 signature box cut short: not one.
    try testing.expectEqual(@as(?Kind, null), sniff("\xff\x4f\xff\x52"));
    try testing.expectEqual(@as(?Kind, null), sniff(jpeg2000.jp2_signature[0..11]));
    inline for (.{ fixtures.jp2_file, fixtures.j2k_file }) |file| {
        var m = try load(gpa, file, .{});
        defer m.deinit(gpa);
        const want = try jpeg2000.decode(gpa, file, .{});
        defer want.deinit(gpa);
        try expectSamePixels(want, m.value.image);
        for (0..file.len) |n| {
            if (load(gpa, file[0..n], .{})) |got| {
                var mm = got;
                mm.deinit(gpa);
            } else |_| {}
        }
    }
    try testing.expectError(error.TooLarge, load(gpa, fixtures.jp2_file, .{ .max_pixels = 4 }));
    inline for (.{ "image/jp2", "image/jpx", "image/j2k" }) |m| try testing.expect(contains(&mimes, m));
    inline for (.{ "*.jp2", "*.j2k", "*.j2c", "*.jpx", "*.jpf", "*.JP2", "*.J2K", "*.J2C", "*.JPX", "*.JPF" }) |g| try testing.expect(contains(&globs, g));
}

test "#800 review: a JPEG 2000 file's memory is held to what its pixels need, not the decoder's 1 GiB" {
    // 256 x 256 in precincts of one sample: over 100 MiB of packet
    // records for 65,536 pixels.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, "\xff\x4f\xff\x51\x00\x29\x00\x00");
    for ([_]u32{ 256, 256, 0, 0, 256, 256, 0, 0 }) |v| try out.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
    try out.appendSlice(testing.allocator, "\x00\x01\x07\x01\x01");
    try out.appendSlice(testing.allocator, "\xff\x52\x00\x0d\x01\x00\x00\x01\x00\x00\x04\x04\x00\x01\x00");
    try out.appendSlice(testing.allocator, "\xff\x5c\x00\x04\x40\x40");
    try out.appendSlice(testing.allocator, "\xff\x90\x00\x0a\x00\x00\x00\x00\x00\x0f\x00\x01\xff\x93\x00\xff\xd9");
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    try testing.expectError(error.TooLarge, load(counting.allocator(), out.items, .{ .max_pixels = 256 * 256 }));
    try testing.expect(counting.allocated_bytes < 8 << 20);
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

/// A container's sound: its Opus, else (#1095) its FLAC, else (#991) its Vorbis, else (#992) its AAC.
fn containerSound(gpa: std.mem.Allocator, bytes: []const u8) !wav.Pcm {
    return soundIn(gpa, bytes, false);
}

/// #993: the first audio track zui decodes of an Ogg, WebM, Matroska or MP4 file (Opus, FLAC, Vorbis, then AAC),
/// decoded whole; `with_video` reads one beside a video too. `Unsupported` when none decodes.
pub fn soundIn(gpa: std.mem.Allocator, bytes: []const u8, with_video: bool) !wav.Pcm {
    return opus_file.decode(gpa, bytes, .{ .with_video = with_video }) catch |e| switch (e) {
        error.Unsupported => flac.decodeContainer(gpa, bytes, .{ .with_video = with_video }) catch |f| switch (f) {
            error.Unsupported => vorbis_file.decode(gpa, bytes, .{ .with_video = with_video }) catch |v| switch (v) {
                error.Unsupported => aac.decode(gpa, bytes, .{ .with_video = with_video }),
                else => v,
            },
            else => f,
        },
        else => e,
    };
}

test "#992: ADTS, MP4 and Matroska AAC load as sounds" {
    try testing.expectEqual(Kind.aac, sniff(@embedFile("testdata/aac/stereo.aac")).?);
    inline for (.{ "stereo.aac", "stereo.m4a", "stereo.mka" }) |name| {
        var m = try load(testing.allocator, @embedFile("testdata/aac/" ++ name), .{});
        defer m.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 44100), m.value.sound.rate);
        try testing.expectEqual(@as(u8, 2), m.value.sound.channels);
    }
}

test "#991: Ogg and WebM Vorbis load as sounds" {
    inline for (.{ "stereo.ogg", "stereo.webm" }) |name| {
        var m = try load(testing.allocator, @embedFile("testdata/vorbis/" ++ name), .{});
        defer m.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 44100), m.value.sound.rate);
        try testing.expectEqual(@as(u8, 2), m.value.sound.channels);
    }
}

test "#1096: MP3 loads as a sound; Layer II isn't one" {
    try testing.expectEqual(Kind.mp3, sniff(@embedFile("testdata/mp3/vbr.mp3")).?);
    var m = try load(testing.allocator, @embedFile("testdata/mp3/vbr.mp3"), .{});
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 44100), m.value.sound.rate);
    try testing.expectEqual(@as(usize, 13230), m.value.sound.frames());
    try testing.expect(sniff(@embedFile("testdata/mp3/layer2.mp3")) == null);
}

test "#1095: FLAC, and FLAC in Ogg, Matroska and MP4, load as sounds" {
    try testing.expectEqual(Kind.flac, sniff(@embedFile("testdata/flac/st_auto.flac")).?);
    inline for (.{ "st_auto.flac", "st_auto.oga", "st_auto.mka", "st_auto.mp4" }) |name| {
        var m = try load(testing.allocator, @embedFile("testdata/flac/" ++ name), .{});
        defer m.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 44100), m.value.sound.rate);
        try testing.expectEqual(@as(usize, 13230), m.value.sound.frames());
    }
}

test "#990: Ogg Opus, and WebM, Matroska and MP4 holding only Opus, load as sounds; a video stays a video" {
    try testing.expectEqual(Kind.ogg, sniff(@embedFile("testdata/opus/silk_st.opus")).?);
    inline for (.{ "silk_st.opus", "file_st.webm", "file_st.mka", "file_st.mp4", "file_51.opus" }) |name| {
        var m = try load(testing.allocator, @embedFile("testdata/opus/" ++ name), .{});
        defer m.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 48000), m.value.sound.rate);
        try testing.expect(m.value.sound.frames() > 14000); // 5.1: 0.3 s
    }
    var v = try load(testing.allocator, @embedFile("testdata/mkv/vp8_opus.webm"), .{});
    defer v.deinit(testing.allocator);
    try testing.expect(v.value == .video);
    // An Ogg file holding a video (Theora): not a sound.
    try testing.expectError(error.Unsupported, load(testing.allocator, @embedFile("testdata/ogg/theora_vorbis.ogg"), .{}));
    // Nor beside FLAC (review of #1108).
    try testing.expectError(error.Unsupported, load(testing.allocator, @embedFile("testdata/flac/theora_flac.ogg"), .{}));
}

test "#1099: loadSource: a memory source, a file read whole, one past max_bytes refused" {
    const gpa = testing.allocator;
    var m = try loadSource(gpa, .{ .memory = fixtures.png_file }, .{});
    m.deinit(gpa);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "p.png", .data = fixtures.png_file });
    const f = try source.File.open(gpa, testing.io, tmp.dir, "p.png", .{ .block_size = 512, .budget = 1024 });
    defer f.close();
    var from_file = try loadSource(gpa, .{ .file = f }, .{});
    defer from_file.deinit(gpa);
    var direct = try load(gpa, fixtures.png_file, .{});
    defer direct.deinit(gpa);
    try testing.expectEqualSlices(u32, direct.value.image.pixels, from_file.value.image.pixels);
    try testing.expectError(error.TooLarge, loadSource(gpa, .{ .file = f }, .{ .max_bytes = 16 }));
}

test "#815: a WAV loads as a sound, its samples kept; its size none" {
    const bytes = "RIFF\x2c\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x40\x1f\x00\x00\x80\x3e\x00\x00\x02\x00\x10\x00data\x04\x00\x00\x00\x00\x40\x00\xc0";
    var m = try load(testing.allocator, bytes, .{});
    defer m.deinit(testing.allocator);
    try testing.expectEqual(Kind.wav, m.kind);
    try testing.expectEqual(@as(u32, 8000), m.value.sound.rate);
    try testing.expectEqualSlices(f32, &.{ 0.5, -0.5 }, m.value.sound.samples);
    try testing.expectEqual(Media.Size{ .w = 0, .h = 0 }, m.size());
}

test "#982: a video loaded: its kind, size and poster; refused in a picture dialog's filters" {
    const gpa = testing.allocator;
    const bytes = try test_video.encode(gpa, 5, 2, &.{
        .{ .pts_ms = 0, .keyframe = true, .data = &.{ 9, 8, 7 } },
        .{ .pts_ms = 40, .keyframe = false, .data = &.{ 1, 1, 1 } },
    });
    defer gpa.free(bytes);
    try testing.expectEqual(Kind.test_video, sniff(bytes).?);
    var m = try load(gpa, bytes, .{});
    defer m.deinit(gpa);
    try testing.expectEqual(Media.Size{ .w = 5, .h = 2 }, m.size());
    try testing.expectEqual(test_video.argb(.{ 9, 8, 7 }), m.value.video.poster.pixels[0]);
    try testing.expectError(error.TooLarge, load(gpa, bytes, .{ .max_pixels = 9 }));
}

test "#984: WebM and Matroska known by their DocType; #985: a WebM's VP8 loaded as a video" {
    try testing.expectEqual(Kind.webm, sniff(@embedFile("testdata/mkv/vp8_opus.webm")).?);
    try testing.expectEqual(Kind.matroska, sniff(@embedFile("testdata/mkv/srt.mkv")).?);
    var m = try load(testing.allocator, @embedFile("testdata/mkv/vp8_opus.webm"), .{});
    defer m.deinit(testing.allocator);
    try testing.expectEqual(Media.Size{ .w = 64, .h = 48 }, m.size());
}

test "#983: MP4 and QuickTime known by their brands, HEIF's left to HEIF" {
    try testing.expectEqual(Kind.mp4, sniff(@embedFile("testdata/mp4/h264_aac.mp4")).?);
    try testing.expectEqual(Kind.mp4, sniff(@embedFile("testdata/mp4/frag.mp4")).?);
    try testing.expectEqual(Kind.quicktime, sniff(@embedFile("testdata/mp4/rot.mov")).?);
    try testing.expectEqual(Kind.avif, sniff(@embedFile("testdata/heif/basic.avif")).?);
    // #988: H.264 plays.
    {
        var h = try load(testing.allocator, @embedFile("testdata/mp4/h264_aac.mp4"), .{});
        defer h.deinit(testing.allocator);
        try testing.expect(h.value == .video);
    }
    // #987: AV1 plays.
    var m = try load(testing.allocator, @embedFile("testdata/mp4/av1.mp4"), .{});
    defer m.deinit(testing.allocator);
    try testing.expectEqual(Media.Size{ .w = 64, .h = 48 }, m.size());
}

test "load (#978): an EPS's preview an image (a DOS header's TIFF, an EPSI's), else its page; PostScript a document" {
    const gpa = testing.allocator;
    var dos = try load(gpa, @embedFile("testdata/ps/dos.eps"), .{});
    defer dos.deinit(gpa);
    try testing.expectEqual(Kind.eps, dos.kind);
    try testing.expectEqual(@as(u32, 100), dos.value.image.width); // 200 pt at 36 dpi
    var epsi = try load(gpa, @embedFile("testdata/ps/shapes.epsi"), .{});
    defer epsi.deinit(gpa);
    try testing.expectEqual(@as(u32, 200), epsi.value.image.width);
    var plain = try load(gpa, @embedFile("testdata/ps/shapes.eps"), .{});
    defer plain.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), plain.value.document.pageCount());
    var doc = try load(gpa, "%!PS-Adobe-3.0\n%%BoundingBox: 0 0 10 10\n0 0 10 10 rectfill showpage\n", .{});
    defer doc.deinit(gpa);
    try testing.expectEqual(Kind.postscript, doc.kind);
    try testing.expectEqualStrings("PostScript", Kind.postscript.name());
    var page = try doc.value.document.page(gpa, 0);
    defer page.deinit();
    try testing.expectEqual(@as(usize, 1), page.items.len);
}
