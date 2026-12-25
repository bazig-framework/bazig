//! Never show request data here: the path, headers and body may hold secrets.
const std = @import("std");
const Context = @import("context.zig");
const escape = @import("forms.zig").escape;

pub fn failure(ctx: *Context, err: anyerror) !void {
    ctx.status = .internal_server_error;
    const accept = ctx.header("accept") orelse "";
    if (!std.ascii.startsWithIgnoreCase(accept, "text/html")) {
        return ctx.json(.{ .request_id = ctx.request_id, .route = ctx.route.pattern, .@"error" = @errorName(err) });
    }

    var buffer: [1024]u8 = undefined;
    var stream = try ctx.response.begin(ctx.status, "text/html; charset=utf-8", &buffer);
    const out = &stream.writer;
    try out.writeAll(
        \\<!doctype html><html lang="en"><meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width,initial-scale=1">
        \\<title>Bazig · Request failed</title>
        \\<style>
        \\body{margin:12vh auto;padding:0 6vw;max-width:48rem;background:#14181a;color:#f7f4ed;font:1rem/1.6 system-ui}
        \\header,code{font:1rem/1.6 monospace;color:#ffbb66}
        \\h1{font-size:clamp(2rem,6vw,4rem);line-height:1.1;letter-spacing:-.035em}
        \\main{overflow-wrap:anywhere}footer{border-top:1px solid #42494c;padding-top:1rem;margin-top:3rem;color:#bec9cc}
        \\</style><main><header>BAZIG / DEVELOPMENT · 500</header><h1>
    );
    try out.print("{f}</h1><code>{s} {f}</code>", .{ escape(@errorName(err)), @tagName(ctx.method), escape(ctx.route.pattern) });
    try out.print("<footer>Find request #{d} in the application log.</footer></main></html>", .{ctx.request_id});
    try stream.end();
}
