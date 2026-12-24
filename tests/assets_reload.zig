const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const assets = @import("bazig_assets");

test "DevReload registers endpoints in development and stays completely disabled in production" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("BAZIG_DEV_RELOAD", "1");
    try env.put("BAZIG_DEV_TOKEN", "gen-42");

    const prod_reload = assets.DevReload.fromEnv(.{ .development = false }, &env);
    try t.expect(!prod_reload.enabled);
    var script_buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&script_buf);
    try prod_reload.script(&out);
    try t.expectEqualStrings("", out.buffered());

    var prod_app = try bazig.Application.init(t.allocator, .{ .development = false });
    defer prod_app.deinit();
    try t.expect(!try (assets.DevReload{ .enabled = true, .token = "gen-42" }).register(&prod_app));
    prod_app.finalize();
    const prod_client = bazig.testing.Client.init(&prod_app, t.allocator, t.io);
    var prod_res = try prod_client.get(assets.DevReload.endpoint);
    defer prod_res.deinit();
    try prod_res.expectStatus(.not_found);
    var prod_js = try prod_client.get(assets.DevReload.script_path);
    defer prod_js.deinit();
    try prod_js.expectStatus(.not_found);

    const dev_reload = assets.DevReload.fromEnv(.{ .development = true }, &env);
    try t.expect(dev_reload.enabled);
    out = .fixed(&script_buf);
    try dev_reload.script(&out);
    try t.expectEqualStrings("<script defer src=\"/__bazig/reload.js\"></script>", out.buffered());

    var dev_app = try bazig.Application.init(t.allocator, .{ .development = true });
    defer dev_app.deinit();
    try t.expect(try dev_reload.register(&dev_app));
    dev_app.finalize();
    const dev_client = bazig.testing.Client.init(&dev_app, t.allocator, t.io);

    var tok = try dev_client.get(assets.DevReload.endpoint);
    defer tok.deinit();
    try tok.expectStatus(.ok);
    try tok.expectBody("gen-42");
    try t.expectEqualStrings("no-store", tok.header("cache-control").?);

    var js = try dev_client.get(assets.DevReload.script_path);
    defer js.deinit();
    try js.expectStatus(.ok);
    try t.expectEqualStrings("text/javascript; charset=utf-8", js.header("content-type").?);
    try t.expectEqualStrings("no-store", js.header("cache-control").?);
    try t.expect(std.mem.find(u8, js.body, "/__bazig/reload") != null);
    try t.expect(std.mem.find(u8, js.body, "location.reload()") != null);

    var bad_app = try bazig.Application.init(t.allocator, .{ .development = true });
    defer bad_app.deinit();
    try t.expectError(error.InvalidToken, (assets.DevReload{ .enabled = true, .token = "bad\r\ntoken" }).register(&bad_app));

    var auto1 = try bazig.Application.init(t.allocator, .{ .development = true });
    defer auto1.deinit();
    try t.expect(try (assets.DevReload{ .enabled = true }).register(&auto1));
    auto1.finalize();
    var r1 = try bazig.testing.Client.init(&auto1, t.allocator, t.io).get(assets.DevReload.endpoint);
    defer r1.deinit();

    var auto2 = try bazig.Application.init(t.allocator, .{ .development = true });
    defer auto2.deinit();
    try t.expect(try (assets.DevReload{ .enabled = true }).register(&auto2));
    auto2.finalize();
    var r2 = try bazig.testing.Client.init(&auto2, t.allocator, t.io).get(assets.DevReload.endpoint);
    defer r2.deinit();
    try t.expect(!std.mem.eql(u8, r1.body, r2.body));
}
