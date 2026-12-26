const std = @import("std");
pub const Purpose = enum { verify_email, reset_password, change_email };

pub const Message = struct {
    purpose: Purpose,
    token: [64]u8,
    address: [254]u8 = undefined,
    len: usize,
    pub fn email(self: *const Message) []const u8 {
        return self.address[0..self.len];
    }
};

/// Borrowed delivery target. Implementations used by HTTP workers must be thread-safe.
pub const Notifier = struct {
    ptr: *anyopaque,
    sendFn: *const fn (*anyopaque, Message) anyerror!void,
    pub fn send(self: Notifier, msg: Message) !void {
        try self.sendFn(self.ptr, msg);
    }
};

pub const FakeNotifier = struct {
    count: usize = 0,
    last: ?Message = null,
    pub fn notifier(self: *FakeNotifier) Notifier {
        return .{ .ptr = self, .sendFn = send };
    }
    fn send(ptr: *anyopaque, msg: Message) !void {
        const self: *FakeNotifier = @ptrCast(@alignCast(ptr));
        self.count += 1;
        self.last = msg;
    }
};

/// Development only. Never configure in production.
pub const LogNotifier = struct {
    pub fn notifier(self: *LogNotifier) Notifier {
        return .{ .ptr = self, .sendFn = send };
    }
    fn send(_: *anyopaque, msg: Message) !void {
        std.debug.print("Development {t} for {s} — code {s}\n", .{ msg.purpose, msg.email(), &msg.token });
    }
};
