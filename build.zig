const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // zui: the framework, exposed as a package module (apps such as swala
    // depend on it through build.zig.zon).
    // #797: the CLDR locales an app's binary holds (dates and numbers in
    // the user's language): every modern one, or those named.
    const cldr_text = b.option([]const u8, "cldr-locales", "CLDR locales to hold, comma-separated (en,de-CH,zh-Hant); every modern one when unset") orelse "";
    cldr_locales = splitList(b, cldr_text);
    const zui = zuiModule(b, target, optimize);
    b.modules.put(b.graph.arena, "zui", zui) catch @panic("OOM");

    // The notices for the third-party data zui compiles into an app, in one
    // folder for the app to install with its binary, in
    // share/licenses/<app> (`dep.namedLazyPath("licenses")`,
    // licenses/README.md): licenses/*.txt and every bundled font's.
    const notices = b.addWriteFiles();
    _ = notices.addCopyDirectory(b.path("licenses"), "", .{ .include_extensions = &.{".txt"} });
    _ = notices.addCopyDirectory(b.path("src/ui/font/bundled"), "", .{ .include_extensions = &.{".txt"} });
    b.addNamedLazyPath("licenses", notices.getDirectory());

    // zui-mcp: the debug server as MCP tools, for agents (stdio), and
    // zui, its command line: Linux and Windows, as the debug server is
    // (#1067).
    if (target.result.os.tag == .linux or target.result.os.tag == .windows) {
        const mcp = b.addExecutable(.{
            .name = "zui-mcp",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/ui/mcp_main.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        b.installArtifact(mcp);

        // zui: the command line for running apps' debug servers (#945).
        const zui_cli = b.addExecutable(.{
            .name = "zui",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/ui/cli_main.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        b.installArtifact(zui_cli);
        b.step("zui-cli", "Build zui, the command line for running apps' debug servers").dependOn(&b.addInstallArtifact(zui_cli, .{}).step);
    }
    // zui-docs-mcp: the published docs as MCP tools, for AI tools
    // (stdio), with the examples' sources embedded. Linux only.
    if (target.result.os.tag == .linux) {
        const embedded = b.addWriteFiles();
        var list: std.ArrayList(u8) = .empty;
        list.appendSlice(b.allocator, "pub const names = [_][]const u8{") catch @panic("OOM");
        for (example_names) |name| list.print(b.allocator, " \"{s}\",", .{name}) catch @panic("OOM");
        list.appendSlice(b.allocator, " };\npub const sources = [_][]const u8{") catch @panic("OOM");
        for (example_names) |name| {
            _ = embedded.addCopyFile(b.path(b.fmt("examples/{s}.zig", .{name})), b.fmt("{s}.zig", .{name}));
            list.print(b.allocator, " @embedFile(\"{s}.zig\"),", .{name}) catch @panic("OOM");
        }
        list.appendSlice(b.allocator, " };\n") catch @panic("OOM");
        const docs_mcp = b.addExecutable(.{
            .name = "zui-docs-mcp",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/ui/docs_mcp_main.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "docs_examples", .module = b.createModule(.{ .root_source_file = embedded.add("examples.zig", list.items) }) }},
            }),
        });
        b.installArtifact(docs_mcp);
        b.step("docs-mcp", "Build zui-docs-mcp, the docs as MCP tools for AI tools").dependOn(&b.addInstallArtifact(docs_mcp, .{}).step);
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
        // #1006: focus plays its sounds from an asset set, as an app would.
        if (std.mem.eql(u8, name, "focus")) m.*.addImport("sounds", generateAssets(b, assetsTool(b), zui, b.path("examples/sounds")));
        const exe = b.addExecutable(.{ .name = name, .root_module = m.* });
        b.installArtifact(exe);
        const run_example = b.addRunArtifact(exe);
        b.step(name, b.fmt("Run the {s} example", .{name})).dependOn(&run_example.step);
    }

    // #469: `zig build hello-appimage -Dappimage-runtime=<runtime>`: the
    // hello example as an AppImage (zig-out/hello-<arch>.AppImage), the
    // runtime from https://github.com/AppImage/type2-runtime.
    if (b.option([]const u8, "appimage-runtime", "The AppImage type 2 runtime for hello-appimage")) |runtime| {
        const hello_exe = b.addExecutable(.{ .name = "hello", .root_module = examples[0] });
        const img = appImageWith(b, appImageTool(b, b.graph.host), hello_exe, notices.getDirectory(), .{
            .app_id = "org.forinda.zui.Hello",
            .title = "Hello",
            .comment = "zui's hello example",
            .icon = b.path("examples/hello.svg"),
            .runtime = .{ .cwd_relative = runtime },
        });
        const install = b.addInstallFile(img, b.fmt("hello-{t}.AppImage", .{target.result.cpu.arch}));
        b.step("hello-appimage", "Package the hello example as an AppImage").dependOn(&install.step);
    }

    // #470: `zig build hello-windows -Dtarget=x86_64-windows`: the hello
    // example as zig-out/hello-windows.zip and an MSIX layout,
    // zig-out/hello-msix/ (`makeappx pack /d zig-out\hello-msix /p hello.msix`).
    {
        const hello_exe = b.addExecutable(.{ .name = "hello", .root_module = examples[0] });
        const pack: WindowsPackage = .{
            .app_id = "org.forinda.zui.Hello",
            .title = "Hello",
            .description = "zui's hello example",
            .publisher = "CN=zui",
            .publisher_name = "zui",
            .version = zonVersion(b),
            .icon = b.path("examples/hello.svg"),
        };
        const tool = winPackTool(b, b.graph.host);
        const step = b.step("hello-windows", "Package the hello example for Windows: a .zip and an MSIX layout");
        step.dependOn(&b.addInstallFile(windowsZipWith(b, tool, hello_exe, notices.getDirectory()), "hello-windows.zip").step);
        step.dependOn(&b.addInstallDirectory(.{ .source_dir = msixLayoutWith(b, tool, hello_exe, notices.getDirectory(), pack), .install_dir = .prefix, .install_subdir = "hello-msix" }).step);
    }

    const test_step = b.step("test", "Run tests");
    // -Dtest-filter=<text>: only the tests whose names hold it (several allowed).
    const test_filters = b.option([]const []const u8, "test-filter", "Run only tests whose names contain this") orelse &.{};
    for ([_]*std.Build.Module{zui} ++ examples) |m| {
        const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = m, .filters = test_filters }));
        // Golden images are read and written relative to the repo root.
        run_tests.setCwd(b.path("."));
        // The Indic shaping test's fonts and HarfBuzz's output, read at
        // run time (kept out of zui's package): a change runs it again.
        for (indic_test_files) |name| run_tests.addFileInput(b.path(b.fmt("test/indic/{s}", .{name})));
        for (use_test_files) |name| run_tests.addFileInput(b.path(b.fmt("test/use/{s}", .{name})));
        for (khmer_test_files) |name| run_tests.addFileInput(b.path(b.fmt("test/khmer/{s}", .{name})));
        for (myanmar_test_files) |name| run_tests.addFileInput(b.path(b.fmt("test/myanmar/{s}", .{name})));
        for (vertical_test_files) |name| run_tests.addFileInput(b.path(b.fmt("test/vertical/{s}", .{name})));
        // Goldens (images and semantic trees) read at run time: a change
        // to one, or one added or removed, runs the tests again.
        for ([_][]const u8{ "src/ui/render/testdata/golden", "examples/testdata", "examples/testdata/golden" }) |dir| trackFiles(b, run_tests, dir);
        test_step.dependOn(&run_tests.step);
    }
    // The builder's compile-time checks (#848, and screen files' #850): each must fail to
    // compile, with an error line ending as given.
    for ([_][2][]const u8{
        .{ "unknown_prop", "has no member named 'kind'" },
        .{ "wrong_type", "found 'bool'" },
        .{ "no_event", "has no member named 'click'" },
        .{ "bad_msg", "has no member named 'nope'" },
        .{ "bad_bind_name", "has no member named 'nope'" },
        .{ "bad_bind_type", "a checkbox binds a bool field; count is u32" },
        .{ "mount_non_node", "mount takes nodes; got comptime_int" },
        .{ "leaf_mount", "a label has no children" },
        .{ "slider_bind_type", "a slider binds a f32 field; count is u32" },
        .{ "toggle_group_bind_type", "a toggle group binds an array or slice of bool; count is u32" },
        .{ "radio_no_bind", "a radio group binds a usize field; on is bool" },
        .{ "form_field_not_form", "a form field binds a zui.Form field; count is u32" },
        .{ "actions_without_msg", "actions are sent as App.Msg{ .action = name }: give App.Msg an `action: []const u8`" },
        .{ "index_on_button", "builder: a button sends no index" },
        .{ "date_bind_type", "a date field binds a ?time.calendar.PlainDate field; on is bool" },
        .{ "search_no_gpa", "a search field needs App.gpa, the allocator its text grows with" },
        .{ "no_gpa", "a text field needs App.gpa, the allocator its text grows with" },
        .{ "msg_without_update", "App.Msg needs App.update(app: *App, msg: App.Msg)" },
        .{ "zon_unknown_kind", "expected type 'builder.screen.Screen(compile_errors.App)'" },
        .{ "zon_unknown_prop", "unexpected field 'kind'" },
        .{ "zon_missing_msg", "enum compile_errors.App.Msg has no member named 'nope'" },
        .{ "zon_bad_bind", "enum builder.screen.Bound(compile_errors.App,bool) has no member named 'count'" },
        .{ "zon_unfilled_slot", "builder: slot list has no function in show's slots" },
        .{ "pdf_view_bind_type", "a PDF view binds a ?widgets.pdf_view.PdfView field; on is bool" },
        .{ "zon_unknown_asset", "has no member named 'nope'" },
        .{ "dock_bind_type", "a dock binds a widgets.dock.Dock field; count is u32" },
        .{ "dock_layout_bind_type", "a dock layout binds a widgets.dock_layout.DockLayout field; on is bool" },
        .{ "index_on_dock", "builder: a dock sends no index" },
        .{ "dock_layout_mount", "builder: a dock_layout has no children" },
        .{ "strip_actions_on_layout", "builder: a dock_layout has no strip actions" },
        .{ "on_button_not_click", "builder: .button is a click's; a checkbox's .change has none" },
        .{ "on_ignore_without_mods", "builder: .match and .ignore say how .mods is compared: give .mods" },
        .{ "component_no_view", "is not a component: it has no view. Add pub fn view(self: *const compile_errors.NoView, ui: *zui.builder.Ui(compile_errors.NoView)) zui.builder.Ui(compile_errors.NoView).Node" },
        .{ "component_near_miss", ".Update: did you mean update? A component's names are case-sensitive" },
        .{ "component_bad_update", "its parameter 2 is u8, not compile_errors.Pane(\"update\"[0..6]).Msg" },
        .{ "component_unheard", "compile_errors.Host.Msg has no .pane to hear compile_errors.Pane(&.{}[0..0])'s events: add pane: compile_errors.Pane(&.{}[0..0]).Event" },
        .{ "component_not_struct", "builder: compile_errors.Host.count is a u8, not a component" },
    }) |c| {
        if (test_filters.len > 0) break; // a filtered run is about some tests
        const opts = b.addOptions();
        opts.addOption([]const u8, "name", c[0]);
        const t = b.addTest(.{ .name = b.fmt("builder-{s}", .{c[0]}), .root_module = b.createModule(.{
            .root_source_file = b.path("test/builder/compile_errors.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "zui", .module = zui }, .{ .name = "case", .module = opts.createModule() } },
        }) });
        t.expect_errors = .{ .contains = c[1] };
        test_step.dependOn(&t.step);
    }
    // bench: zui's benchmarks (tools/bench), always a release build,
    // whatever -Doptimize says (zui and the examples too): numbers from
    // debug builds mislead. Tested, small, with everything else.
    const bench_zui = zuiModule(b, target, .ReleaseFast);
    const bench = b.addExecutable(.{ .name = "bench", .root_module = benchModule(b, bench_zui, target, .ReleaseFast) });
    const run_bench = b.addRunArtifact(bench);
    run_bench.setCwd(b.path("."));
    run_bench.addPassthruArgs();
    b.step("bench", "Run zui's benchmarks (release build): JSON lines on stdout, a table on stderr").dependOn(&run_bench.step);
    const bench_tests = b.addRunArtifact(b.addTest(.{ .root_module = benchModule(b, zui, target, optimize), .filters = test_filters }));
    bench_tests.setCwd(b.path("."));
    test_step.dependOn(&bench_tests.step);
    // Tools that run in CI are tested with everything else.
    const changelog = b.createModule(.{ .root_source_file = b.path("tools/changelog.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = changelog, .filters = test_filters })).step);
    // Theme pairs: `zig build theme-pairs` writes docs/theme-pairs.json
    // (the contrast audit's rules for tools outside Zig); `test` checks
    // the committed file is what it writes.
    const pairs_module = b.createModule(.{ .root_source_file = b.path("tools/theme_pairs.zig"), .target = b.graph.host, .imports = &.{.{ .name = "zui", .module = zuiModule(b, b.graph.host, .Debug) }} });
    const pairs_run = b.addRunArtifact(b.addExecutable(.{ .name = "theme-pairs", .root_module = pairs_module }));
    const pairs_update = b.addUpdateSourceFiles();
    pairs_update.addCopyFileToSource(pairs_run.addOutputFileArg("theme-pairs.json"), "docs/theme-pairs.json");
    b.step("theme-pairs", "Write docs/theme-pairs.json from Theme.pairs").dependOn(&pairs_update.step);
    const pairs_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/theme_pairs.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    }), .filters = test_filters }));
    pairs_tests.setCwd(b.path("."));
    // It reads the committed file: a change to that alone runs it again.
    pairs_tests.addFileInput(b.path("docs/theme-pairs.json"));
    test_step.dependOn(&pairs_tests.step);
    // Reference screenshots (#859): `zig build docs-shots -- <dir>` draws
    // the website's reference pictures into <dir>; `test` draws them all.
    const shots_run = b.addRunArtifact(b.addExecutable(.{ .name = "docs-shots", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/docs_shots.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "zui", .module = zuiModule(b, b.graph.host, .ReleaseSafe) }},
    }) }));
    withExamples(b, shots_run.producer.?.root_module, b.graph.host, .ReleaseSafe);
    shots_run.addPassthruArgs();
    b.step("docs-shots", "Draw the website's reference screenshots into the directory given after --").dependOn(&shots_run.step);
    const shots_mod = b.createModule(.{
        .root_source_file = b.path("tools/docs_shots.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    });
    withExamples(b, shots_mod, target, optimize);
    const shots_tests = b.addRunArtifact(b.addTest(.{ .root_module = shots_mod, .filters = test_filters }));
    shots_tests.setCwd(b.path("."));
    test_step.dependOn(&shots_tests.step);
    // Icons: `zig build icons` regenerates the bundled Lucide set from
    // the vendored Iconify JSON; the size check builds an app naming one
    // icon of the whole set, one of a set of only that icon, and two.
    const tool = iconsTool(b);
    const lucide_json = b.path("tools/icons/lucide.json");
    const gen = b.addRunArtifact(tool);
    gen.addArgs(&.{ "--import", "@import(\"icons.zig\").Icon", "--source", lucide_source });
    gen.addFileArg(lucide_json);
    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(gen.addOutputFileArg("lucide.zig"), "src/ui/icons/lucide.zig");
    b.step("icons", "Regenerate src/ui/icons/lucide.zig from tools/icons/lucide.json").dependOn(&update.step);
    const full = generateIcons(b, tool, zui, .{ .iconify = lucide_json }, true);
    const single = generateIcons(b, tool, zui, .{ .iconify = b.path("test/icons/house.json") }, true);
    const check_size = b.addRunArtifact(b.addExecutable(.{ .name = "check-size", .root_module = b.createModule(.{
        .root_source_file = b.path("test/icons/check_size.zig"),
        .target = b.graph.host,
    }) }));
    for ([_]struct { *std.Build.Module, []const u8 }{ .{ full, "house" }, .{ single, "house" }, .{ full, "house,folder" } }) |v| {
        const names = b.addOptions();
        names.addOption([]const u8, "names", v[1]);
        const exe = b.addExecutable(.{ .name = "icon-size", .root_module = b.createModule(.{
            .root_source_file = b.path("test/icons/size.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .strip = true,
            .imports = &.{ .{ .name = "icons", .module = v[0] }, .{ .name = "names", .module = names.createModule() } },
        }) });
        check_size.addArtifactArg(exe);
    }
    // #881: an asset set from a folder of fixtures, used as an app would.
    const fixtures = generateAssets(b, assetsTool(b), zui, b.path("src/ui/media/testdata/ico"));
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("test/assets/set.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zui", .module = zui }, .{ .name = "assets", .module = fixtures } },
    }), .filters = test_filters })).step);
    // A filtered run is about some tests; the size check isn't one.
    if (test_filters.len == 0) test_step.dependOn(&check_size.step);

    // #888: an app with no fonts set draws in the bundled sans; with
    // `bundled_sans` off, nothing (warned once), the fonts not in it.
    const check_fonts = b.addRunArtifact(b.addExecutable(.{ .name = "check-fonts", .root_module = b.createModule(.{
        .root_source_file = b.path("test/fonts/check.zig"),
        .target = b.graph.host,
    }) }));
    for ([_]bool{ true, false }) |with| {
        const opts = b.addOptions();
        opts.addOption(bool, "sans", with);
        const exe = b.addExecutable(.{ .name = if (with) "fonts-with" else "fonts-without", .root_module = b.createModule(.{
            .root_source_file = b.path("test/fonts/app.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .strip = true,
            .imports = &.{ .{ .name = "zui", .module = zuiModule(b, target, .ReleaseSmall) }, .{ .name = "options", .module = opts.createModule() } },
        }) });
        const run_app = b.addRunArtifact(exe);
        check_fonts.step.dependOn(&run_app.step);
        check_fonts.addArtifactArg(exe);
    }
    if (test_filters.len == 0) test_step.dependOn(&check_fonts.step);

    // #797: `-Dcldr-locales` leaves the other locales out of the binary;
    // the app narrowed to English writes German as English.
    const check_cldr = b.addRunArtifact(b.addExecutable(.{ .name = "check-cldr", .root_module = b.createModule(.{
        .root_source_file = b.path("test/cldr/check.zig"),
        .target = b.graph.host,
    }) }));
    for ([_][]const []const u8{ &.{}, &.{"en"} }) |locales| {
        const exe = b.addExecutable(.{ .name = if (locales.len == 0) "cldr-all" else "cldr-en", .root_module = b.createModule(.{
            .root_source_file = b.path("test/cldr/app.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .strip = true,
            .imports = &.{.{ .name = "zui", .module = zuiModuleWith(b, target, .ReleaseSmall, locales) }},
        }) });
        const run_app = b.addRunArtifact(exe);
        run_app.addArg("de");
        run_app.expectStdOutEqual(if (locales.len == 0) "Dezember\n" else "December\n");
        check_cldr.step.dependOn(&run_app.step);
        check_cldr.addArtifactArg(exe);
    }
    if (test_filters.len == 0) test_step.dependOn(&check_cldr.step);

    const gen_icons_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/gen_icons.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    }), .filters = test_filters }));
    gen_icons_tests.setCwd(b.path("."));
    test_step.dependOn(&gen_icons_tests.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/appimage.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    }), .filters = test_filters })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/winpack.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    }), .filters = test_filters })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/gen_assets.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    }), .filters = test_filters })).step);
}

/// What `appImage` packs besides the program (#469).
pub const AppImage = struct {
    /// Reverse DNS (`zui.app_id.valid`): names the .desktop file and icon.
    app_id: []const u8,
    /// What people see in menus (`Name=`).
    title: []const u8,
    comment: []const u8 = "",
    /// `;`-separated desktop entry categories.
    categories: []const u8 = "Utility;",
    /// A PNG (256 × 256) or an SVG.
    icon: std.Build.LazyPath,
    /// The AppImage type 2 runtime for the target's architecture
    /// (https://github.com/AppImage/type2-runtime, MIT), which mounts the
    /// image when the file runs; downloaded by the app's build, pinned.
    runtime: std.Build.LazyPath,
};

/// For an app's build.zig (#469): `exe` as an AppImage, a single file
/// that runs on most Linux desktops: an AppDir (`AppRun`, the .desktop
/// file, the icon, `usr/bin/<exe>`, zui's notices under
/// `usr/share/licenses/<exe>/`) written as a SquashFS image by
/// tools/appimage.zig and appended to the runtime. No tool but the
/// runtime is needed.
///
///     const img = @import("z_ui").appImage(b, zui_dep, exe, .{ .app_id = "org.example.App", .title = "App", .icon = b.path("icon.svg"), .runtime = b.path("runtime-x86_64") });
///     b.getInstallStep().dependOn(&b.addInstallFile(img, "App-x86_64.AppImage").step);
pub fn appImage(b: *std.Build, zui_dep: *std.Build.Dependency, exe: *std.Build.Step.Compile, opts: AppImage) std.Build.LazyPath {
    return appImageWith(b, appImageTool(zui_dep.builder, b.graph.host), exe, zui_dep.namedLazyPath("licenses"), opts);
}

fn appImageTool(b: *std.Build, host: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const host_zui = b.createModule(.{ .root_source_file = b.path("src/ui/root.zig"), .target = host });
    host_zui.addOptions("build_options", buildOptions(b));
    return b.addExecutable(.{ .name = "appimage", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/appimage.zig"),
        .target = host,
        .imports = &.{.{ .name = "zui", .module = host_zui }},
    }) });
}

fn appImageWith(b: *std.Build, tool: *std.Build.Step.Compile, exe: *std.Build.Step.Compile, licenses: std.Build.LazyPath, opts: AppImage) std.Build.LazyPath {
    const run = b.addRunArtifact(tool);
    run.addArg("--runtime");
    run.addFileArg(opts.runtime);
    run.addArg("--binary");
    run.addArtifactArg(exe);
    run.addArg("--icon");
    run.addFileArg(opts.icon);
    run.addArgs(&.{ "--name", exe.name, "--id", opts.app_id, "--title", opts.title, "--comment", opts.comment, "--categories", opts.categories, "--licenses" });
    run.addDirectoryArg(licenses);
    return run.addOutputFileArg(b.fmt("{s}.AppImage", .{exe.name}));
}

/// What an MSIX layout says of the app (#470).
pub const WindowsPackage = struct {
    /// Reverse DNS (`zui.app_id.valid`), the package's identity: letters, digits, `.` and `-`, 3 to 50.
    app_id: []const u8,
    /// What people see in the Start menu.
    title: []const u8,
    description: []const u8 = "",
    /// The X.500 name of who signs it (`CN=Example, O=Example`): the signing certificate's subject.
    publisher: []const u8,
    /// Who people see as its publisher; empty: `publisher`.
    publisher_name: []const u8 = "",
    /// `major.minor.patch` (a prerelease dropped), or four parts.
    version: []const u8,
    /// A PNG or an SVG, drawn square for the logos (44, 50 and 150 px).
    icon: std.Build.LazyPath,
};

/// For an app's build.zig (#470): `exe` (built for Windows) in a `.zip`, `<name>/<name>.exe` and zui's
/// notices under `<name>/licenses/`, made by tools/winpack.zig.
///
///     const zip = @import("z_ui").windowsZip(b, zui_dep, exe);
///     b.getInstallStep().dependOn(&b.addInstallFile(zip, "App-windows.zip").step);
pub fn windowsZip(b: *std.Build, zui_dep: *std.Build.Dependency, exe: *std.Build.Step.Compile) std.Build.LazyPath {
    return windowsZipWith(b, winPackTool(zui_dep.builder, b.graph.host), exe, zui_dep.namedLazyPath("licenses"));
}

/// For an app's build.zig (#470): an MSIX layout of `exe`, the folder `makeappx pack` makes a package of:
/// `AppxManifest.xml` (a full-trust desktop app, Windows 10 1809 and later), `Assets/` logos drawn from
/// the icon, the program and zui's notices. Sign the package with a certificate whose subject is
/// `publisher`:
///
///     makeappx pack /d zig-out\msix /p App.msix
///     signtool sign /fd SHA256 /f cert.pfx /p <password> App.msix
pub fn msixLayout(b: *std.Build, zui_dep: *std.Build.Dependency, exe: *std.Build.Step.Compile, opts: WindowsPackage) std.Build.LazyPath {
    return msixLayoutWith(b, winPackTool(zui_dep.builder, b.graph.host), exe, zui_dep.namedLazyPath("licenses"), opts);
}

fn winPackTool(b: *std.Build, host: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const host_zui = b.createModule(.{ .root_source_file = b.path("src/ui/root.zig"), .target = host });
    host_zui.addOptions("build_options", buildOptions(b));
    return b.addExecutable(.{ .name = "winpack", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/winpack.zig"),
        .target = host,
        .imports = &.{.{ .name = "zui", .module = host_zui }},
    }) });
}

fn windowsZipWith(b: *std.Build, tool: *std.Build.Step.Compile, exe: *std.Build.Step.Compile, licenses: std.Build.LazyPath) std.Build.LazyPath {
    const run = b.addRunArtifact(tool);
    run.addArg("--binary");
    run.addArtifactArg(exe);
    run.addArgs(&.{ "--name", exe.name, "--licenses" });
    run.addDirectoryArg(licenses);
    run.addArg("--zip");
    return run.addOutputFileArg(b.fmt("{s}-windows.zip", .{exe.name}));
}

fn msixLayoutWith(b: *std.Build, tool: *std.Build.Step.Compile, exe: *std.Build.Step.Compile, licenses: std.Build.LazyPath, opts: WindowsPackage) std.Build.LazyPath {
    const run = b.addRunArtifact(tool);
    run.addArg("--binary");
    run.addArtifactArg(exe);
    run.addArg("--icon");
    run.addFileArg(opts.icon);
    const arch: []const u8 = switch (exe.rootModuleTarget().cpu.arch) {
        .aarch64 => "arm64",
        .x86 => "x86",
        else => "x64",
    };
    run.addArgs(&.{ "--name", exe.name, "--id", opts.app_id, "--title", opts.title, "--description", opts.description, "--publisher", opts.publisher, "--publisher-name", opts.publisher_name, "--version", opts.version, "--arch", arch, "--licenses" });
    run.addDirectoryArg(licenses);
    run.addArg("--msix");
    return run.addOutputDirectoryArg("msix");
}

/// zui's module (src/ui/root.zig) for `target`, built with `optimize`.
fn zuiModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return zuiModuleWith(b, target, optimize, cldr_locales);
}

/// The CLDR locales `-Dcldr-locales` names (none: every one).
var cldr_locales: []const []const u8 = &.{};

fn splitList(b: *std.Build, text: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, ", ");
    while (it.next()) |t| out.append(b.allocator, t) catch @panic("OOM");
    return out.items;
}

/// zui's module holding only the CLDR locales `locales` names (#797).
fn zuiModuleWith(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, locales: []const []const u8) *std.Build.Module {
    const zui = b.createModule(.{
        .root_source_file = b.path("src/ui/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    zui.addOptions("build_options", buildOptionsWith(b, locales));
    // The same notices, embedded for the about dialog's legal page
    // (`widgets.notices`): `@embedFile("notice/<file>")`. Outside
    // src/ui, so reached as imports.
    for (notice_files) |path| zui.addAnonymousImport(b.fmt("notice/{s}", .{std.fs.path.basename(path)}), .{ .root_source_file = b.path(path) });
    return zui;
}

/// tools/bench/main.zig on `zui`, with the examples it builds frames of
/// (each `@import`ed by its name).
fn benchModule(b: *std.Build, zui: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const m = b.createModule(.{
        .root_source_file = b.path("tools/bench/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    });
    withExamples(b, m, target, optimize);
    return m;
}

/// Each example `@import`able by its name from `m`, on `m`'s `zui`.
fn withExamples(b: *std.Build, m: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const zui = m.import_table.get("zui").?;
    for (example_names) |name| {
        const e = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        });
        if (std.mem.eql(u8, name, "focus")) e.addImport("sounds", generateAssets(b, assetsTool(b), zui, b.path("examples/sounds")));
        m.addImport(name, e);
    }
}

/// The third-party notices zui compiles in (licenses/README.md), each
/// embedded as `notice/<basename>`.
const notice_files = [_][]const u8{
    "licenses/unicode.txt",
    "licenses/lucide.txt",
    "licenses/x11-keysyms.txt",
    "licenses/aom.txt",
    "licenses/opus.txt",
    "src/ui/font/bundled/Inter-OFL.txt",
    "src/ui/font/bundled/JetBrainsMono-OFL.txt",
};

/// Where the vendored Lucide set (tools/icons/lucide.json) came from.
const lucide_source = "iconify/icon-sets json/lucide.json at 57cb0e3 (2026-12-07)";

/// zui's version, from build.zig.zon, for what it tells about itself
/// (the AT-SPI application's `Version`).
fn buildOptions(b: *std.Build) *std.Build.Step.Options {
    return buildOptionsWith(b, &.{});
}

/// zui's version, as build.zig.zon says.
fn zonVersion(b: *std.Build) []const u8 {
    var zon_diagnostics: std.zon.parse.Diagnostics = undefined;
    const zon = std.zon.parse.fromSlice(struct { version: []const u8 }, .{
        .gpa = b.allocator,
        .arena = b.allocator,
        .source = @embedFile("build.zig.zon"),
        .diagnostics = &zon_diagnostics,
        .ignore_unknown_fields = true,
    }) catch @panic("build.zig.zon: no version");
    return zon.version;
}

fn buildOptionsWith(b: *std.Build, locales: []const []const u8) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption([]const u8, "version", zonVersion(b));
    options.addOption([]const []const u8, "cldr_locales", locales);
    return options;
}

/// tools/gen_icons.zig built for the machine running the build.
fn iconsTool(b: *std.Build) *std.Build.Step.Compile {
    const host_zui = b.createModule(.{ .root_source_file = b.path("src/ui/root.zig"), .target = b.graph.host });
    host_zui.addOptions("build_options", buildOptions(b));
    return b.addExecutable(.{ .name = "gen-icons", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/gen_icons.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "zui", .module = host_zui }},
    }) });
}

/// An icon set to generate: an Iconify JSON file, or a folder of SVG
/// files (each `name.svg` an icon `name`).
pub const IconSource = union(enum) {
    iconify: std.Build.LazyPath,
    svg_dir: std.Build.LazyPath,
};

/// For an app's build.zig: a module of `zui.icons.Icon`s, one per icon
/// of `source`, generated at build time by tools/gen_icons.zig (names
/// with `-` as `_`; what can't be drawn is skipped and printed, with
/// the set's license). Sets are files the app vendors: nothing is
/// fetched. Only the icons the app names end up in its binary.
///
///     const zui_dep = b.dependency("z_ui", .{ .target = target, .optimize = optimize });
///     const mdi = @import("z_ui").iconSet(b, zui_dep, .{ .iconify = b.path("icons/mdi.json") });
///     exe.root_module.addImport("mdi", mdi);
///
/// then `zui.widgets.icon(f, rect, @import("mdi").home, .{})`.
pub fn iconSet(b: *std.Build, zui_dep: *std.Build.Dependency, source: IconSource) *std.Build.Module {
    return generateIcons(b, iconsTool(zui_dep.builder), zui_dep.module("zui"), source, false);
}

/// For an app's build.zig (#881): a folder of media files (images,
/// animations, SVGs, PDFs) built into a module of `zui.media.Embedded`
/// declarations, each a file's bytes and kind, named by its file name
/// without the extension, `-` and `.` as `_`. Each file is checked as
/// `zui.media.load` reads it at build time: one it doesn't know or
/// refuses fails the build, naming it. Edits, additions and removals in
/// the folder generate it again; only the files the app names end up in
/// its binary (or all, registered by `zui.Assets.addEmbedded`).
///
///     const art = @import("z_ui").assetSet(b, zui_dep, b.path("assets"));
///     exe.root_module.addImport("assets", art);
///
/// then `ui.assets.addEmbedded(@import("assets"))` and
/// `f.asset("logo")`, or `@import("assets").logo.bytes`.
pub fn assetSet(b: *std.Build, zui_dep: *std.Build.Dependency, dir: std.Build.LazyPath) *std.Build.Module {
    return generateAssets(b, assetsTool(zui_dep.builder), zui_dep.module("zui"), dir);
}

fn assetsTool(b: *std.Build) *std.Build.Step.Compile {
    const host_zui = b.createModule(.{ .root_source_file = b.path("src/ui/root.zig"), .target = b.graph.host });
    host_zui.addOptions("build_options", buildOptions(b));
    return b.addExecutable(.{ .name = "gen-assets", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/gen_assets.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "zui", .module = host_zui }},
    }) });
}

fn generateAssets(b: *std.Build, tool: *std.Build.Step.Compile, zui: *std.Build.Module, dir: std.Build.LazyPath) *std.Build.Module {
    const run = b.addRunArtifact(tool);
    run.addDirectoryArg(dir);
    trackDir(b, run, dir, "");
    const out = run.addOutputDirectoryArg("assets");
    return b.createModule(.{
        .root_source_file = out.path(b, "assets.zig"),
        .imports = &.{.{ .name = "zui", .module = zui }},
    });
}

/// `quiet`: print only icons skipped, not the license.
fn generateIcons(b: *std.Build, tool: *std.Build.Step.Compile, zui: *std.Build.Module, source: IconSource, quiet: bool) *std.Build.Module {
    // What it prints (the set's license, icons skipped) shows in the
    // build's output the first time; then the run is cached.
    const run = b.addRunArtifact(tool);
    if (quiet) run.addArg("--quiet");
    switch (source) {
        .iconify => |p| run.addFileArg(p),
        .svg_dir => |p| {
            run.addArg("--svg-dir");
            run.addDirectoryArg(p);
            trackDir(b, run, p, ".svg");
        },
    }
    return b.createModule(.{
        .root_source_file = run.addOutputFileArg("icons.zig"),
        .imports = &.{.{ .name = "zui", .module = zui }},
    });
}

/// A run's cache knows a directory argument by its path only: each SVG
/// the generator will read (a regular `.svg` file, as tools/gen_icons.zig
/// takes them) is made an input, and the folder's entries a configure
/// input, so an edit, a new file or a removed one generates again. A
/// folder generated by another step can't be listed before it's made:
/// that run always goes. Only names ending in `suffix` (any, when
/// empty), hidden files left out.
fn trackDir(b: *std.Build, run: *std.Build.Step.Run, dir: std.Build.LazyPath, suffix: []const u8) void {
    const io = b.graph.io;
    const root: std.Build.Cache.Path, const sub = switch (dir) {
        .src_path => |sp| .{ sp.owner.root, sp.sub_path },
        .dependency => |d| .{ d.dependency.builder.root, d.sub_path },
        .cwd_relative => |c| .{ std.Build.Cache.Path.cwd(), c },
        else => {
            run.has_side_effects = true;
            return;
        },
    };
    // Not there (yet) or unreadable: the run always goes (the generator
    // says what's wrong if it's asked for); other steps build.
    var d = root.openDir(io, sub, .{ .iterate = true }) catch {
        run.has_side_effects = true;
        return;
    };
    b.dependOnDirectoryContents(dir);
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch {
        run.has_side_effects = true;
        return;
    }) |e| {
        if (e.kind == .file and e.name[0] != '.' and std.mem.endsWith(u8, e.name, suffix)) run.addFileInput(dir.path(b, e.name));
    }
}

/// Every regular file in the repo's folder `sub` an input of `run`, and
/// its entries a configure input. A folder that isn't there adds none.
fn trackFiles(b: *std.Build, run: *std.Build.Step.Run, sub: []const u8) void {
    const io = b.graph.io;
    var d = b.root.openDir(io, sub, .{ .iterate = true }) catch return;
    defer d.close(io);
    b.dependOnDirectoryContents(b.path(sub));
    var it = d.iterate();
    while (it.next(io) catch {
        run.has_side_effects = true;
        return;
    }) |e| {
        if (e.kind == .file) run.addFileInput(b.path(b.fmt("{s}/{s}", .{ sub, e.name })));
    }
}

/// The apps in examples/, by file name.
/// test/indic's files `text/indic.zig`'s test reads.
// #796: vertical text's HarfBuzz check and goldens' CJK font.
const vertical_test_files = [_][]const u8{ "expected.txt", "NotoSansCJKjp-Subset.otf" };

const indic_test_files = [_][]const u8{
    "expected.txt",                 "corpus.txt",                   "NotoSansDevanagari-Regular.ttf", "NotoSansBengali-Regular.ttf",
    "NotoSansGurmukhi-Regular.ttf", "NotoSansGujarati-Regular.ttf", "NotoSansOriya-Regular.ttf",      "NotoSansTamil-Regular.ttf",
    "NotoSansTelugu-Regular.ttf",   "NotoSansKannada-Regular.ttf",  "NotoSansMalayalam-Regular.ttf",
};

/// test/use's files `text/use.zig`'s test reads.
const use_test_files = [_][]const u8{
    "expected.txt",                    "corpus.txt",                    "NotoSansSinhala-Regular.ttf", "NotoSerifTibetan-Regular.ttf",
    "NotoSansBalinese-Regular.ttf",    "NotoSansJavanese-Regular.ttf",  "NotoSansBatak-Regular.ttf",   "NotoSansChakma-Regular.ttf",
    "NotoSansTaiTham-Regular.ttf",     "NotoSansSundanese-Regular.ttf", "NotoSansTirhuta-Regular.ttf", "NotoSansSharada-Regular.ttf",
    "NotoSansBrahmi-Regular.ttf",      "NotoSansBuginese-Regular.ttf",  "NotoSansCham-Regular.ttf",    "NotoSansLepcha-Regular.ttf",
    "NotoSansKhojki-Regular.ttf",      "NotoSansModi-Regular.ttf",      "NotoSansTakri-Regular.ttf",   "NotoSansLimbu-Regular.ttf",
    "NotoSansMeeteiMayek-Regular.ttf", "NotoSansTaiViet-Regular.ttf",   "NotoSansTaiLe-Regular.ttf",   "NotoSansSaurashtra-Regular.ttf",
};

/// test/khmer's files `text/khmer.zig`'s test reads (#823).
const khmer_test_files = [_][]const u8{ "expected.txt", "corpus.txt", "NotoSansKhmer-Regular.ttf" };

/// test/myanmar's files `text/myanmar.zig`'s tests read (#824).
const myanmar_test_files = [_][]const u8{ "expected.txt", "corpus.txt", "NotoSansMyanmar-Regular.ttf" };

const example_names = [_][]const u8{ "hello", "todo", "widgets", "form", "signup", "tasks", "showcase", "custom", "focus", "notes", "gallery" };
