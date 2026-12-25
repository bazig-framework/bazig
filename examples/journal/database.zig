const std = @import("std");
const db = @import("bazig_sqlite");
const articles = @import("models/articles.zig");

/// Never edit one that has been applied.
pub const migrations = [_]db.Migration{
    db.auth.schema,
    .{ .id = "0002_categories", .up = @embedFile("migrations/0002_categories.up.sql"), .down = @embedFile("migrations/0002_categories.down.sql") },
    .{ .id = "0003_articles", .up = @embedFile("migrations/0003_articles.up.sql"), .down = @embedFile("migrations/0003_articles.down.sql") },
    .{ .id = "0004_media", .up = @embedFile("migrations/0004_media.up.sql"), .down = @embedFile("migrations/0004_media.down.sql") },
    .{ .id = "0005_category_feed", .up = @embedFile("migrations/0005_category_feed.up.sql"), .down = @embedFile("migrations/0005_category_feed.down.sql") },
};

pub const seeders = [_]db.Seeder{
    .{ .name = "demo editor and articles", .run = demo },
};

/// Never seed real credentials.
pub const demo_username = "editor";
pub const demo_password = "journal demo passphrase";

fn demo(seed: db.Seed) !void {
    try db.auth.register(seed.conn, seed.io, seed.gpa, demo_username, demo_password);
    const author = seed.conn.lastInsertRowId();
    try seed.conn.exec("INSERT INTO categories(name, slug) VALUES('Releases', 'releases'), ('Guides', 'guides')", &.{});
    const now = std.Io.Clock.real.now(seed.io).toSeconds();
    var arena = std.heap.ArenaAllocator.init(seed.gpa);
    defer arena.deinit();
    const samples = [_]struct { articles.Draft, bool }{
        .{ .{ .title = "Welcome to Bazig Journal", .slug = "welcome", .summary = "A publishing example built with Zig, SQLite and Bazig.", .body = "<p>Journal is the reference application for <strong>Bazig 0.1.0</strong>. Sign in at <a href=\"/login\">/login</a> to write.</p>", .category_id = 1 }, true },
        .{ .{ .title = "Writing your first article", .slug = "first-article", .summary = "Drafts, previews and publishing.", .body = "<h2>Drafts</h2><p>Save a draft, preview it, then publish when ready.</p><ul><li>Drafts stay private.</li><li>Search covers published articles.</li></ul>", .category_id = 2 }, true },
        .{ .{ .title = "Unfinished thoughts", .slug = "unfinished", .summary = "A draft only editors can see.", .body = "<p>Still writing.</p>", .category_id = null }, false },
    };
    for (samples, 0..) |sample, i| {
        const id = try articles.insert(seed.conn, arena.allocator(), author, sample[0], now);
        if (sample[1]) try articles.publish(seed.conn, id, now - @as(i64, @intCast(i)) * 3600);
    }
}
