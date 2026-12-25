const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const db = @import("bazig_sqlite");
const App = @import("app.zig").App;
const routes = @import("routes.zig");
const database = @import("database.zig");
const articles = @import("models/articles.zig");
const slug = @import("slug.zig");

pub const Fixture = struct {
    state: App,
    app: bazig.Application,
    media: std.testing.TmpDir,
    media_path: [1024]u8,

    pub fn init(fixture: *Fixture) !void {
        fixture.media = t.tmpDir(.{ .iterate = true });
        errdefer fixture.media.cleanup();
        const media_path = fixture.media_path[0..try fixture.media.dir.realPath(t.io, &fixture.media_path)];
        fixture.state = .{
            .pool = try db.Pool.init(t.allocator, t.io, ":memory:", .{ .size = 1 }),
            .browser = .{ .gpa = t.allocator },
            .media_dir = fixture.media.dir,
            .assets = undefined,
        };
        errdefer fixture.state.pool.deinit();
        try fixture.state.assets.init(t.allocator, t.io, App.config(.{}), null, null);
        errdefer fixture.state.assets.deinit();
        {
            const conn = try fixture.state.pool.acquire();
            defer fixture.state.pool.release(conn);
            var buffer: [512]u8 = undefined;
            var log: std.Io.Writer = .fixed(&buffer);
            try db.migrate(conn, &database.migrations, .up, &log);
        }
        fixture.app = try bazig.Application.init(t.allocator, App.config(.{}));
        errdefer fixture.app.deinit();
        try fixture.app.provide(&fixture.state);
        try routes.register(&fixture.app, &fixture.state, media_path);
        fixture.app.finalize();
    }

    pub fn deinit(fixture: *Fixture) void {
        fixture.app.deinit();
        fixture.state.assets.deinit();
        fixture.state.pool.deinit();
        fixture.media.cleanup();
    }

    /// Borrow the only pooled connection for setup.
    pub fn borrow(fixture: *Fixture) !db.Connection {
        return fixture.state.pool.acquire();
    }

    pub fn release(fixture: *Fixture, conn: db.Connection) void {
        fixture.state.pool.release(conn);
    }

    pub fn get(fixture: *Fixture, path: []const u8) !bazig.testing.Response {
        return bazig.testing.Client.init(&fixture.app, t.allocator, t.io).get(path);
    }

    pub fn getWith(fixture: *Fixture, path: []const u8, headers: []const std.http.Header) !bazig.testing.Response {
        return bazig.testing.Client.init(&fixture.app, t.allocator, t.io).request(.GET, path, "", headers);
    }
};

pub fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

fn category(conn: db.Connection, name: []const u8, path: []const u8) !i64 {
    try conn.exec("INSERT INTO categories(name, slug) VALUES(?, ?)", &.{ .{ .text = name }, .{ .text = path } });
    return conn.lastInsertRowId();
}

fn article(conn: db.Connection, title: []const u8, body: []const u8, category_id: ?i64, published_at: ?i64) !i64 {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var buffer: [128]u8 = undefined;
    const id = try articles.insert(conn, arena.allocator(), null, .{
        .title = title,
        .slug = slug.fromTitle(&buffer, title),
        .summary = "Summary of " ++ "the piece",
        .body = body,
        .category_id = category_id,
    }, 1_700_000_000);
    if (published_at) |at| try articles.publish(conn, id, at);
    return id;
}

test "health routes report liveness and database readiness without caching" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var live = try fixture.get("/health/live");
    defer live.deinit();
    try live.expectStatus(.ok);
    try live.expectBody("{\"status\":\"ok\"}");
    var ready = try fixture.get("/health/ready");
    defer ready.deinit();
    try ready.expectStatus(.ok);
    try ready.expectBody("{\"status\":\"ok\"}");
    try t.expectEqualStrings("no-store", ready.header("Cache-Control").?);
}

test "slugs transliterate accents and collapse punctuation" {
    var buffer: [128]u8 = undefined;
    for ([_][2][]const u8{
        .{ "Égalité à l'école", "egalite-a-l-ecole" },
        .{ "  Œuvre & Cœur — Straße!  ", "oeuvre-coeur-strasse" },
        .{ "Zig 0.17: what's new?", "zig-0-17-what-s-new" },
        .{ "日本語", "article" },
        .{ "", "article" },
    }) |case| try t.expectEqualStrings(case[1], slug.fromTitle(&buffer, case[0]));
    try t.expect(slug.valid("egalite-a-l-ecole"));
    for ([_][]const u8{ "", "-a", "a-", "a--b", "A", "a_b", "é" }) |bad| try t.expect(!slug.valid(bad));
}

test "home lists published articles ten per page" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    {
        const conn = try fixture.borrow();
        defer fixture.release(conn);
        for (1..13) |n| {
            var title: [32]u8 = undefined;
            _ = try article(conn, try std.fmt.bufPrint(&title, "Story {d:0>2}", .{n}), "<p>Body</p>", null, 1_700_000_000 + @as(i64, @intCast(n)));
        }
        _ = try article(conn, "Unpublished draft", "<p>Hidden</p>", null, null);
    }
    var first = try fixture.get("/");
    defer first.deinit();
    try first.expectStatus(.ok);
    try t.expect(contains(first.body, "Story 12") and contains(first.body, "Story 03"));
    try t.expect(!contains(first.body, "Story 02") and !contains(first.body, "Unpublished draft"));
    try t.expect(std.mem.find(u8, first.body, "Story 12").? < std.mem.find(u8, first.body, "Story 11").?);
    try t.expect(contains(first.body, "href=\"/?page=2\""));
    var second = try fixture.get("/?page=2");
    defer second.deinit();
    try second.expectStatus(.ok);
    try t.expect(contains(second.body, "Story 02") and contains(second.body, "Story 01"));
    try t.expect(contains(second.body, "href=\"/\"") and !contains(second.body, "page=3"));
    for ([_][]const u8{ "/?page=3", "/?page=0", "/?page=x", "/?page=10001", "/?page=%zz" }) |path| {
        var res = try fixture.get(path);
        defer res.deinit();
        try t.expect(res.status == .not_found or res.status == .bad_request);
    }
}

test "drafts stay private on every public route" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    {
        const conn = try fixture.borrow();
        defer fixture.release(conn);
        const news = try category(conn, "News", "news");
        _ = try article(conn, "Visible secretword piece", "<p>secretword</p>", news, 1_700_000_100);
        _ = try article(conn, "Draft secretword", "<p>secretword draft</p>", news, null);
    }
    var draft = try fixture.get("/articles/draft-secretword");
    defer draft.deinit();
    try draft.expectStatus(.not_found);
    for ([_][]const u8{ "/", "/categories/news", "/search?q=secretword" }) |path| {
        var res = try fixture.get(path);
        defer res.deinit();
        try res.expectStatus(.ok);
        try t.expect(contains(res.body, "Visible secretword piece"));
        try t.expect(!contains(res.body, "Draft secretword"));
    }
}

test "article and category pages render stored HTML and escape metadata" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    {
        const conn = try fixture.borrow();
        defer fixture.release(conn);
        const essays = try category(conn, "Essays & <Notes>", "essays");
        _ = try article(conn, "Tom & <Jerry>", "<p><em>Kept</em><script>x</script></p>", essays, 1_700_000_000);
    }
    var page = try fixture.get("/articles/tom-jerry");
    defer page.deinit();
    try page.expectStatus(.ok);
    try t.expect(contains(page.body, "<h1>Tom &amp; &lt;Jerry&gt;</h1>"));
    try t.expect(contains(page.body, "<p><em>Kept</em></p>"));
    try t.expect(!contains(page.body, "<script>x"));
    try t.expect(contains(page.body, "href=\"/categories/essays\">Essays &amp; &lt;Notes&gt;</a>"));
    try t.expect(contains(page.body, "2023-11-14"));
    var listing = try fixture.get("/categories/essays");
    defer listing.deinit();
    try listing.expectStatus(.ok);
    try t.expect(contains(listing.body, "Tom &amp; &lt;Jerry&gt;"));
    var unknown = try fixture.get("/categories/none");
    defer unknown.deinit();
    try unknown.expectStatus(.not_found);
}

test "pages use native views, localized text and a fingerprinted stylesheet" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    {
        const conn = try fixture.borrow();
        defer fixture.release(conn);
        _ = try article(conn, "Welcome piece", "<p>Hello</p>", null, 1_700_000_000);
    }
    const french = [_]std.http.Header{.{ .name = "Accept-Language", .value = "fr-CA, en;q=0.5" }};
    var home = try fixture.getWith("/", &french);
    defer home.deinit();
    try home.expectStatus(.ok);
    try t.expect(contains(home.body, "<html lang=\"fr\" dir=\"ltr\">"));
    try t.expect(contains(home.body, "<h1>Derniers articles</h1>"));
    try t.expect(contains(home.body, "Welcome piece"));
    try t.expect(!contains(home.body, "<style>"));
    const marker = "<link rel=\"stylesheet\" href=\"";
    const start = (std.mem.find(u8, home.body, marker) orelse return error.MissingStylesheet) + marker.len;
    const end = std.mem.findScalarPos(u8, home.body, start, '"').?;
    var href_buf: [128]u8 = undefined;
    const href = try std.fmt.bufPrint(&href_buf, "{s}", .{home.body[start..end]});
    try t.expect(std.mem.startsWith(u8, href, "/build/css/journal."));
    try t.expect(std.mem.endsWith(u8, href, ".css"));

    var css = try fixture.get(href);
    defer css.deinit();
    try css.expectStatus(.ok);
    try t.expectEqualStrings("text/css; charset=utf-8", css.header("content-type").?);
    try t.expectEqualStrings("public, max-age=31536000, immutable", css.header("cache-control").?);
    try t.expectEqualStrings("nosniff", css.header("x-content-type-options").?);
    const etag = css.header("etag").?;
    try t.expect(std.mem.indexOf(u8, css.body, "font-family") != null);
    const cached = [_]std.http.Header{.{ .name = "If-None-Match", .value = etag }};
    var not_modified = try fixture.getWith(href, &cached);
    defer not_modified.deinit();
    try not_modified.expectStatus(.not_modified);
    try not_modified.expectBody("");

    var login = try fixture.getWith("/login", &french);
    defer login.deinit();
    try login.expectStatus(.ok);
    try t.expect(contains(login.body, "<html lang=\"fr\""));
    try t.expect(contains(login.body, "<h1>Connexion éditeur</h1>"));
    try t.expect(contains(login.body, "Mot de passe"));

    for ([_][]const u8{ "/articles/no-such-article", "/no/such/page" }) |path| {
        var missing = try fixture.getWith(path, &french);
        defer missing.deinit();
        try missing.expectStatus(.not_found);
        try t.expect(contains(missing.body, "<h1>Introuvable</h1>"));
    }
}

test "large article bodies stream completely through native views" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    {
        const conn = try fixture.borrow();
        defer fixture.release(conn);
        const id = try article(conn, "Long piece", "<p>seed</p>", null, 1_700_000_000);
        const big = try t.allocator.alloc(u8, 64 * 1024);
        defer t.allocator.free(big);
        @memset(big, 'x');
        const html = try std.fmt.allocPrint(t.allocator, "<p>{s}</p>", .{big});
        defer t.allocator.free(html);
        try conn.exec("UPDATE articles SET body_html = ?, body_text = ? WHERE id = ?", &.{
            .{ .text = html }, .{ .text = big }, .{ .int = id },
        });
    }
    var page = try fixture.get("/articles/long-piece");
    defer page.deinit();
    try page.expectStatus(.ok);
    try t.expect(contains(page.body, "<p>"));
    try t.expect(std.mem.endsWith(u8, page.body, "</html>\n"));
    try t.expect(page.body.len > 64 * 1024);
    try t.expect(std.mem.indexOf(u8, page.body, "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx") != null);
}

test "search ranks matches, escapes snippets and tolerates operators" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    {
        const conn = try fixture.borrow();
        defer fixture.release(conn);
        _ = try article(conn, "Notes on gardening", "<p>Mentions a &lt;b&gt; tag and zig once.</p>", null, 1_700_000_200);
        _ = try article(conn, "Zig for publishers", "<p>All about Zig.</p>", null, 1_700_000_100);
        _ = try article(conn, "Égalité salariale", "<p>Une étude.</p>", null, 1_700_000_050);
    }
    var res = try fixture.get("/search?q=zig");
    defer res.deinit();
    try res.expectStatus(.ok);
    try t.expect(std.mem.find(u8, res.body, "Zig for publishers").? < std.mem.find(u8, res.body, "Notes on gardening").?);
    try t.expect(contains(res.body, "&lt;b&gt; tag and <mark>zig</mark>"));
    var accents = try fixture.get("/search?q=egalite");
    defer accents.deinit();
    try t.expect(contains(accents.body, "Égalité salariale"));
    var prefix = try fixture.get("/search?q=garden");
    defer prefix.deinit();
    try t.expect(contains(prefix.body, "Notes on gardening"));
    for ([_][]const u8{ "%22", "*", "NEAR(", "-", "zig+OR", "%22zig%22+AND+NOT", "a%27b", "" }) |query| {
        var path: [64]u8 = undefined;
        var hostile = try fixture.get(try std.fmt.bufPrint(&path, "/search?q={s}", .{query}));
        defer hostile.deinit();
        try hostile.expectStatus(.ok);
    }
}
