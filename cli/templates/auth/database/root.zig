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

pub fn migrate(conn: db.Conn, alloc: std.mem.Allocator, roles: bool, action: db.MigrateAction, out: *std.Io.Writer) !void {
    const migrations = [_]db.Migration{ auth.schema, auth.rbac.schema };
    try db.migrate(conn, alloc, if (roles) &migrations else migrations[0..1], action, out);
}
