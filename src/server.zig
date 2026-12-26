const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Application = @import("application.zig");
const Workspace = @import("workspace.zig");
const transport = @import("http.zig");
const sse = @import("sse.zig");
const Registry = @import("metrics.zig").Registry;
const Server = @This();
const linux = @import("builtin").os.tag == .linux;
const tls_enabled = linux and @import("build_options").tls_openssl;
const multipart = @import("multipart.zig");
const Poll = if (linux) @import("epoll.zig") else void;
const Tls = if (tls_enabled) @import("tls.zig") else void;

app: *const Application,
io: Io,
listener: net.Server,
slots: []Slot,
worker_futures: []?WorkerFuture = &.{},
epoll_futures: if (linux) []?EpollFuture else void = if (linux) &.{} else {},
tls: if (tls_enabled) ?Tls.Context else void = if (tls_enabled) null else {},
start_ts: Io.Timestamp = .zero,
sup_mutex: Io.Mutex = .init,
sup_wake: Io.Condition = .init,
sup_waiting_ns: std.atomic.Value(i64) = .init(0),
tasks: Io.Group = .init,
ready: Io.Event = .unset,
stopping: Io.Event = .unset,
mutex: Io.Mutex = .init,
streams: ?*sse.Pool = null,
stream_loop: Io.Future(@typeInfo(@TypeOf(sse.Pool.run)).@"fn".return_type.?) = undefined,
metrics_listener: ?net.Server = null,
metrics_registry: ?*Registry = null,
metrics_owned: bool = false,
busy_workers: std.atomic.Value(u16) = .init(0),
warned_idle_close: std.atomic.Value(bool) = .init(false),

const WorkerFuture = Io.Future(@typeInfo(@TypeOf(threadedWorker)).@"fn".return_type.?);
const EpollFuture = if (linux) Io.Future(@typeInfo(@TypeOf(epollLoop)).@"fn".return_type.?) else void;

const Slot = struct {
    space: Workspace,
    poll: ?Poll = null,
    /// Guarded by the slot mutex on the threaded backend.
    mutex: Io.Mutex = .init,
    drained: Io.Event = .unset,
    active: bool = false,
    /// Active deadline in nanoseconds since `Server.start_ts` (0 when idle; monotonic ns on epoll).
    /// Read by the shared supervisor to cancel hung connections without per-connection tasks.
    active_deadline_ns: std.atomic.Value(i64) align(std.atomic.cache_line) = .init(0),
    current_entry: if (linux) ?*Poll.Entry else void = if (linux) null else {},

    fn deinit(slot: *Slot) void {
        if (linux) if (slot.poll) |*poll| poll.deinit();
        slot.space.deinit();
    }
};

/// The frozen application and I/O backend must outlive the returned server.
pub fn start(app: *const Application, io: Io) !*Server {
    if (!app.frozen) return error.NotFinalized;
    try app.config.validate();
    const gpa = app.gpa;
    const server = try gpa.create(Server);
    errdefer gpa.destroy(server);
    const slots = try gpa.alloc(Slot, app.config.workers);
    errdefer gpa.free(slots);
    var initialized: usize = 0;
    errdefer for (slots[0..initialized]) |*slot| slot.deinit();
    const connections = app.config.epoll_connections;
    const use_epoll = linux and connections != 0;

    var tls_ctx: if (tls_enabled) ?Tls.Context else void = if (tls_enabled) null else {};
    if (tls_enabled) if (app.config.tls) |cfg| {
        tls_ctx = try Tls.Context.init(gpa, io, cfg.cert_file, cfg.key_file);
    };
    errdefer if (tls_enabled) if (tls_ctx) |*ctx| ctx.deinit();

    var listener: net.Server = undefined;
    var listener_open = false;
    errdefer if (listener_open) listener.deinit(io);
    if (use_epoll) {
        // One socket per worker: a shared one makes the kernel hand nearly every connection to one worker.
        const reuse_port = slots.len > 1 or app.config.reuse_port;
        if (reuse_port and !app.config.reuse_port) {
            // SO_REUSEPORT would also let a second server in, so first bind without it.
            // shortcut: servers starting at the same instant can both pass; use a lock file if that matters.
            const probe = try Poll.openListener(app.config.address, app.config.reuse_address, false, connections, true);
            _ = std.os.linux.close(probe.fd);
        }
        const first = try Poll.openListener(app.config.address, app.config.reuse_address, reuse_port, connections, true);
        listener = .{ .socket = .{ .handle = first.fd, .address = first.address }, .options = {} };
        listener_open = true;
        for (slots, 0..) |*slot, i| {
            slot.* = .{ .space = try Workspace.init(gpa, app.config) };
            errdefer slot.space.deinit();
            const count = connections / slots.len + @as(usize, @intFromBool(i < connections % slots.len));
            const listen_fd = if (i == 0) first.fd else blk: {
                const extra = try Poll.openListener(first.address, app.config.reuse_address, true, connections, true);
                break :blk extra.fd;
            };
            errdefer if (i != 0) {
                _ = std.os.linux.close(listen_fd);
            };
            slot.poll = try Poll.init(gpa, io, count, app.config.header_ms, listen_fd, i != 0);
            initialized += 1;
        }
    } else {
        for (slots) |*slot| {
            slot.* = .{ .space = try Workspace.init(gpa, app.config) };
            initialized += 1;
        }
        listener = try openBlockingListener(io, app.config.address, app.config.reuse_address, app.config.reuse_port);
        listener_open = true;
    }

    var registry: ?*Registry = app.config.metrics;
    var owned = false;
    if (registry == null and app.config.metrics_addr != null) {
        const created = try gpa.create(Registry);
        created.* = Registry.init(gpa, io);
        registry = created;
        owned = true;
    }
    errdefer if (owned) {
        registry.?.deinit();
        gpa.destroy(registry.?);
    };
    const worker_futures: []?WorkerFuture = if (!use_epoll) try gpa.alloc(?WorkerFuture, slots.len) else &.{};
    errdefer if (worker_futures.len > 0) gpa.free(worker_futures);
    @memset(worker_futures, null);
    const epoll_futures: if (linux) []?EpollFuture else void = if (linux)
        (if (use_epoll) try gpa.alloc(?EpollFuture, slots.len) else &.{})
    else {};
    errdefer if (linux) if (epoll_futures.len > 0) gpa.free(epoll_futures);
    if (linux) @memset(epoll_futures, null);
    server.* = .{
        .app = app,
        .io = io,
        .slots = slots,
        .worker_futures = worker_futures,
        .epoll_futures = epoll_futures,
        .tls = tls_ctx,
        .start_ts = Io.Timestamp.now(io, .awake),
        .listener = listener,
        .metrics_registry = registry,
        .metrics_owned = owned,
    };
    if (app.config.metrics_addr) |addr| {
        server.metrics_listener = try openBlockingListener(io, addr, app.config.reuse_address, app.config.reuse_port);
    }
    errdefer if (server.metrics_listener) |*l| l.deinit(io);
    for (app.routes.items) |route| if (route.stream) |limit| {
        if (limit.max_streams > app.config.streams) {
            std.log.warn("route {s} allows {d} streams, capped by server config.streams ({d})", .{ limit.label, limit.max_streams, app.config.streams });
        }
    };
    for (app.routes.items) |route| if (route.stream != null) {
        const pool = try gpa.create(sse.Pool);
        errdefer gpa.destroy(pool);
        pool.* = try .init(gpa, io, app.config.streams, app.config.heartbeat_ms, app.config.drain_ms, registry);
        pool.max_tasks = app.config.workers;
        errdefer pool.deinit();
        if (registry) |m| for (app.routes.items) |item| if (item.stream) |limit| limit.publish(m);
        server.stream_loop = try io.concurrent(sse.Pool.run, .{pool});
        server.streams = pool;
        break;
    };
    errdefer server.stopStreams();
    errdefer server.tasks.cancel(io);
    if (use_epoll) {
        if (linux) try server.tasks.concurrent(io, epollSupervisor, .{server});
    } else {
        try server.tasks.concurrent(io, threadedSupervisor, .{server});
    }
    if (server.metrics_listener != null) try server.tasks.concurrent(io, metricsWorker, .{server});
    server.ready.set(io);
    return server;
}

pub fn address(server: *const Server) net.IpAddress {
    return server.listener.socket.address;
}

pub fn metricsAddress(server: *const Server) ?net.IpAddress {
    if (server.metrics_listener) |listener| return listener.socket.address;
    return null;
}

pub fn metricsRegistry(server: *const Server) ?*Registry {
    return server.metrics_registry;
}

/// Signal shutdown from any thread.
pub fn stop(server: *Server) void {
    server.mutex.lockUncancelable(server.io);
    defer server.mutex.unlock(server.io);
    if (server.stopping.isSet()) return;
    server.refuseConnections();
    server.stopping.set(server.io);
    for (server.slots) |*slot| {
        if (linux) if (slot.poll) |*poll| {
            // The loop marks the slot drained once pending replies are out.
            poll.stopListening();
            continue;
        };
        slot.mutex.lockUncancelable(server.io);
        defer slot.mutex.unlock(server.io);
        if (!slot.active) slot.drained.set(server.io);
    }
    if (server.streams) |pool| pool.stop();
}

/// Stop listening before any response announces `connection: close`, so a reconnecting client
/// is refused instead of being accepted by an idle worker and then dropped. On Linux this wakes
/// every blocked accept with `error.SocketNotListening`.
// shortcut: Windows AFD listen waits ignore shutdown, so idle workers there can still accept and
// drop a newcomer until deinit cancels them; restructure accept if Windows serves production.
fn refuseConnections(server: *Server) void {
    if (@import("builtin").os.tag == .windows) return;
    if (linux and server.app.config.epoll_connections != 0) {
        for (server.slots) |*slot| {
            // Through a pointer: the worker is writing to the rest of `poll`.
            if (slot.poll) |*poll| _ = std.os.linux.shutdown(poll.listen_fd, std.os.linux.SHUT.RD);
        }
        return;
    }
    const listener: net.Stream = .{ .socket = server.listener.socket };
    listener.shutdown(server.io, .recv) catch |err| std.log.warn("unable to stop listening: {t}", .{err});
}

fn stopStreams(server: *Server) void {
    const pool = server.streams orelse return;
    pool.stop();
    server.stream_loop.await(server.io) catch |err| std.log.err("stream loop failed: {t}", .{err});
    pool.deinit();
    server.app.gpa.destroy(pool);
    server.streams = null;
}

/// Join before freeing buffers.
pub fn deinit(server: *Server) void {
    const io = server.io;
    const gpa = server.app.gpa;
    server.stop();
    const deadline = server.nextDeadline(server.app.config.drain_ms);
    for (server.slots) |*slot| slot.drained.waitTimeout(io, .{ .deadline = deadline }) catch break;
    server.tasks.cancel(io);
    server.stopStreams();
    if (server.metrics_listener) |*listener| listener.deinit(io);
    server.listener.deinit(io);
    if (server.metrics_owned) if (server.metrics_registry) |registry| {
        registry.deinit();
        gpa.destroy(registry);
    };
    for (server.slots) |*slot| slot.deinit();
    if (tls_enabled) if (server.tls) |*ctx| ctx.deinit();
    if (server.worker_futures.len > 0) gpa.free(server.worker_futures);
    if (linux) if (server.epoll_futures.len > 0) gpa.free(server.epoll_futures);
    gpa.free(server.slots);
    gpa.destroy(server);
}

fn accept(server: *Server) Io.Cancelable!?net.Stream {
    while (!server.stopping.isSet()) {
        const stream = server.listener.accept(server.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.ConnectionAborted => continue,
            error.SocketNotListening => return null,
            else => {
                std.log.err("accept failed: {t}", .{err});
                server.stop();
                return null;
            },
        };
        disableNagle(stream);
        return stream;
    }
    return null;
}

fn epollSupervisor(server: *Server) Io.Cancelable!void {
    if (!linux) return;
    const io = server.io;
    try server.ready.wait(io);

    const futures = server.epoll_futures;
    defer {
        for (server.slots, 0..) |*slot, i| {
            slot.poll.?.wake();
            if (futures[i]) |*f| f.cancel(io) catch {};
            futures[i] = null;
            if (server.stopping.isSet()) slot.drained.set(io);
        }
    }

    for (server.slots, 0..) |*slot, i| {
        futures[i] = io.concurrent(epollLoop, .{ server, slot }) catch {
            server.stop();
            return;
        };
    }

    const req_ns: i64 = @as(i64, server.app.config.request_ms) * std.time.ns_per_ms;
    while (true) {
        const now = Poll.nowNs();
        var next_sleep_ns: i64 = req_ns;
        for (server.slots, 0..) |*slot, i| {
            const deadline = slot.active_deadline_ns.load(.acquire);
            if (deadline == 0) continue;
            if (now >= deadline) {
                slot.poll.?.wake();
                if (futures[i]) |*f| {
                    f.cancel(io) catch {};
                    futures[i] = null;
                }
                slot.active_deadline_ns.store(0, .release);
                if (slot.current_entry) |e| {
                    slot.poll.?.release(e, false);
                    slot.current_entry = null;
                }
                if (!server.stopping.isSet()) {
                    futures[i] = io.concurrent(epollLoop, .{ server, slot }) catch {
                        server.stop();
                        return;
                    };
                }
            } else {
                const rem = deadline - now;
                if (rem < next_sleep_ns) next_sleep_ns = rem;
            }
        }
        const sleep_ms: i64 = @max(1, @divTrunc(next_sleep_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms));
        if (server.stopping.isSet()) {
            // Stay alive until deinit cancels us after drain_ms so in-flight handlers finish cleanly.
            try io.sleep(.fromMilliseconds(sleep_ms), .awake);
        } else {
            server.stopping.waitTimeout(io, .{ .duration = .{
                .raw = .fromMilliseconds(sleep_ms),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => {},
            };
        }
    }
}

fn epollLoop(server: *Server, slot: *Slot) anyerror!void {
    if (!linux) return;
    const worker_idx = (@intFromPtr(slot) - @intFromPtr(server.slots.ptr)) / @sizeOf(Slot);
    Poll.pinWorker(worker_idx, server.slots.len);
    const poll = &slot.poll.?;
    defer {
        slot.active_deadline_ns.store(0, .release);
        if (server.stopping.isSet()) slot.drained.set(server.io);
    }
    var events: Poll.Events = undefined;
    var now_ns: i64 = Poll.nowNs();
    while (!server.stopping.isSet()) {
        try server.io.checkCancel();
        const ready = poll.wait(&events, &now_ns, poll.expire()) catch |err| {
            server.stop();
            return err;
        };
        var has_wake = false;
        var has_timer = false;
        var has_listen = false;
        for (ready) |event| {
            const ptr = event.data.ptr;
            if (ptr == Poll.wake_tag) {
                has_wake = true;
                continue;
            }
            if (ptr == Poll.listen_tag) {
                has_listen = true;
                continue;
            }
            if (ptr == Poll.timer_tag) {
                has_timer = true;
                continue;
            }
            if (server.stopping.isSet()) break;
            const e: *Poll.Entry = @ptrFromInt(ptr);
            if (e.fd < 0) continue;
            var flushed_done = false;
            if ((event.events & std.os.linux.EPOLL.OUT) != 0 and e.flags.writing) {
                if (!poll.flushPending(e)) {
                    poll.release(e, false);
                    continue;
                }
                if (!e.flags.writing) {
                    flushed_done = true;
                    if (e.extra) |x| if (x.stream) |stream| {
                        poll.suspendWatch(e) catch {
                            poll.release(e, false);
                            continue;
                        };
                        stream.pool.adopt(stream, e.stream());
                        poll.release(e, true);
                        continue;
                    };
                    if (!e.flags.deferred and e.body() == null) poll.refresh(e);
                }
            }
            if (e.flags.deferred) {
                if ((event.events & (std.os.linux.EPOLL.ERR | std.os.linux.EPOLL.HUP)) != 0) {
                    poll.release(e, false);
                } else if ((event.events & std.os.linux.EPOLL.IN) != 0) {
                    var peek: [1]u8 = undefined;
                    const rc = std.os.linux.recvfrom(e.fd, &peek, 1, std.os.linux.MSG.PEEK | std.os.linux.MSG.DONTWAIT, null, null);
                    switch (std.os.linux.errno(rc)) {
                        .SUCCESS => if (rc == 0) poll.release(e, false) else {
                            e.flags.pending_read = true;
                        },
                        .AGAIN, .INTR => {},
                        else => poll.release(e, false),
                    }
                }
                continue;
            }
            if (e.flags.writing) {
                if ((event.events & std.os.linux.EPOLL.IN) != 0) e.flags.pending_read = true;
                continue;
            }
            if ((event.events & (std.os.linux.EPOLL.ERR | std.os.linux.EPOLL.HUP)) != 0 and (event.events & std.os.linux.EPOLL.IN) == 0 and !flushed_done) {
                poll.release(e, false);
                continue;
            }
            if ((event.events & std.os.linux.EPOLL.IN) == 0 and !e.flags.pending_read and !(flushed_done and e.hasBufferedWork())) continue;
            e.flags.pending_read = false;
            try server.dispatchEpoll(slot, poll, e, now_ns);
        }
        if (has_wake) {
            poll.drainWake();
            if (server.stopping.isSet()) break;
        }
        if (has_timer) {
            poll.drainTimer();
            const now = Poll.nowNs();
            now_ns = now;
            while (poll.popDueTimer(now)) |tm| {
                defer tm.reply.deinit(poll.gpa);
                if (server.stopping.isSet()) {
                    poll.release(tm.entry, false);
                    continue;
                }
                try server.completeDeferred(slot, poll, tm, now);
            }
            poll.armTimer();
        }
        if (has_listen and !server.stopping.isSet()) poll.acceptBurst(now_ns);
    }
    try server.drainEpoll(slot, poll, &events);
}

/// Finish sending queued replies and receiving admitted bodies, for at most `drain_ms`.
fn drainEpoll(server: *Server, slot: *Slot, poll: *Poll, events: *Poll.Events) !void {
    if (!linux) return;
    const EPOLL = std.os.linux.EPOLL;
    poll.beginDrain(server.app.config.drain_ms);
    while (true) {
        try server.io.checkCancel();
        const timeout = poll.expire();
        if (poll.slow.first == null) return;
        var now_ns: i64 = undefined;
        for (try poll.wait(events, &now_ns, timeout)) |event| {
            if (event.data.ptr == Poll.wake_tag) {
                poll.drainWake();
                continue;
            }
            const e: *Poll.Entry = @ptrFromInt(event.data.ptr);
            if (e.fd < 0) continue;
            if (e.flags.writing) {
                if ((event.events & (EPOLL.ERR | EPOLL.HUP)) != 0 or !poll.flushPending(e)) {
                    poll.release(e, false);
                    continue;
                }
                if (e.flags.writing) continue;
            }
            if (e.body() == null) poll.release(e, false) else try server.dispatchEpoll(slot, poll, e, now_ns);
        }
    }
}

/// Bound how long the client may take to read a reply that filled the socket.
fn awaitReader(server: *Server, poll: *Poll, e: *Poll.Entry) void {
    const cfg = server.app.config;
    poll.queueSlow(e, if (server.stopping.isSet()) @min(cfg.drain_ms, cfg.request_ms) else cfg.request_ms);
}

fn dispatchEpoll(server: *Server, slot: *Slot, poll: *Poll, e: *Poll.Entry, now_ns: i64) anyerror!void {
    if (!linux) return;
    slot.current_entry = e;
    var link: sse.Link = .{ .pool = server.streams orelse undefined, .socket = e.stream(), .entry = e };
    const keep = blk: {
        if (tls_enabled) if (server.tls) |*tls_ctx| {
            break :blk server.serveEpollTls(slot, poll, e, now_ns, tls_ctx) catch |err| switch (err) {
                error.WouldBlock => true,
                error.Canceled => return error.Canceled,
                else => false,
            };
        };
        break :blk server.serveEpoll(slot, poll, &link, e, now_ns) catch |err| switch (err) {
            error.WouldBlock => true,
            error.Canceled => return error.Canceled,
            else => false,
        };
    };
    slot.current_entry = null;
    if (keep) {
        if (e.flags.writing and !e.flags.deferred) server.awaitReader(poll, e);
    } else if (e.flags.writing) {
        // Backpressured output implies `extra`.
        if (link.waiting) |stream| e.extra.?.stream = stream else e.flags.close_after_write = true;
        server.awaitReader(poll, e);
        const tls_active = if (tls_enabled) server.tls != null else false;
        if (server.streams != null and !tls_active) poll.watchOut(e) catch poll.release(e, false);
    } else {
        poll.release(e, link.detached);
    }
}

const DeferState = if (linux) struct {
    poll: *Poll,
    entry: *Poll.Entry,
    request: *const std.http.Server.Request,
    /// The socket is out of epoll while the handler runs.
    suspended: bool = false,
    scheduled: bool = false,

    fn schedule(ptr: *anyopaque, delay_ms: u32, cb: transport.DeferFn, state: [32]u8, meta: transport.DeferMeta) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        try self.poll.scheduleTimer(self.entry, delay_ms, cb, state, meta, self.request.head.keep_alive, self.request.head.method);
        self.scheduled = true;
    }

    fn sendFile(ptr: *anyopaque, file: Io.File, from: u64, to: u64) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        try self.poll.queueFile(self.entry, file, from, to, self.suspended);
    }

    fn hook(self: *@This()) transport.DeferHook {
        return .{ .ptr = self, .schedule = schedule, .send_file = sendFile };
    }
} else void;

fn completeDeferred(server: *Server, slot: *Slot, poll: *Poll, tm: Poll.Timer, now_ns: i64) anyerror!void {
    if (!linux) return;
    const e = tm.entry;
    const req_ns: i64 = @as(i64, server.app.config.request_ms) * std.time.ns_per_ms;
    const keep: bool = blk: {
        slot.current_entry = e;
        slot.active_deadline_ns.store(Poll.nowNs() + req_ns, .release);
        defer {
            slot.active_deadline_ns.store(0, .release);
            slot.current_entry = null;
            slot.space.reset();
        }
        var raw_out = Poll.Writer.init(poll, e, false);
        var empty_in: Io.Reader = .fixed(&.{});
        var tls_plain: [4096]u8 = undefined;
        var tls_out: if (tls_enabled) Tls.StreamWriter else void = undefined;
        const is_tls = if (tls_enabled) server.tls != null else false;
        var out_iface: *Io.Writer = &raw_out.interface;
        if (tls_enabled and is_tls) {
            const x = e.extra orelse {
                poll.release(e, false);
                return;
            };
            const session = &(x.tls orelse {
                poll.release(e, false);
                return;
            });
            tls_out = Tls.StreamWriter.init(session, &raw_out.interface, &tls_plain);
            out_iface = &tls_out.interface;
        }
        var wire = std.http.Server.init(&empty_in, out_iface);
        // The request is gone. `HeaderIterator` needs the line ends even of an empty head.
        const no_head = "\r\n\r\n";
        var request: std.http.Server.Request = .{
            .server = &wire,
            .head_buffer = no_head,
            .head = .{
                .method = tm.method,
                .target = "/",
                .version = .@"HTTP/1.1",
                .expect = null,
                .content_type = null,
                .content_length = null,
                .transfer_encoding = .none,
                .transfer_compression = .identity,
                .keep_alive = tm.keep_alive,
            },
        };
        var hooks: DeferState = .{ .poll = poll, .entry = e, .request = &request };
        var digits: [20]u8 = undefined;
        var response: transport.Response = .{
            .request = &request,
            .defer_hook = .{ .ptr = &hooks, .schedule = null, .send_file = DeferState.sendFile },
            .stopping = &server.stopping,
            .defer_flush = true,
            .id = transport.formatUint(&digits, tm.request_id),
            .added_len = tm.reply.headers.len,
            .retry_after = tm.reply.retry_after,
            .content_security_policy = tm.reply.content_security_policy,
            .bearer_challenge = tm.reply.bearer_challenge,
            .no_store = tm.reply.no_store,
        };
        @memcpy(response.added[0..tm.reply.headers.len], tm.reply.headers);
        const corr = tm.correlation[0..tm.correlation_len];
        var ctx: @import("context.zig") = .{
            .request_id = tm.request_id,
            .correlation_id = corr,
            .io = server.io,
            .route = .{ .pattern = tm.pattern, .path = tm.pattern, .handler = undefined },
            .method = tm.method,
            .query = "",
            .head = no_head,
            .peer = e.peerAddress(),
            .trusted_proxies = &server.app.config.trusted_proxies,
            .body = "",
            .scratch = slot.space.allocator(),
            .response = &response,
            .status = tm.reply.status,
            .remaining = &.{},
            .dispatched = true,
            .services = server.app.service,
            .error_handler = server.app.error_handler,
            .describe = server.app.describe,
        };
        const log = server.app.config.access_log;
        var failure: ?[]const u8 = null;
        var ok = true;
        tm.callback(&ctx, &tm.state) catch |err| {
            failure = @errorName(err);
            if (!response.committed) {
                if (log == null) std.log.warn("request {d} failed on {s}: {t}", .{ tm.request_id, tm.pattern, err });
                transport.fail(server.app, &ctx, err) catch {
                    ok = false;
                };
            } else {
                ok = false;
            }
        };
        if (ok and !response.committed) {
            transport.refuse(server.app, &ctx, .internal_server_error) catch {
                ok = false;
            };
        }
        if (ok and out_iface.end > 0) out_iface.flush() catch {
            ok = false;
        };
        if (log != null or server.metrics_registry != null) {
            const elapsed: u64 = @intCast(@max(0, Poll.nowNs() - tm.start_ns));
            if (log) |emit| emit(.{
                .request_id = tm.request_id,
                .correlation_id = corr,
                .method = @tagName(tm.method),
                .route = tm.pattern,
                .status = @backingInt(response.status),
                .duration_us = elapsed / 1000,
                .@"error" = failure,
            });
            if (server.metrics_registry) |registry| registry.observeHttp(tm.metric_route, @tagName(tm.method), @intCast(@backingInt(response.status)), elapsed);
        }
        const keep_conn = ok and request.head.keep_alive and !server.stopping.isSet();
        if (!keep_conn and tls_enabled and is_tls and !e.sendingBody()) {
            if (e.extra) |x| if (x.tls) |*session| {
                session.shutdown();
                Tls.flushBioToWriter(session, &raw_out.interface) catch {};
            };
        }
        break :blk keep_conn;
    };
    if (e.flags.writing) {
        e.flags.close_after_write = !keep;
        server.awaitReader(poll, e);
    } else if (keep) {
        poll.refresh(e);
        if (e.hasBufferedWork()) {
            e.flags.pending_read = false;
            try server.dispatchEpoll(slot, poll, e, now_ns);
        }
    } else {
        poll.release(e, false);
    }
}

/// Move unread bytes to the front of the buffer and add what the socket has, without blocking.
fn refill(e: *const Poll.Entry, in: *Io.Reader) !void {
    const rest = in.buffered();
    std.mem.copyForwards(u8, in.buffer[0..rest.len], rest);
    in.seek = 0;
    in.end = rest.len;
    in.end += try e.readRaw(in.buffer[rest.len..]);
}

fn serveEpoll(server: *Server, slot: *Slot, poll: *Poll, link: *sse.Link, e: *Poll.Entry, now_ns: i64) !bool {
    if (now_ns >= e.deadline_ns) return false;
    var in: Io.Reader = .fixed(slot.space.input);
    in.end = try e.read(slot.space.input);
    const has_streams = server.streams != null;
    // SSE can transfer ownership and close the descriptor during dispatch.
    if (has_streams) try poll.suspendWatch(e);

    var out = Poll.Writer.init(poll, e, has_streams);
    errdefer if (out.interface.end > 0) out.interface.flush() catch {};
    // A read that fills the buffer may leave bytes in the kernel that EPOLLET will not report.
    var full = in.end == in.buffer.len;
    const until_ns = Poll.nowNs() + Poll.turn_ns;
    while (true) {
        switch (try server.serveBuffered(slot, poll, e, &in, &out.interface, if (has_streams) link else null, until_ns)) {
            .close => {
                if (!link.detached and out.interface.end > 0) try out.interface.flush();
                return false;
            },
            .wait => break,
            .more => {},
        }
        if (!full or Poll.nowNs() >= until_ns) break;
        refill(e, &in) catch |err| switch (err) {
            error.WouldBlock => {
                full = false;
                break;
            },
            else => return err,
        };
        full = in.end == in.buffer.len;
    }
    if (out.interface.end > 0) try out.interface.flush();
    if (full) e.flags.pending_read = true;
    try poll.park(e, in.buffered(), has_streams);
    return true;
}

/// Serve the requests in `in`, which must never block. `more` asks for further input, `wait`
/// returns to epoll with the rest of `in` parked.
fn serveBuffered(
    server: *Server,
    slot: *Slot,
    poll: *Poll,
    e: *Poll.Entry,
    in: *Io.Reader,
    out: *Io.Writer,
    link: ?*sse.Link,
    until_ns: i64,
) !enum { more, wait, close } {
    const cfg = &server.app.config;
    var wire = std.http.Server.init(in, out);
    var served = false;
    defer if (served and !e.flags.deferred and e.body() == null) poll.refresh(e);
    while (true) {
        var now: i64 = undefined;
        var request: std.http.Server.Request = undefined;
        // An admitted body is finished even while stopping.
        if (e.body()) |body| {
            in.toss(body.feed(poll.gpa, in.buffered()) catch |err| switch (err) {
                error.TooLarge => {
                    try transport.reject(out, .payload_too_large);
                    return .close;
                },
                error.InvalidBody, error.InvalidMultipart, error.TooManyFields, error.TooManyFiles => {
                    try transport.reject(out, .bad_request);
                    return .close;
                },
                error.OutOfMemory => {
                    try transport.reject(out, .service_unavailable);
                    return .close;
                },
                else => return err,
            });
            if (!body.done) return .more;
        } else {
            if (server.stopping.isSet()) return .close;
            if (in.bufferedLen() == 0) return .more;
            now = if (served) Poll.coarseNs() else Poll.nowNs();
            if (served and now >= until_ns) {
                e.flags.pending_read = true;
                return .wait;
            }
            request = switch (try transport.tryReceiveBuffered(&wire, cfg.header_bytes)) {
                .incomplete => return .more,
                .rejected => return .close,
                .request => |req| req,
            };
            if (try server.collectBody(poll, e, &request)) continue;
        }
        served = true;
        var defer_state: DeferState = .{ .poll = poll, .entry = e, .request = &request, .suspended = link != null };
        const keep = try server.runRequest(slot, poll, e, now, &request, out, link, &defer_state);
        if (defer_state.scheduled) return .wait;
        if (!keep) return .close;
        if (e.flags.writing) return .wait;
    }
}

/// Start collecting a body that is not fully buffered. False when the request can be processed at
/// once, including those `processWith` rejects before reading the body.
fn collectBody(server: *Server, poll: *Poll, e: *Poll.Entry, request: *std.http.Server.Request) !bool {
    const head = &request.head;
    const chunked = head.transfer_encoding == .chunked;
    if (!chunked and (head.content_length orelse 0) == 0) return false;
    if (head.method == .HEAD or !std.mem.startsWith(u8, head.target, "/")) return false;
    if (head.expect) |expect| if (!std.mem.eql(u8, expect, "100-continue")) return false;
    const path = head.target[0 .. std.mem.findScalar(u8, head.target, '?') orelse head.target.len];
    const found = try server.app.lookup(head.method, path);
    const upload = if (found == .found) found.found.upload else null;
    const cfg = &server.app.config;
    const limit: u64 = if (upload) |l| l.max_bytes else cfg.body_bytes;
    const content_type = if (upload != null) transport.contentType(request.head_buffer) else "";
    if (upload != null and multipart.boundary(content_type) == null) return false;
    const buffered = request.server.reader.in.buffered();
    if (chunked) {
        if (Poll.chunkedComplete(buffered, limit)) return false;
    } else if (head.content_length.? > limit or head.content_length.? <= buffered.len) return false;

    if (head.expect != null) try request.server.out.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
    const x = try poll.ensureExtra(e);
    x.body = try .init(poll.gpa, request.head_buffer, head.content_length, limit);
    if (upload) |l| try x.body.?.parseUpload(server.io, poll.gpa, content_type, cfg.scratch_bytes, .{
        .max_bytes = l.max_bytes,
        .field_bytes = cfg.body_bytes,
        .temp_dir = l.temp_dir,
        .max_files = l.max_files,
    });
    poll.queueSlow(e, cfg.request_ms);
    return true;
}

/// Process `request`, or the one whose body `e` has collected.
fn runRequest(
    server: *Server,
    slot: *Slot,
    poll: *Poll,
    e: *Poll.Entry,
    now_ns: i64,
    request: *std.http.Server.Request,
    out: *Io.Writer,
    link: ?*sse.Link,
    defer_state: *DeferState,
) !bool {
    const cfg = &server.app.config;
    var body_in: Io.Reader = undefined;
    var received: ?multipart.Upload = null;
    var wire: std.http.Server = undefined;
    var deadline: i64 = undefined;
    if (e.body()) |body| {
        // `request_ms` covers the body and the handler together.
        deadline = e.deadline_ns;
        body_in = .fixed(body.head);
        wire = .init(&body_in, out);
        request.* = (try transport.tryReceiveBuffered(&wire, cfg.header_bytes)).request;
        request.head.expect = null;
        request.head.transfer_encoding = .none;
        request.head.content_length = if (body.upload == null) body.len else null;
        body_in = .fixed(body.bytes.items);
        if (body.upload) |upload| received = try upload.parser.finish();
    } else deadline = now_ns + @as(i64, cfg.request_ms) * std.time.ns_per_ms;
    defer if (e.extra) |x| if (x.body) |*body| {
        body.deinit(poll.gpa);
        x.body = null;
    };
    slot.active_deadline_ns.store(deadline, .release);
    defer slot.active_deadline_ns.store(0, .release);
    return transport.processWith(
        server.app,
        &slot.space,
        server.io,
        request,
        &server.stopping,
        link,
        server.metrics_registry,
        e.peerAddress(),
        null,
        defer_state.hook(),
        received,
    );
}

fn serveEpollTls(
    server: *Server,
    slot: *Slot,
    poll: *Poll,
    e: *Poll.Entry,
    now_ns: i64,
    tls_ctx: *Tls.Context,
) !bool {
    if (!tls_enabled) unreachable;
    if (now_ns >= e.deadline_ns) return false;
    const session = try poll.ensureTls(e, tls_ctx);
    var raw_out = Poll.Writer.init(poll, e, false);
    const until_ns = Poll.nowNs() + Poll.turn_ns;

    var cipher_in: [16384]u8 = undefined;
    var plain_out: [16384]u8 = undefined;

    while (!server.stopping.isSet() or e.body() != null) {
        var peer_eof = false;
        var cipher_read: usize = 0;
        const has_partial = if (e.extra) |x| x.partial.len > 0 else false;
        if (e.readRaw(&cipher_in)) |n| {
            cipher_read = n;
            try session.feed(cipher_in[0..n]);
        } else |err| switch (err) {
            error.WouldBlock => {
                if (!has_partial and !session.hasPendingPlaintext() and session.pendingIn() == 0) {
                    if (session.pendingOut() > 0) try Tls.flushBioToWriter(session, &raw_out.interface);
                    return true;
                }
            },
            error.EndOfStream => {
                peer_eof = true;
                if (!has_partial and !session.hasPendingPlaintext() and session.pendingIn() == 0) return false;
            },
            else => return false,
        }

        if (!session.isHandshakeDone()) {
            const state = session.handshake();
            try Tls.flushBioToWriter(session, &raw_out.interface);
            switch (state) {
                .failed => return false,
                .want_io => {
                    if (peer_eof) return false;
                    if (cipher_read == cipher_in.len) continue;
                    return true;
                },
                .done => {},
            }
        }

        var plain_len: usize = 0;
        if (e.extra) |x| if (x.partial.len > 0) {
            plain_len = x.partial.len;
            @memcpy(slot.space.input[0..plain_len], x.partial);
        };
        var tls_eof = false;
        while (plain_len < slot.space.input.len) {
            switch (session.read(slot.space.input[plain_len..])) {
                .bytes => |n| {
                    if (n == 0) break;
                    plain_len += n;
                },
                .want_io => break,
                .eof => {
                    tls_eof = true;
                    break;
                },
                .failed => return false,
            }
        }
        if (session.pendingOut() > 0) try Tls.flushBioToWriter(session, &raw_out.interface);
        if (plain_len == 0) {
            if (tls_eof) {
                session.shutdown();
                Tls.flushBioToWriter(session, &raw_out.interface) catch {};
                return false;
            }
            if (peer_eof) return false;
            if (cipher_read == cipher_in.len or session.pendingIn() > 0) continue;
            return true;
        }

        var in: Io.Reader = .fixed(slot.space.input);
        in.end = plain_len;
        // The socket or the session may hold more than one pass takes.
        const full = plain_len == slot.space.input.len or cipher_read == cipher_in.len;
        var tls_out = Tls.StreamWriter.init(session, &raw_out.interface, &plain_out);
        // Never pass SSE link on a TLS socket; sse.Pool writes raw plaintext.
        const step = try server.serveBuffered(slot, poll, e, &in, &tls_out.interface, null, until_ns);
        if (tls_out.interface.end > 0) try tls_out.interface.flush();
        if (step == .close) break;
        const pause = step == .wait or e.flags.writing or (full and Poll.nowNs() >= until_ns);
        if (pause and full) e.flags.pending_read = true;
        try poll.park(e, in.buffered(), false);
        if (pause) return true;
        if (tls_eof or peer_eof) break;
        if (!full) return true;
    }
    if (e.sendingBody()) return false;
    session.shutdown();
    Tls.flushBioToWriter(session, &raw_out.interface) catch {};
    return false;
}

fn threadedSupervisor(server: *Server) Io.Cancelable!void {
    const io = server.io;
    try server.ready.wait(io);

    const futures = server.worker_futures;
    defer {
        for (futures) |*slot_future| {
            if (slot_future.*) |*f| {
                f.cancel(io) catch {};
                slot_future.* = null;
            }
        }
    }

    for (server.slots, 0..) |*slot, i| {
        futures[i] = io.concurrent(threadedWorker, .{ server, slot }) catch {
            server.stop();
            return;
        };
    }

    while (true) {
        const now = server.elapsedNs();
        var timed_out: ?usize = null;
        for (server.slots, 0..) |*slot, i| {
            const d = slot.active_deadline_ns.load(.acquire);
            if (d > 0 and now >= d) {
                timed_out = i;
                break;
            }
        }
        if (timed_out) |i| {
            const slot = &server.slots[i];
            slot.active_deadline_ns.store(-1, .release);
            if (futures[i]) |*f| {
                f.cancel(io) catch {};
                futures[i] = null;
            }
            slot.active_deadline_ns.store(0, .release);
            slot.mutex.lockUncancelable(io);
            slot.active = false;
            if (server.stopping.isSet()) slot.drained.set(io);
            slot.mutex.unlock(io);
            if (!server.stopping.isSet()) {
                futures[i] = io.concurrent(threadedWorker, .{ server, slot }) catch {
                    server.stop();
                    return;
                };
            }
            continue;
        }

        server.sup_mutex.lockUncancelable(io);
        defer server.sup_mutex.unlock(io);
        const now2 = server.elapsedNs();
        var min_d: i64 = std.math.maxInt(i64);
        for (server.slots) |*slot| {
            const d = slot.active_deadline_ns.load(.acquire);
            if (d > 0 and d < min_d) min_d = d;
        }
        server.sup_waiting_ns.store(min_d, .seq_cst);
        var earlier = false;
        for (server.slots) |*slot| {
            const d = slot.active_deadline_ns.load(.seq_cst);
            if (d > 0 and d < min_d) {
                earlier = true;
                break;
            }
        }
        if (earlier or min_d <= now2) {
            server.sup_waiting_ns.store(0, .release);
            continue;
        }
        if (min_d == std.math.maxInt(i64)) {
            server.sup_wake.wait(io, &server.sup_mutex) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
            };
        } else {
            const rem_ns = min_d - now2;
            server.sup_wake.waitTimeout(io, &server.sup_mutex, .{ .duration = .{
                .raw = .fromNanoseconds(rem_ns),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => {},
            };
        }
        server.sup_waiting_ns.store(0, .release);
    }
}

fn threadedWorker(server: *Server, slot: *Slot) anyerror!void {
    const io = server.io;
    defer {
        slot.active_deadline_ns.store(0, .release);
        server.markIdle(slot);
    }
    while (!server.stopping.isSet()) {
        try io.checkCancel();
        if (slot.active_deadline_ns.load(.acquire) < 0) return error.Canceled;
        defer server.markIdle(slot);
        var link: sse.Link = .{
            .pool = server.streams orelse undefined,
            .socket = try server.accept() orelse return,
        };
        _ = server.busy_workers.fetchAdd(1, .acq_rel);
        defer _ = server.busy_workers.fetchSub(1, .release);
        defer if (!link.detached) link.socket.close(io);
        server.setThreadedDeadline(slot, server.app.config.header_ms);
        defer {
            const cur = slot.active_deadline_ns.load(.acquire);
            if (cur > 0) _ = slot.active_deadline_ns.cmpxchgStrong(cur, 0, .release, .monotonic);
        }
        _ = server.serveThreaded(slot, &link) catch |err| switch (err) {
            error.ReadFailed, error.WriteFailed, error.TlsHandshakeFailed => {
                if (slot.active_deadline_ns.load(.acquire) < 0) return error.Canceled;
                try io.checkCancel();
                continue;
            },
            error.Canceled => return error.Canceled,
            else => {
                if (slot.active_deadline_ns.load(.acquire) < 0) return error.Canceled;
                try io.checkCancel();
                std.log.warn("connection ended: {t}", .{err});
                continue;
            },
        };
        if (slot.active_deadline_ns.load(.acquire) < 0) return error.Canceled;
    }
}

fn openBlockingListener(io: Io, addr: net.IpAddress, reuse_address: bool, reuse_port: bool) !net.Server {
    if (linux) {
        const bound = try Poll.openListener(addr, reuse_address, reuse_port, 4096, false);
        return .{ .socket = .{ .handle = bound.fd, .address = bound.address }, .options = {} };
    }
    return addr.listen(io, .{ .reuse_address = reuse_address });
}

pub fn closeIfSaturated(server: *Server, request: *std.http.Server.Request) void { // internal
    if (request.head.keep_alive and server.busy_workers.load(.acquire) >= server.slots.len) {
        request.head.keep_alive = false;
        if (!server.warned_idle_close.swap(true, .acq_rel)) {
            std.log.warn("all {d} workers busy; closing keep-alive connections after reply", .{server.slots.len});
        }
    }
}

/// With Nagle's algorithm they wait for an ACK that Linux delays by 40 ms on kept-alive
/// connections.
fn disableNagle(stream: net.Stream) void {
    if (@import("builtin").os.tag == .windows) return;
    const on: c_int = 1;
    std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&on)) catch |err|
        std.log.warn("unable to set TCP_NODELAY: {t}", .{err});
}

fn nextDeadline(server: *Server, ms: u32) Io.Clock.Timestamp {
    return .fromNow(server.io, .{ .raw = .fromMilliseconds(ms), .clock = .awake });
}

fn elapsedNs(server: *const Server) i64 {
    const ns = server.start_ts.durationTo(Io.Timestamp.now(server.io, .awake)).toNanoseconds();
    return @intCast(@max(1, ns));
}

fn setThreadedDeadline(server: *Server, slot: *Slot, ms: u32) void {
    const deadline = server.elapsedNs() + @as(i64, ms) * std.time.ns_per_ms;
    var cur = slot.active_deadline_ns.load(.acquire);
    while (cur >= 0) {
        if (slot.active_deadline_ns.cmpxchgWeak(cur, deadline, .seq_cst, .acquire)) |actual| {
            cur = actual;
        } else break;
    } else return;
    // A later deadline is picked up when the current wait times out.
    if (deadline < server.sup_waiting_ns.load(.seq_cst)) {
        server.sup_mutex.lockUncancelable(server.io);
        defer server.sup_mutex.unlock(server.io);
        server.sup_wake.signal(server.io);
    }
}

fn serveThreaded(server: *Server, slot: *Slot, link: *sse.Link) !bool {
    if (tls_enabled) if (server.tls) |*tls_ctx| return server.serveThreadedTls(slot, link, tls_ctx);
    const io = server.io;
    // Holds a typical page with its head, which then leaves in one packet.
    var output: [16 * 1024]u8 = undefined;
    var in = link.socket.reader(io, slot.space.input);
    var out = link.socket.writer(io, &output);
    var wire = std.http.Server.init(&in.interface, &out.interface);
    while (!server.stopping.isSet()) {
        var request = try transport.receive(&wire, server.app.config.header_bytes) orelse break;
        if (!server.admit(slot)) break;
        defer server.finish(slot, out.interface.end > 0);
        if (!try transport.processWith(
            server.app,
            &slot.space,
            io,
            &request,
            &server.stopping,
            if (server.streams != null) link else null,
            server.metrics_registry,
            link.socket.socket.address,
            server,
            null,
            null,
        )) break;
    }
    if (!link.detached and out.interface.end > 0) try out.interface.flush();
    return false;
}

fn serveThreadedTls(server: *Server, slot: *Slot, link: *sse.Link, tls_ctx: *Tls.Context) !bool {
    if (!tls_enabled) unreachable;
    const io = server.io;
    var cipher_in: [16384]u8 = undefined;
    var cipher_out: [16384]u8 = undefined;
    var plain_out: [16384]u8 = undefined;
    var raw_in = link.socket.reader(io, &cipher_in);
    var raw_out = link.socket.writer(io, &cipher_out);
    var session = try tls_ctx.newSession();
    defer {
        session.shutdown();
        Tls.flushBioToWriter(&session, &raw_out.interface) catch {};
        session.deinit();
    }
    try Tls.handshakeStream(&session, &raw_in.interface, &raw_out.interface);
    var tls_in = Tls.StreamReader.init(&session, &raw_in.interface, &raw_out.interface, slot.space.input);
    var tls_out = Tls.StreamWriter.init(&session, &raw_out.interface, &plain_out);
    var wire = std.http.Server.init(&tls_in.interface, &tls_out.interface);
    while (!server.stopping.isSet()) {
        var request = try transport.receive(&wire, server.app.config.header_bytes) orelse break;
        if (!server.admit(slot)) break;
        defer server.finish(slot, tls_out.interface.end > 0);
        // Never pass SSE link on a TLS socket; sse.Pool writes raw plaintext.
        if (!try transport.processWith(
            server.app,
            &slot.space,
            io,
            &request,
            &server.stopping,
            null,
            server.metrics_registry,
            link.socket.socket.address,
            server,
            null,
            null,
        )) break;
    }
    if (tls_out.interface.end > 0) try tls_out.interface.flush();
    return false;
}

// shortcut: one scrape connection at a time, use a small worker pool if slow scrapers matter.
// `request_ms` bounds a stalled client.
fn metricsWorker(server: *Server) Io.Cancelable!void {
    const io = server.io;
    try server.ready.wait(io);
    while (!server.stopping.isSet()) {
        const listener = &server.metrics_listener.?;
        const stream = listener.accept(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.ConnectionAborted => continue,
            else => {
                std.log.err("metrics accept failed: {t}", .{err});
                return;
            },
        };
        disableNagle(stream);
        var done: Io.Event = .unset;
        var task = io.concurrent(metricsConnection, .{ server, stream, &done }) catch {
            stream.close(io);
            continue;
        };
        defer task.cancel(io) catch |err| switch (err) {
            error.ReadFailed, error.WriteFailed, error.Canceled => {},
            else => std.log.warn("metrics connection ended: {t}", .{err}),
        };
        done.waitTimeout(io, .{ .duration = .{
            .raw = .fromMilliseconds(server.app.config.request_ms),
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => {},
        };
    }
}

fn metricsConnection(server: *Server, stream: net.Stream, done: *Io.Event) anyerror!void {
    const io = server.io;
    defer done.set(io);
    defer stream.close(io);
    var input_buf: [8192]u8 = undefined;
    var output_buf: [4096]u8 = undefined;
    var in = stream.reader(io, &input_buf);
    var out = stream.writer(io, &output_buf);
    var wire = std.http.Server.init(&in.interface, &out.interface);
    var request = try transport.receive(&wire, @min(server.app.config.header_bytes, input_buf.len)) orelse return;
    request.head.keep_alive = false;
    const target = request.head.target;
    const path = if (std.mem.findScalar(u8, target, '?')) |index| target[0..index] else target;
    if (!std.mem.eql(u8, path, "/metrics")) {
        try request.respond("Not Found", .{ .status = .not_found, .extra_headers = &.{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            .{ .name = "x-content-type-options", .value = "nosniff" },
        } });
        return;
    }
    if (request.head.method != .GET) {
        try request.respond("Method Not Allowed", .{ .status = .method_not_allowed, .extra_headers = &.{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            .{ .name = "x-content-type-options", .value = "nosniff" },
            .{ .name = "allow", .value = "GET" },
        } });
        return;
    }
    const registry = server.metrics_registry orelse return;
    const body = registry.render(server.app.gpa) catch {
        try request.respond("Service Unavailable", .{ .status = .service_unavailable });
        return;
    };
    defer server.app.gpa.free(body);
    try request.respond(body, .{ .status = .ok, .extra_headers = &.{
        .{ .name = "content-type", .value = "text/plain; version=0.0.4; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
    } });
}

fn admit(server: *Server, slot: *Slot) bool {
    slot.mutex.lockUncancelable(server.io);
    if (server.stopping.isSet()) {
        slot.mutex.unlock(server.io);
        return false;
    }
    slot.active = true;
    slot.mutex.unlock(server.io);
    server.setThreadedDeadline(slot, server.app.config.request_ms);
    return true;
}

/// `held` tells that reply bytes still wait for a flush. The slot then stays active, because a
/// drained worker may be canceled before it sends them.
fn finish(server: *Server, slot: *Slot, held: bool) void {
    server.setThreadedDeadline(slot, server.app.config.header_ms);
    if (!held) server.markIdle(slot);
}

fn markIdle(server: *Server, slot: *Slot) void {
    slot.mutex.lockUncancelable(server.io);
    defer slot.mutex.unlock(server.io);
    slot.active = false;
    if (server.stopping.isSet()) slot.drained.set(server.io);
}
