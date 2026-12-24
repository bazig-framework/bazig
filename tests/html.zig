const std = @import("std");
const t = std.testing;
const b = @import("bazig");

fn expectClean(input: []const u8, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try b.html.sanitize(&out.writer, null, input);
    t.expectEqualStrings(expected, out.written()) catch |err| {
        std.debug.print("input: {s}\n", .{input});
        return err;
    };
}

test "sanitizer keeps allowed markup" {
    for ([_][2][]const u8{
        .{ "<p>Hello <strong>world</strong></p>", "<p>Hello <strong>world</strong></p>" },
        .{ "<H2 CLASS=\"x\">Title</H2>", "<h2>Title</h2>" },
        .{ "<a href=\"https://example.com/a?b=1&amp;c=2\" title=\"T\" onclick=\"x()\">link</a>", "<a href=\"https://example.com/a?b=1&amp;c=2\" title=\"T\">link</a>" },
        .{ "<a href=\"/articles/x\">in</a>", "<a href=\"/articles/x\">in</a>" },
        .{ "<a href=\"mailto:a@b.example\">m</a>", "<a href=\"mailto:a@b.example\">m</a>" },
        .{ "<a href=\"//cdn.example/x\">p</a>", "<a href=\"//cdn.example/x\">p</a>" },
        .{ "<img src=\"/media/abc.png\" alt=\"A &amp; B\" width=\"640\" height=\"x\">", "<img src=\"/media/abc.png\" alt=\"A &amp; B\" width=\"640\">" },
        .{ "<figure><img src=\"a.png\"><figcaption>Cap</figcaption></figure>", "<figure><img src=\"a.png\"><figcaption>Cap</figcaption></figure>" },
        .{ "<ul><li>a<li>b</ul>", "<ul><li>a</li><li>b</li></ul>" },
        .{ "<p>one<p>two", "<p>one</p><p>two</p>" },
        .{ "<blockquote>q</blockquote><pre><code>x &lt; y</code></pre><hr><br/>", "<blockquote>q</blockquote><pre><code>x &lt; y</code></pre><hr><br>" },
        .{ "5 > 3 & \"q\" &nbsp;&#233;&#xE9;&copy;", "5 &gt; 3 &amp; &quot;q&quot; \u{a0}éé&amp;copy;" },
        .{ "a < b", "a &lt; b" },
        .{ "<div><b>x</b></div>", "<b>x</b>" },
        .{ "<p>a\x01b\x7f</p>", "<p>ab</p>" },
    }) |case| try expectClean(case[0], case[1]);
}

test "sanitizer removes active content" {
    for ([_][2][]const u8{
        .{ "<script>alert(1)</script>ok", "ok" },
        .{ "<SCRIPT src=x></SCRIPT >ok", "ok" },
        .{ "<script>if (a</b) x()</script>ok", "ok" },
        .{ "<style>p{}</style>ok", "ok" },
        .{ "<iframe src=\"x\"></iframe>ok", "ok" },
        .{ "<textarea><script>x</script></textarea>ok", "ok" },
        .{ "<svg><script>alert(1)</script><a href=\"javascript:x\">y</a></svg>ok", "ok" },
        .{ "<math><mi>x</mi></math>ok", "ok" },
        .{ "<p onclick=\"x()\" onmouseover=y>t</p>", "<p>t</p>" },
        .{ "<a href=\"javascript:alert(1)\">x</a>", "<a>x</a>" },
        .{ "<a href=\"JaVaScRiPt:alert(1)\">x</a>", "<a>x</a>" },
        .{ "<a href=\"&#106;avascript:alert(1)\">x</a>", "<a>x</a>" },
        .{ "<a href=\"&#x6A;avascript&#58;alert(1)\">x</a>", "<a>x</a>" },
        .{ "<a href=\"jav&#x61script:alert(1)\">x</a>", "<a>x</a>" },
        .{ "<a href=\"java\tscript:alert(1)\">x</a>", "<a>x</a>" },
        .{ "<a href=\"java\nscript:alert(1)\">x</a>", "<a>x</a>" },
        .{ "<a href=\" \x01javascript:alert(1)\">x</a>", "<a>x</a>" },
        .{ "<a href=\"javascript&colon;alert(1)\">x</a>", "<a>x</a>" },
        .{ "<a href=javascript:alert(1)>x</a>", "<a>x</a>" },
        .{ "<a href=\"vbscript:x\">x</a>", "<a>x</a>" },
        .{ "<a href=\"data:text/html,x\">x</a>", "<a>x</a>" },
        .{ "<img src=\"data:image/png;base64,AAAA\">", "<img>" },
        .{ "<img src=\"mailto:a@b.example\">", "<img>" },
        .{ "<img src=x onerror=alert(1)>", "<img src=\"x\">" },
        .{ "<img src=\"https://x.example/y.png\" srcset=\"javascript:x\">", "<img src=\"https://x.example/y.png\">" },
        .{ "<a href=\"https://x.example\" target=\"_blank\" style=\"x\">x</a>", "<a href=\"https://x.example\">x</a>" },
        .{ "<!-- <script>x</script> -->ok", "ok" },
        .{ "<!--unclosed <script>alert(1)</script>", "" },
        .{ "<![CDATA[<script>x</script>]]>ok", "x]]&gt;ok" },
        .{ "<!doctype html><p>a</p>", "<p>a</p>" },
        .{ "<?xml x?>ok", "ok" },
        .{ "<p>1</script>2</p>", "<p>12</p>" },
        .{ "<scr<script>ipt>alert(1)</script>", "ipt&gt;alert(1)" },
        .{ "<a href=\"x", "" },
        .{ "<p title='a\"b' class=x>t</p>", "<p>t</p>" },
        .{ "<a title='\"><script>x</script>'>t</a>", "<a title=\"&quot;&gt;&lt;script&gt;x&lt;/script&gt;\">t</a>" },
    }) |case| try expectClean(case[0], case[1]);
}

test "sanitizer balances and bounds nesting" {
    try expectClean("<p><strong>open", "<p><strong>open</strong></p>");
    try expectClean("<b><i>x</b>y</i>", "<b><i>x</i></b>y");
    try expectClean("</p>text", "text");
    var input: std.Io.Writer.Allocating = .init(t.allocator);
    defer input.deinit();
    var expected: std.Io.Writer.Allocating = .init(t.allocator);
    defer expected.deinit();
    for (0..40) |_| try input.writer.writeAll("<em>");
    try input.writer.writeAll("deep");
    for (0..32) |_| try expected.writer.writeAll("<em>");
    try expected.writer.writeAll("deep");
    for (0..32) |_| try expected.writer.writeAll("</em>");
    try expectClean(input.written(), expected.written());
}

test "sanitizer extracts searchable text" {
    var html: std.Io.Writer.Allocating = .init(t.allocator);
    defer html.deinit();
    var text: std.Io.Writer.Allocating = .init(t.allocator);
    defer text.deinit();
    try b.html.sanitize(&html.writer, &text.writer, "<h2>Title</h2>\n<p>Hello&nbsp;<b>world</b>  again</p><script>hidden</script><p>a\x01b<br>c</p>");
    try t.expectEqualStrings("Title Hello\u{a0}world again ab c", text.written());
}
