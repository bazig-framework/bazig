const bazig = @import("bazig");
const i18n = @import("bazig_i18n");
const view = @import("bazig_view");
const Lang = i18n.Translator(@import("lang").catalog);
const lang: Lang = .{};

pub fn translations(ctx: *bazig.Context) Lang.Bound {
    return lang.bind(lang.select(ctx, .{}));
}

/// The model and all borrowed fields live through this synchronous render.
pub fn render(ctx: *bazig.Context, comptime Page: type, comptime title: []const u8, model: anytype) !void {
    var buffer: [4096]u8 = undefined;
    try view.stream(ctx, @import("layout"), .{
        .t = model.t,
        .title = model.t.text(title),
        .slot = view.component(Page, model),
    }, &buffer);
}
