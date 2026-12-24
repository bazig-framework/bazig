const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("bazig", .{ .target = target, .optimize = optimize });
    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig", .module = dep.module("bazig") }},
    });
    const exe = b.addExecutable(.{ .name = "bazig-app", .root_module = app });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Serve the app").dependOn(&run.step);
    const list = b.addRunArtifact(exe);
    list.addArg("routes");
    b.step("routes", "List routes").dependOn(&list.step);
    const tests = b.addTest(.{ .root_module = app });
    b.step("test", "Run app tests").dependOn(&b.addRunArtifact(tests).step);
}
