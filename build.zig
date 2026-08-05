const std = @import("std");

// Vendored from kngn/build_helpers/. Keep byte-identical with upstream.
const helpers = @import("build_helpers/consumer.zig");
const macos = @import("build_helpers/macos.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const backend = helpers.resolveBackend(b, target);

    const dep = b.dependency("kngn", .{
        .target = target,
        .optimize = optimize,
        .platform = backend,
    });

    const exe = b.addExecutable(.{
        .name = "map-client",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("kit", dep.module("kit"));

    const sdk_paths: ?macos.MacOSSDKPaths = if (target.result.os.tag == .macos)
        macos.resolveMacOSSDKPaths(b, null, null)
    else
        null;
    helpers.setupConsumerExe(b, exe, dep, backend, sdk_paths, .{});

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run the tile-fetch visualiser (harness-compatible)");
    run_step.dependOn(&run_cmd.step);

    const build_native_step = b.step("build-native", "Compile the native executable only");
    build_native_step.dependOn(&exe.step);

    // Pure logic tests (no window). Need kit because tiles → fetch → png_tile.
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tiles.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    unit_tests.root_module.addImport("kit", dep.module("kit"));
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run tile-queue unit tests");
    test_step.dependOn(&run_unit_tests.step);

    const check_exe = b.addExecutable(.{
        .name = "map-client-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    check_exe.root_module.addImport("kit", dep.module("kit"));
    check_exe.generated_bin = null;
    const check_step = b.step("check", "Analyse only, for editor diagnostics");
    check_step.dependOn(&check_exe.step);

    const gate_step = b.step("gate", "Native gate: compile the app and run unit tests");
    gate_step.dependOn(build_native_step);
    gate_step.dependOn(test_step);
}
