//! Borrow one dedicated autocommit connection. Keep fence rows after release.
const std = @import("std");
const db = @import("bazig_db");
const Locks = @This();
const Bytes = []const u8;

conn: db.Conn,
io: std.Io,

pub const schema: db.Migration = .{ .id = "0001_bazig_locks", .kind = .{ .schema = .{ .up = up, .down = down } } };
fn up(s: *db.Schema) !void {
    try s.createTable("bazig_locks", &.{
        .string("lock_id", 64, .{ .primary_key = true }),
        .bigInt("fence", .{}),
        .bigInt("expires_ms", .{}),
        .int("revision", .{}),
    });
}
fn down(s: *db.Schema) !void {
    try s.dropTable("bazig_locks");
}

fn id(key: Bytes) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}
fn now(comptime d: db.Dialect) Bytes {
    return switch (d) {
        .sqlite => "CAST(unixepoch('subsec')*1000 AS INTEGER)",
        .postgres => "CAST(EXTRACT(EPOCH FROM clock_timestamp())*1000 AS BIGINT)",
        .mysql => "CAST(UNIX_TIMESTAMP(CURRENT_TIMESTAMP(3))*1000 AS SIGNED)",
    };
}

pub fn acquire(self: Locks, key: Bytes, lease_ms: u32, wait_ms: u32) !i64 {
    return @import("root.zig").acquireLease(i64, self, key, lease_ms, wait_ms);
}

pub fn tryAcquire(self: Locks, key: Bytes, lease_ms: u32) !?i64 {
    if (key.len == 0 or key.len > 1024 or lease_ms == 0) return error.InvalidLease;
    const conn = self.conn;
    if (conn.inTransaction()) return error.AlreadyInTransaction;
    const hash = id(key);
    const name = db.Value{ .text = &hash };
    var tx = try conn.begin();
    defer tx.deinit();
    const insert = "INSERT INTO bazig_locks (lock_id,fence,expires_ms,revision) VALUES (";
    try conn.exec(switch (conn.dialect) {
        .sqlite => insert ++ "?,0,0,0) ON CONFLICT(lock_id) DO NOTHING",
        .postgres => insert ++ "$1,0,0,0) ON CONFLICT(lock_id) DO NOTHING",
        .mysql => insert ++ "?,0,0,0) ON DUPLICATE KEY UPDATE lock_id=lock_id",
    }, &.{name});
    const claim = switch (conn.dialect) {
        inline else => |d| comptime "UPDATE bazig_locks SET fence=fence+1, expires_ms=" ++ now(d) ++ (if (d == .postgres) "+$1 WHERE lock_id=$2" else "+? WHERE lock_id=?") ++ " AND expires_ms<=" ++ now(d),
    };
    try conn.exec(claim, &.{ .{ .int = lease_ms }, name });
    if (conn.changes() != 1) return null;
    const fence = blk: {
        const select = "SELECT fence FROM bazig_locks WHERE lock_id=";
        var rows = try conn.query(if (conn.dialect == .postgres) select ++ "$1" else select ++ "?", &.{name});
        defer rows.deinit();
        if (!try rows.next()) return error.LostLock;
        break :blk try rows.int(0);
    };
    try tx.commit();
    return fence;
}

fn change(self: Locks, key: Bytes, fence: i64, ms: u32, comptime releasing: bool) !void {
    const conn = self.conn;
    if (conn.inTransaction()) return error.AlreadyInTransaction;
    const hash = id(key);
    // Toggle revision so MySQL reports one changed row even for a same-tick renewal.
    const sql = switch (conn.dialect) {
        inline else => |d| comptime "UPDATE bazig_locks SET revision=1-revision,expires_ms=" ++ (if (releasing) "0" else now(d) ++ (if (d == .postgres) "+$1" else "+?")) ++
            (if (d == .postgres) (if (releasing) " WHERE lock_id=$1 AND fence=$2" else " WHERE lock_id=$2 AND fence=$3") else " WHERE lock_id=? AND fence=?") ++ " AND expires_ms>" ++ now(d),
    };
    const params = [_]db.Value{ .{ .int = ms }, .{ .text = &hash }, .{ .int = fence } };
    try conn.exec(sql, if (releasing) params[1..] else &params);
    if (conn.changes() != 1) return error.LostLock;
}

pub fn renew(self: Locks, key: Bytes, fence: i64, ms: u32) !void {
    if (ms == 0) return error.InvalidLease;
    try self.change(key, fence, ms, false);
}
pub fn release(self: Locks, key: Bytes, fence: i64) !void {
    try self.change(key, fence, 0, true);
}
