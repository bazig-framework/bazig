const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_sqlite");
const App = @import("../app.zig").App;
const layout = @import("../layout.zig");

const Note = struct {
    body: []const u8,
    pub const rules = .{ .body = .{ .required = true, .max = 500 } };
};

pub fn index(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const session = try app.browser.requireUserSession(ctx, conn) orelse return;
    try page(ctx, conn, session, "", null);
}

pub fn store(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const form = try ctx.form() orelse return;
    const session = try app.browser.requireUserSession(ctx, conn) orelse return;
    if (!try app.browser.verifyCsrf(ctx, session, form)) return;
    switch (form.decode(Note)) {
        .invalid => |problem| {
            ctx.status = .unprocessable_entity;
            const failure: Failure = if (std.mem.eql(u8, problem.code, "max")) .too_long else .empty;
            try page(ctx, conn, session, form.get("body") orelse "", failure);
        },
        .valid => |note| {
            // Anything not committed is rolled back by `deinit`.
            var tx = try conn.begin();
            defer tx.deinit();
            try conn.exec("INSERT INTO notes(user_id, body, created_at) VALUES(?, ?, ?)", &.{
                .{ .int = session.user_id.? },
                .{ .text = note.body },
                .{ .int = std.Io.Clock.real.now(ctx.io).toSeconds() },
            });
            try tx.commit();
            try ctx.redirect("/");
        },
    }
}

const Failure = enum { empty, too_long };

fn page(ctx: *bazig.Context, conn: db.Connection, session: db.auth.Session, draft: []const u8, failure: ?Failure) !void {
    var notes: [50][]const u8 = undefined;
    // Keep bounded copies through rendering without competing with the submitted form for request
    // scratch space.
    var storage: [notes.len * Note.rules.body.max]u8 = undefined;
    var copies = std.heap.FixedBufferAllocator.init(&storage);
    var count: usize = 0;
    {
        var rows = try conn.query("SELECT body FROM notes WHERE user_id = ? ORDER BY id DESC LIMIT ?", &.{
            .{ .int = session.user_id.? }, .{ .int = notes.len },
        });
        defer rows.deinit();
        while (try rows.next()) : (count += 1) {
            notes[count] = try copies.allocator().dupe(u8, try rows.text(0));
        }
    }
    const t = layout.translations(ctx);
    try layout.render(ctx, @import("notes"), "web.notes", .{
        .t = t,
        .csrf = &session.csrf,
        .draft = draft,
        .notes = notes[0..count],
        .failure = if (failure) |why| switch (why) {
            .empty => t.text("web.empty"),
            .too_long => t.text("web.too_long"),
        } else null,
    });
}
