//! Run only in a fresh test namespace, never in a user's default schema.
const std = @import("std");
const t = std.testing;
const db = @import("bazig_db");

pub fn run(comptime dialect: db.Dialect, comptime suite: []const u8, comptime exercise: fn (db.Conn) anyerror!void) !void {
    comptime {
        for (suite) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') @compileError("invalid suite");
    }
    const pg = dialect == .postgres;
    const driver = if (pg) @import("bazig_postgres") else @import("bazig_mysql");
    const prefix = if (pg) "BAZIG_TEST_POSTGRES_" else "BAZIG_TEST_MYSQL_";
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const raw = env.get(prefix ++ "URL") orelse return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = if (std.mem.find(u8, raw, "://") != null) try driver.Config.parseUrl(a, raw) else blk: {
        var c = driver.Config{ .sslmode = .disable };
        var parts = std.mem.splitScalar(u8, raw, ':');
        c.host = parts.first();
        if (parts.next()) |port| c.port = try std.fmt.parseInt(u16, port, 10);
        c.user = env.get(prefix ++ "USER") orelse c.user;
        c.password = env.get(prefix ++ "PWD") orelse "";
        c.database = env.get(prefix ++ "DB") orelse c.database;
        break :blk c;
    };
    if (!pg) cfg.database = "";
    var handle = try driver.Connection.connect(t.allocator, t.io, cfg);
    defer handle.close();
    const conn = handle.db();
    var random: [10]u8 = undefined;
    t.io.random(&random);
    const name = "bazig_test_" ++ suite ++ "_" ++ std.fmt.bytesToHex(random, .lower);
    const create = try std.fmt.allocPrint(a, if (pg) "CREATE SCHEMA {s}" else "CREATE DATABASE {s}", .{name});
    const drop = try std.fmt.allocPrint(a, if (pg) "DROP SCHEMA {s} CASCADE" else "DROP DATABASE {s}", .{name});
    const select = try std.fmt.allocPrint(a, if (pg) "SET search_path TO {s}" else "USE {s}", .{name});
    try conn.script(create);
    errdefer conn.script(drop) catch {};
    try conn.script(select);
    try exercise(conn);
    try conn.script(drop);
}
