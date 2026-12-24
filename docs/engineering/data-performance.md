# Data Mapper and Batched Relation Performance

Measured on 2026-12-15 with [benchmarks/data.zig](../../benchmarks/data.zig) (`zig build bench-data -Doptimize=fast`), following the [benchmark protocol](benchmarking.md). These results are a baseline on a development machine, not a release threshold.

## Workload

Each engine starts with 20 authors and 100 posts. Each iteration fetches the first 20 posts together with each post's author name using three patterns:

1. **Raw SQL `JOIN`** — 1 query (`SELECT ... INNER JOIN`), reading borrowed slices directly from `Rows`.
2. **Data Mapper + batched `db.load`** — 2 queries (`db.from(Post).all` + `db.load(..., .author)`), hydrating into a fixed 256 KiB request-style arena.
3. **Naive N+1 loop** — 21 queries (`db.from(Post).all` + 20 `db.find(Author, ...)` calls).

## Results (Native Linux x86-64, Bazig 0.1.0, Zig 0.17.1, ReleaseFast · 2026-12-21)

Host: AMD Ryzen 9 9900X on bare-metal Arch Linux (`7.3.9-arch1-1`), local loopback to PostgreSQL 18.7 and MariaDB 13.1.2, bundled SQLite 3.55.0 (`:memory:`). Medians of 3 runs after adding per-connection query scratch/column-name buffer reuse (`bazig_postgres`, `bazig_mysql`) and a 32-slot LRU prepared-statement cache (`bazig_mysql`).

| Engine | Iterations | Raw SQL `JOIN` | Data Mapper + batched `db.load` | Naive N+1 (21 queries) | Batched speedup vs. N+1 |
| --- | ---: | ---: | ---: | ---: | ---: |
| SQLite (`:memory:`) | 200 | 3 µs | 8 µs | 24 µs | **3.0× faster** |
| PostgreSQL 18.7 (loopback) | 50 | 33 µs | 34 µs | 224 µs | **6.6× faster** |
| MariaDB 13.1.2 (loopback) | 50 | 16 µs | 22 µs | 142 µs | **6.5× faster** |

## Earlier baseline (Windows 11 / WSL2 x86-64, Bazig 0.1.0 · 2026-12-15)

Host: AMD Ryzen 9 9900X, local loopback to PostgreSQL 19 and MySQL Server 9.6, bundled SQLite 3.55.0 (`:memory:`), before per-connection statement caching in `bazig_mysql`.

| Engine | Iterations | Raw SQL `JOIN` | Data Mapper + batched `db.load` | Naive N+1 (21 queries) | Batched speedup vs. N+1 |
| --- | ---: | ---: | ---: | ---: | ---: |
| SQLite (`:memory:`, Windows 11) | 200 | 4 µs | 33 µs | 24 µs | 0.7× (in-process, no RTT) |
| SQLite (`:memory:`, WSL2 Linux 6.18) | 200 | 3 µs | 7 µs | 25 µs | **3.6× faster** |
| PostgreSQL 19 (Windows loopback) | 50 | 123 µs | 131 µs | 1,065 µs | **8.1× faster** |
| MySQL Server 9.6 (Windows loopback) | 50 | 151 µs | 236 µs | 2,197 µs | **9.3× faster** |

## Takeaways

- On native Linux PostgreSQL 18.7 over loopback, `db.from(Post).all` + `db.load(..., .author)` adds **1 µs (+3%)** over a hand-written raw SQL `JOIN`, while cutting latency **6.6×** relative to an N+1 loop.
- On MariaDB 13.1.2 over loopback, the per-connection 32-slot LRU prepared-statement cache eliminates repeated `COM_STMT_PREPARE` round-trips and `COM_STMT_CLOSE` flushes, bringing a raw `JOIN` to **16 µs** and 2 batched queries to **22 µs** (**6.5×** faster than 21 N+1 queries).
- On in-memory SQLite there is no network RTT, so building a dynamic `IN (...)` query and hash map costs ~5 µs on Linux (~29 µs on Windows) more than a single raw `JOIN`; raw SQL remains directly available via `conn.query` whenever single-digit-microsecond SQLite queries matter.

## Not measured

Remote network latency (where N+1 penalties grow linearly with RTT), concurrent multi-worker pool saturation, TLS handshake throughput, and large-result streaming. Re-run `zig build bench-data -Doptimize=fast` on your target host to compare.
