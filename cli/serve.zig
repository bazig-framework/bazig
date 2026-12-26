//! Alternate install prefixes so a running Windows executable never has to be replaced while the
//! next build links.
const std = @import("std");
const bazig = @import("bazig");
const Io = std.Io;
const Child = std.process.Child;
const Allocator = std.mem.Allocator;

pub const prefixes = [_][]const u8{ "zig-out/dev-a", "zig-out/dev-b" };
pub const exe_suffix = if (@import("builtin").os.tag == .windows) ".exe" else "";

pub const Snapshot = struct {
    all: u64,
    backend: u64,
};

fn stamp(io: Io, dir: Io.Dir, name: []const u8, path: []const u8) !u64 {
    const stat = dir.statFile(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    const time = stat.mtime.toNanoseconds();
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(stat.size, path), std.mem.asBytes(&time));
}

/// Builds write into the `skip` prefixes, so watching them would make every build trigger the next one.
fn walkDir(gpa: Allocator, io: Io, cwd: Io.Dir, name: []const u8, skip: []const []const u8) !u64 {
    var dir = cwd.openDir(io, name, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var hash: u64 = 0;
    const tag = std.hash.Wyhash.hash(0, name);
    files: while (try walker.next(io)) |file| {
        if (file.kind != .file) continue;
        for (skip) |prefix| if (std.mem.startsWith(u8, file.path, prefix)) continue :files;
        hash ^= try stamp(io, file.dir, file.basename, file.path) ^ tag;
    }
    return hash;
}

pub fn takeSnapshot(gpa: Allocator, io: Io, watch_all_resources: bool) !Snapshot {
    const cwd = Io.Dir.cwd();
    var backend: u64 = 0;
    for ([_][]const u8{ "build.zig", "build.zig.zon" }) |name|
        backend ^= try stamp(io, cwd, name, name);
    backend ^= try walkDir(gpa, io, cwd, "src", &.{ "generated/", "generated\\" });

    var all = backend;
    all ^= try stamp(io, cwd, ".env", ".env");
    all ^= try walkDir(gpa, io, cwd, "database", &.{});
    if (watch_all_resources) {
        all ^= try walkDir(gpa, io, cwd, "resources", &.{ "js/generated/", "js\\generated\\" });
    } else {
        all ^= try walkDir(gpa, io, cwd, "resources/views", &.{});
        all ^= try walkDir(gpa, io, cwd, "resources/lang", &.{});
    }
    return .{ .all = all, .backend = backend };
}

pub fn watchShutdown(io: Io, done: *Io.Event) void {
    defer done.set(io);
    bazig.shutdown.wait(io, .{ .stdin = true }) catch {};
}

const win_api = if (@import("builtin").os.tag == .windows) struct {
    const HANDLE = std.os.windows.HANDLE;
    const BOOL = std.os.windows.BOOL;
    const UINT = c_uint;
    extern "kernel32" fn CreateJobObjectW(lpJobAttributes: ?*anyopaque, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn AssignProcessToJobObject(hJob: HANDLE, hProcess: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn TerminateJobObject(hJob: HANDLE, uExitCode: UINT) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
} else struct {};

/// Tracks a child and all its grandchildren on Windows so interruption kills the entire tree.
pub const ProcessTree = struct {
    job: if (@import("builtin").os.tag == .windows) ?std.os.windows.HANDLE else void = if (@import("builtin").os.tag == .windows) null else {},

    pub fn attach(child: *const Child) ProcessTree {
        if (@import("builtin").os.tag == .windows) {
            if (child.id) |proc| {
                if (win_api.CreateJobObjectW(null, null)) |job| {
                    if (win_api.AssignProcessToJobObject(job, proc) != .FALSE) {
                        return .{ .job = job };
                    }
                    _ = win_api.CloseHandle(job);
                }
            }
            return .{ .job = null };
        }
        return .{};
    }

    pub fn terminate(self: *ProcessTree) void {
        if (@import("builtin").os.tag == .windows) {
            if (self.job) |job| _ = win_api.TerminateJobObject(job, 1);
        }
    }

    pub fn deinit(self: *ProcessTree) void {
        if (@import("builtin").os.tag == .windows) {
            if (self.job) |job| {
                _ = win_api.CloseHandle(job);
                self.job = null;
            }
        }
    }
};

pub fn waitChildTask(io: Io, child: *Child, exited: *Io.Event) Child.WaitError!Child.Term {
    defer exited.set(io);
    const id = child.id;
    return child.wait(io) catch |err| {
        // Zig 0.17.1 clears the Linux PID on cancellation without reaping it.
        if (@import("builtin").os.tag == .linux and err == error.Canceled) child.id = id;
        return err;
    };
}

pub fn runInterruptible(io: Io, options: std.process.SpawnOptions, done: *Io.Event) !?Child.Term {
    if (done.isSet()) return null;
    var child = try std.process.spawn(io, options);
    var tree = ProcessTree.attach(&child);
    defer tree.deinit();
    defer {
        tree.terminate();
        child.kill(io);
    }
    var exited: Io.Event = .unset;
    var waiter = try io.concurrent(waitChildTask, .{ io, &child, &exited });
    while (!done.isSet() and !exited.isSet()) {
        exited.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => {
                tree.terminate();
                _ = waiter.cancel(io) catch {};
                return null;
            },
        };
    }
    if (!exited.isSet()) {
        tree.terminate();
        _ = waiter.cancel(io) catch {};
        child.kill(io);
        return null;
    }
    return waiter.await(io) catch |err| switch (err) {
        error.Canceled => return null,
        else => return err,
    };
}

pub fn stopChild(io: Io, current: *?Child, grace_ms: u32) void {
    if (current.*) |*child| {
        if (child.stdin) |pipe| {
            pipe.close(io);
            child.stdin = null;
        }
        var exited: Io.Event = .unset;
        if (io.concurrent(waitChildTask, .{ io, child, &exited })) |w| {
            var waiter = w;
            exited.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(grace_ms), .clock = .awake } }) catch {};
            if (exited.isSet()) {
                _ = waiter.await(io) catch {
                    child.kill(io);
                };
            } else {
                _ = waiter.cancel(io) catch {};
                child.kill(io);
            }
        } else |_| {
            _ = child.wait(io) catch child.kill(io);
        }
        current.* = null;
    }
}

pub fn prepareChildEnv(
    init: std.process.Init,
    token: []const u8,
    vite_url: ?[]const u8,
    dev_mode: ?[]const u8,
    pinned_port: ?u16,
) !std.process.Environ.Map {
    var env = try init.environ_map.clone(init.gpa);
    errdefer env.deinit();
    var merged = try bazig.Config.loadEnv(init);
    defer merged.deinit();
    if (merged.get("APP_ENV") == null) try env.put("APP_ENV", "development");
    try env.put("BAZIG_DEV_RELOAD", "1");
    try env.put("BAZIG_DEV_TOKEN", token);
    if (vite_url) |url| try env.put("BAZIG_VITE_URL", url);
    if (dev_mode) |mode| try env.put("BAZIG_DEV_MODE", mode);
    if (pinned_port) |port| {
        var port_buf: [16]u8 = undefined;
        try env.put("APP_PORT", std.fmt.bufPrint(&port_buf, "{d}", .{port}) catch unreachable);
    }
    return env;
}

pub fn nextToken(buf: *[32]u8, seed: u32, generation: *u64) []const u8 {
    generation.* += 1;
    return std.fmt.bufPrint(buf, "{x}-{d}", .{ seed, generation.* }) catch unreachable;
}

/// Each build gets an empty install directory. A previous binary may have a different name.
pub const BuildDirs = struct {
    paths: [2]?[]u8 = @splat(null),
    next: u1 = 0,

    fn clear(dirs: *BuildDirs, init: std.process.Init, index: u1) void {
        const path = dirs.paths[index] orelse return;
        Io.Dir.cwd().deleteTree(init.io, path) catch |err| std.log.warn("could not remove {s}: {t}", .{ path, err });
        init.gpa.free(path);
        dirs.paths[index] = null;
    }

    pub fn deinit(dirs: *BuildDirs, init: std.process.Init) void {
        dirs.clear(init, 0);
        dirs.clear(init, 1);
    }

    fn fresh(dirs: *BuildDirs, init: std.process.Init) ![]const u8 {
        dirs.clear(init, dirs.next);
        const base = prefixes[dirs.next];
        try Io.Dir.cwd().createDirPath(init.io, base);
        var id: u64 = undefined;
        init.io.random(std.mem.asBytes(&id));
        const path = try std.fmt.allocPrint(init.gpa, "{s}/{x}", .{ base, id });
        errdefer init.gpa.free(path);
        try Io.Dir.cwd().createDir(init.io, path, .default_dir);
        dirs.paths[dirs.next] = path;
        return path;
    }
};

pub fn buildApp(
    init: std.process.Init,
    dirs: *BuildDirs,
    regenerate_client: bool,
    backend_changed: bool,
    done: *Io.Event,
    prefix_label: []const u8,
) !?[]u8 {
    const io = init.io;
    _ = bazig.Config.load(init) catch |err| {
        std.debug.print("{s}bazig: configuration error {t}. Check .env and process variables.\n", .{ prefix_label, err });
        return null;
    };
    const prefix = try dirs.fresh(init);
    const build_term = try runInterruptible(io, .{
        .argv = &.{ "zig", "build", "--prefix", prefix },
        .stdin = .ignore,
    }, done) orelse return null;
    if (!build_term.success()) {
        std.debug.print("{s}bazig: build failed. Waiting for edits.\n", .{prefix_label});
        return null;
    }
    if (regenerate_client and backend_changed) {
        const client_term = try runInterruptible(io, .{
            .argv = &.{ "zig", "build", "client" },
            .stdin = .ignore,
        }, done) orelse return null;
        if (!client_term.success()) {
            std.debug.print("{s}bazig: client regeneration failed. Waiting for edits.\n", .{prefix_label});
            return null;
        }
    }
    const path = findExecutable(init.gpa, io, prefix, prefix_label) catch |err| switch (err) {
        error.MultipleExecutables, error.FileNotFound => return null,
        else => return err,
    };
    dirs.next ^= 1;
    return path;
}

fn findExecutable(gpa: std.mem.Allocator, io: Io, prefix: []const u8, prefix_label: []const u8) ![]u8 {
    const bin_rel = try std.fmt.allocPrint(gpa, "{s}/bin", .{prefix});
    defer gpa.free(bin_rel);
    var bin_dir = Io.Dir.cwd().openDir(io, bin_rel, .{ .iterate = true }) catch |err| {
        std.debug.print("{s}bazig: missing build output directory {s} ({t})\n", .{ prefix_label, bin_rel, err });
        return err;
    };
    defer bin_dir.close(io);
    var chosen: ?[]u8 = null;
    errdefer if (chosen) |c| gpa.free(c);
    var it = bin_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or entry.name.len == 0 or entry.name[0] == '.') continue;
        if (exe_suffix.len > 0) {
            if (!std.ascii.endsWithIgnoreCase(entry.name, exe_suffix)) continue;
        } else {
            bin_dir.access(io, entry.name, .{ .execute = true }) catch |err| switch (err) {
                error.AccessDenied, error.PermissionDenied => continue,
                else => return err,
            };
        }
        if (chosen != null) {
            std.debug.print("{s}bazig: multiple executables found in {s}\n", .{ prefix_label, bin_rel });
            return error.MultipleExecutables;
        }
        chosen = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ bin_rel, entry.name });
    }
    if (chosen) |path| return path;
    std.debug.print("{s}bazig: no executable found in {s}\n", .{ prefix_label, bin_rel });
    return error.FileNotFound;
}

pub fn serve(init: std.process.Init, flags: []const []const u8) !void {
    const io = init.io;
    var regenerate_client = std.mem.eql(u8, init.environ_map.get("BAZIG_DEV_CLIENT") orelse "", "1");
    for (flags) |flag| {
        if (std.mem.eql(u8, flag, "--client")) {
            regenerate_client = true;
        } else return error.InvalidArguments;
    }
    try Io.Dir.cwd().access(io, "build.zig.zon", .{});

    var dirs: BuildDirs = .{};
    defer dirs.deinit(init);
    var current: ?Child = null;
    defer stopChild(io, &current, 5000);
    var done: Io.Event = .unset;
    var input = try io.concurrent(watchShutdown, .{ io, &done });
    // Zig cancels the blocked stdin read itself; a CancelIoEx here could block on Windows.
    defer input.cancel(io);

    var seed: u32 = undefined;
    io.random(std.mem.asBytes(&seed));
    var generation: u64 = 0;
    var last: ?Snapshot = null;
    std.debug.print("bazig: watching src, database, resources, build files and .env. Press Enter to stop.\n", .{});
    while (!done.isSet()) {
        const snap = try takeSnapshot(init.gpa, io, true);
        if (last == null or last.?.all != snap.all) {
            const backend_changed = last == null or last.?.backend != snap.backend;
            last = snap;
            if (try buildApp(init, &dirs, regenerate_client, backend_changed, &done, "")) |path| {
                defer init.gpa.free(path);
                if (done.isSet()) break;
                var tok_buf: [32]u8 = undefined;
                const token = nextToken(&tok_buf, seed, &generation);
                var env = try prepareChildEnv(init, token, null, null, null);
                defer env.deinit();
                stopChild(io, &current, 5000);
                current = try std.process.spawn(io, .{ .argv = &.{path}, .stdin = .pipe, .environ_map = &env });
                if (regenerate_client and backend_changed) last = try takeSnapshot(init.gpa, io, true);
            }
        }
        done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(250), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => return err,
        };
    }
}
