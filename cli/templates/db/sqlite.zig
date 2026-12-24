const std = @import("std");
const bazig_db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");

pub const name = "sqlite";
pub const is_sqlite = true;
pub const source_var = "DB_DATABASE";
pub const default_source = "storage/app.sqlite";
pub const registration_open = true;

pub fn source(env: anytype) ![]const u8 {
    return env.get(source_var) orelse default_source;
}

pub const Connection = struct {
    inner: sqlite.Connection,

    pub fn db(self: Connection) bazig_db.Conn {
        return self.inner.db();
    }

    pub fn close(self: *Connection) void {
        self.inner.close();
    }
};

pub const Pool = struct {
    inner: sqlite.Pool,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, path: []const u8, options: bazig_db.PoolOptions) !Pool {
        return .{ .inner = try sqlite.Pool.init(gpa, io, path, .{ .size = options.size, .name = options.name, .metrics = options.metrics, .faults = options.faults }), .gpa = gpa };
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

pub fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Connection {
    _ = io;
    const owned = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(owned);
    return .{ .inner = try sqlite.Connection.open(owned, .{}) };
}

pub const testing = struct {
    pub const Db = struct {
        pool: Pool,

        pub fn deinit(_: *Db) void {}
    };

    pub fn open(gpa: std.mem.Allocator, io: std.Io) !Db {
        return .{ .pool = try Pool.init(gpa, io, ":memory:", .{ .size = 1 }) };
    }
};
