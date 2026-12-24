const std = @import("std");
const t = std.testing;
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");

const Category = struct {
    id: i64 = 0,
    name: []const u8,
    pub const table = "categories";
};

const Tag = struct {
    id: i64 = 0,
    name: []const u8,
    pub const table = "tags";
};

const Comment = struct {
    id: i64 = 0,
    article_id: i64,
    body: []const u8,
    pub const table = "comments";
};

const Article = struct {
    id: i64 = 0,
    title: []const u8,
    category_id: ?i64 = null,

    pub const table = "articles";
    pub const relations = .{
        .category = db.belongsTo(Category, .category_id),
        .comments = db.hasMany(Comment, .article_id),
        .tags = db.manyToMany(Tag, "article_tags", "article_id", "tag_id"),
    };
};

fn seedSample(conn: db.Conn) !void {
    try conn.script(
        \\CREATE TABLE categories(id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        \\CREATE TABLE articles(id INTEGER PRIMARY KEY, title TEXT NOT NULL, category_id INTEGER);
        \\CREATE TABLE comments(id INTEGER PRIMARY KEY, article_id INTEGER NOT NULL, body TEXT NOT NULL);
        \\CREATE TABLE tags(id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        \\CREATE TABLE article_tags(article_id INTEGER NOT NULL, tag_id INTEGER NOT NULL);
        \\INSERT INTO categories VALUES(1, 'Guides'), (2, 'Releases');
        \\INSERT INTO articles VALUES(10, 'First', 1), (11, 'Second', 1), (12, 'Uncategorized', NULL);
        \\INSERT INTO comments VALUES(100, 10, 'Great!'), (101, 10, 'Thanks'), (102, 11, 'Nice');
        \\INSERT INTO tags VALUES(1, 'zig'), (2, 'sql'), (3, 'web');
        \\INSERT INTO article_tags VALUES(10, 1), (10, 2), (11, 1), (12, 3);
    );
}

var warning_hits: usize = 0;
fn countWarning(_: []const u8, _: usize) void {
    warning_hits += 1;
}

test "batched relation loader resolves belongsTo, hasMany and manyToMany in one query each" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try seedSample(raw.db());

    var tracker = db.Tracker.init(t.allocator, raw.db(), .{ .threshold = 3, .on_warning = countWarning });
    defer tracker.deinit();
    const conn = tracker.conn();

    var q = db.from(Article, t.allocator);
    defer q.deinit();
    try q.orderBy(.id, .asc);
    var articles = try q.all(conn, t.allocator);
    defer articles.deinit(t.allocator);
    try t.expectEqual(@as(usize, 3), articles.items.len);

    var categories = try db.load(conn, t.allocator, articles.items, .category);
    defer categories.deinit(t.allocator);
    try t.expectEqualStrings("Guides", categories.get(articles.items[0]).?.name);
    try t.expectEqualStrings("Guides", categories.get(articles.items[1]).?.name);
    try t.expect(categories.get(articles.items[2]) == null);

    var comments = try db.load(conn, t.allocator, articles.items, .comments);
    defer comments.deinit(t.allocator);
    try t.expectEqual(@as(usize, 2), comments.get(articles.items[0]).len);
    try t.expectEqualStrings("Great!", comments.get(articles.items[0])[0].body);
    try t.expectEqual(@as(usize, 1), comments.get(articles.items[1]).len);
    try t.expectEqual(@as(usize, 0), comments.get(articles.items[2]).len);

    var tags = try db.load(conn, t.allocator, articles.items, .tags);
    defer tags.deinit(t.allocator);
    try t.expectEqual(@as(usize, 2), tags.get(articles.items[0]).len);
    try t.expectEqual(@as(usize, 1), tags.get(articles.items[1]).len);
    try t.expectEqualStrings("web", tags.get(articles.items[2])[0].name);

    try tracker.expectQueryCount(4);
    try tracker.expectNoRepeatedQueries(1);
}

test "batched loader issues zero queries for empty parent slices or all-null foreign keys" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try seedSample(raw.db());

    var tracker = db.Tracker.init(t.allocator, raw.db(), .{});
    defer tracker.deinit();
    const conn = tracker.conn();

    const empty: []const Article = &.{};
    var c0 = try db.load(conn, t.allocator, empty, .category);
    defer c0.deinit(t.allocator);
    var m0 = try db.load(conn, t.allocator, empty, .comments);
    defer m0.deinit(t.allocator);
    var t0 = try db.load(conn, t.allocator, empty, .tags);
    defer t0.deinit(t.allocator);

    const null_only = [_]Article{.{ .id = 12, .title = "Uncategorized", .category_id = null }};
    var c1 = try db.load(conn, t.allocator, &null_only, .category);
    defer c1.deinit(t.allocator);
    try t.expect(c1.get(null_only[0]) == null);
    try tracker.expectQueryCount(0);
}

test "Tracker detects N+1 loops, invokes warning callback and fails expectNoRepeatedQueries" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try seedSample(raw.db());

    warning_hits = 0;
    var tracker = db.Tracker.init(t.allocator, raw.db(), .{ .threshold = 3, .on_warning = countWarning });
    defer tracker.deinit();
    const conn = tracker.conn();

    for (0..4) |_| {
        var found = try db.find(Category, conn, t.allocator, 1);
        if (found) |*f| f.deinit(t.allocator);
    }
    try t.expectEqual(@as(usize, 1), warning_hits);
    try tracker.expectQueryCount(4);
    try t.expectError(error.RepeatedQuery, tracker.expectNoRepeatedQueries(1));
}

fn loadAllOom(gpa: std.mem.Allocator) !void {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try seedSample(raw.db());
    const conn = raw.db();
    var q = db.from(Article, gpa);
    defer q.deinit();
    var articles = try q.all(conn, gpa);
    defer articles.deinit(gpa);
    var cats = try db.load(conn, gpa, articles.items, .category);
    defer cats.deinit(gpa);
    var comms = try db.load(conn, gpa, articles.items, .comments);
    defer comms.deinit(gpa);
    var tags = try db.load(conn, gpa, articles.items, .tags);
    defer tags.deinit(gpa);
}

test "batched relation loader cleans up cleanly on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, loadAllOom, .{});
}
