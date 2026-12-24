# Bazig Vue SPA

A standalone Vue 3 + strict TypeScript + Tailwind CSS single-page application backed by typed Bazig API contracts.

```sh
npm ci
bazig dev
```

| Command | Effect |
| --- | --- |
| `npm ci` | Install pinned frontend dependencies from `package-lock.json` |
| `bazig dev` | Run Bazig and Vite together with `/api` proxied same-origin |
| `npm run typecheck` | Run strict Vue + TypeScript checking (`vue-tsc --noEmit`) |
| `npm test` | Run Vitest + Vue Test Utils suites |
| `bazig test` | Run Zig backend contract and localization tests |
| `bazig client:generate` | Regenerate `resources/js/generated/api.ts` from `src/contracts.zig` |
| `bazig client:check` | Fail if `resources/js/generated/api.ts` is stale |
| `zig build lang-types` | Regenerate `resources/js/generated/lang.ts` from `resources/lang/` |
| `bazig lang:check --strict` | Verify all translation catalogs and placeholders |
| `bazig build --release` | Build Vite assets into `public/build`, compile Zig and stage `zig-out/public` |
