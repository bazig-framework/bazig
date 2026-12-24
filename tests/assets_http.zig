const std = @import("std");
const bazig = @import("bazig");
const t = std.testing;

const etag = "\"v1,abc\"";
const cache = "public, max-age=0, must-revalidate";
const mime = "text/css; charset=utf-8";
const content = "body {}";

fn asset(ctx: *bazig.Context) !void {
    try ctx.response.sendAsset(content, mime, cache, etag);
}

test "assets retain headers for GET, HEAD and conditional responses" {
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/", asset);
    app.finalize();
    const client = bazig.testing.Client.init(&app, t.allocator, t.io);
    for ([_]std.http.Method{ .GET, .HEAD }) |method| {
        for ([_]struct { value: []const u8, match: bool }{
            .{ .value = etag, .match = true },
            .{ .value = "*", .match = true },
            .{ .value = "\"other\", \tW/" ++ etag ++ ", \"last\"", .match = true },
            .{ .value = "\"V1,abc\"", .match = false },
            .{ .value = etag ++ "junk", .match = false },
        }) |case| {
            var res = try client.request(method, "/", "", &.{.{ .name = "If-None-Match", .value = case.value }});
            defer res.deinit();
            try res.expectStatus(if (case.match) .not_modified else .ok);
            try res.expectBody(if (case.match or method == .HEAD) "" else content);
            try t.expectEqualStrings("7", res.header("content-length").?);
            try t.expectEqualStrings(cache, res.header("cache-control").?);
            try t.expectEqualStrings(mime, res.header("content-type").?);
            try t.expectEqualStrings(etag, res.header("etag").?);
            try t.expectEqualStrings("nosniff", res.header("x-content-type-options").?);
            try t.expect(res.header("x-request-id").?.len > 0);
        }
    }
}

test "HEAD and 304 omit wire bodies and keep the connection available" {
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/", asset);
    app.finalize();
    var space = try bazig.Workspace.init(t.allocator, app.config);
    defer space.deinit();
    var input = std.Io.Reader.fixed(
        "HEAD / HTTP/1.1\r\nHost: t\r\n\r\n" ++
            "GET / HTTP/1.1\r\nHost: t\r\nIf-None-Match: \"old\"\r\nif-none-match: " ++ etag ++ "\r\nContent-Length: 1\r\n\r\nx" ++
            "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n",
    );
    var buffer: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try bazig.serveConnection(&app, &space, t.io, &input, &out);
    const wire = out.buffered();
    try t.expect(std.mem.find(u8, wire, "\r\n\r\nHTTP/1.1 304 Not Modified") != null);
    try t.expect(std.mem.find(u8, wire, "\r\n\r\nHTTP/1.1 200 OK") != null);
    try t.expect(std.mem.endsWith(u8, wire, "\r\n\r\n" ++ content));
}

fn invalid(ctx: *bazig.Context) !void {
    const res = ctx.response;
    try t.expectError(error.InvalidHeader, res.sendAsset(content, "text/css\r\n", cache, etag));
    try t.expectError(error.InvalidHeader, res.sendAsset(content, mime, "public\x00", etag));
    try t.expectError(error.InvalidHeader, res.sendAsset(content, mime, cache, "unquoted"));
    try t.expectError(error.InvalidHeader, res.sendAsset(content, mime, cache, "\"x\"y\""));
    try ctx.text("fallback");
}

test "bad asset response headers fail before commit" {
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/", invalid);
    app.finalize();
    var res = try bazig.testing.Client.init(&app, t.allocator, t.io).get("/");
    defer res.deinit();
    try res.expectBody("fallback");
}
