# Debug server

A running app can be driven from outside: a test, a script, or an agent asks for a screenshot or the semantic tree,
and clicks, types and scrolls. The code is `src/ui/debug/Server.zig`; its tests (`server_test.zig`) run it over a
real socket with the headless window.

## Turning it on

It is never on by default. swala starts it when built with `zig build -Ddebug-server`, and logs where it listens:

```
info: debug server listening on /run/user/1000/swala-12345.sock
```

Another app sets it up itself: `var server = try zui.DebugServer.listen(gpa, path); ui.debug = &server;`.

The socket lives in `XDG_RUNTIME_DIR` (the user's own directory) and is made mode 0600: only the user can connect.
There is no network listener.

## Protocol

[JSON-RPC 2.0](https://www.jsonrpc.org/specification), one message per line (newline-delimited JSON). Positions are
pixels, as the app's events have them.

| Method | Params | Result |
|---|---|---|
| `screenshot` | | `{"png": base64, "width", "height"}`: the next frame, drawn whole |
| `tree` | | the semantic tree: `[{role, label, value, state, bounds, parent, depth}]` from the last frame |
| `click` | `x`, `y`, `button` (`left` default) | `true`, after the pointer moved there, pressed and released |
| `type` | `text` | `true`; text events, as a keyboard or input method sends |
| `key` | `key` (`zui.Key` name: `enter`, `a`, `page_down`), `mods` (`["ctrl", "shift", "alt", "super"]`) | `true`; a press and a release, no text |
| `scroll` | `x`, `y`, `dx`, `dy` | `true`; the pointer moves there, then scrolls by (dx, dy) pixels |
| `wait_idle` | | `true`, once the app has handled everything and has no frame left to draw |

Try it with a socket tool:

```sh
echo '{"jsonrpc":"2.0","id":1,"method":"tree"}' | socat - UNIX-CONNECT:$XDG_RUNTIME_DIR/swala-12345.sock
```

## How it fits the frame loop

Requests are input like any other ("input as data", design.md): `click` puts pointer events in the window's event
queue, and the app can't tell them from a real mouse. `Ui.run`:

1. at the top of each pass, `poll`s the server: accepts connections, reads complete lines, answers `tree` and input
   requests at once, and keeps `screenshot` and `wait_idle` for later;
2. after building a frame, draws it whole into a separate bitmap for each waiting `screenshot` (PNG, base64);
3. before blocking, when nothing is dirty, answers waiting `wait_idle`s.

The server's epoll fd is the window's `watch_fd`: a request wakes the loop out of `wait`.

Malformed JSON, wrong params and unknown methods get JSON-RPC errors (-32700, -32602, -32601). A line over 64 KiB
closes the connection; at most 4 clients connect at once; a client that doesn't read its replies within 2 s is
dropped. Linux only for now.
