# TypeScript generation

`bazig_typescript` turns Zig declarations into TypeScript types that match what `std.json.Stringify` writes with default options. It depends only on the standard library. Page props, the OpenAPI export and client catalogs share it, and it has no HTTP or Vue code of its own.

## Mapping

| Zig | TypeScript |
| --- | --- |
| `bool` | `boolean` |
| integers and floats | `number` |
| `[]const u8`, `[]u8`, `[N]u8`, sentinel variants | `string` |
| other slices and arrays | `T[]` |
| tuples | `[A, B]` |
| `*const T` | `T` |
| `?T` | `T \| null` |
| struct | `export interface Name { ... }` |
| enum | `export type Name = "a" \| "b"` |
| `union(enum)` | `{ tag: T }`, with `Record<string, never>` for a void payload, which std.json writes as `{"tag":{}}` |

- JavaScript numbers are exact only up to 2^53. Larger `i64` or `u64` values lose precision in the browser.
- std.json writes every field, including `null` values. Output types keep every field required. In `.input` mode a field with a default value becomes `name?: T`, because the parser accepts it missing.
- Field names that are not identifiers, such as `@"display-name"`, are quoted.
- Each struct, enum and union is emitted once, under the text after the last `.` of its `@typeName`. Definitions follow the order of the roots, each followed depth first by the types it reaches. The same input always produces the same bytes.

These fail at compile time, with the type name:

- anonymous types (`inner: struct { ... }`) and generic instances (`Page(User)`). Declare a named type instead.
- two types with the same short name, and names reserved by TypeScript such as `object` or `string`.
- untagged unions, non-exhaustive enums, types with a custom `jsonStringify`, and types with no JSON form such as error unions or many-item pointers.
- roots that are not a struct, enum or union.

## Library

```zig
const ts = @import("bazig_typescript");

try ts.write(writer, .{ Props, Settings }, .{}); // .{ .mode = .input } for request bodies
const model = comptime ts.model(.{Props}); // the normalized model other emitters read
```

`write` returns only writer errors. `model` runs at comptime. `reach` lists the named types any types reach, and `kindOf` maps one type, so [OpenAPI](openapi.md) shares the model. Its slices are static and stay valid for the life of the program.

## Build

List the root types in a module:

```zig
// resources/types.zig
pub const typescript = .{ Props, Settings };
```

Generate the file in `build.zig` and copy it wherever the frontend expects it:

```zig
const bazig = @import("bazig");
const types = bazig.typescript(b, dep).generate(b.createModule(.{ .root_source_file = b.path("resources/types.zig") }));
b.getInstallStep().dependOn(&b.addInstallFile(types, "ts/types.ts").step);
```

Create the types module without a target, because the generator runs on the host. Modules it imports must build for the host too.

## Translation keys

Only domains named in `build.zig` reach the frontend. The other catalogs stay on the server:

```zig
const keys = bazig.lang(b, dep).typescript(b.path("resources/lang"), "en", &.{ "common", "validation" });
```

The file declares `Locale`, `Translations`, which maps each key to its placeholders, and `TranslationKey`. A domain with no keys in the default locale fails the build. See [localization](i18n.md).

## Verification

`zig build test-typescript` checks the exact output. `python tests/typescript_build.py` builds a consumer project, type-checks the output with `tsc --strict`, rebuilds from a clean cache to compare bytes, and checks each compile-time rejection. Install the pinned compiler first with `npm install --prefix .zig-cache/typescript typescript@7.0.2`, or point `BAZIG_TSC` at another `bin/tsc`.
