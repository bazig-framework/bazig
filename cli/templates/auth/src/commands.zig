const std = @import("std");
const db = @import("bazig_db");
const auth = @import("bazig_auth");

fn pg(comptime template: []const u8) []const u8 {
    comptime {
        var rest = template;
        var result: []const u8 = "";
        var n: usize = 1;
        while (std.mem.findScalar(u8, rest, '?')) |i| {
            result = result ++ rest[0..i] ++ std.fmt.comptimePrint("${d}", .{n});
            rest = rest[i + 1 ..];
            n += 1;
        }
        return result ++ rest;
    }
}

fn sql(conn: db.Conn, comptime template: []const u8) []const u8 {
    return if (conn.dialect == .postgres) comptime pg(template) else template;
}

fn findId(conn: db.Conn, comptime template: []const u8, args: []const db.Value) !?i64 {
    var rows = try conn.query(sql(conn, template), args);
    defer rows.deinit();
    if (try rows.next()) return try rows.int(0);
    return null;
}

fn grantAdmin(conn: db.Conn, uid: i64) !void {
    const Role = struct {
        id: i64 = 0,
        name: []const u8,
        pub const table = "roles";
    };
    const Permission = struct {
        id: i64 = 0,
        name: []const u8,
        pub const table = "permissions";
    };
    const role_id = (try findId(conn, "SELECT id FROM roles WHERE name=?", &.{.{ .text = "admin" }})) orelse
        try db.insert(Role, conn, .{ .name = "admin" });
    const permission_id = (try findId(conn, "SELECT id FROM permissions WHERE name=?", &.{.{ .text = "admin" }})) orelse
        try db.insert(Permission, conn, .{ .name = "admin" });
    if ((try findId(conn, "SELECT role_id FROM role_permissions WHERE role_id=? AND permission_id=?", &.{ .{ .int = role_id }, .{ .int = permission_id } })) == null) {
        try conn.exec(sql(conn, "INSERT INTO role_permissions(role_id,permission_id) VALUES(?,?)"), &.{ .{ .int = role_id }, .{ .int = permission_id } });
    }
    if ((try findId(conn, "SELECT user_id FROM user_roles WHERE user_id=? AND role_id=?", &.{ .{ .int = uid }, .{ .int = role_id } })) == null) {
        try conn.exec(sql(conn, "INSERT INTO user_roles(user_id,role_id) VALUES(?,?)"), &.{ .{ .int = uid }, .{ .int = role_id } });
    }
}

pub fn createAdmin(conn: db.Conn, io: std.Io, gpa: std.mem.Allocator, name: []const u8, email: []const u8, password: []const u8, roles: bool) !i64 {
    var fake: auth.FakeNotifier = .{};
    const store: auth.Store = .{ .conn = conn, .io = io, .gpa = gpa, .notifier = fake.notifier() };
    const now = std.Io.Clock.real.now(io).toSeconds();
    const uid = try store.register(name, email, password, now);
    var tx = try conn.begin();
    defer tx.deinit();
    try conn.exec(sql(conn, "UPDATE users SET email_verified_at=? WHERE id=?"), &.{ .{ .int = now }, .{ .int = uid } });
    if (roles) try grantAdmin(conn, uid);
    try tx.commit();
    return uid;
}
