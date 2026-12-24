const std = @import("std");
const bazig = @import("bazig");
const svc = @import("bazig_services");
const App = @import("../app.zig").App;

pub fn live(ctx: *bazig.Context) !void {
    try svc.health.live(ctx);
}

pub fn ready(ctx: *bazig.Context) !void {
    var probe: Database = .{ .app = try ctx.service(App) };
    const checks = [_]svc.health.Check{.of("database", Database, &probe, .{})};
    var outcomes: [checks.len]svc.health.Outcome = undefined;
    try svc.health.respond(ctx, try svc.health.run(ctx.io, .system(ctx.io), &checks, &outcomes), .status);
}

const Database = struct {
    app: *App,
    pub fn health(d: *Database, _: std.Io, _: *std.Io.Writer) !svc.health.State {
        const conn = try d.app.pool.acquire();
        defer d.app.pool.release(conn);
        var rows = try conn.query("SELECT 1", &.{});
        defer rows.deinit();
        return if (try rows.next()) .ok else .down;
    }
};
