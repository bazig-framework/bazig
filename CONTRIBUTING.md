# Contributing to Bazig

Start from a buildable `main` and use a short-lived branch, for example `feat/http-server`. Use conventional commits such as `test(http): cover graceful shutdown`. Describe user-visible behavior.

## Reproduce a change

Use Zig 0.17.1. The workflow runs these commands natively on Windows and Linux.

```sh
zig fmt --check build.zig build.zig.zon src tests examples benchmarks cli
zig build
python tests/cli.py -v
python tests/docs.py
python -B tests/make.py -v
python tests/feed.py -v
python tests/metrics.py -v
python tests/chat.py -v
python tests/journal.py
python tests/journal_editor.py -v
python tests/services_client.py -v
python tests/services_browser.py -v
python tests/fullstack.py -v
npm install --prefix .zig-cache/typescript typescript@7.0.2
python tests/typescript_build.py -v
python tests/contract_build.py -v
python tests/openapi_build.py -v
python tests/client_build.py -v
npm install --prefix .zig-cache/vite vite@8.4.4
python tests/frontend_tooling.py -v
python tests/vue_spa.py -v
python tests/inertia_vue.py -v
python -B tests/vue_identity.py -v
zig build test --test-timeout 15s --summary all
zig build test --test-timeout 15s -Doptimize=safe
zig build test --test-timeout 15s -Dsqlite=system
zig build bench -Doptimize=fast
zig build bench-data -Doptimize=fast
zig build bench-services -Doptimize=fast
python tests/redis.py <redis-server> --bench
zig build test-worker-recovery
zig build -Doptimize=fast
python benchmarks/loopback.py --count 1000
python3 tests/compatibility.py   # Docker on Linux or WSL2: oldest and newest supported servers
python tests/api_surface.py   # fails on an unreviewed public API change; --update after review
python benchmarks/gate.py   # Linux or WSL2 only; before each release
```

The first build downloads the pinned SQLite source into Zig's global cache and unpacks it into `zig-pkg/`. Let `zig build` fetch it. A cache entry created by a manual `zig fetch` on Windows failed the hash check with Zig 0.17.1. The system SQLite check needs `libsqlite3-dev` on Linux and uses `winsqlite3.dll` on Windows. The CLI end-to-end tests and loopback client require Python 3.10 or later. Run `zig build run` to view the example. Use `zig build check -Dtarget=x86_64-linux` to compile all targets from Windows. Runtime behavior requires native execution. If a sandbox denies the default cache, set `ZIG_GLOBAL_CACHE_DIR` to an absolute writable directory such as `$PWD\.zig-cache\global` in PowerShell.

On Linux (WSL2 is the reference host), run the services fault suite with Docker after `zig build -Doptimize=ReleaseSafe`: `python3 tests/fault_suite.py -v`. It starts its own `postgres:18-alpine` and `redis:8-alpine` containers and removes them. The soak lasts an hour; set `FAULT_SOAK_SECONDS` to shorten it, or select cases with `-k`. In WSL2, keep the VM alive while containers run, because an idle shutdown stops them.

Run `zig build test-auth --test-timeout 15s` for identity and starter tests. SQLite always runs. Set `BAZIG_TEST_POSTGRES_URL` or `BAZIG_TEST_MYSQL_URL` in the environment or a local .env for live checks. Use disposable test servers with privileges to create and drop isolated test schemas or databases. Each identity run uses a unique `bazig_test_identity_` prefix. Keep credentials out of Git.

## Definition of done

- Describe the observable behavior and get a failing test before implementing it. Keep uncertain design experiments isolated. Test a regression before fixing it.
- Provide runnable examples for public APIs. Describe ownership, lifetime, failure paths and cleanup in their doc comments. Cover allocation failures for allocating code.
- Run unit and relevant integration tests. Verify Windows and Linux behavior. Record unexecuted checks explicitly.
- Measure performance-sensitive work with the [benchmark protocol](docs/engineering/benchmarking.md). Explain additional complexity with measured evidence.
- Format Zig sources. Justify and pin new dependencies. Update the changelog for user-visible changes.
- Keep identifiers and canonical documentation in English. When changing a translated guide, review its French counterpart and update its `source-sha256` marker with the hash reported by `python tests/docs.py`.

## Comments and documents

- Let names, types and tests carry meaning. Write a comment only for what code cannot say: ownership and lifetime, safety invariants, non-obvious platform or Zig 0.17.1 behavior, and security rationale. Public `///` docs follow the same rule and state ownership, lifetime, error or thread contracts.
- When code needs a comment to be understood, or a comment disagrees with the code, fix the root cause in the code rather than trusting the description.
- Track documents that stay true with the code: guides, the changelog and contributor instructions.
- Keep temporary plans, notes and progress logs out of Git.

## Releases

Use semantic versions and `v` tags. Document breaking changes throughout 0.x. From 1.0 onward, preserve public compatibility within a major version and provide migration guides for breaking releases. Verify native checks, release modes, installation, examples and upgrade notes before tagging. Include checksums with distributed binaries. A package version in the manifest alone does not indicate a published release.
