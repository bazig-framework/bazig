# Notifications

`bazig_notifications` sends one typed notification through named channels:

- `database`: a per-user [inbox](#inbox).
- `mail`: delivery through [bazig_mail](mail.md).
- `webhook`: [signed HTTP POSTs](#webhooks).
- Any custom `Channel`.

SMS and mobile push are deferred. For live delivery, a custom `Channel` can send to the [SSE streams or WebSockets](realtime.md) your application keeps per user.

```zig
const Published = struct {
    article_id: i64,
    title: []const u8,

    pub const id = "article.published"; // queue job ID and inbox kind
    pub const via = [_][]const u8{ "database", "mail", "webhook", "audit" };
    pub fn toMail(n: Published, _: notifications.Recipient) ArticleMail {
        return .{ .title = n.title };
    }
};

var inbox = notifications.Inbox{ .conn = conn, .clock = clock };
var hooks = notifications.Webhooks{ .client = &http_client, .secret = webhook_secret };
const dispatcher = notifications.Dispatcher{
    .mailer = &mailer,
    .channels = &.{ inbox.channel(), hooks.channel(), .of("audit", Audit, &audit) },
};
try dispatcher.send(gpa, io, .{ .id = user.id, .email = .{ .email = user.email }, .webhook = user.hook }, Published{ .article_id = 1, .title = "Hello" });
```

- Database, webhook and custom channels receive a `Delivery` with the notification's JSON encoding, its `id` as `kind`, the recipient and a 32-character delivery ID.
- Channel names in `via` must be configured. Otherwise `send` and `queue` fail with `UnknownChannel` before anything is delivered.
- If a recipient has no email, mail is skipped. If it has no webhook URL, the webhook is skipped.
- `send` tries every channel and then returns the first failure. Use `queue` when every channel must eventually succeed.

## Selecting a language

Pass the [selected catalog tag](i18n.md#choose-a-locale) on the recipient. Configure the application default on both the dispatcher and the worker.

```zig
const localized = notifications.Dispatcher{
    .mailer = &mailer,
    .channels = dispatcher.channels,
    .default_locale = lang.default().tag(),
};
const recipient = notifications.Recipient{
    .id = user.id,
    .email = .{ .email = user.email },
    .locale = lang.select(ctx, .{}).tag(),
};
try localized.queue(Jobs, &backend, io, recipient, published, .{});
```

`toMail` can use `lang.resolve(recipient.locale)`. Custom channels read `delivery.recipient.locale`. The notification's JSON stays unchanged. An empty recipient tag selects `default_locale`, which defaults to `"en"`. Malformed tags return `InvalidLocale`.

The dispatcher borrows the recipient tag through the call. Each queued channel stores the selected tag, including when the dispatcher supplied the default. Retries keep that tag. Jobs written before locale capture use the worker's application default. Upgrade workers before producers because older workers reject unknown JSON fields.

## Queued delivery

Register `notifications.Job(Published)` and call `dispatcher.queue(Jobs, &backend, io, recipient, notification, .{ .queue = "notify" })`. This dispatches one job per channel, so a retry repeats only the channel that failed. Run workers with the dispatcher as `Context.ptr`.

Queue records hold the notification's fields and the recipient, so put identifiers in notifications, not secrets. Queued mail over SMTP needs `Smtp.connection_allocator`, because worker execution memory is bounded.

## Inbox

Add `notifications.Inbox.schema` and `notifications.Inbox.deliveries_schema` to your migrations. The inbox borrows one connection, like `queue.Sql`. Every call is scoped by owner, so pass the signed-in user's ID, never an ID taken from the request.

| Call | Result |
| --- | --- |
| `list(gpa, owner, .{ .limit = 20, .before = page.next, .unread_only = false })` | Newest first. Pass `next` as `before` for the following page. The page owns its slices until `deinit`. |
| `unread(owner)` | Number of unread notifications. |
| `markRead(owner, id)`, `delete(owner, id)` | False if the notification is missing, already read, or owned by someone else. |
| `markAllRead(owner)` | Number of notifications marked. |
| `prune(.{ .read_ms = 30 * day, .all_ms = 180 * day })` | Applies retention across all owners: read notifications after `read_ms`, any notification after `all_ms`. Schedule it. |

Each notification's JSON data is limited to `max_data_bytes` (16 KiB).

A queued job can store its notification and then run again, because its reply or its acknowledgement was lost. The inbox keeps one row per delivery ID, recipient and kind, so the retry adds nothing.

## Webhooks

Each delivery POSTs `{"id","type","created","data"}` with these headers:

- `Bazig-Webhook-Id`: stable across retries. Deduplicate on it.
- `Bazig-Webhook-Timestamp`: reject stale values.
- `Bazig-Webhook-Signature: v1=<hex>`: the HMAC-SHA256 of `<id>.<timestamp>.<body>`, keyed with `secret` (at least 32 bytes).

Responses are handled like this:

- 2xx succeeds.
- 408, 429 and 5xx fail with `TemporaryFailure`.
- Other statuses, including redirects, fail with `PermanentFailure`.
- `timeout_ms` bounds the whole request.

Endpoints must use https and cannot carry credentials. Loopback, private, link-local, multicast and `localhost` hosts are refused unless `allow_private` is set for trusted internal targets. Each delivery resolves the host once, refuses it if any address is private and connects to that checked address, with TLS verified against the host name, so DNS cannot switch the target between the check and the connection. Hosts the resolver may read as numbers, such as `2130706433` or `127.1`, are refused. The client pool can reuse a kept-alive connection that other code opened to the same name, so give webhooks their own `services.HttpClient` when users supply endpoints.

### Fail every delivery

`Faulty` injects the faults of a [failure sweep](development.md#fail-every-database-call) into webhooks or any other channel:

```zig
c.faulty = .{ .inner = c.hooks.channel(), .faults = faults };
c.channels = .{c.faulty.channel()};
```

`reply_lost` delivers and returns `error.Timeout`. Every other fault returns `error.TemporaryFailure` and delivers nothing. A queued webhook whose reply was lost is sent again with the same `Bazig-Webhook-Id`, so receivers must deduplicate on it.

## Identity mail

`notifications.Identity` implements the `auth.Notifier` interface. It mails verification and reset codes, using `Identity.Mail` with the code in the body and a link to the form. Codes never appear in URLs.

By default, mail links point to `/verify` and `/reset` under `app_url`. If one page handles both forms, set `identity.account_path = "settings"` on the sender and worker. Supply a trusted relative path without a leading slash. The adapter borrows the path for its lifetime.

- Immediate mode sends during the request.
- Durable mode is enabled with `identity.durable = &Durable.of(Backend, &backend, key)`. The 64-byte code is sealed with XChaCha20-Poly1305 under a 32-byte key. The purpose, recipient and locale are bound as associated data. Queue rows, failed jobs and logs therefore never hold a code in plaintext. Register `Identity.Job` and run a worker with the `Identity` as `Context.ptr`. Changing or removing the locale on a new record invalidates the seal. Legacy records still open with their original associated data and use the default language.
- `Identity.Pooled(Pool)` borrows a pool connection for each enqueue, so concurrent HTTP workers can enqueue safely.
- `LogNotifier` remains a development aid.

For translated verification and reset mail, configure the same catalog on the sender and the worker. Both borrow the translator and application name. Without a translator the built-in English templates remain in use.

```zig
// At startup, before serving requests or starting workers.
identity.translations = notifications.Identity.Translations.of(&lang, "My App");

// In the request handler, keep this copy alive through the store call.
var local = identity.localized(lang.select(ctx, .{}).tag());
store.notifier = local.notifier();
try store.requestPasswordResetDeferred(ctx, email, now, {}, recoverySent); // Replies after the delay.
```

The request copy shares the mailer and durable backend. It keeps the selected tag separate from concurrent requests. The application catalog supplies `auth.mail.verify.subject` and `auth.mail.reset.subject` with `{app}`, and the corresponding `.body` keys with `{code}` and `{minutes}`. An email change uses the verify texts with its own expiry. The mailer renders plain text and escaped HTML. Only the form URL appears in the link.

The [auth starter](identity.md) reads these settings:

| Setting | Meaning |
| --- | --- |
| `MAIL_MAILER=smtp` | Enables mail. Requires `MAIL_HOST`, `MAIL_FROM_ADDRESS` and `APP_URL`. |
| `MAIL_PORT`, `MAIL_SECURITY`, `MAIL_USERNAME`, `MAIL_PASSWORD`, `MAIL_FROM_NAME` | Optional. `MAIL_PORT` defaults to 587 and `MAIL_SECURITY` to `starttls`. `tls` and `none` are also accepted. |
| `MAIL_VERIFY_TLS=false` | Accepts self-signed certificates. Use it only for a local test server. |
| `MAIL_QUEUE_KEY` | 64 hex characters. Makes delivery durable through a separate SQLite queue (`MAIL_QUEUE_DATABASE`, default `storage/mail-queue.sqlite`) and an in-process worker. The app's migration history is unchanged. |

## Testing

Register a `notifications.Fake.init(gpa, "audit", capacity)` per channel name with `fake.channel()`. It records each delivery and offers `expectSent(N, n)`, `expectNotSent(N)`, `expectSentTo(N, recipient_id)` and `countWhere(N, context, pred)` over the decoded notification. Assert mail deliveries with `mail.Fake`.

`zig build test-notifications` covers:

- Fan-out, skipped channels and failure reporting.
- Per-channel queued retries.
- The inbox on SQLite.
- Webhook signing, classification, private-target refusal and a failure sweep.
- The Identity adapter with sealed records and tamper rejection.

With `-Dlive-notifications=true` and the `BAZIG_TEST_POSTGRES_URL` and `BAZIG_TEST_MYSQL_URL` settings, the inbox also runs in isolated PostgreSQL and MySQL namespaces.
