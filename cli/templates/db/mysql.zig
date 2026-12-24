const std = @import("std");
const bazig_db = @import("bazig_db");
const my = @import("bazig_mysql");

pub const name = "mysql";
pub const is_sqlite = false;
pub const source_var = "DB_URL";
pub const default_source = "";
pub const registration_open = true;

pub fn source(env: anytype) ![]const u8 {
    return env.get(source_var) orelse if (default_source.len > 0) default_source else error.MissingDatabaseUrl;
}

pub const Connection = struct {
    inner: my.Connection,

    pub fn db(self: Connection) bazig_db.Conn {
        return self.inner.db();
    }

    pub fn close(self: *Connection) void {
        self.inner.close();
    }
};

pub const Pool = struct {
    inner: my.Pool,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, url: []const u8, options: bazig_db.PoolOptions) !Pool {
        var cfg = try my.Config.parseUrl(gpa, url);
        defer cfg.deinit(gpa);
        return .{ .inner = try my.Pool.init(gpa, io, cfg, options), .gpa = gpa };
    }

    pub fn deinit(pool: *Pool) void {
        pool.inner.deinit();
    }

    pub fn acquire(pool: *Pool) !Connection {
        return .{ .inner = try pool.inner.acquire() };
    }

    pub fn release(pool: *Pool, conn: Connection) void {
        pool.inner.release(conn.inner);
    }
};

pub fn open(gpa: std.mem.Allocator, io: std.Io, url: []const u8) !Connection {
    var cfg = try my.Config.parseUrl(gpa, url);
    defer cfg.deinit(gpa);
    return .{ .inner = try my.Connection.connect(gpa, io, cfg) };
}

pub const testing = struct {
    pub const Db = struct {
        pool: Pool,
        admin: ?my.Connection = null,
        name_buf: [64]u8 = undefined,
        name_len: usize = 0,

        /// Deinitialize `pool` before calling this to drop the test database.
        pub fn deinit(self: *Db) void {
            if (self.admin) |*conn| {
                var drop_buf: [96]u8 = undefined;
                const drop = std.fmt.bufPrint(&drop_buf, "DROP DATABASE {s}", .{self.name()}) catch unreachable;
                conn.db().script(drop) catch |err| std.debug.print("bazig test database cleanup failed: {t}\n", .{err});
                conn.close();
            }
            self.admin = null;
        }

        pub fn name(self: *const Db) []const u8 {
            return self.name_buf[0..self.name_len];
        }
    };

    fn testEnv(gpa: std.mem.Allocator) !std.process.Environ.Map {
        const bazig = @import("bazig");
        var base = try std.testing.environ.createMap(gpa);
        defer base.deinit();
        for ([_][]const u8{ ".env", "../.env" }) |path| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(65536)) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer gpa.free(bytes);
            return bazig.Config.mergeDotEnv(gpa, &base, bytes);
        }
        return base.clone(gpa);
    }

    pub fn open(gpa: std.mem.Allocator, io: std.Io) !Db {
        const prefix = "BAZIG_TEST_MYSQL_";
        var env = try testEnv(gpa);
        defer env.deinit();
        const raw = env.get(prefix ++ "URL") orelse return error.SkipZigTest;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var cfg = if (std.mem.find(u8, raw, "://") != null) try my.Config.parseUrl(arena, raw) else blk: {
            var c = my.Config{ .sslmode = .disable };
            var parts = std.mem.splitScalar(u8, raw, ':');
            c.host = parts.first();
            if (parts.next()) |port| c.port = try std.fmt.parseInt(u16, port, 10);
            c.user = env.get(prefix ++ "USER") orelse c.user;
            c.password = env.get(prefix ++ "PWD") orelse "";
            c.database = env.get(prefix ++ "DB") orelse c.database;
            break :blk c;
        };
        cfg.database = "";
        var admin = try my.Connection.connect(gpa, io, cfg);
        errdefer admin.close();
        var db: Db = .{ .pool = undefined };
        var random: [8]u8 = undefined;
        io.random(&random);
        const hex = std.fmt.bytesToHex(random, .lower);
        const db_name = std.fmt.bufPrint(&db.name_buf, "bazig_test_app_{s}", .{hex[0..]}) catch unreachable;
        db.name_len = db_name.len;
        var sql_buf: [96]u8 = undefined;
        try admin.db().script(try std.fmt.bufPrint(&sql_buf, "CREATE DATABASE {s}", .{db_name}));
        errdefer {
            var drop_buf: [96]u8 = undefined;
            admin.db().script(std.fmt.bufPrint(&drop_buf, "DROP DATABASE {s}", .{db_name}) catch unreachable) catch {};
        }
        cfg.database = db_name;
        db.pool = .{ .inner = try my.Pool.init(gpa, io, cfg, .{ .size = 1 }), .gpa = gpa };
        db.admin = admin;
        return db;
    }
};
