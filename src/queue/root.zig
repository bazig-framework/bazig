const std = @import("std");
const correlation = @import("bazig_services").correlation;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Options = struct {
    queue: Bytes = "default",
    delay_ms: u63 = 0,
    max_attempts: u16 = 3,
    unique: ?struct { key: Bytes, ttl_ms: u63 } = null,
    correlation_id: Bytes = "",

    pub fn validate(o: Options) !void {
        if (!validName(o.queue) or o.max_attempts == 0) return error.InvalidQueue;
        if (o.correlation_id.len > 0 and !correlation.valid(o.correlation_id)) return error.InvalidCorrelation;
        if (o.unique) |u| if (u.key.len == 0 or u.key.len > 1024 or u.ttl_ms == 0) return error.InvalidUnique;
    }
};

pub fn validName(s: Bytes) bool {
    if (s.len == 0 or s.len > 96) return false;
    for (s) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '_' and ch != '.' and ch != '-') return false;
    return true;
}

pub const Message = struct { id: Bytes, version: u16, bytes: Bytes };
pub const Context = struct {
    io: std.Io,
    allocator: Allocator,
    ptr: ?*anyopaque = null,
    attempt: u16 = 1,
    job_id: i64 = 0,
    queue_name: Bytes = "default",
    correlation_id: Bytes = "",
    pub fn state(ctx: *Context, comptime T: type) *T {
        return @ptrCast(@alignCast(ctx.ptr.?));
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

fn checkPayload(comptime T: type) void {
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_types) |Field| checkPayload(Field),
        inline .optional, .array => |child| checkPayload(child.child),
        .pointer => |p| {
            if (p.size != .slice) @compileError("queue payloads can contain slices, not process pointers");
            checkPayload(p.child);
        },
        .int, .float, .bool, .@"enum" => {},
        else => @compileError("unsupported payload type " ++ @typeName(T)),
    }
}
fn codec(comptime Job: type) type {
    return if (@hasDecl(Job, "Codec")) Job.Codec else Json;
}

pub fn Registry(comptime jobs: anytype) type {
    comptime {
        for (jobs, 0..) |Job, i| {
            if (!validName(Job.id) or Job.version == 0 or Job.version > 65535) @compileError("invalid queue job registration");
            for (0..i) |j| if (std.mem.eql(u8, Job.id, jobs[j].id)) @compileError("duplicate queue job ID");
            checkPayload(Job.Payload);
            const handler: *const fn (*Context, Job.Payload) anyerror!void = Job.handle;
            _ = handler;
        }
    }
    return struct {
        fn registered(comptime Job: type) void {
            inline for (jobs) |J| if (J == Job) return;
            @compileError("job is not registered");
        }

        pub fn dispatch(backend: anytype, comptime Job: type, payload: Job.Payload, opt: Options) !void {
            comptime registered(Job);
            try opt.validate();
            const bytes = try codec(Job).encode(backend.gpa, payload);
            defer backend.gpa.free(bytes);
            try backend.push(.{ .id = Job.id, .version = Job.version, .bytes = bytes }, opt);
        }

        /// Enqueue a slice of payloads using `backend.pushBatch` when available, otherwise `push`.
        /// `opt.unique` names a single job, so a batch rejects it with `error.InvalidUnique`.
        pub fn dispatchBatch(backend: anytype, comptime Job: type, gpa: Allocator, payloads: []const Job.Payload, opt: Options) !void {
            comptime registered(Job);
            if (payloads.len == 0) return;
            try opt.validate();
            if (opt.unique != null) return error.InvalidUnique;
            const B = switch (@typeInfo(@TypeOf(backend))) {
                .pointer => |p| p.child,
                else => @TypeOf(backend),
            };
            if (!@hasDecl(B, "pushBatch")) {
                for (payloads) |payload| try dispatch(backend, Job, payload, opt);
                return;
            }
            const encoded = try gpa.alloc([]u8, payloads.len);
            var n: usize = 0;
            defer {
                for (encoded[0..n]) |buf| gpa.free(buf);
                gpa.free(encoded);
            }
            const messages = try gpa.alloc(Message, payloads.len);
            defer gpa.free(messages);
            for (payloads, 0..) |payload, i| {
                encoded[i] = try codec(Job).encode(gpa, payload);
                n = i + 1;
                messages[i] = .{ .id = Job.id, .version = Job.version, .bytes = encoded[i] };
            }
            try backend.pushBatch(messages, opt);
        }

        pub fn sync(ctx: *Context, comptime Job: type, payload: Job.Payload) !void {
            comptime registered(Job);
            try ctx.io.checkCancel();
            if (@hasDecl(Job, "before")) try Job.before(ctx);
            Job.handle(ctx, payload) catch |err| {
                if (@hasDecl(Job, "failed")) Job.failed(ctx, err);
                return err;
            };
            if (@hasDecl(Job, "after")) try Job.after(ctx);
        }

        pub fn run(ctx: *Context, msg: Message) !void {
            inline for (jobs) |Job| {
                if (std.mem.eql(u8, msg.id, Job.id)) {
                    if (msg.version != Job.version) return error.UnknownVersion;
                    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
                    defer arena.deinit();
                    const value = codec(Job).decode(Job.Payload, arena.allocator(), msg.bytes) catch |err| {
                        if (@as(anyerror, err) == error.OutOfMemory) return error.OutOfMemory;
                        return error.InvalidPayload;
                    };
                    return sync(ctx, Job, value);
                }
            }
            return error.UnknownJob;
        }
    };
}

pub const Fake = struct {
    gpa: Allocator,
    capacity: usize,
    max_bytes: usize,
    used: usize = 0,
    items: std.ArrayList(Item) = .empty,
    failure: ?anyerror = null,

    pub const Item = struct { message: Message, options: Options, owned: []u8 };

    pub fn init(gpa: Allocator, capacity: usize, max_bytes: usize) Fake {
        return .{ .gpa = gpa, .capacity = capacity, .max_bytes = max_bytes };
    }
    pub fn deinit(f: *Fake) void {
        for (f.items.items) |item| f.gpa.free(item.owned);
        f.items.deinit(f.gpa);
        f.* = undefined;
    }

    pub fn push(f: *Fake, msg: Message, opt: Options) !void {
        if (f.failure) |err| return err;
        try opt.validate();
        const key = if (opt.unique) |u| u.key else "";
        const n = msg.id.len +| msg.bytes.len +| opt.queue.len +| key.len +| opt.correlation_id.len;
        if (f.items.items.len >= f.capacity or n > f.max_bytes - f.used) return error.QueueFull;
        const owned = try std.mem.concat(f.gpa, u8, &.{ msg.id, msg.bytes, opt.queue, key, opt.correlation_id });
        errdefer f.gpa.free(owned);
        const end = msg.id.len + msg.bytes.len;
        var options = opt;
        options.queue = owned[end..][0..opt.queue.len];
        if (options.unique) |*u| u.key = owned[end + opt.queue.len ..][0..key.len];
        options.correlation_id = owned[owned.len - opt.correlation_id.len ..];
        try f.items.append(f.gpa, .{
            .message = .{ .id = owned[0..msg.id.len], .version = msg.version, .bytes = owned[msg.id.len..end] },
            .options = options,
            .owned = owned,
        });
        f.used += n;
    }

    pub fn count(f: *const Fake, comptime Job: type, name: Bytes) usize {
        return f.countIn(Job, name);
    }

    fn countIn(f: *const Fake, comptime Job: type, name: ?Bytes) usize {
        var n: usize = 0;
        for (f.items.items) |item| {
            if (!std.mem.eql(u8, item.message.id, Job.id)) continue;
            if (name) |q| if (!std.mem.eql(u8, item.options.queue, q)) continue;
            n += 1;
        }
        return n;
    }

    pub fn countWhere(f: *const Fake, comptime Job: type, name: ?Bytes, context: anytype, pred: anytype) !usize {
        var arena = std.heap.ArenaAllocator.init(f.gpa);
        defer arena.deinit();
        var n: usize = 0;
        for (f.items.items) |item| {
            if (!std.mem.eql(u8, item.message.id, Job.id)) continue;
            if (name) |q| if (!std.mem.eql(u8, item.options.queue, q)) continue;
            if (pred(context, try codec(Job).decode(Job.Payload, arena.allocator(), item.message.bytes))) n += 1;
        }
        return n;
    }

    pub fn expectPushed(f: *const Fake, comptime Job: type, name: ?Bytes, expected: usize) !void {
        try std.testing.expectEqual(expected, f.countIn(Job, name));
    }
    pub fn expectNotPushed(f: *const Fake, comptime Job: type) !void {
        try f.expectPushed(Job, null, 0);
    }
};

pub const Sql = @import("sql.zig");
pub const workers = @import("workers.zig");
pub const Worker = workers.Worker;

pub const Flow = @import("flow.zig");
