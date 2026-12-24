const std = @import("std");
const Io = std.Io;
const bazig = @import("bazig");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const pg = @import("bazig_postgres");
const storage = @import("bazig_storage");
const cache = @import("bazig_cache");
const queue = @import("bazig_queue");
const mail = @import("bazig_mail");
const notifications = @import("bazig_notifications");
const scheduler = @import("bazig_scheduler");
const services = @import("bazig_services");
const redis = @import("bazig_redis");
const app = @import("app.zig");
const contracts = @import("contracts.zig");

pub const max_notification_streams = 32;

pub const Hub = struct {
    mutex: Io.Mutex = .init,
    streams: [max_notification_streams]bazig.sse.Stream = undefined,
    len: usize = 0,
    next: usize = 0,

    pub fn add(h: *Hub, io: Io, stream: bazig.sse.Stream) void {
        h.mutex.lockUncancelable(io);
        defer h.mutex.unlock(io);
        if (h.len < h.streams.len) {
            h.streams[h.len] = stream;
            h.len += 1;
        } else {
            h.streams[h.next] = stream;
            h.next = (h.next + 1) % h.streams.len;
        }
    }

    pub fn broadcast(h: *Hub, io: Io, data: []const u8) void {
        h.mutex.lockUncancelable(io);
        defer h.mutex.unlock(io);
        var i: usize = 0;
        while (i < h.len) {
            h.streams[i].send(.{ .event = "notification", .data = data }) catch |err| switch (err) {
                error.StreamClosed => {
                    h.len -= 1;
                    h.streams[i] = h.streams[h.len];
                    continue;
                },
                else => {},
            };
            i += 1;
        }
    }
};

const DbConn = db.Conn;

pub const Conn = union(enum) {
    sqlite: sqlite.Connection,
    postgres: pg.Connection,

    pub fn db(c: Conn) DbConn {
        return switch (c) {
            inline else => |x| x.db(),
        };
    }

    pub fn close(c: *Conn) void {
        switch (c.*) {
            inline else => |*x| x.close(),
        }
    }
};

pub const Pool = union(enum) {
    sqlite: sqlite.Pool,
    postgres: pg.Pool,

    pub fn deinit(p: *Pool) void {
        switch (p.*) {
            inline else => |*x| x.deinit(),
        }
    }

    pub fn acquire(p: *Pool) !Conn {
        return switch (p.*) {
            .sqlite => |*x| .{ .sqlite = try x.acquire() },
            .postgres => |*x| .{ .postgres = try x.acquire() },
        };
    }

    pub fn release(p: *Pool, c: Conn) void {
        switch (p.*) {
            .sqlite => |*x| x.release(c.sqlite),
            .postgres => |*x| x.release(c.postgres),
        }
    }
};

/// It outlives the server.
pub const State = struct {
    pool: Pool,
    io: Io,
    disk: storage.Disk,
    reads: *app.Reads,
    clock: services.Clock,
    gpa: std.mem.Allocator,
    admin_token: []const u8,
    upload_dir: []const u8,
    hub: Hub = .{},
};

pub fn register(a: *bazig.Application, state: *State) !void {
    try a.provide(state);
    try a.operation(contracts.get_article, show);
    try a.operation(contracts.create_article, create);
    try a.uploadOperation(contracts.upload_asset, .{ .max_bytes = app.max_asset_bytes + 4096, .temp_dir = state.upload_dir }, upload);
    try a.operation(contracts.publish_article, publish);
    try a.get("/", notificationsPage);
    try a.sse("/notifications/stream", "notifications.stream", .{ .max_streams = max_notification_streams }, notificationStream);
    try a.get("/health/live", live);
    try a.get("/health/ready", ready);
}

const notifications_html =
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Services live notifications</title>
    \\<style>
    \\body{font-family:system-ui,sans-serif;max-width:40rem;margin:3rem auto;padding:0 1rem;line-height:1.5}
    \\.badge{display:inline-block;min-width:1.5rem;padding:.1rem .5rem;border-radius:999px;background:#1d4ed8;color:#fff;text-align:center;font-variant-numeric:tabular-nums}
    \\</style>
    \\</head>
    \\<body>
    \\<main>
    \\<h1>Article notifications</h1>
    \\<p>Notifications delivered live: <span class="badge" id="badge" data-testid="notification-badge" role="status" aria-live="polite">0</span></p>
    \\<ul id="events" data-testid="notification-events"></ul>
    \\</main>
    \\<script>
    \\const badge = document.getElementById("badge");
    \\const list = document.getElementById("events");
    \\const source = new EventSource("/notifications/stream");
    \\source.addEventListener("ready", () => { document.body.dataset.stream = "ready"; });
    \\source.addEventListener("notification", (event) => {
    \\  badge.textContent = String(Number(badge.textContent) + 1);
    \\  const item = document.createElement("li");
    \\  try { const data = JSON.parse(event.data); item.textContent = data.title + " (#" + data.user_id + ")"; }
    \\  catch { item.textContent = event.data; }
    \\  list.appendChild(item);
    \\});
    \\</script>
    \\</body>
    \\</html>
;

fn notificationsPage(ctx: *bazig.Context) !void {
    try ctx.html(notifications_html);
}

fn notificationStream(ctx: *bazig.Context) !void {
    const s = try ctx.service(State);
    const stream = try ctx.sse() orelse return;
    stream.send(.{ .event = "ready", .data = "ok" }) catch return;
    s.hub.add(ctx.io, stream);
}

fn redisConfigFromEnv(env: *const std.process.Environ.Map) !?redis.Config {
    const host = env.get("REDIS_HOST") orelse return null;
    const port = if (env.get("REDIS_PORT")) |raw| try std.fmt.parseInt(u16, raw, 10) else 6379;
    return .{ .host = host, .port = port, .password = env.get("REDIS_PASSWORD") };
}

fn subscriberLoop(hub: *Hub, cfg: redis.Config, gpa: std.mem.Allocator, io: Io) void {
    var delay_ms: u32 = 250;
    while (true) {
        if (redis.Subscriber.open(gpa, io, cfg, &.{app.notify_channel})) |opened| {
            var subscriber = opened;
            defer subscriber.deinit();
            delay_ms = 250;
            while (true) {
                var message = subscriber.next(gpa) catch |err| {
                    if (err == error.Canceled) return;
                    std.log.warn("services: Redis subscriber lost: {t}", .{err});
                    break;
                };
                defer message.deinit();
                hub.broadcast(io, message.payload);
            }
        } else |err| {
            if (err == error.Canceled) return;
            std.log.warn("services: Redis subscribe failed: {t}", .{err});
        }
        var jitter: [2]u8 = undefined;
        io.random(&jitter);
        io.sleep(.fromMilliseconds(delay_ms + std.mem.readInt(u16, &jitter, .little) % delay_ms), .awake) catch return;
        delay_ms = @min(delay_ms * 2, 15_000);
    }
}

fn isAuthorized(ctx: *const bazig.Context, s: *State) bool {
    const given = ctx.header("Authorization") orelse "";
    const prefix = "Bearer ";
    if (s.admin_token.len >= 32 and std.mem.startsWith(u8, given, prefix) and given.len - prefix.len == s.admin_token.len) {
        var diff: u8 = 0;
        for (given[prefix.len..], s.admin_token) |x, y| diff |= x ^ y;
        if (diff == 0) return true;
    }
    return false;
}

fn unauthorized() bazig.contract.ProblemDetails {
    return .{ .detail = "Admin token required" };
}

fn notFound() bazig.contract.ProblemDetails {
    return .{ .detail = "No such article" };
}

fn show(ctx: *bazig.Context, in: contracts.get_article.Input) !contracts.get_article.Response {
    if (in.params.id <= 0) return .{ .not_found = notFound() };
    const s = try ctx.service(State);
    const conn = try s.pool.acquire();
    defer s.pool.release(conn);
    var hit = false;
    const json = try app.readArticle(conn.db(), s.reads, s.gpa, in.params.id, &hit) orelse return .{ .not_found = notFound() };
    defer s.gpa.free(json);
    const article = std.json.parseFromSliceLeaky(contracts.Article, ctx.allocator(), json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCachedArticle,
    };
    return .{ .ok = article };
}

fn create(ctx: *bazig.Context, in: contracts.create_article.Input) !contracts.create_article.Response {
    const s = try ctx.service(State);
    if (!isAuthorized(ctx, s)) return .{ .unauthorized = unauthorized() };
    const conn = try s.pool.acquire();
    defer s.pool.release(conn);
    const id = try app.createArticle(conn.db(), in.body.title);
    return .{ .created = .{
        .id = id,
        .title = in.body.title,
        .published = false,
        .assets = 0,
        .processed = 0,
    } };
}

fn upload(ctx: *bazig.Context, in: contracts.upload_asset.Input) !contracts.upload_asset.Response {
    const s = try ctx.service(State);
    if (!isAuthorized(ctx, s)) return .{ .unauthorized = unauthorized() };
    if (in.params.id <= 0) return .{ .not_found = notFound() };
    const file = in.body.file orelse return .{ .unprocessable_entity = .{ .detail = "Asset file required" } };
    const handle = try Io.Dir.cwd().openFile(ctx.io, file.path, .{});
    defer handle.close(ctx.io);
    var buf: [16384]u8 = undefined;
    var reader = handle.reader(ctx.io, &buf);
    const asset = app.storeAsset(s, in.params.id, &reader.interface, ctx.correlation_id) catch |err| switch (err) {
        error.ArticleNotFound => return .{ .not_found = notFound() },
        else => return err,
    };
    return .{ .accepted = .{ .asset = asset } };
}

fn publish(ctx: *bazig.Context, in: contracts.publish_article.Input) !contracts.publish_article.Response {
    const s = try ctx.service(State);
    if (!isAuthorized(ctx, s)) return .{ .unauthorized = unauthorized() };
    if (in.params.id <= 0) return .{ .not_found = notFound() };
    const conn = try s.pool.acquire();
    defer s.pool.release(conn);
    const q = queue.Sql{ .conn = conn.db(), .gpa = s.gpa, .io = ctx.io, .clock = s.clock };
    if (!try app.publish(q, s.reads, s.gpa, in.params.id, ctx.correlation_id)) return .{ .not_found = .{ .detail = "No such draft" } };
    return .{ .accepted = .{ .published = in.params.id } };
}

fn live(ctx: *bazig.Context) !void {
    try services.health.live(ctx);
}

fn ready(ctx: *bazig.Context) !void {
    const s = try ctx.service(State);
    var probe: Probe = .{ .pool = &s.pool };
    const checks = [_]services.health.Check{.of("database", Probe, &probe, .{})};
    var outcomes: [checks.len]services.health.Outcome = undefined;
    try services.health.respond(ctx, try services.health.run(ctx.io, s.clock, &checks, &outcomes), .status);
}

fn collectQueue(ptr: *anyopaque, registry: *bazig.metrics.Registry) void {
    const state: *State = @ptrCast(@alignCast(ptr));
    const conn = state.pool.acquire() catch return;
    defer state.pool.release(conn);
    const q = queue.Sql{ .conn = conn.db(), .gpa = state.gpa, .io = state.io, .clock = state.clock };
    queue.workers.refreshDepth(registry, q, &.{ "media", "events", "notify" });
}

/// Borrows a pooled connection for one query.
const Probe = struct {
    pool: *Pool,
    pub fn health(p: *Probe, _: Io, _: *Io.Writer) !services.health.State {
        const conn = try p.pool.acquire();
        defer p.pool.release(conn);
        var rows = try conn.db().query("SELECT 1", &.{});
        defer rows.deinit();
        return if (try rows.next()) .ok else .down;
    }
};

pub fn main(init: std.process.Init) !void {
    var env = try bazig.Config.loadEnv(init);
    defer env.deinit();
    var config = try bazig.Config.fromEnv(&env);
    config.access_log = bazig.RequestLog.stderr;
    const path = env.get("DB_DATABASE") orelse "storage/services.sqlite";
    const storage_path = env.get("STORAGE_DIR") orelse "storage/assets";
    const io = init.io;
    const gpa = init.gpa;
    const clock = services.Clock.system(io);
    var registry = bazig.metrics.Registry.init(gpa, io);
    defer registry.deinit();
    if (config.metrics_addr != null) config.metrics = &registry;

    var buffer: [1024]u8 = undefined;
    var output: Io.File.Writer = .init(.stdout(), io, &buffer);
    const out = &output.interface;
    defer out.flush() catch {};
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    try Io.Dir.cwd().createDirPath(io, storage_path);
    const storage_dir = try Io.Dir.cwd().openDir(io, storage_path, .{});
    defer storage_dir.close(io);
    var local = storage.Local{ .dir = storage_dir, .io = io };

    var log = mail.Log{ .out = out };
    var smtp: mail.Smtp = undefined;
    var mailer = mail.Mailer{ .transport = log.transport(), .from = .{ .email = env.get("MAIL_FROM_ADDRESS") orelse "services@example.test" } };
    if (env.get("MAIL_HOST")) |host| {
        smtp = .{
            .host = host,
            .port = try std.fmt.parseInt(u16, env.get("MAIL_PORT") orelse "1025", 10),
            .security = std.meta.stringToEnum(mail.Smtp.Security, env.get("MAIL_SECURITY") orelse "none") orelse return error.InvalidMailSecurity,
            .username = env.get("MAIL_USERNAME"),
            .password = env.get("MAIL_PASSWORD"),
            .connection_allocator = gpa,
        };
        mailer.transport = smtp.transport();
    }

    const redis_cfg = try redisConfigFromEnv(&env);
    const db_url = env.get("DB_URL");
    if (args.len >= 2 and !std.mem.eql(u8, args[1], "routes")) {
        var raw: Conn = if (db_url) |url| blk: {
            var cfg = try pg.Config.parseUrl(gpa, url);
            defer cfg.deinit(gpa);
            break :blk .{ .postgres = try pg.Connection.connect(gpa, io, cfg) };
        } else .{ .sqlite = try sqlite.Connection.open(try init.arena.allocator().dupeSentinel(u8, path, 0), .{}) };
        defer raw.close();
        command(.{ .conn = raw.db(), .gpa = gpa, .io = io, .clock = clock, .disk = local.disk(), .mailer = &mailer, .redis_cfg = redis_cfg }, args[1..], out) catch |err| {
            out.print("error: {t}\n", .{err}) catch {};
            out.flush() catch {};
            std.process.exit(1);
        };
        return;
    }

    var reads: app.Reads = .{ .store = try cache.Memory.init(gpa, io, clock, .{ .max_entries = 1024, .max_bytes = 4 * 1024 * 1024 }) };
    defer reads.store.deinit();
    var state: State = .{
        .pool = if (db_url) |url| blk: {
            var cfg = try pg.Config.parseUrl(gpa, url);
            defer cfg.deinit(gpa);
            break :blk .{ .postgres = try pg.Pool.init(gpa, io, cfg, .{ .size = config.workers, .name = "services", .metrics = config.metrics }) };
        } else .{ .sqlite = try sqlite.Pool.init(gpa, io, path, .{ .size = config.workers, .name = "services", .metrics = config.metrics }) },
        .io = io,
        .disk = local.disk(),
        .reads = &reads,
        .clock = clock,
        .gpa = gpa,
        .admin_token = env.get("ADMIN_TOKEN") orelse "",
        .upload_dir = env.get("UPLOAD_TMP") orelse "storage/uploads",
    };
    defer state.pool.deinit();
    if (config.metrics) |m| try m.addCollector(&state, collectQueue);
    var server_app = try bazig.Application.init(gpa, config);
    defer server_app.deinit();
    try register(&server_app, &state);
    server_app.finalize();
    if (args.len == 2) return server_app.writeRoutes(out);

    // Start the server first so the subscriber task, which sends into its stream pool, stops before the pool is freed.
    const server = try bazig.Server.start(&server_app, io);
    defer server.deinit();

    var subscriber_task: ?Io.Future(void) = null;
    if (redis_cfg) |cfg| subscriber_task = try io.concurrent(subscriberLoop, .{ &state.hub, cfg, gpa, io });
    defer if (subscriber_task) |*task| {
        _ = task.cancel(io);
    };

    try out.print("http://{f}\n", .{server.address()});
    try out.flush();
    try bazig.shutdown.wait(io, .{ .stdin = !std.mem.eql(u8, env.get("APP_ENV") orelse "production", "production") });
}

pub const Env = struct {
    conn: db.Conn,
    gpa: std.mem.Allocator,
    io: Io,
    clock: services.Clock,
    disk: storage.Disk,
    mailer: *const mail.Mailer,
    redis_cfg: ?redis.Config = null,
};

pub fn command(e: Env, args: []const []const u8, out: *Io.Writer) !void {
    const cmd = args[0];
    const q = queue.Sql{ .conn = e.conn, .gpa = e.gpa, .io = e.io, .clock = e.clock };
    var inbox = notifications.Inbox{ .conn = e.conn, .clock = e.clock };
    const channels = [_]notifications.Channel{inbox.channel()};
    const dispatcher = notifications.Dispatcher{ .mailer = e.mailer, .channels = &channels };
    if (std.mem.eql(u8, cmd, "migrate")) return db.migrate(e.conn, e.gpa, &app.migrations, .up, out);
    if (std.mem.eql(u8, cmd, "seed")) {
        const id = try app.createArticle(e.conn, "Background services");
        try app.subscribe(e.conn, 7, "ada@example.test");
        return out.print("article={d} subscriber=7\n", .{id});
    }
    if (std.mem.eql(u8, cmd, "notify:work")) {
        var worker = try queue.Worker(app.NotifyJobs).init(q, @constCast(&dispatcher), .{ .name = "notify-1", .queues = &.{.{ .name = "notify" }}, .observe = queue.workers.JobLog.stderr });
        defer worker.deinit();
        var forwarded: [8][]const u8 = undefined;
        if (args.len > forwarded.len) return error.InvalidOption;
        forwarded[0] = "queue:work";
        @memcpy(forwarded[1..args.len], args[1..]);
        return worker.command(forwarded[0..args.len], out);
    }
    if (std.mem.startsWith(u8, cmd, "queue:work") or std.mem.eql(u8, cmd, "queue:status") or std.mem.eql(u8, cmd, "queue:restart")) {
        var redis_pool: ?redis.Pool = null;
        defer if (redis_pool) |*p| p.deinit();
        if (std.mem.startsWith(u8, cmd, "queue:work")) if (e.redis_cfg) |cfg| {
            redis_pool = try redis.Pool.init(e.gpa, e.io, cfg, .{ .size = 1 });
        };
        var media: app.Media = .{
            .conn = e.conn,
            .gpa = e.gpa,
            .io = e.io,
            .clock = e.clock,
            .disk = e.disk,
            .dispatcher = &dispatcher,
            .redis = if (redis_pool) |*p| p else null,
        };
        var worker = try queue.Worker(app.MediaJobs).init(q, &media, mediaConfig());
        defer worker.deinit();
        return worker.command(args, out);
    }
    if (std.mem.eql(u8, cmd, "queue:failed")) {
        var ids: [50]i64 = undefined;
        for (try app.failedJobs(e.conn, &ids)) |id| {
            var job = try q.inspect(id);
            defer job.deinit();
            try out.print("id={d} queue={s} type={s} attempts={d} code={s}\n", .{ job.id, job.queue_name, job.job_type, job.attempts, job.code });
        }
        return;
    }
    if (std.mem.eql(u8, cmd, "queue:retry")) {
        if (args.len != 2) return error.InvalidOption;
        return q.retry(try std.fmt.parseInt(i64, args[1], 10));
    }
    if (std.mem.eql(u8, cmd, "inbox")) {
        if (args.len != 2) return error.InvalidOption;
        var page = try inbox.list(e.gpa, try std.fmt.parseInt(i64, args[1], 10), .{});
        defer page.deinit();
        for (page.items) |item| try out.print("{d} {s} {s}\n", .{ item.id, item.kind, item.data });
        return;
    }
    var state: Maintenance = .{ .conn = e.conn, .gpa = e.gpa, .clock = e.clock, .disk = e.disk };
    var engine = try scheduler.Engine.init(e.gpa, e.io, e.conn, e.clock, &tasks, .{ .state = &state, .observe = scheduler.TaskLog.stderr });
    defer engine.deinit();
    if (std.mem.startsWith(u8, cmd, "schedule:")) return engine.command(args, out);
    if (std.mem.eql(u8, cmd, "health")) {
        var probe = queue.workers.Health{ .q = q, .worker = "media-1", .stale_ms = 90_000, .queues = &.{ "media", "events", "notify" }, .max_age_ms = 60_000 };
        const checks = [_]services.health.Check{
            .of("media-worker", queue.workers.Health, &probe, .{}),
            .of("scheduler", scheduler.Engine, &engine, .{ .critical = false }),
        };
        return services.health.command(e.io, e.clock, &checks, args, out);
    }
    return error.UnknownCommand;
}

pub fn mediaConfig() queue.workers.Config {
    return .{ .name = "media-1", .queues = &.{ .{ .name = "media", .weight = 2 }, .{ .name = "events" } }, .observe = queue.workers.JobLog.stderr, .classify = classify };
}

fn classify(err: anyerror) queue.Sql.Failure {
    return switch (err) {
        error.AssetMissing, error.FileNotFound => .permanent,
        error.UnknownJob, error.UnknownVersion, error.InvalidPayload => .quarantine,
        else => .retry,
    };
}

pub const Maintenance = struct {
    conn: db.Conn,
    gpa: std.mem.Allocator,
    clock: services.Clock,
    disk: storage.Disk,
};

pub const tasks = [_]scheduler.Task{
    .{ .name = "maintenance", .schedule = .{ .every = .{ .hours = 1 } }, .action = .{ .call = maintain } },
};

fn maintain(ctx: *scheduler.Context) !void {
    const m = ctx.state(Maintenance);
    try app.maintain(m.conn, m.gpa, ctx.io, m.clock, m.disk);
}

test {
    _ = @import("tests.zig");
}
