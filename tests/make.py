import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
CLI = Path(os.environ.get("BAZIG_CLI", ROOT / "zig-out/bin" / ("bazig.exe" if os.name == "nt" else "bazig"))).resolve()


class Generators(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=ROOT.parent, prefix="bazig make ")
        self.addCleanup(temp.cleanup)
        self.cwd = Path(temp.name)
        (self.cwd / "build.zig").touch()

    def cli(self, *args, ok=True):
        result = subprocess.run([CLI, *args], cwd=self.cwd, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0 if ok else 1, result.stdout + result.stderr)
        return result.stdout if ok else result.stderr

    def test_create_once(self):
        for args, path, sample in (
            (("make:view", "order_list"), "resources/views/order_list.bz.html", "{{ title }}"),
            (("make:component", "order_card"), "resources/views/components/order_card.bz.html", "{{ slot }}"),
            (("make:layout", "store"), "resources/views/layouts/store.bz.html", "<main>{{ slot }}</main>"),
            (("make:page", "order_list"), "resources/js/pages/OrderList.vue", "<h1>"),
            (("make:vue-component", "order_card"), "resources/js/components/OrderCard.vue", "<slot"),
            (("make:lang", "fr-CA", "orders"), "resources/lang/fr-CA/orders.json", "{}"),
            (("make:job", "send_digest"), "src/jobs/send_digest.zig", 'pub const id = "send_digest"'),
        ):
            with self.subTest(args=args):
                self.assertEqual(self.cli(*args), f"Created {path}\n")
                output = self.cwd / path
                source = output.read_text(encoding="utf-8")
                self.assertIn(sample, source)
                if path.endswith(".vue"):
                    self.assertIn('<script setup lang="ts">', source)
                output.write_bytes(b"local edits")
                self.assertIn("already exists", self.cli(*args, ok=False))
                self.assertEqual(output.read_bytes(), b"local edits")

    def test_catalogs(self):
        for tag in ("en", "fr-CA"):
            self.cli("make:lang", tag, "orders")
            path = self.cwd / "resources/lang" / tag / "orders.json"
            self.assertEqual(json.loads(path.read_text(encoding="utf-8")), {})
            path.write_text('{"title":"Orders"}', encoding="utf-8")
        self.assertIn("2 locales, 1 keys, 0 errors", self.cli("lang:check", "--strict"))

    def test_invalid_requests_write_nothing(self):
        for args in (
            ("make:view", "../bad"), ("make:component", "dir/name"), ("make:layout", r"dir\name"),
            ("make:page", "bad.vue"), ("make:vue-component", "a" * 65),
            ("make:lang", "en", "../bad"), ("make:lang", "../fr", "orders"),
            ("make:lang", "fr_ca", "orders"), ("make:lang", "fr"),
            ("make:view",), ("make:page", "orders", "--force"), ("make:unknown", "orders"),
        ):
            with self.subTest(args=args):
                self.cli(*args, ok=False)
        self.assertEqual(list(self.cwd.iterdir()), [self.cwd / "build.zig"])
        (self.cwd / "build.zig").unlink()
        self.assertIn("NotAProject", self.cli("make:view", "orders", ok=False))
        self.assertFalse(any(self.cwd.iterdir()))


if __name__ == "__main__":
    unittest.main()
