const std = @import("std");
const compiler = @import("compiler.zig");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        std.debug.print("usage: bazig-viewc <template.bz.html> <output.zig>\n", .{});
        return 1;
    }
    const path = args[1];
    const cwd = std.Io.Dir.cwd();
    const source = cwd.readFileAlloc(init.io, path, init.gpa, .limited((1 << 20) + 1)) catch |err| {
        if (err == error.StreamTooLong) {
            std.debug.print("{s}: template exceeds 1 MiB\n", .{path});
        } else {
            std.debug.print("{s}: {t}\n", .{ path, err });
        }
        return 1;
    };
    defer init.gpa.free(source);

    var tmp = try cwd.createFileAtomic(init.io, args[2], .{ .replace = true });
    defer tmp.deinit(init.io);
    var buf: [8192]u8 = undefined;
    var out = tmp.file.writer(init.io, &buf);
    var diagnostic: compiler.Diagnostic = .{};
    compiler.compile(&out.interface, path, source, &diagnostic) catch |err| switch (err) {
        error.WriteFailed => return out.err orelse err,
        error.InvalidTemplate => {
            const loc = compiler.locate(source, diagnostic.offset);
            std.debug.print("{s}:{d}:{d}: error: {s}\n{s}\n", .{
                path, loc.line, loc.column, diagnostic.message, loc.excerpt,
            });
            return 1;
        },
    };
    out.interface.flush() catch |err| return out.err orelse err;
    try tmp.replace(init.io);
    return 0;
}
