const std = @import("std");
const t = std.testing;
const Io = std.Io;
const Writer = Io.Writer;
const bazig = @import("bazig");
const mail = @import("bazig_mail");
const queue = @import("bazig_queue");

const Welcome = struct {
    name: []const u8,
    code: []const u8 = "",

    pub const id = "mail.welcome";
    pub fn subject(m: Welcome, w: *Writer) Writer.Error!void {
        try w.print("Bienvenue {s} ✓", .{m.name});
    }
    pub fn html(m: Welcome, w: *Writer) Writer.Error!void {
        try w.print("<p>Hello {f}</p>", .{mail.escape(m.name)});
    }
};

const Receipt = struct {
    pub const id = "mail.receipt";
    pub fn subject(_: Receipt, w: *Writer) Writer.Error!void {
        try w.writeAll("Receipt");
    }
    pub fn text(_: Receipt, w: *Writer) Writer.Error!void {
        try w.writeAll(".hidden dot\nlong ");
        try w.splatByteAll('x', 120);
        try w.writeAll(" end\n");
    }
    pub fn html(_: Receipt, w: *Writer) Writer.Error!void {
        try w.writeAll("<p>Total</p>");
    }
    pub fn attachments(_: Receipt) []const mail.Attachment {
        return &.{.{ .filename = "reçu.txt", .content_type = "text/plain", .source = .{ .bytes = "paid\x00" } }};
    }
};

const ada = [_]mail.Address{.{ .email = "ada@example.test", .name = "Ada \"Countess\" Lovelace" }};
const secret = [_]mail.Address{.{ .email = "audit@example.test" }};
const from: mail.Address = .{ .email = "app@example.test", .name = "Bazig" };

test "mail capture preserves template errors" {
    const BadTemplate = struct {
        pub const id = "mail.bad-template";
        pub fn subject(_: @This(), w: *Writer) !void {
            try w.writeAll("News");
        }
        pub fn html(_: @This(), _: *Writer) !void {
            return error.InvalidUrl;
        }
    };
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    try t.expectError(error.InvalidUrl, mailer.send(t.allocator, t.io, BadTemplate{}, .{ .to = &ada }));
}

fn repeat(comptime s: []const u8, comptime n: usize) [s.len * n]u8 {
    @setEvalBranchQuota(1_000_000);
    var out: [s.len * n]u8 = undefined;
    for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
    return out;
}

fn checkWire(bytes: []const u8) !void {
    var lines = std.mem.splitSequence(u8, bytes, "\r\n");
    while (lines.next()) |line| {
        try t.expect(line.len <= 998);
        try t.expect(!std.mem.startsWith(u8, line, "."));
        try t.expect(std.mem.indexOfAny(u8, line, "\r\n") == null);
    }
}

test "MIME alternatives, unicode headers, BCC privacy, escaping and attachments" {
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    try mailer.send(t.allocator, t.io, Welcome{ .name = "<script>Ada</script>" }, .{ .to = &ada, .bcc = &secret });
    try mailer.send(t.allocator, t.io, Receipt{}, .{ .to = &ada, .cc = &secret, .reply_to = &secret });
    try t.expectEqual(1, fake.count(Welcome));
    try t.expectEqual(1, fake.count(Receipt));
    const sent = fake.find(Welcome, "audit@example.test") orelse return error.NotSent;
    try t.expectEqualStrings("Bienvenue <script>Ada</script> ✓", sent.subject);
    try t.expect(std.mem.indexOf(u8, sent.html.?, "&lt;script&gt;Ada&lt;/script&gt;") != null);
    try t.expect(std.mem.indexOf(u8, sent.html.?, "<!DOCTYPE html>") != null);
    try t.expect(std.mem.indexOf(u8, sent.text.?, "Hello <script>Ada</script>") != null);

    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try mail.write(t.io, &out.writer, sent.*, .{ .now_s = 0, .seed = 1 });
    const wire = out.written();
    try checkWire(wire);
    try t.expect(std.mem.indexOf(u8, wire, "Bcc") == null);
    try t.expect(std.mem.indexOf(u8, wire, "audit@") == null);
    try t.expect(std.mem.indexOf(u8, wire, "Subject: =?UTF-8?B?") != null);
    try t.expect(std.mem.indexOf(u8, wire, "From: \"Bazig\" <app@example.test>") != null);
    try t.expect(std.mem.indexOf(u8, wire, "To: \"Ada \\\"Countess\\\" Lovelace\" <ada@example.test>") != null);
    try t.expect(std.mem.indexOf(u8, wire, "Date: Thu, 01 Jan 1970 00:00:00 +0000") != null);
    try t.expect(std.mem.indexOf(u8, wire, "multipart/alternative") != null);

    out.clearRetainingCapacity();
    try mail.write(t.io, &out.writer, fake.find(Receipt, "ada@example.test").?.*, .{ .now_s = 0, .seed = 2 });
    const receipt = out.written();
    try checkWire(receipt);
    try t.expect(std.mem.indexOf(u8, receipt, "multipart/mixed") != null);
    try t.expect(std.mem.indexOf(u8, receipt, "Cc: <audit@example.test>") != null);
    try t.expect(std.mem.indexOf(u8, receipt, "Reply-To: <audit@example.test>") != null);
    try t.expect(std.mem.indexOf(u8, receipt, "=2Ehidden dot") != null);
    try t.expect(std.mem.indexOf(u8, receipt, "filename*=UTF-8''re%C3%A7u.txt") != null);
    try t.expect(std.mem.indexOf(u8, receipt, "cGFpZAA=") != null);
}

test "header injection, invalid addresses and limits are rejected" {
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from, .limits = .{ .max_recipients = 2 } };
    try t.expectError(error.InvalidHeader, mailer.send(t.allocator, t.io, Welcome{ .name = "x\r\nBcc: evil@example.test" }, .{ .to = &ada }));
    const bad = [_]mail.Address{.{ .email = "a@b.test>\r\nRCPT TO:<x@y.test" }};
    try t.expectError(error.InvalidAddress, mailer.send(t.allocator, t.io, Welcome{ .name = "x" }, .{ .to = &bad }));
    try t.expectError(error.InvalidAddress, mailer.send(t.allocator, t.io, Welcome{ .name = "x" }, .{ .to = &.{} }));
    try t.expectError(error.TooManyRecipients, mailer.send(t.allocator, t.io, Welcome{ .name = "x" }, .{ .to = &ada, .cc = &ada, .bcc = &secret }));
    try t.expectError(error.InvalidHeader, mailer.send(t.allocator, t.io, Welcome{ .name = "x" }, .{ .to = &ada, .correlation_id = "a\r\nBcc: evil@example.test" }));
    try t.expectEqual(0, fake.count(Welcome));
}

test "streamed attachments from readers and files honour size limits" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "doc.bin", .data = &repeat("0123456789", 100) });
    const path = try tmp.dir.realPathFileAlloc(t.io, "doc.bin", t.allocator);
    defer t.allocator.free(path);
    var reader: Io.Reader = .fixed("streamed");
    const msg = mail.Message{
        .from = from,
        .to = &ada,
        .subject = "Files",
        .text = "see attached",
        .attachments = &.{
            .{ .filename = "a.txt", .source = .{ .reader = &reader } },
            .{ .filename = "b.bin", .source = .{ .path = path } },
        },
    };
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try mail.write(t.io, &out.writer, msg, .{ .now_s = 0, .seed = 3 });
    try checkWire(out.written());
    try t.expect(std.mem.indexOf(u8, out.written(), "c3RyZWFtZWQ=") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "MDEyMzQ1Njc4OTAxMjM0NTY3ODkwMTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0NTY3ODkw") != null);
    out.clearRetainingCapacity();
    try t.expectError(error.AttachmentTooLarge, mail.write(t.io, &out.writer, msg, .{ .now_s = 0, .seed = 3, .limits = .{ .max_attachment_bytes = 999 } }));
}

test "log transport omits addresses, subjects and bodies" {
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var log = mail.Log{ .out = &w };
    const mailer = mail.Mailer{ .transport = log.transport(), .from = from };
    try mailer.send(t.allocator, t.io, Welcome{ .name = "Ada", .code = "123456" }, .{ .to = &ada, .bcc = &secret });
    const line = w.buffered();
    try t.expectEqualStrings("mail mail.welcome recipients=2 attachments=0\n", line);
}

test "file transport writes complete messages atomically" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var file = mail.File{ .dir = tmp.dir };
    const mailer = mail.Mailer{ .transport = file.transport(), .from = from };
    try mailer.send(t.allocator, t.io, Receipt{}, .{ .to = &ada });
    var it = tmp.dir.iterate();
    const entry = (try it.next(t.io)) orelse return error.Missing;
    try t.expect(std.mem.endsWith(u8, entry.name, ".eml"));
    const bytes = try tmp.dir.readFileAlloc(t.io, entry.name, t.allocator, .limited(1 << 20));
    defer t.allocator.free(bytes);
    try checkWire(bytes);
    try t.expect(std.mem.endsWith(u8, bytes, "--\r\n"));
    try t.expect((try it.next(t.io)) == null);
}

const Jobs = queue.Registry(.{mail.Job(Welcome)});

test "queued delivery stores the typed mailable and renders on the worker" {
    var backend = queue.Fake.init(t.allocator, 4, 4096);
    defer backend.deinit();
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    var mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    try mailer.queue(Jobs, &backend, Welcome{ .name = "Ada" }, .{ .to = &ada }, .{ .queue = "mail" });
    try t.expectEqual(1, backend.count(mail.Job(Welcome), "mail"));
    try t.expectEqual(0, fake.count(Welcome));
    try t.expect(std.mem.indexOf(u8, backend.items.items[0].message.bytes, "<p>") == null);
    var ctx = queue.Context{ .io = t.io, .allocator = t.allocator, .ptr = &mailer, .correlation_id = "req-9" };
    try Jobs.run(&ctx, backend.items.items[0].message);
    const sent = fake.find(Welcome, "ada@example.test").?;
    try t.expectEqualStrings("Bienvenue Ada ✓", sent.subject);
    try t.expectEqualStrings("req-9", sent.correlation_id);
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try mail.write(t.io, &out.writer, sent.*, .{ .now_s = 0, .seed = 1 });
    try t.expect(std.mem.indexOf(u8, out.written(), "\r\nX-Correlation-ID: req-9\r\nMIME-Version: 1.0\r\n") != null);
    try mailer.queue(Jobs, &backend, Welcome{ .name = "Bo" }, .{ .to = &ada, .correlation_id = "req-10" }, .{ .queue = "mail" });
    try t.expectEqualStrings("req-10", backend.items.items[1].options.correlation_id);
}

fn messageId(buf: []u8, msg: mail.Message) ![]const u8 {
    var w: Writer = .fixed(buf);
    try mail.write(t.io, &w, msg, .{});
    const start = std.mem.indexOf(u8, w.buffered(), "Message-ID: ").?;
    return std.mem.sliceTo(w.buffered()[start..], '\r');
}

test "retries of one queued mail share a Message-ID" {
    const Backend = struct {
        io: Io,
        gpa: std.mem.Allocator,
        inner: queue.Fake,
        pub fn push(b: *@This(), msg: queue.Message, opt: queue.Options) !void {
            try b.inner.push(msg, opt);
        }
    };
    var backend: Backend = .{ .io = t.io, .gpa = t.allocator, .inner = .init(t.allocator, 4, 4096) };
    defer backend.inner.deinit();
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    var mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    for (0..2) |_| try mailer.queue(Jobs, &backend, Welcome{ .name = "Ada" }, .{ .to = &ada }, .{});
    try mailer.queue(Jobs, &backend.inner, Welcome{ .name = "Ada" }, .{ .to = &ada, .id = "order 7\r\nBcc: x" }, .{});
    var ctx = queue.Context{ .io = t.io, .allocator = t.allocator, .ptr = &mailer };
    for ([_]usize{ 0, 0, 1, 2, 2 }) |i| try Jobs.run(&ctx, backend.inner.items.items[i].message);
    var bufs: [5][4096]u8 = undefined;
    var ids: [5][]const u8 = undefined;
    for (fake.sent.items, &bufs, &ids) |msg, *buf, *id| id.* = try messageId(buf, msg);
    try t.expectEqualStrings(ids[0], ids[1]);
    try t.expect(!std.mem.eql(u8, ids[0], ids[2]));
    try t.expectEqualStrings(ids[3], ids[4]);
    try t.expect(std.mem.endsWith(u8, ids[3], "@example.test>"));
    try t.expect(std.mem.indexOf(u8, &bufs[3], "Bcc") == null);

    // Jobs queued before the field existed still run.
    try Jobs.run(&ctx, .{ .id = Welcome.id, .version = 1, .bytes =
        \\{"mail":{"name":"Ada","code":""},"to":[{"email":"ada@example.test","name":null}],"cc":[],"bcc":[],"reply_to":[]}
    });
}

const Swept = struct {
    fake: mail.Fake,
    faulty: mail.Faulty,

    pub fn init(c: *Swept, faults: *bazig.testing.Faults) !void {
        c.fake = .init(t.allocator, .{});
        c.faulty = .{ .inner = c.fake.transport(), .faults = faults };
    }
    pub fn deinit(c: *Swept) void {
        c.fake.deinit();
    }
    pub fn act(c: *Swept) !void {
        const mailer = mail.Mailer{ .transport = c.faulty.transport(), .from = from };
        try mailer.send(t.allocator, t.io, Receipt{}, .{ .to = &ada });
    }
    pub fn check(c: *Swept) !void {
        if (c.fake.count(Receipt) != 1) return error.NotSent;
    }
};

test "a sweep fails every send and delivers only when the reply is lost" {
    var buf: [512]u8 = undefined;
    var out: Writer = .fixed(&buf);
    try t.expectError(error.SweepFailed, bazig.testing.sweep(Swept, .{ .report = &out }));
    try t.expectEqualStrings(
        \\sweep: step 0, busy at mail send: NotSent
        \\sweep: step 0, dropped at mail send: NotSent
        \\sweep: step 0, crash at mail send: NotSent
        \\sweep: 3 of 4 faults broke the case
        \\
    , out.buffered());
}

fn sendOnce(gpa: std.mem.Allocator) !void {
    var fake = mail.Fake.init(gpa, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    try mailer.send(gpa, t.io, Receipt{}, .{ .to = &ada, .cc = &secret });
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    mail.write(t.io, &out.writer, fake.find(Receipt, "ada@example.test").?.*, .{ .now_s = 0, .seed = 4 }) catch |err|
        return if (err == error.WriteFailed) error.OutOfMemory else err;
}

test "allocation failures clean up" {
    try t.checkAllAllocationFailures(t.allocator, sendOnce, .{});
}

const Peer = struct {
    listener: Io.net.Server,
    greeting: []const u8 = "220 test ESMTP\r\n",
    replies: []const []const u8,
    stall: bool = false,
    /// Leaves the last command unanswered until the client closes.
    hang: bool = false,
    seen: [16384]u8 = undefined,
    len: usize = 0,

    fn run(p: *Peer) anyerror!void {
        const stream = try p.listener.accept(t.io);
        defer stream.close(t.io);
        var rb: [8192]u8 = undefined;
        var wb: [512]u8 = undefined;
        var in = stream.reader(t.io, &rb);
        var out = stream.writer(t.io, &wb);
        if (p.stall) {
            _ = in.interface.takeByte() catch {};
            return;
        }
        try out.interface.writeAll(p.greeting);
        try out.interface.flush();
        var data = false;
        for (p.replies) |reply| {
            while (true) {
                const line = in.interface.takeDelimiterInclusive('\n') catch return;
                if (p.len + line.len <= p.seen.len) {
                    @memcpy(p.seen[p.len..][0..line.len], line);
                    p.len += line.len;
                }
                if (!data or std.mem.eql(u8, line, ".\r\n")) break;
            }
            data = std.mem.startsWith(u8, reply, "354");
            try out.interface.writeAll(reply);
            try out.interface.flush();
        }
        if (p.hang) _ = in.interface.discardRemaining() catch {};
    }
    fn seenText(p: *const Peer) []const u8 {
        return p.seen[0..p.len];
    }
};

fn smtpPeer(replies: []const []const u8) !Peer {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    return .{ .listener = try addr.listen(t.io, .{}), .replies = replies };
}

fn smtpConfig(p: *Peer, security: mail.Smtp.Security) mail.Smtp {
    return .{ .host = "127.0.0.1", .port = p.listener.socket.address.getPort(), .security = security, .timeout_ms = 2000 };
}

test "SMTP conversation sends envelope recipients and a terminated message" {
    var p = try smtpPeer(&.{ "250-test\r\n250 SIZE 100000\r\n", "250 ok\r\n", "250 ok\r\n", "250 ok\r\n", "354 go\r\n", "250 queued\r\n", "221 bye\r\n" });
    defer p.listener.deinit(t.io);
    var task = try t.io.concurrent(Peer.run, .{&p});
    defer _ = task.cancel(t.io) catch {};
    var smtp = smtpConfig(&p, .none);
    smtp.connection_allocator = t.allocator;
    var scratch: [16384]u8 = undefined;
    var bounded = std.heap.FixedBufferAllocator.init(&scratch);
    const mailer = mail.Mailer{ .transport = smtp.transport(), .from = from };
    try mailer.send(bounded.allocator(), t.io, Receipt{}, .{ .to = &ada, .bcc = &secret });
    try task.await(t.io);
    const seen = p.seenText();
    try t.expect(std.mem.startsWith(u8, seen, "EHLO localhost\r\nMAIL FROM:<app@example.test>\r\nRCPT TO:<ada@example.test>\r\nRCPT TO:<audit@example.test>\r\nDATA\r\n"));
    try t.expect(std.mem.endsWith(u8, seen, "\r\n.\r\nQUIT\r\n"));
    try t.expect(std.mem.indexOf(u8, seen, "audit@example.test>\r\nDATA") != null);
    try t.expectEqual(1, std.mem.count(u8, seen, "audit@"));
}

test "an accepted message succeeds when the server never answers QUIT" {
    var p = try smtpPeer(&.{ "250 test\r\n", "250 ok\r\n", "250 ok\r\n", "354 go\r\n", "250 queued\r\n" });
    p.hang = true;
    defer p.listener.deinit(t.io);
    var task = try t.io.concurrent(Peer.run, .{&p});
    defer _ = task.cancel(t.io) catch {};
    var smtp = smtpConfig(&p, .none);
    smtp.timeout_ms = 300;
    try smtp.transport().send(t.allocator, t.io, &.{ .from = from, .to = &ada, .subject = "x", .text = "x" });
}

test "a message without a final reply is reported as failed" {
    var p = try smtpPeer(&.{ "250 test\r\n", "250 ok\r\n", "250 ok\r\n", "354 go\r\n" });
    p.hang = true;
    defer p.listener.deinit(t.io);
    var task = try t.io.concurrent(Peer.run, .{&p});
    defer _ = task.cancel(t.io) catch {};
    var smtp = smtpConfig(&p, .none);
    smtp.timeout_ms = 300;
    try t.expectError(error.Timeout, smtp.transport().send(t.allocator, t.io, &.{ .from = from, .to = &ada, .subject = "x", .text = "x" }));
}

test "SMTP failures are classified and never downgrade STARTTLS" {
    {
        var p = try smtpPeer(&.{ "250 test\r\n", "221 bye\r\n" });
        defer p.listener.deinit(t.io);
        var task = try t.io.concurrent(Peer.run, .{&p});
        defer _ = task.cancel(t.io) catch {};
        var smtp = smtpConfig(&p, .starttls);
        try t.expectError(error.StartTlsUnavailable, smtp.transport().send(t.allocator, t.io, &.{ .from = from, .to = &ada, .subject = "x", .text = "x" }));
    }
    {
        var p = try smtpPeer(&.{ "250 test\r\n", "250 ok\r\n", "550 no such user\r\n", "250 reset\r\n", "221 bye\r\n" });
        defer p.listener.deinit(t.io);
        var task = try t.io.concurrent(Peer.run, .{&p});
        defer _ = task.cancel(t.io) catch {};
        var smtp = smtpConfig(&p, .none);
        try t.expectError(error.PermanentFailure, smtp.transport().send(t.allocator, t.io, &.{ .from = from, .to = &ada, .subject = "x", .text = "x" }));
        try t.expect(std.mem.indexOf(u8, p.seenText(), "DATA") == null);
    }
    {
        var p = try smtpPeer(&.{ "250 test\r\n", "451 try later\r\n", "221 bye\r\n" });
        defer p.listener.deinit(t.io);
        var task = try t.io.concurrent(Peer.run, .{&p});
        defer _ = task.cancel(t.io) catch {};
        var smtp = smtpConfig(&p, .none);
        try t.expectError(error.TemporaryFailure, smtp.transport().send(t.allocator, t.io, &.{ .from = from, .to = &ada, .subject = "x", .text = "x" }));
    }
    {
        var p = try smtpPeer(&.{});
        p.stall = true;
        defer p.listener.deinit(t.io);
        var task = try t.io.concurrent(Peer.run, .{&p});
        defer _ = task.cancel(t.io) catch {};
        var smtp = smtpConfig(&p, .none);
        smtp.timeout_ms = 100;
        try t.expectError(error.Timeout, smtp.transport().send(t.allocator, t.io, &.{ .from = from, .to = &ada, .subject = "x", .text = "x" }));
    }
    var smtp = mail.Smtp{ .host = "127.0.0.1", .security = .none, .username = "u", .password = "p" };
    try t.expectError(error.InsecureAuthentication, smtp.transport().send(t.allocator, t.io, &.{ .from = from, .to = &ada, .subject = "x", .text = "x" }));
}

test "live Mailpit delivery over plaintext, STARTTLS and implicit TLS" {
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const plain = env.get("BAZIG_TEST_SMTP_PORT") orelse return error.SkipZigTest;
    const implicit = env.get("BAZIG_TEST_SMTPS_PORT") orelse return error.MissingConfig;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "big.bin", .data = &repeat("bazig-attachment-", 4096) });
    const path = try tmp.dir.realPathFileAlloc(t.io, "big.bin", t.allocator);
    defer t.allocator.free(path);
    const cases = [_]struct { port: []const u8, security: mail.Smtp.Security, auth: bool, subject: []const u8 }{
        .{ .port = plain, .security = .none, .auth = false, .subject = "plain ✓" },
        .{ .port = plain, .security = .starttls, .auth = false, .subject = "starttls ✓" },
        .{ .port = implicit, .security = .tls, .auth = true, .subject = "implicit ✓" },
    };
    for (cases) |c| {
        var smtp = mail.Smtp{
            .host = "127.0.0.1",
            .port = try std.fmt.parseInt(u16, c.port, 10),
            .security = c.security,
            .ssl_mode = .require,
            .username = if (c.auth) "bazig" else null,
            .password = if (c.auth) "secret" else null,
        };
        try smtp.transport().send(t.allocator, t.io, &.{
            .from = from,
            .to = &ada,
            .cc = &.{.{ .email = "cc@example.test", .name = "Zoë" }},
            .bcc = &secret,
            .reply_to = &.{.{ .email = "reply@example.test" }},
            .subject = c.subject,
            .text = "Plain ünïcode\n.leading dot",
            .html = "<p>Hello</p>",
            .attachments = &.{.{ .filename = "big.bin", .source = .{ .path = path } }},
        });
    }
    var wrong = mail.Smtp{ .host = "127.0.0.1", .port = try std.fmt.parseInt(u16, implicit, 10), .security = .tls, .ssl_mode = .require, .username = "bazig", .password = "wrong" };
    try t.expectError(error.AuthenticationFailed, wrong.transport().send(t.allocator, t.io, &.{ .from = from, .to = &ada, .subject = "never", .text = "x" }));
}

fn named(name: []const u8, m: *const mail.Message) bool {
    return std.mem.indexOf(u8, m.subject, name) != null;
}

test "fake mail assertions cover counts, absence, recipients and content" {
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    try fake.expectNotSent(Welcome);
    try mailer.send(t.allocator, t.io, Welcome{ .name = "Ada" }, .{ .to = &ada, .bcc = &secret });
    try fake.expectSent(Welcome, 1);
    try fake.expectNotSent(Receipt);
    try fake.expectSentTo(Welcome, "audit@example.test");
    try t.expectError(error.TestExpectedSent, fake.expectSentTo(Welcome, "bo@example.test"));
    try t.expectEqual(1, fake.countWhere(Welcome, "Ada", named));
    try t.expectEqual(0, fake.countWhere(Welcome, "Bo", named));
}
