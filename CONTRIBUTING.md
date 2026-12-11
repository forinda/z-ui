# Contributing to z-ui

Thanks for helping. z-ui is a young project built from scratch on purpose: the point is to understand every layer,
from the Wayland socket to the font rasterizer. The most useful contributions right now are stories from the
[milestones](https://github.com/forinda/z-ui/milestones), bug reports with a small reproduction, and feedback on the
design on the website: [Design](https://forinda.github.io/z-ui-website/design). All docs live there
([Writing docs](https://forinda.github.io/z-ui-website/guide/writing-docs)).

## Before you start

- **Bugs:** open an issue with what you did, what you expected, what happened, and your OS, compositor and Zig version.
- **Features and design changes:** open an issue first. Some things are fixed on purpose (no third-party dependencies,
  no libc, everything drawn by us), and it's better to talk before you write
  code.
- **Security problems:** don't open an issue; follow [SECURITY.md](SECURITY.md).
- **Conduct:** everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md), which also says how to report a
  problem privately.

## Setup

You need [Zig 0.17](https://ziglang.org/download/). Nothing else: no system libraries, no package manager.

```sh
zig build test   # all tests
zig build hello  # run an example (hello, todo, widgets)
zig fmt src tools examples test build.zig
```

| Path | What |
|---|---|
| `src/ui/` | zui, the framework |
| `src/ui/platform/wayland/` | Wayland client from scratch: `wire.zig` (wire format), `Connection.zig` (socket, fd passing), `Window.zig` (toplevel window) |
| `src/ui/render/` | software renderer: colors and sRGB, pixel buffer and blending, coverage rasterizer, draw list, PNG and golden-image tests |
| `src/ui/font/` | font engine: OpenType parsing, glyph rasterizing and cache, system font discovery, bundled fonts |
| `src/ui/text/` | UTF-8, grapheme clusters (UAX #29), measuring and drawing text |
| `src/ui/core/` | frame loop: per-frame arena, draw list, render, present |
| `tools/` | generators for Unicode tables |
| `examples/` | small apps on zui, built and tested with everything else |
| `docs/` | `README.md`: points to the website (https://forinda.github.io/z-ui-website/), where design, roadmap, features and the how-it-works notes live |

[AGENTS.md](AGENTS.md) has the full layout and the rules the code follows. They apply to people as much as to AI tools.

### Testing on Windows

Without Windows, `zig build test -Dtarget=x86_64-windows` compiles the tests for it (errors other than "unable to
spawn" are real), and CI's `windows-latest` job runs them on every pull request.

With a Windows VM you can reach over SSH, run them there yourself. A [dockur/windows](https://github.com/dockur/windows)
container works well on Linux: real Windows under KVM, its SSH on `localhost:2222`. Once, in the VM:

- Install Zig 0.17 and Git.
- Put your public key in `C:\ProgramData\ssh\administrators_authorized_keys` (only Administrators and SYSTEM may
  access it, or Windows' OpenSSH ignores it).
- Make PowerShell the SSH shell (Windows' OpenSSH starts `cmd.exe` by default), in an administrator PowerShell:
  `New-ItemProperty -Path HKLM:\SOFTWARE\OpenSSH -Name DefaultShell -Value C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -PropertyType String -Force`

Windows has no rsync, so push your branch and have the VM fetch it, from your fork or from `forinda/z-ui`:

```sh
ssh -p 2222 dev@localhost 'if (!(Test-Path C:\src\z-ui)) { git clone -q https://github.com/forinda/z-ui.git C:\src\z-ui }; cd C:\src\z-ui; git fetch -q https://github.com/<you>/z-ui.git <branch>; git checkout -q -B <branch> FETCH_HEAD; git clean -fdq; zig build test; "rc=$LASTEXITCODE"'
```

`git clean` removes files a failed run left (a golden image written by its first run), so each run tests the commit
fetched, as CI's fresh clone does; ignored caches stay. `rc=0` and nothing else is a pass. Pass the command to `ssh`
as one string, not through a shell variable holding `ssh ...` (zsh doesn't split it).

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
   **Its title is its line in the changelog** (`tools/changelog.zig` reads it when the next release is made). Write
   it as a conventional commit, for app authors: `feat(widgets): multi-line text area with undo`, not
   `feat: text_area.zig`. `feat` lands under Added, `fix` under Fixed, `refactor` and `perf` under Changed; `docs`,
   `test`, `build`, `ci`, `chore` and `style` are left out. When a line isn't enough, add a change file,
   `.changes/<name>.md`, whose text replaces the title's ([.changes/README.md](.changes/README.md)). A change that
   breaks apps gets a `!` (`refactor(api)!: zui.text holds all of text`) **and** a change file saying what to write
   instead; CI checks.

## Code style

`zig fmt` decides layout; everything below is what it can't check. The codebase is also meant for learning, so write
for a reader who knows Zig but not this layer.

**Files.** In this order:

1. The license header (see [License](#license)).
2. A `//!` header: what the file does, the idea behind it in a few sentences, and a link to the spec it follows
   (Wayland protocol, OpenType table, Unicode annex, RFC).
3. Imports, then for a struct file `const Name = @This();` and its fields.
4. Public API, then private helpers.
5. `const testing = std.testing;`, test helpers, and the tests.

A file that *is* a type is named after it (`Window.zig`, `Font.zig`); a file of functions and small types is lower
case (`wire.zig`, `discovery.zig`). Test-only helpers live in their own file (`font/test_font.zig`) or at the bottom of
the file that uses them, never in public API.

**Names.** Zig's conventions: `TitleCase` types, `camelCase` functions, `snake_case` fields, variables and constants.
Spell words out; the few short names used everywhere are `gpa` (the general allocator), `io`, `px` (pixels), `cp`
(a code point). Locals may not shadow a file-level declaration, functions included, so pick distinct helper names.

**Doc comments.** Every `pub` declaration gets a `///` comment that says what it is or does, plus what the caller
needs and can't see from the signature:

- units: pixels or font units, logical or physical pixels, bytes or code points;
- ownership: "Borrows `data`", "Caller owns the returned slice", "Caller frees with `deinit`";
- when it fails or returns null.

Comments inside functions explain *why*; the code says *what*. Wrap comments at about 76 columns.

**Errors and untrusted input.** Use explicit error sets. Font files, opened files, clipboard data and compositor
messages are untrusted: check every length and offset, return an error (or a safe default like glyph 0) for anything
malformed, never read out of bounds or panic. A parser gets a test that feeds it every truncated prefix of a valid
input. `.?` and `unreachable` only where an earlier check makes them impossible; say which check in a comment if it
isn't on the line above.

**Memory.** Pass allocators in (`gpa` for long-lived data, the frame arena for per-frame data); no global allocators or
mutable globals. Types that own memory have `deinit`.

**Shortcuts.** A deliberate limit gets a `ponytail:` comment naming the limit and the way to lift it:

```zig
// ponytail: walks the list per code point; cache (cp → face) per run if
// long fallback lists show in profiles.
```

**Tests.** Test names are sentences about behavior (`"a flipped byte anywhere is caught"`), not function names. Prefer
real data built in the test (a font assembled in memory, an 8×8 bitmap drawn as text rows) over mocks. Tests that need
an OS feature are gated in `src/ui/root.zig`; everything else runs on Linux, Windows and macOS in CI.

## Pull request checklist

- [ ] Tests added or updated, and `zig build test` passes
- [ ] `zig fmt --check src tools examples test build.zig` is clean
- [ ] Public declarations have `///` doc comments; new files have a `//!` header and the license header
- [ ] Docs updated on the website if behavior or a design decision changed: linked z-ui-website PR
- [ ] The title reads as a changelog line; `!` and a change file in `.changes/` if it breaks apps

## License

By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE).
New source files start with:

```zig
// SPDX-License-Identifier: MIT
```
