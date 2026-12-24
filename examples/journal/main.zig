const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_sqlite");
const database = @import("database.zig");
const routes = @import("routes.zig");
const App = @import("app.zig").App;

pub fn main(init: std.process.Init) !void {
    var env = try bazig.Config.loadEnv(init);
    defer env.deinit();
    var config = App.config(try bazig.Config.fromEnv(&env));
    config.access_log = bazig.RequestLog.stderr;
    const path = env.get("DB_DATABASE") orelse "storage/journal.sqlite";
    const media_path = env.get("MEDIA_DIR") orelse "storage/media";
    const production = std.mem.eql(u8, env.get("APP_ENV") orelse "production", "production");

    var buffer: [1024]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &output.interface;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len >= 2 and !std.mem.eql(u8, args[1], "routes")) {
        var input_buffer: [512]u8 = undefined;
        var input = std.Io.File.stdin().readerStreaming(init.io, &input_buffer);
        db.commands.run(.{
            .io = init.io,
            .gpa = init.gpa,
            .path = path,
            .migrations = &database.migrations,
            .seeders = &database.seeders,
        }, args[1..], out, &input.interface) catch {
            out.flush() catch {};
            std.process.exit(1);
        };
        return out.flush();
    }

    try std.Io.Dir.cwd().createDirPath(init.io, media_path);
    const media_dir = try std.Io.Dir.cwd().openDir(init.io, media_path, .{});
    defer media_dir.close(init.io);
    var state: App = .{
        .pool = try db.Pool.init(init.gpa, init.io, path, .{ .size = config.workers }),
        .browser = .{ .gpa = init.gpa, .secure = std.mem.eql(u8, env.get("SESSION_SECURE_COOKIE") orelse "false", "true") },
        .media_dir = media_dir,
        .assets = undefined,
    };
    errdefer state.pool.deinit();
    try state.assets.init(init.gpa, init.io, config, env.get("JOURNAL_ASSETS_DIR"), env.get("BAZIG_VITE_URL"));
    defer state.assets.deinit();
    defer state.pool.deinit();
    var app = try bazig.Application.init(init.gpa, config);
    defer app.deinit();
    try app.provide(&state);
    try routes.register(&app, &state, media_path);
    app.finalize();
    if (args.len == 2) {
        try app.writeRoutes(out);
        return out.flush();
    }

    state.pool.release(state.pool.acquire() catch |err| {
        std.debug.print("bazig: cannot open database {s}: {t}\n", .{ path, err });
        std.process.exit(1);
    });
    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    try out.print("http://{f}\n", .{server.address()});
    try out.flush();
    try bazig.shutdown.wait(init.io, .{ .stdin = !production });
}

test {
    _ = @import("tests.zig");
    _ = @import("slug.zig");
    _ = @import("editor_tests.zig");
    _ = @import("media_tests.zig");
}
