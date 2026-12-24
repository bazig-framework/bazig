const std = @import("std");
const bazig = @import("bazig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("bazig", .{ .target = target, .optimize = optimize });

    const langs = bazig.lang(b, dep);
    const catalog = langs.compile(b.path("resources/lang"), "en");
    const lang_ts = langs.typescript(b.path("resources/lang"), "en", &.{"common"});

    const page_types = b.createModule(.{ .root_source_file = b.path("src/pages.zig") });
    const pages_ts = bazig.typescript(b, dep).generate(page_types);

    const update_types = b.addUpdateSourceFiles();
    update_types.addCopyFileToSource(pages_ts, "resources/js/generated/pages.ts");
    update_types.addCopyFileToSource(lang_ts, "resources/js/generated/lang.ts");
    b.step("types", "Regenerate resources/js/generated/pages.ts and lang.ts").dependOn(&update_types.step);

    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "bazig", .module = dep.module("bazig") },
        .{ .name = "bazig_assets", .module = dep.module("bazig_assets") },
        .{ .name = "bazig_i18n", .module = dep.module("bazig_i18n") },
        .{ .name = "bazig_inertia", .module = dep.module("bazig_inertia") },
        .{ .name = "lang", .module = catalog },
    };

    const exe = b.addExecutable(.{
        .name = "bazig-app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the application").dependOn(&run.step);

    const routes = b.addRunArtifact(exe);
    routes.addArg("routes");
    b.step("routes", "Print registered routes").dependOn(&routes.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    b.step("test", "Run application HTTP tests").dependOn(&b.addRunArtifact(tests).step);
}
