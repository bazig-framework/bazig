# Compatibility

Bazig supports exactly one Zig version per minor release. Bazig 0.1.1 supports Zig 0.17.1.

| Area | Supported | Evidence (2026-12-18) |
| --- | --- | --- |
| Zig | 0.17.1 | Every suite. |
| Production OS | Linux x86_64 and aarch64 | x86_64: WSL2 (kernel 6.18) runs of the fault suite, soak and benchmark gate. aarch64: `zig build check -Dtarget=aarch64-linux` compiles; nothing runs on it. |
| Development OS | Windows 11 | `zig build test`, `tests/cli.py` and the browser suites. macOS is unsupported. |
| PostgreSQL | 15 to 19 | 15 and 19 pass (below). 18 passes the fault suite. 16 and 17 are untested. |
| MySQL | 8.4 LTS and 9.x | `mysql:8.4` and `mysql:9` pass. |
| MariaDB | 11.4 LTS | `mariadb:11.4` passes. |
| SQLite | Bundled 3.55.0 and system | Bundled by default. `-Dsqlite=system` runs in CI on Linux; not rerun here. |
| Redis and Valkey | Redis 7 and Valkey 8 | `redis:7` and `valkey/valkey:8` pass. Redis 8 passes the fault suite. |
| Node | 24 LTS | Vite and Vue suites ran on 24.21.0. |
| Browsers | Chromium, Firefox, WebKit | `python tests/cross_browser.py` passes in all three through Playwright ([below](#browsers-and-screen-readers)). |

## Live server matrix

`python3 tests/compatibility.py [NAME ...]` starts each server in Docker on Linux or WSL2 and runs these steps against it. PostgreSQL runs `test-postgres`, MySQL and MariaDB run `test-mysql`, and all of them run `test-schema`, `test-mapper`, `test-factory`, `test-auth` and the live cache, queue, events, notifications and scheduler suites. Redis and Valkey run `tests/redis.py` (10 tests, including TLS and distributed locks) with the server in a container.

| Name | Image | Result |
| --- | --- | --- |
| `postgres-15` | `postgres:15-alpine` | pass |
| `postgres-19` | `postgres:19-alpine` | pass |
| `mysql-8.4` | `mysql:8.4` | pass |
| `mysql-9` | `mysql:9` | pass |
| `mariadb-11.4` | `mariadb:11.4` | pass |
| `redis-7` | `redis:7` | pass |
| `valkey-8` | `valkey/valkey:8` | pass |

Images are the floating tags of each line, so a rerun can pick up a newer patch release. The matrix runs the live database suites against the Linux build on WSL2; it does not rerun the Windows or aarch64 builds against these servers.

## Browsers and screen readers

`python tests/cross_browser.py` starts Journal and the SSE benchmark server, then `tests/cross_browser.mjs` drives each browser through Playwright: the public page renders with a document language, a first heading and no console errors; the sign-in form posts and reaches `/admin`; and an `EventSource` receives a server-sent event. Install Playwright with `npm install --prefix .zig-cache/playwright playwright` and `npx playwright install chromium firefox webkit` from that folder.

| Browser | Version | Result (2026-12-18, Windows 11) |
| --- | --- | --- |
| Chromium | 161.0.8219.4 | pass |
| Firefox | 162.0.1 | pass |
| WebKit | 27.2 (Playwright build) | pass |

The run covers Journal and the SSE route only. It is not a Safari run, and the Vue starters, the reference site and the Tiptap editor still have Chromium suites only. Linux and macOS browsers were not run.

The manual screen-reader pass (the reference site home, an article, a data page and the join form) was done by the maintainer in Microsoft Edge on Windows (2026-12-19) and passed with no findings reported.

