const std = @import("std");
const t = std.testing;
const redis = @import("bazig_redis");
const Io = std.Io;

fn decode(gpa: std.mem.Allocator) !void {
    var input = Io.Reader.fixed("%2\r\n+foo\r\n*3\r\n:5\r\n#t\r\n$-1\r\n+bar\r\n~2\r\n,1.5\r\n!3\r\nERR\r\n");
    var reply = try redis.parse(gpa, &input, .{});
    defer reply.deinit();
    const pairs = reply.value.map;
    try t.expectEqualStrings("foo", pairs[0].string);
    try t.expectEqual(5, pairs[1].array[0].integer);
    try t.expect(pairs[1].array[1].boolean);
    try t.expect(pairs[1].array[2] == .nil);
    try t.expectEqual(1.5, pairs[3].set[0].double);
    try t.expectEqualStrings("ERR", pairs[3].set[1].failure);
}

test "RESP2 and RESP3 aggregates, error values and allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, decode, .{});
}

test "reject oversized frames before allocation and malformed replies" {
    for ([_]struct { []const u8, anyerror }{
        .{ "$1000000000\r\n", error.ResponseTooLarge },
        .{ "*99999999\r\n", error.TooManyItems },
        .{ "*1\r\n*1\r\n*1\r\n:0\r\n", error.TooDeep },
        .{ "$-2\r\n", error.Protocol },
        .{ "+foo\n", error.Protocol },
        .{ ":1_1\r\n", error.Protocol },
        .{ "#n\r\n", error.Protocol },
        .{ "$1\r\nx!!", error.Protocol },
        .{ "$2\r\nx", error.EndOfStream },
    }) |case| {
        var input = Io.Reader.fixed(case[0]);
        try t.expectError(case[1], redis.parse(t.allocator, &input, .{ .max_depth = 2 }));
    }
}

test "command encoding is binary safe and enforces the complete wire limit" {
    var buf: [128]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    const command = &[_][]const u8{ "SET", "a", "b\x00\r\n" };
    try redis.writeCommand(&w, command, .{});
    try t.expectEqualStrings("*3\r\n$3\r\nSET\r\n$1\r\na\r\n$4\r\nb\x00\r\n\r\n", w.buffered());
    var short = Io.Writer.fixed(&buf);
    try t.expectError(error.CommandTooLarge, redis.writeCommand(&short, command, .{ .max_request_bytes = w.end - 1 }));
    try t.expectEqual(0, short.end);
}

test "connection deadlines close unresponsive sockets and pool recovers" {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var pool = try redis.Pool.init(t.allocator, t.io, .{ .port = listener.socket.address.getPort(), .timeout_ms = 80 }, .{ .size = 1, .acquire_timeout_ms = 0 });
    defer pool.deinit();
    var conn = try pool.acquire();
    try t.expectError(error.PoolExhausted, pool.acquire());
    try t.expectError(error.Timeout, conn.command(t.allocator, &.{"PING"}));
    try t.expectError(error.Disconnected, conn.command(t.allocator, &.{"PING"}));
    pool.release(conn);
    const next = try pool.acquire();
    pool.release(next);
}

test "disposable Redis RESP2 and RESP3, authentication, pipelines, transactions, scripts and TLS" {
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const plain = env.get("BAZIG_TEST_REDIS_PORT") orelse return error.SkipZigTest;
    const tls = env.get("BAZIG_TEST_REDIS_TLS_PORT") orelse return error.MissingConfig;
    for ([_]bool{ false, true }) |secure| {
        var pool = try redis.Pool.init(t.allocator, t.io, .{
            .port = try std.fmt.parseInt(u16, if (secure) tls else plain, 10),
            .protocol = if (secure) .resp3 else .resp2,
            .password = env.get("BAZIG_TEST_REDIS_PASSWORD") orelse return error.MissingConfig,
            .ssl_mode = if (secure) .require else .disable,
        }, .{ .size = 1 });
        defer pool.deinit();
        try shared(&pool);
        var c = try pool.acquire();
        defer pool.release(c);
        try c.set("message", "a\x00b", 10000);
        const bytes = try c.get(t.allocator, "message") orelse return error.Missing;
        defer t.allocator.free(bytes);
        try t.expectEqualStrings("a\x00b", bytes);
        var p = try c.pipeline(t.allocator, &.{ &.{"PING"}, &.{ "INCR", "message" }, &.{ "GET", "message" } });
        defer p.deinit();
        try t.expectEqualStrings("PONG", p.value.array[0].string);
        try t.expect(p.value.array[1] == .failure);
        try t.expectEqualStrings("a\x00b", p.value.array[2].string);
        var tx = try c.transaction(t.allocator, &.{ &.{ "SET", "count", "1" }, &.{ "INCR", "count" } });
        defer tx.deinit();
        try t.expectEqual(2, tx.value.array[1].integer);
        var script = try c.eval(t.allocator, "return redis.call('GET',KEYS[1])", &.{"count"}, &.{});
        defer script.deinit();
        try t.expectEqualStrings("2", script.value.string);
    }
}

fn rejectMulti(listener: *Io.net.Server) anyerror!void {
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var rb: [1024]u8 = undefined;
    var wb: [128]u8 = undefined;
    var in = stream.reader(t.io, &rb);
    var out = stream.writer(t.io, &wb);
    var req = try redis.parse(t.allocator, &in.interface, .{});
    defer req.deinit();
    try t.expectEqualStrings("MULTI", req.value.array[0].string);
    try out.interface.writeAll("-ERR unavailable\r\n");
    try out.interface.flush();
    if (in.interface.takeByte()) |_| return error.CommandsOutsideTransaction else |err| if (err != error.EndOfStream and err != error.ReadFailed) return err;
}

test "a rejected MULTI never sends a mutation outside the transaction" {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var peer = try t.io.concurrent(rejectMulti, .{&listener});
    defer _ = peer.cancel(t.io) catch {};
    var c = try redis.open(t.allocator, t.io, .{ .port = listener.socket.address.getPort() });
    defer redis.close(&c);
    try t.expectError(error.TransactionRejected, c.transaction(t.allocator, &.{&.{ "SET", "x", "1" }}));
    try peer.await(t.io);
}

fn shared(pool: *redis.Pool) !void {
    var a = try redis.Store.init(pool, "suite");
    var b = try redis.Store.init(pool, "suite");
    var locks = a.locks();
    const first = try locks.acquire("key", 2000, 0);
    try t.expectError(error.Busy, b.locks().acquire("key", 1000, 0));
    try locks.renew("key", first, 3000);
    try locks.release("key", first);
    const next = try b.locks().acquire("key", 1000, 0);
    try t.expectError(error.LostLock, locks.release("key", first));
    try t.expectError(error.LostLock, locks.renew("key", first, 10000));
    try locks.release("key", next);
    try a.put("key", "1", .{ .ttl_ms = 30000 });
    try t.expect(!try b.add("key", "two", .{}));
    try t.expectEqual(3, try b.increment("key", 2));
    try t.expectEqual(2, try a.decrement("key", 1));
    const val = try b.pull(t.allocator, "key") orelse return error.Missing;
    defer t.allocator.free(val);
    try t.expectEqualStrings("2", val);
    try t.expect(!try a.has("key"));
    try t.expectError(error.Missing, a.increment("key", 1));
    try a.putMany(&.{ .{ .key = "a", .value = "hello" }, .{ .key = "b", .value = "bye" } }, .{});
    var batch = try b.getMany(t.allocator, &.{ "b", "key", "a" });
    defer batch.deinit();
    try t.expectEqualStrings("bye", batch.values[0].?);
    try t.expect(batch.values[1] == null);
    try t.expectEqualStrings("hello", batch.values[2].?);
    const typed = cache.typed(i64, cache.Json, &a);
    try typed.put("num", 42, .{});
    var obj = try typed.get(t.allocator, "num") orelse return error.Missing;
    defer obj.deinit();
    try t.expectEqual(42, obj.value);
    try t.expect(try b.forget("num"));
    const Loader = struct {
        fn load(ptr: *anyopaque, gpa: std.mem.Allocator) anyerror![]u8 {
            const count: *usize = @ptrCast(@alignCast(ptr));
            count.* += 1;
            return gpa.dupe(u8, "loaded");
        }
    };
    var calls: usize = 0;
    for ([_]*redis.Store{ &a, &b }) |store| {
        const v = try store.remember(t.allocator, "fill", .{ .entry = .{ .ttl_ms = 10000 } }, .{ .ptr = &calls, .load = Loader.load });
        defer t.allocator.free(v);
        try t.expectEqualStrings("loaded", v);
    }
    try t.expectEqual(1, calls);
    _ = try a.forget("fill");
    const Invalidation = struct {
        fn load(ptr: *anyopaque, gpa: std.mem.Allocator) anyerror![]u8 {
            const other: *redis.Store = @ptrCast(@alignCast(ptr));
            _ = try other.forget("fill");
            return gpa.dupe(u8, "expired");
        }
    };
    if (a.remember(t.allocator, "fill", .{}, .{ .ptr = &b, .load = Invalidation.load })) |v| {
        t.allocator.free(v);
        return error.ResurrectedValue;
    } else |err| try t.expectEqual(error.LostLock, err);
    try t.expect(!try b.has("fill"));
    try t.expectError(error.UnsupportedCapability, a.put("x", "y", .{ .tags = &.{"test"} }));
}

fn fakeSubscribeServer(listener: *Io.net.Server, script: []const u8) !void {
    const conn = try listener.accept(t.io);
    defer conn.close(t.io);
    var in_buf: [256]u8 = undefined;
    var in = conn.reader(t.io, &in_buf);
    for (0..5) |_| _ = try in.interface.takeDelimiterInclusive('\n');
    var out_buf: [256]u8 = undefined;
    var out = conn.writer(t.io, &out_buf);
    try out.interface.writeAll(script);
    try out.interface.flush();
}

test "subscribers skip other replies and read RESP2 and RESP3 messages" {
    for ([_][]const u8{
        "*3\r\n$9\r\nsubscribe\r\n$4\r\nnews\r\n:1\r\n*2\r\n$4\r\npong\r\n$0\r\n\r\n*3\r\n$7\r\nmessage\r\n$4\r\nnews\r\n$5\r\nhello\r\n",
        ">3\r\n$9\r\nsubscribe\r\n$4\r\nnews\r\n:1\r\n>3\r\n$7\r\nmessage\r\n$4\r\nnews\r\n$5\r\nhello\r\n",
    }) |script| {
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        var server = try t.io.concurrent(fakeSubscribeServer, .{ &listener, script });
        var sub = try redis.Subscriber.open(t.allocator, t.io, .{ .port = listener.socket.address.getPort() }, &.{"news"});
        defer sub.deinit();
        var message = try sub.next(t.allocator);
        defer message.deinit();
        try t.expectEqualStrings("news", message.channel);
        try t.expectEqualStrings("hello", message.payload);
        try server.await(t.io);
        if (sub.next(t.allocator)) |_| return error.TestUnexpectedResult else |_| {}
        try t.expectError(error.Disconnected, sub.next(t.allocator));
    }
}

fn holdSubscription(listener: *Io.net.Server, release: *Io.Event) !void {
    const conn = try listener.accept(t.io);
    defer conn.close(t.io);
    var in_buf: [256]u8 = undefined;
    var in = conn.reader(t.io, &in_buf);
    for (0..5) |_| _ = try in.interface.takeDelimiterInclusive('\n');
    var out_buf: [256]u8 = undefined;
    var out = conn.writer(t.io, &out_buf);
    try out.interface.writeAll("*3\r\n$9\r\nsubscribe\r\n$4\r\nnews\r\n:1\r\n");
    try out.interface.flush();
    release.waitUncancelable(t.io);
}

fn readMessage(sub: *redis.Subscriber) !void {
    var message = try sub.next(t.allocator);
    message.deinit();
}

test "canceling a subscriber blocked in next reports Canceled" {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var release: Io.Event = .unset;
    var server = try t.io.concurrent(holdSubscription, .{ &listener, &release });
    defer server.await(t.io) catch {};
    defer release.set(t.io);
    var sub = try redis.Subscriber.open(t.allocator, t.io, .{ .port = listener.socket.address.getPort() }, &.{"news"});
    defer sub.deinit();
    var reader = try t.io.concurrent(readMessage, .{&sub});
    try t.io.sleep(.fromMilliseconds(50), .awake);
    try t.expectError(error.Canceled, reader.cancel(t.io));
    try t.expectError(error.Disconnected, sub.next(t.allocator));
}

test "subscribers reject a refused subscription" {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var server = try t.io.concurrent(fakeSubscribeServer, .{ &listener, "-NOPERM no access\r\n" });
    try t.expectError(error.SubscribeFailed, redis.Subscriber.open(t.allocator, t.io, .{ .port = listener.socket.address.getPort() }, &.{"news"}));
    try server.await(t.io);
}

test "disposable Redis delivers published messages to subscribers" {
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const port = try std.fmt.parseInt(u16, env.get("BAZIG_TEST_REDIS_PORT") orelse return error.SkipZigTest, 10);
    const cfg: redis.Config = .{ .port = port, .password = env.get("BAZIG_TEST_REDIS_PASSWORD") orelse return error.MissingConfig };
    var sub = try redis.Subscriber.open(t.allocator, t.io, cfg, &.{ "bazig_test_a", "bazig_test_b" });
    defer sub.deinit();
    var conn = try redis.open(t.allocator, t.io, cfg);
    defer redis.close(&conn);
    var published = try conn.command(t.allocator, &.{ "PUBLISH", "bazig_test_b", "a\x00b" });
    defer published.deinit();
    try t.expectEqual(1, published.value.integer);
    var message = try sub.next(t.allocator);
    defer message.deinit();
    try t.expectEqualStrings("bazig_test_b", message.channel);
    try t.expectEqualStrings("a\x00b", message.payload);
}

const bazig = @import("bazig");
const cache = @import("bazig_cache");

/// Counts INCR commands, one connection at a time.
const Counter = struct {
    listener: Io.net.Server,
    count: usize = 0,

    fn run(c: *Counter) void {
        while (true) c.serve() catch |err| if (err == error.Canceled) return;
    }
    fn serve(c: *Counter) !void {
        const stream = try c.listener.accept(t.io);
        defer stream.close(t.io);
        var rb: [1024]u8 = undefined;
        var wb: [256]u8 = undefined;
        var in = stream.reader(t.io, &rb);
        var out = stream.writer(t.io, &wb);
        var queued: ?usize = null;
        while (true) {
            var req = redis.parse(t.allocator, &in.interface, .{}) catch |err| return in.err orelse err;
            defer req.deinit();
            const name = req.value.array[0].string;
            if (std.mem.eql(u8, name, "MULTI")) {
                queued = 0;
                try out.interface.writeAll("+OK\r\n");
            } else if (std.mem.eql(u8, name, "EXEC")) {
                try out.interface.print("*{d}\r\n", .{queued.?});
                for (0..queued.?) |_| try c.increment(&out.interface);
                queued = null;
            } else if (queued) |*n| {
                n.* += 1;
                try out.interface.writeAll("+QUEUED\r\n");
            } else try c.increment(&out.interface);
            try out.interface.flush();
        }
    }
    fn increment(c: *Counter, w: *Io.Writer) !void {
        c.count += 1;
        try w.print(":{d}\r\n", .{c.count});
    }
};

const Exchanges = struct {
    counter: Counter,
    server: Io.Future(void),
    pool: redis.Pool,
    seen: [3]anyerror!void,

    const incr: redis.Command = &.{ "INCR", "n" };
    const weights = [_]usize{ 1, 2, 1 };

    pub fn init(c: *Exchanges, faults: *bazig.testing.Faults) !void {
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        c.counter = .{ .listener = try addr.listen(t.io, .{}) };
        errdefer c.counter.listener.deinit(t.io);
        c.pool = try .init(t.allocator, t.io, .{ .port = c.counter.listener.socket.address.getPort() }, .{ .size = 1, .faults = faults });
        errdefer c.pool.deinit();
        c.server = try t.io.concurrent(Counter.run, .{&c.counter});
    }
    pub fn deinit(c: *Exchanges) void {
        c.pool.deinit();
        c.server.cancel(t.io);
        c.counter.listener.deinit(t.io);
    }
    pub fn act(c: *Exchanges) !void {
        for (&c.seen, 0..) |*result, i| result.* = c.exchange(i);
    }
    fn exchange(c: *Exchanges, i: usize) !void {
        var conn = try c.pool.acquire();
        defer c.pool.release(conn);
        var reply = try switch (i) {
            0 => conn.command(t.allocator, incr),
            1 => conn.pipeline(t.allocator, &.{ incr, incr }),
            else => conn.transaction(t.allocator, &.{incr}),
        };
        defer reply.deinit();
        const values = if (i == 0) &.{reply.value} else reply.value.array;
        try t.expectEqual(weights[i], values.len);
        for (values) |v| if (v == .failure) return error.Refused;
    }
    pub fn check(c: *Exchanges) !void {
        const plan = c.pool.options.faults.?.plan;
        var expected: usize = 0;
        for (c.seen, weights, 0..) |result, weight, i| {
            const want: ?anyerror = if (plan) |p| blk: {
                if (if (p.fault == .crash) i < p.step else i != p.step) break :blk null;
                break :blk switch (p.fault) {
                    .busy => if (i == 2) error.TransactionRejected else error.Refused,
                    .reply_lost => error.Timeout,
                    .dropped, .crash => error.EndOfStream,
                };
            } else null;
            if (want) |err| try t.expectError(err, result) else try result;
            if (want == null or want.? == error.Timeout) expected += weight;
        }
        try t.expectEqual(expected, c.counter.count);
        try c.exchange(0);
    }
};

test "a sweep fails each Redis exchange and applies it only when the reply is lost" {
    try bazig.testing.sweep(Exchanges, .{});
}

var live_password: [64]u8 = undefined; // Pools borrow it.
fn livePool(faults: *bazig.testing.Faults) !redis.Pool {
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const port = try std.fmt.parseInt(u16, env.get("BAZIG_TEST_REDIS_PORT") orelse return error.SkipZigTest, 10);
    const password = try std.fmt.bufPrint(&live_password, "{s}", .{env.get("BAZIG_TEST_REDIS_PASSWORD") orelse return error.MissingConfig});
    return .init(t.allocator, t.io, .{ .port = port, .password = password }, .{ .size = 1, .faults = faults });
}

fn RememberSweep(comptime lease_ms: u32, comptime wait_ms: u32) type {
    return struct {
        pool: redis.Pool,
        store: redis.Store,

        pub fn init(c: *@This(), faults: *bazig.testing.Faults) !void {
            c.pool = try livePool(faults);
            errdefer c.pool.deinit();
            c.store = try .init(&c.pool, "sweep");
            c.store.fill_lease_ms = lease_ms;
            _ = try c.store.forget("key");
        }
        pub fn deinit(c: *@This()) void {
            c.pool.deinit();
        }
        fn load(_: *anyopaque, gpa: std.mem.Allocator) anyerror![]u8 {
            return gpa.dupe(u8, "loaded");
        }
        pub fn act(c: *@This()) !void {
            const v = try c.store.remember(t.allocator, "key", .{ .entry = .{ .ttl_ms = 10_000 }, .wait_ms = wait_ms }, .{ .ptr = c, .load = load });
            defer t.allocator.free(v);
            try t.expectEqualStrings("loaded", v);
        }
        pub fn check(c: *@This()) !void {
            try c.act();
            try t.expect(try c.store.has("key"));
        }
    };
}

test "disposable Redis: one fault during a cache fill never blocks the next reader" {
    try bazig.testing.sweep(RememberSweep(30_000, 0), .{ .faults = &.{ .busy, .dropped, .reply_lost } });
    // A crashed loader cannot release its lease, so readers wait until it expires.
    try bazig.testing.sweep(RememberSweep(100, 2000), .{ .faults = &.{.crash} });
}

const LockSweep = struct {
    pool: redis.Pool,
    held: bool,

    pub fn init(c: *LockSweep, faults: *bazig.testing.Faults) !void {
        c.pool = try livePool(faults);
        errdefer c.pool.deinit();
        var conn = try c.pool.acquire();
        defer c.pool.release(conn);
        var reply = try conn.command(t.allocator, &.{ "DEL", "sweep:lock:key" });
        reply.deinit();
        c.held = false;
    }
    pub fn deinit(c: *LockSweep) void {
        c.pool.deinit();
    }
    pub fn act(c: *LockSweep) !void {
        const store: redis.Store = try .init(&c.pool, "sweep");
        _ = try store.locks().acquire("key", 30_000, 0);
        c.held = true;
    }
    pub fn check(c: *LockSweep) !void {
        if (c.held) return t.expectError(error.Busy, c.act());
        c.act() catch |err| return if (err == error.Busy) error.LeaseHeldByNobody else err;
    }
};

test "disposable Redis: a failed lock acquisition leaves no lease behind" {
    try bazig.testing.sweep(LockSweep, .{});
}
