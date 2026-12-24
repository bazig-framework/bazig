const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const i18n = @import("bazig_i18n");
const Lang = i18n.Translator(@import("lang").catalog);

const lang: Lang = .{};

fn greet(ctx: *bazig.Context) !void {
    const l = lang.select(ctx, .{ .url = ctx.param("locale"), .user = ctx.header("x-user-locale") });
    try ctx.text(try std.fmt.allocPrint(ctx.allocator(), "{s} {f}", .{ l.tag(), lang.t(l, "common.hello", .{ .name = "Ana" }) }));
}

fn plain(ctx: *bazig.Context) !void {
    const l = lang.select(ctx, .{ .cookie = null, .accept_language = false });
    try ctx.text(l.tag());
}

fn expectGreeting(app: *const bazig.Application, path: []const u8, headers: []const std.http.Header, expected: []const u8) !void {
    var res = try bazig.testing.Client.init(app, t.allocator, t.io).request(.GET, path, "", headers);
    defer res.deinit();
    try res.expectBody(expected);
}

test "locale sources apply in order and unsupported values fall through" {
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/hello", greet);
    try app.get("/:locale/hello", greet);
    try app.get("/plain", plain);
    app.finalize();
    const all = [_]std.http.Header{
        .{ .name = "X-User-Locale", .value = "fr" },
        .{ .name = "Cookie", .value = "theme=dark; locale=ar" },
        .{ .name = "Accept-Language", .value = "fr-CA, en;q=0.5" },
    };
    try expectGreeting(&app, "/fr-CA/hello", &all, "fr-CA Allô, Ana!");
    try expectGreeting(&app, "/de/hello", &all, "fr Bonjour, Ana !");
    try expectGreeting(&app, "/hello", all[1..], "ar Hello, Ana!");
    try expectGreeting(&app, "/hello", &.{ .{ .name = "Cookie", .value = "locale=xx" }, all[2] }, "fr-CA Allô, Ana!");
    try expectGreeting(&app, "/hello", &.{.{ .name = "Accept-Language", .value = "de, *" }}, "en Hello, Ana!");
    try expectGreeting(&app, "/plain", &all, "en");
}

const Worker = struct {
    fn run(app: *const bazig.Application, header: []const u8, expected: []const u8, failures: *std.atomic.Value(u32)) void {
        for (0..50) |_| expectGreeting(app, "/hello", &.{.{ .name = "Accept-Language", .value = header }}, expected) catch {
            _ = failures.fetchAdd(1, .monotonic);
        };
    }
};

test "concurrent requests keep their own locale" {
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/hello", greet);
    app.finalize();
    var failures = std.atomic.Value(u32).init(0);
    const a = try std.Thread.spawn(.{}, Worker.run, .{ &app, "fr", "fr Bonjour, Ana !", &failures });
    const b = try std.Thread.spawn(.{}, Worker.run, .{ &app, "en", "en Hello, Ana!", &failures });
    Worker.run(&app, "fr-CA", "fr-CA Allô, Ana!", &failures);
    a.join();
    b.join();
    try t.expectEqual(@as(u32, 0), failures.load(.monotonic));
}

const Signup = struct {
    name: []const u8,
    age: i64 = 18,
    pub const rules = .{ .name = .{ .required = true, .min = 3, .max = 20 }, .age = .{ .min = 13 } };
};

fn legacy(ctx: *bazig.Context) !void {
    _ = try ctx.validateJson(Signup) orelse return;
    try ctx.text("ok");
}

fn localized(ctx: *bazig.Context) !void {
    _ = try lang.read(ctx, lang.select(ctx, .{}), Signup) orelse return;
    try ctx.text("ok");
}

fn post(app: *const bazig.Application, path: []const u8, body: []const u8, accept: []const u8) !bazig.testing.Response {
    return bazig.testing.Client.init(app, t.allocator, t.io).request(.POST, path, body, &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept-Language", .value = accept },
    });
}

test "localized validation keeps the legacy field and code for the same input" {
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.route(.POST, "/legacy", legacy);
    try app.route(.POST, "/localized", localized);
    app.finalize();
    const cases = .{
        .{ "{\"name\":\"Al\"}", "{\"field\":\"name\",\"code\":\"min\"}", "fr", "{\"field\":\"name\",\"code\":\"min\",\"message\":\"Le champ Nom doit contenir au moins 3 octets.\",\"params\":{\"min\":3,\"max\":20}}" },
        .{ "{\"name\":\"Alice\",\"age\":5}", "{\"field\":\"age\",\"code\":\"min\"}", "en", "{\"field\":\"age\",\"code\":\"min\",\"message\":\"age must be at least 13.\",\"params\":{\"min\":13}}" },
        .{ "{}", "{\"field\":\"name\",\"code\":\"required\"}", "fr-CA", "{\"field\":\"name\",\"code\":\"required\",\"message\":\"Le champ Nom est obligatoire.\",\"params\":{\"min\":3,\"max\":20}}" },
        .{ "{\"name\":\"Alice\",\"x\":1}", "{\"field\":\"\",\"code\":\"unknown_field\"}", "fr", "{\"field\":\"\",\"code\":\"unknown_field\",\"message\":\"Le champ  est invalide.\",\"params\":{}}" },
    };
    inline for (cases) |case| {
        var old = try post(&app, "/legacy", case[0], case[2]);
        defer old.deinit();
        try old.expectStatus(.unprocessable_entity);
        try old.expectBody(case[1]);
        var new = try post(&app, "/localized", case[0], case[2]);
        defer new.deinit();
        try new.expectStatus(.unprocessable_entity);
        try new.expectBody(case[3]);
    }
    var ok = try post(&app, "/localized", "{\"name\":\"Alice\"}", "fr");
    defer ok.deinit();
    try ok.expectBody("ok");
    var bad = try post(&app, "/localized", "{", "fr");
    defer bad.deinit();
    try bad.expectStatus(.bad_request);
}
