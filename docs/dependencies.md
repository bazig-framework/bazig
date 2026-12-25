# Dependency inventory

Bazig keeps its core on the Zig standard library. This page lists everything else a Bazig build, generated application or deployment pulls in, as of 0.1.1. Update it with every dependency change. [SECURITY.md](../SECURITY.md) explains how to report a vulnerability.

## Toolchain and standard library

| Component | Version | Used for |
| --- | --- | --- |
| Zig | 0.17.1 | Compiler and standard library. The only supported version. |
| `std.crypto` | Zig 0.17.1 | Argon2id passwords, SHA-256 digests, HMAC-SHA256 signing, webhook signatures, SCRAM-SHA-256, MySQL RSA-OAEP password encryption, S3 SigV4 and the TLS 1.2/1.3 client. |
| `std.http` | Zig 0.17.1 | HTTP/1.1 server parsing and the webhook and S3 clients. |

Bazig has no third-party Zig packages.

## Fetched by `build.zig.zon`

Both are lazy: a build fetches them only when a module needs them. The Zig package hash pins the content.

| Package | Version | License | Fetched when | Source |
| --- | --- | --- | --- | --- |
| SQLite amalgamation | 3.55.0 | Public domain | Bundled SQLite is used (the default) | sqlite.org. The published SHA3-256 is in `build.zig.zon`. |
| Scalar API Reference | 1.88.1 | MIT | An application registers API documentation | npm `@scalar/api-reference`. The npm integrity is in `build.zig.zon`. |

`-Dsqlite=system` links the system SQLite instead. Its version and patches then come from the operating system.

## Optional Linux system libraries

Default builds link no external TLS or compression libraries. Two opt-in build flags link system libraries on Linux only:

| Option | Library | Used for |
| --- | --- | --- |
| `-Dtls=openssl` | System OpenSSL 3 (`libssl`, `libcrypto`) | Optional direct HTTPS (TLS 1.2/1.3, HTTP/1.1 ALPN, live certificate reload) via `Config.tls` |
| `-Dbrotli=system` | System Brotli encoder (`libbrotlienc`) | Optional Brotli negotiation in `ctx.sendCompressed` (pure-Zig gzip via `std.compress.flate` is always built in) |
| `-Dtls-lib-dir=<path>` | Extra library search directory | Optional path searched for `libssl`/`libcrypto`/`libbrotlienc` when either flag above is enabled |

## Servers the drivers talk to

The drivers are Bazig code. The servers are deployment dependencies, supported as [compatibility](compatibility.md) lists: PostgreSQL 15–19, MySQL 8.4 and 9.x, MariaDB 11.4, Redis 7 and Valkey 8. SMTP servers and S3-compatible object stores are reached over the standard protocols.

## Generated applications

Vue starters (`--vue`, `--vue --spa`) pin exact versions in `package.json` and commit `package-lock.json`.

| Package | Version | Starter | Kind |
| --- | --- | --- | --- |
| `vue` | 3.5.47 | Both | Runtime |
| `@inertiajs/vue3` | 3.11.0 | `--vue` | Runtime |
| `vue-router` | 5.7.1 | `--vue --spa` | Runtime |
| `vite`, `@vitejs/plugin-vue` | 8.4.4, 6.1.1 | Both | Build |
| `tailwindcss`, `@tailwindcss/vite` | 4.3.5 | Both | Build |
| `typescript`, `vue-tsc` | 6.0.3, 3.4.2 | Both | Build |
| `vitest`, `@vue/test-utils`, `happy-dom` | 5.1.2, 2.6.0, 21.0.4 | Both | Test |

Transitive packages are in each lockfile. Run `npm audit` in the application. Bazig does not scan them.

The examples add TipTap 3.35.2 (`examples/journal`) and the same Vue and Inertia versions (`examples/fullstack`).

## Deployment files

| Item | Pin | Note |
| --- | --- | --- |
| Build image | `debian:bookworm-slim` | Pinned by digest. |
| Zig download | `ZIG_VERSION=0.17.1` from ziglang.org | SHA-256 checked in the Dockerfile (`ZIG_SHA256`). |
| Runtime image | `gcr.io/distroless/static-debian12:nonroot` | Pinned by digest. Runs as a non-root user. |
| Caddy or nginx | Operating system package | Chosen by the operator. |

## Continuous integration

`.github/workflows/ci.yml` uses `actions/checkout@v7.0.1`, `actions/setup-node@v4` (Node 24) and `mlugg/setup-zig@v2.2.1`, pinned by commit with the tag in a comment, and pins the `postgres:17` and `mysql:8.4` service images by digest. Update a pin by resolving the new tag to its commit or digest. Test suites install Python, Playwright and Docker images on the runner; they do not ship.
