const std = @import("std");
const b = @import("bazig");
const auth = @import("bazig_auth");
const view = @import("bazig_view");
const routes = @import("../routes.zig");
const model = @import("../models/note.zig");
const lang: @import("bazig_i18n").Translator(@import("lang").catalog) = .{};

pub fn register(app: *b.Application) !void {
    try app.named(.GET, "/notes", "notes.index", handle);
    try app.named(.POST, "/notes", "notes.create", handle);
    try app.named(.POST, "/notes/update", "notes.update", handle);
    try app.named(.POST, "/notes/delete", "notes.delete", handle);
}

fn handle(ctx: *b.Context) !void {
    const state = try ctx.service(routes.App);
    const raw = try state.pool.acquire();
    defer state.pool.release(raw);
    const conn = raw.db();
    const browser = auth.Browser{ .secure = state.secure };
    const store = auth.Store{ .conn = conn, .io = ctx.io, .gpa = state.pool.gpa, .notifier = state.notifier };
    const session = try browser.visitor(ctx, store);
    const owner: i64 = if (routes.private) session.user_id orelse return ctx.redirect("/login") else 0;
    const t = lang.bind(lang.select(ctx, .{}));
    var invalid = false;
    if (ctx.method == .POST) {
        const form = try ctx.form() orelse return;
        if (!try auth.Browser.verifyCsrf(ctx, session, form)) return;
        const id = if (std.mem.eql(u8, ctx.route.pattern, "/notes")) null else std.fmt.parseInt(i64, form.get("id") orelse "", 10) catch return missing(ctx, t);
        if (std.mem.endsWith(u8, ctx.route.pattern, "/delete")) {
            if (!try model.remove(conn, owner, id.?)) return missing(ctx, t);
        } else switch (form.decode(model.Input)) {
            .invalid => {
                ctx.status = .unprocessable_entity;
                invalid = true;
            },
            .valid => |note| {
                if (id) |key| {
                    if (!try model.update(conn, owner, key, note.body)) return missing(ctx, t);
                } else try model.create(conn, owner, note.body);
            },
        }
        if (!invalid) return ctx.redirect("/notes");
    }
    var page: model.Page = .{};
    var buffer: [4096]u8 = undefined;
    try view.stream(ctx, @import("notes"), .{ .t = t, .private = routes.private, .csrf = @as([]const u8, &session.csrf), .invalid = invalid, .notes = try model.recent(conn, &page, owner) }, &buffer);
}

fn missing(ctx: *b.Context, t: @TypeOf(lang).Bound) !void {
    ctx.status = .not_found;
    try ctx.text(t.text("notes.missing").text);
}
