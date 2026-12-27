const std = @import("std");
const t = std.testing;
const queue = @import("bazig_queue");
const services = @import("bazig_services");
const db = @import("bazig_db");

const Publish = struct {
    pub const id = "article.publish";
    pub const version = 2;
    pub const Payload = struct { title: []const u8, author: u64 };
    pub fn handle(ctx: *queue.Context, article: Payload) !void {
        const state = ctx.state(State);
        try t.expectEqualStrings("draft", article.title);
        state.author = article.author;
    }
    pub fn after(ctx: *queue.Context) !void {
        ctx.state(State).done = true;
    }
};
const State = struct { author: u64 = 0, done: bool = false };
const Jobs = queue.Registry(.{Publish});
const payload = Publish.Payload{ .title = "draft", .author = 4 };

fn lifecycle(a: std.mem.Allocator) !void {
    var state = State{};
    var ctx = queue.Context{ .io = t.io, .allocator = a, .ptr = &state };
    try Jobs.sync(&ctx, Publish, payload);
    try t.expectEqual(4, state.author);
    try t.expect(state.done);
    state = .{};
    var fake = queue.Fake.init(a, 2, 512);
    defer fake.deinit();
    var title = "draft".*;
    try Jobs.dispatch(&fake, Publish, .{ .title = &title, .author = 42 }, .{ .queue = "media", .delay_ms = 100 });
    title[0] = 'x';
    try t.expectEqual(1, fake.count(Publish, "media"));
    try t.expectEqual(0, fake.count(Publish, "default"));
    const msg = fake.items.items[0].message;
    try Jobs.run(&ctx, msg);
    try t.expectEqual(42, state.author);
    var bad = msg;
    bad.version = 1;
    try t.expectError(error.UnknownVersion, Jobs.run(&ctx, bad));
    bad.id = "other";
    try t.expectError(error.UnknownJob, Jobs.run(&ctx, bad));
}

test "typed sync and fake jobs, copied bytes, hooks, stable ids and allocation cleanup" {
    try t.checkAllAllocationFailures(t.allocator, lifecycle, .{});
}

test "fake queue enforces limits and injects failures" {
    var fake = queue.Fake.init(t.allocator, 1, 128);
    defer fake.deinit();
    fake.failure = error.Unavailable;
    try t.expectError(error.Unavailable, Jobs.dispatch(&fake, Publish, payload, .{}));
    fake.failure = null;
    try Jobs.dispatch(&fake, Publish, payload, .{});
    try t.expectError(error.QueueFull, Jobs.dispatch(&fake, Publish, payload, .{}));
    try t.expectError(error.InvalidQueue, Jobs.dispatch(&fake, Publish, payload, .{ .queue = "" }));
}

fn exercise(conn: db.Conn) !void {
    var out: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try db.migrate(conn, t.allocator, &.{ queue.Sql.schema, queue.workers.schema, queue.Flow.schema }, .up, &w);
    var clock = services.FakeClock.init(10000);
    var q = queue.Sql{ .conn = conn, .gpa = t.allocator, .io = t.io, .clock = clock.clock() };
    const opts = queue.Options{ .queue = "media", .delay_ms = 10, .unique = .{ .key = "article-1", .ttl_ms = 50 } };
    {
        var tx = try conn.begin();
        defer tx.deinit();
        try Jobs.dispatch(&q, Publish, payload, opts);
        try tx.rollback();
    }
    try t.expectEqual(0, try q.pending("media"));
    {
        var tx = try conn.begin();
        defer tx.deinit();
        try Jobs.dispatch(&q, Publish, payload, opts);
        try t.expectError(error.Duplicate, Jobs.dispatch(&q, Publish, payload, opts));
        try tx.commit();
    }
    try t.expectEqual(1, try q.pending("media"));
    try t.expect(try q.reserve("media", 10) == null);
    try clock.advance(10);
    var first = try q.reserve("media", 10) orelse return error.Missing;
    defer first.deinit();
    try t.expectEqual(1, first.attempt);
    try t.expect(try q.reserve("media", 10) == null);
    try clock.advance(10);
    var second = try q.reserve("media", 10) orelse return error.Missing;
    defer second.deinit();
    try t.expectEqual(2, second.attempt);
    try t.expectError(error.LostLease, q.ack(&first));
    var state = State{};
    var ctx = queue.Context{ .io = t.io, .allocator = t.allocator, .ptr = &state };
    try Jobs.run(&ctx, second.message);
    try t.expect(state.done);
    try q.fail(&second, .retry, "Transient");
    try t.expect(try q.reserve("media", 10) == null);
    try clock.advance(10000);
    var last = try q.reserve("media", 10) orelse return error.Missing;
    defer last.deinit();
    try t.expectEqual(3, last.attempt);
    try q.fail(&last, .retry, "Spent");
    try t.expectEqual(1, try q.failed("media"));
    try t.expectEqual(0, try q.pending("media"));
    try q.retry(last.id);
    var again = try q.reserve("media", 10) orelse return error.Missing;
    defer again.deinit();
    try t.expectEqual(1, again.attempt);
    try q.ack(&again);
    try t.expectError(error.LostLease, q.ack(&again));
    try Jobs.dispatch(&q, Publish, payload, opts);
    try t.expectEqual(1, try q.pending("media"));
    try q.push(.{ .id = "article.publish", .version = 99, .bytes = "{}" }, .{});
    var unknown = try q.reserve("default", 100) orelse return error.Missing;
    defer unknown.deinit();
    try t.expectError(error.UnknownVersion, Jobs.run(&ctx, unknown.message));
    try q.fail(&unknown, .quarantine, "UnknownVersion");
    try t.expectEqual(1, try q.failed("default"));
    try q.forget(unknown.id);
    try t.expectEqual(0, try q.failed("default"));
    try t.expectError(error.TransactionRequired, q.beginEffect("publish:1"));
    for (0..3) |i| {
        var tx = try conn.begin();
        defer tx.deinit();
        const apply = try q.beginEffect("publish:1");
        try t.expectEqual(i != 2, apply);
        if (i == 0) try tx.rollback() else try tx.commit();
    }
    try Jobs.dispatch(&q, Publish, payload, .{ .max_attempts = 1 });
    var abandoned = try q.reserve("default", 10) orelse return error.Missing;
    defer abandoned.deinit();
    try clock.advance(10);
    try t.expect(try q.reserve("default", 10) == null);
    var info = try q.inspect(abandoned.id);
    defer info.deinit();
    try t.expectEqualStrings("LeaseExpired", info.code);
    try t.expectEqual(1, try q.retryAll("default"));
    var doomed = try q.reserve("default", 10) orelse return error.Missing;
    defer doomed.deinit();
    try q.fail(&doomed, .permanent, "details should never appear");
    var redacted = try q.inspect(doomed.id);
    defer redacted.deinit();
    try t.expectEqualStrings("JobFailed", redacted.code);
    try t.expectEqual(0, try q.prune(clock.clock().wallMs()));
    try clock.advance(100);
    try t.expectEqual(1, try q.prune(clock.clock().wallMs()));
    try t.expectEqual(0, try q.failed("default"));
    var record = Record{};
    var worker = try TaskWorker.init(q, &record, .{ .name = "test" });
    defer worker.deinit();
    try Tasks.dispatch(&q, Task, .{ .mode = .ok }, .{});
    try worker.command(&.{ "queue:work", "--once" }, &w);
    try worker.command(&.{"queue:restart"}, &w);
    try worker.command(&.{"queue:status"}, &w);
    try t.expect(std.mem.find(u8, w.buffered(), "completed=1") != null);
    try t.expectEqual(1, record.n);
    try t.expectError(error.InvalidOption, worker.command(&.{ "queue:work", "--unknown" }, &w));
    worker.stop();
    try worker.run(.{});
    try t.expect(!(try queue.workers.status(q, "test")).?.running);
    try workflows(q, &clock);
}

test "portable queue on SQLite" {
    const sqlite = @import("bazig_sqlite");
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try exercise(raw.db());
}
test "portable queue on PostgreSQL" {
    try @import("live_db.zig").run(.postgres, "queue", exercise);
}
test "portable queue on MySQL" {
    try @import("live_db.zig").run(.mysql, "queue", exercise);
}

test "custom codec and optional metadata preserve payload ownership" {
    const Binary = struct {
        pub const id = "binary";
        pub const version = 1;
        pub const Payload = struct { code: [2]u8, note: ?[]const u8 = null };
        pub const Codec = struct {
            pub fn encode(a: std.mem.Allocator, v: Payload) ![]u8 {
                return a.dupe(u8, &v.code);
            }
            pub fn decode(comptime T: type, _: std.mem.Allocator, b: []const u8) error{WrongSize}!T {
                if (b.len != 2) return error.WrongSize;
                return .{ .code = b[0..2].* };
            }
        };
        pub fn handle(_: *queue.Context, value: Payload) !void {
            try t.expectEqualStrings("ok", &value.code);
        }
    };
    const App = queue.Registry(.{ Publish, Binary });
    var fake = queue.Fake.init(t.allocator, 2, 64);
    defer fake.deinit();
    try App.dispatch(&fake, Binary, .{ .code = "ok".* }, .{});
    var ctx = queue.Context{ .io = t.io, .allocator = t.allocator };
    try App.run(&ctx, fake.items.items[0].message);
    try t.expectError(error.InvalidPayload, App.run(&ctx, .{ .id = Binary.id, .version = 1, .bytes = "x" }));
}

test "competing connections cannot both reserve one eligible job" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(t.allocator, ".zig-cache/tmp/{s}/queue.db", .{tmp.sub_path}, 0);
    defer t.allocator.free(path);
    const sqlite = @import("bazig_sqlite");
    var a = try sqlite.Connection.open(path, .{});
    defer a.close();
    var b = try sqlite.Connection.open(path, .{});
    defer b.close();
    var out: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try db.migrate(a.db(), t.allocator, &.{ queue.Sql.schema, queue.workers.schema }, .up, &w);
    var clock = services.FakeClock.init(10000);
    var q = queue.Sql{ .conn = a.db(), .gpa = t.allocator, .io = t.io, .clock = clock.clock() };
    var other = q;
    other.conn = b.db();
    try Jobs.dispatch(&q, Publish, payload, .{});
    const Worker = struct {
        fn reserve(store: queue.Sql, start: *std.Io.Event) anyerror!bool {
            try start.wait(t.io);
            var lease = try store.reserve("default", 1000) orelse return false;
            defer lease.deinit();
            return true;
        }
    };
    var start: std.Io.Event = .unset;
    var peer = try t.io.concurrent(Worker.reserve, .{ other, &start });
    defer _ = peer.cancel(t.io) catch {};
    start.set(t.io);
    const first = try Worker.reserve(q, &start);
    try t.expect(first != try peer.await(t.io));
    var records = [_]Record{ .{}, .{} };
    var one = try TaskWorker.init(q, &records[0], .{ .name = "one", .queues = &.{.{ .name = "concurrent" }} });
    defer one.deinit();
    var two = try TaskWorker.init(other, &records[1], .{ .name = "two", .queues = &.{.{ .name = "concurrent" }} });
    defer two.deinit();
    for (0..8) |_| try Tasks.dispatch(&q, Task, .{ .mode = .ok }, .{ .queue = "concurrent" });
    try t.expectError(error.SharedConnection, TaskWorker.runAll(&.{ &one, &one }, .{}));
    try TaskWorker.runAll(&.{ &one, &two }, .{ .stop_when_empty = true });
    try t.expectEqual(8, records[0].n + records[1].n);
    try t.expectEqual(0, try q.pending("concurrent"));
}

const Task = struct {
    pub const id = "test.task";
    pub const version = 1;
    pub const Payload = struct { mode: enum { ok, slow, huge, fail } };
    pub fn handle(ctx: *queue.Context, p: Payload) !void {
        const s = ctx.state(Record);
        switch (p.mode) {
            .slow => try ctx.io.sleep(.fromSeconds(2), .awake),
            .huge => _ = try ctx.allocator.alloc(u8, 100000),
            .fail => return error.Failed,
            .ok => {},
        }
        s.order[s.n] = ctx.queue_name[0];
        s.n += 1;
    }
};
const Record = struct { order: [16]u8 = undefined, n: usize = 0 };
const Tasks = queue.Registry(.{Task});
const TaskWorker = queue.Worker(Tasks);

test "weighted worker, timeouts, failed jobs and execution memory isolation" {
    const sqlite = @import("bazig_sqlite");
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var out: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try db.migrate(raw.db(), t.allocator, &.{ queue.Sql.schema, queue.workers.schema }, .up, &w);
    var q = queue.Sql{ .conn = raw.db(), .gpa = t.allocator, .io = t.io, .clock = services.Clock.system(t.io) };
    var state = Record{};
    var worker = try TaskWorker.init(q, &state, .{ .name = "test", .execution_bytes = 8192, .timeout_ms = 100, .lease_ms = 2000, .queues = &.{ .{ .name = "high", .weight = 2 }, .{ .name = "low" } } });
    defer worker.deinit();
    for (0..4) |_| try Tasks.dispatch(&q, Task, .{ .mode = .ok }, .{ .queue = "high" });
    for (0..2) |_| try Tasks.dispatch(&q, Task, .{ .mode = .ok }, .{ .queue = "low" });
    try worker.run(.{ .max_jobs = 6 });
    try t.expectEqualStrings("hhlhhl", state.order[0..state.n]);
    try Tasks.dispatch(&q, Task, .{ .mode = .slow }, .{ .queue = "high", .max_attempts = 1 });
    try Tasks.dispatch(&q, Task, .{ .mode = .huge }, .{ .queue = "high", .max_attempts = 1 });
    try Tasks.dispatch(&q, Task, .{ .mode = .fail }, .{ .queue = "high", .max_attempts = 1 });
    try q.push(.{ .id = "test.task", .version = 55, .bytes = "{}" }, .{ .queue = "high" });
    try Tasks.dispatch(&q, Task, .{ .mode = .ok }, .{ .queue = "high" });
    try worker.run(.{ .stop_when_empty = true });
    try t.expectEqual(4, try q.failed("high"));
    try t.expectEqual(7, worker.stats.completed);
    try t.expectEqual(1, worker.stats.timed_out);
    try t.expectEqual(1, worker.stats.quarantined);
    try t.expectEqual(0, try q.pending("high"));
    try t.expectEqual(7, state.n);
    try queue.workers.restart(q);
    try t.expect((try queue.workers.status(q, "test")).?.completed == 7);
}

test "middleware prevents overlap, throttles errors, resets and skips" {
    var clock = services.FakeClock.init(0);
    var gate = queue.workers.Gate{ .clock = clock.clock(), .limit = 2, .window_ms = 100, .max_failures = 1, .cooldown_ms = 20, .no_overlap = true };
    var ctx = queue.Context{ .io = t.io, .allocator = t.allocator };
    const msg = queue.Message{ .id = "task", .version = 1, .bytes = "{}" };
    const mw = gate.middleware();
    try t.expect(try mw.enter(&ctx, msg));
    try t.expectError(error.Overlap, mw.enter(&ctx, msg));
    mw.leave(&ctx, msg, error.Failed);
    try t.expectError(error.Throttled, mw.enter(&ctx, msg));
    try clock.advance(20);
    try t.expect(try mw.enter(&ctx, msg));
    mw.leave(&ctx, msg, null);
    try t.expectError(error.RateLimited, mw.enter(&ctx, msg));
    try clock.advance(80);
    try t.expect(try mw.enter(&ctx, msg));
    mw.leave(&ctx, msg, null);
    try t.expectEqual(3, gate.accepted);
    try t.expectEqual(1, gate.failed);
}

fn workflows(store: queue.Sql, clock: *services.FakeClock) !void {
    const q = store;
    const tasks = [_]queue.Message{
        .{ .id = Task.id, .version = 1, .bytes = "{\"mode\":\"ok\"}" },
        .{ .id = Task.id, .version = 1, .bytes = "{\"mode\":\"ok\"}" },
    };
    const flow = queue.Flow{ .q = q };
    const chain = try flow.start(.chain, "chain", &tasks, null);
    var one = try q.reserve("chain", 10) orelse return error.Missing;
    defer one.deinit();
    try t.expect(try q.reserve("chain", 10) == null);
    try clock.advance(10);
    var recovered = try store.reserve("chain", 10) orelse return error.Missing;
    defer recovered.deinit();
    try t.expectError(error.LostLease, q.ack(&one));
    try q.ack(&recovered);
    try t.expectEqual(1, (try flow.progress(chain)).completed);
    var next = try q.reserve("chain", 10) orelse return error.Missing;
    defer next.deinit();
    try q.fail(&next, .permanent, "Stopped");
    try t.expectEqual(1, (try flow.progress(chain)).failed);
    const batch = try flow.start(.batch, "batch", &tasks, tasks[0]);
    var state = Record{};
    var worker = try TaskWorker.init(q, &state, .{ .name = "batch", .queues = &.{.{ .name = "batch" }} });
    defer worker.deinit();
    try worker.run(.{ .stop_when_empty = true });
    try t.expectEqual(3, state.n);
    try t.expectEqual(2, (try flow.progress(batch)).completed);
    const canceled = try flow.start(.batch, "batch", &tasks, tasks[0]);
    try flow.cancel(canceled);
    try t.expect((try flow.progress(canceled)).canceled);
    try t.expect(try q.reserve("batch", 10) == null);
    const stopped = try flow.start(.chain, "chain", &tasks, null);
    var bad = try q.reserve("chain", 10) orelse return error.Missing;
    defer bad.deinit();
    try q.fail(&bad, .permanent, "Broken");
    try t.expectEqual(1, (try flow.progress(stopped)).failed);
    try t.expect(try q.reserve("chain", 10) == null);
}

test "middleware unwinds when a later layer skips and restart drains the current job" {
    const sqlite = @import("bazig_sqlite");
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var out: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try db.migrate(raw.db(), t.allocator, &.{ queue.Sql.schema, queue.workers.schema }, .up, &w);
    const clock = services.Clock.system(t.io);
    var q = queue.Sql{ .conn = raw.db(), .gpa = t.allocator, .io = t.io, .clock = clock };
    const Skip = struct {
        store: queue.Sql,
        pub fn enter(self: *@This(), _: *queue.Context, _: queue.Message) !bool {
            try queue.workers.restart(self.store);
            return false;
        }
        pub fn leave(_: *@This(), _: *queue.Context, _: queue.Message, _: ?anyerror) void {
            unreachable;
        }
    };
    var skip = Skip{ .store = q };
    var state = Record{};
    var gate = queue.workers.Gate{ .clock = clock, .no_overlap = true };
    var worker = try TaskWorker.init(q, &state, .{ .name = "skip", .middleware = &.{ gate.middleware(), .init(&skip) } });
    defer worker.deinit();
    try Tasks.dispatch(&q, Task, .{ .mode = .ok }, .{});
    try Tasks.dispatch(&q, Task, .{ .mode = .ok }, .{});
    try worker.run(.{ .stop_when_empty = true });
    try t.expectEqual(0, state.n);
    try t.expectEqual(1, worker.stats.completed);
    try t.expectEqual(1, try q.pending("default"));
    try t.expectEqual(0, gate.active);
}

const Seen = struct {
    var handled: [2][8]u8 = undefined;
    var logged: [2][8]u8 = undefined;
    var outcomes: [2]@FieldType(queue.workers.JobLog, "outcome") = undefined;
    var handled_n: usize = 0;
    var logs: usize = 0;
    fn copy(dst: *[8]u8, src: []const u8) void {
        dst.* = @splat(' ');
        @memcpy(dst[0..src.len], src);
    }
    fn observe(record: queue.workers.JobLog) void {
        copy(&logged[logs], record.correlation_id);
        outcomes[logs] = record.outcome;
        logs += 1;
    }
};

const Traced = struct {
    pub const id = "test.traced";
    pub const version = 1;
    pub const Payload = struct { fail: bool };
    pub fn handle(ctx: *queue.Context, p: Payload) !void {
        Seen.copy(&Seen.handled[Seen.handled_n], ctx.correlation_id);
        Seen.handled_n += 1;
        if (p.fail) return error.Broken;
    }
};
const TracedJobs = queue.Registry(.{Traced});

test "correlation IDs persist with jobs and reach handlers and structured job logs" {
    const sqlite = @import("bazig_sqlite");
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var out: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try db.migrate(raw.db(), t.allocator, &.{ queue.Sql.schema, queue.workers.schema, queue.Flow.schema }, .up, &w);
    var q = queue.Sql{ .conn = raw.db(), .gpa = t.allocator, .io = t.io, .clock = services.Clock.system(t.io) };
    try t.expectError(error.InvalidCorrelation, TracedJobs.dispatch(&q, Traced, .{ .fail = false }, .{ .correlation_id = "a\nb" }));
    try TracedJobs.dispatch(&q, Traced, .{ .fail = false }, .{ .correlation_id = "req-7" });
    try TracedJobs.dispatch(&q, Traced, .{ .fail = true }, .{ .max_attempts = 1 });
    var worker = try queue.Worker(TracedJobs).init(q, null, .{ .name = "traced", .observe = Seen.observe });
    defer worker.deinit();
    try worker.run(.{ .stop_when_empty = true });
    try t.expectEqual(2, Seen.logs);
    try t.expectEqualStrings("req-7   ", &Seen.handled[0]);
    try t.expectEqualStrings("req-7   ", &Seen.logged[0]);
    try t.expectEqualStrings("        ", &Seen.handled[1]);
    try t.expectEqual(.completed, Seen.outcomes[0]);
    try t.expectEqual(.failed, Seen.outcomes[1]);

    var fake = queue.Fake.init(t.allocator, 2, 256);
    defer fake.deinit();
    var id = "req-8".*;
    try TracedJobs.dispatch(&fake, Traced, .{ .fail = false }, .{ .correlation_id = &id, .unique = .{ .key = "k", .ttl_ms = 1 } });
    id[0] = 'X';
    try t.expectEqualStrings("req-8", fake.items.items[0].options.correlation_id);
    try t.expectEqualStrings("k", fake.items.items[0].options.unique.?.key);
}

test "worker health reports missing and silent workers and queue backlog" {
    const sqlite = @import("bazig_sqlite");
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var out: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try db.migrate(raw.db(), t.allocator, &.{ queue.Sql.schema, queue.workers.schema }, .up, &w);
    var clock = services.FakeClock.init(1_000_000);
    var q = queue.Sql{ .conn = raw.db(), .gpa = t.allocator, .io = t.io, .clock = clock.clock() };
    var health = queue.workers.Health{ .q = q, .worker = "test", .stale_ms = 1000, .queues = &.{ "high", "outbox.mail" }, .max_age_ms = 500 };
    const checks = [_]services.health.Check{.of("queue", queue.workers.Health, &health, .{})};
    var outcomes: [1]services.health.Outcome = undefined;

    var report = try services.health.run(t.io, clock.clock(), &checks, &outcomes);
    try t.expectEqual(.down, report.status);
    try t.expectEqualStrings("worker test missing", outcomes[0].detail());

    var state = Record{};
    var worker = try TaskWorker.init(q, &state, .{ .name = "test", .queues = &.{.{ .name = "high" }} });
    defer worker.deinit();
    try worker.run(.{ .stop_when_empty = true });
    report = try services.health.run(t.io, clock.clock(), &checks, &outcomes);
    try t.expectEqual(.ok, report.status);

    try Tasks.dispatch(&q, Task, .{ .mode = .ok }, .{ .queue = "outbox.mail" });
    try clock.advance(600);
    report = try services.health.run(t.io, clock.clock(), &checks, &outcomes);
    try t.expectEqual(.degraded, report.status);
    try t.expectEqualStrings("queue outbox.mail pending=1 oldest_ms=600", outcomes[0].detail());

    try clock.advance(600);
    report = try services.health.run(t.io, clock.clock(), &checks, &outcomes);
    try t.expectEqual(.down, report.status);
    try t.expectEqualStrings("worker test silent 1200ms", outcomes[0].detail());
}

fn byAuthor(author: u64, p: Publish.Payload) bool {
    return p.author == author and std.mem.eql(u8, p.title, "draft");
}

test "fake queue assertions cover counts, absence, destinations and payloads" {
    var fake = queue.Fake.init(t.allocator, 4, 1024);
    defer fake.deinit();
    try fake.expectNotPushed(Publish);
    try Jobs.dispatch(&fake, Publish, payload, .{ .queue = "articles" });
    try Jobs.dispatch(&fake, Publish, .{ .title = "draft", .author = 9 }, .{});
    try fake.expectPushed(Publish, null, 2);
    try fake.expectPushed(Publish, "articles", 1);
    try t.expectEqual(1, try fake.countWhere(Publish, null, @as(u64, 4), byAuthor));
    try t.expectEqual(0, try fake.countWhere(Publish, "default", @as(u64, 4), byAuthor));
    try t.expectError(error.TestExpectedEqual, fake.expectNotPushed(Publish));
}

test "worker throttles mid-run heartbeats and flushes final stats on exit" {
    const sqlite = @import("bazig_sqlite");
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var out: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try db.migrate(raw.db(), t.allocator, &.{ queue.Sql.schema, queue.workers.schema }, .up, &w);
    var clock = services.FakeClock.init(10_000);
    const q = queue.Sql{ .conn = raw.db(), .gpa = t.allocator, .io = t.io, .clock = clock.clock() };
    const Probe = struct {
        store: queue.Sql,
        clock: *services.FakeClock,
        seen: [3]i64 = .{ 0, 0, 0 },
        n: usize = 0,
        pub fn enter(self: *@This(), _: *queue.Context, _: queue.Message) !bool {
            self.seen[self.n] = (try queue.workers.status(self.store, "hb")).?.heartbeat;
            self.n += 1;
            if (self.n == 1) try self.clock.advance(200);
            if (self.n == 2) try self.clock.advance(1000);
            return true;
        }
        pub fn leave(_: *@This(), _: *queue.Context, _: queue.Message, _: ?anyerror) void {}
    };
    var probe = Probe{ .store = q, .clock = &clock };
    var state = Record{};
    var worker = try TaskWorker.init(q, &state, .{ .name = "hb", .middleware = &.{.init(&probe)} });
    defer worker.deinit();
    for (0..3) |_| try Tasks.dispatch(&q, Task, .{ .mode = .ok }, .{});
    try worker.run(.{ .stop_when_empty = true });
    try t.expectEqual(3, probe.n);
    try t.expectEqual(@as(i64, 10_000), probe.seen[0]);
    try t.expectEqual(@as(i64, 10_000), probe.seen[1]);
    try t.expectEqual(@as(i64, 11_200), probe.seen[2]);
    const final = (try queue.workers.status(q, "hb")).?;
    try t.expect(!final.running);
    try t.expectEqual(@as(i64, 3), final.completed);
}

test "storage.images.Job runs photo.process through queue.Registry and invokes on_ready" {
    const storage = @import("bazig_storage");
    const sqlite = @import("bazig_sqlite");

    const PhotoRunner = struct {
        fn run(_: *anyopaque, _: std.mem.Allocator, io: std.Io, req: storage.images.ResizeRequest) anyerror!void {
            var bytes: [30]u8 = @splat(0);
            @memcpy(bytes[0..4], "RIFF");
            std.mem.writeInt(u32, bytes[4..8], 22, .little);
            @memcpy(bytes[8..16], "WEBPVP8X");
            std.mem.writeInt(u32, bytes[16..20], 10, .little);
            const wm = req.width - 1;
            const hm = @max(@as(u32, 1), req.width / 2) - 1;
            bytes[24] = @truncate(wm);
            bytes[25] = @truncate(wm >> 8);
            bytes[26] = @truncate(wm >> 16);
            bytes[27] = @truncate(hm);
            bytes[28] = @truncate(hm >> 8);
            bytes[29] = @truncate(hm >> 16);
            try req.work_dir.writeFile(io, .{ .sub_path = req.output_name, .data = &bytes });
        }
    };
    const PhotoState = struct {
        gpa: std.mem.Allocator,
        disk: storage.Disk,
        work_dir: std.Io.Dir,
        options: storage.images.Options,
        ready_id: i64 = 0,
        variant_count: usize = 0,
    };
    const Hooks = struct {
        fn onReady(ctx: *queue.Context, job: storage.images.ProcessPayload, result: *const storage.images.Result) !void {
            const s = ctx.state(PhotoState);
            s.ready_id = job.id;
            s.variant_count = result.variants.len;
        }
    };
    const ProcessPhoto = storage.images.Job(*queue.Context, PhotoState, Hooks.onReady);
    const PhotoJobs = queue.Registry(.{ProcessPhoto});

    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var log_buf: [512]u8 = undefined;
    var log_w = std.Io.Writer.fixed(&log_buf);
    try db.migrate(raw.db(), t.allocator, &.{ queue.Sql.schema, queue.workers.schema }, .up, &log_w);

    var work = t.tmpDir(.{ .iterate = true });
    defer work.cleanup();
    var fake = storage.Fake.init(t.allocator, 256 * 1024);
    defer fake.deinit();
    // Larger than the worker's default `execution_bytes`, like any real photo.
    var png: [128 * 1024]u8 = @splat(0);
    png[0..16].* = .{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 13, 'I', 'H', 'D', 'R' };
    std.mem.writeInt(u32, png[16..20], 1000, .big);
    std.mem.writeInt(u32, png[20..24], 500, .big);
    try fake.disk().put("raw/7.png", &png);

    var dummy: u8 = 0;
    var state: PhotoState = .{
        .gpa = t.allocator,
        .disk = fake.disk(),
        .work_dir = work.dir,
        .options = .{ .runner = .{ .ptr = &dummy, .runFn = PhotoRunner.run } },
    };
    const q = queue.Sql{ .conn = raw.db(), .gpa = t.allocator, .io = t.io, .clock = services.Clock.system(t.io) };
    try PhotoJobs.dispatch(&q, ProcessPhoto, .{
        .id = 7,
        .source_key = "raw/7.png",
        .output_prefix = "photos/7",
        .widths = &.{ 400, 800 },
    }, .{});

    var worker = try queue.Worker(PhotoJobs).init(q, &state, .{ .name = "photos" });
    defer worker.deinit();
    try worker.run(.{ .stop_when_empty = true });

    try t.expectEqual(@as(i64, 7), state.ready_id);
    try t.expectEqual(2, state.variant_count);
    try fake.expectExists("photos/7/w400.webp");
    try fake.expectExists("photos/7/w800.webp");
}
