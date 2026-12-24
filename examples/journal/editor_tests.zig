const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const db = @import("bazig_sqlite");
const tests = @import("tests.zig");
const Fixture = tests.Fixture;
const contains = tests.contains;
const layout = @import("layout.zig");

const password = "an editor passphrase";

/// Holds the session cookie until `deinit`.
pub const Editor = struct {
    browser: bazig.testing.Browser,
    token: [64]u8 = undefined,

    pub fn signIn(fixture: *Fixture) !Editor {
        {
            const conn = try fixture.borrow();
            defer fixture.release(conn);
            try db.auth.register(conn, t.io, t.allocator, "writer", password);
        }
        var editor: Editor = .{ .browser = .init(&fixture.app, t.allocator, t.io) };
        errdefer editor.browser.deinit();
        var page = try editor.browser.get("/login");
        defer page.deinit();
        try page.expectStatus(.ok);
        var body: [256]u8 = undefined;
        var signed = try editor.browser.postForm("/login", try std.fmt.bufPrint(&body, "_csrf={s}&username=writer&password=an+editor+passphrase", .{try token(&page)}));
        defer signed.deinit();
        try signed.expectStatus(.see_other);
        try t.expectEqualStrings("/admin", signed.header("location").?);
        var admin = try editor.browser.get("/admin");
        defer admin.deinit();
        try admin.expectStatus(.ok);
        editor.token = (try token(&admin))[0..64].*;
        return editor;
    }

    pub fn deinit(editor: *Editor) void {
        editor.browser.deinit();
    }

    pub fn post(editor: *Editor, path: []const u8, fields: []const u8) !bazig.testing.Response {
        var body: std.Io.Writer.Allocating = .init(t.allocator);
        defer body.deinit();
        try body.writer.print("_csrf={s}", .{&editor.token});
        if (fields.len > 0) try body.writer.print("&{s}", .{fields});
        return editor.browser.postForm(path, body.written());
    }
};

pub fn token(res: *const bazig.testing.Response) ![]const u8 {
    const marker = "name=\"_csrf\" value=\"";
    const start = (std.mem.find(u8, res.body, marker) orelse return error.MissingToken) + marker.len;
    if (res.body.len < start + 64) return error.MissingToken;
    return res.body[start..][0..64];
}

fn scalarText(conn: db.Connection, sql: [:0]const u8, buffer: []u8) ![]const u8 {
    var rows = try conn.query(sql, &.{});
    defer rows.deinit();
    if (!try rows.next()) return error.NoRows;
    if (try rows.isNull(0)) return "null";
    const text = rows.text(0) catch |err| switch (err) {
        error.ColumnType => return std.fmt.bufPrint(buffer, "{d}", .{try rows.int(0)}),
        else => return err,
    };
    return std.fmt.bufPrint(buffer, "{s}", .{text});
}

fn expectQuery(fixture: *Fixture, sql: [:0]const u8, expected: []const u8) !void {
    const conn = try fixture.borrow();
    defer fixture.release(conn);
    var buffer: [256]u8 = undefined;
    try t.expectEqualStrings(expected, try scalarText(conn, sql, &buffer));
}

test "existing figures, captions and links round-trip without JavaScript" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var editor = try Editor.signIn(&fixture);
    defer editor.deinit();
    const image = "/media/0123456789abcdef0123456789abcdef.png";
    const body = "<figure><img src=\"" ++ image ++ "\" alt=\"A &amp; B\" onerror=\"x()\"><figcaption>Legende</figcaption></figure>" ++ "<p><a href=\"/articles/other\" title=\"Lire\">lien</a></p>";
    var encoded: std.Io.Writer.Allocating = .init(t.allocator);
    defer encoded.deinit();
    try encoded.writer.print("title=Rich+piece&slug=rich-piece&summary=Summary&body=", .{});
    try layout.urlEncode(&encoded.writer, body);
    try encoded.writer.writeAll("&intent=draft");
    var created = try editor.post("/admin/articles", encoded.written());
    defer created.deinit();
    try created.expectStatus(.see_other);
    const expected = "<figure><img src=\"" ++ image ++ "\" alt=\"A &amp; B\"><figcaption>Legende</figcaption></figure>" ++ "<p><a href=\"/articles/other\" title=\"Lire\">lien</a></p>";
    try expectQuery(&fixture, "SELECT body_html FROM articles", expected);

    var edit = try editor.browser.get("/admin/articles/1/edit");
    defer edit.deinit();
    try edit.expectStatus(.ok);
    try t.expect(contains(edit.body, "data-journal-editor"));
    try t.expect(contains(edit.body, "data-label-bold=\"Bold\""));
    try t.expect(contains(edit.body, "id=\"journal-media-library\""));
    try t.expect(contains(edit.body, "id=\"body\" name=\"body\">"));
    try t.expect(contains(edit.body, "&lt;figure&gt;"));
    try t.expect(contains(edit.body, "&lt;figcaption&gt;Legende&lt;/figcaption&gt;"));
    try t.expect(contains(edit.body, "&lt;a href=&quot;/articles/other&quot; title=&quot;Lire&quot;&gt;lien&lt;/a&gt;"));

    var preview = try editor.browser.get("/admin/articles/1/preview");
    defer preview.deinit();
    try preview.expectStatus(.ok);
    try t.expect(contains(preview.body, expected));
    try t.expect(!contains(preview.body, "onerror"));

    var published = try editor.post("/admin/articles/1/publish", "");
    defer published.deinit();
    try published.expectStatus(.see_other);
    var public = try fixture.get("/articles/rich-piece");
    defer public.deinit();
    try public.expectStatus(.ok);
    try t.expect(contains(public.body, "<figure><img src=\"" ++ image ++ "\" alt=\"A &amp; B\"><figcaption>Legende</figcaption></figure>"));
    try t.expect(contains(public.body, "<a href=\"/articles/other\" title=\"Lire\">lien</a>"));
}

test "editor chrome follows the request language" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var editor = try Editor.signIn(&fixture);
    defer editor.deinit();
    var created = try editor.post("/admin/articles", "title=Target&intent=draft");
    defer created.deinit();
    try created.expectStatus(.see_other);
    const french = [_]std.http.Header{.{ .name = "Accept-Language", .value = "fr" }};
    var edit = try editor.browser.request(.GET, "/admin/articles/1/edit", "", &french);
    defer edit.deinit();
    try edit.expectStatus(.ok);
    try t.expect(contains(edit.body, "<html lang=\"fr\""));
    try t.expect(contains(edit.body, "<h1>Modifier un article</h1>"));
    try t.expect(contains(edit.body, "<label for=\"title\">Titre</label>"));
    try t.expect(contains(edit.body, "data-label-bold=\"Gras\""));
    var admin = try editor.browser.request(.GET, "/admin", "", &french);
    defer admin.deinit();
    try t.expect(contains(admin.body, "Nouvel article"));
    try t.expect(contains(admin.body, "Se déconnecter"));
}

test "guests are redirected from every editor page" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const client = bazig.testing.Client.init(&fixture.app, t.allocator, t.io);
    for ([_][]const u8{ "/admin", "/admin/articles/new", "/admin/categories", "/admin/articles/1/edit", "/admin/articles/1/preview" }) |path| {
        var res = try client.get(path);
        defer res.deinit();
        try res.expectStatus(.see_other);
        try t.expectEqualStrings("/login", res.header("location").?);
    }
    var post = try client.postForm("/admin/articles", "title=x");
    defer post.deinit();
    try post.expectStatus(.see_other);
}

test "editors draft, preview, publish, unpublish and delete articles" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var editor = try Editor.signIn(&fixture);
    defer editor.deinit();
    var created = try editor.post("/admin/articles", "title=Hello+%3CWorld%3E&summary=Short&body=%3Cp%3EHi%3Cscript%3Ealert(1)%3C%2Fscript%3E%3C%2Fp%3E&intent=draft");
    defer created.deinit();
    try created.expectStatus(.see_other);
    try t.expectEqualStrings("/admin/articles/1/edit", created.header("location").?);
    try expectQuery(&fixture, "SELECT slug || ' ' || status || ' ' || body_html FROM articles", "hello-world draft <p>Hi</p>");

    var hidden = try fixture.get("/articles/hello-world");
    defer hidden.deinit();
    try hidden.expectStatus(.not_found);
    var preview = try editor.browser.get("/admin/articles/1/preview");
    defer preview.deinit();
    try preview.expectStatus(.ok);
    try t.expect(contains(preview.body, "Preview of a draft article") and contains(preview.body, "<p>Hi</p>"));
    var edit = try editor.browser.get("/admin/articles/1/edit");
    defer edit.deinit();
    try t.expect(contains(edit.body, "value=\"Hello &lt;World&gt;\""));
    try t.expect(contains(edit.body, "&lt;p&gt;Hi&lt;/p&gt;</textarea>"));

    var published = try editor.post("/admin/articles/1/publish", "");
    defer published.deinit();
    try published.expectStatus(.see_other);
    var public = try fixture.get("/articles/hello-world");
    defer public.deinit();
    try public.expectStatus(.ok);
    {
        const conn = try fixture.borrow();
        defer fixture.release(conn);
        try conn.exec("UPDATE articles SET published_at = 42", &.{});
    }
    var unpublished = try editor.post("/admin/articles/1/unpublish", "");
    defer unpublished.deinit();
    var gone = try fixture.get("/articles/hello-world");
    defer gone.deinit();
    try gone.expectStatus(.not_found);
    var again = try editor.post("/admin/articles/1/publish", "");
    defer again.deinit();
    try expectQuery(&fixture, "SELECT status || ' ' || published_at FROM articles", "published 42");

    var updated = try editor.post("/admin/articles/1", "title=Hello+again&slug=hello-again&summary=&body=%3Cp%3ENew%3C%2Fp%3E&intent=save");
    defer updated.deinit();
    try updated.expectStatus(.see_other);
    try expectQuery(&fixture, "SELECT slug || ' ' || body_html FROM articles", "hello-again <p>New</p>");

    var deleted = try editor.post("/admin/articles/1/delete", "");
    defer deleted.deinit();
    try deleted.expectStatus(.see_other);
    try t.expectEqualStrings("/admin", deleted.header("location").?);
    try expectQuery(&fixture, "SELECT count(*) FROM articles", "0");
    try expectQuery(&fixture, "SELECT count(*) FROM articles_search WHERE articles_search MATCH 'again'", "0");
    var missing = try editor.browser.get("/admin/articles/1/edit");
    defer missing.deinit();
    try missing.expectStatus(.not_found);
}

test "article forms keep input and explain problems" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var editor = try Editor.signIn(&fixture);
    defer editor.deinit();
    var first = try editor.post("/admin/articles", "title=Taken&intent=draft");
    defer first.deinit();
    try first.expectStatus(.see_other);
    for ([_][2][]const u8{
        .{ "title=&body=%3Cb%3Ekept%3C%2Fb%3E&intent=draft", "Enter a title." },
        .{ "title=Fine&slug=Bad+Slug&intent=draft", "Use lowercase letters, digits and single hyphens." },
        .{ "title=Other&slug=taken&intent=draft", "Another article already uses this slug." },
        .{ "title=Other&category=99&intent=draft", "Choose an existing category." },
    }) |case| {
        var res = try editor.post("/admin/articles", case[0]);
        defer res.deinit();
        try res.expectStatus(.unprocessable_entity);
        try t.expect(contains(res.body, case[1]));
    }
    var kept = try editor.post("/admin/articles", "title=&body=%3Cb%3Ekept%3C%2Fb%3E&intent=draft");
    defer kept.deinit();
    try t.expect(contains(kept.body, "&lt;b&gt;kept&lt;/b&gt;</textarea>"));
    try expectQuery(&fixture, "SELECT count(*) FROM articles", "1");
}

test "categories are created and removed without losing articles" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var editor = try Editor.signIn(&fixture);
    defer editor.deinit();
    var created = try editor.post("/admin/categories", "name=Field+notes");
    defer created.deinit();
    try created.expectStatus(.see_other);
    try expectQuery(&fixture, "SELECT slug FROM categories", "field-notes");
    var duplicate = try editor.post("/admin/categories", "name=FIELD+NOTES");
    defer duplicate.deinit();
    try duplicate.expectStatus(.unprocessable_entity);
    var empty = try editor.post("/admin/categories", "name=+");
    defer empty.deinit();
    try empty.expectStatus(.unprocessable_entity);
    var listing = try editor.browser.get("/admin/categories");
    defer listing.deinit();
    try t.expect(contains(listing.body, "Field notes"));
    var article = try editor.post("/admin/articles", "title=Filed&category=1&intent=publish");
    defer article.deinit();
    try article.expectStatus(.see_other);
    var public = try fixture.get("/categories/field-notes");
    defer public.deinit();
    try t.expect(contains(public.body, "Filed"));
    var removed = try editor.post("/admin/categories/1/delete", "");
    defer removed.deinit();
    try removed.expectStatus(.see_other);
    try expectQuery(&fixture, "SELECT count(*) || ' ' || coalesce(category_id, 'none') FROM articles", "1 none");
}

test "editor forms reject forged tokens" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var editor = try Editor.signIn(&fixture);
    defer editor.deinit();
    var created = try editor.post("/admin/articles", "title=Target&intent=draft");
    defer created.deinit();
    for ([_][]const u8{ "/admin/articles", "/admin/articles/1", "/admin/articles/1/publish", "/admin/articles/1/delete", "/admin/categories", "/logout" }) |path| {
        var res = try editor.browser.postForm(path, "_csrf=0000000000000000000000000000000000000000000000000000000000000000&title=x&name=x");
        defer res.deinit();
        try res.expectStatus(.forbidden);
    }
    try expectQuery(&fixture, "SELECT title || ' ' || status FROM articles", "Target draft");
    var out = try editor.post("/logout", "");
    defer out.deinit();
    try out.expectStatus(.see_other);
    var after = try editor.browser.get("/admin");
    defer after.deinit();
    try after.expectStatus(.see_other);
}
