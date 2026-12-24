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
        "x\x7f",
    }) |bad| {
        try t.expectError(error.InvalidUrl, view.url(&out, bad, "test"));
    }
    try t.expectEqual(0, out.buffered().len);
    for ([_][]const u8{ "hTTps://example.org/", "http://example.org:80", "/a", "../a", "b/c", "?a=:", "#item" }) |good| {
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
    for ([_][]const u8{ "", "../a.js", "https://host/a.js", "//host/a.js", "/\\host/a.js", "/\t/host/a.js" }) |bad| {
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
