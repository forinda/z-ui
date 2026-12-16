#!/bin/sh
# SPDX-License-Identifier: MIT
#
# Releases, run by .github/workflows/release.yml on every push to main
# (docs/releasing.md says how it fits together):
#
#   tools/release.sh publish   tag and release the version in build.zig.zon,
#                              if it has no tag yet (a release PR merged)
#   tools/release.sh propose   open or update the release PR: the next
#                              version and its changelog section, from the
#                              pull requests merged since the last tag and
#                              their change files (.changes/*.md)
#   tools/release.sh check-pr  a pull request titled as a breaking change
#                              (PR_TITLE) brings a change file since
#                              BASE_SHA (.github/workflows/changes.yml)
#   tools/release.sh log       the log `propose` reads, since the last tag,
#                              made readable (a check by hand)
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
    # Never stops the cleanup: the scratch folder goes either way.
    if [ -n "$tree" ]; then git -C "$root" worktree remove --force "$tree" || true; fi
    rm -rf "$scratch"
}
trap cleanup EXIT

run() {
    if [ "${RELEASE_DRY_RUN:-}" = 1 ]; then echo "would run: $*"; else "$@"; fi
}

version_in_zon() {
    sed -n 's/^ *\.version = "\([^"]*\)",$/\1/p' build.zig.zon
}

# The version in build.zig.zon at commit $1.
version_at() {
    git show "$1:build.zig.zon" 2>/dev/null | sed -n 's/^ *\.version = "\([^"]*\)",$/\1/p'
}

# The commit on main's first-parent line where .version became $1: the
# release pull request's merge, not a commit on its branch, nor a later
# edit to another field of the zon.
version_commit() {
    git rev-list --first-parent HEAD >"$scratch/line"
    found=""
    while read -r c; do
        if [ "$(version_at "$c")" != "$1" ]; then break; fi
        found=$c
    done <"$scratch/line"
    echo "$found"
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
        commit=$(version_commit "$version")
        # The package builds for an app, as the guide says, before it
        # ships: the package at the commit the tag will point at.
        test/consumer/check.sh "$commit"
        run git tag -a "$tag" -m "zui $tag" "$commit"
        run git push origin "$tag"
    fi
    run gh release create "$tag" --verify-tag --title "zui $tag" --notes-file "$notes"
}

# The change files a commit added (.changes/*.md but the README), into
# $scratch/added.
changes_added() {
    git diff --name-only --diff-filter=A "$1" "$2" -- .changes/ >"$scratch/diff"
    grep -E '^\.changes/[^/]+\.md$' "$scratch/diff" | grep -v '^\.changes/README\.md$' >"$scratch/added" || true
}

# The log tools/changelog.zig reads: each commit on main's first-parent
# line since $last, with the change files it added; the files that are
# still there go into $scratch/files, for the release commit to remove.
# A stack of pull requests, each merged into the branch below it, reaches
# main as one merge: the pull requests merged inside it are listed too.
# A change file belongs to the first of them, oldest first, whose merge
# added it: the merges below it in the stack add it again. Oldest by
# ancestry (--topo-order), not by date: a rebased or amended merge can
# be dated before the merges it holds.
# A batch (a pull request from a `batch-*` branch, docs/releasing.md)
# holds its stories: it is listed as them, not itself, unless it brings
# a change file of its own: the pull requests merged inside it, and the
# commits on it that came through none of them (stories committed on
# the batch's branch, its review fixes), each by its subject.
# Each step writes a file first: a failing git command stops the script
# instead of reading as nothing to release.
build_log() {
    git rev-list --first-parent "$last..HEAD" >"$scratch/main"
    : >"$scratch/commits"
    : >"$scratch/batches"
    # Newest first: each merge, then the merges inside it.
    while read -r c; do
        echo "$c" >>"$scratch/commits"
        if git rev-parse -q --verify "$c^2" >/dev/null; then
            git rev-list --topo-order --merges --grep='^Merge pull request #' "$c^1..$c^2" >"$scratch/inner"
            git log -1 --format=%s "$c" >"$scratch/subject"
            if grep -Eq '^Merge pull request #[0-9]+ from [^ ]+/batch-' "$scratch/subject"; then
                echo "$c" >>"$scratch/batches"
                # Its commits that came through none of its pull requests.
                sed 's/$/^2/; s/^/^/' "$scratch/inner" >"$scratch/not"
                git rev-list --topo-order --no-merges "$c^2" "^$c^1" --stdin <"$scratch/not" >>"$scratch/inner"
            fi
            cat "$scratch/inner" >>"$scratch/commits"
        fi
    done <"$scratch/main"
    # Who brought each change file, oldest first: $scratch/own/<commit>.
    # A file a merge adds is someone else's only if a merge inside it
    # (reached through its second parent, not already on its first)
    # added it first: a file deleted and added again later is the later
    # pull request's.
    mkdir "$scratch/own"
    : >"$scratch/claims"
    sed -n '1!G;h;$p' "$scratch/commits" >"$scratch/oldest"
    while read -r c; do
        changes_added "$c^1" "$c"
        : >"$scratch/own/$c"
        while read -r f; do
            inside=""
            while read -r cf k; do
                [ "$cf" = "$f" ] || continue
                git merge-base --is-ancestor "$k" "$c" || continue
                if git rev-parse -q --verify "$c^1" >/dev/null &&
                    git merge-base --is-ancestor "$k" "$c^1"; then continue; fi
                inside=1
            done <"$scratch/claims"
            if [ -z "$inside" ]; then
                echo "$f" >>"$scratch/own/$c"
                echo "$f $c" >>"$scratch/claims"
            fi
        done <"$scratch/added"
    done <"$scratch/oldest"
    : >"$scratch/log"
    : >"$scratch/files"
    while read -r c; do
        if grep -qx "$c" "$scratch/batches" && [ ! -s "$scratch/own/$c" ]; then continue; fi
        git log -1 --format='%s%x1f%b%x1f' "$c" >>"$scratch/log"
        cp "$scratch/own/$c" "$scratch/added"
        while read -r f; do
            # The file as main has it now (fixed after its pull request), or
            # as it came if it's gone since or main's is a later one's.
            last=$(grep "^$f " "$scratch/claims" | tail -n 1 | cut -d' ' -f2)
            if [ "$last" = "$c" ] && git cat-file -e "HEAD:$f" 2>/dev/null; then
                git show "HEAD:$f" >>"$scratch/log"
                echo "$f" >>"$scratch/files"
            else
                git show "$c:$f" >>"$scratch/log"
            fi
            printf '\035' >>"$scratch/log"
        done <"$scratch/added"
        printf '\036\n' >>"$scratch/log"
    done <"$scratch/commits"
}

propose() {
    last=$(git describe --tags --abbrev=0 --match 'v*')
    build_log
    # The release commit is made in a worktree of its own, on top of
    # HEAD: the checkout it runs in stays as it was.
    git worktree add -q --detach "$scratch/tree" HEAD
    tree="$scratch/tree"
    cd "$tree"
    version=$(zig run "$root/tools/changelog.zig" -- next "$(date -u +%F)" <"$scratch/log")
    # The change files are in the changelog now.
    if [ -n "$version" ]; then
        while read -r f; do git rm -q -- "$f"; done <"$scratch/files"
    fi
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
        echo "This pull request is rewritten on every push to main, from the pull requests merged since $last: edits to this branch or this description don't last. A line is a pull request's change file (\`.changes/*.md\`; fix it by editing the file on main) or else its title as merged (renaming the pull request now changes nothing; add a note under \`## [Unreleased]\` on main instead)."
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

check_pr() {
    answer=$(zig run tools/changelog.zig -- breaking "$PR_TITLE")
    if [ "$answer" != breaking ]; then
        echo "not a breaking change: a change file is optional"
        return
    fi
    changes_added "$BASE_SHA" HEAD
    if [ -s "$scratch/added" ]; then
        echo "breaking change, with $(wc -l <"$scratch/added") change file(s)"
        return
    fi
    echo "This pull request is titled as a breaking change (a ! before the colon), so it needs a change file:" >&2
    echo "add .changes/<name>.md saying what changed and what apps write instead (.changes/README.md)." >&2
    exit 1
}

case "${1:-}" in
publish) publish ;;
propose) propose ;;
check-pr) check_pr ;;
log)
    # What `propose` would read, since the last tag (a check by hand).
    last=$(git describe --tags --abbrev=0 --match 'v*')
    build_log
    tr '\037\036\035' '|\n~' <"$scratch/log"
    ;;
*)
    echo "usage: tools/release.sh publish|propose|check-pr" >&2
    exit 2
    ;;
esac
