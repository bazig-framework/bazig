const std = @import("std");
const builtin = @import("builtin");
const Config = @This();

const is_linux = builtin.os.tag == .linux;

address: std.Io.net.IpAddress = .{ .ip4 = .loopback(8000) },
workers: u16 = 8,
/// Linux only. Defaults to 4096 on Linux and 0 elsewhere; zero keeps one connection per worker,
/// otherwise must be in `workers .. 1 << 20`.
epoll_connections: u32 = if (is_linux) 4096 else 0,
/// Linux enables `SO_REUSEADDR` for immediate restarts. Other targets default to exclusive binding.
reuse_address: bool = is_linux,
/// Share a listener port with other servers. On POSIX outside Linux, Zig sets both reuse flags together where supported.
reuse_port: bool = false,
header_bytes: usize = 8192,
body_bytes: usize = 64 * 1024,
scratch_bytes: usize = 32 * 1024,
header_ms: u32 = 10_000,
request_ms: u32 = 30_000,
drain_ms: u32 = 5000,
/// Open event streams and WebSockets together, across every route.
streams: u16 = 256,
heartbeat_ms: u32 = 15_000,
diagnostics: bool = false,
development: bool = false,
metrics_addr: ?std.Io.net.IpAddress = null,
/// Borrowed: it must outlive the server. When `metrics_addr` is set and this is null, the server
/// owns a registry for HTTP and SSE metrics.
metrics: ?*@import("metrics.zig").Registry = null,
access_log: ?*const fn (RequestLog) void = null,
/// Trust an inbound `X-Correlation-ID`. Enable only behind a proxy that sets or strips it, so
/// clients cannot tie their requests to others.
adopt_correlation: bool = false,
trusted_proxies: TrustedProxies = .{},
/// Linux with `-Dtls=openssl` only. Null serves plaintext HTTP.
tls: ?Tls = null,

/// PEM certificate chain and private key paths for direct HTTPS. `Server.start` copies both
/// paths and rejects missing build support (`error.TlsUnavailable`), empty/NUL paths
/// (`error.InvalidTlsConfig`), unreadable PEMs (`error.TlsCertLoadFailed`/`error.TlsKeyLoadFailed`)
/// or mismatched keys (`error.TlsKeyMismatch`).
pub const Tls = struct {
    cert_file: []const u8 = "",
    key_file: []const u8 = "",
};

pub const TrustedProxies = @import("proxies.zig").TrustedProxies;

pub const RequestLog = struct {
    request_id: u64,
    correlation_id: []const u8,
    method: []const u8,
    route: []const u8,
    status: u16,
    duration_us: u64,
    /// Name of the error the handler returned, if any.
    @"error": ?[]const u8 = null,

    pub fn stderr(record: RequestLog) void {
        var buffer: [2048]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        std.json.Stringify.value(record, .{ .emit_null_optional_fields = false }, &out) catch return;
        std.debug.print("{s}\n", .{out.buffered()});
    }
};

pub fn load(init: std.process.Init) !Config {
    var env = try loadEnv(init);
    defer env.deinit();
    return fromEnv(&env);
}

/// The caller owns the map and calls `deinit`.
pub fn loadEnv(init: std.process.Init) !std.process.Environ.Map {
    const bytes = std.Io.Dir.cwd().readFileAlloc(init.io, ".env", init.gpa, .limited(65536)) catch |err| switch (err) {
        error.FileNotFound => return init.environ_map.clone(init.gpa),
        else => return err,
    };
    defer init.gpa.free(bytes);
    return mergeDotEnv(init.gpa, init.environ_map, bytes);
}

pub fn fromDotEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, bytes: []const u8) !Config {
    var values = try mergeDotEnv(gpa, env, bytes);
    defer values.deinit();
    return fromEnv(&values);
}

/// Neither input is retained. The caller owns the result and calls `deinit`.
pub fn mergeDotEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, bytes: []const u8) !std.process.Environ.Map {
    var values = std.process.Environ.Map.init(gpa);
    errdefer values.deinit();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const split = std.mem.findScalar(u8, line, '=') orelse return error.InvalidEnvLine;
        const key = std.mem.trim(u8, line[0..split], " \t");
        if (key.len == 0 or std.ascii.isDigit(key[0])) return error.InvalidEnvLine;
        for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidEnvLine;
        var value = std.mem.trim(u8, line[split + 1 ..], " \t");
        if (value.len != 0 and (value[0] == '\'' or value[0] == '"')) {
            if (value.len < 2 or value[value.len - 1] != value[0]) return error.InvalidEnvLine;
            value = value[1 .. value.len - 1];
        }
        try values.put(key, value);
    }
    try values.putAll(env);
    return values;
}

/// No environment slices are retained.
pub fn fromEnv(env: *const std.process.Environ.Map) !Config {
    var cfg: Config = .{};
    if (env.get("APP_PORT")) |v| cfg.address.setPort(std.fmt.parseInt(u16, v, 10) catch return error.InvalidPort);
    if (env.get("APP_HOST")) |v| cfg.address = std.Io.net.IpAddress.parse(v, cfg.address.getPort()) catch return error.InvalidHost;
    if (env.get("BAZIG_WORKERS")) |v| cfg.workers = std.fmt.parseInt(u16, v, 10) catch return error.InvalidWorkerCount;
    if (env.get("BAZIG_EPOLL_CONNECTIONS")) |v| cfg.epoll_connections = std.fmt.parseInt(u32, v, 10) catch return error.InvalidConnectionLimit;
    if (env.get("BAZIG_STREAMS")) |v| cfg.streams = std.fmt.parseInt(u16, v, 10) catch return error.InvalidStreamCount;
    if (env.get("BAZIG_HEADER_MS")) |v| cfg.header_ms = std.fmt.parseInt(u32, v, 10) catch return error.InvalidTimeout;
    if (env.get("BAZIG_REQUEST_MS")) |v| cfg.request_ms = std.fmt.parseInt(u32, v, 10) catch return error.InvalidTimeout;
    if (env.get("BAZIG_TRUSTED_PROXIES")) |v| cfg.trusted_proxies = try .parse(v);
    const debug = env.get("APP_DEBUG") orelse "false";
    if (!std.mem.eql(u8, debug, "true") and !std.mem.eql(u8, debug, "false")) return error.InvalidDebug;
    cfg.development = std.mem.eql(u8, env.get("APP_ENV") orelse "production", "development");
    cfg.diagnostics = cfg.development and std.mem.eql(u8, debug, "true");
    if (env.get("BAZIG_METRICS_ADDR")) |raw| {
        const value = std.mem.trim(u8, raw, " \t");
        if (value.len == 0 or std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "false") or std.mem.eql(u8, value, "off")) {
            cfg.metrics_addr = null;
        } else if (std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "on")) {
            cfg.metrics_addr = .{ .ip4 = .loopback(9090) };
        } else {
            const has_port = if (value[0] == '[') !std.mem.endsWith(u8, value, "]") else std.mem.findScalar(u8, value, ':') != null;
            if (!has_port) return error.InvalidMetricsAddr;
            cfg.metrics_addr = std.Io.net.IpAddress.parseLiteral(value) catch return error.InvalidMetricsAddr;
        }
    }
    try cfg.validate();
    return cfg;
}

pub fn validate(cfg: Config) !void {
    if (cfg.workers == 0 or cfg.workers > 1024) return error.InvalidWorkerCount;
    if (!is_linux) {
        const paired = builtin.os.tag != .windows and builtin.os.tag != .wasi and @hasDecl(std.posix.SO, "REUSEPORT");
        if (cfg.reuse_port != (paired and cfg.reuse_address)) return error.OptionUnsupported;
    }
    if (cfg.epoll_connections != 0) {
        if (@import("builtin").os.tag != .linux) return error.EpollUnavailable;
        if (cfg.epoll_connections < cfg.workers or cfg.epoll_connections > 1 << 20) return error.InvalidConnectionLimit;
    }
    if (cfg.header_bytes < 256 or cfg.header_bytes > 1024 * 1024) return error.InvalidHeaderLimit;
    if (cfg.body_bytes > 64 * 1024 * 1024) return error.InvalidBodyLimit;
    if (cfg.scratch_bytes > 64 * 1024 * 1024) return error.InvalidScratchLimit;
    if (cfg.header_ms == 0 or cfg.request_ms == 0 or cfg.drain_ms == 0 or cfg.heartbeat_ms == 0) return error.InvalidTimeout;
    if (cfg.streams == 0) return error.InvalidStreamCount;
    if (cfg.tls) |tls| {
        if (!@import("build_options").tls_openssl) return error.TlsUnavailable;
        if (tls.cert_file.len == 0 or tls.key_file.len == 0 or
            std.mem.findScalar(u8, tls.cert_file, 0) != null or
            std.mem.findScalar(u8, tls.key_file, 0) != null) return error.InvalidTlsConfig;
    }
    // Windows SO_REUSEADDR lets both listeners bind one port and split traffic between them.
    if (cfg.metrics_addr) |metrics| if (metrics.getPort() != 0 and metrics.getPort() == cfg.address.getPort()) return error.InvalidMetricsAddr;
}
