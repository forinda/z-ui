// SPDX-License-Identifier: MIT

//! zui: the UI framework, a standalone package. Apps (such as swala, the
//! editor in forinda/swala) depend on it; it depends on nothing.
//!
//! Logging: zui logs through `std.log` with one scope per layer
//! (`wayland`, `dbus`, `atspi`, `portal`, `net`, `font`, `text`, `time`, `render`, `core`) and never picks levels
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

/// The UI: a frame loop over a window (`run`), a frame per build (`Frame`), widget state, fonts, the semantic tree.
pub const Ui = @import("core/Ui.zig");
/// What an app's root file may set as `pub const zui_options`: zui's
/// bundled sans on or off (#888).
pub const Options = Ui.Options;
/// HTTP requests from frames (`Frame.fetch`, `Frame.fetched`): `Request`,
/// `Response`, `Error`, `Timeouts`, `Limits`.
pub const net = @import("net/Net.zig");
/// Secrets in the desktop's keyring (the Secret Service API): `Key`,
/// `Answer` (`Frame.secrets`), errors and limits; `Frame.storeSecret`,
/// `lookUpSecret` and `deleteSecret` ask.
pub const secrets = @import("platform/portal/secrets.zig");
/// An input or window event (pointer, key, text, resize, close, paste), in pixels.
pub const Event = @import("platform/event.zig").Event;
/// Mouse cursor shapes (`Frame.cursor`).
pub const Cursor = @import("platform/cursor.zig").Cursor;
/// A named key (`Event.key.sym`).
pub const Key = @import("platform/key.zig").Key;
/// Modifiers held with a key (`Event.key.mods`).
pub const Mods = @import("platform/key.zig").Mods;
/// Scroll offset of a scroll view, with its scrollbars (`core/scroll.zig`).
pub const Scroll = @import("core/scroll.zig").Scroll;
/// Theme tokens: colors by role, spacing, radii, text sizes; `Theme.dark`, `Theme.light`.
pub const Theme = @import("core/theme.zig").Theme;
/// Overrides for some of a theme's tokens, for one widget
/// (`Options.style`) or a region (`Frame.pushStyle`): colors, radius,
/// padding, text size.
pub const Style = @import("core/theme.zig").Style;
/// A theme and named styles read from a ZON file (#957): `Styles.load`,
/// `get`, `write`; `styles` also has `loadTheme` and `FileOf`.
pub const Styles = @import("core/styles.zig").Styles;
/// The styles file's format (#957): `load`, `loadTheme`, `FileOf`,
/// `audit`, its bounds.
pub const styles = @import("core/styles.zig");
/// A styles file read again as it changes, its last good set kept and
/// what's wrong shown in an error bar (#957).
pub const LiveStyles = @import("builder/live_styles.zig").LiveStyles;
/// The contrast audit's pairs as JSON, for tools outside Zig.
pub const theme_pairs = @import("core/theme_pairs.zig");
/// A widget ID (`Ui.Frame.id`).
pub const Id = @import("core/id.zig").Id;
/// What an interactive region responds to (`Ui.Frame.interact`).
pub const Sense = @import("core/input.zig").Sense;
/// How a widget is being interacted with this frame (`Ui.Frame.interact`).
pub const Interaction = @import("core/input.zig").Interaction;
/// Rows and columns of boxes: build nodes, `solve`, draw at `rect`.
/// Drag and drop: payloads, drops, and `uris` for dropped files
/// (`Frame.dragSource`, `Frame.dropTarget`).
pub const drag = @import("core/drag.zig");
pub const layout = @import("core/layout.zig");
/// Screens composed as chains on one node model: a generic `set`,
/// messages to `App.update`, bindings to the app's fields, grid
/// children placed automatically (#848).
pub const builder = @import("builder/builder.zig");
/// Actions: one command for menus, the palette, shortcuts and the
/// desktop, heard once a frame (`action.dispatch`).
pub const action = @import("core/action.zig");
/// A command the app can run: name, label, shortcut, enabled, checked.
pub const Action = action.Action;
/// A key with its modifiers: an action's shortcut ("Ctrl+S").
pub const Shortcut = action.Shortcut;
/// The tray icon a frame shows (`Frame.tray`): title, icon, tooltip,
/// status, a menu of `widgets.menu.Item`s.
pub const Tray = Ui.Tray;
/// Widgets: label, rich label (spans, links, selectable), icon, image, separator, spacer, button, checkbox,
/// switch, radio, slider, progress, text input, text area, popup, menus (context,
/// dropdown, menu bar), dialog, tooltip, split, panel, tabs, status bar,
/// list, palette, the window's title bar (`widgets/widgets.zig`).
pub const widgets = @import("widgets/widgets.zig");
/// The semantic tree: what each widget is, says, how it is and where;
/// built with `Frame.describe`, kept in `Ui.semantics`, printed by `write`.
pub const semantics = @import("core/semantics.zig");
/// Input validation: rules as plain values (`Rule`), checked by `check`
/// and `checkAll` into zod-style `Issue`s (path, code, rule).
pub const validate = @import("core/validate.zig");
/// A form over a struct of values: rules by path, checks across fields,
/// external errors, touched and edited state, when errors show, submit
/// (`widgets/form.zig`; `widgets.formErrors` lists its errors).
pub const Form = @import("widgets/form.zig").Form;
/// What a form says about its errors and fields: `Show`, `Source`,
/// `Error`, `External`, `FieldOptions`.
pub const form = @import("widgets/form.zig");
/// Performance numbers for the debug server's `stats`: frame times, a
/// counting allocator for an app's areas, the app's `Hook` (`Ui.stats_hook`).
pub const stats = @import("core/stats.zig");
/// The app's timers, watched fds and posts from other threads, heard in
/// frames (`Ui.sources`, `Ui.post`).
pub const Sources = @import("core/Sources.zig");
/// Reactive values (#834): a value set from any thread that builds again
/// only the windows that read it (`State`), and one computed from others
/// (`Derived`); `core/state.zig`.
pub const state = @import("core/state.zig");
/// A value set from any thread; frames reading it are built again when
/// it changes (`state.State`).
pub const State = state.State;
/// A value computed from others, again only when one moved
/// (`state.Derived`).
pub const Derived = state.Derived;
/// Data loaded from a server by key, as frames read it (#835): loading,
/// loaded, stale, failed, retried, mutations rolled back when refused
/// (`core/Resource.zig`).
pub const Resource = @import("core/Resource.zig").Resource;
/// An app's own work off the frame thread, its progress and result heard
/// in frames (a startup splash; #1022): `core/Task.zig`.
pub const Task = @import("core/Task.zig").Task;
/// What a `Task`'s function reports through, and what frames read of it.
pub const task = @import("core/Task.zig");
/// Why a `Resource` key has no value: the fetch didn't start, the
/// network failed, the status wasn't 2xx, or the body didn't parse.
pub const ResourceFailure = @import("core/Resource.zig").Failure;
/// Values that move over time (`Ui.Frame.animate`): curves (`Curve`,
/// `Bezier`) and their state.
pub const animate = @import("core/animate.zig");
/// The user's locale and their language's direction (`core/locale.zig`).
pub const locale = @import("core/locale.zig");
/// Translated strings from gettext `.mo` catalogs (#441).
pub const gettext = @import("core/gettext.zig");
/// CLDR's plural categories for a language (#441).
pub const plural = @import("core/plural.zig");
/// Numbers as a language writes them (#442).
pub const number = @import("core/number.zig");
/// A locale's dates and numbers from CLDR (#442).
pub const cldr = @import("core/cldr.zig");
/// Draw commands (rects, borders, shadows, lines, images, paths, glyphs, clips): what widgets make and renderers draw.
pub const DrawList = @import("render/DrawList.zig");
/// Dirty rectangles: what changes between two draw lists (`damage.diff`),
/// for a renderer of its own or a benchmark.
pub const damage = @import("render/damage.zig");
/// Transforms on any subtree (#954): `matrixAt`, `usable`, `groupBounds`.
pub const transform = @import("render/transform.zig");
/// Vector paths for the draw list's `path` command: segments (`Builder`:
/// lines, curves, arcs), fills, strokes, gradients, transforms.
pub const path = @import("render/path.zig");
/// A color: straight sRGB with alpha (`Color.hex`, `Color.hexa`).
pub const Color = @import("render/color.zig").Color;
/// A color as hue, saturation and value (`Color.toHsv`, `Color.fromHsv`).
pub const Hsv = @import("render/color.zig").Hsv;
/// CPU pixel buffer, premultiplied ARGB8888 (`pack` turns a `Color` into
/// a pixel); what a headless window's frames are drawn into.
pub const Bitmap = @import("render/Bitmap.zig");
/// PNG files written from a `Bitmap` (`png.encode`: 8-bit RGBA, stored
/// DEFLATE) and read back (`png.decode`); `media.png` is the full decoder.
pub const png = @import("render/png.zig");
/// Draw lists written as PDF pages (`pdf_writer.write`): vector paths,
/// groups, gradients, images, and text in embedded font subsets.
pub const pdf_writer = @import("render/pdf_writer.zig");
/// For apps' tests: `testing.golden.expectMatchesFile(bitmap, path)`
/// compares a headless window's frame with a reviewed PNG in the app's
/// tree (written when missing; `ZUI_UPDATE_GOLDENS=1` updates it; on a
/// mismatch the actual image and a diff are written beside it).
pub const testing = struct {
    /// Golden-image checks (render/golden.zig).
    pub const golden = @import("render/golden.zig");
    const finder = @import("core/finder.zig");
    /// Nodes found in the semantic tree by role, label, state (`core/finder.zig`, #683).
    pub const Finder = finder.Finder;
    pub const Query = finder.Query;
    pub const click = finder.click;
    pub const rightClick = finder.rightClick;
    pub const doubleClick = finder.doubleClick;
    pub const hover = finder.hover;
    pub const press = finder.press;
    pub const typeText = finder.typeText;
    pub const focus = finder.focus;
    const auditor = @import("core/audit.zig");
    /// A frame's accessibility audit: names, target sizes, contrast as
    /// drawn, focus order (`core/audit.zig`, #684).
    pub const audit = auditor.audit;
    pub const AuditInput = auditor.Input;
    pub const AuditFindings = auditor.Findings;
    pub const AuditFinding = auditor.Finding;
    pub const AuditRule = auditor.Rule;
    const perf = @import("core/perf_audit.zig");
    /// A performance audit of frames' times (`core/perf_audit.zig`,
    /// #1145): `perfAudit(arena, &ui.frame_times, .{})`, diagnostics 4xxx.
    pub const perfAudit = perf.ofTimes;
    pub const PerfOptions = perf.Options;
};
/// Contrast and gamma for glyph coverage (`Ui.glyphs.contrast`): text as heavy dark on light as light on dark.
pub const TextContrast = @import("render/TextContrast.zig");
/// An OpenType/TrueType font parsed from its bytes (`Font.parse`).
pub const Font = @import("font/Font.zig");
/// Bundled fonts, system font discovery and font names.
pub const fonts = struct {
    const bundled = @import("font/bundled.zig");
    /// JetBrains Mono Regular, OFL 1.1.
    pub const mono = bundled.mono;
    /// JetBrains Mono Bold, OFL 1.1 (`text.Styles.bold`).
    pub const mono_bold = bundled.mono_bold;
    /// JetBrains Mono Italic, OFL 1.1 (`text.Styles.italic`).
    pub const mono_italic = bundled.mono_italic;
    /// Inter Regular, OFL 1.1.
    pub const sans = bundled.sans;
    /// Inter SemiBold, OFL 1.1 (`text.Styles.semibold`).
    pub const sans_semibold = bundled.sans_semibold;
    /// #1026: fonts loaded at run time (`font/loaded.zig`).
    pub const load = @import("font/loaded.zig").load;
    pub const loadFile = @import("font/loaded.zig").loadFile;
    pub const Loaded = @import("font/loaded.zig").Loaded;
    pub const LoadOptions = @import("font/loaded.zig").Options;
    /// Inter Bold, OFL 1.1 (`text.Styles.bold`).
    pub const sans_bold = bundled.sans_bold;
    /// Inter in its three weights as a `Ui`'s widget font (`font/sans.zig`).
    /// `Ui.run` sets one up itself when the app sets no `ui.faces` (#888).
    pub const Sans = @import("font/sans.zig").Sans;
    /// System fonts: scan, catalog, a font setting to a fallback list.
    pub const discovery = @import("font/discovery.zig");
    /// Family and style names from a font's `name` table.
    pub const names = @import("font/names.zig");
    /// Color glyphs (emoji): CBDT/CBLC images, COLR layers and CPAL palettes.
    pub const color = @import("font/color.zig");
};
/// Text: measuring and drawing (`Face`, `width`, `lineMetrics`), shaped
/// runs, hit testing, wrapping, and Unicode (`utf8`, `grapheme`, `bidi`,
/// `linebreak`, `category`), fuzzy matching.
pub const text = @import("text/text.zig");
/// Dates and times, after Temporal: `PlainDate`, `PlainTime`,
/// `PlainDateTime`, `Duration`, ISO weeks, ISO 8601 text (`iso`), and
/// time zones (`Instant`, `Zone` from TZif files, `ZonedDateTime`).
pub const time = @import("time/time.zig");
/// Vector icons generated into Zig: `Icon`, `Shape`, the bundled
/// Lucide set (`icons.lucide.folder`), drawn by `widgets.icon`.
pub const icons = @import("icons/icons.zig");
/// A vector icon (`icons.Icon`): shapes on its set's grid.
pub const Icon = icons.Icon;
/// Decoders for what apps open: compressed streams (`inflate`), images
/// (`png`, `jpeg`, `gif`, `svg`) and documents (`pdf`).
pub const media = struct {
    /// Any file the decoders below read, by its signature: `sniff`, and
    /// `load` into a `Media` (an image, an animation, an SVG, a PDF).
    pub const Kind = @import("media/load.zig").Kind;
    pub const Media = @import("media/load.zig").Media;
    /// A file built in by `assetSet` (#881).
    pub const Embedded = @import("media/load.zig").Embedded;
    pub const LoadOptions = @import("media/load.zig").Options;
    pub const LoadError = @import("media/load.zig").Error;
    pub const sniff = @import("media/load.zig").sniff;
    /// #966: `sniff` with a file name as a hint (a TGA without its footer).
    pub const sniffNamed = @import("media/load.zig").sniffNamed;
    pub const load = @import("media/load.zig").load;
    /// #1099: `load` over a `Source`.
    pub const loadSource = @import("media/load.zig").loadSource;
    /// #1099: media's bytes at an offset: memory, or a local file through a block cache or mapped.
    pub const Source = @import("media/source.zig").Source;
    pub const source = @import("media/source.zig");
    /// An image shrunk within a side, as the renderer shrinks it (#1024).
    pub const thumbnail = @import("media/thumbnail.zig").thumbnail;
    /// #470: a picture or an SVG drawn into a square icon of a side.
    pub const iconAt = @import("media/thumbnail.zig").iconAt;
    /// DEFLATE and zlib streams, decompressed within a size limit.
    pub const inflate = @import("media/inflate.zig");
    /// PNG files decoded to premultiplied pixels (`png.decode`).
    pub const png = @import("media/png.zig");
    /// JPEG files (baseline and progressive) decoded to pixels, turned
    /// as their Exif orientation says (`jpeg.decode`).
    pub const jpeg = @import("media/jpeg.zig");
    /// GIF files, still or animated, decoded to whole frames.
    pub const gif = @import("media/gif.zig");
    /// BMP files (and the bitmaps in ICO and CUR) decoded to pixels.
    pub const bmp = @import("media/bmp.zig");
    /// #965: QOI images.
    pub const qoi = @import("media/qoi.zig");
    /// #815: WAV sounds as float samples (`Pcm`), for `zui.Audio`.
    pub const wav = @import("media/wav.zig");
    /// #972: Radiance HDR images, tone-mapped (or as linear light).
    pub const hdr = @import("media/hdr.zig");
    /// #970: DDS textures, their top mip.
    pub const dds = @import("media/dds.zig");
    /// #968: PSD and PSB images, their merged image.
    pub const psd = @import("media/psd.zig");
    /// #971: OpenEXR images, tone-mapped (or as linear light).
    pub const exr = @import("media/exr.zig");
    /// #972: the tone curve HDR decoders share.
    pub const tonemap = @import("media/tonemap.zig");
    /// #967: Netpbm images.
    pub const pnm = @import("media/pnm.zig");
    /// #966: TGA images.
    pub const tga = @import("media/tga.zig");
    /// #973: XPM and XBM images.
    pub const xpm = @import("media/xpm.zig");
    /// #963: TIFF images.
    pub const tiff = @import("media/tiff.zig");
    /// ICO and CUR files: the image nearest a size decoded.
    pub const ico = @import("media/ico.zig");
    pub const icns = @import("media/icns.zig");
    pub const heif = @import("media/heif.zig");
    /// ZIP archives: stored and Deflate entries, ZIP64, OPC pieces.
    pub const zip = @import("media/zip.zig");
    /// XPS and OpenXPS documents (`xps.Package.open`); `pdf.Document.openXps`
    /// pages through them as a PDF's.
    pub const xps = @import("media/xps/xps.zig");
    /// DjVu documents (#980, `djvu.Document.open`); `pdf.Document.openDjvu`
    /// pages through them as a PDF's.
    pub const djvu = @import("media/djvu/djvu.zig");
    /// PostScript and EPS (#978): previews, and a Level 2 interpreter's
    /// first page; `pdf.Document.openPs` pages through it as a PDF's.
    pub const ps = @import("media/ps/ps.zig");
    /// JPEG XL (#974): bare codestreams and the container; lossless
    /// Modular images so far.
    pub const jxl = @import("media/jxl/jxl.zig");
    /// WebP files, lossy and lossless, still or animated.
    pub const webp = @import("media/webp.zig");
    /// #982: video files: `Video` (tracks, poster, packets), `video.Player` (playback); #985: VP8 in WebM and
    /// Matroska.
    pub const video = @import("media/video.zig");
    /// #982: a video file opened: its tracks, poster and packets (`video.Video`).
    pub const Video = video.Video;
    /// #984: Matroska and WebM files' tracks and packets.
    pub const mkv = @import("media/mkv.zig");
    /// #983: MP4 and QuickTime: tracks and packets.
    pub const mp4 = @import("media/mp4.zig");
    /// #995: WebVTT, SubRip and Matroska text tracks.
    pub const subtitles = @import("media/subtitles.zig");
    /// #990: the Ogg container: its streams' packets, Opus, Vorbis, FLAC and Theora headers.
    pub const ogg = @import("media/ogg.zig");
    /// #1095: FLAC decoded to samples (`decode`, `decodeContainer`, `seekOffset`).
    pub const flac = @import("media/flac.zig");
    /// #1096: MP3 decoded to samples (`decode`, `probe`, `seekOffset`; `layer3`: the frame decoder).
    pub const mp3 = @import("media/mp3/mp3.zig");
    /// #991: Vorbis I: `Decoder`, the packet decoder (its headers, then a packet at a time); `file.decode`, a whole
    /// Ogg, WebM or Matroska file.
    pub const vorbis = @import("media/vorbis/vorbis.zig");
    /// #992: AAC-LC decoded to samples (`decode`: ADTS, MP4, Matroska; `Decoder`: a raw data block at a time).
    pub const aac = @import("media/aac/aac.zig");
    /// #990: Opus: packets (`opus.Decoder`), files as sounds (`opus.file.decode`), framing (`opus.packet`).
    pub const opus = struct {
        pub const Decoder = @import("media/opus/opus.zig").Decoder;
        pub const max_packet_samples = @import("media/opus/opus.zig").max_packet_samples;
        pub const packet = @import("media/opus/packet.zig");
        pub const file = @import("media/opus/file.zig");
        /// #1100: Ogg Opus decoded from a `media.Source` as it's played (`zui.Streamed` plays one).
        pub const Stream = @import("media/opus/stream.zig").Stream;
    };
    /// #985: VP8 frames (`vp8.Decoder`), WebP's lossy ones too.
    pub const vp8 = @import("media/vp8.zig");
    /// #986: VP9 frames (`vp9.Decoder`), WebM's and MP4's VP9 videos.
    pub const vp9 = @import("media/vp9/vp9.zig");
    /// ICC color profiles (matrix/TRC and gray) made sRGB: what PNG,
    /// JPEG and PDF images' embedded profiles go through.
    pub const icc = @import("media/icc.zig");
    /// An animated image: whole frames with delays (`Animation.at`), as
    /// `gif.decode` gives and `widgets.animation` plays.
    pub const Animation = @import("media/animation.zig").Animation;
    /// A small XML reader: elements, attributes and text as a tree.
    pub const xml = @import("media/xml.zig");
    /// SVG documents drawn as vector paths, sharp at any size
    /// (`svg.parse`, `Document.draw`).
    pub const svg = @import("media/svg.zig");
    /// PDF documents: pages drawn as vector paths at any zoom, and their
    /// text (`pdf.Document.open`, `page`, `Page.draw`, `Page.text`).
    pub const pdf = @import("media/pdf/pdf.zig");
    /// JPEG 2000: JP2 files and raw codestreams (`jpeg2000.decode`;
    /// `decodeRaw` for the components as coded).
    pub const jpeg2000 = @import("media/jpeg2000/jpeg2000.zig");
};
/// A window with no screen: frames drawn into memory, input injected.
/// For tests and agents; `Ui.run` takes it like a real window.
pub const headless = struct {
    /// The headless window (platform/headless/Window.zig).
    pub const Window = @import("platform/headless/Window.zig");
};

/// The debug server: JSON-RPC over a Unix socket for tests and agents
/// (set `Ui.debug`).
pub const DebugServer = @import("debug/Server.zig");
/// Debug tools (#942): the log ring debug clients read (`debug.logFn`
/// for `std_options.logFn`, or `debug.record` from an app's own).
pub const debug = @import("debug/debug.zig");

/// The Wayland backend, for apps that connect themselves (a socket of
/// their own, a test compositor); most use `Window`.
pub const wayland = struct {
    /// A connection to a compositor: the wire protocol over its socket.
    pub const Connection = @import("platform/wayland/Connection.zig");
    /// A top-level window on a Wayland compositor.
    pub const Window = @import("platform/wayland/Window.zig");
};

/// The X11 backend (#789), for apps that connect themselves or want
/// X11 alone; most use `Window`, which picks it when there's no
/// Wayland.
pub const x11 = struct {
    /// A connection to an X server: `$DISPLAY`, the setup, requests and
    /// what the server sends.
    pub const Connection = @import("platform/x11/Connection.zig");
    /// A top-level window on an X server.
    pub const Window = @import("platform/x11/Window.zig");
};

/// D-Bus, the desktop's message bus (Linux): portals, accessibility and
/// notifications talk over it.
pub const dbus = struct {
    /// One connection to a bus: calls, replies, signals, exported
    /// objects, fds passed along (`Connection.openSession`).
    pub const Connection = @import("platform/dbus/Connection.zig");
    /// The wire format: signatures, names, `Writer` and `Reader` for
    /// bodies, messages.
    pub const wire = @import("platform/dbus/wire.zig");
};

/// The AT-SPI2 bridge: the semantic tree for Linux screen readers (Orca)
/// over the accessibility bus. Open one and set `Ui.accessibility`.
pub const atspi = struct {
    /// The connection to the accessibility bus and the objects it answers
    /// for (`Bridge.open`, `Bridge.poll`).
    pub const Bridge = @import("platform/atspi/Bridge.zig");
    /// AT-SPI's roles and states, and how zui's map onto them.
    pub const roles = @import("platform/atspi/roles.zig");
};

/// The desktop portals (xdg-desktop-portal, Linux), over the session
/// bus `Ui.connectDesktop` opens: settings, opening links, file dialogs, keeping awake,
/// notifications, one instance per app.
pub const portal = struct {
    /// The session bus connection the portals are reached over
    /// (`Ui.desktop`), polled by `Ui.run`.
    pub const Desktop = @import("platform/portal/Desktop.zig");
    /// The Settings portal's replies read into `System` (`Ui.system`).
    pub const settings = @import("platform/portal/settings.zig");
    /// Opening links and files in their default apps: which links pass
    /// (`check`), how an open went (`Opened`, `Frame.opened`).
    pub const open_uri = @import("platform/portal/open_uri.zig");
    /// Open, save and folder dialogs (`Frame.chooseFile`): what they
    /// show (`Options`, `Filter`), what they chose (`Chosen`, `Frame.chosen`).
    pub const file_chooser = @import("platform/portal/file_chooser.zig");
    /// Picking a color from the screen (`Frame.pickColor`): whether the
    /// portal can (`Frame.canPickColor`), what was picked (`Picked`,
    /// `Frame.picked_colors`).
    pub const screenshot = @import("platform/portal/screenshot.zig");
    /// Printing (#812): the print dialog's answer (`Prepared`, its
    /// `PageSetup`), what was printed (`Printed`); `Frame.print`.
    pub const print = @import("platform/portal/print.zig");
    /// What an app holds off while it works (`Frame.keepAwake`).
    pub const inhibit = @import("platform/portal/inhibit.zig");
    /// Notifications outside the window (`Frame.notify`): what one
    /// says, its limits, the actions picked (`Frame.notification_actions`).
    pub const notification = @import("platform/portal/notification.zig");
    /// One instance per app (`Ui.singleInstance`): what another launch
    /// asks (`Activation`, `Frame.activations`), the object path.
    pub const application = @import("platform/portal/application.zig");
    /// The tray icon (`Frame.tray`): a StatusNotifierItem and its
    /// dbusmenu, what the host may ask, what the user did (`Event`).
    pub const tray = @import("platform/portal/tray.zig");
};

/// Where an app keeps its files: config, data, cache and state
/// directories per app id (XDG on Linux), made on demand (`paths.dirs`,
/// `paths.create`).
pub const paths = @import("platform/paths.zig");
/// The user's recent files (#1023): freedesktop's recently-used.xbel.
pub const recent = @import("platform/recent.zig");
/// App ids (#1031): `app_id.valid`, the reverse-DNS rule every backend's
/// `setAppId` checks, for an app checking an id it reads from a file.
pub const app_id = @import("platform/app_id.zig");
/// Clipboard formats: MIME type names (`text`, `html`, `png`, `jpeg`),
/// `Item` for `Frame.copyData`, `Data` from `Frame.pasteData`, `valid`.
pub const clipboard = @import("platform/formats.zig");

/// A small typed settings store in a text file the user can edit:
/// read with budgets, saved atomically (`Settings.load`, `save`).
pub const Settings = @import("core/Settings.zig");
/// An app's state, a plain struct, kept in a JSON file: typed,
/// versioned (upgrade functions from older shapes), saved atomically
/// after changes, a file that doesn't read kept aside (#838,
/// `Persisted.load`, `changed`, `poll`, `save`).
pub const Persisted = @import("core/Persisted.zig").Persisted;
/// #1135: an app's typed back stack of screens (`core/router.zig`).
pub const Router = @import("core/router.zig").Router;
/// #1140: what zui tells an app author is wrong, one record (`core/diagnostic.zig`).
pub const Diagnostic = @import("core/diagnostic.zig").Diagnostic;
pub const diagnostic = @import("core/diagnostic.zig");
pub const Routes = @import("core/router.zig").Routes;
/// Undo and redo of an app's own changes, as commands grouped into
/// steps; the Edit menu and Ctrl+Z go to a focused text widget first
/// (#837, `History.do`, `undo`, `redo`, `actions`, `edit`).
pub const History = @import("core/History.zig").History;
/// `History`'s helpers: `opOf` (the edit op of an action `History.actions`
/// gave), `Options`.
pub const history = @import("core/History.zig");
/// A sign-in's life for screens to read: signed out, signing in,
/// signed in, refreshing before expiry, expired; kept in the keyring
/// (#836, `Session.restore`, `signIn`, `update`, `accessToken`).
pub const Session = @import("core/Session.zig");
/// Media by name, loaded once off the frame thread and shared (#880,
/// `Ui.assets`, `Frame.asset`).
pub const Assets = @import("core/Assets.zig");
/// #815: sound out: `Audio` (a mixer and an audio thread to the desktop's sound server), `Pcm`, `Sound`, `Voice`.
pub const audio = @import("audio/audio.zig");
/// #815: an app's sound out: sounds and streams mixed and played through the desktop's sound server.
pub const Audio = audio.Audio;
/// #1100: a long sound decoded as it plays (`audio/streamed.zig`), from a `media.opus.Stream`.
pub const Streamed = @import("audio/streamed.zig").Streamed;

/// A window's size and maximized state saved in a `Settings` store and
/// given back at the next launch (`WindowState.load`, `apply`, `of`,
/// `save`).
pub const WindowState = @import("core/WindowState.zig");

/// The smallest and largest size an app allows its window
/// (`Window.setLimits`).
pub const WindowLimits = @import("platform/frame.zig").Limits;

/// Another app's window, as the compositor lists it for docks and task
/// bars (`Frame.foreignWindows`).
pub const ForeignWindow = @import("platform/frame.zig").ForeignWindow;

/// One of the compositor's outputs (a monitor, `Frame.outputs`).
pub const Output = @import("platform/frame.zig").Output;

/// A layer surface's options (#807: a panel, dock or on-screen display;
/// `WindowOptions.layer`), with its stack, keyboard and margins.
pub const Layer = @import("platform/frame.zig").Layer;

/// Where a session lock is (#808, `Frame.lockState`).
pub const LockState = @import("platform/frame.zig").LockState;

/// What the desktop says about how apps should look and behave
/// (`Ui.system`, `Frame.system`).
pub const System = Ui.System;

/// The system's window, what `Ui.run` draws into: on Linux Wayland's or
/// X11's, picked as it opens (`Window.openFromEnv`, #789: a union of the
/// two, `platform/system_window.zig`). Win32 and Cocoa come with zui
/// v1.0.
pub const Window = switch (@import("builtin").os.tag) {
    .linux => @import("platform/system_window.zig").Window,
    .windows => @import("platform/win32/Window.zig"),
    else => NoWindow,
};

/// `Window` on systems zui has no backend for yet: opening one is a
/// compile error in the app that does, while zui's other parts (text,
/// layout, the headless window) still build there.
const NoWindow = struct {
    /// Never returns: a compile error where it's called.
    pub fn openFromEnv(gpa: anytype, env: anytype, title: []const u8, diag: anytype) noreturn {
        _ = .{ gpa, env, title, diag };
        @compileError("zui has no window for this system yet: Linux (Wayland, X11) only until zui v1.0");
    }
    /// Never returns: as `openFromEnv` (#925).
    pub fn connectFromEnv(gpa: anytype, env: anytype, diag: anytype) noreturn {
        _ = .{ gpa, env, diag };
        @compileError("zui has no window for this system yet: Linux (Wayland) only until zui v1.0");
    }
};

test "#1031: zui.app_id.valid from an app: the ids setAppId takes" {
    try @import("std").testing.expect(app_id.valid("org.example.Notes"));
    for ([_][]const u8{ "", "notes", ".org.example", "org.1example", "org.ex ample" }) |id|
        try @import("std").testing.expect(!app_id.valid(id));
    const long: [app_id.max_len]u8 = @splat('a');
    try @import("std").testing.expect(!app_id.valid("a." ++ long));
}

test "#1032: zui.builder.shallow from an app: its own untrusted ZON checked before Zig's parser" {
    try builder.shallow(".{ .name = \"Notes\", .size = .{ 900, -600 } }", 8);
    try @import("std").testing.expectError(error.Malformed, builder.shallow(".{ .x = @import(\"f\") }", 8));
    try @import("std").testing.expectError(error.Malformed, builder.shallow(".{ .x = -.y }", 8));
    try @import("std").testing.expectError(error.TooDeep, builder.shallow(".{ .a = .{ .b = .{ .c = 1 } } }", 2));
}

test "#697: fonts.Sans gives a Ui Inter with its real SemiBold and Bold" {
    const std = @import("std");
    var ui = Ui.init(std.testing.allocator);
    defer ui.deinit();
    var sans: fonts.Sans = undefined;
    try sans.init(&ui);
    try std.testing.expectEqual(1, ui.faces.len);
    const st = ui.faces[0].styles.?;
    try std.testing.expect(st.semibold.?.font == &sans.semibold and st.bold.?.font == &sans.bold);
    try std.testing.expect(st.semibold.?.id != ui.faces[0].id and st.bold.?.id != st.semibold.?.id);
}

test {
    @import("std").testing.refAllDecls(@This());
}

test {
    _ = @import("platform/wayland/wire.zig");
    _ = @import("platform/wayland/trace.zig");
    _ = @import("platform/x11/wire.zig");
    _ = @import("platform/pulse/wire.zig");
    if (@import("builtin").os.tag == .linux) _ = @import("platform/pulse/Client.zig");
    _ = @import("audio/audio.zig");
    _ = @import("audio/streamed.zig");
    _ = @import("media/opus/stream.zig");
    _ = @import("time/windows_zone.zig");
    _ = @import("platform/win32/dialog.zig");
    _ = @import("platform/win32/dragdrop.zig");
    _ = @import("platform/win32/instance.zig");
    _ = @import("platform/win32/services.zig");
    _ = @import("platform/win32/tray.zig");
    _ = @import("platform/win32/print.zig");
    _ = @import("platform/win32/uia.zig");
    _ = @import("platform/win32/uia_text.zig");
    if (@import("builtin").os.tag == .windows) _ = @import("platform/win32/uia_provider.zig");
    if (@import("builtin").os.tag == .windows) _ = @import("platform/win32/Desktop.zig");
    if (@import("builtin").os.tag == .windows) _ = @import("platform/win32/ole.zig");
    _ = @import("platform/x11/auth.zig");
    _ = @import("platform/x11/xkb.zig");
    _ = @import("platform/x11/xinput.zig");
    _ = @import("platform/x11/resources.zig");
    _ = @import("platform/x11/randr.zig");
    _ = @import("platform/x11/ewmh.zig");
    _ = @import("platform/x11/popup.zig");
    _ = @import("platform/x11/xim.zig");
    _ = @import("platform/x11/xdnd.zig");
    _ = @import("platform/event.zig");
    _ = @import("platform/headless/Window.zig");
    _ = @import("platform/wall_timer.zig");
    _ = @import("platform/cursor.zig");
    _ = @import("platform/frame.zig");
    _ = @import("core/WindowState.zig");
    _ = @import("platform/app_id.zig");
    _ = @import("platform/formats.zig");
    _ = @import("core/wake.zig");
    _ = @import("core/touch.zig");
    _ = @import("net/Net.zig");
    _ = @import("net/sse.zig");
    _ = @import("net/websocket.zig");
    _ = @import("net/hpack.zig");
    _ = @import("net/h2.zig");
    _ = @import("net/sockets.zig");
    _ = @import("net/oauth.zig");
    _ = @import("net/SignIn.zig");
    _ = @import("net/test_server.zig");
    _ = @import("core/Sources.zig");
    _ = @import("core/state.zig");
    _ = @import("core/Resource.zig");
    _ = @import("core/asset_cache.zig");
    _ = @import("core/router.zig");
    _ = @import("core/diagnostic.zig");
    _ = @import("core/counts.zig");
    _ = @import("core/profile.zig");
    _ = @import("core/perf_audit.zig");
    _ = @import("core/inspect.zig");
    _ = @import("core/dev_state.zig");
    _ = @import("core/stats.zig");
    _ = @import("core/animate.zig");
    _ = @import("core/locale.zig");
    _ = @import("core/gettext.zig");
    _ = @import("core/plural.zig");
    _ = @import("core/number.zig");
    _ = @import("core/cldr.zig");
    _ = @import("widgets/table.zig");
    _ = @import("widgets/ellipse.zig");
    _ = @import("widgets/drop_zone.zig");
    _ = @import("widgets/captions.zig");
    _ = @import("widgets/video_player.zig");
    _ = @import("widgets/audio_player.zig");
    _ = @import("core/Task.zig");
    _ = @import("media/thumbnail.zig");
    _ = @import("icons/icons.zig");
    _ = @import("icons/iconify.zig");
    _ = @import("time/time.zig");
    _ = @import("media/inflate.zig");
    _ = @import("media/load.zig");
    _ = @import("media/source.zig");
    _ = @import("media/video.zig");
    _ = @import("media/test_video.zig");
    _ = @import("media/mkv.zig");
    _ = @import("media/png.zig");
    _ = @import("media/jpeg.zig");
    _ = @import("media/animation.zig");
    _ = @import("media/gif.zig");
    _ = @import("media/icc.zig");
    _ = @import("media/bmp.zig");
    _ = @import("media/qoi.zig");
    _ = @import("media/wav.zig");
    _ = @import("media/flac.zig");
    _ = @import("media/mp3/mp3.zig");
    _ = @import("media/vorbis/vorbis.zig");
    _ = @import("media/vorbis/file.zig");
    _ = @import("media/aac/aac.zig");
    _ = @import("media/hdr.zig");
    _ = @import("media/dds.zig");
    _ = @import("media/psd.zig");
    _ = @import("media/exr.zig");
    _ = @import("media/tonemap.zig");
    _ = @import("media/pnm.zig");
    _ = @import("media/tga.zig");
    _ = @import("media/xpm.zig");
    _ = @import("media/tiff.zig");
    _ = @import("media/ico.zig");
    _ = @import("media/icns.zig");
    _ = @import("media/heif.zig");
    _ = @import("media/zip.zig");
    _ = @import("media/xps/xps.zig");
    _ = @import("media/djvu/djvu.zig");
    _ = @import("media/ps/ps.zig");
    _ = @import("media/ps/scan.zig");
    _ = @import("media/ps/interp.zig");
    _ = @import("media/av1/av1.zig");
    _ = @import("media/h264/h264.zig");
    _ = @import("media/hevc/hevc.zig");
    _ = @import("media/jxl/jxl.zig");
    _ = @import("media/webp.zig");
    _ = @import("media/vp8l.zig");
    _ = @import("media/vp8.zig");
    _ = @import("media/vp8_inter.zig");
    _ = @import("media/isobmff.zig");
    _ = @import("media/mp4.zig");
    _ = @import("media/subtitles.zig");
    _ = @import("media/ogg.zig");
    _ = @import("media/xml.zig");
    _ = @import("media/svg.zig");
    _ = @import("media/pdf/syntax.zig");
    _ = @import("media/pdf/filters.zig");
    _ = @import("media/pdf/ccitt.zig");
    _ = @import("media/pdf/jbig2.zig");
    _ = @import("media/pdf/File.zig");
    _ = @import("media/pdf/crypt.zig");
    _ = @import("media/pdf/type1.zig");
    _ = @import("media/pdf/encodings.zig");
    _ = @import("media/pdf/cmap.zig");
    _ = @import("media/pdf/font.zig");
    _ = @import("media/pdf/function.zig");
    _ = @import("media/pdf/colorspace.zig");
    _ = @import("media/pdf/image.zig");
    _ = @import("media/pdf/content.zig");
    _ = @import("media/pdf/pdf.zig");
    _ = @import("media/mq.zig");
    _ = @import("media/jpeg2000/jpeg2000.zig");
    _ = @import("media/jpeg2000/codestream.zig");
    _ = @import("media/jpeg2000/tier2.zig");
    _ = @import("media/jpeg2000/tier1.zig");
    _ = @import("media/jpeg2000/dwt.zig");
    _ = @import("media/vp9/header.zig");
    _ = @import("media/vp9/probs.zig");
    _ = @import("media/vp9/transform.zig");
    _ = @import("media/vp9/intra.zig");
    _ = @import("media/vp9/tile.zig");
    _ = @import("media/vp9/loopfilter.zig");
    _ = @import("media/vp9/adapt.zig");
    _ = @import("media/vp9/decode.zig");
    _ = @import("media/vp9/inter.zig");
    _ = @import("media/vp9/intermode.zig");
    _ = @import("media/vp9/vp9.zig");
    _ = @import("media/opus/range.zig");
    _ = @import("media/opus/packet.zig");
    _ = @import("media/opus/silk.zig");
    _ = @import("media/opus/celt.zig");
    _ = @import("media/opus/opus.zig");
    _ = @import("media/opus/file.zig");
    _ = media.opus.Decoder.init(1);
    _ = &media.opus.file.decode;
    _ = &media.opus.packet.parse;
    _ = @import("core/drag.zig");
    _ = @import("core/action.zig");
    _ = @import("core/theme.zig");
    _ = @import("core/theme_pairs.zig");
    _ = @import("core/scroll.zig");
    _ = @import("core/id.zig");
    _ = @import("core/store.zig");
    _ = @import("core/input.zig");
    _ = @import("core/focus_group.zig");
    _ = @import("platform/key.zig");
    _ = @import("platform/wayland/xkb.zig");
    _ = @import("platform/wayland/keyboard.zig");
    _ = @import("platform/wayland/files.zig");
    _ = @import("platform/wayland/xcursor.zig");
    _ = @import("platform/wayland/dead_keys.zig");
    _ = @import("platform/dbus/wire.zig");
    _ = @import("platform/dbus/ime.zig");
    _ = @import("platform/atspi/roles.zig");
    _ = @import("platform/portal/settings.zig");
    _ = @import("platform/portal/open_uri.zig");
    _ = @import("platform/portal/inhibit.zig");
    _ = @import("platform/portal/notification.zig");
    _ = @import("platform/portal/application.zig");
    _ = @import("platform/portal/file_chooser.zig");
    _ = @import("platform/portal/screenshot.zig");
    _ = @import("platform/portal/print.zig");
    _ = @import("platform/portal/tray.zig");
    _ = @import("platform/portal/secrets.zig");
    _ = @import("core/tray.zig");
    _ = @import("debug/log.zig");
    _ = @import("debug/events.zig");
    _ = @import("debug/discover.zig");
    _ = @import("debug/Values.zig");
    _ = @import("debug/Methods.zig");
    _ = @import("platform/recent.zig");
    _ = @import("debug/sock.zig");
    _ = @import("platform/win32/input.zig");
    _ = @import("platform/win32/system.zig");
    _ = @import("platform/win32/acl.zig");
    _ = @import("platform/win32/present.zig");
    _ = @import("platform/win32/child.zig");
    _ = @import("platform/win32/clipboard.zig");
    _ = @import("platform/win32/decor.zig");
    _ = @import("platform/win32/popup.zig");
    if (@import("builtin").os.tag == .windows) _ = @import("platform/win32/Window.zig");
    _ = @import("platform/atspi/text.zig");
    // Socket and window tests make Linux syscalls; wire format is portable.
    if (@import("builtin").os.tag == .linux) {
        _ = @import("debug/server_test.zig"); // Unix socket and epoll: Linux only
        _ = @import("debug/mcp_test.zig");
        _ = @import("debug/cli_test.zig"); // #945
        _ = @import("debug/dev.zig"); // #1149
        _ = @import("debug/docs_mcp.zig");
        _ = @import("platform/wayland/Connection.zig");
        _ = @import("platform/wayland/foreign.zig");
        _ = @import("platform/wayland/outputs.zig");
        _ = @import("platform/wayland/Window.zig");
        _ = @import("platform/x11/Connection.zig");
        _ = @import("platform/x11/atoms.zig");
        _ = @import("platform/x11/present.zig");
        _ = @import("platform/x11/cursor.zig");
        _ = @import("platform/x11/Window.zig");
        _ = @import("platform/x11/selection.zig");
        _ = @import("platform/system_window.zig");
        _ = @import("platform/x11/test_server.zig");
        _ = @import("platform/x11/test_xim.zig");
        _ = @import("platform/dbus/address.zig");
        _ = @import("platform/dbus/Connection.zig");
        _ = @import("platform/dbus/auth.zig");
        _ = @import("platform/dbus/Timedate.zig");
        _ = @import("platform/dbus/InputMethod.zig");
        _ = @import("platform/atspi/Bridge.zig");
        _ = @import("platform/portal/Desktop.zig");
        _ = @import("platform/portal/TrayItem.zig");
        _ = @import("platform/portal/GlobalShortcuts.zig");
        _ = @import("platform/portal/SecretService.zig");
    }
    _ = @import("render/color.zig");
    _ = @import("render/Bitmap.zig");
    _ = @import("render/filter.zig");
    _ = @import("render/blend.zig");
    _ = @import("render/TextContrast.zig");
    _ = @import("render/text_reference.zig");
    _ = @import("render/Rasterizer.zig");
    _ = @import("render/DrawList.zig");
    _ = @import("render/path.zig");
    _ = @import("render/transform.zig");
    _ = @import("render/software.zig");
    _ = @import("render/png.zig");
    _ = @import("render/pdf_writer.zig");
    _ = @import("render/golden.zig");
    _ = @import("builder/grid.zig");
    _ = @import("builder/builder.zig");
    _ = @import("builder/screen.zig");
    _ = @import("builder/live.zig");
    _ = @import("builder/watch.zig");
    _ = @import("builder/live_styles.zig");
    _ = @import("core/styles.zig");
    _ = @import("font/Font.zig");
    _ = @import("font/kern.zig");
    _ = @import("font/otl.zig");
    _ = @import("font/gsub.zig");
    _ = @import("font/gpos.zig");
    _ = @import("font/cff.zig");
    _ = @import("font/variations.zig");
    _ = @import("font/colr.zig");
    _ = @import("font/rasterize.zig");
    _ = @import("font/GlyphCache.zig");
    _ = @import("font/color.zig");
    _ = @import("font/bundled.zig");
    _ = @import("font/names.zig");
    _ = @import("font/discovery.zig");
    _ = @import("text/utf8.zig");
    _ = @import("text/grapheme.zig");
    _ = @import("text/bidi.zig");
    _ = @import("text/linebreak.zig");
    _ = @import("text/case.zig");
    _ = @import("text/category.zig");
    _ = @import("text/script.zig");
    _ = @import("text/joining.zig");
    _ = @import("text/orientation.zig");
    _ = @import("text/indic.zig");
    _ = @import("font/indic.zig");
    _ = @import("text/use.zig");
    _ = @import("font/use.zig");
    _ = @import("text/khmer.zig");
    _ = @import("font/khmer.zig");
    _ = @import("text/myanmar.zig");
    _ = @import("font/myanmar.zig");
    _ = @import("text/measure.zig");
    _ = @import("text/run.zig");
    _ = @import("text/hit.zig");
    _ = @import("text/wrap.zig");
    _ = @import("text/fuzzy.zig");
    _ = @import("core/Ui.zig");
    _ = @import("core/layout.zig");
    _ = @import("core/semantics.zig");
    _ = @import("core/validate.zig");
    _ = @import("core/value.zig");
    _ = @import("core/Persisted.zig");
    _ = @import("core/History.zig");
    _ = @import("core/Session.zig");
    _ = @import("widgets/label.zig");
    _ = @import("widgets/image_view.zig");
    _ = @import("widgets/pdf_view.zig");
    _ = @import("widgets/preview.zig");
    _ = @import("widgets/media_player.zig");
    _ = @import("widgets/start_screen.zig");
    _ = @import("widgets/gutter.zig");
    _ = @import("widgets/badge.zig");
    _ = @import("widgets/step_indicator.zig");
    _ = @import("widgets/segmented.zig");
    _ = @import("widgets/color_picker.zig");
    _ = @import("widgets/date_picker.zig");
    _ = @import("widgets/time_label.zig");
    _ = @import("widgets/toolbar.zig");
    _ = @import("widgets/expander.zig");
    _ = @import("widgets/view_stack.zig");
    _ = @import("widgets/navigation.zig");
    _ = @import("widgets/dock.zig");
    _ = @import("widgets/dock_layout.zig");
    _ = @import("widgets/menu_button.zig");
    _ = @import("widgets/search_field.zig");
    _ = @import("widgets/shortcut_label.zig");
    _ = @import("widgets/shortcut_field.zig");
    _ = @import("font/loaded.zig");
    _ = @import("platform/launch.zig");
    _ = @import("widgets/shortcuts_dialog.zig");
    _ = @import("core/finder.zig");
    _ = @import("core/audit.zig");
    _ = @import("widgets/preferences.zig");
    _ = @import("widgets/preferences_dialog.zig");
    _ = @import("widgets/about.zig");
    _ = @import("widgets/field.zig");
    _ = @import("widgets/form.zig");
    _ = @import("widgets/progress.zig");
    _ = @import("widgets/rich_label.zig");
    _ = @import("widgets/info_bar.zig");
    _ = @import("widgets/find_bar.zig");
    _ = @import("widgets/list.zig");
    _ = @import("widgets/palette.zig");
    _ = @import("widgets/combobox.zig");
    _ = @import("widgets/icon.zig");
    _ = @import("widgets/image.zig");
    _ = @import("widgets/separator.zig");
    _ = @import("widgets/widgets.zig");
    _ = @import("widgets/common.zig");
    _ = @import("widgets/button.zig");
    _ = @import("widgets/check.zig");
    _ = @import("widgets/slider.zig");
    _ = @import("widgets/text_input.zig");
    _ = @import("widgets/number.zig");
    _ = @import("widgets/toast.zig");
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
