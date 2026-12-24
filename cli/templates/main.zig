const std = @import("std");
const bazig = @import("bazig");
const routes = @import("routes.zig");

pub fn main(init: std.process.Init) !void {
    var config = try bazig.Config.load(init);
    config.access_log = bazig.RequestLog.stderr;
    // Rebind the development port after Linux enters TCP TIME_WAIT.
    config.reuse_address = @import("builtin").os.tag == .linux and
        std.mem.eql(u8, init.environ_map.get("BAZIG_DEV_RELOAD") orelse "", "1");
    var app = try bazig.Application.init(init.gpa, config);
    defer app.deinit();
    try routes.register(&app);
    app.finalize();

    var buffer: [512]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "routes")) {
        try app.writeRoutes(&output.interface);
        return output.interface.flush();
    }
    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    try output.interface.print("http://{f}\n", .{server.address()});
    try output.interface.flush();
    var input_buf: [64]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &input_buf);
    _ = input.interface.takeByte() catch |err| switch (err) {
        error.EndOfStream => return,
        else => return err,
    };
}

test {
    _ = routes;
}
