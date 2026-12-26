const std = @import("std");
const t = std.testing;
const b = @import("bazig");

fn echoTitle(ctx: *b.Context) !void {
    const form = try ctx.form() orelse return;
    const title = form.get("title") orelse return error.MissingTitle;
    try ctx.html(try std.fmt.allocPrint(ctx.allocator(), "{f}", .{b.escape(title)}));
}

fn login(ctx: *b.Context) !void {
    try ctx.setCookie("session=abc; Path=/; HttpOnly");
    try ctx.redirect("/notes");
}

fn escapeRedirect(ctx: *b.Context) !void {
    try ctx.redirect("//evil.example");
}

fn browserApp(app: *b.Application) !void {
    try app.route(.POST, "/", echoTitle);
    try app.get("/login", login);
    try app.get("/away", escapeRedirect);
    try app.route(.POST, "/signup", signup);
    app.finalize();
}

test "browser forms decode UTF-8, reject malformed bodies and redirect locally" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try browserApp(&app);
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    for ([_][2][]const u8{
        .{ "title=Zig+%26+%3Cb%3E%C3%A9", "Zig &amp; &lt;b&gt;é" },
        .{ "title=%2B+b", "+ b" },
        .{ "other=1&title=%22q%22+%27s%27", "&quot;q&quot; &#39;s&#39;" },
        .{ "title=trailing&", "trailing" },
        .{ "&title=leading&&other=1", "leading" },
        .{ "title=first&title=second", "first" },
    }) |case| {
        var valid = try client.postForm("/", case[0]);
        defer valid.deinit();
        try valid.expectStatus(.ok);
        try valid.expectBody(case[1]);
    }
    for ([_][]const u8{ "title=%", "title=%xx", "title=%ff", "title=a%00b", "=x" }) |raw| {
        var invalid = try client.postForm("/", raw);
        defer invalid.deinit();
        try invalid.expectStatus(.bad_request);
    }
    var json = try client.postJson("/", "{}");
    defer json.deinit();
    try json.expectStatus(.unsupported_media_type);
    try t.expectEqualStrings("nosniff", json.header("x-content-type-options").?);
    var redirect = try client.get("/login");
    defer redirect.deinit();
    try redirect.expectStatus(.see_other);
    try t.expectEqualStrings("/notes", redirect.header("Location").?);
    try t.expectEqualStrings("session=abc; Path=/; HttpOnly", redirect.header("set-cookie").?);
    var away = try client.get("/away");
    defer away.deinit();
    try away.expectStatus(.internal_server_error);
    try t.expect(away.header("Location") == null);
}

test "HTML replies forbid caching, sniffing and framing" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try browserApp(&app);
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    var page = try client.postForm("/", "title=hi");
    defer page.deinit();
    try t.expectEqualStrings("text/html; charset=utf-8", page.header("content-type").?);
    try t.expectEqualStrings("no-store", page.header("cache-control").?);
    try t.expectEqualStrings("nosniff", page.header("x-content-type-options").?);
    try t.expectEqualStrings("DENY", page.header("x-frame-options").?);
}

test "escape formats HTML text and attributes" {
    var buffer: [128]u8 = undefined;
    const out = try std.fmt.bufPrint(&buffer, "<a title=\"{f}\">{f}</a>", .{ b.escape("\"x\" & 'y'"), b.escape("<script>") });
    try t.expectEqualStrings("<a title=\"&quot;x&quot; &amp; &#39;y&#39;\">&lt;script&gt;</a>", out);
}

test "forms iterate repeated fields and report TooManyFields past the limit" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const form = try b.forms.parse(arena.allocator(), "species=cat&other=1&species=dog&species=bird&");
    try t.expectEqualStrings("cat", form.get("species").?);
    var values = form.all("species");
    try t.expectEqualStrings("cat", values.next().?);
    try t.expectEqualStrings("dog", values.next().?);
    try t.expectEqualStrings("bird", values.next().?);
    try t.expect(values.next() == null);

    var many: std.Io.Writer.Allocating = .init(t.allocator);
    defer many.deinit();
    for (0..b.forms.max_fields + 1) |i| {
        if (i != 0) try many.writer.writeByte('&');
        try many.writer.print("k{d}=v", .{i});
    }
    try t.expectError(error.TooManyFields, b.forms.parse(arena.allocator(), many.written()));
}

const Signup = struct {
    name: []const u8,
    age: u8 = 18,
    terms: bool,
    pub const rules = .{
        .name = .{ .required = true, .min = 3, .max = 20, .custom = notReserved },
        .age = .{ .min = 16 },
    };

    fn notReserved(name: []const u8) ?[]const u8 {
        return if (std.ascii.eqlIgnoreCase(name, "admin")) "reserved" else null;
    }
};

fn signup(ctx: *b.Context) !void {
    const form = try ctx.form() orelse return;
    switch (form.decode(Signup)) {
        .invalid => |problem| {
            ctx.status = .unprocessable_entity;
            try ctx.json(problem);
        },
        .valid => |value| try ctx.json(value),
    }
}

test "typed form decoding applies validation rules" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try browserApp(&app);
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    for ([_][2][]const u8{
        .{ "name=Ada+L&terms=on&_csrf=ignored", "{\"name\":\"Ada L\",\"age\":18,\"terms\":true}" },
        .{ "name=Ada&age=30", "{\"name\":\"Ada\",\"age\":30,\"terms\":false}" },
        .{ "name=Ada&age=", "{\"name\":\"Ada\",\"age\":18,\"terms\":false}" },
    }) |case| {
        var res = try client.postForm("/signup", case[0]);
        defer res.deinit();
        try res.expectStatus(.ok);
        try res.expectBody(case[1]);
    }
    for ([_][3][]const u8{
        .{ "age=30", "name", "required" },
        .{ "name=%20%20", "name", "required" },
        .{ "name=Al", "name", "min" },
        .{ "name=admin", "name", "reserved" },
        .{ "name=Ada&age=x", "age", "type" },
        .{ "name=Ada&age=300", "age", "type" },
        .{ "name=Ada&age=12", "age", "min" },
    }) |case| {
        var res = try client.postForm("/signup", case[0]);
        defer res.deinit();
        try res.expectStatus(.unprocessable_entity);
        var buf: [128]u8 = undefined;
        try res.expectBody(try std.fmt.bufPrint(&buf, "{{\"field\":\"{s}\",\"code\":\"{s}\"}}", .{ case[1], case[2] }));
    }
}

const Counter = struct {
    hits: std.atomic.Value(u32) = .init(0),
};

fn countHit(ctx: *b.Context) !void {
    const counter = try ctx.service(Counter);
    try ctx.json(.{ .hits = counter.hits.fetchAdd(1, .monotonic) + 1 });
}

fn askForOtherType(ctx: *b.Context) !void {
    _ = try ctx.service(u64);
    try ctx.text("unreachable");
}

test "handlers reach the provided service and reject other types" {
    var counter: Counter = .{};
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&counter);
    try t.expectError(error.ServiceAlreadyProvided, app.provide(&counter));
    try app.get("/hit", countHit);
    try app.get("/other", askForOtherType);
    app.finalize();
    try t.expectError(error.Frozen, app.provide(&counter));
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    for ([_][]const u8{ "{\"hits\":1}", "{\"hits\":2}" }) |expected| {
        var res = try client.get("/hit");
        defer res.deinit();
        try res.expectBody(expected);
    }
    var other = try client.get("/other");
    defer other.deinit();
    try other.expectStatus(.internal_server_error);
    try t.expectEqual(2, counter.hits.load(.monotonic));

    var bare = try b.Application.init(t.allocator, .{ .diagnostics = true });
    defer bare.deinit();
    try bare.get("/hit", countHit);
    bare.finalize();
    var missing = try b.testing.Client.init(&bare, t.allocator, t.io).get("/hit");
    defer missing.deinit();
    try missing.expectStatus(.internal_server_error);
    try t.expect(std.mem.find(u8, missing.body, "MissingService") != null);
}

fn streamedPage(ctx: *b.Context) !void {
    try ctx.setCookie("seen=1; Path=/");
    ctx.status = .accepted;
    var buffer: [64]u8 = undefined;
    var page = try ctx.beginHtml(&buffer);
    for (0..100) |n| try page.writer.print("<p>{d}</p>", .{n});
    try page.end();
}

test "streamed HTML pages keep page headers and bounded memory" {
    var app = try b.Application.init(t.allocator, .{ .scratch_bytes = 64 });
    defer app.deinit();
    try app.get("/page", streamedPage);
    app.finalize();
    var res = try b.testing.Client.init(&app, t.allocator, t.io).get("/page");
    defer res.deinit();
    try res.expectStatus(.accepted);
    try t.expectEqualStrings("chunked", res.header("transfer-encoding").?);
    try t.expectEqualStrings("nosniff", res.header("x-content-type-options").?);
    try t.expectEqualStrings("seen=1; Path=/", res.header("set-cookie").?);
    try t.expect(std.mem.startsWith(u8, res.body, "<p>0</p><p>1</p>"));
    try t.expect(std.mem.endsWith(u8, res.body, "<p>99</p>"));
}

fn search(ctx: *b.Context) !void {
    const query = try ctx.queryParams() orelse return;
    try ctx.text(try std.fmt.allocPrint(ctx.allocator(), "{s}|{s}", .{ query.get("q") orelse "-", query.get("page") orelse "-" }));
}

test "query parameters are decoded and malformed ones rejected" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/search", search);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    for ([_][2][]const u8{
        .{ "/search?q=caf%C3%A9+au+lait&page=2", "café au lait|2" },
        .{ "/search", "-|-" },
        .{ "/search?", "-|-" },
    }) |case| {
        var res = try client.get(case[0]);
        defer res.deinit();
        try res.expectStatus(.ok);
        try res.expectBody(case[1]);
    }
    var bad = try client.get("/search?q=%zz");
    defer bad.deinit();
    try bad.expectStatus(.bad_request);
}

const Files = struct {
    dir: std.Io.Dir,

    fn show(ctx: *b.Context) !void {
        const files = try ctx.service(Files);
        if (try ctx.sendFile(files.dir, ctx.param("name").?, "text/plain; charset=utf-8", "public, max-age=60")) return;
        ctx.status = .not_found;
        try ctx.text("missing");
    }
};

test "files stream with a length and caching headers" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "hello file" });
    var files: Files = .{ .dir = tmp.dir };
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&files);
    try app.get("/files/:name", Files.show);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    var found = try client.get("/files/a.txt");
    defer found.deinit();
    try found.expectStatus(.ok);
    try found.expectBody("hello file");
    try t.expectEqualStrings("10", found.header("content-length").?);
    try t.expectEqualStrings("public, max-age=60", found.header("cache-control").?);
    try t.expectEqualStrings("nosniff", found.header("x-content-type-options").?);
    try t.expectEqualStrings("text/plain; charset=utf-8", found.header("content-type").?);
    var head = try client.request(.HEAD, "/files/a.txt", "", &.{});
    defer head.deinit();
    try head.expectStatus(.ok);
    try head.expectBody("");
    var missing = try client.get("/files/none.txt");
    defer missing.deinit();
    try missing.expectStatus(.not_found);
}

fn raiseTerm(io: std.Io) void {
    io.sleep(.fromMilliseconds(50), .awake) catch return;
    std.posix.kill(std.os.linux.getpid(), .TERM) catch {};
}

test "shutdown waits for SIGTERM on Linux" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    // The build runner stops a test that timed out with SIGTERM and would wait forever otherwise.
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(.TERM, null, &previous);
    defer std.posix.sigaction(.TERM, &previous, null);
    var raiser = try t.io.concurrent(raiseTerm, .{t.io});
    defer raiser.cancel(t.io);
    try b.shutdown.wait(t.io, .{ .stdin = false });
}
