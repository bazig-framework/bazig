# Journal performance on native Linux

Measured on 2026-12-15 for 0.1.0 with [benchmarks/journal.py](../../benchmarks/journal.py) and [benchmarks/loopback.py](../../benchmarks/loopback.py), following the [benchmark protocol](benchmarking.md). These results are a baseline on a development machine, not a release threshold.

## Environment

| Item | Value |
| --- | --- |
| Host | AMD Ryzen 9 9900X, 12 cores and 24 threads, 30 GiB visible to Linux |
| System | WSL2 Ubuntu 26.04.1, Linux 6.18.33.2, glibc 2.43, other load not controlled |
| Toolchain | Zig 0.17.1, bundled SQLite 3.55.0, Python 3.14.4 |
| Journal build | ReleaseSafe, 12.7 MB as built and 2.8 MB stripped |
| API build | ReleaseFast, 4.9 MB |
| Workload | 4 workers and 4 persistent Python `http.client` connections on loopback, 500 timed requests per client per page after 10 warm-up requests |
| Data | 1,000 published articles of about 1.6 KB in five categories, a 4.7 MB database with WAL |

## Results

| Page | Requests/s | p50 | p95 | p99 |
| --- | ---: | ---: | ---: | ---: |
| Home, pages 1–10 | 5,157 | 0.73 ms | 1.27 ms | 1.58 ms |
| Article | 5,241 | 0.71 ms | 1.33 ms | 1.73 ms |
| Category, pages 1 of five categories | 5,201 | 0.73 ms | 1.26 ms | 1.53 ms |
| Search matching a few articles | 5,302 | 0.69 ms | 1.27 ms | 1.62 ms |
| Search matching all 1,000 articles | 2,077 | 1.85 ms | 2.37 ms | 2.72 ms |
| API `/` (plaintext, for comparison) | 5,404 | 0.66 ms | 1.37 ms | 1.69 ms |
| API `/hello/Ada` (JSON) | 5,379 | 0.66 ms | 1.38 ms | 1.70 ms |

| Measure | Journal | API |
| --- | ---: | ---: |
| Startup to listening URL | 3.3 ms | 1.5 ms |
| Resident memory when idle | 11.6 MB | 2.1 MB |
| Resident memory after the run, also the peak | 22.8 MB | 3.4 MB |

Database pages served almost as fast as the API's plaintext route. Four sequential Python clients limit both, so these numbers bound client-observed latency, not server capacity. Broad search is the one query bound by work in the database: FTS5 ranks every matching row with BM25 and builds snippets before the limit applies. Journal's idle memory includes four preallocated worker areas sized for 256 KiB bodies and 1 MiB of request storage.

## A defect found by measuring

The first run averaged 91 requests/s with a constant 44 ms per page. A socket probe showed each page body arriving within 0.2 ms and the final 7-byte chunk terminator 41–44 ms later, on every kept-alive request after the first. Nagle's algorithm held the small last segment until the client acknowledged the previous one, and Linux delays such acknowledgements by about 40 ms. Windows loopback did not show it. Accepted sockets now set `TCP_NODELAY` on POSIX systems. A [network test](../../tests/network.zig) failed at 45 ms before the fix and now checks four streamed replies per connection.

## Not measured

The machine was a shared desktop under WSL2, not dedicated hardware. There was no reverse proxy or TLS, no load beyond four clients, and no soak test. Uploads and editor pages were not measured. Compare future runs on the same host and settings only.
