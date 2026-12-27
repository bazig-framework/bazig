//! A Disk borrows its driver.
const std = @import("std");
const Io = std.Io;
pub const Local = @import("local.zig");
pub const Fake = @import("fake.zig");
/// Tests only.
pub const Faulty = @import("faulty.zig");
pub const S3 = @import("s3.zig");
pub const images = @import("images.zig");
const Key = []const u8;
pub const Metadata = struct { size: u64 };
pub const Options = struct {
    max_bytes: u64 = std.math.maxInt(u64),
    chunk_bytes: usize = 16384,
    progress: ?struct { ptr: *anyopaque, report: *const fn (*anyopaque, u64) anyerror!void } = null,
    pub fn validate(opt: Options) !void {
        if (opt.chunk_bytes == 0 or opt.chunk_bytes > 16384) return error.InvalidChunkSize;
    }
};

pub fn validateKey(key: Key) !void {
    if (key.len > 1024 or !std.unicode.utf8ValidateSlice(key)) return error.InvalidKey;
    var names = std.mem.splitScalar(u8, key, '/');
    while (names.next()) |part| {
        if (part.len == 0 or part.len > 255 or part[part.len - 1] == '.' or part[part.len - 1] == ' ') return error.InvalidKey;
        for (part) |c| if (c < 32 or std.mem.findScalar(u8, "\\:*?\"<>|", c) != null) return error.InvalidKey;
        var parts = std.mem.splitScalar(u8, part, '.');
        const base = std.mem.trimEnd(u8, parts.first(), " ");
        for ([_]Key{ "con", "prn", "aux", "nul", "conin$", "conout$" }) |name| if (std.ascii.eqlIgnoreCase(base, name)) return error.InvalidKey;
        if (base.len >= 4 and (std.ascii.eqlIgnoreCase(base[0..3], "com") or std.ascii.eqlIgnoreCase(base[0..3], "lpt"))) {
            const suffix = base[3..];
            if (suffix.len == 1 and std.ascii.isDigit(suffix[0])) return error.InvalidKey;
            for ([_]Key{ "¹", "²", "³" }) |digit| if (std.mem.eql(u8, suffix, digit)) return error.InvalidKey;
        }
    }
}

pub const Disk = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    const VTable = struct {
        read: *const fn (*anyopaque, Key, *Io.Writer, Options) anyerror!u64,
        write: *const fn (*anyopaque, Key, *Io.Reader, Options) anyerror!u64,
        copy: *const fn (*anyopaque, Key, Key) anyerror!void,
        delete: *const fn (*anyopaque, Key) anyerror!void,
        stat: *const fn (*anyopaque, Key) anyerror!Metadata,
    };
    pub fn init(driver: anytype) Disk {
        const T = @TypeOf(driver);
        const Adapter = struct {
            fn cast(p: *anyopaque) T {
                return @ptrCast(@alignCast(p));
            }
            fn read(p: *anyopaque, k: Key, w: *Io.Writer, o: Options) !u64 {
                return cast(p).readObject(k, w, o);
            }
            fn write(p: *anyopaque, k: Key, r: *Io.Reader, o: Options) !u64 {
                return cast(p).writeObject(k, r, o);
            }
            fn duplicate(p: *anyopaque, a: Key, b: Key) !void {
                return cast(p).copyObject(a, b);
            }
            fn remove(p: *anyopaque, k: Key) !void {
                return cast(p).deleteObject(k);
            }
            fn info(p: *anyopaque, k: Key) !Metadata {
                return cast(p).metadata(k);
            }
            const table = VTable{ .read = read, .write = write, .copy = duplicate, .delete = remove, .stat = info };
        };
        return .{ .ptr = driver, .vtable = &Adapter.table };
    }
    pub fn stat(self: Disk, key: Key) !Metadata {
        try validateKey(key);
        return self.vtable.stat(self.ptr, key);
    }
    pub fn exists(self: Disk, key: Key) !bool {
        _ = self.stat(key) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }
    pub fn copy(self: Disk, from: Key, to: Key) !void {
        try validateKey(from);
        try validateKey(to);
        if (std.mem.eql(u8, from, to)) {
            _ = try self.stat(from);
            return;
        }
        try self.vtable.copy(self.ptr, from, to);
    }
    pub fn delete(self: Disk, key: Key) !void {
        try validateKey(key);
        try self.vtable.delete(self.ptr, key);
    }
    pub fn readStream(self: Disk, key: Key, out: *Io.Writer, opt: Options) !u64 {
        try validateKey(key);
        try opt.validate();
        return self.vtable.read(self.ptr, key, out, opt);
    }
    pub fn writeStream(self: Disk, key: Key, input: *Io.Reader, opt: Options) !u64 {
        try validateKey(key);
        try opt.validate();
        return self.vtable.write(self.ptr, key, input, opt);
    }
    pub fn put(self: Disk, key: Key, bytes: []const u8) !void {
        var r = Io.Reader.fixed(bytes);
        _ = try self.writeStream(key, &r, .{ .max_bytes = bytes.len });
    }
    /// Caller frees the returned slice with gpa.
    pub fn get(self: Disk, gpa: std.mem.Allocator, key: Key, limit: usize) ![]u8 {
        var out = Io.Writer.Allocating.init(gpa);
        defer out.deinit();
        _ = self.readStream(key, &out.writer, .{ .max_bytes = limit }) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => return err,
        };
        return out.toOwnedSlice();
    }
};

/// Transfers at most max_bytes. Probe one extra byte at the limit, never forward it.
pub fn transfer(io: ?Io, r: *Io.Reader, w: *Io.Writer, opt: Options) !u64 {
    try opt.validate();
    var total: u64 = 0;
    var buf: [16384]u8 = undefined;
    while (true) {
        if (io) |i| try i.checkCancel();
        const room = opt.max_bytes - total;
        const len: usize = @intCast(@min(opt.chunk_bytes, room +| 1));
        const n = try r.readSliceShort(buf[0..len]);
        if (n > room) return error.TooLarge;
        if (n == 0) break;
        try w.writeAll(buf[0..n]);
        total += n;
        if (opt.progress) |p| try p.report(p.ptr, total);
        if (n < len) break;
    }
    return total;
}
