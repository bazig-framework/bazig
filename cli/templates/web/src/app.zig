const bazig = @import("bazig");
const db = @import("bazig_sqlite");

/// It outlives the server.
pub const App = struct {
    pool: db.Pool,
    browser: db.auth.Browser,

    pub fn borrow(ctx: *bazig.Context) !struct { *App, db.Connection } {
        const app = try ctx.service(App);
        return .{ app, try app.pool.acquire() };
    }
};
