# Realtime

Bazig pushes data to browsers with [Server-Sent Events](http.md#server-sent-events) (SSE): one long-lived `GET` that the server writes events to. SSE covers live badges, progress bars, notifications and feeds. For the client-to-server direction, use ordinary requests. Choose [WebSockets](#websockets) when clients also send often or need low latency, as in chat, presence and collaborative editing.

## How a stream works

`app.sse(pattern, name, .{ .max_streams = N }, handler)` registers a route. The handler calls `ctx.sse()`, which sends the event-stream head and hands the connection to a stream pool. The HTTP worker is free again when the handler returns, so streams do not count against `BAZIG_WORKERS`. The pool is capped by `BAZIG_STREAMS` (256 by default); past a cap, `ctx.sse()` has already replied `503` with `Retry-After: 1` and returns null.

Bazig keeps no channel registry. The handler stores the `bazig.sse.Stream` handle in application state, and any thread sends to it later. A handle is a copyable value; `send` fails with `error.StreamClosed` once the client left, so drop the handle then.

```zig compile
const std = @import("std");
const bazig = @import("bazig");

/// Open streams. Bazig owns the connections; the application owns the handles.
pub const Hub = struct {
    mutex: std.Io.Mutex = .init,
    streams: std.ArrayList(bazig.sse.Stream) = .empty,

    pub fn add(hub: *Hub, io: std.Io, gpa: std.mem.Allocator, stream: bazig.sse.Stream) !void {
        try hub.mutex.lock(io);
        defer hub.mutex.unlock(io);
        try hub.streams.append(gpa, stream);
    }

    /// Sends to every stream and forgets the ones that closed.
    pub fn broadcast(hub: *Hub, io: std.Io, event: bazig.sse.Event) void {
        hub.mutex.lockUncancelable(io);
        defer hub.mutex.unlock(io);
        var i: usize = 0;
        while (i < hub.streams.items.len) {
            hub.streams.items[i].send(event) catch {
                _ = hub.streams.swapRemove(i);
                continue;
            };
            i += 1;
        }
    }
};

pub fn badge(ctx: *bazig.Context) !void {
    const hub = try ctx.service(Hub);
    const stream = try ctx.sse() orelse return; // 503 was sent
    try hub.add(ctx.io, std.heap.smp_allocator, stream);
}

/// Call this from a handler, an event listener or a queue job.
pub fn publish(hub: *Hub, io: std.Io, count: u32) void {
    var buf: [16]u8 = undefined;
    const data = std.fmt.bufPrint(&buf, "{d}", .{count}) catch return;
    hub.broadcast(io, .{ .event = "badge", .data = data });
}

pub fn install(app: *bazig.Application, hub: *Hub) !void {
    try app.provide(hub);
    try app.sse("/badge", "badge", .{ .max_streams = 100 }, badge);
}
```

`publish` runs from a handler, an [event listener](events.md) or a [queue job](queue.md). `python tests/docs.py` compiles this sample against the framework.

In the browser, `new EventSource("/badge")` reconnects by itself and sends `Last-Event-ID` with the last `id` it saw. Bazig exposes that header through `ctx.header("last-event-id")`; replaying missed events is up to the application, which usually reads them from a table or a bounded in-memory ring.

## WebSockets

`app.websocket(pattern, name, limits, handler)` registers a route. The handler authenticates the request like any other, then calls `ctx.websocket(state, callbacks)`, which replies `101` and returns a `bazig.websocket.Socket`. The connection joins the same pool as SSE streams, so an open socket holds no HTTP worker.

```zig compile
const std = @import("std");
const bazig = @import("bazig");
const websocket = bazig.websocket;

/// Bazig owns the connections; the application owns the handles.
pub const Room = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    sockets: std.ArrayList(websocket.Socket) = .empty,

    fn join(room: *Room, socket: websocket.Socket) !void {
        try room.mutex.lock(room.io);
        defer room.mutex.unlock(room.io);
        try room.sockets.append(room.gpa, socket);
    }

    fn receive(room: *Room, _: websocket.Socket, message: websocket.Message) !void {
        try room.mutex.lock(room.io);
        defer room.mutex.unlock(room.io);
        for (room.sockets.items) |socket| socket.send(message.kind, message.data) catch {};
    }

    fn leave(room: *Room, socket: websocket.Socket) void {
        room.mutex.lockUncancelable(room.io);
        defer room.mutex.unlock(room.io);
        for (room.sockets.items, 0..) |other, i| if (std.meta.eql(other, socket)) {
            _ = room.sockets.swapRemove(i);
            return;
        };
    }
};

pub fn chat(ctx: *bazig.Context) !void {
    const room = try ctx.service(Room);
    const socket = try ctx.websocket(room, .{ .message = Room.receive, .close = Room.leave }) orelse return;
    try room.join(socket);
}

pub fn install(app: *bazig.Application, room: *Room) !void {
    try app.provide(room);
    try app.websocket("/chat", "chat", .{ .max_sockets = 100, .max_message = 1024 }, chat);
}
```

`zig build chat` serves the [complete example](../examples/chat/main.zig) with a page.

- **State.** `state` is passed to every callback and copied into 32 bytes. Pass a pointer for anything larger, and don't borrow request storage. `close` runs exactly once for each socket the handler received, after its last message, so it is the place to free per-connection state.
- **Order.** The first message is read after the handler returns. Callbacks of one socket run one at a time and in order. Callbacks of different sockets run concurrently, on at most `BAZIG_WORKERS` tasks. They have no deadline, so bound the I/O they do. While one runs, that socket is not read and its client is slowed down by TCP.
- **Messages.** `message.data` is one whole message, valid until the callback returns. Fragments are joined and text is checked to be UTF-8.
- **Sending.** `socket.send(.text, data)` queues a message from any thread. It returns `error.MessageTooLarge` past `bazig.websocket.max_send`, `error.InvalidMessage` for text that is not UTF-8, `error.BufferFull` while earlier messages leave no room and `error.StreamClosed` once the socket is closing. After `error.BufferFull` the socket stays open: skip the message, retry shortly, or close the socket when the client must not miss one. Handle it inside callbacks too, since `try socket.send(...)` there turns it into a callback error, which closes the socket.
- **Closing.** `socket.close(code)` sends what is queued and then the close code. A callback error closes with 1011, a stopping server with 1001, a message past `max_message` with 1009 and a protocol error with 1002 or 1007.
- **Refusals.** `ctx.websocket` returns null after replying: 426 to an ordinary request, 403 to a foreign origin, 400 to data sent ahead of the reply and 503 past a cap.

### Origins and authentication

Browsers send cookies with a WebSocket handshake from any site and don't apply CORS to it. Bazig therefore accepts an `Origin` only when its host and port equal the `Host` header or when `limits.origins` lists it, for example `&.{"https://app.example.org"}`. A request without `Origin` comes from a program other than a browser and is accepted, so authenticate every handshake. Session and token checks run once, in the handler: close the sockets of a user who signs out or loses access.

## Several processes

A stream or socket lives in the process that accepted it. When a queue worker or a second web process produces the event, publish it through [Redis](redis.md#publish-and-subscribe) and let each web process run a `redis.Subscriber` task that calls `broadcast`. `examples/services` proves this across two processes, and `tests/services_browser.py` checks it in Chromium. Notifications are best effort: events published while Redis is down are lost, and subscribers resume when it returns.

## Limits

| Limit | Value | Source |
| --- | --- | --- |
| Open streams and sockets | `BAZIG_STREAMS`, 256 by default | [Server](http.md#server-sent-events) |
| Streams or sockets per route | `max_streams`, `max_sockets` | Route options |
| Message a client may send | `max_message`, 16 KiB by default | Held in memory for each open socket |
| Message the server sends | 16,380 bytes (`bazig.websocket.max_send`) | `error.MessageTooLarge` |
| Bytes queued per stream | 16 KiB (`bazig.sse.buffer_bytes`) | `error.BufferFull`; a client that accepts nothing for a whole `heartbeat_ms` interval is disconnected |
| Event size | 16 KiB | `error.EventTooLarge` |
| Heartbeat | `heartbeat_ms` | Comment line, or a ping that must be answered before the next one |
| Drain on shutdown | `drain_ms` | Streams still open afterwards are aborted and waiting callbacks are canceled |

256 streams cost about 4 MiB of buffers and no worker threads; [benchmarking](engineering/benchmarking.md) records the memory measurement. Metrics expose `bazig_sse_streams` and `bazig_websocket_connections` per route ([metrics](metrics.md)).

## Behind a proxy

Browsers allow six HTTP/1.1 connections per origin and Bazig speaks HTTP/1.1 only, so a seventh tab would wait forever. Serve SSE through a proxy that speaks HTTP/2 to browsers, does not buffer the stream and reads longer than `heartbeat_ms`. The `deploy/Caddyfile` and `deploy/nginx.conf` that `bazig new` writes already do this, and `bazig deploy:check` warns when SSE routes are registered. See [deployment](deployment.md).

WebSockets don't count against that limit of six. Their proxy must forward the `Upgrade` and `Connection` headers and the browser's `Host`, which Caddy does by default and the generated `nginx.conf` sets up. Neither SSE nor WebSocket routes work on a socket that Bazig itself serves over TLS (`Config.tls`): terminate TLS at the proxy.

## Not covered

- Typed event descriptions: SSE and WebSocket routes stay out of OpenAPI and generated clients. Describe event names and JSON payloads in your own docs.
- WebSocket subprotocols and compression (`permessage-deflate`). A browser that asks for a subprotocol ends the connection when the server selects none.
- A channel or room registry. Keep the handles in application state, as above.
