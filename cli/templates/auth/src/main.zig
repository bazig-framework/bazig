const std = @import("std");
const bazig = @import("bazig");
const sqlite = @import("bazig_sqlite");
const database = @import("database");
const routes = @import("routes.zig");
const commands = @import("commands.zig");
const App = routes.App;
const auth = @import("bazig_auth");
const mail = @import("bazig_mail");
const queue = @import("bazig_queue");
const notifications = @import("bazig_notifications");
const services = @import("bazig_services");

pub fn main(init: std.process.Init) !void {
    var env = try bazig.Config.loadEnv(init);
    defer env.deinit();
    var config = try bazig.Config.fromEnv(&env);
    config.access_log = bazig.RequestLog.stderr;
    // Rebind the development port after Linux enters TCP TIME_WAIT.
    config.reuse_address = @import("builtin").os.tag == .linux and
        std.mem.eql(u8, env.get("BAZIG_DEV_RELOAD") orelse "", "1");

    var buffer: [1024]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &output.interface;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const roles = std.mem.eql(u8, env.get("AUTH_RBAC") orelse "false", "true");
    if (args.len >= 2 and !std.mem.eql(u8, args[1], "routes")) {
        const cmd = args[1];
        const source = try database.source(&env);
        if (comptime !database.registration_open) {
            if (std.mem.eql(u8, cmd, "admin:create")) {
                if (args.len != 3) return error.InvalidCommand;
                var raw = try database.open(init.gpa, init.io, source);
                defer raw.close();
                var input_buffer: [512]u8 = undefined;
                var input = std.Io.File.stdin().readerStreaming(init.io, &input_buffer);
                const line = input.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
                    error.EndOfStream => input.interface.buffered(),
                    else => return err,
                };
                const password = std.mem.trimEnd(u8, line, "\r\n");
                const email = try std.fmt.allocPrint(init.arena.allocator(), "{s}@example.test", .{args[2]});
                _ = commands.createAdmin(raw.db(), init.io, init.gpa, args[2], email, password, roles) catch |err| switch (err) {
                    error.InvalidName => {
                        std.debug.print("bazig: usernames are 3-40 letters, digits, '_' or '-'\n", .{});
                        std.process.exit(1);
                    },
                    error.InvalidPassword => {
                        std.debug.print("bazig: passwords are 12-256 bytes\n", .{});
                        std.process.exit(1);
                    },
                    error.Constraint => {
                        std.debug.print("bazig: admin {s} already exists\n", .{args[2]});
                        std.process.exit(1);
                    },
                    else => return err,
                };
                try out.print("Created admin {s} <{s}>\n", .{ args[2], email });
                return out.flush();
            }
        }
        if (args.len != 2) return error.InvalidCommand;
        const action: @import("bazig_db").MigrateAction = if (std.mem.eql(u8, cmd, "migrate")) .up else if (std.mem.startsWith(u8, cmd, "migrate:")) std.meta.stringToEnum(@import("bazig_db").MigrateAction, cmd[8..]) orelse return error.InvalidCommand else return error.InvalidCommand;
        var raw = try database.open(init.gpa, init.io, source);
        defer raw.close();
        try database.migrate(raw.db(), init.gpa, roles, action, out);
        return out.flush();
    }
    const source = try database.source(&env);
    // The default log notifier prints them and is refused outside development.
    var log: auth.LogNotifier = .{};
    var smtp: mail.Smtp = undefined;
    var mailer: mail.Mailer = undefined;
    var identity: notifications.Identity = undefined;
    var notifier = log.notifier();
    const smtp_enabled = std.mem.eql(u8, env.get("MAIL_MAILER") orelse "log", "smtp");
    if (smtp_enabled) {
        smtp = .{
            .host = env.get("MAIL_HOST") orelse return error.MissingMailHost,
            .port = try std.fmt.parseInt(u16, env.get("MAIL_PORT") orelse "587", 10),
            .security = std.meta.stringToEnum(mail.Smtp.Security, env.get("MAIL_SECURITY") orelse "starttls") orelse return error.InvalidMailSecurity,
            .ssl_mode = if (std.mem.eql(u8, env.get("MAIL_VERIFY_TLS") orelse "true", "false")) .require else .verify_full,
            .username = env.get("MAIL_USERNAME"),
            .password = env.get("MAIL_PASSWORD"),
            .connection_allocator = init.gpa,
        };
        mailer = .{ .transport = smtp.transport(), .from = .{ .email = env.get("MAIL_FROM_ADDRESS") orelse return error.MissingMailFrom, .name = env.get("MAIL_FROM_NAME") } };
        identity = .{ .gpa = init.gpa, .io = init.io, .mailer = &mailer, .app_url = env.get("APP_URL") orelse return error.MissingAppUrl };
        identity.translations = notifications.Identity.Translations.of(&@import("views.zig").lang, "Bazig");
        notifier = identity.notifier();
    } else if (args.len == 1 and !std.mem.eql(u8, env.get("APP_ENV") orelse "", "development")) return error.ConfigureProductionNotifier;

    var mail_queue: ?MailQueue = null;
    if (smtp_enabled and args.len == 1) if (env.get("MAIL_QUEUE_KEY")) |hex| {
        mail_queue = @as(MailQueue, undefined);
        try mail_queue.?.start(init, &identity, try notifications.Identity.parseKey(hex), env.get("MAIL_QUEUE_DATABASE") orelse "storage/mail-queue.sqlite", config.workers);
    };
    defer if (mail_queue) |*q| q.stop();

    var state: App = .{
        .pool = try database.Pool.init(init.gpa, init.io, source, .{ .size = config.workers }),
        .notifier = notifier,
        .mail = if (smtp_enabled) &identity else null,
        .roles = roles,
        .secure = !std.mem.eql(u8, env.get("SESSION_SECURE_COOKIE") orelse "true", "false"),
    };
    defer state.pool.deinit();
    var app = try bazig.Application.init(init.gpa, config);
    defer app.deinit();
    try app.provide(&state);
    try routes.register(&app);
    app.finalize();
    if (args.len == 2) {
        try app.writeRoutes(out);
        return out.flush();
    }

    state.pool.release(state.pool.acquire() catch |err| {
        if (database.is_sqlite)
            std.debug.print("bazig: cannot open database {s}: {t}\n", .{ source, err })
        else
            std.debug.print("bazig: cannot open database: {t}\n", .{err});
        std.process.exit(1);
    });
    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    try out.print("http://{f}\n", .{server.address()});
    try out.flush();
    try bazig.shutdown.wait(init.io, .{ .stdin = !std.mem.eql(u8, env.get("APP_ENV") orelse "production", "production") });
}

const MailJobs = queue.Registry(.{notifications.Identity.Job});

const MailQueue = struct {
    pool: sqlite.Pool,
    pooled: notifications.Identity.Pooled(sqlite.Pool),
    durable: notifications.Identity.Durable,
    conn: sqlite.Connection,
    worker: queue.Worker(MailJobs),
    task: std.Io.Future(anyerror!void),
    io: std.Io,

    fn start(q: *MailQueue, init: std.process.Init, identity: *notifications.Identity, key: [32]u8, path: []const u8, workers: usize) !void {
        const filename = try init.arena.allocator().dupeSentinel(u8, path, 0);
        q.io = init.io;
        q.pool = try sqlite.Pool.init(init.gpa, init.io, filename, .{ .size = workers + 1 });
        errdefer q.pool.deinit();
        q.conn = try q.pool.acquire();
        errdefer q.pool.release(q.conn);
        const clock = services.Clock.system(init.io);
        const sql = queue.Sql{ .conn = q.conn.db(), .gpa = init.gpa, .io = init.io, .clock = clock };
        var buffer: [1024]u8 = undefined;
        var log: std.Io.Writer = .fixed(&buffer);
        try @import("bazig_db").migrate(sql.conn, init.gpa, &.{ queue.Sql.schema, queue.workers.schema }, .up, &log);
        q.pooled = .{ .pool = &q.pool, .gpa = init.gpa, .io = init.io, .clock = clock };
        q.durable = .of(@TypeOf(q.pooled), &q.pooled, key);
        identity.durable = &q.durable;
        q.worker = try .init(sql, identity, .{ .name = "mail", .queues = &.{.{ .name = "mail" }} });
        errdefer q.worker.deinit();
        q.task = try init.io.concurrent(work, .{&q.worker});
    }

    fn work(worker: *queue.Worker(MailJobs)) anyerror!void {
        return worker.run(.{});
    }

    fn stop(q: *MailQueue) void {
        q.worker.stop();
        q.task.await(q.io) catch |err| std.debug.print("bazig: mail worker stopped: {t}\n", .{err});
        q.worker.deinit();
        q.pool.release(q.conn);
        q.pool.deinit();
    }
};

test {
    _ = @import("tests.zig");
}
