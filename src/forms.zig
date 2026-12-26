//! URL-encoded browser forms and HTML escaping. Decoded data lives in request storage.
const std = @import("std");
const validation = @import("validation.zig");
const Problem = validation.Problem;

pub const max_fields = 64;

pub const Field = struct { key: []const u8, value: []const u8 };

/// Slices are valid until the request ends.
pub const Form = struct {
    fields: []const Field,

    pub fn get(form: Form, key: []const u8) ?[]const u8 {
        for (form.fields) |field| if (std.mem.eql(u8, field.key, key)) return field.value;
        return null;
    }

    pub const Values = struct {
        fields: []const Field,
        key: []const u8,
        index: usize = 0,

        pub fn next(it: *Values) ?[]const u8 {
            while (it.index < it.fields.len) {
                const field = it.fields[it.index];
                it.index += 1;
                if (std.mem.eql(u8, field.key, it.key)) return field.value;
            }
            return null;
        }
    };

    /// Iterate every value submitted under `key` in request order.
    pub fn all(form: Form, key: []const u8) Values {
        return .{ .fields = form.fields, .key = key };
    }

    /// Strings borrow from the form.
    pub fn decode(form: Form, comptime T: type) FormResult(T) {
        var value: T = undefined;
        inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types, @typeInfo(T).@"struct".field_attrs) |name, F, attrs| {
            const rule = validation.ruleFor(T, name);
            const raw = form.get(name);
            const empty = raw == null or std.mem.trim(u8, raw.?, " \t\r\n").len == 0;
            const default = attrs.defaultValue(F);
            const dest = &@field(value, name);
            switch (@typeInfo(F)) {
                .bool => dest.* = raw != null,
                .int => if (empty) {
                    dest.* = default orelse return .{ .invalid = .{ .field = name, .code = "required" } };
                } else {
                    const text = std.mem.trim(u8, raw.?, " \t\r\n");
                    dest.* = parseFastInt(F, text) orelse (std.fmt.parseInt(F, text, 10) catch
                        return .{ .invalid = .{ .field = name, .code = "type" } });
                },
                else => if (F == []const u8) {
                    dest.* = if (raw) |text| text else if (default) |fallback| fallback else "";
                } else @compileError("unsupported form field type: " ++ @typeName(F)),
            }
            if (validation.check(dest.*, rule)) |code| return .{ .invalid = .{ .field = name, .code = code } };
        }
        return .{ .valid = value };
    }
};

pub fn FormResult(comptime T: type) type {
    return union(enum) { valid: T, invalid: Problem };
}

inline fn parseFastInt(comptime F: type, s: []const u8) ?F {
    if (s.len == 0 or s.len > 18) return null;
    const info = @typeInfo(F).int;
    if (info.bits < 32 or info.bits > 64) return null;
    var i: usize = 0;
    var neg = false;
    if (info.signedness == .signed and s[0] == '-') {
        if (s.len == 1) return null;
        neg = true;
        i = 1;
    }
    var acc: u64 = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c < '0' or c > '9') return null;
        acc = acc * 10 + (c - '0');
    }
    if (info.signedness == .signed) {
        const max_pos: u64 = @intCast(std.math.maxInt(F));
        if (neg) {
            if (acc > max_pos + 1) return null;
            if (acc == max_pos + 1) return std.math.minInt(F);
            return -@as(F, @intCast(acc));
        }
        if (acc > max_pos) return null;
        return @intCast(acc);
    } else {
        if (acc > std.math.maxInt(F)) return null;
        return @intCast(acc);
    }
}

fn decodeComponent(gpa: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var clean = true;
    for (raw) |c| {
        if (c == 0) return error.InvalidForm;
        if (c == '+' or c == '%' or c >= 0x80) {
            clean = false;
            break;
        }
    }
    if (clean) return raw;
    const buf = try gpa.alloc(u8, raw.len);
    errdefer gpa.free(buf);
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        buf[n] = switch (raw[i]) {
            '+' => ' ',
            '%' => blk: {
                if (i + 2 >= raw.len) return error.InvalidForm;
                const byte = std.fmt.hexToBytes(buf[n..][0..1], raw[i + 1 .. i + 3]) catch return error.InvalidForm;
                i += 2;
                break :blk byte[0];
            },
            else => raw[i],
        };
        n += 1;
    }
    const text = buf[0..n];
    if (!std.unicode.utf8ValidateSlice(text) or std.mem.findScalar(u8, text, 0) != null) return error.InvalidForm;
    return text;
}

/// Decode a body into `gpa`, normally the request allocator. Skips empty `&` segments per the
/// URL standard; rejects more than `max_fields` fields (`error.TooManyFields`), empty keys,
/// malformed escapes, invalid UTF-8 and NUL bytes. Clean ASCII components may borrow `body` for
/// its lifetime.
pub fn parse(gpa: std.mem.Allocator, body: []const u8) !Form {
    if (body.len == 0) return .{ .fields = &.{} };
    var stack: [max_fields]Field = undefined;
    var count: usize = 0;
    var pairs = std.mem.splitScalar(u8, body, '&');
    while (pairs.next()) |item| {
        if (item.len == 0) continue;
        if (count == max_fields) return error.TooManyFields;
        var pair = std.mem.splitScalar(u8, item, '=');
        const key = try decodeComponent(gpa, pair.first());
        if (key.len == 0) return error.InvalidForm;
        stack[count] = .{ .key = key, .value = try decodeComponent(gpa, pair.rest()) };
        count += 1;
    }
    const fields = try gpa.alloc(Field, count);
    @memcpy(fields, stack[0..count]);
    return .{ .fields = fields };
}

/// Borrows the text until formatting completes.
pub const Escaped = struct {
    text: []const u8,

    pub fn format(escaped: Escaped, out: *std.Io.Writer) std.Io.Writer.Error!void {
        var start: usize = 0;
        for (escaped.text, 0..) |c, i| {
            const entity: []const u8 = switch (c) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&quot;",
                '\'' => "&#39;",
                else => continue,
            };
            try out.writeAll(escaped.text[start..i]);
            try out.writeAll(entity);
            start = i + 1;
        }
        try out.writeAll(escaped.text[start..]);
    }
};

pub fn escape(text: []const u8) Escaped {
    return .{ .text = text };
}
