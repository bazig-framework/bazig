//! Keep the `Tracker` at a stable address while its `conn()` handle is in use, then call
//! `deinit()`.
const std = @import("std");
const root = @import("root.zig");
const Conn = root.Conn;
const Rows = root.Rows;
const Value = root.Value;

pub const WarningFn = *const fn (sql: []const u8, count: usize) void;

pub const Options = struct {
    threshold: usize = 5,
    on_warning: ?WarningFn = null,
};

pub const Tracker = struct {
    gpa: std.mem.Allocator,
    inner: Conn,
    options: Options,
    total_queries: usize = 0,
    counts: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn init(gpa: std.mem.Allocator, inner: Conn, options: Options) Tracker {
        return .{ .gpa = gpa, .inner = inner, .options = options };
    }

    pub fn deinit(tr: *Tracker) void {
        var it = tr.counts.keyIterator();
        while (it.next()) |k| tr.gpa.free(k.*);
        tr.counts.deinit(tr.gpa);
        tr.* = undefined;
    }

    pub fn reset(tr: *Tracker) void {
        var it = tr.counts.keyIterator();
        while (it.next()) |k| tr.gpa.free(k.*);
        tr.counts.clearRetainingCapacity();
        tr.total_queries = 0;
    }

    pub fn logWarning(sql: []const u8, count: usize) void {
        std.log.warn("possible N+1 query ({d}x): {s}", .{ count, sql });
    }

    pub fn conn(tr: *Tracker) Conn {
        return .{ .ptr = tr, .dialect = tr.inner.dialect, .vtable = &vtable };
    }

    pub fn expectQueryCount(tr: *const Tracker, expected: usize) !void {
        if (tr.total_queries != expected) return error.QueryCountMismatch;
    }

    /// Fail with `error.RepeatedQuery` if any SQL shape ran more than `max_per_shape` times.
    pub fn expectNoRepeatedQueries(tr: *const Tracker, max_per_shape: usize) !void {
        var it = tr.counts.valueIterator();
        while (it.next()) |count| {
            if (count.* > max_per_shape) return error.RepeatedQuery;
        }
    }

    fn record(tr: *Tracker, sql: []const u8) root.Error!void {
        tr.total_queries += 1;
        if (tr.counts.getPtr(sql)) |entry| {
            entry.* += 1;
            if (entry.* == tr.options.threshold) {
                if (tr.options.on_warning) |cb| cb(sql, entry.*);
            }
            return;
        }
        const owned = tr.gpa.dupe(u8, sql) catch return error.OutOfMemory;
        errdefer tr.gpa.free(owned);
        tr.counts.put(tr.gpa, owned, 1) catch return error.OutOfMemory;
        if (tr.options.threshold == 1) {
            if (tr.options.on_warning) |cb| cb(owned, 1);
        }
    }
};

const vtable: Conn.VTable = .{
    .query = struct {
        fn f(ptr: *anyopaque, sql: []const u8, params: []const Value) root.Error!Rows {
            const tr: *Tracker = @ptrCast(@alignCast(ptr));
            try tr.record(sql);
            return tr.inner.query(sql, params);
        }
    }.f,
    .exec = struct {
        fn f(ptr: *anyopaque, sql: []const u8, params: []const Value) root.Error!void {
            const tr: *Tracker = @ptrCast(@alignCast(ptr));
            try tr.record(sql);
            return tr.inner.exec(sql, params);
        }
    }.f,
    .script = struct {
        fn f(ptr: *anyopaque, sql: []const u8) root.Error!void {
            const tr: *Tracker = @ptrCast(@alignCast(ptr));
            return tr.inner.script(sql);
        }
    }.f,
    .begin = struct {
        fn f(ptr: *anyopaque) root.Error!void {
            const tr: *Tracker = @ptrCast(@alignCast(ptr));
            return tr.inner.rawBegin();
        }
    }.f,
    .commit = struct {
        fn f(ptr: *anyopaque) root.Error!void {
            const tr: *Tracker = @ptrCast(@alignCast(ptr));
            return tr.inner.rawCommit();
        }
    }.f,
    .rollback = struct {
        fn f(ptr: *anyopaque) root.Error!void {
            const tr: *Tracker = @ptrCast(@alignCast(ptr));
            return tr.inner.rawRollback();
        }
    }.f,
    .inTransaction = struct {
        fn f(ptr: *anyopaque) bool {
            const tr: *const Tracker = @ptrCast(@alignCast(ptr));
            return tr.inner.inTransaction();
        }
    }.f,
    .changes = struct {
        fn f(ptr: *anyopaque) usize {
            const tr: *const Tracker = @ptrCast(@alignCast(ptr));
            return tr.inner.changes();
        }
    }.f,
    .lastInsertRowId = struct {
        fn f(ptr: *anyopaque) i64 {
            const tr: *const Tracker = @ptrCast(@alignCast(ptr));
            return tr.inner.lastInsertRowId();
        }
    }.f,
    .errorMessage = struct {
        fn f(ptr: *anyopaque) []const u8 {
            const tr: *const Tracker = @ptrCast(@alignCast(ptr));
            return tr.inner.errorMessage();
        }
    }.f,
    .rowsOpen = struct {
        fn f(ptr: *anyopaque) bool {
            const tr: *const Tracker = @ptrCast(@alignCast(ptr));
            return tr.inner.vtable.rowsOpen(tr.inner.ptr);
        }
    }.f,
    .rollbackScript = struct {
        fn f(ptr: *anyopaque, sql: []const u8) root.Error!void {
            const tr: *Tracker = @ptrCast(@alignCast(ptr));
            return tr.inner.rawRollbackScript(sql);
        }
    }.f,
};
