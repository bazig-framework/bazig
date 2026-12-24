const std = @import("std");
const Context = @import("context.zig");
const Method = std.http.Method;
const mem = std.mem;
const Limits = @import("multipart.zig").Limits;

pub const Handler = *const fn (*Context) anyerror!void;
pub const Methods = std.enums.EnumSet(Method);
pub const Lookup = union(enum) { missing, method_not_allowed: Methods, found: Match };

pub const Match = struct {
    pattern: []const u8,
    path: []const u8,
    handler: Handler,
    upload: ?Limits = null,
    stream: ?*@import("sse.zig").Route = null,
    name: ?[]const u8 = null,

    /// Raw, undecoded segment borrowed from the request path.
    pub fn param(m: Match, name: []const u8) ?[]const u8 {
        var pattern = mem.splitScalar(u8, m.pattern, '/');
        var path = mem.splitScalar(u8, m.path, '/');
        while (pattern.next()) |segment| {
            const value = path.next() orelse return null;
            if (capture(segment) and mem.eql(u8, name, segment[1..])) return value;
        }
        return null;
    }
};

fn capture(segment: []const u8) bool {
    return segment.len != 0 and segment[0] == ':';
}

fn validate(pattern: []const u8) !void {
    if (!mem.startsWith(u8, pattern, "/") or mem.findAny(u8, pattern, "?# \r\n\t") != null)
        return error.InvalidPattern;
    var parts = mem.splitScalar(u8, pattern, '/');
    while (parts.next()) |part| {
        if (!capture(part)) continue;
        if (part.len == 1) return error.InvalidPattern;
        for (part[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidPattern;
        var rest = parts;
        while (rest.next()) |later| if (mem.eql(u8, later, part)) return error.InvalidPattern;
    }
}

fn order(a: []const u8, b: []const u8) std.math.Order {
    var left = mem.splitScalar(u8, a, '/');
    var right = mem.splitScalar(u8, b, '/');
    while (left.next()) |l| {
        const r = right.next() orelse return .gt;
        if (capture(l)) {
            if (!capture(r)) return .gt;
        } else {
            if (capture(r)) return .lt;
            const cmp = mem.order(u8, l, r);
            if (cmp != .eq) return cmp;
        }
    }
    return if (right.next() == null) .eq else .lt;
}

fn countSegments(path: []const u8) u16 {
    var n: u16 = 0;
    for (path) |c| if (c == '/') {
        n +|= 1;
    };
    return n;
}

fn staticOrder(a: []const u8, b: []const u8) std.math.Order {
    if (a.len != b.len) return if (a.len < b.len) .lt else .gt;
    return mem.order(u8, a, b);
}

pub const Route = struct {
    name: ?[]const u8,
    method: Method,
    pattern: []const u8,
    handler: Handler,
    dynamic: bool,
    segments: u16 = 0,
    /// The application owns `temp_dir`.
    upload: ?Limits = null,
    /// The application owns it.
    stream: ?*@import("sse.zig").Route = null,

    pub fn before(_: void, a: Route, b: Route) bool {
        if (a.dynamic != b.dynamic) return !a.dynamic;
        if (!a.dynamic) return staticOrder(a.pattern, b.pattern) == .lt;
        return order(a.pattern, b.pattern) == .lt;
    }

    fn matches(route: Route, path: []const u8) bool {
        if (!route.dynamic) return mem.eql(u8, route.pattern, path);
        var parts = mem.splitScalar(u8, route.pattern, '/');
        var values = mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            const value = values.next() orelse return false;
            if (capture(part)) {
                if (value.len == 0) return false;
            } else if (!mem.eql(u8, part, value)) return false;
        }
        return values.next() == null;
    }
};

pub fn register(routes: *std.ArrayList(Route), gpa: mem.Allocator, method: Method, pattern: []const u8, name: ?[]const u8, handler: Handler, upload: ?Limits) !void {
    try validate(pattern);
    if (name) |n| {
        if (n.len == 0 or mem.findAny(u8, n, " \t\r\n") != null) return error.InvalidName;
        for (routes.items) |r| if (r.name) |previous| {
            if (mem.eql(u8, previous, n)) return error.DuplicateName;
        };
    }
    for (routes.items) |existing| {
        if (existing.method == method and order(existing.pattern, pattern) == .eq) return error.RouteConflict;
    }
    const owned = try gpa.dupe(u8, pattern);
    errdefer gpa.free(owned);
    const label = if (name) |n| try gpa.dupe(u8, n) else null;
    errdefer if (label) |n| gpa.free(n);
    try routes.append(gpa, .{ .name = label, .method = method, .pattern = owned, .handler = handler, .dynamic = mem.findScalar(u8, pattern, ':') != null, .segments = countSegments(pattern), .upload = upload });
}

pub fn lookupIndexed(routes: []const Route, static_end: usize, method: Method, path: []const u8) Lookup { // internal
    var allowed: Methods = .{};
    var fallback: ?Match = null;
    const statics = routes[0..static_end];
    if (statics.len > 0) {
        var lo: usize = 0;
        var hi: usize = statics.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (staticOrder(statics[mid].pattern, path) == .lt) lo = mid + 1 else hi = mid;
        }
        var i = lo;
        while (i < statics.len and mem.eql(u8, statics[i].pattern, path)) : (i += 1) {
            const route = statics[i];
            const m: Match = .{ .path = path, .pattern = route.pattern, .handler = route.handler, .upload = route.upload, .stream = route.stream, .name = route.name };
            if (route.method == method) return .{ .found = m };
            allowed.insert(route.method);
            if (route.method == .GET) {
                allowed.insert(.HEAD);
                if (method == .HEAD and fallback == null) fallback = m;
            }
        }
    }
    const dynamics = routes[static_end..];
    if (dynamics.len > 0) {
        const segs = if (dynamics.len > 1) countSegments(path) else 0;
        for (dynamics) |route| {
            if ((dynamics.len > 1 and route.segments != segs) or !route.matches(path)) continue;
            const m: Match = .{ .path = path, .pattern = route.pattern, .handler = route.handler, .upload = route.upload, .stream = route.stream, .name = route.name };
            if (route.method == method) return .{ .found = m };
            allowed.insert(route.method);
            if (route.method == .GET) {
                allowed.insert(.HEAD);
                if (method == .HEAD and fallback == null) fallback = m;
            }
        }
    }
    if (fallback) |m| return .{ .found = m };
    var it = allowed.iterator();
    return if (it.next() == null) .missing else .{ .method_not_allowed = allowed };
}

pub fn lookup(routes: []const Route, method: Method, path: []const u8) Lookup {
    var allowed: Methods = .{};
    var fallback: ?Match = null;
    for (routes) |route| {
        if (!route.matches(path)) continue;
        const m: Match = .{ .path = path, .pattern = route.pattern, .handler = route.handler, .upload = route.upload, .stream = route.stream, .name = route.name };
        if (route.method == method) return .{ .found = m };
        allowed.insert(route.method);
        if (route.method == .GET) {
            allowed.insert(.HEAD);
            if (method == .HEAD and fallback == null) fallback = m;
        }
    }
    if (fallback) |m| return .{ .found = m };
    var it = allowed.iterator();
    return if (it.next() == null) .missing else .{ .method_not_allowed = allowed };
}

pub const Param = struct { name: []const u8, value: []const u8 };

pub fn writePath(out: *std.Io.Writer, pattern: []const u8, params: []const Param) !void {
    var parts = mem.splitScalar(u8, pattern[1..], '/');
    var used: usize = 0;
    while (parts.next()) |part| {
        try out.writeByte('/');
        if (!capture(part)) {
            try out.writeAll(part);
            continue;
        }
        for (params) |param| {
            if (!mem.eql(u8, param.name, part[1..])) continue;
            if (param.value.len == 0 or mem.eql(u8, param.value, ".") or mem.eql(u8, param.value, "..")) return error.InvalidParameter;
            for (param.value) |c| {
                if (std.ascii.isAlphanumeric(c) or mem.findScalar(u8, "-._~", c) != null) {
                    try out.writeByte(c);
                } else {
                    const hex = "0123456789ABCDEF";
                    try out.writeAll(&.{ '%', hex[c >> 4], hex[c & 15] });
                }
            }
            used += 1;
            break;
        } else return error.MissingParameter;
    }
    if (used != params.len) return error.ExtraParameter;
}
