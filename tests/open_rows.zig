const std = @import("std");
const t = std.testing;
const db = @import("bazig_db");

/// Leaves the table `bazig_open_rows` behind for the caller to drop.
pub fn exercise(conn: db.Conn) !void {
    try conn.script("DROP TABLE IF EXISTS bazig_open_rows; CREATE TABLE bazig_open_rows(id INTEGER PRIMARY KEY); INSERT INTO bazig_open_rows VALUES(1), (2), (3);");
    const select = "SELECT id FROM bazig_open_rows ORDER BY id";
    const insert = "INSERT INTO bazig_open_rows VALUES(4)";
    {
        var rows = try conn.query(select, &.{});
        defer rows.deinit();
        try t.expect(try rows.next());
        try t.expectError(error.RowsOpen, conn.exec(insert, &.{}));
        try t.expectError(error.RowsOpen, conn.query(select, &.{}));
        try t.expectError(error.RowsOpen, conn.script(insert));
        try t.expectError(error.RowsOpen, conn.begin());
        try t.expectError(error.RowsOpen, db.testing.Sandbox.begin(conn));
        try t.expectError(error.RowsOpen, conn.savepoint("sp"));
        // The refused statements left the open rows alone.
        try t.expectEqual(1, try rows.int(0));
        try t.expect(try rows.next());
        try t.expectEqual(2, try rows.int(0));
        try t.expect(try rows.next());
        try t.expect(!try rows.next());
        // Every row was read, so nothing can be lost.
        try conn.exec(insert, &.{});
        try t.expect(!try rows.next());
        try t.expectError(error.NoCurrentRow, rows.int(0));
    }
    {
        var rows1 = try conn.query(select, &.{});
        const name = try rows1.columnName(0);
        while (try rows1.next()) {}
        var rows2 = try conn.query("SELECT id AS other, id FROM bazig_open_rows ORDER BY id", &.{});
        defer rows2.deinit();
        try t.expectEqualStrings("id", name);
        try t.expectEqual(1, rows1.columnCount());
        try t.expectEqualStrings("id", try rows1.columnName(0));
        try t.expect(!try rows1.next());
        try t.expect(try rows2.next());
        try t.expectError(error.NoCurrentRow, rows1.int(0));
        rows1.deinit();
        try t.expectEqual(1, try rows2.int(0));
        try t.expect(try rows2.next());
        try t.expectEqual(2, try rows2.int(0));
    }
    {
        var rows = try conn.query(select, &.{});
        try t.expect(try rows.next());
        rows.deinit();
        try conn.exec("DELETE FROM bazig_open_rows WHERE id=4", &.{});
    }
    {
        var tx = try conn.begin();
        defer tx.deinit();
        try conn.exec("DELETE FROM bazig_open_rows", &.{});
        try conn.exec(insert, &.{});
        var rows = try conn.query(select, &.{});
        defer rows.deinit();
        try t.expect(try rows.next());
        try t.expectError(error.RowsOpen, tx.commit());
        try tx.rollback();
    }
    if (conn.dialect != .sqlite) {
        var tx = try conn.begin();
        defer tx.deinit();
        var old = try conn.query(select, &.{});
        try tx.rollback();
        // The old one-byte generation repeated after rollback, 253 statements and a query.
        for (0..253) |_| try conn.exec("DELETE FROM bazig_open_rows WHERE id=0", &.{});
        var current = try conn.query(select, &.{});
        defer current.deinit();
        old.deinit();
        try t.expect(try current.next());
        try t.expectEqual(1, try current.int(0));
    }
    var rows = try conn.query("SELECT COUNT(*) FROM bazig_open_rows", &.{});
    defer rows.deinit();
    try t.expect(try rows.next());
    try t.expectEqual(3, try rows.int(0));
}

/// A borrower that forgets `deinit` must not break the next one. The pool holds one connection.
pub fn exercisePool(pool: anytype) !void {
    {
        const conn = try pool.acquire();
        defer pool.release(conn);
        var rows = try conn.db().query("SELECT 1 UNION ALL SELECT 2", &.{});
        try t.expect(try rows.next());
    }
    const conn = try pool.acquire();
    defer pool.release(conn);
    try conn.db().script("DROP TABLE IF EXISTS bazig_open_rows");
}
