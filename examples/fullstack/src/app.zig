//! Persistent full-stack example: Identity accounts, ownership policies, projects CRUD through
//! server-driven Inertia pages and typed APIs, English/French catalogs and notifications.
const std = @import("std");
const bazig = @import("bazig");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const auth = @import("bazig_auth");
const notifications = @import("bazig_notifications");
const mail = @import("bazig_mail");
const services = @import("bazig_services");
const assets = @import("bazig_assets");
const i18n = @import("bazig_i18n");
const inertia = @import("bazig_inertia");
const catalog = @import("lang").catalog;
const pages = @import("pages.zig");
const contracts = @import("contracts.zig");

pub const Lang = i18n.Translator(catalog);
pub const lang: Lang = .{};
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub const projects_schema: db.Migration = .{ .id = "0002_projects", .kind = .{ .schema = .{ .up = upProjects, .down = downProjects } } };

fn upProjects(s: *db.Schema) !void {
    try s.createTable("projects", &.{
        .id("id"),
        .bigInt("owner_id", .{ .references = .{ .table = "users", .column = "id", .on_delete = .cascade } }),
        .string("title", 120, .{}),
        .text("summary", .{}),
        .string("status", 16, .{}),
        .bigInt("created_at", .{}),
        .bigInt("updated_at", .{}),
        .bigInt("published_at", .{ .nullable = true }),
    });
    try s.createIndex("projects_status", "projects", &.{"status"}, false);
    try s.createIndex("projects_owner", "projects", &.{"owner_id"}, false);
}

fn downProjects(s: *db.Schema) !void {
    try s.dropTable("projects");
}

/// Framework tables first, then the example's own, kept in migration-id order.
pub const migrations = [_]db.Migration{
    auth.schema,
    projects_schema,
    notifications.Inbox.schema,
    notifications.Inbox.deliveries_schema,
};

pub const seeders = [_]db.Seeder{
    .{ .name = "demo user and projects", .run = seedDemo },
};

fn seedDemo(seed: db.Seed) !void {
    const now = std.Io.Clock.real.now(seed.io).toSeconds();
    // db.seed already owns a transaction, so hash and insert directly instead of calling
    // auth.Store.register, which opens its own transaction.
    var encoded: [256]u8 = undefined;
    const hashed = try std.crypto.pwhash.argon2.strHash("bazig demo passphrase", .{
        .allocator = seed.gpa,
        .params = .owasp_2id,
    }, &encoded, seed.io);
    try seed.conn.exec("INSERT INTO users(username,email,password_hash,email_verified_at) VALUES(?,?,?,?)", &.{
        .{ .text = "demo" },
        .{ .text = "demo@example.test" },
        .{ .text = hashed },
        .{ .int = now },
    });
    const uid = seed.conn.lastInsertRowId();
    try seed.conn.exec("INSERT INTO projects(owner_id,title,summary,status,created_at,updated_at,published_at) VALUES(?,?,?,?,?,?,?)", &.{
        .{ .int = uid },
        .{ .text = "Welcome project" },
        .{ .text = "A published project rendered by Inertia." },
        .{ .text = "published" },
        .{ .int = now },
        .{ .int = now },
        .{ .int = now },
    });
    try seed.conn.exec("INSERT INTO projects(owner_id,title,summary,status,created_at,updated_at) VALUES(?,?,?,?,?,?)", &.{
        .{ .int = uid },
        .{ .text = "Draft ideas" },
        .{ .text = "Only visible to its owner until published." },
        .{ .text = "draft" },
        .{ .int = now },
        .{ .int = now },
    });
}

pub const Actor = struct { id: ?i64 = null, verified: bool = false };
const Grant = struct { owner_id: i64, published: bool };

pub const Policy = struct {
    pub const Action = enum { view, edit, delete, publish, unpublish };

    pub fn allow(actor: Actor, action: Action, project: Grant) bool {
        const owner = actor.id != null and actor.id.? == project.owner_id;
        return switch (action) {
            .view => project.published or owner,
            .edit, .delete, .publish, .unpublish => actor.verified and owner,
        };
    }
};

fn actorFrom(user: ?pages.User) Actor {
    return if (user) |u| .{ .id = u.id, .verified = u.verified } else .{};
}

pub const ProjectPublished = struct {
    project_id: i64,
    title: Str,

    pub const id = "project.published";
    pub const via = [_][]const u8{ "database", "mail" };
    pub fn toMail(n: ProjectPublished, recipient: notifications.Recipient) ProjectMail {
        return .{ .title = n.title, .locale = recipient.locale };
    }
};

pub const ProjectMail = struct {
    title: Str,
    locale: Str = "en",

    pub const id = "mail.project-published";
    fn french(m: ProjectMail) bool {
        return std.mem.startsWith(u8, m.locale, "fr");
    }
    pub fn subject(m: ProjectMail, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}{s}", .{ if (m.french()) "Nouveau projet : " else "New project: ", m.title });
    }
    pub fn text(m: ProjectMail, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}: {s}\n", .{ if (m.french()) "Un projet a été publié" else "A project was published", m.title });
    }
    pub fn html(m: ProjectMail, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("<p><strong>{f}</strong> {s}.</p>", .{ mail.escape(m.title), if (m.french()) "a été publié" else "was published" });
    }
};

pub const ProdAssets = struct {
    gpa: Allocator,
    io: Io,
    build_dir: Io.Dir,
    manifest: assets.ViteManifest,
    mount: assets.ViteMount = undefined,
    version_buf: [16]u8 = undefined,

    pub fn open(gpa: Allocator, io: Io, root_dir: Io.Dir, sub_path: Str) !?ProdAssets {
        var build_dir = root_dir.openDir(io, sub_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        errdefer build_dir.close(io);
        var manifest = assets.ViteManifest.load(gpa, io, build_dir, assets.ViteManifest.max_bytes) catch |err| switch (err) {
            error.FileNotFound => {
                build_dir.close(io);
                return null;
            },
            else => return err,
        };
        errdefer manifest.deinit();
        var self: ProdAssets = .{ .gpa = gpa, .io = io, .build_dir = build_dir, .manifest = manifest };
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

pub const Options = struct {
    mailer: *const mail.Mailer,
    notifier: auth.Notifier,
    vite_url: ?Str = null,
    version_override: ?Str = null,
    mount_public: bool = false,
    secure: bool = false,
};

pub const State = struct {
    config: bazig.Config,
    pool: sqlite.Pool,
    flash: inertia.FlashStore,
    mailer: *const mail.Mailer,
    notifier: auth.Notifier,
    clock: services.Clock,
    secure: bool = false,
    gpa: Allocator,
    io: Io,
    prod: ?ProdAssets = null,
    vite_dev_url: ?[]u8 = null,
    version_override: ?[]u8 = null,

    pub fn init(gpa: Allocator, io: Io, config: bazig.Config, db_path: Str, options: Options) !State {
        var pool = try sqlite.Pool.init(gpa, io, db_path, .{ .size = config.workers });
        errdefer pool.deinit();
        var flash = inertia.FlashStore.init(gpa);
        errdefer flash.deinit();
        var prod = if (options.mount_public) try ProdAssets.open(gpa, io, Io.Dir.cwd(), "public/build") else null;
        errdefer if (prod) |*p| p.deinit();
        const vite_url = if (options.vite_url) |u| if (u.len > 0) try gpa.dupe(u8, u) else null else null;
        errdefer if (vite_url) |u| gpa.free(u);
        const owned_version = if (options.version_override) |v| if (v.len > 0) try gpa.dupe(u8, v) else null else null;
        errdefer if (owned_version) |v| gpa.free(v);
        return .{
            .config = config,
            .pool = pool,
            .flash = flash,
            .mailer = options.mailer,
            .notifier = options.notifier,
            .clock = services.Clock.system(io),
            .secure = options.secure,
            .gpa = gpa,
            .io = io,
            .prod = prod,
            .vite_dev_url = vite_url,
            .version_override = owned_version,
        };
    }

    pub fn deinit(self: *State) void {
        if (self.version_override) |v| self.gpa.free(v);
        if (self.vite_dev_url) |u| self.gpa.free(u);
        if (self.prod) |*p| p.deinit();
        self.flash.deinit();
        self.pool.deinit();
        self.* = undefined;
    }

    pub fn version(self: *const State) Str {
        if (self.version_override) |v| return v;
        if (self.prod) |*p| return p.version_buf[0..];
        return "dev";
    }

    pub fn adapter(self: *const State) inertia.Adapter {
        return .{ .version = self.version(), .root = renderRoot };
    }

    pub fn store(self: *const State, ctx: *const bazig.Context, conn: sqlite.Connection) auth.Store {
        return .{ .conn = conn.db(), .io = ctx.io, .gpa = self.gpa, .notifier = self.notifier };
    }
};

pub fn register(app: *bazig.Application, state: *State) !void {
    try app.provide(state);
    try app.describeProblems(describeProblem);

    try app.named(.GET, "/", "projects.index", projectsPage);
    try app.named(.GET, "/login", "account.login", loginPage);
    try app.named(.POST, "/login", "account.login.store", loginStore);
    try app.named(.GET, "/register", "account.register", registerPage);
    try app.named(.POST, "/register", "account.register.store", registerStore);
    try app.named(.GET, "/verify", "account.verify", verifyPage);
    try app.named(.POST, "/verify", "account.verify.store", verifyStore);
    try app.named(.GET, "/account", "account.show", accountPage);
    try app.named(.POST, "/logout", "account.logout", logoutStore);
    try app.named(.GET, "/inbox", "inbox.index", inboxPage);
    try app.named(.POST, "/inbox/read", "inbox.read", inboxRead);
    try app.named(.POST, "/locale", "locale.update", updateLocale);

    try app.operation(contracts.list_projects, listProjectsApi);
    try app.operation(contracts.get_project, getProjectApi);
    try app.operation(contracts.create_project, createProjectApi);
    try app.operation(contracts.update_project, updateProjectApi);
    try app.operation(contracts.delete_project, deleteProjectApi);
    try app.operation(contracts.publish_project, publishProjectApi);
    try app.operation(contracts.unpublish_project, unpublishProjectApi);

    if (state.prod) |*prod| {
        prod.initMount();
        try prod.mount.register(app, serveAsset);
    }
}

fn renderRoot(ctx: *bazig.Context, out: *std.Io.Writer, page_json: Str) !void {
    const state = try ctx.service(State);
    const l = lang.select(ctx, .{});
    try out.print(
        \\<!doctype html>
        \\<html lang="{s}" dir="{s}">
        \\<head>
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width,initial-scale=1">
        \\<title>Bazig Fullstack</title>
        \\
    , .{ l.tag(), l.direction().slice() });
    const manifest_ptr: ?*const assets.ViteManifest = if (state.prod) |*p| &p.manifest else null;
    if (assets.Vite.init(state.config, manifest_ptr, state.vite_dev_url)) |vite| {
        try vite.tags(out, &.{"resources/js/app.ts"});
    } else |_| {}
    try out.writeAll("</head>\n<body>\n");
    try inertia.writeRootElement(out, "app", page_json);
    try out.writeAll("\n</body>\n</html>\n");
}

fn serveAsset(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const prod = if (state.prod) |*p| p else return error.MissingAsset;
    try prod.mount.serve(ctx);
}

fn describeProblem(ctx: *bazig.Context, issue: bazig.contract.FieldError) !?[]const u8 {
    const l = lang.select(ctx, .{});
    const message = lang.describe(l, issue.field, issue.code, issue.limits);
    return try std.fmt.allocPrint(ctx.allocator(), "{f}", .{message});
}

fn text(ctx: *const bazig.Context, l: Lang.Locale, comptime key: Str, args: anytype) !Str {
    return std.fmt.allocPrint(ctx.allocator(), "{f}", .{lang.t(l, key, args)});
}

const SessionInfo = struct { session: auth.Session, user: ?pages.User, browser: auth.Browser };

fn loadUser(ctx: *const bazig.Context, conn: sqlite.Connection, uid: i64) !?pages.User {
    var rows = try conn.query("SELECT id,username,email,email_verified_at IS NOT NULL FROM users WHERE id=?", &.{.{ .int = uid }});
    defer rows.deinit();
    if (!try rows.next()) return null;
    return .{
        .id = try rows.int(0),
        .username = try ctx.allocator().dupe(u8, try rows.text(1)),
        .email = try ctx.allocator().dupe(u8, try rows.text(2)),
        .verified = try rows.int(3) != 0,
    };
}

fn loadSession(ctx: *bazig.Context, state: *const State, conn: sqlite.Connection) !SessionInfo {
    const browser = auth.Browser{ .secure = state.secure };
    const session = try browser.visitor(ctx, state.store(ctx, conn));
    const user = if (session.user_id) |uid| try loadUser(ctx, conn, uid) else null;
    return .{ .session = session, .user = user, .browser = browser };
}

fn sharedProps(ctx: *bazig.Context, state: *const State, conn: sqlite.Connection, info: SessionInfo, consumed: inertia.Consumed) !pages.SharedProps {
    const l = lang.select(ctx, .{});
    const unread: u32 = if (info.user) |user|
        @intCast(try (notifications.Inbox{ .conn = conn.db(), .clock = state.clock }).unread(user.id))
    else
        0;
    return .{
        .app_name = "Bazig Fullstack",
        .locale = l.tag(),
        .dir = l.direction().slice(),
        .locales = catalog.locales,
        .flash = .{
            .success = consumed.flash.success,
            .@"error" = consumed.flash.@"error",
            .info = consumed.flash.info,
        },
        .csrf = try ctx.allocator().dupe(u8, &info.session.csrf),
        .user = info.user,
        .unread = unread,
    };
}

const project_columns = "SELECT p.id,p.owner_id,u.username,p.title,p.summary,p.status,p.published_at IS NOT NULL,p.created_at,p.updated_at FROM projects p JOIN users u ON u.id=p.owner_id";

fn projectFromRow(rows: sqlite.Rows, allocator: Allocator, actor: Actor) !contracts.Project {
    const owner_id = try rows.int(1);
    const published = try rows.int(6) != 0;
    return .{
        .id = try rows.int(0),
        .owner_id = owner_id,
        .owner = try allocator.dupe(u8, try rows.text(2)),
        .title = try allocator.dupe(u8, try rows.text(3)),
        .summary = try allocator.dupe(u8, try rows.text(4)),
        .status = try allocator.dupe(u8, try rows.text(5)),
        .published = published,
        .can_edit = auth.can(Policy, actor, .edit, Grant{ .owner_id = owner_id, .published = published }),
        .created_at = try rows.int(7),
        .updated_at = try rows.int(8),
    };
}

fn loadProject(conn: sqlite.Connection, allocator: Allocator, id: i64, actor: Actor) !?contracts.Project {
    var rows = try conn.query(project_columns ++ " WHERE p.id = ?", &.{.{ .int = id }});
    defer rows.deinit();
    if (!try rows.next()) return null;
    return try projectFromRow(rows, allocator, actor);
}

fn listProjects(conn: sqlite.Connection, allocator: Allocator, actor: Actor) ![]contracts.Project {
    var rows = try conn.query(project_columns ++ " WHERE p.status = 'published' OR p.owner_id = ? ORDER BY p.updated_at DESC, p.id DESC LIMIT 100", &.{.{ .int = actor.id orelse -1 }});
    defer rows.deinit();
    var items: std.ArrayList(contracts.Project) = .empty;
    while (try rows.next()) {
        // Each row's borrowed strings expire on the next step, so projectFromRow copies them.
        try items.append(allocator, try projectFromRow(rows, allocator, actor));
    }
    return items.items;
}

fn toPageProject(p: contracts.Project) pages.Project {
    return .{
        .id = p.id,
        .owner_id = p.owner_id,
        .owner = p.owner,
        .title = p.title,
        .summary = p.summary,
        .status = p.status,
        .published = p.published,
        .can_edit = p.can_edit,
        .created_at = p.created_at,
        .updated_at = p.updated_at,
    };
}

fn notifyPublished(ctx: *bazig.Context, state: *const State, conn: sqlite.Connection, project: contracts.Project, locale: Str) !void {
    var inbox = notifications.Inbox{ .conn = conn.db(), .clock = state.clock };
    var channels = [_]notifications.Channel{inbox.channel()};
    const dispatcher: notifications.Dispatcher = .{
        .mailer = state.mailer,
        .channels = &channels,
        .default_locale = catalog.locales[0],
    };
    // The inbox writes on this connection, so read every recipient first.
    var arena = std.heap.ArenaAllocator.init(state.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var recipients: std.ArrayList(notifications.Recipient) = .empty;
    {
        var rows = try conn.query("SELECT id,email FROM users WHERE email_verified_at IS NOT NULL ORDER BY id LIMIT 200", &.{});
        defer rows.deinit();
        while (try rows.next()) try recipients.append(a, .{
            .id = try rows.int(0),
            .email = .{ .email = try a.dupe(u8, try rows.text(1)) },
            .locale = locale,
        });
    }
    for (recipients.items) |recipient| {
        dispatcher.send(state.gpa, ctx.io, recipient, ProjectPublished{ .project_id = project.id, .title = project.title }) catch |err| {
            std.log.warn("could not deliver project notification to user {d}: {t}", .{ recipient.id, err });
        };
    }
}

fn projectsPage(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const info = try loadSession(ctx, state, conn);
    const consumed = try state.flash.take(ctx);
    const actor = actorFrom(info.user);
    const records = try listProjects(conn, ctx.allocator(), actor);
    const items = try ctx.allocator().alloc(pages.Project, records.len);
    for (records, items) |record, *item| item.* = toPageProject(record);
    const props: pages.ProjectsProps = .{
        .projects = items,
        .can_create = if (info.user) |user| user.verified else false,
    };
    try state.adapter().render(ctx, "Projects", props, .{
        .shared = try sharedProps(ctx, state, conn, info, consumed),
        .errors = consumed.errors,
    });
}

fn renderAccount(
    ctx: *bazig.Context,
    state: *const State,
    conn: sqlite.Connection,
    info: SessionInfo,
    mode: Str,
    failure: ?Str,
    notice: ?Str,
    username: Str,
    email: Str,
    consumed: inertia.Consumed,
) !void {
    const props: pages.AccountProps = .{
        .mode = try ctx.allocator().dupe(u8, mode),
        .@"error" = failure,
        .notice = notice,
        .username = try ctx.allocator().dupe(u8, username),
        .email = try ctx.allocator().dupe(u8, email),
    };
    try state.adapter().render(ctx, "Account", props, .{
        .shared = try sharedProps(ctx, state, conn, info, consumed),
        .errors = consumed.errors,
    });
}

fn failAccount(
    ctx: *bazig.Context,
    state: *State,
    conn: sqlite.Connection,
    info: SessionInfo,
    mode: Str,
    message: Str,
    username: Str,
    email: Str,
) !void {
    ctx.status = .unprocessable_entity;
    const consumed = try state.flash.take(ctx);
    try renderAccount(ctx, state, conn, info, mode, message, null, username, email, consumed);
}

fn accountPage(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const info = try loadSession(ctx, state, conn);
    if (info.user == null) return ctx.redirect("/login");
    const consumed = try state.flash.take(ctx);
    try renderAccount(ctx, state, conn, info, "account", null, null, "", "", consumed);
}

fn loginPage(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const info = try loadSession(ctx, state, conn);
    if (info.user != null) return ctx.redirect("/account");
    const consumed = try state.flash.take(ctx);
    try renderAccount(ctx, state, conn, info, "login", null, null, "", "", consumed);
}

const LoginForm = struct {
    email: Str,
    password: Str,
    pub const rules = .{
        .email = .{ .required = true, .max = 254 },
        .password = .{ .required = true, .max = 256 },
    };
};

fn loginStore(ctx: *bazig.Context) !void {
    const form = try ctx.form() orelse return;
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const info = try loadSession(ctx, state, conn);
    if (!try auth.Browser.verifyCsrf(ctx, info.session, form)) return;
    if (info.user != null) return ctx.redirect("/account");
    const l = lang.select(ctx, .{});
    const email = form.get("email") orelse "";
    const invalid = try text(ctx, l, "server.account.invalid_login", .{});
    const fields = switch (form.decode(LoginForm)) {
        .valid => |valid| valid,
        .invalid => return failAccount(ctx, state, conn, info, "login", invalid, "", email),
    };
    info.browser.login(ctx, state.store(ctx, conn), info.session, fields.email, fields.password, false) catch |err| switch (err) {
        error.InvalidCredentials, error.InvalidSession => return failAccount(ctx, state, conn, info, "login", invalid, "", email),
        else => return err,
    };
    try ctx.redirect("/");
}

fn registerPage(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const info = try loadSession(ctx, state, conn);
    if (info.user != null) return ctx.redirect("/account");
    const consumed = try state.flash.take(ctx);
    try renderAccount(ctx, state, conn, info, "register", null, null, "", "", consumed);
}

const RegisterForm = struct {
    username: Str,
    email: Str,
    password: Str,
    pub const rules = .{
        .username = .{ .required = true, .min = 3, .max = 40 },
        .email = .{ .required = true, .max = 254 },
        .password = .{ .required = true, .min = 12, .max = 256 },
    };
};

fn registerStore(ctx: *bazig.Context) !void {
    const form = try ctx.form() orelse return;
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const info = try loadSession(ctx, state, conn);
    if (!try auth.Browser.verifyCsrf(ctx, info.session, form)) return;
    if (info.user != null) return ctx.redirect("/account");
    const l = lang.select(ctx, .{});
    const username = form.get("username") orelse "";
    const email = form.get("email") orelse "";
    const invalid = try text(ctx, l, "server.account.invalid_register", .{});
    const fields = switch (form.decode(RegisterForm)) {
        .valid => |valid| valid,
        .invalid => return failAccount(ctx, state, conn, info, "register", invalid, username, email),
    };
    _ = state.store(ctx, conn).register(fields.username, fields.email, fields.password, auth.timestamp(ctx)) catch |err| switch (err) {
        error.Constraint, error.InvalidEmail, error.InvalidName, error.InvalidPassword => return failAccount(ctx, state, conn, info, "register", invalid, username, email),
        else => return err,
    };
    try ctx.redirect("/verify");
}

fn verifyPage(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const info = try loadSession(ctx, state, conn);
    const consumed = try state.flash.take(ctx);
    try renderAccount(ctx, state, conn, info, "verify", null, null, "", "", consumed);
}

const VerifyForm = struct {
    code: Str,
    pub const rules = .{ .code = .{ .required = true, .min = 64, .max = 64 } };
};

fn verifyStore(ctx: *bazig.Context) !void {
    const form = try ctx.form() orelse return;
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const info = try loadSession(ctx, state, conn);
    if (!try auth.Browser.verifyCsrf(ctx, info.session, form)) return;
    const l = lang.select(ctx, .{});
    const invalid = try text(ctx, l, "server.account.invalid_verify", .{});
    const fields = switch (form.decode(VerifyForm)) {
        .valid => |valid| valid,
        .invalid => return failAccount(ctx, state, conn, info, "verify", invalid, "", ""),
    };
    state.store(ctx, conn).verifyEmail(fields.code, auth.timestamp(ctx)) catch |err| switch (err) {
        error.InvalidToken => return failAccount(ctx, state, conn, info, "verify", invalid, "", ""),
        else => return err,
    };
    try ctx.redirect("/login");
}

fn logoutStore(ctx: *bazig.Context) !void {
    const form = try ctx.form() orelse return;
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const info = try loadSession(ctx, state, conn);
    if (!try auth.Browser.verifyCsrf(ctx, info.session, form)) return;
    if (info.session.user_id != null) try info.browser.logout(ctx, state.store(ctx, conn), info.session);
    try ctx.redirect("/login");
}

fn inboxPage(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const info = try loadSession(ctx, state, conn);
    const user = info.user orelse return ctx.redirect("/login");
    const consumed = try state.flash.take(ctx);
    const inbox: notifications.Inbox = .{ .conn = conn.db(), .clock = state.clock };
    var page = try inbox.list(ctx.allocator(), user.id, .{ .limit = 50 });
    defer page.deinit();
    const items = try ctx.allocator().alloc(pages.InboxItem, page.items.len);
    for (page.items, items) |item, *slot| slot.* = .{
        .id = item.id,
        .kind = item.kind,
        .data = item.data,
        .read = item.read_ms != null,
        .created_ms = item.created_ms,
    };
    const props: pages.InboxProps = .{
        .items = items,
        .unread = @intCast(try inbox.unread(user.id)),
    };
    try state.adapter().render(ctx, "Inbox", props, .{
        .shared = try sharedProps(ctx, state, conn, info, consumed),
        .errors = consumed.errors,
    });
}

fn inboxRead(ctx: *bazig.Context) !void {
    const form = try ctx.form() orelse return;
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const info = try loadSession(ctx, state, conn);
    if (!try auth.Browser.verifyCsrf(ctx, info.session, form)) return;
    const user = info.user orelse return ctx.redirect("/login");
    const inbox: notifications.Inbox = .{ .conn = conn.db(), .clock = state.clock };
    _ = try inbox.markAllRead(user.id);
    try ctx.redirect("/inbox");
}

const LocaleSwitch = struct {
    locale: Str,
    redirect: Str = "/",
    pub const rules = .{
        .locale = .{ .required = true, .max = 35 },
        .redirect = .{ .max = 256 },
    };
};

fn updateLocale(ctx: *bazig.Context) !void {
    switch (try bazig.validation.body(ctx, LocaleSwitch)) {
        .valid => |input| {
            const resolved = lang.resolve(input.locale);
            const cookie = try std.fmt.allocPrint(ctx.allocator(), "locale={s}; Path=/; SameSite=Lax", .{resolved.tag()});
            try ctx.setCookie(cookie);
            const dest = if (std.mem.startsWith(u8, input.redirect, "/") and !std.mem.startsWith(u8, input.redirect, "//")) input.redirect else "/";
            return ctx.redirect(dest);
        },
        .invalid, .unsupported, .malformed => return ctx.redirect("/"),
    }
}

const ApiActor = struct { session: auth.Session, user: pages.User };
const ApiAuth = union(enum) { ok: ApiActor, unauthorized: Str, forbidden: Str };

fn apiAuth(ctx: *bazig.Context, state: *const State, conn: sqlite.Connection, need_csrf: bool) !ApiAuth {
    const l = lang.select(ctx, .{});
    const store = state.store(ctx, conn);
    const browser = auth.Browser{ .secure = state.secure };
    const session = try browser.current(ctx, store) orelse
        return .{ .unauthorized = try text(ctx, l, "server.error.unauthorized", .{}) };
    const uid = session.user_id orelse
        return .{ .unauthorized = try text(ctx, l, "server.error.unauthorized", .{}) };
    const user = try loadUser(ctx, conn, uid) orelse
        return .{ .unauthorized = try text(ctx, l, "server.error.unauthorized", .{}) };
    if (need_csrf) {
        const token = ctx.header("x-csrf-token") orelse "";
        if (!session.matches(token)) return .{ .forbidden = try text(ctx, l, "server.error.stale", .{}) };
        if (!user.verified) return .{ .forbidden = try text(ctx, l, "server.error.verify", .{}) };
    }
    return .{ .ok = .{ .session = session, .user = user } };
}

fn optionalActor(ctx: *bazig.Context, state: *const State, conn: sqlite.Connection) !Actor {
    const browser = auth.Browser{ .secure = state.secure };
    const session = try browser.current(ctx, state.store(ctx, conn)) orelse return .{};
    const uid = session.user_id orelse return .{};
    const user = try loadUser(ctx, conn, uid) orelse return .{};
    return actorFrom(user);
}

fn listProjectsApi(ctx: *bazig.Context, _: contracts.list_projects.Input) !contracts.list_projects.Response {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const actor = try optionalActor(ctx, state, conn);
    const items = try listProjects(conn, ctx.allocator(), actor);
    return .{ .ok = .{ .items = items } };
}

fn getProjectApi(ctx: *bazig.Context, in: contracts.get_project.Input) !contracts.get_project.Response {
    const l = lang.select(ctx, .{});
    const missing_detail = try text(ctx, l, "server.error.not_found", .{});
    if (in.params.id <= 0) return .{ .not_found = .{ .detail = missing_detail } };
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const actor = try optionalActor(ctx, state, conn);
    const project = try loadProject(conn, ctx.allocator(), in.params.id, actor) orelse
        return .{ .not_found = .{ .detail = missing_detail } };
    const grant: Grant = .{ .owner_id = project.owner_id, .published = project.published };
    if (!auth.can(Policy, actor, .view, grant)) return .{ .not_found = .{ .detail = missing_detail } };
    return .{ .ok = project };
}

fn createProjectApi(ctx: *bazig.Context, in: contracts.create_project.Input) !contracts.create_project.Response {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const actor = switch (try apiAuth(ctx, state, conn, true)) {
        .ok => |ok| ok,
        .unauthorized => |detail| return .{ .unauthorized = .{ .detail = detail } },
        .forbidden => |detail| return .{ .forbidden = .{ .detail = detail } },
    };
    const now = auth.timestamp(ctx);
    try conn.exec("INSERT INTO projects(owner_id,title,summary,status,created_at,updated_at) VALUES(?,?,?,?,?,?)", &.{
        .{ .int = actor.user.id },
        .{ .text = in.body.title },
        .{ .text = in.body.summary },
        .{ .text = "draft" },
        .{ .int = now },
        .{ .int = now },
    });
    const id = conn.lastInsertRowId();
    const project = (try loadProject(conn, ctx.allocator(), id, actorFrom(actor.user))) orelse return error.MissingProject;
    return .{ .created = project };
}

fn updateProjectApi(ctx: *bazig.Context, in: contracts.update_project.Input) !contracts.update_project.Response {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const actor = switch (try apiAuth(ctx, state, conn, true)) {
        .ok => |ok| ok,
        .unauthorized => |detail| return .{ .unauthorized = .{ .detail = detail } },
        .forbidden => |detail| return .{ .forbidden = .{ .detail = detail } },
    };
    const l = lang.select(ctx, .{});
    const missing_detail = try text(ctx, l, "server.error.not_found", .{});
    if (in.params.id <= 0) return .{ .not_found = .{ .detail = missing_detail } };
    const project = try loadProject(conn, ctx.allocator(), in.params.id, actorFrom(actor.user)) orelse
        return .{ .not_found = .{ .detail = missing_detail } };
    const grant: Grant = .{ .owner_id = project.owner_id, .published = project.published };
    if (!auth.can(Policy, actorFrom(actor.user), .edit, grant))
        return .{ .forbidden = .{ .detail = try text(ctx, l, "server.error.forbidden", .{}) } };
    try conn.exec("UPDATE projects SET title=?, summary=?, updated_at=? WHERE id=?", &.{
        .{ .text = in.body.title },
        .{ .text = in.body.summary },
        .{ .int = auth.timestamp(ctx) },
        .{ .int = in.params.id },
    });
    const updated = (try loadProject(conn, ctx.allocator(), in.params.id, actorFrom(actor.user))) orelse return error.MissingProject;
    return .{ .ok = updated };
}

fn deleteProjectApi(ctx: *bazig.Context, in: contracts.delete_project.Input) !contracts.delete_project.Response {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const actor = switch (try apiAuth(ctx, state, conn, true)) {
        .ok => |ok| ok,
        .unauthorized => |detail| return .{ .unauthorized = .{ .detail = detail } },
        .forbidden => |detail| return .{ .forbidden = .{ .detail = detail } },
    };
    const l = lang.select(ctx, .{});
    const missing_detail = try text(ctx, l, "server.error.not_found", .{});
    if (in.params.id <= 0) return .{ .not_found = .{ .detail = missing_detail } };
    const project = try loadProject(conn, ctx.allocator(), in.params.id, actorFrom(actor.user)) orelse
        return .{ .not_found = .{ .detail = missing_detail } };
    const grant: Grant = .{ .owner_id = project.owner_id, .published = project.published };
    if (!auth.can(Policy, actorFrom(actor.user), .delete, grant))
        return .{ .forbidden = .{ .detail = try text(ctx, l, "server.error.forbidden", .{}) } };
    try conn.exec("DELETE FROM projects WHERE id=?", &.{.{ .int = in.params.id }});
    return .{ .no_content = {} };
}

fn publishProjectApi(ctx: *bazig.Context, in: contracts.publish_project.Input) !contracts.publish_project.Response {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const actor = switch (try apiAuth(ctx, state, conn, true)) {
        .ok => |ok| ok,
        .unauthorized => |detail| return .{ .unauthorized = .{ .detail = detail } },
        .forbidden => |detail| return .{ .forbidden = .{ .detail = detail } },
    };
    const l = lang.select(ctx, .{});
    const missing_detail = try text(ctx, l, "server.error.not_found", .{});
    if (in.params.id <= 0) return .{ .not_found = .{ .detail = missing_detail } };
    var project = try loadProject(conn, ctx.allocator(), in.params.id, actorFrom(actor.user)) orelse
        return .{ .not_found = .{ .detail = missing_detail } };
    const grant: Grant = .{ .owner_id = project.owner_id, .published = project.published };
    if (!auth.can(Policy, actorFrom(actor.user), .publish, grant))
        return .{ .forbidden = .{ .detail = try text(ctx, l, "server.error.forbidden", .{}) } };
    if (!project.published) {
        const now = auth.timestamp(ctx);
        try conn.exec("UPDATE projects SET status='published', published_at=coalesce(published_at, ?), updated_at=? WHERE id=?", &.{
            .{ .int = now },
            .{ .int = now },
            .{ .int = in.params.id },
        });
        project = (try loadProject(conn, ctx.allocator(), in.params.id, actorFrom(actor.user))) orelse return error.MissingProject;
        try notifyPublished(ctx, state, conn, project, l.tag());
    }
    return .{ .ok = project };
}

fn unpublishProjectApi(ctx: *bazig.Context, in: contracts.unpublish_project.Input) !contracts.unpublish_project.Response {
    const state = try ctx.service(State);
    const conn = try state.pool.acquire();
    defer state.pool.release(conn);
    const actor = switch (try apiAuth(ctx, state, conn, true)) {
        .ok => |ok| ok,
        .unauthorized => |detail| return .{ .unauthorized = .{ .detail = detail } },
        .forbidden => |detail| return .{ .forbidden = .{ .detail = detail } },
    };
    const l = lang.select(ctx, .{});
    const missing_detail = try text(ctx, l, "server.error.not_found", .{});
    if (in.params.id <= 0) return .{ .not_found = .{ .detail = missing_detail } };
    const project = try loadProject(conn, ctx.allocator(), in.params.id, actorFrom(actor.user)) orelse
        return .{ .not_found = .{ .detail = missing_detail } };
    const grant: Grant = .{ .owner_id = project.owner_id, .published = project.published };
    if (!auth.can(Policy, actorFrom(actor.user), .unpublish, grant))
        return .{ .forbidden = .{ .detail = try text(ctx, l, "server.error.forbidden", .{}) } };
    try conn.exec("UPDATE projects SET status='draft', published_at=NULL, updated_at=? WHERE id=?", &.{
        .{ .int = auth.timestamp(ctx) },
        .{ .int = in.params.id },
    });
    const updated = (try loadProject(conn, ctx.allocator(), in.params.id, actorFrom(actor.user))) orelse return error.MissingProject;
    return .{ .ok = updated };
}
