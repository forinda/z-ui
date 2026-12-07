const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // zui: the framework, exposed as a package module (apps such as swala
    // depend on it through build.zig.zon).
    const zui = b.addModule("zui", .{
        .root_source_file = b.path("src/ui/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    // zui's version, from build.zig.zon, for what it tells about itself
    // (the AT-SPI application's `Version`).
    var zon_diagnostics: std.zon.parse.Diagnostics = undefined;
    const zon = std.zon.parse.fromSlice(struct { version: []const u8 }, .{
        .gpa = b.allocator,
        .arena = b.allocator,
        .source = @embedFile("build.zig.zon"),
        .diagnostics = &zon_diagnostics,
        .ignore_unknown_fields = true,
    }) catch @panic("build.zig.zon: no version");
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", zon.version);
    zui.addOptions("build_options", build_options);

    // The notices for the third-party data zui compiles into an app, in one
    // folder for the app to install with its binary, in
    // share/licenses/<app> (`dep.namedLazyPath("licenses")`,
    // licenses/README.md): licenses/*.txt and every bundled font's.
    const notices = b.addWriteFiles();
    _ = notices.addCopyDirectory(b.path("licenses"), "", .{ .include_extensions = &.{".txt"} });
    _ = notices.addCopyDirectory(b.path("src/ui/font/bundled"), "", .{ .include_extensions = &.{".txt"} });
    b.addNamedLazyPath("licenses", notices.getDirectory());

    // zui-mcp: the debug server as MCP tools, for agents (stdio). Linux
    // only, as the debug server is.
    if (target.result.os.tag == .linux) {
        const mcp = b.addExecutable(.{
            .name = "zui-mcp",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/ui/debug/mcp_main.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        b.installArtifact(mcp);
    }

    // API reference: Zig's autodoc for zui's public surface, a static
    // site in zig-out/docs (open index.html through a web server; CI
    // publishes it to GitHub Pages).
    const docs_lib = b.addLibrary(.{ .name = "zui", .root_module = zui });
    const docs = b.addInstallDirectory(.{
        .source_dir = docs_lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Build zui's API reference into zig-out/docs").dependOn(&docs.step);

    // Examples: small apps on zui, each `zig build <name>`; built and
    // tested with everything else.
    var examples: [example_names.len]*std.Build.Module = undefined;
    for (example_names, &examples) |name, *m| {
        m.* = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        });
        const exe = b.addExecutable(.{ .name = name, .root_module = m.* });
        b.installArtifact(exe);
        const run_example = b.addRunArtifact(exe);
        b.step(name, b.fmt("Run the {s} example", .{name})).dependOn(&run_example.step);
    }

    const test_step = b.step("test", "Run tests");
    for ([_]*std.Build.Module{zui} ++ examples) |m| {
        const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = m }));
        // Golden images are read and written relative to the repo root.
        run_tests.setCwd(b.path("."));
        test_step.dependOn(&run_tests.step);
    }
    // Tools that run in CI are tested with everything else.
    const changelog = b.createModule(.{ .root_source_file = b.path("tools/changelog.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = changelog })).step);
}

/// The apps in examples/, by file name.
const example_names = [_][]const u8{ "hello", "todo", "widgets" };
