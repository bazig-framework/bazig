const db = @import("bazig_db");

pub const schema: db.Migration = .{ .id = "0001_identity", .kind = .{ .schema = .{ .up = up, .down = down } } };
pub const schema_v2: db.Migration = .{ .id = "0002_identity_email_change", .kind = .{ .schema = .{ .up = upV2, .down = downV2 } } };

fn upV2(s: *db.Schema) !void {
    try s.addColumn("auth_tokens", .string("payload", 254, .{ .nullable = true }));
}

fn downV2(s: *db.Schema) !void {
    try s.dropColumn("auth_tokens", "payload");
}

pub fn foreign(name: []const u8, table: []const u8, nullable: bool) db.Column {
    return .bigInt(name, .{ .nullable = nullable, .references = .{ .table = table, .column = "id", .on_delete = .cascade } });
}

fn up(s: *db.Schema) !void {
    try s.createTable("users", &.{ .id("id"), .string("username", 40, .{ .unique = true }), .string("email", 254, .{ .unique = true }), .string("password_hash", 256, .{}), .bigInt("email_verified_at", .{ .nullable = true }) });
    try s.createTable("sessions", &.{ .id("id"), .string("digest", 64, .{ .unique = true }), .string("csrf", 64, .{}), foreign("user_id", "users", true), .bigInt("expires_at", .{}), .int("remember", .{}) });
    try s.createIndex("sessions_expiry", "sessions", &.{"expires_at"}, false);
    try s.createIndex("sessions_user", "sessions", &.{"user_id"}, false);
    try s.createTable("auth_tokens", &.{ .id("id"), foreign("user_id", "users", false), .string("purpose", 20, .{}), .string("digest", 64, .{ .unique = true }), .bigInt("expires_at", .{}) });
    try s.createIndex("auth_purpose", "auth_tokens", &.{ "user_id", "purpose" }, true);
    try s.createTable("api_tokens", &.{ .id("id"), foreign("user_id", "users", false), .string("digest", 64, .{ .unique = true }), .string("scopes", 512, .{ .nullable = true }), .bigInt("expires_at", .{ .nullable = true }), .bigInt("last_used_at", .{ .nullable = true }) });
    try s.createIndex("api_user", "api_tokens", &.{"user_id"}, false);
}

fn down(s: *db.Schema) !void {
    for ([_][]const u8{ "api_tokens", "auth_tokens", "sessions", "users" }) |name| try s.dropTable(name);
}
