const std = @import("std");
const db = @import("bazig_db");
const foreign = @import("schema.zig").foreign;
pub const schema: db.Migration = .{ .id = "0002_roles", .kind = .{ .schema = .{ .up = up, .down = down } } };
fn up(s: *db.Schema) !void {
    for ([_][]const u8{ "roles", "permissions" }) |name| try s.createTable(name, &.{ .id("id"), .string("name", 128, .{ .unique = true }) });
    try s.createTable("role_permissions", &.{ foreign("role_id", "roles", false), foreign("permission_id", "permissions", false) });
    try s.createIndex("role_grant", "role_permissions", &.{ "role_id", "permission_id" }, true);
    try s.createTable("user_roles", &.{ foreign("user_id", "users", false), foreign("role_id", "roles", false) });
    try s.createIndex("user_grant", "user_roles", &.{ "user_id", "role_id" }, true);
}
fn down(s: *db.Schema) !void {
    for ([_][]const u8{ "user_roles", "role_permissions", "permissions", "roles" }) |name| try s.dropTable(name);
}

pub const PermissionSet = struct {
    arena: std.heap.ArenaAllocator,
    names: std.StringHashMapUnmanaged(void) = .empty,
    pub fn has(self: *const PermissionSet, name: []const u8) bool {
        return self.names.contains(name);
    }
    pub fn deinit(self: *PermissionSet) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Owns all keys independently of the cursor. Caller must deinit the returned set.
pub fn loadPermissions(conn: db.Conn, alloc: std.mem.Allocator, user_id: i64) !PermissionSet {
    var result: PermissionSet = .{ .arena = .init(alloc) };
    errdefer result.deinit();
    const a = result.arena.allocator();
    const select = "SELECT DISTINCT p.name FROM permissions p JOIN role_permissions rp ON rp.permission_id=p.id JOIN user_roles ur ON ur.role_id=rp.role_id WHERE ur.user_id=";
    var rows = try conn.query(if (conn.dialect == .postgres) select ++ "$1" else select ++ "?", &.{.{ .int = user_id }});
    defer rows.deinit();
    while (try rows.next()) try result.names.put(a, try a.dupe(u8, try rows.text(0)), {});
    return result;
}
