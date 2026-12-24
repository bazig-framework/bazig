from pathlib import Path
import json
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]

BUILD = """\
const std = @import("std");
const bazig = @import("bazig");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("bazig", .{});
    bazig.openapi(b, dep).steps(b.createModule(.{ .root_source_file = b.path("src/api.zig") }), "openapi.json");
}
"""

API = """\
const bazig = @import("bazig");
const Post = struct { id: u32, title: []const u8 };
pub const show_post = bazig.Contract(.{
    .id = "showPost",
    .method = .GET,
    .path = "/posts/:id",
    .security = &.{.{ .name = "session", .scheme = .{ .session = "sid" } }},
    .params = struct { id: u32 },
    .responses = union(enum) { ok: Post },
});
EXTRA
pub const openapi = .{ .info = .{ .title = "Consumer", .version = "1.0.0" }, .contracts = .{ show_post CONTRACTS } };
"""


class OpenApiBuild(unittest.TestCase):
    def setUp(self):
        cache = ROOT / ".zig-cache"
        cache.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=cache, prefix="openapi tests ")
        self.addCleanup(temp.cleanup)
        self.app = Path(temp.name)
        (self.app / "build.zig.zon").write_text("""\
.{
    .name = .openapi_consumer,
    .version = "0.0.0",
    .fingerprint = 0x799277294e550449,
    .dependencies = .{ .bazig = .{ .path = "../.." } },
    .paths = .{""},
}
""", encoding="utf-8")
        self.write("build.zig", BUILD)
        self.api()

    def write(self, name, text):
        path = self.app / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def api(self, extra="", contracts=""):
        self.write("src/api.zig", API.replace("EXTRA", extra).replace("CONTRACTS", contracts))

    def build(self, *args, ok=True):
        result = subprocess.run(["zig", "build", "--color", "off", "--cache-dir", ".zig-cache", *args], cwd=self.app,
                                capture_output=True, text=True, errors="replace", timeout=600)
        log = result.stdout + result.stderr
        self.assertEqual(result.returncode == 0, ok, log)
        return log

    def test_generate_then_detect_stale_missing_and_converted_documents(self):
        self.assertIn("is missing", self.build("openapi-check", ok=False))
        self.build("openapi")
        doc = self.app / "openapi.json"
        first = doc.read_bytes()
        spec = json.loads(first)
        self.assertEqual(spec["openapi"], "3.1.1")
        self.assertEqual(spec["paths"]["/posts/{id}"]["get"]["operationId"], "showPost")
        self.assertEqual(spec["components"]["securitySchemes"]["session"], {"type": "apiKey", "in": "cookie", "name": "sid"})
        self.assertIn("is up to date", self.build("openapi-check"))

        doc.write_bytes(first.replace(b"\n", b"\r\n"))
        self.assertIn("is up to date", self.build("openapi-check"))

        self.api(extra="pub const list = bazig.Contract(.{ .id = \"listPosts\", .method = .GET, .path = \"/posts\", "
                       ".responses = union(enum) { ok: []const Post } });", contracts=", list")
        self.assertIn("is stale", self.build("openapi-check", ok=False))
        self.build("openapi")
        self.build("openapi-check")
        self.assertIn("/posts", json.loads(doc.read_bytes())["paths"])

        generated = doc.read_bytes()
        shutil.rmtree(self.app / ".zig-cache")
        self.build("openapi")
        self.assertEqual(generated, doc.read_bytes())

    def test_output_option_writes_elsewhere(self):
        self.build("openapi", "-Dopenapi-output=docs/api/openapi.json")
        self.assertTrue((self.app / "docs/api/openapi.json").is_file())
        self.assertFalse((self.app / "openapi.json").exists())
        self.build("openapi-check", "-Dopenapi-output=docs/api/openapi.json")

    def test_invalid_contract_sets_fail_with_their_names(self):
        twin = ("pub const twin = bazig.Contract(.{ .id = \"ID\", .method = .GET, .path = \"PATH\", "
                ".params = struct { id: u32 }, .responses = union(enum) { ok: Post }, SECURITY });")
        cases = {
            "duplicate operation id `showPost`": (twin.replace("ID", "showPost").replace("PATH", "/other/:id"), ", twin"),
            "showPost both describe GET /posts/{id}": (twin.replace("ID", "again").replace("PATH", "/posts/:id"), ", twin"),
            "security scheme `session` is declared with two different definitions": (
                twin.replace("ID", "other").replace("PATH", "/other/:id").replace(
                    "SECURITY", ".security = &.{.{ .name = \"session\", .scheme = .{ .bearer = \"\" } }}"), ", twin"),
            "has no stable name": ("pub const anon = bazig.Contract(.{ .id = \"anon\", .method = .POST, .path = \"/anon\", "
                                   ".body = .{ .json = struct { x: u8 } }, .responses = union(enum) { no_content: void } });", ", anon"),
            "OpenAPI cannot describe CONNECT": ("pub const tunnel = bazig.Contract(.{ .id = \"tunnel\", .method = .CONNECT, "
                                                ".path = \"/t\", .responses = union(enum) { ok: Post } });", ", tunnel"),
            "collides with the built-in schema `ProblemDetails`": (
                "const ProblemDetails = struct { x: u8 };\npub const clash = bazig.Contract(.{ .id = \"clash\", "
                ".method = .GET, .path = \"/clash\", .responses = union(enum) { ok: ProblemDetails, "
                "not_found: bazig.contract.ProblemDetails } });", ", clash"),
        }
        for message, (extra, contracts) in cases.items():
            with self.subTest(message=message):
                self.api(extra=extra.replace(", SECURITY", ""), contracts=contracts)
                self.assertIn(message, self.build("openapi", ok=False))

    def test_annotations_that_are_not_json_fail_generation(self):
        self.api(extra="const Bad = struct { name: []const u8, pub const schema = .{ .name = .{ .example = \"Ada\" } }; };\n"
                       "pub const bad = bazig.Contract(.{ .id = \"bad\", .method = .POST, .path = \"/bad\", "
                       ".body = .{ .json = Bad }, .responses = union(enum) { no_content: void } });", contracts=", bad")
        log = self.build("openapi", ok=False)
        self.assertIn("schema annotation is not JSON: Ada", log)
        self.assertIn("InvalidJson", log)


if __name__ == "__main__":
    unittest.main()
