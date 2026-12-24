const std = @import("std");
const bazig = @import("bazig");
const auth = @import("bazig_auth");
const database = @import("database");
const routes = @import("routes.zig");
const App = routes.App;
const t = std.testing;

const Fixture = struct {
    state: App,
    db: database.testing.Db,
    fake: auth.FakeNotifier = .{},
    app: bazig.Application,

    fn init(fixture: *Fixture) !void {
        fixture.fake = .{};
        fixture.db = try database.testing.open(t.allocator, t.io);
        errdefer fixture.db.deinit();
        fixture.state = .{
            .pool = fixture.db.pool,
            .notifier = fixture.fake.notifier(),
            .secure = true,
            .roles = true,
        };
        errdefer fixture.state.pool.deinit();
        {
            const conn = try fixture.state.pool.acquire();
            defer fixture.state.pool.release(conn);
            var buffer: [512]u8 = undefined;
            var log: std.Io.Writer = .fixed(&buffer);
            try database.migrate(conn.db(), t.allocator, true, .up, &log);
        }
        fixture.app = try bazig.Application.init(t.allocator, .{});
        errdefer fixture.app.deinit();
        try fixture.app.provide(&fixture.state);
        try routes.register(&fixture.app);
        fixture.app.finalize();
    }

    fn deinit(fixture: *Fixture) void {
        fixture.app.deinit();
        fixture.state.pool.deinit();
        fixture.db.deinit();
    }
};

fn token(res: *const bazig.testing.Response) ![]const u8 {
    const marker = "name=\"_csrf\" value=\"";
    const start = (std.mem.find(u8, res.body, marker) orelse return error.MissingToken) + marker.len;
    if (res.body.len < start + 64) return error.MissingToken;
    return res.body[start..][0..64];
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

test "notes validate and escape input, scope changes and persist CRUD" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var br: bazig.testing.Browser = .init(&f.app, t.allocator, t.io);
    defer br.deinit();
    var buf: [512]u8 = undefined;
    if (routes.private) {
        var guest = try br.get("/notes");
        defer guest.deinit();
        try guest.expectStatus(.see_other);
        var login = try br.get("/login");
        defer login.deinit();
        const params = try std.fmt.bufPrint(&buf, "_csrf={s}&email=ash@example.org&password=time+for+coffee&username=ash", .{try token(&login)});
        if (comptime database.registration_open) {
            var created = try br.postForm("/register", params);
            defer created.deinit();
            try created.expectStatus(.see_other);
        } else {
            {
                const raw = try f.state.pool.acquire();
                defer f.state.pool.release(raw);
                const now = std.Io.Clock.real.now(t.io).toSeconds();
                var fake: auth.FakeNotifier = .{};
                const store: auth.Store = .{ .conn = raw.db(), .io = t.io, .gpa = t.allocator, .notifier = fake.notifier() };
                const uid = try store.register("ash", "ash@example.org", "time for coffee", now);
                const update_sql = if (raw.db().dialect == .postgres) "UPDATE users SET email_verified_at=$1 WHERE id=$2" else "UPDATE users SET email_verified_at=? WHERE id=?";
                try raw.db().exec(update_sql, &.{ .{ .int = now }, .{ .int = uid } });
            }
        }
        var signed = try br.postForm("/login", params);
        defer signed.deinit();
        try signed.expectStatus(.see_other);
    }
    var first = try br.request(.GET, "/notes", "", &.{.{ .name = "Accept-Language", .value = "fr" }});
    defer first.deinit();
    try first.expectStatus(.ok);
    try t.expect(contains(first.body, "Ajouter"));
    const csrf = try token(&first);
    var denied = try br.postForm("/notes", "body=ignored");
    defer denied.deinit();
    try denied.expectStatus(.forbidden);
    var empty = try br.postForm("/notes", try std.fmt.bufPrint(&buf, "_csrf={s}&body=", .{csrf}));
    defer empty.deinit();
    try empty.expectStatus(.unprocessable_entity);
    var added = try br.postForm("/notes", try std.fmt.bufPrint(&buf, "_csrf={s}&body=%3Chello%3E", .{csrf}));
    defer added.deinit();
    try added.expectStatus(.see_other);
    var list = try br.get("/notes");
    defer list.deinit();
    try t.expect(contains(list.body, "&lt;hello&gt;"));
    var updated = try br.postForm("/notes/update", try std.fmt.bufPrint(&buf, "_csrf={s}&id=1&body=updated", .{csrf}));
    defer updated.deinit();
    try updated.expectStatus(.see_other);
    var edited = try br.get("/notes");
    defer edited.deinit();
    try t.expect(contains(edited.body, "updated"));
    if (routes.private) {
        const raw = try f.state.pool.acquire();
        defer f.state.pool.release(raw);
        const model = @import("models/note.zig");
        try t.expect(!try model.update(raw.db(), 2, 1, "forbidden"));
        try t.expect(!try model.remove(raw.db(), 2, 1));
    }
    var removed = try br.postForm("/notes/delete", try std.fmt.bufPrint(&buf, "_csrf={s}&id=1", .{csrf}));
    defer removed.deinit();
    try removed.expectStatus(.see_other);
    var final = try br.get("/notes");
    defer final.deinit();
    try t.expect(!contains(final.body, "updated"));
    {
        const raw = try f.state.pool.acquire();
        defer f.state.pool.release(raw);
        for (0..50) |_| try @import("models/note.zig").create(raw.db(), if (routes.private) 1 else 0, &@as([500]u8, @splat('x')));
    }
    var full = try br.postForm("/notes", "_csrf=" ++ csrf[0..64].* ++ "&body=" ++ @as([8192]u8, @splat('y')));
    defer full.deinit();
    try full.expectStatus(.unprocessable_entity);
}
