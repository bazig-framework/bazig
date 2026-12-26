const std = @import("std");

pub fn valid(path: []const u8) bool {
    if (path.len == 0 or path.len > 1024) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 255 or part[0] == '.' or part[part.len - 1] == '.') return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
        const base = part[0 .. std.mem.findScalar(u8, part, '.') orelse part.len];
        for ([_][]const u8{ "con", "prn", "aux", "nul" }) |device|
            if (std.ascii.eqlIgnoreCase(base, device)) return false;
        if (base.len == 4 and std.ascii.isDigit(base[3]) and
            (std.ascii.eqlIgnoreCase(base[0..3], "com") or std.ascii.eqlIgnoreCase(base[0..3], "lpt"))) return false;
    }
    return true;
}

pub fn mime(name: []const u8) ?[]const u8 {
    const ext = std.fs.path.extension(name);
    const types = .{
        .{ ".css", "text/css; charset=utf-8" },           .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".mjs", "text/javascript; charset=utf-8" },    .{ ".json", "application/json" },
        .{ ".txt", "text/plain; charset=utf-8" },         .{ ".ico", "image/x-icon" },
        .{ ".svg", "image/svg+xml" },                     .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },                        .{ ".jpeg", "image/jpeg" },
        .{ ".gif", "image/gif" },                         .{ ".webp", "image/webp" },
        .{ ".avif", "image/avif" },                       .{ ".woff", "font/woff" },
        .{ ".woff2", "font/woff2" },                      .{ ".wasm", "application/wasm" },
        .{ ".webmanifest", "application/manifest+json" },
    };
    inline for (types) |pair| if (std.ascii.eqlIgnoreCase(ext, pair[0])) return pair[1];
    return null;
}

pub fn compressible(content_type: []const u8) bool {
    return std.mem.startsWith(u8, content_type, "text/") or
        std.mem.startsWith(u8, content_type, "application/json") or
        std.mem.startsWith(u8, content_type, "application/manifest+json") or
        std.mem.startsWith(u8, content_type, "application/javascript") or
        std.mem.startsWith(u8, content_type, "application/wasm") or
        std.mem.startsWith(u8, content_type, "image/svg+xml");
}
