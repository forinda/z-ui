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
for f in unicode.txt x11-keysyms.txt aom.txt lucide.txt Inter-OFL.txt JetBrainsMono-OFL.txt; do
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
# The app's own pictures (build.zig's `assetSet`), from a folder of media
# files; a commit from before them has no `assets` step.
if grep -q 'b.step("assets"' build.zig; then
    mkdir assets
    git -C "$root" show "$rev:src/ui/media/testdata/ico/bmp16.png" >assets/logo.png
    cat >assets_test.zig <<'ZIG'
const std = @import("std");
const zui = @import("zui");
const App = struct {
    fn build(_: *App, f: *zui.Ui.Frame) !void {
        switch (f.asset("logo")) {
            .ready => |m| {
                const img = m.value.image;
                try zui.widgets.image(f, .{ .x = 0, .y = 0, .w = 16, .h = 16 }, .{ .pixels = img.pixels, .width = img.width, .height = img.height }, .{});
            },
            .loading => {},
            .failed => |fl| return if (@typeInfo(@TypeOf(fl)) == .error_set) fl else fl.err, // before #883 an error
        }
    }
};
test "the app's own picture, built in and shown" {
    try std.testing.expectEqual(zui.media.Kind.png, @import("assets").logo.kind);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    try ui.assets.addEmbedded(@import("assets"));
    var w: zui.headless.Window = try .open(std.testing.allocator, 32, 16, 1);
    defer w.close();
    var app: App = .{};
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    const bg = w.bitmap().get(31, 8);
    var drawn: usize = 0;
    for (0..16) |y| for (0..16) |x| {
        if (w.bitmap().get(@intCast(x), @intCast(y)) != bg) drawn += 1;
    };
    try std.testing.expect(drawn > 0);
}
ZIG
    zig build assets --summary all
    # A file the loader refuses fails the build, naming it.
    printf 'not a picture' >assets/notes.png
    if zig build assets >assets.log 2>&1; then echo "a bad asset built" >&2; exit 1; fi
    grep -q 'notes.png' assets.log || { cat assets.log >&2; echo "the build didn't name the bad asset" >&2; exit 1; }
    rm assets/notes.png
fi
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
