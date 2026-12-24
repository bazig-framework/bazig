# Scheduler

`bazig_scheduler` runs typed callbacks, registered commands and queue jobs on intervals or five-field cron expressions. One engine serves both an external timer (`schedule:run` once a minute) and a resident process (`schedule:work`). Processes that share a database run each occurrence at most once.

```zig
const scheduler = @import("bazig_scheduler");

var zoneinfo = try std.Io.Dir.openDirAbsolute(io, "/usr/share/zoneinfo", .{});
defer zoneinfo.close(io);
var paris = try scheduler.Zone.load(gpa, io, zoneinfo, "Europe/Paris");
defer paris.deinit(gpa);

const tasks = [_]scheduler.Task{
    .{ .name = "digest", .schedule = .{ .cron = try .parse("0 9 * * mon-fri") }, .zone = &paris, .action = .{ .call = sendDigest } },
    .{ .name = "cleanup", .schedule = .{ .every = .{ .minutes = 15 } }, .action = .{ .command = &.{ "cache:prune", "--expired" } } },
    .{ .name = "report", .schedule = .{ .cron = try .parse("@daily") }, .missed = .run_once, .deadline_ms = 5_000,
      .action = scheduler.Action.dispatch(Jobs, queue.Sql, BuildReport, .{ .kind = "daily" }, .{ .queue = "reports" }) },
};
var engine = try scheduler.Engine.init(gpa, io, conn, clock, &tasks, .{
    .state = &app, .queue = .of(&jobs), .commands = runCommand, .on_failure = alert,
});
defer engine.deinit();
try engine.command(args[1..], stdout); // schedule:run, schedule:work [--max-time=N], schedule:list, schedule:status
```

Run `db.migrate` with `scheduler.schema` first. The engine needs its own connection and borrows the tasks, zones and clock for its lifetime. Each run gets a `Context` with the application state, the occurrence time and an execution arena (`execution_bytes`, 64 KiB by default) that is reset afterwards. Commands go to `Config.commands`. Job actions need `Config.queue`, and `Action.dispatch` checks that it points to the named backend type. `init` rejects duplicate or invalid names, empty intervals, out-of-range catch-up, zero deadlines and actions without a handler.

## Schedules

- `.every = .{ .seconds | .minutes | .hours | .days = n }` counts from the Unix epoch, so `.days = 1` runs at UTC midnight.
- `.cron = try .parse(text)` accepts minute, hour, day of month, month and day of week fields. Each field takes `*`, lists, ranges, `/step`, `jan`–`dec` and `sun`–`sat` names, and day of week 7 for Sunday. The macros `@yearly`, `@annually`, `@monthly`, `@weekly`, `@daily`, `@midnight` and `@hourly` are also accepted. When both day fields are restricted, a day that matches either one runs, as in Vixie cron. A field that starts with `*` requires both to match. Dates that never exist, such as `0 0 30 2 *`, are rejected.

## Time zones and daylight saving

Tasks run in UTC unless `zone` points to a `Zone`. `Zone.load` reads TZif data such as `/usr/share/zoneinfo` on Linux and rejects names that could leave the directory. On Windows, ship the zone files with the application or embed them with `@embedFile` and use `Zone.parse`. After the last transition the zone uses the POSIX rule in the file footer, so slim tzdata builds work. Only `M` month/week/day rules are supported. Changes less than two days apart are not modeled.

`dst` decides what happens to local times that a change skips or repeats:

- `gap = .shift` (default) runs a skipped time after the jump at the same distance, so 02:30 runs at 03:30. `.skip` drops it.
- `fold = .first` (default) runs a repeated time once, in the earlier pass. `.both` runs it in both passes.

A shifted time that coincides with a real one runs once. Hourly or minutely cron in a daylight-saving zone runs once per wall time in a repeated hour unless `fold = .both`. Use `.every` for strictly periodic work.

## Missed runs, overlap and deadlines

Each tick looks for occurrences since the shared cursor, up to 31 days back. Only the latest can be on time:

- `.skip` (default) runs it if it is no more than `grace_ms` (60 s) late.
- `.run_once` runs it however late it is.
- `.catch_up = n` (1–100) runs up to the `n` most recent occurrences in order.

Occurrences that do not run are counted as missed. The process that advances the cursor owns the window, and a unique history row claims each occurrence. If a process stops between claiming and running, that occurrence is lost rather than repeated.

By default a task does not start while another process still runs it. The lease uses database time and lasts `deadline_ms` plus 30 s, so a crashed run blocks the task for at most that long. Skipped starts are recorded as `overlap`. Set `overlap = true` to allow concurrent runs.

`deadline_ms` (60 s) is measured on the monotonic clock. When it expires the run is cancelled at its next cancellation point and recorded as `timeout`. Callbacks run one at a time, so move long work to queue jobs. `on_failure` receives failed and timed-out runs.

## History and status

`bazig_schedule_runs` keeps one row per claimed occurrence, with its status (`running`, `ok`, `failed`, `timeout`, `overlap` or `canceled`), start and finish wall times, duration and error name. Rows older than `history_ms` (7 days) are pruned after each run. A row still marked `running` belongs to a process that stopped mid-run. `bazig_schedules` keeps per-task counters, the cursor, the lease and the last result. `engine.status(name)` returns them, and `schedule:status` prints them:

```text
task=digest runs=12 failures=1 missed=0 skipped=0 running=false last_status=ok last_error= last_duration_ms=41 last=2026-12-16T08:00:00Z
```

`schedule:list` prints each schedule, zone, action kind and next occurrence in UTC. The resident loop sleeps until the next occurrence, waking at least every `max_sleep_ms` (60 s) to notice wall-clock changes, and stops on `engine.stop()` or after `--max-time`.

`engine.health` is a [health check](services.md#health-and-diagnostics). Run it on a separate engine and connection. It reports down when a due occurrence is still unclaimed after its grace plus `max_sleep_ms`, meaning no scheduler is running. It reports degraded when a task has never started or its last run failed or timed out. `Config.observe` receives a `TaskLog` after each recorded run.

Persisted times are wall-clock Unix milliseconds from the injected `services.Clock`. Use `FakeClock` in tests to step through occurrences deterministically.
