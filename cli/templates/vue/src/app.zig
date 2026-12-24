const std = @import("std");
const bazig = @import("bazig");
const assets = @import("bazig_assets");
const i18n = @import("bazig_i18n");
const inertia = @import("bazig_inertia");
const lang_catalog = @import("lang").catalog;
const pages = @import("pages.zig");

pub const Lang = i18n.Translator(lang_catalog);
pub const lang: Lang = .{};

pub const max_tasks = 256;

const NewTask = struct {
    title: []const u8,
    details: []const u8 = "",

    pub const rules = .{
        .title = .{ .required = true, .min = 3, .max = 80 },
        .details = .{ .max = 280 },
    };
};

const LocaleSwitch = struct {
    locale: []const u8,
    redirect: []const u8 = "/settings",

    pub const rules = .{
        .locale = .{ .required = true, .max = 35 },
        .redirect = .{ .max = 256 },
    };
};

const StoredTask = struct {
    id: u32,
    title: []u8,
    details: []u8,
    done: bool,
};

/// Bounded thread-safe in-memory task store owned with `gpa` until `deinit`.
pub const Store = struct {
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    next_id: u32 = 1,
    reload_seq: u32 = 0,
    items: std.ArrayList(StoredTask) = .empty,

    pub fn init(gpa: std.mem.Allocator) !Store {
        var self: Store = .{ .gpa = gpa };
        errdefer self.deinit();
        try self.pushLocked("Inspect generated page props", "Run zig build types after editing src/pages.zig.", false);
        try self.pushLocked("Try partial reloads and flash", "Create or toggle a task to follow a 303 redirect.", true);
        return self;
    }

    pub fn deinit(self: *Store) void {
        for (self.items.items) |item| {
            self.gpa.free(item.title);
            self.gpa.free(item.details);
        }
        self.items.deinit(self.gpa);
        self.* = undefined;
    }

    fn pushLocked(self: *Store, title: []const u8, details: []const u8, done: bool) !void {
        if (self.items.items.len >= max_tasks) return error.StoreFull;
        const owned_title = try self.gpa.dupe(u8, title);
        errdefer self.gpa.free(owned_title);
        const owned_details = try self.gpa.dupe(u8, details);
        errdefer self.gpa.free(owned_details);
        const id = self.next_id;
        self.next_id += 1;
        try self.items.append(self.gpa, .{
            .id = id,
            .title = owned_title,
            .details = owned_details,
            .done = done,
        });
    }

    pub fn count(self: *Store, io: std.Io) u32 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return @intCast(self.items.items.len);
    }

    pub fn openCount(self: *Store, io: std.Io) struct { open: u32, seq: u32 } {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var open: u32 = 0;
        for (self.items.items) |item| if (!item.done) {
            open += 1;
        };
        self.reload_seq += 1;
        return .{ .open = open, .seq = self.reload_seq };
    }

    pub fn list(self: *Store, io: std.Io, arena: std.mem.Allocator) ![]pages.Task {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const out = try arena.alloc(pages.Task, self.items.items.len);
        for (self.items.items, out) |item, *dst| {
            dst.* = .{
                .id = item.id,
                .title = try arena.dupe(u8, item.title),
                .details = try arena.dupe(u8, item.details),
                .done = item.done,
            };
        }
        return out;
    }

    pub fn create(self: *Store, io: std.Io, title: []const u8, details: []const u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.pushLocked(title, details, false);
    }

    pub fn toggle(self: *Store, io: std.Io, id: u32) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items) |*item| {
            if (item.id == id) {
                item.done = !item.done;
                return true;
            }
        }
        return false;
    }

    pub fn remove(self: *Store, io: std.Io, id: u32) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items, 0..) |item, i| {
            if (item.id == id) {
                self.gpa.free(item.title);
                self.gpa.free(item.details);
                _ = self.items.orderedRemove(i);
                return true;
            }
        }
        return false;
    }
};

pub const ProdAssets = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    build_dir: std.Io.Dir,
    manifest: assets.ViteManifest,
    mount: assets.ViteMount = undefined,
    version_buf: [16]u8 = undefined,

    pub fn open(gpa: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir, sub_path: []const u8) !?ProdAssets {
        var build_dir = root_dir.openDir(io, sub_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        errdefer build_dir.close(io);

        var manifest = assets.ViteManifest.load(gpa, io, build_dir, assets.ViteManifest.max_bytes) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        errdefer manifest.deinit();

        var self: ProdAssets = .{
            .gpa = gpa,
            .io = io,
            .build_dir = build_dir,
            .manifest = manifest,
        };
        const raw = build_dir.readFileAlloc(io, ".vite/manifest.json", gpa, .limited(assets.ViteManifest.max_bytes)) catch
            try build_dir.readFileAlloc(io, "manifest.json", gpa, .limited(assets.ViteManifest.max_bytes));
        defer gpa.free(raw);
        _ = inertia.assetVersion(raw, &self.version_buf);
        return self;
    }

    pub fn initMount(self: *ProdAssets) void {
        self.mount = .{
            .manifest = &self.manifest,
            .source = .{ .directory = .{ .dir = self.build_dir, .allocator = self.gpa } },
        };
    }

    pub fn deinit(self: *ProdAssets) void {
        self.manifest.deinit();
        self.build_dir.close(self.io);
        self.* = undefined;
    }
};

pub const State = struct {
    config: bazig.Config,
    store: Store,
    flash: inertia.FlashStore,
    prod: ?ProdAssets = null,
    vite_dev_url: ?[]u8 = null,
    version_override: ?[]u8 = null,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: bazig.Config, vite_url: ?[]const u8, version_override: ?[]const u8, mount_public: bool) !State {
        var store = try Store.init(gpa);
        errdefer store.deinit();
        var flash = inertia.FlashStore.init(gpa);
        errdefer flash.deinit();
        var prod = if (mount_public) try ProdAssets.open(gpa, io, std.Io.Dir.cwd(), "public/build") else null;
        errdefer if (prod) |*p| p.deinit();
        const owned_vite = if (vite_url) |u| if (u.len > 0) try gpa.dupe(u8, u) else null else null;
        errdefer if (owned_vite) |u| gpa.free(u);
        const owned_ver = if (version_override) |v| if (v.len > 0) try gpa.dupe(u8, v) else null else null;
        return .{
            .config = config,
            .store = store,
            .flash = flash,
            .prod = prod,
            .vite_dev_url = owned_vite,
            .version_override = owned_ver,
            .gpa = gpa,
        };
    }

    pub fn deinit(self: *State) void {
        if (self.version_override) |v| self.gpa.free(v);
        if (self.vite_dev_url) |u| self.gpa.free(u);
        if (self.prod) |*p| p.deinit();
        self.flash.deinit();
        self.store.deinit();
        self.* = undefined;
    }

    pub fn version(self: *const State) []const u8 {
        if (self.version_override) |v| return v;
        if (self.prod) |*p| return p.version_buf[0..];
        return "dev";
    }

    pub fn adapter(self: *const State) inertia.Adapter {
        return .{
            .version = self.version(),
            .root = renderRoot,
        };
    }
};

pub fn register(app: *bazig.Application, state: *State) !void {
    try app.provide(state);
    try app.named(.GET, "/", "home", homePage);
    try app.named(.GET, "/tasks", "tasks.index", tasksPage);
    try app.named(.POST, "/tasks", "tasks.store", tasksStore);
    try app.named(.PATCH, "/tasks/:id", "tasks.toggle", tasksToggle);
    try app.named(.DELETE, "/tasks/:id", "tasks.destroy", tasksDelete);
    try app.named(.GET, "/settings", "settings", settingsPage);
    try app.named(.POST, "/locale", "locale.update", updateLocale);

    if (state.prod) |*prod| {
        prod.initMount();
        try prod.mount.register(app, serveAsset);
    }
}

fn sharedProps(ctx: *const bazig.Context, flash: inertia.Flash) pages.SharedProps {
    const l = lang.select(ctx, .{});
    return .{
        .app_name = lang.t(l, "common.app.name", .{}).text,
        .locale = l.tag(),
        .dir = l.direction().slice(),
        .locales = lang_catalog.locales,
        .flash = .{
            .success = flash.success,
            .@"error" = flash.@"error",
            .info = flash.info,
        },
    };
}

fn renderRoot(ctx: *bazig.Context, out: *std.Io.Writer, page_json: []const u8) !void {
    const state = try ctx.service(State);
    const l = lang.select(ctx, .{});
    try out.print(
        \\<!doctype html>
        \\<html lang="{f}" dir="{s}">
        \\  <head>
        \\    <meta charset="UTF-8" />
        \\    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
        \\    <title>{f}</title>
        \\
    , .{ bazig.escape(l.tag()), l.direction().slice(), lang.t(l, "common.app.name", .{}) });

    const manifest_ptr: ?*const assets.ViteManifest = if (state.prod) |*p| &p.manifest else null;
    if (assets.Vite.init(state.config, manifest_ptr, state.vite_dev_url)) |vite| {
        try vite.tags(out, &.{"resources/js/app.ts"});
    } else |_| {}

    try out.writeAll("  </head>\n  <body>\n    ");
    try inertia.writeRootElement(out, "app", page_json);
    try out.writeAll("\n  </body>\n</html>\n");
}

fn homePage(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const consumed = try state.flash.take(ctx);
    const props: pages.HomeProps = .{
        .version = bazig.version,
        .task_count = state.store.count(ctx.io),
    };
    try state.adapter().render(ctx, "Home", props, .{
        .shared = sharedProps(ctx, consumed.flash),
        .errors = consumed.errors,
    });
}

fn tasksPage(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const consumed = try state.flash.take(ctx);
    const wants_tasks = inertia.wants(ctx, "Tasks", "tasks");
    const items: []const pages.Task = if (wants_tasks) try state.store.list(ctx.io, ctx.allocator()) else &.{};
    const counts = state.store.openCount(ctx.io);
    const props: pages.TasksProps = .{
        .tasks = items,
        .open_count = counts.open,
        .reload_seq = counts.seq,
    };
    try state.adapter().render(ctx, "Tasks", props, .{
        .shared = sharedProps(ctx, consumed.flash),
        .errors = consumed.errors,
    });
}

fn tasksStore(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const l = lang.select(ctx, .{});
    switch (try bazig.validation.body(ctx, NewTask)) {
        .valid => |input| {
            try state.store.create(ctx.io, input.title, input.details);
            try state.flash.putFlash(ctx, .{ .success = lang.t(l, "common.tasks.status.created", .{}).text });
            return ctx.redirect("/tasks");
        },
        .invalid => |issue| {
            const msg = try formatValidation(ctx.allocator(), l, issue);
            const field = if (issue.field.len > 0) issue.field else "title";
            try state.flash.putErrors(ctx, &.{.{ .field = field, .message = msg }});
            return ctx.redirect("/tasks");
        },
        .unsupported, .malformed => {
            const msg = try std.fmt.allocPrint(ctx.allocator(), "{f}", .{
                lang.t(l, "validation.invalid", .{ .field = lang.t(l, "validation.field.title", .{}).text }),
            });
            try state.flash.putErrors(ctx, &.{.{ .field = "title", .message = msg }});
            return ctx.redirect("/tasks");
        },
    }
}

fn tasksToggle(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const l = lang.select(ctx, .{});
    const id = std.fmt.parseUnsigned(u32, ctx.param("id") orelse "", 10) catch {
        try state.flash.putFlash(ctx, .{ .@"error" = lang.t(l, "common.tasks.not_found", .{}).text });
        return ctx.redirect("/tasks");
    };
    if (state.store.toggle(ctx.io, id)) {
        try state.flash.putFlash(ctx, .{ .success = lang.t(l, "common.tasks.status.updated", .{}).text });
    } else {
        try state.flash.putFlash(ctx, .{ .@"error" = lang.t(l, "common.tasks.not_found", .{}).text });
    }
    return ctx.redirect("/tasks");
}

fn tasksDelete(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const l = lang.select(ctx, .{});
    const id = std.fmt.parseUnsigned(u32, ctx.param("id") orelse "", 10) catch {
        try state.flash.putFlash(ctx, .{ .@"error" = lang.t(l, "common.tasks.not_found", .{}).text });
        return ctx.redirect("/tasks");
    };
    if (state.store.remove(ctx.io, id)) {
        try state.flash.putFlash(ctx, .{ .success = lang.t(l, "common.tasks.status.deleted", .{}).text });
    } else {
        try state.flash.putFlash(ctx, .{ .@"error" = lang.t(l, "common.tasks.not_found", .{}).text });
    }
    return ctx.redirect("/tasks");
}

fn settingsPage(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const consumed = try state.flash.take(ctx);
    const props: pages.SettingsProps = .{
        .default_locale = lang_catalog.locales[0],
        .asset_version = state.version(),
    };
    try state.adapter().render(ctx, "Settings", props, .{
        .shared = sharedProps(ctx, consumed.flash),
        .errors = consumed.errors,
    });
}

fn updateLocale(ctx: *bazig.Context) !void {
    switch (try bazig.validation.body(ctx, LocaleSwitch)) {
        .valid => |input| {
            const resolved = lang.resolve(input.locale);
            const cookie = try std.fmt.allocPrint(ctx.allocator(), "locale={s}; Path=/; SameSite=Lax", .{resolved.tag()});
            try ctx.setCookie(cookie);
            const dest = if (std.mem.startsWith(u8, input.redirect, "/") and !std.mem.startsWith(u8, input.redirect, "//")) input.redirect else "/settings";
            return ctx.redirect(dest);
        },
        .invalid, .unsupported, .malformed => return ctx.redirect("/settings"),
    }
}

fn serveAsset(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const prod = if (state.prod) |*p| p else return error.MissingAsset;
    try prod.mount.serve(ctx);
}

fn formatValidation(arena: std.mem.Allocator, l: Lang.Locale, issue: bazig.validation.Problem) ![]const u8 {
    const label = if (std.mem.eql(u8, issue.field, "title"))
        lang.t(l, "validation.field.title", .{}).text
    else if (std.mem.eql(u8, issue.field, "details"))
        lang.t(l, "validation.field.details", .{}).text
    else
        issue.field;
    const limits = bazig.validation.limits(NewTask, issue.field);
    var args: [3]i18n.Arg = undefined;
    var count: usize = 0;
    args[count] = .{ .name = "field", .value = i18n.value(label) };
    count += 1;
    if (limits.min) |v| {
        args[count] = .{ .name = "min", .value = i18n.value(v) };
        count += 1;
    }
    if (limits.max) |v| {
        args[count] = .{ .name = "max", .value = i18n.value(v) };
        count += 1;
    }
    const key = if (std.mem.eql(u8, issue.code, "required"))
        "validation.required"
    else if (std.mem.eql(u8, issue.code, "min"))
        "validation.min.string"
    else if (std.mem.eql(u8, issue.code, "max"))
        "validation.max.string"
    else if (std.mem.eql(u8, issue.code, "type"))
        "validation.type"
    else if (std.mem.eql(u8, issue.code, "unknown_field"))
        "validation.unknown_field"
    else
        "validation.invalid";
    const msg = lang.lookup(l, key, args[0..count]) catch return issue.code;
    return std.fmt.allocPrint(arena, "{f}", .{msg});
}
