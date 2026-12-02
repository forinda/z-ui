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

    // The editor app, built on zui.
    const editor = b.addExecutable(.{
        .name = "z-ui-editor",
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
    b.step("run", "Run the editor").dependOn(&run.step);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = zui })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = editor.root_module })).step);
}
