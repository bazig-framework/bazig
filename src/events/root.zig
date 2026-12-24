//! Typed ordered listeners and callbacks owned by a transaction.
const std = @import("std");
const db = @import("bazig_db");
const queue = @import("bazig_queue");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Options = struct {
    after_commit: bool = false,
    best_effort: ?*const fn (*anyopaque, anyerror) void = null,
};

pub fn Bus(comptime Event: type) type {
    return struct {
        const Self = @This();
        listeners: []const Listener,

        pub const Listener = struct {
            ptr: *anyopaque,
            call: *const fn (*anyopaque, Event, queue.Options) anyerror!void,
            defer_call: ?*const fn (*anyopaque, Allocator, Bytes) anyerror!void = null,
            mode: Options = .{},
            job: queue.Options = .{},
            conn: ?db.Conn = null,

            pub fn sync(target: anytype, mode: Options) Listener {
                const Adapter = struct {
                    fn call(ptr: *anyopaque, value: Event, _: queue.Options) anyerror!void {
                        const instance: @TypeOf(target) = @ptrCast(@alignCast(ptr));
                        return instance.handle(value);
                    }
                    fn after(ptr: *anyopaque, gpa: Allocator, bytes: Bytes) anyerror!void {
                        var arena = std.heap.ArenaAllocator.init(gpa);
                        defer arena.deinit();
                        const value = try queue.Json.decode(Event, arena.allocator(), bytes);
                        try call(ptr, value, .{});
                    }
                };
                return .{ .ptr = target, .call = Adapter.call, .mode = mode, .defer_call = Adapter.after };
            }

            pub fn queued(comptime Jobs: type, comptime Job: type, backend: anytype, opt: queue.Options) Listener {
                if (Job.Payload != Event) @compileError("listener payload must match event type");
                const Adapter = struct {
                    fn call(ptr: *anyopaque, value: Event, options: queue.Options) anyerror!void {
                        const store: @TypeOf(backend) = @ptrCast(@alignCast(ptr));
                        try Jobs.dispatch(store, Job, value, options);
                    }
                };
                const conn: ?db.Conn = switch (@TypeOf(backend.*)) {
                    queue.Sql => backend.conn,
                    Outbox => backend.store.conn,
                    else => null,
                };
                return .{ .ptr = backend, .call = Adapter.call, .job = opt, .conn = conn };
            }
        };

        pub fn emit(self: Self, value: Event, transaction: ?*Transaction) !void {
            return self.emitCorrelated(value, transaction, "");
        }

        pub fn emitCorrelated(self: Self, value: Event, transaction: ?*Transaction, correlation_id: Bytes) !void {
            if (transaction) |tx| if (!tx.tx.active) return error.InactiveTransaction;
            for (self.listeners) |listener| {
                if (transaction) |tx| {
                    if (listener.mode.after_commit) {
                        try tx.append(listener.ptr, listener.defer_call.?, listener.mode, value);
                        continue;
                    }
                    if (listener.conn) |conn| {
                        if (conn.ptr != tx.tx.conn.ptr) return error.DifferentConnection;
                    } else if (listener.defer_call == null) return error.NonTransactionalListener;
                }
                var job = listener.job;
                if (correlation_id.len > 0) job.correlation_id = correlation_id;
                listener.call(listener.ptr, value, job) catch |err| {
                    if (listener.mode.best_effort) |report| report(listener.ptr, err) else return err;
                };
            }
        }
    };
}

/// Records JSON copies of emitted events through a synchronous listener. Not thread-safe.
pub fn Fake(comptime Event: type) type {
    return struct {
        const Self = @This();
        gpa: Allocator,
        capacity: usize,
        events: std.ArrayList([]u8) = .empty,

        pub fn init(gpa: Allocator, capacity: usize) Self {
            return .{ .gpa = gpa, .capacity = capacity };
        }
        pub fn deinit(f: *Self) void {
            for (f.events.items) |bytes| f.gpa.free(bytes);
            f.events.deinit(f.gpa);
            f.* = undefined;
        }
        pub fn listener(f: *Self, mode: Options) Bus(Event).Listener {
            return .sync(f, mode);
        }
        pub fn handle(f: *Self, value: Event) !void {
            if (f.events.items.len >= f.capacity) return error.TooManyEvents;
            try f.events.ensureUnusedCapacity(f.gpa, 1);
            f.events.appendAssumeCapacity(try queue.Json.encode(f.gpa, value));
        }

        pub fn count(f: *const Self) usize {
            return f.events.items.len;
        }
        pub fn countWhere(f: *const Self, context: anytype, pred: anytype) !usize {
            var arena = std.heap.ArenaAllocator.init(f.gpa);
            defer arena.deinit();
            var n: usize = 0;
            for (f.events.items) |bytes| n += @intFromBool(pred(context, try queue.Json.decode(Event, arena.allocator(), bytes)));
            return n;
        }
        pub fn expectEmitted(f: *const Self, expected: usize) !void {
            try std.testing.expectEqual(expected, f.count());
        }
        pub fn expectNotEmitted(f: *const Self) !void {
            try f.expectEmitted(0);
        }
    };
}

pub const Outcome = struct { failures: usize = 0, first_error: ?anyerror = null };
pub const Transaction = struct {
    const Call = *const fn (*anyopaque, Allocator, Bytes) anyerror!void;
    const Callback = struct { ptr: *anyopaque, call: Call, mode: Options, bytes: []u8 };
    const Level = struct { point: db.Savepoint, mark: usize };
    pub const Limits = struct { max_callbacks: usize = 128, max_bytes: usize = 1024 * 1024 };
    tx: db.Transaction,
    gpa: Allocator,
    limits: Limits,
    callbacks: std.ArrayList(Callback) = .empty,
    used: usize = 0,
    depth: usize = 0,
    levels: [16]Level = undefined,

    pub fn begin(conn: db.Conn, gpa: Allocator, limits: Limits) !Transaction {
        return .{ .tx = try conn.begin(), .gpa = gpa, .limits = limits };
    }
    pub fn deinit(self: *Transaction) void {
        self.tx.deinit();
        self.discard(0);
        self.callbacks.deinit(self.gpa);
        self.* = undefined;
    }
    fn append(self: *Transaction, ptr: *anyopaque, call: Call, mode: Options, value: anytype) !void {
        if (self.callbacks.items.len >= self.limits.max_callbacks) return error.CallbackLimit;
        const bytes = try queue.Json.encode(self.gpa, value);
        errdefer self.gpa.free(bytes);
        if (bytes.len > self.limits.max_bytes - self.used) return error.CallbackLimit;
        try self.callbacks.append(self.gpa, .{ .ptr = ptr, .call = call, .mode = mode, .bytes = bytes });
        self.used += bytes.len;
    }
    fn discard(self: *Transaction, mark: usize) void {
        for (self.callbacks.items[mark..]) |cb| {
            self.used -= cb.bytes.len;
            self.gpa.free(cb.bytes);
        }
        self.callbacks.items.len = mark;
    }
    pub fn nest(self: *Transaction) !void {
        if (!self.tx.active) return error.InactiveTransaction;
        if (self.depth == self.levels.len) return error.NestingLimit;
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "bazig_events_{d}", .{self.depth});
        self.levels[self.depth] = .{ .point = try self.tx.conn.savepoint(name), .mark = self.callbacks.items.len };
        self.depth += 1;
    }
    pub fn rollbackNested(self: *Transaction) !void {
        if (self.depth == 0 or !self.tx.active) return error.NoSavepoint;
        const level = &self.levels[self.depth - 1];
        try level.point.rollback();
        self.discard(level.mark);
        self.depth -= 1;
    }
    pub fn releaseNested(self: *Transaction) !void {
        if (self.depth == 0 or !self.tx.active) return error.NoSavepoint;
        try self.levels[self.depth - 1].point.release();
        self.depth -= 1;
    }
    pub fn rollback(self: *Transaction) !void {
        try self.tx.rollback();
        self.discard(0);
    }
    pub fn commit(self: *Transaction) !Outcome {
        if (self.depth != 0) return error.OpenSavepoint;
        try self.tx.commit();
        var result = Outcome{};
        defer self.discard(0);
        for (self.callbacks.items) |cb| {
            cb.call(cb.ptr, self.gpa, cb.bytes) catch |err| {
                if (cb.mode.best_effort) |report| report(cb.ptr, err) else {
                    result.failures += 1;
                    if (result.first_error == null) result.first_error = err;
                }
            };
        }
        return result;
    }
};

pub const Outbox = struct {
    store: queue.Sql,
    gpa: Allocator,
    name_buf: [96]u8,
    len: usize,

    pub fn init(store: queue.Sql, destination: Bytes) !Outbox {
        if (!queue.validName(destination) or destination.len > 89) return error.InvalidDestination;
        var result = Outbox{ .store = store, .gpa = store.gpa, .name_buf = undefined, .len = 0 };
        result.len = (try std.fmt.bufPrint(&result.name_buf, "outbox.{s}", .{destination})).len;
        return result;
    }
    fn name(o: *const Outbox) Bytes {
        return o.name_buf[0..o.len];
    }
    pub fn push(o: *Outbox, msg: queue.Message, opt: queue.Options) !void {
        if (!o.store.conn.inTransaction()) return error.TransactionRequired;
        var options = opt;
        options.queue = o.name();
        try o.store.push(msg, options);
    }
    pub fn backlog(o: *const Outbox) !usize {
        return o.store.pending(o.name());
    }
    pub fn relay(o: *Outbox, destination: anytype, opt: queue.Options, lease_ms: u32) !bool {
        var lease = try o.store.reserve(o.name(), lease_ms) orelse return false;
        defer lease.deinit();
        var forward = opt;
        forward.correlation_id = lease.correlationId();
        destination.push(lease.message, forward) catch |err| {
            try o.store.fail(&lease, .retry, @errorName(err));
            return err;
        };
        try o.store.ack(&lease);
        return true;
    }
};
