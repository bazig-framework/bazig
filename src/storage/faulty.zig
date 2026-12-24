//! Passes every call to another disk and injects the faults of a `bazig.testing.sweep`.
const std = @import("std");
const storage = @import("root.zig");
const Faults = @import("bazig").testing.Faults;
const Faulty = @This();
/// Borrowed.
inner: storage.Disk,
/// Borrowed.
faults: *Faults,

pub fn disk(self: *Faulty) storage.Disk {
    return .init(self);
}
/// True means the caller applies the call, then returns `error.Timeout`.
fn admit(self: *Faulty, call: []const u8) !bool {
    return self.faults.admit(call) catch error.StorageUnavailable;
}
pub fn metadata(self: *Faulty, key: []const u8) !storage.Metadata {
    const lost = try self.admit("storage stat");
    const result = self.inner.stat(key);
    return if (lost) error.Timeout else result;
}
pub fn readObject(self: *Faulty, key: []const u8, out: *std.Io.Writer, opt: storage.Options) !u64 {
    const lost = try self.admit("storage read");
    const result = self.inner.readStream(key, out, opt);
    return if (lost) error.Timeout else result;
}
pub fn writeObject(self: *Faulty, key: []const u8, input: *std.Io.Reader, opt: storage.Options) !u64 {
    const lost = try self.admit("storage write");
    const result = self.inner.writeStream(key, input, opt);
    return if (lost) error.Timeout else result;
}
pub fn copyObject(self: *Faulty, from: []const u8, to: []const u8) !void {
    const lost = try self.admit("storage copy");
    const result = self.inner.copy(from, to);
    return if (lost) error.Timeout else result;
}
pub fn deleteObject(self: *Faulty, key: []const u8) !void {
    const lost = try self.admit("storage delete");
    const result = self.inner.delete(key);
    return if (lost) error.Timeout else result;
}
