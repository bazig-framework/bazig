const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const Allocator = std.mem.Allocator;
const db = @import("bazig_db");
const storage = @import("bazig_storage");
const cache = @import("bazig_cache");
const queue = @import("bazig_queue");
const events = @import("bazig_events");
const mail = @import("bazig_mail");
const notifications = @import("bazig_notifications");
const services = @import("bazig_services");
const redis = @import("bazig_redis");

pub const notify_channel = "services:notifications";

pub const schema: db.Migration = .{ .id = "0100_services_example", .kind = .{ .schema = .{ .up = up, .down = down } } };
fn up(s: *db.Schema) !void {
    try s.createTable("articles", &.{ .id("id"), .string("title", 200, .{}), .bigInt("published_ms", .{ .nullable = true }) });
    try s.createTable("assets", &.{
        .id("id"),            .bigInt("article_id", .{}),                   .string("object_key", 200, .{}),
        .bigInt("size", .{}), .string("digest", 64, .{ .nullable = true }), .bigInt("processed_ms", .{ .nullable = true }),
    });
    try s.createTable("subscribers", &.{ .id("id"), .bigInt("user_id", .{}), .string("email", 254, .{}) });
}
fn down(s: *db.Schema) !void {
    try s.dropTable("subscribers");
    try s.dropTable("assets");
    try s.dropTable("articles");
}

/// Files being uploaded. A row outlives its upload only when no asset claimed the file.
pub const uploads_schema: db.Migration = .{ .id = "0101_services_uploads", .kind = .{ .schema = .{ .up = uploadsUp, .down = uploadsDown } } };
fn uploadsUp(s: *db.Schema) !void {
    try s.createTable("uploads", &.{ .id("id"), .string("object_key", 200, .{}), .bigInt("started_ms", .{}) });
}
fn uploadsDown(s: *db.Schema) !void {
    try s.dropTable("uploads");
}

/// Framework tables first, then the example's own.
pub const migrations = [_]db.Migration{ queue.Sql.schema, queue.workers.schema, notifications.Inbox.schema, @import("bazig_scheduler").schema, notifications.Inbox.deliveries_schema, schema, uploads_schema };

/// Uploads larger than this are refused while streaming.
pub const max_asset_bytes = 8 * 1024 * 1024;

/// Must exceed the longest upload. An older one fails with `error.UploadExpired`.
const upload_ttl_ms = 86_400_000;

pub const ProcessAsset = struct {
    pub const id = "asset.process";
    pub const version = 1;
    pub const Payload = struct { asset_id: i64 };

    pub fn handle(ctx: *queue.Context, p: Payload) !void {
        const media = ctx.state(Media);
        const key = try objectKey(media.conn, ctx.allocator, p.asset_id) orelse return error.AssetMissing;
        var buf: [4096]u8 = undefined;
        var hashing: Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&buf);
        const size = try media.disk.readStream(key, &hashing.writer, .{ .max_bytes = max_asset_bytes });
        try hashing.writer.flush();
        var digest: [32]u8 = undefined;
        hashing.hasher.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        try media.disk.put(try std.fmt.allocPrint(ctx.allocator, "processed/{d}.sha256", .{p.asset_id}), &hex);
        try media.conn.exec("UPDATE assets SET size=$1,digest=$2,processed_ms=$3 WHERE id=$4", &.{ .{ .int = @intCast(size) }, .{ .text = &hex }, .{ .int = media.clock.wallMs() }, .{ .int = p.asset_id } });
        media.invalidate();
    }
};

pub const Published = struct { article_id: i64, title: []const u8 };

pub const NotifySubscribers = struct {
    pub const id = "article.notify-subscribers";
    pub const version = 1;
    pub const Payload = Published;

    pub fn handle(ctx: *queue.Context, event: Payload) !void {
        const media = ctx.state(Media);
        var q = media.jobs();
        var tx = try media.conn.begin();
        defer tx.deinit();
        // The marker commits with the deliveries, so a repeat of this job adds none.
        var marker: [48]u8 = undefined;
        if (!try q.beginEffect(try std.fmt.bufPrint(&marker, "article.published:{d}", .{event.article_id}))) return;
        const notice: ArticlePublished = .{ .article_id = event.article_id, .title = event.title };
        // One page holds 16 UTF-8 addresses of up to 254 characters plus a serialized job.
        var page = std.heap.FixedBufferAllocator.init(try ctx.allocator.alloc(u8, 24 * 1024));
        defer ctx.allocator.free(page.buffer);
        const scratch = page.allocator();
        q.gpa = scratch;
        var last: i64 = 0;
        while (true) {
            page.reset();
            const recipients = try subscribers(media.conn, scratch, &last, std.math.maxInt(i64));
            for (recipients) |recipient| try media.dispatcher.queue(NotifyJobs, &q, ctx.io, recipient, notice, .{ .queue = "notify", .correlation_id = ctx.correlation_id });
            if (recipients.len < page_size) break;
        }
        try tx.commit();
        const pool = media.redis orelse return;
        // Live events are best effort. Only publish after the durable jobs have committed.
        var after: i64 = 0;
        while (after < last) {
            page.reset();
            const recipients = try subscribers(media.conn, scratch, &after, last);
            for (recipients) |recipient| {
                const payload = try std.json.Stringify.valueAlloc(scratch, .{
                    .article_id = event.article_id,
                    .title = event.title,
                    .user_id = recipient.id,
                }, .{});
                defer scratch.free(payload);
                publishLive(pool, scratch, payload);
            }
            if (recipients.len < page_size) break;
        }
    }
};

const page_size = 16;

/// Copies one page into scratch so the connection can write while dispatching.
fn subscribers(conn: db.Conn, scratch: Allocator, after: *i64, last: i64) ![]const notifications.Recipient {
    var rows = try conn.query("SELECT id,user_id,email FROM subscribers WHERE id>$1 AND id<=$2 ORDER BY id LIMIT $3", &.{ .{ .int = after.* }, .{ .int = last }, .{ .int = page_size } });
    defer rows.deinit();
    const list = try scratch.alloc(notifications.Recipient, page_size);
    var n: usize = 0;
    while (try rows.next()) : (n += 1) {
        after.* = try rows.int(0);
        list[n] = .{ .id = try rows.int(1), .email = .{ .email = try scratch.dupe(u8, try rows.text(2)) } };
    }
    return list[0..n];
}

fn publishLive(pool: *redis.Pool, gpa: Allocator, payload: []const u8) void {
    var conn = pool.acquire() catch |err| return std.log.warn("live notification skipped: {t}", .{err});
    defer pool.release(conn);
    var reply = conn.command(gpa, &.{ "PUBLISH", notify_channel, payload }) catch |err| return std.log.warn("live notification skipped: {t}", .{err});
    reply.deinit();
}

pub const ArticlePublished = struct {
    article_id: i64,
    title: []const u8,

    pub const id = "article.published";
    pub const via = [_][]const u8{ "database", "mail" };
    pub fn toMail(n: ArticlePublished, _: notifications.Recipient) PublishedMail {
        return .{ .title = n.title };
    }
};

pub const PublishedMail = struct {
    title: []const u8,
    pub const id = "mail.article-published";
    pub fn subject(m: PublishedMail, w: *Writer) Writer.Error!void {
        try w.print("New article: {s}", .{m.title});
    }
    pub fn html(m: PublishedMail, w: *Writer) Writer.Error!void {
        try w.print("<p>{f} is now published.</p>", .{mail.escape(m.title)});
    }
};

pub const MediaJobs = queue.Registry(.{ ProcessAsset, NotifySubscribers });
pub const NotifyJobs = queue.Registry(.{notifications.Job(ArticlePublished)});

pub const Reads = struct {
    store: cache.Memory,

    pub fn invalidate(r: *Reads) void {
        _ = r.store.flushTag("articles") catch {};
    }
    pub fn handle(r: *Reads, _: Published) !void {
        r.invalidate();
    }
};

pub const Media = struct {
    conn: db.Conn,
    gpa: Allocator,
    io: Io,
    clock: services.Clock,
    disk: storage.Disk,
    dispatcher: *const notifications.Dispatcher,
    reads: ?*Reads = null,
    redis: ?*redis.Pool = null,

    pub fn jobs(m: *const Media) queue.Sql {
        return .{ .conn = m.conn, .gpa = m.gpa, .io = m.io, .clock = m.clock };
    }
    fn invalidate(m: *Media) void {
        if (m.reads) |r| r.invalidate();
    }
};

pub fn createArticle(conn: db.Conn, title: []const u8) !i64 {
    return insertId(conn, "INSERT INTO articles (title) VALUES ($1)", &.{.{ .text = title }});
}

fn insertId(conn: db.Conn, comptime sql: []const u8, params: []const db.Value) !i64 {
    var rows = try conn.query(sql ++ " RETURNING id", params);
    defer rows.deinit();
    if (!try rows.next()) return error.InsertFailed;
    const id = try rows.int(0);
    // SQLite reports a failed commit only after the last row.
    _ = try rows.next();
    return id;
}

pub fn subscribe(conn: db.Conn, user_id: i64, email: []const u8) !void {
    try conn.exec("INSERT INTO subscribers (user_id,email) VALUES ($1,$2)", &.{ .{ .int = user_id }, .{ .text = email } });
}

/// Borrows the pool and disk through the call. After an error, `maintain` deletes any unclaimed file.
pub fn storeAsset(state: anytype, article_id: i64, input: *Io.Reader, correlation_id: []const u8) !i64 {
    var random: [16]u8 = undefined;
    state.io.random(&random);
    var key_buf: [64]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buf, "articles/{d}/{x}", .{ article_id, &random });
    const started_ms = state.clock.wallMs();
    const upload_id = recordUpload(&state.pool, key, started_ms, article_id) catch |err| switch (err) {
        error.InsertFailed => return error.ArticleNotFound,
        else => return err,
    };
    const size = try state.disk.writeStream(key, input, .{ .max_bytes = max_asset_bytes });
    const raw = try state.pool.acquire();
    defer state.pool.release(raw);
    const q = queue.Sql{ .conn = raw.db(), .gpa = state.gpa, .io = state.io, .clock = state.clock };
    var tx = try q.conn.begin();
    defer tx.deinit();
    try q.conn.exec("DELETE FROM uploads WHERE id=$1 AND started_ms>=$2", &.{ .{ .int = upload_id }, .{ .int = state.clock.wallMs() - upload_ttl_ms } });
    if (q.conn.changes() != 1) {
        // Maintenance may have retired the row before the file appeared. Leave deletion to its next run.
        try q.conn.exec("INSERT INTO uploads (id,object_key,started_ms) VALUES ($1,$2,$3) ON CONFLICT (id) DO NOTHING", &.{
            .{ .int = upload_id }, .{ .text = key }, .{ .int = started_ms },
        });
        try tx.commit();
        return error.UploadExpired;
    }
    // Maintenance may have deleted the file and rolled back. Check under the claim lock.
    if (!try state.disk.exists(key)) return error.UploadExpired;
    const asset_id = try insertId(q.conn, "INSERT INTO assets (article_id,object_key,size) VALUES ($1,$2,$3)", &.{ .{ .int = article_id }, .{ .text = key }, .{ .int = @intCast(size) } });
    try MediaJobs.dispatch(&q, ProcessAsset, .{ .asset_id = asset_id }, .{ .queue = "media", .correlation_id = correlation_id });
    try tx.commit();
    return asset_id;
}

/// Commits without waiting for the disk, because a power cut that forgets the row costs one stray file.
/// A killed process forgets nothing.
fn recordUpload(pool: anytype, key: []const u8, now_ms: i64, article_id: i64) !i64 {
    const sql = "INSERT INTO uploads (object_key,started_ms) SELECT $1,CAST($2 AS BIGINT) FROM articles WHERE id=$3";
    const params = [_]db.Value{ .{ .text = key }, .{ .int = now_ms }, .{ .int = article_id } };
    const raw = try pool.acquire();
    const conn = raw.db();
    if (conn.dialect == .postgres) {
        defer pool.release(raw);
        return insertId(conn, sql ++ " AND set_config('synchronous_commit','off',true)='off'", &params);
    }
    // Even a lost reply to NORMAL may have changed the connection.
    defer if (conn.script("PRAGMA synchronous=FULL")) pool.release(raw) else |_| pool.sqlite.discard(raw.sqlite);
    try conn.script("PRAGMA synchronous=NORMAL");
    return insertId(conn, sql, &params);
}

pub fn publish(store: queue.Sql, reads: *Reads, gpa: Allocator, article_id: i64, correlation_id: []const u8) !bool {
    var q = store;
    var tx = try events.Transaction.begin(q.conn, gpa, .{});
    defer tx.deinit();
    try q.conn.exec("UPDATE articles SET published_ms=$1 WHERE id=$2 AND published_ms IS NULL", &.{ .{ .int = q.clock.wallMs() }, .{ .int = article_id } });
    if (q.conn.changes() != 1) return false;
    var title_buf: [200]u8 = undefined;
    const title = try articleTitle(q.conn, article_id, &title_buf);
    const bus = events.Bus(Published){ .listeners = &.{
        .queued(MediaJobs, NotifySubscribers, &q, .{ .queue = "events" }),
        .sync(reads, .{ .after_commit = true }),
    } };
    try bus.emitCorrelated(.{ .article_id = article_id, .title = title }, &tx, correlation_id);
    const outcome = tx.commit() catch |err| {
        // The commit may still have been applied, and then the cached draft is stale.
        reads.invalidate();
        return err;
    };
    if (outcome.first_error) |err| std.log.warn("after publishing article {d}: {t}", .{ article_id, err });
    return true;
}

/// The caller frees the result.
pub fn readArticle(conn: db.Conn, reads: *Reads, gpa: Allocator, article_id: i64, hit: *bool) !?[]u8 {
    var key_buf: [32]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buf, "article:{d}", .{article_id});
    if (try reads.store.get(gpa, key)) |bytes| {
        hit.* = true;
        return bytes;
    }
    hit.* = false;
    var rows = try conn.query("SELECT a.title,CASE WHEN a.published_ms IS NULL THEN 0 ELSE 1 END,(SELECT COUNT(*) FROM assets WHERE article_id=a.id),(SELECT COUNT(*) FROM assets WHERE article_id=a.id AND processed_ms IS NOT NULL) FROM articles a WHERE a.id=$1", &.{.{ .int = article_id }});
    defer rows.deinit();
    if (!try rows.next()) return null;
    const json = try std.json.Stringify.valueAlloc(gpa, .{
        .id = article_id,
        .title = try rows.text(0),
        .published = try rows.int(1) == 1,
        .assets = try rows.int(2),
        .processed = try rows.int(3),
    }, .{});
    errdefer gpa.free(json);
    try reads.store.put(key, json, .{ .ttl_ms = 60_000, .tags = &.{"articles"} });
    return json;
}

pub fn maintain(conn: db.Conn, gpa: Allocator, io: Io, clock: services.Clock, disk: storage.Disk) !void {
    const day = 86_400_000;
    const inbox = notifications.Inbox{ .conn = conn, .clock = clock };
    _ = try inbox.prune(.{ .read_ms = 30 * day, .all_ms = 180 * day });
    const q = queue.Sql{ .conn = conn, .gpa = gpa, .io = io, .clock = clock };
    _ = try q.prune(clock.wallMs() - 30 * day);
    try discardUploads(conn, disk, clock.wallMs() - upload_ttl_ms);
}

/// Deletes files that no asset claimed. A failure leaves its row for the next run.
fn discardUploads(conn: db.Conn, disk: storage.Disk, before_ms: i64) !void {
    var failure: ?anyerror = null;
    var last: i64 = 0;
    while (true) {
        var key_buf: [200]u8 = undefined;
        const key = blk: {
            var rows = try conn.query("SELECT id,object_key FROM uploads WHERE id>$1 AND started_ms<$2 ORDER BY id LIMIT 1", &.{ .{ .int = last }, .{ .int = before_ms } });
            defer rows.deinit();
            if (!try rows.next()) break;
            last = try rows.int(0);
            break :blk try std.fmt.bufPrint(&key_buf, "{s}", .{try rows.text(1)});
        };
        discardUpload(conn, disk, last, key) catch |err| {
            if (err == error.Canceled) return err;
            failure = err;
        };
    }
    if (failure) |err| return err;
}

fn discardUpload(conn: db.Conn, disk: storage.Disk, id: i64, key: []const u8) !void {
    var tx = try conn.begin();
    defer tx.deinit();
    try conn.exec("DELETE FROM uploads WHERE id=$1", &.{.{ .int = id }});
    if (conn.changes() != 1) return; // The upload finished first.
    disk.delete(key) catch |err| if (err != error.FileNotFound) return err;
    try tx.commit();
}

/// IDs of retained failed jobs, oldest first, for `queue.Sql.inspect` and `retry`.
pub fn failedJobs(conn: db.Conn, out: []i64) ![]i64 {
    var rows = try conn.query("SELECT id FROM bazig_jobs WHERE failed_ms IS NOT NULL ORDER BY id LIMIT $1", &.{.{ .int = @intCast(out.len) }});
    defer rows.deinit();
    var n: usize = 0;
    while (try rows.next()) : (n += 1) out[n] = try rows.int(0);
    return out[0..n];
}

fn articleTitle(conn: db.Conn, id: i64, buf: []u8) ![]const u8 {
    var rows = try conn.query("SELECT title FROM articles WHERE id=$1", &.{.{ .int = id }});
    defer rows.deinit();
    if (!try rows.next()) return error.ArticleNotFound;
    const title = try rows.text(0);
    if (title.len > buf.len) return error.TitleTooLong;
    @memcpy(buf[0..title.len], title);
    return buf[0..title.len];
}

fn objectKey(conn: db.Conn, gpa: Allocator, asset_id: i64) !?[]const u8 {
    var rows = try conn.query("SELECT object_key FROM assets WHERE id=$1", &.{.{ .int = asset_id }});
    defer rows.deinit();
    if (!try rows.next()) return null;
    return try gpa.dupe(u8, try rows.text(0));
}
