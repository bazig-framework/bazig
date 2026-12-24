const std = @import("std");

pub const Dialect = enum {
    sqlite,
    postgres,
    mysql,

    /// Never pass untrusted SQL syntax here.
    pub fn quoteIdent(dialect: Dialect, writer: *std.Io.Writer, ident: []const u8) std.Io.Writer.Error!void {
        const q: u8 = switch (dialect) {
            .sqlite, .postgres => '"',
            .mysql => '`',
        };
        try writer.writeByte(q);
        for (ident) |c| {
            if (c == q) try writer.writeByte(q);
            try writer.writeByte(c);
        }
        try writer.writeByte(q);
    }

    pub fn placeholder(dialect: Dialect, writer: *std.Io.Writer, index_one_based: usize) std.Io.Writer.Error!void {
        switch (dialect) {
            .postgres => try writer.print("${d}", .{index_one_based}),
            .sqlite, .mysql => try writer.writeByte('?'),
        }
    }

    pub fn supportsReturning(dialect: Dialect) bool {
        return switch (dialect) {
            .sqlite, .postgres => true,
            .mysql => false,
        };
    }

    pub fn transactionalDdl(dialect: Dialect) bool {
        return switch (dialect) {
            .sqlite, .postgres => true,
            .mysql => false,
        };
    }
};
