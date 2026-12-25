# Multi-database Data Layer, Query & Schema Builders and ORM

Bazig provides pure-Zig PostgreSQL and MySQL/MariaDB drivers alongside SQLite, connected through the driver-free `bazig_db` module. Every lower layer stays directly usable: raw parameterized SQL, ad-hoc and comptime-checked query builders, the typed schema builder, the Data Mapper ORM, explicit batched relation loading, N+1 diagnostics, test sandboxes and deterministic factories.

The runnable reference application lives in [examples/data](../examples/data/main.zig).

## Modules and dependencies

Core `bazig` never links any database driver. Import only the modules your executable uses:

| Module | Purpose | Native / C deps |
| --- | --- | --- |
| `bazig_db` | `Conn`, `Dialect`, `Value`, `Rows`, `Pool`, `Schema`, `Query`, Data Mapper, batched relations, `Tracker`, unified `Migration`, `Sandbox`, `Factory` | None |
| `bazig_sqlite` | Bundled SQLite 3.55.0 (or `-Dsqlite=system`), `Connection.db()` bridge | SQLite C amalgamation / system lib |
| `bazig_postgres` | Pure-Zig PostgreSQL v3 driver (`SCRAM-SHA-256`, Extended Query, optional TLS) | None (pure Zig over `std.Io.net`) |
| `bazig_mysql` | Pure-Zig MySQL 8/9 & MariaDB driver (`caching_sha2_password`, `mysql_native_password`, binary prepared statements, optional TLS) | None (pure Zig over `std.Io.net`) |

## Connecting and pooling

Each driver exposes `Connection`, `Pool` and `conn.db()` returning a fat-pointer `bazig_db.Conn` (like `std.mem.Allocator`):

```zig
const db = @import("bazig_db");
const pg = @import("bazig_postgres");

var cfg = try pg.Config.parseUrl(gpa, "postgres://alice:secret@127.0.0.1:5432/app?sslmode=require");
defer cfg.deinit(gpa);
var pool = try pg.Pool.init(gpa, io, cfg, .{ .size = 16, .acquire_timeout_ms = 5000 });
defer pool.deinit();

const raw = try pool.acquire();
defer pool.release(raw);
const conn: db.Conn = raw.db();
```

- **TLS (`sslmode`):** `.disable`, `.require` (encrypted without CA verification) and `.verify_full` (verified against the OS CA bundle). Use `sslmode=verify-full` for any remote server. The drivers cannot present a client certificate, so a server that requires one refuses them.
- **Password safety:** A PostgreSQL server can ask for the password in clear, and MySQL 8/9 `caching_sha2_password` full authentication sends it either through TLS or encrypted with an RSA public key the server supplies (RFC 8017 OAEP-SHA1). An attacker on the path can exploit both unless the client verifies the server. The drivers therefore send the password this way only when `sslmode` is `verify_full`, the host is `localhost` or a loopback address, or the URL sets `allow_insecure_auth=true` (`Config.allow_insecure_auth`). Otherwise `connect` fails with `error.InsecureAuth` before anything secret is sent. The check reads the configured host, so a name that resolves to a loopback address still counts as remote. PostgreSQL SCRAM-SHA-256 never reveals the password and works with every `sslmode`.
- **Pooling:** When every slot is busy, `acquire()` waits up to `acquire_timeout_ms` (cancellable through `std.Io`; `0` fails immediately with `error.PoolExhausted`). `release()` rolls back any uncommitted transaction and closes/discards broken connections before returning the slot. On SQLite, if you cannot restore a connection setting, call `pool.discard(raw)` instead of `pool.release(raw)` to close the connection and free its slot. Set `Options.name` and `Options.metrics` (or `sqlite.Pool.Options.name`/`.metrics`) to record pool and `Conn.query`/`exec` timings; see [metrics](metrics.md#wire-pools-workers-and-queue-depth).
- **Raw SQL:** Use native placeholders (`$1`, `$2` on PostgreSQL; `?` on SQLite and MySQL). `conn.begin()` returns a `Transaction` (`defer tx.deinit()` rolls back on error); `conn.savepoint("name")` returns a nested `Savepoint`.
- **One result at a time:** Read every row or call `rows.deinit()` before the next statement on the same connection. Otherwise that statement returns `error.RowsOpen` and does not run, on every database. Copy what you need first, then write:

  ```zig
  var ids: std.ArrayList(i64) = .empty;
  {
      var rows = try conn.query("SELECT id FROM users", &.{});
      defer rows.deinit();
      while (try rows.next()) try ids.append(alloc, try rows.int(0));
  }
  for (ids.items) |id| try greet(conn, id);
  ```

  `Transaction.rollback` works with open rows. SQLite notices open rows only after the first `rows.next()`. Column names remain valid until `rows.deinit()`, even if you run another query after exhausting the result. Call `rows.deinit()` before returning the connection to the pool. Release invalidates all rows and borrowed slices.

## Typed Schema Builder and Unified Migrations

`db.Migration` accepts either raw SQL scripts (`.sql`) or portable Zig `Schema` callbacks (`.schema`) in the same ordered list:

```zig
fn up(s: *db.Schema) !void {
    try s.createTable("authors", &.{
        .id("id"),
        .string("name", 120, .{ .unique = true }),
    });
    try s.createTable("posts", &.{
        .id("id"),
        .bigInt("author_id", .{ .references = .{ .table = "authors", .column = "id", .on_delete = .cascade } }),
        .string("slug", 80, .{ .unique = true }),
        .boolean("published", .{ .default = .{ .bool = false } }),
    });
    try s.createIndex("idx_posts_published", "posts", &.{"published"}, false);
}
```

- Foreign keys emit table-level `FOREIGN KEY (...) REFERENCES ... ON DELETE ...` so InnoDB enforces them identically to SQLite and PostgreSQL.
- Checksums hash the canonical blueprint operations (dialect-independent) for `.schema` migrations and `(up, down)` for `.sql` migrations.
- A new migration may sort before applied ones. See [migrations](persistence.md#migrations-and-seeders).
- DDL runs in a transaction on SQLite and PostgreSQL; on MySQL/MariaDB, where DDL implicitly commits, each statement executes directly.

## Typed & Ad-Hoc Query Builders and Data Mapper

Models are plain Zig structs representing table columns only:

```zig
pub const Post = struct {
    id: i64 = 0,
    author_id: i64,
    slug: []const u8,
    title: []const u8,
    published: bool = false,

    pub const table = "posts";
    pub const relations = .{
        .author = db.belongsTo(Author, .author_id),
        .tags = db.manyToMany(Tag, "post_tags", "post_id", "tag_id"),
    };
};
```

- **Typed query builder (`db.from(Post, alloc)`):** checks column field enums and bound value types at compile time (`where`, `orWhere`, `whereIn`, `whereNull`, `whereNotNull`, `whereSearch`, `orderBy`, `orderByRank`, `limit`, `offset`, `count`, `exists`, `delete`, `first`, `all`). Empty `whereIn(&.{})` compiles to `1 = 0`.
- **Ad-hoc builder (`db.table(alloc, "posts")`):** supports string columns, `join`, `leftJoin`, `groupBy`, `having`, aggregates and raw `Rows`.
- **Data Mapper:** `db.find(Post, conn, alloc, id)`, `db.insert(Post, conn, post)` (`RETURNING` on SQLite/PostgreSQL, `lastInsertRowId` on MySQL), `db.update(Post, conn, post)`, `db.delete(Post, conn, id)`.
- **Ownership:** All hydrating calls allocate slices into `alloc`. Pass `ctx.allocator()` in handlers (reset automatically after the request), or call `res.deinit(gpa)` / `list.deinit(gpa)` with a general-purpose allocator.
- **Full-text search (PostgreSQL):** `Schema.addSearchColumn(table, column, .{ .config, .fields })` adds a stored generated `tsvector` column with per-field weights (`A`–`D`, nullable fields coalesced to empty strings) and a GIN index named `<table>_<column>_gin`. Declare generated columns in the model with `pub const generated = .{"search_fr"};`: the mapper hydrates them on reads and skips them on `insert` and `update`. `db.SearchConfig.fromLocale("fr-CA")` maps `fr-*` to `french`, `en-*` to `english` and other locales to `simple`.

  ```zig
  const config = db.SearchConfig.fromLocale("fr");
  var q = db.from(Article, alloc);
  defer q.deinit();
  try q.whereSearch(.search_fr, term, .{ .config = config, .mode = .websearch });
  try q.orderByRank(.search_fr, term, .{
      .config = config,
      .weights = .{ .a = 1.0, .b = 0.4, .c = 0.2, .d = 0.1 },
  });
  const hits = try q.all(conn, alloc);
  ```

  `whereSearch` binds the configuration and term to `websearch_to_tsquery($n, $m)`; `.mode` also accepts `.plain` (`plainto_tsquery`) and `.phrase` (`phraseto_tsquery`). `orderByRank` orders by `ts_rank` descending, using PostgreSQL's default weights when `.weights` is omitted. Terms must stay valid until the compiled query is deinited. SQLite and MySQL return `error.Unsupported` when a search clause or rank order is compiled. Accent folding beyond PostgreSQL's text search configurations needs your own expression or helper.

## Batched Relation Loading and N+1 Diagnostics

Accessing a struct field never triggers a query. Load relations explicitly in one deduplicated `IN (...)` query (zero queries when empty):

```zig
const posts = try q.all(conn, ctx.allocator());
const authors = try db.load(conn, ctx.allocator(), posts.items, .author); // 1 query
const tags = try db.load(conn, ctx.allocator(), posts.items, .tags);       // 1 query
for (posts.items) |post| {
    const author_name = if (authors.get(post)) |a| a.name else "Unknown";
    const post_tags = tags.get(post);
    _ = .{ author_name, post_tags };
}
```

Wrap any `db.Conn` in `db.Tracker` in development or tests (zero overhead when omitted in production) to log N+1 warnings past a threshold or assert `tracker.expectQueryCount(3)` and `tracker.expectNoRepeatedQueries(1)`.

## Test Isolation (`Sandbox`) and Deterministic Factories

- **`db.testing.Sandbox.begin(conn)`** opens an outer transaction that always rolls back on `deinit()`. Calls to `begin()` / `commit()` / `rollback()` through `sandbox.conn()` translate transparently into `SAVEPOINT`s across SQLite, PostgreSQL and MySQL.
- **`db.Factory(Model, defaultsFn)`** provides deterministic sequence counters with `make`, `create` and `createMany` plus partial field overrides.
- **`bazig.testing.sweep(Case, .{})`** fails every database call of an operation in turn and checks the data after each one. See [Fail every database call](development.md#fail-every-database-call).

## Try `examples/data`

```sh
zig build data -- migrate:fresh --seed
zig build data
```

Set `DB_DRIVER=postgres` or `DB_DRIVER=mysql` with `DB_URL=...` to run the same binary against PostgreSQL or MySQL/MariaDB. See [Data performance](engineering/data-performance.md) for ORM vs. raw SQL and N+1 measurements.
