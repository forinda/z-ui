---
name: story
description: Build one zui story from its issue to its commit on the batch branch - plan, tests first, implement, verify, review, docs; the batch's one PR once all its stories are in. Use when asked to build, implement or pick up a story (an issue number in forinda/z-ui).
---

# Building a zui story

One story, one commit (or a few) on the batch's branch; one pull request for the whole batch, opened once all its
stories are in. The issue's "Done when" list is the bar.

## 1. Read

- The issue and its comments: `gh api repos/forinda/z-ui/issues/<N> --jq '.title,.body'` and
  `gh api repos/forinda/z-ui/issues/<N>/comments --jq '.[].body'` (`gh issue view` fails on this repo).
- `AGENTS.md`: its rules, and the layout rows for every file the story touches. `CONTRIBUTING.md` § Code style.
  `docs/handoff.md` for Zig 0.17 gotchas.
- The pieces to build on. Widgets are plain functions; copy conventions from a recent one (`toolbar.zig`,
  `segmented.zig`, `expander.zig`): semantics nodes, focus groups, high contrast, reduced motion, goldens in light
  and dark. Reuse helpers that exist; don't duplicate them.

## 2. Branch and plan

- On the batch's branch (`batch-<name>`, made from `main` for the batch's first story) in the repo's own folder: no
  worktrees, no other clones, no branch per story.
- Medium or large story (more than one file of real logic, a new public API, anything on the bus or the
  compositor): run the `planner` agent first. Save its report to `docs/superpowers/plans/<issue>-<name>.md`
  (gitignored). Bring its "Decisions for the maintainer" to the maintainer before building on them.

## 3. Tests first

- Write each test, run it, see it fail, then write the code. Note every red result: the test and how it failed.
- A red that is only a compile error (a missing name) doesn't count: add a stub so it compiles, see it fail on
  behaviour, then implement.
- Test the edge cases reviews keep finding:
  - two events in one frame (a click and a key; two clicks on different widgets);
  - out of memory and partial failure (`std.testing.checkAllAllocationFailures`);
  - untrusted input (fonts, images, D-Bus, compositor messages, clipboard, drops): malformed, truncated, hostile;
  - a node described before a later widget changes its state; regions taking Tab while hidden; a list of results
    where one is returned;
  - a bus that never answers, or isn't there;
  - headless parity (`platform/headless/Window.zig`).
- Platform behaviour: on the fake compositor or the fake bus. What only a real desktop shows is checked by hand,
  harmlessly (no real notifications unless clearly test-labelled, no opening apps or links, no input injected into
  the desktop, kill what you start), and said so in the PR.

## 4. Design rules

- The simplest correct design. Seams only where backends differ. Additive API changes; a breaking one adds
  `.changes/<name>.md` (see `.changes/README.md`) saying what to write instead, and a `!` in the PR title.
- Never block the frame loop: async calls polled from `Ui.run`, or a short bounded `callWait` at startup only.
- No bus, portal or global degrades to null or an info log. Non-Linux targets compile out with a stand-in.
- `//!` header linking the spec in every file, `///` on public declarations, `ponytail:` on deliberate limits,
  `std.log.scoped` for logging.

## 5. Verify

Check the first two by their exit status:

```sh
zig fmt --check src tools examples test build.zig
zig build test
```

The cross-compiles build the Windows and macOS test binaries, which can't run on Linux, so the step fails whether
or not they compile: its exit status says nothing. Read its errors instead. Each command below prints nothing when
the code compiles for that target:

```sh
zig build test -Dtarget=x86_64-windows 2>&1 | grep 'error:' | grep -v 'unable to spawn\|unable to execute'
zig build test -Dtarget=aarch64-macos 2>&1 | grep 'error:' | grep -v 'unable to spawn\|unable to execute'
```

Update the `AGENTS.md` rows for what changed.

## 6. Review

Run the reviewers for the paths the story touches, in parallel. A committed story: `git diff <story's first
commit>^`. One still uncommitted (a builder's report): only the files it lists, `git diff HEAD -- <files>`, as other
builders' work may sit beside it; a shared file it lists (`AGENTS.md`, `root.zig`) is reviewed for its hunks only.

| Paths | Reviewers |
|---|---|
| `src/ui/widgets/`, `examples/` | `ui-reviewer`, `a11y-reviewer` |
| `src/ui/core/` (input, focus, semantics, theme, animate) | `a11y-reviewer` |
| `src/ui/platform/` (Wayland, D-Bus, portals), `src/ui/debug/` | `protocol-reviewer` |
| `src/ui/platform/atspi/` | `protocol-reviewer`, `a11y-reviewer` |
| `src/ui/font/`, `src/ui/text/`, `src/ui/media/`, `src/ui/time/` | `text-reviewer` |

Fix each finding with a test first, or say in the commit (and the batch PR) why it stands. Decisions they raise go to the maintainer.

## 7. Docs

Behaviour or what's built changed: a pull request in forinda/z-ui-website (read its
`src/pages/guide/writing-docs.md`): the Features row, a how-it-works or guide section, the limits. Run `pnpm test`,
`pnpm format:check`, `pnpm check` and `pnpm build`. Commit as `docs: <what> (z-ui story #N)`.

## 8. Commit; the batch's pull request

- Conventional commits with a scope (`feat(widgets):`, `fix(wayland):`…), written for app authors, naming the story
  (`(#<N>)`). No AI attribution lines (no `Co-Authored-By`, no "Generated with").
- The batch PR is squash-merged and its title is what the release reads: give it the highest kind of its stories
  (`feat` over `fix`; a `!` and a change file if any breaks apps), so the version bump is the batch's.
- No PR per story. Once every story of the batch is committed and the full run passes (`zig fmt --check`, `zig build
  test`, the cross-compiles), push the branch and open one PR batch→main: a summary per story, a `Closes #<N>` line for
  each, the docs PR named ("Docs: forinda/z-ui-website#M"), and the docs PR naming this one ("Documents
  forinda/z-ui#P"). Edit a body with `gh api -X PATCH repos/OWNER/REPO/pulls/P -F body=@file` (`gh pr edit` fails
  here). No AI attribution in PR bodies. CodeRabbit's and CI's findings are fixed on the same branch.

## 9. Report

Report: the API added; design choices and limits (their `ponytail:` notes); how each test failed first; by-hand
checks; anything breaking; the commits (and, at the batch's end, the PR URL). Not done after about 45 minutes: report where you are, what's left and
what blocks you, then carry on if asked.
