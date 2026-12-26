# Deploying a Bazig application

A Bazig application is one static Linux binary behind a reverse proxy that terminates TLS. Every `bazig new` starter writes the files for it. This guide covers those generated files, the production check, backups and updates, then follows Bazig Journal as a worked example on systemd. The [tutorial](tutorial.md) walks a new application through the same steps. No Kubernetes or platform-specific guides are provided.

## Generated deployment files

Every `bazig new` starter writes a `deploy/` folder and a `.dockerignore`: `Caddyfile`, `nginx.conf`, `NAME.service` (hardened systemd unit), `NAME.env.example` and a multi-stage `Dockerfile` that builds a static `x86_64-linux-musl` binary and runs it on a distroless non-root base. Replace `NAME.example.org`, then follow the steps above with the starter's name. The application listens on `127.0.0.1:8000`.

Both proxy files let [server-sent events](http.md#server-sent-events) stream. Linux defaults to the `epoll` backend (`epoll_connections = 4096`), so idle keep-alive browsers and slow clients hold no worker; on non-Linux hosts the threaded backend closes keep-alive connections once every worker is busy. Because `epoll` runs handlers inline on the worker reactor, avoid long synchronous waits on request threads (use `ctx.deferAfter`, `Store.requestPasswordResetDeferred` or background jobs for slow work). Linux enables `SO_REUSEADDR` for immediate restarts and keeps the port exclusive: each `epoll` worker has its own `SO_REUSEPORT` socket so connections spread evenly, but a second server is refused unless `reuse_port` is set. Other platforms default to both flags off. On systems such as macOS where Zig sets both options together, `reuse_address` and `reuse_port` must match or startup returns `error.OptionUnsupported`. Browsers allow six HTTP/1.1 connections per origin and Bazig speaks HTTP/1.1 only, so serve SSE through an HTTP/2 proxy (Caddy does by default; nginx has `http2 on`). The application already sends `Cache-Control: immutable` for fingerprinted assets, so the proxies pass it through. Both also forward [WebSocket](realtime.md#websockets) upgrades: Caddy by default, nginx through the `map` block and the `Upgrade` and `Connection` headers.

When `build.zig.zon` uses a path dependency (the default until a package is published), the generated Dockerfile copies the framework from a BuildKit named context, and its first line gives the command, for example `docker build -f deploy/Dockerfile --build-context bazig=../framework -t shop .`. The framework's `.dockerignore` keeps its caches out of that context. Generate the project with `BAZIG_PACKAGE_URL` and `BAZIG_PACKAGE_HASH` for a self-contained build. Vue starters add a Node stage that runs `npm ci && npm run build`.

### Check the configuration

`bazig deploy:check` loads `.env` and the process environment, as the server does, and exits 1 on errors:

| Finding | Level |
| --- | --- |
| `APP_ENV=development` or `APP_DEBUG=true` | error |
| `DB_URL` with a `CHANGE_ME` or `postgres:postgres@` credential | error |
| `BAZIG_APP_KEY`/`BAZIG_PREVIOUS_KEYS` set but not Base64 of 32 to 64 bytes | error |
| Pending migrations (runs `zig build run -- migrate:status` in the project directory, so `zig` must be on `PATH`; skipped with a note when it cannot run) | error |
| `SESSION_SECURE_COOKIE` not `true`, `BAZIG_APP_KEY` unset | warning |
| SSE or WebSocket routes registered (`bazig routes` marks them `sse` or `websocket`) | warning |
| `APP_HOST` not `localhost` or a loopback address; each connection holds a worker, so run behind a buffering proxy. Expected in the generated container image, which listens on `0.0.0.0` for a proxy on the container network | warning |
| A `redis://` URL to a host other than `localhost` or a loopback address, in any variable | warning |
| An `http://` URL to such a host in a variable whose name contains `S3` | warning |

Run it with the production environment loaded, for example `set -a; . /etc/NAME/NAME.env; set +a; bazig deploy:check`.

### Back up PostgreSQL

Dump the database and copy the storage directory together, then restore both into an empty host:

```sh
pg_dump --format=custom --file=app.dump "$DB_URL"
tar -C /var/lib/NAME -czf storage.tgz media
# restore
createdb app && pg_restore --dbname=app app.dump
tar -C /var/lib/NAME -xzf storage.tgz
```

SQLite starters use `bazig db:backup PATH` as described below.


## Worked example: Bazig Journal on systemd

Journal runs as one process on one host with a SQLite database and an image directory. The steps assume a systemd distribution and an unprivileged `journal` account, and the files live in [examples/journal/deploy](../examples/journal/deploy). A generated starter has the same shape, with `NAME` in place of `journal`.

### Build

Build on any machine with Zig 0.17.1. ReleaseSafe keeps safety checks, which suits a public service.

```sh
zig build -Doptimize=ReleaseSafe --prefix /opt/journal          # on the Linux host
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-gnu --prefix out/linux   # from Windows
```

Copy `bin/bazig-journal` to `/opt/journal/bin/` on the host. The binary includes SQLite and Journal's fingerprinted stylesheet, so the host needs no database packages or Node for the public site and textarea editor.

To enable the isolated Tiptap editor bundle, build the frontend explicitly on a machine with Node 24 and npm, then copy its Vite output beside the binary:

```sh
npm ci --prefix examples/journal
npm run build --prefix examples/journal
sudo install -d -m 755 /opt/journal/public
sudo cp -r examples/journal/public/build /opt/journal/public/
```

Set `JOURNAL_ASSETS_DIR=/opt/journal/public/build` in the service environment. Without that directory, Journal still serves the embedded stylesheet and falls back to the native HTML textarea.


### Prepare the host

```sh
sudo useradd --system --home /var/lib/journal --shell /usr/sbin/nologin journal
sudo install -d -o journal -g journal -m 750 /var/lib/journal /var/lib/journal/media
sudo install -d -m 750 /etc/journal
sudo install -m 640 -g journal examples/journal/deploy/journal.env.example /etc/journal/journal.env
```

Edit `/etc/journal/journal.env`. Keep `APP_HOST=127.0.0.1` so only the proxy can reach the process, and keep `SESSION_SECURE_COOKIE=true` behind HTTPS.

| Variable | Meaning |
| --- | --- |
| `APP_ENV=production` | Hides internal errors and stops only on SIGINT or SIGTERM |
| `APP_HOST`, `APP_PORT` | Loopback address the proxy forwards to |
| `BAZIG_WORKERS` | Concurrent connections, and the size of the database pool |
| `DB_DATABASE` | The SQLite file. WAL adds `-wal` and `-shm` files beside it |
| `MEDIA_DIR` | Uploaded images. Uploads stream through `MEDIA_DIR/.uploads` |
| `SESSION_SECURE_COOKIE` | Adds `Secure` to the session cookie |
| `BAZIG_APP_KEY`, `BAZIG_PREVIOUS_KEYS` | Signing key and verify-only previous keys for applications that sign values, cookies or URLs. See [rotation](keys.md#rotate-a-key) |
| `JOURNAL_ASSETS_DIR` | Optional directory with the editor's Vite `.vite/manifest.json`; omitted or missing keeps the textarea fallback |

Create the schema and the first editor. The command reads the password from standard input.

```sh
sudo -u journal sh -c 'set -a; . /etc/journal/journal.env; /opt/journal/bin/bazig-journal migrate'
sudo -u journal sh -c 'set -a; . /etc/journal/journal.env; /opt/journal/bin/bazig-journal user:create alice'
```


### Run under systemd

```sh
sudo cp examples/journal/deploy/journal.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now journal
journalctl -u journal -f
```

The unit runs as `journal` with a read-only system and write access to `/var/lib/journal` only. Access records arrive in the journal as one JSON object per request. On `systemctl stop`, systemd sends SIGTERM. Journal stops accepting connections, finishes admitted requests for up to five seconds and exits with status 0.


### Put a reverse proxy in front

[Caddyfile](../examples/journal/deploy/Caddyfile) obtains certificates automatically. [nginx.conf](../examples/journal/deploy/nginx.conf) uses existing certificates. Both forward to `127.0.0.1:8080` and accept bodies up to 6 MiB so 5 MiB images fit. Bazig itself speaks HTTP/1.1 only; leave HTTP/2 to the proxy. On Linux, `BAZIG_EPOLL_CONNECTIONS` raises or lowers the connection cap of the default `epoll` backend. High-concurrency deployments can opt into direct OpenSSL 3 TLS with `-Dtls=openssl` (`Config.tls`), and optional Brotli compression with `-Dbrotli=system` while keeping default builds static and dependency-free.


### Update

1. Build and copy the new binary beside the old one.
2. Back up: `bazig-journal db:backup /var/lib/journal/backups/$(date +%F-%H%M).sqlite`. The target must not exist.
3. Apply migrations with `bazig-journal migrate`. SQLite serializes them with live writes.
4. `sudo systemctl restart journal`. Requests in progress finish before the old process exits.

Check `migrate:status` when unsure. Roll back with `migrate:rollback` only when the previous binary needs the older schema.

### Back up and restore SQLite

`db:backup PATH` writes a consistent copy of a live database with `VACUUM INTO`. Copy the image directory too, for example with `rsync -a /var/lib/journal/media/ BACKUP/media/`. A backup is consistent if the database copy is taken before the image copy, since images are only added or deleted, never modified. To restore, stop the service, replace `journal.sqlite` and remove its `-wal` and `-shm` files, restore `media/` and start the service.

## What was verified

On 2026-12-15, in WSL2 Ubuntu 26.04.1 on Linux 6.18, these steps ran as a **user-level** systemd service. The unit came from `journal.service` with the privileged sandboxing directives removed, because the user manager cannot apply them. The ReleaseSafe binary was 12.7 MB. [tests/journal.py](../tests/journal.py) signed in, uploaded an image, published an article, read it publicly, searched for it, deleted both and signed out. During a request whose body was still arriving, `systemctl --user stop` was issued. The request was answered, then the unit reported `Result=success` with exit status 0. `db:backup` and `migrate:status` ran against the stopped database. The system unit's sandboxing, the reverse proxies and TLS were not exercised.

On 2026-12-16, on Windows with Node 24.21, npm 11.19 and headless Chromium, `python tests/journal_editor.py -v` verified the isolated Tiptap bundle through sign-in, French localization, toolbar formatting, a titled link, image upload through the JSON media flow with figure/caption insertion, source mode, saving, preview, publication and the script-disabled textarea fallback. Native Linux browser runs remain pending.

Run the same check against your own deployment:

```sh
JOURNAL_PASSWORD='…' python3 tests/journal.py --url http://127.0.0.1:8080 --user alice
```
