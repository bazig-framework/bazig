const std = @import("std");
const Dialect = @import("dialect.zig").Dialect;
const search = @import("search.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const OnDelete = enum { no_action, restrict, cascade, set_null };

pub const SearchWeight = enum {
    a,
    b,
    c,
    d,

    pub fn label(weight: SearchWeight) u8 {
        return switch (weight) {
            .a => 'A',
            .b => 'B',
            .c => 'C',
            .d => 'D',
        };
    }
};

pub const SearchField = struct {
    name: []const u8,
    weight: SearchWeight = .d,
};

pub const SearchColumnOptions = struct {
    config: search.Config = .simple,
    fields: []const SearchField,
};

pub const ForeignKey = struct {
    table: []const u8,
    column: []const u8 = "id",
    on_delete: OnDelete = .no_action,
};

pub const Default = union(enum) {
    int: i64,
    bool: bool,
    text: []const u8,
};

pub const ColumnOptions = struct {
    nullable: bool = false,
    unique: bool = false,
    primary_key: bool = false,
    default: ?Default = null,
    references: ?ForeignKey = null,
};

pub const ColumnType = union(enum) {
    id,
    int,
    big_int,
    string: u16,
    text,
    boolean,
    float,
    blob,
    timestamp,
};

pub const Column = struct {
    name: []const u8,
    kind: ColumnType,
    options: ColumnOptions = .{},

    pub fn id(name: []const u8) Column {
        return .{ .name = name, .kind = .id, .options = .{ .primary_key = true } };
    }

    pub fn int(name: []const u8, opts: ColumnOptions) Column {
        return .{ .name = name, .kind = .int, .options = opts };
    }

    pub fn bigInt(name: []const u8, opts: ColumnOptions) Column {
        return .{ .name = name, .kind = .big_int, .options = opts };
    }

    pub fn string(name: []const u8, max_len: u16, opts: ColumnOptions) Column {
        return .{ .name = name, .kind = .{ .string = max_len }, .options = opts };
    }

    pub fn text(name: []const u8, opts: ColumnOptions) Column {
        return .{ .name = name, .kind = .text, .options = opts };
    }

    pub fn boolean(name: []const u8, opts: ColumnOptions) Column {
        return .{ .name = name, .kind = .boolean, .options = opts };
    }

    pub fn float(name: []const u8, opts: ColumnOptions) Column {
        return .{ .name = name, .kind = .float, .options = opts };
    }

    pub fn blob(name: []const u8, opts: ColumnOptions) Column {
        return .{ .name = name, .kind = .blob, .options = opts };
    }

    pub fn timestamp(name: []const u8, opts: ColumnOptions) Column {
        return .{ .name = name, .kind = .timestamp, .options = opts };
    }
};

const Op = union(enum) {
    create_table: struct { name: []const u8, columns: []const Column },
    add_column: struct { table: []const u8, column: Column },
    drop_column: struct { table: []const u8, column: []const u8 },
    drop_table: struct { name: []const u8, if_exists: bool },
    create_index: struct { name: []const u8, table: []const u8, columns: []const []const u8, unique: bool },
    drop_index: struct { name: []const u8, table: []const u8 },
    add_search_column: struct { table: []const u8, column: []const u8, config: search.Config, fields: []const SearchField },
};

pub const Schema = struct {
    gpa: std.mem.Allocator,
    ops: std.ArrayList(Op) = .empty,

    pub fn init(gpa: std.mem.Allocator) Schema {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Schema) void {
        for (s.ops.items) |op| switch (op) {
            .create_table => |ct| s.gpa.free(ct.columns),
            .create_index => |ci| s.gpa.free(ci.columns),
            .add_search_column => |sc| s.gpa.free(sc.fields),
            else => {},
        };
        s.ops.deinit(s.gpa);
        s.* = undefined;
    }

    pub fn createTable(s: *Schema, name: []const u8, columns: []const Column) !void {
        const copy = try s.gpa.dupe(Column, columns);
        errdefer s.gpa.free(copy);
        try s.ops.append(s.gpa, .{ .create_table = .{ .name = name, .columns = copy } });
    }

    pub fn addColumn(s: *Schema, table: []const u8, column: Column) !void {
        try s.ops.append(s.gpa, .{ .add_column = .{ .table = table, .column = column } });
    }

    pub fn dropColumn(s: *Schema, table: []const u8, column: []const u8) !void {
        try s.ops.append(s.gpa, .{ .drop_column = .{ .table = table, .column = column } });
    }

    pub fn dropTable(s: *Schema, name: []const u8) !void {
        try s.ops.append(s.gpa, .{ .drop_table = .{ .name = name, .if_exists = false } });
    }

    pub fn dropTableIfExists(s: *Schema, name: []const u8) !void {
        try s.ops.append(s.gpa, .{ .drop_table = .{ .name = name, .if_exists = true } });
    }

    pub fn createIndex(s: *Schema, name: []const u8, table: []const u8, columns: []const []const u8, unique: bool) !void {
        const copy = try s.gpa.dupe([]const u8, columns);
        errdefer s.gpa.free(copy);
        try s.ops.append(s.gpa, .{ .create_index = .{ .name = name, .table = table, .columns = copy, .unique = unique } });
    }

    pub fn dropIndex(s: *Schema, name: []const u8, table: []const u8) !void {
        try s.ops.append(s.gpa, .{ .drop_index = .{ .name = name, .table = table } });
    }

    /// Other dialects return `error.Unsupported` from `compile`. `options.fields` is copied; field
    /// names are borrowed until `deinit`.
    pub fn addSearchColumn(s: *Schema, table: []const u8, column: []const u8, options: SearchColumnOptions) !void {
        if (options.fields.len == 0) return error.InvalidSearchColumn;
        for (options.fields) |field| if (field.name.len == 0) return error.InvalidSearchColumn;
        const fields = try s.gpa.dupe(SearchField, options.fields);
        errdefer s.gpa.free(fields);
        try s.ops.append(s.gpa, .{ .add_search_column = .{
            .table = table,
            .column = column,
            .config = options.config,
            .fields = fields,
        } });
    }

    pub fn compile(s: *const Schema, dialect: Dialect, w: *std.Io.Writer) (std.Io.Writer.Error || error{Unsupported})!void {
        for (s.ops.items) |op| switch (op) {
            .add_search_column => if (dialect != .postgres) return error.Unsupported,
            else => {},
        };
        for (s.ops.items) |op| {
            switch (op) {
                .create_table => |ct| {
                    try w.writeAll("CREATE TABLE ");
                    try dialect.quoteIdent(w, ct.name);
                    try w.writeAll(" (");
                    for (ct.columns, 0..) |col, i| {
                        if (i > 0) try w.writeAll(", ");
                        try writeColumn(dialect, w, col, false);
                    }
                    for (ct.columns) |col| {
                        if (col.options.references) |fk| {
                            try w.writeAll(", FOREIGN KEY (");
                            try dialect.quoteIdent(w, col.name);
                            try w.writeAll(") REFERENCES ");
                            try dialect.quoteIdent(w, fk.table);
                            try w.writeByte('(');
                            try dialect.quoteIdent(w, fk.column);
                            try w.writeByte(')');
                            try writeOnDelete(w, fk.on_delete);
                        }
                    }
                    try w.writeAll(");\n");
                },
                .add_column => |ac| {
                    try w.writeAll("ALTER TABLE ");
                    try dialect.quoteIdent(w, ac.table);
                    try w.writeAll(" ADD COLUMN ");
                    try writeColumn(dialect, w, ac.column, true);
                    try w.writeAll(";\n");
                },
                .drop_column => |dc| {
                    try w.writeAll("ALTER TABLE ");
                    try dialect.quoteIdent(w, dc.table);
                    try w.writeAll(" DROP COLUMN ");
                    try dialect.quoteIdent(w, dc.column);
                    try w.writeAll(";\n");
                },
                .drop_table => |dt| {
                    try w.writeAll(if (dt.if_exists) "DROP TABLE IF EXISTS " else "DROP TABLE ");
                    try dialect.quoteIdent(w, dt.name);
                    try w.writeAll(";\n");
                },
                .create_index => |ci| {
                    try w.writeAll(if (ci.unique) "CREATE UNIQUE INDEX " else "CREATE INDEX ");
                    try dialect.quoteIdent(w, ci.name);
                    try w.writeAll(" ON ");
                    try dialect.quoteIdent(w, ci.table);
                    try w.writeAll(" (");
                    for (ci.columns, 0..) |c, i| {
                        if (i > 0) try w.writeAll(", ");
                        try dialect.quoteIdent(w, c);
                    }
                    try w.writeAll(");\n");
                },
                .drop_index => |di| {
                    try w.writeAll("DROP INDEX ");
                    try dialect.quoteIdent(w, di.name);
                    if (dialect == .mysql) {
                        try w.writeAll(" ON ");
                        try dialect.quoteIdent(w, di.table);
                    }
                    try w.writeAll(";\n");
                },
                .add_search_column => |sc| {
                    try w.writeAll("ALTER TABLE ");
                    try dialect.quoteIdent(w, sc.table);
                    try w.writeAll(" ADD COLUMN ");
                    try dialect.quoteIdent(w, sc.column);
                    try w.writeAll(" tsvector GENERATED ALWAYS AS (");
                    for (sc.fields, 0..) |field, i| {
                        if (i > 0) try w.writeAll(" || ");
                        try w.writeAll("setweight(to_tsvector('");
                        try w.writeAll(sc.config.name());
                        try w.writeAll("', coalesce(");
                        try dialect.quoteIdent(w, field.name);
                        try w.writeAll(", '')), '");
                        try w.writeByte(field.weight.label());
                        try w.writeAll("')");
                    }
                    try w.writeAll(") STORED;\n");
                    try w.writeAll("CREATE INDEX ");
                    try writeSearchIndexName(w, sc.table, sc.column);
                    try w.writeAll(" ON ");
                    try dialect.quoteIdent(w, sc.table);
                    try w.writeAll(" USING GIN (");
                    try dialect.quoteIdent(w, sc.column);
                    try w.writeAll(");\n");
                },
            }
        }
    }

    pub fn hash(s: *const Schema, hasher: *Sha256) void {
        var writer_buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&writer_buf);
        for (s.ops.items) |op| {
            hasher.update(@tagName(op));
            hasher.update("\x00");
            switch (op) {
                .create_table => |ct| {
                    hasher.update(ct.name);
                    hasher.update("\x00");
                    for (ct.columns) |col| hashColumn(hasher, &w, col);
                },
                .add_column => |ac| {
                    hasher.update(ac.table);
                    hasher.update("\x00");
                    hashColumn(hasher, &w, ac.column);
                },
                .drop_column => |dc| {
                    hasher.update(dc.table);
                    hasher.update("\x00");
                    hasher.update(dc.column);
                    hasher.update("\x00");
                },
                .drop_table => |dt| {
                    hasher.update(dt.name);
                    hasher.update(if (dt.if_exists) "\x01" else "\x00");
                },
                .create_index => |ci| {
                    hasher.update(ci.name);
                    hasher.update("\x00");
                    hasher.update(ci.table);
                    hasher.update(if (ci.unique) "\x01" else "\x00");
                    for (ci.columns) |c| {
                        hasher.update(c);
                        hasher.update("\x00");
                    }
                },
                .drop_index => |di| {
                    hasher.update(di.name);
                    hasher.update("\x00");
                    hasher.update(di.table);
                    hasher.update("\x00");
                },
                .add_search_column => |sc| {
                    hasher.update(sc.table);
                    hasher.update("\x00");
                    hasher.update(sc.column);
                    hasher.update("\x00");
                    hasher.update(sc.config.name());
                    hasher.update("\x00");
                    for (sc.fields) |field| {
                        hasher.update(field.name);
                        hasher.update("\x00");
                        hasher.update(&.{field.weight.label()});
                        hasher.update("\x00");
                    }
                },
            }
        }
    }
};

fn writeSearchIndexName(w: *std.Io.Writer, table: []const u8, column: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (table) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('_');
    for (column) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeAll("_gin\"");
}

fn hashColumn(hasher: *Sha256, w: *std.Io.Writer, col: Column) void {
    hasher.update(col.name);
    hasher.update("\x00");
    hasher.update(@tagName(col.kind));
    if (col.kind == .string) {
        w.end = 0;
        w.print(":{d}", .{col.kind.string}) catch unreachable;
        hasher.update(w.buffered());
    }
    hasher.update(&.{
        @intFromBool(col.options.nullable),
        @intFromBool(col.options.unique),
        @intFromBool(col.options.primary_key),
    });
    if (col.options.default) |def| switch (def) {
        .int => |v| {
            w.end = 0;
            w.print("di:{d}", .{v}) catch unreachable;
            hasher.update(w.buffered());
        },
        .bool => |v| hasher.update(if (v) "db:1" else "db:0"),
        .text => |v| {
            hasher.update("dt:");
            hasher.update(v);
        },
    };
    if (col.options.references) |fk| {
        hasher.update("fk:");
        hasher.update(fk.table);
        hasher.update(".");
        hasher.update(fk.column);
        hasher.update(@tagName(fk.on_delete));
    }
    hasher.update("\x00");
}

fn writeOnDelete(w: *std.Io.Writer, on_delete: OnDelete) std.Io.Writer.Error!void {
    switch (on_delete) {
        .no_action => {},
        .restrict => try w.writeAll(" ON DELETE RESTRICT"),
        .cascade => try w.writeAll(" ON DELETE CASCADE"),
        .set_null => try w.writeAll(" ON DELETE SET NULL"),
    }
}

fn writeColumn(dialect: Dialect, w: *std.Io.Writer, col: Column, inline_fk: bool) std.Io.Writer.Error!void {
    try dialect.quoteIdent(w, col.name);
    try w.writeByte(' ');
    switch (col.kind) {
        .id => {
            try w.writeAll(switch (dialect) {
                .sqlite => "INTEGER PRIMARY KEY AUTOINCREMENT",
                .postgres => "BIGSERIAL PRIMARY KEY",
                .mysql => "BIGINT AUTO_INCREMENT PRIMARY KEY",
            });
            return;
        },
        .int => try w.writeAll("INTEGER"),
        .big_int, .timestamp => try w.writeAll(if (dialect == .sqlite) "INTEGER" else "BIGINT"),
        .string => |max_len| if (dialect == .sqlite)
            try w.writeAll("TEXT")
        else
            try w.print("VARCHAR({d})", .{max_len}),
        .text => try w.writeAll("TEXT"),
        .boolean => try w.writeAll(switch (dialect) {
            .sqlite => "INTEGER",
            .postgres => "BOOLEAN",
            .mysql => "TINYINT(1)",
        }),
        .float => try w.writeAll(switch (dialect) {
            .sqlite => "REAL",
            .postgres => "DOUBLE PRECISION",
            .mysql => "DOUBLE",
        }),
        .blob => try w.writeAll(if (dialect == .postgres) "BYTEA" else "BLOB"),
    }
    if (!col.options.nullable) try w.writeAll(" NOT NULL");
    if (col.options.primary_key) try w.writeAll(" PRIMARY KEY");
    if (col.options.unique) try w.writeAll(" UNIQUE");
    if (col.options.default) |def| {
        try w.writeAll(" DEFAULT ");
        switch (def) {
            .int => |v| try w.print("{d}", .{v}),
            .bool => |v| try w.writeAll(switch (dialect) {
                .postgres => if (v) "TRUE" else "FALSE",
                .sqlite, .mysql => if (v) "1" else "0",
            }),
            .text => |txt| {
                try w.writeByte('\'');
                for (txt) |c| {
                    if (c == '\'') try w.writeByte('\'');
                    try w.writeByte(c);
                }
                try w.writeByte('\'');
            },
        }
    }
    if (inline_fk) if (col.options.references) |fk| {
        try w.writeAll(" REFERENCES ");
        try dialect.quoteIdent(w, fk.table);
        try w.writeByte('(');
        try dialect.quoteIdent(w, fk.column);
        try w.writeByte(')');
        try writeOnDelete(w, fk.on_delete);
    };
}
