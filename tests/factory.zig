const std = @import("std");
const t = std.testing;
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const pg = @import("bazig_postgres");
const mysql = @import("bazig_mysql");

const User = struct {
    id: i64 = 0,
    username: []const u8,
    bio: ?[]const u8 = null,
    active: bool = true,
    pub const table = "users";
};

fn defaultUser(alloc: std.mem.Allocator, seq: u64) std.mem.Allocator.Error!User {
    const username = try std.fmt.allocPrint(alloc, "user_{d}", .{seq});
    errdefer alloc.free(username);
    const bio = try std.fmt.allocPrint(alloc, "Bio #{d}", .{seq});
    return .{ .username = username, .bio = bio, .active = true };
}

const UserFactory = db.Factory(User, defaultUser);

fn setupUsers(conn: db.Conn, gpa: std.mem.Allocator) !void {
    var s = db.Schema.init(gpa);
    defer s.deinit();
    try s.dropTableIfExists("users");
    try s.createTable("users", &.{
        .id("id"),
        .string("username", 80, .{ .unique = true }),
        .text("bio", .{ .nullable = true }),
        .boolean("active", .{ .default = .{ .bool = true } }),
    });
    var ddl: std.Io.Writer.Allocating = .init(gpa);
    defer ddl.deinit();
    try s.compile(conn.dialect, &ddl.writer);
    try conn.script(ddl.written());
}

fn exerciseSandboxAndFactory(conn: db.Conn, gpa: std.mem.Allocator) !void {
    try setupUsers(conn, gpa);

    // Everything inside the Sandbox—including committed inner transactions—rolls back on deinit.
    {
        var sb = try db.testing.Sandbox.begin(conn);
        defer sb.deinit();
        const sc = sb.conn();

        var users = UserFactory.init();
        var made = try users.make(gpa, .{ .bio = @as(?[]const u8, null) });
        defer made.deinit(gpa);
        try t.expectEqualStrings("user_1", made.value.username);
        try t.expect(made.value.bio == null);

        var created = try users.create(sc, gpa, .{ .username = "alice", .active = false });
        defer created.deinit(gpa);
        try t.expect(created.value.id > 0);
        try t.expectEqualStrings("alice", created.value.username);
        try t.expect(!created.value.active);

        {
            var tx = try sc.begin();
            defer tx.deinit();
            try t.expect(sc.inTransaction());
            var batch = try users.createMany(sc, gpa, 3, .{});
            defer batch.deinit(gpa);
            try t.expectEqual(@as(usize, 3), batch.items.len);
            try t.expectEqualStrings("user_3", batch.items[0].username);
            try t.expectEqualStrings("user_5", batch.items[2].username);
            try tx.commit();
        }

        {
            var tx = try sc.begin();
            defer tx.deinit();
            var doomed = try users.create(sc, gpa, .{ .username = "doomed" });
            doomed.deinit(gpa);
        }

        var q = db.from(User, gpa);
        defer q.deinit();
        try t.expectEqual(@as(i64, 4), try q.count(sc));
    }

    var after = db.from(User, gpa);
    defer after.deinit();
    try t.expectEqual(@as(i64, 0), try after.count(conn));
}

test "Sandbox rolls back committed nested transactions and Factory is deterministic on SQLite" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try exerciseSandboxAndFactory(raw.db(), t.allocator);
}

fn factoryOom(gpa: std.mem.Allocator) !void {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try raw.db().script("CREATE TABLE users(id INTEGER PRIMARY KEY AUTOINCREMENT, username TEXT UNIQUE NOT NULL, bio TEXT, active INTEGER NOT NULL);");
    var sb = try db.testing.Sandbox.begin(raw.db());
    defer sb.deinit();
    var f = UserFactory.init();
    var one = try f.create(sb.conn(), gpa, .{ .username = "custom" });
    defer one.deinit(gpa);
    var many = try f.createMany(sb.conn(), gpa, 2, .{});
    defer many.deinit(gpa);
}

test "Factory and Sandbox clean up cleanly on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, factoryOom, .{});
}

fn loadTestEnv(gpa: std.mem.Allocator) !std.process.Environ.Map {
    const bazig = @import("bazig");
    var base = try t.environ.createMap(gpa);
    defer base.deinit();
    for ([_][]const u8{ ".env", "../.env" }) |path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(t.io, path, gpa, .limited(65536)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer gpa.free(bytes);
        return bazig.Config.mergeDotEnv(gpa, &base, bytes);
    }
    return base.clone(gpa);
}

test "Sandbox and Factory isolate tests on live PostgreSQL and MySQL" {
    var env = try loadTestEnv(t.allocator);
    defer env.deinit();

    if (env.get("BAZIG_TEST_POSTGRES_URL")) |raw_url| {
        var cfg = if (std.mem.startsWith(u8, raw_url, "postgres"))
            try pg.Config.parseUrl(t.allocator, raw_url)
        else blk: {
            var parts = std.mem.splitScalar(u8, raw_url, ':');
            const host = try t.allocator.dupe(u8, parts.first());
            errdefer t.allocator.free(host);
            const port: u16 = if (parts.next()) |p| try std.fmt.parseInt(u16, p, 10) else 5432;
            const user = try t.allocator.dupe(u8, env.get("BAZIG_TEST_POSTGRES_USER") orelse "postgres");
            errdefer t.allocator.free(user);
            const pwd = try t.allocator.dupe(u8, env.get("BAZIG_TEST_POSTGRES_PWD") orelse "");
            errdefer t.allocator.free(pwd);
            const dbname = try t.allocator.dupe(u8, env.get("BAZIG_TEST_POSTGRES_DB") orelse "postgres");
            break :blk pg.Config{ .host = host, .port = port, .user = user, .password = pwd, .database = dbname, .sslmode = .disable };
        };
        defer cfg.deinit(t.allocator);
        var conn = try pg.Connection.connect(t.allocator, t.io, cfg);
        defer conn.close();
        try conn.db().script("DROP SCHEMA IF EXISTS bazig_test_factory CASCADE; CREATE SCHEMA bazig_test_factory; SET search_path TO bazig_test_factory;");
        defer conn.db().script("DROP SCHEMA IF EXISTS bazig_test_factory CASCADE;") catch {};
        try exerciseSandboxAndFactory(conn.db(), t.allocator);
    }

    if (env.get("BAZIG_TEST_MYSQL_URL")) |raw_url| {
        var cfg = if (std.mem.startsWith(u8, raw_url, "mysql"))
            try mysql.Config.parseUrl(t.allocator, raw_url)
        else blk: {
            var parts = std.mem.splitScalar(u8, raw_url, ':');
            const host = try t.allocator.dupe(u8, parts.first());
            errdefer t.allocator.free(host);
            const port: u16 = if (parts.next()) |p| try std.fmt.parseInt(u16, p, 10) else 3306;
            const user = try t.allocator.dupe(u8, env.get("BAZIG_TEST_MYSQL_USER") orelse "root");
            errdefer t.allocator.free(user);
            const pwd = try t.allocator.dupe(u8, env.get("BAZIG_TEST_MYSQL_PWD") orelse "");
            errdefer t.allocator.free(pwd);
            const dbname = try t.allocator.dupe(u8, "bazig_test_factory");
            break :blk mysql.Config{ .host = host, .port = port, .user = user, .password = pwd, .database = dbname, .sslmode = .disable };
        };
        defer cfg.deinit(t.allocator);
        {
            var admin_cfg = cfg;
            admin_cfg.database = "";
            var admin = try mysql.Connection.connect(t.allocator, t.io, admin_cfg);
            defer admin.close();
            try admin.db().script("CREATE DATABASE IF NOT EXISTS `bazig_test_factory`;");
        }
        var conn = try mysql.Connection.connect(t.allocator, t.io, cfg);
        defer conn.close();
        try conn.db().script("USE `bazig_test_factory`;");
        defer conn.db().script("DROP DATABASE IF EXISTS `bazig_test_factory`;") catch {};
        try exerciseSandboxAndFactory(conn.db(), t.allocator);
    }
}
