# Metrics

Bazig can expose opt-in Prometheus text metrics on a separate HTTP listener. Metrics are off by default and do not add a route to the application port.

## Enable

Set `BAZIG_METRICS_ADDR`:

- `true`, `1` or `on` listens on `127.0.0.1:9090`.
- A literal address such as `127.0.0.1:9090`, `0.0.0.0:9100` or `[::1]:9090` listens there.
- Unset, empty, `false`, `0` or `off` keeps metrics off.
- A metrics port equal to the application port fails with `error.InvalidMetricsAddr`.

`Config.metrics_addr` holds the typed address. `Config.metrics` optionally points to a caller-owned `bazig.metrics.Registry` that outlives the server, pools, workers and collectors. When `metrics_addr` is configured and `Config.metrics` is null, the server owns a registry for HTTP and SSE metrics and frees it in `server.deinit()`.

```zig
var registry = bazig.metrics.Registry.init(init.gpa, init.io);
defer registry.deinit();
var config = try bazig.Config.fromEnv(&env);
if (config.metrics_addr != null) config.metrics = &registry;

var pool = try sqlite.Pool.init(gpa, io, path, .{
    .size = config.workers,
    .name = "main",
    .metrics = config.metrics,
});
defer pool.deinit();

var worker = try queue.Worker(Jobs).init(q, state, .{
    .name = "worker-1",
    .metrics = config.metrics,
});
defer worker.deinit();
```

The metrics listener answers only `GET /metrics` with `Content-Type: text/plain; version=0.0.4; charset=utf-8`. Other paths return 404 and other methods return 405. The main application port has no metrics route. Keep the listener on loopback or behind a private network: it has no authentication, and an IP allowlist on the reverse-proxied main port would not protect it.

## Families

| Metric | Type | Labels | Source |
| --- | --- | --- | --- |
| `bazig_http_requests_total` | counter | `method`, `route`, `status` | Completed requests, timed like the access log. |
| `bazig_http_request_duration_seconds` | histogram | `route` | Request dispatch duration. |
| `bazig_db_queries_total` | counter | `dialect`, `operation`, `result` | `query` and `exec` calls, with `result="ok"` or `"error"`. |
| `bazig_db_query_duration_seconds` | histogram | `dialect`, `operation` | `query` and `exec` duration; `script`, transactions and helpers are excluded. |
| `bazig_db_pool_connections` | gauge | `pool`, `state` | `open`, `idle` and `in_use` connections in `sqlite.Pool` and `bazig_db.Pool` (PostgreSQL, MySQL, Redis). |
| `bazig_db_pool_acquire_duration_seconds` | histogram | `pool` | Time to borrow or open a connection, including waiting. |
| `bazig_db_pool_acquire_failures_total` | counter | `pool` | Failed acquire attempts, including `PoolExhausted`. |
| `bazig_queue_depth` | gauge | `queue`, `state` | Waiting (`pending`) and permanently failed (`failed`) jobs, when refreshed by a collector. |
| `bazig_queue_job_outcomes_total` | counter | `queue`, `job_type`, `outcome` | Worker attempts with `completed`, `retry`, `failed` or `quarantined`. Unknown job types are labeled `-`. |
| `bazig_sse_streams` | gauge | `route` | Current open Server-Sent Event streams. |
| `bazig_websocket_connections` | gauge | `route` | Current open WebSocket connections. |

`route` labels always use the registered route name, or the route pattern when a route is unnamed. Unmatched requests and method mismatches use `route="-"`; raw paths with parameters never become labels. SSE and WebSocket routes use their registered name, or their pattern when unnamed.

Histogram buckets are `0.001`, `0.0025`, `0.005`, `0.01`, `0.025`, `0.05`, `0.1`, `0.25`, `0.5`, `1`, `2.5`, `5` and `10` seconds, plus `+Inf`.

## Wire pools, workers and queue depth

Pass the same registry to `Config.metrics`, pool `Options` (`name` and `metrics`), and `queue.workers.Config.metrics`. The SQLite starter adapter forwards `bazig_db.PoolOptions.name` and `.metrics` to `sqlite.Pool`. `queue.workers.Worker` records `bazig_queue_job_outcomes_total` after each attempt.

Queue depth is a scrape-time gauge. Add a collector that borrows a pooled connection and calls `queue.workers.refreshDepth`:

```zig
const State = struct { pool: sqlite.Pool, gpa: std.mem.Allocator, io: std.Io, clock: services.Clock };

fn collectQueue(ptr: *anyopaque, registry: *bazig.metrics.Registry) void {
    const state: *State = @ptrCast(@alignCast(ptr));
    const conn = state.pool.acquire() catch return;
    defer state.pool.release(conn);
    const q = queue.Sql{ .conn = conn.db(), .gpa = state.gpa, .io = state.io, .clock = state.clock };
    queue.workers.refreshDepth(registry, q, &.{ "media", "events", "notify" });
}
```

```zig
if (config.metrics) |registry| try registry.addCollector(&state, collectQueue);
```

Up to `bazig.metrics.max_collectors` (8) callbacks run before each render. Each callback must be fast, non-blocking and must not call `render`. A collector that borrows an application pool connection waits when the pool is busy; the listener cancels that scrape after `request_ms`. Failed queries leave the previous gauge values unchanged. The callback and its pointer must outlive the registry.

## Limits and manual rendering

`registry.render(gpa)` refreshes collectors and returns the complete Prometheus text as a caller-owned slice. It uses the registry's allocator for label keys and the passed allocator for the output.

- The registry keeps at most `bazig.metrics.max_series` (1024) series across all families. New label sets past the cap are dropped; existing series keep counting.
- Recording is best-effort: allocation failure drops a sample instead of failing a request or job.
- One `Registry` is thread-safe and has one mutex. Label slices are copied; the caller's slices are borrowed only during the call.
- The metrics listener handles one scrape connection at a time; `request_ms` cancels a stalled client.

Request and correlation IDs already flow through requests, jobs and events through `ctx.correlation_id`, `queue.Options.correlation_id` and `Bus.emitCorrelated`; see [application services](services.md#correlation). They are not metric labels. OpenTelemetry export stays deferred.

## Example and tests

`examples/services` enables the registry when `BAZIG_METRICS_ADDR` is set, passes it to its SQLite pool, and registers a queue-depth collector. `python tests/metrics.py -v` starts the real binary, requests named and unnamed routes, opens an SSE stream, scrapes the metrics port with an independent Prometheus text parser, and checks that the main port returns 404 for `/metrics`. `zig build test-metrics` covers configuration parsing, rendering, allocation failures, the listener, pools, queue workers and SSE counts.
