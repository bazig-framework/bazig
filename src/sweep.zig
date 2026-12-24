const std = @import("std");

pub const Fault = enum {
    /// The call fails once and has no effect. The connection stays usable.
    busy,
    /// The connection closes before the call takes effect.
    dropped,
    /// The call takes effect, then the connection closes before the reply arrives.
    reply_lost,
    /// The process dies before the call takes effect: this call and every later one fails, on every
    /// connection and disk, until `check`. Open transactions on swept connections roll back.
    /// Memory survives, so rebuild it in `check` if it matters.
    crash,
};

/// Fails one call of a `sweep`. It must outlive the pools, connections and disks that borrow it.
/// It is not synchronized, so `act` must not issue overlapping calls.
pub const Faults = struct {
    plan: ?Plan = null, // internal
    armed: bool = false, // internal
    steps: usize = 0, // internal
    /// The one connection the fault closed.
    closed: ?*const anyopaque = null, // internal
    fired: bool = false, // internal
    call_buf: [96]u8 = undefined, // internal
    call_len: usize = 0, // internal

    transactions: std.AutoHashMapUnmanaged(*anyopaque, Rollback) = .empty, // internal
    recovery_error: ?anyerror = null, // internal

    const Rollback = *const fn (*anyopaque) anyerror!void;
    const Plan = struct { step: usize, fault: Fault };

    pub fn crashed(f: *const Faults) bool { // internal
        return f.armed and f.fired and f.plan.?.fault == .crash;
    }

    /// Borrow the driver only while its transaction is open.
    pub fn transaction(f: *Faults, owner: *anyopaque, rollback: ?Rollback) void { // internal
        if (f.fired or (f.plan orelse return).fault != .crash) return;
        if (rollback) |cb| {
            f.transactions.put(std.heap.page_allocator, owner, cb) catch |err| {
                f.recovery_error = err;
            };
        } else _ = f.transactions.remove(owner);
    }

    /// Counts one call on the connection identified by `owner` and returns the fault to inject.
    pub fn next(f: *Faults, owner: *const anyopaque, call: []const u8) error{Closed}!?Fault { // internal
        if (!f.armed) return null;
        if (f.closed == owner or f.crashed()) return error.Closed;
        const step = f.steps;
        f.steps += 1;
        const plan = f.plan orelse return null;
        if (step != plan.step) return null;
        f.fired = true;
        f.call_len = @min(call.len, f.call_buf.len);
        @memcpy(f.call_buf[0..f.call_len], call[0..f.call_len]);
        if (plan.fault != .busy) f.closed = owner;
        if (plan.fault == .crash) {
            var it = f.transactions.iterator();
            while (it.next()) |entry| {
                entry.value_ptr.*(entry.key_ptr.*) catch |err| {
                    f.recovery_error = err;
                };
            }
        }
        return plan.fault;
    }

    /// Counts one call to a service without a connection to lose, such as an HTTP API, and names it in
    /// reports. After `error.Unavailable`, report a failure without calling the service. When it returns
    /// true, make the call and then report a timeout, because its reply was lost.
    pub fn admit(f: *Faults, name: []const u8) error{Unavailable}!bool {
        const fault = (f.next(f, name) catch return error.Unavailable) orelse return false;
        f.reopen(f); // Only a crash affects later calls.
        return if (fault == .reply_lost) true else error.Unavailable;
    }

    /// Pools call this on acquire, because a real pool replaces a closed connection.
    /// A crash still fails the calls that follow.
    pub fn reopen(f: *Faults, owner: *const anyopaque) void { // internal
        if (f.closed == owner) f.closed = null;
    }
};

pub const SweepOptions = struct {
    /// Receives one line per broken fault. Null prints to standard error.
    report: ?*std.Io.Writer = null,
    /// Leave out `crash` when `act` must recover on its own, for example by retrying.
    faults: []const Fault = std.enums.values(Fault),
};

/// Runs `Case` once without faults, then once for every fault in `options` at every swept call of `act`.
///
/// `Case` declares four methods, called in this order on fresh memory for each run:
/// - `init(*Case, *Faults) !void` builds the fixture and hands the faults to `PoolOptions.faults`,
///   `Conn.faults`, a `Faulty` wrapper or a fake that asks `Faults.admit`. Its own calls never fail.
/// - `act(*Case) !void` performs the operation. Its error is ignored once a fault was injected.
/// - `check(*Case) !void` returns an error when the data is wrong. Its calls never fail.
/// - `deinit(*Case) void` runs after every successful `init`.
///
/// Returns the case's own error when it fails without a fault, `error.NothingToFail` when `act`
/// reached no swept call or `options` lists no fault, `error.StepsChanged` when a run made fewer calls
/// than the first, and `error.SweepFailed` after reporting every fault that broke `check`.
pub fn sweep(comptime Case: type, options: SweepOptions) !void {
    var faults: Faults = .{};
    try once(Case, &faults);
    const steps = faults.steps;
    if (steps == 0 or options.faults.len == 0) return error.NothingToFail;
    var broken: usize = 0;
    for (options.faults) |fault| for (0..steps) |step| {
        faults = .{ .plan = .{ .step = step, .fault = fault } };
        const result = once(Case, &faults);
        if (!faults.fired) {
            try result;
            return error.StepsChanged;
        }
        result catch |err| {
            broken += 1;
            try print(options.report, "sweep: step {d}, {t} at {s}: {t}\n", .{ step, fault, faults.call_buf[0..faults.call_len], err });
        };
    };
    if (broken == 0) return;
    try print(options.report, "sweep: {d} of {d} faults broke the case\n", .{ broken, steps * options.faults.len });
    return error.SweepFailed;
}

fn once(comptime Case: type, faults: *Faults) !void {
    defer faults.transactions.deinit(std.heap.page_allocator);
    var case: Case = undefined;
    try case.init(faults);
    defer case.deinit();
    faults.armed = true;
    const acted = case.act();
    faults.armed = false;
    faults.closed = null;
    if (!faults.fired) try acted else acted catch {};
    if (faults.recovery_error) |err| return err;
    try case.check();
}

fn print(out: ?*std.Io.Writer, comptime fmt: []const u8, args: anytype) !void {
    if (out) |w| try w.print(fmt, args) else std.debug.print(fmt, args);
}
