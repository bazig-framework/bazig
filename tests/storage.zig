const std = @import("std");
const t = std.testing;
const bazig = @import("bazig");
const storage = @import("bazig_storage");

fn cancel(_: *anyopaque, done: u64) !void {
    if (done >= 2) return error.Canceled;
}

fn contract(d: storage.Disk) !void {
    try t.expect(!try d.exists("files/report"));
    try d.put("files/report", "original");
    try d.copy("files/report", "copy");
    const original = try d.get(t.allocator, "copy", 8);
    defer t.allocator.free(original);
    try t.expectEqualStrings("original", original);
    try t.expectError(error.TooLarge, d.get(t.allocator, "copy", 7));
    try t.expectEqual(8, (try d.stat("copy")).size);
    var empty: u8 = 0;
    var reader = std.Io.Reader.fixed("new bytes");
    if (d.writeStream("files/report", &reader, .{ .progress = .{ .ptr = &empty, .report = cancel }, .chunk_bytes = 2 })) |_| return error.ExpectedCancellation else |err| if (err != error.Canceled) return err;
    var big = std.Io.Reader.fixed("too many");
    try t.expectError(error.TooLarge, d.writeStream("files/report", &big, .{ .max_bytes = 7 }));
    var buf: [8]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try t.expectEqual(8, try d.readStream("files/report", &w, .{ .chunk_bytes = 1 }));
    try t.expectEqualStrings("original", w.buffered());
    try d.put("files/report", "");
    const zero = try d.get(t.allocator, "files/report", 0);
    defer t.allocator.free(zero);
    try t.expectEqual(0, zero.len);
    try d.delete("files/report");
    try t.expect(!try d.exists("files/report"));
    try d.delete("copy");
    for ([_][]const u8{ "", "/file", "a/../file", "one//two", "file/", "./x", "foo\\bar", "c:x", "a\x00b", "NUL.txt", "x/COM1", "thing. " }) |key| try t.expectError(error.InvalidKey, d.put(key, "bad"));
}

test "local disk bounded atomic streaming and cleanup" {
    var dir = t.tmpDir(.{ .iterate = true });
    defer dir.cleanup();
    var local = storage.Local{ .dir = dir.dir, .io = t.io };
    try contract(local.disk());
    var sub = try dir.dir.openDir(t.io, "files", .{ .iterate = true });
    defer sub.close(t.io);
    var iter = sub.iterate();
    try t.expect(try iter.next(t.io) == null);
}
fn fakeContract(gpa: std.mem.Allocator) !void {
    var fake = storage.Fake.init(gpa, 32);
    defer fake.deinit();
    const d = fake.disk();
    try contract(d);
    try d.put("ready", "value");
    try fake.expectExists("ready");
    try fake.expectMissing("full");
    try t.expectError(error.UnexpectedFile, fake.expectMissing("ready"));
    try t.expectError(error.TooLarge, d.put("full", &@as([33]u8, @splat(0))));
    try t.expect(!try d.exists("full"));
    fake.failure = error.Unavailable;
    try t.expectError(error.Unavailable, d.exists("ready"));
}
test "fake disk obeys contract and releases allocations" {
    try t.checkAllAllocationFailures(t.allocator, fakeContract, .{});
}
/// Replaces a file by writing the new one before deleting the old one.
const Replace = struct {
    fake: storage.Fake,
    faulty: storage.Faulty,

    pub fn init(c: *Replace, faults: *bazig.testing.Faults) !void {
        c.fake = .init(t.allocator, 64);
        errdefer c.fake.deinit();
        try c.fake.disk().put("old", "photo");
        c.faulty = .{ .inner = c.fake.disk(), .faults = faults };
    }
    pub fn deinit(c: *Replace) void {
        c.fake.deinit();
    }
    pub fn act(c: *Replace) !void {
        const d = c.faulty.disk();
        try d.copy("old", "new");
        try d.delete("old");
    }
    pub fn check(c: *Replace) !void {
        const d = c.faulty.disk();
        const old = try d.exists("old");
        const new = try d.exists("new");
        if (!old and !new) return error.PhotoLost;
        if (old and new) return error.TwoCopies;
    }
};

test "a sweep fails every storage call and names it" {
    var buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try t.expectError(error.SweepFailed, bazig.testing.sweep(Replace, .{ .report = &out }));
    try t.expectEqualStrings(
        \\sweep: step 1, busy at storage delete: TwoCopies
        \\sweep: step 1, dropped at storage delete: TwoCopies
        \\sweep: step 0, reply_lost at storage copy: TwoCopies
        \\sweep: step 1, crash at storage delete: TwoCopies
        \\sweep: 4 of 8 faults broke the case
        \\
    , out.buffered());
}

/// Runs every operation, ignoring its error, so a fault meets each of them.
const Everything = struct {
    base: Replace,
    seen: [4]?anyerror = @splat(null),

    pub fn init(c: *Everything, faults: *bazig.testing.Faults) !void {
        c.* = .{ .base = undefined };
        try c.base.init(faults);
    }
    pub fn deinit(c: *Everything) void {
        c.base.deinit();
    }
    pub fn act(c: *Everything) !void {
        const d = c.base.faulty.disk();
        var buf: [8]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        if (d.stat("old")) |m| try t.expectEqual(5, m.size) else |err| c.seen[0] = err;
        if (d.readStream("old", &w, .{})) |n| try t.expectEqual(5, n) else |err| c.seen[1] = err;
        d.put("made", "x") catch |err| {
            c.seen[2] = err;
        };
        d.delete("old") catch |err| {
            c.seen[3] = err;
        };
    }
    pub fn check(c: *Everything) !void {
        const faults = c.base.faulty.faults;
        const plan = faults.plan orelse return;
        for (c.seen, 0..) |err, step| {
            const hit = if (plan.fault == .crash) step >= plan.step else step == plan.step;
            const want: ?anyerror = if (!hit) null else if (plan.fault == .reply_lost) error.Timeout else error.StorageUnavailable;
            try t.expectEqual(want, err);
        }
        const d = c.base.faulty.disk();
        try t.expectEqual(applied(c.seen[2]), try d.exists("made"));
        try t.expectEqual(!applied(c.seen[3]), try d.exists("old"));
    }
    fn applied(err: ?anyerror) bool {
        return (err orelse return true) == error.Timeout;
    }
};

test "a lost storage reply applies the call, other faults do not, and only a crash lasts" {
    try bazig.testing.sweep(Everything, .{});
}

test "a faulty disk without a planned fault obeys the disk contract" {
    var fake = storage.Fake.init(t.allocator, 32);
    defer fake.deinit();
    var faults: bazig.testing.Faults = .{};
    var faulty: storage.Faulty = .{ .inner = fake.disk(), .faults = &faults };
    try contract(faulty.disk());
}

test "whole-file allocator failure leaves file usable" {
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var local = storage.Local{ .dir = dir.dir, .io = t.io };
    const d = local.disk();
    try d.put("readme", "hello");
    try t.checkAllAllocationFailures(t.allocator, readBack, .{d});
}
fn readBack(gpa: std.mem.Allocator, d: storage.Disk) !void {
    const text = try d.get(gpa, "readme", 5);
    defer gpa.free(text);
    try t.expectEqualStrings("hello", text);
}

const services = @import("bazig_services");

const config = storage.S3.Config{
    .endpoint = "https://example.org",
    .bucket = "assets",
    .region = "us-east-1",
    .addressing = .virtual,
    .access_key = "test",
    .secret_key = "test-secret",
};

fn signedUrl(gpa: std.mem.Allocator) !void {
    var clock = services.FakeClock.init(1704067200000);
    var client: services.HttpClient = .{ .io = t.io, .allocator = gpa };
    defer client.deinit();
    const s3 = try storage.S3.init(&client, clock.clock(), config);
    const url = try s3.signedUrl(gpa, .GET, "a b/+%", 900);
    defer gpa.free(url);
    try t.expectEqualStrings("https://assets.example.org/a%20b/%2B%25?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=test%2F20240101%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date=20240101T000000Z&X-Amz-Expires=900&X-Amz-SignedHeaders=host&X-Amz-Signature=4814586dd0045a017e3709599a8cb27912a701222bad2a83f385873412797cad", url);
    try t.expectError(error.InvalidExpiry, s3.signedUrl(gpa, .PUT, "a", 604801));
    try t.expectError(error.InvalidKey, s3.signedUrl(gpa, .GET, "../a", 900));
    var bad = config;
    bad.endpoint = "https://example.org/mount";
    try t.expectError(error.InvalidEndpoint, storage.S3.init(&client, clock.clock(), bad));
}

test "S3 SigV4 presigning, bounds and allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, signedUrl, .{});
}

const Io = std.Io;
const Step = struct {
    method: std.http.Method,
    path: []const u8,
    status: std.http.Status = .ok,
    response: []const u8 = "",
    body_len: ?usize = null,
    etag: bool = false,
    copy: bool = false,
    /// Close the connection instead of replying.
    drop: bool = false,
};

const Fixture = struct {
    listener: Io.net.Server,
    done: Io.Event = .unset,
    client: services.HttpClient = .{ .allocator = t.allocator, .io = t.io },
    clock: services.FakeClock = .init(1704067200000),
    endpoint: [64]u8 = undefined,

    fn init() !Fixture {
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        return .{ .listener = try addr.listen(t.io, .{}) };
    }

    fn deinit(f: *Fixture) void {
        f.client.deinit();
        f.listener.deinit(t.io);
    }

    fn driver(f: *Fixture) !storage.S3 {
        var c = config;
        c.endpoint = try std.fmt.bufPrint(&f.endpoint, "http://127.0.0.1:{d}", .{f.listener.socket.address.getPort()});
        c.addressing = .path;
        c.timeout_ms = 2000;
        return storage.S3.init(&f.client, f.clock.clock(), c);
    }

    fn run(f: *Fixture, steps: []const Step) anyerror!void {
        for (steps) |step| {
            const stream = try f.listener.accept(t.io);
            defer stream.close(t.io);
            var rb: [8192]u8 = undefined;
            var wb: [4096]u8 = undefined;
            var in = stream.reader(t.io, &rb);
            var out = stream.writer(t.io, &wb);
            var srv = std.http.Server.init(&in.interface, &out.interface);
            var req = try srv.receiveHead();
            try t.expectEqual(step.method, req.head.method);
            try t.expectEqualStrings(step.path, req.head.target);
            var headers = req.iterateHeaders();
            var auth = false;
            var copy = false;
            while (headers.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "authorization")) auth = std.mem.startsWith(u8, h.value, "AWS4-HMAC-SHA256 Credential=test/20240101/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;");
                if (std.ascii.eqlIgnoreCase(h.name, "x-amz-copy-source")) copy = std.mem.eql(u8, h.value, "/assets/a%20b");
            }
            try t.expect(auth);
            try t.expectEqual(step.copy, copy);
            if (req.head.method.requestHasBody()) {
                const n = try req.readerExpectNone(&.{}).discardRemaining();
                if (step.body_len) |size| try t.expectEqual(size, n);
            }
            if (step.drop) continue;
            if (step.status == .no_content and std.mem.eql(u8, step.path, "/assets/a%20b")) {
                try out.interface.writeAll("HTTP/1.1 204 No Content\r\n\r\n");
                try out.interface.flush();
                try f.done.wait(t.io);
                continue;
            }
            try req.respond(step.response, .{ .status = step.status, .keep_alive = false, .extra_headers = if (step.etag) &.{.{ .name = "ETag", .value = "\"one\"" }} else &.{} });
        }
    }
};

test "S3 signed HTTP operations, transient retry and embedded copy failure" {
    var f = try Fixture.init();
    defer f.deinit();
    var s3 = try f.driver();
    const d = s3.disk();
    const steps = [_]Step{
        .{ .method = .GET, .path = "/assets/partial", .status = .partial_content, .response = "a" },
        .{ .method = .HEAD, .path = "/assets/missing", .status = .not_found },
        .{ .method = .PUT, .path = "/assets/a%20b", .body_len = 3 },
        .{ .method = .GET, .path = "/assets/a%20b", .status = .service_unavailable },
        .{ .method = .GET, .path = "/assets/a%20b", .response = "abc" },
        .{ .method = .HEAD, .path = "/assets/a%20b", .response = "abc" },
        .{ .method = .PUT, .path = "/assets/copy", .copy = true, .response = "<CopyObjectResult><ETag>one</ETag></CopyObjectResult>" },
        .{ .method = .PUT, .path = "/assets/copy", .copy = true, .response = "<Error><Code>Oops</Code></Error>" },
        .{ .method = .DELETE, .path = "/assets/a%20b", .status = .no_content },
    };
    var server = try t.io.concurrent(Fixture.run, .{ &f, &steps });
    defer _ = server.cancel(t.io) catch {};
    if (d.get(t.allocator, "partial", 3)) |bytes| {
        defer t.allocator.free(bytes);
        return error.UnexpectedPartial;
    } else |err| try t.expectEqual(error.S3Rejected, err);
    try t.expect(!try d.exists("missing"));
    try d.put("a b", "abc");
    const body = try d.get(t.allocator, "a b", 3);
    defer t.allocator.free(body);
    try t.expectEqualStrings("abc", body);
    try t.expectEqual(3, (try d.stat("a b")).size);
    try d.copy("a b", "copy");
    try t.expectError(error.S3Rejected, d.copy("a b", "copy"));
    try d.delete("a b");
    f.done.set(t.io);
    try server.await(t.io);
}

test "S3 multipart, abort on cancellation and HTTP 200 completion error" {
    var f = try Fixture.init();
    defer f.deinit();
    var s3 = try f.driver();
    const d = s3.disk();
    const part = 5 * 1024 * 1024;
    const bytes = try t.allocator.alloc(u8, part + 4);
    defer t.allocator.free(bytes);
    @memset(bytes, 'a');
    const start = Step{ .method = .POST, .path = "/assets/big?uploads=", .response = "<InitiateMultipartUploadResult><UploadId>1/a+=</UploadId></InitiateMultipartUploadResult>" };
    const first = Step{ .method = .PUT, .path = "/assets/big?partNumber=1&uploadId=1%2Fa%2B%3D", .body_len = part, .etag = true };
    const last = Step{ .method = .PUT, .path = "/assets/big?partNumber=2&uploadId=1%2Fa%2B%3D", .body_len = 4, .etag = true };
    const path = "/assets/big?uploadId=1%2Fa%2B%3D";
    const abort = Step{ .method = .DELETE, .path = path, .status = .no_content };
    const steps = [_]Step{
        start, first, last,                                                                                 .{ .method = .POST, .path = path, .response = "<CompleteMultipartUploadResult><ETag>done</ETag></CompleteMultipartUploadResult>" },
        start, first, abort,                                                                                start,
        first, last,  .{ .method = .POST, .path = path, .response = "  <Error><Code>Oops</Code></Error>" }, abort,
    };
    var server = try t.io.concurrent(Fixture.run, .{ &f, &steps });
    defer _ = server.cancel(t.io) catch {};
    try d.put("big", bytes);
    const Progress = struct {
        fn report(_: *anyopaque, n: u64) !void {
            if (n > part + 1) return error.Canceled;
        }
    };
    var r = Io.Reader.fixed(bytes);
    try t.expectError(error.Canceled, d.writeStream("big", &r, .{ .progress = .{ .ptr = &f, .report = Progress.report } }));
    try t.expectError(error.S3Rejected, d.put("big", bytes));
    try server.await(t.io);
}

test "S3 bounded page and opaque continuation" {
    var f = try Fixture.init();
    defer f.deinit();
    const s3 = try f.driver();
    const steps = [_]Step{
        .{ .method = .GET, .path = "/assets?list-type=2&max-keys=1&prefix=a%2F", .response = "<ListBucketResult><IsTruncated>true</IsTruncated><Contents><Key>a/1&amp;2</Key><Size>14</Size></Contents><NextContinuationToken>+/=&amp;</NextContinuationToken></ListBucketResult>" },
        .{ .method = .GET, .path = "/assets?continuation-token=%2B%2F%3D%26&list-type=2&max-keys=1&prefix=a%2F", .response = "<ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>" },
        .{ .method = .GET, .path = "/assets?list-type=2&max-keys=1&prefix=", .response = "<ListBucketResult><IsTruncated>true</IsTruncated></ListBucketResult>" },
    };
    var server = try t.io.concurrent(Fixture.run, .{ &f, &steps });
    defer _ = server.cancel(t.io) catch {};
    var page = try s3.list(t.allocator, "a/", null, 1);
    defer page.deinit();
    try t.expectEqualStrings("a/1&2", page.items[0].key);
    try t.expectEqual(14, page.items[0].size);
    try t.expectEqualStrings("+/=&", page.next.?);
    var end = try s3.list(t.allocator, "a/", page.next, 1);
    defer end.deinit();
    try t.expect(end.next == null and end.items.len == 0);
    try t.expectError(error.InvalidResponse, s3.list(t.allocator, "", null, 1));
    try server.await(t.io);
}

test "S3 timeout returns even if the peer never responds" {
    var f = try Fixture.init();
    defer f.deinit();
    var s3 = try f.driver();
    s3.cfg.timeout_ms = 40;
    try t.expectError(error.Timeout, s3.disk().stat("blocked"));
}

test "disposable MinIO disk contract, multipart, pagination and presigned GET" {
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const port = env.get("BAZIG_TEST_MINIO_PORT") orelse return error.SkipZigTest;
    const endpoint = try std.fmt.allocPrint(t.allocator, "http://127.0.0.1:{d}", .{try std.fmt.parseInt(u16, port, 10)});
    defer t.allocator.free(endpoint);
    var http: services.HttpClient = .{ .allocator = t.allocator, .io = t.io };
    defer http.deinit();
    var s3 = try storage.S3.init(&http, services.Clock.system(t.io), .{
        .endpoint = endpoint,
        .bucket = "bazig-test-storage",
        .timeout_ms = 5000,
        .region = "us-east-1",
        .access_key = env.get("BAZIG_TEST_MINIO_USER") orelse return error.MissingConfig,
        .secret_key = env.get("BAZIG_TEST_MINIO_PASSWORD") orelse return error.MissingConfig,
    });
    const d = s3.disk();
    try contract(d);
    const data = try t.allocator.alloc(u8, 5 * 1024 * 1024 + 123);
    defer t.allocator.free(data);
    @memset(data, 17);
    const key = "images/a b+%.jpg";
    try d.put(key, data);
    defer d.delete(key) catch {};
    const fetched = try d.get(t.allocator, key, data.len);
    defer t.allocator.free(fetched);
    try t.expectEqualSlices(u8, data, fetched);
    try d.put("images/x", "hello");
    defer d.delete("images/x") catch {};
    var page = try s3.list(t.allocator, "images/", null, 1);
    defer page.deinit();
    try t.expectEqualStrings(key, page.items[0].key);
    try t.expect(page.next != null);
    var end = try s3.list(t.allocator, "images/", page.next, 1);
    defer end.deinit();
    try t.expectEqualStrings("images/x", end.items[0].key);
    const url = try s3.signedUrl(t.allocator, .GET, "images/x", 60);
    defer t.allocator.free(url);
    var buf: [5]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const res = try http.fetch(.{ .location = .{ .url = url }, .response_writer = &out, .redirect_behavior = .unhandled });
    try t.expectEqual(.ok, res.status);
    try t.expectEqualStrings("hello", out.buffered());
}

/// Leaves two connections in the client's pool, then closes them as an idle server does.
fn closeIdle(f: *Fixture) anyerror!void {
    var streams: [2]Io.net.Stream = undefined;
    var accepted: usize = 0;
    defer for (streams[0..accepted]) |stream| stream.close(t.io);
    var rb: [2][8192]u8 = undefined;
    var wb: [2][1024]u8 = undefined;
    var in: [2]Io.net.Stream.Reader = undefined;
    var out: [2]Io.net.Stream.Writer = undefined;
    var srv: [2]std.http.Server = undefined;
    var req: [2]std.http.Server.Request = undefined;
    for (0..2) |i| {
        streams[i] = try f.listener.accept(t.io);
        accepted += 1;
        in[i] = streams[i].reader(t.io, &rb[i]);
        out[i] = streams[i].writer(t.io, &wb[i]);
        srv[i] = .init(&in[i].interface, &out[i].interface);
        req[i] = try srv[i].receiveHead();
    }
    for (0..2) |i| try req[i].respond("", .{});
    try f.done.wait(t.io);
}

const upload_path = "/assets/big?uploadId=1";
const upload_steps = [_]Step{
    .{ .method = .POST, .path = "/assets/big?uploads=", .response = "<InitiateMultipartUploadResult><UploadId>1</UploadId></InitiateMultipartUploadResult>" },
    .{ .method = .PUT, .path = "/assets/big?partNumber=1&uploadId=1", .etag = true },
    .{ .method = .PUT, .path = "/assets/big?partNumber=2&uploadId=1", .etag = true },
};

test "S3 reconnects after the server closed its idle connections" {
    const large = try t.allocator.alloc(u8, 5 * 1024 * 1024 + 1);
    defer t.allocator.free(large);
    @memset(large, 'a');
    const single = [_]Step{.{ .method = .PUT, .path = "/assets/big", .body_len = 3 }};
    const complete = [_]Step{.{ .method = .POST, .path = upload_path, .response = "<CompleteMultipartUploadResult></CompleteMultipartUploadResult>" }};
    for ([_][]const u8{ "abc", large }, [_][]const Step{ &single, &(upload_steps ++ complete) }) |bytes, steps| {
        var f = try Fixture.init();
        defer f.deinit();
        var s3 = try f.driver();
        s3.cfg.retries = 1;
        const d = s3.disk();
        {
            var idle = try t.io.concurrent(closeIdle, .{&f});
            defer _ = idle.cancel(t.io) catch {};
            var other = try t.io.concurrent(storage.Disk.exists, .{ d, "a" });
            defer _ = other.cancel(t.io) catch {};
            try t.expect(try d.exists("b"));
            try t.expect(try other.await(t.io));
            // Windows can cancel the second reply after its bytes reached the client.
            if (idle.cancel(t.io)) |_| return error.TestUnexpectedResult else |err| if (err != error.WriteFailed) try t.expectEqual(error.Canceled, err);
        }
        try t.expectEqual(2, f.client.connection_pool.free_len);
        var server = try t.io.concurrent(Fixture.run, .{ &f, steps });
        defer _ = server.cancel(t.io) catch {};
        try d.put("big", bytes);
        try server.await(t.io);
    }
}

test "S3 retries a lost reply but never repeats the completion of an upload" {
    const large = try t.allocator.alloc(u8, 5 * 1024 * 1024 + 1);
    defer t.allocator.free(large);
    @memset(large, 'a');
    var f = try Fixture.init();
    defer f.deinit();
    var s3 = try f.driver();
    const steps = [_]Step{
        .{ .method = .PUT, .path = "/assets/small", .drop = true },
        .{ .method = .PUT, .path = "/assets/small", .body_len = 3 },
    } ++ upload_steps ++ [_]Step{
        .{ .method = .POST, .path = upload_path, .drop = true },
        .{ .method = .DELETE, .path = upload_path, .status = .no_content },
    };
    var server = try t.io.concurrent(Fixture.run, .{ &f, &steps });
    defer _ = server.cancel(t.io) catch {};
    try s3.disk().put("small", "abc");
    try t.expectError(error.HttpConnectionClosing, s3.disk().put("big", large));
    try server.await(t.io);
}

fn fakePngHeader(w: u32, h: u32) [24]u8 {
    var out = [24]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u32, out[16..20], w, .big);
    std.mem.writeInt(u32, out[20..24], h, .big);
    return out;
}

fn fakeWebpVp8x(w: u32, h: u32) [30]u8 {
    var out: [30]u8 = @splat(0);
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 22, .little);
    @memcpy(out[8..16], "WEBPVP8X");
    std.mem.writeInt(u32, out[16..20], 10, .little);
    const wm = w - 1;
    const hm = h - 1;
    out[24] = @truncate(wm);
    out[25] = @truncate(wm >> 8);
    out[26] = @truncate(wm >> 16);
    out[27] = @truncate(hm);
    out[28] = @truncate(hm >> 8);
    out[29] = @truncate(hm >> 16);
    return out;
}

test "images sniff formats and read bounded dimensions across PNG, GIF, WebP and JPEG" {
    const img = storage.images;
    const png = fakePngHeader(1200, 800);
    try t.expectEqual(.png, img.sniff(&png).?);
    try t.expectEqualDeep(img.Dimensions{ .width = 1200, .height = 800 }, img.dimensions(&png).?);

    const gif = [_]u8{ 'G', 'I', 'F', '8', '9', 'a', 0x40, 0x01, 0xf0, 0x00 };
    try t.expectEqual(.gif, img.sniff(&gif).?);
    try t.expectEqualDeep(img.Dimensions{ .width = 320, .height = 240 }, img.dimensions(&gif).?);

    const webp_x = fakeWebpVp8x(640, 480);
    try t.expectEqual(.webp, img.sniff(&webp_x).?);
    try t.expectEqualDeep(img.Dimensions{ .width = 640, .height = 480 }, img.dimensions(&webp_x).?);

    var webp_l: [25]u8 = @splat(0);
    @memcpy(webp_l[0..4], "RIFF");
    @memcpy(webp_l[8..16], "WEBPVP8L");
    webp_l[20] = 0x2f;
    const packed_bits: u32 = (399) | (@as(u32, 299) << 14);
    std.mem.writeInt(u32, webp_l[21..25], packed_bits, .little);
    try t.expectEqualDeep(img.Dimensions{ .width = 400, .height = 300 }, img.dimensions(&webp_l).?);

    var webp_lossy: [30]u8 = @splat(0);
    @memcpy(webp_lossy[0..4], "RIFF");
    @memcpy(webp_lossy[8..16], "WEBPVP8 ");
    webp_lossy[23] = 0x9d;
    webp_lossy[24] = 0x01;
    webp_lossy[25] = 0x2a;
    std.mem.writeInt(u16, webp_lossy[26..28], 800, .little);
    std.mem.writeInt(u16, webp_lossy[28..30], 600, .little);
    try t.expectEqualDeep(img.Dimensions{ .width = 800, .height = 600 }, img.dimensions(&webp_lossy).?);

    // JPEG with an APP1 segment before SOF0.
    const jpeg = [_]u8{
        0xff, 0xd8,
        0xff, 0xe1,
        0x00, 0x06,
        'E',  'x',
        'i',  'f',
        0xff, 0xc0,
        0x00, 0x0b,
        0x08,
        0x03, 0x20, // height = 800
        0x04, 0xb0, // width = 1200
        0x03, 0x01,
        0x11, 0x00,
    };
    try t.expectEqual(.jpeg, img.sniff(&jpeg).?);
    try t.expectEqualDeep(img.Dimensions{ .width = 1200, .height = 800 }, img.dimensions(&jpeg).?);

    try t.expect(img.sniff("not an image") == null);
    try t.expect(img.dimensions(&fakePngHeader(0, 100)) == null);
    try t.expect(img.dimensions(jpeg[0..14]) == null);
    try t.expect(img.dimensions(webp_x[0..18]) == null);
}

const MockResize = struct {
    calls: usize = 0,
    fail_on_call: ?usize = null,
    saw_strip: bool = false,
    saw_rotate: bool = false,

    fn runner(self: *MockResize) storage.images.Runner {
        return .{ .ptr = self, .runFn = run };
    }

    fn run(ptr: *anyopaque, _: std.mem.Allocator, io: std.Io, req: storage.images.ResizeRequest) anyerror!void {
        const self: *MockResize = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        self.saw_strip = req.strip_metadata;
        self.saw_rotate = req.auto_rotate;
        if (self.fail_on_call) |n| if (self.calls == n) return error.ImageProcessorFailed;
        const h = @max(@as(u32, 1), (req.width * 2) / 3);
        const bytes = fakeWebpVp8x(req.width, h);
        try req.work_dir.writeFile(io, .{ .sub_path = req.output_name, .data = &bytes });
    }
};

fn processWithMock(gpa: std.mem.Allocator) !void {
    var work = t.tmpDir(.{ .iterate = true });
    defer work.cleanup();
    var fake = storage.Fake.init(gpa, 4096);
    defer fake.deinit();
    const d = fake.disk();
    const src = fakePngHeader(600, 400);
    try d.put("uploads/pet.png", &src);

    var mock: MockResize = .{};
    var res = try storage.images.process(gpa, t.io, d, work.dir, "uploads/pet.png", "photos/42", &.{ 1200, 400, 800 }, .{
        .runner = mock.runner(),
    });
    defer res.deinit(gpa);
    try t.expect(mock.saw_strip);
    try t.expect(mock.saw_rotate);
    try t.expectEqual(.png, res.source_format);
    try t.expectEqual(600, res.source_width);
    try t.expectEqual(2, res.variants.len);
    try t.expectEqualStrings("photos/42/w400.webp", res.variants[0].key);
    try t.expectEqual(400, res.variants[0].width);
    try t.expectEqualStrings("photos/42/w600.webp", res.variants[1].key);
    try t.expectEqual(600, res.variants[1].width);
    try fake.expectExists("photos/42/w400.webp");
    try fake.expectExists("photos/42/w600.webp");

    var it = work.dir.iterate();
    try t.expect(try it.next(t.io) == null);
}

test "images.process clamps widths, cleans temp files and survives allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, processWithMock, .{});
}

test "images.process cleans up partial variants and temp files on failure" {
    var work = t.tmpDir(.{ .iterate = true });
    defer work.cleanup();
    var fake = storage.Fake.init(t.allocator, 4096);
    defer fake.deinit();
    const d = fake.disk();
    try d.put("uploads/pet.png", &fakePngHeader(1200, 800));
    try d.put("uploads/text.txt", "not a photo at all");

    try t.expectError(error.UnsupportedImage, storage.images.process(t.allocator, t.io, d, work.dir, "uploads/text.txt", "photos/1", &.{400}, .{}));

    var mock: MockResize = .{ .fail_on_call = 2 };
    try t.expectError(error.ImageProcessorFailed, storage.images.process(t.allocator, t.io, d, work.dir, "uploads/pet.png", "photos/9", &.{ 400, 800 }, .{
        .runner = mock.runner(),
    }));
    try fake.expectMissing("photos/9/w400.webp");
    try fake.expectMissing("photos/9/w800.webp");
    var it = work.dir.iterate();
    try t.expect(try it.next(t.io) == null);
}

test "images.process keeps variants from an earlier run when reprocessing fails" {
    var work = t.tmpDir(.{});
    defer work.cleanup();
    var fake = storage.Fake.init(t.allocator, 4096);
    defer fake.deinit();
    const d = fake.disk();
    try d.put("uploads/pet.png", &fakePngHeader(1200, 800));
    try d.put("photos/9/w400.webp", "published earlier");

    var mock: MockResize = .{ .fail_on_call = 3 };
    try t.expectError(error.ImageProcessorFailed, storage.images.process(t.allocator, t.io, d, work.dir, "uploads/pet.png", "photos/9", &.{ 400, 800, 1000 }, .{
        .runner = mock.runner(),
    }));
    try fake.expectExists("photos/9/w400.webp");
    try fake.expectMissing("photos/9/w800.webp");
}

test "images.process reads JPEG dimensions behind large metadata segments" {
    var work = t.tmpDir(.{});
    defer work.cleanup();
    const segment = "\xff\xe1\xff\xff" ++ @as([65533]u8, @splat(0));
    const metadata: [9][segment.len]u8 = @splat(segment.*);
    const jpeg = "\xff\xd8" ++ std.mem.asBytes(&metadata) ++ "\xff\xc0\x00\x0b\x08\x03\x20\x04\xb0\x03\x01\x11\x00";
    var fake = storage.Fake.init(t.allocator, 1024 * 1024);
    defer fake.deinit();
    const d = fake.disk();
    try d.put("uploads/depth.jpg", jpeg);

    var mock: MockResize = .{};
    var res = try storage.images.process(t.allocator, t.io, d, work.dir, "uploads/depth.jpg", "photos/3", &.{400}, .{
        .runner = mock.runner(),
    });
    defer res.deinit(t.allocator);
    try t.expectEqual(1200, res.source_width);
    try t.expectEqual(800, res.source_height);
}

test "images.process runs each external tool and strips metadata by default" {
    var work = t.tmpDir(.{ .iterate = true });
    defer work.cleanup();
    const gen = std.process.run(t.allocator, t.io, .{
        .argv = &.{ "ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "color=c=blue:s=320x200", "-frames:v", "1", "seed.jpg" },
        .cwd = .{ .dir = work.dir },
    }) catch return error.SkipZigTest;
    defer t.allocator.free(gen.stdout);
    defer t.allocator.free(gen.stderr);
    if (!gen.term.success()) return error.SkipZigTest;

    const raw_seed = try work.dir.readFileAlloc(t.io, "seed.jpg", t.allocator, .limited(1024 * 1024));
    defer t.allocator.free(raw_seed);
    try work.dir.deleteFile(t.io, "seed.jpg");
    // Inject a JPEG COM segment and an EXIF Make tag right after SOI to verify stripping.
    const com = "\xff\xfe\x00\x10HOME_GPS_45_73" ++
        "\xff\xe1\x00\x31Exif\x00\x00MM\x00\x2a\x00\x00\x00\x08" ++
        "\x00\x01\x01\x0f\x00\x02\x00\x00\x00\x0f\x00\x00\x00\x1a\x00\x00\x00\x00HOME_GPS_45_73\x00";
    const seed = try t.allocator.alloc(u8, raw_seed.len + com.len);
    defer t.allocator.free(seed);
    @memcpy(seed[0..2], raw_seed[0..2]);
    @memcpy(seed[2 .. 2 + com.len], com);
    @memcpy(seed[2 + com.len ..], raw_seed[2..]);
    try t.expect(std.mem.find(u8, seed, "HOME_GPS_45_73") != null);

    var fake = storage.Fake.init(t.allocator, 2 * 1024 * 1024);
    defer fake.deinit();
    const d = fake.disk();
    try d.put("raw/cat.jpg", seed);

    for ([_]storage.images.Tool{ .ffmpeg, .vipsthumbnail, .magick }) |tool| for ([_]storage.images.OutputFormat{ .jpeg, .png, .webp }) |format| {
        var res = storage.images.process(t.allocator, t.io, d, work.dir, "raw/cat.jpg", @tagName(tool), &.{ 160, 640 }, .{
            .tool = tool,
            .format = format,
        }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer res.deinit(t.allocator);
        try t.expectEqual(2, res.variants.len);
        try t.expectEqual(160, res.variants[0].width);
        try t.expectEqual(100, res.variants[0].height);
        try t.expectEqual(320, res.variants[1].width);
        try t.expectEqual(200, res.variants[1].height);
        for (res.variants) |v| {
            const out_bytes = try d.get(t.allocator, v.key, 1024 * 1024);
            defer t.allocator.free(out_bytes);
            try t.expect(std.mem.find(u8, out_bytes, "HOME_GPS_45_73") == null);
        }
    };
    var it = work.dir.iterate();
    try t.expect(try it.next(t.io) == null);
}

test "images.process keeps at least one row when ffmpeg shrinks a very wide image" {
    var work = t.tmpDir(.{});
    defer work.cleanup();
    const gen = std.process.run(t.allocator, t.io, .{
        .argv = &.{ "ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "color=c=blue:s=4000x6", "-frames:v", "1", "wide.png" },
        .cwd = .{ .dir = work.dir },
    }) catch return error.SkipZigTest;
    defer t.allocator.free(gen.stdout);
    defer t.allocator.free(gen.stderr);
    if (!gen.term.success()) return error.SkipZigTest;
    const wide = try work.dir.readFileAlloc(t.io, "wide.png", t.allocator, .limited(1024 * 1024));
    defer t.allocator.free(wide);

    var fake = storage.Fake.init(t.allocator, 1024 * 1024);
    defer fake.deinit();
    try fake.disk().put("raw/wide.png", wide);
    var res = try storage.images.process(t.allocator, t.io, fake.disk(), work.dir, "raw/wide.png", "out", &.{160}, .{ .tool = .ffmpeg });
    defer res.deinit(t.allocator);
    try t.expectEqual(160, res.variants[0].width);
    try t.expectEqual(1, res.variants[0].height);
}

test "images.process keeps only the first frame of an animated image with magick" {
    var work = t.tmpDir(.{ .iterate = true });
    defer work.cleanup();
    const gen = std.process.run(t.allocator, t.io, .{
        .argv = &.{ "ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc=s=320x200:r=5", "-frames:v", "3", "moving.gif" },
        .cwd = .{ .dir = work.dir },
    }) catch return error.SkipZigTest;
    defer t.allocator.free(gen.stdout);
    defer t.allocator.free(gen.stderr);
    if (!gen.term.success()) return error.SkipZigTest;
    const gif = try work.dir.readFileAlloc(t.io, "moving.gif", t.allocator, .limited(1024 * 1024));
    defer t.allocator.free(gif);
    try work.dir.deleteFile(t.io, "moving.gif");

    var fake = storage.Fake.init(t.allocator, 2 * 1024 * 1024);
    defer fake.deinit();
    try fake.disk().put("raw/moving.gif", gif);
    for ([_]storage.images.OutputFormat{ .jpeg, .png, .webp }) |format| {
        var res = storage.images.process(t.allocator, t.io, fake.disk(), work.dir, "raw/moving.gif", "out", &.{160}, .{
            .tool = .magick,
            .format = format,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
        defer res.deinit(t.allocator);
        try t.expectEqual(160, res.variants[0].width);
        try t.expectEqual(100, res.variants[0].height);
    }
    var it = work.dir.iterate();
    try t.expect(try it.next(t.io) == null);
}
