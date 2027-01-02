# Changelog

What changed in each release of zui. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html): before 1.0, a minor version (0.2.0)
may break the API, and a patch version (0.1.1) doesn't.

Sections are generated from the pull requests merged for each release, their change files or else their titles
(`tools/changelog.zig`, `.changes/README.md`); a note on a whole release can be written under `[Unreleased]` and goes
at the top of the next one.

## [Unreleased]

## [0.21.0] - 2027-01-02

### Added

- **media:** a byte source for large files, streamed Ogg Opus ([#1120](https://github.com/forinda/z-ui/pull/1120))
- **core:** accessible names from a node's contents, in the audit and the finders ([#1127](https://github.com/forinda/z-ui/pull/1127))
- **media:** AV1 and H.264 videos play, with their sound; an audio player ([#1113](https://github.com/forinda/z-ui/pull/1113))
- **media:** HEVC videos and HEIC images, from zui's own HEVC decoder ([#1116](https://github.com/forinda/z-ui/pull/1116))
- **media:** DjVu documents, PostScript and EPS ([#1117](https://github.com/forinda/z-ui/pull/1117))
- **media:** AV1 and H.264 videos play, with their sound; an audio player ([#1109](https://github.com/forinda/z-ui/pull/1109))
- **media:** HEVC videos and HEIC images, from zui's own HEVC decoder ([#1110](https://github.com/forinda/z-ui/pull/1110))
- **media:** DjVu documents, PostScript and EPS ([#1112](https://github.com/forinda/z-ui/pull/1112))
- **media:** FLAC, MP3, Vorbis and AAC-LC decoded; video frames decoded off the frame's thread ([#1107](https://github.com/forinda/z-ui/pull/1107))
- **media:** Opus files as sounds: Ogg Opus with its multistream families, and Opus in WebM, Matroska and MP4 (part of #990)
- **media:** the Opus decoder: packets of SILK, CELT and hybrid frames to 48 kHz, as libopus decodes them (part of #990)
- **media:** SILK resampled to 48 kHz as libopus does it, sample for sample (part of #990)
- **media:** Opus's CELT layer decoded, to within float rounding of libopus (part of #990)
- **media:** Opus's SILK layer decoded, sample for sample as libopus (part of #990)
- **media:** Opus packets framed and the range decoder, from RFC 6716 (part of #990)

### Fixed

- **debug:** scroll takes modifiers, as key does ([#1128](https://github.com/forinda/z-ui/pull/1128))
- **widgets:** a list's partly shown last row stays inside the list for the pointer and screen readers ([#1126](https://github.com/forinda/z-ui/pull/1126))
- **builder:** an app whose Msg is an empty enum builds ([#1121](https://github.com/forinda/z-ui/pull/1121))
- **media:** a one-class Vorbis classbook of many dimensions costs its partitions, not its dimensions (review of #1108)
- **media:** review of #1108: MP3 intensity stereo, seeks and padding; AAC range, noise and 7.1; FLAC, Vorbis, video
- **media:** Opus review: fragmented MP4 ends, mono from stereo SILK, concealment split, zui.media.opus public (part of #990)
- **media:** SILK concealment sample for sample as RFC 6716's reference decoder (part of #990)
- **media:** Opus files' ends worked out saturating, and padded packets held to the budget (part of #990)
- **media:** Opus concealment only in frames' lengths, never past the buffer asked for (part of #990)

## [0.20.0] - 2026-12-30

### Added

- **media:** zui.media.vp9 exported; a two-tile frame's every prefix tested ([#986](https://github.com/forinda/z-ui/pull/986))
- **media:** VP9 videos play: media.Video decodes WebM's V_VP9 and MP4's vp09 ([#986](https://github.com/forinda/z-ui/pull/986))
- **media:** VP9 inter frames: motion vector prediction, eight-tap and compound prediction ([#986](https://github.com/forinda/z-ui/pull/986))
- **media:** VP9 key frames decoded: tiles, intra prediction, inverse transforms, the loop filter ([#986](https://github.com/forinda/z-ui/pull/986))
- **media:** VP9 frame contexts and the compressed header's probability updates ([#986](https://github.com/forinda/z-ui/pull/986))
- **media:** VP9 superframes and uncompressed headers, the state carried between frames ([#986](https://github.com/forinda/z-ui/pull/986))
- **media:** VP9's tables generated from its specification ([#986](https://github.com/forinda/z-ui/pull/986))
- **media:** WebM and Matroska read: tracks, clusters, blocks, lacing, live streams ([#1084](https://github.com/forinda/z-ui/pull/1084))
- **media:** VP8 videos play (#985) ([#1085](https://github.com/forinda/z-ui/pull/1085))
- **media:** MP4 and QuickTime files read: tracks, sample tables, fragments, edit lists ([#1086](https://github.com/forinda/z-ui/pull/1086))
- **media:** subtitles and captions: WebVTT, SubRip and Matroska text tracks, drawn over a video ([#1087](https://github.com/forinda/z-ui/pull/1087))
- **widgets:** a video player: the poster, then frames by the clock, controls, keys and captions ([#1088](https://github.com/forinda/z-ui/pull/1088))
- **media:** Ogg files read: pages, streams and packets, Opus, Vorbis, FLAC and Theora headers ([#1089](https://github.com/forinda/z-ui/pull/1089))
- **win32:** screen readers read fields' text and lists' choices through UI Automation ([#1082](https://github.com/forinda/z-ui/pull/1082))

### Fixed

- **media:** review of #1092: each shown VP9 picture made pixels as it's decoded, before a hidden frame after it can take its buffer; every listed frame required; public declarations documented
- **media:** VP9 frames past max_pixels refused before their planes are allocated; a tile stops where its data ends ([#986](https://github.com/forinda/z-ui/pull/986))
- **win32:** UI Automation callbacks typed by the interface they return ([#1091](https://github.com/forinda/z-ui/pull/1091))
- **media:** review of #1083: a subtitle track's packets held to max_bytes
- **media:** review of #1083: MP4 boxes read whatever their order, Matroska lace times past an i64 refused, SubRip tags linear, packet text cut whole, seeks decoded in steps; the player's controls under its own id and redrawn after they act
- **media:** review of #1083: Matroska laces timed, late Tracks read; MP4 PCM only by the chunk, extended ftyp; Ogg times after lost pages; subtitle limits, order and tags; captions timed from the video's start; the player turns tracks, keeps captions in view and redraws at cue edges
- **media:** review of #1083: S_TEXT/WEBVTT cues keep their text, a failed player's clock stops, catching up starts from a keyframe and decodes a bounded amount a call, VP8 loop filter deltas kept unless updated, captions' widgets scoped apart

## [0.19.0] - 2026-12-30

### Added

- **build:** Windows packages: a .zip and an MSIX layout of an app, its logos drawn from its icon ([#470](https://github.com/forinda/z-ui/pull/470))
- **win32:** printing on Windows: the print dialog's printer and page setup, pages drawn on it ([#1063](https://github.com/forinda/z-ui/pull/1063))
- **win32:** the tray icon and notifications (balloons) on Windows ([#1061](https://github.com/forinda/z-ui/pull/1061))
- **debug:** ZUI_DEBUG, the zui command line and zui-mcp on Windows: sockets under %LOCALAPPDATA%\\zui, listed and cleaned ([#1067](https://github.com/forinda/z-ui/pull/1067))
- **win32:** the keyring through Credential Manager, keeping awake and global shortcuts as hotkeys on Windows ([#1062](https://github.com/forinda/z-ui/pull/1062))
- **net:** public_only requests on Windows, the connection's peer read through Winsock ([#1065](https://github.com/forinda/z-ui/pull/1065))
- **win32:** one instance per user on Windows: a second launch hands its files and links to the first over a user-only pipe, the window comes to the front ([#1060](https://github.com/forinda/z-ui/pull/1060))
- **win32:** drag and drop on Windows: files, text and PNG dropped in, the app's drags out, its own windows' drags its own ([#1057](https://github.com/forinda/z-ui/pull/1057))
- **win32:** file dialogs and opening links, files and folders on Windows; file: links local drives only, dangerous types shown not run ([#1058](https://github.com/forinda/z-ui/pull/1058))
- **time:** the local time zone on Windows, named by CLDR's IANA name for its registry key ([#584](https://github.com/forinda/z-ui/pull/584))
- **examples:** focus, a Pomodoro and yoga timer with looping rain and a chime through zui.Audio ([#1006](https://github.com/forinda/z-ui/pull/1006))
- **audio:** zui.Audio plays sounds and app-filled streams through the desktop's sound server; WAV decoding ([#815](https://github.com/forinda/z-ui/pull/815))
- **audio:** the PulseAudio native protocol client: playback streams through pipewire-pulse or PulseAudio ([#1073](https://github.com/forinda/z-ui/pull/1073))

### Fixed

- **build:** review of #1079: Windows' device names and names ending in a space or period refused as package and file names
- **win32:** review of #1079: the page rastered at one resolution both ways, EndDoc's failure reported, Print to File hidden; tools/winpack.zig in the package, its logger scoped
- **win32:** review of #1078: credentials named in hex (Credential Manager ignores case), long shortcut ids unbound, the tray's window top-level for TaskbarCreated, its icon made only when its pixels change and dropped when gone, queued balloons told apart, a refused balloon an error; a debug socket of a process we can't query kept; a tool's read past its deadline TimedOut; the last window's hold let go as run returns
- **win32:** review of the Windows run: public_only refused again on Windows (std's sockets are AFD handles, no peer to read); a logon session with no credential store NoKeyring; debug sockets listed by their AF_UNIX reparse tag
- **win32:** review of #1077: a launch's hand-off all or nothing (its batches held until the launch's end); a drop before any frame read as every kind offered, each target given its own (Drags.payloadAs); the Desktop's stubs documented
- **win32:** a job refused for its answer's room frees itself alone, its contents the caller's (#1058 review)
- **win32:** review of #1077: drags out start from the window's own procedure, a drop before any frame read as its first kind, a long path's CF_HDROP kept; hand-offs checked whole first, written and answered within a deadline, answered only once kept, a client that came and went or stalls let go; dialogs owned by the asking window, their answers' room kept first, paths with spaces opened, jobs on an allocator of their own; a Windows zone's StandardBias only with its transition, its fixed dates kept
- **win32:** single instance: a launch that connects and sends nothing no longer holds the first's stop; clients at a lower integrity level refused (#1060 review)
- **win32:** single instance: the server thread joined at stop, each integrity level its own pipe and a lower one never handed to, actions and the environment refused; the Desktop's answers freed before its shared state (#1060, #1058 review)
- **win32:** a drag out's data owns its bytes, a drop target may keep it past the drag (#1057 review)
- **win32:** short 8.3 names expanded before a file's type is checked (#1058 review)
- **win32:** a file opened is the path Windows resolves, checked as opened: trailing dots and spaces, streams and either separator; links never checked as files (#1058 review)
- **audio:** sounds play out before the stream corks, short credit is written, the app hears status changes; bounded server waits; WAV subformats checked whole (review of #1074)
- **audio:** the live sound tests build for Windows and macOS (#815, #1073)
- **audio:** the live sound test builds for Windows and macOS ([#815](https://github.com/forinda/z-ui/pull/815))
- **audio:** a sound plays from the Audio's own copy of its samples, so freeing or reloading the caller's can't reach the audio thread ([#815](https://github.com/forinda/z-ui/pull/815))
- **audio:** a frame sent only in part ends the sound server connection instead of leaving the next frame mid-stream ([#1073](https://github.com/forinda/z-ui/pull/1073))

### Other

- wip(win32): file dialogs and opens on Windows ([#1058](https://github.com/forinda/z-ui/pull/1058))

## [0.18.0] - 2026-12-29

### Added

- **widgets:** a tab strip's drag is readable by an app's own drop target: zui.widgets.tab_drag_kind, TabDrag, no_tag, tabDragOf ([#1071](https://github.com/forinda/z-ui/pull/1071))
- **win32:** menus, dropdowns, comboboxes and tooltips on windows of their own on Windows ([#1056](https://github.com/forinda/z-ui/pull/1056))
- **win32:** several windows and dialog windows on Windows ([#1055](https://github.com/forinda/z-ui/pull/1055))
- **win32:** an app-drawn title bar on Windows moves, resizes, maximizes and shows Snap Layouts ([#228](https://github.com/forinda/z-ui/pull/228))
- **win32:** the clipboard, cursors and input methods on Windows ([#72](https://github.com/forinda/z-ui/pull/72))
- **win32:** frames paced by the monitor's refresh rate, followed across monitors; a present puts only what changed ([#1066](https://github.com/forinda/z-ui/pull/1066))
- **core:** child processes on Windows: spawned in a job so kill ends all they started, their output read without blocking (Sources.read), their exits heard once; the app's own handles watched ([#1064](https://github.com/forinda/z-ui/pull/1064))
- **win32:** the desktop's theme, accent, contrast, motion, caret blink and double-click time on Windows, followed as they change; the title bar dark with a dark theme ([#1059](https://github.com/forinda/z-ui/pull/1059))
- **platform:** app folders on Windows: config and data under %APPDATA%, cache and state under %LOCALAPPDATA%, made the user's alone ([#1054](https://github.com/forinda/z-ui/pull/1054))
- **debug:** the debug server on Windows: AF_UNIX sockets, one event the window waits on ([#467](https://github.com/forinda/z-ui/pull/467))
- **font:** font discovery on Windows: the user's and the system's fonts folders, systemDirs by OS ([#73](https://github.com/forinda/z-ui/pull/73))
- **win32:** a Win32 window: GDI frames, messages as events, keys, mouse, wheel, text and per-monitor DPI (#70, #71)
- **core:** wakes on Windows through an event object the window waits on ([#467](https://github.com/forinda/z-ui/pull/467))
- **platform:** the user's recent files, as freedesktop's recently-used.xbel ([#1023](https://github.com/forinda/z-ui/pull/1023))
- **debug:** clients listed with pid, name and last write; a read-only mode refusing changes ([#1029](https://github.com/forinda/z-ui/pull/1029))
- **debug:** an app's own events in the events stream, kind app ([#1028](https://github.com/forinda/z-ui/pull/1028))
- **debug:** an app's own debug-server methods, listed with their schemas, as MCP tools and zui call ([#1027](https://github.com/forinda/z-ui/pull/1027))

### Fixed

- **win32:** review of #72, #228, #1055, #1056: clipboard copies checked first, zeroed, refusals failing, own kinds keeping their length, pastes in the type asked; IME commits as one text; Windows' own caption buttons left to it; Restore leaving fullscreen; siblings freed, modal parents counted; popups on the anchor's monitor, inside it, capture loss heard; DIB color tables skipped; the maximize button where drawn
- **platform:** on Windows the folders create makes for parents are the user's too, and a share written with forward slashes counts; a child's stdin watched writable is heard, an auto-reset event a wait took still heard, a pipe's wake never lost to another read (#1054 #1064 review)
- **core:** on Windows a child's pipe read stopped is waited for by its own status, not the event the pipes share (#1064 review)
- **platform:** on Windows app folders made the user's whether new or found, a new one removed when its ACL fails; Settings and Persisted make theirs that way; a path too long for the buffer refused before it's converted (#1054 review)
- **win32:** frames paced by one deadline every wait keeps, an unchanged frame too; the keypad without Num Lock still the keypad; buttons held forgotten when capture goes elsewhere; public declarations documented (#70 #71 #467 review)
- **debug:** a client's pid through sock.zig, so the debug server builds on Windows after #1029 (0 there for now)
- **core:** a nudge on Windows marks the waker nudged as well as setting its event ([#467](https://github.com/forinda/z-ui/pull/467))
- **debug:** the Windows debug socket is the current user's alone (a protected DACL) (#467 review)
- **platform,debug:** recent files resolve each prefix through every element around it, however many bind it; a writing method that ran before memory ran out still counts as a write (#1023 #1029 review)
- **platform:** recent files read the spec's namespaces as declared on any element down to them, keep the declarations of the info and metadata written again, write ours in prefixes that mean them there, compare fractions of any length, refuse days that aren't, and read the new text again before keeping it (#1023 review)
- **debug:** app methods' tool names never shared nor passed to another method (`.` as `-`); a client's last write noted only once it's taken (#1027 #1029 review)
- **platform:** recent files' list keeps the newest past max_items, wherever they are in the file (#1023 review)
- **platform:** recent files keep what the touched bookmark held, know the spec's namespaces by URI, match a bookmark by its path, order times as times, refuse an exec not UTF-8 and a file past max_bytes; xml refuses an attribute twice (#1023 review)
- **debug:** read-only seen at each request and drops every window's fires; call's params on one line; tool names never ambiguous; schemas and results within the depth zui-mcp reads; a whole line past max_line refused before it runs (#1027 #1029 review)
- **debug:** an action fired before read-only was set doesn't run (#1029 review)
- **debug:** an app event's JSON kept on one line in the events stream (#1028 review)

## [0.17.1] - 2026-12-28

### Fixed

- review: pending must be its own chord, not the value's (asserted); dropFont's documentation says fonts are matched by where their bytes start
- **widgets:** the shortcut field starts recording from code and gives the strokes so far ([#1049](https://github.com/forinda/z-ui/pull/1049))

## [0.17.0] - 2026-12-28

### Added

- **platform:** launch tokens for processes the app starts, so their windows come to the front ([#1040](https://github.com/forinda/z-ui/pull/1040))
- **font:** fonts loaded at run time from bytes or a file, drawn as faces with the app's fallbacks ([#1026](https://github.com/forinda/z-ui/pull/1026))
- **widgets:** a shortcut field that records a key or chord as it's pressed ([#1044](https://github.com/forinda/z-ui/pull/1044))
- **a11y:** a heading role with a level; titles and headings are headings to screen readers ([#1046](https://github.com/forinda/z-ui/pull/1046))

### Fixed

- review: a held frame moves the key claim on; a font another loaded font falls back on can't be unloaded; launch tokens tested through Ui.run
- review of the v0.20.0 batch: launch tokens never lost or misaddressed, the shortcut field in event order, headings audited as 2.4.6
- **font:** unloading fonts in turn leaves no glyph cache slot on freed memory ([#1026](https://github.com/forinda/z-ui/pull/1026))

## [0.16.0] - 2026-12-27

### Added

- **widgets:** a menu bar can be hidden, shown for a moment by F10, Alt or Alt+letter ([#1043](https://github.com/forinda/z-ui/pull/1043))
- **widgets:** an app's own widgets from scratch: a knob, a color wheel and a bar chart as an example; the transition helpers and sentTo public ([#1041](https://github.com/forinda/z-ui/pull/1041))
- **media:** JPEG XL's lossy VarDCT images ([#974](https://github.com/forinda/z-ui/pull/974))
- **media:** JPEG XL's lossless Modular images, bare or in the container ([#974](https://github.com/forinda/z-ui/pull/974))
- **debug:** screenshots as compressed PNGs (zui.png.encodeCompressed); the debug layer's shortcuts decided ([#381](https://github.com/forinda/z-ui/pull/381))
- **build:** appImage packs an app as an AppImage with no tool but the runtime; a Flatpak manifest example ([#469](https://github.com/forinda/z-ui/pull/469))
- **widgets:** a drop zone, a dashed box taking files dropped on it or chosen with its Browse button ([#1039](https://github.com/forinda/z-ui/pull/1039))
- **widgets:** actions carry a tooltip, saying why they're disabled, on toolbars, menus and the palette ([#1037](https://github.com/forinda/z-ui/pull/1037))
- **core:** child processes started in a directory and in a process group of their own ([#1036](https://github.com/forinda/z-ui/pull/1036))
- **core:** Persisted.loadIn keeps state in a directory the app opened ([#1033](https://github.com/forinda/z-ui/pull/1033))
- **media:** thumbnails as the renderer shrinks; Ui.toBitmap draws a screen off any window ([#1024](https://github.com/forinda/z-ui/pull/1024))
- **core:** zui.Task, an app's own background work with progress heard in frames ([#1022](https://github.com/forinda/z-ui/pull/1022))
- **widgets:** dock layout stacks get a menu, maximize, F6 and reopen ([#1025](https://github.com/forinda/z-ui/pull/1025))
- **core:** scroll events carry their modifiers; Frame.scrolled gives a custom widget the wheel over it ([#1019](https://github.com/forinda/z-ui/pull/1019))
- **widgets:** ellipses, filled and bordered, drawn as paths ([#1021](https://github.com/forinda/z-ui/pull/1021))
- **widgets:** zui's focus ring helpers exported for apps' own widgets ([#1020](https://github.com/forinda/z-ui/pull/1020))
- zui.app_id and zui.builder.shallow public, for apps checking ids and their own ZON (#1031, #1032)
- **media:** AVIF: AV1 items in HEIF, nclx colour, AV1 alpha and grids; media.load's avif ([#976](https://github.com/forinda/z-ui/pull/976))
- **media:** AV1's loop filter, CDEF, superres and loop restoration; stills decode as dav1d does ([#976](https://github.com/forinda/z-ui/pull/976))
- **media:** AV1 tiles: partitions, intra modes, palettes, coefficients, intra prediction and inverse transforms ([#976](https://github.com/forinda/z-ui/pull/976))
- **media:** AV1's symbol decoder ([#976](https://github.com/forinda/z-ui/pull/976))
- **media:** AV1 headers and the specification's tables, generated from its source ([#976](https://github.com/forinda/z-ui/pull/976))
- **widgets:** the find bar's ctrl_g option leaves Ctrl+G to the app, for an editor's Go to Line ([#923](https://github.com/forinda/z-ui/pull/923))
- **net:** Request.public_only refuses loopback, private and link-local servers, checked on each connection and every redirect ([#1015](https://github.com/forinda/z-ui/pull/1015))
- **media:** XPS and OpenXPS documents, paged through the PDF view ([#979](https://github.com/forinda/z-ui/pull/979))
- **media:** a ZIP reader for packages: stored and Deflate entries, ZIP64, OPC pieces, bombs refused ([#979](https://github.com/forinda/z-ui/pull/979))
- **widgets:** imageView takes a zoom request from the app and says where it drew the image ([#1013](https://github.com/forinda/z-ui/pull/1013))
- **media:** the HEIF container: the primary item, grids, alpha, ICC, clap, irot and imir; JPEG items decoded, AVIF and HEIC parsed for their codecs ([#975](https://github.com/forinda/z-ui/pull/975))
- **media:** ICNS icons: PNG, JPEG 2000, ARGB and RLE entries with their masks, the size nearest the one asked for ([#969](https://github.com/forinda/z-ui/pull/969))
- **tools:** docs-shots draws every example's picture and the Tasks tutorial's, each driven to its state ([#1007](https://github.com/forinda/z-ui/pull/1007))
- **examples:** Tasks on Persisted, History, State and styles from a file; Persisted reads an app's own version 1 file ([#1004](https://github.com/forinda/z-ui/pull/1004))
- **time:** zones by name, the zone list with places, sunrise and sunset ([#1005](https://github.com/forinda/z-ui/pull/1005))
- **media:** OpenEXR images: scanline and tiled, RLE, ZIP, PIZ, PXR24, tone-mapped ([#971](https://github.com/forinda/z-ui/pull/971))
- **media:** PSD and PSB images, their merged composite ([#968](https://github.com/forinda/z-ui/pull/968))
- **media:** DDS textures: uncompressed, BC1 to BC7, BC6H tone-mapped ([#970](https://github.com/forinda/z-ui/pull/970))
- **media:** Radiance HDR images, tone-mapped by a shared filmic curve ([#972](https://github.com/forinda/z-ui/pull/972))
- **text:** Khmer and Myanmar shapers (#823, #824)
- **x11:** Frame.outputs() from RandR: names, logical sizes, scales, the primary ([#958](https://github.com/forinda/z-ui/pull/958))
- **media:** TIFF images ([#963](https://github.com/forinda/z-ui/pull/963))
- **media:** animated PNG (APNG) as an animation ([#964](https://github.com/forinda/z-ui/pull/964))
- **media:** XPM and XBM images ([#973](https://github.com/forinda/z-ui/pull/973))
- **media:** TGA images; media.sniffNamed and Options.name for formats known by name ([#966](https://github.com/forinda/z-ui/pull/966))
- **media:** Netpbm images: PBM, PGM, PPM and PAM ([#967](https://github.com/forinda/z-ui/pull/967))
- **media:** QOI images ([#965](https://github.com/forinda/z-ui/pull/965))

### Fixed

- **core:** a focus group's arrows follow how its members are laid out, not the frame's direction: a group still laid out from the left in a right-to-left frame keeps Right forward ([#379](https://github.com/forinda/z-ui/pull/379))
- **build:** AppImage desktop entries refuse names Exec= would need quoted and escape backslashes; the Flatpak example ships the fonts' notices; CI waits for hello's window ([#469](https://github.com/forinda/z-ui/pull/469))
- **widgets:** the custom example's knob and color wheel take a drag let go within one frame, land each change in range, count stops from the minimum, and take a key ([#1041](https://github.com/forinda/z-ui/pull/1041))
- **widgets:** the drop zone takes no dialog answer once disabled, says a failed dialog, counts each drop or choice against the limit alone, and matches a name starting with a star ([#1039](https://github.com/forinda/z-ui/pull/1039))
- **media:** JPEG XL review: RCT type 2, earlier channels' properties as libjxl orders them, synthetic palette alpha, single-symbol prefix code lengths, Lehmer codes in O(n log n), dim_shift, zero nits, the opsin matrix's own flag, grey with an ICC profile, raw and DCT dequant matrices, output pixels in the budget ([#974](https://github.com/forinda/z-ui/pull/974))
- **core:** in a right-to-left frame a focus group's Left moves forward, its Right back; the UI core's shortcuts decided ([#379](https://github.com/forinda/z-ui/pull/379))
- **font:** names in Mac Roman read whole, not only their ASCII; the font engine's shortcuts decided ([#377](https://github.com/forinda/z-ui/pull/377))
- **widgets:** only a modal that draws hides text from the audit; a child dialog opened with Preferences keeps the focus ([#1038](https://github.com/forinda/z-ui/pull/1038))
- **widgets:** a disabled toolbar action with a tooltip stays a keyboard stop, so its reason is read ([#1037](https://github.com/forinda/z-ui/pull/1037))
- **core:** a child's folder opened before it's forked, its program checked there, its group killed if it can't be watched ([#1036](https://github.com/forinda/z-ui/pull/1036))
- **core:** Persisted.loadIn's read stays in the opened folder and never waits on a FIFO ([#1033](https://github.com/forinda/z-ui/pull/1033))
- **widgets:** the preferences dialog passes the accessibility audit; text under a modal isn't checked for contrast ([#1038](https://github.com/forinda/z-ui/pull/1038))
- **widgets:** action tooltips copied into the frame, as screen readers read them after it ([#1037](https://github.com/forinda/z-ui/pull/1037))
- **widgets:** list and tree rows named by their first label; the audit finds unnamed items ([#1018](https://github.com/forinda/z-ui/pull/1018))
- **builder:** a dock or dock layout panel's content fills it down too when its height is unset ([#1017](https://github.com/forinda/z-ui/pull/1017))
- **media:** AV1 stills: the sequence fixed once a frame is made, tile groups in order, invalid chroma block sizes and short restoration rows refused ([#976](https://github.com/forinda/z-ui/pull/976))
- **wayland:** a popup whose anchor leaves the popup it names opens from the window; public_only's https failure documented (#921, #1015)
- **wayland:** only a grab actually sent holds the popup grab chain; public_only's connection tests skipped on Windows (#921, #1015)
- **net:** public_only refuses every request on Windows until the connection's address can be read there ([#1015](https://github.com/forinda/z-ui/pull/1015))
- **net:** public_only builds for Windows: the host's lookup checked there, the connection's address once std can read it ([#1015](https://github.com/forinda/z-ui/pull/1015))
- **net:** public_only checks the host before connecting and follows IANA's special-purpose address registries ([#1015](https://github.com/forinda/z-ui/pull/1015))
- **wayland:** two popups open side by side no longer end the app on GNOME: a grabbing popup opens from the end of the grab chain, else without the grab ([#921](https://github.com/forinda/z-ui/pull/921))
- **media:** an image whose turned copy doesn't fit the page's budget is drawn through its transform, not left out ([#979](https://github.com/forinda/z-ui/pull/979))
- **media:** HEIF grid sizes in u128; images oriented by the turn they take and left out past the page's budget; XPS refuses odd UTF-16 and makes carets only for text it keeps (#975, #979)
- **media:** XPS resolves each brush once a page, its stops' names charged too ([#979](https://github.com/forinda/z-ui/pull/979))
- **media:** XPS charges every gradient stop it looks at, and a part's cost walk stops once past the page's budget ([#979](https://github.com/forinda/z-ui/pull/979))
- **media:** XPS reads no matrix, colour, point or box past 512 bytes, and each piece of a part costs a read ([#979](https://github.com/forinda/z-ui/pull/979))
- **media:** XPS charges a pieced part's sizes before reading it, a PathGeometry's Transform before parsing it, and reads no number past 64 bytes; zip.Archive.partCost ([#979](https://github.com/forinda/z-ui/pull/979))
- **media:** XPS charges every read and scan before it's done, keys parts case aside, decodes images aside and stops outlining once a glyph didn't fit; one oriented copy per image and orientation ([#979](https://github.com/forinda/z-ui/pull/979))
- **media:** XPS reads UTF-16 parts and IsFilled figures, holds every segment, scan and read to the page's budgets, and orients its images; HEIF maps premultiplied colour straight and reads 64-bit ftyp; zui.media.xps exported (#979, #975)
- **media:** XPS brushes copy their image, refused geometry spends the page's segments, and an opacity mask no longer overflows ([#979](https://github.com/forinda/z-ui/pull/979))
- **media:** XPS refuses text that isn't UTF-8 and geometry naming itself, holds a page's segments and open's reads, and keeps groups closed ([#979](https://github.com/forinda/z-ui/pull/979))
- **media:** ZIP finds names by binary search, and a piece's size can't overflow the pieces' total ([#979](https://github.com/forinda/z-ui/pull/979))
- **media:** ZIP names found through an index, and pieces sharing data held to the file's size ([#979](https://github.com/forinda/z-ui/pull/979))
- **media:** HEIF refuses a transform given twice and holds the bytes a grid's tiles decode to the file's size ([#975](https://github.com/forinda/z-ui/pull/975))
- **widgets:** a text area's placeholder too wide ends in an ellipsis inside its padding again; zui.widgets.TextAreaAtomic ([#1001](https://github.com/forinda/z-ui/pull/1001))
- **examples:** Tasks' undo puts the open issue's form back, the toast's Undo goes to the issues' history, a save clears a failed Redo's warning, repeated numbers get unused ones
- **examples:** Tasks' warning after a failed Redo says to try Redo; a newer file's warning says it wasn't loaded ([#1004](https://github.com/forinda/z-ui/pull/1004))
- **time:** the solar day by its corrected noon; a sunrise or sunset found by the midnight beside it before calling the day polar ([#1005](https://github.com/forinda/z-ui/pull/1005))
- **examples:** Tasks reads its old issue files whole; an undo taking away the drawer's issue closes it; Ctrl+Z behind Preferences leaves the issues alone ([#1004](https://github.com/forinda/z-ui/pull/1004))
- **core:** Persisted's most values an option, so a large file still reads; Tasks raises it with its 16 MiB ([#1004](https://github.com/forinda/z-ui/pull/1004))
- **media:** PSD finds 16 and 32 bits' transparency in its Lr16/Lr32 block; a cut PackBits table decodes no rows ([#968](https://github.com/forinda/z-ui/pull/968))
- **media:** Radiance HDR divides by its exposure in f64, so a tiny one doesn't overflow ([#972](https://github.com/forinda/z-ui/pull/972))
- **media:** OpenEXR divides colour by alpha as stored, past one too ([#971](https://github.com/forinda/z-ui/pull/971))
- **media:** DDS keeps a DX10 file's premultiplied alpha mode, stored colours held to their alpha ([#970](https://github.com/forinda/z-ui/pull/970))
- **media:** OpenEXR windows checked within u32 and saturated; a chunk's pixels capped at 256 MiB, RLE's expansion at 64 to 1 ([#971](https://github.com/forinda/z-ui/pull/971))
- **media:** an XPM symbolic name with no value refused; QOI's end marker taken over chunks that look like it (#965, #973)
- **media:** a still PNG decode never reads the animation; an APNG past the budget or broken loads as its default image (#964); docs on the shapers' matcher (#823, #824)
- **x11:** a CRTC's output named even when its mode's size isn't listed ([#958](https://github.com/forinda/z-ui/pull/958))
- **media:** TIFF's ICC profile on JPEG chunks, a JPEG held to its tile, planar regions drawn only with every plane ([#963](https://github.com/forinda/z-ui/pull/963))
- **media:** APNG budgets checked and counted for still images, PNM comments before the raster, QOI and TGA trailers kept out of pixels, XPM keys as values, a CUR before a .tga name (#964, #965, #966, #967, #973)
- **text:** Khmer and Myanmar kerned by GPOS alone; a Myanmar stretch composes by its own marks (#823, #824)
- **text:** ligature renumbering charged to GSUB's work budget, Myanmar's reorder held to a window (#823, #824)
- **media:** TIFF chunks' padded area held to four times the image's, JPEG tables charged per chunk ([#963](https://github.com/forinda/z-ui/pull/963))
- **media:** TIFF tiles held to the image budget, chunks' reads to twice the file, only predictors 1 and 2 ([#963](https://github.com/forinda/z-ui/pull/963))
- **media:** APNG colour state made once a file, each frame charged at least 4096 pixels ([#964](https://github.com/forinda/z-ui/pull/964))

## [0.15.0] - 2026-12-25

### Added

- **text:** vertical text: lines top to bottom with upright CJK and sideways Latin, vert/vrt2, vmtx/VORG metrics, label's vertical ([#796](https://github.com/forinda/z-ui/pull/796))
- **core:** relative times, durations and ranges in the user's language, every plural form ([#798](https://github.com/forinda/z-ui/pull/798))
- **core:** dates and numbers in every CLDR modern locale (420, with their scripts), narrowed by -Dcldr-locales; eras for G ([#797](https://github.com/forinda/z-ui/pull/797))
- **widgets:** a dock layout's tab dragged from one window into another's stacks or beside its panes, its home kept where it left ([#795](https://github.com/forinda/z-ui/pull/795))

### Fixed

- review of the batch: CLDR's variant locales reached through a locale's variant (ca-ES-valencia, be-tarask, el-polyton); the X11 pacing test waits at least once and can't pass an early timeout
- review of the batch: drags told apart as the app's own, never handed out twice, their copy kept first; CLDR variants left out, an asked script kept, narrowed builds' tests; y beside G the era's year; vertical origins from each glyph's outline, one script an upright stretch, the weight kept, the feature probed the one applied

## [0.14.0] - 2026-12-25

### Added

- **net:** HTTP/2's pieces without I/O: zui.net.hpack (RFC 7541: Huffman, a bounded dynamic table, header lists held to their limit) and zui.net.h2 (RFC 9113 client connection: frames, SETTINGS, flow control, CONTINUATION floods and oversize blocks refused) ([#806](https://github.com/forinda/z-ui/pull/806))
- **core:** zui.Session: a sign-in's life for screens to read (signed out, signing in, signed in, refreshing, expired), refreshed before expiry, signed out on a refused refresh, kept in the keyring and restored at start ([#836](https://github.com/forinda/z-ui/pull/836))
- **core:** a State shown in the debug console by name (State.expose): listed, read and set over the debug server and zui-mcp, the windows reading it built again; one State shared by windows builds each that reads it ([#839](https://github.com/forinda/z-ui/pull/839))
- **core:** zui.History: undo and redo of an app's own changes as commands grouped into steps, capped; the Edit menu and Ctrl+Z go to the focused text widget first, else the app's history ([#837](https://github.com/forinda/z-ui/pull/837))
- **widgets:** a text area's main caret and anchor in its Result; atomic ranges the caret steps over and deletes whole, drawn as chips if asked; Shift+click extends its selection ([#998](https://github.com/forinda/z-ui/pull/998))
- **builder:** styles as data app-wide: Ui.styles (a styles file's theme the frames', high contrast made of it), Frame.style(name), LiveStyles following a file into the app's widgets, the builder's style_name (a style by name in chains and ZON files); a panel sized by its content counts its title and padding; the showcase example ([#957](https://github.com/forinda/z-ui/pull/957))
- **widgets:** transitions: a style's Transition eases its look between states and changes (colors in linear light, gradients stop by stop, borders, shadows, transform, opacity), snapping under reduced motion; frosted glass: a style's backdrop drawn beneath panels, dialogs, popups and toolbars (toolbar.Options.style), dropped in high contrast ([#955](https://github.com/forinda/z-ui/pull/955))
- **widgets:** state variants: a style's hover, pressed, focused (by the keyboard), disabled and checked looks resolved per widget, row, tab and segment, a paint without them still fading the theme's hover in; cards hovered over their own controls (Frame.beginWithin); a style's transform and opacity drawn, input staying where laid out ([#953](https://github.com/forinda/z-ui/pull/953))
- **render:** backdrop blur: a group's backdrop filter (blur, saturate, brightness) drawn over what lies beneath it, frosted glass; repaint grows to cover what it reads, PDF export leaves it out ([#956](https://github.com/forinda/z-ui/pull/956))
- **core:** data from a server: Resource(T) loads by key as frames read it, loading, stale and failed views, retries, mutations shown at once and rolled back when refused, unread keys swept; the loop polls what apps attach (Persisted.attach saves on its delay); Net wakes the loop without asking a frame ([#835](https://github.com/forinda/z-ui/pull/835))
- **core:** styles as data, part 1: zui.Styles reads a theme and named styles from a ZON file (bounded, hostile input refused with its line and column, audited) and writes it back; zui.LiveStyles reloads it as it changes, keeping the last good set and showing what's wrong ([#957](https://github.com/forinda/z-ui/pull/957))
- **render:** transforms on any subtree: Frame.pushTransform/popTransform scale, skew, turn and move what's drawn about an origin, with hit testing, input clips, accessibility bounds and damage following it; PDF export keeps vectors and text; inset shadows drawn ([#954](https://github.com/forinda/z-ui/pull/954))
- **widgets:** paint slots: a style's background (solid or gradient), per-side border, outer and inset shadows and focus outline drawn by buttons, menu and split buttons, segmented controls, toggles, text fields, comboboxes, panels, popups, dialogs, list rows and tabs; Theme.auditStyle checks a style's text against what it paints ([#952](https://github.com/forinda/z-ui/pull/952))
- **text:** line height: a style's multiplier spaces wrapped labels, rich labels and text areas on whole pixels, glyphs centred, selections filling the line box ([#959](https://github.com/forinda/z-ui/pull/959))
- **core:** the look fields a style holds, declared: paints, borders, shadows, outlines, state variants, transforms, transitions, backdrops and line height; draw-list group transforms, backdrops and inset shadows; path.roundedRect ([#952](https://github.com/forinda/z-ui/pull/952))
- **core:** saved app state: Persisted(T), a typed JSON file, versioned with upgrades, saved atomically and batched, damaged files kept aside; form's value model shared as core/value.zig ([#838](https://github.com/forinda/z-ui/pull/838))
- **core:** reactive values: State(T) set from any thread rebuilds only the windows whose last frame read it, Derived(T) computed again only when an input changed; Waker.nudge ([#834](https://github.com/forinda/z-ui/pull/834))
- **media:** JBIG2 symbol dictionaries, text, refinement and halftone regions in PDF images, arithmetic and Huffman coded, shared across JBIG2Globals ([#911](https://github.com/forinda/z-ui/pull/911))
- **net:** progress of every fetch as its bytes arrive and its body is sent: Frame.transfers, Progress.sent and send_total, sentFraction; Frame.downloading the downloads among them ([#913](https://github.com/forinda/z-ui/pull/913))
- **debug:** zui, a command line for running apps' debug servers: devices, logs, events, shot, tree, audit, stats, windows, about, wait, tap, type, key, scroll, action, get, set; zig build zui-cli ([#945](https://github.com/forinda/z-ui/pull/945))
- **debug:** the debug console: the app's actions listed and fired, values the app registers (zui.debug.Values, Ui.values) read and set by a debug client; actions, fire, values, get and set methods and tools ([#946](https://github.com/forinda/z-ui/pull/946))
- **debug:** running apps found by their debug sockets in $XDG_RUNTIME_DIR/zui, ZUI_DEBUG=1 turns the debug server on, an about method and tool, zui-mcp finding the one app running; zui.Options.debug_server keeps it out of release builds unless allowed ([#944](https://github.com/forinda/z-ui/pull/944))
- **widgets:** the focus ring shows only after keyboard use (focus-visible): a key press shows it, a pointer press hides it, per window; text fields keep their focused edge; Ui.focus_visible = .always for the old rings ([#960](https://github.com/forinda/z-ui/pull/960))
- **atspi:** lock surfaces first in what screen readers see while locked, the focused one first; a closed or absent main window isn't exported ([#926](https://github.com/forinda/z-ui/pull/926))
- **core:** apps of only layer or lock surfaces, with no main window: zui.Window.connectFromEnv, Ui.lockSession before run, run returning when the last surface closes ([#925](https://github.com/forinda/z-ui/pull/925))
- **debug:** what the app hears and does, streamed by the debug server: input, frames, focus, windows, actions, builder messages and portal answers; typed text only while asked for, never a password field's ([#943](https://github.com/forinda/z-ui/pull/943))
- **wayland:** Frame.outputs() lists the compositor's outputs: name, description, logical size (xdg-output, else the mode over the scale) and scale, a frame at each change; headless setOutputs ([#924](https://github.com/forinda/z-ui/pull/924))
- **widgets:** export to PDF: Frame.exportPdf asks where through the save dialog, Frame.savePdf writes the pages atomically; the widgets example prints and exports its Code tab ([#813](https://github.com/forinda/z-ui/pull/813))
- **debug:** the app's log lines kept in a ring and streamed by the debug server: zui.debug.logFn, the logs method and zui-mcp's logs tool ([#942](https://github.com/forinda/z-ui/pull/942))
- **portal:** printing through the Print portal: Frame.print opens the desktop's dialog, pages drawn with Frame.beginPage, Frame.printPages sends them as a PDF ([#812](https://github.com/forinda/z-ui/pull/812))
- **x11:** input methods over D-Bus: fcitx5 and IBus (and their Flatpak portals) take keys first, the caret on the root as they ask, XIM when none is ready ([#937](https://github.com/forinda/z-ui/pull/937))
- **x11:** drag and drop with other X apps through XDND v5: drops in, drags out, proxies, and drags back over the app's own windows ([#933](https://github.com/forinda/z-ui/pull/933))
- **x11:** touchscreens, pens and touchpad pinch and swipe gestures through XInput 2.2 and 2.4 ([#930](https://github.com/forinda/z-ui/pull/930))
- **x11:** displays over TCP (ssh -X): numeric and localhost hosts, the cookie found by the peer's address as xcb does, frames in strips without MIT-SHM ([#928](https://github.com/forinda/z-ui/pull/928))
- **widgets:** dock areas take each panel's strip actions, the edges it may go on, panels that don't close, and say which area holds the focus ([#947](https://github.com/forinda/z-ui/pull/947))

### Fixed

- **core:** review of #999: a step whose putting back fails keeps where it was cut; the next undo or redo goes on from there instead of the history being cleared
- review of #999: History clears itself when a failed step can't be put back, a read-only text area leaves Ctrl+Z to the app, zui.history exported; Session keeps credentials over a server down for now, expires a token whose refresh is on its way, asks frames for owed keyring ops, keeps a copy it couldn't read for want of memory, wipes refresh-token copies; h2 retires answers by bytes written, gives back credit of discarded DATA, refuses a 1xx ending a stream; hpack never indexes a sensitive header; hpack and h2 exported from zui.net
- **core:** review of #836: a store failing while a delete is owed moves the backoff on, and the next try deletes
- **core:** review of #836: a sign-out's delete stays owed until its own answer, a new sign-in's stored token settling it
- **core:** review of #836: only the owed keyring op's own answer settles it, a delete stays owed with no keyring; adopt lets a sign-in under way go
- **net:** review of #806: any error reading a frame ends the connection; resets count toward the flood bound; decoded headers held to a bound per feed; trailers must end the stream, 1xx responses capped
- **core:** review of #836: a keyring store or delete that fails is asked again after a backoff (signOutIncomplete), restore waits for it; a new identity drops a token request still on its way
- review of #997: Persisted owns copies of its defaults; a key kept only for its mutation swept once it ends; an f80/f128 an f64 can't hold isn't written; a blur mid-fade fades from the opaque box; drags whose press can't be mapped through a transform ignored (image view, table, dock); a chip moving the caret scrolls to it
- a waker's take clears a nudge made without an eventfd too, as reading the eventfd does, so a stale one never reads as a new wake (Windows)
- **examples:** the showcase's styles file brings the dark theme, so its frosted panel's text reads over whatever the glass shows; the chosen segment ringed in teal over the accent
- a PDF view's text selection and I-beam follow where a transform draws its pages
- sliders, split and dock dividers, scrollbars, color pickers, image views and table columns take presses and drags where a transform draws them
- review of #997: pointer places in layout space under a transform (Frame.layoutPoint): carets, list rows, tab gaps, rich label selections and drops land where they're drawn; a text area tells the input method its caret as drawn; a page keeps its own transforms, cards and out-of-memory flag
- review of #997: tests pass off Linux and in ReleaseSafe (a nudge without an eventfd, warn counts in Debug, out-of-memory tests that refuse resizes); Persisted's save waits for one in flight; Resource refuses streamed mutations and drops a fetch begun before one; styles audited for paints and states; renderer, PDF and audit through transforms (bounds rounded out, groups clipped, raster clipped, inset shadows and bold turned); frosted backdrops replace what's beneath; widgets' menus, tooltips, carets and opacity groups where they're drawn
- review of #953 and #955: a style's own transform moves input with what's drawn, a state's stays drawn only; a hovered or pressed background gives way to the checked one; a press dragged off drops its look; the style audit reads states together, their opacity, glass over black and white and a checked segment's mark; text in faded groups audited as drawn; cards lift with keyboard focus inside
- review of #835: a save that its own load would refuse (past 64 deep or 65536 values) fails and leaves the file; a Resource test no longer reads a connection twice when the POST arrives first
- review of #835: a resource freed or swept mid-request frees its answer, a request waiting to retry is dropped with it; attached saves sync off the frame loop; resource bodies 1 MiB by default, a parse out of memory fetched again; saved files over 64 deep or 65536 values kept aside; a poller removing itself no longer skips the next
- review of #952 and #959: a focus outline's offset held so its ring always shows (2 px and outside in high contrast), styles audited for borders, accent marks and rings over what lies beneath, disabled fields drop their paint, accent labels checked as accent; a line box never shorter than its glyphs, the text area's placeholder on the baseline, tooltips' one-line check by the style's line height
- review of #996: a JBIG2 pattern dictionary or collective bitmap whose MMR data ends early is malformed, a refinement of the page keeps its own operator, an HTTPS upload's sent counted once the connection is flushed
- **media:** review of #911: a refined symbol past max_side ends its text region (no cast past it), zero-width symbols and halftone grids pay for their rows, grid sides held to max_side, the collective width cap only for Huffman collective bitmaps, a dictionary exporting exactly what it says, contexts cleared counted as work
- **net:** review of #913: progress looks only while bytes move, a quiet request's next byte waking the loop; what's in flight listed before a frame takes its answers; a request body's length said is progress
- review of #961: debug tests skipped off Linux, the #924 output test settled before reading the fake's xdg_outputs, the PDF out-of-memory test refusing resizes; an untagged builder message heard by its type's name, zui exiting 1 when output can't be flushed, devices --json, the follow's deadline kept until its reply, a cut scan never picking one app, the action hash delimited
- review of #961: a page drawn apart from the window's events, dialogs and focus group; a failed export dialog said so; AltGr alone a modifier; a dropped window-list refresh sent by poll; PDF the print portal's only output; outputs already listed watched with a change; xdg_output.done only below v3
- **debug:** review of #945: set by the kind get names, any finite float, logs and events timing out on an app that doesn't answer, tap and scroll skipping nodes out of view, a label with a colon tappable, DEL, C1 and newlines from the app escaped, no runtime dir exit 2, apps past the listing told
- **debug:** review of #946: a frame that heard a fired action built again before it's shown, the action list kept whole out of memory, a later entry of a name winning, read-only before the kind, names past 1024 bytes or not UTF-8 left out, set's value typed in its schema
- **debug:** review of #943: a builder app's action noted once, a focus noted again once its widget has a node, password fields never told even the frame they're disabled, the keyboard moving between windows noted, a failed build letting go of its notes
- **debug:** review of #944: a socket kept while it still answers (an app in another pid namespace), the smallest apps by id and pid kept past the listing's room with the total told, about's title the main window's, ZUI_DEBUG never passed to spawned children
- **core:** review of #925: closing a main window that isn't there ends nothing, so a layer or lock surface's Quit keeps the app and the lock; Ui.run on a windowless connection tested on the fake compositor
- **atspi:** review of #926: the window losing the keyboard deactivated before the next activates, a closed main window gone at once, lock surfaces first from locking until they close, a dropped add or remove has the application's children read again
- **debug:** keys that type are typed text to the debug server's events: kept only for a client asking for text, never in a backlog nor for a password field; shortcuts and keys that type nothing stay keys
- **wayland:** review of #924: xdg-output's state waits for its own done, changes counted only while listed, xdg-output v2's name and description for outputs without them, outputs the system lists later watched once they come
- **render:** a saved PDF keeps only the replaced file's permission bits (no setuid, setgid or sticky; no group bits for another group; the default mode for another's file) and follows a link in a sticky world-writable folder only when ours or the folder owner's
- **widgets:** review of #813: Print, Export as PDF and Open Image disabled while their dialog or job is under way; a saved PDF keeps the replaced file's mode and writes through symlinks; a failed dialog says printing failed; save errors say why
- **debug:** review of #942: the log wake drained and re-armed under the ring's lock, only while a follower has room; a follower's cursor moves only once its lines are queued, out of memory no longer ends Ui.run; reads start at the cursor's offset; a server going leaves another's wake attached; the ring's lock yields
- **portal:** review of #812: GTK's orientation names, PPDName only when set, no pages refused before writing, memfd failures not out of memory; a page's widgets, dialogs, toasts and state its own, drawn in the light theme with motion cut, PageView.cancel for an errdefer
- **x11:** review of #949: a focused window closing leaves a Reset barrier, a hang-up while writing reads what came first, drop types matched case aside, a retired window's fingers let go
- **widgets:** review of #949: a builder panel failing inside it closes its node and style; Dock.holding places the focus by the dock's own input regions, so a widget outside it is in no area
- **x11:** review of #949: each input-method switch keeps its own window, nothing taking text drops what comes late, the relinquished drag selection retried, the caret's origin kept through empty popup syncs, a drop on another of the app's windows waits for it to accept, the drag's press let go, touches cancelled when refused or a grab lands, a copy after an agreed Ask
- **widgets:** review of #949: a failing strip action asks for no more, focus kept through a strip action's popup going on a panel switch, Dock.show puts a panel on an edge it allows, a popup the center opens stays the center's
- **x11:** review of #937: IBus's own bus only when its daemon is this user's and alive, its guid matching; text the input method commits for a window lands there after a switch; owner handovers and bus errors handled; IBus's hidden preedit shown again; an explicit xim module honoured; no input method for password fields
- **x11:** review of #933: a drag's drop waits for the look at the release point, and its target stays once the drop is sent
- **x11:** review of #933: drops from GTK apps that let go of the pointer first, the drop at the release point, actions held to what the app allows, the drag given up when it ends or another client takes it, Escape through a keyboard grab, desktop proxies, no busy waiting
- **x11:** review of #930: fingers on a popup that goes are cancelled, touches dropped only while a menu's grab is held, an unplugged pen leaves, the pointer's events selected again all or nothing
- **x11:** review of #928: a server whose end of the connection this machine lists is checked as one on this machine
- **x11:** review of #928: a connection listed with no socket file is decided by every listener on its port, and a server at this machine's own address is checked as one on loopback
- **x11:** review of #928: a server on this machine over TCP gets the cookie only when its end of the connection is root's or this user's, the peer as getpeername says, no fds over TCP, IPv4-mapped addresses connected as IPv4
- **widgets:** review of #947: strip actions left out before the tabs are squeezed, disallowed edges shown disabled, one rule for tabs that don't close, an area's popups count as holding its focus; tabs' option named fixed

### Other

- **Undo and redo of an app's own changes**: `zui.History(Ctx, Change)` keeps changes as commands (`apply`, `revert`), grouped into steps with `begin`/`end` and capped at `max_steps`. `actions(f)` gives Undo (Ctrl+Z) and Redo (Ctrl+Shift+Z) for the app's action list, and `edit(f, ctx, op)` sends them to the focused text field first, otherwise to the history.
- **HTTP/2's building blocks**, without I/O: `zui.net.hpack` (RFC 7541 header compression) and `zui.net.h2` (RFC 9113 client connection, which refuses floods and oversized headers). `f.fetch` still speaks HTTP/1.1 only: std's TLS can't negotiate `h2` yet.
- **Sessions**: `zui.Session` puts the sign-in, the token endpoint and the keyring together. Screens read its status through `f.session`: signed out, restoring, signing in, signed in, refreshing or expired. The token is refreshed before it expires, a revoked one signs the user out, and the token is restored from the keyring at start. A keyring delete that hasn't gone through is retried and shown by `signOutIncomplete()`.
- **Shared state in the debug console**: one `zui.State` read by several windows builds each of them again when it is set. `state.expose("name")` lets `zui get`/`zui set` and zui-mcp read and set it (bools, integers, floats and enums).

## [0.13.0] - 2026-12-24

### Added

- **x11:** startup notification: the launcher's busy cursor ends as the window shows, a second launch's startup id raises the first, the user time follows input ([#931](https://github.com/forinda/z-ui/pull/931))
- **x11:** a scale per monitor from RandR's physical sizes when Xft.dpi is unset, following the monitor that holds the window ([#939](https://github.com/forinda/z-ui/pull/939))
- **x11:** popups follow the compositor (XFIXES) and the window's moves, carry WM_CLASS and their menu kind, grab before any pointer event and again when refused ([#936](https://github.com/forinda/z-ui/pull/936))
- **x11:** the clipboard handed to a clipboard manager at quit, MULTIPLE answered (#932); review of #929: every window's frame fits the out buffer, withdraw and dialogs never half sent, input methods after the main window closes
- **x11:** several windows on one connection: dialogs, modal ones, and the main window closed first ([#929](https://github.com/forinda/z-ui/pull/929))
- **builder:** docks: dock areas around a center and dock layouts of splits and tab stacks, panels made by a function and kept by id ([#935](https://github.com/forinda/z-ui/pull/935))
- **x11:** input methods through XIM: on-the-spot preedit at the caret, never blocking the frame loop ([#794](https://github.com/forinda/z-ui/pull/794))
- **x11:** popups, tooltips and menus as override-redirect windows on composited desktops ([#793](https://github.com/forinda/z-ui/pull/793))
- **x11:** clipboard and primary selection ([#792](https://github.com/forinda/z-ui/pull/792))
- **widgets:** menuBar's Options.f10 leaves F10 to the app while Alt and Alt+letter still reach the bar ([#934](https://github.com/forinda/z-ui/pull/934))
- **x11:** scale from Xft.dpi, maximize, fullscreen, minimize and zui's own title bar through the window manager, frames at the monitor's rate ([#791](https://github.com/forinda/z-ui/pull/791))
- **x11:** keyboard through XKB, pointer through XInput 2, themed cursors ([#790](https://github.com/forinda/z-ui/pull/790))
- **media:** JPEG 2000 images, in PDFs (JPXDecode) and as files ([#800](https://github.com/forinda/z-ui/pull/800))
- **wayland:** lock the session with a lock surface on every output ([#808](https://github.com/forinda/z-ui/pull/808))
- **wayland:** panels, docks and on-screen displays as layer surfaces ([#807](https://github.com/forinda/z-ui/pull/807))
- **net:** WebSockets from frames: Frame.socket, sendSocket, closeSocket and socket_events ([#804](https://github.com/forinda/z-ui/pull/804))
- **wayland:** docks and task bars list other apps' windows and focus one ([#810](https://github.com/forinda/z-ui/pull/810))
- **portal:** an app's shortcuts work system wide through the GlobalShortcuts portal ([#809](https://github.com/forinda/z-ui/pull/809))
- **builder:** a screen file is read again when it changes, the last good one kept with its error shown ([#919](https://github.com/forinda/z-ui/pull/919))
- **widgets:** find through a whole PDF, step from match to match ([#917](https://github.com/forinda/z-ui/pull/917))
- **net:** retries for idempotent requests: jittered backoff, Retry-After ([#915](https://github.com/forinda/z-ui/pull/915))
- **widgets:** select and copy a PDF page's text ([#916](https://github.com/forinda/z-ui/pull/916))
- **net:** Server-Sent Events: listen and reconnect with Last-Event-ID ([#912](https://github.com/forinda/z-ui/pull/912))
- **widgets:** preview shows any file in the viewer for what it turned out to be ([#918](https://github.com/forinda/z-ui/pull/918))
- **net:** streamed responses: a body read into frames as it arrives ([#908](https://github.com/forinda/z-ui/pull/908))
- **media:** PDF scans draw: CCITTFaxDecode (Group 3, Group 4) and JBIG2Decode generic regions ([#910](https://github.com/forinda/z-ui/pull/910))
- **render:** pdf_writer writes draw lists as PDF pages, text in embedded font subsets ([#909](https://github.com/forinda/z-ui/pull/909))
- **widgets:** a PDF view reads its pages off the frame's thread under run, a blank busy sheet until each is in ([#906](https://github.com/forinda/z-ui/pull/906))
- **builder:** picture, imageView and pdfView from an asset, in chains and screen files ([#899](https://github.com/forinda/z-ui/pull/899))
- **build:** assetSet: a folder of media built into an app, each file checked at build time ([#898](https://github.com/forinda/z-ui/pull/898))
- **core:** assets: media by name, loaded once off the frame thread and shared ([#897](https://github.com/forinda/z-ui/pull/897))
- **media:** sniff and load any image, animation, SVG or PDF in one call ([#896](https://github.com/forinda/z-ui/pull/896))
- **theme:** a control height token, for roomier controls ([#894](https://github.com/forinda/z-ui/pull/894))
- **widgets:** preference groups laid out flat, without the card ([#893](https://github.com/forinda/z-ui/pull/893))
- **widgets:** a palette opens with text typed and matches after a prefix ([#892](https://github.com/forinda/z-ui/pull/892))
- **font:** text by default: zui's bundled sans when the app sets no fonts ([#889](https://github.com/forinda/z-ui/pull/889))

### Changed

- **Breaking:** **X11**: a zui app opens on an X server when there's no Wayland (an X session, `ZUI_BACKEND=x11` to force it, `wayland` the other way). `zui.Window` on Linux is now a union of the two backends, `.wayland` and `.x11`; `openFromEnv`, `close`, `setAppId`, `setTitle`, `setSize`, `setLimits`, `request`, `activate` and `setComposeEnv` work on it as before, and `Ui.run` and `WindowState` take it. Code that read Wayland's own fields or called its other methods on `zui.Window` (`window.width`, `window.setCursorEnv`...) switches on it: `switch (window) { .wayland => |*w| ..., .x11 => |*w| ... }`, or `if (window == .wayland)` and `window.wayland` (or take `zui.wayland.Window` directly, as before). `ui.platformWindow(zui.Window, id)` gives a `zui.Window.Ref` (`.wayland` or `.x11`, a pointer to that backend's window): write `ui.platformWindow(zui.Window, id).?.wayland` where you used the pointer, or ask for `zui.wayland.Window` as before. ([#789](https://github.com/forinda/z-ui/pull/789))
- **Breaking:** **Open, drop and paste a person's file** into `Ui.assets`: `Frame.openMedia`, `Frame.dropMedia`, `Frame.pasteMedia`. `Assets.Asset.failed` now holds an `Assets.Failure` (the error and the format the bytes were in, `{f}` in words) instead of an error: write `.failed => |fl| fl.err` where you matched the error, or print `fl` for a message. ([#914](https://github.com/forinda/z-ui/pull/914))
- **media:** the MQ arithmetic decoder in media/mq.zig, shared by JBIG2 and JPEG 2000 ([#800](https://github.com/forinda/z-ui/pull/800))

### Fixed

- **x11:** review of #940: pastes reach every window waiting, each window's own user time, a retired main window's shared questions retried, a second window's close never lost to a full buffer, MULTIPLEs answered in order, a manager's refusal taken
- **widgets:** review of #940: a cleared detach heard again and only once delivered, focus handoffs yield to a focus asked later, an inner scroll view's hidden controls stay Tab stops in a dock
- **x11:** review of #931: a bad startup id no longer breaks the hand-off, both ids reach the window, the remove goes as any window shows, children don't inherit DESKTOP_STARTUP_ID; a grab owed past its menu never sent
- **x11:** review of #939: monitors under 1.5x stay 1x, density from the mode not the CRTC, no scale lost to a resource change, questions owed instead of Stalled
- **x11:** review of #936: a popup destroyed under the pointer is one motion as a real server sends it, refused grabs asked again at that input's time, submenus plain popup menus
- **x11:** review of #932: the quit's hand-over waits on the server alone, MULTIPLE lists typed ATOM taken, a refused MULTIPLE ends what it began, only the manager's answer ends the wait
- **widgets:** review of #935: docked panels clipped and keep the focus when moved, a maximized area's center not built, each detach heard once, the focus handed to what's left
- **x11:** review of #794: a key the input method answers with XIM_ERROR goes to the app, once
- **x11:** review of #793/#794: popups placed whole on their monitor and sent whole, no busy poll for an unsupported lock, SHM never reused past a timeout, input methods never replay a key
- **x11:** review of #792: clipboard type names case aside and within the table, our windows never requestors, owed masks put back, wrapping server times
- **x11:** an _XIM_XCONNECT answer naming one of our own windows or the root is refused ([#794](https://github.com/forinda/z-ui/pull/794))
- **x11:** review of #794: input methods never lose, reorder or swallow keys
- **x11:** review of #793: no grab left held, clicks over other apps close menus, popups never stall the loop
- **x11:** review of #792: both selections' answers share their requestors' masks, a failed read doesn't block other types, copies all or nothing
- **x11:** a selection request naming our own window or the root as requestor is dropped, so no client can clear our event masks ([#792](https://github.com/forinda/z-ui/pull/792))
- **x11:** review of #791: the restore size kept when mapping maximized, our own state not read as the WM's, the pointer back after a move
- **x11:** review of #790: touchscreen taps click, focus without a window manager, grab crossings ignored
- **x11:** the X socket file is checked for its owner too, and a full or failing abstract socket gives way to the file ([#789](https://github.com/forinda/z-ui/pull/789))
- **x11:** review of #789: no cookie to a squatted socket, writes never block the frame loop, synthetic events ignored
- **portal:** review of #922: a portal closing the shortcuts session builds a frame to bind again, an unanswered call wakes the loop to log it, and closing or hidden frames start the window list (#809, #810)
- **media:** review of #922: JPX colours aren't premultiplied twice by a Mask or a premultiplied cdef, and a PDF ColorSpace overrides a file's CMYK colr ([#800](https://github.com/forinda/z-ui/pull/800))
- **portal:** review of #922: global shortcuts ask again after a failed rebind, close an unanswered CreateSession's Request, and log a portal that never answers ([#809](https://github.com/forinda/z-ui/pull/809))
- **wayland:** review of #922: layer and lock surfaces report their size once configured, lose activation with the keyboard, and close for good when ended (#807, #808, #810)
- **net:** review of #922: WebSockets settle when stopped, read with max_unread 0, never open after a close, wake on a protocol failure, always answer a ping, and refuse non-minimal lengths ([#804](https://github.com/forinda/z-ui/pull/804))
- **media:** a JPEG 2000 tile's budget is given back only where its memory goes back, not into the caller's arena ([#800](https://github.com/forinda/z-ui/pull/800))
- **net:** a WebSocket's reader stops at max_unread within one read, not only between reads ([#804](https://github.com/forinda/z-ui/pull/804))
- **media:** review of #800: JPEG 2000 decodes held to memory and work bounds that fit real files
- **media:** JPEG 2000 RLCP packet order in O(resolutions), palette and DWT offsets widened before adding ([#800](https://github.com/forinda/z-ui/pull/800))
- **wayland:** the exit waits for an unlock poll the compositor alone, to a clock deadline ([#808](https://github.com/forinda/z-ui/pull/808))
- **wayland:** a lock surface draws only once configured, ends even with confirm_close, and an unanswered withdrawal is answered before exit ([#808](https://github.com/forinda/z-ui/pull/808))
- **wayland:** sync an unlock before any window is torn down, not after ([#808](https://github.com/forinda/z-ui/pull/808))
- **wayland:** review of #808: a session lock that can't kill the connection or stay locked by mistake
- **wayland:** review of #807: a layer surface closed before its first configure fails to open instead of hanging
- **wayland:** a layer surface the compositor closed is destroyed, as wlr-layer-shell asks ([#807](https://github.com/forinda/z-ui/pull/807))
- **net:** empty WebSocket messages count against max_unread too ([#804](https://github.com/forinda/z-ui/pull/804))
- **widgets:** review of #920: a find step made before the page with its match is read waits for it
- **widgets:** review of #920: a PDF view's Ctrl+A selects the page in view as it was pressed; a selection scrolled out of view stays the view's text and caret
- **widgets:** review of #920: a link cut off with the rest of a capped info bar message is no Tab stop
- **render:** review of #920: a PDF's gradient through a transform with no inverse fills with its last stop; a fallback's bounds hold a path's implicit start
- **render:** review of #920: a glyph a PDF draws as an image is drawn as far as its outline reaches
- **net:** review of #920: a request timing out while it waits to be tried again wakes the loop for its answer
- **net:** review of #920: a server event whose line began in an earlier chunk has room for its text
- **media:** review of #920: a PDF text box runs to where each glyph ends, wide ones before a step back and mirrored ones leftward
- **media:** review of #920: a JBIG2 image's coded data has room for its segments' headers past a scan's
- **media:** review of #920: a PDF page's text alone counts blended, masked and faded objects' groups as drawing does
- **core:** review of #920: an image under a modal's focus trap isn't offered to screen readers as focusable
- **builder:** review of #920: a file turned unreadable after a closed error is still confirmed and shown
- **builder:** review of #920: a closed error bar stays closed while its file is still unreadable, and a changed file's error shows again whatever its words
- **media:** review of #920: JBIG2 globals behind an image filter of their own are held to the globals' size too
- **builder:** review of #920: a live screen's error bar keeps its Close inside its cap and closed while the same failure is read again, drawn the frame after a draw failure; an asset file read to its end off Linux; a PDF's last caret ends a glyph cut part way, hits on sheared text measured across its slant, boxes over carets that go back
- **atspi:** review of #920: an image is focusable for screen readers only where its widget takes the focus, not for having an id
- **render:** review of #920: PDF export fits a border's corners as drawn, draws no zero-width stroke, rasterizes groups clipped by a stroke, isolates groups, fills degenerate gradients with their last stop, pulls a radial focus inside its circle, bounds strokes by their longest stretch, and embeds a collection's parsed face's own tables
- **net:** review of #920: a listen's headers held to the room beside zui's, a reconnection sends the last dispatched event's ID, an ID or event without memory dropped and counted, a stream's bytes taken only once their events have room, the whole request's time across its tries, and the loop woken for a cancelled retry and a finished stream's rest
- **media:** review of #920: JBIG2 regions combine by the page's operator unless its flags let theirs override it
- **media:** review of #920: a scan's coded data held to its size straight from the file too, a predictor's copy refused before it's made past the budget; a PDF view keeps its page pointers through the frame, takes several steps in order, gives the selection as the caller's own and counts texts that land late
- **media:** review of #920: text alone counts glyphs and images as drawn, TJ spaces and carets keep to the text budget, mirrored text's up carried, hits by nearest caret; a PDF view offers a reselection again and walks matches with pieces
- **builder:** review of #920: an update's errors told from the screen's, list rows and table cells checked and ended, the error bar cut to its height, unreadable screen files read again; Assets retire without allocating and read real bytes off Linux
- **test:** the consumer's asset test reads a failure's error as Assets now gives it
- **widgets:** preview's tests name an asset's failure as Assets now gives it
- **media:** every load numbers its media, so a PDF view sees an app's own document replaced at the same address ([#903](https://github.com/forinda/z-ui/pull/903))
- **widgets:** a date field's calendar button is a 24 px target at scale 1 ([#895](https://github.com/forinda/z-ui/pull/895))
- **widgets:** a combobox opened without typing lists every option, its current one active ([#891](https://github.com/forinda/z-ui/pull/891))
- **core:** what a scroll view scrolls out of sight takes no click ([#887](https://github.com/forinda/z-ui/pull/887))
- **widgets:** toastsIn places toasts in an area's corner; the tasks example keeps them clear of its drawer
- **widgets:** a list first laid out with no height scrolls to its selection once it has room
- **widgets:** a date field's calendar button stays inside a field narrower than its target
- **widgets:** a combobox pressed and typed into in one frame lists what the typing matches
- **atspi:** DoAction on a node half scrolled out clicks the middle of its shown part
- **core:** assets: files looked at again off the frame thread, budget kept once a frame stops drawing, a refused file not read again until it changes
- **builder:** PDF views sharing a binding agree on its state; two documents through one binding are an error, not freed pages
- **widgets:** an animation on screen keeps playing after a picture scrolled out of view
- **build:** an asset named zui.png no longer clashes with the generated module's own import
- **builder:** a screen file's slider and number field bounds reach the widget again

## [0.12.0] - 2026-12-22

### Added

- **builder:** radio groups, toggles, sliders, number and search fields, progress, icons, rich and shortcut labels, images ([#870](https://github.com/forinda/z-ui/pull/870))
- **builder:** fields, zui.Form fields, comboboxes, multi-selects, dropdowns, date, time and colour pickers, text areas ([#871](https://github.com/forinda/z-ui/pull/871))
- **builder:** scroll, panels, splits, expanders, view stacks, info bars, status bars and preference rows ([#872](https://github.com/forinda/z-ui/pull/872))
- **builder:** lists, tables and tab bars, with messages carrying a row's index or a move ([#873](https://github.com/forinda/z-ui/pull/873))
- **builder:** toolbars, menus, the palette, toasts, tooltips and the standard dialogs, actions heard as messages ([#874](https://github.com/forinda/z-ui/pull/874))
- **builder:** screen files hold every kind ZON can spell, styles, and icons by name ([#875](https://github.com/forinda/z-ui/pull/875))
- **builder:** form, signup, tasks and widgets built with zui.builder ([#876](https://github.com/forinda/z-ui/pull/876))
- **tools:** zig build docs-shots draws the website's reference screenshots ([#860](https://github.com/forinda/z-ui/pull/860))
- **builder:** zui.builder, screens as chains on one node model ([#856](https://github.com/forinda/z-ui/pull/856))
- **builder:** screens as ZON files: Screen, show, load and write ([#857](https://github.com/forinda/z-ui/pull/857))

### Changed

- **Breaking:** **Names that say what they hold** (#851). Search and replace:
  - a key event's key: `.key = .{ .key = .tab }` is `.key = .{ .sym = .tab }`, `e.key.key` is `e.key.sym`;
  - a platform window's pixel buffer (`Window.frame()`'s type) is `Buffer`, not `Frame`;
  - a theme's text sizes are `text_sizes`, their smallest `caption`: `f.theme.text.small` is `f.theme.text_sizes.caption`, `f.theme.text.body` is `f.theme.text_sizes.body`;
  - `f.popTheme()` is `f.pop()`, ending either `pushTheme` or `pushStyle`;
  - every `begin*` returns what its `.end()` closes: `const p = try w.beginPanel(...)` then `p.rect` and `p.end()` (was `w.endPanel(f)`); `if (try w.beginDialog(...)) |d|` then `d.rect` and `try d.end()` (was `w.endDialog(f)`), the same for `beginPopup`; `try fld.end()` for `w.endField(f, fld)`, and the same for expanders, reveals, fades, view stacks, navigation views, docks, dock layouts and the preferences dialog; an expander row: `const row = try g.beginExpanderRow(...)`, `if (row.open)` its rows, `try row.end()`;
  - `f.redraw_in = ms` is `f.redrawIn(ms)` (the soonest asked wins);
  - a grid cell's `.justify` and `.alignment` are `.main_align` and `.cross_align`;
  - `f.content` (the window less zui's title bar) is `f.client`;
  - `f.add(command)` is `f.draw(command)`; SVG and PDF draw into anything with `draw(DrawList.Command)`. ([#854](https://github.com/forinda/z-ui/pull/854))
- **Breaking:** **Draw command fields** say what they hold: every command names its area `bounds` (`.rect = .{ .rect = r }` is now `.rect = .{ .bounds = r }`, and the same for `border`, `shadow`, `image` and `push_group`), a glyph command's glyph is `id` (`.glyph = .{ .glyph = g }` is now `.glyph = .{ .id = g }`), and an image command's buffer size is `pixel_width` and `pixel_height` (were `width` and `height`). A search and replace covers each; `border.width` and `line.width` are unchanged. ([#852](https://github.com/forinda/z-ui/pull/852))

### Fixed

- **builder:** keep a failed measurement's error, copy About credits, tell table cells apart by column, order shortcuts by their key, slider bounds and status bar size in files

## [0.11.0] - 2026-12-18

### Added

- **examples:** tasks, a small issue tracker ([#842](https://github.com/forinda/z-ui/pull/842))
- **debug:** zui-docs-mcp serves the published docs to AI tools over MCP ([#828](https://github.com/forinda/z-ui/pull/828))
- **wayland:** tablet pens arrive as pen events with pressure, tilt and the eraser, and work as a pointer ([#827](https://github.com/forinda/z-ui/pull/827))
- **wayland:** touchscreens tap, scroll and fling; touchpad swipes and pinches arrive as gesture events ([#826](https://github.com/forinda/z-ui/pull/826))
- **text:** the Universal Shaping Engine for Sinhala, Tibetan, Balinese and the other USE scripts ([#825](https://github.com/forinda/z-ui/pull/825))
- **media:** PDF encryption, blend modes, soft masks, annotations and Type 1 fonts ([#822](https://github.com/forinda/z-ui/pull/822))
- **media:** SVG masks, filters and text ([#783](https://github.com/forinda/z-ui/pull/783))
- **media:** WebP, BMP and ICO decoders ([#782](https://github.com/forinda/z-ui/pull/782))
- **media:** ICC color profiles for PNG, JPEG and PDF images ([#781](https://github.com/forinda/z-ui/pull/781))

### Fixed

- **core:** the mouse leaving while a finger has the pointer leaves the finger's
- **wayland:** a pen gone to another window within a frame leaves the first
- **svg:** unpainted and masked geometry kept for filter regions; filter names charged
- **font:** a context's walk back pays for the positions it goes over
- **debug:** docs-mcp says a page isn't UTF-8, not that pages.json didn't read
- **wayland:** a pen's down serial is the latest input's, as a tap's
- fifth review round: PDF repair decrypts once, SVG result names trimmed once, gestures cancelled with the pointer, touch serials kept
- **media:** SVG: a filter's attributes, read again at each use, are charged to the work budget
- **media:** SVG: a group its clip or mask hides wholly keeps its geometry in its ancestors' object bounding box
- **media:** PDF: a stream's indirect /Filter and /DecodeParms are resolved before its crypt method is chosen
- **media:** PDF: a form past the scan budget is refused, so its soft mask isn't installed
- **font:** a context counts its positions once, its walks charged to the work budget; GPOS counts none
- **debug:** zui-docs-mcp: a search's query is bounded and its scan of page text kept within a work budget
- **core:** a fling steps only when a frame can take the step, so reduced motion coming on leaves none queued
- **core:** a finger held when the mouse or a pen takes the pointer lets go, as a fling does
- **media:** SVG: a filtered element's layer isn't cut to its clip or mask, which go on the filter's result
- **render:** a blur far wider than a narrow layer works each line through its kernel, not across its room
- **font:** a nested lookup's changes move a context's positions as HarfBuzz's, a ligature's taken glyphs left out
- **media:** SVG: an object bounding box leaves out strokes and the renderer's padding
- **media:** PDF: a soft mask whose form was refused isn't installed
- **media:** PDF: Identity crypt filters charge nothing to the budget
- **debug:** zui-docs-mcp: a page that isn't UTF-8 is an error, a search reads no more once a page didn't fit the cache
- **core:** a fling stops when the mouse or a pen takes the pointer, or reduced motion comes on
- **core:** a press held as a modal dialog opens over its window lets go
- **wayland:** a pen's buttons carry the modifiers held
- **core:** touches read in the scale the events before them said; a finger or fling keeps its place when it changes
- **font:** a nested lookup that takes a glyph and adds one leaves later records the input as changed
- **render:** a box blur keeps what spreads past its line's ends between passes
- **media:** SVG: an object bounding box is its content's geometry, not cut by a child's clip
- **media:** SVG: feMerge's children charged to the work budget too
- **debug:** zui-docs-mcp keeps no page past its cache budget, read_page's too
- **media:** PDF: the Encrypt dictionary kept past a rebuilt trailer, for streams' named crypt filters
- **media:** PDF: an image under a soft mask too deep to nest keeps its opacity
- **media:** PDF fonts: a name found is its glyph, .notdef too; a growth refused gives its budget back
- **core:** a touch or fling cut by a modal dialog lets its pointer leave, input queued before it opened dropped
- **media:** VP8: a partition that ran out stays run out, partitions no row reads may be empty, the last never
- **media:** PDF: an image faded and blended draws in one group, blending with the page
- **media:** XML: an element's text past 4 GiB is too large, not a trap
- **media:** SVG: a blur's axes follow the element's turn (quarter turns exact)
- **media:** SVG: a mask's geometry doesn't widen its group's or ancestors' boxes
- **media:** SVG: a filter's children and a text's bytes, read again at each use, charged to a work budget (Options.max_work)
- **core:** touch, gesture and pen input builds a frame again before it's shown; a fling stops when a modal dialog opens over its window
- **media:** SVG text: trimmed chunks don't move the pen, font-size 0 and em, a switch passes text by without faces, tspan opacity
- **render:** a blur wider than its layer keeps its strength, one too small to show leaves it as it is
- **media:** PDF: a soft mask set between a path and its paint leaves the path to be painted
- **media:** PDF: a stream's named /Crypt filter decrypts with its own method
- **media:** PDF: R4 RC4 keys of the crypt filter's length, the index rebuilt before an Encrypt dictionary is given up on, object streams scanned again once it's known
- **media:** PDF Type 1: room kept for the .notdef made, eexec found in one pass
- **media:** PDF Type 1: .notdef is glyph 0, widths read to hsbw only, the eexec part found by Length1 or outside comments, decoding charged to the document's budget
- **debug:** zui-docs-mcp follows no redirect, a search reads no more pages once the site is unreachable
- **font:** GPOS values saturate past i32, USE vowel constraints kept apart by ZWJ and ZWNJ
- **media:** VP8: the loop filter level clamped once as libwebp, partitions that run out refused
- **media:** WebP: a bitstream of another size than its box refused before decoding, a file cut short of its RIFF size refused
- **media:** PNG and WebP read only their first ICC profile chunk
- **media:** ICC: curves past 1 clip to 1, AToB profiles unsupported, the identity checked at every 12-bit level and mixed colors
- **font:** a pass's buffer stays within its cap, gone glyphs counted
- **media:** BMP: a 255-pixel RLE4 run doesn't overflow, a short 32-bit file's missing rows stay transparent
- **font:** a pass of many ligatures takes linear time: components leave the buffer once the lookup is done

### Other

- **Masks in draw lists and SVG items**: `DrawList.Command` and `zui.media.svg.Item` have a new `end_mask` tag (a
  group with a `mask` draws its mask up to it, then its content). A renderer or a walk over SVG items that switches on
  every tag adds a case for it: skip it when you don't draw masks, or start drawing the group's content there.

## [0.10.0] - 2026-12-17

### Added

- **text:** Indic scripts shaped as HarfBuzz shapes them ([#771](https://github.com/forinda/z-ui/pull/771))
- **core:** dates and numbers in the user's format, from CLDR ([#770](https://github.com/forinda/z-ui/pull/770))
- **core:** translated strings from gettext catalogs, and CLDR plural rules ([#769](https://github.com/forinda/z-ui/pull/769))
- **core:** the user's locale and right-to-left layouts ([#768](https://github.com/forinda/z-ui/pull/768))
- **font:** COLRv1 color glyphs ([#767](https://github.com/forinda/z-ui/pull/767))
- **font:** variable fonts: instances by axis values, outlines through gvar and CFF2 blend, advances and metrics through HVAR and MVAR ([#766](https://github.com/forinda/z-ui/pull/766))

### Fixed

- **font:** would-substitute counts each ligature component it compares
- **font:** one would-substitute call shares one work budget across its lookups
- **font:** would-substitute compares the glyphs as given, counts every ligature record, and keeps context for old-spec Indic fonts and Malayalam
- **font:** a COLRv1 group clip counts its outline before taking its bounds
- **font:** an instance of a font whose box is upside down clamps its outline without a panic
- **font:** review of #772: gettext headers as gettext reads them, CFF2 stores checked, degenerate COLR gradients, shared gvar work, instance outlines kept in their box, Indic would-substitute and masks as HarfBuzz's
- **font:** a composite glyph stops decoding at a sink past its budget
- **font:** COLRv1 outlines stopped as they pass the segment budget; Indic merges that change clusters tested linear
- **font:** bounded work on hostile fonts, catalogs and Indic text

## [0.9.0] - 2026-12-17

### Added

- **widgets:** split dividers in a quieter divider color, the theme's own ([#774](https://github.com/forinda/z-ui/pull/774))
- **widgets:** export popupMenu, a menu the app opens itself ([#773](https://github.com/forinda/z-ui/pull/773))
- **widgets:** a searchable combobox row in preferences groups ([#755](https://github.com/forinda/z-ui/pull/755))
- **widgets:** the palette tells the highlighted item and opens on one ([#754](https://github.com/forinda/z-ui/pull/754))
- **render:** images drawn through a transform, turned and sheared; PDF images placed exactly ([#761](https://github.com/forinda/z-ui/pull/761))
- **atspi:** large texts read by screen readers through a window, the rest asked of the app ([#760](https://github.com/forinda/z-ui/pull/760))
- **widgets:** dock layout panels detached into windows and docked back ([#759](https://github.com/forinda/z-ui/pull/759))
- **widgets:** dock layouts of splits and tab stacks, tabs dragged to dock ([#758](https://github.com/forinda/z-ui/pull/758))
- **widgets:** dock areas along the edges of the window ([#757](https://github.com/forinda/z-ui/pull/757))

### Changed

- **render:** a full window of text drawn on every core, each band reading only its own commands ([#756](https://github.com/forinda/z-ui/pull/756))

### Fixed

- **core:** large texts' edits from frames built again reach the frame shown; docs for the dock exports and semantics.Id
- review of the v0.9.0 batch: dock homes, splits and focus, text windows read whole, edits sent once, image slivers and edges

## [0.8.0] - 2026-12-16

### Added

- **widgets:** image view and PDF view ([#742](https://github.com/forinda/z-ui/pull/742))
- **widgets:** split into n panes, collapsible, sizes saved ([#740](https://github.com/forinda/z-ui/pull/740))
- **widgets:** the desktop's 12 or 24 hour clock ([#739](https://github.com/forinda/z-ui/pull/739))
- **widgets:** gutter clicks say which event made them ([#738](https://github.com/forinda/z-ui/pull/738))
- **widgets:** concealed spans in text areas ([#737](https://github.com/forinda/z-ui/pull/737))
- **widgets:** an icon per tab ([#736](https://github.com/forinda/z-ui/pull/736))

### Fixed

- **widgets:** review of #743: a text area without fonts, grid lines past 2^24 pixels, splits' prefixes

## [0.7.0] - 2026-12-15

### Added

- **Any window can close first.** Closing the main window while others are open now closes it alone, and `run` returns when the last window closes. Timers, posts, fds, portal answers, requests, sign-ins and the tray move to the first window still open; `Frame.hears` says which frame gets them. To quit the whole app when the main window closes, as before, call `f.closeWindowOf(id)` for each other window in the main window's frame that hears `.close`. ([#717](https://github.com/forinda/z-ui/pull/717))
- **widgets:** zui v0.7.0 batch 2: button variants, real font weights and a type scale, a preferences dialog ([#710](https://github.com/forinda/z-ui/pull/710))
- **widgets:** a preferences dialog: pages in a sidebar, search across every row, sub-pages, a narrow layout ([#708](https://github.com/forinda/z-ui/pull/708))
- **core:** an app's Edit menu acts on the focused text field (Frame.edit, Frame.canEdit) ([#688](https://github.com/forinda/z-ui/pull/688))
- **Screen readers see every window**: each of an app's windows is its own frame under the application, its nodes at
  paths of their own, its events and activation its own. `Bridge.takeRequests` now returns `[]const Bridge.Asked`
  (`window`, `request`) in place of `[]const Bridge.Request`: an app driving the bridge itself reads `.request`, and does
  it in the window `.window` names (0 is the main one). Apps using `Ui.run` change nothing. ([#702](https://github.com/forinda/z-ui/pull/702))
- **portal:** a second launch hands its working folder and environment to the running instance ([#671](https://github.com/forinda/z-ui/pull/671))

### Changed

- **Breaking:** **widgets:** window controls by the desktop's layout, a modified dot on tabs; a second launch's folder and environment ([#673](https://github.com/forinda/z-ui/pull/673))

### Fixed

- **widgets:** a non-closable modified tab keeps its dot on hover; window controls don't overlap on a narrow bar ([#675](https://github.com/forinda/z-ui/pull/675))
- **Window controls follow the desktop's button layout**: with GNOME's `close,minimize,maximize:` (controls on the
  left), `windowControls` draws only those the layout puts at the end (none there), and the rest are
  `windowControlsStart`'s. An app with its own title bar (`Ui.title_bar = .app`) calls both, at the start and at the
  end of its bar, and keeps room for the wider of the two on each side so a centered title stays centered. ([#674](https://github.com/forinda/z-ui/pull/674))

### Other

- zui v0.7.0 batch 3: windows close in any order, raise, debug windows, theme pairs JSON, wrapping and late tooltips, child processes ([#719](https://github.com/forinda/z-ui/pull/719))
- zui v0.7.0 batch: zoom, edit menu, every window for screen readers, navigation widgets, test finders, a11y audit, portal and dialog parents ([#705](https://github.com/forinda/z-ui/pull/705))

## [0.6.0] - 2026-12-12

### Added

- **text:** zui.text.case, simple case mappings for apps ([#660](https://github.com/forinda/z-ui/pull/660))
- **widgets:** underline metrics and the text area's underline for apps drawing their own text ([#661](https://github.com/forinda/z-ui/pull/661))
- **widgets:** a public caret blink; text areas' carets blink too ([#662](https://github.com/forinda/z-ui/pull/662))
- **widgets:** preference rows with a button at their end (a suffix) ([#663](https://github.com/forinda/z-ui/pull/663))
- **widgets:** a find bar's count for a search still running ([#654](https://github.com/forinda/z-ui/pull/654))
- **widgets:** say which controls and keys are a find bar's before it's built ([#655](https://github.com/forinda/z-ui/pull/655))
- **render:** golden screenshot tests for apps: zui.testing.golden and zui.png ([#645](https://github.com/forinda/z-ui/pull/645))

### Changed

- **Breaking:** **Find bar:** with `Options.select_all`, Alt+Enter in the find field selects every match: `FindChange` has a new `select_all` (its `Texts` as they were at the key, only when there are matches), so a `switch` over a find bar's changes needs a `.select_all` prong (`.select_all => {}` to ignore it). Ctrl+Alt+Enter in the find field now replaces all too while the replace row shows. ([#656](https://github.com/forinda/z-ui/pull/656))
- **widgets:** palette and combobox rank only when the query or items change ([#651](https://github.com/forinda/z-ui/pull/651))

### Fixed

- **widgets:** review of the stack on main: findBarTakes after the bar, narrow suffix rows ([#664](https://github.com/forinda/z-ui/pull/664))
- review of the find bar and palette stack ([#658](https://github.com/forinda/z-ui/pull/658))
- **text:** text with no faces measures 0 wide instead of panicking ([#650](https://github.com/forinda/z-ui/pull/650))
- **wayland:** openFromEnv says AccessDenied for a socket the app may not open ([#652](https://github.com/forinda/z-ui/pull/652))
- **widgets:** a narrow find bar leaves out what doesn't fit ([#653](https://github.com/forinda/z-ui/pull/653))
- **widgets:** typing right after a find bar's show isn't lost while it slides in ([#657](https://github.com/forinda/z-ui/pull/657))
- **widgets:** palette shortcuts clear of the scrollbar ([#646](https://github.com/forinda/z-ui/pull/646))

## [0.5.0] - 2026-12-10

### Added

- **widgets:** tooltips stay shown while the pointer is on them ([#613](https://github.com/forinda/z-ui/pull/613))
- **net:** requests from frames: f.fetch on a worker, timeouts, limits, cancel ([#615](https://github.com/forinda/z-ui/pull/615))
- **net:** downloads to a file: progress, .part and rename, resume, checksum ([#616](https://github.com/forinda/z-ui/pull/616))
- **portal:** app URL schemes handed to the running instance ([#617](https://github.com/forinda/z-ui/pull/617))
- **net:** sign-in for native apps: PKCE, loopback and scheme redirects, device code ([#618](https://github.com/forinda/z-ui/pull/618))
- **portal:** secrets in the desktop's keyring over the Secret Service ([#619](https://github.com/forinda/z-ui/pull/619))
- **widgets:** async form checks: debounced, latest wins, pending ([#620](https://github.com/forinda/z-ui/pull/620))
- **widgets:** progress value text, a bar's value in words for screen readers ([#622](https://github.com/forinda/z-ui/pull/622))
- **widgets:** the color picker picks a color from the screen through the Screenshot portal ([#614](https://github.com/forinda/z-ui/pull/614))
- **examples:** a time label on the widgets example's Settings tab ([#605](https://github.com/forinda/z-ui/pull/605))
- **widgets:** Escape hides a tooltip, and a tooltip can name its widget ([#603](https://github.com/forinda/z-ui/pull/603))

### Fixed

- **core:** every click before a frame is heard, each in a frame of its own ([#612](https://github.com/forinda/z-ui/pull/612))
- **core:** the default invalid color passes 4.5:1 on light surfaces ([#608](https://github.com/forinda/z-ui/pull/608))
- **render:** a threaded render allocates the same whichever thread draws which band ([#610](https://github.com/forinda/z-ui/pull/610))

## [0.4.0] - 2026-12-09

### Added

- **time:** calendar values in zui.time, and the date picker on them ([#589](https://github.com/forinda/z-ui/pull/589))
- **time:** months and weeks: a month's grid and text, stepping through days, the nth weekday, ISO week dates ([#591](https://github.com/forinda/z-ui/pull/591))
- **time:** ISO 8601 text: reading dates, times, offsets, annotations and durations, writing durations ([#592](https://github.com/forinda/z-ui/pull/592))
- **time:** time zones from TZif files and POSIX TZ strings: Instant, Zone, ZonedDateTime ([#593](https://github.com/forinda/z-ui/pull/593))
- **time:** now, today and the system's time zone; the date picker's today from the system ([#595](https://github.com/forinda/z-ui/pull/595))
- **time:** formatting dates and times for people: styles, fields, parts, patterns ([#596](https://github.com/forinda/z-ui/pull/596))
- **time:** relative time ("yesterday at 14:05", "5 minutes ago") and a time label widget ([#597](https://github.com/forinda/z-ui/pull/597))
- **time:** date ranges ("3 – 5 Jan 2026") and durations ("1 hour, 30 minutes") for people ([#599](https://github.com/forinda/z-ui/pull/599))
- **time:** typing dates in words ("tomorrow", "next fri", "12 dec"), the date field reading them back ([#600](https://github.com/forinda/z-ui/pull/600))
- **core:** date and time rules in zui.validate ([#601](https://github.com/forinda/z-ui/pull/601))
- **core:** follow the system's time zone and clock changes: timedate1, a wall-clock timer, Frame.redrawAt ([#602](https://github.com/forinda/z-ui/pull/602))
- **build:** zui's own benchmarks in CI, with budgets ([#548](https://github.com/forinda/z-ui/pull/548))
- **text:** script runs (UAX #24), each shaped with its own script's features ([#552](https://github.com/forinda/z-ui/pull/552))
- **font:** GPOS lookups: marks, cursive attachment, contextual positioning ([#553](https://github.com/forinda/z-ui/pull/553))
- **text:** Arabic shaping: joining forms and the Arabic features ([#554](https://github.com/forinda/z-ui/pull/554))
- **font:** color emoji: CBDT/CBLC bitmaps and COLRv0/CPAL layers ([#555](https://github.com/forinda/z-ui/pull/555))
- **widgets:** several carets and selections in textArea ([#556](https://github.com/forinda/z-ui/pull/556))
- **core:** clipboard formats: several MIME types, HTML and images ([#558](https://github.com/forinda/z-ui/pull/558))
- **wayland:** drag out to other apps: files, text and images ([#559](https://github.com/forinda/z-ui/pull/559))
- **core:** several windows per app ([#560](https://github.com/forinda/z-ui/pull/560))
- **wayland:** native popups: menus, dropdowns and tooltips as xdg_popup surfaces ([#565](https://github.com/forinda/z-ui/pull/565))
- **portal:** a tray icon with a menu (StatusNotifierItem) ([#568](https://github.com/forinda/z-ui/pull/568))
- **widgets:** a color picker, inline or under a color button ([#571](https://github.com/forinda/z-ui/pull/571))
- **widgets:** a date and time picker ([#576](https://github.com/forinda/z-ui/pull/576))
- **icons:** Lucide bundled, Iconify sets and SVG folders as Zig icons, run-time icons from SVG ([#521](https://github.com/forinda/z-ui/pull/521))
- **core:** per-widget styles and scoped themes ([#522](https://github.com/forinda/z-ui/pull/522))
- **core:** flex wrap, percent sizes, grow weights and stretch ([#523](https://github.com/forinda/z-ui/pull/523))
- **layout:** grid: fixed, fit and fr tracks, spans, gaps and per-cell alignment ([#524](https://github.com/forinda/z-ui/pull/524))
- **examples:** hello, todo and widgets laid out by zui.layout ([#525](https://github.com/forinda/z-ui/pull/525))
- **widgets:** rich label: spans with style, links and selectable text ([#526](https://github.com/forinda/z-ui/pull/526))
- **widgets:** info bar: a message above content with a severity, actions and a close ([#527](https://github.com/forinda/z-ui/pull/527))
- **widgets:** form fields: a label, hint, error and required mark around any control ([#529](https://github.com/forinda/z-ui/pull/529))
- **core:** input validation: a standard set of rules apps extend ([#533](https://github.com/forinda/z-ui/pull/533))
- **widgets:** form engine: values, paths, rules, errors and submit ([#535](https://github.com/forinda/z-ui/pull/535))
- **widgets:** multi-step forms and a step indicator ([#536](https://github.com/forinda/z-ui/pull/536))
- **widgets:** combobox and multi-select ([#537](https://github.com/forinda/z-ui/pull/537))
- **widgets:** tall menus scroll; tabs overflow, close and reorder ([#538](https://github.com/forinda/z-ui/pull/538))
- **widgets:** preference rows and an about dialog ([#540](https://github.com/forinda/z-ui/pull/540))
- **widgets:** styled spans in textArea: colors, bold and italic, underlines, backgrounds ([#541](https://github.com/forinda/z-ui/pull/541))
- **widgets:** a gutter beside the text area: line numbers and markers ([#542](https://github.com/forinda/z-ui/pull/542))
- **widgets:** a find bar: query, toggles, the caller's count, next and previous, replace ([#543](https://github.com/forinda/z-ui/pull/543))
- **widgets:** folding in textArea: caller-given line ranges, a placeholder, fold chevrons in the gutter ([#544](https://github.com/forinda/z-ui/pull/544))
- **text:** bold and italic: bundled JetBrains Mono Bold and Italic, styled runs, made-up fallback ([#499](https://github.com/forinda/z-ui/pull/499))
- **font:** faster startup: the font catalog cached, faces mapped and read when first used ([#500](https://github.com/forinda/z-ui/pull/500))
- **core:** the app's own timers, fds and worker results in the frame loop ([#501](https://github.com/forinda/z-ui/pull/501))
- **core:** actions: one command for menus, the palette, shortcuts and the desktop ([#502](https://github.com/forinda/z-ui/pull/502))
- **portal:** file dialogs: open, save and choose a folder through the FileChooser portal ([#503](https://github.com/forinda/z-ui/pull/503))
- **core:** focus groups: radios and toolbars as one Tab stop, arrows inside ([#506](https://github.com/forinda/z-ui/pull/506))
- **widgets:** badge, segmented control and toggle group ([#507](https://github.com/forinda/z-ui/pull/507))
- **widgets:** toolbar of actions, the ones that don't fit in a more menu ([#508](https://github.com/forinda/z-ui/pull/508))
- **widgets:** transitions: hover fades, checks, sliding underlines, popups and toasts fade in ([#509](https://github.com/forinda/z-ui/pull/509))
- **widgets:** expander and accordion, revealed with a glide ([#510](https://github.com/forinda/z-ui/pull/510))
- **widgets:** spinner, indeterminate progress and a progress ring ([#511](https://github.com/forinda/z-ui/pull/511))
- **widgets:** text field undo, password mode, word and Shift+click select, caret blink ([#512](https://github.com/forinda/z-ui/pull/512))
- **wayland:** primary selection: select to copy, middle-click to paste ([#513](https://github.com/forinda/z-ui/pull/513))
- **render:** anti-aliased clip edges between pixels ([#514](https://github.com/forinda/z-ui/pull/514))
- **portal:** follow the desktop's color scheme, accent and settings ([#489](https://github.com/forinda/z-ui/pull/489))
- **portal:** open links and files in their default app ([#490](https://github.com/forinda/z-ui/pull/490))
- **portal:** keep the screen on and the computer awake while working ([#491](https://github.com/forinda/z-ui/pull/491))
- **portal:** notifications with actions ([#492](https://github.com/forinda/z-ui/pull/492))
- **portal:** single instance: a second launch hands its files to the first ([#493](https://github.com/forinda/z-ui/pull/493))
- **core:** settings and data paths: XDG directories and a typed settings store ([#494](https://github.com/forinda/z-ui/pull/494))
- **core:** the app can refuse a close (confirm_close, close_requested, closeWindow) ([#495](https://github.com/forinda/z-ui/pull/495))
- **wayland:** window size limits, fullscreen, an initial size and saved geometry ([#496](https://github.com/forinda/z-ui/pull/496))
- **core:** animated values: tween, cubic-bezier easing and spring per key ([#497](https://github.com/forinda/z-ui/pull/497))
- **core:** reduced motion: animations snap when the desktop or the app says so ([#498](https://github.com/forinda/z-ui/pull/498))
- **atspi:** Action, Value and Text: screen readers press, set and read widgets ([#486](https://github.com/forinda/z-ui/pull/486))
- **atspi:** export the semantic tree to screen readers over AT-SPI2 ([#480](https://github.com/forinda/z-ui/pull/480))
- **atspi:** focus, state, name, value and children changes as AT-SPI events ([#481](https://github.com/forinda/z-ui/pull/481))
- **render:** text contrast and gamma for glyph coverage, so light themes read as heavy as dark ([#483](https://github.com/forinda/z-ui/pull/483))
- **font:** light vertical autohinting: x-height on the pixel grid at small sizes ([#484](https://github.com/forinda/z-ui/pull/484))
- **core:** contrast audit for themes: every pair zui draws, checked against WCAG ([#485](https://github.com/forinda/z-ui/pull/485))
- **dbus:** wire format, bus address and SASL EXTERNAL, from the spec ([#475](https://github.com/forinda/z-ui/pull/475))
- **dbus:** connection: calls, replies, signals, exported objects, fds ([#477](https://github.com/forinda/z-ui/pull/477))

### Changed

- **Breaking:** **High contrast**: frames draw with `Theme.highContrast()` of the app's theme when `ui.high_contrast` says so, or,
  while it is null, when the desktop asks for more contrast (`ui.system.contrast`): an app's `true` or `false` wins over
  the desktop's setting. Pure black or white behind, text at 7:1 (WCAG 1.4.6) on the pairs the audit checks, edges and
  marks at 4.5:1, the accent and syntax hues kept; syntax colors are raised against the background only, not against a
  selection behind them. A theme's `level` (`.aa`, `.aaa`) sets what `audit` asks; `Theme.Criterion` gained
  `.text_enhanced` (1.4.6), so an exhaustive switch on it needs that arm. Audit lines now read `… is 4.48:1, under 4.5:1
  (WCAG 1.4.3; #777777 on #ffffff)`. ([#505](https://github.com/forinda/z-ui/pull/505))
- **Breaking:** **`Window.openFromEnv` says why it failed**: `error.NoDisplay` (no `XDG_RUNTIME_DIR` for a relative name, or no
  `WAYLAND_DISPLAY` and nothing at `wayland-0`; it was `NoRuntimeDir`), `error.ConnectionRefused` (no compositor at the
  socket; it was `Disconnected`) and `error.MissingGlobal`, the global named in a `Window.Diagnostics`. `openFromEnv`
  and `Window.open` take it last: write `openFromEnv(gpa, env, title, null)`, or pass `&diag` to read
  `diag.missing_global`. ([#487](https://github.com/forinda/z-ui/pull/487))
- **Breaking:** **Semantic tree**: a tab shown and a list, tree or table row selected now say `selected` (was `checked`); a list with
  `tree` is a `tree` of `treeitem`s. Read `state.selected` where you read `state.checked` for these, and describe your
  own tabs and rows with `.selected = ...`. New: states `checkable`, `expandable`, `has_popup`, `busy`; roles `tree`,
  `treeitem`, `link`, `toolbar`, `alert`, `tab_panel`; relations `labelled_by`, `described_by`, `controls` (and
  `Frame.relate`), exported over AT-SPI; `beginPanel`/`endPanel` for a panel that holds its widgets; `TabsOptions.panel`. ([#488](https://github.com/forinda/z-ui/pull/488))
- **render:** SIMD blending and rows across threads ([#550](https://github.com/forinda/z-ui/pull/550))
- **render:** cache shrunk images instead of averaging every redraw ([#551](https://github.com/forinda/z-ui/pull/551))

### Fixed

- **build:** a change file deleted and added again is the later pull request's ([#549](https://github.com/forinda/z-ui/pull/549))
- **font:** a font changed within a timestamp's granularity of the scan is a rescan ([#557](https://github.com/forinda/z-ui/pull/557))
- **build:** the read-only hook takes only GitHub REST paths and known gh flags ([#575](https://github.com/forinda/z-ui/pull/575))
- **build:** the read-only hook refuses unquoted glob characters ([#574](https://github.com/forinda/z-ui/pull/574))
- **build:** the read-only hook splits words as the shell does ([#573](https://github.com/forinda/z-ui/pull/573))
- **build:** stacked pull requests each get a changelog line ([#547](https://github.com/forinda/z-ui/pull/547))
- **wayland:** a paster gone before we write is EPIPE, never SIGPIPE ([#504](https://github.com/forinda/z-ui/pull/504))

## [0.3.0] - 2026-12-07

### Added

- **render:** vector paths: fills, strokes, dashes, gradients, transforms ([#369](https://github.com/forinda/z-ui/pull/369))
- **debug:** stats: frame time percentiles, cache numbers, the app's own ([#361](https://github.com/forinda/z-ui/pull/361))
- **widgets:** menu bar and context menus from the keyboard ([#360](https://github.com/forinda/z-ui/pull/360))
- **wayland:** themed cursors where cursor-shape-v1 is missing ([#359](https://github.com/forinda/z-ui/pull/359))
- **widgets:** number field and toasts ([#358](https://github.com/forinda/z-ui/pull/358))
- **widgets:** tooltips show for keyboard focus and describe their widget ([#356](https://github.com/forinda/z-ui/pull/356))

### Changed

- **Breaking:** **Submenus:** a `MenuItem` with `items` opens them beside it, hovered or with Right/Enter; Left or Escape closes
  it. `contextMenu` now returns a `MenuPick` (`.item`, and `.sub` for a choice in the submenu) instead of the item's
  index: write `|p| ... p.item` where you wrote `|i| ... i`. `MenuChoice` gains `.sub` too. ([#357](https://github.com/forinda/z-ui/pull/357))
- 4K frames under budget: per-paragraph text area, damage from both ends, corners-only shapes ([#362](https://github.com/forinda/z-ui/pull/362))

### Fixed

- **render:** a glyph with a bad position or size, or too large, draws nothing ([#354](https://github.com/forinda/z-ui/pull/354))

## [0.2.0] - 2026-12-05

### Added

- **build:** the notices apps ship for what zui compiles in ([#351](https://github.com/forinda/z-ui/pull/351))
- **wayland:** Window.setAppId, the app's name and icon on the desktop ([#350](https://github.com/forinda/z-ui/pull/350))

## [0.1.0] - 2026-12-05

The first release: zui is usable on Linux (Wayland). Pre-1.0, so the API will change. Windows and macOS come with
v1.0.

### Added

- **Window:** `zui.Window` on Wayland, spoken over its socket with no libwayland.
  - `openFromEnv` opens on the display the environment names.
  - HiDPI with fractional scale.
  - Server-side decorations where the compositor offers them. Elsewhere (GNOME) zui draws a title bar and resize borders, or the app draws its own (`Ui.title_bar`).
  - Clipboard.
  - Input methods (`text-input-v3`).
  - Keyboard layouts from the compositor's XKB keymap, with dead keys and Compose.
  - Cursor shapes.
- **Headless window:** frames drawn into memory, input injected, a clock stepped by the test. It's how zui and its apps are tested.
- **Rendering:** a CPU renderer.
  - Linear-light blending.
  - Rounded rectangles, borders, shadows, lines, images, clipping.
  - Only changed areas are redrawn and shown (damage tracking).
- **Fonts:** an OpenType/TrueType engine.
  - Outlines: TrueType and CFF/CFF2.
  - `.ttc` collections.
  - Kerning (GPOS and `kern`).
  - Ligatures and contextual alternates (GSUB).
  - A glyph cache.
  - System font discovery with fallback.
  - JetBrains Mono and Inter bundled.
- **Text:** shaped runs; hit testing at grapheme cluster boundaries; wrapping; fuzzy matching. Unicode 17 throughout:
  - grapheme clusters (UAX #29), bidirectional text (UAX #9) and line breaking (UAX #14), each checked against Unicode's own test files
  - general categories and simple case mapping, built from the Unicode Character Database
- **UI core:** immediate mode with widget state kept by stable ids.
  - Input routing: hover, press, focus, Tab order, focus traps.
  - Layers: modal, popup, tooltip.
  - A flexbox subset for layout.
  - Themes (dark and light, WCAG contrast tested).
  - A semantic tree for accessibility and agents.
  - A debug server and `zui-mcp` for driving an app from tests and agents.
- **Widgets:**
  - **Text and images:** label, icon, image, separator.
  - **Controls:** button, checkbox, switch, radio, slider, progress bar.
  - **Text entry:** text field; multi-line text area with undo.
  - **Containers:** split, panel, tabs, status bar, virtualized list and tree.
  - **Overlays:** command palette, popup, context menu, dropdown, menu bar, dialog, tooltip.
  - **Window:** title bar and window controls.

### Changed

For apps that followed zui's main branch before this release:

- **Text modules:** `zui.run`, `zui.hit`, `zui.wrap`, `zui.utf8`, `zui.grapheme`, `zui.bidi`, `zui.linebreak`, `zui.category` and `zui.fuzzy` are now under `zui.text` (`zui.text.run`…).
- **Opening a window:** new `zui.Window.openFromEnv(gpa, init.environ_map, title)` does in one call what apps did with `wayland.Connection.socketPath`, `connect` and `wayland.Window.open`. Those three stay, for apps that connect some other way.
- **Title bar setting:** `Ui.decorations` and `Ui.Decorations` are now `Ui.title_bar` and `Ui.TitleBar`.

[Unreleased]: https://github.com/forinda/z-ui/compare/v0.21.0...HEAD
[0.21.0]: https://github.com/forinda/z-ui/releases/tag/v0.21.0
[0.20.0]: https://github.com/forinda/z-ui/releases/tag/v0.20.0
[0.19.0]: https://github.com/forinda/z-ui/releases/tag/v0.19.0
[0.18.0]: https://github.com/forinda/z-ui/releases/tag/v0.18.0
[0.17.1]: https://github.com/forinda/z-ui/releases/tag/v0.17.1
[0.17.0]: https://github.com/forinda/z-ui/releases/tag/v0.17.0
[0.16.0]: https://github.com/forinda/z-ui/releases/tag/v0.16.0
[0.15.0]: https://github.com/forinda/z-ui/releases/tag/v0.15.0
[0.14.0]: https://github.com/forinda/z-ui/releases/tag/v0.14.0
[0.13.0]: https://github.com/forinda/z-ui/releases/tag/v0.13.0
[0.12.0]: https://github.com/forinda/z-ui/releases/tag/v0.12.0
[0.11.0]: https://github.com/forinda/z-ui/releases/tag/v0.11.0
[0.10.0]: https://github.com/forinda/z-ui/releases/tag/v0.10.0
[0.9.0]: https://github.com/forinda/z-ui/releases/tag/v0.9.0
[0.8.0]: https://github.com/forinda/z-ui/releases/tag/v0.8.0
[0.7.0]: https://github.com/forinda/z-ui/releases/tag/v0.7.0
[0.6.0]: https://github.com/forinda/z-ui/releases/tag/v0.6.0
[0.5.0]: https://github.com/forinda/z-ui/releases/tag/v0.5.0
[0.4.0]: https://github.com/forinda/z-ui/releases/tag/v0.4.0
[0.3.0]: https://github.com/forinda/z-ui/releases/tag/v0.3.0
[0.2.0]: https://github.com/forinda/z-ui/releases/tag/v0.2.0
[0.1.0]: https://github.com/forinda/z-ui/releases/tag/v0.1.0
