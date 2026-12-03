# How zui talks to Wayland

zui opens a window on Linux by speaking the Wayland protocol itself. There is no libwayland: the client opens a Unix
socket, writes protocol messages into it as bytes, and reads the compositor's messages back. This note walks through
that layer so you can read the code next to it.

Three files make up the layer, from the bottom up:

| File | What it does |
|---|---|
| `src/ui/platform/wayland/wire.zig` | The byte format of one message: `Header`, `Writer`, `Reader`, `Fixed` |
| `src/ui/platform/wayland/Connection.zig` | The socket: connect, send and receive messages, pass file descriptors, hand out object ids |
| `src/ui/platform/wayland/Window.zig` | One top-level window: globals, surface roles, configure, shared-memory buffers, frame callbacks, scaling |

`src/ui/core/Ui.zig` drives the window in its frame loop (`run`).

Specs:

- Wire format: <https://wayland.freedesktop.org/docs/html/ch04.html#sect-Protocol-Wire-Format>
- Core protocol (`wl_display`, `wl_registry`, `wl_surface`, `wl_shm`, ...):
  <https://gitlab.freedesktop.org/wayland/wayland/-/blob/main/protocol/wayland.xml>
- xdg-shell: <https://gitlab.freedesktop.org/wayland/wayland-protocols/-/blob/main/stable/xdg-shell/xdg-shell.xml>
- fractional-scale-v1:
  <https://gitlab.freedesktop.org/wayland/wayland-protocols/-/blob/main/staging/fractional-scale/fractional-scale-v1.xml>
- viewporter: <https://gitlab.freedesktop.org/wayland/wayland-protocols/-/blob/main/stable/viewporter/viewporter.xml>

## The model in one paragraph

Everything in Wayland is an object with a 32-bit id. The client sends *requests* to objects; the compositor sends
*events* from objects. Each object has an interface (`wl_surface`, `xdg_toplevel`, ...) that numbers its requests and
events from 0; that number is the *opcode*. The protocol XML files define the interfaces. Object 1 is always
`wl_display`, which exists before anything is sent. Every other object is created by a request that carries a
`new_id` argument: the client picks the id and the object exists from then on.

## The wire format (`wire.zig`)

A message is a sequence of 32-bit words in host byte order (little-endian on the machines we run on):

```
word 0   object id the message is sent to (request) or from (event)
word 1   (total size in bytes << 16) | opcode
rest     arguments, in the order the XML lists them
```

`Header` holds the two words as `object`, `opcode` and `size`. `Header.parse` returns null until the whole message
(all `size` bytes) is in the buffer, which is how the receiver knows it must read more.

Arguments:

| Type | Encoding |
|---|---|
| `int`, `uint`, `object`, `new_id` | one word |
| `fixed` | one word, signed 24.8 fixed point |
| `string` | length word (bytes including the trailing NUL, 0 = null string), the bytes, NUL, zero padding to 4 |
| `array` | length word, the bytes, zero padding to 4 |
| `fd` | nothing in the message; sent out of band (see below) |

`Fixed` is an `enum(i32)` holding the value times 256: `Fixed.fromInt(2)` is 512, `fromFloat(1.5)` is 384,
`fromFloat(-1.25)` is -320. `toFloat` divides by 256. Wayland uses it for pointer coordinates and similar values.

`Writer` encodes one message into a caller buffer. `begin` writes the object id and the opcode, leaving the size
blank; `uint`, `int`, `fixed`, `string` and `array` append arguments; `finish` patches the final length into the
high 16 bits of word 1. Writing past the buffer is treated as a bug (an assert), since messages are small and bounded
by `max_message_size` (4096, the limit libwayland uses).

`Reader` decodes the arguments of a received message, starting after the header. Each call checks that enough bytes
remain and returns `error.Truncated` otherwise, so a short message from the compositor is an error, not an
out-of-bounds read. `string` and `array` return slices into the message; `string` drops the NUL.

### Worked example: `xdg_toplevel.set_title("hello")`

In the window test, the `xdg_toplevel` has id 9, and `set_title` is request 2 of `xdg_toplevel`. `Window.open` sends
it with `c.request(w.toplevel, op.toplevel_set_title, .{title})`.

- The string `"hello"` is 5 bytes; with its NUL it is 6, so the length word is 6.
- The 6 bytes pad to 8.
- Total size: 8 (header) + 4 (length) + 8 (bytes) = 20 = 0x14.
- Word 1: `(20 << 16) | 2` = `0x00140002`.

The 20 bytes on the socket, little-endian:

```
09 00 00 00   object id 9
02 00 14 00   opcode 2 (low half), size 20 (high half)
06 00 00 00   string length 6
68 65 6c 6c   "hell"
6f 00 00 00   "o", NUL, 2 bytes padding
```

A longer one for comparison: `wl_registry.bind(name 1, "wl_compositor", version 6, id 4)` on object 2, opcode 0, is
8 + 4 + (4 + 16) + 4 + 4 = 40 bytes. `"wl_compositor"` is 13 bytes, 14 with the NUL, padded to 16. `bind` takes an
untyped `new_id`, which on the wire is three arguments: interface name, version, id.

## The connection (`Connection.zig`)

`socketPath` finds the compositor the way libwayland does: an absolute `WAYLAND_DISPLAY` is used as is, otherwise it
is joined to `XDG_RUNTIME_DIR`, and it defaults to `wayland-0`. `connect` opens a `SOCK_STREAM` Unix socket to that
path with raw syscalls from `std.os.linux`. `fromFd` wraps a socket that is already connected; the tests use it with
a `socketpair`. swala does `Connection.connect(socketPath(...))` in `src/editor/main.zig` and passes the result to
`Window.open`.

### Sending: `request` and `send`

`request(object, opcode, args)` is the one call the window code uses. `args` is a tuple in protocol order, and the
type of each element picks the encoding at compile time:

- `u32` or an integer literal: `uint` (also used for `object` and `new_id`)
- `i32`: `int`
- `wire.Fixed`: `fixed`
- `[]const u8`, `[]u8` or a string literal: `string`
- `Connection.Fd`: a file descriptor (no bytes in the message)

Anything else is a compile error. So `c.request(w.surface, op.surface_attach, .{ b.id, @as(i32, 0), @as(i32, 0) })`
is the whole of `wl_surface.attach(buffer, x, y)`.

`send` writes the encoded bytes with `sendmsg`. If the message has fds, they go in a control message of type
`SCM_RIGHTS` attached to the first `sendmsg` call. The kernel then installs new descriptors for the same files in
the receiving process. This is how the compositor gets access to our pixel memory. If the kernel accepts only part
of the message, `send` loops over the rest without the fds.

### Receiving: `receive`, `nextMessage`, `takeFd`

`receive` blocks in `recvmsg` until bytes arrive and appends them to `in`, a 16 KiB buffer (four times the maximum
message size). Unconsumed bytes are moved to the front first. Any `SCM_RIGHTS` descriptors in the control data are
queued in `fds`, a FIFO. A read of 0 bytes means the compositor hung up: `error.Disconnected`.

`nextMessage` returns the next complete message from the buffer, or null if only part of one has arrived. The
returned `Message` borrows the buffer and is valid until the next `receive`. Fds are not tied to a message on the
wire; they arrive in order, so the code that decodes an event with an fd argument calls `takeFd` to take the oldest
one.

`check` turns raw syscall results into errors: `EAGAIN` becomes `WouldBlock`; `EPIPE`, `ECONNRESET`, `ECONNREFUSED`,
`ENOENT` become `Disconnected`; anything else is logged and becomes `Unexpected`.

### Object ids

`newId` hands out client ids counting up from 2 (1 is `wl_display`). Ids are never reused; at `max_client_id`
(0xFEFFFFFF, below the server's range from 0xFF000000) it returns `error.OutOfIds`.

## Opening a window (`Window.zig` `open`)

### Globals and the registry

The compositor advertises the interfaces it offers as *globals*. To see them, the client creates a `wl_registry`
with `wl_display.get_registry`; the registry then sends one `global(name, interface, version)` event per global.
`name` is a number the compositor picks, not the interface string.

There is no "end of list" event. `roundtrip` solves this the standard way: it sends `wl_display.sync`, which creates
a `wl_callback`, and dispatches events until that callback's `done` arrives. The compositor answers in order, so by
then every global has been announced. `handle` records the ones we want in a `Globals` struct.

`bind` then sends `wl_registry.bind(name, interface, version, new_id)` for `wl_compositor`, `xdg_wm_base` and
`wl_shm`, at `min(advertised, ours)` (`compositor_version`, `wm_base_version`, `shm_version`). A missing one is
`error.MissingGlobal`. `wp_fractional_scale_manager_v1` and `wp_viewporter` are bound at version 1, and only when
both exist.

In the `open` test, ids come out as: registry 2, sync callback 3, `wl_compositor` 4, `xdg_wm_base` 5, `wl_shm` 6,
`wl_surface` 7, `xdg_surface` 8, `xdg_toplevel` 9.

Opcodes are written by hand in the `op` struct; the comment marks which are events.

### Roles and the configure handshake

A `wl_surface` is just a rectangle of pixels with no meaning. It becomes a window by getting a role:
`xdg_wm_base.get_xdg_surface`, then `xdg_surface.get_toplevel`. `open` then sets the title and commits the surface
with no buffer attached. That empty commit asks the compositor for a first configure.

Configure comes in two events:

1. `xdg_toplevel.configure(width, height, states)`: the suggested size. `handle` stores it in `pending_width` and
   `pending_height`. 0 means "you choose". `states` is an array of `u32` values (maximized, fullscreen, resizing,
   activated, …); `handle` notes whether `activated` (4) is among them.
2. `xdg_surface.configure(serial)`: the end of the batch. `handle` applies the pending size (only values > 0) and
   `activated` (the window has focus), sends
   `xdg_surface.ack_configure(serial)`, and sets `configured`.

`open` dispatches until `configured` is true, then falls back to 800 × 600 for any dimension still 0. The same
handling runs for every later configure, so a resize simply changes `width`/`height`, and the next `frame` sees it.

### Ping, close and errors

- `xdg_wm_base.ping(serial)` must be answered with `pong(serial)`, or the compositor marks the app as not
  responding. `handle` answers right away.
- `xdg_toplevel.close` queues a `close` event. The window does not close itself; the app's loop decides.
- Input and window changes become `Event`s (`src/ui/platform/event.zig`) in the window's queue: `resize` (in pixels,
  after configure or a scale change), `close`, and pointer events. `nextEvent` takes them; `inject` adds events as if
  the compositor had sent them, so tests and the debug server use the same path. Sizes and scales from the compositor
  are clamped (`max_pixels`, 1/4x to 8x) so absurd values can't overflow.
- `wl_display.error(object, code, message)` is logged and returned as `error.ProtocolError`. After a protocol error
  the compositor disconnects the client.

Events the window does not need (`wl_display.delete_id`, `wl_surface.enter`/`leave`, ...) are ignored.

`close` destroys the pool and the objects it created, best effort (the compositor may already be gone), then closes
the socket.

## Pixels: shared memory buffers

Wayland shows a surface only once a buffer is attached and committed. zui uses `wl_shm`: memory both processes map.

`createPool` (called from `frame` whenever the pixel size changes):

1. `memfd_create` makes an anonymous in-memory file; `ftruncate` sizes it for two buffers; `mmap` maps it shared.
2. `wl_shm.create_pool(id, fd, size)` sends the fd over `SCM_RIGHTS`. The compositor maps the same memory. Our copy of
   the fd is closed right after; the mapping stays.
3. `wl_shm_pool.create_buffer(id, offset, width, height, stride, format)` twice: buffer 0 at offset 0, buffer 1
   right after it. `stride` here is in bytes (width × 4); format 0 is ARGB8888, which every compositor supports.

The format: one `u32` per pixel, `0xAARRGGBB`, with premultiplied alpha (each color channel already multiplied by
alpha). This is the same layout as `render/Bitmap.zig`, so the renderer writes straight into the shared memory.

### Double buffering

Each `Buffer` has a `busy` flag. `present` sets it; the compositor's `wl_buffer.release` event clears it. While a
buffer is busy the compositor may still be reading it, so we must not draw into it.

`frame` returns the first buffer that is not busy as a `Frame`: a `pixels` slice, `width`/`height` in pixels, a
`stride` in pixels (not bytes), `scale`, and which `buffer` it is. If both are busy it dispatches events until one is
released. The contents are whatever was last drawn into that buffer.

`present(frame, damage)`:

1. Asks for a frame callback if none is pending (see below).
2. Sends scale changes (see HiDPI).
3. `wl_surface.attach(buffer, 0, 0)`.
4. Reports what changed: `damage_buffer` with the `damage` area in pixels (all of it when null; needs
   `wl_compositor` v4), or the older `damage` (logical units) over the whole surface. The compositor then copies and
   recomposites only that part.
5. `wl_surface.commit`, and marks the buffer busy.

`needsCommit()` says whether the window has state only `present` sends: a configure acked but not committed, or a
scale or size the compositor hasn't been told. The UI loop then presents even a frame that draws the same.

`requestFrame()` is the frame callback and a commit without a buffer: for a frame that changed nothing, it keeps an
animating app paced by the display without showing anything new.

Surface state in Wayland is double-buffered: attach, damage, scale and the frame callback are all pending until the
commit, which applies them together.

## Frame callbacks and the idle wait

`wl_surface.frame` creates a `wl_callback` that fires `done` when it is a good time to draw the next frame: around
vsync, and not while the window is hidden. `present` stores its id in `frame_callback`; `handle` resets it to 0 on
`done`. `canDraw` is true when no callback is pending. Drawing earlier would produce frames nobody sees.

`wait(timeout_ms)` calls `poll` on the socket (null means wait forever), then dispatches. It returns false on timeout.
Because the thread sleeps in `poll`, an idle app uses no CPU.

`Ui.run` ties it together:

```text
while (true) {
    move the window's events to the next frame; any event -> dirty = true;
    if (a close event came) { build one last frame (not shown) so the app sees it; return; }
    if (dirty and window.canDraw()) {
        frame -> build (f.events) -> render -> present;
        dirty = f.redraw;   // the app asks for another frame (animation)
    }
    if (no events queued) _ = try window.wait(null);   // input, resize, close, or the frame callback
}
```

## HiDPI: logical and pixel sizes

`Window.width` and `height` are logical: surface coordinates, the units the compositor uses for configure. A `Frame`
is in pixels. The scale between them is kept in `scale120`, in 120ths (120 = 1.0, 180 = 1.5), the unit
fractional-scale-v1 uses.

Two ways to learn and apply the scale:

- **Fractional** (`wp_fractional_scale_manager_v1` and `wp_viewporter` both present). `open` creates a
  `wp_fractional_scale_v1` and a `wp_viewport` for the surface. The `preferred_scale` event sets `scale120`. The
  buffer is drawn at logical × scale, and `present` calls `wp_viewport.set_destination(width, height)` with the
  logical size (when it changed), so the compositor maps the larger buffer back onto the logical area.
- **Integer fallback.** `wl_surface.preferred_buffer_scale` (a `wl_surface` event since version 6) sets `scale120`
  to 120 × the integer, but only when there is no fractional object. `present` then sends
  `wl_surface.set_buffer_scale` when the scale changed. A compositor below version 6 has neither; `open` logs (info)
  that the window draws at scale 1, and the event is ignored if it comes anyway, since `set_buffer_scale` (v3) may
  not exist to answer it.

`pixelSize` converts: `(logical × scale120 + 60) / 120`, which rounds half up, as fractional-scale-v1 asks. At 1.5,
a 64 × 32 window draws a 96 × 48 buffer. The `committed_*` fields remember what was last committed so scale requests
are sent only on change.

## Keyboard: keymaps, keys, text and repeat

When the seat has a keyboard (`capabilities` bit 2), `Window` asks for a `wl_keyboard`. Its first event is
`keymap`: an fd to the layout as XKB keymap text (the format xkbcommon writes; ~40 KB). We map it read-only and private
(compositors may hand every client the same sealed memfd), and `xkb.zig` reads what turns a key into a keysym:

- `xkb_keycodes`: key names to keycodes. A keycode is the evdev code + 8: `<AC01> = 38` is evdev 30, the key right of
  Caps Lock.
- `xkb_types`: which modifiers a kind of key looks at, and which level each combination picks. `ALPHABETIC` maps
  Shift *or* Caps Lock to level 2, so both give capitals and Shift+Caps gives small letters again. `KEYPAD` maps
  NumLock to the digits.
- `xkb_symbols`: each key's keysyms per group (layout) and level: `key <AC01> { [ a, A ], [ Cyrillic_ef,
  Cyrillic_EF ] }` is `a`/`A` in the first layout and `ф`/`Ф` in the second. `modifier_map Mod2 { <NMLK> }` says
  which real modifier a key sets.

Keysyms are X11's names for what keys produce. `keysym_table.zig`, generated from X11's `keysymdef.h` by
`tools/gen_keysyms.zig`, gives each name its value and Unicode code point.

Then come `enter`/`leave` (focus), `modifiers` (the real modifiers down, latched and locked, and the group), and
`key` (an evdev code, pressed or released). `keyboard.zig` turns a key into two events:

1. `key`: the key named by its first level (`z` is the key that types "z" in this layout, so shortcuts follow the
   layout; in a Cyrillic layout it falls back to the first group's name, so Ctrl+С is still Ctrl+C), its raw code,
   and the modifiers. A key with a digit on another level is named by that digit unless its first level is a letter
   or digit: AZERTY's digit row types `&`, `é`, `'` and digits with Shift, and is still `1`, `2`, `4`
   (`testdata/fr_azerty.xkb`).
2. `text`: what the key types at the current level, unless Ctrl or Alt is held (a shortcut) or it's a control
   character (Enter, Tab and Backspace are keys, not text).

Dead keys (`dead_keys.zig`): on German, French, Spanish or US-International layouts a key like `^` or `´` types
nothing and waits for the next key that types. A letter that takes the accent types the accented letter (`´` then
`e` is é, with Shift É); space, or the dead key again, types the accent alone; a letter that doesn't take it types
both (´q), so nothing typed is lost. Shift in between keeps the dead key waiting; a shortcut, a key that types
nothing (an arrow) or losing focus drops it. The letters are Unicode's canonical compositions of A-Z and a-z with
each dead key's combining mark. Test keymap: `testdata/us_intl.xkb`.

The Compose key (`compose.zig`): a key mapped to `Multi_key` (often Right Alt, via the `compose:ralt` option), then
keys that name a character: `o` `c` types ©, `-` `-` `-` an em dash. The sequences come from the X11 Compose file
format, as xkbcommon reads it: the first readable of `$XCOMPOSEFILE`, `$XDG_CONFIG_HOME/XCompose`, `~/.XCompose`,
else the locale's (found through `/usr/share/X11/locale/compose.dir`, the name normalized: `de_DE.utf8@euro` is
`de_DE.UTF-8`; `include "%L"` pulls it into the user's). The same sequence again replaces it; a sequence that starts
a longer one gives way, as in xkbcommon. With no sequences at all, Compose does nothing and the next key types. The app passes those
variables with `Window.setComposeEnv`; the file is read the first time Compose is pressed. A sequence types its text
once complete; one that matches nothing types nothing (logged at debug). Modifier keys keep it going, shortcuts and
keys that type nothing end it. Lines that don't parse are skipped.

Which keys repeat comes from the keymap: a key's own `repeat=`, or the xkb_compat interpretation of its keysym
(`interpret.repeat= False;` before them sets the default). Keys the keymap says nothing about repeat unless they
are modifiers (by keysym). Test keymap: `testdata/repeat.xkb`.

Wayland leaves key repeat to the client: `repeat_info` gives the rate and delay, and `wait` polls with a timeout
that ends at the next repeat, then queues it.

## Clipboard: the data device (`clipboard.zig`)

Copy and paste go through the seat's `wl_data_device` (from the `wl_data_device_manager` global). Data never passes
through the compositor: it hands one client a file descriptor (the write end of a pipe) that the other reads.

- **Copying** (`setClipboard`) makes a `wl_data_source`, offers text in three MIME types
  (`text/plain;charset=utf-8`, `UTF8_STRING`, `text/plain`) and calls `set_selection` with the serial of the latest
  key or button press: compositors refuse a selection that no input asked for. When another client pastes, the
  source gets `send(mime, fd)`; we write the text and close the fd. Another client copying sends `cancelled`.
- **Pasting** (`readClipboard`). The compositor announces each offer (`data_offer`: a new object id it picked,
  then one `offer(mime)` per type) and then which one is the selection (`selection`, 0 for none). We keep the offers
  and their best text type; pasting sends `receive(mime, fd)` with a pipe's write end, closes our copy of it, and reads
  the other end until the source closes it (at most 64 MiB, giving up after 2 s of silence).
- **Our own selection** pastes from memory: reading a pipe we would also have to write, on the same thread, would
  deadlock.

Offer ids, MIME strings and fds come from the compositor: an unknown id, a missing fd or a selection never announced is
ignored. Drag and drop offers (`enter`) are destroyed unread. In zui, `Frame.copy`/`Frame.paste` reach the window's
clipboard through `Ui.Clipboard` (a pointer and two functions: the platform seam).

## Input methods: text-input-v3 (`text_input.zig`)

Scripts like Chinese or Japanese are typed through an input method: several keys compose one or more characters,
picked from a candidate window. On Wayland the compositor relays between the app and the input method through
`zwp_text_input_v3`, one per seat.

- While our surface has text focus (`enter` to `leave`) and the app has a caret (`Frame.text_area`, sent with
  `setTextInput`), we `enable`, send the caret's rectangle in logical coordinates (`set_cursor_rectangle`: the
  candidate window opens beside it) and `commit`. No caret: `disable`, `commit`.
- The input method answers in batches ended by `done`: `preedit_string` (text being composed, with a caret) and
  `commit_string` (text to type). On `done` we queue a `preedit` event (empty when the batch has none: composition
  over), only when it changed, and then the committed text as `text` events, split at 30 bytes on UTF-8 boundaries.
- Keys the input method consumes never arrive as `wl_keyboard.key`; the others do, as before.

Preedit carets outside the text or inside a character are hidden; a commit is capped at 4 KiB. Surrounding text isn't
sent and `delete_surrounding_text` is ignored (a `ponytail:`).

## Testing without a compositor: the fake

CI has no compositor, so `Window.zig`'s tests run a scripted one. `Fake` creates a `socketpair`, gives one end
(`client`) to `Window.open`, and runs `serve` on the other end (`server`) on its own thread. Both ends are ordinary
`Connection`s, so the fake encodes events with the same `request` function the client uses for requests.

`serve` reads one request at a time and:

- records the first 64 bytes of each in `log`;
- learns the ids the client picks from the creating requests (`create_surface`, `get_xdg_surface`, `bind`, ...);
- answers like a compositor would, and only after the matching request: globals after `get_registry`, `done` after
  `sync`, `preferred_scale` after `get_fractional_scale`, and a configure pair (64 × 32, no states, serial 42) after the
  first commit; `configure` sends more, with `states` as a real array (`Connection.Array`: a string literal would
  encode as a string, NUL included);
- keeps the shm pool fd it receives so a test can `mmap` it and check the client's pixels.

Options switch behavior: `with_wm_base = false` (missing global), `error_on_registry` (sends `wl_display.error`),
`fractional_scale`, `buffer_scale`.

Tests then inject events directly with `f.server.request(...)` (ping, close, `wl_buffer.release`, `wl_callback.done`,
a new configure) and drive the client with `dispatch` or `wait`. After `w.close()` the fake's `receive` returns
`Disconnected`, the thread ends, and `join` returns. `logged` and `find` look up recorded requests by index or by
(object, opcode), so a test can assert the exact order, e.g. that `ack_configure` follows the commit, or that
`wl_surface.frame` precedes the commit it applies to.

`Connection.zig` has its own socketpair tests for encoding, `Fd` arguments and fd passing. One of them notes a Linux
detail: a read stops at the boundary of a write that carried fds, so the next message may need another `receive`.

Real compositor behavior (actual vsync, real scaling) cannot run in CI and is checked by hand.

## Deliberate limits

Each is marked in the code with a `ponytail:` comment naming the upgrade path.

| Where | Limit | Upgrade |
|---|---|---|
| `Connection.zig` `next_id` | Ids are never reused | A free list fed by `wl_display.delete_id` |
| `Connection.zig` `send` | One `sendmsg` per message | Batch into an out buffer if syscalls show in a profile |
| `Window.zig` `op` | Opcodes written by hand | Generate from the protocol XML once the list grows |
| `Window.zig` `wait` | Only the Wayland socket is polled | Add an eventfd so other threads can wake the loop |
| `xkb.zig` | No actions or `preserve[]` (shortcuts match all modifiers held, so none are consumed to preserve); several keysyms on a level keep only the first; interpretations matched by keysym, for `repeat` only; virtual modifiers resolved by keysym | Read the rest of `xkb_compat` if a layout needs it |
| `dead_keys.zig` | Dead keys accent ASCII letters only | The locale's Compose file's dead-key sequences |
| `compose.zig` | Only Multi_key sequences; includes other than `%L` skipped; the file is read on the event thread | `%H`/`%S` includes; read it off-thread |
| `Ui.zig` | Imports the Wayland `Window` directly | Becomes the platform seam when Win32 and Cocoa arrive (M6) |

Other limits that are visible in the code but not marked:

- Linux only: raw syscalls from `std.os.linux`.
- One seat, one pointer, one keyboard. No touch or tablet. Input methods only through `text-input-v3`, when the
  compositor advertises `zwp_text_input_manager_v3`.
- One window per connection.
- `memfd_create`/`ftruncate`/`mmap` failures (`sys`): ENOMEM is `error.OutOfMemory`, anything else (EMFILE, …)
  `error.SystemResources`.
