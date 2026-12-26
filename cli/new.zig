const std = @import("std");
const Dir = std.Io.Dir;
const path = std.fs.path;

pub const Template = enum { minimal, api, web, auth, mvc, vue };
pub const UiPreset = enum { default, none };
pub const Database = enum {
    sqlite,
    postgres,
    mysql,

    pub fn module(self: Database) []const u8 {
        return switch (self) {
            .sqlite => "bazig_sqlite",
            .postgres => "bazig_postgres",
            .mysql => "bazig_mysql",
        };
    }
};
pub const Registration = enum { open, closed };

pub const Options = struct {
    template: Template = .minimal,
    auth: bool = false,
    spa: bool = false,
    ui: UiPreset = .default,
    db: Database = .sqlite,
    registration: Registration = .open,
};

pub fn parseOptions(flags: []const []const u8) !Options {
    var template: ?Template = null;
    var auth = false;
    var spa = false;
    var ui: ?UiPreset = null;
    var db: ?Database = null;
    var registration: ?Registration = null;

    for (flags) |flag| {
        if (std.mem.eql(u8, flag, "--auth")) {
            if (auth) return error.InvalidArguments;
            auth = true;
        } else if (std.mem.eql(u8, flag, "--spa")) {
            if (spa) return error.InvalidArguments;
            spa = true;
        } else if (std.mem.startsWith(u8, flag, "--ui=")) {
            if (ui != null) return error.InvalidArguments;
            ui = std.meta.stringToEnum(UiPreset, flag["--ui=".len..]) orelse return error.InvalidArguments;
        } else if (std.mem.startsWith(u8, flag, "--db=")) {
            if (db != null) return error.InvalidArguments;
            db = std.meta.stringToEnum(Database, flag["--db=".len..]) orelse return error.InvalidArguments;
        } else if (std.mem.startsWith(u8, flag, "--registration=")) {
            if (registration != null) return error.InvalidArguments;
            registration = std.meta.stringToEnum(Registration, flag["--registration=".len..]) orelse return error.InvalidArguments;
        } else if (std.mem.startsWith(u8, flag, "--")) {
            const parsed = std.meta.stringToEnum(Template, flag[2..]) orelse return error.UnknownTemplate;
            if (template != null) return error.InvalidArguments;
            template = parsed;
        } else {
            return error.InvalidArguments;
        }
    }

    var result: Options = .{};
    if (template == .mvc) {
        if (spa or ui != null) return error.InvalidArguments;
        result = .{ .template = .mvc, .auth = auth };
    } else if (template != .vue) {
        if (spa or ui != null or (auth and template != null)) return error.InvalidArguments;
        result = .{ .template = if (auth) .auth else template orelse .minimal };
    } else {
        result = .{ .template = .vue, .spa = spa, .auth = auth, .ui = ui orelse .default };
    }

    const identity = result.template == .auth or ((result.template == .mvc or result.template == .vue) and result.auth);
    if (registration != null and !identity) return error.InvalidArguments;
    if (db) |chosen| {
        if (result.template == .web) {
            if (chosen != .sqlite) return error.InvalidArguments;
        } else if (!identity and result.template != .mvc) {
            return error.InvalidArguments;
        } else if (!identity and result.template == .mvc) {}
        result.db = chosen;
    }
    if (registration) |mode| result.registration = mode;
    return result;
}

fn file(dir: Dir, io: std.Io, name: []const u8, bytes: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = bytes, .flags = .{ .exclusive = true } });
}

/// Move the generated project into `to`. Every conflict is found before the first move, so a
/// refused folder stays as it was.
fn moveInto(arena: std.mem.Allocator, io: std.Io, from: Dir, to: Dir) !void {
    const Entry = struct { path: []const u8, kind: std.Io.File.Kind };
    var entries: std.ArrayList(Entry) = .empty;
    var walker = try from.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |item| {
        const entry: Entry = .{ .path = try arena.dupe(u8, item.path), .kind = item.kind };
        const stat = to.statFile(io, entry.path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try entries.append(arena, entry);
                continue;
            },
            else => return err,
        };
        if (entry.kind == .directory and stat.kind == .directory) continue;
        if (std.mem.eql(u8, entry.path, "README.md")) continue;
        if (std.mem.eql(u8, entry.path, ".gitignore")) {
            std.debug.print("bazig: kept your .gitignore; make sure it lists .env, .zig-cache/, zig-out/ and zig-pkg/\n", .{});
            continue;
        }
        std.debug.print("bazig: {s} already exists; nothing was created\n", .{entry.path});
        return error.PathAlreadyExists;
    }
    for (entries.items) |entry| {
        if (entry.kind == .directory) try to.createDirPath(io, entry.path) else try from.rename(entry.path, to, entry.path, io);
    }
}

fn replaceSource(arena: std.mem.Allocator, source: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    const i = std.mem.find(u8, source, needle) orelse return error.MissingTemplateMarker;
    return std.mem.concat(arena, u8, &.{ source[0..i], replacement, source[i + needle.len ..] });
}

fn writeDriver(arena: std.mem.Allocator, dir: Dir, io: std.Io, db: Database, registration_open: bool) !void {
    const base = switch (db) {
        .sqlite => @embedFile("templates/db/sqlite.zig"),
        .postgres => @embedFile("templates/db/postgres.zig"),
        .mysql => @embedFile("templates/db/mysql.zig"),
    };
    const data = if (registration_open) base else try std.mem.replaceOwned(u8, arena, base, "pub const registration_open = true;", "pub const registration_open = false;");
    try file(dir, io, "database/driver.zig", data);
}

fn envFor(arena: std.mem.Allocator, options: Options) ![]const u8 {
    const base = "APP_HOST=127.0.0.1\nAPP_PORT=8000\nAPP_ENV=development\nAPP_DEBUG=true\n";
    const db = if (options.db == .sqlite)
        "DB_DATABASE=storage/app.sqlite\n"
    else if (options.db == .postgres)
        "DB_URL=postgres://postgres:postgres@127.0.0.1:5432/app\n"
    else
        "DB_URL=mysql://root@127.0.0.1:3306/app\n";
    return switch (options.template) {
        .minimal, .api => base,
        .vue => if (options.auth) try std.fmt.allocPrint(arena, "{s}{s}SESSION_SECURE_COOKIE=false\nAUTH_RBAC=false\n", .{ base, db }) else base,
        .mvc, .auth => try std.fmt.allocPrint(arena, "{s}{s}SESSION_SECURE_COOKIE=false\nAUTH_RBAC=false\n", .{ base, db }),
        .web => base ++ "DB_DATABASE=storage/app.sqlite\nSESSION_SECURE_COOKIE=false\n",
    };
}

fn splice(comptime source: []const u8, comptime marker: []const u8, comptime replacement: []const u8) []const u8 {
    @setEvalBranchQuota(200000);
    const start = std.mem.find(u8, source, marker) orelse @compileError("missing template marker: " ++ marker);
    return source[0..start] ++ replacement ++ source[start + marker.len ..];
}

fn vueFile(dir: Dir, io: std.Io, arena: std.mem.Allocator, options: Options, comptime name: []const u8, comptime source: []const u8) !void {
    if (!options.auth) return file(dir, io, name, source);
    const eq = std.mem.eql;
    if (comptime eq(u8, name, "resources/js/generated/lang.ts")) {
        const catalog = @import("i18n_catalog");
        var root = try dir.openDir(io, "resources/lang", .{ .iterate = true });
        defer root.close(io);
        var out: std.Io.Writer.Allocating = .init(arena);
        var c = try catalog.load(arena, io, root, .{ .default = "en" }, &out.writer);
        defer c.deinit();
        if (c.errors != 0 or c.missing != 0) return error.InvalidCatalog;
        out.writer.end = 0;
        try catalog.emitTypes(&c, &.{"common"}, &out.writer);
        return file(dir, io, name, out.written());
    }
    if (comptime eq(u8, name, "README.md")) {
        const guide = comptime splice(source, "npm ci", "bazig migrate\nnpm ci");
        return file(dir, io, name, guide ++
            \\
            \\## Account
            \\
            \\Open Settings to register, verify, sign in, recover access and manage profile tokens.
            \\Development codes appear in the server log. For deployment enable secure cookies
            \\and set MAIL_MAILER=smtp, MAIL_HOST, MAIL_FROM_ADDRESS and the public APP_URL.
            \\Set MAIL_QUEUE_KEY to 64 random hex characters for protected queued delivery.
            \\Edit resources/lang/{en,fr}/auth.json for mail and common.json for browser labels.
            \\
        );
    }
    if (comptime eq(u8, name, "build.zig")) {
        const imports =
            \\    const driver = b.createModule(.{
            \\        .root_source_file = b.path("database/driver.zig"),
            \\        .target = target,
            \\        .optimize = optimize,
            \\        .imports = &.{ .{ .name = "bazig_db", .module = dep.module("bazig_db") }, .{ .name = "bazig", .module = dep.module("bazig") }, .{ .name = "bazig_sqlite", .module = dep.module("bazig_sqlite") } },
            \\    });
            \\    const database = b.createModule(.{
            \\        .root_source_file = b.path("database/root.zig"),
            \\        .target = target,
            \\        .optimize = optimize,
            \\        .imports = &.{ .{ .name = "bazig_db", .module = dep.module("bazig_db") }, .{ .name = "bazig_auth", .module = dep.module("bazig_auth") }, .{ .name = "driver", .module = driver } },
            \\    });
            \\    const imports: []const std.Build.Module.Import = &.{
            \\        .{ .name = "database", .module = database },
            \\        .{ .name = "bazig_auth", .module = dep.module("bazig_auth") },
            \\        .{ .name = "bazig_db", .module = dep.module("bazig_db") },
            \\        .{ .name = "bazig_sqlite", .module = dep.module("bazig_sqlite") },
            \\        .{ .name = "bazig_mail", .module = dep.module("bazig_mail") },
            \\        .{ .name = "bazig_notifications", .module = dep.module("bazig_notifications") },
            \\        .{ .name = "bazig_queue", .module = dep.module("bazig_queue") },
            \\        .{ .name = "bazig_services", .module = dep.module("bazig_services") },
        ;
        const build = try replaceSource(arena, source, "    const imports: []const std.Build.Module.Import = &.{", imports);
        return file(dir, io, name, try @import("auth_files.zig").driverBuildLine(arena, build, options.db.module()));
    }
    if (comptime eq(u8, name, "src/main.zig")) {
        const main = comptime splice(@embedFile("templates/auth/src/main.zig"), "        identity.translations = notifications.Identity.Translations.of(&@import(\"views.zig\").lang, \"Bazig\");",
            \\        identity.account_path = "settings";
            \\        identity.translations = notifications.Identity.Translations.of(&@import("app.zig").lang, "Bazig");
        );
        const setup =
            \\    const frontend = @import("app.zig");
            \\    var ui = if (@hasDecl(frontend, "SpaAssets"))
            \\        try frontend.State.init(init.gpa, init.io, true)
            \\    else
            \\        try frontend.State.init(init.gpa, init.io, config, env.get("BAZIG_VITE_URL"), env.get("BAZIG_ASSET_VERSION"), true);
            \\    defer ui.deinit();
            \\    ui.account = &state;
            \\    try frontend.register(&app, &ui);
        ;
        return file(dir, io, name, comptime splice(main, "    try app.provide(&state);", setup));
    }
    if (comptime eq(u8, name, "src/app.zig")) return file(dir, io, name, comptime splice(source, "pub const State = struct {", "pub const State = struct {\n    account: ?*@import(\"routes.zig\").App = null,"));
    if (comptime std.mem.startsWith(u8, name, "resources/js/pages/Settings")) {
        const page = comptime splice(source, "</script>", "import Account from \"../components/Account.vue\";\n</script>");
        return file(dir, io, name, comptime splice(page, "</section>", "  <Account />\n    </section>"));
    }
    if (comptime eq(u8, name, "resources/js/__tests__/app.spec.ts")) {
        return file(dir, io, name,
            \\// Account requests are covered by account.spec.ts.
            \\vi.mock("../components/Account.vue", () => ({ default: { template: "<div />" } }));
            \\
        ++ source);
    }
    if (comptime eq(u8, name, "resources/js/app.ts")) {
        inline for (.{ "resources/js/components/Account.vue", "resources/js/__tests__/account.spec.ts" }) |sub| try file(dir, io, sub, @embedFile("templates/vue_auth/" ++ sub));
    }
    inline for (.{ "en", "fr" }) |locale| {
        if (comptime eq(u8, name, "resources/lang/" ++ locale ++ "/common.json")) {
            try file(dir, io, "resources/lang/" ++ locale ++ "/auth.json", @embedFile(locale ++ "_auth"));
            const account = @embedFile("templates/vue_auth/resources/lang/" ++ locale ++ "/account.json");
            const base = comptime std.mem.trimEnd(u8, source, " \t\r\n");
            const merged = comptime std.mem.trimEnd(u8, base[0 .. base.len - 1], " \t\r\n") ++ ",\n" ++ account[1..];
            return file(dir, io, name, merged);
        }
    }
    try file(dir, io, name, source);
}

const Dependency = struct { zon: []const u8, path: ?[]const u8 = null };

fn frameworkDependency(init: std.process.Init, name: []const u8, cwd: []const u8) !Dependency {
    const arena = init.arena.allocator();
    const io = init.io;
    const hash = init.environ_map.get("BAZIG_PACKAGE_HASH");
    if (init.environ_map.get("BAZIG_PACKAGE_URL")) |url| {
        const pin = hash orelse return error.MissingPackageHash;
        if (!std.mem.startsWith(u8, url, "https://") or url.len <= 8 or pin.len == 0) return error.InvalidPackage;
        return .{ .zon = try std.fmt.allocPrint(arena, ".{{ .url = \"{f}\", .hash = \"{f}\" }}", .{ std.zig.fmtString(url), std.zig.fmtString(pin) }) };
    }
    if (hash != null) return error.MissingPackageUrl;
    const root = init.environ_map.get("BAZIG_FRAMEWORK") orelse blk: {
        const bin = try std.process.executableDirPathAlloc(io, arena);
        break :blk try path.resolveAlloc(arena, &.{ bin, "../.." });
    };
    const absolute = try path.resolveAlloc(arena, &.{ cwd, root });
    const package = try Dir.openDirAbsolute(io, absolute, .{});
    defer package.close(io);
    try package.access(io, "src/root.zig", .{});
    try package.access(io, "build.zig.zon", .{});
    const project = if (std.mem.eql(u8, name, ".")) cwd else try path.join(arena, &.{ cwd, name });
    const relative = try path.relativeAlloc(arena, cwd, init.environ_map, project, absolute);
    if (path.isAbsolute(relative)) return error.UseSameVolumeAsFramework;
    if (@import("builtin").os.tag == .windows) std.mem.replaceScalar(u8, relative, '\\', '/');
    return .{ .zon = try std.fmt.allocPrint(arena, ".{{ .path = \"{f}\" }}", .{std.zig.fmtString(relative)}), .path = relative };
}

fn projectNameFromTarget(arena: std.mem.Allocator, target: []const u8, cwd: []const u8) ![]const u8 {
    if (!std.mem.eql(u8, target, ".")) {
        if (target.len == 0 or target.len > 100) return error.InvalidProjectName;
        for (target) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidProjectName;
        return target;
    }
    const base = path.basename(cwd);
    if (base.len == 0 or base.len > 100) return error.InvalidProjectName;
    const sanitized = try arena.dupe(u8, base);
    for (sanitized) |*c| {
        if (!std.ascii.isAlphanumeric(c.*) and c.* != '-' and c.* != '_') c.* = '-';
    }
    const trimmed = std.mem.trim(u8, sanitized, "-");
    if (trimmed.len == 0) return error.InvalidProjectName;
    return trimmed;
}

pub fn generate(init: std.process.Init, target: []const u8, options: Options) !void {
    const template = options.template;
    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = try std.process.currentPathAlloc(io, arena);
    const name = try projectNameFromTarget(arena, target, cwd);
    const dependency = try frameworkDependency(init, target, cwd);
    const package_name = try std.fmt.allocPrint(arena, "app_{s}", .{name});
    std.mem.replaceScalar(u8, package_name, '-', '_');
    var salt: u32 = undefined;
    io.random(std.mem.asBytes(&salt));
    const fingerprint = (@as(u64, std.hash.Crc32.hash(package_name)) << 32) | salt;
    const extra_paths: []const u8 = switch (template) {
        .web, .auth, .mvc => ", \"database\", \"resources\"",
        .vue => if (options.spa)
            ", \"resources\", \"index.html\", \"package.json\", \"package-lock.json\", \"vite.config.ts\", \"tsconfig.json\""
        else
            ", \"resources\", \"package.json\", \"package-lock.json\", \"vite.config.ts\", \"tsconfig.json\"",
        .minimal, .api => "",
    };
    const manifest = try std.fmt.allocPrint(arena,
        \\.{{
        \\    .name = .{f},
        \\    .version = "0.0.0",
        \\    .fingerprint = 0x{x},
        \\    .minimum_zig_version = "0.17.1",
        \\    .dependencies = .{{ .bazig = {s} }},
        \\    .paths = .{{ "build.zig", "build.zig.zon", "src"{s} }},
        \\}}
        \\
    , .{ std.zig.fmtId(package_name), fingerprint, dependency.zon, if (template == .vue and options.auth) try std.mem.concat(arena, u8, &.{ extra_paths, ", \"database\"" }) else extra_paths });
    const in_place = std.mem.eql(u8, target, ".");
    if (!in_place) {
        Dir.cwd().createDir(io, target, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
    const project = if (in_place) Dir.cwd() else try Dir.cwd().openDir(io, target, .{});
    defer if (!in_place) project.close(io);
    const staging = try std.fmt.allocPrint(arena, ".bazig-new-{x}", .{salt});
    try project.createDir(io, staging, .default_dir);
    defer project.deleteTree(io, staging) catch |err| std.log.warn("could not remove {s}: {t}", .{ staging, err });
    const dir = try project.openDir(io, staging, .{ .iterate = true });
    defer dir.close(io);
    try file(dir, io, "build.zig.zon", manifest);
    try dir.createDirPath(io, "src");
    const env = try envFor(arena, options);
    try file(dir, io, ".env.example", env);
    try file(dir, io, ".env", env);
    const has_db = switch (template) {
        .minimal, .api => false,
        .vue => options.auth,
        .mvc, .auth, .web => true,
    };
    const deploy_db: []const u8 = if (!has_db) "" else if (template == .web or options.db == .sqlite)
        try std.fmt.allocPrint(arena, "DB_DATABASE=/var/lib/{s}/app.sqlite\n", .{name})
    else if (options.db == .postgres)
        "DB_URL=postgres://app:CHANGE_ME@127.0.0.1:5432/app\n"
    else
        "DB_URL=mysql://app:CHANGE_ME@127.0.0.1:3306/app\n";
    try @import("deploy_files.zig").generate(arena, dir, io, name, deploy_db, template == .vue, dependency.path);
    try file(dir, io, ".gitignore", if (template == .vue)
        ".env\n.zig-cache/\nzig-out/\nzig-pkg/\nnode_modules/\nstorage/*.sqlite*\npublic/build/\n"
    else
        ".env\n.zig-cache/\nzig-out/\nzig-pkg/\n");
    switch (template) {
        .minimal, .api => {
            const base_build = @embedFile("templates/build.zig");
            const api_build = comptime splice(base_build, "    const app = b.createModule(.{",
                \\    const contracts = b.createModule(.{ .root_source_file = b.path("src/contracts.zig") });
                \\    @import("bazig").openapi(b, dep).steps(contracts, "openapi.json");
                \\    const app = b.createModule(.{
            );
            try file(dir, io, "build.zig", if (template == .api) api_build else base_build);
            try file(dir, io, "src/main.zig", @embedFile("templates/main.zig"));
            try file(dir, io, "src/routes.zig", if (template == .api) @embedFile("templates/api.zig") else @embedFile("templates/minimal.zig"));
            if (template == .api) {
                try dir.createDirPath(io, "src/controllers");
                try file(dir, io, "src/contracts.zig", @embedFile("templates/api_contracts.zig"));
                try file(dir, io, "src/controllers/posts.zig", @embedFile("templates/posts.zig"));
            }
            try file(dir, io, "README.md", if (template == .api)
                "# Bazig API\n\nRun `bazig routes`, `bazig test` and `bazig serve`. Try GET /api/posts/1 or POST a JSON title to /api/posts for a preview. No data is stored. Run `bazig openapi:generate` to export the typed contracts in src/contracts.zig.\n"
            else
                "# Bazig\n\nRun `bazig test` and `bazig serve`, then open /. Edit src/routes.zig to change the greeting.\n");
        },
        .mvc => try mvcFiles(arena, dir, io, options),
        .auth => {
            for ([_][]const u8{ "database", "storage" }) |sub| try dir.createDirPath(io, sub);
            try writeDriver(arena, dir, io, options.db, options.registration == .open);
            try @import("auth_files.zig").generate(arena, dir, io, false, @tagName(options.db), options.db.module(), options.registration == .open);
            try file(dir, io, "storage/.gitignore", "*\n!.gitignore\n");
        },
        .web => {
            for ([_][]const u8{ "src/controllers", "database", "database/migrations", "storage" }) |sub| try dir.createDirPath(io, sub);
            try @import("web_files.zig").generate(dir, io);
            try file(dir, io, "storage/.gitignore", "*\n!.gitignore\n");
            try file(dir, io, "README.md", web_readme);
        },
        .vue => {
            if (options.auth) {
                for ([_][]const u8{ "database", "storage" }) |sub| try dir.createDirPath(io, sub);
                try file(dir, io, "database/root.zig", @embedFile("templates/auth/database/root.zig"));
                try writeDriver(arena, dir, io, options.db, options.registration == .open);
                try file(dir, io, "src/commands.zig", @embedFile("templates/auth/src/commands.zig"));
                inline for (.{ "src/routes.zig", "src/tests.zig" }) |sub| try file(dir, io, sub, @embedFile("templates/vue_auth/" ++ sub));
            }
            if (options.spa) {
                for ([_][]const u8{
                    "public",
                    "resources",
                    "resources/css",
                    "resources/lang",
                    "resources/lang/en",
                    "resources/lang/fr",
                    "resources/js",
                    "resources/js/components",
                    "resources/js/composables",
                    "resources/js/generated",
                    "resources/js/layouts",
                    "resources/js/pages",
                    "resources/js/router",
                    "resources/js/types",
                    "resources/js/__tests__",
                }) |sub| try dir.createDirPath(io, sub);

                inline for (.{
                    "build.zig",
                    "README.md",
                    "index.html",
                    "package.json",
                    "package-lock.json",
                    "vite.config.ts",
                    "tsconfig.json",
                    "src/contracts.zig",
                    "src/app.zig",
                    "src/main.zig",
                    "resources/lang/en/common.json",
                    "resources/lang/fr/common.json",
                    "resources/lang/en/validation.json",
                    "resources/lang/fr/validation.json",
                    "resources/lang/en/server.json",
                    "resources/lang/fr/server.json",
                    "resources/js/app.ts",
                    "resources/js/App.vue",
                    "resources/js/types/i18n.ts",
                    "resources/js/composables/useI18n.ts",
                    "resources/js/composables/useApi.ts",
                    "resources/js/composables/useForm.ts",
                    "resources/js/composables/useTasks.ts",
                    "resources/js/router/index.ts",
                    "resources/js/pages/HomePage.vue",
                    "resources/js/pages/TasksPage.vue",
                    "resources/js/pages/SettingsPage.vue",
                    "resources/js/pages/NotFoundPage.vue",
                    "resources/js/generated/api.ts",
                    "resources/js/generated/lang.ts",
                    "resources/js/__tests__/app.spec.ts",
                }) |sub| try vueFile(dir, io, arena, options, sub, @embedFile("templates/vue_spa/" ++ sub));

                const preset_files = .{
                    "resources/css/app.css",
                    "resources/js/layouts/AppLayout.vue",
                    "resources/js/components/UiButton.vue",
                    "resources/js/components/UiCard.vue",
                    "resources/js/components/UiInput.vue",
                    "resources/js/components/UiAlert.vue",
                    "resources/js/components/UiBadge.vue",
                };
                switch (options.ui) {
                    .default => inline for (preset_files) |sub| try file(dir, io, sub, @embedFile("templates/vue_spa/ui_default/" ++ sub)),
                    .none => inline for (preset_files) |sub| try file(dir, io, sub, @embedFile("templates/vue_spa/ui_none/" ++ sub)),
                }
            } else {
                for ([_][]const u8{
                    "public",
                    "resources",
                    "resources/css",
                    "resources/lang",
                    "resources/lang/en",
                    "resources/lang/fr",
                    "resources/js",
                    "resources/js/components",
                    "resources/js/composables",
                    "resources/js/generated",
                    "resources/js/layouts",
                    "resources/js/pages",
                    "resources/js/types",
                    "resources/js/__tests__",
                }) |sub| try dir.createDirPath(io, sub);

                inline for (.{
                    "build.zig",
                    "README.md",
                    "package.json",
                    "package-lock.json",
                    "vite.config.ts",
                    "src/pages.zig",
                    "src/app.zig",
                    "src/main.zig",
                    "resources/lang/en/common.json",
                    "resources/lang/fr/common.json",
                    "resources/lang/en/validation.json",
                    "resources/lang/fr/validation.json",
                    "resources/lang/en/server.json",
                    "resources/lang/fr/server.json",
                    "resources/js/app.ts",
                    "resources/js/composables/useShared.ts",
                    "resources/js/composables/useTaskActions.ts",
                    "resources/js/pages/Home.vue",
                    "resources/js/pages/Tasks.vue",
                    "resources/js/pages/Settings.vue",
                    "resources/js/generated/pages.ts",
                    "resources/js/generated/lang.ts",
                    "resources/js/__tests__/app.spec.ts",
                }) |sub| try vueFile(dir, io, arena, options, sub, @embedFile("templates/vue/" ++ sub));

                inline for (.{
                    "tsconfig.json",
                    "resources/js/types/i18n.ts",
                    "resources/js/composables/useI18n.ts",
                }) |sub| try file(dir, io, sub, @embedFile("templates/vue_spa/" ++ sub));

                const shared_ui = .{
                    "resources/css/app.css",
                    "resources/js/components/UiCard.vue",
                    "resources/js/components/UiInput.vue",
                    "resources/js/components/UiAlert.vue",
                    "resources/js/components/UiBadge.vue",
                };
                const inertia_ui = .{
                    "resources/js/layouts/AppLayout.vue",
                    "resources/js/components/UiButton.vue",
                };
                switch (options.ui) {
                    .default => {
                        inline for (shared_ui) |sub| try file(dir, io, sub, @embedFile("templates/vue_spa/ui_default/" ++ sub));
                        inline for (inertia_ui) |sub| try file(dir, io, sub, @embedFile("templates/vue/ui_default/" ++ sub));
                    },
                    .none => {
                        inline for (shared_ui) |sub| try file(dir, io, sub, @embedFile("templates/vue_spa/ui_none/" ++ sub));
                        inline for (inertia_ui) |sub| try file(dir, io, sub, @embedFile("templates/vue/ui_none/" ++ sub));
                    },
                }
            }
        },
    }
    if (template == .vue and options.auth) {
        try file(dir, io, "resources/js/generated/config.ts", if (options.registration == .closed)
            "export const registrationOpen = false;\n"
        else
            "export const registrationOpen = true;\n");
    }
    const build_src = try dir.readFileAlloc(io, "build.zig", arena, .limited(256 * 1024));
    const binary_decl = try std.fmt.allocPrint(arena, ".name = \"{s}\"", .{name});
    const patched = try std.mem.replaceOwned(u8, arena, build_src, ".name = \"bazig-app\"", binary_decl);
    try dir.writeFile(io, .{ .sub_path = "build.zig", .data = patched });
    try moveInto(arena, io, dir, project);
}

const web_readme =
    \\# Bazig web app
    \\
    \\A signed-in notes page backed by SQLite.
    \\
    \\```sh
    \\bazig migrate:fresh --seed
    \\bazig serve
    \\```
    \\
    \\Sign in as `demo` with the passphrase `bazig demo passphrase`. The seeder in `database/root.zig` creates this development account. Never seed real credentials.
    \\
    \\| Command | Effect |
    \\| --- | --- |
    \\| `bazig migrate` | Apply pending migrations |
    \\| `bazig migrate:status` | List applied and pending migrations |
    \\| `bazig migrate:rollback` | Undo the last migration |
    \\| `bazig migrate:reset` | Undo every migration |
    \\| `bazig migrate:fresh --seed` | Drop everything, migrate and seed |
    \\| `bazig db:seed` | Run the seeders |
    \\| `bazig test` | Run the HTTP tests in `src/routes.zig` against an in-memory database |
    \\
    \\Add a migration as a pair of files in `database/migrations` with a larger prefix and list it in `database/root.zig`. `DB_DATABASE` in `.env` selects the database file. Set `SESSION_SECURE_COOKIE=true` when browsers reach the app over HTTPS.
    \\
;

test "parseOptions handles existing templates and vue spa presets" {
    const t = std.testing;
    try t.expectEqual(Options{ .template = .minimal }, try parseOptions(&.{}));
    try t.expectEqual(Options{ .template = .api }, try parseOptions(&.{"--api"}));
    try t.expectEqual(Options{ .template = .vue, .spa = true, .ui = .default }, try parseOptions(&.{ "--vue", "--spa" }));
    try t.expectEqual(Options{ .template = .vue, .spa = true, .ui = .none }, try parseOptions(&.{ "--spa", "--ui=none", "--vue" }));
    try t.expectError(error.InvalidArguments, parseOptions(&.{"--spa"}));
    try t.expectError(error.InvalidArguments, parseOptions(&.{"--ui=none"}));
    try t.expectError(error.InvalidArguments, parseOptions(&.{ "--vue", "--spa", "--ui=other" }));
    try t.expectError(error.InvalidArguments, parseOptions(&.{ "--api", "--vue", "--spa" }));
    try t.expectEqual(Options{ .template = .vue, .spa = false, .ui = .default }, try parseOptions(&.{"--vue"}));
    try t.expectEqual(Options{ .template = .vue, .spa = false, .ui = .none }, try parseOptions(&.{ "--vue", "--ui=none" }));
    try t.expectEqual(Options{ .template = .auth }, try parseOptions(&.{"--auth"}));
    try t.expectEqual(Options{ .template = .vue, .auth = true }, try parseOptions(&.{ "--auth", "--vue" }));
    try t.expectEqual(Options{ .template = .auth, .db = .postgres, .registration = .closed }, try parseOptions(&.{ "--auth", "--db=postgres", "--registration=closed" }));
    try t.expectEqual(Options{ .template = .vue, .spa = true, .auth = true, .db = .mysql, .registration = .closed }, try parseOptions(&.{ "--vue", "--spa", "--auth", "--db=mysql", "--registration=closed" }));
    try t.expectEqual(Options{ .template = .mvc, .auth = true, .db = .postgres }, try parseOptions(&.{ "--mvc", "--auth", "--db=postgres" }));
    try t.expectEqual(Options{ .template = .mvc, .db = .sqlite }, try parseOptions(&.{ "--mvc", "--db=sqlite" }));
    try t.expectEqual(Options{ .template = .web, .db = .sqlite }, try parseOptions(&.{ "--web", "--db=sqlite" }));
    try t.expectError(error.InvalidArguments, parseOptions(&.{ "--auth", "--auth" }));
    try t.expectError(error.InvalidArguments, parseOptions(&.{ "--api", "--auth" }));
    try t.expectError(error.InvalidArguments, parseOptions(&.{"--db=oracle"}));
    try t.expectError(error.InvalidArguments, parseOptions(&.{ "--auth", "--db=postgres", "--db=mysql" }));
    try t.expectError(error.InvalidArguments, parseOptions(&.{"--registration=closed"}));
    try t.expectError(error.InvalidArguments, parseOptions(&.{ "--api", "--db=postgres" }));
    try t.expectError(error.InvalidArguments, parseOptions(&.{ "--vue", "--db=postgres" }));
    try t.expectError(error.InvalidArguments, parseOptions(&.{ "--web", "--db=postgres" }));
    try t.expectError(error.InvalidArguments, parseOptions(&.{ "--mvc", "--registration=closed" }));
    try t.expectError(error.InvalidArguments, parseOptions(&.{ "--auth", "--registration=invite" }));
    try t.expectError(error.UnknownTemplate, parseOptions(&.{"--unknown"}));
}

fn mvcFiles(arena: std.mem.Allocator, dir: Dir, io: std.Io, options: Options) !void {
    const identity = options.auth;
    for ([_][]const u8{ "src/controllers", "src/models", "database", "storage", "resources/views", "resources/lang/en", "resources/lang/fr" }) |sub| try dir.createDirPath(io, sub);
    inline for (.{ "src/controllers/notes.zig", "src/models/note.zig", "database/root.zig", "resources/views/notes.bz.html", "resources/lang/en/notes.json", "resources/lang/fr/notes.json" }) |sub| try file(dir, io, sub, @embedFile("templates/mvc/" ++ sub));
    try writeDriver(arena, dir, io, options.db, options.registration == .open);
    if (identity) {
        try @import("auth_files.zig").generate(arena, dir, io, true, @tagName(options.db), options.db.module(), options.registration == .open);
        const start = "pub fn register(app: *b.Application) !void {";
        const auth_routes = @embedFile("templates/auth/src/routes.zig");
        const routes_source = comptime splice(auth_routes, start,
            \\pub const private = true;
            \\
            \\pub fn register(app: *b.Application) !void {
            \\    try @import("controllers/notes.zig").register(app);
        );
        try file(dir, io, "src/routes.zig", routes_source);
        const auth_build = try @import("auth_files.zig").buildFor(arena, options.db.module());
        const build = try replaceSource(arena, auth_build, "    const exe = b.addExecutable",
            \\    app.addImport("notes", views.compile(b.path("resources/views/notes.bz.html")));
            \\    const exe = b.addExecutable
        );
        try file(dir, io, "build.zig", build);
    } else {
        const raw_build = @embedFile("templates/mvc/build.zig");
        const build = try @import("auth_files.zig").driverBuildLine(arena, raw_build, options.db.module());
        try file(dir, io, "build.zig", build);
        inline for (.{ "src/main.zig", "src/routes.zig" }) |sub| try file(dir, io, sub, @embedFile("templates/mvc/" ++ sub));
    }
    try file(dir, io, "src/tests.zig", @embedFile("templates/mvc/src/tests.zig"));
    try file(dir, io, "storage/.gitignore", "*\n!.gitignore\n");
    const database_note = if (options.db == .sqlite) "" else "Set DB_URL in .env for PostgreSQL or MySQL.\n";
    const account_note = if (!identity)
        "Notes are shared by all visitors. Use --mvc --auth for private notes.\n"
    else if (options.registration == .closed)
        "Registration is closed. Create a verified account with bazig admin:create NAME (passphrase on standard input), then sign in to see your own notes. See / for account settings.\n"
    else
        "Register and sign in to see your own notes. See / for account settings. Development codes appear in the server log. Configure SMTP and secure cookies in production.\n";
    try file(dir, io, "README.md", try std.fmt.allocPrint(arena, "# Notes\n\nRun `bazig migrate`, `bazig test` and `bazig serve`. Open /notes to create, edit or delete notes. The page lists the latest 50.\n\n{s}{s}", .{ account_note, database_note }));
}

test {
    _ = @import("deploy_files.zig");
}
