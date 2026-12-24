const std = @import("std");
const bazig = @import("bazig");

pub fn main(init: std.process.Init) !void {
    var app = try bazig.Application.init(init.gpa, try bazig.Config.fromEnv(init.environ_map));
    defer app.deinit();
    try app.sse("/events", "events", .{ .max_streams = 256 }, events);
    app.finalize();

    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    var output: [256]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &output);
    try stdout.interface.print("http://{f}\n", .{server.address()});
    try stdout.interface.flush();

    var buffer: [64]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    _ = input.interface.takeByte() catch |err| switch (err) {
        error.EndOfStream => return,
        else => return err,
    };
}

fn events(ctx: *bazig.Context) !void {
    const stream = try ctx.sse() orelse return;
    stream.send(.{ .event = "ready", .data = "ok" }) catch return;
}
