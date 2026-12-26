const std = @import("std");
const t = std.testing;
const b = @import("bazig");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const pg = @import("bazig_postgres");
const mysql = @import("bazig_mysql");

const auth = @import("bazig_auth");
const pw = "coffee before sunrise";
const addr = "river@example.org";

test "identity on SQLite" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try exercise(raw.db());
}

fn bootstrap(client: *b.testing.Browser, user_id: ?i64) ![64]u8 {
    var res = try client.get("/session");
    defer res.deinit();
    try res.expectStatus(.ok);
    try t.expectEqualStrings("application/json", res.header("content-type").?);
    try t.expectEqualStrings("no-store", res.header("cache-control").?);
    if (res.header("set-cookie")) |cookie| try t.expect(std.mem.find(u8, cookie, "HttpOnly") != null);
    const State = struct { csrf: []const u8, user_id: ?i64 };
    const parsed = try std.json.parseFromSlice(State, t.allocator, res.body, .{});
    defer parsed.deinit();
    try t.expectEqual(user_id, parsed.value.user_id);
    try t.expectEqual(64, parsed.value.csrf.len);
    return parsed.value.csrf[0..64].*;
}

test "browser bootstrap and session-bound CSRF for headers and forms across login" {
    const Routes = struct {
        const browser: auth.Browser = .{};

        fn session(ctx: *b.Context) !void {
            try browser.bootstrap(ctx, (try ctx.service(auth.Store)).*);
        }

        fn login(ctx: *b.Context) !void {
            const store = (try ctx.service(auth.Store)).*;
            const visitor = try browser.visitor(ctx, store);
            if (!try auth.Browser.verifyCsrf(ctx, visitor, null)) return;
            try browser.login(ctx, store, visitor, addr, pw, false);
            try ctx.text("ok");
        }

        fn submit(ctx: *b.Context) !void {
            const visitor = try browser.visitor(ctx, (try ctx.service(auth.Store)).*);
            const form = try ctx.form() orelse return;
            if (!try auth.Browser.verifyCsrf(ctx, visitor, form)) return;
            try ctx.text("ok");
        }
    };
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try db.migrate(raw.db(), t.allocator, &.{auth.schema}, .up, &out);
    var fake: auth.FakeNotifier = .{};
    var store = auth.Store{ .conn = raw.db(), .io = t.io, .gpa = t.allocator, .notifier = fake.notifier() };
    const uid = try store.register("River", addr, pw, 10);
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&store);
    try app.get("/session", Routes.session);
    try app.route(.POST, "/login", Routes.login);
    try app.route(.POST, "/submit", Routes.submit);
    app.finalize();
    var br = b.testing.Browser.init(&app, t.allocator, t.io);
    defer br.deinit();
    const guest = try bootstrap(&br, null);
    try t.expectEqual(guest, try bootstrap(&br, null));
    var missing = try br.request(.POST, "/login", "", &.{});
    defer missing.deinit();
    try missing.expectStatus(.forbidden);
    const header: std.http.Header = .{ .name = "x-csrf-token", .value = &guest };
    var other = try br.client.request(.POST, "/login", "", &.{header});
    defer other.deinit();
    try other.expectStatus(.forbidden);
    var login = try br.request(.POST, "/login", "", &.{header});
    defer login.deinit();
    try login.expectStatus(.ok);
    const signed = try bootstrap(&br, uid);
    try t.expect(!std.mem.eql(u8, &guest, &signed));
    var stale = try br.request(.POST, "/login", "", &.{header});
    defer stale.deinit();
    try stale.expectStatus(.forbidden);
    var old_form = try br.postForm("/submit", "_csrf=" ++ guest);
    defer old_form.deinit();
    try old_form.expectStatus(.forbidden);
    var conflict = try br.request(.POST, "/submit", "_csrf=" ++ signed, &.{
        header, .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
    });
    defer conflict.deinit();
    try conflict.expectStatus(.forbidden);
    var valid = try br.postForm("/submit", "_csrf=" ++ signed);
    defer valid.deinit();
    try valid.expectStatus(.ok);
}

fn exercise(conn: db.Conn) !void {
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const migrations = [_]db.Migration{ auth.schema, auth.rbac.schema };
    try db.migrate(conn, t.allocator, &migrations, .up, &out);
    var fake: auth.FakeNotifier = .{};
    const store = auth.Store{ .conn = conn, .io = t.io, .gpa = t.allocator, .notifier = fake.notifier(), .recovery_floor = .zero };
    const uid = try store.register("River", "River@Example.org", pw, 10);
    try t.expectEqualStrings(addr, fake.last.?.email());
    try t.expectError(error.Constraint, store.register("Creek", addr, pw, 10));
    try t.expectError(error.InvalidCredentials, store.authenticate("no@example.org", pw));
    try t.expectEqual(uid, try store.authenticate(addr, pw));
    const verify = fake.last.?.token;
    try t.expectError(error.InvalidToken, store.verifyEmail(&verify, 86410));
    try store.resendVerification(uid, 11);
    try t.expectError(error.InvalidToken, store.verifyEmail(&verify, 11));
    const replacement = fake.last.?.token;
    try store.verifyEmail(&replacement, 11);
    try t.expect(try store.isEmailVerified(uid));
    try t.expectError(error.InvalidToken, store.verifyEmail(&replacement, 12));
    const guest = try store.issue(null, null, false, 15);
    const current = (try store.find(&guest.token, 16)).?;
    try t.expectEqual(current.expires_at, guest.session.expires_at);
    try t.expect(current.matches(&guest.session.csrf));
    try t.expect(!current.matches(&verify));
    const signed = try store.issue(current, uid, true, 17);
    try t.expectEqual(17 + auth.persistent, signed.session.expires_at);
    try t.expect(try store.find(&guest.token, 18) == null);
    try t.expectError(error.ExpiredSession, store.issue(current, uid, false, 18));
    const regular = try store.issue(null, uid, false, 19);
    try t.expect(try store.find(&regular.token, 7219) == null);
    try t.expect((try store.find(&signed.token, 7219)).?.remember);
    try store.renew(signed.session, 100);
    try t.expect(try store.find(&signed.token, auth.persistent + 18) != null);
    try t.expect(try store.find(&signed.token, auth.persistent + 100) == null);
    try store.requestPasswordReset("unknown@example.org", 20);
    try t.expectEqual(2, fake.count);
    try store.requestPasswordReset(addr, 21);
    const reset = fake.last.?.token;
    try t.expectError(error.InvalidToken, store.verifyEmail(&reset, 22));
    try t.expectError(error.InvalidToken, store.resetPassword(&reset, pw, 3621));
    try t.expectError(error.InvalidPassword, store.resetPassword(&reset, "short", 22));
    try t.expect(try store.find(&regular.token, 22) != null);
    const stolen = try store.createToken(uid, null, null);
    try t.expect(try store.resolveToken(stolen.value(), 22) != null);
    try store.resetPassword(&reset, "new morning ritual", 22);
    // A reset also cuts off API tokens an attacker may have minted.
    try t.expect(try store.resolveToken(stolen.value(), 24) == null);
    try t.expectError(error.InvalidToken, store.resetPassword(&reset, pw, 23));
    try t.expect(try store.find(&signed.token, 24) == null);
    try t.expect(try store.find(&regular.token, 24) == null);
    try t.expectEqual(uid, try store.authenticate(addr, "new morning ritual"));

    const api = try store.createToken(uid, "posts:read posts:write", 50);
    const access = (try store.resolveToken(api.value(), 30)).?;
    try t.expect(access.can("posts:read") and !access.can("posts"));
    {
        var rows = try conn.query("SELECT last_used_at,digest FROM api_tokens", &.{});
        defer rows.deinit();
        try t.expect(try rows.next());
        try t.expectEqual(30, try rows.int(0));
        try t.expect(!std.mem.endsWith(u8, api.value(), try rows.text(1)));
    }
    var wrong = api;
    wrong.bytes[wrong.len - 1] ^= 1;
    try t.expect(try store.resolveToken(wrong.value(), 31) == null);
    try t.expect(try store.resolveToken(api.value(), 50) == null);
    try store.revokeToken(uid + 1, api.id);
    try t.expect(try store.resolveToken(api.value(), 32) != null);
    try store.revokeToken(uid, api.id);
    try t.expect(try store.resolveToken(api.value(), 33) == null);
    const unrestricted = try store.createToken(uid, null, null);
    try t.expect((try store.resolveToken(unrestricted.value(), 34)).?.can("all"));
    const narrow = try store.createToken(uid, "", null);
    try t.expect(!(try store.resolveToken(narrow.value(), 34)).?.can("all"));
    try store.revokeTokens(uid);
    try t.expect(try store.resolveToken(unrestricted.value(), 35) == null);

    try conn.script("INSERT INTO roles(id,name) VALUES(1,'editor'); INSERT INTO permissions(id,name) VALUES(1,'publish'); INSERT INTO role_permissions(role_id,permission_id) VALUES(1,1);");
    try conn.exec(if (conn.dialect == .postgres) "INSERT INTO user_roles(user_id,role_id) VALUES($1,1)" else "INSERT INTO user_roles(user_id,role_id) VALUES(?,1)", &.{.{ .int = uid }});
    var tr = db.Tracker.init(t.allocator, conn, .{});
    defer tr.deinit();
    try permissions(t.allocator, tr.conn(), uid);
    try tr.expectQueryCount(1);
    if (conn.dialect == .sqlite) try t.checkAllAllocationFailures(t.allocator, permissions, .{ conn, uid });
    try db.migrate(conn, t.allocator, &migrations, .reset, &out);
}
fn permissions(alloc: std.mem.Allocator, conn: db.Conn, uid: i64) !void {
    var set = try auth.rbac.loadPermissions(conn, alloc, uid);
    defer set.deinit();
    try t.expect(set.has("publish") and !set.has("delete"));
}

test "typed before and deny, limiter saturation and expiry" {
    const P = struct {
        pub const Action = enum { read, edit };
        pub fn before(actor: i64, _: Action, _: i64) ?bool {
            return if (actor == 0) true else null;
        }
        pub fn allow(actor: i64, action: Action, id: i64) bool {
            return action == .read or actor == id;
        }
    };
    try t.expect(auth.can(P, 0, .edit, 2));
    try t.expect(!auth.can(P, 1, .edit, 2));
    var l: auth.RateLimiter(1) = .{ .limit = 2, .seconds = 30 };
    try t.expectEqual(0, l.retry(t.io, "a", 10));
    try t.expectEqual(0, l.retry(t.io, "a", 11));
    try t.expectEqual(28, l.retry(t.io, "a", 12));
    try t.expectEqual(0, l.retry(t.io, "b", 13));
    try t.expectEqual(0, l.retry(t.io, "b", 40));
}

test "a full rate limiter admits new keys and keeps limiting guessed ones (SR-1)" {
    var l: auth.RateLimiter(3) = .{ .limit = 2, .seconds = 60 };
    try t.expectEqual(0, l.retry(t.io, "victim", 10));
    try t.expectEqual(0, l.retry(t.io, "victim", 10));
    try t.expect(l.retry(t.io, "victim", 10) > 0);
    // A flood of distinct keys must neither lock out new users nor reset the guessed key.
    for (0..100) |i| {
        var buf: [16]u8 = undefined;
        try t.expectEqual(0, l.retry(t.io, try std.fmt.bufPrint(&buf, "flood{d}", .{i}), 11));
    }
    try t.expectEqual(0, l.retry(t.io, "someone", 12));
    try t.expectEqual(58, l.retry(t.io, "victim", 12));
}

fn csrfFor(client: *b.testing.Client, path: []const u8, cookie: ?[]const u8) !struct { csrf: [64]u8, set: ?[]u8 } {
    const headers: []const std.http.Header = if (cookie) |value| &.{.{ .name = "Cookie", .value = value }} else &.{};
    var res = try client.request(.GET, path, "", headers);
    defer res.deinit();
    try res.expectStatus(.ok);
    const parsed = try std.json.parseFromSlice(struct { csrf: []const u8, user_id: ?i64 }, t.allocator, res.body, .{});
    defer parsed.deinit();
    const set = if (res.header("set-cookie")) |value| try t.allocator.dupe(u8, value) else null;
    return .{ .csrf = parsed.value.csrf[0..64].*, .set = set };
}

test "the session cookie is host-only over HTTPS and duplicates sign out (SR-13)" {
    const Routes = struct {
        fn secure(ctx: *b.Context) !void {
            try (auth.Browser{}).bootstrap(ctx, (try ctx.service(auth.Store)).*);
        }
        fn plain(ctx: *b.Context) !void {
            try (auth.Browser{ .secure = false }).bootstrap(ctx, (try ctx.service(auth.Store)).*);
        }
    };
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try db.migrate(raw.db(), t.allocator, &.{auth.schema}, .up, &out);
    var fake: auth.FakeNotifier = .{};
    var store = auth.Store{ .conn = raw.db(), .io = t.io, .gpa = t.allocator, .notifier = fake.notifier() };
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&store);
    try app.get("/secure", Routes.secure);
    try app.get("/plain", Routes.plain);
    app.finalize();
    var client = b.testing.Client.init(&app, t.allocator, t.io);

    const plain = try csrfFor(&client, "/plain", null);
    defer t.allocator.free(plain.set.?);
    try t.expect(std.mem.startsWith(u8, plain.set.?, "bazig_session=") and std.mem.find(u8, plain.set.?, "Secure") == null);

    const first = try csrfFor(&client, "/secure", null);
    defer t.allocator.free(first.set.?);
    const set = first.set.?;
    try t.expect(std.mem.startsWith(u8, set, "__Host-bazig_session=") and std.mem.endsWith(u8, set, "; Secure"));
    try t.expect(std.mem.find(u8, set, "; Path=/") != null and std.mem.find(u8, set, "Domain") == null);
    const pair = set[0..std.mem.indexOfScalar(u8, set, ';').?];

    const again = try csrfFor(&client, "/secure", pair);
    try t.expect(again.set == null);
    try t.expectEqual(first.csrf, again.csrf);

    var cookies: [2][192]u8 = undefined;
    const planted = try std.fmt.bufPrint(&cookies[0], "bazig_session={s}", .{pair["__Host-bazig_session=".len..]});
    const shadow = try csrfFor(&client, "/secure", planted);
    defer t.allocator.free(shadow.set.?);
    try t.expect(!std.mem.eql(u8, &first.csrf, &shadow.csrf));
    const doubled = try std.fmt.bufPrint(&cookies[1], "{s}; {s}", .{ pair, pair });
    const twice = try csrfFor(&client, "/secure", doubled);
    defer t.allocator.free(twice.set.?);
    try t.expect(!std.mem.eql(u8, &first.csrf, &twice.csrf));
}

test "recovery takes a fixed minimum time for known and unknown addresses (SR-8)" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try db.migrate(raw.db(), t.allocator, &.{auth.schema}, .up, &out);
    var fake: auth.FakeNotifier = .{};
    const floor: std.Io.Duration = .fromMilliseconds(150);
    const store = auth.Store{ .conn = raw.db(), .io = t.io, .gpa = t.allocator, .notifier = fake.notifier(), .recovery_floor = floor };
    _ = try store.register("River", addr, pw, 10);
    for ([_][]const u8{ "unknown@example.org", "not an address", addr }) |email| {
        const start = std.Io.Timestamp.now(t.io, .awake);
        try store.requestPasswordReset(email, 20);
        try t.expect(start.untilNow(t.io, .awake).nanoseconds >= floor.nanoseconds);
    }
    try t.expectEqual(2, fake.count);
}

test "deferred recovery enforces recovery_floor via deferAfter without blocking epoll" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try db.migrate(raw.db(), t.allocator, &.{auth.schema}, .up, &out);
    var fake: auth.FakeNotifier = .{};
    var store = auth.Store{ .conn = raw.db(), .io = t.io, .gpa = t.allocator, .notifier = fake.notifier(), .recovery_floor = .fromMilliseconds(300) };
    _ = try store.register("River", addr, pw, 10);

    const Routes = struct {
        fn done(ctx: *b.Context, _: void) !void {
            try ctx.text("sent");
        }
        fn forgot(ctx: *b.Context) !void {
            const s = try ctx.service(auth.Store);
            try s.requestPasswordResetDeferred(ctx, addr, 20, {}, done);
        }
        fn fast(ctx: *b.Context) !void {
            try ctx.text("fast");
        }
    };

    var app = try b.Application.init(t.allocator, .{
        .address = .{ .ip4 = .loopback(0) },
        .workers = 1,
        .epoll_connections = 4,
    });
    defer app.deinit();
    try app.provide(&store);
    try app.get("/forgot", Routes.forgot);
    try app.get("/fast", Routes.fast);
    app.finalize();

    const server = try b.Server.start(&app, t.io);
    defer server.deinit();

    const slow_conn = try server.address().connect(t.io, .{ .mode = .stream });
    defer slow_conn.close(t.io);
    const start = std.Io.Timestamp.now(t.io, .awake);
    var wbuf: [128]u8 = undefined;
    var w = slow_conn.writer(t.io, &wbuf);
    try w.interface.writeAll("GET /forgot HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try w.interface.flush();

    // Give epoll a brief moment to start handling /forgot and schedule its timer.
    try t.io.sleep(.fromMilliseconds(20), .awake);

    // A second visitor on the same 1-worker epoll reactor must get an immediate reply.
    const fast_start = std.Io.Timestamp.now(t.io, .awake);
    const fast_conn = try server.address().connect(t.io, .{ .mode = .stream });
    defer fast_conn.close(t.io);
    var fw = fast_conn.writer(t.io, &wbuf);
    try fw.interface.writeAll("GET /fast HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    try fw.interface.flush();
    var rbuf: [256]u8 = undefined;
    var fr = fast_conn.reader(t.io, &rbuf);
    const fast_reply = try fr.interface.allocRemaining(t.allocator, .limited(1024));
    defer t.allocator.free(fast_reply);
    try t.expect(std.mem.endsWith(u8, fast_reply, "fast"));
    try t.expect(fast_start.untilNow(t.io, .awake).toMilliseconds() < 150);

    var sr = slow_conn.reader(t.io, &rbuf);
    const slow_reply = try sr.interface.allocRemaining(t.allocator, .limited(1024));
    defer t.allocator.free(slow_reply);
    try t.expect(std.mem.endsWith(u8, slow_reply, "sent"));
    try t.expect(start.untilNow(t.io, .awake).toMilliseconds() >= 280);
}

test "guest visitor uses signed cookie without DB writes and remembered sessions throttle renewal" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try db.migrate(raw.db(), t.allocator, &.{auth.schema}, .up, &out);
    var fake: auth.FakeNotifier = .{};
    var store = auth.Store{ .conn = raw.db(), .io = t.io, .gpa = t.allocator, .notifier = fake.notifier() };
    const uid = try store.register("River", addr, pw, 10);
    const ring = try b.keys.Keyring.parse("MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=", "");

    const Svc = struct {
        store: *auth.Store,
        browser: auth.Browser,
        expires_at: i64 = 0,
        fn visit(ctx: *b.Context) !void {
            const s = try ctx.service(@This());
            const sess = try s.browser.visitor(ctx, s.store.*);
            try ctx.text(&sess.csrf);
        }
        fn login(ctx: *b.Context) !void {
            const s = try ctx.service(@This());
            const form = try ctx.form() orelse return;
            const sess = try s.browser.current(ctx, s.store.*) orelse return error.NoSession;
            if (!try auth.Browser.verifyCsrf(ctx, sess, form)) return;
            try s.browser.login(ctx, s.store.*, sess, addr, pw, true);
            try ctx.text("in");
        }
        fn me(ctx: *b.Context) !void {
            const s = try ctx.service(@This());
            const sess = try s.browser.current(ctx, s.store.*) orelse return error.NoSession;
            s.expires_at = sess.expires_at;
            try ctx.text(if (sess.user_id != null) "user" else "guest");
        }
    };
    var svc: Svc = .{ .store = &store, .browser = .{ .secure = false, .keyring = &ring } };
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&svc);
    try app.get("/visit", Svc.visit);
    try app.route(.POST, "/login", Svc.login);
    try app.get("/me", Svc.me);
    app.finalize();

    // Anonymous visits must not write to the sessions table.
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    for (0..5) |_| {
        var r = try client.get("/visit");
        r.deinit();
    }
    {
        var rows = try raw.db().query("SELECT COUNT(*) FROM sessions", &.{});
        defer rows.deinit();
        try t.expect(try rows.next());
        try t.expectEqual(@as(i64, 0), try rows.int(0));
    }

    // Stateless guest cookie round-trips CSRF into login, which writes one DB session.
    var br = b.testing.Browser.init(&app, t.allocator, t.io);
    defer br.deinit();
    var v1 = try br.get("/visit");
    defer v1.deinit();
    try v1.expectStatus(.ok);
    var body_buf: [128]u8 = undefined;
    var logged = try br.postForm("/login", try std.fmt.bufPrint(&body_buf, "_csrf={s}", .{v1.body}));
    defer logged.deinit();
    try logged.expectStatus(.ok);
    {
        var rows = try raw.db().query("SELECT COUNT(*) FROM sessions", &.{});
        defer rows.deinit();
        try t.expect(try rows.next());
        try t.expectEqual(@as(i64, 1), try rows.int(0));
    }

    // Immediate subsequent visit with remembered session does not re-emit Set-Cookie.
    var me = try br.get("/me");
    defer me.deinit();
    try me.expectStatus(.ok);
    try me.expectBody("user");
    try t.expect(me.header("set-cookie") == null);

    const now = std.Io.Clock.real.now(t.io).toSeconds();
    const old = try store.issue(null, uid, true, now - auth.renew_interval);
    var renewed = try client.request(.GET, "/me", "", &.{.{ .name = "Cookie", .value = "bazig_session=" ++ old.token }});
    defer renewed.deinit();
    try renewed.expectStatus(.ok);
    try t.expect(renewed.header("set-cookie") != null);
    try t.expectEqual((try store.find(&old.token, now)).?.expires_at, svc.expires_at);
    try t.expect(svc.expires_at > old.session.expires_at);
}

test "registerInTx, changePassword, email change, session list and deleteUser" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try db.migrate(raw.db(), t.allocator, &.{ auth.schema, auth.schema_v2 }, .up, &out);
    try raw.db().script("CREATE TABLE profiles(user_id INTEGER PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE, bio TEXT NOT NULL);");
    var fake: auth.FakeNotifier = .{};
    const store = auth.Store{ .conn = raw.db(), .io = t.io, .gpa = t.allocator, .notifier = fake.notifier() };

    // Rolled-back outer transaction leaves neither user nor profile.
    {
        var tx = try raw.db().begin();
        defer tx.deinit();
        const reg = try store.registerInTx("Atomic", "atomic@example.org", pw, 10);
        try raw.db().exec("INSERT INTO profiles(user_id, bio) VALUES(?, ?)", &.{ .{ .int = reg.id }, .{ .text = "hi" } });
    }
    try t.expectError(error.InvalidCredentials, store.authenticate("atomic@example.org", pw));

    // Committed outer transaction inserts both atomically.
    const uid = blk: {
        var tx = try raw.db().begin();
        defer tx.deinit();
        const reg = try store.registerInTx("Atomic", "atomic@example.org", pw, 10);
        try raw.db().exec("INSERT INTO profiles(user_id, bio) VALUES(?, ?)", &.{ .{ .int = reg.id }, .{ .text = "hi" } });
        try tx.commit();
        try store.notifier.send(reg.message);
        break :blk reg.id;
    };

    // Sessions list & individual revocation.
    const s1 = try store.issue(null, uid, true, 20);
    const s2 = try store.issue(null, uid, false, 21);
    const list1 = try store.sessions(uid, t.allocator, 22, s1.session);
    defer t.allocator.free(list1);
    try t.expectEqual(@as(usize, 2), list1.len);
    var other_id: i64 = 0;
    var current_count: usize = 0;
    for (list1) |info| {
        if (info.current) current_count += 1 else other_id = info.id;
    }
    try t.expectEqual(@as(usize, 1), current_count);
    try t.expect(try store.revokeSession(uid, other_id));
    try t.expect(try store.find(&s2.token, 23) == null);
    try t.expect(try store.find(&s1.token, 23) != null);

    // Password change verifies old password, keeps current session, revokes other sessions and API tokens.
    const s3 = try store.issue(null, uid, false, 24);
    const tok = try store.createToken(uid, null, null);
    try t.expectError(error.InvalidCredentials, store.changePassword(uid, "wrong password", "brand new secret", s1.session));
    try store.changePassword(uid, pw, "brand new secret", s1.session);
    try t.expectEqual(uid, try store.authenticate("atomic@example.org", "brand new secret"));
    try t.expect(try store.find(&s1.token, 25) != null);
    try t.expect(try store.find(&s3.token, 25) == null);
    try t.expect(try store.resolveToken(tok.value(), 25) == null);

    // Email change with confirmation.
    try store.requestEmailChange(uid, "newaddr@example.org", 30);
    try t.expectEqual(auth.Purpose.change_email, fake.last.?.purpose);
    try t.expectEqualStrings("newaddr@example.org", fake.last.?.email());
    const email_code = fake.last.?.token;
    try t.expectEqual(uid, try store.confirmEmailChange(&email_code, 31));
    try t.expectEqual(uid, try store.authenticate("newaddr@example.org", "brand new secret"));

    // Account deletion cascades sessions and profiles.
    try t.expect(try store.deleteUser(uid));
    try t.expect(try store.find(&s1.token, 32) == null);
}

test "a new password or address revokes emailed takeover codes" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try db.migrate(raw.db(), t.allocator, &.{ auth.schema, auth.schema_v2 }, .up, &out);
    var fake: auth.FakeNotifier = .{};
    const store = auth.Store{ .conn = raw.db(), .io = t.io, .gpa = t.allocator, .notifier = fake.notifier(), .recovery_floor = .zero };
    const uid = try store.register("River", addr, pw, 10);
    const verify = fake.last.?.token;

    try store.requestEmailChange(uid, "thief@example.org", 20);
    var code = fake.last.?.token;
    try store.changePassword(uid, pw, "brand new secret", null);
    try t.expectError(error.InvalidToken, store.confirmEmailChange(&code, 21));

    try store.requestEmailChange(uid, "thief@example.org", 22);
    code = fake.last.?.token;
    try store.requestPasswordReset(addr, 23);
    try store.resetPassword(&fake.last.?.token, "another new secret", 24);
    try t.expectError(error.InvalidToken, store.confirmEmailChange(&code, 25));
    try store.verifyEmail(&verify, 26);

    try store.requestPasswordReset(addr, 27);
    code = fake.last.?.token;
    try store.requestEmailChange(uid, "new@example.org", 28);
    _ = try store.confirmEmailChange(&fake.last.?.token, 29);
    try t.expectError(error.InvalidToken, store.resetPassword(&code, "thief's password", 30));
}

test "deferred recovery hides a failed delivery behind the same delay and reply" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try db.migrate(raw.db(), t.allocator, &.{auth.schema}, .up, &out);
    var fake: auth.FakeNotifier = .{};
    const floor: std.Io.Duration = .fromMilliseconds(100);
    var store = auth.Store{ .conn = raw.db(), .io = t.io, .gpa = t.allocator, .notifier = fake.notifier(), .recovery_floor = floor };
    _ = try store.register("River", addr, pw, 10);
    const Routes = struct {
        fn refuse(_: *anyopaque, _: auth.Message) !void {
            return error.MailServerDown;
        }
        fn done(ctx: *b.Context, _: void) !void {
            try ctx.text("sent");
        }
        fn forgot(ctx: *b.Context) !void {
            try (try ctx.service(auth.Store)).requestPasswordResetDeferred(ctx, addr, 20, {}, done);
        }
    };
    store.notifier = .{ .ptr = &fake, .sendFn = Routes.refuse };
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&store);
    try app.get("/forgot", Routes.forgot);
    app.finalize();
    const start = std.Io.Timestamp.now(t.io, .awake);
    var res = try b.testing.Client.init(&app, t.allocator, t.io).get("/forgot");
    defer res.deinit();
    try res.expectStatus(.ok);
    try res.expectBody("sent");
    try t.expect(start.untilNow(t.io, .awake).nanoseconds >= floor.nanoseconds);
}

test "crafted keys cannot share a victim's limiter bucket (SR-9)" {
    // Wyhash zeroes its state when each 16-byte lane opens with its public secret, whatever the
    // seed, so these keys collided under any fixed or random Wyhash seed.
    const lanes = [_]u64{ 0xe7037ed1a0b428db, 0x8ebc6af09c88c6e3, 0x589965cc75374cc3 };
    var victim: [64]u8 = @splat('v');
    var attacker: [64]u8 = @splat('a');
    for (lanes, 0..) |lane, i| {
        std.mem.writeInt(u64, victim[16 * i ..][0..8], lane, .little);
        std.mem.writeInt(u64, attacker[16 * i ..][0..8], lane, .little);
    }
    @memcpy(attacker[48..], victim[48..]);
    try t.expectEqual(std.hash.Wyhash.hash(7, &victim), std.hash.Wyhash.hash(7, &attacker));
    var l: auth.RateLimiter(4) = .{ .limit = 1, .seconds = 60 };
    try t.expectEqual(0, l.retry(t.io, &victim, 10));
    try t.expectEqual(0, l.retry(t.io, &attacker, 10));
    try t.expect(l.retry(t.io, &victim, 10) > 0);
}

fn loadTestEnv(gpa: std.mem.Allocator) !std.process.Environ.Map {
    const bazig = @import("bazig");
    var base = try t.environ.createMap(gpa);
    defer base.deinit();
    for ([_][]const u8{ ".env", "../.env" }) |path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(t.io, path, gpa, .limited(65536)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer gpa.free(bytes);
        return bazig.Config.mergeDotEnv(gpa, &base, bytes);
    }
    return base.clone(gpa);
}

fn namespace() ![36]u8 {
    var random: [8]u8 = undefined;
    try t.io.randomSecure(&random);
    return "bazig_test_identity_".* ++ std.fmt.bytesToHex(random, .lower);
}

test "identity on live PostgreSQL" {
    var env = try loadTestEnv(t.allocator);
    defer env.deinit();

    const name = try namespace();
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
        var buf: [192]u8 = undefined;
        try conn.db().script(try std.fmt.bufPrint(&buf, "CREATE SCHEMA {s}", .{name}));
        const cleanup = try std.fmt.bufPrint(&buf, "DROP SCHEMA {s} CASCADE", .{name});
        defer conn.db().script(cleanup) catch {};
        var select: [80]u8 = undefined;
        try conn.db().script(try std.fmt.bufPrint(&select, "SET search_path TO {s}", .{name}));
        try exercise(conn.db());
    } else return error.SkipZigTest;
}

test "identity on live MySQL" {
    var env = try loadTestEnv(t.allocator);
    defer env.deinit();
    const name = try namespace();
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
            const dbname = try t.allocator.dupe(u8, "");
            break :blk mysql.Config{ .host = host, .port = port, .user = user, .password = pwd, .database = dbname, .sslmode = .disable };
        };
        defer cfg.deinit(t.allocator);
        var admin_cfg = cfg;
        admin_cfg.database = "";
        var conn = try mysql.Connection.connect(t.allocator, t.io, admin_cfg);
        defer conn.close();
        var buf: [96]u8 = undefined;
        try conn.db().script(try std.fmt.bufPrint(&buf, "CREATE DATABASE {s}", .{name}));
        const cleanup = try std.fmt.bufPrint(&buf, "DROP DATABASE {s}", .{name});
        defer conn.db().script(cleanup) catch {};
        var select: [80]u8 = undefined;
        try conn.db().script(try std.fmt.bufPrint(&select, "USE {s}", .{name}));
        try exercise(conn.db());
    } else return error.SkipZigTest;
}
