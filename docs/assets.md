# Native assets

`bazig_assets` fingerprints files, writes a manifest, resolves asset URLs and serves an explicit list of files. It needs no Node. Bundling, transpilation and minification belong to frontend tooling.

Import `dep.module("bazig_assets")` as `bazig_assets` on the application module. Keep sources under `resources/` and serve compiled files from `public/build/`.

## Build a manifest

```zig
const assets = @import("bazig_assets");

var manifest = try assets.build(gpa, io, resources, build_dir, &.{ "css/app.css", "js/app.js" }, 8 * 1024 * 1024);
defer manifest.deinit();
```

Each name is a portable relative path: letters, digits, `-`, `_` and `.`, separated by `/`. Names cannot start or end with a dot and cannot use Windows device names. `assets.valid` checks a name. Each file is installed as `name.<hash>.ext`, where the hash is the first 128 bits of its SHA-256 in hex. Unchanged content keeps its URL. Changed content gets a new one. Older files stay in place, so pages already loaded keep working.

The last argument limits the total bytes read. Every file is written atomically. `manifest.json` is replaced last. A failed build leaves the previous manifest and its files intact. Directories and names are borrowed for the call. The returned manifest owns its strings until `deinit`.

`manifest.json` is a sorted object from logical name to installed path. The same inputs always produce the same bytes. At startup, read it with `assets.read` and load it with `assets.Manifest.parse`. Parsing limits the file to 16 MiB, 4096 entries and 1024-byte paths. It rejects duplicates, path collisions, invalid names and malformed hashes.

For embedded deployments, call `assets.Manifest.init` with `@embedFile` contents, or embed a whole directory outside `src/` from `build.zig`:

```zig
const static = @import("bazig").assets(b, dep).folder("resources", .{
    .exclude = &.{ "views", "lang" },
    .unfingerprinted = &.{"robots.txt"},
});
app.addImport("static_assets", static);
```

Then pass `@import("static_assets").inputs` to `assets.Manifest.init` and `assets.Mount{ .source = .{ .embedded = @import("static_assets").inputs } }`. Adding or removing files in that folder invalidates Zig's build cache. Set `.fingerprint = false` on an input (or list its relative path in `.unfingerprinted`) to keep its name and revalidate it on every use.

## Resolve URLs

```zig
const resolver = assets.Resolver{ .manifest = &manifest };
var buf: [2600]u8 = undefined;
const href = try resolver.url(&buf, "css/app.css"); // /build/css/app.<hash>.css
try resolver.stylesheet(out, "css/app.css");
try resolver.script(out, "js/app.js"); // <script type="module" ...>
```

`prefix` defaults to `/build/`. Set `origin` to an `https://` host, such as `https://cdn.example.org`, to point every URL at a CDN without changing templates. An unknown name returns `error.MissingAsset`. An invalid prefix or origin fails on first use. `stylesheet` and `script` check the extension and escape the URL. To use a URL in a template, pass `href` in the model so the attribute context escapes it. The resolver borrows the manifest. It allocates nothing.

## Serve assets

```zig
const State = struct {
    public: assets.Mount,
    fn handle(ctx: *bazig.Context) !void {
        try (try ctx.service(State)).public.serve(ctx);
    }
};

var state = State{ .public = .{
    .resolver = resolver,
    .source = .{ .directory = .{ .dir = build_dir, .allocator = gpa } },
} };
try app.provide(&state);
try state.public.register(&app, State.handle);
```

`register` adds one `GET` route for each manifest entry and nothing else. `manifest.json`, source files and other paths stay unreachable. Every entry needs a known MIME type (`assets.mime`). Call it during startup and discard the application if it fails. With `.embedded = &inputs`, registration checks the bytes against any cached ETags and returns `error.AssetMismatch` on a mismatch. Keep the inputs and their bytes immutable until shutdown.

Each response sends the MIME type, an ETag, `X-Content-Type-Options: nosniff` and a cache policy. Fingerprinted files use `public, max-age=31536000, immutable`. Ordinary files use `no-cache`. Both policies can be changed on the mount. A matching `If-None-Match` returns 304 without a body. `HEAD` is supported.

Filesystem reads open each directory without following symlinks and accept only regular files up to `max_bytes` (8 MiB by default). Each read allocates one buffer from the mount's allocator, which must be thread-safe, and frees it before returning. A missing file returns 404. A fingerprinted file whose contents no longer match its hash fails with `error.AssetMismatch` and is never sent. Keep the directory, embedded inputs, manifest and configuration alive while the application serves requests.

`Response.sendAsset` is available for custom handlers. It accepts only `GET` and `HEAD` and validates the headers before sending anything.

## Vite integration

For applications with a Vite frontend (`vite` in `package.json`), `bazig_assets` parses Vite's production manifest and shares one entry helper across development and production:

```zig
var manifest = try assets.ViteManifest.load(gpa, io, build_dir, assets.ViteManifest.max_bytes);
defer manifest.deinit();

// Production ignores `BAZIG_VITE_URL` and requires a manifest.
// Development uses Vite when `APP_ENV=development` and `BAZIG_VITE_URL` is set.
const vite = try assets.Vite.init(config, &manifest, env.get("BAZIG_VITE_URL"));
try vite.tags(out, &.{"resources/js/app.ts"});
```

- `ViteManifest.load` reads `.vite/manifest.json` (Vite 5+) and falls back to `manifest.json` without following symlinks. `ViteManifest.parse` owns all strings in one caller-backed arena until `deinit`, validates every public output path (`file`, `css`, `assets`) with `assets.valid`, rejects duplicate keys and dangling `imports`, and tolerates cyclic ES module `imports`.
- `Vite.tags` emits `@vite/client` and dev entry tags in development, and deduplicated `<link rel="stylesheet">` (including transitive chunk CSS), `<link rel="modulepreload">` for imported chunks, and `<script type="module">` tags in production with zero heap allocation. Configure `base: command === "build" ? "/build/" : "/"` in `vite.config.ts` so dev entries resolve at `/` and production builds write `public/build/.vite/manifest.json`.
- `ViteMount` registers exact `GET` routes for every unique `file`, `css` and `assets` path in a `ViteManifest` (never `.vite/manifest.json`) and serves them from a filesystem directory or embedded slices with immutable caching, ETags, 304 and `nosniff`.

## Development reload and CLI commands

`assets.DevReload` provides native browser reload for `bazig serve` and Node-free applications:

```zig
const reload = assets.DevReload.fromEnv(config, &env);
_ = try reload.register(&app); // returns false and registers nothing when !config.development
try reload.script(out);        // writes nothing when disabled
```

In development (`APP_ENV=development` and `BAZIG_DEV_RELOAD=1`), `register` exposes `GET /__bazig/reload` (the per-build token from `BAZIG_DEV_TOKEN`, or a unique boot token) and `GET /__bazig/reload.js` (same-origin, CSP-friendly, `no-store`). In production, both endpoints stay unregistered and `script` emits nothing even if `BAZIG_DEV_RELOAD=1` is present in the environment.

- `bazig serve [--client]` watches `src/`, `database/`, `resources/`, `build.zig`, `build.zig.zon` and `.env` (except `src/generated/` and `resources/js/generated/`), rebuilds without Node, rotates `BAZIG_DEV_TOKEN`, keeps the last working server on compilation or configuration failure, and optionally reruns `zig build client` when backend sources change (`--client` or `BAZIG_DEV_CLIENT=1`).
- `bazig dev [--spa|--backend] [--client] [--vite-host=HOST] [--vite-port=PORT]` supervises Bazig and Vite together with prefixed logs, coordinated startup, pinned backend ports across rebuilds, and full process-tree shutdown. Backend-first mode (default when no root `index.html` exists) passes `BAZIG_VITE_URL` to Bazig; SPA mode (`--spa` or root `index.html`) passes `BAZIG_BACKEND_URL` to Vite for same-origin API proxying. Frontend edits under `resources/js/` and `resources/css/` go straight to Vite HMR without restarting Zig. Never installs npm packages automatically.
- `bazig build --release [--optimize=safe|fast|small] [--prefix=PATH] [--target=TRIPLE]` runs Vite build and validates the manifest when `package.json` mentions `vite`, or fingerprints static files under `resources/` (excluding `views/` and `lang/`) with `assets.build` in other projects, then compiles Zig (`ReleaseSafe` by default) and installs `public/` into `<prefix>/public/`.

Run `zig build test-assets` for the unit tests ([tests/assets.zig](../tests/assets.zig), [tests/assets_vite.zig](../tests/assets_vite.zig), [tests/assets_reload.zig](../tests/assets_reload.zig)) and `python tests/frontend_tooling.py -v` for end-to-end CLI and Vite checks.
