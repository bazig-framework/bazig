const std = @import("std");
const t = std.testing;
const db = @import("bazig_sqlite");

fn basics(gpa: std.mem.Allocator) !void {
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    try conn.exec("CREATE TABLE notes(id INTEGER PRIMARY KEY, title TEXT, value REAL, extra TEXT)", &.{});
    const title = "L'égalité ?\x00 suite";
    try conn.exec("INSERT INTO notes VALUES(?,?,?,?)", &.{ .{ .int = 7 }, .{ .text = title }, .{ .real = 1.5 }, .null });
    var rows = try conn.query("SELECT id,title,value,extra FROM notes WHERE id=?", &.{.{ .int = 7 }});
    defer rows.deinit();
    try t.expect(try rows.next());
    try t.expectEqual(7, try rows.int(0));
    const copy = try gpa.dupe(u8, try rows.text(1));
    defer gpa.free(copy);
    try t.expectEqual(1.5, try rows.real(2));
    try t.expect(try rows.isNull(3));
    try t.expectError(error.ColumnType, rows.text(3));
    try t.expectError(error.ColumnRange, rows.int(99));
    try t.expect(!try rows.next());
    try t.expectEqualStrings(title, copy);
    try t.expectError(error.NoCurrentRow, rows.int(0));
    try t.expectError(error.BindingCount, conn.exec("DELETE FROM notes WHERE id=?", &.{}));
    try t.expectError(error.MultipleStatements, conn.exec("DELETE FROM notes; SELECT 1", &.{}));
}

test "open options, row ids and error messages" {
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    try conn.exec("CREATE TABLE tags(id INTEGER PRIMARY KEY, name TEXT UNIQUE NOT NULL)", &.{});
    try conn.exec("INSERT INTO tags(name) VALUES(?)", &.{.{ .text = "zig" }});
    try conn.exec("INSERT INTO tags(name) VALUES(?)", &.{.{ .text = "web" }});
    try t.expectEqual(2, conn.lastInsertRowId());
    try t.expectError(error.Constraint, conn.exec("INSERT INTO tags(name) VALUES(?)", &.{.{ .text = "zig" }}));
    try t.expect(std.mem.find(u8, conn.errorMessage(), "UNIQUE") != null);
    for ([_]bool{ true, false }) |enforce| {
        var other = try db.Connection.open(":memory:", .{ .foreign_keys = enforce, .busy_timeout_ms = 10 });
        defer other.close();
        try other.exec("CREATE TABLE parent(id INTEGER PRIMARY KEY)", &.{});
        try other.exec("CREATE TABLE child(parent INTEGER REFERENCES parent(id))", &.{});
        const orphan = other.exec("INSERT INTO child VALUES(9)", &.{});
        if (enforce) try t.expectError(error.Constraint, orphan) else try orphan;
    }
}

test "typed parameters and borrowed columns with explicit retention" {
    try t.checkAllAllocationFailures(t.allocator, basics, .{});
    try t.expectError(error.OpenFailed, db.Connection.open("nonexistent-bazig-dir/example.sqlite", .{}));
}

fn write(conn: db.Connection, commit: bool) !void {
    var tx = try conn.begin();
    defer tx.deinit();
    try conn.exec("INSERT INTO entries VALUES(?,?)", &.{ .{ .int = 1 }, .{ .blob = "a\x00b" } });
    if (!commit) return error.Abort;
    try tx.commit();
}

test "a transaction rolls back on errors and keeps committed writes" {
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    try conn.exec("CREATE TABLE entries(id INTEGER PRIMARY KEY, data BLOB)", &.{});
    try t.expectError(error.Abort, write(conn, false));
    try write(conn, true);
    try t.expectError(error.Constraint, write(conn, true));
    var rows = try conn.query("SELECT data FROM entries", &.{});
    defer rows.deinit();
    try t.expect(try rows.next());
    try t.expectEqualSlices(u8, "a\x00b", try rows.blob(0));
    try t.expect(!try rows.next());
}

test "migration history is ordered, checked, reversible and atomic on failure" {
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    const items = [_]db.Migration{
        .{ .id = "001", .up = "CREATE TABLE items(id INTEGER);", .down = "DROP TABLE items;" },
        .{ .id = "002", .up = "CREATE TABLE example(value TEXT);", .down = "DROP TABLE example;" },
    };
    var buffer: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try db.migrate(conn, &items, .up, &out);
    try db.migrate(conn, &items, .up, &out);
    try db.migrate(conn, &items, .rollback, &out);
    var status: std.Io.Writer = .fixed(&buffer);
    try db.migrate(conn, &items, .status, &status);
    try t.expectEqualStrings("applied\t001\npending\t002\n", status.buffered());
    var changed = items;
    changed[0].up = "SELECT 1";
    try t.expectError(error.MigrationDrift, db.migrate(conn, &changed, .up, &out));
    changed = items;
    changed[1].up = "CREATE TABLE example(value TEXT); INVALID SQL";
    try t.expectError(error.Sqlite, db.migrate(conn, &changed, .up, &out));
    try db.migrate(conn, &items, .up, &out);
    try t.expectError(error.MigrationOrder, db.migrate(conn, &.{ items[1], items[0] }, .up, &out));
}

test "a migration added before applied ones runs, and rollback undoes the newest first" {
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    const after = [_]db.Migration{
        .{ .id = "001", .up = "CREATE TABLE items(id INTEGER);", .down = "DROP TABLE items;" },
        .{ .id = "002", .up = "ALTER TABLE items ADD COLUMN name TEXT;", .down = "ALTER TABLE items DROP COLUMN name;" },
        .{ .id = "100", .up = "CREATE TABLE notes(id INTEGER);", .down = "DROP TABLE notes;" },
    };
    const before = [_]db.Migration{ after[0], after[2] };
    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try db.migrate(conn, &before, .up, &out);
    try conn.exec("UPDATE bazig_migrations SET applied_at='2020-01-01 00:00:00'", &.{});
    out = .fixed(&buffer);
    try db.migrate(conn, &after, .status, &out);
    try db.migrate(conn, &after, .up, &out);
    try t.expectError(error.MigrationDrift, db.migrate(conn, &before, .up, &out));
    try db.migrate(conn, &after, .rollback, &out);
    try db.migrate(conn, &after, .up, &out);
    try db.migrate(conn, &after, .reset, &out);
    try db.migrate(conn, &after, .rollback, &out);
    try t.expectEqualStrings("applied\t001\npending\t002\napplied\t100\nApplied 1 migrations\nRolled back 002\nApplied 1 migrations\nReset 3 migrations\nNothing to roll back\n", out.buffered());
}

test "Argon2id account, expiring browser session and explicit logout" {
    const auth = db.auth;
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    try conn.script(auth.schema.up);
    try auth.register(conn, t.io, t.allocator, "writer", "one demo passphrase");
    try t.expectError(error.InvalidCredentials, auth.authenticate(conn, t.io, t.allocator, "writer", "something else"));
    const user = try auth.authenticate(conn, t.io, t.allocator, "writer", "one demo passphrase");
    const guest = try auth.issue(conn, t.io, null, null, 100);
    const prior = (try auth.find(conn, &guest.token, 100)).?;
    try t.expect(prior.user_id == null);
    try t.expect(prior.matches(&guest.csrf));
    const login = try auth.issue(conn, t.io, prior, user, 101);
    try t.expect(try auth.find(conn, &guest.token, 101) == null);
    const session = (try auth.find(conn, &login.token, 101)).?;
    try t.expectEqual(user, session.user_id.?);
    try t.expect(!session.matches(&guest.csrf));
    try t.expect(try auth.find(conn, &login.token, 101 + auth.lifetime) == null);
    try auth.revoke(conn, session);
    try t.expect(try auth.find(conn, &login.token, 102) == null);
}

fn tempDatabase(tmp: *const std.testing.TmpDir, name: []const u8, buffer: []u8) ![]const u8 {
    const len = try tmp.dir.realPath(t.io, buffer);
    return std.fmt.bufPrint(buffer[len..], "{s}/{s}", .{ buffer[0..len], name }) catch |err| switch (err) {
        error.NoSpaceLeft => return error.NameTooLong,
    };
}

fn count(conn: db.Connection, sql: [:0]const u8) !i64 {
    var rows = try conn.query(sql, &.{});
    defer rows.deinit();
    if (!try rows.next()) return error.NoRows;
    return rows.int(0);
}

test "pool opens lazily, reuses and refuses beyond its size" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [1024]u8 = undefined;
    var pool = try db.Pool.init(t.allocator, t.io, try tempDatabase(&tmp, "pool.sqlite", &buffer), .{ .size = 2 });
    defer pool.deinit();
    const first = try pool.acquire();
    const second = try pool.acquire();
    try t.expect(first.handle != second.handle);
    try t.expectError(error.PoolExhausted, pool.acquire());
    pool.release(first);
    const again = try pool.acquire();
    try t.expectEqual(first.handle, again.handle);
    pool.release(again);
    pool.release(second);
    try t.expectError(error.InvalidPoolSize, db.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 2 }));
    try t.expectError(error.InvalidPoolSize, db.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 0 }));
}

test "discard frees the slot and drops connection settings" {
    var pool = try db.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 1 });
    defer pool.deinit();
    {
        const conn = try pool.acquire();
        defer pool.discard(conn);
        try conn.script("PRAGMA foreign_keys=OFF");
        _ = try conn.query("SELECT 1", &.{});
    }
    const fresh = try pool.acquire();
    defer pool.release(fresh);
    try t.expectEqual(1, try count(fresh, "PRAGMA foreign_keys"));
}

test "release rolls back a transaction left open" {
    var pool = try db.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 1 });
    defer pool.deinit();
    const setup = try pool.acquire();
    try setup.exec("CREATE TABLE notes(body TEXT)", &.{});
    pool.release(setup);
    const forgetful = try pool.acquire();
    _ = try forgetful.begin();
    try forgetful.exec("INSERT INTO notes VALUES('lost')", &.{});
    pool.release(forgetful);
    const conn = try pool.acquire();
    defer pool.release(conn);
    try t.expect(!conn.inTransaction());
    try t.expectEqual(0, try count(conn, "SELECT count(*) FROM notes"));
}

extern fn sqlite3_next_stmt(*anyopaque, ?*anyopaque) ?*anyopaque;
extern fn sqlite3_stmt_busy(*anyopaque) c_int;

test "release resets abandoned statements at every stage" {
    var pool = try db.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 1 });
    defer pool.deinit();
    for (0..5) |_| {
        const conn = try pool.acquire();
        defer pool.release(conn);
        var stmt = sqlite3_next_stmt(conn.handle, null);
        while (stmt) |s| : (stmt = sqlite3_next_stmt(conn.handle, s)) try t.expectEqual(0, sqlite3_stmt_busy(s));
        _ = try conn.query("SELECT 1", &.{});
        var done = try conn.db().query("SELECT 2 WHERE 0", &.{});
        try t.expect(!try done.next());
        var active = try conn.db().query("SELECT 3 UNION ALL SELECT 4", &.{});
        try t.expect(try active.next());
    }
}

test "pooled statements are reused without leaking state" {
    var pool = try db.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 1 });
    defer pool.deinit();
    const conn = try pool.acquire();
    defer pool.release(conn);
    try conn.exec("CREATE TABLE tags(id INTEGER PRIMARY KEY, name TEXT UNIQUE)", &.{});
    const insert = "INSERT INTO tags(name) VALUES(?)";
    for ([_][]const u8{ "a", "b" }) |name| try conn.exec(insert, &.{.{ .text = name }});
    try t.expectError(error.Constraint, conn.exec(insert, &.{.{ .text = "a" }}));
    try t.expect(std.mem.find(u8, conn.errorMessage(), "UNIQUE") != null);
    try t.expectError(error.BindingCount, conn.exec(insert, &.{}));
    try conn.exec(insert, &.{.{ .text = "c" }});

    // The same SQL twice at once needs two statements, and both start from the first row.
    const all = "SELECT * FROM tags WHERE id >= ? ORDER BY id";
    for (0..2) |_| {
        var outer = try conn.query(all, &.{.{ .int = 1 }});
        defer outer.deinit();
        try t.expect(try outer.next());
        var inner = try conn.query(all, &.{.{ .int = 2 }});
        defer inner.deinit();
        try t.expect(try inner.next());
        try t.expectEqual(2, try inner.int(0));
        try t.expect(try outer.next());
        try t.expectEqual(2, try outer.int(0));
    }

    // A cached statement follows schema changes.
    try conn.script("ALTER TABLE tags ADD COLUMN color TEXT DEFAULT 'red'");
    var rows = try conn.query(all, &.{.{ .int = 3 }});
    defer rows.deinit();
    try t.expect(try rows.next());
    try t.expectEqual(3, rows.columnCount());
    try t.expectEqualStrings("red", try rows.text(2));

    // Some pragmas only take effect while SQLite prepares them.
    for ([_]i64{ 0, 1, 0, 1 }) |on| {
        try conn.exec(if (on == 1) "PRAGMA foreign_keys = ON" else "PRAGMA foreign_keys = OFF", &.{});
        try t.expectEqual(on, try count(conn, "PRAGMA foreign_keys"));
    }

    var sql: [32]u8 = undefined;
    for (0..100) |n| try t.expectEqual(@as(i64, @intCast(n)), try count(conn, try std.fmt.bufPrintSentinel(&sql, "SELECT {d}", .{n}, 0)));
    var stmts: usize = 0;
    var stmt = sqlite3_next_stmt(conn.handle, null);
    while (stmt) |s| : (stmt = sqlite3_next_stmt(conn.handle, s)) stmts += 1;
    try t.expect(stmts <= 33);
}

test "release leaves SQLite's own full-text statements intact" {
    var pool = try db.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 1 });
    defer pool.deinit();
    {
        const conn = try pool.acquire();
        defer pool.release(conn);
        try conn.script("CREATE VIRTUAL TABLE docs USING fts5(body); INSERT INTO docs VALUES('hello');");
        var rows = try conn.db().query("SELECT body FROM docs WHERE docs MATCH 'hello'", &.{});
        try t.expect(try rows.next());
    }
    const conn = try pool.acquire();
    defer pool.release(conn);
    try conn.db().exec("INSERT INTO docs VALUES('hello again')", &.{});
    try t.expectEqual(2, try count(conn, "SELECT COUNT(*) FROM docs WHERE docs MATCH 'hello'"));
}

test "file pools use WAL" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [1024]u8 = undefined;
    var pool = try db.Pool.init(t.allocator, t.io, try tempDatabase(&tmp, "wal.sqlite", &buffer), .{ .size = 1 });
    defer pool.deinit();
    const conn = try pool.acquire();
    defer pool.release(conn);
    var rows = try conn.query("PRAGMA journal_mode", &.{});
    defer rows.deinit();
    try t.expect(try rows.next());
    try t.expectEqualStrings("wal", try rows.text(0));
}

fn poolLifecycle(gpa: std.mem.Allocator) !void {
    var pool = try db.Pool.init(gpa, t.io, ":memory:", .{ .size = 1 });
    defer pool.deinit();
    const conn = try pool.acquire();
    defer pool.release(conn);
    var first = try conn.query("SELECT 1", &.{});
    defer first.deinit();
    var second = try conn.db().query("SELECT 2", &.{});
    defer second.deinit();
    try t.expect(try second.next());
    try t.expectEqual(2, try second.int(0));
}

test "pool and overlapping queries clean up on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, poolLifecycle, .{});
}

fn insertMany(pool: *db.Pool, id: i64) !void {
    for (0..25) |n| {
        const conn = try pool.acquire();
        defer pool.release(conn);
        var tx = try conn.begin();
        defer tx.deinit();
        try conn.exec("INSERT INTO hits VALUES(?,?)", &.{ .{ .int = id }, .{ .int = @intCast(n) } });
        try tx.commit();
    }
}

fn worker(pool: *db.Pool, id: i64, failed: *std.atomic.Value(bool)) void {
    insertMany(pool, id) catch failed.store(true, .monotonic);
}

test "concurrent workers share a file pool" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [1024]u8 = undefined;
    var pool = try db.Pool.init(t.allocator, t.io, try tempDatabase(&tmp, "shared.sqlite", &buffer), .{ .size = 4 });
    defer pool.deinit();
    const setup = try pool.acquire();
    try setup.exec("CREATE TABLE hits(worker INTEGER, n INTEGER)", &.{});
    pool.release(setup);
    var failed: std.atomic.Value(bool) = .init(false);
    var group: std.Io.Group = .init;
    for (0..4) |id| try group.concurrent(t.io, worker, .{ &pool, @as(i64, @intCast(id)), &failed });
    try group.await(t.io);
    try t.expect(!failed.load(.monotonic));
    const conn = try pool.acquire();
    defer pool.release(conn);
    try t.expectEqual(100, try count(conn, "SELECT count(*) FROM hits"));
}

const family = [_]db.Migration{
    .{ .id = "001_parents", .up = "CREATE TABLE parents(id INTEGER PRIMARY KEY);", .down = "DROP TABLE parents;" },
    .{ .id = "002_children", .up = "CREATE TABLE children(parent INTEGER NOT NULL REFERENCES parents(id));", .down = "DROP TABLE children;" },
};

fn addFamily(conn: db.Connection) !void {
    try conn.exec("INSERT INTO parents(id) VALUES(1)", &.{});
    try conn.exec("INSERT INTO children(parent) VALUES(1)", &.{});
}

test "reset runs down scripts in reverse" {
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try db.migrate(conn, &family, .up, &out);
    try addFamily(conn);
    var reset: std.Io.Writer = .fixed(&buffer);
    try db.migrate(conn, &family, .reset, &reset);
    try t.expectEqualStrings("Reset 2 migrations\n", reset.buffered());
    try t.expectEqual(0, try count(conn, "SELECT count(*) FROM sqlite_schema WHERE name IN ('parents','children')"));
    try t.expectEqual(0, try count(conn, "SELECT count(*) FROM bazig_migrations"));
}

test "fresh drops unmanaged tables and views, then applies everything" {
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try db.migrate(conn, &family, .up, &out);
    try addFamily(conn);
    try conn.script("CREATE TABLE stray(x); CREATE VIEW stray_view AS SELECT x FROM stray; CREATE VIRTUAL TABLE search USING fts5(body);");
    var edited = family;
    edited[0].down = "DROP TABLE IF EXISTS parents;";
    var fresh: std.Io.Writer = .fixed(&buffer);
    try db.migrate(conn, &edited, .fresh, &fresh);
    try t.expectEqualStrings("Dropped 6 objects\nApplied 2 migrations\n", fresh.buffered());
    try t.expectEqual(3, try count(conn, "SELECT count(*) FROM sqlite_schema WHERE type = 'table'"));
    try t.expectEqual(0, try count(conn, "SELECT count(*) FROM children"));
    try t.expectEqual(2, try count(conn, "SELECT count(*) FROM bazig_migrations"));
}

const Seeds = struct {
    fn parent(seed: db.Seed) !void {
        try seed.conn.exec("INSERT INTO parents(id) VALUES(1)", &.{});
    }

    fn broken(seed: db.Seed) !void {
        try seed.conn.exec("INSERT INTO parents(id) VALUES(2)", &.{});
        return error.SeedFailed;
    }
};

test "seeders run in one transaction" {
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try db.migrate(conn, &family, .up, &out);
    var failed: std.Io.Writer = .fixed(&buffer);
    try t.expectError(error.SeedFailed, db.seed(conn, t.io, t.allocator, &.{
        .{ .name = "parent", .run = Seeds.parent },
        .{ .name = "broken", .run = Seeds.broken },
    }, &failed));
    try t.expectEqual(0, failed.buffered().len);
    try t.expectEqual(0, try count(conn, "SELECT count(*) FROM parents"));
    var seeded: std.Io.Writer = .fixed(&buffer);
    try db.seed(conn, t.io, t.allocator, &.{.{ .name = "parent", .run = Seeds.parent }}, &seeded);
    try t.expectEqualStrings("Seeded parent\n", seeded.buffered());
    try t.expectEqual(1, try count(conn, "SELECT count(*) FROM parents"));
}

test {
    _ = @import("auth.zig");
}

test "commands back up databases and create users from standard input" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [1024]u8 = undefined;
    const path = try tempDatabase(&tmp, "app.sqlite", &buffer);
    var backup_buffer: [1024]u8 = undefined;
    const backup = try tempDatabase(&tmp, "backup.sqlite", &backup_buffer);
    const options: db.commands.Options = .{ .io = t.io, .gpa = t.allocator, .path = path, .migrations = &.{db.auth.schema}, .seeders = &.{} };
    var output: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&output);
    var empty: std.Io.Reader = .fixed("");
    try db.commands.run(options, &.{"migrate"}, &out, &empty);
    var password: std.Io.Reader = .fixed("a long passphrase\r\n");
    try db.commands.run(options, &.{ "user:create", "writer" }, &out, &password);
    try db.commands.run(options, &.{ "db:backup", backup }, &out, &empty);
    try t.expect(std.mem.find(u8, out.buffered(), "Applied 1 migrations\nCreated user writer\nBacked up to ") != null);
    try t.expect(std.mem.endsWith(u8, out.buffered(), "backup.sqlite\n"));
    try t.expectError(error.CommandFailed, db.commands.run(options, &.{ "db:backup", backup }, &out, &empty));
    try t.expectError(error.CommandFailed, db.commands.run(options, &.{"db:unknown"}, &out, &empty));
    var short: std.Io.Reader = .fixed("short\n");
    try t.expectError(error.CommandFailed, db.commands.run(options, &.{ "user:create", "second" }, &out, &short));
    try t.expect(db.commands.known("db:backup") and db.commands.known("user:create") and !db.commands.known("serve"));
    var copy = try db.Connection.open(try std.fmt.bufPrintSentinel(&output, "{s}", .{backup}, 0), .{});
    defer copy.close();
    try t.expectEqual(1, try db.auth.authenticate(copy, t.io, t.allocator, "writer", "a long passphrase"));
}
