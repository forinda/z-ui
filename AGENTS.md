# AGENTS.md

Guidance for AI agents (and humans) working in this repo.

## What this is

z-ui is a desktop UI framework (zui) written in Zig from the ground up, plus swala, the code editor that drives it.
Everything talks directly to the OS: the Wayland wire protocol over a Unix socket (no libwayland), Win32, Cocoa via
the Objective-C runtime. Pixels come from our own software renderer; text from our own font engine.
Design: [docs/design.md](docs/design.md). Plan: [docs/roadmap.md](docs/roadmap.md) and the GitHub milestones.
Status: pre-alpha, nothing stable.

## Commands

Zig 0.17 only. No other tools or system libraries.

```sh
zig build test                 # all tests (zui + swala)
zig build run                  # run swala
zig fmt src tools build.zig    # format; CI checks with --check
```

Run `zig fmt --check src tools build.zig` and `zig build test` before calling work done.

## Layout

| Path | What |
|---|---|
| `build.zig` | module `zui` (`src/ui/root.zig`, exported to package consumers) and executable `swala` (`src/editor/main.zig`) |
| `src/ui/root.zig` | zui's public surface; its `test {}` block pulls in every file's tests |
| `src/ui/platform/wayland/wire.zig` | wire format: `Writer` (encode), `Reader` (decode), `Header`, `Fixed` |
| `src/ui/platform/wayland/Connection.zig` | socket path, connect, `request` (tuple args), `send` with fds, `receive`, `nextMessage`, `takeFd`, object ids |
| `src/ui/platform/wayland/Window.zig` | registry + globals, `wl_surface` with `xdg_toplevel` role, configure/ack, ping/pong, close; `frame`/`present` via a double-buffered `wl_shm` memfd pool (ARGB8888), frame callbacks + `wait` (poll), HiDPI (fractional scale + viewport, integer fallback; `width`/`height` logical, `Frame` in pixels); tests use a threaded fake compositor |
| `src/ui/render/color.zig` | `Color` (straight sRGB `u8`, `hex`/`hexa`), sRGB ⇄ linear tables (`decode`, `encode`) |
| `src/ui/render/Bitmap.zig` | CPU pixel buffer (premultiplied ARGB8888, same layout as `Window.Frame`): `clear`, `blend` (source-over in linear light) |
| `src/editor/` | swala; leaves for its own repo once ready |
| `docs/` | `design.md`, `roadmap.md` (committed); `docs/superpowers/` holds local specs and plans (gitignored, never commit) |
| `.scratch/` | local research and throwaway experiments (gitignored, never commit). Research is refined into `docs/` |

Planned layers (see design.md): platform → software renderer + draw list → font engine → text layout → UI core →
widgets. Each lives under `src/ui/<layer>/`.

## Rules

- **From scratch.** No third-party dependencies. The only planned exception is tree-sitter (swala, later). Linking
  OS-provided interfaces (syscalls, Win32, Cocoa) is fine; C libraries that do the work for us (libwayland, xkbcommon,
  FreeType, HarfBuzz, SDL) are not. Adding any dependency is a deliberate change discussed in an issue first.
- **zui never imports swala.** Nothing under `src/ui/` imports `src/editor/`. swala moves to its own repo and depends
  on zui as a package.
- **Seams only where backends differ.** Interfaces exist only for the platform backend and the renderer backend.
  Everything else is concrete types and plain functions. A widget is a function.
- **Draw list is the boundary.** Widgets and layout produce a flat draw list; renderers consume it. Nothing above the
  renderer touches pixels or GPU APIs.
- **Untrusted input is parsed defensively.** Font files, files opened in swala, clipboard and drag-and-drop data, and
  compositor messages are bounds-checked: malformed input returns an error, never reads out of bounds or panics.
- **Editor foundations for AI and collaboration** (design.md): buffer edits are operations with an author and replica
  id, positions are anchors, every action is a named command, the editor core runs headless.
- **Tests first.** Write the failing test, watch it fail, then implement. Bug fixes start with a reproducing test.
  Platform behavior that can't run in CI is verified by hand on a real system and said so in the PR.
- **Explain as you go.** This codebase is also for learning: every file starts with a `//!` header saying what it does
  and linking the spec it follows (Wayland protocol, OpenType, Unicode annexes). Public declarations get `///` docs.
- **Keep it small.** Deliberate shortcuts get a `ponytail:` comment naming the limit and the upgrade path.
- **Code style:** file layout, naming, doc comments, errors and tests follow
  [CONTRIBUTING.md § Code style](CONTRIBUTING.md#code-style).

## Work tracking

Epics (label `epic`) hold stories (label `story`) as sub-issues; every story belongs to one milestone (M1 Show a
file → M6 Cross-platform). One branch and one PR per story: `<issue>-short-name`, PR body says `Closes #<issue>`.

## Commits and PRs

Conventional commits with a scope (`feat(wayland):`, `fix(font):`, `docs:`, `test:`…). AI attribution lines
(`Co-Authored-By`, "Generated with") are fine.
