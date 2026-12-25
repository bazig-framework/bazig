const std = @import("std");
const t = std.testing;
const db = @import("bazig_db");
const pg = @import("bazig_postgres");

test "SCRAM-SHA-256 RFC 7677 test vector and server signature verification" {
    var client = pg.scram.Client.initWithNonce("rOprNGfwEbeRWgbNEkqO");
    var first_buf: [256]u8 = undefined;
    const first = try client.firstMessage("user", &first_buf);
    try t.expectEqualStrings("n,,n=user,r=rOprNGfwEbeRWgbNEkqO", first);

    const server_first = "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096";
    var final_buf: [256]u8 = undefined;
    const final_msg = try client.step("pencil", server_first, &final_buf);
    try t.expectEqualStrings(
        "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=",
        final_msg,
    );
    try client.verifyServerFinal("v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=");
    try t.expectError(error.AuthFailed, client.verifyServerFinal("v=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="));
    try t.expectError(error.Protocol, client.verifyServerFinal("e=invalid-proof"));
}

test "postgres URL parser reads allow_insecure_auth" {
    var cfg = try pg.Config.parseUrl(t.allocator, "postgres://u:p@db.example.com/app?sslmode=require&allow_insecure_auth=true");
    defer cfg.deinit(t.allocator);
    try t.expect(cfg.allow_insecure_auth);
    var cloned = try cfg.clone(t.allocator);
    defer cloned.deinit(t.allocator);
    try t.expect(cloned.allow_insecure_auth);
    var default = try pg.Config.parseUrl(t.allocator, "postgres://u:p@db.example.com/app");
    defer default.deinit(t.allocator);
    try t.expect(!default.allow_insecure_auth);
    try t.expectError(error.InvalidUrl, pg.Config.parseUrl(t.allocator, "postgres://u:p@db.example.com/app?allow_insecure_auth=yes"));
}

test "postgres URL parser handles credentials, port, database and sslmode" {
    var cfg = try pg.Config.parseUrl(t.allocator, "postgres://alice:p%40ss@db.example.com:5433/journal?sslmode=verify-full");
    defer cfg.deinit(t.allocator);
    try t.expectEqualStrings("db.example.com", cfg.host);
    try t.expectEqual(@as(u16, 5433), cfg.port);
    try t.expectEqualStrings("alice", cfg.user);
    try t.expectEqualStrings("p@ss", cfg.password);
    try t.expectEqualStrings("journal", cfg.database);
    try t.expectEqual(pg.SslMode.verify_full, cfg.sslmode);

    var simple = try pg.Config.parseUrl(t.allocator, "postgresql://localhost/app?sslmode=require");
    defer simple.deinit(t.allocator);
    try t.expectEqualStrings("localhost", simple.host);
    try t.expectEqual(@as(u16, 5432), simple.port);
    try t.expectEqualStrings("app", simple.database);
    try t.expectEqual(pg.SslMode.require, simple.sslmode);
}

fn writeMsg(w: *std.Io.Writer, tag: u8, payload: []const u8) !void {
    try w.writeByte(tag);
    try w.writeInt(u32, @intCast(payload.len + 4), .big);
    try w.writeAll(payload);
}

fn readFrontendMsg(r: *std.Io.Reader, buf: []u8) !struct { tag: u8, payload: []const u8 } {
    const tag = try r.takeByte();
    const len = try r.takeInt(u32, .big);
    const n = len - 4;
    try r.readSliceAll(buf[0..n]);
    return .{ .tag = tag, .payload = buf[0..n] };
}

fn mockPgServer(listener: *std.Io.net.Server, io: std.Io) void {
    const stream = listener.accept(io) catch return;
    defer stream.close(io);
    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var writer = stream.writer(io, &wbuf);
    const in = &reader.interface;
    const out = &writer.interface;

    const startup_len = in.takeInt(u32, .big) catch return;
    var scratch: [2048]u8 = undefined;
    in.readSliceAll(scratch[0 .. startup_len - 4]) catch return;

    const cleartext_password = 3;
    var auth_req: [4]u8 = undefined;
    std.mem.writeInt(u32, &auth_req, cleartext_password, .big);
    writeMsg(out, 'R', &auth_req) catch return;
    out.flush() catch return;

    const pwd = readFrontendMsg(in, &scratch) catch return;
    if (pwd.tag != 'p' or !std.mem.eql(u8, pwd.payload, "secret\x00")) {
        writeMsg(out, 'E', "SERROR\x00C28P01\x00Mpassword authentication failed\x00\x00") catch return;
        out.flush() catch return;
        return;
    }

    var ok: [4]u8 = undefined;
    std.mem.writeInt(u32, &ok, 0, .big);
    writeMsg(out, 'R', &ok) catch return;
    writeMsg(out, 'Z', "I") catch return;
    out.flush() catch return;

    for (0..2) |_| {
        var saw_sync = false;
        while (!saw_sync) {
            const msg = readFrontendMsg(in, &scratch) catch return;
            if (msg.tag == 'S') saw_sync = true;
        }

        writeMsg(out, '1', "") catch return;
        writeMsg(out, '2', "") catch return;
        var desc: [256]u8 = undefined;
        var dw: std.Io.Writer = .fixed(&desc);
        dw.writeInt(u16, 4, .big) catch return;
        const cols = [_]struct { []const u8, u32 }{
            .{ "id", 20 },
            .{ "ok", 16 },
            .{ "name", 25 },
            .{ "raw", 17 },
        };
        for (cols) |c| {
            dw.writeAll(c[0]) catch return;
            dw.writeByte(0) catch return;
            dw.writeInt(u32, 0, .big) catch return;
            dw.writeInt(u16, 0, .big) catch return;
            dw.writeInt(u32, c[1], .big) catch return;
            dw.writeInt(i16, -1, .big) catch return;
            dw.writeInt(i32, -1, .big) catch return;
            dw.writeInt(u16, 0, .big) catch return;
        }
        writeMsg(out, 'T', dw.buffered()) catch return;

        var row: [256]u8 = undefined;
        var rw: std.Io.Writer = .fixed(&row);
        rw.writeInt(u16, 4, .big) catch return;
        const vals = [_][]const u8{ "42", "t", "Ada", "\\x610062" };
        for (vals) |v| {
            rw.writeInt(i32, @intCast(v.len), .big) catch return;
            rw.writeAll(v) catch return;
        }
        writeMsg(out, 'D', rw.buffered()) catch return;
        writeMsg(out, 'C', "SELECT 1\x00") catch return;
        writeMsg(out, 'Z', "I") catch return;
        out.flush() catch return;
    }

    var saw_sync = false;
    while (!saw_sync) {
        const msg = readFrontendMsg(in, &scratch) catch return;
        if (msg.tag == 'S') saw_sync = true;
        if (msg.tag == 'X') return;
    }
    writeMsg(out, 'E', "SERROR\x00C23505\x00Mduplicate key value violates unique constraint\x00\x00") catch return;
    writeMsg(out, 'Z', "I") catch return;
    out.flush() catch return;

    _ = readFrontendMsg(in, &scratch) catch {};
}

test "postgres wire client authenticates, queries typed columns and maps SQLSTATE errors" {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(t.io, .{ .reuse_address = true });
    defer listener.deinit(t.io);
    const port = listener.socket.address.getPort();

    var task = try t.io.concurrent(mockPgServer, .{ &listener, t.io });
    defer task.cancel(t.io);

    var conn = try pg.Connection.connect(t.allocator, t.io, .{
        .host = "127.0.0.1",
        .port = port,
        .user = "tester",
        .password = "secret",
        .database = "testdb",
        .sslmode = .disable,
    });
    defer conn.close();

    const d = conn.db();
    try t.expectEqual(db.Dialect.postgres, d.dialect);
    var rows = try d.query("SELECT id, ok, name, raw FROM demo WHERE id = $1", &.{.{ .int = 42 }});
    try t.expectEqual(4, rows.columnCount());
    try t.expectEqualStrings("name", try rows.columnName(2));
    try t.expect(try rows.next());
    try t.expectEqual(42, try rows.int(0));
    try t.expect(try rows.boolean(1));
    try t.expectEqualStrings("Ada", try rows.text(2));
    try t.expectEqualSlices(u8, "a\x00b", try rows.blob(3));
    try t.expect(!try rows.next());

    // Opening a second result before deiniting the exhausted first must not be clobbered by it.
    var rows2 = try d.query("SELECT id, ok, name, raw FROM demo WHERE id = $1", &.{.{ .int = 42 }});
    defer rows2.deinit();
    try t.expect(!try rows.next());
    try t.expect(try rows2.next());
    try t.expectError(error.NoCurrentRow, rows.int(0));
    rows.deinit();
    try t.expectEqual(42, try rows2.int(0));
    try t.expect(!try rows2.next());

    try t.expectError(error.Constraint, d.exec("INSERT INTO demo VALUES($1)", &.{.{ .int = 42 }}));
    try t.expect(std.mem.find(u8, d.errorMessage(), "duplicate key") != null);
}

/// Answers every query with its one text parameter, as a `float8` column.
fn echoFloatServer(listener: *std.Io.net.Server, io: std.Io) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var writer = stream.writer(io, &wbuf);
    const in = &reader.interface;
    const out = &writer.interface;
    var scratch: [2048]u8 = undefined;
    try in.readSliceAll(scratch[0 .. try in.takeInt(u32, .big) - 4]);
    try writeMsg(out, 'R', &.{ 0, 0, 0, 0 });
    try writeMsg(out, 'Z', "I");
    try out.flush();
    while (true) {
        const msg = try readFrontendMsg(in, &scratch);
        switch (msg.tag) {
            'B' => {
                var bind: std.Io.Reader = .fixed(msg.payload);
                try bind.discardAll("\x00\x00".len + 2 + 2 + 2);
                const text = try bind.take(try bind.takeInt(u32, .big));
                try writeMsg(out, 'T', "\x00\x01" ++ "v\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00" ++ "\x00\x00\x02\xbd" ++ "\x00\x08" ++ "\xff\xff\xff\xff" ++ "\x00\x00");
                var row: [512]u8 = undefined;
                var w: std.Io.Writer = .fixed(&row);
                try w.writeInt(u16, 1, .big);
                try w.writeInt(u32, @intCast(text.len), .big);
                try w.writeAll(text);
                try writeMsg(out, 'D', w.buffered());
                try writeMsg(out, 'C', "SELECT 1\x00");
            },
            'S' => {
                try writeMsg(out, 'Z', "I");
                try out.flush();
            },
            'X' => return,
            else => {},
        }
    }
}

test "postgres round-trips the largest and smallest floats" {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(t.io, .{ .reuse_address = true });
    defer listener.deinit(t.io);
    var task = try t.io.concurrent(echoFloatServer, .{ &listener, t.io });
    defer task.cancel(t.io) catch {};
    var conn = try pg.Connection.connect(t.allocator, t.io, .{ .port = listener.socket.address.getPort(), .sslmode = .disable });
    defer conn.close();
    for ([_]f64{ 2, -0.5, 1e300, -std.math.floatMax(f64), -std.math.floatTrueMin(f64), std.math.inf(f64) }) |v| {
        var rows = try conn.db().query("SELECT $1::float8", &.{.{ .real = v }});
        defer rows.deinit();
        try t.expect(try rows.next());
        try t.expectEqual(v, try rows.real(0));
    }
}

fn loadTestEnv(gpa: std.mem.Allocator) !std.process.Environ.Map {
    const bazig = @import("bazig");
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

fn loadLiveConfig(gpa: std.mem.Allocator) !?pg.Config {
    var env = try loadTestEnv(gpa);
    defer env.deinit();
    const raw_url = env.get("BAZIG_TEST_POSTGRES_URL") orelse return null;
    if (std.mem.startsWith(u8, raw_url, "postgres://") or std.mem.startsWith(u8, raw_url, "postgresql://")) {
        return try pg.Config.parseUrl(gpa, raw_url);
    }
    var parts = std.mem.splitScalar(u8, raw_url, ':');
    const host = try gpa.dupe(u8, parts.first());
    errdefer gpa.free(host);
    const port: u16 = if (parts.next()) |p| try std.fmt.parseInt(u16, p, 10) else 5432;
    const user = try gpa.dupe(u8, env.get("BAZIG_TEST_POSTGRES_USER") orelse "postgres");
    errdefer gpa.free(user);
    const password = try gpa.dupe(u8, env.get("BAZIG_TEST_POSTGRES_PWD") orelse "");
    errdefer gpa.free(password);
    const database = try gpa.dupe(u8, env.get("BAZIG_TEST_POSTGRES_DB") orelse "postgres");
    return .{
        .host = host,
        .port = port,
        .user = user,
        .password = password,
        .database = database,
        .sslmode = .disable,
    };
}

fn machineName(gpa: std.mem.Allocator) ![]u8 {
    if (@import("builtin").os.tag == .windows) return t.environ.getAlloc(gpa, "COMPUTERNAME");
    var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    return gpa.dupe(u8, try std.posix.gethostname(&buf));
}

/// Ask two clients for a cleartext password; record whether one arrived and accept it.
/// Connecting by name may race one connection per address, so count only clients that send a
/// startup message; returning after two leaves no accept pending when the test cancels the task.
fn cleartextServer(listener: *std.Io.net.Server, io: std.Io, got_password: *bool) void {
    var served: usize = 0;
    while (served < 2) {
        const stream = listener.accept(io) catch return;
        defer stream.close(io);
        var rbuf: [1024]u8 = undefined;
        var wbuf: [256]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var writer = stream.writer(io, &wbuf);
        const in = &reader.interface;
        const out = &writer.interface;
        var scratch: [512]u8 = undefined;
        const startup_len = in.takeInt(u32, .big) catch continue;
        in.readSliceAll(scratch[0 .. startup_len - 4]) catch continue;
        served += 1;
        writeMsg(out, 'R', &.{ 0, 0, 0, 3 }) catch continue;
        out.flush() catch continue;
        const msg = readFrontendMsg(in, &scratch) catch continue;
        if (msg.tag != 'p') continue;
        got_password.* = true;
        writeMsg(out, 'R', &.{ 0, 0, 0, 0 }) catch continue;
        writeMsg(out, 'Z', "I") catch continue;
        out.flush() catch continue;
        _ = in.takeByte() catch {};
    }
}

test "postgres refuses a cleartext password request from a non-loopback host unless opted in" {
    const addr = try std.Io.net.IpAddress.parseIp4("0.0.0.0", 0);
    var listener = try addr.listen(t.io, .{ .reuse_address = true });
    defer listener.deinit(t.io);
    var got_password = false;
    var task = try t.io.concurrent(cleartextServer, .{ &listener, t.io, &got_password });
    defer task.cancel(t.io);
    const host = try machineName(t.allocator);
    defer t.allocator.free(host);
    const cfg: pg.Config = .{ .host = host, .port = listener.socket.address.getPort(), .password = "secret", .sslmode = .disable };

    try t.expectError(error.InsecureAuth, pg.Connection.connect(t.allocator, t.io, cfg));
    try t.expect(!got_password);

    var opted = cfg;
    opted.allow_insecure_auth = true;
    var conn = try pg.Connection.connect(t.allocator, t.io, opted);
    conn.close();
    try t.expect(got_password);
}

test "live PostgreSQL: SCRAM-SHA-256, types, transactions, savepoints and pool" {
    var cfg = try loadLiveConfig(t.allocator) orelse return error.SkipZigTest;
    defer cfg.deinit(t.allocator);

    var pool = try pg.Pool.init(t.allocator, t.io, cfg, .{ .size = 2, .acquire_timeout_ms = 5000 });
    defer pool.deinit();

    const raw = try pool.acquire();
    defer pool.release(raw);
    const conn = raw.db();

    try conn.script("DROP TABLE IF EXISTS bazig_pg_test; CREATE TABLE bazig_pg_test(id BIGSERIAL PRIMARY KEY, ok BOOLEAN NOT NULL, score DOUBLE PRECISION, label TEXT UNIQUE, data BYTEA);");
    defer conn.exec("DROP TABLE IF EXISTS bazig_pg_test", &.{}) catch {};

    {
        var rows = try conn.query(
            "INSERT INTO bazig_pg_test(ok, score, label, data) VALUES($1, $2, $3, $4) RETURNING id",
            &.{ .{ .bool = true }, .{ .real = 3.25 }, .{ .text = "élan" }, .{ .blob = "x\x00y\xff" } },
        );
        defer rows.deinit();
        try t.expect(try rows.next());
        try t.expectEqual(1, try rows.int(0));
    }

    try t.expectError(error.Constraint, conn.exec(
        "INSERT INTO bazig_pg_test(ok, label) VALUES($1, $2)",
        &.{ .{ .bool = false }, .{ .text = "élan" } },
    ));

    {
        var tx = try conn.begin();
        defer tx.deinit();
        try t.expect(conn.inTransaction());
        try conn.exec("INSERT INTO bazig_pg_test(ok, label) VALUES($1, $2)", &.{ .{ .bool = false }, .{ .text = "outer" } });
        {
            var sp = try conn.savepoint("sp_abort");
            defer sp.deinit();
            try conn.exec("INSERT INTO bazig_pg_test(ok, label) VALUES($1, $2)", &.{ .{ .bool = false }, .{ .text = "inner" } });
        }
        try tx.commit();
    }

    var rows = try conn.query("SELECT id, ok, score, label, data FROM bazig_pg_test ORDER BY id", &.{});
    defer rows.deinit();
    try t.expect(try rows.next());
    try t.expectEqual(1, try rows.int(0));
    try t.expect(try rows.boolean(1));
    try t.expectEqual(3.25, try rows.real(2));
    try t.expectEqualStrings("élan", try rows.text(3));
    try t.expectEqualSlices(u8, "x\x00y\xff", try rows.blob(4));
    try t.expect(try rows.next());
    try t.expectEqualStrings("outer", try rows.text(3));
    try t.expect(!try rows.next());

    {
        const dirty = try pool.acquire();
        _ = try dirty.db().begin();
        try dirty.db().exec("INSERT INTO bazig_pg_test(ok, label) VALUES($1, $2)", &.{ .{ .bool = false }, .{ .text = "uncommitted" } });
        pool.release(dirty);
    }
    {
        const clean = try pool.acquire();
        defer pool.release(clean);
        try t.expect(!clean.inTransaction());
        var check_rows = try clean.db().query("SELECT count(*) FROM bazig_pg_test WHERE label = $1", &.{.{ .text = "uncommitted" }});
        defer check_rows.deinit();
        try t.expect(try check_rows.next());
        try t.expectEqual(0, try check_rows.int(0));
    }
}

fn mockOversizedServer(listener: *std.Io.net.Server, io: std.Io) void {
    const stream = listener.accept(io) catch return;
    defer stream.close(io);
    var rbuf: [1024]u8 = undefined;
    var wbuf: [1024]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var writer = stream.writer(io, &wbuf);
    const in = &reader.interface;
    const out = &writer.interface;
    const startup_len = in.takeInt(u32, .big) catch return;
    var scratch: [1024]u8 = undefined;
    in.readSliceAll(scratch[0 .. startup_len - 4]) catch return;
    out.writeByte('R') catch return;
    out.writeInt(u32, 100 * 1024 * 1024, .big) catch return;
    out.flush() catch return;
}

test "postgres rejects oversized backend messages before allocating" {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(t.io, .{ .reuse_address = true });
    defer listener.deinit(t.io);
    var task = try t.io.concurrent(mockOversizedServer, .{ &listener, t.io });
    defer task.cancel(t.io);
    try t.expectError(error.Protocol, pg.Connection.connect(t.allocator, t.io, .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
        .max_message_bytes = 4096,
    }));
}

fn openSwept(faults: *@import("bazig").testing.Faults) !pg.Pool {
    var cfg = try loadLiveConfig(t.allocator) orelse return error.SkipZigTest;
    defer cfg.deinit(t.allocator);
    return pg.Pool.init(t.allocator, t.io, cfg, .{ .size = 1, .faults = faults });
}

test "live PostgreSQL: a sweep injects faults through the pool" {
    try @import("transfer.zig").exercise(pg.Pool, openSwept);
}

test "live PostgreSQL: a statement cannot discard open rows" {
    var cfg = try loadLiveConfig(t.allocator) orelse return error.SkipZigTest;
    defer cfg.deinit(t.allocator);
    var pool = try pg.Pool.init(t.allocator, t.io, cfg, .{ .size = 1 });
    defer pool.deinit();
    {
        const conn = try pool.acquire();
        defer pool.release(conn);
        try @import("open_rows.zig").exercise(conn.db());
    }
    try @import("open_rows.zig").exercisePool(&pool);
}
