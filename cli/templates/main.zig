const std = @import("std");
const bazig = @import("bazig");
const routes = @import("routes.zig");

pub fn main(init: std.process.Init) !void {
    var config = try bazig.Config.load(init);
    config.access_log = bazig.RequestLog.stderr;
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
    if (args.len > 1) return error.InvalidCommand;
    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    try output.interface.print("http://{f}\n", .{server.address()});
    try output.interface.flush();
    // Service managers and containers start the app with standard input closed.
    try bazig.shutdown.wait(init.io, .{ .stdin = config.development });
}

test {
    _ = routes;
}
