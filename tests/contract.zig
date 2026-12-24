const std = @import("std");
const t = std.testing;
const b = @import("bazig");

const json_type: std.http.Header = .{ .name = "Content-Type", .value = "application/json" };
const form_type: std.http.Header = .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" };

const NewPost = struct {
    title: []const u8,
    body: []const u8 = "",

    pub const rules = .{ .title = .{ .required = true, .max = 6 } };
    pub const schema = .{ .title = .{ .description = "Shown in lists; max counts UTF-8 bytes", .example = "\"Hello\"" } };
};

const Post = struct { id: u32, title: []const u8, draft: bool, lang: []const u8, trace: ?[]const u8 };

const create_post = b.Contract(.{
    .id = "createPost",
    .method = .POST,
    .path = "/blogs/:blog/posts",
    .summary = "Create a post",
    .tags = &.{"posts"},
    .security = &.{.{ .name = "session", .scheme = .{ .session = "sid" } }},
    .params = struct { blog: u32 },
    .query = struct { draft: bool = false },
    .headers = struct { @"x-trace": ?[]const u8 = null },
    .cookies = struct { lang: []const u8 = "en" },
    .body = .{ .json = NewPost },
    .responses = union(enum) { created: Post, not_found: b.contract.ProblemDetails },
});

fn createPost(_: *b.Context, in: create_post.Input) !create_post.Response {
    if (in.params.blog == 404) return .{ .not_found = .{ .detail = "No such blog" } };
    return .{ .created = .{ .id = in.params.blog, .title = in.body.title, .draft = in.query.draft, .lang = in.cookies.lang, .trace = in.headers.@"x-trace" } };
}

const legacy_post = b.Contract(.{
    .id = "legacyPost",
    .method = .POST,
    .path = "/legacy",
    .body = .{ .json = NewPost },
    .problems = .legacy,
    .responses = union(enum) { created: NewPost },
});

fn legacyPost(_: *b.Context, in: legacy_post.Input) !legacy_post.Response {
    return .{ .created = in.body };
}

const Export = struct {
    name: []const u8,
    rows: u8 = 1,

    pub const rules = .{ .name = .{ .required = true } };
};

const export_rows = b.Contract(.{
    .id = "exportRows",
    .method = .POST,
    .path = "/export",
    .body = .{ .form = Export },
    .responses = union(enum) { ok: b.contract.Binary("text/csv") },
});

fn exportRows(ctx: *b.Context, in: export_rows.Input) !export_rows.Response {
    var out: std.Io.Writer.Allocating = .init(ctx.allocator());
    try out.writer.writeAll("name\n");
    for (0..in.body.rows) |_| try out.writer.print("{s}\n", .{in.body.name});
    return .{ .ok = .{ .bytes = out.written() } };
}

const Kind = enum { draft, published };

const delete_post = b.Contract(.{
    .id = "deletePost",
    .method = .DELETE,
    .path = "/posts/:id/:kind",
    .params = struct { id: u64, kind: Kind },
    .query = struct { reason: ?[]const u8 = null, weight: f32 = 1 },
    .responses = union(enum) { no_content, conflict: b.contract.ProblemDetails },
});

fn deletePost(_: *b.Context, in: delete_post.Input) !delete_post.Response {
    if (in.params.kind == .published) return .{ .conflict = .{ .title = "Published", .type = "https://example.test/published" } };
    return .no_content;
}

fn untyped(ctx: *b.Context) !void {
    try ctx.text("untyped");
}

fn contractApp(app: *b.Application) !void {
    try app.operation(create_post, createPost);
    try app.operation(legacy_post, legacyPost);
    try app.operation(export_rows, exportRows);
    try app.operation(delete_post, deletePost);
    try app.get("/plain", untyped);
    app.finalize();
}

fn expectReply(client: b.testing.Client, method: std.http.Method, path: []const u8, payload: []const u8, headers: []const std.http.Header, status: std.http.Status, media: []const u8, body: []const u8) !void {
    var res = try client.request(method, path, payload, headers);
    defer res.deinit();
    try res.expectStatus(status);
    try t.expectEqualStrings(media, res.header("content-type").?);
    try res.expectBody(body);
}

test "typed routes decode path, query, header, cookie and JSON inputs beside untyped routes" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try contractApp(&app);
    const client = b.testing.Client.init(&app, t.allocator, t.io);

    try expectReply(client, .POST, "/blogs/7/posts?draft=true", "{\"title\":\"Zig\"}", &.{
        json_type,
        .{ .name = "X-Trace", .value = "abc" },
        .{ .name = "Cookie", .value = "sid=1; lang=fr" },
    }, .created, "application/json", "{\"id\":7,\"title\":\"Zig\",\"draft\":true,\"lang\":\"fr\",\"trace\":\"abc\"}");
    try expectReply(client, .POST, "/blogs/8/posts", "{\"title\":\"Zig\",\"body\":\"x\"}", &.{json_type}, .created, "application/json", "{\"id\":8,\"title\":\"Zig\",\"draft\":false,\"lang\":\"en\",\"trace\":null}");
    try expectReply(client, .GET, "/plain", "", &.{}, .ok, "text/plain; charset=utf-8", "untyped");

    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try app.url(&out.writer, "createPost", &.{.{ .name = "blog", .value = "3" }});
    try t.expectEqualStrings("/blogs/3/posts", out.written());
}

test "typed input failures reply with Problem Details and keep byte limits distinct from characters" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try contractApp(&app);
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    const problem = "application/problem+json";

    try expectReply(client, .POST, "/blogs/7/posts", "{\"body\":\"x\"}", &.{json_type}, .unprocessable_entity, problem,
        \\{"type":"about:blank","title":"Unprocessable Entity","status":422,"errors":[{"in":"body","field":"title","code":"required","params":{"max":6}}]}
    );
    try expectReply(client, .POST, "/blogs/7/posts", "{\"title\":\"\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9\"}", &.{json_type}, .unprocessable_entity, problem,
        \\{"type":"about:blank","title":"Unprocessable Entity","status":422,"errors":[{"in":"body","field":"title","code":"max","params":{"max":6}}]}
    );
    try expectReply(client, .POST, "/blogs/7/posts?draft=maybe", "{\"title\":\"Zig\"}", &.{json_type}, .unprocessable_entity, problem,
        \\{"type":"about:blank","title":"Unprocessable Entity","status":422,"errors":[{"in":"query","field":"draft","code":"type"}]}
    );
    try expectReply(client, .POST, "/blogs/7/posts?draft=%zz", "{\"title\":\"Zig\"}", &.{json_type}, .bad_request, problem,
        \\{"type":"about:blank","title":"Bad Request","status":400,"code":"invalid_query"}
    );
    try expectReply(client, .POST, "/blogs/seven/posts", "{\"title\":\"Zig\"}", &.{json_type}, .not_found, problem,
        \\{"type":"about:blank","title":"Not Found","status":404,"errors":[{"in":"path","field":"blog","code":"type"}]}
    );
    try expectReply(client, .POST, "/blogs/7/posts", "{\"title\":", &.{json_type}, .bad_request, problem,
        \\{"type":"about:blank","title":"Bad Request","status":400,"code":"invalid_json"}
    );
    try expectReply(client, .POST, "/blogs/7/posts", "title=Zig", &.{form_type}, .unsupported_media_type, problem,
        \\{"type":"about:blank","title":"Unsupported Media Type","status":415,"code":"expected_json"}
    );
    try expectReply(client, .POST, "/blogs/404/posts", "{\"title\":\"Zig\"}", &.{json_type}, .not_found, problem,
        \\{"type":"about:blank","title":"Not Found","status":404,"detail":"No such blog"}
    );
    try expectReply(client, .DELETE, "/posts/1/published", "", &.{}, .conflict, problem,
        \\{"type":"https://example.test/published","title":"Published","status":409}
    );
}

test "legacy contracts keep the existing validation replies" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try contractApp(&app);
    const client = b.testing.Client.init(&app, t.allocator, t.io);

    try expectReply(client, .POST, "/legacy", "{\"body\":\"x\"}", &.{json_type}, .unprocessable_entity, "application/json", "{\"field\":\"title\",\"code\":\"required\"}");
    try expectReply(client, .POST, "/legacy", "{\"title\":", &.{json_type}, .bad_request, "application/json", "{\"code\":\"invalid_json\"}");
    try expectReply(client, .POST, "/legacy", "x", &.{}, .unsupported_media_type, "application/json", "{\"code\":\"expected_json\"}");
    try expectReply(client, .POST, "/legacy", "{\"title\":\"ok\"}", &.{json_type}, .created, "application/json", "{\"title\":\"ok\",\"body\":\"\"}");
}

test "typed routes decode forms and enums and send binary and empty responses" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try contractApp(&app);
    const client = b.testing.Client.init(&app, t.allocator, t.io);

    try expectReply(client, .POST, "/export", "name=Ada+L&rows=2&_csrf=x", &.{form_type}, .ok, "text/csv", "name\nAda L\nAda L\n");
    try expectReply(client, .POST, "/export", "rows=2", &.{form_type}, .unprocessable_entity, "application/problem+json",
        \\{"type":"about:blank","title":"Unprocessable Entity","status":422,"errors":[{"in":"body","field":"name","code":"required"}]}
    );
    try expectReply(client, .POST, "/export", "name=%", &.{form_type}, .bad_request, "application/problem+json",
        \\{"type":"about:blank","title":"Bad Request","status":400,"code":"invalid_form"}
    );
    try expectReply(client, .POST, "/export", "{}", &.{json_type}, .unsupported_media_type, "application/problem+json",
        \\{"type":"about:blank","title":"Unsupported Media Type","status":415,"code":"expected_form"}
    );

    var deleted = try client.request(.DELETE, "/posts/9/draft?reason=caf%C3%A9&weight=0.5", "", &.{});
    defer deleted.deinit();
    try deleted.expectStatus(.no_content);
    try deleted.expectBody("");
    try expectReply(client, .DELETE, "/posts/9/archived", "", &.{}, .not_found, "application/problem+json",
        \\{"type":"about:blank","title":"Not Found","status":404,"errors":[{"in":"path","field":"kind","code":"type"}]}
    );
    try expectReply(client, .DELETE, "/posts/9/draft?weight=heavy", "", &.{}, .unprocessable_entity, "application/problem+json",
        \\{"type":"about:blank","title":"Unprocessable Entity","status":422,"errors":[{"in":"query","field":"weight","code":"type"}]}
    );
}

const Token = struct {
    code: []const u8,

    pub const rules = .{ .code = .{ .max = 3 } };
};

const strict_token = b.Contract(.{
    .id = "strictToken",
    .method = .GET,
    .path = "/strict",
    .headers = struct { @"x-api-key": []const u8 },
    .security = &.{.{ .name = "key", .scheme = .{ .api_key = .{ .in = .header, .name = "X-Api-Key" } } }},
    .check = .always,
    .responses = union(enum) { ok: struct { tokens: []const Token } },
});

const loose_token = b.Contract(.{
    .id = "looseToken",
    .method = .GET,
    .path = "/loose",
    .check = .never,
    .responses = union(enum) { ok: Token },
});

fn strictToken(ctx: *b.Context, in: strict_token.Input) !strict_token.Response {
    const tokens = try ctx.allocator().dupe(Token, &.{ .{ .code = "ok" }, .{ .code = in.headers.@"x-api-key" } });
    return .{ .ok = .{ .tokens = tokens } };
}

fn looseToken(_: *b.Context, _: loose_token.Input) !loose_token.Response {
    return .{ .ok = .{ .code = "toolong" } };
}

fn describe(_: *b.Context, issue: b.contract.FieldError) !?[]const u8 {
    return if (std.mem.eql(u8, issue.code, "required")) "Champ obligatoire" else null;
}

test "runtime response checks are optional and problem messages can be localized" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.operation(strict_token, strictToken);
    try app.operation(loose_token, looseToken);
    try app.describeProblems(describe);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);

    try expectReply(client, .GET, "/strict", "", &.{.{ .name = "X-Api-Key", .value = "abc" }}, .ok, "application/json", "{\"tokens\":[{\"code\":\"ok\"},{\"code\":\"abc\"}]}");
    var violated = try client.request(.GET, "/strict", "", &.{.{ .name = "X-Api-Key", .value = "abcd" }});
    defer violated.deinit();
    try violated.expectStatus(.internal_server_error);
    try expectReply(client, .GET, "/loose", "", &.{}, .ok, "application/json", "{\"code\":\"toolong\"}");
    try expectReply(client, .GET, "/strict", "", &.{}, .unprocessable_entity, "application/problem+json",
        \\{"type":"about:blank","title":"Unprocessable Entity","status":422,"errors":[{"in":"header","field":"x-api-key","code":"required","message":"Champ obligatoire"}]}
    );
}

test "operation ids are route names and conflicts are rejected" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.operation(legacy_post, legacyPost);
    try t.expectError(error.DuplicateName, app.named(.GET, "/other", "legacyPost", untyped));
    try t.expectError(error.RouteConflict, app.route(.POST, "/legacy", untyped));
    app.finalize();
    try t.expectError(error.Frozen, app.operation(create_post, createPost));
}

const Upload = struct {
    title: []const u8,

    pub const rules = .{ .title = .{ .required = true } };
};

const upload_photo = b.Contract(.{
    .id = "uploadPhoto",
    .method = .POST,
    .path = "/photos",
    .body = .{ .multipart = Upload },
    .responses = union(enum) { created: struct { title: []const u8, size: u64, type: []const u8 } },
});

fn uploadPhoto(_: *b.Context, in: upload_photo.Input) !upload_photo.Response {
    const file = in.body.file orelse return error.MissingFile;
    return .{ .created = .{ .title = in.body.fields.title, .size = file.size, .type = file.content_type } };
}

test "multipart contracts decode text fields and stream the file" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var paths: [1024]u8 = undefined;
    const len = try tmp.dir.realPath(t.io, &paths);
    const temp = try std.fmt.bufPrint(paths[len..], "{s}/uploads", .{paths[0..len]});

    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.uploadOperation(upload_photo, .{ .max_bytes = 4096, .temp_dir = temp }, uploadPhoto);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    const multipart: std.http.Header = .{ .name = "Content-Type", .value = "multipart/form-data; boundary=B" };
    const part = "--B\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nSea\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"a.png\"\r\nContent-Type: image/png\r\n\r\n12345\r\n--B--\r\n";
    try expectReply(client, .POST, "/photos", part, &.{multipart}, .created, "application/json", "{\"title\":\"Sea\",\"size\":5,\"type\":\"image/png\"}");
    try expectReply(client, .POST, "/photos", "--B\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\n1\r\n--B--\r\n", &.{multipart}, .unprocessable_entity, "application/problem+json",
        \\{"type":"about:blank","title":"Unprocessable Entity","status":422,"errors":[{"in":"body","field":"title","code":"required"}]}
    );
}
