from pathlib import Path
import json
import os
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "zig-out/bin" / ("bazig.exe" if os.name == "nt" else "bazig")

BUILD = """\
const std = @import("std");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("bazig", .{});
    const lang = @import("bazig").lang(b, dep).compile(b.path("resources/lang"), "en");
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("app.zig"),
        .target = b.graph.host,
        .imports = &.{
            .{ .name = "lang", .module = lang },
            .{ .name = "bazig_i18n", .module = dep.module("bazig_i18n") },
        },
    }) });
    b.default_step.dependOn(&b.addRunArtifact(tests).step);
}
"""

APP = """\
const std = @import("std");
const i18n = @import("bazig_i18n");

test "translate" {
    const lang: i18n.Translator(@import("lang").catalog) = .{};
    var buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}", .{lang.t(lang.resolve("fr-CA"), CALL)});
    try std.testing.expectEqualStrings(EXPECTED, text);
}
"""


class LangBuild(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        subprocess.run(["zig", "build"], cwd=ROOT, check=True, capture_output=True, timeout=600)

    def setUp(self):
        cache = ROOT / ".zig-cache"
        cache.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=cache, prefix="lang tests ")
        self.addCleanup(temp.cleanup)
        self.app = Path(temp.name)
        (self.app / "build.zig.zon").write_text("""\
.{
    .name = .lang_consumer,
    .version = "0.0.0",
    .fingerprint = 0xa1c1c19e46bd2c38,
    .dependencies = .{ .bazig = .{ .path = "../.." } },
    .paths = .{""},
}
""", encoding="utf-8")
        (self.app / "build.zig").write_text(BUILD, encoding="utf-8")
        self.catalog("en", {"hello": "Hello, {name}!", "items": {"one": "{count} item", "other": "{count} items"}})
        self.catalog("fr", {"hello": "Bonjour, {name} !"})

    def catalog(self, tag, messages):
        path = self.app / "resources/lang" / tag / "app.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(messages, ensure_ascii=False), encoding="utf-8")

    def source(self, call, expected):
        (self.app / "app.zig").write_text(APP.replace("CALL", call).replace("EXPECTED", json.dumps(expected, ensure_ascii=False)), encoding="utf-8")

    def build(self, ok=True):
        result = subprocess.run(["zig", "build", "--summary", "all", "--color", "off"], cwd=self.app,
                                capture_output=True, text=True, errors="replace", timeout=300)
        log = result.stdout + result.stderr
        self.assertEqual(result.returncode == 0, ok, log)
        return log

    def check(self, *args, ok=True):
        result = subprocess.run([CLI, "lang:check", *args], cwd=self.app, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def test_catalog_edits_regenerate(self):
        self.source('"app.hello", .{ .name = "Ana" }', "Bonjour, Ana !")
        self.build()
        self.catalog("fr", {"hello": "Salut, {name} !"})
        self.source('"app.hello", .{ .name = "Ana" }', "Salut, Ana !")
        self.build()

    def test_compile_time_key_and_placeholder_checks(self):
        for call, reason in (('"app.hello", .{}', "translation app.hello requires placeholder {name}"),
                             ('"app.hello", .{ .name = "x", .nom = "y" }', "translation app.hello has no placeholder {nom}"),
                             ('"app.missing", .{}', "unknown translation key: app.missing")):
            with self.subTest(call=call):
                self.source(call, "")
                self.assertIn(reason, self.build(ok=False))

    def test_invalid_catalog_fails_the_build(self):
        self.catalog("fr", {"hello": "Bonjour, {nom} !"})
        self.source('"app.hello", .{ .name = "Ana" }', "")
        log = self.build(ok=False)
        self.assertIn("fr: error: app.hello: placeholder {nom} is not declared by the default locale en", log)
        self.assertIn("placeholder {nom}", self.check(ok=False))

    def test_lang_check_reports_missing_translations(self):
        out = self.check()
        self.assertIn("fr: warning: app.items: missing translation, falls back", out)
        self.assertIn("2 locales, 2 keys, 0 errors, 1 missing translations", out)
        self.check("--strict", ok=False)
        self.catalog("fr", {"hello": "Bonjour, {name} !", "items": {"one": "{count} article", "other": "{count} articles"}})
        self.check("--strict")
        self.check("--default=fr")
        self.assertIn("de: error: missing default locale directory", self.check("--default=de", ok=False))
        self.check("--bogus", ok=False)


if __name__ == "__main__":
    unittest.main()
