const std = @import("std");
const bazig = @import("bazig");
const Posts = @import("controllers/posts.zig");

pub fn register(app: *bazig.Application) !void {
    const c = @import("contracts.zig");
    inline for (.{ .{ c.Show, "posts.show", Posts.show }, .{ c.Preview, "posts.preview", Posts.preview } }) |entry| {
        const spec = entry[0].definition;
        try app.named(spec.method, spec.path, entry[1], bazig.contract.endpoint(entry[0], entry[2]));
    }
    try app.onError(problem);
}

fn problem(ctx: *bazig.Context) !void {
    try bazig.contract.problem(ctx, ctx.status, .{});
}

test "preview validates the title before returning it" {
    var app = try bazig.Application.init(std.testing.allocator, .{});
    defer app.deinit();
    try register(&app);
    app.finalize();
    const client = bazig.testing.Client.init(&app, std.testing.allocator, std.testing.io);
    var invalid = try client.postJson("/api/posts", "{}");
    defer invalid.deinit();
    try invalid.expectStatus(.unprocessable_entity);
    var valid = try client.postJson("/api/posts", "{\"title\":\"First post\"}");
    defer valid.deinit();
    try valid.expectStatus(.ok);
    try valid.expectBody("{\"title\":\"First post\"}");
    var unknown = try client.get("/api/none");
    defer unknown.deinit();
    try unknown.expectStatus(.not_found);
    try std.testing.expectEqualStrings("application/problem+json", unknown.header("content-type").?);
}
