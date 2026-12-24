const std = @import("std");
const Context = @import("context.zig");

/// Slices are static or borrowed from the request.
pub const Problem = struct { field: []const u8, code: []const u8 };

pub fn read(ctx: *Context, comptime T: type) !?T {
    switch (try parse(ctx, T)) {
        .valid => |value| return value,
        .invalid => |problem| {
            ctx.status = .unprocessable_entity;
            try ctx.json(problem);
            return null;
        },
        .replied => return null,
    }
}

pub fn Parsed(comptime T: type) type {
    return union(enum) { valid: T, invalid: Problem, replied };
}

pub fn parse(ctx: *Context, comptime T: type) !Parsed(T) {
    switch (try body(ctx, T)) {
        .valid => |value| return .{ .valid = value },
        .invalid => |problem| return .{ .invalid = problem },
        .unsupported => {
            ctx.status = .unsupported_media_type;
            try ctx.json(.{ .code = "expected_json" });
        },
        .malformed => {
            ctx.status = .bad_request;
            try ctx.json(.{ .code = "invalid_json" });
        },
    }
    return .replied;
}

pub fn Body(comptime T: type) type {
    return union(enum) { valid: T, invalid: Problem, unsupported, malformed };
}

/// Decode a JSON body into request storage without replying.
pub fn body(ctx: *Context, comptime T: type) error{OutOfMemory}!Body(T) {
    var media = std.mem.splitScalar(u8, ctx.header("content-type") orelse "", ';');
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, media.first(), " \t"), "application/json")) return .unsupported;
    const gpa = ctx.allocator();
    const tree = std.json.parseFromSliceLeaky(std.json.Value, gpa, ctx.body, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .malformed;
    };
    var value: T = undefined;
    if (try decode(T, gpa, tree, "", &value)) |problem| return .{ .invalid = problem };
    return .{ .valid = value };
}

fn decode(comptime T: type, gpa: std.mem.Allocator, obj: std.json.Value, comptime path: []const u8, result: *T) error{OutOfMemory}!?Problem {
    if (obj != .object) return .{ .field = path, .code = "type" };
    const info = @typeInfo(T).@"struct";
    var known: usize = 0;
    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        const field_path = if (path.len == 0) name else path ++ "." ++ name;
        const rule = ruleFor(T, name);
        const dest = &@field(result, name);
        if (obj.object.get(name)) |item| {
            known += 1;
            if (isRequired(rule) and item == .null) return .{ .field = field_path, .code = "required" };
            if (@typeInfo(F) == .@"struct") {
                if (try decode(F, gpa, item, field_path, dest)) |failure| return failure;
            } else {
                dest.* = std.json.parseFromValueLeaky(F, gpa, item, .{}) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return .{ .field = field_path, .code = "type" };
                };
            }
        } else if (!isRequired(rule) and attrs.defaultValue(F) != null) {
            dest.* = attrs.defaultValue(F).?;
        } else return .{ .field = field_path, .code = "required" };
        if (check(dest.*, rule)) |code| return .{ .field = field_path, .code = code };
    }
    if (known != obj.object.count()) return .{ .field = path, .code = "unknown_field" };
    return null;
}

pub fn ruleFor(comptime T: type, comptime name: []const u8) RuleType(T, name) {
    const rules = if (@hasDecl(T, "rules")) T.rules else .{};
    inline for (@typeInfo(@TypeOf(rules)).@"struct".field_names) |key| {
        if (!@hasField(T, key)) @compileError("unknown validation field: " ++ key);
    }
    return if (@hasField(@TypeOf(rules), name)) @field(rules, name) else .{};
}

fn RuleType(comptime T: type, comptime name: []const u8) type {
    if (@hasDecl(T, "rules") and @hasField(@TypeOf(T.rules), name)) return @TypeOf(@field(T.rules, name));
    return @TypeOf(.{});
}

pub fn isRequired(comptime rule: anytype) bool {
    return @hasField(@TypeOf(rule), "required") and rule.required;
}

pub fn check(value: anytype, comptime rule: anytype) ?[]const u8 {
    const R = @TypeOf(rule);
    inline for (@typeInfo(R).@"struct".field_names) |name| {
        if (!@hasField(struct { required: bool, min: bool, max: bool, custom: bool }, name))
            @compileError("unknown validation rule: " ++ name);
    }
    if (isRequired(rule)) {
        if (@TypeOf(value) == []const u8 and std.mem.trim(u8, value, " \t\r\n").len == 0) return "required";
    }
    if (@hasField(R, "min") or @hasField(R, "max")) {
        const size = if (@TypeOf(value) == []const u8) value.len else value;
        if (@hasField(R, "min") and size < rule.min) return "min";
        if (@hasField(R, "max") and size > rule.max) return "max";
    }
    if (@hasField(R, "custom")) return rule.custom(value);
    return null;
}

pub const Limits = struct {
    min: ?i64 = null,
    max: ?i64 = null,
    string: bool = false,

    pub fn jsonStringify(l: Limits, w: anytype) !void {
        try w.beginObject();
        if (l.min) |v| {
            try w.objectField("min");
            try w.write(v);
        }
        if (l.max) |v| {
            try w.objectField("max");
            try w.write(v);
        }
        try w.endObject();
    }
};

pub fn limits(comptime T: type, path: []const u8) Limits {
    if (@typeInfo(T) != .@"struct") return .{};
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (std.mem.eql(u8, path, name)) {
            const rule = ruleFor(T, name);
            const R = @TypeOf(rule);
            return .{
                .min = if (@hasField(R, "min")) @as(i64, rule.min) else null,
                .max = if (@hasField(R, "max")) @as(i64, rule.max) else null,
                .string = F == []const u8,
            };
        }
        if (@typeInfo(F) == .@"struct" and std.mem.startsWith(u8, path, name ++ ".")) return limits(F, path[name.len + 1 ..]);
    }
    return .{};
}
