const scheduler = @import("bazig_scheduler");

pub const task: scheduler.Task = .{
    .name = "sample",
    .schedule = .{ .every = .{ .hours = 1 } },
    .action = .{ .call = run },
};

fn run(ctx: *scheduler.Context) !void {
    _ = ctx;
}
