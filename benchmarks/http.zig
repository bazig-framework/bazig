const std = @import("std");
const builtin = @import("builtin");
const bazig = @import("bazig");

const iterations = 100_000;

fn maintenance(ctx: *bazig.Context) !void {
    if (ctx.header("X-Demo-Maintenance") != null) {
        ctx.status = .service_unavailable;
        return ctx.text("Maintenance");
    }
    try ctx.next();
}

fn index(ctx: *bazig.Context) !void {
    try ctx.text("Hello from Bazig!");
}

fn hello(ctx: *bazig.Context) !void {
    try ctx.json(.{ .hello = ctx.param("name").? });
}

fn batch(app: *const bazig.Application, space: *bazig.Workspace, io: std.Io, request: []const u8) !void {
    var buffer: [512]u8 = undefined;
    for (0..iterations) |_| {
        var in: std.Io.Reader = .fixed(request);
        var out: std.Io.Writer = .fixed(&buffer);
        try bazig.serveConnection(app, space, io, &in, &out);
        const data = out.buffered();
        if (!std.mem.startsWith(u8, data, "HTTP/1.1 200 OK\r\n")) return error.UnexpectedResponse;
        std.mem.doNotOptimizeAway(data);
    }
}

pub fn main(init: std.process.Init) !void {
    var heap = std.testing.FailingAllocator.init(init.gpa, .{});
    var app = try bazig.Application.init(heap.allocator(), .{});
    defer app.deinit();
    try app.use(maintenance);
    try app.get("/", index);
    try app.get("/hello/:name", hello);
    app.finalize();
    var space = try bazig.Workspace.init(heap.allocator(), app.config);
    defer space.deinit();

    const client = bazig.testing.Client.init(&app, init.gpa, init.io);
    var buffer: [1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &stdout.interface;
    inline for (.{ .{ "/", "Hello from Bazig!" }, .{ "/hello/Ada", "{\"hello\":\"Ada\"}" } }) |case| {
        const path, const expected = case;
        const request = "GET " ++ path ++ " HTTP/1.1\r\nHost: localhost\r\n\r\n";
        var response = try client.raw(.GET, request);
        defer response.deinit();
        if (response.status != .ok or !std.mem.eql(u8, response.body, expected)) return error.UnexpectedResponse;

        try batch(&app, &space, init.io, request);
        const before = heap.allocations;
        var samples: [5]u64 = undefined;
        for (&samples) |*elapsed| {
            const start = std.Io.Timestamp.now(init.io, .awake);
            try batch(&app, &space, init.io, request);
            const ns = start.durationTo(std.Io.Timestamp.now(init.io, .awake)).toNanoseconds();
            if (ns <= 0) return error.ClockResolution;
            elapsed.* = @intCast(ns);
        }
        try std.json.Stringify.value(.{
            .workload = "bazig.serveConnection.in_process",
            .path = path,
            .bazig = bazig.version,
            .zig = builtin.zig_version_string,
            .os = @tagName(builtin.os.tag),
            .arch = @tagName(builtin.cpu.arch),
            .mode = @tagName(builtin.mode),
            .iterations_per_sample = iterations,
            .timed_heap_allocations = heap.allocations - before,
            .samples_ns = samples,
        }, .{}, out);
        try out.writeByte('\n');
    }
    try out.flush();
}
