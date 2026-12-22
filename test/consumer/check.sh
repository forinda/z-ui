#!/bin/sh
# SPDX-License-Identifier: MIT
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
# What hello's tests read beside it, as far as the commit has it: its
# screen file (next to the source) and its goldens and trees (from
# where the tests run).
for f in $(git -C "$root" ls-tree -r --name-only "$rev" examples | grep -E '^examples/(hello\.zon|testdata/(golden/)?hello[^/]*\.(png|txt))$'); do
    case "$f" in
    examples/hello.zon) git -C "$root" show "$rev:$f" >src/hello.zon ;;
    *) mkdir -p "$(dirname "$f")" && git -C "$root" show "$rev:$f" >"$f" ;;
    esac
done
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
# A golden screenshot test (`zui.testing.golden`): hello's window drawn
# headless, written by the first run as a reviewer would accept it, then
# matched exactly by the second.
if grep -q 'b.step("golden"' build.zig; then
    cat >golden_test.zig <<'ZIG'
const std = @import("std");
const zui = @import("zui");
const App = @import("src/main.zig").App;
test "hello's window, as reviewed" {
    const gpa = std.testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{};
    var w: zui.headless.Window = try .open(gpa, 320, 160, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &app, App.build);
    try zui.testing.golden.expectMatchesFile(w.bitmap(), "goldens/hello.png");
}
ZIG
    ZUI_UPDATE_GOLDENS=1 zig build golden --summary all
    test -s goldens/hello.png || { echo "missing: goldens/hello.png" >&2; exit 1; }
    zig build golden --summary all
    test ! -e goldens/hello.actual.png || { echo "goldens/hello.png didn't match itself" >&2; exit 1; }
fi
echo "package ok"
