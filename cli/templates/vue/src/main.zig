const std = @import("std");
const bazig = @import("bazig");
const vue = @import("app.zig");

pub fn main(init: std.process.Init) !void {
    var config = try bazig.Config.load(init);
    config.access_log = bazig.RequestLog.stderr;
    config.reuse_address = @import("builtin").os.tag == .linux and
        std.mem.eql(u8, init.environ_map.get("BAZIG_DEV_RELOAD") orelse "", "1");
    var app = try bazig.Application.init(init.gpa, config);
    defer app.deinit();

    var state = try vue.State.init(
        init.gpa,
        init.io,
        config,
        init.environ_map.get("BAZIG_VITE_URL"),
        init.environ_map.get("BAZIG_ASSET_VERSION"),
        true,
    );
    defer state.deinit();
    try vue.register(&app, &state);
    app.finalize();

    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "routes")) {
        try app.writeRoutes(&out.interface);
        return out.interface.flush();
    }

    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    try out.interface.print("http://{f}\n", .{server.address()});
    try out.interface.flush();
    var input_buf: [64]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &input_buf);
    _ = input.interface.takeByte() catch |err| switch (err) {
        error.EndOfStream => return,
        else => return err,
    };
}

test "Inertia starter serves first load, partial reloads, flash, validation errors and version conflict" {
    const t = std.testing;
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();

    var state = try vue.State.init(t.allocator, t.io, .{ .development = true }, "http://127.0.0.1:5173", "v1", false);
    defer state.deinit();
    try vue.register(&app, &state);
    app.finalize();

    const client = bazig.testing.Client.init(&app, t.allocator, t.io);
    const json_ct: std.http.Header = .{ .name = "Content-Type", .value = "application/json" };

    // First load renders HTML with Vite dev entry tags and escaped data-page
    {
        var first = try client.get("/");
        defer first.deinit();
        try first.expectStatus(.ok);
        try t.expectEqualStrings("X-Inertia", first.header("vary").?);
        try t.expect(std.mem.indexOf(u8, first.body, "http://127.0.0.1:5173/@vite/client") != null);
        try t.expect(std.mem.indexOf(u8, first.body, "<script data-page=\"app\" type=\"application/json\">") != null);
        try t.expect(std.mem.indexOf(u8, first.body, "\"component\":\"Home\"") != null);
    }

    {
        var visit = try client.request(.GET, "/tasks", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "v1" },
        });
        defer visit.deinit();
        try visit.expectStatus(.ok);
        try t.expectEqualStrings("true", visit.header("x-inertia").?);
        try t.expect(std.mem.indexOf(u8, visit.body, "\"component\":\"Tasks\"") != null);
        try t.expect(std.mem.indexOf(u8, visit.body, "\"tasks\":[") != null);
    }

    {
        var partial = try client.request(.GET, "/tasks", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "v1" },
            .{ .name = "X-Inertia-Partial-Component", .value = "Tasks" },
            .{ .name = "X-Inertia-Partial-Data", .value = "open_count,reload_seq" },
        });
        defer partial.deinit();
        try partial.expectStatus(.ok);
        try t.expect(std.mem.indexOf(u8, partial.body, "\"tasks\"") == null);
        try t.expect(std.mem.indexOf(u8, partial.body, "\"reload_seq\":2") != null);
    }

    {
        var bad = try client.request(.POST, "/tasks", "{\"title\":\"ab\"}", &.{
            json_ct,
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "Accept-Language", .value = "fr" },
        });
        defer bad.deinit();
        try bad.expectStatus(.see_other);
        const set_cookie = bad.header("set-cookie").?;
        const pair = set_cookie[0 .. std.mem.indexOfScalar(u8, set_cookie, ';') orelse set_cookie.len];

        var after = try client.request(.GET, "/tasks", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "v1" },
            .{ .name = "Cookie", .value = pair },
            .{ .name = "Accept-Language", .value = "fr" },
        });
        defer after.deinit();
        try after.expectStatus(.ok);
        try t.expect(std.mem.indexOf(u8, after.body, "Le champ Titre doit contenir au moins 3 octets.") != null);
    }

    {
        var stale = try client.request(.GET, "/settings", "", &.{
            .{ .name = "X-Inertia", .value = "true" },
            .{ .name = "X-Inertia-Version", .value = "old-version" },
        });
        defer stale.deinit();
        try stale.expectStatus(.conflict);
        try t.expectEqualStrings("/settings", stale.header("x-inertia-location").?);
    }
}
