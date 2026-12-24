const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
pub const tags = @import("tags.zig");
const plural = @import("plural.zig");

pub const max_file = 1 << 20;
pub const max_locales = 64;
pub const max_keys = 16384;
pub const max_key = 255;
pub const max_message = 4096;
pub const max_placeholders = 8;

pub const Form = struct { exact: ?u64 = null, category: plural.Category = .other, text: []const u8 };
pub const Message = union(enum) { text: []const u8, plural: []const Form };
pub const Locale = struct { tag: []const u8, messages: std.StringArrayHashMapUnmanaged(Message) = .empty };

/// Owns every slice in one arena until deinit.
pub const Catalogs = struct {
    arena: std.heap.ArenaAllocator,
    locales: []Locale = &.{},
    keys: []const []const u8 = &.{},
    placeholders: []const []const []const u8 = &.{},
    errors: usize = 0,
    missing: usize = 0,

    pub fn deinit(c: *Catalogs) void {
        c.arena.deinit();
        c.* = undefined;
    }
};

pub const Options = struct {
    default: []const u8,
    warn_missing: bool = false,
};

const Loader = struct {
    c: *Catalogs,
    a: std.mem.Allocator,
    report: *Writer,

    fn fail(l: Loader, comptime fmt: []const u8, args: anytype) Writer.Error!void {
        l.c.errors += 1;
        try l.report.print(fmt ++ "\n", args);
    }
};

/// The caller owns the result.
pub fn load(gpa: std.mem.Allocator, io: Io, root: Io.Dir, options: Options, report: *Writer) !Catalogs {
    var c: Catalogs = .{ .arena = .init(gpa) };
    errdefer c.arena.deinit();
    const l: Loader = .{ .c = &c, .a = c.arena.allocator(), .report = report };
    var locales: std.ArrayList(Locale) = .empty;
    var it = root.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name[0] == '.') continue;
        const tag = tags.canonical(entry.name);
        if (entry.kind != .directory or tag == null or !std.mem.eql(u8, tag.?.slice(), entry.name)) {
            try l.fail("{s}: error: expected a directory named by a canonical BCP 47 tag", .{entry.name});
            continue;
        }
        if (locales.items.len == max_locales) return error.TooManyLocales;
        try locales.append(l.a, .{ .tag = try l.a.dupe(u8, entry.name) });
    }
    std.mem.sort(Locale, locales.items, options.default, struct {
        fn less(default: []const u8, x: Locale, y: Locale) bool {
            if (std.mem.eql(u8, y.tag, default)) return false;
            return std.mem.eql(u8, x.tag, default) or std.mem.lessThan(u8, x.tag, y.tag);
        }
    }.less);
    c.locales = locales.items;
    if (c.locales.len == 0 or !std.mem.eql(u8, c.locales[0].tag, options.default)) {
        try l.fail("{s}: error: missing default locale directory", .{options.default});
        return c;
    }
    for (c.locales) |*locale| {
        var dir = try root.openDir(io, locale.tag, .{ .iterate = true });
        defer dir.close(io);
        var files = dir.iterate();
        while (try files.next(io)) |entry| {
            if (entry.name[0] == '.') continue;
            const domain = if (std.mem.endsWith(u8, entry.name, ".json")) entry.name[0 .. entry.name.len - 5] else "";
            if (entry.kind != .file or !segment(domain)) {
                try l.fail("{s}/{s}: error: expected <domain>.json with letters, digits, '-' or '_'", .{ locale.tag, entry.name });
                continue;
            }
            try loadFile(l, io, dir, locale, entry.name, domain);
        }
    }
    try checkLocales(l, options);
    return c;
}

fn segment(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    return true;
}

fn validKey(key: []const u8) bool {
    if (key.len > max_key) return false;
    var parts = std.mem.splitScalar(u8, key, '.');
    while (parts.next()) |part| if (!segment(part)) return false;
    return true;
}

fn loadFile(l: Loader, io: Io, dir: Io.Dir, locale: *Locale, name: []const u8, domain: []const u8) !void {
    const bytes = dir.readFileAlloc(io, name, l.a, .limited(max_file + 1)) catch |err| switch (err) {
        error.StreamTooLong => return l.fail("{s}/{s}: error: catalog exceeds 1 MiB", .{ locale.tag, name }),
        else => return err,
    };
    const root = std.json.parseFromSliceLeaky(std.json.Value, l.a, bytes, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return l.fail("{s}/{s}: error: invalid JSON ({t})", .{ locale.tag, name, err }),
    };
    if (root != .object) return l.fail("{s}/{s}: error: expected an object of messages", .{ locale.tag, name });
    var entries = root.object.iterator();
    while (entries.next()) |entry| {
        const key = try std.fmt.allocPrint(l.a, "{s}.{s}", .{ domain, entry.key_ptr.* });
        if (!validKey(key)) {
            try l.fail("{s}/{s}: error: {s}: invalid key", .{ locale.tag, name, entry.key_ptr.* });
            continue;
        }
        const message = parseMessage(l.a, entry.value_ptr.*) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                try l.fail("{s}/{s}: error: {s}: {s}", .{ locale.tag, name, key, describe(err) });
                continue;
            },
        };
        if (locale.messages.count() == max_keys) return error.TooManyKeys;
        try locale.messages.put(l.a, key, message);
    }
}

const MessageError = error{ OutOfMemory, InvalidMessage, InvalidPlural, InvalidPlaceholder, TooManyPlaceholders, MessageTooLong };

fn describe(err: MessageError) []const u8 {
    return switch (err) {
        error.InvalidMessage => "expected a string or an object of plural forms",
        error.InvalidPlural => "plural forms use zero, one, two, few, many, other or =N with string values and require other",
        error.InvalidPlaceholder => "placeholders use {name}; write {{ and }} for literal braces",
        error.TooManyPlaceholders => "a message may declare at most 8 placeholders",
        error.MessageTooLong => "a message may contain at most 4096 bytes",
        error.OutOfMemory => "out of memory",
    };
}

fn parseMessage(a: std.mem.Allocator, value: std.json.Value) MessageError!Message {
    switch (value) {
        .string => |text| {
            try check(text);
            return .{ .text = text };
        },
        .object => |object| {
            const forms = try a.alloc(Form, object.count());
            var other = false;
            var it = object.iterator();
            var i: usize = 0;
            while (it.next()) |entry| : (i += 1) {
                const name = entry.key_ptr.*;
                if (entry.value_ptr.* != .string) return error.InvalidPlural;
                const text = entry.value_ptr.string;
                try check(text);
                if (name.len > 1 and name[0] == '=') {
                    const n = std.fmt.parseUnsigned(u64, name[1..], 10) catch return error.InvalidPlural;
                    if (name.len > 2 and name[1] == '0') return error.InvalidPlural;
                    forms[i] = .{ .exact = n, .text = text };
                } else {
                    const category = std.meta.stringToEnum(plural.Category, name) orelse return error.InvalidPlural;
                    other = other or category == .other;
                    forms[i] = .{ .category = category, .text = text };
                }
            }
            if (!other) return error.InvalidPlural;
            std.mem.sort(Form, forms, {}, struct {
                fn less(_: void, x: Form, y: Form) bool {
                    if ((x.exact == null) != (y.exact == null)) return x.exact != null;
                    if (x.exact) |n| return n < y.exact.?;
                    return @backingInt(x.category) < @backingInt(y.category);
                }
            }.less);
            return .{ .plural = forms };
        },
        else => return error.InvalidMessage,
    }
}

fn check(text: []const u8) MessageError!void {
    if (text.len > max_message) return error.MessageTooLong;
    var names: [max_placeholders][]const u8 = undefined;
    _ = try placeholders(text, &names, 0);
}

pub fn placeholders(text: []const u8, names: *[max_placeholders][]const u8, len: usize) error{ InvalidPlaceholder, TooManyPlaceholders }!usize {
    var n = len;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '{' => {
            if (i + 1 < text.len and text[i + 1] == '{') {
                i += 1;
                continue;
            }
            const end = std.mem.findScalarPos(u8, text, i, '}') orelse return error.InvalidPlaceholder;
            const name = text[i + 1 .. end];
            if (name.len == 0 or name.len > 64 or std.ascii.isDigit(name[0])) return error.InvalidPlaceholder;
            for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return error.InvalidPlaceholder;
            i = end;
            const seen = for (names[0..n]) |s| {
                if (std.mem.eql(u8, s, name)) break true;
            } else false;
            if (!seen) {
                if (n == max_placeholders) return error.TooManyPlaceholders;
                names[n] = name;
                n += 1;
            }
        },
        '}' => {
            if (i + 1 >= text.len or text[i + 1] != '}') return error.InvalidPlaceholder;
            i += 1;
        },
        else => {},
    };
    return n;
}

fn declared(message: Message, names: *[max_placeholders][]const u8) !usize {
    var n: usize = 0;
    switch (message) {
        .text => |text| n = try placeholders(text, names, n),
        .plural => |forms| {
            names[0] = "count";
            n = 1;
            for (forms) |form| n = try placeholders(form.text, names, n);
        },
    }
    return n;
}

fn checkLocales(l: Loader, options: Options) !void {
    const c = l.c;
    const default = &c.locales[0].messages;
    const keys = try l.a.dupe([]const u8, default.keys());
    std.mem.sort([]const u8, keys, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    const declarations = try l.a.alloc([]const []const u8, keys.len);
    for (keys, declarations) |key, *out| {
        var names: [max_placeholders][]const u8 = undefined;
        const n = declared(default.get(key).?, &names) catch {
            try l.fail("{s}: error: {s}: plural messages may declare at most 7 placeholders besides count", .{ options.default, key });
            out.* = &.{};
            continue;
        };
        std.mem.sort([]const u8, names[0..n], {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        out.* = try l.a.dupe([]const u8, names[0..n]);
    }
    c.keys = keys;
    c.placeholders = declarations;
    for (c.locales[1..]) |locale| {
        var it = locale.messages.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const original = default.get(key) orelse {
                try l.fail("{s}: error: {s}: key is not defined by the default locale {s}", .{ locale.tag, key, options.default });
                continue;
            };
            if (std.meta.activeTag(original) != std.meta.activeTag(entry.value_ptr.*)) {
                try l.fail("{s}: error: {s}: must be a {t} message like the default locale", .{ locale.tag, key, std.meta.activeTag(original) });
                continue;
            }
            var names: [max_placeholders][]const u8 = undefined;
            const n = declared(entry.value_ptr.*, &names) catch {
                try l.fail("{s}: error: {s}: too many placeholders", .{ locale.tag, key });
                continue;
            };
            const allowed = declarations[std.sort.binarySearch([]const u8, keys, key, order).?];
            for (names[0..n]) |name| if (std.sort.binarySearch([]const u8, allowed, name, order) == null)
                try l.fail("{s}: error: {s}: placeholder {{{s}}} is not declared by the default locale {s}", .{ locale.tag, key, name, options.default });
        }
        for (keys) |key| if (!locale.messages.contains(key)) {
            c.missing += 1;
            if (options.warn_missing) try l.report.print("{s}: warning: {s}: missing translation, falls back\n", .{ locale.tag, key });
        };
    }
}

fn order(key: []const u8, item: []const u8) std.math.Order {
    return std.mem.order(u8, key, item);
}

pub fn emit(c: *const Catalogs, out: *Writer) Writer.Error!void {
    try out.writeAll("// Generated by bazig-langc. Do not edit.\nconst i18n = @import(\"bazig_i18n\");\n\npub const catalog: i18n.Catalog = .{\n    .locales = &.{");
    for (c.locales) |locale| try out.print(" \"{s}\",", .{locale.tag});
    try out.writeAll(" },\n    .keys = &.{\n");
    for (c.keys) |key| try out.print("        \"{s}\",\n", .{key});
    try out.writeAll("    },\n    .placeholders = &.{\n");
    for (c.placeholders) |names| {
        try out.writeAll("        &.{");
        for (names) |name| try out.print(" \"{s}\",", .{name});
        try out.writeAll(" },\n");
    }
    try out.writeAll("    },\n    .entries = &.{\n");
    for (c.locales) |locale| {
        try out.writeAll("        &.{\n");
        for (c.keys) |key| {
            const message = locale.messages.get(key) orelse {
                try out.writeAll("            .none,\n");
                continue;
            };
            switch (message) {
                .text => |text| try out.print("            .{{ .text = \"{f}\" }},\n", .{std.zig.fmtString(text)}),
                .plural => |forms| {
                    try out.writeAll("            .{ .plural = &.{");
                    for (forms) |form| {
                        if (form.exact) |n| try out.print(" .{{ .exact = {d},", .{n}) else try out.print(" .{{ .category = .{t},", .{form.category});
                        try out.print(" .text = \"{f}\" }},", .{std.zig.fmtString(form.text)});
                    }
                    try out.writeAll(" } },\n");
                },
            }
        }
        try out.writeAll("        },\n");
    }
    try out.writeAll("    },\n};\n");
}

fn inDomain(key: []const u8, domain: []const u8) bool {
    return key.len > domain.len and key[domain.len] == '.' and std.mem.startsWith(u8, key, domain);
}

pub fn emitTypes(c: *const Catalogs, client: []const []const u8, out: *Writer) (Writer.Error || error{UnknownDomain})!void {
    for (client) |domain| {
        for (c.keys) |key| {
            if (inDomain(key, domain)) break;
        } else return error.UnknownDomain;
    }
    try out.writeAll("// Generated by bazig-langc. Do not edit.\n\nexport type Locale = ");
    for (c.locales, 0..) |locale, i| try out.print("{s}\"{s}\"", .{ if (i == 0) "" else " | ", locale.tag });
    try out.writeAll(";\n\nexport interface Translations {\n");
    for (c.keys, c.placeholders) |key, names| {
        for (client) |domain| {
            if (inDomain(key, domain)) break;
        } else continue;
        try out.print("  {f}: ", .{std.json.fmt(key, .{})});
        if (names.len == 0) try out.writeAll("Record<string, never>");
        for (names, 0..) |name, i| try out.print("{s}{s}: string | number", .{ if (i == 0) "{ " else "; ", name });
        try out.writeAll(if (names.len == 0) ";\n" else " };\n");
    }
    try out.writeAll("}\n\nexport type TranslationKey = keyof Translations;\n");
}
