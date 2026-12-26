//! A queue borrows one connection and may share the application's transaction.
const std = @import("std");
const db = @import("bazig_db");
const queue = @import("root.zig");
const Sql = @This();
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

conn: db.Conn,
gpa: Allocator,
io: std.Io,
clock: @import("bazig_services").Clock,
max_payload_bytes: usize = 65535,
base_retry_ms: u32 = 1000,
max_retry_ms: u32 = 60000,

pub const schema: db.Migration = .{ .id = "0002_bazig_queue", .kind = .{ .schema = .{ .up = up, .down = down } } };
fn up(s: *db.Schema) !void {
    try s.createTable("bazig_jobs", &.{
        .id("id"),                   .string("queue_name", 96, .{}),              .string("job_type", 96, .{}),                       .int("job_version", .{}),                             .blob("payload", .{}),
        .bigInt("created_ms", .{}),  .bigInt("ready_ms", .{}),                    .int("attempts", .{}),                              .int("max_attempts", .{}),                            .string("lease_token", 32, .{}),
        .bigInt("lease_until", .{}), .bigInt("failed_ms", .{ .nullable = true }), .string("failure_code", 96, .{ .nullable = true }), .string("correlation_id", 64, .{ .nullable = true }),
    });
    try s.createIndex("bazig_ready", "bazig_jobs", &.{ "queue_name", "failed_ms", "ready_ms", "id" }, false);
    try s.createTable("bazig_unique", &.{ .string("key_hash", 64, .{ .primary_key = true }), .bigInt("expires_ms", .{}) });
    try s.createIndex("bazig_unique_expiry", "bazig_unique", &.{"expires_ms"}, false);
    try s.createTable("bazig_effects", &.{ .string("key_hash", 64, .{ .primary_key = true }), .bigInt("created_ms", .{}) });
}
fn down(s: *db.Schema) !void {
    for ([_]Bytes{ "bazig_effects", "bazig_unique", "bazig_jobs" }) |name| try s.dropTable(name);
}

pub fn statement(q: Sql, comptime sql: Bytes) Bytes {
    if (q.conn.dialect != .postgres) return sql;
    return comptime blk: {
        @setEvalBranchQuota(20000);
        var result: Bytes = "";
        var start: usize = 0;
        var index: usize = 1;
        for (sql, 0..) |ch, i| {
            if (ch != '?') continue;
            result = result ++ sql[start..i] ++ std.fmt.comptimePrint("$" ++ "{d}", .{index});
            start = i + 1;
            index += 1;
        }
        break :blk result ++ sql[start..];
    };
}

pub fn exec(q: Sql, comptime sql: Bytes, params: []const db.Value) !usize {
    try q.conn.exec(q.statement(sql), params);
    return q.conn.changes();
}
fn text(s: Bytes) db.Value {
    return .{ .text = s };
}
fn num(v: i64) db.Value {
    return .{ .int = v };
}

fn digest(parts: []const Bytes) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (parts) |part| {
        hash.update(part);
        hash.update(&.{0});
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

fn token(q: Sql) ![32]u8 {
    var buf: [16]u8 = undefined;
    try q.io.randomSecure(&buf);
    return std.fmt.bytesToHex(buf, .lower);
}

pub fn push(q: Sql, msg: queue.Message, opt: queue.Options) !void {
    try opt.validate();
    if (!queue.validName(msg.id) or msg.version == 0) return error.InvalidJob;
    if (msg.bytes.len > @min(65535, q.max_payload_bytes)) return error.PayloadTooLarge;
    const now = q.clock.wallMs();
    if (opt.unique == null) return q.insert(msg, opt, now);
    var tx = if (!q.conn.inTransaction()) try q.conn.begin() else null;
    defer if (tx) |*t| t.deinit();
    var sp = if (tx == null) try q.conn.savepoint("bazig_unique_dispatch") else null;
    defer if (sp) |*s| s.deinit();
    const u = opt.unique.?;
    const key = digest(&.{ opt.queue, msg.id, u.key });
    const insert_key = "INSERT INTO bazig_unique (key_hash, expires_ms) VALUES (?,0)";
    switch (q.conn.dialect) {
        .mysql => _ = try q.exec(insert_key ++ " ON DUPLICATE KEY UPDATE key_hash=key_hash", &.{text(&key)}),
        else => _ = try q.exec(insert_key ++ " ON CONFLICT(key_hash) DO NOTHING", &.{text(&key)}),
    }
    if (try q.exec("UPDATE bazig_unique SET expires_ms=? WHERE key_hash=? AND expires_ms<=?", &.{ num(try std.math.add(i64, now, u.ttl_ms)), text(&key), num(now) }) != 1) return error.Duplicate;
    try q.insert(msg, opt, now);
    if (sp) |*s| try s.release();
    if (tx) |*t| try t.commit();
}

fn insert(q: Sql, msg: queue.Message, opt: queue.Options, now: i64) !void {
    const owner = try q.token();
    const corr: db.Value = if (opt.correlation_id.len == 0) .null else text(opt.correlation_id);
    _ = try q.exec("INSERT INTO bazig_jobs (queue_name,job_type,job_version,payload,created_ms,ready_ms,attempts,max_attempts,lease_token,lease_until,correlation_id) VALUES (?,?,?,?,?,?,0,?,?,0,?)", &.{ text(opt.queue), text(msg.id), num(msg.version), .{ .blob = msg.bytes }, num(now), num(try std.math.add(i64, now, opt.delay_ms)), num(opt.max_attempts), text(&owner), corr });
}

/// Insert many jobs in multi-row SQL batches (up to 64 rows per statement) inside one transaction.
pub fn pushBatch(q: Sql, items: []const queue.Message, opt: queue.Options) !void {
    if (items.len == 0) return;
    try opt.validate();
    const limit = @min(65535, q.max_payload_bytes);
    for (items) |msg| {
        if (!queue.validName(msg.id) or msg.version == 0) return error.InvalidJob;
        if (msg.bytes.len > limit) return error.PayloadTooLarge;
    }
    if (opt.unique != null) {
        var tx = if (!q.conn.inTransaction()) try q.conn.begin() else null;
        defer if (tx) |*t| t.deinit();
        for (items) |msg| try q.push(msg, opt);
        if (tx) |*t| try t.commit();
        return;
    }
    const now = q.clock.wallMs();
    const ready = try std.math.add(i64, now, opt.delay_ms);
    const corr: db.Value = if (opt.correlation_id.len == 0) .null else text(opt.correlation_id);
    const max_chunk = 64;
    var tx = if (!q.conn.inTransaction()) try q.conn.begin() else null;
    defer if (tx) |*t| t.deinit();
    var sql_out: std.Io.Writer.Allocating = .init(q.gpa);
    defer sql_out.deinit();
    var owners: [max_chunk][32]u8 = undefined;
    var params: [max_chunk * 9]db.Value = undefined;
    var offset: usize = 0;
    while (offset < items.len) {
        const chunk = items[offset..@min(items.len, offset + max_chunk)];
        sql_out.clearRetainingCapacity();
        const w = &sql_out.writer;
        try w.writeAll("INSERT INTO bazig_jobs (queue_name,job_type,job_version,payload,created_ms,ready_ms,attempts,max_attempts,lease_token,lease_until,correlation_id) VALUES ");
        var p_idx: usize = 0;
        var ph: usize = 1;
        for (chunk, 0..) |msg, i| {
            if (i != 0) try w.writeByte(',');
            owners[i] = try q.token();
            try w.writeByte('(');
            for (0..6) |k| {
                if (k != 0) try w.writeByte(',');
                try q.conn.dialect.placeholder(w, ph);
                ph += 1;
            }
            try w.writeAll(",0,");
            try q.conn.dialect.placeholder(w, ph);
            ph += 1;
            try w.writeByte(',');
            try q.conn.dialect.placeholder(w, ph);
            ph += 1;
            try w.writeAll(",0,");
            try q.conn.dialect.placeholder(w, ph);
            ph += 1;
            try w.writeByte(')');
            params[p_idx + 0] = text(opt.queue);
            params[p_idx + 1] = text(msg.id);
            params[p_idx + 2] = num(msg.version);
            params[p_idx + 3] = .{ .blob = msg.bytes };
            params[p_idx + 4] = num(now);
            params[p_idx + 5] = num(ready);
            params[p_idx + 6] = num(opt.max_attempts);
            params[p_idx + 7] = text(&owners[i]);
            params[p_idx + 8] = corr;
            p_idx += 9;
        }
        try q.conn.exec(sql_out.written(), params[0..p_idx]);
        offset += chunk.len;
    }
    if (tx) |*t| try t.commit();
}

fn count(q: Sql, name: Bytes, comptime condition: Bytes) !usize {
    var rows = try q.conn.query(q.statement("SELECT COUNT(*) FROM bazig_jobs WHERE queue_name=? AND " ++ condition), &.{text(name)});
    defer rows.deinit();
    if (!try rows.next()) return error.NoCurrentRow;
    return @intCast(try rows.int(0));
}

pub fn pending(q: Sql, name: Bytes) !usize {
    return q.count(name, "failed_ms IS NULL");
}
pub fn failed(q: Sql, name: Bytes) !usize {
    return q.count(name, "failed_ms IS NOT NULL");
}

pub const Lease = struct {
    gpa: Allocator,
    id: i64,
    owner: [32]u8,
    attempt: u16,
    max_attempts: u16,
    message: queue.Message,
    member: ?queue.Flow.Member = null,
    correlation_buf: [64]u8 = undefined,
    correlation_len: u8 = 0,

    pub fn correlationId(l: *const Lease) Bytes {
        return l.correlation_buf[0..l.correlation_len];
    }

    pub fn deinit(l: *Lease) void {
        l.gpa.free(l.message.id);
        l.gpa.free(l.message.bytes);
        l.* = undefined;
    }
};

const eligible = "failed_ms IS NULL AND ready_ms<=? AND lease_until<=?";
fn candidate(q: Sql, name: Bytes, now: i64) !?Lease {
    // Read the optional flow columns with the job so a newly started worker
    // cannot silently acknowledge a member without advancing its group.
    var rows = try q.conn.query(q.statement("SELECT * FROM bazig_jobs WHERE queue_name=? AND " ++ eligible ++ " ORDER BY ready_ms,id LIMIT 1"), &.{ text(name), num(now), num(now) });
    defer rows.deinit();
    if (!try rows.next()) return null;
    const prev = try rows.text(9);
    const attempt = std.math.cast(u16, try rows.int(7)) orelse return error.InvalidJob;
    const limit = std.math.cast(u16, try rows.int(8)) orelse return error.InvalidJob;
    const version = std.math.cast(u16, try rows.int(3)) orelse return error.InvalidJob;
    const data = try rows.blob(4);
    if (prev.len != 32 or data.len > q.max_payload_bytes) return error.InvalidJob;
    var member: ?queue.Flow.Member = null;
    if (rows.columnCount() > 14 and std.mem.eql(u8, try rows.columnName(14), "flow_id") and !try rows.isNull(14)) {
        const id = try rows.text(14);
        if (id.len != 32) return error.InvalidJob;
        member = .{ .id = id[0..32].*, .step = try rows.int(15) };
    }
    const corr = if (try rows.isNull(13)) "" else try rows.text(13);
    if (corr.len > 64) return error.InvalidJob;
    const kind = try q.gpa.dupe(u8, try rows.text(2));
    errdefer q.gpa.free(kind);
    var lease: Lease = .{ .gpa = q.gpa, .id = try rows.int(0), .owner = prev[0..32].*, .attempt = attempt, .max_attempts = limit, .member = member, .correlation_len = @intCast(corr.len), .message = .{ .id = kind, .version = version, .bytes = try q.gpa.dupe(u8, data) } };
    @memcpy(lease.correlation_buf[0..corr.len], corr);
    return lease;
}

pub fn reserve(q: Sql, name: Bytes, lease_ms: u32) !?Lease {
    if (q.conn.inTransaction()) return error.AlreadyInTransaction;
    if (lease_ms == 0 or !queue.validName(name)) return error.InvalidQueue;
    for (0..32) |_| {
        try q.io.checkCancel();
        const now = q.clock.wallMs();
        var item = try q.candidate(name, now) orelse return null;
        errdefer item.deinit();
        const guard = " WHERE id=? AND lease_token=? AND " ++ eligible;
        const flow = queue.Flow{ .q = q };
        if (item.member) |member| {
            if ((try flow.progress(member.id)).canceled) {
                _ = try q.exec("DELETE FROM bazig_jobs" ++ guard, &.{ num(item.id), text(&item.owner), num(now), num(now) });
                item.deinit();
                continue;
            }
        }
        if (item.attempt >= item.max_attempts) {
            var tx = if (item.member != null) try q.conn.begin() else null;
            defer if (tx) |*t| t.deinit();
            const affected = try q.exec("UPDATE bazig_jobs SET failed_ms=?,failure_code='LeaseExpired'" ++ guard, &.{ num(now), num(item.id), text(&item.owner), num(now), num(now) });
            if (affected == 1) if (item.member) |member| try flow.complete(member, false);
            if (tx) |*t| try t.commit();
            item.deinit();
            continue;
        }
        const owner = try q.token();
        const changed = try q.exec("UPDATE bazig_jobs SET attempts=attempts+1,lease_token=?,lease_until=?" ++ guard, &.{
            text(&owner), num(try std.math.add(i64, now, lease_ms)), num(item.id), text(&item.owner), num(now), num(now),
        });
        if (changed == 1) {
            item.owner = owner;
            item.attempt += 1;
            return item;
        }
        item.deinit();
    }
    return error.ReservationLimit;
}

const owned = " WHERE id=? AND lease_token=? AND lease_until>? AND failed_ms IS NULL";
pub fn ack(q: Sql, item: *const Lease) !void {
    var tx = if (item.member != null) try q.conn.begin() else null;
    defer if (tx) |*t| t.deinit();
    if (try q.exec("DELETE FROM bazig_jobs" ++ owned, &.{ num(item.id), text(&item.owner), num(q.clock.wallMs()) }) != 1) return error.LostLease;
    if (item.member) |member| try (queue.Flow{ .q = q }).complete(member, true);
    if (tx) |*t| try t.commit();
}

pub const Failure = enum { retry, permanent, quarantine };
pub fn fail(q: Sql, item: *const Lease, reason: Failure, code: Bytes) !void {
    const now = q.clock.wallMs();
    if (reason == .retry and item.attempt < item.max_attempts) {
        const cap = @min(q.max_retry_ms, q.base_retry_ms <<| @min(31, item.attempt - 1));
        var random: [4]u8 = undefined;
        q.io.random(&random);
        const delay = cap / 2 + std.mem.readInt(u32, &random, .little) % (cap - cap / 2 + 1);
        if (try q.exec("UPDATE bazig_jobs SET lease_until=0, ready_ms=?" ++ owned, &.{ num(now +| delay), num(item.id), text(&item.owner), num(now) }) != 1) return error.LostLease;
    } else {
        var tx = if (item.member != null) try q.conn.begin() else null;
        defer if (tx) |*t| t.deinit();
        const safe = blk: {
            if (code.len == 0 or code.len > 96) break :blk "JobFailed";
            for (code) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') break :blk "JobFailed";
            break :blk code;
        };
        if (try q.exec("UPDATE bazig_jobs SET lease_until=0,failed_ms=?,failure_code=?" ++ owned, &.{ num(now), text(safe), num(item.id), text(&item.owner), num(now) }) != 1) return error.LostLease;
        if (item.member) |member| try (queue.Flow{ .q = q }).complete(member, false);
        if (tx) |*t| try t.commit();
    }
}

pub fn retry(q: Sql, id: i64) !void {
    if (try q.exec("UPDATE bazig_jobs SET attempts=0,ready_ms=?,failure_code=NULL,failed_ms=NULL WHERE id=? AND failed_ms IS NOT NULL", &.{ num(q.clock.wallMs()), num(id) }) != 1) return error.NotFailed;
}
pub fn forget(q: Sql, id: i64) !void {
    if (try q.exec("DELETE FROM bazig_jobs WHERE id=? AND failed_ms IS NOT NULL", &.{num(id)}) != 1) return error.NotFailed;
}

/// False means a committed attempt (or this transaction) already owns the key.
pub fn beginEffect(q: Sql, key: Bytes) !bool {
    if (!q.conn.inTransaction()) return error.TransactionRequired;
    if (key.len == 0 or key.len > 1024) return error.InvalidKey;
    const hash = digest(&.{key});
    const insert_effect = "INSERT INTO bazig_effects (key_hash,created_ms) VALUES (?,?)";
    const params = [_]db.Value{ text(&hash), num(q.clock.wallMs()) };
    const n = switch (q.conn.dialect) {
        .mysql => try q.exec(insert_effect ++ " ON DUPLICATE KEY UPDATE key_hash=key_hash", &params),
        else => try q.exec(insert_effect ++ " ON CONFLICT(key_hash) DO NOTHING", &params),
    };
    return n == 1;
}

pub const FailedJob = struct {
    arena: std.heap.ArenaAllocator,
    id: i64,
    queue_name: Bytes,
    job_type: Bytes,
    attempts: i64,
    failed_ms: i64,
    code: Bytes,
    pub fn deinit(info: *FailedJob) void {
        info.arena.deinit();
        info.* = undefined;
    }
};

pub fn inspect(q: Sql, id: i64) !FailedJob {
    var rows = try q.conn.query(q.statement("SELECT queue_name,job_type,attempts,failed_ms,failure_code FROM bazig_jobs WHERE id=? AND failed_ms IS NOT NULL"), &.{num(id)});
    defer rows.deinit();
    if (!try rows.next()) return error.NotFailed;
    var arena = std.heap.ArenaAllocator.init(q.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const name = try a.dupe(u8, try rows.text(0));
    const kind = try a.dupe(u8, try rows.text(1));
    const code = try a.dupe(u8, try rows.text(4));
    return .{ .arena = arena, .id = id, .queue_name = name, .job_type = kind, .attempts = try rows.int(2), .failed_ms = try rows.int(3), .code = code };
}

pub fn retryAll(q: Sql, name: Bytes) !usize {
    return q.exec("UPDATE bazig_jobs SET attempts=0,ready_ms=?,failure_code=NULL,failed_ms=NULL WHERE queue_name=? AND failed_ms IS NOT NULL", &.{ num(q.clock.wallMs()), text(name) });
}

pub fn prune(q: Sql, before_ms: i64) !usize {
    _ = try q.exec("DELETE FROM bazig_unique WHERE expires_ms<=?", &.{num(q.clock.wallMs())});
    return q.exec("DELETE FROM bazig_jobs WHERE failed_ms<?", &.{num(before_ms)});
}

pub fn oldestAgeMs(q: Sql, name: Bytes) !i64 {
    var rows = try q.conn.query(q.statement("SELECT MIN(created_ms) FROM bazig_jobs WHERE queue_name=? AND failed_ms IS NULL"), &.{text(name)});
    defer rows.deinit();
    if (!try rows.next() or try rows.isNull(0)) return 0;
    return @max(0, q.clock.wallMs() -| try rows.int(0));
}
