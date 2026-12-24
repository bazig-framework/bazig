const std = @import("std");
const bazig = @import("bazig");
const openapi = @import("bazig_openapi");

pub const version = "1.88.1";
const script = @embedFile("scalar.js");

pub const Options = struct {
    path: []const u8 = "/docs",
    spec: []const u8 = "/openapi.json",
    title: []const u8 = "API reference",
    expose: openapi.Exposure = .development,
};

pub const content_security_policy = "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; " ++
    "img-src 'self' data:; font-src 'self' data:; connect-src 'self'; worker-src 'self' blob:; " ++
    "base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

const configuration =
    \\{"telemetry":false,"agent":{"disabled":true},"mcp":{"disabled":true},"showDeveloperTools":"never"}
;

pub fn register(app: *bazig.Application, comptime options: Options) !bool {
    if (options.expose == .development and !app.config.development) return false;
    const script_path = options.path ++ "/scalar-" ++ version ++ ".js";
    const page = comptime "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" ++
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<link rel=\"icon\" href=\"data:,\">\n<title>" ++ escape(options.title) ++ "</title>\n</head>\n<body>\n" ++
        "<script id=\"api-reference\" type=\"application/json\" data-url=\"" ++ escape(options.spec) ++
        "\" data-configuration=\"" ++ escape(configuration) ++ "\"></script>\n" ++
        "<script src=\"" ++ escape(script_path) ++ "\"></script>\n</body>\n</html>\n";
    try app.get(options.path, struct {
        fn handle(ctx: *bazig.Context) anyerror!void {
            ctx.response.content_security_policy = content_security_policy;
            try ctx.response.sendAs(.ok, page, "text/html; charset=utf-8", null);
        }
    }.handle);
    try app.get(script_path, struct {
        fn handle(ctx: *bazig.Context) anyerror!void {
            try ctx.response.sendAsset(script, "text/javascript; charset=utf-8", "public, max-age=31536000, immutable", "\"scalar-" ++ version ++ "\"");
        }
    }.handle);
    return true;
}

fn escape(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000 + text.len * 100);
        var out: []const u8 = "";
        for (text) |c| out = out ++ switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => &[_]u8{c},
        };
        return out;
    }
}
