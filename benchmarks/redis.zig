const std = @import("std");
const Io = std.Io;
const redis = @import("bazig_redis");

const ops = 5000;
const batch = 100;

fn nsPerOp(io: Io, start: Io.Timestamp, n: usize) u64 {
    const ns = start.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds();
    return @intCast(@divTrunc(@max(0, ns), @as(i128, @intCast(n))));
}

fn report(out: *Io.Writer, name: []const u8, service_ns: u64, baseline: []const u8, baseline_ns: u64) !void {
    try out.print("{{\"bench\":\"{s}\",\"ops\":{d},\"ns_per_op\":{d},\"baseline\":\"{s}\",\"baseline_ns_per_op\":{d}}}\n", .{ name, ops, service_ns, baseline, baseline_ns });
    try out.flush();
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var buf: [1024]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &buf);
    const out = &stdout.interface;
    const port = init.environ_map.get("BAZIG_TEST_REDIS_PORT") orelse return error.MissingConfig;

    var pool = try redis.Pool.init(gpa, io, .{
        .port = try std.fmt.parseInt(u16, port, 10),
        .password = init.environ_map.get("BAZIG_TEST_REDIS_PASSWORD"),
    }, .{ .size = 1 });
    defer pool.deinit();
    const store = try redis.Store.init(&pool, "bench");

    var start = Io.Timestamp.now(io, .awake);
    for (0..ops) |_| {
        try store.put("k", "value", .{ .ttl_ms = 60_000 });
        const v = (try store.get(gpa, "k")).?;
        gpa.free(v);
    }
    const store_ns = nsPerOp(io, start, ops);

    var c = try pool.acquire();
    defer pool.release(c);
    start = Io.Timestamp.now(io, .awake);
    for (0..ops) |_| {
        try c.set("bench-raw", "value", 60_000);
        const v = (try c.get(gpa, "bench-raw")).?;
        gpa.free(v);
    }
    try report(out, "redis_store_put_get", store_ns, "raw_set_get", nsPerOp(io, start, ops));

    const cmd: redis.Command = &.{ "SET", "bench-pipe", "value" };
    const cmds: [batch]redis.Command = @splat(cmd);
    start = Io.Timestamp.now(io, .awake);
    for (0..ops / batch) |_| {
        var reply = try c.pipeline(gpa, &cmds);
        reply.deinit();
    }
    const pipe_ns = nsPerOp(io, start, ops);
    start = Io.Timestamp.now(io, .awake);
    for (0..ops) |_| {
        var reply = try c.command(gpa, cmd);
        reply.deinit();
    }
    try report(out, "redis_pipeline_set", pipe_ns, "sequential_set", nsPerOp(io, start, ops));
    var reply = try c.command(gpa, &.{ "DEL", "bench-raw", "bench-pipe" });
    reply.deinit();
}
