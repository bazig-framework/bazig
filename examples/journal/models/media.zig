const std = @import("std");
const db = @import("bazig_sqlite");

pub const max_bytes = 5 * 1024 * 1024;

pub const Format = struct { extension: []const u8, content_type: []const u8 };

const formats = [_]Format{
    .{ .extension = "jpg", .content_type = "image/jpeg" },
    .{ .extension = "png", .content_type = "image/png" },
    .{ .extension = "gif", .content_type = "image/gif" },
    .{ .extension = "webp", .content_type = "image/webp" },
};

/// Never trust the browser's type.
pub fn sniff(head: []const u8) ?Format {
    if (std.mem.startsWith(u8, head, "\xff\xd8\xff")) return formats[0];
    if (std.mem.startsWith(u8, head, "\x89PNG\r\n\x1a\n")) return formats[1];
    if (std.mem.startsWith(u8, head, "GIF87a") or std.mem.startsWith(u8, head, "GIF89a")) return formats[2];
    if (head.len >= 12 and std.mem.eql(u8, head[0..4], "RIFF") and std.mem.eql(u8, head[8..12], "WEBP")) return formats[3];
    return null;
}

pub fn typeOf(name: []const u8) ?[]const u8 {
    if (name.len < 34 or name[32] != '.') return null;
    for (name[0..32]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return null;
    for (formats) |format| if (std.mem.eql(u8, name[33..], format.extension)) return format.content_type;
    return null;
}

pub fn insert(conn: db.Connection, name: []const u8, original: []const u8, content_type: []const u8, size: u64, user: ?i64, now: i64) !void {
    try conn.exec("INSERT INTO media(name, original_name, content_type, size, uploaded_by, created_at) VALUES(?, ?, ?, ?, ?, ?)", &.{
        .{ .text = name },
        .{ .text = original },
        .{ .text = content_type },
        .{ .int = @intCast(size) },
        if (user) |id| .{ .int = id } else .null,
        .{ .int = now },
    });
}

pub const Item = struct { id: i64, name: []const u8, original_name: []const u8, size: i64 };

/// Values are borrowed until the next call to `next`.
pub const List = struct {
    rows: db.Rows,

    pub fn next(list: *List) !?Item {
        if (!try list.rows.next()) return null;
        return .{ .id = try list.rows.int(0), .name = try list.rows.text(1), .original_name = try list.rows.text(2), .size = try list.rows.int(3) };
    }

    pub fn deinit(list: *List) void {
        list.rows.deinit();
    }
};

pub fn all(conn: db.Connection) !List {
    return .{ .rows = try conn.query("SELECT id, name, original_name, size FROM media ORDER BY id DESC LIMIT 200", &.{}) };
}

/// Delete the row and return the stored name, copied into `buffer`, or null when absent.
pub fn remove(conn: db.Connection, id: i64, buffer: []u8) !?[]const u8 {
    var rows = try conn.query("DELETE FROM media WHERE id = ? RETURNING name", &.{.{ .int = id }});
    defer rows.deinit();
    if (!try rows.next()) return null;
    const name = try rows.text(0);
    if (name.len > buffer.len) return error.NameTooLong;
    @memcpy(buffer[0..name.len], name);
    _ = try rows.next();
    return buffer[0..name.len];
}
