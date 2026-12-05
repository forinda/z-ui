#!/bin/sh
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
#
# Builds a fresh app against zui as a package, the way the getting
# started guide says: `zig init`, `zig fetch --save` (here of the
# committed tree, `git archive` of HEAD, so `.paths` in build.zig.zon
# applies), the guide's build.zig, examples/hello.zig as src/main.zig.
# Then `zig build` and `zig build test`. Committed work only: run it
# after committing what it should check.
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [ -n "$(git -C "$root" status --porcelain)" ]; then
    echo "note: uncommitted changes aren't checked" >&2
fi
echo "checking $(git -C "$root" rev-parse --short HEAD)"
git -C "$root" archive --format=tar.gz -o "$work/z-ui.tar.gz" HEAD
mkdir "$work/hello"
cd "$work/hello"
zig init --minimal
zig fetch --save=z_ui "$work/z-ui.tar.gz"
cp "$root/test/consumer/build.zig" build.zig
mkdir -p src
cp "$root/examples/hello.zig" src/main.zig
zig build
zig build test --summary all
echo "package ok"
