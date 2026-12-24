const std = @import("std");
const ts = @import("bazig_typescript");
const types = @import("types");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: bazig-tsgen <output.ts>\n", .{});
        return 1;
    }
    var tmp = try std.Io.Dir.cwd().createFileAtomic(init.io, args[1], .{ .replace = true });
    defer tmp.deinit(init.io);
    var buf: [8192]u8 = undefined;
    var out = tmp.file.writer(init.io, &buf);
    ts.write(&out.interface, types.typescript, .{}) catch |err| return out.err orelse err;
    out.interface.flush() catch |err| return out.err orelse err;
    try tmp.replace(init.io);
    return 0;
}
