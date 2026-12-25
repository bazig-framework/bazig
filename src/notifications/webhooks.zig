const std = @import("std");
const HttpClient = @import("bazig_services").HttpClient;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const root = @import("root.zig");
const Webhooks = @This();
const HostName = Io.net.HostName;

client: *HttpClient,
/// At least 32 bytes.
secret: Bytes,
timeout_ms: u32 = 10_000,
max_body_bytes: usize = 65536,
/// Permit plain http and loopback, private, link-local and `localhost` targets. Off by default
/// so user-supplied endpoints cannot reach internal services.
allow_private: bool = false,

pub fn channel(w: *Webhooks) root.Channel {
    return .of("webhook", Webhooks, w);
}

/// Errors: `TemporaryFailure` (408, 429, 5xx, retry), `PermanentFailure` (other non-2xx,
/// including redirects), `ForbiddenWebhook`, `Timeout` and connection errors.
pub fn send(w: *Webhooks, gpa: Allocator, io: Io, d: *const root.Delivery) !void {
    if (w.secret.len < 32 or w.timeout_ms == 0) return error.InvalidConfig;
    const url = d.recipient.webhook orelse return;
    const uri = std.Uri.parse(url) catch return error.ForbiddenWebhook;
    try w.permit(uri);
    const stamp = Io.Clock.real.now(io).toSeconds();
    // `id` is hex and `kind` a queue job ID, so neither needs JSON escaping.
    const body = try std.fmt.allocPrint(gpa, "{{\"id\":\"{s}\",\"type\":\"{s}\",\"created\":{d},\"data\":{s}}}", .{ d.id, d.kind, stamp, d.data });
    defer gpa.free(body);
    if (body.len > w.max_body_bytes) return error.PayloadTooLarge;
    var stamp_buf: [24]u8 = undefined;
    const stamp_text = std.fmt.bufPrint(&stamp_buf, "{d}", .{stamp}) catch unreachable;
    var mac: [HmacSha256.mac_length]u8 = undefined;
    var hmac = HmacSha256.init(w.secret);
    for ([_]Bytes{ d.id, ".", stamp_text, ".", body }) |part| hmac.update(part);
    hmac.final(&mac);
    var signature: [67]u8 = undefined;
    _ = std.fmt.bufPrint(&signature, "v1={s}", .{std.fmt.bytesToHex(mac, .lower)}) catch unreachable;
    const headers = [_]std.http.Header{
        .{ .name = "bazig-webhook-id", .value = d.id },
        .{ .name = "bazig-webhook-timestamp", .value = stamp_text },
        .{ .name = "bazig-webhook-signature", .value = &signature },
    };

    const Result = union(enum) { response: anyerror!void, timeout: Io.Cancelable!void };
    var buf: [2]Result = undefined;
    var race = Io.Select(Result).init(io, &buf);
    defer race.cancelDiscard();
    try race.concurrent(.timeout, alarm, .{ io, w.timeout_ms });
    try race.concurrent(.response, post, .{ w, uri, body, &headers });
    switch (try race.await()) {
        .response => |v| return v,
        .timeout => |v| {
            try v;
            return error.Timeout;
        },
    }
}

fn alarm(io: Io, ms: u32) Io.Cancelable!void {
    return io.sleep(.fromMilliseconds(ms), .awake);
}

fn post(w: *Webhooks, uri: std.Uri, body: []u8, headers: []const std.http.Header) anyerror!void {
    const conn = try w.connect(uri);
    var req = w.client.request(.POST, uri, .{
        .connection = conn,
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{ .content_type = .{ .override = "application/json" }, .accept_encoding = .omit },
        .extra_headers = headers,
    }) catch |err| {
        conn.closing = true;
        w.client.connection_pool.release(conn, w.client.io);
        return err;
    };
    defer req.deinit();
    try req.sendBodyComplete(body);
    const resp = try req.receiveHead(&.{});
    const status = @backingInt(resp.head.status);
    if (status >= 200 and status < 300) return;
    if (status == 408 or status == 429 or status >= 500) return error.TemporaryFailure;
    return error.PermanentFailure;
}

/// Resolves the host once, refuses it when any address is private and connects to the first
/// address, with TLS and the pool keyed on the name, so a second lookup cannot change the target.
fn connect(w: *Webhooks, uri: std.Uri) !*HttpClient.Connection {
    const client = w.client;
    const io = client.io;
    const tls = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const port = uri.port orelse @as(u16, if (tls) 443 else 80);
    var name_buf: [HostName.max_len]u8 = undefined;
    const name = HostName{ .bytes = bare(uri.host.?.toRaw(&name_buf) catch return error.ForbiddenWebhook) };
    var results: [32]HostName.LookupResult = undefined;
    var queue: Io.Queue(HostName.LookupResult) = .init(&results);
    try name.lookup(io, &queue, .{ .port = port });
    var pinned: ?Io.net.IpAddress = null;
    while (queue.getOne(io)) |result| switch (result) {
        .address => |a| {
            if (!w.allow_private and private(a)) return error.ForbiddenWebhook;
            pinned = pinned orelse a;
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => |e| return e,
        error.Closed => {},
    }
    var literal_buf: [64]u8 = undefined;
    const literal = switch (pinned orelse return error.UnknownHostName) {
        .ip4 => |a| std.fmt.bufPrint(&literal_buf, "{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }),
        .ip6 => |a| std.fmt.bufPrint(&literal_buf, "{f}", .{Io.net.Ip6Address.Unresolved{ .bytes = a.bytes, .interface_name = null }}),
    } catch unreachable;
    if (tls) try loadRoots(client);
    return client.connectTcpOptions(.{
        .host = .{ .bytes = literal },
        .port = port,
        .protocol = if (tls) .tls else .plain,
        .proxied_host = name,
    });
}

/// `connectTcpOptions` handshakes before `request` would load the root certificates, so load
/// them first, as `request` does.
fn loadRoots(client: *HttpClient) !void {
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = Io.Clock.real.now(io);
    bundle.rescan(client.allocator, io, now) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return error.CertificateBundleLoadFailure,
    };
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    client.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
}

fn bare(host: Bytes) Bytes {
    return if (host.len > 1 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
}

/// Refuses bad schemes and credentials before any work, and `localhost` and numeric hosts such as
/// `2130706433` or `127.1` that resolvers may read as addresses.
fn permit(w: *const Webhooks, uri: std.Uri) !void {
    const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!https and !(w.allow_private and std.ascii.eqlIgnoreCase(uri.scheme, "http"))) return error.ForbiddenWebhook;
    if (uri.user != null or uri.password != null) return error.ForbiddenWebhook;
    const component = uri.host orelse return error.ForbiddenWebhook;
    const host = bare(switch (component) {
        inline else => |h| h,
    });
    if (host.len == 0) return error.ForbiddenWebhook;
    if (w.allow_private) return;
    if (Io.net.IpAddress.parse(host, 0)) |_| return else |_| {}
    const name = std.mem.trimEnd(u8, host, ".");
    if (std.ascii.eqlIgnoreCase(name, "localhost") or std.ascii.endsWithIgnoreCase(name, ".localhost")) return error.ForbiddenWebhook;
    const last = name[if (std.mem.findScalarLast(u8, name, '.')) |i| i + 1 else 0..];
    const hex = std.ascii.startsWithIgnoreCase(last, "0x");
    for (last[if (hex) 2 else 0..]) |c| {
        if (!(if (hex) std.ascii.isHex(c) else std.ascii.isDigit(c))) return;
    }
    return error.ForbiddenWebhook;
}

fn private(ip: Io.net.IpAddress) bool {
    switch (ip) {
        .ip4 => |a| return private4(a.bytes),
        .ip6 => |a| {
            const b = a.bytes;
            if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff) return private4(b[12..16].*);
            if (std.mem.allEqual(u8, b[0..15], 0)) return true; // :: and ::1
            return b[0] & 0xfe == 0xfc or (b[0] == 0xfe and b[1] & 0xc0 == 0x80) or b[0] == 0xff;
        },
    }
}

fn private4(b: [4]u8) bool {
    return b[0] == 0 or b[0] == 10 or b[0] == 127 or b[0] >= 224 or
        (b[0] == 100 and b[1] & 0xc0 == 64) or (b[0] == 169 and b[1] == 254) or
        (b[0] == 172 and b[1] & 0xf0 == 16) or (b[0] == 192 and b[1] == 168);
}
