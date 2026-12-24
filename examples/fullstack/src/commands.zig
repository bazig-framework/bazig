const std = @import("std");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const auth = @import("bazig_auth");
const app = @import("app.zig");

pub const Options = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    migrations: []const db.Migration,
    seeders: []const db.Seeder,
};

const names = [_][]const u8{ "migrate", "migrate:status", "migrate:rollback", "migrate:reset", "migrate:fresh", "db:seed", "db:backup", "user:create" };

fn fail(comptime format: []const u8, args: anytype) error{CommandFailed} {
    std.debug.print("bazig: " ++ format ++ "\n", args);
    return error.CommandFailed;
}

fn known(name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

pub fn run(options: Options, args: []const []const u8, out: *std.Io.Writer, input: *std.Io.Reader) !void {
    if (args.len == 0 or !known(args[0])) return fail("unknown command {s}", .{if (args.len == 0) "" else args[0]});
    const name = args[0];
    const takes_path = std.mem.eql(u8, name, "db:backup") or std.mem.eql(u8, name, "user:create");
    const fresh_seed = args.len == 2 and std.mem.eql(u8, name, "migrate:fresh") and std.mem.eql(u8, args[1], "--seed");
    if (if (takes_path) args.len != 2 else args.len > 1 and !fresh_seed) return fail("unexpected arguments for {s}", .{name});
    const path = try options.gpa.dupeSentinel(u8, options.path, 0);
    defer options.gpa.free(path);
    var conn = sqlite.Connection.open(path, .{}) catch |err| return fail("cannot open database {s}: {t}", .{ options.path, err });
    defer conn.close();
    const actions = [_]struct { []const u8, db.MigrateAction }{
        .{ "migrate", .up },
        .{ "migrate:status", .status },
        .{ "migrate:rollback", .rollback },
        .{ "migrate:reset", .reset },
        .{ "migrate:fresh", .fresh },
    };
    for (actions) |entry| if (std.mem.eql(u8, entry[0], name)) {
        db.migrate(conn.db(), options.gpa, options.migrations, entry[1], out) catch |err| return fail("{s} failed: {t}", .{ name, err });
        if (fresh_seed) db.seed(conn.db(), options.io, options.gpa, options.seeders, out) catch |err| return fail("db:seed failed: {t}", .{err});
        return;
    };
    if (std.mem.eql(u8, name, "db:seed")) {
        return db.seed(conn.db(), options.io, options.gpa, options.seeders, out) catch |err| fail("db:seed failed: {t}", .{err});
    }
    if (std.mem.eql(u8, name, "db:backup")) {
        conn.exec("VACUUM INTO ?", &.{.{ .text = args[1] }}) catch |err| return fail("db:backup failed: {t}", .{err});
        return out.print("Backed up to {s}\n", .{args[1]});
    }
    const line = input.takeDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => input.buffered(),
        else => return fail("cannot read the password: {t}", .{err}),
    };
    const password = std.mem.trimEnd(u8, line, "\r\n");
    var fake: auth.FakeNotifier = .{};
    const store: auth.Store = .{ .conn = conn.db(), .io = options.io, .gpa = options.gpa, .notifier = fake.notifier() };
    const now = std.Io.Clock.real.now(options.io).toSeconds();
    const email = try std.fmt.allocPrint(options.gpa, "{s}@example.test", .{args[1]});
    defer options.gpa.free(email);
    const uid = store.register(args[1], email, password, now) catch |err| switch (err) {
        error.InvalidName => return fail("usernames are 3-40 letters, digits, '_' or '-'", .{}),
        error.InvalidPassword => return fail("passwords are 12-256 bytes", .{}),
        error.Constraint => return fail("user {s} already exists", .{args[1]}),
        error.InvalidEmail => return fail("invalid generated email for {s}", .{args[1]}),
        else => return err,
    };
    try conn.exec("UPDATE users SET email_verified_at=? WHERE id=?", &.{ .{ .int = now }, .{ .int = uid } });
    try out.print("Created user {s} <{s}>\n", .{ args[1], email });
}
