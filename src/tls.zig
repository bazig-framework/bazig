//! Optional Linux OpenSSL 3 TLS adapter using memory BIOs for cancellable std.Io and
//! non-blocking epoll I/O. Compiled only when `-Dtls=openssl` on Linux.
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const linux = std.os.linux;

pub const enabled = @import("build_options").tls_openssl;

const SSL_CTX = opaque {};
const SSL = opaque {};
const SSL_METHOD = opaque {};
const BIO = opaque {};
const BIO_METHOD = opaque {};

const SSL_FILETYPE_PEM: c_int = 1;
const SSL_CTRL_MODE: c_int = 33;
const SSL_CTRL_SET_SESS_CACHE_SIZE: c_int = 42;
const SSL_CTRL_SET_SESS_CACHE_MODE: c_int = 44;
const SSL_CTRL_SET_MIN_PROTO_VERSION: c_int = 123;
const TLS1_2_VERSION: c_long = 0x0303;
const SSL_MODE_ENABLE_PARTIAL_WRITE: c_long = 0x00000001;
const SSL_MODE_RELEASE_BUFFERS: c_long = 0x00000010;
const SSL_SESS_CACHE_SERVER: c_long = 0x0002;
const SSL_OP_NO_COMPRESSION: u64 = 1 << 17;
const SSL_OP_NO_RENEGOTIATION: u64 = 1 << 30;

const SSL_ERROR_WANT_READ: c_int = 2;
const SSL_ERROR_WANT_WRITE: c_int = 3;
const SSL_ERROR_ZERO_RETURN: c_int = 6;

const SSL_TLSEXT_ERR_OK: c_int = 0;
const SSL_TLSEXT_ERR_NOACK: c_int = 3;
const OPENSSL_NPN_NEGOTIATED: c_int = 1;

const AlpnCb = *const fn (
    ssl: *SSL,
    out: *[*]const u8,
    outlen: *u8,
    in: [*]const u8,
    inlen: c_uint,
    arg: ?*anyopaque,
) callconv(.c) c_int;

extern "c" fn TLS_server_method() ?*const SSL_METHOD;
extern "c" fn SSL_CTX_new(meth: ?*const SSL_METHOD) ?*SSL_CTX;
extern "c" fn SSL_CTX_up_ref(ctx: *SSL_CTX) c_int;
extern "c" fn SSL_CTX_free(ctx: *SSL_CTX) void;
extern "c" fn SSL_CTX_use_certificate_chain_file(ctx: *SSL_CTX, file: [*:0]const u8) c_int;
extern "c" fn SSL_CTX_use_PrivateKey_file(ctx: *SSL_CTX, file: [*:0]const u8, tpe: c_int) c_int;
extern "c" fn SSL_CTX_check_private_key(ctx: *const SSL_CTX) c_int;
extern "c" fn SSL_CTX_set_alpn_select_cb(ctx: *SSL_CTX, cb: AlpnCb, arg: ?*anyopaque) void;
extern "c" fn SSL_select_next_proto(
    out: *[*]const u8,
    outlen: *u8,
    server: [*]const u8,
    server_len: c_uint,
    client: [*]const u8,
    client_len: c_uint,
) c_int;
extern "c" fn SSL_CTX_ctrl(ctx: *SSL_CTX, cmd: c_int, larg: c_long, parg: ?*anyopaque) c_long;
extern "c" fn SSL_CTX_set_options(ctx: *SSL_CTX, op: u64) u64;
extern "c" fn SSL_new(ctx: *SSL_CTX) ?*SSL;
extern "c" fn SSL_free(ssl: *SSL) void;
extern "c" fn SSL_set_bio(ssl: *SSL, rbio: *BIO, wbio: *BIO) void;
extern "c" fn SSL_set_accept_state(ssl: *SSL) void;
extern "c" fn SSL_is_init_finished(ssl: *const SSL) c_int;
extern "c" fn SSL_accept(ssl: *SSL) c_int;
extern "c" fn SSL_read(ssl: *SSL, buf: [*]u8, num: c_int) c_int;
extern "c" fn SSL_write(ssl: *SSL, buf: [*]const u8, num: c_int) c_int;
extern "c" fn SSL_get_error(ssl: *const SSL, ret: c_int) c_int;
extern "c" fn SSL_pending(ssl: *const SSL) c_int;
extern "c" fn SSL_has_pending(ssl: *const SSL) c_int;
extern "c" fn SSL_shutdown(ssl: *SSL) c_int;
extern "c" fn BIO_s_mem() ?*const BIO_METHOD;
extern "c" fn BIO_new(tpe: ?*const BIO_METHOD) ?*BIO;
extern "c" fn BIO_free(bio: *BIO) c_int;
extern "c" fn BIO_read(bio: *BIO, data: [*]u8, dlen: c_int) c_int;
extern "c" fn BIO_write(bio: *BIO, data: [*]const u8, dlen: c_int) c_int;
extern "c" fn BIO_ctrl_pending(bio: *BIO) usize;
extern "c" fn ERR_clear_error() void;
extern "c" fn ERR_peek_last_error() c_ulong;

const SSL_R_KEY_VALUES_MISMATCH: c_ulong = 116;
const max_bio_bytes: usize = 256 * 1024;

const alpn_http11 = "\x08http/1.1";

fn selectHttp11(
    _: *SSL,
    out: *[*]const u8,
    outlen: *u8,
    in: [*]const u8,
    inlen: c_uint,
    _: ?*anyopaque,
) callconv(.c) c_int {
    if (SSL_select_next_proto(out, outlen, alpn_http11.ptr, alpn_http11.len, in, inlen) == OPENSSL_NPN_NEGOTIATED) {
        return SSL_TLSEXT_ERR_OK;
    }
    return SSL_TLSEXT_ERR_NOACK;
}

fn buildCtx(cert_z: [:0]const u8, key_z: [:0]const u8) !*SSL_CTX {
    ERR_clear_error();
    const ctx = SSL_CTX_new(TLS_server_method()) orelse return error.TlsInitFailed;
    errdefer SSL_CTX_free(ctx);

    if (SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2_VERSION, null) != 1)
        return error.TlsInitFailed;
    _ = SSL_CTX_set_options(ctx, SSL_OP_NO_COMPRESSION | SSL_OP_NO_RENEGOTIATION);
    _ = SSL_CTX_ctrl(ctx, SSL_CTRL_MODE, SSL_MODE_RELEASE_BUFFERS | SSL_MODE_ENABLE_PARTIAL_WRITE, null);
    _ = SSL_CTX_ctrl(ctx, SSL_CTRL_SET_SESS_CACHE_MODE, SSL_SESS_CACHE_SERVER, null);
    _ = SSL_CTX_ctrl(ctx, SSL_CTRL_SET_SESS_CACHE_SIZE, 16384, null);
    SSL_CTX_set_alpn_select_cb(ctx, selectHttp11, null);

    if (SSL_CTX_use_certificate_chain_file(ctx, cert_z.ptr) != 1)
        return error.TlsCertLoadFailed;
    if (SSL_CTX_use_PrivateKey_file(ctx, key_z.ptr, SSL_FILETYPE_PEM) != 1) {
        const err = ERR_peek_last_error();
        if ((err & 0x80000000) == 0 and (err & 0x7fffff) == SSL_R_KEY_VALUES_MISMATCH)
            return error.TlsKeyMismatch;
        return error.TlsKeyLoadFailed;
    }
    if (SSL_CTX_check_private_key(ctx) != 1)
        return error.TlsKeyMismatch;
    return ctx;
}

fn fileStamp(io: Io, path: []const u8) ?u128 {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    const mtime: u128 = @bitCast(@as(i128, st.mtime.nanoseconds));
    const inode: u128 = @intCast(st.inode);
    const size: u128 = @intCast(st.size);
    return std.math.rotl(u128, mtime, 16) ^ inode ^ std.math.rotl(u128, size, 33);
}

fn combinedStamp(io: Io, cert_file: []const u8, key_file: []const u8) ?u128 {
    const cs = fileStamp(io, cert_file) orelse return null;
    const ks = fileStamp(io, key_file) orelse return null;
    return std.math.rotl(u128, cs, 17) ^ ks;
}

fn monoSec() i64 {
    var ts: linux.timespec = undefined;
    _ = std.posix.system.clock_gettime(.MONOTONIC, &ts);
    return ts.sec;
}

/// Shared TLS server configuration and certificate context. Safe to use concurrently across
/// worker threads; supports live certificate hot-reload when cert/key files change on disk.
pub const Context = struct {
    gpa: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    cert_z: [:0]u8,
    key_z: [:0]u8,
    ctx: *SSL_CTX,
    stamp: ?u128,
    last_check_sec: std.atomic.Value(i64),

    pub fn init(gpa: std.mem.Allocator, io: Io, cert_file: []const u8, key_file: []const u8) !Context {
        const cert_z = try gpa.dupeSentinel(u8, cert_file, 0);
        errdefer gpa.free(cert_z);
        const key_z = try gpa.dupeSentinel(u8, key_file, 0);
        errdefer gpa.free(key_z);
        const ctx = try buildCtx(cert_z, key_z);
        return .{
            .gpa = gpa,
            .io = io,
            .cert_z = cert_z,
            .key_z = key_z,
            .ctx = ctx,
            .stamp = combinedStamp(io, cert_file, key_file),
            .last_check_sec = .init(monoSec()),
        };
    }

    pub fn deinit(self: *Context) void {
        SSL_CTX_free(self.ctx);
        self.gpa.free(self.key_z);
        self.gpa.free(self.cert_z);
        self.* = undefined;
    }

    /// Create a per-connection server TLS session backed by memory BIOs.
    pub fn newSession(self: *Context) !Session {
        const now_sec = monoSec();
        const prev = self.last_check_sec.load(.monotonic);
        if (now_sec - prev >= 2) self.maybeReload(now_sec);

        self.mutex.lockUncancelable(self.io);
        const current = self.ctx;
        _ = SSL_CTX_up_ref(current);
        self.mutex.unlock(self.io);
        defer SSL_CTX_free(current);

        const ssl = SSL_new(current) orelse return error.TlsSessionFailed;
        errdefer SSL_free(ssl);
        const rbio = BIO_new(BIO_s_mem()) orelse return error.TlsSessionFailed;
        const wbio = BIO_new(BIO_s_mem()) orelse {
            _ = BIO_free(rbio);
            return error.TlsSessionFailed;
        };
        // SSL_set_bio transfers ownership of rbio and wbio to ssl.
        SSL_set_bio(ssl, rbio, wbio);
        SSL_set_accept_state(ssl);
        return .{ .ssl = ssl, .rbio = rbio, .wbio = wbio };
    }

    fn maybeReload(self: *Context, now_sec: i64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (now_sec - self.last_check_sec.load(.monotonic) < 2) return;
        self.last_check_sec.store(now_sec, .monotonic);
        const next_stamp = combinedStamp(self.io, self.cert_z, self.key_z) orelse return;
        if (self.stamp != null and next_stamp == self.stamp.?) return;
        const fresh = buildCtx(self.cert_z, self.key_z) catch return;
        SSL_CTX_free(self.ctx);
        self.ctx = fresh;
        self.stamp = next_stamp;
    }
};

pub const HandshakeResult = enum { done, want_io, failed };
pub const ReadResult = union(enum) { bytes: usize, want_io, eof, failed };
pub const WriteResult = union(enum) { bytes: usize, want_io, failed };

/// Per-connection OpenSSL session with memory BIOs. Owned by one worker or connection task.
pub const Session = struct {
    ssl: *SSL,
    rbio: *BIO,
    wbio: *BIO,
    closed: bool = false,

    pub fn deinit(s: *Session) void {
        SSL_free(s.ssl);
        s.* = undefined;
    }

    pub fn isHandshakeDone(s: *const Session) bool {
        return SSL_is_init_finished(s.ssl) != 0;
    }

    pub fn feed(s: *Session, ciphertext: []const u8) !void {
        if (ciphertext.len == 0) return;
        if (BIO_ctrl_pending(s.rbio) + ciphertext.len > max_bio_bytes) return error.TlsBioFailed;
        var off: usize = 0;
        while (off < ciphertext.len) {
            const chunk: c_int = @intCast(@min(ciphertext.len - off, std.math.maxInt(c_int)));
            const rc = BIO_write(s.rbio, ciphertext[off..].ptr, chunk);
            if (rc <= 0) return error.TlsBioFailed;
            off += @intCast(rc);
        }
    }

    pub fn pendingOut(s: *const Session) usize {
        return BIO_ctrl_pending(s.wbio);
    }

    pub fn pendingIn(s: *const Session) usize {
        return BIO_ctrl_pending(s.rbio);
    }

    pub fn hasPendingPlaintext(s: *const Session) bool {
        return SSL_pending(s.ssl) > 0 or SSL_has_pending(s.ssl) != 0;
    }

    pub fn drainOut(s: *Session, buf: []u8) usize {
        if (buf.len == 0 or BIO_ctrl_pending(s.wbio) == 0) return 0;
        const rc = BIO_read(s.wbio, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(c_int))));
        return if (rc > 0) @intCast(rc) else 0;
    }

    pub fn handshake(s: *Session) HandshakeResult {
        ERR_clear_error();
        const rc = SSL_accept(s.ssl);
        if (rc == 1) return .done;
        const err = SSL_get_error(s.ssl, rc);
        if (err == SSL_ERROR_WANT_READ or err == SSL_ERROR_WANT_WRITE) return .want_io;
        return .failed;
    }

    pub fn read(s: *Session, buf: []u8) ReadResult {
        if (!s.isHandshakeDone()) return .failed;
        if (buf.len == 0) return .{ .bytes = 0 };
        ERR_clear_error();
        const rc = SSL_read(s.ssl, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(c_int))));
        if (rc > 0) return .{ .bytes = @intCast(rc) };
        const err = SSL_get_error(s.ssl, rc);
        if (err == SSL_ERROR_ZERO_RETURN) return .eof;
        if (err == SSL_ERROR_WANT_READ or err == SSL_ERROR_WANT_WRITE) return .want_io;
        return .failed;
    }

    pub fn write(s: *Session, plaintext: []const u8) WriteResult {
        if (!s.isHandshakeDone()) return .failed;
        if (plaintext.len == 0) return .{ .bytes = 0 };
        ERR_clear_error();
        const rc = SSL_write(s.ssl, plaintext.ptr, @intCast(@min(plaintext.len, std.math.maxInt(c_int))));
        if (rc > 0) return .{ .bytes = @intCast(rc) };
        const err = SSL_get_error(s.ssl, rc);
        if (err == SSL_ERROR_WANT_READ or err == SSL_ERROR_WANT_WRITE) return .want_io;
        return .failed;
    }

    /// Emit a TLS close_notify alert into the write BIO once.
    pub fn shutdown(s: *Session) void {
        if (s.closed or !s.isHandshakeDone()) return;
        s.closed = true;
        ERR_clear_error();
        _ = SSL_shutdown(s.ssl);
    }
};

/// Flush all pending encrypted bytes from `session.wbio` to a cancellable `std.Io.Writer`.
pub fn flushBioToWriter(session: *Session, sink: *Io.Writer) Io.Writer.Error!void {
    var cipher: [16384]u8 = undefined;
    while (session.pendingOut() > 0) {
        const n = session.drainOut(&cipher);
        if (n == 0) break;
        try sink.writeAll(cipher[0..n]);
    }
    if (sink.end > 0) try sink.flush();
}

/// Cancellable `std.Io.Reader` over a completed `Session` and underlying socket reader/writer.
pub const StreamReader = struct {
    session: *Session,
    raw_in: *Io.Reader,
    raw_out: *Io.Writer,
    interface: Io.Reader,

    pub fn init(session: *Session, raw_in: *Io.Reader, raw_out: *Io.Writer, buffer: []u8) StreamReader {
        return .{
            .session = session,
            .raw_in = raw_in,
            .raw_out = raw_out,
            .interface = .{
                .vtable = &.{ .stream = stream },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *StreamReader = @fieldParentPtr("interface", r);
        const dest = limit.slice(try w.writableSliceGreedy(1));
        while (true) {
            switch (self.session.read(dest)) {
                .bytes => |n| {
                    w.advance(n);
                    if (self.session.pendingOut() > 0) {
                        flushBioToWriter(self.session, self.raw_out) catch return error.ReadFailed;
                    }
                    return n;
                },
                .eof => return error.EndOfStream,
                .failed => return error.ReadFailed,
                .want_io => {
                    if (self.session.pendingOut() > 0) {
                        flushBioToWriter(self.session, self.raw_out) catch return error.ReadFailed;
                    }
                    const avail = self.raw_in.peekGreedy(1) catch |err| switch (err) {
                        error.EndOfStream => return error.EndOfStream,
                        error.ReadFailed => return error.ReadFailed,
                    };
                    self.session.feed(avail) catch return error.ReadFailed;
                    self.raw_in.toss(avail.len);
                },
            }
        }
    }
};

/// Cancellable `std.Io.Writer` encrypting through a completed `Session` into a raw `std.Io.Writer`.
/// Never writes plaintext if the handshake has not finished.
pub const StreamWriter = struct {
    session: *Session,
    raw_out: *Io.Writer,
    interface: Io.Writer,

    pub fn init(session: *Session, raw_out: *Io.Writer, buffer: []u8) StreamWriter {
        return .{
            .session = session,
            .raw_out = raw_out,
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
                .end = 0,
            },
        };
    }

    fn encryptSlice(self: *StreamWriter, bytes: []const u8) Io.Writer.Error!void {
        var off: usize = 0;
        while (off < bytes.len) {
            switch (self.session.write(bytes[off..])) {
                .bytes => |n| {
                    off += n;
                    if (self.session.pendingOut() >= 16384) try flushBioToWriter(self.session, self.raw_out);
                },
                .want_io, .failed => return error.WriteFailed,
            }
        }
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *StreamWriter = @fieldParentPtr("interface", w);
        const buffered = w.buffered();
        w.end = 0;
        try self.encryptSlice(buffered);
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            try self.encryptSlice(slice);
            consumed += slice.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try self.encryptSlice(pattern);
            consumed += pattern.len;
        }
        try flushBioToWriter(self.session, self.raw_out);
        return consumed;
    }
};

/// Complete a server TLS handshake on a blocking/cancellable `std.Io` stream.
pub fn handshakeStream(session: *Session, raw_in: *Io.Reader, raw_out: *Io.Writer) !void {
    while (true) {
        const state = session.handshake();
        try flushBioToWriter(session, raw_out);
        switch (state) {
            .done => return,
            .failed => return error.TlsHandshakeFailed,
            .want_io => {
                const avail = try raw_in.peekGreedy(1);
                try session.feed(avail);
                raw_in.toss(avail.len);
            },
        }
    }
}
