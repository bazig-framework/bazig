//! Every hydrating operation allocates slices into the caller's allocator: use `ctx.allocator()`
//! (no individual frees needed) or call `deinit(gpa)` on `Result(T)` / `List(T)` when using a
//! general-purpose allocator.
const std = @import("std");
const root = @import("root.zig");
const Conn = root.Conn;
const Rows = root.Rows;
const Value = root.Value;
const toValue = @import("query.zig").toValue;

/// Call `deinit(gpa)` when allocated with a general-purpose allocator; optional when allocated in a
/// request arena.
pub fn Result(comptime T: type) type {
    return struct {
        value: T,

        pub fn deinit(r: *@This(), gpa: std.mem.Allocator) void {
            freeModel(T, gpa, r.value);
            r.* = undefined;
        }
    };
}

/// Owned list of hydrated models. Call `deinit(gpa)` when allocated with a general-purpose
/// allocator; optional when allocated in a request arena.
pub fn List(comptime T: type) type {
    return struct {
        items: []T,

        pub fn deinit(list: *@This(), gpa: std.mem.Allocator) void {
            for (list.items) |item| freeModel(T, gpa, item);
            gpa.free(list.items);
            list.* = undefined;
        }
    };
}

pub fn pkName(comptime Model: type) []const u8 {
    if (!@hasDecl(Model, "table")) @compileError(@typeName(Model) ++ " must declare `pub const table`");
    if (@hasDecl(Model, "primary_key")) return @tagName(Model.primary_key);
    return "id";
}

fn isGenerated(comptime Model: type, comptime name: []const u8) bool {
    if (!@hasDecl(Model, "generated")) return false;
    inline for (Model.generated) |g| {
        if (comptime std.mem.eql(u8, g, name)) return true;
    }
    return false;
}

pub fn PkType(comptime Model: type) type {
    return @FieldType(Model, pkName(Model));
}

/// Free all heap-duplicated slice fields inside `value`.
pub fn freeModel(comptime Model: type, gpa: std.mem.Allocator, value: Model) void {
    const info = @typeInfo(Model).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        freeField(F, gpa, @field(value, name));
    }
}

fn freeField(comptime F: type, gpa: std.mem.Allocator, value: F) void {
    if (F == []const u8 or F == []u8) {
        gpa.free(value);
    } else if (@typeInfo(F) == .optional) {
        if (value) |inner| freeField(@typeInfo(F).optional.child, gpa, inner);
    }
}

pub fn hydrate(comptime Model: type, rows: *const Rows, alloc: std.mem.Allocator) !Model {
    return hydrateAt(Model, rows, 0, alloc);
}

pub fn hydrateAt(comptime Model: type, rows: *const Rows, offset: usize, alloc: std.mem.Allocator) !Model {
    const info = @typeInfo(Model).@"struct";
    var out: Model = undefined;
    var initialized: usize = 0;
    errdefer {
        inline for (info.field_names, info.field_types, 0..) |name, F, idx| {
            if (idx < initialized) freeField(F, alloc, @field(out, name));
        }
    }
    inline for (info.field_names, info.field_types, 0..) |name, F, idx| {
        @field(out, name) = try readField(F, rows, offset + idx, alloc);
        initialized = idx + 1;
    }
    return out;
}

fn readField(comptime F: type, rows: *const Rows, idx: usize, alloc: std.mem.Allocator) !F {
    const ti = @typeInfo(F);
    if (ti == .optional) {
        if (try rows.isNull(idx)) return null;
        return try readField(ti.optional.child, rows, idx, alloc);
    }
    if (F == bool) return try rows.boolean(idx);
    if (ti == .int) return @intCast(try rows.int(idx));
    if (ti == .float) return @floatCast(try rows.real(idx));
    if (F == []const u8 or F == []u8) return try alloc.dupe(u8, try rows.text(idx));
    @compileError("unsupported model field type: " ++ @typeName(F));
}

pub fn find(comptime Model: type, conn: Conn, alloc: std.mem.Allocator, id: PkType(Model)) !?Result(Model) {
    const info = @typeInfo(Model).@"struct";
    const pk = comptime pkName(Model);
    var sql_buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&sql_buf);
    try w.writeAll("SELECT ");
    inline for (info.field_names, 0..) |name, i| {
        if (i > 0) try w.writeAll(", ");
        try conn.dialect.quoteIdent(&w, name);
    }
    try w.writeAll(" FROM ");
    try conn.dialect.quoteIdent(&w, Model.table);
    try w.writeAll(" WHERE ");
    try conn.dialect.quoteIdent(&w, pk);
    try w.writeAll(" = ");
    try conn.dialect.placeholder(&w, 1);
    try w.writeAll(" LIMIT 1");

    var rows = try conn.query(w.buffered(), &.{toValue(id)});
    defer rows.deinit();
    if (!try rows.next()) return null;
    return .{ .value = try hydrate(Model, &rows, alloc) };
}

pub fn insert(comptime Model: type, conn: Conn, value: Model) !PkType(Model) {
    const info = @typeInfo(Model).@"struct";
    const pk = comptime pkName(Model);
    const Pk = PkType(Model);
    const omit_pk = comptime (@typeInfo(Pk) == .int);
    const skip_pk = if (omit_pk) @field(value, pk) == 0 else false;

    var sql_buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&sql_buf);
    var params: [info.field_names.len]Value = undefined;
    var param_len: usize = 0;

    try w.writeAll("INSERT INTO ");
    try conn.dialect.quoteIdent(&w, Model.table);
    try w.writeAll(" (");
    var first = true;
    inline for (info.field_names) |name| {
        const is_pk = comptime std.mem.eql(u8, name, pk);
        const generated = comptime isGenerated(Model, name);
        if (!(is_pk and skip_pk) and !generated) {
            if (!first) try w.writeAll(", ");
            first = false;
            try conn.dialect.quoteIdent(&w, name);
            params[param_len] = toValue(@field(value, name));
            param_len += 1;
        }
    }
    try w.writeAll(") VALUES (");
    for (0..param_len) |i| {
        if (i > 0) try w.writeAll(", ");
        try conn.dialect.placeholder(&w, i + 1);
    }
    try w.writeByte(')');

    if (conn.dialect.supportsReturning()) {
        try w.writeAll(" RETURNING ");
        try conn.dialect.quoteIdent(&w, pk);
        var rows = try conn.query(w.buffered(), params[0..param_len]);
        defer rows.deinit();
        if (!try rows.next()) return error.NoCurrentRow;
        if (@typeInfo(Pk) == .int) return @intCast(try rows.int(0));
        return @field(value, pk);
    } else {
        try conn.exec(w.buffered(), params[0..param_len]);
        if (omit_pk and skip_pk) return @intCast(conn.lastInsertRowId());
        return @field(value, pk);
    }
}

pub fn update(comptime Model: type, conn: Conn, value: Model) !bool {
    const info = @typeInfo(Model).@"struct";
    const pk = comptime pkName(Model);

    var sql_buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&sql_buf);
    var params: [info.field_names.len]Value = undefined;
    var param_len: usize = 0;

    try w.writeAll("UPDATE ");
    try conn.dialect.quoteIdent(&w, Model.table);
    try w.writeAll(" SET ");
    var first = true;
    inline for (info.field_names) |name| {
        if (comptime !std.mem.eql(u8, name, pk) and !isGenerated(Model, name)) {
            if (!first) try w.writeAll(", ");
            first = false;
            try conn.dialect.quoteIdent(&w, name);
            try w.writeAll(" = ");
            param_len += 1;
            try conn.dialect.placeholder(&w, param_len);
            params[param_len - 1] = toValue(@field(value, name));
        }
    }
    try w.writeAll(" WHERE ");
    try conn.dialect.quoteIdent(&w, pk);
    try w.writeAll(" = ");
    param_len += 1;
    try conn.dialect.placeholder(&w, param_len);
    params[param_len - 1] = toValue(@field(value, pk));

    try conn.exec(w.buffered(), params[0..param_len]);
    return conn.changes() > 0;
}

pub fn delete(comptime Model: type, conn: Conn, id: PkType(Model)) !bool {
    const pk = comptime pkName(Model);
    var sql_buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&sql_buf);
    try w.writeAll("DELETE FROM ");
    try conn.dialect.quoteIdent(&w, Model.table);
    try w.writeAll(" WHERE ");
    try conn.dialect.quoteIdent(&w, pk);
    try w.writeAll(" = ");
    try conn.dialect.placeholder(&w, 1);

    try conn.exec(w.buffered(), &.{toValue(id)});
    return conn.changes() > 0;
}

/// Hydrate all rows from an open cursor into an owned `List(Model)`.
pub fn collect(comptime Model: type, rows: *Rows, alloc: std.mem.Allocator) !List(Model) {
    var items: std.ArrayList(Model) = .empty;
    errdefer {
        for (items.items) |item| freeModel(Model, alloc, item);
        items.deinit(alloc);
    }
    while (try rows.next()) {
        const model = try hydrate(Model, rows, alloc);
        errdefer freeModel(Model, alloc, model);
        try items.append(alloc, model);
    }
    return .{ .items = try items.toOwnedSlice(alloc) };
}
