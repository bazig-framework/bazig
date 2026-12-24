const std = @import("std");
const Config = @import("config.zig");
const Workspace = @This();

gpa: std.mem.Allocator,
storage: []u8,
input: []u8,
head: []u8,
body: []u8,
scratch: std.heap.FixedBufferAllocator,

pub fn init(gpa: std.mem.Allocator, config: Config) !Workspace {
    try config.validate();
    const h = config.header_bytes;
    const end = 2 * h + config.body_bytes + 1;
    const storage = try gpa.alloc(u8, end + config.scratch_bytes);
    return .{
        .gpa = gpa,
        .storage = storage,
        .input = storage[0..h],
        .head = storage[h..][0..h],
        .body = storage[2 * h .. end],
        .scratch = .init(storage[end..]),
    };
}

pub fn deinit(space: *Workspace) void {
    space.gpa.free(space.storage);
    space.* = undefined;
}

/// Borrow this allocator while the workspace stays at a stable address.
pub fn allocator(space: *Workspace) std.mem.Allocator {
    return space.scratch.allocator();
}

/// Invalidate all request allocations, retaining the worker's fixed backing storage.
pub fn reset(space: *Workspace) void {
    space.scratch.reset();
}
