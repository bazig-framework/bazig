const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const assets = @import("bazig_assets");

const vite_manifest_json =
    \\{
    \\  "resources/js/app.ts": {
    \\    "file": "assets/app-D123abcd.js",
    \\    "name": "app",
    \\    "src": "resources/js/app.ts",
    \\    "isEntry": true,
    \\    "imports": ["_shared-B456efgh.js"],
    \\    "dynamicImports": ["resources/js/lazy.ts"],
    \\    "css": ["assets/app-C789ijkl.css"],
    \\    "assets": ["assets/logo-E012mnop.svg"]
    \\  },
    \\  "_shared-B456efgh.js": {
    \\    "file": "assets/shared-B456efgh.js",
    \\    "name": "shared",
    \\    "imports": ["_cycle-1111aaaa.js"],
    \\    "css": ["assets/shared-F345qrst.css", "assets/app-C789ijkl.css"]
    \\  },
    \\  "_cycle-1111aaaa.js": {
    \\    "file": "assets/cycle-1111aaaa.js",
    \\    "imports": ["_shared-B456efgh.js"]
    \\  },
    \\  "resources/css/theme.css": {
    \\    "file": "assets/theme-9999zzzz.css",
    \\    "src": "resources/css/theme.css",
    \\    "isEntry": true
    \\  }
    \\}
;

test "ViteManifest parses entries, transitive CSS, cyclic imports and cleans up on OOM" {
    const check = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const copy = try gpa.dupe(u8, vite_manifest_json);
            defer gpa.free(copy);
            var manifest = try assets.ViteManifest.parse(gpa, copy);
            defer manifest.deinit();
            @memset(copy, 'x');

            const app = try manifest.chunk("resources/js/app.ts");
            try t.expectEqualStrings("assets/app-D123abcd.js", app.file);
            try t.expect(app.is_entry);
            try t.expectEqual(@as(usize, 1), app.css.len);
            try t.expectEqual(@as(usize, 1), app.imports.len);
            try t.expectEqual(@as(usize, 1), app.assets.len);
            try t.expectError(error.MissingAsset, manifest.chunk("resources/js/missing.ts"));
        }
    }.run;
    try t.checkAllAllocationFailures(t.allocator, check, .{});
}

test "ViteManifest rejects malformed JSON, invalid paths, duplicates and dangling imports" {
    for ([_][]const u8{
        "",
        "[]",
        "{}{}",
        "{\"a\":\"not-an-object\"}",
        "{\"a\":{}}",
        "{\"a\":{\"file\":\"../evil.js\"}}",
        "{\"a\":{\"file\":\"assets/a.js\",\"css\":[\"../evil.css\"]}}",
        "{\"a\":{\"file\":\"assets/a.js\",\"assets\":[\"/abs.png\"]}}",
        "{\"a\":{\"file\":\"assets/a.js\",\"imports\":[\"missing.js\"]}}",
    }) |bad| {
        try t.expectError(error.InvalidManifest, assets.ViteManifest.parse(t.allocator, bad));
    }
    try t.expectError(error.DuplicateName, assets.ViteManifest.parse(t.allocator, "{\"a\":{\"file\":\"assets/a.js\"},\"\\u0061\":{\"file\":\"assets/b.js\"}}"));
}

test "Vite helper emits dev tags in development and manifest CSS/modulepreload/scripts in production" {
    var manifest = try assets.ViteManifest.parse(t.allocator, vite_manifest_json);
    defer manifest.deinit();

    const prod = try assets.Vite.init(.{ .development = false }, &manifest, "http://127.0.0.1:5173");
    try t.expect(prod.mode == .manifest);

    var buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try prod.tags(&out, &.{ "resources/css/theme.css", "resources/js/app.ts" });
    const html = out.buffered();
    try t.expect(std.mem.find(u8, html, "@vite/client") == null);
    try t.expect(std.mem.find(u8, html, "5173") == null);
    try t.expect(std.mem.find(u8, html, "<link rel=\"stylesheet\" href=\"/build/assets/theme-9999zzzz.css\">") != null);
    try t.expect(std.mem.find(u8, html, "<link rel=\"stylesheet\" href=\"/build/assets/app-C789ijkl.css\">") != null);
    try t.expect(std.mem.find(u8, html, "<link rel=\"stylesheet\" href=\"/build/assets/shared-F345qrst.css\">") != null);
    const first_app_css = std.mem.find(u8, html, "assets/app-C789ijkl.css").?;
    try t.expect(std.mem.findPos(u8, html, first_app_css + 1, "assets/app-C789ijkl.css") == null);
    try t.expect(std.mem.find(u8, html, "<link rel=\"modulepreload\" href=\"/build/assets/shared-B456efgh.js\">") != null);
    try t.expect(std.mem.find(u8, html, "<link rel=\"modulepreload\" href=\"/build/assets/cycle-1111aaaa.js\">") != null);
    try t.expect(std.mem.find(u8, html, "<script type=\"module\" src=\"/build/assets/app-D123abcd.js\"></script>") != null);

    var cdn = prod;
    cdn.origin = "https://cdn.example.org";
    var url_buf: [256]u8 = undefined;
    try t.expectEqualStrings("https://cdn.example.org/build/assets/app-D123abcd.js", try cdn.url(&url_buf, "resources/js/app.ts"));

    const dev = try assets.Vite.init(.{ .development = true }, null, "http://127.0.0.1:5173");
    try t.expect(dev.mode == .dev);
    out = .fixed(&buf);
    try dev.tags(&out, &.{ "resources/css/theme.css", "resources/js/app.ts" });
    const dev_html = out.buffered();
    try t.expect(std.mem.find(u8, dev_html, "<script type=\"module\" src=\"http://127.0.0.1:5173/@vite/client\"></script>") != null);
    try t.expect(std.mem.find(u8, dev_html, "<link rel=\"stylesheet\" href=\"http://127.0.0.1:5173/resources/css/theme.css\">") != null);
    try t.expect(std.mem.find(u8, dev_html, "<script type=\"module\" src=\"http://127.0.0.1:5173/resources/js/app.ts\"></script>") != null);

    try t.expectError(error.MissingManifest, assets.Vite.init(.{ .development = false }, null, "http://127.0.0.1:5173"));
    try t.expectError(error.InvalidOrigin, assets.Vite.init(.{ .development = true }, null, "javascript:alert(1)"));
    try t.expectError(error.InvalidOrigin, assets.Vite.init(.{ .development = true }, null, "http://127.0.0.1:5173/trailing"));
}

test "ViteManifest.load reads .vite/manifest.json and ViteMount serves only built assets" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, ".vite");
    try tmp.dir.createDirPath(t.io, "assets");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".vite/manifest.json", .data = vite_manifest_json });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "assets/app-D123abcd.js", .data = "console.log('ok');" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "assets/app-C789ijkl.css", .data = "body{color:red}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "assets/shared-B456efgh.js", .data = "export const x=1;" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "assets/shared-F345qrst.css", .data = "a{color:blue}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "assets/cycle-1111aaaa.js", .data = "export const y=2;" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "assets/logo-E012mnop.svg", .data = "<svg/>" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "assets/theme-9999zzzz.css", .data = "html{}" });

    var manifest = try assets.ViteManifest.load(t.allocator, t.io, tmp.dir, assets.ViteManifest.max_bytes);
    defer manifest.deinit();

    const State = struct {
        mount: assets.ViteMount,
        fn handle(ctx: *bazig.Context) !void {
            try (try ctx.service(@This())).mount.serve(ctx);
        }
    };
    var state = State{ .mount = .{
        .manifest = &manifest,
        .source = .{ .directory = .{ .dir = tmp.dir, .allocator = t.allocator } },
    } };
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&state);
    try state.mount.register(&app, State.handle);
    app.finalize();

    const client = bazig.testing.Client.init(&app, t.allocator, t.io);
    var js = try client.get("/build/assets/app-D123abcd.js");
    defer js.deinit();
    try js.expectStatus(.ok);
    try js.expectBody("console.log('ok');");
    try t.expectEqualStrings("text/javascript; charset=utf-8", js.header("content-type").?);
    try t.expectEqualStrings("public, max-age=31536000, immutable", js.header("cache-control").?);

    var svg = try client.get("/build/assets/logo-E012mnop.svg");
    defer svg.deinit();
    try svg.expectStatus(.ok);
    try t.expectEqualStrings("image/svg+xml", svg.header("content-type").?);

    var hidden = try client.get("/build/.vite/manifest.json");
    defer hidden.deinit();
    try hidden.expectStatus(.not_found);

    var not_mod = try client.request(.GET, "/build/assets/app-D123abcd.js", "", &.{.{ .name = "If-None-Match", .value = js.header("etag").? }});
    defer not_mod.deinit();
    try not_mod.expectStatus(.not_modified);

    var flat = t.tmpDir(.{});
    defer flat.cleanup();
    try flat.dir.writeFile(t.io, .{ .sub_path = "manifest.json", .data = "{\"app.js\":{\"file\":\"assets/app-1.js\",\"isEntry\":true}}" });
    var flat_manifest = try assets.ViteManifest.load(t.allocator, t.io, flat.dir, assets.ViteManifest.max_bytes);
    defer flat_manifest.deinit();
    try t.expectEqualStrings("assets/app-1.js", (try flat_manifest.chunk("app.js")).file);
}
