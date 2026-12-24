# Bazig

A full-stack web framework for Zig.

Bazig aims to make a complete web application easy to build while leaving memory ownership, I/O and deployment under the developer’s control.

[Documentation](https://www.bazig.tech/docs) · [API reference](https://www.bazig.tech/api) · [Benchmarks](docs/engineering/benchmarking.md) · [Compatibility](docs/compatibility.md) · [llms.txt](https://www.bazig.tech/llms.txt) · [Changelog](CHANGELOG.md)

## At a glance

| Area | Details |
| --- | --- |
| Toolchain | Zig 0.17.1 (one supported Zig version per minor release) |
| Platforms | Linux x86_64 production (aarch64 compiles), Windows 11 & Linux development; macOS unsupported |
| HTTP & realtime | HTTP/1.1, opt-in Linux `epoll`, optional OpenSSL 3 TLS, gzip/Brotli, SSE, WebSockets |
| Databases & ORM | Bundled SQLite 3.55.0 (or `-Dsqlite=system`), pure-Zig PostgreSQL, MySQL 8.4/9.x, MariaDB 11.4 |
| Services | Memory/SQL/Redis 7/Valkey 8 cache, local/S3 storage, queues, events, mail, scheduler |
| UI & APIs | Native `.bz.html` templates, i18n, Vue 3, Inertia, typed contracts, OpenAPI 3.1, TypeScript clients |
| Security defaults | Loopback bind, `HttpOnly`/`SameSite=Lax`/`Secure` sessions, CSRF, Argon2id, key rotation |
| License | MIT (0.1.0 pre-1.0) |

## Status

Bazig 0.1.0 is pre-1.0. It targets Zig 0.17.1, Windows development and Linux deployment. It covers HTTP/1.1, Server-Sent Events and WebSockets, SQLite, PostgreSQL and MySQL/MariaDB, account management, background services, native templates and Vue starters. See the [compatibility matrix](docs/compatibility.md) for the tested versions and platforms.

OTLP export and macOS are outside the supported scope. Run behind a buffering reverse proxy in production. Slow HTTP connections can hold a worker while the request or response is in progress. See [deployment](docs/deployment.md).

Minor releases can change the public API. A public symbol normally goes through one minor release of deprecation before removal. Security fixes can require immediate breaking changes. See [API stability](docs/api-stability.md).

## Statut

Bazig 0.1.0 précède la version 1.0. Le framework utilise Zig 0.17.1 et cible le développement sous Windows et le déploiement sous Linux. Il couvre HTTP/1.1, les événements envoyés par le serveur (SSE) et WebSocket, SQLite, PostgreSQL et MySQL/MariaDB, la gestion des comptes, les services en arrière-plan, les modèles natifs et les projets de départ Vue. La [matrice de compatibilité](docs/fr/compatibilite.md) précise les versions et plateformes vérifiées.

L’export OTLP et macOS sont hors du périmètre pris en charge. En production, placez Bazig derrière un proxy inverse avec mise en mémoire tampon. Une connexion HTTP lente peut mobiliser un thread de traitement pendant la lecture de la requête ou l’envoi de la réponse. Voir le [guide de déploiement](docs/fr/deploiement.md).

Les versions mineures peuvent modifier l’API publique. En règle générale, un symbole public est signalé comme obsolète pendant une version mineure avant sa suppression. Un correctif de sécurité peut imposer une rupture de compatibilité immédiate. Voir la [politique de stabilité de l’API](docs/fr/stabilite-api.md).

## Create your first application

See the [one-command installer](https://www.bazig.tech/docs/quickstart) for Linux and Windows. It requires Zig 0.17.1 and Git.

From the framework checkout with Zig 0.17.1 in PowerShell, run the following commands.

```powershell
zig build install-cli
$env:Path = "$PWD\zig-out\bin;$env:Path"
Set-Location ..
bazig new journal --api
Set-Location journal
bazig routes
bazig test
bazig serve
```

Open [the generated posts endpoint](http://127.0.0.1:8000/api/posts/42). Edit `src/controllers/posts.zig` and save to rebuild. Press Enter to stop. The [developer guide](docs/development.md) covers Linux setup, local dependencies, templates, validation, logging and tests.

For a complete create, read, update and delete example, run `bazig new notebook --mvc`. Add `--auth` to keep notes private to each account. See [MVC notes](docs/development.md#mvc-notes), [file generators](docs/generators.md) and the [Vue starters](docs/vue.md).

## Try the identity starter

```powershell
bazig new accounts --auth
Set-Location accounts
bazig migrate
bazig test
bazig serve
```

Open `/register` (or pass `--registration=closed` and use `bazig admin:create NAME`), copy the one-time code from the development terminal to verify your email, then sign in and create a read-only profile token. Identity starters also accept `--db=postgres` or `--db=mysql`. The [identity guide](docs/identity.md) covers password recovery, policies, optional roles and replacing the development notifier.

## Build a signed-in web application

```powershell
bazig new notes --web
Set-Location notes
bazig migrate:fresh --seed
bazig serve
```

Sign in as `demo` with the passphrase `bazig demo passphrase` to write private notes. The project contains SQLite migrations, a seeder, a login page, a protected form and HTTP tests. The [persistence guide](docs/persistence.md) explains connections, transactions, migrations, forms and sessions.

## Run Bazig Journal

```sh
zig build journal -- migrate:fresh --seed
zig build journal
```

Open the printed URL to read the seeded articles, browse categories and search with SQLite FTS5. Sign in at `/login` as `editor` with `journal demo passphrase` to edit articles, preview drafts, publish and upload images. See the [Journal guide](docs/journal.md) and the [Linux deployment guide](docs/deployment.md).

## Run the services example

```sh
zig build services -- migrate
zig build services -- seed
zig build test-services-example
```

Uploads, background processing, cache invalidation, events, inbox and mail notifications, scheduling and failure recovery work together on SQLite. Representative routes also expose typed contracts, OpenAPI and a generated Fetch client (`docs/services.md#typed-api-and-generated-client`).

## Run the full-stack example

```sh
npm ci --prefix examples/fullstack
npm run build --prefix examples/fullstack
zig build fullstack -- migrate:fresh --seed
zig build fullstack
```

The example combines Identity, ownership policies, persistent project CRUD through Inertia Vue pages and a generated typed client, English and French interfaces, validation and inbox/mail notifications. Sign in as `demo` with `bazig demo passphrase`. See the [full-stack guide](docs/fullstack.md).

## Serve the example API

From this checkout with [Zig 0.17.1](https://ziglang.org/download/), run `zig build serve`. Open [the greeting](http://127.0.0.1:8000/hello/Ada) to see `{"hello":"Ada"}`. Press Enter to drain requests and exit. Set `APP_PORT=0` for a free port and use the URL printed at startup.

```zig
const bazig = @import("bazig");

fn hello(ctx: *bazig.Context) !void {
    try ctx.json(.{ .hello = ctx.param("name").? });
}
```

Register the handler with `try app.get("/hello/:name", hello);` before `app.finalize();`. The [runnable API](examples/api/main.zig) includes startup, middleware, an echo endpoint and streaming. See the [HTTP guide](docs/http.md) for configuration, resource limits, request lifetimes and shutdown.

## Build and test

Run these commands from the repository root on Windows or Linux.

```sh
zig version
zig build
zig build test --summary all
zig build run
```

The [example](examples/hello-world/main.zig) imports `bazig` and writes one JSON line to standard output.

```json
{"framework":"Bazig","version":"0.1.0"}
```

The default build installs `bazig`, `hello-bazig`, `bazig-api`, `bazig-chat`, `bazig-web`, `bazig-journal`, `bazig-data`, `bazig-services`, `bazig-auth` and `bazig-fullstack` in `zig-out/bin`. The first build downloads the pinned SQLite source once into Zig's cache. No database server, JavaScript runtime or other network service is needed for SQLite; set `DB_DRIVER=postgres|mysql` and `DB_URL` on `bazig-data` to target PostgreSQL or MySQL/MariaDB.

## Use the package locally

For a Zig application in a sibling directory of this checkout named `framework`, add the following entry to the application's `build.zig.zon`.

```zig
.dependencies = .{
    .bazig = .{ .path = "../framework" },
},
```

In the application's `build.zig`, pass its target and optimization settings to the dependency.

```zig
const dep = b.dependency("bazig", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("bazig", dep.module("bazig"));
```

Use `const bazig = @import("bazig");` in Zig code. Add `dep.module("bazig_sqlite")` the same way for persistence. The public value `bazig.version` is a static `[]const u8` taken from the package manifest. The caller never frees it. The example propagates write and flush errors.

## Explore

| Question | Start here |
| --- | --- |
| How do PostgreSQL, MySQL, Query Builder and ORM work? | [Data guide](docs/data.md) and [Data performance](docs/engineering/data-performance.md) |
| How do storage, queues, events, mail and scheduling fit together? | [Services guide](docs/services.md) |
| How does Bazig Journal work? | [Journal guide](docs/journal.md) and [Linux deployment](docs/deployment.md) |
| How do Identity, Inertia and typed APIs fit together? | [Full-stack guide](docs/fullstack.md) |
| How do I publish an Atom feed? | [Feed guide](docs/feed.md) |
| How do I expose Prometheus metrics? | [Metrics guide](docs/metrics.md) and [observability](docs/observability.md) |
| How do I go from a new app to production? | [Tutorial](docs/tutorial.md) and [deployment](docs/deployment.md) |
| How do I push live updates to browsers or use WebSockets? | [Realtime](docs/realtime.md) |
| How do I test what happens when a database, disk or mail server fails? | [Failure sweeps](docs/development.md#fail-every-database-call) |
| What may change between releases? | [API stability](docs/api-stability.md) |
| How do I write a third-party module? | [Module convention](docs/modules.md) |
| How do I sign cookies or URLs and rotate keys? | [Signing keys](docs/keys.md) |
| Where can I find recipes and help? | [Cookbook](docs/cookbook.md) and [troubleshooting](docs/troubleshooting.md) |
| Guides en français | [Démarrage](docs/fr/demarrage.md) |
| How fast is Journal on Linux? | [Journal performance](docs/engineering/journal-performance.md) and [benchmark method](docs/engineering/benchmarking.md) |
| How do I store data and protect forms? | [Persistence guide](docs/persistence.md) |
| Why these choices? | [Architecture](docs/engineering/architecture.md) |
| How do I check my changes? | [Contributing](CONTRIBUTING.md) |
| What has changed? | [Changelog](CHANGELOG.md) |

Bazig is [MIT licensed](LICENSE). Applications consuming Bazig own their code, content and release schedules.
