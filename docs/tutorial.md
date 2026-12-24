# From first app to production

This tutorial takes one application from `bazig new` to a Linux server with TLS, a systemd service, a backup and a health check. It uses the MVC starter with accounts and SQLite. You need Zig 0.17.1. Production needs a Linux x86_64 host with a reverse proxy; development works on Windows or Linux.

## 1. Create and run

```sh
bazig new notes --mvc --auth
cd notes
bazig migrate
bazig serve
```

Open `http://127.0.0.1:8000`, register and sign in. `bazig routes` lists every route with its name, and `bazig dev` reruns the server when files change. The generator options are in [generators](generators.md) and the project layout in [development](development.md). For PostgreSQL or MySQL pass `--db=postgres` or `--db=mysql`, and for a site without public sign-up pass `--registration=closed`, which adds `bazig admin:create NAME`.

## 2. Add a route and test it

Routes are registered in `src/routes.zig`. Add a handler and a named route, then test it without a socket:

```zig
fn about(ctx: *bazig.Context) !void {
    try ctx.text("Notes, version 1");
}
```

```zig
try app.named(.GET, "/about", "about", about);
```

```zig
var response = try bazig.testing.Client.init(&app, t.allocator, t.io).get("/about");
defer response.deinit();
try t.expectEqualStrings("Notes, version 1", response.body);
```

Here `t` is `std.testing` and `app` the finalized application. Run `zig build test --test-timeout 15s --summary all`. Handlers, the test client and request ownership are in [http](http.md#request-and-response-ownership) and [development](development.md#test-without-a-socket). Add a [contract](contracts.md) when the route is a JSON API, so the OpenAPI document and TypeScript client follow.

## 3. Build for production

```sh
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl --prefix out
```

ReleaseSafe keeps safety checks, which suits a public service. The result `out/bin/bazig-app` is one static binary with SQLite included. The same command works from Windows.

## 4. Prepare the host

`bazig new` already wrote a `deploy/` folder: `notes.service` (hardened systemd unit), `notes.env.example`, `Caddyfile`, `nginx.conf` and a `Dockerfile`. On the server:

```sh
sudo useradd --system --home /var/lib/notes --shell /usr/sbin/nologin notes
sudo install -d -o notes -g notes -m 750 /var/lib/notes
sudo install -d -m 755 /opt/notes/bin
sudo install -m 755 out/bin/bazig-app /opt/notes/bin/
sudo install -d -m 750 /etc/notes
sudo install -m 640 -g notes deploy/notes.env.example /etc/notes/notes.env
sudo cp deploy/notes.service /etc/systemd/system/
```

Edit `/etc/notes/notes.env`. Generate a signing key with `openssl rand -base64 32` if the application signs cookies or URLs; see [key rotation](keys.md#rotate-a-key).

## 5. Check, migrate, start

```sh
set -a; . /etc/notes/notes.env; set +a
bazig deploy:check
sudo -u notes sh -c 'set -a; . /etc/notes/notes.env; /opt/notes/bin/bazig-app migrate'
sudo systemctl daemon-reload && sudo systemctl enable --now notes
```

`deploy:check` exits 1 when `APP_ENV` is `development`, `APP_DEBUG` is true, a database URL holds a placeholder password, a signing key is malformed or migrations are pending. It warns about an insecure session cookie or a missing key. Run it from the project directory, because it asks `zig` for migration status. See [deployment](deployment.md#check-the-configuration).

## 6. Put TLS in front

Install Caddy, copy `deploy/Caddyfile` to `/etc/caddy/Caddyfile`, replace the host name and reload. Caddy obtains certificates and forwards to `127.0.0.1:8000`. The nginx file is equivalent for existing certificates. Both keep server-sent events unbuffered ([realtime](realtime.md#behind-a-proxy)).

## 7. Watch and back up

- Point your load balancer or uptime check at a readiness route ([observability](observability.md#health)), and set `BAZIG_METRICS_ADDR=127.0.0.1:9090` to scrape metrics.
- Back up the SQLite file with `bazig-app db:backup /var/lib/notes/backups/$(date +%F).sqlite` (the target must not exist) and copy any upload directory beside it. PostgreSQL applications use `pg_dump` and a copy of the storage directory ([deployment](deployment.md#back-up-postgresql)).
- To update: build, copy the new binary, back up, `bazig-app migrate`, `sudo systemctl restart notes`. Requests in progress finish first.

## Where next

[Persistence](persistence.md) for models and migrations, [identity](identity.md) for accounts and roles, [queue](queue.md) and [scheduler](scheduler.md) for background work, [realtime](realtime.md) for live updates, and [troubleshooting](troubleshooting.md) when something does not start.
