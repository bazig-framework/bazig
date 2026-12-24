//! Returned `Result(Model)` and `List(Model)` own any allocated string fields and free them on
//! `deinit`.
const std = @import("std");
const Conn = @import("root.zig").Conn;
const mapper = @import("mapper.zig");

/// `defaults_fn` must allocate any string slices from `alloc` so `Result.deinit(alloc)` can free
/// defaults and overrides uniformly.
pub fn Factory(comptime Model: type, comptime defaults_fn: fn (std.mem.Allocator, u64) std.mem.Allocator.Error!Model) type {
    const pk = mapper.pkName(Model);
    return struct {
        const Self = @This();
        seq: u64 = 0,

        pub fn init() Self {
            return .{};
        }

        pub fn nextSeq(f: *Self) u64 {
            f.seq += 1;
            return f.seq;
        }

        pub fn make(f: *Self, alloc: std.mem.Allocator, overrides: anytype) std.mem.Allocator.Error!mapper.Result(Model) {
            var value = try defaults_fn(alloc, f.nextSeq());
            errdefer mapper.freeModel(Model, alloc, value);

            const ov_info = @typeInfo(@TypeOf(overrides)).@"struct";
            inline for (ov_info.field_names) |name| {
                const FieldT = @FieldType(Model, name);
                const ov_val = @field(overrides, name);
                try assignField(FieldT, alloc, &@field(value, name), ov_val);
            }
            return .{ .value = value };
        }

        pub fn create(f: *Self, conn: Conn, alloc: std.mem.Allocator, overrides: anytype) !mapper.Result(Model) {
            var res = try f.make(alloc, overrides);
            errdefer res.deinit(alloc);
            const id = try mapper.insert(Model, conn, res.value);
            @field(res.value, pk) = id;
            return res;
        }

        pub fn createMany(f: *Self, conn: Conn, alloc: std.mem.Allocator, count: usize, overrides: anytype) !mapper.List(Model) {
            var list: std.ArrayList(Model) = .empty;
            errdefer {
                for (list.items) |item| mapper.freeModel(Model, alloc, item);
                list.deinit(alloc);
            }
            try list.ensureTotalCapacity(alloc, count);
            for (0..count) |_| {
                var one = try f.create(conn, alloc, overrides);
                errdefer one.deinit(alloc);
                list.appendAssumeCapacity(one.value);
            }
            return .{ .items = try list.toOwnedSlice(alloc) };
        }
    };
}

fn assignField(comptime FieldT: type, alloc: std.mem.Allocator, dest: *FieldT, val: anytype) std.mem.Allocator.Error!void {
    if (FieldT == []const u8 or FieldT == []u8) {
        const duped = try alloc.dupe(u8, val);
        alloc.free(dest.*);
        dest.* = duped;
        return;
    }
    const ti = @typeInfo(FieldT);
    if (ti == .optional) {
        const Child = ti.optional.child;
        if (Child == []const u8 or Child == []u8) {
            const new_slice: ?[]const u8 = val;
            const duped: ?[]u8 = if (new_slice) |s| try alloc.dupe(u8, s) else null;
            if (dest.*) |old| alloc.free(old);
            dest.* = duped;
            return;
        }
    }
    dest.* = val;
}
