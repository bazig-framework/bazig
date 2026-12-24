const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_sqlite");
const database = @import("database");
const App = @import("app.zig").App;
const Notes = @import("controllers/notes.zig");
const Session = @import("controllers/session.zig");

pub fn register(app: *bazig.Application) !void {
    try app.named(.GET, "/", "notes.index", Notes.index);
    try app.named(.POST, "/notes", "notes.store", Notes.store);
    try app.named(.GET, "/login", "session.create", Session.create);
    try app.named(.POST, "/login", "session.store", Session.store);
    try app.named(.POST, "/logout", "session.destroy", Session.destroy);
}

const t = std.testing;

const Fixture = struct {
    state: App,
    app: bazig.Application,

    fn init(fixture: *Fixture) !void {
        fixture.state = .{
            .pool = try db.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 1 }),
            .browser = .{ .gpa = t.allocator },
        };
        errdefer fixture.state.pool.deinit();
        {
            const conn = try fixture.state.pool.acquire();
            defer fixture.state.pool.release(conn);
            var buffer: [512]u8 = undefined;
            var log: std.Io.Writer = .fixed(&buffer);
            try db.migrate(conn, &database.migrations, .up, &log);
            try db.seed(conn, t.io, t.allocator, &database.seeders, &log);
        }
        fixture.app = try bazig.Application.init(t.allocator, .{});
        errdefer fixture.app.deinit();
        try fixture.app.provide(&fixture.state);
        try register(&fixture.app);
        fixture.app.finalize();
    }

    fn deinit(fixture: *Fixture) void {
        fixture.app.deinit();
        fixture.state.pool.deinit();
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

test "guests are sent to the sign-in page" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var browser: bazig.testing.Browser = .init(&fixture.app, t.allocator, t.io);
    defer browser.deinit();
    var home = try browser.get("/");
    defer home.deinit();
    try home.expectStatus(.see_other);
    try t.expectEqualStrings("/login", home.header("location").?);
}

test "sign-in page and form errors follow the requested language" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var browser: bazig.testing.Browser = .init(&fixture.app, t.allocator, t.io);
    defer browser.deinit();
    const french = std.http.Header{ .name = "Accept-Language", .value = "fr-CA, en;q=0.5" };
    var login = try browser.request(.GET, "/login", "", &.{french});
    defer login.deinit();
    try login.expectStatus(.ok);
    try t.expect(contains(login.body, "<html lang=\"fr\" dir=\"ltr\">"));
    try t.expect(contains(login.body, "<h1>Connexion</h1>"));

    var buf: [256]u8 = undefined;
    const data = try std.fmt.bufPrint(&buf, "_csrf={s}&username=%22%3Ctest%3E", .{try token(&login)});
    var missing = try browser.request(.POST, "/login", data, &.{
        french, .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
    });
    defer missing.deinit();
    try missing.expectStatus(.unprocessable_entity);
    try t.expect(contains(missing.body, "Saisissez votre identifiant et votre mot de passe."));
    try t.expect(contains(missing.body, "value=\"&quot;&lt;test&gt;\""));
}

test "sign in, write a note and sign out" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var browser: bazig.testing.Browser = .init(&fixture.app, t.allocator, t.io);
    defer browser.deinit();
    var body: [1024]u8 = undefined;

    var login = try browser.get("/login");
    defer login.deinit();
    try t.expect(contains(login.body, "<h1>Sign in</h1>"));
    var forged = try browser.postForm("/login", "_csrf=forged&username=demo&password=x");
    defer forged.deinit();
    try forged.expectStatus(.forbidden);
    var wrong = try browser.postForm("/login", try std.fmt.bufPrint(&body, "_csrf={s}&username=demo&password=not+the+passphrase", .{try token(&login)}));
    defer wrong.deinit();
    try wrong.expectStatus(.unprocessable_entity);
    try t.expect(contains(wrong.body, "Invalid username or password."));
    var signed = try browser.postForm("/login", try std.fmt.bufPrint(&body, "_csrf={s}&username=demo&password=bazig+demo+passphrase", .{try token(&login)}));
    defer signed.deinit();
    try signed.expectStatus(.see_other);
    try t.expectEqualStrings("/", signed.header("location").?);

    var notes = try browser.get("/");
    defer notes.deinit();
    try notes.expectStatus(.ok);
    try t.expect(contains(notes.body, "Welcome to Bazig"));
    const csrf = try token(&notes);
    var empty = try browser.postForm("/notes", try std.fmt.bufPrint(&body, "_csrf={s}&body=+", .{csrf}));
    defer empty.deinit();
    try empty.expectStatus(.unprocessable_entity);
    try t.expect(contains(empty.body, "Write something first."));
    const long = "x" ++ @as([500]u8, @splat('y'));
    var too_long = try browser.postForm("/notes", try std.fmt.bufPrint(&body, "_csrf={s}&body={s}", .{ csrf, long }));
    defer too_long.deinit();
    try too_long.expectStatus(.unprocessable_entity);
    try t.expect(contains(too_long.body, "Keep notes under 500 bytes."));
    try t.expect(contains(too_long.body, long));
    var saved = try browser.postForm("/notes", try std.fmt.bufPrint(&body, "_csrf={s}&body=%3Cb%3Ehi%3C%2Fb%3E", .{csrf}));
    defer saved.deinit();
    try saved.expectStatus(.see_other);
    var listed = try browser.request(.GET, "/", "", &.{.{ .name = "Accept-Language", .value = "fr" }});
    defer listed.deinit();
    try t.expect(contains(listed.body, "Nouvelle note"));
    try t.expect(contains(listed.body, "Welcome to Bazig"));
    try t.expect(contains(listed.body, "<li>&lt;b&gt;hi&lt;/b&gt;</li>"));

    {
        const conn = try fixture.state.pool.acquire();
        defer fixture.state.pool.release(conn);
        for (0..50) |_| try conn.exec(
            "INSERT INTO notes(user_id, body, created_at) SELECT user_id, ?, created_at FROM notes LIMIT 1",
            &.{.{ .text = long[0..500] }},
        );
    }
    var large: [8500]u8 = undefined;
    const draft: [8192]u8 = @splat('x');
    var rejected = try browser.postForm("/notes", try std.fmt.bufPrint(&large, "_csrf={s}&body={s}", .{ csrf, &draft }));
    defer rejected.deinit();
    try rejected.expectStatus(.unprocessable_entity);
    try t.expectEqual(50, std.mem.count(u8, rejected.body, "<li>"));

    var out = try browser.postForm("/logout", try std.fmt.bufPrint(&body, "_csrf={s}", .{csrf}));
    defer out.deinit();
    try out.expectStatus(.see_other);
    try t.expect(browser.cookie == null);
    var after = try browser.get("/");
    defer after.deinit();
    try after.expectStatus(.see_other);
}
