const std = @import("std");
const Io = std.Io;
const Registry = @import("bazig").metrics.Registry;
const Faults = @import("bazig").testing.Faults;

pub const Options = struct {
    size: usize,
    /// `0` fails immediately with `error.PoolExhausted`.
    acquire_timeout_ms: u32 = 5000,
    /// Pool label for metrics; borrowed for the pool's lifetime.
    name: []const u8 = "default",
    metrics: ?*Registry = null,
    /// Tests only; borrowed for the pool's lifetime. See `bazig.testing.sweep`.
    faults: ?*Faults = null,
};

/// Thread-safe bounded pool. When `Driver.reset` returns `false`, the pool closes and discards
/// the connection. Drivers can implement `setPoolFaults(*Connection, ?*Faults)` to opt into
/// fault injection on each acquisition.
pub fn Pool(comptime Driver: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        io: Io,
        config: Driver.Config,
        options: Options,
        mutex: Io.Mutex = .init,
        available: Io.Condition = .init,
        idle: []Driver.Connection,
        idle_len: usize = 0,
        opened: usize = 0,

        /// Allocate pool storage. Ownership of `config` transfers to the pool when `Driver` defines
        /// `deinitConfig`.
        pub fn init(gpa: std.mem.Allocator, io: Io, config: Driver.Config, options: Options) !Self {
            if (options.size == 0) return error.InvalidPoolSize;
            const idle = try gpa.alloc(Driver.Connection, options.size);
            const pool: Self = .{
                .gpa = gpa,
                .io = io,
                .config = config,
                .options = options,
                .idle = idle,
            };
            if (options.metrics) |m| m.setDbPool(options.name, 0, 0, 0);
            return pool;
        }

        /// Acquire a connection, verify it responds to `SELECT 1`, and release it.
        pub fn ping(pool: *Self) !void {
            var conn = try pool.acquire();
            defer pool.release(conn);
            try conn.db().ping();
        }

        /// Release all borrowed connections first.
        pub fn deinit(pool: *Self) void {
            std.debug.assert(pool.idle_len == pool.opened);
            if (pool.options.metrics) |m| m.setDbPool(pool.options.name, 0, 0, 0);
            for (pool.idle[0..pool.idle_len]) |*conn| Driver.close(conn);
            pool.gpa.free(pool.idle);
            if (@hasDecl(Driver, "deinitConfig")) Driver.deinitConfig(pool.gpa, &pool.config);
            pool.* = undefined;
        }

        /// Borrow an idle connection, open a new one while below `size`, or wait up to
        /// `acquire_timeout_ms` for one to be released.
        pub fn acquire(pool: *Self) !Driver.Connection {
            const m = pool.options.metrics;
            const start = if (m != null) Io.Timestamp.now(pool.io, .awake) else Io.Timestamp.zero;
            const result = pool.acquireInner();
            if (result) |opened| {
                var conn = opened;
                if (@hasDecl(Driver, "setPoolFaults")) Driver.setPoolFaults(&conn, pool.options.faults);
                if (m) |registry| registry.observeDbAcquire(pool.options.name, elapsed(pool.io, start), true);
                return conn;
            } else |err| {
                if (m) |registry| registry.observeDbAcquire(pool.options.name, elapsed(pool.io, start), false);
                return err;
            }
        }

        fn acquireInner(pool: *Self) !Driver.Connection {
            const deadline = if (pool.options.acquire_timeout_ms > 0)
                Io.Clock.Timestamp.fromNow(pool.io, .{
                    .raw = .fromMilliseconds(pool.options.acquire_timeout_ms),
                    .clock = .awake,
                })
            else
                undefined;

            try pool.mutex.lock(pool.io);
            while (true) {
                if (pool.idle_len > 0) {
                    pool.idle_len -= 1;
                    const conn = pool.idle[pool.idle_len];
                    pool.publishLocked();
                    pool.mutex.unlock(pool.io);
                    return conn;
                }
                if (pool.opened < pool.options.size) {
                    pool.opened += 1;
                    pool.publishLocked();
                    pool.mutex.unlock(pool.io);
                    errdefer pool.forget();
                    return Driver.open(pool.gpa, pool.io, pool.config);
                }
                if (pool.options.acquire_timeout_ms == 0) {
                    pool.mutex.unlock(pool.io);
                    return error.PoolExhausted;
                }
                pool.available.waitTimeout(pool.io, &pool.mutex, .{ .deadline = deadline }) catch |err| {
                    pool.mutex.unlock(pool.io);
                    return switch (err) {
                        error.Timeout => error.PoolExhausted,
                        error.Canceled => error.Canceled,
                    };
                };
            }
        }

        /// Return a borrowed connection. Resets state outside the pool lock; if reset fails,
        /// closes the handle and frees its slot for a fresh connection.
        pub fn release(pool: *Self, conn: Driver.Connection) void {
            var owned = conn;
            if (!Driver.reset(&owned)) {
                Driver.close(&owned);
                pool.forget();
                return;
            }
            pool.mutex.lockUncancelable(pool.io);
            pool.idle[pool.idle_len] = owned;
            pool.idle_len += 1;
            pool.publishLocked();
            pool.mutex.unlock(pool.io);
            pool.available.signal(pool.io);
        }

        fn forget(pool: *Self) void {
            pool.mutex.lockUncancelable(pool.io);
            pool.opened -= 1;
            pool.publishLocked();
            pool.mutex.unlock(pool.io);
            pool.available.signal(pool.io);
        }

        fn publishLocked(pool: *Self) void {
            if (pool.options.metrics) |m| m.setDbPool(pool.options.name, pool.opened, pool.idle_len, pool.opened - pool.idle_len);
        }

        fn elapsed(io: Io, start: Io.Timestamp) u64 {
            return @intCast(@max(0, start.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds()));
        }
    };
}
