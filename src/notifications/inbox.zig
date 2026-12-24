//! Borrows one connection, like `queue.Sql`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const db = @import("bazig_db");
const services = @import("bazig_services");
const root = @import("root.zig");
const Inbox = @This();

conn: db.Conn,
clock: services.Clock,
max_data_bytes: usize = 16384,

pub const schema: db.Migration = .{ .id = "0004_bazig_notifications", .kind = .{ .schema = .{ .up = up, .down = down } } };
fn up(s: *db.Schema) !void {
    try s.createTable("bazig_notifications", &.{
        .id("id"),                  .bigInt("owner_id", .{}),                  .string("kind", 96, .{}), .text("data", .{}),
        .bigInt("created_ms", .{}), .bigInt("read_ms", .{ .nullable = true }),
    });
    try s.createIndex("bazig_notifications_owner", "bazig_notifications", &.{ "owner_id", "id" }, false);
    try s.createIndex("bazig_notifications_age", "bazig_notifications", &.{"created_ms"}, false);
}
fn down(s: *db.Schema) !void {
    try s.dropTable("bazig_notifications");
}

/// Lets a retried job store its delivery only once. `send` needs it after `schema`.
pub const deliveries_schema: db.Migration = .{ .id = "0006_bazig_notification_deliveries", .kind = .{ .schema = .{ .up = deliveriesUp, .down = deliveriesDown } } };
fn deliveriesUp(s: *db.Schema) !void {
    try s.addColumn("bazig_notifications", .string("delivery_key", 64, .{ .nullable = true }));
    try s.createIndex("bazig_notifications_delivery", "bazig_notifications", &.{"delivery_key"}, true);
}
fn deliveriesDown(s: *db.Schema) !void {
    try s.dropIndex("bazig_notifications_delivery", "bazig_notifications");
    try s.dropColumn("bazig_notifications", "delivery_key");
}

pub fn channel(i: *Inbox) root.Channel {
    return .of("database", Inbox, i);
}

pub fn send(i: *Inbox, _: Allocator, _: Io, d: *const root.Delivery) !void {
    if (d.data.len > i.max_data_bytes) return error.PayloadTooLarge;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var owner: [8]u8 = undefined;
    std.mem.writeInt(i64, &owner, d.recipient.id, .little);
    for ([_]Bytes{ &owner, d.kind, "\x00", d.id }) |part| hash.update(part);
    const key = std.fmt.bytesToHex(hash.finalResult(), .lower);
    const insert = "INSERT INTO bazig_notifications (owner_id,kind,data,created_ms,delivery_key) VALUES (?,?,?,?,?)";
    const args = [_]db.Value{ num(d.recipient.id), text(d.kind), text(d.data), num(i.clock.wallMs()), if (d.id.len == 0) .null else text(&key) };
    _ = switch (i.conn.dialect) {
        .mysql => try i.exec(insert ++ " ON DUPLICATE KEY UPDATE delivery_key=delivery_key", &args),
        else => try i.exec(insert ++ " ON CONFLICT(delivery_key) DO NOTHING", &args),
    };
}

pub const Query = struct {
    limit: u16 = 20,
    before: ?i64 = null,
    unread_only: bool = false,
};
pub const Item = struct { id: i64, kind: Bytes, data: Bytes, created_ms: i64, read_ms: ?i64 };
/// Slices live until `deinit`.
pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    items: []Item,
    next: ?i64,
    pub fn deinit(p: *Page) void {
        p.arena.deinit();
        p.* = undefined;
    }
};

pub fn list(i: Inbox, gpa: Allocator, owner: i64, q: Query) !Page {
    if (q.limit == 0 or q.limit > 100) return error.InvalidQuery;
    const select = "SELECT id,kind,data,created_ms,read_ms FROM bazig_notifications WHERE owner_id=? AND id<?";
    const order = " ORDER BY id DESC LIMIT ?";
    const args = [_]db.Value{ num(owner), num(q.before orelse std.math.maxInt(i64)), num(q.limit + 1) };
    var rows = if (q.unread_only)
        try i.conn.query(statement(i.conn, select ++ " AND read_ms IS NULL" ++ order), &args)
    else
        try i.conn.query(statement(i.conn, select ++ order), &args);
    defer rows.deinit();
    var page: Page = .{ .arena = .init(gpa), .items = &.{}, .next = null };
    errdefer page.arena.deinit();
    const a = page.arena.allocator();
    var items: std.ArrayList(Item) = try .initCapacity(a, q.limit);
    while (try rows.next()) {
        if (items.items.len == q.limit) {
            page.next = items.items[items.items.len - 1].id;
            break;
        }
        items.appendAssumeCapacity(.{
            .id = try rows.int(0),
            .kind = try a.dupe(u8, try rows.text(1)),
            .data = try a.dupe(u8, try rows.text(2)),
            .created_ms = try rows.int(3),
            .read_ms = if (try rows.isNull(4)) null else try rows.int(4),
        });
    }
    page.items = items.items;
    return page;
}

pub fn unread(i: Inbox, owner: i64) !usize {
    var rows = try i.conn.query(statement(i.conn, "SELECT COUNT(*) FROM bazig_notifications WHERE owner_id=? AND read_ms IS NULL"), &.{num(owner)});
    defer rows.deinit();
    if (!try rows.next()) return error.NoCurrentRow;
    return @intCast(try rows.int(0));
}

/// False when the notification is missing, already read or owned by someone else.
pub fn markRead(i: Inbox, owner: i64, id: i64) !bool {
    return try i.exec("UPDATE bazig_notifications SET read_ms=? WHERE id=? AND owner_id=? AND read_ms IS NULL", &.{ num(i.clock.wallMs()), num(id), num(owner) }) == 1;
}

pub fn markAllRead(i: Inbox, owner: i64) !usize {
    return i.exec("UPDATE bazig_notifications SET read_ms=? WHERE owner_id=? AND read_ms IS NULL", &.{ num(i.clock.wallMs()), num(owner) });
}

pub fn delete(i: Inbox, owner: i64, id: i64) !bool {
    return try i.exec("DELETE FROM bazig_notifications WHERE id=? AND owner_id=?", &.{ num(id), num(owner) }) == 1;
}

pub const Retention = struct {
    read_ms: ?u63 = null,
    all_ms: ?u63 = null,
};

// shortcut: one unbounded DELETE per rule; batch it if inboxes reach millions of rows.
pub fn prune(i: Inbox, r: Retention) !usize {
    const now = i.clock.wallMs();
    var n: usize = 0;
    if (r.read_ms) |ms| n += try i.exec("DELETE FROM bazig_notifications WHERE read_ms IS NOT NULL AND read_ms<?", &.{num(now - ms)});
    if (r.all_ms) |ms| n += try i.exec("DELETE FROM bazig_notifications WHERE created_ms<?", &.{num(now - ms)});
    return n;
}

fn exec(i: Inbox, comptime sql: Bytes, args: []const db.Value) !usize {
    try i.conn.exec(statement(i.conn, sql), args);
    return i.conn.changes();
}

fn statement(conn: db.Conn, comptime sql: Bytes) Bytes {
    if (conn.dialect != .postgres) return sql;
    return comptime blk: {
        @setEvalBranchQuota(20000);
        var result: Bytes = "";
        var start: usize = 0;
        var index: usize = 1;
        for (sql, 0..) |ch, n| {
            if (ch != '?') continue;
            result = result ++ sql[start..n] ++ std.fmt.comptimePrint("${d}", .{index});
            start = n + 1;
            index += 1;
        }
        break :blk result ++ sql[start..];
    };
}

fn text(s: Bytes) db.Value {
    return .{ .text = s };
}
fn num(v: i64) db.Value {
    return .{ .int = v };
}
