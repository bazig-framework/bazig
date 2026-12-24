const std = @import("std");
const bazig = @import("bazig");
const view = @import("bazig_view");
const App = @import("../app.zig").App;
const layout = @import("../layout.zig");
const articles = @import("../models/articles.zig");
const categories = @import("../models/categories.zig");

fn pageNumber(query: bazig.Form) ?u32 {
    const raw = query.get("page") orelse return 1;
    const page = std.fmt.parseInt(u32, raw, 10) catch return null;
    return if (page >= 1 and page <= articles.max_page) page else null;
}

const SummaryRow = struct {
    href: []const u8,
    title: []const u8,
    summary: []const u8,
    date: ?[]const u8,
    category_name: ?[]const u8,
    category_href: ?[]const u8,
};

/// Copy one listing page into request storage so the rows can close before rendering.
fn collectSummaries(allocator: std.mem.Allocator, listing: *articles.Listing) ![]SummaryRow {
    var rows: std.ArrayList(SummaryRow) = .empty;
    while (try listing.next()) |item| {
        try rows.append(allocator, .{
            .href = try std.fmt.allocPrint(allocator, "/articles/{s}", .{item.slug}),
            .title = try allocator.dupe(u8, item.title),
            .summary = try allocator.dupe(u8, item.summary),
            .date = try layout.dateAlloc(allocator, item.published_at),
            .category_name = if (item.category_name) |name| try allocator.dupe(u8, name) else null,
            .category_href = if (item.category_slug) |slug| try std.fmt.allocPrint(allocator, "/categories/{s}", .{slug}) else null,
        });
    }
    return rows.items;
}

const CategoryLink = struct {
    href: []const u8,
    name: []const u8,
    separator: bool,
};

pub fn home(ctx: *bazig.Context) !void {
    const query = try ctx.queryParams() orelse return;
    const page = pageNumber(query) orelse return layout.notFound(ctx);
    const allocator = ctx.allocator();
    const t = layout.translations(ctx);
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    var listing = try articles.published(conn, page);
    defer listing.deinit();
    const summaries = try collectSummaries(allocator, &listing);
    const more = try listing.more();
    if (summaries.len == 0 and page > 1) return layout.notFound(ctx);
    var links: std.ArrayList(CategoryLink) = .empty;
    if (page == 1) {
        var list = try categories.all(conn);
        defer list.deinit();
        while (try list.next()) |entry| try links.append(allocator, .{
            .href = try std.fmt.allocPrint(allocator, "/categories/{s}", .{entry.slug}),
            .name = try allocator.dupe(u8, entry.name),
            .separator = links.items.len > 0,
        });
    }
    try layout.render(ctx, @import("journal_home"), t, t.text("journal.home.title"), .public, false, .{
        .t = t,
        .articles = summaries,
        .has_articles = summaries.len > 0,
        .pager = try layout.pager(allocator, "/", "", page, more),
        .categories = links.items,
        .has_categories = links.items.len > 0,
    });
}

pub fn article(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    var found = try articles.findPublished(conn, ctx.param("slug").?) orelse return layout.notFound(ctx);
    defer found.deinit();
    try render(ctx, found.article, .public);
}

/// `item` must stay valid through this call; request storage owns the formatted date and links.
pub fn render(ctx: *bazig.Context, item: articles.Article, area: layout.Area) !void {
    const t = layout.translations(ctx);
    const allocator = ctx.allocator();
    const preview = area == .editor;
    const notice = if (std.mem.eql(u8, item.status, "published"))
        t.text("journal.preview.published")
    else
        t.text("journal.preview.draft");
    try layout.render(ctx, @import("journal_article"), t, item.title, area, false, .{
        .t = t,
        .title = item.title,
        .preview = preview,
        .notice = notice,
        .edit_href = try std.fmt.allocPrint(allocator, "/admin/articles/{d}/edit", .{item.id}),
        .date = try layout.dateAlloc(allocator, item.published_at),
        .category_name = item.category_name,
        .category_href = if (item.category_slug) |slug| try std.fmt.allocPrint(allocator, "/categories/{s}", .{slug}) else null,
        .body = view.trusted(item.body_html),
    });
}

pub fn category(ctx: *bazig.Context) !void {
    const query = try ctx.queryParams() orelse return;
    const page = pageNumber(query) orelse return layout.notFound(ctx);
    const allocator = ctx.allocator();
    const t = layout.translations(ctx);
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const found = try categories.findBySlug(conn, allocator, ctx.param("slug").?) orelse return layout.notFound(ctx);
    var listing = try articles.inCategory(conn, found.id, page);
    defer listing.deinit();
    const summaries = try collectSummaries(allocator, &listing);
    const more = try listing.more();
    if (summaries.len == 0 and page > 1) return layout.notFound(ctx);
    var path_buf: [160]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/categories/{s}", .{found.slug});
    try layout.render(ctx, @import("journal_category"), t, found.name, .public, false, .{
        .t = t,
        .name = found.name,
        .articles = summaries,
        .has_articles = summaries.len > 0,
        .pager = try layout.pager(allocator, path, "", page, more),
    });
}

const HitRow = struct {
    href: []const u8,
    title: []const u8,
    date: ?[]const u8,
    snippet_html: []const u8,

    pub fn snippet(self: @This()) view.TrustedHtml {
        return view.trusted(self.snippet_html);
    }
};

pub fn search(ctx: *bazig.Context) !void {
    const query = try ctx.queryParams() orelse return;
    const page = pageNumber(query) orelse return layout.notFound(ctx);
    const text = std.mem.trim(u8, query.get("q") orelse "", " \t\r\n");
    const allocator = ctx.allocator();
    const t = layout.translations(ctx);
    var expression_buffer: [1024]u8 = undefined;
    const expression = if (text.len <= 256) articles.matchExpression(&expression_buffer, text) else null;
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    var hits: std.ArrayList(HitRow) = .empty;
    var searched = false;
    var more = false;
    if (expression) |e| {
        searched = true;
        var results = try articles.search(conn, e, page);
        defer results.deinit();
        while (try results.next()) |hit| try hits.append(allocator, .{
            .href = try std.fmt.allocPrint(allocator, "/articles/{s}", .{hit.slug}),
            .title = try allocator.dupe(u8, hit.title),
            .date = try layout.dateAlloc(allocator, hit.published_at),
            .snippet_html = try layout.snippetAlloc(allocator, hit.snippet),
        });
        more = try results.more();
    }
    if (hits.items.len == 0 and page > 1) return layout.notFound(ctx);
    var pager: layout.Pager = .{};
    if (searched) {
        var prefix: std.Io.Writer.Allocating = .init(allocator);
        defer prefix.deinit();
        try prefix.writer.writeAll("q=");
        try layout.urlEncode(&prefix.writer, text);
        pager = try layout.pager(allocator, "/search", prefix.written(), page, more);
    }
    try layout.render(ctx, @import("journal_search"), t, t.text("journal.search.title"), .public, false, .{
        .t = t,
        .query = text,
        .searched = searched,
        .has_hits = hits.items.len > 0,
        .hits = hits.items,
        .pager = pager,
        .show_hint = !searched and text.len > 0,
    });
}
