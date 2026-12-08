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
# Each as far as the commit has it: an older one is checked as it was.
for f in unicode.txt x11-keysyms.txt lucide.txt Inter-OFL.txt JetBrainsMono-OFL.txt; do
    git -C "$root" ls-tree -r --name-only "$rev" licenses src/ui/font/bundled | grep -q "/$f\$" || continue
    test -s "zig-out/share/licenses/hello/$f" || { echo "missing: share/licenses/hello/$f" >&2; exit 1; }
done
zig build test --summary all
# The app's own icons (build.zig's `iconSet`), from a folder of SVGs;
# a commit from before them has no `icons` step.
if ! grep -q 'b.step("icons"' build.zig; then
    echo "package ok"
    exit 0
fi
mkdir icons
echo '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path d="M12 2l3 7h7l-6 4 2 8-6-5-6 5 2-8-6-4h7z" fill="none" stroke="currentColor"/></svg>' >icons/star.svg
cat >icons_test.zig <<'ZIG'
const std = @import("std");
const zui = @import("zui");
test "the app's own icon and a bundled one" {
    const star: zui.Icon = @import("icons").star;
    try std.testing.expectEqual(24, star.width);
    try std.testing.expectEqual(1, star.shapes.len);
    try std.testing.expect(zui.icons.lucide.house.shapes.len > 0);
}
ZIG
zig build icons --summary all
echo "package ok"
