const std = @import("std");
const bazig = @import("bazig");
const Editor = @import("../app.zig").Editor;
const layout = @import("../layout.zig");
const slugs = @import("../slug.zig");
const categories = @import("../models/categories.zig");

const CategoryForm = struct {
    name: []const u8,
    pub const rules = .{ .name = .{ .required = true, .max = 80 } };
};

const Failure = enum {
    name_invalid,
    name_taken,

    fn message(self: Failure, t: layout.Lang.Bound) layout.Message {
        return switch (self) {
            .name_invalid => t.text("journal.categories.name_invalid"),
            .name_taken => t.text("journal.categories.name_taken"),
        };
    }
};

const CategoryRow = struct {
    name: []const u8,
    href: []const u8,
    delete_href: []const u8,
};

pub fn index(ctx: *bazig.Context) !void {
    const editor = try Editor.get(ctx) orelse return;
    defer editor.release();
    try page(ctx, editor, "", null);
}

pub fn store(ctx: *bazig.Context) !void {
    const editor, const input = try Editor.submit(ctx) orelse return;
    defer editor.release();
    const fields = switch (input.decode(CategoryForm)) {
        .valid => |valid| valid,
        .invalid => return reject(ctx, editor, input.get("name") orelse "", .name_invalid),
    };
    var buffer: [slugs.max_len]u8 = undefined;
    const slug = slugs.fromTitle(&buffer, fields.name);
    var rows = try editor.conn.query("SELECT 1 FROM categories WHERE name = ? OR slug = ?", &.{ .{ .text = fields.name }, .{ .text = slug } });
    const taken = try rows.next();
    rows.deinit();
    if (taken) return reject(ctx, editor, fields.name, .name_taken);
    _ = try categories.create(editor.conn, fields.name, slug);
    try ctx.redirect("/admin/categories");
}

pub fn destroy(ctx: *bazig.Context) !void {
    const editor, _ = try Editor.submit(ctx) orelse return;
    defer editor.release();
    const id = std.fmt.parseInt(i64, ctx.param("id").?, 10) catch return layout.notFound(ctx);
    if (!try categories.remove(editor.conn, id)) return layout.notFound(ctx);
    try ctx.redirect("/admin/categories");
}

fn reject(ctx: *bazig.Context, editor: Editor, name: []const u8, failure: Failure) !void {
    ctx.status = .unprocessable_entity;
    try page(ctx, editor, name, failure);
}

fn page(ctx: *bazig.Context, editor: Editor, name: []const u8, failure: ?Failure) !void {
    const t = layout.translations(ctx);
    const allocator = ctx.allocator();
    const failure_message: ?layout.Message = if (failure) |why| why.message(t) else null;
    var rows: std.ArrayList(CategoryRow) = .empty;
    {
        var list = try categories.all(editor.conn);
        defer list.deinit();
        while (try list.next()) |entry| try rows.append(allocator, .{
            .name = try allocator.dupe(u8, entry.name),
            .href = try std.fmt.allocPrint(allocator, "/categories/{s}", .{entry.slug}),
            .delete_href = try std.fmt.allocPrint(allocator, "/admin/categories/{d}/delete", .{entry.id}),
        });
    }
    try layout.render(ctx, @import("journal_admin_categories"), t, t.text("journal.categories.title"), .editor, false, .{
        .t = t,
        .csrf = &editor.session.csrf,
        .items = rows.items,
        .name = name,
        .failure = failure_message,
    });
}
