const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_sqlite");
const database = @import("database");
const routes = @import("routes.zig");
const App = @import("app.zig").App;

pub fn main(init: std.process.Init) !void {
    var env = try bazig.Config.loadEnv(init);
    defer env.deinit();
    var config = try bazig.Config.fromEnv(&env);
    config.access_log = bazig.RequestLog.stderr;
    // Rebind the development port after Linux enters TCP TIME_WAIT.
    config.reuse_address = @import("builtin").os.tag == .linux and
        std.mem.eql(u8, env.get("BAZIG_DEV_RELOAD") orelse "", "1");
    const path = env.get("DB_DATABASE") orelse "storage/app.sqlite";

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

    var state: App = .{
        .pool = try db.Pool.init(init.gpa, init.io, path, .{ .size = config.workers }),
        .browser = .{ .gpa = init.gpa, .secure = std.mem.eql(u8, env.get("SESSION_SECURE_COOKIE") orelse "false", "true") },
    };
    defer state.pool.deinit();
    var app = try bazig.Application.init(init.gpa, config);
    defer app.deinit();
    try app.provide(&state);
    try routes.register(&app);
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
    try bazig.shutdown.wait(init.io, .{ .stdin = !std.mem.eql(u8, env.get("APP_ENV") orelse "production", "production") });
}

test {
    _ = routes;
}
