const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_db");
const services = @import("bazig_services");
const queue = @import("root.zig");
const Sql = queue.Sql;
const Io = std.Io;
const Bytes = []const u8;

pub const schema: db.Migration = .{ .id = "0003_bazig_workers", .kind = .{ .schema = .{ .up = up, .down = down } } };
fn up(s: *db.Schema) !void {
    try s.createTable("bazig_workers", &.{
        .string("worker_name", 96, .{ .primary_key = true }), .bigInt("heartbeat", .{}),
        .bigInt("completed", .{}),                            .bigInt("failed", .{}),
        .bigInt("retries", .{}),                              .bigInt("quarantined", .{}),
        .bigInt("timed_out", .{}),                            .bigInt("duration_ms", .{}),
        .bigInt("peak_bytes", .{}),                           .int("running", .{}),
    });
}
fn down(s: *db.Schema) !void {
    try s.dropTable("bazig_workers");
}

pub const Stats = struct {
    heartbeat: i64 = 0,
    completed: i64 = 0,
    failed: i64 = 0,
    retries: i64 = 0,
    quarantined: i64 = 0,
    timed_out: i64 = 0,
    duration_ms: i64 = 0,
    peak_bytes: i64 = 0,
    running: bool = false,
};

const fields = "worker_name,heartbeat,completed,failed,retries,quarantined,timed_out,duration_ms,peak_bytes,running";
const insert = "INSERT INTO bazig_workers (" ++ fields ++ ") VALUES ";
const restart_name = "_restart";
pub fn restart(q: Sql) !void {
    const sql = insert ++ "('_restart',1,0,0,0,0,0,0,0,0)";
    switch (q.conn.dialect) {
        .mysql => _ = try q.exec(sql ++ " ON DUPLICATE KEY UPDATE heartbeat=heartbeat+1", &.{}),
        else => _ = try q.exec(sql ++ " ON CONFLICT(worker_name) DO UPDATE SET heartbeat=bazig_workers.heartbeat+1", &.{}),
    }
}
fn generation(q: Sql) !i64 {
    var rows = try q.conn.query("SELECT heartbeat FROM bazig_workers WHERE worker_name='_restart'", &.{});
    defer rows.deinit();
    return if (try rows.next()) try rows.int(0) else 0;
}

pub fn status(q: Sql, name: Bytes) !?Stats {
    var rows = try q.conn.query(q.statement("SELECT " ++ fields ++ " FROM bazig_workers WHERE worker_name=?"), &.{.{ .text = name }});
    defer rows.deinit();
    if (!try rows.next()) return null;
    return .{ .heartbeat = try rows.int(1), .completed = try rows.int(2), .failed = try rows.int(3), .retries = try rows.int(4), .quarantined = try rows.int(5), .timed_out = try rows.int(6), .duration_ms = try rows.int(7), .peak_bytes = try rows.int(8), .running = try rows.int(9) != 0 };
}

pub const Health = struct {
    q: Sql,
    worker: ?Bytes = null,
    stale_ms: i64 = 60_000,
    queues: []const Bytes = &.{"default"},
    max_age_ms: i64 = 0,
    max_pending: usize = 0,

    pub fn health(self: *Health, _: Io, detail: *Io.Writer) !services.health.State {
        if (self.worker) |name| {
            const s = try status(self.q, name) orelse {
                detail.print("worker {s} missing", .{name}) catch {};
                return .down;
            };
            const silent = self.q.clock.wallMs() -| s.heartbeat;
            if (silent > self.stale_ms) {
                detail.print("worker {s} silent {d}ms", .{ name, silent }) catch {};
                return .down;
            }
        }
        var state: services.health.State = .ok;
        for (self.queues) |name| {
            const age = try self.q.oldestAgeMs(name);
            const pending = try self.q.pending(name);
            if ((self.max_age_ms > 0 and age > self.max_age_ms) or (self.max_pending > 0 and pending > self.max_pending)) {
                detail.print("{s}queue {s} pending={d} oldest_ms={d}", .{ if (state == .ok) "" else "; ", name, pending, age }) catch {};
                state = .degraded;
            }
        }
        return state;
    }
};

fn heartbeat(q: Sql, name: Bytes, s: *Stats) !void {
    s.heartbeat = q.clock.wallMs();
    const sql = insert ++ "(?,?,?,?,?,?,?,?,?,?)";
    const values = [_]db.Value{ .{ .text = name }, .{ .int = s.heartbeat }, .{ .int = s.completed }, .{ .int = s.failed }, .{ .int = s.retries }, .{ .int = s.quarantined }, .{ .int = s.timed_out }, .{ .int = s.duration_ms }, .{ .int = s.peak_bytes }, .{ .int = @intFromBool(s.running) } };
    switch (q.conn.dialect) {
        .mysql => _ = try q.exec(sql ++ " ON DUPLICATE KEY UPDATE heartbeat=VALUES(heartbeat),completed=VALUES(completed),failed=VALUES(failed),retries=VALUES(retries),quarantined=VALUES(quarantined),timed_out=VALUES(timed_out),duration_ms=VALUES(duration_ms),peak_bytes=VALUES(peak_bytes),running=VALUES(running)", &values),
        else => _ = try q.exec(sql ++ " ON CONFLICT(worker_name) DO UPDATE SET heartbeat=excluded.heartbeat,completed=excluded.completed,failed=excluded.failed,retries=excluded.retries,quarantined=excluded.quarantined,timed_out=excluded.timed_out,duration_ms=excluded.duration_ms,peak_bytes=excluded.peak_bytes,running=excluded.running", &values),
    }
}

pub const Lane = struct { name: Bytes, weight: u16 = 1 };
pub const Config = struct {
    name: Bytes,
    queues: []const Lane = &.{.{ .name = "default" }},
    timeout_ms: u32 = 30000,
    lease_ms: u32 = 60000,
    execution_bytes: usize = 65536,
    poll_ms: u32 = 250,
    middleware: []const Middleware = &.{},
    classify: ?*const fn (anyerror) Sql.Failure = null,
    /// Called after each recorded attempt, on the worker's thread.
    observe: ?*const fn (JobLog) void = null,
    metrics: ?*bazig.metrics.Registry = null,

    pub fn validate(c: Config) !void {
        if (!queue.validName(c.name) or std.mem.eql(u8, c.name, restart_name) or c.queues.len == 0 or c.queues.len > 64 or c.poll_ms == 0 or c.timeout_ms == 0 or c.lease_ms <= c.timeout_ms) return error.InvalidWorker;
        for (c.queues) |lane| if (lane.weight == 0 or !queue.validName(lane.name)) return error.InvalidQueue;
    }
};
pub const JobLog = struct {
    worker: Bytes,
    queue: Bytes,
    job_type: Bytes,
    job_id: i64,
    attempt: u16,
    correlation_id: Bytes,
    outcome: enum { completed, retry, failed, quarantined },
    error_name: Bytes,
    duration_ms: i64,
    peak_bytes: usize,

    /// Payloads never appear.
    pub fn stderr(record: JobLog) void {
        var buffer: [1024]u8 = undefined;
        var out: Io.Writer = .fixed(&buffer);
        std.json.Stringify.value(record, .{}, &out) catch return;
        std.debug.print("{s}\n", .{out.buffered()});
    }
};

pub const Run = struct {
    once: bool = false,
    stop_when_empty: bool = false,
    max_jobs: ?u32 = null,
    max_time_ms: ?u63 = null,
};

pub fn Worker(comptime Jobs: type) type {
    return struct {
        const Self = @This();
        q: Sql,
        state: ?*anyopaque,
        config: Config,
        stats: Stats = .{},
        execution: services.Execution,
        stop_requested: Io.Event = .unset,
        lane: usize = 0,
        served: u16 = 0,

        pub fn init(q: Sql, state: ?*anyopaque, config: Config) !Self {
            try config.validate();
            return .{ .q = q, .state = state, .config = config, .execution = try .init(q.gpa, .{ .execution_bytes = config.execution_bytes }) };
        }
        pub fn deinit(self: *Self) void {
            self.execution.deinit();
            self.* = undefined;
        }
        pub fn stop(self: *Self) void {
            self.stop_requested.set(self.q.io);
        }
        fn invoke(ctx: *queue.Context, msg: queue.Message, done: *Io.Event, layers: []const Middleware) anyerror!void {
            defer done.set(ctx.io);
            var entered: usize = 0;
            var failure: ?anyerror = null;
            defer while (entered > 0) {
                entered -= 1;
                layers[entered].leave(ctx, msg, failure);
            };
            for (layers) |mw| {
                if (!(mw.enter(ctx, msg) catch |err| {
                    failure = err;
                    return err;
                })) return;
                entered += 1;
            }
            Jobs.run(ctx, msg) catch |err| {
                failure = err;
                return err;
            };
        }
        fn handle(self: *Self, name: Bytes, item: *Sql.Lease) !void {
            const io = self.q.io;
            self.execution.reset();
            var ctx = queue.Context{ .io = io, .allocator = self.execution.allocator(), .ptr = self.state, .attempt = item.attempt, .job_id = item.id, .queue_name = name, .correlation_id = item.correlationId() };
            var done: Io.Event = .unset;
            var task = try io.concurrent(invoke, .{ &ctx, item.message, &done, self.config.middleware });
            done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(self.config.timeout_ms) } }) catch |err| {
                _ = task.cancel(io) catch {};
                return err;
            };
            return task.await(io);
        }

        fn process(self: *Self, name: Bytes, item: *Sql.Lease) !void {
            const start = self.q.clock.monotonicMs();
            var outcome: ?@FieldType(JobLog, "outcome") = null;
            var code: Bytes = "";
            defer {
                const elapsed = self.q.clock.monotonicMs() - start;
                const used = self.execution.scratch.end_index;
                self.stats.duration_ms +|= elapsed;
                self.stats.peak_bytes = @max(self.stats.peak_bytes, @as(i64, @intCast(used)));
                if (outcome) |o| {
                    if (self.config.observe) |observe| observe(.{ .worker = self.config.name, .queue = name, .job_type = item.message.id, .job_id = item.id, .attempt = item.attempt, .correlation_id = item.correlationId(), .outcome = o, .error_name = code, .duration_ms = elapsed, .peak_bytes = used });
                    if (self.config.metrics) |registry| registry.observeJob(name, if (std.mem.eql(u8, code, "UnknownJob")) "-" else item.message.id, @tagName(o));
                }
            }
            self.handle(name, item) catch |err| {
                if (err == error.Canceled) return err;
                const action: Sql.Failure = switch (err) {
                    error.UnknownJob, error.UnknownVersion, error.InvalidPayload => .quarantine,
                    else => if (self.config.classify) |classify| classify(err) else .retry,
                };
                try self.q.fail(item, action, @errorName(err));
                if (err == error.Timeout) self.stats.timed_out += 1;
                if (action == .quarantine) self.stats.quarantined += 1;
                const retry = action == .retry and item.attempt < item.max_attempts;
                if (retry) self.stats.retries += 1 else self.stats.failed += 1;
                code = @errorName(err);
                outcome = if (action == .quarantine) .quarantined else if (retry) .retry else .failed;
                return;
            };
            try self.q.ack(item);
            self.stats.completed += 1;
            outcome = .completed;
        }

        pub fn once(self: *Self) !bool {
            const lanes = self.config.queues;
            for (0..lanes.len) |_| {
                const current = lanes[self.lane];
                var lease = try self.q.reserve(current.name, self.config.lease_ms);
                if (lease != null) self.served += 1;
                if (lease == null or self.served == current.weight) {
                    self.lane = (self.lane + 1) % lanes.len;
                    self.served = 0;
                }
                if (lease) |*item| {
                    defer item.deinit();
                    try self.process(current.name, item);
                    return true;
                }
            }
            return false;
        }

        /// The application owns bootstrapping.
        pub fn command(self: *Self, args: []const Bytes, out: *Io.Writer) !void {
            if (args.len == 0) return error.UnknownCommand;
            if (std.mem.eql(u8, args[0], "queue:work")) {
                var opt = Run{};
                for (args[1..]) |arg| {
                    if (std.mem.eql(u8, arg, "--once")) opt.once = true else if (std.mem.eql(u8, arg, "--stop-when-empty")) opt.stop_when_empty = true else if (std.mem.startsWith(u8, arg, "--max-jobs=")) opt.max_jobs = std.fmt.parseInt(u32, arg["--max-jobs=".len..], 10) catch return error.InvalidOption else if (std.mem.startsWith(u8, arg, "--max-time=")) opt.max_time_ms = 1000 * @as(u63, std.fmt.parseInt(u32, arg["--max-time=".len..], 10) catch return error.InvalidOption) else return error.InvalidOption;
                }
                return self.run(opt);
            }
            if (args.len != 1) return error.InvalidOption;
            if (std.mem.eql(u8, args[0], "queue:restart")) return restart(self.q);
            if (!std.mem.eql(u8, args[0], "queue:status")) return error.UnknownCommand;
            const s = try status(self.q, self.config.name) orelse Stats{};
            try out.print("worker={s} running={} heartbeat={d} completed={d} failed={d} retries={d} quarantined={d} timed_out={d} duration_ms={d} peak_bytes={d}\n", .{ self.config.name, s.running, s.heartbeat, s.completed, s.failed, s.retries, s.quarantined, s.timed_out, s.duration_ms, s.peak_bytes });
            for (self.config.queues) |lane| {
                const age = try self.q.oldestAgeMs(lane.name);
                try out.print("queue={s} pending={d} failed={d} oldest_ms={d}\n", .{ lane.name, try self.q.pending(lane.name), try self.q.failed(lane.name), age });
            }
        }

        fn laneTask(self: *Self, all: []const *Self, opt: Run, result: *?anyerror) void {
            self.run(opt) catch |err| {
                result.* = err;
                for (all) |other| other.stop();
            };
        }

        /// Concurrency is the number of distinct, preallocated workers supplied.
        pub fn runAll(all: []const *Self, opt: Run) !void {
            if (all.len == 0 or all.len > 64) return error.InvalidConcurrency;
            for (all, 0..) |worker, i| {
                for (all[0..i]) |prev| {
                    if (prev.q.conn.ptr == worker.q.conn.ptr) return error.SharedConnection;
                    if (std.mem.eql(u8, prev.config.name, worker.config.name)) return error.DuplicateWorker;
                }
            }
            const io = all[0].q.io;
            var errors: [64]?anyerror = @splat(null);
            var group: Io.Group = .init;
            defer group.cancel(io);
            for (all, 0..) |worker, i| try group.concurrent(io, laneTask, .{ worker, all, opt, &errors[i] });
            try group.await(io);
            for (errors[0..all.len]) |result| if (result) |err| return err;
        }

        const heartbeat_interval_ms: i64 = 1000;

        pub fn run(self: *Self, opt: Run) !void {
            const before = try generation(self.q);
            const start = self.q.clock.monotonicMs();
            var last_heartbeat: ?i64 = null;
            var count: u64 = 0;
            self.stats.running = true;
            defer {
                self.stats.running = false;
                heartbeat(self.q, self.config.name, &self.stats) catch {};
            }
            while (!self.stop_requested.isSet()) {
                const now = self.q.clock.monotonicMs();
                const elapsed = now - start;
                if (opt.max_time_ms) |ms| if (elapsed >= ms) break;
                if (opt.max_jobs) |max| if (count >= max) break;
                if (try generation(self.q) != before) break;
                if (last_heartbeat == null or now - last_heartbeat.? >= heartbeat_interval_ms) {
                    try heartbeat(self.q, self.config.name, &self.stats);
                    last_heartbeat = now;
                }
                const worked = try self.once();
                if (opt.once or (!worked and opt.stop_when_empty)) break;
                if (worked) {
                    count += 1;
                } else {
                    const ms = if (opt.max_time_ms) |limit| @min(limit - elapsed, self.config.poll_ms) else self.config.poll_ms;
                    self.stop_requested.waitTimeout(self.q.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(ms) } }) catch |err| switch (err) {
                        error.Timeout => continue,
                        else => return err,
                    };
                }
            }
        }
    };
}

pub const Middleware = struct {
    ptr: *anyopaque,
    before: *const fn (*anyopaque, *queue.Context, queue.Message) anyerror!bool,
    after: *const fn (*anyopaque, *queue.Context, queue.Message, ?anyerror) void,

    pub fn init(instance: anytype) Middleware {
        const Adapter = struct {
            fn before(ptr: *anyopaque, ctx: *queue.Context, msg: queue.Message) anyerror!bool {
                const p: @TypeOf(instance) = @ptrCast(@alignCast(ptr));
                return p.enter(ctx, msg);
            }
            fn after(ptr: *anyopaque, ctx: *queue.Context, msg: queue.Message, err: ?anyerror) void {
                const p: @TypeOf(instance) = @ptrCast(@alignCast(ptr));
                p.leave(ctx, msg, err);
            }
        };
        return .{ .ptr = instance, .before = Adapter.before, .after = Adapter.after };
    }

    pub fn enter(m: Middleware, ctx: *queue.Context, msg: queue.Message) !bool {
        return m.before(m.ptr, ctx, msg);
    }
    pub fn leave(m: Middleware, ctx: *queue.Context, msg: queue.Message, err: ?anyerror) void {
        m.after(m.ptr, ctx, msg, err);
    }
};

/// Use from a registry collector that borrows a pooled connection; failed queries leave the
/// previous gauge value in place.
pub fn refreshDepth(registry: *bazig.metrics.Registry, q: Sql, queues: []const []const u8) void {
    for (queues) |name| {
        const pending = q.pending(name) catch continue;
        const failed = q.failed(name) catch continue;
        registry.setQueueDepth(name, pending, failed);
    }
}

pub const Gate = struct {
    clock: services.Clock,
    limit: u32 = 0,
    window_ms: u32 = 1000,
    no_overlap: bool = false,
    max_failures: u32 = 0,
    cooldown_ms: u32 = 1000,
    mutex: Io.Mutex = .init,
    accepted: u64 = 0,
    failed: u64 = 0,
    window_end: i64 = 0,
    blocked_until: i64 = 0,
    used: u32 = 0,
    failures: u32 = 0,
    active: u32 = 0,

    pub fn middleware(g: *Gate) Middleware {
        return .init(g);
    }
    pub fn enter(g: *Gate, ctx: *queue.Context, _: queue.Message) !bool {
        try g.mutex.lock(ctx.io);
        defer g.mutex.unlock(ctx.io);
        const now = g.clock.monotonicMs();
        if (g.no_overlap and g.active > 0) return error.Overlap;
        if (now < g.blocked_until) return error.Throttled;
        if (now >= g.window_end) {
            g.window_end = now +| g.window_ms;
            g.used = 0;
        }
        if (g.limit != 0 and g.used >= g.limit) return error.RateLimited;
        g.used +|= 1;
        g.accepted +|= 1;
        g.active += 1;
        return true;
    }
    pub fn leave(g: *Gate, ctx: *queue.Context, _: queue.Message, err: ?anyerror) void {
        g.mutex.lockUncancelable(ctx.io);
        defer g.mutex.unlock(ctx.io);
        g.active -= 1;
        if (err != null) {
            g.failed +|= 1;
            g.failures +|= 1;
            if (g.max_failures != 0 and g.failures >= g.max_failures) {
                g.blocked_until = g.clock.monotonicMs() +| g.cooldown_ms;
                g.failures = 0;
            }
        } else g.failures = 0;
    }
};
