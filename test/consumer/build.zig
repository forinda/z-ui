// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! An app's build.zig, as the getting started guide gives it, plus a test
//! step and zui's notices installed (the guide's "Shipping your app"): CI builds a fresh project with it against zui fetched as a
//! package (see `.github/workflows/ci.yml`, job `package`), so a release
//! can't ship a broken build.zig.zon. Keep the exe part in step with the
//! guide (https://forinda.github.io/z-ui-website/guide/getting-started).

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zui_dep = b.dependency("z_ui", .{ .target = target, .optimize = optimize });
    const zui = zui_dep.module("zui");

    const exe = b.addExecutable(.{
        .name = "hello",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        }),
    });
    b.installArtifact(exe);
    // The notices for what zui compiles into the app, shipped with it.
    b.installDirectory(.{ .source_dir = zui_dep.namedLazyPath("licenses"), .install_dir = .prefix, .install_subdir = "share/licenses/hello" });
    const run = b.addRunArtifact(exe);
    b.step("run", "Run the app").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    b.step("test", "Run the app's tests").dependOn(&b.addRunArtifact(tests).step);

    // The app's own icons, as the icons guide gives them: a folder of
    // SVG files into a module of `zui.icons.Icon`s (check.sh writes
    // icons/ and icons_test.zig).
    const own = @import("z_ui").iconSet(b, zui_dep, .{ .svg_dir = b.path("icons") });
    const icons_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("icons_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zui", .module = zui }, .{ .name = "icons", .module = own } },
    }) });
    b.step("icons", "Test the app's own icons").dependOn(&b.addRunArtifact(icons_test).step);
}
