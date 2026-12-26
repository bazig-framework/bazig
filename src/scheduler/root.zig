const std = @import("std");
const db = @import("bazig_db");
const services = @import("bazig_services");
const queue = @import("bazig_queue");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const time = @import("bazig_services").time;
pub const Zone = time.Zone;
pub const Dst = time.Dst;
pub const Rule = time.Rule;
const cron = @import("cron.zig");
pub const Cron = cron.Cron;
pub const Every = cron.Every;
pub const Schedule = cron.Schedule;

pub const schema: db.Migration = .{ .id = "0005_bazig_scheduler", .kind = .{ .schema = .{ .up = up, .down = down } } };
fn up(s: *db.Schema) !void {
    try s.createTable("bazig_schedules", &.{
        .string("task_name", 96, .{ .primary_key = true }), .bigInt("cursor_ms", .{}),
        .bigInt("running_until", .{}),                      .bigInt("holder_ms", .{}),
        .bigInt("runs", .{}),                               .bigInt("failures", .{}),
        .bigInt("missed", .{}),                             .bigInt("skipped", .{}),
        .bigInt("last_ms", .{}),                            .string("last_status", 16, .{}),
        .string("last_error", 96, .{}),                     .bigInt("last_duration_ms", .{}),
    });
    try s.createTable("bazig_schedule_runs", &.{
        .id("id"),                   .string("task_name", 96, .{}),  .bigInt("occurrence_ms", .{}),
        .string("status", 16, .{}),  .bigInt("started_ms", .{}),     .bigInt("finished_ms", .{}),
        .bigInt("duration_ms", .{}), .string("error_code", 96, .{}),
    });
    try s.createIndex("bazig_schedule_occurrence", "bazig_schedule_runs", &.{ "task_name", "occurrence_ms" }, true);
}
fn down(s: *db.Schema) !void {
    for ([_]Bytes{ "bazig_schedule_runs", "bazig_schedules" }) |name| try s.dropTable(name);
}

pub const Queue = struct {
    ptr: *anyopaque,
    type_name: Bytes,
    pub fn of(backend: anytype) Queue {
        return .{ .ptr = backend, .type_name = @typeName(@TypeOf(backend)) };
    }
};

/// Valid for one run.
pub const Context = struct {
    io: Io,
    allocator: Allocator,
    ptr: ?*anyopaque,
    queue: ?Queue,
    task: Bytes,
    occurrence_ms: i64,
    pub fn state(ctx: *Context, comptime T: type) *T {
        return @ptrCast(@alignCast(ctx.ptr.?));
    }
};

pub const Callback = *const fn (*Context) anyerror!void;
pub const Action = union(enum) {
    call: Callback,
    command: []const Bytes,
    job: Callback,

    /// Pushes a fixed payload through Config.queue, which must be a `*Backend`.
    pub fn dispatch(comptime Jobs: type, comptime Backend: type, comptime Job: type, comptime payload: Job.Payload, comptime options: queue.Options) Action {
        return .{ .job = struct {
            fn run(ctx: *Context) !void {
                const q = ctx.queue orelse return error.NoQueue;
                if (!std.mem.eql(u8, q.type_name, @typeName(*Backend))) return error.QueueMismatch;
                try Jobs.dispatch(@as(*Backend, @ptrCast(@alignCast(q.ptr))), Job, payload, options);
            }
        }.run };
    }
};

pub const Missed = union(enum) { skip, run_once, catch_up: u8 };

pub const Task = struct {
    name: Bytes,
    schedule: Schedule,
    action: Action,
    /// Borrowed for the engine's lifetime.
    zone: *const Zone = &Zone.utc,
    dst: Dst = .{},
    missed: Missed = .skip,
    grace_ms: u32 = 60_000,
    deadline_ms: u32 = 60_000,
    overlap: bool = false,
};

pub const Config = struct {
    state: ?*anyopaque = null,
    queue: ?Queue = null,
    commands: ?*const fn (*Context, []const Bytes) anyerror!void = null,
    on_failure: ?*const fn (*Context, anyerror) void = null,
    /// Called after each recorded run, on the engine's thread.
    observe: ?*const fn (TaskLog) void = null,
    execution_bytes: usize = 65536,
    history_ms: u63 = 7 * 86_400_000,
    max_sleep_ms: u32 = 60_000,
};

pub const TaskLog = struct {
    task: Bytes,
    occurrence_ms: i64,
    status: RunStatus,
    error_name: Bytes,
    duration_ms: i64,

    pub fn stderr(record: TaskLog) void {
        var buffer: [512]u8 = undefined;
        var out: Io.Writer = .fixed(&buffer);
        std.json.Stringify.value(record, .{}, &out) catch return;
        std.debug.print("{s}\n", .{out.buffered()});
    }
};

pub const Report = struct { ran: u32 = 0, failed: u32 = 0, missed: u64 = 0, skipped: u32 = 0 };
pub const RunStatus = enum { none, running, ok, failed, timeout, overlap, canceled };

pub const Status = struct {
    cursor_ms: i64 = 0,
    runs: i64 = 0,
    failures: i64 = 0,
    missed: i64 = 0,
    skipped: i64 = 0,
    running: bool = false,
    last_ms: i64 = 0,
    last_status: RunStatus = .none,
    last_duration_ms: i64 = 0,
    error_buf: [96]u8 = undefined,
    error_len: u8 = 0,
    pub fn lastError(s: *const Status) Bytes {
        return s.error_buf[0..s.error_len];
    }
};

const lookback_ms = 31 * 86_400_000;
const lease_margin_ms = 30_000;
const max_tasks = 256;
const max_catch_up = 100;

/// Borrows the connection exclusively, the tasks and the clock. Owns its execution buffer.
pub const Engine = struct {
    conn: db.Conn,
    io: Io,
    clock: services.Clock,
    tasks: []const Task,
    config: Config,
    execution: services.Execution,
    stop_requested: Io.Event = .unset,

    pub fn init(gpa: Allocator, io: Io, conn: db.Conn, clock: services.Clock, tasks: []const Task, config: Config) !Engine {
        if (tasks.len > max_tasks or config.history_ms == 0 or config.max_sleep_ms == 0) return error.InvalidScheduler;
        for (tasks, 0..) |task, i| {
            if (!queue.validName(task.name) or task.deadline_ms == 0) return error.InvalidTask;
            for (tasks[0..i]) |prev| if (std.mem.eql(u8, prev.name, task.name)) return error.DuplicateTask;
            switch (task.missed) {
                .catch_up => |n| if (n == 0 or n > max_catch_up) return error.InvalidTask,
                else => {},
            }
            switch (task.schedule) {
                .every => |e| if (e.ms() == 0) return error.InvalidTask,
                .cron => {},
            }
            switch (task.action) {
                .command => |args| if (args.len == 0 or config.commands == null) return error.InvalidTask,
                .job => if (config.queue == null) return error.InvalidTask,
                .call => {},
            }
        }
        return .{ .conn = conn, .io = io, .clock = clock, .tasks = tasks, .config = config, .execution = try .init(gpa, .{ .execution_bytes = config.execution_bytes }) };
    }

    pub fn deinit(self: *Engine) void {
        self.execution.deinit();
        self.* = undefined;
    }

    pub fn stop(self: *Engine) void {
        self.stop_requested.set(self.io);
    }

    pub fn tick(self: *Engine) !Report {
        var report: Report = .{};
        const now = self.clock.wallMs();
        for (self.tasks) |*task| try self.tickTask(task, now, &report);
        return report;
    }

    fn tickTask(self: *Engine, task: *const Task, now: i64, report: *Report) !void {
        const from = try self.cursor(task, now);
        var recent: [max_catch_up]i64 = undefined;
        const keep: usize = switch (task.missed) {
            .catch_up => |n| n,
            else => 1,
        };
        var count: u64 = 0;
        var at = @max(from, now - lookback_ms);
        while (task.schedule.next(task.zone, task.dst, at)) |o| {
            if (o > now) break;
            recent[count % keep] = o;
            count += 1;
            at = o;
        }
        if (count == 0) return;
        const n: usize = switch (task.missed) {
            .skip => @intFromBool(now - at <= task.grace_ms),
            .run_once => 1,
            .catch_up => @min(count, keep),
        };
        const missed = count - n;
        // Whoever advances the shared cursor owns this window; the run row then claims each occurrence.
        if (try self.exec("UPDATE bazig_schedules SET cursor_ms=?,missed=missed+? WHERE task_name=? AND cursor_ms=?", &.{ .{ .int = at }, .{ .int = @intCast(missed) }, .{ .text = task.name }, .{ .int = from } }) != 1) return;
        report.missed += missed;
        for (0..n) |i| try self.runOccurrence(task, recent[@intCast((count - n + i) % keep)], report);
    }

    fn cursor(self: *Engine, task: *const Task, now: i64) !i64 {
        const fields = "INSERT INTO bazig_schedules (task_name,cursor_ms,running_until,holder_ms,runs,failures,missed,skipped,last_ms,last_status,last_error,last_duration_ms) VALUES (?,?,0,0,0,0,0,0,0,'none','',0)";
        const start: db.Value = .{ .int = now - task.grace_ms };
        _ = switch (self.conn.dialect) {
            .mysql => try self.exec(fields ++ " ON DUPLICATE KEY UPDATE task_name=task_name", &.{ .{ .text = task.name }, start }),
            else => try self.exec(fields ++ " ON CONFLICT(task_name) DO NOTHING", &.{ .{ .text = task.name }, start }),
        };
        var rows = try self.conn.query(statement(self.conn, "SELECT cursor_ms FROM bazig_schedules WHERE task_name=?"), &.{.{ .text = task.name }});
        defer rows.deinit();
        if (!try rows.next()) return error.MissingSchedule;
        return rows.int(0);
    }

    fn runOccurrence(self: *Engine, task: *const Task, occurrence: i64, report: *Report) !void {
        const name: db.Value = .{ .text = task.name };
        const at: db.Value = .{ .int = occurrence };
        const insert = "INSERT INTO bazig_schedule_runs (task_name,occurrence_ms,status,started_ms,finished_ms,duration_ms,error_code) VALUES (?,?,'running',?,0,0,'')";
        const claimed = switch (self.conn.dialect) {
            .mysql => try self.exec(insert ++ " ON DUPLICATE KEY UPDATE id=id", &.{ name, at, .{ .int = self.clock.wallMs() } }),
            else => try self.exec(insert ++ " ON CONFLICT DO NOTHING", &.{ name, at, .{ .int = self.clock.wallMs() } }),
        };
        if (claimed != 1) {
            report.skipped += 1;
            return;
        }
        if (!task.overlap) {
            const lease: db.Value = .{ .int = @as(i64, task.deadline_ms) + lease_margin_ms };
            const held = switch (self.conn.dialect) {
                inline else => |d| try self.exec("UPDATE bazig_schedules SET running_until=" ++ dbNow(d) ++ "+?,holder_ms=? WHERE task_name=? AND running_until<=" ++ dbNow(d), &.{ lease, at, name }),
            };
            if (held != 1) {
                report.skipped += 1;
                try self.finish(task, occurrence, .overlap, "", 0, false);
                return;
            }
        }
        const start = self.clock.monotonicMs();
        var ctx = Context{ .io = self.io, .allocator = undefined, .ptr = self.config.state, .queue = self.config.queue, .task = task.name, .occurrence_ms = occurrence };
        const result = self.invoke(task, &ctx);
        const duration = self.clock.monotonicMs() - start;
        const outcome: RunStatus = if (result) .ok else |err| switch (err) {
            error.Timeout => .timeout,
            error.Canceled => .canceled,
            else => .failed,
        };
        const code = if (result) "" else |err| @errorName(err);
        try self.finish(task, occurrence, outcome, code, duration, !task.overlap);
        if (self.config.observe) |observe| observe(.{ .task = task.name, .occurrence_ms = occurrence, .status = outcome, .error_name = code, .duration_ms = duration });
        report.ran += 1;
        if (outcome == .ok) return;
        report.failed += 1;
        if (outcome == .canceled) return error.Canceled;
        if (self.config.on_failure) |hook| hook(&ctx, if (result) unreachable else |err| err);
    }

    fn invoke(self: *Engine, task: *const Task, ctx: *Context) !void {
        self.execution.reset();
        ctx.allocator = self.execution.allocator();
        var done: Io.Event = .unset;
        var future = try self.io.concurrent(call, .{ ctx, task.action, self.config.commands, &done });
        done.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(task.deadline_ms) } }) catch |err| {
            _ = future.cancel(self.io) catch {};
            return err;
        };
        return future.await(self.io);
    }

    fn call(ctx: *Context, action: Action, commands: ?*const fn (*Context, []const Bytes) anyerror!void, done: *Io.Event) anyerror!void {
        defer done.set(ctx.io);
        try ctx.io.checkCancel();
        switch (action) {
            .call, .job => |f| try f(ctx),
            .command => |args| try commands.?(ctx, args),
        }
    }

    fn finish(self: *Engine, task: *const Task, occurrence: i64, outcome: RunStatus, code: Bytes, duration: i64, held: bool) !void {
        const name: db.Value = .{ .text = task.name };
        const at: db.Value = .{ .int = occurrence };
        const now = self.clock.wallMs();
        const error_code: db.Value = .{ .text = code[0..@min(code.len, 96)] };
        const state: db.Value = .{ .text = @tagName(outcome) };
        _ = try self.exec("UPDATE bazig_schedule_runs SET status=?,finished_ms=?,duration_ms=?,error_code=? WHERE task_name=? AND occurrence_ms=?", &.{ state, .{ .int = now }, .{ .int = duration }, error_code, name, at });
        if (outcome == .overlap) {
            _ = try self.exec("UPDATE bazig_schedules SET skipped=skipped+1 WHERE task_name=?", &.{name});
        } else {
            const stats = "UPDATE bazig_schedules SET runs=runs+1,failures=failures+?,last_ms=?,last_status=?,last_error=?,last_duration_ms=?";
            const values = [_]db.Value{ .{ .int = @intFromBool(outcome != .ok) }, at, state, error_code, .{ .int = duration }, name, at };
            _ = if (held)
                try self.exec(stats ++ ",running_until=CASE WHEN holder_ms=? THEN 0 ELSE running_until END WHERE task_name=?", &.{ values[0], values[1], values[2], values[3], values[4], at, name })
            else
                try self.exec(stats ++ " WHERE task_name=?", values[0..6]);
        }
        _ = try self.exec("DELETE FROM bazig_schedule_runs WHERE task_name=? AND occurrence_ms<?", &.{ name, .{ .int = now - @as(i64, self.config.history_ms) } });
    }

    pub const Run = struct { max_time_ms: ?u63 = null };

    /// Sleeps until the next occurrence, at most max_sleep_ms, until stop() or max_time_ms.
    pub fn run(self: *Engine, opt: Run) !void {
        const start = self.clock.monotonicMs();
        while (!self.stop_requested.isSet()) {
            _ = try self.tick();
            const now = self.clock.wallMs();
            var wait: i64 = self.config.max_sleep_ms;
            for (self.tasks) |*task| if (task.schedule.next(task.zone, task.dst, now)) |o| {
                wait = @min(wait, o - now);
            };
            if (opt.max_time_ms) |max| {
                const left = @as(i64, max) - (self.clock.monotonicMs() - start);
                if (left <= 0) break;
                wait = @min(wait, left);
            }
            self.stop_requested.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@max(wait, 1)) } }) catch |err| switch (err) {
                error.Timeout => continue,
                else => return err,
            };
        }
    }

    pub fn status(self: *Engine, name: Bytes) !?Status {
        const sql = switch (self.conn.dialect) {
            inline else => |d| comptime "SELECT cursor_ms,runs,failures,missed,skipped,CASE WHEN running_until>" ++ dbNow(d) ++ " THEN 1 ELSE 0 END,last_ms,last_status,last_error,last_duration_ms FROM bazig_schedules WHERE task_name=" ++ (if (d == .postgres) "$1" else "?"),
        };
        var rows = try self.conn.query(sql, &.{.{ .text = name }});
        defer rows.deinit();
        if (!try rows.next()) return null;
        var s = Status{ .cursor_ms = try rows.int(0), .runs = try rows.int(1), .failures = try rows.int(2), .missed = try rows.int(3), .skipped = try rows.int(4), .running = try rows.int(5) != 0, .last_ms = try rows.int(6), .last_duration_ms = try rows.int(9) };
        s.last_status = std.meta.stringToEnum(RunStatus, try rows.text(7)) orelse .none;
        const code = try rows.text(8);
        s.error_len = @intCast(@min(code.len, s.error_buf.len));
        @memcpy(s.error_buf[0..s.error_len], code[0..s.error_len]);
        return s;
    }

    pub fn health(self: *Engine, _: Io, detail: *Io.Writer) !services.health.State {
        const now = self.clock.wallMs();
        var state: services.health.State = .ok;
        for (self.tasks) |*task| {
            const s = try self.status(task.name) orelse {
                note(detail, &state, .degraded, task.name, "not started");
                continue;
            };
            const due = task.schedule.next(task.zone, task.dst, s.cursor_ms) orelse std.math.maxInt(i64);
            if (now -| due > @as(i64, task.grace_ms) + self.config.max_sleep_ms) {
                note(detail, &state, .down, task.name, "overdue");
            } else if (s.last_status == .failed or s.last_status == .timeout) {
                note(detail, &state, .degraded, task.name, @tagName(s.last_status));
            }
        }
        return state;
    }

    pub fn command(self: *Engine, args: []const Bytes, out: *Io.Writer) !void {
        if (args.len == 0) return error.UnknownCommand;
        if (std.mem.eql(u8, args[0], "schedule:work")) {
            var opt = Run{};
            for (args[1..]) |arg| {
                if (!std.mem.startsWith(u8, arg, "--max-time=")) return error.InvalidOption;
                opt.max_time_ms = 1000 * @as(u63, std.fmt.parseInt(u32, arg["--max-time=".len..], 10) catch return error.InvalidOption);
            }
            return self.run(opt);
        }
        if (args.len != 1) return error.InvalidOption;
        if (std.mem.eql(u8, args[0], "schedule:run")) {
            const r = try self.tick();
            return out.print("ran={d} failed={d} missed={d} skipped={d}\n", .{ r.ran, r.failed, r.missed, r.skipped });
        }
        const list = std.mem.eql(u8, args[0], "schedule:list");
        if (!list and !std.mem.eql(u8, args[0], "schedule:status")) return error.UnknownCommand;
        const now = self.clock.wallMs();
        for (self.tasks) |*task| {
            try out.print("task={s} ", .{task.name});
            if (list) {
                try out.writeAll("schedule=\"");
                try task.schedule.write(out);
                try out.print("\" zone={s} action={s} next=", .{ task.zone.name, @tagName(task.action) });
                if (task.schedule.next(task.zone, task.dst, now)) |o| try time.writeIso(out, o) else try out.writeAll("none");
                try out.writeAll("\n");
                continue;
            }
            const s = try self.status(task.name) orelse Status{};
            try out.print("runs={d} failures={d} missed={d} skipped={d} running={} last_status={s} last_error={s} last_duration_ms={d} last=", .{ s.runs, s.failures, s.missed, s.skipped, s.running, @tagName(s.last_status), s.lastError(), s.last_duration_ms });
            if (s.last_ms != 0) try time.writeIso(out, s.last_ms) else try out.writeAll("none");
            try out.writeAll("\n");
        }
    }

    fn exec(self: *Engine, comptime sql: Bytes, params: []const db.Value) !usize {
        try self.conn.exec(statement(self.conn, sql), params);
        return self.conn.changes();
    }
};

fn note(detail: *Io.Writer, state: *services.health.State, found: services.health.State, name: Bytes, label: Bytes) void {
    detail.print("{s}{s} {s}", .{ if (state.* == .ok) "" else "; ", name, label }) catch {};
    if (@backingInt(found) > @backingInt(state.*)) state.* = found;
}

fn dbNow(comptime d: db.Dialect) Bytes {
    return switch (d) {
        .sqlite => "CAST(unixepoch('subsec')*1000 AS INTEGER)",
        .postgres => "CAST(EXTRACT(EPOCH FROM clock_timestamp())*1000 AS BIGINT)",
        .mysql => "CAST(UNIX_TIMESTAMP(CURRENT_TIMESTAMP(3))*1000 AS SIGNED)",
    };
}

fn statement(conn: db.Conn, comptime sql: Bytes) Bytes {
    if (conn.dialect != .postgres) return sql;
    return comptime blk: {
        @setEvalBranchQuota(20000);
        var result: Bytes = "";
        var start: usize = 0;
        var index: usize = 1;
        for (sql, 0..) |ch, n| {
            if (ch != '?') continue;
            result = result ++ sql[start..n] ++ std.fmt.comptimePrint("${d}", .{index});
            start = n + 1;
            index += 1;
        }
        break :blk result ++ sql[start..];
    };
}

test {
    _ = time;
    _ = cron;
}
