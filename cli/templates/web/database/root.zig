const std = @import("std");
const db = @import("bazig_sqlite");

/// Never edit one that has been applied.
pub const migrations = [_]db.Migration{
    db.auth.schema,
    .{ .id = "0002_notes", .up = @embedFile("migrations/0002_notes.up.sql"), .down = @embedFile("migrations/0002_notes.down.sql") },
};

pub const seeders = [_]db.Seeder{
    .{ .name = "demo account", .run = demoAccount },
};

/// Never seed real credentials.
pub const demo_username = "demo";
pub const demo_password = "bazig demo passphrase";

fn demoAccount(seed: db.Seed) !void {
    try db.auth.register(seed.conn, seed.io, seed.gpa, demo_username, demo_password);
    try seed.conn.exec("INSERT INTO notes(user_id, body, created_at) VALUES(?, ?, ?)", &.{
        .{ .int = seed.conn.lastInsertRowId() },
        .{ .text = "Welcome to Bazig. This note came from database/root.zig." },
        .{ .int = std.Io.Clock.real.now(seed.io).toSeconds() },
    });
}
