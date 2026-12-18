const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const portable = b.option(bool, "portable", "Use portable text and CPU rendering") orelse false;
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};

    const nanoui = b.dependency("nanoui", .{
        .target = target,
        .optimize = optimize,
        .portable = portable,
    }).module("nanoui");
    const imports: []const std.Build.Module.Import = &.{.{ .name = "nanoui", .module = nanoui }};

    const exe = b.addExecutable(.{
        .name = "kann-was",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    // A window of its own on Windows, without a console window beside it.
    if (target.result.os.tag == .windows) exe.subsystem = .windows;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the editor (opens its window)").dependOn(&run.step);

    // Tests render views offscreen with ui.Tester: no window opens.
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
        .filters = filters,
    });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}
