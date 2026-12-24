const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The `zglobe` module, for apps: `b.dependency("zglobe", .{}).module("zglobe")`.
    const mod = b.addModule("zglobe", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run the tests");
    // Compiles everything `test` runs without running it: `zig build check
    // -Dtarget=aarch64-macos` checks another OS from Linux.
    const check_step = b.step("check", "Compile the tests and examples");

    // Compile checks inside the module.
    const unit = b.addTest(.{ .root_module = mod });
    test_step.dependOn(&b.addRunArtifact(unit).step);
    check_step.dependOn(&unit.step);

    // The test suite in tests/, importing `zglobe` as an app would.
    const suite = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zglobe", .module = mod }},
    }) });
    test_step.dependOn(&b.addRunArtifact(suite).step);
    check_step.dependOn(&suite.step);

    // Examples: `zig build hello`, `zig build json-api`. The test step builds
    // them too, so they never rot.
    for ([_][]const u8{ "hello", "json-api" }) |name| {
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}/main.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zglobe", .module = mod }},
            }),
        });
        b.installArtifact(exe);
        b.step(name, b.fmt("Run examples/{s}", .{name})).dependOn(&b.addRunArtifact(exe).step);
        test_step.dependOn(&exe.step);
        check_step.dependOn(&exe.step);

        // An example's own tests, written as an app's would be (`zg.testing`).
        const tests = b.addTest(.{ .root_module = exe.root_module });
        test_step.dependOn(&b.addRunArtifact(tests).step);
        check_step.dependOn(&tests.step);
    }
}
