# Bazig Vue (Inertia)

A server-driven Vue 3 + strict TypeScript + Tailwind CSS application powered by `bazig_inertia` and `@inertiajs/vue3`.

```sh
npm ci
bazig dev
```

| Command | Effect |
| --- | --- |
| `npm ci` | Install pinned frontend dependencies from `package-lock.json` |
| `bazig dev` | Run Bazig and Vite together in backend-first HMR mode |
| `npm run typecheck` | Run strict Vue + TypeScript checking (`vue-tsc --noEmit`) |
| `npm test` | Run Vitest + Vue Test Utils suites |
| `bazig test` | Run Zig server Inertia, partial reload, flash and validation tests |
| `zig build types` | Regenerate `resources/js/generated/pages.ts` and `lang.ts` |
| `bazig lang:check --strict` | Verify all translation catalogs and placeholders |
| `bazig build --release` | Build Vite assets into `public/build`, compile Zig and stage `zig-out/public` |
