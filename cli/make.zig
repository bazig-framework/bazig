//! Each make command writes one editable source file and refuses existing paths.
const std = @import("std");
const Dir = std.Io.Dir;
const Writer = std.Io.Writer;

pub const Kind = enum { job, event, listener, mail, notification, command, task };
const Resource = enum { view, component, layout, page, @"vue-component", lang };

pub fn run(init: std.process.Init, cmd: []const u8, args: []const []const u8) !void {
    const arena = init.arena.allocator();
    const kind = cmd["make:".len..];
    const path = if (std.meta.stringToEnum(Kind, kind)) |k| blk: {
        if (args.len != 1) return error.InvalidArguments;
        break :blk generate(arena, init.io, .cwd(), k, args[0]) catch |err| switch (err) {
            error.PathAlreadyExists => alreadyExists(try std.fmt.allocPrint(arena, "src/{s}/{s}.zig", .{ dirName(k), args[0] })),
            else => return err,
        };
    } else blk: {
        const resource = std.meta.stringToEnum(Resource, kind) orelse return error.InvalidArguments;
        const file = try resourceFile(arena, resource, args);
        writeNew(.cwd(), init.io, file.path, file.data) catch |err| switch (err) {
            error.PathAlreadyExists => alreadyExists(file.path),
            else => return err,
        };
        break :blk file.path;
    };
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(arena, "Created {s}\n", .{path}));
}

fn alreadyExists(path: []const u8) noreturn {
    std.debug.print("{s} already exists; not overwritten\n", .{path});
    std.process.exit(1);
}

const File = struct { path: []const u8, data: []const u8 };

/// Paths are allocated in the command arena. Templates are static application source.
fn resourceFile(arena: std.mem.Allocator, kind: Resource, args: []const []const u8) !File {
    if (kind == .lang) {
        if (args.len != 2) return error.InvalidArguments;
        const tag = @import("i18n_catalog").tags.canonical(args[0]) orelse return error.InvalidLocale;
        if (!std.mem.eql(u8, tag.slice(), args[0])) return error.InvalidLocale;
        const domain = args[1];
        if (domain.len == 0 or domain.len > 64) return error.InvalidName;
        for (domain) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidName;
        return .{
            .path = try std.fmt.allocPrint(arena, "resources/lang/{s}/{s}.json", .{ tag.slice(), domain }),
            .data = "{}\n",
        };
    }
    if (args.len != 1) return error.InvalidArguments;
    const name = args[0];
    if (!validName(name)) return error.InvalidName;
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try pascal(name, &w);
    return switch (kind) {
        .view => .{
            .path = try std.fmt.allocPrint(arena, "resources/views/{s}.bz.html", .{name}),
            .data = "<h1>{{ title }}</h1>\n",
        },
        .component => .{
            .path = try std.fmt.allocPrint(arena, "resources/views/components/{s}.bz.html", .{name}),
            .data = "<div>{{ slot }}</div>\n",
        },
        .layout => .{
            .path = try std.fmt.allocPrint(arena, "resources/views/layouts/{s}.bz.html", .{name}),
            .data =
            \\<!doctype html>
            \\<html lang="{{ lang }}">
            \\<head>
            \\  <meta charset="utf-8">
            \\  <meta name="viewport" content="width=device-width, initial-scale=1">
            \\  <title>{{ title }}</title>
            \\</head>
            \\<body>
            \\  <main>{{ slot }}</main>
            \\</body>
            \\</html>
            \\
            ,
        },
        .page => .{
            .path = try std.fmt.allocPrint(arena, "resources/js/pages/{s}.vue", .{w.buffered()}),
            .data =
            \\<script setup lang="ts">
            \\defineProps<{ title: string }>();
            \\</script>
            \\
            \\<template>
            \\  <h1>{{ title }}</h1>
            \\</template>
            \\
            ,
        },
        .@"vue-component" => .{
            .path = try std.fmt.allocPrint(arena, "resources/js/components/{s}.vue", .{w.buffered()}),
            .data =
            \\<script setup lang="ts">
            \\defineProps<{ title?: string }>();
            \\</script>
            \\
            \\<template>
            \\  <div>
            \\    <h2 v-if="title">{{ title }}</h2>
            \\    <slot />
            \\  </div>
            \\</template>
            \\
            ,
        },
        .lang => unreachable,
    };
}

fn writeNew(dir: Dir, io: std.Io, path: []const u8, data: []const u8) !void {
    dir.access(io, "build.zig", .{}) catch return error.NotAProject;
    try dir.createDirPath(io, std.fs.path.dirname(path).?);
    try dir.writeFile(io, .{ .sub_path = path, .data = data, .flags = .{ .exclusive = true } });
}

pub fn dirName(kind: Kind) []const u8 {
    return switch (kind) {
        .job => "jobs",
        .event => "events",
        .listener => "listeners",
        .mail => "mail",
        .notification => "notifications",
        .command => "commands",
        .task => "tasks",
    };
}

fn pascal(name: []const u8, w: *Writer) Writer.Error!void {
    var upper = true;
    for (name) |c| {
        if (c == '_') {
            upper = true;
            continue;
        }
        try w.writeByte(if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isLower(name[0]) or name[name.len - 1] == '_') return false;
    for (name, 0..) |c, i| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_') return false;
        if (c == '_' and name[i + 1] == '_') return false;
    }
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    pascal(name, &w) catch unreachable;
    for ([_][]const u8{ name, w.buffered() }) |id| if (!std.zig.isValidId(id) or std.zig.isPrimitive(id)) return false;
    return true;
}

pub fn render(kind: Kind, name: []const u8, w: *Writer) Writer.Error!void {
    var rest: []const u8 = switch (kind) {
        inline else => |k| @embedFile("templates/make/" ++ @tagName(k) ++ ".zig"),
    };
    while (std.mem.findAny(u8, rest, "Ss")) |i| {
        try w.writeAll(rest[0..i]);
        rest = rest[i..];
        if (std.mem.startsWith(u8, rest, "Sample")) {
            try pascal(name, w);
        } else if (std.mem.startsWith(u8, rest, "sample")) {
            try w.writeAll(name);
        } else {
            try w.writeByte(rest[0]);
            rest = rest[1..];
            continue;
        }
        rest = rest[6..];
    }
    try w.writeAll(rest);
}

/// Create `src/DIR/NAME.zig` below `dir`, which must hold `build.zig`. The caller owns the returned path.
/// An existing file yields `error.PathAlreadyExists` and stays untouched.
pub fn generate(gpa: std.mem.Allocator, io: std.Io, dir: Dir, kind: Kind, name: []const u8) ![]u8 {
    if (!validName(name)) return error.InvalidName;
    const path = try std.fmt.allocPrint(gpa, "src/{s}/{s}.zig", .{ dirName(kind), name });
    errdefer gpa.free(path);
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try render(kind, name, &out.writer);
    try writeNew(dir, io, path, out.written());
    return path;
}

test "validName accepts snake case and rejects everything else" {
    for ([_][]const u8{ "a", "send_digest", "order_2", &@as([64]u8, @splat('a')) }) |ok| try std.testing.expect(validName(ok));
    for ([_][]const u8{ "", "../x", "Foo", "a-b", "x/y", &@as([65]u8, @splat('a')), "_a", "a_", "a__b", "1a", "type", "error", "u8", "fn", "bool", "x.zig" }) |bad|
        try std.testing.expect(!validName(bad));
}

test "render substitutes the type and the id" {
    var buf: [4096]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try render(.mail, "order_shipped", &w);
    const out = w.buffered();
    try std.testing.expect(std.mem.find(u8, out, "pub const OrderShipped = struct") != null);
    try std.testing.expect(std.mem.find(u8, out, "pub const id = \"order_shipped\";") != null);
    try std.testing.expect(std.mem.find(u8, out, "ample") == null);
}

test "generate creates the file once and never overwrites it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.NotAProject, generate(std.testing.allocator, io, tmp.dir, .job, "send_digest"));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    try std.testing.expectError(error.InvalidName, generate(std.testing.allocator, io, tmp.dir, .job, "../evil"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "src", .{}));

    const path = try generate(std.testing.allocator, io, tmp.dir, .job, "send_digest");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("src/jobs/send_digest.zig", path);
    const original = try tmp.dir.readFileAlloc(io, path, std.testing.allocator, .limited(1 << 16));
    defer std.testing.allocator.free(original);
    try std.testing.expect(std.mem.find(u8, original, "pub const id = \"send_digest\";") != null);

    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "edited" });
    try std.testing.expectError(error.PathAlreadyExists, generate(std.testing.allocator, io, tmp.dir, .job, "send_digest"));
    const after = try tmp.dir.readFileAlloc(io, path, std.testing.allocator, .limited(1 << 16));
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("edited", after);
}
