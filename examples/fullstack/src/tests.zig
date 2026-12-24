const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const db = @import("bazig_db");
const auth = @import("bazig_auth");
const mail = @import("bazig_mail");
const app = @import("app.zig");

const password = "a long enough passphrase";

const Fixture = struct {
    tmp: t.TmpDir,
    path: [:0]u8,
    fake_notifier: auth.FakeNotifier,
    fake_mail: mail.Fake,
    mailer: mail.Mailer,
    state: app.State,
    http: bazig.Application,

    fn init(f: *Fixture) !void {
        f.tmp = t.tmpDir(.{});
        errdefer f.tmp.cleanup();
        const base = try std.fmt.allocPrint(t.allocator, ".zig-cache/tmp/{s}", .{f.tmp.sub_path});
        defer t.allocator.free(base);
        f.path = try std.fmt.allocPrintSentinel(t.allocator, "{s}/fullstack.sqlite", .{base}, 0);
        errdefer t.allocator.free(f.path);
        f.fake_notifier = .{};
        f.fake_mail = mail.Fake.init(t.allocator, .{});
        f.mailer = .{ .transport = f.fake_mail.transport(), .from = .{ .email = "fullstack@example.test" } };
        f.state = try app.State.init(t.allocator, t.io, .{ .workers = 1, .development = true }, f.path, .{
            .mailer = &f.mailer,
            .notifier = f.fake_notifier.notifier(),
            .vite_url = "http://127.0.0.1:5173",
            .version_override = "v1",
            .mount_public = false,
        });
        errdefer f.state.deinit();
        {
            const conn = try f.state.pool.acquire();
            defer f.state.pool.release(conn);
            var buffer: [2048]u8 = undefined;
            var log: std.Io.Writer = .fixed(&buffer);
            try db.migrate(conn.db(), t.allocator, &app.migrations, .up, &log);
        }
        f.http = try bazig.Application.init(t.allocator, .{ .workers = 1, .development = true });
        errdefer f.http.deinit();
        try app.register(&f.http, &f.state);
        f.http.finalize();
    }

    fn deinit(f: *Fixture) void {
        f.http.deinit();
        f.state.deinit();
        f.fake_mail.deinit();
        t.allocator.free(f.path);
        f.tmp.cleanup();
    }

    fn browser(f: *Fixture) bazig.testing.Browser {
        return .init(&f.http, t.allocator, t.io);
    }
};

fn csrfOf(body: []const u8) ![]const u8 {
    const marker = "\"csrf\":\"";
    const start = (std.mem.find(u8, body, marker) orelse return error.MissingCsrf) + marker.len;
    if (body.len < start + 64) return error.MissingCsrf;
    return body[start..][0..64];
}

fn postForm(br: *bazig.testing.Browser, path: []const u8, csrf: []const u8, fields: []const u8) !bazig.testing.Response {
    var body: std.Io.Writer.Allocating = .init(t.allocator);
    defer body.deinit();
    try body.writer.print("_csrf={s}", .{csrf});
    if (fields.len > 0) try body.writer.print("&{s}", .{fields});
    return br.postForm(path, body.written());
}

fn inertiaGet(br: *bazig.testing.Browser, path: []const u8) !bazig.testing.Response {
    return br.request(.GET, path, "", &.{
        .{ .name = "X-Inertia", .value = "true" },
        .{ .name = "X-Inertia-Version", .value = "v1" },
    });
}

fn api(
    br: *bazig.testing.Browser,
    method: std.http.Method,
    path: []const u8,
    csrf: ?[]const u8,
    body: []const u8,
    language: ?[]const u8,
) !bazig.testing.Response {
    var headers: [4]std.http.Header = undefined;
    var n: usize = 0;
    if (body.len > 0 or method == .POST or method == .PUT) {
        headers[n] = .{ .name = "Content-Type", .value = "application/json" };
        n += 1;
    }
    if (csrf) |token| {
        headers[n] = .{ .name = "X-CSRF-Token", .value = token };
        n += 1;
    }
    if (language) |tag| {
        headers[n] = .{ .name = "Accept-Language", .value = tag };
        n += 1;
    }
    return br.request(method, path, body, headers[0..n]);
}

fn signUp(f: *Fixture, br: *bazig.testing.Browser, name: []const u8, email: []const u8) !void {
    var page = try br.get("/register");
    defer page.deinit();
    try page.expectStatus(.ok);
    const csrf = try csrfOf(page.body);
    var body: [512]u8 = undefined;
    var registered = try postForm(br, "/register", csrf, try std.fmt.bufPrint(&body, "username={s}&email={s}&password=a+long+enough+passphrase", .{ name, email }));
    defer registered.deinit();
    try registered.expectStatus(.see_other);
    try t.expectEqualStrings("/verify", registered.header("location").?);
    const code = &f.fake_notifier.last.?.token;
    var verified = try postForm(br, "/verify", csrf, try std.fmt.bufPrint(&body, "code={s}", .{code}));
    defer verified.deinit();
    try verified.expectStatus(.see_other);
    try t.expectEqualStrings("/login", verified.header("location").?);
    var login = try postForm(br, "/login", csrf, try std.fmt.bufPrint(&body, "email={s}&password=a+long+enough+passphrase", .{email}));
    defer login.deinit();
    try login.expectStatus(.see_other);
    try t.expectEqualStrings("/", login.header("location").?);
}

fn sessionCsrf(br: *bazig.testing.Browser) ![]u8 {
    var page = try inertiaGet(br, "/");
    defer page.deinit();
    try page.expectStatus(.ok);
    return t.allocator.dupe(u8, try csrfOf(page.body));
}

test "identity, policies, persistent CRUD, localization and notification delivery" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var guest = f.browser();
    defer guest.deinit();
    var first = try guest.get("/register");
    defer first.deinit();
    try first.expectStatus(.ok);
    try t.expect(std.mem.indexOf(u8, first.body, "<script data-page=\"app\" type=\"application/json\">") != null);
    try t.expect(std.mem.indexOf(u8, first.body, "http://127.0.0.1:5173/@vite/client") != null);
    try t.expect(std.mem.indexOf(u8, first.body, "\"component\":\"Account\"") != null);
    try t.expect(std.mem.indexOf(u8, first.body, "\"mode\":\"register\"") != null);
    _ = try csrfOf(first.body);

    var alice: bazig.testing.Browser = f.browser();
    defer alice.deinit();
    try signUp(&f, &alice, "alice", "alice@example.test");
    const alice_csrf = try sessionCsrf(&alice);
    defer t.allocator.free(alice_csrf);
    var alice_projects = try inertiaGet(&alice, "/");
    defer alice_projects.deinit();
    try alice_projects.expectStatus(.ok);
    try t.expect(std.mem.indexOf(u8, alice_projects.body, "\"component\":\"Projects\"") != null);
    try t.expect(std.mem.indexOf(u8, alice_projects.body, "\"can_create\":true") != null);
    try t.expect(std.mem.indexOf(u8, alice_projects.body, "\"verified\":true") != null);
    try t.expect(!std.mem.eql(u8, alice_csrf, try csrfOf(first.body)));

    // Validation errors are localized Problem Details; stale CSRF state is rejected.
    var stale = try api(&alice, .POST, "/api/projects", "0000000000000000000000000000000000000000000000000000000000000000", "{\"title\":\"Valid title\"}", null);
    defer stale.deinit();
    try stale.expectStatus(.forbidden);
    try t.expect(std.mem.indexOf(u8, stale.body, "\"detail\":\"Reload the form and try again.\"") != null);

    var invalid = try api(&alice, .POST, "/api/projects", alice_csrf, "{\"title\":\"x\"}", "fr");
    defer invalid.deinit();
    try invalid.expectStatus(.unprocessable_entity);
    try t.expectEqualStrings("application/problem+json", invalid.header("content-type").?);
    try t.expect(std.mem.indexOf(u8, invalid.body, "\"field\":\"title\",\"code\":\"min\"") != null);
    try t.expect(std.mem.indexOf(u8, invalid.body, "\"message\":\"Le champ Titre doit contenir au moins 3 octets.\"") != null);

    var created = try api(&alice, .POST, "/api/projects", alice_csrf, "{\"title\":\"First project\",\"summary\":\"Persistent\"}", null);
    defer created.deinit();
    try created.expectStatus(.created);
    try t.expect(std.mem.indexOf(u8, created.body, "\"title\":\"First project\"") != null);
    try t.expect(std.mem.indexOf(u8, created.body, "\"owner\":\"alice\"") != null);
    try t.expect(std.mem.indexOf(u8, created.body, "\"can_edit\":true") != null);

    var bob: bazig.testing.Browser = f.browser();
    defer bob.deinit();
    try signUp(&f, &bob, "bob", "bob@example.test");
    const bob_csrf = try sessionCsrf(&bob);
    defer t.allocator.free(bob_csrf);

    var hidden = try api(&bob, .GET, "/api/projects/1", null, "", null);
    defer hidden.deinit();
    try hidden.expectStatus(.not_found);
    try t.expect(std.mem.indexOf(u8, hidden.body, "\"detail\":\"Project not found.\"") != null);
    var denied = try api(&bob, .PUT, "/api/projects/1", bob_csrf, "{\"title\":\"Hijacked\",\"summary\":\"\"}", null);
    defer denied.deinit();
    try denied.expectStatus(.forbidden);
    try t.expect(std.mem.indexOf(u8, denied.body, "\"detail\":\"You are not allowed to change this project.\"") != null);
    var denied_publish = try api(&bob, .POST, "/api/projects/1/publish", bob_csrf, "", null);
    defer denied_publish.deinit();
    try denied_publish.expectStatus(.forbidden);

    var published = try api(&alice, .POST, "/api/projects/1/publish", alice_csrf, "", "fr");
    defer published.deinit();
    try published.expectStatus(.ok);
    try t.expect(std.mem.indexOf(u8, published.body, "\"published\":true") != null);
    try f.fake_mail.expectSent(app.ProjectMail, 2);
    try f.fake_mail.expectSentTo(app.ProjectMail, "alice@example.test");
    try f.fake_mail.expectSentTo(app.ProjectMail, "bob@example.test");
    try t.expectEqualStrings("Nouveau projet : First project", f.fake_mail.find(app.ProjectMail, "bob@example.test").?.subject);

    var bob_view = try api(&bob, .GET, "/api/projects/1", null, "", null);
    defer bob_view.deinit();
    try bob_view.expectStatus(.ok);
    try t.expect(std.mem.indexOf(u8, bob_view.body, "\"can_edit\":false") != null);

    var inbox = try inertiaGet(&bob, "/inbox");
    defer inbox.deinit();
    try inbox.expectStatus(.ok);
    try t.expect(std.mem.indexOf(u8, inbox.body, "\"component\":\"Inbox\"") != null);
    try t.expect(std.mem.indexOf(u8, inbox.body, "First project") != null);
    try t.expect(std.mem.indexOf(u8, inbox.body, "\"unread\":1") != null);
    var read = try postForm(&bob, "/inbox/read", bob_csrf, "");
    defer read.deinit();
    try read.expectStatus(.see_other);
    try t.expectEqualStrings("/inbox", read.header("location").?);
    var inbox2 = try inertiaGet(&bob, "/inbox");
    defer inbox2.deinit();
    try t.expect(std.mem.indexOf(u8, inbox2.body, "\"unread\":0") != null);

    var updated = try api(&alice, .PUT, "/api/projects/1", alice_csrf, "{\"title\":\"Renamed project\",\"summary\":\"Saved\"}", null);
    defer updated.deinit();
    try updated.expectStatus(.ok);
    var page = try inertiaGet(&alice, "/");
    defer page.deinit();
    try t.expect(std.mem.indexOf(u8, page.body, "\"title\":\"Renamed project\"") != null);
    try t.expect(std.mem.indexOf(u8, page.body, "\"summary\":\"Saved\"") != null);

    var partial = try alice.request(.GET, "/", "", &.{
        .{ .name = "X-Inertia", .value = "true" },
        .{ .name = "X-Inertia-Version", .value = "v1" },
        .{ .name = "X-Inertia-Partial-Component", .value = "Projects" },
        .{ .name = "X-Inertia-Partial-Data", .value = "projects" },
    });
    defer partial.deinit();
    try partial.expectStatus(.ok);
    try t.expect(std.mem.indexOf(u8, partial.body, "\"projects\":") != null);
    try t.expect(std.mem.indexOf(u8, partial.body, "\"can_create\"") == null);
    try t.expect(std.mem.indexOf(u8, partial.body, "\"flash\"") == null);

    var unpublished = try api(&alice, .POST, "/api/projects/1/unpublish", alice_csrf, "", null);
    defer unpublished.deinit();
    try unpublished.expectStatus(.ok);
    try t.expect(std.mem.indexOf(u8, unpublished.body, "\"published\":false") != null);
    var hidden_again = try api(&bob, .GET, "/api/projects/1", null, "", null);
    defer hidden_again.deinit();
    try hidden_again.expectStatus(.not_found);
    var deleted = try api(&alice, .DELETE, "/api/projects/1", alice_csrf, "", null);
    defer deleted.deinit();
    try deleted.expectStatus(.no_content);
    var gone = try api(&alice, .GET, "/api/projects/1", null, "", null);
    defer gone.deinit();
    try gone.expectStatus(.not_found);

    var logout = try postForm(&alice, "/logout", alice_csrf, "");
    defer logout.deinit();
    try logout.expectStatus(.see_other);
    try t.expectEqualStrings("/login", logout.header("location").?);
    try t.expect(alice.cookie == null);
    var guest_create = try api(&alice, .POST, "/api/projects", alice_csrf, "{\"title\":\"Guest attempt\"}", null);
    defer guest_create.deinit();
    try guest_create.expectStatus(.unauthorized);
    try t.expect(std.mem.indexOf(u8, guest_create.body, "\"detail\":\"Sign in to continue.\"") != null);
}

test "locale selection, form rejection and asset versioning" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const client = bazig.testing.Client.init(&f.http, t.allocator, t.io);
    const french = [_]std.http.Header{.{ .name = "Accept-Language", .value = "fr" }};
    var login = try client.request(.GET, "/login", "", &french);
    defer login.deinit();
    try login.expectStatus(.ok);
    try t.expect(std.mem.indexOf(u8, login.body, "<html lang=\"fr\" dir=\"ltr\">") != null);
    try t.expect(std.mem.indexOf(u8, login.body, "\"locale\":\"fr\"") != null);

    var switch_body = try client.request(.POST, "/locale", "{\"locale\":\"fr\",\"redirect\":\"/\"}", &.{
        .{ .name = "Content-Type", .value = "application/json" },
    });
    defer switch_body.deinit();
    try switch_body.expectStatus(.see_other);
    try t.expect(std.mem.indexOf(u8, switch_body.header("set-cookie").?, "locale=fr;") != null);
    try t.expectEqualStrings("/", switch_body.header("location").?);

    var first = try client.get("/register");
    defer first.deinit();
    try first.expectStatus(.ok);
    var bad_browser: bazig.testing.Browser = .{ .client = client };
    defer bad_browser.deinit();
    var bad = try postForm(&bad_browser, "/register", "forged", "username=x");
    defer bad.deinit();
    try bad.expectStatus(.forbidden);

    const headers = [_]std.http.Header{
        .{ .name = "X-Inertia", .value = "true" },
        .{ .name = "X-Inertia-Version", .value = "old" },
    };
    var stale = try client.request(.GET, "/login", "", &headers);
    defer stale.deinit();
    try stale.expectStatus(.conflict);
    try t.expectEqualStrings("/login", stale.header("x-inertia-location").?);
}
