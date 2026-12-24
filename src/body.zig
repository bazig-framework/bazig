//! A request body collected across epoll wakeups, already stripped of its chunk framing. Upload
//! bodies are parsed as they arrive, so a connection holds at most `body_bytes` of them in memory
//! plus `scratch_bytes` of fields.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const multipart = @import("multipart.zig");
const Body = @This();

/// The request head, owned by the body.
head: []u8,
limit: u64,
/// Bytes still expected of a `Content-Length` body; null when chunked.
remaining: ?u64,
/// The whole body, or the part of an upload that cannot be parsed yet.
bytes: std.ArrayList(u8) = .empty,
upload: ?*Upload = null,
len: u64 = 0,
chunks: http.ChunkParser = .init,
in_trailer: bool = false,
trailer_line: usize = 0,
trailer_len: usize = 0,
done: bool = false,

/// Heap-allocated because the parser allocates from `storage`.
pub const Upload = struct {
    storage: std.heap.FixedBufferAllocator,
    parser: multipart.Parser,
};

pub fn init(gpa: std.mem.Allocator, head: []const u8, length: ?u64, limit: u64) !Body {
    return .{ .head = try gpa.dupe(u8, head), .limit = limit, .remaining = length };
}

/// Parse the body as `multipart/form-data` instead of keeping it.
pub fn parseUpload(body: *Body, io: Io, gpa: std.mem.Allocator, content_type: []const u8, scratch_bytes: usize, options: multipart.Options) !void {
    const upload = try gpa.create(Upload);
    errdefer gpa.destroy(upload);
    upload.storage = .init(try gpa.alloc(u8, scratch_bytes));
    errdefer gpa.free(upload.storage.buffer);
    upload.parser = try .init(io, upload.storage.allocator(), content_type, options);
    body.upload = upload;
}

pub fn deinit(body: *Body, gpa: std.mem.Allocator) void {
    if (body.upload) |upload| {
        upload.parser.deinit();
        gpa.free(upload.storage.buffer);
        gpa.destroy(upload);
    }
    body.bytes.deinit(gpa);
    gpa.free(body.head);
}

/// Consume body bytes from `input`, returning how many. Once `done` is set, the rest belongs to
/// the next request.
pub fn feed(body: *Body, gpa: std.mem.Allocator, input: []const u8) !usize {
    const n = try body.decode(gpa, input);
    if (body.done) if (body.upload) |upload| if (upload.parser.state != .epilogue) return error.InvalidMultipart;
    return n;
}

fn decode(body: *Body, gpa: std.mem.Allocator, input: []const u8) !usize {
    if (body.remaining) |*left| {
        const n: usize = @intCast(@min(left.*, input.len));
        try body.store(gpa, input[0..n]);
        left.* -= n;
        body.done = left.* == 0;
        return n;
    }
    var pos: usize = 0;
    while (pos < input.len and !body.done) {
        if (body.in_trailer) {
            const c = input[pos];
            pos += 1;
            body.trailer_len += 1;
            if (body.trailer_len > body.head.len + 8192) return error.InvalidBody;
            if (c == '\n') {
                body.done = body.trailer_line == 0;
                body.trailer_line = 0;
            } else if (c != '\r') body.trailer_line += 1;
        } else if (body.chunks.state == .data) {
            const n: usize = @intCast(@min(body.chunks.chunk_len, input.len - pos));
            try body.store(gpa, input[pos..][0..n]);
            pos += n;
            body.chunks.chunk_len -= n;
            if (body.chunks.chunk_len == 0) body.chunks.state = .data_suffix;
        } else {
            pos += body.chunks.feed(input[pos..]);
            switch (body.chunks.state) {
                .invalid => return error.InvalidBody,
                .data => {
                    if (body.chunks.chunk_len > body.limit - body.len) return error.TooLarge;
                    body.in_trailer = body.chunks.chunk_len == 0;
                },
                else => {},
            }
        }
    }
    return pos;
}

fn store(body: *Body, gpa: std.mem.Allocator, bytes: []const u8) !void {
    try body.bytes.appendSlice(gpa, bytes);
    body.len += bytes.len;
    const upload = body.upload orelse return;
    var reader: Io.Reader = .fixed(body.bytes.items);
    try upload.parser.run(&reader);
    const rest = reader.buffered();
    if (rest.len > upload.parser.options.field_bytes) return error.InvalidMultipart;
    @memmove(body.bytes.items[0..rest.len], rest);
    body.bytes.shrinkRetainingCapacity(rest.len);
}
