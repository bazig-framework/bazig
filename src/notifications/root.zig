const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const mail = @import("bazig_mail");
const jobs = @import("bazig_queue");
const tags = @import("bazig_i18n").tags;

pub const Inbox = @import("inbox.zig");
pub const Webhooks = @import("webhooks.zig");
pub const Identity = @import("identity.zig");
pub const Faulty = @import("faulty.zig");

pub const Recipient = struct {
    id: i64,
    email: ?mail.Address = null,
    webhook: ?Bytes = null,
    /// Selected catalog tag, borrowed until dispatch returns.
    locale: Bytes = "",
};

/// All slices are borrowed for the call.
pub const Delivery = struct {
    id: Bytes,
    kind: Bytes,
    recipient: Recipient,
    data: Bytes,
};

pub const Channel = struct {
    name: Bytes,
    ptr: *anyopaque,
    sendFn: *const fn (*anyopaque, Allocator, Io, *const Delivery) anyerror!void,

    pub fn of(name: Bytes, comptime T: type, self: *T) Channel {
        return .{ .name = name, .ptr = self, .sendFn = struct {
            fn send(p: *anyopaque, gpa: Allocator, io: Io, d: *const Delivery) anyerror!void {
                const s: *T = @ptrCast(@alignCast(p));
                return s.send(gpa, io, d);
            }
        }.send };
    }
};

pub const Dispatcher = struct {
    channels: []const Channel = &.{},
    mailer: ?*const mail.Mailer = null,
    /// Borrowed application default, also used by workers for jobs predating locale capture.
    default_locale: Bytes = "en",
    /// Optional borrowed application state for `toMail` and co-hosted worker jobs.
    context: ?*anyopaque = null,

    /// Retrieve the borrowed application state stored in `context`.
    pub fn state(d: *const Dispatcher, comptime T: type) *T {
        return @ptrCast(@alignCast(d.context orelse @panic("dispatcher has no context")));
    }

    fn selected(d: *const Dispatcher, r: Recipient) !Recipient {
        var recipient = r;
        if (recipient.locale.len == 0) recipient.locale = d.default_locale;
        if (tags.canonical(recipient.locale) == null) return error.InvalidLocale;
        return recipient;
    }

    pub fn send(d: *const Dispatcher, gpa: Allocator, io: Io, r: Recipient, notification: anytype) !void {
        const N = @TypeOf(notification);
        comptime check(N);
        try d.known(N);
        const recipient = try d.selected(r);
        const id = deliveryId(io);
        var first: ?anyerror = null;
        for (N.via) |name| d.deliverSelected(gpa, io, recipient, notification, name, &id) catch |err| {
            if (first == null) first = err;
        };
        if (first) |err| return err;
    }

    pub fn queue(d: *const Dispatcher, comptime Jobs: type, backend: anytype, io: Io, r: Recipient, notification: anytype, opt: jobs.Options) !void {
        const N = @TypeOf(notification);
        comptime check(N);
        try d.known(N);
        const id = deliveryId(io);
        const recipient = try d.selected(r);
        for (N.via) |name| try Jobs.dispatch(backend, Job(N), .{ .notification = notification, .recipient = recipient, .channel = name, .delivery = &id }, opt);
    }

    /// Queue one notification to many recipients in bounded batches (64 recipients per batch),
    /// using multi-row SQL inserts when `backend` supports `pushBatch`.
    pub fn queueMany(
        d: *const Dispatcher,
        comptime Jobs: type,
        backend: anytype,
        io: Io,
        gpa: Allocator,
        recipients: []const Recipient,
        notification: anytype,
        opt: jobs.Options,
    ) !void {
        const N = @TypeOf(notification);
        comptime check(N);
        try d.known(N);
        if (recipients.len == 0 or N.via.len == 0) return;
        const batch_recipients = 64;
        const J = Job(N);
        var ids: [batch_recipients][32]u8 = undefined;
        var payloads: std.ArrayList(J.Payload) = .empty;
        defer payloads.deinit(gpa);
        var offset: usize = 0;
        while (offset < recipients.len) {
            const chunk = recipients[offset..@min(recipients.len, offset + batch_recipients)];
            payloads.clearRetainingCapacity();
            try payloads.ensureUnusedCapacity(gpa, chunk.len * N.via.len);
            for (chunk, 0..) |r, i| {
                const recipient = try d.selected(r);
                ids[i] = deliveryId(io);
                for (N.via) |name| {
                    payloads.appendAssumeCapacity(.{
                        .notification = notification,
                        .recipient = recipient,
                        .channel = name,
                        .delivery = &ids[i],
                    });
                }
            }
            try Jobs.dispatchBatch(backend, J, gpa, payloads.items, opt);
            offset += chunk.len;
        }
    }

    fn known(d: *const Dispatcher, comptime N: type) !void {
        for (N.via) |name| {
            if (std.mem.eql(u8, name, "mail")) continue;
            if (d.find(name) == null) return error.UnknownChannel;
        }
    }

    fn find(d: *const Dispatcher, name: Bytes) ?Channel {
        for (d.channels) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    pub fn deliver(d: *const Dispatcher, gpa: Allocator, io: Io, r: Recipient, notification: anytype, name: Bytes, id: Bytes) !void {
        return d.deliverSelected(gpa, io, try d.selected(r), notification, name, id);
    }

    fn deliverSelected(d: *const Dispatcher, gpa: Allocator, io: Io, r: Recipient, notification: anytype, name: Bytes, id: Bytes) !void {
        const N = @TypeOf(notification);
        if (std.mem.eql(u8, name, "mail")) {
            if (!@hasDecl(N, "toMail")) return error.UnknownChannel;
            const to = r.email orelse return;
            const mailer = d.mailer orelse return error.MissingMailer;
            const param_types = @typeInfo(@TypeOf(N.toMail)).@"fn".param_types;
            const message = if (param_types.len == 3) blk: {
                const Ctx = param_types[2].?;
                const ptr: Ctx = @ptrCast(@alignCast(d.context orelse return error.MissingContext));
                break :blk notification.toMail(r, ptr);
            } else notification.toMail(r);
            return mailer.send(gpa, io, message, .{ .to = &.{to}, .id = id });
        }
        const channel = d.find(name) orelse return error.UnknownChannel;
        if (std.mem.eql(u8, name, "webhook") and r.webhook == null) return;
        const data = try jobs.Json.encode(gpa, notification);
        defer gpa.free(data);
        try channel.sendFn(channel.ptr, gpa, io, &.{ .id = id, .kind = N.id, .recipient = r, .data = data });
    }
};

/// Not thread-safe.
pub const Fake = struct {
    pub const Record = struct { kind: []u8, recipient_id: i64, data: []u8 };
    gpa: Allocator,
    name: Bytes,
    capacity: usize,
    records: std.ArrayList(Record) = .empty,
    failure: ?anyerror = null,

    pub fn init(gpa: Allocator, name: Bytes, capacity: usize) Fake {
        return .{ .gpa = gpa, .name = name, .capacity = capacity };
    }
    pub fn deinit(f: *Fake) void {
        for (f.records.items) |r| {
            f.gpa.free(r.kind);
            f.gpa.free(r.data);
        }
        f.records.deinit(f.gpa);
        f.* = undefined;
    }
    pub fn channel(f: *Fake) Channel {
        return .of(f.name, Fake, f);
    }
    pub fn send(f: *Fake, _: Allocator, _: Io, d: *const Delivery) !void {
        if (f.failure) |err| return err;
        if (f.records.items.len >= f.capacity) return error.TooManyDeliveries;
        try f.records.ensureUnusedCapacity(f.gpa, 1);
        const kind = try f.gpa.dupe(u8, d.kind);
        errdefer f.gpa.free(kind);
        f.records.appendAssumeCapacity(.{ .kind = kind, .recipient_id = d.recipient.id, .data = try f.gpa.dupe(u8, d.data) });
    }

    pub fn count(f: *const Fake, comptime N: type) usize {
        var n: usize = 0;
        for (f.records.items) |r| n += @intFromBool(std.mem.eql(u8, r.kind, N.id));
        return n;
    }
    pub fn countWhere(f: *const Fake, comptime N: type, context: anytype, pred: anytype) !usize {
        var arena = std.heap.ArenaAllocator.init(f.gpa);
        defer arena.deinit();
        var n: usize = 0;
        for (f.records.items) |r| {
            if (std.mem.eql(u8, r.kind, N.id) and pred(context, try jobs.Json.decode(N, arena.allocator(), r.data))) n += 1;
        }
        return n;
    }
    pub fn expectSent(f: *const Fake, comptime N: type, expected: usize) !void {
        try std.testing.expectEqual(expected, f.count(N));
    }
    pub fn expectNotSent(f: *const Fake, comptime N: type) !void {
        try f.expectSent(N, 0);
    }
    pub fn expectSentTo(f: *const Fake, comptime N: type, recipient_id: i64) !void {
        for (f.records.items) |r| if (r.recipient_id == recipient_id and std.mem.eql(u8, r.kind, N.id)) return;
        std.debug.print("expected {s} sent to recipient {d} on {s}\n", .{ N.id, recipient_id, f.name });
        return error.TestExpectedSent;
    }
};

fn check(comptime N: type) void {
    if (!jobs.validName(N.id)) @compileError("notification ID must be a valid queue job ID");
    for (N.via) |name| if (std.mem.eql(u8, name, "mail") and !@hasDecl(N, "toMail")) @compileError("mail notifications need toMail");
}

fn deliveryId(io: Io) [32]u8 {
    var random: [16]u8 = undefined;
    io.random(&random);
    return std.fmt.bytesToHex(random, .lower);
}

pub fn Job(comptime N: type) type {
    comptime check(N);
    return struct {
        pub const id = N.id;
        pub const version = if (@hasDecl(N, "version")) N.version else 1;
        pub const Payload = struct { notification: N, recipient: Recipient, channel: Bytes, delivery: Bytes };
        pub fn handle(ctx: *jobs.Context, p: Payload) !void {
            try ctx.state(Dispatcher).deliver(ctx.allocator, ctx.io, p.recipient, p.notification, p.channel, p.delivery);
        }
    };
}
