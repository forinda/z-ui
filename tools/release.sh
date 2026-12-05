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
# RELEASE_DRY_RUN=1 prints what would be pushed or published instead.
# Needs git, zig and gh (GH_TOKEN); run from anywhere in the repository.
set -eu
cd "$(git rev-parse --show-toplevel)"
branch=release/next

run() {
    if [ "${RELEASE_DRY_RUN:-}" = 1 ]; then echo "would run: $*"; else "$@"; fi
}

version_in_zon() {
    sed -n 's/^ *\.version = "\([^"]*\)",$/\1/p' build.zig.zon
}

publish() {
    version=$(version_in_zon)
    tag="v$version"
    if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
        echo "$tag is released; nothing to publish"
        return
    fi
    notes=$(mktemp)
    # A version without its changelog section fails here, before any tag.
    zig run tools/changelog.zig -- notes "$version" >"$notes"
    # The package builds for an app, as the guide says, before it ships.
    test/consumer/check.sh
    run git tag -a "$tag" -m "zui $tag"
    run git push origin "$tag"
    run gh release create "$tag" --verify-tag --title "zui $tag" --notes-file "$notes"
    rm -f "$notes"
}

propose() {
    last=$(git describe --tags --abbrev=0 --match 'v*')
    root=$(pwd)
    # The release commit is made in a worktree of its own, on top of
    # HEAD: the checkout it runs in stays as it was.
    tree=$(mktemp -d)
    git worktree add -q --detach "$tree" HEAD
    trap 'git -C "$root" worktree remove --force "$tree"' EXIT
    cd "$tree"
    version=$(git log --first-parent --format='%s%x1f%b%x1e' "$last..HEAD" |
        zig run "$root/tools/changelog.zig" -- next "$(date -u +%F)")
    open=$(gh pr list --head "$branch" --state open --json number --jq '.[0].number // empty')
    if [ -z "$version" ]; then
        echo "nothing to release since $last"
        if [ -n "$open" ]; then run gh pr close "$open" --comment "Nothing to release since $last." --delete-branch; fi
        return
    fi
    body=$(mktemp)
    {
        echo "Merging this releases **zui v$version**: the release workflow tags \`v$version\` and publishes the GitHub release with these notes."
        echo
        echo "This pull request is rewritten on every push to main, from the titles of the pull requests merged since $last. Fix a line by fixing that pull request's title, then push anything to main (or edit this branch just before merging). A breaking change needs \`!\` in its title."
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
    rm -f "$body"
}

case "${1:-}" in
publish) publish ;;
propose) propose ;;
*)
    echo "usage: tools/release.sh publish|propose" >&2
    exit 2
    ;;
esac
