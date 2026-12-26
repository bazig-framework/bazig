//! Per-worker Linux epoll reactor. Each worker owns its own listening socket (via SO_REUSEPORT),
//! epoll descriptor, wakeup eventfd, output buffer, and connection table with no cross-thread locks.
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const linux = std.os.linux;
const Poll = @This();
const List = std.DoublyLinkedList;
const transport = @import("http.zig");
const Body = @import("body.zig");
const multipart = @import("multipart.zig");
const sse = @import("sse.zig");
const tls_enabled = @import("build_options").tls_openssl;
const Tls = if (tls_enabled) @import("tls.zig") else void;

pub const wake_tag: usize = 1;
pub const listen_tag: usize = 2;
pub const timer_tag: usize = 3;
/// Reply bytes a connection holds in memory before the rest goes to a file in `spill_dir`.
pub const max_pending_bytes: usize = 4 * 1024 * 1024;
/// Spilled bytes per worker; a reply that would exceed it closes its connection.
const max_spilled_bytes: u64 = 1 << 30;
// shortcut: fixed path, add a setting when a deployment has no writable /var/tmp.
const spill_dir = "/var/tmp";
const file_chunk = 64 * 1024;
/// How long one connection is served before its neighbors get a turn.
pub const turn_ns: i64 = 5 * std.time.ns_per_ms;
pub const Events = [512]linux.epoll_event;
const accept_retry_ns: i64 = 100 * std.time.ns_per_ms;

fd: i32,
wake_fd: i32,
timer_fd: i32,
listen_fd: i32,
owns_listen: bool,
exclusive_listen: bool = false,
io: Io,
gpa: std.mem.Allocator,
entries: []Entry,
next_fresh: usize = 0,
out_buf: []u8,
header_ns: i64,
unused: List = .{},
/// Connections waiting `header_ms` for a request.
idle: List = .{},
/// Connections waiting up to `request_ms` for a body or for the client to read a reply.
slow: List = .{},
/// When to watch the listener again after `accept4` failed; 0 while it is watched.
accept_at_ns: i64 = 0,
spilled: u64 = 0,
timers: std.ArrayList(Timer) = .empty,
armed_timer_ns: i64 = 0,
stopping: bool = false,

pub const Timer = struct {
    fire_ns: i64,
    start_ns: i64,
    entry: *Entry,
    callback: transport.DeferFn,
    state: [32]u8 align(8),
    request_id: u64,
    pattern: []const u8,
    metric_route: []const u8,
    correlation: [64]u8,
    correlation_len: u8,
    keep_alive: bool,
    method: std.http.Method,
    /// Owned by the timer; whoever pops it frees it.
    reply: transport.DeferReply,
};

/// A file that follows `out_pending` on the wire: a `sendFile` body or the overflow of a reply.
const Queued = struct {
    file: Io.File,
    pos: u64 = 0,
    end: u64 = 0,
    /// A `sendFile` body: not encrypted yet, and not counted in `spilled`.
    body: bool,
};

pub const Extra = struct {
    partial: []u8 = &.{},
    body: ?Body = null,
    /// A reserved stream whose head is still in `out_pending`.
    stream: ?sse.Stream = null,
    out_pending: []u8 = &.{},
    out_sent: usize = 0,
    file: ?Queued = null,
    ip6_addr: [16]u8 = undefined,
    ip6_scope: u32 = 0,
    tls: if (tls_enabled) ?Tls.Session else void = if (tls_enabled) null else {},
};

pub const Entry = struct {
    node: List.Node = .{},
    deadline_ns: i64 = 0,
    extra: ?*Extra = null,
    fd: i32 = -1,
    timer_idx: u32 = 0,
    peer_ip4: [4]u8 = .{ 0, 0, 0, 0 },
    peer_port: u16 = 0,
    flags: packed struct {
        /// Queued on `slow` rather than `idle`.
        slow: bool = false,
        writing: bool = false,
        close_after_write: bool = false,
        is_ip6: bool = false,
        in_queue: bool = false,
        deferred: bool = false,
        /// Unserved input may remain, in the kernel or in `partial`, that EPOLLET will not report.
        pending_read: bool = false,
    } = .{},

    pub fn body(e: *const Entry) ?*Body {
        const x = e.extra orelse return null;
        return if (x.body) |*b| b else null;
    }

    /// Whether a `sendFile` body is still to be sent, and so nothing may be written after it.
    pub fn sendingBody(e: *const Entry) bool {
        const x = e.extra orelse return false;
        return if (x.file) |f| f.body else false;
    }

    pub fn hasBufferedWork(e: *const Entry) bool {
        if (e.flags.pending_read) return true;
        if (e.extra) |x| {
            if (x.partial.len > 0) return true;
            if (tls_enabled) if (x.tls) |*s| {
                if (s.hasPendingPlaintext() or s.pendingIn() > 0) return true;
            };
        }
        return false;
    }

    pub fn from(node: *List.Node) *Entry {
        return @alignCast(@fieldParentPtr("node", node));
    }

    pub fn peerAddress(e: *const Entry) net.IpAddress {
        if (e.flags.is_ip6) {
            const x = e.extra.?;
            return .{ .ip6 = .{
                .bytes = x.ip6_addr,
                .port = e.peer_port,
                .interface = .{ .index = x.ip6_scope },
            } };
        }
        return .{ .ip4 = .{ .bytes = e.peer_ip4, .port = e.peer_port } };
    }

    pub fn stream(e: *const Entry) net.Stream {
        return .{ .socket = .{ .handle = e.fd, .address = e.peerAddress() } };
    }

    /// The result counts the parked partial bytes, which come first in `buf`.
    pub fn read(e: *Entry, buf: []u8) !usize {
        const partial: []const u8 = if (e.extra) |x| x.partial else &.{};
        const n = partial.len;
        if (n > 0) @memcpy(buf[0..n], partial);
        if (n == buf.len) return n;
        while (true) {
            const rc = linux.recvfrom(e.fd, buf[n..].ptr, buf.len - n, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(rc)) {
                .SUCCESS => return if (rc == 0) (if (n > 0) n else error.EndOfStream) else n + rc,
                .INTR => continue,
                .AGAIN => return if (n > 0) n else error.WouldBlock,
                else => return error.ReadFailed,
            }
        }
    }

    /// For TLS: the bytes are ciphertext, while `partial` holds plaintext.
    pub fn readRaw(e: *const Entry, buf: []u8) !usize {
        while (true) {
            const rc = linux.recvfrom(e.fd, buf.ptr, buf.len, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(rc)) {
                .SUCCESS => return if (rc == 0) error.EndOfStream else rc,
                .INTR => continue,
                .AGAIN => return error.WouldBlock,
                else => return error.ReadFailed,
            }
        }
    }
};

// `linux.clock_gettime` cannot find the vDSO once libc is linked and enters the kernel every time.
pub fn nowNs() i64 {
    var ts: linux.timespec = undefined;
    _ = std.posix.system.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + @as(i64, ts.nsec);
}

/// The same clock, a few milliseconds behind but several times cheaper to read.
pub fn coarseNs() i64 {
    var ts: linux.timespec = undefined;
    _ = std.posix.system.clock_gettime(.MONOTONIC_COARSE, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + @as(i64, ts.nsec);
}

/// Pin the calling epoll worker thread to the `worker_idx`-th CPU permitted by the process's
/// inherited affinity mask (respecting `taskset` and cgroup/Docker `--cpuset-cpus`).
pub fn pinWorker(worker_idx: usize, worker_count: usize) void {
    var mask: linux.cpu_set_t = @splat(0);
    if (linux.errno(linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &mask)) != .SUCCESS) return;
    var allowed: usize = 0;
    for (mask) |word| allowed += @popCount(word);
    if (allowed == 0 or worker_count > allowed) return;
    var seen: usize = 0;
    for (mask, 0..) |word, w_idx| {
        var bits = word;
        while (bits != 0) {
            const bit: usize = @ctz(bits);
            bits &= bits - 1;
            if (seen == worker_idx) {
                var single: linux.cpu_set_t = @splat(0);
                single[w_idx] = @as(usize, 1) << @intCast(bit);
                linux.sched_setaffinity(0, &single) catch {};
                return;
            }
            seen += 1;
        }
    }
}

pub const BoundListener = struct {
    fd: i32,
    address: net.IpAddress,
};

/// Accepted sockets inherit TCP_NODELAY on Linux.
pub fn openListener(address: net.IpAddress, reuse_address: bool, reuse_port: bool, backlog: u32, nonblock: bool) !BoundListener {
    const is_ip6 = address == .ip6;
    const domain: u32 = if (is_ip6) linux.AF.INET6 else linux.AF.INET;
    const flags: u32 = linux.SOCK.STREAM | linux.SOCK.CLOEXEC | (if (nonblock) @as(u32, linux.SOCK.NONBLOCK) else 0);
    const rc = linux.socket(domain, flags, linux.IPPROTO.TCP);
    if (linux.errno(rc) != .SUCCESS) return error.SocketCreateFailed;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);

    const on: c_int = 1;
    if (reuse_address) {
        if (linux.errno(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&on), @sizeOf(c_int))) != .SUCCESS)
            return error.SetSockOptFailed;
    }
    if (reuse_port) {
        if (linux.errno(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEPORT, std.mem.asBytes(&on), @sizeOf(c_int))) != .SUCCESS)
            return error.SetSockOptFailed;
    }
    _ = linux.setsockopt(fd, linux.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&on), @sizeOf(c_int));

    if (is_ip6) {
        var sa: linux.sockaddr.in6 = .{
            .family = linux.AF.INET6,
            .port = std.mem.nativeToBig(u16, address.ip6.port),
            .flowinfo = address.ip6.flow,
            .addr = address.ip6.bytes,
            .scope_id = address.ip6.interface.index,
        };
        if (linux.errno(linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in6))) != .SUCCESS)
            return error.AddressInUse;
    } else {
        var sa: linux.sockaddr.in = .{
            .family = linux.AF.INET,
            .port = std.mem.nativeToBig(u16, address.ip4.port),
            .addr = @bitCast(address.ip4.bytes),
        };
        if (linux.errno(linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in))) != .SUCCESS)
            return error.AddressInUse;
    }

    const qlen: u31 = @intCast(@max(4096, @min(65535, backlog)));
    if (linux.errno(linux.listen(fd, qlen)) != .SUCCESS) return error.ListenFailed;

    var bound = address;
    if (is_ip6) {
        var sa: linux.sockaddr.in6 = undefined;
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in6);
        if (linux.errno(linux.getsockname(fd, @ptrCast(&sa), &len)) == .SUCCESS) {
            bound.ip6.port = std.mem.bigToNative(u16, sa.port);
            bound.ip6.bytes = sa.addr;
            bound.ip6.interface = .{ .index = sa.scope_id };
        }
    } else {
        var sa: linux.sockaddr.in = undefined;
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        if (linux.errno(linux.getsockname(fd, @ptrCast(&sa), &len)) == .SUCCESS) {
            bound.ip4.port = std.mem.bigToNative(u16, sa.port);
            bound.ip4.bytes = @bitCast(sa.addr);
        }
    }
    return .{ .fd = fd, .address = bound };
}

pub fn init(gpa: std.mem.Allocator, io: Io, count: usize, header_ms: u32, listen_fd: i32, owns_listen: bool, exclusive_listen: bool) !Poll {
    const entries = try @import("workspace.zig").reserve(gpa, Entry, count);
    errdefer gpa.free(entries);
    const out_buf = try gpa.alloc(u8, 64 * 1024);
    errdefer gpa.free(out_buf);
    const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    if (linux.errno(ep_rc) != .SUCCESS) return error.EpollCreateFailed;
    const ep_fd: i32 = @intCast(ep_rc);
    errdefer _ = linux.close(ep_fd);

    const w_rc = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    if (linux.errno(w_rc) != .SUCCESS) return error.EventFdFailed;
    const wake_fd: i32 = @intCast(w_rc);
    errdefer _ = linux.close(wake_fd);

    const t_rc = linux.timerfd_create(.MONOTONIC, .{ .NONBLOCK = true, .CLOEXEC = true });
    if (linux.errno(t_rc) != .SUCCESS) return error.TimerFdFailed;
    const timer_fd: i32 = @intCast(t_rc);
    errdefer _ = linux.close(timer_fd);

    var wake_ev: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .ptr = wake_tag } };
    if (linux.errno(linux.epoll_ctl(ep_fd, linux.EPOLL.CTL_ADD, wake_fd, &wake_ev)) != .SUCCESS)
        return error.EpollRegistrationFailed;

    var timer_ev: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .ptr = timer_tag } };
    if (linux.errno(linux.epoll_ctl(ep_fd, linux.EPOLL.CTL_ADD, timer_fd, &timer_ev)) != .SUCCESS)
        return error.EpollRegistrationFailed;

    var listen_ev: linux.epoll_event = .{
        .events = linux.EPOLL.IN | (if (exclusive_listen) @as(u32, linux.EPOLL.EXCLUSIVE) else 0),
        .data = .{ .ptr = listen_tag },
    };
    if (linux.errno(linux.epoll_ctl(ep_fd, linux.EPOLL.CTL_ADD, listen_fd, &listen_ev)) != .SUCCESS)
        return error.EpollRegistrationFailed;

    return .{
        .fd = ep_fd,
        .wake_fd = wake_fd,
        .timer_fd = timer_fd,
        .listen_fd = listen_fd,
        .owns_listen = owns_listen,
        .exclusive_listen = exclusive_listen,
        .io = io,
        .gpa = gpa,
        .entries = entries,
        .out_buf = out_buf,
        .header_ns = @as(i64, header_ms) * std.time.ns_per_ms,
    };
}

pub fn deinit(p: *Poll) void {
    _ = linux.close(p.fd);
    _ = linux.close(p.wake_fd);
    _ = linux.close(p.timer_fd);
    if (p.owns_listen) _ = linux.close(p.listen_fd);
    for (p.timers.items) |tm| tm.reply.deinit(p.gpa);
    p.timers.deinit(p.gpa);
    for (p.entries[0..p.next_fresh]) |*e| {
        if (e.fd >= 0) _ = linux.close(e.fd);
        e.fd = -1;
        p.freeExtra(e);
    }
    p.gpa.free(p.out_buf);
    p.gpa.free(p.entries);
}

fn extraInUse(e: *const Entry, x: *const Extra) bool {
    const has_tls = if (tls_enabled) x.tls != null else false;
    return e.flags.is_ip6 or e.flags.writing or x.partial.len > 0 or x.body != null or x.stream != null or has_tls;
}

fn freeExtra(p: *Poll, e: *Entry) void {
    if (e.extra) |x| {
        if (tls_enabled) if (x.tls) |*session| {
            session.deinit();
            x.tls = null;
        };
        if (x.body) |*body| body.deinit(p.gpa);
        p.closeFile(x);
        if (x.partial.len > 0) p.gpa.free(x.partial);
        if (x.out_pending.len > 0) p.gpa.free(x.out_pending);
        p.gpa.destroy(x);
        e.extra = null;
    }
}

fn closeFile(p: *Poll, x: *Extra) void {
    const f = x.file orelse return;
    f.file.close(p.io);
    if (!f.body) p.spilled -= f.end;
    x.file = null;
}

fn startWriting(p: *Poll, e: *Entry, suspended: bool) !void {
    if (e.flags.writing) return;
    e.flags.writing = true;
    if (!suspended) try p.modifyWatch(e, linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.ET);
}

/// Send bytes `start..end` of `file`, which stays the caller's, as the socket takes them.
pub fn queueFile(p: *Poll, e: *Entry, file: Io.File, start: u64, end: u64, suspended: bool) !void {
    const x = try p.ensureExtra(e);
    if (x.file != null) return error.WriteFailed;
    const rc = linux.fcntl(file.handle, linux.F.DUPFD_CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
    x.file = .{ .file = .{ .handle = @intCast(rc), .flags = file.flags }, .pos = start, .end = end, .body = true };
    try p.startWriting(e, suspended);
}

fn spill(p: *Poll, x: *Extra, bytes: []const u8) !void {
    if (bytes.len > max_spilled_bytes - p.spilled) return error.SpillLimit;
    if (x.file == null) x.file = .{ .file = try multipart.unlinkedFile(p.io, p.gpa, spill_dir), .body = false };
    const f = &x.file.?;
    try f.file.writePositionalAll(p.io, bytes, f.end);
    f.end += bytes.len;
    p.spilled += bytes.len;
}

/// Load the next bytes to send into `out_pending`. False when nothing is left.
fn refill(p: *Poll, e: *const Entry, x: *Extra) !bool {
    if (x.file) |*f| if (f.pos < f.end) {
        const len: usize = @intCast(@min(f.end - f.pos, file_chunk));
        x.out_pending = try p.gpa.realloc(x.out_pending, len);
        x.out_sent = 0;
        if (try f.file.readPositionalAll(p.io, x.out_pending, f.pos) != len) return error.EndOfStream;
        f.pos += len;
        if (tls_enabled) if (x.tls) |*session| if (f.body) {
            var rest: []const u8 = x.out_pending;
            while (rest.len > 0) switch (session.write(rest)) {
                .bytes => |n| rest = rest[n..],
                .want_io, .failed => return error.WriteFailed,
            };
            try p.takeCipher(x, session);
        };
        return true;
    };
    if (tls_enabled) if (x.tls) |*session| if (e.flags.close_after_write and !session.closed) {
        session.shutdown();
        try p.takeCipher(x, session);
        return x.out_pending.len > 0;
    };
    return false;
}

fn takeCipher(p: *Poll, x: *Extra, session: if (tls_enabled) *Tls.Session else void) !void {
    x.out_pending = try p.gpa.realloc(x.out_pending, session.pendingOut());
    x.out_sent = 0;
    if (session.drainOut(x.out_pending) != x.out_pending.len) return error.WriteFailed;
}

pub fn ensureTls(p: *Poll, e: *Entry, ctx: if (tls_enabled) *Tls.Context else *anyopaque) !if (tls_enabled) *Tls.Session else void {
    if (!tls_enabled) return;
    const x = try p.ensureExtra(e);
    if (x.tls == null) x.tls = try ctx.newSession();
    return &x.tls.?;
}

pub fn ensureExtra(p: *Poll, e: *Entry) !*Extra {
    if (e.extra) |x| return x;
    const x = try p.gpa.create(Extra);
    x.* = .{};
    e.extra = x;
    return x;
}

/// Safe to call from any thread to wake `wait` promptly on shutdown or cancellation.
pub fn wake(p: *const Poll) void {
    const one: u64 = 1;
    _ = linux.write(p.wake_fd, std.mem.asBytes(&one), @sizeOf(u64));
}

pub fn drainWake(p: *const Poll) void {
    var val: u64 = undefined;
    _ = linux.read(p.wake_fd, std.mem.asBytes(&val), @sizeOf(u64));
}

pub fn stopListening(p: *Poll) void {
    _ = linux.shutdown(p.listen_fd, linux.SHUT.RD);
    p.wake();
}

fn watch(p: *Poll, e: *Entry, events: u32) !void {
    var ev: linux.epoll_event = .{ .events = events, .data = .{ .ptr = @intFromPtr(e) } };
    if (linux.errno(linux.epoll_ctl(p.fd, linux.EPOLL.CTL_ADD, e.fd, &ev)) != .SUCCESS)
        return error.EpollRegistrationFailed;
}

fn modifyWatch(p: *Poll, e: *Entry, events: u32) !void {
    var ev: linux.epoll_event = .{ .events = events, .data = .{ .ptr = @intFromPtr(e) } };
    if (linux.errno(linux.epoll_ctl(p.fd, linux.EPOLL.CTL_MOD, e.fd, &ev)) != .SUCCESS)
        return error.EpollRegistrationFailed;
}

pub fn suspendWatch(p: *Poll, e: *Entry) !void {
    if (linux.errno(linux.epoll_ctl(p.fd, linux.EPOLL.CTL_DEL, e.fd, null)) != .SUCCESS)
        return error.EpollRegistrationFailed;
}

pub fn acceptBurst(p: *Poll, now_ns: i64) void {
    for (0..128) |_| {
        var sa: linux.sockaddr.storage = undefined;
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
        // Keep accepted fds blocking (CLOEXEC only) so SSE / fallback std.Io.Threaded readers
        // never see EAGAIN; epoll reads/writes always pass MSG_DONTWAIT explicitly.
        const rc = linux.accept4(p.listen_fd, @ptrCast(&sa), &len, linux.SOCK.CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                const cfd: i32 = @intCast(rc);
                const e = p.allocEntry() orelse {
                    _ = linux.close(cfd);
                    continue;
                };
                e.* = .{
                    .fd = cfd,
                    .deadline_ns = now_ns + p.header_ns,
                };
                if (sa.family == linux.AF.INET) {
                    const in4: *const linux.sockaddr.in = @ptrCast(@alignCast(&sa));
                    e.peer_ip4 = @bitCast(in4.addr);
                    e.peer_port = std.mem.bigToNative(u16, in4.port);
                } else if (sa.family == linux.AF.INET6) {
                    const in6: *const linux.sockaddr.in6 = @ptrCast(@alignCast(&sa));
                    const x = p.ensureExtra(e) catch {
                        _ = linux.close(cfd);
                        p.unused.append(&e.node);
                        continue;
                    };
                    x.ip6_addr = in6.addr;
                    x.ip6_scope = in6.scope_id;
                    e.peer_port = std.mem.bigToNative(u16, in6.port);
                    e.flags.is_ip6 = true;
                }
                p.watch(e, linux.EPOLL.IN | linux.EPOLL.ET) catch {
                    _ = linux.close(cfd);
                    p.freeExtra(e);
                    p.unused.append(&e.node);
                    continue;
                };
                e.flags.in_queue = true;
                p.idle.append(&e.node);
            },
            .INTR => continue,
            // INVAL follows the shutdown that starts a stop.
            .AGAIN, .CONNABORTED, .INVAL => break,
            // Out of descriptors or memory: the level-triggered listener would spin the worker.
            else => |err| {
                std.log.warn("accept failed: {t}, retrying in {d} ms", .{ err, accept_retry_ns / std.time.ns_per_ms });
                p.watchListener(false);
                p.accept_at_ns = nowNs() + accept_retry_ns;
                break;
            },
        }
    }
}

fn watchListener(p: *Poll, on: bool) void {
    if (p.exclusive_listen) {
        if (on) {
            var ev: linux.epoll_event = .{ .events = linux.EPOLL.IN | linux.EPOLL.EXCLUSIVE, .data = .{ .ptr = listen_tag } };
            _ = linux.epoll_ctl(p.fd, linux.EPOLL.CTL_ADD, p.listen_fd, &ev);
        } else {
            _ = linux.epoll_ctl(p.fd, linux.EPOLL.CTL_DEL, p.listen_fd, null);
        }
        return;
    }
    var ev: linux.epoll_event = .{ .events = if (on) linux.EPOLL.IN else 0, .data = .{ .ptr = listen_tag } };
    _ = linux.epoll_ctl(p.fd, linux.EPOLL.CTL_MOD, p.listen_fd, &ev);
}

/// Prepare for shutdown: keep only connections that still owe or await bytes, for at most
/// `drain_ms`.
pub fn beginDrain(p: *Poll, drain_ms: u32) void {
    // Both stay level-triggered ready from here on.
    _ = linux.epoll_ctl(p.fd, linux.EPOLL.CTL_DEL, p.listen_fd, null);
    _ = linux.epoll_ctl(p.fd, linux.EPOLL.CTL_DEL, p.timer_fd, null);
    p.accept_at_ns = 0;
    for (p.entries[0..p.next_fresh]) |*e| {
        if (e.fd < 0) continue;
        const streaming = if (e.extra) |x| x.stream != null else false;
        if (streaming or (!e.flags.writing and e.body() == null)) {
            p.release(e, false);
            continue;
        }
        p.cancelTimer(e);
        p.queueSlow(e, drain_ms);
        // The batch cut short by the stop may have held this connection's only event.
        p.modifyWatch(e, linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.ET) catch p.release(e, false);
    }
}

fn allocEntry(p: *Poll) ?*Entry {
    if (p.unused.popFirst()) |node| return Entry.from(node);
    if (p.next_fresh < p.entries.len) {
        const e = &p.entries[p.next_fresh];
        p.next_fresh += 1;
        return e;
    }
    return null;
}

pub fn release(p: *Poll, e: *Entry, detached: bool) void {
    if (e.fd < 0 and !e.flags.in_queue and !e.flags.deferred and e.extra == null) return;
    if (e.flags.deferred) p.cancelTimer(e);
    if (e.extra) |x| if (x.stream) |s| if (!detached) s.pool.release(s);
    if (!detached and e.fd >= 0) _ = linux.close(e.fd);
    e.fd = -1;
    p.freeExtra(e);
    if (e.flags.in_queue) {
        p.queue(e).remove(&e.node);
        e.flags.in_queue = false;
    }
    e.flags = .{};
    p.unused.append(&e.node);
}

fn timerSiftUp(items: []Timer, start: usize) void {
    var i = start;
    while (i > 0) {
        const parent = (i - 1) >> 1;
        if (items[i].fire_ns >= items[parent].fire_ns) break;
        const tmp = items[i];
        items[i] = items[parent];
        items[parent] = tmp;
        items[i].entry.timer_idx = @intCast(i);
        items[parent].entry.timer_idx = @intCast(parent);
        i = parent;
    }
}

fn timerSiftDown(items: []Timer, start: usize) void {
    var i = start;
    const len = items.len;
    while (true) {
        const left = (i << 1) + 1;
        if (left >= len) break;
        const right = left + 1;
        var smallest = left;
        if (right < len and items[right].fire_ns < items[left].fire_ns) smallest = right;
        if (items[i].fire_ns <= items[smallest].fire_ns) break;
        const tmp = items[i];
        items[i] = items[smallest];
        items[smallest] = tmp;
        items[i].entry.timer_idx = @intCast(i);
        items[smallest].entry.timer_idx = @intCast(smallest);
        i = smallest;
    }
}

pub fn scheduleTimer(
    p: *Poll,
    e: *Entry,
    delay_ms: u32,
    callback: transport.DeferFn,
    state: [32]u8,
    meta: transport.DeferMeta,
    keep_alive: bool,
    method: std.http.Method,
) !void {
    const start_ns = nowNs();
    const fire_ns = start_ns + @as(i64, delay_ms) * std.time.ns_per_ms;
    var corr: [64]u8 = undefined;
    const clen: u8 = @intCast(@min(meta.correlation_id.len, corr.len));
    @memcpy(corr[0..clen], meta.correlation_id[0..clen]);
    const idx = p.timers.items.len;
    const reply = try meta.reply.dupe(p.gpa);
    errdefer reply.deinit(p.gpa);
    try p.timers.append(p.gpa, .{
        .fire_ns = fire_ns,
        .start_ns = start_ns,
        .entry = e,
        .callback = callback,
        .state = state,
        .request_id = meta.request_id,
        .pattern = meta.pattern,
        .metric_route = meta.metric_route,
        .correlation = corr,
        .correlation_len = clen,
        .keep_alive = keep_alive,
        .method = method,
        .reply = reply,
    });
    if (e.flags.in_queue) {
        p.queue(e).remove(&e.node);
        e.flags.in_queue = false;
    }
    e.flags.slow = false;
    e.flags.deferred = true;
    e.timer_idx = @intCast(idx);
    timerSiftUp(p.timers.items, idx);
    p.armTimer();
}

pub fn cancelTimer(p: *Poll, e: *Entry) void {
    if (!e.flags.deferred) return;
    const idx: usize = e.timer_idx;
    e.flags.deferred = false;
    p.timers.items[idx].reply.deinit(p.gpa);
    const last_idx = p.timers.items.len - 1;
    if (idx < last_idx) {
        p.timers.items[idx] = p.timers.items[last_idx];
        p.timers.items[idx].entry.timer_idx = @intCast(idx);
        p.timers.items.len = last_idx;
        timerSiftUp(p.timers.items, idx);
        timerSiftDown(p.timers.items, idx);
    } else {
        p.timers.items.len = last_idx;
    }
    p.armTimer();
}

pub fn popDueTimer(p: *Poll, now_ns: i64) ?Timer {
    if (p.timers.items.len == 0 or p.timers.items[0].fire_ns > now_ns) return null;
    const top = p.timers.items[0];
    top.entry.flags.deferred = false;
    const last_idx = p.timers.items.len - 1;
    if (last_idx > 0) {
        p.timers.items[0] = p.timers.items[last_idx];
        p.timers.items[0].entry.timer_idx = 0;
        p.timers.items.len = last_idx;
        timerSiftDown(p.timers.items, 0);
    } else {
        p.timers.items.len = 0;
    }
    return top;
}

pub fn drainTimer(p: *Poll) void {
    var expirations: u64 = undefined;
    _ = linux.read(p.timer_fd, std.mem.asBytes(&expirations), @sizeOf(u64));
    p.armed_timer_ns = 0;
}

pub fn armTimer(p: *Poll) void {
    if (p.timers.items.len == 0) {
        if (p.armed_timer_ns != 0) {
            const zero: linux.itimerspec = .{
                .it_interval = .{ .sec = 0, .nsec = 0 },
                .it_value = .{ .sec = 0, .nsec = 0 },
            };
            _ = linux.timerfd_settime(p.timer_fd, .{ .ABSTIME = true }, &zero, null);
            p.armed_timer_ns = 0;
        }
        return;
    }
    const next_ns = p.timers.items[0].fire_ns;
    // Coalesce timerfd wakeups upward to 250 us buckets: no timer ever fires early, while
    // thousands of concurrent timers share one timerfd_settime syscall per tick.
    const bucket_ns: i64 = 250_000;
    const target_ns = @max(@divTrunc(next_ns + bucket_ns - 1, bucket_ns) * bucket_ns, 1);
    if (target_ns == p.armed_timer_ns) return;
    const spec: linux.itimerspec = .{
        .it_interval = .{ .sec = 0, .nsec = 0 },
        .it_value = .{
            .sec = @divTrunc(target_ns, std.time.ns_per_s),
            .nsec = @mod(target_ns, std.time.ns_per_s),
        },
    };
    _ = linux.timerfd_settime(p.timer_fd, .{ .ABSTIME = true }, &spec, null);
    p.armed_timer_ns = target_ns;
}

pub fn refresh(p: *Poll, e: *Entry) void {
    p.enqueue(e, false, p.header_ns);
}

pub fn queueSlow(p: *Poll, e: *Entry, ms: u32) void {
    p.enqueue(e, true, @as(i64, ms) * std.time.ns_per_ms);
}

fn enqueue(p: *Poll, e: *Entry, slow: bool, wait_ns: i64) void {
    if (e.flags.in_queue) p.queue(e).remove(&e.node);
    e.flags.slow = slow;
    e.flags.in_queue = true;
    e.deadline_ns = nowNs() + wait_ns;
    p.queue(e).append(&e.node);
}

fn queue(p: *Poll, e: *const Entry) *List {
    return if (e.flags.slow) &p.slow else &p.idle;
}

/// Whether a small chunked body, final chunk included, is already buffered in its plainest form.
pub fn chunkedComplete(buf: []const u8, limit: u64) bool {
    var pos: usize = 0;
    var total: usize = 0;
    while (true) {
        if (pos >= buf.len) return false;
        var size: usize = 0;
        var digits: usize = 0;
        while (pos < buf.len) : (pos += 1) {
            const c = buf[pos];
            const d: usize = switch (c) {
                '0'...'9' => c - '0',
                'a'...'f' => c - 'a' + 10,
                'A'...'F' => c - 'A' + 10,
                '\r' => break,
                else => return false,
            };
            if (digits >= @sizeOf(usize) * 2) return false;
            size = (size << 4) | d;
            digits += 1;
        }
        if (digits == 0) return false;
        if (pos + 1 >= buf.len) return false;
        if (buf[pos] != '\r' or buf[pos + 1] != '\n') return false;
        pos += 2;
        if (size == 0) {
            if (pos + 1 >= buf.len) return false;
            return buf[pos] == '\r' and buf[pos + 1] == '\n';
        }
        if (size > limit - total) return false;
        if (buf.len - pos < 2 or size > buf.len - pos - 2) return false;
        if (buf[pos + size] != '\r' or buf[pos + size + 1] != '\n') return false;
        total += size;
        pos += size + 2;
    }
}

pub fn watchOut(p: *Poll, e: *Entry) !void {
    try p.watch(e, linux.EPOLL.OUT | linux.EPOLL.ET);
}

pub fn park(p: *Poll, e: *Entry, partial: []const u8, suspended: bool) !void {
    if (partial.len == 0) {
        if (e.extra) |x| if (x.partial.len > 0) {
            p.gpa.free(x.partial);
            x.partial = &.{};
            if (!extraInUse(e, x)) {
                p.gpa.destroy(x);
                e.extra = null;
            }
        };
    } else {
        const x = try p.ensureExtra(e);
        if (partial.len != x.partial.len) x.partial = try p.gpa.realloc(x.partial, partial.len);
        @memcpy(x.partial, partial);
    }
    // A writable socket reports OUT at once, which brings a connection with pending input back
    // after its neighbors.
    const out: u32 = if (e.flags.writing or e.flags.pending_read) linux.EPOLL.OUT else 0;
    const events = linux.EPOLL.IN | linux.EPOLL.ET | out;
    if (suspended) try p.watch(e, events) else if (e.flags.pending_read and !e.flags.writing and !e.flags.deferred) try p.modifyWatch(e, events);
}

/// Returns false when the connection should be closed.
pub fn flushPending(p: *Poll, e: *Entry) bool {
    const x = e.extra orelse return true;
    const until_ns = nowNs() + turn_ns;
    while (true) {
        while (x.out_sent < x.out_pending.len) {
            const rem = x.out_pending[x.out_sent..];
            const rc = linux.sendto(e.fd, rem.ptr, rem.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return false;
                    x.out_sent += rc;
                },
                .INTR => continue,
                .AGAIN => return true,
                else => return false,
            }
        }
        const more = p.refill(e, x) catch |err| {
            if (err == error.Canceled) p.io.recancel();
            return false;
        };
        if (!more) break;
        if (nowNs() >= until_ns) {
            // Modifying the watch reports a socket that is still writable again.
            p.modifyWatch(e, linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.ET) catch return false;
            return true;
        }
    }
    p.closeFile(x);
    p.gpa.free(x.out_pending);
    x.out_pending = &.{};
    x.out_sent = 0;
    e.flags.writing = false;
    if (e.flags.close_after_write) return false;
    p.modifyWatch(e, linux.EPOLL.IN | linux.EPOLL.ET) catch return false;
    if (!extraInUse(e, x)) {
        p.gpa.destroy(x);
        e.extra = null;
    }
    return true;
}

/// Non-blocking `std.Io.Writer` writing directly to an epoll socket and parking any EAGAIN
/// tail on the connection entry so slow clients never stall the worker.
pub const Writer = struct {
    poll: *Poll,
    entry: *Entry,
    suspended: bool,
    interface: Io.Writer,

    pub fn init(poll: *Poll, entry: *Entry, suspended: bool) Writer {
        return .{
            .poll = poll,
            .entry = entry,
            .suspended = suspended,
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = poll.out_buf,
                .end = 0,
            },
        };
    }

    fn enqueue(self: *Writer, bytes: []const u8) Io.Writer.Error!void {
        if (bytes.len == 0) return;
        const e = self.entry;
        const x = self.poll.ensureExtra(e) catch return error.WriteFailed;
        const existing = x.out_pending.len - x.out_sent;
        const total = existing + bytes.len;
        if (e.sendingBody()) return error.WriteFailed;
        if (x.file != null or total > max_pending_bytes) {
            self.poll.spill(x, bytes) catch |err| {
                if (err == error.Canceled) self.poll.io.recancel();
                return error.WriteFailed;
            };
        } else if (x.out_sent > 0) {
            const next = self.poll.gpa.alloc(u8, total) catch return error.WriteFailed;
            if (existing > 0) @memcpy(next[0..existing], x.out_pending[x.out_sent..]);
            @memcpy(next[existing..total], bytes);
            self.poll.gpa.free(x.out_pending);
            x.out_pending = next;
            x.out_sent = 0;
        } else {
            x.out_pending = self.poll.gpa.realloc(x.out_pending, total) catch return error.WriteFailed;
            @memcpy(x.out_pending[existing..total], bytes);
        }
        self.poll.startWriting(e, self.suspended) catch return error.WriteFailed;
    }

    fn sendChunk(self: *Writer, bytes: []const u8) Io.Writer.Error!void {
        if (bytes.len == 0) return;
        const e = self.entry;
        if (e.flags.writing) return self.enqueue(bytes);
        var sent: usize = 0;
        while (sent < bytes.len) {
            const rem = bytes[sent..];
            const rc = linux.sendto(e.fd, rem.ptr, rem.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.WriteFailed;
                    sent += rc;
                },
                .INTR => continue,
                .AGAIN => return self.enqueue(rem),
                else => return error.WriteFailed,
            }
        }
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Writer = @fieldParentPtr("interface", w);
        const buffered = w.buffered();
        w.end = 0;

        if (!self.entry.flags.writing and buffered.len > 0 and data.len == 1 and splat == 1 and data[0].len > 0) {
            var iov = [2]std.posix.iovec_const{
                .{ .base = buffered.ptr, .len = buffered.len },
                .{ .base = data[0].ptr, .len = data[0].len },
            };
            var msg: linux.msghdr_const = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 2,
                .control = null,
                .controllen = 0,
                .flags = 0,
            };
            const total = buffered.len + data[0].len;
            while (true) {
                const rc = linux.sendmsg(self.entry.fd, &msg, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL);
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        if (rc == 0) return error.WriteFailed;
                        if (rc == total) return data[0].len;
                        if (rc < buffered.len) {
                            try self.sendChunk(buffered[rc..]);
                            try self.sendChunk(data[0]);
                        } else {
                            try self.sendChunk(data[0][rc - buffered.len ..]);
                        }
                        return data[0].len;
                    },
                    .INTR => continue,
                    .AGAIN => {
                        try self.enqueue(buffered);
                        try self.enqueue(data[0]);
                        return data[0].len;
                    },
                    else => return error.WriteFailed,
                }
            }
        }

        try self.sendChunk(buffered);
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            try self.sendChunk(slice);
            consumed += slice.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try self.sendChunk(pattern);
            consumed += pattern.len;
        }
        return consumed;
    }
};

// Expire only between batches. Closing and reusing an entry while its event is
// still in the batch would let a stale event operate on a different socket.
pub fn expire(p: *Poll) i32 {
    const now = nowNs();
    var timeout: i32 = -1;
    if (p.accept_at_ns != 0) {
        if (now >= p.accept_at_ns) {
            p.accept_at_ns = 0;
            p.watchListener(true);
        } else timeout = @intCast(@divTrunc(p.accept_at_ns - now, std.time.ns_per_ms) + 1);
    }
    for ([_]*List{ &p.idle, &p.slow }) |queue_list| while (queue_list.first) |first| {
        const e = Entry.from(first);
        const rem_ns = e.deadline_ns - now;
        if (rem_ns > 0) {
            const ms: i64 = @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
            const clamped: i32 = @intCast(@min(ms, std.math.maxInt(i32)));
            timeout = if (timeout < 0) clamped else @min(timeout, clamped);
            break;
        }
        p.release(e, false);
    };
    return timeout;
}

pub fn wait(p: *Poll, events: *Events, now_ns: *i64, timeout: i32) ![]linux.epoll_event {
    const rc = linux.epoll_wait(p.fd, events, events.len, timeout);
    now_ns.* = nowNs();
    switch (linux.errno(rc)) {
        .SUCCESS => return events[0..rc],
        .INTR => return events[0..0],
        else => return error.EpollWaitFailed,
    }
}
