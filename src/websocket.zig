//! A handler on a route registered with `app.websocket` calls `ctx.websocket()` to hand its
//! connection to the server's stream pool (`sse.zig`), which reads and writes every socket and runs
//! message callbacks on their own tasks.
const std = @import("std");
const wire = std.http.Server.WebSocket;
const sse = @import("sse.zig");
const Context = @import("context.zig");

/// Largest message `Socket.send` accepts: the send buffer less a frame header.
pub const max_send = sse.buffer_bytes - 4;

pub const Limits = struct {
    /// Concurrent sockets on this route.
    max_sockets: u32,
    /// Largest message a client may send. Each open socket holds a buffer of this size.
    max_message: u32 = 16 * 1024,
    /// Origins such as `https://app.example.org` accepted besides the request's own host. The
    /// application borrows them.
    origins: []const []const u8 = &.{},
};

pub const Kind = enum { text, binary };

/// `data` is valid until the callback returns.
pub const Message = struct { kind: Kind, data: []const u8 };

/// A socket's callbacks run one at a time and in order; those of different sockets run
/// concurrently, on at most `Config.workers` tasks. They have no deadline, so bound the I/O they do.
pub fn Handlers(comptime State: type) type {
    return struct {
        /// An error closes the socket with 1011.
        message: fn (State, Socket, Message) anyerror!void,
        /// Runs once for every socket that `ctx.websocket` returned, after its last message, so it
        /// can free what `State` points to.
        close: ?fn (State, Socket) void = null,
    };
}

/// A handle for one socket, usable from any thread and comparable with `std.meta.eql`. Do not use
/// it after the server is deinitialized.
pub const Socket = struct {
    stream: sse.Stream,

    /// Queues one message. Returns `error.StreamClosed` once the client left or either side started
    /// closing; drop the handle then. `error.BufferFull` means that queued messages leave no room
    /// for this one: the socket stays open, so skip the message, retry shortly or call `close`.
    pub fn send(s: Socket, kind: Kind, data: []const u8) error{ StreamClosed, BufferFull, MessageTooLarge, InvalidMessage }!void {
        if (data.len > max_send) return error.MessageTooLarge;
        if (kind == .text and !std.unicode.utf8ValidateSlice(data)) return error.InvalidMessage;
        s.stream.enqueue(Frame{ .opcode = if (kind == .text) .text else .binary, .data = data }) catch |err| switch (err) {
            error.StreamClosed => return error.StreamClosed,
            error.BufferFull => return error.BufferFull,
            error.EventTooLarge => unreachable,
        };
    }

    /// Sends what is queued, then a close frame with `code`: 1000 to 1003, 1007 to 1014 or 3000 to
    /// 4999.
    pub fn close(s: Socket, code: u16) void {
        std.debug.assert(validCode(code));
        s.stream.end(code);
    }
};

pub const Frame = struct { // internal
    opcode: wire.Opcode,
    data: []const u8 = "",

    pub fn write(f: Frame, w: *std.Io.Writer) std.Io.Writer.Error!void { // internal
        try w.writeByte(@bitCast(wire.Header0{ .opcode = f.opcode, .fin = true }));
        if (f.data.len < 126) {
            try w.writeByte(@intCast(f.data.len));
        } else {
            try w.writeByte(126);
            try w.writeInt(u16, @intCast(f.data.len), .big);
        }
        try w.writeAll(f.data);
    }
};

fn validCode(code: u16) bool {
    return switch (code) {
        1000...1003, 1007...1014, 3000...4999 => true,
        else => false,
    };
}

/// Splits received bytes into messages and control frames, in place.
pub const Inbound = struct { // internal
    /// Holds a whole message plus either the header of its last frame or a control frame.
    buf: []u8,
    max: usize,
    len: usize = 0,
    /// Start of the bytes not parsed yet.
    raw: usize = 0,
    /// The message being assembled, when `kind` is set.
    start: usize = 0,
    held: usize = 0,
    kind: ?Kind = null,

    pub const overhead = 6 + 125; // internal

    pub const Step = union(enum) { // internal
        more,
        message: Message,
        ping: []const u8,
        pong,
        /// The code to answer with, or null for an empty close frame.
        close: ?u16,
        fail: ?u16,
    };

    /// Slices in the result are valid until `space` is called.
    pub fn next(in: *Inbound) Step { // internal
        while (true) {
            const bytes = in.buf[in.raw..in.len];
            if (bytes.len < 2) return .more;
            const first: wire.Header0 = @bitCast(bytes[0]);
            const second: wire.Header1 = @bitCast(bytes[1]);
            if (bytes[0] & 0x70 != 0 or !second.mask) return .{ .fail = 1002 };
            const short = @backingInt(second.payload_len);
            const pos: usize = switch (short) {
                126 => 4,
                127 => 10,
                else => 2,
            };
            if (bytes.len < pos) return .more;
            const size: u64 = switch (short) {
                126 => std.mem.readInt(u16, bytes[2..4], .big),
                127 => std.mem.readInt(u64, bytes[2..10], .big),
                else => short,
            };
            if ((short == 126 and size < 126) or (short == 127 and size <= 0xffff)) return .{ .fail = 1002 };
            const held = if (in.kind != null) in.held else 0;
            switch (first.opcode) {
                .text, .binary => if (in.kind != null) return .{ .fail = 1002 },
                .continuation => if (in.kind == null) return .{ .fail = 1002 },
                .ping, .pong, .connection_close => if (!first.fin or size > 125) return .{ .fail = 1002 },
                _ => return .{ .fail = 1002 },
            }
            const control = @backingInt(first.opcode) >= 8;
            if (!control and size > in.max - held) return .{ .fail = 1009 };
            if (bytes.len - pos < 4 + size) return .more;
            const mask = bytes[pos..][0..4].*;
            const payload = bytes[pos + 4 ..][0..@intCast(size)];
            for (payload, 0..) |*c, i| c.* ^= mask[i % 4];
            const payload_start = in.raw + pos + 4;
            in.raw = payload_start + payload.len;
            switch (first.opcode) {
                .ping => return .{ .ping = payload },
                .pong => return .pong,
                .connection_close => {
                    if (payload.len == 0) return .{ .close = null };
                    if (payload.len == 1) return .{ .fail = 1002 };
                    const code = std.mem.readInt(u16, payload[0..2], .big);
                    if (!validCode(code)) return .{ .fail = 1002 };
                    if (!std.unicode.utf8ValidateSlice(payload[2..])) return .{ .fail = 1007 };
                    return .{ .close = code };
                },
                .continuation => {
                    std.mem.copyForwards(u8, in.buf[in.start + held ..], payload);
                    in.held += payload.len;
                },
                else => {
                    in.kind = if (first.opcode == .text) .text else .binary;
                    in.start = payload_start;
                    in.held = payload.len;
                },
            }
            if (!first.fin) continue;
            const message: Message = .{ .kind = in.kind.?, .data = in.buf[in.start..][0..in.held] };
            in.kind = null;
            if (message.kind == .text and !std.unicode.utf8ValidateSlice(message.data)) return .{ .fail = 1007 };
            return .{ .message = message };
        }
    }

    /// Room for more bytes, never empty after `next` returned `more`.
    pub fn space(in: *Inbound) []u8 { // internal
        const held = if (in.kind != null) in.held else 0;
        const rest = in.len - in.raw;
        if (held > 0 and in.start > 0) std.mem.copyForwards(u8, in.buf, in.buf[in.start..][0..held]);
        if (in.raw != held) std.mem.copyForwards(u8, in.buf[held..], in.buf[in.raw..in.len]);
        in.start = 0;
        in.raw = held;
        in.len = held + rest;
        return in.buf[in.len..];
    }
};

/// What the pool keeps for a slot that carries a WebSocket. Guarded by the pool mutex, except that
/// a running callback borrows `in` and `ready`.
pub const Session = struct { // internal
    in: Inbound,
    state: [32]u8 align(8),
    on_message: *const fn (*const [32]u8, Socket, Message) anyerror!void,
    on_close: *const fn (*const [32]u8, Socket) void,
    /// The message to hand to the next callback.
    ready: ?Message = null,
    /// A callback is running.
    busy: bool = false,
    /// The handler got its socket, so `on_close` is owed.
    accepted: bool = false,
    /// Bytes arrived since the last ping.
    heard: bool = true,
    /// Our side of the connection is shut; waiting for the peer's.
    half_closed: bool = false,

    fn create(gpa: std.mem.Allocator, max: usize, state: anytype, comptime on: Handlers(@TypeOf(state))) !*Session {
        const State = @TypeOf(state);
        comptime {
            if (@sizeOf(State) > 32 or @alignOf(State) > 8)
                @compileError("websocket state must fit within 32 bytes and 8-byte alignment");
        }
        const Erased = struct {
            fn unpack(bytes: *const [32]u8) State {
                return if (@sizeOf(State) == 0) undefined else std.mem.bytesToValue(State, bytes[0..@sizeOf(State)]);
            }
            fn message(bytes: *const [32]u8, socket: Socket, value: Message) anyerror!void {
                return on.message(unpack(bytes), socket, value);
            }
            fn close(bytes: *const [32]u8, socket: Socket) void {
                if (on.close) |call| call(unpack(bytes), socket);
            }
        };
        const session = try gpa.create(Session);
        errdefer gpa.destroy(session);
        session.* = .{
            .in = .{ .buf = try gpa.alloc(u8, max + Inbound.overhead), .max = max },
            .state = @splat(0),
            .on_message = Erased.message,
            .on_close = Erased.close,
        };
        if (@sizeOf(State) > 0) @memcpy(session.state[0..@sizeOf(State)], std.mem.asBytes(&state));
        return session;
    }

    pub fn destroy(session: *Session, gpa: std.mem.Allocator) void { // internal
        gpa.free(session.in.buf);
        gpa.destroy(session);
    }
};

/// See `Context.websocket`.
pub fn accept(ctx: *Context, state: anytype, comptime on: Handlers(@TypeOf(state))) !?Socket { // internal
    const route = ctx.route.stream orelse return error.NotStreamRoute;
    const limits = route.socket orelse return error.NotStreamRoute;
    const res = ctx.response;
    if (res.committed or res.deferred) return error.ResponseCommitted;
    const key = handshakeKey(ctx) orelse {
        try res.sendWithHeaders(.upgrade_required, "Expected a WebSocket handshake", "text/plain; charset=utf-8", &.{
            .{ .name = "connection", .value = "upgrade" },
            .{ .name = "upgrade", .value = "websocket" },
            .{ .name = "sec-websocket-version", .value = "13" },
        });
        return null;
    };
    if (!allowedOrigin(ctx, limits.origins)) {
        try res.send(.forbidden, "Origin not allowed");
        return null;
    }
    // A client must wait for the reply, so these bytes could only confuse a proxy or this parser.
    if (res.request.server.reader.in.bufferedLen() > 0) {
        res.request.head.keep_alive = false;
        try res.send(.bad_request, "Unexpected data after the handshake");
        return null;
    }
    const link = res.link orelse return error.StreamsUnavailable;
    const session = try Session.create(link.pool.gpa, limits.max_message, state, on);
    return .{ .stream = try link.upgrade(route, res, key, session) orelse return null };
}

fn handshakeKey(ctx: *const Context) ?[]const u8 {
    if (ctx.method != .GET) return null;
    var upgrade = false;
    var connection = false;
    var version = false;
    var key: ?[]const u8 = null;
    var it = std.http.HeaderIterator.init(ctx.head);
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "upgrade")) {
            upgrade = upgrade or hasToken(h.value, "websocket");
        } else if (std.ascii.eqlIgnoreCase(h.name, "connection")) {
            connection = connection or hasToken(h.value, "upgrade");
        } else if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-version")) {
            version = std.mem.eql(u8, h.value, "13");
        } else if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-key")) {
            if (key != null) return null;
            key = h.value;
        }
    }
    if (!upgrade or !connection or !version) return null;
    var nonce: [16]u8 = undefined;
    const value = key orelse return null;
    const size = std.base64.standard.Decoder.calcSizeForSlice(value) catch return null;
    if (size != nonce.len) return null;
    std.base64.standard.Decoder.decode(&nonce, value) catch return null;
    return value;
}

fn hasToken(value: []const u8, token: []const u8) bool {
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |item| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, item, " \t"), token)) return true;
    return false;
}

/// Browsers send cookies with cross-site handshakes and do not apply CORS to them, so the server
/// must check. Other clients send no Origin.
fn allowedOrigin(ctx: *const Context, origins: []const []const u8) bool {
    const origin = ctx.header("origin") orelse return true;
    for (origins) |allowed| if (std.ascii.eqlIgnoreCase(origin, allowed)) return true;
    const scheme = std.mem.find(u8, origin, "://") orelse return false;
    return std.ascii.eqlIgnoreCase(origin[scheme + 3 ..], ctx.header("host") orelse return false);
}
