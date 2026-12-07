**`Window.openFromEnv` says why it failed**: `error.NoDisplay` (no `WAYLAND_DISPLAY`, or no `XDG_RUNTIME_DIR` for a
relative one; it was `NoRuntimeDir`, and an unset `WAYLAND_DISPLAY` no longer means `wayland-0`),
`error.ConnectionRefused` (no compositor at the socket; it was `Disconnected`) and `error.MissingGlobal`, the global
named in a `Window.Diagnostics`. `openFromEnv` and `Window.open` take it last: write
`openFromEnv(gpa, env, title, null)`, or pass `&diag` to read `diag.missing_global`.
