const std = @import("std");
const b = @import("bazig");
const t = std.testing;
const io = t.io;
const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };

fn startAndStop(gpa: std.mem.Allocator, connections: u32) !void {
    var app = try b.Application.init(gpa, .{ .address = loopback, .workers = 2, .epoll_connections = connections });
    defer app.deinit();
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    try t.expect(server.address().getPort() != 0);
}

test "server cleans up every partial startup and cancels idle accept tasks" {
    try t.checkAllAllocationFailures(t.allocator, startAndStop, .{@as(u32, 0)});
    if (@import("builtin").os.tag == .linux) try t.checkAllAllocationFailures(t.allocator, startAndStop, .{@as(u32, 5)});
}

fn hello(ctx: *b.Context) !void {
    try ctx.text("hello");
}

fn send(client: std.Io.net.Stream, data: []const u8) !void {
    var buf: [512]u8 = undefined;
    var out = client.writer(io, &buf);
    try out.interface.writeAll(data);
    try out.interface.flush();
}

test "epoll keeps fragmented heads and idle sockets off the worker" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .epoll_connections = 3, .header_ms = 2000 });
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const first = try server.address().connect(io, .{ .mode = .stream });
    defer first.close(io);
    try send(first, "GET / HTTP/1.1\r\nHost: t\r\n\r\nGET / HTTP/1.1\r\nHos");
    var buf: [1024]u8 = undefined;
    var in = first.reader(io, &buf);
    while (!std.mem.eql(u8, try in.interface.takeDelimiterInclusive('\n'), "\r\n")) {}
    try t.expectEqualStrings("hello", try in.interface.take(5));
    const second = try server.address().connect(io, .{ .mode = .stream });
    defer second.close(io);
    try send(second, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try expectHello(second);
    try send(first, "t: t\r\nConnection: close\r\n\r\n");
    const last = try in.interface.allocRemaining(t.allocator, .limited(1024));
    defer t.allocator.free(last);
    try t.expect(std.mem.endsWith(u8, last, "hello"));
}

test "epoll lets another client finish before the last chunk arrives" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .epoll_connections = 2, .request_ms = 1500 });
    defer app.deinit();
    try app.get("/", hello);
    try app.route(.POST, "/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const slow = try server.address().connect(io, .{ .mode = .stream });
    defer slow.close(io);
    try send(slow, "POST / HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\na");
    try io.sleep(.fromMilliseconds(25), .awake);
    const fast = try server.address().connect(io, .{ .mode = .stream });
    defer fast.close(io);
    try send(fast, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try expectHello(fast);
    try send(slow, "b\r\n0\r\n\r\n");
    try expectHello(slow);
}

fn expectHello(client: std.Io.net.Stream) !void {
    var buf: [1024]u8 = undefined;
    var in = client.reader(io, &buf);
    const data = try in.interface.allocRemaining(t.allocator, .limited(1024));
    defer t.allocator.free(data);
    try t.expect(std.mem.endsWith(u8, data, "hello"));
}

test "epoll reclaims stalled bodies and resumes the worker after handler cancellation" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const Slow = struct {
        fn handle(ctx: *b.Context) !void {
            try ctx.io.sleep(.fromSeconds(10), .awake);
            try ctx.text("late");
        }
    };
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .epoll_connections = 2, .request_ms = 100 });
    defer app.deinit();
    try app.get("/", hello);
    try app.route(.POST, "/", hello);
    try app.get("/slow", Slow.handle);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    for ([_][]const u8{
        "POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 4\r\n\r\na",
        "GET /slow HTTP/1.1\r\nHost: t\r\n\r\n",
    }) |request| {
        const stalled = try server.address().connect(io, .{ .mode = .stream });
        defer stalled.close(io);
        try send(stalled, request);
        try closesWithin(stalled, 2000);
        const next = try server.address().connect(io, .{ .mode = .stream });
        defer next.close(io);
        try send(next, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
        try expectHello(next);
    }
}

test "loopback serves two HTTP requests on a connection and closes on request" {
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .request_ms = 2000 });
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const client = try server.address().connect(io, .{ .mode = .stream });
    defer client.close(io);
    try send(client, "GET / HTTP/1.1\r\nHost: test\r\n\r\nGET / HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n");
    var buf: [1024]u8 = undefined;
    var in = client.reader(io, &buf);
    const data = try in.interface.allocRemaining(t.allocator, .limited(2048));
    defer t.allocator.free(data);
    try t.expect(std.mem.findPosLinear(u8, data, 0, "helloHTTP/1.1 200 OK") != null);
    try t.expect(std.mem.endsWith(u8, data, "hello"));
}

test "a single worker reclaims an idle connection and serves queued work" {
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .header_ms = 200 });
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const idle = try server.address().connect(io, .{ .mode = .stream });
    defer idle.close(io);
    try send(idle, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    var buf: [1024]u8 = undefined;
    var first = idle.reader(io, &buf);
    _ = try first.interface.takeDelimiterInclusive('\n');
    const queued = try server.address().connect(io, .{ .mode = .stream });
    defer queued.close(io);
    try send(queued, "GET / HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n");
    var second = queued.reader(io, &buf);
    const data = try second.interface.allocRemaining(t.allocator, .limited(2048));
    defer t.allocator.free(data);
    try t.expect(std.mem.endsWith(u8, data, "hello"));
}

fn closesWithin(client: std.Io.net.Stream, ms: i64) !void {
    const start = std.Io.Clock.awake.now(io);
    var buf: [1024]u8 = undefined;
    var in = client.reader(io, &buf);
    const data = in.interface.allocRemaining(t.allocator, .limited(2048)) catch |err| switch (err) {
        error.ReadFailed => &.{},
        else => return err,
    };
    defer t.allocator.free(data);
    try t.expect(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < ms);
}

test "header_ms closes a partial request head long before request_ms" {
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .header_ms = 100, .request_ms = 10_000 });
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const client = try server.address().connect(io, .{ .mode = .stream });
    defer client.close(io);
    try send(client, "GET / HTTP/1.1\r\nHost: t\r\n");
    try closesWithin(client, 3000);
}

test "header_ms closes an idle kept-alive connection long before request_ms" {
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 2, .header_ms = 100, .request_ms = 10_000 });
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const client = try server.address().connect(io, .{ .mode = .stream });
    defer client.close(io);
    try send(client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    try closesWithin(client, 3000);
}

test "a shorter request_ms interrupts the header wait for a stalled body" {
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .header_ms = 10_000, .request_ms = 100 });
    defer app.deinit();
    try app.route(.POST, "/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const client = try server.address().connect(io, .{ .mode = .stream });
    defer client.close(io);
    try send(client, "POST / HTTP/1.1\r\nHost: t\r\n");
    try io.sleep(.fromMilliseconds(50), .awake);
    try send(client, "Content-Length: 5\r\n\r\na");
    try closesWithin(client, 3000);
}

test "request_ms restarts when the request head arrives after idle time" {
    const Slow = struct {
        fn handler(ctx: *b.Context) !void {
            try ctx.io.sleep(.fromMilliseconds(600), .awake);
            try ctx.text("slow");
        }
    };
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 2, .header_ms = 1000, .request_ms = 1000 });
    defer app.deinit();
    try app.get("/", hello);
    try app.get("/slow", Slow.handler);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const client = try server.address().connect(io, .{ .mode = .stream });
    defer client.close(io);
    try send(client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    var buf: [1024]u8 = undefined;
    var in = client.reader(io, &buf);
    _ = try in.interface.takeDelimiterInclusive('\n');
    try io.sleep(.fromMilliseconds(700), .awake);
    try send(client, "GET /slow HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    const data = try in.interface.allocRemaining(t.allocator, .limited(2048));
    defer t.allocator.free(data);
    try t.expect(std.mem.endsWith(u8, data, "slow"));
}

test "stop drains the admitted response and declines pipelined work" {
    // The reply is held back while pipelined bytes wait, and a stop could lose it now and then.
    for (0..100) |_| try stopWhilePipelining();
}

fn stopWhilePipelining() !void {
    const Slow = struct {
        var started: std.Io.Event = .unset;
        var release: std.Io.Event = .unset;
        fn handler(ctx: *b.Context) !void {
            started.set(io);
            try release.wait(io);
            try ctx.text("finished");
        }
    };
    Slow.started = .unset;
    Slow.release = .unset;
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 2, .drain_ms = 500 });
    defer app.deinit();
    try app.get("/", Slow.handler);
    app.finalize();
    const server = try b.Server.start(&app, io);
    var running = true;
    defer if (running) server.deinit();
    const client = try server.address().connect(io, .{ .mode = .stream });
    defer client.close(io);
    try send(client, "GET / HTTP/1.1\r\nHost: test\r\n\r\nGET / HTTP/1.1\r\nHost: test\r\n\r\n");
    try Slow.started.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    server.stop();
    Slow.release.set(io);
    server.deinit();
    running = false;
    var buf: [1024]u8 = undefined;
    var in = client.reader(io, &buf);
    const data = try in.interface.allocRemaining(t.allocator, .limited(2048));
    defer t.allocator.free(data);
    try t.expect(std.mem.endsWith(u8, data, "finished"));
    try t.expect(std.mem.findPosLinear(u8, data, 0, "finishedHTTP") == null);
    try t.expect(std.mem.findPosLinear(u8, data, 0, "connection: close") != null);
}

test "stop refuses new connections while the admitted response drains" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Slow = struct {
        var started: std.Io.Event = .unset;
        var release: std.Io.Event = .unset;
        fn handler(ctx: *b.Context) !void {
            started.set(io);
            try release.wait(io);
            try ctx.text("drained");
        }
    };
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 2, .drain_ms = 2000 });
    defer app.deinit();
    try app.get("/", Slow.handler);
    app.finalize();
    const server = try b.Server.start(&app, io);
    var running = true;
    defer if (running) server.deinit();
    const client = try server.address().connect(io, .{ .mode = .stream });
    defer client.close(io);
    try send(client, "GET / HTTP/1.1\r\nHost: test\r\n\r\n");
    try Slow.started.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    server.stop();
    try t.expectError(error.ConnectionRefused, server.address().connect(io, .{ .mode = .stream }));
    Slow.release.set(io);
    server.deinit();
    running = false;
    var buf: [1024]u8 = undefined;
    var in = client.reader(io, &buf);
    const data = try in.interface.allocRemaining(t.allocator, .limited(2048));
    defer t.allocator.free(data);
    try t.expect(std.mem.endsWith(u8, data, "drained"));
}

test "grace deadline cancels a cooperative handler and joins before freeing request memory" {
    const Pending = struct {
        var started: std.Io.Event = .unset;
        var finished: std.Io.Event = .unset;
        fn handler(ctx: *b.Context) !void {
            const data = try ctx.allocator().alloc(u8, 8);
            defer {
                @memset(data, 0);
                finished.set(io);
            }
            started.set(io);
            try ctx.io.sleep(.fromSeconds(30), .awake);
        }
    };
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .drain_ms = 20 });
    defer app.deinit();
    try app.get("/", Pending.handler);
    app.finalize();
    const server = try b.Server.start(&app, io);
    var running = true;
    defer if (running) server.deinit();
    const client = try server.address().connect(io, .{ .mode = .stream });
    defer client.close(io);
    try send(client, "GET / HTTP/1.1\r\nHost: test\r\n\r\n");
    try Pending.started.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    server.deinit();
    running = false;
    try t.expect(Pending.finished.isSet());
}

test "loopback reports configured header and body limits before dispatch" {
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .header_bytes = 256, .body_bytes = 4 });
    defer app.deinit();
    try app.route(.POST, "/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "POST / HTTP/1.1\r\nHost: test\r\nContent-Length: 5\r\n\r\n", "HTTP/1.1 413 " },
        .{ "POST / HTTP/1.1\r\nHost: test\r\nX-Padding: " ++ @as([216]u8, @splat('a')), "HTTP/1.1 431 " },
    };
    for (cases) |case| {
        const client = try server.address().connect(io, .{ .mode = .stream });
        defer client.close(io);
        try send(client, case[0]);
        var buf: [512]u8 = undefined;
        var in = client.reader(io, &buf);
        const status = try in.interface.takeDelimiterInclusive('\n');
        try t.expect(std.mem.startsWith(u8, status, case[1]));
    }
}

fn largePage(ctx: *b.Context) !void {
    var buffer: [256]u8 = undefined;
    var page = try ctx.beginHtml(&buffer);
    for (0..400) |n| try page.writer.print("<p>{d:0>12}</p>", .{n});
    try page.end();
}

fn readChunked(reader: *std.Io.Reader, buffer: []u8) ![]u8 {
    var n: usize = 0;
    while (n < 7 or !std.mem.eql(u8, buffer[n - 7 .. n], "\r\n0\r\n\r\n")) {
        const available = try reader.peekGreedy(1);
        const take = @min(available.len, buffer.len - n);
        if (take == 0) return error.ReplyTooLarge;
        @memcpy(buffer[n..][0..take], available[0..take]);
        reader.toss(take);
        n += take;
    }
    return buffer[0..n];
}

test "streamed replies on a kept-alive connection are not delayed by Nagle and delayed ACKs" {
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 2, .request_ms = 5000 });
    defer app.deinit();
    try app.get("/page", largePage);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const client = try server.address().connect(io, .{ .mode = .stream });
    defer client.close(io);
    var input: [16 * 1024]u8 = undefined;
    var in = client.reader(io, &input);
    var reply: [16 * 1024]u8 = undefined;
    for (0..4) |round| {
        const start = std.Io.Timestamp.now(io, .awake);
        try send(client, "GET /page HTTP/1.1\r\nHost: t\r\n\r\n");
        const data = try readChunked(&in.interface, &reply);
        const elapsed_ms = @divTrunc(start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds(), std.time.ns_per_ms);
        try t.expect(std.mem.find(u8, data, "<p>000000000399</p>") != null);
        // Linux delays ACKs for 40 ms.
        if (round > 0) t.expect(elapsed_ms < 25) catch |err| {
            std.debug.print("round {d} took {d} ms\n", .{ round, elapsed_ms });
            return err;
        };
    }
}

fn finishDelay(ctx: *b.Context, ms: u32) !void {
    var buf: [16]u8 = undefined;
    try ctx.text(try std.fmt.bufPrint(&buf, "{d}", .{ms}));
}

fn delayHandler(ctx: *b.Context) !void {
    const raw = ctx.param("ms") orelse return error.MissingParam;
    const ms = try std.fmt.parseInt(u32, raw, 10);
    if (ms == 0) return ctx.text("0");
    try ctx.deferAfter(ms, ms, finishDelay);
}

test "deferAfter suspends requests without blocking a single epoll worker and honors keep-alive" {
    const conns: u32 = if (@import("builtin").os.tag == .linux) 64 else 0;
    var app = try b.Application.init(t.allocator, .{
        .address = loopback,
        .workers = if (conns != 0) 1 else 4,
        .epoll_connections = conns,
        .header_ms = 2000,
        .request_ms = 2000,
    });
    defer app.deinit();
    try app.get("/delay/:ms", delayHandler);
    try app.get("/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();

    {
        const c = try server.address().connect(io, .{ .mode = .stream });
        defer c.close(io);
        try send(c, "GET /delay/0 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
        var rbuf: [512]u8 = undefined;
        var r = c.reader(io, &rbuf);
        const data = try r.interface.allocRemaining(t.allocator, .limited(512));
        defer t.allocator.free(data);
        try t.expect(std.mem.endsWith(u8, data, "\r\n\r\n0"));
    }

    if (conns == 0) return;

    const count = 16;
    var clients: [count]std.Io.net.Stream = undefined;
    var delays: [count]u32 = undefined;
    var opened: usize = 0;
    defer for (clients[0..opened]) |c| c.close(io);
    const start = std.Io.Clock.awake.now(io);
    for (0..count) |i| {
        clients[i] = try server.address().connect(io, .{ .mode = .stream });
        opened += 1;
        delays[i] = @intCast(20 + (i % 5) * 15);
        var req: [96]u8 = undefined;
        const msg = try std.fmt.bufPrint(&req, "GET /delay/{d} HTTP/1.1\r\nHost: t\r\n\r\n", .{delays[i]});
        try send(clients[i], msg);
    }
    {
        const dropped = try server.address().connect(io, .{ .mode = .stream });
        try send(dropped, "GET /delay/400 HTTP/1.1\r\nHost: t\r\n\r\n");
        try io.sleep(.fromMilliseconds(10), .awake);
        dropped.close(io);
    }
    for (0..count) |i| {
        var rbuf: [512]u8 = undefined;
        var r = clients[i].reader(io, &rbuf);
        var cl: usize = 0;
        while (true) {
            const line = try r.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
            if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                cl = try std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t\r\n"), 10);
            }
        }
        const body = try r.interface.take(cl);
        var want: [16]u8 = undefined;
        try t.expectEqualStrings(try std.fmt.bufPrint(&want, "{d}", .{delays[i]}), body);
        const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        try t.expect(elapsed + 2 >= delays[i]);
    }
    const total_ms = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    var sequential_ms: u32 = 0;
    for (delays) |ms| sequential_ms += ms;
    try t.expect(total_ms < sequential_ms * 3 / 5);

    try send(clients[0], "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try expectHello(clients[0]);
}

var deferred_log_status: std.atomic.Value(u16) = .init(0);
var deferred_log_us: std.atomic.Value(u64) = .init(0);

fn captureDeferredLog(record: b.RequestLog) void {
    if (std.mem.eql(u8, record.route, "/delay/:ms")) {
        deferred_log_status.store(record.status, .release);
        deferred_log_us.store(record.duration_us, .release);
    }
}

fn doubleReplyAfterDefer(ctx: *b.Context) !void {
    try ctx.deferAfter(15, @as(u32, 15), finishDelay);
    ctx.text("duplicate") catch |err| {
        if (err == error.ResponseCommitted) return;
        return err;
    };
    return error.ExpectedResponseCommitted;
}

fn echoBody(ctx: *b.Context) !void {
    try ctx.text(ctx.body);
}

fn expectOneDeferredReply(address: std.Io.net.IpAddress) !void {
    const c = try address.connect(io, .{ .mode = .stream });
    defer c.close(io);
    try send(c, "GET /double HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    var rbuf: [512]u8 = undefined;
    var r = c.reader(io, &rbuf);
    const data = try r.interface.allocRemaining(t.allocator, .limited(512));
    defer t.allocator.free(data);
    try t.expect(std.mem.findPosLinear(u8, data, 0, "duplicate") == null);
    try t.expect(std.mem.endsWith(u8, data, "\r\n\r\n15"));
}

test "deferAfter waits on the threaded backend and rejects a second reply" {
    var app = try b.Application.init(t.allocator, .{
        .address = loopback,
        .workers = 2,
        .epoll_connections = 0,
        .header_ms = 2000,
        .request_ms = 2000,
    });
    defer app.deinit();
    try app.get("/delay/:ms", delayHandler);
    try app.get("/double", doubleReplyAfterDefer);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();

    const c = try server.address().connect(io, .{ .mode = .stream });
    defer c.close(io);
    const start = std.Io.Clock.awake.now(io);
    try send(c, "GET /delay/20 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    var rbuf: [512]u8 = undefined;
    var r = c.reader(io, &rbuf);
    const data = try r.interface.allocRemaining(t.allocator, .limited(512));
    defer t.allocator.free(data);
    try t.expect(std.mem.endsWith(u8, data, "\r\n\r\n20"));
    try t.expect(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() + 2 >= 20);
    try expectOneDeferredReply(server.address());
}

test "deferAfter on epoll pipelines, rejects a second reply, logs the real status and compacts a partial body" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const header_bytes = 256;
    deferred_log_status.store(0, .release);
    deferred_log_us.store(0, .release);
    var app = try b.Application.init(t.allocator, .{
        .address = loopback,
        .workers = 1,
        .epoll_connections = 8,
        .header_bytes = header_bytes,
        .body_bytes = 1024,
        .header_ms = 2000,
        .request_ms = 2000,
        .access_log = captureDeferredLog,
    });
    defer app.deinit();
    try app.get("/delay/:ms", delayHandler);
    try app.get("/double", doubleReplyAfterDefer);
    try app.get("/", hello);
    try app.route(.POST, "/echo", echoBody);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();

    // EPOLLET does not report again the second request, which arrived with the first.
    {
        const c = try server.address().connect(io, .{ .mode = .stream });
        defer c.close(io);
        try send(c, "GET /delay/20 HTTP/1.1\r\nHost: t\r\n\r\nGET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
        var rbuf: [1024]u8 = undefined;
        var r = c.reader(io, &rbuf);
        const data = try r.interface.allocRemaining(t.allocator, .limited(2048));
        defer t.allocator.free(data);
        try t.expect(std.mem.findPosLinear(u8, data, 0, "\r\n\r\n20HTTP/1.1 200 OK") != null);
        try t.expect(std.mem.endsWith(u8, data, "\r\n\r\nhello"));
        try t.expectEqual(@as(u16, 200), deferred_log_status.load(.acquire));
        try t.expect(deferred_log_us.load(.acquire) >= 15_000);
    }

    try expectOneDeferredReply(server.address());

    {
        const c = try server.address().connect(io, .{ .mode = .stream });
        defer c.close(io);
        const req1 = "GET / HTTP/1.1\r\nHost: t\r\n\r\n";
        const req2_head = "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 200\r\nConnection: close\r\n\r\n";
        const first_part_len = header_bytes - req1.len - req2_head.len;
        const body: [200]u8 = @splat('z');
        var first_chunk: [header_bytes]u8 = undefined;
        @memcpy(first_chunk[0..req1.len], req1);
        @memcpy(first_chunk[req1.len..][0..req2_head.len], req2_head);
        @memcpy(first_chunk[req1.len + req2_head.len ..], body[0..first_part_len]);
        try send(c, &first_chunk);
        // Let the worker empty the socket while the body is still partial.
        try io.sleep(.fromMilliseconds(20), .awake);
        try send(c, body[first_part_len..]);
        var rbuf: [1024]u8 = undefined;
        var r = c.reader(io, &rbuf);
        const data = try r.interface.allocRemaining(t.allocator, .limited(2048));
        defer t.allocator.free(data);
        try t.expect(std.mem.findPosLinear(u8, data, 0, "\r\n\r\nhelloHTTP/1.1 200 OK") != null);
        try t.expect(std.mem.endsWith(u8, data, &body));
    }
}

const linux = std.os.linux;

/// Read one reply with a content-length; the caller owns the head and body.
fn readReply(in: *std.Io.Reader) ![]u8 {
    var reply: std.Io.Writer.Allocating = .init(t.allocator);
    defer reply.deinit();
    var length: usize = 0;
    while (true) {
        const line = try in.takeDelimiterInclusive('\n');
        try reply.writer.writeAll(line);
        if (std.mem.eql(u8, line, "\r\n")) break;
        if (std.ascii.startsWithIgnoreCase(line, "content-length:"))
            length = try std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \r\n"), 10);
    }
    try in.streamExact(&reply.writer, length);
    return reply.toOwnedSlice();
}

fn saveUpload(ctx: *b.Context) !void {
    const file = (ctx.upload orelse return error.MissingUpload).file orelse return error.MissingFile;
    var buf: [32]u8 = undefined;
    try ctx.text(try std.fmt.bufPrint(&buf, "{d}", .{file.size}));
}

test "epoll keeps large, chunked, uploaded and expected bodies off the worker" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path: [1024]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    var app = try b.Application.init(t.allocator, .{
        .address = loopback,
        .workers = 1,
        .epoll_connections = 4,
        .header_bytes = 1024,
        .body_bytes = 32 * 1024,
        .request_ms = 3000,
    });
    defer app.deinit();
    try app.get("/", hello);
    try app.route(.POST, "/echo", echoBody);
    try app.upload(.POST, "/upload", "upload", .{ .max_bytes = 256 * 1024, .temp_dir = dir }, saveUpload);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();

    const body: [20_000]u8 = @splat('b');
    const file: [100_000]u8 = @splat('f');
    const form = "--X\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a\"\r\n\r\n" ++ file ++ "\r\n--X--\r\n";
    const next = "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n";
    const cases = [_]struct { head: []const u8, body: []const u8, want: []const u8 }{
        .{ .head = "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 20000\r\n\r\n", .body = &body, .want = &body },
        .{ .head = "POST /echo HTTP/1.1\r\nHost: t\r\nExpect: 100-continue\r\nContent-Length: 20000\r\n\r\n", .body = &body, .want = &body },
        .{ .head = "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n", .body = "2710;x=1\r\n" ++ body[0..10_000] ++ "\r\n2710\r\n" ++ body[10_000..] ++ "\r\n0\r\nTrailer: v\r\n\r\n", .want = &body },
        .{ .head = std.fmt.comptimePrint("POST /upload HTTP/1.1\r\nHost: t\r\nContent-Type: multipart/form-data; boundary=X\r\nContent-Length: {d}\r\n\r\n", .{form.len}), .body = form, .want = "100000" },
    };
    for (cases) |case| {
        const slow = try server.address().connect(io, .{ .mode = .stream });
        defer slow.close(io);
        var buf: [4096]u8 = undefined;
        var in = slow.reader(io, &buf);
        try send(slow, case.head);
        if (std.mem.find(u8, case.head, "Expect") != null) {
            try t.expectEqualStrings("HTTP/1.1 100 Continue\r\n", try in.interface.takeDelimiterInclusive('\n'));
            _ = try in.interface.takeDelimiterInclusive('\n');
        }
        const half = case.body.len / 2;
        try send(slow, case.body[0..half]);
        try io.sleep(.fromMilliseconds(25), .awake);

        const start = std.Io.Clock.awake.now(io);
        const fast = try server.address().connect(io, .{ .mode = .stream });
        defer fast.close(io);
        try send(fast, next);
        try expectHello(fast);
        try t.expect(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 1000);

        try send(slow, case.body[half..]);
        try send(slow, next);
        const reply = try readReply(&in.interface);
        defer t.allocator.free(reply);
        try t.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 200 "));
        try t.expect(std.mem.endsWith(u8, reply, case.want));
        const last = try readReply(&in.interface);
        defer t.allocator.free(last);
        try t.expect(std.mem.endsWith(u8, last, "hello"));
    }
    for ([_][2][]const u8{
        .{ "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\nffff\r\n" ++ body ++ body, "HTTP/1.1 413 " },
        .{ "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nabXX", "HTTP/1.1 400 " },
    }) |case| {
        const client = try server.address().connect(io, .{ .mode = .stream });
        defer client.close(io);
        send(client, case[0]) catch {};
        var buf: [512]u8 = undefined;
        var in = client.reader(io, &buf);
        try t.expect(std.mem.startsWith(u8, try in.interface.takeDelimiterInclusive('\n'), case[1]));
    }
    var left = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer left.close(io);
    var it = left.iterate();
    try t.expectEqual(null, try it.next(io));
}

fn brief(ctx: *b.Context) !void {
    try ctx.io.sleep(.fromMilliseconds(10), .awake);
    try ctx.text("hello");
}

test "epoll gives each pipelined request its own deadline and shares the worker" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .epoll_connections = 2, .request_ms = 300 });
    defer app.deinit();
    try app.get("/brief", brief);
    try app.get("/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const count = 100;
    const busy = try server.address().connect(io, .{ .mode = .stream });
    defer busy.close(io);
    const pipeline: [count][32]u8 = @splat("GET /brief HTTP/1.1\r\nHost: t\r\n\r\n".*);
    try send(busy, @ptrCast(&pipeline));
    try io.sleep(.fromMilliseconds(20), .awake);
    const other = try server.address().connect(io, .{ .mode = .stream });
    defer other.close(io);
    const start = std.Io.Clock.awake.now(io);
    try send(other, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try expectHello(other);
    try t.expect(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 300);
    var buf: [1024]u8 = undefined;
    var in = busy.reader(io, &buf);
    for (0..count) |_| {
        const reply = try readReply(&in.interface);
        defer t.allocator.free(reply);
        try t.expect(std.mem.endsWith(u8, reply, "hello"));
    }
}

const big_len = 3 * 1024 * 1024;

fn bigReply(ctx: *b.Context) !void {
    const bytes = try std.heap.page_allocator.alloc(u8, big_len);
    defer std.heap.page_allocator.free(bytes);
    @memset(bytes, 'z');
    try ctx.text(bytes);
}

const huge_len = 24 * 1024 * 1024;

fn hugeByte(n: usize) u8 {
    return @truncate(n *% 31 +% (n >> 12));
}

fn hugeText(ctx: *b.Context) !void {
    const bytes = try std.heap.page_allocator.alloc(u8, huge_len);
    defer std.heap.page_allocator.free(bytes);
    for (bytes, 0..) |*c, n| c.* = hugeByte(n);
    try ctx.text(bytes);
}

fn hugeFile(ctx: *b.Context) !void {
    const dir = try ctx.service(std.Io.Dir);
    if (!try ctx.sendFile(dir.*, "huge.bin", "application/octet-stream", "no-store")) return error.MissingFile;
}

fn hugeLater(ctx: *b.Context, _: void) !void {
    try hugeFile(ctx);
}

fn hugeDeferred(ctx: *b.Context) !void {
    try ctx.deferAfter(5, {}, hugeLater);
}

test "epoll sends replies far larger than its pending buffer to a slow reader" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        const bytes = try t.allocator.alloc(u8, huge_len);
        defer t.allocator.free(bytes);
        for (bytes, 0..) |*c, n| c.* = hugeByte(n);
        try tmp.dir.writeFile(io, .{ .sub_path = "huge.bin", .data = bytes });
    }
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .epoll_connections = 4, .request_ms = 10_000 });
    defer app.deinit();
    try app.provide(&tmp.dir);
    try app.get("/", hello);
    try app.get("/text", hugeText);
    try app.get("/file", hugeFile);
    try app.get("/later", hugeDeferred);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const next = "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n";
    for ([_][]const u8{ "/text", "/file", "/later" }) |path| {
        const slow = try server.address().connect(io, .{ .mode = .stream });
        defer slow.close(io);
        try fixWindow(slow);
        var line: [64]u8 = undefined;
        try send(slow, try std.fmt.bufPrint(&line, "GET {s} HTTP/1.1\r\nHost: t\r\n\r\n", .{path}));
        try io.sleep(.fromMilliseconds(200), .awake);

        const fast = try server.address().connect(io, .{ .mode = .stream });
        defer fast.close(io);
        try send(fast, next);
        try expectHello(fast);

        try send(slow, next);
        var buf: [8192]u8 = undefined;
        var in = slow.reader(io, &buf);
        const reply = try readReply(&in.interface);
        defer t.allocator.free(reply);
        const body = reply[reply.len - huge_len ..];
        for (body, 0..) |c, n| if (c != hugeByte(n)) return error.CorruptReply;
        const last = try readReply(&in.interface);
        defer t.allocator.free(last);
        try t.expect(std.mem.endsWith(u8, last, "hello"));
    }

    const seeking = try server.address().connect(io, .{ .mode = .stream });
    defer seeking.close(io);
    try send(seeking, "GET /file HTTP/1.1\r\nHost: t\r\nRange: bytes=5000000-9999999\r\n\r\n");
    var buf: [8192]u8 = undefined;
    var in = seeking.reader(io, &buf);
    const part = try readReply(&in.interface);
    defer t.allocator.free(part);
    try t.expect(std.mem.startsWith(u8, part, "HTTP/1.1 206 "));
    try t.expect(std.mem.find(u8, part, "content-range: bytes 5000000-9999999/25165824\r\n") != null);
    for (part[part.len - 5_000_000 ..], 5_000_000..) |c, n| if (c != hugeByte(n)) return error.CorruptReply;
}

test "epoll writes an upload once, straight to its final file" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path: [1024]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .epoll_connections = 4, .body_bytes = 4096 });
    defer app.deinit();
    try app.upload(.POST, "/upload", "upload", .{ .max_bytes = 256 * 1024, .temp_dir = dir }, saveUpload);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();

    const file: [100_000]u8 = @splat('f');
    const start = "--X\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a\"\r\n\r\n";
    for ([_]struct { end: ?[]const u8, want: []const u8 }{
        .{ .end = "\r\n--X--\r\n", .want = "HTTP/1.1 200 " },
        .{ .end = "\r\n--X??\r\n", .want = "HTTP/1.1 400 " },
        .{ .end = "\r\n--Y--\r\n", .want = "HTTP/1.1 400 " },
        .{ .end = null, .want = "" },
    }) |case| {
        const client = try server.address().connect(io, .{ .mode = .stream });
        var open = true;
        defer if (open) client.close(io);
        var head: [256]u8 = undefined;
        try send(client, try std.fmt.bufPrint(&head, "POST /upload HTTP/1.1\r\nHost: t\r\nContent-Type: multipart/form-data; boundary=X\r\nContent-Length: {d}\r\n\r\n", .{start.len + file.len + 9}));
        try send(client, start);
        try send(client, &file);
        for (0..200) |_| {
            try io.sleep(.fromMilliseconds(10), .awake);
            var it = tmp.dir.iterate();
            const part = (try it.next(io)) orelse continue;
            // Only what could still be the start of a delimiter stays in memory.
            if ((try tmp.dir.statFile(io, part.name, .{})).size <= file.len - 8) continue;
            try t.expectEqual(null, try it.next(io));
            break;
        } else return error.NotWrittenInPlace;

        if (case.end) |end| {
            try send(client, end);
            var buf: [512]u8 = undefined;
            var in = client.reader(io, &buf);
            try t.expect(std.mem.startsWith(u8, try in.interface.takeDelimiterInclusive('\n'), case.want));
        }
        client.close(io);
        open = false;
        try io.sleep(.fromMilliseconds(50), .awake);
        var left = tmp.dir.iterate();
        try t.expectEqual(null, try left.next(io));
    }
}

/// Fixes the receive buffer so that a client that does not read soon fills it. A buffer below one
/// loopback segment makes Linux 7.0 trickle for good, even once it is enlarged.
pub fn fixWindow(client: std.Io.net.Stream) !void {
    const size: c_int = 64 * 1024;
    try std.posix.setsockopt(client.socket.handle, linux.SOL.SOCKET, linux.SO.RCVBUF, std.mem.asBytes(&size));
}

test "epoll bounds a slow reader by request_ms and drains its reply on stop" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ false, true }) |stop| {
        var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .epoll_connections = 2, .header_ms = 100, .request_ms = 5000, .drain_ms = 5000 });
        defer app.deinit();
        try app.get("/", bigReply);
        app.finalize();
        const server = try b.Server.start(&app, io);
        var running = true;
        defer if (running) server.deinit();
        const client = try server.address().connect(io, .{ .mode = .stream });
        defer client.close(io);
        try fixWindow(client);
        try send(client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
        try io.sleep(.fromMilliseconds(300), .awake);
        var closing: ?std.Io.Future(void) = null;
        if (stop) {
            running = false;
            closing = try io.concurrent(b.Server.deinit, .{server});
            try io.sleep(.fromMilliseconds(100), .awake);
        }
        defer if (closing) |*task| task.await(io);
        var buf: [8192]u8 = undefined;
        var in = client.reader(io, &buf);
        const reply = try readReply(&in.interface);
        defer t.allocator.free(reply);
        try t.expect(reply.len > big_len);
    }
}

fn finishPlain(ctx: *b.Context, _: void) !void {
    try ctx.text("later");
}

fn deferWithHeaders(ctx: *b.Context) !void {
    try ctx.setCookie("sid=abc");
    try ctx.setCookie("theme=dark");
    try ctx.setHeader("referrer-policy", "no-referrer");
    ctx.status = .created;
    ctx.response.content_security_policy = try ctx.allocator().dupe(u8, "default-src 'self'");
    ctx.response.retry_after = "7";
    ctx.response.bearer_challenge = true;
    try ctx.deferAfter(10, {}, finishPlain);
}

test "a deferred reply keeps the status, cookie and headers set before it" {
    for ([_]u32{ 0, 2 }) |conns| {
        if (conns != 0 and @import("builtin").os.tag != .linux) continue;
        var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .epoll_connections = conns });
        defer app.deinit();
        try app.get("/", deferWithHeaders);
        app.finalize();
        const server = try b.Server.start(&app, io);
        defer server.deinit();
        const client = try server.address().connect(io, .{ .mode = .stream });
        defer client.close(io);
        try send(client, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
        var buf: [1024]u8 = undefined;
        var in = client.reader(io, &buf);
        const reply = try in.interface.allocRemaining(t.allocator, .limited(2048));
        defer t.allocator.free(reply);
        for ([_][]const u8{
            "HTTP/1.1 201 ",                                   "set-cookie: sid=abc\r\n",
            "set-cookie: theme=dark\r\n",                      "referrer-policy: no-referrer\r\n",
            "cache-control: no-store\r\n",                     "retry-after: 7\r\n",
            "content-security-policy: default-src 'self'\r\n", "www-authenticate: Bearer\r\n",
        }) |want| try t.expect(std.mem.find(u8, reply, want) != null);
    }
}

fn cpuMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.PROCESS_CPUTIME_ID, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

test "epoll backs off when descriptors run out and accepts again afterwards" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .epoll_connections = 2 });
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const old = try std.posix.getrlimit(.NOFILE);
    const probe = linux.dup(0);
    try t.expect(linux.errno(probe) == .SUCCESS);
    _ = linux.close(@intCast(probe));
    // Leave room for the client descriptor alone.
    try std.posix.setrlimit(.NOFILE, .{ .cur = probe + 1, .max = old.max });
    var limited = true;
    defer if (limited) std.posix.setrlimit(.NOFILE, old) catch {};
    const client = try server.address().connect(io, .{ .mode = .stream });
    defer client.close(io);
    const before = cpuMs();
    try io.sleep(.fromMilliseconds(400), .awake);
    const used = cpuMs() - before;
    try std.posix.setrlimit(.NOFILE, old);
    limited = false;
    try t.expect(used < 200);
    try send(client, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try expectHello(client);
}

fn finishWithHeader(ctx: *b.Context, _: void) !void {
    try ctx.text(ctx.header("x-any") orelse "no header");
}

fn deferThenReadHeader(ctx: *b.Context) !void {
    try ctx.deferAfter(5, {}, finishWithHeader);
}

fn deferThenCompress(ctx: *b.Context) !void {
    try ctx.deferAfter(5, {}, finishCompressed);
}

fn finishCompressed(ctx: *b.Context, _: void) !void {
    try ctx.sendCompressed(.ok, "later", "text/plain");
}

test "a deferred callback can read headers and compress without a request head" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .epoll_connections = 2 });
    defer app.deinit();
    try app.get("/header", deferThenReadHeader);
    try app.get("/compress", deferThenCompress);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    for ([_][2][]const u8{ .{ "/header", "no header" }, .{ "/compress", "later" } }) |case| {
        const client = try server.address().connect(io, .{ .mode = .stream });
        defer client.close(io);
        var line: [96]u8 = undefined;
        try send(client, try std.fmt.bufPrint(&line, "GET {s} HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n", .{case[0]}));
        var buf: [1024]u8 = undefined;
        var in = client.reader(io, &buf);
        const reply = try in.interface.allocRemaining(t.allocator, .limited(2048));
        defer t.allocator.free(reply);
        try t.expect(std.mem.endsWith(u8, reply, case[1]));
    }
}

test "default config uses epoll on Linux, rebinds cleanly on restart, and refuses concurrent port sharing" {
    const cfg: b.Config = .{};
    try t.expect(!cfg.reuse_port);
    if (@import("builtin").os.tag != .linux) {
        try t.expect(!cfg.reuse_address);
        if (@import("builtin").os.tag != .windows and @hasDecl(std.posix.SO, "REUSEPORT")) {
            try t.expectError(error.OptionUnsupported, (b.Config{ .reuse_address = true }).validate());
            try (b.Config{ .reuse_address = true, .reuse_port = true }).validate();
        }
        return;
    }
    try t.expect(cfg.epoll_connections > 0);
    try t.expect(cfg.reuse_address);

    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 2 });
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();

    const server = try b.Server.start(&app, io);
    const addr = server.address();

    // A second server must not silently share the same port when reuse_port is false.
    var app2 = try b.Application.init(t.allocator, .{ .address = addr, .workers = 2 });
    defer app2.deinit();
    try app2.get("/", hello);
    app2.finalize();
    try t.expectError(error.AddressInUse, b.Server.start(&app2, io));

    // Three idle visitors must not stall the fourth even with only 2 workers.
    var idle: [3]std.Io.net.Stream = undefined;
    for (&idle) |*s| {
        s.* = try addr.connect(io, .{ .mode = .stream });
        try send(s.*, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
        var rbuf: [512]u8 = undefined;
        var in = s.reader(io, &rbuf);
        var got: usize = 0;
        var scratch: [512]u8 = undefined;
        while (got < scratch.len) {
            const chunk = try in.interface.peekGreedy(1);
            const take = @min(chunk.len, scratch.len - got);
            @memcpy(scratch[got..][0..take], chunk[0..take]);
            in.interface.toss(take);
            got += take;
            if (std.mem.endsWith(u8, scratch[0..got], "hello")) break;
        }
        try t.expect(std.mem.endsWith(u8, scratch[0..got], "hello"));
    }
    defer for (idle) |s| s.close(io);

    const fourth = try addr.connect(io, .{ .mode = .stream });
    defer fourth.close(io);
    try send(fourth, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try expectHello(fourth);

    // Clean stop and immediate restart on the same port succeeds via SO_REUSEADDR.
    server.deinit();
    const restarted = try b.Server.start(&app2, io);
    defer restarted.deinit();
    const after = try addr.connect(io, .{ .mode = .stream });
    defer after.close(io);
    try send(after, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try expectHello(after);
}

test "epoll workers share idle keep-alive connections" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var app = try b.Application.init(t.allocator, .{ .address = loopback });
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    var conns: [64]std.Io.net.Stream = undefined;
    var open: usize = 0;
    defer for (conns[0..open]) |conn| conn.close(io);
    for (&conns) |*conn| {
        conn.* = try server.address().connect(io, .{ .mode = .stream });
        open += 1;
        try send(conn.*, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
        var buf: [512]u8 = undefined;
        var in = conn.reader(io, &buf);
        t.allocator.free(try readReply(&in.interface));
    }
    for (server.slots) |*slot| try t.expect(slot.poll.?.next_fresh < conns.len / 2);
}

test "threaded backend closes keep-alive when all workers are busy instead of stalling" {
    var app = try b.Application.init(t.allocator, .{
        .address = loopback,
        .workers = 1,
        .epoll_connections = 0,
        .header_ms = 5000,
    });
    defer app.deinit();
    try app.get("/", hello);
    try app.route(.POST, "/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();

    const post = "POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 3\r\n\r\nabc";
    const get = "GET / HTTP/1.1\r\nHost: t\r\n\r\n";
    const chunked = "POST / HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n";
    for ([_]struct { []const u8, bool }{ .{ get, false }, .{ post, false }, .{ chunked, false }, .{ post ++ get, true } }) |case| {
        const data, const pipelined = case;
        const c1 = try server.address().connect(io, .{ .mode = .stream });
        defer c1.close(io);
        try send(c1, data);
        var buf: [1024]u8 = undefined;
        var in = c1.reader(io, &buf);
        if (pipelined) {
            const first = try readReply(&in.interface);
            defer t.allocator.free(first);
            try t.expect(std.mem.find(u8, first, "connection: close") == null);
        }
        const last = try readReply(&in.interface);
        defer t.allocator.free(last);
        try t.expect(std.mem.endsWith(u8, last, "hello"));
        try t.expect(std.mem.find(u8, last, "connection: close") != null);

        const start = std.Io.Timestamp.now(io, .awake);
        const c2 = try server.address().connect(io, .{ .mode = .stream });
        defer c2.close(io);
        try send(c2, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
        try expectHello(c2);
        try t.expect(start.untilNow(io, .awake).toMilliseconds() < 1000);
    }
}
