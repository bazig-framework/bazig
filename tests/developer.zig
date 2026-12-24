const std = @import("std");
const t = std.testing;
const b = @import("bazig");

const Posts = struct {
    fn show(ctx: *b.Context) !void {
        try ctx.json(.{ .id = ctx.param("id").? });
    }
};

fn groupLifecycle(gpa: std.mem.Allocator) !void {
    var app = try b.Application.init(gpa, .{});
    defer app.deinit();
    const api = try app.group("/api");
    try api.named(.GET, "/posts/:id", "posts.show", Posts.show);
    try t.expectError(error.DuplicateName, app.named(.GET, "/posts", "posts.show", Posts.show));
    try t.expectError(error.RouteConflict, app.named(.GET, "/api/posts/:x", "other", Posts.show));
    try t.expectError(error.InvalidPrefix, app.group("/api/"));
    app.finalize();
    try t.expect((try app.lookup(.GET, "/api/posts/3")) == .found);
    try t.expectError(error.Frozen, api.named(.POST, "/posts", "create", Posts.show));
    var buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try app.url(&out, "posts.show", &.{.{ .name = "id", .value = "a/b c?" }});
    try t.expectEqualStrings("/api/posts/a%2Fb%20c%3F", out.buffered());
    try t.expectError(error.MissingParameter, app.url(&out, "posts.show", &.{}));
    try t.expectError(error.UnknownRoute, app.url(&out, "bad", &.{}));
    var listing: std.Io.Writer = .fixed(&buf);
    try app.writeRoutes(&listing);
    try t.expectEqualStrings("GET\t/api/posts/:id\tposts.show\n", listing.buffered());
}

test "grouped controller routes use one source for matching, URLs and listing" {
    try t.checkAllAllocationFailures(t.allocator, groupLifecycle, .{});
}

test "in-process client decodes JSON through the public HTTP adapter" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/posts/:id", Posts.show);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    var response = try client.get("/posts/5");
    defer response.deinit();
    try response.expectStatus(.ok);
    try response.expectBody("{\"id\":\"5\"}");
    try t.expectEqualStrings("application/json", response.header("Content-Type").?);
    var missing = try client.get("/none");
    defer missing.deinit();
    try missing.expectStatus(.not_found);
}

const Profile = struct {
    name: []const u8,
    pub const rules = .{ .name = .{ .required = true, .min = 3, .max = 20, .custom = checkName } };
    fn checkName(value: []const u8) ?[]const u8 {
        return if (std.ascii.eqlIgnoreCase(value, "admin")) "reserved" else null;
    }
};
fn create(ctx: *b.Context) !void {
    const Input = struct {
        profile: Profile,
        score: u16 = 5,
        pub const rules = .{ .score = .{ .max = 10 } };
    };
    const value = try ctx.validateJson(Input) orelse return;
    ctx.status = .created;
    try ctx.json(.{ .name = value.profile.name, .score = value.score });
}

test "typed JSON validates nested fields, custom rules, defaults and malformed requests" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.route(.POST, "/", create);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    var ok = try client.postJson("/", "{\"profile\":{\"name\":\"Ada\"}}");
    defer ok.deinit();
    try ok.expectStatus(.created);
    try ok.expectBody("{\"name\":\"Ada\",\"score\":5}");
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "{\"profile\":{}}", "profile.name", "required" },
        .{ "{\"profile\":{\"name\":\"Hi\"}}", "profile.name", "min" },
        .{ "{\"profile\":{\"name\":\"admin\"}}", "profile.name", "reserved" },
        .{ "{\"profile\":{\"name\":\"Ada\"},\"score\":11}", "score", "max" },
        .{ "{\"profile\":{\"name\":42}}", "profile.name", "type" },
    }) |case| {
        var res = try client.postJson("/", case[0]);
        defer res.deinit();
        try res.expectStatus(.unprocessable_entity);
        var buf: [128]u8 = undefined;
        try res.expectBody(try std.fmt.bufPrint(&buf, "{{\"field\":\"{s}\",\"code\":\"{s}\"}}", .{ case[1], case[2] }));
    }
    var bad = try client.postJson("/", "{");
    defer bad.deinit();
    try bad.expectStatus(.bad_request);
}

test "environment overrides the dotenv file and debug output is development only" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("APP_PORT", "8123");
    const cfg = try b.Config.fromDotEnv(t.allocator, &env, "# development\r\nAPP_ENV=development\nAPP_DEBUG=true\nAPP_PORT=0\nBAZIG_WORKERS='2'\n");
    try t.expectEqual(8123, cfg.address.getPort());
    try t.expectEqual(2, cfg.workers);
    try t.expect(cfg.diagnostics);
    try t.expect(env.get("APP_ENV") == null);
    try env.put("APP_ENV", "production");
    const prod = try b.Config.fromDotEnv(t.allocator, &env, "APP_ENV=development\nAPP_DEBUG=true");
    try t.expect(!prod.diagnostics);
    try t.expectError(error.InvalidEnvLine, b.Config.fromDotEnv(t.allocator, &env, "missing assignment"));
    try t.expectError(error.InvalidDebug, b.Config.fromDotEnv(t.allocator, &env, "APP_DEBUG=maybe"));
}

fn broken(_: *b.Context) !void {
    return error.ExampleFailure;
}

test "request ids correlate structured logs and development errors without exposing query data" {
    const Log = struct {
        var event: ?b.RequestLog = null;
        fn capture(record: b.RequestLog) void {
            event = record;
        }
    };
    var app = try b.Application.init(t.allocator, .{ .diagnostics = true, .access_log = Log.capture });
    defer app.deinit();
    try app.get("/users/:id", broken);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    var failure = try client.get("/users/private?test=secret");
    defer failure.deinit();
    try failure.expectStatus(.internal_server_error);
    try t.expect(std.mem.findPosLinear(u8, failure.body, 0, "ExampleFailure") != null);
    const id = failure.header("X-Request-Id").?;
    try t.expectEqual(try std.fmt.parseInt(u64, id, 10), Log.event.?.request_id);
    try t.expectEqual(500, Log.event.?.status);
    try t.expectEqualStrings("/users/:id", Log.event.?.route);
    try t.expectEqualStrings("ExampleFailure", Log.event.?.@"error".?);
    var miss = try client.get("/missing");
    defer miss.deinit();
    try t.expect(!std.mem.eql(u8, id, miss.header("X-Request-Id").?));
    try t.expectEqual(404, Log.event.?.status);
    try t.expectEqual(null, Log.event.?.@"error");
}

test "development HTML reports the route with escaping and stays off in production" {
    for ([_]bool{ false, true }) |debug| {
        var app = try b.Application.init(t.allocator, .{ .diagnostics = debug });
        defer app.deinit();
        try app.get("/a&b/:id", broken);
        app.finalize();
        const client = b.testing.Client.init(&app, t.allocator, t.io);
        var res = try client.request(.GET, "/a&b/HiddenValue?q=PrivateValue", "", &.{.{ .name = "Accept", .value = "text/html,application/xhtml+xml" }});
        defer res.deinit();
        try res.expectStatus(.internal_server_error);
        if (debug) {
            try t.expectEqualStrings("text/html; charset=utf-8", res.header("content-type").?);
            try t.expect(std.mem.findPosLinear(u8, res.body, 0, "/a&amp;b/:id") != null);
            try t.expect(std.mem.findPosLinear(u8, res.body, 0, "ExampleFailure") != null);
            try t.expect(std.mem.findPosLinear(u8, res.body, 0, "HiddenValue") == null);
            try t.expect(std.mem.findPosLinear(u8, res.body, 0, "PrivateValue") == null);
        } else try res.expectBody("Internal Server Error");
    }
}

test "validation fails predictably on scratch exhaustion or a non-JSON body" {
    var app = try b.Application.init(t.allocator, .{ .scratch_bytes = 0 });
    defer app.deinit();
    try app.route(.POST, "/", create);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    var other = try client.request(.POST, "/", "text", &.{});
    defer other.deinit();
    try other.expectStatus(.unsupported_media_type);
    var oom = try client.postJson("/", "{\"profile\":{\"name\":\"Ada\"}}");
    defer oom.deinit();
    try oom.expectStatus(.service_unavailable);
}

fn mergeEnvironment(gpa: std.mem.Allocator) !void {
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("DB_DATABASE", "override.sqlite");
    var merged = try b.Config.mergeDotEnv(gpa, &env, "DB_DATABASE=storage/app.sqlite\nSESSION_SECURE_COOKIE='true'\n");
    defer merged.deinit();
    try t.expectEqualStrings("override.sqlite", merged.get("DB_DATABASE").?);
    try t.expectEqualStrings("true", merged.get("SESSION_SECURE_COOKIE").?);
    try t.expectError(error.InvalidEnvLine, b.Config.mergeDotEnv(gpa, &env, "missing assignment"));
}

test "dotenv values reach applications with process overrides" {
    try t.checkAllAllocationFailures(t.allocator, mergeEnvironment, .{});
}
