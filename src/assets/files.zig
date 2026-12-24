const std = @import("std");
const Io = std.Io;
const paths = @import("paths.zig");
const Manifest = @import("manifest.zig").Manifest;
const Input = @import("manifest.zig").Input;

const Parent = struct {
    dir: Io.Dir,
    leaf: []const u8,
    owned: bool = false,

    fn close(self: Parent, io: Io) void {
        if (self.owned) self.dir.close(io);
    }
};

// Pin each parent to an open directory handle. Never give a multi-component
// path to an operation that could follow an intermediate symlink.
fn parent(io: Io, root: Io.Dir, name: []const u8, create: bool) !Parent {
    if (!paths.valid(name)) return error.InvalidPath;
    var p: Parent = .{ .dir = root, .leaf = name };
    errdefer p.close(io);
    while (std.mem.findScalar(u8, p.leaf, '/')) |i| {
        const part = p.leaf[0..i];
        if (create) p.dir.createDir(io, part, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const next = try p.dir.openDir(io, part, .{ .follow_symlinks = false });
        p.close(io);
        p = .{ .dir = next, .leaf = p.leaf[i + 1 ..], .owned = true };
    }
    return p;
}

/// The caller owns the result and frees it with gpa. The directory and name are borrowed.
pub fn read(gpa: std.mem.Allocator, io: Io, root: Io.Dir, name: []const u8, max_bytes: usize) ![]u8 {
    const p = try parent(io, root, name, false);
    defer p.close(io);
    if ((try p.dir.statFile(io, p.leaf, .{ .follow_symlinks = false })).kind != .file) return error.NotRegularFile;
    const file = try p.dir.openFile(io, p.leaf, .{ .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.size > max_bytes) return error.AssetTooLarge;
    const bytes = try gpa.alloc(u8, @intCast(stat.size));
    errdefer gpa.free(bytes);
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len or try file.length(io) != bytes.len) return error.FileChanged;
    return bytes;
}

/// Each file is replaced atomically. Directories and names are borrowed. Call deinit on the
/// returned manifest.
pub fn build(gpa: std.mem.Allocator, io: Io, source: Io.Dir, dest: Io.Dir, names: []const []const u8, max_bytes: usize) !Manifest {
    if (names.len > Manifest.max_entries) return error.TooManyAssets;
    const inputs = try gpa.alloc(Input, names.len);
    defer gpa.free(inputs);
    var count: usize = 0;
    defer for (inputs[0..count]) |input| gpa.free(input.bytes);
    var remaining = max_bytes;
    for (inputs, names) |*input, name| {
        input.* = .{ .name = name, .bytes = try read(gpa, io, source, name, remaining) };
        count += 1;
        remaining -= input.bytes.len;
    }
    var manifest = try Manifest.init(gpa, inputs);
    errdefer manifest.deinit();
    for (inputs) |input| {
        const p = try parent(io, dest, try manifest.path(input.name), true);
        defer p.close(io);
        var tmp = try p.dir.createFileAtomic(io, p.leaf, .{ .replace = true });
        defer tmp.deinit(io);
        try tmp.file.writePositionalAll(io, input.bytes, 0);
        try tmp.replace(io);
    }
    var tmp = try dest.createFileAtomic(io, "manifest.json", .{ .replace = true });
    defer tmp.deinit(io);
    var buf: [8192]u8 = undefined;
    var out = tmp.file.writer(io, &buf);
    manifest.write(&out.interface) catch |err| return out.err orelse err;
    out.interface.flush() catch |err| return out.err orelse err;
    try io.checkCancel();
    try tmp.replace(io);
    return manifest;
}
