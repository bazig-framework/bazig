# Security policy

## Supported versions

Security fixes go to the latest minor release. Bazig is pre-1.0, so an older minor line gets a fix only when the maintainers announce it.

| Version | Supported |
| --- | --- |
| 0.1.x | Yes |

Each minor release supports one Zig version. See [compatibility](docs/compatibility.md).

## Reporting a vulnerability

Report vulnerabilities through GitHub private vulnerability reporting: open the repository's **Security** tab and choose **Report a vulnerability**. Do not open a public issue, pull request or discussion. Include the affected version, the module, steps to reproduce and the impact you expect.

The maintainers agree on a disclosure date with you once a fix is ready. Fixes are listed in the [changelog](CHANGELOG.md).

## Scope

In scope: the framework modules in `src/`, the `bazig` CLI, the files it generates, and the examples. Out of scope: applications built with Bazig, issues that need a misconfiguration the documentation warns against, and vulnerabilities in third-party dependencies that do not affect Bazig. Report those upstream. The [dependency inventory](docs/dependencies.md) lists them.

## Secure defaults

- The server listens on `127.0.0.1`. Deploy it behind the TLS proxy that `bazig new` generates in `deploy/`. The proxy receives slow uploads in full first, because each would otherwise hold a worker. nginx also buffers replies; behind Caddy, set `BAZIG_EPOLL_CONNECTIONS` if you send replies of several megabytes.
- Diagnostics pages need `APP_ENV=development` and `APP_DEBUG=true`. Metrics and API documentation are off or on loopback unless enabled.
- Browser sessions are random server-side tokens in `HttpOnly`, `SameSite=Lax` and `Secure` cookies. State-changing forms need the session's CSRF token.
- Passwords use Argon2id with OWASP parameters.
- Connect to remote PostgreSQL, MySQL and Redis servers with `sslmode=verify-full` (or `.verify_full`). The other modes do not verify the server.
