# Native templates

Use Zig 0.17.1 and the same Bazig package dependency as the application. Templates are trusted application source. Only the model holds request data. The build compiles each page into a cached Zig module on the host, including when targeting a different operating system.

## Build a page

In the application's `build.zig`, use the existing dependency `dep` and application module `app`. Include `resources` in the project's `build.zig.zon` paths when packaging templates.

```zig
const views = @import("bazig").views(b, dep);
const page = views.compile(b.path("resources/views/news.bz.html"));
app.addImport("news", page);
```

Create `resources/views/news.bz.html`.

```html
<h1>{{ title }}</h1>
@if (user) |u| {<p>{{ u.name }}</p>}
@for (items) |item| {<li>{{ item }}</li>}
```

Render to a caller-owned writer. Each page accepts a named or anonymous struct. The writer, model and all data referenced by the model must remain valid until rendering returns. The generated code retains nothing and allocates no memory. Helpers and the writer may allocate according to their own contracts.

```zig
const std = @import("std");
const news = @import("news");

pub fn example(out: *std.Io.Writer) !void {
    const User = struct { name: []const u8 };
    try news.render(out, .{
        .title = "News & updates",
        .user = @as(?User, .{ .name = "Ana" }),
        .items = @as([]const []const u8, &.{ "Events", "Articles" }),
    });
}
```

The heading contains `News &amp; updates`. A short writer returns `error.WriteFailed` and can contain partial output. Discard partial buffers on failure.

## Expressions and partials

- Use `@if (visible) {…} else {…}` for a boolean, a capture for an optional value and `@for` for arrays and slices. Use `@@`, `@{` and `@}` for literal delimiters.
- Interpolate text, numbers and booleans. Use dotted fields, comparisons, `and`, `or`, `!`, parentheses and literals. Expose presentation helpers through the model. For example, `{{ label() | suffix }}` calls `model.suffix(model.label())`. Values with a `writeEscaped` method, such as [translations](i18n.md#templates), escape themselves. Keep imports and statements in Zig.
- Register a partial with `page.addImport("item", views.compile(b.path("resources/views/item.bz.html")))`. Use `@include(item, row)` inside a loop to render the partial with `row` as its model. Use explicit imports for every nested partial.
- Parser errors give the file, one-based line and byte column and a source excerpt. Field and block type errors include the path through calling templates. Zig diagnoses helper signatures and operand errors in the generated module.

The compiler accepts up to 1 MiB of input per file, 4,096 directives and 32 nested blocks. Paths and expressions are limited to 4,096 bytes each. Expressions allow up to 256 tokens. Edit the source template to invalidate its generation step. Generated files stay in the build cache.

Run `zig build test-view` for the [render fixtures](../tests/view.zig) and `python tests/view_build.py -v` for consumer builds, cache behavior and diagnostics.

## Layouts and HTTP

Import `dep.module("bazig_view")` as `bazig_view` on the application module. Compile a layout and link component with the same build helper as the news page.

```html
<header>{{ header }}</header><main>{{ slot }}</main>
```

Each slot is a model field. Use `slot` for the body and name additional slots as needed. Pass an empty string to leave a slot empty. Properties are checked when Zig instantiates the renderer. Components write directly to the outer writer.

```zig
const view = @import("bazig_view");

pub fn index(ctx: *@import("bazig").Context) !void {
    var buffer: [8192]u8 = undefined;
    const header = view.component(@import("link"), .{
        .href = "/news", .title = "Latest news", .text = "Read",
    });
    try view.respond(ctx, @import("layout"), .{
        .header = header, .slot = "Today's updates",
    }, &buffer);
}
```

See the [link template](../tests/views/link.bz.html) and [layout](../tests/views/layout.bz.html). The application owns the buffer and all borrowed properties through the call. Buffered rendering returns `error.PageTooLarge` on writer exhaustion before committing any headers. A handler can still send a fallback response. Use `view.stream` with the same arguments for explicit chunked output. Propagate errors after commitment so the dispatcher closes the incomplete connection.

Mailables can call a compiled page's `render` in their HTML callback. Propagate its errors. The mailer maps allocating writer failure to `OutOfMemory` and preserves other errors such as `InvalidUrl`.

## Output contexts

- Ordinary values are escaped in text and supported quoted attributes. Blocks and partials begin and end in HTML text. Place an entire dynamic URL in its quoted attribute. Build query parameters in Zig before rendering. Invalid URLs return `error.InvalidUrl`. Script sources and stylesheet links require root-relative paths.
- Dynamic element names, unquoted values, event handlers, inline scripts and styles are unsupported. The compiler rejects ambiguous markup and foreign content such as inline SVG and MathML. Use separate static assets where appropriate.
- Use `try view.sanitize(&storage, article)` for authored HTML. Use `view.trusted(stored)` only for markup already known to be safe. Both produce `TrustedHtml`, which can bypass escaping only in HTML text. Keep the backing storage intact through rendering.
- `try view.json(&storage, value)` serializes JSON for HTML text and escapes HTML delimiters. The result borrows a suffix of the supplied buffer. Both serialization and sanitization need separate, non-overlapping input and output storage. Exhaustion returns `error.WriteFailed`.
