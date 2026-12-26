//! Explicitly owned application services, usable without HTTP or any database.
const std = @import("std");
pub const Clock = @import("clock.zig").Clock;
pub const FakeClock = @import("clock.zig").FakeClock;
pub const Service = @import("registry.zig").Service;
pub const Registry = @import("registry.zig").Registry;
pub const health = @import("health.zig");
pub const time = @import("time.zig");
pub const correlation = @import("correlation.zig");
pub const redacted = @import("redact.zig").redacted;
/// `std.http.Client`, except that https refuses a certificate not issued by a certificate authority.
pub const HttpClient = @import("http_client.zig");
pub const TlsClient = @import("tls_client.zig"); // internal

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    clock: Clock,
    pub fn init(gpa: std.mem.Allocator, io: std.Io) Runtime {
        return .{ .gpa = gpa, .io = io, .clock = .system(io) };
    }
};

pub const Limits = struct {
    concurrency: u16 = 1,
    execution_bytes: usize = 64 * 1024,

    pub fn fromEnv(env: *const std.process.Environ.Map) !Limits {
        var cfg: Limits = .{};
        if (env.get("BAZIG_CONCURRENCY")) |v| cfg.concurrency = std.fmt.parseInt(u16, v, 10) catch return error.InvalidConcurrency;
        if (env.get("BAZIG_EXECUTION_BYTES")) |v| cfg.execution_bytes = std.fmt.parseInt(usize, v, 10) catch return error.InvalidExecutionBytes;
        try cfg.validate();
        return cfg;
    }
    pub fn validate(cfg: Limits) !void {
        if (cfg.concurrency == 0) return error.InvalidConcurrency;
        if (cfg.execution_bytes == 0 or cfg.execution_bytes > @as(usize, std.math.maxInt(usize)) / cfg.concurrency) return error.InvalidExecutionBytes;
    }
};

/// A worker owns one fixed buffer. Keep it stable while borrowing its allocator.
pub const Execution = struct {
    gpa: std.mem.Allocator,
    scratch: std.heap.FixedBufferAllocator,
    pub fn init(gpa: std.mem.Allocator, limits: Limits) !Execution {
        try limits.validate();
        return .{ .gpa = gpa, .scratch = .init(try gpa.alloc(u8, limits.execution_bytes)) };
    }
    pub fn allocator(self: *Execution) std.mem.Allocator {
        return self.scratch.allocator();
    }
    pub fn reset(self: *Execution) void {
        self.scratch.reset();
    }
    pub fn deinit(self: *Execution) void {
        self.gpa.free(self.scratch.buffer);
        self.* = undefined;
    }
};
