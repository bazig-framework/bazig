const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const posix = builtin.os.tag != .windows and builtin.os.tag != .wasi;

var requested: std.atomic.Value(bool) = .init(false);

fn handle(_: std.posix.SIG) callconv(.c) void {
    requested.store(true, .release);
}

pub const Options = struct {
    stdin: bool = true,
};

/// Block until SIGINT or SIGTERM arrives on POSIX systems, or until standard input ends when
/// `options.stdin` is set. Call from one thread at a time. Windows relies on standard input or
/// Ctrl+C.
pub fn wait(io: Io, options: Options) !void {
    requested.store(false, .release);
    if (posix) {
        const action: std.posix.Sigaction = .{ .handler = .{ .handler = handle }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.INT, &action, null);
        std.posix.sigaction(.TERM, &action, null);
    }
    var ended: Io.Event = .unset;
    var input = if (options.stdin) try io.concurrent(readInput, .{ io, &ended }) else null;
    defer if (input) |*task| task.cancel(io);
    while (!requested.load(.acquire) and !ended.isSet()) {
        ended.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return err,
        };
    }
}

fn readInput(io: Io, ended: *Io.Event) void {
    defer ended.set(io);
    var buffer: [64]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buffer);
    _ = input.interface.takeByte() catch |err| {
        if (err == error.EndOfStream) std.log.info("standard input closed, stopping", .{});
        return;
    };
}
