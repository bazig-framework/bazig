//! Safe to share across tasks: `send` keeps no state in `Smtp`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const db = @import("bazig_db");
const mail = @import("root.zig");

const Smtp = @This();

pub const Security = enum {
    /// Refuses credentials.
    none,
    /// Requires the STARTTLS extension and upgrades before authenticating. Never downgrades.
    starttls,
    tls,
};

host: Bytes = "127.0.0.1",
port: u16 = 587,
security: Security = .starttls,
ssl_mode: db.SslMode = .verify_full,
username: ?Bytes = null,
password: ?Bytes = null,
helo: Bytes = "localhost",
timeout_ms: u32 = 30_000,
limits: mail.Limits = .{},
/// Null uses the caller's allocator.
connection_allocator: ?Allocator = null,

pub fn transport(s: *Smtp) mail.Transport {
    return .of(Smtp, s);
}

/// Errors: `TemporaryFailure` (4xx, retry later), `PermanentFailure` (5xx),
/// `AuthenticationFailed`, `StartTlsUnavailable`, `Protocol`, `Timeout`, `Canceled` and transport
/// errors. Server replies are never included in errors or logs.
pub fn send(s: *Smtp, gpa: Allocator, io: Io, msg: *const mail.Message) !void {
    if (s.host.len == 0 or s.port == 0 or s.timeout_ms == 0 or s.helo.len == 0 or s.helo.len > 255) return error.InvalidConfig;
    for (s.helo) |c| if (c <= ' ' or c > '~') return error.InvalidConfig;
    if ((s.username == null) != (s.password == null)) return error.InvalidConfig;
    if (s.username) |u| if (u.len > 255 or s.password.?.len > 255) return error.InvalidConfig;
    if (s.username != null and s.security == .none) return error.InsecureAuthentication;
    try msg.validate(s.limits);
    var done: Io.Event = .unset;
    var task = try io.concurrent(session, .{ s, s.connection_allocator orelse gpa, io, msg, &done });
    done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(s.timeout_ms) } }) catch |err| {
        task.cancel(io) catch return err;
        // The server accepted the message and only the reply to QUIT is missing.
        if (err == error.Canceled) io.recancel();
        return;
    };
    return task.await(io);
}

fn session(s: *Smtp, gpa: Allocator, io: Io, msg: *const mail.Message, done: *Io.Event) anyerror!void {
    defer done.set(io);
    const t = try db.Transport.connect(gpa, io, s.host, s.port, s.timeout_ms, s.security != .none);
    defer t.close(gpa, io);
    if (s.security == .tls) try t.upgradeTls(gpa, io, s.host, s.ssl_mode);
    var c: Conn = .{ .t = t };
    try c.expect(2);
    var caps = try c.ehlo(s.helo);
    if (s.security == .starttls) {
        if (!caps.starttls) return error.StartTlsUnavailable;
        try c.command("STARTTLS", .{});
        try c.expect(2);
        // Bytes sent before the handshake would be trusted afterwards (CVE-2011-0411 class).
        if (t.reader().bufferedLen() != 0) return error.Protocol;
        try t.upgradeTls(gpa, io, s.host, s.ssl_mode);
        caps = try c.ehlo(s.helo);
    }
    if (s.username) |user| {
        if (!caps.plain) return error.AuthenticationUnsupported;
        var raw: [512]u8 = undefined;
        var encoded: [700]u8 = undefined;
        defer std.crypto.secureZero(u8, &raw);
        defer std.crypto.secureZero(u8, &encoded);
        const pass = s.password.?;
        raw[0] = 0;
        @memcpy(raw[1..][0..user.len], user);
        raw[1 + user.len] = 0;
        @memcpy(raw[2 + user.len ..][0..pass.len], pass);
        try c.command("AUTH PLAIN {s}", .{std.base64.standard.Encoder.encode(&encoded, raw[0 .. 2 + user.len + pass.len])});
        c.expect(2) catch |err| return if (err == error.PermanentFailure) error.AuthenticationFailed else err;
    }
    try c.command("MAIL FROM:<{s}>", .{msg.from.email});
    try c.expect(2);
    for ([_][]const mail.Address{ msg.to, msg.cc, msg.bcc }) |list| for (list) |a| {
        try c.command("RCPT TO:<{s}>", .{a.email});
        try c.expect(2);
    };
    try c.command("DATA", .{});
    try c.expect(3);
    const w = t.writer();
    mail.write(io, w, msg.*, .{ .limits = s.limits }) catch |err| return c.failed(err);
    try c.command(".", .{});
    try c.expect(2);
    c.command("QUIT", .{}) catch return;
    _ = c.reply(null) catch {};
}

const Caps = struct { starttls: bool = false, plain: bool = false };

const Conn = struct {
    t: *db.Transport,

    fn failed(c: *Conn, err: anyerror) anyerror {
        return switch (err) {
            error.WriteFailed => c.t.stream_writer.err orelse err,
            error.ReadFailed => c.t.stream_reader.err orelse err,
            else => err,
        };
    }

    fn command(c: *Conn, comptime fmt: Bytes, args: anytype) !void {
        c.t.writer().print(fmt ++ "\r\n", args) catch |err| return c.failed(err);
        c.t.flush() catch |err| return c.failed(err);
    }

    fn ehlo(c: *Conn, helo: Bytes) !Caps {
        try c.command("EHLO {s}", .{helo});
        var caps: Caps = .{};
        if (try c.reply(&caps) / 100 != 2) return error.Protocol;
        return caps;
    }

    fn expect(c: *Conn, class: u16) !void {
        const code = try c.reply(null);
        if (code / 100 == class) return;
        return switch (code / 100) {
            4 => error.TemporaryFailure,
            5 => error.PermanentFailure,
            else => error.Protocol,
        };
    }

    fn reply(c: *Conn, caps: ?*Caps) !u16 {
        const r = c.t.reader();
        var code: ?u16 = null;
        for (0..64) |_| {
            const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
                error.StreamTooLong => return error.Protocol,
                error.EndOfStream => return error.ConnectionClosed,
                error.ReadFailed => return c.failed(err),
            };
            if (line.len < 5 or (line[3] != ' ' and line[3] != '-')) return error.Protocol;
            const n = std.fmt.parseInt(u16, line[0..3], 10) catch return error.Protocol;
            if (n < 200 or n > 599 or (code != null and code.? != n)) return error.Protocol;
            code = n;
            if (caps) |k| {
                const text = std.mem.trim(u8, line[4..], " \r\n");
                if (std.ascii.eqlIgnoreCase(text, "STARTTLS")) k.starttls = true;
                if (text.len > 5 and std.ascii.eqlIgnoreCase(text[0..5], "AUTH ") or text.len > 5 and std.ascii.eqlIgnoreCase(text[0..5], "AUTH=")) {
                    var it = std.mem.tokenizeAny(u8, text[5..], " =");
                    while (it.next()) |mech| if (std.ascii.eqlIgnoreCase(mech, "PLAIN")) {
                        k.plain = true;
                    };
                }
            }
            if (line[3] == ' ') return n;
        }
        return error.Protocol;
    }
};
