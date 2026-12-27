const std = @import("std");
const Context = @This();
const Match = @import("routing.zig").Match;
const forms = @import("forms.zig");
const Application = @import("application.zig");
const Keyring = @import("keys.zig").Keyring;

io: std.Io,
request_id: u64,
/// Valid until the request ends.
correlation_id: []const u8 = "",
method: std.http.Method,
route: Match,
body: []const u8,
query: []const u8,
head: []const u8,
peer: ?std.Io.net.IpAddress = null,
trusted_proxies: *const @import("proxies.zig").TrustedProxies = &.{},
scratch: std.mem.Allocator,
response: *@import("http.zig").Response,
status: std.http.Status = .ok,
remaining: []const @import("routing.zig").Handler,
dispatched: bool = false,
services: ?Application.Service = null,
/// The parsed body of a route registered with `app.upload`, valid until the request ends.
upload: ?*@import("multipart.zig").Upload = null,
describe: ?@import("contract.zig").Describe = null,
error_handler: ?@import("routing.zig").Handler = null, // internal
in_error_handler: bool = false, // internal

/// Returns `error.MissingService` when nothing of type `T` was provided. Concurrent requests share
/// the returned pointer.
pub fn service(ctx: *const Context, comptime T: type) error{MissingService}!*T {
    const provided = ctx.services orelse return error.MissingService;
    if (provided.id != Application.typeId(T)) return error.MissingService;
    return @ptrCast(@alignCast(provided.ptr));
}

pub fn next(ctx: *Context) anyerror!void {
    if (ctx.dispatched or ctx.response.committed) return error.AlreadyDispatched;
    if (ctx.remaining.len > 0) {
        const handler = ctx.remaining[0];
        ctx.remaining = ctx.remaining[1..];
        return handler(ctx);
    }
    ctx.dispatched = true;
    return ctx.route.handler(ctx);
}

const JsonSpillWriter = struct {
    ctx: *Context,
    stream: ?std.http.BodyWriter = null,
    stream_buf: [1024]u8 = undefined,
    err: ?anyerror = null,
    interface: std.Io.Writer,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain };

    fn init(ctx: *Context, buf: []u8) JsonSpillWriter {
        return .{
            .ctx = ctx,
            .interface = .{
                .vtable = &vtable,
                .buffer = buf,
                .end = 0,
            },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *JsonSpillWriter = @fieldParentPtr("interface", w);
        const s = if (self.stream) |*existing| existing else blk: {
            self.stream = self.ctx.response.begin(self.ctx.status, "application/json", &self.stream_buf) catch |e| {
                self.err = e;
                return error.WriteFailed;
            };
            break :blk &self.stream.?;
        };
        const buffered = w.buffered();
        w.end = 0;
        if (buffered.len > 0) {
            s.writer.writeAll(buffered) catch |e| {
                self.err = e;
                return error.WriteFailed;
            };
        }
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            if (slice.len > 0) s.writer.writeAll(slice) catch |e| {
                self.err = e;
                return error.WriteFailed;
            };
            consumed += slice.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            if (pattern.len > 0) s.writer.writeAll(pattern) catch |e| {
                self.err = e;
                return error.WriteFailed;
            };
            consumed += pattern.len;
        }
        return consumed;
    }
};

pub fn json(ctx: *Context, value: anytype) !void {
    if (ctx.response.committed or ctx.response.deferred) return error.ResponseCommitted;
    var buf: [2048]u8 = undefined;
    var jw = JsonSpillWriter.init(ctx, &buf);
    std.json.Stringify.value(value, .{}, &jw.interface) catch |e| {
        if (jw.err) |cause| return cause;
        return e;
    };
    if (jw.stream) |*stream| {
        const tail = jw.interface.buffered();
        if (tail.len > 0) try stream.writer.writeAll(tail);
        try stream.end();
    } else {
        try ctx.response.sendAs(ctx.status, jw.interface.buffered(), "application/json", null);
    }
}

/// The callback borrows the writer only until it returns.
pub fn streamText(ctx: *Context, write: *const fn (*Context, *std.Io.Writer) anyerror!void) !void {
    var buf: [1024]u8 = undefined;
    var stream = try ctx.response.begin(ctx.status, "text/plain; charset=utf-8", &buf);
    try write(ctx, &stream.writer);
    try stream.end();
}

pub fn text(ctx: *Context, value: []const u8) !void {
    try ctx.response.send(ctx.status, value);
}

pub fn param(ctx: *const Context, name: []const u8) ?[]const u8 {
    return ctx.route.param(name);
}

pub fn header(ctx: *const Context, name: []const u8) ?[]const u8 {
    var it = std.http.HeaderIterator.init(ctx.head);
    while (it.next()) |item| if (std.ascii.eqlIgnoreCase(item.name, name)) return item.value;
    return null;
}

pub fn clientAddress(ctx: *const Context) ?std.Io.net.IpAddress {
    return ctx.trusted_proxies.client(ctx.head, ctx.peer orelse return null);
}

pub fn allocator(ctx: *const Context) std.mem.Allocator {
    return ctx.scratch;
}

pub fn validateJson(ctx: *Context, comptime T: type) !?T {
    return @import("validation.zig").read(ctx, T);
}

/// Reply with `status` through `app.onError` if registered, otherwise send `fallback` as plain text.
pub fn refuse(ctx: *Context, status: std.http.Status, fallback: []const u8) !void {
    ctx.status = status;
    if (!ctx.in_error_handler) if (ctx.error_handler) |hook| {
        ctx.in_error_handler = true;
        defer ctx.in_error_handler = false;
        hook(ctx) catch |err| {
            if (ctx.response.committed or ctx.response.deferred) return err;
            std.log.warn("error handler failed on request {d}: {t}", .{ ctx.request_id, err });
            ctx.response.dropBodyHeaders();
        };
        if (ctx.response.committed or ctx.response.deferred) return;
    };
    try ctx.text(fallback);
}

/// Null once it has replied 415 or 400. The form lives in request storage.
pub fn form(ctx: *Context) !?forms.Form {
    var media = std.mem.splitScalar(u8, ctx.header("content-type") orelse "", ';');
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, media.first(), " \t"), "application/x-www-form-urlencoded")) {
        try ctx.refuse(.unsupported_media_type, "Expected a URL-encoded form");
        return null;
    }
    return forms.parse(ctx.allocator(), ctx.body) catch |err| {
        if (err == error.OutOfMemory) return err;
        try ctx.refuse(.bad_request, if (err == error.TooManyFields) "Too many form fields" else "Invalid form");
        return null;
    };
}

/// Null once it has replied 400. The parameters live in request storage.
pub fn queryParams(ctx: *Context) !?forms.Form {
    return forms.parse(ctx.allocator(), ctx.query) catch |err| {
        if (err == error.OutOfMemory) return err;
        try ctx.refuse(.bad_request, if (err == error.TooManyFields) "Too many query parameters" else "Invalid query string");
        return null;
    };
}

/// Validate `sub_path` first: this does not stop traversal.
pub fn sendFile(ctx: *Context, dir: std.Io.Dir, sub_path: []const u8, content_type: []const u8, cache_control: []const u8) !bool {
    const file = dir.openFile(ctx.io, sub_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer file.close(ctx.io);
    try ctx.response.sendFile(ctx.io, ctx.status, file, try file.length(ctx.io), content_type, cache_control);
    return true;
}

/// Escape untrusted text with `bazig.escape`.
pub fn html(ctx: *Context, body: []const u8) !void {
    try ctx.response.sendAs(ctx.status, body, "text/html; charset=utf-8", null);
}

/// `buffer` must outlive the stream.
pub fn beginHtml(ctx: *Context, buffer: []u8) !std.http.BodyWriter {
    return ctx.response.begin(ctx.status, "text/html; charset=utf-8", buffer);
}

/// Hand this connection to the server's stream pool and return a handle for sending events from any
/// thread. Return soon after: the worker is free once the handler returns.
pub fn sse(ctx: *Context) !?@import("sse.zig").Stream {
    const route = ctx.route.stream orelse return error.NotStreamRoute;
    if (route.socket != null) return error.NotStreamRoute;
    const link = ctx.response.link orelse return error.StreamsUnavailable;
    return link.start(route, ctx.response);
}

/// Upgrade this request to a WebSocket and hand the connection to the server's stream pool. Returns
/// null once a refusal was sent: 426 without a valid handshake, 403 for a foreign origin, 400 or
/// 503. The first message is read after the handler returns, so register the socket before that.
///
/// `state` is copied into a 32-byte, 8-byte-aligned slot (checked at comptime) and passed to each
/// callback. It must not borrow request storage. Once a socket is returned, `on.close` runs exactly
/// once, even if the handler then fails, which closes the socket with 1011.
pub fn websocket(ctx: *Context, state: anytype, comptime on: @import("websocket.zig").Handlers(@TypeOf(state))) !?@import("websocket.zig").Socket {
    return @import("websocket.zig").accept(ctx, state, on);
}

/// The raw value of a request cookie, borrowed from the request head.
pub fn cookie(ctx: *const Context, name: []const u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, ctx.header("cookie") orelse return null, ';');
    while (pairs.next()) |item| {
        var pair = std.mem.splitScalar(u8, std.mem.trim(u8, item, " \t"), '=');
        if (std.mem.eql(u8, pair.first(), name)) return pair.rest();
    }
    return null;
}

/// Use it for credentials, so a copy planted by a sibling subdomain cannot shadow the real one.
pub fn soleCookie(ctx: *const Context, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var pairs = std.mem.splitScalar(u8, ctx.header("cookie") orelse return null, ';');
    while (pairs.next()) |item| {
        var pair = std.mem.splitScalar(u8, std.mem.trim(u8, item, " \t"), '=');
        if (!std.mem.eql(u8, pair.first(), name)) continue;
        if (found != null) return null;
        found = pair.rest();
    }
    return found;
}

/// Add a header to the reply, or replace the one set earlier under this name. Works from middleware
/// too. The context copies both slices into request storage. See `Response.set` for precedence.
pub fn setHeader(ctx: *Context, name: []const u8, value: []const u8) !void {
    try ctx.response.set(try ctx.allocator().dupe(u8, name), try ctx.allocator().dupe(u8, value));
}

/// Add a cookie to the reply, or replace the one set earlier under its name. The context copies the
/// value into request storage.
pub fn setCookie(ctx: *Context, value: []const u8) !void {
    if (value.len == 0 or value.len > 4096) return error.InvalidCookie;
    for (value) |c| if (c < 32 or c > 126) return error.InvalidCookie;
    try ctx.response.set("set-cookie", try ctx.allocator().dupe(u8, value));
}

/// Borrowed from the request head.
pub fn signedCookie(ctx: *const Context, keys: *const Keyring, name: []const u8) ?[]const u8 {
    const purpose = std.fmt.allocPrint(ctx.allocator(), "cookie:{s}", .{name}) catch return null;
    return keys.unsign(purpose, ctx.cookie(name) orelse return null);
}

/// The value stays readable by the client; signing only stops it being changed.
pub fn setSignedCookie(ctx: *Context, keys: *const Keyring, name: []const u8, value: []const u8, attributes: []const u8) !void {
    if (name.len == 0) return error.InvalidCookie;
    for (name) |c| if (c <= 32 or c >= 127 or std.mem.findScalar(u8, "()<>@,;:\\\"/[]?={}", c) != null) return error.InvalidCookie;
    for (value) |c| if (c <= 32 or c >= 127 or c == '"' or c == ',' or c == ';' or c == '\\') return error.InvalidCookie;
    const purpose = try std.fmt.allocPrint(ctx.allocator(), "cookie:{s}", .{name});
    const signed = try keys.sign(ctx.allocator(), purpose, value);
    try ctx.setCookie(try std.fmt.allocPrint(ctx.allocator(), "{s}={s}{s}", .{ name, signed, attributes }));
}

/// Scheme-relative, backslash and non-ASCII locations return `error.InvalidLocation`.
pub fn redirect(ctx: *Context, location: []const u8) !void {
    if (!std.mem.startsWith(u8, location, "/") or std.mem.startsWith(u8, location, "//")) return error.InvalidLocation;
    for (location) |c| if (c <= 32 or c >= 127 or c == '\\') return error.InvalidLocation;
    try ctx.response.sendAs(.see_other, "", "text/plain; charset=utf-8", location);
}

/// Defer completion of this request for at least `delay_ms` milliseconds.
///
/// `state` is copied by value into a 32-byte, 8-byte-aligned slot (checked at comptime). On Linux
/// `epoll`, request storage is reset when the handler returns, so `state` must not borrow request
/// slices (`ctx.allocator()`, `ctx.head`, `ctx.body`, `ctx.query`, `ctx.param`, `ctx.header`) or
/// own heap pointers: `callback` is not invoked if the client disconnects or the server stops
/// first. Inside an `epoll` callback, `ctx.head`, `ctx.query` and `ctx.body` hold nothing, `ctx.route`
/// carries only the matched pattern, and outer middleware have already returned. `ctx.status`,
/// cookies, headers and the other reply fields set before deferring are copied and kept. On the threaded
/// backend this waits cooperatively on `ctx.io` before invoking `callback`.
///
/// Returns `error.ResponseCommitted` if a reply or deferral already started, `error.OutOfMemory`
/// if timer scheduling cannot allocate, or `error.Canceled` if canceled during a threaded sleep.
pub fn deferAfter(
    ctx: *Context,
    delay_ms: u32,
    state: anytype,
    comptime callback: fn (*Context, @TypeOf(state)) anyerror!void,
) !void {
    const T = @TypeOf(state);
    comptime {
        if (@sizeOf(T) > 32 or @alignOf(T) > 8)
            @compileError("deferAfter state must fit within 32 bytes and 8-byte alignment");
    }
    if (ctx.response.committed or ctx.response.deferred) return error.ResponseCommitted;
    if (delay_ms == 0) return callback(ctx, state);
    if (ctx.response.defer_hook) |hook| if (hook.schedule) |schedule| {
        var raw: [32]u8 align(8) = @splat(0);
        if (@sizeOf(T) > 0) @memcpy(raw[0..@sizeOf(T)], std.mem.asBytes(&state));
        const Wrap = struct {
            fn invoke(c: *Context, bytes: *const [32]u8) anyerror!void {
                const value: T = if (@sizeOf(T) == 0) undefined else std.mem.bytesToValue(T, bytes[0..@sizeOf(T)]);
                return callback(c, value);
            }
        };
        try schedule(hook.ptr, delay_ms, Wrap.invoke, raw, .{
            .request_id = ctx.request_id,
            .pattern = ctx.route.pattern,
            .metric_route = ctx.route.name orelse ctx.route.pattern,
            .correlation_id = ctx.correlation_id,
            .reply = .{
                .status = ctx.status,
                .headers = ctx.response.added[0..ctx.response.added_len],
                .retry_after = ctx.response.retry_after,
                .content_security_policy = ctx.response.content_security_policy,
                .bearer_challenge = ctx.response.bearer_challenge,
                .no_store = ctx.response.no_store,
            },
        });
        ctx.response.deferred = true;
        return;
    };
    const start = std.Io.Timestamp.now(ctx.io, .awake);
    const floor = std.Io.Duration.fromMilliseconds(delay_ms);
    // Windows sleeps can wake before the .awake deadline; loop so the floor always holds.
    while (true) {
        const left = floor.nanoseconds - start.untilNow(ctx.io, .awake).nanoseconds;
        if (left <= 0) break;
        try ctx.io.sleep(.fromNanoseconds(left), .awake);
    }
    return callback(ctx, state);
}

/// Send `bytes` compressed according to the request's `Accept-Encoding` headers (honoring
/// `q`-values; Brotli when `-Dbrotli=system` is enabled, otherwise pure-Zig gzip). Always emits
/// `Vary: accept-encoding` on non-empty bodies. Payloads whose compressed bound fits in the
/// 128 KiB thread-local scratch (~113 KiB input) allocate no heap memory; larger payloads allocate
/// from `ctx.allocator()` and fall back to uncompressed when `scratch_bytes` is too small.
/// `bytes` and `content_type` are borrowed until return. Returns `error.ResponseCommitted` if a
/// reply has already started.
pub fn sendCompressed(ctx: *Context, status: std.http.Status, bytes: []const u8, content_type: []const u8) !void {
    const compress = @import("compress.zig");
    if (bytes.len == 0) return ctx.response.sendAs(status, bytes, content_type, null);
    const enc = compress.negotiateHead(ctx.head);
    if (enc == .none) {
        return ctx.response.sendWithHeaders(status, bytes, content_type, &.{
            .{ .name = "vary", .value = "accept-encoding" },
        });
    }
    const result = compress.encode(ctx.allocator(), enc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return ctx.response.sendWithHeaders(status, bytes, content_type, &.{
            .{ .name = "vary", .value = "accept-encoding" },
        }),
        else => return err,
    };
    defer result.deinit(ctx.allocator());
    if (result.encoding == .none) {
        return ctx.response.sendWithHeaders(status, bytes, content_type, &.{
            .{ .name = "vary", .value = "accept-encoding" },
        });
    }
    const ce: []const u8 = switch (result.encoding) {
        .gzip => "gzip",
        .br => "br",
        .none => unreachable,
    };
    try ctx.response.sendWithHeaders(status, result.bytes, content_type, &.{
        .{ .name = "content-encoding", .value = ce },
        .{ .name = "vary", .value = "accept-encoding" },
    });
}
