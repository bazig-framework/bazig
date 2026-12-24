const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const db = @import("bazig_db");

/// Moves 10 from account 1 to account 2 through a pool, as a handler would.
pub fn Transfer(comptime Pool: type, comptime open: fn (*bazig.testing.Faults) anyerror!Pool, comptime atomic: bool) type {
    return struct {
        const Self = @This();
        pool: Pool,

        pub fn init(c: *Self, faults: *bazig.testing.Faults) !void {
            c.pool = try open(faults);
            errdefer c.pool.deinit();
            const conn = try c.pool.acquire();
            defer c.pool.release(conn);
            try conn.db().script("DROP TABLE IF EXISTS bazig_sweep; CREATE TABLE bazig_sweep(id INTEGER PRIMARY KEY, balance INTEGER NOT NULL); INSERT INTO bazig_sweep VALUES(1, 100), (2, 0);");
        }

        pub fn deinit(c: *Self) void {
            if (c.pool.acquire()) |conn| {
                defer c.pool.release(conn);
                conn.db().script("DROP TABLE bazig_sweep;") catch {};
            } else |_| {}
            c.pool.deinit();
        }

        pub fn act(c: *Self) !void {
            const raw = try c.pool.acquire();
            defer c.pool.release(raw);
            const conn = raw.db();
            var tx: ?db.Transaction = if (atomic) try conn.begin() else null;
            defer if (tx) |*x| x.deinit();
            try conn.exec("UPDATE bazig_sweep SET balance=balance-10 WHERE id=1", &.{});
            try conn.exec("UPDATE bazig_sweep SET balance=balance+10 WHERE id=2", &.{});
            if (tx) |*x| try x.commit();
        }

        pub fn check(c: *Self) !void {
            const conn = try c.pool.acquire();
            defer c.pool.release(conn);
            var total: i64 = 0;
            for ([_][]const u8{ "SELECT balance FROM bazig_sweep WHERE id=1", "SELECT balance FROM bazig_sweep WHERE id=2" }) |sql| {
                var rows = try conn.db().query(sql, &.{});
                defer rows.deinit();
                if (!try rows.next()) return error.AccountMissing;
                total += try rows.int(0);
            }
            if (total != 100) return error.MoneyLost;
        }
    };
}

/// Sweeps the safe transfer, then expects the exact report of the unsafe one.
pub fn exercise(comptime Pool: type, comptime open: fn (*bazig.testing.Faults) anyerror!Pool) !void {
    try bazig.testing.sweep(Transfer(Pool, open, true), .{});
    var buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try t.expectError(error.SweepFailed, bazig.testing.sweep(Transfer(Pool, open, false), .{ .report = &out }));
    try t.expectEqualStrings(
        \\sweep: step 1, busy at UPDATE bazig_sweep SET balance=balance+10 WHERE id=2: MoneyLost
        \\sweep: step 1, dropped at UPDATE bazig_sweep SET balance=balance+10 WHERE id=2: MoneyLost
        \\sweep: step 0, reply_lost at UPDATE bazig_sweep SET balance=balance-10 WHERE id=1: MoneyLost
        \\sweep: step 1, crash at UPDATE bazig_sweep SET balance=balance+10 WHERE id=2: MoneyLost
        \\sweep: 4 of 8 faults broke the case
        \\
    , out.buffered());
}
