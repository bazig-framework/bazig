const std = @import("std");
const Context = @import("bazig").Context;

/// Render the full page into request memory (`ctx.allocator()`) before sending, so errors mid-render
/// still reach `app.onError`. Raise `Config.scratch_bytes` for large pages, or use `stream` when
/// pages should flush incrementally.
pub fn render(ctx: *Context, comptime Page: type, model: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(ctx.allocator());
    try Page.render(&out.writer, model);
    try ctx.html(out.written());
}

/// Render the full page into request memory and compress according to `Accept-Encoding`.
/// Only use on pages that do not combine secrets (such as CSRF tokens) with attacker-controlled
/// reflected text (BREACH).
pub fn renderCompressed(ctx: *Context, comptime Page: type, model: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(ctx.allocator());
    try Page.render(&out.writer, model);
    ctx.response.no_store = true;
    try ctx.sendCompressed(ctx.status, out.written(), "text/html; charset=utf-8");
}

/// A page larger than the buffer returns error.PageTooLarge and leaves the handler free to reply.
/// The model and buffer are borrowed for this call. This helper allocates nothing.
pub fn respond(ctx: *Context, comptime Page: type, model: anytype, buffer: []u8) !void {
    var out = std.Io.Writer.fixed(buffer);
    Page.render(&out, model) catch |err| {
        if (@as(anyerror, err) == error.WriteFailed) return error.PageTooLarge;
        return err;
    };
    try ctx.html(out.buffered());
}

/// The model and buffer are borrowed for this call. This helper allocates nothing.
pub fn stream(ctx: *Context, comptime Page: type, model: anytype, buffer: []u8) !void {
    var body = try ctx.beginHtml(buffer);
    try Page.render(&body.writer, model);
    try body.end();
}
