# Troubleshooting

Common setup, build and verification problems in Bazig. See [development](development.md) and [CONTRIBUTING](../CONTRIBUTING.md) for commands.

## Zig and SQLite

- **Wrong Zig version:** Bazig pins `0.17.1` in `build.zig.zon` and fails at compile time for another version. Install 0.17.1 with `zvm` or your package manager and reopen the shell.
- **SQLite download or hash mismatch:** let `zig build` fetch the lazy SQLite package into Zig's cache; a hand-written `zig fetch` entry can fail the hash check on Windows 0.17.1. If the default cache is denied in a sandbox, set `ZIG_GLOBAL_CACHE_DIR` to an absolute writable directory.
- **`-Dsqlite=system` fails:** install `libsqlite3-dev` on Linux. On Windows it links `winsqlite3.dll`, which ships with Windows 10+. In a minimal Linux environment without the development symlink, point `--search-prefix` at a directory containing `lib/libsqlite3.so -> /usr/lib/x86_64-linux-gnu/libsqlite3.so.0` (the symlink approach used for WSL release checks).
- **`error.Busy` or locked database:** SQLite allows one writer at a time. Keep transactions short, release pooled connections, and avoid holding a read cursor while writing on another connection. In tests, remember SQLite is private to one connection with `:memory:`, so use pool size 1 or a temporary file.
- **`error.RowsOpen`:** a statement ran while an earlier result on the same connection still had unread rows. Read them all or call `rows.deinit()` first. See [one result at a time](data.md#connecting-and-pooling).
- **`error.MigrationDrift`:** an applied migration was edited, renamed or removed. Restore it and put the change in a new migration. See [migrations](persistence.md#migrations-and-seeders).
- **Inbox fails on an unknown `delivery_key` column:** add `notifications.Inbox.deliveries_schema` to your migrations and run `migrate`.

## Node, npm and Vite

- **Node not needed for Zig-only builds:** ordinary `zig build`, MVC, API, minimal and web starters require no Node. Only running Vite (`bazig dev`, `npm test`, `npm run typecheck`, `npm run build`, `bazig build --release` on Vite projects) needs Node 24 and npm.
- **Install explicitly:** Bazig never runs `npm install`. Run `npm ci --no-audit --no-fund` in the project (or `npm ci --prefix examples/journal`, `examples/fullstack`) from the committed lockfile. `bazig dev` fails fast when `node_modules/vite` is missing.
- **`vue-tsc`/TypeScript errors:** Vue starters pin `typescript@6.0.3` because `vue-tsc@3.4.2` imports `typescript/lib/tsc`, which TypeScript 7 no longer exports. Keep 6.0.3 in Vue apps; CLI/client-only tests may use TypeScript 7 in `.zig-cache/typescript`.
- **Vite base path:** set `base: command === "build" ? "/build/" : "/"` in `vite.config.ts`. Production `Vite.tags` resolves `/build/...` from `.vite/manifest.json`; dev entries resolve at the Vite origin.
- **`bazig dev` port already in use:** pass `--vite-port=PORT` or `--vite-host=HOST`, set `APP_PORT=0` for an ephemeral backend port, or stop the stale Vite process. `bazig dev` supervises both processes with a Job Object on Windows and process groups on POSIX; interrupted startup leaves no orphan.
- **Inertia 409 hard reload:** a version mismatch between the loaded page and `X-Inertia-Version` triggers a full reload (`409 Conflict` + `X-Inertia-Location`). Clear a stale `public/build` directory or rebuild the Vite manifest after updating the backend.
- **`python tests/services_client.py` or `fullstack.py` reports "bad port":** browser Fetch APIs reject a fixed list of ports (for example 6667). The test harness selects a safe free port; if you write your own runner, avoid those ports.

## Templates, localization and assets

- **Template diagnostics:** read the filename, line, column and source excerpt. Partial errors add the inclusion chain. Blocks and partials must start and end in HTML text; dynamic element names, inline scripts/styles, event handlers, `<svg>` and MathML are rejected by design. Use `view.trusted` only for sanitized stored HTML.
- **Overflow and streaming:** `view.respond` buffers and returns `error.PageTooLarge` before committing headers; `view.stream` commits chunks and closes the connection on late failure. Pass request-owned models and keep backing storage alive through rendering.
- **Unknown translation key or placeholder:** the build fails with the key and locale. Add missing keys to the default `en` catalog first; other locales may omit translations for fallback but may not add unknown keys or change placeholders. Run `bazig lang:check --strict`.
- **Client catalog leaks server messages:** export only public domains with `bazig.lang(b, dep).typescript(dir, "en", &.{"common"})`; keep `validation.json` and `server.json` out of the browser type generator and `import.meta.glob` pattern.
- **Missing or stale fingerprints:** rebuild assets after changing files (`zig build build` in an app or `zig build` in the framework examples). A fingerprinted file whose bytes no longer match its manifest returns `error.AssetMismatch` (500), not 404. Register only manifest entries with `Mount.register`/`ViteMount`.

## HTTP, Identity and CSRF

- **403 "Reload the form and try again.":** the session CSRF token rotated after login, logout or a partial change, or the page used a stale token. Render the hidden `_csrf` field (forms) or send `X-CSRF-Token` (JSON/Fetch) from the current session; refresh session bootstrap after login.
- **401 with Bearer challenge:** bearer tokens are missing, expired or revoked. Check `store.resolveToken`, scopes and `auth.bearer(store, ctx, scope)`. CSRF/header failures are 403, not 401.
- **Session cookie not sent:** browsers send `Secure` cookies only over HTTPS; set `SESSION_SECURE_COOKIE=false` on local HTTP or serve behind TLS.
- **Body too large / 413 or 415:** ordinary routes buffer within `Config.body_bytes`; upload routes use `app.upload` limits (`max_bytes` plus multipart framing; `body_bytes` must be at least 4 KiB). Send the declared `Content-Type` for typed contracts.
- **Unhandled errors in production:** set `APP_ENV=development` only on loopback for diagnostic responses and `/docs`. Production hides internal errors; check the access log or handler cause.
- **Scalar `/docs` test client cannot reach an external API:** the CSP restricts scripts, styles, fonts, images and requests to the same origin and disables telemetry/AI tools. Use same-origin APIs or run requests with curl/the generated client.

## Tests, browsers and live services

- **Browser tests skip or fail:** set `BAZIG_CHROMIUM` to a Chrome/Edge executable path when it is not in a standard location, ensure no personal browser profile is reused, and close lingering processes if a test was interrupted. Tests use Node 24 native WebSocket + Chrome DevTools Protocol without extra packages.
- **TypeScript/client tests need tsc:** install TypeScript in `.zig-cache/typescript` (`npm install --prefix .zig-cache/typescript typescript@7.0.2`) or set `BAZIG_TSC`. Vite release checks use `.zig-cache/vite` (`npm install --prefix .zig-cache/vite vite@8.4.4`) or `BAZIG_REAL_VITE`.
- **Live PostgreSQL/MySQL/Redis tests skip:** export the documented `BAZIG_TEST_*_URL` variables (see `.env.example`/CI) using disposable databases and isolated `bazig_test_` namespaces. Hosted CI has not run locally because this checkout has no remote; run the same commands on your CI service.
- **Notification tests with queued locale jobs:** upgrade workers before producers. Invalid or stale locale tags fail with `InvalidLocale`; legacy jobs without a locale use the application default.
- **Journal editor absent or unstyled:** build the isolated frontend (`npm ci --prefix examples/journal`, `npm run build --prefix examples/journal`) and point `JOURNAL_ASSETS_DIR` at `examples/journal/public/build`. The CSS is embedded; without a manifest the native textarea remains as a working fallback.
- **Full-stack or Vue verification data persists:** each Python test uses a temporary SQLite database and isolated Chromium profile. If a process fails to stop, check for a lingering `bazig-*`/Chrome process and re-run; do not point tests at personal data.

## Services and workers

- **Jobs stay pending:** run a worker for the queue (`queue:work --stop-when-empty` for a drain, or a long-running `queue:work`). Publishing queues an `events` job that fans out `notify` jobs; `notify:work` delivers inbox/mail.
- **Permanent failures stay inspectable:** missing stored blobs fail permanently instead of retrying. Use `queue:failed`, restore the missing object or fix the cause, then `queue:retry ID`. Scheduler occurrences are at most once per schedule; check `schedule:status` and the worker health output.
- **Uploads disabled in services example:** set `ADMIN_TOKEN` to at least 32 characters; shorter tokens disable upload and publish routes by design.
- **Correlation IDs:** `ctx.correlation_id` flows through jobs, events, outbox relays and queued mail; inbound `X-Correlation-ID` is ignored unless `Config.adopt_correlation` is enabled behind a trusted proxy. Notification channel deliveries do not yet carry a correlation ID.
