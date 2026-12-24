const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const tests = @import("tests.zig");
const Fixture = tests.Fixture;
const contains = tests.contains;
const Editor = @import("editor_tests.zig").Editor;

const png = "\x89PNG\r\n\x1a\n" ++ "png-pixels";
const jpeg = "\xff\xd8\xff\xe0" ++ "jpeg-pixels";
const gif = "GIF89a" ++ "gif-pixels";
const webp = "RIFF\x10\x00\x00\x00WEBPVP8 " ++ "webp-pixels";

fn upload(editor: *Editor, token: []const u8, filename: []const u8, bytes: []const u8) !bazig.testing.Response {
    var body: std.Io.Writer.Allocating = .init(t.allocator);
    defer body.deinit();
    try body.writer.print("--M\r\nContent-Disposition: form-data; name=\"_csrf\"\r\n\r\n{s}\r\n--M\r\nContent-Disposition: form-data; name=\"image\"; filename=\"{s}\"\r\nContent-Type: application/octet-stream\r\n\r\n", .{ token, filename });
    try body.writer.writeAll(bytes);
    try body.writer.writeAll("\r\n--M--\r\n");
    return editor.browser.request(.POST, "/admin/media", body.written(), &.{.{ .name = "Content-Type", .value = "multipart/form-data; boundary=M" }});
}

fn mediaPath(body: []const u8, buffer: []u8) ![]const u8 {
    const start = std.mem.find(u8, body, "src=\"/media/") orelse return error.MissingImage;
    const end = std.mem.findScalarPos(u8, body, start + 5, '"').?;
    return std.fmt.bufPrint(buffer, "{s}", .{body[start + 5 .. end]});
}

fn files(fixture: *Fixture) !usize {
    var it = fixture.media.dir.iterate();
    var n: usize = 0;
    while (try it.next(t.io)) |entry| {
        if (entry.kind == .file) n += 1;
    }
    return n;
}

test "editors upload images that are served with long-lived caching" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var editor = try Editor.signIn(&fixture);
    defer editor.deinit();
    for ([_][3][]const u8{
        .{ "a.png", png, "image/png" },
        .{ "b.jpg", jpeg, "image/jpeg" },
        .{ "c.gif", gif, "image/gif" },
        .{ "d.webp", webp, "image/webp" },
    }) |case| {
        var stored = try upload(&editor, &editor.token, case[0], case[1]);
        defer stored.deinit();
        try stored.expectStatus(.see_other);
        try t.expectEqualStrings("/admin/media", stored.header("location").?);
        var library = try editor.browser.get("/admin/media");
        defer library.deinit();
        try t.expect(contains(library.body, case[0]));
        var path: [64]u8 = undefined;
        var served = try fixture.get(try mediaPath(library.body, &path));
        defer served.deinit();
        try served.expectStatus(.ok);
        try served.expectBody(case[1]);
        try t.expectEqualStrings(case[2], served.header("content-type").?);
        try t.expectEqualStrings("public, max-age=31536000, immutable", served.header("cache-control").?);
        try t.expectEqualStrings("nosniff", served.header("x-content-type-options").?);
    }
    try t.expectEqual(4, try files(&fixture));
}

test "uploads refuse other formats, large images and forged tokens" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var editor = try Editor.signIn(&fixture);
    defer editor.deinit();
    for ([_][2][]const u8{
        .{ "x.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script></svg>" },
        .{ "x.png", "not really a png" },
        .{ "x.png", "\x89PNG" },
    }) |case| {
        var res = try upload(&editor, &editor.token, case[0], case[1]);
        defer res.deinit();
        try res.expectStatus(.unprocessable_entity);
        try t.expect(contains(res.body, "Upload a JPEG, PNG, WebP or GIF image."));
    }
    const large = try t.allocator.alloc(u8, 5 * 1024 * 1024 + 1);
    defer t.allocator.free(large);
    @memset(large, 0);
    @memcpy(large[0..png.len], png);
    var big = try upload(&editor, &editor.token, "big.png", large);
    defer big.deinit();
    try big.expectStatus(.unprocessable_entity);
    try t.expect(contains(big.body, "Images are limited to 5 MiB."));
    var forged = try upload(&editor, "0000000000000000000000000000000000000000000000000000000000000000", "a.png", png);
    defer forged.deinit();
    try forged.expectStatus(.forbidden);
    var empty = try upload(&editor, &editor.token, "", "");
    defer empty.deinit();
    try empty.expectStatus(.unprocessable_entity);
    try t.expectEqual(0, try files(&fixture));
    const guest = bazig.testing.Client.init(&fixture.app, t.allocator, t.io);
    var anonymous = try guest.request(.POST, "/admin/media", "--M--\r\n", &.{.{ .name = "Content-Type", .value = "multipart/form-data; boundary=M" }});
    defer anonymous.deinit();
    try anonymous.expectStatus(.see_other);
}

test "the editor uploads through the media endpoint and receives JSON" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var editor = try Editor.signIn(&fixture);
    defer editor.deinit();
    var body: std.Io.Writer.Allocating = .init(t.allocator);
    defer body.deinit();
    try body.writer.print("--M\r\nContent-Disposition: form-data; name=\"_csrf\"\r\n\r\n{s}\r\n--M\r\nContent-Disposition: form-data; name=\"image\"; filename=\"inline.png\"\r\nContent-Type: application/octet-stream\r\n\r\n", .{&editor.token});
    try body.writer.writeAll(png);
    try body.writer.writeAll("\r\n--M--\r\n");
    const headers = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "multipart/form-data; boundary=M" },
        .{ .name = "Accept", .value = "application/json" },
    };
    var stored = try editor.browser.request(.POST, "/admin/media", body.written(), &headers);
    defer stored.deinit();
    try stored.expectStatus(.created);
    try t.expectEqualStrings("application/json", stored.header("content-type").?);
    try t.expect(contains(stored.body, "\"name\":\"inline.png\""));
    const marker = "\"src\":\"/media/";
    const start = (std.mem.find(u8, stored.body, marker) orelse return error.MissingImage) + "\"src\":\"".len;
    const end = std.mem.findScalarPos(u8, stored.body, start, '"').?;
    var path: [128]u8 = undefined;
    var served = try fixture.get(try std.fmt.bufPrint(&path, "{s}", .{stored.body[start..end]}));
    defer served.deinit();
    try served.expectStatus(.ok);
    try served.expectBody(png);

    var invalid_body: std.Io.Writer.Allocating = .init(t.allocator);
    defer invalid_body.deinit();
    try invalid_body.writer.print("--M\r\nContent-Disposition: form-data; name=\"_csrf\"\r\n\r\n{s}\r\n--M\r\nContent-Disposition: form-data; name=\"image\"; filename=\"bad.svg\"\r\nContent-Type: application/octet-stream\r\n\r\n<svg/>\r\n--M--\r\n", .{&editor.token});
    var invalid = try editor.browser.request(.POST, "/admin/media", invalid_body.written(), &headers);
    defer invalid.deinit();
    try invalid.expectStatus(.unprocessable_entity);
    try t.expectEqualStrings("application/json", invalid.header("content-type").?);
    try t.expect(contains(invalid.body, "\"message\":\"Upload a JPEG, PNG, WebP or GIF image.\""));
    const french = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "multipart/form-data; boundary=M" },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "Accept-Language", .value = "fr" },
    };
    var localized = try editor.browser.request(.POST, "/admin/media", invalid_body.written(), &french);
    defer localized.deinit();
    try localized.expectStatus(.unprocessable_entity);
    try t.expect(contains(localized.body, "Téléversez une image JPEG, PNG, WebP ou GIF."));
    var forged_body: std.Io.Writer.Allocating = .init(t.allocator);
    defer forged_body.deinit();
    try forged_body.writer.print("--M\r\nContent-Disposition: form-data; name=\"_csrf\"\r\n\r\n0000000000000000000000000000000000000000000000000000000000000000\r\n--M\r\nContent-Disposition: form-data; name=\"image\"; filename=\"inline.png\"\r\nContent-Type: application/octet-stream\r\n\r\n", .{});
    try forged_body.writer.writeAll(png);
    try forged_body.writer.writeAll("\r\n--M--\r\n");
    var forged = try editor.browser.request(.POST, "/admin/media", forged_body.written(), &headers);
    defer forged.deinit();
    try forged.expectStatus(.forbidden);
}

test "media names are checked before the filesystem" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.media.dir.writeFile(t.io, .{ .sub_path = "secret.txt", .data = "private" });
    try fixture.media.dir.writeFile(t.io, .{ .sub_path = "0123456789abcdef0123456789abcdef.svg", .data = "<svg/>" });
    for ([_][]const u8{
        "/media/secret.txt",
        "/media/..%2Fsecret.txt",
        "/media/0123456789abcdef0123456789abcdef.svg",
        "/media/0123456789ABCDEF0123456789ABCDEF.png",
        "/media/0123456789abcdef0123456789abcdef.png",
        "/media/0123456789abcdef0123456789abcdef.png.png",
    }) |path| {
        var res = try fixture.get(path);
        defer res.deinit();
        try res.expectStatus(.not_found);
        try t.expect(!contains(res.body, "private"));
    }
}

test "deleting an image removes its file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var editor = try Editor.signIn(&fixture);
    defer editor.deinit();
    var stored = try upload(&editor, &editor.token, "a.png", png);
    defer stored.deinit();
    var library = try editor.browser.get("/admin/media");
    defer library.deinit();
    var path: [64]u8 = undefined;
    const image = try mediaPath(library.body, &path);
    var removed = try editor.post("/admin/media/1/delete", "");
    defer removed.deinit();
    try removed.expectStatus(.see_other);
    var gone = try fixture.get(image);
    defer gone.deinit();
    try gone.expectStatus(.not_found);
    try t.expectEqual(0, try files(&fixture));
}
