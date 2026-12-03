# Contributing to z-ui

Thanks for helping. z-ui is a young project built from scratch on purpose: the point is to understand every layer,
from the Wayland socket to the font rasterizer. The most useful contributions right now are stories from the
[milestones](https://github.com/forinda/z-ui/milestones), bug reports with a small reproduction, and feedback on the
design in [docs/design.md](docs/design.md).

## Before you start

- **Bugs:** open an issue with what you did, what you expected, what happened, and your OS, compositor and Zig version.
- **Features and design changes:** open an issue first. Some things are fixed on purpose (no third-party dependencies
  except tree-sitter, zui never imports editor code, everything drawn by us), and it's better to talk before you write
  code.
- **Security problems:** don't open an issue; follow [SECURITY.md](SECURITY.md).
- **Conduct:** everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md), which also says how to report a
  problem privately.

## Setup

You need [Zig 0.17](https://ziglang.org/download/). Nothing else: no system libraries, no package manager.

```sh
zig build test   # all tests
zig build run    # run swala, the editor
zig fmt src tools build.zig
```

| Path | What |
|---|---|
| `src/ui/` | zui, the framework. Never imports `src/editor/` |
| `src/ui/platform/wayland/` | Wayland client from scratch: `wire.zig` (wire format), `Connection.zig` (socket, fd passing), `Window.zig` (toplevel window) |
| `src/ui/render/` | software renderer: colors and sRGB, pixel buffer and blending, coverage rasterizer, draw list, PNG and golden-image tests |
| `src/ui/font/` | font engine: OpenType parsing, glyph rasterizing and cache, system font discovery, bundled fonts |
| `src/ui/text/` | UTF-8, grapheme clusters (UAX #29), measuring and drawing text |
| `src/ui/core/` | frame loop: per-frame arena, draw list, render, present |
| `tools/` | generators for Unicode tables |
| `src/editor/` | swala, the editor built on zui; moves to its own repo once ready |
| `docs/` | `design.md` (decisions, why, background and references), `roadmap.md` (epics and milestones), `how-it-works/` (one note per layer) |

[AGENTS.md](AGENTS.md) has the full layout and the rules the code follows. They apply to people as much as to AI tools.

## Making a change

1. Pick a **story** issue (a sub-issue of an **epic**, assigned to a **milestone**) and comment that you're taking it.
2. Branch from `main`: `<issue-number>-short-name`, e.g. `8-wayland-window`.
3. **Write the test first.** Add a failing test that shows the bug or the new behavior, watch it fail, then make it
   pass. Bug fixes always start with a test that reproduces the bug. Tests live next to the code (`test "..." {}`).
   Rendering tests can compare against a golden image with `golden.expectMatches(bitmap, "name")`: the first run
   writes `src/ui/render/testdata/golden/name.png` and fails so you look at it before committing; a mismatch writes
   `name.actual.png` beside it. To accept a changed rendering, delete the golden and rerun.
4. Run `zig fmt` and `zig build test`. Both must be clean. Platform code you can't unit test (a window opening, a key
   press) gets checked by hand on a real system: say which in the PR.
5. Commit with [Conventional Commits](https://www.conventionalcommits.org) and a scope: `feat(wayland):`,
   `fix(font):`, `docs:`, `test:`, `build:`, `chore:`.
6. Open a pull request that says `Closes #<issue>`, what changed, why, and how you tested it. One story per PR.

## Pull request checklist

- [ ] Tests added or updated, and `zig build test` passes
- [ ] `zig fmt --check src tools build.zig` is clean
- [ ] Public declarations have `///` doc comments; new files have a `//!` header and the MPL header
- [ ] Docs updated if a design decision changed (`docs/design.md`, README)

## License

By contributing, you agree that your contributions are licensed under the [Mozilla Public License 2.0](LICENSE).
New source files start with:

```zig
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
```
