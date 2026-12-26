const std = @import("std");
const bazig = @import("bazig");
const make = @import("make.zig");
const usage =
    \\bazig new NAME [--minimal|--api|--web|--auth|--mvc [--auth]|--vue [--auth] [--spa] [--ui=default|none]] [--db=sqlite|postgres|mysql] [--registration=open|closed]
    \\bazig serve [--client]
    \\bazig dev [--spa|--backend] [--client] [--vite-host=HOST] [--vite-port=PORT]
    \\bazig build [--release] [--optimize=safe|fast|small] [--prefix=PATH] [--target=TRIPLE]
    \\bazig routes
    \\bazig deploy:check
    \\bazig test
    \\bazig migrate
    \\bazig migrate:status
    \\bazig migrate:rollback
    \\bazig migrate:reset
    \\bazig migrate:fresh [--seed]
    \\bazig db:seed
    \\bazig db:backup PATH
    \\bazig user:create NAME
    \\bazig admin:create NAME
    \\bazig make:view|component|layout|page|vue-component NAME
    \\bazig make:lang TAG DOMAIN
    \\bazig make:job|event|listener|mail|notification|command|task NAME
    \\bazig lang:check [--strict] [--default=TAG]
    \\bazig openapi:generate|openapi:check [--output=PATH]
    \\bazig openapi:diff [--against=PATH]
    \\bazig client:generate|client:check [--output=PATH]
    \\bazig --version
    \\
;

/// Commands that run inside the generated application, which owns its database.
const app_commands = [_][]const u8{ "migrate", "migrate:status", "migrate:rollback", "migrate:reset", "migrate:fresh", "db:seed", "db:backup", "user:create", "admin:create" };

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn langCheck(init: std.process.Init, flags: []const []const u8) !void {
    var strict = false;
    var default: []const u8 = "en";
    for (flags) |flag| {
        if (eq(flag, "--strict")) {
            strict = true;
        } else if (std.mem.startsWith(u8, flag, "--default=")) {
            default = flag["--default=".len..];
        } else return error.InvalidArguments;
    }
    var dir = std.Io.Dir.cwd().openDir(init.io, "resources/lang", .{ .iterate = true }) catch |err| {
        std.debug.print("resources/lang: {t}\n", .{err});
        std.process.exit(1);
    };
    defer dir.close(init.io);
    var buf: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    var c = try @import("i18n_catalog").load(init.gpa, init.io, dir, .{ .default = default, .warn_missing = true }, &out.interface);
    defer c.deinit();
    try out.interface.print("{d} locales, {d} keys, {d} errors, {d} missing translations\n", .{ c.locales.len, c.keys.len, c.errors, c.missing });
    try out.interface.flush();
    if (c.errors != 0 or (strict and c.missing != 0)) std.process.exit(1);
}

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        std.debug.print("bazig: {t}\n", .{err});
        std.process.exit(1);
    };
}

fn zigBuild(init: std.process.Init, argv: []const []const u8) !void {
    var child = try std.process.spawn(init.io, .{ .argv = argv });
    defer child.kill(init.io);
    if (!(try child.wait(init.io)).success()) return error.BuildFailed;
}

fn warnVersionMismatch(init: std.process.Init) void {
    const arena = init.arena.allocator();
    const io = init.io;
    const zon = std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", arena, .limited(64 * 1024)) catch return;
    const bazig_at = std.mem.find(u8, zon, ".bazig") orelse return;
    const after = zon[bazig_at..];
    var project_version: ?[]const u8 = null;
    // `.paths` follows the dependencies, so whichever key comes first belongs to Bazig.
    const path_at = std.mem.find(u8, after, ".path") orelse after.len;
    const url_at = std.mem.find(u8, after, ".url") orelse after.len;
    if (path_at < url_at) {
        if (quotedAfter(after[path_at..])) |rel| {
            const fw_zon_path = std.fs.path.join(arena, &.{ rel, "build.zig.zon" }) catch return;
            const fw_zon = std.Io.Dir.cwd().readFileAlloc(io, fw_zon_path, arena, .limited(64 * 1024)) catch return;
            if (std.mem.find(u8, fw_zon, ".version")) |v_idx| project_version = quotedAfter(fw_zon[v_idx..]);
        }
    } else {
        if (quotedAfter(after[url_at..])) |url| {
            project_version = versionFromUrl(url);
        }
    }
    if (project_version) |ver| {
        if (!std.mem.eql(u8, ver, bazig.version)) {
            std.debug.print("bazig: warning: CLI version {s} differs from project Bazig version {s}\n", .{ bazig.version, ver });
        }
    }
}

fn versionFromUrl(url: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var pos: usize = 0;
    while (std.mem.findPos(u8, url, pos, "/v")) |v_at| {
        const start = v_at + 2;
        pos = start;
        if (start >= url.len or !std.ascii.isDigit(url[start])) continue;
        var end = start;
        while (end < url.len and (std.ascii.isDigit(url[end]) or url[end] == '.')) end += 1;
        const ver = std.mem.trimEnd(u8, url[start..end], ".");
        if (std.mem.findScalar(u8, ver, '.') != null) found = ver;
    }
    return found;
}

fn quotedAfter(slice: []const u8) ?[]const u8 {
    const q1 = std.mem.findScalar(u8, slice, '"') orelse return null;
    const q2 = std.mem.findScalarPos(u8, slice, q1 + 1, '"') orelse return null;
    return slice[q1 + 1 .. q2];
}

fn run(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const stdout = std.Io.File.stdout();
    if (args.len == 1 or eq(args[1], "--help")) return stdout.writeStreamingAll(init.io, usage);
    const cmd = args[1];
    if (eq(cmd, "new") and args.len >= 3) {
        const new_cmd = @import("new.zig");
        const options = try new_cmd.parseOptions(args[3..]);
        try new_cmd.generate(init, args[2], options);
        const next_steps = switch (options.template) {
            .mvc, .auth => "bazig migrate\nbazig serve\n",
            .web => "bazig migrate:fresh --seed\nbazig serve\n",
            .vue => if (options.auth) "bazig migrate\nnpm ci\nbazig dev\n" else "npm ci\nbazig dev\n",
            .minimal, .api => "bazig serve\n",
        };
        if (eq(args[2], ".")) {
            return stdout.writeStreamingAll(init.io, try std.fmt.allocPrint(init.arena.allocator(), "Created project in current directory\n{s}", .{next_steps}));
        }
        return stdout.writeStreamingAll(init.io, try std.fmt.allocPrint(init.arena.allocator(), "Created {s}\ncd {s}\n{s}", .{
            args[2],
            args[2],
            next_steps,
        }));
    }
    if (!eq(cmd, "--version")) warnVersionMismatch(init);
    if (std.mem.startsWith(u8, cmd, "make:")) return make.run(init, cmd, args[2..]);
    if (eq(cmd, "deploy:check") and args.len == 2) return @import("deploy_check.zig").run(init);
    if (eq(cmd, "lang:check")) return langCheck(init, args[2..]);
    const generators = [_][4][]const u8{
        .{ "openapi:generate", "openapi", "--output=", "openapi-output" },
        .{ "openapi:check", "openapi-check", "--output=", "openapi-output" },
        .{ "openapi:diff", "openapi-diff", "--against=", "openapi-output" },
        .{ "client:generate", "client", "--output=", "client-output" },
        .{ "client:check", "client-check", "--output=", "client-output" },
    };
    for (generators) |g| if (eq(cmd, g[0]) and args.len <= 3) {
        if (args.len == 2) return zigBuild(init, &.{ "zig", "build", g[1] });
        if (!std.mem.startsWith(u8, args[2], g[2]) or args[2].len == g[2].len) return error.InvalidArguments;
        const option = try std.fmt.allocPrint(init.arena.allocator(), "-D{s}={s}", .{ g[3], args[2][g[2].len..] });
        return zigBuild(init, &.{ "zig", "build", g[1], option });
    };
    for (app_commands) |name| if (eq(cmd, name) and args.len <= 3) {
        var argv: [6][]const u8 = .{ "zig", "build", "run", "--", cmd, "" };
        if (args.len == 3) argv[5] = args[2];
        return zigBuild(init, argv[0 .. args.len + 3]);
    };
    if (eq(cmd, "serve")) return @import("serve.zig").serve(init, args[2..]);
    if (eq(cmd, "dev")) return @import("dev.zig").dev(init, args[2..]);
    if (eq(cmd, "build")) return @import("release.zig").run(init, args[2..]);
    if (args.len == 2) {
        if (eq(cmd, "--version")) return stdout.writeStreamingAll(init.io, "Bazig " ++ bazig.version ++ "\n");
        if (eq(cmd, "routes") or eq(cmd, "test")) return zigBuild(init, &.{ "zig", "build", cmd });
    }
    try stdout.writeStreamingAll(init.io, usage);
    return error.InvalidArguments;
}
