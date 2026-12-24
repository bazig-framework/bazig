const std = @import("std");
const bazig = @import("bazig");

pub fn register(app: *bazig.Application) !void {
    try app.named(.GET, "/", "home", home);
}

fn home(ctx: *bazig.Context) !void {
    try ctx.text("Welcome to Bazig!");
}

test "home page" {
    var app = try bazig.Application.init(std.testing.allocator, .{});
    defer app.deinit();
    try register(&app);
    app.finalize();
    const client = bazig.testing.Client.init(&app, std.testing.allocator, std.testing.io);
    var response = try client.get("/");
    defer response.deinit();
    try response.expectStatus(.ok);
    try response.expectBody("Welcome to Bazig!");
}
