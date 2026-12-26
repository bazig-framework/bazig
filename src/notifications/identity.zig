//! Safe to call from concurrent HTTP workers when the mailer transport, the allocator and the
//! durable backend are.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const Bytes = []const u8;
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const auth = @import("bazig_auth");
const mail = @import("bazig_mail");
const jobs = @import("bazig_queue");
const services = @import("bazig_services");
const i18n = @import("bazig_i18n");
const Identity = @This();

gpa: Allocator,
io: Io,
mailer: *const mail.Mailer,
/// Base application URL used in links.
app_url: Bytes,
account_path: ?Bytes = null,
/// Append `?code=<token>` to confirmation links (the target page should still require a POST
/// confirmation click so automated mail scanners cannot consume the token).
link_code: bool = false,
durable: ?*const Durable = null,
translations: ?Translations = null,
locale: ?Bytes = null,

/// The tag and shared services must outlive the notifier call.
pub fn localized(self: *const Identity, tag: Bytes) Identity {
    var copy = self.*;
    copy.locale = tag;
    return copy;
}

fn defaultLocale(self: *const Identity) Bytes {
    return if (self.translations) |tr| tr.default_locale else "en";
}

pub fn notifier(self: *Identity) auth.Notifier {
    return .{ .ptr = self, .sendFn = send };
}

fn send(ptr: *anyopaque, msg: auth.Message) anyerror!void {
    const self: *Identity = @ptrCast(@alignCast(ptr));
    const tag = self.locale orelse self.defaultLocale();
    if (i18n.tags.canonical(tag) == null) return error.InvalidLocale;
    if (self.durable) |d| return d.enqueue(self.gpa, self.io, msg, tag);
    try self.deliver(self.gpa, msg.purpose, msg.email(), &msg.token, tag, "");
}

fn deliver(self: *const Identity, gpa: Allocator, purpose: auth.Purpose, email: Bytes, code: Bytes, tag: Bytes, id: Bytes) !void {
    const content = if (self.translations) |tr| tr.render(tr.ptr, tag, tr.app, purpose, code) else null;
    const message = Mail{
        .purpose = purpose,
        .code = code,
        .app_url = self.app_url,
        .account_path = self.account_path,
        .link_code = self.link_code,
        .content = content,
    };
    try self.mailer.send(gpa, self.io, message, .{ .to = &.{.{ .email = email }}, .id = id });
}

const Content = struct { subject: i18n.Message, body: i18n.Message };

/// Borrows a read-only application translator and name for the lifetime of the adapter.
pub const Translations = struct {
    ptr: *const anyopaque,
    app: Bytes,
    default_locale: Bytes,
    render: *const fn (*const anyopaque, Bytes, Bytes, auth.Purpose, Bytes) Content,

    pub fn of(lang: anytype, app_name: Bytes) Translations {
        return .{ .ptr = lang, .app = app_name, .default_locale = lang.default().tag(), .render = struct {
            fn render(ptr: *const anyopaque, tag: Bytes, app: Bytes, purpose: auth.Purpose, code: Bytes) Content {
                const translator: *const @TypeOf(lang.*) = @ptrCast(@alignCast(ptr));
                const l = translator.resolve(tag);
                return switch (purpose) {
                    .verify_email, .change_email => .{
                        .subject = translator.t(l, "auth.mail.verify.subject", .{ .app = app }),
                        .body = translator.t(l, "auth.mail.verify.body", .{ .code = code, .minutes = @as(u32, if (purpose == .verify_email) 1440 else 60) }),
                    },
                    .reset_password => .{
                        .subject = translator.t(l, "auth.mail.reset.subject", .{ .app = app }),
                        .body = translator.t(l, "auth.mail.reset.body", .{ .code = code, .minutes = 60 }),
                    },
                };
            }
        }.render };
    }
};

/// It carries the code, so never queue it with `mail.Job`.
pub const Mail = struct {
    purpose: auth.Purpose,
    code: Bytes,
    app_url: Bytes,
    account_path: ?Bytes = null,
    link_code: bool = false,
    content: ?Content = null,

    pub const id = "auth.identity";
    pub fn subject(m: Mail, w: *Writer) Writer.Error!void {
        if (m.content) |c| return c.subject.format(w);
        try w.writeAll(switch (m.purpose) {
            .verify_email => "Verify your email address",
            .reset_password => "Reset your password",
            .change_email => "Confirm your new email address",
        });
    }
    pub fn text(m: Mail, w: *Writer) Writer.Error!void {
        if (m.content) |c| {
            try w.print("{f}\n\n", .{c.body});
            try m.writeUrl(w, false);
            return w.writeByte('\n');
        }
        try w.print("Your {s} code is:\n\n{s}\n\nEnter it at ", .{ m.noun(), m.code });
        try m.writeUrl(w, false);
        try w.print(". It expires in {s}.\nIf you did not ask for this, ignore this email.\n", .{m.expiry()});
    }
    pub fn html(m: Mail, w: *Writer) Writer.Error!void {
        if (m.content) |c| {
            try w.writeAll("<p>");
            try c.body.writeEscaped(w);
            try w.writeAll("</p>\n<p>");
            try m.link(w);
            return w.writeAll("</p>");
        }
        try w.print("<p>Your {s} code is:</p>\n<p><code>{f}</code></p>\n<p>Enter it at ", .{ m.noun(), mail.escape(m.code) });
        try m.link(w);
        try w.print(". It expires in {s}.</p>\n<p>If you did not ask for this, ignore this email.</p>", .{m.expiry()});
    }
    fn writeUrl(m: Mail, w: *Writer, escaped: bool) Writer.Error!void {
        if (escaped) {
            try w.print("{f}/{f}", .{ mail.escape(m.app_url), mail.escape(m.path()) });
            if (m.link_code) try w.print("?code={f}", .{mail.escape(m.code)});
        } else {
            try w.print("{s}/{s}", .{ m.app_url, m.path() });
            if (m.link_code) try w.print("?code={s}", .{m.code});
        }
    }
    fn link(m: Mail, w: *Writer) Writer.Error!void {
        try w.writeAll("<a href=\"");
        try m.writeUrl(w, true);
        try w.writeAll("\">");
        try m.writeUrl(w, true);
        try w.writeAll("</a>");
    }
    fn noun(m: Mail) Bytes {
        return switch (m.purpose) {
            .verify_email => "verification",
            .reset_password => "password reset",
            .change_email => "email change",
        };
    }
    fn path(m: Mail) Bytes {
        if (m.account_path) |page| return page;
        return switch (m.purpose) {
            .verify_email => "verify",
            .reset_password => "reset",
            .change_email => "email-change",
        };
    }
    fn expiry(m: Mail) Bytes {
        return if (m.purpose == .verify_email) "24 hours" else "1 hour";
    }
};

pub fn parseKey(hex: Bytes) ![32]u8 {
    var key: [32]u8 = undefined;
    if (hex.len != 64) return error.InvalidKey;
    _ = std.fmt.hexToBytes(&key, hex) catch return error.InvalidKey;
    return key;
}

pub const Durable = struct {
    key: [32]u8,
    ptr: *anyopaque,
    pushFn: *const fn (*anyopaque, jobs.Message, jobs.Options) anyerror!void,
    options: jobs.Options = .{ .queue = "mail" },

    pub fn of(comptime B: type, backend: *B, key: [32]u8) Durable {
        return .{ .key = key, .ptr = backend, .pushFn = struct {
            fn push(p: *anyopaque, msg: jobs.Message, opt: jobs.Options) anyerror!void {
                const b: *B = @ptrCast(@alignCast(p));
                return b.push(msg, opt);
            }
        }.push };
    }

    fn enqueue(d: *const Durable, gpa: Allocator, io: Io, msg: auth.Message, tag: Bytes) !void {
        var sealed: [Aead.nonce_length + 64 + Aead.tag_length]u8 = undefined;
        const nonce = sealed[0..Aead.nonce_length];
        try io.randomSecure(nonce);
        var ad_buf: Associated = undefined;
        Aead.encrypt(sealed[Aead.nonce_length..][0..64], sealed[Aead.nonce_length + 64 ..], &msg.token, associated(&ad_buf, msg.purpose, msg.email(), tag), nonce.*, d.key);
        const hex = std.fmt.bytesToHex(sealed, .lower);
        const bytes = try jobs.Json.encode(gpa, Job.Payload{ .purpose = msg.purpose, .email = msg.email(), .sealed = &hex, .locale = tag });
        defer gpa.free(bytes);
        try d.pushFn(d.ptr, .{ .id = Job.id, .version = Job.version, .bytes = bytes }, d.options);
    }
};

const Associated = [300 + i18n.tags.max_len]u8;

fn associated(buf: *Associated, purpose: auth.Purpose, email: Bytes, locale: ?Bytes) Bytes {
    if (locale) |tag| return std.fmt.bufPrint(buf, "bazig.identity.v2\x00{t}\x00{s}\x00{s}", .{ purpose, tag, email }) catch unreachable;
    return std.fmt.bufPrint(buf, "bazig.identity.v1\x00{t}\x00{s}", .{ purpose, email }) catch unreachable;
}

/// Tampered records fail with `AuthenticationFailed`.
pub const Job = struct {
    pub const id = "auth.identity.sealed";
    pub const version = 1;
    pub const Payload = struct { purpose: auth.Purpose, email: Bytes, sealed: Bytes, locale: ?Bytes = null };

    pub fn handle(ctx: *jobs.Context, p: Payload) !void {
        const self = ctx.state(Identity);
        const d = self.durable orelse return error.MissingKey;
        var sealed: [Aead.nonce_length + 64 + Aead.tag_length]u8 = undefined;
        if (p.email.len > 254 or p.sealed.len != sealed.len * 2) return error.InvalidPayload;
        if (p.locale) |tag| if (i18n.tags.canonical(tag) == null) return error.InvalidPayload;
        _ = std.fmt.hexToBytes(&sealed, p.sealed) catch return error.InvalidPayload;
        var code: [64]u8 = undefined;
        defer std.crypto.secureZero(u8, &code);
        var ad_buf: Associated = undefined;
        Aead.decrypt(&code, sealed[Aead.nonce_length..][0..64], sealed[Aead.nonce_length + 64 ..].*, associated(&ad_buf, p.purpose, p.email, p.locale), sealed[0..Aead.nonce_length].*, d.key) catch return error.AuthenticationFailed;
        // The nonce is public, unique per code and the same on every retry.
        try self.deliver(ctx.allocator, p.purpose, p.email, &code, p.locale orelse self.defaultLocale(), p.sealed[0 .. Aead.nonce_length * 2]);
    }
};

/// Durable backend that borrows a connection from a `db.Pool` for each push, so concurrent
/// HTTP workers can enqueue safely.
pub fn Pooled(comptime Pool: type) type {
    return struct {
        pool: *Pool,
        gpa: Allocator,
        io: Io,
        clock: services.Clock,

        pub fn push(self: *@This(), msg: jobs.Message, opt: jobs.Options) !void {
            var conn = try self.pool.acquire();
            defer self.pool.release(conn);
            const q = jobs.Sql{ .conn = conn.db(), .gpa = self.gpa, .io = self.io, .clock = self.clock };
            try q.push(msg, opt);
        }
    };
}
