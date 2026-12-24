//! The application owns one thread-safe `Registry`, passes it to the server (`Config.metrics`),
//! database pools and queue workers, and may render it itself or let the server's separate metrics
//! listener serve `/metrics`.
const std = @import("std");
const Io = std.Io;

pub const max_series = 1024;
pub const max_collectors = 8;

const bucket_bounds = [_]f64{ 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10 };
const bucket_count = bucket_bounds.len;

const Kind = enum { counter, gauge, histogram };
const Family = enum(usize) { http_requests, http_duration, db_queries, db_query_duration, db_pool_connections, db_pool_acquire_duration, db_pool_acquire_failures, queue_depth, queue_job_outcomes, sse_streams, websocket_connections };
const family_count = @typeInfo(Family).@"enum".field_names.len;
const family_info = [family_count]struct { name: []const u8, help: []const u8, kind: Kind }{
    .{ .name = "bazig_http_requests_total", .help = "HTTP requests by route name, method and status.", .kind = .counter },
    .{ .name = "bazig_http_request_duration_seconds", .help = "HTTP request duration in seconds by route name.", .kind = .histogram },
    .{ .name = "bazig_db_queries_total", .help = "Database queries by dialect, operation and result.", .kind = .counter },
    .{ .name = "bazig_db_query_duration_seconds", .help = "Database query duration in seconds by dialect and operation.", .kind = .histogram },
    .{ .name = "bazig_db_pool_connections", .help = "Database pool connections by pool and state.", .kind = .gauge },
    .{ .name = "bazig_db_pool_acquire_duration_seconds", .help = "Database pool acquire duration in seconds by pool.", .kind = .histogram },
    .{ .name = "bazig_db_pool_acquire_failures_total", .help = "Database pool acquire failures by pool.", .kind = .counter },
    .{ .name = "bazig_queue_depth", .help = "Waiting and failed queue jobs by queue.", .kind = .gauge },
    .{ .name = "bazig_queue_job_outcomes_total", .help = "Recorded queue job attempts by queue, job type and outcome.", .kind = .counter },
    .{ .name = "bazig_sse_streams", .help = "Current open Server-Sent Event streams by route name.", .kind = .gauge },
    .{ .name = "bazig_websocket_connections", .help = "Current open WebSocket connections by route name.", .kind = .gauge },
};

const Value = struct {
    scalar: u64 = 0,
    count: u64 = 0,
    sum: f64 = 0,
    buckets: [bucket_count]u64 = @splat(0),
};

const Map = std.StringHashMapUnmanaged(Value);

/// `ptr` and `registry` must stay valid until the registry is deinitialized. The callback must not
/// call `render`.
pub const Collector = struct {
    ptr: *anyopaque,
    call: *const fn (*anyopaque, *Registry) void,
};

const Labels = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    fn add(self: *Labels, name: []const u8, value: []const u8) bool {
        var i = self.len;
        if (i != 0) {
            if (i >= self.buf.len) return false;
            self.buf[i] = ',';
            i += 1;
        }
        if (self.buf.len - i < name.len + 3) return false;
        @memcpy(self.buf[i..][0..name.len], name);
        i += name.len;
        self.buf[i] = '=';
        self.buf[i + 1] = '"';
        i += 2;
        for (value) |c| {
            switch (c) {
                '\\', '"', '\n' => {
                    if (self.buf.len - i < 2) return false;
                    self.buf[i] = '\\';
                    self.buf[i + 1] = if (c == '\n') 'n' else c;
                    i += 2;
                },
                else => {
                    if (i >= self.buf.len) return false;
                    self.buf[i] = c;
                    i += 1;
                },
            }
        }
        if (i >= self.buf.len) return false;
        self.buf[i] = '"';
        self.len = i + 1;
        return true;
    }

    fn slice(self: *const Labels) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Thread-safe registry of the framework's Prometheus metrics. It owns copied label keys; `deinit`
/// frees them.
pub const Registry = struct {
    gpa: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    maps: [family_count]Map = undefined,
    series: usize = 0,
    collectors: [max_collectors]Collector = undefined,
    collector_count: usize = 0,

    pub fn init(gpa: std.mem.Allocator, io: Io) Registry {
        var registry: Registry = .{ .gpa = gpa, .io = io };
        for (&registry.maps) |*map| map.* = .empty;
        return registry;
    }

    pub fn deinit(self: *Registry) void {
        for (&self.maps) |*map| {
            var it = map.keyIterator();
            while (it.next()) |key| self.gpa.free(key.*);
            map.deinit(self.gpa);
        }
        self.* = undefined;
    }

    pub fn addCollector(self: *Registry, ptr: *anyopaque, call: *const fn (*anyopaque, *Registry) void) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.collector_count >= max_collectors) return error.TooManyCollectors;
        self.collectors[self.collector_count] = .{ .ptr = ptr, .call = call };
        self.collector_count += 1;
    }

    pub fn observeHttp(self: *Registry, route: []const u8, method: []const u8, status: u16, duration_ns: u64) void {
        var labels: Labels = .{};
        var status_buf: [8]u8 = undefined;
        const status_text = std.fmt.bufPrint(&status_buf, "{d}", .{status}) catch return;
        if (!labels.add("method", method) or !labels.add("route", route) or !labels.add("status", status_text)) return;
        self.bump(.http_requests, labels.slice());
        var duration_labels: Labels = .{};
        if (!duration_labels.add("route", route)) return;
        self.histogram(.http_duration, duration_labels.slice(), seconds(duration_ns));
    }

    pub fn observeDbQuery(self: *Registry, dialect: []const u8, operation: []const u8, duration_ns: u64, ok: bool) void {
        var labels: Labels = .{};
        if (!labels.add("dialect", dialect) or !labels.add("operation", operation) or !labels.add("result", if (ok) "ok" else "error")) return;
        self.bump(.db_queries, labels.slice());
        var duration_labels: Labels = .{};
        if (!duration_labels.add("dialect", dialect) or !duration_labels.add("operation", operation)) return;
        self.histogram(.db_query_duration, duration_labels.slice(), seconds(duration_ns));
    }

    pub fn setDbPool(self: *Registry, pool: []const u8, open: usize, idle: usize, in_use: usize) void {
        inline for (.{ .{ "open", open }, .{ "idle", idle }, .{ "in_use", in_use } }) |item| {
            var labels: Labels = .{};
            if (!labels.add("pool", pool) or !labels.add("state", item[0])) return;
            self.setScalar(.db_pool_connections, labels.slice(), @intCast(item[1]));
        }
    }

    pub fn observeDbAcquire(self: *Registry, pool: []const u8, duration_ns: u64, ok: bool) void {
        var labels: Labels = .{};
        if (!labels.add("pool", pool)) return;
        self.histogram(.db_pool_acquire_duration, labels.slice(), seconds(duration_ns));
        if (!ok) self.bump(.db_pool_acquire_failures, labels.slice());
    }

    pub fn setQueueDepth(self: *Registry, queue_name: []const u8, pending: usize, failed: usize) void {
        inline for (.{ .{ "pending", pending }, .{ "failed", failed } }) |item| {
            var labels: Labels = .{};
            if (!labels.add("queue", queue_name) or !labels.add("state", item[0])) return;
            self.setScalar(.queue_depth, labels.slice(), @intCast(item[1]));
        }
    }

    pub fn observeJob(self: *Registry, queue_name: []const u8, job_type: []const u8, outcome: []const u8) void {
        var labels: Labels = .{};
        if (!labels.add("queue", queue_name) or !labels.add("job_type", job_type) or !labels.add("outcome", outcome)) return;
        self.bump(.queue_job_outcomes, labels.slice());
    }

    pub fn setSseStreams(self: *Registry, route: []const u8, active: usize) void {
        var labels: Labels = .{};
        if (!labels.add("route", route)) return;
        self.setScalar(.sse_streams, labels.slice(), @intCast(active));
    }

    pub fn setWebsocketConnections(self: *Registry, route: []const u8, active: usize) void {
        var labels: Labels = .{};
        if (!labels.add("route", route)) return;
        self.setScalar(.websocket_connections, labels.slice(), @intCast(active));
    }

    fn getOrCreate(self: *Registry, family: Family, labels: []const u8) ?*Value {
        const map = &self.maps[@backingInt(family)];
        if (map.getPtr(labels)) |value| return value;
        if (self.series >= max_series) return null;
        const key = self.gpa.dupe(u8, labels) catch return null;
        map.put(self.gpa, key, .{}) catch {
            self.gpa.free(key);
            return null;
        };
        self.series += 1;
        return map.getPtr(key);
    }

    fn bump(self: *Registry, family: Family, labels: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const value = self.getOrCreate(family, labels) orelse return;
        value.scalar +|= 1;
    }

    fn setScalar(self: *Registry, family: Family, labels: []const u8, scalar: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const value = self.getOrCreate(family, labels) orelse return;
        value.scalar = scalar;
    }

    fn histogram(self: *Registry, family: Family, labels: []const u8, value_seconds: f64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const value = self.getOrCreate(family, labels) orelse return;
        value.count +|= 1;
        value.sum += value_seconds;
        for (bucket_bounds, 0..) |bound, i| if (value_seconds <= bound) {
            value.buckets[i] +|= 1;
        };
    }

    fn runCollectors(self: *Registry) void {
        var list: [max_collectors]Collector = undefined;
        self.mutex.lockUncancelable(self.io);
        const count = self.collector_count;
        @memcpy(list[0..count], self.collectors[0..count]);
        self.mutex.unlock(self.io);
        for (list[0..count]) |collector| collector.call(collector.ptr, self);
    }

    // shortcut: recording waits while a scrape renders under the lock, snapshot first if scrapes slow requests.
    /// The caller owns the returned slice and frees it with `gpa`. `gpa` must be thread-safe.
    pub fn render(self: *Registry, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        self.runCollectors();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        self.writeAll(&out.writer) catch return error.OutOfMemory;
        return out.toOwnedSlice() catch error.OutOfMemory;
    }

    fn writeAll(self: *Registry, w: *Io.Writer) Io.Writer.Error!void {
        for (family_info, 0..) |info, index| {
            try w.print("# HELP {s} {s}\n# TYPE {s} {s}\n", .{ info.name, info.help, info.name, @tagName(info.kind) });
            var it = self.maps[index].iterator();
            while (it.next()) |entry| {
                const labels = entry.key_ptr.*;
                const value = entry.value_ptr.*;
                switch (info.kind) {
                    .counter, .gauge => try writeSample(w, info.name, labels, value.scalar),
                    .histogram => {
                        var le_buf: [32]u8 = undefined;
                        for (bucket_bounds, 0..) |bound, i| {
                            const le = std.fmt.bufPrint(&le_buf, "{d}", .{bound}) catch unreachable;
                            try writeBucket(w, info.name, labels, le, value.buckets[i]);
                        }
                        try writeBucket(w, info.name, labels, "+Inf", value.count);
                        try writeFloat(w, info.name, "sum", labels, value.sum);
                        try writeFloat(w, info.name, "count", labels, @floatFromInt(value.count));
                    },
                }
            }
        }
    }
};

fn seconds(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / 1_000_000_000.0;
}

fn writeSample(w: *Io.Writer, name: []const u8, labels: []const u8, value: u64) !void {
    if (labels.len == 0) {
        try w.print("{s} {d}\n", .{ name, value });
    } else {
        try w.print("{s}{{{s}}} {d}\n", .{ name, labels, value });
    }
}

fn writeFloat(w: *Io.Writer, name: []const u8, suffix: []const u8, labels: []const u8, value: f64) !void {
    if (labels.len == 0) {
        try w.print("{s}_{s} {d}\n", .{ name, suffix, value });
    } else {
        try w.print("{s}_{s}{{{s}}} {d}\n", .{ name, suffix, labels, value });
    }
}

fn writeBucket(w: *Io.Writer, name: []const u8, labels: []const u8, le: []const u8, count: u64) !void {
    try w.print("{s}_bucket{{", .{name});
    if (labels.len != 0) try w.print("{s},", .{labels});
    try w.print("le=\"{s}\"}} {d}\n", .{ le, count });
}
