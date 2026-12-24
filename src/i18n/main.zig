const std = @import("std");
const catalog = @import("catalog.zig");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const types = args.len >= 4 and std.mem.endsWith(u8, args[3], ".ts");
    if (args.len != 4 and !types) {
        std.debug.print("usage: bazig-langc <lang-directory> <default-tag> <output.zig | output.ts [client-domain...]>\n", .{});
        return 1;
    }
    const cwd = std.Io.Dir.cwd();
    var root = cwd.openDir(init.io, args[1], .{ .iterate = true }) catch |err| {
        std.debug.print("{s}: {t}\n", .{ args[1], err });
        return 1;
    };
    defer root.close(init.io);
    var report_buf: [1024]u8 = undefined;
    var report = std.Io.File.stderr().writer(init.io, &report_buf);
    var c = catalog.load(init.gpa, init.io, root, .{ .default = args[2] }, &report.interface) catch |err| {
        std.debug.print("{s}: {t}\n", .{ args[1], err });
        return 1;
    };
    defer c.deinit();
    report.interface.flush() catch {};
    if (c.errors != 0) return 1;

    var tmp = try cwd.createFileAtomic(init.io, args[3], .{ .replace = true });
    defer tmp.deinit(init.io);
    var buf: [8192]u8 = undefined;
    var out = tmp.file.writer(init.io, &buf);
    if (types) catalog.emitTypes(&c, args[4..], &out.interface) catch |err| switch (err) {
        error.UnknownDomain => {
            std.debug.print("{s}: error: a client domain has no keys in the default locale\n", .{args[1]});
            return 1;
        },
        else => return out.err orelse err,
    } else catalog.emit(&c, &out.interface) catch |err| return out.err orelse err;
    out.interface.flush() catch |err| return out.err orelse err;
    try tmp.replace(init.io);
    return 0;
}
