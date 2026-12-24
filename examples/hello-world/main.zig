const std = @import("std");
const bazig = @import("bazig");

pub fn main(init: std.process.Init) !void {
    var buffer: [256]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &stdout.interface;
    try std.json.Stringify.value(.{
        .framework = "Bazig",
        .version = bazig.version,
    }, .{}, out);
    try out.writeByte('\n');
    try out.flush();
}
