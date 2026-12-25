const std = @import("std");
const builtin = @import("builtin");
const bazig = @import("bazig");
const serve = @import("serve.zig");
const Io = std.Io;
const Child = std.process.Child;
const Allocator = std.mem.Allocator;

pub const Mode = enum { backend, spa };

pub const ViteCommand = struct {
    argv: [8][]const u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const ViteCommand) []const []const u8 {
        return self.argv[0..self.len];
    }
};

/// A `package.json` can also exist for other tools, such as browser tests.
pub fn usesVite(arena: Allocator, io: Io) !bool {
    const package = Io.Dir.cwd().readFileAlloc(io, "package.json", arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return std.mem.find(u8, package, "vite") != null;
}

/// Prefers direct `node <vite.js>` so child termination kills Node cleanly on Windows and POSIX.
pub fn resolveVite(
    io: Io,
    env: *const std.process.Environ.Map,
    action: enum { dev, build },
    host: []const u8,
    port: []const u8,
) !ViteCommand {
    const cwd = Io.Dir.cwd();
    var cmd: ViteCommand = .{};
    const bin = env.get("BAZIG_VITE_BIN") orelse blk: {
        if (cwd.access(io, "node_modules/vite/bin/vite.js", .{})) |_| {
            break :blk "node_modules/vite/bin/vite.js";
        } else |_| {}
        cwd.access(io, "node_modules", .{}) catch {
            std.debug.print("bazig: frontend dependencies are not installed; run npm install first.\n", .{});
            return error.MissingNodeModules;
        };
        const npm = if (builtin.os.tag == .windows) "npm.cmd" else "npm";
        switch (action) {
            .dev => {
                cmd.argv = .{ npm, "run", "dev", "--", "--host", host, "--port", port };
                cmd.len = 8;
            },
            .build => {
                cmd.argv[0..3].* = .{ npm, "run", "build" };
                cmd.len = 3;
            },
        }
        return cmd;
    };
    switch (action) {
        .dev => {
            cmd.argv[0..7].* = .{ "node", bin, "--host", host, "--port", port, "--strictPort" };
            cmd.len = 7;
        },
        .build => {
            cmd.argv[0..3].* = .{ "node", bin, "build" };
            cmd.len = 3;
        },
    }
    return cmd;
}

const LogSink = struct {
    mutex: Io.Mutex = .init,

    fn writeLine(self: *LogSink, io: Io, prefix: []const u8, line: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const out = Io.File.stdout();
        var buf: [4200]u8 = undefined;
        const formatted = std.fmt.bufPrint(&buf, "{s}{s}\n", .{ prefix, line }) catch return;
        out.writeStreamingAll(io, formatted) catch {};
    }
};

const ReadyCapture = struct {
    mutex: Io.Mutex = .init,
    event: Io.Event = .unset,
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn capture(self: *ReadyCapture, io: Io, line: []const u8) void {
        if (self.event.isSet()) return;
        if (!std.mem.startsWith(u8, line, "http://") and !std.mem.startsWith(u8, line, "https://")) return;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > self.buf.len) return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.len == 0) {
            @memcpy(self.buf[0..trimmed.len], trimmed);
            self.len = trimmed.len;
            self.event.set(io);
        }
    }

    fn url(self: *const ReadyCapture) []const u8 {
        return self.buf[0..self.len];
    }
};

fn forwardPipe(
    io: Io,
    file: Io.File,
    sink: *LogSink,
    prefix: []const u8,
    ready: ?*ReadyCapture,
    eof: ?*Io.Event,
) void {
    defer {
        file.close(io);
        if (eof) |ev| ev.set(io);
    }
    var read_buf: [1024]u8 = undefined;
    var reader = file.readerStreaming(io, &read_buf);
    var line_buf: [4096]u8 = undefined;
    var line_len: usize = 0;
    while (true) {
        const byte = reader.interface.takeByte() catch break;
        if (byte == '\n') {
            const line = std.mem.trimEnd(u8, line_buf[0..line_len], "\r");
            if (ready) |r| r.capture(io, line);
            sink.writeLine(io, prefix, line);
            line_len = 0;
        } else if (line_len < line_buf.len) {
            line_buf[line_len] = byte;
            line_len += 1;
        }
    }
    if (line_len > 0) {
        const line = std.mem.trimEnd(u8, line_buf[0..line_len], "\r");
        if (ready) |r| r.capture(io, line);
        sink.writeLine(io, prefix, line);
    }
}

const RunningBackend = struct {
    child: ?Child = null,
    out_task: ?Io.Future(void) = null,
    err_task: ?Io.Future(void) = null,
    ready: ReadyCapture = .{},
    stdout_eof: Io.Event = .unset,

    fn stop(self: *RunningBackend, io: Io) void {
        serve.stopChild(io, &self.child, 5000);
        if (self.out_task) |*task| {
            task.await(io);
            self.out_task = null;
        }
        if (self.err_task) |*task| {
            task.await(io);
            self.err_task = null;
        }
    }

    fn start(
        self: *RunningBackend,
        io: Io,
        path: []const u8,
        env: *const std.process.Environ.Map,
        sink: *LogSink,
    ) !void {
        self.stop(io);
        self.ready = .{};
        self.stdout_eof = .unset;
        self.child = try std.process.spawn(io, .{
            .argv = &.{path},
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .environ_map = env,
        });
        errdefer self.stop(io);
        const child = &self.child.?;
        const out_file = child.stdout.?;
        child.stdout = null;
        const err_file = child.stderr.?;
        child.stderr = null;
        self.out_task = try io.concurrent(forwardPipe, .{ io, out_file, sink, "[bazig] ", &self.ready, &self.stdout_eof });
        self.err_task = try io.concurrent(forwardPipe, .{ io, err_file, sink, "[bazig] ", null, null });
    }

    fn waitReady(self: *RunningBackend, io: Io, done: *Io.Event) !?[]const u8 {
        while (!self.ready.event.isSet() and !self.stdout_eof.isSet() and !done.isSet()) {
            self.ready.event.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return null,
            };
        }
        if (done.isSet()) return null;
        if (!self.ready.event.isSet()) return error.BackendFailed;
        return self.ready.url();
    }
};

fn probeTcp(io: Io, host: []const u8, port: u16) bool {
    const literal = if (std.mem.eql(u8, host, "localhost")) "127.0.0.1" else host;
    const addr = Io.net.IpAddress.parse(literal, port) catch return false;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return false;
    stream.close(io);
    return true;
}

fn parseUrlPort(url: []const u8) ?u16 {
    const uri = std.Uri.parse(url) catch return null;
    return uri.port;
}

pub fn dev(init: std.process.Init, flags: []const []const u8) !void {
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.access(io, "build.zig.zon", .{});
    if (!try usesVite(init.arena.allocator(), io)) {
        std.debug.print("bazig: no package.json with Vite; use bazig serve for projects without a Vite frontend.\n", .{});
        return error.MissingVite;
    }

    var merged_env = try bazig.Config.loadEnv(init);
    defer merged_env.deinit();

    var explicit_mode: ?Mode = null;
    var regenerate_client = std.mem.eql(u8, merged_env.get("BAZIG_DEV_CLIENT") orelse "", "1");
    var vite_host: []const u8 = merged_env.get("VITE_HOST") orelse "127.0.0.1";
    var vite_port_str: []const u8 = merged_env.get("VITE_PORT") orelse "5173";

    for (flags) |flag| {
        if (std.mem.eql(u8, flag, "--spa")) {
            explicit_mode = .spa;
        } else if (std.mem.eql(u8, flag, "--backend")) {
            explicit_mode = .backend;
        } else if (std.mem.eql(u8, flag, "--client")) {
            regenerate_client = true;
        } else if (std.mem.startsWith(u8, flag, "--vite-host=") and flag.len > "--vite-host=".len) {
            vite_host = flag["--vite-host=".len..];
        } else if (std.mem.startsWith(u8, flag, "--vite-port=") and flag.len > "--vite-port=".len) {
            vite_port_str = flag["--vite-port=".len..];
        } else return error.InvalidArguments;
    }

    const vite_port = std.fmt.parseInt(u16, vite_port_str, 10) catch return error.InvalidPort;
    if (vite_port == 0) return error.InvalidPort;
    const mode: Mode = explicit_mode orelse blk: {
        if (cwd.access(io, "index.html", .{})) |_| break :blk .spa else |_| break :blk .backend;
    };

    const vite_cmd = try resolveVite(io, &merged_env, .dev, vite_host, vite_port_str);

    const vite_url = try std.fmt.allocPrint(init.gpa, "http://{s}:{d}", .{ vite_host, vite_port });
    defer init.gpa.free(vite_url);

    var sink: LogSink = .{};
    var done: Io.Event = .unset;
    var input = try io.concurrent(serve.watchShutdown, .{ io, &done });
    defer input.cancel(io);

    var backend: RunningBackend = .{};
    defer backend.stop(io);

    var vite_child: ?Child = null;
    var vite_tree: serve.ProcessTree = .{};
    var vite_stdin: ?Io.File = null;
    var vite_out_task: ?Io.Future(void) = null;
    var vite_err_task: ?Io.Future(void) = null;
    var vite_wait_task: ?Io.Future(Child.WaitError!Child.Term) = null;
    var vite_exited: Io.Event = .unset;
    defer {
        if (vite_child) |*vc| {
            if (vite_stdin) |pipe| pipe.close(io);
            vite_exited.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(1500), .clock = .awake } }) catch {};
            if (!vite_exited.isSet()) {
                vite_tree.terminate();
                if (vite_wait_task) |*wt| {
                    _ = wt.cancel(io) catch {};
                    vite_wait_task = null;
                }
                vc.kill(io);
            } else if (vite_wait_task) |*wt| {
                _ = wt.await(io) catch {};
                vite_wait_task = null;
            }
            vite_tree.deinit();
            vite_child = null;
        }
        if (vite_out_task) |*t| t.await(io);
        if (vite_err_task) |*t| t.await(io);
    }

    var seed: u32 = undefined;
    io.random(std.mem.asBytes(&seed));
    var generation: u64 = 0;
    var next: u1 = 0;
    var pinned_port: ?u16 = null;
    var backend_url_buf: [256]u8 = undefined;
    var backend_url_len: usize = 0;
    var last: ?serve.Snapshot = null;

    sink.writeLine(io, "", "bazig: starting development servers. Press Enter to stop.");

    while (!done.isSet() and backend_url_len == 0) {
        const snap = try serve.takeSnapshot(init.gpa, io, false);
        if (last == null or last.?.all != snap.all) {
            const backend_changed = last == null or last.?.backend != snap.backend;
            last = snap;
            if (try serve.buildApp(init, next, regenerate_client, backend_changed, &done, "[bazig] ")) |path| {
                defer init.gpa.free(path);
                if (done.isSet()) return;
                var tok_buf: [32]u8 = undefined;
                const token = serve.nextToken(&tok_buf, seed, &generation);
                var env = try serve.prepareChildEnv(
                    init,
                    token,
                    if (mode == .backend) vite_url else null,
                    @tagName(mode),
                    pinned_port,
                );
                defer env.deinit();
                try backend.start(io, path, &env, &sink);
                const ready_url = (try backend.waitReady(io, &done)) orelse return;
                @memcpy(backend_url_buf[0..ready_url.len], ready_url);
                backend_url_len = ready_url.len;
                pinned_port = parseUrlPort(ready_url);
                next ^= 1;
                if (regenerate_client and backend_changed) last = try serve.takeSnapshot(init.gpa, io, false);
            }
        }
        if (backend_url_len == 0 and !done.isSet()) {
            done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(250), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return,
            };
        }
    }
    if (done.isSet()) return;

    const backend_url = backend_url_buf[0..backend_url_len];
    var vite_env = try init.environ_map.clone(init.gpa);
    defer vite_env.deinit();
    try vite_env.put("BAZIG_BACKEND_URL", backend_url);
    try vite_env.put("BAZIG_DEV_MODE", @tagName(mode));
    try vite_env.put("VITE_HOST", vite_host);
    try vite_env.put("VITE_PORT", vite_port_str);

    vite_child = try std.process.spawn(io, .{
        .argv = vite_cmd.slice(),
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .environ_map = &vite_env,
    });
    const vc = &vite_child.?;
    vite_tree = serve.ProcessTree.attach(vc);
    vite_stdin = vc.stdin;
    vc.stdin = null;
    const v_out = vc.stdout.?;
    vc.stdout = null;
    const v_err = vc.stderr.?;
    vc.stderr = null;
    vite_out_task = try io.concurrent(forwardPipe, .{ io, v_out, &sink, "[vite] ", null, null });
    vite_err_task = try io.concurrent(forwardPipe, .{ io, v_err, &sink, "[vite] ", null, null });
    vite_wait_task = try io.concurrent(serve.waitChildTask, .{ io, vc, &vite_exited });

    var vite_ready = false;
    while (!done.isSet() and !vite_exited.isSet()) {
        if (probeTcp(io, vite_host, vite_port)) {
            vite_ready = true;
            break;
        }
        vite_exited.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => return,
        };
    }
    if (done.isSet()) return;
    if (!vite_ready) {
        std.debug.print("bazig: vite stopped before becoming ready.\n", .{});
        return error.ViteFailed;
    }

    var banner_buf: [512]u8 = undefined;
    const banner = switch (mode) {
        .backend => std.fmt.bufPrint(&banner_buf, "bazig: ready at {s} (vite {s})", .{ backend_url, vite_url }) catch unreachable,
        .spa => std.fmt.bufPrint(&banner_buf, "bazig: ready at {s} (proxy -> {s})", .{ vite_url, backend_url }) catch unreachable,
    };
    sink.writeLine(io, "", banner);

    while (!done.isSet() and !vite_exited.isSet()) {
        const snap = try serve.takeSnapshot(init.gpa, io, false);
        if (last == null or last.?.all != snap.all) {
            const backend_changed = last == null or last.?.backend != snap.backend;
            last = snap;
            if (try serve.buildApp(init, next, regenerate_client, backend_changed, &done, "[bazig] ")) |path| {
                defer init.gpa.free(path);
                if (done.isSet() or vite_exited.isSet()) break;
                var tok_buf: [32]u8 = undefined;
                const token = serve.nextToken(&tok_buf, seed, &generation);
                var env = try serve.prepareChildEnv(
                    init,
                    token,
                    if (mode == .backend) vite_url else null,
                    @tagName(mode),
                    pinned_port,
                );
                defer env.deinit();
                try backend.start(io, path, &env, &sink);
                _ = try backend.waitReady(io, &done);
                next ^= 1;
                if (regenerate_client and backend_changed) last = try serve.takeSnapshot(init.gpa, io, false);
            }
        }
        done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(250), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => return,
        };
    }

    if (vite_exited.isSet() and !done.isSet()) {
        std.debug.print("bazig: vite stopped unexpectedly.\n", .{});
        return error.ViteFailed;
    }
}
