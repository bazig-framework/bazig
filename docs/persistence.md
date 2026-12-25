# Persistence, forms and sign-in

Bazig stores data in SQLite, renders HTML forms and protects actions behind a browser session. The quickest way to see all of it is a generated web application.

```powershell
bazig new notes --web
Set-Location notes
bazig migrate:fresh --seed
bazig serve
```

Open the printed URL and sign in as `demo` with the passphrase `bazig demo passphrase`. The seeder creates this development account. `bazig test` runs the same flow in-process against an in-memory database. The framework compiles and tests these template sources as `zig-out/bin/bazig-web`. Run `zig build web -- migrate:fresh --seed` and then `zig build web` to try it from a framework checkout. Its database is `zig-out/web-example.sqlite`.

For PostgreSQL, MySQL/MariaDB, the typed schema and query builders, Data Mapper ORM, batched relations and test factories, see the [Data guide](data.md).

## Add SQLite to an application

The optional `bazig_sqlite` module imports `bazig`. The core module never links SQLite.

```zig
const dep = b.dependency("bazig", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("bazig_sqlite", dep.module("bazig_sqlite"));
```

By default Zig compiles the pinned SQLite 3.55.0 amalgamation with FTS5 enabled, extension loading disabled and double-quoted string literals rejected. The first build of any application depending on Bazig downloads the 3 MB archive once into Zig's global cache and unpacks it into the project's `zig-pkg/`. Only applications importing `bazig_sqlite` compile it, which takes about 15 seconds the first time. Pass `-Dsqlite=system` to the framework, or `.sqlite = .system` to `b.dependency`, to link Windows' `winsqlite3.dll` or the host's `libsqlite3` instead. Linux system builds need `libsqlite3-dev`. Bundled builds cross-compile. System builds generally do not.

## Connections, queries and transactions

```zig
var conn = try db.Connection.open("storage/app.sqlite", .{});
defer conn.close();
try conn.exec("INSERT INTO notes(user_id, body, created_at) VALUES(?, ?, ?)", &.{
    .{ .int = user_id },
    .{ .text = body },
    .{ .int = now },
});
var rows = try conn.query("SELECT body FROM notes WHERE user_id = ? ORDER BY id DESC", &.{.{ .int = user_id }});
defer rows.deinit();
while (try rows.next()) try out.print("<li>{f}</li>\n", .{bazig.escape(try rows.text(0))});
```

- Every `?` is a bound parameter. A wrong count returns `BindingCount`. Several statements in one query return `MultipleStatements`. Never build SQL from request data. `script` runs trusted migration files only.
- SQLite copies bound text and blobs before `exec` or `query` returns. Column slices from `text` and `blob` are borrowed until the next `next()` or `deinit()`. Copy anything you keep.
- Typed getters return `ColumnType` for a mismatched column and `NoCurrentRow` outside a row. `isNull` checks for NULL.
- Errors map to `Busy`, `Constraint`, `ValueTooLarge`, `OutOfMemory` or `Sqlite`. `errorMessage()` returns SQLite's English text until the next call on the connection. `lastInsertRowId()` and `changes()` describe the latest write.
- `open` creates the file but not its directory. Foreign keys are enforced and lock waits time out after 5 seconds unless `OpenOptions` says otherwise.

```zig
var tx = try conn.begin();
defer tx.deinit();
try conn.exec("UPDATE accounts SET balance = balance - ? WHERE id = ?", &.{ .{ .int = 5 }, .{ .int = from } });
try conn.exec("UPDATE accounts SET balance = balance + ? WHERE id = ?", &.{ .{ .int = 5 }, .{ .int = to } });
try tx.commit();
```

`begin` takes the write lock immediately with `BEGIN IMMEDIATE`. `deinit` rolls back anything not committed, including after an error. Nested `begin` returns `AlreadyInTransaction`. Calls block the worker. SQLite queries cannot be cancelled, so keep them short.

## Share a pool through application services

A connection belongs to one thread at a time. Give the server a pool and let each request borrow one connection.

A pooled connection keeps its 32 most recently used statements prepared, so pass values as parameters. Write a fixed `LIMIT` into the SQL instead: SQLite plans a query again each time its `LIMIT` is bound.

```zig
pub const App = struct {
    pool: db.Pool,
    browser: db.auth.Browser,

    pub fn borrow(ctx: *bazig.Context) !struct { *App, db.Connection } {
        const app = try ctx.service(App);
        return .{ app, try app.pool.acquire() };
    }
};
```

```zig
var state: App = .{
    .pool = try db.Pool.init(init.gpa, init.io, path, .{ .size = config.workers }),
    .browser = .{ .gpa = init.gpa },
};
defer state.pool.deinit();
try app.provide(&state);
```

`app.provide` accepts one mutable pointer before `finalize`. The caller owns the value and keeps it alive until every server and test client using the application has stopped. Workers share it, so everything inside must be thread-safe. `ctx.service(T)` returns that pointer, or `MissingService` when nothing of type `T` was provided.

The pool copies the path and opens up to `size` connections lazily. File databases switch to WAL so readers proceed while one writer commits. `acquire` returns `PoolExhausted` instead of waiting, because a request should borrow at most one connection. `release` rolls back a transaction left open and closes the connection if that fails. An in-memory database exists per connection, so `:memory:` pools must have size one, which suits tests. Release every connection before `deinit`.

## Migrations and seeders

```zig
pub const migrations = [_]db.Migration{
    db.auth.schema,
    .{ .id = "0002_notes", .up = @embedFile("migrations/0002_notes.up.sql"), .down = @embedFile("migrations/0002_notes.down.sql") },
};

pub const seeders = [_]db.Seeder{
    .{ .name = "demo account", .run = demoAccount },
};
```

Identifiers must increase lexically. `db.auth.schema` is `0001_identity`. The `bazig_migrations` table stores each identifier with a SHA-256 of both scripts. Editing, renaming or removing an applied migration fails with `MigrationDrift`. A new migration can go anywhere in the list, so a framework migration or a merged branch may sort before ones you already applied. `migrate` runs whatever is pending, in list order. `migrate:rollback` undoes the most recently applied migration, which is then not always the last in the list. Each action and its history change share one transaction. Scripts must not manage transactions themselves.

| Command | Action | Output |
| --- | --- | --- |
| `bazig migrate` | `.up` | `Applied N migrations` |
| `bazig migrate:status` | `.status` | `applied` or `pending`, a tab, then each identifier |
| `bazig migrate:rollback` | `.rollback` | `Rolled back ID` or `Nothing to roll back` |
| `bazig migrate:reset` | `.reset` | `Reset N migrations` |
| `bazig migrate:fresh [--seed]` | `.fresh` | `Dropped N objects` and `Applied N migrations` |
| `bazig db:seed` | `db.seed` | `Seeded NAME` for each seeder |
| `bazig db:backup PATH` | `VACUUM INTO` | `Backed up to PATH` (target file must not exist) |
| `bazig user:create NAME` | `db.auth.register` | `Created user NAME` (reads the password from standard input) |

`fresh` drops every table and view, including ones no migration created, then applies everything. It ignores edited history. Seeders are Zig functions receiving a connection, the I/O backend and an allocator. They run in order inside one transaction, so one failure rolls them all back. No history is kept, so seed a fresh database. `bazig_sqlite.commands.run` implements all eight commands for both the web template and [Bazig Journal](journal.md). The CLI forwards them through `zig build run -- COMMAND` in the generated application, which reads `DB_DATABASE` from `.env` or the environment. A command that fails prints the reason, and SQLite's message when there is one, then exits with status 1.

## Browser forms

```zig
const Note = struct {
    body: []const u8,
    pub const rules = .{ .body = .{ .required = true, .max = 500 } };
};

const form = try ctx.form() orelse return;
switch (form.decode(Note)) {
    .invalid => |problem| {
        ctx.status = .unprocessable_entity;
        return page(ctx, form.get("body") orelse "", problem);
    },
    .valid => |note| {
        // Save the note, then follow the post with a redirect.
        try ctx.redirect("/");
    },
}
```

- `ctx.form()` accepts `application/x-www-form-urlencoded` up to the request body limit. Other media types receive 415. Malformed escapes, invalid UTF-8, NUL bytes, empty or repeated keys and more than 64 fields receive 400. Decoded strings live in request storage.
- `decode` supports strings, integers and booleans. A boolean is true when the field is present, as with a checkbox. A missing or empty field takes the struct default. Missing strings become `""` and missing integers without a default are `required`. Unparsable or out-of-range integers are `type`. Unknown fields such as `_csrf` are ignored. The rules and codes match [JSON validation](development.md#validation).
- Return 422 with the submitted values and a message, or redirect with `ctx.redirect`, which replies 303 to local absolute paths only. Scheme-relative or backslash locations return `InvalidLocation`.

## HTML responses

`bazig.escape(text)` formats text for element content and quoted attributes with `{f}`. It escapes `& < > " '` without allocating. Never place it inside scripts, styles or URLs. For rich user-authored HTML, sanitize on save with `bazig.html.sanitize`, which regenerates markup from an allowlist and optionally extracts plain text for search without allocating.

```zig
var buffer: [4096]u8 = undefined;
var stream = try ctx.beginHtml(&buffer);
try stream.writer.print("<h1>{f}</h1>", .{bazig.escape(title)});
try stream.end();
```

`ctx.beginHtml` streams a chunked page in bounded memory. `ctx.html(bytes)` sends a complete one. Both use the current status and cookie, and add `cache-control: no-store`, `x-content-type-options: nosniff` and `x-frame-options: DENY`. Once streaming starts, an error closes the connection rather than sending an error page.

`ctx.cookie(name)` returns the first raw request cookie with that name. `ctx.soleCookie(name)` returns it only when the request carries exactly one, which credentials should use. `ctx.setCookie(value)` attaches one `Set-Cookie` header to the next reply and copies the value. A later call replaces it.

## Sessions and sign-in

```zig
pub fn store(ctx: *bazig.Context) !void {
    const app, const conn = try App.borrow(ctx);
    defer app.pool.release(conn);
    const form = try ctx.form() orelse return;
    const session = try app.browser.requireUserSession(ctx, conn) orelse return;
    if (!try app.browser.verifyCsrf(ctx, session, form)) return;
    // The user is signed in and the form token matched.
}
```

| Method | Behavior |
| --- | --- |
| `current(ctx, conn)` | The session for the cookie, or null when it is missing, malformed, expired or revoked |
| `visitor(ctx, conn)` | The current session or a new guest session, setting its cookie. Use it for the login form |
| `requireUserSession(ctx, conn)` | The signed-in session, or null after a 303 to `login_path` |
| `verifyCsrf(ctx, session, form)` | Compares `_csrf` with the session token in constant time. Replies 403 and returns false on mismatch |
| `login(ctx, conn, session, name, password)` | Replaces the session with a signed-in one and sets the new cookie. Returns false for invalid credentials |
| `logout(ctx, conn, session)` | Deletes the session and clears the cookie |

Render `session.csrf` in a hidden `_csrf` field of every form that changes data, including the login form. The cookie `__Host-bazig_session`, or `bazig_session` without `secure`, holds a random 256-bit token as `HttpOnly; SameSite=Lax; Path=/`. A request that repeats it is treated as signed out. Set `secure = true` on `Browser`, or `SESSION_SECURE_COOKIE=true` in the template, when browsers use HTTPS. The database keeps only the token's SHA-256, the CSRF token, the user and an absolute expiry two hours after the session began. Issuing a session deletes expired rows. Deleting a user deletes their sessions.

`db.auth.register` accepts usernames of 3–40 ASCII letters, digits, `_` or `-`, unique regardless of case, and passwords of 12–256 bytes. Passwords use Argon2id with OWASP parameters. Each hash or verification allocates about 19 MiB from the `Browser` allocator, so peak memory grows with concurrent sign-ins. An unknown username verifies a fixed dummy hash, so both failures cost about the same time.

`bazig.testing.Browser` sends back the last cookie the application set, as one browser tab would. The template's tests in `src/routes.zig` show the full flow.

## Limits

- The SQLite web template keeps its original session API. Use the [identity starter](identity.md) for rate limiting, registration, recovery, remember-me and roles.
- Sessions have an absolute lifetime and do not slide with activity.
- One `Set-Cookie` header per reply. Repeated form keys such as checkbox groups are rejected.
- Deployment verification ran as a user-level systemd service under WSL2; see [deployment](deployment.md#what-was-verified).
