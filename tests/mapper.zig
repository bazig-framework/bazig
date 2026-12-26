const std = @import("std");
const t = std.testing;
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const pg = @import("bazig_postgres");
const mysql = @import("bazig_mysql");

const Article = struct {
    id: i64 = 0,
    slug: []const u8,
    title: []const u8,
    summary: ?[]const u8 = null,
    rating: ?f64 = null,
    published: bool = false,

    pub const table = "articles";
};

fn buildArticles(s: *db.Schema) !void {
    try s.createTable("articles", &.{
        .id("id"),
        .string("slug", 80, .{ .unique = true }),
        .string("title", 200, .{}),
        .text("summary", .{ .nullable = true }),
        .float("rating", .{ .nullable = true }),
        .boolean("published", .{ .default = .{ .bool = false } }),
    });
}

fn dropArticles(s: *db.Schema) !void {
    try s.dropTableIfExists("articles");
}

fn exerciseCrud(conn: db.Conn, gpa: std.mem.Allocator) !void {
    var s = db.Schema.init(gpa);
    defer s.deinit();
    try dropArticles(&s);
    try buildArticles(&s);
    var ddl: std.Io.Writer.Allocating = .init(gpa);
    defer ddl.deinit();
    s.compile(conn.dialect, &ddl.writer) catch return error.OutOfMemory;
    try conn.script(ddl.written());

    const id1 = try db.insert(Article, conn, .{
        .slug = "hello-orm",
        .title = "Hello Data Mapper",
        .summary = "Plain structs",
        .rating = 4.5,
        .published = true,
    });
    const id2 = try db.insert(Article, conn, .{
        .slug = "draft-piece",
        .title = "Draft",
        .summary = null,
        .rating = null,
        .published = false,
    });
    try t.expect(id1 > 0 and id2 > id1);

    try t.expectError(error.Constraint, db.insert(Article, conn, .{
        .slug = "hello-orm",
        .title = "Dup",
    }));

    var found = (try db.find(Article, conn, gpa, id1)).?;
    defer found.deinit(gpa);
    try t.expectEqual(id1, found.value.id);
    try t.expectEqualStrings("hello-orm", found.value.slug);
    try t.expectEqualStrings("Plain structs", found.value.summary.?);
    try t.expectEqual(@as(f64, 4.5), found.value.rating.?);
    try t.expect(found.value.published);
    try t.expect((try db.find(Article, conn, gpa, 999999)) == null);

    var edited = found.value;
    edited.title = "Updated Title";
    edited.summary = null;
    try t.expect(try db.update(Article, conn, edited));
    var reloaded = (try db.find(Article, conn, gpa, id1)).?;
    defer reloaded.deinit(gpa);
    try t.expectEqualStrings("Updated Title", reloaded.value.title);
    try t.expect(reloaded.value.summary == null);

    var q = db.from(Article, gpa);
    defer q.deinit();
    try q.where(.published, .eq, true);
    try q.orderBy(.id, .desc);
    var list = try q.all(conn, gpa);
    defer list.deinit(gpa);
    try t.expectEqual(@as(usize, 1), list.items.len);
    try t.expectEqualStrings("Updated Title", list.items[0].title);

    var first = (try q.first(conn, gpa)).?;
    defer first.deinit(gpa);
    try t.expectEqual(id1, first.value.id);

    try t.expect(try db.delete(Article, conn, id2));
    try t.expect(!try db.delete(Article, conn, id2));
    try t.expect((try db.find(Article, conn, gpa, id2)) == null);

    try conn.ping();

    const Summary = struct { id: i64, slug: []const u8, title: []const u8 };
    const sql_ok = if (conn.dialect == .postgres)
        "SELECT id, slug, title FROM articles WHERE published = $1"
    else
        "SELECT id, slug, title FROM articles WHERE published = ?";
    var rows = try conn.all(Summary, gpa, sql_ok, .{true});
    defer rows.deinit(gpa);
    try t.expectEqual(@as(usize, 1), rows.items.len);
    try t.expectEqualStrings("hello-orm", rows.items[0].slug);
    try t.expectEqualStrings("Updated Title", rows.items[0].title);

    const sql_short = if (conn.dialect == .postgres)
        "SELECT id, slug FROM articles WHERE id = $1"
    else
        "SELECT id, slug FROM articles WHERE id = ?";
    try t.expectError(error.ColumnRange, conn.all(Summary, gpa, sql_short, .{-1}));
}

test "Data Mapper CRUD round-trip and OOM cleanup on SQLite" {
    const run = struct {
        fn f(gpa: std.mem.Allocator) !void {
            var raw = try sqlite.Connection.open(":memory:", .{});
            defer raw.close();
            try exerciseCrud(raw.db(), gpa);
        }
    }.f;
    try t.checkAllAllocationFailures(t.allocator, run, .{});
}

test "Data Mapper hydrates directly into a fixed request arena without individual frees" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    const conn = raw.db();
    var s = db.Schema.init(t.allocator);
    defer s.deinit();
    try buildArticles(&s);
    var ddl: std.Io.Writer.Allocating = .init(t.allocator);
    defer ddl.deinit();
    try s.compile(.sqlite, &ddl.writer);
    try conn.script(ddl.written());
    const id = try db.insert(Article, conn, .{ .slug = "arena", .title = "Scratch", .published = true });

    var scratch: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    const req_alloc = fba.allocator();
    const item = (try db.find(Article, conn, req_alloc, id)).?.value;
    try t.expectEqualStrings("Scratch", item.title);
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

test "Data Mapper CRUD runs identically on live PostgreSQL and MySQL" {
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
        try conn.db().script("DROP SCHEMA IF EXISTS bazig_test_mapper CASCADE; CREATE SCHEMA bazig_test_mapper; SET search_path TO bazig_test_mapper;");
        defer conn.db().script("DROP SCHEMA IF EXISTS bazig_test_mapper CASCADE;") catch {};
        try exerciseCrud(conn.db(), t.allocator);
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
            const dbname = try t.allocator.dupe(u8, "bazig_test_mapper");
            break :blk mysql.Config{ .host = host, .port = port, .user = user, .password = pwd, .database = dbname, .sslmode = .disable };
        };
        defer cfg.deinit(t.allocator);
        {
            var admin_cfg = cfg;
            admin_cfg.database = "";
            var admin = try mysql.Connection.connect(t.allocator, t.io, admin_cfg);
            defer admin.close();
            try admin.db().script("CREATE DATABASE IF NOT EXISTS `bazig_test_mapper`;");
        }
        var conn = try mysql.Connection.connect(t.allocator, t.io, cfg);
        defer conn.close();
        try conn.db().script("USE `bazig_test_mapper`;");
        defer conn.db().script("DROP DATABASE IF EXISTS `bazig_test_mapper`;") catch {};
        try exerciseCrud(conn.db(), t.allocator);
    }
}
