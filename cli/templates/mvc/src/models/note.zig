const std = @import("std");
const Conn = @import("bazig_db").Conn;

fn pg(comptime template: []const u8) []const u8 {
    comptime {
        var rest = template;
        var result: []const u8 = "";
        var n: usize = 1;
        while (std.mem.findScalar(u8, rest, '?')) |i| {
            result = result ++ rest[0..i] ++ std.fmt.comptimePrint("${d}", .{n});
            rest = rest[i + 1 ..];
            n += 1;
        }
        return result ++ rest;
    }
}

fn sql(conn: Conn, comptime template: []const u8) []const u8 {
    return if (conn.dialect == .postgres) comptime pg(template) else template;
}

pub const Input = struct {
    body: []const u8,
    pub const rules = .{ .body = .{ .required = true, .max = 500 } };
};
pub const Note = struct { id: i64, body: []const u8 };

/// The caller owns these rows and their text until the next call to recent.
pub const Page = struct {
    items: [50]Note = undefined,
    storage: [50 * Input.rules.body.max]u8 = undefined,
};

pub fn recent(conn: Conn, page: *Page, owner: i64) ![]const Note {
    var rows = try conn.query(sql(conn, "SELECT id,body FROM notes WHERE owner=? ORDER BY id DESC LIMIT ?"), &.{ .{ .int = owner }, .{ .int = page.items.len } });
    defer rows.deinit();
    var copies = std.heap.FixedBufferAllocator.init(&page.storage);
    var count: usize = 0;
    while (try rows.next()) : (count += 1) {
        page.items[count] = .{ .id = try rows.int(0), .body = try copies.allocator().dupe(u8, try rows.text(1)) };
    }
    return page.items[0..count];
}

pub fn create(conn: Conn, owner: i64, body: []const u8) !void {
    try conn.exec(sql(conn, "INSERT INTO notes(owner,body) VALUES(?,?)"), &.{ .{ .int = owner }, .{ .text = body } });
}

pub fn update(conn: Conn, owner: i64, id: i64, body: []const u8) !bool {
    try conn.exec(sql(conn, "UPDATE notes SET body=? WHERE id=? AND owner=?"), &.{ .{ .text = body }, .{ .int = id }, .{ .int = owner } });
    return conn.changes() == 1;
}

pub fn remove(conn: Conn, owner: i64, id: i64) !bool {
    try conn.exec(sql(conn, "DELETE FROM notes WHERE id=? AND owner=?"), &.{ .{ .int = id }, .{ .int = owner } });
    return conn.changes() == 1;
}
