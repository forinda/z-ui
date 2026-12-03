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
There is no network listener. `listen` replaces a socket left by a crash (one nobody answers on), never a file or a
live server's socket (`AddressInUse`).

## Protocol

[JSON-RPC 2.0](https://www.jsonrpc.org/specification), one message per line (newline-delimited JSON). Positions are
pixels, as the app's events have them. A request without an `id` is a notification: it runs, nothing is sent back.

A client's requests run in the order sent, so a script can write several at once: after a `screenshot` or
`wait_idle`, the lines behind it wait until it is answered. `click`, then `wait_idle`, then `tree` gives the tree after
the click.

| Method | Params | Result |
|---|---|---|
| `screenshot` | | `{"png": base64, "width", "height"}`: the next frame, drawn whole |
| `tree` | | the semantic tree: `[{role, label, value, state, bounds, parent, depth}]` from the last frame |
| `click` | `x`, `y`, `button` (`left` default) | `true`, after the pointer moved there, pressed and released |
| `type` | `text` (at most 4096 bytes) | `true`; text events, as a keyboard or input method sends |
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
   requests at once, and keeps `screenshot` and `wait_idle` for later. Input runs only while the window's event
   queue has room for it (256 events); the rest waits for the next pass, so nothing is dropped;
2. after building a frame, draws it whole into a separate bitmap for each waiting `screenshot` (PNG, base64);
3. before blocking, when nothing is dirty, answers waiting `wait_idle`s, and doesn't block while requests are held
   back (`pending`).

A hidden window (minimized, on another workspace) gets no frame callbacks, so it never draws. While a `screenshot` or
`wait_idle` waits, `run` builds the frame off screen instead; the window shows it once it can draw.

The server's epoll fd is the window's `watch_fd`: a request wakes the loop out of `wait`.

Malformed JSON, wrong params and unknown methods get JSON-RPC errors (-32700, -32602, -32601). A line over 64 KiB
closes the connection, as does sending more than 1 MiB ahead; at most 4 clients connect at once; a client that doesn't
read its replies within 2 s is dropped. A client that closes its end still gets the replies to what it sent
(`echo ... | socat` works). Linux only for now.

## For agents: MCP

`zui-mcp` (`src/ui/debug/mcp.zig`, `mcp_main.zig`) is an [MCP](https://modelcontextprotocol.io/specification) server
on stdio that exposes the methods above as tools. An agent starts it with the app's socket; each tool call becomes a
debug request of the same name, its arguments the params. Screenshots come back as image content, the rest as the
debug server's JSON in text; a debug server error, or no app listening, is a tool result with `isError`.

```sh
zig build                                   # builds zig-out/bin/zui-mcp
zig build run -Ddebug-server -- notes.txt   # logs: debug server listening on /run/user/1000/swala-12345.sock
```

Then point the agent at it. Claude Code:

```sh
claude mcp add swala -- /path/to/z-ui/zig-out/bin/zui-mcp /run/user/1000/swala-12345.sock
```

Or any client's JSON config:

```json
{ "mcpServers": { "swala": { "command": "/path/to/z-ui/zig-out/bin/zui-mcp", "args": ["/run/user/1000/swala-12345.sock"] } } }
```

`$ZUI_DEBUG_SOCKET` stands in for the argument. Each call opens its own connection, so the adapter can be started
before the app and outlives restarts (with the new socket path). A call waits at most 30 s for its reply.
