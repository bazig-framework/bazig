const std = @import("std");
const t = std.testing;
const b = @import("bazig");
const Header = std.http.Header;

fn count(res: *const b.testing.Response, name: []const u8) usize {
    var n: usize = 0;
    var it = std.http.HeaderIterator.init(res.head);
    while (it.next()) |h| n += @intFromBool(std.ascii.eqlIgnoreCase(h.name, name));
    return n;
}

fn expectHeader(res: *const b.testing.Response, name: []const u8, value: ?[]const u8) !void {
    try t.expectEqual(@as(usize, if (value == null) 0 else 1), count(res, name));
    if (value) |v| try t.expectEqualStrings(v, res.header(name).?);
}

fn secure(ctx: *b.Context) !void {
    var policy = "max-age=1".*;
    try ctx.setHeader("strict-transport-security", &policy);
    policy = @splat('x');
    try ctx.setHeader("X-Frame-Options", "SAMEORIGIN");
    try ctx.setHeader("cache-control", "public, max-age=60");
    try ctx.setHeader("vary", "cookie");
    try ctx.next();
}

fn page(ctx: *b.Context) !void {
    try ctx.html("<p>hi</p>");
}

fn streamed(ctx: *b.Context) !void {
    var buf: [64]u8 = undefined;
    var body = try ctx.beginHtml(&buf);
    try body.writer.writeAll("<p>hi</p>");
    try body.end();
}

fn compressed(ctx: *b.Context) !void {
    try ctx.sendCompressed(.ok, "hi", "text/plain");
}

fn asset(ctx: *b.Context) !void {
    try ctx.response.sendAsset("body{}", "text/css", "public, immutable", "\"v1\"");
}

fn renewed(ctx: *b.Context) !void {
    try ctx.setCookie("session=abc; Path=/");
    try asset(ctx);
}

fn directCookie(ctx: *b.Context) !void {
    try ctx.response.sendWithHeaders(.ok, "hi", "text/plain", &.{.{ .name = "Set-Cookie", .value = "language=fr" }});
}

fn streamedCookie(ctx: *b.Context) !void {
    var buf: [64]u8 = undefined;
    var body = try ctx.response.beginWithHeaders(.ok, "text/plain", &buf, &.{
        .{ .name = "cache-control", .value = "public, private=\"x-metadata\"" },
        .{ .name = "set-cookie", .value = "language=fr" },
    });
    try body.end();
}

fn privately(ctx: *b.Context) !void {
    try ctx.setCookie("session=abc; Path=/");
    try ctx.setHeader("cache-control", "private, max-age=60");
    try ctx.text("hi");
}

test "headers set by middleware reach every kind of reply with one clear winner" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.use(secure);
    try app.get("/page", page);
    try app.get("/streamed", streamed);
    try app.get("/compressed", compressed);
    try app.get("/asset", asset);
    try app.get("/renewed", renewed);
    try app.get("/direct", directCookie);
    try app.get("/streamed-cookie", streamedCookie);
    try app.get("/privately", privately);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    // The reply call wins over middleware, which wins over the defaults of an HTML page.
    for ([_][2][]const u8{
        .{ "/page", "public, max-age=60" },
        .{ "/streamed", "public, max-age=60" },
        .{ "/compressed", "public, max-age=60" },
        .{ "/asset", "public, immutable" },
        .{ "/renewed", "no-store" }, // A shared cache must never keep a session cookie.
        .{ "/direct", "no-store" },
        .{ "/streamed-cookie", "no-store" },
        .{ "/privately", "private, max-age=60" },
    }) |case| {
        errdefer std.debug.print("path {s}\n", .{case[0]});
        var res = try client.get(case[0]);
        defer res.deinit();
        try res.expectStatus(.ok);
        try expectHeader(&res, "strict-transport-security", "max-age=1");
        try expectHeader(&res, "x-frame-options", "SAMEORIGIN");
        try expectHeader(&res, "cache-control", case[1]);
        try t.expectEqual(@as(usize, if (std.mem.eql(u8, case[0], "/compressed")) 2 else 1), count(&res, "vary"));
    }
    var cached = try client.request(.GET, "/asset", "", &.{.{ .name = "If-None-Match", .value = "\"v1\"" }});
    defer cached.deinit();
    try cached.expectStatus(.not_modified);
    try expectHeader(&cached, "strict-transport-security", "max-age=1");
}

fn rejected(ctx: *b.Context) !void {
    for ([_][2][]const u8{
        .{ "content-length", "1" }, .{ "Transfer-Encoding", "chunked" }, .{ "connection", "close" },
        .{ "content-type", "a/b" }, .{ "x-request-id", "7" },            .{ "", "a" },
        .{ "x-a", "a\r\nx-b: b" },  .{ "x a", "a" },                     .{ "x-a:", "a" },
    }) |h| try t.expectError(error.InvalidHeader, ctx.setHeader(h[0], h[1]));
    var name = "x-0".*;
    for (0..16) |i| {
        name[2] = @intCast('a' + i);
        try ctx.setHeader(&name, "1");
    }
    try t.expectError(error.TooManyHeaders, ctx.setHeader("x-one-more", "1"));
    try ctx.setHeader("X-A", "2");
    try ctx.text("ok");
    try t.expectError(error.ResponseCommitted, ctx.setHeader("x-a", "3"));
    try t.expectError(error.ResponseCommitted, ctx.setCookie("a=b"));
}

fn badAssetEncoding(ctx: *b.Context) !void {
    for ([_][]const u8{ "", "   ", "gzip\r\nx-injected: 1", "br\x7f" }) |enc| {
        try t.expectError(error.InvalidHeader, ctx.response.sendAssetEncoded("hi", "text/plain", "no-cache", "\"v1\"", enc, true));
    }
    try ctx.text("ok");
}

test "setHeader refuses framing headers, injection and more than its fixed budget" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/", rejected);
    try app.get("/asset-enc", badAssetEncoding);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    var res = try client.get("/");
    defer res.deinit();
    try res.expectStatus(.ok);
    try expectHeader(&res, "x-a", "2");
    var enc = try client.get("/asset-enc");
    defer enc.deinit();
    try enc.expectStatus(.ok);
    try enc.expectBody("ok");
}

fn formRoute(ctx: *b.Context) !void {
    _ = try ctx.form() orelse return;
    try ctx.text("ok");
}

fn queryRoute(ctx: *b.Context) !void {
    _ = try ctx.queryParams() orelse return;
    try ctx.text("ok");
}

fn frenchErrors(ctx: *b.Context) !void {
    try ctx.text(switch (ctx.status) {
        .bad_request => "requete invalide",
        .unsupported_media_type => "format non pris en charge",
        else => "erreur",
    });
}

test "form and query refusals go through app.onError when installed" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.onError(frenchErrors);
    try app.route(.POST, "/form", formRoute);
    try app.get("/query", queryRoute);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);

    var bad_form = try client.postForm("/form", "=bad");
    defer bad_form.deinit();
    try bad_form.expectStatus(.bad_request);
    try bad_form.expectBody("requete invalide");

    var wrong_type = try client.postJson("/form", "{}");
    defer wrong_type.deinit();
    try wrong_type.expectStatus(.unsupported_media_type);
    try wrong_type.expectBody("format non pris en charge");

    var bad_query = try client.get("/query?=bad");
    defer bad_query.deinit();
    try bad_query.expectStatus(.bad_request);
    try bad_query.expectBody("requete invalide");
}

fn signIn(ctx: *b.Context) !void {
    try ctx.setCookie("session=guest; Path=/");
    try ctx.setCookie("session=ada; Path=/; HttpOnly");
    try ctx.setCookie("sess=short; Path=/");
    try ctx.setCookie("flash=welcome; Path=/");
    try ctx.redirect("/whoami");
}

fn whoami(ctx: *b.Context) !void {
    const seen = try std.fmt.allocPrint(ctx.allocator(), "{s} {s} {s}", .{ ctx.cookie("session") orelse "-", ctx.cookie("sess") orelse "-", ctx.cookie("flash") orelse "-" });
    if (ctx.cookie("flash") != null) try ctx.setCookie("flash=; Path=/; Max-Age=0");
    try ctx.text(seen);
}

test "a reply carries every cookie it sets and the test browser returns them all" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/login", signIn);
    try app.get("/whoami", whoami);
    app.finalize();
    var browser = b.testing.Browser.init(&app, t.allocator, t.io);
    defer browser.deinit();
    var login = try browser.get("/login");
    defer login.deinit();
    try t.expectEqual(3, count(&login, "set-cookie"));
    for ([_][]const u8{ "ada short welcome", "ada short -" }) |want| {
        var res = try browser.get("/whoami");
        defer res.deinit();
        try res.expectBody(want);
    }
}

fn boom(ctx: *b.Context) !void {
    try ctx.setCookie("session=abc; Path=/");
    try ctx.setHeader("content-encoding", "gzip");
    try ctx.setHeader("cache-control", "public, max-age=3600");
    try ctx.setHeader("referrer-policy", "no-referrer");
    return error.Confidential;
}

fn silent(ctx: *b.Context) !void {
    try ctx.setHeader("content-encoding", "gzip");
    try ctx.setHeader("cache-control", "public, max-age=60");
}

fn exhaust(ctx: *b.Context) !void {
    _ = try ctx.allocator().alloc(u8, 1 << 20);
}

fn explain(ctx: *b.Context) !void {
    try b.contract.problem(ctx, ctx.status, .{ .code = ctx.route.pattern });
}

fn broken(ctx: *b.Context) !void {
    try t.expectError(error.AlreadyDispatched, ctx.next());
    return error.HookFailed;
}

test "one error hook replaces every plain error reply and may fail safely" {
    for ([_]?b.Handler{ null, explain, broken, silent }) |hook| {
        var app = try b.Application.init(t.allocator, .{});
        defer app.deinit();
        try app.get("/boom", boom);
        try app.get("/silent", silent);
        try app.get("/oom", exhaust);
        if (hook) |handler| try app.onError(handler);
        app.finalize();
        try t.expectError(error.Frozen, app.onError(silent));
        const client = b.testing.Client.init(&app, t.allocator, t.io);
        for ([_]struct { std.http.Method, []const u8, std.http.Status, []const u8, []const u8 }{
            .{ .GET, "/none", .not_found, "Not Found", "-" },
            .{ .POST, "/boom", .method_not_allowed, "Method Not Allowed", "-" },
            .{ .GET, "/boom", .internal_server_error, "Internal Server Error", "/boom" },
            .{ .GET, "/silent", .internal_server_error, "Internal Server Error", "/silent" },
            .{ .GET, "/oom", .service_unavailable, "Service Unavailable", "/oom" },
        }) |case| {
            var res = try client.request(case[0], case[1], "", &.{});
            defer res.deinit();
            try res.expectStatus(case[2]);
            if (hook == @as(?b.Handler, explain)) {
                try expectHeader(&res, "content-type", "application/problem+json");
                var buf: [64]u8 = undefined;
                try t.expect(std.mem.find(u8, res.body, try std.fmt.bufPrint(&buf, "\"code\":\"{s}\"", .{case[4]})) != null);
            } else try res.expectBody(case[3]);
            try expectHeader(&res, "allow", if (case[2] == .method_not_allowed) "GET, HEAD" else null);
            try expectHeader(&res, "content-encoding", null);
            if (case[2] == .internal_server_error) try expectHeader(&res, "cache-control", "no-store");
            if (std.mem.eql(u8, case[1], "/boom") and case[0] == .GET) {
                try expectHeader(&res, "referrer-policy", "no-referrer");
                try expectHeader(&res, "set-cookie", "session=abc; Path=/");
            }
        }
    }
}

fn ownOptions(ctx: *b.Context) !void {
    ctx.status = .no_content;
    try ctx.text("");
}

test "CORS answers preflights and labels every reply for listed origins only" {
    const mine = "https://app.example.org";
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    for ([_]@FieldType(b.Application, "cross_origin"){
        .{ .origins = &.{} },
        .{ .origins = &.{"https://app.example.org/"} },
        .{ .origins = &.{"app.example.org"} },
        .{ .origins = &.{"*"}, .credentials = true },
        .{ .origins = &.{ "*", mine } },
        .{ .origins = &.{"https://*.example.org"} },
    }) |bad| try t.expectError(error.InvalidOrigin, app.cors(bad.?));
    try app.cors(.{ .origins = &.{ "http://localhost:5173", mine }, .credentials = true });
    try app.route(.POST, "/posts", page);
    try app.get("/boom", boom);
    try app.route(.OPTIONS, "/own", ownOptions);
    app.finalize();
    try t.expectError(error.Frozen, app.cors(.{ .origins = &.{mine} }));
    const client = b.testing.Client.init(&app, t.allocator, t.io);

    for ([_][]const u8{ "/posts", "/none" }) |path| {
        var preflight = try client.request(.OPTIONS, path, "", &.{
            .{ .name = "Origin", .value = mine },
            .{ .name = "Access-Control-Request-Method", .value = "DELETE" },
            .{ .name = "Access-Control-Request-Headers", .value = "content-type,x-csrf-token" },
        });
        defer preflight.deinit();
        try preflight.expectStatus(.no_content);
        try expectHeader(&preflight, "access-control-allow-origin", mine);
        try expectHeader(&preflight, "access-control-allow-credentials", "true");
        try expectHeader(&preflight, "access-control-allow-methods", "DELETE");
        try expectHeader(&preflight, "access-control-allow-headers", "content-type,x-csrf-token");
    }
    // A refusal still reaches the page, whatever refused it.
    for ([_]struct { std.http.Method, []const u8, std.http.Status }{
        .{ .POST, "/posts", .ok },
        .{ .GET, "/none", .not_found },
        .{ .DELETE, "/posts", .method_not_allowed },
        .{ .GET, "/boom", .internal_server_error },
        .{ .OPTIONS, "/own", .no_content },
    }) |case| {
        var res = try client.request(case[0], case[1], "", &.{.{ .name = "Origin", .value = mine }});
        defer res.deinit();
        try res.expectStatus(case[2]);
        try expectHeader(&res, "access-control-allow-origin", mine);
        try expectHeader(&res, "vary", "origin");
    }
    for ([_][]const Header{
        &.{},
        &.{.{ .name = "Origin", .value = "https://evil.example" }},
        &.{.{ .name = "Origin", .value = "null" }},
        &.{.{ .name = "Origin", .value = "https://app.example.org.evil.example" }},
    }) |headers| {
        var res = try client.request(.POST, "/posts", "", headers);
        defer res.deinit();
        try expectHeader(&res, "access-control-allow-origin", null);
        try expectHeader(&res, "access-control-allow-credentials", null);
        // Caches must not give this reply to a listed origin.
        try expectHeader(&res, "vary", "origin");
    }
    var refused = try client.request(.OPTIONS, "/posts", "", &.{
        .{ .name = "Origin", .value = "https://evil.example" },
        .{ .name = "Access-Control-Request-Method", .value = "POST" },
    });
    defer refused.deinit();
    try refused.expectStatus(.method_not_allowed);
    try expectHeader(&refused, "access-control-allow-origin", null);
}

test "a public API allows any origin without credentials" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.cors(.{ .origins = &.{"*"} });
    try app.get("/", asset);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    for ([_][]const Header{ &.{}, &.{.{ .name = "Origin", .value = "https://any.example" }} }) |headers| {
        var res = try client.request(.GET, "/", "", headers);
        defer res.deinit();
        try expectHeader(&res, "access-control-allow-origin", "*");
        try expectHeader(&res, "access-control-allow-credentials", null);
        try expectHeader(&res, "vary", null);
    }
}

const Files = struct {
    dir: std.Io.Dir,

    fn show(ctx: *b.Context) !void {
        const files = try ctx.service(Files);
        try ctx.setHeader("content-disposition", "attachment; filename=\"a.txt\"");
        if (!try ctx.sendFile(files.dir, ctx.param("name").?, "text/plain", "public, max-age=60")) return error.Missing;
    }
};

test "files answer byte ranges and revalidation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "0123456789" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "empty", .data = "" });
    var files: Files = .{ .dir = tmp.dir };
    var app = try b.Application.init(t.allocator, .{ .scratch_bytes = 256 });
    defer app.deinit();
    try app.provide(&files);
    try app.get("/:name", Files.show);
    try app.route(.POST, "/:name", Files.show);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    var full = try client.get("/a.txt");
    defer full.deinit();
    try full.expectBody("0123456789");
    try expectHeader(&full, "accept-ranges", "bytes");
    try expectHeader(&full, "content-disposition", "attachment; filename=\"a.txt\"");
    const tag = full.header("etag").?;

    for ([_][3][]const u8{
        .{ "bytes=0-3", "0123", "bytes 0-3/10" },
        .{ "bytes=7-", "789", "bytes 7-9/10" },
        .{ "bytes=-2", "89", "bytes 8-9/10" },
        .{ "bytes=-99", "0123456789", "bytes 0-9/10" },
        .{ "bytes=8-99999999999999999999", "0123456789", "" },
        .{ "bytes=8-400", "89", "bytes 8-9/10" },
        .{ "Bytes= 9-9", "9", "bytes 9-9/10" },
        .{ "bytes=5-4", "0123456789", "" },
        .{ "bytes=0-1,3-4", "0123456789", "" },
        .{ "bytes=a-b", "0123456789", "" },
        .{ "bytes=-", "0123456789", "" },
        .{ "bytes=", "0123456789", "" },
        .{ "lines=0-1", "0123456789", "" },
        .{ "bytes=10-", "", "bytes */10" },
        .{ "bytes=-0", "", "bytes */10" },
    }) |case| {
        errdefer std.debug.print("range {s}\n", .{case[0]});
        var res = try client.request(.GET, "/a.txt", "", &.{ .{ .name = "Range", .value = case[0] }, .{ .name = "If-Range", .value = tag } });
        defer res.deinit();
        try res.expectStatus(if (case[2].len == 0) .ok else if (case[1].len == 0) .range_not_satisfiable else .partial_content);
        try res.expectBody(case[1]);
        try expectHeader(&res, "content-range", if (case[2].len == 0) null else case[2]);
    }
    const range: Header = .{ .name = "Range", .value = "bytes=0-3" };
    for ([_]struct { std.http.Method, []const u8, []const Header, std.http.Status }{
        .{ .GET, "/a.txt", &.{ range, .{ .name = "If-Range", .value = "\"old\"" } }, .ok },
        .{ .HEAD, "/a.txt", &.{range}, .ok },
        .{ .POST, "/a.txt", &.{ range, .{ .name = "If-None-Match", .value = tag } }, .ok },
        .{ .GET, "/empty", &.{range}, .ok },
        .{ .GET, "/a.txt", &.{ range, .{ .name = "If-None-Match", .value = tag } }, .not_modified },
    }) |case| {
        var res = try client.request(case[0], case[1], "", case[2]);
        defer res.deinit();
        try res.expectStatus(case[3]);
        try expectHeader(&res, "content-range", null);
        try expectHeader(&res, "cache-control", "public, max-age=60");
    }
    var cached = try client.raw(.GET, "GET /a.txt HTTP/1.1\r\nHost: t\r\nIf-None-Match: *\r\n\r\n");
    defer cached.deinit();
    try cached.expectStatus(.not_modified);
    try expectHeader(&cached, "connection", null);
    try expectHeader(&cached, "content-length", null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "changed" });
    var changed = try client.request(.GET, "/a.txt", "", &.{.{ .name = "If-None-Match", .value = tag }});
    defer changed.deinit();
    try changed.expectStatus(.ok);
    try changed.expectBody("changed");
}
