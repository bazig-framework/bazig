const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const postgres = @import("bazig_postgres");

const Article = struct {
    id: i64 = 0,
    slug: []const u8,
    title: []const u8,
    category_id: ?i64 = null,
    published: bool = false,

    pub const table = "articles";
};

test "comptime-checked ModelQuery emits exact dialect SQL and bound parameters" {
    var q = db.from(Article, t.allocator);
    defer q.deinit();
    try q.where(.published, .eq, true);
    try q.whereIn(.id, &.{ 1, 2, 3 });
    try q.whereNotNull(.category_id);
    try q.orderBy(.id, .desc);
    q.limit(10);
    q.offset(20);

    var pg = try q.compile(.postgres);
    defer pg.deinit(t.allocator);
    try t.expectEqualStrings(
        "SELECT \"id\", \"slug\", \"title\", \"category_id\", \"published\" FROM \"articles\" WHERE \"published\" = $1 AND \"id\" IN ($2, $3, $4) AND \"category_id\" IS NOT NULL ORDER BY \"id\" DESC LIMIT 10 OFFSET 20",
        pg.sql,
    );
    try t.expectEqual(@as(usize, 4), pg.params.len);
    try t.expectEqual(db.Value{ .bool = true }, pg.params[0]);
    try t.expectEqual(db.Value{ .int = 3 }, pg.params[3]);

    var my = try q.compile(.mysql);
    defer my.deinit(t.allocator);
    try t.expectEqualStrings(
        "SELECT `id`, `slug`, `title`, `category_id`, `published` FROM `articles` WHERE `published` = ? AND `id` IN (?, ?, ?) AND `category_id` IS NOT NULL ORDER BY `id` DESC LIMIT 10 OFFSET 20",
        my.sql,
    );
}

test "empty whereIn compiles to 1 = 0 instead of invalid SQL" {
    var q = db.from(Article, t.allocator);
    defer q.deinit();
    try q.whereIn(.id, &.{});
    var compiled = try q.compile(.sqlite);
    defer compiled.deinit(t.allocator);
    try t.expect(std.mem.find(u8, compiled.sql, "WHERE 1 = 0") != null);
    try t.expectEqual(@as(usize, 0), compiled.params.len);
}

test "SQL parameters accept sentinel-terminated string slices such as @tagName" {
    const Kind = enum { lost, found };
    var status: Kind = .lost;
    _ = &status;
    const tag: [:0]const u8 = @tagName(status);
    try t.expectEqualStrings("lost", db.query.toValue(tag).text);
    var q = db.from(Article, t.allocator);
    defer q.deinit();
    try q.where(.slug, .eq, tag);
    var compiled = try q.compile(.sqlite);
    defer compiled.deinit(t.allocator);
    try t.expectEqualStrings("lost", compiled.params[0].text);
}

test "ad-hoc TableQuery supports joins, aggregates, count, exists and delete on SQLite" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    const conn = raw.db();
    try conn.script(
        \\CREATE TABLE categories(id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        \\CREATE TABLE articles(id INTEGER PRIMARY KEY, slug TEXT NOT NULL, title TEXT NOT NULL, category_id INTEGER, published INTEGER NOT NULL);
        \\INSERT INTO categories VALUES(1, 'Guides'), (2, 'News');
        \\INSERT INTO articles VALUES(1, 'a', 'Alpha', 1, 1), (2, 'b', 'Beta', 1, 1), (3, 'c', 'Draft', 2, 0);
    );

    {
        var q = db.from(Article, t.allocator);
        defer q.deinit();
        try q.where(.published, .eq, true);
        try t.expectEqual(@as(i64, 2), try q.count(conn));
        try t.expect(try q.exists(conn));
    }

    {
        var q = db.table(t.allocator, "articles");
        defer q.deinit();
        try q.select(&.{ "categories.name", "COUNT(articles.id) AS total" });
        try q.join("categories", "categories.id", "articles.category_id");
        try q.where("articles.published", .eq, .{ .bool = true });
        try q.groupBy("categories.name");
        var rows = try q.query(conn);
        defer rows.deinit();
        try t.expect(try rows.next());
        try t.expectEqualStrings("Guides", try rows.text(0));
        try t.expectEqual(@as(i64, 2), try rows.int(1));
        try t.expect(!try rows.next());
    }

    {
        var q = db.from(Article, t.allocator);
        defer q.deinit();
        try q.where(.published, .eq, false);
        try t.expectEqual(@as(usize, 1), try q.delete(conn));
        var all = db.from(Article, t.allocator);
        defer all.deinit();
        try t.expectEqual(@as(i64, 2), try all.count(conn));
    }
}

fn queryAllocCycle(gpa: std.mem.Allocator) !void {
    var q = db.from(Article, gpa);
    defer q.deinit();
    try q.where(.published, .eq, true);
    try q.orWhere(.slug, .like, "zig%");
    try q.whereIn(.id, &.{ 10, 20 });
    try q.orderBy(.title, .asc);
    var compiled = try q.compile(.postgres);
    defer compiled.deinit(gpa);
}

test "query builder cleans up cleanly on allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, queryAllocCycle, .{});
}

const SearchDoc = struct {
    id: i64 = 0,
    title: []const u8,
    summary: []const u8,
    body: []const u8,
    search_fr: []const u8 = "",
    search_en: []const u8 = "",

    pub const table = "search_docs";
    pub const generated = .{ "search_fr", "search_en" };
};

fn searchAllocCycle(gpa: std.mem.Allocator) !void {
    var q = db.from(SearchDoc, gpa);
    defer q.deinit();
    try q.whereSearch(.search_fr, "forêts", .{ .config = .french });
    try q.orderByRank(.search_fr, "forêts", .{ .config = .french, .weights = .{ .a = 1.0, .b = 0.5, .c = 0.2, .d = 0.1 } });
    var compiled = try q.compile(.postgres);
    defer compiled.deinit(gpa);
}

test "search query builder cleans up on allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, searchAllocCycle, .{});
}

test "search config maps locale tags and defaults to simple" {
    try t.expectEqual(db.SearchConfig.french, db.SearchConfig.fromLocale("fr"));
    try t.expectEqual(db.SearchConfig.french, db.SearchConfig.fromLocale("fr-CA"));
    try t.expectEqual(db.SearchConfig.french, db.SearchConfig.fromLocale("FR_ca"));
    try t.expectEqual(db.SearchConfig.english, db.SearchConfig.fromLocale("en-US"));
    try t.expectEqual(db.SearchConfig.simple, db.SearchConfig.fromLocale("de"));
    try t.expectEqual(db.SearchConfig.simple, db.SearchConfig.fromLocale(""));
    try t.expectEqualStrings("french", db.SearchConfig.french.name());
}

fn expectTextParam(value: db.Value, expected: []const u8) !void {
    try t.expect(value == .text);
    try t.expectEqualStrings(expected, value.text);
}

test "typed query builder compiles parameterized full-text search and rank ordering for PostgreSQL" {
    var q = db.from(SearchDoc, t.allocator);
    defer q.deinit();
    try q.whereSearch(.search_fr, "forêts", .{ .config = .french });
    try q.orderByRank(.search_fr, "forêts", .{
        .config = .french,
        .weights = .{ .a = 1.0, .b = 0.5, .c = 0.2, .d = 0.1 },
    });

    var compiled = try q.compile(.postgres);
    defer compiled.deinit(t.allocator);
    try t.expectEqualStrings(
        "SELECT \"id\", \"title\", \"summary\", \"body\", \"search_fr\", \"search_en\" FROM \"search_docs\" " ++
            "WHERE \"search_fr\" @@ websearch_to_tsquery($1, $2) " ++
            "ORDER BY ts_rank('{0.1,0.2,0.5,1}', \"search_fr\", websearch_to_tsquery($3, $4)) DESC",
        compiled.sql,
    );
    try t.expectEqual(@as(usize, 4), compiled.params.len);
    try expectTextParam(compiled.params[0], "french");
    try expectTextParam(compiled.params[1], "forêts");
    try expectTextParam(compiled.params[2], "french");
    try expectTextParam(compiled.params[3], "forêts");

    var plain = db.from(SearchDoc, t.allocator);
    defer plain.deinit();
    try plain.whereSearch(.search_en, "rural guide", .{ .config = .english, .mode = .plain });
    try plain.orderByRank(.search_en, "rural guide", .{ .config = .english, .mode = .plain });
    var pc = try plain.compile(.postgres);
    defer pc.deinit(t.allocator);
    try t.expectEqualStrings(
        "SELECT \"id\", \"title\", \"summary\", \"body\", \"search_fr\", \"search_en\" FROM \"search_docs\" " ++
            "WHERE \"search_en\" @@ plainto_tsquery($1, $2) " ++
            "ORDER BY ts_rank(\"search_en\", plainto_tsquery($3, $4)) DESC",
        pc.sql,
    );
    try expectTextParam(pc.params[0], "english");
    try expectTextParam(pc.params[1], "rural guide");

    var phrase = db.from(SearchDoc, t.allocator);
    defer phrase.deinit();
    try phrase.whereSearch(.search_fr, "cotonou forêt", .{ .mode = .phrase });
    var hc = try phrase.compile(.postgres);
    defer hc.deinit(t.allocator);
    try t.expectEqualStrings(
        "SELECT \"id\", \"title\", \"summary\", \"body\", \"search_fr\", \"search_en\" FROM \"search_docs\" " ++
            "WHERE \"search_fr\" @@ phraseto_tsquery($1, $2)",
        hc.sql,
    );
    try expectTextParam(hc.params[0], "simple");
    try expectTextParam(hc.params[1], "cotonou forêt");
}

test "full-text search returns error.Unsupported on SQLite and MySQL" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    const conn = raw.db();

    var q = db.from(SearchDoc, t.allocator);
    defer q.deinit();
    try q.whereSearch(.search_fr, "bénéfices", .{ .config = .french });
    try t.expectError(error.Unsupported, q.compile(.sqlite));
    try t.expectError(error.Unsupported, q.compile(.mysql));
    try t.expectError(error.Unsupported, q.all(conn, t.allocator));
    try t.expectError(error.Unsupported, q.count(conn));

    var ranked = db.from(SearchDoc, t.allocator);
    defer ranked.deinit();
    try ranked.orderByRank(.search_en, "guide", .{ .config = .english });
    try t.expectError(error.Unsupported, ranked.compile(.sqlite));
    try t.expectError(error.Unsupported, ranked.compile(.mysql));
    try t.expectError(error.Unsupported, ranked.all(conn, t.allocator));
}

fn searchSchemaUp(s: *db.Schema) !void {
    try s.createTable("search_docs", &.{
        .id("id"),
        .text("title", .{}),
        .text("summary", .{}),
        .text("body", .{}),
    });
    try s.addSearchColumn("search_docs", "search_fr", .{ .config = .french, .fields = &.{
        .{ .name = "title", .weight = .a },
        .{ .name = "summary", .weight = .b },
        .{ .name = "body", .weight = .c },
    } });
    try s.addSearchColumn("search_docs", "search_en", .{ .config = .english, .fields = &.{
        .{ .name = "title", .weight = .a },
        .{ .name = "summary", .weight = .b },
        .{ .name = "body", .weight = .c },
    } });
}

fn searchSchemaDown(s: *db.Schema) !void {
    try s.dropIndex("search_docs_search_en_gin", "search_docs");
    try s.dropIndex("search_docs_search_fr_gin", "search_docs");
    try s.dropTableIfExists("search_docs");
}

const search_migrations = [_]db.Migration{
    .{ .id = "0001_search_docs", .kind = .{ .schema = .{ .up = searchSchemaUp, .down = searchSchemaDown } } },
};

fn loadTestEnv(gpa: std.mem.Allocator) !std.process.Environ.Map {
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

test "live PostgreSQL: full-text search matches accented French and English terms and ranks weights" {
    var env = try loadTestEnv(t.allocator);
    defer env.deinit();
    const raw_url = env.get("BAZIG_TEST_POSTGRES_URL") orelse return error.SkipZigTest;
    var cfg = if (std.mem.startsWith(u8, raw_url, "postgres"))
        try postgres.Config.parseUrl(t.allocator, raw_url)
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
        break :blk postgres.Config{ .host = host, .port = port, .user = user, .password = pwd, .database = dbname, .sslmode = .disable };
    };
    defer cfg.deinit(t.allocator);
    var raw = try postgres.Connection.connect(t.allocator, t.io, cfg);
    defer raw.close();
    const conn = raw.db();

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var random: [10]u8 = undefined;
    t.io.random(&random);
    const name = "bazig_test_search_" ++ std.fmt.bytesToHex(random, .lower);
    try conn.script(try std.fmt.allocPrint(a, "CREATE SCHEMA {s}", .{name}));
    const drop_sql = try std.fmt.allocPrint(a, "DROP SCHEMA {s} CASCADE", .{name});
    defer conn.script(drop_sql) catch {};
    try conn.script(try std.fmt.allocPrint(a, "SET search_path TO {s}", .{name}));

    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    try db.migrate(conn, t.allocator, &search_migrations, .up, &out);
    try t.expectEqualStrings("Applied 1 migrations\n", out.buffered());

    var idx_rows = try conn.query(
        "SELECT indexdef FROM pg_indexes WHERE schemaname = current_schema() AND indexname IN ($1, $2) ORDER BY indexname",
        &.{ .{ .text = "search_docs_search_fr_gin" }, .{ .text = "search_docs_search_en_gin" } },
    );
    defer idx_rows.deinit();
    try t.expect(try idx_rows.next());
    try t.expect(std.mem.find(u8, try idx_rows.text(0), "USING gin") != null);
    try t.expect(try idx_rows.next());
    try t.expect(std.mem.find(u8, try idx_rows.text(0), "USING gin") != null);
    try t.expect(!try idx_rows.next());

    const fr = db.SearchConfig.fromLocale("fr-FR");
    const en = db.SearchConfig.fromLocale("en-US");
    try t.expectEqual(db.SearchConfig.french, fr);
    try t.expectEqual(db.SearchConfig.english, en);

    const fr_title = try db.insert(SearchDoc, conn, .{ .title = "forêts réseau", .summary = "actualités locales", .body = "nouvelles du pays" });
    const fr_summary = try db.insert(SearchDoc, conn, .{ .title = "réseau local", .summary = "forêts actualités", .body = "nouvelles du pays" });
    const fr_body = try db.insert(SearchDoc, conn, .{ .title = "réseau local", .summary = "actualités locales", .body = "forêts nouvelles" });
    const en_title = try db.insert(SearchDoc, conn, .{ .title = "accessible guides for rural farmers", .summary = "practical advice", .body = "community notes" });
    const en_summary = try db.insert(SearchDoc, conn, .{ .title = "practical advice", .summary = "accessible guides for rural farmers", .body = "community notes" });
    const en_body = try db.insert(SearchDoc, conn, .{ .title = "practical advice", .summary = "community notes", .body = "accessible guides for rural farmers" });

    {
        var q = db.from(SearchDoc, t.allocator);
        defer q.deinit();
        try q.whereSearch(.search_fr, "forêts", .{ .config = fr });
        try q.orderByRank(.search_fr, "forêts", .{ .config = fr });
        try t.expectEqual(@as(i64, 3), try q.count(conn));
        var list = try q.all(conn, t.allocator);
        defer list.deinit(t.allocator);
        try t.expectEqual(@as(usize, 3), list.items.len);
        try t.expectEqual(fr_title, list.items[0].id);
        try t.expectEqual(fr_summary, list.items[1].id);
        try t.expectEqual(fr_body, list.items[2].id);
    }

    {
        var q = db.from(SearchDoc, t.allocator);
        defer q.deinit();
        try q.whereSearch(.search_fr, "forêts", .{ .config = fr });
        try q.orderByRank(.search_fr, "forêts", .{
            .config = fr,
            .weights = .{ .a = 0.01, .b = 0.1, .c = 1.0, .d = 0.1 },
        });
        var list = try q.all(conn, t.allocator);
        defer list.deinit(t.allocator);
        try t.expectEqual(@as(usize, 3), list.items.len);
        try t.expectEqual(fr_body, list.items[0].id);
        try t.expectEqual(fr_summary, list.items[1].id);
        try t.expectEqual(fr_title, list.items[2].id);
    }

    {
        var q = db.from(SearchDoc, t.allocator);
        defer q.deinit();
        try q.whereSearch(.search_en, "farmer", .{ .config = en });
        try q.orderByRank(.search_en, "farmer", .{ .config = en });
        var list = try q.all(conn, t.allocator);
        defer list.deinit(t.allocator);
        try t.expectEqual(@as(usize, 3), list.items.len);
        try t.expectEqual(en_title, list.items[0].id);
        try t.expectEqual(en_summary, list.items[1].id);
        try t.expectEqual(en_body, list.items[2].id);
    }

    try t.expect(try db.update(SearchDoc, conn, .{
        .id = fr_title,
        .title = "pêcheurs côtiers",
        .summary = "actualités locales",
        .body = "nouvelles du pays",
    }));
    {
        var q = db.from(SearchDoc, t.allocator);
        defer q.deinit();
        try q.whereSearch(.search_fr, "pêcheurs", .{ .config = fr });
        var list = try q.all(conn, t.allocator);
        defer list.deinit(t.allocator);
        try t.expectEqual(@as(usize, 1), list.items.len);
        try t.expectEqual(fr_title, list.items[0].id);
    }
    {
        var q = db.from(SearchDoc, t.allocator);
        defer q.deinit();
        try q.whereSearch(.search_fr, "forêts", .{ .config = fr });
        try t.expectEqual(@as(i64, 2), try q.count(conn));
    }

    var rb_buf: [256]u8 = undefined;
    var rb: std.Io.Writer = .fixed(&rb_buf);
    try db.migrate(conn, t.allocator, &search_migrations, .reset, &rb);
    try t.expectEqualStrings("Reset 1 migrations\n", rb.buffered());
}
