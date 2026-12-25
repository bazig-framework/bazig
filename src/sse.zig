//! A handler on a route registered with `app.sse` calls `ctx.sse()` to hand its connection to the
//! server's stream pool, which frees the worker. The pool also carries WebSockets (`websocket.zig`).
//!
//! Zig 0.17.1 `Io.Threaded` can't batch `net_*` operations on Windows, and its `file_*` operations
//! fail on sockets there, so Windows submits the AFD receive and send requests that `std` uses
//! internally. POSIX waits on the descriptors in one `poll`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const windows = std.os.windows;
const is_windows = builtin.os.tag == .windows;
const Response = @import("http.zig").Response;
const is_linux = builtin.os.tag == .linux;
const linux = std.os.linux;
const epoll = if (is_linux) @import("epoll.zig") else void;
const websocket = @import("websocket.zig");
const Registry = @import("metrics.zig").Registry;

pub const buffer_bytes = 16 * 1024;
/// Extra room for the control frames that follow a full buffer.
const slot_bytes = buffer_bytes + 256;
// shortcut: outside Linux, queued events wait up to one tick while streams are open, add a wake
// socket if latency matters there.
const tick: Io.Clock.Duration = .{ .raw = .fromMilliseconds(10), .clock = .awake };

/// `event` and `id` must not contain CR, LF or NUL.
pub const Event = struct {
    event: ?[]const u8 = null,
    id: ?[]const u8 = null,
    retry: ?u32 = null,
    data: []const u8 = "",

    pub fn write(e: Event, w: *Io.Writer) (Io.Writer.Error || error{InvalidEvent})!void {
        for ([_]?[]const u8{ e.event, e.id }) |field| if (field) |value| {
            if (std.mem.findAny(u8, value, "\r\n\x00") != null) return error.InvalidEvent;
        };
        if (e.event) |value| try w.print("event: {s}\n", .{value});
        if (e.id) |value| try w.print("id: {s}\n", .{value});
        if (e.retry) |value| try w.print("retry: {d}\n", .{value});
        var rest = e.data;
        while (true) {
            const end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
            try w.print("data: {s}\n", .{rest[0..end]});
            if (end == rest.len) break;
            const crlf = rest[end] == '\r' and end + 1 < rest.len and rest[end + 1] == '\n';
            rest = rest[end + @as(usize, if (crlf) 2 else 1) ..];
        }
        try w.writeAll("\n");
    }
};

pub const Limits = struct {
    /// Concurrent streams on this route.
    max_streams: u32,
};

/// The live count for one route, guarded by the pool mutex. The application owns it.
pub const Route = struct {
    max_streams: u32,
    active: u32 = 0,
    /// Route name, or pattern when unnamed; borrowed from the application's route table.
    label: []const u8 = "-",
    /// Set on WebSocket routes.
    socket: ?websocket.Limits = null,

    pub fn publish(route: *const Route, registry: *Registry) void { // internal
        if (route.socket != null) registry.setWebsocketConnections(route.label, route.active) else registry.setSseStreams(route.label, route.active);
    }
};

/// A handle for sending to one stream from any thread. Do not use it after the server is
/// deinitialized.
pub const Stream = struct {
    pool: *Pool,
    index: u32,
    generation: u32,

    /// Returns `error.StreamClosed` once the client left or the server is stopping; drop the handle
    /// then. `error.BufferFull` means that queued events leave no room for this one: the stream
    /// stays open, so skip the event, retry shortly or call `close`.
    pub fn send(s: Stream, event: Event) error{ StreamClosed, BufferFull, InvalidEvent, EventTooLarge }!void {
        return s.enqueue(event);
    }

    pub fn enqueue(s: Stream, item: anytype) !void { // internal
        const pool = s.pool;
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        const slot = pool.find(s) orelse return error.StreamClosed;
        slot.compact();
        var w: Io.Writer = .fixed(slot.out[@min(slot.len, buffer_bytes)..buffer_bytes]);
        item.write(&w) catch |err| switch (err) {
            error.WriteFailed => return if (slot.sent == slot.len) error.EventTooLarge else error.BufferFull,
            else => |e| return e,
        };
        slot.len += w.buffered().len;
        pool.signal();
    }

    pub fn close(s: Stream) void {
        s.end(1000);
    }

    /// `code` goes in the close frame of a WebSocket.
    pub fn end(s: Stream, code: u16) void { // internal
        const pool = s.pool;
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        if (pool.find(s)) |slot| slot.end(code);
        pool.signal();
    }
};

pub const Link = struct {
    pool: *Pool,
    socket: net.Stream,
    /// Set once the pool owns the socket; the worker must not close it then.
    detached: bool = false,
    /// The epoll connection being served, if any.
    entry: if (is_linux) ?*const epoll.Entry else void = if (is_linux) null else {},
    /// Set when the socket still owes earlier bytes: the epoll loop flushes them, then calls
    /// `Pool.adopt`.
    waiting: ?Stream = null,
    /// A WebSocket whose handler is still running. No message may be read before it returns.
    held: ?Stream = null,

    pub fn start(link: *Link, route: *Route, res: *Response) !?Stream {
        if (res.committed) return error.ResponseCommitted;
        if (res.request.head.method == .HEAD) {
            try res.beginEvents();
            return null;
        }
        const stream = try link.reserve(route, res, null) orelse return null;
        errdefer link.pool.release(stream);
        try res.beginEvents();
        link.handOver(stream);
        return stream;
    }

    /// Takes over `session`.
    pub fn upgrade(link: *Link, route: *Route, res: *Response, key: []const u8, session: *websocket.Session) !?Stream { // internal
        const stream = link.reserve(route, res, session) catch |err| {
            session.destroy(link.pool.gpa);
            return err;
        } orelse {
            session.destroy(link.pool.gpa);
            return null;
        };
        errdefer link.pool.release(stream);
        try res.beginUpgrade(key);
        session.accepted = true;
        link.held = stream;
        return stream;
    }

    /// Call once the handler returned.
    pub fn finish(link: *Link, failed: bool) void { // internal
        const stream = link.held orelse return;
        link.held = null;
        if (failed) stream.end(1011);
        link.handOver(stream);
    }

    fn reserve(link: *Link, route: *Route, res: *Response, session: ?*websocket.Session) !?Stream {
        if (link.pool.reserve(route, session)) |stream| return stream;
        res.retry_after = "1";
        try res.send(.service_unavailable, "Too many streams");
        return null;
    }

    fn handOver(link: *Link, stream: Stream) void {
        const blocked = if (is_linux) if (link.entry) |e| e.flags.writing else false else false;
        if (blocked) link.waiting = stream else link.pool.adopt(stream, link.socket);
        link.detached = true;
    }
};

const Slot = struct {
    state: enum { free, reserved, open, closing } = .free,
    generation: u32 = 0,
    /// Null until the pool owns the connection.
    socket: ?net.Stream = null,
    route: *Route = undefined,
    session: ?*websocket.Session = null,
    /// Senders append past `len`; the loop owns the armed write of out[sent..len].
    out: []u8,
    sent: usize = 0,
    len: usize = 0,
    scratch: [64]u8 = undefined,
    // Operation arguments must stay put while the operation is armed.
    read_vec: if (is_windows) [1]windows.AFD.WSABUF(.@"var") else [1][]u8 = undefined,
    write_vec: if (is_windows) [1]windows.AFD.WSABUF(.@"const") else [1][]const u8 = undefined,
    read_info: if (is_windows) windows.AFD.RECV_INFO else void = undefined,
    write_info: if (is_windows) windows.AFD.SEND_INFO else void = undefined,
    reading: bool = false,
    writing: bool = false,
    dead: bool = false,
    /// Bytes were already waiting at the last heartbeat and none has left since.
    stalled: bool = false,
    ending: bool = false,
    abort_at: ?Io.Clock.Timestamp = null,

    fn compact(s: *Slot) void {
        if (s.writing or s.sent == 0) return;
        std.mem.copyForwards(u8, s.out, s.out[s.sent..s.len]);
        s.len -= s.sent;
        s.sent = 0;
    }

    fn queue(s: *Slot, bytes: []const u8) void {
        s.compact();
        if (s.out.len - s.len < bytes.len) {
            s.dead = true;
            return;
        }
        @memcpy(s.out[s.len..][0..bytes.len], bytes);
        s.len += bytes.len;
    }

    fn end(s: *Slot, code: ?u16) void {
        if (s.ending) return;
        s.ending = true;
        if (s.session == null) return;
        var bytes: [2]u8 = undefined;
        if (code) |value| std.mem.writeInt(u16, &bytes, value, .big);
        s.queueFrame(.connection_close, bytes[0..if (code == null) 0 else 2]);
    }

    fn queueFrame(s: *Slot, opcode: std.http.Server.WebSocket.Opcode, data: []const u8) void {
        var buf: [2 + 125]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        (websocket.Frame{ .opcode = opcode, .data = data }).write(&w) catch unreachable;
        s.queue(w.buffered());
    }

    fn beat(s: *Slot) void {
        // While a callback runs nothing is read, so silence proves nothing.
        const silent = if (s.session) |session| !session.heard and s.reading else false;
        if (silent or s.stalled) {
            s.dead = true;
            return;
        }
        // Waiting bytes test the connection as well as a heartbeat would.
        if (s.sent < s.len) {
            s.stalled = true;
            return;
        }
        const session = s.session orelse return s.queue(": \n\n");
        session.heard = false;
        s.queueFrame(.ping, "");
    }

    /// Parse up to the next message, answering control frames on the way.
    fn parse(s: *Slot) void {
        const session = s.session.?;
        while (!s.ending and !s.dead) switch (session.in.next()) {
            .more => return,
            .message => |message| {
                session.ready = message;
                return;
            },
            .ping => |data| s.queueFrame(.pong, data),
            .pong => {},
            .close, .fail => |code| s.end(code),
        };
    }

    fn file(s: *const Slot, nonblocking: bool) Io.File {
        return .{ .handle = s.socket.?.socket.handle, .flags = .{ .nonblocking = nonblocking } };
    }

    fn kill(s: *Slot, io: Io) void {
        if (!is_windows) return s.socket.?.shutdown(io, .both) catch {};
        var info: windows.AFD.PARTIAL_DISCONNECT_INFO = .{
            .DisconnectMode = .{ .SEND = true, .RECEIVE = true, .ABORTIVE = s.dead },
            .Timeout = -1,
        };
        _ = io.operate(.{ .device_io_control = .{
            .file = s.file(false),
            .code = windows.IOCTL.AFD.PARTIAL_DISCONNECT,
            .in = std.mem.asBytes(&info),
        } }) catch {};
    }

    fn readOp(s: *Slot) Io.Operation {
        var into: []u8 = &s.scratch;
        // After a close frame, input is only drained.
        if (s.session) |session| into = if (s.ending) session.in.buf else session.in.space();
        if (!is_windows) {
            s.read_vec = .{into};
            return .{ .file_read_streaming = .{ .file = s.file(true), .data = &s.read_vec } };
        }
        s.read_vec = .{.{ .len = @intCast(into.len), .buf = into.ptr }};
        s.read_info = .{
            .BufferArray = &s.read_vec,
            .BufferCount = 1,
            .AfdFlags = .{ .NO_FAST_IO = true, .OVERLAPPED = true },
            .TdiFlags = .{ .NORMAL = true },
        };
        return .{ .device_io_control = .{ .file = s.file(true), .code = windows.IOCTL.AFD.RECEIVE, .in = std.mem.asBytes(&s.read_info) } };
    }

    fn writeOp(s: *Slot) Io.Operation {
        const bytes = s.out[s.sent..s.len];
        if (!is_windows) {
            s.write_vec = .{bytes};
            return .{ .file_write_streaming = .{ .file = s.file(true), .data = &s.write_vec } };
        }
        s.write_vec = .{.{ .len = @intCast(bytes.len), .buf = bytes.ptr }};
        s.write_info = .{
            .BufferArray = &s.write_vec,
            .BufferCount = 1,
            .AfdFlags = .{ .NO_FAST_IO = true, .OVERLAPPED = true },
            .TdiFlags = .{},
        };
        return .{ .device_io_control = .{ .file = s.file(true), .code = windows.IOCTL.AFD.SEND, .in = std.mem.asBytes(&s.write_info) } };
    }

    /// Bytes moved, or null when the connection ended.
    fn moved(result: Io.Operation.Result) ?usize {
        return switch (result) {
            .file_read_streaming => |r| r catch null,
            .file_write_streaming => |r| r catch null,
            // A Windows receive of nothing is the end of the stream.
            .device_io_control => |iosb| if (is_windows and iosb.u.Status == .SUCCESS) iosb.Information else null,
            else => unreachable,
        };
    }

    fn received(s: *Slot, size: ?usize) void {
        s.reading = false;
        const session = s.session orelse {
            s.dead = true;
            return;
        };
        const n = size orelse 0;
        if (n == 0) {
            s.dead = true;
            return;
        }
        session.heard = true;
        // The read may have been armed before the close was queued; its bytes are dropped either way.
        if (s.ending) return;
        session.in.len += n;
        s.parse();
    }
};

/// The server owns it and runs `run` as one task.
pub const Pool = struct {
    io: Io,
    gpa: std.mem.Allocator,
    slots: []Slot,
    bytes: []u8,
    storage: []Io.Operation.Storage,
    heartbeat: Io.Clock.Duration,
    drain: Io.Clock.Duration,
    metrics: ?*Registry = null,
    wake: Io.Event = .unset,
    /// An eventfd that ends the loop's wait for socket operations.
    wake_file: if (is_linux) Io.File else void,
    wake_buf: [8]u8 = undefined,
    wake_vec: [1][]u8 = undefined,
    /// WebSocket callbacks, at most `max_tasks` at a time.
    tasks: Io.Group = .init,
    max_tasks: usize = 1,
    mutex: Io.Mutex = .init,
    // Guarded by `mutex`.
    stopping: bool = false,
    active: usize = 0,
    running: usize = 0,
    /// Where to start handing out callbacks, so that one busy socket cannot starve the rest.
    turn: usize = 0,
    stop_at: ?Io.Clock.Timestamp = null,
    signaled: bool = false,

    /// Allocates `streams` slots of `buffer_bytes` each up front.
    pub fn init(gpa: std.mem.Allocator, io: Io, streams: usize, heartbeat_ms: u32, drain_ms: u32, metrics: ?*Registry) !Pool {
        const slots = try gpa.alloc(Slot, streams);
        errdefer gpa.free(slots);
        const bytes = try @import("workspace.zig").reserve(gpa, u8, streams * slot_bytes);
        errdefer gpa.free(bytes);
        const storage = try gpa.alloc(Io.Operation.Storage, 2 * streams + @intFromBool(is_linux));
        errdefer gpa.free(storage);
        const wake_file = if (is_linux) file: {
            const rc = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
            if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
            break :file Io.File{ .handle = @intCast(rc), .flags = .{ .nonblocking = true } };
        };
        for (slots, 0..) |*slot, i| slot.* = .{ .out = bytes[i * slot_bytes ..][0..slot_bytes] };
        return .{
            .io = io,
            .gpa = gpa,
            .slots = slots,
            .bytes = bytes,
            .storage = storage,
            .heartbeat = .{ .raw = .fromMilliseconds(heartbeat_ms), .clock = .awake },
            .drain = .{ .raw = .fromMilliseconds(drain_ms), .clock = .awake },
            .metrics = metrics,
            .wake_file = wake_file,
        };
    }

    /// The loop and every request must have ended.
    pub fn deinit(pool: *Pool) void {
        // A canceled worker can leave a stream it never handed over.
        for (pool.slots) |*slot| if (slot.state == .reserved) {
            slot.state = .closing;
        };
        pool.abandon();
        if (is_linux) pool.wake_file.close(pool.io);
        pool.gpa.free(pool.storage);
        pool.gpa.free(pool.bytes);
        pool.gpa.free(pool.slots);
    }

    pub fn stop(pool: *Pool) void {
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        pool.stopping = true;
        pool.signal();
    }

    /// Call with the mutex held.
    fn signal(pool: *Pool) void {
        pool.wake.set(pool.io);
        if (!is_linux or pool.signaled) return;
        pool.signaled = true;
        const one: u64 = 1;
        _ = linux.write(pool.wake_file.handle, std.mem.asBytes(&one), 8);
    }

    /// Close what is left without a loop. No callback may be running.
    fn abandon(pool: *Pool) void {
        for (pool.slots, 0..) |*slot, i| {
            if (slot.state != .open and slot.state != .closing) continue;
            if (slot.socket) |socket| socket.close(pool.io);
            slot.state = .closing;
            if (slot.session) |session| if (session.accepted) session.on_close(&session.state, pool.socketAt(i));
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            pool.free(slot);
        }
    }

    fn socketAt(pool: *Pool, i: usize) websocket.Socket {
        return .{ .stream = .{ .pool = pool, .index = @intCast(i), .generation = pool.slots[i].generation } };
    }

    pub fn count(pool: *Pool) usize {
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        return pool.active;
    }

    fn find(pool: *Pool, s: Stream) ?*Slot {
        const slot = &pool.slots[s.index];
        if (slot.generation != s.generation or pool.stopping or slot.dead or slot.ending) return null;
        return if (slot.state == .reserved or slot.state == .open) slot else null;
    }

    fn reserve(pool: *Pool, route: *Route, session: ?*websocket.Session) ?Stream {
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        if (pool.stopping or route.active >= route.max_streams) return null;
        for (pool.slots, 0..) |*slot, i| {
            if (slot.state != .free) continue;
            slot.* = .{ .out = slot.out, .generation = slot.generation, .state = .reserved, .route = route, .session = session };
            route.active += 1;
            pool.active += 1;
            if (pool.metrics) |m| route.publish(m);
            return .{ .pool = pool, .index = @intCast(i), .generation = slot.generation };
        }
        return null;
    }

    pub fn adopt(pool: *Pool, s: Stream, socket: net.Stream) void { // internal
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        const slot = &pool.slots[s.index];
        slot.socket = socket;
        slot.state = .open;
        pool.signal();
    }

    pub fn release(pool: *Pool, s: Stream) void { // internal
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        const slot = &pool.slots[s.index];
        if (slot.session) |session| if (session.accepted) {
            slot.state = .closing;
            return pool.signal();
        };
        pool.free(slot);
    }

    fn free(pool: *Pool, slot: *Slot) void {
        if (slot.session) |session| session.destroy(pool.gpa);
        slot.session = null;
        slot.state = .free;
        slot.generation +%= 1;
        slot.route.active -= 1;
        pool.active -= 1;
        if (pool.metrics) |m| slot.route.publish(m);
    }

    /// Slots never move, because armed operations point into them. Windows can't cancel one
    /// operation, and `Batch.cancel` there waits for a completion first, so an ending stream is
    /// disconnected and its slot reused only after its armed operations complete.
    pub fn run(pool: *Pool) (Io.Cancelable || Io.ConcurrentError)!void {
        const io = pool.io;
        var batch: Io.Batch = .init(pool.storage);
        var beat: Io.Clock.Timestamp = .fromNow(io, pool.heartbeat);
        // Failures only: a stop drains through the loop. Disconnect first so that the cancel
        // finds completions, and close the sockets after it.
        errdefer pool.abandon();
        defer pool.tasks.cancel(io);
        // Also frees the poll list that POSIX allocates past 64 operations.
        defer batch.cancel(io);
        errdefer for (pool.slots) |*slot| if ((slot.state == .open or slot.state == .closing) and slot.socket != null) {
            slot.dead = true;
            slot.kill(io);
        };
        if (is_linux) pool.armWake(&batch);
        while (true) {
            pool.wake.reset();
            switch (pool.arm(&batch, &beat)) {
                .sockets => {},
                .callbacks => {
                    pool.wake.waitTimeout(io, .{ .duration = tick }) catch |err| switch (err) {
                        error.Timeout => {},
                        error.Canceled => return error.Canceled,
                    };
                    continue;
                },
                .overdue => {
                    pool.tasks.cancel(io);
                    continue;
                },
                .nothing => {
                    pool.mutex.lockUncancelable(io);
                    const done = pool.stopping and pool.active == countReserved(pool);
                    pool.mutex.unlock(io);
                    if (done) return;
                    try pool.wake.wait(io);
                    continue;
                },
            }
            batch.awaitConcurrent(io, .{ .duration = tick }) catch |err| switch (err) {
                error.Timeout => {},
                else => |e| return e,
            };
            pool.mutex.lockUncancelable(io);
            defer pool.mutex.unlock(io);
            while (batch.next()) |done| {
                if (is_linux and done.index == 2 * pool.slots.len) {
                    pool.signaled = false;
                    pool.armWake(&batch);
                    continue;
                }
                const slot = &pool.slots[done.index / 2];
                if (done.index % 2 == 0) {
                    slot.received(Slot.moved(done.result));
                } else {
                    slot.writing = false;
                    if (Slot.moved(done.result)) |sent| {
                        slot.sent += sent;
                        slot.stalled = false;
                    } else slot.dead = true;
                    if (slot.sent == slot.len) {
                        slot.sent = 0;
                        slot.len = 0;
                    }
                }
            }
        }
    }

    fn countReserved(pool: *Pool) usize {
        var n: usize = 0;
        for (pool.slots) |slot| n += @intFromBool(slot.state == .reserved);
        return n;
    }

    fn armWake(pool: *Pool, batch: *Io.Batch) void {
        pool.wake_vec = .{&pool.wake_buf};
        batch.addAt(@intCast(2 * pool.slots.len), .{ .file_read_streaming = .{ .file = pool.wake_file, .data = &pool.wake_vec } });
    }

    /// Start a callback unless `max_tasks` are running; the loop tries again when one ends.
    fn call(pool: *Pool, i: usize, comptime function: anytype) void {
        if (pool.running >= pool.max_tasks) return;
        const session = pool.slots[i].session.?;
        session.busy = true;
        pool.tasks.concurrent(pool.io, function, .{ pool, i }) catch {
            session.busy = false;
            return;
        };
        pool.running += 1;
        pool.turn = i + 1;
    }

    /// Runs the callback for each message already received.
    fn deliver(pool: *Pool, i: usize) void {
        const slot = &pool.slots[i];
        const session = slot.session.?;
        const socket = pool.socketAt(i);
        while (true) {
            const failure: ?anyerror = if (session.on_message(&session.state, socket, session.ready.?)) |_| null else |err| err;
            if (failure) |err| if (err != error.StreamClosed and err != error.Canceled) std.log.warn("websocket callback failed: {t}", .{err});
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            session.ready = null;
            if (failure != null) slot.end(1011);
            if (!pool.stopping) slot.parse();
            if (session.ready != null) continue;
            session.busy = false;
            session.heard = true;
            pool.running -= 1;
            return pool.signal();
        }
    }

    fn farewell(pool: *Pool, i: usize) void {
        const slot = &pool.slots[i];
        // It may release what the application owns, so a stop must not interrupt it.
        const protection = pool.io.swapCancelProtection(.blocked);
        defer _ = pool.io.swapCancelProtection(protection);
        slot.session.?.on_close(&slot.session.?.state, pool.socketAt(i));
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        pool.free(slot);
        pool.running -= 1;
        pool.signal();
    }

    /// Queue heartbeats, end and free slots, start callbacks and arm operations. Returns what to
    /// wait for: `callbacks` when no socket operation is armed, `overdue` when a callback outlived
    /// the drain period.
    fn arm(pool: *Pool, batch: *Io.Batch, beat: *Io.Clock.Timestamp) enum { nothing, callbacks, sockets, overdue } {
        const io = pool.io;
        pool.mutex.lockUncancelable(io);
        defer pool.mutex.unlock(io);
        const now: Io.Clock.Timestamp = .now(io, .awake);
        const pulse = beat.compare(.lte, now);
        if (pulse) beat.* = now.addDuration(pool.heartbeat);
        if (pool.stopping and pool.stop_at == null) pool.stop_at = now.addDuration(pool.drain);
        const overdue = if (pool.stop_at) |deadline| deadline.compare(.lte, now) else false;
        var armed = false;
        var waiting = false;
        const turn = pool.turn;
        for (0..pool.slots.len) |offset| {
            const i = (turn + offset) % pool.slots.len;
            const slot = &pool.slots[i];
            if (slot.state == .open) {
                if (pool.stopping) slot.end(1001);
                if (slot.ending and slot.abort_at == null) slot.abort_at = now.addDuration(pool.drain);
                if (pulse and !slot.ending) slot.beat();
            }
            if (slot.abort_at) |deadline| if (!slot.dead and deadline.compare(.lte, now)) {
                slot.dead = true;
                if (slot.state == .closing and slot.socket != null) slot.kill(io);
            };
            const flushed = slot.ending and !slot.writing and slot.sent == slot.len;
            if (slot.state == .open and !slot.dead and flushed) if (slot.session) |session| {
                // Closing with unread input would reset the connection and could lose the close
                // frame, so wait for the client to close first.
                if (!session.half_closed) slot.socket.?.shutdown(io, .send) catch {
                    slot.dead = true;
                };
                session.half_closed = true;
            };
            if (slot.state == .open and (slot.dead or (flushed and slot.session == null))) {
                slot.kill(io);
                slot.state = .closing;
            }
            const busy = if (slot.session) |session| session.busy else false;
            switch (slot.state) {
                .free, .reserved => {},
                .closing => if (busy) {
                    if (overdue and slot.session.?.ready != null) return .overdue;
                } else if (!slot.reading and !slot.writing) {
                    if (slot.socket) |socket| socket.close(io);
                    slot.socket = null;
                    if (slot.session) |session| {
                        session.ready = null;
                        pool.call(i, farewell);
                    } else pool.free(slot);
                },
                .open => {
                    if (slot.session) |session| if (session.ready != null and !busy) {
                        if (slot.ending) session.ready = null else pool.call(i, deliver);
                    };
                    const paused = if (slot.session) |session| session.busy or session.ready != null else false;
                    if (!slot.reading and !paused) {
                        slot.reading = true;
                        batch.addAt(@intCast(2 * i), slot.readOp());
                    }
                    if (!slot.writing and slot.sent < slot.len) {
                        slot.writing = true;
                        batch.addAt(@intCast(2 * i + 1), slot.writeOp());
                    }
                },
            }
            armed = armed or slot.reading or slot.writing;
            waiting = waiting or (slot.session != null and slot.state != .reserved);
        }
        return if (armed) .sockets else if (waiting) .callbacks else .nothing;
    }
};
