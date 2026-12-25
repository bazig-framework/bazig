# Changelog

## Unreleased

- **CLI:** `bazig serve` ignores `src/generated/`, so a build step that writes there no longer triggers another build. `bazig build --release` runs Vite only when `package.json` mentions it, so a project can keep a `package.json` for other tools. If your project runs Vite through another tool, list `vite` in `package.json`, or the release is built without the frontend.
- **SQLite:** pooled connections reuse prepared statements and skip SQLite's own locking. Safe builds compile the bundled SQLite without undefined-behavior checks.
- **HTTP:** the `epoll` backend no longer enters the kernel to read the clock. The threaded backend sends pages of up to 16 KiB in one write.
- **Memory:** safe builds no longer commit request buffers that are never used.
- **Journal:** faster search and listings. Run `migrate` to apply `0005_category_feed`.

## 0.1.0

First public release of Bazig, targeting Zig 0.17.1 on Windows development and Linux deployment.

- **HTTP/1.1 & realtime:** typed route contracts, middleware, validation, streaming uploads, Server-Sent Events, WebSockets (`app.websocket` / `ctx.websocket`), opt-in Linux `epoll` backend, optional Linux OpenSSL 3 TLS (`-Dtls=openssl`) and gzip/Brotli compression.
- **Data layer:** SQLite (bundled 3.55.0 or `-Dsqlite=system`), pure-Zig PostgreSQL and MySQL/MariaDB drivers, typed schema and query builders, Data Mapper ORM, batched relations, pooled connections, and migrations (including inserted migrations).
- **Identity & security:** account registration, verification and recovery, cookie sessions with CSRF protection, scoped API tokens, authorization policies, Argon2id passwords, and signing-key rotation.
- **Views, frontend & APIs:** native `.bz.html` templates, fingerprinted assets, localization catalogs, Vue 3 and Inertia starters, OpenAPI 3.1 export, and generated typed Fetch clients.
- **Application services:** storage (local and S3), cache (memory, SQL, Redis/Valkey), queues, events, inbox and SMTP mail notifications with idempotent retry delivery, and scheduler.
- **Fault testing:** `bazig.testing.sweep` for database, storage, crash, mail, Redis, webhook, and application HTTP failure injection.
- **Tooling & operations:** `bazig` CLI (`zig build install-cli`, per-user Linux/Windows installers, live reload, scaffolding, routes, migrations, checks), health checks, Prometheus metrics, and Linux deployment templates.

Check the [supported platforms and services](docs/compatibility.md) and the [public API policy](docs/api-stability.md). Core guides are available in [French](docs/fr/demarrage.md).
