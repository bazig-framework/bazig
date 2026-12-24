const std = @import("std");
const Dir = std.Io.Dir;

fn copy(dir: Dir, io: std.Io, comptime sub: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = sub, .data = @embedFile("templates/auth/" ++ sub), .flags = .{ .exclusive = true } });
}

fn replace(arena: std.mem.Allocator, source: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    const i = std.mem.find(u8, source, needle) orelse return error.MissingTemplateMarker;
    return std.mem.concat(arena, u8, &.{ source[0..i], replacement, source[i + needle.len ..] });
}

pub fn buildFor(arena: std.mem.Allocator, db_module: []const u8) ![]const u8 {
    const source = @embedFile("templates/auth/build.zig");
    if (std.mem.eql(u8, db_module, "bazig_sqlite")) return source;
    const needle = ".{ .name = \"bazig_sqlite\", .module = dep.module(\"bazig_sqlite\") } },";
    const replacement = try std.fmt.allocPrint(arena, ".{{ .name = \"{s}\", .module = dep.module(\"{s}\") }} }},", .{ db_module, db_module });
    return replace(arena, source, needle, replacement);
}

pub fn driverBuildLine(arena: std.mem.Allocator, source: []const u8, db_module: []const u8) ![]const u8 {
    const needle = ".{ .name = \"bazig_sqlite\", .module = dep.module(\"bazig_sqlite\") } },";
    const replacement = try std.fmt.allocPrint(arena, ".{{ .name = \"{s}\", .module = dep.module(\"{s}\") }} }},", .{ db_module, db_module });
    return replace(arena, source, needle, replacement);
}

fn readme(arena: std.mem.Allocator, db: []const u8, registration_open: bool) ![]const u8 {
    const base = @embedFile("templates/auth/README.md");
    var text: []const u8 = base;
    if (!registration_open) {
        text = try replace(arena, text, "Run `bazig migrate`, then `bazig serve`. Open /register and enter the development code printed to the local terminal. Use /forgot to request a password reset. A verified account can issue a profile token and revoke it from the account page.", "Run `bazig migrate`, then `bazig serve`. Registration is closed: create a verified account with `bazig admin:create NAME` and enter a passphrase on standard input. Sign in at /login. Use /forgot to request a password reset. A verified account can issue a profile token and revoke it from the account page.");
    }
    const db_note = if (std.mem.eql(u8, db, "sqlite"))
        "\n\nThe database path is `DB_DATABASE` in `.env` (default `storage/app.sqlite`)."
    else
        "\n\nSet `DB_URL` in `.env` to the PostgreSQL or MySQL connection URL.";
    const role_note = if (registration_open)
        "\n\nTo enable roles, set AUTH_RBAC=true before migrating. The /admin route requires the admin permission."
    else
        "\n\nTo enable roles, set AUTH_RBAC=true before migrating and creating the account. `admin:create` grants the admin role and permission; the /admin route requires it.";
    text = try replace(arena, text, "\n\nRun `bazig test` for isolated browser, mail and API tests. Edit `src/controllers.zig`, the view models in `src/views.zig` and the native HTML templates in `resources/views`. To enable roles, set AUTH_RBAC=true before migrating. The /admin route requires the admin permission.", try std.mem.concat(arena, u8, &.{
        "\n\nRun `bazig test` for isolated browser, mail and API tests. Edit `src/controllers.zig`, the view models in `src/views.zig` and the native HTML templates in `resources/views`.",
        role_note,
        db_note,
    }));
    return text;
}

pub fn generate(arena: std.mem.Allocator, dir: Dir, io: std.Io, comptime mvc: bool, db: []const u8, db_module: []const u8, registration_open: bool) !void {
    if (!mvc) {
        inline for (.{ "database/root.zig", "src/routes.zig", "src/tests.zig" }) |sub| {
            try copy(dir, io, sub);
        }
        try dir.writeFile(io, .{ .sub_path = "build.zig", .data = try buildFor(arena, db_module), .flags = .{ .exclusive = true } });
        try dir.writeFile(io, .{ .sub_path = "README.md", .data = try readme(arena, db, registration_open), .flags = .{ .exclusive = true } });
    }
    inline for (.{ "src/main.zig", "src/controllers.zig", "src/views.zig", "src/style.css", "src/commands.zig" }) |sub| {
        try copy(dir, io, sub);
    }
    try dir.createDirPath(io, "resources/views");
    inline for (.{ "layout", "form", "problem", "issued", "account" }) |name| {
        const path = "resources/views/" ++ name ++ ".bz.html";
        if (mvc and comptime std.mem.eql(u8, name, "account")) {
            try dir.writeFile(io, .{ .sub_path = path, .data = "<p><a href=\"/notes\">{{ t.text(\"notes.title\") }}</a></p>\n" ++ @embedFile("templates/auth/" ++ path), .flags = .{ .exclusive = true } });
        } else try copy(dir, io, path);
    }
    inline for (.{ "en", "fr" }) |locale| {
        const path = "resources/lang/" ++ locale;
        try dir.createDirPath(io, path);
        try copy(dir, io, path ++ "/identity.json");
        try dir.writeFile(io, .{ .sub_path = path ++ "/auth.json", .data = @embedFile(locale ++ "_auth"), .flags = .{ .exclusive = true } });
    }
}
