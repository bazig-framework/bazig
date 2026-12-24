const scheduler = @import("bazig_scheduler");

pub const name = "sample";

pub fn run(ctx: *scheduler.Context, args: []const []const u8) !void {
    _ = ctx;
    _ = args;
}
