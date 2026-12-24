const std = @import("std");
const bazig = @import("bazig");
const assets = @import("bazig_assets");
const dev = @import("dev.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

fn runCommand(io: Io, argv: []const []const u8) !void {
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore });
    defer child.kill(io);
    if (!(try child.wait(io)).success()) return error.BuildFailed;
}

fn isCompiledResource(rel: []const u8) bool {
    for ([_][]const u8{ "views/", "lang/", "js/generated/" }) |prefix| {
        if (std.mem.startsWith(u8, rel, prefix)) return true;
    }
    return false;
}

fn buildNativeAssets(gpa: Allocator, io: Io) !void {
    const cwd = Dir.cwd();
    var resources = cwd.openDir(io, "resources", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer resources.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var walker = try resources.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const normalized = try gpa.dupe(u8, entry.path);
        errdefer gpa.free(normalized);
        std.mem.replaceScalar(u8, normalized, '\\', '/');
        if (isCompiledResource(normalized) or !assets.valid(normalized) or assets.mime(normalized) == null) {
            gpa.free(normalized);
            continue;
        }
        try names.append(gpa, normalized);
    }
    if (names.items.len == 0) return;

    try cwd.createDirPath(io, "public/build");
    var dest = try cwd.openDir(io, "public/build", .{});
    defer dest.close(io);
    var manifest = try assets.build(gpa, io, resources, dest, names.items, 64 * 1024 * 1024);
    manifest.deinit();
}

fn buildFrontend(gpa: Allocator, io: Io, env: *const std.process.Environ.Map) !void {
    const cmd = try dev.resolveVite(io, env, .build, "127.0.0.1", "5173");
    try runCommand(io, cmd.slice());

    const cwd = Dir.cwd();
    var build_dir = cwd.openDir(io, "public/build", .{}) catch {
        std.debug.print("bazig: frontend build did not create public/build.\n", .{});
        return error.MissingFrontendOutput;
    };
    defer build_dir.close(io);

    if (assets.ViteManifest.load(gpa, io, build_dir, assets.ViteManifest.max_bytes)) |loaded| {
        var m = loaded;
        m.deinit();
        return;
    } else |err| switch (err) {
        error.FileNotFound => {
            build_dir.access(io, "index.html", .{}) catch {
                std.debug.print("bazig: frontend build produced neither a Vite manifest nor public/build/index.html.\n", .{});
                return error.MissingFrontendOutput;
            };
        },
        else => {
            std.debug.print("bazig: invalid Vite manifest in public/build: {t}\n", .{err});
            return err;
        },
    }
}

fn copyTree(gpa: Allocator, io: Io, src_root: Dir, dest_root: Dir) !void {
    var walker = try src_root.walk(gpa);
    defer walker.deinit();
    var buf: [64 * 1024]u8 = undefined;
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => try dest_root.createDirPath(io, entry.path),
            .file => {
                if (std.fs.path.dirname(entry.path)) |parent| try dest_root.createDirPath(io, parent);
                const src = try entry.dir.openFile(io, entry.basename, .{ .follow_symlinks = false });
                defer src.close(io);
                const stat = try src.stat(io);
                if (stat.kind != .file) continue;
                const dst = try dest_root.createFile(io, entry.path, .{ .truncate = true });
                defer dst.close(io);
                var offset: u64 = 0;
                while (offset < stat.size) {
                    const n = try src.readPositional(io, &.{&buf}, offset);
                    if (n == 0) break;
                    try dst.writePositionalAll(io, buf[0..n], offset);
                    offset += n;
                }
            },
            else => {},
        }
    }
}

pub fn run(init: std.process.Init, flags: []const []const u8) !void {
    const io = init.io;
    const cwd = Dir.cwd();
    try cwd.access(io, "build.zig.zon", .{});

    var release = false;
    var optimize: ?[]const u8 = null;
    var prefix: []const u8 = "zig-out";
    var target: ?[]const u8 = null;

    for (flags) |flag| {
        if (std.mem.eql(u8, flag, "--release")) {
            release = true;
        } else if (std.mem.startsWith(u8, flag, "--optimize=")) {
            const val = flag["--optimize=".len..];
            if (std.mem.eql(u8, val, "safe") or std.mem.eql(u8, val, "ReleaseSafe")) {
                optimize = "ReleaseSafe";
            } else if (std.mem.eql(u8, val, "fast") or std.mem.eql(u8, val, "ReleaseFast")) {
                optimize = "ReleaseFast";
            } else if (std.mem.eql(u8, val, "small") or std.mem.eql(u8, val, "ReleaseSmall")) {
                optimize = "ReleaseSmall";
            } else if (std.mem.eql(u8, val, "debug") or std.mem.eql(u8, val, "Debug")) {
                optimize = "Debug";
            } else return error.InvalidArguments;
        } else if (std.mem.startsWith(u8, flag, "--prefix=") and flag.len > "--prefix=".len) {
            prefix = flag["--prefix=".len..];
        } else if (std.mem.startsWith(u8, flag, "--target=") and flag.len > "--target=".len) {
            target = flag["--target=".len..];
        } else return error.InvalidArguments;
    }

    const opt = optimize orelse if (release) "ReleaseSafe" else "Debug";
    if (release) {
        const has_pkg = if (cwd.access(io, "package.json", .{})) |_| true else |_| false;
        if (has_pkg) {
            var env = try bazig.Config.loadEnv(init);
            defer env.deinit();
            try buildFrontend(init.gpa, io, &env);
        } else {
            try buildNativeAssets(init.gpa, io);
        }
    }

    var argv_buf: [8][]const u8 = undefined;
    var argc: usize = 0;
    argv_buf[argc] = "zig";
    argc += 1;
    argv_buf[argc] = "build";
    argc += 1;
    const opt_flag = try std.fmt.allocPrint(init.arena.allocator(), "-Doptimize={s}", .{opt});
    argv_buf[argc] = opt_flag;
    argc += 1;
    argv_buf[argc] = "--prefix";
    argc += 1;
    argv_buf[argc] = prefix;
    argc += 1;
    if (target) |t| {
        argv_buf[argc] = try std.fmt.allocPrint(init.arena.allocator(), "-Dtarget={s}", .{t});
        argc += 1;
    }
    try runCommand(io, argv_buf[0..argc]);

    if (release) {
        if (cwd.openDir(io, "public", .{ .iterate = true })) |pub_dir| {
            var src_pub = pub_dir;
            defer src_pub.close(io);
            const dest_path = try std.fmt.allocPrint(init.arena.allocator(), "{s}/public", .{prefix});
            try cwd.createDirPath(io, dest_path);
            var dest_pub = try cwd.openDir(io, dest_path, .{});
            defer dest_pub.close(io);
            try copyTree(init.gpa, io, src_pub, dest_pub);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }

    const summary = try std.fmt.allocPrint(init.arena.allocator(), "bazig: built {s} in {s}\n", .{ opt, prefix });
    try Io.File.stdout().writeStreamingAll(io, summary);
}
