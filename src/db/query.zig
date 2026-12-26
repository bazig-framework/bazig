//! Caller owns compiled SQL and params.
const std = @import("std");
const root = @import("root.zig");
const Conn = root.Conn;
const Rows = root.Rows;
const Value = root.Value;
const Dialect = @import("dialect.zig").Dialect;
const search = @import("search.zig");

pub const Op = enum {
    eq,
    ne,
    lt,
    lte,
    gt,
    gte,
    like,

    pub fn sql(op: Op) []const u8 {
        return switch (op) {
            .eq => "=",
            .ne => "!=",
            .lt => "<",
            .lte => "<=",
            .gt => ">",
            .gte => ">=",
            .like => "LIKE",
        };
    }
};

pub const Order = enum {
    asc,
    desc,

    pub fn sql(dir: Order) []const u8 {
        return switch (dir) {
            .asc => "ASC",
            .desc => "DESC",
        };
    }
};

/// Free with `deinit(gpa)`.
pub const Compiled = struct {
    sql: []u8,
    params: []Value,

    pub fn deinit(c: *Compiled, gpa: std.mem.Allocator) void {
        gpa.free(c.sql);
        gpa.free(c.params);
        c.* = undefined;
    }
};

const JoinKind = enum { inner, left };

const Join = struct {
    kind: JoinKind,
    table: []const u8,
    left_col: []const u8,
    right_col: []const u8,
};

const Predicate = union(enum) {
    cmp: struct { or_branch: bool, col: []const u8, op: Op, val: Value },
    in_list: struct { or_branch: bool, col: []const u8, vals: []const Value },
    null_check: struct { or_branch: bool, col: []const u8, is_null: bool },
    search: struct { col: []const u8, text: []const u8, config: search.Config, mode: search.Mode },
};

const Sort = union(enum) {
    column: struct { col: []const u8, dir: Order },
    rank: struct { col: []const u8, text: []const u8, config: search.Config, mode: search.Mode, weights: ?search.RankWeights },
};

pub fn toValue(val: anytype) Value {
    const T = @TypeOf(val);
    const info = @typeInfo(T);
    if (info == .optional) {
        return if (val) |inner| toValue(inner) else .null;
    }
    if (T == Value) return val;
    if (T == bool) return .{ .bool = val };
    if (info == .int or info == .comptime_int) return .{ .int = @intCast(val) };
    if (info == .float or info == .comptime_float) return .{ .real = @floatCast(val) };
    if (info == .pointer and info.pointer.size == .slice and info.pointer.child == u8) return .{ .text = val };
    if (info == .pointer and info.pointer.size == .one) {
        const child = @typeInfo(info.pointer.child);
        if (child == .array and child.array.child == u8) return .{ .text = val };
    }
    @compileError("unsupported SQL parameter type: " ++ @typeName(T));
}

pub const TableQuery = struct {
    gpa: std.mem.Allocator,
    table_name: []const u8,
    columns: std.ArrayList([]const u8) = .empty,
    joins: std.ArrayList(Join) = .empty,
    predicates: std.ArrayList(Predicate) = .empty,
    groups: std.ArrayList([]const u8) = .empty,
    havings: std.ArrayList(Predicate) = .empty,
    orders: std.ArrayList(Sort) = .empty,
    limit_val: ?u64 = null,
    offset_val: ?u64 = null,

    pub fn init(gpa: std.mem.Allocator, table_name: []const u8) TableQuery {
        return .{ .gpa = gpa, .table_name = table_name };
    }

    pub fn deinit(q: *TableQuery) void {
        for (q.predicates.items) |p| if (p == .in_list) q.gpa.free(p.in_list.vals);
        q.columns.deinit(q.gpa);
        q.joins.deinit(q.gpa);
        q.predicates.deinit(q.gpa);
        q.groups.deinit(q.gpa);
        q.havings.deinit(q.gpa);
        q.orders.deinit(q.gpa);
        q.* = undefined;
    }

    pub fn select(q: *TableQuery, cols: []const []const u8) !void {
        q.columns.clearRetainingCapacity();
        try q.columns.appendSlice(q.gpa, cols);
    }

    pub fn join(q: *TableQuery, table_name: []const u8, left_col: []const u8, right_col: []const u8) !void {
        try q.joins.append(q.gpa, .{ .kind = .inner, .table = table_name, .left_col = left_col, .right_col = right_col });
    }

    pub fn leftJoin(q: *TableQuery, table_name: []const u8, left_col: []const u8, right_col: []const u8) !void {
        try q.joins.append(q.gpa, .{ .kind = .left, .table = table_name, .left_col = left_col, .right_col = right_col });
    }

    pub fn where(q: *TableQuery, col: []const u8, op: Op, val: Value) !void {
        try q.predicates.append(q.gpa, .{ .cmp = .{ .or_branch = false, .col = col, .op = op, .val = val } });
    }

    pub fn orWhere(q: *TableQuery, col: []const u8, op: Op, val: Value) !void {
        try q.predicates.append(q.gpa, .{ .cmp = .{ .or_branch = true, .col = col, .op = op, .val = val } });
    }

    pub fn whereIn(q: *TableQuery, col: []const u8, vals: []const Value) !void {
        const copy = try q.gpa.dupe(Value, vals);
        errdefer q.gpa.free(copy);
        try q.predicates.append(q.gpa, .{ .in_list = .{ .or_branch = false, .col = col, .vals = copy } });
    }

    pub fn whereNull(q: *TableQuery, col: []const u8) !void {
        try q.predicates.append(q.gpa, .{ .null_check = .{ .or_branch = false, .col = col, .is_null = true } });
    }

    pub fn whereNotNull(q: *TableQuery, col: []const u8) !void {
        try q.predicates.append(q.gpa, .{ .null_check = .{ .or_branch = false, .col = col, .is_null = false } });
    }

    pub fn groupBy(q: *TableQuery, col: []const u8) !void {
        try q.groups.append(q.gpa, col);
    }

    pub fn having(q: *TableQuery, expr: []const u8, op: Op, val: Value) !void {
        try q.havings.append(q.gpa, .{ .cmp = .{ .or_branch = false, .col = expr, .op = op, .val = val } });
    }

    pub fn orderBy(q: *TableQuery, col: []const u8, dir: Order) !void {
        try q.orders.append(q.gpa, .{ .column = .{ .col = col, .dir = dir } });
    }

    fn addSearch(q: *TableQuery, col: []const u8, text: []const u8, options: search.Options) !void {
        try q.predicates.append(q.gpa, .{ .search = .{
            .col = col,
            .text = text,
            .config = options.config,
            .mode = options.mode,
        } });
    }

    fn addRank(q: *TableQuery, col: []const u8, text: []const u8, options: search.RankOptions) !void {
        try q.orders.append(q.gpa, .{ .rank = .{
            .col = col,
            .text = text,
            .config = options.config,
            .mode = options.mode,
            .weights = options.weights,
        } });
    }

    fn hasSearch(q: *const TableQuery) bool {
        for (q.predicates.items) |p| if (p == .search) return true;
        for (q.orders.items) |o| if (o == .rank) return true;
        return false;
    }

    pub fn limit(q: *TableQuery, n: u64) void {
        q.limit_val = n;
    }

    pub fn offset(q: *TableQuery, n: u64) void {
        q.offset_val = n;
    }

    pub fn compile(q: *const TableQuery, dialect: Dialect) !Compiled {
        return q.compileSelect(dialect, null);
    }

    fn compileSelect(q: *const TableQuery, dialect: Dialect, override_projection: ?[]const u8) (error{OutOfMemory} || error{Unsupported})!Compiled {
        if (dialect != .postgres and q.hasSearch()) return error.Unsupported;
        var sql: std.Io.Writer.Allocating = .init(q.gpa);
        errdefer sql.deinit();
        var params: std.ArrayList(Value) = .empty;
        errdefer params.deinit(q.gpa);
        q.writeSelect(dialect, &sql.writer, &params, override_projection) catch return error.OutOfMemory;
        const out_sql = try sql.toOwnedSlice();
        errdefer q.gpa.free(out_sql);
        const out_params = try params.toOwnedSlice(q.gpa);
        return .{ .sql = out_sql, .params = out_params };
    }

    fn writeSelect(q: *const TableQuery, dialect: Dialect, w: *std.Io.Writer, params: *std.ArrayList(Value), override_projection: ?[]const u8) !void {
        try w.writeAll("SELECT ");
        if (override_projection) |proj| {
            try w.writeAll(proj);
        } else if (q.columns.items.len == 0) {
            try w.writeByte('*');
        } else {
            for (q.columns.items, 0..) |col, i| {
                if (i > 0) try w.writeAll(", ");
                try writeColOrExpr(dialect, w, col);
            }
        }
        try w.writeAll(" FROM ");
        try dialect.quoteIdent(w, q.table_name);

        for (q.joins.items) |j| {
            try w.writeAll(if (j.kind == .inner) " INNER JOIN " else " LEFT JOIN ");
            try dialect.quoteIdent(w, j.table);
            try w.writeAll(" ON ");
            try writeQualified(dialect, w, j.left_col);
            try w.writeAll(" = ");
            try writeQualified(dialect, w, j.right_col);
        }

        try writePredicates(q.gpa, dialect, w, params, " WHERE ", q.predicates.items);

        if (override_projection == null) {
            if (q.groups.items.len > 0) {
                try w.writeAll(" GROUP BY ");
                for (q.groups.items, 0..) |g, i| {
                    if (i > 0) try w.writeAll(", ");
                    try writeQualified(dialect, w, g);
                }
            }
            try writePredicates(q.gpa, dialect, w, params, " HAVING ", q.havings.items);
            if (q.orders.items.len > 0) {
                try w.writeAll(" ORDER BY ");
                for (q.orders.items, 0..) |o, i| {
                    if (i > 0) try w.writeAll(", ");
                    switch (o) {
                        .column => |c| {
                            try writeQualified(dialect, w, c.col);
                            try w.writeByte(' ');
                            try w.writeAll(c.dir.sql());
                        },
                        .rank => |r| {
                            try w.writeAll("ts_rank(");
                            if (r.weights) |weights| {
                                try w.print("'{{{d},{d},{d},{d}}}', ", .{ weights.d, weights.c, weights.b, weights.a });
                            }
                            try writeColOrExpr(dialect, w, r.col);
                            try w.writeAll(", ");
                            try writeTsQuery(q.gpa, dialect, w, params, r.mode, r.config, r.text);
                            try w.writeAll(") DESC");
                        },
                    }
                }
            }
            if (q.limit_val) |n| try w.print(" LIMIT {d}", .{n});
            if (q.offset_val) |n| try w.print(" OFFSET {d}", .{n});
        }
    }

    pub fn compileDelete(q: *const TableQuery, dialect: Dialect) (error{OutOfMemory} || error{Unsupported})!Compiled {
        if (dialect != .postgres and q.hasSearch()) return error.Unsupported;
        var sql: std.Io.Writer.Allocating = .init(q.gpa);
        errdefer sql.deinit();
        var params: std.ArrayList(Value) = .empty;
        errdefer params.deinit(q.gpa);
        q.writeDelete(dialect, &sql.writer, &params) catch return error.OutOfMemory;
        const out_sql = try sql.toOwnedSlice();
        errdefer q.gpa.free(out_sql);
        const out_params = try params.toOwnedSlice(q.gpa);
        return .{ .sql = out_sql, .params = out_params };
    }

    fn writeDelete(q: *const TableQuery, dialect: Dialect, w: *std.Io.Writer, params: *std.ArrayList(Value)) !void {
        try w.writeAll("DELETE FROM ");
        try dialect.quoteIdent(w, q.table_name);
        try writePredicates(q.gpa, dialect, w, params, " WHERE ", q.predicates.items);
    }

    /// Caller calls `rows.deinit()`.
    pub fn query(q: *const TableQuery, conn: Conn) !Rows {
        var compiled = try q.compile(conn.dialect);
        defer compiled.deinit(q.gpa);
        return conn.query(compiled.sql, compiled.params);
    }

    pub fn count(q: *const TableQuery, conn: Conn) !i64 {
        var compiled = try q.compileSelect(conn.dialect, "COUNT(*)");
        defer compiled.deinit(q.gpa);
        var rows = try conn.query(compiled.sql, compiled.params);
        defer rows.deinit();
        if (!try rows.next()) return 0;
        return rows.int(0);
    }

    pub fn exists(q: *const TableQuery, conn: Conn) !bool {
        return (try q.count(conn)) > 0;
    }

    pub fn delete(q: *const TableQuery, conn: Conn) !usize {
        var compiled = try q.compileDelete(conn.dialect);
        defer compiled.deinit(q.gpa);
        try conn.exec(compiled.sql, compiled.params);
        return conn.changes();
    }
};

pub fn ModelQuery(comptime Model: type) type {
    if (!@hasDecl(Model, "table")) @compileError(@typeName(Model) ++ " must declare `pub const table`");
    const info = @typeInfo(Model).@"struct";
    const Field = std.meta.FieldEnum(Model);
    const col_names = comptime blk: {
        var names: [info.field_names.len][]const u8 = undefined;
        for (info.field_names, 0..) |name, i| names[i] = name;
        break :blk names;
    };

    return struct {
        const Self = @This();
        inner: TableQuery,

        pub fn init(gpa: std.mem.Allocator) Self {
            return .{ .inner = TableQuery.init(gpa, Model.table) };
        }

        pub fn deinit(q: *Self) void {
            q.inner.deinit();
        }

        fn FieldType(comptime field: Field) type {
            return @FieldType(Model, @tagName(field));
        }

        fn NonNullFieldType(comptime field: Field) type {
            const T = FieldType(field);
            return switch (@typeInfo(T)) {
                .optional => |opt| opt.child,
                else => T,
            };
        }

        pub fn where(q: *Self, comptime field: Field, op: Op, value: FieldType(field)) !void {
            try q.inner.where(@tagName(field), op, toValue(value));
        }

        pub fn orWhere(q: *Self, comptime field: Field, op: Op, value: FieldType(field)) !void {
            try q.inner.orWhere(@tagName(field), op, toValue(value));
        }

        pub fn whereIn(q: *Self, comptime field: Field, values: []const NonNullFieldType(field)) !void {
            const boxed = try q.inner.gpa.alloc(Value, values.len);
            defer q.inner.gpa.free(boxed);
            for (values, 0..) |v, i| boxed[i] = toValue(v);
            try q.inner.whereIn(@tagName(field), boxed);
        }

        pub fn whereNull(q: *Self, comptime field: Field) !void {
            try q.inner.whereNull(@tagName(field));
        }

        pub fn whereNotNull(q: *Self, comptime field: Field) !void {
            try q.inner.whereNotNull(@tagName(field));
        }

        pub fn orderBy(q: *Self, comptime field: Field, dir: Order) !void {
            try q.inner.orderBy(@tagName(field), dir);
        }

        /// `query` is borrowed until the compiled query is deinited. Other dialects return
        /// `error.Unsupported` from `compile`, `all`, `first`, `count`, `exists` and `delete`.
        pub fn whereSearch(q: *Self, comptime field: Field, query: []const u8, options: search.Options) !void {
            try q.inner.addSearch(@tagName(field), query, options);
        }

        /// `query` is borrowed until the compiled query is deinited. Other dialects return
        /// `error.Unsupported`.
        pub fn orderByRank(q: *Self, comptime field: Field, query: []const u8, options: search.RankOptions) !void {
            try q.inner.addRank(@tagName(field), query, options);
        }

        pub fn limit(q: *Self, n: u64) void {
            q.inner.limit(n);
        }

        pub fn offset(q: *Self, n: u64) void {
            q.inner.offset(n);
        }

        pub fn compile(q: *Self, dialect: Dialect) !Compiled {
            try q.inner.select(&col_names);
            return q.inner.compile(dialect);
        }

        pub fn count(q: *const Self, conn: Conn) !i64 {
            return q.inner.count(conn);
        }

        pub fn exists(q: *const Self, conn: Conn) !bool {
            return q.inner.exists(conn);
        }

        pub fn delete(q: *const Self, conn: Conn) !usize {
            return q.inner.delete(conn);
        }

        pub fn all(q: *Self, conn: Conn, alloc: std.mem.Allocator) !@import("mapper.zig").List(Model) {
            var compiled = try q.compile(conn.dialect);
            defer compiled.deinit(q.inner.gpa);
            var rows = try conn.query(compiled.sql, compiled.params);
            defer rows.deinit();
            return @import("mapper.zig").collect(Model, &rows, alloc);
        }

        pub fn first(q: *Self, conn: Conn, alloc: std.mem.Allocator) !?@import("mapper.zig").Result(Model) {
            const saved_limit = q.inner.limit_val;
            q.inner.limit_val = 1;
            defer q.inner.limit_val = saved_limit;
            var compiled = try q.compile(conn.dialect);
            defer compiled.deinit(q.inner.gpa);
            var rows = try conn.query(compiled.sql, compiled.params);
            defer rows.deinit();
            if (!try rows.next()) return null;
            return .{ .value = try @import("mapper.zig").hydrate(Model, &rows, alloc) };
        }
    };
}

fn writeColOrExpr(dialect: Dialect, w: *std.Io.Writer, raw: []const u8) std.Io.Writer.Error!void {
    if (std.mem.findAny(u8, raw, " ()*") != null) {
        try w.writeAll(raw);
    } else {
        try writeQualified(dialect, w, raw);
    }
}

fn writeQualified(dialect: Dialect, w: *std.Io.Writer, ident: []const u8) std.Io.Writer.Error!void {
    var parts = std.mem.splitScalar(u8, ident, '.');
    var first = true;
    while (parts.next()) |seg| {
        if (!first) try w.writeByte('.');
        first = false;
        try dialect.quoteIdent(w, seg);
    }
}

fn writePredicates(
    gpa: std.mem.Allocator,
    dialect: Dialect,
    w: *std.Io.Writer,
    params: *std.ArrayList(Value),
    prefix: []const u8,
    items: []const Predicate,
) !void {
    if (items.len == 0) return;
    try w.writeAll(prefix);
    for (items, 0..) |pred, i| {
        switch (pred) {
            .cmp => |c| {
                if (i > 0) try w.writeAll(if (c.or_branch) " OR " else " AND ");
                try writeColOrExpr(dialect, w, c.col);
                try w.writeByte(' ');
                try w.writeAll(c.op.sql());
                try w.writeByte(' ');
                try params.append(gpa, c.val);
                try dialect.placeholder(w, params.items.len);
            },
            .in_list => |inl| {
                if (i > 0) try w.writeAll(if (inl.or_branch) " OR " else " AND ");
                if (inl.vals.len == 0) {
                    try w.writeAll("1 = 0");
                } else {
                    try writeQualified(dialect, w, inl.col);
                    try w.writeAll(" IN (");
                    for (inl.vals, 0..) |v, k| {
                        if (k > 0) try w.writeAll(", ");
                        try params.append(gpa, v);
                        try dialect.placeholder(w, params.items.len);
                    }
                    try w.writeByte(')');
                }
            },
            .null_check => |nc| {
                if (i > 0) try w.writeAll(if (nc.or_branch) " OR " else " AND ");
                try writeQualified(dialect, w, nc.col);
                try w.writeAll(if (nc.is_null) " IS NULL" else " IS NOT NULL");
            },
            .search => |s| {
                if (i > 0) try w.writeAll(" AND ");
                try writeColOrExpr(dialect, w, s.col);
                try w.writeAll(" @@ ");
                try writeTsQuery(gpa, dialect, w, params, s.mode, s.config, s.text);
            },
        }
    }
}

fn writeTsQuery(
    gpa: std.mem.Allocator,
    dialect: Dialect,
    w: *std.Io.Writer,
    params: *std.ArrayList(Value),
    mode: search.Mode,
    config: search.Config,
    text: []const u8,
) !void {
    try w.writeAll(mode.functionName());
    try w.writeByte('(');
    try params.append(gpa, .{ .text = config.name() });
    try dialect.placeholder(w, params.items.len);
    try w.writeAll(", ");
    try params.append(gpa, .{ .text = text });
    try dialect.placeholder(w, params.items.len);
    try w.writeByte(')');
}
