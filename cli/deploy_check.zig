const std = @import("std");
const bazig = @import("bazig");
const bazig_db = @import("bazig_db");

pub fn check(env: *const std.process.Environ.Map, routes: ?[]const u8, migrations: ?[]const u8, out: *std.Io.Writer) !usize {
    var errors: usize = 0;
    const eq = std.mem.eql;
    if (eq(u8, env.get("APP_ENV") orelse "production", "development")) errors += try finding(out, "error", "APP_ENV is development; set APP_ENV=production");
    if (eq(u8, env.get("APP_DEBUG") orelse "false", "true")) errors += try finding(out, "error", "APP_DEBUG is true; set APP_DEBUG=false");
    if (!eq(u8, env.get("SESSION_SECURE_COOKIE") orelse "", "true")) _ = try finding(out, "warning", "SESSION_SECURE_COOKIE is not true; browsers reach production over HTTPS");
    if (env.get("APP_HOST")) |host| {
        if (!bazig_db.isLoopbackHost(host)) _ = try finding(out, "warning", "APP_HOST is not a loopback address; run behind a buffering reverse proxy such as deploy/Caddyfile or deploy/nginx.conf (SR-5)");
    }
    const db_url = env.get("DB_URL") orelse "";
    if (std.mem.find(u8, db_url, "CHANGE_ME") != null or std.mem.find(u8, db_url, "postgres:postgres@") != null)
        errors += try finding(out, "error", "DB_URL still holds a placeholder password");
    if (env.get("BAZIG_APP_KEY") == null) {
        _ = try finding(out, "warning", "BAZIG_APP_KEY is not set; signed cookies and URLs are unavailable");
    } else if (bazig.keys.Keyring.fromEnv(env)) |_| {} else |_| errors += try finding(out, "error", "BAZIG_APP_KEY or BAZIG_PREVIOUS_KEYS is not valid Base64 of 32 to 64 bytes");
    var it = env.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.ascii.startsWithIgnoreCase(value, "redis://") and remoteUrl(value)) {
            try out.print("warning: {s} sends Redis traffic in clear to a remote host; use rediss://\n", .{name});
        } else if (std.ascii.startsWithIgnoreCase(value, "http://") and std.ascii.findIgnoreCase(name, "S3") != null and remoteUrl(value)) {
            try out.print("warning: {s} sends storage traffic over http:// to a remote host; use https://\n", .{name});
        }
    }
    if (routes) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| if (std.mem.endsWith(u8, std.mem.trimEnd(u8, line, "\r"), "\tsse")) {
            _ = try finding(out, "warning", "SSE routes need an HTTP/2 proxy with buffering off; use deploy/Caddyfile or deploy/nginx.conf");
            break;
        };
        lines.reset();
        while (lines.next()) |line| if (std.mem.endsWith(u8, std.mem.trimEnd(u8, line, "\r"), "\twebsocket")) {
            _ = try finding(out, "warning", "WebSocket routes need a proxy that forwards upgrades and the browser's Host; use deploy/Caddyfile or deploy/nginx.conf");
            break;
        };
    }
    if (migrations) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "pending")) {
            errors += try finding(out, "error", "migrations are pending; run `bazig migrate`");
            break;
        };
    }
    return errors;
}

fn remoteUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    const host = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |h| h,
    };
    return !bazig_db.isLoopbackHost(host);
}

fn finding(out: *std.Io.Writer, level: []const u8, message: []const u8) !usize {
    try out.print("{s}: {s}\n", .{ level, message });
    return @intFromBool(level[0] == 'e');
}

fn capture(init: std.process.Init, argv: []const []const u8) ?[]u8 {
    const r = std.process.run(init.gpa, init.io, .{ .argv = argv }) catch return null;
    init.gpa.free(r.stderr);
    if (r.term == .exited and r.term.exited == 0) return r.stdout;
    init.gpa.free(r.stdout);
    return null;
}

pub fn run(init: std.process.Init) !void {
    var env = try bazig.Config.loadEnv(init);
    defer env.deinit();
    const routes = capture(init, &.{ "zig", "build", "routes" });
    defer if (routes) |r| init.gpa.free(r);
    const migrations = capture(init, &.{ "zig", "build", "run", "--", "migrate:status" });
    defer if (migrations) |m| init.gpa.free(m);
    var buf: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    if (migrations == null) try out.interface.writeAll("note: migration status unavailable; skipped\n");
    const errors = try check(&env, routes, migrations, &out.interface);
    try out.interface.print("{d} errors\n", .{errors});
    try out.interface.flush();
    if (errors != 0) std.process.exit(1);
}

test "check flags each misconfiguration" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("APP_ENV", "development");
    try env.put("APP_DEBUG", "true");
    try env.put("DB_URL", "postgres://app:CHANGE_ME@h/db");
    try env.put("BAZIG_APP_KEY", "short");
    var buf: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const n = try check(&env, "GET\t/events\tev\tsse\nGET\t/chat\tchat\twebsocket\n", "applied\t0001\npending\t0002\n", &out);
    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "SSE routes") != null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "WebSocket routes") != null);
    var ok = std.process.Environ.Map.init(std.testing.allocator);
    defer ok.deinit();
    try ok.put("SESSION_SECURE_COOKIE", "true");
    try ok.put("BAZIG_APP_KEY", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=");
    out = .fixed(&buf);
    try std.testing.expectEqual(@as(usize, 0), try check(&ok, "GET\t/\thome\n", "applied\t0001\n", &out));
    try std.testing.expectEqualStrings("", out.buffered());
}

test "check warns about clear Redis and S3 traffic to remote hosts" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("SESSION_SECURE_COOKIE", "true");
    try env.put("BAZIG_APP_KEY", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=");
    try env.put("REDIS_URL", "redis://:secret@cache.internal:6379/0");
    try env.put("LOCAL_REDIS_URL", "redis://127.0.0.1:6379");
    try env.put("TLS_REDIS_URL", "rediss://cache.internal:6380");
    try env.put("S3_ENDPOINT", "http://minio.internal:9000");
    try env.put("BACKUP_S3_ENDPOINT", "http://localhost:9000");
    try env.put("MEDIA_S3_ENDPOINT", "https://s3.example.com");
    try env.put("APP_URL", "http://app.internal");
    var buf: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(@as(usize, 0), try check(&env, null, null, &out));
    try std.testing.expectEqualStrings(
        \\warning: REDIS_URL sends Redis traffic in clear to a remote host; use rediss://
        \\warning: S3_ENDPOINT sends storage traffic over http:// to a remote host; use https://
        \\
    , out.buffered());
}

test "check warns when the server listens beyond loopback" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("SESSION_SECURE_COOKIE", "true");
    try env.put("BAZIG_APP_KEY", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=");
    var buf: [512]u8 = undefined;
    for ([_][]const u8{ "127.0.0.1", "::1" }) |host| {
        try env.put("APP_HOST", host);
        var out: std.Io.Writer = .fixed(&buf);
        _ = try check(&env, null, null, &out);
        try std.testing.expectEqualStrings("", out.buffered());
    }
    try env.put("APP_HOST", "0.0.0.0");
    var out: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(@as(usize, 0), try check(&env, null, null, &out));
    try std.testing.expect(std.mem.startsWith(u8, out.buffered(), "warning: APP_HOST"));
}
