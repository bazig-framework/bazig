const std = @import("std");
const t = std.testing;
const b = @import("bazig");
const feed = @import("bazig_feed");

fn exchange(app: *const b.Application, raw: []const u8, buf: []u8) ![]const u8 {
    var in: std.Io.Reader = .fixed(raw);
    var out: std.Io.Writer = .fixed(buf);
    var space = try b.Workspace.init(t.allocator, app.config);
    defer space.deinit();
    try b.serveConnection(app, &space, t.io, &in, &out);
    return out.buffered();
}

fn present(data: []const u8, expected: []const u8) !void {
    if (std.mem.findPosLinear(u8, data, 0, expected) == null) {
        std.debug.print("missing {s} in {s}\n", .{ expected, data });
        return error.UnexpectedResponse;
    }
}

fn header(data: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, data, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) return null;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trimStart(u8, line[colon + 1 ..], " ");
    }
    return null;
}

const articles: []const feed.Entry = &.{
    .{
        .id = "https://example.org/articles/1",
        .title = "Un <article> & \"plus\"",
        .link = "https://example.org/articles/1?x=1&y=2",
        .updated = 1699000000,
        .published = 1698940000,
        .summary = "Résumé 'ok'",
    },
    .{
        .id = "https://example.org/articles/2",
        .title = "Second",
        .link = "https://example.org/articles/2",
        .updated = 1700000000,
    },
};

const sample: feed.Feed = .{
    .id = "https://example.org/feed.xml",
    .title = "Example & Co",
    .link = "https://example.org/",
    .self_link = "https://example.org/feed.xml",
    .author = "Example",
    .lang = "fr",
};

test "write renders Atom 1.0 with escaping, RFC 3339 dates and xml:lang" {
    var buf: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try feed.write(&out, sample, articles);
    try t.expectEqualStrings(@embedFile("fixtures/feed.atom"), out.buffered());
}

test "write accepts an empty feed and validates input before emitting" {
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try feed.write(&out, .{
        .id = "urn:example:empty",
        .title = "Empty",
        .link = "https://example.org/",
        .author = "Example",
        .lang = "en-GB",
        .updated = 0,
    }, &.{});
    try t.expectEqualStrings(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<feed xmlns="http://www.w3.org/2005/Atom" xml:lang="en-GB">
        \\  <id>urn:example:empty</id>
        \\  <title>Empty</title>
        \\  <updated>1970-01-01T00:00:00Z</updated>
        \\  <link rel="alternate" href="https://example.org/"/>
        \\  <author><name>Example</name></author>
        \\</feed>
        \\
    , out.buffered());

    out = .fixed(&buf);
    try t.expectError(error.InvalidFeed, feed.write(&out, .{ .id = "urn:x", .title = "T", .link = "https://example.org/", .author = "A", .lang = "en" }, &.{}));
    try t.expectEqual(0, out.buffered().len);
    const base: feed.Feed = .{ .id = "urn:x", .title = "T", .link = "https://example.org/", .author = "A", .lang = "en", .updated = 0 };
    const invalid_lang = [_]feed.Feed{
        .{ .id = base.id, .title = base.title, .link = base.link, .author = base.author, .lang = "", .updated = 0 },
        .{ .id = base.id, .title = base.title, .link = base.link, .author = base.author, .lang = "en \"x\"", .updated = 0 },
        .{ .id = base.id, .title = base.title, .link = base.link, .author = base.author, .lang = "en_US", .updated = 0 },
        .{ .id = base.id, .title = base.title, .link = base.link, .author = base.author, .lang = "en-", .updated = 0 },
        .{ .id = "", .title = base.title, .link = base.link, .author = base.author, .lang = "en", .updated = 0 },
        .{ .id = base.id, .title = "", .link = base.link, .author = base.author, .lang = "en", .updated = 0 },
        .{ .id = base.id, .title = base.title, .link = "", .author = base.author, .lang = "en", .updated = 0 },
        .{ .id = base.id, .title = base.title, .link = base.link, .author = "", .lang = "en", .updated = 0 },
        .{ .id = base.id, .title = base.title, .link = base.link, .author = base.author, .lang = "en", .self_link = "", .updated = 0 },
    };
    for (invalid_lang) |bad| {
        out = .fixed(&buf);
        try t.expectError(error.InvalidFeed, feed.write(&out, bad, &.{}));
        try t.expectEqual(0, out.buffered().len);
    }

    const bad_dates = [_]feed.Feed{
        .{ .id = base.id, .title = base.title, .link = base.link, .author = base.author, .lang = "en", .updated = -1 },
        .{ .id = base.id, .title = base.title, .link = base.link, .author = base.author, .lang = "en", .updated = 253402300800 },
    };
    for (bad_dates) |bad| {
        out = .fixed(&buf);
        try t.expectError(error.InvalidDate, feed.write(&out, bad, &.{}));
        try t.expectEqual(0, out.buffered().len);
    }
    const ok_after: feed.Entry = .{ .id = "urn:ok", .title = "Ok", .link = "https://example.org/ok", .updated = 0 };
    const bad_entries = [_]struct { feed.Entry, anyerror }{
        .{ .{ .id = "urn:e", .title = "E", .link = "https://example.org/e", .updated = -1 }, error.InvalidDate },
        .{ .{ .id = "urn:e", .title = "E", .link = "https://example.org/e", .updated = 0, .published = 253402300800 }, error.InvalidDate },
        .{ .{ .id = "urn:e", .title = "Bad\u{0000}", .link = "https://example.org/e", .updated = 0 }, error.InvalidCharacter },
        .{ .{ .id = "urn:e", .title = "Bad\x1f", .link = "https://example.org/e", .updated = 0 }, error.InvalidCharacter },
        .{ .{ .id = "urn:e", .title = "Bad\u{fffe}", .link = "https://example.org/e", .updated = 0 }, error.InvalidCharacter },
        .{ .{ .id = "urn:e", .title = "Bad\xc3\x28", .link = "https://example.org/e", .updated = 0 }, error.InvalidCharacter },
        .{ .{ .id = "", .title = "E", .link = "https://example.org/e", .updated = 0 }, error.InvalidFeed },
        .{ .{ .id = "urn:e", .title = "E", .link = "", .updated = 0 }, error.InvalidFeed },
    };
    for (bad_entries) |case| {
        out = .fixed(&buf);
        try t.expectError(case[1], feed.write(&out, base, &.{ case[0], ok_after }));
        try t.expectEqual(0, out.buffered().len);
    }
    out = .fixed(&buf);
    try feed.write(&out, .{ .id = base.id, .title = base.title, .link = base.link, .author = base.author, .lang = "en", .updated = 253402300799 }, &.{});
    try present(out.buffered(), "<updated>9999-12-31T23:59:59Z</updated>");

    var escaped: [128]u8 = undefined;
    var ew: std.Io.Writer = .fixed(&escaped);
    try feed.escape(&ew, "a&b<c>d\"e'f");
    try t.expectEqualStrings("a&amp;b&lt;c&gt;d&quot;e&apos;f", ew.buffered());
    ew = .fixed(&escaped);
    try t.expectError(error.InvalidCharacter, feed.escape(&ew, "bad\x01"));
    try t.expectEqual(0, ew.buffered().len);
}

fn serveFeed(ctx: *b.Context) !void {
    try feed.send(ctx, sample, articles);
}

fn serveEmpty(ctx: *b.Context) !void {
    try feed.send(ctx, .{ .id = "urn:example:empty", .title = "Empty", .link = "https://example.org/", .author = "Example", .lang = "en", .updated = 1700000000 }, &.{});
}

fn serveReversed(ctx: *b.Context) !void {
    const reversed = [_]feed.Entry{ articles[1], articles[0] };
    try feed.send(ctx, sample, &reversed);
}

fn serveChanged(ctx: *b.Context) !void {
    var edited = articles[1];
    edited.title = "Second edition";
    try feed.send(ctx, sample, &.{ articles[0], edited });
}

test "send streams chunked Atom with validators and answers conditional GET" {
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/feed", serveFeed);
    try app.get("/empty", serveEmpty);
    try app.get("/reversed", serveReversed);
    try app.get("/changed", serveChanged);
    app.finalize();
    var buf: [8192]u8 = undefined;
    const first = try exchange(&app, "GET /feed HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(first, "HTTP/1.1 200 OK");
    try present(first, "content-type: application/atom+xml; charset=utf-8");
    try present(first, "transfer-encoding: chunked");
    try present(first, "cache-control: no-cache");
    try present(first, "last-modified: Tue, 14 Nov 2023 22:13:20 GMT");
    const first_tag = header(first, "etag") orelse return error.MissingEtag;
    var tag_buf: [66]u8 = undefined;
    @memcpy(&tag_buf, first_tag);
    const tag: []const u8 = &tag_buf;
    try t.expect(tag.len == 66 and tag[0] == '"' and tag[65] == '"');
    try present(first, "<feed xmlns=\"http://www.w3.org/2005/Atom\" xml:lang=\"fr\">");
    try present(first, "Résumé &apos;ok&apos;</summary>");
    try t.expect(std.mem.endsWith(u8, first, "</feed>\n\r\n0\r\n\r\n"));

    var request: [512]u8 = undefined;
    for ([_][3][]const u8{
        .{ "", tag, "" },
        .{ "W/", tag, "" },
        .{ "", "\"other\", ", tag },
        .{ "", "*", "" },
    }) |case| {
        const raw = try std.fmt.bufPrint(&request, "GET /feed HTTP/1.1\r\nHost: t\r\nIf-None-Match: {s}{s}{s}\r\n\r\n", .{ case[0], case[1], case[2] });
        const reply = try exchange(&app, raw, &buf);
        try t.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 304 Not Modified\r\n"));
        try present(reply, "etag: ");
        try present(reply, tag);
        try present(reply, "last-modified: Tue, 14 Nov 2023 22:13:20 GMT");
        try t.expect(std.mem.indexOf(u8, reply, "\r\ncontent-length:") == null);
        try t.expect(std.mem.indexOf(u8, reply, "<feed") == null);
        try t.expect(std.mem.endsWith(u8, reply, "\r\n\r\n"));
    }
    const mismatch = try exchange(&app, "GET /feed HTTP/1.1\r\nHost: t\r\nIf-None-Match: \"other\"\r\n\r\n", &buf);
    try present(mismatch, "HTTP/1.1 200 OK");
    try present(mismatch, "<feed ");

    const head = try exchange(&app, "HEAD /feed HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(head, "HTTP/1.1 200 OK");
    try present(head, "last-modified: Tue, 14 Nov 2023 22:13:20 GMT");
    try t.expect(std.mem.indexOf(u8, head, "<feed") == null);
    try t.expect(std.mem.endsWith(u8, head, "\r\n\r\n"));

    const empty = try exchange(&app, "GET /empty HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(empty, "HTTP/1.1 200 OK");
    try present(empty, "last-modified: Tue, 14 Nov 2023 22:13:20 GMT");
    try present(empty, "xml:lang=\"en\"");
    try t.expect(std.mem.endsWith(u8, empty, "</feed>\n\r\n0\r\n\r\n"));

    const reversed = try exchange(&app, "GET /reversed HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(reversed, "last-modified: Tue, 14 Nov 2023 22:13:20 GMT");
    const changed = try exchange(&app, "GET /changed HTTP/1.1\r\nHost: t\r\n\r\n", &buf);
    try present(changed, "last-modified: Tue, 14 Nov 2023 22:13:20 GMT");
    try t.expect(!std.mem.eql(u8, tag, header(changed, "etag") orelse ""));
}
