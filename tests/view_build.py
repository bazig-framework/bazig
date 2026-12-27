from pathlib import Path
import os
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class ViewBuild(unittest.TestCase):
    def setUp(self):
        cache = ROOT / ".zig-cache"
        cache.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=cache, prefix="view tests ")
        self.addCleanup(temp.cleanup)
        self.page = Path(temp.name) / "article.bz.html"

    def run_build(self, cwd, *args, ok=True):
        result = subprocess.run(
            ["zig", "build", "--summary", "all", "--color", "off", *args],
            cwd=cwd, capture_output=True, text=True, errors="replace", timeout=180,
        )
        log = result.stdout + result.stderr
        self.assertEqual(result.returncode == 0, ok, log)
        return log

    def build(self, ok):
        path = self.page.relative_to(ROOT).as_posix()
        return self.run_build(ROOT, "test-view", f"-Dview-fixture={path}", ok=ok)

    def test_public_build_helper(self):
        app = self.page.parent
        (app / "build.zig.zon").write_text("""\
.{
    .name = .view_consumer,
    .version = "0.0.0",
    .fingerprint = 0x2d1a7130a411bf2d,
    .dependencies = .{ .bazig = .{ .path = "../.." } },
    .paths = .{""},
}
""", encoding="utf-8")
        (app / "build.zig").write_text("""\
const std = @import("std");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("bazig", .{});
    const views = @import("bazig").views(b, dep);
    const page = views.compile(b.path("page.bz.html"));
    page.addImport("card", views.compile(b.path("card.bz.html")));
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("app.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "page", .module = page }},
    }) });
    b.default_step.dependOn(&b.addRunArtifact(tests).step);
}
""", encoding="utf-8")
        (app / "page.bz.html").write_text("<p>{{ title }}</p>", encoding="utf-8")
        (app / "card.bz.html").write_text("{{ missing }}", encoding="utf-8")
        (app / "app.zig").write_text("""\
const std = @import("std");

test "render a page" {
    var buffer: [64]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try @import("page").render(&out, .{ .title = "Bazig" });
    try std.testing.expectEqualStrings("<p>Bazig</p>", out.buffered());
}
""", encoding="utf-8")
        self.run_build(app)
        (app / "page.bz.html").write_text("@include(card, title)", encoding="utf-8")
        log = self.run_build(app, ok=False)
        self.assertIn("unknown field 'missing'", log)
        self.assertIn("card.bz.html:1:1", log)
        self.assertIn("included from", log)
        self.assertIn("page.bz.html:1:1", log)

        # A folder notices views and includes added after the first build.
        build = (app / "build.zig").read_text(encoding="utf-8")
        build = build.replace('views.compile(b.path("page.bz.html"));', 'views.folder("pages").get("page");')
        build = build.replace('    page.addImport("card", views.compile(b.path("card.bz.html")));\n', "")
        (app / "build.zig").write_text(build, encoding="utf-8")
        (app / "pages/parts").mkdir(parents=True)
        (app / "pages/page.bz.html").write_text("<p>{{ title }}</p>", encoding="utf-8")
        self.run_build(app)
        (app / "pages/parts/note.bz.html").write_text("Bazig", encoding="utf-8")
        (app / "pages/page.bz.html").write_text("<p>@include(parts_note, title)</p>", encoding="utf-8")
        self.run_build(app)

    def test_assets_folder_helper(self):
        app = self.page.parent
        (app / "src").mkdir()
        (app / "resources/css").mkdir(parents=True)
        (app / "resources/views").mkdir(parents=True)
        (app / "resources/css/app.css").write_text("body { color: black; }\n" * 20, encoding="utf-8")
        (app / "resources/robots.txt").write_text("User-agent: *\n", encoding="utf-8")
        (app / "resources/views/ignored.bz.html").write_text("<p>skip</p>", encoding="utf-8")
        (app / "build.zig.zon").write_text("""\
.{
    .name = .asset_consumer,
    .version = "0.0.0",
    .fingerprint = 0xf2302da7f4124e48,
    .dependencies = .{ .bazig = .{ .path = "../.." } },
    .paths = .{""},
}
""", encoding="utf-8")
        (app / "build.zig").write_text("""\
const std = @import("std");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("bazig", .{});
    const static = @import("bazig").assets(b, dep).folder("resources", .{
        .exclude = &.{"views"},
        .unfingerprinted = &.{"robots.txt"},
    });
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/app.zig"),
        .target = b.graph.host,
        .imports = &.{
            .{ .name = "bazig_assets", .module = dep.module("bazig_assets") },
            .{ .name = "static_assets", .module = static },
        },
    }) });
    b.default_step.dependOn(&b.addRunArtifact(tests).step);
}
""", encoding="utf-8")
        (app / "src/app.zig").write_text("""\
const std = @import("std");
const assets = @import("bazig_assets");
const static = @import("static_assets");

test "embed static folder outside src" {
    var manifest = try assets.Manifest.init(std.testing.allocator, static.inputs);
    defer manifest.deinit();
    try std.testing.expectEqualStrings("robots.txt", try manifest.path("robots.txt"));
    const css = try manifest.path("css/app.css");
    try std.testing.expect(std.mem.startsWith(u8, css, "css/app."));
    try std.testing.expect(std.mem.endsWith(u8, css, ".css"));
    try std.testing.expectError(error.MissingAsset, manifest.path("views/ignored.bz.html"));
}
""", encoding="utf-8")
        self.run_build(app)
        # Adding a new file outside src/ invalidates the build cache and includes it.
        (app / "resources/js").mkdir()
        (app / "resources/js/app.js").write_text("console.log('ok');\n", encoding="utf-8")
        (app / "src/app.zig").write_text("""\
const std = @import("std");
const assets = @import("bazig_assets");
const static = @import("static_assets");

test "embed updated static folder outside src" {
    var manifest = try assets.Manifest.init(std.testing.allocator, static.inputs);
    defer manifest.deinit();
    _ = try manifest.path("js/app.js");
    try std.testing.expectEqual(3, static.inputs.len);
}
""", encoding="utf-8")
        self.run_build(app)
        if os.name == "nt":
            return  # Creating links needs extra privileges there.
        # A linked file is embedded. A linked folder stops the build instead of going missing.
        (app / "brand").mkdir()
        (app / "brand/logo.svg").write_text("<svg/>", encoding="utf-8")
        (app / "resources/logo.svg").symlink_to("../brand/logo.svg")
        source = (app / "src/app.zig").read_text(encoding="utf-8")
        (app / "src/app.zig").write_text(
            source.replace("js/app.js", "logo.svg").replace("expectEqual(3,", "expectEqual(4,"), encoding="utf-8")
        self.run_build(app)
        (app / "resources/brand").symlink_to("../brand")
        self.assertIn("'brand' is a linked folder", self.run_build(app, ok=False))

    def test_incremental_build(self):
        self.page.write_bytes((ROOT / "tests/views/page.bz.html").read_bytes())
        self.assertRegex(self.build(ok=True), r"run exe bazig-viewc .* success")
        repeat = self.build(ok=True)
        self.assertRegex(repeat, r"run exe bazig-viewc .* cached")
        self.assertNotRegex(repeat, r"run exe bazig-viewc .* success")
        self.page.write_bytes(b"<main>\r\n  @if (user) |u| {")
        log = self.build(ok=False)
        self.assertIn("article.bz.html:2:3", log)
        self.assertIn("@if (user) |u| {", log)
        self.assertIn("unclosed block", log)

    def test_source_limit(self):
        self.page.write_bytes(b"x" * ((1 << 20) + 1))
        log = self.build(ok=False)
        self.assertIn("article.bz.html: template exceeds 1 MiB", log)

    def test_typed_diagnostics(self):
        for expression, reason in (("{{ missing }}", "unknown field 'missing'"),
                                   ("@if (title) {x}", "expected bool")):
            with self.subTest(expression=expression):
                self.page.write_text(f"<main>\n  {expression}\n</main>", encoding="utf-8")
                log = self.build(ok=False)
                self.assertIn("article.bz.html:2:3", log)
                self.assertIn(expression, log)
                self.assertIn(reason, log)


if __name__ == "__main__":
    unittest.main()
