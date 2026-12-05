#!/bin/sh
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
#
# Builds a fresh app against zui as a package, the way the getting
# started guide says: `zig init`, `zig fetch --save` (here of the
# committed tree, `git archive` of HEAD, so `.paths` in build.zig.zon
# applies), the guide's build.zig, examples/hello.zig as src/main.zig.
# Then `zig build` and `zig build test`. Committed work only: it checks
# the commit given (`check.sh <commit>`, default HEAD), everything taken
# from that commit, so it can check what a tag will point at.
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [ -n "$(git -C "$root" status --porcelain)" ]; then
    echo "note: uncommitted changes aren't checked" >&2
fi
rev=$(git -C "$root" rev-parse --verify "${1:-HEAD}^{commit}")
echo "checking $(git -C "$root" rev-parse --short "$rev")"
git -C "$root" archive --format=tar.gz -o "$work/z-ui.tar.gz" "$rev"
mkdir "$work/hello"
cd "$work/hello"
zig init --minimal
zig fetch --save=z_ui "$work/z-ui.tar.gz"
git -C "$root" show "$rev:test/consumer/build.zig" >build.zig
mkdir -p src
git -C "$root" show "$rev:examples/hello.zig" >src/main.zig
zig build
# zui's notices (the named path "licenses"), installed as the guide says.
for f in unicode.txt x11-keysyms.txt Inter-OFL.txt JetBrainsMono-OFL.txt; do
    test -s "zig-out/share/licenses/hello/$f" || { echo "missing: share/licenses/hello/$f" >&2; exit 1; }
done
zig build test --summary all
echo "package ok"
