const std = @import("std");
const b = @import("bazig");
const auth = @import("bazig_auth");
const App = @import("routes.zig").App;
const views = @import("views.zig");
const Context = b.Context;
const Str = []const u8;
fn eq(a: Str, d: Str) bool {
    return std.mem.eql(u8, a, d);
}

const Policy = struct {
    pub const Action = enum { manage_tokens, admin };
    pub fn allow(uid: i64, action: Action, permitted: bool) bool {
        return switch (action) {
            .manage_tokens, .admin => uid > 0 and permitted,
        };
    }
};

fn storeFor(ctx: *Context, app: *App, raw: @import("database").Connection) auth.Store {
    return .{ .conn = raw.db(), .gpa = app.pool.gpa, .io = ctx.io, .notifier = app.notifier };
}

pub fn page(ctx: *Context) !void {
    const app = try ctx.service(App);
    const raw = try app.pool.acquire();
    defer app.pool.release(raw);
    const store = storeFor(ctx, app, raw);
    const browser = auth.Browser{ .secure = app.secure };
    const path = ctx.route.pattern;
    const session = try browser.visitor(ctx, store);
    if (eq(path, "/") or eq(path, "/admin")) {
        const uid = session.user_id orelse return ctx.redirect("/login");
        if (eq(path, "/admin")) {
            var permitted = false;
            if (app.roles) {
                var set = try auth.rbac.loadPermissions(store.conn, ctx.allocator(), uid);
                defer set.deinit();
                permitted = set.has("admin");
            }
            if (!try auth.authorize(Policy, ctx, uid, .admin, permitted)) return;
            return ctx.text(try std.fmt.allocPrint(ctx.allocator(), "{f}", .{views.messages(ctx).text("identity.admin")}));
        }
        return views.account(ctx, store, uid, &session.csrf);
    }
    return views.form(ctx, path, &session.csrf);
}

pub fn submit(ctx: *Context) !void {
    const app = try ctx.service(App);
    const form = try ctx.form() orelse return;
    const raw = try app.pool.acquire();
    defer app.pool.release(raw);
    var store = storeFor(ctx, app, raw);
    var local: @import("bazig_notifications").Identity = undefined;
    if (app.mail) |mail| {
        local = mail.localized(views.messages(ctx).lang());
        store.notifier = local.notifier();
        // A queued code answers known and unknown addresses equally fast without padding.
        if (mail.durable != null) store.recovery_floor = .zero;
    }
    const browser = auth.Browser{ .secure = app.secure };
    const session = try browser.current(ctx, store) orelse {
        ctx.status = .forbidden;
        return views.problem(ctx, "identity.stale");
    };
    if (!try auth.Browser.verifyCsrf(ctx, session, form)) return;
    const path = ctx.route.pattern;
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
            error.Constraint, error.InvalidEmail, error.InvalidName, error.InvalidPassword => return invalid(ctx, "identity.invalid.register"),
            else => return err,
        };
        return ctx.redirect("/verify");
    }
    if (eq(path, "/verify")) {
        store.verifyEmail(code, now) catch |err| switch (err) {
            error.InvalidToken => return invalid(ctx, "identity.invalid.verify"),
            else => return err,
        };
        return ctx.redirect("/login");
    }
    if (eq(path, "/login")) {
        browser.login(ctx, store, session, email, password, form.get("remember") != null) catch |err| switch (err) {
            error.InvalidCredentials => return invalid(ctx, "identity.invalid.login"),
            else => return err,
        };
        return ctx.redirect("/");
    }
    if (eq(path, "/forgot")) {
        store.requestPasswordReset(email, now) catch {
            std.log.warn("Could not process a recovery request", .{});
        };
        return views.form(ctx, "/reset", &session.csrf);
    }
    if (eq(path, "/reset")) {
        store.resetPassword(code, password, now) catch |err| switch (err) {
            error.InvalidToken, error.InvalidPassword => return invalid(ctx, "identity.invalid.reset"),
            else => return err,
        };
        return ctx.redirect("/login");
    }
    const uid = session.user_id orelse return ctx.redirect("/login");
    if (eq(path, "/resend")) {
        if (!try app.limiter.allow(ctx, try std.fmt.allocPrint(ctx.allocator(), "/resend:{d}", .{uid}))) return;
        try store.resendVerification(uid, now);
        return ctx.redirect("/verify");
    }
    if (eq(path, "/logout")) {
        try browser.logout(ctx, store, session);
        return ctx.redirect("/login");
    }
    if (!try auth.authorize(Policy, ctx, uid, .manage_tokens, try store.isEmailVerified(uid))) return;
    if (eq(path, "/tokens")) {
        const token = try store.createToken(uid, "profile:read", now + 30 * 86400);
        return views.issued(ctx, token.value());
    }
    if (eq(path, "/tokens/revoke")) {
        const id = std.fmt.parseInt(i64, form.get("id") orelse "", 10) catch return invalid(ctx, "identity.invalid.token");
        try store.revokeToken(uid, id);
    } else if (eq(path, "/tokens/revoke-all")) try store.revokeTokens(uid);
    return ctx.redirect("/");
}
fn invalid(ctx: *Context, comptime key: Str) !void {
    ctx.status = .unprocessable_entity;
    try views.problem(ctx, key);
}
pub fn api(ctx: *Context) !void {
    const app = try ctx.service(App);
    const raw = try app.pool.acquire();
    defer app.pool.release(raw);
    const store = storeFor(ctx, app, raw);
    const scope = if (eq(ctx.route.pattern, "/api/me")) "profile:read" else "profile:export";
    const token = try auth.bearer(store, ctx, scope) orelse return;
    try ctx.json(.{ .user_id = token.user_id });
}
