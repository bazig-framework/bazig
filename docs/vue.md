# Vue integration

Bazig scaffolds Vue 3 + strict TypeScript + Tailwind CSS applications in two architectures sharing the same UI presets, lazy client catalogs and Vite/Tailwind tooling:

1. **Server-driven Vue via Inertia (default)**: `bazig new NAME --vue [--ui=default|none]` connects Zig routes directly to `@inertiajs/vue3` through [bazig_inertia](inertia.md) with generated page-property types (`resources/js/generated/pages.ts`) and backend-first Vite HMR.
2. **Standalone Vue SPA**: `bazig new NAME --vue --spa [--ui=default|none]` pairs Vue Router and a generated typed Fetch client (`resources/js/generated/api.ts`) with SPA-proxy Vite development.

## Add Identity

```sh
bazig new dashboard --vue --auth
cd dashboard
bazig migrate
npm ci
bazig dev
```

Add `--spa` for Vue Router, `--ui=none` for minimal styling, `--db=sqlite|postgres|mysql` for the database (PostgreSQL and MySQL read `DB_URL` from `.env`) or `--registration=closed` for closed registration. With the default open registration, open **Settings** to register, enter the verification code from the development log and sign in. You can request a recovery code, reset a passphrase or sign out. With closed registration, Settings hides the register form and the API exposes no register route; create a verified account with `bazig admin:create NAME` (passphrase on standard input), which also grants the `admin` role and permission when `AUTH_RBAC=true`. The starter's sample tasks remain a shared, in-memory demonstration. Tests use `BAZIG_TEST_POSTGRES_URL` or `BAZIG_TEST_MYSQL_URL` for live databases and skip when unset.

The shared `Account.vue` fetches `GET /api/account/session` on mount and after changes. The response contains a CSRF token, nullable user ID, verification state and up to 20 recent token IDs. The browser keeps the HttpOnly session cookie. Account forms post URL-encoded bodies with `X-CSRF-Token` and `Accept-Language`. A stale session triggers a refresh without replaying the action. The [generated Fetch client](openapi.md#typed-fetch-client) uses the same default header through `csrf.token`. Read the current token in that callback so rotation takes effect immediately.

Verified users can issue a 30-day `profile:read` token, copy its value once and revoke one or all tokens. External consumers send a bearer token to `GET /api/me`. The example `GET /api/export` requires a separate `profile:export` scope. The browser uses the session for account actions.

Set `SESSION_SECURE_COOKIE=true` under HTTPS and configure [SMTP and protected queued delivery](notifications.md) in production. The selected locale travels with queued verification and reset messages. Edit the private mail text in `resources/lang/{en,fr}/auth.json` and browser labels in `common.json`. Deploy updated workers before enabling producers that include locales.

## Scaffold a Vue project

```sh
bazig new myapp --vue                    # server-driven Inertia, editable UI kit (--ui=default)
bazig new myapp --vue --ui=none          # server-driven Inertia, minimal accessible Tailwind markup
bazig new myapp --vue --spa              # standalone SPA with Vue Router + generated Fetch client
bazig new myapp --vue --spa --ui=none    # standalone SPA, minimal accessible Tailwind markup
cd myapp
npm ci
bazig dev
```

Frontend dependencies are pinned in `package.json` with a committed `package-lock.json`. Bazig never runs `npm install` automatically; install explicitly with `npm ci`. Ordinary Zig builds and Node-free starters stay independent of Node.

## Project layout

```text
src/
  contracts.zig            # Typed route contracts (shared by HTTP, OpenAPI and Fetch client)
  app.zig                  # Bounded in-memory store, localized Problem Details hook, SPA asset mount
  main.zig                 # Server entry point and Zig HTTP tests
resources/
  css/app.css              # Tailwind CSS v4 entry (@import "tailwindcss";)
  lang/{en,fr}/
    common.json            # Client-exposed UI catalog
    validation.json        # Server-only validation messages and field labels
    server.json            # Server-only private messages (never bundled to the browser)
  js/
    app.ts                 # Entry point providing i18n, Fetch client and Vue Router
    App.vue                # Root shell wrapping RouterView in AppLayout
    components/            # Editable UI components (UiButton, UiCard, UiInput, UiAlert, UiBadge)
    composables/           # Shared typed behavior (useApi, useI18n, useForm, useTasks)
    generated/
      api.ts               # Generated typed Fetch client (`bazig client:generate` / `client:check`)
      lang.ts              # Generated client-only translation key types (`zig build lang-types`)
    layouts/AppLayout.vue  # Direction-aware shell with skip link, navigation and locale selector
    pages/                 # Feature pages (HomePage, TasksPage, SettingsPage, NotFoundPage)
    router/index.ts        # Vue Router factory (`createAppRouter`)
    types/i18n.ts          # Catalog and direction types
    __tests__/app.spec.ts  # Vitest + Vue Test Utils suite
```

## Shared composables and UI presets

Both `--ui=default` and `--ui=none` share identical composables, pages, router configuration and generated TypeScript files:

- `useApi()` injects the generated Fetch client configured with an `Accept-Language` header bound to the active locale.
- `useI18n()` provides compile-time checked `t(key, params?)`, lazy locale loading via `import.meta.glob("../../lang/*/common.json")` (matching only the exposed `common.json` domain), plural selection and BCP 47 direction metadata (`directionForLocale`). Switching locales updates `document.documentElement.lang`, `document.documentElement.dir` and the `locale` cookie.
- `useForm()` wraps generated client calls and maps RFC 9457 `ProblemDetails.errors` (`FieldError[]`) directly to field-level errors and accessible `aria-invalid` / `aria-describedby` bindings.
- `useTasks()` manages task loading, creation, toggling and deletion with `AbortController` cleanup on unmount.

Only `resources/css/app.css`, `resources/js/layouts/AppLayout.vue` and `resources/js/components/Ui*.vue` differ between presets. `--ui=default` ships an editable first-party visual system with WCAG 2.2 AA contrast and logical spacing utilities (`ms-`, `me-`, `ps-`, `pe-`, `text-start`). `--ui=none` ships the same semantic markup, keyboard access and ARIA hooks with minimal Tailwind utilities and no visual design system.

## Lazy client catalogs and directionality

The starter compiles all catalogs under `resources/lang/` for the Zig backend (`bazig.lang(b, dep).compile(...)`) and exports client key types only for the `"common"` domain (`bazig.lang(b, dep).typescript(..., &.{"common"})`). Server-only domains such as `validation.json` and `server.json` never appear in `resources/js/generated/lang.ts` or in built JavaScript assets.

The default English catalog (`en/common.json`) is bundled as the fallback catalog. Additional languages (such as `fr/common.json` or an added RTL catalog like `ar/common.json`) are code-split into separate chunks by Vite and loaded on demand when selected. Dropping a new `<tag>/common.json` file under `resources/lang/` automatically exposes it in the locale switcher and applies `dir="rtl"` for RTL languages and scripts matching `bazig_i18n`.

## Development, verification and release

- **Development (`bazig dev`)**:
  - Server-driven (`--vue`): no root `index.html` exists, so `bazig dev` runs in backend-first mode (`BAZIG_VITE_URL`), opening the app through Bazig while loading `@vite/client` and HMR from Vite.
  - Standalone SPA (`--vue --spa`): detects root `index.html`, runs in SPA proxy mode (`BAZIG_BACKEND_URL`) and proxies `/api` requests same-origin. Pass `--client` to regenerate `resources/js/generated/api.ts` on backend changes.
- **Type checks and tests**:
  - `npm run typecheck` runs strict `vue-tsc --noEmit` (`strict`, `noUncheckedIndexedAccess`, `exactOptionalPropertyTypes`).
  - `npm test` runs Vitest + Vue Test Utils covering components, composables, lazy catalogs, RTL direction and form errors.
  - `bazig test` runs Zig backend tests (`bazig_inertia` or typed route contracts + localized validation + production asset mounts).
  - `zig build types` (Inertia) regenerates `resources/js/generated/pages.ts` and `lang.ts`; `bazig client:check` (SPA) and `bazig lang:check --strict` verify freshness and catalog completeness in CI.
- **Production (`bazig build --release`)**: runs `vite build` into `public/build/` with `.vite/manifest.json`, compiles the Zig binary in `ReleaseSafe` mode and stages `zig-out/public/`. At runtime the Zig binary loads `public/build/.vite/manifest.json`, mounts immutable `/build/*` chunks via `bazig_assets.ViteMount` (including lazy locale chunks) and serves either the Inertia HTML shell (`Vite.tags` + `inertia.writeRootElement`) or `public/build/index.html` with `no-store`, `nosniff` and frame protection. The standalone SPA serves that file for every page path without a Zig route, so Vue Router alone decides which pages exist.
