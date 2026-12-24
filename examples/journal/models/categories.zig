const std = @import("std");
const db = @import("bazig_sqlite");

pub const Category = struct { id: i64, name: []const u8, slug: []const u8 };

/// A category by slug with its name and slug copied into `gpa`.
pub fn findBySlug(conn: db.Connection, gpa: std.mem.Allocator, slug: []const u8) !?Category {
    var rows = try conn.query("SELECT id, name, slug FROM categories WHERE slug = ?", &.{.{ .text = slug }});
    defer rows.deinit();
    if (!try rows.next()) return null;
    return .{ .id = try rows.int(0), .name = try gpa.dupe(u8, try rows.text(1)), .slug = try gpa.dupe(u8, try rows.text(2)) };
}

/// Values are borrowed until the next call to `next`.
pub const List = struct {
    rows: db.Rows,

    pub fn next(list: *List) !?Category {
        if (!try list.rows.next()) return null;
        return .{ .id = try list.rows.int(0), .name = try list.rows.text(1), .slug = try list.rows.text(2) };
    }

    pub fn deinit(list: *List) void {
        list.rows.deinit();
    }
};

pub fn all(conn: db.Connection) !List {
    return .{ .rows = try conn.query("SELECT id, name, slug FROM categories ORDER BY name", &.{}) };
}

/// A duplicate name or slug returns `error.Constraint`.
pub fn create(conn: db.Connection, name: []const u8, slug: []const u8) !i64 {
    try conn.exec("INSERT INTO categories(name, slug) VALUES(?, ?)", &.{ .{ .text = name }, .{ .text = slug } });
    return conn.lastInsertRowId();
}

pub fn remove(conn: db.Connection, id: i64) !bool {
    try conn.exec("DELETE FROM categories WHERE id = ?", &.{.{ .int = id }});
    return conn.changes() == 1;
}
