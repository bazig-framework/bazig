const std = @import("std");
const t = std.testing;
const b = @import("bazig");

const sample = "--XyZ\r\n" ++
    "Content-Disposition: form-data; name=\"title\"\r\n\r\n" ++
    "caf\xc3\xa9\r\n" ++
    "--XyZ\r\n" ++
    "Content-Disposition: form-data; name=\"file\"; filename=\"photo.png\"\r\n" ++
    "Content-Type: image/png\r\n\r\n" ++
    "\x89PNG\r\n--Xy almost a boundary\r\n-\r\n--XyZ--\r\n";

const Dirs = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    temp: []const u8,

    fn init(buffer: []u8) !Dirs {
        var tmp = t.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const len = try tmp.dir.realPath(t.io, buffer);
        const temp = try std.fmt.bufPrint(buffer[len..], "{s}/uploads", .{buffer[0..len]});
        return .{ .tmp = tmp, .root = buffer[0..len], .temp = temp };
    }

    fn deinit(dirs: *Dirs) void {
        dirs.tmp.cleanup();
    }

    fn leftovers(dirs: *Dirs) !usize {
        var dir = dirs.tmp.dir.openDir(t.io, "uploads", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer dir.close(t.io);
        var it = dir.iterate();
        var n: usize = 0;
        while (try it.next(t.io)) |_| n += 1;
        return n;
    }
};

test "multipart parts survive boundaries split across one-byte reads" {
    var paths: [1024]u8 = undefined;
    var dirs = try Dirs.init(&paths);
    defer dirs.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var buffer: [128]u8 = undefined;
    var source = std.testing.Reader.init(&buffer, &.{.{ .buffer = sample }});
    source.artificial_limit = .limited(1);
    var upload = try b.multipart.read(t.io, arena.allocator(), &source.interface, "multipart/form-data; boundary=\"XyZ\"", .{
        .max_bytes = 4096,
        .field_bytes = 64,
        .temp_dir = dirs.temp,
    });
    defer if (upload.file) |*file| file.discard(t.io);
    try t.expectEqualStrings("café", upload.form.get("title").?);
    const file = upload.file.?;
    try t.expectEqualStrings("file", file.field);
    try t.expectEqualStrings("photo.png", file.filename);
    try t.expectEqualStrings("image/png", file.content_type);
    const content = try std.Io.Dir.cwd().readFileAlloc(t.io, file.path, t.allocator, .limited(4096));
    defer t.allocator.free(content);
    try t.expectEqualStrings("\x89PNG\r\n--Xy almost a boundary\r\n-", content);
    try t.expectEqual(content.len, file.size);
}

const Store = struct {
    dirs: *Dirs,

    fn receive(ctx: *b.Context) !void {
        const store = try ctx.service(Store);
        const upload = ctx.upload orelse return error.NoUpload;
        const file = if (upload.file) |*file| file else return error.NoFile;
        var head: [4]u8 = undefined;
        const first = try file.head(ctx.io, &head);
        if (std.mem.eql(u8, upload.form.get("title") orelse "", "keep")) try file.keep(ctx.io, store.dirs.tmp.dir, "kept.bin");
        try ctx.json(.{ .title = upload.form.get("title"), .name = file.filename, .size = file.size, .head = first });
    }

    fn plain(ctx: *b.Context) !void {
        try ctx.text(ctx.body);
    }
};

fn filePost(buffer: []u8, title: []const u8, size: usize) ![]const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    try out.print("--B\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\n{s}\r\n--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"big.bin\"\r\n\r\n", .{title});
    for (0..size) |n| try out.writeByte('a' + @as(u8, @intCast(n % 26)));
    try out.writeAll("\r\n--B--\r\n");
    return out.buffered();
}

const multipart_type: std.http.Header = .{ .name = "Content-Type", .value = "multipart/form-data; boundary=B" };

test "uploads stream past the body buffer, then are kept or deleted" {
    var paths: [1024]u8 = undefined;
    var dirs = try Dirs.init(&paths);
    defer dirs.deinit();
    var store: Store = .{ .dirs = &dirs };
    var app = try b.Application.init(t.allocator, .{ .body_bytes = 4096 });
    defer app.deinit();
    try app.provide(&store);
    try app.upload(.POST, "/upload", "upload", .{ .max_bytes = 64 * 1024, .temp_dir = dirs.temp }, Store.receive);
    try app.route(.POST, "/plain", Store.plain);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    const buffer = try t.allocator.alloc(u8, 80 * 1024);
    defer t.allocator.free(buffer);

    var dropped = try client.request(.POST, "/upload", try filePost(buffer, "drop", 20000), &.{multipart_type});
    defer dropped.deinit();
    try dropped.expectStatus(.ok);
    try dropped.expectBody("{\"title\":\"drop\",\"name\":\"big.bin\",\"size\":20000,\"head\":\"abcd\"}");
    try t.expectEqual(0, try dirs.leftovers());

    var kept = try client.request(.POST, "/upload", try filePost(buffer, "keep", 30000), &.{multipart_type});
    defer kept.deinit();
    try kept.expectStatus(.ok);
    try t.expectEqual(30000, (try dirs.tmp.dir.statFile(t.io, "kept.bin", .{})).size);
    if (std.Io.File.Permissions.has_executable_bit) {
        try t.expectEqual(0o600, (try dirs.tmp.dir.statFile(t.io, "kept.bin", .{})).permissions.toMode() & 0o777);
        try t.expectEqual(0o700, (try dirs.tmp.dir.statFile(t.io, "uploads", .{})).permissions.toMode() & 0o777);
    }
    try t.expectEqual(0, try dirs.leftovers());

    var plain = try client.postForm("/plain", try filePost(buffer, "x", 5000));
    defer plain.deinit();
    try plain.expectStatus(.payload_too_large);
}

test "uploads reject oversized, malformed and unexpected bodies without leftovers" {
    var paths: [1024]u8 = undefined;
    var dirs = try Dirs.init(&paths);
    defer dirs.deinit();
    var store: Store = .{ .dirs = &dirs };
    var app = try b.Application.init(t.allocator, .{ .body_bytes = 4096 });
    defer app.deinit();
    try app.provide(&store);
    try app.upload(.POST, "/upload", "upload", .{ .max_bytes = 8 * 1024, .temp_dir = dirs.temp }, Store.receive);
    app.finalize();
    const client = b.testing.Client.init(&app, t.allocator, t.io);
    const buffer = try t.allocator.alloc(u8, 32 * 1024);
    defer t.allocator.free(buffer);

    var large = try client.request(.POST, "/upload", try filePost(buffer, "x", 9000), &.{multipart_type});
    defer large.deinit();
    try large.expectStatus(.payload_too_large);

    const body = try filePost(buffer[16 * 1024 ..], "x", 9000);
    var raw: std.Io.Writer.Allocating = .init(t.allocator);
    defer raw.deinit();
    try raw.writer.print("POST /upload HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: multipart/form-data; boundary=B\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ body.len, body });
    var chunked = try client.raw(.POST, raw.written());
    defer chunked.deinit();
    try chunked.expectStatus(.payload_too_large);

    for ([_][]const u8{
        "--B\r\nContent-Disposition: form-data; name=\"a\"; filename=\"1\"\r\n\r\n1\r\n--B\r\nContent-Disposition: form-data; name=\"b\"; filename=\"2\"\r\n\r\n2\r\n--B--\r\n",
        "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"cut.bin\"\r\n\r\nno final boundary",
        "--B\r\nContent-Type: text/plain\r\n\r\nno disposition\r\n--B--\r\n",
        "preamble\r\n--B--\r\n",
    }) |case| {
        var res = try client.request(.POST, "/upload", case, &.{multipart_type});
        defer res.deinit();
        try res.expectStatus(.bad_request);
    }
    var wrong = try client.request(.POST, "/upload", "a=1", &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }});
    defer wrong.deinit();
    try wrong.expectStatus(.unsupported_media_type);
    try t.expectEqual(0, try dirs.leftovers());

    var small = try b.Application.init(t.allocator, .{ .body_bytes = 1024 });
    defer small.deinit();
    try t.expectError(error.BodyBufferTooSmall, small.upload(.POST, "/u", "u", .{ .max_bytes = 4096, .temp_dir = dirs.temp }, Store.receive));
}

test "testing.Browser.upload encodes multipart fields and files" {
    var paths: [1024]u8 = undefined;
    var dirs = try Dirs.init(&paths);
    defer dirs.deinit();
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    var store = Store{ .dirs = &dirs };
    try app.provide(&store);
    try app.upload(.POST, "/upload", "upload", .{ .max_bytes = 8 * 1024, .temp_dir = dirs.temp }, Store.receive);
    app.finalize();

    var browser = b.testing.Browser.init(&app, t.allocator, t.io);
    defer browser.deinit();
    var res = try browser.upload("/upload", &.{
        .{ .key = "title", .value = "hello" },
        .{ .key = "tag", .value = "cat" },
        .{ .key = "tag", .value = "dog" },
    }, &.{
        .{ .field = "photo", .filename = "pet.png", .content_type = "image/png", .data = "\x89PNGdata" },
    });
    defer res.deinit();
    try res.expectStatus(.ok);
    try t.expect(std.mem.find(u8, res.body, "\"title\":\"hello\"") != null);
    try t.expect(std.mem.find(u8, res.body, "\"name\":\"pet.png\"") != null);
}

test "multi-file uploads enforce max_files and discard unkept files" {
    var paths: [1024]u8 = undefined;
    var dirs = try Dirs.init(&paths);
    defer dirs.deinit();

    const Multi = struct {
        dirs: *Dirs,
        fn handle(ctx: *b.Context) !void {
            const m = try ctx.service(@This());
            const upload = ctx.upload orelse return error.NoUpload;
            if (upload.files.len > 0) try upload.files[0].keep(ctx.io, m.dirs.tmp.dir, "first.bin");
            try ctx.json(.{ .count = upload.files.len, .first = if (upload.file) |f| f.filename else "" });
        }
    };
    var multi = Multi{ .dirs = &dirs };
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.provide(&multi);
    try app.upload(.POST, "/gallery", "gallery", .{ .max_bytes = 16 * 1024, .temp_dir = dirs.temp, .max_files = 3 }, Multi.handle);
    app.finalize();

    const client = b.testing.Client.init(&app, t.allocator, t.io);
    var ok = try client.upload("/gallery", &.{.{ .key = "album", .value = "pets" }}, &.{
        .{ .field = "photos", .filename = "a.png", .content_type = "image/png", .data = "AAA" },
        .{ .field = "photos", .filename = "b.png", .content_type = "image/png", .data = "BBBB" },
        .{ .field = "photos", .filename = "c.png", .content_type = "image/png", .data = "CCCCC" },
    });
    defer ok.deinit();
    try ok.expectStatus(.ok);
    try ok.expectBody("{\"count\":3,\"first\":\"a.png\"}");
    try t.expectEqual(0, try dirs.leftovers());

    // Four files exceed max_files = 3 and leave no temp files behind.
    var too_many = try client.upload("/gallery", &.{}, &.{
        .{ .field = "photos", .filename = "1.png", .data = "1" },
        .{ .field = "photos", .filename = "2.png", .data = "2" },
        .{ .field = "photos", .filename = "3.png", .data = "3" },
        .{ .field = "photos", .filename = "4.png", .data = "4" },
    });
    defer too_many.deinit();
    try too_many.expectStatus(.bad_request);
    try t.expectEqual(0, try dirs.leftovers());
}
