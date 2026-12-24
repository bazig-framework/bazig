const std = @import("std");
const db = @import("bazig_db");
const models = @import("models.zig");

fn upCore(s: *db.Schema) !void {
    try s.createTable("authors", &.{
        .id("id"),
        .string("name", 120, .{ .unique = true }),
    });
    try s.createTable("tags", &.{
        .id("id"),
        .string("name", 80, .{ .unique = true }),
    });
    try s.createTable("posts", &.{
        .id("id"),
        .bigInt("author_id", .{ .references = .{ .table = "authors", .column = "id", .on_delete = .cascade } }),
        .string("slug", 80, .{ .unique = true }),
        .string("title", 200, .{}),
        .boolean("published", .{ .default = .{ .bool = false } }),
    });
    try s.createTable("post_tags", &.{
        .bigInt("post_id", .{ .references = .{ .table = "posts", .column = "id", .on_delete = .cascade } }),
        .bigInt("tag_id", .{ .references = .{ .table = "tags", .column = "id", .on_delete = .cascade } }),
    });
    try s.createIndex("idx_posts_published", "posts", &.{"published"}, false);
}

fn downCore(s: *db.Schema) !void {
    try s.dropIndex("idx_posts_published", "posts");
    try s.dropTableIfExists("post_tags");
    try s.dropTableIfExists("posts");
    try s.dropTableIfExists("tags");
    try s.dropTableIfExists("authors");
}

pub const migrations = [_]db.Migration{
    .{ .id = "0001_catalog", .kind = .{ .schema = .{ .up = upCore, .down = downCore } } },
};

pub const seeders = [_]db.Seeder{
    .{ .name = "sample catalog", .run = seedCatalog },
};

fn seedCatalog(s: db.Seed) !void {
    const ada = try db.insert(models.Author, s.conn, .{ .name = "Ada Lovelace" });
    const zig_tag = try db.insert(models.Tag, s.conn, .{ .name = "zig" });
    const sql_tag = try db.insert(models.Tag, s.conn, .{ .name = "sql" });
    const p1 = try db.insert(models.Post, s.conn, .{ .author_id = ada, .slug = "portable-data", .title = "Portable Data in Zig", .published = true });
    _ = try db.insert(models.Post, s.conn, .{ .author_id = ada, .slug = "draft-notes", .title = "Draft Notes", .published = false });
    const pivot_sql = switch (s.conn.dialect) {
        .postgres => "INSERT INTO post_tags(post_id, tag_id) VALUES($1, $2)",
        .sqlite, .mysql => "INSERT INTO post_tags(post_id, tag_id) VALUES(?, ?)",
    };
    try s.conn.exec(pivot_sql, &.{ .{ .int = p1 }, .{ .int = zig_tag } });
    try s.conn.exec(pivot_sql, &.{ .{ .int = p1 }, .{ .int = sql_tag } });
}
