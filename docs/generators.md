# File generators

Run each command beside the application's `build.zig`. Bazig creates missing directories, writes one editable file and prints its path. If the file exists, the command exits with status 1 and preserves your edits. You choose where to register the new file.

| Example | File created | Inputs to the generated file |
| --- | --- | --- |
| `bazig make:view order_list` | `resources/views/order_list.bz.html` | A `title` for the heading |
| `bazig make:component order_card` | `resources/views/components/order_card.bz.html` | A `slot` for the contents |
| `bazig make:layout store` | `resources/views/layouts/store.bz.html` | A language tag in `lang`, a `title` and the main `slot` |
| `bazig make:page order_list` | `resources/js/pages/OrderList.vue` | A required `title` string |
| `bazig make:vue-component order_card` | `resources/js/components/OrderCard.vue` | An optional `title` string and the default slot |
| `bazig make:lang fr-CA orders` | `resources/lang/fr-CA/orders.json` | An empty JSON object ready for translations |

Use the same lowercase snake case as the [Zig generators](development.md). Start with a letter and use at most 64 ASCII letters, digits and underscores. Avoid doubled or trailing underscores, Zig keywords and primitive names. Vue filenames use PascalCase. Supply a name without directories or an extension.

## Native templates

Use the [template compiler](views.md) in `build.zig` to register each file. For example, given an application module `app` and the Bazig dependency `dep`, register the view and layout together.

```zig
const views = @import("bazig").views(b, dep);
app.addImport("orders", views.compile(b.path("resources/views/order_list.bz.html")));
app.addImport("store", views.compile(b.path("resources/views/layouts/store.bz.html")));
```

Pass a compiled component as the layout's `slot`. Here `view` is the imported `bazig_view` module and `out` is a writer.

```zig
const body = view.component(@import("orders"), .{ .title = "Recent orders" });
try @import("store").render(out, .{ .lang = "en", .title = "Orders", .slot = body });
```

## Vue pages and components

In a server-driven starter, render the page named `OrderList` with a `title` prop. In the SPA, import `OrderList.vue` in the router and pass the prop from the route. Import `OrderCard` from `../components/OrderCard.vue` in either page and put the contents inside `<OrderCard title="Details">…</OrderCard>`.

## Language files

`make:lang TAG DOMAIN` takes a canonical language tag such as `en` or `fr-CA` and a domain of 1 to 64 ASCII letters, digits, hyphens or underscores. Create the default [catalog](i18n.md) first. Define keys in that file, translate them in the other languages and check for missing translations.

```sh
bazig make:lang en orders
bazig make:lang fr-CA orders
# Add {"title":"Orders"} and {"title":"Commandes"} to the respective files.
bazig lang:check --strict
```

The application can now translate `orders.title`. Choose explicitly which domains to expose to the browser.
