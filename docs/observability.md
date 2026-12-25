# Observability

Bazig gives three signals, all opt-in and all local to the process: access logs, health checks and Prometheus metrics. Tracing is not included.

| Signal | Turn it on | Read it with | Guide |
| --- | --- | --- | --- |
| Access log | `config.access_log = bazig.RequestLog.stderr` | `journalctl -u NAME`, any JSON log shipper | [development](development.md#test-without-a-socket) |
| Health | Call `svc.health.live` and `svc.health.respond` from your handlers | Load balancer, `NAME health` | [services](services.md#health-and-diagnostics) |
| Metrics | `BAZIG_METRICS_ADDR=127.0.0.1:9090` | Prometheus scrape | [metrics](metrics.md) |

## Access log

Each routed request writes one JSON object: request ID, method, route pattern, status, dispatch time in microseconds and a `correlation_id` that follows the request into queue jobs and events. When a handler returns an error, an `error` field holds its name. Timing excludes reading the request, and requests rejected before dispatch have no record. Under systemd the records land in the journal; ship them from there. The `X-Request-Id` response header carries the same ID, so quote it in a bug report and grep for it.

## Health

Expose `/health/live` (the process answers) and `/health/ready` (critical checks pass) from your own routes, as Journal does. Point the load balancer at readiness, which returns 503 when the database is down and discloses only the overall state. `queue.workers.Health` and `scheduler.Engine.health` are ready-made checks for worker processes.

## Metrics

Metrics are served on a separate listener, off the application port, because behind a proxy every request looks local and an allowlist on the main port would expose them. Keep the listener on loopback or a private network.

```yaml
# prometheus.yml
scrape_configs:
  - job_name: bazig
    static_configs:
      - targets: ["127.0.0.1:9090"]
```

Useful queries:

| Question | PromQL |
| --- | --- |
| Request rate by route | `sum by (route) (rate(bazig_http_requests_total[5m]))` |
| 5xx ratio | `sum(rate(bazig_http_requests_total{status=~"5.."}[5m])) / sum(rate(bazig_http_requests_total[5m]))` |
| p99 latency by route | `histogram_quantile(0.99, sum by (route, le) (rate(bazig_http_request_duration_seconds_bucket[5m])))` |
| Pool pressure | `bazig_db_pool_connections{state="in_use"}` and `rate(bazig_db_pool_acquire_failures_total[5m])` |
| Failing jobs | `increase(bazig_queue_job_outcomes_total{outcome=~"failed|quarantined"}[1h])` |
| Open streams | `sum(bazig_sse_streams)` |

Metrics are process-local. A queue worker is a separate process, so give it its own registry and its own scrape target. The listener handles one scrape connection at a time and has no authentication or TLS.

## OpenTelemetry

There is no OTLP exporter and no span API. Spans, `traceparent` propagation, sampling and a bounded retrying batch queue are concurrency work for after 1.0. To reach an OpenTelemetry backend today, run a collector with the Prometheus receiver and scrape the metrics listener; logs go through the collector's `filelog` receiver or the journal. The Prometheus-receiver path has not been tested here.

## Alerts worth having

- Readiness failing for two minutes.
- 5xx ratio above 1% for five minutes.
- `bazig_db_pool_acquire_failures_total` increasing: the pool is exhausted, or the database is slow.
- `bazig_queue_depth{state="failed"}` above zero.
- Process memory growing linearly over days. The one-hour soak on `examples/services` grew about 4 MiB. Shorter loads of hundreds of thousands of reads, writes, uploads, streams and connections on SQLite and PostgreSQL, and of Redis messages, each stayed within 32 KiB of heap once warm, so no request leaks. The cause is still open, so watch your own curve.
