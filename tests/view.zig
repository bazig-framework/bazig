const std = @import("std");
const page = @import("page");
const view = @import("bazig_view");
const layout = @import("layout");
const link = @import("link");
const control_flow = @import("control_flow");
const rich = @import("rich");
const mail = @import("bazig_mail");

test "layouts render typed default and named slots to the same writer" {
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    const header = view.component(link, .{ .href = "/?q=a&b", .title = "Go\"", .text = "<home>" });
    try layout.render(&out, .{ .header = header, .slot = view.trusted("<p>Body</p>") });
    try std.testing.expect(std.mem.startsWith(u8, out.buffered(), "<header><a href=\"/?q=a&amp;b\" title=\"Go&quot;\">&lt;home&gt;</a>"));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trim(u8, out.buffered(), "\r\n"), "</header><main><p>Body</p></main>"));
    out = .fixed(&buf);
    try layout.render(&out, .{ .header = "", .slot = "" });
    try std.testing.expectEqualStrings("<header></header><main></main>", std.mem.trim(u8, out.buffered(), "\r\n"));
}

test "mail renders a compiled template and propagates invalid link errors" {
    const Message = struct {
        href: []const u8,
        pub const id = "mail.link";
        pub fn subject(_: @This(), w: *std.Io.Writer) !void {
            try w.writeAll("News");
        }
        pub fn html(m: @This(), w: *std.Io.Writer) !void {
            try link.render(w, .{ .href = m.href, .title = "News", .text = "<read>" });
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fake = mail.Fake.init(std.testing.allocator, .{});
    defer fake.deinit();
    const sender = mail.Mailer{ .transport = fake.transport(), .from = .{ .email = "from@example.test" } };
    const env = mail.Envelope{ .to = &.{.{ .email = "to@example.test" }} };
    const msg = try sender.render(arena.allocator(), Message{ .href = "https://example.test" }, env);
    try std.testing.expect(std.mem.find(u8, msg.html.?, "&lt;read&gt;") != null);
    try std.testing.expectError(error.InvalidUrl, sender.render(arena.allocator(), Message{ .href = "invalid scheme:" }, env));
}

const Model = struct {
    title: []const u8,
    user: ?ModelUser,
    items: []const []const u8,
};

test "compiled page renders named and anonymous models" {
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    const model: Model = .{ .title = "News", .user = .{ .name = "Ana" }, .items = &.{ "a", "b" } };
    try page.render(&out, model);
    try std.testing.expectEqualStrings("<h1>News</h1><p>Ana</p><li>a</li><li>b</li>", std.mem.trim(u8, out.buffered(), "\r\n"));
    out = .fixed(&buf);
    try page.render(&out, .{ .title = "Empty", .user = @as(?ModelUser, null), .items = @as([]const []const u8, &.{}) });
    try std.testing.expectEqualStrings("<h1>Empty</h1>", std.mem.trim(u8, out.buffered(), "\r\n"));
}

const ModelUser = struct { name: []const u8 };

test "a partial binds a loop item and calls its helpers" {
    const Row = struct {
        name: []const u8,
        pub fn label(self: @This()) []const u8 {
            return self.name;
        }
        pub fn suffix(_: @This(), text: []const u8) []const u8 {
            return if (std.mem.eql(u8, text, "one")) "first!" else text;
        }
    };
    const rows = [_]Row{.{ .name = "one" }};
    var buf: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    const listing = @import("listing");
    var model: struct { visible: bool, total: u32, items: []const Row } = .{ .visible = true, .total = 1, .items = &rows };
    try listing.render(&out, model);
    try std.testing.expectEqualStrings("<b>first!</b>", std.mem.trim(u8, out.buffered(), "\r\n"));
    out = .fixed(&buf);
    model.visible = false;
    try listing.render(&out, model);
    try std.testing.expectEqualStrings("empty", std.mem.trim(u8, out.buffered(), "\r\n"));
}

test "interpolations escape text and propagate writer failure" {
    var buf: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    const model = Model{ .title = "<news & \"updates\">", .user = null, .items = &.{} };
    try page.render(&out, model);
    try std.testing.expectEqualStrings("<h1>&lt;news &amp; &quot;updates&quot;&gt;</h1>", std.mem.trim(u8, out.buffered(), "\r\n"));
    out = .fixed(buf[0..5]);
    try std.testing.expectError(error.WriteFailed, page.render(&out, model));
}

test "else if, slice len, loop index and for-else render cleanly" {
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    const items: []const []const u8 = &.{ "cat", "dog" };
    try control_flow.render(&out, .{ .kind = @as(u8, 1), .items = items });
    try std.testing.expectEqualStrings("one|2|[0:cat][1:dog]", std.mem.trim(u8, out.buffered(), "\r\n"));

    out = .fixed(&buf);
    const empty: []const []const u8 = &.{};
    try control_flow.render(&out, .{ .kind = @as(u8, 2), .items = empty });
    try std.testing.expectEqualStrings("two|0|none", std.mem.trim(u8, out.buffered(), "\r\n"));

    out = .fixed(&buf);
    try control_flow.render(&out, .{ .kind = @as(u8, 9), .items = empty });
    try std.testing.expectEqualStrings("other|0|none", std.mem.trim(u8, out.buffered(), "\r\n"));
}

test "an empty first path segment cannot turn a link into another host" {
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    const root_link = @import("root_link");
    try std.testing.expectError(error.InvalidUrl, root_link.render(&out, .{ .team = @as([]const u8, ""), .page = @as([]const u8, "evil.example") }));
    out = .fixed(&buf);
    try root_link.render(&out, .{ .team = @as(u32, 7), .page = @as([]const u8, "") });
    try std.testing.expectEqualStrings("<a href=\"/7/\">go</a><a href=\"/7\">team</a>", std.mem.trim(u8, out.buffered(), "\r\n"));
}

test "rich templates support prefix URLs, srcset, social tags, conditional attrs and popovertarget" {
    var buf: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try rich.render(&out, .{
        .head = view.Head{ .title = "Item", .canonical = "https://app.example/items/1" },
        .author = "Ana",
        .canon = "https://app.example/items/1",
        .slug = "a/b c",
        .id = @as(i64, 7),
        .srcset = "/p/1-480.webp 480w, /p/1-960.webp 960w",
        .sizes = "(max-width: 600px) 100vw, 480px",
        .photo = view.Image{
            .src = "/p/1-960.webp",
            .alt = "Cat & dog",
            .variants = &.{
                .{ .url = "/p/1-480.webp", .width = 480 },
                .{ .url = "/p/1-960.webp", .width = 960 },
            },
            .sizes = "(max-width: 600px) 100vw, 480px",
            .width = 960,
            .height = 640,
            .class = "photo",
        },
        .pos_x = @as(f64, 42.5),
        .pos_y = @as(i32, 18),
        .alpha = @as(f64, 0.75),
        .a_sel = true,
        .b_sel = false,
        .list_id = "breeds",
        .pop = "menu-1",
        .form_id = "edit-form",
    });
    const html = out.buffered();
    try std.testing.expect(std.mem.find(u8, html, "<title>Item</title>") != null);
    try std.testing.expect(std.mem.find(u8, html, "<meta name=\"author\" content=\"Ana\">") != null);
    try std.testing.expect(std.mem.find(u8, html, "<link rel=\"canonical\" href=\"https://app.example/items/1\">") != null);
    try std.testing.expect(std.mem.find(u8, html, "href=\"/people/a%2Fb%20c/posts/7\"") != null);
    try std.testing.expect(std.mem.find(u8, html, "srcset=\"/p/1-480.webp 480w, /p/1-960.webp 960w\"") != null);
    try std.testing.expect(std.mem.find(u8, html, "<img src=\"/p/1-960.webp\" alt=\"Cat &amp; dog\" srcset=\"/p/1-480.webp 480w, /p/1-960.webp 960w\" sizes=\"(max-width: 600px) 100vw, 480px\" width=\"960\" height=\"640\" class=\"photo\" loading=\"lazy\" decoding=\"async\">") != null);
    try std.testing.expect(std.mem.find(u8, html, "<div style=\"left: 42.5%; top: 18%; opacity: 0.75\">pin</div>") != null);
    try std.testing.expect(std.mem.find(u8, html, "<option value=\"a\" selected>A</option><option value=\"b\">B</option>") != null);
    try std.testing.expect(std.mem.find(u8, html, "<input type=\"checkbox\" checked list=\"breeds\">") != null);
    try std.testing.expect(std.mem.find(u8, html, "<button popovertarget=\"menu-1\" form=\"edit-form\">ok</button>") != null);
}
