const std = @import("std");
const Bytes = []const u8;

/// Borrows `value` while formatting.
pub fn redacted(value: anytype) Redacted(@TypeOf(value)) {
    return .{ .value = value };
}

pub fn Redacted(comptime T: type) type {
    return struct {
        value: T,
        pub fn format(self: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            var jw: std.json.Stringify = .{ .writer = w };
            try emit(&jw, self.value);
        }
    };
}

const hints = [_]Bytes{ "password", "passwd", "secret", "token", "key", "credential", "auth", "private", "cookie", "signature", "dsn" };

fn secret(comptime name: Bytes) bool {
    @setEvalBranchQuota(100 * hints.len * (name.len + 1));
    inline for (hints) |hint| if (comptime std.ascii.findIgnoreCase(name, hint) != null) return true;
    return false;
}

fn shown(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"fn", .@"opaque", .type, .void, .noreturn => false,
        .optional => |o| shown(o.child),
        .pointer => |p| shown(p.child),
        else => true,
    };
}

fn emit(jw: *std.json.Stringify, value: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            try jw.beginObject();
            inline for (info.field_names, info.field_types) |name, F| if (comptime shown(F)) {
                try jw.objectField(name);
                if (comptime secret(name)) try hide(jw, @field(value, name)) else try emit(jw, @field(value, name));
            };
            try jw.endObject();
        },
        .optional => if (value) |v| try emit(jw, v) else try jw.write(null),
        .@"union" => try jw.write(@tagName(value)),
        .array => |a| if (a.child == u8) try text(jw, &value) else {
            try jw.beginArray();
            for (value) |item| try emit(jw, item);
            try jw.endArray();
        },
        .pointer => |p| switch (p.size) {
            .slice => if (p.child == u8) try text(jw, value) else {
                try jw.beginArray();
                for (value) |item| try emit(jw, item);
                try jw.endArray();
            },
            .one => try emit(jw, value.*),
            else => try jw.write(null),
        },
        else => try jw.write(value),
    }
}

fn hide(jw: *std.json.Stringify, value: anytype) std.Io.Writer.Error!void {
    if (@typeInfo(@TypeOf(value)) == .optional and value == null) return jw.write(null);
    try jw.write("[redacted]");
}

fn text(jw: *std.json.Stringify, s: Bytes) std.Io.Writer.Error!void {
    const scheme = std.mem.indexOf(u8, s, "://") orelse return jw.write(s);
    const start = scheme + 3;
    const end = std.mem.indexOfAnyPos(u8, s, start, "/?#") orelse s.len;
    const at = std.mem.lastIndexOfScalar(u8, s[start..end], '@') orelse return jw.write(s);
    const colon = std.mem.indexOfScalar(u8, s[start..][0..at], ':') orelse return jw.write(s);
    try jw.beginWriteRaw();
    defer jw.endWriteRaw();
    try jw.writer.writeByte('"');
    try std.json.Stringify.encodeJsonStringChars(s[0 .. start + colon + 1], .{}, jw.writer);
    try jw.writer.writeAll("[redacted]");
    try std.json.Stringify.encodeJsonStringChars(s[start + at ..], .{}, jw.writer);
    try jw.writer.writeByte('"');
}
