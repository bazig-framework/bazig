const std = @import("std");

const Sqlite = enum { bundled, system };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sqlite = b.option(Sqlite, "sqlite", "SQLite library: bundled (default) or system") orelse .bundled;
    const dep = b.dependency("bazig", .{ .target = target, .optimize = optimize, .sqlite = sqlite });
    const driver = b.createModule(.{
        .root_source_file = b.path("database/driver.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig_db", .module = dep.module("bazig_db") }, .{ .name = "bazig", .module = dep.module("bazig") }, .{ .name = "bazig_sqlite", .module = dep.module("bazig_sqlite") } },
    });
    const database = b.createModule(.{
        .root_source_file = b.path("database/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig_db", .module = dep.module("bazig_db") }, .{ .name = "bazig_auth", .module = dep.module("bazig_auth") }, .{ .name = "driver", .module = driver } },
    });
    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig_db", .module = dep.module("bazig_db") },
            .{ .name = "bazig_auth", .module = dep.module("bazig_auth") },
            .{ .name = "bazig", .module = dep.module("bazig") },
            .{ .name = "database", .module = database },
        },
    });
    const bazig = @import("bazig");
    const views = bazig.views(b, dep);
    app.addImport("bazig_view", dep.module("bazig_view"));
    app.addImport("bazig_i18n", dep.module("bazig_i18n"));
    app.addImport("lang", bazig.lang(b, dep).compile(b.path("resources/lang"), "en"));
    app.addImport("notes", views.compile(b.path("resources/views/notes.bz.html")));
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
