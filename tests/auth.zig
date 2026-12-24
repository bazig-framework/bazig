const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const db = @import("bazig_sqlite");
const auth = db.auth;

const password = "one demo passphrase";

const App = struct {
    pool: db.Pool,
    browser: auth.Browser,

    fn borrow(ctx: *bazig.Context) !struct { *App, db.Connection } {
        const app = try ctx.service(App);
        return .{ app, try app.pool.acquire() };
    }
};

fn loginPage(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const session = try app.browser.visitor(ctx, conn);
    try ctx.html(try std.fmt.allocPrint(ctx.allocator(), "<input name=\"_csrf\" value=\"{s}\">", .{&session.csrf}));
}

fn login(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const form = try ctx.form() orelse return;
    const session = try app.browser.visitor(ctx, conn);
    if (!try app.browser.verifyCsrf(ctx, session, form)) return;
    if (!try app.browser.login(ctx, conn, session, form.get("username") orelse "", form.get("password") orelse "")) {
        ctx.status = .unprocessable_entity;
        return ctx.html("Invalid username or password");
    }
    try ctx.redirect("/");
}

fn home(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const session = try app.browser.requireUserSession(ctx, conn) orelse return;
    try ctx.html(try std.fmt.allocPrint(ctx.allocator(), "user {d} <input name=\"_csrf\" value=\"{s}\">", .{ session.user_id.?, &session.csrf }));
}

fn save(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const form = try ctx.form() orelse return;
    const session = try app.browser.requireUserSession(ctx, conn) orelse return;
    if (!try app.browser.verifyCsrf(ctx, session, form)) return;
    try ctx.text("saved");
}

fn logout(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const form = try ctx.form() orelse return;
    const session = try app.browser.requireUserSession(ctx, conn) orelse return;
    if (!try app.browser.verifyCsrf(ctx, session, form)) return;
    try app.browser.logout(ctx, conn, session);
    try ctx.redirect("/login");
}

const Fixture = struct {
    state: App,
    app: bazig.Application,

    /// Lives at a stable address because the application points at `state`.
    fn init(fixture: *Fixture) !void {
        fixture.state = .{ .pool = try db.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 1 }), .browser = .{ .gpa = t.allocator } };
        errdefer fixture.state.pool.deinit();
        const conn = try fixture.state.pool.acquire();
        defer fixture.state.pool.release(conn);
        try conn.script(auth.schema.up);
        try auth.register(conn, t.io, t.allocator, "writer", password);
        fixture.app = try bazig.Application.init(t.allocator, .{});
        errdefer fixture.app.deinit();
        try fixture.app.provide(&fixture.state);
        try fixture.app.get("/login", loginPage);
        try fixture.app.route(.POST, "/login", login);
        try fixture.app.get("/", home);
        try fixture.app.route(.POST, "/notes", save);
        try fixture.app.route(.POST, "/logout", logout);
        fixture.app.finalize();
    }

    fn deinit(fixture: *Fixture) void {
        fixture.app.deinit();
        fixture.state.pool.deinit();
    }

    fn browser(fixture: *Fixture) bazig.testing.Browser {
        return .init(&fixture.app, t.allocator, t.io);
    }

    fn withCookie(fixture: *Fixture, path: []const u8, cookie: []const u8) !bazig.testing.Response {
        return bazig.testing.Client.init(&fixture.app, t.allocator, t.io).request(.GET, path, "", &.{.{ .name = "Cookie", .value = cookie }});
    }
};

fn csrf(res: *const bazig.testing.Response) ![]const u8 {
    const marker = "name=\"_csrf\" value=\"";
    const start = (std.mem.find(u8, res.body, marker) orelse return error.MissingToken) + marker.len;
    if (res.body.len < start + 64) return error.MissingToken;
    return res.body[start..][0..64];
}

fn signIn(browser: *bazig.testing.Browser, user: []const u8, secret: []const u8) !bazig.testing.Response {
    var page = try browser.get("/login");
    defer page.deinit();
    var body: [256]u8 = undefined;
    return browser.postForm("/login", try std.fmt.bufPrint(&body, "_csrf={s}&username={s}&password={s}", .{ try csrf(&page), user, secret }));
}

test "guests are redirected and receive a session for the login form" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var browser = fixture.browser();
    defer browser.deinit();
    var home_page = try browser.get("/");
    defer home_page.deinit();
    try home_page.expectStatus(.see_other);
    try t.expectEqualStrings("/login", home_page.header("location").?);
    try t.expect(home_page.header("set-cookie") == null);
    var page = try browser.get("/login");
    defer page.deinit();
    try page.expectStatus(.ok);
    const cookie = page.header("set-cookie").?;
    try t.expect(std.mem.startsWith(u8, cookie, "bazig_session="));
    try t.expect(std.mem.endsWith(u8, cookie, "; Path=/; HttpOnly; SameSite=Lax"));
    try t.expectEqual(64, (try csrf(&page)).len);
}

test "login rejects a bad token, unknown users and wrong passwords alike" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var browser = fixture.browser();
    defer browser.deinit();
    var page = try browser.get("/login");
    page.deinit();
    var forged = try browser.postForm("/login", "_csrf=forged&username=writer&password=one+demo+passphrase");
    defer forged.deinit();
    try forged.expectStatus(.forbidden);
    for ([_][2][]const u8{ .{ "nobody", "one+demo+passphrase" }, .{ "writer", "wrong+passphrase" } }) |case| {
        var res = try signIn(&browser, case[0], case[1]);
        defer res.deinit();
        try res.expectStatus(.unprocessable_entity);
        try res.expectBody("Invalid username or password");
    }
}

test "login rotates the session and protects posts" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var browser = fixture.browser();
    defer browser.deinit();
    var guest = try browser.get("/login");
    defer guest.deinit();
    const guest_cookie = try t.allocator.dupe(u8, browser.cookie.?);
    defer t.allocator.free(guest_cookie);
    var signed = try signIn(&browser, "writer", "one+demo+passphrase");
    defer signed.deinit();
    try signed.expectStatus(.see_other);
    try t.expectEqualStrings("/", signed.header("location").?);
    try t.expect(!std.mem.eql(u8, guest_cookie, browser.cookie.?));
    var stale = try fixture.withCookie("/", guest_cookie);
    defer stale.deinit();
    try stale.expectStatus(.see_other);
    var page = try browser.get("/");
    defer page.deinit();
    try page.expectStatus(.ok);
    try t.expect(std.mem.startsWith(u8, page.body, "user 1 "));
    var forged = try browser.postForm("/notes", "_csrf=0000000000000000000000000000000000000000000000000000000000000000");
    defer forged.deinit();
    try forged.expectStatus(.forbidden);
    var body: [128]u8 = undefined;
    var saved = try browser.postForm("/notes", try std.fmt.bufPrint(&body, "_csrf={s}", .{try csrf(&page)}));
    defer saved.deinit();
    try saved.expectBody("saved");
}

test "logout revokes the session" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var browser = fixture.browser();
    defer browser.deinit();
    var signed = try signIn(&browser, "writer", "one+demo+passphrase");
    signed.deinit();
    const cookie = try t.allocator.dupe(u8, browser.cookie.?);
    defer t.allocator.free(cookie);
    var page = try browser.get("/");
    defer page.deinit();
    var body: [128]u8 = undefined;
    var out = try browser.postForm("/logout", try std.fmt.bufPrint(&body, "_csrf={s}", .{try csrf(&page)}));
    defer out.deinit();
    try out.expectStatus(.see_other);
    try t.expectEqualStrings("/login", out.header("location").?);
    try t.expectEqualStrings("bazig_session=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax", out.header("set-cookie").?);
    try t.expect(browser.cookie == null);
    var replay = try fixture.withCookie("/", cookie);
    defer replay.deinit();
    try replay.expectStatus(.see_other);
}

test "malformed, expired and orphaned cookies act as guests" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const conn = try fixture.state.pool.acquire();
    const expired = try auth.issue(conn, t.io, null, 1, 1000);
    const orphan = try auth.issue(conn, t.io, null, 1, std.Io.Clock.real.now(t.io).toSeconds());
    try conn.exec("DELETE FROM users", &.{});
    fixture.state.pool.release(conn);
    var cookies: [5][90]u8 = undefined;
    for ([_][]const u8{
        "bazig_session=short",
        "bazig_session=" ++ @as([64]u8, @splat('g')),
        "other=1; bazig_session",
        try std.fmt.bufPrint(&cookies[0], "bazig_session={s}", .{&expired.token}),
        try std.fmt.bufPrint(&cookies[1], "theme=dark; bazig_session={s}", .{&orphan.token}),
    }) |cookie| {
        var res = try fixture.withCookie("/", cookie);
        defer res.deinit();
        try res.expectStatus(.see_other);
        try t.expectEqualStrings("/login", res.header("location").?);
    }
}

test "a repeated session cookie signs out and HTTPS uses a host-only name (SR-13)" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const conn = try fixture.state.pool.acquire();
    const live = try auth.issue(conn, t.io, null, 1, std.Io.Clock.real.now(t.io).toSeconds());
    fixture.state.pool.release(conn);
    var buf: [2][192]u8 = undefined;
    const single = try std.fmt.bufPrint(&buf[0], "bazig_session={s}", .{&live.token});
    var signed = try fixture.withCookie("/", single);
    defer signed.deinit();
    try signed.expectStatus(.ok);
    var doubled = try fixture.withCookie("/", try std.fmt.bufPrint(&buf[1], "{s}; {s}", .{ single, single }));
    defer doubled.deinit();
    try doubled.expectStatus(.see_other);
    try t.expectEqualStrings("__Host-bazig_session", (auth.Browser{ .gpa = t.allocator, .secure = true }).cookieName());
}

test "unknown accounts fail like wrong passwords" {
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    try conn.script(auth.schema.up);
    try auth.register(conn, t.io, t.allocator, "writer", password);
    try t.expectError(error.InvalidCredentials, auth.authenticate(conn, t.io, t.allocator, "nobody", password));
    try t.expectError(error.InvalidCredentials, auth.authenticate(conn, t.io, t.allocator, "WRITER", "wrong passphrase"));
    try t.expectEqual(1, try auth.authenticate(conn, t.io, t.allocator, "WRITER", password));
    try t.expectEqualStrings("0001_identity", auth.schema.id);
}
