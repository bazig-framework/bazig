const std = @import("std");
const b = @import("bazig");
const t = std.testing;
const io = t.io;
const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };

test "TLS config validation rejects unavailable builds and invalid paths" {
    const cfg: b.Config = .{ .tls = .{ .cert_file = "cert.pem", .key_file = "key.pem" } };
    if (!b.tls_enabled) {
        try t.expectError(error.TlsUnavailable, cfg.validate());
        return;
    }
    try cfg.validate();
    try t.expectError(error.InvalidTlsConfig, (b.Config{ .tls = .{ .cert_file = "", .key_file = "k" } }).validate());
    try t.expectError(error.InvalidTlsConfig, (b.Config{ .tls = .{ .cert_file = "c", .key_file = "" } }).validate());
    try t.expectError(error.InvalidTlsConfig, (b.Config{ .tls = .{ .cert_file = "c\x00x", .key_file = "k" } }).validate());
}

const SslCtx = opaque {};
const Ssl = opaque {};
const SslMethod = opaque {};
const Bio = opaque {};
const BioMethod = opaque {};
const X509 = opaque {};
const X509Name = opaque {};
const EvpPkey = opaque {};
const EvpMd = opaque {};
const Asn1Integer = opaque {};
const Asn1Time = opaque {};

const openssl = if (b.tls_enabled) struct {
    extern "c" fn TLS_client_method() ?*const SslMethod;
    extern "c" fn SSL_CTX_new(meth: ?*const SslMethod) ?*SslCtx;
    extern "c" fn SSL_CTX_free(ctx: *SslCtx) void;
    extern "c" fn SSL_CTX_set_alpn_protos(ctx: *SslCtx, protos: [*]const u8, protos_len: c_uint) c_int;
    extern "c" fn SSL_new(ctx: *SslCtx) ?*Ssl;
    extern "c" fn SSL_free(ssl: *Ssl) void;
    extern "c" fn SSL_set_bio(ssl: *Ssl, rbio: *Bio, wbio: *Bio) void;
    extern "c" fn SSL_connect(ssl: *Ssl) c_int;
    extern "c" fn SSL_read(ssl: *Ssl, buf: [*]u8, num: c_int) c_int;
    extern "c" fn SSL_write(ssl: *Ssl, buf: [*]const u8, num: c_int) c_int;
    extern "c" fn SSL_get_error(ssl: *const Ssl, ret: c_int) c_int;
    extern "c" fn SSL_get0_alpn_selected(ssl: *const Ssl, data: *?[*]const u8, len: *c_uint) void;
    extern "c" fn SSL_get1_peer_certificate(ssl: *const Ssl) ?*X509;
    extern "c" fn X509_new() ?*X509;
    extern "c" fn X509_set_version(x: *X509, version: c_long) c_int;
    extern "c" fn X509_get_serialNumber(x: *X509) ?*Asn1Integer;
    extern "c" fn ASN1_INTEGER_set(a: *Asn1Integer, v: c_long) c_int;
    extern "c" fn X509_getm_notBefore(x: *X509) ?*Asn1Time;
    extern "c" fn X509_getm_notAfter(x: *X509) ?*Asn1Time;
    extern "c" fn X509_gmtime_adj(s: *Asn1Time, adj: c_long) ?*Asn1Time;
    extern "c" fn X509_get_subject_name(cert: *const X509) ?*X509Name;
    extern "c" fn X509_NAME_add_entry_by_txt(name: *X509Name, field: [*:0]const u8, tpe: c_int, bytes: [*]const u8, len: c_int, loc: c_int, set: c_int) c_int;
    extern "c" fn X509_set_issuer_name(x: *X509, name: *const X509Name) c_int;
    extern "c" fn X509_set_pubkey(x: *X509, pkey: *EvpPkey) c_int;
    extern "c" fn X509_sign(x: *X509, pkey: *EvpPkey, md: ?*const EvpMd) c_int;
    extern "c" fn X509_NAME_oneline(name: *const X509Name, buf: [*]u8, size: c_int) ?[*:0]u8;
    extern "c" fn X509_free(cert: *X509) void;
    extern "c" fn EVP_PKEY_Q_keygen(libctx: ?*anyopaque, propq: ?[*:0]const u8, type_name: [*:0]const u8, ...) ?*EvpPkey;
    extern "c" fn EVP_PKEY_free(pkey: *EvpPkey) void;
    extern "c" fn EVP_sha256() ?*const EvpMd;
    extern "c" fn PEM_write_bio_X509(bp: *Bio, x: *const X509) c_int;
    extern "c" fn PEM_write_bio_PrivateKey(bp: *Bio, x: *const EvpPkey, enc: ?*const anyopaque, kstr: ?[*]const u8, klen: c_int, cb: ?*const anyopaque, u: ?*anyopaque) c_int;
    extern "c" fn SSL_shutdown(ssl: *Ssl) c_int;
    extern "c" fn BIO_s_mem() ?*const BioMethod;
    extern "c" fn BIO_new(tpe: ?*const BioMethod) ?*Bio;
    extern "c" fn BIO_free(bio: *Bio) c_int;
    extern "c" fn BIO_read(bio: *Bio, data: [*]u8, dlen: c_int) c_int;
    extern "c" fn BIO_write(bio: *Bio, data: [*]const u8, dlen: c_int) c_int;
    extern "c" fn BIO_ctrl_pending(bio: *Bio) usize;
} else struct {};

const EphemeralPem = struct {
    cert: []u8,
    key: []u8,

    fn deinit(self: EphemeralPem, gpa: std.mem.Allocator) void {
        gpa.free(self.cert);
        gpa.free(self.key);
    }
};

fn readBioAll(bio: *Bio, gpa: std.mem.Allocator) ![]u8 {
    const len = openssl.BIO_ctrl_pending(bio);
    const buf = try gpa.alloc(u8, len);
    errdefer gpa.free(buf);
    const rc = openssl.BIO_read(bio, buf.ptr, @intCast(len));
    if (rc != @as(c_int, @intCast(len))) return error.TlsFixtureFailed;
    return buf;
}

// Generate throwaway ECDSA P-256 test certs at runtime so no private keys live in Git.
fn generateSelfSigned(gpa: std.mem.Allocator, cn: []const u8, serial: c_long) !EphemeralPem {
    const pkey = openssl.EVP_PKEY_Q_keygen(null, null, "EC", @as([*:0]const u8, "P-256")) orelse return error.TlsFixtureFailed;
    defer openssl.EVP_PKEY_free(pkey);
    const cert = openssl.X509_new() orelse return error.TlsFixtureFailed;
    defer openssl.X509_free(cert);
    if (openssl.X509_set_version(cert, 2) != 1) return error.TlsFixtureFailed;
    const sn = openssl.X509_get_serialNumber(cert) orelse return error.TlsFixtureFailed;
    if (openssl.ASN1_INTEGER_set(sn, serial) != 1) return error.TlsFixtureFailed;
    const nb = openssl.X509_getm_notBefore(cert) orelse return error.TlsFixtureFailed;
    const na = openssl.X509_getm_notAfter(cert) orelse return error.TlsFixtureFailed;
    if (openssl.X509_gmtime_adj(nb, -60) == null) return error.TlsFixtureFailed;
    if (openssl.X509_gmtime_adj(na, 3600) == null) return error.TlsFixtureFailed;
    const name = openssl.X509_get_subject_name(cert) orelse return error.TlsFixtureFailed;
    if (openssl.X509_NAME_add_entry_by_txt(name, "CN", 0x1001, cn.ptr, @intCast(cn.len), -1, 0) != 1)
        return error.TlsFixtureFailed;
    if (openssl.X509_set_issuer_name(cert, name) != 1) return error.TlsFixtureFailed;
    if (openssl.X509_set_pubkey(cert, pkey) != 1) return error.TlsFixtureFailed;
    if (openssl.X509_sign(cert, pkey, openssl.EVP_sha256()) == 0) return error.TlsFixtureFailed;

    const cbio = openssl.BIO_new(openssl.BIO_s_mem()) orelse return error.TlsFixtureFailed;
    defer _ = openssl.BIO_free(cbio);
    if (openssl.PEM_write_bio_X509(cbio, cert) != 1) return error.TlsFixtureFailed;
    const cert_pem = try readBioAll(cbio, gpa);
    errdefer gpa.free(cert_pem);

    const kbio = openssl.BIO_new(openssl.BIO_s_mem()) orelse return error.TlsFixtureFailed;
    defer _ = openssl.BIO_free(kbio);
    if (openssl.PEM_write_bio_PrivateKey(kbio, pkey, null, null, 0, null, null) != 1) return error.TlsFixtureFailed;
    const key_pem = try readBioAll(kbio, gpa);
    return .{ .cert = cert_pem, .key = key_pem };
}

const TlsClient = struct {
    ctx: *SslCtx,
    ssl: *Ssl,
    rbio: *Bio,
    wbio: *Bio,
    stream: std.Io.net.Stream,
    chunk_size: usize = 0,

    fn connect(addr: std.Io.net.IpAddress, chunk_size: usize) !TlsClient {
        const ctx = openssl.SSL_CTX_new(openssl.TLS_client_method()) orelse return error.TlsInitFailed;
        errdefer openssl.SSL_CTX_free(ctx);
        const alpn = "\x08http/1.1";
        _ = openssl.SSL_CTX_set_alpn_protos(ctx, alpn.ptr, alpn.len);
        const ssl = openssl.SSL_new(ctx) orelse return error.TlsInitFailed;
        errdefer openssl.SSL_free(ssl);
        const rbio = openssl.BIO_new(openssl.BIO_s_mem()) orelse return error.TlsInitFailed;
        const wbio = openssl.BIO_new(openssl.BIO_s_mem()) orelse return error.TlsInitFailed;
        openssl.SSL_set_bio(ssl, rbio, wbio);
        const stream = try addr.connect(io, .{ .mode = .stream });
        errdefer stream.close(io);
        var client: TlsClient = .{ .ctx = ctx, .ssl = ssl, .rbio = rbio, .wbio = wbio, .stream = stream, .chunk_size = chunk_size };
        try client.handshake();
        return client;
    }

    fn deinit(c: *TlsClient) void {
        _ = openssl.SSL_shutdown(c.ssl);
        c.flushOut() catch {};
        openssl.SSL_free(c.ssl);
        openssl.SSL_CTX_free(c.ctx);
        c.stream.close(io);
    }

    fn flushOut(c: *TlsClient) !void {
        var buf: [4096]u8 = undefined;
        var out = c.stream.writer(io, &buf);
        while (openssl.BIO_ctrl_pending(c.wbio) > 0) {
            var tmp: [4096]u8 = undefined;
            const n = openssl.BIO_read(c.wbio, &tmp, tmp.len);
            if (n <= 0) break;
            const data = tmp[0..@intCast(n)];
            if (c.chunk_size > 0) {
                var off: usize = 0;
                while (off < data.len) {
                    const take = @min(c.chunk_size, data.len - off);
                    try out.interface.writeAll(data[off..][0..take]);
                    try out.interface.flush();
                    off += take;
                }
            } else {
                try out.interface.writeAll(data);
            }
        }
        try out.interface.flush();
    }

    fn pumpIn(c: *TlsClient) !bool {
        var rbuf: [4096]u8 = undefined;
        var in = c.stream.reader(io, &rbuf);
        const avail = in.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return false,
            else => return err,
        };
        const wrote = openssl.BIO_write(c.rbio, avail.ptr, @intCast(avail.len));
        if (wrote <= 0) return error.TlsBioWriteFailed;
        in.interface.toss(@intCast(wrote));
        return true;
    }

    fn handshake(c: *TlsClient) !void {
        while (true) {
            const rc = openssl.SSL_connect(c.ssl);
            try c.flushOut();
            if (rc == 1) return;
            const err = openssl.SSL_get_error(c.ssl, rc);
            if (err == 2 or err == 3) {
                if (!try c.pumpIn()) return error.UnexpectedEof;
                continue;
            }
            return error.TlsHandshakeFailed;
        }
    }

    fn peerSubject(c: *const TlsClient, buf: *[128]u8) []const u8 {
        const cert = openssl.SSL_get1_peer_certificate(c.ssl) orelse return "";
        defer openssl.X509_free(cert);
        const name = openssl.X509_get_subject_name(cert) orelse return "";
        const ptr = openssl.X509_NAME_oneline(name, buf, buf.len) orelse return "";
        return std.mem.sliceTo(ptr, 0);
    }

    fn alpnSelected(c: *const TlsClient) []const u8 {
        var ptr: ?[*]const u8 = null;
        var len: c_uint = 0;
        openssl.SSL_get0_alpn_selected(c.ssl, &ptr, &len);
        return if (ptr) |p| p[0..len] else "";
    }

    fn writeAll(c: *TlsClient, data: []const u8) !void {
        var off: usize = 0;
        while (off < data.len) {
            const rc = openssl.SSL_write(c.ssl, data[off..].ptr, @intCast(data.len - off));
            try c.flushOut();
            if (rc > 0) {
                off += @intCast(rc);
                continue;
            }
            const err = openssl.SSL_get_error(c.ssl, rc);
            if (err == 2 or err == 3) {
                if (!try c.pumpIn()) return error.UnexpectedEof;
                continue;
            }
            return error.TlsWriteFailed;
        }
    }

    fn readInto(c: *TlsClient, buf: []u8) !struct { n: usize, clean_eof: bool } {
        while (true) {
            const rc = openssl.SSL_read(c.ssl, buf.ptr, @intCast(buf.len));
            if (rc > 0) return .{ .n = @intCast(rc), .clean_eof = false };
            const err = openssl.SSL_get_error(c.ssl, rc);
            if (err == 6) return .{ .n = 0, .clean_eof = true };
            if (err == 2 or err == 3) {
                try c.flushOut();
                if (!try c.pumpIn()) return .{ .n = 0, .clean_eof = false };
                continue;
            }
            return error.TlsReadFailed;
        }
    }

    fn readAllClose(c: *TlsClient, gpa: std.mem.Allocator, max: usize) !struct { body: []u8, clean_eof: bool } {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var buf: [4096]u8 = undefined;
        while (true) {
            const res = try c.readInto(&buf);
            if (res.n == 0) return .{ .body = try out.toOwnedSlice(gpa), .clean_eof = res.clean_eof };
            if (out.items.len + res.n > max) return error.ResponseTooLarge;
            try out.appendSlice(gpa, buf[0..res.n]);
        }
    }
};

fn writeFixtures(tmp: *std.testing.TmpDir) !struct { dir: [:0]u8, c1: []u8, k1: []u8, k2: []u8 } {
    const first = try generateSelfSigned(t.allocator, "localhost", 1);
    defer first.deinit(t.allocator);
    const second = try generateSelfSigned(t.allocator, "rotated", 2);
    defer second.deinit(t.allocator);
    try tmp.dir.writeFile(io, .{ .sub_path = "c1.pem", .data = first.cert });
    try tmp.dir.writeFile(io, .{ .sub_path = "k1.pem", .data = first.key });
    try tmp.dir.writeFile(io, .{ .sub_path = "k2.pem", .data = second.key });
    try tmp.dir.writeFile(io, .{ .sub_path = "c2.pem", .data = second.cert });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    errdefer t.allocator.free(dir);
    const c1 = try std.fs.path.join(t.allocator, &.{ dir, "c1.pem" });
    errdefer t.allocator.free(c1);
    const k1 = try std.fs.path.join(t.allocator, &.{ dir, "k1.pem" });
    errdefer t.allocator.free(k1);
    const k2 = try std.fs.path.join(t.allocator, &.{ dir, "k2.pem" });
    return .{ .dir = dir, .c1 = c1, .k1 = k1, .k2 = k2 };
}

fn hello(ctx: *b.Context) !void {
    try ctx.text("hello-tls");
}

fn echoBody(ctx: *b.Context) !void {
    try ctx.response.sendAs(.ok, ctx.body, "application/octet-stream", null);
}

fn sseRoute(ctx: *b.Context) !void {
    _ = try ctx.sse();
}

test "TLS rejects mismatched private key cleanly without leaks" {
    if (!b.tls_enabled) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const f = try writeFixtures(&tmp);
    defer {
        t.allocator.free(f.dir);
        t.allocator.free(f.c1);
        t.allocator.free(f.k1);
        t.allocator.free(f.k2);
    }
    var app = try b.Application.init(t.allocator, .{
        .address = loopback,
        .workers = 1,
        .tls = .{ .cert_file = f.c1, .key_file = f.k2 },
    });
    defer app.deinit();
    app.finalize();
    try t.expectError(error.TlsKeyMismatch, b.Server.start(&app, io));
}

test "HTTPS serves ALPN http/1.1, keep-alive, chunked, large echo, clean close_notify and blocks plaintext" {
    if (!b.tls_enabled) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const f = try writeFixtures(&tmp);
    defer {
        t.allocator.free(f.dir);
        t.allocator.free(f.c1);
        t.allocator.free(f.k1);
        t.allocator.free(f.k2);
    }
    for ([_]u32{ 0, 8 }) |conns| {
        var app = try b.Application.init(t.allocator, .{
            .address = loopback,
            .workers = 1,
            .epoll_connections = conns,
            .body_bytes = 128 * 1024,
            .header_ms = 2000,
            .request_ms = 2000,
            .tls = .{ .cert_file = f.c1, .key_file = f.k1 },
        });
        defer app.deinit();
        try app.get("/", hello);
        try app.route(.POST, "/echo", echoBody);
        try app.sse("/events", "events", .{ .max_streams = 2 }, sseRoute);
        app.finalize();
        const server = try b.Server.start(&app, io);
        defer server.deinit();

        // 1. ALPN http/1.1 + pipelined requests in one TLS record + clean close_notify
        {
            var client = try TlsClient.connect(server.address(), 0);
            defer client.deinit();
            try t.expectEqualStrings("http/1.1", client.alpnSelected());
            try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n" ++
                "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n");
            const reply = try client.readAllClose(t.allocator, 8192);
            defer t.allocator.free(reply.body);
            try t.expect(reply.clean_eof);
            try t.expect(std.mem.findPosLinear(u8, reply.body, 0, "hello-tlsHTTP/1.1 200 OK") != null);
            try t.expect(std.mem.endsWith(u8, reply.body, "\r\n\r\nhello"));
        }

        // 2. Fragmented TLS records (7-byte TCP chunks)
        {
            var client = try TlsClient.connect(server.address(), 7);
            defer client.deinit();
            try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
            const reply = try client.readAllClose(t.allocator, 4096);
            defer t.allocator.free(reply.body);
            try t.expect(reply.clean_eof);
            try t.expect(std.mem.endsWith(u8, reply.body, "hello-tls"));
        }

        // 3. Large 100 KB echo body over TLS
        {
            var client = try TlsClient.connect(server.address(), 0);
            defer client.deinit();
            const payload = try t.allocator.alloc(u8, 100 * 1024);
            defer t.allocator.free(payload);
            for (payload, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% 7);
            var req_hdr: [128]u8 = undefined;
            const hdr = try std.fmt.bufPrint(&req_hdr, "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{payload.len});
            try client.writeAll(hdr);
            try client.writeAll(payload);
            const reply = try client.readAllClose(t.allocator, 128 * 1024);
            defer t.allocator.free(reply.body);
            try t.expect(reply.clean_eof);
            const split = std.mem.findPosLinear(u8, reply.body, 0, "\r\n\r\n") orelse return error.BadHttp;
            try t.expectEqualSlices(u8, payload, reply.body[split + 4 ..]);
        }

        // 4. Plaintext client on TLS socket must NEVER receive plaintext HTTP
        {
            const raw = try server.address().connect(io, .{ .mode = .stream });
            defer raw.close(io);
            var wbuf: [128]u8 = undefined;
            var w = raw.writer(io, &wbuf);
            try w.interface.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
            try w.interface.flush();
            var rbuf: [256]u8 = undefined;
            var r = raw.reader(io, &rbuf);
            const data = r.interface.allocRemaining(t.allocator, .limited(256)) catch &.{};
            defer t.allocator.free(data);
            try t.expect(std.mem.findPosLinear(u8, data, 0, "HTTP/1.1") == null);
        }

        // 5. SSE route on TLS returns encrypted error rather than handing socket to plaintext pool
        {
            var client = try TlsClient.connect(server.address(), 0);
            defer client.deinit();
            try client.writeAll("GET /events HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
            const reply = try client.readAllClose(t.allocator, 4096);
            defer t.allocator.free(reply.body);
            try t.expect(std.mem.startsWith(u8, reply.body, "HTTP/1.1 500 "));
        }
    }
}

const huge_len = 24 * 1024 * 1024;

fn hugeText(ctx: *b.Context) !void {
    const bytes = try std.heap.page_allocator.alloc(u8, huge_len);
    defer std.heap.page_allocator.free(bytes);
    for (bytes, 0..) |*c, n| c.* = @truncate(n *% 31 +% (n >> 12));
    try ctx.text(bytes);
}

fn hugeFile(ctx: *b.Context) !void {
    const dir = try ctx.service(std.Io.Dir);
    if (!try ctx.sendFile(dir.*, "huge.bin", "application/octet-stream", "no-store")) return error.MissingFile;
}

fn hugeLater(ctx: *b.Context, _: void) !void {
    try hugeFile(ctx);
}

fn hugeDeferred(ctx: *b.Context) !void {
    try ctx.deferAfter(5, {}, hugeLater);
}

test "epoll TLS encrypts replies larger than its pending buffer and closes cleanly" {
    if (!b.tls_enabled) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const f = try writeFixtures(&tmp);
    defer {
        t.allocator.free(f.dir);
        t.allocator.free(f.c1);
        t.allocator.free(f.k1);
        t.allocator.free(f.k2);
    }
    const want = try t.allocator.alloc(u8, huge_len);
    defer t.allocator.free(want);
    for (want, 0..) |*c, n| c.* = @truncate(n *% 31 +% (n >> 12));
    try tmp.dir.writeFile(io, .{ .sub_path = "huge.bin", .data = want });
    var app = try b.Application.init(t.allocator, .{
        .address = loopback,
        .workers = 1,
        .epoll_connections = 4,
        .request_ms = 10_000,
        .tls = .{ .cert_file = f.c1, .key_file = f.k1 },
    });
    defer app.deinit();
    try app.provide(&tmp.dir);
    try app.get("/", hello);
    try app.get("/text", hugeText);
    try app.get("/file", hugeFile);
    try app.get("/later", hugeDeferred);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();
    for ([_][]const u8{ "/text", "/file", "/later" }) |path| for ([_]bool{ false, true }) |close| {
        var client = try TlsClient.connect(server.address(), 0);
        defer client.deinit();
        var line: [96]u8 = undefined;
        try client.writeAll(try std.fmt.bufPrint(&line, "GET {s} HTTP/1.1\r\nHost: t\r\n{s}\r\n", .{ path, if (close) "Connection: close\r\n" else "" }));
        // Let the reply outgrow the socket before reading it.
        try io.sleep(.fromMilliseconds(100), .awake);
        if (!close) try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
        const reply = try client.readAllClose(t.allocator, huge_len + 4096);
        defer t.allocator.free(reply.body);
        try t.expect(reply.clean_eof);
        const start = (std.mem.findPosLinear(u8, reply.body, 0, "\r\n\r\n") orelse return error.BadHttp) + 4;
        try t.expect(std.mem.eql(u8, want, reply.body[start..][0..huge_len]));
        try t.expect(close == (reply.body.len == start + huge_len));
        if (!close) try t.expect(std.mem.endsWith(u8, reply.body, "hello-tls"));
    };
}

test "epoll TLS keeps partial handshake off the worker and expires stalled clients" {
    if (!b.tls_enabled) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const f = try writeFixtures(&tmp);
    defer {
        t.allocator.free(f.dir);
        t.allocator.free(f.c1);
        t.allocator.free(f.k1);
        t.allocator.free(f.k2);
    }
    var app = try b.Application.init(t.allocator, .{
        .address = loopback,
        .workers = 1,
        .epoll_connections = 4,
        .header_ms = 200,
        .request_ms = 500,
        .tls = .{ .cert_file = f.c1, .key_file = f.k1 },
    });
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();

    // Send a 3-byte partial TLS ClientHello record header and stall.
    const stalled = try server.address().connect(io, .{ .mode = .stream });
    defer stalled.close(io);
    var sbuf: [16]u8 = undefined;
    var sw = stalled.writer(io, &sbuf);
    try sw.interface.writeAll("\x16\x03\x01");
    try sw.interface.flush();

    // A second HTTPS client must still complete immediately on the only worker.
    {
        var ok_client = try TlsClient.connect(server.address(), 0);
        defer ok_client.deinit();
        try ok_client.writeAll("GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
        const reply = try ok_client.readAllClose(t.allocator, 4096);
        defer t.allocator.free(reply.body);
        try t.expect(std.mem.endsWith(u8, reply.body, "hello-tls"));
    }

    // Stalled handshake must be closed by header_ms.
    const start = std.Io.Clock.awake.now(io);
    var rbuf: [64]u8 = undefined;
    var sr = stalled.reader(io, &rbuf);
    const data = sr.interface.allocRemaining(t.allocator, .limited(64)) catch &.{};
    defer t.allocator.free(data);
    try t.expect(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 2000);
}

test "TLS hot-reloads combined cert+key PEM files and cleans up on allocation failure" {
    if (!b.tls_enabled) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const first = try generateSelfSigned(t.allocator, "localhost", 1);
    defer first.deinit(t.allocator);
    const second = try generateSelfSigned(t.allocator, "rotated", 2);
    defer second.deinit(t.allocator);
    const combo1 = try std.mem.concat(t.allocator, u8, &.{ first.cert, first.key });
    defer t.allocator.free(combo1);
    const combo2 = try std.mem.concat(t.allocator, u8, &.{ second.cert, second.key });
    defer t.allocator.free(combo2);
    try tmp.dir.writeFile(io, .{ .sub_path = "combo.pem", .data = combo1 });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(dir);
    const combo = try std.fs.path.join(t.allocator, &.{ dir, "combo.pem" });
    defer t.allocator.free(combo);

    // 1. Allocation failure cleanup during TLS server startup.
    const startTls = struct {
        fn run(gpa: std.mem.Allocator, path: []const u8) !void {
            var app = try b.Application.init(gpa, .{
                .address = loopback,
                .workers = 1,
                .tls = .{ .cert_file = path, .key_file = path },
            });
            defer app.deinit();
            try app.get("/", hello);
            app.finalize();
            const server = try b.Server.start(&app, io);
            server.deinit();
        }
    }.run;
    try t.checkAllAllocationFailures(t.allocator, startTls, .{combo});

    // 2. Live certificate rotation on a combined cert+key PEM file.
    var app = try b.Application.init(t.allocator, .{
        .address = loopback,
        .workers = 1,
        .epoll_connections = 4,
        .tls = .{ .cert_file = combo, .key_file = combo },
    });
    defer app.deinit();
    try app.get("/", hello);
    app.finalize();
    const server = try b.Server.start(&app, io);
    defer server.deinit();

    var subj_buf: [128]u8 = undefined;
    {
        var c1 = try TlsClient.connect(server.address(), 0);
        defer c1.deinit();
        try t.expect(std.mem.findPosLinear(u8, c1.peerSubject(&subj_buf), 0, "CN=localhost") != null);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "combo.pem", .data = combo2 });
    try io.sleep(.fromMilliseconds(2100), .awake);

    {
        var c2 = try TlsClient.connect(server.address(), 0);
        defer c2.deinit();
        try t.expect(std.mem.findPosLinear(u8, c2.peerSubject(&subj_buf), 0, "CN=rotated") != null);
    }
}
