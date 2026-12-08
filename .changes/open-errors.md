**`Window.openFromEnv` says why it failed**: `error.NoDisplay` (no `XDG_RUNTIME_DIR` for a relative name, or no
`WAYLAND_DISPLAY` and nothing at `wayland-0`; it was `NoRuntimeDir`), `error.ConnectionRefused` (no compositor at the
socket; it was `Disconnected`) and `error.MissingGlobal`, the global named in a `Window.Diagnostics`. `openFromEnv`
and `Window.open` take it last: write `openFromEnv(gpa, env, title, null)`, or pass `&diag` to read
`diag.missing_global`.
