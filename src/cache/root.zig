const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
pub const Memory = @import("memory.zig");

pub const Options = struct {
    ttl_ms: ?u63 = null,
    stale_ms: u63 = 0,
    tags: []const Bytes = &.{},
};

pub const Pair = struct { key: Bytes, value: Bytes };
pub const Batch = struct {
    arena: std.heap.ArenaAllocator,
    values: []const ?Bytes,
    pub fn deinit(self: *Batch) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Json = struct {
    pub fn encode(a: Allocator, value: anytype) ![]u8 {
        return std.json.Stringify.valueAlloc(a, value, .{});
    }
    pub fn decode(comptime T: type, a: Allocator, bytes: Bytes) !T {
        return std.json.parseFromSliceLeaky(T, a, bytes, .{});
    }
};

/// Codec.encode returns an owned slice. Codec.decode may borrow from the input.
pub fn typed(comptime T: type, comptime Codec: type, store: anytype) Typed(T, Codec, @TypeOf(store)) {
    return .{ .store = store };
}

fn Typed(comptime T: type, comptime Codec: type, comptime Store: type) type {
    return struct {
        store: Store,
        const Result = struct {
            arena: std.heap.ArenaAllocator,
            value: T,
            pub fn deinit(self: *@This()) void {
                self.arena.deinit();
                self.* = undefined;
            }
        };
        pub fn put(self: @This(), key: Bytes, value: T, opt: Options) !void {
            const bytes = try Codec.encode(self.store.gpa, value);
            defer self.store.gpa.free(bytes);
            try self.store.put(key, bytes, opt);
        }
        pub fn get(self: @This(), gpa: Allocator, key: Bytes) !?Result {
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            const bytes = try self.store.get(arena.allocator(), key) orelse {
                arena.deinit();
                return null;
            };
            const value = try Codec.decode(T, arena.allocator(), bytes);
            return .{ .arena = arena, .value = value };
        }
    };
}

pub const LocalLocks = @import("locks.zig");

pub const Loader = struct {
    ptr: *anyopaque,
    load: *const fn (*anyopaque, Allocator) anyerror![]u8,
};

pub const Remember = struct {
    entry: Options = .{},
    wait_ms: u32 = 5000,
};

pub fn deadline(io: std.Io, ms: u32) std.Io.Timeout {
    const timeout = std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
    return timeout.toDeadline(io);
}

pub const SqlLocks = @import("sql_locks.zig");

pub fn acquireLease(comptime Owner: type, store: anytype, key: Bytes, lease_ms: u32, wait_ms: u32) !Owner {
    if (key.len == 0 or key.len > 1024 or lease_ms == 0) return error.InvalidLease;
    const io = store.io;
    const end = deadline(io, wait_ms);
    while (true) {
        try io.checkCancel();
        if (try store.tryAcquire(key, lease_ms)) |owner| return owner;
        if (wait_ms == 0) return error.Busy;
        const remaining = end.toDurationFromNow(io).?.raw;
        if (remaining.nanoseconds <= 0) return error.Timeout;
        var jitter: [1]u8 = undefined;
        io.random(&jitter);
        const pause = std.Io.Duration.fromMilliseconds(5 + jitter[0] % 11);
        try io.sleep(if (remaining.nanoseconds < pause.nanoseconds) remaining else pause, .awake);
        if (end.toDurationFromNow(io).?.raw.nanoseconds <= 0) return error.Timeout;
    }
}
