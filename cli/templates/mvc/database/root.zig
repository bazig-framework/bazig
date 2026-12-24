const std = @import("std");
const db = @import("bazig_db");
const auth = @import("bazig_auth");
const driver = @import("driver");

pub const Pool = driver.Pool;
pub const Connection = driver.Connection;
pub const open = driver.open;
pub const source = driver.source;
pub const testing = driver.testing;
pub const is_sqlite = driver.is_sqlite;
pub const registration_open = driver.registration_open;

const notes = db.Migration{ .id = "0003_notes", .kind = .{ .schema = .{ .up = upNotes, .down = downNotes } } };

fn upNotes(s: *db.Schema) !void {
    try s.createTable("notes", &.{ .id("id"), .bigInt("owner", .{}), .text("body", .{}) });
    try s.createIndex("notes_by_owner", "notes", &.{ "owner", "id" }, false);
}

fn downNotes(s: *db.Schema) !void {
    try s.dropTable("notes");
}

pub fn migrate(conn: db.Conn, alloc: std.mem.Allocator, roles: bool, action: db.MigrateAction, out: *std.Io.Writer) !void {
    try db.migrate(conn, alloc, if (roles) &.{ auth.schema, auth.rbac.schema, notes } else &.{ auth.schema, notes }, action, out);
}
