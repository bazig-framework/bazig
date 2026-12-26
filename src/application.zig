//! Owns startup configuration and routing state. Deinitialize after stopping the server.
const std = @import("std");
const Config = @import("config.zig");
const Application = @This();
const routing = @import("routing.zig");
const contract = @import("contract.zig");
const Context = @import("context.zig");
pub const Cors = @import("cors.zig").Options;

gpa: std.mem.Allocator,
config: Config,
routes: std.ArrayList(routing.Route) = .empty,
middleware: std.ArrayList(routing.Handler) = .empty,
service: ?Service = null,
describe: ?contract.Describe = null,
error_handler: ?routing.Handler = null,
cross_origin: ?Cors = null,
static_end: usize = 0,
frozen: bool = false,

/// A borrowed, type-tagged pointer to the caller's services.
pub const Service = struct {
    ptr: *anyopaque,
    id: *const anyopaque,
};

/// A unique address per type, so differently named types with equal names never match.
pub fn typeId(comptime T: type) *const anyopaque {
    const Marker = struct {
        const Type = T;
        var byte: u8 = 0;
    };
    return &Marker.byte;
}

/// Requests use it concurrently, so it must be thread-safe.
pub fn provide(app: *Application, ptr: anytype) !void {
    const info = @typeInfo(@TypeOf(ptr));
    if (info != .pointer or info.pointer.size != .one or info.pointer.attrs.@"const")
        @compileError("provide expects a mutable single-item pointer, found " ++ @typeName(@TypeOf(ptr)));
    if (app.frozen) return error.Frozen;
    if (app.service != null) return error.ServiceAlreadyProvided;
    app.service = .{ .ptr = ptr, .id = typeId(info.pointer.child) };
}

pub fn init(gpa: std.mem.Allocator, config: Config) !Application {
    try config.validate();
    return .{ .gpa = gpa, .config = config };
}

pub fn deinit(app: *Application) void {
    for (app.routes.items) |r| {
        app.gpa.free(r.pattern);
        if (r.name) |name| app.gpa.free(name);
        if (r.upload) |limits| app.gpa.free(limits.temp_dir);
        if (r.stream) |limit| app.gpa.destroy(limit);
    }
    app.routes.deinit(app.gpa);
    app.middleware.deinit(app.gpa);
    app.* = undefined;
}

pub fn use(app: *Application, handler: routing.Handler) !void {
    if (app.frozen) return error.Frozen;
    try app.middleware.append(app.gpa, handler);
}

pub fn get(app: *Application, pattern: []const u8, handler: routing.Handler) !void {
    try app.route(.GET, pattern, handler);
}

pub fn route(app: *Application, method: std.http.Method, pattern: []const u8, handler: routing.Handler) !void {
    if (app.frozen) return error.Frozen;
    try routing.register(&app.routes, app.gpa, method, pattern, null, handler, null);
}

/// Finish registration before using this application across threads.
pub fn finalize(app: *Application) void {
    if (app.frozen) return;
    std.mem.sort(routing.Route, app.routes.items, {}, routing.Route.before);
    var n: usize = 0;
    while (n < app.routes.items.len and !app.routes.items[n].dynamic) : (n += 1) {}
    app.static_end = n;
    app.frozen = true;
}

/// The result borrows the application and path.
pub fn lookup(app: *const Application, method: std.http.Method, path: []const u8) !routing.Lookup {
    if (!app.frozen) return error.NotFinalized;
    return routing.lookupIndexed(app.routes.items, app.static_end, method, path);
}

pub fn named(app: *Application, method: std.http.Method, pattern: []const u8, name: []const u8, handler: routing.Handler) !void {
    if (app.frozen) return error.Frozen;
    try routing.register(&app.routes, app.gpa, method, pattern, name, handler, null);
}

/// The worker's body buffer serves as the stream buffer, so `body_bytes` must be at least 4 KiB.
/// The application copies `limits.temp_dir`.
pub fn upload(app: *Application, method: std.http.Method, pattern: []const u8, name: []const u8, limits: @import("multipart.zig").Limits, handler: routing.Handler) !void {
    if (app.frozen) return error.Frozen;
    if (app.config.body_bytes < 4096) return error.BodyBufferTooSmall;
    if (limits.max_bytes == 0 or limits.temp_dir.len == 0 or limits.max_files == 0) return error.InvalidUpload;
    const dir = try app.gpa.dupe(u8, limits.temp_dir);
    errdefer app.gpa.free(dir);
    try routing.register(&app.routes, app.gpa, method, pattern, name, handler, .{ .max_bytes = limits.max_bytes, .temp_dir = dir, .max_files = limits.max_files });
}

pub fn sse(app: *Application, pattern: []const u8, name: []const u8, limits: @import("sse.zig").Limits, handler: routing.Handler) !void {
    if (app.frozen) return error.Frozen;
    if (limits.max_streams == 0) return error.InvalidStreamLimit;
    try app.addStream(pattern, name, .{ .max_streams = limits.max_streams }, handler);
}

/// Register a GET route whose handler calls `ctx.websocket`.
pub fn websocket(app: *Application, pattern: []const u8, name: []const u8, limits: @import("websocket.zig").Limits, handler: routing.Handler) !void {
    if (app.frozen) return error.Frozen;
    if (limits.max_sockets == 0 or limits.max_message == 0 or limits.max_message > 64 * 1024 * 1024) return error.InvalidStreamLimit;
    try app.addStream(pattern, name, .{ .max_streams = limits.max_sockets, .socket = limits }, handler);
}

fn addStream(app: *Application, pattern: []const u8, name: []const u8, value: @import("sse.zig").Route, handler: routing.Handler) !void {
    const limit = try app.gpa.create(@import("sse.zig").Route);
    errdefer app.gpa.destroy(limit);
    limit.* = value;
    try routing.register(&app.routes, app.gpa, .GET, pattern, name, handler, null);
    const added = &app.routes.items[app.routes.items.len - 1];
    added.stream = limit;
    limit.label = added.name orelse added.pattern;
}

pub fn operation(app: *Application, comptime C: type, comptime handler: fn (*Context, C.Input) anyerror!C.Response) !void {
    if (C.definition.body == .multipart) @compileError(C.definition.id ++ ": register multipart contracts with app.uploadOperation");
    if (app.frozen) return error.Frozen;
    try routing.register(&app.routes, app.gpa, C.definition.method, C.definition.path, C.definition.id, contract.endpoint(C, handler), null);
}

pub fn uploadOperation(app: *Application, comptime C: type, limits: @import("multipart.zig").Limits, comptime handler: fn (*Context, C.Input) anyerror!C.Response) !void {
    if (C.definition.body != .multipart) @compileError(C.definition.id ++ ": uploadOperation needs a multipart body");
    try app.upload(C.definition.method, C.definition.path, C.definition.id, limits, contract.endpoint(C, handler));
}

pub fn describeProblems(app: *Application, hook: contract.Describe) !void {
    if (app.frozen) return error.Frozen;
    app.describe = hook;
}

/// Reply to requests that no handler answers: 404 without a route, 405 for another method, 500 for a
/// failed handler and 503 for exhausted scratch storage. `ctx.status` holds the status and
/// `ctx.route.pattern` is `-` without a route. Middleware does not run. When `handler` fails or
/// sends nothing, Bazig sends its plain text. `Config.diagnostics` keeps its own page for a 500.
pub fn onError(app: *Application, handler: routing.Handler) !void {
    if (app.frozen) return error.Frozen;
    app.error_handler = handler;
}

/// Let pages from other origins call every route, and answer their preflight requests.
pub fn cors(app: *Application, options: Cors) !void {
    if (app.frozen) return error.Frozen;
    try options.validate();
    app.cross_origin = options;
}

pub const Group = struct {
    app: *Application,
    prefix: []const u8,

    pub fn named(g: Group, method: std.http.Method, pattern: []const u8, name: []const u8, handler: routing.Handler) !void {
        if (g.app.frozen) return error.Frozen;
        if (!std.mem.startsWith(u8, pattern, "/")) return error.InvalidPattern;
        const full = try std.mem.concat(g.app.gpa, u8, &.{ g.prefix, pattern });
        defer g.app.gpa.free(full);
        try g.app.named(method, full, name, handler);
    }
};

/// The group borrows its prefix during registration. Each registered route owns a copy.
pub fn group(app: *Application, prefix: []const u8) !Group {
    if (app.frozen) return error.Frozen;
    if (!std.mem.startsWith(u8, prefix, "/") or std.mem.endsWith(u8, prefix, "/")) return error.InvalidPrefix;
    return .{ .app = app, .prefix = prefix };
}

/// Discard partial output on error.
pub fn url(app: *const Application, out: *std.Io.Writer, name: []const u8, params: []const routing.Param) !void {
    if (!app.frozen) return error.NotFinalized;
    for (app.routes.items) |r| {
        const label = r.name orelse continue;
        if (std.mem.eql(u8, name, label)) return routing.writePath(out, r.pattern, params);
    }
    return error.UnknownRoute;
}

pub fn writeRoutes(app: *const Application, out: *std.Io.Writer) !void {
    if (!app.frozen) return error.NotFinalized;
    for (app.routes.items) |r| try out.print("{s}\t{s}\t{s}{s}\n", .{ @tagName(r.method), r.pattern, r.name orelse "-", if (r.stream) |s| if (s.socket != null) "\twebsocket" else "\tsse" else "" });
}
