const std = @import("std");
const builtin = @import("builtin");
const bazig = @import("bazig");

fn batch(count: usize) !usize {
    var buffer: [256]u8 = undefined;
    var total: usize = 0;
    for (0..count) |i| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try std.json.Stringify.value(.{
            .framework = "Bazig",
            .version = bazig.version,
            .id = i,
        }, .{}, &writer);
        std.mem.doNotOptimizeAway(writer.buffered());
        total += writer.buffered().len;
    }
    return total;
}

pub fn main(init: std.process.Init) !void {
    const iterations = 100_000;
    var samples: [5]u64 = undefined;
    const expected_bytes = try batch(iterations);
    for (&samples) |*elapsed| {
        const start = std.Io.Timestamp.now(init.io, .awake);
        const bytes = try batch(iterations);
        const end = std.Io.Timestamp.now(init.io, .awake);
        if (bytes != expected_bytes) return error.InconsistentBatch;
        const ns = start.durationTo(end).toNanoseconds();
        if (ns <= 0) return error.ClockResolution;
        elapsed.* = @intCast(ns);
    }

    var buffer: [512]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &stdout.interface;
    try std.json.Stringify.value(.{
        .workload = "std.json.fixed_writer",
        .bazig = bazig.version,
        .zig = builtin.zig_version_string,
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .mode = @tagName(builtin.mode),
        .iterations_per_sample = iterations,
        .bytes_per_sample = expected_bytes,
        .samples_ns = samples,
    }, .{}, out);
    try out.writeByte('\n');
    try out.flush();
}
