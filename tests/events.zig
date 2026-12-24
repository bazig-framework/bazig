const std = @import("std");
const t = std.testing;
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const events = @import("bazig_events");
const queue = @import("bazig_queue");
const services = @import("bazig_services");
const Event = struct { title: []const u8 };
const Bus = events.Bus(Event);
const Recorder = struct {
    buf: [16]u8 = undefined,
    n: usize = 0,
    errors: usize = 0,

    pub fn handle(r: *Recorder, event: Event) !void {
        r.buf[r.n] = event.title[0];
        r.n += 1;
        if (event.title[0] == '!') return error.Expected;
    }
    pub fn report(ptr: *anyopaque, err: anyerror) void {
        const r: *Recorder = @ptrCast(@alignCast(ptr));
        if (err == error.Expected) r.errors += 1;
    }
};
test "synchronous order, best effort and propagation" {
    var r = Recorder{};
    const bus = Bus{ .listeners = &.{
        .sync(&r, .{ .best_effort = Recorder.report }),
        .sync(&r, .{}),
        .sync(&r, .{}),
    } };
    try t.expectError(error.Expected, bus.emit(.{ .title = "!" }, null));
    try t.expectEqualStrings("!!", r.buf[0..r.n]);
    try t.expectEqual(1, r.errors);
}

fn nested(gpa: std.mem.Allocator) !void {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var tx = try events.Transaction.begin(raw.db(), gpa, .{ .max_callbacks = 3, .max_bytes = 256 });
    defer tx.deinit();
    var r = Recorder{};
    const bus = Bus{ .listeners = &.{.sync(&r, .{ .after_commit = true })} };
    var title = "a".*;
    try bus.emit(.{ .title = &title }, &tx);
    title[0] = 'x';
    try tx.nest();
    try bus.emit(.{ .title = "b" }, &tx);
    try tx.rollbackNested();
    try tx.nest();
    try bus.emit(.{ .title = "!" }, &tx);
    try tx.releaseNested();
    try bus.emit(.{ .title = "c" }, &tx);
    try t.expectError(error.CallbackLimit, bus.emit(.{ .title = "d" }, &tx));
    try t.expectEqual(0, r.n);
    const outcome = try tx.commit();
    try t.expect(!raw.db().inTransaction());
    try t.expectEqualStrings("a!c", r.buf[0..r.n]);
    try t.expectEqual(1, outcome.failures);
    try t.expectEqual(error.Expected, outcome.first_error.?);
}
test "nested rollback, lifetime and explicit post-commit errors" {
    try nested(t.allocator);
}

const Job = struct {
    pub const id = "published";
    pub const version = 1;
    pub const Payload = Event;
    pub fn handle(ctx: *queue.Context, event: Event) !void {
        try ctx.state(Recorder).handle(event);
    }
};
const Jobs = queue.Registry(.{Job});

fn exercise(conn: db.Conn) !void {
    var out: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try db.migrate(conn, t.allocator, &.{queue.Sql.schema}, .up, &w);
    var clock = services.FakeClock.init(1000);
    var q = queue.Sql{ .gpa = t.allocator, .io = t.io, .clock = clock.clock(), .conn = conn };
    var outside = try events.Outbox.init(q, "mail");
    var r = Recorder{};
    const bus = Bus{ .listeners = &.{
        .queued(Jobs, Job, &q, .{ .queue = "listeners" }),
        .queued(Jobs, Job, &outside, .{}),
        .sync(&r, .{ .after_commit = true }),
    } };
    for ([_]bool{ false, true }) |commit| {
        var tx = try events.Transaction.begin(conn, t.allocator, .{});
        defer tx.deinit();
        try bus.emitCorrelated(.{ .title = "first" }, &tx, "req-42");
        if (commit) {
            _ = try tx.commit();
        } else try tx.rollback();
        try t.expectEqual(@as(usize, @intFromBool(commit)), r.n);
        try t.expectEqual(r.n, try q.pending("listeners"));
        try t.expectEqual(r.n, try outside.backlog());
    }
    var fake = queue.Fake.init(t.allocator, 4, 2048);
    defer fake.deinit();
    fake.failure = error.Unavailable;
    try t.expectError(error.Unavailable, outside.relay(&fake, .{ .queue = "target" }, 1000));
    try t.expectEqual(1, try outside.backlog());
    try clock.advance(2000);
    fake.failure = null;
    try t.expect(try outside.relay(&fake, .{ .queue = "target" }, 1000));
    try t.expectEqual(1, fake.count(Job, "target"));
    try t.expectEqual(0, try outside.backlog());
    try t.expectEqualStrings("req-42", fake.items.items[0].options.correlation_id);
    var lease = (try q.reserve("listeners", 1000)).?;
    defer lease.deinit();
    try t.expectEqualStrings("req-42", lease.correlationId());
    try t.expectError(error.InvalidCorrelation, bus.emitCorrelated(.{ .title = "x" }, null, "bad id"));
}
test "transactional listeners and outbox on SQLite" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try exercise(raw.db());
}
test "transactional listeners and outbox on PostgreSQL" {
    try @import("live_db.zig").run(.postgres, "events", exercise);
}
test "transactional listeners and outbox on MySQL" {
    try @import("live_db.zig").run(.mysql, "events", exercise);
}

fn postOom(gpa: std.mem.Allocator) !void {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var r = Recorder{};
    const bus = Bus{ .listeners = &.{.sync(&r, .{ .after_commit = true })} };
    var tx = try events.Transaction.begin(raw.db(), gpa, .{});
    defer tx.deinit();
    try bus.emit(.{ .title = "ok" }, &tx);
    const result = try tx.commit();
    if (result.first_error) |err| return err;
    try t.expectEqual(1, r.n);
}
test "callback OOM cleans up before and after commit" {
    try t.checkAllAllocationFailures(t.allocator, postOom, .{});
}

test "non-transactional listeners require an outbox in a transaction" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var tx = try events.Transaction.begin(raw.db(), t.allocator, .{});
    defer tx.deinit();
    var fake = queue.Fake.init(t.allocator, 1, 2048);
    defer fake.deinit();
    const bus = Bus{ .listeners = &.{.queued(Jobs, Job, &fake, .{})} };
    try t.expectError(error.NonTransactionalListener, bus.emit(.{ .title = "no" }, &tx));
    try tx.nest();
    try t.expectError(error.OpenSavepoint, tx.commit());
    try tx.rollback();
    try t.expectEqual(0, fake.count(Job, "default"));
}

fn titled(title: []const u8, e: Event) bool {
    return std.mem.eql(u8, e.title, title);
}

test "fake listener records emitted events for assertions" {
    var fake = events.Fake(Event).init(t.allocator, 2);
    defer fake.deinit();
    const bus = Bus{ .listeners = &.{fake.listener(.{})} };
    try fake.expectNotEmitted();
    var title = "first".*;
    try bus.emit(.{ .title = &title }, null);
    title[0] = 'X';
    try bus.emit(.{ .title = "second" }, null);
    try fake.expectEmitted(2);
    try t.expectEqual(1, try fake.countWhere("first", titled));
    try t.expectError(error.TooManyEvents, bus.emit(.{ .title = "third" }, null));
}

const bazig = @import("bazig");

const Feed = struct {
    streams: [2]bazig.sse.Stream = undefined,
    len: std.atomic.Value(usize) = .init(0),

    fn subscribe(ctx: *bazig.Context) !void {
        const feed = try ctx.service(Feed);
        const stream = try ctx.sse() orelse return;
        feed.streams[feed.len.load(.acquire)] = stream;
        _ = feed.len.fetchAdd(1, .release);
    }

    pub fn handle(feed: *Feed, event: Event) !void {
        for (feed.streams[0..feed.len.load(.acquire)]) |stream| try stream.send(.{ .event = "title", .data = event.title });
    }
};

test "event listeners fan out to SSE streams" {
    var feed: Feed = .{};
    var app = try bazig.Application.init(t.allocator, .{ .address = .{ .ip4 = .loopback(0) }, .workers = 1 });
    defer app.deinit();
    try app.sse("/events", "events", .{ .max_streams = 2 }, Feed.subscribe);
    try app.provide(&feed);
    app.finalize();
    const server = try bazig.Server.start(&app, t.io);
    defer server.deinit();
    var clients: [2]std.Io.net.Stream = undefined;
    var bufs: [2][512]u8 = undefined;
    var readers: [2]std.Io.net.Stream.Reader = undefined;
    for (&clients, &bufs, &readers) |*c, *buf, *r| {
        c.* = try server.address().connect(t.io, .{ .mode = .stream });
        var out_buf: [128]u8 = undefined;
        var out = c.writer(t.io, &out_buf);
        try out.interface.writeAll("GET /events HTTP/1.1\r\nHost: t\r\n\r\n");
        try out.interface.flush();
        r.* = c.reader(t.io, buf);
        while (!std.mem.eql(u8, try r.interface.takeDelimiterInclusive('\n'), "\r\n")) {}
    }
    defer for (clients) |c| c.close(t.io);
    for (0..500) |_| {
        if (feed.len.load(.acquire) == 2) break;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    } else return error.Timeout;
    const bus = Bus{ .listeners = &.{.sync(&feed, .{})} };
    try bus.emit(.{ .title = "hello" }, null);
    for (&readers) |*r| {
        try t.expectEqualStrings("event: title\n", try r.interface.takeDelimiterInclusive('\n'));
        try t.expectEqualStrings("data: hello\n", try r.interface.takeDelimiterInclusive('\n'));
    }
}
