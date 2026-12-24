//! Fuzz targets for every parser that sees untrusted bytes. `zig build fuzz -Dfuzz-seconds=60`
//! mutates inputs for 60 s per target; a crash becomes a regression test in the parser's own test
//! file.
const std = @import("std");
const t = std.testing;
const b = @import("bazig");
const feed = @import("bazig_feed");

const max_input = 4096;

/// Zig 0.17.1's `--fuzz=<limit>` records no coverage in WSL2 (even for a std-only test), so this
/// unguided driver time-boxes the targets.
fn fuzz(context: anytype, comptime testOne: fn (@TypeOf(context), *t.Smith) anyerror!void, corpus: []const []const u8) !void {
    try t.fuzz(context, testOne, .{ .corpus = corpus });
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const seconds = std.fmt.parseInt(u32, env.get("BAZIG_FUZZ_SECONDS") orelse return, 10) catch return error.InvalidFuzzSeconds;
    var prng = std.Random.DefaultPrng.init(0xb4219);
    const random = prng.random();
    const end = std.Io.Clock.awake.now(t.io).nanoseconds + @as(i96, seconds) * std.time.ns_per_s;
    var buf: [max_input]u8 = undefined;
    var runs: u64 = 0;
    while (std.Io.Clock.awake.now(t.io).nanoseconds < end) : (runs += 1) {
        var len: usize = 0;
        if (corpus.len > 0 and random.boolean()) {
            const seed = corpus[random.uintLessThan(usize, corpus.len)];
            len = @min(seed.len, buf.len);
            @memcpy(buf[0..len], seed[0..len]);
            for (0..random.uintAtMost(u8, 8)) |_| switch (random.uintLessThan(u8, 3)) {
                0 => if (len > 0) {
                    buf[random.uintLessThan(usize, len)] = random.int(u8);
                },
                1 => if (len > 0) {
                    len = random.uintLessThan(usize, len);
                },
                else => if (len < buf.len) {
                    buf[len] = random.int(u8);
                    len += 1;
                },
            };
        } else {
            len = random.uintAtMost(usize, 512);
            random.bytes(buf[0..len]);
        }
        var smith: t.Smith = .{ .in = buf[0..len] };
        testOne(context, &smith) catch |err| {
            std.debug.print("{t} on input {x}\n", .{ err, buf[0..len] });
            return err;
        };
    }
    std.debug.print("fuzzed {d} inputs in {d}s\n", .{ runs, seconds });
}

fn input(smith: *t.Smith, buf: *[max_input]u8) []u8 {
    return buf[0..smith.slice(buf)];
}

const Echo = struct {
    const Body = struct { name: []const u8 = "", age: ?u8 = null, tags: []const []const u8 = &.{}, nested: ?struct { on: bool = false } = null };

    fn show(ctx: *b.Context) !void {
        try ctx.text(ctx.cookie("session") orelse ctx.param("id") orelse ctx.query);
    }

    fn json(ctx: *b.Context) !void {
        _ = try b.validation.read(ctx, Body) orelse return;
        try ctx.text("ok");
    }

    fn form(ctx: *b.Context) !void {
        const f = try ctx.form() orelse return;
        try ctx.text(if (f.fields.len > 0) f.fields[0].key else "empty");
    }
};

fn requestOne(app: *const b.Application, smith: *t.Smith) anyerror!void {
    var buf: [max_input]u8 = undefined;
    const bytes = input(smith, &buf);
    var in: std.Io.Reader = .fixed(bytes);
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var space = try b.Workspace.init(t.allocator, app.config);
    defer space.deinit();
    b.serveConnection(app, &space, t.io, &in, &out.writer) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    };
}

test "fuzz request head, routing, query, cookie, JSON binding and form decoding" {
    var app = try b.Application.init(t.allocator, .{ .body_bytes = 1024 });
    defer app.deinit();
    try app.route(.GET, "/items/{id}", Echo.show);
    try app.route(.POST, "/json", Echo.json);
    try app.route(.POST, "/form", Echo.form);
    app.finalize();
    try fuzz(@as(*const b.Application, &app), requestOne, &.{
        "GET /items/7?x=1 HTTP/1.1\r\nHost: a\r\nCookie: session=abc; b=c\r\n\r\n",
        "POST /json HTTP/1.1\r\nHost: a\r\nContent-Type: application/json\r\nContent-Length: 27\r\n\r\n{\"name\":\"x\",\"age\":3,\"tags\":[]}",
        "POST /form HTTP/1.1\r\nHost: a\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 11\r\n\r\na=1&b=%zz&c",
        "POST /form HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n3\r\na=1\r\n0\r\n\r\n",
    });
}

fn multipartOne(_: void, smith: *t.Smith) anyerror!void {
    var buf: [max_input + 128]u8 = undefined;
    const head = "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"x\"\r\n\r\n";
    @memcpy(buf[0..head.len], head);
    const body = buf[0 .. head.len + smith.slice(buf[head.len..][0..max_input])];
    // The reader's buffer must hold 128 bytes.
    const padded = if (body.len < 128) buf[0..128] else body;
    if (body.len < 128) @memset(buf[body.len..128], '\r');
    var reader: std.Io.Reader = .fixed(padded);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var upload = b.multipart.read(t.io, arena.allocator(), &reader, "multipart/form-data; boundary=B", .{
        .max_bytes = max_input + 256,
        .field_bytes = 512,
        .temp_dir = ".zig-cache/fuzz-upload",
    }) catch return;
    if (upload.file) |*file| file.discard(t.io);
}

test "fuzz multipart" {
    try fuzz({}, multipartOne, &.{
        "\r\n--B--\r\n",
        "Content-Type: text/plain\r\n\r\nhello\r\n--B--\r\n",
        "x\r\n--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--B--\r\n",
    });
}

fn boundaryOne(_: void, smith: *t.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    _ = b.multipart.boundary(input256(smith, &buf));
}

fn input256(smith: *t.Smith, buf: *[256]u8) []u8 {
    return buf[0..smith.slice(buf)];
}

test "fuzz multipart content type" {
    try fuzz({}, boundaryOne, &.{ "multipart/form-data; boundary=\"a b\"", "multipart/form-data;boundary=" });
}

const key = "YWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWE=";

fn signedOne(ring: *const b.keys.Keyring, smith: *t.Smith) anyerror!void {
    var buf: [max_input]u8 = undefined;
    const bytes = input(smith, &buf);
    // Split at the first '?' so signed seeds stay valid: purpose or path before it.
    const split = std.mem.findScalar(u8, bytes, '?') orelse bytes.len;
    const head = bytes[0..split];
    const rest = bytes[@min(split + 1, bytes.len)..];
    if (ring.unsign(head, rest)) |value| {
        try t.expect(value.len < rest.len);
    }
    _ = ring.verifyUrl(head, rest, 0);
}

test "fuzz signed cookie and URL decoding" {
    const ring = try b.keys.Keyring.parse(key, "");
    const value = try ring.sign(t.allocator, "cookie", "session=abc");
    defer t.allocator.free(value);
    const cookie = try std.fmt.allocPrint(t.allocator, "cookie?{s}", .{value});
    defer t.allocator.free(cookie);
    const url = try ring.signUrl(t.allocator, "/downloads/7?size=2", 4102444800);
    defer t.allocator.free(url);
    try t.expect(ring.unsign("cookie", value) != null);
    try t.expect(ring.verifyUrl("/downloads/7", url["/downloads/7?".len..], 0));
    try fuzz(&ring, signedOne, &.{ cookie, url, "cookie?sessionabc." });
}

fn sanitizeOne(_: void, smith: *t.Smith) anyerror!void {
    var buf: [max_input]u8 = undefined;
    const bytes = input(smith, &buf);
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var text: std.Io.Writer.Allocating = .init(t.allocator);
    defer text.deinit();
    try b.html.sanitize(&out.writer, &text.writer, bytes);
    const clean = out.written();
    for ([_][]const u8{ "<script", "=\"javascript:", "=\"data:", "=\"vbscript:", "<iframe", "<object", "<embed", "<svg" }) |bad| {
        if (std.ascii.findIgnoreCase(clean, bad) != null) {
            std.debug.print("sanitizer kept {s} in {s}\n", .{ bad, clean });
            return error.ActiveContent;
        }
    }
    var again: std.Io.Writer.Allocating = .init(t.allocator);
    defer again.deinit();
    try b.html.sanitize(&again.writer, null, clean);
    try t.expectEqualStrings(clean, again.written());
}

test "fuzz html sanitizer" {
    try fuzz({}, sanitizeOne, &.{
        "<p onclick=x>a<script>alert(1)</script><a href=\"javascript:x\">l</a></p>",
        "<img src=x onerror=alert(1)><SCRIPT/x>",
        "<<script>script>alert(1)<</script>/script>",
    });
}

fn atomOne(_: void, smith: *t.Smith) anyerror!void {
    var buf: [max_input]u8 = undefined;
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    feed.escape(&out.writer, input(smith, &buf)) catch |err| switch (err) {
        error.InvalidCharacter => return t.expectEqual(0, out.written().len),
        else => return err,
    };
    const escaped = out.written();
    try t.expect(std.mem.findAny(u8, escaped, "<>\"'") == null);
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, escaped, i, '&')) |amp| : (i = amp + 1) {
        const end = std.mem.findScalarPos(u8, escaped, amp, ';') orelse return error.BareAmpersand;
        const entity = escaped[amp .. end + 1];
        for ([_][]const u8{ "&amp;", "&lt;", "&gt;", "&quot;", "&apos;" }) |known| {
            if (std.mem.eql(u8, entity, known)) break;
        } else return error.BareAmpersand;
    }
}

test "fuzz Atom escaping" {
    try fuzz({}, atomOne, &.{ "a & b < c > \"d\" 'e'", "\x00\xff", "&amp;" });
}

/// The first two bytes pick how much arrives at a time; the rest is what a client sent.
fn framesOne(_: void, smith: *t.Smith) anyerror!void {
    const max = 64;
    var buf: [max_input]u8 = undefined;
    var bytes: []const u8 = input(smith, &buf);
    if (bytes.len < 2) return;
    const step = @as(usize, bytes[0] % 32) + 1;
    bytes = bytes[1..];
    var storage: [max + b.websocket.Inbound.overhead]u8 = undefined;
    var in: b.websocket.Inbound = .{ .buf = &storage, .max = max };
    while (bytes.len > 0) {
        const room = in.space();
        try t.expect(room.len > 0);
        const n = @min(step, room.len, bytes.len);
        @memcpy(room[0..n], bytes[0..n]);
        in.len += n;
        bytes = bytes[n..];
        while (true) switch (in.next()) {
            .more => break,
            .message => |message| {
                try t.expect(message.data.len <= max);
                if (message.kind == .text) try t.expect(std.unicode.utf8ValidateSlice(message.data));
            },
            .ping => |data| try t.expect(data.len <= 125),
            .pong => {},
            .close, .fail => return,
        };
    }
}

test "fuzz WebSocket frames" {
    const zero = "\x00\x00\x00\x00";
    try fuzz({}, framesOne, &.{
        "\x05\x81\x85" ++ zero ++ "hello" ++ "\x89\x81" ++ zero ++ "p",
        "\x01\x01\x82" ++ zero ++ "ab" ++ "\x89\x80" ++ zero ++ "\x80\x81" ++ zero ++ "c",
        "\x1f\x82\xfe\x00\x7e" ++ zero,
        "\x03\x88\x82" ++ zero ++ "\x03\xe8",
    });
}
