# Services performance

`zig build bench-services -Doptimize=fast` runs [benchmarks/services.zig](../../benchmarks/services.zig) in process on SQLite and the local filesystem. Each line compares a service operation with a hand-written baseline doing the same work without the service's guarantees. Read the ratios, not the absolute times.

Measured with Zig 0.17.1 ReleaseFast. Native Linux (2026-12-21) ran on bare-metal Arch Linux (`7.3.9-arch1-1`) after adding single-allocation/in-place memory cache entries, single-lock cache batches, and 1 s throttled worker heartbeats. Earlier baselines (2026-12-16) ran on Windows 11 (NTFS) and WSL2 Ubuntu 26.04 (ext4). Times are per operation.

| Operation | Baseline | Native Linux | Windows | WSL2 |
| --- | --- | --- | --- | --- |
| Memory cache put+get (TTL, LRU, byte budget) | Mutex hash map | 76 ns vs 31 ns | 188 ns vs 67 ns | 110 ns vs 36 ns |
| Local storage put+get 1 KiB (atomic replace) | `writeFile` + `readFileAlloc` | 34 µs vs 26 µs | 0.68 ms vs 0.52 ms | 40 µs vs 22 µs |
| SQL queue dispatch+reserve+ack | Insert, select and delete | 3.16 ms vs 2.02 ms | 36 ms vs 24 ms | 71 ms vs 46 ms |
| Worker run per job | Manual reserve, run and ack | 2.09 ms vs 2.07 ms | 35 ms vs 24 ms | 71 ms vs 56 ms |
| Event emit, sync and after-commit, in a transaction | Direct calls around begin and commit | 3.4 µs vs 3.0 µs | 12.9 µs vs 12.3 µs | 9.1 µs vs 8.8 µs |
| Mail render and MIME encode | Encode a prerendered message | 0.72 µs vs 0.42 µs | 0.79 µs vs 0.36 µs | 0.60 µs vs 0.35 µs |
| Scheduler tick per occurrence (claim and history) | One conditional update | 5.16 ms vs 0.99 ms | 61 ms vs 11 ms | 187 ms vs 35 ms |

SQLite commits dominate the queue, worker and scheduler rows. Each commit waits for the disk to flush, so absolute times vary several-fold between runs and machines. Queue dispatch+reserve+ack costs about 1.5 times its raw SQL baseline because of leases, attempts and uniqueness bookkeeping. Throttling worker heartbeats to once per second (plus startup and shutdown) removed the extra per-job heartbeat commit, bringing `Worker.run` down from `3.09 ms` (`1.50×`) to `2.09 ms` (`1.01×` the manual reserve+run+ack baseline) on native Linux. A scheduler occurrence still costs about five commits: claim, start record, finish record, counters and pruning.

## HTTP under background load

The in-process client sent `GET` requests that read SQLite, back to back for one second. It ran once with the system idle and once while a worker drained jobs on its own connection to the same file.

| Platform | Idle requests, p50 / p99 | Busy requests, p50 / p99 | Jobs drained while busy |
| --- | --- | --- | --- |
| Native Linux | 578,341, 1 / 2 µs | 251,244, 2 / 65 µs | 2,180 |
| Windows | 252,501, 3 / 5 µs | 194,543, 4 / 6 µs | 86 |
| WSL2 | 270,493, 3 / 4 µs | 293,745, 3 / 10 µs | 40 |

WAL readers do not wait for the worker's writes. Foreground latency stays within a few microseconds while jobs commit. The loopback HTTP benchmark (`benchmarks/loopback.py`) is unchanged by the services.

## Redis

`python3 tests/redis.py <redis-server> --bench` starts a disposable loopback Redis and runs `zig build bench-redis -Doptimize=ReleaseFast`, 5,000 operations on one pooled connection. WSL2, Redis 8.0.5, two runs:

| Bench | ns/op | Baseline | ns/op |
| --- | --- | --- | --- |
| Store put + get | 255,289–255,759 | raw `SET` + `GET` | 254,679–258,367 |
| Pipelined `SET`, 100 per round trip | 1,549–1,585 | sequential `SET` | 128,474–129,346 |

The cache store adds no measurable cost over raw commands. Round trips dominate, so batch with `pipeline` or `putMany` where order allows.
