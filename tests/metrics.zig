const std = @import("std");
const t = std.testing;
const io = t.io;
const b = @import("bazig");
const sqlite = @import("bazig_sqlite");
const queue = @import("bazig_queue");
const services = @import("bazig_services");
const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };

fn present(data: []const u8, expected: []const u8) !void {
    if (std.mem.find(u8, data, expected) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ expected, data });
        return error.UnexpectedMetrics;
    }
}

fn absent(data: []const u8, unexpected: []const u8) !void {
    if (std.mem.find(u8, data, unexpected) != null) {
        std.debug.print("unexpected {s} in:\n{s}\n", .{ unexpected, data });
        return error.UnexpectedMetrics;
    }
}

fn render(registry: *b.metrics.Registry) ![]u8 {
    return registry.render(t.allocator);
}

test "config parses BAZIG_METRICS_ADDR, off by default and loopback 9090 when enabled" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try t.expect((try b.Config.fromEnv(&env)).metrics_addr == null);
    try env.put("BAZIG_METRICS_ADDR", "true");
    const enabled = try b.Config.fromEnv(&env);
    try t.expectEqual(9090, enabled.metrics_addr.?.getPort());
    try t.expect(enabled.metrics_addr.? == .ip4);
    try env.put("BAZIG_METRICS_ADDR", "127.0.0.1:0");
    try t.expectEqual(0, (try b.Config.fromEnv(&env)).metrics_addr.?.getPort());
    try env.put("BAZIG_METRICS_ADDR", "[::1]:9100");
    try t.expectEqual(9100, (try b.Config.fromEnv(&env)).metrics_addr.?.getPort());
    for ([_][]const u8{ "off", "false", "0", "" }) |value| {
        try env.put("BAZIG_METRICS_ADDR", value);
        try t.expect((try b.Config.fromEnv(&env)).metrics_addr == null);
    }
    try env.put("APP_PORT", "9100");
    try env.put("BAZIG_METRICS_ADDR", "127.0.0.1:9100");
    try t.expectError(error.InvalidMetricsAddr, b.Config.fromEnv(&env));
    _ = env.swapRemove("APP_PORT");
    for ([_][]const u8{ "localhost:9090", "127.0.0.1", "nope" }) |value| {
        try env.put("BAZIG_METRICS_ADDR", value);
        try t.expectError(error.InvalidMetricsAddr, b.Config.fromEnv(&env));
    }
}

test "registry renders Prometheus text with every family, escaping and collectors" {
    var registry = b.metrics.Registry.init(t.allocator, io);
    defer registry.deinit();
    registry.observeHttp("home", "GET", 200, 2_500_000);
    registry.observeHttp("home", "GET", 200, 5_000_000);
    registry.observeHttp("a\"b\\c", "GET", 404, 0);
    registry.observeDbQuery("sqlite", "query", 1_500_000, true);
    registry.observeDbQuery("sqlite", "exec", 500_000, false);
    registry.setDbPool("main", 3, 2, 1);
    registry.observeDbAcquire("main", 100_000, true);
    registry.observeDbAcquire("main", 200_000, false);
    registry.observeJob("default", "mail", "completed");
    registry.setQueueDepth("default", 4, 1);
    registry.setSseStreams("events", 2);

    const Collector = struct {
        calls: usize = 0,
        fn collect(ptr: *anyopaque, reg: *b.metrics.Registry) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            reg.setQueueDepth("collected", 7, 2);
        }
    };
    var collector: Collector = .{};
    try registry.addCollector(&collector, Collector.collect);

    const text = try render(&registry);
    defer t.allocator.free(text);
    try t.expectEqual(1, collector.calls);
    try present(text, "# HELP bazig_http_requests_total HTTP requests by route name, method and status.\n");
    try present(text, "# TYPE bazig_http_requests_total counter\n");
    try present(text, "# TYPE bazig_http_request_duration_seconds histogram\n");
    try present(text, "bazig_http_requests_total{method=\"GET\",route=\"home\",status=\"200\"} 2\n");
    try present(text, "bazig_http_requests_total{method=\"GET\",route=\"a\\\"b\\\\c\",status=\"404\"} 1\n");
    try present(text, "bazig_http_request_duration_seconds_bucket{route=\"home\",le=\"0.001\"} 0\n");
    try present(text, "bazig_http_request_duration_seconds_bucket{route=\"home\",le=\"0.0025\"} 1\n");
    try present(text, "bazig_http_request_duration_seconds_bucket{route=\"home\",le=\"0.005\"} 2\n");
    try present(text, "bazig_http_request_duration_seconds_bucket{route=\"home\",le=\"+Inf\"} 2\n");
    try present(text, "bazig_http_request_duration_seconds_count{route=\"home\"} 2\n");
    try present(text, "bazig_db_queries_total{dialect=\"sqlite\",operation=\"query\",result=\"ok\"} 1\n");
    try present(text, "bazig_db_queries_total{dialect=\"sqlite\",operation=\"exec\",result=\"error\"} 1\n");
    try present(text, "bazig_db_query_duration_seconds_count{dialect=\"sqlite\",operation=\"query\"} 1\n");
    try present(text, "bazig_db_pool_connections{pool=\"main\",state=\"open\"} 3\n");
    try present(text, "bazig_db_pool_connections{pool=\"main\",state=\"idle\"} 2\n");
    try present(text, "bazig_db_pool_connections{pool=\"main\",state=\"in_use\"} 1\n");
    try present(text, "bazig_db_pool_acquire_duration_seconds_count{pool=\"main\"} 2\n");
    try present(text, "bazig_db_pool_acquire_failures_total{pool=\"main\"} 1\n");
    try present(text, "bazig_queue_depth{queue=\"default\",state=\"pending\"} 4\n");
    try present(text, "bazig_queue_depth{queue=\"default\",state=\"failed\"} 1\n");
    try present(text, "bazig_queue_depth{queue=\"collected\",state=\"pending\"} 7\n");
    try present(text, "bazig_queue_job_outcomes_total{queue=\"default\",job_type=\"mail\",outcome=\"completed\"} 1\n");
    try present(text, "bazig_sse_streams{route=\"events\"} 2\n");
}

test "registry handles allocation failures without leaking series" {
    for (0..32) |fail_index| {
        var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = fail_index });
        const gpa = failing.allocator();
        var registry = b.metrics.Registry.init(gpa, io);
        registry.observeHttp("home", "GET", 200, 1_000_000);
        registry.observeDbQuery("sqlite", "query", 1_000_000, true);
        registry.setDbPool("main", 1, 0, 1);
        registry.observeDbAcquire("main", 1_000_000, false);
        registry.observeJob("default", "mail", "completed");
        registry.setQueueDepth("default", 1, 0);
        registry.setSseStreams("events", 1);
        if (registry.render(gpa)) |text| {
            gpa.free(text);
        } else |err| try t.expectEqual(error.OutOfMemory, err);
        registry.deinit();
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

fn request(address: std.Io.net.IpAddress, raw: []const u8) ![]u8 {
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var wbuf: [1024]u8 = undefined;
    var out = stream.writer(io, &wbuf);
    try out.interface.writeAll(raw);
    try out.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var in = stream.reader(io, &rbuf);
    return in.interface.allocRemaining(t.allocator, .limited(64 * 1024));
}

fn ok(ctx: *b.Context) !void {
    try ctx.text("ok");
}
fn helloParam(ctx: *b.Context) !void {
    try ctx.text(ctx.param("id").?);
}

test "metrics listener serves Prometheus text while the main port has no metrics route" {
    var registry = b.metrics.Registry.init(t.allocator, io);
    defer registry.deinit();
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 2, .metrics_addr = loopback, .metrics = &registry });
    defer app.deinit();
    try app.named(.GET, "/hello/:id", "hello.show", helloParam);
    try app.get("/plain", ok);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    try t.expect(server.metricsAddress() != null);
    try t.expect(server.metricsAddress().?.getPort() != 0);
    try t.expect(server.metricsRegistry() == &registry);

    const main = server.address();
    const scrape_addr = server.metricsAddress().?;
    const hello = try request(main, "GET /hello/42 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer t.allocator.free(hello);
    try t.expect(std.mem.find(u8, hello, "42") != null);
    const plain = try request(main, "GET /plain HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer t.allocator.free(plain);
    try t.expect(std.mem.find(u8, plain, "ok") != null);
    const missing = try request(main, "GET /metrics HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer t.allocator.free(missing);
    try t.expect(std.mem.startsWith(u8, missing, "HTTP/1.1 404"));
    try absent(missing, "bazig_");

    const body = try request(scrape_addr, "GET /metrics HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer t.allocator.free(body);
    try t.expect(std.mem.startsWith(u8, body, "HTTP/1.1 200 OK"));
    try present(body, "content-type: text/plain; version=0.0.4; charset=utf-8\r\n");
    try present(body, "bazig_http_requests_total{method=\"GET\",route=\"hello.show\",status=\"200\"} 1\n");
    try present(body, "bazig_http_requests_total{method=\"GET\",route=\"/plain\",status=\"200\"} 1\n");
    try present(body, "bazig_http_request_duration_seconds_bucket{route=\"hello.show\",le=\"+Inf\"} 1\n");
    try present(body, "bazig_http_request_duration_seconds_count{route=\"hello.show\"} 1\n");
    try absent(body, "route=\"/hello/42\"");

    const other = try request(scrape_addr, "GET /other HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer t.allocator.free(other);
    try t.expect(std.mem.startsWith(u8, other, "HTTP/1.1 404"));
    const post = try request(scrape_addr, "POST /metrics HTTP/1.1\r\nHost: t\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    defer t.allocator.free(post);
    try t.expect(std.mem.startsWith(u8, post, "HTTP/1.1 405"));
}

test "an enabled metrics listener owns a registry when the application supplies none" {
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 1, .metrics_addr = loopback });
    defer app.deinit();
    try app.get("/", ok);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    try t.expect(server.metricsRegistry() != null);
    const reply = try request(server.address(), "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer t.allocator.free(reply);
    const body = try request(server.metricsAddress().?, "GET /metrics HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer t.allocator.free(body);
    try present(body, "bazig_http_requests_total{method=\"GET\",route=\"/\",status=\"200\"} 1\n");
}

test "SQLite pool and queries record gauges, timings and failures" {
    var registry = b.metrics.Registry.init(t.allocator, io);
    defer registry.deinit();
    var pool = try sqlite.Pool.init(t.allocator, io, ":memory:", .{ .size = 1, .name = "main", .metrics = &registry });
    defer pool.deinit();
    var conn = try pool.acquire();
    {
        var rows = try conn.db().query("SELECT 1", &.{});
        defer rows.deinit();
        try t.expect(try rows.next());
    }
    try conn.db().exec("CREATE TABLE items(id INTEGER)", &.{});
    const held = try render(&registry);
    defer t.allocator.free(held);
    try present(held, "bazig_db_pool_connections{pool=\"main\",state=\"open\"} 1\n");
    try present(held, "bazig_db_pool_connections{pool=\"main\",state=\"idle\"} 0\n");
    try present(held, "bazig_db_pool_connections{pool=\"main\",state=\"in_use\"} 1\n");
    try present(held, "bazig_db_queries_total{dialect=\"sqlite\",operation=\"query\",result=\"ok\"} 1\n");
    try present(held, "bazig_db_queries_total{dialect=\"sqlite\",operation=\"exec\",result=\"ok\"} 1\n");
    try present(held, "bazig_db_query_duration_seconds_count{dialect=\"sqlite\",operation=\"query\"} 1\n");
    try present(held, "bazig_db_pool_acquire_duration_seconds_count{pool=\"main\"} 1\n");
    try t.expectError(error.PoolExhausted, pool.acquire());
    pool.release(conn);
    const released = try render(&registry);
    defer t.allocator.free(released);
    try present(released, "bazig_db_pool_connections{pool=\"main\",state=\"idle\"} 1\n");
    try present(released, "bazig_db_pool_connections{pool=\"main\",state=\"in_use\"} 0\n");
    try present(released, "bazig_db_pool_acquire_duration_seconds_count{pool=\"main\"} 2\n");
    try present(released, "bazig_db_pool_acquire_failures_total{pool=\"main\"} 1\n");
    conn = try pool.acquire();
    try t.expectError(error.Driver, conn.db().query("SELECT * FROM missing_table", &.{}));
    pool.release(conn);
    const failed = try render(&registry);
    defer t.allocator.free(failed);
    try present(failed, "bazig_db_queries_total{dialect=\"sqlite\",operation=\"query\",result=\"error\"} 1\n");
}

const Job = struct {
    pub const id = "metrics.job";
    pub const version = 1;
    pub const Payload = struct { fail: bool = false };
    pub fn handle(_: *queue.Context, payload: Payload) !void {
        if (payload.fail) return error.JobBroke;
    }
};
const Jobs = queue.Registry(.{Job});

test "queue workers record job outcomes and the depth helper sets gauges" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var out: [2048]u8 = undefined;
    var log: std.Io.Writer = .fixed(&out);
    try @import("bazig_db").migrate(raw.db(), t.allocator, &.{ queue.Sql.schema, queue.workers.schema }, .up, &log);
    var registry = b.metrics.Registry.init(t.allocator, io);
    defer registry.deinit();
    const q = queue.Sql{ .conn = raw.db(), .gpa = t.allocator, .io = io, .clock = services.Clock.system(io) };
    var worker = try queue.Worker(Jobs).init(q, null, .{ .name = "metrics-worker", .metrics = &registry });
    defer worker.deinit();
    try Jobs.dispatch(&q, Job, .{}, .{});
    try worker.run(.{ .stop_when_empty = true });
    try Jobs.dispatch(&q, Job, .{ .fail = true }, .{ .max_attempts = 1 });
    try worker.run(.{ .stop_when_empty = true });
    try q.push(.{ .id = "unknown.job", .version = 1, .bytes = "{}" }, .{});
    try worker.run(.{ .stop_when_empty = true });
    try Jobs.dispatch(&q, Job, .{}, .{});
    try Jobs.dispatch(&q, Job, .{}, .{});
    queue.workers.refreshDepth(&registry, q, &.{"default"});
    const text = try render(&registry);
    defer t.allocator.free(text);
    try present(text, "bazig_queue_job_outcomes_total{queue=\"default\",job_type=\"metrics.job\",outcome=\"completed\"} 1\n");
    try present(text, "bazig_queue_job_outcomes_total{queue=\"default\",job_type=\"metrics.job\",outcome=\"failed\"} 1\n");
    try present(text, "bazig_queue_job_outcomes_total{queue=\"default\",job_type=\"-\",outcome=\"quarantined\"} 1\n");
    try t.expect(std.mem.indexOf(u8, text, "unknown.job") == null);
    try present(text, "bazig_queue_depth{queue=\"default\",state=\"pending\"} 2\n");
    try present(text, "bazig_queue_depth{queue=\"default\",state=\"failed\"} 2\n");
}

fn events(ctx: *b.Context) !void {
    const stream = try ctx.sse() orelse return;
    _ = stream;
}

test "SSE stream counts follow the route gauge from open to closed" {
    var registry = b.metrics.Registry.init(t.allocator, io);
    defer registry.deinit();
    var app = try b.Application.init(t.allocator, .{ .address = loopback, .workers = 2, .metrics = &registry });
    defer app.deinit();
    try app.sse("/events", "events", .{ .max_streams = 4 }, events);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    const zero = try render(&registry);
    defer t.allocator.free(zero);
    try present(zero, "bazig_sse_streams{route=\"events\"} 0\n");
    const stream = try server.address().connect(io, .{ .mode = .stream });
    var wbuf: [256]u8 = undefined;
    var out = stream.writer(io, &wbuf);
    try out.interface.writeAll("GET /events HTTP/1.1\r\nHost: t\r\n\r\n");
    try out.interface.flush();
    var rbuf: [512]u8 = undefined;
    var in = stream.reader(io, &rbuf);
    const status = try in.interface.takeDelimiterInclusive('\n');
    try t.expectEqualStrings("HTTP/1.1 200 OK\r\n", status);
    for (0..500) |_| {
        if (server.streams.?.count() == 1) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try t.expectEqual(1, server.streams.?.count());
    const open = try render(&registry);
    defer t.allocator.free(open);
    try present(open, "bazig_sse_streams{route=\"events\"} 1\n");
    stream.close(io);
    for (0..500) |_| {
        if (server.streams.?.count() == 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try t.expectEqual(0, server.streams.?.count());
    const closed = try render(&registry);
    defer t.allocator.free(closed);
    try present(closed, "bazig_sse_streams{route=\"events\"} 0\n");
}
