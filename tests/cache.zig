const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const services = @import("bazig_services");
const cache = @import("bazig_cache");

fn expectValue(m: *cache.Memory, key: []const u8, expected: []const u8) !void {
    const v = try m.get(t.allocator, key) orelse return error.Missing;
    defer t.allocator.free(v);
    try t.expectEqualStrings(expected, v);
}

test "memory cache owns bytes, TTL uses monotonic time and reads update LRU" {
    var clock = services.FakeClock.init(100);
    var m = try cache.Memory.init(t.allocator, t.io, clock.clock(), .{ .max_entries = 2, .max_bytes = 12 });
    defer m.deinit();
    var bytes = "one".*;
    try m.put("a", &bytes, .{ .ttl_ms = 10 });
    bytes[0] = 'X';
    try m.forever("b", "two");
    clock.setWall(99999);
    try expectValue(&m, "a", "one");
    try t.expect(!try m.add("a", "no", .{}));
    try m.forever("c", "three");
    try t.expect(!try m.has("b"));
    try t.expectError(error.TooLarge, m.forever("c", "more than twelve"));
    try expectValue(&m, "c", "three");
    try clock.advance(10);
    try t.expect(try m.get(t.allocator, "a") == null);
    const stats = m.stats();
    try t.expectEqual(1, stats.entries);
    try t.expectEqual(6, stats.bytes);
    try t.expectEqual(1, stats.evictions);
    try t.expectEqual(2, stats.hits);
    try t.expectEqual(1, stats.misses);
    try t.expect(try m.add("a", "", .{}));
    try t.expect(try m.forget("a"));
    try t.expect(!try m.forget("a"));
}

fn exercise(gpa: std.mem.Allocator) !void {
    var clock = services.FakeClock.init(100);
    var m = try cache.Memory.init(gpa, t.io, clock.clock(), .{ .max_entries = 5, .max_bytes = 1024 });
    defer m.deinit();
    try m.putMany(&.{ .{ .key = "n", .value = "4" }, .{ .key = "name", .value = "test" } }, .{ .tags = &.{ "one", "two" }, .ttl_ms = 100 });
    try t.expectEqual(7, try m.increment("n", 3));
    try t.expectEqual(-1, try m.decrement("n", 8));
    try t.expectError(error.NotInteger, m.increment("name", 2));
    var batch = try m.getMany(gpa, &.{ "name", "absent", "n" });
    defer batch.deinit();
    try t.expectEqualStrings("test", batch.values[0].?);
    try t.expect(batch.values[1] == null);
    try t.expectEqualStrings("-1", batch.values[2].?);
    const v = try m.pull(gpa, "name") orelse return error.Missing;
    defer gpa.free(v);
    try t.expect(!try m.has("name"));
    try t.expectEqual(1, try m.flushTag("two"));
    try t.expectEqual(0, m.stats().entries);
    const Article = struct { title: []const u8 };
    const typed = cache.typed(Article, cache.Json, &m);
    try typed.put("article", .{ .title = "draft" }, .{});
    var result = try typed.get(gpa, "article") orelse return error.Missing;
    defer result.deinit();
    _ = try m.forget("article");
    try t.expectEqualStrings("draft", result.value.title);
}

test "counters, tags, pull, batches and typed JSON own all returned data under allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, exercise, .{});
}

test "byte pressure and bounded eviction preserve existing values on failure" {
    var clock = services.FakeClock.init(0);
    var m = try cache.Memory.init(t.allocator, t.io, clock.clock(), .{ .max_entries = 8, .max_bytes = 6, .max_evictions = 1 });
    defer m.deinit();
    try m.forever("a", "1");
    try m.forever("b", "2");
    try m.forever("c", "3");
    try t.expectError(error.EvictionLimit, m.forever("d", "1234"));
    try t.expectEqual(3, m.stats().entries);
    try m.forever("d", "4");
    try t.expect(!try m.has("a"));
    try t.expect(try m.has("b"));
    try t.expectError(error.InvalidTtl, m.put("b", "", .{ .ttl_ms = 0 }));
    try expectValue(&m, "b", "2");
}

const Io = std.Io;
const Source = struct {
    entered: Io.Event = .unset,
    proceed: Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),
    fail_first: bool = false,

    fn load(ptr: *anyopaque, gpa: std.mem.Allocator) anyerror![]u8 {
        const self: *Source = @ptrCast(@alignCast(ptr));
        const first = self.calls.fetchAdd(1, .monotonic) == 0;
        self.entered.set(t.io);
        try self.proceed.wait(t.io);
        if (self.fail_first and first) return error.Unavailable;
        return gpa.dupe(u8, "loaded");
    }
    fn fetch(self: *Source, m: *cache.Memory, wait_ms: u32) anyerror!void {
        const v = try m.remember(t.allocator, "key", .{ .wait_ms = wait_ms }, .{ .ptr = self, .load = load });
        defer t.allocator.free(v);
        try t.expectEqualStrings("loaded", v);
    }
};

test "one loader, bounded cancellable waiters, recovery from failure" {
    for ([_]bool{ false, true }) |fail| {
        var clock = services.FakeClock.init(0);
        var m = try cache.Memory.init(t.allocator, t.io, clock.clock(), .{ .max_entries = 4, .max_bytes = 128, .max_waiters = 1 });
        defer m.deinit();
        var src = Source{ .fail_first = fail };
        var first = try t.io.concurrent(Source.fetch, .{ &src, &m, 1000 });
        defer _ = first.cancel(t.io) catch {};
        try src.entered.wait(t.io);
        try t.expectError(error.Timeout, src.fetch(&m, 5));
        var blocked = try t.io.concurrent(Source.fetch, .{ &src, &m, 1000 });
        defer _ = blocked.cancel(t.io) catch {};
        while (m.stats().waiters == 0) try t.io.sleep(.fromMilliseconds(1), .awake);
        try t.expectError(error.TooManyWaiters, src.fetch(&m, 10));
        try t.expectError(error.Canceled, blocked.cancel(t.io));
        var next = try t.io.concurrent(Source.fetch, .{ &src, &m, 1000 });
        defer _ = next.cancel(t.io) catch {};
        while (m.stats().waiters == 0) try t.io.sleep(.fromMilliseconds(1), .awake);
        src.proceed.set(t.io);
        if (fail) try t.expectError(error.Unavailable, first.await(t.io)) else try first.await(t.io);
        try next.await(t.io);
        try t.expectEqual(@as(u32, if (fail) 2 else 1), src.calls.load(.monotonic));
        try t.expectEqual(0, m.stats().waiters);
    }
}

test "stale reads return immediately, refresh once and respect invalidation" {
    for ([_]bool{ false, true }) |invalidate| {
        var clock = services.FakeClock.init(0);
        var src = Source{};
        var m = try cache.Memory.init(t.allocator, t.io, clock.clock(), .{ .max_entries = 4, .max_bytes = 128 });
        defer m.deinit();
        const opt = cache.Options{ .ttl_ms = 10, .stale_ms = 20, .tags = &.{"articles"} };
        try m.put("key", "old", opt);
        try clock.advance(10);
        for (0..2) |_| {
            const v = try m.remember(t.allocator, "key", .{ .entry = opt }, .{ .ptr = &src, .load = Source.load });
            defer t.allocator.free(v);
            try t.expectEqualStrings("old", v);
            try src.entered.wait(t.io);
        }
        if (invalidate) try t.expectEqual(1, try m.flushTag("articles"));
        src.proceed.set(t.io);
        try m.awaitRefreshes();
        if (invalidate) try t.expect(!try m.has("key")) else try expectValue(&m, "key", "loaded");
        try t.expectEqual(1, src.calls.load(.monotonic));
    }
}

test "local locks provide bounded waiting, renewal, fencing and owner-aware release" {
    var clock = services.FakeClock.init(100);
    var locks = try cache.LocalLocks.init(t.allocator, t.io, clock.clock(), 1);
    defer locks.deinit();
    const old = try locks.acquire("publish", 10, 0);
    try t.expectError(error.Busy, locks.acquire("publish", 10, 0));
    try t.expectError(error.Timeout, locks.acquire("publish", 10, 3));
    try t.expectError(error.LockLimit, locks.acquire("other", 10, 0));
    try clock.advance(9);
    try locks.renew("publish", old, 10);
    try clock.advance(2);
    try t.expectError(error.Busy, locks.acquire("publish", 10, 0));
    try clock.advance(8);
    const current = try locks.acquire("publish", 10, 0);
    try t.expect(current > old);
    try t.expectError(error.LostLock, locks.release("publish", old));
    try t.expectError(error.LostLock, locks.renew("publish", old, 100));
    try locks.release("publish", current);
    _ = try locks.acquire("other", 5, 0);
    try clock.advance(5);
    _ = try locks.acquire("next", 5, 0);
}

fn coordinationOom(gpa: std.mem.Allocator) !void {
    var clock = services.FakeClock.init(0);
    var locks = try cache.LocalLocks.init(gpa, t.io, clock.clock(), 1);
    defer locks.deinit();
    const owner = try locks.acquire("key", 10, 0);
    try locks.release("key", owner);
    var src = Source{};
    src.proceed.set(t.io);
    var m = try cache.Memory.init(gpa, t.io, clock.clock(), .{ .max_entries = 1, .max_bytes = 1024 });
    defer m.deinit();
    const v = try m.remember(gpa, "key", .{ .entry = .{ .tags = &.{"one"} } }, .{ .ptr = &src, .load = Source.load });
    defer gpa.free(v);
    try t.expectEqualStrings("loaded", v);
}

test "coordination cleans up failed allocations" {
    try t.checkAllAllocationFailures(t.allocator, coordinationOom, .{});
}

test "refresh failure preserves the stale value until hard expiry" {
    var clock = services.FakeClock.init(0);
    var src = Source{ .fail_first = true };
    src.proceed.set(t.io);
    var m = try cache.Memory.init(t.allocator, t.io, clock.clock(), .{ .max_entries = 2, .max_bytes = 128 });
    defer m.deinit();
    const opt = cache.Options{ .ttl_ms = 1, .stale_ms = 2 };
    try m.put("key", "old", opt);
    try clock.advance(1);
    const first = try m.remember(t.allocator, "key", .{ .entry = opt }, .{ .ptr = &src, .load = Source.load });
    defer t.allocator.free(first);
    try m.awaitRefreshes();
    try t.expectEqualStrings("old", first);
    try t.expectEqual(1, m.stats().refresh_failures);
    try t.expectEqual(1, m.stats().entries);
    try clock.advance(2);
    try src.fetch(&m, 1);
    try t.expectEqual(2, src.calls.load(.monotonic));
}

test "SQL leases use database time, prevent stale release and retain fences" {
    const sqlite = @import("bazig_sqlite");
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try sqlLeases(raw.db());
}
test "SQL leases on PostgreSQL" {
    try @import("live_db.zig").run(.postgres, "locks", sqlLeases);
}
test "SQL leases on MySQL" {
    try @import("live_db.zig").run(.mysql, "locks", sqlLeases);
}
fn sqlLeases(conn: @import("bazig_db").Conn) !void {
    const db = @import("bazig_db");
    var out: [512]u8 = undefined;
    var w = Io.Writer.fixed(&out);
    try db.migrate(conn, t.allocator, &.{cache.SqlLocks.schema}, .up, &w);
    var locks = cache.SqlLocks{ .io = t.io, .conn = conn };
    const first = try locks.acquire("publish", 10000, 0);
    try t.expectError(error.Busy, locks.acquire("publish", 5000, 0));
    try locks.renew("publish", first, 10000);
    try conn.exec("UPDATE bazig_locks SET expires_ms=1", &.{});
    const next = try locks.acquire("publish", 10000, 0);
    try t.expect(next > first);
    try t.expectError(error.LostLock, locks.release("publish", first));
    try t.expectError(error.LostLock, locks.renew("publish", first, 10));
    try locks.release("publish", next);
    try t.expectError(error.LostLock, locks.release("publish", next));
    const again = try locks.acquire("publish", 10000, 0);
    try t.expect(again > next);
    try locks.release("publish", again);
    var tx = try conn.begin();
    defer tx.deinit();
    try t.expectError(error.AlreadyInTransaction, locks.acquire("key", 100, 0));
}

/// Leases use the database clock, so they are short enough to expire during the sweep.
const LeaseSweep = struct {
    raw: @import("bazig_sqlite").Connection,
    locks: cache.SqlLocks,
    fence: i64,

    pub fn init(c: *LeaseSweep, faults: *bazig.testing.Faults) !void {
        c.raw = try .open(":memory:", .{});
        errdefer c.raw.close();
        var out: [512]u8 = undefined;
        var w = Io.Writer.fixed(&out);
        try @import("bazig_db").migrate(c.raw.db(), t.allocator, &.{cache.SqlLocks.schema}, .up, &w);
        c.locks = .{ .io = t.io, .conn = c.raw.db() };
        c.locks.conn.faults = faults;
        c.fence = 0;
    }
    pub fn deinit(c: *LeaseSweep) void {
        c.raw.close();
    }
    pub fn act(c: *LeaseSweep) !void {
        c.fence = try c.locks.acquire("publish", 50, 0);
        try c.locks.renew("publish", c.fence, 50);
        try c.locks.release("publish", c.fence);
    }
    pub fn check(c: *LeaseSweep) !void {
        const next = try c.locks.acquire("publish", 10_000, 2000);
        if (next <= c.fence) return error.FenceReused;
        try t.expectError(error.Busy, c.locks.acquire("publish", 50, 0));
        try t.expectError(error.LostLock, c.locks.release("publish", c.fence));
    }
};

test "SQL leases recover from every database fault and never reuse a fence" {
    try bazig.testing.sweep(LeaseSweep, .{});
}
