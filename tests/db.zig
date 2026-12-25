const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const transfer = @import("transfer.zig");

test "dialect quoting and placeholders match sqlite, postgres and mysql" {
    var buf: [64]u8 = undefined;
    {
        var w: std.Io.Writer = .fixed(&buf);
        try db.Dialect.sqlite.quoteIdent(&w, "my\"col");
        try t.expectEqualStrings("\"my\"\"col\"", w.buffered());
    }
    {
        var w: std.Io.Writer = .fixed(&buf);
        try db.Dialect.postgres.quoteIdent(&w, "my\"col");
        try t.expectEqualStrings("\"my\"\"col\"", w.buffered());
    }
    {
        var w: std.Io.Writer = .fixed(&buf);
        try db.Dialect.mysql.quoteIdent(&w, "my`col");
        try t.expectEqualStrings("`my``col`", w.buffered());
    }
    {
        var w: std.Io.Writer = .fixed(&buf);
        try db.Dialect.postgres.placeholder(&w, 3);
        try t.expectEqualStrings("$3", w.buffered());
    }
    {
        var w: std.Io.Writer = .fixed(&buf);
        try db.Dialect.sqlite.placeholder(&w, 3);
        try db.Dialect.mysql.placeholder(&w, 4);
        try t.expectEqualStrings("??", w.buffered());
    }
    try t.expect(db.Dialect.sqlite.supportsReturning() and db.Dialect.postgres.supportsReturning() and !db.Dialect.mysql.supportsReturning());
    try t.expect(db.Dialect.sqlite.transactionalDdl() and db.Dialect.postgres.transactionalDdl() and !db.Dialect.mysql.transactionalDdl());
}

fn sqliteBridgeBasics(gpa: std.mem.Allocator) !void {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    const conn = raw.db();
    try t.expectEqual(db.Dialect.sqlite, conn.dialect);
    try conn.script("CREATE TABLE items(id INTEGER PRIMARY KEY, flag INTEGER NOT NULL, label TEXT, score REAL, data BLOB);");
    try conn.exec(
        "INSERT INTO items(flag, label, score, data) VALUES(?, ?, ?, ?)",
        &.{ .{ .bool = true }, .{ .text = "hello" }, .{ .real = 2.5 }, .{ .blob = "a\x00b" } },
    );
    try t.expectEqual(1, conn.changes());
    try t.expectEqual(1, conn.lastInsertRowId());

    var rows = try conn.query("SELECT id, flag, label, score, data, NULL AS empty FROM items WHERE flag = ?", &.{.{ .bool = true }});
    defer rows.deinit();
    try t.expectEqual(6, rows.columnCount());
    try t.expectEqualStrings("label", try rows.columnName(2));
    try t.expectEqualStrings("empty", try rows.columnName(5));
    try t.expect(try rows.next());
    try t.expectEqual(1, try rows.int(0));
    try t.expect(try rows.boolean(1));
    const copied = try gpa.dupe(u8, try rows.text(2));
    defer gpa.free(copied);
    try t.expectEqual(2.5, try rows.real(3));
    try t.expectEqualSlices(u8, "a\x00b", try rows.blob(4));
    try t.expect(try rows.isNull(5));
    try t.expectError(error.ColumnType, rows.int(2));
    try t.expectError(error.ColumnRange, rows.int(99));
    try t.expect(!try rows.next());
    try t.expectEqualStrings("hello", copied);
    try t.expectError(error.NoCurrentRow, rows.int(0));
}

test "isLoopbackHost trusts localhost and loopback literals only" {
    for ([_][]const u8{ "localhost", "LocalHost", "127.0.0.1", "127.8.9.10", "::1", "[::1]", "::ffff:127.0.0.1" }) |host|
        try t.expect(db.isLoopbackHost(host));
    for ([_][]const u8{ "", "db.example.com", "app.localhost", "localhost.example.com", "10.0.0.5", "128.0.0.1", "0.0.0.0", "::", "2130706433", "127.1" }) |host|
        try t.expect(!db.isLoopbackHost(host));
}

test "mayRevealPassword needs verified TLS, a loopback host or an explicit opt-in" {
    try t.expect(db.mayRevealPassword("db.example.com", .verify_full, false));
    try t.expect(!db.mayRevealPassword("db.example.com", .require, false));
    try t.expect(!db.mayRevealPassword("10.0.0.5", .disable, false));
    try t.expect(db.mayRevealPassword("10.0.0.5", .disable, true));
    try t.expect(db.mayRevealPassword("localhost", .disable, false));
    try t.expect(db.mayRevealPassword("127.0.0.1", .require, false));
}

test "bazig_db.Conn dispatches through SQLite with zero leaks" {
    try t.checkAllAllocationFailures(t.allocator, sqliteBridgeBasics, .{});
}

test "transactions and nested savepoints roll back cleanly" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    const conn = raw.db();
    try conn.exec("CREATE TABLE log(msg TEXT NOT NULL)", &.{});

    var tx = try conn.begin();
    defer tx.deinit();
    try t.expect(conn.inTransaction());
    try conn.exec("INSERT INTO log(msg) VALUES(?)", &.{.{ .text = "outer" }});

    {
        var sp = try conn.savepoint("inner_fail");
        defer sp.deinit();
        try conn.exec("INSERT INTO log(msg) VALUES(?)", &.{.{ .text = "rolled_back" }});
    }
    {
        var sp = try conn.savepoint("inner_ok");
        defer sp.deinit();
        try conn.exec("INSERT INTO log(msg) VALUES(?)", &.{.{ .text = "kept" }});
        try sp.release();
    }
    try t.expectError(error.InvalidSql, conn.savepoint("bad name; DROP TABLE log"));
    try tx.commit();
    try t.expect(!conn.inTransaction());

    var rows = try conn.query("SELECT msg FROM log ORDER BY rowid", &.{});
    defer rows.deinit();
    try t.expect(try rows.next());
    try t.expectEqualStrings("outer", try rows.text(0));
    try t.expect(try rows.next());
    try t.expectEqualStrings("kept", try rows.text(0));
    try t.expect(!try rows.next());
}

test "generic pool accepts pointer connections without a fault hook" {
    const Driver = struct {
        pub const Config = *u8;
        pub const Connection = *u8;

        pub fn open(_: std.mem.Allocator, _: std.Io, cfg: Config) !Connection {
            return cfg;
        }
        pub fn reset(_: *Connection) bool {
            return true;
        }
        pub fn close(_: *Connection) void {}
    };
    var value: u8 = 0;
    var pool = try db.Pool(Driver).init(t.allocator, t.io, &value, .{ .size = 1 });
    defer pool.deinit();
    const conn = try pool.acquire();
    defer pool.release(conn);
    try t.expectEqual(&value, conn);
}

const FakeDriver = struct {
    pub const Config = struct {
        opened: *std.atomic.Value(usize),
        closed: *std.atomic.Value(usize),
        fail_reset: *std.atomic.Value(bool),
    };

    pub const Connection = struct {
        id: usize,
        cfg: Config,
    };

    pub fn open(_: std.mem.Allocator, _: std.Io, cfg: Config) !Connection {
        const id = cfg.opened.fetchAdd(1, .monotonic) + 1;
        return .{ .id = id, .cfg = cfg };
    }

    pub fn close(conn: *Connection) void {
        _ = conn.cfg.closed.fetchAdd(1, .monotonic);
    }

    pub fn reset(conn: *Connection) bool {
        return !conn.cfg.fail_reset.load(.acquire);
    }
};

fn releaser(pool: *db.Pool(FakeDriver), conn: FakeDriver.Connection, io: std.Io) void {
    io.sleep(.fromMilliseconds(30), .awake) catch {};
    pool.release(conn);
}

test "generic pool waits up to acquire_timeout_ms, discards broken handles and handles cancellation" {
    var opened: std.atomic.Value(usize) = .init(0);
    var closed: std.atomic.Value(usize) = .init(0);
    var fail_reset: std.atomic.Value(bool) = .init(false);
    const cfg: FakeDriver.Config = .{ .opened = &opened, .closed = &closed, .fail_reset = &fail_reset };

    var pool = try db.Pool(FakeDriver).init(t.allocator, t.io, cfg, .{ .size = 1, .acquire_timeout_ms = 500 });
    defer pool.deinit();

    const first = try pool.acquire();
    try t.expectEqual(1, first.id);
    var waiter = try t.io.concurrent(releaser, .{ &pool, first, t.io });
    defer waiter.cancel(t.io);
    const reused = try pool.acquire();
    try t.expectEqual(1, reused.id);

    var fast = try db.Pool(FakeDriver).init(t.allocator, t.io, cfg, .{ .size = 1, .acquire_timeout_ms = 20 });
    defer fast.deinit();
    const held = try fast.acquire();
    defer fast.release(held);
    try t.expectError(error.PoolExhausted, fast.acquire());

    var immediate = try db.Pool(FakeDriver).init(t.allocator, t.io, cfg, .{ .size = 1, .acquire_timeout_ms = 0 });
    defer immediate.deinit();
    const held2 = try immediate.acquire();
    defer immediate.release(held2);
    try t.expectError(error.PoolExhausted, immediate.acquire());

    fail_reset.store(true, .release);
    pool.release(reused);
    try t.expectEqual(1, closed.load(.monotonic));
    fail_reset.store(false, .release);
    const fresh = try pool.acquire();
    try t.expect(fresh.id != reused.id);
    pool.release(fresh);
}

fn poolAllocLifecycle(gpa: std.mem.Allocator) !void {
    var opened: std.atomic.Value(usize) = .init(0);
    var closed: std.atomic.Value(usize) = .init(0);
    var fail_reset: std.atomic.Value(bool) = .init(false);
    var pool = try db.Pool(FakeDriver).init(gpa, t.io, .{ .opened = &opened, .closed = &closed, .fail_reset = &fail_reset }, .{ .size = 2 });
    defer pool.deinit();
    const conn = try pool.acquire();
    pool.release(conn);
}

test "generic pool cleans up on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, poolAllocLifecycle, .{});
}

fn openSqlite(faults: *bazig.testing.Faults) !sqlite.Pool {
    return sqlite.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 1, .faults = faults });
}

test "sweep accepts an atomic transfer and names each fault that loses money" {
    try transfer.exercise(sqlite.Pool, openSqlite);
}

const Audited = struct {
    base: transfer.Transfer(sqlite.Pool, openSqlite, true),

    pub fn init(c: *Audited, faults: *bazig.testing.Faults) !void {
        try c.base.init(faults);
    }
    pub fn deinit(c: *Audited) void {
        c.base.deinit();
    }
    /// Two borrows: the second one must get a working connection after the first was dropped.
    pub fn act(c: *Audited) !void {
        c.once() catch return c.once();
    }
    fn once(c: *Audited) !void {
        const raw = try c.base.pool.acquire();
        defer c.base.pool.release(raw);
        const conn = raw.db();
        var tx = try conn.begin();
        defer tx.deinit();
        var sp = try conn.savepoint("audit");
        defer sp.deinit();
        var rows = try conn.query("INSERT INTO bazig_sweep VALUES(3, 0) RETURNING id", &.{});
        while (try rows.next()) {}
        rows.deinit();
        try sp.release();
        try tx.commit();
    }
    pub fn check(c: *Audited) !void {
        const raw = try c.base.pool.acquire();
        defer c.base.pool.release(raw);
        var rows = try raw.db().query("SELECT COUNT(*) FROM bazig_sweep WHERE id=3", &.{});
        defer rows.deinit();
        if (!try rows.next() or try rows.int(0) != 1) return error.RetryFailed;
    }
};

test "sweep reopens a dropped connection on the next acquire and unwinds savepoints" {
    try bazig.testing.sweep(Audited, .{ .faults = &.{ .busy, .dropped, .reply_lost } });
}

test "a crash also fails the retry, and a sweep without faults proves nothing" {
    var buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try t.expectError(error.SweepFailed, bazig.testing.sweep(Audited, .{ .faults = &.{.crash}, .report = &out }));
    try t.expect(std.mem.endsWith(u8, out.buffered(), "sweep: 5 of 5 faults broke the case\n"));
    try t.expectError(error.NothingToFail, bazig.testing.sweep(Audited, .{ .faults = &.{} }));
}

test "sweep refuses a case that cannot fail and returns errors that need no fault" {
    const Idle = struct {
        pub fn init(_: *@This(), _: *bazig.testing.Faults) !void {}
        pub fn deinit(_: *@This()) void {}
        pub fn act(_: *@This()) !void {}
        pub fn check(_: *@This()) !void {}
    };
    try t.expectError(error.NothingToFail, bazig.testing.sweep(Idle, .{}));
    const Broken = struct {
        pub fn init(_: *@This(), _: *bazig.testing.Faults) !void {}
        pub fn deinit(_: *@This()) void {}
        pub fn act(_: *@This()) !void {
            return error.BadRequest;
        }
        pub fn check(_: *@This()) !void {}
    };
    try t.expectError(error.BadRequest, bazig.testing.sweep(Broken, .{}));
}

/// Holds one connection directly, as a queue worker does, behind a `Tracker`.
const Held = struct {
    raw: sqlite.Connection,
    tracker: db.Tracker,

    pub fn init(c: *Held, faults: *bazig.testing.Faults) !void {
        c.raw = try sqlite.Connection.open(":memory:", .{});
        errdefer c.raw.close();
        var conn = c.raw.db();
        try conn.script("CREATE TABLE items(id INTEGER PRIMARY KEY)");
        conn.faults = faults;
        c.tracker = .init(t.allocator, conn, .{});
    }
    pub fn deinit(c: *Held) void {
        c.tracker.deinit();
        c.raw.close();
    }
    pub fn act(c: *Held) !void {
        var tx = try c.tracker.conn().begin();
        defer tx.deinit();
        try tx.conn.exec("INSERT INTO items VALUES(1)", &.{});
        try tx.conn.exec("INSERT INTO items VALUES(2)", &.{});
        try tx.commit();
    }
    pub fn check(c: *Held) !void {
        if (c.raw.inTransaction()) return error.TransactionLeftOpen;
        {
            var tx = try c.tracker.conn().begin();
            tx.deinit();
        }
        if (c.raw.inTransaction()) return error.RollbackSkipped;
        var rows = try c.raw.query("SELECT COUNT(*) FROM items", &.{});
        defer rows.deinit();
        if (!try rows.next() or try rows.int(0) == 1) return error.HalfWritten;
    }
};

test "sweep covers a directly held connection behind a Tracker and restores it for check" {
    try bazig.testing.sweep(Held, .{});
}

test "sweep reports a case whose calls change between runs" {
    const Unsteady = struct {
        var runs: usize = 0;
        held: Held,
        pub fn init(c: *@This(), faults: *bazig.testing.Faults) !void {
            try c.held.init(faults);
        }
        pub fn deinit(c: *@This()) void {
            c.held.deinit();
        }
        pub fn act(c: *@This()) !void {
            runs += 1;
            if (runs == 1) try c.held.act();
        }
        pub fn check(_: *@This()) !void {}
    };
    try t.expectError(error.StepsChanged, bazig.testing.sweep(Unsteady, .{}));
}

test "SQLite refuses a statement that would run while rows are open" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try @import("open_rows.zig").exercise(raw.db());
}

test "statements that FTS5 prepares for itself do not count as open rows" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    const conn = raw.db();
    try conn.script("CREATE VIRTUAL TABLE docs USING fts5(body)");
    var tx = try conn.begin();
    defer tx.deinit();
    var body: [4000]u8 = @splat('a');
    for (0..60) |i| {
        const word = try std.fmt.bufPrint(&body, "word{d} shared ", .{i});
        body[word.len..][0..8].* = "padding ".*;
        try conn.exec("INSERT INTO docs(body) VALUES(?)", &.{.{ .text = &body }});
        var rows = try conn.query("SELECT rowid FROM docs WHERE docs MATCH 'shared' ORDER BY rank", &.{});
        try t.expect(try rows.next());
        rows.deinit();
    }
    try conn.exec("UPDATE docs SET body='shared' WHERE rowid=1", &.{});
    try conn.exec("DELETE FROM docs WHERE rowid=2", &.{});
    try tx.commit();
    try conn.exec("INSERT INTO docs(docs) VALUES('optimize')", &.{});
}

test "a pooled SQLite connection drops the rows its borrower left open" {
    var pool = try sqlite.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 1 });
    defer pool.deinit();
    try @import("open_rows.zig").exercisePool(&pool);
}

test "sweep rolls back on reply_lost even when the underlying call returns an error" {
    const Duplicate = struct {
        raw: sqlite.Connection,

        pub fn init(c: *@This(), faults: *bazig.testing.Faults) !void {
            c.raw = try sqlite.Connection.open(":memory:", .{});
            errdefer c.raw.close();
            try c.raw.db().script("CREATE TABLE items(id INTEGER PRIMARY KEY); INSERT INTO items VALUES(1);");
            c.raw.faults = faults;
        }
        pub fn deinit(c: *@This()) void {
            c.raw.close();
        }
        pub fn act(c: *@This()) !void {
            const conn = c.raw.db();
            var tx = try conn.begin();
            defer tx.deinit();
            try conn.exec("INSERT INTO items VALUES(2)", &.{});
            conn.exec("INSERT INTO items VALUES(1)", &.{}) catch |err| switch (err) {
                error.Constraint => {},
                else => return err,
            };
            try tx.commit();
        }
        pub fn check(c: *@This()) !void {
            if (c.raw.inTransaction()) return error.TransactionLeftOpen;
            var rows = try c.raw.query("SELECT COUNT(*) FROM items", &.{});
            defer rows.deinit();
            if (!try rows.next() or (try rows.int(0) != 1 and try rows.int(0) != 2)) return error.BadCount;
        }
    };
    try bazig.testing.sweep(Duplicate, .{});
}

test "Tracker does not count statements refused for open rows and allows savepoint rollback" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try raw.db().script("CREATE TABLE items(id INTEGER PRIMARY KEY); INSERT INTO items VALUES(1), (2);");

    var tracker = db.Tracker.init(t.allocator, raw.db(), .{});
    defer tracker.deinit();
    const conn = tracker.conn();

    var tx = try conn.begin();
    defer tx.deinit();
    var sp = try conn.savepoint("s1");
    defer sp.deinit();
    try conn.exec("INSERT INTO items VALUES(3)", &.{});
    var rows = try conn.query("SELECT id FROM items ORDER BY id", &.{});
    defer rows.deinit();
    try t.expect(try rows.next());
    try tracker.expectQueryCount(2);
    try t.expectError(error.RowsOpen, conn.exec("INSERT INTO items VALUES(4)", &.{}));
    try tracker.expectQueryCount(2);
    try sp.rollback();
    try tx.rollback();
}

test "sweep unwinds a savepoint behind Tracker without faulting rollback" {
    const TrackedSavepoint = struct {
        raw: sqlite.Connection,
        tracker: db.Tracker,
        rollback_failed: bool = false,

        pub fn init(c: *@This(), faults: *bazig.testing.Faults) !void {
            c.raw = try sqlite.Connection.open(":memory:", .{});
            errdefer c.raw.close();
            var conn = c.raw.db();
            try conn.script("CREATE TABLE items(id INTEGER PRIMARY KEY)");
            conn.faults = faults;
            c.tracker = .init(t.allocator, conn, .{});
            c.rollback_failed = false;
        }
        pub fn deinit(c: *@This()) void {
            c.tracker.deinit();
            c.raw.close();
        }
        pub fn act(c: *@This()) !void {
            const conn = c.tracker.conn();
            var tx = try conn.begin();
            defer tx.deinit();
            var sp = try conn.savepoint("inner");
            defer sp.deinit();
            try conn.exec("INSERT INTO items VALUES(1)", &.{});
            sp.rollback() catch |err| {
                c.rollback_failed = true;
                return err;
            };
            try tx.commit();
        }
        pub fn check(c: *@This()) !void {
            if (c.rollback_failed) return error.RollbackFailed;
            if (c.raw.inTransaction()) return error.TransactionLeftOpen;
            var rows = try c.raw.query("SELECT COUNT(*) FROM items", &.{});
            defer rows.deinit();
            if (!try rows.next() or try rows.int(0) != 0) return error.Leak;
        }
    };
    try bazig.testing.sweep(TrackedSavepoint, .{});
}

test "Sandbox refuses statements with open rows and still allows rollback" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try raw.db().script("CREATE TABLE items(id INTEGER PRIMARY KEY); INSERT INTO items VALUES(1), (2);");

    var sb = try db.testing.Sandbox.begin(raw.db());
    defer sb.deinit();
    const conn = sb.conn();

    var tx = try conn.begin();
    defer tx.deinit();
    try conn.exec("INSERT INTO items VALUES(3)", &.{});
    var rows = try conn.query("SELECT id FROM items ORDER BY id", &.{});
    defer rows.deinit();
    try t.expect(try rows.next());
    try t.expectError(error.RowsOpen, conn.exec("INSERT INTO items VALUES(4)", &.{}));
    try tx.rollback();
}

const rsa_1024_certificate =
    \\MIIB5TCCAU6gAwIBAgIUQMHSA+LFlIht1wGAjp0TXsIhANgwDQYJKoZIhvcNAQELBQAwFDESMBAGA1UEAwwJbG9jYWxob3N0
    \\MCAXDTI2MTIyNTE4MDc0NVoYDzIxMjYxMjAxMTgwNzQ1WjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwgZ8wDQYJKoZIhvcNAQEB
    \\BQADgY0AMIGJAoGBALgyjJc1GiUow5BXQXCBTpuaKyMElwpha22BEX9g6gZVrtKr+uW/7X9OLdDWjpJmgXvRbthmjd9TempO
    \\dd+3oS7oNms3h/Gl8SNI415HsXScrw5r+nCVGQBMq9fyu+a200ujNpCyRjXZw+ROKH2UqgsDFwsoZCXZbivTlzQCMdkhAgMB
    \\AAGjMjAwMB0GA1UdDgQWBBRf/2Ri1RLLAtt3F+zwA0E0pV6lWjAPBgNVHRMBAf8EBTADAQH/MA0GCSqGSIb3DQEBCwUAA4GB
    \\AHYzfw8DfTosNt/3jkP1/Q6JQcio+9zbln+0Aegp/+9akiPU0jgl0biVe7MHnAW7isCArepH5JcLNUGV1gkEomRJ+3X5TAXw
    \\Z1gOYBhYEYL3G0BNzYUJqXl45bhTsUNaPe2XMbdg79fexAbLg8zaqebt2k54P0KWJhlCNcGJGqBg
;

fn writeHandshake(w: *std.Io.Writer, kind: std.crypto.tls.HandshakeType, body: []const u8) !void {
    const tls = std.crypto.tls;
    try w.writeAll(&[_]u8{@backingInt(tls.ContentType.handshake)} ++ &tls.int(u16, @backingInt(tls.ProtocolVersion.tls_1_2)));
    try w.writeInt(u16, @intCast(body.len + 4), .big);
    try w.writeByte(@backingInt(kind));
    try w.writeInt(u24, @intCast(body.len), .big);
    try w.writeAll(body);
}

fn oversizedSignatureServer(listener: *std.Io.net.Server, io: std.Io) !void {
    const tls = std.crypto.tls;
    const stream = try listener.accept(io);
    defer stream.close(io);
    var wbuf: [1024]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    const out = &writer.interface;

    const random: [32]u8 = @splat(0x11);
    const no_session: [1]u8 = .{0};
    const cipher = tls.int(u16, @backingInt(tls.CipherSuite.ECDHE_RSA_WITH_AES_128_GCM_SHA256));
    const no_compression: [1]u8 = .{0};
    const no_extensions = tls.int(u16, 0);
    try writeHandshake(out, .server_hello, &(tls.int(u16, @backingInt(tls.ProtocolVersion.tls_1_2)) ++ random ++ no_session ++ cipher ++ no_compression ++ no_extensions));

    var body: [9000]u8 = undefined;
    const decoder = std.base64.standard.decoderWithIgnore("\n");
    const cert_len = try decoder.decode(body[6..], rsa_1024_certificate);
    std.mem.writeInt(u24, body[0..3], @intCast(cert_len + 3), .big);
    std.mem.writeInt(u24, body[3..6], @intCast(cert_len), .big);
    try writeHandshake(out, .certificate, body[0 .. 6 + cert_len]);

    const named_curve: [1]u8 = .{3};
    const key: [32]u8 = @splat(0x09);
    const signature: [8000]u8 = @splat(0x41);
    try writeHandshake(out, .server_key_exchange, &(named_curve ++ tls.int(u16, @backingInt(tls.NamedGroup.x25519)) ++ [1]u8{key.len} ++ key ++
        tls.int(u16, @backingInt(tls.SignatureScheme.rsa_pkcs1_sha256)) ++ tls.int(u16, signature.len) ++ signature));
    try out.flush();
    var rbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    _ = try reader.interface.discardRemaining();
}

test "a TLS server cannot send a signature longer than its RSA key" {
    var listener = try (try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(t.io, .{});
    defer listener.deinit(t.io);
    var task = try t.io.concurrent(oversizedSignatureServer, .{ &listener, t.io });
    defer task.cancel(t.io) catch {};
    const transport = try db.Transport.connect(t.allocator, t.io, "127.0.0.1", listener.socket.address.getPort(), 0, true);
    defer transport.close(t.allocator, t.io);
    try t.expectError(error.InvalidSignature, transport.upgradeTls(t.allocator, t.io, "127.0.0.1", .require));
}
