# Releasing zui

Releases are made from what was merged: each pull request is a line in the changelog, its change file's text
(`.changes/<name>.md`, see `.changes/README.md`) or else its title. Nobody edits `CHANGELOG.md` or writes release
notes by hand.

## How a release happens

1. **Merging to main.** Every push to main (a merged pull request, mostly) runs `.github/workflows/release.yml`. That runs
   `tools/release.sh propose`, which reads the pull requests merged since the last `v*` tag: their titles and the
   change files each added (`tools/changelog.zig next`). If any of them matter to app authors (`feat`, `fix`,
   `refactor`, `perf`, a `!`, a title that isn't a conventional commit, or a change file), it keeps one pull request
   open from `release/next`, titled `chore(release): vX.Y.Z`. That pull request:
   - sets `.version` in `build.zig.zon` to the next version (a breaking change bumps the minor version before 1.0,
     the major after; a feature the minor; anything else the patch);
   - puts that version's section in `CHANGELOG.md`, under `[Unreleased]`, with the links updated;
   - deletes the change files it used.

   It is rewritten (force-pushed) on every push to main, so it always covers everything merged since the last
   release, and edits to its branch or description don't last.
2. **Reading it.** Each line comes from a change file or a pull request title. A title is read from its merge commit,
   so it has to be right **before** the pull request merges (the Changes check runs again on every title edit);
   renaming a merged pull request on GitHub changes nothing here. A wrong line from a change file is fixed by editing
   that file on main; a wrong title line, by a note under `[Unreleased]` on main. The next push to main rewrites the
   release pull request. A note about the whole release goes under
   `## [Unreleased]` on main; it ends up at the top of the section. Titles go in as plain text: an `@name` mentions
   nobody, and links and HTML are escaped.
3. **Merging it.** On that push, `tools/release.sh publish` sees a version in `build.zig.zon` with no release. It
   checks the package (`test/consumer/check.sh`), tags `vX.Y.Z` on the commit that set the version (the release
   pull request's merge, even if the run is for a later push), and creates the GitHub release with the version's
   section as its notes (`tools/changelog.zig notes`). Then `propose` runs and finds nothing new yet.

   If `publish` fails (a version with no changelog section, a package that doesn't build), the job fails and
   `propose` doesn't run. Fix the cause and re-run the workflow. A tag pushed by a run that failed before its release
   is picked up: the release is created for it.
4. **Afterwards.** Check the install line in a fresh project (the getting started guide with `#vX.Y.Z`), update the
   website if it names the version (the guide's install line, the Features page), and close the milestone.

A tag is never moved once pushed: a fix ships as the next patch version.

## Change files

A pull request titled as a breaking change (`!` before the colon) must add a change file saying what apps write
instead: `.github/workflows/changes.yml` runs `tools/release.sh check-pr` on every pull request, and again when its
title is edited. For anything else a change file is optional, for when the title isn't enough. The title still decides
the section and the version bump; the file only gives the text.

## Setup and limits

- **Repository setting.** The workflow's token has to be allowed to open pull requests: Settings → Actions →
  General → "Allow GitHub Actions to create and approve pull requests".
- **CI on the release pull request waits for approval.** Its workflows (CI, Changes, API reference) start, but
  GitHub holds them as "action required" because the workflow's bot opened it: the pull request shows as unstable
  until someone presses "Approve and run workflows" on it. Merging without them is fine, since it only changes
  `CHANGELOG.md` and `build.zig.zon` and `publish` runs the package check before it tags. If main ever requires
  status checks to merge, approve the runs first.
- **Merge commits.** The changelog reads GitHub's "Merge pull request #N" commits (their body is the title) and
  squash merges ("title (#N)"). Rebase merges would put every commit on main and list each one. A stack of pull
  requests, each merged into the branch below it, reaches main as one merge; every pull request merged inside it with
  a "Merge pull request #N" merge commit gets its own line too, with the change files it brought. One squash-merged
  into another branch gets no line of its own: its change files go to the pull request that took it to main. A
  batch (a pull request from a `batch-*` branch holding a release's stories) gets no line of its own unless it brings
  a change file: it is listed as its stories, the pull requests merged inside it and the commits on its branch that
  came through none of them (its review fixes), each by its subject. `RELEASE_DRY_RUN=1 tools/release.sh log` prints
  what the next release would read.

## By hand

Outside CI, `tools/release.sh` runs only as a dry run (`RELEASE_DRY_RUN=1`): it prints what it would push or
publish. `propose` works in a temporary worktree, so the checkout isn't touched:

```sh
RELEASE_DRY_RUN=1 tools/release.sh propose   # the next version, its section and the PR it would open
RELEASE_DRY_RUN=1 tools/release.sh publish   # whether the zon's version would be tagged and released
zig run tools/changelog.zig -- notes 0.1.0   # a version's release notes
```

`tools/changelog.zig next` itself rewrites `CHANGELOG.md` and `build.zig.zon` in the current directory; use the
dry run above to see its output instead.

v0.1.0 was released by hand before this existed (#325).
