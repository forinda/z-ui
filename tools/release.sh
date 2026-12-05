#!/bin/sh
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
#
# Releases, run by .github/workflows/release.yml on every push to main
# (docs/releasing.md says how it fits together):
#
#   tools/release.sh publish   tag and release the version in build.zig.zon,
#                              if it has no tag yet (a release PR merged)
#   tools/release.sh propose   open or update the release PR: the next
#                              version and its changelog section, from the
#                              pull requests merged since the last tag
#
# RELEASE_DRY_RUN=1 prints what would be pushed or published instead;
# outside CI (CI=true), that's the only way it runs.
# Needs git, zig and gh (GH_TOKEN); run from anywhere in the repository.
set -eu
# It pushes tags and publishes releases: for real only in CI (GitHub
# Actions sets CI=true), anywhere else as a dry run.
if [ "${RELEASE_DRY_RUN:-}" != 1 ] && [ "${CI:-}" != true ]; then
    echo "release.sh: not in CI; run it with RELEASE_DRY_RUN=1" >&2
    exit 1
fi
cd "$(git rev-parse --show-toplevel)"
root=$(pwd)
branch=release/next
# Scratch files, and the worktree `propose` makes: gone however it exits.
scratch=$(mktemp -d)
tree=""
cleanup() {
    if [ -n "$tree" ]; then git -C "$root" worktree remove --force "$tree"; fi
    rm -rf "$scratch"
}
trap cleanup EXIT

run() {
    if [ "${RELEASE_DRY_RUN:-}" = 1 ]; then echo "would run: $*"; else "$@"; fi
}

version_in_zon() {
    sed -n 's/^ *\.version = "\([^"]*\)",$/\1/p' build.zig.zon
}

publish() {
    version=$(version_in_zon)
    tag="v$version"
    if gh release view "$tag" >/dev/null 2>&1; then
        echo "$tag is released; nothing to publish"
        return
    fi
    notes="$scratch/notes.md"
    # A version without its changelog section fails here, before any tag.
    zig run tools/changelog.zig -- notes "$version" >"$notes"
    if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
        # Tagged by a run that failed before its release: finish it.
        echo "$tag is tagged; publishing its release"
    else
        # The commit that set the version: the release PR's merge, even
        # when this run is for a later push (runs waiting are replaced).
        commit=$(git log -1 --format=%H -- build.zig.zon)
        # The package builds for an app, as the guide says, before it ships.
        test/consumer/check.sh
        run git tag -a "$tag" -m "zui $tag" "$commit"
        run git push origin "$tag"
    fi
    run gh release create "$tag" --verify-tag --title "zui $tag" --notes-file "$notes"
}

propose() {
    last=$(git describe --tags --abbrev=0 --match 'v*')
    # The log first, in a file: a failing git log stops here instead of
    # reading as nothing to release.
    git log --first-parent --format='%s%x1f%b%x1e' "$last..HEAD" >"$scratch/log"
    # The release commit is made in a worktree of its own, on top of
    # HEAD: the checkout it runs in stays as it was.
    tree="$scratch/tree"
    git worktree add -q --detach "$tree" HEAD
    cd "$tree"
    version=$(zig run "$root/tools/changelog.zig" -- next "$(date -u +%F)" <"$scratch/log")
    open=$(gh pr list --head "$branch" --state open --json number --jq '.[0].number // empty')
    if [ -z "$version" ]; then
        echo "nothing to release since $last"
        if [ -n "$open" ]; then run gh pr close "$open" --comment "Nothing to release since $last." --delete-branch; fi
        return
    fi
    body="$scratch/body.md"
    {
        echo "Merging this releases **zui v$version**: the release workflow tags \`v$version\` and publishes the GitHub release with these notes."
        echo
        echo "This pull request is rewritten on every push to main, from the titles of the pull requests merged since $last: edits to this branch or this description don't last. Fix a line by fixing that pull request's title; a note on the whole release goes under \`## [Unreleased]\` on main. A breaking change needs \`!\` in its title."
        echo
        echo "---"
        echo
        zig run "$root/tools/changelog.zig" -- notes "$version"
    } >"$body"
    git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
        commit -q -am "chore(release): v$version"
    if [ "${RELEASE_DRY_RUN:-}" = 1 ]; then git show --stat --format=%s HEAD; cat "$body"; fi
    run git push -f origin "HEAD:refs/heads/$branch"
    if [ -n "$open" ]; then
        run gh pr edit "$open" --title "chore(release): v$version" --body-file "$body"
    else
        run gh pr create --base main --head "$branch" --title "chore(release): v$version" --body-file "$body"
    fi
}

case "${1:-}" in
publish) publish ;;
propose) propose ;;
*)
    echo "usage: tools/release.sh publish|propose" >&2
    exit 2
    ;;
esac
