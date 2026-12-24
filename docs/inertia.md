# Inertia adapter (`bazig_inertia`)

`bazig_inertia` is an optional Zig server adapter that connects Bazig routes directly to the official `@inertiajs/vue3` client. It depends only on `bazig` and `std`; the core HTTP module stays completely independent of Inertia.

## Rendering pages

```zig
const bazig = @import("bazig");
const inertia = @import("bazig_inertia");

const adapter: inertia.Adapter = .{
    .version = asset_version,
    .root = renderRoot,
};

fn renderRoot(ctx: *bazig.Context, out: *std.Io.Writer, page_json: []const u8) !void {
    try out.writeAll("<!doctype html><html><head><title>App</title></head><body>");
    try inertia.writeRootElement(out, "app", page_json);
    try out.writeAll("</body></html>");
}

fn tasksIndex(ctx: *bazig.Context) !void {
    const consumed = try state.flash.take(ctx);
    const items = if (inertia.wants(ctx, "Tasks", "tasks")) try loadTasks(ctx) else &.{};
    try adapter.render(ctx, "Tasks", TasksProps{ .tasks = items }, .{
        .shared = SharedProps{ .app_name = "App", .flash = consumed.flash },
        .errors = consumed.errors,
    });
}
```

- **First load (no `X-Inertia: true`)**: invokes `root(ctx, out, page_json)` and replies `text/html; charset=utf-8` with `Vary: X-Inertia`, `Cache-Control: no-store`, `X-Content-Type-Options: nosniff` and `X-Frame-Options: DENY`. `writeRootElement` emits `<script data-page="app" type="application/json">...</script><div id="app"></div>` for Inertia v3 and escapes `<`, `>` and `&` as JSON `\u00xx` sequences so `</script>` can never break out.
- **Subsequent visits (`X-Inertia: true`)**: replies `application/json` with `X-Inertia: true`, `Vary: X-Inertia` and `Cache-Control: no-store`.
- **Partial reloads**: when `X-Inertia-Partial-Component` matches the rendered component, `X-Inertia-Partial-Data` includes only listed prop keys and `X-Inertia-Partial-Except` excludes listed keys (`errors` is always included). Call `inertia.wants(ctx, component, key)` before loading expensive data so unrequested props are skipped on the server as well as omitted from JSON.
- **Asset versioning**: on `GET` Inertia visits, when `adapter.version` is non-empty and differs from `X-Inertia-Version`, `render` replies `409 Conflict` with `X-Inertia-Location: <request-url>` and `Vary: X-Inertia`, instructing `@inertiajs/vue3` to perform a full hard reload. Use `inertia.assetVersion(manifest_bytes, &buf)` for a deterministic 16-hex-char SHA-256 prefix with zero heap allocation.
- **External redirects**: `inertia.location(ctx, url)` validates `url` against control bytes and sends `409 Conflict` + `X-Inertia-Location` on Inertia requests or `303 See Other` + `Location` on ordinary browser requests.
- **Redirects, flash and validation errors**: `ctx.redirect(path)` sends `303 See Other` as required after `POST`/`PATCH`/`DELETE`. `inertia.FlashStore` stores one-time flash messages and field validation errors (including scoped `X-Inertia-Error-Bag` names) keyed by a random 128-bit opaque `HttpOnly; SameSite=Lax` cookie (`bazig_flash`). `take(ctx)` consumes and removes the entry, copying strings into `ctx.allocator()`.

## Typed page props

Declare page-property structs in a plain Zig module (`src/pages.zig`) with `pub const typescript = .{ SharedProps, HomeProps, TasksProps };` and generate `resources/js/generated/pages.ts` through `bazig.typescript(b, dep).generate(...)`. No REST endpoints are required.

## Ownership, bounds and failures

- `Adapter` borrows `version` and `root` and is safe to share across concurrent requests. `max_page_bytes` (default 2 MiB) and `max_html_bytes` (default 4 MiB) bound per-request serialization and return `error.PageTooLarge` if exceeded.
- `FlashStore` owns queued flash/error strings with its `gpa` up to `max_entries` (default 256, evicting the oldest entry when full), cleans up cleanly on allocation failures and releases all memory on `deinit`.
- `Response.sendWithHeaders` validates every additional header name and value against control characters and caps extra headers at 8.

Run `zig build test-inertia` for the Zig unit/HTTP/OOM suite ([tests/inertia.zig](../tests/inertia.zig)) and `python tests/inertia_vue.py -v` for end-to-end Vite, Vitest and Chromium verification.
