# Identity

The optional `bazig_auth` module depends only on `bazig` and [`bazig_db`](data.md). Identity runs on a borrowed `db.Conn` from SQLite, PostgreSQL or MySQL/MariaDB.

## Try the starter locally

```sh
bazig new accounts --auth
cd accounts
bazig migrate
bazig test
bazig serve
```

From a framework checkout, `zig build auth -- migrate` and `zig build auth` run the same starter using `zig-out/auth.sqlite`. Open /register, create an account and paste the development code from the terminal into /verify. Sign in at /login. The account page lets verified users create and revoke tokens. Request a reset at /forgot and paste its code into /reset.

The starter defaults to SQLite and public self-registration. Pass `--db=sqlite|postgres|mysql` to choose the database (PostgreSQL and MySQL read `DB_URL` from `.env`) and `--registration=closed` to remove the register routes while keeping login, email verification and recovery. Closed starters add `bazig admin:create NAME`, which reads the passphrase from standard input, creates a verified account and, when `AUTH_RBAC=true`, assigns the `admin` role and permission. `--mvc --auth` and `--vue [--spa] --auth` accept the same options. Edit the [controllers](../cli/templates/auth/src/controllers.zig), [views](../cli/templates/auth/src/views.zig), [migration list](../cli/templates/auth/database/root.zig) and [HTTP tests](../cli/templates/auth/src/tests.zig) in your generated project. Set `AUTH_RBAC=true` and run `bazig migrate` to add roles. Keep the migration enabled once applied. No accounts, tokens or roles are seeded.

**Development only.** LogNotifier writes the recipient and one-time code to the terminal. Outside development the starter refuses to serve with it. Set `MAIL_MAILER=smtp` to deliver codes by mail, and add `MAIL_QUEUE_KEY` to make delivery durable with sealed queue records. See [identity mail](notifications.md#identity-mail). Keep development traffic on loopback. Production needs HTTPS and `SESSION_SECURE_COOKIE=true`.

## Connect the service

Import `dep.module("bazig_auth")` and `dep.module("bazig_db")` in the application build. Add `auth.schema` to the application's migration list. It owns users, sessions, auth_tokens and api_tokens. Existing Journal and --web applications keep `bazig_sqlite.auth` unchanged. Their tables differ, so plan an explicit data migration before switching an existing installation. Never apply both identity schemas to the same tables.

```zig
const auth = @import("bazig_auth");
const store = auth.Store{
    .conn = raw.db(),
    .io = ctx.io,
    .gpa = app.pool.gpa,
    .notifier = app.notifier,
};
const browser = auth.Browser{ .secure = true };
const visitor = try browser.visitor(ctx, store);
const form = try ctx.form() orelse return;
if (!try auth.Browser.verifyCsrf(ctx, visitor, form)) return;
```

Borrow one connection exclusively until the operation finishes. Release it after closing all cursors. Registration, code issuance and consumption, and session rotation start their own transactions. Use Unix seconds for all store timestamps. Returned sessions, messages, access grants and credentials own their bytes. `Message.email()` and `Credential.value()` borrow from their receiver. Keep the notifier target alive for the application lifetime and synchronize shared implementations. Use a thread-safe application allocator for Argon2id, which needs about 19 MiB per simultaneous hash or verification. Request scratch is intended for forms and response formatting.

## Account lifecycle

- `store.register(name, email, password, now)` lowercases both identifiers. Usernames accept 3–40 ASCII letters, digits, underscores and hyphens. The starter accepts a limited ASCII email syntax up to 254 bytes. Passwords are 12–256 bytes. The password hash uses Argon2id with the standard library's OWASP parameters. Unknown email login runs a dummy verification.
- A notifier receives a `Message` by value after commit. Use `FakeNotifier` for single-threaded tests. If delivery fails the row remains committed. A signed-in user can call `resendVerification` from the account page. Replacements invalidate earlier codes of that purpose.
- `verifyEmail` accepts a code for 24 hours. `requestPasswordReset` sends a one-hour reset code for an existing address. Both store only the SHA-256 digest. The recovery form gives the same response for known and unknown accounts, including delivery failures. `requestPasswordReset` lasts at least `Store.recovery_floor` (two seconds by default), so synchronous delivery does not reveal which addresses exist; raise it if delivery takes longer. It blocks its worker while it waits, so handlers under `epoll` should call `requestPasswordResetDeferred(ctx, email, now, state, callback)`, as the starters do: it waits without blocking, logs a failed delivery and replies from `callback`. The starters set the floor to zero when `MAIL_QUEUE_KEY` queues the code, because the queue takes the slow delivery out of the request.
- `resetPassword` consumes the code, replaces the hash and revokes every session and API token of the account in one transaction. It also cancels a pending email change, as does `changePassword`. `confirmEmailChange` cancels reset codes sent to the old address.

## Sessions and limits

Use `browser.visitor` to render forms, `browser.current` to look up an existing session and `auth.Browser.verifyCsrf` on every state-changing browser form. Render the per-session token in a hidden `_csrf` field. Login rotates the token and CSRF secret. Logout deletes the session and clears the cookie. A regular login lasts two hours. Remember-me renews the server expiry and the single cookie's Max-Age for 30 days on access. Browser cookies use HttpOnly, SameSite=Lax, Path=/ and Secure by default. With Secure the cookie is `__Host-bazig_session`, which a sibling subdomain cannot set; with `secure = false` it is `bazig_session`. A request that carries the cookie twice is treated as signed out.

`auth.RateLimiter(512)` stores up to 512 fixed-window counters per process. The starter allows five attempts per minute per endpoint and normalized email, using a session key for code entry and a user ID for resends. A second limiter allows 20 attempts per minute per endpoint and `ctx.clientAddress()`, so rotating emails cannot buy unlimited Argon2id work. Behind a reverse proxy, list it in `BAZIG_TRUSTED_PROXIES`, or every visitor shares the proxy's address and its limit. Keys are hashed with SipHash under a random per-limiter key, so crafted keys cannot share a bucket. When full, a new key replaces an expired bucket, else the one with the fewest attempts, so a flood of distinct keys neither locks out other users nor resets a key that is already limited. Return immediately when `allow(ctx, key)` returns false. It has sent HTTP 429 with Retry-After in seconds. Counters reset on restart and are independent across processes.

### Browser JSON requests

In a same-origin GET handler such as `/session`, call `try browser.bootstrap(ctx, store);`. This reuses the current session or issues a guest cookie. It sends `Cache-Control: no-store` and JSON with a 64-character `csrf` string and a numeric `user_id` (`null` for guests). The session credential stays in the HttpOnly cookie.

Keep `csrf` in memory and send it as `X-CSRF-Token` on state-changing requests, including login and logout. Fetch the session again after login, logout or any other session change. In a JSON handler, check the header before applying changes.

```zig
const session = try browser.visitor(ctx, store);
if (!try auth.Browser.verifyCsrf(ctx, session, null)) return;
```

For URL-encoded requests, pass the parsed form as in the example above. When present, the header takes precedence over `_csrf`. Both use the same session-bound comparison. A missing or stale token sends HTTP 403.

## API tokens and policies

`store.createToken(uid, "profile:read", expires_at)` returns a credential once. Copy its value before the owning struct goes out of scope. Only the SHA-256 of its random secret is persisted alongside the ID, owner, optional scopes, expiry and last use. A null scope list allows everything. An empty list grants nothing. Matching is exact and case-sensitive across space-separated scopes.

```zig
const token = try auth.bearer(store, ctx, "profile:read") orelse return;
try ctx.json(.{ .user_id = token.user_id });
```

The starter grants 30-day read access to /api/me. /api/export requires profile:export. Invalid or expired credentials receive HTTP 401 with a Bearer challenge. Missing scope receives 403. Revocation by ID is constrained to the owner. Each successful authentication updates last_used_at, even when scope is insufficient.

```zig
const PostPolicy = struct {
    pub const Action = enum { read, edit };

    pub fn allow(actor: i64, action: Action, owner: i64) bool {
        return action == .read or actor == owner;
    }
};
if (!try auth.authorize(PostPolicy, ctx, uid, .edit, post.author_id)) return;
```

Use `auth.can` for the boolean result alone. An optional `before(actor, action, resource) ?bool` decides first, with null delegating to allow. Authorization writes 403 on denial. Policies need no tables.

For role-based access, add `auth.rbac.schema` after `auth.schema`. Link users to roles in user_roles and roles to permissions in role_permissions. `var set = try auth.rbac.loadPermissions(conn, alloc, uid)` reads all distinct names in one query. Call `defer set.deinit()` and use `set.has("admin")`. The owned snapshot remains valid after releasing the connection. Reload after grant changes.
