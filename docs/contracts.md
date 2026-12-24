# Typed route contracts

A contract declares an operation's inputs and responses next to its handler. Registration decodes and validates every declared input before the handler runs. The compiler checks each returned status and payload. [OpenAPI export](openapi.md) and the [typed Fetch client](openapi.md#typed-fetch-client) read the same declaration. Untyped routes keep working alongside contracts.

```zig
const NewPost = struct {
    title: []const u8,
    body: []const u8 = "",

    pub const rules = .{ .title = .{ .required = true, .max = 80 } };
    pub const schema = .{ .title = .{ .description = "Shown in lists", .example = "\"Hello\"" } };
};

pub const create_post = bazig.Contract(.{
    .id = "createPost",
    .method = .POST,
    .path = "/blogs/:blog/posts",
    .summary = "Create a post",
    .tags = &.{"posts"},
    .security = &.{.{ .name = "session", .scheme = .{ .session = "sid" } }},
    .params = struct { blog: u32 },
    .query = struct { draft: bool = false },
    .headers = struct { @"x-trace": ?[]const u8 = null },
    .body = .{ .json = NewPost },
    .responses = union(enum) { created: Post, not_found: bazig.contract.ProblemDetails },
});

fn createPost(ctx: *bazig.Context, in: create_post.Input) !create_post.Response {
    const post = try store(ctx, in.params.blog, in.body) orelse return .{ .not_found = .{ .detail = "No such blog" } };
    return .{ .created = post };
}
```

Register it before `finalize`:

```zig
try app.operation(create_post, createPost);
```

## Declaring inputs

- `id` is a stable operation identifier. It becomes the route name, so `app.url(&w, "createPost", params)` builds the path and duplicate ids return `DuplicateName`.
- The `:name` captures in `path` must match the fields of `params` exactly. Path parameters are percent-decoded and cannot be optional.
- `params`, `query`, `headers` and `cookies` are flat structs of `[]const u8`, integers, floats, `bool` (`true` or `false`) and enums (by tag name), each optionally wrapped in `?T`. A missing or blank value takes the field's default, then `null` for optionals. Otherwise it is `required`. Header names match case-insensitively, so use `@"x-api-key"`. A query string is parsed only when `query` declares fields, with the `ctx.queryParams` rules. Unknown query keys are ignored.
- `body` is `.none`, `.{ .json = T }`, `.{ .form = T }` or `.{ .multipart = T }`. JSON follows `ctx.validateJson`. Forms and multipart text fields follow `Form.decode`, so `bool` means a present checkbox. Register multipart contracts with `app.uploadOperation(C, limits, handler)`. The input is then `bazig.contract.Multipart(T)`, with `fields` and the streamed `file`. GET and HEAD operations cannot declare a body.
- `rules` apply to every source. String `min` and `max` count UTF-8 **bytes**, not characters, so `"éééé"` is 8 bytes. Generated documentation must not present these limits as character counts.

Decoded strings live in request storage or borrow the request. They are valid until the request ends.

## Declaring responses

`responses` is a `union(enum)` whose tags are `std.http.Status` names from 200 to 599. Returning an undeclared status or a payload of the wrong type fails to compile. Each payload is sent according to its type:

| Payload | Reply |
| --- | --- |
| `void` | Empty body |
| `bazig.contract.Binary("text/csv")` | `.{ .bytes = ... }` with the declared media type |
| `bazig.contract.ProblemDetails` | `application/problem+json`. The status comes from the tag, and an empty `title` uses its reason phrase |
| anything else | JSON, as `ctx.json` writes it |

Handlers may still call `ctx.setCookie` before returning. Payload slices are serialized after the handler returns, so keep them in request storage, not the handler's stack.

`check` applies `rules` to response payloads. `.debug` is the default and checks Debug builds, which covers development and tests. `.always` and `.never` override it. A violation returns `error.ContractViolation`, which becomes a 500 before anything is sent.

## Errors

By default, input failures use [RFC 9457](https://www.rfc-editor.org/rfc/rfc9457) Problem Details. Only the first problem is reported:

| Failure | Status | Body |
| --- | --- | --- |
| Path parameter does not decode or validate | 404 | `errors` with `"in":"path"` |
| Query, header, cookie or body field | 422 | `errors` with `in`, `field`, `code` and declared `params` |
| Malformed query, JSON or form | 400 | `code`: `invalid_query`, `invalid_json` or `invalid_form` |
| Wrong media type | 415 | `code`: `expected_json`, `expected_form` or `expected_multipart` |

```json
{"type":"about:blank","title":"Unprocessable Entity","status":422,"errors":[{"in":"body","field":"title","code":"max","params":{"max":80}}]}
```

Set `.problems = .legacy` to keep the replies `ctx.validateJson` sends: `{"field","code"}` with 422 (404 for paths), and `{"code"}` with 400 or 415. Custom error bodies are ordinary declared responses.

To localize, register a hook before `finalize`. It receives each field error with its limits. Return a message that lives until the request ends, or null to omit it:

```zig
fn describe(ctx: *bazig.Context, e: bazig.contract.FieldError) !?[]const u8 {
    const app = try ctx.service(App);
    const l = app.lang.select(ctx, .{});
    return try std.fmt.allocPrint(ctx.allocator(), "{f}", .{app.lang.describe(l, e.field, e.code, e.limits)});
}
```

```zig
try app.describeProblems(describe);
```

## Documentation metadata

`summary`, `description`, `tags`, `deprecated` and `security` describe the operation and are not enforced. Security schemes are `session` (cookie name), `bearer` (format hint), `api_key` (`in` and `name`) and `custom` (description). Enforce authentication explicitly in middleware or the handler. A scheme `name` must describe the same scheme in every contract that uses it.

Annotate fields with `pub const schema = .{ .field = .{ ... } }` beside `rules`. Each annotation may set `description`, `format`, `example` (JSON text), `deprecated` and `override` (JSON Schema text that replaces the derived schema). Unknown fields or keys fail to compile. Constraints are never inferred from `custom` validators.

## Tests

Run `zig build test-contract` for the [runtime tests](../tests/contract.zig). Run `python tests/contract_build.py -v` to check the compile-time rejections in a consumer project.
