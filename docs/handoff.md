# Handoff

Where the project stands and how to pick it up. Updated 2026-12-07, after the media stack merged and the audit that planned v0.4.0 and v1.0.

Read [AGENTS.md](../AGENTS.md) first: its layout table says what every file does and is kept current, so this file
doesn't repeat it. Then the website's [Design](https://zui.forinda.org/design),
[Roadmap](https://zui.forinda.org/design/roadmap) and
[Features](https://zui.forinda.org/design/features) pages. This file covers what they don't: where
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
and is rewritten on every push to main; merging it tags and publishes v0.3.0 (`docs/releasing.md`). Milestones M1–M6
and zui v0.2.0 are closed. The plan, from an audit of the code against other toolkits (2026-12-07):

- **zui v0.4.0, complete on Linux** (heavy on purpose): the D-Bus client (#329) and what it carries: AT-SPI screen
  readers (#330) and desktop portals (E23 #383: settings, file chooser, notifications, single instance, tray); the
  app framework (E24 #391: several windows #230, native popups, actions, timers and fds in the loop); scripts beyond
  Latin, colour emoji, bold and italic (E25 #400, part); motion (E26 #410); styles and icons (E27 #415, icons as
  generated Zig from Lucide and any Iconify set, #418); widgets II (E28 #420); clipboard formats and dragging out
  (E30 #435); layout II (E32 #443); editing building blocks (E34 #452); renderer speed and zui's own benchmarks
  (#461–#464); a fuller semantic tree (#465, #466). Start with #329: E23 and #330 wait on it.
- **zui v1.0, stable and on three systems**: Windows (E8: #70–#73, #228, #467), macOS (E9: #75–#79, #229, #468), UI
  Automation and NSAccessibility (#331, #332), packaging (E14: #469–#471), every shortcut decided (E22), Indic
  shaping, COLRv1 and variable fonts (#404, #406, #407), API stability (#333).
- **Later** (label `later`, no milestone): docking (E29 #433, with #231, #232), languages and locales (E31 #439),
  media II (E33 #447), touch and pen (E35 #458), GPU and WebAssembly spikes (#472, #473), #240 image and PDF viewers,
  #382 images through any transform. X11 is epic #750 (zui v0.13.0): #789 the connection and a window drawn, then input (#790), the window frame and HiDPI (#791), selections (#792), popups (#793), input methods (#794), TCP displays (#928), several windows (#929).

Built since M1, in short: input (pointer, XKB keyboard from scratch, IME, Compose, clipboard, drag and drop),
layout, widget ids and state, input routing and focus, a full widget set (AGENTS.md lists them), shaping (GSUB,
kerning, CFF), bidi, line breaking, wrapping, hit testing, dirty rectangles, the headless backend (the platform
seam: `Ui.run` takes `window: anytype`), the semantic tree, the debug server and `zui-mcp`, frame stats, themes,
PNG, JPEG, GIF, SVG and PDF (epic #241), inflate, vector paths, image scaling, examples, the package consumer check and release automation.

**Website PR whose zui side already landed:** #40 (zui v0.2.0 is out). Merge or close it.

**swala.** Its own milestone `swala v0.1.0` has 11 open issues (e.g. #36 desktop entry and icons, #37 a message when
there's no Wayland display, #24 diff view). Release automation mirrors zui's (#30, #31: changelog, Linux binaries
for x86_64 and aarch64, `swala --version`); its release PR #35 (`v0.1.0`) and #38 (the release PR's CI waits for
approval) are open.

## How work is done

- Stories in batches: one branch `batch-<name>` from main, a commit (or a few) per story, conventional with a scope,
  naming the story; one PR batch→main once all are in and the full run passes, a `Closes #N` line each. The PR's
  title (or a change file in `.changes/`) is the changelog line, so write it for app authors, its kind the highest of
  its stories' (`feat` over `fix`); a breaking change has `!` and a change file (CI `changes.yml` checks).
- Tests first. Reviewers check finished work; their fixes land as `fix(<scope>): review of #N: …` commits on the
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
A PR adding a shortcut adds its line to that layer's story; the media stack's are in #376.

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
