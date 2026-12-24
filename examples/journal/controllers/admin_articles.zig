const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_sqlite");
const Editor = @import("../app.zig").Editor;
const layout = @import("../layout.zig");
const slugs = @import("../slug.zig");
const articles = @import("../models/articles.zig");
const categories = @import("../models/categories.zig");
const media = @import("../models/media.zig");
const Public = @import("public.zig");

const ArticleForm = struct {
    title: []const u8,
    slug: []const u8 = "",
    summary: []const u8 = "",
    body: []const u8 = "",
    category: []const u8 = "",
    intent: []const u8 = "save",
    pub const rules = .{
        .title = .{ .required = true, .max = 200 },
        .slug = .{ .max = slugs.max_len },
        .summary = .{ .max = 500 },
        .body = .{ .max = 200 * 1024 },
    };
};

const Values = struct {
    title: []const u8 = "",
    slug: []const u8 = "",
    summary: []const u8 = "",
    body: []const u8 = "",
    category_id: ?i64 = null,
};

const Failure = enum {
    title_required,
    title_max,
    slug_invalid,
    slug_max,
    slug_taken,
    summary_max,
    body_max,
    category_invalid,
    generic,

    fn message(self: Failure, t: layout.Lang.Bound) layout.Message {
        return switch (self) {
            .title_required => t.text("journal.problem.title_required"),
            .title_max => t.text("journal.problem.title_max"),
            .slug_invalid => t.text("journal.problem.slug_invalid"),
            .slug_max => t.text("journal.problem.slug_max"),
            .slug_taken => t.text("journal.problem.slug_taken"),
            .summary_max => t.text("journal.problem.summary_max"),
            .body_max => t.text("journal.problem.body_max"),
            .category_invalid => t.text("journal.problem.category"),
            .generic => t.text("journal.problem.generic"),
        };
    }
};

const AdminRow = struct {
    title: []const u8,
    edit_href: []const u8,
    preview_href: []const u8,
    toggle_href: []const u8,
    published: bool,
};

const CategoryOption = struct {
    id: i64,
    name: []const u8,
    selected: bool,
};

const MediaOption = struct {
    src: []const u8,
    label: []const u8,
};

fn now(ctx: *const bazig.Context) i64 {
    return std.Io.Clock.real.now(ctx.io).toSeconds();
}

fn articleId(ctx: *const bazig.Context) ?i64 {
    const id = std.fmt.parseInt(i64, ctx.param("id").?, 10) catch return null;
    return if (id > 0) id else null;
}

fn editPath(ctx: *bazig.Context, id: i64) ![]const u8 {
    return std.fmt.allocPrint(ctx.allocator(), "/admin/articles/{d}/edit", .{id});
}

pub fn index(ctx: *bazig.Context) !void {
    const editor = try Editor.get(ctx) orelse return;
    defer editor.release();
    const query = try ctx.queryParams() orelse return;
    const page = std.fmt.parseInt(u32, query.get("page") orelse "1", 10) catch 0;
    if (page < 1 or page > articles.max_page) return layout.notFound(ctx);
    const allocator = ctx.allocator();
    const t = layout.translations(ctx);
    var listing = try articles.all(editor.conn, page);
    defer listing.deinit();
    var rows: std.ArrayList(AdminRow) = .empty;
    while (try listing.next()) |item| {
        const published = std.mem.eql(u8, item.status, "published");
        try rows.append(allocator, .{
            .title = try allocator.dupe(u8, item.title),
            .edit_href = try std.fmt.allocPrint(allocator, "/admin/articles/{d}/edit", .{item.id}),
            .preview_href = try std.fmt.allocPrint(allocator, "/admin/articles/{d}/preview", .{item.id}),
            .toggle_href = try std.fmt.allocPrint(allocator, "/admin/articles/{d}/{s}", .{ item.id, if (published) "unpublish" else "publish" }),
            .published = published,
        });
    }
    const more = try listing.more();
    try layout.render(ctx, @import("journal_admin_index"), t, t.text("journal.admin.articles"), .editor, false, .{
        .t = t,
        .csrf = &editor.session.csrf,
        .items = rows.items,
        .pager = try layout.pager(allocator, "/admin", "", page, more),
    });
}

pub fn create(ctx: *bazig.Context) !void {
    const editor = try Editor.get(ctx) orelse return;
    defer editor.release();
    try form(ctx, editor, null, .{}, null);
}

pub fn store(ctx: *bazig.Context) !void {
    const editor, const input = try Editor.submit(ctx) orelse return;
    defer editor.release();
    const draft = try validate(ctx, editor, input, null) orelse return;
    var tx = try editor.conn.begin();
    defer tx.deinit();
    const id = try articles.insert(editor.conn, ctx.allocator(), editor.session.user_id, draft, now(ctx));
    if (std.mem.eql(u8, input.get("intent") orelse "", "publish")) try articles.publish(editor.conn, id, now(ctx));
    try tx.commit();
    try ctx.redirect(try editPath(ctx, id));
}

pub fn edit(ctx: *bazig.Context) !void {
    const editor = try Editor.get(ctx) orelse return;
    defer editor.release();
    const id = articleId(ctx) orelse return layout.notFound(ctx);
    var found = try articles.findById(editor.conn, id) orelse return layout.notFound(ctx);
    defer found.deinit();
    const item = found.article;
    try form(ctx, editor, item, .{ .title = item.title, .slug = item.slug, .summary = item.summary, .body = item.body_html, .category_id = item.category_id }, null);
}

pub fn update(ctx: *bazig.Context) !void {
    const editor, const input = try Editor.submit(ctx) orelse return;
    defer editor.release();
    const id = articleId(ctx) orelse return layout.notFound(ctx);
    var found = try articles.findById(editor.conn, id) orelse return layout.notFound(ctx);
    const existing = found.article;
    const draft = validate(ctx, editor, input, existing) catch |err| {
        found.deinit();
        return err;
    } orelse {
        found.deinit();
        return;
    };
    found.deinit();
    var tx = try editor.conn.begin();
    defer tx.deinit();
    if (!try articles.update(editor.conn, ctx.allocator(), id, draft, now(ctx))) return layout.notFound(ctx);
    if (std.mem.eql(u8, input.get("intent") orelse "", "publish")) try articles.publish(editor.conn, id, now(ctx));
    try tx.commit();
    try ctx.redirect(try editPath(ctx, id));
}

pub fn preview(ctx: *bazig.Context) !void {
    const editor = try Editor.get(ctx) orelse return;
    defer editor.release();
    const id = articleId(ctx) orelse return layout.notFound(ctx);
    var found = try articles.findById(editor.conn, id) orelse return layout.notFound(ctx);
    defer found.deinit();
    try Public.render(ctx, found.article, .editor);
}

pub fn publish(ctx: *bazig.Context) !void {
    try changeStatus(ctx, .publish);
}

pub fn unpublish(ctx: *bazig.Context) !void {
    try changeStatus(ctx, .unpublish);
}

fn changeStatus(ctx: *bazig.Context, change: enum { publish, unpublish }) !void {
    const editor, _ = try Editor.submit(ctx) orelse return;
    defer editor.release();
    const id = articleId(ctx) orelse return layout.notFound(ctx);
    switch (change) {
        .publish => try articles.publish(editor.conn, id, now(ctx)),
        .unpublish => try articles.unpublish(editor.conn, id, now(ctx)),
    }
    if (editor.conn.changes() == 0) return layout.notFound(ctx);
    try ctx.redirect(try editPath(ctx, id));
}

pub fn destroy(ctx: *bazig.Context) !void {
    const editor, _ = try Editor.submit(ctx) orelse return;
    defer editor.release();
    const id = articleId(ctx) orelse return layout.notFound(ctx);
    if (!try articles.remove(editor.conn, id)) return layout.notFound(ctx);
    try ctx.redirect("/admin");
}

fn validate(ctx: *bazig.Context, editor: Editor, input: bazig.Form, existing: ?articles.Article) !?articles.Draft {
    const raw: Values = .{
        .title = input.get("title") orelse "",
        .slug = input.get("slug") orelse "",
        .summary = input.get("summary") orelse "",
        .body = input.get("body") orelse "",
        .category_id = std.fmt.parseInt(i64, input.get("category") orelse "", 10) catch null,
    };
    const fields = switch (input.decode(ArticleForm)) {
        .valid => |valid| valid,
        .invalid => |problem| return reject(ctx, editor, existing, raw, problemMessage(problem)),
    };
    const slug = if (fields.slug.len == 0)
        slugs.fromTitle(try ctx.allocator().alloc(u8, slugs.max_len), fields.title)
    else if (slugs.valid(fields.slug)) fields.slug else return reject(ctx, editor, existing, raw, .slug_invalid);
    var taken = try editor.conn.query("SELECT 1 FROM articles WHERE slug = ? AND id IS NOT ?", &.{ .{ .text = slug }, if (existing) |e| .{ .int = e.id } else .null });
    const duplicate = try taken.next();
    taken.deinit();
    if (duplicate) return reject(ctx, editor, existing, raw, .slug_taken);
    var category_id: ?i64 = null;
    if (fields.category.len > 0) {
        category_id = std.fmt.parseInt(i64, fields.category, 10) catch return reject(ctx, editor, existing, raw, .category_invalid);
        var rows = try editor.conn.query("SELECT 1 FROM categories WHERE id = ?", &.{.{ .int = category_id.? }});
        const exists = try rows.next();
        rows.deinit();
        if (!exists) return reject(ctx, editor, existing, raw, .category_invalid);
    }
    return .{ .title = fields.title, .slug = slug, .summary = fields.summary, .body = fields.body, .category_id = category_id };
}

fn problemMessage(problem: bazig.Problem) Failure {
    if (std.mem.eql(u8, problem.field, "title")) return if (std.mem.eql(u8, problem.code, "max")) .title_max else .title_required;
    if (std.mem.eql(u8, problem.field, "slug")) return .slug_max;
    if (std.mem.eql(u8, problem.field, "summary")) return .summary_max;
    if (std.mem.eql(u8, problem.field, "body")) return .body_max;
    return .generic;
}

fn reject(ctx: *bazig.Context, editor: Editor, existing: ?articles.Article, values: Values, failure: Failure) !?articles.Draft {
    ctx.status = .unprocessable_entity;
    try form(ctx, editor, existing, values, failure);
    return null;
}

fn form(ctx: *bazig.Context, editor: Editor, existing: ?articles.Article, values: Values, failure: ?Failure) !void {
    const t = layout.translations(ctx);
    const allocator = ctx.allocator();
    const failure_message: ?layout.Message = if (failure) |why| why.message(t) else null;

    var category_options: std.ArrayList(CategoryOption) = .empty;
    {
        var list = try categories.all(editor.conn);
        defer list.deinit();
        while (try list.next()) |entry| try category_options.append(allocator, .{
            .id = entry.id,
            .name = try allocator.dupe(u8, entry.name),
            .selected = values.category_id == entry.id,
        });
    }
    var media_options: std.ArrayList(MediaOption) = .empty;
    {
        var list = try media.all(editor.conn);
        defer list.deinit();
        while (try list.next()) |item| try media_options.append(allocator, .{
            .src = try std.fmt.allocPrint(allocator, "/media/{s}", .{item.name}),
            .label = try allocator.dupe(u8, item.original_name),
        });
    }

    var action: []const u8 = "/admin/articles";
    var delete_action: []const u8 = "";
    var preview_href: []const u8 = "";
    var view_href: ?[]const u8 = null;
    var published = false;
    if (existing) |item| {
        action = try std.fmt.allocPrint(allocator, "/admin/articles/{d}", .{item.id});
        delete_action = try std.fmt.allocPrint(allocator, "/admin/articles/{d}/delete", .{item.id});
        preview_href = try std.fmt.allocPrint(allocator, "/admin/articles/{d}/preview", .{item.id});
        published = std.mem.eql(u8, item.status, "published");
        if (published) view_href = try std.fmt.allocPrint(allocator, "/articles/{s}", .{item.slug});
    }
    const heading = if (existing != null) t.text("journal.admin.edit_heading") else t.text("journal.admin.new_heading");
    try layout.render(ctx, @import("journal_admin_form"), t, heading, .editor, true, .{
        .t = t,
        .csrf = &editor.session.csrf,
        .action = action,
        .existing = existing != null,
        .published = published,
        .preview_href = preview_href,
        .view_href = view_href,
        .delete_action = delete_action,
        .failure = failure_message,
        .title = values.title,
        .slug = values.slug,
        .summary = values.summary,
        .body = values.body,
        .categories = category_options.items,
        .media = media_options.items,
    });
}
