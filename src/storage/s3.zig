//! S3 borrows the HTTP client, clock and all configuration slices.
const std = @import("std");
const storage = @import("root.zig");
const Clock = @import("bazig_services").Clock;
const HttpClient = @import("bazig_services").HttpClient;
const S3 = @This();
const Io = std.Io;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const Method = std.http.Method;

client: *HttpClient,
clock: Clock,
cfg: Config,

pub const Config = struct {
    endpoint: Bytes,
    region: Bytes,
    bucket: Bytes,
    addressing: enum { path, virtual } = .path,
    access_key: Bytes,
    secret_key: Bytes,
    session_token: ?Bytes = null,
    timeout_ms: u32 = 30000,
    retries: u8 = 2,
    part_bytes: usize = 5 * 1024 * 1024,
    max_response_bytes: usize = 4 * 1024 * 1024,

    pub fn validate(c: Config) !void {
        if (c.part_bytes < 5 * 1024 * 1024 or c.part_bytes > 1024 * 1024 * 1024 or c.timeout_ms == 0 or c.retries > 8 or c.max_response_bytes == 0) return error.InvalidLimits;
        const prefix = if (std.mem.startsWith(u8, c.endpoint, "https://")) @as(usize, 8) else if (std.mem.startsWith(u8, c.endpoint, "http://")) @as(usize, 7) else return error.InvalidEndpoint;
        var parts = std.mem.splitScalar(u8, c.endpoint[prefix..], ':');
        const host = parts.first();
        if (host.len > 253 or !dnsName(host)) return error.InvalidEndpoint;
        if (parts.next()) |port| {
            if (port.len == 0 or port[0] == '0' or parts.next() != null) return error.InvalidEndpoint;
            for (port) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidEndpoint;
            _ = std.fmt.parseInt(u16, port, 10) catch return error.InvalidEndpoint;
        }
        if (c.bucket.len < 3 or c.bucket.len > 63 or !dnsName(c.bucket) or (c.addressing == .virtual and host.len + 1 + c.bucket.len > 253)) return error.InvalidBucket;
        if (c.region.len > 63 or !dnsName(c.region)) return error.InvalidRegion;
        if (c.access_key.len == 0 or c.access_key.len > 256 or c.secret_key.len == 0 or c.secret_key.len > 1024) return error.InvalidCredentials;
        for (c.access_key) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.InvalidCredentials;
        if (c.session_token) |token| {
            if (token.len == 0 or token.len > 8192) return error.InvalidCredentials;
            for (token) |ch| if (ch < 33 or ch > 126) return error.InvalidCredentials;
        }
    }
};

fn dnsName(name: Bytes) bool {
    var labels = std.mem.splitScalar(u8, name, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-') return false;
    }
    return true;
}

pub fn init(client: *HttpClient, clock: Clock, cfg: Config) !S3 {
    try cfg.validate();
    return .{ .client = client, .clock = clock, .cfg = cfg };
}

fn encode(a: Allocator, value: Bytes, keep_slash: bool) !Bytes {
    const hex = "0123456789ABCDEF";
    const out = try a.alloc(u8, 3 * value.len);
    var n: usize = 0;
    for (value) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "-_.~", ch) != null or (keep_slash and ch == '/')) {
            out[n] = ch;
            n += 1;
        } else {
            out[n..][0..3].* = .{ '%', hex[ch >> 4], hex[ch & 15] };
            n += 3;
        }
    }
    return out[0..n];
}

fn digest(s: Bytes) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(s, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

fn mac(key: Bytes, msg: Bytes) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&out, msg, key);
    return out;
}

const Target = struct {
    scheme: Bytes,
    host: Bytes,
    path: Bytes,
    date: Bytes,
    scope: Bytes,

    fn signature(t: Target, a: Allocator, c: Config, method: Method, query: Bytes, headers: Bytes, names: Bytes, payload: Bytes) ![64]u8 {
        const canonical = try fmt(a, "{s}\n{s}\n{s}\n{s}\n\n{s}\n{s}", .{ @tagName(method), t.path, query, headers, names, payload });
        const msg = try fmt(a, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ t.date, t.scope, digest(canonical) });
        const date_key = mac(try fmt(a, "AWS4{s}", .{c.secret_key}), t.date[0..8]);
        const region_key = mac(&date_key, c.region);
        const service_key = mac(&region_key, "s3");
        const signing_key = mac(&service_key, "aws4_request");
        return std.fmt.bytesToHex(mac(&signing_key, msg), .lower);
    }
};

fn target(self: S3, a: Allocator, key: Bytes) !Target {
    const c = self.cfg;
    const ms = self.clock.wallMs();
    if (ms < 0 or ms >= 253402300800000) return error.InvalidTime;
    const epoch = std.time.epoch.EpochSeconds{ .secs = @intCast(@divTrunc(ms, 1000)) };
    const year = epoch.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const time = epoch.getDaySeconds();
    const date = try fmt(a, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{ year.year, month.month.numeric(), month.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute() });
    const start = std.mem.findScalar(u8, c.endpoint, ':').? + 3;
    const host = c.endpoint[start..];
    const path = try encode(a, key, true);
    return .{
        .scheme = c.endpoint[0..start],
        .host = if (c.addressing == .virtual) try fmt(a, "{s}.{s}", .{ c.bucket, host }) else host,
        .path = if (c.addressing == .virtual) try fmt(a, "/{s}", .{path}) else if (key.len == 0) try fmt(a, "/{s}", .{c.bucket}) else try fmt(a, "/{s}/{s}", .{ c.bucket, path }),
        .date = date,
        .scope = try fmt(a, "{s}/{s}/s3/aws4_request", .{ date[0..8], c.region }),
    };
}

/// Caller frees the URL with gpa.
pub fn signedUrl(self: S3, gpa: Allocator, method: Method, key: Bytes, seconds: u32) ![]u8 {
    if (method != .GET and method != .PUT and method != .HEAD) return error.InvalidMethod;
    if (seconds == 0 or seconds > 604800) return error.InvalidExpiry;
    try storage.validateKey(key);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try self.target(a, key);
    const token = if (self.cfg.session_token) |v| try fmt(a, "&X-Amz-Security-Token={s}", .{try encode(a, v, false)}) else "";
    const query = try fmt(a, "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential={s}%2F{s}&X-Amz-Date={s}&X-Amz-Expires={d}{s}&X-Amz-SignedHeaders=host", .{ self.cfg.access_key, try encode(a, t.scope, false), t.date, seconds, token });
    const sig = try t.signature(a, self.cfg, method, query, try fmt(a, "host:{s}", .{t.host}), "host", "UNSIGNED-PAYLOAD");
    return fmt(gpa, "{s}{s}{s}?{s}&X-Amz-Signature={s}", .{ t.scheme, t.host, t.path, query, sig });
}

pub fn disk(self: *S3) storage.Disk {
    return .init(self);
}

const Request = struct {
    method: Method,
    key: Bytes,
    query: Bytes = "",
    body: []u8 = &.{},
    copy_from: ?Bytes = null,
    out: ?*Io.Writer = null,
    options: storage.Options = .{},
};

const Reply = struct {
    size: ?u64 = null,
    etag: ?Bytes = null,
    body: Bytes = "",
};

fn alarm(io: Io, ms: u32) Io.Cancelable!void {
    return io.sleep(.fromMilliseconds(ms), .awake);
}

// Join both tasks before returning so neither task can retain a stream or a slice of caller memory.
fn request(self: S3, a: Allocator, r: Request) !Reply {
    const Result = union(enum) { response: anyerror!Reply, timeout: Io.Cancelable!void };
    var buf: [2]Result = undefined;
    const io = self.client.io;
    var race = Io.Select(Result).init(io, &buf);
    defer race.cancelDiscard();
    try race.concurrent(.timeout, alarm, .{ io, self.cfg.timeout_ms });
    try race.concurrent(.response, send, .{ self, a, r });
    switch (try race.await()) {
        .response => |v| return v,
        .timeout => |v| {
            try v;
            return error.Timeout;
        },
    }
}

fn send(self: S3, a: Allocator, r: Request) anyerror!Reply {
    var scratch = std.heap.ArenaAllocator.init(self.client.allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const t = try self.target(tmp, r.key);
    const url = try fmt(tmp, "{s}{s}{s}{s}{s}", .{ t.scheme, t.host, t.path, if (r.query.len == 0) @as(Bytes, "") else "?", r.query });
    const uri = try std.Uri.parse(url);
    const hash = digest(r.body);
    var headers: [4]std.http.Header = undefined;
    headers[0] = .{ .name = "x-amz-content-sha256", .value = &hash };
    var count: usize = 1;
    if (r.copy_from) |source| {
        headers[count] = .{ .name = "x-amz-copy-source", .value = try fmt(tmp, "/{s}/{s}", .{ self.cfg.bucket, try encode(tmp, source, true) }) };
        count += 1;
    }
    headers[count] = .{ .name = "x-amz-date", .value = t.date };
    count += 1;
    if (self.cfg.session_token) |token| {
        headers[count] = .{ .name = "x-amz-security-token", .value = token };
        count += 1;
    }
    var canonical = try fmt(tmp, "host:{s}", .{t.host});
    var names: Bytes = "host";
    for (headers[0..count]) |h| {
        canonical = try fmt(tmp, "{s}\n{s}:{s}", .{ canonical, h.name, h.value });
        names = try fmt(tmp, "{s};{s}", .{ names, h.name });
    }
    const sig = try t.signature(tmp, self.cfg, r.method, r.query, canonical, names, &hash);
    const auth = try fmt(tmp, "AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={s}", .{ self.cfg.access_key, t.scope, names, sig });
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        if (attempt > 0) {
            var jitter: [1]u8 = undefined;
            self.client.io.random(&jitter);
            try self.client.io.sleep(.fromMilliseconds((@as(u32, 10) + (jitter[0] % 10)) << @intCast(attempt - 1)), .awake);
        }
        var req = try self.client.request(r.method, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{ .host = .{ .override = t.host }, .authorization = .{ .override = auth }, .accept_encoding = .omit },
            .extra_headers = headers[0..count],
        });
        defer req.deinit();
        errdefer if (req.connection) |conn| {
            conn.closing = true;
        };
        var resp = exchange(&req, r) catch |err| {
            // Completing an upload may have succeeded. Starting one twice only leaves an empty upload.
            const replay = r.method != .POST or r.body.len == 0;
            if (attempt >= self.cfg.retries or !replay or !disconnected(req.connection.?, err)) return err;
            try self.closeIdle(req.connection.?);
            req.connection.?.closing = true;
            continue;
        };
        switch (@backingInt(resp.head.status)) {
            200, 204 => {},
            404 => return error.FileNotFound,
            401, 403 => return error.AccessDenied,
            429, 500, 502, 503, 504 => {
                // Never replay a POST or retry after writing to the destination.
                if (attempt >= self.cfg.retries or r.method == .POST) return error.S3Unavailable;
                req.connection.?.closing = true;
                continue;
            },
            else => return error.S3Rejected,
        }
        var reply = Reply{ .size = resp.head.content_length };
        if (resp.head.status == .no_content) {
            // A persistent 204 can omit Content-Length. Never wait for EOF.
            req.response_content_length = 0;
            if (r.method != .DELETE) return error.InvalidResponse;
            return reply;
        }
        if (r.method == .HEAD) return reply;
        var it = resp.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "etag")) {
                if (h.value.len > 256 or reply.etag != null) return error.InvalidResponse;
                reply.etag = try a.dupe(u8, h.value);
            }
        }
        var buf: [8192]u8 = undefined;
        const reader = resp.reader(&buf);
        if (r.out) |out| {
            const size = try storage.transfer(self.client.io, reader, out, r.options);
            if (reply.size) |expected| if (expected != size) return error.IncompleteResponse;
            reply.size = size;
        } else {
            reply.body = try reader.allocRemaining(a, .limited(self.cfg.max_response_bytes));
        }
        return reply;
    }
}

fn exchange(req: *HttpClient.Request, r: Request) !HttpClient.Response {
    if (r.method.requestHasBody()) try req.sendBodyComplete(r.body) else try req.sendBodiless();
    return req.receiveHead(&.{});
}

fn disconnected(conn: *const HttpClient.Connection, err: anyerror) bool {
    return switch (err) {
        error.HttpConnectionClosing, error.HttpRequestTruncated => true,
        // The client reports a canceled read or write the same way.
        error.ReadFailed, error.WriteFailed => !canceled(conn.stream_reader.err) and !canceled(conn.stream_writer.err),
        else => false,
    };
}

fn canceled(err: anytype) bool {
    return (err orelse return false) == error.Canceled;
}

/// A server that closed one idle connection has probably closed the others too.
fn closeIdle(self: S3, conn: *HttpClient.Connection) !void {
    const pool = &self.client.connection_pool;
    while (try pool.findConnection(self.client.io, .{ .host = conn.host(), .port = conn.port, .protocol = conn.protocol })) |idle| {
        idle.closing = true;
        pool.release(idle, self.client.io);
    }
}

pub fn metadata(self: S3, key: Bytes) !storage.Metadata {
    var arena = std.heap.ArenaAllocator.init(self.client.allocator);
    defer arena.deinit();
    const reply = try self.request(arena.allocator(), .{ .method = .HEAD, .key = key });
    return .{ .size = reply.size orelse return error.InvalidResponse };
}

pub fn readObject(self: S3, key: Bytes, out: *Io.Writer, opt: storage.Options) !u64 {
    var arena = std.heap.ArenaAllocator.init(self.client.allocator);
    defer arena.deinit();
    return (try self.request(arena.allocator(), .{ .method = .GET, .key = key, .out = out, .options = opt })).size.?;
}

pub fn deleteObject(self: S3, key: Bytes) !void {
    var arena = std.heap.ArenaAllocator.init(self.client.allocator);
    defer arena.deinit();
    _ = try self.request(arena.allocator(), .{ .method = .DELETE, .key = key });
}

fn checkResult(body: Bytes, comptime name: Bytes) !void {
    if (std.mem.find(u8, body, "<Error") != null) return error.S3Rejected;
    if (std.mem.find(u8, body, "<" ++ name) == null or std.mem.find(u8, body, "</" ++ name ++ ">") == null) return error.InvalidResponse;
}

pub fn copyObject(self: S3, from: Bytes, to: Bytes) !void {
    var arena = std.heap.ArenaAllocator.init(self.client.allocator);
    defer arena.deinit();
    const reply = try self.request(arena.allocator(), .{ .method = .PUT, .key = to, .copy_from = from });
    try checkResult(reply.body, "CopyObjectResult");
}

fn abortUpload(self: S3, key: Bytes, query: Bytes) void {
    const io = self.client.io;
    const old = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old);
    var arena = std.heap.ArenaAllocator.init(self.client.allocator);
    defer arena.deinit();
    _ = self.request(arena.allocator(), .{ .method = .DELETE, .key = key, .query = query }) catch return;
}

fn startUpload(self: S3, a: Allocator, key: Bytes) !Bytes {
    const xml = (try self.request(a, .{ .method = .POST, .key = key, .query = "uploads=" })).body;
    try checkResult(xml, "InitiateMultipartUploadResult");
    const id = try decode(a, element(xml, "UploadId") orelse return error.InvalidResponse, 8192);
    if (id.len == 0) return error.InvalidResponse;
    return fmt(a, "uploadId={s}", .{try encode(a, id, false)});
}

fn sendPart(self: S3, key: Bytes, query: Bytes, body: []u8, num: usize, parts: *std.ArrayList(u8)) !void {
    const gpa = self.client.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const q = try fmt(a, "partNumber={d}&{s}", .{ num, query });
    const reply = try self.request(a, .{ .method = .PUT, .key = key, .query = q, .body = body });
    const etag = reply.etag orelse return error.InvalidResponse;
    if (etag.len == 0) return error.InvalidResponse;
    try parts.print(gpa, "<Part><PartNumber>{d}</PartNumber><ETag>", .{num});
    for (etag) |ch| switch (ch) {
        '&' => try parts.appendSlice(gpa, "&amp;"),
        '<' => try parts.appendSlice(gpa, "&lt;"),
        '>' => try parts.appendSlice(gpa, "&gt;"),
        else => try parts.append(gpa, ch),
    };
    try parts.appendSlice(gpa, "</ETag></Part>");
}

pub fn writeObject(self: S3, key: Bytes, input: *Io.Reader, opt: storage.Options) !u64 {
    const gpa = self.client.allocator;
    const io = self.client.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var parts: std.ArrayList(u8) = .empty;
    defer parts.deinit(gpa);
    var upload: ?Bytes = null;
    errdefer if (upload) |q| self.abortUpload(key, q);
    var total: u64 = 0;
    var number: usize = 1;
    const part = self.cfg.part_bytes;
    while (true) {
        var eof = false;
        while (buf.items.len <= part) {
            try io.checkCancel();
            const room = opt.max_bytes - total;
            const want: usize = @intCast(@min(opt.chunk_bytes, room +| 1, part + 1 - buf.items.len));
            const offset = buf.items.len;
            try buf.resize(gpa, offset + want);
            const n = try input.readSliceShort(buf.items[offset..]);
            if (n > room) return error.TooLarge;
            buf.items.len = offset + n;
            total += n;
            if (n > 0) if (opt.progress) |p| try p.report(p.ptr, total);
            if (n < want) {
                eof = true;
                break;
            }
        }
        if (upload == null) {
            if (eof) {
                _ = try self.request(a, .{ .method = .PUT, .key = key, .body = buf.items });
                return total;
            }
            upload = try self.startUpload(a, key);
            try parts.appendSlice(gpa, "<CompleteMultipartUpload>");
        }
        if (number == 10000 and !eof) return error.TooManyParts;
        try self.sendPart(key, upload.?, buf.items[0..@min(part, buf.items.len)], number, &parts);
        if (eof) break;
        buf.items[0] = buf.items[part];
        buf.items.len = 1;
        number += 1;
    }
    try parts.appendSlice(gpa, "</CompleteMultipartUpload>");
    const result = try self.request(a, .{ .method = .POST, .key = key, .query = upload.?, .body = parts.items });
    try checkResult(result.body, "CompleteMultipartUploadResult");
    return total;
}

// Only the scalar elements used by S3 are accepted. Never expand a DTD.
fn element(xml: Bytes, comptime name: Bytes) ?Bytes {
    const start = (std.mem.find(u8, xml, "<" ++ name ++ ">") orelse return null) + name.len + 2;
    const end = std.mem.find(u8, xml[start..], "</" ++ name ++ ">") orelse return null;
    return xml[start..][0..end];
}

fn decode(a: Allocator, value: Bytes, max: usize) !Bytes {
    if (value.len > max * 10 or std.mem.findScalar(u8, value, '<') != null) return error.InvalidResponse;
    const out = try a.alloc(u8, value.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < value.len) {
        if (value[i] != '&') {
            out[n] = value[i];
            i += 1;
            n += 1;
            continue;
        }
        i += 1;
        const len = std.mem.findScalar(u8, value[i..], ';') orelse return error.InvalidResponse;
        const entity = value[i..][0..len];
        i += len + 1;
        if (std.mem.startsWith(u8, entity, "#")) {
            const hex = std.mem.startsWith(u8, entity, "#x");
            const cp = std.fmt.parseInt(u21, entity[if (hex) @as(usize, 2) else 1..], if (hex) 16 else 10) catch return error.InvalidResponse;
            if (cp == 0 or cp > 0x10ffff) return error.InvalidResponse;
            n += std.unicode.utf8Encode(cp, out[n..]) catch return error.InvalidResponse;
        } else {
            out[n] = if (std.mem.eql(u8, entity, "amp")) '&' else if (std.mem.eql(u8, entity, "quot")) '"' else if (std.mem.eql(u8, entity, "apos")) '\'' else if (std.mem.eql(u8, entity, "lt")) '<' else if (std.mem.eql(u8, entity, "gt")) '>' else return error.InvalidResponse;
            n += 1;
        }
    }
    if (n > max or !std.unicode.utf8ValidateSlice(out[0..n])) return error.InvalidResponse;
    return out[0..n];
}

pub const Object = struct { key: Bytes, size: u64 };
pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Object,
    next: ?Bytes,

    pub fn deinit(page: *Page) void {
        page.arena.deinit();
        page.* = undefined;
    }
};

/// Page owns the object keys and next token. Prefix and continuation are borrowed for this call.
pub fn list(self: S3, gpa: Allocator, prefix: Bytes, continuation: ?Bytes, limit: u16) !Page {
    if (limit == 0 or limit > 1000 or prefix.len > 1024 or !std.unicode.utf8ValidateSlice(prefix)) return error.InvalidList;
    if (continuation) |v| if (v.len == 0 or v.len > 8192) return error.InvalidList;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const cursor = if (continuation) |v| try fmt(a, "continuation-token={s}&", .{try encode(a, v, false)}) else "";
    const query = try fmt(a, "{s}list-type=2&max-keys={d}&prefix={s}", .{ cursor, limit, try encode(a, prefix, false) });
    const xml = (try self.request(a, .{ .method = .GET, .key = "", .query = query })).body;
    try checkResult(xml, "ListBucketResult");
    const truncated = element(xml, "IsTruncated") orelse return error.InvalidResponse;
    const more = std.mem.eql(u8, truncated, "true");
    if (!more and !std.mem.eql(u8, truncated, "false")) return error.InvalidResponse;
    const next = if (more) try decode(a, element(xml, "NextContinuationToken") orelse return error.InvalidResponse, 8192) else null;
    if (next) |token| if (token.len == 0 or std.mem.eql(u8, token, continuation orelse "")) return error.InvalidResponse;
    const items = try a.alloc(Object, limit);
    var count: usize = 0;
    var parts = std.mem.splitSequence(u8, xml, "<Contents>");
    _ = parts.first();
    while (parts.next()) |part| {
        if (count >= limit) return error.InvalidResponse;
        const row = part[0 .. std.mem.find(u8, part, "</Contents>") orelse return error.InvalidResponse];
        const key = try decode(a, element(row, "Key") orelse return error.InvalidResponse, 1024);
        if (!std.mem.startsWith(u8, key, prefix)) return error.InvalidResponse;
        const size = std.fmt.parseInt(u64, element(row, "Size") orelse return error.InvalidResponse, 10) catch return error.InvalidResponse;
        items[count] = .{ .key = key, .size = size };
        count += 1;
    }
    return .{ .arena = arena, .items = items[0..count], .next = next };
}
