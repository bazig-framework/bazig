const std = @import("std");
const Application = @import("application.zig");
const Workspace = @import("workspace.zig");
const forms = @import("forms.zig");
const http = @import("http.zig");

pub const sweep = @import("sweep.zig").sweep;
pub const SweepOptions = @import("sweep.zig").SweepOptions;
pub const Fault = @import("sweep.zig").Fault;
pub const Faults = @import("sweep.zig").Faults;

pub const UploadFile = struct {
    field: []const u8,
    filename: []const u8,
    content_type: []const u8 = "application/octet-stream",
    data: []const u8,
};

const multipart_boundary = "BazigTestBoundary7MA4YWxkTrZu0gW";

fn encodeMultipart(gpa: std.mem.Allocator, fields: []const forms.Field, files: []const UploadFile) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    for (fields) |f| {
        try w.print("--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n", .{ multipart_boundary, f.key, f.value });
    }
    for (files) |file| {
        try w.print("--{s}\r\nContent-Disposition: form-data; name=\"{s}\"; filename=\"{s}\"\r\nContent-Type: {s}\r\n\r\n", .{
            multipart_boundary, file.field, file.filename, file.content_type,
        });
        try w.writeAll(file.data);
        try w.writeAll("\r\n");
    }
    try w.print("--{s}--\r\n", .{multipart_boundary});
    return out.toOwnedSlice();
}

pub const Client = struct {
    app: *const Application,
    gpa: std.mem.Allocator,
    io: std.Io,
    peer: ?std.Io.net.IpAddress = .{ .ip4 = .loopback(0) },

    pub fn init(app: *const Application, gpa: std.mem.Allocator, io: std.Io) Client {
        return .{ .app = app, .gpa = gpa, .io = io };
    }

    pub fn get(client: Client, path: []const u8) !Response {
        return client.request(.GET, path, "", &.{});
    }

    pub fn postForm(client: Client, path: []const u8, body: []const u8) !Response {
        return client.request(.POST, path, body, &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }});
    }

    pub fn postJson(client: Client, path: []const u8, body: []const u8) !Response {
        return client.request(.POST, path, body, &.{.{ .name = "Content-Type", .value = "application/json" }});
    }

    pub fn upload(client: Client, path: []const u8, fields: []const forms.Field, files: []const UploadFile) !Response {
        const body = try encodeMultipart(client.gpa, fields, files);
        defer client.gpa.free(body);
        return client.request(.POST, path, body, &.{.{ .name = "Content-Type", .value = "multipart/form-data; boundary=" ++ multipart_boundary }});
    }

    pub fn request(client: Client, method: std.http.Method, path: []const u8, payload: []const u8, headers: []const std.http.Header) !Response {
        var data: std.Io.Writer.Allocating = .init(client.gpa);
        defer data.deinit();
        const w = &data.writer;
        try w.print("{s} {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: {d}\r\n", .{ @tagName(method), path, payload.len });
        for (headers) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
        try w.writeAll("\r\n");
        try w.writeAll(payload);
        return client.raw(method, w.buffered());
    }

    pub fn raw(client: Client, method: std.http.Method, bytes: []const u8) !Response {
        var input: std.Io.Reader = .fixed(bytes);
        var output: std.Io.Writer.Allocating = .init(client.gpa);
        defer output.deinit();
        var space = try Workspace.init(client.gpa, client.app.config);
        defer space.deinit();
        try http.serveFrom(client.app, &space, client.io, &input, &output.writer, client.peer);
        var arena = std.heap.ArenaAllocator.init(client.gpa);
        errdefer arena.deinit();
        var source: std.Io.Reader = .fixed(output.writer.buffered());
        var reader: std.http.Reader = .{ .in = &source, .interface = undefined, .state = .ready, .max_head_len = source.buffer.len, .side = .response };
        const head = try arena.allocator().dupe(u8, try reader.receiveHead());
        const parsed = try std.http.Client.Response.Head.parse(head);
        const body = if (method == .HEAD or parsed.status == .not_modified) "" else try reader.bodyReader(&.{}, parsed.transfer_encoding, parsed.content_length).allocRemaining(arena.allocator(), .unlimited);
        return .{ .arena = arena, .status = parsed.status, .head = head, .body = body };
    }
};

pub const Browser = struct {
    client: Client,
    /// The Cookie header value with every cookie set so far, owned by the client's allocator.
    cookie: ?[]u8 = null,

    pub fn init(app: *const Application, gpa: std.mem.Allocator, io: std.Io) Browser {
        return .{ .client = .init(app, gpa, io) };
    }

    pub fn deinit(browser: *Browser) void {
        if (browser.cookie) |value| browser.client.gpa.free(value);
        browser.* = undefined;
    }

    pub fn get(browser: *Browser, path: []const u8) !Response {
        return browser.request(.GET, path, "", &.{});
    }

    pub fn postForm(browser: *Browser, path: []const u8, body: []const u8) !Response {
        return browser.request(.POST, path, body, &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }});
    }

    pub fn upload(browser: *Browser, path: []const u8, fields: []const forms.Field, files: []const UploadFile) !Response {
        const body = try encodeMultipart(browser.client.gpa, fields, files);
        defer browser.client.gpa.free(body);
        return browser.request(.POST, path, body, &.{.{ .name = "Content-Type", .value = "multipart/form-data; boundary=" ++ multipart_boundary }});
    }

    pub fn request(browser: *Browser, method: std.http.Method, path: []const u8, payload: []const u8, headers: []const std.http.Header) !Response {
        var list: [16]std.http.Header = undefined;
        if (headers.len >= list.len) return error.TooManyHeaders;
        @memcpy(list[0..headers.len], headers);
        var n = headers.len;
        if (browser.cookie) |value| {
            list[n] = .{ .name = "Cookie", .value = value };
            n += 1;
        }
        var res = try browser.client.request(method, path, payload, list[0..n]);
        errdefer res.deinit();
        try browser.remember(&res);
        return res;
    }

    fn remember(browser: *Browser, res: *const Response) !void {
        var iter = std.http.HeaderIterator.init(res.head);
        while (iter.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "set-cookie")) try browser.store(h.value);
    }

    fn store(browser: *Browser, value: []const u8) !void {
        const pair = value[0 .. std.mem.findScalar(u8, value, ';') orelse value.len];
        const split = std.mem.findScalar(u8, pair, '=') orelse return error.InvalidCookie;
        const gpa = browser.client.gpa;
        const cleared = split + 1 == pair.len or std.ascii.findIgnoreCase(value, "max-age=0") != null;
        var jar: std.ArrayList(u8) = .empty;
        errdefer jar.deinit(gpa);
        var kept = std.mem.splitSequence(u8, browser.cookie orelse "", "; ");
        while (kept.next()) |old| {
            if (old.len == 0 or std.mem.startsWith(u8, old, pair[0 .. split + 1])) continue;
            if (jar.items.len > 0) try jar.appendSlice(gpa, "; ");
            try jar.appendSlice(gpa, old);
        }
        if (!cleared) {
            if (jar.items.len > 0) try jar.appendSlice(gpa, "; ");
            try jar.appendSlice(gpa, pair);
        }
        const next: ?[]u8 = if (jar.items.len == 0) null else try jar.toOwnedSlice(gpa);
        if (browser.cookie) |old| gpa.free(old);
        browser.cookie = next;
    }
};

/// Owns all response bytes until deinit.
pub const Response = struct {
    arena: std.heap.ArenaAllocator,
    status: std.http.Status,
    head: []const u8,
    body: []const u8,

    pub fn deinit(res: *Response) void {
        res.arena.deinit();
        res.* = undefined;
    }

    pub fn header(res: *const Response, name: []const u8) ?[]const u8 {
        var iter = std.http.HeaderIterator.init(res.head);
        while (iter.next()) |h| if (std.ascii.eqlIgnoreCase(name, h.name)) return h.value;
        return null;
    }

    pub fn expectStatus(res: *const Response, status: std.http.Status) !void {
        try std.testing.expectEqual(status, res.status);
    }

    pub fn expectBody(res: *const Response, body: []const u8) !void {
        try std.testing.expectEqualStrings(body, res.body);
    }
};
