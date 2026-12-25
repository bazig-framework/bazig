//! One mutex protects the map and recency list.
const std = @import("std");
const cache = @import("root.zig");
const Clock = @import("bazig_services").Clock;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Memory = @This();
const Bytes = []const u8;
const List = std.DoublyLinkedList;
const Options = cache.Options;

pub const Config = struct {
    max_entries: u32,
    max_bytes: usize,
    max_evictions: u32 = 64,
    max_flights: u16 = 64,
    max_waiters: u16 = 256,
    pub fn validate(c: Config) !void {
        if (c.max_entries == 0 or c.max_bytes == 0 or c.max_evictions == 0 or c.max_flights == 0) return error.InvalidLimits;
    }
};
pub const Stats = struct {
    entries: usize = 0,
    bytes: usize = 0,
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    waiters: u16 = 0,
    refresh_failures: u64 = 0,
};
const Entry = struct {
    node: List.Node = .{},
    key: Bytes,
    value: []u8,
    tags: []Bytes,
    alloc_len: usize,
    bytes: usize,
    fresh_until: i64,
    expires: i64,

    fn from(node: *List.Node) *Entry {
        return @fieldParentPtr("node", node);
    }

    // Packs Entry, tag pointers, key, value and tag bytes into one allocation so put/evict do one alloc/free.
    fn create(a: Allocator, key: Bytes, value: Bytes, tags: []const Bytes, size: usize, fresh: i64, expires: i64) !*Entry {
        const tags_off = @sizeOf(Entry);
        const tags_bytes = tags.len * @sizeOf(Bytes);
        const total = std.math.add(usize, tags_off + tags_bytes, size) catch return error.OutOfMemory;
        const raw = try a.alignedAlloc(u8, .fromByteUnits(@alignOf(Entry)), total);
        const e: *Entry = @ptrCast(raw.ptr);
        const tag_slots: []Bytes = if (tags.len == 0) &.{} else @as([*]Bytes, @ptrCast(@alignCast(raw.ptr + tags_off)))[0..tags.len];
        var pos = tags_off + tags_bytes;
        const owned = raw[pos .. pos + key.len];
        @memcpy(owned, key);
        pos += key.len;
        const data = raw[pos .. pos + value.len];
        @memcpy(data, value);
        pos += value.len;
        for (tags, tag_slots) |tag, *slot| {
            const dst = raw[pos .. pos + tag.len];
            @memcpy(dst, tag);
            slot.* = dst;
            pos += tag.len;
        }
        e.* = .{
            .key = owned,
            .value = data,
            .tags = tag_slots,
            .alloc_len = total,
            .bytes = size,
            .fresh_until = fresh,
            .expires = expires,
        };
        return e;
    }

    fn destroy(e: *Entry, a: Allocator) void {
        const raw: [*]align(@alignOf(Entry)) u8 = @ptrCast(e);
        a.free(raw[0..e.alloc_len]);
    }
};

gpa: Allocator,
io: Io,
clock: Clock,
config: Config,
mutex: Io.Mutex = .init,
entries: std.StringHashMapUnmanaged(*Entry) = .empty,
lru: List = .{},
metrics: Stats = .{},
flights: std.StringHashMapUnmanaged(Flight) = .empty,
changed: Io.Condition = .init,
refreshes: Io.Group = .init,

pub fn init(gpa: Allocator, io: Io, clock: Clock, config: Config) !Memory {
    try config.validate();
    return .{ .gpa = gpa, .io = io, .clock = clock, .config = config };
}

pub fn deinit(m: *Memory) void {
    m.refreshes.cancel(m.io);
    m.flights.deinit(m.gpa);
    while (m.lru.popFirst()) |node| Entry.from(node).destroy(m.gpa);
    m.entries.deinit(m.gpa);
    m.* = undefined;
}

pub fn stats(m: *Memory) Stats {
    m.mutex.lockUncancelable(m.io);
    defer m.mutex.unlock(m.io);
    return m.metrics;
}

fn remove(m: *Memory, e: *Entry) void {
    m.metrics.bytes -= e.bytes;
    m.metrics.entries -= 1;
    m.lru.remove(&e.node);
    _ = m.entries.remove(e.key);
    m.invalidate(e.key);
    e.destroy(m.gpa);
}

fn lookup(m: *Memory, key: Bytes, now: i64) ?*Entry {
    const e = m.entries.get(key) orelse return null;
    if (now < e.expires) return e;
    m.remove(e);
    return null;
}

fn read(m: *Memory, gpa: Allocator, key: Bytes, take: bool) !?[]u8 {
    try m.mutex.lock(m.io);
    defer m.mutex.unlock(m.io);
    const now = m.clock.monotonicMs();
    if (m.lookup(key, now)) |e| {
        if (now < e.fresh_until) {
            const copy = try gpa.dupe(u8, e.value);
            m.metrics.hits +|= 1;
            if (take) m.remove(e) else {
                m.lru.remove(&e.node);
                m.lru.append(&e.node);
            }
            return copy;
        }
    }
    m.metrics.misses +|= 1;
    return null;
}

/// The caller owns the returned copy.
pub fn get(m: *Memory, gpa: Allocator, key: Bytes) !?[]u8 {
    return m.read(gpa, key, false);
}
/// The caller owns the returned copy.
pub fn pull(m: *Memory, gpa: Allocator, key: Bytes) !?[]u8 {
    return m.read(gpa, key, true);
}
pub fn has(m: *Memory, key: Bytes) !bool {
    try m.mutex.lock(m.io);
    defer m.mutex.unlock(m.io);
    const now = m.clock.monotonicMs();
    const e = m.lookup(key, now) orelse return false;
    return now < e.fresh_until;
}
pub fn forget(m: *Memory, key: Bytes) !bool {
    try m.mutex.lock(m.io);
    defer m.mutex.unlock(m.io);
    m.invalidate(key);
    const e = m.lookup(key, m.clock.monotonicMs()) orelse return false;
    m.remove(e);
    return true;
}

fn replace(m: *Memory, old: ?*Entry, key: Bytes, value: Bytes, tags: []const Bytes, fresh: i64, expires: i64) !void {
    if (key.len == 0 or key.len > 1024 or tags.len > 16) return error.InvalidKey;
    var size = key.len +| value.len;
    for (tags) |tag| {
        if (tag.len == 0 or tag.len > 256) return error.InvalidTag;
        size +|= tag.len;
    }
    if (size > m.config.max_bytes) return error.TooLarge;
    if (old) |e| if (e.tags.len == 0 and tags.len == 0 and e.value.len == value.len) {
        @memcpy(e.value, value);
        e.fresh_until = fresh;
        e.expires = expires;
        m.lru.remove(&e.node);
        m.lru.append(&e.node);
        m.invalidate(key);
        return;
    };
    var bytes = m.metrics.bytes - (if (old) |e| e.bytes else 0);
    var count = m.metrics.entries - @as(usize, @intFromBool(old != null));
    var victims: usize = 0;
    var node = m.lru.first;
    while (count >= m.config.max_entries or bytes > m.config.max_bytes - size) {
        const e = Entry.from(node.?);
        node = e.node.next;
        if (e == old) continue;
        if (victims == m.config.max_evictions) return error.EvictionLimit;
        victims += 1;
        count -= 1;
        bytes -= e.bytes;
    }
    if (old == null and victims == 0) try m.entries.ensureUnusedCapacity(m.gpa, 1);
    const entry = try Entry.create(m.gpa, key, value, tags, size, fresh, expires);
    if (old) |e| m.remove(e);
    for (0..victims) |_| m.remove(Entry.from(m.lru.first.?));
    m.metrics.evictions +|= victims;
    m.invalidate(key);
    m.entries.putAssumeCapacity(entry.key, entry);
    m.lru.append(&entry.node);
    m.metrics.bytes += size;
    m.metrics.entries += 1;
}

fn write(m: *Memory, key: Bytes, value: Bytes, opt: Options, only_new: bool) !bool {
    try m.mutex.lock(m.io);
    defer m.mutex.unlock(m.io);
    return m.writeLocked(key, value, opt, only_new);
}

fn writeLocked(m: *Memory, key: Bytes, value: Bytes, opt: Options, only_new: bool) !bool {
    if (opt.ttl_ms == 0 or (opt.ttl_ms == null and opt.stale_ms != 0)) return error.InvalidTtl;
    const now = m.clock.monotonicMs();
    const old = m.lookup(key, now);
    if (only_new and old != null and now < old.?.fresh_until) return false;
    const fresh = if (opt.ttl_ms) |ttl| now +| ttl else std.math.maxInt(i64);
    try m.replace(old, key, value, opt.tags, fresh, fresh +| opt.stale_ms);
    return true;
}
pub fn put(m: *Memory, key: Bytes, value: Bytes, opt: Options) !void {
    _ = try m.write(key, value, opt, false);
}
pub fn forever(m: *Memory, key: Bytes, value: Bytes) !void {
    try m.put(key, value, .{});
}
pub fn add(m: *Memory, key: Bytes, value: Bytes, opt: Options) !bool {
    return m.write(key, value, opt, true);
}

pub fn flushTag(m: *Memory, tag: Bytes) !usize {
    try m.mutex.lock(m.io);
    defer m.mutex.unlock(m.io);
    var active = m.flights.valueIterator();
    while (active.next()) |f| {
        for (f.opt.tags) |name| if (std.mem.eql(u8, name, tag)) {
            f.invalid = true;
            break;
        };
    }
    var count: usize = 0;
    var node = m.lru.first;
    while (node) |n| {
        node = n.next;
        const e = Entry.from(n);
        for (e.tags) |name| {
            if (std.mem.eql(u8, name, tag)) {
                m.remove(e);
                count += 1;
                break;
            }
        }
    }
    return count;
}

pub fn increment(m: *Memory, key: Bytes, amount: u63) !i64 {
    return m.change(key, amount);
}
pub fn decrement(m: *Memory, key: Bytes, amount: u63) !i64 {
    return m.change(key, -@as(i64, amount));
}
fn change(m: *Memory, key: Bytes, delta: i64) !i64 {
    try m.mutex.lock(m.io);
    defer m.mutex.unlock(m.io);
    const now = m.clock.monotonicMs();
    const e = m.lookup(key, now) orelse return error.Missing;
    if (now >= e.fresh_until) return error.Missing;
    const old = std.fmt.parseInt(i64, e.value, 10) catch return error.NotInteger;
    const n = try std.math.add(i64, old, delta);
    var buf: [20]u8 = undefined;
    const value = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
    try m.replace(e, key, value, e.tags, e.fresh_until, e.expires);
    return n;
}

pub fn getMany(m: *Memory, gpa: Allocator, keys: []const Bytes) !cache.Batch {
    if (keys.len > m.config.max_entries) return error.BatchTooLarge;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const values = try a.alloc(?Bytes, keys.len);
    try m.mutex.lock(m.io);
    defer m.mutex.unlock(m.io);
    const now = m.clock.monotonicMs();
    for (keys, values) |key, *v| {
        if (m.lookup(key, now)) |e| {
            if (now < e.fresh_until) {
                v.* = try a.dupe(u8, e.value);
                m.metrics.hits +|= 1;
                m.lru.remove(&e.node);
                m.lru.append(&e.node);
                continue;
            }
        }
        m.metrics.misses +|= 1;
        v.* = null;
    }
    return .{ .arena = arena, .values = values };
}
pub fn putMany(m: *Memory, items: []const cache.Pair, opt: Options) !void {
    if (items.len > m.config.max_entries) return error.BatchTooLarge;
    if (items.len == 0) return;
    if (opt.ttl_ms == 0 or (opt.ttl_ms == null and opt.stale_ms != 0)) return error.InvalidTtl;
    try m.mutex.lock(m.io);
    defer m.mutex.unlock(m.io);
    const now = m.clock.monotonicMs();
    const fresh = if (opt.ttl_ms) |ttl| now +| ttl else std.math.maxInt(i64);
    const expires = fresh +| opt.stale_ms;
    for (items) |item| {
        const old = m.lookup(item.key, now);
        try m.replace(old, item.key, item.value, opt.tags, fresh, expires);
    }
}

const Flight = struct {
    arena: std.heap.ArenaAllocator,
    opt: Options,
    invalid: bool = false,
};

fn invalidate(m: *Memory, key: Bytes) void {
    if (m.flights.getPtr(key)) |flight| flight.invalid = true;
}

fn reserve(m: *Memory, key: Bytes, opt: Options) !Bytes {
    if (m.flights.count() >= m.config.max_flights) return error.FlightLimit;
    if (key.len == 0 or key.len > 1024 or opt.tags.len > 16) return error.InvalidKey;
    if (opt.ttl_ms == 0 or (opt.ttl_ms == null and opt.stale_ms != 0)) return error.InvalidTtl;
    var arena = std.heap.ArenaAllocator.init(m.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const owned = try a.dupe(u8, key);
    const tags = try a.alloc(Bytes, opt.tags.len);
    for (opt.tags, tags) |tag, *name| {
        if (tag.len == 0 or tag.len > 256) return error.InvalidTag;
        name.* = try a.dupe(u8, tag);
    }
    var options = opt;
    options.tags = tags;
    try m.flights.put(m.gpa, owned, .{ .arena = arena, .opt = options });
    return owned;
}

fn finish(m: *Memory, key: Bytes) void {
    var f = m.flights.fetchRemove(key).?.value;
    f.arena.deinit();
    m.changed.broadcast(m.io);
}

fn fill(m: *Memory, key: Bytes, loader: cache.Loader) ![]u8 {
    const bytes = loader.load(loader.ptr, m.gpa) catch |err| {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        m.finish(key);
        return err;
    };
    errdefer m.gpa.free(bytes);
    m.mutex.lockUncancelable(m.io);
    defer m.mutex.unlock(m.io);
    defer m.finish(key);
    const flight = m.flights.get(key).?;
    if (!flight.invalid) _ = try m.writeLocked(key, bytes, flight.opt, false);
    return bytes;
}

fn refresh(m: *Memory, key: Bytes, loader: cache.Loader) void {
    const bytes = m.fill(key, loader) catch {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        m.metrics.refresh_failures +|= 1;
        return;
    };
    m.gpa.free(bytes);
}

pub fn awaitRefreshes(m: *Memory) !void {
    try m.refreshes.await(m.io);
}

/// The reserved key stays owned by the flight even when an intervening write invalidates its
/// result.
fn begin(m: *Memory, gpa: Allocator, key: Bytes, opt: cache.Remember, loader: cache.Loader) !?[]u8 {
    const until = cache.deadline(m.io, opt.wait_ms);
    try m.mutex.lock(m.io);
    defer m.mutex.unlock(m.io);
    while (true) {
        const now = m.clock.monotonicMs();
        const busy = m.flights.contains(key);
        if (m.lookup(key, now)) |e| {
            const stale = now >= e.fresh_until;
            if (!stale or opt.entry.stale_ms > 0) {
                const bytes = try gpa.dupe(u8, e.value);
                errdefer gpa.free(bytes);
                if (stale and !busy) {
                    const owned = try m.reserve(key, opt.entry);
                    errdefer m.finish(owned);
                    try m.refreshes.concurrent(m.io, refresh, .{ m, owned, loader });
                }
                m.lru.remove(&e.node);
                m.lru.append(&e.node);
                m.metrics.hits +|= 1;
                return bytes;
            }
        }
        if (!busy) {
            _ = try m.reserve(key, opt.entry);
            m.metrics.misses +|= 1;
            return null;
        }
        if (opt.wait_ms == 0) return error.Busy;
        if (m.metrics.waiters >= m.config.max_waiters) return error.TooManyWaiters;
        m.metrics.waiters += 1;
        defer m.metrics.waiters -= 1;
        try m.changed.waitTimeout(m.io, &m.mutex, until);
    }
}

/// Loader returns a slice owned by the supplied allocator. With stale_ms enabled
/// its context must live through awaitRefreshes or deinit.
pub fn remember(m: *Memory, gpa: Allocator, key: Bytes, opt: cache.Remember, loader: cache.Loader) ![]u8 {
    if (try m.begin(gpa, key, opt, loader)) |v| return v;
    const loaded = try m.fill(key, loader);
    defer m.gpa.free(loaded);
    return gpa.dupe(u8, loaded);
}
