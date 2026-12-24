# Cookbook

Short recipes for building Bazig applications. Each links to the full guide and uses Zig 0.17.1. Run `zig build` in the framework checkout and add `zig-out/bin` to `PATH` before using `bazig`.

## Native MVC CRUD with optional Identity

```sh
bazig new notebook --mvc --auth
cd notebook
bazig migrate
bazig test
bazig serve
```

The generated controller decodes a `Note` form, scopes reads and writes to the signed-in user, copies bounded rows into request storage and renders a compiled `.bz.html` page with a localized layout. Omit `--auth` for shared notes. Edit `resources/views/notes.bz.html` and the `notes.json` catalogs, then run `bazig lang:check --strict`. See [development](development.md#mvc-notes), [views](views.md) and [i18n](i18n.md).

## Server-driven Vue page (Inertia)

```sh
bazig new dashboard --vue
cd dashboard
npm ci
bazig dev
```

Declare page props in `src/pages.zig`, regenerate `resources/js/generated/pages.ts` and `lang.ts` with `zig build types`, and render with `state.adapter().render(ctx, "Tasks", props, .{ .shared = ..., .errors = ... })`. Use `inertia.wants(ctx, "Tasks", "tasks")` for partial reloads and `FlashStore` for one-time flash/validation errors. Customize the look in `resources/css/app.css`, `components/Ui*.vue` and `layouts/AppLayout.vue`; the `--ui=none` starter keeps the same logic with minimal Tailwind utilities. See [Vue](vue.md) and [Inertia](inertia.md).

## Standalone Vue SPA with a generated client

```sh
bazig new dashboard --vue --spa
cd dashboard
npm ci
bazig dev
```

The SPA uses Vue Router, shared composables (`useApi`, `useI18n`, `useForm`, `useTasks`), lazy `common.json` catalogs and a typed Fetch client generated from `src/contracts.zig`. `bazig dev --spa` proxies same-origin API calls to Zig; `bazig build --release` compiles Vite into `public/build` and stages `public/` beside the binary. Keep private `validation.json` and `server.json` out of the `common` client domain. See [Vue](vue.md) and [OpenAPI](openapi.md#typed-fetch-client).

## Localize server pages and browser catalogs

1. Add JSON files under `resources/lang/en/<domain>.json` and `fr/<domain>.json`.
2. Compile them in `build.zig` with `bazig.lang(b, dep).compile(b.path("resources/lang"), "en")` and add the `lang` and `bazig_i18n` imports.
3. Select a request locale with `lang.select(ctx, .{})` (URL/user/cookie/`Accept-Language`) and pass `lang.bind(locale)` to templates.
4. Use `app.describeProblems` with `lang.describe(l, field, code, limits)` for RFC 9457 error messages.
5. Export only browser-safe domains with `bazig.lang(b, dep).typescript(dir, "en", &.{"common"})` and run `bazig lang:check --strict`.

Plural forms use CLDR categories and exact `=N` keys; placeholders are checked at compile time. See [i18n](i18n.md) and [typescript](typescript.md).

## Declare a typed API and generate clients

```zig
const NewPost = struct {
    title: []const u8,
    pub const rules = .{ .title = .{ .required = true, .min = 3, .max = 120 } };
};
pub const create_post = bazig.Contract(.{
    .id = "createPost",
    .method = .POST,
    .path = "/api/posts",
    .body = .{ .json = NewPost },
    .responses = union(enum) { created: Post },
});
```

Register with `try app.operation(create_post, createPost);`, add `openapi` metadata in the contracts module, then use `bazig.openapi(b, dep).steps(...)` and `clientSteps(...)`. Run `bazig openapi:generate`, `bazig client:generate`, check freshness in CI with `:check`, and compare breaking changes with `bazig openapi:diff`. In browsers send CSRF with `X-CSRF-Token`; generated clients accept a `csrf.token` callback. See [contracts](contracts.md), [OpenAPI](openapi.md), [services typed API](services.md#typed-api-and-generated-client) and [fullstack](fullstack.md).

## Serve assets from files, binary or CDN

- **Filesystem + fingerprinting:** call `bazig_assets.build(gpa, io, resources, build_dir, &.{"css/app.css", "js/app.js"}, limit)` and parse/load `manifest.json` at startup. Register routes with `assets.Mount.register` or `Response.sendAsset`.
- **Embedded:** build `assets.Manifest.init(gpa, &.{.{ .name = "css/app.css", .bytes = @embedFile("app.css") }})` and use `assets.Mount{ .source = .{ .embedded = &inputs } }`.
- **CDN:** set `Resolver.origin = "https://cdn.example.org"` (or `Vite.origin`); templates still receive the resolved URL through an attribute.
- **Vite:** configure `base: command === "build" ? "/build/" : "/"`, load `.vite/manifest.json` with `ViteManifest.load`, emit tags with `Vite.tags` and serve chunks via `ViteMount`. `DevReload` adds browser reload only when `APP_ENV=development` and `BAZIG_DEV_RELOAD=1`.

See [assets](assets.md), [frontend tooling](assets.md#development-reload-and-cli-commands) and [Journal](journal.md) for an embedded stylesheet plus optional editor bundle.

## Stream uploads and process them in the background

Register `app.upload(.POST, "/articles/:id/assets", "assets.store", .{ .max_bytes = ..., .temp_dir = uploads }, handler)`, inspect leading bytes with `file.head`, keep the file with `file.keep`, and record metadata in the same transaction as a queued job (`queue.Sql` + `dispatch`). Record the storage key in its own row before writing the file, so maintenance can delete a file whose upload never finished. See [storage](storage.md#fail-every-storage-call). Run `queue.Worker` in a separate process with `queue:work --stop-when-empty`, classify permanent failures, and deliver notifications through `bazig_notifications.Dispatcher`. The [services example](services.md#services-example) exercises the full flow including retry, recovery and scheduling.

## Publish notifications and read the inbox

Add `notifications.Inbox.schema` and `notifications.Inbox.deliveries_schema` to your migrations. Define a notification with `id`, `via` (`"database"`, `"mail"`, `"webhook"` or custom) and `toMail` when mail is used. Call `dispatcher.send` for immediate delivery or `dispatcher.queue(Jobs, ...)` for retryable per-channel jobs; run a worker with the dispatcher as `Context.ptr`. Read the signed-in user's inbox through `notifications.Inbox.list/markRead/markAllRead`, scoped by user ID. Preserve recipient locale for translated mail/queued jobs. See [notifications](notifications.md).

## Add a rich-text editor to a server-rendered page

Keep the native `<textarea>` as the form control, mount an isolated Vue/Tiptap component over it and sync HTML back on input and submit. Preserve the server sanitizer as the authority on save, offer a source-mode textarea for markup outside the visual schema, and load editor packages only for that application (`package.json` + lockfile). Journal's [editor](journal.md#rich-text-editor) demonstrates figure/caption round trips, link titles, media picker uploads through `POST /admin/media`, and a no-JavaScript fallback.

## Build a complete CRUD application with Identity and policies

Use [examples/fullstack](../examples/fullstack/src/app.zig) as a reference: `auth.Store` registration/verification/session rotation, a `Policy` checked in both page mapping and API handlers, SQLite projects schema, Inertia pages (`Projects`, `Account`, `Inbox`), generated client mutations with CSRF headers, private server catalogs and inbox/mail notifications on publish. Run `zig build fullstack -- migrate:fresh --seed` and `python tests/fullstack.py -v`. See the [full-stack guide](fullstack.md).
