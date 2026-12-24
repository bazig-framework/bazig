# Architecture and design philosophy

**Bazig — A full-stack web framework for Zig.** Build expressive, reliable web applications with explicit control over performance, memory and deployment.

## What exists today

The package manifest owns the version and compiler pin. The build exposes the core module, `bazig`, rooted at [src/root.zig](../../src/root.zig), the driver-free [bazig_db](../../src/db/root.zig) SQL/ORM layer, and three independently importable drivers: [bazig_sqlite](../../src/sqlite/root.zig), [bazig_postgres](../../src/postgres/root.zig) and [bazig_mysql](../../src/mysql/root.zig). Core `bazig` never links any database driver. [Application](../../src/application.zig) owns configuration, middleware and route registrations (including streamed upload routes). [Server](../../src/server.zig) supplies bounded execution, [shutdown](../../src/shutdown.zig) listens for POSIX signals and optional standard-input EOF, while the [HTTP adapter](../../src/http.zig) handles protocol details, query decoding, file streaming and [multipart uploads](../../src/multipart.zig). [html.sanitize](../../src/html.zig) regenerates allowlisted article markup without allocating. See the [HTTP guide](../http.md), [persistence guide](../persistence.md) and [Data guide](../data.md). [Bazig Journal](../../examples/journal/main.zig) (`bazig-journal`) and [examples/data](../../examples/data/main.zig) (`bazig-data`) exercise the full stack. Running any executable is an explicit build step.

The optional [bazig_auth](../../src/auth/root.zig) module uses Bazig HTTP and a borrowed `bazig_db.Conn`. Its portable migrations and [starter](../identity.md) work independently of Journal's SQLite-specific identity store. Applications opt into a second migration for role-based permissions.

The full-stack foundations are separate optional modules that build on the same core without coupling it to Vue, Node or a database driver: [bazig_view](../../src/view/root.zig) compiles native `.bz.html` templates, [bazig_assets](../../src/assets/root.zig) fingerprints and serves static files and Vite manifests, [bazig_i18n](../../src/i18n/root.zig) compiles translation catalogs and selects locales, [bazig_typescript](../../src/typescript/root.zig) renders Zig types to TypeScript, [bazig_openapi](../../src/openapi/root.zig) exports OpenAPI 3.1 and generated Fetch clients from typed contracts, [bazig_inertia](../../src/inertia/root.zig) serves server-driven Vue pages, and [bazig_feed](../../src/feed/root.zig) streams Atom 1.0 feeds. [examples/fullstack](../../examples/fullstack/src/main.zig) (`bazig-fullstack`) combines Identity, policies, SQLite CRUD, Inertia pages, typed APIs, localization and notifications; [examples/journal](../../examples/journal/main.zig) demonstrates incremental adoption of native views, fingerprinted assets, localization and an isolated editor; [examples/services](../../examples/services/main.zig) exposes typed contracts alongside background workers. [examples/data](../../examples/data/main.zig) exercises the database drivers.

## Ten engineering principles

1. **Explicit ownership.** Name the owner and invalidation point of each resource.
2. **Predictable performance.** Make allocation, I/O and query costs understandable.
3. **Productive defaults.** Give common operations a short, documented path.
4. **Progressive complexity.** Small applications can omit unused services.
5. **Compile-time confidence.** Validate known types and contracts before execution.
6. **Composability.** Expose components independently where practical.
7. **Escape hatches.** Allow direct control of allocators, SQL and I/O.
8. **Documentation first.** Teach public behavior through working examples.
9. **Evidence-driven engineering.** Publish reproducible measurements with their limits.
10. **Deployment simplicity.** Keep single-host operation practical.

## HTTP request path

```text
application startup → validate config → register routes → freeze route table
                                                          │
bounded transport → request context → middleware → route handler → response
                           │                           │
                  request allocator             explicit services
```

The application owns configuration, routes and service pools. A connection owns transport buffers across keep-alive requests. A request owns temporary values until response completion or cancellation. Treat received slices as borrowed and document earlier invalidation points such as opening a body reader. Copy data retained by a job or cache into memory owned by that service. Manual allocations stay the caller’s responsibility unless an API explicitly transfers ownership.

Inject I/O into the transport. Bound concurrency and buffer retention independently. Stop accepting during shutdown, drain in-flight work within the configured deadline and release resources on success and error. Use in-process handlers for fast feature tests and a real listener for transport behavior.

ORM, queues, storage, views and frontend integration build on these boundaries. The core has no dependency on Journal, a database driver or Vue.
