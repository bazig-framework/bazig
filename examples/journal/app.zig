const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_sqlite");
const asset_state = @import("assets.zig");

/// It outlives the server.
pub const App = struct {
    pool: db.Pool,
    browser: db.auth.Browser,
    /// Open for the application's lifetime.
    media_dir: std.Io.Dir,
    assets: asset_state.Assets,

    /// Journal's request limits: article bodies up to 256 KiB, sanitized in request storage.
    pub fn config(base: bazig.Config) bazig.Config {
        var result = base;
        result.body_bytes = 256 * 1024;
        result.scratch_bytes = 1024 * 1024;
        return result;
    }

    pub fn borrow(ctx: *bazig.Context) !struct { *App, db.Connection } {
        const app = try ctx.service(App);
        return .{ app, try app.pool.acquire() };
    }
};

/// A signed-in editor with a borrowed connection. Call `release` when done.
pub const Editor = struct {
    app: *App,
    conn: db.Connection,
    session: db.auth.Session,

    pub fn release(editor: Editor) void {
        editor.app.pool.release(editor.conn);
    }

    pub fn get(ctx: *bazig.Context) !?Editor {
        const app, const conn = try App.borrow(ctx);
        errdefer app.pool.release(conn);
        const session = try app.browser.requireUserSession(ctx, conn) orelse {
            app.pool.release(conn);
            return null;
        };
        return .{ .app = app, .conn = conn, .session = session };
    }

    /// For POST handlers: the decoded form and the editor, or null after replying with a
    /// redirect, 400, 415 or 403 for a forged token.
    pub fn submit(ctx: *bazig.Context) !?struct { Editor, bazig.Form } {
        const form = try ctx.form() orelse return null;
        const editor = try get(ctx) orelse return null;
        errdefer editor.release();
        if (!try editor.app.browser.verifyCsrf(ctx, editor.session, form)) {
            editor.release();
            return null;
        }
        return .{ editor, form };
    }
};
