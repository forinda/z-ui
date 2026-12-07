# Handoff

Where the project stands and how to pick it up. Updated 2026-12-07, with the media stack (#369 → #373) open.

Read [AGENTS.md](../AGENTS.md) first: its layout table says what every file does and is kept current, so this file
doesn't repeat it. Then the website's [Design](https://forinda.github.io/z-ui-website/design),
[Roadmap](https://forinda.github.io/z-ui-website/design/roadmap) and
[Features](https://forinda.github.io/z-ui-website/design/features) pages. This file covers what they don't: where
work stands across the three repositories, what's open, and the things that bit us.

## Three repositories

| Repo | What | Local checkout |
|---|---|---|
| [forinda/z-ui](https://github.com/forinda/z-ui) | zui, the UI kit, alone (swala left in #322) | `~/dev/oss/z-ui` |
| [forinda/swala](https://github.com/forinda/swala) | the editor; depends on zui as a package (`build.zig.zon`), links libc for tree-sitter | `~/dev/oss/swala` |
| [forinda/z-ui-website](https://github.com/forinda/z-ui-website) | all docs (design, roadmap, features, guides, how it works, examples); Vite site | `~/dev/oss/z-ui-website` |

A zui change to behavior, a design decision or the Features page comes with a website PR on a branch of the same
name; the two PRs link each other. Editor issues go to forinda/swala. zui's `docs/` holds only this file,
`releasing.md` and a README pointing at the website.

## State

**zui.** Releases v0.1.0 and v0.2.0 are tagged (2026-12-05). The release PR #368 (`chore(release): v0.3.0`) is open
and is rewritten on every push to main; merging it tags and publishes v0.3.0 (`docs/releasing.md`). Milestones M1–M5
are history (M5 keeps #231 docking and #232 detaching panels). The plan now is **zui v1.0**: Windows (#70–#73,
#228), macOS (#75–#79, #229), screen readers (#329 D-Bus from scratch, #330 AT-SPI, #331 UI Automation, #332
NSAccessibility), several windows per app (#230), API stability (#333).

Built since M1, in short: input (pointer, XKB keyboard from scratch, IME, Compose, clipboard, drag and drop),
layout, widget ids and state, input routing and focus, a full widget set (AGENTS.md lists them), shaping (GSUB,
kerning, CFF), bidi, line breaking, wrapping, hit testing, dirty rectangles, the headless backend (the platform
seam: `Ui.run` takes `window: anytype`), the semantic tree, the debug server and `zui-mcp`, frame stats, themes,
PNG and inflate, image scaling, examples, the package consumer check and release automation.

**Open media stack (epic #241), each a story stacked on the one before, each with a website PR:**

| zui PR | Story | Branch (base) | Website PR |
|---|---|---|---|
| #369 | #237 vector paths: fills, strokes, dashes, gradients, transforms | `237-vector-paths` (main) | #53 |
| #370 | #235 JPEG: baseline, progressive, subsampling, Exif orientation | `235-jpeg` (`237-vector-paths`) | #54 |
| #371 | #236 GIF with animation; `widgets.animation` | `236-gif` (`235-jpeg`) | #55 |
| #372 | #238 SVG (static subset); draw-list groups for opacity and clip paths | `238-svg` (`236-gif`) | #56 |
| #373 | #239 PDF: pages as vector paths, and their text | `239-pdf` (`238-svg`) | #57 |

Merge in that order, each with its website PR. All pass CI. Left in the epic after them: #240 image view and PDF
view widgets. PDF limits (encryption, annotations, blend modes, soft-mask groups, tiling patterns, Type 1 programs)
are listed in #373.

**Website PRs whose zui side already landed:** #40 (zui v0.2.0 is out) and #42 (submenus, zui #357). Merge or
close them.

**swala.** Its own milestone `swala v0.1.0` has 11 open issues (e.g. #36 desktop entry and icons, #37 a message when
there's no Wayland display, #24 diff view). Release automation mirrors zui's (#30, #31: changelog, Linux binaries
for x86_64 and aarch64, `swala --version`); its release PR #35 (`v0.1.0`) and #38 (the release PR's CI waits for
approval) are open.

## How work is done

- One branch and PR per story: `<issue>-short-name`, body says `Closes #N`, conventional title with a scope. The
  title (or a change file in `.changes/`) is the changelog line, so write it for app authors; a breaking change has
  `!` and a change file (CI `changes.yml` checks).
- Tests first. A subagent reviews finished work; its fixes land as `fix(<scope>): review of #N: …` commits on the
  same branch before merge.
- "Stack" means branch the next story off the open PR's branch and set that PR as the base.
- Hostile input gets a budget, not just bounds checks: decoded-size caps, op and nesting caps, a test per bomb found.
  Decoders are mutation-tested and checked by hand against a reference tool (ffmpeg for images, poppler's
  `pdftoppm`/`pdftotext` for PDF), the comparison written in the PR.
- Platform behavior CI can't check is verified on a real desktop and said so in the PR.
- Fonts are set as an ordered fallback list (family names, paths, generics); licensed fonts (e.g. Monaco) are never
  bundled, only loaded from the user's system.

## Deliberate shortcuts

Marked `ponytail:` in the code with the limit and the upgrade path: `git grep -n "ponytail:" -- src tools`. Tracked
in epic #374, one story per layer (#375–#381, milestone zui v1.0): each is lifted or kept on purpose before 1.0.
A PR adding a shortcut adds its line to that layer's story; the media stack's (~24) join #376 once it merges.

## Zig 0.17 gotchas we hit

- `**` (array repeat) is gone: `"ab" ** 2` is a parse error.
- Locals may not shadow any file-level declaration, including functions. Pick distinct helper names.
- `std.ArrayList` has no `writer()`; use `std.Io.Writer.Allocating` (`.init(gpa)`, `&out.writer`, `written()`).
- `main` takes `std.process.Init` (`gpa`, `io`, `environ_map`, `minimal.args`); files via
  `std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(n))`.
- `&`, `^` and `|` share one precedence level, left to right: `a | b & c` is `(a | b) & c`. Parenthesize.
- Comptime table building needs `@setEvalBranchQuota`; a function building a slice with `++` at comptime is called
  with `comptime` from a test body (at container level it already is).
- A test that logs at `err` level fails the run; expected protocol errors in tests log at `warn`.
- `Dir.walk` paths use the native separator (`\` on Windows); compare basenames in tests.
- Tests run with the repo root as working directory (`setCwd` in build.zig) so goldens and testdata resolve.
- Timing in tests: use the std clock, not Linux syscalls, or the test builds only on Linux (#362's fix).

## Testing patterns

- Headless window (`src/ui/platform/headless/Window.zig`): frames into memory, injected input, a stepped clock. Widget and
  loop tests run on it on all three CI systems; Wayland's own tests (a threaded fake compositor) run on Linux only.
- Golden images: `golden.expectMatches(bitmap, "name")`; the first run writes the PNG and fails once, a mismatch
  writes `name.actual.png`.
- Fonts from `src/ui/font/test_font.zig`; Unicode tables checked against the UCD's own test files in `text/testdata/`.
- Every parser has a truncation test (every prefix) and, for decoders, byte-flip runs over real files.
- `test/consumer/check.sh` builds `examples/hello.zig` against zui fetched as a package (CI job `package`).

## Local-only material

- `.scratch/` (gitignored): `ucd/` Unicode data for the `tools/gen_*.zig` generators; research notes.
- `docs/superpowers/` (gitignored): specs and plans.

## Housekeeping

- Old merged branches pile up on GitHub; safe to delete.
- Make `test (...)`, `package` and `check` required on main in branch protection, if not already.
