//! Passes every delivery to another channel and injects the faults of a `bazig.testing.sweep`.
const std = @import("std");
const root = @import("root.zig");
const Faults = @import("bazig").testing.Faults;
const Faulty = @This();
/// Borrowed.
inner: root.Channel,
/// Borrowed.
faults: *Faults,

pub fn channel(self: *Faulty) root.Channel {
    return .of(self.inner.name, Faulty, self);
}
/// `error.Timeout` means the delivery arrived but its reply was lost.
/// After `error.TemporaryFailure` nothing was delivered.
pub fn send(self: *Faulty, gpa: std.mem.Allocator, io: std.Io, d: *const root.Delivery) !void {
    const lost = self.faults.admit(self.inner.name) catch return error.TemporaryFailure;
    try self.inner.sendFn(self.inner.ptr, gpa, io, d);
    if (lost) return error.Timeout;
}
