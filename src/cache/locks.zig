//! Process-local leases. A monotonically increasing fence is also the ownership token.
const std = @import("std");
const Io = std.Io;
const Clock = @import("bazig_services").Clock;
const cache = @import("root.zig");
const Locks = @This();
const Bytes = []const u8;
const Lease = struct { fence: u64, expires: i64 };

gpa: std.mem.Allocator,
io: Io,
clock: Clock,
limit: u32,
last: u64 = 0,
mutex: Io.Mutex = .init,
changed: Io.Condition = .init,
held: std.StringHashMapUnmanaged(Lease) = .empty,

pub fn init(gpa: std.mem.Allocator, io: Io, clock: Clock, limit: u32) !Locks {
    if (limit == 0) return error.InvalidLimits;
    return .{ .gpa = gpa, .io = io, .clock = clock, .limit = limit };
}

pub fn deinit(self: *Locks) void {
    var keys = self.held.keyIterator();
    while (keys.next()) |k| self.gpa.free(k.*);
    self.held.deinit(self.gpa);
    self.* = undefined;
}

fn remove(self: *Locks, key: Bytes) void {
    const pair = self.held.fetchRemove(key).?;
    self.gpa.free(pair.key);
    self.changed.broadcast(self.io);
}

pub fn acquire(self: *Locks, key: Bytes, lease_ms: u32, wait_ms: u32) !u64 {
    if (key.len == 0 or key.len > 1024 or lease_ms == 0) return error.InvalidLease;
    const deadline = cache.deadline(self.io, wait_ms);
    try self.mutex.lock(self.io);
    defer self.mutex.unlock(self.io);
    while (self.held.get(key)) |lease| {
        const now = self.clock.monotonicMs();
        if (lease.expires <= now) {
            self.remove(key);
            break;
        }
        if (wait_ms == 0) return error.Busy;
        const remaining = deadline.toDurationFromNow(self.io).?.raw;
        if (remaining.nanoseconds <= 0) return error.Timeout;
        const ttl = Io.Duration.fromMilliseconds(lease.expires - now);
        const timeout = if (ttl.nanoseconds < remaining.nanoseconds) Io.Timeout{ .duration = .{ .raw = ttl, .clock = .awake } } else deadline;
        self.changed.waitTimeout(self.io, &self.mutex, timeout) catch |err| switch (err) {
            error.Timeout => if (deadline.toDurationFromNow(self.io).?.raw.nanoseconds <= 0) return error.Timeout,
            else => return err,
        };
    }
    const now = self.clock.monotonicMs();
    if (self.held.count() == self.limit) {
        var it = self.held.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.expires <= now) {
                self.remove(e.key_ptr.*);
                break;
            }
        } else return error.LockLimit;
    }
    const fence = try std.math.add(u64, self.last, 1);
    const owned = try self.gpa.dupe(u8, key);
    errdefer self.gpa.free(owned);
    try self.held.put(self.gpa, owned, .{ .fence = fence, .expires = now +| lease_ms });
    self.last = fence;
    return fence;
}

fn ownedLease(self: *Locks, key: Bytes, fence: u64, now: i64) !*Lease {
    const lease = self.held.getPtr(key) orelse return error.LostLock;
    if (lease.fence != fence or lease.expires <= now) return error.LostLock;
    return lease;
}

pub fn renew(self: *Locks, key: Bytes, fence: u64, lease_ms: u32) !void {
    if (lease_ms == 0) return error.InvalidLease;
    try self.mutex.lock(self.io);
    defer self.mutex.unlock(self.io);
    const now = self.clock.monotonicMs();
    const lease = try self.ownedLease(key, fence, now);
    lease.expires = now +| lease_ms;
    self.changed.broadcast(self.io);
}

pub fn release(self: *Locks, key: Bytes, fence: u64) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    _ = try self.ownedLease(key, fence, self.clock.monotonicMs());
    self.remove(key);
}
