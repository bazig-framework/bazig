const std = @import("std");
const root = @import("root.zig");
const Conn = root.Conn;
const Rows = root.Rows;
const Value = root.Value;

/// Isolates a database test inside an outer transaction that always rolls back on `deinit`.
pub const Sandbox = struct {
    inner: Conn,
    depth: usize = 0,
    active: bool = false,

    pub fn begin(inner: Conn) root.Error!Sandbox {
        try inner.rawBegin();
        return .{ .inner = inner, .depth = 0, .active = true };
    }

    pub fn conn(sb: *Sandbox) Conn {
        return .{ .ptr = sb, .dialect = sb.inner.dialect, .vtable = &vtable };
    }

    pub fn deinit(sb: *Sandbox) void {
        if (!sb.active) return;
        sb.active = false;
        sb.inner.vtable.rollback(sb.inner.ptr) catch |err| std.log.err("sandbox rollback failed: {t}", .{err});
    }

    fn savepointSql(buf: []u8, comptime prefix: []const u8, depth: usize) []const u8 {
        return std.fmt.bufPrint(buf, prefix ++ " bazig_sb_{d}", .{depth}) catch unreachable;
    }
};

const vtable: Conn.VTable = .{
    .query = struct {
        fn f(ptr: *anyopaque, sql: []const u8, params: []const Value) root.Error!Rows {
            const sb: *Sandbox = @ptrCast(@alignCast(ptr));
            return sb.inner.query(sql, params);
        }
    }.f,
    .exec = struct {
        fn f(ptr: *anyopaque, sql: []const u8, params: []const Value) root.Error!void {
            const sb: *Sandbox = @ptrCast(@alignCast(ptr));
            return sb.inner.exec(sql, params);
        }
    }.f,
    .script = struct {
        fn f(ptr: *anyopaque, sql: []const u8) root.Error!void {
            const sb: *Sandbox = @ptrCast(@alignCast(ptr));
            return sb.inner.script(sql);
        }
    }.f,
    .begin = struct {
        fn f(ptr: *anyopaque) root.Error!void {
            const sb: *Sandbox = @ptrCast(@alignCast(ptr));
            const next_depth = sb.depth + 1;
            var buf: [64]u8 = undefined;
            try sb.inner.script(Sandbox.savepointSql(&buf, "SAVEPOINT", next_depth));
            sb.depth = next_depth;
        }
    }.f,
    .commit = struct {
        fn f(ptr: *anyopaque) root.Error!void {
            const sb: *Sandbox = @ptrCast(@alignCast(ptr));
            if (sb.depth == 0) return error.InactiveTransaction;
            var buf: [64]u8 = undefined;
            try sb.inner.script(Sandbox.savepointSql(&buf, "RELEASE SAVEPOINT", sb.depth));
            sb.depth -= 1;
        }
    }.f,
    .rollback = struct {
        fn f(ptr: *anyopaque) root.Error!void {
            const sb: *Sandbox = @ptrCast(@alignCast(ptr));
            if (sb.depth == 0) return error.InactiveTransaction;
            var buf: [64]u8 = undefined;
            try sb.inner.rawRollbackScript(Sandbox.savepointSql(&buf, "ROLLBACK TO SAVEPOINT", sb.depth));
            try sb.inner.rawRollbackScript(Sandbox.savepointSql(&buf, "RELEASE SAVEPOINT", sb.depth));
            sb.depth -= 1;
        }
    }.f,
    .inTransaction = struct {
        fn f(ptr: *anyopaque) bool {
            const sb: *const Sandbox = @ptrCast(@alignCast(ptr));
            return sb.depth > 0;
        }
    }.f,
    .changes = struct {
        fn f(ptr: *anyopaque) usize {
            const sb: *const Sandbox = @ptrCast(@alignCast(ptr));
            return sb.inner.changes();
        }
    }.f,
    .lastInsertRowId = struct {
        fn f(ptr: *anyopaque) i64 {
            const sb: *const Sandbox = @ptrCast(@alignCast(ptr));
            return sb.inner.lastInsertRowId();
        }
    }.f,
    .errorMessage = struct {
        fn f(ptr: *anyopaque) []const u8 {
            const sb: *const Sandbox = @ptrCast(@alignCast(ptr));
            return sb.inner.errorMessage();
        }
    }.f,
    .rowsOpen = struct {
        fn f(ptr: *anyopaque) bool {
            const sb: *const Sandbox = @ptrCast(@alignCast(ptr));
            return sb.inner.vtable.rowsOpen(sb.inner.ptr);
        }
    }.f,
    .rollbackScript = struct {
        fn f(ptr: *anyopaque, sql: []const u8) root.Error!void {
            const sb: *Sandbox = @ptrCast(@alignCast(ptr));
            return sb.inner.rawRollbackScript(sql);
        }
    }.f,
};
