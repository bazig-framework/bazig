# Events

`bazig_events` binds an event type to an explicit list of listeners. A synchronous listener implements `handle(self, event) !void`. A queued listener registers a [job](queue.md) with the event as Payload.

```zig
const Published = struct { article_id: u64 };
const bus = events.Bus(Published){ .listeners = &.{
    .sync(&audit, .{}),
    .queued(Jobs, NotifySubscribers, &queue_store, .{ .queue = "notify" }),
    .sync(&invalidate, .{ .after_commit = true }),
} };
var tx = try events.Transaction.begin(conn, gpa, .{});
defer tx.deinit();
try publish(conn, article_id);
try bus.emit(.{ .article_id = article_id }, &tx);
const outcome = try tx.commit();
if (outcome.first_error) |err| reportAfterCommit(err);
```

Listeners run in registration order. Immediate errors propagate and stop dispatch. For best effort, set `best_effort` to a function receiving the listener pointer and error. It reports the error and dispatch continues. Immediate external effects cannot be undone by SQL rollback. Pass null instead of a transaction for immediate dispatch outside a transaction.

Transaction owns the database transaction and JSON snapshots of deferred events. Borrowed targets must outlive commit or rollback. Each snapshot is decoded for its callback and released on return. The default limits cover 128 callbacks and 1 MiB of stored snapshots plus transient JSON work. Use a bounded allocator to cap temporary memory. Use nest, rollbackNested and releaseNested for up to 16 levels of savepoints. Rollback discards the corresponding callbacks. Commit requires all levels closed.

A successful commit returns an Outcome even when a deferred listener fails. All callbacks run and the outcome records the first unhandled error and failure count. Post-commit callbacks only survive while the process lives. Use queued listeners for durable delivery.

## Independent destinations

Use a queue.Sql on the same connection for direct transactional dispatch. Each queued listener gets its own record and retries independently. A different connection or nontransactional backend is rejected inside a transaction.

For an independent destination, bind `var pending = try events.Outbox.init(queue_store, "mail");` as the queued listener backend. The application transaction inserts one record in the reserved queue `outbox.mail`. Keep ordinary workers off this queue. A relay calls `try pending.relay(&destination, .{ .queue = "mail" }, 30000)` on a dedicated autocommit connection until it returns false. The destination must implement push(message, options). Relay failure uses the queue retry and failure policy. Inspect backlog() and the underlying failed count. Delivery can repeat if the process stops between acceptance and acknowledgement. Include an idempotency key in the event payload.

`bus.emitCorrelated(event, tx, correlation_id)` stores the ID with each queued listener's job. In tests, register `events.Fake(Event).init(gpa, capacity).listener(.{})` and use `expectEmitted(n)`, `expectNotEmitted()` and `countWhere(context, pred)` over JSON copies of the events.

To push events to browsers, give a synchronous listener the [SSE stream handles](http.md#server-sent-events) the application keeps, and call `stream.send` in its `handle`. Use `after_commit` so clients only see committed changes. For other processes, publish to Redis and fan out from a [subscriber](redis.md#publish-and-subscribe).

Run `zig build test-events` or `zig build test-events -Dlive-events=true` with database test variables. [Tests](../tests/events.zig) exercise rollback, ordering, allocation failures and relay recovery.
