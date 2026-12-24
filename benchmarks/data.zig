const std = @import("std");
const builtin = @import("builtin");
const bazig = @import("bazig");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const pg = @import("bazig_postgres");
const mysql = @import("bazig_mysql");

const Author = struct {
    id: i64 = 0,
    name: []const u8,
    pub const table = "authors";
};

const Post = struct {
    id: i64 = 0,
    author_id: i64,
    title: []const u8,
    pub const table = "posts";
    pub const relations = .{
        .author = db.belongsTo(Author, .author_id),
    };
};

const EngineReport = struct {
    engine: []const u8,
    iterations: usize,
    raw_us: u64,
    mapper_batched_us: u64,
    n_plus_one_us: u64,
};

fn setup(conn: db.Conn, gpa: std.mem.Allocator) !void {
    var s = db.Schema.init(gpa);
    defer s.deinit();
    try s.dropTableIfExists("posts");
    try s.dropTableIfExists("authors");
    try s.createTable("authors", &.{ .id("id"), .string("name", 80, .{}) });
    try s.createTable("posts", &.{ .id("id"), .bigInt("author_id", .{}), .string("title", 120, .{}) });
    var ddl: std.Io.Writer.Allocating = .init(gpa);
    defer ddl.deinit();
    try s.compile(conn.dialect, &ddl.writer);
    try conn.script(ddl.written());

    var tx = try conn.begin();
    defer tx.deinit();
    var author_ids: [20]i64 = undefined;
    for (0..20) |i| {
        var name_buf: [32]u8 = undefined;
        author_ids[i] = try db.insert(Author, conn, .{ .name = try std.fmt.bufPrint(&name_buf, "Author {d}", .{i}) });
    }
    for (0..100) |i| {
        var title_buf: [64]u8 = undefined;
        _ = try db.insert(Post, conn, .{
            .author_id = author_ids[i % 20],
            .title = try std.fmt.bufPrint(&title_buf, "Article number {d}", .{i}),
        });
    }
    try tx.commit();
}

fn measureEngine(io: std.Io, gpa: std.mem.Allocator, conn: db.Conn, name: []const u8, iterations: usize) !EngineReport {
    try setup(conn, gpa);
    var scratch: [256 * 1024]u8 = undefined;

    var checksum: usize = 0;
    const raw_start = std.Io.Timestamp.now(io, .awake);
    for (0..iterations) |_| {
        var rows = try conn.query(
            "SELECT p.id, p.title, a.name FROM posts p INNER JOIN authors a ON a.id = p.author_id ORDER BY p.id LIMIT 20",
            &.{},
        );
        defer rows.deinit();
        while (try rows.next()) checksum +%= (try rows.text(1)).len + (try rows.text(2)).len;
    }
    const raw_ns = raw_start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();

    const map_start = std.Io.Timestamp.now(io, .awake);
    for (0..iterations) |_| {
        var fba = std.heap.FixedBufferAllocator.init(&scratch);
        const arena = fba.allocator();
        var q = db.from(Post, arena);
        try q.orderBy(.id, .asc);
        q.limit(20);
        const posts = try q.all(conn, arena);
        const authors = try db.load(conn, arena, posts.items, .author);
        for (posts.items) |p| checksum +%= p.title.len + authors.get(p).?.name.len;
    }
    const map_ns = map_start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();

    const n1_start = std.Io.Timestamp.now(io, .awake);
    for (0..iterations) |_| {
        var fba = std.heap.FixedBufferAllocator.init(&scratch);
        const arena = fba.allocator();
        var q = db.from(Post, arena);
        try q.orderBy(.id, .asc);
        q.limit(20);
        const posts = try q.all(conn, arena);
        for (posts.items) |p| {
            const author = (try db.find(Author, conn, arena, p.author_id)).?.value;
            checksum +%= p.title.len + author.name.len;
        }
    }
    const n1_ns = n1_start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
    std.mem.doNotOptimizeAway(&checksum);

    return .{
        .engine = name,
        .iterations = iterations,
        .raw_us = @intCast(@divTrunc(@max(0, raw_ns), @as(i128, @intCast(iterations)) * 1000)),
        .mapper_batched_us = @intCast(@divTrunc(@max(0, map_ns), @as(i128, @intCast(iterations)) * 1000)),
        .n_plus_one_us = @intCast(@divTrunc(@max(0, n1_ns), @as(i128, @intCast(iterations)) * 1000)),
    };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var reports: std.ArrayList(EngineReport) = .empty;
    defer reports.deinit(gpa);

    {
        var raw = try sqlite.Connection.open(":memory:", .{});
        defer raw.close();
        try reports.append(gpa, try measureEngine(io, gpa, raw.db(), "sqlite", 200));
    }

    var env = blk: {
        for ([_][]const u8{ ".env", "../.env" }) |path| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(65536)) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer gpa.free(bytes);
            break :blk try bazig.Config.mergeDotEnv(gpa, init.environ_map, bytes);
        }
        break :blk try init.environ_map.clone(gpa);
    };
    defer env.deinit();

    if (env.get("BAZIG_TEST_POSTGRES_URL")) |raw_url| {
        var cfg = if (std.mem.startsWith(u8, raw_url, "postgres"))
            try pg.Config.parseUrl(gpa, raw_url)
        else blk: {
            var parts = std.mem.splitScalar(u8, raw_url, ':');
            const host = try gpa.dupe(u8, parts.first());
            errdefer gpa.free(host);
            const port: u16 = if (parts.next()) |p| try std.fmt.parseInt(u16, p, 10) else 5432;
            const user = try gpa.dupe(u8, env.get("BAZIG_TEST_POSTGRES_USER") orelse "postgres");
            errdefer gpa.free(user);
            const pwd = try gpa.dupe(u8, env.get("BAZIG_TEST_POSTGRES_PWD") orelse "");
            errdefer gpa.free(pwd);
            const dbname = try gpa.dupe(u8, env.get("BAZIG_TEST_POSTGRES_DB") orelse "postgres");
            break :blk pg.Config{ .host = host, .port = port, .user = user, .password = pwd, .database = dbname, .sslmode = .disable };
        };
        defer cfg.deinit(gpa);
        var conn = try pg.Connection.connect(gpa, io, cfg);
        defer conn.close();
        try conn.db().script("DROP SCHEMA IF EXISTS bazig_bench CASCADE; CREATE SCHEMA bazig_bench; SET search_path TO bazig_bench;");
        defer conn.db().script("DROP SCHEMA IF EXISTS bazig_bench CASCADE;") catch {};
        try reports.append(gpa, try measureEngine(io, gpa, conn.db(), "postgres", 50));
    }

    if (env.get("BAZIG_TEST_MYSQL_URL")) |raw_url| {
        var cfg = if (std.mem.startsWith(u8, raw_url, "mysql"))
            try mysql.Config.parseUrl(gpa, raw_url)
        else blk: {
            var parts = std.mem.splitScalar(u8, raw_url, ':');
            const host = try gpa.dupe(u8, parts.first());
            errdefer gpa.free(host);
            const port: u16 = if (parts.next()) |p| try std.fmt.parseInt(u16, p, 10) else 3306;
            const user = try gpa.dupe(u8, env.get("BAZIG_TEST_MYSQL_USER") orelse "root");
            errdefer gpa.free(user);
            const pwd = try gpa.dupe(u8, env.get("BAZIG_TEST_MYSQL_PWD") orelse "");
            errdefer gpa.free(pwd);
            const dbname = try gpa.dupe(u8, "bazig_bench");
            break :blk mysql.Config{ .host = host, .port = port, .user = user, .password = pwd, .database = dbname, .sslmode = .disable };
        };
        defer cfg.deinit(gpa);
        {
            var admin_cfg = cfg;
            admin_cfg.database = "";
            var admin = try mysql.Connection.connect(gpa, io, admin_cfg);
            defer admin.close();
            try admin.db().script("CREATE DATABASE IF NOT EXISTS `bazig_bench`;");
        }
        var conn = try mysql.Connection.connect(gpa, io, cfg);
        defer conn.close();
        try conn.db().script("USE `bazig_bench`;");
        defer conn.db().script("DROP DATABASE IF EXISTS `bazig_bench`;") catch {};
        try reports.append(gpa, try measureEngine(io, gpa, conn.db(), "mysql", 50));
    }

    var buf: [2048]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buf);
    try std.json.Stringify.value(.{
        .workload = "data.mapper_vs_raw_20_posts",
        .bazig = bazig.version,
        .zig = builtin.zig_version_string,
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .mode = @tagName(builtin.mode),
        .engines = reports.items,
    }, .{}, &stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
}
