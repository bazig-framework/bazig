const std = @import("std");

pub fn generate(dir: std.Io.Dir, io: std.Io) !void {
    for ([_][]const u8{ "resources", "resources/views", "resources/lang", "resources/lang/en", "resources/lang/fr" }) |sub| {
        try dir.createDir(io, sub, .default_dir);
    }
    inline for (.{
        "build.zig",
        "src/main.zig",
        "src/app.zig",
        "src/routes.zig",
        "src/layout.zig",
        "src/controllers/notes.zig",
        "src/controllers/session.zig",
        "database/root.zig",
        "database/migrations/0002_notes.up.sql",
        "database/migrations/0002_notes.down.sql",
        "resources/views/layout.bz.html",
        "resources/views/login.bz.html",
        "resources/views/notes.bz.html",
        "resources/lang/en/web.json",
        "resources/lang/fr/web.json",
    }) |sub| {
        try dir.writeFile(io, .{
            .sub_path = sub,
            .data = @embedFile("templates/web/" ++ sub),
            .flags = .{ .exclusive = true },
        });
    }
}
