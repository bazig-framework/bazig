# From an empty directory to a working API

Use Zig 0.17.1. In the framework checkout, run `zig build` and add its `zig-out/bin` directory to the current shell’s PATH. Move up one directory to keep your app independent.

```powershell
zig build
$env:Path = "$PWD\zig-out\bin;$env:Path"
Set-Location ..
bazig new journal --api
Set-Location journal
bazig routes
bazig test
bazig serve
```

On Linux the shell setup is `export PATH="$PWD/zig-out/bin:$PATH"` followed by `cd ..`. The Bazig commands are identical. Press Enter to stop the development server. Set `APP_PORT=0` for a spare port and read the URL it prints.

## What the CLI does

| Command | Behavior |
| --- | --- |
| `bazig new NAME` or `--minimal` | Create a plaintext home route with an HTTP test. |
| `bazig new NAME --api` | Create a typed posts API with named routes, validation tests and `bazig openapi:generate`. |
| `bazig new NAME --auth` | Create an [identity starter](identity.md) with email verification, recovery, API tokens and optional roles. |
| `bazig new NAME --mvc [--auth]` | Create a [notes CRUD application](#mvc-notes) with native templates, English and French translations and SQLite by default. |
| `bazig new NAME --vue [--spa] [--auth]` | Create a [Vue application](vue.md) with either UI preset. |
| `bazig new NAME --web` | Create a SQLite notes app with migrations, a seeder, sign-in, a protected form and HTTP tests. |
| `bazig migrate`, `migrate:status`, `migrate:rollback`, `migrate:reset` | Apply, list, undo the last or undo every migration of the generated app. |
| `bazig migrate:fresh [--seed]`, `bazig db:seed` | Drop everything and migrate again, then optionally seed, or seed alone. |
| `bazig routes` | Build and print the application’s actual finalized route table. |
| `bazig test` | Run `zig build test` and propagate failure. |
| `bazig serve` | Watch source and configuration, build and restart the local application. |
| `bazig make:KIND NAME` | See [file generators](generators.md) for templates, Vue and catalogs. Generate one editable Zig file with `KIND` one of `job`, `event`, `listener`, `mail`, `notification`, `command` or `task`. |
| `bazig --version` | Print the framework version embedded in the CLI. |

### Generators

Run `bazig make:job send_digest` in a project root, the directory with `build.zig`. It creates `src/jobs/send_digest.zig`, and the other kinds use `src/events`, `src/listeners`, `src/mail`, `src/notifications`, `src/commands` and `src/tasks`. `NAME` is lowercase snake case (`[a-z][a-z0-9_]*`, at most 64 characters, no keyword) and also becomes the PascalCase type name and the stable job, mailable or notification ID. Each file starts with a comment saying where to register it. The generator never overwrites: if the file exists it prints `already exists; not overwritten` and exits 1. Templates are compiled against the framework by `zig build test-make`.

Identity starters (`--auth`, `--mvc --auth` and `--vue [--spa] --auth`) accept `--db=sqlite|postgres|mysql` (default SQLite) and `--registration=open|closed` (default open). PostgreSQL and MySQL starters read `DB_URL` from `.env`; SQLite starters read `DB_DATABASE`. Closed registration removes the register routes, keeps login, email verification and recovery, and adds `bazig admin:create NAME`, which reads a passphrase from standard input, creates a verified account and, when `AUTH_RBAC=true`, grants the `admin` role and permission. Plain `--mvc` accepts `--db`; `--web` stays SQLite-only.

Project names are 1–100 ASCII letters, digits, hyphens or underscores. An existing directory is never overwritten. The generated Zig package identifier uses an `app_` prefix and maps hyphens to underscores.

The CLI looks for the framework two directories above the executable. Set `BAZIG_FRAMEWORK` to a checkout path if you move the binary. By default each generated manifest uses a relative local path. Keep both checkouts on the same volume. If you move one, update the dependency in `build.zig.zon`. Generated apps retain `zig build`, `zig build run`, `zig build routes` and `zig build test`. The database commands run `zig build run -- COMMAND` in a web project, so the application owns its schema and seeders. Every template ignores `zig-pkg/`, where Zig unpacks the pinned SQLite source on the first build. See the [persistence guide](persistence.md) for the web template.

## Change a controller

Open `/api/posts/42` on the printed server URL. The response is `{"id":"42"}`. Edit the response in [the generated posts controller](../cli/templates/posts.zig) and save. The supervisor polls file names, sizes and modification times under `src/`, `resources/` and `database/`, plus `build.zig`, `build.zig.zon` and `.env` every 250 ms. It ignores `src/generated/` and `resources/js/generated/`, so a build step can write there without triggering another build. It rebuilds on a migration change but does not migrate. Run `bazig migrate` yourself. A failed compilation or invalid configuration leaves the previous process running. Fix the file and save again.

The supervisor builds in fresh directories under `zig-out/dev-a` and `zig-out/dev-b` in turn, so a renamed binary cannot be confused with an older build or replace a running Windows executable. Install one executable in `bin/` for the supervisor to launch. A successful build drains the old child before starting its replacement, so expect a brief gap. Changes to external packages require restarting the supervisor. Runtime startup failures such as an unavailable port require correcting the problem and saving again. The generated program uses stdin for shutdown. Keep its input open until you want to stop it.

## Named routes and URLs

```zig
const api = try app.group("/api");
try api.named(.GET, "/posts/:id", "posts.show", Posts.show);
app.finalize();

var buffer: [128]u8 = undefined;
var out: std.Io.Writer = .fixed(&buffer);
try app.url(&out, "posts.show", &.{.{ .name = "id", .value = "a/b" }});
// out.buffered() contains /api/posts/a%2Fb
```

A controller can be a Zig module exporting a handler. Groups borrow their prefix while registering routes. The application copies route names and full patterns. Each name must be unique. The route table rejects duplicate shapes for the same method. URL generation writes escaped, nonempty segments. Missing, extra or invalid values are errors. Discard partial output after a writer or parameter error. See [routing tests](../tests/developer.zig).

## Validation

The API template accepts `POST /api/posts` with `Content-Type: application/json`. Send `{"title":"First post"}` to preview the decoded input. It stores nothing. A short title yields HTTP 422 and `{"field":"title","code":"min"}`.

```zig
const Post = struct {
    title: []const u8,
    pub const rules = .{ .title = .{ .required = true, .min = 3, .max = 160, .custom = check } };

    fn check(title: []const u8) ?[]const u8 {
        return if (std.mem.eql(u8, title, "Draft")) "reserved" else null;
    }
};

fn preview(ctx: *bazig.Context) !void {
    const post = try ctx.validateJson(Post) orelse return;
    try ctx.json(post);
}
```

Request storage owns decoded data. Copy values retained after a request. Nested structs report dotted field names. Omitted fields need a Zig default unless required. Required strings reject whitespace-only input. Bounds measure UTF-8 bytes for strings and numeric value for numbers. A custom check returns a stable error code or null. Unknown rule names and misspelled fields fail compilation.

Validation reports the first error. Unsupported media types yield 415, malformed JSON yields 400 and invalid fields yield 422. The JSON tree and typed decoding share bounded request scratch space. Exhaustion yields 503. The [HTTP guide](http.md) describes resource limits.

## Configuration and request inspection

`Config.load(init)` reads an optional `.env` of at most 64 KiB in the current directory. Real environment variables override file settings, then defaults apply. `Config.loadEnv(init)` returns the merged map, owned by the caller, so applications can read their own keys such as `DB_DATABASE`. Use one `KEY=value` per line. Matching outer quotes, blank lines and full-line comments are supported. There is no expansion or shell evaluation. Generated projects ignore `.env` in Git and include `.env.example`.

`APP_ENV=development` sets `Config.development`, which development-only tools such as the [OpenAPI document and reference page](openapi.md#serve-the-document-and-reference-page) require unless exposed explicitly. Only `APP_ENV=development` together with `APP_DEBUG=true` enables diagnostic responses through the environment loader. Unhandled handler errors return an escaped page when Accept starts with `text/html`, otherwise JSON. Production hides the internal error. Keep the development server on loopback.

Routed responses, 404s and 405s carry a process-local `X-Request-Id`. Handlers can read `ctx.request_id`. Setting `config.access_log = bazig.RequestLog.stderr` enables JSON logs, as in the templates. The callback receives the ID, method, route pattern, status, dispatch duration in microseconds and the name of the error a handler returned. Without a callback, unhandled errors go to `std.log` as warnings. Timing excludes reading the request. A custom sink must be thread-safe. Requests rejected before dispatch have no ID or access record.

## Test without a socket

```zig
const client = bazig.testing.Client.init(&app, std.testing.allocator, std.testing.io);
var response = try client.postJson("/api/posts", "{}");
defer response.deinit();
try response.expectStatus(.unprocessable_entity);
try std.testing.expect(response.header("X-Request-Id") != null);
```

Finalize the app before testing. The client borrows the app and allocator, serializes a single request through the real HTTP adapter, and decodes the response body including chunk framing. Each response owns its bytes until `deinit`. Use `get`, `postJson` or `request` for additional headers, and `expectBody` for exact output. See [the generated API tests](../cli/templates/api.zig).

## Fail every database call

`bazig.testing.sweep` runs one operation again and again, failing a different database call each time, then asks whether the data is still correct. It finds the bugs that appear when a server loses its database halfway through a request.

```zig
const Publish = struct {
    f: Fixture,

    pub fn init(c: *Publish, faults: *bazig.testing.Faults) !void {
        try c.f.init();
        c.f.pool.options.faults = faults;
    }
    pub fn deinit(c: *Publish) void {
        c.f.deinit();
    }
    pub fn act(c: *Publish) !void {
        var res = try c.f.client().postJson("/articles/1/publish", "{}");
        res.deinit();
    }
    pub fn check(c: *Publish) !void {
        if (try c.f.published() != try c.f.pendingJobs()) return error.ArticlePublishedWithoutItsJob;
    }
};

test "publishing survives every database fault" {
    try bazig.testing.sweep(Publish, .{});
}
```

The first run injects nothing and counts the calls `act` makes. Each call then fails in four ways:

| Fault | What the application sees | What the database did |
| --- | --- | --- |
| `busy` | `error.Busy`, and the connection still works | Nothing |
| `dropped` | `error.ConnectionLost`, then `error.Closed` until the pool lends the connection again | Rolled back the open transaction |
| `reply_lost` | The same as `dropped` | Applied the call, then rolled back the transaction if it was still open |
| `crash` | An error from this call and every later one, on every connection, disk and mail transport | Rolled back all open transactions on swept connections |

A `COMMIT` whose reply is lost is therefore committed although the application got an error. A failing sweep names the call:

```text
sweep: step 4, reply_lost at COMMIT: AssetFileMissing
sweep: 1 of 20 faults broke the case
```

A crash stands for a killed process, so cleanup code that runs after the error cannot reach the database, storage or mail server either. `check` then plays the part of the restarted application: run its workers or maintenance there before asserting. Memory survives the simulated crash, so rebuild caches in `check` if they matter. Power loss and half-written files are not simulated.

- **Build a fresh database in `init`.** Every run starts from it. Do not use `Sandbox`, because a dropped connection rolls its outer transaction back.
- **Put assertions in `check`.** After a fault, an error from `act` is expected and ignored. Calls made by `init`, `check` and `deinit` never fail.
- **Pass the faults to the pool** through `PoolOptions.faults`, or set `faults` on a `db.Conn` you hold directly, such as a queue worker's.
- **Wrap storage** in `bazig_storage.Faulty` to fail its calls too. See [storage](storage.md#fail-every-storage-call).
- **Wrap the mail transport** in `bazig_mail.Faulty` to fail each send. See [mail](mail.md#fail-every-send).
- **Pass the faults to a Redis pool** through the same `PoolOptions.faults` to fail each command, pipeline and transaction. See [Redis](redis.md#fail-every-exchange).
- **Wrap a notification channel** in `bazig_notifications.Faulty` to fail webhooks and custom channels. See [notifications](notifications.md#fail-every-delivery).
- **Fail your own HTTP calls** with `Faults.admit`. See [below](#fail-your-own-http-calls).
- **Test a retry in `check`** by running the job again there. When `act` itself retries, a crash defeats it, so pass `.{ .faults = &.{ .busy, .dropped, .reply_lost } }`.
- **Issue calls one at a time in `act`.** Overlapping requests make the steps unpredictable.

A sweep covers calls made through `db.Conn`, on SQLite, PostgreSQL and MySQL/MariaDB, through a Redis pool, through the `Faulty` wrappers for storage, mail and notification channels, and through `Faults.admit`. It does not fail `bazig_sqlite.Connection` methods called directly, rollbacks, pool acquisition, Redis subscribers, the in-memory cache or memory, and it does not explore thread interleavings. Each run injects one fault, and only at calls the first run also made, so a call that happens only while handling an error is never the one that fails first. `error.NothingToFail` means `act` reached no swept call. The [services example](../examples/services/tests.zig) sweeps an upload that writes a file, a row and a job, the maintenance that deletes abandoned files, and a worker that delivers notifications by mail and to the inbox.

### Fail your own HTTP calls

Put calls to a payment provider or another API behind an interface of your own, as you would to fake it in a test. In the fake, ask the faults before doing the work:

```zig
pub fn charge(p: *FakePayments, order: i64) !void {
    const lost = p.faults.admit("POST /charges") catch return error.PaymentsUnavailable;
    try p.charges.append(p.gpa, order);
    if (lost) return error.Timeout;
}
```

`admit` fails when the call must have no effect. It returns true when the call takes effect and its reply is lost, which is how a customer gets charged twice. In `check`, run the retry and count the charges.

## MVC notes

```sh
bazig new notebook --mvc --auth
cd notebook
bazig migrate
bazig test
bazig serve
```

Register, then sign in and open `/notes`. The Identity variant scopes reads, updates and deletes to the current user. Omit `--auth` for a shared notebook where all visitors can edit every note. Both variants use session-bound CSRF fields. The form accepts up to 500 UTF-8 bytes. The page shows the latest 50 notes, with each SQLite row copied into a bounded page buffer that lives through rendering.

The controller in `src/controllers/notes.zig` handles HTTP, validation and the request locale. The model in `src/models/note.zig` owns the SQL. Edit `resources/views/notes.bz.html` and the `notes.json` catalogs under `resources/lang`. Run `bazig lang:check --strict` after catalog changes. The MVC, API, minimal, web and Identity starters require no Node installation.

## Package sources

An installed CLI can scaffold from a published archive once one is available. Set both `BAZIG_PACKAGE_URL` to the HTTPS URL of a versioned archive and `BAZIG_PACKAGE_HASH` to its exact Zig package hash. This pair takes precedence over `BAZIG_FRAMEWORK`. The CLI writes the values into `build.zig.zon` without downloading the archive. Zig checks the hash during the application build. Clear both variables to return to local development.

See [API stability](api-stability.md) for the release policy and the [cookbook](cookbook.md) for application recipes.
