# Signing keys and rotation

`bazig.keys.Keyring` signs values, cookies and URLs with HMAC-SHA256. `BAZIG_APP_KEY` signs. Each key in `BAZIG_PREVIOUS_KEYS` only verifies, so anything signed before a rotation keeps working until you remove the old key.

Signing proves that your application produced a value and that nobody changed it. It does not hide the value: signed cookies and URLs stay readable.

## Configure

Keys are standard Base64 of 32 to 64 random bytes:

```sh
openssl rand -base64 32
```

```powershell
[Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
```

```zig
var env = try bazig.Config.loadEnv(init);
defer env.deinit();
const keys = try bazig.keys.Keyring.fromEnv(&env);
```

`fromEnv` returns `error.MissingAppKey` when `BAZIG_APP_KEY` is unset and `error.InvalidAppKey` when it is not Base64 or is shorter than 32 bytes. `BAZIG_PREVIOUS_KEYS` is comma-separated, holds at most eight keys, and fails with `error.InvalidPreviousKeys`. `Keyring.parse(current, previous)` takes the same strings directly. A keyring is a plain value with no allocations. Copy it into your application state and share it across threads.

## Signed values

```zig
const token = try keys.sign(gpa, "newsletter", "42"); // "42.<signature>", caller frees
const id = keys.unsign("newsletter", token) orelse return error.Forbidden; // borrows token
```

The purpose binds the signature, so a value signed for `newsletter` never verifies for any other purpose. Signed values never expire. When one should, include a timestamp in the value and check it after `unsign`.

## Signed cookies

```zig
try ctx.setSignedCookie(&keys, "theme", "dark", "; Path=/; HttpOnly; SameSite=Lax");
const theme = ctx.signedCookie(&keys, "theme") orelse "light";
```

The cookie holds `dark.<signature>`, signed for that cookie name. Names must be tokens and values must be cookie-safe ASCII. Anything else returns `error.InvalidCookie`. A missing, changed or unknown-key cookie reads as null.

## Signed URLs

```zig
const url = try keys.signUrl(gpa, "/downloads/7?size=2", now + 900);
// /downloads/7?size=2&expires=1734400000&signature=...

const now = std.Io.Clock.real.now(ctx.io).toSeconds();
if (!keys.verifyUrl(ctx.route.path, ctx.query, now)) return forbidden(ctx);
```

The signature covers the path, the whole query and the expiry. The URL is valid while `now` is before `expires`. Targets must be local paths without a fragment, or `signUrl` returns `error.InvalidUrl`. Verification compares the raw bytes, so a proxy that re-encodes the path or reorders the query makes the URL invalid.

## Rotate a key

1. Generate a new key.
2. Deploy with `BAZIG_APP_KEY=<new>` and `BAZIG_PREVIOUS_KEYS=<old>`. New signatures use the new key, and old cookies and URLs still verify.
3. When the longest-lived old signature has expired or no longer matters, remove the old key from `BAZIG_PREVIOUS_KEYS` and deploy again.

To revoke a leaked key, remove it from both variables right away. Everything signed with it stops verifying.

## Sessions

Browser sessions don't use these keys. The session cookie holds a random 256-bit token, and the database stores its SHA-256 ([identity](identity.md)). Rotating or revoking keys never signs anyone out. To end sessions, revoke them (`Store.revoke`, `revokeSessions`) or delete the `sessions` rows.

S3 presigned URLs use the storage credentials, not this keyring. See the [storage guide](storage.md).
