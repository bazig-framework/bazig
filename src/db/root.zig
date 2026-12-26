//! Column slices returned from `Rows` are borrowed until the next `next()` or `deinit()`.
const std = @import("std");
const Registry = @import("bazig").metrics.Registry;
const Faults = @import("bazig").testing.Faults;

pub const Dialect = @import("dialect.zig").Dialect;
pub const Pool = @import("pool.zig").Pool;
pub const BufferedRows = @import("buffered_rows.zig").BufferedRows; // internal
pub const PoolOptions = @import("pool.zig").Options;
pub const SslMode = @import("transport.zig").SslMode;
pub const Transport = @import("transport.zig").Transport;
pub const isLoopbackHost = @import("transport.zig").isLoopbackHost;
pub const mayRevealPassword = @import("transport.zig").mayRevealPassword;
pub const Schema = @import("schema.zig").Schema;
pub const Column = @import("schema.zig").Column;
pub const ColumnOptions = @import("schema.zig").ColumnOptions;
pub const ForeignKey = @import("schema.zig").ForeignKey;
pub const OnDelete = @import("schema.zig").OnDelete;
pub const SearchField = @import("schema.zig").SearchField;
pub const SearchWeight = @import("schema.zig").SearchWeight;
pub const SearchColumnOptions = @import("schema.zig").SearchColumnOptions;

const search = @import("search.zig");
pub const SearchConfig = search.Config;
pub const SearchMode = search.Mode;
pub const SearchOptions = search.Options;
pub const RankWeights = search.RankWeights;
pub const RankOptions = search.RankOptions;
pub const Migration = @import("migrations.zig").Migration;
pub const MigrateAction = @import("migrations.zig").Action;
pub const migrate = @import("migrations.zig").run;
pub const Seeder = @import("migrations.zig").Seeder;
pub const Seed = @import("migrations.zig").Seed;
pub const seed = @import("migrations.zig").seed;

pub const query = @import("query.zig");
pub const Op = query.Op;
pub const Order = query.Order;
pub const Compiled = query.Compiled;
pub const TableQuery = query.TableQuery;
pub const ModelQuery = query.ModelQuery;

pub fn from(comptime Model: type, gpa: std.mem.Allocator) ModelQuery(Model) {
    return ModelQuery(Model).init(gpa);
}

pub fn table(gpa: std.mem.Allocator, table_name: []const u8) TableQuery {
    return TableQuery.init(gpa, table_name);
}

pub const mapper = @import("mapper.zig");
pub const Result = mapper.Result;
pub const List = mapper.List;
pub const find = mapper.find;
pub const insert = mapper.insert;
pub const update = mapper.update;
pub const delete = mapper.delete;
pub const hydrate = mapper.hydrate;
pub const freeModel = mapper.freeModel;

pub const Tracker = @import("tracker.zig").Tracker;
pub const TrackerOptions = @import("tracker.zig").Options;
pub const relations = @import("relations.zig");
pub const belongsTo = relations.BelongsTo;
pub const hasMany = relations.HasMany;
pub const manyToMany = relations.ManyToMany;
pub const load = relations.load;

pub const testing = @import("testing.zig");
pub const Factory = @import("factory.zig").Factory;

/// Text and blob slices are borrowed only for the duration of the call.
pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    real: f64,
    text: []const u8,
    blob: []const u8,
};

pub const Error = error{
    Busy,
    OutOfMemory,
    Constraint,
    ValueTooLarge,
    InvalidSql,
    MultipleStatements,
    BindingCount,
    UnexpectedRows,
    NoCurrentRow,
    ColumnRange,
    ColumnType,
    AlreadyInTransaction,
    InactiveTransaction,
    Closed,
    ConnectionLost,
    /// Earlier `Rows` still have unread rows. Finish or `deinit` them first.
    RowsOpen,
    Protocol,
    AuthFailed,
    Timeout,
    PoolExhausted,
    InvalidPoolSize,
    Canceled,
    Driver,
};

/// Read every row or call `deinit` before issuing another statement on the same connection, which
/// otherwise returns `error.RowsOpen`. SQLite notices open rows only after the first `next`.
/// Call `deinit` before closing or releasing the connection. Pool release invalidates
/// all outstanding rows and their slices, including exhausted results.
pub const Rows = struct {
    ptr: *anyopaque,
    state: u8 = 0,
    vtable: *const VTable,

    pub const VTable = struct {
        deinit: *const fn (rows: *Rows) void,
        next: *const fn (rows: *Rows) Error!bool,
        columnCount: *const fn (rows: *const Rows) usize,
        columnName: *const fn (rows: *const Rows, index: usize) Error![]const u8,
        isNull: *const fn (rows: *const Rows, index: usize) Error!bool,
        boolean: *const fn (rows: *const Rows, index: usize) Error!bool,
        int: *const fn (rows: *const Rows, index: usize) Error!i64,
        real: *const fn (rows: *const Rows, index: usize) Error!f64,
        text: *const fn (rows: *const Rows, index: usize) Error![]const u8,
        blob: *const fn (rows: *const Rows, index: usize) Error![]const u8,
    };

    pub fn deinit(rows: *Rows) void {
        rows.vtable.deinit(rows);
        rows.* = undefined;
    }

    /// Slices borrowed from the previous row become invalid.
    pub fn next(rows: *Rows) Error!bool {
        return rows.vtable.next(rows);
    }

    pub fn columnCount(rows: *const Rows) usize {
        return rows.vtable.columnCount(rows);
    }

    /// Borrowed column name valid until `deinit`.
    pub fn columnName(rows: *const Rows, index: usize) Error![]const u8 {
        return rows.vtable.columnName(rows, index);
    }

    pub fn isNull(rows: *const Rows, index: usize) Error!bool {
        return rows.vtable.isNull(rows, index);
    }

    pub fn boolean(rows: *const Rows, index: usize) Error!bool {
        return rows.vtable.boolean(rows, index);
    }

    pub fn int(rows: *const Rows, index: usize) Error!i64 {
        return rows.vtable.int(rows, index);
    }

    pub fn real(rows: *const Rows, index: usize) Error!f64 {
        return rows.vtable.real(rows, index);
    }

    /// UTF-8 bytes borrowed until the next `next()` or `deinit()`.
    pub fn text(rows: *const Rows, index: usize) Error![]const u8 {
        return rows.vtable.text(rows, index);
    }

    /// Raw bytes borrowed until the next `next()` or `deinit()`.
    pub fn blob(rows: *const Rows, index: usize) Error![]const u8 {
        return rows.vtable.blob(rows, index);
    }
};

pub const Conn = struct {
    ptr: *anyopaque,
    dialect: Dialect,
    vtable: *const VTable,
    metrics: ?*Registry = null,
    /// Tests only; borrowed. When attaching faults to this copy, keep the driver alive
    /// until its transaction ends through this handle or `act` returns. See `bazig.testing.sweep`.
    faults: ?*Faults = null,

    pub const VTable = struct {
        query: *const fn (ptr: *anyopaque, sql: []const u8, params: []const Value) Error!Rows,
        exec: *const fn (ptr: *anyopaque, sql: []const u8, params: []const Value) Error!void,
        script: *const fn (ptr: *anyopaque, sql: []const u8) Error!void,
        begin: *const fn (ptr: *anyopaque) Error!void,
        commit: *const fn (ptr: *anyopaque) Error!void,
        rollback: *const fn (ptr: *anyopaque) Error!void,
        inTransaction: *const fn (ptr: *anyopaque) bool,
        changes: *const fn (ptr: *anyopaque) usize,
        lastInsertRowId: *const fn (ptr: *anyopaque) i64,
        errorMessage: *const fn (ptr: *anyopaque) []const u8,
        /// True while the last `Rows` still have a current or unread row.
        rowsOpen: *const fn (ptr: *anyopaque) bool = neverOpen,
        /// Runs rollback SQL without open-row or fault checks. Null falls back to `script`.
        rollbackScript: ?*const fn (ptr: *anyopaque, sql: []const u8) Error!void = null, // internal
    };

    fn neverOpen(_: *anyopaque) bool {
        return false;
    }

    /// Caller must call `deinit`.
    pub fn query(conn: Conn, sql: []const u8, params: []const Value) Error!Rows {
        defer conn.trackTransaction();
        if (try conn.admit(sql)) {
            if (conn.vtable.query(conn.ptr, sql, params)) |initial| {
                var rows = initial;
                defer rows.deinit();
                // SQLite applies a statement with RETURNING only as its rows are read.
                while (rows.next() catch false) {}
            } else |_| {}
            return conn.drop();
        }
        const registry = conn.metrics orelse return conn.vtable.query(conn.ptr, sql, params);
        const start = std.Io.Timestamp.now(registry.io, .awake);
        const rows = conn.vtable.query(conn.ptr, sql, params) catch |err| {
            observe(conn, registry, "query", start, false);
            return err;
        };
        observe(conn, registry, "query", start, true);
        return rows;
    }

    pub fn exec(conn: Conn, sql: []const u8, params: []const Value) Error!void {
        defer conn.trackTransaction();
        if (try conn.admit(sql)) {
            conn.vtable.exec(conn.ptr, sql, params) catch {};
            return conn.drop();
        }
        const registry = conn.metrics orelse return conn.vtable.exec(conn.ptr, sql, params);
        const start = std.Io.Timestamp.now(registry.io, .awake);
        conn.vtable.exec(conn.ptr, sql, params) catch |err| {
            observe(conn, registry, "exec", start, false);
            return err;
        };
        observe(conn, registry, "exec", start, true);
    }

    /// Verify the connection responds to a trivial query.
    pub fn ping(conn: Conn) Error!void {
        var rows = try conn.query("SELECT 1", &.{});
        defer rows.deinit();
        _ = try rows.next();
    }

    /// Execute `sql` with `args` (either a `[]const Value` slice or a tuple of values) and hydrate
    /// every row into `T`. Returns `error.ColumnRange` if the result column count differs from `T`.
    /// Caller owns the returned list and must call `deinit(alloc)` unless using a request arena.
    pub fn all(conn: Conn, comptime T: type, alloc: std.mem.Allocator, sql: []const u8, args: anytype) Error!mapper.List(T) {
        const Args = @TypeOf(args);
        if (Args == []const Value or Args == []Value) {
            return conn.allSlice(T, alloc, sql, args);
        }
        const info = @typeInfo(Args);
        if (info == .pointer and info.pointer.size == .one) {
            const child = @typeInfo(info.pointer.child);
            if (child == .array and child.array.child == Value) {
                return conn.allSlice(T, alloc, sql, args);
            }
        }
        if (info != .@"struct" or !info.@"struct".is_tuple) {
            @compileError("expected a tuple of parameters or []const Value, got " ++ @typeName(Args));
        }
        var params: [info.@"struct".field_names.len]Value = undefined;
        inline for (info.@"struct".field_names, 0..) |name, i| {
            params[i] = @import("query.zig").toValue(@field(args, name));
        }
        return conn.allSlice(T, alloc, sql, &params);
    }

    fn allSlice(conn: Conn, comptime T: type, alloc: std.mem.Allocator, sql: []const u8, params: []const Value) Error!mapper.List(T) {
        var rows = try conn.query(sql, params);
        defer rows.deinit();
        if (rows.columnCount() != @typeInfo(T).@"struct".field_names.len) return error.ColumnRange;
        return mapper.collect(T, &rows, alloc);
    }

    fn observe(conn: Conn, registry: *Registry, operation: []const u8, start: std.Io.Timestamp, ok: bool) void {
        const elapsed = @max(0, start.durationTo(std.Io.Timestamp.now(registry.io, .awake)).toNanoseconds());
        registry.observeDbQuery(@tagName(conn.dialect), operation, @intCast(elapsed), ok);
    }

    /// Execute one or more trusted SQL statements (migrations only; never interpolate request data).
    pub fn script(conn: Conn, sql: []const u8) Error!void {
        defer conn.trackTransaction();
        if (try conn.admit(sql)) {
            conn.vtable.script(conn.ptr, sql) catch {};
            return conn.drop();
        }
        try conn.vtable.script(conn.ptr, sql);
    }

    /// Refuses a call that would discard unread rows, then injects a planned fault. True means the
    /// caller applies the call, then returns `drop()`.
    fn admit(conn: Conn, call: []const u8) Error!bool {
        if (conn.vtable.rowsOpen(conn.ptr)) return error.RowsOpen;
        const faults = conn.faults orelse return false;
        return switch (try faults.next(conn.ptr, call) orelse return false) {
            .busy => error.Busy,
            .dropped, .crash => conn.drop(),
            .reply_lost => true,
        };
    }

    fn trackTransaction(conn: Conn) void {
        const faults = conn.faults orelse return;
        faults.transaction(conn.ptr, if (conn.inTransaction()) conn.vtable.rollback else null);
    }

    /// Rolls back like a server whose client disappeared.
    fn drop(conn: Conn) Error {
        if (conn.inTransaction()) conn.vtable.rollback(conn.ptr) catch |err| return err;
        return error.ConnectionLost;
    }

    pub fn rawBegin(conn: Conn) Error!void { // internal
        defer conn.trackTransaction();
        if (try conn.admit("BEGIN")) {
            conn.vtable.begin(conn.ptr) catch {};
            return conn.drop();
        }
        try conn.vtable.begin(conn.ptr);
    }

    pub fn rawCommit(conn: Conn) Error!void { // internal
        defer conn.trackTransaction();
        if (try conn.admit("COMMIT")) {
            conn.vtable.commit(conn.ptr) catch {};
            return conn.drop();
        }
        try conn.vtable.commit(conn.ptr);
    }

    /// Never a fault: a dropped connection was already rolled back.
    pub fn rawRollback(conn: Conn) Error!void { // internal
        defer conn.trackTransaction();
        if (!conn.dropped()) try conn.vtable.rollback(conn.ptr);
    }

    /// Never a fault and exempt from `RowsOpen`: used by savepoint and sandbox rollbacks.
    pub fn rawRollbackScript(conn: Conn, sql: []const u8) Error!void { // internal
        defer conn.trackTransaction();
        if (conn.dropped()) return;
        if (conn.vtable.rollbackScript) |f| return f(conn.ptr, sql);
        return conn.vtable.script(conn.ptr, sql);
    }

    fn dropped(conn: Conn) bool {
        const faults = conn.faults orelse return false;
        return faults.closed == conn.ptr or faults.crashed();
    }

    /// Defer `deinit` immediately so uncommitted writes roll back on error.
    pub fn begin(conn: Conn) Error!Transaction {
        try conn.rawBegin();
        return .{ .conn = conn };
    }

    /// Defer `deinit` immediately.
    pub fn savepoint(conn: Conn, name: []const u8) Error!Savepoint {
        if (!isValidSavepointName(name)) return error.InvalidSql;
        var sp: Savepoint = .{ .conn = conn, .name_len = @intCast(name.len) };
        @memcpy(sp.name_buf[0..name.len], name);
        var buf: [96]u8 = undefined;
        const sql = std.fmt.bufPrint(&buf, "SAVEPOINT {s}", .{sp.name()}) catch unreachable;
        try conn.script(sql);
        return sp;
    }

    pub fn inTransaction(conn: Conn) bool {
        return conn.vtable.inTransaction(conn.ptr);
    }

    pub fn changes(conn: Conn) usize {
        return conn.vtable.changes(conn.ptr);
    }

    pub fn lastInsertRowId(conn: Conn) i64 {
        return conn.vtable.lastInsertRowId(conn.ptr);
    }

    /// Latest English error text from the driver, borrowed until the next call on this connection.
    pub fn errorMessage(conn: Conn) []const u8 {
        return conn.vtable.errorMessage(conn.ptr);
    }
};

/// Defer `deinit` immediately after `begin`.
pub const Transaction = struct {
    conn: Conn,
    active: bool = true,

    pub fn commit(tx: *Transaction) Error!void {
        if (!tx.active) return error.InactiveTransaction;
        try tx.conn.rawCommit();
        tx.active = false;
    }

    pub fn rollback(tx: *Transaction) Error!void {
        if (!tx.active) return error.InactiveTransaction;
        try tx.conn.rawRollback();
        tx.active = false;
    }

    pub fn deinit(tx: *Transaction) void {
        if (tx.active) tx.rollback() catch |err| std.log.err("database rollback failed: {t}", .{err});
    }
};

/// Defer `deinit` immediately after `savepoint`.
pub const Savepoint = struct {
    conn: Conn,
    name_buf: [63]u8 = undefined,
    name_len: u8,
    active: bool = true,

    pub fn name(sp: *const Savepoint) []const u8 {
        return sp.name_buf[0..sp.name_len];
    }

    pub fn release(sp: *Savepoint) Error!void {
        if (!sp.active) return error.InactiveTransaction;
        var buf: [96]u8 = undefined;
        const sql = std.fmt.bufPrint(&buf, "RELEASE SAVEPOINT {s}", .{sp.name()}) catch unreachable;
        try sp.conn.script(sql);
        sp.active = false;
    }

    pub fn rollback(sp: *Savepoint) Error!void {
        if (!sp.active) return error.InactiveTransaction;
        var buf: [96]u8 = undefined;
        const rb = std.fmt.bufPrint(&buf, "ROLLBACK TO SAVEPOINT {s}", .{sp.name()}) catch unreachable;
        try sp.conn.rawRollbackScript(rb);
        const rel = std.fmt.bufPrint(&buf, "RELEASE SAVEPOINT {s}", .{sp.name()}) catch unreachable;
        try sp.conn.rawRollbackScript(rel);
        sp.active = false;
    }

    pub fn deinit(sp: *Savepoint) void {
        if (sp.active) sp.rollback() catch |err| std.log.err("savepoint rollback failed: {t}", .{err});
    }
};

fn isValidSavepointName(name: []const u8) bool {
    if (name.len == 0 or name.len > 63) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}
