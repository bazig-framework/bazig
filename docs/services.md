# Application services

The [services example](#services-example) combines the service modules in one application.

Import `dep.module("bazig_services")` as `bazig_services`. This optional module needs no database or HTTP server. Run `zig build test-services` for [executable examples](../tests/services.zig) including HTTP, concurrency, startup failure and OOM.

## Register a service

```zig
const svc = @import("bazig_services");
const App = svc.Registry(struct {
    primary: svc.Service(Store),
    media: svc.Service(Store),
});

var services: App = undefined;
try services.start(svc.Runtime.init(gpa, io), .{
    .primary = .{ .config = primary_config, .is_default = true },
    .media = .{ .config = media_config, .lazy = true },
});
defer services.deinit();
try app.provide(&services);
```

A Store defines Config, `init(runtime, config) !Store` and `deinit(self: *Store) void`. A config struct can supply `validate(self) !void`. Registration validates every config before opening any service. Initialization owns partial-failure cleanup. The registry tears down successfully opened instances in reverse order.

Declare dependencies as a public Dependencies struct of pointers named after earlier fields, for example `pub const Dependencies = struct { media: *Store };`. The initializer then receives a third argument of this type. Zig checks names, types and order. Dependencies open first, including lazy ones. Use these parameters inside init. Re-entering the registry while initializing would deadlock.

The caller keeps the registry at its final address from start until all workers stop. It owns instances inline. Config values are copied, referenced storage is borrowed. Lazy initialization serializes first opens. A failed lazy open can retry. Subsequent lookups of ready instances are lock-free. Shared services and the allocator must be thread-safe.

```zig
const services = try ctx.service(App);
const primary = try services.default(Store);
const media = try services.get(.media);
const selected = try services.named(Store, name);
```

CLI and worker code can use the same registry directly. Only explicit defaults count. Duplicate defaults fail startup. Missing defaults and unavailable names return NoDefault and UnknownService.

## Time and temporary memory

Use `runtime.clock.wallMs()` for Unix milliseconds and `monotonicMs()` for elapsed durations. For distributed leases use the coordinating database clock. Replace the clock with `fake.clock()` from a stable `svc.FakeClock.init(wall_ms)` in tests. Advance milliseconds with `try fake.advance(ms)` or adjust only wall time with `fake.setWall(ms)` between steps.

`svc.Limits.fromEnv(&env)` accepts the map from `bazig.Config.loadEnv`. The initial defaults are one concurrent execution and 64 KiB of scratch per execution. Override with BAZIG_CONCURRENCY and BAZIG_EXECUTION_BYTES, or pass typed settings. Zero or an unrepresentable combined size is rejected.

Create one `svc.Execution.init(gpa, limits)` per active worker and defer deinit. Borrow `allocator()` at a stable address. Overflow returns OutOfMemory. Reset after each task invalidates all scratch allocations. Long-lived values need a separate owner.

## Health and diagnostics

A check is any `*T` with `pub fn health(self: *T, io: std.Io, detail: *std.Io.Writer) !svc.health.State`. Wrap it with `svc.health.Check.of("db", T, &probe, .{ .critical = true, .timeout_ms = 2000 })`. `svc.health.run(io, clock, &checks, &outcomes)` runs the checks in order. Each runs in its own concurrent task with its own deadline and writes at most 128 bytes of detail into the caller's `Outcome`. An error or timeout reports `down` with the error name. The report is `down` when a critical check is down, `degraded` when an optional check is down or any check is degraded, and `ok` otherwise. `report.ready()` is false only when it is down. At most 32 checks run per report. A check that ignores cancellation delays the report. Give each check a connection no other task uses while it runs.

- `svc.health.command(io, clock, &checks, args, out)` handles `health` (one `status=` line, then one line per check with a JSON-quoted detail) and `health --json`. It returns `error.Unhealthy` after writing a down report, so the process exit fails.
- HTTP adapters are opt-in. Call `svc.health.live(ctx)` and `svc.health.respond(ctx, report, .status)` from your own handlers. Responses are uncacheable, and readiness returns 503 when down. `.status` discloses only the overall state. Use `.checks` (names and states) or `.details` only behind your own authorization.
- `queue.workers.Health` and `scheduler.Engine.health` are ready-made checks. See [queue](queue.md#workers) and [scheduler](scheduler.md#history-and-status).
- `svc.redacted(config)` formats configuration as JSON for diagnostics. Fields whose names contain password, secret, token, key, credential, auth, private, cookie, signature or dsn print `"[redacted]"`. URL passwords are masked in every string, function and opaque pointers are omitted, and unions print their tag.

## Correlation

`svc.correlation.valid(id)` accepts 1–64 ASCII letters, digits, `.`, `_`, `:` or `-`. Every request has `ctx.correlation_id`, which is 24 random hex characters and also appears in `RequestLog.correlation_id`. With `Config.adopt_correlation`, a valid inbound `X-Correlation-ID` is used instead. Enable that only behind a proxy that sets or strips the header. Pass the ID on through `queue.Options.correlation_id` (stored with the job and exposed as `queue.Context.correlation_id`), `Bus.emitCorrelated`, outbox relays (forwarded automatically), and the mail `Envelope.correlation_id` (written as `X-Correlation-ID`). Queued mail takes the job's ID automatically. Worker `Config.observe` receives a `JobLog` and scheduler `Config.observe` receives a `TaskLog` after each recorded run. Both have a `stderr` JSON emitter. Payloads never appear in them. Flow members and notification channel deliveries carry no ID yet. Full tracing and OpenTelemetry export are deferred.

## Services example

[examples/services](../examples/services) shows the full flow on SQLite and the local filesystem. Its core flow needs no external service. Setting `DB_URL` (`postgres://user:password@host:5432/db`) runs the web process and every command on PostgreSQL instead; its SQL uses `$N` placeholders and `RETURNING id`, which SQLite also accepts; setting `REDIS_HOST` (with optional `REDIS_PORT`, default 6379, and `REDIS_PASSWORD`) enables the live notification badge.

1. An authorized upload records its storage key in `uploads`, then streams to storage. One transaction removes that row, checks that the file still exists under the row lock and saves the asset with its processing job. If the transaction rolls back, maintenance can retry cleanup. If the file arrives after maintenance removed the row, the uploader restores the row for the next run. The first insert does not wait for a disk flush. A power cut can therefore leave a stray file. Local storage does not wait for a disk flush either, so a power cut just after an upload can also lose the file of a saved asset.
2. The media worker hashes the stored object in a stream, records the digest and drops cached reads.
3. Publishing emits `Published` in the same transaction. Cached reads are invalidated after commit. A queued listener reads subscribers in pages within the worker memory budget. It commits one inbox job and one mail job per subscriber together with a deduplication marker. Redis notifications on `services:notifications` are best effort after commit.
4. The notification worker delivers to the inbox once and through mail. A lost SMTP reply can [repeat a mail](mail.md#retries-and-duplicates).
5. With Redis configured, the web process runs a `redis.Subscriber` task and forwards messages to its SSE route `/notifications/stream`; `/` shows a live badge fed by `EventSource`. The queue worker is a separate process, so the badge proves worker → Redis → web process → Chromium.
6. The scheduler runs hourly retention for notifications and failed jobs. It also deletes files whose upload started over 24 hours ago and never saved an asset. An upload that takes longer fails with `error.UploadExpired`. Competing schedulers run each occurrence once.

The request's correlation ID follows the work into every job log. Run it with separate processes:

```sh
zig build services -- migrate
zig build services -- seed
ADMIN_TOKEN=$(openssl rand -hex 16) APP_ENV=development zig build services
curl -H "Authorization: Bearer $ADMIN_TOKEN" -F asset=@cover.jpg http://127.0.0.1:PORT/articles/1/assets
zig build services -- queue:work --stop-when-empty
curl -X POST -H "Authorization: Bearer $ADMIN_TOKEN" http://127.0.0.1:PORT/articles/1/publish
zig build services -- queue:work --stop-when-empty
zig build services -- notify:work --stop-when-empty
zig build services -- inbox 7
```

Mail prints to standard output unless `MAIL_HOST` names an SMTP server. Mailpit on port 1025 works locally. Upload and publish routes stay disabled until `ADMIN_TOKEN` holds at least 32 characters. Other commands are `queue:status`, `queue:failed`, `queue:retry ID`, `schedule:run|work|list|status` and `health [--json]`. `GET /health/live` and `GET /health/ready` serve health over HTTP. `zig build test-services-example` covers the full flow. It also interrupts a worker and recovers its lease, then inspects and retries a failed job. `python tests/services_browser.py -v` checks the two-process live badge in Chromium; it uses `BAZIG_TEST_REDIS_PORT` (and optional `BAZIG_TEST_REDIS_HOST`, `BAZIG_TEST_REDIS_PASSWORD`) or starts a local `redis-server` and skips without Redis or Chromium.

`zig build bench-services -Doptimize=fast` measures each module against a hand-written baseline. It also measures HTTP latency while a worker drains jobs on the same SQLite file. Redis has no benchmark yet. Results are in [services performance](engineering/services-performance.md).

## Typed API and generated client

The services HTTP routes are declared as [typed contracts](contracts.md) in [examples/services/contracts.zig](../examples/services/contracts.zig): `getArticle`, `createArticle` (JSON validation), `uploadAsset` (multipart with an optional caption and 202 Accepted asynchronous processing), and `publishArticle` (202 Accepted queued notifications). Responses use RFC 9457 Problem Details for validation, missing resources, missing files and the admin bearer token. The admin token stays a simple shared secret for this worker-oriented example; it is not an Identity user account.

The framework host tools export [openapi.json](../examples/services/openapi.json) and the generated Fetch client [client.ts](../examples/services/client.ts) from the same declarations:

```sh
zig build services-openapi services-client              # regenerate
zig build services-openapi-check services-client-check  # CI freshness check
python tests/services_client.py -v                      # strict TypeScript + live journey
```

`test-services-example` also renders both snapshots and fails when they differ. `tests/services_client.py` type-checks the client with strict flags, starts the real binary, and exercises validation, unauthorized and not-found Problem Details, 201 creation, 202 upload and publication, and typed reads through the generated calls. Uploads still stream to storage and queue processing; publishing still queues subscriber fan-out in the same transaction.
