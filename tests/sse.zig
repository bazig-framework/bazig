const std = @import("std");
const b = @import("bazig");
const t = std.testing;
const io = t.io;
const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };

/// The application's own registry: Bazig keeps none.
const Hub = struct {
    mutex: std.Io.Mutex = .init,
    streams: [8]b.sse.Stream = undefined,
    len: usize = 0,

    fn subscribe(ctx: *b.Context) !void {
        const hub = try ctx.service(Hub);
        const stream = try ctx.sse() orelse return;
        if (ctx.header("last-event-id")) |last| {
            var id: [24]u8 = undefined;
            const next = try std.fmt.parseInt(u32, last, 10) + 1;
            try stream.send(.{ .id = try std.fmt.bufPrint(&id, "{d}", .{next}), .data = "missed" });
        }
        hub.mutex.lockUncancelable(io);
        defer hub.mutex.unlock(io);
        hub.streams[hub.len] = stream;
        hub.len += 1;
    }

    fn get(hub: *Hub, i: usize) b.sse.Stream {
        hub.mutex.lockUncancelable(io);
        defer hub.mutex.unlock(io);
        return hub.streams[i];
    }

    fn wait(hub: *Hub, n: usize) !void {
        for (0..500) |_| {
            hub.mutex.lockUncancelable(io);
            const len = hub.len;
            hub.mutex.unlock(io);
            if (len >= n) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.Timeout;
    }
};

fn hello(ctx: *b.Context) !void {
    try ctx.text("hello");
}

fn notStream(ctx: *b.Context) !void {
    _ = try ctx.sse();
}

const Fixture = struct {
    app: b.Application,
    hub: Hub = .{},
    server: *b.Server = undefined,
    running: bool = false,

    fn start(f: *Fixture, config: b.Config, max_streams: u32) !void {
        f.* = .{ .app = try .init(t.allocator, config) };
        errdefer f.app.deinit();
        try f.app.get("/", hello);
        try f.app.get("/plain", notStream);
        try f.app.get("/fill/:size", filler);
        try f.app.sse("/events", "events", .{ .max_streams = max_streams }, Hub.subscribe);
        try f.app.provide(&f.hub);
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

    fn active(f: *Fixture) usize {
        return f.server.streams.?.count();
    }

    fn waitActive(f: *Fixture, n: usize) !void {
        for (0..500) |_| {
            if (f.active() == n) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.Timeout;
    }
};

const Client = struct {
    stream: std.Io.net.Stream,
    buf: [1024]u8 = undefined,
    in: std.Io.net.Stream.Reader = undefined,
    last: [512]u8 = undefined,

    fn open(c: *Client, f: *Fixture, request: []const u8) !void {
        c.* = .{ .stream = try f.server.address().connect(io, .{ .mode = .stream }) };
        c.in = c.stream.reader(io, &c.buf);
        var out_buf: [512]u8 = undefined;
        var out = c.stream.writer(io, &out_buf);
        try out.interface.writeAll(request);
        try out.interface.flush();
    }

    fn subscribe(c: *Client, f: *Fixture) !void {
        try c.open(f, "GET /events HTTP/1.1\r\nHost: t\r\n\r\n");
        try c.head();
    }

    fn head(c: *Client) !void {
        const status = try c.in.interface.takeDelimiterInclusive('\n');
        try t.expectEqualStrings("HTTP/1.1 200 OK\r\n", status);
        while (true) {
            const line = try c.in.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) return;
            if (std.ascii.startsWithIgnoreCase(line, "content-type:"))
                try t.expectEqualStrings("content-type: text/event-stream\r\n", line);
        }
    }

    /// Borrowed until the next call.
    fn frame(c: *Client) ![]const u8 {
        var len: usize = 0;
        while (true) {
            const line = try c.in.interface.takeDelimiterInclusive('\n');
            if (len == 0 and std.mem.eql(u8, line, ": \n")) {
                _ = try c.in.interface.takeDelimiterInclusive('\n');
                continue;
            }
            @memcpy(c.last[len..][0..line.len], line);
            len += line.len;
            if (line.len == 1) return c.last[0..len];
        }
    }

    fn rest(c: *Client) ![]u8 {
        return c.in.interface.allocRemaining(t.allocator, .limited(64 * 1024));
    }
};

fn get(f: *Fixture, path: []const u8) ![]u8 {
    var c: Client = undefined;
    var request: [128]u8 = undefined;
    try c.open(f, try std.fmt.bufPrint(&request, "GET {s} HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n", .{path}));
    defer c.stream.close(io);
    return c.rest();
}

test "a handed-off stream frees the only worker" {
    try handoff(0);
    if (@import("builtin").os.tag == .linux) try handoff(4);
}

fn handoff(connections: u32) !void {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback, .workers = 1, .epoll_connections = connections }, 4);
    defer f.deinit();
    var clients: [3]Client = undefined;
    for (&clients) |*c| try c.subscribe(&f);
    defer for (&clients) |*c| c.stream.close(io);
    try f.hub.wait(3);
    for (0..3) |_| {
        const body = try get(&f, "/");
        defer t.allocator.free(body);
        try t.expect(std.mem.endsWith(u8, body, "hello"));
    }
    for (0..3) |i| try f.hub.get(i).send(.{ .event = "badge", .id = "1", .data = "two\nlines" });
    for (&clients) |*c| try t.expectEqualStrings("event: badge\nid: 1\ndata: two\ndata: lines\n\n", try c.frame());
}

fn filler(ctx: *b.Context) !void {
    const page = try std.heap.page_allocator.alloc(u8, try std.fmt.parseInt(usize, ctx.param("size").?, 10));
    defer std.heap.page_allocator.free(page);
    @memset(page, 'x');
    try ctx.text(page);
}

/// Fixes the receive buffer so that a client that does not read soon fills it. A buffer below one
/// loopback segment makes Linux 7.0 trickle for good, even once it is enlarged.
fn fixWindow(stream: std.Io.net.Stream) !void {
    const size: c_int = 64 * 1024;
    try std.posix.setsockopt(stream.socket.handle, std.os.linux.SOL.SOCKET, std.os.linux.SO.RCVBUF, std.mem.asBytes(&size));
}

/// How much a socket accepts while its peer reads nothing.
fn socketCapacity() !usize {
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    try fixWindow(client);
    const server = try listener.accept(io);
    defer server.close(io);
    const bytes = try std.heap.page_allocator.alloc(u8, 64 << 20);
    defer std.heap.page_allocator.free(bytes);
    const linux = std.os.linux;
    const sent = linux.sendto(server.socket.handle, bytes.ptr, bytes.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
    try t.expect(linux.errno(sent) == .SUCCESS and sent < bytes.len);
    return sent;
}

test "epoll sends the stream head even when earlier replies fill the socket" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback, .workers = 1, .epoll_connections = 4 }, 4);
    defer f.deinit();
    const capacity = try socketCapacity();
    // The second page stays buffered and overflows the socket together with the stream head.
    const page = 60_000;
    for ([_]usize{ 10_000, 30_000, 50_000 }) |room| {
        const first = capacity - room;
        const stream = try f.server.address().connect(io, .{ .mode = .stream });
        defer stream.close(io);
        try fixWindow(stream);
        var out_buf: [512]u8 = undefined;
        var out = stream.writer(io, &out_buf);
        try out.interface.print("GET /fill/{d} HTTP/1.1\r\nHost: t\r\n\r\nGET /fill/{d} HTTP/1.1\r\nHost: t\r\n\r\n", .{ first, page });
        try out.interface.writeAll("GET /events HTTP/1.1\r\nHost: t\r\nLast-Event-ID: 41\r\n\r\n");
        try out.interface.flush();
        try io.sleep(.fromMilliseconds(100), .awake);
        var buf: [16 * 1024]u8 = undefined;
        var in = stream.reader(io, &buf);
        for ([_]usize{ first, page }) |size| {
            while (!std.mem.eql(u8, try in.interface.takeDelimiterInclusive('\n'), "\r\n")) {}
            try in.interface.discardAll(size);
        }
        try t.expectEqualStrings("HTTP/1.1 200 OK\r\n", try in.interface.takeDelimiterInclusive('\n'));
        while (!std.mem.eql(u8, try in.interface.takeDelimiterInclusive('\n'), "\r\n")) {}
        try t.expectEqualStrings("id: 42\n", try in.interface.takeDelimiterInclusive('\n'));
        try f.hub.wait(1);
        f.hub.mutex.lockUncancelable(io);
        defer f.hub.mutex.unlock(io);
        f.hub.len = 0;
    }
}

test "idle streams get heartbeat comments" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback, .heartbeat_ms = 20 }, 4);
    defer f.deinit();
    var c: Client = undefined;
    try c.subscribe(&f);
    defer c.stream.close(io);
    try t.expectEqualStrings(": \n", try c.in.interface.takeDelimiterInclusive('\n'));
    try t.expectEqualStrings("\n", try c.in.interface.takeDelimiterInclusive('\n'));
}

test "handlers resume from Last-Event-ID" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, 4);
    defer f.deinit();
    var c: Client = undefined;
    try c.open(&f, "GET /events HTTP/1.1\r\nHost: t\r\nLast-Event-ID: 41\r\n\r\n");
    defer c.stream.close(io);
    try c.head();
    try t.expectEqualStrings("id: 42\ndata: missed\n\n", try c.frame());
}

test "streams past the route or server cap get 503 with Retry-After" {
    for ([_][2]u32{ .{ 4, 2 }, .{ 2, 4 } }) |caps| {
        var f: Fixture = undefined;
        try f.start(.{ .address = loopback, .streams = @intCast(caps[0]) }, caps[1]);
        defer f.deinit();
        var clients: [2]Client = undefined;
        for (&clients) |*c| try c.subscribe(&f);
        defer for (&clients) |*c| c.stream.close(io);
        const busy = try get(&f, "/events");
        defer t.allocator.free(busy);
        try t.expect(std.mem.startsWith(u8, busy, "HTTP/1.1 503"));
        try t.expect(std.mem.find(u8, busy, "retry-after: 1\r\n") != null);
        try t.expectEqual(2, f.active());
    }
}

test "HEAD gets the event-stream head without a stream" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, 4);
    defer f.deinit();
    var c: Client = undefined;
    try c.open(&f, "HEAD /events HTTP/1.1\r\nHost: t\r\n\r\n");
    defer c.stream.close(io);
    const body = try c.rest();
    defer t.allocator.free(body);
    try t.expect(std.mem.startsWith(u8, body, "HTTP/1.1 200 OK\r\n"));
    try t.expect(std.mem.find(u8, body, "content-type: text/event-stream\r\n") != null);
    try t.expect(std.mem.endsWith(u8, body, "\r\n\r\n"));
    try t.expectEqual(0, f.active());
}

test "only SSE routes can stream" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, 4);
    defer f.deinit();
    const body = try get(&f, "/plain");
    defer t.allocator.free(body);
    try t.expect(std.mem.startsWith(u8, body, "HTTP/1.1 500"));
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try t.expectError(error.InvalidStreamLimit, app.sse("/zero", "zero", .{ .max_streams = 0 }, Hub.subscribe));
}

test "a disconnect frees the stream and stales its handle" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, 4);
    defer f.deinit();
    var c: Client = undefined;
    try c.subscribe(&f);
    try f.hub.wait(1);
    c.stream.close(io);
    try f.waitActive(0);
    try t.expectError(error.StreamClosed, f.hub.get(0).send(.{ .data = "late" }));
}

test "close ends a stream after its queued events" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, 4);
    defer f.deinit();
    var c: Client = undefined;
    try c.subscribe(&f);
    defer c.stream.close(io);
    try f.hub.wait(1);
    const stream = f.hub.get(0);
    try stream.send(.{ .data = "bye" });
    stream.close();
    try t.expectError(error.StreamClosed, stream.send(.{ .data = "after" }));
    const body = try c.rest();
    defer t.allocator.free(body);
    try t.expect(std.mem.endsWith(u8, body, "data: bye\n\n"));
}

test "shutdown ends open streams and stales their handles" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback, .drain_ms = 200 }, 4);
    defer f.deinit();
    var clients: [2]Client = undefined;
    for (&clients) |*c| try c.subscribe(&f);
    defer for (&clients) |*c| c.stream.close(io);
    try f.hub.wait(2);
    f.server.stop();
    try t.expectError(error.StreamClosed, f.hub.get(0).send(.{ .data = "late" }));
    // Clients see the end of the stream; those that stay connected are aborted after the
    // drain period, so deinit returns.
    const body = try clients[0].rest();
    t.allocator.free(body);
    f.stop();
    if (clients[1].rest()) |rest| t.allocator.free(rest) else |_| {}
}

test "oversized and invalid events are refused without ending the stream" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback }, 4);
    defer f.deinit();
    var c: Client = undefined;
    try c.subscribe(&f);
    defer c.stream.close(io);
    try f.hub.wait(1);
    const stream = f.hub.get(0);
    const big = try t.allocator.alloc(u8, b.sse.buffer_bytes);
    defer t.allocator.free(big);
    @memset(big, 'x');
    try t.expectError(error.EventTooLarge, stream.send(.{ .data = big }));
    try t.expectError(error.InvalidEvent, stream.send(.{ .event = "a\rb" }));
    try stream.send(.{ .data = "ok" });
    try t.expectEqualStrings("data: ok\n\n", try c.frame());
}

test "events frame every field and split data lines" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try (b.sse.Event{ .event = "badge", .id = "7", .retry = 3000, .data = "a\r\nb\rc\nd" }).write(&w);
    try (b.sse.Event{}).write(&w);
    try t.expectEqualStrings("event: badge\nid: 7\nretry: 3000\ndata: a\ndata: b\ndata: c\ndata: d\n\ndata: \n\n", w.buffered());
    w = .fixed(&buf);
    try t.expectError(error.InvalidEvent, (b.sse.Event{ .event = "a\nb" }).write(&w));
    try t.expectError(error.InvalidEvent, (b.sse.Event{ .id = "1\x00" }).write(&w));
    try t.expectEqual(0, w.buffered().len);
}

test "a client that stops reading is disconnected after a heartbeat and its slot freed" {
    var f: Fixture = undefined;
    try f.start(.{ .address = loopback, .heartbeat_ms = 200 }, 4);
    defer f.deinit();
    var c: Client = undefined;
    try c.subscribe(&f);
    defer c.stream.close(io);
    try f.hub.wait(1);
    const stream = f.hub.get(0);
    var chunk: [1024]u8 = undefined;
    @memset(&chunk, 'x');
    // Fill the socket buffers, then wait for two heartbeats without progress.
    var full = false;
    while (true) stream.send(.{ .data = &chunk }) catch |err| switch (err) {
        error.BufferFull => {
            full = true;
            try io.sleep(.fromMilliseconds(1), .awake);
        },
        error.StreamClosed => break,
        else => return err,
    };
    try t.expect(full);
    try f.waitActive(0);
}
