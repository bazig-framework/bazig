const std = @import("std");
const storage = @import("root.zig");
const Fake = @This();
gpa: std.mem.Allocator,
files: std.StringHashMapUnmanaged([]u8) = .empty,
used: usize = 0,
limit: usize,
failure: ?anyerror = null,

pub fn init(gpa: std.mem.Allocator, limit: usize) Fake {
    return .{ .gpa = gpa, .limit = limit };
}
pub fn disk(self: *Fake) storage.Disk {
    return .init(self);
}
pub fn deinit(self: *Fake) void {
    var it = self.files.iterator();
    while (it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.files.deinit(self.gpa);
    self.* = undefined;
}
pub fn expectExists(self: *Fake, key: []const u8) !void {
    if (!try self.disk().exists(key)) return error.MissingFile;
}
pub fn expectMissing(self: *Fake, key: []const u8) !void {
    if (try self.disk().exists(key)) return error.UnexpectedFile;
}
fn bytes(self: *Fake, key: []const u8) ![]const u8 {
    if (self.failure) |err| return err;
    return self.files.get(key) orelse error.FileNotFound;
}
pub fn metadata(self: *Fake, key: []const u8) !storage.Metadata {
    return .{ .size = (try self.bytes(key)).len };
}
pub fn readObject(self: *Fake, key: []const u8, out: *std.Io.Writer, opt: storage.Options) !u64 {
    var r = std.Io.Reader.fixed(try self.bytes(key));
    return storage.transfer(null, &r, out, opt);
}
pub fn writeObject(self: *Fake, key: []const u8, r: *std.Io.Reader, opt: storage.Options) !u64 {
    if (self.failure) |err| return err;
    const existing = self.files.get(key);
    const old_size = if (existing) |old| old.len else 0;
    var options = opt;
    options.max_bytes = @min(opt.max_bytes, self.limit - self.used + old_size);
    var w = std.Io.Writer.Allocating.init(self.gpa);
    defer w.deinit();
    _ = storage.transfer(null, r, &w.writer, options) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    const data = try w.toOwnedSlice();
    errdefer self.gpa.free(data);
    if (existing) |old| {
        self.files.getPtr(key).?.* = data;
        self.gpa.free(old);
    } else {
        const name = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(name);
        try self.files.put(self.gpa, name, data);
    }
    self.used = self.used - old_size + data.len;
    return data.len;
}
pub fn deleteObject(self: *Fake, key: []const u8) !void {
    if (self.failure) |err| return err;
    const entry = self.files.fetchRemove(key) orelse return error.FileNotFound;
    self.used -= entry.value.len;
    self.gpa.free(entry.key);
    self.gpa.free(entry.value);
}
pub fn copyObject(self: *Fake, from: []const u8, to: []const u8) !void {
    try self.disk().put(to, try self.bytes(from));
}
