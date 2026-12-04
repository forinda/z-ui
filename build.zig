const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // zui: the framework. Exposed as a package module; must not import editor code.
    const zui = b.addModule("zui", .{
        .root_source_file = b.path("src/ui/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Opt-in: swala starts zui's debug server (a Unix socket for tests and
    // agents; see src/ui/debug/Server.zig). Never on by default.
    const options = b.addOptions();
    options.addOption(bool, "debug_server", b.option(bool, "debug-server", "swala listens for debug requests (screenshot, tree, input) on a Unix socket") orelse false);

    // swala: the editor app, built on zui.
    const editor = b.addExecutable(.{
        .name = "swala",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/editor/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        }),
    });
    editor.root_module.addOptions("build_options", options);
    addTreeSitter(b, editor.root_module, target, optimize);
    b.installArtifact(editor);

    const run = b.addRunArtifact(editor);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run swala").dependOn(&run.step);

    // bench: swala's benchmarks (src/editor/bench/), always a release
    // build, whatever -Doptimize says: numbers from debug builds mislead.
    const bench_zui = b.createModule(.{ .root_source_file = b.path("src/ui/root.zig"), .target = target, .optimize = .ReleaseFast });
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/editor/bench_main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "zui", .module = bench_zui }},
        }),
    });
    addTreeSitter(b, bench.root_module, target, .ReleaseFast);
    const run_bench = b.addRunArtifact(bench);
    run_bench.setCwd(b.path("."));
    run_bench.addPassthruArgs();
    b.step("bench", "Run swala's benchmarks (release build); JSON lines on stdout").dependOn(&run_bench.step);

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
    for ([_]*std.Build.Module{ zui, editor.root_module } ++ examples) |m| {
        const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = m }));
        // Golden images are read and written relative to the repo root.
        run_tests.setCwd(b.path("."));
        test_step.dependOn(&run_tests.step);
    }
}

/// The apps in examples/, by file name.
const example_names = [_][]const u8{ "hello", "todo", "widgets" };

/// tree-sitter (vendor/tree-sitter, MIT): the one third-party dependency,
/// for swala only (#251). zui never links it, nor libc. The runtime is
/// its amalgamation `lib.c`, wasm off; grammars are their generated
/// `parser.c`. Its C API comes in as the `tree_sitter_c` module.
/// With libc, swala is linked against the system's libc (on Linux,
/// glibc, dynamically: no longer a static binary), release builds'
/// `init.gpa` is malloc, and zui, compiled into swala, sees
/// `builtin.link_libc` true. zui calls the kernel directly, so that
/// changes nothing in it today.
// ponytail: zui's own tests run without libc, so a zui path that ever
// branches on `link_libc` would be tested only through swala. The
// upgrade, should one appear, is a second zui test run with libc.
fn addTreeSitter(b: *std.Build, m: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    m.link_libc = true;
    const flags: []const []const u8 = &.{ "-std=c11", "-fvisibility=hidden" };
    m.addIncludePath(b.path("vendor/tree-sitter/lib/include"));
    m.addIncludePath(b.path("vendor/tree-sitter/lib/src"));
    // As upstream's build.zig: the POSIX and BSD declarations it uses
    // (le16toh, fdopen).
    m.addCMacro("_POSIX_C_SOURCE", "200112L");
    m.addCMacro("_DEFAULT_SOURCE", "");
    m.addCMacro("_BSD_SOURCE", "");
    m.addCMacro("_DARWIN_C_SOURCE", "");
    m.addCSourceFile(.{ .file = b.path("vendor/tree-sitter/lib/src/lib.c"), .flags = flags });
    for ([_][]const u8{
        "vendor/tree-sitter-json/src/parser.c",
        "vendor/tree-sitter-zig/src/parser.c",
        "vendor/tree-sitter-markdown/tree-sitter-markdown/src/parser.c",
        "vendor/tree-sitter-markdown/tree-sitter-markdown/src/scanner.c",
        "vendor/tree-sitter-markdown/tree-sitter-markdown-inline/src/parser.c",
        "vendor/tree-sitter-markdown/tree-sitter-markdown-inline/src/scanner.c",
    }) |grammar|
        m.addCSourceFile(.{ .file = b.path(grammar), .flags = flags });
    const api = b.addTranslateC(.{
        .root_source_file = b.path("vendor/tree-sitter/lib/include/tree_sitter/api.h"),
        .target = target,
        .optimize = optimize,
    });
    m.addImport("tree_sitter_c", api.createModule());
    // Queries, by name: "<grammar>_<query>".
    for ([_][2][]const u8{
        .{ "json_highlights", "vendor/tree-sitter-json/queries/highlights.scm" },
        .{ "zig_highlights", "vendor/tree-sitter-zig/queries/highlights.scm" },
        .{ "zig_injections", "vendor/tree-sitter-zig/queries/injections.scm" },
        .{ "markdown_highlights", "vendor/tree-sitter-markdown/tree-sitter-markdown/queries/highlights.scm" },
        .{ "markdown_injections", "vendor/tree-sitter-markdown/tree-sitter-markdown/queries/injections.scm" },
        .{ "markdown_inline_highlights", "vendor/tree-sitter-markdown/tree-sitter-markdown-inline/queries/highlights.scm" },
        .{ "markdown_inline_injections", "vendor/tree-sitter-markdown/tree-sitter-markdown-inline/queries/injections.scm" },
    }) |q| m.addAnonymousImport(q[0], .{ .root_source_file = b.path(q[1]) });
}
