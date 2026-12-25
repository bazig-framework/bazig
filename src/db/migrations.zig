const std = @import("std");
const Conn = @import("root.zig").Conn;
const Dialect = @import("dialect.zig").Dialect;
const Schema = @import("schema.zig").Schema;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const SchemaFn = *const fn (*Schema) anyerror!void;

pub const Migration = struct {
    id: []const u8,
    kind: union(enum) {
        sql: struct { up: []const u8, down: []const u8 },
        schema: struct { up: SchemaFn, down: SchemaFn },
    },

    pub fn checksum(m: Migration, gpa: std.mem.Allocator) ![32]u8 {
        var hash = Sha256.init(.{});
        switch (m.kind) {
            .sql => |s| {
                hash.update(s.up);
                hash.update("\x00");
                hash.update(s.down);
            },
            .schema => |sc| {
                hash.update("schema\x00");
                var up_s = Schema.init(gpa);
                defer up_s.deinit();
                try sc.up(&up_s);
                up_s.hash(&hash);
                hash.update("\x00");
                var down_s = Schema.init(gpa);
                defer down_s.deinit();
                try sc.down(&down_s);
                down_s.hash(&hash);
            },
        }
        return hash.finalResult();
    }
};

pub const Action = enum { up, status, rollback, reset, fresh };

pub const Seed = struct {
    conn: Conn,
    io: std.Io,
    gpa: std.mem.Allocator,
};

pub const Seeder = struct {
    name: []const u8,
    run: *const fn (Seed) anyerror!void,
};

pub fn run(conn: Conn, gpa: std.mem.Allocator, items: []const Migration, action: Action, out: *std.Io.Writer) !void {
    for (items, 0..) |item, i| {
        if (item.id.len == 0 or (i > 0 and std.mem.order(u8, items[i - 1].id, item.id) != .lt)) return error.MigrationOrder;
    }

    var tx = if (conn.dialect.transactionalDdl()) try conn.begin() else null;
    defer if (tx) |*t| t.deinit();

    var dropped: usize = 0;
    if (action == .fresh) {
        dropped = try dropAll(conn, gpa);
    }

    const count = try appliedCount(conn, gpa, items);
    var undone: ?Migration = null;
    switch (action) {
        .up, .fresh => for (items) |item| {
            if (try isApplied(conn, item.id)) continue;
            try execDirection(conn, gpa, item, .up);
            const sum = try item.checksum(gpa);
            const sql = switch (conn.dialect) {
                .postgres => "INSERT INTO bazig_migrations(id, checksum) VALUES($1, $2)",
                .sqlite, .mysql => "INSERT INTO bazig_migrations(id, checksum) VALUES(?, ?)",
            };
            try conn.exec(sql, &.{ .{ .text = item.id }, .{ .blob = &sum } });
        },
        .rollback => {
            undone = try newest(conn, items);
            if (undone) |item| try down(conn, gpa, item);
        },
        .reset => while (try newest(conn, items)) |item| try down(conn, gpa, item),
        .status => {},
    }

    if (tx) |*t| try t.commit();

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

pub fn seed(conn: Conn, io: std.Io, gpa: std.mem.Allocator, items: []const Seeder, out: *std.Io.Writer) !void {
    var tx = try conn.begin();
    defer tx.deinit();
    for (items) |item| try item.run(.{ .conn = conn, .io = io, .gpa = gpa });
    try tx.commit();
    for (items) |item| try out.print("Seeded {s}\n", .{item.name});
}

fn execDirection(conn: Conn, gpa: std.mem.Allocator, item: Migration, dir: enum { up, down }) !void {
    switch (item.kind) {
        .sql => |s| try conn.script(if (dir == .up) s.up else s.down),
        .schema => |sc| {
            var blueprint = Schema.init(gpa);
            defer blueprint.deinit();
            try (if (dir == .up) sc.up else sc.down)(&blueprint);
            var sql: std.Io.Writer.Allocating = .init(gpa);
            defer sql.deinit();
            try blueprint.compile(conn.dialect, &sql.writer);
            if (sql.written().len > 0) try conn.script(sql.written());
        },
    }
}

fn down(conn: Conn, gpa: std.mem.Allocator, item: Migration) !void {
    try execDirection(conn, gpa, item, .down);
    const sql = switch (conn.dialect) {
        .postgres => "DELETE FROM bazig_migrations WHERE id = $1",
        .sqlite, .mysql => "DELETE FROM bazig_migrations WHERE id = ?",
    };
    try conn.exec(sql, &.{.{ .text = item.id }});
}

fn appliedCount(conn: Conn, gpa: std.mem.Allocator, items: []const Migration) !usize {
    const create_sql = switch (conn.dialect) {
        .sqlite => "CREATE TABLE IF NOT EXISTS bazig_migrations(id TEXT PRIMARY KEY NOT NULL, checksum BLOB NOT NULL, applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP)",
        .postgres => "CREATE TABLE IF NOT EXISTS bazig_migrations(id VARCHAR(191) PRIMARY KEY NOT NULL, checksum BYTEA NOT NULL, applied_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP)",
        .mysql => "CREATE TABLE IF NOT EXISTS bazig_migrations(id VARCHAR(191) PRIMARY KEY NOT NULL, checksum VARBINARY(32) NOT NULL, applied_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP)",
    };
    try conn.script(create_sql);
    var rows = try conn.query("SELECT id, checksum FROM bazig_migrations", &.{});
    defer rows.deinit();
    var count: usize = 0;
    while (try rows.next()) : (count += 1) {
        const i = try find(items, try rows.text(0));
        const expected = try items[i].checksum(gpa);
        if (!std.mem.eql(u8, &expected, try rows.blob(1))) return error.MigrationDrift;
    }
    return count;
}

fn find(items: []const Migration, id: []const u8) error{MigrationDrift}!usize {
    for (items, 0..) |item, i| if (std.mem.eql(u8, item.id, id)) return i;
    return error.MigrationDrift;
}

fn isApplied(conn: Conn, id: []const u8) !bool {
    const sql = switch (conn.dialect) {
        .postgres => "SELECT id FROM bazig_migrations WHERE id = $1",
        .sqlite, .mysql => "SELECT id FROM bazig_migrations WHERE id = ?",
    };
    var rows = try conn.query(sql, &.{.{ .text = id }});
    defer rows.deinit();
    return rows.next();
}

/// The most recently applied migration. Those applied within the same second count in list order.
fn newest(conn: Conn, items: []const Migration) !?Migration {
    var rows = try conn.query("SELECT id FROM bazig_migrations WHERE applied_at=(SELECT MAX(applied_at) FROM bazig_migrations)", &.{});
    defer rows.deinit();
    var last: ?usize = null;
    while (try rows.next()) last = @max(last orelse 0, try find(items, try rows.text(0)));
    return if (last) |i| items[i] else null;
}

const ObjectName = struct { kind: []u8, name: []u8 };

fn dropAll(conn: Conn, gpa: std.mem.Allocator) !usize {
    return switch (conn.dialect) {
        .sqlite => dropAllSqlite(conn),
        .postgres => dropAllPostgres(conn, gpa),
        .mysql => dropAllMysql(conn, gpa),
    };
}

fn dropAllSqlite(conn: Conn) !usize {
    try conn.exec("PRAGMA defer_foreign_keys = ON", &.{});
    var dropped: usize = 0;
    while (true) : (dropped += 1) {
        var sql_buf: [600]u8 = undefined;
        var w: std.Io.Writer = .fixed(&sql_buf);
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
            try w.print("DROP {s} ", .{if (std.mem.eql(u8, kind, "view")) "VIEW" else "TABLE"});
            try Dialect.sqlite.quoteIdent(&w, name);
        }
        try conn.exec(w.buffered(), &.{});
    }
}

fn dropAllPostgres(conn: Conn, gpa: std.mem.Allocator) !usize {
    var list: std.ArrayList(ObjectName) = .empty;
    defer {
        for (list.items) |o| {
            gpa.free(o.kind);
            gpa.free(o.name);
        }
        list.deinit(gpa);
    }
    {
        var rows = try conn.query(
            \\SELECT table_type, table_name FROM information_schema.tables
            \\WHERE table_schema = current_schema() AND table_type IN ('BASE TABLE', 'VIEW')
        , &.{});
        defer rows.deinit();
        while (try rows.next()) {
            const k = try gpa.dupe(u8, try rows.text(0));
            errdefer gpa.free(k);
            const n = try gpa.dupe(u8, try rows.text(1));
            try list.append(gpa, .{ .kind = k, .name = n });
        }
    }
    for (list.items) |obj| {
        var sql_buf: [600]u8 = undefined;
        var w: std.Io.Writer = .fixed(&sql_buf);
        try w.print("DROP {s} IF EXISTS ", .{if (std.mem.eql(u8, obj.kind, "VIEW")) "VIEW" else "TABLE"});
        try Dialect.postgres.quoteIdent(&w, obj.name);
        try w.writeAll(" CASCADE");
        try conn.script(w.buffered());
    }
    return list.items.len;
}

fn dropAllMysql(conn: Conn, gpa: std.mem.Allocator) !usize {
    var list: std.ArrayList(ObjectName) = .empty;
    defer {
        for (list.items) |o| {
            gpa.free(o.kind);
            gpa.free(o.name);
        }
        list.deinit(gpa);
    }
    {
        var rows = try conn.query(
            \\SELECT TABLE_TYPE, TABLE_NAME FROM information_schema.TABLES
            \\WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE IN ('BASE TABLE', 'VIEW')
        , &.{});
        defer rows.deinit();
        while (try rows.next()) {
            const k = try gpa.dupe(u8, try rows.text(0));
            errdefer gpa.free(k);
            const n = try gpa.dupe(u8, try rows.text(1));
            try list.append(gpa, .{ .kind = k, .name = n });
        }
    }
    try conn.script("SET FOREIGN_KEY_CHECKS = 0");
    errdefer conn.script("SET FOREIGN_KEY_CHECKS = 1") catch {};
    for (list.items) |obj| {
        var sql_buf: [600]u8 = undefined;
        var w: std.Io.Writer = .fixed(&sql_buf);
        try w.print("DROP {s} IF EXISTS ", .{if (std.mem.eql(u8, obj.kind, "VIEW")) "VIEW" else "TABLE"});
        try Dialect.mysql.quoteIdent(&w, obj.name);
        try conn.script(w.buffered());
    }
    try conn.script("SET FOREIGN_KEY_CHECKS = 1");
    return list.items.len;
}
