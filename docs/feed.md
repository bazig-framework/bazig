# Atom feeds

`bazig_feed` writes Atom 1.0 feeds and sends them through Bazig's chunked response writer. It has no RSS support and depends only on `bazig`.

Import `dep.module("bazig_feed")` as `bazig_feed` on the application module.

## Send a feed

```zig
const bazig = @import("bazig");
const feed = @import("bazig_feed");

fn articles(ctx: *bazig.Context) !void {
    const entries = [_]feed.Entry{
        .{
            .id = "https://example.org/articles/1",
            .title = "Hello",
            .link = "https://example.org/articles/1",
            .updated = 1700000000,
            .published = 1699000000,
            .summary = "A short plain-text summary.",
        },
    };
    try feed.send(ctx, .{
        .id = "https://example.org/feed.xml",
        .title = "Articles",
        .link = "https://example.org/",
        .self_link = "https://example.org/feed.xml",
        .author = "Example",
        .lang = "en",
    }, &entries);
}
```

`send` replies with `Content-Type: application/atom+xml; charset=utf-8`, chunked transfer encoding and one entry at a time. It allocates nothing and borrows every slice until it returns, so load rows into request storage before calling it. Register the handler on `app.get`; only `GET` and `HEAD` are accepted (`error.InvalidMethod`).

## Validators and conditional GET

`ETag` is a strong SHA-256 tag over the feed fields and entries. `Last-Modified` is the newest entry's `updated` time, or `feed.updated` when there are no entries. Both replies carry `Cache-Control: no-cache`. A matching `If-None-Match` (weak comparison, tag lists or `*`) receives `304 Not Modified` with the validators and no body. `HEAD` returns the headers and no body.

Set `feed.updated` when passing no entries; an empty feed without it returns `error.InvalidFeed`. When entries exist, their newest `updated` value is used for `<updated>` and `Last-Modified`.

## Format and validation

Output is Atom 1.0 with `xml:lang` from `feed.lang` and RFC 3339 UTC dates (`YYYY-MM-DDTHH:MM:SSZ`) from Unix seconds. Text and attributes escape `&`, `<`, `>`, `"` and `'`. All input is validated before any bytes are written: missing required fields or an invalid BCP 47 language tag return `error.InvalidFeed`, timestamps outside 1970–9999 UTC return `error.InvalidDate`, and characters outside XML 1.0 or invalid UTF-8 return `error.InvalidCharacter`.

`feed.escape(out, text)` writes escaped XML text or quoted-attribute content with the same rules. `feed.write(out, meta, entries)` renders the same document to any `std.Io.Writer` without HTTP. Entry ids must be unique within a feed; callers provide stable absolute IRIs for `id` and absolute URLs for links.

Only `If-None-Match` is evaluated; `If-Modified-Since` is not. Timestamps are formatted in UTC, so convert local dates before calling. Bump an entry's `updated` time when its content changes.

## Verify

```sh
zig build test-feed
python tests/feed.py -v
```

`zig build test-feed` covers XML escaping, date formatting, validation errors, validators, `304`, `HEAD` and chunked output. `tests/feed.py` parses the golden fixture with Python's `ElementTree` and checks the RFC 4287 required feed and entry elements, RFC 3339 dates, `xml:lang`, escaping and link roles.
