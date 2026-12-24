const std = @import("std");
const t = std.testing;
const b = @import("bazig");
const scalar = @import("bazig_scalar");

const script_path = "/reference/scalar-" ++ scalar.version ++ ".js";

test "registers the docs page only where exposure allows" {
    var production = try b.Application.init(t.allocator, .{});
    defer production.deinit();
    try t.expect(!try scalar.register(&production, .{}));
    production.finalize();
    var missing = try b.testing.Client.init(&production, t.allocator, t.io).get("/docs");
    defer missing.deinit();
    try missing.expectStatus(.not_found);

    var development = try b.Application.init(t.allocator, .{ .development = true });
    defer development.deinit();
    try t.expect(try scalar.register(&development, .{}));
    development.finalize();
    var page = try b.testing.Client.init(&development, t.allocator, t.io).get("/docs");
    defer page.deinit();
    try page.expectStatus(.ok);
}

test "serves a self-contained page and a cacheable pinned script" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try t.expect(try scalar.register(&app, .{ .path = "/reference", .spec = "/api/spec.json", .title = "Blog <API> & \"docs\"", .expose = .always }));
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);

    var page = try client.get("/reference");
    defer page.deinit();
    try page.expectStatus(.ok);
    try t.expectEqualStrings("text/html; charset=utf-8", page.header("content-type").?);
    try t.expectEqualStrings(scalar.content_security_policy, page.header("content-security-policy").?);
    try t.expectEqualStrings("no-store", page.header("cache-control").?);
    try t.expect(std.mem.indexOf(u8, page.body, "<title>Blog &lt;API&gt; &amp; &quot;docs&quot;</title>") != null);
    try t.expect(std.mem.indexOf(u8, page.body, "data-url=\"/api/spec.json\"") != null);
    try t.expect(std.mem.indexOf(u8, page.body, "&quot;telemetry&quot;:false") != null);
    try t.expect(std.mem.indexOf(u8, page.body, "<script src=\"" ++ script_path ++ "\"></script>") != null);
    try t.expect(std.mem.indexOf(u8, page.body, "//") == null);

    var js = try client.get(script_path);
    defer js.deinit();
    try js.expectStatus(.ok);
    try t.expectEqualStrings("text/javascript; charset=utf-8", js.header("content-type").?);
    try t.expectEqualStrings("public, max-age=31536000, immutable", js.header("cache-control").?);
    try t.expect(js.body.len > 1 << 20);
    try t.expect(std.mem.indexOf(u8, js.body, "createApiReference") != null);

    var cached = try client.request(.GET, script_path, "", &.{.{ .name = "If-None-Match", .value = js.header("etag").? }});
    defer cached.deinit();
    try cached.expectStatus(.not_modified);
}
