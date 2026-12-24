const std = @import("std");
const Runtime = @import("root.zig").Runtime;

/// Config slices remain borrowed until registry teardown.
pub fn Service(comptime T: type) type {
    return struct {
        pub const Value = T;
        config: T.Config,
        lazy: bool = false,
        is_default: bool = false,
        ready: std.atomic.Value(bool) = .init(false),
        value: T = undefined,
    };
}

pub fn Registry(comptime Layout: type) type {
    const names = @typeInfo(Layout).@"struct".field_names;
    const Key = std.meta.FieldEnum(Layout);
    return struct {
        const Self = @This();
        runtime: Runtime,
        slots: Layout,
        mutex: std.Io.Mutex = .init,
        order: [names.len]usize = undefined,
        count: usize = 0,

        fn Value(comptime name: []const u8) type {
            return @FieldType(Layout, name).Value;
        }
        pub fn start(self: *Self, rt: Runtime, layout: Layout) !void {
            self.* = .{ .runtime = rt, .slots = layout };
            errdefer self.deinit();
            inline for (names, 0..) |name, i| {
                const T = Value(name);
                const slot = &@field(self.slots, name);
                switch (@typeInfo(T.Config)) {
                    .@"struct", .@"enum", .@"union" => if (@hasDecl(T.Config, "validate")) try slot.config.validate(),
                    else => {},
                }
                inline for (names[0..i]) |prev| {
                    if (Value(prev) == T and slot.is_default and @field(self.slots, prev).is_default) return error.DuplicateDefault;
                }
            }
            inline for (names) |name| {
                if (!@field(self.slots, name).lazy) _ = try self.ensure(name);
            }
        }

        /// Caller is starting the registry or holds the initialization lock.
        fn ensure(self: *Self, comptime name: []const u8) anyerror!*Value(name) {
            const T = Value(name);
            const slot = &@field(self.slots, name);
            if (slot.ready.load(.acquire)) return &slot.value;
            const index = comptime std.meta.fieldIndex(Layout, name).?;
            if (@hasDecl(T, "Dependencies")) {
                var deps: T.Dependencies = undefined;
                inline for (@typeInfo(T.Dependencies).@"struct".field_names) |dep| {
                    const pos = comptime std.meta.fieldIndex(Layout, dep) orelse @compileError("unknown service " ++ dep);
                    if (pos >= index) @compileError(name ++ " must follow its dependency " ++ dep);
                    @field(deps, dep) = try self.ensure(dep);
                }
                slot.value = try T.init(self.runtime, slot.config, deps);
            } else slot.value = try T.init(self.runtime, slot.config);
            self.order[self.count] = index;
            self.count += 1;
            slot.ready.store(true, .release);
            return &slot.value;
        }

        /// Published instances take the lock-free path.
        pub fn get(self: *Self, comptime key: Key) !*Value(@tagName(key)) {
            const slot = &@field(self.slots, @tagName(key));
            if (slot.ready.load(.acquire)) return &slot.value;
            try self.mutex.lock(self.runtime.io);
            defer self.mutex.unlock(self.runtime.io);
            return self.ensure(@tagName(key));
        }

        pub fn named(self: *Self, comptime T: type, name: []const u8) !*T {
            inline for (names) |field| if (Value(field) == T and std.mem.eql(u8, name, field)) return self.get(@field(Key, field));
            return error.UnknownService;
        }
        pub fn default(self: *Self, comptime T: type) !*T {
            inline for (names) |field| if (Value(field) == T and @field(self.slots, field).is_default) return self.get(@field(Key, field));
            return error.NoDefault;
        }
        pub fn deinit(self: *Self) void {
            while (self.count > 0) {
                self.count -= 1;
                const index = self.order[self.count];
                inline for (names, 0..) |name, i| if (i == index) @field(self.slots, name).value.deinit();
            }
            self.* = undefined;
        }
    };
}
