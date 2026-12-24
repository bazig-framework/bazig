const std = @import("std");

const Sqlite = enum { bundled, system };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sqlite = b.option(Sqlite, "sqlite", "SQLite library: bundled (default) or system") orelse .bundled;
    const dep = b.dependency("bazig", .{ .target = target, .optimize = optimize, .sqlite = sqlite });
    const bazig = @import("bazig");
    const views = bazig.views(b, dep);
    const database = b.createModule(.{
        .root_source_file = b.path("database/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig_sqlite", .module = dep.module("bazig_sqlite") }},
    });
    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = dep.module("bazig") },
            .{ .name = "bazig_sqlite", .module = dep.module("bazig_sqlite") },
            .{ .name = "database", .module = database },
            .{ .name = "bazig_i18n", .module = dep.module("bazig_i18n") },
            .{ .name = "lang", .module = bazig.lang(b, dep).compile(b.path("resources/lang"), "en") },
            .{ .name = "bazig_view", .module = dep.module("bazig_view") },
            .{ .name = "layout", .module = views.compile(b.path("resources/views/layout.bz.html")) },
            .{ .name = "login", .module = views.compile(b.path("resources/views/login.bz.html")) },
            .{ .name = "notes", .module = views.compile(b.path("resources/views/notes.bz.html")) },
        },
    });
    const exe = b.addExecutable(.{ .name = "bazig-app", .root_module = app });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addPassthruArgs();
    b.step("run", "Serve the app or run a command such as migrate").dependOn(&run.step);
    const list = b.addRunArtifact(exe);
    list.addArg("routes");
    b.step("routes", "List routes").dependOn(&list.step);
    const tests = b.addTest(.{ .root_module = app });
    b.step("test", "Run app tests").dependOn(&b.addRunArtifact(tests).step);
}
