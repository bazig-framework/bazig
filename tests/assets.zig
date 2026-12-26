const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const assets = @import("bazig_assets");

test "assets have portable public paths and explicit MIME types" {
    for ([_][]const u8{ "", "/a", "a/", "d//a", ".", ".env", "a/../b", "a\\b", "b%2Fa", "a:b", "x.", "aux.js", "a/.svn/x" }) |path|
        try t.expect(!assets.valid(path));
    try t.expect(assets.valid("css/app-v2.min.css"));
    try t.expectEqualStrings("text/css; charset=utf-8", assets.mime("css/app.CSS").?);
    try t.expect(assets.mime("configuration.zig") == null);
}

const inputs = [_]assets.Input{
    .{ .name = "css/app.css", .bytes = "body{}" },
    .{ .name = "app.js", .bytes = "alert(1)" },
    .{ .name = "robots.txt", .bytes = "User-agent: *", .fingerprint = false },
};

test "a single manifest resolves embedded, filesystem and CDN references" {
    var manifest = try assets.Manifest.init(t.allocator, &inputs);
    defer manifest.deinit();
    const cdn = assets.Resolver{ .manifest = &manifest, .origin = "https://cdn.example.org" };
    var buffer: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    try cdn.stylesheet(&w, "css/app.css");
    try cdn.script(&w, "app.js");
    try t.expect(std.mem.find(u8, w.buffered(), "https://cdn.example.org/build/css/app.") != null);
    try t.expect(std.mem.find(u8, w.buffered(), "https://cdn.example.org/build/app.") != null);
    try t.expectError(error.MissingAsset, cdn.url(&buffer, "missing.js"));
    const invalid = assets.Resolver{ .manifest = &manifest, .origin = "https://host/\"bad" };
    try t.expectError(error.InvalidOrigin, invalid.url(&buffer, "app.js"));
}

const State = struct {
    public: assets.Mount,
    fn handle(ctx: *bazig.Context) !void {
        try (try ctx.service(State)).public.serve(ctx);
    }
};

test "registration rejects embedded bytes that disagree with cached asset tags" {
    var manifest = try assets.Manifest.init(t.allocator, &inputs);
    defer manifest.deinit();
    for (0..inputs.len) |index| {
        var changed = inputs;
        changed[index].bytes = "changed";
        const mount = assets.Mount{ .resolver = .{ .manifest = &manifest }, .source = .{ .embedded = &changed } };
        var app = try bazig.Application.init(t.allocator, .{});
        defer app.deinit();
        try t.expectError(error.AssetMismatch, mount.register(&app, State.handle));
    }
}

test "register only manifest routes and distinguish fingerprints from ordinary assets" {
    var manifest = try assets.Manifest.init(t.allocator, &inputs);
    defer manifest.deinit();
    const resolver = assets.Resolver{ .manifest = &manifest };
    var state = State{ .public = .{ .resolver = resolver, .source = .{ .embedded = &inputs } } };
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&state);
    try state.public.register(&app, State.handle);
    app.finalize();
    const client = bazig.testing.Client.init(&app, t.allocator, t.io);
    var path: [256]u8 = undefined;
    var css = try client.get(try resolver.url(&path, "css/app.css"));
    defer css.deinit();
    try css.expectBody("body{}");
    try t.expectEqualStrings("public, max-age=31536000, immutable", css.header("cache-control").?);
    try t.expect(manifest.entries[0].etag != null);
    var revalidated = try client.request(.GET, try resolver.url(&path, "css/app.css"), "", &.{.{ .name = "If-None-Match", .value = css.header("etag").? }});
    defer revalidated.deinit();
    try revalidated.expectStatus(.not_modified);
    var plain = try client.get("/build/robots.txt");
    defer plain.deinit();
    try t.expectEqualStrings("no-cache", plain.header("cache-control").?);
    var absent = try client.get("/build/manifest.json");
    defer absent.deinit();
    try absent.expectStatus(.not_found);
}

test "a Node-free app builds, loads and serves filesystem assets with revalidation" {
    var src = t.tmpDir(.{});
    defer src.cleanup();
    var out = t.tmpDir(.{});
    defer out.cleanup();
    try src.dir.writeFile(t.io, .{ .sub_path = "app.css", .data = "p{}" });
    var built = try assets.build(t.allocator, t.io, src.dir, out.dir, &.{"app.css"}, 64);
    built.deinit();

    const json = try assets.read(t.allocator, t.io, out.dir, "manifest.json", assets.Manifest.max_bytes);
    defer t.allocator.free(json);
    var manifest = try assets.Manifest.parse(t.allocator, json);
    defer manifest.deinit();
    const resolver = assets.Resolver{ .manifest = &manifest };
    var state = State{ .public = .{ .resolver = resolver, .source = .{ .directory = .{ .dir = out.dir, .allocator = t.allocator } } } };
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&state);
    try state.public.register(&app, State.handle);
    app.finalize();
    const client = bazig.testing.Client.init(&app, t.allocator, t.io);

    var buf: [256]u8 = undefined;
    const url = try resolver.url(&buf, "app.css");
    var first = try client.get(url);
    defer first.deinit();
    try first.expectBody("p{}");
    try t.expectEqualStrings("text/css; charset=utf-8", first.header("content-type").?);
    try t.expectEqualStrings("public, max-age=31536000, immutable", first.header("cache-control").?);
    var again = try client.request(.GET, url, "", &.{.{ .name = "If-None-Match", .value = first.header("etag").? }});
    defer again.deinit();
    try again.expectStatus(.not_modified);
    try again.expectBody("");

    // Tampered content never reaches the client under a stale fingerprint.
    try out.dir.writeFile(t.io, .{ .sub_path = try manifest.path("app.css"), .data = "evil" });
    var tampered = try client.get(url);
    defer tampered.deinit();
    try t.expect(tampered.status != .ok);
    try out.dir.deleteFile(t.io, try manifest.path("app.css"));
    var missing = try client.get(url);
    defer missing.deinit();
    try missing.expectStatus(.not_found);
}

test "embedded and directory text assets serve gzip when accepted and keep distinct ETags" {
    const line = "body { margin: 0; padding: 0; color: #222; background: #fff; }\n";
    const big_css = line ++ line ++ line ++ line ++ line ++ line ++ line ++ line ++ line ++ line ++ line ++ line;
    const png_chunk = "\x89PNG0123456789abcdef";
    const big_png = png_chunk ++ png_chunk ++ png_chunk ++ png_chunk ++ png_chunk ++ png_chunk ++ png_chunk ++ png_chunk ++ png_chunk ++ png_chunk ++ png_chunk ++ png_chunk ++ png_chunk ++ png_chunk ++ png_chunk;
    const enc_inputs = [_]assets.Input{
        .{ .name = "css/big.css", .bytes = big_css },
        .{ .name = "img/pic.png", .bytes = big_png },
    };
    var manifest = try assets.Manifest.init(t.allocator, &enc_inputs);
    defer manifest.deinit();
    const resolver = assets.Resolver{ .manifest = &manifest };
    var state = State{ .public = .{ .resolver = resolver, .source = .{ .embedded = &enc_inputs } } };
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&state);
    try state.public.register(&app, State.handle);
    app.finalize();
    const client = bazig.testing.Client.init(&app, t.allocator, t.io);
    var path_buf: [256]u8 = undefined;
    const css_url = try resolver.url(&path_buf, "css/big.css");

    var plain = try client.get(css_url);
    defer plain.deinit();
    try plain.expectStatus(.ok);
    try t.expect(plain.header("content-encoding") == null);
    try plain.expectBody(big_css);

    var gz = try client.request(.GET, css_url, "", &.{.{ .name = "Accept-Encoding", .value = "gzip" }});
    defer gz.deinit();
    try gz.expectStatus(.ok);
    try t.expectEqualStrings("gzip", gz.header("content-encoding").?);
    try t.expectEqualStrings("accept-encoding", gz.header("vary").?);
    try t.expect(gz.body.len < big_css.len);
    try t.expect(!std.mem.eql(u8, plain.header("etag").?, gz.header("etag").?));

    var not_mod = try client.request(.GET, css_url, "", &.{
        .{ .name = "Accept-Encoding", .value = "gzip" },
        .{ .name = "If-None-Match", .value = gz.header("etag").? },
    });
    defer not_mod.deinit();
    try not_mod.expectStatus(.not_modified);

    // Already-compressed binary assets are not re-compressed.
    const png_url = try resolver.url(&path_buf, "img/pic.png");
    var png = try client.request(.GET, png_url, "", &.{.{ .name = "Accept-Encoding", .value = "gzip" }});
    defer png.deinit();
    try png.expectStatus(.ok);
    try t.expect(png.header("content-encoding") == null);
}

test "assets larger than request memory still compress from a directory" {
    const js: [200 * 1024]u8 = @splat('a');
    const list = [_]assets.Input{.{ .name = "app.js", .bytes = &js }};
    var manifest = try assets.Manifest.init(t.allocator, &list);
    defer manifest.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = manifest.entries[0].path, .data = &js });
    const resolver = assets.Resolver{ .manifest = &manifest };
    var state = State{ .public = .{ .resolver = resolver, .source = .{ .directory = .{ .dir = tmp.dir, .allocator = t.allocator } } } };
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&state);
    try state.public.register(&app, State.handle);
    app.finalize();
    var path_buf: [256]u8 = undefined;
    var res = try bazig.testing.Client.init(&app, t.allocator, t.io).request(.GET, try resolver.url(&path_buf, "app.js"), "", &.{.{ .name = "Accept-Encoding", .value = "gzip" }});
    defer res.deinit();
    try res.expectStatus(.ok);
    try t.expectEqualStrings("gzip", res.header("content-encoding").?);
}
