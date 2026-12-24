const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_sqlite");
const App = @import("../app.zig").App;
const Editor = @import("../app.zig").Editor;
const layout = @import("../layout.zig");

const Credentials = struct {
    username: []const u8,
    password: []const u8,
    pub const rules = .{
        .username = .{ .required = true, .max = 40 },
        .password = .{ .required = true, .max = 256 },
    };
};

const Failure = enum {
    missing,
    invalid,

    fn message(self: Failure, t: layout.Lang.Bound) layout.Message {
        return switch (self) {
            .missing => t.text("journal.login.missing"),
            .invalid => t.text("journal.login.invalid"),
        };
    }
};

pub fn create(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const session = try app.browser.visitor(ctx, conn);
    if (session.user_id != null) return ctx.redirect("/admin");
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
            return ctx.redirect("/admin")
        else
            .invalid,
    };
    ctx.status = .unprocessable_entity;
    try page(ctx, session, form.get("username") orelse "", failure);
}

pub fn destroy(ctx: *bazig.Context) !void {
    const editor, _ = try Editor.submit(ctx) orelse return;
    defer editor.release();
    try editor.app.browser.logout(ctx, editor.conn, editor.session);
    try ctx.redirect("/login");
}

fn page(ctx: *bazig.Context, session: db.auth.Session, username: []const u8, failure: ?Failure) !void {
    const t = layout.translations(ctx);
    const failure_message: ?layout.Message = if (failure) |why| why.message(t) else null;
    try layout.render(ctx, @import("journal_login"), t, t.text("journal.login.title"), .public, false, .{
        .t = t,
        .csrf = &session.csrf,
        .username = username,
        .failure = failure_message,
    });
}
