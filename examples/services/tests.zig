const std = @import("std");
const t = std.testing;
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
const app = @import("app.zig");
const main = @import("main.zig");

const token = "0123456789abcdef0123456789abcdef";
const start_ms = 1_797_418_800_000; // 2026-12-16T10:00:00Z, on the hour

const Fixture = struct {
    tmp: t.TmpDir,
    path: [:0]u8,
    uploads: []u8,
    clock: services.FakeClock,
    local: storage.Local,
    reads: app.Reads,
    state: main.State,
    http: bazig.Application,
    worker_conn: sqlite.Connection,
    fake_mail: mail.Fake,
    mailer: mail.Mailer,
    inbox: notifications.Inbox,
    channels: [1]notifications.Channel,
    dispatcher: notifications.Dispatcher,
    media: app.Media,

    fn init(f: *Fixture) !void {
        f.tmp = t.tmpDir(.{});
        errdefer f.tmp.cleanup();
        const base = try std.fmt.allocPrint(t.allocator, ".zig-cache/tmp/{s}", .{f.tmp.sub_path});
        defer t.allocator.free(base);
        f.path = try std.fmt.allocPrintSentinel(t.allocator, "{s}/services.db", .{base}, 0);
        errdefer t.allocator.free(f.path);
        f.uploads = try std.fmt.allocPrint(t.allocator, "{s}/uploads", .{base});
        errdefer t.allocator.free(f.uploads);
        f.clock = services.FakeClock.init(start_ms);
        f.local = .{ .dir = f.tmp.dir, .io = t.io };
        f.reads = .{ .store = try cache.Memory.init(t.allocator, t.io, f.clock.clock(), .{ .max_entries = 64, .max_bytes = 64 * 1024 }) };
        errdefer f.reads.store.deinit();
        f.worker_conn = try sqlite.Connection.open(f.path, .{});
        errdefer f.worker_conn.close();
        // Sweeps commit thousands of times, and no test loses power.
        try f.worker_conn.db().script("PRAGMA synchronous=OFF");
        var log_buf: [2048]u8 = undefined;
        var log: Io.Writer = .fixed(&log_buf);
        try db.migrate(f.worker_conn.db(), t.allocator, &app.migrations, .up, &log);
        f.state = .{
            .pool = .{ .sqlite = try sqlite.Pool.init(t.allocator, t.io, f.path, .{ .size = 2 }) },
            .io = t.io,
            .disk = f.local.disk(),
            .reads = &f.reads,
            .clock = f.clock.clock(),
            .gpa = t.allocator,
            .admin_token = token,
            .upload_dir = f.uploads,
        };
        errdefer f.state.pool.deinit();
        f.http = try bazig.Application.init(t.allocator, .{});
        errdefer f.http.deinit();
        try main.register(&f.http, &f.state);
        f.http.finalize();
        f.fake_mail = mail.Fake.init(t.allocator, .{});
        f.mailer = .{ .transport = f.fake_mail.transport(), .from = .{ .email = "services@example.test" } };
        f.inbox = .{ .conn = f.worker_conn.db(), .clock = f.clock.clock() };
        f.channels = .{f.inbox.channel()};
        f.dispatcher = .{ .mailer = &f.mailer, .channels = &f.channels };
        f.media = .{ .conn = f.worker_conn.db(), .gpa = t.allocator, .io = t.io, .clock = f.clock.clock(), .disk = f.local.disk(), .dispatcher = &f.dispatcher, .reads = &f.reads };
    }

    fn deinit(f: *Fixture) void {
        f.fake_mail.deinit();
        f.http.deinit();
        f.state.pool.deinit();
        f.worker_conn.close();
        f.reads.store.deinit();
        t.allocator.free(f.uploads);
        t.allocator.free(f.path);
        f.tmp.cleanup();
    }

    fn conn(f: *Fixture) db.Conn {
        return f.worker_conn.db();
    }

    fn q(f: *Fixture) queue.Sql {
        return f.media.jobs();
    }

    fn client(f: *Fixture) bazig.testing.Client {
        return .init(&f.http, t.allocator, t.io);
    }

    fn post(f: *Fixture, path: []const u8, body: []const u8, auth: []const u8) !bazig.testing.Response {
        return f.client().request(.POST, path, body, &.{
            .{ .name = "Content-Type", .value = "multipart/form-data; boundary=B" },
            .{ .name = "Authorization", .value = auth },
        });
    }

    fn workMedia(f: *Fixture) !void {
        var worker = try queue.Worker(app.MediaJobs).init(f.q(), &f.media, quiet(main.mediaConfig()));
        defer worker.deinit();
        try worker.run(.{ .stop_when_empty = true });
    }

    fn workNotify(f: *Fixture) !void {
        var worker = try queue.Worker(app.NotifyJobs).init(f.q(), &f.dispatcher, .{ .name = "notify-1", .queues = &.{.{ .name = "notify" }} });
        defer worker.deinit();
        try worker.run(.{ .stop_when_empty = true });
    }
};

fn quiet(c: queue.workers.Config) queue.workers.Config {
    var copy = c;
    copy.observe = null;
    return copy;
}

const asset_body = "--B\r\nContent-Disposition: form-data; name=\"asset\"; filename=\"cover.txt\"\r\n\r\nhello assets\r\n--B--\r\n";
const bearer = "Bearer " ++ token;

fn article(f: *Fixture, id: i64) ![]u8 {
    var path: [32]u8 = undefined;
    var res = try f.client().get(try std.fmt.bufPrint(&path, "/articles/{d}", .{id}));
    defer res.deinit();
    try res.expectStatus(.ok);
    return t.allocator.dupe(u8, res.body);
}

test "an upload is processed, publication invalidates reads and subscribers are notified" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const id = try app.createArticle(f.conn(), "Background services");
    try app.subscribe(f.conn(), 7, "ada@example.test");

    var up = try f.post("/articles/1/assets", asset_body, bearer);
    defer up.deinit();
    try up.expectStatus(.accepted);
    try t.expectEqual(1, try f.q().pending("media"));

    const before = try article(&f, id);
    defer t.allocator.free(before);
    try t.expectEqualStrings("{\"id\":1,\"title\":\"Background services\",\"published\":false,\"assets\":1,\"processed\":0}", before);

    try f.workMedia();
    const digest = try f.local.disk().get(t.allocator, "processed/1.sha256", 64);
    defer t.allocator.free(digest);
    const expected = std.fmt.bytesToHex(sha256("hello assets"), .lower);
    try t.expectEqualStrings(&expected, digest);
    const processed = try article(&f, id);
    defer t.allocator.free(processed);
    try t.expectEqualStrings("{\"id\":1,\"title\":\"Background services\",\"published\":false,\"assets\":1,\"processed\":1}", processed);
    const cached = try article(&f, id);
    defer t.allocator.free(cached);
    try t.expectEqual(1, f.reads.store.stats().hits);

    var published = try f.post("/articles/1/publish", "", bearer);
    defer published.deinit();
    try published.expectStatus(.accepted);
    const after = try article(&f, id);
    defer t.allocator.free(after);
    try t.expect(std.mem.indexOf(u8, after, "\"published\":true") != null);
    var again = try f.post("/articles/1/publish", "", bearer);
    defer again.deinit();
    try again.expectStatus(.not_found);

    try t.expectEqual(1, try f.q().pending("events"));
    try f.workMedia();
    try t.expectEqual(2, try f.q().pending("notify"));
    try f.workNotify();
    try t.expectEqual(1, try f.inbox.unread(7));
    try f.fake_mail.expectSentTo(app.PublishedMail, "ada@example.test");
    try t.expectEqual(0, try f.q().pending("notify"));
}

test "uploads and publication require the admin token and readiness reports the database" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try app.createArticle(f.conn(), "Draft");
    var denied = try f.post("/articles/1/assets", asset_body, "Bearer wrong");
    defer denied.deinit();
    try denied.expectStatus(.unauthorized);
    var unknown = try f.post("/articles/9/assets", asset_body, bearer);
    defer unknown.deinit();
    try unknown.expectStatus(.not_found);
    try t.expectEqual(0, try f.q().pending("media"));
    var ready = try f.client().get("/health/ready");
    defer ready.deinit();
    try ready.expectStatus(.ok);
    try ready.expectBody("{\"status\":\"ok\"}");
}

test "typed contracts validate input and return localized Problem Details" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const json_ct: std.http.Header = .{ .name = "Content-Type", .value = "application/json" };

    var invalid = try f.client().request(.POST, "/articles", "{\"title\":\"x\"}", &.{json_ct});
    defer invalid.deinit();
    try invalid.expectStatus(.unprocessable_entity);
    try t.expectEqualStrings("application/problem+json", invalid.header("content-type").?);
    try t.expect(std.mem.indexOf(u8, invalid.body, "\"field\":\"title\",\"code\":\"min\"") != null);

    var denied = try f.client().request(.POST, "/articles", "{\"title\":\"Valid title\"}", &.{json_ct});
    defer denied.deinit();
    try denied.expectStatus(.unauthorized);
    try t.expectEqualStrings("application/problem+json", denied.header("content-type").?);
    try t.expect(std.mem.indexOf(u8, denied.body, "\"detail\":\"Admin token required\"") != null);

    var created = try f.client().request(.POST, "/articles", "{\"title\":\"Typed article\"}", &.{ json_ct, .{ .name = "Authorization", .value = bearer } });
    defer created.deinit();
    try created.expectStatus(.created);
    try created.expectBody("{\"id\":1,\"title\":\"Typed article\",\"published\":false,\"assets\":0,\"processed\":0}");

    var shown = try f.client().get("/articles/1");
    defer shown.deinit();
    try shown.expectStatus(.ok);
    try shown.expectBody("{\"id\":1,\"title\":\"Typed article\",\"published\":false,\"assets\":0,\"processed\":0}");

    for ([_][]const u8{ "/articles/0", "/articles/99" }) |path| {
        var missing = try f.client().get(path);
        defer missing.deinit();
        try missing.expectStatus(.not_found);
        try t.expectEqualStrings("application/problem+json", missing.header("content-type").?);
        try t.expect(std.mem.indexOf(u8, missing.body, "\"detail\":\"No such article\"") != null);
    }

    const long_caption: [121]u8 = @splat('x');
    const too_long = try std.fmt.allocPrint(t.allocator, "--B\r\nContent-Disposition: form-data; name=\"caption\"\r\n\r\n{s}\r\n--B\r\nContent-Disposition: form-data; name=\"asset\"; filename=\"a.txt\"\r\n\r\nhi\r\n--B--\r\n", .{&long_caption});
    defer t.allocator.free(too_long);
    var caption = try f.post("/articles/1/assets", too_long, bearer);
    defer caption.deinit();
    try caption.expectStatus(.unprocessable_entity);
    try t.expect(std.mem.indexOf(u8, caption.body, "\"field\":\"caption\",\"code\":\"max\"") != null);

    const no_file = "--B\r\nContent-Disposition: form-data; name=\"caption\"\r\n\r\nnote\r\n--B--\r\n";
    var missing_file = try f.post("/articles/1/assets", no_file, bearer);
    defer missing_file.deinit();
    try missing_file.expectStatus(.unprocessable_entity);
    try t.expect(std.mem.indexOf(u8, missing_file.body, "\"detail\":\"Asset file required\"") != null);
    try t.expectEqual(0, try f.q().pending("media"));

    var forbidden = try f.post("/articles/1/publish", "", "Bearer wrong");
    defer forbidden.deinit();
    try forbidden.expectStatus(.unauthorized);
    try t.expectEqualStrings("application/problem+json", forbidden.header("content-type").?);
}

test "an interrupted worker's job is recovered and a failed job is inspected and retried" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const id = try app.createArticle(f.conn(), "Recovery");
    var reader: Io.Reader = .fixed("first");
    const first = try app.storeAsset(&f.state, id, &reader, "");

    var lease = (try f.q().reserve("media", 60_000)).?;
    lease.deinit();
    try f.workMedia();
    try t.expectEqual(1, try f.q().pending("media"));
    try f.clock.advance(60_001);
    try f.workMedia();
    try t.expectEqual(0, try f.q().pending("media"));
    try t.expect(try processedAt(f.conn(), first));

    reader = .fixed("second");
    const second = try app.storeAsset(&f.state, id, &reader, "");
    const key = (try objectKey(&f, second));
    defer t.allocator.free(key);
    try f.local.disk().delete(key);
    try f.workMedia();
    var ids: [4]i64 = undefined;
    const failed = try app.failedJobs(f.conn(), &ids);
    try t.expectEqual(1, failed.len);
    var info = try f.q().inspect(failed[0]);
    defer info.deinit();
    try t.expectEqualStrings("FileNotFound", info.code);
    try t.expectEqualStrings(app.ProcessAsset.id, info.job_type);

    try f.local.disk().put(key, "second");
    try f.q().retry(failed[0]);
    try f.workMedia();
    try t.expect(try processedAt(f.conn(), second));
    try t.expectEqual(0, try f.q().failed("media"));
}

test "competing schedulers run each maintenance occurrence once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var other = try sqlite.Connection.open(f.path, .{});
    defer other.close();
    var states = [_]main.Maintenance{
        .{ .conn = f.conn(), .gpa = t.allocator, .clock = f.clock.clock(), .disk = f.local.disk() },
        .{ .conn = other.db(), .gpa = t.allocator, .clock = f.clock.clock(), .disk = f.local.disk() },
    };
    var a = try scheduler.Engine.init(t.allocator, t.io, f.conn(), f.clock.clock(), &main.tasks, .{ .state = &states[0] });
    defer a.deinit();
    var b = try scheduler.Engine.init(t.allocator, t.io, other.db(), f.clock.clock(), &main.tasks, .{ .state = &states[1] });
    defer b.deinit();
    var ran: u32 = 0;
    for (0..3) |_| {
        ran += (try a.tick()).ran;
        ran += (try b.tick()).ran;
        try f.clock.advance(3_600_000);
    }
    try t.expectEqual(3, ran);
    try t.expectEqual(3, (try a.status("maintenance")).?.runs);
}

test "operator commands report workers, failures and the inbox" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const env: main.Env = .{ .conn = f.conn(), .gpa = t.allocator, .io = t.io, .clock = f.clock.clock(), .disk = f.local.disk(), .mailer = &f.mailer };
    var buf: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&buf);
    try main.command(env, &.{"seed"}, &out);
    try main.command(env, &.{"queue:status"}, &out);
    try main.command(env, &.{"queue:failed"}, &out);
    try main.command(env, &.{ "inbox", "7" }, &out);
    try main.command(env, &.{"schedule:list"}, &out);
    try t.expect(std.mem.startsWith(u8, out.buffered(), "article=1 subscriber=7\nworker=media-1 running=false"));
    try t.expect(std.mem.indexOf(u8, out.buffered(), "maintenance") != null);
    out.end = 0;
    try t.expectError(error.Unhealthy, main.command(env, &.{"health"}, &out));
    try t.expect(std.mem.startsWith(u8, out.buffered(), "status=down"));
    try t.expectError(error.UnknownCommand, main.command(env, &.{"nope"}, &out));
}

fn sha256(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

fn processedAt(conn: db.Conn, asset: i64) !bool {
    var rows = try conn.query("SELECT processed_ms IS NOT NULL FROM assets WHERE id=?", &.{.{ .int = asset }});
    defer rows.deinit();
    return try rows.next() and try rows.int(0) == 1;
}

fn objectKey(f: *Fixture, asset: i64) ![]u8 {
    var rows = try f.conn().query("SELECT object_key FROM assets WHERE id=?", &.{.{ .int = asset }});
    defer rows.deinit();
    if (!try rows.next()) return error.Missing;
    return t.allocator.dupe(u8, try rows.text(0));
}

test "the article flow runs on PostgreSQL when BAZIG_TEST_POSTGRES_URL is set" {
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const url = env.get("BAZIG_TEST_POSTGRES_URL") orelse return error.SkipZigTest;
    if (!std.mem.startsWith(u8, url, "postgres")) return error.SkipZigTest;
    var cfg = try pg.Config.parseUrl(t.allocator, url);
    defer cfg.deinit(t.allocator);
    var raw = try pg.Connection.connect(t.allocator, t.io, cfg);
    defer raw.close();
    const conn = raw.db();
    try conn.script("DROP SCHEMA IF EXISTS bazig_test_services CASCADE; CREATE SCHEMA bazig_test_services; SET search_path TO bazig_test_services;");
    defer conn.script("DROP SCHEMA IF EXISTS bazig_test_services CASCADE;") catch {};
    var log_buf: [2048]u8 = undefined;
    var log: Io.Writer = .fixed(&log_buf);
    try db.migrate(conn, t.allocator, &app.migrations, .up, &log);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var clock = services.FakeClock.init(start_ms);
    var local: storage.Local = .{ .dir = tmp.dir, .io = t.io };
    var reads: app.Reads = .{ .store = try cache.Memory.init(t.allocator, t.io, clock.clock(), .{ .max_entries = 8, .max_bytes = 4096 }) };
    defer reads.store.deinit();
    var fake_mail = mail.Fake.init(t.allocator, .{});
    defer fake_mail.deinit();
    const mailer: mail.Mailer = .{ .transport = fake_mail.transport(), .from = .{ .email = "services@example.test" } };
    var inbox: notifications.Inbox = .{ .conn = conn, .clock = clock.clock() };
    const channels = [_]notifications.Channel{inbox.channel()};
    var dispatcher: notifications.Dispatcher = .{ .mailer = &mailer, .channels = &channels };
    var media: app.Media = .{ .conn = conn, .gpa = t.allocator, .io = t.io, .clock = clock.clock(), .disk = local.disk(), .dispatcher = &dispatcher, .reads = &reads };

    const id = try app.createArticle(conn, "On PostgreSQL");
    try t.expect(id > 0);
    try app.subscribe(conn, 7, "ada@example.test");
    try app.subscribe(conn, 8, "bob@example.test");
    var input: Io.Reader = .fixed("hello assets");
    var uploads = .{
        .pool = main.Pool{ .postgres = try pg.Pool.init(t.allocator, t.io, cfg, .{ .size = 1 }) },
        .gpa = t.allocator,
        .io = t.io,
        .clock = clock.clock(),
        .disk = local.disk(),
    };
    defer uploads.pool.deinit();
    {
        const upload = try uploads.pool.acquire();
        defer uploads.pool.release(upload);
        try upload.db().script("SET search_path TO bazig_test_services");
    }
    try t.expect(try app.storeAsset(&uploads, id, &input, "corr") > 0);
    {
        // A stuck transaction on the article must not hang the upload.
        var tx = try conn.begin();
        defer tx.deinit();
        try conn.exec("UPDATE articles SET title=title WHERE id=$1", &.{.{ .int = id }});
        input = .fixed("unblocked");
        try t.expect(try app.storeAsset(&uploads, id, &input, "corr") > 0);
    }
    var worker = try queue.Worker(app.MediaJobs).init(media.jobs(), &media, quiet(main.mediaConfig()));
    defer worker.deinit();
    try worker.run(.{ .stop_when_empty = true });
    try t.expect(try app.publish(media.jobs(), &reads, t.allocator, id, "corr"));
    try worker.run(.{ .stop_when_empty = true });
    try t.expectEqual(4, try media.jobs().pending("notify"));
    var hit = false;
    const json = (try app.readArticle(conn, &reads, t.allocator, id, &hit)).?;
    defer t.allocator.free(json);
    try t.expect(std.mem.endsWith(u8, json, "\"published\":true,\"assets\":2,\"processed\":2}"));
    var ids: [4]i64 = undefined;
    try t.expectEqual(0, (try app.failedJobs(conn, &ids)).len);
}

test "a disk crash rolls back a transaction held until recovery" {
    const Pending = struct {
        f: Fixture,
        faulty: storage.Faulty,

        pub fn init(c: *@This(), faults: *bazig.testing.Faults) !void {
            try c.f.init();
            c.f.worker_conn.faults = faults;
            c.faulty = .{ .inner = c.f.local.disk(), .faults = faults };
        }

        pub fn deinit(c: *@This()) void {
            c.f.deinit();
        }

        pub fn act(c: *@This()) !void {
            var tx = try c.f.conn().begin();
            _ = try app.createArticle(tx.conn, "Pending");
            try c.faulty.disk().put("asset", "data");
            try tx.commit();
        }

        pub fn check(c: *@This()) !void {
            const conn = c.f.conn();
            if (conn.inTransaction()) return error.TransactionLeftOpen;
            var rows = try conn.query("SELECT 1 FROM articles", &.{});
            defer rows.deinit();
            try t.expectEqual(!c.faulty.faults.fired, try rows.next());
        }
    };
    try bazig.testing.sweep(Pending, .{ .faults = &.{.crash} });
}

const UploadSweep = struct {
    f: Fixture,
    faulty: storage.Faulty,

    pub fn init(c: *UploadSweep, faults: *bazig.testing.Faults) !void {
        try c.f.init();
        errdefer c.f.deinit();
        _ = try app.createArticle(c.f.conn(), "Swept");
        c.f.state.pool.sqlite.options.faults = faults;
        c.faulty = .{ .inner = c.f.local.disk(), .faults = faults };
        c.f.state.disk = c.faulty.disk();
    }

    pub fn deinit(c: *UploadSweep) void {
        c.f.deinit();
    }

    pub fn act(c: *UploadSweep) !void {
        var res = try c.f.post("/articles/1/assets", asset_body, bearer);
        res.deinit();
    }

    pub fn check(c: *UploadSweep) !void {
        const raw = try c.f.state.pool.acquire();
        defer c.f.state.pool.release(raw);
        var rows = try raw.db().query("PRAGMA synchronous", &.{});
        defer rows.deinit();
        if (!try rows.next() or try rows.int(0) != 2) return error.DurabilityWeakened;
        try expectUploads(c.f.q(), &c.f.clock, c.f.local.disk(), c.f.tmp.dir);
    }
};

/// Every saved asset has its file and its job, and a day later maintenance leaves no other file.
fn expectUploads(q: queue.Sql, clock: *services.FakeClock, disk: storage.Disk, dir: Io.Dir) !void {
    try clock.advance(25 * std.time.ms_per_hour);
    try app.maintain(q.conn, t.allocator, t.io, clock.clock(), disk);
    var saved: usize = 0;
    {
        var rows = try q.conn.query("SELECT object_key FROM assets", &.{});
        defer rows.deinit();
        while (try rows.next()) : (saved += 1) {
            if (!try disk.exists(try rows.text(0))) return error.AssetFileMissing;
        }
    }
    if (saved != try q.pending("media")) return error.AssetNeverProcessed;
    if (saved != try countFiles(dir)) return error.OrphanFile;
    var pending = try q.conn.query("SELECT 1 FROM uploads", &.{});
    defer pending.deinit();
    if (try pending.next()) return error.UploadNeverSettled;
}

fn countFiles(dir: Io.Dir) !usize {
    var files = dir.openDir(t.io, "articles/1", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer files.close(t.io);
    var iter = files.iterate();
    var n: usize = 0;
    while (try iter.next(t.io)) |_| n += 1;
    return n;
}

test "a missing asset leaves the recovery connection usable" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.conn().exec("INSERT INTO assets (article_id,object_key,size) VALUES (1,'missing',0)", &.{});
    try t.expectError(error.AssetFileMissing, expectUploads(f.q(), &f.clock, f.local.disk(), f.tmp.dir));
    _ = try app.createArticle(f.conn(), "Recovered");
}

test "an upload to a missing article writes nothing to storage" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var res = try f.post("/articles/777/assets", asset_body, bearer);
    defer res.deinit();
    try res.expectStatus(.not_found);
    try t.expectError(error.FileNotFound, f.tmp.dir.access(t.io, "articles", .{}));
}

test "a saved asset keeps its file and its job through every database and storage fault" {
    try bazig.testing.sweep(UploadSweep, .{});
}

fn abandon(f: *Fixture, key: []const u8) !void {
    try f.local.disk().put(key, "abandoned");
    try f.conn().exec("INSERT INTO uploads (object_key,started_ms) VALUES ($1,$2)", &.{ .{ .text = key }, .{ .int = f.clock.clock().wallMs() } });
}

const MaintainSweep = struct {
    f: Fixture,
    faulty: storage.Faulty,

    pub fn init(c: *MaintainSweep, faults: *bazig.testing.Faults) !void {
        try c.f.init();
        errdefer c.f.deinit();
        _ = try app.createArticle(c.f.conn(), "Swept");
        var res = try c.f.post("/articles/1/assets", asset_body, bearer);
        res.deinit();
        try abandon(&c.f, "articles/1/first");
        try abandon(&c.f, "articles/1/second");
        try c.f.clock.advance(25 * std.time.ms_per_hour);
        c.f.media.conn.faults = faults;
        c.faulty = .{ .inner = c.f.local.disk(), .faults = faults };
    }

    pub fn deinit(c: *MaintainSweep) void {
        c.f.deinit();
    }

    pub fn act(c: *MaintainSweep) !void {
        try app.maintain(c.f.media.conn, t.allocator, t.io, c.f.clock.clock(), c.faulty.disk());
    }

    pub fn check(c: *MaintainSweep) !void {
        try expectUploads(c.f.q(), &c.f.clock, c.f.local.disk(), c.f.tmp.dir);
        if (try countFiles(c.f.tmp.dir) != 1) return error.AssetFileMissing;
    }
};

test "maintenance deletes abandoned uploads through every fault" {
    try bazig.testing.sweep(MaintainSweep, .{});
}

test "maintenance keeps recent uploads and passes over a file it cannot delete" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(t.io, "articles/1/stuck");
    try f.conn().exec("INSERT INTO uploads (object_key,started_ms) VALUES ('articles/1/stuck',0)", &.{});
    try abandon(&f, "articles/1/old");
    try f.clock.advance(23 * std.time.ms_per_hour);
    try abandon(&f, "articles/1/recent");
    try f.clock.advance(2 * std.time.ms_per_hour);
    const disk = f.local.disk();
    if (app.maintain(f.conn(), t.allocator, t.io, f.clock.clock(), disk)) |_| return error.FailureHidden else |_| {}
    try t.expect(!try disk.exists("articles/1/old"));
    try t.expect(try disk.exists("articles/1/recent"));
}

/// Storage so slow that maintenance gives up on the upload while it is being written.
const Stalled = struct {
    f: *Fixture,
    maintenance: enum { after_write, during_write, killed_before_commit },
    canceled: bool = false,
    deletes: usize = 0,

    pub fn writeObject(s: *Stalled, key: []const u8, input: *Io.Reader, opt: storage.Options) !u64 {
        const disk = s.f.local.disk();
        try s.f.clock.advance(24 * std.time.ms_per_hour + 1);
        if (s.maintenance == .during_write) try s.maintain();
        const size = try disk.writeStream(key, input, opt);
        switch (s.maintenance) {
            .after_write => try s.maintain(),
            .during_write => {},
            // The file is gone, but the rollback brought the row back.
            .killed_before_commit => {
                try disk.delete(key);
                // The uploader's clock trails maintenance by one millisecond.
                s.f.clock.setWall(s.f.clock.wall_ms - 1);
            },
        }
        return size;
    }
    fn maintain(s: *Stalled) !void {
        try app.maintain(s.f.conn(), t.allocator, t.io, s.f.clock.clock(), s.f.local.disk());
    }
    pub fn readObject(_: *Stalled, _: []const u8, _: *Io.Writer, _: storage.Options) !u64 {
        return error.Unsupported;
    }
    pub fn copyObject(_: *Stalled, _: []const u8, _: []const u8) !void {
        return error.Unsupported;
    }
    pub fn deleteObject(s: *Stalled, key: []const u8) !void {
        s.deletes += 1;
        if (s.canceled) return error.Canceled;
        try s.f.local.disk().delete(key);
    }
    pub fn metadata(s: *Stalled, key: []const u8) !storage.Metadata {
        return s.f.local.disk().stat(key);
    }
};

test "an upload that maintenance gave up on saves no asset and leaves no file" {
    for (std.enums.values(@FieldType(Stalled, "maintenance"))) |maintenance| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const id = try app.createArticle(f.conn(), "Slow");
        var stalled: Stalled = .{ .f = &f, .maintenance = maintenance, .canceled = maintenance == .during_write };
        f.state.disk = .init(&stalled);
        var input: Io.Reader = .fixed("late");
        try t.expectError(error.UploadExpired, app.storeAsset(&f.state, id, &input, ""));
        if (stalled.canceled) {
            try t.expectError(error.Canceled, app.maintain(f.conn(), t.allocator, t.io, f.clock.clock(), f.state.disk));
        }
        try expectUploads(f.q(), &f.clock, f.local.disk(), f.tmp.dir);
    }
}

test "an upload whose record fails to commit writes no file" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const id = try app.createArticle(f.conn(), "Unrecorded");
    // SQLite checks a deferred key only when the statement commits, after it returned the new row.
    try f.conn().script("DROP TABLE uploads; CREATE TABLE owners (name TEXT PRIMARY KEY);" ++
        "CREATE TABLE uploads (id INTEGER PRIMARY KEY,object_key TEXT REFERENCES owners(name) DEFERRABLE INITIALLY DEFERRED,started_ms BIGINT)");
    var input: Io.Reader = .fixed("lost");
    try t.expectError(error.Constraint, app.storeAsset(&f.state, id, &input, ""));
    try t.expectEqual(0, try countFiles(f.tmp.dir));
}

test "canceled maintenance stops at once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try abandon(&f, "articles/1/first");
    try abandon(&f, "articles/1/second");
    try f.clock.advance(25 * std.time.ms_per_hour);
    var stalled: Stalled = .{ .f = &f, .maintenance = .after_write, .canceled = true };
    try t.expectError(error.Canceled, app.maintain(f.conn(), t.allocator, t.io, f.clock.clock(), .init(&stalled)));
    try t.expectEqual(1, stalled.deletes);
}

const PublishSweep = struct {
    f: Fixture,

    pub fn init(c: *PublishSweep, faults: *bazig.testing.Faults) !void {
        try c.f.init();
        errdefer c.f.deinit();
        const id = try app.createArticle(c.f.conn(), "Swept");
        t.allocator.free(try article(&c.f, id)); // Caches the draft.
        c.f.state.pool.sqlite.options.faults = faults;
    }

    pub fn deinit(c: *PublishSweep) void {
        c.f.deinit();
    }

    pub fn act(c: *PublishSweep) !void {
        var res = try c.f.post("/articles/1/publish", "", bearer);
        res.deinit();
    }

    pub fn check(c: *PublishSweep) !void {
        const published = blk: {
            var rows = try c.f.conn().query("SELECT published_ms IS NOT NULL FROM articles WHERE id=1", &.{});
            defer rows.deinit();
            break :blk try rows.next() and try rows.int(0) == 1;
        };
        if (try c.f.q().pending("events") != @intFromBool(published)) return error.PublicationNeverAnnounced;
        const shown = try article(&c.f, 1);
        defer t.allocator.free(shown);
        if ((std.mem.indexOf(u8, shown, "\"published\":true") != null) != published) return error.StaleArticleServed;
    }
};

test "readers see a publication through every database fault" {
    try bazig.testing.sweep(PublishSweep, .{});
}

const NotifySweep = struct {
    f: Fixture,

    pub fn init(c: *NotifySweep, faults: *bazig.testing.Faults) !void {
        try c.f.init();
        errdefer c.f.deinit();
        const id = try app.createArticle(c.f.conn(), "Swept");
        try app.subscribe(c.f.conn(), 7, "ada@example.test");
        try app.subscribe(c.f.conn(), 8, "bob@example.test");
        try t.expect(try app.publish(c.f.q(), &c.f.reads, t.allocator, id, ""));
        c.f.media.conn.faults = faults;
    }

    pub fn deinit(c: *NotifySweep) void {
        c.f.deinit();
    }

    pub fn act(c: *NotifySweep) !void {
        try c.f.workMedia();
    }

    /// Restarts the worker after its lease and retry delay expired, as an operator would.
    pub fn check(c: *NotifySweep) !void {
        for (0..3) |_| {
            try c.f.clock.advance(120_000);
            try c.f.workMedia();
        }
        if (try c.f.q().pending("events") != 0) return error.JobStuck;
        const deliveries = try c.f.q().pending("notify");
        if (deliveries < 4) return error.SubscriberForgotten;
        if (deliveries > 4) return error.SubscriberNotifiedTwice;
        try c.f.workNotify();
        try t.expectEqual(1, try c.f.inbox.unread(7));
        try t.expectEqual(1, try c.f.inbox.unread(8));
        try c.f.fake_mail.expectSentTo(app.PublishedMail, "ada@example.test");
        try c.f.fake_mail.expectSentTo(app.PublishedMail, "bob@example.test");
    }
};

test "each subscriber is notified once through every database fault" {
    try bazig.testing.sweep(NotifySweep, .{});
}

const MailSweep = struct {
    f: Fixture,
    faulty: mail.Faulty,

    pub fn init(c: *MailSweep, faults: *bazig.testing.Faults) !void {
        try c.f.init();
        errdefer c.f.deinit();
        const id = try app.createArticle(c.f.conn(), "Swept");
        try app.subscribe(c.f.conn(), 7, "ada@example.test");
        try app.subscribe(c.f.conn(), 8, "bob@example.test");
        try t.expect(try app.publish(c.f.q(), &c.f.reads, t.allocator, id, ""));
        try c.f.workMedia();
        c.f.media.conn.faults = faults;
        c.f.inbox.conn.faults = faults;
        c.faulty = .{ .inner = c.f.fake_mail.transport(), .faults = faults };
        c.f.mailer.transport = c.faulty.transport();
    }

    pub fn deinit(c: *MailSweep) void {
        c.f.deinit();
    }

    pub fn act(c: *MailSweep) !void {
        try c.f.workNotify();
    }

    pub fn check(c: *MailSweep) !void {
        for (0..3) |_| {
            try c.f.clock.advance(120_000);
            try c.f.workNotify();
        }
        if (try c.f.q().pending("notify") != 0 or try c.f.q().failed("notify") != 0) return error.JobStuck;
        const sent = c.f.fake_mail.sent.items;
        for ([_][]const u8{ "ada@example.test", "bob@example.test" }) |email| {
            const last = c.f.fake_mail.find(app.PublishedMail, email) orelse return error.SubscriberForgotten;
            // A lost reply makes the job send again, so each copy must be recognizable.
            for (sent) |copy| {
                const same = std.mem.eql(u8, copy.id, last.id);
                if (copy.id.len == 0 or same != std.mem.eql(u8, copy.to[0].email, email)) return error.UnrecognizableDuplicate;
            }
        }
        if (sent.len > 3) return error.TooManyCopies;
        try t.expectEqual(1, try c.f.inbox.unread(7));
        try t.expectEqual(1, try c.f.inbox.unread(8));
    }
};

test "each subscriber gets the mail through every database and mail fault" {
    try bazig.testing.sweep(MailSweep, .{});
}

test "a publication reaches a thousand subscribers within the worker budget" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const title: [200]u8 = @splat('"');
    const id = try app.createArticle(f.conn(), &title);
    var email: [254]u8 = @splat('a');
    email[64] = '@';
    email[128] = '.';
    email[192] = '.';
    for (0..1000) |i| try app.subscribe(f.conn(), @intCast(i), &email);
    try t.expect(try app.publish(f.q(), &f.reads, t.allocator, id, ""));
    var exhausted = queue.Context{ .io = t.io, .allocator = t.failing_allocator, .ptr = &f.media };
    try t.expectError(error.OutOfMemory, app.NotifySubscribers.handle(&exhausted, .{ .article_id = id, .title = &title }));
    try t.expect(!f.conn().inTransaction());
    var worker = try queue.Worker(app.MediaJobs).init(f.q(), &f.media, quiet(main.mediaConfig()));
    defer worker.deinit();
    f.media.gpa = t.failing_allocator;
    try worker.run(.{ .stop_when_empty = true });
    try t.expectEqual(2000, try f.q().pending("notify"));
}

const PgUploadSweep = struct {
    tmp: t.TmpDir,
    clock: services.FakeClock,
    local: storage.Local,
    faulty: storage.Faulty,
    raw: pg.Connection,
    state: struct { pool: main.Pool, gpa: std.mem.Allocator, io: Io, clock: services.Clock, disk: storage.Disk },

    pub fn init(c: *PgUploadSweep, faults: *bazig.testing.Faults) !void {
        var env = try t.environ.createMap(t.allocator);
        defer env.deinit();
        var cfg = try pg.Config.parseUrl(t.allocator, env.get("BAZIG_TEST_POSTGRES_URL").?);
        defer cfg.deinit(t.allocator);
        c.raw = try pg.Connection.connect(t.allocator, t.io, cfg);
        errdefer c.raw.close();
        const conn = c.raw.db();
        try conn.script("DROP SCHEMA IF EXISTS bazig_test_uploads CASCADE; CREATE SCHEMA bazig_test_uploads; SET search_path TO bazig_test_uploads;");
        var log_buf: [2048]u8 = undefined;
        var log: Io.Writer = .fixed(&log_buf);
        try db.migrate(conn, t.allocator, &app.migrations, .up, &log);
        _ = try app.createArticle(conn, "Swept");
        c.tmp = t.tmpDir(.{});
        errdefer c.tmp.cleanup();
        c.clock = .init(start_ms);
        c.local = .{ .dir = c.tmp.dir, .io = t.io };
        c.faulty = .{ .inner = c.local.disk(), .faults = faults };
        c.state = .{
            .pool = .{ .postgres = try pg.Pool.init(t.allocator, t.io, cfg, .{ .size = 1, .faults = faults }) },
            .gpa = t.allocator,
            .io = t.io,
            .clock = c.clock.clock(),
            .disk = c.faulty.disk(),
        };
        errdefer c.state.pool.deinit();
        const pooled = try c.state.pool.acquire();
        defer c.state.pool.release(pooled);
        try pooled.db().script("SET search_path TO bazig_test_uploads");
    }

    pub fn deinit(c: *PgUploadSweep) void {
        c.state.pool.deinit();
        c.raw.db().script("DROP SCHEMA IF EXISTS bazig_test_uploads CASCADE;") catch {};
        c.raw.close();
        c.tmp.cleanup();
    }

    pub fn act(c: *PgUploadSweep) !void {
        var input: Io.Reader = .fixed("hello assets");
        _ = try app.storeAsset(&c.state, 1, &input, "");
    }

    pub fn check(c: *PgUploadSweep) !void {
        const q: queue.Sql = .{ .conn = c.raw.db(), .gpa = t.allocator, .io = t.io, .clock = c.clock.clock() };
        try expectUploads(q, &c.clock, c.local.disk(), c.tmp.dir);
    }
};

test "the upload sweep passes on PostgreSQL when BAZIG_TEST_POSTGRES_URL is set" {
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const url = env.get("BAZIG_TEST_POSTGRES_URL") orelse return error.SkipZigTest;
    if (!std.mem.startsWith(u8, url, "postgres")) return error.SkipZigTest;
    try bazig.testing.sweep(PgUploadSweep, .{});
}
