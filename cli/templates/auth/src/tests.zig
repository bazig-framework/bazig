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
        try fixture.app.provide(&fixture.state);
        try routes.register(&fixture.app);
        fixture.app.finalize();
    }

    fn deinit(fixture: *Fixture) void {
        fixture.app.deinit();
        fixture.state.pool.deinit();
        fixture.db.deinit();
    }
};

fn token(res: *const bazig.testing.Response) ![]const u8 {
    const marker = "name=\"_csrf\" value=\"";
    const start = (std.mem.find(u8, res.body, marker) orelse return error.MissingToken) + marker.len;
    if (res.body.len < start + 64) return error.MissingToken;
    return res.body[start..][0..64];
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

test "Identity pages and form errors use the requested language" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var br: bazig.testing.Browser = .init(&f.app, t.allocator, t.io);
    defer br.deinit();
    const french = std.http.Header{ .name = "Accept-Language", .value = "fr-CA,fr;q=0.9,en;q=0.8" };
    var login = try br.request(.GET, "/login", "", &.{french});
    defer login.deinit();
    try login.expectStatus(.ok);
    try t.expect(contains(login.body, "lang=\"fr\"") and contains(login.body, "Se connecter"));
    var bad = try br.request(.POST, "/verify", "_csrf=" ++ (try token(&login))[0..64].*, &.{
        french, .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
    });
    defer bad.deinit();
    try bad.expectStatus(.unprocessable_entity);
    try t.expect(contains(bad.body, "Vérifiez le code de confirmation."));
    var fallback = try br.get("/login");
    defer fallback.deinit();
    try t.expect(contains(fallback.body, "lang=\"en\"") and contains(fallback.body, "Sign in"));
}

test "registration mail uses the language of the submitting request" {
    if (comptime !database.registration_open) return error.SkipZigTest;
    const mail = @import("bazig_mail");
    const Identity = @import("bazig_notifications").Identity;
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = .{ .email = "team@example.org" } };
    const identity = Identity{
        .gpa = t.allocator,
        .io = t.io,
        .mailer = &mailer,
        .app_url = "https://example.org",
        .translations = Identity.Translations.of(&@import("views.zig").lang, "Bazig"),
    };
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.state.mail = &identity;
    var br: bazig.testing.Browser = .init(&f.app, t.allocator, t.io);
    defer br.deinit();
    var page = try br.get("/register");
    defer page.deinit();
    try t.expect(contains(page.body, "pattern=\"[A-Za-z0-9_\\-]{3,40}\""));
    var buf: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&buf, "_csrf={s}&email=ash@example.org&password=time+for+coffee&username=ash", .{try token(&page)});
    var res = try br.request(.POST, "/register", body, &.{
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
        .{ .name = "Accept-Language", .value = "fr" },
    });
    defer res.deinit();
    try res.expectStatus(.see_other);
    const sent = fake.find(Identity.Mail, "ash@example.org") orelse return error.NotSent;
    try t.expectEqualStrings("Vérifiez votre adresse e-mail pour Bazig", sent.subject);
}

test "register, verify, persistent login, policy, scoped bearer, logout and recovery" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var br: bazig.testing.Browser = .init(&f.app, t.allocator, t.io);
    defer br.deinit();
    var buf: [1024]u8 = undefined;
    var login = try br.get("/login");
    defer login.deinit();
    const csrf = try token(&login);
    const params = "_csrf={s}&email=ash@example.org&password=time+for+coffee&username=ash&remember=1";
    var signed = if (comptime database.registration_open) blk: {
        var denied = try br.postForm("/register", "_csrf=no");
        defer denied.deinit();
        try denied.expectStatus(.forbidden);
        var created = try br.postForm("/register", try std.fmt.bufPrint(&buf, params, .{csrf}));
        defer created.deinit();
        try created.expectStatus(.see_other);
        const verification = f.fake.last.?.token;
        var verify = try br.postForm("/verify", try std.fmt.bufPrint(&buf, "_csrf={s}&code={s}", .{ csrf, &verification }));
        defer verify.deinit();
        try verify.expectStatus(.see_other);
        break :blk try br.postForm("/login", try std.fmt.bufPrint(&buf, params, .{csrf}));
    } else blk: {
        {
            const conn = try f.state.pool.acquire();
            defer f.state.pool.release(conn);
            _ = try commands.createAdmin(conn.db(), t.io, t.allocator, "ash", "ash@example.org", "time for coffee", false);
        }
        break :blk try br.postForm("/login", try std.fmt.bufPrint(&buf, params, .{csrf}));
    };
    defer signed.deinit();
    try signed.expectStatus(.see_other);
    const cookie = signed.header("set-cookie").?;
    try t.expect(contains(cookie, "Max-Age=2592000") and contains(cookie, "Secure"));
    var account = try br.get("/");
    defer account.deinit();
    try account.expectStatus(.ok);
    try t.expect(account.header("set-cookie") == null);
    const rotated = try token(&account);
    try t.expect(!std.mem.eql(u8, csrf, rotated));
    var denied_admin = try br.get("/admin");
    defer denied_admin.deinit();
    try denied_admin.expectStatus(.forbidden);
    {
        const c = try f.state.pool.acquire();
        defer f.state.pool.release(c);
        try c.db().script("INSERT INTO roles VALUES(1,'editor');INSERT INTO permissions VALUES(1,'admin');INSERT INTO role_permissions VALUES(1,1);INSERT INTO user_roles VALUES(1,1);");
    }
    var allowed = try br.get("/admin");
    defer allowed.deinit();
    try allowed.expectStatus(.ok);
    var issue = try br.postForm("/tokens", try std.fmt.bufPrint(&buf, "_csrf={s}", .{rotated}));
    defer issue.deinit();
    try issue.expectStatus(.ok);
    var tokens = try br.request(.GET, "/", "", &.{.{ .name = "Accept-Language", .value = "fr" }});
    defer tokens.deinit();
    try tokens.expectStatus(.ok);
    try t.expect(contains(tokens.body, "Votre compte"));
    try t.expect(contains(tokens.body, "Révoquer tous les jetons") and contains(tokens.body, "name=\"id\" value=\"1\""));
    const start = std.mem.find(u8, issue.body, "bzg_1_") orelse return error.MissingCredential;
    const key = issue.body[start..][0..70];
    const value = try std.fmt.bufPrint(&buf, "Bearer {s}", .{key});
    const headers = [_]std.http.Header{.{ .name = "Authorization", .value = value }};
    var ok = try br.request(.GET, "/api/me", "", &headers);
    defer ok.deinit();
    try ok.expectStatus(.ok);
    var forbidden = try br.request(.GET, "/api/export", "", &headers);
    defer forbidden.deinit();
    try forbidden.expectStatus(.forbidden);
    var temp: [128]u8 = undefined;
    var revoke = try br.postForm("/tokens/revoke", try std.fmt.bufPrint(&temp, "_csrf={s}&id=1", .{rotated}));
    defer revoke.deinit();
    try revoke.expectStatus(.see_other);
    var expired = try br.request(.GET, "/api/me", "", &headers);
    defer expired.deinit();
    try expired.expectStatus(.unauthorized);
    try t.expectEqualStrings("Bearer", expired.header("www-authenticate").?);
    var logout = try br.postForm("/logout", try std.fmt.bufPrint(&buf, "_csrf={s}", .{rotated}));
    defer logout.deinit();
    try logout.expectStatus(.see_other);
    try t.expect(contains(logout.header("set-cookie").?, "Max-Age=0"));
    var guest = try br.get("/forgot");
    defer guest.deinit();
    const form = "_csrf={s}&email={s}";
    const fresh = try token(&guest);
    var missing = try br.postForm("/forgot", try std.fmt.bufPrint(&buf, form, .{ fresh, "nobody@example.org" }));
    defer missing.deinit();
    var forgot = try br.postForm("/forgot", try std.fmt.bufPrint(&buf, form, .{ fresh, "ash@example.org" }));
    defer forgot.deinit();
    for ([_]*bazig.testing.Response{ &missing, &forgot }) |res| {
        try res.expectStatus(.see_other);
        try t.expectEqualStrings("/reset", res.header("location").?);
    }
    var reset = try br.postForm("/reset", try std.fmt.bufPrint(&buf, "_csrf={s}&code={s}&password=apples+and+oranges", .{ fresh, &f.fake.last.?.token }));
    defer reset.deinit();
    try reset.expectStatus(.see_other);
    f.state.limiter.limit = 1;
    var limited = try br.postForm("/forgot", try std.fmt.bufPrint(&buf, form, .{ fresh, "ash@example.org" }));
    defer limited.deinit();
    try limited.expectStatus(.too_many_requests);
    try t.expect((try std.fmt.parseInt(u32, limited.header("retry-after").?, 10)) > 0);
}

test "closed registration hides register and admin:create grants a verified admin" {
    if (comptime database.registration_open) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var br: bazig.testing.Browser = .init(&f.app, t.allocator, t.io);
    defer br.deinit();
    var missing = try br.get("/register");
    defer missing.deinit();
    try missing.expectStatus(.not_found);
    {
        const conn = try f.state.pool.acquire();
        defer f.state.pool.release(conn);
        const uid = try commands.createAdmin(conn.db(), t.io, t.allocator, "root", "root@example.test", "root passphrase 123", true);
        var set = try auth.rbac.loadPermissions(conn.db(), t.allocator, uid);
        defer set.deinit();
        try t.expect(set.has("admin"));
        const store: auth.Store = .{ .conn = conn.db(), .io = t.io, .gpa = t.allocator, .notifier = f.fake.notifier() };
        try t.expect(try store.isEmailVerified(uid));
    }
    var login = try br.get("/login");
    defer login.deinit();
    try login.expectStatus(.ok);
    try t.expect(!contains(login.body, "/register"));
    var buf: [256]u8 = undefined;
    var signed = try br.postForm("/login", try std.fmt.bufPrint(&buf, "_csrf={s}&email=root@example.test&password=root+passphrase+123", .{try token(&login)}));
    defer signed.deinit();
    try signed.expectStatus(.see_other);
    var admin = try br.get("/admin");
    defer admin.deinit();
    try admin.expectStatus(.ok);
    try t.expect(contains(admin.body, "Administrator access granted."));
    var forgot = try br.get("/forgot");
    defer forgot.deinit();
    try forgot.expectStatus(.ok);
    var verify = try br.get("/verify");
    defer verify.deinit();
    try verify.expectStatus(.ok);
}

test "attempts are limited per client across sessions and spoofed X-Forwarded-For (SR-6)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.state.clients.limit = 2;
    var buf: [256]u8 = undefined;
    for ([_]std.http.Status{ .unprocessable_entity, .unprocessable_entity, .too_many_requests }, 0..) |expected, i| {
        var br: bazig.testing.Browser = .init(&f.app, t.allocator, t.io);
        defer br.deinit();
        var page = try br.get("/verify");
        defer page.deinit();
        const spoof = try std.fmt.allocPrint(t.allocator, "198.51.100.{d}", .{i});
        defer t.allocator.free(spoof);
        var res = try br.request(.POST, "/verify", try std.fmt.bufPrint(&buf, "_csrf={s}&code=wrong", .{try token(&page)}), &.{
            .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
            .{ .name = "X-Forwarded-For", .value = spoof },
        });
        defer res.deinit();
        try res.expectStatus(expected);
    }
    var other: bazig.testing.Browser = .init(&f.app, t.allocator, t.io);
    defer other.deinit();
    other.client.peer = try .parse("203.0.113.5", 0);
    var page = try other.get("/verify");
    defer page.deinit();
    var res = try other.postForm("/verify", try std.fmt.bufPrint(&buf, "_csrf={s}&code=wrong", .{try token(&page)}));
    defer res.deinit();
    try res.expectStatus(.unprocessable_entity);
}

test "confirmation links prefill code on GET without consuming the token" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var br: bazig.testing.Browser = .init(&f.app, t.allocator, t.io);
    defer br.deinit();
    const sample = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var verify = try br.get("/verify?code=" ++ sample);
    defer verify.deinit();
    try verify.expectStatus(.ok);
    try t.expect(contains(verify.body, "name=\"code\" value=\"" ++ sample ++ "\""));
    try t.expectEqualStrings("no-store", verify.header("cache-control").?);
    var reset = try br.get("/reset?code=" ++ sample);
    defer reset.deinit();
    try reset.expectStatus(.ok);
    try t.expect(contains(reset.body, "name=\"code\" value=\"" ++ sample ++ "\""));
    try t.expectEqualStrings("no-store", reset.header("cache-control").?);
}
