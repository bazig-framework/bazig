const std = @import("std");
const Io = std.Io;
const storage = @import("root.zig");
const Local = @This();
dir: Io.Dir,
io: Io,

pub fn disk(self: *Local) storage.Disk {
    return .init(self);
}

const Parent = struct {
    dir: Io.Dir,
    leaf: []const u8,
    owned: bool = false,
    fn close(p: Parent, io: Io) void {
        if (p.owned) p.dir.close(io);
    }
};

/// Walk one validated component at a time. Never resolve a symlinked directory.
fn parent(self: *Local, key: []const u8, create: bool) !Parent {
    var p = Parent{ .dir = self.dir, .leaf = key };
    errdefer p.close(self.io);
    while (std.mem.findScalar(u8, p.leaf, '/')) |i| {
        const part = p.leaf[0..i];
        if (create) p.dir.createDir(self.io, part, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const next = try p.dir.openDir(self.io, part, .{ .follow_symlinks = false });
        p.close(self.io);
        p = .{ .dir = next, .leaf = p.leaf[i + 1 ..], .owned = true };
    }
    return p;
}
fn open(self: *Local, key: []const u8) !Io.File {
    const p = try self.parent(key, false);
    defer p.close(self.io);
    const file = try p.dir.openFile(self.io, p.leaf, .{ .follow_symlinks = false });
    errdefer file.close(self.io);
    if ((try file.stat(self.io)).kind != .file) return error.NotRegularFile;
    return file;
}
pub fn metadata(self: *Local, key: []const u8) !storage.Metadata {
    const file = try self.open(key);
    defer file.close(self.io);
    return .{ .size = try file.length(self.io) };
}
pub fn readObject(self: *Local, key: []const u8, out: *Io.Writer, opt: storage.Options) !u64 {
    const file = try self.open(key);
    defer file.close(self.io);
    if (try file.length(self.io) > opt.max_bytes) return error.TooLarge;
    var buf: [4096]u8 = undefined;
    var r = file.reader(self.io, &buf);
    return storage.transfer(self.io, &r.interface, out, opt) catch |err| switch (err) {
        error.ReadFailed => return r.err orelse err,
        else => return err,
    };
}
pub fn writeObject(self: *Local, key: []const u8, input: *Io.Reader, opt: storage.Options) !u64 {
    const p = try self.parent(key, true);
    defer p.close(self.io);
    var tmp = try p.dir.createFileAtomic(self.io, p.leaf, .{ .replace = true });
    defer tmp.deinit(self.io);
    var buf: [4096]u8 = undefined;
    var w = tmp.file.writer(self.io, &buf);
    const size = storage.transfer(self.io, input, &w.interface, opt) catch |err| switch (err) {
        error.WriteFailed => return w.err orelse err,
        else => return err,
    };
    w.interface.flush() catch |err| return w.err orelse err;
    try self.io.checkCancel();
    try tmp.replace(self.io);
    return size;
}
pub fn copyObject(self: *Local, from: []const u8, to: []const u8) !void {
    const file = try self.open(from);
    defer file.close(self.io);
    var buf: [4096]u8 = undefined;
    var r = file.reader(self.io, &buf);
    _ = try self.writeObject(to, &r.interface, .{});
}
pub fn deleteObject(self: *Local, key: []const u8) !void {
    const p = try self.parent(key, false);
    defer p.close(self.io);
    try p.dir.deleteFile(self.io, p.leaf);
}
