#!/bin/sh
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
#
# Builds a fresh app against zui as a package, the way the getting
# started guide says: `zig init`, `zig fetch --save` (here of the
# committed tree, `git archive` of HEAD, so `.paths` in build.zig.zon
# applies), the guide's build.zig, examples/hello.zig as src/main.zig.
# Then `zig build` and `zig build test`. Run from the repository root.
set -eu
root=$(pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git archive --format=tar.gz -o "$work/z-ui.tar.gz" HEAD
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
