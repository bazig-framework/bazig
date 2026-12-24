const std = @import("std");
const bazig = @import("bazig");
const App = @import("../app.zig").App;
const Editor = @import("../app.zig").Editor;
const layout = @import("../layout.zig");
const media = @import("../models/media.zig");

const Failure = enum {
    choose_image,
    too_large,
    invalid_format,

    fn message(self: Failure, t: layout.Lang.Bound) layout.Message {
        return switch (self) {
            .choose_image => t.text("journal.media.choose"),
            .too_large => t.text("journal.media.too_large"),
            .invalid_format => t.text("journal.media.invalid"),
        };
    }
};

const MediaRow = struct {
    src: []const u8,
    label: []const u8,
    delete_href: []const u8,
};

fn wantsJson(ctx: *const bazig.Context) bool {
    const accept = ctx.header("accept") orelse return false;
    return std.mem.find(u8, accept, "application/json") != null;
}

pub fn show(ctx: *bazig.Context) !void {
    const name = ctx.param("name").?;
    const content_type = media.typeOf(name) orelse return layout.notFound(ctx);
    const app = try ctx.service(App);
    if (!try ctx.sendFile(app.media_dir, name, content_type, "public, max-age=31536000, immutable")) return layout.notFound(ctx);
}

pub fn index(ctx: *bazig.Context) !void {
    const editor = try Editor.get(ctx) orelse return;
    defer editor.release();
    try page(ctx, editor, null);
}

pub fn store(ctx: *bazig.Context) !void {
    const editor = try Editor.get(ctx) orelse return;
    defer editor.release();
    const upload = ctx.upload orelse return reject(ctx, editor, .choose_image);
    if (!try editor.app.browser.verifyCsrf(ctx, editor.session, upload.form)) return;
    const file = if (upload.file) |*file| file else return reject(ctx, editor, .choose_image);
    if (file.size > media.max_bytes) return reject(ctx, editor, .too_large);
    var head: [12]u8 = undefined;
    const format = media.sniff(try file.head(ctx.io, &head)) orelse return reject(ctx, editor, .invalid_format);
    var random: [16]u8 = undefined;
    ctx.io.random(&random);
    const name = try std.fmt.allocPrint(ctx.allocator(), "{x}.{s}", .{ &random, format.extension });
    try file.keep(ctx.io, editor.app.media_dir, name);
    errdefer editor.app.media_dir.deleteFile(ctx.io, name) catch {};
    const original = if (std.unicode.utf8ValidateSlice(file.filename) and file.filename.len <= 255) file.filename else "image";
    try media.insert(editor.conn, name, original, format.content_type, file.size, editor.session.user_id, std.Io.Clock.real.now(ctx.io).toSeconds());
    if (wantsJson(ctx)) {
        ctx.status = .created;
        return ctx.json(.{
            .src = try std.fmt.allocPrint(ctx.allocator(), "/media/{s}", .{name}),
            .name = original,
        });
    }
    try ctx.redirect("/admin/media");
}

pub fn destroy(ctx: *bazig.Context) !void {
    const editor, _ = try Editor.submit(ctx) orelse return;
    defer editor.release();
    const id = std.fmt.parseInt(i64, ctx.param("id").?, 10) catch return layout.notFound(ctx);
    var buffer: [64]u8 = undefined;
    const name = try media.remove(editor.conn, id, &buffer) orelse return layout.notFound(ctx);
    editor.app.media_dir.deleteFile(ctx.io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try ctx.redirect("/admin/media");
}

fn reject(ctx: *bazig.Context, editor: Editor, failure: Failure) !void {
    const t = layout.translations(ctx);
    const message = failure.message(t);
    ctx.status = .unprocessable_entity;
    if (wantsJson(ctx)) {
        var buffer: [256]u8 = undefined;
        return ctx.json(.{ .message = layout.plain(message, &buffer) });
    }
    try page(ctx, editor, failure);
}

fn page(ctx: *bazig.Context, editor: Editor, failure: ?Failure) !void {
    const t = layout.translations(ctx);
    const allocator = ctx.allocator();
    const failure_message: ?layout.Message = if (failure) |why| why.message(t) else null;
    var rows: std.ArrayList(MediaRow) = .empty;
    {
        var list = try media.all(editor.conn);
        defer list.deinit();
        while (try list.next()) |item| try rows.append(allocator, .{
            .src = try std.fmt.allocPrint(allocator, "/media/{s}", .{item.name}),
            .label = try allocator.dupe(u8, item.original_name),
            .delete_href = try std.fmt.allocPrint(allocator, "/admin/media/{d}/delete", .{item.id}),
        });
    }
    try layout.render(ctx, @import("journal_admin_media"), t, t.text("journal.media.title"), .editor, false, .{
        .t = t,
        .csrf = &editor.session.csrf,
        .items = rows.items,
        .failure = failure_message,
    });
}
