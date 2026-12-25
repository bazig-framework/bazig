# Storage

`bazig_storage` supplies a borrowed `Disk` handle. Drivers and any referenced directories must outlive their handles. Use Disk for application operations. The driver's object methods implement its vtable and require already validated keys.

Storage keeps the bytes it is given: there is no built-in image resizing or responsive variant generation. Render variants before calling `put`, using an external image tool such as the [libvips](https://www.libvips.org/) command line (`vips`, `vipsthumbnail`), ImageMagick or a platform image service, usually in a background job after `app.upload` streams the original. Store each variant under its own key and keep its dimensions or width descriptor in your own metadata so templates can emit `srcset` and `sizes`. Validate uploads with magic-byte sniffing and size limits before storing them (Journal does this for JPEG, PNG, WebP and GIF), serve originals and variants with `nosniff`, and add `loading="lazy" decoding="async"` at render time. Run the tool as a child process with an argument list, never through a shell, and set `VIPS_BLOCK_UNTRUSTED=1` so libvips refuses its unfuzzed loaders. Generate both file names yourself: a name starting with `-` still reads as an option. The framework will not link libvips.

```zig
var local = storage.Local{ .dir = directory, .io = io };
const disk = local.disk();
try disk.put("articles/draft.txt", "Draft");
try disk.copy("articles/draft.txt", "articles/preview.txt");
const bytes = try disk.get(gpa, "articles/preview.txt", 4096);
defer gpa.free(bytes);
```

Use `stat(key).size` after unwrapping the error union, `exists(key)` for presence and `delete(key)` to remove a file. Keys are relative UTF-8 paths with forward slashes. Empty components, traversal, reserved Windows filenames and drive syntax are rejected. Use a private application-owned root. Do not let unrelated users modify directories or introduce special files in that tree.

`readStream(key, writer, options)` and `writeStream(key, reader, options)` borrow the stream for the call and return a byte count. Callers own final flushing of their destination writer. Set max_bytes for untrusted input. chunk_bytes selects 1–16384 bytes. A progress callback receives a borrowed context and cumulative byte count. Returning an error interrupts the operation. A failed read can leave a prefix in the destination. Input may be consumed up to one byte past the limit to detect overflow.

Local writes create parent directories, write to a temporary file, flush and replace the target. This protects existing contents on ordinary write, size and cancellation failures. Empty directories can remain. Filesystem visibility and power-loss durability depend on the host. Concurrent writers use last successful replacement wins. Cancellation is cooperative between chunks.

`Fake.init(gpa, max_payload_bytes)` owns its keys and data until deletion or deinit. Use it from one test thread, without re-entering the driver in callbacks. Set failure to inject a driver error. Assert with `expectExists(key)` and `expectMissing(key)`. Run `zig build test-storage` for the [contract and failure tests](../tests/storage.zig).

## Fail every storage call

`Faulty` passes every call to another disk and injects the faults of a [failure sweep](development.md#fail-every-database-call). Give the application its handle and check the real disk afterwards:

```zig
pub fn init(c: *Upload, faults: *bazig.testing.Faults) !void {
    try c.f.init();
    c.f.pool.options.faults = faults;
    c.faulty = .{ .inner = c.f.local.disk(), .faults = faults };
    c.f.state.disk = c.faulty.disk();
}
```

A call that takes effect but loses its reply returns `error.Timeout`. Every other fault returns `error.StorageUnavailable` and has no effect. A disk has no connection to lose, so `dropped` behaves like `busy`. The driver borrows the inner disk and the faults. It is tested over `Local` and `Fake`. It treats an S3 operation as one call, so partial multipart uploads are not simulated.

A write whose reply is lost leaves a file that no error handler can be sure to delete. Record the key in your database before writing, remove that row in the transaction that claims the file, and let maintenance delete the files of old rows. `storeAsset` and `maintain` in the [services example](../examples/services/app.zig) do this.

## S3

```zig
var client: services.HttpClient = .{ .allocator = gpa, .io = io };
defer client.deinit();
const s3 = try storage.S3.init(&client, services.Clock.system(io), .{
    .endpoint = "https://s3.us-east-1.amazonaws.com",
    .region = "us-east-1",
    .bucket = "assets",
    .addressing = .virtual,
    .access_key = access_key,
    .secret_key = secret_key,
});
const url = try s3.signedUrl(gpa, .GET, "articles/cover.jpg", 900);
defer gpa.free(url);
```

S3 borrows client, clock and all settings. `services.HttpClient` has the API of `std.http.Client`, but https also refuses a certificate that no certificate authority issued. Use a lowercase origin without a path. Path addressing is the default. Choose HTTPS for remote endpoints. Supply session_token for temporary credentials. Treat generated URLs as secrets. GET, PUT and HEAD links use [AWS Signature Version 4](https://docs.aws.amazon.com/IAM/latest/UserGuide/create-signed-request.html) and accept 1–604800 seconds. Earlier credential expiry still applies.

Use `var s3` and `s3.disk()` for the same operations as Local. The bucket must exist. Reads stream into the caller's writer. Writes buffer one part plus a byte of lookahead and accumulate bounded completion metadata. The default part is 5 MiB. Configure part_bytes between 5 MiB and 1 GiB. Respect the [provider's multipart limits](https://docs.aws.amazon.com/AmazonS3/latest/userguide/qfacts.html) and the driver's 10,000-part ceiling. Progress on write counts input consumed. After a known upload ID, failure triggers a best-effort abort. Configure bucket cleanup for abandoned uploads after process or network failure.

```zig
var page = try s3.list(gpa, "articles/", null, 100);
defer page.deinit();
for (page.items) |item| std.debug.print("{s} {d} bytes\n", .{ item.key, item.size });
// Pass page.next to the next list call while this page is alive.
```

Listing returns 1–1000 requested slots per page. Keys and continuation tokens belong to the page. Foreign keys can fall outside Bazig's portable key rules. Metadata exposes size. Server-side copy uses one [CopyObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CopyObject.html) request and inherits its size limit. Copy and [multipart completion](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CompleteMultipartUpload.html) check for embedded errors even on HTTP 200.

Each request uses a cooperative timeout (timeout_ms, default 30000) including backoff. The client and its allocator must support concurrent use. Destination writers and read progress callbacks may run on an I/O task and must remain valid until return. Control responses are capped by max_response_bytes (4 MiB). The driver retries 429, 500, 502, 503 and 504 up to retries times (default 2, maximum 8) with jitter. It also retries on a new connection when the server closed the old one before replying, which happens after an idle period. The request that completes a multipart upload, redirects and partial reads are never replayed. A timeout can leave the outcome of a write unknown.

Run `python tests/minio.py PATH_TO_MINIO` for a temporary loopback server with random credentials. Windows tests cover [MinIO RELEASE.2025-10-15T17-29-55Z](https://github.com/minio/minio/releases/tag/RELEASE.2025-10-15T17-29-55Z) with path addressing. AWS and R2 remain unverified.
