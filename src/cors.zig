//! Cross-origin access for browsers. The transport applies it before routing, so error replies carry
//! it and preflights need no route.
const std = @import("std");
const http = std.http;
const Response = @import("http.zig").Response;

pub const Options = struct {
    /// Exact origins such as `https://app.example.org`, or `*` alone for a public API without
    /// credentials. Borrowed until the application is deinitialized.
    origins: []const []const u8,
    /// Let these origins send cookies.
    credentials: bool = false,

    pub fn validate(o: Options) error{InvalidOrigin}!void {
        if (o.origins.len == 0) return error.InvalidOrigin;
        if (o.any()) return if (o.credentials) error.InvalidOrigin;
        for (o.origins) |origin| {
            const at = std.mem.find(u8, origin, "://") orelse return error.InvalidOrigin;
            if (at == 0 or at + 3 == origin.len) return error.InvalidOrigin;
            // Browsers send neither a path nor a trailing slash, so such an entry would never match.
            for (origin[at + 3 ..]) |c| if (c <= 32 or c >= 127 or std.mem.findScalar(u8, "/\\?#@*,", c) != null) return error.InvalidOrigin;
        }
    }

    fn any(o: Options) bool {
        return o.origins.len == 1 and std.mem.eql(u8, o.origins[0], "*");
    }

    /// Returns true once it answered a preflight. That grants whatever the browser asks for: the
    /// route table still decides, and its refusal then reaches the page instead of a CORS failure.
    pub fn apply(o: Options, res: *Response, head: []const u8, preflight: bool) !bool { // internal
        var origin: ?[]const u8 = null;
        var method: ?[]const u8 = null;
        var names: ?[]const u8 = null;
        var it = http.HeaderIterator.init(head);
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "origin")) origin = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "access-control-request-method")) method = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "access-control-request-headers")) names = h.value;
        }
        if (o.any()) {
            try res.set("access-control-allow-origin", "*");
        } else {
            try res.set("vary", "origin");
            const from = origin orelse return false;
            for (o.origins) |item| {
                if (std.ascii.eqlIgnoreCase(item, from)) break;
            } else return false;
            try res.set("access-control-allow-origin", from);
            if (o.credentials) try res.set("access-control-allow-credentials", "true");
        }
        if (!preflight or origin == null) return false;
        res.set("access-control-allow-methods", method orelse return false) catch return false;
        if (names) |value| res.set("access-control-allow-headers", value) catch return false;
        try res.set("access-control-max-age", "600");
        try res.send(.no_content, "");
        return true;
    }
};
