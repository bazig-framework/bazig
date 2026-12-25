//! A `Connection` belongs to one thread at a time. Column slices are borrowed from SQLite and
//! expire on the next step, reset or deinit of their `Rows`. Copy values that must outlive a row.
const std = @import("std");
const bazig = @import("bazig");
const bazig_db = @import("bazig_db");
const Registry = bazig.metrics.Registry;

const Db = opaque {};
const Stmt = opaque {};
// SQLITE_TRANSIENT: SQLite copies bound text and blobs before the bind call returns.
const transient: isize = -1;
const open_readwrite = 0x2;
const open_create = 0x4;
// A connection never serves two threads at once, so SQLite need not lock it on every call.
const open_nomutex = 0x8000;

extern fn sqlite3_open_v2([*:0]const u8, *?*Db, c_int, ?[*:0]const u8) c_int;
extern fn sqlite3_close_v2(*Db) c_int;
extern fn sqlite3_busy_timeout(*Db, c_int) c_int;
extern fn sqlite3_errmsg(*Db) [*:0]const u8;
extern fn sqlite3_prepare_v2(*Db, [*:0]const u8, c_int, *?*Stmt, *[*:0]const u8) c_int;
extern fn sqlite3_finalize(*Stmt) c_int;
extern fn sqlite3_reset(*Stmt) c_int;
extern fn sqlite3_clear_bindings(*Stmt) c_int;
extern fn sqlite3_step(*Stmt) c_int;
extern fn sqlite3_bind_parameter_count(*Stmt) c_int;
extern fn sqlite3_bind_int64(*Stmt, c_int, i64) c_int;
extern fn sqlite3_bind_double(*Stmt, c_int, f64) c_int;
extern fn sqlite3_bind_text(*Stmt, c_int, [*]const u8, c_int, isize) c_int;
extern fn sqlite3_bind_blob(*Stmt, c_int, [*]const u8, c_int, isize) c_int;
extern fn sqlite3_bind_null(*Stmt, c_int) c_int;
extern fn sqlite3_column_count(*Stmt) c_int;
extern fn sqlite3_column_name(*Stmt, c_int) ?[*:0]const u8;
extern fn sqlite3_column_type(*Stmt, c_int) c_int;
extern fn sqlite3_column_int64(*Stmt, c_int) i64;
extern fn sqlite3_column_double(*Stmt, c_int) f64;
extern fn sqlite3_column_text(*Stmt, c_int) ?[*]const u8;
extern fn sqlite3_column_blob(*Stmt, c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(*Stmt, c_int) c_int;
extern fn sqlite3_changes(*Db) c_int;
extern fn sqlite3_last_insert_rowid(*Db) i64;
extern fn sqlite3_exec(*Db, [*:0]const u8, ?*anyopaque, ?*anyopaque, ?*anyopaque) c_int;
extern fn sqlite3_get_autocommit(*Db) c_int;
extern fn sqlite3_next_stmt(*Db, ?*Stmt) ?*Stmt;
extern fn sqlite3_stmt_busy(*Stmt) c_int;
extern fn sqlite3_sql(*Stmt) ?[*:0]const u8;

/// Text and blob bytes are borrowed only for the duration of the call.
pub const Value = bazig_db.Value;

pub const Error = error{ Busy, OutOfMemory, Constraint, ValueTooLarge, Sqlite };

fn check(rc: c_int) Error!void {
    return switch (rc) {
        0 => {},
        5, 6 => error.Busy,
        7 => error.OutOfMemory,
        18 => error.ValueTooLarge,
        19 => error.Constraint,
        else => error.Sqlite,
    };
}

pub const OpenOptions = struct {
    /// Wait this long for another connection's lock before returning `error.Busy`.
    busy_timeout_ms: u31 = 5000,
    foreign_keys: bool = true,
};

// sqlite3_next_stmt also exposes SQLite's own FTS statements. Only recycle
// statements returned to a borrower, including unstarted and exhausted queries.
const Pooled = struct {
    handle: *Db,
    gpa: std.mem.Allocator,
    pending: std.DoublyLinkedList = .{},
    first: Pending = undefined,
    /// Reset statements without bindings, the most recently used last.
    cached: std.ArrayList(Cached),

    /// `sql` belongs to `stmt`.
    const Cached = struct { sql: []const u8, stmt: *Stmt };

    fn take(self: *Pooled, sql: []const u8) ?*Stmt {
        var i = self.cached.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.cached.items[i].sql, sql)) return self.cached.orderedRemove(i).stmt;
        }
        return null;
    }

    fn recycle(self: *Pooled, stmt: *Stmt) void {
        const sql = std.mem.span(sqlite3_sql(stmt) orelse "");
        if (!cacheable(sql)) {
            _ = sqlite3_finalize(stmt);
            return;
        }
        if (self.cached.items.len == max_cached_stmts) _ = sqlite3_finalize(self.cached.orderedRemove(0).stmt);
        _ = sqlite3_reset(stmt);
        _ = sqlite3_clear_bindings(stmt);
        self.cached.appendAssumeCapacity(.{ .sql = sql, .stmt = stmt });
    }

    fn deinit(self: *Pooled) void {
        for (self.cached.items) |entry| _ = sqlite3_finalize(entry.stmt);
        self.cached.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};

const max_cached_stmts = 32;

/// SQLite runs some PRAGMAs while preparing them, so only these statements can be stepped again.
fn cacheable(sql: []const u8) bool {
    const verbs = [_][]const u8{ "SELECT", "INSERT", "UPDATE", "DELETE", "WITH", "BEGIN", "COMMIT" };
    for (verbs) |verb| if (std.ascii.startsWithIgnoreCase(sql, verb)) return true;
    return false;
}

const Pending = struct {
    owner: *Pooled,
    stmt: *Stmt,
    node: std.DoublyLinkedList.Node = .{},

    fn finish(self: *Pending) void {
        self.owner.recycle(self.stmt);
        self.owner.pending.remove(&self.node);
        if (self != &self.owner.first) self.owner.gpa.destroy(self);
    }
};

/// Owns one SQLite handle. Use it from one thread at a time and close it exactly once.
pub const Connection = struct {
    handle: *Db,
    pooled: ?*Pooled = null, // internal
    /// Set by `bazig_sqlite.Pool` when metrics are configured; borrowed.
    metrics: ?*Registry = null,
    /// Set by `bazig_sqlite.Pool` in tests; borrowed. Only `db()` calls are swept.
    faults: ?*bazig.testing.Faults = null,

    pub fn open(path: [:0]const u8, options: OpenOptions) !Connection {
        if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
        var handle: ?*Db = null;
        if (sqlite3_open_v2(path.ptr, &handle, open_readwrite | open_create | open_nomutex, null) != 0) {
            if (handle) |ptr| _ = sqlite3_close_v2(ptr);
            return error.OpenFailed;
        }
        var conn: Connection = .{ .handle = handle orelse return error.OutOfMemory };
        errdefer conn.close();
        try check(sqlite3_busy_timeout(conn.handle, options.busy_timeout_ms));
        try conn.exec(if (options.foreign_keys) "PRAGMA foreign_keys = ON" else "PRAGMA foreign_keys = OFF", &.{});
        return conn;
    }

    pub fn trackRows(conn: *Connection, gpa: std.mem.Allocator) !void { // internal
        const pooled = try gpa.create(Pooled);
        errdefer gpa.destroy(pooled);
        pooled.* = .{ .handle = conn.handle, .gpa = gpa, .cached = try .initCapacity(gpa, max_cached_stmts) };
        conn.pooled = pooled;
    }

    pub fn close(conn: *Connection) void {
        if (conn.faults) |faults| faults.transaction(conn.db().ptr, null);
        if (conn.pooled) |pool| {
            conn.resetRows();
            pool.deinit();
        }
        _ = sqlite3_close_v2(conn.handle);
        conn.* = undefined;
    }

    /// Defer `deinit` on the result immediately.
    pub fn begin(conn: Connection) !Transaction {
        if (conn.inTransaction()) return error.AlreadyInTransaction;
        try conn.exec("BEGIN IMMEDIATE", &.{});
        return .{ .conn = conn };
    }

    pub fn inTransaction(conn: Connection) bool {
        return sqlite3_get_autocommit(conn.handle) == 0;
    }

    fn busyStatement(conn: Connection) ?*Stmt {
        var stmt = sqlite3_next_stmt(conn.handle, null);
        while (stmt) |s| : (stmt = sqlite3_next_stmt(conn.handle, s)) {
            // FTS5 keeps a blob handle open, which is a busy statement without SQL.
            if (sqlite3_stmt_busy(s) != 0 and sqlite3_sql(s) != null) return s;
        }
        return null;
    }

    /// Pool release invalidates all outstanding rows.
    pub fn resetRows(conn: Connection) void { // internal
        const pooled = conn.pooled orelse return;
        while (pooled.pending.first) |node| {
            const pending: *Pending = @fieldParentPtr("node", node);
            pending.finish();
        }
    }

    pub fn changes(conn: Connection) usize {
        return @intCast(sqlite3_changes(conn.handle));
    }

    pub fn lastInsertRowId(conn: Connection) i64 {
        return sqlite3_last_insert_rowid(conn.handle);
    }

    /// Borrowed until the next call on this connection.
    pub fn errorMessage(conn: Connection) []const u8 {
        return std.mem.span(sqlite3_errmsg(conn.handle));
    }

    pub fn exec(conn: Connection, sql: [:0]const u8, params: []const Value) !void {
        try conn.execSlice(sql, params);
    }

    fn execSlice(conn: Connection, sql: []const u8, params: []const Value) !void {
        var rows = try conn.querySlice(sql, params);
        defer conn.finish(rows.stmt);
        if (try rows.next()) return error.UnexpectedRows;
    }

    fn finish(conn: Connection, stmt: *Stmt) void {
        if (conn.pooled) |pooled| pooled.recycle(stmt) else _ = sqlite3_finalize(stmt);
    }

    /// Run several trusted statements, ignoring any rows. Use it for migration files only and
    /// never interpolate request data into the script.
    pub fn script(conn: Connection, sql: [:0]const u8) !void {
        if (std.mem.findScalar(u8, sql, 0) != null) return error.InvalidSql;
        try check(sqlite3_exec(conn.handle, sql.ptr, null, null, null));
    }

    /// The caller deinits the rows.
    pub fn query(conn: Connection, sql: [:0]const u8, params: []const Value) !Rows {
        return conn.borrowRows(sql, params);
    }

    fn borrowRows(conn: Connection, sql: []const u8, params: []const Value) !Rows {
        var rows = try conn.querySlice(sql, params);
        errdefer conn.finish(rows.stmt);
        if (conn.pooled) |pooled| {
            const entry = if (pooled.pending.first == null) &pooled.first else try pooled.gpa.create(Pending);
            entry.* = .{ .owner = pooled, .stmt = rows.stmt };
            pooled.pending.prepend(&entry.node);
            rows.pending = entry;
        }
        return rows;
    }

    pub fn db(conn: Connection) bazig_db.Conn {
        return .{
            .ptr = if (conn.pooled) |pool| @ptrCast(pool) else @ptrCast(conn.handle),
            .dialect = .sqlite,
            .vtable = if (conn.pooled != null) dbVTable(true) else dbVTable(false),
            .metrics = conn.metrics,
            .faults = conn.faults,
        };
    }

    fn querySlice(conn: Connection, text: []const u8, params: []const Value) !Rows {
        const sql = std.mem.trim(u8, text, " \t\r\n");
        const ptr = (if (conn.pooled) |pooled| pooled.take(sql) else null) orelse try conn.prepare(sql);
        errdefer conn.finish(ptr);
        if (params.len != sqlite3_bind_parameter_count(ptr)) return error.BindingCount;
        for (params, 1..) |param, n| {
            const i: c_int = @intCast(n);
            try check(switch (param) {
                .null => sqlite3_bind_null(ptr, i),
                .bool => |v| sqlite3_bind_int64(ptr, i, if (v) 1 else 0),
                .int => |v| sqlite3_bind_int64(ptr, i, v),
                .real => |v| sqlite3_bind_double(ptr, i, v),
                .text, .blob => |bytes| blk: {
                    const len = std.math.cast(c_int, bytes.len) orelse return error.ValueTooLarge;
                    const data = if (bytes.len == 0) "".ptr else bytes.ptr;
                    break :blk if (param == .text)
                        sqlite3_bind_text(ptr, i, data, len, transient)
                    else
                        sqlite3_bind_blob(ptr, i, data, len, transient);
                },
            });
        }
        return .{ .stmt = ptr };
    }

    fn prepare(conn: Connection, sql: []const u8) !*Stmt {
        if (std.mem.findScalar(u8, sql, 0) != null) return error.InvalidSql;
        const sql_len = std.math.cast(c_int, sql.len) orelse return error.ValueTooLarge;
        var stmt: ?*Stmt = null;
        var tail: [*:0]const u8 = undefined;
        const sql_ptr: [*:0]const u8 = if (sql.len == 0) "" else @ptrCast(sql.ptr);
        try check(sqlite3_prepare_v2(conn.handle, sql_ptr, sql_len, &stmt, &tail));
        const ptr = stmt orelse return error.InvalidSql;
        errdefer _ = sqlite3_finalize(ptr);
        const consumed = @intFromPtr(tail) - @intFromPtr(sql_ptr);
        const remaining = if (consumed <= sql.len) sql[consumed..] else "";
        if (std.mem.trim(u8, remaining, " \t\r\n").len != 0) return error.MultipleStatements;
        return ptr;
    }

    fn scriptSlice(conn: Connection, sql: []const u8) !void {
        if (std.mem.findScalar(u8, sql, 0) != null) return error.InvalidSql;
        var rest = sql;
        while (true) {
            rest = std.mem.trimStart(u8, rest, " \t\r\n");
            if (rest.len == 0) return;
            const len = std.math.cast(c_int, rest.len) orelse return error.ValueTooLarge;
            var stmt: ?*Stmt = null;
            var tail: [*:0]const u8 = undefined;
            const ptr_in: [*:0]const u8 = @ptrCast(rest.ptr);
            try check(sqlite3_prepare_v2(conn.handle, ptr_in, len, &stmt, &tail));
            const consumed = @intFromPtr(tail) - @intFromPtr(ptr_in);
            rest = if (consumed <= rest.len) rest[consumed..] else "";
            const ptr = stmt orelse continue;
            defer _ = sqlite3_finalize(ptr);
            while (true) {
                const rc = sqlite3_step(ptr);
                if (rc == 100) continue;
                if (rc == 101) break;
                try check(rc);
                return error.Sqlite;
            }
        }
    }
};

/// Owns one prepared statement.
pub const Rows = struct {
    stmt: *Stmt,
    state: enum { initial, row, done } = .initial,
    pending: ?*Pending = null, // internal

    pub fn deinit(rows: *Rows) void {
        if (rows.pending) |entry| entry.finish() else _ = sqlite3_finalize(rows.stmt);
        rows.* = undefined;
    }

    pub fn next(rows: *Rows) !bool {
        if (rows.state == .done) return false;
        rows.state = .done;
        const rc = sqlite3_step(rows.stmt);
        if (rc == 100) {
            rows.state = .row;
            return true;
        }
        if (rc == 101) return false;
        try check(rc);
        return error.Sqlite;
    }

    fn kind(rows: Rows, i: c_int) !c_int {
        if (rows.state != .row) return error.NoCurrentRow;
        if (i < 0 or i >= sqlite3_column_count(rows.stmt)) return error.ColumnRange;
        return sqlite3_column_type(rows.stmt, i);
    }

    pub fn isNull(rows: Rows, i: c_int) !bool {
        return try rows.kind(i) == 5;
    }

    pub fn columnCount(rows: Rows) usize {
        return @intCast(sqlite3_column_count(rows.stmt));
    }

    pub fn columnName(rows: Rows, i: c_int) ![]const u8 {
        if (i < 0 or i >= sqlite3_column_count(rows.stmt)) return error.ColumnRange;
        const ptr = sqlite3_column_name(rows.stmt, i) orelse return error.OutOfMemory;
        return std.mem.span(ptr);
    }

    pub fn boolean(rows: Rows, i: c_int) !bool {
        return try rows.int(i) != 0;
    }

    pub fn int(rows: Rows, i: c_int) !i64 {
        if (try rows.kind(i) != 1) return error.ColumnType;
        return sqlite3_column_int64(rows.stmt, i);
    }

    pub fn real(rows: Rows, i: c_int) !f64 {
        if (try rows.kind(i) != 2) return error.ColumnType;
        return sqlite3_column_double(rows.stmt, i);
    }

    /// UTF-8 bytes borrowed until the next step or deinit.
    pub fn text(rows: Rows, i: c_int) ![]const u8 {
        if (try rows.kind(i) != 3) return error.ColumnType;
        const bytes = sqlite3_column_text(rows.stmt, i) orelse return error.OutOfMemory;
        return bytes[0..@intCast(sqlite3_column_bytes(rows.stmt, i))];
    }

    /// Bytes borrowed until the next step or deinit.
    pub fn blob(rows: Rows, i: c_int) ![]const u8 {
        if (try rows.kind(i) != 4) return error.ColumnType;
        const bytes = sqlite3_column_blob(rows.stmt, i) orelse return "";
        return bytes[0..@intCast(sqlite3_column_bytes(rows.stmt, i))];
    }
};

/// Defer `deinit` immediately after `begin`.
pub const Transaction = struct {
    conn: Connection,
    active: bool = true,

    pub fn commit(tx: *Transaction) !void {
        if (!tx.active) return error.InactiveTransaction;
        try tx.conn.exec("COMMIT", &.{});
        tx.active = false;
    }

    pub fn rollback(tx: *Transaction) !void {
        if (!tx.active) return error.InactiveTransaction;
        if (tx.conn.inTransaction()) try tx.conn.exec("ROLLBACK", &.{});
        tx.active = false;
    }

    pub fn deinit(tx: *Transaction) void {
        if (tx.active) tx.rollback() catch |err| std.log.err("SQLite rollback failed: {t}", .{err});
    }
};

pub const Pool = @import("pool.zig");

pub const Migration = @import("migrations.zig").Migration;
pub const MigrateAction = @import("migrations.zig").Action;
pub const migrate = @import("migrations.zig").run;
pub const Seeder = @import("migrations.zig").Seeder;
pub const Seed = @import("migrations.zig").Seed;
pub const seed = @import("migrations.zig").seed;

pub const auth = @import("auth.zig");

pub const commands = @import("commands.zig");

fn mapError(err: anyerror) bazig_db.Error {
    return switch (err) {
        error.Busy => error.Busy,
        error.OutOfMemory => error.OutOfMemory,
        error.Constraint => error.Constraint,
        error.ValueTooLarge => error.ValueTooLarge,
        error.InvalidSql => error.InvalidSql,
        error.MultipleStatements => error.MultipleStatements,
        error.BindingCount => error.BindingCount,
        error.UnexpectedRows => error.UnexpectedRows,
        error.NoCurrentRow => error.NoCurrentRow,
        error.ColumnRange => error.ColumnRange,
        error.ColumnType => error.ColumnType,
        error.AlreadyInTransaction => error.AlreadyInTransaction,
        error.InactiveTransaction => error.InactiveTransaction,
        else => error.Driver,
    };
}

fn toRows(comptime pooled: bool, r: *const bazig_db.Rows) Rows {
    const pending: ?*Pending = if (pooled) @ptrCast(@alignCast(r.ptr)) else null;
    return .{
        .stmt = if (pending) |entry| entry.stmt else @ptrCast(r.ptr),
        .pending = pending,
        .state = switch (r.state) {
            0 => .initial,
            1 => .row,
            else => .done,
        },
    };
}

fn rowsVTable(comptime pooled: bool) *const bazig_db.Rows.VTable {
    return &.{
        .deinit = struct {
            fn f(r: *bazig_db.Rows) void {
                var local = toRows(pooled, r);
                local.deinit();
            }
        }.f,
        .next = struct {
            fn f(r: *bazig_db.Rows) bazig_db.Error!bool {
                var local = toRows(pooled, r);
                const has = local.next() catch |err| {
                    r.state = 2;
                    return mapError(err);
                };
                r.state = switch (local.state) {
                    .initial => 0,
                    .row => 1,
                    .done => 2,
                };
                return has;
            }
        }.f,
        .columnCount = struct {
            fn f(r: *const bazig_db.Rows) usize {
                return toRows(pooled, r).columnCount();
            }
        }.f,
        .columnName = struct {
            fn f(r: *const bazig_db.Rows, i: usize) bazig_db.Error![]const u8 {
                const idx = std.math.cast(c_int, i) orelse return error.ColumnRange;
                return toRows(pooled, r).columnName(idx) catch |err| return mapError(err);
            }
        }.f,
        .isNull = struct {
            fn f(r: *const bazig_db.Rows, i: usize) bazig_db.Error!bool {
                const idx = std.math.cast(c_int, i) orelse return error.ColumnRange;
                return toRows(pooled, r).isNull(idx) catch |err| return mapError(err);
            }
        }.f,
        .boolean = struct {
            fn f(r: *const bazig_db.Rows, i: usize) bazig_db.Error!bool {
                const idx = std.math.cast(c_int, i) orelse return error.ColumnRange;
                return toRows(pooled, r).boolean(idx) catch |err| return mapError(err);
            }
        }.f,
        .int = struct {
            fn f(r: *const bazig_db.Rows, i: usize) bazig_db.Error!i64 {
                const idx = std.math.cast(c_int, i) orelse return error.ColumnRange;
                return toRows(pooled, r).int(idx) catch |err| return mapError(err);
            }
        }.f,
        .real = struct {
            fn f(r: *const bazig_db.Rows, i: usize) bazig_db.Error!f64 {
                const idx = std.math.cast(c_int, i) orelse return error.ColumnRange;
                return toRows(pooled, r).real(idx) catch |err| return mapError(err);
            }
        }.f,
        .text = struct {
            fn f(r: *const bazig_db.Rows, i: usize) bazig_db.Error![]const u8 {
                const idx = std.math.cast(c_int, i) orelse return error.ColumnRange;
                return toRows(pooled, r).text(idx) catch |err| return mapError(err);
            }
        }.f,
        .blob = struct {
            fn f(r: *const bazig_db.Rows, i: usize) bazig_db.Error![]const u8 {
                const idx = std.math.cast(c_int, i) orelse return error.ColumnRange;
                return toRows(pooled, r).blob(idx) catch |err| return mapError(err);
            }
        }.f,
    };
}

fn fromPtr(comptime pooled: bool, ptr: *anyopaque) Connection {
    if (!pooled) return .{ .handle = @ptrCast(ptr) };
    const pool: *Pooled = @ptrCast(@alignCast(ptr));
    return .{ .handle = pool.handle, .pooled = pool };
}

fn dbVTable(comptime pooled: bool) *const bazig_db.Conn.VTable {
    return &.{
        .query = struct {
            fn f(ptr: *anyopaque, sql: []const u8, params: []const Value) bazig_db.Error!bazig_db.Rows {
                const conn = fromPtr(pooled, ptr);
                const rows = conn.borrowRows(sql, params) catch |err| return mapError(err);
                return .{
                    .ptr = if (pooled) @ptrCast(rows.pending.?) else @ptrCast(rows.stmt),
                    .vtable = rowsVTable(pooled),
                };
            }
        }.f,
        .exec = struct {
            fn f(ptr: *anyopaque, sql: []const u8, params: []const Value) bazig_db.Error!void {
                const conn = fromPtr(pooled, ptr);
                conn.execSlice(sql, params) catch |err| return mapError(err);
            }
        }.f,
        .script = struct {
            fn f(ptr: *anyopaque, sql: []const u8) bazig_db.Error!void {
                const conn = fromPtr(pooled, ptr);
                conn.scriptSlice(sql) catch |err| return mapError(err);
            }
        }.f,
        .begin = struct {
            fn f(ptr: *anyopaque) bazig_db.Error!void {
                const conn = fromPtr(pooled, ptr);
                if (conn.inTransaction()) return error.AlreadyInTransaction;
                conn.exec("BEGIN IMMEDIATE", &.{}) catch |err| return mapError(err);
            }
        }.f,
        .commit = struct {
            fn f(ptr: *anyopaque) bazig_db.Error!void {
                const conn = fromPtr(pooled, ptr);
                conn.exec("COMMIT", &.{}) catch |err| return mapError(err);
            }
        }.f,
        .rollback = struct {
            fn f(ptr: *anyopaque) bazig_db.Error!void {
                const conn = fromPtr(pooled, ptr);
                if (conn.inTransaction()) conn.exec("ROLLBACK", &.{}) catch |err| return mapError(err);
            }
        }.f,
        .inTransaction = struct {
            fn f(ptr: *anyopaque) bool {
                const conn = fromPtr(pooled, ptr);
                return conn.inTransaction();
            }
        }.f,
        .changes = struct {
            fn f(ptr: *anyopaque) usize {
                const conn = fromPtr(pooled, ptr);
                return conn.changes();
            }
        }.f,
        .lastInsertRowId = struct {
            fn f(ptr: *anyopaque) i64 {
                const conn = fromPtr(pooled, ptr);
                return conn.lastInsertRowId();
            }
        }.f,
        .errorMessage = struct {
            fn f(ptr: *anyopaque) []const u8 {
                const conn = fromPtr(pooled, ptr);
                return conn.errorMessage();
            }
        }.f,
        .rowsOpen = struct {
            fn f(ptr: *anyopaque) bool {
                const conn = fromPtr(pooled, ptr);
                return conn.busyStatement() != null;
            }
        }.f,
    };
}
