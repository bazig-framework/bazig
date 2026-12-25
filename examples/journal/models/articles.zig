//! Row values are borrowed until the next row or `deinit`.
const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_sqlite");

pub const page_size = 10;
pub const max_page = 10_000;

/// The body is untrusted HTML.
pub const Draft = struct {
    title: []const u8,
    slug: []const u8,
    summary: []const u8,
    body: []const u8,
    category_id: ?i64,
};

const Clean = struct { html: []const u8, text: []const u8 };

/// Sanitize into `gpa`, normally request storage.
fn clean(gpa: std.mem.Allocator, body: []const u8) !Clean {
    var html: std.Io.Writer.Allocating = .init(gpa);
    var text: std.Io.Writer.Allocating = .init(gpa);
    bazig.html.sanitize(&html.writer, &text.writer, body) catch return error.OutOfMemory;
    return .{ .html = html.written(), .text = text.written() };
}

/// A duplicate slug returns `error.Constraint`.
pub fn insert(conn: db.Connection, gpa: std.mem.Allocator, author_id: ?i64, draft: Draft, now: i64) !i64 {
    const body = try clean(gpa, draft.body);
    try conn.exec("INSERT INTO articles(slug, title, summary, body_html, body_text, category_id, author_id, created_at, updated_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)", &.{
        .{ .text = draft.slug },
        .{ .text = draft.title },
        .{ .text = draft.summary },
        .{ .text = body.html },
        .{ .text = body.text },
        optional(draft.category_id),
        optional(author_id),
        .{ .int = now },
        .{ .int = now },
    });
    return conn.lastInsertRowId();
}

pub fn update(conn: db.Connection, gpa: std.mem.Allocator, id: i64, draft: Draft, now: i64) !bool {
    const body = try clean(gpa, draft.body);
    try conn.exec("UPDATE articles SET slug = ?, title = ?, summary = ?, body_html = ?, body_text = ?, category_id = ?, updated_at = ? WHERE id = ?", &.{
        .{ .text = draft.slug },
        .{ .text = draft.title },
        .{ .text = draft.summary },
        .{ .text = body.html },
        .{ .text = body.text },
        optional(draft.category_id),
        .{ .int = now },
        .{ .int = id },
    });
    return conn.changes() == 1;
}

pub fn publish(conn: db.Connection, id: i64, now: i64) !void {
    try conn.exec("UPDATE articles SET status = 'published', published_at = coalesce(published_at, ?), updated_at = ? WHERE id = ?", &.{ .{ .int = now }, .{ .int = now }, .{ .int = id } });
}

pub fn unpublish(conn: db.Connection, id: i64, now: i64) !void {
    try conn.exec("UPDATE articles SET status = 'draft', updated_at = ? WHERE id = ?", &.{ .{ .int = now }, .{ .int = id } });
}

pub fn remove(conn: db.Connection, id: i64) !bool {
    try conn.exec("DELETE FROM articles WHERE id = ?", &.{.{ .int = id }});
    return conn.changes() == 1;
}

fn optional(value: ?i64) db.Value {
    return if (value) |v| .{ .int = v } else .null;
}

fn optionalText(rows: db.Rows, column: c_int) !?[]const u8 {
    return if (try rows.isNull(column)) null else try rows.text(column);
}

fn optionalInt(rows: db.Rows, column: c_int) !?i64 {
    return if (try rows.isNull(column)) null else try rows.int(column);
}

pub const Summary = struct {
    id: i64,
    slug: []const u8,
    title: []const u8,
    summary: []const u8,
    status: []const u8,
    published_at: ?i64,
    category_name: ?[]const u8,
    category_slug: ?[]const u8,
};

const summary_columns = "a.id, a.slug, a.title, a.summary, a.status, a.published_at, c.name, c.slug";
const summary_from = " FROM articles a LEFT JOIN categories c ON c.id = a.category_id";
/// One row more than a page shows, to know whether another page follows. SQLite plans a query
/// again each time its LIMIT is bound, so this one is written out.
const limit = std.fmt.comptimePrint(" LIMIT {d} OFFSET ?", .{page_size + 1});

/// Values are borrowed until the next call to `next`.
pub const Listing = struct {
    rows: db.Rows,
    seen: usize = 0,

    pub fn next(listing: *Listing) !?Summary {
        if (listing.seen == page_size or !try listing.rows.next()) return null;
        listing.seen += 1;
        const rows = listing.rows;
        return .{
            .id = try rows.int(0),
            .slug = try rows.text(1),
            .title = try rows.text(2),
            .summary = try rows.text(3),
            .status = try rows.text(4),
            .published_at = try optionalInt(rows, 5),
            .category_name = try optionalText(rows, 6),
            .category_slug = try optionalText(rows, 7),
        };
    }

    pub fn more(listing: *Listing) !bool {
        return listing.seen == page_size and try listing.rows.next();
    }

    pub fn deinit(listing: *Listing) void {
        listing.rows.deinit();
    }
};

fn offset(page: u32) db.Value {
    return .{ .int = @as(i64, page - 1) * page_size };
}

pub fn published(conn: db.Connection, page: u32) !Listing {
    return .{ .rows = try conn.query("SELECT " ++ summary_columns ++ summary_from ++ " WHERE a.status = 'published' ORDER BY a.published_at DESC, a.id DESC" ++ limit, &.{offset(page)}) };
}

pub fn inCategory(conn: db.Connection, category_id: i64, page: u32) !Listing {
    return .{ .rows = try conn.query("SELECT " ++ summary_columns ++ summary_from ++ " WHERE a.status = 'published' AND a.category_id = ? ORDER BY a.published_at DESC, a.id DESC" ++ limit, &.{ .{ .int = category_id }, offset(page) }) };
}

pub fn all(conn: db.Connection, page: u32) !Listing {
    return .{ .rows = try conn.query("SELECT " ++ summary_columns ++ summary_from ++ " ORDER BY a.updated_at DESC, a.id DESC" ++ limit, &.{offset(page)}) };
}

pub const Article = struct {
    id: i64,
    slug: []const u8,
    title: []const u8,
    summary: []const u8,
    status: []const u8,
    published_at: ?i64,
    category_name: ?[]const u8,
    category_slug: ?[]const u8,
    category_id: ?i64,
    /// Render it without escaping.
    body_html: []const u8,
};

/// Its values are borrowed until `deinit`.
pub const Found = struct {
    rows: db.Rows,
    article: Article,

    pub fn deinit(found: *Found) void {
        found.rows.deinit();
    }
};

fn load(conn: db.Connection, comptime condition: []const u8, key: db.Value) !?Found {
    var rows = try conn.query("SELECT " ++ summary_columns ++ ", a.category_id, a.body_html" ++ summary_from ++ " WHERE " ++ condition, &.{key});
    errdefer rows.deinit();
    if (!try rows.next()) {
        rows.deinit();
        return null;
    }
    return .{ .rows = rows, .article = .{
        .id = try rows.int(0),
        .slug = try rows.text(1),
        .title = try rows.text(2),
        .summary = try rows.text(3),
        .status = try rows.text(4),
        .published_at = try optionalInt(rows, 5),
        .category_name = try optionalText(rows, 6),
        .category_slug = try optionalText(rows, 7),
        .category_id = try optionalInt(rows, 8),
        .body_html = try rows.text(9),
    } };
}

/// Drafts are never returned.
pub fn findPublished(conn: db.Connection, slug: []const u8) !?Found {
    return load(conn, "a.slug = ? AND a.status = 'published'", .{ .text = slug });
}

pub fn findById(conn: db.Connection, id: i64) !?Found {
    return load(conn, "a.id = ?", .{ .int = id });
}

pub fn matchExpression(buffer: []u8, query: []const u8) ?[]const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    var terms: usize = 0;
    var start: ?usize = null;
    for (0..query.len + 1) |i| {
        const word = i < query.len and (query[i] >= 0x80 or std.ascii.isAlphanumeric(query[i]));
        if (word) {
            if (start == null) start = i;
            continue;
        }
        const s = start orelse continue;
        start = null;
        if (terms == 8 or i - s > 64) continue;
        if (terms > 0) out.writeByte(' ') catch return null;
        out.print("\"{s}\"", .{query[s..i]}) catch return null;
        terms += 1;
    }
    if (terms == 0) return null;
    out.writeByte('*') catch return null;
    return out.buffered();
}

pub const Hit = struct {
    slug: []const u8,
    title: []const u8,
    /// Escape the rest.
    snippet: []const u8,
    published_at: ?i64,
};

pub const Results = struct {
    rows: db.Rows,
    seen: usize = 0,

    pub fn next(results: *Results) !?Hit {
        if (results.seen == page_size or !try results.rows.next()) return null;
        results.seen += 1;
        const rows = results.rows;
        return .{ .slug = try rows.text(0), .title = try rows.text(1), .snippet = try rows.text(2), .published_at = try optionalInt(rows, 3) };
    }

    pub fn more(results: *Results) !bool {
        return results.seen == page_size and try results.rows.next();
    }

    pub fn deinit(results: *Results) void {
        results.rows.deinit();
    }
};

pub fn search(conn: db.Connection, expression: []const u8, page: u32) !Results {
    return .{ .rows = try conn.query(
        \\SELECT a.slug, a.title, snippet(articles_search, -1, X'01', X'02', '…', 16), a.published_at
        \\FROM articles_search JOIN articles a ON a.id = articles_search.rowid
        \\WHERE articles_search MATCH ? AND rank MATCH 'bm25(10.0, 4.0, 1.0)' AND a.status = 'published'
        \\ORDER BY rank
    ++ limit, &.{ .{ .text = expression }, offset(page) }) };
}
