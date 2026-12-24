# API stability

Bazig is pre-1.0. Minor releases can change the public API under the policy below.

## What counts as public

- Everything reachable from the `bazig` root and the root files of the named `bazig_*` modules.
- CLI commands and flags, configuration keys and environment variables.
- Generated file layouts, and OpenAPI and TypeScript generation output.

Paths that are not re-exported, and declarations marked `// internal`, are not public.

## The snapshot

[api-surface.txt](../api-surface.txt) lists the public declarations, `Config` fields, environment variables and the `bazig --help` text. `python tests/api_surface.py` fails on any difference, so a change to the API is always a reviewed diff. After a deliberate change, run `python tests/api_surface.py --update`, read the diff and commit it with the change.

Signatures are compared by their first line, so some harmless edits to a declaration need an update too.

## Deprecation

Starting with 0.1.0, a public symbol is deprecated for one minor release before it is removed:

1. Add a `/// Deprecated since X.Y: use Z.` doc comment. Zig 0.17.1 emits no compile-time deprecation note, so the comment and the snapshot carry the warning.
2. List it in the upgrade notes for that release.
3. Record the removal in the [changelog](../CHANGELOG.md) when it happens.

A breaking change that cannot be deprecated first, such as a fix for a security finding, is called out in the upgrade notes of the release that makes it.

## Supported versions

Each Bazig minor supports exactly one Zig version, listed in [compatibility](compatibility.md) with the supported databases, Redis, Node, browsers and operating systems. A Zig upgrade is a decision for the next minor, never a patch release.

## Checking an upgrade

Run `zig build test` in your application before and after changing the pinned Bazig version. Follow the upgrade notes for the target release in the [changelog](../CHANGELOG.md).
