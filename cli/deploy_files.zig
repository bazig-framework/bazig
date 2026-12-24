const std = @import("std");

pub fn generate(arena: std.mem.Allocator, dir: std.Io.Dir, io: std.Io, name: []const u8, db: []const u8, vue: bool, framework: ?[]const u8) !void {
    try dir.createDir(io, "deploy", .default_dir);
    const files = .{
        .{ "deploy/Caddyfile", @embedFile("templates/deploy/Caddyfile") },
        .{ "deploy/nginx.conf", @embedFile("templates/deploy/nginx.conf") },
        .{ "deploy/Dockerfile", @embedFile("templates/deploy/Dockerfile") },
    };
    const r: Render = .{ .name = name, .db = db, .vue = vue, .framework = framework };
    inline for (files) |f| try put(arena, dir, io, f[0], f[1], r);
    try put(arena, dir, io, try std.fmt.allocPrint(arena, "deploy/{s}.service", .{name}), @embedFile("templates/deploy/app.service"), r);
    try put(arena, dir, io, try std.fmt.allocPrint(arena, "deploy/{s}.env.example", .{name}), @embedFile("templates/deploy/app.env.example"), r);
    try dir.writeFile(io, .{ .sub_path = ".dockerignore", .data = ".env\n.git/\n.zig-cache/\nzig-out/\nzig-pkg/\nnode_modules/\nstorage/\n", .flags = .{ .exclusive = true } });
}

const Render = struct { name: []const u8, db: []const u8, vue: bool, framework: ?[]const u8 = null };

fn put(arena: std.mem.Allocator, dir: std.Io.Dir, io: std.Io, path: []const u8, source: []const u8, r: Render) !void {
    try dir.writeFile(io, .{ .sub_path = path, .data = try render(arena, source, r), .flags = .{ .exclusive = true } });
}

fn render(arena: std.mem.Allocator, source: []const u8, r: Render) ![]u8 {
    const name = r.name;
    const vue = r.vue;
    const keys = [_][]const u8{ "@BUILD@", "@FRAMEWORK@", "@NAME@", "@DB@", "@FRONTEND@", "@COPYFRONTEND@", "@PUBLIC@" };
    const values = [_][]const u8{
        if (r.framework) |rel| try std.fmt.allocPrint(arena,
            \\# Build: docker build -f deploy/Dockerfile --build-context bazig={s} -t {s} .
            \\# The bazig context supplies the framework path dependency from build.zig.zon. Generate the
            \\# project with BAZIG_PACKAGE_URL and BAZIG_PACKAGE_HASH to build from a pinned package instead.
            \\
        , .{ rel, name }) else try std.fmt.allocPrint(arena, "# Build: docker build -f deploy/Dockerfile -t {s} .\n", .{name}),
        if (r.framework) |rel| try std.fmt.allocPrint(arena, "COPY --from=bazig . {s}\n", .{try std.fs.path.resolvePosix(arena, &.{ "/src", rel })}) else "",
        name,
        r.db,
        if (vue) "FROM node:22-bookworm-slim@sha256:bb1bfa8eeb0ecbb463fc52f1b689d147b73f53cc57ab6cf0d22eb27504e27070 AS frontend\nWORKDIR /src\nCOPY . .\nRUN npm ci && npm run build\n\n" else "",
        if (vue) "COPY --from=frontend /src/public/build public/build\n" else "",
        if (vue) "COPY --from=build /src/public /app/public\n" else "",
    };
    var out = try arena.dupe(u8, source);
    for (keys, values) |k, v| out = try std.mem.replaceOwned(u8, arena, out, k, v);
    return out;
}

test "render fills every placeholder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ @embedFile("templates/deploy/Caddyfile"), @embedFile("templates/deploy/nginx.conf"), @embedFile("templates/deploy/Dockerfile"), @embedFile("templates/deploy/app.service"), @embedFile("templates/deploy/app.env.example") }) |src| {
        for ([_]bool{ false, true }) |vue| for ([_]?[]const u8{ null, "../framework" }) |framework| {
            const out = try render(arena.allocator(), src, .{ .name = "shop", .db = "DB_DATABASE=x\n", .vue = vue, .framework = framework });
            const bare = try std.mem.replaceOwned(u8, arena.allocator(), out, "@sha256:", "");
            try std.testing.expect(std.mem.find(u8, bare, "@") == null);
        };
    }
    const dockerfile = @embedFile("templates/deploy/Dockerfile");
    var froms = std.mem.splitSequence(u8, dockerfile, "FROM ");
    _ = froms.next();
    while (froms.next()) |rest| try std.testing.expect(std.mem.find(u8, rest[0..std.mem.findScalar(u8, rest, '\n').?], "@sha256:") != null);
    try std.testing.expect(std.mem.find(u8, dockerfile, "sha256sum -c") != null);
    const vue = try render(arena.allocator(), dockerfile, .{ .name = "shop", .db = "", .vue = true });
    try std.testing.expect(std.mem.find(u8, vue, "npm run build") != null);
    try std.testing.expect(std.mem.find(u8, vue, "--build-context") == null and std.mem.find(u8, vue, "--from=bazig") == null);
    const local = try render(arena.allocator(), dockerfile, .{ .name = "shop", .db = "", .vue = false, .framework = "../framework" });
    try std.testing.expect(std.mem.startsWith(u8, local, "# Build: docker build -f deploy/Dockerfile --build-context bazig=../framework -t shop .\n"));
    try std.testing.expect(std.mem.find(u8, local, "COPY . .\nCOPY --from=bazig . /framework\nRUN zig build") != null);
    const nested = try render(arena.allocator(), dockerfile, .{ .name = "shop", .db = "", .vue = false, .framework = "../../vendor/bazig" });
    try std.testing.expect(std.mem.find(u8, nested, "COPY --from=bazig . /vendor/bazig\n") != null);
}
