const std = @import("std");
const bazig = @import("bazig");
const database = @import("database");
const routes = @import("routes.zig");
const App = routes.App;
const auth = @import("bazig_auth");
pub fn main(init: std.process.Init) !void {
    var env = try bazig.Config.loadEnv(init);
    defer env.deinit();
    var config = try bazig.Config.fromEnv(&env);
    config.access_log = bazig.RequestLog.stderr;
    // Rebind the development port after Linux enters TCP TIME_WAIT.
    config.reuse_address = @import("builtin").os.tag == .linux and
        std.mem.eql(u8, env.get("BAZIG_DEV_RELOAD") orelse "", "1");
    const source = try database.source(&env);

    var buffer: [1024]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &output.interface;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const roles = std.mem.eql(u8, env.get("AUTH_RBAC") orelse "false", "true");
    if (args.len >= 2 and !std.mem.eql(u8, args[1], "routes")) {
        if (args.len != 2) return error.InvalidCommand;
        const cmd = args[1];
        const action: @import("bazig_db").MigrateAction = if (std.mem.eql(u8, cmd, "migrate")) .up else if (std.mem.startsWith(u8, cmd, "migrate:")) std.meta.stringToEnum(@import("bazig_db").MigrateAction, cmd[8..]) orelse return error.InvalidCommand else return error.InvalidCommand;
        var raw = try database.open(init.gpa, init.io, source);
        defer raw.close();
        try database.migrate(raw.db(), init.gpa, roles, action, out);
        return out.flush();
    }
    var log: auth.LogNotifier = .{};
    var state: App = .{
        .pool = try database.Pool.init(init.gpa, init.io, source, .{ .size = config.workers }),
        .notifier = log.notifier(),
        .roles = roles,
        .secure = !std.mem.eql(u8, env.get("SESSION_SECURE_COOKIE") orelse "true", "false"),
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
        if (database.is_sqlite)
            std.debug.print("bazig: cannot open database {s}: {t}\n", .{ source, err })
        else
            std.debug.print("bazig: cannot open database: {t}\n", .{err});
        std.process.exit(1);
    });
    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    try out.print("http://{f}\n", .{server.address()});
    try out.flush();
    try bazig.shutdown.wait(init.io, .{ .stdin = !std.mem.eql(u8, env.get("APP_ENV") orelse "production", "production") });
}

test {
    _ = @import("tests.zig");
}
