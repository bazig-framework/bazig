const std = @import("std");
const b = @import("bazig");
const auth = @import("bazig_auth");
const controllers = @import("controllers.zig");

pub const App = struct {
    pool: @import("database").Pool,
    notifier: auth.Notifier,
    mail: ?*const @import("bazig_notifications").Identity = null,
    secure: bool,
    roles: bool,
    limiter: auth.RateLimiter(512) = .{},
    clients: auth.RateLimiter(512) = .{ .limit = 20 },
};

pub fn register(app: *b.Application) !void {
    if (comptime @import("database").registration_open) {
        try app.named(.GET, "/register", "register.form", controllers.page);
        try app.named(.POST, "/register", "register", controllers.submit);
    }
    inline for (.{ "login", "verify", "forgot", "reset" }) |name| {
        try app.named(.GET, "/" ++ name, name ++ ".form", controllers.page);
        try app.named(.POST, "/" ++ name, name, controllers.submit);
    }
    try app.named(.GET, "/", "account", controllers.page);
    try app.named(.GET, "/admin", "admin", controllers.page);
    try app.named(.POST, "/resend", "verify.resend", controllers.submit);
    try app.named(.POST, "/logout", "logout", controllers.submit);
    try app.named(.POST, "/tokens", "tokens.create", controllers.submit);
    try app.named(.POST, "/tokens/revoke", "tokens.revoke", controllers.submit);
    try app.named(.POST, "/tokens/revoke-all", "tokens.clear", controllers.submit);
    try app.named(.GET, "/api/me", "api.me", controllers.api);
    try app.named(.GET, "/api/export", "api.export", controllers.api);
}
