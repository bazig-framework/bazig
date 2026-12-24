const std = @import("std");
const b = @import("bazig");
const t = std.testing;

test "application validates settings before use, including environment overrides" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("APP_PORT", "0");
    try env.put("BAZIG_WORKERS", "2");
    var app = try b.Application.init(t.allocator, try b.Config.fromEnv(&env));
    defer app.deinit();
    try t.expectEqual(0, app.config.address.getPort());
    try t.expectEqual(2, app.config.workers);
    try env.put("APP_PORT", "65536");
    try t.expectError(error.InvalidPort, b.Config.fromEnv(&env));
    try t.expectError(error.InvalidWorkerCount, b.Application.init(t.allocator, .{ .workers = 0 }));
    try t.expectError(error.InvalidHeaderLimit, b.Application.init(t.allocator, .{ .header_bytes = 0 }));
    try t.expectError(error.InvalidTimeout, b.Application.init(t.allocator, .{ .request_ms = 0 }));
    try t.expectError(error.InvalidTimeout, b.Application.init(t.allocator, .{ .header_ms = 0 }));
}

fn exerciseWorkspace(gpa: std.mem.Allocator) !void {
    var space = try b.Workspace.init(gpa, .{ .scratch_bytes = 16 });
    defer space.deinit();
    _ = try space.allocator().alloc(u8, 16);
    try t.expectError(error.OutOfMemory, space.allocator().alloc(u8, 1));
    const owned = try gpa.dupe(u8, "survives reset");
    defer gpa.free(owned);
    space.reset();
    @memset(try space.allocator().alloc(u8, 16), 0);
    try t.expectEqualStrings("survives reset", owned);
}

test "bounded request memory recovers after exhaustion and leaves caller memory alone" {
    try t.checkAllAllocationFailures(t.allocator, exerciseWorkspace, .{});
}

fn noop(_: *b.Context) !void {}

fn setupRoutes(gpa: std.mem.Allocator) !void {
    var app = try b.Application.init(gpa, .{});
    defer app.deinit();
    var path = "/posts/:id".*;
    try app.get(&path, noop);
    @memset(&path, '!');
    try t.expectError(error.RouteConflict, app.get("/posts/:slug", noop));
    try t.expectError(error.InvalidPattern, app.get("/posts/:x/:x", noop));
    try t.expectError(error.InvalidPattern, app.get("no-slash", noop));
    try app.get("/posts/new", noop);
    try app.route(.POST, "/posts/:slug", noop);
    try t.expectError(error.NotFinalized, app.lookup(.GET, "/posts/7"));
    app.finalize();
    try t.expectError(error.Frozen, app.get("/", noop));
    try t.expectEqualStrings("/posts/new", (try app.lookup(.GET, "/posts/new")).found.pattern);
    const match = (try app.lookup(.GET, "/posts/7")).found;
    try t.expectEqualStrings("7", match.param("id").?);
    try t.expect(match.param("other") == null);
    try t.expect((try app.lookup(.GET, "/posts/")) == .missing);
    try t.expect((try app.lookup(.GET, "/posts/7/extra")) == .missing);
    try t.expect((try app.lookup(.DELETE, "/posts/7")) == .method_not_allowed);
    try t.expect((try app.lookup(.HEAD, "/posts/7")) == .found);
}

test "routes own patterns, reject conflicts, then freeze and prefer literals" {
    try t.checkAllAllocationFailures(t.allocator, setupRoutes, .{});
}

test "indexed routing resolves large tables, static-to-dynamic method fallthrough and 405 methods" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    var buf: [32]u8 = undefined;
    for (0..64) |i| {
        const p = try std.fmt.bufPrint(&buf, "/items/{d}", .{i});
        try app.get(p, noop);
    }
    try app.get("/posts/new", noop);
    try app.route(.POST, "/posts/:id", noop);
    try app.route(.PUT, "/posts/new", noop);
    app.finalize();

    try t.expectEqualStrings("/items/0", (try app.lookup(.GET, "/items/0")).found.pattern);
    try t.expectEqualStrings("/items/63", (try app.lookup(.GET, "/items/63")).found.pattern);
    try t.expectEqualStrings("/posts/new", (try app.lookup(.GET, "/posts/new")).found.pattern);
    try t.expectEqualStrings("/posts/new", (try app.lookup(.HEAD, "/posts/new")).found.pattern);
    try t.expectEqualStrings("/posts/new", (try app.lookup(.PUT, "/posts/new")).found.pattern);
    // POST /posts/new misses static GET/PUT and falls through to dynamic POST /posts/:id.
    try t.expectEqualStrings("/posts/:id", (try app.lookup(.POST, "/posts/new")).found.pattern);
    // DELETE /posts/new accumulates allowed methods across both static and dynamic matches.
    const denied = try app.lookup(.DELETE, "/posts/new");
    try t.expect(denied == .method_not_allowed);
    try t.expect(denied.method_not_allowed.contains(.GET));
    try t.expect(denied.method_not_allowed.contains(.HEAD));
    try t.expect(denied.method_not_allowed.contains(.PUT));
    try t.expect(denied.method_not_allowed.contains(.POST));
}
