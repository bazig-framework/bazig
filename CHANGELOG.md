# Changelog

## Unreleased

- **Deferred replies:** reading a header or cookie, or sending a compressed or conditional reply, from a `deferAfter` callback stopped the whole server on the `epoll` backend. The callback now sees a request without headers.
- **Cookies:** a reply carries every cookie set on it. Before, a second `setCookie` silently dropped the first, so a flash message set after signing in lost the session. `bazig.testing.Browser` keeps them all too.
- **Headers:** `ctx.setHeader` adds a header to any reply, also from middleware, and can override the defaults of an HTML page such as `cache-control`.
- **Error replies:** `app.onError` replaces the plain 404, 405, 500 and 503. New API projects reply with problem details and Journal shows its own 404 page.
- **Other origins:** `app.cors` lets browsers call an API from listed origins and answers their preflight requests. Public APIs configured with `*` send the same wildcard header even without an `Origin` header so caches can reuse the reply.
- **Files:** `sendFile` answers `If-None-Match` and single byte ranges, so downloads resume and videos seek. A 304 reply respects the request's keep-alive setting.
- **PostgreSQL:** a float parameter with a very large or very small value, such as `1e300`, no longer stops the program.
- **Database TLS:** `sslmode=require` and `verify-full` connect to MySQL and MariaDB. Before, every TLS connection to a server that asks for an optional client certificate failed, as these do by default. A server can no longer stop the program with an oversized TLS signature. `verify-full` refuses a certificate issued by one that is not a certificate authority, which Zig 0.17.1 accepts. Redis and SMTP use the same client and gain the same checks.
- **S3 and webhooks:** https refuses a certificate that no certificate authority issued, which Zig 0.17.1 accepts. Both now take a `services.HttpClient`, which has the API of `std.http.Client`.
- **MySQL:** `migrate:fresh` reports an error when it cannot turn foreign key checks back on.
- **Vue SPA starter:** the server returns the application for every page path. A page added to Vue Router no longer needs a Zig route to survive a refresh in production.
- **Server defaults:** Linux now defaults to the `epoll` backend (`epoll_connections = 4096`) so idle keep-alive browsers do not stall workers; the threaded backend closes keep-alive connections when all workers are occupied. Linux listeners enable `SO_REUSEADDR` for immediate restarts. Other platforms default to both reuse flags off. On systems where Zig sets the flags together, mismatched settings return `error.OptionUnsupported`. Startup warns when a route's stream limit exceeds `config.streams`. Stdin EOF logs a notice before stopping.
- **Error refusals & forms:** `ctx.form`, `ctx.queryParams`, `RateLimiter.allow`, `auth.authorize`, `auth.bearer` and `auth.Browser.verifyCsrf` now route through `app.onError` via `ctx.refuse` (and `bazig.forms` is exported). Form parsing skips empty `&` pairs, supports repeated keys via `form.all(name)`, and reports `error.TooManyFields` past `max_fields`.
- **Assets & views:** `assets.Manifest` caches ETags and pre-compresses embedded text assets (`gzip`, plus `br` when enabled). Registration checks embedded bytes against cached ETags. `Mount.serve` and `ViteMount.serve` negotiate `Accept-Encoding` with distinct ETags and `Vary: accept-encoding`. `view.render` buffers pages in request memory so mid-render errors still reach `app.onError`, and `view.renderCompressed` opts in to compressed HTML.
- **Native templates:** support `tel:` and `mailto:` in `href`, fixed root-relative prefixes with percent-escaped segments (`href="/people/{{ name }}"`), validated `srcset` and `sizes`, `<meta content>` (blocking `http-equiv`), `<link rel="canonical"|"alternate">`, `view.Head`, conditional boolean attributes (`selected?="{{ ... }}"`), dynamic `popovertarget`/`form`/`list`, slice/array `.len`, `else if`, `@for (list) |item, i|`, `@for … else`, and `views.folder("resources/views")` with automatic `@include` wiring.
- **Identity & notifications:** `auth.Browser` supports stateless signed guest cookies (`keyring`) so anonymous visits write no `sessions` rows, and throttles remembered-session renewal (`renew_after = 86400`). Issued and renewed sessions report the stored expiration time. Added `Store.registerInTx`, `Store.requestPasswordResetDeferred`, `Store.changePassword`, `Store.requestEmailChange`/`confirmEmailChange` (`auth.schema_v2`), `Store.sessions`/`revokeSession`, `Store.deleteUser`, and optional `?code=` links (`Identity.link_code`). `Dispatcher` carries optional `context` for co-hosted worker jobs and 3-argument `toMail`, reports `error.MissingMailer` on mail delivery rather than `queue`, and adds batched `queueMany` backed by `queue.Sql.pushBatch`.
- **Uploads, database, i18n & testing:** multipart uploads support `max_files` and `upload.files` with automatic cleanup (`Upload.discard`); `testing.Client.upload` and `testing.Browser.upload` encode multipart requests. Added `Conn.ping`, `Pool.ping`, `Conn.all(T, alloc, sql, args)` with column-count checking, and sentinel-terminated SQL string parameters (`@tagName`). `bazig_i18n` adds regional currency symbols (`en-CA`/`fr-CA` `$` for CAD) plus localized date styles, time zones (`i18n.Zone`) and relative time (`dateStyle`, `timeAt`, `ago`, and `Bound` helpers).
- **CLI:** `bazig new` works in existing folders (including `bazig new .`) and names the binary and deploy units after the project. `bazig serve` and `bazig dev` select a single executable from the current build and report missing or ambiguous output. Project commands warn when the CLI version differs from the project's Bazig version.

To upgrade, replace `std.http.Client` with `services.HttpClient` (from `bazig_services`) where you create the client for S3 or webhooks. Use `ctx.setCookie` or `ctx.setHeader` if you assigned `ctx.response.cookie`, which is gone. Files, assets and 304 replies now carry the cookies and headers set on the context, and a reply that sets a cookie is cached only if its `cache-control` is `private`. Failed requests reply with `cache-control: no-store`.

## 0.1.1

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
