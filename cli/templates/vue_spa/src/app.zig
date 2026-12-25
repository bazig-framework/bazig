const std = @import("std");
const bazig = @import("bazig");
const assets = @import("bazig_assets");
const i18n = @import("bazig_i18n");
const lang_catalog = @import("lang").catalog;
const contracts = @import("contracts.zig");

pub const Lang = i18n.Translator(lang_catalog);
pub const lang: Lang = .{};

pub const max_tasks = 256;

const StoredTask = struct {
    id: u32,
    title: []u8,
    details: []u8,
    done: bool,
};

/// Bounded thread-safe in-memory store for the SPA starter.
/// Owns all task strings with `gpa` until `deinit`.
pub const Store = struct {
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    next_id: u32 = 1,
    items: std.ArrayList(StoredTask) = .empty,

    pub fn init(gpa: std.mem.Allocator) !Store {
        var self: Store = .{ .gpa = gpa };
        errdefer self.deinit();
        try self.pushLocked("Review typed API contracts", "Run bazig client:check after changing src/contracts.zig.", false);
        try self.pushLocked("Verify localized validation", "Switch languages to see translated messages and lazy catalogs.", true);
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

    /// Snapshot all tasks into `arena` for one request lifetime.
    pub fn list(self: *Store, io: std.Io, arena: std.mem.Allocator) ![]contracts.Task {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const out = try arena.alloc(contracts.Task, self.items.items.len);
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

    pub fn create(self: *Store, io: std.Io, arena: std.mem.Allocator, input: contracts.NewTask) !contracts.Task {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.pushLocked(input.title, input.details, false);
        const last = self.items.items[self.items.items.len - 1];
        return .{
            .id = last.id,
            .title = try arena.dupe(u8, last.title),
            .details = try arena.dupe(u8, last.details),
            .done = last.done,
        };
    }

    pub fn toggle(self: *Store, io: std.Io, arena: std.mem.Allocator, id: u32) !?contracts.Task {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items) |*item| {
            if (item.id == id) {
                item.done = !item.done;
                return .{
                    .id = item.id,
                    .title = try arena.dupe(u8, item.title),
                    .details = try arena.dupe(u8, item.details),
                    .done = item.done,
                };
            }
        }
        return null;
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

/// Owns `manifest`, `index_html` and `build_dir` until `deinit`.
pub const SpaAssets = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    build_dir: std.Io.Dir,
    manifest: assets.ViteManifest,
    mount: assets.ViteMount = undefined,
    index_html: []u8,

    pub fn open(gpa: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir, sub_path: []const u8) !?SpaAssets {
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

        const index_html = build_dir.readFileAlloc(io, "index.html", gpa, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        errdefer gpa.free(index_html);

        return .{
            .gpa = gpa,
            .io = io,
            .build_dir = build_dir,
            .manifest = manifest,
            .index_html = index_html,
        };
    }

    pub fn initMount(self: *SpaAssets) void {
        self.mount = .{
            .manifest = &self.manifest,
            .source = .{ .directory = .{ .dir = self.build_dir, .allocator = self.gpa } },
        };
    }

    pub fn deinit(self: *SpaAssets) void {
        self.gpa.free(self.index_html);
        self.manifest.deinit();
        self.build_dir.close(self.io);
        self.* = undefined;
    }
};

pub const State = struct {
    store: Store,
    spa: ?SpaAssets = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, mount_public: bool) !State {
        var store = try Store.init(gpa);
        errdefer store.deinit();
        const spa = if (mount_public) try SpaAssets.open(gpa, io, std.Io.Dir.cwd(), "public/build") else null;
        return .{ .store = store, .spa = spa };
    }

    pub fn deinit(self: *State) void {
        if (self.spa) |*s| s.deinit();
        self.store.deinit();
        self.* = undefined;
    }
};

pub fn register(app: *bazig.Application, state: *State) !void {
    try app.provide(state);
    try app.describeProblems(describeProblem);
    try app.operation(contracts.get_info, getInfo);
    try app.operation(contracts.list_tasks, listTasks);
    try app.operation(contracts.create_task, createTask);
    try app.operation(contracts.toggle_task, toggleTask);
    try app.operation(contracts.delete_task, deleteTask);

    if (state.spa) |*spa| {
        spa.initMount();
        try spa.mount.register(app, serveAsset);
        try app.get("/", serveSpaShell);
    } else {
        try app.get("/", devHint);
    }
    try app.onError(unanswered);
}

/// Vue Router owns the page paths, so a new page needs no route here. Other requests get the problem
/// details that the generated client expects.
fn unanswered(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const page = std.mem.find(u8, ctx.header("accept") orelse "", "text/html") != null;
    if (ctx.status == .not_found and page and state.spa != null) {
        ctx.status = .ok;
        return serveSpaShell(ctx);
    }
    try bazig.contract.problem(ctx, ctx.status, .{});
}

fn describeProblem(ctx: *bazig.Context, issue: bazig.contract.FieldError) !?[]const u8 {
    const l = lang.select(ctx, .{});
    const field_label = fieldLabel(l, issue.field);
    var args: [3]i18n.Arg = undefined;
    var count: usize = 0;
    args[count] = .{ .name = "field", .value = i18n.value(field_label) };
    count += 1;
    if (issue.limits.min) |v| {
        args[count] = .{ .name = "min", .value = i18n.value(v) };
        count += 1;
    }
    if (issue.limits.max) |v| {
        args[count] = .{ .name = "max", .value = i18n.value(v) };
        count += 1;
    }
    const key = validationKey(issue);
    const msg = lang.lookup(l, key, args[0..count]) catch return null;
    return try std.fmt.allocPrint(ctx.allocator(), "{f}", .{msg});
}

fn fieldLabel(l: Lang.Locale, field: []const u8) []const u8 {
    if (std.mem.eql(u8, field, "title")) return lang.t(l, "validation.field.title", .{}).text;
    if (std.mem.eql(u8, field, "details")) return lang.t(l, "validation.field.details", .{}).text;
    return field;
}

fn validationKey(issue: bazig.contract.FieldError) []const u8 {
    if (std.mem.eql(u8, issue.code, "required")) return "validation.required";
    if (std.mem.eql(u8, issue.code, "min")) return "validation.min.string";
    if (std.mem.eql(u8, issue.code, "max")) return "validation.max.string";
    if (std.mem.eql(u8, issue.code, "type")) return "validation.type";
    if (std.mem.eql(u8, issue.code, "unknown_field")) return "validation.unknown_field";
    return "validation.invalid";
}

fn getInfo(_: *bazig.Context, _: contracts.get_info.Input) !contracts.get_info.Response {
    return .{ .ok = .{
        .name = "Bazig Vue SPA",
        .version = bazig.version,
        .locales = lang_catalog.locales,
        .default_locale = lang_catalog.locales[0],
    } };
}

fn listTasks(ctx: *bazig.Context, _: contracts.list_tasks.Input) !contracts.list_tasks.Response {
    const state = try ctx.service(State);
    const items = try state.store.list(ctx.io, ctx.allocator());
    return .{ .ok = .{ .items = items } };
}

fn createTask(ctx: *bazig.Context, in: contracts.create_task.Input) !contracts.create_task.Response {
    const state = try ctx.service(State);
    const created = try state.store.create(ctx.io, ctx.allocator(), in.body);
    return .{ .created = created };
}

fn toggleTask(ctx: *bazig.Context, in: contracts.toggle_task.Input) !contracts.toggle_task.Response {
    const state = try ctx.service(State);
    if (try state.store.toggle(ctx.io, ctx.allocator(), in.params.id)) |updated| {
        return .{ .ok = updated };
    }
    const l = lang.select(ctx, .{});
    return .{ .not_found = .{
        .title = lang.t(l, "common.status.not_found", .{}).text,
        .detail = lang.t(l, "common.tasks.not_found", .{}).text,
    } };
}

fn deleteTask(ctx: *bazig.Context, in: contracts.delete_task.Input) !contracts.delete_task.Response {
    const state = try ctx.service(State);
    if (state.store.remove(ctx.io, in.params.id)) return .no_content;
    const l = lang.select(ctx, .{});
    return .{ .not_found = .{
        .title = lang.t(l, "common.status.not_found", .{}).text,
        .detail = lang.t(l, "common.tasks.not_found", .{}).text,
    } };
}

fn serveAsset(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const spa = if (state.spa) |*s| s else return error.MissingAsset;
    try spa.mount.serve(ctx);
}

fn serveSpaShell(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const spa = if (state.spa) |*s| s else return error.MissingAsset;
    try ctx.html(spa.index_html);
}

fn devHint(ctx: *bazig.Context) !void {
    try ctx.text("Bazig Vue SPA API is running. Start the frontend with `bazig dev` or build with `bazig build --release`.");
}
