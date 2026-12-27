const std = @import("std");
const t = std.testing;
const b = @import("bazig");

fn exchange(app: *const b.Application, raw: []const u8, buf: []u8) ![]const u8 {
    var in: std.Io.Reader = .fixed(raw);
    var out: std.Io.Writer = .fixed(buf);
    var space = try b.Workspace.init(t.allocator, app.config);
    defer space.deinit();
    try b.serveConnection(app, &space, t.io, &in, &out);
    return out.buffered();
}

fn present(data: []const u8, expected: []const u8) !void {
    if (std.mem.findPosLinear(u8, data, 0, expected) == null) {
        std.debug.print("missing {s} in {s}\n", .{ expected, data });
        return error.UnexpectedResponse;
    }
}

fn echo(ctx: *b.Context) !void {
    try ctx.text(try std.fmt.allocPrint(ctx.allocator(), "{s} {s} {s} {s}", .{
        ctx.param("id").?, ctx.query, ctx.header("X-Name").?, ctx.body,
    }));
}

fn hello(ctx: *b.Context) !void {
    try ctx.text("hello");
}

test "keep-alive preserves target and headers across body reads and dispatches the next request" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.route(.POST, "/echo/:id", echo);
    try app.get("/", hello);
    app.finalize();
    var buf: [2048]u8 = undefined;
    const data = try exchange(&app, "POST /echo/7?q=1 HTTP/1.1\r\nHost: test\r\nx-name: Ada\r\nContent-Length: 4\r\n\r\nZig!" ++
        "GET / HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n", &buf);
    try present(data, "7 q=1 Ada Zig!HTTP/1.1 200 OK");
    try present(data, "connection: close");
    try t.expect(std.mem.endsWith(u8, data, "\r\n\r\nhello"));
}

test "protocol errors are bounded, close the connection and preserve method semantics" {
    var app = try b.Application.init(t.allocator, .{ .body_bytes = 4, .header_bytes = 256 });
    defer app.deinit();
    try app.get("/", hello);
    try app.route(.POST, "/echo/:id", echo);
    app.finalize();
    var buf: [2048]u8 = undefined;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 5\r\n\r\n", "413 " },
        .{ "POST / HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n5\r\n12345\r\n0\r\n\r\n", "413 " },
        .{ "GET / HTTP/1.1\r\nHost: t\r\nX: " ++ @as([256]u8, @splat('x')) ++ "\r\n\r\n", "431 " },
        .{ "invalid\r\n\r\n", "400 " },
        .{ "POST / HTTP/1.1\r\nHost: t\r\nExpect: other\r\n\r\n", "417 " },
        .{ "POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 2\r\n\r\nx", "400 " },
    };
    for (cases) |case| {
        const data = try exchange(&app, case[0], &buf);
        try present(data, case[1]);
        try present(data, "connection: close");
    }
    try present(try exchange(&app, "GET /none HTTP/1.1\r\nHost: t\r\n\r\n", &buf), "404 Not Found");
    const invalid = try exchange(&app, "PUT / HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(invalid, "405 Method Not Allowed");
    try present(invalid, "allow: GET, HEAD");
    const head = try exchange(&app, "HEAD / HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(head, "content-length: 5");
    try t.expect(std.mem.endsWith(u8, head, "\r\n\r\n"));
    const chunks = try exchange(&app, "POST /echo/3?a HTTP/1.1\r\nHost: t\r\nX-name: P\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n1234\r\n0\r\n\r\n", &buf);
    try present(chunks, "3 a P 1234");
}

fn gate(ctx: *b.Context) !void {
    if (ctx.header("X-Skip") != null) {
        ctx.status = .forbidden;
        return ctx.text("stopped");
    }
    ctx.status = .accepted;
    try ctx.next();
}
fn checkGate(ctx: *b.Context) !void {
    if (ctx.status != .accepted) return error.WrongOrder;
    ctx.status = .created;
    try ctx.next();
}
fn json(ctx: *b.Context) !void {
    try ctx.json(.{ .id = ctx.param("id").? });
}
fn writeChunks(_: *b.Context, writer: *std.Io.Writer) !void {
    try writer.writeAll("first");
    try writer.flush();
    try writer.writeAll("second");
}
fn stream(ctx: *b.Context) !void {
    try ctx.streamText(writeChunks);
}
fn fail(_: *b.Context) !void {
    return error.ConfidentialDetail;
}
fn exhaust(ctx: *b.Context) !void {
    _ = try ctx.allocator().alloc(u8, 17);
}
fn lateError(ctx: *b.Context) !void {
    try ctx.text("done");
    return error.Late;
}

test "middleware wraps or short-circuits JSON and streamed handlers" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.use(gate);
    try app.use(checkGate);
    try app.get("/json/:id", json);
    try app.get("/stream", stream);
    app.finalize();
    try t.expectError(error.Frozen, app.use(gate));
    var buf: [2048]u8 = undefined;
    const response = try exchange(&app, "GET /json/42 HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(response, "201 Created");
    try present(response, "content-type: application/json");
    try present(response, "{\"id\":\"42\"}");
    const blocked = try exchange(&app, "GET /json/42 HTTP/1.1\r\nHost: t\r\nX-Skip: yes\r\n\r\n", &buf);
    try present(blocked, "403 Forbidden");
    try present(blocked, "stopped");
    const data = try exchange(&app, "GET /stream HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(data, "transfer-encoding: chunked");
    try present(data, "first");
    try present(data, "second");
    try t.expect(std.mem.endsWith(u8, data, "0\r\n\r\n"));
}

test "errors before a reply are sanitized, scratch recovers and a committed reply is never duplicated" {
    var app = try b.Application.init(t.allocator, .{ .scratch_bytes = 16 });
    defer app.deinit();
    try app.get("/error", fail);
    try app.get("/oom", exhaust);
    try app.get("/late", lateError);
    try app.get("/", hello);
    app.finalize();
    var buf: [2048]u8 = undefined;
    const data = try exchange(&app, "GET /error HTTP/1.1\r\nHost: t\r\n\r\nGET /oom HTTP/1.1\r\nHost: t\r\n\r\nGET / HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(data, "500 Internal Server Error");
    try present(data, "503 Service Unavailable");
    try t.expect(std.mem.findPosLinear(u8, data, 0, "ConfidentialDetail") == null);
    try t.expect(std.mem.endsWith(u8, data, "hello"));
    const late = try exchange(&app, "GET /late HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try t.expect(std.mem.endsWith(u8, late, "done"));
}

fn validators(ctx: *b.Context) !void {
    var last_modified = [_]std.http.Header{.{ .name = "last-modified", .value = "Tue, 14 Nov 2023 22:13:20 GMT" }};
    if (try ctx.response.sendNotModified("\"v1\"", &last_modified)) return;
    var buf: [256]u8 = undefined;
    var extra = [_]std.http.Header{
        .{ .name = "etag", .value = "\"v1\"" },
        .{ .name = "last-modified", .value = last_modified[0].value },
    };
    var body = try ctx.response.beginWithHeaders(.ok, "application/atom+xml; charset=utf-8", &buf, &extra);
    try body.writer.writeAll("<feed/>");
    try body.end();
}

fn badExtra(ctx: *b.Context) !void {
    var buf: [64]u8 = undefined;
    _ = try ctx.response.beginWithHeaders(.ok, "text/plain", &buf, &.{.{ .name = "x-bad", .value = "a\nb" }});
}

fn badTag(ctx: *b.Context) !void {
    if (try ctx.response.sendNotModified("v1", &.{})) return;
    try ctx.text("ok");
}

test "conditional streaming replies validate headers and reuse weak ETag matching" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/feed", validators);
    try app.get("/bad-extra", badExtra);
    try app.get("/bad-tag", badTag);
    app.finalize();
    var buf: [4096]u8 = undefined;
    const first = try exchange(&app, "GET /feed HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(first, "HTTP/1.1 200 OK");
    try present(first, "transfer-encoding: chunked");
    try present(first, "content-type: application/atom+xml; charset=utf-8");
    try present(first, "etag: \"v1\"");
    try present(first, "last-modified: Tue, 14 Nov 2023 22:13:20 GMT");
    try t.expect(std.mem.endsWith(u8, first, "7\r\n<feed/>\r\n0\r\n\r\n"));
    for ([_][]const u8{ "\"v1\"", "W/\"v1\"", "\"other\", \"v1\"", "*" }) |tag| {
        var request: [256]u8 = undefined;
        const raw = try std.fmt.bufPrint(&request, "GET /feed HTTP/1.1\r\nHost: t\r\nIf-None-Match: {s}\r\n\r\n", .{tag});
        const head = try exchange(&app, raw, &buf);
        try t.expect(std.mem.startsWith(u8, head, "HTTP/1.1 304 Not Modified\r\n"));
        try present(head, "etag: \"v1\"");
        try present(head, "last-modified: Tue, 14 Nov 2023 22:13:20 GMT");
        try present(head, "x-request-id: ");
        try t.expect(std.mem.endsWith(u8, head, "\r\n\r\n"));
    }
    try present(try exchange(&app, "GET /feed HTTP/1.1\r\nHost: t\r\nIf-None-Match: \"v2\"\r\n\r\n", &buf), "HTTP/1.1 200 OK");
    try present(try exchange(&app, "GET /bad-extra HTTP/1.1\r\nHost: t\r\n\r\n", &buf), "HTTP/1.1 500 Internal Server Error");
    try present(try exchange(&app, "GET /bad-tag HTTP/1.1\r\nHost: t\r\n\r\n", &buf), "HTTP/1.1 500 Internal Server Error");
}

test "HTTP/1.1 requires a single nonempty Host and respects close in a token list" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    var buf: [2048]u8 = undefined;
    for ([_][]const u8{ "GET / HTTP/1.1\r\n\r\n", "GET / HTTP/1.1\r\nHost: \r\n\r\n", "GET / HTTP/1.1\r\nHost: t\r\nHost: t\r\n\r\n" }) |raw| {
        try present(try exchange(&app, raw, &buf), "400 Bad Request");
    }
    const data = try exchange(&app, "GET / HTTP/1.1\r\nHost: t\r\nConnection: keep-alive, close\r\n\r\n", &buf);
    try present(data, "connection: close");
}

fn whoami(ctx: *b.Context) !void {
    const address = ctx.clientAddress() orelse return ctx.text("none");
    try ctx.text(try std.fmt.allocPrint(ctx.allocator(), "{f}", .{address}));
}

test "clientAddress believes X-Forwarded-For only from trusted proxies (SR-6)" {
    var app = try b.Application.init(t.allocator, .{ .trusted_proxies = try .parse("10.0.0.0/8, ::1") });
    defer app.deinit();
    try app.get("/", whoami);
    app.finalize();
    const Case = struct { peer: []const u8, forwarded: []const []const u8 = &.{}, want: []const u8 };
    for ([_]Case{
        // An untrusted peer cannot spoof its address.
        .{ .peer = "203.0.113.9", .forwarded = &.{"198.51.100.1"}, .want = "203.0.113.9:0" },
        .{ .peer = "10.1.2.3", .want = "10.1.2.3:0" },
        .{ .peer = "10.1.2.3", .forwarded = &.{"198.51.100.1, 203.0.113.7"}, .want = "203.0.113.7:0" },
        .{ .peer = "10.1.2.3", .forwarded = &.{ "203.0.113.7", "10.9.9.9" }, .want = "203.0.113.7:0" },
        .{ .peer = "10.1.2.3", .forwarded = &.{"203.0.113.7, 198.51.100.1:4711"}, .want = "198.51.100.1:0" },
        .{ .peer = "10.1.2.3", .forwarded = &.{"203.0.113.7, not-an-address"}, .want = "10.1.2.3:0" },
        .{ .peer = "10.1.2.3", .forwarded = &.{"10.0.0.5"}, .want = "10.1.2.3:0" },
        .{ .peer = "::1", .forwarded = &.{"2001:db8::5"}, .want = "[2001:db8::5]:0" },
        .{ .peer = "::ffff:10.1.2.3", .forwarded = &.{"198.51.100.1"}, .want = "198.51.100.1:0" },
    }) |case| {
        var client = b.testing.Client.init(&app, t.allocator, t.io);
        client.peer = try .parse(case.peer, 4321);
        var headers: [2]std.http.Header = undefined;
        for (case.forwarded, 0..) |value, i| headers[i] = .{ .name = "X-Forwarded-For", .value = value };
        var res = try client.request(.GET, "/", "", headers[0..case.forwarded.len]);
        defer res.deinit();
        try t.expectEqualStrings(case.want, res.body);
    }
}

test "BAZIG_TRUSTED_PROXIES takes a bounded CIDR list" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("BAZIG_TRUSTED_PROXIES", "127.0.0.1, 172.16.0.0/12,fd00::/8");
    const config = try b.Config.fromEnv(&env);
    try t.expect(config.trusted_proxies.contains(try .parse("172.31.255.1", 0)));
    try t.expect(config.trusted_proxies.contains(try .parse("fd12::1", 0)));
    try t.expect(!config.trusted_proxies.contains(try .parse("172.32.0.1", 0)));
    try t.expect(!(b.Config{}).trusted_proxies.contains(try .parse("127.0.0.1", 0)));
    for ([_][]const u8{ "10.0.0.0/33", "::/129", "10.0.0.0/x", "example.org" }) |value| {
        try env.put("BAZIG_TRUSTED_PROXIES", value);
        try t.expectError(error.InvalidTrustedProxies, b.Config.fromEnv(&env));
    }
    var many: [9 * 33]u8 = undefined;
    for (0..33) |i| @memcpy(many[9 * i ..][0..9], "10.0.0.1,");
    try env.put("BAZIG_TRUSTED_PROXIES", &many);
    try t.expectError(error.InvalidTrustedProxies, b.Config.fromEnv(&env));
}

fn compressedJson(ctx: *b.Context) !void {
    const payload = "{\"items\":[{\"id\":1,\"name\":\"Alpha Widget\",\"price\":328,\"total\":14760},{\"id\":2,\"name\":\"Alpha Widget\",\"price\":328,\"total\":14760}],\"count\":2}";
    try ctx.sendCompressed(.ok, payload, "application/json");
}

test "sendCompressed negotiates gzip from Accept-Encoding and leaves plain requests uncompressed" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/data", compressedJson);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    const expected = "{\"items\":[{\"id\":1,\"name\":\"Alpha Widget\",\"price\":328,\"total\":14760},{\"id\":2,\"name\":\"Alpha Widget\",\"price\":328,\"total\":14760}],\"count\":2}";

    var plain = try client.request(.GET, "/data", "", &.{});
    defer plain.deinit();
    try plain.expectStatus(.ok);
    try t.expect(plain.header("content-encoding") == null);
    try t.expectEqualStrings("accept-encoding", plain.header("vary").?);
    try plain.expectBody(expected);

    var gz = try client.request(.GET, "/data", "", &.{.{ .name = "Accept-Encoding", .value = "gzip" }});
    defer gz.deinit();
    try gz.expectStatus(.ok);
    try t.expectEqualStrings("gzip", gz.header("content-encoding").?);
    try t.expectEqualStrings("accept-encoding", gz.header("vary").?);
    try t.expect(gz.body.len < expected.len);
    var src: std.Io.Reader = .fixed(gz.body);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp: std.compress.flate.Decompress = .init(&src, .gzip, &window);
    const inflated = try decomp.reader.allocRemaining(t.allocator, .limited(4096));
    defer t.allocator.free(inflated);
    try t.expectEqualStrings(expected, inflated);

    var refused = try client.request(.GET, "/data", "", &.{.{ .name = "Accept-Encoding", .value = "gzip;q=0" }});
    defer refused.deinit();
    try t.expect(refused.header("content-encoding") == null);
    try refused.expectBody(expected);

    var pref_gz = try client.request(.GET, "/data", "", &.{.{ .name = "Accept-Encoding", .value = "br;q=0.1, gzip;q=1.0" }});
    defer pref_gz.deinit();
    try t.expectEqualStrings("gzip", pref_gz.header("content-encoding").?);

    var multi = try client.request(.GET, "/data", "", &.{
        .{ .name = "Accept-Encoding", .value = "deflate" },
        .{ .name = "Accept-Encoding", .value = "gzip" },
    });
    defer multi.deinit();
    try t.expectEqualStrings("gzip", multi.header("content-encoding").?);

    // Raw, because `std.http.Client.Response.Head.parse` does not know `br`, which only a
    // `-Dbrotli=system` build sends.
    var wire_buf: [2048]u8 = undefined;
    const br_raw = try exchange(&app, "GET /data HTTP/1.1\r\nHost: t\r\nAccept-Encoding: br\r\n\r\n", &wire_buf);
    try present(br_raw, "HTTP/1.1 200 OK");
    try present(br_raw, "vary: accept-encoding");
    const split = std.mem.findPosLinear(u8, br_raw, 0, "\r\n\r\n") orelse return error.UnexpectedResponse;
    const br_body = br_raw[split + 4 ..];
    if (std.mem.findPosLinear(u8, br_raw[0..split], 0, "content-encoding: br") != null) {
        try t.expect(br_body.len > 0 and br_body.len < expected.len);
    } else {
        try t.expectEqualStrings(expected, br_body);
    }
}

fn bigCompressed(ctx: *b.Context) !void {
    const body: [120 * 1024]u8 = @splat('a');
    try ctx.sendCompressed(.ok, &body, "text/plain");
}

test "sendCompressed falls back cleanly on small scratch and allocates on large scratch" {
    const expected: [120 * 1024]u8 = @splat('a');
    {
        var app = try b.Application.init(t.allocator, .{});
        defer app.deinit();
        try app.get("/big", bigCompressed);
        app.finalize();
        const client = b.testing.Client.init(&app, t.allocator, t.io);
        var res = try client.request(.GET, "/big", "", &.{.{ .name = "Accept-Encoding", .value = "gzip" }});
        defer res.deinit();
        try res.expectStatus(.ok);
        try t.expect(res.header("content-encoding") == null);
        try t.expectEqualStrings("accept-encoding", res.header("vary").?);
        try t.expectEqualSlices(u8, &expected, res.body);
    }
    {
        var app = try b.Application.init(t.allocator, .{ .scratch_bytes = 256 * 1024 });
        defer app.deinit();
        try app.get("/big", bigCompressed);
        app.finalize();
        const client = b.testing.Client.init(&app, t.allocator, t.io);
        var res = try client.request(.GET, "/big", "", &.{.{ .name = "Accept-Encoding", .value = "gzip" }});
        defer res.deinit();
        try res.expectStatus(.ok);
        try t.expectEqualStrings("gzip", res.header("content-encoding").?);
        var src: std.Io.Reader = .fixed(res.body);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var decomp: std.compress.flate.Decompress = .init(&src, .gzip, &window);
        const inflated = try decomp.reader.allocRemaining(t.allocator, .limited(128 * 1024));
        defer t.allocator.free(inflated);
        try t.expectEqualSlices(u8, &expected, inflated);
    }
}

fn noContent(ctx: *b.Context) !void {
    ctx.status = .no_content;
    try ctx.text("ignored");
}

fn notModified(ctx: *b.Context) !void {
    ctx.status = .not_modified;
    try ctx.text("ignored");
}

test "a line end split across the header limit replies 431" {
    const header_bytes = 256;
    var app = try b.Application.init(t.allocator, .{ .header_bytes = header_bytes });
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    var buf: [2048]u8 = undefined;
    const prefix = "GET / HTTP/1.1\r\nHost: t\r\nX: ";
    const padding: [header_bytes - 1 - prefix.len]u8 = @splat('a');
    try present(try exchange(&app, prefix ++ padding ++ "\r\n\r\n  ", &buf), "431 ");
}

test "malformed and smuggling heads reply 400" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    var buf: [2048]u8 = undefined;
    const bad = [_][]const u8{
        "GET /a\nb HTTP/1.1\r\nHost: t\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: t\r\nX-A: 1\nContent-Length: 4\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: t\r\nContent-Length : 4\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: none\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: gzip\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: gzip\r\nContent-Length: 0\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n",
    };
    for (bad) |raw| try present(try exchange(&app, raw, &buf), "400 ");
}

test "204 and 304 replies carry no body" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/204", noContent);
    try app.get("/304", notModified);
    app.finalize();
    var buf: [2048]u8 = undefined;

    const r204 = try exchange(&app, "GET /204 HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(r204, "HTTP/1.1 204 No Content\r\n");
    try t.expect(std.mem.findPosLinear(u8, r204, 0, "content-length:") == null);
    try t.expect(std.mem.endsWith(u8, r204, "\r\n\r\n"));

    const r304 = try exchange(&app, "GET /304 HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(r304, "HTTP/1.1 304 Not Modified\r\n");
    try t.expect(std.mem.endsWith(u8, r304, "\r\n\r\n"));
}

test "a form field decodes into a 128-bit integer" {
    const BigForm = struct { n: i128 };
    const parsed: b.Form = .{ .fields = &.{.{ .key = "n", .value = "123456789012345678901234" }} };
    switch (parsed.decode(BigForm)) {
        .valid => |v| try t.expectEqual(@as(i128, 123456789012345678901234), v.n),
        .invalid => return error.UnexpectedInvalid,
    }
}

fn smallJson(ctx: *b.Context) !void {
    try ctx.json(.{ .hello = "Ada" });
}

fn largeJson(ctx: *b.Context) !void {
    const pad: [3000]u8 = @splat('x');
    try ctx.json(.{ .pad = pad[0..], .ok = true });
}

test "ctx.json sends Content-Length for small payloads and spills large payloads to chunked" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/small", smallJson);
    try app.get("/large", largeJson);
    app.finalize();

    var small_buf: [1024]u8 = undefined;
    const small = try exchange(&app, "GET /small HTTP/1.1\r\nHost: t\r\n\r\n", &small_buf);
    try present(small, "HTTP/1.1 200 OK");
    try present(small, "content-length: 15");
    try present(small, "content-type: application/json");
    try t.expect(std.mem.findPosLinear(u8, small, 0, "transfer-encoding:") == null);
    try t.expect(std.mem.endsWith(u8, small, "\r\n\r\n{\"hello\":\"Ada\"}"));

    var large_buf: [8192]u8 = undefined;
    const large = try exchange(&app, "GET /large HTTP/1.1\r\nHost: t\r\n\r\n", &large_buf);
    try present(large, "HTTP/1.1 200 OK");
    try present(large, "transfer-encoding: chunked");
    try present(large, "content-type: application/json");
    try present(large, ",\"ok\":true}");
    try t.expect(std.mem.endsWith(u8, large, "0\r\n\r\n"));
}

test "deferAfter retries early sleep wakeups until the full delay elapses" {
    const FakeIo = struct {
        now_ns: i96 = 1_000_000_000,
        sleeps: usize = 0,
        fn now(userdata: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            return .{ .nanoseconds = self.now_ns };
        }
        fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.sleeps += 1;
            const req = switch (timeout) {
                .duration => |d| d.raw.nanoseconds,
                .deadline => |d| d.raw.nanoseconds - self.now_ns,
                .none => 0,
            };
            // First sleep wakes 5 ms early (as Windows sleeps can relative to .awake).
            self.now_ns += if (self.sleeps == 1) @max(0, req - 5 * std.time.ns_per_ms) else @max(0, req);
        }
        fn random(_: ?*anyopaque, buf: []u8) void {
            @memset(buf, 0x5a);
        }
        fn randomSecure(_: ?*anyopaque, buf: []u8) std.Io.RandomSecureError!void {
            @memset(buf, 0x5a);
        }
    };
    var fake: FakeIo = .{};
    var vtable = t.io.vtable.*;
    vtable.now = FakeIo.now;
    vtable.sleep = FakeIo.sleep;
    vtable.random = FakeIo.random;
    vtable.randomSecure = FakeIo.randomSecure;
    const io: std.Io = .{ .userdata = &fake, .vtable = &vtable };

    const Routes = struct {
        fn done(ctx: *b.Context, _: void) !void {
            try ctx.text("later");
        }
        fn handler(ctx: *b.Context) !void {
            try ctx.deferAfter(100, {}, done);
        }
    };
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/defer", Routes.handler);
    app.finalize();

    const start = std.Io.Timestamp.now(io, .awake);
    var res = try b.testing.Client.init(&app, t.allocator, io).get("/defer");
    defer res.deinit();
    try res.expectStatus(.ok);
    try res.expectBody("later");
    try t.expect(start.untilNow(io, .awake).nanoseconds >= 100 * std.time.ns_per_ms);
    try t.expectEqual(@as(usize, 2), fake.sleeps);
}
