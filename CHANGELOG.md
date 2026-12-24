# Changelog

What changed in each release of zui. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html): before 1.0, a minor version (0.2.0)
may break the API, and a patch version (0.1.1) doesn't.

Sections are generated from the pull requests merged for each release, their change files or else their titles
(`tools/changelog.zig`, `.changes/README.md`); a note on a whole release can be written under `[Unreleased]` and goes
at the top of the next one.

## [Unreleased]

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

[Unreleased]: https://github.com/forinda/z-ui/compare/v0.13.0...HEAD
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
