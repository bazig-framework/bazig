//! Passes every message to another transport and injects the faults of a `bazig.testing.sweep`.
const std = @import("std");
const mail = @import("root.zig");
const Faults = @import("bazig").testing.Faults;
const Faulty = @This();
/// Borrowed.
inner: mail.Transport,
/// Borrowed.
faults: *Faults,

pub fn transport(self: *Faulty) mail.Transport {
    return .of(Faulty, self);
}
/// `error.Timeout` means the message was delivered but its reply was lost.
/// After `error.TemporaryFailure` nothing was delivered.
pub fn send(self: *Faulty, gpa: std.mem.Allocator, io: std.Io, msg: *const mail.Message) !void {
    const lost = self.faults.admit("mail send") catch return error.TemporaryFailure;
    try self.inner.send(gpa, io, msg);
    if (lost) return error.Timeout;
}
