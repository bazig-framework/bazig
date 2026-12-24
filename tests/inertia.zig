const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const inertia = @import("bazig_inertia");

const Shared = struct {
    app_name: []const u8,
    locale: []const u8,
    flash: inertia.Flash = .{},
};

const Item = struct {
    id: u32,
    title: []const u8,
};

const TasksProps = struct {
    heading: []const u8,
    items: []const Item,
    stats: u32,
};

const State = struct {
    version: []const u8 = "v1",
    flash: inertia.FlashStore,
    stats_calls: u32 = 0,
    max_page_bytes: usize = 2 * 1024 * 1024,

    fn adapter(self: *const State) inertia.Adapter {
        return .{
            .version = self.version,
            .root = renderRoot,
            .max_page_bytes = self.max_page_bytes,
        };
    }
};

fn renderRoot(_: *bazig.Context, out: *std.Io.Writer, page_json: []const u8) !void {
    try out.writeAll("<!doctype html><html><body>");
    try inertia.writeRootElement(out, "app", page_json);
    try out.writeAll("</body></html>");
}

fn tasksIndex(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const consumed = try state.flash.take(ctx);
    const wants_stats = inertia.wants(ctx, "Tasks/Index", "stats");
    if (wants_stats) state.stats_calls += 1;

    const items = [_]Item{
        .{ .id = 1, .title = "A <script> & \"quote\"" },
    };
    const props: TasksProps = .{
        .heading = "Tasks",
        .items = &items,
        .stats = state.stats_calls,
    };
    const shared: Shared = .{
        .app_name = "Bazig",
        .locale = "en",
        .flash = consumed.flash,
    };
    try state.adapter().render(ctx, "Tasks/Index", props, .{
        .shared = shared,
        .errors = consumed.errors,
    });
}

fn tasksCreate(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    if (std.mem.eql(u8, ctx.body, "invalid")) {
        try state.flash.putErrors(ctx, &.{
            .{ .field = "title", .message = "Title is required." },
        });
        return ctx.redirect("/tasks");
    }
    try state.flash.putFlash(ctx, .{ .success = "Task saved." });
    return ctx.redirect("/tasks");
}

fn externalLink(ctx: *bazig.Context) !void {
    try inertia.location(ctx, "https://example.test/docs");
}

fn buildApp(allocator: std.mem.Allocator, state: *State) !bazig.Application {
    var app = try bazig.Application.init(allocator, .{});
    errdefer app.deinit();
    try app.provide(state);
    try app.get("/tasks", tasksIndex);
    try app.route(.POST, "/tasks", tasksCreate);
    try app.get("/external", externalLink);
    app.finalize();
    return app;
}

test "first load renders escaped HTML shell and subsequent visit returns Inertia JSON" {
    var state: State = .{ .flash = inertia.FlashStore.init(t.allocator) };
    defer state.flash.deinit();
    var app = try buildApp(t.allocator, &state);
    defer app.deinit();
    const client = bazig.testing.Client.init(&app, t.allocator, t.io);

    // 1. Initial browser visit (no X-Inertia header) -> HTML with escaped data-page
    {
        var res = try client.get("/tasks?filter=open");
        defer res.deinit();
        try res.expectStatus(.ok);
        try t.expectEqualStrings("text/html; charset=utf-8", res.header("content-type").?);
        try t.expectEqualStrings("X-Inertia", res.header("vary").?);
        try t.expect(res.header("x-inertia") == null);
        try t.expect(std.mem.indexOf(u8, res.body, "<!doctype html>") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "<script data-page=\"app\" type=\"application/json\">") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "<div id=\"app\"></div>") != null);
        // Script tag and ampersand inside props must be JSON-escaped inside the script element
        try t.expect(std.mem.indexOf(u8, res.body, "<script>") == null);
        try t.expect(std.mem.indexOf(u8, res.body, "\\u003cscript\\u003e") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "/tasks?filter=open") != null);
    }

    {
        var res = try client.request(.GET, "/tasks?filter=open", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "v1" },
        });
        defer res.deinit();
        try res.expectStatus(.ok);
        try t.expectEqualStrings("application/json", res.header("content-type").?);
        try t.expectEqualStrings("true", res.header("x-inertia").?);
        try t.expectEqualStrings("X-Inertia", res.header("vary").?);
        try t.expect(std.mem.indexOf(u8, res.body, "\"component\":\"Tasks/Index\"") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"url\":\"/tasks?filter=open\"") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"version\":\"v1\"") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"app_name\":\"Bazig\"") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"errors\":{}") != null);
    }
}

test "partial reloads honor X-Inertia-Partial-Data and X-Inertia-Partial-Except" {
    var state: State = .{ .flash = inertia.FlashStore.init(t.allocator) };
    defer state.flash.deinit();
    var app = try buildApp(t.allocator, &state);
    defer app.deinit();
    const client = bazig.testing.Client.init(&app, t.allocator, t.io);

    {
        var res = try client.request(.GET, "/tasks", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "v1" },
            .{ .name = "X-Inertia-Partial-Component", .value = "Tasks/Index" },
            .{ .name = "X-Inertia-Partial-Data", .value = "items" },
        });
        defer res.deinit();
        try res.expectStatus(.ok);
        try t.expectEqual(@as(u32, 0), state.stats_calls);
        try t.expect(std.mem.indexOf(u8, res.body, "\"items\":[") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"heading\"") == null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"stats\"") == null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"errors\":{}") != null);
    }

    {
        var res = try client.request(.GET, "/tasks", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "v1" },
            .{ .name = "X-Inertia-Partial-Component", .value = "Tasks/Index" },
            .{ .name = "X-Inertia-Partial-Except", .value = "items,app_name" },
        });
        defer res.deinit();
        try res.expectStatus(.ok);
        try t.expectEqual(@as(u32, 1), state.stats_calls);
        try t.expect(std.mem.indexOf(u8, res.body, "\"items\"") == null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"app_name\"") == null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"heading\":\"Tasks\"") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"stats\":1") != null);
    }

    {
        var res = try client.request(.GET, "/tasks", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "v1" },
            .{ .name = "X-Inertia-Partial-Component", .value = "Other/Page" },
            .{ .name = "X-Inertia-Partial-Data", .value = "items" },
        });
        defer res.deinit();
        try res.expectStatus(.ok);
        try t.expect(std.mem.indexOf(u8, res.body, "\"heading\":\"Tasks\"") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"items\":[") != null);
    }
}

test "redirects preserve one-time flash and validation errors including scoped error bags" {
    var state: State = .{ .flash = inertia.FlashStore.init(t.allocator) };
    defer state.flash.deinit();
    var app = try buildApp(t.allocator, &state);
    defer app.deinit();
    const client = bazig.testing.Client.init(&app, t.allocator, t.io);

    {
        var post = try client.request(.POST, "/tasks", "invalid", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Error-Bag", .value = "createTask" },
        });
        defer post.deinit();
        try post.expectStatus(.see_other);
        try t.expectEqualStrings("/tasks", post.header("location").?);
        const cookie_header = post.header("set-cookie").?;
        const cookie_pair = cookie_header[0 .. std.mem.indexOfScalar(u8, cookie_header, ';') orelse cookie_header.len];

        var follow = try client.request(.GET, "/tasks", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "v1" },
            .{ .name = "Cookie", .value = cookie_pair },
        });
        defer follow.deinit();
        try follow.expectStatus(.ok);
        try t.expect(std.mem.indexOf(u8, follow.body, "\"errors\":{\"createTask\":{\"title\":\"Title is required.\"}}") != null);

        var second = try client.request(.GET, "/tasks", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "v1" },
            .{ .name = "Cookie", .value = cookie_pair },
        });
        defer second.deinit();
        try t.expect(std.mem.indexOf(u8, second.body, "\"errors\":{}") != null);
    }

    {
        var post = try client.request(.POST, "/tasks", "valid", &.{
            .{ .name = "X-Inertia", .value = "true" },
        });
        defer post.deinit();
        try post.expectStatus(.see_other);
        const cookie_header = post.header("set-cookie").?;
        const cookie_pair = cookie_header[0 .. std.mem.indexOfScalar(u8, cookie_header, ';') orelse cookie_header.len];

        var follow = try client.request(.GET, "/tasks", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "v1" },
            .{ .name = "Cookie", .value = cookie_pair },
        });
        defer follow.deinit();
        try t.expect(std.mem.indexOf(u8, follow.body, "\"success\":\"Task saved.\"") != null);

        var again = try client.request(.GET, "/tasks", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "v1" },
            .{ .name = "Cookie", .value = cookie_pair },
        });
        defer again.deinit();
        try t.expect(std.mem.indexOf(u8, again.body, "\"success\":null") != null);
    }
}

test "asset version mismatch and external location return 409 with X-Inertia-Location" {
    var state: State = .{ .version = "v2", .flash = inertia.FlashStore.init(t.allocator) };
    defer state.flash.deinit();
    var app = try buildApp(t.allocator, &state);
    defer app.deinit();
    const client = bazig.testing.Client.init(&app, t.allocator, t.io);

    var stale = try client.request(.GET, "/tasks?page=2", "", &.{
        .{ .name = "X-Inertia", .value = "true" },
        .{ .name = "X-Inertia-Version", .value = "v1" },
    });
    defer stale.deinit();
    try stale.expectStatus(.conflict);
    try t.expectEqualStrings("/tasks?page=2", stale.header("x-inertia-location").?);
    try t.expectEqualStrings("X-Inertia", stale.header("vary").?);

    var ext_inertia = try client.request(.GET, "/external", "", &.{
        .{ .name = "X-Inertia", .value = "true" },
    });
    defer ext_inertia.deinit();
    try ext_inertia.expectStatus(.conflict);
    try t.expectEqualStrings("https://example.test/docs", ext_inertia.header("x-inertia-location").?);

    var ext_plain = try client.get("/external");
    defer ext_plain.deinit();
    try ext_plain.expectStatus(.see_other);
    try t.expectEqualStrings("https://example.test/docs", ext_plain.header("location").?);
}

test "bounded page size rejects oversized payloads and assetVersion is deterministic" {
    var v1: [16]u8 = undefined;
    var v2: [16]u8 = undefined;
    try t.expectEqualStrings(inertia.assetVersion("manifest-a", &v1), inertia.assetVersion("manifest-a", &v2));
    try t.expect(!std.mem.eql(u8, inertia.assetVersion("manifest-a", &v1), inertia.assetVersion("manifest-b", &v2)));

    var state: State = .{
        .flash = inertia.FlashStore.init(t.allocator),
        .max_page_bytes = 32,
    };
    defer state.flash.deinit();
    var app = try buildApp(t.allocator, &state);
    defer app.deinit();
    const client = bazig.testing.Client.init(&app, t.allocator, t.io);

    var res = try client.request(.GET, "/tasks", "", &.{
        .{ .name = "X-Inertia", .value = "true" },
        .{ .name = "X-Inertia-Version", .value = "v1" },
    });
    defer res.deinit();
    try res.expectStatus(.internal_server_error);
}

test "FlashStore cleans up on allocation failure and location rejects control bytes" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var state: State = .{ .flash = inertia.FlashStore.init(allocator) };
            defer state.flash.deinit();
            var app = try buildApp(t.allocator, &state);
            defer app.deinit();
            const client = bazig.testing.Client.init(&app, t.allocator, t.io);
            var post = try client.request(.POST, "/tasks", "invalid", &.{
                .{ .name = "X-Inertia", .value = "true" },
                .{ .name = "X-Inertia-Error-Bag", .value = "bag" },
            });
            defer post.deinit();
            if (post.status == .service_unavailable or post.status == .internal_server_error) return error.OutOfMemory;
            if (post.status == .see_other) {
                const cookie_header = post.header("set-cookie").?;
                const cookie_pair = cookie_header[0 .. std.mem.indexOfScalar(u8, cookie_header, ';') orelse cookie_header.len];
                var follow = try client.request(.GET, "/tasks", "", &.{
                    .{ .name = "X-Inertia", .value = "true" },
                    .{ .name = "X-Inertia-Version", .value = "v1" },
                    .{ .name = "Cookie", .value = cookie_pair },
                });
                defer follow.deinit();
            }
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Case.run, .{});

    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/bad-loc", struct {
        fn handle(ctx: *bazig.Context) !void {
            try t.expectError(error.InvalidLocation, inertia.location(ctx, "https://bad\r\nX-Inject: 1"));
            try ctx.text("ok");
        }
    }.handle);
    app.finalize();
    var res = try bazig.testing.Client.init(&app, t.allocator, t.io).get("/bad-loc");
    defer res.deinit();
    try res.expectBody("ok");
}
