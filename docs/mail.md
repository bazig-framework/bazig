# Mail

`bazig_mail` composes typed mailables and delivers them through interchangeable transports: SMTP, log, file and fake. Provider APIs come later through the same `Transport`. A mailable writes its HTML and text to a `*Writer`. See [native templates](views.md) for rendering.

```zig
const Welcome = struct {
    name: []const u8,

    pub const id = "mail.welcome"; // queue job ID and fake tag
    pub fn subject(m: Welcome, w: *Writer) Writer.Error!void {
        try w.print("Welcome {s}", .{m.name});
    }
    pub fn html(m: Welcome, w: *Writer) Writer.Error!void {
        try w.print("<p>Hello {f}</p>", .{mail.escape(m.name)});
    }
    // Optional: pub fn text(...), pub fn attachments(m) []const mail.Attachment, pub const version.
};

var smtp = mail.Smtp{ .host = "smtp.example.com", .port = 587, .username = user, .password = pass };
const mailer = mail.Mailer{ .transport = smtp.transport(), .from = .{ .email = "app@example.com", .name = "App" } };
try mailer.send(gpa, io, Welcome{ .name = name }, .{ .to = &.{.{ .email = to }}, .bcc = &audit });
```

## Composition

- Escape untrusted values in `html` with `mail.escape`. Subjects, display names and filenames are plain text and are encoded for you.
- When a mailable has no `text`, the plain alternative is the visible text of its HTML body, with whitespace collapsed by the [sanitizer](http.md).
- `Mailer.layout` wraps each rendered body. Supply `html` and `text` functions with `fn (w, subject, body)`. The default HTML layout gives a minimal UTF-8 document whose title is the escaped subject. The default text layout returns the body unchanged.
- `Mailer.render` returns a validated `Message` whose slices belong to the allocator you pass. `send` renders into a temporary arena.

## Messages and MIME

`mail.write` encodes a `Message` as 7-bit RFC 5322 output with CRLF line endings:

- Bodies use quoted-printable. Text and HTML become `multipart/alternative`. Attachments use base64 inside `multipart/mixed`.
- Non-ASCII subjects and display names become RFC 2047 encoded words. Non-ASCII filenames use RFC 2231.
- Bcc addresses are envelope recipients only and never appear in headers.
- `Envelope.id` decides the `Message-ID` header. The header holds a hash of it, so any string is safe. Without an ID, every send gets a random one.
- No line starts with `.` and no line exceeds 998 bytes, so SMTP sends the bytes as they are without dot-stuffing.
- Attachment sources are `bytes`, `path` or a `*Io.Reader`. Paths and readers are streamed in 57-byte chunks and never buffered whole. Paths come from application code, not from requests.

Validation runs before any byte is sent. These checks fail:

| Error | Cause |
| --- | --- |
| `InvalidHeader` | CR, LF or other control characters, or invalid UTF-8, in subjects, names or filenames |
| `InvalidAddress` | Addresses with spaces or angle brackets, or a message with no recipients |
| `TooManyRecipients`, `BodyTooLarge`, `TooManyAttachments`, `AttachmentTooLarge` | Values above the configured `Limits` |

## Transports

| Transport | Use |
| --- | --- |
| `Smtp` | Production delivery with `security = .starttls` (the default), `.tls` for implicit TLS, or `.none`. Uses one connection per message. Safe to share between tasks. |
| `File` | Writes each message atomically as a `.eml` file to a directory, for local preview. |
| `Log` | Writes one line per message with its tag, recipient count and attachment count. Addresses, subjects and bodies can hold personal data or reset links, so it never logs them. |
| `Fake` | Records copies for typed assertions such as `fake.count(Welcome)` and `fake.find(Welcome, "ada@example.com")`. Setting `fake.failure` makes `send` fail. Not thread-safe. |
| `Faulty` | Passes messages to another transport and injects the faults of a [sweep](#fail-every-send). |

SMTP details:

- `ssl_mode` defaults to `.verify_full`, which checks the certificate chain and hostname. `.require` accepts self-signed certificates for loopback test servers.
- STARTTLS never downgrades. When the server does not advertise it, `send` fails with `StartTlsUnavailable`. Bytes the server pipelines before the TLS handshake are rejected.
- Credentials require TLS, otherwise `send` fails with `InsecureAuthentication`. Authentication uses AUTH PLAIN, and the encoded credentials are zeroed after use.
- `timeout_ms` bounds the whole conversation. When it expires or the caller is canceled, the session is canceled and the socket is closed. A partially sent DATA is never terminated, so the server discards it. Once the server has accepted the message, `send` succeeds even if the server never answers `QUIT`.
- Replies are classified as `TemporaryFailure` (4xx, retry), `PermanentFailure` (5xx) or `AuthenticationFailed`. If any recipient is rejected, `send` fails before DATA. Server reply text never appears in errors.

## Retries and duplicates

A server can accept a message and lose the connection before its reply arrives. `send` then returns an error although the message was delivered, and nothing in SMTP can tell the two cases apart. A queued job sends again, because a second copy is better than a missing password reset. A recipient can therefore get a message twice, but never misses one while retries remain.

Every retry carries the same `Message-ID`, so mail systems that drop repeated IDs can hide the copy. Not all of them do. `mailer.queue` picks the ID when it dispatches, [notifications](notifications.md) use their delivery ID, and queued identity mail derives one from its sealed record. Set `Envelope.id` yourself when you retry `send` in your own code, or when a custom queue backend has no `io` field.

## Queued delivery

Register `mail.Job(Welcome)` with your [queue](queue.md) registry and dispatch with `mailer.queue(Jobs, &backend, Welcome{...}, envelope, .{ .queue = "mail" })`. The mailable is rendered and validated first, so a bad message fails at dispatch. The queue record then stores only the mailable's fields and the envelope. Rendering and sending happen on the worker, which finds the `Mailer` through `Context.ptr`. The job's correlation ID becomes the message's `X-Correlation-ID`. Worker retries, deadlines and failed-job handling apply unchanged. Worker execution memory is deliberately small, so set `Smtp.connection_allocator` to a general-purpose allocator for socket and TLS buffers.

Queue records are ordinary records. Do not put reset tokens or verification secrets in a mailable's fields. Store a reference instead and resolve it in the mailable.

## Testing

- `mail.Fake` offers `expectSent(M, n)`, `expectNotSent(M)`, `expectSentTo(M, email)` across To, Cc and Bcc, and `countWhere(M, context, pred)` over the recorded `*const Message`.
- `mail.Faulty` fails sends during a [failure sweep](#fail-every-send).
- `zig build test-mail` runs the offline suite. It covers MIME structure, escaping, BCC privacy, streaming limits, allocation failures, queued rendering, and scripted SMTP rejections, downgrade attempts and deadlines.
- `python tests/mailpit.py .zig-cache/mailpit/mailpit.exe [zig args]` starts two disposable loopback [Mailpit](https://github.com/axllent/mailpit) v1.35.1 sinks on dynamic ports. One serves plaintext with optional STARTTLS, the other implicit TLS with an authentication file. Both use strict RFC header checks. The runner then checks every delivery through the Mailpit API. Verify the Mailpit download against the release's SHA-256 digest. The Windows amd64 archive is `9d2c3cff5066130b4ec441a6d4e8bc53bc291ad9eaaab640ae120f912d708d27`.

## Fail every send

`Faulty` injects the faults of a [failure sweep](development.md#fail-every-database-call) into another transport. Give it to the application's `Mailer` and check the `Fake` behind it:

```zig
pub fn init(c: *Notify, faults: *bazig.testing.Faults) !void {
    try c.f.init();
    c.f.conn.faults = faults;
    c.faulty = .{ .inner = c.f.fake_mail.transport(), .faults = faults };
    c.f.mailer.transport = c.faulty.transport();
}
```

`reply_lost` delivers the message and returns `error.Timeout`. Every other fault returns `error.TemporaryFailure` and delivers nothing. Each message uses its own connection, so `dropped` behaves like `busy`. In `check`, run the worker again and assert that every recipient has a message and that copies share their `id`. `MailSweep` in the [services example](../examples/services/tests.zig) does this.
