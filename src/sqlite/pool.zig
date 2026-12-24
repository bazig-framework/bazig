//! A bounded set of SQLite connections shared by concurrent workers.
//!
//! Each request should borrow at most one connection, so a pool sized to the server's worker count
//! never runs out.
const std = @import("std");
const Io = std.Io;
const bazig = @import("bazig");
const Connection = @import("root.zig").Connection;
const Pool = @This();

gpa: std.mem.Allocator,
io: Io,
path: [:0]u8,
options: Options,
mutex: Io.Mutex = .init,
idle: []Connection,
idle_len: usize = 0,
opened: usize = 0,

pub const Options = struct {
    size: usize,
    busy_timeout_ms: u31 = 5000,
    /// Pool label for metrics; borrowed for the pool's lifetime.
    name: []const u8 = "default",
    metrics: ?*bazig.metrics.Registry = null,
    /// Tests only; borrowed for the pool's lifetime. See `bazig.testing.sweep`.
    faults: ?*bazig.testing.Faults = null,
};

/// The pool copies `path`.
pub fn init(gpa: std.mem.Allocator, io: Io, path: []const u8, options: Options) !Pool {
    if (options.size == 0 or (options.size > 1 and std.mem.eql(u8, path, ":memory:"))) return error.InvalidPoolSize;
    const owned = try gpa.dupeSentinel(u8, path, 0);
    errdefer gpa.free(owned);
    const idle = try gpa.alloc(Connection, options.size);
    const pool: Pool = .{ .gpa = gpa, .io = io, .path = owned, .options = options, .idle = idle };
    if (options.metrics) |m| m.setDbPool(options.name, 0, 0, 0);
    return pool;
}

/// Release all borrowed connections first.
pub fn deinit(pool: *Pool) void {
    std.debug.assert(pool.idle_len == pool.opened);
    if (pool.options.metrics) |m| m.setDbPool(pool.options.name, 0, 0, 0);
    for (pool.idle[0..pool.idle_len]) |*conn| conn.close();
    pool.gpa.free(pool.idle);
    pool.gpa.free(pool.path);
    pool.* = undefined;
}

/// Borrow an idle connection, or open one while fewer than `size` exist. Returns
/// `error.PoolExhausted` instead of waiting when every connection is borrowed.
pub fn acquire(pool: *Pool) !Connection {
    const m = pool.options.metrics;
    const start = if (m != null) Io.Timestamp.now(pool.io, .awake) else Io.Timestamp.zero;
    var result = pool.acquireInner();
    if (result) |*conn| {
        conn.faults = pool.options.faults;
        if (conn.faults) |faults| faults.reopen(conn.db().ptr);
        if (m) |registry| registry.observeDbAcquire(pool.options.name, elapsed(pool.io, start), true);
        return conn.*;
    } else |err| {
        if (m) |registry| registry.observeDbAcquire(pool.options.name, elapsed(pool.io, start), false);
        return err;
    }
}

fn acquireInner(pool: *Pool) !Connection {
    pool.mutex.lockUncancelable(pool.io);
    if (pool.idle_len > 0) {
        pool.idle_len -= 1;
        var conn = pool.idle[pool.idle_len];
        conn.metrics = pool.options.metrics;
        pool.publishLocked();
        pool.mutex.unlock(pool.io);
        return conn;
    }
    if (pool.opened == pool.options.size) {
        pool.mutex.unlock(pool.io);
        return error.PoolExhausted;
    }
    // Reserve the slot, then open outside the lock.
    pool.opened += 1;
    pool.publishLocked();
    pool.mutex.unlock(pool.io);
    errdefer pool.forget();
    var conn = try Connection.open(pool.path, .{ .busy_timeout_ms = pool.options.busy_timeout_ms });
    errdefer conn.close();
    try conn.script("PRAGMA journal_mode=WAL");
    try conn.trackRows(pool.gpa);
    conn.metrics = pool.options.metrics;
    return conn;
}

/// Return the connection and finalize all its outstanding statements. Do not use
/// or deinit rows after release. Failed rollbacks discard the connection.
pub fn release(pool: *Pool, conn: Connection) void {
    if (conn.faults) |faults| faults.transaction(conn.db().ptr, null);
    var owned = conn;
    owned.resetRows();
    if (owned.inTransaction()) {
        owned.exec("ROLLBACK", &.{}) catch |err| {
            std.log.warn("closing pooled SQLite connection after failed rollback: {t}", .{err});
            return pool.discard(owned);
        };
    }
    pool.mutex.lockUncancelable(pool.io);
    defer pool.mutex.unlock(pool.io);
    pool.idle[pool.idle_len] = owned;
    pool.idle_len += 1;
    pool.publishLocked();
}

/// Return a borrowed connection whose session state could not be restored. Invalidates its rows.
pub fn discard(pool: *Pool, conn: Connection) void {
    var owned = conn;
    owned.close();
    pool.forget();
}

fn forget(pool: *Pool) void {
    pool.mutex.lockUncancelable(pool.io);
    defer pool.mutex.unlock(pool.io);
    pool.opened -= 1;
    pool.publishLocked();
}

fn publishLocked(pool: *Pool) void {
    if (pool.options.metrics) |m| m.setDbPool(pool.options.name, pool.opened, pool.idle_len, pool.opened - pool.idle_len);
}

fn elapsed(io: Io, start: Io.Timestamp) u64 {
    return @intCast(@max(0, start.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds()));
}
