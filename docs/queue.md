# Queues

`bazig_queue` runs typed jobs inline, records them in tests or persists them through a borrowed `bazig_db.Conn`.

```zig
const Publish = struct {
    pub const id = "article.publish";
    pub const version = 1;
    pub const Payload = struct { article_id: u64 };

    pub fn handle(ctx: *queue.Context, value: Payload) !void {
        try ctx.state(Articles).publish(value.article_id);
    }
};
const Jobs = queue.Registry(.{Publish});

var q = queue.Sql{
    .conn = conn,
    .gpa = gpa,
    .io = io,
    .clock = services.Clock.system(io),
};
try Jobs.dispatch(&q, Publish, .{ .article_id = 42 }, .{
    .queue = "media",
    .delay_ms = 1000,
    .unique = .{ .key = "42", .ttl_ms = 60000 },
});
```

Run `queue.Sql.schema` through db.migrate before dispatch. Use a distinct ordered migration ID if combining application migrations. Queue names and stable job IDs take 1–96 lowercase letters, digits, underscores, hyphens or dots. Payload structs can contain scalars, arrays, optional fields and slices. Keep request pointers out of jobs. JSON is the default. A job may declare Codec with encode and decode following the [cache codec contract](cache.md). Dispatch borrows input through serialization and stores a copy. Use a bounded caller allocator for encoding. The SQL backend accepts up to max_payload_bytes, capped at 65535 for portable BLOB storage.

## Execution

```zig
if (try q.reserve("media", 30000)) |reserved| {
    var lease = reserved;
    defer lease.deinit();
    var context = queue.Context{
        .io = io, .allocator = scratch, .ptr = &articles,
        .attempt = lease.attempt,
    };
    Jobs.run(&context, lease.message) catch |err| {
        const reason: queue.Sql.Failure = switch (err) {
            error.UnknownJob, error.UnknownVersion, error.InvalidPayload => .quarantine,
            else => .retry,
        };
        try q.fail(&lease, reason, @errorName(err));
        return err;
    };
    try q.ack(&lease);
}
```

The context borrows application state. Decoded slices expire on return. Jobs.sync takes context, job type and payload directly. Optional before(ctx) and after(ctx) hooks return !void. failed(ctx, err) returns void on handler failure. Fake.init(allocator, capacity, max_bytes) records owned messages and options on one thread until deinit. count(Job, queue_name) filters dispatches. Set failure to inject an error. The fake records scheduling options without running a scheduler.

## Delivery and recovery

Use one connection per concurrent caller. Dispatch on an active application transaction to commit or roll back with it. Ordinary dispatch writes one row. Unique dispatch uses a transaction or savepoint. Keys are scoped to queue and job ID until their TTL expires. Avoid the internal savepoint name bazig_unique_dispatch. Unique dispatch suppresses duplicates during that window. Use [locks](cache.md) separately for overlap control.

Reservation requires autocommit and chooses eligible rows by ready time then ID. The conditional update changes a random lease token, so competing consumers cannot both own a row. ReservationLimit bounds one call to 32 contested or exhausted candidates. Retry polling after this error. Keep worker wall clocks synchronized. Acknowledgement and failure require an unexpired token. A lost lease can lead to repeated execution. Handlers must tolerate at-least-once delivery.

Inside the database transaction protecting an effect, call `try q.beginEffect(key)`. Apply the change only on true. Rollback also removes the marker. Use a globally unique effect key and retain its marker as long as replays are possible. External effects require destination-side idempotency.

Retry uses capped exponential delay with jitter. A final abandoned attempt becomes LeaseExpired on the next reservation scan. Permanent failure and quarantine both retain the job for explicit recovery. pending includes delayed and leased jobs. failed counts retained failures. inspect(id) returns owned metadata, which requires deinit. Pass only non-sensitive error identifiers to fail. Payloads stay in the database. Restrict access and set a retention policy. Use retry(id), retryAll(queue_name), forget(id) and prune(before_ms) to manage failures. Prune also removes expired uniqueness keys.

Run `zig build test-queue` offline and `zig build test-queue -Dlive-queue=true` with the database variables for isolated PostgreSQL and MySQL tests. See [queue contracts](../tests/queue.zig).

## Workers

Apply `queue.workers.schema` after queue.Sql.schema. Each worker borrows an exclusive connection, a distinct worker name, queue names and application state. The worker owns its execution buffer. Keep the worker at a stable address until run returns.

```zig
var worker = try queue.Worker(Jobs).init(q, &articles, .{
    .name = "publisher-1",
    .queues = &.{ .{ .name = "media", .weight = 2 }, .{ .name = "default" } },
    .timeout_ms = 30000,
    .lease_ms = 60000,
});
defer worker.deinit();
try worker.command(args, writer);
```

Pass the application arguments after the executable name. Use queue:work with --once, --stop-when-empty, --max-jobs=N or --max-time=N (seconds). queue:restart increments a shared generation observed between jobs. queue:status reports the configured worker and lanes. An external supervisor starts replacement processes. Use worker.stop() from another task for graceful draining. Time limits apply at job boundaries.

Weighted round-robin skips empty lanes. A worker reserves one job at a time and reuses its execution buffer after the handler returns. The buffer covers decoded payloads and allocations through the supplied context. Lease data, application state and SQL connections have independent lifetimes. Deadlines request cooperative I/O cancellation and join the handler. A CPU loop must call checkCancel. Keep the lease longer than execution plus cleanup. Uncaught panics require process supervision.

Unknown job versions and malformed messages go straight to quarantine. Override other failures with config.classify. A failed acknowledgement leaves recovery to the lease. Check running and heartbeat together when evaluating worker health. Heartbeats update between jobs. Allow for the longest job and polling interval.

`queue.workers.Health{ .q = probe, .worker = "publisher-1", .stale_ms = 90000, .queues = &.{ "media", "outbox.mail" }, .max_age_ms = 60000 }` is a [health check](services.md#health-and-diagnostics). It reports down when the worker row is missing or its heartbeat is older than `stale_ms`. It reports degraded when a listed queue's oldest waiting job exceeds `max_age_ms` or its pending count exceeds `max_pending`. It compares wall clocks across hosts. Give it its own connection. `Config.observe` receives a `JobLog` per recorded attempt, with type, queue, attempt, correlation ID, outcome, error name, duration and peak execution bytes. Set `Config.metrics` to a `bazig.metrics.Registry` to count completed, retry, failed and quarantined attempts; `queue.workers.refreshDepth` sets pending and failed gauges from a scrape-time collector. See [metrics](metrics.md#wire-pools-workers-and-queue-depth).

In tests, `queue.Fake` offers `expectPushed(Job, queue_or_null, n)`, `expectNotPushed(Job)` and `countWhere(Job, queue_or_null, context, pred)`, which decodes each payload for `pred(context, payload)`.

### Concurrency and middleware

Pass stable worker pointers to `Worker.runAll(&.{ &one, &two }, options)`. Supply 1–64 workers with separate connections and names. Each worker owns one scratch buffer. Job and time limits apply to each worker. A worker loop error requests that peers drain before returning the error. Use the same I/O runtime for the group. Process isolation and restarts belong to the external supervisor.

Set config.middleware to a slice of `queue.workers.Middleware.init(&instance)` values. Keep instances alive for the whole run. Implement enter(ctx, message) returning !bool and leave(ctx, message, failure) returning void. A successful enter allows the next layer. False skips and acknowledges the job. Errors follow the retry policy. Entered layers unwind in reverse order. Context fields include job_id, queue_name and attempt. The context and message expire when execution ends.

Use `queue.workers.Gate` as a shared process-local middleware with a clock, optional no_overlap, a limit per window_ms and max_failures before cooldown_ms. Its middleware() returns a borrowed handle. Inspect accepted and failed counters after draining. For cross-process overlap, acquire an owner-checked [lease](cache.md) in your own middleware and release it in leave.

### Chains and batches

Apply `queue.Flow.schema` after the worker migration. Start a group with `flow.start(.chain, name, messages, callback)` or `.batch` on `queue.Flow{ .q = q }`. Pass 1–1000 encoded queue.Message values with stable IDs and versions. A callback is another optional message. Use an autocommit connection. Creation inserts the group and jobs transactionally.

Chain members run one at a time. Success releases the next member. A terminal failure stops the chain. Batch members are eligible together. Their callback becomes eligible once every member succeeds or fails. Callbacks are ordinary jobs and can repeat. progress(id) reports totals, completion, failure and cancellation independently of callback execution. A manually retried terminal member runs independently of its original group.

Acknowledgement or final failure updates progress in the same transaction. Cancellation removes pending members and suppresses an unreleased callback. Already running work can finish. Keep group records for inspection. The application owns their retention.

Run `zig build test-worker-recovery` to start a worker that exits during a handler, then start a second process against the same temporary SQLite database with the test clock advanced past expiry. The second process must reclaim the first step and finish the chain in order.
