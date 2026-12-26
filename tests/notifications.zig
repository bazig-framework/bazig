const std = @import("std");
const t = std.testing;
const Io = std.Io;
const Writer = Io.Writer;
const bazig = @import("bazig");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const auth = @import("bazig_auth");
const mail = @import("bazig_mail");
const queue = @import("bazig_queue");
const services = @import("bazig_services");
const notifications = @import("bazig_notifications");

const PublishedMail = struct {
    title: []const u8,
    pub const id = "mail.published";
    pub fn subject(m: PublishedMail, w: *Writer) Writer.Error!void {
        try w.print("New: {s}", .{m.title});
    }
    pub fn text(m: PublishedMail, w: *Writer) Writer.Error!void {
        try w.print("Read {s}", .{m.title});
    }
};

const Published = struct {
    article_id: i64,
    title: []const u8,

    pub const id = "article.published";
    pub const via = [_][]const u8{ "database", "mail", "audit" };
    pub fn toMail(n: Published, _: notifications.Recipient) PublishedMail {
        return .{ .title = n.title };
    }
};

const Audit = struct {
    seen: usize = 0,
    fail: ?anyerror = null,
    expected_locale: []const u8 = "en",
    last: [256]u8 = undefined,
    len: usize = 0,

    pub fn send(a: *Audit, _: std.mem.Allocator, _: Io, d: *const notifications.Delivery) !void {
        try t.expectEqualStrings(a.expected_locale, d.recipient.locale);
        if (a.fail) |err| return err;
        a.seen += 1;
        a.len = d.data.len;
        @memcpy(a.last[0..d.data.len], d.data);
    }
};

const from: mail.Address = .{ .email = "app@example.test" };
const ada: notifications.Recipient = .{ .id = 7, .email = .{ .email = "ada@example.test" } };

test "dispatch fans out to every channel, skips missing addresses and reports the first failure" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try migrate(raw.db());
    var clock = services.FakeClock.init(1000);
    var inbox = notifications.Inbox{ .conn = raw.db(), .clock = clock.clock() };
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    var audit = Audit{};
    const d = notifications.Dispatcher{
        .mailer = &mailer,
        .channels = &.{ inbox.channel(), .of("audit", Audit, &audit) },
    };
    try d.send(t.allocator, t.io, ada, Published{ .article_id = 1, .title = "Zig" });
    try t.expectEqual(1, fake.count(PublishedMail));
    try t.expectEqual(1, try inbox.unread(7));
    try t.expectEqualStrings("{\"article_id\":1,\"title\":\"Zig\"}", audit.last[0..audit.len]);

    audit.fail = error.AuditDown;
    try t.expectError(error.AuditDown, d.send(t.allocator, t.io, .{ .id = 8 }, Published{ .article_id = 2, .title = "Io" }));
    try t.expectEqual(1, try inbox.unread(8));
    try t.expectEqual(1, fake.count(PublishedMail));

    const bare = notifications.Dispatcher{ .channels = &.{inbox.channel()} };
    try t.expectError(error.UnknownChannel, bare.send(t.allocator, t.io, ada, Published{ .article_id = 3, .title = "x" }));
}

const Jobs = queue.Registry(.{notifications.Job(Published)});

test "notification locale reaches mail now and on retry, old jobs take the worker default" {
    const Notice = struct {
        pub const id = "local";
        pub const via = [_][]const u8{"mail"};
        pub fn toMail(_: @This(), r: notifications.Recipient) PublishedMail {
            return .{ .title = if (std.mem.eql(u8, r.locale, "fr")) "Bonjour" else "Hello" };
        }
    };
    const LocalJobs = queue.Registry(.{notifications.Job(Notice)});
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    var dispatcher = notifications.Dispatcher{ .mailer = &mailer, .default_locale = "fr" };
    var backend = queue.Fake.init(t.allocator, 4, 4096);
    defer backend.deinit();
    var recipient = ada;
    recipient.locale = "en";
    try dispatcher.send(t.allocator, t.io, recipient, Notice{});
    try t.expectEqualStrings("New: Hello", fake.sent.items[0].subject);
    try dispatcher.queue(LocalJobs, &backend, t.io, recipient, Notice{}, .{});
    try dispatcher.queue(LocalJobs, &backend, t.io, ada, Notice{}, .{});
    var ctx = queue.Context{ .io = t.io, .allocator = t.allocator, .ptr = &dispatcher };
    fake.failure = error.TemporaryFailure;
    try t.expectError(error.TemporaryFailure, LocalJobs.run(&ctx, backend.items.items[0].message));
    fake.failure = null;
    try LocalJobs.run(&ctx, backend.items.items[0].message);
    try t.expectEqualStrings("New: Hello", fake.sent.items[1].subject);
    dispatcher.default_locale = "en";
    try LocalJobs.run(&ctx, backend.items.items[1].message);
    try t.expectEqualStrings("New: Bonjour", fake.sent.items[2].subject);
    dispatcher.default_locale = "fr";
    try LocalJobs.run(&ctx, .{ .id = Notice.id, .version = 1, .bytes =
        \\{"notification":{},"recipient":{"id":7,"email":{"email":"ada@example.test"},"webhook":null},"channel":"mail","delivery":"legacy"}
    });
    try t.expectEqualStrings("New: Bonjour", fake.sent.items[3].subject);
    recipient.locale = "not a locale";
    try t.expectError(error.InvalidLocale, dispatcher.queue(LocalJobs, &backend, t.io, recipient, Notice{}, .{}));
    try t.expectEqual(2, backend.items.items.len);
}

test "queued delivery uses one job per channel so retries never repeat other channels" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try migrate(raw.db());
    var clock = services.FakeClock.init(1000);
    var inbox = notifications.Inbox{ .conn = raw.db(), .clock = clock.clock() };
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    var audit = Audit{ .fail = error.AuditDown, .expected_locale = "fr" };
    var d = notifications.Dispatcher{ .mailer = &mailer, .channels = &.{ inbox.channel(), .of("audit", Audit, &audit) }, .default_locale = "fr" };
    var backend = queue.Fake.init(t.allocator, 8, 8192);
    defer backend.deinit();
    try d.queue(Jobs, &backend, t.io, ada, Published{ .article_id = 1, .title = "Zig" }, .{ .queue = "notify" });
    try t.expectEqual(3, backend.count(notifications.Job(Published), "notify"));
    d.default_locale = "en";
    var ctx = queue.Context{ .io = t.io, .allocator = t.allocator, .ptr = &d };
    try Jobs.run(&ctx, backend.items.items[0].message);
    try Jobs.run(&ctx, backend.items.items[1].message);
    try t.expectError(error.AuditDown, Jobs.run(&ctx, backend.items.items[2].message));
    audit.fail = null;
    try Jobs.run(&ctx, backend.items.items[2].message);
    try t.expectEqual(1, try inbox.unread(7));
    try t.expectEqual(1, fake.count(PublishedMail));
    try t.expectEqual(1, audit.seen);
    try t.expectError(error.UnknownChannel, (notifications.Dispatcher{}).queue(Jobs, &backend, t.io, ada, Published{ .article_id = 1, .title = "x" }, .{}));
    try t.expectEqual(3, backend.items.items.len);
}

test "mail notices queue without a mailer and report MissingMailer only when sending to an email" {
    const MailOnly = struct {
        title: []const u8,
        pub const id = "mail.only";
        pub const via = [_][]const u8{"mail"};
        pub fn toMail(n: @This(), _: notifications.Recipient) PublishedMail {
            return .{ .title = n.title };
        }
    };
    const MailJobs = queue.Registry(.{notifications.Job(MailOnly)});
    var d = notifications.Dispatcher{};
    var backend = queue.Fake.init(t.allocator, 4, 4096);
    defer backend.deinit();

    // Queueing works even without a mailer configured on the enqueueing process.
    try d.queue(MailJobs, &backend, t.io, ada, MailOnly{ .title = "Alert" }, .{});
    try t.expectEqual(1, backend.items.items.len);

    // Recipient without email skips mail without needing a mailer.
    try d.send(t.allocator, t.io, .{ .id = 9 }, MailOnly{ .title = "NoEmail" });

    // Delivery to a recipient with an email reports MissingMailer.
    try t.expectError(error.MissingMailer, d.send(t.allocator, t.io, ada, MailOnly{ .title = "Alert" }));
    var ctx = queue.Context{ .io = t.io, .allocator = t.allocator, .ptr = &d };
    try t.expectError(error.MissingMailer, MailJobs.run(&ctx, backend.items.items[0].message));
}

test "dispatcher context reaches both app jobs and toMail" {
    const AppState = struct {
        base_url: []const u8,
        ran: usize = 0,
    };
    const WithState = struct {
        slug: []const u8,
        pub const id = "alert.with_state";
        pub const via = [_][]const u8{"mail"};
        pub fn toMail(n: @This(), _: notifications.Recipient, app: *const AppState) PublishedMail {
            _ = n;
            return .{ .title = app.base_url };
        }
    };
    const AppJob = struct {
        pub const id = "app.ping";
        pub const version = 1;
        pub const Payload = struct {};
        pub fn handle(ctx: *queue.Context, _: Payload) !void {
            ctx.state(notifications.Dispatcher).state(AppState).ran += 1;
        }
    };
    const MixedJobs = queue.Registry(.{ notifications.Job(WithState), AppJob });

    var app_state: AppState = .{ .base_url = "https://app.example" };
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    var d = notifications.Dispatcher{ .mailer = &mailer, .context = &app_state };
    var backend = queue.Fake.init(t.allocator, 4, 4096);
    defer backend.deinit();

    try d.queue(MixedJobs, &backend, t.io, ada, WithState{ .slug = "lost" }, .{});
    try MixedJobs.dispatch(&backend, AppJob, .{}, .{});

    var ctx = queue.Context{ .io = t.io, .allocator = t.allocator, .ptr = &d };
    try MixedJobs.run(&ctx, backend.items.items[0].message);
    try MixedJobs.run(&ctx, backend.items.items[1].message);
    try t.expectEqual(1, fake.count(PublishedMail));
    try t.expectEqualStrings("New: https://app.example", fake.sent.items[0].subject);
    try t.expectEqual(1, app_state.ran);
}

test "queueMany batches recipients across multi-row SQL inserts" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var buf: [512]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try db.migrate(raw.db(), t.allocator, &.{ queue.Sql.schema, notifications.Inbox.schema, notifications.Inbox.deliveries_schema }, .up, &w);
    var clock = services.FakeClock.init(1000);
    var inbox = notifications.Inbox{ .conn = raw.db(), .clock = clock.clock() };
    const Alert = struct {
        code: i64,
        pub const id = "alert.city";
        pub const via = [_][]const u8{"database"};
    };
    const AlertJobs = queue.Registry(.{notifications.Job(Alert)});
    const d = notifications.Dispatcher{ .channels = &.{inbox.channel()} };
    var q = queue.Sql{ .conn = raw.db(), .gpa = t.allocator, .io = t.io, .clock = clock.clock() };

    var recipients: [130]notifications.Recipient = undefined;
    for (&recipients, 0..) |*r, i| r.* = .{ .id = @intCast(i + 1) };
    try d.queueMany(AlertJobs, &q, t.io, t.allocator, &recipients, Alert{ .code = 42 }, .{ .queue = "alerts" });

    var rows = try raw.db().query("SELECT COUNT(*) FROM bazig_jobs WHERE queue_name = 'alerts'", &.{});
    defer rows.deinit();
    try t.expect(try rows.next());
    try t.expectEqual(@as(i64, 130), try rows.int(0));

    const once: queue.Options = .{ .unique = .{ .key = "storm", .ttl_ms = 60_000 } };
    try t.expectError(error.InvalidUnique, d.queueMany(AlertJobs, &q, t.io, t.allocator, &recipients, Alert{ .code = 42 }, once));
}

fn migrate(conn: db.Conn) !void {
    var out: [512]u8 = undefined;
    var w: Writer = .fixed(&out);
    try db.migrate(conn, t.allocator, &.{ notifications.Inbox.schema, notifications.Inbox.deliveries_schema }, .up, &w);
}

const Note = struct {
    n: i64,
    pub const id = "note";
    pub const via = [_][]const u8{"database"};
};

fn inboxExercise(conn: db.Conn) !void {
    try migrate(conn);
    var clock = services.FakeClock.init(1000);
    var inbox = notifications.Inbox{ .conn = conn, .clock = clock.clock() };
    const d = notifications.Dispatcher{ .channels = &.{inbox.channel()} };
    for (1..6) |i| {
        try d.send(t.allocator, t.io, .{ .id = 1 }, Note{ .n = @intCast(i) });
        try clock.advance(10);
    }
    try d.send(t.allocator, t.io, .{ .id = 2 }, Note{ .n = 99 });
    try t.expectEqual(5, try inbox.unread(1));

    var first = try inbox.list(t.allocator, 1, .{ .limit = 2 });
    defer first.deinit();
    try t.expectEqual(2, first.items.len);
    try t.expectEqualStrings("{\"n\":5}", first.items[0].data);
    try t.expectEqualStrings("note", first.items[0].kind);
    var second = try inbox.list(t.allocator, 1, .{ .limit = 2, .before = first.next });
    defer second.deinit();
    try t.expectEqualStrings("{\"n\":3}", second.items[0].data);
    var last = try inbox.list(t.allocator, 1, .{ .limit = 2, .before = second.next });
    defer last.deinit();
    try t.expectEqual(1, last.items.len);
    try t.expect(last.next == null);

    var other = try inbox.list(t.allocator, 2, .{});
    defer other.deinit();
    const foreign = other.items[0].id;
    try t.expect(!try inbox.markRead(1, foreign));
    try t.expect(!try inbox.delete(1, foreign));
    try t.expect(try inbox.markRead(1, first.items[0].id));
    try t.expect(!try inbox.markRead(1, first.items[0].id));
    try t.expectEqual(4, try inbox.unread(1));
    var unread = try inbox.list(t.allocator, 1, .{ .unread_only = true });
    defer unread.deinit();
    try t.expectEqual(4, unread.items.len);
    try t.expect(unread.items[0].read_ms == null);
    try t.expect(try inbox.delete(1, first.items[1].id));
    try t.expectEqual(3, try inbox.markAllRead(1));
    try t.expectEqual(0, try inbox.unread(1));
    try t.expectEqual(1, try inbox.unread(2));

    try clock.advance(1000);
    try t.expectEqual(4, try inbox.prune(.{ .read_ms = 500, .all_ms = 10_000 }));
    try t.expectEqual(1, try inbox.unread(2));
    try clock.advance(10_000);
    try t.expectEqual(1, try inbox.prune(.{ .read_ms = 500, .all_ms = 10_000 }));

    for ([_][]const u8{ "a", "a", "b" }) |id| try d.deliver(t.allocator, t.io, .{ .id = 3 }, Note{ .n = 1 }, "database", id);
    try d.deliver(t.allocator, t.io, .{ .id = 4 }, Note{ .n = 1 }, "database", "a");
    try t.expectEqual(2, try inbox.unread(3));
    try t.expectEqual(1, try inbox.unread(4));
    // A rolled back delivery can be retried.
    {
        var tx = try conn.begin();
        defer tx.deinit();
        try d.deliver(t.allocator, t.io, .{ .id = 3 }, Note{ .n = 2 }, "database", "c");
    }
    try t.expectEqual(2, try inbox.unread(3));
    try d.deliver(t.allocator, t.io, .{ .id = 3 }, Note{ .n = 2 }, "database", "c");
    try t.expectEqual(3, try inbox.unread(3));
}

test "database inbox on SQLite" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try inboxExercise(raw.db());
}
test "database inbox on PostgreSQL" {
    try @import("live_db.zig").run(.postgres, "notifications", inboxExercise);
}
test "database inbox on MySQL" {
    try @import("live_db.zig").run(.mysql, "notifications", inboxExercise);
}

const Hook = struct {
    listener: Io.net.Server,
    status: []const u8,
    request: [4096]u8 = undefined,
    len: usize = 0,

    fn run(h: *Hook) anyerror!void {
        const stream = try h.listener.accept(t.io);
        defer stream.close(t.io);
        var rb: [4096]u8 = undefined;
        var wb: [256]u8 = undefined;
        var in = stream.reader(t.io, &rb);
        var out = stream.writer(t.io, &wb);
        var length: usize = 0;
        while (true) {
            const line = try in.interface.takeDelimiterInclusive('\n');
            @memcpy(h.request[h.len..][0..line.len], line);
            h.len += line.len;
            if (std.ascii.startsWithIgnoreCase(line, "content-length:")) length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " \r\n"), 10);
            if (line.len == 2) break;
        }
        try in.interface.readSliceAll(h.request[h.len..][0..length]);
        h.len += length;
        try out.interface.print("HTTP/1.1 {s}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n", .{h.status});
        try out.interface.flush();
    }
    fn header(h: *const Hook, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, h.request[0..h.len], "\r\n");
        while (lines.next()) |line| if (line.len > name.len and std.ascii.startsWithIgnoreCase(line, name) and line[name.len] == ':')
            return std.mem.trim(u8, line[name.len + 1 ..], " ");
        return null;
    }
    fn body(h: *const Hook) []const u8 {
        const req = h.request[0..h.len];
        return req[std.mem.indexOf(u8, req, "\r\n\r\n").? + 4 ..];
    }
};

fn hookUrl(buf: []u8, h: *Hook) ![]const u8 {
    return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}/hook", .{h.listener.socket.address.getPort()});
}

test "webhooks are signed, classified and refuse private targets by default" {
    var client: services.HttpClient = .{ .io = t.io, .allocator = t.allocator };
    defer client.deinit();
    const secret = "0123456789abcdef0123456789abcdef";
    var hooks = notifications.Webhooks{ .client = &client, .secret = secret, .allow_private = true, .timeout_ms = 2000 };
    const Hookable = struct {
        n: i64,
        pub const id = "hooked";
        pub const via = [_][]const u8{"webhook"};
    };
    const d = notifications.Dispatcher{ .channels = &.{hooks.channel()} };
    var url_buf: [64]u8 = undefined;
    {
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var h = Hook{ .listener = try addr.listen(t.io, .{}), .status = "204 No Content" };
        defer h.listener.deinit(t.io);
        var task = try t.io.concurrent(Hook.run, .{&h});
        defer _ = task.cancel(t.io) catch {};
        try d.send(t.allocator, t.io, .{ .id = 1, .webhook = try hookUrl(&url_buf, &h) }, Hookable{ .n = 4 });
        try task.await(t.io);
        const body = h.body();
        try t.expect(std.mem.indexOf(u8, body, "\"type\":\"hooked\"") != null);
        try t.expect(std.mem.indexOf(u8, body, "\"data\":{\"n\":4}") != null);
        const id = h.header("bazig-webhook-id").?;
        const stamp = h.header("bazig-webhook-timestamp").?;
        var mac: [32]u8 = undefined;
        var hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(secret);
        hmac.update(id);
        hmac.update(".");
        hmac.update(stamp);
        hmac.update(".");
        hmac.update(body);
        hmac.final(&mac);
        var expected: [67]u8 = undefined;
        _ = try std.fmt.bufPrint(&expected, "v1={s}", .{std.fmt.bytesToHex(mac, .lower)});
        try t.expectEqualStrings(&expected, h.header("bazig-webhook-signature").?);
    }
    for ([_]struct { status: []const u8, err: anyerror }{
        .{ .status = "503 Service Unavailable", .err = error.TemporaryFailure },
        .{ .status = "410 Gone", .err = error.PermanentFailure },
    }) |case| {
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var h = Hook{ .listener = try addr.listen(t.io, .{}), .status = case.status };
        defer h.listener.deinit(t.io);
        var task = try t.io.concurrent(Hook.run, .{&h});
        defer _ = task.cancel(t.io) catch {};
        try t.expectError(case.err, d.send(t.allocator, t.io, .{ .id = 1, .webhook = try hookUrl(&url_buf, &h) }, Hookable{ .n = 4 }));
    }
    hooks.allow_private = false;
    for ([_][]const u8{ "http://example.test/hook", "https://127.0.0.1/hook", "https://10.1.2.3/x", "https://localhost/x", "https://[::1]/x", "https://localhost./x", "https://hook.localhost./x", "https://2130706433/x", "https://127.1/x", "https://0x7f.1/x", "https://user:pw@example.test/x", "ftp://example.test/x" }) |url| {
        try t.expectError(error.ForbiddenWebhook, d.send(t.allocator, t.io, .{ .id = 1, .webhook = url }, Hookable{ .n = 4 }));
    }
    var weak = notifications.Webhooks{ .client = &client, .secret = "short" };
    try t.expectError(error.InvalidConfig, (notifications.Dispatcher{ .channels = &.{weak.channel()} }).send(t.allocator, t.io, .{ .id = 1, .webhook = "https://example.test/x" }, Hookable{ .n = 4 }));
}

/// Accepts every webhook and keeps its ID.
const Receiver = struct {
    listener: Io.net.Server,
    ids: [4][32]u8 = undefined,
    len: usize = 0,

    fn run(r: *Receiver) anyerror!void {
        while (true) {
            var h = Hook{ .listener = r.listener, .status = "204 No Content" };
            try h.run();
            @memcpy(&r.ids[r.len], h.header("bazig-webhook-id").?);
            r.len += 1;
        }
    }
};

const WebhookSweep = struct {
    raw: sqlite.Connection,
    clock: services.FakeClock,
    receiver: Receiver,
    server: Io.Future(anyerror!void),
    client: services.HttpClient,
    hooks: notifications.Webhooks,
    faulty: notifications.Faulty,
    channels: [1]notifications.Channel,
    dispatcher: notifications.Dispatcher,
    q: queue.Sql,

    const Paid = struct {
        order: i64,
        pub const id = "order.paid";
        pub const via = [_][]const u8{"webhook"};
    };
    const PaidJobs = queue.Registry(.{notifications.Job(Paid)});

    pub fn init(c: *WebhookSweep, faults: *bazig.testing.Faults) !void {
        c.raw = try .open(":memory:", .{});
        errdefer c.raw.close();
        var out: [512]u8 = undefined;
        var w: Writer = .fixed(&out);
        try db.migrate(c.raw.db(), t.allocator, &.{ queue.Sql.schema, queue.workers.schema }, .up, &w);
        c.clock = .init(1000);
        c.client = .{ .io = t.io, .allocator = t.allocator };
        errdefer c.client.deinit();
        c.hooks = .{ .client = &c.client, .secret = "0123456789abcdef0123456789abcdef", .allow_private = true, .timeout_ms = 2000 };
        c.faulty = .{ .inner = c.hooks.channel(), .faults = faults };
        c.channels = .{c.faulty.channel()};
        c.dispatcher = .{ .channels = &c.channels };
        c.q = .{ .conn = c.raw.db(), .gpa = t.allocator, .io = t.io, .clock = c.clock.clock() };
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        c.receiver = .{ .listener = try addr.listen(t.io, .{}) };
        errdefer c.receiver.listener.deinit(t.io);
        var url: [64]u8 = undefined;
        const target = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/hook", .{c.receiver.listener.socket.address.getPort()});
        try c.dispatcher.queue(PaidJobs, &c.q, t.io, .{ .id = 1, .webhook = target }, Paid{ .order = 9 }, .{});
        c.q.conn.faults = faults;
        c.server = try t.io.concurrent(Receiver.run, .{&c.receiver});
    }
    pub fn deinit(c: *WebhookSweep) void {
        c.server.cancel(t.io) catch {};
        c.receiver.listener.deinit(t.io);
        c.client.deinit();
        c.raw.close();
    }
    pub fn act(c: *WebhookSweep) !void {
        var worker = try queue.Worker(PaidJobs).init(c.q, &c.dispatcher, .{ .name = "hooks" });
        defer worker.deinit();
        try worker.run(.{ .stop_when_empty = true });
    }
    pub fn check(c: *WebhookSweep) !void {
        for (0..3) |_| {
            try c.clock.advance(120_000);
            try c.act();
        }
        if (try c.q.pending("default") != 0 or try c.q.failed("default") != 0) return error.JobStuck;
        c.server.cancel(t.io) catch |err| switch (err) {
            error.Canceled => {},
            else => return err,
        };
        if (c.receiver.len == 0) return error.WebhookLost;
        if (c.receiver.len > 2) return error.TooManyCopies;
        if (!std.mem.eql(u8, &c.receiver.ids[0], &c.receiver.ids[c.receiver.len - 1])) return error.UnrecognizableDuplicate;
    }
};

test "a queued webhook arrives through every fault and a repeat keeps its ID" {
    try bazig.testing.sweep(WebhookSweep, .{});
}

const IdentityJobs = queue.Registry(.{notifications.Identity.Job});
const key: [32]u8 = @splat(7);

test "Identity account page links work in both mail formats with and without translations" {
    const Lang = @import("bazig_i18n").Translator(@import("shipped").catalog);
    const lang = Lang{};
    const Identity = notifications.Identity;
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    var identity = Identity{
        .gpa = t.allocator,
        .io = t.io,
        .mailer = &mailer,
        .app_url = "https://app.example.test",
        .account_path = "settings",
    };
    const email = "ada@example.test";
    var msg = auth.Message{ .purpose = .verify_email, .token = @splat('a'), .len = email.len };
    @memcpy(msg.address[0..email.len], email);
    for ([_]auth.Purpose{ .verify_email, .reset_password, .change_email }) |purpose| {
        msg.purpose = purpose;
        for ([_]?Identity.Translations{ null, Identity.Translations.of(&lang, "Demo") }) |translations| {
            identity.translations = translations;
            try identity.notifier().send(msg);
            const sent = fake.find(Identity.Mail, email).?;
            try t.expect(std.mem.indexOf(u8, sent.text.?, "https://app.example.test/settings") != null);
            try t.expect(std.mem.indexOf(u8, sent.html.?, "href=\"https://app.example.test/settings\"") != null);
            if (translations != null) try t.expect(std.mem.indexOf(u8, sent.text.?, if (purpose == .verify_email) " 1440 minutes" else " 60 minutes") != null);
        }
    }

    // Confirmation links include ?code= when link_code is enabled, including for email change.
    identity.link_code = true;
    identity.account_path = null;
    identity.translations = null;
    msg.purpose = .change_email;
    try identity.notifier().send(msg);
    const linked = fake.find(Identity.Mail, email).?;
    const expected_code: [64]u8 = @splat('a');
    var expected_url: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&expected_url, "https://app.example.test/email-change?code={s}", .{&expected_code});
    var expected_href: [160]u8 = undefined;
    const href = try std.fmt.bufPrint(&expected_href, "href=\"{s}\"", .{url});
    try t.expect(std.mem.indexOf(u8, linked.text.?, url) != null);
    try t.expect(std.mem.indexOf(u8, linked.html.?, href) != null);
}

test "Identity translates immediate and retried codes and authenticates the recorded locale" {
    const Lang = @import("bazig_i18n").Translator(@import("shipped").catalog);
    const lang = Lang{};
    const Identity = notifications.Identity;
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    var identity = Identity{
        .gpa = t.allocator,
        .io = t.io,
        .mailer = &mailer,
        .app_url = "https://app.example.test",
        .translations = Identity.Translations.of(&lang, "Demo"),
    };
    const email = "ada@example.test";
    var msg = auth.Message{ .purpose = .verify_email, .token = @splat('a'), .len = email.len };
    @memcpy(msg.address[0..email.len], email);
    var local = identity.localized(lang.resolve("fr-CA").tag());
    try local.notifier().send(msg);
    const verify = fake.find(Identity.Mail, email).?;
    try t.expectEqualStrings("Vérifiez votre adresse e-mail pour Demo", verify.subject);
    try t.expect(std.mem.indexOf(u8, verify.text.?, "1440 minutes") != null);
    try t.expect(std.mem.indexOf(u8, verify.html.?, "https://app.example.test/verify") != null);

    var backend = queue.Fake.init(t.allocator, 2, 4096);
    defer backend.deinit();
    const durable = Identity.Durable.of(queue.Fake, &backend, key);
    identity.durable = &durable;
    local = identity.localized("fr");
    msg.purpose = .reset_password;
    try local.notifier().send(msg);
    const record = backend.items.items[0].message;
    try t.expect(std.mem.indexOf(u8, record.bytes, &msg.token) == null);
    var ctx = queue.Context{ .io = t.io, .allocator = t.allocator, .ptr = &identity };
    fake.failure = error.TemporaryFailure;
    try t.expectError(error.TemporaryFailure, IdentityJobs.run(&ctx, record));
    fake.failure = null;
    try IdentityJobs.run(&ctx, record);
    const reset = fake.find(Identity.Mail, email).?;
    try t.expectEqualStrings("Réinitialisez votre mot de passe Demo", reset.subject);
    try t.expect(std.mem.indexOf(u8, reset.text.?, "60 minutes") != null);
    try t.expect(std.mem.indexOf(u8, reset.html.?, &msg.token) != null);
    try t.expect(std.mem.indexOf(u8, reset.html.?, "https://app.example.test/reset") != null);

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var payload = try queue.Json.decode(Identity.Job.Payload, arena.allocator(), record.bytes);
    payload.locale = &@as([36]u8, @splat('x'));
    try t.expectError(error.InvalidPayload, IdentityJobs.sync(&ctx, Identity.Job, payload));
    payload.locale = "en";
    try t.expectError(error.AuthenticationFailed, IdentityJobs.sync(&ctx, Identity.Job, payload));
    payload.locale = null;
    try t.expectError(error.AuthenticationFailed, IdentityJobs.sync(&ctx, Identity.Job, payload));
    try t.expectEqual(2, fake.count(Identity.Mail));
    const first_id = reset.id;
    try IdentityJobs.run(&ctx, record);
    try t.expect(first_id.len > 0);
    try t.expectEqualStrings(first_id, fake.find(Identity.Mail, email).?.id);

    const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
    const nonce: [Aead.nonce_length]u8 = @splat(0);
    var encrypted: [64]u8 = undefined;
    var tag: [Aead.tag_length]u8 = undefined;
    Aead.encrypt(&encrypted, &tag, &msg.token, "bazig.identity.v1\x00reset_password\x00" ++ email, nonce, key);
    const hex = std.fmt.bytesToHex(nonce ++ encrypted ++ tag, .lower);
    const old = try queue.Json.encode(t.allocator, .{ .purpose = msg.purpose, .email = email, .sealed = &hex });
    defer t.allocator.free(old);
    ctx.ptr = &local;
    try IdentityJobs.run(&ctx, .{ .id = Identity.Job.id, .version = 1, .bytes = old });
    try t.expectEqualStrings("Reset your Demo password", fake.find(Identity.Mail, email).?.subject);
}

test "identity adapter keeps the notifier contract and seals codes in queue records" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    var out: [1024]u8 = undefined;
    var w: Writer = .fixed(&out);
    try db.migrate(raw.db(), t.allocator, &.{auth.schema}, .up, &w);
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    var identity = notifications.Identity{ .gpa = t.allocator, .io = t.io, .mailer = &mailer, .app_url = "https://app.example.test" };
    const store = auth.Store{ .conn = raw.db(), .io = t.io, .gpa = t.allocator, .notifier = identity.notifier() };
    _ = try store.register("ada", "ada@example.test", "correct horse battery", 0);
    const sent = fake.find(notifications.Identity.Mail, "ada@example.test") orelse return error.NotSent;
    try t.expect(std.mem.indexOf(u8, sent.html.?, "https://app.example.test/verify") != null);
    const code = codeFrom(sent.text.?);
    try t.expect(std.mem.indexOf(u8, sent.html.?, code) != null);
    try store.verifyEmail(code, 1);
    try t.expect(try store.isEmailVerified(1));

    var backend = queue.Fake.init(t.allocator, 4, 4096);
    defer backend.deinit();
    var durable = notifications.Identity.Durable.of(queue.Fake, &backend, key);
    identity.durable = &durable;
    try store.requestPasswordReset("ada@example.test", 2);
    try t.expectEqual(1, fake.count(notifications.Identity.Mail));
    try t.expectEqual(1, backend.count(notifications.Identity.Job, "mail"));
    const record = backend.items.items[0].message.bytes;
    var ctx = queue.Context{ .io = t.io, .allocator = t.allocator, .ptr = &identity };
    try IdentityJobs.run(&ctx, backend.items.items[0].message);
    const reset = fake.find(notifications.Identity.Mail, "ada@example.test").?;
    const reset_code = codeFrom(reset.text.?);
    try t.expect(std.mem.indexOf(u8, record, reset_code) == null);
    try t.expect(std.mem.indexOf(u8, reset.subject, "Reset") != null);
    try store.resetPassword(reset_code, "another long passphrase", 3);

    // A tampered or foreign record never sends.
    const tampered = try t.allocator.dupe(u8, record);
    defer t.allocator.free(tampered);
    const at = std.mem.indexOf(u8, tampered, "\"sealed\":\"").? + 12;
    tampered[at] = if (tampered[at] == 'a') 'b' else 'a';
    try t.expectError(error.AuthenticationFailed, IdentityJobs.run(&ctx, .{ .id = notifications.Identity.Job.id, .version = 1, .bytes = tampered }));
    try t.expectEqual(2, fake.count(notifications.Identity.Mail));
}

fn codeFrom(text: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, text, " \r\n");
    while (it.next()) |word| if (word.len == 64) return word;
    return "";
}

fn about(article_id: i64, n: Published) bool {
    return n.article_id == article_id;
}

test "fake channels record deliveries for assertions" {
    var fake = mail.Fake.init(t.allocator, .{});
    defer fake.deinit();
    const mailer = mail.Mailer{ .transport = fake.transport(), .from = from };
    var database = notifications.Fake.init(t.allocator, "database", 4);
    defer database.deinit();
    var audit = notifications.Fake.init(t.allocator, "audit", 4);
    defer audit.deinit();
    const d = notifications.Dispatcher{ .mailer = &mailer, .channels = &.{ database.channel(), audit.channel() } };
    try database.expectNotSent(Published);
    try d.send(t.allocator, t.io, ada, Published{ .article_id = 5, .title = "Zig" });
    try database.expectSent(Published, 1);
    try audit.expectSentTo(Published, 7);
    try t.expectError(error.TestExpectedSent, audit.expectSentTo(Published, 8));
    try t.expectEqual(1, try database.countWhere(Published, @as(i64, 5), about));
    try t.expectEqual(0, try database.countWhere(Published, @as(i64, 6), about));
    try fake.expectSentTo(PublishedMail, "ada@example.test");
    audit.failure = error.AuditDown;
    try t.expectError(error.AuditDown, d.send(t.allocator, t.io, ada, Published{ .article_id = 6, .title = "Io" }));
    try audit.expectSent(Published, 1);
}
