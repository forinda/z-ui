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
    b.installArtifact(editor);

    const run = b.addRunArtifact(editor);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run swala").dependOn(&run.step);

    const test_step = b.step("test", "Run tests");
    for ([_]*std.Build.Module{ zui, editor.root_module }) |m| {
        const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = m }));
        // Golden images are read and written relative to the repo root.
        run_tests.setCwd(b.path("."));
        test_step.dependOn(&run_tests.step);
    }
}
