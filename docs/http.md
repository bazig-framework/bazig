# HTTP/1.1 guide

## Start an application

```zig
const std = @import("std");
const bazig = @import("bazig");

pub fn main(init: std.process.Init) !void {
    var app = try bazig.Application.init(init.gpa, try bazig.Config.fromEnv(init.environ_map));
    defer app.deinit();
    try app.get("/hello/:name", hello);
    app.finalize();

    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    try bazig.shutdown.wait(init.io, .{ .stdin = true });
}

fn hello(ctx: *bazig.Context) !void {
    try ctx.json(.{ .hello = ctx.param("name").? });
}
```

The [full example](../examples/api/main.zig) prints its listening URL. Run it with `zig build serve` or execute `zig-out/bin/bazig-api` after `zig build`. On Windows the executable has an `.exe` suffix. `bazig.shutdown.wait` returns on `SIGINT` or `SIGTERM` on POSIX systems, and when standard input receives a byte or EOF if `.stdin = true` (use `.stdin = false` under systemd, where stdin is empty). Call `server.deinit()` on the owner thread to drain active requests.

| Endpoint | Expected behavior |
| --- | --- |
| GET / | Returns `Hello from Bazig!` |
| GET /hello/Ada | Returns `{"hello":"Ada"}` as JSON |
| POST /echo | Echoes the body as text |
| GET /stream | Writes three lines through a chunked writer |

Sending `X-Demo-Maintenance: 1` to a matched endpoint demonstrates a middleware short circuit. No external service is needed.

## Startup and limits

Pass a typed `Config` or use `Config.fromEnv`. Invalid values return errors before sockets open. Environment lookup reads the process environment directly. Use `Config.load(init)` to include an optional `.env` as shown in the [developer guide](development.md). Keep application state, allocation resources and the I/O backend alive until the server has joined its tasks.

| Field | Default | Notes |
| --- | --- | --- |
| address | 127.0.0.1:8000 | APP_HOST accepts an IP literal. APP_PORT accepts 0–65535. Use `server.address()` to discover the actual port. |
| workers | 8 | BAZIG_WORKERS sets the active connection cap (1–1024) on the threaded backend, or the epoll reactor count when `epoll_connections` is non-zero. |
| epoll_connections | 4096 on Linux, 0 elsewhere | Linux only. BAZIG_EPOLL_CONNECTIONS sets the connection cap shared by the per-worker `epoll` reactors, from `workers` up to `1 << 20`. Zero selects the threaded backend with one connection per worker. |
| tls | null | Linux with `-Dtls=openssl` only. Sets PEM `cert_file` and `key_file` for direct HTTPS with HTTP/1.1 ALPN, clean `close_notify` and live certificate reload. |
| header_bytes | 8192 | 256 bytes through 1 MiB, including request line and framing |
| body_bytes | 65536 | Zero through 64 MiB, after transfer framing |
| scratch_bytes | 32768 | Zero through 64 MiB, including alignment padding |
| header_ms | 10000 | BAZIG_HEADER_MS bounds the wait for a complete request head on a new or kept-alive connection. It closes slow-loris and idle connections, which each hold a worker. |
| request_ms | 30000 | BAZIG_REQUEST_MS bounds body, handler and response time, counted from the arrival of the request head. |
| drain_ms | 5000 | Positive grace period for admitted requests during deinitialization, and for open event streams to close |
| streams | 256 | BAZIG_STREAMS sets the server-wide cap on [event streams](#server-sent-events), 1–65535. |
| heartbeat_ms | 15000 | Positive interval between heartbeat comments on event streams |
| metrics_addr | null (off) | BAZIG_METRICS_ADDR enables a separate `GET /metrics` listener (`true` gives `127.0.0.1:9090`). See [metrics](metrics.md). |
| metrics | null | Caller-owned `bazig.metrics.Registry` shared with pools, workers and collectors. |
| trusted_proxies | empty | BAZIG_TRUSTED_PROXIES takes up to 32 comma-separated addresses or CIDR blocks, such as `127.0.0.1, 10.0.0.0/8`, whose `X-Forwarded-For` sets [`ctx.clientAddress()`](#request-and-response-ownership). Empty ignores the header. |

Each worker reserves `2 * header_bytes + body_bytes + 1 + scratch_bytes` bytes plus task, stack and transport costs. Size the worker count and limits together. Threads use the injected I/O backend. Allow one worker task per slot plus one shared deadline supervisor and the embedding application's own tasks. On the threaded backend each worker handles one connection at a time; a non-zero `epoll_connections` on Linux runs one edge-triggered `epoll` reactor per worker. There, a connection whose body is still arriving holds up to `body_bytes` more, plus `scratch_bytes` on an upload route, whose file goes straight to `temp_dir`, and `request_ms` also bounds how long a client may take to read a reply. Reply bytes the socket cannot take yet wait in memory, up to 4 MiB per connection, then in an unlinked file in `/var/tmp`, up to 1 GiB per worker; past that, or if `/var/tmp` is not writable, the connection closes. `sendFile` reads files over 1 MiB as the client takes them and needs neither, so prefer it for large downloads and raise `request_ms` to suit slow clients.

## Routes and middleware

- Use `app.get(pattern, handler)`, `app.route(.POST, pattern, handler)` or `app.named(method, pattern, name, handler)`. Registration copies patterns and names. Duplicate route shapes for the same method return `RouteConflict`. Each parameter name must be unique in its pattern.
- Use `app.operation(contract, handler)` to register a [typed route contract](contracts.md) whose inputs are decoded and validated before the handler runs.
- Use `app.upload(method, pattern, name, .{ .max_bytes = ..., .temp_dir = ... }, handler)` to register a route that streams `multipart/form-data` bodies to a temporary file within `max_bytes` instead of buffering them in `body_bytes`. The application copies `temp_dir`, and `config.body_bytes` must be at least 4 KiB because the worker's body buffer serves as the stream buffer.
- Use `app.sse(pattern, name, .{ .max_streams = ... }, handler)` to register a GET route for [Server-Sent Events](#server-sent-events).
- Use `app.websocket(pattern, name, .{ .max_sockets = ... }, handler)` to register a GET route for [WebSockets](realtime.md#websockets).
- Call `app.finalize()` once registration is complete. Registration then returns `Frozen`. Treat all application fields as immutable until the last server is destroyed.
- `app.lookup(method, path)` scans the sorted table. Literal segments win over parameters at the first differing segment. Paths are case-sensitive and trailing slashes are significant. Captures match one nonempty segment. HEAD falls back to GET. An unmatched path returns 404 and a method mismatch returns 405 with Allow.
- Share caller-owned state with `try app.provide(&services);` before `finalize`. Handlers read it with `try ctx.service(Services)`, which returns `MissingService` for any other type. The value must outlive every server and be thread-safe. See the [persistence guide](persistence.md#share-a-pool-through-application-services).
- Register matched-route middleware with `try app.use(handler);`. Call `try ctx.next();` once to run the rest of the chain. Return a response directly to short-circuit it. Code after `next` runs on the way back out, after the underlying handler may have committed the response.

## Request and response ownership

The context exposes `ctx.io`, `ctx.method`, `ctx.route.path`, `ctx.query`, `ctx.param(name)`, `ctx.header(name)`, `ctx.body` and `ctx.upload`. Query and path segments retain their original encoding; call `ctx.queryParams()` to decode the query string into request storage using the same rules as `ctx.form()` (returning null after a 400 reply on malformed input or repeated keys). Header lookup is case-insensitive. `ctx.clientAddress()` returns the connection's remote address with port zero. When that peer is in `Config.trusted_proxies`, it returns the rightmost `X-Forwarded-For` entry that is not a trusted proxy instead, so a client cannot spoof its address through a proxy that appends to the header. `Forwarded` (RFC 7239) is not read. It is null only without a socket, as with `serveConnection`; `testing.Client.peer` sets it in tests (127.0.0.1 by default). Requests with bodies preserve their original head in worker storage before starting the body reader. Ordinary routes buffer incoming content-length and chunked bodies within `body_bytes`.

On a route registered with `app.upload`, the transport matches the route from the saved head and streams `multipart/form-data` into `ctx.upload` (`?*bazig.Upload`), keeping worker memory fixed. Text fields live in `upload.form` within the `body_bytes` budget. At most one file part streams to a randomly named temporary file in `temp_dir`, created with mode 0600 in a directory created with 0700 on POSIX systems, exposed as `upload.file` (`?bazig.Upload.File`). Inspect leading bytes with `file.head(ctx.io, &buf)` and move the file into permanent storage on the same volume with `file.keep(ctx.io, dir, name)`. Any unkept temporary file is deleted automatically after the response, including on handler errors. Non-multipart requests receive 415, bodies past `max_bytes` receive 413 and malformed or multi-file payloads receive 400.

`ctx.allocator()` borrows bounded scratch storage, reset after the handler chain on success or failure. Keep all slices within the request. For longer-lived data, copy into an independently owned allocator and free it explicitly. Use a thread-safe allocator when sharing it across workers.

Set `ctx.status` before replying. `text` writes synchronously. `json` buffers payloads up to 2 KiB and sends `Content-Length`, spilling larger payloads to a chunked body writer without double serialization. `streamText` lends a writer to a callback until it returns. `sendFile(dir, sub_path, content_type, cache_control)` streams a file with its `Content-Length`, `Cache-Control` and `x-content-type-options: nosniff`, returning `false` without replying when the file is missing (validate `sub_path` first; `sendFile` does not block path traversal). `html` sends a complete page and `beginHtml` streams one. Both forbid caching, MIME sniffing and framing unless a [header you set](#headers-errors-and-other-origins) says otherwise. Set `ctx.response.content_security_policy` before replying to add a Content-Security-Policy header; the string is borrowed until the reply is sent. `setCookie` adds a cookie to the reply, or replaces the one set earlier under its name, and `redirect` replies 303 to a local path. Browser forms, escaping and `bazig.html.sanitize` are covered in the [persistence guide](persistence.md#browser-forms) and [Journal guide](journal.md#sanitized-html-search-and-slugs). `Response.beginWithHeaders` and `Response.sendWithHeaders` add up to eight validated extra headers to a streamed or complete reply, and `Response.sendNotModified` reuses weak `If-None-Match` matching to answer `304` when an entity tag still matches; [Atom feeds](feed.md) build on both. `ctx.sendCompressed(status, bytes, content_type)` negotiates gzip (via `std.compress.flate`, or Brotli when built with `-Dbrotli=system`) from `Accept-Encoding` (honoring `q`-weights), always emits `Vary: accept-encoding` on non-empty bodies, and falls back to uncompressed bytes if no supported encoding is accepted or `scratch_bytes` is too small above the 128 KiB thread-local scratch. `ctx.deferAfter(delay_ms, state, callback)` copies up to 32 bytes of `state` and delays a reply without blocking the worker on Linux `epoll` (or waits cooperatively on `ctx.io` on the threaded backend). `ctx.status`, cookies, headers and other reply fields set before it are kept; do not store request-borrowed slices or owned heap pointers in `state`, because request storage resets on return and `callback` is skipped if the client disconnects or the server stops first. The transport finalizes chunk framing. Return errors with `try`. Before a commit, an unhandled error produces a generic 500 by default and allocation exhaustion produces 503. A handler returning without a reply produces 500. Once output starts, an error closes the connection without a second response.

```zig
fn compressed(ctx: *bazig.Context) !void {
    try ctx.sendCompressed(.ok, "{\"status\":\"ok\"}", "application/json");
}

fn finishDelay(ctx: *bazig.Context, ms: u32) !void {
    var buf: [16]u8 = undefined;
    try ctx.text(try std.fmt.bufPrint(&buf, "{d}", .{ms}));
}

fn delayed(ctx: *bazig.Context) !void {
    try ctx.deferAfter(50, @as(u32, 50), finishDelay);
}
```

## Headers, errors and other origins

```zig
fn secure(ctx: *bazig.Context) !void {
    try ctx.setHeader("strict-transport-security", "max-age=31536000");
    try ctx.setHeader("referrer-policy", "no-referrer");
    try ctx.next();
}

fn unanswered(ctx: *bazig.Context) !void {
    try bazig.contract.problem(ctx, ctx.status, .{});
}
```

```zig
try app.use(secure);
try app.onError(unanswered);
try app.cors(.{ .origins = &.{ "https://app.example.org", "http://localhost:5173" }, .credentials = true });
```

- **Headers.** `ctx.setHeader(name, value)` copies a header and adds it to whichever reply follows, including files, streams and errors. Middleware can call it. A later call replaces the value, while `Vary` and cookies of different names accumulate. An argument of the call that sends the reply wins over it, and it wins over the defaults of an HTML page, so `cache-control` can make a public page cacheable. A reply that sets a cookie says `no-store` unless its `cache-control` is `private`. A reply holds 16 such headers. `content-type` and the headers that frame the message return `error.InvalidHeader`.
- **Error replies.** Bazig answers with plain text when no route matches (404), the route takes another method (405), a handler fails (500) or scratch storage runs out (503). `app.onError(handler)` replaces these replies. The handler reads `ctx.status`, and `ctx.route.pattern` is `-` without a route. If it fails or sends nothing, the plain text goes out. Middleware does not run before a 404 or 405. With `APP_DEBUG=true` in development, the diagnostic page stays in charge of 500. Requests that break the protocol or exceed a limit are refused before this point.
- **Other origins.** `app.cors` lets the pages of the listed origins call every route, answers their preflight requests and labels errors too, so the page can read them. List exact origins without a trailing slash, or `*` alone for a public API without `credentials`. `credentials` lets them send cookies, but Bazig's session cookies are `SameSite=Lax`, so browsers send them only between subdomains of one site. Use bearer tokens elsewhere. The list is borrowed until the application is deinitialized. [WebSockets](realtime.md#origins-and-authentication) keep their own list.
- **Files.** A 200 from `sendFile` carries an entity tag made of the file's modification time and size. A matching `If-None-Match` gets 304 and a single byte range gets 206, so browsers can resume a download and seek in a video. Send `content-disposition` with `setHeader`.

## Server-Sent Events

A handler on a route registered with `app.sse` calls `ctx.sse()`. Bazig replies with the `text/event-stream` head and hands the connection to the server's stream pool, so the worker is free again once the handler returns. One I/O loop task writes every stream, sends a heartbeat comment every `heartbeat_ms` and notices when clients leave.

```zig
fn notices(ctx: *bazig.Context) !void {
    const hub = try ctx.service(Hub);
    const stream = try ctx.sse() orelse return; // 503 with Retry-After was sent
    if (ctx.header("last-event-id")) |last| try hub.replayAfter(stream, last);
    try hub.add(stream);
}
```

```zig
try app.sse("/notices", "notices", .{ .max_streams = 100 }, notices);
```

- `ctx.sse()` returns a `bazig.sse.Stream` handle, or null once the reply is complete: 503 with `Retry-After: 1` when the route's `max_streams` or the server's `streams` cap is reached, or the head alone for HEAD. Calling it on any other route returns `error.NotStreamRoute`.
- `stream.send(.{ .event = "badge", .id = "42", .retry = 5000, .data = "3" })` queues one event from any thread. `data` may span lines; `event` and `id` reject CR, LF and NUL with `error.InvalidEvent`. Each stream queues up to `bazig.sse.buffer_bytes` (16 KiB). A larger event returns `error.EventTooLarge`. `error.BufferFull` means that earlier events are still waiting: the stream stays open, so skip the event or retry shortly. A client that accepts nothing for a whole heartbeat interval is disconnected.
- `send` returns `error.StreamClosed` once the client left or was disconnected, `stream.close()` was called or the server is stopping. Drop the handle then. Handles are copyable values; don't use them after `server.deinit()`.
- Bazig keeps no channel or broadcast registry. The application keeps its handles, for example per user, and sends to them from [event listeners](events.md) or a [Redis subscriber](redis.md#publish-and-subscribe) for fan-out across processes. Read `Last-Event-ID` with `ctx.header("last-event-id")`; replaying missed events is up to the application.
- On shutdown, streams end gracefully. Those whose clients stay connected are aborted after `drain_ms`.
- The server allocates about `streams * buffer_bytes` (4 MiB by default) and starts the loop only when the application registers an SSE or WebSocket route. Queued events are written at once on Linux and within about 10 ms elsewhere.
- SSE routes stay out of OpenAPI documents and generated clients. Browsers use `EventSource`.

Browsers allow six HTTP/1.1 connections per origin, and Bazig speaks HTTP/1.1 only. In production, put SSE behind a proxy that speaks HTTP/2 to browsers and doesn't buffer the stream. Bazig sends `X-Accel-Buffering: no` for nginx, and Caddy flushes event streams by default. Raise the proxy's read timeout above `heartbeat_ms`.

## Metrics

Opt-in Prometheus text metrics are served on a separate listener configured by `BAZIG_METRICS_ADDR` (or `Config.metrics_addr`). The main port has no metrics route. Pass a `bazig.metrics.Registry` through `Config.metrics` to share HTTP, SSE, database and queue metrics; see the [metrics guide](metrics.md) for families, labels and collectors.

## Lifecycle and limitations

The adapter accepts HTTP/1.1 origin-form requests with a single nonempty Host. Accepted POSIX sockets disable Nagle's algorithm (`TCP_NODELAY`) so chunked replies do not stall on delayed ACKs. It rejects oversized headers with 431, oversized bodies with 413, unsupported expectations with 417 and malformed input with 400 where a reply is possible. Direct Linux TLS is opt-in through `-Dtls=openssl` and `Config.tls` (SSE and WebSocket routes require plaintext or a terminating proxy so raw stream bytes are never written to a TLS socket); HTTP/2 belongs at a reverse proxy, see the [deployment guide](deployment.md).

`bazig.shutdown.wait(io, .{ .stdin = ... })` blocks until `SIGINT` or `SIGTERM` arrives on POSIX systems (or stdin ends when `stdin` is true). `server.stop()` signals that no further requests should be admitted. On Linux it also stops listening first, so new connections are refused instead of being accepted and dropped, and admitted responses end with `connection: close`. Connections still waiting in the kernel accept backlog were never admitted and are reset, so keep a proxy's upstream connections at or below `workers`. On Windows, idle workers can still accept a connection until `deinit` cancels them. The owner must still call `server.deinit()` to drain, cancel idle or overdue I/O, join workers and free buffers. Cancellation is cooperative. Handlers should use `ctx.io`, propagate cancellation and avoid long non-cancellable operations. A CPU-bound handler can delay shutdown beyond the grace period.

To exercise the protocol without a listener, call `bazig.serveConnection(&app, &workspace, io, reader, writer)` with a finalized app, a matching exclusive `Workspace.init(gpa, app.config)` and buffered I/O. The caller owns the workspace and the I/O objects. See [HTTP tests](../tests/http.zig) for examples. The socket server adds concurrency control and deadlines.
