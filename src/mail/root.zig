//! Messages borrow every slice; transports copy what they keep.
const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const bazig = @import("bazig");
const jobs = @import("bazig_queue");
const correlation = @import("bazig_services").correlation;

pub const Smtp = @import("smtp.zig");
pub const Faulty = @import("faulty.zig");
/// HTML-escape untrusted text inside a mailable's `html` with `{f}`.
pub const escape = bazig.escape;

pub const Address = struct { email: Bytes, name: ?Bytes = null };

pub const Attachment = struct {
    filename: Bytes,
    content_type: Bytes = "application/octet-stream",
    source: union(enum) { bytes: Bytes, path: Bytes, reader: *Io.Reader },
};

pub const Limits = struct {
    max_recipients: u16 = 100,
    max_body_bytes: usize = 4 << 20,
    max_attachments: u16 = 32,
    max_attachment_bytes: u64 = 25 << 20,
};

pub const Message = struct {
    from: Address,
    to: []const Address,
    cc: []const Address = &.{},
    /// Envelope only: never written to headers.
    bcc: []const Address = &.{},
    reply_to: []const Address = &.{},
    subject: Bytes,
    text: ?Bytes = null,
    html: ?Bytes = null,
    attachments: []const Attachment = &.{},
    tag: Bytes = "",
    correlation_id: Bytes = "",
    /// Messages with the same ID get the same Message-ID header. Empty picks a random one per send.
    id: Bytes = "",

    pub fn recipients(m: Message) usize {
        return m.to.len + m.cc.len + m.bcc.len;
    }

    pub fn validate(m: Message, l: Limits) !void {
        if (m.recipients() == 0) return error.InvalidAddress;
        if (m.recipients() > l.max_recipients) return error.TooManyRecipients;
        try checkAddress(m.from);
        for ([_][]const Address{ m.to, m.cc, m.bcc, m.reply_to }) |list| for (list) |a| try checkAddress(a);
        if (m.subject.len > 900) return error.InvalidHeader;
        if (m.correlation_id.len > 0 and !correlation.valid(m.correlation_id)) return error.InvalidHeader;
        try checkText(m.subject);
        if (m.text == null and m.html == null) return error.EmptyBody;
        for ([_]?Bytes{ m.text, m.html }) |body| if (body) |b| if (b.len > l.max_body_bytes) return error.BodyTooLarge;
        if (m.attachments.len > l.max_attachments) return error.TooManyAttachments;
        for (m.attachments) |a| {
            if (a.filename.len == 0 or a.filename.len > 255) return error.InvalidHeader;
            try checkText(a.filename);
            const slash = std.mem.indexOfScalar(u8, a.content_type, '/') orelse return error.InvalidHeader;
            if (!isToken(a.content_type[0..slash]) or !isToken(a.content_type[slash + 1 ..])) return error.InvalidHeader;
        }
    }
};

fn checkAddress(a: Address) !void {
    const e = a.email;
    const at = std.mem.lastIndexOfScalar(u8, e, '@') orelse return error.InvalidAddress;
    if (e.len > 254 or at == 0 or at + 1 == e.len) return error.InvalidAddress;
    for (e) |c| if (c <= ' ' or c >= 0x7f or std.mem.indexOfScalar(u8, "<>()[]\\,;:\"", c) != null) return error.InvalidAddress;
    if (a.name) |n| {
        if (n.len > 256) return error.InvalidAddress;
        checkText(n) catch return error.InvalidAddress;
    }
}

/// Header text must be UTF-8 without control characters, which rules out CR/LF injection.
fn checkText(s: Bytes) !void {
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidHeader;
    for (s) |c| if (c < ' ' or c == 0x7f) return error.InvalidHeader;
}

fn isToken(s: Bytes) bool {
    if (s.len == 0 or s.len > 127) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    return true;
}

/// Implementations must not retain `msg` or its slices after returning.
pub const Transport = struct {
    ptr: *anyopaque,
    sendFn: *const fn (*anyopaque, Allocator, Io, *const Message) anyerror!void,

    pub fn send(t: Transport, gpa: Allocator, io: Io, msg: *const Message) anyerror!void {
        return t.sendFn(t.ptr, gpa, io, msg);
    }

    pub fn of(comptime T: type, self: *T) Transport {
        return .{ .ptr = self, .sendFn = struct {
            fn send(p: *anyopaque, gpa: Allocator, io: Io, msg: *const Message) anyerror!void {
                const s: *T = @ptrCast(@alignCast(p));
                return s.send(gpa, io, msg);
            }
        }.send };
    }
};

pub const Encode = struct {
    now_s: ?i64 = null,
    seed: ?u64 = null,
    limits: Limits = .{},
};

pub fn write(io: Io, w: *Writer, msg: Message, opt: Encode) !void {
    try msg.validate(opt.limits);
    var random: [24]u8 = undefined;
    if (opt.seed) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        prng.random().bytes(&random);
    } else io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    // "=_" never occurs in quoted-printable or base64 output, so it cannot collide with content.
    const boundary = "=_bz" ++ hex[0..20].*;
    var message_id = hex[20..].*;
    if (msg.id.len > 0) {
        // Hashing makes any ID safe in a header and keeps it private.
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(msg.id, &digest, .{});
        message_id = std.fmt.bytesToHex(digest, .lower)[0..message_id.len].*;
    }

    try writeDate(w, opt.now_s orelse Io.Clock.real.now(io).toSeconds());
    try addresses(w, "From", &.{msg.from});
    try addresses(w, "To", msg.to);
    try addresses(w, "Cc", msg.cc);
    try addresses(w, "Reply-To", msg.reply_to);
    try w.writeAll("Subject: ");
    try phrase(w, msg.subject, false);
    const domain = msg.from.email[std.mem.lastIndexOfScalar(u8, msg.from.email, '@').? + 1 ..];
    try w.print("\r\nMessage-ID: <{s}@{s}>\r\n", .{ message_id, domain });
    if (msg.correlation_id.len > 0) try w.print("X-Correlation-ID: {s}\r\n", .{msg.correlation_id});
    try w.writeAll("MIME-Version: 1.0\r\n");

    const mixed = msg.attachments.len > 0;
    if (mixed) try w.print("Content-Type: multipart/mixed; boundary=\"{s}m\"\r\n\r\n--{s}m\r\n", .{ boundary, boundary });
    if (msg.text != null and msg.html != null) {
        try w.print("Content-Type: multipart/alternative; boundary=\"{s}a\"\r\n\r\n--{s}a\r\n", .{ boundary, boundary });
        try part(w, "plain", msg.text.?);
        try w.print("--{s}a\r\n", .{boundary});
        try part(w, "html", msg.html.?);
        try w.print("--{s}a--\r\n", .{boundary});
    } else if (msg.text) |text| try part(w, "plain", text) else try part(w, "html", msg.html.?);
    if (!mixed) return;
    for (msg.attachments) |a| {
        try w.print("--{s}m\r\nContent-Type: {s}\r\nContent-Transfer-Encoding: base64\r\nContent-Disposition: attachment; ", .{ boundary, a.content_type });
        try filename(w, a.filename);
        try w.writeAll("\r\n\r\n");
        switch (a.source) {
            .bytes => |b| {
                var r: Io.Reader = .fixed(b);
                try base64(&r, w, opt.limits.max_attachment_bytes);
            },
            .reader => |r| try base64(r, w, opt.limits.max_attachment_bytes),
            .path => |path| {
                const file = try Io.Dir.cwd().openFile(io, path, .{});
                defer file.close(io);
                var buf: [4096]u8 = undefined;
                var fr = file.reader(io, &buf);
                base64(&fr.interface, w, opt.limits.max_attachment_bytes) catch |err| switch (err) {
                    error.ReadFailed => return fr.err orelse err,
                    else => return err,
                };
            },
        }
    }
    try w.print("--{s}m--\r\n", .{boundary});
}

fn writeDate(w: *Writer, secs: i64) !void {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(secs, 0)) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const weekdays = [_]Bytes{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_]Bytes{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    try w.print("Date: {s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} +0000\r\n", .{
        weekdays[day.day % 7], md.day_index + 1,        months[md.month.numeric() - 1], yd.year,
        ds.getHoursIntoDay(),  ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

fn addresses(w: *Writer, name: Bytes, list: []const Address) !void {
    if (list.len == 0) return;
    try w.print("{s}: ", .{name});
    for (list, 0..) |a, i| {
        if (i > 0) try w.writeAll(",\r\n ");
        if (a.name) |n| if (n.len > 0) {
            try phrase(w, n, true);
            try w.writeByte(' ');
        };
        try w.print("<{s}>", .{a.email});
    }
    try w.writeAll("\r\n");
}

fn phrase(w: *Writer, s: Bytes, quote: bool) !void {
    const ascii = for (s) |c| {
        if (c < ' ' or c > '~') break false;
    } else std.mem.indexOf(u8, s, "=?") == null;
    if (ascii) {
        if (!quote) return w.writeAll(s);
        try w.writeByte('"');
        for (s) |c| {
            if (c == '"' or c == '\\') try w.writeByte('\\');
            try w.writeByte(c);
        }
        return w.writeByte('"');
    }
    var i: usize = 0;
    while (i < s.len) {
        var end = @min(i + 45, s.len);
        while (end < s.len and s[end] & 0xc0 == 0x80) end -= 1;
        if (i > 0) try w.writeAll("\r\n ");
        var buf: [60]u8 = undefined;
        try w.print("=?UTF-8?B?{s}?=", .{std.base64.standard.Encoder.encode(&buf, s[i..end])});
        i = end;
    }
}

fn filename(w: *Writer, name: Bytes) !void {
    const plain = for (name) |c| {
        if (c < ' ' or c > '~' or c == '"' or c == '\\' or c == '%') break false;
    } else true;
    if (plain) return w.print("filename=\"{s}\"", .{name});
    try w.writeAll("filename*=UTF-8''");
    for (name) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$&+-.^_`|~", c) != null)
            try w.writeByte(c)
        else
            try w.print("%{X:0>2}", .{c});
    }
}

fn part(w: *Writer, subtype: Bytes, body: Bytes) !void {
    try w.print("Content-Type: text/{s}; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n", .{subtype});
    try quotedPrintable(w, body);
}

fn quotedPrintable(w: *Writer, body: Bytes) !void {
    var col: usize = 0;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        if (c == '\n' or (c == '\r' and i + 1 < body.len and body[i + 1] == '\n')) {
            if (c == '\r') i += 1;
            try w.writeAll("\r\n");
            col = 0;
            continue;
        }
        if (col >= 72) {
            try w.writeAll("=\r\n");
            col = 0;
        }
        const eol = i + 1 == body.len or body[i + 1] == '\n' or body[i + 1] == '\r';
        const literal = (c > ' ' and c <= '~' and c != '=' and !(c == '.' and col == 0)) or
            ((c == ' ' or c == '\t') and !eol);
        if (literal) {
            try w.writeByte(c);
            col += 1;
        } else {
            try w.print("={X:0>2}", .{c});
            col += 3;
        }
    }
    if (col != 0 or body.len == 0) try w.writeAll("\r\n");
}

fn base64(r: *Io.Reader, w: *Writer, max: u64) !void {
    var raw: [57]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = try r.readSliceShort(&raw);
        total += n;
        if (total > max) return error.AttachmentTooLarge;
        if (n > 0) {
            var out: [76]u8 = undefined;
            try w.print("{s}\r\n", .{std.base64.standard.Encoder.encode(&out, raw[0..n])});
        }
        if (n < raw.len) return;
    }
}

pub const Envelope = struct {
    to: []const Address,
    cc: []const Address = &.{},
    bcc: []const Address = &.{},
    reply_to: []const Address = &.{},
    correlation_id: Bytes = "",
    /// Keep it the same when retrying a message, and unique otherwise. See `Message.id`.
    id: Bytes = "",
};

pub const Layout = struct {
    pub const Fn = *const fn (w: *Writer, subject: Bytes, body: Bytes) Writer.Error!void;
    /// `subject` is raw text and must be escaped; `body` is the mailable's HTML.
    html: Fn = defaultHtml,
    text: Fn = defaultText,

    fn defaultHtml(w: *Writer, subject: Bytes, body: Bytes) Writer.Error!void {
        try w.print("<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>{f}</title></head>\n<body>\n{s}\n</body></html>\n", .{ escape(subject), body });
    }
    fn defaultText(w: *Writer, _: Bytes, body: Bytes) Writer.Error!void {
        try w.writeAll(body);
    }
};

pub const Mailer = struct {
    transport: Transport,
    from: Address,
    layout: Layout = .{},
    limits: Limits = .{},

    pub fn send(m: *const Mailer, gpa: Allocator, io: Io, mailable: anytype, env: Envelope) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const msg = try m.render(arena.allocator(), mailable, env);
        try m.transport.send(gpa, io, &msg);
    }

    /// Without `env.id`, a `backend` that has an `io` field gets a random ID that every retry reuses.
    pub fn queue(m: *const Mailer, comptime Jobs: type, backend: anytype, mailable: anytype, env: Envelope, opt: jobs.Options) !void {
        var arena = std.heap.ArenaAllocator.init(backend.gpa);
        defer arena.deinit();
        _ = try m.render(arena.allocator(), mailable, env);
        var options = opt;
        if (options.correlation_id.len == 0) options.correlation_id = env.correlation_id;
        var hex: [32]u8 = undefined;
        var id = env.id;
        const Backend = switch (@typeInfo(@TypeOf(backend))) {
            .pointer => |p| p.child,
            else => @TypeOf(backend),
        };
        if (@hasField(Backend, "io") and id.len == 0) {
            var random: [16]u8 = undefined;
            backend.io.random(&random);
            hex = std.fmt.bytesToHex(random, .lower);
            id = &hex;
        }
        try Jobs.dispatch(backend, Job(@TypeOf(mailable)), .{ .mail = mailable, .to = env.to, .cc = env.cc, .bcc = env.bcc, .reply_to = env.reply_to, .id = id }, options);
    }

    /// Render into `a`, which owns every returned slice.
    pub fn render(m: *const Mailer, a: Allocator, mailable: anytype, env: Envelope) !Message {
        const M = @TypeOf(mailable);
        comptime check(M);
        const subject = try capture(a, M.subject, mailable);
        var html: ?Bytes = null;
        var plain: Bytes = undefined;
        if (@hasDecl(M, "html")) {
            const body = try capture(a, M.html, mailable);
            html = try wrap(a, m.layout.html, subject, body);
            plain = if (@hasDecl(M, "text")) try capture(a, M.text, mailable) else try visibleText(a, body);
        } else plain = try capture(a, M.text, mailable);
        const msg: Message = .{
            .from = m.from,
            .to = env.to,
            .cc = env.cc,
            .bcc = env.bcc,
            .reply_to = env.reply_to,
            .subject = subject,
            .text = try wrap(a, m.layout.text, subject, plain),
            .html = html,
            .attachments = if (@hasDecl(M, "attachments")) mailable.attachments() else &.{},
            .tag = M.id,
            .correlation_id = env.correlation_id,
            .id = env.id,
        };
        try msg.validate(m.limits);
        return msg;
    }
};

fn check(comptime M: type) void {
    if (!jobs.validName(M.id)) @compileError("mailable ID must be a valid queue job ID");
    if (!@hasDecl(M, "html") and !@hasDecl(M, "text")) @compileError("mailable needs html or text");
}

fn capture(a: Allocator, comptime f: anytype, value: anytype) ![]u8 {
    var w: Writer.Allocating = .init(a);
    errdefer w.deinit();
    f(value, &w.writer) catch |err| {
        if (@as(anyerror, err) == error.WriteFailed) return error.OutOfMemory;
        return err;
    };
    return w.toOwnedSlice();
}

fn wrap(a: Allocator, f: Layout.Fn, subject: Bytes, body: Bytes) ![]u8 {
    var w: Writer.Allocating = .init(a);
    errdefer w.deinit();
    f(&w.writer, subject, body) catch return error.OutOfMemory;
    return w.toOwnedSlice();
}

fn visibleText(a: Allocator, html: Bytes) ![]u8 {
    var text: Writer.Allocating = .init(a);
    errdefer text.deinit();
    var sink: Writer.Discarding = .init(&.{});
    bazig.html.sanitize(&sink.writer, &text.writer, html) catch return error.OutOfMemory;
    return text.toOwnedSlice();
}

pub fn Job(comptime M: type) type {
    comptime check(M);
    return struct {
        pub const id = M.id;
        pub const version = if (@hasDecl(M, "version")) M.version else 1;
        pub const Payload = struct {
            mail: M,
            to: []const Address,
            cc: []const Address = &.{},
            bcc: []const Address = &.{},
            reply_to: []const Address = &.{},
            id: Bytes = "",
        };
        pub fn handle(ctx: *jobs.Context, p: Payload) !void {
            try ctx.state(Mailer).send(ctx.allocator, ctx.io, p.mail, .{ .to = p.to, .cc = p.cc, .bcc = p.bcc, .reply_to = p.reply_to, .correlation_id = ctx.correlation_id, .id = p.id });
        }
    };
}

/// Records copies of sent messages for assertions. Not thread-safe.
pub const Fake = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    capacity: usize,
    sent: std.ArrayList(Message) = .empty,
    failure: ?anyerror = null,

    pub fn init(gpa: Allocator, opt: struct { capacity: usize = 1024 }) Fake {
        return .{ .gpa = gpa, .arena = .init(gpa), .capacity = opt.capacity };
    }
    pub fn deinit(f: *Fake) void {
        f.sent.deinit(f.gpa);
        f.arena.deinit();
        f.* = undefined;
    }
    pub fn transport(f: *Fake) Transport {
        return .of(Fake, f);
    }

    pub fn send(f: *Fake, _: Allocator, _: Io, msg: *const Message) !void {
        if (f.failure) |err| return err;
        if (f.sent.items.len >= f.capacity) return error.MailboxFull;
        try f.sent.ensureUnusedCapacity(f.gpa, 1);
        const a = f.arena.allocator();
        var copy = msg.*;
        inline for (.{ "to", "cc", "bcc", "reply_to" }) |field| {
            const list = try a.dupe(Address, @field(msg, field));
            for (list) |*addr| addr.* = .{ .email = try a.dupe(u8, addr.email), .name = if (addr.name) |n| try a.dupe(u8, n) else null };
            @field(copy, field) = list;
        }
        copy.from = .{ .email = try a.dupe(u8, msg.from.email), .name = if (msg.from.name) |n| try a.dupe(u8, n) else null };
        copy.subject = try a.dupe(u8, msg.subject);
        copy.tag = try a.dupe(u8, msg.tag);
        copy.correlation_id = try a.dupe(u8, msg.correlation_id);
        copy.id = try a.dupe(u8, msg.id);
        if (msg.text) |s| copy.text = try a.dupe(u8, s);
        if (msg.html) |s| copy.html = try a.dupe(u8, s);
        const files = try a.dupe(Attachment, msg.attachments);
        for (files) |*file| file.* = .{
            .filename = try a.dupe(u8, file.filename),
            .content_type = try a.dupe(u8, file.content_type),
            .source = .{ .bytes = if (file.source == .bytes) try a.dupe(u8, file.source.bytes) else "" },
        };
        copy.attachments = files;
        f.sent.appendAssumeCapacity(copy);
    }

    pub fn count(f: *const Fake, comptime M: type) usize {
        var n: usize = 0;
        for (f.sent.items) |m| n += @intFromBool(std.mem.eql(u8, m.tag, M.id));
        return n;
    }

    pub fn countWhere(f: *const Fake, comptime M: type, context: anytype, pred: anytype) usize {
        var n: usize = 0;
        for (f.sent.items) |*m| n += @intFromBool(std.mem.eql(u8, m.tag, M.id) and pred(context, m));
        return n;
    }

    pub fn expectSent(f: *const Fake, comptime M: type, expected: usize) !void {
        try std.testing.expectEqual(expected, f.count(M));
    }
    pub fn expectNotSent(f: *const Fake, comptime M: type) !void {
        try f.expectSent(M, 0);
    }
    pub fn expectSentTo(f: *const Fake, comptime M: type, email: Bytes) !void {
        if (f.find(M, email) != null) return;
        std.debug.print("expected {s} sent to {s}\n", .{ M.id, email });
        return error.TestExpectedSent;
    }

    /// The pointer is valid until the next `send`, its slices until `deinit`.
    pub fn find(f: *const Fake, comptime M: type, email: Bytes) ?*const Message {
        var i = f.sent.items.len;
        while (i > 0) {
            i -= 1;
            const m = &f.sent.items[i];
            if (!std.mem.eql(u8, m.tag, M.id)) continue;
            for ([_][]const Address{ m.to, m.cc, m.bcc }) |list| for (list) |a| if (std.ascii.eqlIgnoreCase(a.email, email)) return m;
        }
        return null;
    }
};

/// Addresses, subjects and bodies can carry personal data or secrets, so they are never logged.
pub const Log = struct {
    out: *Writer,

    pub fn transport(l: *Log) Transport {
        return .of(Log, l);
    }
    pub fn send(l: *Log, _: Allocator, _: Io, msg: *const Message) !void {
        try l.out.print("mail {s} recipients={d} attachments={d}\n", .{ if (msg.tag.len > 0) msg.tag else "-", msg.recipients(), msg.attachments.len });
        try l.out.flush();
    }
};

/// Writes each message to `<seconds>-<random>.eml` in `dir` atomically.
pub const File = struct {
    dir: Io.Dir,
    limits: Limits = .{},

    pub fn transport(f: *File) Transport {
        return .of(File, f);
    }
    pub fn send(f: *File, _: Allocator, io: Io, msg: *const Message) !void {
        var random: [8]u8 = undefined;
        io.random(&random);
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "{d}-{s}.eml", .{ Io.Clock.real.now(io).toSeconds(), std.fmt.bytesToHex(random, .lower) });
        var tmp = try f.dir.createFileAtomic(io, name, .{ .replace = true });
        defer tmp.deinit(io);
        var buf: [4096]u8 = undefined;
        var w = tmp.file.writer(io, &buf);
        write(io, &w.interface, msg.*, .{ .limits = f.limits }) catch |err| switch (err) {
            error.WriteFailed => return w.err orelse err,
            else => return err,
        };
        w.interface.flush() catch |err| return w.err orelse err;
        try tmp.replace(io);
    }
};
