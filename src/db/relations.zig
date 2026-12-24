const std = @import("std");
const root = @import("root.zig");
const Conn = root.Conn;
const Value = root.Value;
const mapper = @import("mapper.zig");
const toValue = @import("query.zig").toValue;

pub const Kind = enum { belongs_to, has_many, many_to_many };

pub fn BelongsTo(comptime Target: type, comptime fk_field: anytype) type {
    return struct {
        pub const kind: Kind = .belongs_to;
        pub const Child = Target;
        pub const fk_name: []const u8 = @tagName(fk_field);
    };
}

pub fn HasMany(comptime Target: type, comptime fk_field: anytype) type {
    return struct {
        pub const kind: Kind = .has_many;
        pub const Child = Target;
        pub const fk_name: []const u8 = @tagName(fk_field);
    };
}

pub fn ManyToMany(comptime Target: type, comptime pivot_table: []const u8, comptime parent_col: []const u8, comptime target_col: []const u8) type {
    return struct {
        pub const kind: Kind = .many_to_many;
        pub const Child = Target;
        pub const pivot: []const u8 = pivot_table;
        pub const parent_key_col: []const u8 = parent_col;
        pub const target_key_col: []const u8 = target_col;
    };
}

pub fn BelongsToMap(comptime Parent: type, comptime Rel: type) type {
    const Target = Rel.Child;
    const Key = mapper.PkType(Target);
    return struct {
        const Self = @This();
        map: std.AutoHashMapUnmanaged(Key, Target) = .empty,

        pub fn get(self: *const Self, parent: Parent) ?*const Target {
            const raw = @field(parent, Rel.fk_name);
            const key: Key = if (@typeInfo(@TypeOf(raw)) == .optional) (raw orelse return null) else raw;
            return self.map.getPtr(key);
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            var it = self.map.valueIterator();
            while (it.next()) |item| mapper.freeModel(Target, gpa, item.*);
            self.map.deinit(gpa);
            self.* = undefined;
        }
    };
}

pub fn ManyMap(comptime Parent: type, comptime Rel: type) type {
    const Target = Rel.Child;
    const Key = mapper.PkType(Parent);
    const parent_pk = mapper.pkName(Parent);
    return struct {
        const Self = @This();
        groups: std.AutoHashMapUnmanaged(Key, []Target) = .empty,

        pub fn get(self: *const Self, parent: Parent) []const Target {
            return self.groups.get(@field(parent, parent_pk)) orelse &.{};
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            var it = self.groups.valueIterator();
            while (it.next()) |slice| {
                for (slice.*) |item| mapper.freeModel(Target, gpa, item);
                gpa.free(slice.*);
            }
            self.groups.deinit(gpa);
            self.* = undefined;
        }
    };
}

fn SliceElem(comptime S: type) type {
    const ti = @typeInfo(S);
    if (ti == .pointer and ti.pointer.size == .slice) return ti.pointer.child;
    if (ti == .pointer and ti.pointer.size == .one and @typeInfo(ti.pointer.child) == .array)
        return @typeInfo(ti.pointer.child).array.child;
    @compileError("db.load expects a slice or pointer-to-array of parent models, got " ++ @typeName(S));
}

pub fn LoadResult(comptime ParentsSlice: type, comptime rel_name: anytype) type {
    const Parent = SliceElem(ParentsSlice);
    if (!@hasDecl(Parent, "relations")) @compileError(@typeName(Parent) ++ " must declare `pub const relations`");
    const Rel = @field(Parent.relations, @tagName(rel_name));
    return switch (Rel.kind) {
        .belongs_to => BelongsToMap(Parent, Rel),
        .has_many, .many_to_many => ManyMap(Parent, Rel),
    };
}

pub fn load(conn: Conn, alloc: std.mem.Allocator, parents: anytype, comptime rel_name: anytype) !LoadResult(@TypeOf(parents), rel_name) {
    const Parent = SliceElem(@TypeOf(parents));
    const slice: []const Parent = parents;
    const Rel = @field(Parent.relations, @tagName(rel_name));
    return switch (Rel.kind) {
        .belongs_to => loadBelongsTo(Parent, Rel, conn, alloc, slice),
        .has_many => loadHasMany(Parent, Rel, conn, alloc, slice),
        .many_to_many => loadManyToMany(Parent, Rel, conn, alloc, slice),
    };
}

fn loadBelongsTo(comptime Parent: type, comptime Rel: type, conn: Conn, alloc: std.mem.Allocator, parents: []const Parent) !BelongsToMap(Parent, Rel) {
    const Target = Rel.Child;
    const Key = mapper.PkType(Target);
    const target_pk = comptime mapper.pkName(Target);
    var out: BelongsToMap(Parent, Rel) = .{};
    errdefer out.deinit(alloc);
    if (parents.len == 0) return out;

    var seen: std.AutoHashMapUnmanaged(Key, void) = .empty;
    defer seen.deinit(alloc);
    var keys: std.ArrayList(Value) = .empty;
    defer keys.deinit(alloc);
    for (parents) |p| {
        const raw = @field(p, Rel.fk_name);
        const key: Key = if (@typeInfo(@TypeOf(raw)) == .optional) (raw orelse continue) else raw;
        const gop = try seen.getOrPut(alloc, key);
        if (!gop.found_existing) try keys.append(alloc, toValue(key));
    }
    if (keys.items.len == 0) return out;

    var sql: std.Io.Writer.Allocating = .init(alloc);
    defer sql.deinit();
    writeModelSelect(Target, conn.dialect, &sql.writer, target_pk, keys.items.len) catch return error.OutOfMemory;

    var rows = try conn.query(sql.written(), keys.items);
    defer rows.deinit();
    while (try rows.next()) {
        const item = try mapper.hydrate(Target, &rows, alloc);
        errdefer mapper.freeModel(Target, alloc, item);
        const gop = try out.map.getOrPut(alloc, @field(item, target_pk));
        if (gop.found_existing) {
            mapper.freeModel(Target, alloc, item);
        } else {
            gop.value_ptr.* = item;
        }
    }
    return out;
}

fn loadHasMany(comptime Parent: type, comptime Rel: type, conn: Conn, alloc: std.mem.Allocator, parents: []const Parent) !ManyMap(Parent, Rel) {
    const Target = Rel.Child;
    const Key = mapper.PkType(Parent);
    const parent_pk = comptime mapper.pkName(Parent);
    var out: ManyMap(Parent, Rel) = .{};
    errdefer out.deinit(alloc);
    if (parents.len == 0) return out;

    var keys = try uniqueParentKeys(Parent, Key, parent_pk, alloc, parents);
    defer keys.deinit(alloc);
    if (keys.items.len == 0) return out;

    var sql: std.Io.Writer.Allocating = .init(alloc);
    defer sql.deinit();
    writeModelSelect(Target, conn.dialect, &sql.writer, Rel.fk_name, keys.items.len) catch return error.OutOfMemory;

    var buckets: std.AutoHashMapUnmanaged(Key, std.ArrayList(Target)) = .empty;
    defer freeBuckets(Target, Key, alloc, &buckets);

    var rows = try conn.query(sql.written(), keys.items);
    defer rows.deinit();
    while (try rows.next()) {
        const item = try mapper.hydrate(Target, &rows, alloc);
        errdefer mapper.freeModel(Target, alloc, item);
        const raw_fk = @field(item, Rel.fk_name);
        const fk: Key = if (@typeInfo(@TypeOf(raw_fk)) == .optional) (raw_fk orelse {
            mapper.freeModel(Target, alloc, item);
            continue;
        }) else raw_fk;
        const gop = try buckets.getOrPut(alloc, fk);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(alloc, item);
    }

    try finalizeBuckets(Target, Key, alloc, &buckets, &out.groups);
    return out;
}

fn loadManyToMany(comptime Parent: type, comptime Rel: type, conn: Conn, alloc: std.mem.Allocator, parents: []const Parent) !ManyMap(Parent, Rel) {
    const Target = Rel.Child;
    const Key = mapper.PkType(Parent);
    const parent_pk = comptime mapper.pkName(Parent);
    const target_pk = comptime mapper.pkName(Target);
    const info = @typeInfo(Target).@"struct";
    var out: ManyMap(Parent, Rel) = .{};
    errdefer out.deinit(alloc);
    if (parents.len == 0) return out;

    var keys = try uniqueParentKeys(Parent, Key, parent_pk, alloc, parents);
    defer keys.deinit(alloc);
    if (keys.items.len == 0) return out;

    var sql: std.Io.Writer.Allocating = .init(alloc);
    defer sql.deinit();
    writeManyToManySql(Target, Rel, target_pk, info, conn.dialect, &sql.writer, keys.items.len) catch return error.OutOfMemory;

    var buckets: std.AutoHashMapUnmanaged(Key, std.ArrayList(Target)) = .empty;
    defer freeBuckets(Target, Key, alloc, &buckets);

    var rows = try conn.query(sql.written(), keys.items);
    defer rows.deinit();
    while (try rows.next()) {
        const pkey: Key = @intCast(try rows.int(0));
        const item = try mapper.hydrateAt(Target, &rows, 1, alloc);
        errdefer mapper.freeModel(Target, alloc, item);
        const gop = try buckets.getOrPut(alloc, pkey);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(alloc, item);
    }

    try finalizeBuckets(Target, Key, alloc, &buckets, &out.groups);
    return out;
}

fn uniqueParentKeys(comptime Parent: type, comptime Key: type, comptime pk: []const u8, alloc: std.mem.Allocator, parents: []const Parent) !std.ArrayList(Value) {
    var seen: std.AutoHashMapUnmanaged(Key, void) = .empty;
    defer seen.deinit(alloc);
    var keys: std.ArrayList(Value) = .empty;
    errdefer keys.deinit(alloc);
    for (parents) |p| {
        const key = @field(p, pk);
        const gop = try seen.getOrPut(alloc, key);
        if (!gop.found_existing) try keys.append(alloc, toValue(key));
    }
    return keys;
}

fn freeBuckets(comptime Target: type, comptime Key: type, alloc: std.mem.Allocator, buckets: *std.AutoHashMapUnmanaged(Key, std.ArrayList(Target))) void {
    var it = buckets.valueIterator();
    while (it.next()) |list| {
        for (list.items) |item| mapper.freeModel(Target, alloc, item);
        list.deinit(alloc);
    }
    buckets.deinit(alloc);
}

fn finalizeBuckets(
    comptime Target: type,
    comptime Key: type,
    alloc: std.mem.Allocator,
    buckets: *std.AutoHashMapUnmanaged(Key, std.ArrayList(Target)),
    groups: *std.AutoHashMapUnmanaged(Key, []Target),
) !void {
    var it = buckets.iterator();
    while (it.next()) |entry| {
        const owned = try entry.value_ptr.toOwnedSlice(alloc);
        errdefer {
            for (owned) |item| mapper.freeModel(Target, alloc, item);
            alloc.free(owned);
        }
        try groups.put(alloc, entry.key_ptr.*, owned);
    }
}

fn writeModelSelect(comptime Model: type, dialect: root.Dialect, w: *std.Io.Writer, filter_col: []const u8, key_count: usize) !void {
    const info = @typeInfo(Model).@"struct";
    try w.writeAll("SELECT ");
    inline for (info.field_names, 0..) |name, i| {
        if (i > 0) try w.writeAll(", ");
        try dialect.quoteIdent(w, name);
    }
    try w.writeAll(" FROM ");
    try dialect.quoteIdent(w, Model.table);
    try w.writeAll(" WHERE ");
    try dialect.quoteIdent(w, filter_col);
    try w.writeAll(" IN (");
    for (0..key_count) |i| {
        if (i > 0) try w.writeAll(", ");
        try dialect.placeholder(w, i + 1);
    }
    try w.writeByte(')');
}

fn writeManyToManySql(comptime Target: type, comptime Rel: type, comptime target_pk: []const u8, comptime info: anytype, dialect: root.Dialect, w: *std.Io.Writer, key_count: usize) !void {
    try w.writeAll("SELECT ");
    try dialect.quoteIdent(w, Rel.pivot);
    try w.writeByte('.');
    try dialect.quoteIdent(w, Rel.parent_key_col);
    inline for (info.field_names) |name| {
        try w.writeAll(", ");
        try dialect.quoteIdent(w, Target.table);
        try w.writeByte('.');
        try dialect.quoteIdent(w, name);
    }
    try w.writeAll(" FROM ");
    try dialect.quoteIdent(w, Target.table);
    try w.writeAll(" INNER JOIN ");
    try dialect.quoteIdent(w, Rel.pivot);
    try w.writeAll(" ON ");
    try dialect.quoteIdent(w, Target.table);
    try w.writeByte('.');
    try dialect.quoteIdent(w, target_pk);
    try w.writeAll(" = ");
    try dialect.quoteIdent(w, Rel.pivot);
    try w.writeByte('.');
    try dialect.quoteIdent(w, Rel.target_key_col);
    try w.writeAll(" WHERE ");
    try dialect.quoteIdent(w, Rel.pivot);
    try w.writeByte('.');
    try dialect.quoteIdent(w, Rel.parent_key_col);
    try w.writeAll(" IN (");
    for (0..key_count) |i| {
        if (i > 0) try w.writeAll(", ");
        try dialect.placeholder(w, i + 1);
    }
    try w.writeByte(')');
}
