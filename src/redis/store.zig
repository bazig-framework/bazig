//! Shared cache and lease operations on a borrowed Redis pool.
const std = @import("std");
const redis = @import("root.zig");
const cache = @import("bazig_cache");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Store = @This();

pool: *redis.Pool,
gpa: Allocator,
prefix: Bytes,
fill_lease_ms: u32 = 30000,

pub fn init(pool: *redis.Pool, prefix: Bytes) !Store {
    if (prefix.len == 0 or prefix.len > 128 or std.mem.findScalar(u8, prefix, ':') != null) return error.InvalidPrefix;
    return .{ .pool = pool, .gpa = pool.gpa, .prefix = prefix };
}

const KeyBuf = [1160]u8;
fn name(self: Store, buf: *KeyBuf, kind: Bytes, key: Bytes) !Bytes {
    if (key.len == 0 or key.len > 1024) return error.InvalidKey;
    return std.fmt.bufPrint(buf, "{s}:{s}:{s}", .{ self.prefix, kind, key });
}

fn call(self: Store, cmd: redis.Command) !redis.Reply {
    var c = try self.pool.acquire();
    defer self.pool.release(c);
    return c.command(self.gpa, cmd);
}

fn script(self: Store, source: Bytes, keys: redis.Command, args: redis.Command) !redis.Reply {
    var c = try self.pool.acquire();
    defer self.pool.release(c);
    return c.eval(self.gpa, source, keys, args);
}

fn validate(opt: cache.Options) !void {
    if (opt.tags.len != 0 or opt.stale_ms != 0) return error.UnsupportedCapability;
    if (opt.ttl_ms == 0) return error.InvalidTtl;
}

fn write(self: Store, key: Bytes, value: Bytes, opt: cache.Options, nx: bool) !bool {
    try validate(opt);
    var buf: KeyBuf = undefined;
    var ttl: [20]u8 = undefined;
    var cmd: [6]Bytes = undefined;
    cmd[0..3].* = .{ "SET", try self.name(&buf, "data", key), value };
    var n: usize = 3;
    if (opt.ttl_ms) |ms| {
        cmd[3] = "PX";
        cmd[4] = try std.fmt.bufPrint(&ttl, "{d}", .{ms});
        n += 2;
    }
    if (nx) {
        cmd[n] = "NX";
        n += 1;
    }
    var r = try self.call(cmd[0..n]);
    defer r.deinit();
    if (nx and r.value == .nil) return false;
    if (r.value != .string or !std.mem.eql(u8, r.value.string, "OK")) return error.CommandFailed;
    return true;
}

pub fn put(self: Store, key: Bytes, value: Bytes, opt: cache.Options) !void {
    _ = try self.write(key, value, opt, false);
}
pub fn forever(self: Store, key: Bytes, value: Bytes) !void {
    try self.put(key, value, .{});
}
pub fn add(self: Store, key: Bytes, value: Bytes, opt: cache.Options) !bool {
    return self.write(key, value, opt, true);
}

fn read(self: Store, a: Allocator, key: Bytes, op: Bytes) !?[]u8 {
    var buf: KeyBuf = undefined;
    var r = try self.call(&.{ op, try self.name(&buf, "data", key) });
    defer r.deinit();
    return switch (r.value) {
        .nil => null,
        .string => |s| try a.dupe(u8, s),
        else => error.CommandFailed,
    };
}
/// The caller owns the returned copy.
pub fn get(self: Store, a: Allocator, key: Bytes) !?[]u8 {
    return self.read(a, key, "GET");
}
/// The caller owns the returned copy.
pub fn pull(self: Store, a: Allocator, key: Bytes) !?[]u8 {
    return self.read(a, key, "GETDEL");
}
pub fn has(self: Store, key: Bytes) !bool {
    var buf: KeyBuf = undefined;
    var r = try self.call(&.{ "EXISTS", try self.name(&buf, "data", key) });
    defer r.deinit();
    if (r.value != .integer) return error.CommandFailed;
    return r.value.integer == 1;
}
pub fn forget(self: Store, key: Bytes) !bool {
    var data: KeyBuf = undefined;
    var fill: KeyBuf = undefined;
    var r = try self.script("redis.call('DEL',KEYS[2]) return redis.call('DEL',KEYS[1])", &.{ try self.name(&data, "data", key), try self.name(&fill, "fill", key) }, &.{});
    defer r.deinit();
    if (r.value != .integer) return error.CommandFailed;
    return r.value.integer == 1;
}
pub fn flushTag(_: Store, _: Bytes) !usize {
    return error.UnsupportedCapability;
}

fn change(self: Store, key: Bytes, amount: i64) !i64 {
    var buf: KeyBuf = undefined;
    var delta: [20]u8 = undefined;
    var r = try self.script("if redis.call('EXISTS',KEYS[1])==0 then return false end redis.call('INCRBY',KEYS[1],ARGV[1]) return redis.call('GET',KEYS[1])", &.{try self.name(&buf, "data", key)}, &.{try std.fmt.bufPrint(&delta, "{d}", .{amount})});
    defer r.deinit();
    return switch (r.value) {
        .nil => error.Missing,
        .string => |s| try std.fmt.parseInt(i64, s, 10),
        else => error.CommandFailed,
    };
}
pub fn increment(self: Store, key: Bytes, amount: u63) !i64 {
    return self.change(key, amount);
}
pub fn decrement(self: Store, key: Bytes, amount: u63) !i64 {
    return self.change(key, -@as(i64, amount));
}

pub fn getMany(self: Store, gpa: Allocator, keys: []const Bytes) !cache.Batch {
    if (keys.len > self.pool.config.limits.max_commands) return error.BatchTooLarge;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const values = try a.alloc(?Bytes, keys.len);
    if (keys.len > 0) {
        const cmd = try a.alloc(Bytes, keys.len + 1);
        cmd[0] = "MGET";
        var buf: KeyBuf = undefined;
        for (cmd[1..], keys) |*entry, key| entry.* = try a.dupe(u8, try self.name(&buf, "data", key));
        var r = try self.call(cmd);
        defer r.deinit();
        if (r.value != .array or r.value.array.len != keys.len) return error.CommandFailed;
        for (r.value.array, values) |v, *dest| dest.* = switch (v) {
            .nil => null,
            .string => |s| try a.dupe(u8, s),
            else => return error.CommandFailed,
        };
    }
    return .{ .arena = arena, .values = values };
}

pub fn putMany(self: Store, items: []const cache.Pair, opt: cache.Options) !void {
    if (items.len > self.pool.config.limits.max_commands) return error.BatchTooLarge;
    for (items) |pair| try self.put(pair.key, pair.value, opt);
}

pub fn locks(self: Store) Locks {
    return .{ .store = self, .io = self.pool.io };
}

pub const Locks = struct {
    store: Store,
    io: std.Io,
    kind: Bytes = "lock",
    pub const Owner = [16]u8;

    pub fn acquire(self: Locks, key: Bytes, ms: u32, wait_ms: u32) !Owner {
        return cache.acquireLease(Owner, self, key, ms, wait_ms);
    }
    pub fn tryAcquire(self: Locks, key: Bytes, ms: u32) !?Owner {
        if (ms == 0) return error.InvalidLease;
        var buf: KeyBuf = undefined;
        var token: Owner = undefined;
        try self.io.randomSecure(&token);
        var ttl: [20]u8 = undefined;
        const cmd: redis.Command = &.{ "SET", try self.store.name(&buf, self.kind, key), &token, "NX", "PX", try std.fmt.bufPrint(&ttl, "{d}", .{ms}) };
        const sent = blk: {
            var c = try self.store.pool.acquire();
            defer self.store.pool.release(c);
            break :blk c.command(self.store.gpa, cmd);
        };
        var r = sent catch |err| {
            // Redis may have granted the lease before the reply was lost.
            self.release(key, token) catch {};
            return err;
        };
        defer r.deinit();
        if (r.value == .nil) return null;
        if (r.value != .string or !std.mem.eql(u8, r.value.string, "OK")) return error.CommandFailed;
        return token;
    }

    fn check(self: Locks, key: Bytes, owner: Owner, ms: ?u32) !void {
        var buf: KeyBuf = undefined;
        var ttl: [20]u8 = undefined;
        const guard = "if redis.call('GET',KEYS[1])~=ARGV[1] then return 0 end ";
        var r = try self.store.script(if (ms != null) guard ++ "return redis.call('PEXPIRE',KEYS[1],ARGV[2])" else guard ++ "return redis.call('DEL',KEYS[1])", &.{try self.store.name(&buf, self.kind, key)}, if (ms) |v| &.{ &owner, try std.fmt.bufPrint(&ttl, "{d}", .{v}) } else &.{&owner});
        defer r.deinit();
        if (r.value != .integer) return error.CommandFailed;
        if (r.value.integer != 1) return error.LostLock;
    }
    pub fn renew(self: Locks, key: Bytes, owner: Owner, ms: u32) !void {
        if (ms == 0) return error.InvalidLease;
        return self.check(key, owner, ms);
    }
    pub fn release(self: Locks, key: Bytes, owner: Owner) !void {
        return self.check(key, owner, null);
    }
};

/// The caller owns the returned bytes, cached or loaded.
pub fn remember(self: Store, gpa: Allocator, key: Bytes, opt: cache.Remember, loader: cache.Loader) ![]u8 {
    try validate(opt.entry);
    if (try self.get(gpa, key)) |hit| return hit;
    var lock = self.locks();
    lock.kind = "fill";
    const token = try lock.acquire(key, self.fill_lease_ms, opt.wait_ms);
    errdefer lock.release(key, token) catch {};
    if (try self.get(gpa, key)) |hit| {
        errdefer gpa.free(hit);
        try lock.release(key, token);
        return hit;
    }
    const bytes = try loader.load(loader.ptr, gpa);
    errdefer gpa.free(bytes);
    var data: KeyBuf = undefined;
    var lease: KeyBuf = undefined;
    var ttl: [20]u8 = undefined;
    var r = try self.script("if redis.call('GET',KEYS[1])~=ARGV[1] then return 0 end " ++
        "if ARGV[3]=='0' then redis.call('SET',KEYS[2],ARGV[2],'NX') else redis.call('SET',KEYS[2],ARGV[2],'NX','PX',ARGV[3]) end " ++
        "return redis.call('DEL',KEYS[1])", &.{ try self.name(&lease, "fill", key), try self.name(&data, "data", key) }, &.{ &token, bytes, try std.fmt.bufPrint(&ttl, "{d}", .{opt.entry.ttl_ms orelse 0}) });
    defer r.deinit();
    if (r.value != .integer) return error.CommandFailed;
    if (r.value.integer != 1) return error.LostLock;
    return bytes;
}
