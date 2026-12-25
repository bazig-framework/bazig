const std = @import("std");
const t = std.testing;
const b = @import("bazig");
const svc = @import("bazig_services");

test "wall adjustments leave elapsed time intact" {
    var fake = svc.FakeClock.init(12345);
    const clock = fake.clock();
    try fake.advance(30);
    try t.expectEqual(12375, clock.wallMs());
    fake.setWall(1);
    try t.expectEqual(30, clock.monotonicMs());
    try t.expectEqual(1, clock.wallMs());
    fake.setWall(std.math.maxInt(i64));
    try t.expectError(error.ClockOverflow, fake.advance(1));
    try t.expectEqual(30, clock.monotonicMs());
    const real = svc.Clock.system(t.io);
    try t.expect(real.wallMs() > 0);
    try t.expect(real.monotonicMs() <= real.monotonicMs());
}

test "typed budgets validate env and execution memory is reusable" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("BAZIG_EXECUTION_BYTES", "16");
    const cfg = try svc.Limits.fromEnv(&env);
    var space = try svc.Execution.init(t.allocator, cfg);
    defer space.deinit();
    _ = try space.allocator().alloc(u8, 16);
    try t.expectError(error.OutOfMemory, space.allocator().alloc(u8, 1));
    space.reset();
    _ = try space.allocator().alloc(u8, 16);
    try env.put("BAZIG_EXECUTION_BYTES", "0");
    try t.expectError(error.InvalidExecutionBytes, svc.Limits.fromEnv(&env));
    try env.put("BAZIG_CONCURRENCY", "-3");
    try env.put("BAZIG_EXECUTION_BYTES", "64");
    try t.expectError(error.InvalidConcurrency, svc.Limits.fromEnv(&env));
}

const History = struct {
    bytes: [32]u8 = undefined,
    n: usize = 0,
    fn log(self: *History, c: u8) void {
        self.bytes[self.n] = c;
        self.n += 1;
    }
    fn expect(self: *History, expected: []const u8) !void {
        try t.expectEqualStrings(expected, self.bytes[0..self.n]);
    }
};
const Probe = struct {
    pub const Config = struct {
        history: *History,
        id: u8,
        pub fn validate(c: Config) !void {
            if (c.id == 0) return error.BadId;
        }
    };
    config: Config,
    mem: []u8,
    gpa: std.mem.Allocator,
    pub fn init(rt: svc.Runtime, c: Config) !Probe {
        if (c.id == 'x') return error.OpenFailed;
        const mem = try rt.gpa.alloc(u8, 10);
        c.history.log(c.id);
        return .{ .config = c, .mem = mem, .gpa = rt.gpa };
    }
    pub fn deinit(self: *Probe) void {
        self.config.history.log(std.ascii.toUpper(self.config.id));
        self.gpa.free(self.mem);
    }
};
const Client = struct {
    pub const Config = void;
    pub const Dependencies = struct { secondary: *Probe };
    store: *Probe,
    pub fn init(_: svc.Runtime, _: void, deps: Dependencies) !Client {
        deps.secondary.config.history.log('c');
        return .{ .store = deps.secondary };
    }
    pub fn deinit(self: *Client) void {
        self.store.config.history.log('C');
    }
};
const Layout = struct {
    primary: svc.Service(Probe),
    secondary: svc.Service(Probe),
    client: svc.Service(Client) = .{ .config = {}, .lazy = true },
};
const Services = svc.Registry(Layout);
fn layout(history: *History) Layout {
    return .{ .primary = .{ .config = .{ .history = history, .id = 'a' }, .is_default = true }, .secondary = .{ .config = .{ .history = history, .id = 'b' }, .lazy = true } };
}
fn lifetime(gpa: std.mem.Allocator) !void {
    var h: History = .{};
    var services: Services = undefined;
    try services.start(svc.Runtime.init(gpa, t.io), layout(&h));
    defer services.deinit();
    try h.expect("a");
    try t.expect(try services.get(.primary) == try services.default(Probe));
    try t.expectError(error.UnknownService, services.named(Probe, "client"));
    try t.expectError(error.UnknownService, services.named(Probe, "missing"));
    const client = try services.get(.client);
    try t.expect(client.store == try services.named(Probe, "secondary"));
    try h.expect("abc");
}
test "typed names, defaults and lazy dependencies clean up on OOM" {
    try t.checkAllAllocationFailures(t.allocator, lifetime, .{});
}
test "invalid lazy config and conflicting defaults fail before initialization, partial startup unwinds" {
    var h: History = .{};
    var services: Services = undefined;
    const rt = svc.Runtime.init(t.allocator, t.io);
    var cfg = layout(&h);
    cfg.secondary.config.id = 0;
    try t.expectError(error.BadId, services.start(rt, cfg));
    cfg.secondary.config.id = 'x';
    cfg.secondary.is_default = true;
    try t.expectError(error.DuplicateDefault, services.start(rt, cfg));
    try h.expect("");
    cfg.secondary.is_default = false;
    cfg.client.lazy = false;
    try t.expectError(error.OpenFailed, services.start(rt, cfg));
    try h.expect("aA");
}

fn access(services: *Services) !*Client {
    return services.get(.client);
}
fn show(ctx: *b.Context) !void {
    const services = try ctx.service(Services);
    const client = try services.get(.client);
    try ctx.text(&.{client.store.config.id});
}
test "concurrent first use initializes once, HTTP borrows the same instance, reverse shutdown" {
    var h: History = .{};
    var services: Services = undefined;
    {
        try services.start(svc.Runtime.init(t.allocator, t.io), layout(&h));
        defer services.deinit();
        var future = try t.io.concurrent(access, .{&services});
        defer _ = future.cancel(t.io) catch {};
        const other = try access(&services);
        try t.expect(other == try future.await(t.io));
        var app = try b.Application.init(t.allocator, .{});
        defer app.deinit();
        try app.provide(&services);
        try app.named(.GET, "/", "show", show);
        app.finalize();
        var res = try b.testing.Client.init(&app, t.allocator, t.io).get("/");
        defer res.deinit();
        try t.expectEqualStrings("b", res.body);
        try h.expect("abc");
    }
    try h.expect("abcCBA");
}

test "first lazy open failure can retry, no implicit default, primitive config" {
    const Counter = struct {
        pub const Config = *u8;
        pub fn init(_: svc.Runtime, count: Config) !@This() {
            count.* += 1;
            if (count.* == 1) return error.Transient;
            return .{};
        }
        pub fn deinit(_: *@This()) void {}
    };
    var attempts: u8 = 0;
    var services: svc.Registry(struct { counter: svc.Service(Counter) }) = undefined;
    try services.start(svc.Runtime.init(t.allocator, t.io), .{ .counter = .{ .lazy = true, .config = &attempts } });
    defer services.deinit();
    try t.expectError(error.NoDefault, services.default(Counter));
    try t.expectError(error.Transient, services.get(.counter));
    _ = try services.get(.counter);
    _ = try services.get(.counter);
    try t.expectEqual(2, attempts);
}

const Dependency = struct {
    state: svc.health.State = .ok,
    fail: ?anyerror = null,
    hang: bool = false,
    pub fn health(self: *Dependency, io: std.Io, detail: *std.Io.Writer) !svc.health.State {
        if (self.hang) try io.sleep(.fromSeconds(30), .awake);
        if (self.fail) |err| return err;
        try detail.writeAll("pool 2/8 \"busy\"\nnext");
        return self.state;
    }
};

test "health aggregates critical, optional, failing and timed-out checks" {
    var db_ok: Dependency = .{};
    var cache: Dependency = .{ .fail = error.ConnectionRefused };
    var mail: Dependency = .{ .state = .degraded };
    var slow: Dependency = .{ .hang = true };
    var out: [4]svc.health.Outcome = undefined;
    const clock = svc.Clock.system(t.io);

    var report = try svc.health.run(t.io, clock, &.{.of("db", Dependency, &db_ok, .{})}, &out);
    try t.expectEqual(.ok, report.status);
    try t.expectEqualStrings("pool 2/8 \"busy\"\nnext", report.outcomes[0].detail());

    report = try svc.health.run(t.io, clock, &.{ .of("db", Dependency, &db_ok, .{}), .of("cache", Dependency, &cache, .{ .critical = false }), .of("mail", Dependency, &mail, .{}) }, &out);
    try t.expectEqual(.degraded, report.status);
    try t.expect(report.ready());
    try t.expectEqual(.down, report.outcomes[1].state);
    try t.expectEqualStrings("ConnectionRefused", report.outcomes[1].detail());

    report = try svc.health.run(t.io, clock, &.{ .of("db", Dependency, &db_ok, .{}), .of("slow", Dependency, &slow, .{ .timeout_ms = 20 }) }, &out);
    try t.expectEqual(.down, report.status);
    try t.expect(!report.ready());
    try t.expectEqualStrings("Timeout", report.outcomes[1].detail());
    try t.expect(report.outcomes[1].duration_ms < 5_000);

    try t.expectError(error.TooManyChecks, svc.health.run(t.io, clock, &.{ .of("a", Dependency, &db_ok, .{}), .of("b", Dependency, &db_ok, .{}) }, out[0..1]));
    try t.expectError(error.InvalidCheck, svc.health.run(t.io, clock, &.{.of("a", Dependency, &db_ok, .{ .timeout_ms = 0 })}, &out));
}

test "health command writes text and JSON, fails when down, and HTTP hides details" {
    var db_ok: Dependency = .{};
    var cache: Dependency = .{ .fail = error.ConnectionRefused };
    const clock = svc.Clock.system(t.io);
    const checks = [_]svc.health.Check{ .of("db", Dependency, &db_ok, .{}), .of("cache", Dependency, &cache, .{ .critical = false }) };
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try svc.health.command(t.io, clock, &checks, &.{"health"}, &w);
    try t.expect(std.mem.startsWith(u8, w.buffered(), "status=degraded\ncheck=db state=ok critical=true duration_ms="));
    // Details are quoted so a check cannot forge extra report lines.
    try t.expect(std.mem.indexOf(u8, w.buffered(), "detail=\"pool 2/8 \\\"busy\\\"\\nnext\"\n") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "check=cache state=down critical=false") != null);

    w = .fixed(&buf);
    try svc.health.command(t.io, clock, &checks, &.{ "health", "--json" }, &w);
    var parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try t.expectEqualStrings("degraded", parsed.value.object.get("status").?.string);
    const cache_json = parsed.value.object.get("checks").?.array.items[1].object;
    try t.expectEqualStrings("ConnectionRefused", cache_json.get("detail").?.string);

    const down = [_]svc.health.Check{.of("cache", Dependency, &cache, .{})};
    w = .fixed(&buf);
    try t.expectError(error.Unhealthy, svc.health.command(t.io, clock, &down, &.{"health"}, &w));
    try t.expect(std.mem.startsWith(u8, w.buffered(), "status=down\n"));
    try t.expectError(error.InvalidOption, svc.health.command(t.io, clock, &down, &.{ "health", "--yaml" }, &w));
    try t.expectError(error.UnknownCommand, svc.health.command(t.io, clock, &down, &.{"status"}, &w));

    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.named(.GET, "/live", "live", Ready.live);
    try app.named(.GET, "/ready", "ready", Ready.ready);
    try app.named(.GET, "/ops/health", "ops", Ready.details);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    var res = try client.get("/live");
    defer res.deinit();
    try res.expectStatus(.ok);
    try res.expectBody("{\"status\":\"ok\"}");
    var ready = try client.get("/ready");
    defer ready.deinit();
    try ready.expectStatus(.service_unavailable);
    try ready.expectBody("{\"status\":\"down\"}");
    try t.expectEqualStrings("no-store", ready.header("cache-control").?);
    var ops = try client.get("/ops/health");
    defer ops.deinit();
    try ops.expectBody("{\"status\":\"down\",\"checks\":[{\"name\":\"cache\",\"state\":\"down\",\"critical\":true}]}");
}

const Ready = struct {
    var cache: Dependency = .{ .fail = error.ConnectionRefused };
    fn live(ctx: *b.Context) !void {
        try svc.health.live(ctx);
    }
    fn report(ctx: *b.Context, out: []svc.health.Outcome) !svc.health.Report {
        return svc.health.run(ctx.io, .system(ctx.io), &.{.of("cache", Dependency, &cache, .{})}, out);
    }
    fn ready(ctx: *b.Context) !void {
        var out: [1]svc.health.Outcome = undefined;
        try svc.health.respond(ctx, try report(ctx, &out), .status);
    }
    fn details(ctx: *b.Context) !void {
        var out: [1]svc.health.Outcome = undefined;
        try svc.health.respond(ctx, try report(ctx, &out), .checks);
    }
};

const Secrets = struct {
    host: []const u8 = "db.internal",
    port: u16 = 5432,
    password: []const u8 = "hunter2",
    api_key: ?[]const u8 = "k-123",
    session_secret: ?[]const u8 = null,
    url: []const u8 = "postgres://app:pa55@db.internal:5432/app?sslmode=require",
    replicas: []const []const u8 = &.{ "mysql://ro:pw@r1/app", "https://cdn.example/x@y" },
    mode: enum { strict, lax } = .strict,
    nested: struct { token: []const u8 = "t", retries: u8 = 3 } = .{},
    hook: ?*const fn () void = null,
};

test "redacted configuration hides secrets and URL passwords" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{svc.redacted(Secrets{})});
    try t.expectEqualStrings(
        \\{"host":"db.internal","port":5432,"password":"[redacted]","api_key":"[redacted]","session_secret":null,"url":"postgres://app:[redacted]@db.internal:5432/app?sslmode=require","replicas":["mysql://ro:[redacted]@r1/app","https://cdn.example/x@y"],"mode":"strict","nested":{"token":"[redacted]","retries":3}}
    , w.buffered());
}

test "correlation IDs are validated and generated as random hex" {
    try t.expect(svc.correlation.valid("req-42:a.b_c"));
    for ([_][]const u8{ "", "a b", "a\r\nb", "é", &@as([65]u8, @splat('a')) }) |bad| try t.expect(!svc.correlation.valid(bad));
    var a: [24]u8 = undefined;
    var c: [24]u8 = undefined;
    const first = svc.correlation.generate(t.io, &a);
    try t.expect(svc.correlation.valid(first));
    try t.expect(!std.mem.eql(u8, first, svc.correlation.generate(t.io, &c)));
}

const Traced = struct {
    var seen: [64]u8 = undefined;
    var seen_len: usize = 0;
    var logged: [64]u8 = undefined;
    var logged_len: usize = 0;
    fn show(ctx: *b.Context) !void {
        @memcpy(seen[0..ctx.correlation_id.len], ctx.correlation_id);
        seen_len = ctx.correlation_id.len;
        try ctx.text("ok");
    }
    fn log(record: b.Config.RequestLog) void {
        @memcpy(logged[0..record.correlation_id.len], record.correlation_id);
        logged_len = record.correlation_id.len;
    }
    fn expectSame(expected: ?[]const u8) !void {
        try t.expectEqualStrings(seen[0..seen_len], logged[0..logged_len]);
        if (expected) |id| try t.expectEqualStrings(id, seen[0..seen_len]) else {
            try t.expectEqual(24, seen_len);
            try t.expect(svc.correlation.valid(seen[0..seen_len]));
        }
    }
};

test "requests carry a correlation ID to handlers and the access log" {
    for ([_]bool{ false, true }) |adopt| {
        var app = try b.Application.init(t.allocator, .{ .access_log = Traced.log, .adopt_correlation = adopt });
        defer app.deinit();
        try app.named(.GET, "/", "show", Traced.show);
        app.finalize();
        const client = b.testing.Client.init(&app, t.allocator, t.io);
        var res = try client.request(.GET, "/", "", &.{.{ .name = "x-correlation-id", .value = "edge-1" }});
        res.deinit();
        try Traced.expectSame(if (adopt) "edge-1" else null);
        var bad = try client.request(.GET, "/", "", &.{.{ .name = "x-correlation-id", .value = "bad id" }});
        bad.deinit();
        try Traced.expectSame(null);
    }
}

fn replyOnce(listener: *std.Io.net.Server, io: std.Io) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var rbuf: [1024]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    while (try reader.interface.takeDelimiter('\n')) |line| if (std.mem.eql(u8, line, "\r")) break;
    _ = try reader.interface.take("body".len);
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok");
    _ = try reader.interface.discardRemaining();
}

test "the HTTP client keeps the connection after a request with a body" {
    const io = t.io;
    var listener = try (try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    var server = try io.concurrent(replyOnce, .{ &listener, io });
    defer server.cancel(io) catch {};
    var client: svc.HttpClient = .{ .allocator = t.allocator, .io = io };
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{listener.socket.address.getPort()});
    {
        var req = try client.request(.POST, try .parse(url), .{});
        defer req.deinit();
        var body = "body".*;
        try req.sendBodyComplete(&body);
        _ = try req.receiveHead(&.{});
    }
    try t.expectEqual(1, client.connection_pool.free_len);
}
