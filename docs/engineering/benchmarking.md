# Performance measurements

## Runnable control workload

Run `zig build bench -Doptimize=fast`. The [benchmark](../../benchmarks/main.zig) encodes a small object containing a framework name, version and changing integer ID with the Zig standard library. Each operation writes into a fixed 256-byte buffer. A compiler barrier keeps the result observable. One batch warms up the process. Five timed batches each encode 100,000 objects. The program checks byte totals and writes one JSON record after timing.

`samples_ns` contains elapsed nanoseconds **per batch** from the awake clock. Divide the median by `iterations_per_sample` for a typical batch-average time per encoding. Keep the raw samples and `bytes_per_sample` when comparing runs. This workload has no networking, routing or database access. It provides no HTTP throughput or request latency measurement.

## In-process HTTP

Run `zig build bench-http -Doptimize=fast`. The [HTTP benchmark](../../benchmarks/http.zig) uses the example's maintenance check and two routes in a small application. It checks the status and body before timing. Each iteration passes a complete HTTP/1.1 request through `bazig.serveConnection` with a fixed reader, a fixed writer and a reused workspace. It checks the status line and keeps the output observable. Divide the median of the five warmed `samples_ns` by `iterations_per_sample` to get nanoseconds per operation. This measures parsing, routing, middleware and response generation on one thread. Sockets, worker scheduling and deadlines are outside the measurement.

`timed_heap_allocations` counts allocations through the application and workspace allocator across all five timed batches. It excludes setup, scratch space taken from the existing workspace and any internal I/O backend allocations.

## Comparison protocol

1. Record commit, Zig version, target, optimization, CPU, OS, hardware, process limits, power settings and competing load. Keep the workload and payload constant.
2. Use separate load generation for HTTP. Fix transport, concurrency, connection reuse, headers, body, validation and database state. Check responses and error rates before comparing speeds.
3. Warm up, repeat and retain raw samples. Report successful requests per second, p50/p95/p99, timeouts, errors, idle and peak memory, allocations, startup, clean and incremental compile times and binary size. Measure steady state and load spikes separately.
4. Start with the Zig standard library. Evaluate http.zig, Zap, Axum, Actix Web, Go net/http, Gin, Fiber, Laravel and Fastify when equivalent builds are available. Separate raw HTTP, JSON, routing, middleware, uploads and database applications.
5. Run smoke checks on shared CI. Establish variance and budgets on controlled hardware before adopting regression thresholds.

## Provisional goals

| Scenario | Ambition |
| --- | --- |
| Static route and warmed simple plaintext handler | Zero framework heap allocations |
| Dynamic parameters and JSON | Borrow where safe and avoid intermediate output buffers |
| Cleanup | Deterministic release with zero leaks in tests |
| Minimal app | Under 50 ms initialization, 20 MB idle memory and 5 MB release executable where practical |
| Plaintext and JSON HTTP | At least 100,000 and 75,000 successful requests/s respectively |
| Plaintext latency | p99 under 5 ms at a documented sustainable load |
| Soak and shutdown | Stable memory and graceful completion of in-flight work |

These numbers are hypotheses. Set the reference environment and load before evaluating them. The loopback smoke runs below do not establish maximum throughput or a controlled release threshold.

## API loopback workload

```sh
zig build -Doptimize=fast
python benchmarks/loopback.py --count 2500 --samples .zig-cache/loopback.json
```

The [Python standard library client](../../benchmarks/loopback.py) starts the installed API on an ephemeral loopback port with four workers. It checks status codes and complete bodies for the example routes, then times two batches using four persistent client connections. Each client warms up with ten requests per endpoint, synchronizes at a barrier and performs 2,500 sequential exchanges per endpoint. A mismatch, connection replacement, timeout or unsuccessful shutdown fails the run. Use different output filenames to retain successive runs.

Throughput uses wall time from the barrier to the last completed exchange. Percentiles use nearest ranks over client timings including full body reads. Startup measures process creation through the listening URL. Read server working set on Windows and RSS on Linux before traffic and after the batches. The peak is the operating system's high-water mark. HTTP response times include local Python, scheduling and network stack costs.

## HTTP throughput

Run these commands against each build on the same machine.

```sh
zig build -Doptimize=fast
python benchmarks/loopback.py --count 16384 --pipeline 1 --samples .zig-cache/single.json
python benchmarks/loopback.py --count 16384 --pipeline 16 --samples .zig-cache/pipeline.json
```

With `--pipeline`, each persistent connection has a separate client process. Set `--clients` to change both the connection and worker counts (default 4). Each process warms up with as many complete batches as fit in 1,024 requests and waits at a barrier. Throughput counts checked replies from the earliest client start through the final completed batch. The client checks the exact example response bytes, including body framing, with a variable decimal request ID. Update the check if the example changes its wire format.

Depth 1 waits for each reply before sending the next request. Depth 16 sends 16 requests together and reads all 16 replies before continuing. For depths above 1, `batch_p99_us` and saved samples measure the whole batch. Compare runs at the same depth. Omitting `--pipeline` retains the threaded smoke test used by the release gate.

### HTTP results

One AMD Ryzen 9 9900X (12 cores, 24 threads) ran every test, with Zig 0.17.1 and `-Doptimize=fast`. The figures were measured for 0.1.0 in December 2026, before the HTTP changes listed as unreleased in the [changelog](../../CHANGELOG.md).

The Linux runs used a later build than the WSL2 and Windows runs, with indexed routing among other changes. Differences between hosts therefore do not come from the system alone.

| Host | System |
| --- | --- |
| Linux | Bare-metal Arch Linux, kernel 7.3.9, glibc 2.44, `powersave` CPU governor, OpenSSL 4.1.1, Brotli 1.2.0 |
| WSL2 | Linux 6.18.33.2 on Windows 11 |
| Windows | Windows 11 build 26300 |

`zig build bench-http` made no timed heap allocations on any host. Times are nanoseconds per request on one thread:

| Route | Linux | WSL2 | Windows |
| --- | ---: | ---: | ---: |
| `/` | 87.2 | 85.5 | 80.6 |
| `/hello/Ada` | 135.3 | 124.5 | 118.3 |

`benchmarks/loopback.py --count 16384` used four workers, four client processes and the default threaded backend. At depth 16, latency covers the whole batch. On Linux, peak RSS stayed at 4.5–4.6 MiB:

| Depth | Route | Requests/s | p50 µs | p95 µs | p99 µs |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1 | `/` | 712,087 | 5.3 | 6.7 | 7.7 |
| 1 | `/hello/Ada` | 769,023 | 4.6 | 6.6 | 7.3 |
| 16 | `/` | 5,448,876 | 10.8 | 13.2 | 20.2 |
| 16 | `/hello/Ada` | 4,772,279 | 12.0 | 15.3 | 16.2 |

On WSL2 and Windows, with the earlier build:

| Depth | Route | WSL2 requests/s | WSL2 p99 µs | Windows requests/s | Windows p99 µs |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1 | `/` | 44,579 | 135.4 | 132,743–150,472 | 47.9–49.7 |
| 1 | `/hello/Ada` | 44,769 | 130.1 | 136,587–136,665 | 49.1–50.0 |
| 16 | `/` | 664,146 | 148.2 | 1,843,400–1,880,835 | 55.5–63.6 |
| 16 | `/hello/Ada` | 643,403 | 145.8 | 1,694,063–1,844,038 | 62.3–69.2 |

These short runs share one machine between server and client, and background load was not controlled, so they do not establish production capacity.

### HttpArena profiles

On the Linux host, `benchmarks/arena.zig` ran each profile for 8 s without errors, loaded by `gcannon` v0.17.0 unless noted below. The server used physical cores 0–11 with `BAZIG_WORKERS=12` and `BAZIG_EPOLL_CONNECTIONS=131072`. The load clients used their SMT siblings, 12–23. `VmHWM` is the peak RSS from `/proc/$PID/status`. The last column is the WSL2 result for that profile, from the earlier build.

| Profile | Workload | Throughput | p50 | p99 | `VmHWM` | WSL2 Throughput |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Baseline (no-TLS) | 4,096 conns, `d=1`, mix | 3.77M req/s | 1.08 ms | 1.95 ms | 35.1 MiB | — |
| Baseline (TLS binary) | 4,096 conns, `d=1`, mix | 3.75M req/s | 1.08 ms | 1.90 ms | 29.6 MiB | 1.64M req/s |
| Short-lived | 4,096 conns, `r=10`, mix | 2.81M req/s | 1.32 ms | 1.57 ms | 29.7 MiB | 777K req/s |
| Async Delay | 32,000 conns, `GET /delay/10`, `--addr-span 2` | 2.36M req/s | 13.40 ms | 16.30 ms | 37.3 MiB | 1.08M req/s |
| CON-100K | 100,000 conns on `0.0.0.0`, `--addr-span 4`, paced 25k/s | 24.99K req/s (99.97%) | 12 µs | 24 µs | 33.8 MiB | 25.0K req/s (`p99 207 µs`) |
| Latency-10K | 1,024 conns, paced 10k/s | 10.00K req/s (100.01%) | 13 µs | 24 µs | 29.3 MiB | 10.0K req/s (`p99 249 µs`) |
| Latency-1M | 1,024 conns, paced 1M/s | 1.00M req/s (100.00%) | 13 µs | 23 µs | 29.3 MiB | 1.00M req/s (`p99 1,075 µs`) |
| JSON Compressed | 4,096 conns, `r=25`, `Accept-Encoding: br` | 590.47K req/s (`613.66 MB/s`) | 6.09 ms | 16.80 ms | 45.7 MiB | 165K req/s |
| JSON Round-Trip | 512 conns, `r=25`, `POST /json` (4,096 corpus) | 130.33K req/s (`1.59 GB/s`) | 2.42 ms | 15.50 ms | 49.8 MiB | 196K req/s |
| 8Gbit TLS | 96 conns, `POST /echo` 10 KiB over HTTPS | 666.45K req/s (`55.33 Gbit/s` rx, `110.29 Gbit/s` duplex) | — | — | 36.1 MiB | 91.2K req/s (`15.1 Gbit/s`) |
| JSON TLS | 192 conns, `GET /json/25?m=4` over HTTPS | 773.49K req/s (`26.87 Gbit/s` rx) | — | — | 54.6 MiB | 89.4K req/s (`3.16 Gbit/s`) |
| Pipelined (`d=16` mix) | 4,096 conns, depth 16, mix | 25.11M req/s (`3.24 GB/s`) | 2.60 ms | 3.41 ms | 45.5 MiB | 14.19M req/s |
| Pipelined (`d=32` mix) | 4,096 conns, depth 32, mix | 29.64M req/s (`3.82 GB/s`) | 4.32 ms | 5.28 ms | 45.5 MiB | 17.07M req/s |
| Pipelined (`d=32` GET) | 4,096 conns, depth 32, `/baseline11` | 32.41M req/s (`4.18 GB/s`) | 4.05 ms | 4.86 ms | 44.5 MiB | 19.65M req/s |
| Pipelined (`d=64` GET) | 1,024 conns, depth 64, `/baseline11` | 42.28M req/s (`5.46 GB/s`) | 1.54 ms | 2.05 ms | 45.3 MiB | 28.00M req/s |

`CON-100K` held all 100,000 connections open with zero paced sends more than 1 ms late (`max lag 161 µs`); `Latency-10K` reported zero late sends (`max lag 146 µs`) and `Latency-1M` reported zero late sends (`max lag 479 µs`). The `VmHWM` delta from `Latency-1M` (`29,976 kB`, 1,024 connections) to `CON-100K` (`34,592 kB`, 100,000 connections) was `+4,616 kB` (`47.7 B/conn`, matching WSL2's `~46 B/conn`); idle `VmRSS` for the default no-TLS binary with 12 workers and `BAZIG_EPOLL_CONNECTIONS=131072` was `19,284 kB`.

`gcannon` reported kernel TLS (`tls` module) unavailable, so `8Gbit TLS` and `JSON TLS` ran with a local multithreaded C/OpenSSL `4.1.1` client (`TLSv1.3`, ALPN `http/1.1`) pinned to `12-23`. `8Gbit TLS` used the 10 KiB `/echo` body to match the WSL2 comparison (upstream HttpArena's current `8gbit` profile uses 100 KiB). `JSON Round-Trip` used the 4,096-document upstream `json_bodies.py` corpus (`1.59 GB/s` wire rate). These are local native Linux measurements, not official HttpArena submissions.

The stripped arena server is 933 KiB, or 908 KiB with OpenSSL and Brotli. The stripped API example is 5.50 MiB, of which 4.63 MiB is the embedded [Scalar script](../../src/openapi/scalar.zig).

### Native Linux benchmark runbook

To reproduce the full verification, release gate, and local HttpArena HTTP/1.1 suite on native bare-metal Linux (without WSL2 virtualization overhead):

1. **Check prerequisites** (Zig `0.17.1`, `python3`, `openssl`, `gcc`/`make`, OpenSSL 3 dev headers/libs `libssl-dev`, Brotli dev libs `libbrotli-dev`):

```sh
zig version # expect 0.17.1
ulimit -n 1048576 || ulimit -n "$(ulimit -Hn)"
```

2. **Run correctness tests (default and OpenSSL + Brotli)** from the framework root:

```sh
zig fmt --check build.zig build.zig.zon src tests examples benchmarks cli
python3 tests/api_surface.py
python3 tests/docs.py
zig build test-http --test-timeout 15s --summary all
zig build test-http --test-timeout 15s -Doptimize=safe --summary all
zig build test-metrics --test-timeout 15s --summary all
zig build test-services --test-timeout 15s --summary all
zig build fuzz --test-timeout 15s --summary all
zig build test-http -Dtls=openssl -Dbrotli=system --test-timeout 15s --summary all
zig build test-http -Dtls=openssl -Dbrotli=system -Doptimize=safe --test-timeout 15s --summary all
```

3. **Run in-process, checked loopback, and Linux release gate benchmarks**:

```sh
zig build -Doptimize=fast
zig build bench-http -Doptimize=fast
python3 benchmarks/loopback.py --count 16384 --pipeline 1
python3 benchmarks/loopback.py --count 16384 --pipeline 16
python3 benchmarks/gate.py
```

4. **Build `bazig-bench-arena` and clone local validation/load tools** (kept outside the framework repo, e.g., `/tmp/bazig-arena-tools`; do not publish to HttpArena):

```sh
zig build bench-arena -Doptimize=fast -Dtls=openssl -Dbrotli=system
mkdir -p /tmp/bazig-arena-tools
git clone --depth 1 https://github.com/MDA2AV/HttpArena.git /tmp/bazig-arena-tools/HttpArena
git clone --depth 1 https://github.com/MDA2AV/gcannon.git /tmp/bazig-arena-tools/gcannon
make -C /tmp/bazig-arena-tools/gcannon
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
  -keyout /tmp/bazig-arena-tools/key.pem -out /tmp/bazig-arena-tools/cert.pem
```

5. **Run the server pinned to the first half of logical CPUs and `gcannon` / validators pinned to the second half** (example below assumes 24 logical CPUs: `0-11` server with `BAZIG_WORKERS=12`, `12-23` client; adjust to `0..(N/2-1)` and `(N/2)..(N-1)` for your CPU count):

```sh
# 4K-client smoke check (no external tools required)
BAZIG_EPOLL_CONNECTIONS=8192 BAZIG_WORKERS=8 python3 benchmarks/arena.py --clients 4096 --count 6

# Start server on 0.0.0.0:8080 (HTTP) and 0.0.0.0:8081 (HTTPS)
APP_HOST=0.0.0.0 APP_PORT=8080 TLS_PORT=8081 \
  TLS_CERT=/tmp/bazig-arena-tools/cert.pem TLS_KEY=/tmp/bazig-arena-tools/key.pem \
  BAZIG_DATASET=/tmp/bazig-arena-tools/HttpArena/data/dataset.json \
  BAZIG_WORKERS=12 BAZIG_EPOLL_CONNECTIONS=131072 \
  taskset -c 0-11 ./zig-out/bin/bazig-bench-arena
```

6. **Validate and benchmark all 10 HttpArena HTTP/1.1 profiles + pipelined** from a second terminal pinned to `12-23`:
   - Upstream validators: `python3 /tmp/bazig-arena-tools/HttpArena/scripts/validate-frag.py 127.0.0.1 8080` and `python3 /tmp/bazig-arena-tools/HttpArena/scripts/validate-json.py 127.0.0.1 8080`.
   - Profiles via `taskset -c 12-23 /tmp/bazig-arena-tools/gcannon/gcannon`: Baseline (4,096 conns, d=1, mixed GET+POST CL+chunked `/baseline11`), Short-lived (4,096 conns, 10 req/conn, mixed), Async Delay (32,000 conns, `--addr-span 2`, `/delay/10`), CON-100K (100,000 conns on `0.0.0.0`, `--addr-span 4`, paced 25k/s), Latency-10K / Latency-1M (1,024 conns, paced 10k/s & 1M/s), JSON Compressed (4,096 conns, 25 req/conn, `Accept-Encoding: br`, `/json/25?m=4`), JSON Round-Trip (512 conns, `POST /json?k=…`), 8Gbit TLS (`POST /echo` 10 KiB on `:8081`), JSON TLS (`GET /json/25?m=4` on `:8081`), and Pipelined (`d=16` mix, `d=32` GET, `d=64` GET). Check stripped binary size (`strip -o /tmp/arena-stripped zig-out/bin/bazig-bench-arena && stat -c%s /tmp/arena-stripped`), peak RSS (`/proc/$PID/status` `VmHWM`), throughput, p50, p99, and error counts (must be 0).

## Release gate

[benchmarks/gate.py](../../benchmarks/gate.py) runs the loopback workload above (2,500 requests per client per endpoint) and holds 256 Server-Sent Event streams open on `bazig-bench-sse`, three times each, and reports medians. `--record` writes [baseline.json](../../benchmarks/baseline.json). Without it, the script exits non-zero when p99 latency or memory is more than 10% above the baseline. Run it locally before each release on Linux or WSL2 with `zig build -Doptimize=fast`. There is no CI gate and no cross-framework comparison.

Baseline: WSL2 (kernel 6.18.33.2) on an AMD Ryzen 9 9900X, 24 logical CPUs, Python 3.14.4, Zig 0.17.1 fast mode. p99 is 1,635 µs for `/` and 1,660 µs for `/hello/Ada`. The API's peak RSS is 3.4 MiB. A server holding 256 streams uses 6.9 MiB RSS, 3.7 MiB at idle, about 14 KiB per stream. Two reruns stayed within 3% on latency and 4% on memory. WSL2 and Python client scheduling dominate p99, so regenerate the baseline on another host. Bare-metal Linux with glibc 2.44 uses more memory and fails the memory check against this one, although its latency passes.

## Journal workload

Build with `zig build -Doptimize=ReleaseSafe`, then run `python benchmarks/journal.py --count 500`. The script migrates a temporary database with the installed `bazig-journal`, inserts 1,000 published articles with Python's sqlite3 module, and times the home, article, category and two search pages with four persistent clients. It checks every reply for a complete page. The [Linux report](journal-performance.md) records the first results and the Nagle stall they exposed.

## Data Mapper and batched relation workload

Run `zig build bench-data -Doptimize=fast`. [benchmarks/data.zig](../../benchmarks/data.zig) compares a raw SQL `JOIN`, `db.from(Post).all` + `db.load(..., .author)` (2 queries into a fixed request arena) and a 21-query N+1 loop on SQLite, plus PostgreSQL and MySQL when configured. See the [Data performance report](data-performance.md).
