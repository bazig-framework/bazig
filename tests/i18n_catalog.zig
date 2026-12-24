const std = @import("std");
const t = std.testing;
const catalog = @import("catalog");

const File = struct { path: []const u8, data: []const u8 };

fn load(files: []const File, report: *std.Io.Writer) !catalog.Catalogs {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for (files) |file| {
        if (std.fs.path.dirnamePosix(file.path)) |dir| try tmp.dir.createDirPath(t.io, dir);
        try tmp.dir.writeFile(t.io, .{ .sub_path = file.path, .data = file.data });
    }
    return catalog.load(t.allocator, t.io, tmp.dir, .{ .default = "en", .warn_missing = true }, report);
}

const en = File{ .path = "en/app.json", .data =
    \\{"hello": "Hi {name}", "items": {"one": "{count} item", "other": "{count} items"}, "plain": "x"}
};

fn expectError(files: []const File, needle: []const u8) !void {
    var report: std.Io.Writer.Allocating = .init(t.allocator);
    defer report.deinit();
    var c = try load(files, &report.writer);
    defer c.deinit();
    try t.expect(c.errors > 0);
    if (std.mem.find(u8, report.written(), needle) == null) {
        std.debug.print("missing \"{s}\" in:\n{s}", .{ needle, report.written() });
        return error.TestUnexpectedResult;
    }
}

test "translations may not use placeholders or shapes the default does not declare" {
    try expectError(&.{ en, .{ .path = "fr/app.json", .data = "{\"hello\": \"Salut {nom}\"}" } }, "fr: error: app.hello: placeholder {nom} is not declared by the default locale en");
    try expectError(&.{ en, .{ .path = "fr/app.json", .data = "{\"plain\": \"{count}\"}" } }, "app.plain: placeholder {count}");
    try expectError(&.{ en, .{ .path = "fr/app.json", .data = "{\"items\": \"articles\"}" } }, "app.items: must be a plural message");
    try expectError(&.{ en, .{ .path = "fr/app.json", .data = "{\"extra\": \"x\"}" } }, "app.extra: key is not defined by the default locale en");
}

test "malformed catalogs, placeholders and plural forms are reported with their file" {
    try expectError(&.{.{ .path = "en/app.json", .data = "{\"a\": \"{na me}\"}" }}, "en/app.json: error: app.a: placeholders use {name}");
    try expectError(&.{.{ .path = "en/app.json", .data = "{\"a\": \"oops }\"}" }}, "placeholders use {name}");
    try expectError(&.{.{ .path = "en/app.json", .data = "{\"a\": \"{x\"}" }}, "placeholders use {name}");
    try expectError(&.{.{ .path = "en/app.json", .data = "{\"a\": \"{a}{b}{c}{d}{e}{f}{g}{h}{i}\"}" }}, "at most 8 placeholders");
    try expectError(&.{.{ .path = "en/app.json", .data = "{\"a\": {\"one\": \"x\"}}" }}, "require other");
    try expectError(&.{.{ .path = "en/app.json", .data = "{\"a\": {\"some\": \"x\", \"other\": \"y\"}}" }}, "plural forms use");
    try expectError(&.{.{ .path = "en/app.json", .data = "{\"a\": 1}" }}, "expected a string or an object");
    try expectError(&.{.{ .path = "en/app.json", .data = "{\"a b\": \"x\"}" }}, "a b: invalid key");
    try expectError(&.{.{ .path = "en/app.json", .data = "{\"a\": \"x\", \"a\": \"y\"}" }}, "invalid JSON");
    try expectError(&.{.{ .path = "en/app.json", .data = "[]" }}, "expected an object of messages");
    try expectError(&.{ en, .{ .path = "fr_ca/app.json", .data = "{}" } }, "fr_ca: error: expected a directory named by a canonical BCP 47 tag");
    try expectError(&.{ en, .{ .path = "en/bad name.json", .data = "{}" } }, "en/bad name.json: error: expected <domain>.json");
    try expectError(&.{.{ .path = "fr/app.json", .data = "{}" }}, "en: error: missing default locale directory");
}

test "missing translations warn, count and emit deterministic fallbacks" {
    var report: std.Io.Writer.Allocating = .init(t.allocator);
    defer report.deinit();
    var c = try load(&.{ en, .{ .path = "fr/app.json", .data = "{\"hello\": \"Salut {name}\"}" }, .{ .path = "de/app.json", .data = "{}" } }, &report.writer);
    defer c.deinit();
    try t.expectEqual(@as(usize, 0), c.errors);
    try t.expectEqual(@as(usize, 5), c.missing);
    try t.expect(std.mem.find(u8, report.written(), "fr: warning: app.items: missing translation, falls back") != null);
    var first: std.Io.Writer.Allocating = .init(t.allocator);
    defer first.deinit();
    try catalog.emit(&c, &first.writer);
    try t.expect(std.mem.find(u8, first.written(), ".locales = &.{ \"en\", \"de\", \"fr\", }") != null);
    try t.expect(std.mem.find(u8, first.written(), ".{ .category = .one, .text = \"{count} item\" }") != null);
    var second: std.Io.Writer.Allocating = .init(t.allocator);
    defer second.deinit();
    try catalog.emit(&c, &second.writer);
    try t.expectEqualStrings(first.written(), second.written());
}

test "shipped catalogs pass the strict check" {
    var dir = try std.Io.Dir.cwd().openDir(t.io, "src/i18n/lang", .{ .iterate = true });
    defer dir.close(t.io);
    var report: std.Io.Writer.Allocating = .init(t.allocator);
    defer report.deinit();
    var c = try catalog.load(t.allocator, t.io, dir, .{ .default = "en", .warn_missing = true }, &report.writer);
    defer c.deinit();
    try t.expectEqualStrings("", report.written());
    try t.expectEqual(@as(usize, 0), c.errors + c.missing);
    try t.expectEqual(@as(usize, 2), c.locales.len);
}

test "TypeScript types expose only designated client domains" {
    var report: std.Io.Writer.Allocating = .init(t.allocator);
    defer report.deinit();
    var c = try load(&.{
        en,
        .{ .path = "en/admin.json", .data = "{\"secret\": \"Internal {code}\"}" },
        .{ .path = "fr/app.json", .data = "{\"plain\": \"y\"}" },
    }, &report.writer);
    defer c.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try catalog.emitTypes(&c, &.{"app"}, &out.writer);
    try t.expectEqualStrings(
        \\// Generated by bazig-langc. Do not edit.
        \\
        \\export type Locale = "en" | "fr";
        \\
        \\export interface Translations {
        \\  "app.hello": { name: string | number };
        \\  "app.items": { count: string | number };
        \\  "app.plain": Record<string, never>;
        \\}
        \\
        \\export type TranslationKey = keyof Translations;
        \\
    , out.written());
    try t.expect(std.mem.find(u8, out.written(), "admin") == null);
    try t.expectError(error.UnknownDomain, catalog.emitTypes(&c, &.{ "app", "ap" }, &out.writer));
}
