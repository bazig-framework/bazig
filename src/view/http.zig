const std = @import("std");
const Context = @import("bazig").Context;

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
