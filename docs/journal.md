# Bazig Journal

Bazig Journal is the reference publishing application in [examples/journal](../examples/journal/main.zig), built as `bazig-journal`. Readers browse published articles, categories and full-text search results; signed-in editors write drafts, preview, publish, unpublish and delete articles, manage categories and upload images. Journal also demonstrates incremental adoption of compiled native views, fingerprinted assets, English and French localization and an optional isolated Vue/Tiptap rich-text editor while keeping its schema, authentication, workflows and sanitized HTML storage.

## Try it locally

From the framework checkout with Zig 0.17.1:

```sh
zig build journal -- migrate:fresh --seed
zig build journal
```

The `journal` build step stores its database at `zig-out/journal.sqlite` and images in `zig-out/journal-media`. Open the printed URL to read the seeded articles, or sign in at `/login` as `editor` with the passphrase `journal demo passphrase` to open `/admin`. Press Enter to stop in development.

The editor bundle is optional and isolated in `examples/journal/package.json` with a committed `package-lock.json`. Install and build it explicitly when you want the Tiptap editor in your browser; without it the article form remains a working native textarea:

```sh
npm ci --prefix examples/journal
npm run build --prefix examples/journal
zig build journal
```

The build writes `examples/journal/public/build/.vite/manifest.json`; `zig build journal` points `JOURNAL_ASSETS_DIR` at `examples/journal/public/build`. Ordinary Zig builds never run npm or need Node.

For a production database, run `migrate` instead of `migrate:fresh --seed` and create editors with `user:create`:

```sh
zig-out/bin/bazig-journal migrate
printf '%s\n' 'a-long-editor-passphrase' | zig-out/bin/bazig-journal user:create alice
```

## Native views, assets and localization

- **Compiled pages.** Every page is a `.bz.html` template under [examples/journal/resources/views](../examples/journal/resources/views), compiled by the framework `viewCompiler` into typed Zig modules during `zig build`. Controllers pass request-owned lists, formatted dates, localized messages and prebuilt whole URLs as models; [layout.zig](../examples/journal/layout.zig) streams each compiled page through `ctx.beginHtml` with bounded chunks so large sanitized bodies do not need a full-page buffer. Escaping, trusted article bodies and link checks are enforced by the template compiler.
- **Localization.** [resources/lang/en/journal.json](../examples/journal/resources/lang/en/journal.json) and [resources/lang/fr/journal.json](../examples/journal/resources/lang/fr/journal.json) compile with `bazig_i18n`. Journal selects a locale per request from the `locale` cookie or `Accept-Language`, sets `<html lang>` and `dir`, and localizes navigation, labels, validation, upload errors, editor toolbar labels and messages. Authored article titles, summaries and bodies stay in their original language and are never translated.
- **Assets.** [resources/journal.css](../examples/journal/resources/journal.css) is embedded in the binary and fingerprinted with `bazig_assets.Manifest`, resolved through `bazig_assets.Resolver` and served by `bazig_assets.Mount` at `/build/css/journal.<hash>.css` with immutable caching, ETags, `nosniff`, HEAD and 304 responses. The optional Vite manifest for the editor is loaded from `JOURNAL_ASSETS_DIR` (`public/build` by default in development via the build step); its files are mounted at `/build/*` by `ViteMount` and referenced with `Vite.tags`. In development, `BAZIG_VITE_URL` selects the Vite dev server for the editor entry. Without an editor manifest the page still serves the embedded stylesheet and emits no editor script.

## Public site and editor routes

Run `zig build journal -- routes` to print the compiled route table from [routes.zig](../examples/journal/routes.zig). Any other path shows the localized "not found" page through [`app.onError`](http.md#headers-errors-and-other-origins).

| Route | Name | Access | Behavior |
| --- | --- | --- | --- |
| `GET /` | `home` | Public | Published articles, ten per page (`?page=1..10000`), newest first, with categories on page 1 |
| `GET /articles/:slug` | `articles.show` | Public | Published article by slug; drafts return 404 |
| `GET /categories/:slug` | `categories.show` | Public | Published articles in a category, paginated |
| `GET /search` | `search` | Public | Ranked SQLite FTS5 search (`?q=`) over published articles with highlighted snippets |
| `GET /media/:name` | `media.show` | Public | Uploaded image with `cache-control: public, max-age=31536000, immutable` and `nosniff` |
| `GET /build/css/journal.<hash>.css` (and built editor files) | static | Public | Fingerprinted `bazig_assets` files with immutable caching |
| `GET /health/live`, `GET /health/ready` | `health.*` | Public | Uncacheable [health](services.md#health-and-diagnostics) reports. Readiness checks the database and returns 503 when it is down. It discloses only the overall state. |
| `GET /login`, `POST /login`, `POST /logout` | `session.*` | Public | Cookie-backed editor sign-in and sign-out |
| `GET /admin` | `admin.articles.index` | Editor | All drafts and published articles, most recently updated first |
| `GET /admin/articles/new`, `POST /admin/articles` | `admin.articles.create`, `.store` | Editor | Create a draft or save and publish immediately |
| `GET /admin/articles/:id/edit`, `POST /admin/articles/:id` | `admin.articles.edit`, `.update` | Editor | Edit an article; duplicate or invalid slugs return 422 |
| `GET /admin/articles/:id/preview` | `admin.articles.preview` | Editor | Render a draft or published article in the public article layout |
| `POST /admin/articles/:id/publish`, `.../unpublish`, `.../delete` | `admin.articles.*` | Editor | Publish (keeping the first `published_at`), revert to draft, or delete |
| `GET /admin/categories`, `POST /admin/categories`, `POST /admin/categories/:id/delete` | `admin.categories.*` | Editor | List, create and delete categories; deleting a category leaves its articles uncategorized |
| `GET /admin/media`, `POST /admin/media`, `POST /admin/media/:id/delete` | `admin.media.*` | Editor | List, upload (up to 5 MiB) and delete images |

Every `POST` handler behind sign-in verifies the session cookie and a hidden `_csrf` field.

## Rich-text editor

Article create and edit pages contain the server-rendered form with a native `<textarea id="body" name="body">` and, when the bundle is available, a mount point hydrated by [resources/js/editor.ts](../examples/journal/resources/js/editor.ts). The package is pinned and isolated to Journal:

- `vue@3.5.47`, `@tiptap/vue-3@3.35.2`, `@tiptap/core@3.35.2`, `@tiptap/starter-kit@3.35.2`, `@tiptap/extension-image@3.35.2` (build and test tooling in `examples/journal/package.json` and `package-lock.json`).
- `EditorToolbar`, `EditorLinkDialog`, `EditorImageDialog` and `JournalEditor` are headless Vue components with accessible labels read from the localized page catalog; the visual styling lives in Journal's embedded stylesheet.
- The serializer preserves Journal's allowed markup: headings `h2`–`h4`, paragraphs, emphasis, lists, quotations, code, rules, links with `href`/`title`, images with `src`/`alt`/`title`/`width`/`height`, and custom `figure`/`figcaption` blocks. Client-side link validation rejects unsafe schemes; the server sanitizer remains authoritative on every save.
- **Source mode** shows the raw HTML in a textarea so editors can change markup the visual schema does not model; switching back reloads the visual editor from that HTML without discarding the textarea value.
- **Media flow.** The image toolbar opens a dialog listing existing uploads and accepts a new JPEG, PNG, WebP or GIF through the existing `POST /admin/media` endpoint. Normal form posts still redirect to the gallery; requests with `Accept: application/json` receive `201` `{"src":"/media/…","name":"file.png"}` on success or a localized `422` `{"message":"…"}` on refusal. Inserting with a caption creates a `<figure>` with `<img>` and `<figcaption>`; without a caption it inserts an image.
- **Progressive enhancement.** Without JavaScript, or when no editor manifest is present, the native textarea stays visible and the same form submits and saves HTML; the delete form's confirmation is also only attached by the editor script, so no-JS deleting still works. The editor syncs its HTML to the native textarea on every change and before form submission; server-side sanitization and storage are unchanged.

## Sanitized HTML, search and slugs

- **Sanitization on save.** Article bodies are plain HTML up to 200 KiB (`body_bytes` is 256 KiB and `scratch_bytes` is 1 MiB in [app.zig](../examples/journal/app.zig)). When an editor saves, `bazig.html.sanitize` parses the markup, regenerates clean HTML from an allowlist (`p`, `br`, `h2`–`h4`, `strong`, `b`, `em`, `i`, `u`, `s`, `code`, `blockquote`, `ul`, `ol`, `li`, `pre`, `hr`, `figure`, `figcaption`, `a`, `img`) and extracts plain visible text into `body_text`. Scripts, styles, `<svg>`, `<math>`, event handlers, unknown elements and unsafe URL schemes are removed; nesting stops at 32 levels. Stored `body_html` is rendered without escaping only through `view.trusted`.
- **Round trips.** Saving an article with figures, captions and titled links keeps that allowed markup through edit, preview, publication and the textarea fallback. Unsupported constructs can still be edited in source mode; the server sanitizer removes anything outside the allowlist on save.
- **Full-text search.** Migration `0003_articles` maintains an external-content FTS5 index (`articles_search`) via triggers on `articles`. Search queries split input into words (up to eight terms), quote each term so FTS5 operators stay literal, apply a prefix match on the last term, filter to `status = 'published'`, rank by BM25 (weighting title above summary and body), and escape snippets before turning SQLite's markers into `<mark>` tags. Drafts never appear in public listings, category pages, article routes or search results.
- **Slugs.** Leave the slug blank to derive one from the title. `slug.fromTitle` transliterates common Latin accents (for example, `Égalité à l'école` becomes `egalite-a-l-ecole`), collapses separators to single hyphens and caps length at 80 characters.

## Images

`POST /admin/media` is registered with `app.upload`, streaming `multipart/form-data` through the worker's body buffer into `MEDIA_DIR/.uploads` so worker memory stays fixed for large files. The handler checks the 5 MiB limit, identifies JPEG, PNG, WebP or GIF from the first 12 bytes (ignoring browser MIME types and rejecting SVG), moves the file under a random 32-character lowercase hex name plus extension, and records metadata in the `media` table. `GET /media/:name` rejects any name that does not match that exact pattern before touching the filesystem, then streams the file with `ctx.sendFile`. The editor uses the same upload handler and CSRF check through `fetch`, and the regular multipart form remains available without JavaScript.

## Commands and configuration

Journal shares `bazig_sqlite.commands` with the web template and reads `.env` plus process environment variables.

| Command | Action |
| --- | --- |
| `migrate`, `migrate:status`, `migrate:rollback`, `migrate:reset`, `migrate:fresh [--seed]` | Manage the five embedded migrations in [database.zig](../examples/journal/database.zig) |
| `db:seed` | Insert the development editor and three sample articles |
| `db:backup PATH` | Write a consistent database copy with `VACUUM INTO` (target must not exist) |
| `user:create NAME` | Create an editor account, reading the password from standard input |
| `routes` | Print the finalized route table |

Configuration variables: `APP_ENV` (defaults to `production`; set `development` to also stop on stdin EOF), `APP_HOST`, `APP_PORT`, `BAZIG_WORKERS`, `DB_DATABASE` (default `storage/journal.sqlite`), `MEDIA_DIR` (default `storage/media`), `SESSION_SECURE_COOKIE` (default `false`; set `true` behind HTTPS), `JOURNAL_ASSETS_DIR` (optional directory containing the Vite `.vite/manifest.json` for the editor bundle) and `BAZIG_VITE_URL` (development Vite server origin for the editor entry).

## Verification, deployment and performance

- **HTTP end-to-end check:** `python tests/journal.py` starts `zig-out/bin/bazig-journal` against temporary storage and exercises sign-in, image upload and serving, article creation, preview, publishing, public viewing, search, deletion, logout and graceful shutdown with an in-flight request.
- **Editor and browser check:** `python tests/journal_editor.py -v` runs `npm ci`, strict `vue-tsc --noEmit`, Vitest + Vue Test Utils and the Vite production build for `examples/journal`, then drives the real binary in headless Chromium through localization, Tiptap editing, media upload with caption insertion, link editing, source mode, saving, preview and publication. `zig build test-journal` covers compiled native views, English/French catalogs, fingerprinted CSS caching and rich-content round trips without JavaScript.
- **Deployment:** See the [deployment guide](deployment.md) for ReleaseSafe builds, optional editor assets, the systemd unit, backups, updates and Caddy/nginx reverse proxy configs.
- **Performance:** See [Journal performance on Linux](engineering/journal-performance.md) for throughput, latency, startup, memory and binary size with 1,000 published articles.
