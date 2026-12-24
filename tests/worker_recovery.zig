const std = @import("std");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const queue = @import("bazig_queue");
const services = @import("bazig_services");

const Step = struct {
    pub const id = "recovery.step";
    pub const version = 1;
    pub const Payload = struct { index: u8 };
    pub fn handle(ctx: *queue.Context, payload: Payload) !void {
        if (payload.index == 0 and ctx.attempt == 1) std.process.exit(73);
        const next = ctx.state(u8);
        if (payload.index != next.* or ctx.attempt != (if (next.* == 0) @as(u16, 2) else 1)) return error.UnexpectedOrder;
        next.* += 1;
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.InvalidArgs;
    const crash = std.mem.eql(u8, args[2], "crash");
    var raw = try sqlite.Connection.open(args[1], .{});
    defer raw.close();
    var clock = services.FakeClock.init(if (crash) 1000 else 12000);
    const q = queue.Sql{ .conn = raw.db(), .io = init.io, .gpa = init.gpa, .clock = clock.clock() };
    if (crash) {
        var buf: [512]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try db.migrate(q.conn, q.gpa, &.{ queue.Sql.schema, queue.workers.schema, queue.Flow.schema }, .up, &w);
        _ = try (queue.Flow{ .q = q }).start(.chain, "default", &.{
            .{ .id = Step.id, .version = 1, .bytes = "{\"index\":0}" },
            .{ .id = Step.id, .version = 1, .bytes = "{\"index\":1}" },
        }, null);
    }
    var next: u8 = 0;
    var worker = try queue.Worker(queue.Registry(.{Step})).init(q, &next, .{ .name = "recover", .timeout_ms = 5000, .lease_ms = 10000 });
    defer worker.deinit();
    try worker.run(.{ .stop_when_empty = true });
    if (crash or next != 2 or try q.pending("default") != 0 or try q.failed("default") != 0) return error.RecoveryFailed;
}
