const std = @import("std");
const bazig = @import("bazig");
const App = @import("app.zig").App;
const Public = @import("controllers/public.zig");
const Session = @import("controllers/session.zig");
const Articles = @import("controllers/admin_articles.zig");
const Categories = @import("controllers/admin_categories.zig");
const Media = @import("controllers/media.zig");
const Health = @import("controllers/health.zig");
const media = @import("models/media.zig");
const layout = @import("layout.zig");

fn serveStylesheet(ctx: *bazig.Context) !void {
    const app = try ctx.service(App);
    try app.assets.mount.serve(ctx);
}

fn serveEditorAsset(ctx: *bazig.Context) !void {
    const app = try ctx.service(App);
    if (app.assets.editor) |*editor| return editor.mount.serve(ctx);
    ctx.status = .not_found;
    return ctx.text("Not found");
}

pub fn register(app: *bazig.Application, state: *App, media_path: []const u8) !void {
    try state.assets.register(app, serveStylesheet, serveEditorAsset);
    try app.onError(layout.unanswered);

    try app.named(.GET, "/", "home", Public.home);
    try app.named(.GET, "/articles/:slug", "articles.show", Public.article);
    try app.named(.GET, "/categories/:slug", "categories.show", Public.category);
    try app.named(.GET, "/search", "search", Public.search);
    try app.named(.GET, "/media/:name", "media.show", Media.show);
    try app.named(.GET, "/health/live", "health.live", Health.live);
    try app.named(.GET, "/health/ready", "health.ready", Health.ready);

    try app.named(.GET, "/login", "session.create", Session.create);
    try app.named(.POST, "/login", "session.store", Session.store);
    try app.named(.POST, "/logout", "session.destroy", Session.destroy);

    const admin = try app.group("/admin");
    try app.named(.GET, "/admin", "admin.articles.index", Articles.index);
    try admin.named(.GET, "/articles/new", "admin.articles.create", Articles.create);
    try admin.named(.POST, "/articles", "admin.articles.store", Articles.store);
    try admin.named(.GET, "/articles/:id/edit", "admin.articles.edit", Articles.edit);
    try admin.named(.POST, "/articles/:id", "admin.articles.update", Articles.update);
    try admin.named(.GET, "/articles/:id/preview", "admin.articles.preview", Articles.preview);
    try admin.named(.POST, "/articles/:id/publish", "admin.articles.publish", Articles.publish);
    try admin.named(.POST, "/articles/:id/unpublish", "admin.articles.unpublish", Articles.unpublish);
    try admin.named(.POST, "/articles/:id/delete", "admin.articles.destroy", Articles.destroy);
    try admin.named(.GET, "/categories", "admin.categories.index", Categories.index);
    try admin.named(.POST, "/categories", "admin.categories.store", Categories.store);
    try admin.named(.POST, "/categories/:id/delete", "admin.categories.destroy", Categories.destroy);
    try admin.named(.GET, "/media", "admin.media.index", Media.index);
    const uploads = try std.fs.path.join(app.gpa, &.{ media_path, ".uploads" });
    defer app.gpa.free(uploads);
    try app.upload(.POST, "/admin/media", "admin.media.store", .{ .max_bytes = media.max_bytes + 64 * 1024, .temp_dir = uploads }, Media.store);
    try admin.named(.POST, "/media/:id/delete", "admin.media.destroy", Media.destroy);
}
