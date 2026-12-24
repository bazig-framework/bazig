const std = @import("std");
const bazig = @import("bazig");
const auth = @import("bazig_auth");
const database = @import("database");
const commands = @import("commands.zig");
const routes = @import("routes.zig");
const App = routes.App;
const t = std.testing;

const Fixture = struct {
    state: App,
    db: database.testing.Db,
    frontend: @import("app.zig").State,
    fake: auth.FakeNotifier = .{},
    app: bazig.Application,

    fn init(fixture: *Fixture) !void {
        fixture.fake = .{};
        fixture.db = try database.testing.open(t.allocator, t.io);
        errdefer fixture.db.deinit();
        fixture.state = .{
            .pool = fixture.db.pool,
            .notifier = fixture.fake.notifier(),
            .secure = true,
            .roles = true,
        };
        errdefer fixture.state.pool.deinit();
        {
            const conn = try fixture.state.pool.acquire();
            defer fixture.state.pool.release(conn);
            var buffer: [512]u8 = undefined;
            var log: std.Io.Writer = .fixed(&buffer);
            try database.migrate(conn.db(), t.allocator, true, .up, &log);
        }
        fixture.app = try bazig.Application.init(t.allocator, .{});
        errdefer fixture.app.deinit();
        const frontend = @import("app.zig");
        fixture.frontend = if (@hasDecl(frontend, "SpaAssets")) try frontend.State.init(t.allocator, t.io, false) else try frontend.State.init(t.allocator, t.io, .{}, null, null, false);
        errdefer fixture.frontend.deinit();
        fixture.frontend.account = &fixture.state;
        try frontend.register(&fixture.app, &fixture.frontend);
        try routes.register(&fixture.app);
        fixture.app.finalize();
    }

    fn deinit(fixture: *Fixture) void {
        fixture.app.deinit();
        fixture.frontend.deinit();
        fixture.state.pool.deinit();
        fixture.db.deinit();
    }
};

fn post(br: *bazig.testing.Browser, comptime action: []const u8, csrf: []const u8, body: []const u8, status: std.http.Status) !void {
    var response = try br.request(.POST, "/api/account/" ++ action, body, &.{
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
        .{ .name = "X-CSRF-Token", .value = csrf },
    });
    defer response.deinit();
    try response.expectStatus(status);
}

fn session(br: *bazig.testing.Browser, expected: ?i64) ![64]u8 {
    var res = try br.get("/api/account/session");
    defer res.deinit();
    try res.expectStatus(.ok);
    try t.expectEqualStrings("no-store", res.header("cache-control").?);
    const data = try std.json.parseFromSlice(struct { csrf: []const u8, user_id: ?i64, verified: bool, tokens: []i64 }, t.allocator, res.body, .{});
    defer data.deinit();
    try t.expectEqual(expected, data.value.user_id);
    try t.expectEqual(expected != null, data.value.verified);
    try t.expectEqual(64, data.value.csrf.len);
    return data.value.csrf[0..64].*;
}

test "session rotation, verification, scoped tokens and recovery" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var br: bazig.testing.Browser = .init(&f.app, t.allocator, t.io);
    defer br.deinit();
    var buf: [256]u8 = undefined;
    const csrf = try session(&br, null);
    const fields = "email=ash@example.org&username=ash&password=time+for+coffee";
    if (comptime database.registration_open) {
        try post(&br, "register", &csrf, fields, .ok);
        try post(&br, "verify", &csrf, try std.fmt.bufPrint(&buf, "code={s}", .{&f.fake.last.?.token}), .ok);
    } else {
        var missing = try br.request(.POST, "/api/account/register", fields, &.{
            .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
            .{ .name = "X-CSRF-Token", .value = &csrf },
        });
        defer missing.deinit();
        try missing.expectStatus(.not_found);
        {
            const conn = try f.state.pool.acquire();
            defer f.state.pool.release(conn);
            _ = try commands.createAdmin(conn.db(), t.io, t.allocator, "ash", "ash@example.org", "time for coffee", true);
        }
    }
    try post(&br, "login", &csrf, fields, .ok);
    const rotated = try session(&br, 1);
    try t.expect(!std.mem.eql(u8, &csrf, &rotated));
    try post(&br, "tokens", &csrf, "", .forbidden);
    var issue = try br.postForm("/api/account/tokens", try std.fmt.bufPrint(&buf, "_csrf={s}", .{&rotated}));
    defer issue.deinit();
    try issue.expectStatus(.ok);
    const data = try std.json.parseFromSlice(struct { token: []const u8 }, t.allocator, issue.body, .{});
    defer data.deinit();
    const headers = [_]std.http.Header{.{ .name = "Authorization", .value = try std.fmt.bufPrint(&buf, "Bearer {s}", .{data.value.token}) }};
    var ok = try br.request(.GET, "/api/me", "", &headers);
    defer ok.deinit();
    try ok.expectStatus(.ok);
    var denied = try br.request(.GET, "/api/export", "", &headers);
    defer denied.deinit();
    try denied.expectStatus(.forbidden);
    try post(&br, "tokens/revoke", &rotated, "id=1", .ok);
    var expired = try br.request(.GET, "/api/me", "", &headers);
    defer expired.deinit();
    try expired.expectStatus(.unauthorized);
    try post(&br, "logout", &rotated, "", .ok);
    const fresh = try session(&br, null);
    try post(&br, "forgot", &fresh, "email=ash@example.org", .ok);
    try post(&br, "reset", &fresh, try std.fmt.bufPrint(&buf, "code={s}&password=apples+and+oranges", .{&f.fake.last.?.token}), .ok);
    try post(&br, "login", &fresh, "email=ash@example.org&password=apples+and+oranges", .ok);
}

test "attempts are limited per client across sessions and spoofed X-Forwarded-For (SR-6)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.state.clients.limit = 2;
    for (0..3) |i| {
        var br: bazig.testing.Browser = .init(&f.app, t.allocator, t.io);
        defer br.deinit();
        const csrf = try session(&br, null);
        var spoof: [16]u8 = undefined;
        var res = try br.request(.POST, "/api/account/verify", "code=wrong", &.{
            .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
            .{ .name = "X-CSRF-Token", .value = &csrf },
            .{ .name = "X-Forwarded-For", .value = try std.fmt.bufPrint(&spoof, "198.51.100.{d}", .{i}) },
        });
        defer res.deinit();
        try t.expectEqual(i == 2, res.status == .too_many_requests);
    }
    var other: bazig.testing.Browser = .init(&f.app, t.allocator, t.io);
    defer other.deinit();
    other.client.peer = try .parse("203.0.113.5", 0);
    const csrf = try session(&other, null);
    var res = try other.request(.POST, "/api/account/verify", "code=wrong", &.{
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
        .{ .name = "X-CSRF-Token", .value = &csrf },
    });
    defer res.deinit();
    try t.expect(res.status != .too_many_requests);
}
