const std = @import("std");
const bazig = @import("bazig");
const Context = bazig.Context;
const auth = @import("bazig_auth");
const view = @import("bazig_view");
const Lang = @import("bazig_i18n").Translator(@import("lang").catalog);
pub const lang: Lang = .{};
const Str = []const u8;

pub fn messages(ctx: *const Context) Lang.Bound {
    return lang.bind(lang.select(ctx, .{}));
}

// Only the bundled stylesheet and static logo bypass escaping. The models borrow
// request data and the stack-backed token list until the synchronous render ends.
fn render(ctx: *Context, comptime Page: type, model: anytype) !void {
    var buf: [2048]u8 = undefined;
    try view.stream(ctx, @import("auth_layout"), .{
        .t = model.t,
        .style = view.trusted("<style>" ++ @embedFile("style.css") ++ "</style>"),
        .logo = view.trusted(
            \\<svg aria-hidden="true" width="48" height="28" viewBox="0 0 48 28"><path fill="currentColor" fill-rule="evenodd" d="M14 1a13 13 0 1 0 12 17h6v6h6v-6h7v-8H26A13 13 0 0 0 14 1M9 14a4 4 0 1 1 8 0 4 4 0 1 1-8 0"/></svg>
        ),
        .slot = view.component(Page, model),
    }, &buf);
}

pub fn form(ctx: *Context, path: Str, csrf: Str) !void {
    const Page = enum { login, register, verify, forgot, reset };
    const page = std.meta.stringToEnum(Page, path[1..]) orelse return error.UnknownPage;
    const t = messages(ctx);
    const title = switch (page) {
        .login => t.text("auth.login.title"),
        .register => t.text("identity.register"),
        .verify => t.text("identity.verify"),
        .forgot => t.text("identity.forgot"),
        .reset => t.text("identity.reset"),
    };
    const code: Str = if ((page == .verify or page == .reset) and ctx.query.len > 0) blk: {
        const params = bazig.forms.parse(ctx.allocator(), ctx.query) catch break :blk "";
        const c = params.get("code") orelse "";
        if (c.len > 0) ctx.response.no_store = true;
        break :blk c;
    } else "";
    try render(ctx, @import("auth_form"), .{
        .t = t,
        .title = title,
        .action = switch (page) {
            .forgot => t.text("identity.request"),
            .reset => t.text("identity.save"),
            else => title,
        },
        .path = path,
        .csrf = csrf,
        .code = code,
        .register_enabled = @import("database").registration_open,
        .login = page == .login,
        .register = page == .register,
        .verify = page == .verify,
        .forgot = page == .forgot,
        .reset = page == .reset,
    });
}

pub fn problem(ctx: *Context, comptime key: Str) !void {
    const t = messages(ctx);
    try render(ctx, @import("auth_problem"), .{ .t = t, .message = t.text(key), .register_enabled = @import("database").registration_open });
}

pub fn issued(ctx: *Context, value: Str) !void {
    try render(ctx, @import("auth_issued"), .{ .t = messages(ctx), .value = value });
}

pub fn account(ctx: *Context, store: auth.Store, uid: i64, csrf: Str) !void {
    const verified = try store.isEmailVerified(uid);
    var ids: [20]i64 = undefined;
    var count: usize = 0;
    if (verified) {
        const sql = "SELECT id FROM api_tokens WHERE user_id=";
        var rows = try store.conn.query(if (store.conn.dialect == .postgres) sql ++ "$1 ORDER BY id DESC LIMIT 20" else sql ++ "? ORDER BY id DESC LIMIT 20", &.{.{ .int = uid }});
        defer rows.deinit();
        while (try rows.next()) : (count += 1) ids[count] = try rows.int(0);
    }
    try render(ctx, @import("auth_account"), .{
        .t = messages(ctx),
        .csrf = csrf,
        .verified = verified,
        .tokens = ids[0..count],
        .has_tokens = count > 0,
    });
}
