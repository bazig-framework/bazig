const queue = @import("bazig_queue");

pub const id = "sample";
pub const version = 1;
pub const Payload = struct { record_id: i64 };

pub fn handle(ctx: *queue.Context, payload: Payload) !void {
    _ = ctx;
    _ = payload;
}
