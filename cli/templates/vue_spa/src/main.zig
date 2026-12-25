const std = @import("std");
const bazig = @import("bazig");
const spa = @import("app.zig");

pub fn main(init: std.process.Init) !void {
    var config = try bazig.Config.load(init);
    config.access_log = bazig.RequestLog.stderr;
    config.reuse_address = @import("builtin").os.tag == .linux and
        std.mem.eql(u8, init.environ_map.get("BAZIG_DEV_RELOAD") orelse "", "1");
    var app = try bazig.Application.init(init.gpa, config);
    defer app.deinit();

    var state = try spa.State.init(init.gpa, init.io, true);
    defer state.deinit();
    try spa.register(&app, &state);
    app.finalize();

    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "routes")) {
        try app.writeRoutes(&out.interface);
        return out.interface.flush();
    }
    if (args.len > 1) return error.InvalidCommand;

    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    try out.interface.print("http://{f}\n", .{server.address()});
    try out.interface.flush();
    // Service managers and containers start the app with standard input closed.
    try bazig.shutdown.wait(init.io, .{ .stdin = config.development });
}

test "typed API contracts, localized Problem Details and production SPA mount" {
    const t = std.testing;
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();

    var state = try spa.State.init(t.allocator, t.io, false);
    defer state.deinit();
    try spa.register(&app, &state);
    app.finalize();

    const client = bazig.testing.Client.init(&app, t.allocator, t.io);
    const json_ct: std.http.Header = .{ .name = "Content-Type", .value = "application/json" };

    {
        var info = try client.get("/api/info");
        defer info.deinit();
        try info.expectStatus(.ok);
        try t.expect(std.mem.indexOf(u8, info.body, "\"default_locale\":\"en\"") != null);

        var list = try client.get("/api/tasks");
        defer list.deinit();
        try list.expectStatus(.ok);
        try t.expect(std.mem.indexOf(u8, list.body, "Review typed API contracts") != null);
    }

    {
        var en = try client.request(.POST, "/api/tasks", "{\"title\":\"Hi\"}", &.{
            json_ct,
            .{ .name = "Accept-Language", .value = "en" },
        });
        defer en.deinit();
        try en.expectStatus(.unprocessable_entity);
        try t.expectEqualStrings("application/problem+json", en.header("content-type").?);
        try t.expect(std.mem.indexOf(u8, en.body, "Title must be at least 3 bytes long.") != null);

        var fr = try client.request(.POST, "/api/tasks", "{\"title\":\"\"}", &.{
            json_ct,
            .{ .name = "Accept-Language", .value = "fr" },
        });
        defer fr.deinit();
        try fr.expectStatus(.unprocessable_entity);
        try t.expect(std.mem.indexOf(u8, fr.body, "Le champ Titre est obligatoire.") != null);
    }

    {
        var created = try client.request(.POST, "/api/tasks", "{\"title\":\"Ship Vue SPA\",\"details\":\"Check both presets\"}", &.{json_ct});
        defer created.deinit();
        try created.expectStatus(.created);
        try t.expect(std.mem.indexOf(u8, created.body, "\"id\":3") != null);

        var toggled = try client.request(.PATCH, "/api/tasks/3", "", &.{});
        defer toggled.deinit();
        try toggled.expectStatus(.ok);
        try t.expect(std.mem.indexOf(u8, toggled.body, "\"done\":true") != null);

        var deleted = try client.request(.DELETE, "/api/tasks/3", "", &.{});
        defer deleted.deinit();
        try deleted.expectStatus(.no_content);

        var missing = try client.request(.DELETE, "/api/tasks/999", "", &.{.{ .name = "Accept-Language", .value = "fr" }});
        defer missing.deinit();
        try missing.expectStatus(.not_found);
        try t.expect(std.mem.indexOf(u8, missing.body, "introuvable") != null);
    }
}

test "production SPA assets serve index.html and manifest chunks" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(t.io, "public/build/.vite");
    try tmp.dir.createDirPath(t.io, "public/build/assets");
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "public/build/index.html",
        .data = "<!doctype html><html><body><script type=\"module\" src=\"/build/assets/app-1234.js\"></script></body></html>",
    });
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "public/build/assets/app-1234.js",
        .data = "console.log('spa');",
    });
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "public/build/.vite/manifest.json",
        .data = "{\"index.html\":{\"file\":\"assets/app-1234.js\",\"isEntry\":true}}",
    });

    var app = try bazig.Application.init(t.allocator, .{ .development = false });
    defer app.deinit();
    var state: spa.State = .{
        .store = try spa.Store.init(t.allocator),
        .spa = try spa.SpaAssets.open(t.allocator, t.io, tmp.dir, "public/build"),
    };
    defer state.deinit();
    try t.expect(state.spa != null);
    try spa.register(&app, &state);
    app.finalize();

    const client = bazig.testing.Client.init(&app, t.allocator, t.io);
    for ([_][]const u8{ "/", "/tasks", "/a/page/only/vue/knows" }) |path| {
        var shell = try client.request(.GET, path, "", &.{.{ .name = "Accept", .value = "text/html,*/*;q=0.8" }});
        defer shell.deinit();
        try shell.expectStatus(.ok);
        try t.expect(std.mem.indexOf(u8, shell.body, "/build/assets/app-1234.js") != null);
    }
    var unknown = try client.get("/api/none");
    defer unknown.deinit();
    try unknown.expectStatus(.not_found);
    try t.expectEqualStrings("application/problem+json", unknown.header("content-type").?);

    var asset = try client.get("/build/assets/app-1234.js");
    defer asset.deinit();
    try asset.expectStatus(.ok);
    try asset.expectBody("console.log('spa');");
    try t.expectEqualStrings("nosniff", asset.header("x-content-type-options").?);
}
