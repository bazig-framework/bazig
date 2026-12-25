//! Heap-allocating `Transport` guarantees that internal reader/writer and `TlsClient` pointers
//! remain valid when a driver's `Connection` handle is moved into a `Pool`.
const std = @import("std");
const Io = std.Io;
const TlsClient = @import("bazig_services").TlsClient;
const Certificate = std.crypto.Certificate;

pub const SslMode = enum {
    disable,
    require,
    verify_full,
};

pub const Transport = struct {
    stream: Io.net.Stream,
    raw_in: []u8,
    raw_out: []u8,
    stream_reader: Io.net.Stream.Reader,
    stream_writer: Io.net.Stream.Writer,
    tls_in: ?[]u8 = null,
    tls_out: ?[]u8 = null,
    ca_bundle: ?Certificate.Bundle = null,
    ca_lock: Io.RwLock = .init,
    tls_client: ?TlsClient = null,

    pub fn connect(gpa: std.mem.Allocator, io: Io, host: []const u8, port: u16, timeout_ms: u32, allow_tls: bool) !*Transport {
        // Zig 0.17.1's Threaded backend panics when ConnectOptions.timeout != .none on both Windows and POSIX.
        _ = timeout_ms;
        const timeout: Io.Timeout = .none;
        const stream = if (Io.net.IpAddress.parse(host, port)) |ip|
            try ip.connect(io, .{ .mode = .stream, .protocol = .tcp, .timeout = timeout })
        else |_| blk: {
            try Io.net.HostName.validate(host);
            const hn: Io.net.HostName = .{ .bytes = host };
            break :blk try hn.connect(io, port, .{ .mode = .stream, .protocol = .tcp, .timeout = timeout });
        };
        errdefer stream.close(io);
        disableNagle(stream);

        const buf_len: usize = if (allow_tls) TlsClient.min_buffer_len else 8192;
        const raw_in = try gpa.alloc(u8, buf_len);
        errdefer gpa.free(raw_in);
        const raw_out = try gpa.alloc(u8, buf_len);
        errdefer gpa.free(raw_out);
        const t = try gpa.create(Transport);
        t.* = .{
            .stream = stream,
            .raw_in = raw_in,
            .raw_out = raw_out,
            .stream_reader = stream.reader(io, raw_in),
            .stream_writer = stream.writer(io, raw_out),
        };
        return t;
    }

    pub fn upgradeTls(t: *Transport, gpa: std.mem.Allocator, io: Io, host: []const u8, mode: SslMode) !void {
        if (mode == .disable) return;
        try t.stream_writer.interface.flush();
        const tls_in = try gpa.alloc(u8, TlsClient.min_buffer_len);
        errdefer gpa.free(tls_in);
        const tls_out = try gpa.alloc(u8, TlsClient.min_buffer_len);
        errdefer gpa.free(tls_out);

        const now = Io.Clock.real.now(io);
        if (mode == .verify_full) {
            var bundle: Certificate.Bundle = .empty;
            errdefer bundle.deinit(gpa);
            try bundle.rescan(gpa, io, now);
            t.ca_bundle = bundle;
        }
        errdefer if (t.ca_bundle) |*b| {
            b.deinit(gpa);
            t.ca_bundle = null;
        };

        var entropy: [TlsClient.Options.entropy_len]u8 = undefined;
        io.random(&entropy);
        const client = try TlsClient.init(&t.stream_reader.interface, &t.stream_writer.interface, .{
            .host = if (mode == .verify_full) .{ .explicit = host } else .no_verification,
            .ca = if (mode == .verify_full) .{ .bundle = .{
                .gpa = gpa,
                .io = io,
                .lock = &t.ca_lock,
                .bundle = &t.ca_bundle.?,
            } } else .no_verification,
            .read_buffer = tls_in,
            .write_buffer = tls_out,
            .entropy = &entropy,
            .realtime_now = now,
            .allow_truncation_attacks = true,
        });
        t.tls_in = tls_in;
        t.tls_out = tls_out;
        t.tls_client = client;
    }

    pub fn reader(t: *Transport) *Io.Reader {
        return if (t.tls_client) |*c| &c.reader else &t.stream_reader.interface;
    }

    pub fn writer(t: *Transport) *Io.Writer {
        return if (t.tls_client) |*c| &c.writer else &t.stream_writer.interface;
    }

    pub fn flush(t: *Transport) !void {
        if (t.tls_client) |*c| {
            try c.writer.flush();
            try t.stream_writer.interface.flush();
        } else {
            try t.stream_writer.interface.flush();
        }
    }

    pub fn close(t: *Transport, gpa: std.mem.Allocator, io: Io) void {
        t.stream.close(io);
        if (t.ca_bundle) |*b| b.deinit(gpa);
        if (t.tls_in) |b| gpa.free(b);
        if (t.tls_out) |b| gpa.free(b);
        gpa.free(t.raw_in);
        gpa.free(t.raw_out);
        gpa.destroy(t);
    }

    fn disableNagle(stream: Io.net.Stream) void {
        if (@import("builtin").os.tag == .windows) return;
        const on: c_int = 1;
        std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&on)) catch {};
    }
};

pub fn isLoopbackHost(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    const bare = if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    const ip = Io.net.IpAddress.parse(bare, 0) catch return false;
    return switch (ip) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| (std.mem.allEqual(u8, a.bytes[0..15], 0) and a.bytes[15] == 1) or
            (std.mem.allEqual(u8, a.bytes[0..10], 0) and a.bytes[10] == 0xff and a.bytes[11] == 0xff and a.bytes[12] == 127),
    };
}

/// Report whether a driver may send the password in a form an attacker on the path could
/// read or replace: only to a loopback host, over TLS that verifies the server, or when the
/// configuration opts in with `allow_insecure_auth`.
pub fn mayRevealPassword(host: []const u8, mode: SslMode, allow_insecure_auth: bool) bool {
    return allow_insecure_auth or mode == .verify_full or isLoopbackHost(host);
}
