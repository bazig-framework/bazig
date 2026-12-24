const std = @import("std");
const page = @import("page");
const view = @import("bazig_view");
const layout = @import("layout");
const link = @import("link");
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
