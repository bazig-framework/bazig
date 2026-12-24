from pathlib import Path
import json
import os
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
TSC = Path(os.environ.get("BAZIG_TSC", ROOT / ".zig-cache/typescript/node_modules/typescript/bin/tsc"))

BUILD = """\
const std = @import("std");
const bazig = @import("bazig");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("bazig", .{});
    const types = bazig.typescript(b, dep).generate(b.createModule(.{ .root_source_file = b.path("types.zig") }));
    b.getInstallStep().dependOn(&b.addInstallFile(types, "ts/types.ts").step);
    const lang = bazig.lang(b, dep).typescript(b.path("resources/lang"), "en", &.{CLIENT});
    b.getInstallStep().dependOn(&b.addInstallFile(lang, "ts/lang.ts").step);
}
"""

TYPES = """\
const models = @import("models.zig");
pub const Role = enum { admin, member };
pub const Event = union(enum) { closed, renamed: []const u8, moved: models.Address };
pub const User = struct { id: i64, name: []const u8, role: Role, address: ?models.Address, tags: []const models.Tag };
pub const Props = struct { user: User, events: []const Event, flash: ?[]const u8, pair: struct { u32, bool } };
pub const typescript = .{Props};
"""

MODELS = """\
pub const Address = struct { street: []const u8, city: ?[]const u8 = null };
pub const Tag = struct { label: []const u8, children: []const Tag };
"""

CHECK = """\
import type { Props } from "./zig-out/ts/types";
import type { Locale, TranslationKey, Translations } from "./zig-out/ts/lang";

export const props: Props = {
  user: { id: 1, name: "Ada", role: "admin", address: { street: "1 Main", city: null }, tags: [{ label: "a", children: [{ label: "b", children: [] }] }] },
  events: [{ closed: {} }, { renamed: "x" }, { moved: { street: "s", city: "Paris" } }],
  flash: null,
  pair: [1, true],
};
export const key: TranslationKey = "app.hello";
export const params: Translations["app.hello"] = { name: "Ada" };
export const empty: Translations["app.plain"] = {};
export const locale: Locale = "fr";
"""


class TypeScriptBuild(unittest.TestCase):
    def setUp(self):
        cache = ROOT / ".zig-cache"
        cache.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=cache, prefix="typescript tests ")
        self.addCleanup(temp.cleanup)
        self.app = Path(temp.name)
        (self.app / "build.zig.zon").write_text("""\
.{
    .name = .typescript_consumer,
    .version = "0.0.0",
    .fingerprint = 0x6cb5e3752c3fb7ad,
    .dependencies = .{ .bazig = .{ .path = "../.." } },
    .paths = .{""},
}
""", encoding="utf-8")
        self.client('"app"')
        self.write("types.zig", TYPES)
        self.write("models.zig", MODELS)
        self.write("resources/lang/en/app.json", json.dumps({"hello": "Hi {name}", "plain": "x"}))
        self.write("resources/lang/en/admin.json", json.dumps({"secret": "Internal audit {code}"}))
        self.write("resources/lang/fr/app.json", json.dumps({"hello": "Salut {name}", "plain": "y"}))

    def write(self, name, text):
        path = self.app / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def client(self, domains):
        self.write("build.zig", BUILD.replace("CLIENT", domains))

    def build(self, ok=True):
        result = subprocess.run(["zig", "build", "--color", "off", "--cache-dir", ".zig-cache"], cwd=self.app,
                                capture_output=True, text=True, errors="replace", timeout=600)
        log = result.stdout + result.stderr
        self.assertEqual(result.returncode == 0, ok, log)
        return log

    def outputs(self):
        return {name: (self.app / "zig-out/ts" / name).read_bytes() for name in ("types.ts", "lang.ts")}

    def tsc(self, source):
        if not TSC.exists():
            self.skipTest(f"TypeScript not installed at {TSC}; see the module docstring")
        self.write("check.ts", source)
        return subprocess.run(["node", str(TSC), "--strict", "--noEmit", "--target", "es2022", "--module", "esnext",
                               "--moduleResolution", "bundler", "check.ts"],
                              cwd=self.app, capture_output=True, text=True, errors="replace", timeout=300)

    def test_generated_files_type_check_and_reject_wrong_values(self):
        self.build()
        result = self.tsc(CHECK)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for bad in ('export const r: Props["user"]["role"] = "owner";',
                    'export const k: TranslationKey = "admin.secret";',
                    'export const p: Props["flash"] = undefined;',
                    'export const n: Translations["app.hello"] = {};'):
            result = self.tsc(CHECK + bad + "\n")
            self.assertNotEqual(result.returncode, 0, bad)

    def test_repeated_generation_is_byte_identical_and_keeps_private_catalogs_out(self):
        self.build()
        first = self.outputs()
        shutil.rmtree(self.app / ".zig-cache")
        shutil.rmtree(self.app / "zig-out")
        self.build()
        self.assertEqual(first, self.outputs())
        for text in first.values():
            self.assertNotIn(b"admin.secret", text)
            self.assertNotIn(b"Internal audit", text)
            self.assertNotIn(b"Salut", text)

    def test_unknown_client_domain_fails(self):
        self.client('"app", "missing"')
        self.assertIn("client domain has no keys", self.build(ok=False))

    def test_unsupported_and_colliding_declarations_fail_with_their_names(self):
        cases = {
            "pub const P = struct { inner: struct { x: u8 } };": "has no stable name",
            "fn G(comptime T: type) type { return struct { t: T }; }\npub const P = struct { g: G(u8) };": "has no stable name",
            "const a = struct { pub const User = struct { x: u8 }; };\nconst b = struct { pub const User = struct { y: u8 }; };\n"
            "pub const P = struct { a: a.User, b: b.User };": "both map to `User`",
            "const U = union { a: u8, b: bool };\npub const P = struct { u: U };": "untagged union",
            "const E = enum(u8) { a, _ };\npub const P = struct { e: E };": "non-exhaustive enum",
            "const object = struct { x: u8 };\npub const P = struct { o: object };": "reserved TypeScript name `object`",
            "const C = struct { pub fn jsonStringify(_: C, _: anytype) !void {} };\npub const P = struct { c: C };": "custom jsonStringify",
            "pub const P = struct { e: anyerror!u8 };": "has no JSON representation",
        }
        for body, message in cases.items():
            with self.subTest(message=message):
                self.write("types.zig", body + "\npub const typescript = .{P};\n")
                self.assertIn(message, self.build(ok=False))
        self.write("types.zig", "pub const typescript = .{u8};\n")
        self.assertIn("must be a struct, enum or union", self.build(ok=False))


if __name__ == "__main__":
    unittest.main()
