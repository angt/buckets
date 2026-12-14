const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const xet = b.dependency("xet", .{ .target = target, .optimize = optimize });
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize == .fast,
        .imports = &.{.{ .name = "xet", .module = xet.module("xet") }},
    });
    const exe = b.addExecutable(.{ .name = "buckets", .root_module = root });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run buckets").dependOn(&run.step);

    const unit = b.addRunArtifact(b.addTest(.{ .root_module = root }));
    b.step("test", "Run unit tests").dependOn(&unit.step);

    const integration = b.addSystemCommand(&.{ "python3", "test/sync.py" });
    integration.addArtifactArg(exe);
    integration.addFileArg(xet.path("bench/checkpoint/cas.py"));
    b.step("integration", "Test against a local Hub and Xet CAS").dependOn(&integration.step);
}
