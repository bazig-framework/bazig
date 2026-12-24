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

### Keep-alive deadline comparison · 2026-12-21

The shared-deadline worker change skips a wakeup when the active wait ends early enough to recheck the new deadline. Both builds ran the shipped API with Zig 0.17.1 fast mode, four workers, four persistent clients, 10 s header and request timeouts, and 65,536 checked replies per route per run. These are medians of three runs per build, alternating build order. The server and load generator shared a Ryzen 9 9900X with 24 logical CPUs. Background load and power were uncontrolled. Windows 11 build 26300 used Python 3.13.15. Linux ran on WSL2 kernel 6.18.33.2 with Python 3.14.4.

| Host | Depth | Route | v0.1.0 requests/s | Changed requests/s | v0.1.0 p99 µs | Changed p99 µs |
| --- | ---: | --- | ---: | ---: | ---: | ---: |
| Windows | 1 | `/` | 98,816 | 126,357 | 76.5 | 63.2 |
| Windows | 1 | `/hello/Ada` | 108,902 | 121,540 | 73.4 | 61.9 |
| Windows | 16 | `/` | 183,858 | 281,610 | 526.1 | 299.4 |
| Windows | 16 | `/hello/Ada` | 183,691 | 278,189 | 528.2 | 308.4 |
| WSL2 | 1 | `/` | 20,838 | 43,984 | 705.7 | 131.0 |
| WSL2 | 1 | `/hello/Ada` | 20,825 | 44,134 | 709.6 | 125.9 |
| WSL2 | 16 | `/` | 25,682 | 272,179 | 4,485.7 | 434.3 |
| WSL2 | 16 | `/hello/Ada` | 25,187 | 262,203 | 4,507.8 | 383.1 |

At depth 16, p99 covers all 16 replies. Every measured reply passed validation. The largest gain was 10.6× for pipelined plaintext on WSL2. These short loopback measurements depend on scheduling and the client. They do not establish production capacity.

With both the server and clients restricted to two logical CPUs on the same WSL2 host (`taskset -c 0,2 python3 benchmarks/loopback.py --clients 2 --count 8192 --pipeline 1`), median plaintext throughput rose from 58,386 to 103,764 requests/s and JSON from 59,268 to 102,108. Median peak RSS was 2,355,200 bytes for both builds. The different worker count and CPU affinity make this a separate comparison.

Median peak memory at depth 1 went from 4,050,944 to 4,038,656 bytes on Windows and from 3,588,096 to 3,584,000 bytes on WSL2. Executable sizes went from 6,042,624 to 6,041,600 bytes on Windows and from 10,409,264 to 10,408,424 bytes on Linux. The API embeds the 4,858,764-byte [Scalar script](../../src/openapi/scalar.zig) in both builds. Linux binaries measured 5,731,728 bytes each after stripping symbols.

### HTTP hot-path and Linux epoll + TLS measurements · 2026-12-21

Measured on the same Ryzen 9 9900X host (24 logical CPUs, WSL2 Linux 6.18.33.2 and Windows 11 build 26300, Zig 0.17.1 `-Doptimize=fast`) after adding single-pass HTTP/1.1 head parsing, thread-local batched request IDs, thread-local PRNG correlation IDs, direct buffered response serialization, buffered `Content-Length` `ctx.json` (spilling to chunked above 2 KiB), zero-copy ASCII query/form decoding, pipelined flush coalescing, shared threaded deadline supervision, per-worker Linux `SO_REUSEPORT` + `EPOLLET` + `eventfd` + `timerfd` reactors, optional OpenSSL 3 TLS (`-Dtls=openssl`) and optional Brotli (`-Dbrotli=system`).

In-process `zig build bench-http -Doptimize=fast` (0 timed heap allocations on both OSes):

| Host | Route | Before (ns/req) | After (ns/req) | Single-core rate |
| --- | --- | ---: | ---: | ---: |
| Windows | `/` | 210.8 | 80.6 | 12.4M req/s |
| Windows | `/hello/Ada` | 289.2 | 118.3 | 8.5M req/s |
| WSL2 | `/` | 195.1 | 85.5 | 11.7M req/s |
| WSL2 | `/hello/Ada` | 303.2 | 124.5 | 8.0M req/s |

Checked loopback `benchmarks/loopback.py --count 16384` (4 workers, 4 client processes, default threaded backend):

| Host | Depth | Route | v0.1.0 requests/s | Current requests/s | v0.1.0 p99 µs | Current p99 µs |
| --- | ---: | --- | ---: | ---: | ---: | ---: |
| Windows | 1 | `/` | 98,816 | 132,743–150,472 | 76.5 | 47.9–49.7 |
| Windows | 1 | `/hello/Ada` | 108,902 | 136,587–136,665 | 73.4 | 49.1–50.0 |
| Windows | 16 | `/` | 183,858 | 1,843,400–1,880,835 | 526.1 | 55.5–63.6 |
| Windows | 16 | `/hello/Ada` | 183,691 | 1,694,063–1,844,038 | 528.2 | 62.3–69.2 |
| WSL2 | 1 | `/` | 20,838 | 44,579 | 705.7 | 135.4 |
| WSL2 | 1 | `/hello/Ada` | 20,825 | 44,769 | 709.6 | 130.1 |
| WSL2 | 16 | `/` | 25,682 | 664,146 | 4,485.7 | 148.2 |
| WSL2 | 16 | `/hello/Ada` | 25,187 | 643,403 | 4,507.8 | 145.8 |

On Linux (`benchmarks/gate.py`), shared threaded supervision reduced 4-worker API peak RSS from 3,588,096 to 2,809,856 bytes (-21.7%) and 256-stream `bazig-bench-sse` peak RSS from 7,249,920 to 5,095,424 bytes (-29.7%).

Local WSL2 HttpArena HTTP/1.1 profile reproduction (`benchmarks/arena.zig`, server pinned to CPUs 0–11 with 12 workers, `gcannon` / OpenSSL load client pinned to CPUs 12–23, 0 errors across every run; stripped executable size 817 KiB default / 904 KiB with OpenSSL + Brotli):

| Profile | Workload | Throughput | p50 | p99 | Peak RSS |
| --- | --- | ---: | ---: | ---: | ---: |
| Baseline | 4,096 conns, depth 1, GET+POST CL+chunked | 1,639,213 req/s | 2.37 ms | 3.54 ms | 16.2 MiB (5.1 MiB no-TLS) |
| Short-lived | 4,096 conns, 10 req/conn, mixed | 776,666 req/s | 4.67 ms | 9.72 ms | 13.3 MiB |
| Async Delay | 32,000 conns, `GET /delay/10` | 1,078,977 req/s | 30.0 ms | 33.8 ms | 21.4 MiB |
| CON-100K | 100,000 conns on `0.0.0.0`, paced 25k/s | 25,000 req/s | 131 µs | 207 µs | 20.6 MiB (~46 B/conn) |
| Latency-10K | 1,024 conns, paced 10k/s | 10,000 req/s | 132 µs | 249 µs | 15.9 MiB |
| Latency-1M | 1,024 conns, paced 1M/s | 1,000,443 req/s | 105 µs | 1,075 µs | 16.0 MiB |
| JSON Compressed | 4,096 conns, 25 req/conn, Brotli (`1,475 B/req`) | 165,319 req/s | 24.0 ms | 49.9 ms | 21.2 MiB |
| JSON Round-Trip | 512 conns, `POST /json?k=…` dynamic DOM | 195,902 req/s | 2.07 ms | 10.3 ms | 16.7 MiB |
| 8Gbit TLS | 96 conns, `POST /echo` 10 KiB over HTTPS | 91,163 req/s (15.1 Gbit/s duplex) | — | — | 36.4 MiB |
| JSON TLS | 192 conns, `GET /json/25?m=4` over HTTPS | 89,375 req/s (3.16 Gbit/s) | — | — | 39.2 MiB |
| Pipelined (d=16 mix) | 4,096 conns, depth 16, mixed | 14,192,856 req/s | — | 5.70 ms | 16.2 MiB |
| Pipelined (d=64 GET) | 1,024 conns, depth 64, `/baseline11` GET | 28,000,849 req/s | — | 2.95 ms | 16.2 MiB |

Upstream `validate-frag.py` (9 shapes, 1,047 split offsets), `validate-json.py` (24/24 including JSONTestSuite `n_`/`y_`/`i_` and 1 MiB body), 32 concurrent overlapping delays, plain/gzip/Brotli/TLS dataset field checks, 0 B–100 KiB CL/chunked TLS echo, TLS `close_notify` and live certificate rotation all passed locally. These are local WSL2 measurements on 12 server CPUs, not official HttpArena submissions.

### Native Linux measurements · 2026-12-21

Measured on native bare-metal Arch Linux (`7.3.9-arch1-1`, glibc 2.44, `powersave` CPU governor, `ulimit -n 524288`) on the same AMD Ryzen 9 9900X host (12 cores / 24 threads, 60 GiB RAM), Zig `0.17.1` `-Doptimize=fast`, OpenSSL `4.1.1`, Brotli `1.2.0`, Python `3.14.10`, GCC `16.2.1`, and `gcannon v0.17.0` (including indexed static/segment-filtered routing, single-allocation memory cache, throttled queue worker heartbeats, and PostgreSQL/MySQL query buffer reuse + MySQL prepared-statement caching).

All correctness and validation checks passed with zero failures: `zig fmt --check`, `tests/api_surface.py`, `tests/docs.py`, default `test-http` debug and safe (72/76, 4 TLS skips), OpenSSL + Brotli `test-http` safe (76/76), `test-cache` debug and safe (9/11, 2 live DB skips), `test-queue` debug and safe (12/14, 2 live DB skips), `test-worker-recovery` debug and safe, `test-mapper` (3/3), `test-relations` (4/4), `benchmarks/arena.py --clients 4096 --count 6` (24,576 requests, `126,280.6 req/s`), upstream `validate-frag.py` (9/9 shapes, 1,047 split offsets), and upstream `validate-json.py` (24/24 including JSONTestSuite `n_`/`y_`/`i_` and 1 MiB body).

Executable sizes: `bazig-bench-arena` `5,959,136` bytes raw / `955,232` bytes (933 KiB) stripped (default), `5,813,280` bytes raw / `930,256` bytes (908 KiB) stripped (OpenSSL + Brotli), and `bazig-api` `10,626,592` bytes raw / `5,770,000` bytes (5.50 MiB) stripped (including the 4,858,764-byte Scalar script).

In-process `zig build bench-http -Doptimize=fast` (0 timed heap allocations; medians of five 100,000-iteration batches):

| Route | Median (ns/req) | Single-core rate | WSL2 (ns/req) |
| --- | ---: | ---: | ---: |
| `/` | 87.2 | 11.5M req/s | 85.5 |
| `/hello/Ada` | 135.3 | 7.4M req/s | 124.5 |

Checked loopback `benchmarks/loopback.py --count 16384` (4 workers, 4 client processes, default threaded backend; startup `0.50–0.51 ms`):

| Depth | Route | Native Linux req/s | p50 µs | p95 µs | p99 µs | Peak RSS | WSL2 req/s | WSL2 p99 µs |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | `/` | 712,087 | 5.3 | 6.7 | 7.7 | 4.5 MiB | 44,579 | 135.4 |
| 1 | `/hello/Ada` | 769,023 | 4.6 | 6.6 | 7.3 | 4.5 MiB | 44,769 | 130.1 |
| 16 | `/` | 5,448,876 | 10.8 (batch) | 13.2 (batch) | 20.2 (batch) | 4.6 MiB | 664,146 | 148.2 (batch) |
| 16 | `/hello/Ada` | 4,772,279 | 12.0 (batch) | 15.3 (batch) | 16.2 (batch) | 4.6 MiB | 643,403 | 145.8 (batch) |

Against the WSL2 [baseline.json](../../benchmarks/baseline.json), `benchmarks/gate.py` reported `p99_us /` at `387.1 µs` (baseline `1635.4`) and `p99_us /hello/Ada` at `347.3 µs` (baseline `1659.6`), with higher glibc 2.44 / kernel 7.3 RSS (`loopback_peak_bytes` `4,714,496` vs `3,588,096`; `sse_256_rss_bytes` / `sse_256_peak_bytes` `10,391,552` vs `7,249,920`), so the WSL2 gate exited 1 on memory only.

Local native Linux HttpArena HTTP/1.1 profile runs (`benchmarks/arena.zig`, 8 s per profile, 0 errors across every run; server pinned to physical cores `0-11` with `BAZIG_WORKERS=12` and `BAZIG_EPOLL_CONNECTIONS=131072`; load clients pinned to SMT siblings `12-23`; peak RSS from `/proc/$PID/status` `VmHWM`):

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

## Initial Windows measurements · 2026-12-15

Windows 11 build 26300 on x86-64, AMD family 26 model 68 stepping 0, Python 3.13.15, Zig 0.17.1 fast mode, early Bazig HTTP implementation. Each row covers 10,000 checked, unencrypted HTTP/1.1 requests with a persistent connection per client. No requests failed. The client ran on the same machine. Background load and power settings were uncontrolled.

| Run | Endpoint | Requests/s | p50 µs | p95 µs | p99 µs |
| --- | --- | ---: | ---: | ---: | ---: |
| 1 | / | 21,103.7 | 171.5 | 403.0 | 556.5 |
| 2 | / | 21,303.3 | 168.1 | 392.7 | 528.5 |
| 3 | / | 21,485.3 | 170.7 | 391.5 | 523.8 |
| 1 | /hello/Ada | 22,157.7 | 165.1 | 374.4 | 503.8 |
| 2 | /hello/Ada | 22,372.2 | 167.3 | 372.0 | 506.0 |
| 3 | /hello/Ada | 22,367.7 | 160.4 | 387.0 | 532.2 |

The executable was 1,003,520 bytes. Startup ranged from 4.13 to 13.50 ms. Idle working set ranged from 3,690,496 to 3,694,592 bytes. The largest reported peak was 3,928,064 bytes. These short runs establish a repeatable client workload. Sustained memory behavior, per-request allocation counts, isolated load generation and native Linux results remain open.

## Linux baseline and release gate · 2026-12-18

[benchmarks/gate.py](../../benchmarks/gate.py) runs the loopback workload above (2,500 requests per client per endpoint) and holds 256 Server-Sent Event streams open on `bazig-bench-sse`, three times each, and reports medians. `--record` writes [baseline.json](../../benchmarks/baseline.json). Without it, the script exits non-zero when p99 latency or memory is more than 10% above the baseline. Run it locally before each release on Linux or WSL2 with `zig build -Doptimize=fast`. There is no CI gate and no cross-framework comparison.

Baseline: WSL2 (kernel 6.18.33.2) on an AMD Ryzen 9 9900X, 24 logical CPUs, Python 3.14.4, Zig 0.17.1 fast mode. p99 is 1,635 µs for `/` and 1,660 µs for `/hello/Ada`. The API's peak RSS is 3.4 MiB. A server holding 256 streams uses 6.9 MiB RSS, 3.7 MiB at idle, about 14 KiB per stream. Two reruns stayed within 3% on latency and 4% on memory. WSL2 and Python client scheduling dominate p99, so regenerate the baseline on another host.

## Journal workload

Build with `zig build -Doptimize=ReleaseSafe`, then run `python benchmarks/journal.py --count 500`. The script migrates a temporary database with the installed `bazig-journal`, inserts 1,000 published articles with Python's sqlite3 module, and times the home, article, category and two search pages with four persistent clients. It checks every reply for a complete page. The [native Linux report](journal-performance.md) records the first results and the Nagle stall they exposed.

## Data Mapper and batched relation workload

Run `zig build bench-data -Doptimize=fast`. [benchmarks/data.zig](../../benchmarks/data.zig) compares a raw SQL `JOIN`, `db.from(Post).all` + `db.load(..., .author)` (2 queries into a fixed request arena) and a 21-query N+1 loop on SQLite, plus PostgreSQL and MySQL when configured. See the [Data performance report](data-performance.md).
