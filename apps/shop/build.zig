const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zmodu_dep = b.dependency("zmodu", .{
        .target = target,
        .optimize = optimize,
        .db = "sqlite",
    });
    const zent_dep = b.dependency("zent", .{
        .target = target,
        .optimize = optimize,
        .sqlite = true,
        .pg = false,
        .mysql = false,
    });
    const zent_build = b.lazyImport(@This(), "zent").?;

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.addImport("zmodu", zmodu_dep.module("zmodu"));
    exe_mod.addImport("zent", zent_dep.module("zent"));
    zent_build.linkDrivers(b, exe_mod, target, .{ .sqlite = true, .pg = false, .mysql = false });

    const exe = b.addExecutable(.{ .name = "shop-sidecar", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the shop sidecar");
    run_step.dependOn(&run_cmd.step);

    const tests_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    tests_mod.addImport("zmodu", zmodu_dep.module("zmodu"));
    tests_mod.addImport("zent", zent_dep.module("zent"));
    zent_build.linkDrivers(b, tests_mod, target, .{ .sqlite = true, .pg = false, .mysql = false });

    const tests = b.addTest(.{ .root_module = tests_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    const fmt_check = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "--check", "src" });
    const lint_fmt = b.step("lint-fmt", "Fail if src/**/*.zig is not zig-fmt clean");
    lint_fmt.dependOn(&fmt_check.step);
}
