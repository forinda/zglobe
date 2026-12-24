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

    // Compile checks inside the module.
    const unit = b.addTest(.{ .root_module = mod });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // The test suite in tests/, importing `zglobe` as an app would.
    const suite = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zglobe", .module = mod }},
    }) });
    test_step.dependOn(&b.addRunArtifact(suite).step);
}
