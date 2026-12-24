const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const pg = @import("bazig_postgres");
const mysql = @import("bazig_mysql");
const models = @import("models.zig");
const schema = @import("migrations.zig");

const Backend = union(enum) {
    sqlite: sqlite.Pool,
    postgres: pg.Pool,
    mysql: mysql.Pool,

    fn deinit(b: *Backend) void {
        switch (b.*) {
            .sqlite => |*p| p.deinit(),
            .postgres => |*p| p.deinit(),
            .mysql => |*p| p.deinit(),
        }
    }
};

const Borrowed = union(enum) {
    sqlite: sqlite.Connection,
    postgres: pg.Connection,
    mysql: mysql.Connection,

    fn conn(b: Borrowed) db.Conn {
        return switch (b) {
            .sqlite => |c| c.db(),
            .postgres => |c| c.db(),
            .mysql => |c| c.db(),
        };
    }
};

const Services = struct {
    backend: Backend,
    track_n_plus_one: bool = false,
    override_conn: ?db.Conn = null,

    fn acquire(s: *Services) !?Borrowed {
        if (s.override_conn != null) return null;
        return switch (s.backend) {
            .sqlite => |*p| .{ .sqlite = try p.acquire() },
            .postgres => |*p| .{ .postgres = try p.acquire() },
            .mysql => |*p| .{ .mysql = try p.acquire() },
        };
    }

    fn release(s: *Services, handle: ?Borrowed) void {
        const h = handle orelse return;
        switch (s.backend) {
            .sqlite => |*p| p.release(h.sqlite),
            .postgres => |*p| p.release(h.postgres),
            .mysql => |*p| p.release(h.mysql),
        }
    }
};

fn registerRoutes(app: *bazig.Application) !void {
    try app.named(.GET, "/posts", "posts.index", listPosts);
    try app.named(.GET, "/posts/:id", "posts.show", showPost);
    try app.named(.POST, "/posts", "posts.store", createPost);
}

const PostView = struct {
    id: i64,
    slug: []const u8,
    title: []const u8,
    author: []const u8,
    tags: []const []const u8,
};

fn listPosts(ctx: *bazig.Context) !void {
    const svc = try ctx.service(Services);
    const borrowed = try svc.acquire();
    defer svc.release(borrowed);
    const raw = if (svc.override_conn) |c| c else borrowed.?.conn();

    var tracker = db.Tracker.init(ctx.allocator(), raw, .{
        .threshold = 4,
        .on_warning = if (svc.track_n_plus_one) db.Tracker.logWarning else null,
    });
    const conn = if (svc.track_n_plus_one) tracker.conn() else raw;

    var q = db.from(models.Post, ctx.allocator());
    try q.where(.published, .eq, true);
    try q.orderBy(.id, .asc);
    const posts = try q.all(conn, ctx.allocator());
    const authors = try db.load(conn, ctx.allocator(), posts.items, .author);
    const tags = try db.load(conn, ctx.allocator(), posts.items, .tags);

    const out = try ctx.allocator().alloc(PostView, posts.items.len);
    for (posts.items, 0..) |p, i| {
        const post_tags = tags.get(p);
        const tag_names = try ctx.allocator().alloc([]const u8, post_tags.len);
        for (post_tags, 0..) |tag, k| tag_names[k] = tag.name;
        out[i] = .{
            .id = p.id,
            .slug = p.slug,
            .title = p.title,
            .author = if (authors.get(p)) |a| a.name else "Unknown",
            .tags = tag_names,
        };
    }
    try ctx.json(out);
}

fn showPost(ctx: *bazig.Context) !void {
    const id = std.fmt.parseInt(i64, ctx.param("id").?, 10) catch {
        ctx.status = .not_found;
        return ctx.text("Not Found");
    };
    const svc = try ctx.service(Services);
    const borrowed = try svc.acquire();
    defer svc.release(borrowed);
    const conn = if (svc.override_conn) |c| c else borrowed.?.conn();
    const post = (try db.find(models.Post, conn, ctx.allocator(), id)) orelse {
        ctx.status = .not_found;
        return ctx.text("Not Found");
    };
    const author = try db.find(models.Author, conn, ctx.allocator(), post.value.author_id);
    try ctx.json(.{
        .id = post.value.id,
        .slug = post.value.slug,
        .title = post.value.title,
        .published = post.value.published,
        .author = if (author) |a| a.value.name else "Unknown",
    });
}

const NewPost = struct {
    author_id: i64,
    slug: []const u8,
    title: []const u8,
    published: bool = true,
    pub const rules = .{
        .slug = .{ .required = true, .max = 80 },
        .title = .{ .required = true, .max = 200 },
    };
};

fn createPost(ctx: *bazig.Context) !void {
    const input = try ctx.validateJson(NewPost) orelse return;
    const svc = try ctx.service(Services);
    const borrowed = try svc.acquire();
    defer svc.release(borrowed);
    const conn = if (svc.override_conn) |c| c else borrowed.?.conn();
    const id = db.insert(models.Post, conn, .{
        .author_id = input.author_id,
        .slug = input.slug,
        .title = input.title,
        .published = input.published,
    }) catch |err| switch (err) {
        error.Constraint => {
            ctx.status = .unprocessable_entity;
            return ctx.json(.{ .@"error" = "duplicate slug or invalid author" });
        },
        else => return err,
    };
    ctx.status = .created;
    try ctx.json(.{ .id = id });
}

fn openBackend(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, workers: usize) !Backend {
    const driver = env.get("DB_DRIVER") orelse "sqlite";
    if (std.mem.eql(u8, driver, "sqlite")) {
        const path = env.get("DB_DATABASE") orelse "storage/data.sqlite";
        return .{ .sqlite = try sqlite.Pool.init(gpa, io, path, .{ .size = workers }) };
    }
    if (std.mem.eql(u8, driver, "postgres")) {
        const url = env.get("DB_URL") orelse return error.MissingDatabaseUrl;
        var cfg = try pg.Config.parseUrl(gpa, url);
        defer cfg.deinit(gpa);
        return .{ .postgres = try pg.Pool.init(gpa, io, cfg, .{ .size = workers }) };
    }
    if (std.mem.eql(u8, driver, "mysql")) {
        const url = env.get("DB_URL") orelse return error.MissingDatabaseUrl;
        var cfg = try mysql.Config.parseUrl(gpa, url);
        defer cfg.deinit(gpa);
        return .{ .mysql = try mysql.Pool.init(gpa, io, cfg, .{ .size = workers }) };
    }
    return error.UnknownDriver;
}

pub fn main(init: std.process.Init) !void {
    var env = try bazig.Config.loadEnv(init);
    defer env.deinit();
    var config = try bazig.Config.fromEnv(&env);
    config.access_log = bazig.RequestLog.stderr;
    const production = std.mem.eql(u8, env.get("APP_ENV") orelse "production", "production");

    var out_buf: [1024]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &out_buf);
    const out = &output.interface;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var services: Services = .{
        .backend = try openBackend(init.gpa, init.io, &env, config.workers),
        .track_n_plus_one = !production,
    };
    defer services.backend.deinit();

    if (args.len >= 2 and !std.mem.eql(u8, args[1], "routes")) {
        const borrowed = try services.acquire();
        defer services.release(borrowed);
        const conn = borrowed.?.conn();
        const cmd = args[1];
        const actions = [_]struct { []const u8, db.MigrateAction }{
            .{ "migrate", .up },
            .{ "migrate:status", .status },
            .{ "migrate:rollback", .rollback },
            .{ "migrate:reset", .reset },
            .{ "migrate:fresh", .fresh },
        };
        for (actions) |entry| if (std.mem.eql(u8, entry[0], cmd)) {
            try db.migrate(conn, init.gpa, &schema.migrations, entry[1], out);
            if (args.len == 3 and std.mem.eql(u8, cmd, "migrate:fresh") and std.mem.eql(u8, args[2], "--seed"))
                try db.seed(conn, init.io, init.gpa, &schema.seeders, out);
            return out.flush();
        };
        if (std.mem.eql(u8, cmd, "db:seed")) {
            try db.seed(conn, init.io, init.gpa, &schema.seeders, out);
            return out.flush();
        }
        std.debug.print("bazig-data: unknown command {s}\n", .{cmd});
        std.process.exit(1);
    }

    var app = try bazig.Application.init(init.gpa, config);
    defer app.deinit();
    try app.provide(&services);
    try registerRoutes(&app);
    app.finalize();
    if (args.len == 2) {
        try app.writeRoutes(out);
        return out.flush();
    }

    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    try out.print("http://{f}\n", .{server.address()});
    try out.flush();
    try bazig.shutdown.wait(init.io, .{ .stdin = !production });
}

fn exerciseHttpFlow(conn: db.Conn, gpa: std.mem.Allocator) !void {
    const t = std.testing;
    var mig_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&mig_buf);
    try db.migrate(conn, gpa, &schema.migrations, .fresh, &out);

    var sb = try db.testing.Sandbox.begin(conn);
    defer sb.deinit();
    var tracker = db.Tracker.init(gpa, sb.conn(), .{});
    defer tracker.deinit();

    var authors = models.AuthorFactory.init();
    var a1 = try authors.create(sb.conn(), gpa, .{ .name = "Grace Hopper" });
    defer a1.deinit(gpa);
    var posts = models.PostFactory.init();
    var p1 = try posts.create(sb.conn(), gpa, .{ .author_id = a1.value.id, .slug = "batched", .title = "Batched Relations" });
    defer p1.deinit(gpa);
    var p2 = try posts.create(sb.conn(), gpa, .{ .author_id = a1.value.id, .slug = "hidden", .title = "Draft", .published = false });
    defer p2.deinit(gpa);
    const tag_id = try db.insert(models.Tag, sb.conn(), .{ .name = "orm" });
    const pivot_sql = switch (conn.dialect) {
        .postgres => "INSERT INTO post_tags(post_id, tag_id) VALUES($1, $2)",
        .sqlite, .mysql => "INSERT INTO post_tags(post_id, tag_id) VALUES(?, ?)",
    };
    try sb.conn().exec(pivot_sql, &.{ .{ .int = p1.value.id }, .{ .int = tag_id } });

    var services: Services = .{
        .backend = .{ .sqlite = try sqlite.Pool.init(gpa, t.io, ":memory:", .{ .size = 1 }) },
        .override_conn = tracker.conn(),
    };
    defer services.backend.deinit();
    var app = try bazig.Application.init(gpa, .{});
    defer app.deinit();
    try app.provide(&services);
    try registerRoutes(&app);
    app.finalize();

    const client = bazig.testing.Client.init(&app, gpa, t.io);
    tracker.reset();
    var list_res = try client.get("/posts");
    defer list_res.deinit();
    try list_res.expectStatus(.ok);
    try t.expect(std.mem.find(u8, list_res.body, "Batched Relations") != null);
    try t.expect(std.mem.find(u8, list_res.body, "Grace Hopper") != null);
    try t.expect(std.mem.find(u8, list_res.body, "\"orm\"") != null);
    try t.expect(std.mem.find(u8, list_res.body, "Draft") == null);
    try tracker.expectQueryCount(3);
    try tracker.expectNoRepeatedQueries(1);

    var post_body: [256]u8 = undefined;
    const payload = try std.fmt.bufPrint(&post_body, "{{\"author_id\":{d},\"slug\":\"created\",\"title\":\"Created via API\"}}", .{a1.value.id});
    var created = try client.postJson("/posts", payload);
    defer created.deinit();
    try created.expectStatus(.created);

    var show_path: [64]u8 = undefined;
    var shown = try client.get(try std.fmt.bufPrint(&show_path, "/posts/{d}", .{p1.value.id}));
    defer shown.deinit();
    try shown.expectStatus(.ok);
    try t.expect(std.mem.find(u8, shown.body, "Grace Hopper") != null);
}

test "bazig-data serves ORM + batched relations with zero N+1 on SQLite, PostgreSQL and MySQL" {
    const t = std.testing;
    {
        var raw = try sqlite.Connection.open(":memory:", .{});
        defer raw.close();
        try exerciseHttpFlow(raw.db(), t.allocator);
    }

    var base = try t.environ.createMap(t.allocator);
    defer base.deinit();
    var env = blk: {
        for ([_][]const u8{ ".env", "../.env" }) |path| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(t.io, path, t.allocator, .limited(65536)) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer t.allocator.free(bytes);
            break :blk try bazig.Config.mergeDotEnv(t.allocator, &base, bytes);
        }
        break :blk try base.clone(t.allocator);
    };
    defer env.deinit();

    if (env.get("BAZIG_TEST_POSTGRES_URL")) |raw_url| {
        var cfg = if (std.mem.startsWith(u8, raw_url, "postgres"))
            try pg.Config.parseUrl(t.allocator, raw_url)
        else blk: {
            var parts = std.mem.splitScalar(u8, raw_url, ':');
            const host = try t.allocator.dupe(u8, parts.first());
            errdefer t.allocator.free(host);
            const port: u16 = if (parts.next()) |p| try std.fmt.parseInt(u16, p, 10) else 5432;
            const user = try t.allocator.dupe(u8, env.get("BAZIG_TEST_POSTGRES_USER") orelse "postgres");
            errdefer t.allocator.free(user);
            const pwd = try t.allocator.dupe(u8, env.get("BAZIG_TEST_POSTGRES_PWD") orelse "");
            errdefer t.allocator.free(pwd);
            const dbname = try t.allocator.dupe(u8, env.get("BAZIG_TEST_POSTGRES_DB") orelse "postgres");
            break :blk pg.Config{ .host = host, .port = port, .user = user, .password = pwd, .database = dbname, .sslmode = .disable };
        };
        defer cfg.deinit(t.allocator);
        var conn = try pg.Connection.connect(t.allocator, t.io, cfg);
        defer conn.close();
        try conn.db().script("DROP SCHEMA IF EXISTS bazig_test_data CASCADE; CREATE SCHEMA bazig_test_data; SET search_path TO bazig_test_data;");
        defer conn.db().script("DROP SCHEMA IF EXISTS bazig_test_data CASCADE;") catch {};
        try exerciseHttpFlow(conn.db(), t.allocator);
    }

    if (env.get("BAZIG_TEST_MYSQL_URL")) |raw_url| {
        var cfg = if (std.mem.startsWith(u8, raw_url, "mysql"))
            try mysql.Config.parseUrl(t.allocator, raw_url)
        else blk: {
            var parts = std.mem.splitScalar(u8, raw_url, ':');
            const host = try t.allocator.dupe(u8, parts.first());
            errdefer t.allocator.free(host);
            const port: u16 = if (parts.next()) |p| try std.fmt.parseInt(u16, p, 10) else 3306;
            const user = try t.allocator.dupe(u8, env.get("BAZIG_TEST_MYSQL_USER") orelse "root");
            errdefer t.allocator.free(user);
            const pwd = try t.allocator.dupe(u8, env.get("BAZIG_TEST_MYSQL_PWD") orelse "");
            errdefer t.allocator.free(pwd);
            const dbname = try t.allocator.dupe(u8, "bazig_test_data");
            break :blk mysql.Config{ .host = host, .port = port, .user = user, .password = pwd, .database = dbname, .sslmode = .disable };
        };
        defer cfg.deinit(t.allocator);
        {
            var admin_cfg = cfg;
            admin_cfg.database = "";
            var admin = try mysql.Connection.connect(t.allocator, t.io, admin_cfg);
            defer admin.close();
            try admin.db().script("CREATE DATABASE IF NOT EXISTS `bazig_test_data`;");
        }
        var conn = try mysql.Connection.connect(t.allocator, t.io, cfg);
        defer conn.close();
        try conn.db().script("USE `bazig_test_data`;");
        defer conn.db().script("DROP DATABASE IF EXISTS `bazig_test_data`;") catch {};
        try exerciseHttpFlow(conn.db(), t.allocator);
    }
}
