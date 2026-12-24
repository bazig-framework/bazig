//! The application never owns the connection.
const std = @import("std");
const http = std.http;
const Application = @import("application.zig");
const Workspace = @import("workspace.zig");
const Context = @import("context.zig");
const multipart = @import("multipart.zig");
const correlation = @import("bazig_services").correlation;

var sequence: std.atomic.Value(u64) = .init(1);
const id_batch: u64 = 65536;
threadlocal var next_id: u64 = 0;
threadlocal var id_limit: u64 = 0;

inline fn allocateId() u64 {
    if (next_id == id_limit) {
        next_id = sequence.fetchAdd(id_batch, .monotonic);
        id_limit = next_id + id_batch;
    }
    const id = next_id;
    next_id += 1;
    return id;
}

const two_digits =
    "0001020304050607080910111213141516171819" ++
    "2021222324252627282930313233343536373839" ++
    "4041424344454647484950515253545556575859" ++
    "6061626364656667686970717273747576777879" ++
    "8081828384858687888990919293949596979899";

pub inline fn formatUint(buf: *[20]u8, value: u64) []const u8 { // internal
    var v = value;
    var pos: usize = 20;
    while (v >= 100) {
        const idx: usize = @intCast((v % 100) * 2);
        v /= 100;
        pos -= 2;
        buf[pos] = two_digits[idx];
        buf[pos + 1] = two_digits[idx + 1];
    }
    if (v < 10) {
        pos -= 1;
        buf[pos] = @as(u8, @intCast(v)) + '0';
    } else {
        const idx: usize = @intCast(v * 2);
        pos -= 2;
        buf[pos] = two_digits[idx];
        buf[pos + 1] = two_digits[idx + 1];
    }
    return buf[pos..20];
}

inline fn appendSlice(dest: []u8, pos: *usize, src: []const u8) void {
    @memcpy(dest[pos.*..][0..src.len], src);
    pos.* += src.len;
}

pub const DeferMeta = struct { // internal
    request_id: u64,
    pattern: []const u8,
    metric_route: []const u8,
    correlation_id: []const u8,
    reply: DeferReply,
};

/// What a handler set on the reply before deferring it.
pub const DeferReply = struct { // internal
    status: http.Status = .ok,
    cookie: ?[]const u8 = null,
    retry_after: ?[]const u8 = null,
    content_security_policy: ?[]const u8 = null,
    bearer_challenge: bool = false,
    no_store: bool = false,

    pub fn dupe(reply: DeferReply, gpa: std.mem.Allocator) !DeferReply { // internal
        var copy = reply;
        copy.cookie = null;
        copy.retry_after = null;
        copy.content_security_policy = null;
        errdefer copy.deinit(gpa);
        if (reply.cookie) |value| copy.cookie = try gpa.dupe(u8, value);
        if (reply.retry_after) |value| copy.retry_after = try gpa.dupe(u8, value);
        if (reply.content_security_policy) |value| copy.content_security_policy = try gpa.dupe(u8, value);
        return copy;
    }

    pub fn deinit(reply: DeferReply, gpa: std.mem.Allocator) void { // internal
        for ([_]?[]const u8{ reply.cookie, reply.retry_after, reply.content_security_policy }) |field| if (field) |value| gpa.free(value);
    }
};

pub const DeferFn = *const fn (*Context, *const [32]u8) anyerror!void; // internal

pub const DeferHook = struct { // internal
    ptr: *anyopaque,
    /// Null inside a deferred callback.
    schedule: ?*const fn (*anyopaque, u32, DeferFn, [32]u8, DeferMeta) anyerror!void,
    /// Send this many bytes of a borrowed file once everything written so far is on the wire.
    send_file: *const fn (*anyopaque, std.Io.File, u64) anyerror!void,
};

pub const Response = struct {
    id: []const u8,
    status: std.http.Status = .internal_server_error,
    request: *http.Server.Request,
    stopping: ?*const std.Io.Event,
    committed: bool = false,
    /// A serialized Set-Cookie value in request storage.
    cookie: ?[]const u8 = null,

    retry_after: ?[]const u8 = null,
    bearer_challenge: bool = false,
    /// A Content-Security-Policy for the reply, borrowed until it is sent.
    content_security_policy: ?[]const u8 = null,
    no_store: bool = false,
    defer_flush: bool = false, // internal
    deferred: bool = false, // internal
    defer_hook: ?DeferHook = null, // internal
    link: ?*@import("sse.zig").Link = null, // internal

    const Headers = [18]http.Header;
    pub const max_extra_headers = 8;

    fn headers(res: *const Response, buf: *Headers, kind: []const u8, location: ?[]const u8) []const http.Header {
        var n: usize = 0;
        const add = struct {
            fn add(list: *Headers, len: *usize, name: []const u8, value: []const u8) void {
                list[len.*] = .{ .name = name, .value = value };
                len.* += 1;
            }
        }.add;
        add(buf, &n, "x-request-id", res.id);
        add(buf, &n, "content-type", kind);
        add(buf, &n, "x-content-type-options", "nosniff");
        if (res.cookie) |value| add(buf, &n, "set-cookie", value);
        if (res.retry_after) |value| add(buf, &n, "retry-after", value);
        if (res.bearer_challenge) add(buf, &n, "www-authenticate", "Bearer");
        if (location) |value| add(buf, &n, "location", value);
        if (res.content_security_policy) |value| add(buf, &n, "content-security-policy", value);
        const page = std.mem.startsWith(u8, kind, "text/html");
        if (page or res.cookie != null or res.no_store) add(buf, &n, "cache-control", "no-store");
        if (page) add(buf, &n, "x-frame-options", "DENY");
        return buf[0..n];
    }

    fn commit(res: *Response, status: http.Status) !void {
        if (res.committed or res.deferred) return error.ResponseCommitted;
        if (@backingInt(status) < 200 or @backingInt(status) > 599) return error.InvalidStatus;
        if (res.stopping) |stop| if (stop.isSet()) {
            res.request.head.keep_alive = false;
        };
        res.status = status;
        res.committed = true;
    }

    pub fn begin(res: *Response, status: http.Status, content_type: []const u8, buffer: []u8) !http.BodyWriter {
        return res.beginWithHeaders(status, content_type, buffer, &.{});
    }

    /// `buffer` and every header slice are borrowed until the body ends.
    pub fn beginWithHeaders(
        res: *Response,
        status: http.Status,
        content_type: []const u8,
        buffer: []u8,
        additional: []const http.Header,
    ) !http.BodyWriter {
        try validateHeaders(additional);
        try res.commit(status);
        var buf: Headers = undefined;
        const base = res.headers(&buf, content_type, null);
        var len = base.len;
        for (additional) |h| {
            buf[len] = h;
            len += 1;
        }
        return res.request.respondStreaming(buffer, .{ .respond_options = .{
            .status = status,
            .extra_headers = buf[0..len],
        } });
    }

    pub fn beginEvents(res: *Response) !void {
        try res.commit(.ok);
        res.request.head.keep_alive = false;
        res.no_store = true;
        var extra: Headers = undefined;
        const out = res.request.server.out;
        try out.writeAll("HTTP/1.1 200 OK\r\n");
        for (res.headers(&extra, "text/event-stream", null)) |h| try out.print("{s}: {s}\r\n", .{ h.name, h.value });
        try out.writeAll("x-accel-buffering: no\r\nconnection: close\r\n\r\n");
        try out.flush();
    }

    /// `key` is the request's Sec-WebSocket-Key.
    pub fn beginUpgrade(res: *Response, key: []const u8) !void { // internal
        if (res.committed or res.deferred) return error.ResponseCommitted;
        res.status = .switching_protocols;
        res.committed = true;
        res.request.head.keep_alive = false;
        res.request.head.expect = null;
        const extra = [_]http.Header{ .{ .name = "x-request-id", .value = res.id }, .{ .name = "set-cookie", .value = res.cookie orelse "" } };
        _ = try res.request.respondWebSocket(.{ .key = key, .extra_headers = extra[0..if (res.cookie == null) 1 else 2] });
        try res.request.server.out.flush();
    }

    pub fn send(res: *Response, status: http.Status, bytes: []const u8) !void {
        return res.sendAs(status, bytes, "text/plain; charset=utf-8", null);
    }

    /// All slices, including the quoted entity tag, are borrowed until return.
    pub fn sendAsset(res: *Response, bytes: []const u8, mime: []const u8, cache: []const u8, etag: []const u8) !void {
        const method = res.request.head.method;
        if (method != .GET and method != .HEAD) return error.InvalidMethod;
        for ([_][]const u8{ mime, cache }) |value| {
            if (std.mem.trim(u8, value, " ").len == 0) return error.InvalidHeader;
            for (value) |c| if (c < 32 or c > 126) return error.InvalidHeader;
        }
        const tag = try validateTag(etag);

        const match = ifNoneMatch(res, tag);
        try res.commit(if (match) .not_modified else .ok);
        var request = res.request.*;
        if (match) request.head.method = .HEAD;
        try request.respond(bytes, .{ .status = res.status, .extra_headers = &.{
            .{ .name = "x-request-id", .value = res.id },
            .{ .name = "content-type", .value = mime },
            .{ .name = "cache-control", .value = cache },
            .{ .name = "etag", .value = etag },
            .{ .name = "x-content-type-options", .value = "nosniff" },
        } });
    }

    pub fn sendFile(res: *Response, io: std.Io, status: http.Status, file: std.Io.File, size: u64, kind: []const u8, cache: []const u8) !void {
        try res.commit(status);
        const extra = [_]http.Header{
            .{ .name = "x-request-id", .value = res.id },
            .{ .name = "content-type", .value = kind },
            .{ .name = "cache-control", .value = cache },
            .{ .name = "x-content-type-options", .value = "nosniff" },
        };
        var buffer: [4096]u8 = undefined;
        var body = try res.request.respondStreaming(&buffer, .{ .content_length = size, .respond_options = .{ .status = status, .extra_headers = &extra } });
        // Smaller files fit in the pending buffer, which saves a descriptor per reply.
        if (size > 1024 * 1024 and res.request.head.method != .HEAD) if (res.defer_hook) |hook| {
            try res.request.server.out.flush();
            return hook.send_file(hook.ptr, file, size);
        };
        var input: [4096]u8 = undefined;
        var reader = file.reader(io, &input);
        try reader.interface.streamExact(&body.writer, std.math.cast(usize, size) orelse return error.FileTooBig);
        try body.end();
    }

    pub fn sendAs(res: *Response, status: http.Status, bytes: []const u8, kind: []const u8, location: ?[]const u8) !void {
        try res.commit(status);
        if (res.request.head.expect == null and res.request.server.reader.state == .ready) {
            return res.writeFast(status, bytes, kind, location, &.{});
        }
        var extra: Headers = undefined;
        try res.request.respond(bytes, .{ .status = status, .extra_headers = res.headers(&extra, kind, location) });
    }

    /// All slices are borrowed until return.
    pub fn sendWithHeaders(
        res: *Response,
        status: http.Status,
        bytes: []const u8,
        kind: []const u8,
        additional: []const http.Header,
    ) !void {
        try validateHeaders(additional);
        try res.commit(status);
        if (res.request.head.expect == null and res.request.server.reader.state == .ready) {
            return res.writeFast(status, bytes, kind, null, additional);
        }
        var buf: Headers = undefined;
        const base = res.headers(&buf, kind, null);
        var len = base.len;
        for (additional) |h| {
            buf[len] = h;
            len += 1;
        }
        try res.request.respond(bytes, .{ .status = status, .extra_headers = buf[0..len] });
    }

    fn writeSimple200Head(dst: []u8, pos: *usize, keep_alive: bool, cl: []const u8, id: []const u8, kind: []const u8) void {
        appendSlice(dst, pos, if (keep_alive)
            "HTTP/1.1 200 OK\r\ncontent-length: "
        else
            "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: ");
        appendSlice(dst, pos, cl);
        appendSlice(dst, pos, "\r\nx-request-id: ");
        appendSlice(dst, pos, id);
        appendSlice(dst, pos, "\r\ncontent-type: ");
        appendSlice(dst, pos, kind);
        appendSlice(dst, pos, "\r\nx-content-type-options: nosniff\r\n\r\n");
    }

    fn writeFast(
        res: *Response,
        status: http.Status,
        bytes: []const u8,
        kind: []const u8,
        location: ?[]const u8,
        additional: []const http.Header,
    ) !void {
        const out = res.request.server.out;
        var len_buf: [20]u8 = undefined;
        const cl = formatUint(&len_buf, bytes.len);
        const no_body = res.request.head.method == .HEAD or status == .no_content or status == .not_modified;
        const simple = res.cookie == null and res.retry_after == null and !res.bearer_challenge and
            location == null and res.content_security_policy == null and !res.no_store and
            additional.len == 0 and !std.mem.startsWith(u8, kind, "text/html");
        if (simple and kind.len <= 64 and status == .ok) {
            const need = 256 + bytes.len;
            if (out.buffer.len - out.end >= need) {
                var n = out.end;
                writeSimple200Head(out.buffer, &n, res.request.head.keep_alive, cl, res.id, kind);
                if (!no_body and bytes.len > 0) appendSlice(out.buffer, &n, bytes);
                out.end = n;
                if (!res.defer_flush) try out.flush();
                return;
            }
            var hdr: [256]u8 = undefined;
            var n: usize = 0;
            writeSimple200Head(&hdr, &n, res.request.head.keep_alive, cl, res.id, kind);
            try out.writeAll(hdr[0..n]);
            if (!no_body and bytes.len > 0) try out.writeAll(bytes);
            if (!res.defer_flush) try out.flush();
            return;
        }
        if (status == .ok) {
            try out.writeAll("HTTP/1.1 200 OK\r\n");
        } else {
            var code_buf: [20]u8 = undefined;
            const code = formatUint(&code_buf, @backingInt(status));
            const phrase = status.phrase() orelse "";
            var line: [96]u8 = undefined;
            var n: usize = 0;
            appendSlice(&line, &n, "HTTP/1.1 ");
            appendSlice(&line, &n, code);
            appendSlice(&line, &n, " ");
            appendSlice(&line, &n, phrase);
            appendSlice(&line, &n, "\r\n");
            try out.writeAll(line[0..n]);
        }
        if (!res.request.head.keep_alive) try out.writeAll("connection: close\r\n");
        if (status != .no_content) {
            try out.writeAll("content-length: ");
            try out.writeAll(cl);
            try out.writeAll("\r\n");
        }
        var extra: Headers = undefined;
        for (res.headers(&extra, kind, location)) |h| {
            try out.writeAll(h.name);
            try out.writeAll(": ");
            try out.writeAll(h.value);
            try out.writeAll("\r\n");
        }
        for (additional) |h| {
            try out.writeAll(h.name);
            try out.writeAll(": ");
            try out.writeAll(h.value);
            try out.writeAll("\r\n");
        }
        try out.writeAll("\r\n");
        if (!no_body and bytes.len > 0) try out.writeAll(bytes);
        if (!res.defer_flush) try out.flush();
    }

    /// `etag` must be a quoted tag; it is sent on the 304 with `additional`, which are borrowed
    /// until return.
    pub fn sendNotModified(res: *Response, etag: []const u8, additional: []const http.Header) !bool {
        const tag = try validateTag(etag);
        try validateHeaders(additional);
        if (!ifNoneMatch(res, tag)) return false;
        try res.commit(.not_modified);
        var buf: Headers = undefined;
        buf[0] = .{ .name = "x-request-id", .value = res.id };
        buf[1] = .{ .name = "etag", .value = tag };
        var len: usize = 2;
        for (additional) |h| {
            buf[len] = h;
            len += 1;
        }
        try res.request.respond("", .{ .status = .not_modified, .extra_headers = buf[0..len], .transfer_encoding = .none });
        return true;
    }
};

fn validateHeaders(additional: []const http.Header) !void {
    if (additional.len > Response.max_extra_headers) return error.TooManyHeaders;
    for (additional) |h| {
        if (h.name.len == 0) return error.InvalidHeader;
        for (h.name) |c| if (c <= 32 or c >= 127 or c == ':') return error.InvalidHeader;
        for (h.value) |c| if (c < 32 or c >= 127) return error.InvalidHeader;
    }
}

fn validateTag(etag: []const u8) ![]const u8 {
    const tag = strongPart(etag);
    if (tag.len < 2 or tag[0] != '"' or tag[tag.len - 1] != '"') return error.InvalidHeader;
    for (tag[1 .. tag.len - 1]) |c| if (c <= 32 or c == '"' or c > 126) return error.InvalidHeader;
    return tag;
}

fn ifNoneMatch(res: *const Response, tag: []const u8) bool {
    var headers_it = http.HeaderIterator.init(res.request.head_buffer);
    while (headers_it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "if-none-match") and matchesTag(h.value, tag)) return true;
    }
    return false;
}

fn strongPart(tag: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, tag, "W/")) tag[2..] else tag;
}

fn matchesTag(value: []const u8, tag: []const u8) bool {
    var rest = std.mem.trim(u8, value, " \t");
    if (std.mem.eql(u8, rest, "*")) return true;
    var found = false;
    while (rest.len != 0) {
        rest = strongPart(rest);
        if (rest.len == 0 or rest[0] != '"') return false;
        const end = (std.mem.findScalar(u8, rest[1..], '"') orelse return false) + 2;
        if (std.mem.eql(u8, rest[0..end], tag)) found = true;
        rest = std.mem.trimStart(u8, rest[end..], " \t");
        if (rest.len == 0) break;
        if (rest[0] != ',') return false;
        rest = std.mem.trimStart(u8, rest[1..], " \t");
    }
    return found;
}

fn inboundCorrelation(head: []const u8) ?[]const u8 {
    var it = http.HeaderIterator.init(head);
    while (it.next()) |item| if (std.ascii.eqlIgnoreCase(item.name, "x-correlation-id")) return if (correlation.valid(item.value)) item.value else null;
    return null;
}

pub fn serveConnection(app: *const Application, space: *Workspace, io: std.Io, in: *std.Io.Reader, out: *std.Io.Writer) !void {
    return serveFrom(app, space, io, in, out, null);
}

pub fn serveFrom(app: *const Application, space: *Workspace, io: std.Io, in: *std.Io.Reader, out: *std.Io.Writer, peer: ?std.Io.net.IpAddress) !void {
    if (!app.frozen) return error.NotFinalized;
    var wire = http.Server.init(in, out);
    while (try receive(&wire, app.config.header_bytes)) |head| {
        var request = head;
        const keep = try processWith(app, space, io, &request, null, null, app.config.metrics, peer, in.bufferedLen() > 0, null, null);
        if (!keep) {
            if (out.end > 0) try out.flush();
            return;
        }
    }
    if (out.end > 0) try out.flush();
}

pub fn reject(out: *std.Io.Writer, status: http.Status) !void { // internal
    try out.print("HTTP/1.1 {d} {s}\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", .{ @backingInt(status), status.phrase().? });
    try out.flush();
}

const HeadScan = union(enum) {
    incomplete,
    oversize,
    bad_request,
    bad_version,
    ok: struct { head: http.Server.Request.Head, len: usize },
};

inline fn word4(bytes: *const [4]u8) u32 {
    return @bitCast(bytes.*);
}

inline fn word8(bytes: *const [8]u8) u64 {
    return @bitCast(bytes.*);
}

fn parseMethod(s: []const u8) ?http.Method {
    return switch (s.len) {
        3 => if (s[0] == 'G' and s[1] == 'E' and s[2] == 'T') .GET else if (s[0] == 'P' and s[1] == 'U' and s[2] == 'T') .PUT else std.meta.stringToEnum(http.Method, s),
        4 => switch (word4(s[0..4])) {
            word4("POST") => .POST,
            word4("HEAD") => .HEAD,
            else => std.meta.stringToEnum(http.Method, s),
        },
        5 => if (word4(s[0..4]) == word4("PATC") and s[4] == 'H') .PATCH else std.meta.stringToEnum(http.Method, s),
        6 => if (word4(s[0..4]) == word4("DELE") and s[4] == 'T' and s[5] == 'E') .DELETE else std.meta.stringToEnum(http.Method, s),
        7 => if (word4(s[0..4]) == word4("OPTI") and s[4] == 'O' and s[5] == 'N' and s[6] == 'S') .OPTIONS else std.meta.stringToEnum(http.Method, s),
        else => std.meta.stringToEnum(http.Method, s),
    };
}

inline fn trimOws(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < end and (s[start] == ' ' or s[start] == '\t')) start += 1;
    while (end > start and (s[end - 1] == ' ' or s[end - 1] == '\t')) end -= 1;
    return s[start..end];
}

inline fn parseDecU64(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    var v: u64 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        const mul = @mulWithOverflow(v, 10);
        if (mul[1] != 0) return null;
        const add = @addWithOverflow(mul[0], c - '0');
        if (add[1] != 0) return null;
        v = add[0];
    }
    return v;
}

inline fn isTchar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

/// Single-pass HTTP/1.1 head scanner and validator. Returns `.incomplete` when `\r\n\r\n` has
/// not yet arrived in `bytes` within `limit`.
pub fn scanHead(bytes: []const u8, limit: usize) HeadScan { // internal
    if (bytes.len == 0) return .incomplete;
    const scan_end = @min(bytes.len, limit);
    const first_cr = std.mem.findScalar(u8, bytes[0..scan_end], '\r') orelse {
        return if (bytes.len >= limit) .oversize else .incomplete;
    };
    if (first_cr + 1 >= bytes.len) return if (bytes.len >= limit) .oversize else .incomplete;
    if (bytes[first_cr + 1] != '\n') return .bad_request;
    const first_line = bytes[0..first_cr];
    if (first_line.len < 10) return .bad_request;
    for (first_line) |c| if (c < 0x20 or c == 0x7f) return .bad_request;
    const method_end = std.mem.findScalar(u8, first_line, ' ') orelse return .bad_request;
    const method = parseMethod(first_line[0..method_end]) orelse return .bad_request;
    const version_start = std.mem.findScalarLast(u8, first_line, ' ') orelse return .bad_request;
    if (version_start == method_end) return .bad_request;
    const version_str = first_line[version_start + 1 ..];
    if (version_str.len != 8) return .bad_request;
    const version: http.Version = switch (word8(version_str[0..8])) {
        word8("HTTP/1.1") => .@"HTTP/1.1",
        word8("HTTP/1.0") => .@"HTTP/1.0",
        else => return .bad_request,
    };
    var head: http.Server.Request.Head = .{
        .method = method,
        .target = first_line[method_end + 1 .. version_start],
        .version = version,
        .expect = null,
        .content_type = null,
        .content_length = null,
        .transfer_encoding = .none,
        .transfer_compression = .identity,
        .keep_alive = version == .@"HTTP/1.1",
    };
    var pos: usize = first_cr + 2;
    var hosts: usize = 0;
    var has_te = false;
    while (true) {
        if (pos >= scan_end) return if (bytes.len >= limit) .oversize else .incomplete;
        if (bytes[pos] == '\r') {
            if (pos + 1 >= bytes.len) return if (bytes.len >= limit) .oversize else .incomplete;
            if (bytes[pos + 1] != '\n') return .bad_request;
            const head_len = pos + 2;
            if (head_len > limit) return .oversize;
            if (version != .@"HTTP/1.1") return .bad_version;
            if (hosts != 1) return .bad_request;
            if (has_te and head.content_length != null) return .bad_request;
            return .{ .ok = .{ .head = head, .len = head_len } };
        }
        if (bytes[pos] == ' ' or bytes[pos] == '\t') return .bad_request;
        const line_cr = std.mem.findScalarPos(u8, bytes[0..scan_end], pos, '\r') orelse {
            return if (bytes.len >= limit) .oversize else .incomplete;
        };
        if (line_cr + 1 >= bytes.len) return if (bytes.len >= limit) .oversize else .incomplete;
        if (bytes[line_cr + 1] != '\n') return .bad_request;
        const line = bytes[pos..line_cr];
        pos = line_cr + 2;
        const colon = std.mem.findScalar(u8, line, ':') orelse return .bad_request;
        if (colon == 0) return .bad_request;
        const name = line[0..colon];
        for (name) |c| if (!isTchar(c)) return .bad_request;
        const raw_value = line[colon + 1 ..];
        for (raw_value) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return .bad_request;
        const value = trimOws(raw_value);
        switch (name.len) {
            4 => if ((name[0] | 0x20) == 'h' and std.ascii.eqlIgnoreCase(name, "host")) {
                if (value.len == 0) return .bad_request;
                hosts += 1;
            },
            6 => if ((name[0] | 0x20) == 'e' and std.ascii.eqlIgnoreCase(name, "expect")) {
                head.expect = value;
            },
            10 => if ((name[0] | 0x20) == 'c' and std.ascii.eqlIgnoreCase(name, "connection")) {
                if (value.len == 5 and std.ascii.eqlIgnoreCase(value, "close")) {
                    head.keep_alive = false;
                } else if (value.len != 10 or !std.ascii.eqlIgnoreCase(value, "keep-alive")) {
                    var tokens = std.mem.splitScalar(u8, value, ',');
                    while (tokens.next()) |token| {
                        if (std.ascii.eqlIgnoreCase(trimOws(token), "close")) head.keep_alive = false;
                    }
                }
            },
            12 => if ((name[0] | 0x20) == 'c' and std.ascii.eqlIgnoreCase(name, "content-type")) {
                head.content_type = value;
            },
            14 => if ((name[0] | 0x20) == 'c' and std.ascii.eqlIgnoreCase(name, "content-length")) {
                if (head.content_length != null) return .bad_request;
                head.content_length = parseDecU64(value) orelse return .bad_request;
            },
            16 => if ((name[0] | 0x20) == 'c' and std.ascii.eqlIgnoreCase(name, "content-encoding")) {
                if (head.transfer_compression != .identity) return .bad_request;
                head.transfer_compression = http.ContentEncoding.fromString(value) orelse return .bad_request;
            },
            17 => if ((name[0] | 0x20) == 't' and std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
                if (has_te or value.len != 7 or !std.ascii.eqlIgnoreCase(value, "chunked")) return .bad_request;
                has_te = true;
                head.transfer_encoding = .chunked;
            },
            else => {},
        }
    }
}

pub const BufferedReceive = union(enum) { // internal
    incomplete,
    rejected,
    request: http.Server.Request,
};

/// Parse one complete request head directly from `wire.reader.in.buffered()` without blocking I/O.
pub fn tryReceiveBuffered(wire: *http.Server, limit: usize) !BufferedReceive { // internal
    const in = wire.reader.in;
    const buf = in.buffered();
    const max_len = @min(limit, wire.reader.max_head_len);
    switch (scanHead(buf, max_len)) {
        .incomplete => return .incomplete,
        .oversize => {
            try reject(wire.out, .request_header_fields_too_large);
            return .rejected;
        },
        .bad_version => {
            try reject(wire.out, .http_version_not_supported);
            return .rejected;
        },
        .bad_request => {
            try reject(wire.out, .bad_request);
            return .rejected;
        },
        .ok => |parsed| {
            wire.reader.trailers = &.{};
            wire.reader.state = .received_head;
            const head_buffer = buf[0..parsed.len];
            in.toss(parsed.len);
            return .{ .request = .{
                .server = wire,
                .head_buffer = head_buffer,
                .head = parsed.head,
            } };
        },
    }
}

pub fn receive(wire: *http.Server, limit: usize) !?http.Server.Request {
    const in = wire.reader.in;
    if (in.bufferedLen() > 0) {
        switch (try tryReceiveBuffered(wire, limit)) {
            .request => |req| return req,
            .rejected => return null,
            .incomplete => {},
        }
    }
    // Flush any coalesced pipelined replies before blocking for more bytes.
    if (wire.out.end > 0) try wire.out.flush();
    const head_buffer = wire.reader.receiveHead() catch |err| {
        switch (err) {
            error.HttpConnectionClosing => return null,
            error.ReadFailed => return err,
            error.HttpHeadersOversize => try reject(wire.out, .request_header_fields_too_large),
            else => try reject(wire.out, .bad_request),
        }
        return null;
    };
    if (head_buffer.len > limit) {
        try reject(wire.out, .request_header_fields_too_large);
        return null;
    }
    switch (scanHead(head_buffer, limit)) {
        .ok => |parsed| return .{
            .server = wire,
            .head_buffer = head_buffer,
            .head = parsed.head,
        },
        .oversize => {
            try reject(wire.out, .request_header_fields_too_large);
            return null;
        },
        .bad_version => {
            try reject(wire.out, .http_version_not_supported);
            return null;
        },
        .bad_request, .incomplete => {
            try reject(wire.out, .bad_request);
            return null;
        },
    }
}

const ChunkDecode = union(enum) {
    done: struct { body: []const u8, consumed: usize },
    too_large,
    fallback,
};

fn decodeBufferedChunks(buf: []const u8, dest: []u8, max_bytes: usize) ChunkDecode {
    var pos: usize = 0;
    var out_len: usize = 0;
    while (true) {
        if (pos >= buf.len) return .fallback;
        var size: usize = 0;
        var digits: usize = 0;
        while (pos < buf.len) : (pos += 1) {
            const c = buf[pos];
            const d: usize = switch (c) {
                '0'...'9' => c - '0',
                'a'...'f' => c - 'a' + 10,
                'A'...'F' => c - 'A' + 10,
                '\r' => break,
                else => return .fallback,
            };
            if (digits >= @sizeOf(usize) * 2) return .fallback;
            size = (size << 4) | d;
            digits += 1;
        }
        if (digits == 0 or pos + 1 >= buf.len or buf[pos] != '\r' or buf[pos + 1] != '\n') return .fallback;
        pos += 2;
        if (size == 0) {
            if (pos + 1 >= buf.len or buf[pos] != '\r' or buf[pos + 1] != '\n') return .fallback;
            return .{ .done = .{ .body = dest[0..out_len], .consumed = pos + 2 } };
        }
        if (size > max_bytes - out_len or out_len + size > dest.len) return .too_large;
        if (pos + size + 2 > buf.len) return .fallback;
        if (buf[pos + size] != '\r' or buf[pos + size + 1] != '\n') return .fallback;
        @memcpy(dest[out_len..][0..size], buf[pos..][0..size]);
        out_len += size;
        pos += size + 2;
    }
}

fn invalid(req: *http.Server.Request, status: http.Status) !bool {
    try reject(req.server.out, status);
    return false;
}

pub fn process(app: *const Application, space: *Workspace, io: std.Io, request: *http.Server.Request, stopping: ?*const std.Io.Event, link: ?*@import("sse.zig").Link, metrics: ?*@import("metrics.zig").Registry, peer: ?std.Io.net.IpAddress) !bool {
    return processWith(app, space, io, request, stopping, link, metrics, peer, false, null, null);
}

pub fn contentType(head: []const u8) []const u8 { // internal
    var value: []const u8 = "";
    var fields = http.HeaderIterator.init(head);
    while (fields.next()) |field| if (std.ascii.eqlIgnoreCase(field.name, "content-type")) {
        value = field.value;
    };
    return value;
}

/// Takes over `received`, an upload the transport has already parsed.
pub fn processWith(app: *const Application, space: *Workspace, io: std.Io, request: *http.Server.Request, stopping: ?*const std.Io.Event, link: ?*@import("sse.zig").Link, metrics: ?*@import("metrics.zig").Registry, peer: ?std.Io.net.IpAddress, defer_flush: bool, defer_hook: ?DeferHook, received: ?multipart.Upload) !bool { // internal
    defer space.reset();
    var upload = received;
    defer if (upload) |*parsed| if (parsed.file) |*file| file.discard(io);
    var target = request.head.target;
    var head = request.head_buffer;
    var body: []const u8 = "";
    const length = request.head.content_length;
    const chunked = request.head.transfer_encoding == .chunked;
    if (target.len == 0 or target[0] != '/' or (length != null and chunked) or
        (request.head.method == .HEAD and (chunked or (length orelse 0) != 0)))
        return invalid(request, .bad_request);
    var path: []const u8 = target;
    var query: []const u8 = "";
    var query_split: ?usize = null;
    for (target, 0..) |c, i| {
        if (c == ' ' or c == '#' or c == '\t') return invalid(request, .bad_request);
        if (c == '?' and query_split == null) query_split = i;
    }
    if (query_split) |qi| {
        path = target[0..qi];
        query = target[qi + 1 ..];
    }
    if (request.head.expect) |expect| {
        if (!std.mem.eql(u8, expect, "100-continue")) return invalid(request, .expectation_failed);
    }
    if (length == 0) request.head.content_length = null;
    const has_body = request.head.content_length != null or request.head.transfer_encoding != .none;
    var found = try app.lookup(request.head.method, path);
    const limits = if (found == .found) found.found.upload else null;
    if (has_body) {
        const max = if (limits) |l| l.max_bytes else app.config.body_bytes;
        if ((length orelse 0) > max) return invalid(request, .payload_too_large);
        const in = request.server.reader.in;
        var fast_done = false;
        if (limits == null and request.head.expect == null) {
            if (!chunked) {
                if (length) |expected| if (expected <= in.bufferedLen()) {
                    const cl: usize = @intCast(expected);
                    body = in.buffered()[0..cl];
                    in.toss(cl);
                    request.server.reader.state = .ready;
                    fast_done = true;
                };
            } else {
                switch (decodeBufferedChunks(in.buffered(), space.body, app.config.body_bytes)) {
                    .done => |decoded| {
                        body = decoded.body;
                        in.toss(decoded.consumed);
                        request.server.reader.state = .ready;
                        fast_done = true;
                    },
                    .too_large => return invalid(request, .payload_too_large),
                    .fallback => {},
                }
            }
        }
        if (!fast_done) {
            if (head.len > space.head.len) return error.HttpHeadersOversize;
            const target_off = @intFromPtr(target.ptr) - @intFromPtr(head.ptr);
            const saved = space.head[0..head.len];
            @memcpy(saved, head);
            head = saved;
            request.head_buffer = saved;
            target = saved[target_off..][0..target.len];
            if (query_split) |qi| {
                path = target[0..qi];
                query = target[qi + 1 ..];
            } else {
                path = target;
                query = "";
            }
            if (found == .found) found.found.path = path;
            if (limits) |l| {
                const reader = try request.readerExpectContinue(space.body);
                upload = multipart.read(io, space.allocator(), reader, contentType(head), .{
                    .max_bytes = l.max_bytes,
                    .field_bytes = app.config.body_bytes,
                    .temp_dir = l.temp_dir,
                }) catch |err| switch (err) {
                    error.UnsupportedMediaType => return invalid(request, .unsupported_media_type),
                    error.TooLarge => return invalid(request, .payload_too_large),
                    error.InvalidMultipart => return invalid(request, .bad_request),
                    error.OutOfMemory => return invalid(request, .service_unavailable),
                    error.ReadFailed => return invalid(request, .bad_request),
                    else => return err,
                };
            } else {
                const reader = try request.readerExpectContinue(&.{});
                const n = reader.readSliceShort(space.body[0..@min(space.body.len, app.config.body_bytes + 1)]) catch return invalid(request, .bad_request);
                if (n > app.config.body_bytes or n == space.body.len) return invalid(request, .payload_too_large);
                if (length) |expected| if (n != expected) return invalid(request, .bad_request);
                body = space.body[0..n];
            }
            if (request.server.reader.state != .ready) return invalid(request, .bad_request);
        }
    } else {
        request.server.reader.state = .ready;
    }
    const id = allocateId();
    var random_id: [24]u8 = undefined;
    const inbound = if (app.config.adopt_correlation) inboundCorrelation(head) else null;
    const correlation_id = inbound orelse correlation.generate(io, &random_id);
    var digits: [20]u8 = undefined;
    var response: Response = .{ .request = request, .stopping = stopping, .link = link, .defer_flush = defer_flush, .defer_hook = defer_hook, .id = formatUint(&digits, id) };
    var pattern: []const u8 = "-";
    var metric_route: []const u8 = "-";
    var failure: ?[]const u8 = null;
    const log = app.config.access_log;
    const timed = log != null or metrics != null;
    const start = if (timed) std.Io.Timestamp.now(io, .awake) else std.Io.Timestamp.zero;
    defer if (timed and !response.deferred) {
        const elapsed = @max(0, start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds());
        if (log) |emit| emit(.{ .request_id = id, .correlation_id = correlation_id, .method = @tagName(request.head.method), .route = pattern, .status = @backingInt(response.status), .duration_us = @intCast(@divTrunc(elapsed, 1000)), .@"error" = failure });
        if (metrics) |registry| registry.observeHttp(metric_route, @tagName(request.head.method), @intCast(@backingInt(response.status)), @intCast(elapsed));
    };
    switch (found) {
        .missing => try response.send(.not_found, "Not Found"),
        .method_not_allowed => |allowed| {
            var buf: [128]u8 = undefined;
            var list: std.Io.Writer = .fixed(&buf);
            var methods = allowed.iterator();
            while (methods.next()) |method| {
                if (list.buffered().len != 0) try list.writeAll(", ");
                try list.writeAll(@tagName(method));
            }
            try response.commit(.method_not_allowed);
            try request.respond("Method Not Allowed", .{ .status = .method_not_allowed, .extra_headers = &.{ .{ .name = "x-request-id", .value = response.id }, .{ .name = "allow", .value = list.buffered() } } });
        },
        .found => |route| {
            pattern = route.pattern;
            metric_route = route.name orelse route.pattern;
            var ctx: Context = .{
                .request_id = id,
                .correlation_id = correlation_id,
                .io = io,
                .route = route,
                .method = request.head.method,
                .query = query,
                .head = head,
                .peer = peer,
                .trusted_proxies = &app.config.trusted_proxies,
                .body = body,
                .scratch = space.allocator(),
                .response = &response,
                .remaining = app.middleware.items,
                .services = app.service,
                .describe = app.describe,
                .upload = if (upload) |*parsed| parsed else null,
            };
            var failed = true;
            defer if (link) |l| l.finish(failed);
            ctx.next() catch |err| {
                failure = @errorName(err);
                if (response.committed or response.deferred or err == error.Canceled) return false;
                if (log == null) std.log.warn("request {d} failed on {s}: {t}", .{ id, pattern, err });
                if (err == error.OutOfMemory) {
                    try response.send(.service_unavailable, "Service Unavailable");
                } else if (app.config.diagnostics) {
                    try @import("diagnostics.zig").failure(&ctx, err);
                } else try response.send(.internal_server_error, "Internal Server Error");
            };
            failed = false;
            if (response.deferred) return true;
            if (!response.committed) try response.send(.internal_server_error, "Internal Server Error");
        },
    }
    return request.head.keep_alive and request.server.reader.state == .ready;
}
