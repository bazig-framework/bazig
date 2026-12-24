# Redis

`bazig_redis` uses the database transport and bounded pool. No SQL driver is required.

```zig
var pool = try redis.Pool.init(gpa, io, .{
    .host = host,
    .port = 6379,
    .password = password,
    .protocol = .resp3,
    .ssl_mode = .verify_full,
}, .{ .size = 8, .acquire_timeout_ms = 500 });
defer pool.deinit();
var c = try pool.acquire();
defer pool.release(c);
try c.set("title", "Hello", 60000);
if (try c.get(gpa, "title")) |value| {
    defer gpa.free(value);
    try writer.writeAll(value);
}
```

Keep config strings, allocator and I/O alive until the pool closes. Use one borrower per connection. Join callers before teardown. With `open` use `close` directly. Keep passwords outside source control. Defaults use RESP2 and plaintext loopback. Use verify_full for remote connections. The require mode encrypts without certificate verification and is intended for isolated self-signed fixtures.

## Commands

- command takes an array of binary strings. pipeline and transaction take arrays of commands. eval accepts script, keys and arguments separately. Deinit each Reply. All nested values borrow the reply arena. A map contains alternating keys and values.
- Server errors are failure values. Inspect each pipeline and transaction element. The transaction helper waits for MULTI acceptance and allows a subset of stateless commands. [Redis transactions](https://redis.io/docs/latest/develop/using-commands/transactions/) can return individual command failures after EXEC. Unknown raw commands mark a connection for disposal when released.
- An I/O, parser or deadline failure discards the connection. A subsequent pool acquisition can reconnect. No implicit replay occurs. A timeout can leave a write's outcome unknown. timeout_ms defaults to 5000 per connect or exchange. Pool exhaustion has a separate acquisition timeout.
- [RESP](https://redis.io/docs/latest/develop/reference/protocol-spec/) limits apply to a whole exchange. Defaults allow 4 MiB requests, 8 MiB responses, 65536 parsed items, depth 32, 4096 byte scalar lines and 256 commands. Budget separately for parsed values and arena overhead. Streaming RESP3 frames and attributes are unsupported. RESP3 push messages read as arrays.

Run `zig build test-redis` offline. Use `python3 tests/redis.py /path/to/redis-server` with OpenSSL and a TLS-enabled Redis for a temporary local fixture. It binds to loopback, generates credentials and a certificate, disables persistence and cleans up on exit.

## Fail every exchange

Give a pool the faults of a [failure sweep](development.md#fail-every-database-call) to fail each command, pipeline and transaction in turn:

```zig
c.pool = try redis.Pool.init(gpa, io, cfg, .{ .size = 1, .faults = faults });
```

| Fault | What the caller sees | What Redis did |
| --- | --- | --- |
| `busy` | A `BUSY` failure value for each command, or `error.TransactionRejected` | Nothing |
| `dropped`, `crash` | `error.EndOfStream`, and the connection is closed | Nothing |
| `reply_lost` | `error.Timeout`, and the connection is closed | Applied the commands |

`busy` is a reply, not an error, so code that ignores `reply.value` misses it. Sweeps need a running Redis and do not fail connecting or subscribers. After a crash, leases stay until they expire.

## Publish and subscribe

`redis.Subscriber` holds a dedicated connection in subscribe mode. Run `next` in a task of its own; it waits without a deadline and skips replies other than messages. Cancel the task to stop. After any failure, including cancellation, the connection is closed and `next` returns `error.Disconnected`: open a new subscriber to resume. Messages published while no subscriber is connected are lost, so pair this with a replay source if clients must not miss any.

```zig
var sub = try redis.Subscriber.open(gpa, io, cfg, &.{"notices"});
defer sub.deinit();
while (true) {
    var message = try sub.next(gpa);
    defer message.deinit();
    hub.broadcast(message.payload); // for example, to SSE streams
}
```

Publish from any connection with `conn.command(gpa, &.{ "PUBLISH", "notices", payload })`. The reply's integer counts the subscribers that received it.

## Shared cache

```zig
var store = try redis.Store.init(&pool, "articles");
const titles = cache.typed([]const u8, cache.Json, &store);
try titles.put("latest", "A new post", .{ .ttl_ms = 60000 });
const locks = store.locks();
const owner = try locks.acquire("publish", 30000, 100);
try locks.release("publish", owner);
```

Store borrows the pool and a 1–128 byte prefix without colons. Reserve this namespace for Bazig. get, put, add, has, forget, pull, forever, many, putMany, increment, decrement and remember follow the [memory store](cache.md) ownership model. many uses MGET. putMany commits per key. pull requires GETDEL. The pool's command count bounds batches. Tags and stale windows return UnsupportedCapability on this adapter. Storage and script errors propagate.

A cache miss in remember acquires a cross-process lease, checks again and runs the loader without holding a pool connection. Set fill_lease_ms beyond the loader deadline (default lease 30 seconds). Publishing checks ownership and preserves intervening writes. forget also cancels a pending fill. A late loader receives LostLock. Redis decides expiry.

When the reply to a lease request is lost, the store releases the lease before it returns the error, so one lost reply does not block other readers of that key. If that release fails too, or the process dies, the lease lasts until it expires.

Redis locks compare a random 128-bit owner in a server-side script on renewal and release. Tokens are opaque and provide no fencing order. Use SQL leases when a protected resource requires persistent fencing. A failover or eviction can lose Redis keys. Treat loss of ownership or an uncertain operation as a failure. The wait bounds contention retries, with pool and command deadlines applying independently.
