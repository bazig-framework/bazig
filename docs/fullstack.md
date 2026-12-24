# Full-stack example

[examples/fullstack](../examples/fullstack) is a persistent reference application that combines Identity accounts, ownership authorization policies, server-driven Vue pages through [Inertia](inertia.md), typed project APIs with a generated Fetch client, English and French interfaces, validation and notifications. It demonstrates the integration expected from a Bazig application without duplicating the framework in the example.

## Run it locally

From the framework checkout with Zig 0.17.1 and Node 24/npm when you want to build the frontend:

```sh
npm ci --prefix examples/fullstack
npm run build --prefix examples/fullstack
zig build fullstack -- migrate:fresh --seed
zig build fullstack
```

The `fullstack` build step runs the installed `bazig-fullstack` binary with the working directory `examples/fullstack`, storing SQLite at `examples/fullstack/zig-out/fullstack.sqlite`. The seeder creates `demo` (passphrase `bazig demo passphrase`), one published welcome project and one draft. Open the printed URL. Public pages need no account; creating, editing, publishing and deleting projects requires a signed-in verified account. The production Vite bundle is mounted from `examples/fullstack/public/build` when present; development builds can point `BAZIG_VITE_URL` at Vite.

Database commands are shared with Journal:

```sh
zig build fullstack -- migrate
zig build fullstack -- migrate:status
zig build fullstack -- db:backup path/to/backup.sqlite
printf '%s\n' 'a-long-passphrase' | zig build fullstack -- user:create alice
```

## Pages, Identity and policies

- **Server-driven Vue pages.** `GET /` renders the `Projects` page with published projects plus the signed-in user's own drafts, `GET /inbox` renders delivered notifications, and `GET /login`, `/register`, `/verify`, `/account` render the `Account` page modes. `src/pages.zig` declares every page prop and `zig build fullstack-types` regenerates `resources/js/generated/pages.ts` and `lang.ts`.
- **Identity.** Registration, email verification, sign-in, session rotation and logout use `bazig_auth`. Account forms are native full-page posts carrying hidden `_csrf` fields, so they work without JavaScript and preserve server-rendered validation messages. In development, verification codes are written to the server log by `auth.LogNotifier`; production sends them through `bazig_notifications.Identity` using `APP_URL` and the configured mailer.
- **Policies.** `Policy` in [src/app.zig](../examples/fullstack/src/app.zig) grants view access for published projects or owners, and edit/delete/publish/unpublish access only to verified owners. Pages receive a `can_edit` flag, and every typed API handler checks the same policy before changing data. Another user receives a localized `403` Problem Details reply rather than a UI control.
- **Persistent CRUD.** Projects live in SQLite through `bazig_sqlite` and `bazig_db` migrations (`auth.schema`, `0002_projects`, `notifications.Inbox.schema`, `notifications.Inbox.deliveries_schema`). Typed APIs cover list, read, create, update, delete, publish and unpublish. The Vue page uses the generated client from `resources/js/generated/api.ts` for mutations with the current CSRF token, then reloads only the `projects` prop through Inertia.
- **Localization.** `resources/lang/{en,fr}/common.json` are compiled for Zig and exported as client key types for the `common` domain only. Validation messages and server-only error text live in the private `validation.json` and `server.json` domains, excluded from the generated browser types. The layout switches locale through `POST /locale`, which stores the cookie used by server-side locale selection. Authored project titles and summaries are never translated.

## Notifications

Publishing a project notifies every verified user immediately through `bazig_notifications` using the `database` inbox channel and `mail`. Recipients get an inbox row rendered on `/inbox` (with Mark all read) and a message through the configured mailer (stdout log by default, SMTP when `MAIL_HOST` is set). Publishing the same project again does not send duplicate notifications. The inbox query is scoped to the signed-in user.

## Typed API and generated client

`src/contracts.zig` declares the typed operations and `openapi` metadata. Generated outputs are committed and checked:

```sh
zig build fullstack-openapi fullstack-client   # regenerate openapi.json and resources/js/generated/api.ts
zig build fullstack-openapi-check fullstack-client-check
```

| Operation | Method and path | Success | Notes |
| --- | --- | --- | --- |
| `listProjects` | `GET /api/projects` | `200 ProjectList` | Published projects plus own drafts when signed in |
| `getProject` | `GET /api/projects/:id` | `200 Project` | Non-visible drafts return localized 404 Problem Details |
| `createProject` | `POST /api/projects` | `201 Project` | Verified session and `X-CSRF-Token`; `title` 3-120 bytes, `summary` up to 500 bytes |
| `updateProject` | `PUT /api/projects/:id` | `200 Project` | Owner policy; localized 401/403/404/422 replies |
| `deleteProject` | `DELETE /api/projects/:id` | `204` | Owner policy |
| `publishProject` | `POST /api/projects/:id/publish` | `200 Project` | Owner policy; delivers notifications once |
| `unpublishProject` | `POST /api/projects/:id/unpublish` | `200 Project` | Returns to draft |

`app.describeProblems` localizes the `message` of every Problem Details field error from the `validation` catalog (`Accept-Language`/locale cookie).

## Verification

- `zig build test-fullstack` covers first-load HTML with Vite tags, Inertia JSON visits, partial reloads, asset version conflicts, registration/verification/session rotation, French validation messages, CSRF rejection, CRUD persistence, owner versus non-owner policies, inbox and mail notification delivery, logout and unauthorized APIs.
- `python tests/fullstack.py -v` runs `npm ci`, strict `vue-tsc --noEmit`, Vitest + Vue Test Utils and the production Vite build, then drives headless Chromium through both languages, native auth forms, localized validation, generated-client create/edit/delete, publish, denied controls for another user, inbox delivery and sign-out, and runs the generated client in Node against the live server.
- `python tests/vue_spa.py -v` exercises the standalone SPA generated from the starter.

On 2026-12-16, on Windows with Zig 0.17.1, Node 24.21, npm 11.19 and headless Chromium, both suites passed; `zig build test` passed in debug and safe modes (155/155 steps), and the Linux x86_64 cross-compile check passed (99/99 steps). Native Linux browser runs, live PostgreSQL/MySQL and Firefox/WebKit remain pending.
