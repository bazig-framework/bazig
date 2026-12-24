const bazig = @import("bazig");
const db = @import("bazig_sqlite");
const App = @import("../app.zig").App;
const layout = @import("../layout.zig");

const Credentials = struct {
    username: []const u8,
    password: []const u8,
    pub const rules = .{
        .username = .{ .required = true, .max = 40 },
        .password = .{ .required = true, .max = 256 },
    };
};

pub fn create(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const session = try app.browser.visitor(ctx, conn);
    if (session.user_id != null) return ctx.redirect("/");
    try page(ctx, session, "", null);
}

pub fn store(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const form = try ctx.form() orelse return;
    const session = try app.browser.visitor(ctx, conn);
    if (!try app.browser.verifyCsrf(ctx, session, form)) return;
    const failure: Failure = switch (form.decode(Credentials)) {
        .invalid => .missing,
        .valid => |input| if (try app.browser.login(ctx, conn, session, input.username, input.password))
            return ctx.redirect("/")
        else
            .invalid,
    };
    ctx.status = .unprocessable_entity;
    try page(ctx, session, form.get("username") orelse "", failure);
}

pub fn destroy(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const form = try ctx.form() orelse return;
    const session = try app.browser.requireUserSession(ctx, conn) orelse return;
    if (!try app.browser.verifyCsrf(ctx, session, form)) return;
    try app.browser.logout(ctx, conn, session);
    try ctx.redirect("/login");
}

const Failure = enum { missing, invalid };

fn page(ctx: *bazig.Context, session: db.auth.Session, username: []const u8, failure: ?Failure) !void {
    const t = layout.translations(ctx);
    try layout.render(ctx, @import("login"), "web.login", .{
        .t = t,
        .csrf = &session.csrf,
        .username = username,
        .failure = if (failure) |why| switch (why) {
            .missing => t.text("web.missing"),
            .invalid => t.text("web.invalid"),
        } else null,
    });
}
