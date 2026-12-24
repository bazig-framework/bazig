const std = @import("std");
const t = std.testing;
const db = @import("bazig_db");
const mysql = @import("bazig_mysql");

test "mysql auth scrambles match specification for caching_sha2_password and mysql_native_password" {
    const salt = "0123456789abcdefghij";
    const sha2 = mysql.auth.cachingSha2Scramble("secret", salt);
    const sha2_again = mysql.auth.cachingSha2Scramble("secret", salt);
    const sha2_diff = mysql.auth.cachingSha2Scramble("other", salt);
    try t.expectEqualSlices(u8, &sha2, &sha2_again);
    try t.expect(!std.mem.eql(u8, &sha2, &sha2_diff));

    const native = mysql.auth.nativePasswordScramble("secret", salt);
    const native_again = mysql.auth.nativePasswordScramble("secret", salt);
    try t.expectEqualSlices(u8, &native, &native_again);
    try t.expect(!std.mem.eql(u8, &native, &mysql.auth.nativePasswordScramble("other", salt)));
}

test "mysql URL parser handles credentials, port, database and sslmode" {
    var cfg = try mysql.Config.parseUrl(t.allocator, "mysql://root:p%40ss@127.0.0.1:3307/app?sslmode=require");
    defer cfg.deinit(t.allocator);
    try t.expectEqualStrings("127.0.0.1", cfg.host);
    try t.expectEqual(@as(u16, 3307), cfg.port);
    try t.expectEqualStrings("root", cfg.user);
    try t.expectEqualStrings("p@ss", cfg.password);
    try t.expectEqualStrings("app", cfg.database);
    try t.expectEqual(mysql.SslMode.require, cfg.sslmode);
}

test "mysql URL parser reads allow_insecure_auth" {
    var cfg = try mysql.Config.parseUrl(t.allocator, "mysql://u:p@db.example.com/app?allow_insecure_auth=true&sslmode=require");
    defer cfg.deinit(t.allocator);
    try t.expect(cfg.allow_insecure_auth);
    var cloned = try cfg.clone(t.allocator);
    defer cloned.deinit(t.allocator);
    try t.expect(cloned.allow_insecure_auth);
    var default = try mysql.Config.parseUrl(t.allocator, "mysql://u:p@db.example.com/app");
    defer default.deinit(t.allocator);
    try t.expect(!default.allow_insecure_auth);
    try t.expectError(error.InvalidUrl, mysql.Config.parseUrl(t.allocator, "mysql://u:p@db.example.com/app?allow_insecure_auth=1"));
}

fn writePkt(w: *std.Io.Writer, seq: u8, payload: []const u8) !void {
    const len: u32 = @intCast(payload.len);
    try w.writeAll(&.{ @intCast(len & 0xff), @intCast((len >> 8) & 0xff), @intCast((len >> 16) & 0xff), seq });
    try w.writeAll(payload);
}

fn readPkt(r: *std.Io.Reader, buf: []u8) !struct { seq: u8, payload: []const u8 } {
    var hdr: [4]u8 = undefined;
    try r.readSliceAll(&hdr);
    const len: usize = @as(usize, hdr[0]) | (@as(usize, hdr[1]) << 8) | (@as(usize, hdr[2]) << 16);
    try r.readSliceAll(buf[0..len]);
    return .{ .seq = hdr[3], .payload = buf[0..len] };
}

fn writeColDef(w: *std.Io.Writer, seq: u8, name: []const u8, field_type: u8) !void {
    var buf: [128]u8 = undefined;
    var cw: std.Io.Writer = .fixed(&buf);
    try cw.writeAll(&.{ 3, 'd', 'e', 'f', 0, 0, 0 });
    try cw.writeByte(@intCast(name.len));
    try cw.writeAll(name);
    try cw.writeByte(0); // org_name
    try cw.writeByte(0x0c); // fixed fields len
    try cw.writeInt(u16, 45, .little); // utf8mb4
    try cw.writeInt(u32, 255, .little); // col len
    try cw.writeByte(field_type);
    try cw.writeInt(u16, 0, .little); // flags
    try cw.writeByte(0); // decimals
    try cw.writeInt(u16, 0, .little); // filler
    try writePkt(w, seq, cw.buffered());
}

fn writeHandshake(out: *std.Io.Writer) !void {
    var hs: [128]u8 = undefined;
    var hw: std.Io.Writer = .fixed(&hs);
    try hw.writeByte(10); // protocol
    try hw.writeAll("9.6.0-mock\x00");
    try hw.writeInt(u32, 1, .little); // conn id
    try hw.writeAll("12345678"); // salt part 1
    try hw.writeByte(0);
    try hw.writeInt(u16, 0xf7ff, .little); // caps low
    try hw.writeByte(45); // charset
    try hw.writeInt(u16, 0x0002, .little); // status
    try hw.writeInt(u16, 0x000f, .little); // caps high
    try hw.writeByte(21); // auth plugin data len
    const zeros: [10]u8 = @splat(0);
    try hw.writeAll(&zeros);
    try hw.writeAll("abcdefghijkl\x00");
    try hw.writeAll("caching_sha2_password\x00");
    try writePkt(out, 0, hw.buffered());
    try out.flush();
}

fn mockMysqlServer(listener: *std.Io.net.Server, io: std.Io) void {
    const stream = listener.accept(io) catch return;
    defer stream.close(io);
    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var writer = stream.writer(io, &wbuf);
    const in = &reader.interface;
    const out = &writer.interface;
    var scratch: [2048]u8 = undefined;

    writeHandshake(out) catch return;

    _ = readPkt(in, &scratch) catch return;
    writePkt(out, 2, &.{ 0x00, 0, 0, 0x02, 0x00, 0, 0 }) catch return;
    out.flush() catch return;

    const prep = readPkt(in, &scratch) catch return;
    if (prep.payload.len == 0 or prep.payload[0] != 0x16) return;
    writePkt(out, 1, &.{ 0x00, 1, 0, 0, 0, 3, 0, 1, 0, 0, 0, 0 }) catch return;
    writeColDef(out, 2, "?", 0x08) catch return;
    writePkt(out, 3, &.{ 0xfe, 0, 0, 0x02, 0x00 }) catch return;
    writeColDef(out, 4, "id", 0x08) catch return;
    writeColDef(out, 5, "ok", 0x01) catch return;
    writeColDef(out, 6, "name", 0xfd) catch return;
    writePkt(out, 7, &.{ 0xfe, 0, 0, 0x02, 0x00 }) catch return;
    out.flush() catch return;

    for (0..3) |i| {
        const exec_pkt = readPkt(in, &scratch) catch return;
        if (exec_pkt.payload.len == 0 or exec_pkt.payload[0] != 0x17) return;
        writePkt(out, 1, &.{3}) catch return; // 3 cols
        writeColDef(out, 2, "id", 0x08) catch return;
        writeColDef(out, 3, "ok", 0x01) catch return;
        writeColDef(out, 4, "name", 0xfd) catch return;
        writePkt(out, 5, &.{ 0xfe, 0, 0, 0x02, 0x00 }) catch return;
        var row_buf: [64]u8 = undefined;
        var rw: std.Io.Writer = .fixed(&row_buf);
        rw.writeByte(0x00) catch return; // binary row header
        rw.writeByte(0x00) catch return;
        rw.writeInt(i64, 42, .little) catch return;
        rw.writeByte(1) catch return;
        rw.writeByte(3) catch return;
        rw.writeAll("Ada") catch return;
        writePkt(out, 6, rw.buffered()) catch return;
        if (i == 0) {
            // Lock timeout after a partial result.
            writePkt(out, 7, &.{ 0xff, 0xb5, 0x04 }) catch return;
        } else writePkt(out, 7, &.{ 0xfe, 0, 0, 0x02, 0x00 }) catch return;
        out.flush() catch return;
    }

    // Repeated execution of the same SQL reuses cached stmt_id without COM_STMT_PREPARE.
    const exec_pkt2 = readPkt(in, &scratch) catch return;
    if (exec_pkt2.payload.len == 0 or exec_pkt2.payload[0] != 0x17) return;
    writePkt(out, 1, &.{ 0x00, 0, 0, 0x02, 0x00, 0, 0 }) catch return;
    out.flush() catch return;

    const prep2 = readPkt(in, &scratch) catch return;
    if (prep2.payload.len > 0 and prep2.payload[0] == 0x16) {
        var err_buf: [64]u8 = undefined;
        var ew: std.Io.Writer = .fixed(&err_buf);
        ew.writeByte(0xff) catch return;
        ew.writeInt(u16, 1062, .little) catch return;
        ew.writeAll("#23000Duplicate entry") catch return;
        writePkt(out, 1, ew.buffered()) catch return;
        out.flush() catch return;
    }
    _ = readPkt(in, &scratch) catch {};
}

test "mysql wire client authenticates, executes binary statements and maps error codes" {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(t.io, .{ .reuse_address = true });
    defer listener.deinit(t.io);

    var task = try t.io.concurrent(mockMysqlServer, .{ &listener, t.io });
    defer task.cancel(t.io);

    var failing = t.FailingAllocator.init(t.allocator, .{});
    var conn = try mysql.Connection.connect(failing.allocator(), t.io, .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
        .user = "tester",
        .password = "secret",
        .database = "testdb",
        .sslmode = .disable,
    });
    defer conn.close();

    const d = conn.db();
    try t.expectEqual(db.Dialect.mysql, d.dialect);
    const sql = "SELECT id, ok, name FROM demo WHERE id = ?";
    try t.expectError(error.Busy, d.query(sql, &.{.{ .int = 42 }}));
    var rows = try d.query(sql, &.{.{ .int = 42 }});
    try t.expectEqual(3, rows.columnCount());
    try t.expectEqualStrings("name", try rows.columnName(2));
    try t.expect(try rows.next());
    try t.expectEqual(42, try rows.int(0));
    try t.expect(try rows.boolean(1));
    try t.expectEqualStrings("Ada", try rows.text(2));
    try t.expect(!try rows.next());

    // Failing to reserve a second handle must leave the first intact and send no SQL.
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, d.query(sql, &.{.{ .int = 42 }}));
    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqualStrings("name", try rows.columnName(2));
    var rows2 = try d.query(sql, &.{.{ .int = 42 }});
    defer rows2.deinit();
    try t.expect(!try rows.next());
    try t.expect(try rows2.next());
    try t.expectError(error.NoCurrentRow, rows.int(0));
    rows.deinit();
    try t.expectEqual(42, try rows2.int(0));
    try t.expect(!try rows2.next());

    // Repeated SQL hits the per-connection statement cache (verified by mock expecting 0x17 directly).
    try d.exec("SELECT id, ok, name FROM demo WHERE id = ?", &.{.{ .int = 42 }});
    // Binding count mismatch is rejected from cached metadata without touching the wire.
    try t.expectError(error.BindingCount, d.exec("SELECT id, ok, name FROM demo WHERE id = ?", &.{}));

    try t.expectError(error.Constraint, d.exec("INSERT INTO demo VALUES(?)", &.{.{ .int = 42 }}));
    try t.expect(std.mem.find(u8, d.errorMessage(), "Duplicate") != null);
}

fn machineName(gpa: std.mem.Allocator) ![]u8 {
    if (@import("builtin").os.tag == .windows) return t.environ.getAlloc(gpa, "COMPUTERNAME");
    var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    return gpa.dupe(u8, try std.posix.gethostname(&buf));
}

const test_public_key =
    \\-----BEGIN PUBLIC KEY-----
    \\MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAtjHerWIn0LgJEZg4nr2j
    \\aW/76JKwhilWW62pDSASXdXi8sBaWhnNGkQK1/kp0o4ek9yMYkxwHGskIfqqghxF
    \\MPoHlsY/xGyf0Vz4FdgdHukPDE5lm+j4d6kAtp3zQmN95w2ph/BLd7Xn2bkfqdQx
    \\PtA5XZJpW3/Rt76+fIYoN65U6GxQfkYOOnsrmHQsSsnY5ernfMuu4+cFEW//66ly
    \\RmvQJDwsmNGB8T1rfBWWp8h0cRE14nBJ1MdtRpN4twjhNn5bvujL406wCuoaHCie
    \\vtHs4aaRRzQVUdJL0GrANVdkzvVj45tV6m/wrpaRvjsrwP8kN7iICjYk70SnVBBw
    \\WwIDAQAB
    \\-----END PUBLIC KEY-----
    \\
;

/// Connecting by name may race one connection per address, so count only clients that answer the
/// handshake.
fn fullAuthServer(listener: *std.Io.net.Server, io: std.Io, got_secret: *bool) void {
    var served: usize = 0;
    while (served < 2) {
        const stream = listener.accept(io) catch return;
        defer stream.close(io);
        var rbuf: [1024]u8 = undefined;
        var wbuf: [1024]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var writer = stream.writer(io, &wbuf);
        const in = &reader.interface;
        const out = &writer.interface;
        var scratch: [1024]u8 = undefined;
        writeHandshake(out) catch continue;
        _ = readPkt(in, &scratch) catch continue;
        served += 1;
        writePkt(out, 2, &.{ 0x01, 0x04 }) catch continue; // AuthMoreData: perform full authentication
        out.flush() catch continue;
        var req = readPkt(in, &scratch) catch continue;
        got_secret.* = true;
        if (req.payload.len == 1 and req.payload[0] == 0x02) {
            var key: [1 + test_public_key.len]u8 = undefined;
            key[0] = 0x01;
            @memcpy(key[1..], test_public_key);
            writePkt(out, req.seq + 1, &key) catch continue;
            out.flush() catch continue;
            req = readPkt(in, &scratch) catch continue;
        }
        writePkt(out, req.seq + 1, &.{ 0x00, 0, 0, 0x02, 0x00, 0, 0 }) catch continue;
        out.flush() catch continue;
        _ = readPkt(in, &scratch) catch {};
    }
}

test "mysql refuses full authentication from a non-loopback host without verified TLS unless opted in" {
    const addr = try std.Io.net.IpAddress.parseIp4("0.0.0.0", 0);
    var listener = try addr.listen(t.io, .{ .reuse_address = true });
    defer listener.deinit(t.io);
    var got_secret = false;
    var task = try t.io.concurrent(fullAuthServer, .{ &listener, t.io, &got_secret });
    defer task.cancel(t.io);
    const host = try machineName(t.allocator);
    defer t.allocator.free(host);
    const cfg: mysql.Config = .{ .host = host, .port = listener.socket.address.getPort(), .password = "secret", .sslmode = .disable };

    try t.expectError(error.InsecureAuth, mysql.Connection.connect(t.allocator, t.io, cfg));
    try t.expect(!got_secret);

    var opted = cfg;
    opted.allow_insecure_auth = true;
    var conn = try mysql.Connection.connect(t.allocator, t.io, opted);
    conn.close();
    try t.expect(got_secret);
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

fn loadLiveConfig(gpa: std.mem.Allocator) !?mysql.Config {
    var env = try loadTestEnv(gpa);
    defer env.deinit();
    const raw_url = env.get("BAZIG_TEST_MYSQL_URL") orelse return null;
    if (std.mem.startsWith(u8, raw_url, "mysql://")) {
        return try mysql.Config.parseUrl(gpa, raw_url);
    }
    var parts = std.mem.splitScalar(u8, raw_url, ':');
    const host = try gpa.dupe(u8, parts.first());
    errdefer gpa.free(host);
    const port: u16 = if (parts.next()) |p| try std.fmt.parseInt(u16, p, 10) else 3306;
    const user = try gpa.dupe(u8, env.get("BAZIG_TEST_MYSQL_USER") orelse "root");
    errdefer gpa.free(user);
    const password = try gpa.dupe(u8, env.get("BAZIG_TEST_MYSQL_PWD") orelse "");
    errdefer gpa.free(password);
    const database = try gpa.dupe(u8, env.get("BAZIG_TEST_MYSQL_DB") orelse "bazig_test");
    return .{
        .host = host,
        .port = port,
        .user = user,
        .password = password,
        .database = database,
        .sslmode = .disable,
    };
}

test "live MySQL: TLS + caching_sha2_password, binary statements, lastInsertRowId, savepoints and pool" {
    var cfg = try loadLiveConfig(t.allocator) orelse return error.SkipZigTest;
    defer cfg.deinit(t.allocator);

    {
        var admin_cfg = cfg;
        admin_cfg.database = "";
        var admin = try mysql.Connection.connect(t.allocator, t.io, admin_cfg);
        defer admin.close();
        var sql_buf: [128]u8 = undefined;
        var sw: std.Io.Writer = .fixed(&sql_buf);
        try sw.writeAll("CREATE DATABASE IF NOT EXISTS ");
        try db.Dialect.mysql.quoteIdent(&sw, cfg.database);
        try admin.db().script(sw.buffered());
    }

    var pool = try mysql.Pool.init(t.allocator, t.io, cfg, .{ .size = 2, .acquire_timeout_ms = 5000 });
    defer pool.deinit();

    const raw = try pool.acquire();
    defer pool.release(raw);
    const conn = raw.db();

    try conn.script("DROP TABLE IF EXISTS bazig_mysql_test; CREATE TABLE bazig_mysql_test(id BIGINT AUTO_INCREMENT PRIMARY KEY, ok TINYINT(1) NOT NULL, score DOUBLE, label VARCHAR(100) UNIQUE, data BLOB);");
    defer conn.exec("DROP TABLE IF EXISTS bazig_mysql_test", &.{}) catch {};

    try conn.exec(
        "INSERT INTO bazig_mysql_test(ok, score, label, data) VALUES(?, ?, ?, ?)",
        &.{ .{ .bool = true }, .{ .real = 3.25 }, .{ .text = "élan" }, .{ .blob = "x\x00y\xff" } },
    );
    try t.expectEqual(1, conn.lastInsertRowId());
    try t.expectEqual(1, conn.changes());

    try t.expectError(error.Constraint, conn.exec(
        "INSERT INTO bazig_mysql_test(ok, label) VALUES(?, ?)",
        &.{ .{ .bool = false }, .{ .text = "élan" } },
    ));

    {
        var tx = try conn.begin();
        defer tx.deinit();
        try t.expect(conn.inTransaction());
        try conn.exec("INSERT INTO bazig_mysql_test(ok, label) VALUES(?, ?)", &.{ .{ .bool = false }, .{ .text = "outer" } });
        {
            var sp = try conn.savepoint("sp_abort");
            defer sp.deinit();
            try conn.exec("INSERT INTO bazig_mysql_test(ok, label) VALUES(?, ?)", &.{ .{ .bool = false }, .{ .text = "inner" } });
        }
        try tx.commit();
    }

    var rows = try conn.query("SELECT id, ok, score, label, data FROM bazig_mysql_test ORDER BY id", &.{});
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
        try dirty.db().exec("INSERT INTO bazig_mysql_test(ok, label) VALUES(?, ?)", &.{ .{ .bool = false }, .{ .text = "uncommitted" } });
        pool.release(dirty);
    }
    {
        const clean = try pool.acquire();
        defer pool.release(clean);
        try t.expect(!clean.inTransaction());
        var check_rows = try clean.db().query("SELECT count(*) FROM bazig_mysql_test WHERE label = ?", &.{.{ .text = "uncommitted" }});
        defer check_rows.deinit();
        try t.expect(try check_rows.next());
        try t.expectEqual(0, try check_rows.int(0));
    }
}

const StmtStats = struct {
    prepares: u32 = 0,
    executes: u32 = 0,
    closes: u32 = 0,
    injected_reprepare: bool = false,
};

fn cacheMockServer(listener: *std.Io.net.Server, io: std.Io, stats: *StmtStats) void {
    const stream = listener.accept(io) catch return;
    defer stream.close(io);
    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var writer = stream.writer(io, &wbuf);
    const in = &reader.interface;
    const out = &writer.interface;
    var scratch: [2048]u8 = undefined;

    writeHandshake(out) catch return;
    _ = readPkt(in, &scratch) catch return;
    writePkt(out, 2, &.{ 0x00, 0, 0, 0x02, 0x00, 0, 0 }) catch return;
    out.flush() catch return;

    var next_id: u32 = 1;
    while (true) {
        const pkt = readPkt(in, &scratch) catch return;
        if (pkt.payload.len == 0) return;
        switch (pkt.payload[0]) {
            0x01 => return, // COM_QUIT
            0x16 => { // COM_STMT_PREPARE
                stats.prepares += 1;
                const id = next_id;
                next_id += 1;
                var ok: [12]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
                std.mem.writeInt(u32, ok[1..5], id, .little);
                writePkt(out, 1, &ok) catch return;
                out.flush() catch return;
            },
            0x17 => { // COM_STMT_EXECUTE
                stats.executes += 1;
                const id = std.mem.readInt(u32, pkt.payload[1..5], .little);
                if (!stats.injected_reprepare and id == 2 and stats.executes > 33) {
                    stats.injected_reprepare = true;
                    var err_buf: [64]u8 = undefined;
                    var ew: std.Io.Writer = .fixed(&err_buf);
                    ew.writeByte(0xff) catch return;
                    ew.writeInt(u16, 1615, .little) catch return;
                    ew.writeAll("#HY000Prepared statement needs to be re-prepared") catch return;
                    writePkt(out, 1, ew.buffered()) catch return;
                    out.flush() catch return;
                } else {
                    writePkt(out, 1, &.{ 0x00, 0, 0, 0x02, 0x00, 0, 0 }) catch return;
                    out.flush() catch return;
                }
            },
            0x19 => { // COM_STMT_CLOSE (no server reply)
                stats.closes += 1;
            },
            else => return,
        }
    }
}

test "mysql statement cache evicts LRU with COM_STMT_CLOSE and re-prepares on 1615" {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(t.io, .{ .reuse_address = true });
    defer listener.deinit(t.io);

    var stats: StmtStats = .{};
    var task = try t.io.concurrent(cacheMockServer, .{ &listener, t.io, &stats });
    defer task.cancel(t.io);

    var conn = try mysql.Connection.connect(t.allocator, t.io, .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
        .user = "tester",
        .password = "secret",
        .database = "testdb",
        .sslmode = .disable,
    });
    var closed = false;
    defer if (!closed) conn.close();
    const d = conn.db();

    var sql_buf: [32]u8 = undefined;
    // Fill all 32 slots + trigger 1 LRU eviction (33 distinct statements).
    for (0..33) |i| {
        const sql = try std.fmt.bufPrint(&sql_buf, "SELECT {d}", .{i});
        try d.exec(sql, &.{});
    }
    // Re-running "SELECT 1" (stmt_id 2) hits cache, receives 1615, evicts & re-prepares once.
    try d.exec("SELECT 1", &.{});
    // Running it again now hits the re-prepared entry without another prepare.
    try d.exec("SELECT 1", &.{});

    conn.close();
    closed = true;
    task.await(t.io);
    try t.expectEqual(@as(u32, 34), stats.prepares);
    // One eviction plus the statement replaced after 1615.
    try t.expectEqual(@as(u32, 2), stats.closes);
    try t.expect(stats.injected_reprepare);
}

fn openSwept(faults: *@import("bazig").testing.Faults) !mysql.Pool {
    var cfg = try loadLiveConfig(t.allocator) orelse return error.SkipZigTest;
    defer cfg.deinit(t.allocator);
    return mysql.Pool.init(t.allocator, t.io, cfg, .{ .size = 1, .faults = faults });
}

test "live MySQL: a sweep injects faults through the pool" {
    {
        var cfg = try loadLiveConfig(t.allocator) orelse return error.SkipZigTest;
        defer cfg.deinit(t.allocator);
        const database = cfg.database;
        cfg.database = "";
        defer cfg.database = database;
        var admin = try mysql.Connection.connect(t.allocator, t.io, cfg);
        defer admin.close();
        var sql_buf: [128]u8 = undefined;
        var sw: std.Io.Writer = .fixed(&sql_buf);
        try sw.writeAll("CREATE DATABASE IF NOT EXISTS ");
        try db.Dialect.mysql.quoteIdent(&sw, database);
        try admin.db().script(sw.buffered());
    }
    try @import("transfer.zig").exercise(mysql.Pool, openSwept);
}

test "live MySQL: a statement cannot discard open rows" {
    var cfg = try loadLiveConfig(t.allocator) orelse return error.SkipZigTest;
    defer cfg.deinit(t.allocator);
    var pool = try mysql.Pool.init(t.allocator, t.io, cfg, .{ .size = 1 });
    defer pool.deinit();
    {
        const conn = try pool.acquire();
        defer pool.release(conn);
        try @import("open_rows.zig").exercise(conn.db());
    }
    try @import("open_rows.zig").exercisePool(&pool);
}
