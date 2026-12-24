const b = @import("bazig");
const auth = @import("bazig_auth");

pub const private = false;
pub const App = struct {
    pool: @import("database").Pool,
    notifier: auth.Notifier,
    secure: bool,
    roles: bool,
};

pub fn register(app: *b.Application) !void {
    try app.named(.GET, "/", "home", home);
    try @import("controllers/notes.zig").register(app);
}

fn home(ctx: *b.Context) !void {
    try ctx.redirect("/notes");
}
