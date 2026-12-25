const std = @import("std");
const bazig = @import("bazig");
const i18n = @import("bazig_i18n");
const view = @import("bazig_view");
const App = @import("app.zig").App;

pub const Area = enum { public, editor };
pub const Lang = i18n.Translator(@import("lang").catalog);
pub const Message = i18n.Message;
pub const lang: Lang = .{};

pub fn translations(ctx: *const bazig.Context) Lang.Bound {
    return lang.bind(lang.select(ctx, .{}));
}

/// The model, buffer and all referenced slices stay valid through this synchronous call.
pub fn render(
    ctx: *bazig.Context,
    comptime Page: type,
    t: Lang.Bound,
    title: anytype,
    area: Area,
    scripts: bool,
    model: anytype,
) !void {
    const app = try ctx.service(App);
    var href_buf: [256]u8 = undefined;
    const stylesheet = try app.assets.stylesheet(&href_buf);
    var tags_buf: [4096]u8 = undefined;
    var tags: view.TrustedHtml = view.trusted("");
    if (scripts) {
        var writer = std.Io.Writer.fixed(&tags_buf);
        try app.assets.editorTags(&writer);
        tags = view.trusted(writer.buffered());
    }
    var buffer: [8192]u8 = undefined;
    try view.stream(ctx, @import("journal_layout"), .{
        .t = t,
        .title = title,
        .editor = area == .editor,
        .stylesheet = stylesheet,
        .editor_tags = tags,
        .slot = view.component(Page, model),
    }, &buffer);
}

pub fn notFound(ctx: *bazig.Context) !void {
    ctx.status = .not_found;
    const t = translations(ctx);
    try render(ctx, @import("journal_not_found"), t, t.text("journal.not_found.title"), .public, false, .{ .t = t });
}

/// Bazig sends its plain text when an error hook replies nothing.
pub fn unanswered(ctx: *bazig.Context) !void {
    if (ctx.status == .not_found) try notFound(ctx);
}

/// YYYY-MM-DD in UTC, allocated in `allocator` (normally request storage).
pub fn dateAlloc(allocator: std.mem.Allocator, seconds: ?i64) !?[]const u8 {
    const at = seconds orelse return null;
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(at, 0)) };
    const day = epoch.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    return try std.fmt.allocPrint(allocator, "{d}-{d:0>2}-{d:0>2}", .{ day.year, month.month.numeric(), month.day_index + 1 });
}

pub fn plain(message: Message, buffer: []u8) []const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    message.format(&writer) catch return "";
    return writer.buffered();
}

/// Allocated strings are request-owned.
pub const Pager = struct {
    show: bool = false,
    prev_href: ?[]const u8 = null,
    next_href: ?[]const u8 = null,
};

pub fn pager(allocator: std.mem.Allocator, path: []const u8, query: []const u8, page: u32, more: bool) !Pager {
    if (page == 1 and !more) return .{};
    return .{
        .show = true,
        .prev_href = if (page > 1) try pageHref(allocator, path, query, page - 1) else null,
        .next_href = if (more) try pageHref(allocator, path, query, page + 1) else null,
    };
}

fn pageHref(allocator: std.mem.Allocator, path: []const u8, query: []const u8, page: u32) ![]const u8 {
    if (page == 1) {
        return if (query.len > 0) try std.fmt.allocPrint(allocator, "{s}?{s}", .{ path, query }) else try allocator.dupe(u8, path);
    }
    if (query.len > 0) return try std.fmt.allocPrint(allocator, "{s}?{s}&page={d}", .{ path, query, page });
    return try std.fmt.allocPrint(allocator, "{s}?page={d}", .{ path, page });
}

pub fn urlEncode(out: *std.Io.Writer, value: []const u8) !void {
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~", c) != null) {
            try out.writeByte(c);
        } else try out.print("%{X:0>2}", .{c});
    }
}

/// Escape a search snippet and turn SQLite's 0x01 and 0x02 markers into balanced `<mark>`
/// tags. The returned slice is allocated in `allocator` (normally request storage).
pub fn snippetAlloc(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    var open = false;
    var start: usize = 0;
    for (text, 0..) |c, i| {
        if (c != 1 and c != 2) continue;
        try out.writer.print("{f}", .{bazig.escape(text[start..i])});
        start = i + 1;
        if (c == 1 and !open) try out.writer.writeAll("<mark>");
        if (c == 2 and open) try out.writer.writeAll("</mark>");
        open = c == 1;
    }
    try out.writer.print("{f}", .{bazig.escape(text[start..])});
    if (open) try out.writer.writeAll("</mark>");
    return out.written();
}
