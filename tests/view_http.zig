const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const view = @import("bazig_view");

const Page = struct {
    pub fn render(out: *std.Io.Writer, model: anytype) !void {
        try out.writeAll("<p>ok</p>");
        if (model.fail) return error.InvalidPage;
    }
};

fn buffered(ctx: *bazig.Context) !void {
    var buffer: [9]u8 = undefined;
    ctx.status = .created;
    try ctx.setCookie("session=test; Path=/");
    try view.respond(ctx, Page, .{ .fail = false }, &buffer);
}

fn streaming(ctx: *bazig.Context) !void {
    var buffer: [4]u8 = undefined;
    ctx.status = .created;
    try ctx.setCookie("session=test; Path=/");
    try view.stream(ctx, Page, .{ .fail = false }, &buffer);
}

test "exact-fit and streamed pages preserve HTML headers, status and cookies" {
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/", buffered);
    try app.get("/stream", streaming);
    app.finalize();
    const client = bazig.testing.Client.init(&app, t.allocator, t.io);
    for ([_][]const u8{ "/", "/stream" }, 0..) |path, i| {
        var res = try client.get(path);
        defer res.deinit();
        try res.expectStatus(.created);
        try res.expectBody("<p>ok</p>");
        try t.expectEqualStrings("text/html; charset=utf-8", res.header("content-type").?);
        try t.expectEqualStrings("no-store", res.header("cache-control").?);
        try t.expectEqualStrings("session=test; Path=/", res.header("set-cookie").?);
        if (i == 0) {
            try t.expectEqualStrings("9", res.header("content-length").?);
        } else {
            try t.expectEqualStrings("chunked", res.header("transfer-encoding").?);
        }
    }
}

fn recover(ctx: *bazig.Context) !void {
    var buffer: [9]u8 = undefined;
    try t.expectError(error.PageTooLarge, view.respond(ctx, Page, .{ .fail = false }, buffer[0..8]));
    try t.expectError(error.InvalidPage, view.respond(ctx, Page, .{ .fail = true }, &buffer));
    try ctx.text("fallback");
}

test "buffer overflow and other render errors allow a fallback before commitment" {
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/", recover);
    app.finalize();
    var res = try bazig.testing.Client.init(&app, t.allocator, t.io).get("/");
    defer res.deinit();
    try res.expectStatus(.ok);
    try res.expectBody("fallback");
}

fn failStream(ctx: *bazig.Context) !void {
    var buffer: [4]u8 = undefined;
    try view.stream(ctx, Page, .{ .fail = true }, &buffer);
}

test "a streaming failure leaves the last chunk unfinished and stops the connection" {
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/fail", failStream);
    try app.get("/", buffered);
    app.finalize();
    var space = try bazig.Workspace.init(t.allocator, app.config);
    defer space.deinit();
    var input = std.Io.Reader.fixed("GET /fail HTTP/1.1\r\nHost: t\r\n\r\nGET / HTTP/1.1\r\nHost: t\r\n\r\n");
    var buffer: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try bazig.serveConnection(&app, &space, t.io, &input, &out);
    const wire = out.buffered();
    try t.expectEqual(1, std.mem.count(u8, wire, "HTTP/1.1"));
    try t.expect(std.mem.find(u8, wire, "<p>ok</p>") != null);
    try t.expect(!std.mem.endsWith(u8, wire, "0\r\n\r\n"));
}

fn allocated(ctx: *bazig.Context) !void {
    try view.render(ctx, Page, .{ .fail = false });
}

fn allocatedFail(ctx: *bazig.Context) !void {
    try view.render(ctx, Page, .{ .fail = true });
}

fn customError(ctx: *bazig.Context) !void {
    try ctx.html("<h1>erreur</h1>");
}

test "view.render buffers in request memory so mid-render errors still reach onError" {
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.onError(customError);
    try app.get("/ok", allocated);
    try app.get("/fail", allocatedFail);
    app.finalize();
    const client = bazig.testing.Client.init(&app, t.allocator, t.io);
    var ok = try client.get("/ok");
    defer ok.deinit();
    try ok.expectStatus(.ok);
    try ok.expectBody("<p>ok</p>");

    var fail = try client.get("/fail");
    defer fail.deinit();
    try fail.expectStatus(.internal_server_error);
    try fail.expectBody("<h1>erreur</h1>");
}
