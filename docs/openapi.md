# OpenAPI

`bazig_openapi` exports an OpenAPI 3.1 document from [typed route contracts](contracts.md). It reads the same declarations the router decodes and builds schemas from the same model as [bazig_typescript](typescript.md). The output is deterministic: paths, component schemas, responses and security schemes are sorted, so declaration order and clean rebuilds do not change the bytes.

## Generate and check

List the contracts in a module that imports only `bazig`, `std` and files under its own directory:

```zig
// src/api.zig
const bazig = @import("bazig");
pub const show_post = bazig.Contract(.{ .id = "showPost" });
pub const create_post = bazig.Contract(.{ .id = "createPost" });

pub const openapi = .{
    .info = .{ .title = "Blog", .version = "1.0.0", .servers = &.{"https://api.example.com"} },
    .contracts = .{ show_post, create_post },
};
```

Add the steps in `build.zig`. Create the module without a target or a `bazig` import: the exporter compiles it for the host with a host build of `bazig`, so contract types match on every target.

```zig
const dep = b.dependency("bazig", .{ .target = target, .optimize = optimize });
bazig.openapi(b, dep).steps(b.createModule(.{ .root_source_file = b.path("src/api.zig") }), "openapi.json");
```

| Command | Step | Effect |
| --- | --- | --- |
| `bazig openapi:generate [--output=PATH]` | `zig build openapi [-Dopenapi-output=PATH]` | Replaces the file atomically |
| `bazig openapi:check [--output=PATH]` | `zig build openapi-check` | Fails when the file is missing or stale |
| `bazig openapi:diff [--against=PATH]` | `zig build openapi-diff` | Fails when the contracts break the file, see [Compare versions](#compare-versions) |

Paths are relative to the project. The check ignores carriage returns, so Git line-ending conversion does not make a document stale. Run it in CI after the contracts change. `bazig.openapi(b, dep).generate(module)` returns the document as a build output instead.

## Typed Fetch client

The client is generated in Zig from the same contracts and type model as the document, not from the exported JSON. It needs only the Fetch API, so it runs in browsers, Vue, Node 18+ and Deno.

```zig
const generator = bazig.openapi(b, dep);
const contracts = b.createModule(.{ .root_source_file = b.path("src/api.zig") });
generator.steps(contracts, "openapi.json");
generator.clientSteps(contracts, "resources/js/generated/api.ts");
```

| Command | Step | Effect |
| --- | --- | --- |
| `bazig client:generate [--output=PATH]` | `zig build client [-Dclient-output=PATH]` | Replaces the file atomically |
| `bazig client:check [--output=PATH]` | `zig build client-check` | Fails when the file is missing or stale |

Commit the file and run `client:check` in CI. `generator.client(module)` returns it as a build output. Use `bazig serve --client` to regenerate the client when backend sources change during development.

```ts
import { createClient, unwrap } from "./generated/api";

const api = createClient({
  baseUrl: "https://api.example.com", // empty: the page origin
  csrf: { token: () => document.querySelector<HTMLMetaElement>("meta[name=csrf-token]")?.content },
  onRequest: (request) => { request.headers.set("authorization", `Bearer ${token}`); },
});

const result = await api.showPost({ params: { id: 1 }, query: { verbose: true } }, { signal });
switch (result.kind) {
  case "success": render(result.data); break;                // declared status below 400
  case "error": if (result.status === 404) notFound(result.data.detail); break; // declared 400 or above
  case "unexpected": report(result.status, result.error); break;           // undeclared status or wrong media type
  case "transport": case "cancelled": retry(result.error); break;
}

const post = await unwrap(api.showPost({ params: { id: 1 } })); // throws ClientError unless successful
```

- Each contract is a method named by its operation id, sorted by id, with `<Id>Input` and `<Id>Result` types. An operation without inputs takes only the call options.
- Inputs are `params`, `query`, `headers`, `cookies` and `body`, each optional when none of its fields is required. Absent and null values are omitted, booleans are `true` or `false`, and path values are percent-encoded. Form and multipart bodies omit `false`, as a checkbox would. A multipart body is `{ fields, file?: { field, blob, filename? } }`. Cookie inputs are sent as a `Cookie` header with values as given, which browsers refuse to send; there the browser's own cookies apply.
- Results include the implicit 400, 404, 415 and 422 replies. Types reached from a response are written as std.json writes them; types used only by inputs make fields with defaults optional.
- Options: `baseUrl`, `fetch` (the transport), `headers` (a value or a function called per request), `credentials` (`same-origin` by default), `csrf` and `onRequest`, which may return a replacement `Request`. Calls take a `signal` and extra `headers`.
- `csrf.token` is sent with POST, PUT, PATCH and DELETE in `X-CSRF-Token` (or `csrf.header`), and as `_csrf` in form and multipart bodies, which the decoder ignores.
- Operations that declare a 3xx status do not follow redirects. Browsers hide the status of a manual redirect; when one 3xx status is declared, the result reports it.
- Anything thrown before a response, including a failing hook, is `transport`, or `cancelled` once the signal has aborted. Bodies are typed, not validated: JSON responses are checked only for a JSON media type.
- A declared type or operation id whose name collides with a client declaration, such as `Upload`, `Success` or another operation's `<Id>Input`, fails to compile.

## Compare versions

`bazig openapi:diff` compares the committed document, or `--against=PATH`, with the one the current contracts produce, without writing either. It lists each breaking change and fails if there is one:

```text
- GET /posts/{id}: query parameter `verbose` is now required
- GET /tags/{name}: removed 200 response field `name`
2 breaking changes against openapi.json
```

It reports removed operations; newly required parameters, bodies and request fields; changed JSON or media types; request fields that were removed, which the server would reject as unknown; requests that no longer accept null, an enum value or a union variant; responses that may now be null or return a new enum value or variant; and removed response fields. `$ref` targets are compared by content, so renaming a type is not a change. Changed bounds, formats, security, added statuses and removed responses are not reported. Run it before `openapi:generate` when a release must stay compatible.

## Serve the document and reference page

```zig
const openapi = @import("bazig_openapi");
const scalar = @import("bazig_scalar");

_ = try openapi.serve(&app, info, .{ show_post, create_post }, .{});
_ = try scalar.register(&app, .{ .title = "Blog API" });
```

Both register nothing and return false unless `APP_ENV=development` sets `Config.development`. Pass `.expose = .always` to publish them in production. `serve` answers `GET /openapi.json` by default and renders the document into request storage on each request. `register` answers `GET /docs` with a [Scalar API Reference](https://github.com/scalar/scalar) page and serves the pinned script beside it at `/docs/scalar-1.88.1.js` with immutable caching. Change `path`, `spec` and `title` in `scalar.Options`.

Add the module in `build.zig`. Only then is Scalar (MIT) fetched, from the npm tarball pinned in Bazig's `build.zig.zon`:

```zig
if (bazig.scalar(b, dep)) |module| exe.root_module.addImport("bazig_scalar", module);
exe.root_module.addImport("bazig_openapi", dep.module("bazig_openapi"));
```

The page works offline. Its Content-Security-Policy keeps scripts, styles, fonts, images and requests on the same origin, and Scalar's telemetry, AI agent, MCP and developer tools are switched off. As a result, the "Test" client can only call an API on the same origin. The script adds about 4.9 MB to the executable.

## Mapping

| Contract | OpenAPI |
| --- | --- |
| `id`, `summary`, `description`, `tags`, `deprecated` | Operation fields. `:name` captures become `{name}` |
| `params`, `query`, `headers`, `cookies` | Parameters. Required unless optional or defaulted. Optional parameters never admit `null`, because they are sent by omission |
| `.json`, `.form`, `.multipart` body | Required request body as `application/json`, `application/x-www-form-urlencoded` or `multipart/form-data`. A multipart body also accepts at most one file part, under any field name |
| `void`, `Binary("text/csv")`, `ProblemDetails`, other payloads | No content, the media type without a schema, `application/problem+json`, `application/json` |
| `security` | Each entry is an alternative requirement. `session` and `api_key` are `apiKey`, `bearer` is `http` bearer, and `custom` is `http` with the scheme `custom` and its description |

Schemas follow what std.json writes. Structs, enums and tagged unions become named components, as in TypeScript; anonymous and generic types are rejected. Integers are `integer`, with `int32` or `int64` for `i32` and `i64`. Floats are `number`, with `float` or `double`. `?T` is `["T", "null"]` for scalars and `anyOf` otherwise. Tuples use `prefixItems`. A void union variant is an empty object.

A field is required unless it has a default value, or when its rule sets `required`. Response objects use the same list, although std.json always writes every field. Field defaults other than `null` are emitted. Validation `min` and `max` become `minimum` and `maximum` on numbers. On strings they count UTF-8 bytes, so they become `x-bazig-min-bytes` and `x-bazig-max-bytes`, never `minLength` or `maxLength`. `custom` validators are not described. Annotations add `description`, `format` (which replaces the derived one), `examples` and `deprecated`. `override` replaces the derived schema. `example` and `override` must be JSON; otherwise export fails with `error.InvalidJson` and logs the text.

Each operation gains the replies its inputs can produce unless it declares that status itself: 400 for a query or JSON or form body, 404 for path parameters, 415 for a body and 422 for any field. They reference the built-in `ProblemDetails` and `FieldError` schemas, or `ValidationProblem` (`{field, code}`) and `ErrorCode` (`{code}`) with `.problems = .legacy`. A declared type with one of these names fails to compile.

These also fail to compile: duplicate operation ids, two contracts with the same method and path, `CONNECT`, and a security scheme name used with two different definitions.

## Limits

- Unknown JSON body fields are rejected at runtime but schemas do not set `additionalProperties: false`, so response objects can grow compatibly.
- Integer ranges implied by the type, such as `u8`, are not emitted. Values beyond 2^53 lose precision in JavaScript clients.
- Floats that are NaN or infinite serialize as strings, which the schemas do not model.
- Response headers, cookies set by handlers, redirects and streamed bodies are not described.

## Tests

`zig build test-openapi` compares a [snapshot](../tests/openapi/blog.json) and checks order independence, invalid annotations, allocation failures, exposure rules and the Scalar page. `python tests/openapi_build.py -v` generates, checks and rejects contract sets in a consumer project. The same suite compares a [client snapshot](../tests/openapi/blog.client.ts) and reports breaking changes against [later contracts](../tests/openapi/v2.zig). `python tests/client_build.py -v` type-checks the client with `tsc --strict`, runs it in Node against a real server and checks `client:check` and `openapi:diff` in a consumer project.
