const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const auth = @import("bazig_auth");
const mail = @import("bazig_mail");
const notifications = @import("bazig_notifications");
const app = @import("app.zig");
const commands = @import("commands.zig");

pub fn main(init: std.process.Init) !void {
    var env = try bazig.Config.loadEnv(init);
    defer env.deinit();
    var config = try bazig.Config.fromEnv(&env);
    config.access_log = bazig.RequestLog.stderr;
    config.reuse_address = @import("builtin").os.tag == .linux and
        std.mem.eql(u8, env.get("BAZIG_DEV_RELOAD") orelse "", "1");
    const path = env.get("DB_DATABASE") orelse "storage/fullstack.sqlite";
    const production = std.mem.eql(u8, env.get("APP_ENV") orelse "production", "production");

    var buffer: [1024]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &output.interface;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len >= 2 and !std.mem.eql(u8, args[1], "routes")) {
        var input_buffer: [512]u8 = undefined;
        var input = std.Io.File.stdin().readerStreaming(init.io, &input_buffer);
        commands.run(.{
            .io = init.io,
            .gpa = init.gpa,
            .path = path,
            .migrations = &app.migrations,
            .seeders = &app.seeders,
        }, args[1..], out, &input.interface) catch {
            out.flush() catch {};
            std.process.exit(1);
        };
        return out.flush();
    }

    var log = mail.Log{ .out = out };
    var smtp: mail.Smtp = undefined;
    var mailer: mail.Mailer = .{
        .transport = log.transport(),
        .from = .{ .email = env.get("MAIL_FROM_ADDRESS") orelse "fullstack@example.test" },
    };
    if (env.get("MAIL_HOST")) |host| {
        smtp = .{
            .host = host,
            .port = try std.fmt.parseInt(u16, env.get("MAIL_PORT") orelse "1025", 10),
            .security = std.meta.stringToEnum(mail.Smtp.Security, env.get("MAIL_SECURITY") orelse "none") orelse return error.InvalidMailSecurity,
            .username = env.get("MAIL_USERNAME"),
            .password = env.get("MAIL_PASSWORD"),
            .connection_allocator = init.gpa,
        };
        mailer.transport = smtp.transport();
    }
    var log_notifier: auth.LogNotifier = .{};
    var identity: notifications.Identity = undefined;
    const notifier = if (production) blk: {
        identity = .{
            .gpa = init.gpa,
            .io = init.io,
            .mailer = &mailer,
            .app_url = env.get("APP_URL") orelse "http://127.0.0.1:8000",
        };
        break :blk identity.notifier();
    } else log_notifier.notifier();

    var state = try app.State.init(init.gpa, init.io, config, path, .{
        .mailer = &mailer,
        .notifier = notifier,
        .vite_url = env.get("BAZIG_VITE_URL"),
        .version_override = env.get("BAZIG_ASSET_VERSION"),
        .mount_public = true,
        .secure = std.mem.eql(u8, env.get("SESSION_SECURE_COOKIE") orelse "false", "true"),
    });
    defer state.deinit();
    var application = try bazig.Application.init(init.gpa, config);
    defer application.deinit();
    try app.register(&application, &state);
    application.finalize();
    if (args.len == 2) {
        try application.writeRoutes(out);
        return out.flush();
    }
    state.pool.release(state.pool.acquire() catch |err| {
        std.debug.print("bazig: cannot open database {s}: {t}\n", .{ path, err });
        std.process.exit(1);
    });
    const server = try bazig.Server.start(&application, init.io);
    defer server.deinit();
    try out.print("http://{f}\n", .{server.address()});
    try out.flush();
    try bazig.shutdown.wait(init.io, .{ .stdin = !production });
}

test {
    _ = @import("tests.zig");
}
