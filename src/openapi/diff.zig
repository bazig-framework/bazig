const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Error = Writer.Error || error{ OutOfMemory, InvalidDocument };

const methods = [_][]const u8{ "get", "put", "post", "delete", "options", "head", "patch", "trace" };

const Direction = enum { request, response };

/// `arena` holds both parsed documents and the messages; free it afterwards.
pub fn diff(arena: Allocator, old_text: []const u8, new_text: []const u8, out: *Writer) Error!usize {
    var d: Diff = .{ .arena = arena, .out = out, .old = try parse(arena, old_text), .new = try parse(arena, new_text) };
    const old_paths = get(d.old, "paths") orelse return error.InvalidDocument;
    const new_paths = get(d.new, "paths") orelse return error.InvalidDocument;
    if (old_paths != .object or new_paths != .object) return error.InvalidDocument;
    var paths = old_paths.object.iterator();
    while (paths.next()) |path| {
        if (path.value_ptr.* != .object) continue;
        var ops = path.value_ptr.object.iterator();
        while (ops.next()) |op| {
            const name = op.key_ptr.*;
            if (!isMethod(name)) continue;
            const where = try std.fmt.allocPrint(arena, "{s} {s}", .{ try std.ascii.allocUpperString(arena, name), path.key_ptr.* });
            const fresh = if (get(new_paths, path.key_ptr.*)) |item| get(item, name) else null;
            if (fresh) |new_op| try d.operation(where, op.value_ptr.*, new_op) else try d.report("removed endpoint {s}", .{where});
        }
    }
    return d.count;
}

fn parse(arena: Allocator, json: []const u8) error{ OutOfMemory, InvalidDocument }!Value {
    const value = std.json.parseFromSliceLeaky(Value, arena, json, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return error.InvalidDocument;
    };
    if (value != .object) return error.InvalidDocument;
    return value;
}

fn isMethod(name: []const u8) bool {
    for (methods) |m| if (std.mem.eql(u8, m, name)) return true;
    return false;
}

fn get(v: Value, key: []const u8) ?Value {
    return if (v == .object) v.object.get(key) else null;
}

fn text(v: ?Value, key: []const u8) []const u8 {
    const item = get(v orelse return "", key) orelse return "";
    return if (item == .string) item.string else "";
}

fn flag(v: Value, key: []const u8) bool {
    const item = get(v, key) orelse return false;
    return item == .bool and item.bool;
}

fn items(v: Value, key: []const u8) []const Value {
    const item = get(v, key) orelse return &.{};
    return if (item == .array) item.array.items else &.{};
}

fn contains(list: []const Value, name: []const u8) bool {
    for (list) |item| if (item == .string and std.mem.eql(u8, item.string, name)) return true;
    return false;
}

const Diff = struct {
    arena: Allocator,
    out: *Writer,
    old: Value,
    new: Value,
    count: usize = 0,
    seen: std.ArrayList([]const u8) = .empty,

    fn report(d: *Diff, comptime fmt: []const u8, args: anytype) Error!void {
        d.count += 1;
        try d.out.print("- " ++ fmt ++ "\n", args);
    }

    fn operation(d: *Diff, where: []const u8, old: Value, new: Value) Error!void {
        const old_params = items(old, "parameters");
        for (items(new, "parameters")) |p| {
            const in = text(p, "in");
            const name = text(p, "name");
            const previous = for (old_params) |o| {
                if (std.mem.eql(u8, text(o, "in"), in) and std.mem.eql(u8, text(o, "name"), name)) break o;
            } else null;
            const at = try std.fmt.allocPrint(d.arena, "{s} parameter `{s}`", .{ in, name });
            if (previous) |o| {
                if (flag(p, "required") and !flag(o, "required")) try d.report("{s}: {s} is now required", .{ where, at });
                if (get(o, "schema")) |a| if (get(p, "schema")) |b| try d.schema(where, at, "", a, b, .request);
            } else if (flag(p, "required")) try d.report("{s}: new required {s}", .{ where, at });
        }

        if (get(new, "requestBody")) |body| {
            if (get(old, "requestBody")) |previous| {
                try d.content(where, "request body", get(previous, "content"), get(body, "content"), .request);
            } else if (flag(body, "required")) try d.report("{s}: new required request body", .{where});
        }

        const old_responses = get(old, "responses") orelse return;
        const new_responses = get(new, "responses") orelse return;
        if (old_responses != .object) return;
        var it = old_responses.object.iterator();
        while (it.next()) |entry| {
            const fresh = get(new_responses, entry.key_ptr.*) orelse continue;
            const at = try std.fmt.allocPrint(d.arena, "{s} response", .{entry.key_ptr.*});
            try d.content(where, at, get(entry.value_ptr.*, "content"), get(fresh, "content"), .response);
        }
    }

    fn content(d: *Diff, where: []const u8, at: []const u8, old: ?Value, new: ?Value, dir: Direction) Error!void {
        const before = old orelse return;
        if (before != .object) return;
        var it = before.object.iterator();
        while (it.next()) |entry| {
            const media = entry.key_ptr.*;
            const after = (if (new) |n| get(n, media) else null) orelse {
                try d.report("{s}: {s} is no longer {s}", .{ where, at, media });
                continue;
            };
            if (get(entry.value_ptr.*, "schema")) |a| if (get(after, "schema")) |b| try d.schema(where, at, "", a, b, dir);
        }
    }

    fn label(d: *Diff, at: []const u8, path: []const u8) Error![]const u8 {
        if (path.len == 0) return at;
        return std.fmt.allocPrint(d.arena, "{s} field `{s}`", .{ at, path });
    }

    fn join(d: *Diff, path: []const u8, name: []const u8) Error![]const u8 {
        return if (path.len == 0) name else std.fmt.allocPrint(d.arena, "{s}.{s}", .{ path, name });
    }

    fn schema(d: *Diff, where: []const u8, at: []const u8, path: []const u8, old_raw: Value, new_raw: Value, dir: Direction) Error!void {
        const here = try d.label(at, path);
        const old_nullable, const old_ref = nullable(old_raw);
        const new_nullable, const new_ref = nullable(new_raw);
        switch (dir) {
            .request => if (old_nullable and !new_nullable) try d.report("{s}: {s} no longer accepts null", .{ where, here }),
            .response => if (new_nullable and !old_nullable) try d.report("{s}: {s} may now be null", .{ where, here }),
        }
        const a_ref = text(old_ref, "$ref");
        const b_ref = text(new_ref, "$ref");
        if (a_ref.len != 0 and b_ref.len != 0) {
            const key = try std.fmt.allocPrint(d.arena, "{t}\x00{s}\x00{s}\x00{s}", .{ dir, at, a_ref, b_ref });
            for (d.seen.items) |k| if (std.mem.eql(u8, k, key)) return;
            try d.seen.append(d.arena, key);
        }
        const old = resolve(d.old, old_ref);
        const new = resolve(d.new, new_ref);

        const a_type = typeName(old);
        const b_type = typeName(new);
        if (a_type.len != 0 and b_type.len != 0 and !std.mem.eql(u8, a_type, b_type)) {
            return d.report("{s}: {s} changed from {s} to {s}", .{ where, here, a_type, b_type });
        }

        const a_enum = items(old, "enum");
        const b_enum = items(new, "enum");
        if (a_enum.len != 0 and b_enum.len != 0) switch (dir) {
            .request => for (a_enum) |v| if (v == .string and !contains(b_enum, v.string))
                try d.report("{s}: {s} no longer accepts `{s}`", .{ where, here, v.string }),
            .response => for (b_enum) |v| if (v == .string and !contains(a_enum, v.string))
                try d.report("{s}: {s} may now be `{s}`", .{ where, here, v.string }),
        };

        if (get(old, "properties")) |a| if (get(new, "properties")) |b| if (a == .object and b == .object) {
            try d.properties(where, at, path, old, new, a, b, dir);
        };

        if (get(old, "items")) |a| if (get(new, "items")) |b| if (a == .object and b == .object) {
            try d.schema(where, at, try std.fmt.allocPrint(d.arena, "{s}[]", .{path}), a, b, dir);
        };
        const a_tuple = items(old, "prefixItems");
        const b_tuple = items(new, "prefixItems");
        if (a_tuple.len != b_tuple.len) {
            try d.report("{s}: {s} changed from {d} to {d} items", .{ where, here, a_tuple.len, b_tuple.len });
        } else for (a_tuple, b_tuple, 0..) |a, b, i| {
            try d.schema(where, at, try std.fmt.allocPrint(d.arena, "{s}[{d}]", .{ path, i }), a, b, dir);
        }

        try d.variants(where, at, path, items(old, "oneOf"), items(new, "oneOf"), dir);
    }

    fn properties(d: *Diff, where: []const u8, at: []const u8, path: []const u8, old: Value, new: Value, a: Value, b: Value, dir: Direction) Error!void {
        const a_required = items(old, "required");
        const b_required = items(new, "required");
        var it = a.object.iterator();
        while (it.next()) |entry| {
            const field = try d.join(path, entry.key_ptr.*);
            if (b.object.get(entry.key_ptr.*)) |after| {
                try d.schema(where, at, field, entry.value_ptr.*, after, dir);
            } else switch (dir) {
                .request => try d.report("{s}: {s} was removed", .{ where, try d.label(at, field) }),
                .response => try d.report("{s}: removed {s}", .{ where, try d.label(at, field) }),
            }
        }
        if (dir == .request) {
            var fresh = b.object.iterator();
            while (fresh.next()) |entry| {
                const name = entry.key_ptr.*;
                if (contains(b_required, name) and !(a.object.contains(name) and contains(a_required, name)))
                    try d.report("{s}: {s} is newly required", .{ where, try d.label(at, try d.join(path, name)) });
            }
        }
    }

    fn variants(d: *Diff, where: []const u8, at: []const u8, path: []const u8, a: []const Value, b: []const Value, dir: Direction) Error!void {
        const here = try d.label(at, path);
        for (a) |old| {
            const name = variant(old) orelse continue;
            const fresh = for (b) |new| {
                if (std.mem.eql(u8, variant(new) orelse "", name)) break new;
            } else null;
            if (fresh) |new| {
                try d.schema(where, at, try d.join(path, name), get(get(old, "properties").?, name).?, get(get(new, "properties").?, name).?, dir);
            } else if (dir == .request) try d.report("{s}: {s} no longer accepts variant `{s}`", .{ where, here, name });
        }
        if (dir == .response) for (b) |new| {
            const name = variant(new) orelse continue;
            for (a) |old| {
                if (std.mem.eql(u8, variant(old) orelse "", name)) break;
            } else try d.report("{s}: {s} may now be variant `{s}`", .{ where, here, name });
        };
    }
};

fn variant(v: Value) ?[]const u8 {
    const props = get(v, "properties") orelse return null;
    if (props != .object or props.object.count() != 1) return null;
    return props.object.keys()[0];
}

fn nullable(v: Value) struct { bool, Value } {
    const any = items(v, "anyOf");
    if (any.len == 2) for (any, 0..) |item, i| {
        if (std.mem.eql(u8, text(item, "type"), "null")) return .{ true, any[1 - i] };
    };
    const t = get(v, "type") orelse return .{ false, v };
    return .{ t == .array and contains(t.array.items, "null"), v };
}

fn typeName(v: Value) []const u8 {
    const t = get(v, "type") orelse return if (get(v, "oneOf") != null) "union" else "";
    if (t == .string) return t.string;
    if (t == .array) for (t.array.items) |item| if (item == .string and !std.mem.eql(u8, item.string, "null")) return item.string;
    return "";
}

fn resolve(doc: Value, v: Value) Value {
    var current = v;
    for (0..16) |_| {
        const target = text(current, "$ref");
        const prefix = "#/components/schemas/";
        if (!std.mem.startsWith(u8, target, prefix)) return current;
        const schemas = get(get(doc, "components") orelse return current, "schemas") orelse return current;
        current = get(schemas, target[prefix.len..]) orelse return current;
    }
    return current;
}
