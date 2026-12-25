const std = @import("std");
const builtin = @import("builtin");
const b = @import("bazig");
const t = std.testing;
const io = t.io;
const ws = b.websocket;
const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };

const handshake = "Host: t\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n";

const Room = struct {
    mutex: std.Io.Mutex = .init,
    sockets: [8]ws.Socket = undefined,
    len: usize = 0,
    closed: std.atomic.Value(u32) = .init(0),
    entered: std.atomic.Value(u32) = .init(0),
    release: std.Io.Event = .unset,

    fn join(ctx: *b.Context) !void {
        const room = try ctx.service(Room);
        const socket = try ctx.websocket(room, .{ .message = receive, .close = left }) orelse return;
        room.mutex.lockUncancelable(io);
        defer room.mutex.unlock(io);
        room.sockets[room.len] = socket;
        room.len += 1;
    }

    fn receive(room: *Room, socket: ws.Socket, message: ws.Message) !void {
        if (std.mem.eql(u8, message.data, "fail")) return error.Broken;
        if (std.mem.eql(u8, message.data, "bye")) return socket.close(4000);
        if (std.mem.eql(u8, message.data, "wait")) {
            _ = room.entered.fetchAdd(1, .monotonic);
            try room.release.wait(io);
        }
        // Joined before the first message arrives, whatever the client's timing.
        if (std.mem.eql(u8, message.data, "joined")) {
            room.mutex.lockUncancelable(io);
            defer room.mutex.unlock(io);
            for (room.sockets[0..room.len]) |other| if (std.meta.eql(other, socket)) return socket.send(.text, "yes");
            return socket.send(.text, "no");
        }
        try socket.send(message.kind, message.data);
    }

    fn left(room: *Room, _: ws.Socket) void {
        _ = room.closed.fetchAdd(1, .monotonic);
    }

    fn get(room: *Room, i: usize) ws.Socket {
        room.mutex.lockUncancelable(io);
        defer room.mutex.unlock(io);
        return room.sockets[i];
    }
};

fn failAfterUpgrade(ctx: *b.Context) !void {
    _ = try ctx.websocket(try ctx.service(Room), .{ .message = Room.receive, .close = Room.left });
    return error.JoinFailed;
}

fn hello(ctx: *b.Context) !void {
    try ctx.text("hello");
}

const Fixture = struct {
    app: b.Application,
    room: Room = .{},
    server: *b.Server = undefined,
    running: bool = false,

    fn start(f: *Fixture, config: b.Config, limits: ws.Limits) !void {
        f.* = .{ .app = try .init(t.allocator, config) };
        errdefer f.app.deinit();
        try f.app.get("/", hello);
        try f.app.get("/plain", Room.join);
        try f.app.websocket("/chat", "chat", limits, Room.join);
        try f.app.websocket("/broken", "broken", limits, failAfterUpgrade);
        try f.app.provide(&f.room);
        f.app.finalize();
        f.server = try b.Server.start(&f.app, io);
        f.running = true;
    }

    fn stop(f: *Fixture) void {
        if (f.running) f.server.deinit();
        f.running = false;
    }

    fn deinit(f: *Fixture) void {
        f.stop();
        f.app.deinit();
    }

    fn waitClosed(f: *Fixture, n: u32) !void {
        for (0..500) |_| {
            if (f.room.closed.load(.monotonic) == n and f.server.streams.?.count() == 0) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.Timeout;
    }
};

const Client = struct {
    stream: std.Io.net.Stream,
    buf: [2048]u8 = undefined,
    in: std.Io.net.Stream.Reader = undefined,
    payload: [70_000]u8 = undefined,

    fn open(c: *Client, f: *Fixture, request: []const u8) !void {
        c.* = .{ .stream = try f.server.address().connect(io, .{ .mode = .stream }) };
        c.in = c.stream.reader(io, &c.buf);
        try c.write(request);
    }

    fn write(c: *Client, bytes: []const u8) !void {
        var out = c.stream.writer(io, &.{});
        try out.interface.writeAll(bytes);
    }

    fn connect(c: *Client, f: *Fixture) !void {
        try c.open(f, "GET /chat HTTP/1.1\r\n" ++ handshake ++ "\r\n");
        errdefer c.stream.close(io);
        try c.switched();
    }

    fn switched(c: *Client) !void {
        try t.expectEqualStrings("HTTP/1.1 101 Switching Protocols\r\n", try c.in.interface.takeDelimiterInclusive('\n'));
        var accepted = false;
        while (true) {
            const line = try c.in.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
            if (std.mem.eql(u8, line, "sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n")) accepted = true;
        }
        try t.expect(accepted);
    }

    /// `head` is the first byte: FIN, reserved bits and opcode.
    fn send(c: *Client, head: u8, data: []const u8) !void {
        var buf: [70_000]u8 = undefined;
        try c.write(frame(&buf, head, data));
    }

    fn expectFrame(c: *Client, head: u8, data: []const u8) !void {
        const first = try c.in.interface.takeByte();
        try t.expectEqual(head, first);
        const short = try c.in.interface.takeByte();
        const size: usize = if (short == 126) try c.in.interface.takeInt(u16, .big) else short;
        try c.in.interface.readSliceAll(c.payload[0..size]);
        try t.expectEqualSlices(u8, data, c.payload[0..size]);
    }

    fn expectClose(c: *Client, code: u16) !void {
        try c.expectFrame(0x88, &std.mem.toBytes(std.mem.nativeToBig(u16, code)));
        try t.expectError(error.EndOfStream, c.in.interface.takeByte());
    }
};

fn frame(buf: []u8, head: u8, data: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeByte(head) catch unreachable;
    if (data.len < 126) {
        w.writeByte(0x80 | @as(u8, @intCast(data.len))) catch unreachable;
    } else if (data.len <= 0xffff) {
        w.writeByte(0x80 | 126) catch unreachable;
        w.writeInt(u16, @intCast(data.len), .big) catch unreachable;
    } else {
        w.writeByte(0x80 | 127) catch unreachable;
        w.writeInt(u64, data.len, .big) catch unreachable;
    }
    const mask = [4]u8{ 0x37, 0xfa, 0x21, 0x3d };
    w.writeAll(&mask) catch unreachable;
    for (data, 0..) |c, i| w.writeByte(c ^ mask[i % 4]) catch unreachable;
    return w.buffered();
}

fn reply(f: *Fixture, request: []const u8) ![]u8 {
    var c: Client = undefined;
    try c.open(f, request);
    defer c.stream.close(io);
    return c.in.interface.allocRemaining(t.allocator, .limited(64 * 1024));
}

test "sockets echo messages without holding the only worker" {
    try echo(0);
    if (builtin.os.tag == .linux) try echo(4);
}

fn echo(connections: u32) !void {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback, .workers = 1, .epoll_connections = connections }, .{ .max_sockets = 4 });
    defer f.deinit();
    var clients: [3]Client = undefined;
    for (&clients) |*c| try c.connect(&f);
    defer for (&clients) |*c| c.stream.close(io);
    const page = try reply(&f, "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer t.allocator.free(page);
    try t.expect(std.mem.endsWith(u8, page, "hello"));
    for (&clients) |*c| {
        try c.send(0x81, "joined");
        try c.expectFrame(0x81, "yes");
        try c.send(0x81, "h\u{e9}llo");
        try c.expectFrame(0x81, "h\u{e9}llo");
        try c.send(0x82, "\x00\xff");
        try c.expectFrame(0x82, "\x00\xff");
        try c.send(0x81, "");
        try c.expectFrame(0x81, "");
    }
    // Any thread may send.
    try f.room.get(1).send(.text, "news");
    try clients[1].expectFrame(0x81, "news");
}

test "fragments join around control frames, in order, however the bytes are split" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, .{ .max_sockets = 4 });
    defer f.deinit();
    var c: Client = undefined;
    try c.connect(&f);
    defer c.stream.close(io);
    try c.send(0x01, "one ");
    try c.send(0x89, "ping");
    try c.expectFrame(0x8a, "ping");
    try c.send(0x00, "two ");
    try c.send(0x8a, "unsolicited");
    try c.send(0x80, "three");
    try c.expectFrame(0x81, "one two three");

    var buf: [64]u8 = undefined;
    const bytes = frame(&buf, 0x81, "split");
    for (bytes) |*byte| {
        try c.write(byte[0..1]);
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try c.expectFrame(0x81, "split");

    var many: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&many);
    for (0..100) |i| {
        var text: [8]u8 = undefined;
        var one: [32]u8 = undefined;
        try w.writeAll(frame(&one, 0x81, try std.fmt.bufPrint(&text, "{d}", .{i})));
    }
    try c.write(w.buffered());
    for (0..100) |i| {
        var text: [8]u8 = undefined;
        try c.expectFrame(0x81, try std.fmt.bufPrint(&text, "{d}", .{i}));
    }
}

test "messages up to max_message arrive whole and larger ones close with 1009" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, .{ .max_sockets = 4, .max_message = 10_000 });
    defer f.deinit();
    var big: [10_001]u8 = undefined;
    for (&big, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    var c: Client = undefined;
    try c.connect(&f);
    defer c.stream.close(io);
    for (0..5) |_| {
        try c.send(0x01, big[0..6000]);
        try c.send(0x80, big[6000..10_000]);
        try c.expectFrame(0x81, big[0..10_000]);
    }
    try c.send(0x01, big[0..6000]);
    try c.send(0x80, big[6000..]);
    try c.expectClose(1009);
}

test "protocol errors close with the matching code" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, .{ .max_sockets = 8 });
    defer f.deinit();
    const Case = struct { name: []const u8, bytes: []const u8, code: u16 };
    var close_buf: [16]u8 = undefined;
    var cases = [_]Case{
        .{ .name = "unmasked", .bytes = "\x81\x02hi", .code = 1002 },
        .{ .name = "reserved bit", .bytes = "\xc1\x80\x00\x00\x00\x00", .code = 1002 },
        .{ .name = "unknown data opcode", .bytes = "\x83\x80\x00\x00\x00\x00", .code = 1002 },
        .{ .name = "unknown control opcode", .bytes = "\x8b\x80\x00\x00\x00\x00", .code = 1002 },
        .{ .name = "continuation of nothing", .bytes = "\x80\x80\x00\x00\x00\x00", .code = 1002 },
        .{ .name = "new message inside another", .bytes = "\x01\x80\x00\x00\x00\x00\x81\x80\x00\x00\x00\x00", .code = 1002 },
        .{ .name = "fragmented ping", .bytes = "\x09\x80\x00\x00\x00\x00", .code = 1002 },
        .{ .name = "oversized ping", .bytes = "\x89\xfe\x00\x7e", .code = 1002 },
        .{ .name = "length not minimal", .bytes = "\x81\xfe\x00\x05", .code = 1002 },
        .{ .name = "message too big", .bytes = "\x81\xff\xff\xff\xff\xff\xff\xff\xff\xff", .code = 1009 },
        .{ .name = "invalid UTF-8", .bytes = "\x81\x81\x00\x00\x00\x00\xff", .code = 1007 },
        .{ .name = "one-byte close body", .bytes = "\x88\x81\x00\x00\x00\x00\x03", .code = 1002 },
        .{ .name = "1005 is reserved", .bytes = frame(&close_buf, 0x88, "\x03\xed"), .code = 1002 },
    };
    for (&cases, 1..) |case, n| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var c: Client = undefined;
        try c.connect(&f);
        defer c.stream.close(io);
        try c.write(case.bytes);
        try c.expectClose(case.code);
        c.stream.shutdown(io, .send) catch {};
        try f.waitClosed(@intCast(n));
        f.room.len = 0;
    }
}

test "either side can close, and the callback runs once" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, .{ .max_sockets = 4 });
    defer f.deinit();
    var clients: [4]Client = undefined;
    for (&clients) |*c| try c.connect(&f);
    try clients[0].send(0x88, "\x03\xe8done");
    try clients[0].expectClose(1000);
    try clients[1].send(0x88, "");
    try clients[1].expectFrame(0x88, "");
    try clients[2].send(0x81, "bye");
    try clients[2].expectClose(4000);
    for (&clients) |*c| c.stream.close(io);
    try f.waitClosed(4);
    try t.expectError(error.StreamClosed, f.room.get(3).send(.text, "late"));
    f.stop();
    try t.expectEqual(4, f.room.closed.load(.monotonic));
}

test "a failing handler or callback closes with 1011" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, .{ .max_sockets = 4 });
    defer f.deinit();
    var c: Client = undefined;
    try c.connect(&f);
    try c.send(0x81, "fail");
    try c.expectClose(1011);
    c.stream.close(io);
    try c.open(&f, "GET /broken HTTP/1.1\r\n" ++ handshake ++ "\r\n");
    try c.switched();
    try c.expectClose(1011);
    c.stream.close(io);
    try f.waitClosed(2);
}

test "handshakes are checked before the upgrade" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback, .streams = 4 }, .{ .max_sockets = 4, .origins = &.{"https://app.example.org"} });
    defer f.deinit();
    const get = "GET /chat HTTP/1.1\r\n";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ get ++ "Host: t\r\n\r\n", "426" },
        .{ "HEAD /chat HTTP/1.1\r\n" ++ handshake ++ "\r\n", "426" },
        .{ get ++ "Host: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 12\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n", "426" },
        .{ get ++ "Host: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: short\r\n\r\n", "426" },
        .{ get ++ handshake ++ "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n", "426" },
        .{ get ++ handshake ++ "Origin: https://evil.example\r\n\r\n", "403" },
        .{ get ++ handshake ++ "Origin: null\r\n\r\n", "403" },
        .{ get ++ handshake ++ "Origin: https://t.evil.example\r\n\r\n", "403" },
        .{ get ++ handshake ++ "Origin: http://app.example.org\r\n\r\n", "403" },
        .{ get ++ handshake ++ "\r\n\x81\x80\x00\x00\x00\x00", "400" }, // frames before the reply
        .{ "GET /plain HTTP/1.1\r\n" ++ handshake ++ "\r\n", "500" },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var c: Client = undefined;
        try c.open(&f, case[0]);
        defer c.stream.close(io);
        const line = try c.in.interface.takeDelimiterInclusive('\n');
        try t.expectEqualStrings(case[1], line[9..12]);
    }
    for ([_][]const u8{ "http://T", "https://app.example.org" }) |origin| {
        var c: Client = undefined;
        var request: [512]u8 = undefined;
        try c.open(&f, try std.fmt.bufPrint(&request, get ++ handshake ++ "Origin: {s}\r\n\r\n", .{origin}));
        defer c.stream.close(io);
        try c.switched();
    }
}

test "sockets past a cap get 503 and the gauge counts open ones" {
    var registry = b.metrics.Registry.init(t.allocator, io);
    defer registry.deinit();
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback, .metrics = &registry }, .{ .max_sockets = 1 });
    defer f.deinit();
    var c: Client = undefined;
    try c.connect(&f);
    defer c.stream.close(io);
    const busy = try reply(&f, "GET /chat HTTP/1.1\r\n" ++ handshake ++ "Connection: close\r\n\r\n");
    defer t.allocator.free(busy);
    try t.expect(std.mem.startsWith(u8, busy, "HTTP/1.1 503"));
    const text = try registry.render(t.allocator);
    defer t.allocator.free(text);
    try t.expect(std.mem.find(u8, text, "bazig_websocket_connections{route=\"chat\"} 1\n") != null);
    try t.expect(std.mem.find(u8, text, "bazig_sse_streams{") == null);
}

test "a waiting callback leaves other sockets and streams responsive" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback, .workers = 2 }, .{ .max_sockets = 4 });
    defer f.deinit();
    var clients: [2]Client = undefined;
    for (&clients) |*c| try c.connect(&f);
    defer for (&clients) |*c| c.stream.close(io);
    try clients[0].send(0x81, "wait");
    try clients[0].send(0x81, "next");
    while (f.room.entered.load(.monotonic) == 0) try io.sleep(.fromMilliseconds(1), .awake);
    try clients[1].send(0x81, "quick");
    try clients[1].expectFrame(0x81, "quick");
    f.room.release.set(io);
    try clients[0].expectFrame(0x81, "wait");
    try clients[0].expectFrame(0x81, "next");
}

test "peers that stop answering pings are dropped" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback, .heartbeat_ms = 50 }, .{ .max_sockets = 4 });
    defer f.deinit();
    var c: Client = undefined;
    try c.connect(&f);
    defer c.stream.close(io);
    for (0..3) |_| {
        try c.expectFrame(0x89, "");
        try c.send(0x8a, "");
    }
    try c.expectFrame(0x89, "");
    try f.waitClosed(1);
}

test "shutdown closes sockets with 1001 and cancels waiting callbacks" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback, .drain_ms = 200 }, .{ .max_sockets = 4 });
    defer f.deinit();
    var clients: [2]Client = undefined;
    for (&clients) |*c| try c.connect(&f);
    defer for (&clients) |*c| c.stream.close(io);
    try clients[1].send(0x81, "wait");
    while (f.room.entered.load(.monotonic) == 0) try io.sleep(.fromMilliseconds(1), .awake);
    f.server.stop();
    try clients[0].expectClose(1001);
    f.stop();
    try t.expectEqual(2, f.room.closed.load(.monotonic));
}

test "sends reject what a client could not accept" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, .{ .max_sockets = 4 });
    defer f.deinit();
    var c: Client = undefined;
    try c.connect(&f);
    defer c.stream.close(io);
    try c.send(0x81, "joined");
    try c.expectFrame(0x81, "yes");
    const socket = f.room.get(0);
    const big = try t.allocator.alloc(u8, ws.max_send + 1);
    defer t.allocator.free(big);
    @memset(big, 'x');
    try t.expectError(error.MessageTooLarge, socket.send(.text, big));
    try t.expectError(error.InvalidMessage, socket.send(.text, "\xff"));
    try sendSoon(socket, big[0..ws.max_send]);
    try c.expectFrame(0x82, big[0..ws.max_send]);
}

/// The previous frame can still occupy the buffer after the client received it.
fn sendSoon(socket: ws.Socket, data: []const u8) !void {
    for (0..1000) |_| {
        return socket.send(.binary, data) catch |err| switch (err) {
            error.BufferFull => {
                try io.sleep(.fromMilliseconds(1), .awake);
                continue;
            },
            else => err,
        };
    }
    return error.Timeout;
}

test "close after a full buffer still delivers the message and the close code" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, .{ .max_sockets = 4 });
    defer f.deinit();
    var c: Client = undefined;
    try c.connect(&f);
    defer c.stream.close(io);
    try c.send(0x81, "joined");
    try c.expectFrame(0x81, "yes");
    const socket = f.room.get(0);
    const data: [ws.max_send]u8 = @splat('x');
    try sendSoon(socket, &data);
    socket.close(4000);
    try c.expectFrame(0x82, &data);
    try c.expectClose(4000);
}

test "a burst larger than the buffer keeps a reading client connected" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, .{ .max_sockets = 4 });
    defer f.deinit();
    var c: Client = undefined;
    try c.connect(&f);
    defer c.stream.close(io);
    try c.send(0x81, "joined");
    try c.expectFrame(0x81, "yes");
    const socket = f.room.get(0);
    const data: [9000]u8 = @splat('x');
    for (0..200) |_| {
        for (0..3) |_| if (socket.send(.binary, &data)) |_| {
            try c.expectFrame(0x82, &data);
        } else |err| {
            try t.expectEqual(error.BufferFull, err);
        };
    }
    try sendSoon(socket, "last");
    try c.expectFrame(0x82, "last");
}

test "routes reject unusable limits" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try t.expectError(error.InvalidStreamLimit, app.websocket("/a", "a", .{ .max_sockets = 0 }, Room.join));
    try t.expectError(error.InvalidStreamLimit, app.websocket("/a", "a", .{ .max_sockets = 1, .max_message = 0 }, Room.join));
}
