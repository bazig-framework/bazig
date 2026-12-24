const std = @import("std");
const Connection = @import("root.zig").Connection;
const Hash = std.crypto.hash.sha2.Sha256;

/// Scripts are trusted SQL, usually embedded with `@embedFile`, and must not manage transactions
/// themselves.
pub const Migration = struct {
    id: []const u8,
    up: [:0]const u8,
    down: [:0]const u8,

    fn checksum(m: Migration) [32]u8 {
        var hash = Hash.init(.{});
        hash.update(m.up);
        hash.update("\x00");
        hash.update(m.down);
        return hash.finalResult();
    }
};

pub const Action = enum {
    up,
    status,
    rollback,
    reset,
    fresh,
};

pub fn run(conn: Connection, items: []const Migration, action: Action, out: *std.Io.Writer) !void {
    for (items, 0..) |item, i| {
        if (item.id.len == 0 or (i > 0 and std.mem.order(u8, items[i - 1].id, item.id) != .lt)) return error.MigrationOrder;
    }
    var tx = try conn.begin();
    defer tx.deinit();
    var dropped: usize = 0;
    if (action == .fresh) {
        try conn.exec("PRAGMA defer_foreign_keys = ON", &.{});
        dropped = try dropAll(conn);
    }
    const count = try appliedCount(conn, items);
    var undone: ?Migration = null;
    switch (action) {
        .up, .fresh => for (items) |item| {
            if (try isApplied(conn, item.id)) continue;
            try conn.script(item.up);
            try conn.exec("INSERT INTO bazig_migrations(id,checksum) VALUES(?,?)", &.{ .{ .text = item.id }, .{ .blob = &item.checksum() } });
        },
        .rollback => {
            undone = try newest(conn, items);
            if (undone) |item| try down(conn, item);
        },
        .reset => while (try newest(conn, items)) |item| try down(conn, item),
        .status => {},
    }
    try tx.commit();
    switch (action) {
        .up => try out.print("Applied {d} migrations\n", .{items.len - count}),
        .fresh => try out.print("Dropped {d} objects\nApplied {d} migrations\n", .{ dropped, items.len }),
        .rollback => if (undone) |item|
            try out.print("Rolled back {s}\n", .{item.id})
        else
            try out.writeAll("Nothing to roll back\n"),
        .reset => try out.print("Reset {d} migrations\n", .{count}),
        .status => for (items) |item| try out.print("{s}\t{s}\n", .{ if (try isApplied(conn, item.id)) "applied" else "pending", item.id }),
    }
}

fn down(conn: Connection, item: Migration) !void {
    try conn.script(item.down);
    try conn.exec("DELETE FROM bazig_migrations WHERE id=?", &.{.{ .text = item.id }});
}

fn appliedCount(conn: Connection, items: []const Migration) !usize {
    try conn.exec("CREATE TABLE IF NOT EXISTS bazig_migrations(id TEXT PRIMARY KEY NOT NULL, checksum BLOB NOT NULL, applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP)", &.{});
    var rows = try conn.query("SELECT id,checksum FROM bazig_migrations", &.{});
    defer rows.deinit();
    var count: usize = 0;
    while (try rows.next()) : (count += 1) {
        const i = try find(items, try rows.text(0));
        if (!std.mem.eql(u8, &items[i].checksum(), try rows.blob(1))) return error.MigrationDrift;
    }
    return count;
}

fn find(items: []const Migration, id: []const u8) error{MigrationDrift}!usize {
    for (items, 0..) |item, i| if (std.mem.eql(u8, item.id, id)) return i;
    return error.MigrationDrift;
}

fn isApplied(conn: Connection, id: []const u8) !bool {
    var rows = try conn.query("SELECT id FROM bazig_migrations WHERE id=?", &.{.{ .text = id }});
    defer rows.deinit();
    return rows.next();
}

/// The most recently applied migration. Those applied within the same second count in list order.
fn newest(conn: Connection, items: []const Migration) !?Migration {
    var rows = try conn.query("SELECT id FROM bazig_migrations WHERE applied_at=(SELECT MAX(applied_at) FROM bazig_migrations)", &.{});
    defer rows.deinit();
    var last: ?usize = null;
    while (try rows.next()) last = @max(last orelse 0, try find(items, try rows.text(0)));
    return if (last) |i| items[i] else null;
}

fn dropAll(conn: Connection) !usize {
    var dropped: usize = 0;
    while (true) : (dropped += 1) {
        var sql: [600]u8 = undefined;
        var w: std.Io.Writer = .fixed(sql[0 .. sql.len - 1]);
        {
            var rows = try conn.query(
                \\SELECT type, name FROM sqlite_schema
                \\WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite\_%' ESCAPE '\'
                \\ORDER BY sql LIKE 'CREATE VIRTUAL TABLE%' DESC LIMIT 1
            , &.{});
            defer rows.deinit();
            if (!try rows.next()) return dropped;
            const kind = try rows.text(0);
            const name = try rows.text(1);
            if (name.len > 256) return error.NameTooLong;
            w.print("DROP {s} \"", .{if (std.mem.eql(u8, kind, "view")) "VIEW" else "TABLE"}) catch unreachable;
            for (name) |c| (if (c == '"') w.writeAll("\"\"") else w.writeByte(c)) catch unreachable;
            w.writeByte('"') catch unreachable;
        }
        const len = w.buffered().len;
        sql[len] = 0;
        try conn.exec(sql[0..len :0], &.{});
    }
}

/// What a seeder receives. Seeders run inside one transaction and must not begin another.
pub const Seed = struct {
    conn: Connection,
    io: std.Io,
    gpa: std.mem.Allocator,
};

pub const Seeder = struct {
    name: []const u8,
    run: *const fn (Seed) anyerror!void,
};

pub fn seed(conn: Connection, io: std.Io, gpa: std.mem.Allocator, seeders: []const Seeder, out: *std.Io.Writer) !void {
    var tx = try conn.begin();
    defer tx.deinit();
    for (seeders) |seeder| try seeder.run(.{ .conn = conn, .io = io, .gpa = gpa });
    try tx.commit();
    for (seeders) |seeder| try out.print("Seeded {s}\n", .{seeder.name});
}
