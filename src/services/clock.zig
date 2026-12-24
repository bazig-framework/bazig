const std = @import("std");

/// Unix milliseconds for persisted times. Only differences between monotonic readings are meaningful.
pub const Clock = union(enum) {
    system_io: std.Io,
    fake: *const FakeClock,
    pub fn system(io: std.Io) Clock {
        return .{ .system_io = io };
    }
    pub fn wallMs(self: Clock) i64 {
        return switch (self) {
            .system_io => |io| std.Io.Clock.real.now(io).toMilliseconds(),
            .fake => |f| f.wall_ms,
        };
    }
    pub fn monotonicMs(self: Clock) i64 {
        return switch (self) {
            .system_io => |io| std.Io.Clock.awake.now(io).toMilliseconds(),
            .fake => |f| f.elapsed_ms,
        };
    }
};

/// The clock borrows this value. Advance between test steps, with all readers paused.
pub const FakeClock = struct {
    wall_ms: i64,
    elapsed_ms: i64 = 0,
    pub fn init(wall: i64) FakeClock {
        return .{ .wall_ms = wall };
    }
    pub fn clock(self: *const FakeClock) Clock {
        return .{ .fake = self };
    }
    pub fn setWall(self: *FakeClock, wall: i64) void {
        self.wall_ms = wall;
    }
    pub fn advance(self: *FakeClock, ms: u63) !void {
        const wall = std.math.add(i64, self.wall_ms, ms) catch return error.ClockOverflow;
        self.elapsed_ms = std.math.add(i64, self.elapsed_ms, ms) catch return error.ClockOverflow;
        self.wall_ms = wall;
    }
};
