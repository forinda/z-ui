# Releasing zui

Releases are made from the commits: each pull request's title is its line in the changelog. Nobody writes
release notes by hand.

## How a release happens

1. **Merging to main.** Every pull request merged to main runs `.github/workflows/release.yml`. That runs
   `tools/release.sh propose`, which reads the titles of the pull requests merged since the last `v*` tag
   (`tools/changelog.zig next`). If any of them matter to app authors (`feat`, `fix`, `refactor`, `perf`, a `!`, or
   a title that isn't a conventional commit), it keeps one pull request open from `release/next`, titled
   `chore(release): vX.Y.Z`. That pull request:
   - sets `.version` in `build.zig.zon` to the next version (a breaking change bumps the minor version before 1.0,
     the major after; a feature the minor; anything else the patch);
   - puts that version's section in `CHANGELOG.md`, under `[Unreleased]`, with the links updated.

   It is rewritten on every push to main, so it always covers everything merged since the last release.
2. **Reading it.** Each line comes from a pull request title, so fix a wrong line by fixing that title on GitHub,
   then let the next push to main rewrite the release pull request. A note about the whole release goes under
   `## [Unreleased]` on main; it ends up at the top of the section.
3. **Merging it.** On that push, `tools/release.sh publish` sees a version in `build.zig.zon` with no tag. It checks
   the package (`test/consumer/check.sh`), tags `vX.Y.Z`, and creates the GitHub release with the version's section
   as its notes (`tools/changelog.zig notes`). It then runs `propose` again, which finds nothing new and closes
   nothing.
4. **Afterwards.** Check the install line in a fresh project (the getting started guide with `#vX.Y.Z`), update the
   website if it names the version (the guide's install line, the Features page), and close the milestone.

A tag is never moved once pushed: a fix ships as the next patch version.

## Setup and limits

- **Repository setting.** The workflow's token has to be allowed to open pull requests: Settings → Actions →
  General → "Allow GitHub Actions to create and approve pull requests".
- **No CI on the release pull request.** Pull requests opened with the workflow's token don't trigger other
  workflows, so the release pull request shows no CI checks. It only changes `CHANGELOG.md` and `build.zig.zon`,
  and `publish` runs the package check before it tags.
- **Merge commits.** The changelog reads GitHub's "Merge pull request #N" commits (their body is the title) and
  squash merges ("title (#N)"). Rebase merges would put every commit on main and list each one.

## By hand

The same steps run locally. `RELEASE_DRY_RUN=1` prints what would be pushed or published instead of doing it:

```sh
RELEASE_DRY_RUN=1 tools/release.sh propose   # the next version, its section and the PR it would open
RELEASE_DRY_RUN=1 tools/release.sh publish   # whether the zon's version would be tagged and released
git log --first-parent --format='%s%x1f%b%x1e' v0.1.0..HEAD | zig run tools/changelog.zig -- next "$(date -u +%F)"
zig run tools/changelog.zig -- notes 0.1.0   # a version's release notes
```

v0.1.0 was released by hand before this existed (#325).
