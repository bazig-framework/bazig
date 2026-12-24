const std = @import("std");
const b = @import("bazig");
const auth = @import("bazig_auth");
const frontend = @import("app.zig");
const Identity = @import("bazig_notifications").Identity;
const db = @import("database");
pub const App = struct {
    pool: db.Pool,
    notifier: auth.Notifier,
    mail: ?*const Identity = null,
    secure: bool,
    roles: bool,
    limiter: auth.RateLimiter(512) = .{},
    clients: auth.RateLimiter(512) = .{ .limit = 20 },
};

pub fn register(app: *b.Application) !void {
    try app.get("/api/account/session", bootstrap);
    if (comptime db.registration_open) try app.named(.POST, "/api/account/register", "register", submit);
    inline for (.{ "login", "verify", "forgot", "reset", "logout", "resend", "tokens", "tokens/revoke", "tokens/revoke-all" }) |name| {
        try app.named(.POST, "/api/account/" ++ name, name, submit);
    }
    try app.get("/api/me", api);
    try app.get("/api/export", api);
}

fn account(ctx: *Context) !*App {
    ctx.response.no_store = true;
    return (try ctx.service(frontend.State)).account orelse error.IdentityUnavailable;
}

const Context = b.Context;
const Str = []const u8;
fn eq(a: Str, d: Str) bool {
    return std.mem.eql(u8, a, d);
}

const Policy = struct {
    pub const Action = enum { manage_tokens };
    pub fn allow(uid: i64, action: Action, permitted: bool) bool {
        return switch (action) {
            .manage_tokens => uid > 0 and permitted,
        };
    }
};

fn storeFor(ctx: *Context, app: *App, raw: db.Connection) auth.Store {
    return .{ .conn = raw.db(), .gpa = app.pool.gpa, .io = ctx.io, .notifier = app.notifier };
}

fn bootstrap(ctx: *Context) !void {
    const app = try account(ctx);
    const raw = try app.pool.acquire();
    defer app.pool.release(raw);
    const store = storeFor(ctx, app, raw);
    const browser = auth.Browser{ .secure = app.secure };
    const session = try browser.visitor(ctx, store);
    const verified = if (session.user_id) |uid| try store.isEmailVerified(uid) else false;
    var ids: [20]i64 = undefined;
    var count: usize = 0;
    if (verified) {
        const sql = if (store.conn.dialect == .postgres)
            "SELECT id FROM api_tokens WHERE user_id=$1 ORDER BY id DESC LIMIT 20"
        else
            "SELECT id FROM api_tokens WHERE user_id=? ORDER BY id DESC LIMIT 20";
        var rows = try store.conn.query(sql, &.{.{ .int = session.user_id.? }});
        defer rows.deinit();
        while (try rows.next()) : (count += 1) ids[count] = try rows.int(0);
    }
    try ctx.json(.{ .csrf = @as(Str, &session.csrf), .user_id = session.user_id, .verified = verified, .tokens = ids[0..count] });
}

pub fn submit(ctx: *Context) !void {
    const app = try account(ctx);
    const form = try ctx.form() orelse return;
    const raw = try app.pool.acquire();
    defer app.pool.release(raw);
    var store = storeFor(ctx, app, raw);
    // The request owns this copy through the synchronous send or queue handoff.
    var local: Identity = undefined;
    if (app.mail) |mail| {
        local = mail.localized(frontend.lang.select(ctx, .{}).tag());
        store.notifier = local.notifier();
        // A queued code answers known and unknown addresses equally fast without padding.
        if (mail.durable != null) store.recovery_floor = .zero;
    }
    const browser = auth.Browser{ .secure = app.secure };
    const session = try browser.current(ctx, store) orelse {
        ctx.status = .forbidden;
        return ctx.text("Reload the form and try again.");
    };
    if (!try auth.Browser.verifyCsrf(ctx, session, form)) return;
    const path = ctx.route.pattern["/api/account".len..];
    const email = form.get("email") orelse "";
    const code = form.get("code") orelse "";
    const password = form.get("password") orelse "";
    const now = auth.timestamp(ctx);

    if (eq(path, "/login") or eq(path, "/forgot") or eq(path, "/reset") or eq(path, "/register") or eq(path, "/verify")) {
        // Also per client, so rotating emails cannot buy unlimited password hashing. Behind a
        // reverse proxy, list it in BAZIG_TRUSTED_PROXIES.
        if (!try app.clients.allow(ctx, try std.fmt.allocPrint(ctx.allocator(), "{s}:{?f}", .{ path, ctx.clientAddress() }))) return;
        const mailbox = if (eq(path, "/reset") or eq(path, "/verify")) &session.key else if (email.len > 254) "" else email;
        var buf: [254]u8 = undefined;
        const key = try std.fmt.allocPrint(ctx.allocator(), "{s}:{s}", .{ path, std.ascii.lowerString(&buf, mailbox) });
        if (!try app.limiter.allow(ctx, key)) return;
    }
    if (eq(path, "/register")) {
        _ = store.register(form.get("username") orelse "", email, password, now) catch |err| switch (err) {
            error.Constraint, error.InvalidEmail, error.InvalidName, error.InvalidPassword => return invalid(ctx, "invalid_registration"),
            else => return err,
        };
        return ctx.json(.{});
    }
    if (eq(path, "/verify")) {
        store.verifyEmail(code, now) catch |err| switch (err) {
            error.InvalidToken => return invalid(ctx, "invalid_verification"),
            else => return err,
        };
        return ctx.json(.{});
    }
    if (eq(path, "/login")) {
        browser.login(ctx, store, session, email, password, form.get("remember") != null) catch |err| switch (err) {
            error.InvalidCredentials => return invalid(ctx, "invalid_login"),
            else => return err,
        };
        return ctx.json(.{});
    }
    if (eq(path, "/forgot")) {
        store.requestPasswordReset(email, now) catch {
            std.log.warn("Could not process a recovery request", .{});
        };
        return ctx.json(.{});
    }
    if (eq(path, "/reset")) {
        store.resetPassword(code, password, now) catch |err| switch (err) {
            error.InvalidToken, error.InvalidPassword => return invalid(ctx, "invalid_reset"),
            else => return err,
        };
        return ctx.json(.{});
    }
    const uid = session.user_id orelse {
        ctx.status = .forbidden;
        return ctx.json(.{ .code = "session_required" });
    };
    if (eq(path, "/resend")) {
        if (!try app.limiter.allow(ctx, try std.fmt.allocPrint(ctx.allocator(), "/resend:{d}", .{uid}))) return;
        try store.resendVerification(uid, now);
        return ctx.json(.{});
    }
    if (eq(path, "/logout")) {
        try browser.logout(ctx, store, session);
        return ctx.json(.{});
    }
    if (!try auth.authorize(Policy, ctx, uid, .manage_tokens, try store.isEmailVerified(uid))) return;
    if (eq(path, "/tokens")) {
        const token = try store.createToken(uid, "profile:read", now + 30 * 86400);
        return ctx.json(.{ .token = token.value() });
    }
    if (eq(path, "/tokens/revoke")) {
        const id = std.fmt.parseInt(i64, form.get("id") orelse "", 10) catch return invalid(ctx, "invalid_token");
        try store.revokeToken(uid, id);
    } else if (eq(path, "/tokens/revoke-all")) try store.revokeTokens(uid);
    return ctx.json(.{});
}
fn invalid(ctx: *Context, msg: Str) !void {
    ctx.status = .unprocessable_entity;
    try ctx.json(.{ .code = msg });
}
pub fn api(ctx: *Context) !void {
    const app = try account(ctx);
    const raw = try app.pool.acquire();
    defer app.pool.release(raw);
    const store = storeFor(ctx, app, raw);
    const scope = if (eq(ctx.route.pattern, "/api/me")) "profile:read" else "profile:export";
    const token = try auth.bearer(store, ctx, scope) orelse return;
    try ctx.json(.{ .user_id = token.user_id });
}
