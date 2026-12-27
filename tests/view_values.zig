const std = @import("std");
const view = @import("bazig_view");
const t = std.testing;
const Writer = std.Io.Writer;

test "text requires deliberate trust and quoted attributes escape either quote" {
    var buf: [256]u8 = undefined;
    var out = Writer.fixed(&buf);
    try view.write(&out, "<b>", "test");
    try view.write(&out, view.trusted("<b>ok</b>"), "test");
    try view.attribute(&out, "<&>\"'".*, "test");
    try view.attribute(&out, 2, "test");
    try view.attribute(&out, true, "test");
    try t.expectEqualStrings("&lt;b&gt;<b>ok</b>&lt;&amp;&gt;&quot;&#39;2true", out.buffered());
}

test "sanitized HTML borrows caller storage and propagates exhaustion" {
    var storage: [128]u8 = undefined;
    var buf: [128]u8 = undefined;
    var out = Writer.fixed(&buf);
    const body: view.TrustedHtml = try view.sanitize(&storage, "<p class=\"body\">a & b</p><script>hidden</script>");
    try view.write(&out, body, "test");
    try t.expectEqualStrings("<p>a &amp; b</p>", out.buffered());
    try t.expectError(error.WriteFailed, view.sanitize(storage[0..2], "<p>abc</p>"));
    out = .fixed(buf[0..2]);
    try t.expectError(error.WriteFailed, view.write(&out, body, "test"));
}

test "whole URL validation precedes escaping or output" {
    var buf: [128]u8 = undefined;
    var out = Writer.fixed(&buf);
    for ([_][]const u8{
        "",                     "//cdn.example/x", "/\\host",  "javascript:x", "data:text/plain,x",
        " HTTPS://example.org", "http:/",          "https://", "a\tb",         "a\x00b",
        "x\x7f",                "tel:",            "mailto:",
    }) |bad| {
        try t.expectError(error.InvalidUrl, view.url(&out, bad, "test"));
    }
    try t.expectEqual(0, out.buffered().len);
    for ([_][]const u8{
        "hTTps://example.org/",
        "http://example.org:80",
        "tel:+1-514-555-0100",
        "TEL:911",
        "mailto:clinic@example.org",
        "MAILTO:help@example.org?subject=Lost",
        "/a",
        "../a",
        "b/c",
        "?a=:",
        "#item",
    }) |good| {
        out = .fixed(&buf);
        try view.url(&out, good, "test");
        try t.expectEqualStrings(good, out.buffered());
    }
    out = .fixed(&buf);
    try view.url(&out, "/search?q='&next=\"", "test");
    try t.expectEqualStrings("/search?q=&#39;&amp;next=&quot;", out.buffered());
    out = .fixed(buf[0..1]);
    try t.expectError(error.WriteFailed, view.url(&out, "/a", "test"));
}

test "asset URLs require exactly one leading slash" {
    var buf: [64]u8 = undefined;
    var out = Writer.fixed(&buf);
    for ([_][]const u8{ "", "../a.js", "https://host/a.js", "//host/a.js", "/\\host/a.js", "/\t/host/a.js", "tel:555", "mailto:a@b.c" }) |bad| {
        try t.expectError(error.InvalidUrl, view.assetUrl(&out, bad, "test"));
    }
    try view.assetUrl(&out, "/a.js?v=2&b=1", "test");
    try t.expectEqualStrings("/a.js?v=2&amp;b=1", out.buffered());
}

test "JSON escapes HTML delimiters, controls and line separators within a fixed budget" {
    var storage: [256]u8 = undefined;
    var buf: [256]u8 = undefined;
    var out = Writer.fixed(&buf);
    const value = .{ .text = "</script>&'\x00\x01\n\x1f\u{2028}\u{2029}" };
    try view.write(&out, try view.json(&storage, value), "test");
    try t.expectEqualStrings(
        \\{"text":"\u003c/script\u003e\u0026\u0027\u0000\u0001\n\u001f\u2028\u2029"}
    , out.buffered());
    try t.expectError(error.WriteFailed, view.json(storage[0..2], "<"));
    try t.expectError(error.WriteFailed, view.json(storage[0..7], "<"));
    out = .fixed(&buf);
    try view.write(&out, try view.json(storage[0..8], "<"), "test");
    try t.expectEqualStrings("\"\\u003c\"", out.buffered());
}

test "urlSegment percent-encodes path segments and formats integers" {
    var buf: [128]u8 = undefined;
    var out = Writer.fixed(&buf);
    try view.urlSegment(&out, "../admin/a b?x=1#top", "test");
    try t.expectEqualStrings("..%2Fadmin%2Fa%20b%3Fx%3D1%23top", out.buffered());

    out = .fixed(&buf);
    try view.urlSegment(&out, "café-1_2.3~", "test");
    try t.expectEqualStrings("caf%C3%A9-1_2.3~", out.buffered());

    out = .fixed(&buf);
    try view.urlSegment(&out, @as(i64, 42), "test");
    try t.expectEqualStrings("42", out.buffered());
}

test "srcset validates every candidate URL and descriptor before writing" {
    var buf: [256]u8 = undefined;
    var out = Writer.fixed(&buf);
    try view.srcset(&out, "/p/a-480.webp 480w, https://cdn.example/a-960.webp 960w, /p/hd.webp 2x", "test");
    try t.expectEqualStrings("/p/a-480.webp 480w, https://cdn.example/a-960.webp 960w, /p/hd.webp 2x", out.buffered());

    for ([_][]const u8{
        "",
        "/a.webp 480w, javascript:alert(1) 960w",
        "/a.webp 0w",
        "/a.webp 480px",
        "//evil.example/a.webp 1x",
        "tel:555 1x",
        "/a.webp 1x 2x",
        "/a.webp,",
    }) |bad| {
        out = .fixed(&buf);
        try t.expectError(error.InvalidUrl, view.srcset(&out, bad, "test"));
        try t.expectEqual(0, out.buffered().len);
    }
}

test "Head renders escaped metadata, Open Graph tags and validated canonical/alternate links" {
    var buf: [1024]u8 = undefined;
    var out = Writer.fixed(&buf);
    const head: view.Head = .{
        .title = "Lost <Cat>",
        .description = "Seen near \"Parc\"",
        .canonical = "https://app.example/fr/alerts/1",
        .image = "https://app.example/photos/cat.webp",
        .url = "https://app.example/fr/alerts/1",
        .site_name = "Example",
        .twitter_card = "summary_large_image",
        .alternates = &.{
            .{ .lang = "fr", .href = "https://app.example/fr/alerts/1" },
            .{ .lang = "en", .href = "https://app.example/en/alerts/1" },
        },
    };
    try view.write(&out, head, "test");
    const html = out.buffered();
    try t.expect(std.mem.find(u8, html, "<title>Lost &lt;Cat&gt;</title>") != null);
    try t.expect(std.mem.find(u8, html, "<meta name=\"description\" content=\"Seen near &quot;Parc&quot;\">") != null);
    try t.expect(std.mem.find(u8, html, "<meta property=\"og:image\" content=\"https://app.example/photos/cat.webp\">") != null);
    try t.expect(std.mem.find(u8, html, "<link rel=\"canonical\" href=\"https://app.example/fr/alerts/1\">") != null);
    try t.expect(std.mem.find(u8, html, "<link rel=\"alternate\" hreflang=\"en\" href=\"https://app.example/en/alerts/1\">") != null);

    out = .fixed(&buf);
    try t.expectError(error.InvalidUrl, view.write(&out, view.Head{ .title = "Bad", .image = "javascript:alert(1)" }, "test"));
    try t.expectEqual(0, out.buffered().len);
}

test "styleNumber formats finite numbers and rejects non-finite floats" {
    var buf: [64]u8 = undefined;
    var out = Writer.fixed(&buf);
    try view.styleNumber(&out, @as(i32, -12), "test");
    try out.writeByte(',');
    try view.styleNumber(&out, @as(f64, 37.5), "test");
    try out.writeByte(',');
    try view.styleNumber(&out, 0.5, "test");
    try t.expectEqualStrings("-12,37.5,0.5", out.buffered());

    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |bad| {
        out = .fixed(&buf);
        try t.expectError(error.InvalidStyle, view.styleNumber(&out, bad, "test"));
        try t.expectEqual(0, out.buffered().len);
    }
}

test "Image renders escaped responsive img tags and validates URLs before writing" {
    var buf: [512]u8 = undefined;
    var out = Writer.fixed(&buf);
    try view.write(&out, view.Image{
        .src = "/img/hero.webp",
        .alt = "A \"hero\" <cat>",
        .variants = &.{
            .{ .url = "/img/hero-400.webp", .width = 400 },
            .{ .url = "https://cdn.example/hero-800.webp", .width = 800 },
        },
        .sizes = "100vw",
        .width = 800,
        .height = 600,
        .loading = .eager,
        .decoding = .none,
    }, "test");
    try t.expectEqualStrings(
        "<img src=\"/img/hero.webp\" alt=\"A &quot;hero&quot; &lt;cat&gt;\" srcset=\"/img/hero-400.webp 400w, https://cdn.example/hero-800.webp 800w\" sizes=\"100vw\" width=\"800\" height=\"600\" loading=\"eager\">",
        out.buffered(),
    );

    for ([_]view.Image{
        .{ .src = "javascript:alert(1)" },
        .{ .src = "/ok.webp", .variants = &.{.{ .url = "javascript:x", .width = 400 }} },
        .{ .src = "/ok.webp", .variants = &.{.{ .url = "/a.webp", .width = 0 }} },
    }) |bad| {
        out = .fixed(&buf);
        try t.expectError(error.InvalidUrl, view.write(&out, bad, "test"));
        try t.expectEqual(0, out.buffered().len);
    }
}
