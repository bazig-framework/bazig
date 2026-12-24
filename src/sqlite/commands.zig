const std = @import("std");
const db = @import("root.zig");

pub const Options = struct {
    io: std.Io,
    /// Thread-safe allocator for Argon2id hashing and temporary strings.
    gpa: std.mem.Allocator,
    /// Borrowed for the call.
    path: []const u8,
    migrations: []const db.Migration,
    seeders: []const db.Seeder,
};

const names = [_][]const u8{ "migrate", "migrate:status", "migrate:rollback", "migrate:reset", "migrate:fresh", "db:seed", "db:backup", "user:create" };

pub fn known(name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

fn fail(comptime format: []const u8, args: anytype) error{CommandFailed} {
    std.debug.print("bazig: " ++ format ++ "\n", args);
    return error.CommandFailed;
}

/// Failures are printed to standard error and return `error.CommandFailed`.
pub fn run(options: Options, args: []const []const u8, out: *std.Io.Writer, input: *std.Io.Reader) !void {
    if (args.len == 0 or !known(args[0])) return fail("unknown command {s}", .{if (args.len == 0) "" else args[0]});
    const name = args[0];
    const takes_path = std.mem.eql(u8, name, "db:backup") or std.mem.eql(u8, name, "user:create");
    const fresh_seed = args.len == 2 and std.mem.eql(u8, name, "migrate:fresh") and std.mem.eql(u8, args[1], "--seed");
    if (if (takes_path) args.len != 2 else args.len > 1 and !fresh_seed) return fail("unexpected arguments for {s}", .{name});
    const path = try options.gpa.dupeSentinel(u8, options.path, 0);
    defer options.gpa.free(path);
    var conn = db.Connection.open(path, .{}) catch |err| return fail("cannot open database {s}: {t}", .{ options.path, err });
    defer conn.close();
    execute(conn, options, args, fresh_seed, out, input) catch |err| switch (err) {
        error.CommandFailed => return error.CommandFailed,
        error.Sqlite, error.Constraint, error.Busy => return fail("{s} failed: {t}: {s}", .{ name, err, conn.errorMessage() }),
        else => return fail("{s} failed: {t}", .{ name, err }),
    };
}

fn execute(conn: db.Connection, options: Options, args: []const []const u8, fresh_seed: bool, out: *std.Io.Writer, input: *std.Io.Reader) !void {
    const name = args[0];
    const actions = [_]struct { []const u8, db.MigrateAction }{
        .{ "migrate", .up },
        .{ "migrate:status", .status },
        .{ "migrate:rollback", .rollback },
        .{ "migrate:reset", .reset },
        .{ "migrate:fresh", .fresh },
    };
    for (actions) |entry| if (std.mem.eql(u8, entry[0], name)) {
        try db.migrate(conn, options.migrations, entry[1], out);
        if (fresh_seed) try db.seed(conn, options.io, options.gpa, options.seeders, out);
        return;
    };
    if (std.mem.eql(u8, name, "db:seed")) return db.seed(conn, options.io, options.gpa, options.seeders, out);
    if (std.mem.eql(u8, name, "db:backup")) {
        try conn.exec("VACUUM INTO ?", &.{.{ .text = args[1] }});
        return out.print("Backed up to {s}\n", .{args[1]});
    }
    const line = input.takeDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => input.buffered(),
        else => return fail("cannot read the password: {t}", .{err}),
    };
    const password = std.mem.trimEnd(u8, line, "\r\n");
    db.auth.register(conn, options.io, options.gpa, args[1], password) catch |err| switch (err) {
        error.InvalidName => return fail("usernames are 3-40 letters, digits, '_' or '-'", .{}),
        error.InvalidPassword => return fail("passwords are 12-256 bytes", .{}),
        error.Constraint => return fail("user {s} already exists", .{args[1]}),
        else => return err,
    };
    try out.print("Created user {s}\n", .{args[1]});
}
