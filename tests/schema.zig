const std = @import("std");
const t = std.testing;
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const pg = @import("bazig_postgres");
const mysql = @import("bazig_mysql");

fn buildDemoSchema(s: *db.Schema) !void {
    try s.createTable("authors", &.{
        .id("id"),
        .string("name", 120, .{ .unique = true }),
        .boolean("active", .{ .default = .{ .bool = true } }),
    });
    try s.createTable("posts", &.{
        .id("id"),
        .bigInt("author_id", .{ .nullable = true, .references = .{ .table = "authors", .column = "id", .on_delete = .set_null } }),
        .string("slug", 80, .{ .unique = true }),
        .text("body", .{}),
        .float("rating", .{ .nullable = true }),
        .blob("raw", .{ .nullable = true }),
        .timestamp("created_at", .{}),
    });
    try s.createIndex("idx_posts_created", "posts", &.{"created_at"}, false);
}

fn dropDemoSchema(s: *db.Schema) !void {
    try s.dropIndex("idx_posts_created", "posts");
    try s.dropTableIfExists("posts");
    try s.dropTableIfExists("authors");
}

test "schema builder emits exact dialect DDL for sqlite, postgres and mysql" {
    var s = db.Schema.init(t.allocator);
    defer s.deinit();
    try buildDemoSchema(&s);

    var sq: std.Io.Writer.Allocating = .init(t.allocator);
    defer sq.deinit();
    try s.compile(.sqlite, &sq.writer);
    try t.expect(std.mem.find(u8, sq.written(), "\"id\" INTEGER PRIMARY KEY AUTOINCREMENT") != null);
    try t.expect(std.mem.find(u8, sq.written(), "\"active\" INTEGER NOT NULL DEFAULT 1") != null);
    try t.expect(std.mem.find(u8, sq.written(), "FOREIGN KEY (\"author_id\") REFERENCES \"authors\"(\"id\") ON DELETE SET NULL") != null);

    var pg_sql: std.Io.Writer.Allocating = .init(t.allocator);
    defer pg_sql.deinit();
    try s.compile(.postgres, &pg_sql.writer);
    try t.expect(std.mem.find(u8, pg_sql.written(), "\"id\" BIGSERIAL PRIMARY KEY") != null);
    try t.expect(std.mem.find(u8, pg_sql.written(), "\"active\" BOOLEAN NOT NULL DEFAULT TRUE") != null);
    try t.expect(std.mem.find(u8, pg_sql.written(), "\"raw\" BYTEA") != null);

    var my_sql: std.Io.Writer.Allocating = .init(t.allocator);
    defer my_sql.deinit();
    try s.compile(.mysql, &my_sql.writer);
    try t.expect(std.mem.find(u8, my_sql.written(), "`id` BIGINT AUTO_INCREMENT PRIMARY KEY") != null);
    try t.expect(std.mem.find(u8, my_sql.written(), "`active` TINYINT(1) NOT NULL DEFAULT 1") != null);
    try t.expect(std.mem.find(u8, my_sql.written(), "`slug` VARCHAR(80) NOT NULL UNIQUE") != null);

    var d = db.Schema.init(t.allocator);
    defer d.deinit();
    try dropDemoSchema(&d);
    var my_drop: std.Io.Writer.Allocating = .init(t.allocator);
    defer my_drop.deinit();
    try d.compile(.mysql, &my_drop.writer);
    try t.expect(std.mem.find(u8, my_drop.written(), "DROP INDEX `idx_posts_created` ON `posts`;") != null);
}

const demo_migrations = [_]db.Migration{
    .{
        .id = "0001_demo_schema",
        .kind = .{ .schema = .{ .up = buildDemoSchema, .down = dropDemoSchema } },
    },
    .{
        .id = "0002_extra_sql",
        .kind = .{ .sql = .{
            .up = "CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT NOT NULL);",
            .down = "DROP TABLE notes;",
        } },
    },
};

test "search column helper emits a stored generated tsvector and GIN index on PostgreSQL only" {
    var s = db.Schema.init(t.allocator);
    defer s.deinit();
    try s.createTable("docs", &.{
        .id("id"),
        .text("title", .{}),
        .text("body", .{ .nullable = true }),
    });
    try s.addSearchColumn("docs", "search", .{ .config = .french, .fields = &.{
        .{ .name = "title", .weight = .a },
        .{ .name = "body", .weight = .c },
    } });

    var pg_sql: std.Io.Writer.Allocating = .init(t.allocator);
    defer pg_sql.deinit();
    try s.compile(.postgres, &pg_sql.writer);
    try t.expect(std.mem.find(u8, pg_sql.written(), "ALTER TABLE \"docs\" ADD COLUMN \"search\" tsvector GENERATED ALWAYS AS (" ++
        "setweight(to_tsvector('french', coalesce(\"title\", '')), 'A') || " ++
        "setweight(to_tsvector('french', coalesce(\"body\", '')), 'C')) STORED;\n") != null);
    try t.expect(std.mem.find(u8, pg_sql.written(), "CREATE INDEX \"docs_search_gin\" ON \"docs\" USING GIN (\"search\");\n") != null);

    var sq: std.Io.Writer.Allocating = .init(t.allocator);
    defer sq.deinit();
    try t.expectError(error.Unsupported, s.compile(.sqlite, &sq.writer));
    var my: std.Io.Writer.Allocating = .init(t.allocator);
    defer my.deinit();
    try t.expectError(error.Unsupported, s.compile(.mysql, &my.writer));

    var empty = db.Schema.init(t.allocator);
    defer empty.deinit();
    try t.expectError(error.InvalidSearchColumn, empty.addSearchColumn("docs", "search", .{ .fields = &.{} }));

    var other = db.Schema.init(t.allocator);
    defer other.deinit();
    try other.addSearchColumn("docs", "search", .{ .config = .french, .fields = &.{
        .{ .name = "title", .weight = .b },
        .{ .name = "body", .weight = .c },
    } });
    var h1 = std.crypto.hash.sha2.Sha256.init(.{});
    s.hash(&h1);
    var h2 = std.crypto.hash.sha2.Sha256.init(.{});
    other.hash(&h2);
    try t.expect(!std.mem.eql(u8, &h1.finalResult(), &h2.finalResult()));
}

fn searchColumnAllocCycle(gpa: std.mem.Allocator) !void {
    var s = db.Schema.init(gpa);
    defer s.deinit();
    try s.addSearchColumn("docs", "search", .{ .config = .french, .fields = &.{
        .{ .name = "title", .weight = .a },
        .{ .name = "body", .weight = .c },
    } });
    var buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try s.compile(.postgres, &out);
}

test "search column helper cleans up on allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, searchColumnAllocCycle, .{});
}

test "unified migrations run mixed schema and SQL scripts with drift checks on SQLite" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    const conn = raw.db();

    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try db.migrate(conn, t.allocator, &demo_migrations, .up, &out);
    try t.expectEqualStrings("Applied 2 migrations\n", out.buffered());

    var out2: std.Io.Writer = .fixed(&buf);
    try db.migrate(conn, t.allocator, &demo_migrations, .up, &out2);
    try t.expectEqualStrings("Applied 0 migrations\n", out2.buffered());

    var out3: std.Io.Writer = .fixed(&buf);
    try db.migrate(conn, t.allocator, &demo_migrations, .rollback, &out3);
    try t.expectEqualStrings("Rolled back 0002_extra_sql\n", out3.buffered());
    var st: std.Io.Writer = .fixed(&buf);
    try db.migrate(conn, t.allocator, &demo_migrations, .status, &st);
    try t.expectEqualStrings("applied\t0001_demo_schema\npending\t0002_extra_sql\n", st.buffered());

    const drifted = [_]db.Migration{
        .{
            .id = "0001_demo_schema",
            .kind = .{ .schema = .{ .up = dropDemoSchema, .down = dropDemoSchema } },
        },
        demo_migrations[1],
    };
    var out4: std.Io.Writer = .fixed(&buf);
    try t.expectError(error.MigrationDrift, db.migrate(conn, t.allocator, &drifted, .up, &out4));

    var out5: std.Io.Writer = .fixed(&buf);
    try db.migrate(conn, t.allocator, &demo_migrations, .fresh, &out5);
    try t.expect(std.mem.find(u8, out5.buffered(), "Applied 2 migrations\n") != null);
}

fn frameworkUp(s: *db.Schema) !void {
    try s.createTable("inbox", &.{.id("id")});
}
fn frameworkDown(s: *db.Schema) !void {
    try s.dropTable("inbox");
}
fn appUp(s: *db.Schema) !void {
    try s.createTable("notes", &.{.id("id")});
}
fn appDown(s: *db.Schema) !void {
    try s.dropTable("notes");
}
fn addedUp(s: *db.Schema) !void {
    try s.addColumn("inbox", .string("delivery", 64, .{ .nullable = true }));
}
fn addedDown(s: *db.Schema) !void {
    try s.dropColumn("inbox", "delivery");
}

fn insertedExercise(conn: db.Conn) !void {
    const framework: db.Migration = .{ .id = "0004_framework", .kind = .{ .schema = .{ .up = frameworkUp, .down = frameworkDown } } };
    const added: db.Migration = .{ .id = "0006_framework", .kind = .{ .schema = .{ .up = addedUp, .down = addedDown } } };
    const app: db.Migration = .{ .id = "0100_app", .kind = .{ .schema = .{ .up = appUp, .down = appDown } } };
    const before = [_]db.Migration{ framework, app };
    const after = [_]db.Migration{ framework, added, app };
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try db.migrate(conn, t.allocator, &before, .up, &out);
    try conn.exec("INSERT INTO notes (id) VALUES (1)", &.{});
    try conn.exec("UPDATE bazig_migrations SET applied_at='2020-01-01 00:00:00'", &.{});

    out = .fixed(&buf);
    try db.migrate(conn, t.allocator, &after, .status, &out);
    try db.migrate(conn, t.allocator, &after, .up, &out);
    try db.migrate(conn, t.allocator, &after, .up, &out);
    try t.expectEqualStrings("applied\t0004_framework\npending\t0006_framework\napplied\t0100_app\nApplied 1 migrations\nApplied 0 migrations\n", out.buffered());
    try conn.exec("INSERT INTO inbox (delivery) VALUES ('a')", &.{});
    try t.expectError(error.MigrationDrift, db.migrate(conn, t.allocator, &before, .up, &out));
    try t.expectError(error.MigrationDrift, db.migrate(conn, t.allocator, &.{ added, app }, .up, &out));

    // The newest change goes first, and the application's rows survive.
    out = .fixed(&buf);
    try db.migrate(conn, t.allocator, &after, .rollback, &out);
    try conn.exec("UPDATE notes SET id=2 WHERE id=1", &.{});
    try t.expectEqual(1, conn.changes());
    try db.migrate(conn, t.allocator, &after, .up, &out);
    try db.migrate(conn, t.allocator, &after, .reset, &out);
    try db.migrate(conn, t.allocator, &after, .rollback, &out);
    try t.expectEqualStrings("Rolled back 0006_framework\nApplied 1 migrations\nReset 3 migrations\nNothing to roll back\n", out.buffered());
    // A new database applies the same list in ID order.
    try db.migrate(conn, t.allocator, &after, .up, &out);
    try db.migrate(conn, t.allocator, &after, .reset, &out);
}

test "a migration added before applied ones runs on SQLite" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try insertedExercise(raw.db());
}
test "a migration added before applied ones runs on PostgreSQL" {
    try @import("live_db.zig").run(.postgres, "migrations", insertedExercise);
}
test "a migration added before applied ones runs on MySQL" {
    try @import("live_db.zig").run(.mysql, "migrations", insertedExercise);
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

const portable_migrations = [_]db.Migration{
    .{
        .id = "0001_demo_schema",
        .kind = .{ .schema = .{ .up = buildDemoSchema, .down = dropDemoSchema } },
    },
};

test "schema migrations run cleanly on live PostgreSQL and MySQL" {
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
        try conn.db().script("DROP SCHEMA IF EXISTS bazig_test_schema CASCADE; CREATE SCHEMA bazig_test_schema; SET search_path TO bazig_test_schema;");
        defer conn.db().script("DROP SCHEMA IF EXISTS bazig_test_schema CASCADE;") catch {};
        var buf: [512]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        try db.migrate(conn.db(), t.allocator, &portable_migrations, .fresh, &out);
        try t.expect(std.mem.find(u8, out.buffered(), "Applied 1 migrations\n") != null);
        var rb: std.Io.Writer = .fixed(&buf);
        try db.migrate(conn.db(), t.allocator, &portable_migrations, .reset, &rb);
        try t.expectEqualStrings("Reset 1 migrations\n", rb.buffered());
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
            const dbname = try t.allocator.dupe(u8, "bazig_test_schema");
            break :blk mysql.Config{ .host = host, .port = port, .user = user, .password = pwd, .database = dbname, .sslmode = .disable };
        };
        defer cfg.deinit(t.allocator);
        {
            var admin_cfg = cfg;
            admin_cfg.database = "";
            var admin = try mysql.Connection.connect(t.allocator, t.io, admin_cfg);
            defer admin.close();
            try admin.db().script("CREATE DATABASE IF NOT EXISTS `bazig_test_schema`;");
        }
        var conn = try mysql.Connection.connect(t.allocator, t.io, cfg);
        defer conn.close();
        try conn.db().script("USE `bazig_test_schema`;");
        defer conn.db().script("DROP DATABASE IF EXISTS `bazig_test_schema`;") catch {};
        var buf: [512]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        try db.migrate(conn.db(), t.allocator, &portable_migrations, .fresh, &out);
        try t.expect(std.mem.find(u8, out.buffered(), "Applied 1 migrations\n") != null);
        var rb: std.Io.Writer = .fixed(&buf);
        try db.migrate(conn.db(), t.allocator, &portable_migrations, .reset, &rb);
        try t.expectEqualStrings("Reset 1 migrations\n", rb.buffered());
    }
}
