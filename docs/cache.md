# Cache

`bazig_cache` provides a process-local memory store. Choose the entry and byte budgets explicitly.

```zig
var m = try cache.Memory.init(gpa, io, services.Clock.system(io), .{
    .max_entries = 1024,
    .max_bytes = 8 * 1024 * 1024,
});
defer m.deinit();
try m.put("title", "Hello", .{ .ttl_ms = 60000, .tags = &.{"articles"} });
if (try m.get(gpa, "title")) |bytes| {
    defer gpa.free(bytes);
    try writer.writeAll(bytes);
}
_ = try m.flushTag("articles");
```

Use a thread-safe allocator when sharing the store. Keep it at a stable address until all callers stop. The store copies keys, values and tags. Free get and pull results with the supplied allocator. Use deinit on batches and typed results.

```zig
const Article = struct { title: []const u8 };
const articles = cache.typed(Article, cache.Json, &m);
try articles.put("article:7", .{ .title = "Hello" }, .{});
if (try articles.get(gpa, "article:7")) |result| {
    var item = result;
    defer item.deinit();
    try writer.writeAll(item.value.title);
}
```

Replace Json with a codec providing `encode(allocator, value) ![]u8` and `decode(T, allocator, bytes) !T`. The store frees the encoded slice. The result arena owns the input and decoded data.

## Semantics

- A mutex serializes each key operation. add succeeds only without a fresh value. pull copies and removes a fresh value atomically. increment and decrement require an existing decimal i64 and preserve tags and expiry. Overflow leaves the value intact.
- `getMany` returns results in input order, including null misses. `putMany` stops at the first failure. Batches are bounded by max_entries and commit per key. flushTag scans the bounded store under the mutex.
- TTL uses monotonic milliseconds. Zero is invalid. Omit it or use forever for entries without expiry. Reads clean up expired entries lazily. Successful reads and writes move entries to the recent end of the LRU list. has skips promotion.
- stats counts resident entries, payload bytes, hits, misses and capacity evictions. The byte budget covers keys, values and tags. Allow additional space for indexing, allocator overhead and temporary replacements. Keys take 1–1024 bytes. Each entry supports at most 16 tags of 1–256 bytes.
- Oversize writes fail with TooLarge. max_evictions limits work on a write (default 64). EvictionLimit preserves existing entries. Callers own batch and serialization memory outside the resident budget.

Run `zig build test-cache` for [examples and failure checks](../tests/cache.zig).

## Loading and refresh

```zig
const bytes = try m.remember(gpa, "title", .{
    .entry = .{ .ttl_ms = 60000, .stale_ms = 5000 },
    .wait_ms = 100,
}, .{ .ptr = &source, .load = Source.load });
defer gpa.free(bytes);
```

Implement `Source.load(ptr: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8` to return an owned slice. A miss calls the loader outside the mutex. Concurrent misses wait for that key, retrying after failure. The wait is cancellable, with a 5 second default. Zero returns Busy on contention. Loader execution needs its own deadline. Never wait recursively for the same key.

With stale_ms enabled, remember serves a stale copy while a single background task refreshes. Use a thread-safe application-owned loader context. Stop submissions and call `try m.awaitRefreshes()` before freeing that context. deinit cancels and joins outstanding refreshes. Both operations require loaders to cooperate with cancellation. Ordinary get, has and pull only see fresh entries. Expiry uses the injected monotonic clock. Blocking waits use I/O deadlines.

Writes and explicit invalidation prevent older fills from repopulating the key. A synchronous caller can still receive its own loader result. A failed background load increments refresh_failures and keeps the stale value until hard expiry. Limit active loads with max_flights (64) and total waiting callers with max_waiters (256). Admission errors propagate. The loader's temporary allocation is outside the resident byte budget.

## Local locks

```zig
var locks = try cache.LocalLocks.init(gpa, io, services.Clock.system(io), 128);
defer locks.deinit();
const owner = try locks.acquire("publish", 10000, 100);
try locks.renew("publish", owner, 10000);
try locks.release("publish", owner);
```

Acquisition accepts a lease duration and maximum wait in milliseconds. Zero wait requests immediate acquisition. Limit counts distinct active keys. Expired leases can be reclaimed under capacity pressure. Failed renewal or release returns LostLock when ownership has moved or expired. Use cleanup on error paths. A fencing token increases only within this lock manager's lifetime. Protected resources must compare tokens to reject late writes. Coordination here is process-local.

## SQL locks

Run `cache.SqlLocks.schema` through `db.migrate` once, using a migration ID ordered with the application's other migrations. Create `cache.SqlLocks{ .io = io, .conn = conn }` on a dedicated autocommit connection. Use acquire, renew and release as above. Each caller needs exclusive use of its connection. Active transactions are rejected.

The database supplies time. Acquisition conditionally advances a persistent fence under a transaction. Release preserves the row and its counter. Use a bounded set of resource names. Never clear these rows while relying on fence ordering. The contention wait limits retries. Set database connection and statement timeouts separately. A failed commit has an uncertain outcome and grants no permission to proceed. If it was applied, the lease blocks other callers until it expires.

Run `zig build test-cache -Dlive-cache=true` with the database test variables to repeat SQLite, PostgreSQL and MySQL lock checks in isolated namespaces.
